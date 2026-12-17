//! Build-time defaults, `/etc/kelpie.conf` QA overrides and CLI precedence.
//!
//! Precedence is CLI > config file > build options. Unknown config keys are
//! collected once per key so the logger can report them without failing
//! startup. Pure Zig std: no GLib/GIO, GTK, libcurl or SQLite imports.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;

const build_options = @import("build_options");
const paths = @import("paths");
const log = @import("log");

pub const max_config_bytes = 64 * 1024;
pub const max_path_len = 4096;
pub const max_url_len = 8192;

pub const Defaults = struct {
    api_base: []const u8 = build_options.api_url,
    ws_url: []const u8 = build_options.ws_url,
    app_version: []const u8 = build_options.app_version,
    allow_insecure_http: bool = false,
    log_level: log.Level = .info,
    state_dir: []const u8 = paths.state_dir_default,
    config_path: []const u8 = paths.config_path_default,
};

pub const build_defaults: Defaults = .{};

pub const Config = struct {
    allocator: std.mem.Allocator,
    api_base: []u8,
    ws_url: []u8,
    app_version: []u8,
    allow_insecure_http: bool,
    attestation_secret_file: ?[]u8,
    log_level: log.Level,
    state_dir: []u8,
    config_path: []u8,
    machine_id_file: ?[]u8,
    unknown_keys: [][]u8,

    pub fn deinit(self: *Config) void {
        self.allocator.free(self.api_base);
        self.allocator.free(self.ws_url);
        self.allocator.free(self.app_version);
        if (self.attestation_secret_file) |path| self.allocator.free(path);
        self.allocator.free(self.state_dir);
        self.allocator.free(self.config_path);
        if (self.machine_id_file) |path| self.allocator.free(path);
        for (self.unknown_keys) |key| self.allocator.free(key);
        self.allocator.free(self.unknown_keys);
        self.* = undefined;
    }

    /// Report each unknown config key exactly once via the redacting logger.
    pub fn logUnknownKeys(self: *const Config, io: Io, logger: log.Logger) void {
        for (self.unknown_keys) |key| {
            logger.event(io, .warn, "config_unknown_key", &.{
                .{ .key = "config_key", .value = .{ .text = key } },
            });
        }
    }
};

pub const FileValues = struct {
    api_base: ?[]const u8 = null,
    ws_url: ?[]const u8 = null,
    allow_insecure_http: ?bool = null,
    attestation_secret_file: ?[]const u8 = null,
    log_level: ?log.Level = null,
    unknown_keys: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *FileValues, allocator: std.mem.Allocator) void {
        self.unknown_keys.deinit(allocator);
        self.* = undefined;
    }
};

pub const CliOverrides = struct {
    config_path: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    machine_id_file: ?[]const u8 = null,
    log_level: ?log.Level = null,
};

pub const CliOptions = struct {
    allow_test_hooks: bool = false,
};

pub const LoadOptions = struct {
    allow_test_hooks: bool = false,
    /// Enforce root ownership for the default `/etc/kelpie.conf` path.
    check_default_config_owner: bool = true,
    default_config_path: []const u8 = paths.config_path_default,
};

fn hasControl(text: []const u8) bool {
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return true;
    return false;
}

fn validKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 64) return false;
    for (key) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    }
    return true;
}

pub fn validPathValue(text: []const u8) bool {
    return text.len > 0 and text.len <= max_path_len and !hasControl(text);
}

pub fn validSecretFilePath(text: []const u8) bool {
    return validPathValue(text) and std.fs.path.isAbsolute(text);
}

fn validUrl(text: []const u8, comptime schemes: []const []const u8) bool {
    if (text.len == 0 or text.len > max_url_len) return false;
    for (text) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return false;
    }
    const scheme = blk: {
        for (schemes) |candidate| {
            if (std.mem.startsWith(u8, text, candidate)) break :blk candidate;
        }
        return false;
    };
    const rest = text[scheme.len..];
    if (rest.len == 0) return false;
    var authority_end: usize = 0;
    while (authority_end < rest.len and rest[authority_end] != '/' and rest[authority_end] != '?' and rest[authority_end] != '#') : (authority_end += 1) {}
    return authority_end > 0;
}

pub fn validHttpUrl(text: []const u8) bool {
    return validUrl(text, &.{ "https://", "http://" });
}

pub fn validWsUrl(text: []const u8) bool {
    return validUrl(text, &.{ "wss://", "ws://" });
}

fn isSecureHttpUrl(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "https://");
}

fn isSecureWsUrl(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "wss://");
}

fn validAppVersion(text: []const u8) bool {
    if (text.len == 0 or text.len > 64) return false;
    return !hasControl(text) and std.unicode.utf8ValidateSlice(text);
}

fn parseBoolean(text: []const u8) ?bool {
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

/// Parse a bounded key=value config file. Returned slices borrow `text`.
pub fn parseFile(allocator: std.mem.Allocator, text: []const u8) !FileValues {
    if (text.len > max_config_bytes) return error.ConfigTooLarge;
    var values: FileValues = .{};
    errdefer values.deinit(allocator);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, std.ascii.whitespace[0..]);
        if (line.len == 0 or line[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidConfigLine;
        const key = std.mem.trim(u8, line[0..equals], std.ascii.whitespace[0..]);
        const value = std.mem.trim(u8, line[equals + 1 ..], std.ascii.whitespace[0..]);
        if (!validKey(key) or hasControl(value)) return error.InvalidConfigLine;

        if (std.mem.eql(u8, key, "api_base")) {
            if (!validHttpUrl(value)) return error.InvalidApiUrl;
            values.api_base = value;
        } else if (std.mem.eql(u8, key, "ws_url")) {
            if (!validWsUrl(value)) return error.InvalidWsUrl;
            values.ws_url = value;
        } else if (std.mem.eql(u8, key, "allow_insecure_http")) {
            values.allow_insecure_http = parseBoolean(value) orelse return error.InvalidBoolean;
        } else if (std.mem.eql(u8, key, "attestation_secret_file")) {
            if (!validSecretFilePath(value)) return error.InvalidSecretFilePath;
            values.attestation_secret_file = value;
        } else if (std.mem.eql(u8, key, "log_level")) {
            values.log_level = log.parseLevel(value) orelse return error.InvalidLogLevel;
        } else {
            var seen = false;
            for (values.unknown_keys.items) |existing| {
                if (std.mem.eql(u8, existing, key)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try values.unknown_keys.append(allocator, key);
        }
    }
    return values;
}

/// Parse daemon CLI arguments (excluding argv[0]).
pub fn parseCli(args: []const []const u8, options: CliOptions) !CliOverrides {
    var overrides: CliOverrides = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--config") or
            std.mem.eql(u8, arg, "--state-dir") or
            std.mem.eql(u8, arg, "--machine-id-file") or
            std.mem.eql(u8, arg, "--log-level"))
        {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            const value = args[index];
            if (std.mem.eql(u8, arg, "--log-level")) {
                overrides.log_level = log.parseLevel(value) orelse return error.InvalidLogLevel;
                continue;
            }
            if (!validPathValue(value)) return error.InvalidPath;
            if (std.mem.eql(u8, arg, "--config")) {
                overrides.config_path = value;
            } else if (std.mem.eql(u8, arg, "--state-dir")) {
                overrides.state_dir = value;
            } else {
                if (!options.allow_test_hooks) return error.MachineIdFileNotAllowed;
                overrides.machine_id_file = value;
            }
        } else {
            return error.UnknownArgument;
        }
    }
    return overrides;
}

/// Resolve CLI overrides over parsed file values over build defaults.
pub fn resolve(
    allocator: std.mem.Allocator,
    cli: CliOverrides,
    file_values: *const FileValues,
    defaults: Defaults,
) !Config {
    const api_base = file_values.api_base orelse defaults.api_base;
    const ws_url = file_values.ws_url orelse defaults.ws_url;
    const allow_insecure_http = file_values.allow_insecure_http orelse defaults.allow_insecure_http;
    const attestation_secret_file = file_values.attestation_secret_file;
    const log_level = cli.log_level orelse file_values.log_level orelse defaults.log_level;
    const config_path = cli.config_path orelse defaults.config_path;
    const state_dir = cli.state_dir orelse defaults.state_dir;
    const machine_id_file = cli.machine_id_file;
    const app_version = defaults.app_version;

    if (!validHttpUrl(api_base)) return error.InvalidApiUrl;
    if (!allow_insecure_http and !isSecureHttpUrl(api_base)) return error.InsecureApiUrl;
    if (!validWsUrl(ws_url)) return error.InvalidWsUrl;
    if (!allow_insecure_http and !isSecureWsUrl(ws_url)) return error.InsecureWsUrl;
    if (attestation_secret_file) |path| {
        if (!validSecretFilePath(path)) return error.InvalidSecretFilePath;
    }
    if (!validPathValue(config_path)) return error.InvalidConfigPath;
    if (!validPathValue(state_dir)) return error.InvalidStateDir;
    if (machine_id_file) |path| {
        if (!validPathValue(path)) return error.InvalidMachineIdFile;
    }
    if (!validAppVersion(app_version)) return error.InvalidAppVersion;

    const api_copy = try allocator.dupe(u8, api_base);
    errdefer allocator.free(api_copy);
    const ws_copy = try allocator.dupe(u8, ws_url);
    errdefer allocator.free(ws_copy);
    const app_version_copy = try allocator.dupe(u8, app_version);
    errdefer allocator.free(app_version_copy);
    const attestation_copy: ?[]u8 = if (attestation_secret_file) |path|
        try allocator.dupe(u8, path)
    else
        null;
    errdefer if (attestation_copy) |path| allocator.free(path);
    const state_dir_copy = try allocator.dupe(u8, state_dir);
    errdefer allocator.free(state_dir_copy);
    const config_path_copy = try allocator.dupe(u8, config_path);
    errdefer allocator.free(config_path_copy);
    const machine_id_copy: ?[]u8 = if (machine_id_file) |path|
        try allocator.dupe(u8, path)
    else
        null;
    errdefer if (machine_id_copy) |path| allocator.free(path);

    const unknown_slice = try allocator.alloc([]u8, file_values.unknown_keys.items.len);
    var unknown_filled: usize = 0;
    errdefer {
        for (unknown_slice[0..unknown_filled]) |key| allocator.free(key);
        allocator.free(unknown_slice);
    }
    for (file_values.unknown_keys.items) |key| {
        const copy = try allocator.dupe(u8, key);
        unknown_slice[unknown_filled] = copy;
        unknown_filled += 1;
    }

    return .{
        .allocator = allocator,
        .api_base = api_copy,
        .ws_url = ws_copy,
        .app_version = app_version_copy,
        .allow_insecure_http = allow_insecure_http,
        .attestation_secret_file = attestation_copy,
        .log_level = log_level,
        .state_dir = state_dir_copy,
        .config_path = config_path_copy,
        .machine_id_file = machine_id_copy,
        .unknown_keys = unknown_slice,
    };
}

/// Pure metadata rule for the default `/etc/kelpie.conf`: regular, root-owned
/// and not group/world writable.
pub fn validDefaultConfigOwnership(owner_uid: u32, mode: u32) bool {
    return owner_uid == 0 and (mode & 0o022) == 0;
}

fn defaultConfigOwnerUid(io: Io, path: []const u8) !u32 {
    _ = io;
    if (builtin.os.tag != .linux) return 0;
    const linux = std.os.linux;
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    if (path.len >= buffer.len) return error.NameTooLong;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    const z_path: [*:0]const u8 = @ptrCast(buffer[0 .. path.len + 1].ptr);
    var statx: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(
        linux.AT.FDCWD,
        z_path,
        linux.AT.NO_AUTOMOUNT,
        .{ .UID = true, .MODE = true, .TYPE = true },
        &statx,
    );
    switch (linux.errno(rc)) {
        .SUCCESS => {
            if (!statx.mask.UID) return error.Unexpected;
            return statx.uid;
        },
        .NOENT => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        else => return error.Unexpected,
    }
}

fn loadConfigBytes(
    allocator: std.mem.Allocator,
    io: Io,
    config_path: []const u8,
    explicit: bool,
    check_default_owner: bool,
) !?[]u8 {
    const cwd = Dir.cwd();
    if (!explicit) {
        const stat = cwd.statFile(io, config_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (stat.kind != .file) return error.InvalidConfigFile;
        if (stat.size > max_config_bytes) return error.ConfigTooLarge;
        const mode: u32 = @intCast(stat.permissions.toMode());
        if (check_default_owner) {
            const uid = try defaultConfigOwnerUid(io, config_path);
            if (!validDefaultConfigOwnership(uid, mode)) return error.InvalidConfigPermissions;
        } else if ((mode & 0o022) != 0) {
            return error.InvalidConfigPermissions;
        }
    }

    const bytes = cwd.readFileAlloc(io, config_path, allocator, .limited(max_config_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => if (explicit) return error.ConfigNotFound else return null,
        error.StreamTooLong => return error.ConfigTooLarge,
        else => return err,
    };
    errdefer allocator.free(bytes);
    if (bytes.len > max_config_bytes) return error.ConfigTooLarge;
    return bytes;
}

/// Load CLI + config file + build defaults in precedence order.
/// `args` excludes argv[0].
pub fn load(
    allocator: std.mem.Allocator,
    io: Io,
    args: []const []const u8,
    options: LoadOptions,
) !Config {
    const cli = try parseCli(args, .{ .allow_test_hooks = options.allow_test_hooks });
    const explicit = cli.config_path != null;
    const config_path = cli.config_path orelse options.default_config_path;

    const file_bytes = try loadConfigBytes(
        allocator,
        io,
        config_path,
        explicit,
        options.check_default_config_owner,
    );
    defer if (file_bytes) |bytes| allocator.free(bytes);

    var file_values: FileValues = .{};
    defer file_values.deinit(allocator);
    if (file_bytes) |bytes| {
        file_values = try parseFile(allocator, bytes);
    }

    var defaults = build_defaults;
    defaults.config_path = options.default_config_path;
    return resolve(allocator, cli, &file_values, defaults);
}

test "build defaults expose the configured endpoints and paths" {
    const allocator = std.testing.allocator;
    var empty: FileValues = .{};
    defer empty.deinit(allocator);
    var config = try resolve(allocator, .{}, &empty, build_defaults);
    defer config.deinit();

    try std.testing.expectEqualStrings(build_options.api_url, config.api_base);
    try std.testing.expectEqualStrings(build_options.ws_url, config.ws_url);
    try std.testing.expectEqualStrings(build_options.app_version, config.app_version);
    try std.testing.expectEqual(log.Level.info, config.log_level);
    try std.testing.expect(!config.allow_insecure_http);
    try std.testing.expect(config.attestation_secret_file == null);
    try std.testing.expectEqualStrings(paths.state_dir_default, config.state_dir);
    try std.testing.expectEqualStrings(paths.config_path_default, config.config_path);
    try std.testing.expect(config.machine_id_file == null);
    try std.testing.expectEqual(@as(usize, 0), config.unknown_keys.len);
}

test "config file parses comments, values and deduped unknown keys" {
    const allocator = std.testing.allocator;
    const text =
        \\# QA overrides
        \\
        \\  api_base = https://example.test/base
        \\ws_url=wss://example.test/prod
        \\allow_insecure_http=false
        \\attestation_secret_file=/run/kelpie/app_attest.secret
        \\log_level=debug
        \\future_key=ignored
        \\future_key=ignored-again
        \\future_other=value
        \\
    ;
    var values = try parseFile(allocator, text);
    defer values.deinit(allocator);
    try std.testing.expectEqualStrings("https://example.test/base", values.api_base.?);
    try std.testing.expectEqualStrings("wss://example.test/prod", values.ws_url.?);
    try std.testing.expectEqual(false, values.allow_insecure_http.?);
    try std.testing.expectEqualStrings("/run/kelpie/app_attest.secret", values.attestation_secret_file.?);
    try std.testing.expectEqual(log.Level.debug, values.log_level.?);
    try std.testing.expectEqual(@as(usize, 2), values.unknown_keys.items.len);
    try std.testing.expectEqualStrings("future_key", values.unknown_keys.items[0]);
    try std.testing.expectEqualStrings("future_other", values.unknown_keys.items[1]);
}

test "config file rejects malformed lines and invalid values" {
    const allocator = std.testing.allocator;
    const bad_cases = [_]struct { text: []const u8, expected: anyerror }{
        .{ .text = "api_base\n", .expected = error.InvalidConfigLine },
        .{ .text = "=value\n", .expected = error.InvalidConfigLine },
        .{ .text = "api_base=ftp://example.test\n", .expected = error.InvalidApiUrl },
        .{ .text = "ws_url=https://example.test\n", .expected = error.InvalidWsUrl },
        .{ .text = "allow_insecure_http=yes\n", .expected = error.InvalidBoolean },
        .{ .text = "log_level=trace\n", .expected = error.InvalidLogLevel },
        .{ .text = "attestation_secret_file=relative.secret\n", .expected = error.InvalidSecretFilePath },
        .{ .text = "log_level=info\x01\n", .expected = error.InvalidConfigLine },
        .{ .text = "future_key\n", .expected = error.InvalidConfigLine },
    };
    for (bad_cases) |case| {
        try std.testing.expectError(case.expected, parseFile(allocator, case.text));
    }

    var oversized: [max_config_bytes + 1]u8 = @splat('#');
    try std.testing.expectError(error.ConfigTooLarge, parseFile(allocator, &oversized));
}

test "CLI overrides file values which override build defaults" {
    const allocator = std.testing.allocator;
    var values = try parseFile(
        allocator,
        "api_base=http://127.0.0.1:8080\n" ++
            "ws_url=ws://127.0.0.1:8080/ws\n" ++
            "allow_insecure_http=true\n" ++
            "attestation_secret_file=/tmp/dev-attest.secret\n" ++
            "log_level=warn\n" ++
            "future_config=abc\n" ++
            "future_config=again\n",
    );
    defer values.deinit(allocator);

    const args = [_][]const u8{
        "--config",
        "/tmp/kelpie.conf",
        "--state-dir",
        "/tmp/kelpie-state",
        "--log-level",
        "debug",
    };
    const cli = try parseCli(&args, .{ .allow_test_hooks = false });
    var config = try resolve(allocator, cli, &values, build_defaults);
    defer config.deinit();

    try std.testing.expectEqualStrings("http://127.0.0.1:8080", config.api_base);
    try std.testing.expectEqualStrings("ws://127.0.0.1:8080/ws", config.ws_url);
    try std.testing.expect(config.allow_insecure_http);
    try std.testing.expectEqualStrings("/tmp/dev-attest.secret", config.attestation_secret_file.?);
    try std.testing.expectEqual(log.Level.debug, config.log_level);
    try std.testing.expectEqualStrings("/tmp/kelpie-state", config.state_dir);
    try std.testing.expectEqualStrings("/tmp/kelpie.conf", config.config_path);
    try std.testing.expectEqualStrings(build_options.app_version, config.app_version);
    try std.testing.expectEqual(@as(usize, 1), config.unknown_keys.len);
    try std.testing.expectEqualStrings("future_config", config.unknown_keys[0]);
}

test "insecure URLs require the explicit QA override" {
    const allocator = std.testing.allocator;
    var values: FileValues = .{};
    defer values.deinit(allocator);

    values.api_base = "http://127.0.0.1:8080";
    try std.testing.expectError(error.InsecureApiUrl, resolve(allocator, .{}, &values, build_defaults));

    values.api_base = null;
    values.ws_url = "ws://127.0.0.1:8080/ws";
    try std.testing.expectError(error.InsecureWsUrl, resolve(allocator, .{}, &values, build_defaults));

    values.api_base = "http://127.0.0.1:8080";
    values.allow_insecure_http = true;
    var config = try resolve(allocator, .{}, &values, build_defaults);
    defer config.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", config.api_base);
    try std.testing.expectEqualStrings("ws://127.0.0.1:8080/ws", config.ws_url);
}

test "CLI parsing validates flags and gates test hooks" {
    const args = [_][]const u8{ "--state-dir", "/tmp/state", "--log-level", "info" };
    const parsed = try parseCli(&args, .{ .allow_test_hooks = false });
    try std.testing.expectEqualStrings("/tmp/state", parsed.state_dir.?);
    try std.testing.expectEqual(log.Level.info, parsed.log_level.?);

    const machine_args = [_][]const u8{ "--machine-id-file", "/tmp/machine-id" };
    try std.testing.expectError(error.MachineIdFileNotAllowed, parseCli(&machine_args, .{ .allow_test_hooks = false }));
    const hooked = try parseCli(&machine_args, .{ .allow_test_hooks = true });
    try std.testing.expectEqualStrings("/tmp/machine-id", hooked.machine_id_file.?);

    const missing_args = [_][]const u8{"--config"};
    try std.testing.expectError(error.MissingArgumentValue, parseCli(&missing_args, .{}));
    const unknown_args = [_][]const u8{"positional"};
    try std.testing.expectError(error.UnknownArgument, parseCli(&unknown_args, .{}));
    const bad_level_args = [_][]const u8{ "--log-level", "verbose" };
    try std.testing.expectError(error.InvalidLogLevel, parseCli(&bad_level_args, .{}));
    const empty_path_args = [_][]const u8{ "--state-dir", "" };
    try std.testing.expectError(error.InvalidPath, parseCli(&empty_path_args, .{}));
}

test "default config ownership rule requires root and no group/world write" {
    try std.testing.expect(validDefaultConfigOwnership(0, 0o644));
    try std.testing.expect(validDefaultConfigOwnership(0, 0o600));
    try std.testing.expect(!validDefaultConfigOwnership(1000, 0o644));
    try std.testing.expect(!validDefaultConfigOwnership(0, 0o664));
    try std.testing.expect(!validDefaultConfigOwnership(0, 0o646));
}

test "load handles absent defaults, explicit files and missing explicit files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const absent_default = ".zig-cache/tmp/does-not-exist-kelpie.conf";
    var config = try load(allocator, io, &.{}, .{
        .default_config_path = absent_default,
        .check_default_config_owner = false,
    });
    defer config.deinit();
    try std.testing.expectEqualStrings(absent_default, config.config_path);
    try std.testing.expectEqualStrings(build_options.api_url, config.api_base);
    try std.testing.expectEqual(log.Level.info, config.log_level);

    try tmp.dir.writeFile(io, .{
        .sub_path = "kelpie.conf",
        .data = "api_base=http://127.0.0.1:8080\n" ++
            "ws_url=ws://127.0.0.1:8080/ws\n" ++
            "allow_insecure_http=true\n" ++
            "log_level=debug\n" ++
            "future_key=value\n",
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_file_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/kelpie.conf", .{tmp.sub_path});
    const args = [_][]const u8{ "--config", config_file_path, "--state-dir", "/tmp/kelpie-state" };
    var loaded = try load(allocator, io, &args, .{ .default_config_path = absent_default });
    defer loaded.deinit();
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", loaded.api_base);
    try std.testing.expectEqualStrings("ws://127.0.0.1:8080/ws", loaded.ws_url);
    try std.testing.expect(loaded.allow_insecure_http);
    try std.testing.expectEqual(log.Level.debug, loaded.log_level);
    try std.testing.expectEqualStrings("/tmp/kelpie-state", loaded.state_dir);
    try std.testing.expectEqualStrings(config_file_path, loaded.config_path);
    try std.testing.expectEqual(@as(usize, 1), loaded.unknown_keys.len);
    try std.testing.expectEqualStrings("future_key", loaded.unknown_keys[0]);

    const missing_args = [_][]const u8{ "--config", ".zig-cache/tmp/missing-kelpie.conf" };
    try std.testing.expectError(error.ConfigNotFound, load(allocator, io, &missing_args, .{}));

    try tmp.dir.writeFile(io, .{ .sub_path = "default.conf", .data = "log_level=warn\n" });
    try tmp.dir.setFilePermissions(io, "default.conf", paths.file_mode_public, .{});
    var default_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const default_path = try std.fmt.bufPrint(&default_path_buf, ".zig-cache/tmp/{s}/default.conf", .{tmp.sub_path});
    var default_config = try load(allocator, io, &.{}, .{
        .default_config_path = default_path,
        .check_default_config_owner = false,
    });
    defer default_config.deinit();
    try std.testing.expectEqual(log.Level.warn, default_config.log_level);
}
