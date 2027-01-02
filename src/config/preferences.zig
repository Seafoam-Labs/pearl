//! Versioned, strict preferences. Strings belong to the caller's arena.
const std = @import("std");
pub const Groups = @import("../desktop/policy.zig").Groups;
pub const Edge = @import("../ui/surfaces/policy.zig").Edge;
pub const max_bytes = 65536;
test "old preferences default night light off and new invalid policies are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expect(!(try parse(alloc, "{\"version\":1}")).night_light.enabled);
    try std.testing.expect(!(try parse(alloc, "{\"version\":0,\"dark\":false}")).night_light.enabled);
    const saved = try parse(alloc, "{\"night_light\":{\"enabled\":true,\"schedule\":\"custom\",\"start_minute\":1200,\"end_minute\":420}}");
    const encoded = try std.json.Stringify.valueAlloc(alloc, saved, .{});
    try std.testing.expect(std.meta.eql(saved.night_light, (try parse(alloc, encoded)).night_light));
    try std.testing.expectError(error.InvalidNightLightInterval, parse(alloc, "{\"night_light\":{\"schedule\":\"custom\",\"start_minute\":60,\"end_minute\":60}}"));
    try std.testing.expectError(error.UnknownField, parse(alloc, "{\"night_light\":{\"force\":true}}"));
}
test "weather preferences default to New York, roundtrip and reject unsafe values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const defaults = try parse(alloc, "{}");
    try std.testing.expectEqualStrings("New York", defaults.weather.location);
    try std.testing.expectEqual(@import("../desktop/weather_policy.zig").Units.celsius, defaults.weather.units);
    const saved = try parse(alloc, "{\"weather\":{\"location\":\"Berlin\",\"latitude\":52.52,\"longitude\":13.405,\"units\":\"fahrenheit\"}}");
    const encoded = try std.json.Stringify.valueAlloc(alloc, saved, .{});
    try std.testing.expectEqualDeep(saved.weather, (try parse(alloc, encoded)).weather);
    try std.testing.expectError(error.InvalidWeatherCoordinates, parse(alloc, "{\"weather\":{\"latitude\":95}}"));
    try std.testing.expectError(error.InvalidWeatherLocation, parse(alloc, "{\"weather\":{\"location\":\"\"}}"));
    try std.testing.expectError(error.UnknownField, parse(alloc, "{\"weather\":{\"provider\":\"openweathermap\"}}"));
}
test "wallpaper slideshow roundtrips and rejects a non-image fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const policy = @import("slideshow_policy.zig");
    const saved = try parse(alloc, "{\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/a.png\",\"slideshow\":{\"enabled\":true,\"folder\":\"/p\",\"interval_seconds\":60,\"order\":\"random\",\"transition\":\"slide\"}}}");
    try std.testing.expect(saved.wallpaper.slideshow.enabled);
    try std.testing.expectEqual(@as(u32, 60), saved.wallpaper.slideshow.interval_seconds);
    try std.testing.expectEqual(policy.Order.random, saved.wallpaper.slideshow.order);
    try std.testing.expectEqual(policy.Transition.slide, saved.wallpaper.slideshow.transition);
    const encoded = try std.json.Stringify.valueAlloc(alloc, saved, .{});
    try std.testing.expectEqualDeep(saved.wallpaper.slideshow, (try parse(alloc, encoded)).wallpaper.slideshow);
    try std.testing.expectError(error.SlideshowNeedsImageMode, parse(alloc, "{\"wallpaper\":{\"mode\":\"gradient\",\"slideshow\":{\"enabled\":true,\"folder\":\"/p\"}}}"));
    try std.testing.expectError(error.SlideshowFolderRequired, parse(alloc, "{\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/a.png\",\"slideshow\":{\"enabled\":true}}}"));
    try std.testing.expectError(error.InvalidSlideshowInterval, parse(alloc, "{\"wallpaper\":{\"slideshow\":{\"interval_seconds\":2}}}"));
    try std.testing.expectError(error.AbsoluteImagePathRequired, parse(alloc, "{\"wallpaper\":{\"slideshow\":{\"folder\":\"pictures\"}}}"));
    try std.testing.expectError(error.UnknownField, parse(alloc, "{\"wallpaper\":{\"slideshow\":{\"shuffle\":true}}}"));
}
test "wallpaper crops roundtrip and reject malformed entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try parse(alloc, "{}")).wallpaper.crops.len);
    const document = "{\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/a.png\",\"crops\":[{\"path\":\"/p/a.png\",\"x\":0.25,\"y\":0.125,\"width\":0.5,\"height\":0.75}]}}";
    const saved = try parse(alloc, document);
    try std.testing.expectEqual(@as(f32, 0.25), saved.wallpaper.crops[0].x);
    try std.testing.expectEqual(@as(f32, 0.75), saved.wallpaper.crops[0].height);
    const encoded = try std.json.Stringify.valueAlloc(alloc, saved, .{});
    try std.testing.expectEqualDeep(saved.wallpaper.crops, (try parse(alloc, encoded)).wallpaper.crops);
    try std.testing.expectError(error.InvalidCropRect, parse(alloc, "{\"wallpaper\":{\"crops\":[{\"path\":\"/p/a.png\",\"x\":0.75,\"width\":0.5}]}}"));
    try std.testing.expectError(error.InvalidCropPath, parse(alloc, "{\"wallpaper\":{\"crops\":[{\"path\":\"a.png\"}]}}"));
    try std.testing.expectError(error.DuplicateCrop, parse(alloc, "{\"wallpaper\":{\"crops\":[{\"path\":\"/p/a.png\"},{\"path\":\"/p/a.png\"}]}}"));
    try std.testing.expectError(error.UnknownField, parse(alloc, "{\"wallpaper\":{\"crops\":[{\"path\":\"/p/a.png\",\"zoom\":2}]}}"));
}
test "per-output wallpaper overrides roundtrip and fall back to the global image" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const document = "{\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/global.png\"},\"outputs\":[{\"connector\":\"DP-1\",\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/one.png\",\"color\":\"#000000\",\"crops\":[{\"path\":\"/p/one.png\",\"x\":0.5,\"y\":0,\"width\":0.5,\"height\":1}]}},{\"connector\":\"DP-2\"}]}";
    const saved = try parse(alloc, document);
    try std.testing.expect(saved.outputs[0].wallpaper != null);
    try std.testing.expectEqualStrings("/p/one.png", saved.outputs[0].wallpaper.?.path);
    try std.testing.expectEqual(@as(usize, 1), saved.outputs[0].wallpaper.?.crops.len);
    // DP-1 overrides; DP-2 (no override) and DP-3 (unknown) fall back to global.
    try std.testing.expectEqualStrings("/p/one.png", saved.wallpaperForOutput("DP-1").path);
    try std.testing.expectEqualStrings("/p/global.png", saved.wallpaperForOutput("DP-2").path);
    try std.testing.expectEqualStrings("/p/global.png", saved.wallpaperForOutput("DP-3").path);
    try std.testing.expect(saved.hasWallpaperOverride("DP-1"));
    try std.testing.expect(!saved.hasWallpaperOverride("DP-2"));
    const encoded = try std.json.Stringify.valueAlloc(alloc, saved, .{});
    try std.testing.expectEqualDeep(saved.outputs[0].wallpaper.?, (try parse(alloc, encoded)).outputs[0].wallpaper.?);
    try std.testing.expectError(error.AbsoluteImagePathRequired, parse(alloc, "{\"outputs\":[{\"connector\":\"DP-1\",\"wallpaper\":{\"mode\":\"cover\",\"path\":\"rel.png\"}}]}"));
    try std.testing.expectError(error.ImageRequired, parse(alloc, "{\"outputs\":[{\"connector\":\"DP-1\",\"wallpaper\":{\"mode\":\"cover\"}}]}"));
    try std.testing.expectError(error.InvalidColor, parse(alloc, "{\"outputs\":[{\"connector\":\"DP-1\",\"wallpaper\":{\"mode\":\"solid\",\"color\":\"zzz\"}}]}"));
    try std.testing.expectError(error.InvalidCropRect, parse(alloc, "{\"outputs\":[{\"connector\":\"DP-1\",\"wallpaper\":{\"crops\":[{\"path\":\"/p/a.png\",\"x\":0.75,\"width\":0.5}]}}]}"));
}
test "wallpaper-only display overrides inherit the global bar and never reset islands or opacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const global_bar: Bar = .{ .islands = false, .background_opacity = .{ .mode = .custom, .percent = 100 }, .edge = .bottom };
    // A wallpaper-only entry carries no bar override: it inherits the global bar.
    const wallpaper_only = try parse(a, try std.json.Stringify.valueAlloc(a, Preferences{ .bar = global_bar, .outputs = &.{.{ .connector = "DP-1", .wallpaper = .{ .mode = .cover, .path = "/p/one.png" } }} }, .{}));
    try std.testing.expect(wallpaper_only.outputs[0].bar == null);
    try std.testing.expectEqual(false, wallpaper_only.forOutput("DP-1").islands);
    try std.testing.expectEqual(.custom, wallpaper_only.forOutput("DP-1").background_opacity.mode);
    try std.testing.expectEqual(@as(u8, 100), wallpaper_only.forOutput("DP-1").background_opacity.percent);
    try std.testing.expectEqual(.bottom, wallpaper_only.forOutput("DP-1").edge);
    // A historically materialized all-default bar alongside a wallpaper override
    // is healed: the display inherits the global bar instead of the defaults.
    const materialized = try parse(a, "{\"bar\":{\"islands\":false,\"background_opacity\":{\"mode\":\"custom\",\"percent\":100},\"edge\":\"bottom\"},\"outputs\":[{\"connector\":\"DP-1\",\"bar\":{\"clocks\":[],\"mode\":\"always\",\"background_opacity\":{\"mode\":\"automatic\",\"percent\":86},\"launcher_icon\":{\"kind\":\"default\",\"value\":\"\"},\"workspace_mode\":\"large\",\"running_apps_per_window\":false,\"resource_mode\":\"icon\",\"resource_series\":{\"cpu\":true,\"gpu\":true,\"memory\":true,\"network\":true},\"media_art\":false,\"islands\":true,\"attached\":false,\"edge\":\"top\",\"size\":48,\"radius\":14,\"groups\":{\"left\":\"launcher,workspaces,title\",\"center\":\"clock\",\"right\":\"media,tray,audio,network,battery,notifications,clipboard,keyboard,control\"}},\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/one.png\"}}]}");
    try std.testing.expectEqual(false, materialized.forOutput("DP-1").islands);
    try std.testing.expectEqual(@as(u8, 100), materialized.forOutput("DP-1").background_opacity.percent);
    try std.testing.expectEqual(.bottom, materialized.forOutput("DP-1").edge);
    // An intentional, non-default bar override still replaces the global bar
    // completely, even alongside a wallpaper override.
    const intentional = try parse(a, "{\"bar\":{\"islands\":false,\"background_opacity\":{\"mode\":\"custom\",\"percent\":100}},\"outputs\":[{\"connector\":\"DP-1\",\"bar\":{\"edge\":\"left\"},\"wallpaper\":{\"mode\":\"cover\",\"path\":\"/p/one.png\"}}]}");
    try std.testing.expectEqual(true, intentional.forOutput("DP-1").islands);
    try std.testing.expectEqual(.automatic, intentional.forOutput("DP-1").background_opacity.mode);
    try std.testing.expectEqual(.left, intentional.forOutput("DP-1").edge);
    // An empty bar override without a wallpaper override keeps the documented
    // complete-override behavior (reset to defaults).
    const reset = try parse(a, "{\"bar\":{\"islands\":false},\"outputs\":[{\"connector\":\"DP-1\",\"bar\":{}}]}");
    try std.testing.expectEqual(true, reset.forOutput("DP-1").islands);
}
test "per-screen wallpaper save keeps the left edge and widgets and heals a materialized default bar" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Issue #133: the bar sits on the left edge with customized widgets, shown
    // only on the leftmost display. A per-screen wallpaper there materialized
    // an all-default bar that reset the edge to top and the widgets to defaults.
    const global_bar: Bar = .{ .edge = .left, .groups = .{ .left = "launcher", .center = "clock", .right = "control" } };
    const document: Preferences = .{ .bar = global_bar, .bar_hidden_outputs = &.{"DP-2"}, .outputs = &.{.{ .connector = "DP-1", .bar = .{}, .wallpaper = .{ .mode = .cover, .path = "/p/one.png" } }} };
    const saved = try parse(a, try std.json.Stringify.valueAlloc(a, document, .{}));
    try std.testing.expectEqual(Edge.left, saved.forOutput("DP-1").edge);
    try std.testing.expectEqualStrings("launcher", saved.forOutput("DP-1").groups.left);
    try std.testing.expectEqualStrings("control", saved.forOutput("DP-1").groups.right);
    // Re-saving the wallpaper drops the stale default bar for good, so the
    // inheritance survives even if the wallpaper override is later removed.
    const healed = saved.outputs[0].withWallpaper(saved.outputs[0].wallpaper.?);
    try std.testing.expect(healed.bar == null);
    const roundtrip = try parse(a, try std.json.Stringify.valueAlloc(a, Preferences{ .bar = global_bar, .outputs = &.{healed} }, .{}));
    try std.testing.expect(roundtrip.outputs[0].bar == null);
    try std.testing.expectEqual(Edge.left, roundtrip.forOutput("DP-1").edge);
    // An intentional, non-default bar override and the dock survive the save.
    const intentional: Output = .{ .connector = "DP-1", .bar = .{ .edge = .right }, .dock = .{ .enabled = false } };
    const kept = intentional.withWallpaper(.{ .mode = .cover, .path = "/p/one.png" });
    try std.testing.expectEqual(Edge.right, kept.bar.?.edge);
    try std.testing.expectEqual(false, kept.dock.?.enabled);
    try std.testing.expectEqualStrings("/p/one.png", kept.wallpaper.?.path);
}
pub const Theme = @import("libpearl").selection.Theme;
pub const Scheme = @import("libpearl").selection.Scheme;
pub const matugenScheme = @import("libpearl").selection.matugenScheme;
pub const Background = @import("background_policy.zig").Background;
pub const BackgroundProvider = @import("background_policy.zig").Provider;
pub const BackgroundItem = @import("background_policy.zig").Item;
pub const Wallpaper = struct {
    mode: enum { gradient, solid, cover, contain } = .gradient,
    path: []const u8 = "",
    color: []const u8 = "#141218",
    /// Per-image crop placement, keyed by absolute path so a slideshow keeps
    /// every image's own framing.
    crops: []const Crop = &.{},
    slideshow: @import("slideshow_policy.zig").Config = .{},
};
pub const Crop = @import("crop_policy.zig").Crop;
pub const Dock = @import("../desktop/dock_policy.zig").Config;
pub const WorkspaceMode = @import("../desktop/workspace_policy.zig").Mode;
pub const ResourceMode = @import("../desktop/resource_model.zig").Mode;
pub const ResourceSelection = @import("../desktop/resource_model.zig").Selection;
pub const Bar = struct { clocks: []const @import("../desktop/clock_policy.zig").Definition = &.{}, mode: @import("../desktop/bar_visibility.zig").Mode = .always, background_opacity: @import("../desktop/bar_opacity.zig").Config = .{}, launcher_icon: @import("../desktop/launcher_icon_policy.zig").Config = .{}, workspace_mode: WorkspaceMode = .large, running_apps_per_window: bool = false, resource_mode: ResourceMode = .icon, resource_series: ResourceSelection = .{}, media_art: bool = false, tray_max_icons: u8 = 4, islands: bool = true, attached: bool = false, edge: Edge = .top, size: u16 = 48, radius: u8 = 14, offset: u16 = 0, groups: Groups = .{} };
/// A per-display override. `bar` is optional: null inherits the global bar
/// entirely, so adding a wallpaper or dock override never resets bar settings.
pub const Output = struct {
    connector: []const u8,
    bar: ?Bar = null,
    dock: ?Dock = null,
    wallpaper: ?Wallpaper = null,
    /// Attach a wallpaper override, dropping a historically materialized
    /// all-default bar so the entry inherits the global bar permanently.
    /// forOutput already heals such bars while reading; this keeps the stored
    /// document from carrying a reset that reappears if the override is removed.
    pub fn withWallpaper(self: Output, wallpaper: Wallpaper) Output {
        const bar = if (self.bar) |b| (if (barIsDefault(b)) null else self.bar) else null;
        return .{ .connector = self.connector, .bar = bar, .dock = self.dock, .wallpaper = wallpaper };
    }
};
pub const Export = struct { name: []const u8, template: []const u8 };
pub const Preferences = struct {
    version: u32 = 1,
    /// Empty follows the system; applied at the next session start.
    language: []const u8 = "",
    assistant: @import("../agent/config.zig").Config = .{},
    desktop_icons: @import("../desktop/icons/model.zig").Config = .{},
    notifications: @import("../services/notification_filter_policy.zig").Config = .{},
    night_light: @import("../services/night_light_policy.zig").Config = .{},
    weather: @import("../desktop/weather_policy.zig").Config = .{},
    plugins: @import("../plugins/model.zig").Preferences = .{},
    idle: @import("../services/idle_policy.zig").Config = .{},
    osk: @import("../ui/surfaces/osk_policy.zig").Config = .{},
    theme: Theme = .{},
    qt: @import("pearl-themes").qt.Config = .{},
    matugen: @import("pearl-themes").matugen_profiles.Config = .{},
    /// Optional external background provider. Default `pearl` keeps Pearl's
    /// built-in renderer; `skwd_wall_v2` delegates painting while Pearl keeps
    /// selection, surfaces, lock and greeter integration.
    background: Background = .{},
    wallpaper: Wallpaper = .{},
    font: []const u8 = "",
    font_size: u8 = 14,
    density: @import("libpearl").selection.Density = .normal,
    reduced_motion: bool = false,
    bar: Bar = .{},
    dock: Dock = .{},
    login: struct { clock_12h: bool = false } = .{},
    /// Identifier of the shipped layout last applied to `bar` and `dock`, empty
    /// once the user changes any of those settings again. Recording it keeps the
    /// presets picker honest without making a preset authoritative: the values
    /// above stay the only source of truth for the shell.
    bar_dock_preset: []const u8 = "",
    pinned_apps: []const []const u8 = &.{},
    application_launchers: []const @import("../desktop/app_identity.zig").Association = &.{},
    outputs: []const Output = &.{},
    /// Connectors whose bar surface stays hidden. Kept outside the per-output
    /// bar overrides so a display override never re-enables a hidden bar, and
    /// the shell always keeps the bar on one output even if all are listed.
    bar_hidden_outputs: []const []const u8 = &.{},
    /// Pulse device names whose Sound rows stay hidden. Presentation-only: the
    /// server keeps routing to them, and Settings lists them under Hidden
    /// devices so they can be shown again. Keyed by name, not index, so the
    /// list survives reconnects, hotplug and restarts.
    sound_hidden_devices: []const []const u8 = &.{},
    popup: struct { dismiss_outside: bool = true, placement: enum { anchored, centered } = .anchored, launcher_placement: enum { centered, button } = .centered, max_width: u16 = 720, max_height: u16 = 800 } = .{},
    // Only explicitly listed files in Pearl's export directory are managed.
    exports: []const Export = &.{},
    /// The bar for one output: its own override when set, else the global bar.
    /// A null override inherits the global bar entirely. An override identical
    /// to the built-in defaults that accompanies a wallpaper override is also
    /// treated as absent: per-display wallpaper/crop saves historically
    /// materialized a default bar, which must not shadow the global bar's
    /// islands, opacity and layout. An explicit non-default override (or an
    /// empty `"bar":{}` without a wallpaper override) still replaces the global
    /// bar completely.
    pub fn forOutput(self: Preferences, connector: []const u8) Bar {
        for (self.outputs) |o| if (std.mem.eql(u8, o.connector, connector)) {
            if (o.bar) |bar| {
                if (o.wallpaper != null and barIsDefault(bar)) return self.bar;
                return bar;
            }
            return self.bar;
        };
        return self.bar;
    }
    pub fn dockForOutput(self: Preferences, connector: []const u8) Dock {
        for (self.outputs) |o| if (std.mem.eql(u8, o.connector, connector)) return o.dock orelse self.dock;
        return self.dock;
    }
    /// The wallpaper for one output: its own override when set, else the global
    /// image. The slideshow stays global, so an override's `slideshow` is unused.
    pub fn wallpaperForOutput(self: Preferences, connector: []const u8) Wallpaper {
        for (self.outputs) |o| if (std.mem.eql(u8, o.connector, connector)) return o.wallpaper orelse self.wallpaper;
        return self.wallpaper;
    }
    /// True when `connector` carries its own wallpaper, so the shell decodes a
    /// separate texture for it instead of sharing the global one.
    pub fn hasWallpaperOverride(self: Preferences, connector: []const u8) bool {
        for (self.outputs) |o| if (std.mem.eql(u8, o.connector, connector)) return o.wallpaper != null;
        return false;
    }
    pub fn barHidden(self: Preferences, connector: []const u8) bool {
        for (self.bar_hidden_outputs) |hidden| if (std.mem.eql(u8, hidden, connector)) return true;
        return false;
    }
    pub fn soundHidden(self: Preferences, name: []const u8) bool {
        for (self.sound_hidden_devices) |hidden| if (std.mem.eql(u8, hidden, name)) return true;
        return false;
    }
    pub fn validate(self: Preferences) !void {
        if (self.language.len > 0 and !@import("i18n").locale.valid(self.language)) return error.InvalidLanguage;
        try self.assistant.validate();
        try self.desktop_icons.validate();
        try self.notifications.validate();
        try @import("../desktop/app_identity.zig").validate(self.application_launchers);
        try self.night_light.validate();
        try self.weather.validate();
        try self.plugins.validate();
        try self.qt.validate();
        try self.matugen.validate();
        try self.background.validate();
        if (self.qt.enabled) for (self.font) |ch| if (ch < 32 or ch == 127) return error.InvalidQtFont;
        try @import("../desktop/dock_policy.zig").validate(self.dock);
        if (self.pinned_apps.len > 16) return error.TooManyPins;
        for (self.pinned_apps, 0..) |id, i| {
            if (!@import("../desktop/dock_policy.zig").desktopId(id)) return error.InvalidDesktopId;
            for (self.pinned_apps[0..i]) |previous| if (std.mem.eql(u8, id, previous)) return error.DuplicatePin;
        }
        try self.idle.validate();
        try self.osk.validate();
        if (self.version != 1) return error.UnsupportedVersion;
        try safeText(self.font, 96);
        try safeText(self.theme.gtk_name, 96);
        for ([_][]const u8{ self.theme.package_id, self.theme.palette_id, self.theme.style_id }) |id| if (id.len > 0) try @import("libpearl").package_model.identifier(id);
        if (self.theme.catalog_revision.len > 0) try @import("libpearl").package_model.digest(self.theme.catalog_revision);
        if (self.theme.snapshot_digest.len > 0) try @import("libpearl").package_model.digest(self.theme.snapshot_digest);
        if (self.theme.mode == .package and self.theme.package_id.len == 0 and self.theme.palette_id.len == 0) return error.ThemeSelectionRequired;
        for (self.font) |ch| if (ch == '"' or ch == '\\' or ch == ';' or ch == '{' or ch == '}') return error.InvalidFont;
        for (self.theme.gtk_name) |ch| if (ch == '/' or ch == '\\' or ch == ':') return error.InvalidThemeName;
        if (!hex(self.theme.seed) or !hex(self.wallpaper.color)) return error.InvalidColor;
        if (self.font_size < 10 or self.font_size > 24) return error.InvalidFontSize;
        try safeText(self.wallpaper.path, 1024);
        if (self.wallpaper.path.len > 0 and self.wallpaper.path[0] != '/') return error.AbsoluteImagePathRequired;
        if ((self.wallpaper.mode == .cover or self.wallpaper.mode == .contain or (self.theme.mode == .dynamic and self.theme.source == .wallpaper)) and self.wallpaper.path.len == 0) return error.ImageRequired;
        try @import("crop_policy.zig").validate(self.wallpaper.crops);
        try self.wallpaper.slideshow.validate();
        try safeText(self.wallpaper.slideshow.folder, 1024);
        if (self.wallpaper.slideshow.folder.len > 0 and self.wallpaper.slideshow.folder[0] != '/') return error.AbsoluteImagePathRequired;
        // A rotating image is only visible in an image fit.
        if (self.wallpaper.slideshow.enabled and self.wallpaper.mode != .cover and self.wallpaper.mode != .contain) return error.SlideshowNeedsImageMode;
        if (self.bar_dock_preset.len > 0 and !@import("bar_dock_presets.zig").identifier(self.bar_dock_preset)) return error.InvalidPresetId;
        try barValid(self.bar);
        if (self.outputs.len > 16) return error.TooManyOutputs;
        for (self.outputs, 0..) |o, i| {
            try safeText(o.connector, 128);
            if (o.connector.len == 0) return error.InvalidConnector;
            for (self.outputs[0..i]) |previous| if (std.mem.eql(u8, previous.connector, o.connector)) return error.DuplicateOutput;
            if (o.bar) |bar| try barValid(bar);
            if (o.dock) |dock| try @import("../desktop/dock_policy.zig").validate(dock);
            if (o.wallpaper) |wp| try wallpaperValid(wp);
        }
        if (self.bar_hidden_outputs.len > 16) return error.TooManyOutputs;
        for (self.bar_hidden_outputs, 0..) |connector, i| {
            try safeText(connector, 128);
            if (connector.len == 0) return error.InvalidConnector;
            for (self.bar_hidden_outputs[0..i]) |previous| if (std.mem.eql(u8, previous, connector)) return error.DuplicateOutput;
        }
        if (self.sound_hidden_devices.len > 64) return error.TooManyHiddenDevices;
        for (self.sound_hidden_devices, 0..) |name, i| {
            try safeText(name, 256);
            if (name.len == 0) return error.InvalidDeviceName;
            for (self.sound_hidden_devices[0..i]) |previous| if (std.mem.eql(u8, previous, name)) return error.DuplicateDevice;
        }
        if (self.popup.max_width < 320 or self.popup.max_width > 1280 or self.popup.max_height < 320 or self.popup.max_height > 1600) return error.InvalidPopupSize;
        if (self.exports.len > 8) return error.TooManyExports;
        for (self.exports, 0..) |e, i| {
            if (e.name.len == 0 or e.name.len > 64 or e.name[0] == '.' or std.mem.endsWith(u8, e.name, ".bak")) return error.InvalidExportName;
            for (e.name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return error.InvalidExportName;
            for (self.exports[0..i]) |p| if (std.mem.eql(u8, p.name, e.name)) return error.DuplicateExport;
            try safeText(e.template, 8192);
        }
    }
};
/// True when a bar override carries no customization beyond the built-in
/// defaults. Compared by content (strings and slices), not pointer identity:
/// parsed documents allocate their own copies of the default strings, so
/// std.meta.eql would wrongly report a materialized default bar as non-default.
fn barIsDefault(b: Bar) bool {
    const d: Bar = .{};
    if (b.clocks.len != 0) return false;
    if (b.mode != d.mode or b.workspace_mode != d.workspace_mode or b.resource_mode != d.resource_mode) return false;
    if (b.running_apps_per_window != d.running_apps_per_window or b.media_art != d.media_art or b.tray_max_icons != d.tray_max_icons or b.islands != d.islands or b.attached != d.attached) return false;
    if (b.edge != d.edge or b.size != d.size or b.radius != d.radius or b.offset != d.offset) return false;
    if (b.background_opacity.mode != d.background_opacity.mode or b.background_opacity.percent != d.background_opacity.percent) return false;
    if (b.launcher_icon.kind != d.launcher_icon.kind or !std.mem.eql(u8, b.launcher_icon.value, d.launcher_icon.value)) return false;
    if (!std.meta.eql(b.resource_series, d.resource_series)) return false;
    if (!std.mem.eql(u8, b.groups.left, d.groups.left) or !std.mem.eql(u8, b.groups.center, d.groups.center) or !std.mem.eql(u8, b.groups.right, d.groups.right)) return false;
    return true;
}
fn barValid(b: Bar) !void {
    try b.background_opacity.validate();
    try b.launcher_icon.validate();
    if (b.size < 32 or b.size > 160) return error.InvalidBarSize;
    if (b.offset > 64) return error.InvalidBarOffset;
    if (b.tray_max_icons > 32) return error.InvalidTrayIconLimit;
    try b.groups.validate();
    try @import("../desktop/clock_policy.zig").validate(b.clocks, b.groups);
}
/// A per-output wallpaper override. The slideshow is global-only, so an
/// override's `slideshow` is ignored and left unvalidated here.
fn wallpaperValid(w: Wallpaper) !void {
    if (!hex(w.color)) return error.InvalidColor;
    try safeText(w.path, 1024);
    if (w.path.len > 0 and w.path[0] != '/') return error.AbsoluteImagePathRequired;
    if ((w.mode == .cover or w.mode == .contain) and w.path.len == 0) return error.ImageRequired;
    try @import("crop_policy.zig").validate(w.crops);
}
fn safeText(s: []const u8, max: usize) !void {
    if (s.len > max or !std.unicode.utf8ValidateSlice(s)) return error.InvalidText;
    for (s) |ch| if (ch == 0 or ch == 127 or (ch < 32 and ch != '\n' and ch != '\t')) return error.InvalidText;
}
pub fn hex(s: []const u8) bool {
    if (s.len != 7 or s[0] != '#') return false;
    for (s[1..]) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}
/// Seed a new user installation without changing defaults when reading an
/// existing document (including older documents with no application settings).
pub fn firstInstall(a: std.mem.Allocator) !Preferences {
    var p: Preferences = .{};
    p.desktop_icons.enabled = true;
    p.matugen.enabled = true;
    try p.matugen.applications.map.put(a, "gtk", .{ .mode = .profile, .profile_id = "pearl.material.gtk" });
    return p;
}

test "first installation manages GTK and preserves existing application preferences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try firstInstall(a);
    try fresh.validate();
    try std.testing.expect(fresh.desktop_icons.enabled);
    try std.testing.expect(!(try parse(a, "{}")).desktop_icons.enabled);
    try std.testing.expect(!(try parse(a, "{\"desktop_icons\":{\"enabled\":false}}")).desktop_icons.enabled);
    try std.testing.expectError(error.InvalidDesktopIconSize, parse(a, "{\"desktop_icons\":{\"icon_size\":47}}"));
    try std.testing.expect(fresh.matugen.enabled);
    try std.testing.expectEqual(.follow_pearl, fresh.matugen.colors.source);
    try std.testing.expectEqual(@as(u32, 0), fresh.matugen.defaults_revision);
    try std.testing.expectEqual(@as(usize, 1), fresh.matugen.applications.map.count());
    const encoded = try std.json.Stringify.valueAlloc(a, fresh, .{});
    const saved = try parse(a, encoded);
    try std.testing.expect(saved.matugen.enabled);
    try std.testing.expectEqualDeep(@import("pearl-themes").matugen_profiles.Selection{ .mode = .profile, .profile_id = "pearl.material.gtk" }, saved.matugen.applications.map.get("gtk").?);
    for ([_][]const u8{ "{}", "{\"version\":0}", "{\"matugen\":{\"enabled\":false}}" }) |document| {
        try std.testing.expect(!(try parse(a, document)).matugen.enabled);
    }
    const off = try parse(a, "{\"matugen\":{\"enabled\":true,\"applications\":{\"gtk\":{\"mode\":\"off\"}}}}");
    try std.testing.expectEqual(.off, off.matugen.applications.map.get("gtk").?.mode);
}

pub fn parse(a: std.mem.Allocator, bytes: []const u8) !Preferences {
    try boundedJson(bytes, max_bytes, 8);
    const dom = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (dom != .object) return error.InvalidConfig;
    const version: std.json.Value = dom.object.get("version") orelse .{ .integer = 1 };
    if (version != .integer) return error.UnsupportedVersion;
    var p: Preferences = if (version.integer == 0) blk: {
        const Legacy = struct { version: u32, dark: bool = true, wallpaper: []const u8 = "" };
        const old = try std.json.parseFromSliceLeaky(Legacy, a, bytes, .{ .allocate = .alloc_always });
        break :blk .{ .theme = .{ .variant = if (old.dark) .dark else .light }, .wallpaper = .{ .path = old.wallpaper, .mode = if (old.wallpaper.len == 0) .gradient else .cover } };
    } else if (version.integer == 1) try std.json.parseFromSliceLeaky(Preferences, a, bytes, .{ .allocate = .alloc_always }) else return error.UnsupportedVersion;
    if (dom.object.get("assistant")) |assistant| {
        if (assistant == .object and !assistant.object.contains("runtime")) p.assistant.runtime.source = .packaged;
    }
    try p.validate();
    return p;
}
test "language preferences default follow system preserve missing packs and reject paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("", (try parse(alloc, "{}")).language);
    const prefs = try parse(alloc, "{\"language\":\"zz_ZZ\"}");
    const encoded = try std.json.Stringify.valueAlloc(alloc, prefs, .{});
    try std.testing.expectEqualStrings("zz_ZZ", (try parse(alloc, encoded)).language);
    try std.testing.expectError(error.InvalidLanguage, parse(alloc, "{\"language\":\"../../de\"}"));
}
test "assistant runtime migration preserves existing CPU installations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(.system, (try parse(a, "{}")).assistant.runtime.source);
    const old = try parse(a, "{\"assistant\":{\"enabled\":true}}");
    try std.testing.expectEqual(.packaged, old.assistant.runtime.source);
    try std.testing.expectEqual(.cpu, old.assistant.compute.mode);
    try std.testing.expect(old.assistant.enabled);
    try std.testing.expectEqual(.system, (try parse(a, "{\"assistant\":{\"runtime\":{\"source\":\"system\"}}}")).assistant.runtime.source);
}

test "semantic search stays disabled when older preferences omit it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try parse(a, "{}");
    try std.testing.expect(!fresh.assistant.semantic.enabled);
    try std.testing.expectEqual(@as(usize, 0), fresh.assistant.semantic.folders.len);
    try std.testing.expectEqual(@import("../agent/config.zig").Background.idle_low_use, fresh.assistant.semantic.background);
    const old = try parse(a, "{\"assistant\":{\"enabled\":true}}");
    try std.testing.expect(old.assistant.enabled);
    try std.testing.expect(!old.assistant.semantic.enabled);
    const saved = try parse(a, "{\"assistant\":{\"semantic\":{\"enabled\":true,\"model_id\":\"embeddinggemma-2-ud-q4_k_xl\",\"folders\":[\"/home/zoey/Documents\"]}}}");
    try std.testing.expect(saved.assistant.semantic.enabled);
    try std.testing.expectEqualStrings("embeddinggemma-2-ud-q4_k_xl", saved.assistant.semantic.model_id);
    const encoded = try std.json.Stringify.valueAlloc(a, saved, .{});
    const round = try parse(a, encoded);
    try std.testing.expectEqualStrings("/home/zoey/Documents", round.assistant.semantic.folders[0]);
    try std.testing.expectError(error.UnknownEmbeddingModel, parse(a, "{\"assistant\":{\"semantic\":{\"model_id\":\"liquid-lfm3-17b-q4km\"}}}"));
    try std.testing.expectError(error.AbsoluteFolderPathRequired, parse(a, "{\"assistant\":{\"semantic\":{\"folders\":[\"Documents\"]}}}"));
}

fn tolerantParse(a: std.mem.Allocator, dom: std.json.Value) !Preferences {
    const encoded = try std.json.Stringify.valueAlloc(a, dom, .{});
    var p = try std.json.parseFromSliceLeaky(Preferences, a, encoded, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    if (dom.object.get("assistant")) |assistant| {
        if (assistant == .object and !assistant.object.contains("runtime")) p.assistant.runtime.source = .packaged;
    }
    try p.validate();
    return p;
}

/// Best-effort load of a stored user document. Everything that parses is
/// kept: fields added by other versions are ignored, fields missing from the
/// document take defaults, and only the smallest set of top-level fields that
/// cannot be read or validated falls back to defaults. Structurally broken
/// JSON still returns an error so callers keep their last-good behavior.
pub fn parseRecovering(a: std.mem.Allocator, bytes: []const u8) !Preferences {
    try boundedJson(bytes, max_bytes, 8);
    var dom = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (dom != .object) return error.InvalidConfig;
    const version: std.json.Value = dom.object.get("version") orelse .{ .integer = 1 };
    if (version != .integer or version.integer < 0) return error.UnsupportedVersion;
    if (version.integer == 0) {
        const Legacy = struct { version: u32, dark: bool = true, wallpaper: []const u8 = "" };
        const old = std.json.parseFromSliceLeaky(Legacy, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch return .{};
        const p: Preferences = .{ .theme = .{ .variant = if (old.dark) .dark else .light }, .wallpaper = .{ .path = old.wallpaper, .mode = if (old.wallpaper.len == 0) .gradient else .cover } };
        p.validate() catch return .{};
        return p;
    }
    // Documents written by other versions load against the current schema.
    if (version.integer != 1) try dom.object.put(a, "version", .{ .integer = 1 });
    if (tolerantParse(a, dom)) |p| return p else |_| {}
    var keys = std.array_list.Managed([]const u8).init(a);
    defer keys.deinit();
    var it = dom.object.iterator();
    while (it.next()) |entry| try keys.append(entry.key_ptr.*);
    // Prefer dropping a single offending field and keeping every other. For an
    // object field, first try dropping just one invalid sub-field so valid
    // siblings survive (e.g. bar.islands and bar.background_opacity survive a
    // broken bar.groups) instead of resetting the whole field to defaults.
    for (keys.items) |key| {
        const value = dom.object.get(key) orelse continue;
        if (value == .object) {
            const objptr = dom.object.getPtr(key).?;
            var subkeys = std.array_list.Managed([]const u8).init(a);
            defer subkeys.deinit();
            var sit = objptr.object.iterator();
            while (sit.next()) |entry| try subkeys.append(entry.key_ptr.*);
            for (subkeys.items) |subkey| {
                const subvalue = objptr.object.get(subkey) orelse continue;
                _ = objptr.object.orderedRemove(subkey);
                if (tolerantParse(a, dom)) |p| return p else |_| {}
                try objptr.object.put(a, subkey, subvalue);
            }
        }
        _ = dom.object.orderedRemove(key);
        if (tolerantParse(a, dom)) |p| {
            return p;
        } else |_| {
            try dom.object.put(a, key, value);
        }
    }
    // Otherwise drop fields until the remainder parses and validates; the
    // empty document always does, so this cannot fail.
    for (keys.items) |key| {
        _ = dom.object.orderedRemove(key);
        if (tolerantParse(a, dom)) |p| return p else |_| {}
    }
    return .{};
}
test "recovering parse keeps readable fields and defaults only what is broken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Unknown fields anywhere are ignored; the rest is kept and missing keys default.
    const tolerant = try parseRecovering(a, "{\"oops\":true,\"version\":9,\"font_size\":18,\"theme\":{\"seed\":\"#123456\",\"future_field\":1},\"weather\":{\"provider\":\"openweathermap\",\"location\":\"Berlin\"}}");
    try std.testing.expectEqual(@as(u8, 18), tolerant.font_size);
    try std.testing.expectEqual(@as(u32, 1), tolerant.version);
    try std.testing.expectEqualStrings("#123456", tolerant.theme.seed);
    try std.testing.expectEqual(.dark, tolerant.theme.variant);
    try std.testing.expectEqualStrings("Berlin", tolerant.weather.location);
    try tolerant.validate();
    // A field that cannot parse defaults on its own without touching the others.
    const broken = try parseRecovering(a, "{\"font_size\":18,\"weather\":{\"latitude\":95},\"theme\":{\"variant\":\"light\"}}");
    try std.testing.expectEqual(@as(u8, 18), broken.font_size);
    try std.testing.expectEqual(.light, broken.theme.variant);
    try std.testing.expectEqualStrings("New York", broken.weather.location);
    // A validation conflict resets the smallest set of fields, not the document.
    const conflict = try parseRecovering(a, "{\"font_size\":18,\"wallpaper\":{\"mode\":\"gradient\",\"path\":\"\",\"slideshow\":{\"enabled\":true,\"folder\":\"/p\",\"interval_seconds\":60}}}");
    try std.testing.expectEqual(@as(u8, 18), conflict.font_size);
    try std.testing.expectEqual(.gradient, conflict.wallpaper.mode);
    try conflict.validate();
    // Legacy documents still migrate, tolerating unknown keys.
    const legacy = try parseRecovering(a, "{\"version\":0,\"dark\":false,\"extra\":\"x\"}");
    try std.testing.expectEqual(.light, legacy.theme.variant);
    // Structurally broken JSON is still an error for last-good handling.
    if (parseRecovering(a, "[1,2")) |_| return error.BrokenJsonAccepted else |_| {}
    try std.testing.expectError(error.InvalidConfig, parseRecovering(a, "\"text\""));
    // Documents that satisfy the strict parser roundtrip identically.
    const strict = try parse(a, "{\"font_size\":20,\"density\":\"compact\",\"night_light\":{\"enabled\":true,\"schedule\":\"custom\",\"start_minute\":1200,\"end_minute\":420}}");
    const encoded = try std.json.Stringify.valueAlloc(a, strict, .{});
    try std.testing.expectEqualDeep(strict, try parseRecovering(a, encoded));
    try std.testing.expectEqual(.packaged, (try parseRecovering(a, "{\"assistant\":{\"enabled\":true}}")).assistant.runtime.source);
}
test "recovering parse keeps valid bar scalars when a sibling bar field is broken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A dangling clock reference breaks bar.groups, but islands and opacity are
    // readable and must survive instead of the whole bar resetting to defaults.
    const broken = try parseRecovering(a, "{\"font_size\":18,\"bar\":{\"islands\":false,\"background_opacity\":{\"mode\":\"custom\",\"percent\":100},\"groups\":{\"center\":\"clock:missing\"}}}");
    try std.testing.expectEqual(@as(u8, 18), broken.font_size);
    try std.testing.expectEqual(false, broken.bar.islands);
    try std.testing.expectEqual(.custom, broken.bar.background_opacity.mode);
    try std.testing.expectEqual(@as(u8, 100), broken.bar.background_opacity.percent);
    try broken.validate();
}
pub fn boundedJson(bytes: []const u8, max: usize, max_depth: usize) !void {
    if (bytes.len > max or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidConfig;
    // Bound nesting before allocating a DOM (including unknown fields).
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |ch| {
        if (quoted) {
            if (escaped) escaped = false else if (ch == '\\') escaped = true else if (ch == '"') quoted = false;
        } else switch (ch) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return error.InvalidConfig;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidConfig;
                depth -= 1;
            },
            else => {},
        }
    }
}
test "preferences migrate legacy, reject unknown versions, injection and conflicting output groups" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try (Preferences{}).validate();
    const p = try parse(a, "{\"version\":0,\"dark\":false}");
    try std.testing.expectEqual(.light, p.theme.variant);
    try std.testing.expectError(error.UnsupportedVersion, parse(a, "{\"version\":9}"));
    try std.testing.expectError(error.UnknownField, parse(a, "{\"oops\":true}"));
    try std.testing.expectError(error.InvalidColor, parse(a, "{\"theme\":{\"seed\":\"red;}\"}}"));
    try std.testing.expectError(error.InvalidGroups, parse(a, "{\"bar\":{\"groups\":{\"right\":\"clock\"}}}"));
    try std.testing.expectError(error.DuplicateOutput, parse(a, "{\"outputs\":[{\"connector\":\"DP-1\"},{\"connector\":\"DP-1\"}]}"));
    try std.testing.expectError(error.InvalidExportName, parse(a, "{\"exports\":[{\"name\":\"../gtk.css\",\"template\":\"\"}]}"));
}

test "preferences enforce JSON bounds and own parsed strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = "{\"font\":\"Inter\"}".*;
    const p = try parse(a, &bytes);
    @memset(&bytes, ' ');
    try std.testing.expectEqualStrings("Inter", p.font);
    try std.testing.expectError(error.InvalidConfig, parse(a, @import("test_strings").string("[", 9)));
    try std.testing.expectError(error.InvalidConfig, parse(a, @import("test_strings").string(" ", (max_bytes + 1))));
    try std.testing.expectError(error.DuplicateField, parse(a, "{\"version\":1,\"version\":1}"));
}

test "dock preferences preserve inherited settings and reject duplicate or unsafe pins" {
    const t = std.testing;
    var p: Preferences = .{ .dock = .{ .mode = .autohide }, .outputs = &.{ .{ .connector = "DP-1" }, .{ .connector = "DP-2", .dock = .{ .edge = .left, .icon_size = 64 } } } };
    try p.validate();
    try t.expectEqual(@import("../desktop/dock_policy.zig").Mode.autohide, p.dockForOutput("DP-1").mode);
    try t.expectEqual(Edge.left, p.dockForOutput("DP-2").edge);
    p.pinned_apps = &.{ "App.desktop", "App.desktop" };
    try t.expectError(error.DuplicatePin, p.validate());
    p.pinned_apps = &.{"/tmp/App.desktop"};
    try t.expectError(error.InvalidDesktopId, p.validate());
    p.pinned_apps = &.{"org.example.App.desktop"};
    try p.validate();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expect((try parse(arena.allocator(), "{}")).dock.running_indicators);
    const off = try parse(arena.allocator(), "{\"dock\":{\"running_indicators\":false}}");
    try t.expect(!off.dock.running_indicators);
    try t.expect(!(try parse(arena.allocator(), try std.json.Stringify.valueAlloc(arena.allocator(), off, .{}))).dock.running_indicators);
}

test "the recorded bar and dock preset roundtrips and rejects unsafe identifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Older documents have no recorded preset and stay valid.
    try std.testing.expectEqualStrings("", (try parse(a, "{}")).bar_dock_preset);
    const saved = try parse(a, "{\"bar_dock_preset\":\"macos\"}");
    try std.testing.expectEqualStrings("macos", (try parse(a, try std.json.Stringify.valueAlloc(a, saved, .{}))).bar_dock_preset);
    for ([_][]const u8{ "../macos", "mac os", "a/b", @import("test_strings").string("a", 65) }) |id| {
        const document = try std.fmt.allocPrint(a, "{{\"bar_dock_preset\":\"{s}\"}}", .{id});
        try std.testing.expectError(error.InvalidPresetId, parse(a, document));
    }
}

test "workspace mode defaults, strict values and complete output overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(.large, (try parse(a, "{}")).bar.workspace_mode);
    try std.testing.expectError(error.InvalidEnumTag, parse(a,
        \\{"bar":{"workspace_mode":"tiny"}}
    ));
    const omitted = try parse(a,
        \\{"bar":{"workspace_mode":"small"},"outputs":[{"connector":"DP-1","bar":{}}]}
    );
    try std.testing.expectEqual(.large, omitted.forOutput("DP-1").workspace_mode);
    try std.testing.expectEqual(.small, omitted.forOutput("DP-2").workspace_mode);
    for (std.enums.values(WorkspaceMode)) |mode| {
        const original: Preferences = .{ .bar = .{ .workspace_mode = mode }, .outputs = &.{
            .{ .connector = "DP-1" },
            .{ .connector = "DP-2", .bar = .{ .workspace_mode = .medium } },
        } };
        const parsed = try parse(a, try std.json.Stringify.valueAlloc(a, original, .{}));
        try std.testing.expectEqual(mode, parsed.forOutput("HDMI-1").workspace_mode);
        try std.testing.expectEqual(mode, parsed.forOutput("DP-1").workspace_mode);
        try std.testing.expectEqual(.medium, parsed.forOutput("DP-2").workspace_mode);
    }
}

test "hidden bar outputs default empty, roundtrip and reject unsafe lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "{}")).bar_hidden_outputs.len);
    const saved = try parse(a, "{\"bar_hidden_outputs\":[\"DP-2\",\"HDMI-A-1\"]}");
    try std.testing.expect(saved.barHidden("DP-2") and saved.barHidden("HDMI-A-1") and !saved.barHidden("DP-1"));
    const roundtrip = try parse(a, try std.json.Stringify.valueAlloc(a, saved, .{}));
    try std.testing.expectEqualDeep(saved.bar_hidden_outputs, roundtrip.bar_hidden_outputs);
    try std.testing.expectError(error.DuplicateOutput, parse(a, "{\"bar_hidden_outputs\":[\"DP-1\",\"DP-1\"]}"));
    try std.testing.expectError(error.InvalidConnector, parse(a, "{\"bar_hidden_outputs\":[\"\"]}"));
    try std.testing.expectError(error.InvalidText, parse(a, "{\"bar_hidden_outputs\":[\"DP\\u00001\"]}"));
}

test "hidden sound devices default empty, roundtrip and reject unsafe lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "{}")).sound_hidden_devices.len);
    const saved = try parse(a, "{\"sound_hidden_devices\":[\"alsa_output.pci-0000_01_00.1.hdmi-stereo\",\"test_output_b\"]}");
    try std.testing.expect(saved.soundHidden("test_output_b") and saved.soundHidden("alsa_output.pci-0000_01_00.1.hdmi-stereo") and !saved.soundHidden("test_output_a"));
    const roundtrip = try parse(a, try std.json.Stringify.valueAlloc(a, saved, .{}));
    try std.testing.expectEqualDeep(saved.sound_hidden_devices, roundtrip.sound_hidden_devices);
    try std.testing.expectError(error.DuplicateDevice, parse(a, "{\"sound_hidden_devices\":[\"one\",\"one\"]}"));
    try std.testing.expectError(error.InvalidDeviceName, parse(a, "{\"sound_hidden_devices\":[\"\"]}"));
    try std.testing.expectError(error.InvalidText, parse(a, "{\"sound_hidden_devices\":[\"a\\u0000b\"]}"));
}

test "application launcher preferences default empty and roundtrip distinct IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try parse(alloc, "{}")).application_launchers.len);
    const document = "{\"application_launchers\":[{\"backend\":\"xdg\",\"identity\":\"App\",\"desktop_id\":\"Custom.desktop\"}],\"pinned_apps\":[\"Custom.desktop\"]}";
    const prefs = try parse(alloc, document);
    const again = try parse(alloc, try std.json.Stringify.valueAlloc(alloc, prefs, .{}));
    try std.testing.expectEqualStrings("Custom.desktop", again.application_launchers[0].desktop_id);
    try std.testing.expectEqualStrings("Custom.desktop", again.pinned_apps[0]);
}

test "bar autohide defaults, complete output overrides and strict parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqual(.always, (try parse(alloc, "{}")).bar.mode);
    const text =
        \\{"bar":{"mode":"autohide"},"outputs":[{"connector":"DP-1","bar":{}},{"connector":"DP-2","bar":{"mode":"autohide"}}]}
    ;
    const prefs = try parse(alloc, text);
    try std.testing.expectEqual(.autohide, prefs.forOutput("DP-3").mode);
    try std.testing.expectEqual(.always, prefs.forOutput("DP-1").mode);
    try std.testing.expectEqual(.autohide, prefs.forOutput("DP-2").mode);
    const roundtrip = try parse(alloc, try std.json.Stringify.valueAlloc(alloc, prefs, .{}));
    try std.testing.expectEqualDeep(prefs, roundtrip);
    for ([_][]const u8{ "{\"bar\":{\"mode\":\"intelligent\"}}", "{\"bar\":{\"mode\":true}}", "{\"outputs\":[{\"connector\":\"DP-1\",\"bar\":{\"mode\":\"invalid\"}}]}" }) |invalid| {
        if (parse(alloc, invalid)) |_| return error.InvalidModeAccepted else |_| {}
    }
}

test "bar opacity preserves legacy defaults, overrides and strict validation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(.automatic, (try parse(a, "{}")).bar.background_opacity.mode);
    try t.expectEqual(@as(u8, 86), (try parse(a, "{}")).bar.background_opacity.percent);
    for ([_]u8{ 0, 86, 100 }) |percent| {
        const original: Preferences = .{ .bar = .{ .background_opacity = .{ .mode = .custom, .percent = percent } }, .outputs = &.{ .{ .connector = "DP-1" }, .{ .connector = "DP-2", .bar = .{ .background_opacity = .{ .mode = .custom, .percent = 50 } } } } };
        const roundtrip = try parse(a, try std.json.Stringify.valueAlloc(a, original, .{}));
        try t.expectEqualDeep(original.bar, roundtrip.bar);
        try t.expectEqual(.custom, roundtrip.forOutput("DP-1").background_opacity.mode);
        try t.expectEqual(percent, roundtrip.forOutput("DP-1").background_opacity.percent);
        try t.expectEqual(@as(u8, 50), roundtrip.forOutput("DP-2").background_opacity.percent);
        try t.expectEqual(percent, roundtrip.forOutput("OTHER").background_opacity.percent);
    }
    for ([_][]const u8{ "101", "-1", "256", "1.5", "true", "\"50\"" }) |invalid| {
        const text = try std.fmt.allocPrint(a, "{{\"bar\":{{\"background_opacity\":{{\"percent\":{s}}}}}}}", .{invalid});
        if (parse(a, text)) |_| return error.InvalidOpacityAccepted else |_| {}
    }
    try t.expectError(error.InvalidBarOpacity, parse(a, "{\"outputs\":[{\"connector\":\"DP-1\",\"bar\":{\"background_opacity\":{\"percent\":101}}}]}"));
    if (parse(a, "{\"bar\":{\"background_opacity\":{\"mode\":\"unknown\"}}}")) |_| return error.InvalidModeAccepted else |_| {}
}

test "clock preferences preserve legacy defaults and reject ambiguous or dangling instances" {
    const t = std.testing;
    const clock = @import("../desktop/clock_policy.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try parse(a, "{}");
    try t.expectEqual(@as(usize, 0), old.bar.clocks.len);
    try t.expectEqualDeep(clock.legacy, clock.find(old.bar.clocks, "local").?);
    try t.expectError(error.UnknownClock, parse(a, "{\"bar\":{\"groups\":{\"center\":\"clock:missing\"}}}"));
    try t.expectError(error.InvalidGroups, parse(a, "{\"bar\":{\"groups\":{\"center\":\"clock:local\"}}}"));
    try t.expectError(error.InvalidGroups, parse(a, "{\"bar\":{\"groups\":{\"center\":\"clock:a,clock:a\"}}}"));
    var p: Preferences = .{};
    p.bar.clocks = &.{ .{ .id = "a" }, .{ .id = "a" } };
    try t.expectError(error.DuplicateClockId, p.validate());
    p.bar.clocks = &.{.{ .id = "a", .timezone = "NoSuch/Zone" }};
    p.bar.groups.center = "clock,clock:a";
    try p.validate(); // Availability is a runtime concern; saved data stays recoverable.
    const encoded = try std.json.Stringify.valueAlloc(a, p, .{});
    try t.expectEqualDeep(p.bar, (try parse(a, encoded)).bar);
    var definitions: [8]clock.Definition = undefined;
    for (&definitions, 0..) |*d, i| d.* = .{ .id = try std.fmt.allocPrint(a, "c{d}", .{i}) };
    p.bar.clocks = &definitions;
    p.bar.groups.center = "clock";
    try t.expectError(error.TooManyClocks, p.validate());
    p.bar.groups.center = "";
    try p.validate();
    p.outputs = &.{.{ .connector = "DP-1", .bar = .{ .groups = .{ .center = "clock:c1" } } }};
    try t.expectError(error.UnknownClock, p.validate());
}

test "notification preferences default empty, own strings, roundtrip and enforce schema limits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(@as(usize, 0), (try parse(a, "{}")).notifications.rules.len);
    const document =
        \\{"notifications":{"filters_enabled":true,"rules":[{"id":"mail","name":"Mail","conditions":[{"field":"app_name","value":"Mail"}]}]}}
    ;
    const original = try parse(a, document);
    const again = try parse(a, try std.json.Stringify.valueAlloc(a, original, .{}));
    try t.expectEqualStrings("Mail", again.notifications.rules[0].conditions[0].value);
    const f = @import("../services/notification_filter_policy.zig");
    var condition: f.Condition = .{ .field = .body, .value = @import("test_strings").string("x", 257) };
    var rules = [_]f.Rule{.{ .id = "one", .name = "One", .conditions = @as(*[1]f.Condition, @ptrCast(&condition)) }};
    var prefs: Preferences = .{ .notifications = .{ .rules = &rules } };
    try t.expectError(error.InvalidNotificationFilterText, prefs.validate());
    condition.value = "valid";
    rules[0].name = @import("test_strings").string("x", 81);
    try t.expectError(error.InvalidNotificationFilterText, prefs.validate());
    rules[0].name = "One";
    prefs.notifications.rules = &(@as([33]f.Rule, @splat(rules[0])));
    try t.expectError(error.TooManyNotificationFilters, prefs.validate());
    rules[0].conditions = &(@as([9]f.Condition, @splat(condition)));
    prefs.notifications.rules = &rules;
    try t.expectError(error.InvalidNotificationConditions, prefs.validate());
    try t.expectError(error.InvalidEnumTag, parse(a,
        \\{"notifications":{"rules":[{"id":"bad","name":"Bad","action":"allow","conditions":[{"field":"body","value":"x"}]}]}}
    ));
    try t.expectError(error.InvalidConfig, parse(a, document ++ @import("test_strings").string(" ", max_bytes)));
}

test "per-window taskbar preference defaults off and supports output overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!(try parse(a, "{}")).bar.running_apps_per_window);
    const prefs = try parse(a,
        \\{"bar":{"running_apps_per_window":true},"outputs":[{"connector":"DP-1","bar":{"running_apps_per_window":false}}]}
    );
    try std.testing.expect(prefs.forOutput("DP-2").running_apps_per_window);
    try std.testing.expect(!prefs.forOutput("DP-1").running_apps_per_window);
    const encoded = try std.json.Stringify.valueAlloc(a, prefs, .{});
    try std.testing.expect((try parse(a, encoded)).bar.running_apps_per_window);
}

test "tray icon limit defaults, validates its range and supports output overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(u8, 4), (try parse(a, "{}")).bar.tray_max_icons);
    for ([_]u8{ 0, 1, 4, 32 }) |limit| {
        const original: Preferences = .{ .bar = .{ .tray_max_icons = limit } };
        const roundtrip = try parse(a, try std.json.Stringify.valueAlloc(a, original, .{}));
        try std.testing.expectEqual(limit, roundtrip.bar.tray_max_icons);
    }
    try std.testing.expectError(error.InvalidTrayIconLimit, parse(a, "{\"bar\":{\"tray_max_icons\":33}}"));
    try std.testing.expectError(error.InvalidTrayIconLimit, parse(a, "{\"outputs\":[{\"connector\":\"DP-1\",\"bar\":{\"tray_max_icons\":33}}]}"));
    for ([_][]const u8{ "-1", "256", "1.5", "true" }) |invalid| {
        const text = try std.fmt.allocPrint(a, "{{\"bar\":{{\"tray_max_icons\":{s}}}}}", .{invalid});
        if (parse(a, text)) |_| return error.InvalidTrayIconLimitAccepted else |_| {}
    }
    const prefs = try parse(a,
        \\{"bar":{"tray_max_icons":6},"outputs":[{"connector":"DP-1","bar":{"tray_max_icons":2}}]}
    );
    try std.testing.expectEqual(@as(u8, 6), prefs.forOutput("DP-2").tray_max_icons);
    try std.testing.expectEqual(@as(u8, 2), prefs.forOutput("DP-1").tray_max_icons);
    const encoded = try std.json.Stringify.valueAlloc(a, prefs, .{});
    try std.testing.expectEqual(@as(u8, 6), (try parse(a, encoded)).bar.tray_max_icons);
    const with_wallpaper = try parse(a,
        \\{"outputs":[{"connector":"DP-3","bar":{"tray_max_icons":3},"wallpaper":{"mode":"solid","color":"#141218"}}]}
    );
    try std.testing.expectEqual(@as(u8, 3), with_wallpaper.forOutput("DP-3").tray_max_icons);
}

test "media album art preference defaults off and supports output overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!(try parse(a, "{}")).bar.media_art);
    const prefs = try parse(a,
        \\{"bar":{"media_art":true},"outputs":[{"connector":"DP-1","bar":{"media_art":false}}]}
    );
    try std.testing.expect(prefs.forOutput("DP-2").media_art);
    try std.testing.expect(!prefs.forOutput("DP-1").media_art);
    const encoded = try std.json.Stringify.valueAlloc(a, prefs, .{});
    try std.testing.expect((try parse(a, encoded)).bar.media_art);
}

test "background provider defaults pearl, roundtrips skwd items and rejects incompatible fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try parse(a, "{}");
    try std.testing.expectEqual(BackgroundProvider.pearl, fresh.background.provider);
    try std.testing.expect(fresh.background.item == null);

    const static = try parse(a, "{\"background\":{\"provider\":\"skwd_wall_v2\",\"item\":{\"kind\":\"static\",\"path\":\"/p/a.png\",\"we_id\":\"\"}}}");
    try std.testing.expectEqual(BackgroundProvider.skwd_wall_v2, static.background.provider);
    try std.testing.expectEqualStrings("/p/a.png", static.background.item.?.path);
    const again = try parse(a, try std.json.Stringify.valueAlloc(a, static, .{}));
    try std.testing.expectEqualDeep(static.background, again.background);

    const video = try parse(a, "{\"background\":{\"provider\":\"skwd_wall_v2\",\"item\":{\"kind\":\"video\",\"path\":\"/p/a.mp4\",\"we_id\":\"\"}}}");
    try std.testing.expectEqual(@import("background_policy.zig").ItemKind.video, video.background.item.?.kind);
    const we = try parse(a, "{\"background\":{\"provider\":\"skwd_wall_v2\",\"item\":{\"kind\":\"we\",\"path\":\"\",\"we_id\":\"4242\"}}}");
    try std.testing.expectEqualStrings("4242", we.background.item.?.we_id);

    try std.testing.expectError(error.InvalidEnumTag, parse(a, "{\"background\":{\"provider\":\"skwd\"}}"));
    try std.testing.expectError(error.InvalidEnumTag, parse(a, "{\"background\":{\"item\":{\"kind\":\"gif\",\"path\":\"/p/a.png\"}}}"));
    try std.testing.expectError(error.InvalidBackgroundPath, parse(a, "{\"background\":{\"item\":{\"kind\":\"static\",\"path\":\"relative.png\"}}}"));
    try std.testing.expectError(error.InvalidBackgroundWeId, parse(a, "{\"background\":{\"item\":{\"kind\":\"we\",\"we_id\":\"../bad\"}}}"));
    try std.testing.expectError(error.IncompatibleBackgroundItem, parse(a, "{\"background\":{\"item\":{\"kind\":\"static\",\"path\":\"/p/a.png\",\"we_id\":\"42\"}}}"));

    // Recovery drops only the broken provider/item and keeps siblings.
    const broken_provider = try parseRecovering(a, "{\"font_size\":18,\"background\":{\"provider\":\"bogus\",\"item\":{\"kind\":\"static\",\"path\":\"/p/a.png\"}}}");
    try std.testing.expectEqual(@as(u8, 18), broken_provider.font_size);
    try std.testing.expectEqual(BackgroundProvider.pearl, broken_provider.background.provider);
    try std.testing.expectEqualStrings("/p/a.png", broken_provider.background.item.?.path);
    const broken_item = try parseRecovering(a, "{\"font_size\":18,\"background\":{\"provider\":\"skwd_wall_v2\",\"item\":{\"kind\":\"static\",\"path\":\"relative.png\"}}}");
    try std.testing.expectEqual(@as(u8, 18), broken_item.font_size);
    try std.testing.expectEqual(BackgroundProvider.skwd_wall_v2, broken_item.background.provider);
    try std.testing.expect(broken_item.background.item == null);
}
