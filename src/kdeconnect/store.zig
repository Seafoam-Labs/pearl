//! Dedicated, privacy-bounded KDE Connect identity and trust store.
//! All paths are rooted below pearl/kdeconnect; SMS and notification bodies are
//! deliberately not represented here.
const std = @import("std");
const cert = @import("cert.zig");
const protocol = @import("protocol.zig");
const policy = @import("policy.zig");

pub const max_settings_bytes = 64 * 1024;
pub const max_device_metadata_bytes = 64 * 1024;
pub const max_custom_addresses = 16;
pub const max_filters = 64;
pub const max_commands = 128;
pub const IndicatorMode = enum { single, per_device };

pub const Settings = struct {
    arena: std.heap.ArenaAllocator,
    schema: u32 = 1,
    device_name: []const u8,
    custom_addresses: []const []const u8 = &.{},
    download_directory: []const u8 = "",
    clipboard_send: bool = false,
    clipboard_receive: bool = false,
    indicator_mode: IndicatorMode = .single,
    notification_filters: []const []const u8 = &.{},
    command_allowlist: []const []const u8 = &.{},
    plugin_defaults: []const u8 = "{}",

    pub fn deinit(self: *Settings) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn env(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

pub fn defaultConfigHome(allocator: std.mem.Allocator) ![]u8 {
    if (env("XDG_CONFIG_HOME")) |root| if (root.len != 0) return allocator.dupe(u8, root);
    const home = env("HOME") orelse return error.HomeNotFound;
    return std.fs.path.join(allocator, &.{ home, ".config" });
}

pub fn defaultCacheHome(allocator: std.mem.Allocator) ![]u8 {
    if (env("XDG_CACHE_HOME")) |root| if (root.len != 0) return allocator.dupe(u8, root);
    const home = env("HOME") orelse return error.HomeNotFound;
    return std.fs.path.join(allocator, &.{ home, ".cache" });
}

fn makePath(allocator: std.mem.Allocator, path: []const u8) !void {
    if (path.len == 0 or path.len > 4096) return error.InvalidPath;
    const mutable = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(mutable);
    var index: usize = 1;
    while (index <= mutable.len) : (index += 1) {
        if (index != mutable.len and mutable[index] != '/') continue;
        const saved = mutable[index];
        mutable[index] = 0;
        _ = std.c.mkdir(mutable.ptr, 0o700);
        mutable[index] = saved;
    }
}

fn readFileAlloc(allocator: std.mem.Allocator, path: [:0]const u8, maximum: usize, private: bool) ![]u8 {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = std.c.close(fd);
    if (private and std.c.fchmod(fd, 0o600) != 0) return error.PermissionDenied;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const count = std.c.read(fd, &buffer, buffer.len);
        if (count < 0) return error.ReadFailed;
        if (count == 0) break;
        if (result.items.len + @as(usize, @intCast(count)) > maximum) return error.FileTooLarge;
        try result.appendSlice(allocator, buffer[0..@intCast(count)]);
    }
    return result.toOwnedSlice(allocator);
}

fn writeAll(fd: std.c.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (count <= 0) return error.WriteFailed;
        offset += @intCast(count);
    }
}

fn writeAtomic(allocator: std.mem.Allocator, target: [:0]const u8, bytes: []const u8) !void {
    var random: [8]u8 = undefined;
    if (std.os.linux.errno(std.os.linux.getrandom(&random, random.len, 0)) != .SUCCESS) return error.RandomUnavailable;
    const suffix = std.fmt.bytesToHex(random, .lower);
    const temporary = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp-{s}", .{ target, suffix }, 0);
    defer allocator.free(temporary);
    const fd = std.c.open(temporary, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
    if (fd < 0) return error.TemporaryFileFailed;
    var closed = false;
    defer {
        if (!closed) _ = std.c.close(fd);
    }
    errdefer _ = std.c.unlink(temporary);
    try writeAll(fd, bytes);
    if (std.c.fchmod(fd, 0o600) != 0 or std.c.fsync(fd) != 0) return error.WriteFailed;
    _ = std.c.close(fd);
    closed = true;
    if (std.c.rename(temporary, target) != 0) return error.RenameFailed;
}

fn removeFile(path: [:0]const u8) void {
    _ = std.c.unlink(path);
}

fn join(allocator: std.mem.Allocator, base: []const u8, relative: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ base, relative }, 0);
}

fn stringField(object: std.json.ObjectMap, name: []const u8, maximum: usize) ![]const u8 {
    const value = object.get(name) orelse return error.MissingField;
    if (value != .string or value.string.len > maximum or !std.unicode.utf8ValidateSlice(value.string)) return error.InvalidSetting;
    return value.string;
}

fn boolField(object: std.json.ObjectMap, name: []const u8, default: bool) !bool {
    const value = object.get(name) orelse return default;
    if (value != .bool) return error.InvalidSetting;
    return value.bool;
}

fn stringArray(allocator: std.mem.Allocator, object: std.json.ObjectMap, name: []const u8, maximum_count: usize, maximum_text: usize) ![]const []const u8 {
    const value = object.get(name) orelse return &.{};
    if (value != .array or value.array.items.len > maximum_count) return error.InvalidSetting;
    const result = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, 0..) |item, index| {
        if (item != .string or item.string.len == 0 or item.string.len > maximum_text or !std.unicode.utf8ValidateSlice(item.string)) return error.InvalidSetting;
        result[index] = item.string;
    }
    return result;
}

pub fn defaultSettings(allocator: std.mem.Allocator, device_name: []const u8) !Settings {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const safe_name = try @import("protocol.zig").sanitizeDeviceName(a, device_name);
    var result: Settings = .{
        .arena = arena,
        .device_name = safe_name,
        .download_directory = try a.dupe(u8, ""),
        .plugin_defaults = try a.dupe(u8, "{}"),
    };
    result.arena = arena;
    return result;
}

pub fn parseSettings(allocator: std.mem.Allocator, bytes: []const u8) !Settings {
    if (bytes.len == 0 or bytes.len > max_settings_bytes or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidSettings;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error", .max_value_len = max_settings_bytes });
    if (value != .object) return error.InvalidSettings;
    const object = value.object;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const name = entry.key_ptr.*;
        const known = std.mem.eql(u8, name, "schema") or std.mem.eql(u8, name, "device_name") or std.mem.eql(u8, name, "custom_addresses") or std.mem.eql(u8, name, "download_directory") or std.mem.eql(u8, name, "clipboard_send") or std.mem.eql(u8, name, "clipboard_receive") or std.mem.eql(u8, name, "indicator_mode") or std.mem.eql(u8, name, "notification_filters") or std.mem.eql(u8, name, "command_allowlist") or std.mem.eql(u8, name, "plugin_defaults");
        if (!known) return error.InvalidSetting;
    }
    const schema_value = object.get("schema") orelse return error.MissingField;
    if (schema_value != .integer or schema_value.integer != 1) return error.UnsupportedSchema;
    const name_value = object.get("device_name") orelse return error.MissingField;
    if (name_value != .string) return error.InvalidSetting;
    const safe_name = try protocol.sanitizeDeviceName(a, name_value.string);
    const directory = if (object.get("download_directory") != null) try stringField(object, "download_directory", policy.max_download_directory_bytes) else "";
    if (directory.len != 0 and !policy.validDownloadDirectory(directory)) return error.InvalidDownloadDirectory;
    const mode = if (object.get("indicator_mode")) |mode_value| blk: {
        if (mode_value != .string) return error.InvalidSetting;
        if (std.mem.eql(u8, mode_value.string, "single")) break :blk IndicatorMode.single;
        if (std.mem.eql(u8, mode_value.string, "per_device")) break :blk IndicatorMode.per_device;
        return error.InvalidSetting;
    } else IndicatorMode.single;
    var plugin_defaults: []const u8 = "{}";
    if (object.get("plugin_defaults")) |defaults| {
        if (defaults != .object) return error.InvalidSetting;
        plugin_defaults = try std.json.Stringify.valueAlloc(a, defaults, .{});
        if (plugin_defaults.len > 16 * 1024) return error.InvalidSetting;
    }
    var result: Settings = .{
        .arena = arena,
        .device_name = safe_name,
        .custom_addresses = try stringArray(a, object, "custom_addresses", max_custom_addresses, 256),
        .download_directory = try a.dupe(u8, directory),
        .clipboard_send = try boolField(object, "clipboard_send", false),
        .clipboard_receive = try boolField(object, "clipboard_receive", false),
        .indicator_mode = mode,
        .notification_filters = try stringArray(a, object, "notification_filters", max_filters, 256),
        .command_allowlist = try stringArray(a, object, "command_allowlist", max_commands, 512),
        .plugin_defaults = plugin_defaults,
    };
    result.arena = arena;
    return result;
}

pub fn encodeSettings(allocator: std.mem.Allocator, settings: Settings) ![]u8 {
    if (settings.schema != 1 or settings.device_name.len == 0 or settings.device_name.len > 256) return error.InvalidSettings;
    if (settings.download_directory.len != 0 and !policy.validDownloadDirectory(settings.download_directory)) return error.InvalidDownloadDirectory;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try std.json.parseFromSliceLeaky(std.json.Value, a, settings.plugin_defaults, .{ .max_value_len = 16 * 1024 });
    if (defaults != .object) return error.InvalidSettings;
    const Wire = struct {
        schema: u32,
        device_name: []const u8,
        custom_addresses: []const []const u8,
        download_directory: []const u8,
        clipboard_send: bool,
        clipboard_receive: bool,
        indicator_mode: []const u8,
        notification_filters: []const []const u8,
        command_allowlist: []const []const u8,
        plugin_defaults: std.json.Value,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, Wire{
        .schema = settings.schema,
        .device_name = settings.device_name,
        .custom_addresses = settings.custom_addresses,
        .download_directory = settings.download_directory,
        .clipboard_send = settings.clipboard_send,
        .clipboard_receive = settings.clipboard_receive,
        .indicator_mode = @tagName(settings.indicator_mode),
        .notification_filters = settings.notification_filters,
        .command_allowlist = settings.command_allowlist,
        .plugin_defaults = defaults,
    }, .{});
    if (json.len > max_settings_bytes) {
        allocator.free(json);
        return error.SettingsTooLarge;
    }
    return json;
}

const LoadedIdentity = struct {
    device_id: []u8,
    value: cert.Identity,
    fn deinit(self: *LoadedIdentity, allocator: std.mem.Allocator) void {
        @memset(&self.value.private_key_pem_storage, 0);
        allocator.free(self.device_id);
    }
};

fn loadOrCreateIdentity(allocator: std.mem.Allocator, root: []const u8, io: std.Io) !LoadedIdentity {
    const identity_dir = try join(allocator, root, "identity");
    defer allocator.free(identity_dir);
    try makePath(allocator, identity_dir);
    const key_path = try join(allocator, identity_dir, "private-key.pem");
    defer allocator.free(key_path);
    const certificate_path = try join(allocator, identity_dir, "certificate.pem");
    defer allocator.free(certificate_path);
    const key = readFileAlloc(allocator, key_path, cert.max_private_key_pem_len, true) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const certificate = readFileAlloc(allocator, certificate_path, cert.max_certificate_pem_len, false) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (key == null and certificate == null) {
        var random: [32]u8 = undefined;
        io.random(&random);
        const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
        var id: [32]u8 = undefined;
        for (random, 0..) |byte, index| id[index] = alphabet[byte % alphabet.len];
        var generated = try cert.generate(io, &id);
        errdefer @memset(&generated.private_key_pem_storage, 0);
        try writeAtomic(allocator, key_path, generated.privateKeyPem());
        try writeAtomic(allocator, certificate_path, generated.certificatePem());
        return .{ .device_id = try allocator.dupe(u8, &id), .value = generated };
    }
    if (key == null or certificate == null) return error.IncompleteIdentity;
    defer allocator.free(key.?);
    defer allocator.free(certificate.?);
    var parsed = try cert.parseCertificate(certificate.?);
    const id = parsed.commonName();
    if (!protocol.validDeviceId(id)) return error.InvalidIdentity;
    if (!std.mem.startsWith(u8, std.mem.trim(u8, key.?, " \t\r\n"), "-----BEGIN PRIVATE KEY-----")) return error.InvalidPrivateKey;
    var value: cert.Identity = .{ .certificate = parsed };
    @memcpy(value.certificate_pem_storage[0..certificate.?.len], certificate.?);
    value.certificate_pem_len = certificate.?.len;
    @memcpy(value.private_key_pem_storage[0..key.?.len], key.?);
    value.private_key_pem_len = key.?.len;
    return .{ .device_id = try allocator.dupe(u8, id), .value = value };
}

pub const DeviceRecord = struct {
    arena: std.heap.ArenaAllocator,
    device_id: []const u8,
    certificate: cert.Certificate,
    metadata: []const u8,
    pub fn deinit(self: *DeviceRecord) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    config_root: [:0]u8,
    cache_root: [:0]u8,
    device_id: []u8,
    identity: cert.Identity,
    settings: Settings,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config_home: []const u8, cache_home: []const u8) !Store {
        if (!policy.validDownloadDirectory(config_home) or !policy.validDownloadDirectory(cache_home)) return error.InvalidPath;
        const config_root = try join(allocator, config_home, "pearl/kdeconnect");
        errdefer allocator.free(config_root);
        const cache_root = try join(allocator, cache_home, "pearl/kdeconnect");
        errdefer allocator.free(cache_root);
        try makePath(allocator, config_root);
        try makePath(allocator, cache_root);
        var loaded = try loadOrCreateIdentity(allocator, config_root, io);
        errdefer loaded.deinit(allocator);
        const settings_path = try join(allocator, config_root, "settings.json");
        defer allocator.free(settings_path);
        var settings = if (readFileAlloc(allocator, settings_path, max_settings_bytes, false)) |bytes| blk: {
            defer allocator.free(bytes);
            break :blk try parseSettings(allocator, bytes);
        } else |err| switch (err) {
            error.FileNotFound => try defaultSettings(allocator, "Pearl"),
            else => return err,
        };
        errdefer settings.deinit();
        return .{
            .allocator = allocator,
            .config_root = config_root,
            .cache_root = cache_root,
            .device_id = loaded.device_id,
            .identity = loaded.value,
            .settings = settings,
        };
    }

    pub fn deinit(self: *Store) void {
        @memset(&self.identity.private_key_pem_storage, 0);
        self.allocator.free(self.device_id);
        self.allocator.free(self.config_root);
        self.allocator.free(self.cache_root);
        self.settings.deinit();
        self.* = undefined;
    }

    pub fn saveSettings(self: *Store, settings: Settings) !void {
        const json = try encodeSettings(self.allocator, settings);
        defer self.allocator.free(json);
        const path = try join(self.allocator, self.config_root, "settings.json");
        defer self.allocator.free(path);
        try writeAtomic(self.allocator, path, json);
        self.settings.deinit();
        self.settings = settings;
    }

    fn deviceDirectory(self: *Store, device_id: []const u8) ![:0]u8 {
        if (!protocol.validDeviceId(device_id)) return error.InvalidDeviceId;
        const devices = try join(self.allocator, self.config_root, "devices");
        defer self.allocator.free(devices);
        try makePath(self.allocator, devices);
        return join(self.allocator, devices, device_id);
    }

    pub fn saveDevice(self: *Store, device_id: []const u8, certificate: *const cert.Certificate, metadata: []const u8) !void {
        if (metadata.len > max_device_metadata_bytes or !std.unicode.utf8ValidateSlice(metadata)) return error.InvalidMetadata;
        const directory = try self.deviceDirectory(device_id);
        defer self.allocator.free(directory);
        try makePath(self.allocator, directory);
        const certificate_path = try join(self.allocator, directory, "certificate.pem");
        defer self.allocator.free(certificate_path);
        const metadata_path = try join(self.allocator, directory, "device.json");
        defer self.allocator.free(metadata_path);
        var pem: [cert.max_certificate_pem_len]u8 = undefined;
        const encoded = try cert.encodeCertificatePem(certificate.der(), &pem);
        try writeAtomic(self.allocator, certificate_path, encoded);
        try writeAtomic(self.allocator, metadata_path, metadata);
    }

    pub fn loadDevice(self: *Store, device_id: []const u8) !?DeviceRecord {
        const directory = try self.deviceDirectory(device_id);
        defer self.allocator.free(directory);
        const certificate_path = try join(self.allocator, directory, "certificate.pem");
        defer self.allocator.free(certificate_path);
        const metadata_path = try join(self.allocator, directory, "device.json");
        defer self.allocator.free(metadata_path);
        const certificate_bytes = readFileAlloc(self.allocator, certificate_path, cert.max_certificate_pem_len, false) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(certificate_bytes);
        const metadata_bytes = readFileAlloc(self.allocator, metadata_path, max_device_metadata_bytes, false) catch |err| switch (err) {
            error.FileNotFound => return error.IncompleteDevice,
            else => return err,
        };
        defer self.allocator.free(metadata_bytes);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const parsed = try cert.parseCertificate(certificate_bytes);
        if (!std.mem.eql(u8, parsed.commonName(), device_id)) return error.CertificateMismatch;
        const owned_id = try arena.allocator().dupe(u8, device_id);
        const owned_metadata = try arena.allocator().dupe(u8, metadata_bytes);
        return .{ .device_id = owned_id, .certificate = parsed, .metadata = owned_metadata, .arena = arena };
    }

    /// Enumerate pinned devices from the dedicated store. The returned records
    /// and the slice both belong to the caller.
    pub fn loadDeviceRecords(self: *Store, allocator: std.mem.Allocator) ![]DeviceRecord {
        var records: std.ArrayList(DeviceRecord) = .empty;
        errdefer {
            for (records.items) |*record| record.deinit();
            records.deinit(allocator);
        }
        const devices = try join(self.allocator, self.config_root, "devices");
        defer self.allocator.free(devices);
        const directory = std.c.opendir(devices.ptr) orelse return allocator.alloc(DeviceRecord, 0);
        defer _ = std.c.closedir(directory);
        while (std.c.readdir(directory)) |entry| {
            if (records.items.len >= 32) break;
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
            if (!protocol.validDeviceId(name)) continue;
            if (self.loadDevice(name) catch null) |record| try records.append(allocator, record);
        }
        return records.toOwnedSlice(allocator);
    }

    pub fn removeDevice(self: *Store, device_id: []const u8) !void {
        const directory = try self.deviceDirectory(device_id);
        defer self.allocator.free(directory);
        const certificate_path = try join(self.allocator, directory, "certificate.pem");
        defer self.allocator.free(certificate_path);
        const metadata_path = try join(self.allocator, directory, "device.json");
        defer self.allocator.free(metadata_path);
        removeFile(certificate_path);
        removeFile(metadata_path);
        _ = std.c.rmdir(directory);
    }
};

test "settings schema round trip preserves privacy and plugin defaults" {
    const testing = std.testing;
    var settings = try defaultSettings(testing.allocator, "Pearl: Test");
    defer settings.deinit();
    const encoded = try encodeSettings(testing.allocator, settings);
    defer testing.allocator.free(encoded);
    var decoded = try parseSettings(testing.allocator, encoded);
    defer decoded.deinit();
    try testing.expectEqualStrings("Pearl Test", decoded.device_name);
    try testing.expect(!decoded.clipboard_send and !decoded.clipboard_receive);
    try testing.expectEqual(IndicatorMode.single, decoded.indicator_mode);
}

test "settings reject unknown fields and unsafe directories" {
    const testing = std.testing;
    try testing.expectError(error.InvalidSetting, parseSettings(testing.allocator, "{\"schema\":1,\"device_name\":\"Pearl\",\"extra\":true}"));
    try testing.expectError(error.InvalidDownloadDirectory, parseSettings(testing.allocator, "{\"schema\":1,\"device_name\":\"Pearl\",\"download_directory\":\"relative\"}"));
}
