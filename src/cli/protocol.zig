//! Pearl control v1 is independent of Aqueous IPC v1. One bounded request/reply.
const std = @import("std");
const e = @import("../aqueous/entities.zig");
const notes_model = @import("../notes/model.zig");
const notes_spool = @import("../notes/spool.zig");
pub const settings_navigation = @import("../desktop/settings_navigation.zig");
pub const Edge = @import("../ui/surfaces/policy.zig").Edge;
pub const max_frame = 8192;
pub const ConnectivityService = enum { network, bluetooth };
pub const ConnectivityAction = enum { scan, connect, connect_saved, disconnect, enable, disable, cancel, pair, trust, untrust, discover, stop_discovery, service_on, service_off, boot_on, boot_off };
pub const SessionAction = enum { dnd_on, dnd_off, clear_history, dismiss, invoke, select, play_pause, play, pause, stop, next, previous, seek, tray_activate, tray_secondary, tray_menu, tray_click };
pub const KdeConnectAction = enum { pair, cancel_pair, accept_pair, reject_pair, unpair, connect, refresh, retry_conflict };
pub const Op = enum { assistant_status, assistant_show, assistant_stop, assistant_clear, assistant_release, assistant_cancel, semantic_status, semantic_index, semantic_stop, semantic_delete, desktop_focus, window_switcher_next, window_switcher_previous, window_switcher_dismiss, night_light_status, night_light_action, running_apps_show, plugin_refresh, plugin_list, plugin_inspect, plugin_enable, plugin_disable, plugin_reload, wm_action, dock_show, dock_hide, dock_pin, dock_unpin, clipboard_status, clipboard_show, clipboard_toggle, clipboard_clear, clipboard_delete, clipboard_select, emoji_show, emoji_toggle, capture_status, capture_show, capture_output, capture_region, capture_window, capture_windows, capture_copy, capture_save, capture_cancel, lifecycle_status, lifecycle_action, aqueous_reload, aqueous_keep, aqueous_revert, aqueous_rebase, aqueous_resolve, aqueous_record, aqueous_show, aqueous_status, aqueous_refresh, aqueous_draft, aqueous_validate, aqueous_apply, aqueous_discard, preferences_status, preferences_apply, preferences_reload, settings_show, session_status, session_action, notifications_toggle, media_toggle, tray_toggle, connectivity_status, connectivity_action, kdeconnect_status, kdeconnect_action, status, report, popup_show, popup_hide, popup_toggle, bar_set, frame_set, osd_show, osk_show, osk_hide, osk_toggle, quit, launcher_show, launcher_hide, launcher_toggle, control_show, control_toggle, calendar_toggle, bar_groups, layout_get, layout_set, overview_toggle, services_status, audio_set, brightness_set, profile_set, apps_launch, notes_status, notes_new, notes_open, notes_board, notes_import };
fn validKdeDeviceId(value: []const u8) bool {
    if (value.len < 32 or value.len > 38) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}
pub const Request = struct {
    pearl: u32 = 1,
    id: []const u8 = "1",
    session: []const u8 = "",
    display: []const u8 = "",
    op: Op,
    command: ?SessionAction = null,
    notification: ?u32 = null,
    position: ?i64 = null,
    menu_id: ?i32 = null,
    revision: ?u64 = null,
    service: ?ConnectivityService = null,
    action: ?ConnectivityAction = null,
    kde_device: ?[]const u8 = null,
    kde_action: ?KdeConnectAction = null,
    kde_serial: ?u64 = null,
    path: ?[]const u8 = null,
    generation: ?u64 = null,
    device: ?u32 = null,
    kind: ?@import("../services/policy.zig").Kind = null,
    volume: ?u8 = null,
    mute: ?bool = null,
    make_default: ?bool = null,
    target: ?u32 = null,
    percent: ?u8 = null,
    delta: ?i16 = null,
    profile: ?u8 = null,
    offset: ?u16 = null,
    output: ?[]const u8 = null,
    page: ?settings_navigation.Route = null,
    section: ?[]const u8 = null,
    activation: ?[]const u8 = null,
    edge: ?Edge = null,
    size: ?u16 = null,
    text: ?[]const u8 = null,
    duration_ms: ?u32 = null,
    left: ?[]const u8 = null,
    center: ?[]const u8 = null,
    right: ?[]const u8 = null,
    layout: ?[]const u8 = null,
    blob: ?[]const u8 = null,
    color: ?[]const u8 = null,
    note_id: ?[]const u8 = null,

    pub fn settingsTarget(self: Request) settings_navigation.Target {
        return settings_navigation.normalize(.{ .page = if (self.op == .aqueous_show) .aqueous else self.page orelse .overview, .section = if (self.op == .aqueous_show) self.section orelse self.text else self.section });
    }
    pub fn compactPage(self: Request) settings_navigation.Route {
        return self.page orelse .overview;
    }
};
pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Request {
    if (bytes.len == 0 or bytes.len > max_frame or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRequest;
    // Reject nesting before constructing a JSON DOM.
    var string = false;
    var escaped = false;
    var depth: usize = 0;
    for (bytes) |ch| {
        if (string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                string = false;
            }
        } else switch (ch) {
            '"' => string = true,
            '[' => return error.InvalidRequest,
            '{' => {
                depth += 1;
                if (depth > 1) return error.InvalidRequest;
            },
            '}' => {
                if (depth == 0) return error.InvalidRequest;
                depth -= 1;
            },
            else => {},
        }
    }
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .max_value_len = max_frame });
    if (value != .object) return error.InvalidRequest;
    for ([_][]const u8{ "pearl", "id", "session", "display", "op" }) |name| if (!value.object.contains(name)) return error.InvalidRequest;
    const r = try e.read(Request, a, value);
    if (r.pearl != 1) return error.Version;
    try e.decimal(r.id);
    try e.sessionToken(r.session);
    if (r.display.len == 0 or r.display.len > 4096 or std.mem.indexOfScalar(u8, r.display, 0) != null) return error.InvalidRequest;
    var it = value.object.iterator();
    while (it.next()) |field| {
        const key = field.key_ptr.*;
        if (std.mem.eql(u8, key, "pearl") or std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "session") or std.mem.eql(u8, key, "display") or std.mem.eql(u8, key, "op")) continue;
        const allowed = switch (r.op) {
            .assistant_status, .assistant_show, .assistant_stop, .assistant_clear, .assistant_release, .assistant_cancel, .semantic_status, .semantic_index, .semantic_stop, .semantic_delete, .night_light_status => &[_][]const u8{},
            .night_light_action => &[_][]const u8{"text"},
            .lifecycle_status, .aqueous_reload, .aqueous_keep, .aqueous_revert, .aqueous_rebase, .aqueous_resolve, .aqueous_refresh, .aqueous_validate, .aqueous_apply, .aqueous_discard, .preferences_status, .preferences_reload, .status, .report, .popup_hide, .launcher_hide, .quit => &[_][]const u8{},
            .clipboard_status, .clipboard_clear, .capture_status, .capture_cancel => &[_][]const u8{},
            .dock_pin, .dock_unpin => &[_][]const u8{ "output", "text" },
            .dock_show, .dock_hide, .clipboard_show, .clipboard_toggle, .emoji_show, .emoji_toggle, .capture_show, .capture_output, .osk_show, .osk_hide, .osk_toggle => &[_][]const u8{"output"},
            .clipboard_delete, .clipboard_select, .capture_copy => &[_][]const u8{"generation"},
            .capture_save => &[_][]const u8{ "generation", "path" },
            .wm_action => &[_][]const u8{"text"},
            .apps_launch => &[_][]const u8{"text"},
            .capture_window => &[_][]const u8{"text"},
            .capture_windows => &[_][]const u8{"offset"},
            .capture_region => &[_][]const u8{ "output", "text" },
            .lifecycle_action => &[_][]const u8{ "text", "generation" },
            .aqueous_show => &[_][]const u8{ "output", "text", "section", "activation" },
            .settings_show => &[_][]const u8{ "output", "page", "section", "activation" },
            .control_show, .control_toggle => &[_][]const u8{ "output", "page" },
            .desktop_focus, .window_switcher_next, .window_switcher_previous, .window_switcher_dismiss, .running_apps_show, .notifications_toggle, .media_toggle, .tray_toggle, .popup_show, .popup_toggle, .launcher_show, .launcher_toggle, .calendar_toggle, .overview_toggle, .layout_get => &[_][]const u8{"output"},
            .bar_set, .frame_set => &[_][]const u8{ "output", "edge", "size" },
            .osd_show => &[_][]const u8{ "output", "text", "duration_ms" },
            .bar_groups => &[_][]const u8{ "output", "left", "center", "right" },
            .layout_set => &[_][]const u8{ "output", "layout" },
            .session_status => &[_][]const u8{"offset"},
            .aqueous_record, .aqueous_status, .aqueous_draft => &[_][]const u8{"text"},
            .plugin_refresh => &[_][]const u8{},
            .plugin_list => &[_][]const u8{"offset"},
            .plugin_inspect, .plugin_reload => &[_][]const u8{"path"},
            .plugin_enable => &[_][]const u8{ "path", "text", "revision" },
            .plugin_disable => &[_][]const u8{ "path", "revision" },
            .preferences_apply => &[_][]const u8{ "text", "revision" },
            .session_action => &[_][]const u8{ "command", "notification", "generation", "position", "menu_id", "revision", "text" },
            .connectivity_status => &[_][]const u8{"offset"},
            .connectivity_action => &[_][]const u8{ "service", "action", "path", "generation" },
            .kdeconnect_status => &[_][]const u8{"offset"},
            .kdeconnect_action => &[_][]const u8{ "kde_device", "kde_action", "kde_serial", "generation" },
            .services_status => &[_][]const u8{"offset"},
            .audio_set => &[_][]const u8{ "generation", "device", "kind", "volume", "mute", "make_default", "target" },
            .brightness_set => &[_][]const u8{ "percent", "delta", "output" },
            .profile_set => &[_][]const u8{"profile"},
            .notes_status, .notes_board => &[_][]const u8{},
            .notes_new => &[_][]const u8{ "text", "blob", "color", "output" },
            .notes_open => &[_][]const u8{"note_id"},
            .notes_import => &[_][]const u8{"blob"},
        };
        var found = false;
        for (allowed) |name| if (std.mem.eql(u8, key, name)) {
            found = true;
            break;
        };
        if (!found) return error.InvalidRequest;
    }
    if (r.output) |id| if (id.len == 0 or id.len > 1024 or std.mem.indexOfScalar(u8, id, 0) != null) return error.InvalidRequest;
    const notes_op = switch (r.op) {
        .notes_status, .notes_new, .notes_open, .notes_board, .notes_import => true,
        else => false,
    };
    if (notes_op) {
        for ([_][]const u8{ "text", "blob", "color", "note_id", "output" }) |name| {
            if (value.object.get(name)) |field| if (field == .null) return error.InvalidRequest;
        }
    }
    if (value.object.contains("page")) {
        const page = r.page orelse return error.InvalidRequest;
        if (r.op != .settings_show and !page.isCompact()) return error.InvalidRequest;
    }
    if (r.op == .settings_show or r.op == .aqueous_show) {
        if (r.section != null and r.text != null) return error.InvalidRequest;
        if (value.object.contains("text") and r.text == null) return error.InvalidRequest;
        r.settingsTarget().validate() catch return error.InvalidRequest;
        if (value.object.contains("section") and r.section == null) return error.InvalidRequest;
        if (value.object.contains("activation") and r.activation == null) return error.InvalidRequest;
        if (r.activation) |token| if (token.len == 0 or token.len > 4096 or std.mem.indexOfScalar(u8, token, 0) != null) return error.InvalidRequest;
    }
    switch (r.op) {
        .night_light_action => {
            _ = std.meta.stringToEnum(@import("../services/night_light_policy.zig").Action, r.text orelse return error.InvalidRequest) orelse return error.InvalidRequest;
        },
        .dock_pin, .dock_unpin => {
            if (!@import("../desktop/dock_policy.zig").desktopId(r.text orelse return error.InvalidRequest)) return error.InvalidRequest;
        },
        .clipboard_delete, .clipboard_select, .capture_copy, .capture_save => {
            if (r.generation == null or r.generation == 0) return error.InvalidRequest;
            if (r.path) |path| if (path.len == 0 or path.len >= 1024 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRequest;
        },
        .wm_action => {
            const text = r.text orelse return error.InvalidRequest;
            if (text.len == 0 or text.len > 4096) return error.InvalidRequest;
        },
        .capture_window => {
            const id = r.text orelse return error.InvalidRequest;
            if (id.len == 0 or id.len > 128 or std.mem.indexOfScalar(u8, id, 0) != null) return error.InvalidRequest;
        },
        .capture_region => {
            _ = @import("../services/clipboard_policy.zig").region(r.text orelse return error.InvalidRequest, 32768, 32768) catch return error.InvalidRequest;
        },
        .lifecycle_action => {
            const name = r.text orelse return error.InvalidRequest;
            var known = false;
            for ([_][]const u8{ "lock", "suspend", "hibernate", "logout", "confirm", "cancel", "inhibit", "uninhibit" }) |candidate| if (std.mem.eql(u8, name, candidate)) {
                known = true;
                break;
            };
            if (!known or (std.mem.eql(u8, name, "confirm") != (r.generation != null))) return error.InvalidRequest;
        },
        .aqueous_record => {
            if (r.text == null or r.text.?.len > 128) return error.InvalidRequest;
        },
        .aqueous_draft => {
            if (r.text == null or r.text.?.len > 6500) return error.InvalidRequest;
        },
        .aqueous_status => {
            if (r.text) |v| if (v.len > 128) return error.InvalidRequest;
        },
        .plugin_list => if ((r.offset orelse 0) > 32) return error.InvalidRequest,
        .plugin_inspect, .plugin_reload, .plugin_enable, .plugin_disable => {
            if (!@import("../plugins/model.zig").identifier(r.path orelse return error.InvalidRequest)) return error.InvalidRequest;
            if ((r.op == .plugin_enable or r.op == .plugin_disable) and r.revision == null) return error.InvalidRequest;
            if (r.op == .plugin_enable and !@import("../plugins/model.zig").digestValid(r.text orelse return error.InvalidRequest)) return error.InvalidRequest;
        },
        .preferences_apply => {
            if (r.revision == null or r.text == null or r.text.?.len > 6500) return error.InvalidRequest;
        },
        .session_status => if ((r.offset orelse 0) > 64) return error.InvalidRequest,
        .session_action => {
            const c = r.command orelse return error.InvalidRequest;
            const note = c == .dismiss or c == .invoke;
            const player = c == .select or c == .play_pause or c == .play or c == .pause or c == .stop or c == .next or c == .previous or c == .seek;
            const tray = c == .tray_activate or c == .tray_secondary or c == .tray_menu or c == .tray_click;
            if (note != (r.notification != null) or (player or tray) != (r.generation != null) or (c == .seek) != (r.position != null) or (c == .invoke) != (r.text != null) or (c == .tray_click) != (r.revision != null)) return error.InvalidRequest;
            if (r.notification == 0 or r.generation == 0) return error.InvalidRequest;
            if (r.menu_id != null and c != .tray_menu and c != .tray_click) return error.InvalidRequest;
            if (c == .tray_click and r.menu_id == null) return error.InvalidRequest;
            if (r.position) |v| if (v < 0) return error.InvalidRequest;
            if (r.text) |v| if (v.len == 0 or v.len > 96 or std.mem.indexOfScalar(u8, v, 0) != null) return error.InvalidRequest;
        },
        .connectivity_action => {
            const service = r.service orelse return error.InvalidRequest;
            const action = r.action orelse return error.InvalidRequest;
            if (r.generation == null) return error.InvalidRequest;
            const unit_action = action == .service_on or action == .service_off or action == .boot_on or action == .boot_off;
            if (service == .network and (action == .pair or action == .trust or action == .untrust or action == .discover or action == .stop_discovery or unit_action)) return error.InvalidRequest;
            if (service == .bluetooth and (action == .scan or action == .connect_saved)) return error.InvalidRequest;
            const needs_path = action != .cancel and action != .stop_discovery and !unit_action and !(service == .network and (action == .enable or action == .disable));
            if (needs_path != (r.path != null)) return error.InvalidRequest;
            if (r.path) |path| {
                if (path.len < 2 or path.len > 512 or path[0] != '/' or path[path.len - 1] == '/' or std.mem.indexOf(u8, path, "//") != null) return error.InvalidRequest;
                for (path) |c| if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '_')) return error.InvalidRequest;
            }
        },
        .audio_set => {
            const kind = r.kind orelse return error.InvalidRequest;
            if ((r.device == null) != (r.generation == null)) return error.InvalidRequest;
            if (r.device == null and kind != .sink and kind != .source) return error.InvalidRequest;
            if (r.volume == null and r.mute == null and r.make_default == null and r.target == null) return error.InvalidRequest;
            if (r.volume) |v| if (v > 100) return error.InvalidRequest;
            if (r.make_default) |v| if (!v or (kind != .sink and kind != .source)) return error.InvalidRequest;
            if (r.target != null and kind != .playback and kind != .recording) return error.InvalidRequest;
        },
        .brightness_set => {
            if ((r.percent == null) == (r.delta == null)) return error.InvalidRequest;
            if (r.percent) |v| if (v > 100) return error.InvalidRequest;
            if (r.delta) |v| if (v == 0 or v < -100 or v > 100) return error.InvalidRequest;
        },
        .profile_set => if (r.profile == null or r.profile.? > 2) return error.InvalidRequest,
        .services_status => if (r.offset != null and r.offset.? > 128) return error.InvalidRequest,
        .kdeconnect_status => if ((r.offset orelse 0) > 32) return error.InvalidRequest,
        .kdeconnect_action => {
            if (value.object.contains("kde_action") and r.kde_action == null) return error.InvalidRequest;
            const action = r.kde_action orelse return error.InvalidRequest;
            if (value.object.contains("generation") and r.generation == null) return error.InvalidRequest;
            if (r.generation == null) return error.InvalidRequest;
            if (value.object.contains("kde_device") and r.kde_device == null) return error.InvalidRequest;
            if (value.object.contains("kde_serial") and r.kde_serial == null) return error.InvalidRequest;
            if (r.kde_device) |id| if (!validKdeDeviceId(id)) return error.InvalidRequest;
            switch (action) {
                .retry_conflict => if (r.kde_device != null or r.kde_serial != null) return error.InvalidRequest,
                .refresh => if (r.kde_serial != null) return error.InvalidRequest,
                .pair, .connect, .unpair => {
                    if (r.kde_device == null or r.kde_serial != null) return error.InvalidRequest;
                },
                .cancel_pair, .accept_pair, .reject_pair => {
                    if (r.kde_device == null or r.kde_serial == null or r.kde_serial.? == 0) return error.InvalidRequest;
                },
            }
        },
        .bar_groups => {
            if (r.output == null or r.left == null or r.center == null or r.right == null) return error.InvalidRequest;
            try (@import("../desktop/policy.zig").Groups{ .left = r.left.?, .center = r.center.?, .right = r.right.? }).validate();
        },
        .layout_get => if (r.output == null) return error.InvalidRequest,
        .layout_set => {
            if (r.output == null or r.layout == null) return error.InvalidRequest;
            _ = std.meta.stringToEnum(@import("../desktop/policy.zig").Layout, r.layout.?) orelse return error.InvalidRequest;
        },
        .bar_set, .frame_set => {
            if (r.output == null or r.edge == null or r.size == null) return error.InvalidRequest;
            if (r.size.? > 160 or (r.op == .bar_set and r.size.? < 32)) return error.InvalidRequest;
        },
        .osd_show => {
            const message = r.text orelse return error.InvalidRequest;
            if (message.len == 0 or message.len > 512 or std.mem.indexOfScalar(u8, message, 0) != null) return error.InvalidRequest;
            if (r.duration_ms) |ms| if (ms < 100 or ms > 10000) return error.InvalidRequest;
        },
        .notes_new => {
            if (r.text != null and r.blob != null) return error.InvalidRequest;
            if (r.blob) |token| if (!notes_spool.validToken(token)) return error.InvalidRequest;
            if (r.color) |color| _ = notes_model.parseColor(color) catch return error.InvalidRequest;
            if (r.output) |output| if (!notes_model.validOutput(output)) return error.InvalidRequest;
        },
        .notes_open => {
            if (r.note_id) |note_id| if (!notes_model.validId(note_id)) return error.InvalidRequest;
        },
        .notes_import => {
            if (r.blob == null or !notes_spool.validToken(r.blob.?)) return error.InvalidRequest;
        },
        .notes_status, .notes_board => {},
        else => {},
    }
    return r;
}
pub fn displayPath(a: std.mem.Allocator, runtime: []const u8, display: []const u8) ![:0]u8 {
    if (display.len == 0 or std.mem.indexOfScalar(u8, display, 0) != null) return error.InvalidDisplay;
    if (display[0] == '/') {
        const normalized = try std.fs.path.resolve(a, &.{display});
        defer a.free(normalized);
        return a.dupeSentinel(u8, normalized, 0);
    }
    if (std.mem.indexOfScalar(u8, display, '/') != null or std.mem.eql(u8, display, ".") or std.mem.eql(u8, display, "..")) return error.InvalidDisplay;
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ runtime, display }, 0);
}
pub fn endpoint(a: std.mem.Allocator, runtime: []const u8, session: []const u8) ![:0]u8 {
    try e.sessionToken(session);
    const result = try std.fmt.allocPrintSentinel(a, "{s}/pearl/{s}/control.sock", .{ runtime, session }, 0);
    errdefer a.free(result);
    if (result.len >= 108) return error.InvalidEndpoint;
    return result;
}

test "control schema rejects malformed, nested, unversioned and oversized requests" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "\"id\":\"7\",\"session\":\"0123456789abcdef0123456789abcdef\",\"display\":\"/run/user/1/wayland-1\",\"op\":\"status\"";
    const valid = try parse(a, "{\"pearl\":1," ++ prefix ++ "}");
    try t.expectEqualStrings("7", valid.id);
    try t.expectError(error.Version, parse(a, "{\"pearl\":2," ++ prefix ++ "}"));
    try t.expectError(error.InvalidRequest, parse(a, "{" ++ prefix ++ "}"));
    try t.expectError(error.InvalidRequest, parse(a, "{\"pearl\":1," ++ prefix ++ ",\"extra\":true}"));
    try t.expectError(error.InvalidRequest, parse(a, "{\"pearl\":1," ++ prefix ++ ",\"extra\":{\"deep\":[]}}"));
    try t.expectError(error.InvalidRequest, parse(a, "\xff"));
    try t.expectError(error.InvalidRequest, parse(a, @import("test_strings").string(" ", (max_frame + 1))));
    if (parse(a, "{\"pearl\":\"1\"," ++ prefix ++ "}")) |_| return error.AcceptedWrongType else |_| {}
    if (parse(a, "{\"pearl\":1,\"pearl\":1," ++ prefix ++ "}")) |_| return error.AcceptedDuplicateField else |_| {}
}

test "wire compact pages reject malformed, duplicate, app-only and unrelated fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "{\"pearl\":1,\"id\":\"7\",\"session\":\"0123456789abcdef0123456789abcdef\",\"display\":\"/private/wayland-1\",";
    for ([_]Op{ .control_show, .control_toggle }) |op| {
        var request: Request = .{ .op = op, .session = "0123456789abcdef0123456789abcdef", .display = "/private/wayland-1" };
        const legacy = try parse(a, try std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false }));
        try t.expectEqual(settings_navigation.Route.overview, legacy.compactPage());
        for (std.enums.values(settings_navigation.Route)) |page| {
            request.page = page;
            const bytes = try std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false });
            if (page.isCompact()) {
                const decoded = try parse(a, bytes);
                try t.expectEqual(page, decoded.compactPage());
                try t.expectEqual(op, decoded.op);
            } else try t.expectError(error.InvalidRequest, parse(a, bytes));
        }
    }
    for ([_][]const u8{
        "\"op\":\"control_show\",\"page\":\"unknown\"}",
        "\"op\":\"control_toggle\",\"page\":\"Sound\"}",
        "\"op\":\"control_show\",\"page\":null}",
        "\"op\":\"control_show\",\"page\":3}",
        "\"op\":\"control_show\",\"page\":true}",
        "\"op\":\"control_show\",\"page\":\"sound\",\"page\":\"network\"}",
        "\"op\":\"control_show\",\"page\":\"sound\",\"output\":\"\"}",
        "\"op\":\"control_show\",\"page\":\"sound\",\"extra\":true}",
        "\"op\":\"control_show\",\"page\":\"accessibility\"}",
        "\"op\":\"popup_show\",\"page\":\"overview\"}",
        "\"op\":\"status\",\"page\":null}",
    }) |suffix| {
        if (parse(a, try std.mem.concat(a, u8, &.{ prefix, suffix }))) |_| return error.AcceptedInvalidPage else |_| {}
    }
}

test "standalone launch wire rejects null and malformed activation or section fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "{\"pearl\":1,\"id\":\"7\",\"session\":\"0123456789abcdef0123456789abcdef\",\"display\":\"/private/wayland-1\",";
    for ([_][]const u8{
        "\"op\":\"settings_show\",\"section\":null}",
        "\"op\":\"settings_show\",\"activation\":null}",
        "\"op\":\"settings_show\",\"activation\":\"\"}",
        "\"op\":\"settings_show\",\"activation\":\"a\\u0000b\"}",
        "\"op\":\"settings_show\",\"page\":\"aqueous\",\"section\":\"unknown\"}",
        "\"op\":\"aqueous_show\",\"text\":null}",
        "\"op\":\"aqueous_show\",\"text\":\"input\",\"section\":\"input\"}",
        "\"op\":\"control_show\",\"activation\":\"token\"}",
    }) |suffix| {
        if (parse(a, try std.mem.concat(a, u8, &.{ prefix, suffix }))) |_| return error.AcceptedInvalidLaunch else |_| {}
    }
    const accessibility: Request = .{ .op = .settings_show, .session = "0123456789abcdef0123456789abcdef", .display = "/private/wayland-1", .page = .accessibility };
    const accessibility_decoded = try parse(a, try std.json.Stringify.valueAlloc(a, accessibility, .{ .emit_null_optional_fields = false }));
    try t.expectEqual(settings_navigation.Route.accessibility, accessibility_decoded.settingsTarget().page);

    var token: [4097]u8 = @splat('a');
    var request: Request = .{ .op = .settings_show, .session = "0123456789abcdef0123456789abcdef", .display = "/private/wayland-1", .page = .aqueous, .section = "displays", .activation = token[0..4096] };
    const decoded = try parse(a, try std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false }));
    try t.expectEqualStrings("displays", decoded.settingsTarget().section.?);
    request.activation = &token;
    try t.expectError(error.InvalidRequest, parse(a, try std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false })));
}

test "control fields have operation-specific bounds and endpoint identity is normalized" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Request = .{ .op = .bar_set, .session = "0123456789abcdef0123456789abcdef", .display = "/run/user/1/wayland-1", .output = "output:1", .edge = .left, .size = 32 };
    _ = try parse(a, try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false }));
    r.size = 31;
    try t.expectError(error.InvalidRequest, parse(a, try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false })));
    r.op = .frame_set;
    r.size = 0;
    _ = try parse(a, try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false }));
    r.size = 161;
    try t.expectError(error.InvalidRequest, parse(a, try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false })));
    r = .{ .op = .osd_show, .session = r.session, .display = r.display, .text = "test", .duration_ms = 10001 };
    try t.expectError(error.InvalidRequest, parse(a, try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false })));
    r.duration_ms = 100;
    r.text = @import("test_strings").string("x", 513);
    try t.expectError(error.InvalidRequest, parse(a, try std.json.Stringify.valueAlloc(a, r, .{ .emit_null_optional_fields = false })));
    try t.expectEqualStrings("/run/user/1/wayland-1", try displayPath(a, "/run/user/1", "wayland-1"));
    try t.expectEqualStrings("/run/user/1/wayland-1", try displayPath(a, "/unused", "/run/user/1/./wayland-1"));
    try t.expectError(error.InvalidDisplay, displayPath(a, "/run/user/1", "../wayland-1"));
    try t.expectError(error.InvalidEndpoint, endpoint(a, "/" ++ @import("test_strings").string("x", 90), r.session));
}

test "notes ops enforce strict fields, token shape and exclusive text or blob" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "{\"pearl\":1,\"id\":\"7\",\"session\":\"0123456789abcdef0123456789abcdef\",\"display\":\"/run/user/1/wayland-1\",";
    const token = "0123456789abcdef0123456789abcdef";

    for ([_][]const u8{
        "\"op\":\"notes_status\"}",
        "\"op\":\"notes_board\"}",
        "\"op\":\"notes_new\"}",
        "\"op\":\"notes_new\",\"text\":\"hello\",\"color\":\"pink\",\"output\":\"DP-1\"}",
        "\"op\":\"notes_new\",\"blob\":\"0123456789abcdef0123456789abcdef\"}",
        "\"op\":\"notes_open\"}",
        "\"op\":\"notes_open\",\"note_id\":\"note123\"}",
        "\"op\":\"notes_import\",\"blob\":\"0123456789abcdef0123456789abcdef\"}",
    }) |suffix| {
        const parsed = try parse(a, try std.mem.concat(a, u8, &.{ prefix, suffix }));
        try t.expectEqual(true, switch (parsed.op) {
            .notes_status, .notes_new, .notes_open, .notes_board, .notes_import => true,
            else => false,
        });
    }
    for ([_][]const u8{
        "\"op\":\"notes_new\",\"text\":\"a\",\"blob\":\"0123456789abcdef0123456789abcdef\"}",
        "\"op\":\"notes_new\",\"blob\":\"short\"}",
        "\"op\":\"notes_new\",\"blob\":\"0123456789ABCDEF0123456789abcdef\"}",
        "\"op\":\"notes_new\",\"blob\":\"../0123456789abcdef0123456789ab\"}",
        "\"op\":\"notes_new\",\"blob\":\"/tmp/0123456789abcdef0123456789ab\"}",
        "\"op\":\"notes_new\",\"blob\":123}",
        "\"op\":\"notes_new\",\"blob\":null}",
        "\"op\":\"notes_new\",\"text\":null}",
        "\"op\":\"notes_new\",\"color\":\"chartreuse\"}",
        "\"op\":\"notes_new\",\"color\":null}",
        "\"op\":\"notes_new\",\"output\":\"\"}",
        "\"op\":\"notes_new\",\"output\":\"bad\\u0000output\"}",
        "\"op\":\"notes_new\",\"output\":null}",
        "\"op\":\"notes_new\",\"extra\":true}",
        "\"op\":\"notes_new\",\"text\":\"a\",\"text\":\"b\"}",
        "\"op\":\"notes_open\",\"note_id\":\"bad/id\"}",
        "\"op\":\"notes_open\",\"note_id\":null}",
        "\"op\":\"notes_open\",\"note_id\":7}",
        "\"op\":\"notes_open\",\"extra\":\"x\"}",
        "\"op\":\"notes_import\"}",
        "\"op\":\"notes_import\",\"blob\":null}",
        "\"op\":\"notes_import\",\"blob\":\"not-a-token\"}",
        "\"op\":\"notes_import\",\"blob\":\"0123456789abcdef0123456789abcdef\",\"text\":\"x\"}",
        "\"op\":\"notes_status\",\"output\":\"DP-1\"}",
        "\"op\":\"notes_board\",\"blob\":\"0123456789abcdef0123456789abcdef\"}",
    }) |suffix| {
        if (parse(a, try std.mem.concat(a, u8, &.{ prefix, suffix }))) |_| return error.AcceptedInvalidNotesRequest else |_| {}
    }
    var big: [max_frame]u8 = @splat('x');
    var request: Request = .{ .op = .notes_new, .session = "0123456789abcdef0123456789abcdef", .display = "/run/user/1/wayland-1", .text = &big };
    const encoded = try std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false });
    try t.expectError(error.InvalidRequest, parse(a, encoded));
    request.text = big[0 .. max_frame / 2];
    const small = try std.json.Stringify.valueAlloc(a, request, .{ .emit_null_optional_fields = false });
    try t.expect(small.len <= max_frame);
    const ok = try parse(a, small);
    try t.expectEqual(Op.notes_new, ok.op);
    try t.expectEqualStrings(token, "0123456789abcdef0123456789abcdef");
}
