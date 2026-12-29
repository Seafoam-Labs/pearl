//! App-local UI preferences persisted as `$XDG_CONFIG_HOME/kelpie/ui.json`.
//!
//! Unknown fields are ignored, missing fields take their defaults and a corrupt
//! or oversized file resets safely to defaults. Writes are atomic (temp file,
//! fsync, explicit 0600 mode, rename) and tolerate a missing configuration path.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const ui_file = "ui.json";
pub const max_prefs_bytes = 4096;
pub const file_mode_private: File.Permissions = .fromMode(0o600);
pub const dir_mode_private: File.Permissions = .fromMode(0o700);

pub const Prefs = struct {
    version: u32 = 1,
    notice_acknowledged: bool = false,
    diagnostics_default: bool = false,
};

pub const defaults: Prefs = .{};

/// Parse a bounded `ui.json` document; malformed input or an unknown schema
/// version resets to defaults instead of failing startup.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) Prefs {
    if (bytes.len > max_prefs_bytes) return .{};
    const Raw = struct {
        version: u32 = 1,
        notice_acknowledged: bool = false,
        diagnostics_default: bool = false,
    };
    var parsed = std.json.parseFromSlice(Raw, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_prefs_bytes,
    }) catch return .{};
    defer parsed.deinit();
    if (parsed.value.version != 1) return .{};
    return .{
        .notice_acknowledged = parsed.value.notice_acknowledged,
        .diagnostics_default = parsed.value.diagnostics_default,
    };
}

pub fn serialize(allocator: std.mem.Allocator, prefs: Prefs) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, prefs, .{ .whitespace = .indent_2 });
}

/// Load `ui.json`; a missing, oversized or corrupt file yields defaults.
pub fn load(io: Io, allocator: std.mem.Allocator, path: []const u8) Prefs {
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_prefs_bytes + 1)) catch return .{};
    defer allocator.free(bytes);
    if (bytes.len > max_prefs_bytes) return .{};
    return parse(allocator, bytes);
}

/// Write `ui.json` atomically with mode 0600, creating the `kelpie` config
/// directory (mode 0700) when needed.
pub fn save(io: Io, allocator: std.mem.Allocator, path: []const u8, prefs: Prefs) !void {
    const bytes = try serialize(allocator, prefs);
    defer allocator.free(bytes);

    const dir_path = std.fs.path.dirname(path) orelse ".";
    const basename = std.fs.path.basename(path);
    if (basename.len == 0 or basename.len > Dir.max_name_bytes) return error.NameTooLong;
    const cwd = Dir.cwd();
    const status = try cwd.createDirPathStatus(io, dir_path, dir_mode_private);
    if (status == .created) cwd.setFilePermissions(io, dir_path, dir_mode_private, .{}) catch {};

    var dir = if (std.fs.path.isAbsolute(dir_path))
        try Dir.openDirAbsolute(io, dir_path, .{})
    else
        try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);

    var temp_buf: [Dir.max_name_bytes]u8 = undefined;
    const tmp_name = try std.fmt.bufPrint(&temp_buf, ".{s}.tmp", .{basename});
    dir.deleteFile(io, tmp_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const file = try dir.createFile(io, tmp_name, .{
        .truncate = true,
        .permissions = file_mode_private,
    });
    var open = true;
    errdefer {
        if (open) file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
    }
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    try file.setPermissions(io, file_mode_private);
    file.close(io);
    open = false;

    dir.rename(tmp_name, dir, basename, io) catch |err| {
        dir.deleteFile(io, tmp_name) catch {};
        return err;
    };
}

/// Resolve `$XDG_CONFIG_HOME/kelpie/ui.json`, falling back to
/// `$HOME/.config/kelpie/ui.json`. Returns null when neither base is available.
pub fn configPath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_CONFIG_HOME")) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/')
            return try std.fs.path.join(allocator, &.{ xdg, "kelpie", ui_file });
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0 and home[0] == '/')
            return try std.fs.path.join(allocator, &.{ home, ".config", "kelpie", ui_file });
    }
    return null;
}

/// Resolve `$XDG_CACHE_HOME/kelpie/attachments`, falling back to
/// `$HOME/.cache/kelpie/attachments`. Returns null when neither base exists.
pub fn cacheDirPath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/')
            return try std.fs.path.join(allocator, &.{ xdg, "kelpie", "attachments" });
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0 and home[0] == '/')
            return try std.fs.path.join(allocator, &.{ home, ".cache", "kelpie", "attachments" });
    }
    return null;
}

/// Sum regular-file sizes in the attachment cache directory; missing or
/// unreadable trees count as zero.
pub fn directoryBytes(io: Io, allocator: std.mem.Allocator, path: []const u8) u64 {
    var dir = if (std.fs.path.isAbsolute(path))
        Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return 0
    else
        Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var walker = dir.walk(allocator) catch return 0;
    defer walker.deinit();
    var total: u64 = 0;
    while (true) {
        const maybe_entry = walker.next(io) catch break;
        const entry = maybe_entry orelse break;
        if (entry.kind != .file) continue;
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        total +|= stat.size;
    }
    return total;
}

test "prefs defaults, unknown fields, corrupt input and version reset" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(Prefs{}, parse(allocator, "{}"));
    const unknown = parse(allocator, "{\"notice_acknowledged\":true,\"future\":7}");
    try std.testing.expect(unknown.notice_acknowledged);
    try std.testing.expect(!unknown.diagnostics_default);
    const parsed = parse(
        allocator,
        "{\"version\":1,\"notice_acknowledged\":true,\"diagnostics_default\":true,\"extra\":{\"x\":1}}",
    );
    try std.testing.expect(parsed.notice_acknowledged);
    try std.testing.expect(parsed.diagnostics_default);
    try std.testing.expectEqual(Prefs{}, parse(allocator, "not json"));
    try std.testing.expectEqual(Prefs{}, parse(allocator, "{\"version\":99,\"notice_acknowledged\":true}"));
    try std.testing.expectEqual(Prefs{}, parse(allocator, "{\"notice_acknowledged\":\"yes\"}"));
    const huge: [max_prefs_bytes + 1]u8 = @splat('x');
    try std.testing.expectEqual(Prefs{}, parse(allocator, &huge));
}

test "prefs save is atomic with mode 0600 and roundtrips" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/kelpie/ui.json", .{tmp.sub_path});
    const wanted = Prefs{ .notice_acknowledged = true, .diagnostics_default = true };
    try save(io, allocator, path, wanted);
    const loaded = load(io, allocator, path);
    try std.testing.expect(loaded.notice_acknowledged);
    try std.testing.expect(loaded.diagnostics_default);

    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    var tmp_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, ".zig-cache/tmp/{s}/kelpie/.ui.json.tmp", .{tmp.sub_path});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_path, .{}));

    // Stale temp files are cleaned and replacement works.
    try tmp.dir.writeFile(io, .{ .sub_path = "kelpie/.ui.json.tmp", .data = "stale" });
    const replacement = Prefs{ .notice_acknowledged = false, .diagnostics_default = false };
    try save(io, allocator, path, replacement);
    try std.testing.expect(!load(io, allocator, path).notice_acknowledged);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_path, .{}));

    // Corrupt file resets safely.
    try tmp.dir.writeFile(io, .{ .sub_path = "kelpie/ui.json", .data = "{" });
    try std.testing.expectEqual(Prefs{}, load(io, allocator, path));
    try std.testing.expectEqual(Prefs{}, load(io, allocator, ".zig-cache/tmp/missing-kelpie-ui.json"));
}

test "prefs path resolution honors XDG and HOME" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "/tmp/xdg-config");
    try env.put("XDG_CACHE_HOME", "/tmp/xdg-cache");
    try env.put("HOME", "/home/tester");
    const config = (try configPath(allocator, &env)).?;
    defer allocator.free(config);
    try std.testing.expectEqualStrings("/tmp/xdg-config/kelpie/ui.json", config);
    const cache = (try cacheDirPath(allocator, &env)).?;
    defer allocator.free(cache);
    try std.testing.expectEqualStrings("/tmp/xdg-cache/kelpie/attachments", cache);

    var home_env = std.process.Environ.Map.init(allocator);
    defer home_env.deinit();
    try home_env.put("HOME", "/home/tester");
    const home_config = (try configPath(allocator, &home_env)).?;
    defer allocator.free(home_config);
    try std.testing.expectEqualStrings("/home/tester/.config/kelpie/ui.json", home_config);
    const home_cache = (try cacheDirPath(allocator, &home_env)).?;
    defer allocator.free(home_cache);
    try std.testing.expectEqualStrings("/home/tester/.cache/kelpie/attachments", home_cache);

    var empty_env = std.process.Environ.Map.init(allocator);
    defer empty_env.deinit();
    try std.testing.expect((try configPath(allocator, &empty_env)) == null);
    try std.testing.expect((try cacheDirPath(allocator, &empty_env)) == null);
}

test "prefs directory bytes sums files and ignores missing trees" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "kelpie/attachments/one");
    try tmp.dir.writeFile(io, .{ .sub_path = "kelpie/attachments/a", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kelpie/attachments/one/b", .data = "123" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/kelpie/attachments", .{tmp.sub_path});
    try std.testing.expectEqual(@as(u64, 8), directoryBytes(io, allocator, root));
    try std.testing.expectEqual(@as(u64, 0), directoryBytes(io, allocator, ".zig-cache/tmp/no-such-kelpie-cache"));
}
