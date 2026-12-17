//! Device identity persistence and machine-id handling.
//!
//! `device.key` holds the raw 32-byte Ed25519 seed (mode 0600);
//! `identity.json` holds the public identity metadata (mode 0644). Files are
//! written atomically with an fsync before rename. A changed machine-id or a
//! corrupt/partial pair resets the local identity and removes the local cache
//! database, since chats from another machine-id are unreachable.
//!
//! Pure Zig std runtime: no GLib/GIO, GTK, libcurl or SQLite imports.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

const signing = @import("signing");
const paths = @import("paths");

pub const max_identity_bytes = 4096;
pub const max_app_version_len = 64;
pub const iso_timestamp_len = 20;
pub const max_machine_id_file_bytes = 4096;

pub const Identity = struct {
    machine_id: signing.MachineId,
    device_id: signing.DeviceId,
    public_key: signing.PublicKeyBase64,
    registered_at: [iso_timestamp_len]u8 = @splat(0),
    registered_at_len: u8 = 0,
    clock_offset_seconds: i64 = 0,
    app_version: [max_app_version_len]u8 = @splat(0),
    app_version_len: u8 = 0,

    pub fn machineId(self: *const Identity) []const u8 {
        return &self.machine_id;
    }

    pub fn deviceId(self: *const Identity) []const u8 {
        return &self.device_id;
    }

    pub fn publicKey(self: *const Identity) []const u8 {
        return &self.public_key;
    }

    pub fn registeredAt(self: *const Identity) []const u8 {
        return self.registered_at[0..self.registered_at_len];
    }

    pub fn appVersion(self: *const Identity) []const u8 {
        return self.app_version[0..self.app_version_len];
    }

    pub fn isRegistered(self: *const Identity) bool {
        return self.registered_at_len != 0;
    }

    pub fn setDeviceId(self: *Identity, text: []const u8) error{InvalidDeviceId}!void {
        if (!signing.validDeviceId(text)) return error.InvalidDeviceId;
        @memcpy(&self.device_id, text);
    }

    pub fn setRegisteredAt(self: *Identity, text: []const u8) error{InvalidTimestamp}!void {
        if (!validIsoTimestamp(text)) return error.InvalidTimestamp;
        @memcpy(&self.registered_at, text);
        self.registered_at_len = @intCast(text.len);
    }

    pub fn setAppVersion(self: *Identity, text: []const u8) error{InvalidAppVersion}!void {
        if (!validAppVersion(text)) return error.InvalidAppVersion;
        @memcpy(self.app_version[0..text.len], text);
        self.app_version_len = @intCast(text.len);
    }
};

pub fn validAppVersion(text: []const u8) bool {
    if (text.len == 0 or text.len > max_app_version_len) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(text);
}

fn digit(text: []const u8, index: usize) ?u8 {
    const byte = text[index];
    if (byte < '0' or byte > '9') return null;
    return byte - '0';
}

fn twoDigits(text: []const u8, index: usize) ?u8 {
    const high = digit(text, index) orelse return null;
    const low = digit(text, index + 1) orelse return null;
    return high * 10 + low;
}

/// Strict `YYYY-MM-DDTHH:MM:SSZ` server timestamp shape.
pub fn validIsoTimestamp(text: []const u8) bool {
    if (text.len != iso_timestamp_len) return false;
    if (text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':' or text[19] != 'Z')
        return false;
    for ([_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 }) |index| {
        if (digit(text, index) == null) return false;
    }
    const month = twoDigits(text, 5) orelse return false;
    const day = twoDigits(text, 8) orelse return false;
    const hour = twoDigits(text, 11) orelse return false;
    const minute = twoDigits(text, 14) orelse return false;
    const second = twoDigits(text, 17) orelse return false;
    return month >= 1 and month <= 12 and
        day >= 1 and day <= 31 and
        hour <= 23 and minute <= 59 and second <= 59;
}

pub fn identityMatchesSeed(identity: *const Identity, seed: signing.Seed) bool {
    const key_pair = signing.keyPairFromSeed(seed) catch return false;
    const public_key_b64 = signing.encodePublicKey(signing.publicKeyBytes(key_pair));
    return std.mem.eql(u8, &public_key_b64, &identity.public_key);
}

pub fn initialIdentity(
    machine_id: signing.MachineId,
    seed: signing.Seed,
    app_version: []const u8,
) !Identity {
    if (!validAppVersion(app_version)) return error.InvalidAppVersion;
    const key_pair = try signing.keyPairFromSeed(seed);
    var identity = Identity{
        .machine_id = machine_id,
        .device_id = signing.deriveDeviceId(machine_id[0..]),
        .public_key = signing.encodePublicKey(signing.publicKeyBytes(key_pair)),
        .clock_offset_seconds = 0,
    };
    try identity.setAppVersion(app_version);
    return identity;
}

fn parseIdentity(allocator: std.mem.Allocator, bytes: []const u8) !Identity {
    if (bytes.len > max_identity_bytes) return error.IdentityTooLarge;

    const RawIdentity = struct {
        machine_id: []const u8,
        device_id: []const u8,
        public_key: []const u8,
        registered_at: []const u8,
        clock_offset_seconds: i64,
        app_version: []const u8,
    };

    var parsed = try std.json.parseFromSlice(RawIdentity, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_identity_bytes,
    });
    defer parsed.deinit();
    const raw = parsed.value;

    if (!signing.validMachineId(raw.machine_id)) return error.InvalidMachineId;
    if (!signing.validDeviceId(raw.device_id)) return error.InvalidDeviceId;
    if (!signing.validPublicKey(raw.public_key)) return error.InvalidPublicKey;
    if (raw.registered_at.len != 0 and !validIsoTimestamp(raw.registered_at)) return error.InvalidTimestamp;
    if (!validAppVersion(raw.app_version)) return error.InvalidAppVersion;

    var identity = Identity{
        .machine_id = undefined,
        .device_id = undefined,
        .public_key = undefined,
        .clock_offset_seconds = raw.clock_offset_seconds,
    };
    @memcpy(&identity.machine_id, raw.machine_id);
    @memcpy(&identity.device_id, raw.device_id);
    @memcpy(&identity.public_key, raw.public_key);
    if (raw.registered_at.len != 0) try identity.setRegisteredAt(raw.registered_at);
    try identity.setAppVersion(raw.app_version);
    return identity;
}

pub fn serializeIdentity(allocator: std.mem.Allocator, identity: *const Identity) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .machine_id = identity.machineId(),
        .device_id = identity.deviceId(),
        .public_key = identity.publicKey(),
        .registered_at = identity.registeredAt(),
        .clock_offset_seconds = identity.clock_offset_seconds,
        .app_version = identity.appVersion(),
    }, .{ .whitespace = .indent_2 });
}

pub fn writeSeedFile(io: Io, state_dir: Dir, seed: signing.Seed) !void {
    try paths.writeFileAtomic(io, state_dir, paths.device_key_file, &seed, paths.file_mode_private);
}

pub fn writeIdentityFile(io: Io, allocator: std.mem.Allocator, state_dir: Dir, identity: *const Identity) !void {
    const json = try serializeIdentity(allocator, identity);
    defer allocator.free(json);
    try paths.writeFileAtomic(io, state_dir, paths.identity_file, json, paths.file_mode_public);
}

/// Persist a successful registration response, keeping the file mode 0644.
pub fn persistRegistration(
    io: Io,
    allocator: std.mem.Allocator,
    state_dir: Dir,
    identity: *Identity,
    device_id: []const u8,
    registered_at: []const u8,
) !void {
    var updated = identity.*;
    try updated.setDeviceId(device_id);
    try updated.setRegisteredAt(registered_at);
    try writeIdentityFile(io, allocator, state_dir, &updated);
    identity.* = updated;
}

/// Persist a clock-skew correction derived from a 401 `error.server_time`.
pub fn persistClockOffset(
    io: Io,
    allocator: std.mem.Allocator,
    state_dir: Dir,
    identity: *Identity,
    offset_seconds: i64,
) !void {
    var updated = identity.*;
    updated.clock_offset_seconds = offset_seconds;
    try writeIdentityFile(io, allocator, state_dir, &updated);
    identity.* = updated;
}

pub const ResetReason = enum {
    missing,
    corrupt,
    machine_id_changed,
};

pub const Loaded = struct {
    identity: Identity,
    seed: signing.Seed,
    reset_reason: ?ResetReason = null,
    database_removed: bool = false,

    pub fn keyPair(self: *const Loaded) !signing.KeyPair {
        return signing.keyPairFromSeed(self.seed);
    }

    pub fn publicKey(self: *const Loaded) signing.PublicKeyBase64 {
        return self.identity.public_key;
    }
};

pub const LoadOptions = struct {
    machine_id: signing.MachineId,
    app_version: []const u8,
};

const SeedState = union(enum) {
    missing,
    corrupt,
    ok: signing.Seed,
};

const IdentityState = union(enum) {
    missing,
    corrupt,
    ok: Identity,
};

fn readSeedState(io: Io, allocator: std.mem.Allocator, state_dir: Dir) !SeedState {
    const bytes = state_dir.readFileAlloc(io, paths.device_key_file, allocator, .limited(signing.seed_len + 1)) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.StreamTooLong => return .corrupt,
        else => return err,
    };
    defer allocator.free(bytes);
    if (bytes.len != signing.seed_len) return .corrupt;
    var seed: signing.Seed = undefined;
    @memcpy(&seed, bytes);
    return .{ .ok = seed };
}

fn readIdentityState(io: Io, allocator: std.mem.Allocator, state_dir: Dir) !IdentityState {
    const bytes = state_dir.readFileAlloc(io, paths.identity_file, allocator, .limited(max_identity_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.StreamTooLong => return .corrupt,
        else => return err,
    };
    defer allocator.free(bytes);
    if (bytes.len > max_identity_bytes) return .corrupt;
    const identity = parseIdentity(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .corrupt,
    };
    return .{ .ok = identity };
}

pub fn loadOrCreate(
    io: Io,
    allocator: std.mem.Allocator,
    state_dir: Dir,
    options: LoadOptions,
) !Loaded {
    paths.removeStaleTemp(io, state_dir, paths.device_key_file);
    paths.removeStaleTemp(io, state_dir, paths.identity_file);

    var seed: ?signing.Seed = null;
    var seed_corrupt = false;
    switch (try readSeedState(io, allocator, state_dir)) {
        .missing => {},
        .corrupt => seed_corrupt = true,
        .ok => |value| seed = value,
    }

    var identity: ?Identity = null;
    var identity_corrupt = false;
    switch (try readIdentityState(io, allocator, state_dir)) {
        .missing => {},
        .corrupt => identity_corrupt = true,
        .ok => |value| identity = value,
    }

    var reset_reason: ?ResetReason = null;
    if (seed_corrupt or identity_corrupt) {
        reset_reason = .corrupt;
    } else if (seed == null and identity == null) {
        reset_reason = .missing;
    } else if (seed == null or identity == null) {
        reset_reason = .corrupt;
    } else {
        const loaded_identity = identity.?;
        if (!identityMatchesSeed(&loaded_identity, seed.?)) {
            reset_reason = .corrupt;
        } else if (!std.mem.eql(u8, &loaded_identity.machine_id, &options.machine_id)) {
            reset_reason = .machine_id_changed;
        }
    }

    if (reset_reason) |reason| {
        const database_removed = try paths.removeStateDatabase(io, state_dir);

        var fresh_seed: signing.Seed = undefined;
        try io.randomSecure(&fresh_seed);
        var fresh_identity = try initialIdentity(options.machine_id, fresh_seed, options.app_version);
        try writeSeedFile(io, state_dir, fresh_seed);
        try writeIdentityFile(io, allocator, state_dir, &fresh_identity);
        return .{
            .identity = fresh_identity,
            .seed = fresh_seed,
            .reset_reason = reason,
            .database_removed = database_removed,
        };
    }

    return .{
        .identity = identity.?,
        .seed = seed.?,
    };
}

pub fn readMachineIdFromDir(
    io: Io,
    allocator: std.mem.Allocator,
    dir: Dir,
    path: []const u8,
) !signing.MachineId {
    const bytes = dir.readFileAlloc(io, path, allocator, .limited(max_machine_id_file_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidMachineId,
        else => return err,
    };
    defer allocator.free(bytes);
    if (bytes.len > max_machine_id_file_bytes) return error.InvalidMachineId;
    return signing.normalizeMachineId(bytes) catch error.InvalidMachineId;
}

pub fn readMachineIdFile(io: Io, allocator: std.mem.Allocator, path: []const u8) !signing.MachineId {
    return readMachineIdFromDir(io, allocator, Dir.cwd(), path);
}

fn testSeed() signing.Seed {
    var seed: signing.Seed = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index);
    return seed;
}

test "initial identity derives the known vectors" {
    const machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;
    const identity = try initialIdentity(machine_id, testSeed(), "0.1.0");
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", identity.machineId());
    try std.testing.expectEqualStrings(
        "cb68a62a2740c9cf2468df253f0b2478dda5de9d9e42855e2a7c50cfa2c94cd4",
        identity.deviceId(),
    );
    try std.testing.expectEqualStrings("A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=", identity.publicKey());
    try std.testing.expectEqualStrings("0.1.0", identity.appVersion());
    try std.testing.expectEqualStrings("", identity.registeredAt());
    try std.testing.expect(!identity.isRegistered());
    try std.testing.expectEqual(@as(i64, 0), identity.clock_offset_seconds);
    try std.testing.expect(identityMatchesSeed(&identity, testSeed()));

    var other_seed = testSeed();
    other_seed[0] ^= 0xff;
    try std.testing.expect(!identityMatchesSeed(&identity, other_seed));
    try std.testing.expectError(error.InvalidAppVersion, initialIdentity(machine_id, testSeed(), ""));
}

test "identity file validation covers timestamps and versions" {
    try std.testing.expect(validIsoTimestamp("2026-12-17T12:34:56Z"));
    try std.testing.expect(!validIsoTimestamp("2026-12-17T12:34:56"));
    try std.testing.expect(!validIsoTimestamp("2026-13-17T12:34:56Z"));
    try std.testing.expect(!validIsoTimestamp("2026-12-17T24:00:00Z"));
    try std.testing.expect(!validIsoTimestamp("2026-12-17 12:34:56Z"));
    try std.testing.expect(validAppVersion("0.1.0"));
    try std.testing.expect(!validAppVersion(""));
    try std.testing.expect(!validAppVersion("bad\nversion"));
    var too_long: [max_app_version_len + 1]u8 = @splat('a');
    try std.testing.expect(!validAppVersion(&too_long));
}

test "loadOrCreate roundtrips seed and identity with file modes" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;
    const first = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = machine_id,
        .app_version = "0.1.0",
    });
    try std.testing.expectEqual(ResetReason.missing, first.reset_reason.?);
    try std.testing.expect(!first.database_removed);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", first.identity.machineId());
    try std.testing.expectEqualStrings(
        "cb68a62a2740c9cf2468df253f0b2478dda5de9d9e42855e2a7c50cfa2c94cd4",
        first.identity.deviceId(),
    );
    try std.testing.expectEqualStrings("0.1.0", first.identity.appVersion());
    try std.testing.expectEqualStrings("", first.identity.registeredAt());

    const key_stat = try tmp.dir.statFile(io, paths.device_key_file, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), key_stat.permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(u64, signing.seed_len), key_stat.size);

    const identity_stat = try tmp.dir.statFile(io, paths.identity_file, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), identity_stat.permissions.toMode() & 0o777);

    const seed_bytes = try tmp.dir.readFileAlloc(io, paths.device_key_file, allocator, .limited(64));
    defer allocator.free(seed_bytes);
    try std.testing.expectEqualSlices(u8, &first.seed, seed_bytes);

    const identity_json = try tmp.dir.readFileAlloc(io, paths.identity_file, allocator, .limited(identity_max_for_test));
    defer allocator.free(identity_json);
    try std.testing.expect(std.mem.indexOf(u8, identity_json, "\"machine_id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, identity_json, "\"clock_offset_seconds\": 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, identity_json, "\"registered_at\"") != null);

    const second = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = machine_id,
        .app_version = "0.2.0",
    });
    try std.testing.expect(second.reset_reason == null);
    try std.testing.expect(!second.database_removed);
    try std.testing.expectEqualSlices(u8, &first.seed, &second.seed);
    try std.testing.expectEqualStrings(first.identity.publicKey(), second.identity.publicKey());
    // The stored app_version is preserved until the next registration.
    try std.testing.expectEqualStrings("0.1.0", second.identity.appVersion());

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".device.key.tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".identity.json.tmp", .{}));
}

const identity_max_for_test = max_identity_bytes;

test "clock offset and registration persist across reloads" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;
    var loaded = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = machine_id,
        .app_version = "0.1.0",
    });
    const original_seed = loaded.seed;

    try persistClockOffset(io, allocator, tmp.dir, &loaded.identity, -1234);
    try std.testing.expectEqual(@as(i64, -1234), loaded.identity.clock_offset_seconds);

    try persistRegistration(
        io,
        allocator,
        tmp.dir,
        &loaded.identity,
        loaded.identity.deviceId(),
        "2026-12-17T12:34:56Z",
    );
    try std.testing.expectEqualStrings("2026-12-17T12:34:56Z", loaded.identity.registeredAt());
    try std.testing.expect(loaded.identity.isRegistered());

    const second = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = machine_id,
        .app_version = "0.1.0",
    });
    try std.testing.expect(second.reset_reason == null);
    try std.testing.expectEqualSlices(u8, &original_seed, &second.seed);
    try std.testing.expectEqual(@as(i64, -1234), second.identity.clock_offset_seconds);
    try std.testing.expectEqualStrings("2026-12-17T12:34:56Z", second.identity.registeredAt());

    const identity_stat = try tmp.dir.statFile(io, paths.identity_file, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), identity_stat.permissions.toMode() & 0o777);
}

test "corrupt identity or key files reset to a fresh pair" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try tmp.dir.writeFile(io, .{ .sub_path = paths.state_db_file, .data = "db" });
        try tmp.dir.writeFile(io, .{ .sub_path = paths.identity_file, .data = "{\"truncated\":" });

        const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try std.testing.expectEqual(ResetReason.corrupt, loaded.reset_reason.?);
        try std.testing.expect(loaded.database_removed);
        try std.testing.expect(!std.mem.eql(u8, &original.seed, &loaded.seed));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, paths.state_db_file, .{}));
        try std.testing.expect(identityMatchesSeed(&loaded.identity, loaded.seed));
        const key_stat = try tmp.dir.statFile(io, paths.device_key_file, .{});
        try std.testing.expectEqual(@as(u64, signing.seed_len), key_stat.size);
        const id_stat = try tmp.dir.statFile(io, paths.identity_file, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), id_stat.permissions.toMode() & 0o777);
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try tmp.dir.writeFile(io, .{ .sub_path = paths.device_key_file, .data = "short" });
        const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try std.testing.expectEqual(ResetReason.corrupt, loaded.reset_reason.?);
        try std.testing.expect(!std.mem.eql(u8, &original.seed, &loaded.seed));
        try std.testing.expect(identityMatchesSeed(&loaded.identity, loaded.seed));
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try tmp.dir.deleteFile(io, paths.device_key_file);
        const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try std.testing.expectEqual(ResetReason.corrupt, loaded.reset_reason.?);
        try std.testing.expect(!std.mem.eql(u8, &original.seed, &loaded.seed));
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const original = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        var other_seed = testSeed();
        other_seed[0] ^= 0xff;
        const mismatched = try initialIdentity(machine_id, other_seed, "0.1.0");
        try writeIdentityFile(io, allocator, tmp.dir, &mismatched);
        const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try std.testing.expectEqual(ResetReason.corrupt, loaded.reset_reason.?);
        try std.testing.expect(!std.mem.eql(u8, &original.seed, &loaded.seed));
        try std.testing.expect(identityMatchesSeed(&loaded.identity, loaded.seed));
    }
}

test "machine id change resets identity and purges state database" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const first_machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;
    var original = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = first_machine_id,
        .app_version = "0.1.0",
    });
    try persistRegistration(
        io,
        allocator,
        tmp.dir,
        &original.identity,
        original.identity.deviceId(),
        "2026-12-17T12:34:56Z",
    );
    try tmp.dir.writeFile(io, .{ .sub_path = paths.state_db_file, .data = "db" });
    try tmp.dir.writeFile(io, .{ .sub_path = paths.state_db_wal_file, .data = "wal" });

    const second_machine_id: signing.MachineId = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const reloaded = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = second_machine_id,
        .app_version = "0.1.0",
    });
    try std.testing.expectEqual(ResetReason.machine_id_changed, reloaded.reset_reason.?);
    try std.testing.expect(reloaded.database_removed);
    try std.testing.expect(!std.mem.eql(u8, &original.seed, &reloaded.seed));
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", reloaded.identity.machineId());
    const expected_device_id = signing.deriveDeviceId("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try std.testing.expectEqualStrings(&expected_device_id, reloaded.identity.deviceId());
    try std.testing.expectEqualStrings("", reloaded.identity.registeredAt());
    try std.testing.expect(!reloaded.identity.isRegistered());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, paths.state_db_file, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, paths.state_db_wal_file, .{}));
    try std.testing.expect(identityMatchesSeed(&reloaded.identity, reloaded.seed));
}

test "identity json ignores unknown fields and resets missing fields" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        const original_json = try serializeIdentity(allocator, &loaded.identity);
        defer allocator.free(original_json);
        // Embed an unknown field inside the object by replacing the trailing brace.
        const trimmed = std.mem.trimEnd(u8, original_json, "\n");
        const extra_json = try std.fmt.allocPrint(
            allocator,
            "{s},\"future_field\":\"ignored\"}}",
            .{trimmed[0 .. trimmed.len - 1]},
        );
        defer allocator.free(extra_json);
        try tmp.dir.writeFile(io, .{ .sub_path = paths.identity_file, .data = extra_json });
        const reloaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try std.testing.expect(reloaded.reset_reason == null);
        try std.testing.expectEqualSlices(u8, &loaded.seed, &reloaded.seed);
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        const json = try serializeIdentity(allocator, &loaded.identity);
        defer allocator.free(json);
        const missing = try std.mem.replaceOwned(u8, allocator, json, "\"app_version\"", "\"ignored_version\"");
        defer allocator.free(missing);
        try tmp.dir.writeFile(io, .{ .sub_path = paths.identity_file, .data = missing });
        const reloaded = try loadOrCreate(io, allocator, tmp.dir, .{
            .machine_id = machine_id,
            .app_version = "0.1.0",
        });
        try std.testing.expectEqual(ResetReason.corrupt, reloaded.reset_reason.?);
        try std.testing.expect(identityMatchesSeed(&reloaded.identity, reloaded.seed));
    }
}

test "stale temp files are cleaned on load" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = ".device.key.tmp", .data = "garbage" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".identity.json.tmp", .data = "garbage" });

    const machine_id: signing.MachineId = "0123456789abcdef0123456789abcdef".*;
    const loaded = try loadOrCreate(io, allocator, tmp.dir, .{
        .machine_id = machine_id,
        .app_version = "0.1.0",
    });
    try std.testing.expectEqual(ResetReason.missing, loaded.reset_reason.?);
    try std.testing.expect(identityMatchesSeed(&loaded.identity, loaded.seed));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".device.key.tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".identity.json.tmp", .{}));
}

test "machine id file normalizes and rejects malformed input" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "machine-id",
        .data = " \t0123456789ABCDEF0123456789ABCDEF\r\n",
    });
    const normalized = try readMachineIdFromDir(io, allocator, tmp.dir, "machine-id");
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", &normalized);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad-id", .data = "not-a-machine-id" });
    try std.testing.expectError(error.InvalidMachineId, readMachineIdFromDir(io, allocator, tmp.dir, "bad-id"));

    try std.testing.expectError(error.FileNotFound, readMachineIdFromDir(io, allocator, tmp.dir, "missing-id"));

    var oversized: [max_machine_id_file_bytes + 100]u8 = @splat('0');
    try tmp.dir.writeFile(io, .{ .sub_path = "large-id", .data = &oversized });
    try std.testing.expectError(error.InvalidMachineId, readMachineIdFromDir(io, allocator, tmp.dir, "large-id"));
}
