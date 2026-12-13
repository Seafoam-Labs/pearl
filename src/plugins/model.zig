//! Bounded public plugin documents. No runtime, GTK or filesystem ownership.
const std = @import("std");
pub const api = "pearl:plugin/guest@0.1.0";
/// Version 0.2.0 adds the gated `display-state` host import. Existing 0.1.0
/// packages keep working: the host links both interface versions and selects the
/// guest export from the manifest `interface` field.
pub const api_v2 = "pearl:plugin/guest@0.2.0";
pub const interfaces = [_][]const u8{ api, api_v2 };
pub fn interfaceSupported(value: []const u8) bool {
    for (interfaces) |known| if (std.mem.eql(u8, known, value)) return true;
    return false;
}
pub const Limits = struct {
    pub const packages = 32;
    pub const enabled = 8;
    pub const manifest = 16384;
    pub const component = 16 * 1024 * 1024;
    pub const frame = 65536;
    pub const nodes = 32;
    pub const artwork = 8;
    pub const artwork_files = 16;
    pub const artwork_bytes = 2 * 1024 * 1024;
    /// Bounded per-output display facts pushed to a display-granted guest.
    pub const outputs = 16;
    /// Process-control bounds.
    pub const processes = 8;
    pub const process_args = 32;
    pub const process_running = 4;
    pub const process_output = 16384;
    pub const arg_values = 32;
};
pub const PackageSource = struct { source: []const u8, path: []const u8, digest: []const u8 };
pub const Grants = struct { input_activity: bool = false, overlay: bool = false, display_info: bool = false, process_control: bool = false };
/// Adaptive-sync runtime state for one output, derived from Aqueous facts.
pub const VrrState = enum { off, enabled, active, fullscreen_only, unsupported, @"error" };
/// How the live refresh figure was obtained.
pub const RefreshSource = enum { mode, present_refresh, present_delta };
/// Bounded, non-sensitive display facts for one output. No window/application
/// identity, input data or device serials. `live_mhz` is 0 when unavailable;
/// `age_ms` lets a guest detect a stale/idle sample.
pub const DisplayInfo = struct {
    connector: []const u8 = "",
    mode_mhz: u32 = 0,
    live_mhz: u32 = 0,
    vrr: VrrState = .off,
    source: RefreshSource = .mode,
    age_ms: u32 = 0,
    pub fn validate(self: DisplayInfo) !void {
        try text(self.connector, 128);
        if (self.mode_mhz > 1_000_000 or self.live_mhz > 1_000_000 or self.age_ms > 86_400_000) return error.InvalidPluginDisplay;
    }
};
pub const Setting = struct { key: []const u8, value: []const u8 };
/// Signal used to request a graceful stop before any forced kill.
pub const StopSignal = enum { sigint, sigterm };
/// Lifecycle state of a started process.
pub const ProcessState = enum { running, stopping, exited, killed, failed };
/// Bounded, non-sensitive status returned by `process-poll`. Output fields are
/// ring-buffer tails, never full logs; no environment or PID is exposed.
pub const ProcessStatus = struct {
    state: ProcessState = .failed,
    exit_code: i32 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};
/// Type of one declared, guest-supplied process argument.
pub const ArgKind = enum { text, int, @"enum", filename };
/// A bounded argument the guest may supply for a declared process. The host
/// validates the value and substitutes it into a fixed argv template; the guest
/// never supplies an executable, a shell, or free-form argv.
pub const ArgSpec = struct {
    key: []const u8,
    kind: ArgKind = .text,
    values: []const []const u8 = &.{},
    min: i32 = 0,
    max: i32 = 0,
    default: []const u8 = "",
    max_len: u32 = 128,
    extensions: []const []const u8 = &.{},
    pub fn validate(self: ArgSpec) !void {
        if (!identifier(self.key)) return error.InvalidPluginArg;
        if (self.max_len == 0 or self.max_len > 4096) return error.InvalidPluginArg;
        switch (self.kind) {
            .text => try text(self.default, self.max_len),
            .int => {
                if (self.min > self.max) return error.InvalidPluginArg;
                if (self.default.len > 0) {
                    const n = std.fmt.parseInt(i32, self.default, 10) catch return error.InvalidPluginArg;
                    if (n < self.min or n > self.max) return error.InvalidPluginArg;
                }
            },
            .@"enum" => {
                if (self.values.len == 0 or self.values.len > Limits.arg_values) return error.InvalidPluginArg;
                for (self.values, 0..) |v, i| {
                    try text(v, self.max_len);
                    if (v.len == 0) return error.InvalidPluginArg;
                    for (self.values[0..i]) |old| if (std.mem.eql(u8, old, v)) return error.InvalidPluginArg;
                }
                if (self.default.len > 0) {
                    var found = false;
                    for (self.values) |v| if (std.mem.eql(u8, v, self.default)) {
                        found = true;
                        break;
                    };
                    if (!found) return error.InvalidPluginArg;
                }
            },
            .filename => {
                if (self.extensions.len == 0 or self.extensions.len > 16) return error.InvalidPluginArg;
                for (self.extensions) |e| {
                    if (e.len < 2 or e.len > 16 or e[0] != '.') return error.InvalidPluginArg;
                    for (e[1..]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return error.InvalidPluginArg;
                }
                if (self.default.len > 0) try filenameBasename(self.default, self.extensions);
            },
        }
    }
};
/// A process the plugin may start/stop/poll. `exec` and the argv template are
/// host-owned and approved with the package; the guest references it by `name`
/// and supplies only declared arguments.
pub const ProcessSpec = struct {
    name: []const u8,
    exec: []const u8,
    args: []const []const u8 = &.{},
    arg_schema: []const ArgSpec = &.{},
    stop_signal: StopSignal = .sigint,
    stop_timeout_ms: u32 = 10000,
    timeout_ms: u32 = 0,
    max_output_bytes: u32 = 4096,
    pub fn findArg(self: ProcessSpec, key: []const u8) ?ArgSpec {
        for (self.arg_schema) |s| if (std.mem.eql(u8, s.key, key)) return s;
        return null;
    }
    pub fn validate(self: ProcessSpec) !void {
        if (!identifier(self.name)) return error.InvalidPluginProcess;
        if (!execPath(self.exec)) return error.InvalidPluginProcess;
        if (self.args.len > Limits.process_args or self.arg_schema.len > Limits.arg_values) return error.InvalidPluginProcess;
        if (self.stop_timeout_ms < 100 or self.stop_timeout_ms > 120000) return error.InvalidPluginProcess;
        if (self.timeout_ms > 86_400_000) return error.InvalidPluginProcess;
        if (self.max_output_bytes == 0 or self.max_output_bytes > Limits.process_output) return error.InvalidPluginProcess;
        for (self.arg_schema, 0..) |s, i| {
            try s.validate();
            for (self.arg_schema[0..i]) |old| if (std.mem.eql(u8, old.key, s.key)) return error.InvalidPluginProcess;
        }
        for (self.args) |arg| {
            try text(arg, 4096);
            var rest = arg;
            while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
                const close = std.mem.indexOfScalar(u8, rest[open..], '}') orelse return error.InvalidPluginProcess;
                const key = rest[open + 1 .. open + close];
                if (self.findArg(key) == null) return error.InvalidPluginProcess;
                rest = rest[open + close + 1 ..];
            }
            if (std.mem.indexOfScalar(u8, arg, '}') != null and std.mem.indexOfScalar(u8, arg, '{') == null) return error.InvalidPluginProcess;
        }
    }
};
/// Absolute executable path with no traversal or shell metacharacters.
pub fn execPath(value: []const u8) bool {
    if (value.len == 0 or value.len > 4096 or value[0] != '/') return false;
    if (std.mem.indexOf(u8, value, "..") != null) return false;
    for (value) |ch| {
        if (ch == 0 or ch < 32 or ch == 127) return false;
        if (std.mem.indexOfScalar(u8, ";|&$`\\<>\n\r\t ", ch) != null) return false;
    }
    return true;
}
/// A safe basename (no path separators/traversal) with an allowed extension.
pub fn filenameBasename(value: []const u8, extensions: []const []const u8) !void {
    if (value.len == 0 or value.len > 255) return error.InvalidPluginArg;
    if (std.mem.indexOfScalar(u8, value, '/') != null or std.mem.indexOf(u8, value, "..") != null) return error.InvalidPluginArg;
    for (value) |ch| if (ch == 0 or ch < 32 or ch == 127) return error.InvalidPluginArg;
    var ok = false;
    for (extensions) |e| if (std.mem.endsWith(u8, value, e)) {
        ok = true;
        break;
    };
    if (!ok) return error.InvalidPluginArg;
}
/// User replacement art for one declared asset. `file` is a bare PNG name inside
/// Pearl's artwork folder, never a path, so a selection cannot escape it.
/// Artwork is host-owned presentation and deliberately outside the package
/// digest: choosing a picture must not revoke package approval.
pub const Artwork = struct { asset: []const u8, file: []const u8 };
/// Replacement art offered for one declared asset: the sprite geometry a
/// candidate must keep and the size-matching PNG names Pearl found for it.
pub const ArtworkChoice = struct { asset: []const u8, width: u16 = 0, height: u16 = 0, files: []const []const u8 = &.{} };
pub const Schema = struct { key: []const u8, label: []const u8, kind: enum { text, number, toggle } = .text, default: []const u8 = "", min: i32 = 0, max: i32 = 86400 };
pub const Placement = struct { mode: enum { bar, overlay } = .bar, output: []const u8 = "", x: u16 = 16, y: u16 = 16, width: u16 = 128, height: u16 = 96, interactive: bool = false, locked: bool = true, hide_fullscreen: bool = true };
pub const Config = struct {
    id: []const u8,
    enabled: bool = false,
    digest: []const u8 = "",
    grants: Grants = .{},
    placement: Placement = .{},
    settings: []const Setting = &.{},
    artwork: []const Artwork = &.{},
    pub fn validate(self: Config) !void {
        if (!identifier(self.id)) return error.InvalidPluginId;
        if (self.digest.len != 0 and !digestValid(self.digest)) return error.InvalidPluginDigest;
        if (self.enabled and !digestValid(self.digest)) return error.PluginApprovalRequired;
        try text(self.placement.output, 128);
        if (self.placement.width < 16 or self.placement.width > 512 or self.placement.height < 16 or self.placement.height > 512) return error.InvalidPluginPlacement;
        if (self.settings.len > 16) return error.TooManyPluginSettings;
        for (self.settings, 0..) |s, i| {
            if (!identifier(s.key)) return error.InvalidPluginSetting;
            try text(s.value, 256);
            for (self.settings[0..i]) |old| if (std.mem.eql(u8, old.key, s.key)) return error.DuplicatePluginSetting;
        }
        if (self.artwork.len > Limits.artwork) return error.TooManyPluginArtwork;
        for (self.artwork, 0..) |art, i| {
            if (!identifier(art.asset) or !artworkFile(art.file)) return error.InvalidPluginArtwork;
            for (self.artwork[0..i]) |old| if (std.mem.eql(u8, old.asset, art.asset)) return error.DuplicatePluginArtwork;
        }
    }
    pub fn artworkFor(self: Config, asset: []const u8) ?[]const u8 {
        for (self.artwork) |art| if (std.mem.eql(u8, art.asset, asset)) return art.file;
        return null;
    }
};
pub const Preferences = struct {
    entries: []const Config = &.{},
    pub fn validate(self: Preferences) !void {
        if (self.entries.len > Limits.packages) return error.TooManyPlugins;
        var enabled: usize = 0;
        for (self.entries, 0..) |c, i| {
            try c.validate();
            enabled += @intFromBool(c.enabled);
            for (self.entries[0..i]) |old| if (std.mem.eql(u8, old.id, c.id)) return error.DuplicatePlugin;
        }
        if (enabled > Limits.enabled) return error.TooManyEnabledPlugins;
    }
    pub fn find(self: Preferences, id: []const u8) ?Config {
        for (self.entries) |c| if (std.mem.eql(u8, c.id, id)) return c;
        return null;
    }
};
pub const Asset = struct { id: []const u8, path: []const u8, license: []const u8, width: u16, height: u16 };
pub const Frame = struct { asset: []const u8, x: u16 = 0, y: u16 = 0, width: u16, height: u16, duration_ms: u16 = 100 };
pub const Clip = struct { id: []const u8, frames: []const Frame, loop: bool = false };
pub const Manifest = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    interface: []const u8 = api,
    component: []const u8 = "plugin.wasm",
    capabilities: Grants = .{},
    settings: []const Schema = &.{},
    assets: []const Asset = &.{},
    clips: []const Clip = &.{},
    processes: []const ProcessSpec = &.{},
    pub fn validate(self: Manifest) !void {
        if (!identifier(self.id)) return error.InvalidPluginId;
        try text(self.name, 96);
        try text(self.version, 32);
        if (self.name.len == 0 or self.version.len == 0) return error.InvalidPluginManifest;
        if (!interfaceSupported(self.interface)) return error.UnsupportedPluginInterface;
        if (!relative(self.component) or !std.mem.endsWith(u8, self.component, ".wasm")) return error.InvalidPluginPath;
        if (self.settings.len > 16 or self.assets.len > 32 or self.clips.len > 16) return error.PluginLimit;
        for (self.settings, 0..) |s, i| {
            if (!identifier(s.key) or s.min > s.max) return error.InvalidPluginSetting;
            try text(s.label, 96);
            try settingValue(s, s.default);
            for (self.settings[0..i]) |old| if (std.mem.eql(u8, old.key, s.key)) return error.DuplicatePluginSetting;
        }
        var pixels: usize = 0;
        for (self.assets, 0..) |asset, i| {
            if (!identifier(asset.id) or !relative(asset.path) or !std.mem.endsWith(u8, asset.path, ".png")) return error.InvalidPluginAsset;
            try text(asset.license, 256);
            if (asset.license.len == 0 or asset.width == 0 or asset.height == 0 or asset.width > 2048 or asset.height > 2048) return error.InvalidPluginAsset;
            pixels += @as(usize, asset.width) * asset.height * 4;
            for (self.assets[0..i]) |old| if (std.mem.eql(u8, old.id, asset.id) or std.mem.eql(u8, old.path, asset.path)) return error.DuplicatePluginAsset;
        }
        if (pixels > 16 * 1024 * 1024) return error.PluginImageLimit;
        var frames: usize = 0;
        for (self.clips, 0..) |clip, i| {
            if (!identifier(clip.id) or clip.frames.len == 0) return error.InvalidPluginClip;
            frames += clip.frames.len;
            for (self.clips[0..i]) |old| if (std.mem.eql(u8, old.id, clip.id)) return error.DuplicatePluginClip;
            for (clip.frames) |f| {
                const asset = self.findAsset(f.asset) orelse return error.UnknownPluginAsset;
                if (f.width == 0 or f.height == 0 or @as(u32, f.x) + f.width > asset.width or @as(u32, f.y) + f.height > asset.height or f.duration_ms < 17 or f.duration_ms > 10000) return error.InvalidPluginFrame;
            }
        }
        if (frames > 128) return error.PluginFrameLimit;
        if (self.processes.len > Limits.processes) return error.PluginLimit;
        for (self.processes, 0..) |proc, i| {
            try proc.validate();
            for (self.processes[0..i]) |old| if (std.mem.eql(u8, old.name, proc.name)) return error.InvalidPluginProcess;
        }
    }
    pub fn findAsset(self: Manifest, id: []const u8) ?Asset {
        for (self.assets) |v| if (std.mem.eql(u8, v.id, id)) return v;
        return null;
    }
    pub fn findClip(self: Manifest, id: []const u8) ?Clip {
        for (self.clips) |v| if (std.mem.eql(u8, v.id, id)) return v;
        return null;
    }
    pub fn findProcess(self: Manifest, name: []const u8) ?ProcessSpec {
        for (self.processes) |p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
    pub fn config(self: Manifest, cfg: Config) !void {
        try cfg.validate();
        if (!std.mem.eql(u8, cfg.id, self.id)) return error.WrongPlugin;
        if ((cfg.grants.overlay and !self.capabilities.overlay) or (cfg.grants.input_activity and !self.capabilities.input_activity) or (cfg.grants.display_info and !self.capabilities.display_info) or (cfg.grants.process_control and !self.capabilities.process_control)) return error.UndeclaredPluginCapability;
        if (cfg.placement.mode == .overlay and !cfg.grants.overlay) return error.PluginOverlayDenied;
        for (cfg.settings) |s| {
            var found = false;
            for (self.settings) |spec| if (std.mem.eql(u8, s.key, spec.key)) {
                try settingValue(spec, s.value);
                found = true;
                break;
            };
            if (!found) return error.UnknownPluginSetting;
        }
        for (cfg.artwork) |art| if (self.findAsset(art.asset) == null) return error.UnknownPluginAsset;
    }
};
pub const Node = struct { id: u32, kind: enum { label, button, image }, text: []const u8 = "", asset: []const u8 = "", clip: []const u8 = "" };
pub const Scene = struct {
    nodes: []const Node = &.{},
    pub fn validate(self: Scene, manifest: Manifest) !void {
        if (self.nodes.len > Limits.nodes) return error.PluginNodeLimit;
        var images: usize = 0;
        for (self.nodes, 0..) |n, i| {
            try text(n.text, 4096);
            for (self.nodes[0..i]) |old| if (old.id == n.id) return error.DuplicatePluginNode;
            if (n.kind == .image) {
                images += 1;
                if (images > 4) return error.PluginImageLimit;
                if (n.clip.len > 0) {
                    if (manifest.findClip(n.clip) == null) return error.UnknownPluginClip;
                } else if (manifest.findAsset(n.asset) == null) return error.UnknownPluginAsset;
            } else if (n.asset.len != 0 or n.clip.len != 0) return error.InvalidPluginNode;
        }
    }
};
pub const Event = struct { kind: enum { activate, click, timer, settings, deactivate, activity, preview }, node: u32 = 0, count: u32 = 0, settings: []const Setting = &.{}, reduced_motion: bool = false };
pub fn identifier(value: []const u8) bool {
    if (value.len == 0 or value.len > 64 or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    return true;
}
pub fn reference(value: []const u8) bool {
    if (!std.mem.startsWith(u8, value, "plugin:")) return false;
    var parts = std.mem.splitScalar(u8, value[7..], '/');
    return identifier(parts.next() orelse return false) and std.mem.eql(u8, parts.next() orelse return false, "main") and parts.next() == null;
}
pub fn relative(value: []const u8) bool {
    if (value.len == 0 or value.len > 256 or value[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, value, '/');
    while (parts.next()) |p| if (!identifier(p) or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    return true;
}
pub fn digestValid(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}
/// A bare artwork file name. Slashes are rejected by `identifier`, so a stored
/// selection can never address anything outside its own artwork folder.
pub fn artworkFile(value: []const u8) bool {
    return value.len > 4 and identifier(value) and std.ascii.endsWithIgnoreCase(value, ".png");
}
pub fn text(value: []const u8, max: usize) !void {
    if (value.len > max or !std.unicode.utf8ValidateSlice(value)) return error.InvalidPluginText;
    for (value) |ch| if (ch == 0 or ch == 127 or (ch < 32 and ch != '\n' and ch != '\t')) return error.InvalidPluginText;
}
pub fn settingValue(spec: Schema, value: []const u8) !void {
    try text(value, 256);
    switch (spec.kind) {
        .text => {},
        .toggle => if (!std.mem.eql(u8, value, "true") and !std.mem.eql(u8, value, "false")) return error.InvalidPluginSetting,
        .number => {
            const n = std.fmt.parseInt(i32, value, 10) catch return error.InvalidPluginSetting;
            if (n < spec.min or n > spec.max) return error.InvalidPluginSetting;
        },
    }
}
test "plugin capabilities require approved content and matching declared grants" {
    const t = std.testing;
    try t.expectError(error.PluginApprovalRequired, (Config{ .id = "cat", .enabled = true }).validate());
    try t.expectError(error.UndeclaredPluginCapability, (Manifest{ .id = "cat", .name = "Cat", .version = "1" }).config(.{ .id = "cat", .grants = .{ .overlay = true } }));
    try t.expectError(error.UndeclaredPluginCapability, (Manifest{ .id = "cat", .name = "Cat", .version = "1" }).config(.{ .id = "cat", .grants = .{ .display_info = true } }));
    try t.expect(!relative("assets/../secret.png"));
    try t.expect(reference("plugin:example.cat/main"));
    try t.expect(!reference("plugin:example.cat/main/extra"));
}
test "display capability requires a declared manifest capability and a supported interface" {
    const t = std.testing;
    const manifest: Manifest = .{ .id = "refresh", .name = "Refresh", .version = "1", .interface = api_v2, .capabilities = .{ .display_info = true } };
    try manifest.validate();
    try manifest.config(.{ .id = "refresh", .grants = .{ .display_info = true } });
    try t.expectError(error.UndeclaredPluginCapability, (Manifest{ .id = "refresh", .name = "Refresh", .version = "1", .interface = api_v2 }).config(.{ .id = "refresh", .grants = .{ .display_info = true } }));
    try t.expectError(error.UnsupportedPluginInterface, (Manifest{ .id = "refresh", .name = "Refresh", .version = "1", .interface = "pearl:plugin/guest@9.9.9" }).validate());
    try t.expect(interfaceSupported(api));
    try t.expect(interfaceSupported(api_v2));
    try t.expect(!interfaceSupported("pearl:plugin/guest@0.3.0"));
}
test "display facts are bounded and reject absurd rates" {
    const t = std.testing;
    try (DisplayInfo{ .connector = "DP-1", .mode_mhz = 144000, .live_mhz = 143700, .vrr = .active, .source = .present_delta, .age_ms = 120 }).validate();
    try t.expectError(error.InvalidPluginDisplay, (DisplayInfo{ .connector = "DP-1", .live_mhz = 2_000_000 }).validate());
    try t.expectError(error.InvalidPluginText, (DisplayInfo{ .connector = "bad\x00name" }).validate());
}
test "process specs require safe exec, declared placeholders and a matching grant" {
    const t = std.testing;
    const spec: ProcessSpec = .{
        .name = "record",
        .exec = "/usr/bin/wf-recorder",
        .args = &.{ "-o", "{monitor}", "-r", "{framerate}", "-f", "{output}" },
        .arg_schema = &.{
            .{ .key = "monitor", .kind = .text, .default = "DP-1" },
            .{ .key = "framerate", .kind = .int, .min = 1, .max = 240, .default = "60" },
            .{ .key = "output", .kind = .filename, .extensions = &.{ ".mp4", ".mkv" } },
        },
    };
    try spec.validate();
    const manifest: Manifest = .{ .id = "rec", .name = "Rec", .version = "1", .interface = api_v2, .capabilities = .{ .process_control = true }, .processes = &.{spec} };
    try manifest.validate();
    try manifest.config(.{ .id = "rec", .grants = .{ .process_control = true } });
    try t.expectError(error.UndeclaredPluginCapability, (Manifest{ .id = "rec", .name = "Rec", .version = "1", .interface = api_v2 }).config(.{ .id = "rec", .grants = .{ .process_control = true } }));
    try t.expectError(error.InvalidPluginProcess, (ProcessSpec{ .name = "x", .exec = "wf-recorder" }).validate());
    try t.expectError(error.InvalidPluginProcess, (ProcessSpec{ .name = "x", .exec = "/usr/bin/evil;rm" }).validate());
    try t.expectError(error.InvalidPluginProcess, (ProcessSpec{ .name = "x", .exec = "/usr/bin/a", .args = &.{"{missing}"} }).validate());
    try t.expect(!execPath("/usr/bin/../etc/passwd"));
    try t.expect(execPath("/usr/bin/wf-recorder"));
    try filenameBasename("clip.mp4", &.{ ".mp4", ".mkv" });
    try t.expectError(error.InvalidPluginArg, filenameBasename("../escape.mp4", &.{".mp4"}));
    try t.expectError(error.InvalidPluginArg, filenameBasename("clip.avi", &.{".mp4"}));
}
test "sprite rectangles and typed settings are bounded" {
    const m: Manifest = .{ .id = "cat", .name = "Cat", .version = "1", .assets = &.{.{ .id = "cat", .path = "cat.png", .license = "CC0", .width = 32, .height = 32 }}, .clips = &.{.{ .id = "tap", .frames = &.{.{ .asset = "cat", .x = 31, .width = 2, .height = 32 }} }} };
    try std.testing.expectError(error.InvalidPluginFrame, m.validate());
    try std.testing.expectError(error.InvalidPluginSetting, settingValue(.{ .key = "seconds", .label = "Seconds", .kind = .number, .min = 1, .max = 10 }, "11"));
}

test "scene nodes cannot refer to foreign assets or reuse event identities" {
    const manifest: Manifest = .{ .id = "demo", .name = "Demo", .version = "1" };
    try std.testing.expectError(error.UnknownPluginAsset, (Scene{ .nodes = &.{.{ .id = 1, .kind = .image, .asset = "other.plugin/cat" }} }).validate(manifest));
    try std.testing.expectError(error.DuplicatePluginNode, (Scene{ .nodes = &.{ .{ .id = 1, .kind = .button }, .{ .id = 1, .kind = .button } } }).validate(manifest));
    try std.testing.expectError(error.InvalidPluginNode, (Scene{ .nodes = &.{.{ .id = 1, .kind = .button, .clip = "idle" }} }).validate(manifest));
    try std.testing.expectError(error.PluginOverlayDenied, manifest.config(.{ .id = "demo", .placement = .{ .mode = .overlay } }));
}

test "user artwork names are bounded, unique per asset and must be declared" {
    const t = std.testing;
    const manifest: Manifest = .{ .id = "pearl.companion", .name = "Pearl Cat", .version = "1", .assets = &.{.{ .id = "cat", .path = "cat.png", .license = "CC0", .width = 384, .height = 96 }} };
    try t.expect(artworkFile("bunny.png"));
    try (Config{ .id = "pearl.companion", .artwork = &.{.{ .asset = "cat", .file = "bunny.png" }} }).validate();
    try manifest.config(.{ .id = "pearl.companion", .artwork = &.{.{ .asset = "cat", .file = "bunny.png" }} });
    try t.expectEqualStrings("bunny.png", (Config{ .id = "pearl.companion", .artwork = &.{.{ .asset = "cat", .file = "bunny.png" }} }).artworkFor("cat").?);
    try t.expect((Config{ .id = "pearl.companion" }).artworkFor("cat") == null);
    for ([_]Artwork{ .{ .asset = "cat", .file = "../../etc/passwd" }, .{ .asset = "cat", .file = "/home/user/cat.png" }, .{ .asset = "cat", .file = "cat.svg" }, .{ .asset = "cat", .file = ".png" }, .{ .asset = "cat", .file = "" }, .{ .asset = "../cat", .file = "cat.png" } }) |art| {
        try t.expectError(error.InvalidPluginArtwork, (Config{ .id = "pearl.companion", .artwork = &.{art} }).validate());
    }
    try t.expectError(error.DuplicatePluginArtwork, (Config{ .id = "pearl.companion", .artwork = &.{ .{ .asset = "cat", .file = "a.png" }, .{ .asset = "cat", .file = "b.png" } } }).validate());
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var many: [Limits.artwork + 1]Artwork = undefined;
    for (&many, 0..) |*art, i| art.* = .{ .asset = try std.fmt.allocPrint(arena.allocator(), "asset{d}", .{i}), .file = "cat.png" };
    try t.expectError(error.TooManyPluginArtwork, (Config{ .id = "pearl.companion", .artwork = &many }).validate());
    try t.expectError(error.UnknownPluginAsset, manifest.config(.{ .id = "pearl.companion", .artwork = &.{.{ .asset = "dog", .file = "dog.png" }} }));
}
