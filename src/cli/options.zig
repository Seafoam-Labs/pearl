const std = @import("std");
const protocol = @import("protocol.zig");
const logging = @import("../core/logging.zig");
pub const Options = union(enum) { help, version, request: protocol.Request };

test "brightness targeting and relative adjustments preserve validated wire semantics" {
    const absolute = try parse(&.{ "brightness", "set", "--output", "DP-1", "--percent", "0" });
    try std.testing.expectEqualStrings("DP-1", absolute.request.output.?);
    try std.testing.expectEqual(@as(?u8, 0), absolute.request.percent);
    const relative = try parse(&.{ "brightness", "adjust", "--delta", "-5" });
    try std.testing.expectEqual(@as(?i16, -5), relative.request.delta);
    try std.testing.expectError(error.Usage, parse(&.{ "brightness", "adjust", "--delta", "0" }));
    try std.testing.expectError(error.Usage, parse(&.{ "brightness", "adjust", "--delta", "101" }));
    try std.testing.expectError(error.Usage, parse(&.{ "brightness", "set", "--percent", "20", "--delta", "5" }));
}

/// Verbosity flags are process-wide rather than request fields, so they are
/// lifted out of argv before the positional command parse.
pub const Verbosity = struct {
    level: ?std.log.Level = null,
    scopes: ?std.EnumSet(logging.Scope) = null,
    remaining: [][]const u8 = &.{},
};

pub fn takeVerbosity(args: [][]const u8) !Verbosity {
    var result: Verbosity = .{};
    var kept: usize = 0;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const level = std.mem.eql(u8, args[index], "--log-level");
        if (!level and !std.mem.eql(u8, args[index], "--log-scopes")) {
            args[kept] = args[index];
            kept += 1;
            continue;
        }
        if (index + 1 >= args.len) return error.Usage;
        const value = args[index + 1];
        if (level) {
            result.level = logging.parseLevel(value) orelse return error.Usage;
        } else {
            result.scopes = logging.parseScopes(value) orelse return error.Usage;
        }
        index += 1;
    }
    result.remaining = args[0..kept];
    return result;
}

test "verbosity flags are lifted out and leave the command intact" {
    const t = std.testing;
    var args = [_][]const u8{ "--log-level", "debug", "status", "--log-scopes", "all,~cli" };
    const verbosity = try takeVerbosity(&args);
    try t.expectEqual(std.log.Level.debug, verbosity.level.?);
    try t.expect(!verbosity.scopes.?.contains(.cli) and verbosity.scopes.?.contains(.core));
    try t.expectEqualSlices([]const u8, &.{"status"}, verbosity.remaining);
    var plain_arguments = [_][]const u8{ "session", "status", "--offset", "1" };
    const plain = try takeVerbosity(&plain_arguments);
    try t.expectEqual(null, plain.level);
    try t.expectEqual(null, plain.scopes);
    try t.expectEqualSlices([]const u8, &.{ "session", "status", "--offset", "1" }, plain.remaining);
    var missing_value = [_][]const u8{"--log-level"};
    try t.expectError(error.Usage, takeVerbosity(&missing_value));
    var unknown_level = [_][]const u8{ "--log-level", "bogus" };
    try t.expectError(error.Usage, takeVerbosity(&unknown_level));
    var unknown_scope = [_][]const u8{ "status", "--log-scopes", "~bogus" };
    try t.expectError(error.Usage, takeVerbosity(&unknown_scope));
}
test "night light commands are explicit and reject unrelated flags" {
    try std.testing.expectEqual(protocol.Op.night_light_status, (try parse(&.{ "night-light", "status" })).request.op);
    for ([_][]const u8{ "on", "off", "toggle", "resume", "retry" }) |action| {
        const request = (try parse(&.{ "night-light", action })).request;
        try std.testing.expectEqual(protocol.Op.night_light_action, request.op);
        try std.testing.expectEqualStrings(action, request.text.?);
    }
    try std.testing.expectError(error.Usage, parse(&.{ "night-light", "enable" }));
    try std.testing.expectError(error.Usage, parse(&.{ "night-light", "on", "--output", "1" }));
}
pub fn parse(args: []const []const u8) !Options {
    if (args.len == 1 and std.mem.eql(u8, args[0], "--help")) return .help;
    if (args.len == 1 and std.mem.eql(u8, args[0], "--version")) return .version;
    if (args.len == 0) return error.Usage;
    var index: usize = 1;
    const op: protocol.Op = blk: {
        if (std.mem.eql(u8, args[0], "lock")) break :blk .lifecycle_action;
        if (std.mem.eql(u8, args[0], "status")) break :blk .status;
        if (std.mem.eql(u8, args[0], "report")) break :blk .report;
        if (std.mem.eql(u8, args[0], "quit")) break :blk .quit;
        if (args.len < 2) return error.Usage;
        index = 2;
        if (std.mem.eql(u8, args[0], "desktop") and std.mem.eql(u8, args[1], "focus")) break :blk .desktop_focus;
        if (std.mem.eql(u8, args[0], "night-light")) {
            if (args.len != 2) return error.Usage;
            if (std.mem.eql(u8, args[1], "status")) break :blk .night_light_status;
            _ = std.meta.stringToEnum(@import("../services/night_light_policy.zig").Action, args[1]) orelse return error.Usage;
            break :blk .night_light_action;
        }
        const pairs = .{ .{ "assistant", "release", protocol.Op.assistant_release }, .{ "assistant", "cancel", protocol.Op.assistant_cancel }, .{ "assistant", "status", protocol.Op.assistant_status }, .{ "assistant", "show", protocol.Op.assistant_show }, .{ "assistant", "stop", protocol.Op.assistant_stop }, .{ "assistant", "clear", protocol.Op.assistant_clear }, .{ "semantic", "status", protocol.Op.semantic_status }, .{ "semantic", "index", protocol.Op.semantic_index }, .{ "semantic", "stop", protocol.Op.semantic_stop }, .{ "semantic", "delete", protocol.Op.semantic_delete }, .{ "window-switcher", "next", protocol.Op.window_switcher_next }, .{ "window-switcher", "previous", protocol.Op.window_switcher_previous }, .{ "window-switcher", "dismiss", protocol.Op.window_switcher_dismiss }, .{ "running-apps", "show", protocol.Op.running_apps_show }, .{ "plugins", "refresh", protocol.Op.plugin_refresh }, .{ "plugins", "list", protocol.Op.plugin_list }, .{ "plugins", "inspect", protocol.Op.plugin_inspect }, .{ "plugins", "enable", protocol.Op.plugin_enable }, .{ "plugins", "disable", protocol.Op.plugin_disable }, .{ "plugins", "reload", protocol.Op.plugin_reload }, .{ "wm", "action", protocol.Op.wm_action }, .{ "apps", "launch", protocol.Op.apps_launch }, .{ "dock", "show", protocol.Op.dock_show }, .{ "dock", "hide", protocol.Op.dock_hide }, .{ "dock", "pin", protocol.Op.dock_pin }, .{ "dock", "unpin", protocol.Op.dock_unpin }, .{ "clipboard", "status", protocol.Op.clipboard_status }, .{ "clipboard", "show", protocol.Op.clipboard_show }, .{ "clipboard", "toggle", protocol.Op.clipboard_toggle }, .{ "clipboard", "clear", protocol.Op.clipboard_clear }, .{ "clipboard", "delete", protocol.Op.clipboard_delete }, .{ "clipboard", "select", protocol.Op.clipboard_select }, .{ "emoji", "show", protocol.Op.emoji_show }, .{ "emoji", "toggle", protocol.Op.emoji_toggle }, .{ "capture", "status", protocol.Op.capture_status }, .{ "capture", "show", protocol.Op.capture_show }, .{ "capture", "output", protocol.Op.capture_output }, .{ "capture", "region", protocol.Op.capture_region }, .{ "capture", "window", protocol.Op.capture_window }, .{ "capture", "windows", protocol.Op.capture_windows }, .{ "capture", "copy", protocol.Op.capture_copy }, .{ "capture", "save", protocol.Op.capture_save }, .{ "capture", "cancel", protocol.Op.capture_cancel }, .{ "lifecycle", "status", protocol.Op.lifecycle_status }, .{ "lifecycle", "action", protocol.Op.lifecycle_action }, .{ "aqueous", "reload", protocol.Op.aqueous_reload }, .{ "aqueous", "keep", protocol.Op.aqueous_keep }, .{ "aqueous", "revert", protocol.Op.aqueous_revert }, .{ "aqueous", "rebase", protocol.Op.aqueous_rebase }, .{ "aqueous", "resolve", protocol.Op.aqueous_resolve }, .{ "aqueous", "record", protocol.Op.aqueous_record }, .{ "aqueous", "show", protocol.Op.aqueous_show }, .{ "aqueous", "status", protocol.Op.aqueous_status }, .{ "aqueous", "refresh", protocol.Op.aqueous_refresh }, .{ "aqueous", "draft", protocol.Op.aqueous_draft }, .{ "aqueous", "validate", protocol.Op.aqueous_validate }, .{ "aqueous", "apply", protocol.Op.aqueous_apply }, .{ "aqueous", "discard", protocol.Op.aqueous_discard }, .{ "settings", "show", protocol.Op.settings_show }, .{ "preferences", "status", protocol.Op.preferences_status }, .{ "preferences", "apply", protocol.Op.preferences_apply }, .{ "preferences", "reload", protocol.Op.preferences_reload }, .{ "session", "status", protocol.Op.session_status }, .{ "session", "action", protocol.Op.session_action }, .{ "notifications", "toggle", protocol.Op.notifications_toggle }, .{ "media", "toggle", protocol.Op.media_toggle }, .{ "tray", "toggle", protocol.Op.tray_toggle }, .{ "connectivity", "status", protocol.Op.connectivity_status }, .{ "connectivity", "action", protocol.Op.connectivity_action }, .{ "kdeconnect", "status", protocol.Op.kdeconnect_status }, .{ "kdeconnect", "action", protocol.Op.kdeconnect_action }, .{ "services", "status", protocol.Op.services_status }, .{ "audio", "set", protocol.Op.audio_set }, .{ "brightness", "set", protocol.Op.brightness_set }, .{ "brightness", "adjust", protocol.Op.brightness_set }, .{ "profile", "set", protocol.Op.profile_set }, .{ "popup", "show", protocol.Op.popup_show }, .{ "popup", "hide", protocol.Op.popup_hide }, .{ "popup", "toggle", protocol.Op.popup_toggle }, .{ "bar", "set", protocol.Op.bar_set }, .{ "frame", "set", protocol.Op.frame_set }, .{ "osd", "show", protocol.Op.osd_show }, .{ "osk", "show", protocol.Op.osk_show }, .{ "osk", "hide", protocol.Op.osk_hide }, .{ "osk", "toggle", protocol.Op.osk_toggle }, .{ "launcher", "show", protocol.Op.launcher_show }, .{ "launcher", "hide", protocol.Op.launcher_hide }, .{ "launcher", "toggle", protocol.Op.launcher_toggle }, .{ "control-center", "show", protocol.Op.control_show }, .{ "control-center", "toggle", protocol.Op.control_toggle }, .{ "calendar", "toggle", protocol.Op.calendar_toggle }, .{ "bar", "groups", protocol.Op.bar_groups }, .{ "layout", "get", protocol.Op.layout_get }, .{ "layout", "set", protocol.Op.layout_set }, .{ "overview", "toggle", protocol.Op.overview_toggle } };
        inline for (pairs) |p| if (std.mem.eql(u8, args[0], p[0]) and std.mem.eql(u8, args[1], p[1])) break :blk p[2];
        return error.Usage;
    };
    var r: protocol.Request = .{ .op = op };
    if (op == .night_light_action) r.text = args[1];
    if (std.mem.eql(u8, args[0], "lock")) r.text = "lock";
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) return error.Usage;
        const flag = args[index];
        const value = args[index + 1];
        if (std.mem.eql(u8, flag, "--command") and r.command == null) {
            r.command = std.meta.stringToEnum(protocol.SessionAction, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--notification") and r.notification == null) {
            r.notification = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--position") and r.position == null) {
            r.position = std.fmt.parseInt(i64, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--menu-id") and r.menu_id == null) {
            r.menu_id = std.fmt.parseInt(i32, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--revision") and r.revision == null) {
            r.revision = std.fmt.parseInt(u64, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--service") and r.service == null) {
            r.service = std.meta.stringToEnum(protocol.ConnectivityService, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--action") and r.action == null) {
            r.action = std.meta.stringToEnum(protocol.ConnectivityAction, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--path") and r.path == null) {
            r.path = value;
        } else if (std.mem.eql(u8, flag, "--kde-action") and r.kde_action == null) {
            r.kde_action = std.meta.stringToEnum(protocol.KdeConnectAction, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--device-id") and r.kde_device == null) {
            r.kde_device = value;
        } else if (std.mem.eql(u8, flag, "--serial") and r.kde_serial == null) {
            r.kde_serial = std.fmt.parseInt(u64, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--output") and r.output == null) {
            r.output = value;
        } else if (std.mem.eql(u8, flag, "--page") and r.page == null) {
            r.page = protocol.settings_navigation.parse(value) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--section") and r.section == null) {
            r.section = value;
        } else if (std.mem.eql(u8, flag, "--edge") and r.edge == null) {
            r.edge = std.meta.stringToEnum(protocol.Edge, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--size") and r.size == null) {
            r.size = std.fmt.parseInt(u16, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--text") and r.text == null) {
            r.text = value;
        } else if (std.mem.eql(u8, flag, "--duration") and r.duration_ms == null) {
            r.duration_ms = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--left") and r.left == null) {
            r.left = value;
        } else if (std.mem.eql(u8, flag, "--center") and r.center == null) {
            r.center = value;
        } else if (std.mem.eql(u8, flag, "--right") and r.right == null) {
            r.right = value;
        } else if (std.mem.eql(u8, flag, "--layout") and r.layout == null) {
            r.layout = value;
        } else if (std.mem.eql(u8, flag, "--generation") and r.generation == null) {
            r.generation = std.fmt.parseInt(u64, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--device") and r.device == null) {
            r.device = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--kind") and r.kind == null) {
            r.kind = std.meta.stringToEnum(@import("../services/policy.zig").Kind, value) orelse return error.Usage;
        } else if (std.mem.eql(u8, flag, "--volume") and r.volume == null) {
            r.volume = std.fmt.parseInt(u8, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--mute") and r.mute == null) {
            r.mute = if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else return error.Usage;
        } else if (std.mem.eql(u8, flag, "--default") and r.make_default == null) {
            r.make_default = if (std.mem.eql(u8, value, "true")) true else return error.Usage;
        } else if (std.mem.eql(u8, flag, "--target") and r.target == null) {
            r.target = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--percent") and r.percent == null) {
            r.percent = std.fmt.parseInt(u8, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--delta") and r.delta == null) {
            r.delta = std.fmt.parseInt(i16, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "--profile") and r.profile == null) {
            r.profile = if (std.mem.eql(u8, value, "power-saver")) 0 else if (std.mem.eql(u8, value, "balanced")) 1 else if (std.mem.eql(u8, value, "performance")) 2 else return error.Usage;
        } else if (std.mem.eql(u8, flag, "--offset") and r.offset == null) {
            r.offset = std.fmt.parseInt(u16, value, 10) catch return error.Usage;
        } else return error.Usage;
    }
    // Reuse the wire schema for option applicability and value validation.
    r.session = "00000000000000000000000000000000";
    r.display = "/validation-only";
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const encoded = try std.json.Stringify.valueAlloc(arena.allocator(), r, .{ .emit_null_optional_fields = false });
    _ = protocol.parse(arena.allocator(), encoded) catch return error.Usage;
    r.session = "";
    r.display = "";
    return .{ .request = r };
}
pub const usage = @import("i18n").mark(
    \\Usage: pearlctl status | report | quit | lock
    \\       pearlctl assistant status|show|stop|clear|release|cancel
    \\       pearlctl semantic status|index|stop|delete
    \\       pearlctl night-light status|on|off|toggle|resume|retry
    \\       pearlctl clipboard status|show|toggle|clear
    \\       pearlctl clipboard select|delete --generation ENTRY_ID
    \\       pearlctl emoji show|toggle [--output ID]
    \\       pearlctl migrate dms --input SETTINGS [--session-file SESSION] [--base PEARL_JSON] [--bundle NEW_DIRECTORY]
    \\       pearlctl preferences apply --revision N --file PREFERENCES_JSON
    \\       pearlctl notes [--store DIR] list|new|open|board|export|import
    \\       pearlctl dock show|hide [--output ID]
    \\       pearlctl dock pin|unpin --text DESKTOP_ID [--output ID]
    \\       pearlctl capture status|show|cancel
    \\       pearlctl wm action --text ACTION_JSON
    \\       pearlctl apps launch --text browser|files|terminal|mail|editor|music|video
    \\       Launches the session's default application for the category.
    \\       pearlctl capture windows [--offset N]
    \\       pearlctl capture window --text TOPLEVEL_ID
    \\       pearlctl capture output [--output ID]
    \\       pearlctl capture region --text X,Y,WIDTH,HEIGHT [--output ID]
    \\       pearlctl capture copy --generation N
    \\       pearlctl capture save --generation N [--path /absolute/new.png]
    \\       pearlctl lifecycle status
    \\       pearlctl lifecycle action --text lock|suspend|hibernate|logout|cancel|inhibit|uninhibit
    \\       pearlctl lifecycle action --text confirm --generation N
    \\       pearlctl aqueous show [--section SECTION] (legacy --text SECTION accepted)
    \\       pearlctl aqueous status|refresh|validate|apply|discard|rebase|reload
    \\       pearlctl aqueous keep|revert
    \\       pearlctl aqueous record --text FIELD_ID
    \\       pearlctl aqueous draft --text JSON
    \\       pearlctl settings show [--page PAGE] [--section AQUEOUS_SECTION] [--output ID]
    \\       pearlctl settings show --page accessibility
    \\       Settings pages: overview, accessibility, appearance, network, bluetooth, sound, power,
    \\                       bar, notifications, defaults, session, aqueous, advanced
    \\       Aqueous sections: appearance, layouts, input, keybinds, rules, displays
    \\                       (advanced opens the shared Advanced page)
    \\       Repeated settings launches activate the window; they never toggle it closed.
    \\       pearlctl plugins refresh
    \\       pearlctl plugins list [--offset N]
    \\       pearlctl plugins inspect|reload --path ID
    \\       pearlctl plugins enable --path ID --text PACKAGE_SHA256 --revision N
    \\       pearlctl plugins disable --path ID --revision N
    \\       pearlctl preferences status|reload
    \\       pearlctl preferences apply --revision N --text JSON
    \\       pearlctl popup show|toggle [--output ID]
    \\       pearlctl popup hide
    \\       pearlctl bar set --output ID --edge top|right|bottom|left --size 32..160
    \\       pearlctl frame set --output ID --edge EDGE --size 0..160
    \\       pearlctl osd show --text TEXT [--output ID] [--duration 100..10000]
    \\       pearlctl osk show|hide|toggle [--output ID]
    \\
    \\       pearlctl launcher show|hide|toggle [--output ID]
    \\       pearlctl control-center show|toggle [--output ID] [--page PAGE]
    \\       PAGE: overview (default), sound, network, bluetooth, power
    \\       Opens the compact flyout. Toggle closes the same page or switches to another.
    \\       Status popup.page reports its route; invalid pages leave the flyout unchanged.
    \\       pearlctl window-switcher next|previous|dismiss [--output ID]
    \\         Cycle all workspaces/displays on updated Aqueous; output anchors the switcher.
    \\       pearlctl running-apps show [--output ID]
    \\       pearlctl desktop focus [--output ID]
    \\       pearlctl calendar toggle [--output ID]
    \\       pearlctl overview toggle [--output ID]
    \\       pearlctl layout get|set --output ID [--layout NAME]
    \\       pearlctl bar groups --output ID --left ITEMS --center ITEMS --right ITEMS
    \\       ITEMS: comma-separated launcher,workspaces,title,clock,keyboard,overview,control,audio,battery,network,bluetooth,notifications,media,tray,clipboard
    \\       Also clock:ID for instances defined in the output's effective bar.clocks preferences.
    \\
    \\       pearlctl notifications|media|tray toggle [--output ID]
    \\       pearlctl session status [--offset N]
    \\       pearlctl session action --command COMMAND [--generation N] [--notification ID]
    \\                               [--position MICROSECONDS] [--menu-id ID --revision N] [--text ACTION_KEY]
    \\       See docs/SESSION_SERVICES.md for commands and identity fields.
    \\
    \\       pearlctl connectivity status [--offset N]
    \\       pearlctl connectivity action --service network|bluetooth --action ACTION --generation N [--path PATH]
    \\       Bluetooth unit actions service_on|service_off|boot_on|boot_off take no --path;
    \\       their --generation is bluetooth.service.generation from connectivity status.
    \\       pearlctl kdeconnect status [--offset N]
    \\       pearlctl kdeconnect action --kde-action ACTION --generation N [--device-id ID] [--serial N]
    \\       Actions: pair, cancel_pair, accept_pair, reject_pair, unpair, connect, refresh, retry_conflict
    \\       Pairing decisions require --device-id and --serial from kdeconnect status.
    \\       pearlctl services status [--offset N]
    \\       pearlctl audio set --kind sink|source|playback|recording [--generation N --device ID]
    \\                          [--volume 0..100] [--mute true|false] [--default true] [--target ID]
    \\       pearlctl brightness set --percent 0..100 [--output NAME_OR_DEVICE_ID]
    \\       pearlctl brightness adjust --delta -100..100 [--output NAME_OR_DEVICE_ID]
    \\       pearlctl profile set --profile power-saver|balanced|performance
    \\
    \\       pearlctl report: write a bounded support report (environment, status,
    \\       recent journal lines) to ~/.local/state/pearl/report-*.log and print
    \\       its path. Contents and retention: docs/LOGGING.md.
    \\
    \\Uses the current AQUEOUS_SOCKET, WAYLAND_DISPLAY and XDG_RUNTIME_DIR.
    \\Output IDs come from `pearlctl status`. Replies are Pearl control v1 JSON.
    \\
    \\Any command also accepts --log-level error|warning|info|debug and
    \\--log-scopes LIST (all, or comma-separated scopes; ~scope excludes one).
    \\
);

test "CLI rejects unknown options, duplicate flags and inappropriate fields" {
    const t = std.testing;
    try t.expectError(error.Usage, parse(&.{ "status", "--output", "1" }));
    try t.expectError(error.Usage, parse(&.{ "popup", "hide", "--edge", "top" }));
    try t.expectError(error.Usage, parse(&.{ "popup", "show", "--output", "1", "--output", "2" }));
    try t.expectError(error.Usage, parse(&.{ "frame", "set", "--size", "8" }));
    const result = try parse(&.{ "osd", "show", "--text", "Sound muted", "--duration", "1200" });
    try t.expectEqual(protocol.Op.osd_show, result.request.op);
}

test "report is a bare command that takes no request fields" {
    const t = std.testing;
    try t.expectEqual(protocol.Op.report, (try parse(&.{"report"})).request.op);
    try t.expectError(error.Usage, parse(&.{ "report", "--output", "1" }));
    try t.expectError(error.Usage, parse(&.{"reports"}));
}

test "control-center defaults and explicit compact pages preserve strict CLI validation" {
    const t = std.testing;
    for ([_][]const u8{ "show", "toggle" }) |verb| {
        const legacy = (try parse(&.{ "control-center", verb })).request;
        try t.expect(legacy.page == null);
        try t.expectEqual(protocol.settings_navigation.Route.overview, legacy.compactPage());
        for (std.enums.values(protocol.settings_navigation.Route)) |page| {
            if (page.isCompact()) {
                const explicit = (try parse(&.{ "control-center", verb, "--page", page.id(), "--output", "output:1" })).request;
                try t.expectEqual(page, explicit.compactPage());
                try t.expectEqualStrings("output:1", explicit.output.?);
                try t.expectEqual(legacy.op, explicit.op);
            } else try t.expectError(error.Usage, parse(&.{ "control-center", verb, "--page", page.id() }));
        }
    }
    try t.expectError(error.Usage, parse(&.{ "control-center", "show", "--page", "accessibility" }));
    try t.expectError(error.Usage, parse(&.{ "control-center", "toggle", "--page", "accessibility" }));
    for ([_][]const u8{ "", "Sound", "unknown", "sound\x00" }) |page|
        try t.expectError(error.Usage, parse(&.{ "control-center", "show", "--page", page }));
    try t.expectError(error.Usage, parse(&.{ "control-center", "show", "--page" }));
    try t.expectError(error.Usage, parse(&.{ "control-center", "toggle", "--page", "sound", "--page", "network" }));
    try t.expectError(error.Usage, parse(&.{ "control-center", "show", "--page", "sound", "--output", "" }));
    for ([_][]const u8{ "popup", "launcher" }) |command|
        try t.expectError(error.Usage, parse(&.{ command, "show", "--page", "sound" }));
    try t.expectError(error.Usage, parse(&.{ "calendar", "toggle", "--page", "sound" }));
    try t.expectError(error.Usage, parse(&.{ "status", "--page", "overview" }));
}

test "desktop commands validate group ownership and native layout names" {
    const t = std.testing;
    const pane = try parse(&.{ "launcher", "toggle", "--output", "opaque-output" });
    try t.expectEqual(protocol.Op.launcher_toggle, pane.request.op);
    const layout = try parse(&.{ "layout", "set", "--output", "opaque-output", "--layout", "reverse-dwindle" });
    try t.expectEqual(protocol.Op.layout_set, layout.request.op);
    try t.expectError(error.Usage, parse(&.{ "layout", "set", "--output", "x", "--layout", "fake-layout" }));
    try t.expectError(error.Usage, parse(&.{ "layout", "get", "--output", "x", "--layout", "grid" }));
    try t.expectError(error.Usage, parse(&.{ "launcher", "hide", "--output", "x" }));
    try t.expectError(error.Usage, parse(&.{ "bar", "groups", "--output", "x", "--left", "launcher", "--center", "clock", "--right", "clock" }));
}

test "apps launch carries the default category to the session" {
    const t = std.testing;
    const r = try parse(&.{ "apps", "launch", "--text", "browser" });
    try t.expectEqual(protocol.Op.apps_launch, r.request.op);
    try t.expectEqualStrings("browser", r.request.text.?);
    try t.expectError(error.Usage, parse(&.{ "apps", "launch", "--output", "x" }));
}

test "service commands validate identity pairs, ranges and action fields" {
    const t = std.testing;
    const volume = try parse(&.{ "audio", "set", "--kind", "sink", "--volume", "42" });
    try t.expectEqual(@as(?u8, 42), volume.request.volume);
    try t.expectError(error.Usage, parse(&.{ "audio", "set", "--kind", "playback", "--volume", "42" }));
    try t.expectError(error.Usage, parse(&.{ "audio", "set", "--kind", "sink", "--device", "1", "--volume", "42" }));
    try t.expectError(error.Usage, parse(&.{ "audio", "set", "--kind", "sink", "--volume", "101" }));
    try t.expectError(error.Usage, parse(&.{ "audio", "set", "--kind", "sink", "--target", "4" }));
    try t.expectError(error.Usage, parse(&.{ "brightness", "set", "--percent", "101" }));
    try t.expectError(error.Usage, parse(&.{ "profile", "set", "--profile", "turbo" }));
    try t.expectError(error.Usage, parse(&.{ "services", "status", "--offset", "129" }));
    try t.expectError(error.Usage, parse(&.{ "services", "status", "--volume", "1" }));
}

test "kdeconnect commands validate action, device and serial fields" {
    const t = std.testing;
    const status = try parse(&.{ "kdeconnect", "status", "--offset", "2" });
    try t.expectEqual(protocol.Op.kdeconnect_status, status.request.op);
    try t.expectEqual(@as(?u16, 2), status.request.offset);
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    const pair = try parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--device-id", id, "--generation", "3" });
    try t.expectEqual(protocol.Op.kdeconnect_action, pair.request.op);
    try t.expectEqual(protocol.KdeConnectAction.pair, pair.request.kde_action.?);
    try t.expectEqualStrings(id, pair.request.kde_device.?);
    const accept = try parse(&.{ "kdeconnect", "action", "--kde-action", "accept_pair", "--device-id", id, "--serial", "7", "--generation", "3" });
    try t.expectEqual(@as(?u64, 7), accept.request.kde_serial);
    const retry = try parse(&.{ "kdeconnect", "action", "--kde-action", "retry_conflict", "--generation", "3" });
    try t.expect(retry.request.kde_device == null);
    const connect = try parse(&.{ "kdeconnect", "action", "--kde-action", "connect", "--device-id", id, "--generation", "3" });
    try t.expectEqual(protocol.KdeConnectAction.connect, connect.request.kde_action.?);
    const unpair = try parse(&.{ "kdeconnect", "action", "--kde-action", "unpair", "--device-id", id, "--generation", "3" });
    try t.expectEqual(protocol.KdeConnectAction.unpair, unpair.request.kde_action.?);
    const refresh = try parse(&.{ "kdeconnect", "action", "--kde-action", "refresh", "--generation", "3" });
    try t.expect(refresh.request.kde_device == null);
    const refresh_device = try parse(&.{ "kdeconnect", "action", "--kde-action", "refresh", "--device-id", id, "--generation", "3" });
    try t.expectEqualStrings(id, refresh_device.request.kde_device.?);
    const cancel = try parse(&.{ "kdeconnect", "action", "--kde-action", "cancel_pair", "--device-id", id, "--serial", "9", "--generation", "3" });
    try t.expectEqual(protocol.KdeConnectAction.cancel_pair, cancel.request.kde_action.?);
    try t.expectEqual(@as(?u64, 9), cancel.request.kde_serial);
    const reject = try parse(&.{ "kdeconnect", "action", "--kde-action", "reject_pair", "--device-id", id, "--serial", "9", "--generation", "3" });
    try t.expectEqual(protocol.KdeConnectAction.reject_pair, reject.request.kde_action.?);
    const status32 = try parse(&.{ "kdeconnect", "status", "--offset", "32" });
    try t.expectEqual(@as(?u16, 32), status32.request.offset);
    const id38 = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKL";
    const pair38 = try parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--device-id", id38, "--generation", "3" });
    try t.expectEqualStrings(id38, pair38.request.kde_device.?);
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--device-id", id, "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--device-id", id }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--device-id", id, "--serial", "4", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "connect", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "unpair", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "refresh", "--serial", "4", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "retry_conflict", "--serial", "4", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "accept_pair", "--device-id", id, "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "accept_pair", "--device-id", id, "--serial", "0", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "cancel_pair", "--device-id", id, "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "reject_pair", "--device-id", id, "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "retry_conflict", "--device-id", id, "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--device-id", "short", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "pair", "--device-id", "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLM", "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "action", "--kde-action", "bogus", "--device-id", id, "--generation", "3" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "status", "--offset", "33" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "status", "--offset", "-1" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "status", "--kde-action", "pair" }));
    try t.expectError(error.Usage, parse(&.{ "kdeconnect", "status", "--device-id", id }));
}

test "connectivity actions validate service, generation, object path and forbid secret arguments" {
    const t = std.testing;
    const r = try parse(&.{ "connectivity", "action", "--service", "network", "--action", "connect", "--generation", "9", "--path", "/org/freedesktop/NetworkManager/AccessPoint/1" });
    try t.expectEqual(protocol.Op.connectivity_action, r.request.op);
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "network", "--action", "pair", "--generation", "9", "--path", "/x" }));
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "bluetooth", "--action", "pair", "--path", "/x" }));
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "bluetooth", "--action", "pair", "--generation", "9", "--path", "/x/../y" }));
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "bluetooth", "--action", "cancel", "--generation", "9", "--path", "/x" }));
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "bluetooth", "--action", "service_on", "--generation", "9", "--path", "/x" }));
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "network", "--action", "service_on", "--generation", "9" }));
    try t.expectError(error.Usage, parse(&.{ "connectivity", "action", "--service", "bluetooth", "--action", "boot_off" }));
    for ([_][]const u8{ "service_on", "service_off", "boot_on", "boot_off" }) |action| {
        const unit = try parse(&.{ "connectivity", "action", "--service", "bluetooth", "--action", action, "--generation", "9" });
        try t.expectEqual(protocol.Op.connectivity_action, unit.request.op);
        try t.expect(unit.request.path == null);
    }
    try t.expectError(error.Usage, parse(&.{ "connectivity", "status", "--password", "must-not-accept" }));
}

test "session controls bind generations and reject missing or unrelated action fields" {
    const t = std.testing;
    _ = try parse(&.{ "session", "action", "--command", "dnd_on" });
    _ = try parse(&.{ "session", "action", "--command", "seek", "--generation", "1", "--position", "50" });
    try t.expectError(error.Usage, parse(&.{ "session", "action", "--command", "seek", "--generation", "1" }));
    try t.expectError(error.Usage, parse(&.{ "session", "action", "--command", "seek", "--generation", "1", "--position", "-1" }));
    try t.expectError(error.Usage, parse(&.{ "session", "action", "--command", "tray_click", "--generation", "1", "--menu-id", "2" }));
    try t.expectError(error.Usage, parse(&.{ "session", "action", "--command", "invoke", "--notification", "1" }));
    try t.expectError(error.Usage, parse(&.{ "session", "action", "--command", "dnd_on", "--generation", "1" }));
}

test "clipboard and capture commands validate identities, paths and region bounds" {
    const t = std.testing;
    _ = try parse(&.{ "clipboard", "select", "--generation", "42" });
    _ = try parse(&.{ "capture", "region", "--output", "1", "--text", "5,7,101,99" });
    _ = try parse(&.{ "capture", "save", "--generation", "1", "--path", "/tmp/private.png" });
    try t.expectEqual(protocol.Op.clipboard_toggle, (try parse(&.{ "clipboard", "toggle" })).request.op);
    try t.expectEqualStrings("opaque-output", (try parse(&.{ "clipboard", "toggle", "--output", "opaque-output" })).request.output.?);
    try t.expectError(error.Usage, parse(&.{ "clipboard", "toggle", "--text", "x" }));
    try t.expectError(error.Usage, parse(&.{ "clipboard", "toggle", "--generation", "1" }));
    try t.expectError(error.Usage, parse(&.{ "clipboard", "select" }));
    try t.expectError(error.Usage, parse(&.{ "clipboard", "delete", "--generation", "0" }));
    try t.expectError(error.Usage, parse(&.{ "capture", "region", "--text", "-1,0,1,1" }));
    try t.expectError(error.Usage, parse(&.{ "capture", "save", "--generation", "1", "--path", "relative.png" }));
    try t.expectError(error.Usage, parse(&.{ "capture", "copy", "--generation", "1", "--path", "/tmp/private.png" }));
    try t.expectError(error.Usage, parse(&.{ "clipboard", "status", "--text", "secret" }));
    try t.expectError(error.Usage, parse(&.{ "capture", "output", "--text", "1,2,3,4" }));
}

test "emoji commands open the picker and reject unrelated flags" {
    const t = std.testing;
    try t.expectEqual(protocol.Op.emoji_show, (try parse(&.{ "emoji", "show" })).request.op);
    try t.expectEqual(protocol.Op.emoji_toggle, (try parse(&.{ "emoji", "toggle" })).request.op);
    try t.expectEqualStrings("opaque-output", (try parse(&.{ "emoji", "toggle", "--output", "opaque-output" })).request.output.?);
    try t.expectError(error.Usage, parse(&.{ "emoji", "toggle", "--text", "x" }));
    try t.expectError(error.Usage, parse(&.{ "emoji", "toggle", "--generation", "1" }));
    try t.expectError(error.Usage, parse(&.{ "emoji", "select" }));
}

test "standalone settings destinations and Aqueous compatibility validate before launch" {
    const t = std.testing;
    try t.expectEqual(protocol.settings_navigation.Route.overview, (try parse(&.{ "settings", "show" })).request.settingsTarget().page);
    try t.expectEqual(protocol.settings_navigation.Route.accessibility, (try parse(&.{ "settings", "show", "--page", "accessibility" })).request.settingsTarget().page);
    try t.expect(std.mem.indexOf(u8, usage, "pearlctl settings show --page accessibility") != null);
    for (std.enums.values(protocol.settings_navigation.Route)) |page| {
        const request = (try parse(&.{ "settings", "show", "--page", page.id() })).request;
        try t.expectEqual(page, request.settingsTarget().page);
    }
    for ([_][]const u8{ "--text", "--section" }) |flag| {
        const target = (try parse(&.{ "aqueous", "show", flag, "displays" })).request.settingsTarget();
        try t.expectEqual(protocol.settings_navigation.Route.aqueous, target.page);
        try t.expectEqualStrings("displays", target.section.?);
    }
    try t.expectEqualStrings("keybinds", (try parse(&.{ "settings", "show", "--page", "aqueous", "--section", "keybinds" })).request.settingsTarget().section.?);
    for ([_][]const []const u8{
        &.{ "settings", "show", "--page", "bogus" },
        &.{ "settings", "show", "--section", "displays" },
        &.{ "settings", "show", "--page", "sound", "--section", "displays" },
        &.{ "aqueous", "show", "--text", "unknown" },
        &.{ "aqueous", "show", "--text", "input", "--section", "input" },
        &.{ "aqueous", "show", "--page", "appearance" },
        &.{ "settings", "show", "--page", "sound", "--page", "power" },
    }) |invalid| try t.expectError(error.Usage, parse(invalid));
}

test "running applications keyboard entry accepts only output selection" {
    const t = std.testing;
    const request = try parse(&.{ "running-apps", "show", "--output", "opaque-output" });
    try t.expectEqual(protocol.Op.running_apps_show, request.request.op);
    try t.expectEqualStrings("opaque-output", request.request.output.?);
    try t.expectError(error.Usage, parse(&.{ "running-apps", "show", "--page", "sound" }));
}

test "desktop focus accepts only an optional output" {
    const request = try parse(&.{ "desktop", "focus", "--output", "opaque-output" });
    try std.testing.expectEqual(protocol.Op.desktop_focus, request.request.op);
    try std.testing.expectError(error.Usage, parse(&.{ "desktop", "focus", "--page", "sound" }));
}

test "assistant controls do not accept prompts or extra flags" {
    try std.testing.expectEqual(protocol.Op.assistant_show, (try parse(&.{ "assistant", "show" })).request.op);
    try std.testing.expectEqual(protocol.Op.assistant_status, (try parse(&.{ "assistant", "status" })).request.op);
    try std.testing.expectError(error.Usage, parse(&.{ "assistant", "show", "--text", "private question" }));
}

test "semantic controls are bounded and carry no query text" {
    try std.testing.expectEqual(protocol.Op.semantic_status, (try parse(&.{ "semantic", "status" })).request.op);
    try std.testing.expectEqual(protocol.Op.semantic_index, (try parse(&.{ "semantic", "index" })).request.op);
    try std.testing.expectEqual(protocol.Op.semantic_stop, (try parse(&.{ "semantic", "stop" })).request.op);
    try std.testing.expectEqual(protocol.Op.semantic_delete, (try parse(&.{ "semantic", "delete" })).request.op);
    try std.testing.expectError(error.Usage, parse(&.{ "semantic", "index", "--text", "private query" }));
    try std.testing.expectError(error.Usage, parse(&.{ "semantic", "search" }));
}
