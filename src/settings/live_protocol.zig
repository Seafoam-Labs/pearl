//! Shared presentation values for live-service pages. The backend retains policy.
const std = @import("std");
const p = @import("editor_protocol.zig");
const e = @import("../aqueous/entities.zig");
pub const Op = @FieldType(@import("protocol.zig").Request, "op");
pub const Control = struct {
    id: []const u8,
    label: []const u8,
    op: Op,
    params: []const u8,
    enabled: bool = true,
    /// menu: each choice carries complete params in `value`.
    kind: enum { button, number, choice, toggle, menu } = .button,
    field: []const u8 = "",
    value: f64 = 0,
    min: f64 = 0,
    max: f64 = 100,
    choices: []const Choice = &.{},
    /// Symbolic icon shown in place of the label.
    icon: []const u8 = "",
    /// Kept for protocol clients but not shown.
    hidden: bool = false,
};
pub const Choice = struct { label: []const u8, value: []const u8 };

pub const ScreenReaderManagerState = enum { active, unavailable, disabled, unknown };
pub const ScreenReaderPolicy = enum { auto, enabled, disabled };
pub const ScreenReaderOwnerState = enum { disabled, starting, running, backoff, gave_up, unavailable, stopped };
pub const ScreenReaderUnavailableReason = enum { none, unavailable, older_compositor };
/// A safe presentation of the shell's accessibility diagnostics. In particular,
/// this type has no key-event, bus-address, or raw owner-data fields.
pub const ScreenReaderStatus = struct {
    available: bool = false,
    state: ScreenReaderOwnerState = .unavailable,
    reason: ScreenReaderUnavailableReason = .older_compositor,
    label: []const u8 = "Screen reader status unavailable with this compositor",
    manager: ScreenReaderManagerState = .unknown,
    monitoring_enabled: ?bool = null,
    grab_active: ?bool = null,
    watcher_count: ?u64 = null,
    pointer_requester_count: ?u64 = null,
    policy: ?ScreenReaderPolicy = null,
    /// Null means availability has not been established; false is a completed negative probe.
    orca_available: ?bool = null,
};
pub const AccessibilityStatus = ScreenReaderStatus;
pub const AccessibilityAction = struct {
    view: []const u8,
    operation: []const u8,
    action: enum { orca_preferences },
};

fn managerState(state: ?e.A11yManagerState) ScreenReaderManagerState {
    const value = state orelse return .unknown;
    return switch (value) {
        .active => .active,
        .unavailable => .unavailable,
        .disabled => .disabled,
    };
}

fn policyState(state: e.A11yScreenReaderPolicy) ScreenReaderPolicy {
    return switch (state) {
        .auto => .auto,
        .enabled => .enabled,
        .disabled => .disabled,
    };
}

/// Map the optional shell session entity without retaining or exposing its
/// borrowed storage. Missing owner state is explicitly an older-compositor
/// state rather than a claim that Orca is running or failed.
pub fn screenReaderStatus(session: ?*const e.Session) ScreenReaderStatus {
    const entity = session orelse return .{};
    var result: ScreenReaderStatus = .{
        .manager = managerState(entity.a11y_manager),
        .monitoring_enabled = entity.a11y_monitoring_enabled,
        .grab_active = entity.a11y_grab_active,
        .watcher_count = entity.a11y_watcher_count,
        .pointer_requester_count = entity.a11y_pointer_requester_count,
    };
    if (entity.a11y_screen_reader) |policy| result.policy = policyState(policy);
    const owner = entity.a11y_screen_reader_owner orelse return result;
    result.available = true;
    result.state = switch (owner) {
        .disabled => .disabled,
        .starting => .starting,
        .running => .running,
        .backoff => .backoff,
        .gave_up => .gave_up,
        .unavailable => .unavailable,
        .stopped => .stopped,
    };
    result.reason = if (owner == .unavailable) .unavailable else .none;
    // The shell probe supplies orca_available separately; owner state is not proof.
    result.label = switch (owner) {
        .running => "Orca running",
        .starting => "Starting Orca",
        .disabled => "Screen reader off / policy disabled",
        .stopped => "Stopped",
        .backoff => "Restarting after a failure",
        .gave_up => "Stopped after repeated failures",
        .unavailable => "Orca unavailable or not installed",
    };
    return result;
}

pub fn screenReaderStatusEql(a: ScreenReaderStatus, b: ScreenReaderStatus) bool {
    return a.available == b.available and
        a.state == b.state and
        a.reason == b.reason and
        std.mem.eql(u8, a.label, b.label) and
        a.manager == b.manager and
        std.meta.eql(a.monitoring_enabled, b.monitoring_enabled) and
        std.meta.eql(a.grab_active, b.grab_active) and
        std.meta.eql(a.watcher_count, b.watcher_count) and
        std.meta.eql(a.pointer_requester_count, b.pointer_requester_count) and
        std.meta.eql(a.policy, b.policy) and
        std.meta.eql(a.orca_available, b.orca_available);
}

pub const speech_policy = @import("../config/speech_dispatcher.zig");
pub const SpeechSource = enum { user, system_read_only, missing };
/// JSON-friendly representation of the policy value. Exactly one member must
/// be present; `toPolicy` also enforces directive type and numeric bounds.
pub const SpeechValue = struct {
    string: ?[]const u8 = null,
    number: ?i16 = null,

    pub fn fromPolicy(value: speech_policy.Value) SpeechValue {
        return switch (value) {
            .string => |text| .{ .string = text },
            .number => |number| .{ .number = number },
        };
    }

    pub fn jsonStringify(self: SpeechValue, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        if (self.string) |text| {
            try writer.objectField("string");
            try writer.write(text);
        }
        if (self.number) |number| {
            try writer.objectField("number");
            try writer.write(number);
        }
        try writer.endObject();
    }

    pub fn toPolicy(self: SpeechValue, directive: speech_policy.Directive) !speech_policy.Value {
        if ((self.string == null) == (self.number == null)) return error.InvalidValue;
        const value: speech_policy.Value = if (self.string) |text|
            .{ .string = text }
        else
            .{ .number = self.number.? };
        try speech_policy.validateValue(directive, value);
        return value;
    }
};
pub const SpeechUpdate = struct {
    directive: speech_policy.Directive,
    value: SpeechValue,

    pub fn toPolicy(self: SpeechUpdate) !speech_policy.Update {
        return .{ .directive = self.directive, .value = try self.value.toPolicy(self.directive) };
    }
};
pub const SpeechTestStatus = enum { idle, pending, succeeded, failed };
pub const SpeechTest = struct {
    status: SpeechTestStatus = .idle,
    error_code: ?[]const u8 = null,
    message: []const u8 = "",
};
/// `revision` is the exact source length and `digest` is its lowercase SHA-256.
/// The fixed seven-element array is indexed by `speech_policy.Directive.index()`.
pub const SpeechSnapshot = struct {
    available: bool = false,
    install_hint: ?[]const u8 = null,
    config_path: []const u8 = "",
    source: SpeechSource = .missing,
    read_only: bool = false,
    revision: []const u8 = "0",
    digest: []const u8 = "",
    pending: bool = false,
    conflict: bool = false,
    reload_required: bool = false,
    error_code: ?[]const u8 = null,
    error_message: []const u8 = "",
    @"test": SpeechTest = .{},
    values: [speech_policy.directive_count]?SpeechValue = @splat(null),
    /// Bounded option lists from `spd-say -O`/`-L`; empty means not queried yet.
    modules: []const []const u8 = &.{},
    languages: []const []const u8 = &.{},
};
pub const Speech = SpeechSnapshot;
/// Set and test require the displayed revision/digest. Reload deliberately does
/// not require a match: it is the explicit recovery action after a conflict.
pub const SpeechAction = struct {
    view: []const u8,
    operation: []const u8,
    revision: []const u8,
    digest: []const u8,
    action: enum { set, @"test", reload, query_options },
    updates: []const SpeechUpdate = &.{},
};
/// A new section starts a headed card; hidden rows stay protocol-only.
pub const Row = struct { id: []const u8, title: []const u8, detail: []const u8 = "", controls: []const Control = &.{}, icon: []const u8 = "", section: []const u8 = "", hidden: bool = false };
/// Complete bounded audio inventory, independent of the generic row pagination.
pub const SoundDevice = struct {
    kind: @import("../services/policy.zig").Kind,
    index: u32,
    name: []const u8 = "",
    label: []const u8,
    volume: u8,
    muted: bool,
    writable: bool,
    is_default: bool,
    target: u32,
    monitor: bool = false,
};
/// One entry of the persisted Sound hide list. `present` is false when the
/// device is not currently connected; such rows still offer Show so the name
/// can be removed. `kind` is null for absent devices.
pub const SoundHidden = struct {
    name: []const u8,
    label: []const u8,
    kind: ?@import("../services/policy.zig").Kind = null,
    present: bool = false,
};
pub const Sound = struct {
    generation: []const u8,
    ready: bool,
    pending: bool,
    truncated: bool,
    error_message: []const u8 = "",
    devices: []const SoundDevice,
    revision: []const u8 = "0",
    saving: bool = false,
    hidden: []const SoundHidden = &.{},
};
pub const Prompt = struct { service: enum { network, bluetooth }, serial: p.Number, kind: []const u8, title: []const u8, challenge: []const u8 = "", secret: bool, editable: bool = true };
pub const Plugin = struct { view: []const u8, operation: []const u8, id: []const u8, action: enum { retry, preview } };
pub const PluginRefresh = struct { view: []const u8, operation: []const u8 };
pub const PluginInfo = struct { available: bool = true, sources: []const @import("../plugins/model.zig").PackageSource = &.{}, source: []const u8 = "", path: []const u8 = "", shadowed: usize = 0, installed: bool = true, id: []const u8, name: []const u8, version: []const u8, digest: []const u8, capabilities: @import("../plugins/model.zig").Grants, settings: []const @import("../plugins/model.zig").Schema, artwork: []const @import("../plugins/model.zig").ArtworkChoice = &.{}, status: []const u8, input_activity: []const u8 = "unsupported", display_info: []const u8 = "unsupported", process_control: bool = false, error_code: ?[]const u8 = null };
pub const PluginPage = struct { discovery_issue: ?[]const u8 = null, refresh_available: bool = false, pending: bool = false, discovery_revision: []const u8 = "0", requested: []const u8 = "0", completed: []const u8 = "0", monitoring: []const u8 = "", summary: []const u8, plugins: []const PluginInfo = &.{}, next_offset: ?[]const u8 = null };
pub const KdeConnectDevice = struct {
    id: []const u8,
    name: []const u8,
    device_type: []const u8,
    paired: bool,
    reachable: bool,
    connection: []const u8,
    battery: ?u8 = null,
    charging: bool = false,
    cellular_type: []const u8 = "",
    signal: ?u8 = null,
    supported_plugins: u64 = 0,
    enabled_plugins: u64 = 0,
    pending_pairing_serial: ?u64 = null,
    verification_key: []const u8 = "",
};
pub const KdeConnectSettings = struct {
    device_name: []const u8,
    custom_addresses: []const []const u8 = &.{},
    download_directory: []const u8 = "",
    clipboard_send: bool = false,
    clipboard_receive: bool = false,
    indicator_mode: []const u8 = "single",
    notification_filters: []const []const u8 = &.{},
    command_allowlist: []const []const u8 = &.{},
};
pub const KdeConnectFirewallState = struct {
    available: bool = false,
    busy: bool = false,
    status: []const u8 = "not_checked",
    @"error": ?[]const u8 = null,
};
pub const KdeConnectPage = struct {
    available: bool = true,
    state: []const u8 = "stopped",
    conflict_reason: []const u8 = "",
    generation: u64 = 0,
    revision: u64 = 0,
    pending: bool = false,
    error_code: ?[]const u8 = null,
    offset: u64 = 0,
    total_devices: u64 = 0,
    next_offset: ?u64 = null,
    truncated: bool = false,
    settings_truncated: bool = false,
    settings: KdeConnectSettings,
    devices: []const KdeConnectDevice = &.{},
    firewall: KdeConnectFirewallState = .{},
};
/// Decodes a KDE Connect status page for presentation. Strings are copied so
/// the result outlives the JSON buffer returned by statusPageJson.
pub fn decodeKdeConnectPage(alloc: std.mem.Allocator, bytes: []const u8) !KdeConnectPage {
    return std.json.parseFromSliceLeaky(KdeConnectPage, alloc, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}
pub const KdeConnectAction = struct {
    view: []const u8,
    operation: []const u8,
    generation: u64,
    device_id: ?[]const u8 = null,
    action: enum { pair, cancel_pair, accept_pair, reject_pair, unpair, connect, refresh, retry_conflict },
    serial: ?u64 = null,
};
pub const KdeConnectFirewall = struct {
    view: []const u8,
    operation: []const u8,
    generation: u64,
};
pub const KdeConnectSetting = struct {
    view: []const u8,
    operation: []const u8,
    revision: u64,
    device_id: ?[]const u8 = null,
    device_name: ?[]const u8 = null,
    custom_addresses: ?[]const []const u8 = null,
    download_directory: ?[]const u8 = null,
    clipboard_send: ?bool = null,
    clipboard_receive: ?bool = null,
    indicator_mode: ?[]const u8 = null,
    plugin_enabled: ?bool = null,
    plugin: ?[]const u8 = null,
    notification_filters: ?[]const []const u8 = null,
    command_allowlist: ?[]const []const u8 = null,
};
pub const Page = struct { kdeconnect: ?KdeConnectPage = null, accessibility: ?ScreenReaderStatus = null, speech: ?SpeechSnapshot = null, discovery_issue: ?[]const u8 = null, power: ?@import("../services/power_presentation.zig").Snapshot = null, sound: ?Sound = null, network: ?@import("../services/network_presentation.zig").Snapshot = null, notification_header: ?Row = null, bar_widgets: ?[]const @import("bar_model.zig").Plugin = null, refresh_available: bool = false, discovery_revision: p.Number = p.num(0), requested: p.Number = p.num(0), completed: p.Number = p.num(0), monitoring: []const u8 = "", plugins: []const PluginInfo = &.{}, summary: []const u8, pending: bool = false, truncated: bool = false, rows: []const Row, offset: p.Number, next_offset: ?p.Number = null, prompt: ?Prompt = null };
pub const List = struct { view: []const u8, list: enum { items }, revision: []const u8, offset: []const u8 };
pub const Audio = struct { view: []const u8, operation: []const u8, generation: []const u8, device: u32, kind: @import("../services/policy.zig").Kind, volume: ?u8 = null, mute: ?bool = null, make_default: ?bool = null, target: ?u32 = null };
pub const NightLight = struct { view: []const u8, operation: []const u8, generation: []const u8, action: @import("../services/night_light_policy.zig").Action };
pub const Brightness = struct { view: []const u8, operation: []const u8, generation: []const u8, percent: ?u8 = null, target: ?[]const u8 = null };
pub const ChargeLimit = struct { view: []const u8, operation: []const u8, generation: []const u8, enabled: bool, percent: ?u8 = null };
pub const PowerSettings = struct { view: []const u8, operation: []const u8, revision: []const u8, source: @import("../config/power_patch.zig").Source, field: @import("../config/power_patch.zig").Field, value: u32 };
pub const SoundHide = struct { view: []const u8, operation: []const u8, revision: []const u8, name: []const u8, hidden: bool };
pub const Profile = struct { view: []const u8, operation: []const u8, generation: []const u8, profile: []const u8 };
pub const Network = struct { view: []const u8, operation: []const u8, generation: []const u8, path: []const u8, action: enum { scan, connect, connect_saved, disconnect, enable, disable, cancel } };
pub const Bluetooth = struct { view: []const u8, operation: []const u8, generation: []const u8, path: []const u8, action: enum { pair, connect, disconnect, trust, untrust, power_on, power_off, discover, stop_discovery, cancel } };
/// systemd unit control, separate from adapter power. Stopping the service is
/// confirmed by the peer before it is performed, like power actions.
pub const BluetoothService = struct { view: []const u8, operation: []const u8, generation: []const u8, action: enum { service_on, service_off, boot_on, boot_off }, confirmation: ?[]const u8 = null, cancel: bool = false };
pub const Answer = struct { view: []const u8, operation: []const u8, service: enum { network, bluetooth }, prompt: []const u8, accept: bool, text: ?[]const u8 = null };
pub const NetworkEditor = struct { view: []const u8, operation: []const u8 };
pub const Notifications = struct { view: []const u8, operation: []const u8, action: enum { dnd_on, dnd_off, clear_history, dismiss, invoke }, notification: ?u32 = null, serial: ?[]const u8 = null, key: ?[]const u8 = null };
pub const Lifecycle = struct { view: []const u8, operation: []const u8, action: enum { lock, @"suspend", hibernate, logout, confirm, cancel, inhibit, uninhibit }, confirmation: ?[]const u8 = null };
pub const Power = struct { view: []const u8, operation: []const u8, reboot: bool, cancel: bool = false, confirmation: ?[]const u8 = null };
pub const Media = struct { view: []const u8, operation: []const u8, generation: []const u8, action: enum { select, play_pause, play, pause, stop, next, previous, seek }, position: ?i64 = null };
pub const Layout = struct { view: []const u8, operation: []const u8, output: []const u8, generation: []const u8, layout: ?[]const u8 = null };
pub fn button(a: std.mem.Allocator, id: []const u8, label: []const u8, op: Op, params: anytype, enabled: bool) !Control {
    return .{ .id = id, .label = label, .op = op, .params = try std.json.Stringify.valueAlloc(a, params, .{ .emit_null_optional_fields = false }), .enabled = enabled };
}

test "kde connect page wire snapshot carries firewall state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = try std.json.Stringify.valueAlloc(alloc, KdeConnectPage{
        .settings = .{ .device_name = "Pearl" },
        .firewall = .{ .available = true, .busy = false, .status = "applied", .@"error" = null },
    }, .{ .emit_null_optional_fields = false });
    const parsed = try std.json.parseFromSliceLeaky(KdeConnectPage, alloc, bytes, .{ .ignore_unknown_fields = true });
    try std.testing.expect(parsed.firewall.available);
    try std.testing.expect(!parsed.firewall.busy);
    try std.testing.expectEqualStrings("applied", parsed.firewall.status);
    try std.testing.expect(parsed.firewall.@"error" == null);
}

test "kde connect page decode owns strings after source reuse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), KdeConnectPage{
        .state = "running",
        .settings = .{ .device_name = "Pearl", .custom_addresses = &.{"192.168.1.50"} },
        .devices = &.{.{ .id = "device-id", .name = "Galaxy S25 Ultra", .device_type = "phone", .paired = true, .reachable = true, .connection = "connected" }},
        .firewall = .{ .available = true, .status = "not_checked" },
    }, .{ .emit_null_optional_fields = false });
    const source = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(source);
    const page = try decodeKdeConnectPage(arena.allocator(), source);
    @memset(source, 0xaa);
    try std.testing.expectEqualStrings("running", page.state);
    try std.testing.expectEqualStrings("Pearl", page.settings.device_name);
    try std.testing.expectEqualStrings("192.168.1.50", page.settings.custom_addresses[0]);
    try std.testing.expectEqualStrings("Galaxy S25 Ultra", page.devices[0].name);
    try std.testing.expectEqualStrings("not_checked", page.firewall.status);
}

test "plugin page wire snapshot accepts decimal offsets and omitted optional errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = try std.json.Stringify.valueAlloc(alloc, Page{ .summary = "installed", .rows = &.{}, .offset = p.num(0), .plugins = &.{.{ .id = "demo", .name = "Demo", .version = "1", .digest = "hash", .capabilities = .{}, .settings = &.{}, .status = "disabled" }} }, .{ .emit_null_optional_fields = false });
    const snapshot = try std.json.parseFromSliceLeaky(PluginPage, alloc, bytes, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 1), snapshot.plugins.len);
    try std.testing.expect(snapshot.plugins[0].error_code == null);
    try std.testing.expect(snapshot.discovery_issue == null);
    const issue_bytes = try std.json.Stringify.valueAlloc(alloc, Page{ .summary = "Discovery incomplete", .discovery_issue = "PluginTraversalLimit", .rows = &.{}, .offset = p.num(0) }, .{ .emit_null_optional_fields = false });
    const issue = try std.json.parseFromSliceLeaky(PluginPage, alloc, issue_bytes, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("PluginTraversalLimit", issue.discovery_issue.?);
}

pub const LauncherIconRetry = struct { view: []const u8, operation: []const u8, selection: @import("../desktop/launcher_icon_policy.zig").Config };

test "screen reader owner states map to safe labels and older state stays unavailable" {
    const t = std.testing;
    const labels = [_][]const u8{
        "Screen reader off / policy disabled",
        "Starting Orca",
        "Orca running",
        "Restarting after a failure",
        "Stopped after repeated failures",
        "Orca unavailable or not installed",
        "Stopped",
    };
    for (std.enums.values(e.A11yScreenReaderOwnerState), labels) |owner, label| {
        var session: e.Session = .{
            .id = "session",
            .locked = false,
            .default_seat = null,
            .overview_output = null,
            .overview_window = null,
            .a11y_manager = .active,
            .a11y_monitoring_enabled = true,
            .a11y_grab_active = false,
            .a11y_watcher_count = 2,
            .a11y_pointer_requester_count = 1,
            .a11y_screen_reader = .enabled,
            .a11y_screen_reader_owner = owner,
        };
        const status = screenReaderStatus(&session);
        try t.expect(status.available);
        try t.expectEqual(std.meta.stringToEnum(ScreenReaderOwnerState, @tagName(owner)).?, status.state);
        try t.expectEqualStrings(label, status.label);
        try t.expectEqual(ScreenReaderManagerState.active, status.manager);
        try t.expectEqual(ScreenReaderPolicy.enabled, status.policy.?);
        try t.expectEqual(@as(?u64, 2), status.watcher_count);
    }
    const older = screenReaderStatus(null);
    try t.expect(!older.available);
    try t.expectEqual(ScreenReaderOwnerState.unavailable, older.state);
    try t.expectEqual(ScreenReaderUnavailableReason.older_compositor, older.reason);
    var missing_owner: e.Session = .{
        .id = "session",
        .locked = false,
        .default_seat = null,
        .overview_output = null,
        .overview_window = null,
    };
    const missing = screenReaderStatus(&missing_owner);
    try t.expect(!missing.available);
    try t.expectEqual(ScreenReaderUnavailableReason.older_compositor, missing.reason);
}

test "speech values are bounded typed JSON and retain all seven slots" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const numeric = SpeechValue{ .number = 20 };
    const converted = try numeric.toPolicy(.DefaultRate);
    try t.expectEqual(@as(i16, 20), converted.number);
    try t.expectError(error.InvalidValue, (SpeechValue{}).toPolicy(.DefaultRate));
    try t.expectError(error.InvalidValue, (SpeechValue{ .string = "20", .number = 20 }).toPolicy(.DefaultRate));
    try t.expectError(error.InvalidValueType, (SpeechValue{ .string = "20" }).toPolicy(.DefaultRate));
    try t.expectError(error.NumericOutOfRange, (SpeechValue{ .number = 101 }).toPolicy(.DefaultRate));
    const encoded = try std.json.Stringify.valueAlloc(alloc, numeric, .{});
    try t.expectEqualStrings("{\"number\":20}", encoded);
    var snapshot: SpeechSnapshot = .{};
    snapshot.values[speech_policy.Directive.DefaultRate.index()] = numeric;
    snapshot.values[speech_policy.Directive.DefaultModule.index()] = .{ .string = "espeak-ng" };
    snapshot.modules = &.{ "espeak-ng", "piper" };
    snapshot.languages = &.{ "en-US", "de" };
    const page_bytes = try std.json.Stringify.valueAlloc(alloc, snapshot, .{});
    const decoded = try std.json.parseFromSliceLeaky(SpeechSnapshot, alloc, page_bytes, .{});
    try t.expectEqual(@as(usize, speech_policy.directive_count), decoded.values.len);
    try t.expectEqual(@as(i16, 20), decoded.values[speech_policy.Directive.DefaultRate.index()].?.number.?);
    try t.expectEqualStrings("espeak-ng", decoded.values[speech_policy.Directive.DefaultModule.index()].?.string.?);
    try t.expectEqual(@as(usize, 2), decoded.modules.len);
    try t.expectEqualStrings("piper", decoded.modules[1]);
    try t.expectEqualStrings("de", decoded.languages[1]);
}

test "speech action round trips through the strict editor field decoder" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const updates = [_]SpeechUpdate{.{ .directive = .DefaultRate, .value = .{ .number = 20 } }};
    const action: SpeechAction = .{
        .view = "1",
        .operation = "0123456789abcdef0123456789abcdef",
        .revision = "42",
        .digest = "0000000000000000000000000000000000000000000000000000000000000000",
        .action = .set,
        .updates = &updates,
    };
    const bytes = try std.json.Stringify.valueAlloc(alloc, action, .{});
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{});
    const decoded = try p.fields(SpeechAction, alloc, value);
    try t.expectEqual(@as(usize, 1), decoded.updates.len);
    try t.expect(decoded.action == .set);
    const converted = try decoded.updates[0].toPolicy();
    try t.expectEqual(@as(i16, 20), converted.value.number);
}
