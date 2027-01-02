//! Live per-output bar; callbacks carry opaque IDs, never workspace numbers/titles.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const glib = @import("glib2");
const object = @import("gobject2");
const Client = @import("../aqueous/client.zig").Client;
const workspace_policy = @import("workspace_policy.zig");
const policy = @import("policy.zig");
const sched_profiles = @import("../services/sched_profiles.zig");
const w = @import("libpearl").widgets;
const tr = @import("text.zig").tr;
const chargeState = @import("text.zig").chargeState;
const chargeEstimate = @import("text.zig").chargeEstimate;
const presentation = @import("../services/power_presentation.zig");
const network_presentation = @import("../services/network_presentation.zig");
const a = std.heap.c_allocator;
/// Matches the theme CSS; preferences at this value leave the theme in control.
const default_radius: u8 = 14;
const clocks = @import("clock_policy.zig");
const Clock = @import("clock_view.zig").View;
const Running = @import("running_apps.zig");
const pinboard_policy = @import("pinboard_policy.zig");
pub const Pane = enum { launcher_picker, running_apps, clipboard_capture, emoji, aqueous_settings, settings, launcher, calendar, control, notifications, media, tray, wallpapers, resources, scheduling, weather, kdeconnect };
pub const Event = union(enum) { running_apps: Running.Event, pane: Pane, settings: @import("settings_navigation.zig").Route, workspace: []const u8, keyboard, osk, overview, pinboard_toggle, window_switcher, toggle_theme, notes_board, notes_open_board, notes_new };
const Button = struct { owner: *Bar, event: Event, id: ?[]u8 = null };
/// Manager wiring the optional `dock` widget needs to behave like the
/// standalone dock: preferences, task matching, and the launcher picker.
pub const DockDeps = struct {
    preferences: *@import("../config/service.zig").Service,
    tasks: *@import("task_apps.zig").Store,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    choose_launcher: *const fn (*anyopaque, []const u8, @import("launcher_picker.zig").Request) anyerror!void,
    pinboard: ?*@import("../platform/wayland/pinboard.zig").Broker = null,
};
pub const Bar = struct {
    background_opacity: @import("bar_opacity.zig").Config = .{},
    background_css: ?*gtk.CssProvider = null,
    background_color: ?gdk.RGBA = null,
    radius: u8 = default_radius,
    radius_css: ?*gtk.CssProvider = null,
    launcher_icon: @import("../ui/components/launcher_icon.zig").Renderer = .{},
    host: *gtk.Box,
    tasks: *const @import("task_model.zig").Snapshot,
    app_index: *@import("apps.zig").Index,
    running_apps: ?*Running.Strip = null,
    audio_service: *@import("../services/audio.zig").Audio,
    power_service: *@import("../services/power.zig").Power,
    network_service: *@import("../services/network.zig").Network,
    bluetooth_service: *@import("../services/bluetooth.zig").Bluetooth,
    session_services: *@import("../services/session.zig").Session,
    plugins: ?*@import("../plugins/manager.zig").Manager = null,
    plugin_views: std.ArrayList(*@import("../plugins/view.zig").View) = .empty,
    tray: ?*@import("tray.zig").Bar = null,
    tray_placement: @import("tray.zig").Placement,
    dock_widget: ?*@import("dock.zig").Dock = null,
    dock_deps: ?DockDeps = null,
    resources: ?*@import("resource_view.zig").View = null,
    /// Geometry of the widget that last opened a pane, in bar-window coordinates.
    pane_anchor: ?struct { x: i32, y: i32, width: i32, height: i32 } = null,
    notification_label: ?*gtk.Label = null,
    media_label: ?*gtk.Label = null,
    /// Media widget glyph; swapped between the icon and the loaded album art.
    media_icon: ?*gtk.Image = null,
    media_art: bool = false,
    /// Viewer registration on the media service, held only while art is shown.
    media_art_viewing: bool = false,
    media_art_image: ?*@import("gdkpixbuf2").Pixbuf = null,
    network_label: ?*gtk.Label = null,
    /// Swapped between wired, wireless and offline glyphs as the link changes.
    network_icon: ?*gtk.Image = null,
    bluetooth_label: ?*gtk.Label = null,
    audio_label: ?*gtk.Label = null,
    /// Speaker glyph tracking mute state and volume level.
    audio_icon: ?*gtk.Image = null,
    battery_label: ?*gtk.Label = null,
    /// Swapped between level and charging glyphs as the charge state changes.
    battery_icon: ?*gtk.Image = null,
    scheduling_service: *@import("../services/scheduling.zig").Service,
    scheduler_label: ?*gtk.Label = null,
    /// Dot on the scheduler icon: running, starting or failed.
    scheduler_dot: ?*gtk.Widget = null,
    weather_service: ?*@import("../services/weather.zig").Service = null,
    notes_service: ?*@import("../notes/service.zig").Service = null,
    notes_widget: ?*@import("../notes/ui/bar_widget.zig").Widget = null,
    weather_icon: ?*gtk.Image = null,
    weather_label: ?*gtk.Label = null,
    /// Sun/moon glyph for the theme widget: moon while dark is active, sun
    /// while light is active. `theme_dark` is set by the manager, never here.
    theme_icon: ?*gtk.Image = null,
    theme_dark: bool = true,
    client: *Client,
    /// Pinboard protocol broker; null when the compositor does not advertise it.
    pinboard: ?*@import("../platform/wayland/pinboard.zig").Broker = null,
    output: []const u8,
    context: *anyopaque,
    action: *const fn (*anyopaque, Event) void,
    groups: [3][:0]u8,
    widgets: [@typeInfo(policy.Item).@"enum".field_names.len]?*gtk.Widget = @splat(null),
    handlers: std.ArrayList(*Button) = .empty,
    workspace_handlers: std.ArrayList(*Button) = .empty,
    workspace_hash: ?u64 = null,
    workspace_mode: workspace_policy.Mode = .large,
    cells_tight: bool = false,
    cell_tight_est: c_int = 0,
    cells_css: ?*gtk.CssProvider = null,
    resource_mode: @import("resource_model.zig").Mode = .icon,
    title: ?*gtk.Label = null,
    clock_views: std.ArrayList(Clock) = .empty,
    clock_arena: std.heap.ArenaAllocator = .init(a),
    clock_definitions: []const clocks.Definition = &.{},
    keyboard: ?*gtk.Label = null,
    /// Onscreen keyboard trigger. Enablement and visibility are owned by the
    /// manager through setOsk; update() never writes them.
    osk_button: ?*gtk.Button = null,
    islands: bool = true,
    sections: [3]?*gtk.Widget = @splat(null),
    vertical: bool = false,
    compact: bool = false,
    running_apps_per_window: bool = false,
    tray_max_icons: u8 = 4,
    length: i32 = 1280,
    thickness: i32 = 48,
    pub fn create(host: *gtk.Box, client: *Client, output: []const u8, tray_placement: @import("tray.zig").Placement, context: *anyopaque, action: @FieldType(Bar, "action"), audio: *@import("../services/audio.zig").Audio, power: *@import("../services/power.zig").Power, network: *@import("../services/network.zig").Network, bluetooth: *@import("../services/bluetooth.zig").Bluetooth, session: *@import("../services/session.zig").Session, plugins: ?*@import("../plugins/manager.zig").Manager, tasks: *const @import("task_model.zig").Snapshot, app_index: *@import("apps.zig").Index, scheduling: *@import("../services/scheduling.zig").Service, weather: ?*@import("../services/weather.zig").Service, notes_service: ?*@import("../notes/service.zig").Service) !*Bar {
        const self = try a.create(Bar);
        self.* = .{ .scheduling_service = scheduling, .notes_service = notes_service, .host = host, .tasks = tasks, .app_index = app_index, .plugins = plugins, .session_services = session, .tray_placement = tray_placement, .audio_service = audio, .power_service = power, .network_service = network, .bluetooth_service = bluetooth, .weather_service = weather, .client = client, .output = output, .context = context, .action = action, .groups = undefined };
        self.groups = .{ try a.dupeSentinel(u8, "launcher,workspaces,title", 0), try a.dupeSentinel(u8, "clock", 0), try a.dupeSentinel(u8, (policy.Groups{}).right, 0) };
        try self.build();
        return self;
    }
    pub fn destroy(self: *Bar) void {
        self.clear();
        if (self.background_css) |provider| {
            self.host.as(gtk.Widget).getStyleContext().removeProvider(provider.as(gtk.StyleProvider));
            provider.unref();
        }
        if (self.radius_css) |provider| {
            self.host.as(gtk.Widget).getStyleContext().removeProvider(provider.as(gtk.StyleProvider));
            provider.unref();
        }
        if (self.cells_css) |provider| provider.unref();
        self.launcher_icon.deinit();
        self.clock_arena.deinit();
        for (self.groups) |g| a.free(g);
        a.destroy(self);
    }
    fn freeHandlers(list: *std.ArrayList(*Button)) void {
        for (list.items) |b| {
            if (b.id) |id| a.free(id);
            a.destroy(b);
        }
        list.deinit(a);
        list.* = .empty;
    }
    fn clear(self: *Bar) void {
        self.pane_anchor = null;
        for (self.clock_views.items) |*view| view.deinit();
        self.clock_views.deinit(a);
        self.clock_views = .empty;
        self.launcher_icon.clearTargets();
        if (self.running_apps) |view| view.destroy();
        self.running_apps = null;
        for (self.plugin_views.items) |view| view.destroy();
        self.plugin_views.deinit(a);
        self.plugin_views = .empty;
        self.sections = @splat(null);
        if (self.tray) |tray| tray.destroy();
        self.tray = null;
        // Before the host children go: destroy() unparents the dock overlay.
        if (self.dock_widget) |dock| dock.destroy();
        self.dock_widget = null;
        if (self.resources) |view| view.destroy();
        self.resources = null;
        if (self.notes_widget) |widget| @import("../notes/ui/bar_widget.zig").destroy(widget);
        self.notes_widget = null;
        self.notification_label = null;
        self.media_label = null;
        if (self.media_art_viewing) {
            self.session_services.media.view(false);
            self.media_art_viewing = false;
        }
        self.media_icon = null;
        self.media_art_image = null;
        while (self.host.as(gtk.Widget).getFirstChild()) |child| self.host.remove(child);
        freeHandlers(&self.handlers);
        freeHandlers(&self.workspace_handlers);
        self.widgets = @splat(null);
        self.title = null;
        self.keyboard = null;
        self.osk_button = null;
        self.audio_label = null;
        self.audio_icon = null;
        self.battery_label = null;
        self.battery_icon = null;
        self.network_label = null;
        self.bluetooth_label = null;
        self.scheduler_label = null;
        self.scheduler_dot = null;
        self.weather_icon = null;
        self.weather_label = null;
        self.theme_icon = null;
        self.workspace_hash = null;
    }
    pub fn configure(self: *Bar, groups: policy.Groups, definitions: []const clocks.Definition) !void {
        try groups.validate();
        try clocks.validate(definitions, groups);
        var arena = std.heap.ArenaAllocator.init(a);
        var transferred = false;
        defer if (!transferred) arena.deinit();
        const alloc = arena.allocator();
        const owned = try alloc.alloc(clocks.Definition, definitions.len);
        for (definitions, owned) |d, *copy| {
            copy.* = d;
            copy.id = try alloc.dupe(u8, d.id);
            copy.timezone = try alloc.dupe(u8, d.timezone);
            copy.label = try alloc.dupe(u8, d.label);
        }
        var next: [3][:0]u8 = undefined;
        var count: usize = 0;
        errdefer for (next[0..count]) |v| a.free(v);
        for ([_][]const u8{ groups.left, groups.center, groups.right }, 0..) |g, i| {
            next[i] = try a.dupeSentinel(u8, g, 0);
            count += 1;
        }
        self.clear();
        self.clock_arena.deinit();
        self.clock_arena = arena;
        self.clock_definitions = owned;
        transferred = true;
        for (self.groups) |g| a.free(g);
        self.groups = next;
        count = 0;
        try self.build();
    }
    pub fn setWorkspaceMode(self: *Bar, mode: workspace_policy.Mode) void {
        if (self.workspace_mode == mode) return;
        self.workspace_mode = mode;
        self.workspace_hash = null;
        self.update();
    }
    /// The bar content hash carries this, so the manager rebuilds around it.
    pub fn setResourceMode(self: *Bar, mode: @import("resource_model.zig").Mode) void {
        self.resource_mode = mode;
    }
    /// Opt-in album art on the media widget. The bar only registers as an
    /// artwork viewer on the media service while the art is actually shown,
    /// so the icon-only default never triggers artwork loading.
    pub fn setMediaArt(self: *Bar, enabled: bool) void {
        if (self.media_art == enabled) return;
        self.media_art = enabled;
        self.syncMediaArt();
        self.update();
    }
    pub fn setTrayMaxIcons(self: *Bar, limit: u8) void {
        const bounded = @min(limit, 32);
        if (self.tray_max_icons == bounded) return;
        self.tray_max_icons = bounded;
        self.fit();
    }
    fn syncMediaArt(self: *Bar) void {
        const want = self.media_art and self.media_icon != null;
        if (want == self.media_art_viewing) return;
        self.session_services.media.view(want);
        self.media_art_viewing = want;
    }
    /// Tracks the active light/dark variant so the theme widget shows the moon
    /// while dark is active and the sun while light is active. The tooltip and
    /// accessible name describe the variant a click switches to.
    pub fn setThemeVariant(self: *Bar, dark: bool) void {
        self.theme_dark = dark;
        self.refreshTheme();
    }
    fn refreshTheme(self: *Bar) void {
        const widget = self.widgets[@backingInt(policy.Item.theme)] orelse return;
        if (self.theme_icon) |glyph| glyph.setFromIconName(if (self.theme_dark) "pearl-weather-clear-night-symbolic" else "pearl-weather-clear-symbolic");
        const tip = if (self.theme_dark) @import("i18n").dtr("pearl", "Switch to the light theme") else @import("i18n").dtr("pearl", "Switch to the dark theme");
        widget.setTooltipText(tip);
        w.name(widget, tip);
    }
    /// Onscreen keyboard trigger state; the manager is the only writer. Hidden
    /// and insensitive while the feature is disabled, `pearl-selected` while the
    /// tray is shown. Reapply after configure(), which rebuilds the button.
    pub fn setOsk(self: *Bar, enabled: bool, visible: bool) void {
        const widget = (self.osk_button orelse return).as(gtk.Widget);
        widget.setVisible(@intFromBool(enabled));
        widget.setSensitive(@intFromBool(enabled));
        if (visible) widget.addCssClass("pearl-selected") else widget.removeCssClass("pearl-selected");
    }
    /// Must be set before configure() when a group contains the `dock` widget.
    pub fn setDockDeps(self: *Bar, deps: DockDeps) void {
        self.dock_deps = deps;
    }
    pub fn setBackgroundOpacity(self: *Bar, config: @import("bar_opacity.zig").Config, color: gdk.RGBA) !void {
        const alpha = config.alpha();
        var resolved = color;
        resolved.f_alpha = alpha orelse 1;
        if (std.meta.eql(self.background_opacity, config) and (alpha == null or (self.background_color != null and std.meta.eql(self.background_color.?, resolved)))) return;
        if (alpha != null) {
            const css = try std.fmt.allocPrintSentinel(a, ".pearl-bar-panel:not(.pearl-islands), .pearl-island {{ background: rgba({d}, {d}, {d}, {d:.2}); }}", .{ @as(u8, @intFromFloat(@round(resolved.f_red * 255))), @as(u8, @intFromFloat(@round(resolved.f_green * 255))), @as(u8, @intFromFloat(@round(resolved.f_blue * 255))), resolved.f_alpha }, 0);
            defer a.free(css);
            if (self.background_css == null) {
                self.background_css = gtk.CssProvider.new();
                self.host.as(gtk.Widget).getStyleContext().addProvider(self.background_css.?.as(gtk.StyleProvider), 602);
                for (self.sections) |section| if (section) |widget| widget.getStyleContext().addProvider(self.background_css.?.as(gtk.StyleProvider), 602);
            }
            self.background_css.?.loadFromString(css);
        } else if (self.background_css) |provider| provider.loadFromString("");
        self.background_color = if (alpha != null) resolved else null;
        self.background_opacity = config;
    }
    /// Overrides the theme's 14px corner radius. The default injects nothing so
    /// community themes keep control; a custom value wins via provider priority.
    pub fn setBorderRadius(self: *Bar, radius: u8) !void {
        if (self.radius == radius) return;
        self.radius = radius;
        if (radius == default_radius) {
            if (self.radius_css) |provider| provider.loadFromString("");
            return;
        }
        const css = try std.fmt.allocPrintSentinel(a, ".pearl-bar-panel {{ border-radius: {0d}px; }} .pearl-island {{ border-radius: {0d}px; }} .pearl-bar-attached.pearl-bar-top, .pearl-bar-attached.pearl-bar-top .pearl-island {{ border-radius: 0 0 {0d}px {0d}px; }} .pearl-bar-attached.pearl-bar-bottom, .pearl-bar-attached.pearl-bar-bottom .pearl-island {{ border-radius: {0d}px {0d}px 0 0; }} .pearl-bar-attached.pearl-bar-left, .pearl-bar-attached.pearl-bar-left .pearl-island {{ border-radius: 0 {0d}px {0d}px 0; }} .pearl-bar-attached.pearl-bar-right, .pearl-bar-attached.pearl-bar-right .pearl-island {{ border-radius: {0d}px 0 0 {0d}px; }}", .{radius}, 0);
        defer a.free(css);
        if (self.radius_css == null) {
            self.radius_css = gtk.CssProvider.new();
            self.host.as(gtk.Widget).getStyleContext().addProvider(self.radius_css.?.as(gtk.StyleProvider), 602);
            for (self.sections) |section| if (section) |widget| widget.getStyleContext().addProvider(self.radius_css.?.as(gtk.StyleProvider), 602);
        }
        self.radius_css.?.loadFromString(css);
    }
    pub fn setIslands(self: *Bar, enabled: bool) void {
        if (self.islands != enabled) {
            self.islands = enabled;
            self.build() catch {};
        }
        self.styleIslands();
    }
    pub fn styleIslands(self: *Bar) void {
        const host = self.host.as(gtk.Widget);
        if (self.islands) {
            host.addCssClass("pearl-islands");
            host.removeCssClass("background");
        } else host.removeCssClass("pearl-islands");
        for (self.sections) |maybe| if (maybe) |section| {
            if (self.islands) {
                section.addCssClass("pearl-island");
                section.addCssClass("background");
            } else {
                section.removeCssClass("pearl-island");
                section.removeCssClass("background");
            }
        };
    }
    fn notesAction(context: *anyopaque, action: @import("../notes/ui/bar_widget.zig").Action) void {
        const self: *Bar = @ptrCast(@alignCast(context));
        self.action(self.context, switch (action) {
            .board => .notes_board,
            .open_board => .notes_open_board,
            .new => .notes_new,
        });
    }
    fn makeButton(self: *Bar, event: Event, icon: ?[*:0]const u8, text: [*:0]const u8, workspace: bool) !*gtk.Button {
        const b = try a.create(Button);
        errdefer a.destroy(b);
        b.* = .{ .owner = self, .event = event };
        if (event == .workspace) {
            b.id = try a.dupe(u8, event.workspace);
            b.event = .{ .workspace = b.id.? };
        }
        try (if (workspace) &self.workspace_handlers else &self.handlers).append(a, b);
        // Custom contents must start without a GtkButton label. An empty label
        // otherwise overrides the accessible name even after replacing its child.
        const button = if (icon) |symbol| w.iconButton(symbol, text) else if (text[0] == 0) gtk.Button.new() else gtk.Button.newWithLabel(text);
        _ = gtk.Button.signals.clicked.connect(button, *Button, clicked, b, .{});
        return button;
    }
    fn build(self: *Bar) !void {
        self.clear();
        if (self.vertical) self.host.as(gtk.Widget).addCssClass("pearl-bar-vertical") else self.host.as(gtk.Widget).removeCssClass("pearl-bar-vertical");
        self.host.as(gtk.Orientable).setOrientation(if (self.vertical) .vertical else .horizontal);
        self.host.setSpacing(8);
        const center = gtk.CenterBox.new();
        center.as(gtk.Orientable).setOrientation(if (self.vertical) .vertical else .horizontal);
        center.as(gtk.Widget).setHexpand(1);
        center.as(gtk.Widget).setVexpand(1);
        self.host.append(center.as(gtk.Widget));
        for (self.groups, 0..) |group, section| {
            const box = gtk.Box.new(if (self.vertical) .vertical else .horizontal, 4);
            self.sections[section] = if (group.len != 0) box.as(gtk.Widget) else null;
            if (self.background_css) |provider| box.as(gtk.Widget).getStyleContext().addProvider(provider.as(gtk.StyleProvider), 602);
            if (self.radius_css) |provider| box.as(gtk.Widget).getStyleContext().addProvider(provider.as(gtk.StyleProvider), 602);
            if (self.vertical) box.as(gtk.Widget).setVexpand(@intFromBool(!self.islands and section != 1)) else box.as(gtk.Widget).setHexpand(@intFromBool(!self.islands and section != 1));
            box.as(gtk.Widget).setHalign(if (self.vertical) .fill else if (section == 2) .end else .fill);
            box.as(gtk.Widget).setValign(if (self.vertical and section == 2) .end else .fill);
            switch (section) {
                0 => center.setStartWidget(box.as(gtk.Widget)),
                1 => center.setCenterWidget(box.as(gtk.Widget)),
                2 => center.setEndWidget(box.as(gtk.Widget)),
                else => unreachable,
            }
            var parts = std.mem.splitScalar(u8, group, ',');
            while (parts.next()) |part| {
                if (std.mem.startsWith(u8, part, "plugin:") and @import("../plugins/model.zig").reference(part)) {
                    if (self.plugins) |manager| {
                        const host = gtk.Box.new(if (self.vertical) .vertical else .horizontal, 4);
                        const viewport = gtk.ScrolledWindow.new();
                        viewport.setPolicy(.external, .external);
                        viewport.setPropagateNaturalWidth(1);
                        viewport.setPropagateNaturalHeight(1);
                        viewport.setMaxContentWidth(if (self.vertical) 128 else 192);
                        viewport.setMaxContentHeight(if (self.vertical) 192 else 128);
                        viewport.setChild(host.as(gtk.Widget));
                        box.append(viewport.as(gtk.Widget));
                        const view = try @import("../plugins/view.zig").View.create(host, manager, part[7 .. part.len - 5], false);
                        try self.plugin_views.append(a, view);
                    }
                    continue;
                }
                if (clocks.reference(part)) |id| {
                    const definition = clocks.find(self.clock_definitions, id) orelse continue;
                    const button = try self.makeButton(.{ .pane = .calendar }, null, "", false);
                    box.append(button.as(gtk.Widget));
                    button.as(gtk.Widget).addCssClass("pearl-bar-item");
                    try self.clock_views.ensureUnusedCapacity(a, 1);
                    self.clock_views.appendAssumeCapacity(Clock.create(button, definition, part, self.vertical));
                    continue;
                }
                const item = std.meta.stringToEnum(policy.Item, part) orelse continue;
                const widget: *gtk.Widget = switch (item) {
                    .running_apps => blk: {
                        const host = gtk.Box.new(if (self.vertical) .vertical else .horizontal, 2);
                        self.running_apps = try Running.Strip.create(host, self.tasks, self.app_index, self.client, self.vertical, self, runningAction);
                        break :blk host.as(gtk.Widget);
                    },
                    .dock => blk: {
                        const host = gtk.Box.new(if (self.vertical) .vertical else .horizontal, 2);
                        if (self.dock_deps) |deps| {
                            const dock = try @import("dock.zig").Dock.createEmbedded(host, self.client, self.app_index, deps.tasks, deps.preferences, self.output, deps.context, deps.changed);
                            dock.choose_launcher = deps.choose_launcher;
                            dock.pinboard = deps.pinboard;
                            self.dock_widget = dock;
                        }
                        break :blk host.as(gtk.Widget);
                    },
                    .tray => blk: {
                        const tray_host = gtk.Box.new(if (self.vertical) .vertical else .horizontal, 2);
                        self.tray = try @import("tray.zig").Bar.create(tray_host, &self.session_services.tray, self.tray_placement, self, openTray);
                        break :blk tray_host.as(gtk.Widget);
                    },
                    .resources => blk: {
                        const resources = @import("resource_view.zig");
                        const button = if (self.resource_mode == .icon)
                            try self.makeButton(.{ .pane = .resources }, "pearl-utilities-system-monitor-symbolic", @import("i18n").dtr("pearl", "Resource monitor"), false)
                        else
                            try self.makeButton(.{ .pane = .resources }, null, "", false);
                        self.resources = try resources.View.create(button, self.vertical, self.resource_mode);
                        break :blk button.as(gtk.Widget);
                    },
                    .notifications, .media => blk: {
                        const button = try self.makeButton(.{ .pane = if (item == .media) .media else .notifications }, null, "", false);
                        const content = gtk.Box.new(if (self.vertical) .vertical else .horizontal, if (self.vertical) 0 else 4);
                        const glyph = w.icon(if (item == .media) "pearl-media-symbolic" else "pearl-notifications-symbolic");
                        if (item == .media) self.media_icon = glyph;
                        content.append(glyph.as(gtk.Widget));
                        const label = gtk.Label.new("");
                        label.setEllipsize(.end);
                        label.setMaxWidthChars(if (self.vertical) 2 else if (item == .media) 16 else 4);
                        if (self.vertical) label.as(gtk.Widget).addCssClass("pearl-bar-value");
                        content.append(label.as(gtk.Widget));
                        button.setChild(content.as(gtk.Widget));
                        if (item == .media) self.media_label = label else self.notification_label = label;
                        w.name(button.as(gtk.Widget), if (item == .media) @import("i18n").dtr("pearl", "Media") else @import("i18n").dtr("pearl", "Notifications"));
                        break :blk button.as(gtk.Widget);
                    },
                    .weather => blk: {
                        const button = try self.makeButton(.{ .pane = .weather }, null, "", false);
                        const content = gtk.Box.new(if (self.vertical) .vertical else .horizontal, if (self.vertical) 0 else 4);
                        const glyph = w.icon("pearl-weather-clear-symbolic");
                        self.weather_icon = glyph;
                        content.append(glyph.as(gtk.Widget));
                        const label = gtk.Label.new("");
                        if (self.vertical) {
                            label.setEllipsize(.end);
                            label.setMaxWidthChars(3);
                            label.as(gtk.Widget).addCssClass("pearl-bar-value");
                        }
                        content.append(label.as(gtk.Widget));
                        self.weather_label = label;
                        button.setChild(content.as(gtk.Widget));
                        w.name(button.as(gtk.Widget), @import("i18n").dtr("pearl", "Weather"));
                        break :blk button.as(gtk.Widget);
                    },
                    .launcher => blk: {
                        const button = try self.makeButton(.{ .pane = .launcher }, @import("launcher_icon_policy.zig").default_icon, @import("i18n").dtr("pearl", "Applications"), false);
                        button.setChild((try self.launcher_icon.image(20)).as(gtk.Widget));
                        break :blk button.as(gtk.Widget);
                    },
                    .window_switcher => (try self.makeButton(.window_switcher, "pearl-window-switcher-symbolic", @import("i18n").dtr("pearl", "Cycle windows"), false)).as(gtk.Widget),
                    .overview => (try self.makeButton(.overview, "pearl-view-grid-symbolic", @import("i18n").dtr("pearl", "Overview"), false)).as(gtk.Widget),
                    .pinboard => (try self.makeButton(.pinboard_toggle, "pearl-window-symbolic", @import("i18n").dtr("pearl", "Pinboard"), false)).as(gtk.Widget),
                    .kdeconnect => (try self.makeButton(.{ .pane = .kdeconnect }, "pearl-phone-symbolic", @import("i18n").dtr("pearl", "Phone Connection"), false)).as(gtk.Widget),
                    .clipboard => (try self.makeButton(.{ .pane = .clipboard_capture }, "pearl-edit-copy-symbolic", @import("i18n").dtr("pearl", "Clipboard & capture"), false)).as(gtk.Widget),
                    .emoji => (try self.makeButton(.{ .pane = .emoji }, "pearl-face-smile-symbolic", @import("i18n").dtr("pearl", "Emoji"), false)).as(gtk.Widget),
                    .wallpaper => (try self.makeButton(.{ .pane = .wallpapers }, "pearl-image-symbolic", @import("i18n").dtr("pearl", "Wallpaper"), false)).as(gtk.Widget),
                    .control => (try self.makeButton(.{ .settings = .overview }, "pearl-emblem-system-symbolic", @import("i18n").dtr("pearl", "Open settings Overview"), false)).as(gtk.Widget),
                    .theme => blk: {
                        const button = try self.makeButton(.toggle_theme, null, "", false);
                        const glyph = w.icon(if (self.theme_dark) "pearl-weather-clear-night-symbolic" else "pearl-weather-clear-symbolic");
                        self.theme_icon = glyph;
                        button.setChild(glyph.as(gtk.Widget));
                        break :blk button.as(gtk.Widget);
                    },
                    .sticky_notes => blk: {
                        const ns = self.notes_service orelse break :blk gtk.Box.new(.horizontal, 0).as(gtk.Widget);
                        const widget = try @import("../notes/ui/bar_widget.zig").create(self.vertical, self, notesAction);
                        self.notes_widget = widget;
                        widget.setSummary(if (ns.started) ns.core.summary() else .{}, @import("../notes/ui/common.zig").now());
                        break :blk widget.root();
                    },
                    .clock => unreachable,
                    .audio, .battery, .network, .bluetooth, .scheduler => blk: {
                        const button = try self.makeButton(if (item == .scheduler) .{ .pane = .scheduling } else .{ .settings = switch (item) {
                            .audio => .sound,
                            .battery => .power,
                            .network => .network,
                            .bluetooth => .bluetooth,
                            else => unreachable,
                        } }, null, "", false);
                        const content = gtk.Box.new(if (self.vertical) .vertical else .horizontal, if (self.vertical) 0 else 4);
                        const glyph = w.icon(switch (item) {
                            .audio => "pearl-audio-volume-high-symbolic",
                            .battery => "pearl-battery-symbolic",
                            .network => network_presentation.icon(self.network_service),
                            .bluetooth => "pearl-bluetooth-active-symbolic",
                            .scheduler => "pearl-scheduler-symbolic",
                            else => unreachable,
                        });
                        if (item == .battery) self.battery_icon = glyph;
                        if (item == .audio) self.audio_icon = glyph;
                        if (item == .network) self.network_icon = glyph;
                        const symbol = glyph.as(gtk.Widget);
                        if (item == .scheduler) {
                            // Right-click opens the profiles in Settings.
                            const edit = try a.create(Button);
                            edit.* = .{ .owner = self, .event = .{ .settings = .system } };
                            try self.handlers.append(a, edit);
                            const secondary = gtk.GestureClick.new();
                            secondary.as(gtk.GestureSingle).setButton(3);
                            _ = gtk.GestureClick.signals.pressed.connect(secondary, *Button, secondaryClicked, edit, .{});
                            button.as(gtk.Widget).addController(secondary.as(gtk.EventController));
                            const overlay = gtk.Overlay.new();
                            overlay.setChild(symbol);
                            const dot = gtk.Box.new(.horizontal, 0).as(gtk.Widget);
                            dot.addCssClass("pearl-status-dot");
                            dot.setHalign(.end);
                            dot.setValign(.end);
                            dot.setCanTarget(0);
                            dot.setVisible(0);
                            overlay.addOverlay(dot);
                            self.scheduler_dot = dot;
                            content.append(overlay.as(gtk.Widget));
                        } else content.append(symbol);
                        const label = gtk.Label.new("");
                        if (self.vertical) {
                            label.setEllipsize(.end);
                            label.setMaxWidthChars(3);
                            label.as(gtk.Widget).addCssClass("pearl-bar-value");
                        }
                        content.append(label.as(gtk.Widget));
                        switch (item) {
                            .audio => self.audio_label = label,
                            .battery => self.battery_label = label,
                            .network => self.network_label = label,
                            .bluetooth => self.bluetooth_label = label,
                            .scheduler => self.scheduler_label = label,
                            else => unreachable,
                        }
                        button.setChild(content.as(gtk.Widget));
                        break :blk button.as(gtk.Widget);
                    },
                    .keyboard => blk: {
                        const button = try self.makeButton(.keyboard, null, "", false);
                        button.as(gtk.Widget).setTooltipText(@import("i18n").dtr("pearl", "Switch keyboard layout"));
                        self.keyboard = gtk.Label.new("");
                        self.keyboard.?.setEllipsize(.end);
                        self.keyboard.?.setMaxWidthChars(if (self.vertical) 2 else 14);
                        button.setChild(self.keyboard.?.as(gtk.Widget));
                        break :blk button.as(gtk.Widget);
                    },
                    .osk => blk: {
                        const button = try self.makeButton(.osk, "pearl-keyboard-symbolic", @import("i18n").dtr("pearl", "Show onscreen keyboard"), false);
                        self.osk_button = button;
                        break :blk button.as(gtk.Widget);
                    },
                    .title => blk: {
                        const title = gtk.Label.new("");
                        title.setXalign(0);
                        title.setEllipsize(.end);
                        title.setMaxWidthChars(28);
                        title.as(gtk.Widget).setHexpand(@intFromBool(!self.islands));
                        title.as(gtk.Widget).setMarginStart(8);
                        self.title = title;
                        break :blk title.as(gtk.Widget);
                    },
                    .workspaces => blk: {
                        const grid = gtk.Grid.new();
                        grid.setColumnSpacing(2);
                        grid.setRowSpacing(2);
                        grid.setColumnHomogeneous(1);
                        grid.setRowHomogeneous(1);
                        break :blk grid.as(gtk.Widget);
                    },
                };
                widget.addCssClass("pearl-bar-item");
                self.widgets[@backingInt(item)] = widget;
                box.append(widget);
            }
        }
        self.syncMediaArt();
        self.update();
        self.tick();
        self.styleIslands();
        self.fit();
    }
    pub fn geometry(self: *Bar, vertical: bool, length: i32) void {
        self.length = length;
        const compact = length < 1000;
        if (self.vertical != vertical) {
            self.vertical = vertical;
            self.compact = compact;
            self.cells_tight = false;
            if (self.cells_css) |provider| provider.loadFromString("");
            self.build() catch {};
        }
        if (self.compact != compact) {
            self.compact = compact;
            self.fit();
        }
        self.layoutWorkspaces();
        self.fitTasks();
    }
    fn fit(self: *Bar) void {
        if (self.tray) |tray| tray.setLimit(@as(usize, self.tray_max_icons));
        if (self.media_label) |label| label.as(gtk.Widget).setVisible(@intFromBool(!self.compact and !self.vertical));
        if (self.widgets[@backingInt(policy.Item.title)]) |v| v.setVisible(@intFromBool(!self.compact and !self.vertical));
        if (self.widgets[@backingInt(policy.Item.overview)]) |v| v.setVisible(@intFromBool(!self.compact));
        self.layoutWorkspaces();
        // Primary controls survive; overview also lives in the control center.
    }
    fn runningAction(data: *anyopaque, event: Running.Event) void {
        const self: *Bar = @ptrCast(@alignCast(data));
        self.action(self.context, .{ .running_apps = event });
    }
    /// Unwrapped width of the workspaces grid. `layoutWorkspaces` wraps that grid
    /// into the width left beside its siblings, so measuring the wrapped grid here
    /// would let the strip's own width decide the budget it is derived from.
    fn workspaceSpan(grid: *gtk.Widget, orientation: gtk.Orientation) c_int {
        var cell: c_int = 0;
        var count: c_int = 0;
        var child = grid.getFirstChild();
        while (child) |widget| : (child = widget.getNextSibling()) {
            var natural: c_int = 0;
            widget.measure(orientation, -1, null, &natural, null, null);
            cell = @max(cell, natural);
            count += 1;
        }
        return count * (cell + 2);
    }
    /// Items whose label carries live text and ellipsizes. Their natural width
    /// follows the content, so budgeting them at natural makes the wrap decision,
    /// and with it the bar height and the exclusive zone, move on every update.
    fn liveText(self: *Bar, widget: *gtk.Widget) bool {
        inline for (.{ policy.Item.title, policy.Item.keyboard, policy.Item.media, policy.Item.notifications }) |item| {
            if (self.widgets[@backingInt(item)]) |candidate| if (candidate == widget) return true;
        }
        return false;
    }
    fn fitTasks(self: *Bar) void {
        const view = self.running_apps orelse return;
        view.compact = self.thickness < 40;
        view.per_window = self.running_apps_per_window;
        const orientation: gtk.Orientation = if (self.vertical) .vertical else .horizontal;
        const grid = self.widgets[@backingInt(policy.Item.workspaces)];
        var used: c_int = 64;
        for (self.sections) |maybe| if (maybe) |section| {
            var child = section.getFirstChild();
            while (child) |widget| : (child = widget.getNextSibling()) {
                if (widget == view.host.as(gtk.Widget) or widget.getVisible() == 0) continue;
                if (grid != null and widget == grid.?) {
                    used += workspaceSpan(widget, orientation);
                    continue;
                }
                var minimum: c_int = 0;
                var natural: c_int = 0;
                widget.measure(orientation, -1, &minimum, &natural, null, null);
                used += (if (self.liveText(widget)) minimum else natural) + 4;
            }
        };
        var cell: c_int = 40;
        var child = view.host.as(gtk.Widget).getFirstChild();
        while (child) |widget| : (child = widget.getNextSibling()) {
            var natural: c_int = 0;
            widget.measure(orientation, -1, null, &natural, null, null);
            cell = @max(cell, natural);
        }
        view.slots = @intCast(@max(1, @divTrunc(self.length - used, cell + 2)));
        view.update() catch {};
        // An otherwise empty island must not reserve a blank input/blur region.
        for (self.sections) |maybe| if (maybe) |section| {
            var visible = false;
            child = section.getFirstChild();
            while (child) |widget| : (child = widget.getNextSibling()) {
                visible = visible or widget.getVisible() != 0;
            }
            section.setVisible(@intFromBool(visible));
        };
    }
    fn openTray(data: *anyopaque, widget: *gtk.Widget) void {
        const self: *Bar = @ptrCast(@alignCast(data));
        self.recordPaneAnchor(widget);
        self.action(self.context, .{ .pane = .tray });
    }
    pub fn update(self: *Bar) void {
        self.refreshTheme();
        if (self.widgets[@backingInt(policy.Item.window_switcher)]) |widget| {
            const all = self.client.capabilities.global_window_switcher_v1;
            const n = @import("window_switcher.zig").count(&self.client.model, self.output, all);
            const supported = all or self.client.capabilities.workspace_switcher_v1;
            widget.setSensitive(@intFromBool(supported and (if (all) n > 0 else n > 1)));
            var buffer: [160]u8 = undefined;
            const title = if (!supported) @import("i18n").dtr("pearl", "Cycle windows requires updated Aqueous") else if (all) (if (n == 0) @import("i18n").dtr("pearl", "No open windows") else std.mem.printSentinel(&buffer, "{s} · {d}", .{ @import("i18n").dtr("pearl", "Cycle windows across all workspaces and displays"), n }, 0) catch "Cycle windows") else if (n == 0) @import("i18n").dtr("pearl", "No open windows on this workspace") else if (n == 1) @import("i18n").dtr("pearl", "Only window on this workspace") else std.mem.printSentinel(&buffer, "{s} · {d}", .{ @import("i18n").dtr("pearl", "Cycle windows on this workspace"), n }, 0) catch "Cycle windows";
            widget.setTooltipText(title);
            w.name(widget, title);
        }
        if (self.widgets[@backingInt(policy.Item.pinboard)]) |widget| {
            const broker = self.pinboard;
            const state = pinboard_policy.button(broker != null and broker.?.ready(), broker != null and broker.?.pinnedId() != null, if (broker) |b| b.shownState() else null);
            widget.setVisible(@intFromBool(state.visible));
            widget.setSensitive(@intFromBool(state.sensitive));
            if (state.active) widget.addCssClass("pearl-pinboard-shown") else widget.removeCssClass("pearl-pinboard-shown");
            const title = switch (state.tooltip) {
                .unavailable, .pending => @import("i18n").dtr("pearl", "Pinboard"),
                .empty => @import("i18n").dtr("pearl", "Pinboard · no window pinned"),
                .show => @import("i18n").dtr("pearl", "Show pinboard"),
                .hide => @import("i18n").dtr("pearl", "Hide pinboard"),
            };
            widget.setTooltipText(title);
            w.name(widget, title);
        }
        for (self.plugin_views.items) |view| view.update();
        if (self.tray) |tray| tray.update();
        if (self.notification_label) |label| {
            var count: usize = 0;
            for (&self.session_services.notifications.model.records) |*r| if (r.id != 0) {
                count += 1;
            };
            var buf: [20]u8 = undefined;
            label.setText(std.mem.printSentinel(&buf, "{s}{d}", .{ if (self.session_services.notifications.model.dnd) "− " else "", count }, 0) catch "");
        }
        if (self.media_label) |label| label.setText(if (self.session_services.media.current()) |p| p.title.z() else "");
        if (self.media_icon) |glyph| {
            // Opt-in album art; until it loads (or with the toggle off) the
            // widget keeps its symbolic icon.
            const image = if (self.media_art) self.session_services.media.art.image else null;
            if (image != self.media_art_image) {
                self.media_art_image = image;
                if (image) |art| glyph.setFromPixbuf(art) else glyph.setFromIconName("pearl-media-symbolic");
            }
        }
        var service_buffer: [256]u8 = undefined;
        if (self.audio_label) |label| {
            const device = self.audio_service.default(.sink);
            label.setText(if (device) |d| if (d.mute) @import("i18n").dtr("pearl", "Muted") else std.mem.printSentinel(&service_buffer, "{d}%", .{d.volume}, 0) catch "" else @import("i18n").dtr("pearl", "—"));
            if (self.audio_icon) |glyph| {
                if (device) |d| glyph.setFromIconName(w.volumeSymbol(self.audio_service.desiredMute(d.key), d.volume));
            }
            const widget = self.widgets[@backingInt(policy.Item.audio)].?;
            var detail: [768]u8 = undefined;
            serviceName(widget, @import("i18n").dtr("pearl", "Open Sound controls"), if (device) |d| std.mem.printSentinel(&detail, "{s} · {s}", .{ d.label.slice(), std.mem.span(label.getText()) }, 0) catch d.label.z() else @import("i18n").dtr("pearl", "Audio unavailable"));
        }
        if (self.battery_label) |label| {
            const power = self.power_service;
            // An unmeasured charge is shown as absent, never as a fabricated 0%.
            const percent = if (power.percentage_valid) power.percentage else null;
            label.setText(if (percent) |n| std.mem.printSentinel(&service_buffer, "{d:.0}%", .{n}, 0) catch "—" else @import("i18n").dtr("pearl", "—"));
            if (self.battery_icon) |glyph| glyph.setFromIconName(presentation.icon(power.battery_state, percent));
            const widget = self.widgets[@backingInt(policy.Item.battery)].?;
            // Sticky presence: a transient UPower loss keeps the indicator, and a
            // machine that never reported a battery still never grows one.
            widget.setVisible(@intFromBool(power.battery_observed));
            var detail: [320]u8 = undefined;
            var estimate_buffer: [128]u8 = undefined;
            const estimate = chargeEstimate(power.battery_state, power.time_to_empty, power.time_to_full, &estimate_buffer);
            serviceName(widget, @import("i18n").dtr("pearl", "Open Power controls"), if (estimate) |e| std.mem.printSentinel(&detail, "{s} · {s} · {s}", .{ std.mem.span(label.getText()), chargeState(power.battery_state), e }, 0) catch "" else std.mem.printSentinel(&detail, "{s} · {s}", .{ std.mem.span(label.getText()), chargeState(power.battery_state) }, 0) catch "");
        }
        if (self.scheduler_label) |label| {
            const service = self.scheduling_service;
            const profile: ?sched_profiles.Profile = service.profile(service.status.profile);
            const name = if (profile) |value| value.label else "";
            label.setText(switch (service.status.kind) {
                .running, .off => std.mem.printSentinel(&service_buffer, "{s}", .{if (profile) |value| value.label else @import("i18n").dtr("pearl", "Default")}, 0) catch "",
                .starting => @import("i18n").dtr("pearl", "..."),
                .stopped => @import("i18n").dtr("pearl", "Stopped"),
                .failed => @import("i18n").dtr("pearl", "Failed"),
                .custom => @import("i18n").dtr("pearl", "Custom"),
                .unavailable => @import("i18n").dtr("pearl", "-"),
            });
            const widget = self.widgets[@backingInt(policy.Item.scheduler)].?;
            // Hidden without scxcli, sched_ext support or scx.service.
            widget.setVisible(@intFromBool(service.configured() and service.status.kind != .unavailable));
            var detail: [512]u8 = undefined;
            serviceName(widget, @import("i18n").dtr("pearl", "Open CPU scheduler profiles"), if (service.status.kind == .running) std.mem.printSentinel(&detail, "{s} - {s}", .{ name, service.describe(&service_buffer) }, 0) catch "" else service.describe(&detail));
            if (self.scheduler_dot) |dot| {
                // Red after a fallback to Default, until a profile is chosen;
                // amber while starting, stopped or a scheduler outside the profiles runs.
                const state: ?[:0]const u8 = if (service.applying != null or service.status.stale) "pearl-status-pending" else if (service.notice != .none) "pearl-status-failed" else switch (service.status.kind) {
                    .running => "pearl-status-ok",
                    .starting, .stopped, .custom => "pearl-status-pending",
                    .failed => "pearl-status-failed",
                    else => null,
                };
                for ([_][:0]const u8{ "pearl-status-ok", "pearl-status-pending", "pearl-status-failed" }) |class| dot.removeCssClass(class);
                if (state) |class| dot.addCssClass(class);
                dot.setVisible(@intFromBool(state != null));
            }
        }
        if (self.network_label) |label| {
            const n = self.network_service;
            if (self.network_icon) |glyph| glyph.setFromIconName(network_presentation.icon(n));
            var connected = false;
            for (n.devices[0..n.device_count]) |dev| if (dev.state == 100) {
                connected = true;
            };
            label.setText(if (n.peer.snapshot == null) @import("i18n").dtr("pearl", "—") else if (n.pending) @import("i18n").dtr("pearl", "…") else if (connected) @import("i18n").dtr("pearl", "On") else if (n.enabled) @import("i18n").dtr("pearl", "Wi-Fi") else @import("i18n").dtr("pearl", "Off"));
            const widget = self.widgets[@backingInt(policy.Item.network)].?;
            serviceName(widget, @import("i18n").dtr("pearl", "Open Network controls"), if (n.peer.snapshot == null) @import("i18n").dtr("pearl", "Network unavailable") else if (n.pending) @import("i18n").dtr("pearl", "Connecting…") else if (connected) @import("i18n").dtr("pearl", "Connected") else if (n.enabled) @import("i18n").dtr("pearl", "Wi-Fi on") else @import("i18n").dtr("pearl", "Wi-Fi off"));
        }
        if (self.bluetooth_label) |label| {
            const b = self.bluetooth_service;
            var connected: usize = 0;
            for (b.devices[0..b.device_count]) |dev| if (dev.connected) {
                connected += 1;
            };
            label.setText(if (b.peer.snapshot == null) @import("i18n").dtr("pearl", "—") else std.mem.printSentinel(&service_buffer, "{d}", .{connected}, 0) catch "");
            const widget = self.widgets[@backingInt(policy.Item.bluetooth)].?;
            var powered = false;
            for (b.adapters[0..b.adapter_count]) |adapter| powered = powered or adapter.powered;
            var detail: [128]u8 = undefined;
            serviceName(widget, @import("i18n").dtr("pearl", "Open Bluetooth controls"), if (b.peer.snapshot == null) @import("i18n").dtr("pearl", "Bluetooth unavailable") else if (!powered) @import("i18n").dtr("pearl", "Bluetooth off") else std.mem.printSentinel(&detail, "{s} · {d} {s}", .{ @import("i18n").dtr("pearl", "Bluetooth on"), connected, @import("i18n").dtr("pearl", "connected") }, 0) catch "");
        }
        if (self.weather_label) |label| if (self.weather_service) |weather| {
            const widget = self.widgets[@backingInt(policy.Item.weather)].?;
            const action = @import("i18n").dtr("pearl", "Open weather forecast");
            var detail: [384]u8 = undefined;
            if (weather.snapshot) |forecast| {
                const snapshot = forecast.current;
                // An unfetched temperature is shown as pending, never invented.
                label.setText(std.mem.printSentinel(&service_buffer, "{d:.0}°", .{snapshot.temperature}, 0) catch "");
                if (self.weather_icon) |glyph| glyph.setFromIconName(@import("weather_policy.zig").icon(snapshot.code, !snapshot.is_day));
                serviceName(widget, action, std.mem.printSentinel(&detail, "{s} · {s} · {s}", .{ weather.config.location, @import("weather_policy.zig").condition(snapshot.code), std.mem.span(label.getText()) }, 0) catch "");
            } else {
                if (self.weather_icon) |glyph| glyph.setFromIconName("pearl-weather-clear-symbolic");
                label.setText(if (weather.failed) @import("i18n").dtr("pearl", "—") else @import("i18n").dtr("pearl", "…"));
                serviceName(widget, action, if (weather.failed) @import("i18n").dtr("pearl", "Weather unavailable") else @import("i18n").dtr("pearl", "Fetching weather…"));
            }
        };
        const focus = self.client.model.focus(null) catch null;
        if (self.title) |label| {
            const title: []const u8 = if (focus) |f| blk: {
                if (f.seat.focus_kind == .window) if (f.window) |window| if (window.output) |output| if (std.mem.eql(u8, output, self.output)) break :blk window.title orelse window.app_id orelse "";
                break :blk if (f.seat.focus_kind == .layer_surface) "Pearl" else @import("i18n").dtr("pearl", "Desktop");
            } else @import("i18n").dtr("pearl", "Desktop");
            const text = a.dupeSentinel(u8, title, 0) catch return;
            defer a.free(text);
            label.setText(text);
            label.as(gtk.Widget).setTooltipText(text);
        }
        if (self.keyboard) |label| {
            const keyboard = if (focus) |f| f.keyboard else null;
            const layout = if (keyboard) |k| if (k.layouts.len > 0) k.layouts[k.index] else "" else "";
            // A virtual keyboard can publish an empty layout name; show the same
            // placeholder as for a missing keyboard instead of an empty control.
            const text = if (layout.len != 0) layout else "—";
            const value = a.dupeSentinel(u8, text, 0) catch return;
            defer a.free(value);
            if (self.vertical) {
                // Keep a compact language indicator; the full layout stays in
                // the tooltip and accessible name, including non-Latin names.
                var short: [9:0]u8 = @splat(0);
                var utf8 = (std.unicode.Utf8View.init(text) catch return).iterator();
                const prefix = utf8.peek(2);
                for (prefix, 0..) |byte, i| short[i] = std.ascii.toUpper(byte);
                label.setText(&short);
            } else label.setText(value);
            self.widgets[@backingInt(policy.Item.keyboard)].?.setTooltipText(value);
            w.name(self.widgets[@backingInt(policy.Item.keyboard)].?, value);
            self.widgets[@backingInt(policy.Item.keyboard)].?.setSensitive(@intFromBool(keyboard != null and self.client.capabilities.keyboard));
        }
        if (self.widgets[@backingInt(policy.Item.workspaces)]) |host| {
            const list = self.client.model.workspaces(a, self.output) catch return;
            defer a.free(list);
            const active = self.client.model.activeWorkspace(self.output);
            var active_index: ?usize = null;
            if (active) |current| for (list, 0..) |ws, i| {
                if (std.mem.eql(u8, ws.id, current.id)) {
                    active_index = i;
                    break;
                }
            };
            const range = workspace_policy.visibleRange(list.len, active_index, self.workspace_mode);
            const visible = list[range.start..range.end];
            var hash = std.hash.Wyhash.init(0);
            hash.update(@tagName(self.workspace_mode));
            if (active) |current| std.hash.autoHashStrat(&hash, current.id, .Deep);
            for (visible) |ws| {
                std.hash.autoHashStrat(&hash, ws.id, .Deep);
                std.hash.autoHashStrat(&hash, ws.name, .Deep);
                std.hash.autoHash(&hash, ws.number);
                hash.update(&.{ @intFromBool(ws.active), @intFromBool(ws.urgent), @intFromBool(self.occupied(ws.id)) });
            }
            const value = hash.final();
            if (self.workspace_hash == null or value != self.workspace_hash.?) {
                self.workspace_hash = value;
                const box = object.ext.cast(gtk.Grid, host).?;
                while (host.getFirstChild()) |child| box.remove(child);
                freeHandlers(&self.workspace_handlers);
                for (visible, 0..) |ws, i| {
                    var buffer: [20]u8 = undefined;
                    const number = std.mem.printSentinel(&buffer, "{d}", .{ws.number}, 0) catch unreachable;
                    const button = self.makeButton(.{ .workspace = ws.id }, null, number, true) catch continue;
                    const tooltip = std.fmt.allocPrintSentinel(a, "{s} · {s}", .{ ws.name, ws.id }, 0) catch continue;
                    defer a.free(tooltip);
                    button.as(gtk.Widget).setTooltipText(tooltip);
                    w.name(button.as(gtk.Widget), tooltip);
                    button.as(gtk.Widget).addCssClass(if (ws.active) "pearl-workspace-active" else "pearl-workspace");
                    if (self.cells_css) |provider| button.as(gtk.Widget).getStyleContext().addProvider(provider.as(gtk.StyleProvider), 602);
                    if (ws.urgent) button.as(gtk.Widget).addCssClass("pearl-urgent");
                    if (self.occupied(ws.id)) button.as(gtk.Widget).addCssClass("pearl-workspace-occupied");
                    button.as(gtk.Widget).setValign(.center);
                    box.attach(button.as(gtk.Widget), @intCast(i), 0, 1, 1);
                }
            }
        }
        self.layoutWorkspaces();
        self.fitTasks();
    }
    fn occupied(self: *Bar, workspace: []const u8) bool {
        const list = self.client.model.windows(a, .{ .workspace = workspace }) catch return false;
        defer a.free(list);
        return list.len > 0;
    }
    fn layoutWorkspaces(self: *Bar) void {
        const host = self.widgets[@backingInt(policy.Item.workspaces)] orelse return;
        const orientation: gtk.Orientation = if (self.vertical) .vertical else .horizontal;
        // Account for the host margins, island padding, group gaps and sibling
        // controls. Live text ellipsizes to leave room.
        var available = self.length - 64;
        for (self.widgets) |maybe| if (maybe) |widget| {
            if (widget == host or widget.getVisible() == 0) continue;
            var minimum: c_int = 0;
            var natural: c_int = 0;
            widget.measure(orientation, -1, &minimum, &natural, null, null);
            available -= (if (self.liveText(widget)) minimum else natural) + 4;
        };
        for (self.clock_views.items) |view| {
            var minimum: c_int = 0;
            var natural: c_int = 0;
            view.button.as(gtk.Widget).measure(orientation, -1, &minimum, &natural, null, null);
            available -= (if (self.compact and !self.vertical) minimum else natural) + 4;
        }
        var cell: c_int = 1;
        var count: c_int = 0;
        var child = host.getFirstChild();
        while (child) |widget| : (child = widget.getNextSibling()) {
            var natural: c_int = 0;
            widget.measure(orientation, -1, null, &natural, null, null);
            cell = @max(cell, natural);
            count += 1;
        }
        // Tight strips shrink the CSS cell chrome so every workspace stays on
        // one line (horizontal) or inside the thickness budget (vertical)
        // instead of wrapping or scrolling. Estimates add the chrome back
        // while tight so the class does not flap between ticks.
        const tight = if (self.vertical) blk: {
            var minimum: c_int = 0;
            var natural: c_int = 0;
            self.host.as(gtk.Widget).measure(.vertical, -1, &minimum, &natural, null, null);
            break :blk natural + (if (self.cells_tight) count * 12 else 0) > self.length;
        } else count * (cell + @as(c_int, if (self.cells_tight) 8 else 0) + 2) > available + 2;
        if (tight != self.cells_tight) {
            self.cells_tight = tight;
            if (self.cells_css == null) {
                self.cells_css = gtk.CssProvider.new();
                // Widget providers do not cascade to children in GTK4, so every
                // cell button carries the provider itself (see update()).
                child = host.getFirstChild();
                while (child) |widget| : (child = widget.getNextSibling()) {
                    widget.getStyleContext().addProvider(self.cells_css.?.as(gtk.StyleProvider), 602);
                }
            }
            self.cells_css.?.loadFromString(if (tight) "button.pearl-workspace, button.pearl-workspace-active { min-width: 14px; min-height: 14px; padding: 0 2px; margin: 2px 1px; }" else "");
            // The restyle lands next frame; until measures catch up, lay out
            // against this estimate so the strip never wraps transiently.
            if (tight) self.cell_tight_est = @max(1, cell - 8);
        }
        // Wrap only when one line does not fit. The grid is homogeneous, so every
        // column is as wide as the widest button.
        const fit_cell = if (self.cells_tight) @min(cell, self.cell_tight_est) else cell;
        const per_line = if (count * (fit_cell + 2) <= available + 2) @max(1, count) else @max(1, @divTrunc(available + 2, fit_cell + 2));
        const layout = host.getLayoutManager().?;
        child = host.getFirstChild();
        var i: c_int = 0;
        while (child) |widget| : ({
            child = widget.getNextSibling();
            i += 1;
        }) {
            const item = object.ext.cast(gtk.GridLayoutChild, layout.getLayoutChild(widget)).?;
            // A side bar keeps its thickness. Overflow scrolls along the edge
            // instead of adding another workspace column.
            item.setColumn(if (self.vertical) 0 else @mod(i, per_line));
            item.setRow(if (self.vertical) i else @divTrunc(i, per_line));
        }
    }
    pub fn tick(self: *Bar) void {
        const now = glib.DateTime.newNowUtc() orelse return;
        defer now.unref();
        self.tickAt(now);
    }
    pub fn tickAt(self: *Bar, now: *glib.DateTime) void {
        for (self.clock_views.items) |*view| view.update(now);
        if (self.notes_widget) |widget| widget.refreshText(@import("../notes/ui/common.zig").now());
        self.layoutWorkspaces();
        self.fitTasks();
    }
    /// Summary push from the notes service: badge, recovery dot, tooltip and
    /// accessible description. The tooltip never carries note text.
    pub fn notesChanged(self: *Bar, summary: @import("../notes/model.zig").Summary) void {
        if (self.notes_widget) |widget| widget.setSummary(summary, @import("../notes/ui/common.zig").now());
    }
    pub fn reloadClockZones(self: *Bar) void {
        // Drop every reference before resolving again, including shared zones.
        for (self.clock_views.items) |*view| view.deinit();
        for (self.clock_views.items) |*view| view.reload();
    }
    fn serviceName(widget: *gtk.Widget, action: [:0]const u8, detail: [:0]const u8) void {
        w.name(widget, action);
        widget.as(gtk.Accessible).updateProperty(.description, detail.ptr, @as(c_int, -1));
        var buffer: [1024]u8 = undefined;
        widget.setTooltipText(std.mem.printSentinel(&buffer, "{s} · {s}", .{ action, detail }, 0) catch action);
    }
    // Compiled only by the integration hook: measure actual allocated children.
    pub fn layoutReport(self: *Bar, alloc: std.mem.Allocator, keyboard_mode: []const u8) ![]const u8 {
        const Rect = struct { x: f64, y: f64, width: i32, height: i32 };
        const allocation = struct {
            fn read(widget: *gtk.Widget, host: *gtk.Widget) Rect {
                var x: f64 = 0;
                var y: f64 = 0;
                _ = widget.translateCoordinates(host, 0, 0, &x, &y);
                return .{ .x = x, .y = y, .width = widget.getWidth(), .height = widget.getHeight() };
            }
        };
        const Item = struct { name: []const u8, rect: Rect, parts: []const Rect };
        var items: std.ArrayList(Item) = .empty;
        for (self.widgets, 0..) |maybe, i| if (maybe) |widget| {
            if (widget.getVisible() == 0) continue;
            var parts: std.ArrayList(Rect) = .empty;
            const parent = if (object.ext.cast(gtk.Button, widget)) |button| button.getChild() orelse widget else widget;
            var child = parent.getFirstChild();
            while (child) |v| : (child = v.getNextSibling()) {
                if (v.getVisible() != 0) try parts.append(alloc, allocation.read(v, self.host.as(gtk.Widget)));
            }
            try items.append(alloc, .{ .name = @tagName(@as(policy.Item, @fromBackingInt(@intCast(i)))), .rect = allocation.read(widget, self.host.as(gtk.Widget)), .parts = try parts.toOwnedSlice(alloc) });
        };
        for (self.clock_views.items) |view| {
            const widget = view.button.as(gtk.Widget);
            var parts: std.ArrayList(Rect) = .empty;
            var child = view.button.getChild().?.getFirstChild();
            while (child) |v| : (child = v.getNextSibling()) if (v.getVisible() != 0) {
                try parts.append(alloc, allocation.read(v, self.host.as(gtk.Widget)));
            };
            try items.append(alloc, .{ .name = view.reference, .rect = allocation.read(widget, self.host.as(gtk.Widget)), .parts = try parts.toOwnedSlice(alloc) });
        }
        var workspace_ids: std.ArrayList([]const u8) = .empty;
        for (self.workspace_handlers.items) |handler| try workspace_ids.append(alloc, handler.id.?);
        const ClockReport = struct { reference: []const u8, timezone: []const u8, time: []const u8, detail: []const u8, available: bool };
        var clock_reports: std.ArrayList(ClockReport) = .empty;
        for (self.clock_views.items) |view| try clock_reports.append(alloc, .{ .reference = view.reference, .timezone = view.definition.timezone, .time = std.mem.span(view.label.getText()), .detail = std.mem.span(view.button.as(gtk.Widget).getTooltipText() orelse ""), .available = view.zone != null });
        const dock_indicators: []const @import("dock.zig").Dock.ProbeRect = if (self.dock_widget) |dock| try dock.indicatorProbe(alloc, self.host.as(gtk.Widget)) else &.{};
        return std.json.Stringify.valueAlloc(alloc, .{ .items = items.items, .clocks = clock_reports.items, .dock_indicators = dock_indicators, .background_opacity = self.background_opacity, .background_color = self.background_color, .keyboard_mode = keyboard_mode, .launcher_icon = self.launcher_icon.selection, .launcher_icon_loading = self.launcher_icon.job != null, .launcher_icon_failed = self.launcher_icon.failed, .workspace_mode = self.workspace_mode, .workspace_ids = workspace_ids.items }, .{});
    }
    fn secondaryClicked(gesture: *gtk.GestureClick, _: c_int, _: f64, _: f64, data: *Button) callconv(.c) void {
        _ = gesture.as(gtk.Gesture).setState(.claimed);
        data.owner.action(data.owner.context, data.event);
    }
    fn clicked(button: *gtk.Button, data: *Button) callconv(.c) void {
        // Settings widgets carry a navigation route instead of a pane tag but
        // open the same popup, so they anchor like every other pane button.
        if (data.event == .pane or data.event == .settings) data.owner.recordPaneAnchor(button.as(gtk.Widget));
        data.owner.action(data.owner.context, data.event);
    }
    /// Keyboard and CLI launcher opens have no click anchor; record the
    /// launcher button's geometry so button placement still sits under it.
    pub fn anchorLauncher(self: *Bar) void {
        if (self.pane_anchor != null) return;
        if (self.widgets[@backingInt(policy.Item.launcher)]) |widget| self.recordPaneAnchor(widget);
    }
    /// Root-relative geometry of the widget that opened a pane, so the popup can
    /// sit under the icon that was clicked. The bar spans the whole edge, so the
    /// cross-axis coordinate is already output-relative.
    fn recordPaneAnchor(self: *Bar, widget: *gtk.Widget) void {
        const root = widget.getRoot() orelse return;
        var x: f64 = 0;
        var y: f64 = 0;
        if (widget.translateCoordinates(root.as(gtk.Widget), 0, 0, &x, &y) == 0) return;
        self.pane_anchor = .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = widget.getWidth(), .height = widget.getHeight() };
    }
};
