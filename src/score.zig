//! What was played, as notes written down: each a pitch, when it starts
//! and how long it lasts, on a grid of sixteenths at a steady beat. Playing
//! fills it (`Recorder`, which fits what is played to the grid), the sheet
//! shows it, and `Player` plays it back.

const std = @import("std");

/// The beat the score is written at: quarter notes a minute.
pub const tempo_bpm = 100;
/// The grid notes are fitted to: sixteenths, four to the beat.
pub const steps_per_beat = 4;
pub const beats_per_bar = 4;
pub const steps_per_bar = steps_per_beat * beats_per_bar;
/// How long a step lasts (150 ms at 100 beats a minute).
pub const step_ns = std.time.ns_per_min / (tempo_bpm * steps_per_beat);

/// How long a note can last, in steps: a sixteenth, an eighth, a dotted
/// eighth, and so on to a whole note. A note is one of these, so that what
/// the sheet shows is what is played.
pub const lengths = [_]u16{ 1, 2, 3, 4, 6, 8, 12, 16 };

/// A note: a pitch (as MIDI numbers it, 60 being middle C), where it starts
/// (steps from the start of the score) and how long it lasts.
pub const Note = struct {
    pitch: u7,
    start: u32,
    len: u16 = steps_per_beat,

    /// The step it ends on.
    pub fn end(n: Note) u32 {
        return n.start + n.len;
    }
};

/// The nearest length a note can have to `steps` (never nothing, never
/// longer than a whole note).
pub fn nearestLength(steps: u32) u16 {
    var best: u16 = lengths[0];
    for (lengths) |l| {
        const d = @abs(@as(i64, l) - @as(i64, steps));
        if (d < @abs(@as(i64, best) - @as(i64, steps))) best = l;
    }
    return best;
}

/// The next length up from `len`, or `len` if it is a whole note already.
pub fn longer(len: u16) u16 {
    for (lengths) |l| if (l > len) return l;
    return len;
}

/// The next length down from `len`, or `len` if it is a sixteenth already.
pub fn shorter(len: u16) u16 {
    var i = lengths.len;
    while (i > 0) : (i -= 1) if (lengths[i - 1] < len) return lengths[i - 1];
    return len;
}

/// The notes, in the order they start in. Its own memory: a long piece
/// fills up, and what does not fit is not written down.
pub const Score = struct {
    pub const max_notes = 512;

    notes: [max_notes]Note = undefined,
    len: usize = 0,

    pub fn items(s: *const Score) []const Note {
        return s.notes[0..s.len];
    }

    pub fn at(s: *const Score, i: usize) Note {
        return s.notes[i];
    }

    /// Writes `n` down, in its place among the rest (after any that start
    /// with it): where it went, or nothing if the score is full.
    pub fn add(s: *Score, n: Note) ?usize {
        if (s.len == max_notes) return null;
        var i = s.len;
        while (i > 0 and s.notes[i - 1].start > n.start) : (i -= 1) s.notes[i] = s.notes[i - 1];
        s.notes[i] = n;
        s.len += 1;
        return i;
    }

    pub fn remove(s: *Score, i: usize) void {
        if (i >= s.len) return;
        for (s.notes[i .. s.len - 1], s.notes[i + 1 .. s.len]) |*to, from| to.* = from;
        s.len -= 1;
    }

    pub fn clear(s: *Score) void {
        s.len = 0;
    }

    pub fn setPitch(s: *Score, i: usize, pitch: u7) void {
        if (i < s.len) s.notes[i].pitch = pitch;
    }

    pub fn setLength(s: *Score, i: usize, len: u16) void {
        if (i < s.len) s.notes[i].len = @max(len, 1);
    }

    /// Moves a note in time, where it keeps its place in the score (a note
    /// dragged along: `sort` puts the score in order again once it lands).
    pub fn setStart(s: *Score, i: usize, start: u32) void {
        if (i < s.len) s.notes[i].start = start;
    }

    /// Where a note is, if it is still there: to find one again after the
    /// score is put back in order.
    pub fn find(s: *const Score, note: Note) ?usize {
        for (s.items(), 0..) |n, i| if (std.meta.eql(n, note)) return i;
        return null;
    }

    /// Puts the notes back in the order they start in, which only a note
    /// moved in time takes them out of.
    pub fn sort(s: *Score) void {
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            const note = s.notes[i];
            var j = i;
            while (j > 0 and s.notes[j - 1].start > note.start) : (j -= 1) s.notes[j] = s.notes[j - 1];
            s.notes[j] = note;
        }
    }

    /// The step the last note ends on.
    pub fn endStep(s: *const Score) u32 {
        var last: u32 = 0;
        for (s.items()) |n| last = @max(last, n.end());
        return last;
    }

    /// The start of the first bar after everything written down: where a
    /// new take goes, so that it begins on a beat.
    pub fn nextBar(s: *const Score) u32 {
        const end = s.endStep();
        if (end == 0) return 0;
        return (end + steps_per_bar - 1) / steps_per_bar * steps_per_bar;
    }
};

/// Writing down what is played: each note is fitted to the grid, by where
/// it starts and how long it is held. A take starts at the bar after
/// whatever is written down already, so takes follow one another.
pub const Recorder = struct {
    /// When the take started.
    start_ns: u64,
    /// Where in the score it starts.
    from_step: u32,
    /// The note each pitch held down is adding to the score.
    open: [128]?usize = @splat(null),

    pub fn init(s: *const Score, now_ns: u64) Recorder {
        return .{ .start_ns = now_ns, .from_step = s.nextBar() };
    }

    /// Where the take has got to, in steps (not fitted to the grid: where
    /// the playhead is drawn).
    pub fn at(r: *const Recorder, now_ns: u64) f32 {
        const since: f32 = @floatFromInt(now_ns -| r.start_ns);
        return @as(f32, @floatFromInt(r.from_step)) + since / step_ns;
    }

    /// The step `now_ns` falls on: the nearest, so that a note played a
    /// little early or late is written on the beat.
    fn stepOf(r: *const Recorder, now_ns: u64) u32 {
        const since = now_ns -| r.start_ns;
        return r.from_step + @as(u32, @intCast((since + step_ns / 2) / step_ns));
    }

    /// A key went down: its note is written down at once, a sixteenth long
    /// for now, and grows while it is held (`tick`).
    pub fn noteOn(r: *Recorder, s: *Score, pitch: u7, now_ns: u64) void {
        if (r.open[pitch] != null) r.noteOff(s, pitch, now_ns);
        r.open[pitch] = s.add(.{ .pitch = pitch, .start = r.stepOf(now_ns), .len = 1 });
    }

    /// A key was let go: its note is as long as it was held.
    pub fn noteOff(r: *Recorder, s: *Score, pitch: u7, now_ns: u64) void {
        const i = r.open[pitch] orelse return;
        r.open[pitch] = null;
        if (i >= s.len) return;
        s.notes[i].len = nearestLength(r.stepOf(now_ns) -| s.notes[i].start);
    }

    /// Grows the notes still held, so that they are seen as they are
    /// played; call it each frame of a take.
    pub fn tick(r: *const Recorder, s: *Score, now_ns: u64) void {
        const now = r.stepOf(now_ns);
        for (r.open) |held| if (held) |i| if (i < s.len) {
            s.notes[i].len = nearestLength(now -| s.notes[i].start);
        };
    }

    /// Ends the take: whatever is still held is as long as it was held.
    pub fn stop(r: *Recorder, s: *Score, now_ns: u64) void {
        for (&r.open, 0..) |*held, pitch| if (held.* != null) {
            r.noteOff(s, @intCast(pitch), now_ns);
        };
    }
};

/// Playing the score back: each call of `advance` says which notes have
/// begun and which have ended since the last one.
pub const Player = struct {
    /// When it started playing, and from where in the score.
    start_ns: u64,
    from_step: u32 = 0,
    /// The next note to begin.
    next: usize = 0,
    /// Where each pitch sounding now ends.
    ends: [128]?u32 = @splat(null),

    pub fn init(now_ns: u64) Player {
        return .{ .start_ns = now_ns };
    }

    /// Where it has got to, in steps.
    pub fn at(p: *const Player, now_ns: u64) f32 {
        const since: f32 = @floatFromInt(now_ns -| p.start_ns);
        return @as(f32, @floatFromInt(p.from_step)) + since / step_ns;
    }

    /// Begins the notes that have come round and ends those that are over,
    /// through `out.noteOn(pitch)` and `out.noteOff(pitch)`. Whether there
    /// is anything left to play.
    pub fn advance(p: *Player, s: *const Score, now_ns: u64, out: anytype) bool {
        const now = p.at(now_ns);
        for (&p.ends, 0..) |*end, pitch| if (end.*) |e| if (@as(f32, @floatFromInt(e)) <= now) {
            end.* = null;
            out.noteOff(@intCast(pitch));
        };
        while (p.next < s.len and @as(f32, @floatFromInt(s.notes[p.next].start)) <= now) : (p.next += 1) {
            const n = s.notes[p.next];
            if (p.ends[n.pitch] != null) out.noteOff(n.pitch);
            p.ends[n.pitch] = n.end();
            out.noteOn(n.pitch);
        }
        return p.next < s.len or p.sounding();
    }

    /// Whether any note is sounding.
    pub fn sounding(p: *const Player) bool {
        for (p.ends) |e| if (e != null) return true;
        return false;
    }

    /// Ends everything sounding (the player is done with).
    pub fn stop(p: *Player, out: anytype) void {
        for (&p.ends, 0..) |*end, pitch| if (end.* != null) {
            end.* = null;
            out.noteOff(@intCast(pitch));
        };
    }
};

/// Which of two staves a pitch is written on: middle C and above on the
/// treble staff, below it on the bass.
pub const Staff = enum { treble, bass };

pub fn staffOf(pitch: u7) Staff {
    return if (pitch >= 60) .treble else .bass;
}

/// Where a pitch sits up and down a staff: the white keys below it,
/// counting C0 as 0 (the black key above a white one shares its place, and
/// is marked with a sharp).
pub fn place(pitch: u7) u32 {
    const in_octave = [12]u32{ 0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6 };
    return @as(u32, pitch / 12) * 7 + in_octave[pitch % 12];
}

/// The white key at `place` (what `place` undoes, for a note dragged up or
/// down the staff).
pub fn pitchAt(p: i32) u7 {
    const in_octave = [7]i32{ 0, 2, 4, 5, 7, 9, 11 };
    const octave = @divFloor(p, 7);
    const pitch = octave * 12 + in_octave[@intCast(@mod(p, 7))];
    return @intCast(std.math.clamp(pitch, 0, 127));
}

/// Whether a note is written with a sharp (it is a black key).
pub fn isSharp(pitch: u7) bool {
    return switch (pitch % 12) {
        1, 3, 6, 8, 10 => true,
        else => false,
    };
}

/// Whether a length is written with a dot after the note (a dot makes it
/// half as long again).
pub fn isDotted(len: u16) bool {
    return len == 3 or len == 6 or len == 12;
}

/// What a length is called, for the note picked: "a dotted quarter".
pub fn lengthName(len: u16) []const u8 {
    return switch (len) {
        1 => "a sixteenth",
        2 => "an eighth",
        3 => "a dotted eighth",
        4 => "a quarter",
        6 => "a dotted quarter",
        8 => "a half",
        12 => "a dotted half",
        else => "a whole note",
    };
}

test "lengths: the nearest, one up and one down" {
    try std.testing.expectEqual(@as(u16, 1), nearestLength(0));
    try std.testing.expectEqual(@as(u16, 1), nearestLength(1));
    try std.testing.expectEqual(@as(u16, 4), nearestLength(5));
    try std.testing.expectEqual(@as(u16, 6), nearestLength(7));
    try std.testing.expectEqual(@as(u16, 16), nearestLength(99));
    try std.testing.expectEqual(@as(u16, 6), longer(4));
    try std.testing.expectEqual(@as(u16, 16), longer(16));
    try std.testing.expectEqual(@as(u16, 3), shorter(4));
    try std.testing.expectEqual(@as(u16, 1), shorter(1));
}

test "notes are kept in the order they start in" {
    var s: Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 8 });
    _ = s.add(.{ .pitch = 62, .start = 0 });
    _ = s.add(.{ .pitch = 64, .start = 4 });
    // A note with the same start as another goes after it (a chord keeps
    // the order it was played in).
    _ = s.add(.{ .pitch = 67, .start = 4 });
    try std.testing.expectEqual(@as(usize, 4), s.len);
    const pitches = [_]u7{ 62, 64, 67, 60 };
    for (s.items(), pitches) |n, pitch| try std.testing.expectEqual(pitch, n.pitch);
    s.remove(1);
    try std.testing.expectEqual(@as(u7, 67), s.at(1).pitch);
    try std.testing.expectEqual(@as(usize, 3), s.len);
}

test "a note moved in time keeps its place until the score is put in order" {
    var s: Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0 });
    _ = s.add(.{ .pitch = 62, .start = 4 });
    _ = s.add(.{ .pitch = 64, .start = 8 });
    s.setStart(0, 12);
    try std.testing.expectEqual(@as(u7, 60), s.at(0).pitch);
    const moved = s.at(0);
    s.sort();
    const pitches = [_]u7{ 62, 64, 60 };
    for (s.items(), pitches) |n, pitch| try std.testing.expectEqual(pitch, n.pitch);
    try std.testing.expectEqual(@as(?usize, 2), s.find(moved));
    try std.testing.expectEqual(null, s.find(.{ .pitch = 70, .start = 0 }));
}

test "the score ends where its last note does, and a take starts on the next bar" {
    var s: Score = .{};
    try std.testing.expectEqual(@as(u32, 0), s.nextBar());
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 62, .start = 18, .len = 2 });
    try std.testing.expectEqual(@as(u32, 20), s.endStep());
    try std.testing.expectEqual(@as(u32, 32), s.nextBar());
}

test "what is played is written down, fitted to the grid" {
    var s: Score = .{};
    var r: Recorder = .init(&s, 0);
    // On the beat, held a quarter note.
    r.noteOn(&s, 60, 0);
    r.noteOff(&s, 60, 4 * step_ns);
    // A little late and a little short: the nearest step, the nearest length.
    r.noteOn(&s, 64, 8 * step_ns + step_ns / 3);
    r.noteOff(&s, 64, 9 * step_ns + step_ns / 2);
    r.stop(&s, 10 * step_ns);
    try std.testing.expectEqual(@as(usize, 2), s.len);
    try std.testing.expectEqual(Note{ .pitch = 60, .start = 0, .len = 4 }, s.at(0));
    try std.testing.expectEqual(Note{ .pitch = 64, .start = 8, .len = 2 }, s.at(1));
}

test "a note grows while it is held, and a take follows the one before" {
    var s: Score = .{};
    var r: Recorder = .init(&s, 0);
    r.noteOn(&s, 60, 0);
    r.tick(&s, 4 * step_ns);
    try std.testing.expectEqual(@as(u16, 4), s.at(0).len);
    r.tick(&s, 100 * step_ns);
    // No longer than a whole note.
    try std.testing.expectEqual(@as(u16, 16), s.at(0).len);
    r.stop(&s, 100 * step_ns);

    var again: Recorder = .init(&s, 0);
    try std.testing.expectEqual(@as(u32, 16), again.from_step);
    again.noteOn(&s, 62, 0);
    again.stop(&s, step_ns);
    try std.testing.expectEqual(@as(u32, 16), s.at(1).start);
}

/// What the tests play the score to: the notes begun and ended, in order.
const Heard = struct {
    log: [64]i16 = undefined,
    len: usize = 0,

    fn noteOn(h: *Heard, pitch: u7) void {
        h.log[h.len] = pitch;
        h.len += 1;
    }

    fn noteOff(h: *Heard, pitch: u7) void {
        h.log[h.len] = -@as(i16, pitch);
        h.len += 1;
    }

    fn heard(h: *const Heard) []const i16 {
        return h.log[0..h.len];
    }
};

test "playing back begins and ends each note in its turn" {
    var s: Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 64, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 67, .start = 4, .len = 2 });
    var p: Player = .init(0);
    var h: Heard = .{};
    // The two at the start, together.
    try std.testing.expect(p.advance(&s, 0, &h));
    try std.testing.expectEqualSlices(i16, &.{ 60, 64 }, h.heard());
    // Nothing between.
    try std.testing.expect(p.advance(&s, 2 * step_ns, &h));
    try std.testing.expectEqual(@as(usize, 2), h.len);
    // They end as the third begins.
    try std.testing.expect(p.advance(&s, 4 * step_ns, &h));
    try std.testing.expectEqualSlices(i16, &.{ 60, 64, -60, -64, 67 }, h.heard());
    // The last ends, and there is no more to play.
    try std.testing.expect(!p.advance(&s, 6 * step_ns, &h));
    try std.testing.expectEqualSlices(i16, &.{ 60, 64, -60, -64, 67, -67 }, h.heard());
    try std.testing.expect(!p.sounding());
}

test "stopping ends what is sounding" {
    var s: Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 16 });
    var p: Player = .init(0);
    var h: Heard = .{};
    _ = p.advance(&s, 0, &h);
    p.stop(&h);
    try std.testing.expectEqualSlices(i16, &.{ 60, -60 }, h.heard());
    try std.testing.expect(!p.sounding());
}

test "where a pitch is written: the staff, the place on it, and sharps" {
    // Middle C is below the treble staff and above the bass staff.
    try std.testing.expectEqual(Staff.treble, staffOf(60));
    try std.testing.expectEqual(Staff.bass, staffOf(59));
    // E4, the treble staff's bottom line; G2, the bass staff's bottom line.
    try std.testing.expectEqual(@as(u32, 37), place(64));
    try std.testing.expectEqual(@as(u32, 25), place(43));
    // A black key shares the place of the white key below it.
    try std.testing.expectEqual(place(61), place(60));
    try std.testing.expect(isSharp(61) and !isSharp(60));
    // Up and down the staff, by white keys.
    try std.testing.expectEqual(@as(u7, 60), pitchAt(35));
    try std.testing.expectEqual(@as(u7, 62), pitchAt(36));
    try std.testing.expectEqual(@as(u7, 59), pitchAt(34));
    for (0..128) |pitch| if (!isSharp(@intCast(pitch))) {
        try std.testing.expectEqual(@as(u7, @intCast(pitch)), pitchAt(@intCast(place(@intCast(pitch)))));
    };
}
