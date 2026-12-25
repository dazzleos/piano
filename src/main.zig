//! Piano: a keyboard to play, on the screen or from a MIDI instrument
//! (connected in Settings, Bluetooth, or by USB). What is played is heard
//! at once: the sound is made on a thread of its own, a little ahead of
//! what is heard.
//!
//! A take is written down as sheet music while it is played (`score.zig`,
//! `sheet.zig`), and played back from there; the notes written down can be
//! picked and changed.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const audio = @import("audio");
const kete = @import("kete");
const kete_vc4 = @import("kete_vc4");
const synth = @import("synth.zig");
const keyboard = @import("keyboard.zig");
const score = @import("score.zig");
const sheet = @import("sheet.zig");
const midi = @import("midi.zig");
const tunes = @import("tunes.zig");

const print = sys.print;

test {
    _ = synth;
    _ = keyboard;
    _ = score;
    _ = sheet;
    _ = midi;
    _ = tunes;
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
    /// What has been played, written down.
    score: score.Score = .{},
    /// The take being recorded, if one is.
    recorder: ?score.Recorder = null,
    /// The playing back going on, if any.
    player: ?score.Player = null,
    /// The note picked on the sheet, to change or to remove.
    selected: ?usize = null,
    /// The file the score is kept in, once it is saved or opened: Save
    /// writes it again, and a score with none is saved as a new tune.
    path_buf: [256]u8 = undefined,
    path: ?[:0]const u8 = null,
    /// Where tunes are kept (with the user's files; the tests use a
    /// folder of their own).
    tunes_dir: []const u8 = tunes.dir,
    /// The tunes there, as the Open menu last listed them, and what opens
    /// each of them.
    list: tunes.List = .{},
    opens: [tunes.max_listed]OpenOne = undefined,
    /// Where the Open menu goes, from the button it belongs to.
    open_from: kete.WidgetAnchor = .{},
    /// What was done last, said in the window ("Saved Tune 1.mid ...").
    notice_buf: [160]u8 = undefined,
    notice_len: usize = 0,

    /// How hard a note played back is struck.
    const playback_velocity = 90;

    fn note(p: *Piano, n: keyboard.Note) bool {
        p.held[n.note] = n.velocity > 0;
        if (n.velocity > 0) p.last = n.note;
        p.sound.queue.put(.{ .note = .{ .note = n.note, .velocity = n.velocity } });
        if (p.recorder) |*r| {
            const now = sys.nowNs();
            if (n.velocity > 0) r.noteOn(&p.score, n.note, now) else r.noteOff(&p.score, n.note, now);
        }
        return true;
    }

    /// A note played back: as a key going down and up (the keys light up
    /// with it).
    pub fn noteOn(p: *Piano, pitch: u7) void {
        p.held[pitch] = true;
        p.last = pitch;
        p.sound.queue.put(.{ .note = .{ .note = pitch, .velocity = playback_velocity } });
    }

    pub fn noteOff(p: *Piano, pitch: u7) void {
        p.held[pitch] = false;
        p.sound.queue.put(.{ .note = .{ .note = pitch, .velocity = 0 } });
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

    /// Keeps the take and the playing back going: called each frame.
    fn tick(p: *Piano) void {
        const now = sys.nowNs();
        if (p.recorder) |*r| r.tick(&p.score, now);
        if (p.player) |*pl| if (!pl.advance(&p.score, now, p)) {
            p.player = null;
        };
    }

    /// Where the playhead is, if a take is being recorded or played back.
    fn playhead(p: *const Piano) ?f32 {
        const now = sys.nowNs();
        if (p.recorder) |r| return r.at(now);
        if (p.player) |pl| return pl.at(now);
        return null;
    }

    fn record(p: *Piano) void {
        p.notice_len = 0;
        if (p.recorder) |*r| {
            r.stop(&p.score, sys.nowNs());
            p.recorder = null;
            return;
        }
        p.stopPlaying();
        p.tidy();
        p.recorder = .init(&p.score, sys.nowNs());
    }

    fn play(p: *Piano) void {
        if (p.recorder) |*r| {
            r.stop(&p.score, sys.nowNs());
            p.recorder = null;
        }
        if (p.player != null) return p.stopPlaying();
        if (p.score.len == 0) return;
        p.tidy();
        p.player = .init(sys.nowNs());
    }

    /// Puts the score back in order, which a note dragged along in time
    /// takes it out of, keeping hold of the note picked.
    fn tidy(p: *Piano) void {
        const picked = if (p.selected) |i| if (i < p.score.len) p.score.at(i) else null else null;
        p.score.sort();
        p.selected = if (picked) |was| p.score.find(was) else null;
    }

    fn stopPlaying(p: *Piano) void {
        if (p.player) |*pl| pl.stop(p);
        p.player = null;
    }

    /// Starts again, on a tune of its own (what is saved stays saved).
    fn clear(p: *Piano) void {
        p.stopPlaying();
        p.recorder = null;
        p.score.clear();
        p.selected = null;
        p.path = null;
        p.notice_len = 0;
    }

    fn select(p: *Piano, i: ?usize) void {
        p.selected = i;
        p.notice_len = 0;
    }

    /// A note dragged somewhere else on the staff: it sounds where it
    /// lands, so that the change is heard.
    fn change(p: *Piano, c: sheet.Change) void {
        const was = p.score.at(c.index).pitch;
        p.score.setPitch(c.index, c.pitch);
        p.score.setStart(c.index, c.start);
        if (p.player == null and c.pitch != was) {
            p.sound.queue.put(.{ .note = .{ .note = c.pitch, .velocity = playback_velocity } });
            p.sound.queue.put(.{ .note = .{ .note = c.pitch, .velocity = 0 } });
        }
    }

    fn remove(p: *Piano) void {
        const i = p.selected orelse return;
        p.score.remove(i);
        p.selected = null;
    }

    fn shorter(p: *Piano) void {
        const i = p.selected orelse return;
        p.score.setLength(i, score.shorter(p.score.at(i).len));
    }

    fn longer(p: *Piano) void {
        const i = p.selected orelse return;
        p.score.setLength(i, score.longer(p.score.at(i).len));
    }

    /// Moves the note picked by `by` semitones.
    fn move(p: *Piano, by: i32) void {
        const i = p.selected orelse return;
        const pitch = @as(i32, p.score.at(i).pitch) + by;
        if (pitch < 0 or pitch > 127) return;
        p.change(.{ .index = i, .pitch = @intCast(pitch), .start = p.score.at(i).start });
    }

    /// Picks the note before or after the one picked (the first, if none
    /// is).
    fn step(p: *Piano, forward: bool) void {
        if (p.score.len == 0) return;
        const i = p.selected orelse {
            p.selected = if (forward) 0 else p.score.len - 1;
            return;
        };
        p.selected = if (forward) @min(i + 1, p.score.len - 1) else i -| 1;
    }

    fn setNotice(p: *Piano, comptime f: []const u8, args: anytype) void {
        p.notice_len = if (std.fmt.bufPrint(&p.notice_buf, f, args)) |t| t.len else |_| 0;
    }

    fn notice(p: *const Piano) []const u8 {
        return p.notice_buf[0..p.notice_len];
    }

    /// The tune the score is kept in, if it is kept in one.
    fn tuneName(p: *const Piano) []const u8 {
        return if (p.path) |path| std.fs.path.basename(path) else "";
    }

    /// Keeps `path` as the file the score is in (which Save writes again).
    fn keepPath(p: *Piano, path: []const u8) void {
        // It may be the one it is kept in already.
        if (@intFromPtr(path.ptr) == @intFromPtr(&p.path_buf)) return;
        p.path = std.mem.printSentinel(&p.path_buf, "{s}", .{path}, 0) catch null;
    }

    /// Saves the score with the user's files: the tune it came from, or a
    /// new one ("Tune 3.mid").
    fn save(p: *Piano) void {
        if (p.recorder != null) p.record();
        p.tidy();
        var buf: [256]u8 = undefined;
        const path = p.path orelse tunes.newPath(p.tunes_dir, &buf) orelse {
            p.setNotice("There is nowhere to save a tune", .{});
            return;
        };
        tunes.save(path, &p.score) catch |err| {
            print(sys.log_warning ++ "dazzle-piano: cannot save {s}: {s}\n", .{ path, @errorName(err) });
            p.setNotice("{s} was not saved: {s}", .{ std.fs.path.basename(path), tunes.describeSaveError(err) });
            return;
        };
        p.keepPath(path);
        p.setNotice("Saved {s} with your files", .{p.tuneName()});
    }

    /// The tunes there are now, for the Open menu.
    fn listTunes(p: *Piano) void {
        p.list = .load(p.tunes_dir);
        for (0..p.list.len) |i| p.opens[i] = .{ .piano = p, .which = i };
    }

    /// Lists the tunes there are and opens the menu to choose one from.
    fn openMenu(p: *Piano) void {
        p.listTunes();
        var items: [tunes.max_listed]kete.MenuItem = undefined;
        for (0..p.list.len) |i| items[i] = .{
            .label = p.list.name(i),
            .leading_icon = .music_note,
            .on_press = .of(&p.opens[i], OpenOne.press),
        };
        if (p.list.len == 0) {
            items[0] = .{ .label = "No tunes saved yet", .enabled = false };
            return p.open_from.openMenu(items[0..1]);
        }
        p.open_from.openMenu(items[0..p.list.len]);
    }

    /// Opens tune `which` of those the menu listed.
    fn openTune(p: *Piano, which: usize) void {
        var buf: [512]u8 = undefined;
        const path = p.list.path(p.tunes_dir, which, &buf) orelse return;
        const name = p.list.name(which);
        p.stopPlaying();
        p.recorder = null;
        tunes.open(path, &p.score) catch |err| {
            print(sys.log_warning ++ "dazzle-piano: cannot open {s}: {s}\n", .{ path, @errorName(err) });
            p.setNotice("{s} could not be opened: {s}", .{ name, tunes.describeOpenError(err) });
            return;
        };
        p.selected = null;
        p.keepPath(path);
        p.setNotice("Opened {s}", .{name});
    }

    /// The tune Files (or the command line) started it with.
    fn openPath(p: *Piano, path: [:0]const u8) void {
        tunes.open(path, &p.score) catch |err| {
            print(sys.log_warning ++ "dazzle-piano: cannot open {s}: {s}\n", .{ path, @errorName(err) });
            p.setNotice("{s} could not be opened: {s}", .{ std.fs.path.basename(path), tunes.describeOpenError(err) });
            return;
        };
        p.keepPath(path);
    }

    /// The keys that work the sheet: the note picked is moved, made longer
    /// or shorter, and removed; Space plays.
    fn key(p: *Piano, k: kete.Event.Key) bool {
        switch (k.key) {
            .space => {
                if (k.pressed) p.play();
                return true;
            },
            .s => {
                if (!k.ctrl) return false;
                if (k.pressed) p.save();
                return true;
            },
            .delete, .backspace => {
                if (k.pressed) p.remove();
                return true;
            },
            .up, .down => {
                const by: i32 = if (k.key == .up) 1 else -1;
                if (k.pressed) p.move(by * @as(i32, if (k.shift) 12 else 1));
                return true;
            },
            .left, .right => {
                if (k.pressed) p.step(k.key == .right);
                return true;
            },
            .minus, .keypad_minus => {
                if (k.pressed) p.shorter();
                return true;
            },
            .equal, .keypad_plus => {
                if (k.pressed) p.longer();
                return true;
            },
            else => return false,
        }
    }
};

/// One tune in the Open menu: what its item does when it is pressed.
const OpenOne = struct {
    piano: *Piano,
    which: usize,

    fn press(o: *OpenOne) void {
        o.piano.openTune(o.which);
    }
};

/// The Open button, which keeps where it is so that its menu opens below
/// it (the menu is made when it is pressed, from the tunes there are then).
const OpenButton = struct {
    piano: *Piano,

    pub const State = struct { anchor: kete.WidgetAnchor = .{} };

    pub fn build(self: *const OpenButton, cx: *kete.BuildContext, state: *State) kete.Widget {
        state.anchor = cx.anchor();
        self.piano.open_from = state.anchor;
        return cx.make(kete.IconButton{
            .icon = .folder_open,
            .on_press = .of(self.piano, Piano.openMenu),
        });
    }
};

const Root = struct {
    piano: *Piano,

    pub fn build(self: *const Root, cx: *kete.BuildContext) kete.Widget {
        const p = self.piano;
        p.tick();
        // A take and a playback go on between frames: keep them coming.
        if (p.recorder != null or p.player != null) cx.requestFrame();
        const recording = p.recorder != null;
        const playing = p.player != null;
        const picked = if (p.selected) |i| if (i < p.score.len) p.score.at(i) else null else null;
        var name_buf: [8]u8 = undefined;
        const sounding = if (p.last) |n| keyboard.name(n, &name_buf) else "";
        return cx.make(kete.KeyHandler{
            .on_key = .of(p, Piano.key),
            .child = cx.make(kete.MidiHandler{
                .on_midi = .of(p, Piano.midi),
                .child = cx.make(kete.Padding{ .padding = .all(16), .child = cx.make(kete.Column{
                    .spacing = 12,
                    .cross_axis_alignment = .stretch,
                    .children = cx.makeAll(.{
                        kete.Row{
                            .spacing = 8,
                            .children = cx.makeAll(.{
                                kete.FilledButton{
                                    .label = if (recording) "Stop" else "Record",
                                    .icon = if (recording) .stop else .fiber_manual_record,
                                    .on_press = .of(p, Piano.record),
                                },
                                kete.TonalButton{
                                    .label = if (playing) "Stop" else "Play",
                                    .icon = if (playing) .stop else .play_arrow,
                                    .on_press = if (p.score.len > 0) .of(p, Piano.play) else null,
                                },
                                kete.Tooltip{ .text = "Start a new tune", .child = cx.make(kete.IconButton{
                                    .icon = .note_add,
                                    .on_press = if (p.score.len > 0 or p.path != null) .of(p, Piano.clear) else null,
                                }) },
                                kete.Tooltip{ .text = "Open a tune", .child = cx.make(OpenButton{ .piano = p }) },
                                kete.Tooltip{ .text = "Save with your files (Ctrl+S)", .child = cx.make(kete.IconButton{
                                    .icon = .save,
                                    .on_press = if (p.score.len > 0) .of(p, Piano.save) else null,
                                }) },
                                kete.Expanded{ .child = cx.make(kete.Padding{
                                    .padding = .symmetric(8, 0),
                                    .child = cx.make(kete.Text{ .text = status(cx, p, picked), .ellipsis = true, .wrap = false }),
                                }) },
                                kete.Row{
                                    .fill = false,
                                    .spacing = 4,
                                    // Only with a note picked: they work on it.
                                    .children = if (picked != null) cx.makeAll(.{
                                        kete.Tooltip{ .text = "Shorter (−)", .child = cx.make(kete.TextButton{
                                            .label = "Shorter",
                                            .on_press = .of(p, Piano.shorter),
                                        }) },
                                        kete.Tooltip{ .text = "Longer (+)", .child = cx.make(kete.TextButton{
                                            .label = "Longer",
                                            .on_press = .of(p, Piano.longer),
                                        }) },
                                        kete.Tooltip{ .text = "Remove (Delete)", .child = cx.make(kete.TextButton{
                                            .label = "Remove",
                                            .on_press = .of(p, Piano.remove),
                                        }) },
                                    }) else &.{},
                                },
                                kete.Text{ .text = cx.fmt("{s}", .{sounding}), .style = .{ .size = 20 } },
                                kete.Text{ .text = if (p.sustain) "Sustain" else "" },
                            }),
                        },
                        kete.Expanded{ .flex = 2, .child = cx.make(sheet.Sheet{
                            .score = &p.score,
                            .selected = p.selected,
                            .playhead = p.playhead(),
                            .on_select = .of(p, Piano.select),
                            .on_change = .of(p, Piano.change),
                        }) },
                        kete.Expanded{ .flex = 3, .child = cx.make(keyboard.Keyboard{
                            .held = p.held,
                            .on_note = .of(p, Piano.note),
                        }) },
                    }),
                }) }),
            }),
        });
    }
};

/// What the sheet is doing, what was done last, or what to do with it.
fn status(cx: *kete.BuildContext, p: *const Piano, picked: ?score.Note) []const u8 {
    if (p.notice().len > 0) return p.notice();
    if (p.recorder != null) return "Recording: play the keys";
    if (p.player != null) return "Playing";
    if (picked) |n| {
        var buf: [8]u8 = undefined;
        return cx.fmt("{s}, {s}: drag it, or move it with the arrow keys", .{
            keyboard.name(n.pitch, &buf),
            score.lengthName(n.len),
        });
    }
    if (p.score.len == 0) return "Record what you play, on the keys or a MIDI instrument: connect one in Settings, Bluetooth";
    if (p.path != null) return cx.fmt("{s} · press a note to change it; Space plays", .{p.tuneName()});
    return "Press a note to change it; Space plays";
}

pub fn main(init: std.process.Init) !void {
    sys.logToKmsgIfStderr();
    // The tune to open, if Files (or the command line) gave one.
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const opening: ?[:0]const u8 = if (args.next()) |a| std.mem.span(a.ptr) else null;
    const sound = try std.heap.page_allocator.create(Sound);
    sound.* = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 64 * 1024 }, Sound.run, .{sound});
    thread.detach();

    var piano: Piano = .{ .sound = sound };
    if (opening) |path| piano.openPath(path);
    const root: Root = .{ .piano = &piano };
    var host: kete_vc4.Host = undefined;
    try host.init(std.heap.page_allocator, init.io, init.minimal.environ, .{ .app_id = "dazzle-piano", .midi = true });
    defer host.deinit();
    _ = try host.app.openWindow(.{ .title = "Piano", .root = .of(&root), .size = .{ 1000, 620 }, .on_close_request = .close });
    while (try host.step(std.time.ns_per_s)) {}
}

/// The sizes the window is tried at: the one it opens with, a small
/// screen, and a large one.
const test_sizes = [_][2]u32{ .{ 1000, 620 }, .{ 800, 420 }, .{ 1280, 800 }, .{ 1920, 1080 } };

fn overflows(node: *kete.WidgetNode) bool {
    if (node.overflow.any()) return true;
    for (node.children.items) |ch| if (overflows(ch)) return true;
    return false;
}

test "a take is written down, changed, played back and removed, and the window fits" {
    const testing = std.testing;
    const f = try kete.font.Font.init(@embedFile("FiraSans-Regular.ttf"));
    const u = try kete.ui.WindowUi.create(testing.allocator, testing.io, &f);
    defer u.destroy();
    var sound: Sound = .{};
    var piano: Piano = .{ .sound = &sound };
    const root: Root = .{ .piano = &piano };
    for (test_sizes, 0..) |size, i| {
        u.frame(size[0], size[1], i, root);
        try testing.expect(!overflows(u.root.?));
    }

    // What is played while recording is written down.
    piano.record();
    _ = piano.note(.{ .note = 60, .velocity = 90 });
    _ = piano.note(.{ .note = 60, .velocity = 0 });
    _ = piano.note(.{ .note = 48, .velocity = 90 });
    piano.record();
    try testing.expectEqual(@as(usize, 2), piano.score.len);
    try testing.expectEqual(@as(u7, 60), piano.score.at(0).pitch);
    // The sheet shows it, at every size.
    for (test_sizes, 0..) |size, i| {
        u.frame(size[0], size[1], test_sizes.len + i, root);
        try testing.expect(!overflows(u.root.?));
    }

    // With a note picked the toolbar says the most, and still fits.
    piano.select(0);
    piano.setNotice("Saved Tune 10.mid with your files", .{});
    for (test_sizes, 0..) |size, i| {
        u.frame(size[0], size[1], 2 * test_sizes.len + i, root);
        try testing.expect(!overflows(u.root.?));
    }
    piano.notice_len = 0;

    // The note picked is moved and made longer.
    piano.move(2);
    try testing.expectEqual(@as(u7, 62), piano.score.at(0).pitch);
    const was = piano.score.at(0).len;
    piano.longer();
    try testing.expect(piano.score.at(0).len > was);
    piano.shorter();
    try testing.expectEqual(was, piano.score.at(0).len);

    // Played back, the notes sound and their keys light up.
    piano.play();
    piano.tick();
    try testing.expect(piano.held[62]);
    piano.play();
    try testing.expect(!piano.held[62]);
    try testing.expectEqual(null, piano.player);

    // Saved with the user's files, as a tune of its own.
    var dir_buf: [64]u8 = undefined;
    const dir = std.mem.printSentinel(&dir_buf, "/tmp/dazzle-piano-app-{d}", .{std.os.linux.getpid()}, 0) catch unreachable;
    sys.files.removeTree(dir);
    _ = std.os.linux.mkdir(dir, 0o755);
    defer sys.files.removeTree(dir);
    piano.tunes_dir = dir;
    piano.save();
    try testing.expect(piano.path != null);
    try testing.expectEqualStrings("Tune 1.mid", piano.tuneName());
    try testing.expect(std.mem.startsWith(u8, piano.notice(), "Saved Tune 1.mid"));
    const saved = piano.score.len;

    // Started again: the score is empty and the next tune is a new one.
    piano.clear();
    try testing.expectEqual(@as(usize, 0), piano.score.len);
    try testing.expectEqual(null, piano.path);
    // Opened again: the notes are back, from the tune the menu lists.
    piano.listTunes();
    try testing.expectEqual(@as(usize, 1), piano.list.len);
    try testing.expectEqualStrings("Tune 1.mid", piano.list.name(0));
    piano.openTune(0);
    try testing.expectEqual(saved, piano.score.len);
    try testing.expectEqualStrings("Tune 1.mid", piano.tuneName());
    // Saved again over the same tune, not beside it.
    piano.save();
    piano.listTunes();
    try testing.expectEqual(@as(usize, 1), piano.list.len);
    for (test_sizes, 0..) |size, i| {
        u.frame(size[0], size[1], 3 * test_sizes.len + i, root);
        try testing.expect(!overflows(u.root.?));
    }
    piano.select(0);

    // The note picked is removed.
    piano.remove();
    try testing.expectEqual(@as(usize, 1), piano.score.len);
    try testing.expectEqual(null, piano.selected);
    piano.clear();
    try testing.expectEqual(@as(usize, 0), piano.score.len);
}
