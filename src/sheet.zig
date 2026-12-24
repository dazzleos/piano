//! The score as sheet music: two staves with a treble and a bass clef,
//! the notes written where they are played and as long as they are held,
//! with the playhead moving along while it records or plays. A note is
//! picked by pressing it, and dragged to change its pitch and when it is
//! played.

const std = @import("std");
const kete = @import("kete");
const score = @import("score.zig");

const Point = kete.Point;

/// A note dragged: which, and where it lands.
pub const Change = struct { index: usize, pitch: u7, start: u32 };

pub const Sheet = struct {
    /// What is written down.
    score: *const score.Score,
    /// The note picked, if any (an index into the score).
    selected: ?usize = null,
    /// Where the playhead is, in steps, while recording or playing.
    playhead: ?f32 = null,
    /// A note was picked (or none: pressed where there is no note).
    on_select: kete.ValueCallback(?usize),
    /// A note was dragged somewhere else on the staff.
    on_change: kete.ValueCallback(Change),

    pub const State = struct {
        /// The first step shown.
        scroll: f32 = 0,
        /// The note being dragged up and down.
        dragging: ?usize = null,
        /// The note picked when it was last painted: when another is
        /// picked with the keys, it is brought into view.
        shown: ?usize = null,
    };

    pub fn layout(_: *const Sheet, _: *kete.WidgetNode, c: kete.Constraints) kete.Size {
        return c.constrain(.{
            .w = if (std.math.isFinite(c.max_w)) c.max_w else 800,
            .h = if (std.math.isFinite(c.max_h)) c.max_h else 190,
        });
    }

    pub fn minSize(_: *const Sheet, _: *kete.WidgetNode, c: kete.Constraints) kete.Size {
        return c.constrain(.{ .w = 240, .h = 100 });
    }

    pub fn paint(self: *const Sheet, n: *kete.WidgetNode, p: *kete.Painter) void {
        const st = n.state(State);
        const t = n.theme();
        const visible = self.geometry(n.size, st.scroll).steps(n.size.w);
        // A note picked with the keys comes into view.
        if (self.selected) |i| if (i != st.shown and i < self.score.len) {
            const at: f32 = @floatFromInt(self.score.at(i).start);
            if (at < st.scroll or at > st.scroll + visible * 0.95) st.scroll = @max(at - visible * 0.3, 0);
        };
        st.shown = self.selected;
        // While it records or plays, it follows the playhead.
        if (self.playhead) |at| {
            if (at < st.scroll or at > st.scroll + visible * 0.9) {
                st.scroll = @max(at - visible * 0.3, 0);
            }
        }
        const g = self.geometry(n.size, st.scroll);
        const c = p.canvas();
        const ink = t.on_surface;
        const faint = t.outline_variant;

        for ([2]score.Staff{ .treble, .bass }) |staff| {
            for (0..5) |line| {
                c.fillRect(.{ .x = 2, .y = g.lineY(staff, line), .w = n.size.w - 4, .h = 1 }, faint);
            }
        }
        // The brace joining the staves, and the line that starts them.
        const top = g.lineY(.treble, 0);
        const bottom = g.lineY(.bass, 4);
        c.fillRect(.{ .x = 2, .y = top, .w = 2, .h = bottom - top + 1 }, ink);
        trebleClef(c, 8 + 1.8 * g.sp, g.y(67), g.sp, ink);
        bassClef(c, 8 + 1.4 * g.sp, g.y(53), g.sp, ink);

        // The bars, counted from the start of the score.
        const clip = p.clipTo(.{ .x = g.left, .y = 0, .w = n.size.w - g.left, .h = n.size.h });
        defer p.restoreClip(clip);
        var bar: u32 = @intFromFloat(@floor(g.from / score.steps_per_bar) * score.steps_per_bar);
        while (g.x(@floatFromInt(bar)) < n.size.w) : (bar += score.steps_per_bar) {
            if (bar > 0) {
                c.fillRect(.{ .x = @round(g.x(@floatFromInt(bar))) - 0.5, .y = top, .w = 1, .h = bottom - top + 1 }, faint);
            }
        }

        self.paintNotes(&g, n.size, c, t);

        if (self.playhead) |at| {
            const x = @round(g.x(at));
            if (x >= g.left) c.fillRect(.{ .x = x, .y = top - g.sp, .w = 2, .h = bottom - top + 2 * g.sp }, t.primary);
        }
    }

    /// The notes: those sounding together with the same length share a
    /// stem, as a chord.
    fn paintNotes(self: *const Sheet, g: *const Geometry, size: kete.Size, c: *kete.gfx.Canvas, t: *const kete.Theme) void {
        const notes = self.score.items();
        const last_step = g.from + g.steps(size.w);
        var i: usize = 0;
        while (i < notes.len) {
            // The notes that start together.
            var j = i;
            while (j < notes.len and notes[j].start == notes[i].start) j += 1;
            defer i = j;
            if (@as(f32, @floatFromInt(notes[i].start)) > last_step) break;
            if (@as(f32, @floatFromInt(notes[i].end())) < g.from) continue;
            // Each chord in them: the notes of one staff and one length.
            var drawn: [32]bool = @splat(false);
            for (i..j) |a| {
                if (a - i < drawn.len and drawn[a - i]) continue;
                var chord: [16]usize = undefined;
                var len: usize = 0;
                for (a..j) |b| {
                    if (notes[b].len != notes[a].len) continue;
                    if (score.staffOf(notes[b].pitch) != score.staffOf(notes[a].pitch)) continue;
                    if (b - i < drawn.len) drawn[b - i] = true;
                    if (len < chord.len) {
                        chord[len] = b;
                        len += 1;
                    }
                }
                self.paintChord(g, c, t, chord[0..len]);
            }
        }
    }

    fn paintChord(self: *const Sheet, g: *const Geometry, c: *kete.gfx.Canvas, t: *const kete.Theme, chord: []const usize) void {
        const notes = self.score.items();
        const first = notes[chord[0]];
        const staff = score.staffOf(first.pitch);
        const sp = g.sp;
        const x = g.x(@floatFromInt(first.start)) + 0.9 * sp;
        var high = g.y(first.pitch);
        var low = high;
        for (chord) |k| {
            high = @min(high, g.y(notes[k].pitch));
            low = @max(low, g.y(notes[k].pitch));
        }
        // The stem goes up from the lowest note, unless the chord sits
        // above the middle line.
        const middle = g.lineY(staff, 2);
        const up = (high + low) / 2 >= middle;
        const ink = t.on_surface;

        for (chord) |k| {
            const note = notes[k];
            const y = g.y(note.pitch);
            const picked = self.selected == k;
            const color = if (picked) t.primary else ink;
            // Lines through notes above or below the staff.
            var line = g.lineY(staff, 0) - sp;
            while (line >= y - 0.1) : (line -= sp) {
                c.fillRect(.{ .x = x - 1.1 * sp, .y = @round(line), .w = 2.2 * sp, .h = 1 }, ink);
            }
            line = g.lineY(staff, 4) + sp;
            while (line <= y + 0.1) : (line += sp) {
                c.fillRect(.{ .x = x - 1.1 * sp, .y = @round(line), .w = 2.2 * sp, .h = 1 }, ink);
            }
            if (picked) c.fillRoundedRect(.{
                .x = x - 1.1 * sp,
                .y = y - 0.9 * sp,
                .w = 2.2 * sp,
                .h = 1.8 * sp,
            }, .all(0.5 * sp), t.primary.withAlpha(0.16));
            head(c, x, y, sp, note.len >= 8, color);
            if (score.isSharp(note.pitch)) sharp(c, x - 1.7 * sp, y, sp, color);
            if (score.isDotted(note.len)) {
                const above = @mod(y - g.lineY(staff, 0), sp) < sp / 4;
                c.fillCircle(.{ x + 1.15 * sp, y - if (above) sp / 2 else 0 }, 0.14 * sp, color);
            }
        }
        if (first.len < 16) {
            const from: f32 = if (up) low else high;
            const to: f32 = if (up) high - 3.3 * sp else low + 3.3 * sp;
            const stem_x = if (up) x + 0.68 * sp else x - 0.68 * sp;
            c.fillRect(.{
                .x = stem_x - 0.6,
                .y = @min(from, to),
                .w = 1.2,
                .h = @abs(to - from),
            }, ink);
            // A flag for an eighth, two for a sixteenth.
            if (first.len <= 3) flag(c, stem_x, to, sp, up, ink);
            if (first.len == 1) flag(c, stem_x, to + (if (up) 0.75 * sp else -0.75 * sp), sp, up, ink);
        }
    }

    pub fn event(self: *const Sheet, n: *kete.WidgetNode, e: kete.Event) bool {
        const st = n.state(State);
        const g = self.geometry(n.size, st.scroll);
        switch (e) {
            .press => |pr| {
                if (pr.button != .left) return false;
                const found = self.noteAt(&g, pr.pos);
                st.dragging = found;
                self.on_select.call(found);
                n.ui.needs_frame = true;
                return true;
            },
            .motion => |pos| {
                const i = st.dragging orelse return false;
                if (i >= self.score.len) return true;
                const was = self.score.at(i);
                // Up and down the staff by white keys, along it by steps.
                const staff = g.staffAt(pos[1]);
                const pitch = score.pitchAt(g.placeAt(staff, pos[1]));
                const start = g.stepAt(pos[0] - 0.9 * g.sp);
                if (pitch != was.pitch or start != was.start) {
                    self.on_change.call(.{ .index = i, .pitch = pitch, .start = start });
                    n.ui.needs_frame = true;
                }
                return true;
            },
            .release => |rel| {
                if (rel.button != .left) return false;
                st.dragging = null;
                return true;
            },
            .scroll => |s| {
                const was = st.scroll;
                st.scroll = std.math.clamp(st.scroll + (s.dx + s.dy) / g.step_w, 0, self.lastScroll(n.size));
                if (st.scroll != was) n.ui.needs_frame = true;
                return st.scroll != was;
            },
            else => return false,
        }
    }

    pub fn cursor(self: *const Sheet, n: *kete.WidgetNode, pos: Point) ?kete.PointerCursor {
        const g = self.geometry(n.size, n.state(State).scroll);
        return if (self.noteAt(&g, pos) != null) .grab else null;
    }

    /// The note at `pos`, if any: the nearest of those it is on.
    fn noteAt(self: *const Sheet, g: *const Geometry, pos: Point) ?usize {
        var found: ?usize = null;
        var nearest: f32 = std.math.floatMax(f32);
        for (self.score.items(), 0..) |note, i| {
            const x = g.x(@floatFromInt(note.start)) + 0.9 * g.sp;
            const y = g.y(note.pitch);
            if (@abs(pos[0] - x) > 0.9 * g.sp or @abs(pos[1] - y) > 0.6 * g.sp) continue;
            const d = @abs(pos[1] - y);
            if (d < nearest) {
                nearest = d;
                found = i;
            }
        }
        return found;
    }

    /// How far it can be scrolled: a bar past the end of the score.
    fn lastScroll(self: *const Sheet, size: kete.Size) f32 {
        const g = self.geometry(size, 0);
        const end: f32 = @floatFromInt(self.score.endStep() + score.steps_per_bar);
        return @max(end - g.steps(size.w), 0);
    }

    fn geometry(_: *const Sheet, size: kete.Size, scroll: f32) Geometry {
        // The two staves and the gap between them, with room for a few
        // notes above and below.
        const sp = std.math.clamp(size.h / 20, 5, 11);
        const top = @round((size.h - 14 * sp) / 2);
        return .{
            .sp = sp,
            .treble = top,
            .bass = top + 10 * sp,
            .left = @round(10 + 4.8 * sp),
            .step_w = 0.85 * sp,
            .from = scroll,
        };
    }
};

/// Where everything is drawn: the staves up and down, the steps across.
const Geometry = struct {
    /// The gap between two lines of a staff.
    sp: f32,
    /// The top line of each staff.
    treble: f32,
    bass: f32,
    /// Where the music starts, after the clefs.
    left: f32,
    /// How wide a step (a sixteenth) is.
    step_w: f32,
    /// The first step shown.
    from: f32,

    /// The place on a staff of its bottom line: E4 on the treble staff, G2
    /// on the bass.
    const bottom_place = [2]u32{ score.place(64), score.place(43) };

    fn lineY(g: Geometry, staff: score.Staff, line: usize) f32 {
        const top = switch (staff) {
            .treble => g.treble,
            .bass => g.bass,
        };
        return @round(top + @as(f32, @floatFromInt(line)) * g.sp);
    }

    /// Where a pitch is written, up and down its staff.
    fn y(g: Geometry, pitch: u7) f32 {
        const staff = score.staffOf(pitch);
        const from: i64 = bottom_place[@intFromEnum(staff)];
        const up: f32 = @floatFromInt(@as(i64, score.place(pitch)) - from);
        return g.lineY(staff, 4) - up * g.sp / 2;
    }

    /// Which staff a point up or down the sheet belongs to.
    fn staffAt(g: Geometry, at: f32) score.Staff {
        const between = (g.lineY(.treble, 4) + g.lineY(.bass, 0)) / 2;
        return if (at < between) .treble else .bass;
    }

    /// The place on `staff` nearest to a point up or down the sheet.
    fn placeAt(g: Geometry, staff: score.Staff, at: f32) i32 {
        const up = @round((g.lineY(staff, 4) - at) * 2 / g.sp);
        return @as(i32, @intCast(bottom_place[@intFromEnum(staff)])) + @as(i32, @intFromFloat(up));
    }

    fn x(g: Geometry, step: f32) f32 {
        return g.left + (step - g.from) * g.step_w;
    }

    /// The step nearest a point across the sheet (what `x` undoes, for a
    /// note dragged along).
    fn stepAt(g: Geometry, at: f32) u32 {
        const step = @round((at - g.left) / g.step_w + g.from);
        return if (step <= 0) 0 else @intFromFloat(step);
    }

    /// How many steps fit in `width`.
    fn steps(g: Geometry, width: f32) f32 {
        return @max(width - g.left, 0) / g.step_w;
    }
};

/// A note's head: an oval leaning up to the right, filled for a quarter
/// note and shorter, hollow for a half note and longer.
fn head(c: *kete.gfx.Canvas, x: f32, y: f32, sp: f32, hollow: bool, color: kete.Color) void {
    var outer: [24]Point = undefined;
    oval(&outer, x, y, 0.72 * sp, 0.52 * sp);
    if (!hollow) return c.fillPolygon(&outer, color);
    var inner: [24]Point = undefined;
    oval(&inner, x, y, 0.42 * sp, 0.24 * sp);
    const rings = [_][]const Point{ &outer, &inner };
    c.fillPath(&rings, color);
}

/// An oval `rx` by `ry` about (`x`, `y`), leaning up to the right as a
/// note's head does.
fn oval(out: []Point, x: f32, y: f32, rx: f32, ry: f32) void {
    const lean = -0.35;
    for (out, 0..) |*q, i| {
        const a = @as(f32, @floatFromInt(i)) * 2 * std.math.pi / @as(f32, @floatFromInt(out.len));
        const ox = rx * @cos(a);
        const oy = ry * @sin(a);
        q.* = .{ x + ox * @cos(lean) - oy * @sin(lean), y + ox * @sin(lean) + oy * @cos(lean) };
    }
}

/// The flag of an eighth note or a sixteenth, at the end of its stem.
fn flag(c: *kete.gfx.Canvas, x: f32, tip: f32, sp: f32, up: bool, color: kete.Color) void {
    const d: f32 = if (up) 1 else -1;
    var pen: Pen = .{};
    pen.move(.{ x, tip });
    pen.curveTo(.{ x + 0.9 * sp, tip + d * 0.5 * sp }, .{ x + 0.8 * sp, tip + d * 1.1 * sp }, .{ x + 0.35 * sp, tip + d * 1.7 * sp }, 8);
    pen.curveTo(.{ x + 0.95 * sp, tip + d * 1.0 * sp }, .{ x + 0.5 * sp, tip + d * 0.35 * sp }, .{ x, tip + d * 0.5 * sp }, 8);
    c.fillPolygon(pen.path(), color);
}

/// A sharp before a note: two uprights and two bars leaning up.
fn sharp(c: *kete.gfx.Canvas, x: f32, y: f32, sp: f32, color: kete.Color) void {
    const w = 0.22 * sp;
    c.fillRect(.{ .x = x - w, .y = y - 0.85 * sp, .w = @max(1, 0.1 * sp), .h = 1.7 * sp }, color);
    c.fillRect(.{ .x = x + w, .y = y - 1.0 * sp, .w = @max(1, 0.1 * sp), .h = 1.7 * sp }, color);
    for ([2]f32{ -0.35, 0.3 }) |at| {
        const bar = y + at * sp;
        c.fillPolygon(&.{
            .{ x - 0.45 * sp, bar + 0.1 * sp },
            .{ x + 0.45 * sp, bar - 0.12 * sp },
            .{ x + 0.45 * sp, bar + 0.1 * sp },
            .{ x - 0.45 * sp, bar + 0.32 * sp },
        }, color);
    }
}

/// The treble clef: in one stroke, a spiral about the G line, up across
/// its own stem and over the staff, then down the stem to the tail below.
fn trebleClef(c: *kete.gfx.Canvas, x: f32, g_line: f32, sp: f32, color: kete.Color) void {
    var pen: Pen = .{};
    // The spiral about the G line, from its inner end out to the right.
    const turns = 2.0 * std.math.pi;
    const steps = 44;
    for (0..steps + 1) |i| {
        const a = turns * @as(f32, @floatFromInt(i)) / steps;
        const r = 0.22 * sp * @exp(0.283 * a);
        const q: Point = .{ x + r * @cos(a), g_line - r * @sin(a) };
        if (i == 0) pen.move(q) else pen.lineTo(q);
    }
    // Up across its own stem, and over the top of the staff.
    pen.curveTo(
        .{ x + 1.35 * sp, g_line - 1.3 * sp },
        .{ x - 0.65 * sp, g_line - 2.0 * sp },
        .{ x - 0.8 * sp, g_line - 2.9 * sp },
        12,
    );
    pen.curveTo(
        .{ x - 0.95 * sp, g_line - 3.75 * sp },
        .{ x - 0.1 * sp, g_line - 4.2 * sp },
        .{ x + 0.35 * sp, g_line - 3.6 * sp },
        12,
    );
    // The hook at the top, turning back down.
    pen.curveTo(
        .{ x + 0.6 * sp, g_line - 3.2 * sp },
        .{ x + 0.35 * sp, g_line - 2.9 * sp },
        .{ x + 0.12 * sp, g_line - 2.5 * sp },
        8,
    );
    // Down through the spiral, and the tail below the staff.
    pen.curveTo(
        .{ x + 0.1 * sp, g_line - 1.0 * sp },
        .{ x + 0.05 * sp, g_line + 1.0 * sp },
        .{ x - 0.05 * sp, g_line + 2.2 * sp },
        12,
    );
    pen.curveTo(
        .{ x - 0.1 * sp, g_line + 2.95 * sp },
        .{ x - 0.8 * sp, g_line + 3.1 * sp },
        .{ x - 0.95 * sp, g_line + 2.5 * sp },
        8,
    );
    c.strokePolyline(pen.path(), false, @max(1, 0.24 * sp), color);
}

/// The bass clef: a head on the F line with a tail curving down and away,
/// and a dot either side of the line.
fn bassClef(c: *kete.gfx.Canvas, x: f32, f_line: f32, sp: f32, color: kete.Color) void {
    c.fillCircle(.{ x, f_line }, 0.58 * sp, color);
    var pen: Pen = .{};
    pen.move(.{ x + 0.15 * sp, f_line - 0.5 * sp });
    pen.curveTo(
        .{ x + 1.1 * sp, f_line - 0.95 * sp },
        .{ x + 1.4 * sp, f_line + 0.4 * sp },
        .{ x + 0.85 * sp, f_line + 1.5 * sp },
        12,
    );
    pen.curveTo(
        .{ x + 0.4 * sp, f_line + 2.35 * sp },
        .{ x - 0.3 * sp, f_line + 2.8 * sp },
        .{ x - 1.05 * sp, f_line + 3.05 * sp },
        10,
    );
    c.strokePolyline(pen.path(), false, @max(1, 0.3 * sp), color);
    c.fillCircle(.{ x + 1.85 * sp, f_line - 0.5 * sp }, 0.16 * sp, color);
    c.fillCircle(.{ x + 1.85 * sp, f_line + 0.5 * sp }, 0.16 * sp, color);
}

/// A path drawn with straight pieces and curves, for the clefs and flags.
const Pen = struct {
    points: [160]Point = undefined,
    len: usize = 0,

    fn move(p: *Pen, to: Point) void {
        p.points[0] = to;
        p.len = 1;
    }

    fn lineTo(p: *Pen, to: Point) void {
        if (p.len < p.points.len) {
            p.points[p.len] = to;
            p.len += 1;
        }
    }

    /// A cubic curve from where it is, through `c1` and `c2` to `to`, in
    /// `steps` pieces.
    fn curveTo(p: *Pen, c1: Point, c2: Point, to: Point, steps: usize) void {
        const from = p.points[p.len - 1];
        for (1..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const u = 1 - t;
            p.lineTo(.{
                u * u * u * from[0] + 3 * u * u * t * c1[0] + 3 * u * t * t * c2[0] + t * t * t * to[0],
                u * u * u * from[1] + 3 * u * u * t * c1[1] + 3 * u * t * t * c2[1] + t * t * t * to[1],
            });
        }
    }

    fn path(p: *const Pen) []const Point {
        return p.points[0..p.len];
    }
};

test "pitches are written on the right staff, in the right place" {
    const g: Geometry = .{ .sp = 10, .treble = 0, .bass = 100, .left = 40, .step_w = 8, .from = 0 };
    // The treble staff's lines, bottom to top: E4, G4, B4, D5, F5.
    try std.testing.expectEqual(g.lineY(.treble, 4), g.y(64));
    try std.testing.expectEqual(g.lineY(.treble, 3), g.y(67));
    try std.testing.expectEqual(g.lineY(.treble, 0), g.y(77));
    // The bass staff's: G2, B2, D3, F3, A3.
    try std.testing.expectEqual(g.lineY(.bass, 4), g.y(43));
    try std.testing.expectEqual(g.lineY(.bass, 1), g.y(53));
    // Middle C is a line below the treble staff, and one above the bass.
    try std.testing.expectEqual(g.lineY(.treble, 4) + 10, g.y(60));
    try std.testing.expectEqual(g.lineY(.bass, 0) - 5, g.y(59));
    // A black key is written where the white key below it is.
    try std.testing.expectEqual(g.y(60), g.y(61));
}

test "a point on the sheet is the nearest place on the nearer staff" {
    const g: Geometry = .{ .sp = 10, .treble = 0, .bass = 100, .left = 40, .step_w = 8, .from = 0 };
    try std.testing.expectEqual(score.Staff.treble, g.staffAt(20));
    try std.testing.expectEqual(score.Staff.bass, g.staffAt(120));
    try std.testing.expectEqual(@as(u7, 64), score.pitchAt(g.placeAt(.treble, g.y(64))));
    try std.testing.expectEqual(@as(u7, 65), score.pitchAt(g.placeAt(.treble, g.y(65) + 2)));
    try std.testing.expectEqual(@as(u7, 53), score.pitchAt(g.placeAt(.bass, g.y(53))));
    // Steps across: the music starts after the clefs.
    try std.testing.expectEqual(@as(f32, 40), g.x(0));
    try std.testing.expectEqual(@as(f32, 72), g.x(4));
}

/// What the sheet reports, for the tests.
const Caught = struct {
    selected: ?usize = null,
    picked: bool = false,
    changed: ?Change = null,

    fn select(c: *Caught, i: ?usize) void {
        c.selected = i;
        c.picked = true;
    }

    fn change(c: *Caught, ch: Change) void {
        c.changed = ch;
    }
};

/// A sheet on its own, for the tests.
const TestRoot = struct {
    score: *const score.Score,
    caught: *Caught,
    playhead: ?f32 = null,

    pub fn build(self: *const TestRoot, cx: *kete.BuildContext) kete.Widget {
        return cx.make(Sheet{
            .score = self.score,
            .selected = self.caught.selected,
            .playhead = self.playhead,
            .on_select = .of(self.caught, Caught.select),
            .on_change = .of(self.caught, Caught.change),
        });
    }
};

test "a note is picked by pressing it, and dragged up and down the staff" {
    const testing = std.testing;
    const f = try kete.font.Font.init(@embedFile("FiraSans-Regular.ttf"));
    const u = try kete.ui.WindowUi.create(testing.allocator, testing.io, &f);
    defer u.destroy();
    var s: score.Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    var caught: Caught = .{};
    const root: TestRoot = .{ .score = &s, .caught = &caught };
    u.frame(600, 200, 0, root);
    const g = (Sheet{ .score = &s, .on_select = undefined, .on_change = undefined }).geometry(.{ .w = 600, .h = 200 }, 0);
    const on_note: kete.Point = .{ g.x(0) + 0.9 * g.sp, g.y(60) };

    // Pressing it picks it.
    u.pointerMotion(on_note);
    u.pointerButton(on_note, .left, true);
    try testing.expectEqual(@as(?usize, 0), caught.selected);
    // Dragging it up the staff changes its pitch, by white keys.
    u.pointerMotion(.{ on_note[0], g.y(64) });
    try testing.expectEqual(@as(u7, 64), caught.changed.?.pitch);
    try testing.expectEqual(@as(usize, 0), caught.changed.?.index);
    try testing.expectEqual(@as(u32, 0), caught.changed.?.start);
    // Dragging it along the staff changes when it is played, by steps.
    u.pointerMotion(.{ on_note[0] + 4 * g.step_w, g.y(64) });
    try testing.expectEqual(@as(u32, 4), caught.changed.?.start);
    u.pointerButton(on_note, .left, false);
    // Let go: it is not dragged by the pointer moving over it.
    caught.changed = null;
    u.pointerMotion(.{ on_note[0], g.y(72) });
    try testing.expectEqual(null, caught.changed);

    // Pressing where there is no note picks none.
    caught.picked = false;
    u.frame(600, 200, 1, root);
    const empty: kete.Point = .{ 400, g.y(60) };
    u.pointerMotion(empty);
    u.pointerButton(empty, .left, true);
    u.pointerButton(empty, .left, false);
    try testing.expect(caught.picked);
    try testing.expectEqual(@as(?usize, null), caught.selected);
}

test "the sheet follows the playhead, and the wheel scrolls it" {
    const testing = std.testing;
    const f = try kete.font.Font.init(@embedFile("FiraSans-Regular.ttf"));
    const u = try kete.ui.WindowUi.create(testing.allocator, testing.io, &f);
    defer u.destroy();
    var s: score.Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 72, .start = 400, .len = 4 });
    var caught: Caught = .{};
    u.frame(600, 200, 0, TestRoot{ .score = &s, .caught = &caught });
    var node = u.root.?;
    while (!node.widget.is(Sheet)) node = node.child(0);
    const st = node.state(Sheet.State);
    try testing.expectEqual(@as(f32, 0), st.scroll);

    // Playing on: what is played comes into view.
    u.frame(600, 200, 1, TestRoot{ .score = &s, .caught = &caught, .playhead = 400 });
    try testing.expect(st.scroll > 300);
    // The wheel scrolls it, as far as a bar past the end of the score and
    // back to the start.
    u.pointerMotion(.{ 300, 100 });
    u.pointerScroll(.{ 300, 100 }, 0, 100000);
    try testing.expect(st.scroll > 350 and st.scroll < 420);
    u.pointerScroll(.{ 300, 100 }, 0, -100000);
    try testing.expectEqual(@as(f32, 0), st.scroll);
}
