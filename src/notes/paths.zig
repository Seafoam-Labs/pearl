//! Shared Sticky Notes store-path resolution. Kept GTK/GLib-free so the shell
//! service, standalone board and `pearlctl notes` all agree on the directory.
const std = @import("std");

pub const max_store_path = 4096;

/// Resolve the notes directory from explicit CLI input and environment values.
/// Order: `--store`, `PEARL_NOTES_DIR`, `$XDG_DATA_HOME/pearl/notes`,
/// `$HOME/.local/share/pearl/notes`. The returned path is owned by `alloc`.
pub fn resolveValues(
    alloc: std.mem.Allocator,
    explicit: ?[]const u8,
    pearl_notes_dir: ?[]const u8,
    xdg_data_home: ?[]const u8,
    home: ?[]const u8,
) ![]const u8 {
    if (explicit) |path| {
        if (path.len < 2 or path[0] != '/' or path.len >= max_store_path) return error.StorePathNotAbsolute;
        return std.fs.path.resolve(alloc, &.{path});
    }
    if (pearl_notes_dir) |configured| {
        if (configured.len > 0) {
            if (configured.len < 2 or configured[0] != '/' or configured.len >= max_store_path) return error.StorePathNotAbsolute;
            return std.fs.path.resolve(alloc, &.{configured});
        }
    }
    if (xdg_data_home) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/') {
            const path = try std.fmt.allocPrint(alloc, "{s}/pearl/notes", .{xdg});
            defer alloc.free(path);
            return std.fs.path.resolve(alloc, &.{path});
        }
    }
    if (home) |h| {
        if (h.len > 0 and h[0] == '/') {
            const path = try std.fmt.allocPrint(alloc, "{s}/.local/share/pearl/notes", .{h});
            defer alloc.free(path);
            return std.fs.path.resolve(alloc, &.{path});
        }
    }
    return error.DataDirectoryUnavailable;
}

pub fn resolve(alloc: std.mem.Allocator, env: *const std.process.Environ.Map, explicit: ?[]const u8) ![]const u8 {
    return resolveValues(
        alloc,
        explicit,
        env.get("PEARL_NOTES_DIR"),
        env.get("XDG_DATA_HOME"),
        env.get("HOME"),
    );
}

/// Canonicalize an already-resolved absolute path for service/client identity
/// comparisons. Falls back to the lexical path when the directory does not
/// exist yet (for example a fresh offline store).
pub fn canonical(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const resolved = try std.fs.path.resolve(alloc, &.{path});
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, resolved, alloc) catch return resolved;
    alloc.free(resolved);
    return real;
}

test "store path resolution prefers explicit then PEARL_NOTES_DIR then XDG" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("/tmp/custom", try resolveValues(alloc, "/tmp/custom", "/tmp/env", "/tmp/xdg", "/home/me"));
    try std.testing.expectEqualStrings("/tmp/env", try resolveValues(alloc, null, "/tmp/env", "/tmp/xdg", "/home/me"));
    try std.testing.expectEqualStrings("/tmp/xdg/pearl/notes", try resolveValues(alloc, null, null, "/tmp/xdg", "/home/me"));
    try std.testing.expectEqualStrings("/home/me/.local/share/pearl/notes", try resolveValues(alloc, null, null, null, "/home/me"));
    try std.testing.expectError(error.StorePathNotAbsolute, resolveValues(alloc, "relative", null, null, "/home/me"));
    try std.testing.expectError(error.DataDirectoryUnavailable, resolveValues(alloc, null, null, null, null));
}

test "canonical store identity resolves symlink aliases and falls back lexically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base = path_buf[0..len];
    try tmp.dir.createDir(std.testing.io, "real", .fromMode(0o700));
    try tmp.dir.symLink(std.testing.io, "real", "alias", .{ .is_directory = true });
    const alias = try std.fmt.allocPrint(alloc, "{s}/alias", .{base});
    const real = try std.fmt.allocPrint(alloc, "{s}/real", .{base});
    try std.testing.expectEqualStrings(try canonical(alloc, std.testing.io, real), try canonical(alloc, std.testing.io, alias));
    const missing = try std.fmt.allocPrint(alloc, "{s}/missing", .{base});
    try std.testing.expectEqualStrings(missing, try canonical(alloc, std.testing.io, missing));
}
