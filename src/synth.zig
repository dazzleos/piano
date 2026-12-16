//! Piano's sound: a few voices, each a note's tone with an envelope (a
//! quick start, a slow fade while held, a short one when let go), mixed.
//! The UI's thread says what is played (`Queue`); the sound's thread
//! takes that, and makes the sound (`Synth.render`).

const std = @import("std");

pub const rate = 48_000;

/// What is played: a note pressed (`velocity` over 0) or let go (0), the
/// sustain pedal, or the pitch bend.
pub const Event = union(enum) {
    note: struct { note: u7, velocity: u7 },
    sustain: bool,
    /// In semitones.
    bend: f32,
};

/// Events from one thread to another, without locks: the UI's thread
/// puts, the sound's thread takes. When it is full, what is put is lost.
pub const Queue = struct {
    items: [256]Event = undefined,
    /// Where the next is put (by the putting thread alone).
    head: std.atomic.Value(u32) = .init(0),
    /// Where the next is taken (by the taking thread alone).
    tail: std.atomic.Value(u32) = .init(0),

    pub fn put(q: *Queue, e: Event) void {
        const h = q.head.load(.monotonic);
        if (h -% q.tail.load(.acquire) >= q.items.len) return;
        q.items[h % q.items.len] = e;
        q.head.store(h +% 1, .release);
    }

    pub fn take(q: *Queue) ?Event {
        const t = q.tail.load(.monotonic);
        if (t == q.head.load(.acquire)) return null;
        const e = q.items[t % q.items.len];
        q.tail.store(t +% 1, .release);
        return e;
    }
};

const table_bits = 11;
/// One cycle of a sine, for the voices' tones.
const sine: [1 << table_bits]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [1 << table_bits]f32 = undefined;
    for (&t, 0..) |*v, i| v.* = @sin(@as(f32, @floatFromInt(i)) * 2 * std.math.pi / t.len);
    break :blk t;
};

fn at(phase: u32) f32 {
    return sine[phase >> (32 - table_bits)];
}

/// A note's frequency, in Hz (A4, note 69, is 440).
pub fn frequency(note: f32) f32 {
    return 440 * std.math.pow(f32, 2, (note - 69) / 12);
}

const Voice = struct {
    note: u7,
    /// How loud, from how hard it was played.
    gain: f32,
    /// Where it is in its cycle (and its second harmonic's), a whole
    /// cycle being 2^32.
    phase: u32 = 0,
    phase2: u32 = 0,
    /// How loud it is now, 0 to 1, as its envelope goes.
    level: f32 = 0,
    attacking: bool = true,
    /// Let go (it fades, unless the pedal holds it).
    released: bool = false,
    /// How bright it is: its second harmonic, which fades faster.
    bright: f32 = 0.5,
};

pub const Synth = struct {
    voices: [max_voices]?Voice = @splat(null),
    sustain: bool = false,
    bend: f32 = 0,

    pub const max_voices = 12;
    /// Per frame: how fast it starts (a few milliseconds), fades while
    /// held (a few seconds), and when let go (a quarter of a second).
    const attack_step: f32 = 1.0 / (0.004 * rate);
    const hold_fade: f32 = 0.99997;
    const release_fade: f32 = 0.9996;
    const bright_fade: f32 = 0.99992;
    /// Quieter than this, a voice is done.
    const silent: f32 = 0.0005;

    pub fn apply(s: *Synth, e: Event) void {
        switch (e) {
            .note => |n| if (n.velocity > 0) s.press(n.note, n.velocity) else s.letGo(n.note),
            .sustain => |on| s.sustain = on,
            .bend => |b| s.bend = b,
        }
    }

    fn press(s: *Synth, note: u7, velocity: u7) void {
        const v: f32 = @floatFromInt(velocity);
        const voice: Voice = .{ .note = note, .gain = 0.12 + 0.18 * (v / 127) * (v / 127), .bright = 0.2 + 0.5 * v / 127 };
        // The same note again starts it again; otherwise a free voice, or
        // the quietest.
        var slot: ?*?Voice = null;
        for (&s.voices) |*vo| if (vo.*) |x| if (x.note == note) {
            slot = vo;
            break;
        };
        if (slot == null) for (&s.voices) |*vo| if (vo.* == null) {
            slot = vo;
            break;
        };
        if (slot == null) {
            var quietest: f32 = 2;
            for (&s.voices) |*vo| if (vo.*.?.level < quietest) {
                quietest = vo.*.?.level;
                slot = vo;
            };
        }
        const was = slot.?.*;
        slot.?.* = voice;
        // Started again: from where it was, without a click.
        if (was) |w| if (w.note == note) {
            slot.?.*.?.phase = w.phase;
            slot.?.*.?.phase2 = w.phase2;
            slot.?.*.?.level = w.level;
        };
    }

    fn letGo(s: *Synth, note: u7) void {
        for (&s.voices) |*vo| if (vo.*) |*v| if (v.note == note and !v.released) {
            v.released = true;
        };
    }

    /// Whether anything is sounding.
    pub fn sounding(s: *const Synth) bool {
        for (s.voices) |v| if (v != null) return true;
        return false;
    }

    /// Makes `out.len` frames of sound.
    pub fn render(s: *Synth, out: [][2]i16) void {
        var mix: [256]f32 = undefined;
        var done: usize = 0;
        while (done < out.len) {
            const n = @min(out.len - done, mix.len);
            @memset(mix[0..n], 0);
            for (&s.voices) |*slot| if (slot.*) |*v| {
                if (!s.addVoice(v, mix[0..n])) slot.* = null;
            };
            for (mix[0..n], out[done..][0..n]) |m, *f| {
                // Gently rounded off, rather than clipped, when loud.
                const x = m / (1 + @abs(m));
                const sample: i16 = @intFromFloat(std.math.clamp(x * 32767, -32767, 32767));
                f.* = .{ sample, sample };
            }
            done += n;
        }
    }

    /// Adds `v` to `mix`; whether it still sounds.
    fn addVoice(s: *const Synth, v: *Voice, mix: []f32) bool {
        const freq = frequency(@as(f32, @floatFromInt(v.note)) + s.bend);
        const step: u32 = @intFromFloat(@min(freq / rate, 0.49) * 4294967296.0);
        const step2 = step *% 2;
        const fade = if (v.released and !s.sustain) release_fade else hold_fade;
        for (mix) |*m| {
            if (v.attacking) {
                v.level += attack_step;
                if (v.level >= 1) {
                    v.level = 1;
                    v.attacking = false;
                }
            } else v.level *= fade;
            v.bright *= bright_fade;
            m.* += v.gain * v.level * (at(v.phase) + v.bright * at(v.phase2));
            v.phase +%= step;
            v.phase2 +%= step2;
        }
        return v.attacking or v.level > silent;
    }
};

test "the queue gives what is put, in order, and loses what does not fit" {
    var q: Queue = .{};
    try std.testing.expectEqual(null, q.take());
    q.put(.{ .sustain = true });
    q.put(.{ .note = .{ .note = 60, .velocity = 100 } });
    try std.testing.expectEqual(Event{ .sustain = true }, q.take().?);
    try std.testing.expectEqual(@as(u7, 60), q.take().?.note.note);
    try std.testing.expectEqual(null, q.take());
    for (0..300) |_| q.put(.{ .sustain = false });
    var n: usize = 0;
    while (q.take()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 256), n);
}

test "a note sounds, fades when let go, and is done" {
    var s: Synth = .{};
    var out: [4800][2]i16 = undefined;
    s.apply(.{ .note = .{ .note = 69, .velocity = 100 } });
    s.render(&out);
    var loudest: i16 = 0;
    for (out) |f| loudest = @max(loudest, f[0]);
    try std.testing.expect(loudest > 3000);
    s.apply(.{ .note = .{ .note = 69, .velocity = 0 } });
    for (0..20) |_| s.render(&out);
    try std.testing.expect(!s.sounding());
}

test "the pedal holds a note let go" {
    var s: Synth = .{};
    var out: [4800][2]i16 = undefined;
    s.apply(.{ .sustain = true });
    s.apply(.{ .note = .{ .note = 60, .velocity = 80 } });
    s.apply(.{ .note = .{ .note = 60, .velocity = 0 } });
    for (0..20) |_| s.render(&out);
    try std.testing.expect(s.sounding());
    s.apply(.{ .sustain = false });
    for (0..20) |_| s.render(&out);
    try std.testing.expect(!s.sounding());
}

test "more notes than voices: the quietest gives way" {
    var s: Synth = .{};
    var out: [480][2]i16 = undefined;
    for (0..Synth.max_voices + 4) |i| {
        s.apply(.{ .note = .{ .note = @intCast(40 + i), .velocity = 100 } });
        s.render(&out);
    }
    var newest = false;
    for (s.voices) |v| if (v.?.note == 40 + Synth.max_voices + 3) {
        newest = true;
    };
    try std.testing.expect(newest);
}

test "A4 is 440 Hz, and an octave doubles it" {
    try std.testing.expectApproxEqAbs(@as(f32, 440), frequency(69), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 880), frequency(81), 0.01);
}
