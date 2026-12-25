//! The tunes kept with the user's files: the score saved as a MIDI file
//! ("Tune 1.mid", as Camera names photos), the tunes already there, newest
//! first, and one of them read back.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys");
const score = @import("score.zig");
const midi = @import("midi.zig");

/// Where tunes are kept: with the user's other files.
pub const dir = sys.system.user_dir;
/// What a new tune is called, before its number.
pub const prefix = "Tune";
pub const extension = "mid";
/// How many tunes the list holds (the newest, if there are more).
pub const max_listed = 24;
/// The longest name it lists; a longer one is passed over.
pub const name_max = 64;
/// The biggest tune it opens.
pub const max_bytes = 256 * 1024;

pub const SaveError = error{ AccessDenied, NoSpace, TooLong, Unexpected };

pub fn describeSaveError(err: SaveError) []const u8 {
    return switch (err) {
        error.AccessDenied => "you are not allowed to write there",
        error.NoSpace => "there is no space left",
        error.TooLong => "the tune is too long to save",
        error.Unexpected => "it could not be written",
    };
}

/// Writes `s` to `path` as a MIDI file: whole, or not at all (it is
/// written beside the file and put in its place, so a tune is never left
/// half written).
pub fn save(path: [:0]const u8, s: *const score.Score) SaveError!void {
    var bytes: [midi.max_bytes]u8 = undefined;
    const data = midi.write(s, &bytes) catch return error.TooLong;
    var tmp_buf: [name_max + 272]u8 = undefined;
    const at = std.fs.path.dirname(path) orelse ".";
    const tmp = std.mem.printSentinel(&tmp_buf, "{s}/.{s}.saving", .{ at, std.fs.path.basename(path) }, 0) catch return error.TooLong;
    const fd = sys.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }) catch |err| return saveErrorFrom(err);
    var done = false;
    defer if (!done) {
        _ = linux.unlink(tmp);
    };
    {
        defer sys.close(fd);
        _ = linux.fchmod(fd, 0o644);
        var written: usize = 0;
        while (written < data.len) {
            written += sys.check(linux.write(fd, data[written..].ptr, data.len - written)) catch |err| return saveErrorFrom(err);
        }
        if (linux.errno(linux.fsync(fd)) != .SUCCESS) return error.Unexpected;
    }
    if (linux.errno(linux.rename(tmp, path)) != .SUCCESS) return error.Unexpected;
    done = true;
}

fn saveErrorFrom(err: sys.Error) SaveError {
    return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.OutOfMemory => error.NoSpace,
        else => error.Unexpected,
    };
}

/// The path of a tune not saved yet ("/data/user/Tune 3.mid"), in `buf`.
pub fn newPath(at: []const u8, buf: []u8) ?[:0]const u8 {
    return sys.files.numberedName(buf, at, prefix, extension);
}

pub const OpenError = midi.ReadError || error{ NotFound, TooBig, Unexpected };

pub fn describeOpenError(err: OpenError) []const u8 {
    return switch (err) {
        error.NotFound => "it is not there any more",
        error.TooBig => "it is too big to open here",
        error.Unexpected => "it could not be read",
        error.NotMidi => "it is not a MIDI file",
        error.Unsupported => "it is a kind of MIDI file Piano cannot read",
        error.Truncated => "the file is damaged",
    };
}

/// Reads the tune at `path` into `s`, which is emptied first.
pub fn open(path: [:0]const u8, s: *score.Score) OpenError!void {
    const fd = sys.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) catch |err| return switch (err) {
        error.NotFound => error.NotFound,
        else => error.Unexpected,
    };
    defer sys.close(fd);
    var data: [max_bytes]u8 = undefined;
    var len: usize = 0;
    while (len < data.len) {
        const n = sys.check(linux.read(fd, data[len..].ptr, data.len - len)) catch return error.Unexpected;
        if (n == 0) break;
        len += n;
    }
    // More than it reads: too big to be opened whole.
    if (len == data.len) return error.TooBig;
    try midi.read(data[0..len], s);
}

/// The tunes with the user's files, newest first.
pub const List = struct {
    names: [max_listed][name_max]u8 = undefined,
    lens: [max_listed]u8 = @splat(0),
    times: [max_listed]i64 = @splat(0),
    len: usize = 0,

    /// The tunes in `at` (`tunes.dir`, with the user's files).
    pub fn load(at: []const u8) List {
        var list: List = .{};
        var dir_buf: [256]u8 = undefined;
        const dir_z = std.mem.printSentinel(&dir_buf, "{s}", .{at}, 0) catch return list;
        const fd = sys.open(dir_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }) catch return list;
        defer sys.close(fd);
        var dents: [4096]u8 align(8) = undefined;
        while (true) {
            const n = sys.check(linux.getdents64(fd, &dents, dents.len)) catch return list;
            if (n == 0) return list;
            var step: usize = 0;
            while (step + 19 < n) {
                const reclen = std.mem.readInt(u16, dents[step + 16 ..][0..2], .little);
                if (reclen == 0 or step + reclen > n) return list;
                const entry = std.mem.sliceTo(dents[step + 19 .. step + reclen], 0);
                step += reclen;
                if (!isTune(entry)) continue;
                list.put(at, entry);
            }
        }
    }

    /// Whether a name is one of ours: a MIDI file, not a hidden one.
    fn isTune(entry: []const u8) bool {
        if (entry.len == 0 or entry.len > name_max or entry[0] == '.') return false;
        const dot = std.mem.lastIndexOfScalar(u8, entry, '.') orelse return false;
        return std.ascii.eqlIgnoreCase(entry[dot + 1 ..], extension);
    }

    /// Keeps `entry` among the newest, by when it was last written.
    fn put(list: *List, at: []const u8, entry: []const u8) void {
        var path_buf: [512]u8 = undefined;
        const full = std.mem.printSentinel(&path_buf, "{s}/{s}", .{ at, entry }, 0) catch return;
        var stx: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, full, 0, .{ .MTIME = true }, &stx)) != .SUCCESS) return;
        const when = stx.mtime.sec;
        // Where it goes: newest first, and the oldest makes way.
        var i: usize = 0;
        while (i < list.len and list.times[i] >= when) i += 1;
        if (i == max_listed) return;
        const last = @min(list.len, max_listed - 1);
        var j = last;
        while (j > i) : (j -= 1) {
            list.names[j] = list.names[j - 1];
            list.lens[j] = list.lens[j - 1];
            list.times[j] = list.times[j - 1];
        }
        @memcpy(list.names[i][0..entry.len], entry);
        list.lens[i] = @intCast(entry.len);
        list.times[i] = when;
        list.len = @min(list.len + 1, max_listed);
    }

    pub fn name(list: *const List, i: usize) []const u8 {
        if (i >= list.len) return "";
        return list.names[i][0..list.lens[i]];
    }

    /// The path of tune `i`, in `buf`.
    pub fn path(list: *const List, at: []const u8, i: usize, buf: []u8) ?[:0]const u8 {
        if (i >= list.len) return null;
        return std.mem.printSentinel(buf, "{s}/{s}", .{ at, list.name(i) }, 0) catch null;
    }
};

const testing = std.testing;

/// A folder of its own for a test, removed after it.
fn testDir(buf: []u8, what: []const u8) [:0]const u8 {
    const path = std.mem.printSentinel(buf, "/tmp/dazzle-piano-{s}-{d}", .{ what, linux.getpid() }, 0) catch unreachable;
    sys.files.removeTree(path);
    _ = linux.mkdir(path, 0o755);
    return path;
}

test "a tune is saved with the user's files, numbered, and read back" {
    var dir_buf: [64]u8 = undefined;
    const at = testDir(&dir_buf, "tunes");
    defer sys.files.removeTree(at);

    var s: score.Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    _ = s.add(.{ .pitch = 67, .start = 4, .len = 8 });
    var path_buf: [256]u8 = undefined;
    const path = newPath(at, &path_buf).?;
    try testing.expect(std.mem.endsWith(u8, path, "/Tune 1.mid"));
    try save(path, &s);

    // The next tune is the next number.
    var next_buf: [256]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, newPath(at, &next_buf).?, "/Tune 2.mid"));

    // It reads back as it was.
    var again: score.Score = .{};
    try open(path, &again);
    try testing.expectEqual(s.len, again.len);
    for (s.items(), again.items()) |a, b| try testing.expectEqual(a, b);

    // Saved again over itself, with nothing left beside it.
    _ = again.add(.{ .pitch = 72, .start = 12, .len = 4 });
    try save(path, &again);
    var third: score.Score = .{};
    try open(path, &third);
    try testing.expectEqual(@as(usize, 3), third.len);
    var tmp_buf: [256]u8 = undefined;
    const tmp = try std.mem.printSentinel(&tmp_buf, "{s}/.Tune 1.mid.saving", .{at}, 0);
    try testing.expect(linux.errno(linux.access(tmp, linux.F_OK)) == .NOENT);
}

test "opening what is not there, and what is not a tune" {
    var dir_buf: [64]u8 = undefined;
    const at = testDir(&dir_buf, "not-tunes");
    defer sys.files.removeTree(at);
    var s: score.Score = .{};
    var path_buf: [256]u8 = undefined;
    const missing = try std.mem.printSentinel(&path_buf, "{s}/none.mid", .{at}, 0);
    try testing.expectError(error.NotFound, open(missing, &s));
    const nonsense = try std.mem.printSentinel(&path_buf, "{s}/Tune 9.mid", .{at}, 0);
    try sys.files.writeNew(nonsense, "not a tune at all");
    try testing.expectError(error.NotMidi, open(nonsense, &s));
}

test "the tunes there are listed, newest first" {
    var dir_buf: [64]u8 = undefined;
    const at = testDir(&dir_buf, "list");
    defer sys.files.removeTree(at);
    const empty = List.load(at);
    try testing.expectEqual(@as(usize, 0), empty.len);

    var s: score.Score = .{};
    _ = s.add(.{ .pitch = 60, .start = 0, .len = 4 });
    var path_buf: [256]u8 = undefined;
    for ([_][]const u8{ "Old.mid", "Middling.MID", "New.mid" }, 0..) |name, i| {
        const path = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ at, name }, 0);
        try save(path, &s);
        // A minute apart, so which is newest is not in doubt.
        const when: linux.timespec = .{ .sec = 1_700_000_000 + @as(isize, @intCast(i)) * 60, .nsec = 0 };
        const times = [2]linux.timespec{ when, when };
        _ = linux.utimensat(linux.AT.FDCWD, path, &times, 0);
    }
    // Not tunes: another kind of file, and a hidden one.
    try sys.files.writeNew(try std.mem.printSentinel(&path_buf, "{s}/notes.txt", .{at}, 0), "hello");
    try sys.files.writeNew(try std.mem.printSentinel(&path_buf, "{s}/.hidden.mid", .{at}, 0), "");

    const list = List.load(at);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("New.mid", list.name(0));
    try testing.expectEqualStrings("Middling.MID", list.name(1));
    try testing.expectEqualStrings("Old.mid", list.name(2));
    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, list.path(at, 0, &buf).?, "/New.mid"));
    try testing.expectEqual(null, list.path(at, 3, &buf));

    // The one listed opens.
    var again: score.Score = .{};
    try open(list.path(at, 1, &buf).?, &again);
    try testing.expectEqual(@as(usize, 1), again.len);
}
