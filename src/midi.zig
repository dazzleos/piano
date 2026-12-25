//! The score as a standard MIDI file, written and read: what Piano saves
//! other programs play, and a tune from one of them opens here. One track,
//! at the score's beat, with each note where it is written down.
//!
//! What is read is fitted to the score's grid (sixteenths), and its notes
//! to the lengths the sheet can show; the file's own beat is not kept,
//! since the score has one of its own. Only the notes are read: anything
//! else in the file (other instruments, the words of a song) is passed
//! over.

const std = @import("std");
const score = @import("score.zig");

/// Ticks to a quarter note in the files it writes: 24 to a step.
pub const division = 96;
/// How hard the notes in a file it writes are struck.
const velocity = 80;
/// Where a file begins ("MThd"), to tell one by.
pub const magic = "MThd";

/// The most a score takes: two events a note, seven bytes each, and room
/// for the header and what is before and after the notes.
pub const max_bytes = score.Score.max_notes * 2 * 7 + 64;

/// Writes `s` as a MIDI file in `buf` (`max_bytes` is enough for any
/// score); the file, as much of `buf` as it takes.
pub fn write(s: *const score.Score, buf: []u8) error{NoSpace}![]u8 {
    var events: [score.Score.max_notes * 2]Event = undefined;
    var len: usize = 0;
    for (s.items()) |n| {
        if (len + 2 > events.len) break;
        events[len] = .{ .tick = n.start * ticks_per_step, .on = true, .pitch = n.pitch };
        events[len + 1] = .{ .tick = n.end() * ticks_per_step, .on = false, .pitch = n.pitch };
        len += 2;
    }
    // In time, a note let go before another is struck. The notes come in
    // the order they start, so this has little to do.
    for (0..len) |i| {
        if (i == 0) continue;
        const e = events[i];
        var j = i;
        while (j > 0 and e.before(events[j - 1])) : (j -= 1) events[j] = events[j - 1];
        events[j] = e;
    }

    var out: Out = .{ .buf = buf };
    try out.bytes(magic);
    try out.u32be(6);
    try out.u16be(0); // One track, with everything in it.
    try out.u16be(1);
    try out.u16be(division);
    try out.bytes("MTrk");
    try out.u32be(0); // Its length, once it is written.
    const track = out.len;
    // Four beats to the bar, and the score's beat in microseconds.
    try out.bytes(&.{ 0, 0xff, 0x58, 0x04, 0x04, 0x02, 0x18, 0x08 });
    try out.bytes(&.{ 0, 0xff, 0x51, 0x03 });
    const us_per_beat: u32 = std.time.us_per_min / score.tempo_bpm;
    try out.byte(@intCast(us_per_beat >> 16 & 0xff));
    try out.byte(@intCast(us_per_beat >> 8 & 0xff));
    try out.byte(@intCast(us_per_beat & 0xff));
    var at: u32 = 0;
    for (events[0..len]) |e| {
        try out.varint(e.tick - at);
        at = e.tick;
        try out.byte(if (e.on) 0x90 else 0x80);
        try out.byte(e.pitch);
        try out.byte(if (e.on) velocity else 0);
    }
    try out.bytes(&.{ 0, 0xff, 0x2f, 0x00 });
    std.mem.writeInt(u32, buf[track - 4 ..][0..4], @intCast(out.len - track), .big);
    return buf[0..out.len];
}

pub const ReadError = error{
    /// Not a MIDI file at all.
    NotMidi,
    /// A MIDI file of a kind it cannot read (timed by SMPTE frames).
    Unsupported,
    /// It ends in the middle of something.
    Truncated,
};

/// Reads the notes of a MIDI file into `s`, which is emptied first. Notes
/// past what the score holds are passed over.
pub fn read(data: []const u8, s: *score.Score) ReadError!void {
    var b: Bytes = .{ .data = data };
    const head = b.take(4) catch return error.NotMidi;
    if (!std.mem.eql(u8, head, magic)) return error.NotMidi;
    const header_len = try b.u32be();
    const header = try b.take(@min(header_len, b.left()));
    if (header_len < 6 or header.len < 6) return error.NotMidi;
    const ticks_per_beat = std.mem.readInt(u16, header[4..6], .big);
    // Timed by SMPTE frames (the top bit set), not by the beat.
    if (ticks_per_beat & 0x8000 != 0 or ticks_per_beat == 0) return error.Unsupported;

    s.clear();
    // Where each pitch being played began, by channel.
    var open: [16][128]?u32 = @splat(@splat(null));
    while (b.left() >= 8) {
        const kind = try b.take(4);
        const length = try b.u32be();
        const chunk = try b.take(@min(length, b.left()));
        // A chunk of another kind is passed over, as the format says.
        if (!std.mem.eql(u8, kind, "MTrk")) continue;
        try readTrack(chunk, ticks_per_beat, &open, s);
    }
}

fn readTrack(chunk: []const u8, ticks_per_beat: u16, open: *[16][128]?u32, s: *score.Score) ReadError!void {
    var t: Bytes = .{ .data = chunk };
    var tick: u64 = 0;
    var status: u8 = 0;
    while (t.left() > 0) {
        tick += try t.varint();
        const now = stepOf(tick, ticks_per_beat);
        var first = try t.byte();
        // Running status: the message is the one before's, without its
        // first byte.
        if (first < 0x80) {
            if (status == 0) return error.Truncated;
            t.at -= 1;
            first = status;
        } else if (first < 0xf0) status = first;
        switch (first) {
            // A note begun, or let go (struck with no force at all).
            0x80...0x9f => {
                const pitch = try t.byte() & 0x7f;
                const force = try t.byte() & 0x7f;
                const channel = first & 0x0f;
                const began = first >= 0x90 and force > 0;
                const was = open[channel][pitch];
                if (began) {
                    if (was == null) open[channel][pitch] = now;
                } else if (was) |from| {
                    open[channel][pitch] = null;
                    _ = s.add(.{
                        .pitch = @intCast(pitch),
                        .start = from,
                        .len = score.nearestLength(now -| from),
                    });
                }
            },
            // Two bytes after it: an instrument's controls, or the bend.
            0xa0...0xbf, 0xe0...0xef => _ = try t.take(2),
            // One: the instrument chosen, or how hard a key is held.
            0xc0...0xdf => _ = try t.take(1),
            // A message for one instrument, as long as it says.
            0xf0, 0xf7 => _ = try t.take(try t.varint()),
            // Words, the beat, the key: as long as it says, and passed over.
            0xff => {
                _ = try t.byte();
                _ = try t.take(try t.varint());
            },
            else => return error.Truncated,
        }
    }
}

/// The step a tick falls on: the nearest, so that what was played a little
/// early or late is written on the beat.
fn stepOf(tick: u64, ticks_per_beat: u16) u32 {
    const steps = (tick * score.steps_per_beat + ticks_per_beat / 2) / ticks_per_beat;
    return @intCast(@min(steps, std.math.maxInt(u32)));
}

const ticks_per_step = division / score.steps_per_beat;

/// A note begun or let go, as the file has them.
const Event = struct {
    tick: u32,
    on: bool,
    pitch: u7,

    fn before(a: Event, b: Event) bool {
        if (a.tick != b.tick) return a.tick < b.tick;
        // At the same tick, notes let go first, so that one played again
        // is heard again.
        if (a.on != b.on) return !a.on;
        return a.pitch < b.pitch;
    }
};

/// The file being written.
const Out = struct {
    buf: []u8,
    len: usize = 0,

    fn byte(o: *Out, v: u8) error{NoSpace}!void {
        if (o.len >= o.buf.len) return error.NoSpace;
        o.buf[o.len] = v;
        o.len += 1;
    }

    fn bytes(o: *Out, v: []const u8) error{NoSpace}!void {
        for (v) |x| try o.byte(x);
    }

    fn u16be(o: *Out, v: u16) error{NoSpace}!void {
        try o.byte(@intCast(v >> 8));
        try o.byte(@intCast(v & 0xff));
    }

    fn u32be(o: *Out, v: u32) error{NoSpace}!void {
        try o.u16be(@intCast(v >> 16));
        try o.u16be(@intCast(v & 0xffff));
    }

    /// A number seven bits a byte, the last without its top bit: how the
    /// format writes the time between two events.
    fn varint(o: *Out, v: u32) error{NoSpace}!void {
        var parts: [5]u8 = undefined;
        var n: usize = 0;
        var left = v;
        while (true) {
            parts[n] = @intCast(left & 0x7f);
            n += 1;
            left >>= 7;
            if (left == 0) break;
        }
        while (n > 0) : (n -= 1) try o.byte(parts[n - 1] | @as(u8, if (n > 1) 0x80 else 0));
    }
};

/// The file being read: every read is of what is there, or an error, so
/// that a damaged file is turned away rather than read past its end.
const Bytes = struct {
    data: []const u8,
    at: usize = 0,

    fn left(b: *const Bytes) usize {
        return b.data.len - b.at;
    }

    fn byte(b: *Bytes) ReadError!u8 {
        if (b.at >= b.data.len) return error.Truncated;
        b.at += 1;
        return b.data[b.at - 1];
    }

    fn take(b: *Bytes, n: usize) ReadError![]const u8 {
        if (n > b.left()) return error.Truncated;
        b.at += n;
        return b.data[b.at - n ..][0..n];
    }

    fn u16be(b: *Bytes) ReadError!u16 {
        return (@as(u16, try b.byte()) << 8) | try b.byte();
    }

    fn u32be(b: *Bytes) ReadError!u32 {
        return (@as(u32, try b.u16be()) << 16) | try b.u16be();
    }

    /// A number seven bits a byte: at most four of them, as the format
    /// says, so that a damaged file cannot go on for ever.
    fn varint(b: *Bytes) ReadError!u32 {
        var v: u32 = 0;
        for (0..4) |_| {
            const x = try b.byte();
            v = (v << 7) | (x & 0x7f);
            if (x & 0x80 == 0) return v;
        }
        return error.Truncated;
    }
};

const testing = std.testing;

test "a score written as a MIDI file and read back is the same" {
    var s: score.Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 64, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 67, .start = 4, .len = 2 });
    _ = s.add(.{ .pitch = 36, .start = 4, .len = 16 });
    _ = s.add(.{ .pitch = 61, .start = 23, .len = 3 });
    var buf: [max_bytes]u8 = undefined;
    const file = try write(&s, &buf);
    try testing.expect(std.mem.startsWith(u8, file, "MThd"));

    var again: score.Score = .{};
    try read(file, &again);
    try testing.expectEqual(s.len, again.len);
    for (s.items(), again.items()) |a, b| try testing.expectEqual(a, b);
}

test "an empty score is a file with no notes in it" {
    var s: score.Score = .{};
    var buf: [max_bytes]u8 = undefined;
    const file = try write(&s, &buf);
    var again: score.Score = .{ };
    _ = again.add(.{ .pitch = 60, .start = 0 });
    try read(file, &again);
    try testing.expectEqual(@as(usize, 0), again.len);
}

test "a note played again before it is let go is not two notes at once" {
    var s: score.Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 60, .start = 4, .len = 4 });
    var buf: [max_bytes]u8 = undefined;
    var again: score.Score = .{};
    try read(try write(&s, &buf), &again);
    try testing.expectEqual(@as(usize, 2), again.len);
    try testing.expectEqual(@as(u32, 0), again.at(0).start);
    try testing.expectEqual(@as(u32, 4), again.at(1).start);
}

test "a file from another program: another beat, running status, and what it does not know" {
    // Half the ticks a beat, so twice as long in steps; a track with
    // words in it, an instrument chosen, and the notes in running status.
    const file = [_]u8{
        'M', 'T', 'h', 'd', 0, 0, 0, 6, 0, 1, 0, 2, 0, 48,
        // A track of its own for the words, which are passed over.
        'M', 'T', 'r', 'k', 0,    0,    0,    11,
        0,   0xff, 0x01, 0x03, 'l', 'a', 'h', 0,    0xff, 0x2f, 0x00,
        // The notes: C4 for a beat, then E4, without the status byte again.
        'M', 'T', 'r', 'k', 0,    0,    0,    20,
        0,    0xc0, 0x00,
        0,    0x90, 60,   64,
        48,   60,   0,
        0,    64,   64,
        48,   64,   0,
        0,    0xff, 0x2f, 0x00,
    };
    var s: score.Score = .{};
    try read(&file, &s);
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expectEqual(score.Note{ .pitch = 60, .start = 0, .len = 4 }, s.at(0));
    try testing.expectEqual(score.Note{ .pitch = 64, .start = 4, .len = 4 }, s.at(1));
}

test "a file that is not one, or that is damaged, is turned away" {
    var s: score.Score = .{};
    try testing.expectError(error.NotMidi, read("", &s));
    try testing.expectError(error.NotMidi, read("hello, this is not a tune", &s));
    try testing.expectError(error.Truncated, read("MThd\x00\x00", &s));
    // A header that says it is longer than it is.
    try testing.expectError(error.NotMidi, read("MThd\x00\x00\x00\x06\x00\x00", &s));
    // Timed by frames, not by the beat.
    try testing.expectError(error.Unsupported, read("MThd\x00\x00\x00\x06\x00\x00\x00\x01\xe7\x28", &s));
    // A track that ends in the middle of a note.
    try testing.expectError(error.Truncated, read("MThd\x00\x00\x00\x06\x00\x00\x00\x01\x00\x60MTrk\x00\x00\x00\x02\x00\x90", &s));

    // Whatever the bytes are, it says so rather than reading past them.
    var rng: std.Random.DefaultPrng = .init(7);
    var noise: [256]u8 = undefined;
    for (0..200) |_| {
        rng.random().bytes(&noise);
        @memcpy(noise[0..4], magic);
        read(&noise, &s) catch continue;
    }
}

test "a score too long for the file buffer is turned away rather than half written" {
    var s: score.Score = .{};
    for (0..40) |i| _ = s.add(.{ .pitch = 60, .start = @intCast(i), .len = 1 });
    var small: [64]u8 = undefined;
    try testing.expectError(error.NoSpace, write(&s, &small));
}
