//! State-directory layout and filesystem helpers for the daemon.
//! Pure Zig std: no GLib/GIO, GTK, libcurl or SQLite imports.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const state_dir_default = "/var/lib/kelpie";
pub const config_path_default = "/etc/kelpie.conf";
pub const machine_id_path_default = "/etc/machine-id";

pub const device_key_file = "device.key";
pub const identity_file = "identity.json";
pub const state_db_file = "state.db";
pub const state_db_wal_file = "state.db-wal";
pub const state_db_shm_file = "state.db-shm";

pub const file_mode_private: File.Permissions = .fromMode(0o600);
pub const file_mode_public: File.Permissions = .fromMode(0o644);
pub const dir_mode_state: File.Permissions = .fromMode(0o755);

pub const StatePaths = struct {
    allocator: std.mem.Allocator,
    dir: []u8,
    device_key: []u8,
    identity: []u8,
    state_db: []u8,

    pub fn init(allocator: std.mem.Allocator, state_dir: []const u8) !StatePaths {
        const dir = try allocator.dupe(u8, state_dir);
        errdefer allocator.free(dir);
        const device_key = try std.fs.path.join(allocator, &.{ state_dir, device_key_file });
        errdefer allocator.free(device_key);
        const identity = try std.fs.path.join(allocator, &.{ state_dir, identity_file });
        errdefer allocator.free(identity);
        const state_db = try std.fs.path.join(allocator, &.{ state_dir, state_db_file });
        errdefer allocator.free(state_db);
        return .{
            .allocator = allocator,
            .dir = dir,
            .device_key = device_key,
            .identity = identity,
            .state_db = state_db,
        };
    }

    pub fn deinit(self: *StatePaths) void {
        self.allocator.free(self.dir);
        self.allocator.free(self.device_key);
        self.allocator.free(self.identity);
        self.allocator.free(self.state_db);
        self.* = undefined;
    }
};

fn tempName(basename: []const u8, buffer: *[Dir.max_name_bytes]u8) ![]const u8 {
    if (basename.len == 0) return error.NameTooLong;
    return std.fmt.bufPrint(buffer, ".{s}.tmp", .{basename}) catch return error.NameTooLong;
}

/// Remove a leftover temporary file for `basename`; missing files are ignored.
pub fn removeStaleTemp(io: Io, dir: Dir, basename: []const u8) void {
    var buffer: [Dir.max_name_bytes]u8 = undefined;
    const tmp = tempName(basename, &buffer) catch return;
    dir.deleteFile(io, tmp) catch {};
}

/// Write a file atomically in `dir`: temp file (0600) + write + fsync +
/// explicit final permissions + rename over the destination.
pub fn writeFileAtomic(
    io: Io,
    dir: Dir,
    basename: []const u8,
    data: []const u8,
    permissions: File.Permissions,
) !void {
    var buffer: [Dir.max_name_bytes]u8 = undefined;
    const tmp = try tempName(basename, &buffer);

    dir.deleteFile(io, tmp) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const file = try dir.createFile(io, tmp, .{
        .truncate = true,
        .permissions = file_mode_private,
    });
    var open = true;
    errdefer {
        if (open) file.close(io);
        dir.deleteFile(io, tmp) catch {};
    }

    try file.writeStreamingAll(io, data);
    try file.sync(io);
    try file.setPermissions(io, permissions);
    file.close(io);
    open = false;

    dir.rename(tmp, dir, basename, io) catch |err| {
        dir.deleteFile(io, tmp) catch {};
        return err;
    };
}

/// Delete a file if present; returns whether it existed.
pub fn removeFileIfExists(io: Io, dir: Dir, basename: []const u8) !bool {
    dir.deleteFile(io, basename) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Remove the local cache database and its WAL/SHM sidecars when an identity
/// reset makes the cached chats unreachable.
pub fn removeStateDatabase(io: Io, dir: Dir) !bool {
    var removed = false;
    removed = (try removeFileIfExists(io, dir, state_db_file)) or removed;
    removed = (try removeFileIfExists(io, dir, state_db_wal_file)) or removed;
    removed = (try removeFileIfExists(io, dir, state_db_shm_file)) or removed;
    return removed;
}

/// Create the state directory (and parents) relative to `parent` with mode
/// 0755, matching the systemd StateDirectory contract.
pub fn ensureStateDirAt(parent: Dir, io: Io, sub_path: []const u8) !void {
    const status = try parent.createDirPathStatus(io, sub_path, dir_mode_state);
    if (status == .created) {
        parent.setFilePermissions(io, sub_path, dir_mode_state, .{}) catch {};
    }
}

pub fn ensureStateDir(io: Io, path: []const u8) !void {
    return ensureStateDirAt(Dir.cwd(), io, path);
}

test "state paths layout matches the daemon contract" {
    const allocator = std.testing.allocator;
    var layout = try StatePaths.init(allocator, "/var/lib/kelpie");
    defer layout.deinit();
    try std.testing.expectEqualStrings("/var/lib/kelpie", layout.dir);
    try std.testing.expectEqualStrings("/var/lib/kelpie/device.key", layout.device_key);
    try std.testing.expectEqualStrings("/var/lib/kelpie/identity.json", layout.identity);
    try std.testing.expectEqualStrings("/var/lib/kelpie/state.db", layout.state_db);

    var trailing = try StatePaths.init(allocator, "/var/lib/kelpie/");
    defer trailing.deinit();
    try std.testing.expectEqualStrings("/var/lib/kelpie/device.key", trailing.device_key);
    try std.testing.expectEqualStrings("/var/lib/kelpie/identity.json", trailing.identity);
}

test "atomic write creates exact modes and leaves no temp file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFileAtomic(io, tmp.dir, "device.key", "secret-bytes", file_mode_private);
    try writeFileAtomic(io, tmp.dir, "identity.json", "{}", file_mode_public);

    const key_stat = try tmp.dir.statFile(io, "device.key", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), key_stat.permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(u64, "secret-bytes".len), key_stat.size);

    const identity_stat = try tmp.dir.statFile(io, "identity.json", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), identity_stat.permissions.toMode() & 0o777);

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".device.key.tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".identity.json.tmp", .{}));
}

test "atomic write replaces existing content and cleans stale temp files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "identity.json", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".identity.json.tmp", .data = "stale" });
    removeStaleTemp(io, tmp.dir, "identity.json");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".identity.json.tmp", .{}));

    try writeFileAtomic(io, tmp.dir, "identity.json", "new", file_mode_public);
    const bytes = try tmp.dir.readFileAlloc(io, "identity.json", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("new", bytes);
}

test "remove state database deletes all sidecars but keeps identity files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = state_db_file, .data = "db" });
    try tmp.dir.writeFile(io, .{ .sub_path = state_db_wal_file, .data = "wal" });
    try tmp.dir.writeFile(io, .{ .sub_path = state_db_shm_file, .data = "shm" });
    try tmp.dir.writeFile(io, .{ .sub_path = identity_file, .data = "{}" });

    try std.testing.expect(try removeStateDatabase(io, tmp.dir));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, state_db_file, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, state_db_wal_file, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, state_db_shm_file, .{}));
    try std.testing.expect(!try removeStateDatabase(io, tmp.dir));

    const identity_stat = try tmp.dir.statFile(io, identity_file, .{});
    try std.testing.expectEqual(File.Kind.file, identity_stat.kind);
}

test "ensure state directory creates parents with mode 0755" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try ensureStateDirAt(tmp.dir, io, "nested/state");
    const stat = try tmp.dir.statFile(io, "nested/state", .{});
    try std.testing.expectEqual(File.Kind.directory, stat.kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
}
