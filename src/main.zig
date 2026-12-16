//! Piano: a keyboard to play, on the screen or from a MIDI instrument
//! (connected in Settings, Bluetooth, or by USB). What is played is heard
//! at once: the sound is made on a thread of its own, a little ahead of
//! what is heard.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const audio = @import("audio");
const kete = @import("kete");
const kete_vc4 = @import("kete_vc4");
const synth = @import("synth.zig");
const keyboard = @import("keyboard.zig");

test {
    _ = synth;
    _ = keyboard;
}

/// How far ahead of what is heard the sound is made: enough for the
/// thread to be late now and then, and little enough not to be noticed.
const lead_ns = 30 * std.time.ns_per_ms;
/// How long the sound's stream is kept with nothing sounding: a while,
/// since starting again takes a Bluetooth speaker a good part of a second.
const idle_ns = 60 * std.time.ns_per_s;

/// The sound: made from what the queue says, and sent to the sound
/// manager, on a thread of its own.
const Sound = struct {
    queue: synth.Queue = .{},

    fn run(s: *Sound) void {
        var sy: synth.Synth = .{};
        var stream: ?audio.Stream = null;
        var tried_ns: u64 = 0;
        // The frames made but not yet taken by the stream.
        var pending: [512][2]i16 = undefined;
        var pending_from: usize = 0;
        var pending_len: usize = 0;
        // When frame 0 of `sent` would be heard, as near as that goes.
        var start_ns: u64 = 0;
        var sent: u64 = 0;
        // When last anything sounded.
        var sounded_ns: u64 = 0;
        while (true) {
            while (s.queue.take()) |e| sy.apply(e);
            const now = sys.nowNs();
            if (stream == null) {
                // Nothing to play, or the manager tried a moment ago.
                if (!sy.sounding() or now - tried_ns < std.time.ns_per_s) {
                    sys.sleepMs(5);
                    continue;
                }
                tried_ns = now;
                // Heard at once: over Bluetooth, the sound breaks up a
                // moment when the radio is busy, rather than coming late.
                stream = audio.Stream.openWith(.{ .rate = synth.rate, .latency = .low });
                start_ns = now;
                sent = 0;
                pending_len = 0;
                if (stream == null) continue;
            }
            // Silent a while: the stream let go (other sound is played
            // smoothly again, and the output let go once all are quiet).
            if (sy.sounding()) sounded_ns = now;
            if (now - sounded_ns > idle_ns and pending_len == 0) {
                stream.?.close();
                stream = null;
                continue;
            }
            const st = &stream.?;
            // Behind (the thread held up, or silence): start from now.
            const heard: u64 = (now - start_ns) * synth.rate / std.time.ns_per_s;
            if (heard > sent) {
                start_ns = now - sent * std.time.ns_per_s / synth.rate;
            }
            const wanted: u64 = (now + lead_ns - start_ns) * synth.rate / std.time.ns_per_s;
            while (sent < wanted) {
                if (pending_len == 0) {
                    const n: usize = @intCast(@min(pending.len, wanted - sent));
                    sy.render(pending[0..n]);
                    pending_from = 0;
                    pending_len = n;
                }
                const took = st.write(pending[pending_from..][0..pending_len]);
                if (st.fd < 0) {
                    stream = null;
                    break;
                }
                if (took == 0) break;
                pending_from += took;
                pending_len -= took;
                sent += took;
            }
            sys.sleepMs(4);
        }
    }
};

const Piano = struct {
    sound: *Sound,
    held: [128]bool = @splat(false),
    /// The keys the instrument holds down (the pedal does not let go
    /// of what the screen shows).
    last: ?u7 = null,
    sustain: bool = false,

    fn note(p: *Piano, n: keyboard.Note) bool {
        p.held[n.note] = n.velocity > 0;
        if (n.velocity > 0) p.last = n.note;
        p.sound.queue.put(.{ .note = .{ .note = n.note, .velocity = n.velocity } });
        return true;
    }

    fn midi(p: *Piano, m: kete.MidiMessage) bool {
        switch (m) {
            .note_on => |n| return p.note(.{ .note = n.note, .velocity = n.velocity }),
            .note_off => |n| return p.note(.{ .note = n.note, .velocity = 0 }),
            .control => |c| switch (c.controller) {
                64 => {
                    p.sustain = c.value >= 64;
                    p.sound.queue.put(.{ .sustain = p.sustain });
                    return true;
                },
                // All notes off, all sound off.
                120, 123 => {
                    for (&p.held, 0..) |*h, i| if (h.*) {
                        _ = p.note(.{ .note = @intCast(i), .velocity = 0 });
                    };
                    return true;
                },
                else => return false,
            },
            .pitch_bend => |b| {
                // Two semitones either way.
                p.sound.queue.put(.{ .bend = @as(f32, @floatFromInt(b.value)) / 8192 * 2 });
                return false;
            },
            else => return false,
        }
    }
};

const Root = struct {
    piano: *Piano,

    pub fn build(self: *const Root, cx: *kete.BuildContext) kete.Widget {
        const p = self.piano;
        var name_buf: [8]u8 = undefined;
        const playing = if (p.last) |n| keyboard.name(n, &name_buf) else "";
        return cx.make(kete.MidiHandler{
            .on_midi = .of(p, Piano.midi),
            .child = cx.make(kete.Padding{ .padding = .all(16), .child = cx.make(kete.Column{
                .spacing = 12,
                .cross_axis_alignment = .stretch,
                .children = cx.makeAll(.{
                    kete.Row{
                        .spacing = 16,
                        .children = cx.makeAll(.{
                            kete.Text{ .text = cx.fmt("{s}", .{playing}), .style = .{ .size = 28 } },
                            kete.Expanded{ .child = cx.make(kete.Text{
                                .text = if (p.last == null) "Play the keys, or a MIDI instrument: connect one in Settings, Bluetooth" else "",
                            }) },
                            kete.Text{ .text = if (p.sustain) "Sustain" else "" },
                        }),
                    },
                    kete.Expanded{ .child = cx.make(keyboard.Keyboard{
                        .held = p.held,
                        .on_note = .of(p, Piano.note),
                    }) },
                }),
            }) }),
        });
    }
};

pub fn main(init: std.process.Init) !void {
    sys.logToKmsgIfStderr();
    const sound = try std.heap.page_allocator.create(Sound);
    sound.* = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Sound.run, .{sound});
    thread.detach();

    var piano: Piano = .{ .sound = sound };
    const root: Root = .{ .piano = &piano };
    var host: kete_vc4.Host = undefined;
    try host.init(std.heap.page_allocator, init.io, init.minimal.environ, .{ .app_id = "dazzle-piano", .midi = true });
    defer host.deinit();
    _ = try host.app.openWindow(.{ .title = "Piano", .root = .of(&root), .size = .{ 1000, 340 }, .on_close_request = .close });
    while (try host.step(std.time.ns_per_s)) {}
}
