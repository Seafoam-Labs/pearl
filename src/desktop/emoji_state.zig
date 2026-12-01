//! Persisted emoji recents. Sequences (not indices) are stored so a regenerated
//! table cannot misresolve them. POSIX no-follow opens, ownership checks and a
//! nonblocking lock mirror the file chooser's private state handling.
const std = @import("std");
const glib = @import("glib2");
const model = @import("emoji_model.zig");
const a = std.heap.c_allocator;
const sys = std.c;

fn format(comptime pattern: []const u8, args: anytype) [:0]u8 {
    return std.fmt.allocPrintSentinel(a, pattern, args, 0) catch @panic("Out of memory");
}

fn path() ?[:0]u8 {
    const dir = format("{s}/pearl", .{glib.getUserStateDir()});
    defer a.free(dir);
    if (glib.mkdirWithParents(dir, 0o700) != 0) return null;
    var st: std.os.linux.Statx = undefined;
    if (sys.statx(sys.AT.FDCWD, dir, sys.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st) != 0 or !st.mask.TYPE or !st.mask.MODE or !st.mask.UID or (st.mode & sys.S.IFMT) != sys.S.IFDIR or st.uid != sys.getuid()) return null;
    return format("{s}/emoji-recents.ini", .{dir});
}

fn read(filename: [*:0]const u8) *glib.KeyFile {
    var keys = glib.KeyFile.new();
    const fd = sys.open(filename, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true });
    if (fd < 0) return keys;
    defer _ = sys.close(fd);
    var st: std.os.linux.Statx = undefined;
    if (sys.statx(fd, "", sys.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true, .SIZE = true }, &st) != 0 or !st.mask.TYPE or !st.mask.MODE or !st.mask.UID or !st.mask.SIZE or (st.mode & sys.S.IFMT) != sys.S.IFREG or st.uid != sys.getuid() or (st.mode & 0o077) != 0 or st.size == 0 or st.size > 64 * 1024) return keys;
    const content = a.allocSentinel(u8, @intCast(st.size), 0) catch return keys;
    defer a.free(content);
    var used: usize = 0;
    while (used < content.len) {
        const count = sys.read(fd, content.ptr + used, content.len - used);
        if (count <= 0) break;
        used += @intCast(count);
    }
    if (used == content.len and keys.loadFromData(content, content.len, .{}, null) == 0) {
        keys.unref();
        keys = glib.KeyFile.new();
    }
    return keys;
}

/// Populate recents from disk, most-recent first. Unknown sequences are skipped.
pub fn load(recents: *model.Recents) void {
    const filename = path() orelse return;
    defer a.free(filename);
    const keys = read(filename);
    defer keys.unref();
    if (keys.hasGroup("emoji") == 0) return;
    const n = keys.getInteger("emoji", "count", null);
    if (n <= 0 or n > model.recent_limit) return;
    var i: usize = @intCast(n);
    while (i > 0) {
        i -= 1;
        const key = format("e{d}", .{i});
        defer a.free(key);
        const seq = keys.getString("emoji", key, null) orelse continue;
        defer glib.free(seq);
        if (model.findBySequence(std.mem.span(seq))) |index| recents.promote(index);
    }
}

/// Write recents to disk atomically under a nonblocking lock.
pub fn save(recents: *const model.Recents) void {
    const filename = path() orelse return;
    defer a.free(filename);
    const lock_path = format("{s}.lock", .{filename});
    defer a.free(lock_path);
    const lock = sys.open(lock_path, .{ .CREAT = true, .ACCMODE = .RDWR, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(sys.mode_t, 0o600));
    if (lock < 0) return;
    defer _ = sys.close(lock);
    var st: std.os.linux.Statx = undefined;
    if (sys.statx(lock, "", sys.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true }, &st) != 0 or !st.mask.TYPE or !st.mask.MODE or !st.mask.UID or (st.mode & sys.S.IFMT) != sys.S.IFREG or st.uid != sys.getuid() or (st.mode & 0o077) != 0 or sys.flock(lock, sys.LOCK.EX | sys.LOCK.NB) != 0) return;
    defer _ = sys.flock(lock, sys.LOCK.UN);
    const keys = glib.KeyFile.new();
    defer keys.unref();
    const slice = recents.slice();
    keys.setInteger("emoji", "count", @intCast(slice.len));
    for (slice, 0..) |index, i| {
        const key = format("e{d}", .{i});
        defer a.free(key);
        keys.setString("emoji", key, model.entries[index].sequence);
    }
    var size: usize = 0;
    const content = keys.toData(&size, null) orelse return;
    defer glib.free(content);
    if (size <= 64 * 1024) _ = glib.fileSetContentsFull(filename, content, @intCast(size), .{ .consistent = true }, 0o600, null);
}

test "recents round-trip through private state and skip unknown sequences" {
    const t = std.testing;
    model.selectLanguage("en");
    const dir = glib.Dir.makeTmp("pearl-emoji-state-XXXXXX", null) orelse return error.TempDirectoryFailed;
    defer glib.free(dir);
    try t.expect(glib.setenv("XDG_STATE_HOME", dir, 1) != 0);
    var recents: model.Recents = .{};
    recents.promote(model.findBySequence("😀").?);
    recents.promote(model.findBySequence("🎉").?);
    save(&recents);
    var loaded: model.Recents = .{};
    load(&loaded);
    try t.expectEqualSlices(usize, recents.slice(), loaded.slice());
    try t.expectEqualStrings("🎉", model.entries[loaded.items[0]].sequence);
    // A corrupt file loads as empty rather than failing.
    const filename = path().?;
    defer a.free(filename);
    try t.expect(glib.fileSetContents(filename, "not a key file", -1, null) != 0);
    var empty: model.Recents = .{};
    load(&empty);
    try t.expectEqual(@as(usize, 0), empty.count);
    _ = sys.unlink(filename);
    const lock = format("{s}.lock", .{filename});
    defer a.free(lock);
    _ = sys.unlink(lock);
    const state_dir = format("{s}/pearl", .{dir});
    defer a.free(state_dir);
    _ = sys.rmdir(state_dir);
    _ = sys.rmdir(dir);
}
