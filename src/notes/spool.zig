//! Bounded same-session transfer spool for `pearlctl notes` payloads that do
//! not fit in an 8 KiB control frame. Clients write a one-shot file under
//! `$XDG_RUNTIME_DIR/pearl/<session>/notes-spool/<token>` and send only the
//! token over `control.sock`; the shell validates and consumes it.
const std = @import("std");

pub const token_len = 32;
pub const max_token_len = token_len;

pub fn validScope(runtime: []const u8, session: []const u8) bool {
    if (runtime.len == 0 or runtime[0] != '/') return false;
    if (session.len != 32) return false;
    for (session) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

pub fn dirPath(alloc: std.mem.Allocator, runtime: []const u8, session: []const u8) ![]const u8 {
    if (runtime.len == 0 or runtime[0] != '/') return error.InvalidRuntimeDirectory;
    if (session.len != 32) return error.InvalidSession;
    for (session) |c| if (!std.ascii.isHex(c)) return error.InvalidSession;
    return std.fmt.allocPrint(alloc, "{s}/pearl/{s}/notes-spool", .{ runtime, session });
}

pub fn validToken(token: []const u8) bool {
    if (token.len != token_len) return false;
    for (token) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

pub fn generateToken(alloc: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    const count = std.os.linux.getrandom(&bytes, bytes.len, 0);
    if (count != bytes.len) return error.RandomUnavailable;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return alloc.dupe(u8, &hex);
}

fn verifyOwned(alloc: std.mem.Allocator, path: []const u8, kind: std.Io.File.Kind) !void {
    const sentinel = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(sentinel);
    var info: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, sentinel.ptr, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &info);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.UnsafeTransfer;
    if (info.uid != std.os.linux.getuid()) return error.UnsafeTransfer;
    const expected: u16 = switch (kind) {
        .directory => std.os.linux.S.IFDIR,
        .file => std.os.linux.S.IFREG,
        else => return error.UnsafeTransfer,
    };
    if (info.mode & std.os.linux.S.IFMT != expected) return error.UnsafeTransfer;
}

fn privateDir(alloc: std.mem.Allocator, io: std.Io, path: []const u8, create: bool) !std.Io.Dir {
    const cwd = std.Io.Dir.cwd();
    if (create) _ = try cwd.createDirPathStatus(io, path, .fromMode(0o700));
    try verifyOwned(alloc, path, .directory);
    var dir = cwd.openDir(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.StaleTransfer,
        else => return err,
    };
    errdefer dir.close(io);
    const stat = try dir.stat(io);
    if (stat.kind != .directory) return error.UnsafeTransfer;
    if (@backingInt(stat.permissions) & 0o077 != 0) return error.UnsafeTransfer;
    return dir;
}

/// Stage `bytes` as `token` and return the absolute path so the caller can
/// discard it if the request never reaches the shell.
pub fn stage(
    alloc: std.mem.Allocator,
    io: std.Io,
    runtime: []const u8,
    session: []const u8,
    token: []const u8,
    bytes: []const u8,
) ![]const u8 {
    if (!validToken(token)) return error.InvalidToken;
    const dir_path = try dirPath(alloc, runtime, session);
    defer alloc.free(dir_path);
    var dir = try privateDir(alloc, io, dir_path, true);
    defer dir.close(io);
    var file = try dir.createFile(io, token, .{
        .exclusive = true,
        .truncate = true,
        .permissions = .fromMode(0o600),
    });
    defer file.close(io);
    errdefer dir.deleteFile(io, token) catch {};
    try file.writeStreamingAll(io, bytes);
    return std.fs.path.join(alloc, &.{ dir_path, token });
}

pub fn discard(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

fn consume(
    alloc: std.mem.Allocator,
    io: std.Io,
    runtime: []const u8,
    session: []const u8,
    token: []const u8,
    limit: usize,
) ![]u8 {
    if (!validToken(token)) return error.InvalidToken;
    const dir_path = try dirPath(alloc, runtime, session);
    defer alloc.free(dir_path);
    var dir = try privateDir(alloc, io, dir_path, false);
    defer dir.close(io);
    defer dir.deleteFile(io, token) catch {};
    const stat = dir.statFile(io, token, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.StaleTransfer,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidTransfer;
    if (@backingInt(stat.permissions) & 0o077 != 0) return error.InvalidTransfer;
    const file_path = try std.fs.path.join(alloc, &.{ dir_path, token });
    defer alloc.free(file_path);
    try verifyOwned(alloc, file_path, .file);
    if (stat.size > limit) return error.TransferTooLarge;
    return dir.readFileAlloc(io, token, alloc, .limited(limit)) catch |err| switch (err) {
        error.FileTooBig => error.TransferTooLarge,
        error.FileNotFound => error.StaleTransfer,
        else => err,
    };
}

/// Read and consume a staged blob for a running shell.
pub fn readAndConsume(
    alloc: std.mem.Allocator,
    io: std.Io,
    runtime: []const u8,
    session: []const u8,
    token: []const u8,
    limit: usize,
) ![]u8 {
    return consume(alloc, io, runtime, session, token, limit);
}

/// Remove all transfers when the shell notes service starts. Any files left
/// from a previous process cannot belong to a pending request.
pub fn sweep(alloc: std.mem.Allocator, io: std.Io, runtime: []const u8, session: []const u8) void {
    const dir_path = dirPath(alloc, runtime, session) catch return;
    defer alloc.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind == .file and validToken(entry.name)) dir.deleteFile(io, entry.name) catch {};
    }
}

/// Remove staged transfers older than `ttl_ns` during periodic checkpoints so a
/// client that crashed between staging and sending cannot fill the spool.
pub fn sweepOlder(alloc: std.mem.Allocator, io: std.Io, runtime: []const u8, session: []const u8, ttl_ns: i96) void {
    const dir_path = dirPath(alloc, runtime, session) catch return;
    defer alloc.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    const now = std.Io.Clock.real.now(io).nanoseconds;
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or !validToken(entry.name)) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (now - stat.mtime.nanoseconds > ttl_ns) dir.deleteFile(io, entry.name) catch {};
    }
}

test "spool tokens are validated and staged blobs are one-shot" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(t.io, &buf);
    const runtime = buf[0..n];
    const session = "0123456789abcdef0123456789abcdef";
    const token = "0123456789abcdef0123456789abcdef";
    const path = try stage(alloc, t.io, runtime, session, token, "hello world");
    try t.expect(std.mem.endsWith(u8, path, token));
    const bytes = try readAndConsume(alloc, t.io, runtime, session, token, 64);
    try t.expectEqualStrings("hello world", bytes);
    try t.expectError(error.StaleTransfer, readAndConsume(alloc, t.io, runtime, session, token, 64));
    try t.expectError(error.InvalidToken, readAndConsume(alloc, t.io, runtime, session, "bad", 64));
    const staged = try stage(alloc, t.io, runtime, session, token, "too large");
    try t.expect(path.len > 0);
    try t.expectError(error.TransferTooLarge, readAndConsume(alloc, t.io, runtime, session, token, 2));
    discard(t.io, staged);
    const swept_token = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    _ = try stage(alloc, t.io, runtime, session, swept_token, "stale");
    sweep(alloc, t.io, runtime, session);
    try t.expectError(error.StaleTransfer, readAndConsume(alloc, t.io, runtime, session, swept_token, 64));
}
