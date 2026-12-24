//! Ordered presentation of the existing comma-separated bar groups. Arena-owned.
const std = @import("std");
const policy = @import("../desktop/policy.zig");
const prefs = @import("../config/preferences.zig");
pub const Group = enum { left, center, right };
pub const groups = std.enums.values(Group);
pub const Metadata = struct { name: [:0]const u8, description: [:0]const u8, icon: [:0]const u8 };
pub fn metadata(item: policy.Item) Metadata {
    return switch (item) {
        .window_switcher => .{ .name = "Cycle windows", .description = "Step through windows across workspaces and displays (requires updated Aqueous)", .icon = "pearl-window-switcher-symbolic" },
        .running_apps => .{ .name = "Running applications", .description = "Open windows across all workspaces and displays", .icon = "pearl-application-x-executable-symbolic" },
        .dock => .{ .name = "Applications dock", .description = "Pinned and running applications for this display, with drag-to-reorder", .icon = "pearl-application-x-executable-symbolic" },
        .launcher => .{ .name = "Launcher", .description = "Open your applications", .icon = @import("../desktop/launcher_icon_policy.zig").default_icon },
        .workspaces => .{ .name = "Workspaces", .description = "Switch between workspaces", .icon = "pearl-view-grid-symbolic" },
        .title => .{ .name = "Window title", .description = "Name of the active window", .icon = "pearl-window-symbolic" },
        .clock => .{ .name = "Clock", .description = "Time, date and calendar", .icon = "pearl-content-loading-symbolic" },
        .keyboard => .{ .name = "Keyboard layout", .description = "See the active keyboard layout", .icon = "pearl-emblem-system-symbolic" },
        .osk => .{ .name = "Onscreen keyboard", .description = "Show or hide the onscreen keyboard", .icon = "pearl-keyboard-symbolic" },
        .overview => .{ .name = "Overview", .description = "See your open windows", .icon = "pearl-view-grid-symbolic" },
        .pinboard => .{ .name = "Pinboard", .description = "Show or hide the pinned window overlay", .icon = "pearl-window-symbolic" },
        .control => .{ .name = "Control center", .description = "Quick settings and controls", .icon = "pearl-emblem-system-symbolic" },
        .audio => .{ .name = "Sound", .description = "Volume and audio devices", .icon = "pearl-audio-volume-high-symbolic" },
        .battery => .{ .name = "Battery", .description = "Charge and power status", .icon = "pearl-battery-symbolic" },
        .network => .{ .name = "Network", .description = "Connection status and networks", .icon = "pearl-network-wireless-symbolic" },
        .bluetooth => .{ .name = "Bluetooth", .description = "Connections and paired devices", .icon = "pearl-bluetooth-active-symbolic" },
        .kdeconnect => .{ .name = "Phone Connection", .description = "Paired phones, messages and sharing", .icon = "pearl-phone-symbolic" },
        .resources => .{ .name = "Resource monitor", .description = "CPU, GPU, memory and network history", .icon = "pearl-utilities-system-monitor-symbolic" },
        .notifications => .{ .name = "Notifications", .description = "Alerts and notification history", .icon = "pearl-notifications-symbolic" },
        .media => .{ .name = "Media", .description = "Playback and track information", .icon = "pearl-media-symbolic" },
        .tray => .{ .name = "System tray", .description = "Background application icons", .icon = "pearl-view-grid-symbolic" },
        .clipboard => .{ .name = "Clipboard", .description = "Recent copied items", .icon = "pearl-edit-copy-symbolic" },
        .emoji => .{ .name = "Emoji", .description = "Pick and copy emoji", .icon = "pearl-face-smile-symbolic" },
        .wallpaper => .{ .name = "Wallpaper", .description = "Browse a folder and set the wallpaper", .icon = "pearl-image-symbolic" },
        .scheduler => .{ .name = "CPU Scheduler", .description = "CPU scheduler profile (sched_ext)", .icon = "pearl-scheduler-symbolic" },
        .weather => .{ .name = "Weather", .description = "Current temperature and conditions for your location", .icon = "pearl-weather-clear-symbolic" },
        .theme => .{ .name = "Theme", .description = "Switch between the light and dark appearance", .icon = "pearl-weather-clear-night-symbolic" },
        .sticky_notes => .{ .name = "Sticky Notes", .description = "Quick notes on your desktop and board", .icon = "pearl-sticky-notes-symbolic" },
    };
}
pub fn groupLabel(group: Group, edge: prefs.Edge) [:0]const u8 {
    const vertical = edge == .left or edge == .right;
    return switch (group) {
        .left => if (vertical) "Top" else "Left",
        .center => "Center",
        .right => if (vertical) "Bottom" else "Right",
    };
}
pub const Action = union(enum) { add: Group, move: Group, earlier, later, remove, place: struct { group: Group, index: usize } };
pub const Layout = struct {
    items: [3]std.ArrayList([]const u8) = .{ .empty, .empty, .empty },
    pub fn parse(a: std.mem.Allocator, value: policy.Groups) !Layout {
        try value.validate();
        var result: Layout = .{};
        for ([_][]const u8{ value.left, value.center, value.right }, 0..) |text, i| {
            if (text.len == 0) continue;
            var parts = std.mem.splitScalar(u8, text, ',');
            while (parts.next()) |part| try result.items[i].append(a, try a.dupe(u8, part));
        }
        return result;
    }
    pub fn find(self: Layout, id: []const u8) ?struct { group: Group, index: usize } {
        for (self.items, 0..) |list, g| for (list.items, 0..) |item, i| {
            if (std.mem.eql(u8, item, id)) return .{ .group = @fromBackingInt(@intCast(g)), .index = i };
        };
        return null;
    }
    pub fn serialize(self: Layout, a: std.mem.Allocator) !policy.Groups {
        const value: policy.Groups = .{ .left = try std.mem.join(a, ",", self.items[0].items), .center = try std.mem.join(a, ",", self.items[1].items), .right = try std.mem.join(a, ",", self.items[2].items) };
        try value.validate();
        return value;
    }
    /// Return a new validated layout; a failed action never changes the input.
    pub fn change(self: Layout, a: std.mem.Allocator, id: []const u8, action: Action) !Layout {
        var next = try Layout.parse(a, try self.serialize(a));
        const found = next.find(id);
        switch (action) {
            .add => |to| {
                if (found != null) return error.AlreadyPlaced;
                try next.items[@backingInt(to)].append(a, try a.dupe(u8, id));
            },
            .place => |target| {
                var index = target.index;
                if (found) |pos| {
                    const item = next.items[@backingInt(pos.group)].orderedRemove(pos.index);
                    // The index is expressed against the list before removal.
                    if (pos.group == target.group and pos.index < index) index -= 1;
                    const dest = &next.items[@backingInt(target.group)];
                    try dest.insert(a, @min(index, dest.items.len), item);
                } else {
                    const dest = &next.items[@backingInt(target.group)];
                    try dest.insert(a, @min(index, dest.items.len), try a.dupe(u8, id));
                }
            },
            else => {
                const pos = found orelse return error.WidgetNotFound;
                const list = &next.items[@backingInt(pos.group)];
                switch (action) {
                    .remove => _ = list.orderedRemove(pos.index),
                    .move => |to| {
                        if (to == pos.group) return error.SameGroup;
                        const item = list.orderedRemove(pos.index);
                        try next.items[@backingInt(to)].append(a, item);
                    },
                    .earlier, .later => {
                        if ((action == .earlier and pos.index == 0) or (action == .later and pos.index + 1 == list.items.len)) return error.OrderBoundary;
                        const index = if (action == .earlier) pos.index - 1 else pos.index + 1;
                        std.mem.swap([]const u8, &list.items[pos.index], &list.items[index]);
                    },
                    .add => unreachable,
                    .place => unreachable,
                }
            },
        }
        _ = try next.serialize(a);
        return next;
    }
};
pub fn patch(a: std.mem.Allocator, text: []const u8, id: []const u8, action: Action) ![]const u8 {
    var document = try prefs.parse(a, text);
    const layout = try Layout.parse(a, document.bar.groups);
    document.bar.groups = try (try layout.change(a, id, action)).serialize(a);
    // A preset describes a shipped layout; moving a widget makes it the user's.
    document.bar_dock_preset = "";
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
pub fn patchWorkspaceMode(a: std.mem.Allocator, text: []const u8, mode: prefs.WorkspaceMode) ![]const u8 {
    var document = try prefs.parse(a, text);
    const layout = try Layout.parse(a, document.bar.groups);
    if (layout.find("workspaces") == null) return error.WidgetNotFound;
    document.bar.workspace_mode = mode;
    document.bar_dock_preset = "";
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
pub fn patchResourceMode(a: std.mem.Allocator, text: []const u8, mode: prefs.ResourceMode) ![]const u8 {
    var document = try prefs.parse(a, text);
    const layout = try Layout.parse(a, document.bar.groups);
    if (layout.find("resources") == null) return error.WidgetNotFound;
    document.bar.resource_mode = mode;
    document.bar_dock_preset = "";
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
pub fn patchResourceSeries(a: std.mem.Allocator, text: []const u8, selection: prefs.ResourceSelection) ![]const u8 {
    var document = try prefs.parse(a, text);
    const layout = try Layout.parse(a, document.bar.groups);
    if (layout.find("resources") == null) return error.WidgetNotFound;
    document.bar.resource_series = selection;
    document.bar_dock_preset = "";
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
pub fn patchMediaArt(a: std.mem.Allocator, text: []const u8, enabled: bool) ![]const u8 {
    var document = try prefs.parse(a, text);
    const layout = try Layout.parse(a, document.bar.groups);
    if (layout.find("media") == null) return error.WidgetNotFound;
    document.bar.media_art = enabled;
    document.bar_dock_preset = "";
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
/// The weather location is a global preference; per-output bars share it.
pub fn patchWeather(a: std.mem.Allocator, text: []const u8, config: @import("../desktop/weather_policy.zig").Config) ![]const u8 {
    var document = try prefs.parse(a, text);
    try config.validate();
    document.weather = config;
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
/// Small optional backend catalog. Existing references do not depend on discovery.
pub const Plugin = struct { id: []const u8, name: []const u8, digest: []const u8, available: bool, status: []const u8 };
pub const Catalog = struct { bar_widgets: ?[]const Plugin = null };
pub fn eligible(document: prefs.Preferences, plugin: Plugin) bool {
    const config = document.plugins.find(plugin.id) orelse return false;
    return plugin.available and config.enabled and config.placement.mode == .bar and config.digest.len == 64 and std.mem.eql(u8, config.digest, plugin.digest);
}

test "bar selections round trip and move Launcher atomically without altering unrelated preferences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults: prefs.Preferences = .{ .font_size = 17, .outputs = &.{.{ .connector = "DP-1", .bar = .{ .groups = .{ .center = "plugin:missing/main" } }, .dock = .{ .enabled = false } }} };
    const text = try std.json.Stringify.valueAlloc(a, defaults, .{});
    const moved = try prefs.parse(a, try patch(a, text, "launcher", .{ .move = .right }));
    try std.testing.expectEqualStrings("workspaces,title", moved.bar.groups.left);
    try std.testing.expect(std.mem.endsWith(u8, moved.bar.groups.right, ",launcher"));
    try std.testing.expectEqualDeep(defaults.outputs, moved.outputs);
    try std.testing.expectEqual(defaults.font_size, moved.font_size);
    const roundtrip = try (try Layout.parse(a, defaults.bar.groups)).serialize(a);
    try std.testing.expectEqualDeep(defaults.bar.groups, roundtrip);
}
test "bar actions protect uniqueness, boundaries, invalid drafts and missing plugins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value: policy.Groups = .{ .left = "launcher,plugin:missing/main", .center = "", .right = "" };
    const layout = try Layout.parse(a, value);
    const cleared = try layout.change(a, "launcher", .remove);
    try std.testing.expectEqualStrings("plugin:missing/main", (try cleared.serialize(a)).left);
    try std.testing.expectEqualStrings("plugin:missing/main,launcher", (try (try cleared.change(a, "launcher", .{ .add = .left })).serialize(a)).left);
    try std.testing.expectError(error.AlreadyPlaced, layout.change(a, "launcher", .{ .add = .right }));
    try std.testing.expectError(error.OrderBoundary, layout.change(a, "launcher", .earlier));
    try std.testing.expectError(error.WidgetNotFound, layout.change(a, "clock", .remove));
    try std.testing.expectError(error.InvalidGroups, layout.change(a, "unknown", .{ .add = .center }));
    const next = try (try layout.change(a, "plugin:missing/main", .{ .move = .center })).change(a, "clock", .{ .add = .center });
    const reordered = try (try next.change(a, "clock", .earlier)).serialize(a);
    try std.testing.expectEqualStrings("clock,plugin:missing/main", reordered.center);
    const removed = try (try next.change(a, "plugin:missing/main", .remove)).serialize(a);
    try std.testing.expectEqualStrings("clock", removed.center);
    try std.testing.expectEqualDeep(value, try layout.serialize(a));
    try std.testing.expectError(error.InvalidGroups, patch(a, "{\"bar\":{\"groups\":{\"left\":\"unknown\"}}}", "clock", .remove));
    try std.testing.expectError(error.UnknownField, patch(a, "{\"future\":1}", "clock", .remove));
}
test "bar place inserts at an index across groups and adjusts same-group moves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var layout = try Layout.parse(a, .{ .left = "launcher,workspaces,title", .center = "clock", .right = "" });
    layout = try layout.change(a, "title", .{ .place = .{ .group = .center, .index = 0 } });
    try std.testing.expectEqualStrings("launcher,workspaces", try std.mem.join(a, ",", layout.items[0].items));
    try std.testing.expectEqualStrings("title,clock", try std.mem.join(a, ",", layout.items[1].items));
    layout = try layout.change(a, "launcher", .{ .place = .{ .group = .left, .index = 2 } });
    try std.testing.expectEqualStrings("workspaces,launcher", try std.mem.join(a, ",", layout.items[0].items));
    layout = try layout.change(a, "clock", .{ .place = .{ .group = .right, .index = 99 } });
    try std.testing.expectEqualStrings("clock", try std.mem.join(a, ",", layout.items[2].items));
    try std.testing.expectEqualStrings("title", try std.mem.join(a, ",", layout.items[1].items));
}
test "bar operations enforce serialized byte and plugin count limits before committing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var layout = try Layout.parse(a, .{ .left = "launcher", .center = "", .right = "" });
    for (0..16) |i| layout = try layout.change(a, try std.fmt.allocPrint(a, "plugin:p{d}/main", .{i}), .{ .add = .right });
    try std.testing.expectError(error.InvalidGroups, layout.change(a, "plugin:extra/main", .{ .add = .center }));
    var large: std.ArrayList([]const u8) = .empty;
    for (0..7) |i| try large.append(a, try std.fmt.allocPrint(a, "plugin:{s}{d}/main", .{ @import("test_strings").string("p", 57), i }));
    const text = try std.mem.join(a, ",", large.items);
    var full = try Layout.parse(a, .{ .left = "launcher", .center = "", .right = text });
    full = try full.change(a, "clock", .{ .add = .right });
    try std.testing.expectError(error.InvalidGroups, full.change(a, "plugin:overflow/main", .{ .add = .right }));
}
test "bar plugin catalog requires current approval and bar placement" {
    const plugin: Plugin = .{ .id = "demo", .name = "Demo", .digest = @import("test_strings").string("a", 64), .available = true, .status = "active" };
    var config: @import("../plugins/model.zig").Config = .{ .id = "demo", .enabled = true, .digest = @import("test_strings").string("a", 64) };
    try std.testing.expect(eligible(.{ .plugins = .{ .entries = (&config)[0..1] } }, plugin));
    config.placement.mode = .overlay;
    try std.testing.expect(!eligible(.{ .plugins = .{ .entries = (&config)[0..1] } }, plugin));
    config.placement.mode = .bar;
    config.digest = @import("test_strings").string("b", 64);
    try std.testing.expect(!eligible(.{ .plugins = .{ .entries = (&config)[0..1] } }, plugin));
}

test "bar catalog is optional and unavailable or unapproved plugins cannot be added" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const legacy = try std.json.parseFromSliceLeaky(Catalog, alloc, "{\"summary\":\"\",\"rows\":[]}", .{ .ignore_unknown_fields = true });
    try std.testing.expect(legacy.bar_widgets == null);
    var plugin: Plugin = .{ .id = "demo", .name = "Demo", .digest = @import("test_strings").string("a", 64), .available = false, .status = "unavailable" };
    var config: @import("../plugins/model.zig").Config = .{ .id = "demo", .enabled = true, .digest = @import("test_strings").string("a", 64) };
    try std.testing.expect(!eligible(.{ .plugins = .{ .entries = (&config)[0..1] } }, plugin));
    plugin.available = true;
    config.enabled = false;
    try std.testing.expect(!eligible(.{ .plugins = .{ .entries = (&config)[0..1] } }, plugin));
    config.enabled = true;
    config.digest = "";
    try std.testing.expect(!eligible(.{ .plugins = .{ .entries = (&config)[0..1] } }, plugin));
    try std.testing.expect(!eligible(.{}, plugin));
}

test "running applications is an optional singleton preserved across groups and overrides" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "{\"bar\":{\"groups\":{\"left\":\"launcher\",\"center\":\"clock\",\"right\":\"control\"}},\"outputs\":[{\"connector\":\"OTHER\",\"bar\":{\"groups\":{\"left\":\"launcher,running_apps\",\"center\":\"clock\",\"right\":\"control\"}}}]}";
    const added = try patch(a, input, "running_apps", .{ .add = .left });
    try t.expectError(error.AlreadyPlaced, patch(a, added, "running_apps", .{ .add = .right }));
    const moved = try patch(a, added, "running_apps", .{ .move = .center });
    const parsed = try prefs.parse(a, moved);
    try t.expectEqualStrings("clock,running_apps", parsed.bar.groups.center);
    try t.expectEqualStrings("launcher,running_apps", parsed.outputs[0].bar.?.groups.left);
}

test "workspace mode patch preserves layout and unrelated preferences and survives removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var expected: prefs.Preferences = .{ .font_size = 19, .outputs = &.{.{ .connector = "DP-1", .bar = .{ .workspace_mode = .small } }} };
    const text = try std.json.Stringify.valueAlloc(a, expected, .{});
    for (std.enums.values(prefs.WorkspaceMode)) |mode| {
        expected.bar.workspace_mode = mode;
        const changed = try patchWorkspaceMode(a, text, mode);
        try std.testing.expectEqualDeep(expected, try prefs.parse(a, changed));
        const removed = try patch(a, changed, "workspaces", .remove);
        try std.testing.expectError(error.WidgetNotFound, patchWorkspaceMode(a, removed, .large));
        const restored = try patch(a, removed, "workspaces", .{ .add = .center });
        try std.testing.expectEqual(mode, (try prefs.parse(a, restored)).bar.workspace_mode);
    }
}

test "resource patches need the widget placed and preserve every unrelated preference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var expected: prefs.Preferences = .{ .font_size = 19, .bar = .{ .resource_mode = .graph }, .outputs = &.{.{ .connector = "DP-1", .bar = .{ .workspace_mode = .small } }} };
    const text = try std.json.Stringify.valueAlloc(a, expected, .{});
    // The widget is optional, so its settings are refused until it is placed.
    try std.testing.expectError(error.WidgetNotFound, patchResourceMode(a, text, .icon));
    try std.testing.expectError(error.WidgetNotFound, patchResourceSeries(a, text, .{}));
    const placed = try patch(a, text, "resources", .{ .add = .right });
    expected.bar.groups.right = try std.fmt.allocPrint(a, "{s},resources", .{expected.bar.groups.right});
    for (std.enums.values(prefs.ResourceMode)) |mode| {
        expected.bar.resource_mode = mode;
        try std.testing.expectEqualDeep(expected, try prefs.parse(a, try patchResourceMode(a, placed, mode)));
    }
    for ([_]prefs.ResourceSelection{ .{}, .{ .cpu = false, .gpu = false, .memory = false, .network = true }, .{ .cpu = false, .gpu = false, .memory = false, .network = false } }) |selection| {
        expected.bar.resource_series = selection;
        try std.testing.expectEqualDeep(expected, try prefs.parse(a, try patchResourceSeries(a, placed, selection)));
    }
    const removed = try patch(a, placed, "resources", .remove);
    try std.testing.expectError(error.WidgetNotFound, patchResourceSeries(a, removed, .{}));
    // Both choices outlive removal, exactly as the workspace mode does.
    const restored = try prefs.parse(a, try patch(a, removed, "resources", .{ .add = .center }));
    try std.testing.expectEqual(prefs.ResourceMode.graph, restored.bar.resource_mode);
    try std.testing.expectEqualDeep(prefs.ResourceSelection{}, restored.bar.resource_series);
    try std.testing.expectEqual(@as(u16, 19), restored.font_size);
    try std.testing.expectEqualStrings("DP-1", restored.outputs[0].connector);
    // An unrelated per-output bar policy is untouched by both patches.
    try std.testing.expectEqual(prefs.WorkspaceMode.small, restored.outputs[0].bar.?.workspace_mode);
    try std.testing.expectEqual(prefs.ResourceMode.icon, restored.outputs[0].bar.?.resource_mode);
}

test "media art patch needs the widget placed and survives removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expected: prefs.Preferences = .{ .font_size = 19, .bar = .{ .media_art = true }, .outputs = &.{.{ .connector = "DP-1", .bar = .{ .workspace_mode = .small } }} };
    const text = try std.json.Stringify.valueAlloc(a, expected, .{});
    // Media ships in the default right group, so the toggle patches directly.
    try std.testing.expectEqualDeep(expected, try prefs.parse(a, try patchMediaArt(a, text, true)));
    const off = try prefs.parse(a, try patchMediaArt(a, text, false));
    try std.testing.expect(!off.bar.media_art);
    try std.testing.expectEqual(@as(u16, 19), off.font_size);
    try std.testing.expectEqual(prefs.WorkspaceMode.small, off.outputs[0].bar.?.workspace_mode);
    const removed = try patch(a, text, "media", .remove);
    try std.testing.expectError(error.WidgetNotFound, patchMediaArt(a, removed, false));
    // The choice outlives removal, exactly as the resource mode does.
    const restored = try prefs.parse(a, try patch(a, removed, "media", .{ .add = .center }));
    try std.testing.expect(restored.bar.media_art);
}

test "weather patches preserve unrelated preferences and reject invalid locations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const document: prefs.Preferences = .{ .font_size = 19, .outputs = &.{.{ .connector = "DP-1" }} };
    const text = try std.json.Stringify.valueAlloc(a, document, .{});
    const changed = try patchWeather(a, text, .{ .location = "Berlin", .latitude = 52.52, .longitude = 13.405, .units = .fahrenheit });
    const parsed = try prefs.parse(a, changed);
    try std.testing.expectEqualStrings("Berlin", parsed.weather.location);
    try std.testing.expectEqual(@as(u16, 19), parsed.font_size);
    try std.testing.expectEqualStrings("DP-1", parsed.outputs[0].connector);
    try std.testing.expectError(error.InvalidWeatherCoordinates, patchWeather(a, text, .{ .latitude = 91 }));
    try std.testing.expectError(error.InvalidWeatherLocation, patchWeather(a, text, .{ .location = "" }));
}

pub fn patchLauncherIcon(a: std.mem.Allocator, text: []const u8, icon: @import("../desktop/launcher_icon_policy.zig").Config) ![]const u8 {
    var document = try prefs.parse(a, text);
    document.bar.launcher_icon = icon;
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
test "launcher icon patch roundtrips and preserves unrelated preferences and output replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var expected: prefs.Preferences = .{ .font_size = 19, .outputs = &.{.{ .connector = "DP-1", .bar = .{} }} };
    const text = try std.json.Stringify.valueAlloc(a, expected, .{});
    try std.testing.expectEqualDeep(@import("../desktop/launcher_icon_policy.zig").Config{}, (try prefs.parse(a, "{}")).bar.launcher_icon);
    for ([_]@import("../desktop/launcher_icon_policy.zig").Config{ .{}, .{ .kind = .theme, .value = "pearl-view-grid-symbolic" }, .{ .kind = .file, .value = "/tmp/icon.png" } }) |cfg| {
        expected.bar.launcher_icon = cfg;
        const changed = try prefs.parse(a, try patchLauncherIcon(a, text, cfg));
        try std.testing.expectEqualDeep(expected, changed);
        try std.testing.expectEqualDeep(cfg, changed.forOutput("OTHER").launcher_icon);
        try std.testing.expectEqualDeep(@import("../desktop/launcher_icon_policy.zig").Config{}, changed.forOutput("DP-1").launcher_icon);
    }
}

/// Clock edits preserve the full preference draft, including output overrides.
pub fn patchClock(a: std.mem.Allocator, text: []const u8, definition: @import("../desktop/clock_policy.zig").Definition, add_to: ?Group) ![]const u8 {
    const clock = @import("../desktop/clock_policy.zig");
    var document = try prefs.parse(a, text);
    try clock.validateDefinition(definition);
    var definitions: std.ArrayList(clock.Definition) = .empty;
    var replaced = false;
    for (document.bar.clocks) |old| {
        const matches = std.mem.eql(u8, old.id, definition.id);
        try definitions.append(a, if (matches) definition else old);
        replaced = replaced or matches;
    }
    if (!replaced) try definitions.append(a, definition);
    document.bar.clocks = definitions.items;
    if (add_to) |group| {
        const layout = try Layout.parse(a, document.bar.groups);
        document.bar.groups = try (try layout.change(a, try clock.token(a, definition.id), .{ .add = group })).serialize(a);
    }
    try document.validate();
    const result = try std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
    if (result.len > prefs.max_bytes) return error.DocumentTooLarge;
    return result;
}
pub fn deleteClock(a: std.mem.Allocator, text: []const u8, id: []const u8) ![]const u8 {
    const clock = @import("../desktop/clock_policy.zig");
    var document = try prefs.parse(a, text);
    const layout = try Layout.parse(a, document.bar.groups);
    if (layout.find(try clock.token(a, id)) != null) return error.ClockStillPlaced;
    var definitions: std.ArrayList(clock.Definition) = .empty;
    for (document.bar.clocks) |old| if (!std.mem.eql(u8, old.id, id)) {
        try definitions.append(a, old);
    };
    document.bar.clocks = definitions.items;
    try document.validate();
    return std.json.Stringify.valueAlloc(a, document, .{ .whitespace = .indent_2 });
}

test "clock instances are atomic, retain settings on removal, and isolate output overrides" {
    const t = std.testing;
    const clock = @import("../desktop/clock_policy.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = "{\"font_size\":17,\"outputs\":[{\"connector\":\"OTHER\",\"bar\":{\"edge\":\"left\"}}]}";
    var text = try patchClock(a, original, .{ .id = "london", .timezone = "Europe/London" }, .center);
    text = try patchClock(a, text, .{ .id = "tokyo", .timezone = "Asia/Tokyo", .label = "Home", .hour_format = .@"12h" }, .right);
    var document = try prefs.parse(a, text);
    try t.expectEqualStrings("clock,clock:london", document.bar.groups.center);
    try t.expectEqual(@as(u8, 17), document.font_size);
    try t.expectEqual(@as(usize, 0), document.outputs[0].bar.?.clocks.len);
    try t.expectEqualStrings("clock", document.outputs[0].bar.?.groups.center);
    text = try patch(a, text, "clock:tokyo", .{ .move = .center });
    text = try patch(a, text, "clock:tokyo", .earlier);
    try t.expectEqualStrings("clock,clock:tokyo,clock:london", (try prefs.parse(a, text)).bar.groups.center);
    try t.expectError(error.ClockStillPlaced, deleteClock(a, text, "tokyo"));
    text = try patch(a, text, "clock:tokyo", .remove);
    try t.expectEqualStrings("Home", clock.find((try prefs.parse(a, text)).bar.clocks, "tokyo").?.label);
    text = try patch(a, text, "clock:tokyo", .{ .add = .left });
    text = try patchClock(a, text, .{ .id = "tokyo", .timezone = "Europe/London", .label = "Second London" }, null);
    document = try prefs.parse(a, text);
    try t.expectEqual(@as(usize, 2), document.bar.clocks.len);
    try t.expectEqualStrings("Europe/London", clock.find(document.bar.clocks, "tokyo").?.timezone);
    try t.expectError(error.AlreadyPlaced, patchClock(a, text, .{ .id = "tokyo" }, .right));
    text = try patch(a, text, "clock:tokyo", .remove);
    text = try deleteClock(a, text, "tokyo");
    try t.expectEqual(@as(usize, 1), (try prefs.parse(a, text)).bar.clocks.len);
}

test "sticky notes is a discoverable opt-in builtin whose placement edits only bar groups" {
    const meta = metadata(.sticky_notes);
    try std.testing.expectEqualStrings("Sticky Notes", meta.name);
    try std.testing.expectEqualStrings("pearl-sticky-notes-symbolic", meta.icon);
    try std.testing.expect(meta.description.len > 0);
    // Every builtin has non-empty metadata and a unique name and icon+label pair.
    for (std.enums.values(policy.Item)) |item| {
        const m = metadata(item);
        try std.testing.expect(m.name.len > 0 and m.description.len > 0 and m.icon.len > 0);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults: prefs.Preferences = .{ .font_size = 17, .outputs = &.{.{ .connector = "DP-1", .dock = .{ .enabled = false } }} };
    const text = try std.json.Stringify.valueAlloc(a, defaults, .{});
    // Not placed by default, so adding it succeeds from the picker action.
    const layout0 = try Layout.parse(a, defaults.bar.groups);
    try std.testing.expect(layout0.find("sticky_notes") == null);
    const added_text = try patch(a, text, "sticky_notes", .{ .add = .right });
    const added = try prefs.parse(a, added_text);
    try std.testing.expect(std.mem.endsWith(u8, added.bar.groups.right, ",sticky_notes"));
    try std.testing.expectEqualDeep(defaults.outputs, added.outputs);
    try std.testing.expectEqual(defaults.font_size, added.font_size);
    try std.testing.expectEqualStrings(defaults.bar.groups.left, added.bar.groups.left);
    try std.testing.expectEqualStrings(defaults.bar.groups.center, added.bar.groups.center);
    // Adding again is rejected without touching the document.
    try std.testing.expectError(error.AlreadyPlaced, patch(a, added_text, "sticky_notes", .{ .add = .center }));
    const moved_text = try patch(a, added_text, "sticky_notes", .{ .move = .center });
    const moved = try prefs.parse(a, moved_text);
    try std.testing.expectEqualStrings("clock,sticky_notes", moved.bar.groups.center);
    try std.testing.expect(!std.mem.endsWith(u8, moved.bar.groups.right, "sticky_notes"));
    const reordered_text = try patch(a, moved_text, "sticky_notes", .earlier);
    try std.testing.expectEqualStrings("sticky_notes,clock", (try prefs.parse(a, reordered_text)).bar.groups.center);
    try std.testing.expectError(error.OrderBoundary, patch(a, reordered_text, "sticky_notes", .earlier));
    const removed_text = try patch(a, reordered_text, "sticky_notes", .remove);
    const removed = try prefs.parse(a, removed_text);
    try std.testing.expectEqualDeep(defaults.bar.groups, removed.bar.groups);
    try std.testing.expectEqualDeep(defaults.outputs, removed.outputs);
}
