//! A piano keyboard on the screen: its keys light up as they are played,
//! and play when pressed (and slid along, from key to key).

const std = @import("std");
const kete = @import("kete");

/// A key pressed (`velocity` over 0) or let go (0).
pub const Note = struct { note: u7, velocity: u7 };

/// How hard a key on the screen is played.
const screen_velocity = 90;

pub const Keyboard = struct {
    /// The lowest key and the highest: white keys, so that it starts and
    /// ends square.
    lowest: u7 = 36,
    highest: u7 = 96,
    /// The keys down (by note number), lit.
    held: [128]bool,
    on_note: kete.Handler(Note),

    pub const State = struct {
        /// The key the pointer holds down.
        pointer: ?u7 = null,
    };

    pub fn layout(_: *const Keyboard, _: *kete.WidgetNode, c: kete.Constraints) kete.Size {
        return c.constrain(.{
            .w = if (std.math.isFinite(c.max_w)) c.max_w else 960,
            .h = if (std.math.isFinite(c.max_h)) c.max_h else 240,
        });
    }

    pub fn minSize(_: *const Keyboard, _: *kete.WidgetNode, c: kete.Constraints) kete.Size {
        return c.constrain(.{ .w = 240, .h = 80 });
    }

    pub fn paint(self: *const Keyboard, n: *kete.WidgetNode, p: *kete.Painter) void {
        const t = n.theme();
        const c = p.canvas();
        const g = self.geometry(n.size);
        if (g.white_w <= 0) return;
        const lit = t.primary;
        var note: u8 = self.lowest;
        while (note <= self.highest) : (note += 1) if (!isBlack(note)) {
            const r = g.key(@intCast(note));
            c.fillRoundedRect(r, .{ .bl = 4, .br = 4 }, if (self.held[note]) lit else kete.Color.argb(0xfff2f0ec));
            c.fillRect(.{ .x = r.x + r.w - 1, .y = 0, .w = 1, .h = r.h }, kete.Color.argb(0xff9a9690));
        };
        note = self.lowest;
        while (note <= self.highest) : (note += 1) if (isBlack(note)) {
            const r = g.key(@intCast(note));
            c.fillRoundedRect(r, .{ .bl = 3, .br = 3 }, if (self.held[note]) lit else kete.Color.argb(0xff1c1b1a));
        };
        // Middle C, marked.
        if (60 >= self.lowest and 60 <= self.highest) {
            const r = g.key(60);
            c.fillCircle(.{ r.x + r.w / 2, r.h - 14 }, 4, kete.Color.argb(0xff9a9690));
        }
    }

    pub fn event(self: *const Keyboard, n: *kete.WidgetNode, e: kete.Event) bool {
        const st = n.state(State);
        switch (e) {
            .press => |pr| {
                if (pr.button != .left) return false;
                const note = self.geometry(n.size).at(self, pr.pos) orelse return false;
                st.pointer = note;
                _ = self.on_note.call(.{ .note = note, .velocity = screen_velocity });
                n.ui.needs_frame = true;
                return true;
            },
            .motion => |pos| {
                const was = st.pointer orelse return false;
                const note = self.geometry(n.size).at(self, pos) orelse return true;
                if (note == was) return true;
                _ = self.on_note.call(.{ .note = was, .velocity = 0 });
                _ = self.on_note.call(.{ .note = note, .velocity = screen_velocity });
                st.pointer = note;
                n.ui.needs_frame = true;
                return true;
            },
            .release => |rel| {
                if (rel.button != .left) return false;
                const was = st.pointer orelse return false;
                st.pointer = null;
                _ = self.on_note.call(.{ .note = was, .velocity = 0 });
                n.ui.needs_frame = true;
                return true;
            },
            else => return false,
        }
    }

    fn geometry(self: *const Keyboard, size: kete.Size) Geometry {
        const whites = whiteIndex(self.highest) - whiteIndex(self.lowest) + 1;
        return .{ .first = whiteIndex(self.lowest), .white_w = size.w / @as(f32, @floatFromInt(whites)), .h = size.h };
    }
};

const Geometry = struct {
    /// The lowest key's place among all white keys.
    first: u32,
    white_w: f32,
    h: f32,

    fn key(g: Geometry, note: u7) kete.Rect {
        const x = @as(f32, @floatFromInt(whiteIndex(note) - g.first)) * g.white_w;
        if (!isBlack(note)) return .{ .x = x, .y = 0, .w = g.white_w, .h = g.h };
        // Between the white key below it and the one above.
        const w = g.white_w * 0.6;
        return .{ .x = x + g.white_w - w / 2, .y = 0, .w = w, .h = g.h * 0.62 };
    }

    /// The key at `pos`: a black key over the white ones.
    fn at(g: Geometry, kb: *const Keyboard, pos: kete.Point) ?u7 {
        if (pos[1] < 0 or pos[1] >= g.h) return null;
        var white: ?u7 = null;
        var note: u8 = kb.lowest;
        while (note <= kb.highest) : (note += 1) {
            const r = g.key(@intCast(note));
            if (pos[0] < r.x or pos[0] >= r.x + r.w or pos[1] >= r.y + r.h) continue;
            if (isBlack(note)) return @intCast(note);
            white = @intCast(note);
        }
        return white;
    }
};

pub fn isBlack(note: u8) bool {
    return switch (note % 12) {
        1, 3, 6, 8, 10 => true,
        else => false,
    };
}

/// The white keys below `note` (a black key counts with the white below it).
fn whiteIndex(note: u8) u32 {
    const in_octave = [12]u32{ 0, 0, 1, 1, 2, 3, 3, 4, 4, 5, 5, 6 };
    return @as(u32, note / 12) * 7 + in_octave[note % 12];
}

/// A note's name: "C4", "F♯3".
pub fn name(note: u7, buf: []u8) []const u8 {
    const names = [_][]const u8{ "C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B" };
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[note % 12], @as(i8, @intCast(note / 12)) - 1 }) catch "";
}

test "keys are found where they are drawn, black over white" {
    const kb: Keyboard = .{ .lowest = 60, .highest = 71, .held = @splat(false), .on_note = undefined };
    const g = kb.geometry(.{ .w = 700, .h = 200 });
    try std.testing.expectEqual(@as(f32, 100), g.white_w);
    try std.testing.expectEqual(@as(?u7, 60), g.at(&kb, .{ 10, 180 }));
    try std.testing.expectEqual(@as(?u7, 61), g.at(&kb, .{ 100, 50 }));
    try std.testing.expectEqual(@as(?u7, 62), g.at(&kb, .{ 150, 50 }));
    try std.testing.expectEqual(@as(?u7, 64), g.at(&kb, .{ 230, 50 }));
    try std.testing.expectEqual(@as(?u7, 65), g.at(&kb, .{ 310, 50 }));
    try std.testing.expectEqual(@as(?u7, 71), g.at(&kb, .{ 690, 190 }));
    try std.testing.expectEqual(null, g.at(&kb, .{ 690, 250 }));
}

test "note names" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("C4", name(60, &buf));
    try std.testing.expectEqualStrings("A♯0", name(22, &buf));
}
