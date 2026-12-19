const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const pixbuf = @import("gdkpixbuf2");
const cairo = @import("cairo1");
const glib = @import("glib2");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const tr = @import("text.zig").tr;
const native = @import("../platform/wayland/layout.zig");
const navigation = @import("settings_navigation.zig");
const services = @import("services.zig");
const connectivity = @import("connectivity.zig");
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;
const pages = navigation.compact_routes;
const focus_state = @import("focus_state.zig");
const policy = @import("../services/policy.zig");
const Text = policy.Text;

pub const Control = struct {
    pub const Task = enum { media, overview, settings, aqueous_settings, full_settings, close, osk_toggle };
    /// Onscreen keyboard availability and visibility, supplied by the manager at
    /// create and refreshed through setOsk.
    pub const Osk = struct { enabled: bool = false, visible: bool = false };
    pub const Models = struct {
        night_light: ?*@import("../services/night_light.zig").NightLight = null,
        audio: *@import("../services/audio.zig").Audio,
        power: *@import("../services/power.zig").Power,
        network: *@import("../services/network.zig").Network,
        bluetooth: *@import("../services/bluetooth.zig").Bluetooth,
        lifecycle: *@import("../services/lifecycle.zig").Lifecycle,
        auth: *@import("../services/polkit.zig").Agent,
        accounts: ?*@import("../services/accounts.zig").Service = null,
        osk: Osk = .{},
    };
    night_label: ?*gtk.Label = null,
    night_toggle: ?*gtk.ToggleButton = null,
    night_resume: ?*gtk.Button = null,
    night_updating: bool = false,
    handoff_message: *gtk.Label,
    settings_button: *gtk.Button,
    network_settings_button: *gtk.Button,
    network_close: *gtk.Button,
    network_handoff: *gtk.Label,
    models: Models,
    window: *gtk.Window,
    navigate: *const fn (*anyopaque, navigation.Route) anyerror!void,
    focus_signal: c_ulong = 0,
    restore_tick: c_uint = 0,
    restore_frames: u8 = 0,
    restore_position: navigation.Position = .heading,
    positions: [pages.len]f64 = @splat(0),
    focus_ids: [pages.len]Text(1024) = @splat(.{}),
    expanded: [pages.len]bool = @splat(true),
    stack: *gtk.Stack,
    heading: *gtk.Label,
    header: *gtk.Widget,
    heading_focus: *gtk.Widget,
    session_menu: *gtk.MenuButton,
    session_host: *gtk.Box,
    accounts: ?*@import("../services/accounts.zig").Service = null,
    user_chip: *gtk.Box = undefined,
    user_avatar: *gtk.Widget = undefined,
    user_icon: [512:0]u8 = @splat(0),
    session_popover: ?*gtk.Popover = null,
    session_closed: c_ulong = 0,
    awake_toggle: ?*gtk.ToggleButton = null,
    awake_label: ?*gtk.Label = null,
    awake_updating: bool = false,
    osk_toggle: ?*gtk.ToggleButton = null,
    osk_label: ?*gtk.Label = null,
    osk_updating: bool = false,
    layouts_more: ?*gtk.Button = null,
    layouts_expanded: bool = false,
    tabs: [pages.len]*gtk.ToggleButton = undefined,
    tab_rows: [pages.len]TabRow = undefined,
    volume_scale: ?*gtk.Scale = null,
    volume_icon: ?*gtk.Image = null,
    volume_value: ?*gtk.Label = null,
    brightness_scale: ?*gtk.Scale = null,
    brightness_view: ?*@import("brightness_controls.zig").View = null,
    sliders_updating: bool = false,
    bodies: [pages.len]*gtk.Box = undefined,
    viewports: [pages.len]*gtk.ScrolledWindow = undefined,
    page: navigation.Route = .overview,
    changing: bool = false,
    lifecycle: ?*@import("lifecycle.zig").View = null,
    sound: ?*services.Sound = null,
    power: ?*services.PowerView = null,
    connection: ?*connectivity.View = null,
    layout: *native.Layout,
    label: ?*gtk.Label = null,
    buttons: [native.names.len]*gtk.Button = undefined,
    context: *anyopaque,
    action: *const fn (*anyopaque, ?[]const u8) void,
    task: *const fn (*anyopaque, Task) void,
    rows: [native.names.len]Choice = undefined,
    tasks: [4]TaskLink = undefined,
    probe_focus: ?*gtk.Widget = null,
    const Choice = struct { owner: *Control, name: []const u8 };
    const TaskLink = struct { owner: *Control, task: Task };
    const TabRow = struct { owner: *Control, page: navigation.Route };

    pub fn create(host: *gtk.Box, layout: *native.Layout, context: *anyopaque, action: @FieldType(Control, "action"), task: @FieldType(Control, "task"), navigate: @FieldType(Control, "navigate"), initial: navigation.Route, window: *gtk.Window, models: Models) !*Control {
        if (!initial.isCompact()) return error.InvalidRoute;
        const self = try a.create(Control);
        host.as(gtk.Widget).addCssClass("pearl-control-center");
        const header = w.row(10);
        header.as(gtk.Widget).addCssClass("pearl-control-header");
        host.append(header.as(gtk.Widget));
        const chip = w.row(10);
        chip.as(gtk.Widget).addCssClass("pearl-user-chip");
        const avatar = w.icon("pearl-avatar-default-symbolic");
        avatar.as(gtk.Widget).addCssClass("pearl-avatar");
        chip.append(avatar.as(gtk.Widget));
        const user_label = w.label(glib.getUserName(), "pearl-user-name");
        user_label.as(gtk.Widget).setHexpand(0);
        user_label.setWrap(0);
        chip.append(user_label.as(gtk.Widget));
        w.name(chip.as(gtk.Widget), @import("i18n").dtr("pearl", "Signed-in user"));
        header.append(chip.as(gtk.Widget));
        // Session and settings actions stay reachable on every page.
        const spacer = w.row(0);
        spacer.as(gtk.Widget).setHexpand(1);
        header.append(spacer.as(gtk.Widget));
        const installed = @import("../settings/launch.zig").available();
        const handoff_message = w.label(if (installed) "" else @import("i18n").dtr("pearl", "Full settings is not installed."), "pearl-secondary");
        handoff_message.as(gtk.Widget).setHexpand(0);
        handoff_message.as(gtk.Widget).setVisible(@intFromBool(!installed));
        _ = handoff_message.as(object.Object).refSink();
        header.append(handoff_message.as(gtk.Widget));
        const session_actions = w.row(6);
        header.append(session_actions.as(gtk.Widget));
        const settings_button = w.iconButton("pearl-emblem-system-symbolic", @import("i18n").dtr("pearl", "Settings"));
        settings_button.as(gtk.Widget).setSensitive(@intFromBool(installed));
        session_actions.append(settings_button.as(gtk.Widget));
        const session_menu = gtk.MenuButton.new();
        session_menu.setIconName("pearl-system-shutdown-symbolic");
        session_menu.as(gtk.Widget).setTooltipText(@import("i18n").dtr("pearl", "Session and power"));
        w.name(session_menu.as(gtk.Widget), @import("i18n").dtr("pearl", "Session and power"));
        session_menu.as(gtk.Widget).addCssClass("pearl-session-button");
        focus_state.tag(session_menu.as(gtk.Widget), "session-menu", .{});
        const session_popover = gtk.Popover.new();
        session_popover.setHasArrow(0);
        session_popover.as(gtk.Widget).addCssClass("pearl-session-popover");
        const session_host = w.column(0);
        session_popover.setChild(session_host.as(gtk.Widget));
        session_menu.setPopover(session_popover);
        session_popover.ref();
        session_actions.append(session_menu.as(gtk.Widget));
        const heading = w.label(title(initial), "pearl-page-title");
        heading.as(object.Object).set("accessible-role", @backingInt(gtk.AccessibleRole.heading), @as(?[*:0]const u8, null));
        heading.as(gtk.Accessible).updateProperty(.level, @as(c_int, 1), @as(c_int, -1));
        heading.setWrap(1);
        // GtkLabel's focus implementation requires selectable text. Give the
        // heading a focusable container without turning its text into an editor.
        const heading_box = w.row(0);
        heading_box.as(gtk.Widget).setHexpand(1);
        heading_box.as(gtk.Widget).setFocusable(1);
        heading_box.as(gtk.Widget).addCssClass("pearl-settings-heading");
        w.name(heading_box.as(gtk.Widget), title(initial));
        heading_box.append(heading.as(gtk.Widget));
        const network_close = w.iconButton("pearl-window-close-symbolic", @import("i18n").dtr("pearl", "Close Network controls"));
        w.name(network_close.as(gtk.Widget), @import("i18n").dtr("pearl", "Close Network controls"));
        network_close.as(gtk.Widget).setVisible(@intFromBool(initial == .network));
        heading_box.append(network_close.as(gtk.Widget));
        host.append(heading_box.as(gtk.Widget));
        const stack = gtk.Stack.new();
        stack.setVhomogeneous(0);
        stack.setHhomogeneous(0);
        stack.setTransitionType(.none);
        stack.as(gtk.Widget).setVexpand(1);
        host.append(stack.as(gtk.Widget));
        const network_settings_button = w.wrappingButton(@import("i18n").dtr("pearl", "Network settings"));
        const network_handoff = w.label("", "pearl-secondary");
        host.append(network_handoff.as(gtk.Widget));
        focus_state.tag(network_settings_button.as(gtk.Widget), "network-settings", .{});
        host.append(network_settings_button.as(gtk.Widget));
        self.* = .{ .network_close = network_close, .network_handoff = network_handoff, .network_settings_button = network_settings_button, .handoff_message = handoff_message, .settings_button = settings_button, .models = models, .window = window, .navigate = navigate, .page = initial, .stack = stack, .heading = heading, .header = header.as(gtk.Widget), .heading_focus = heading_box.as(gtk.Widget), .session_menu = session_menu, .session_host = session_host, .accounts = models.accounts, .user_chip = chip, .user_avatar = avatar.as(gtk.Widget), .layout = layout, .context = context, .action = action, .task = task };
        self.refreshUser();
        errdefer self.destroy();
        for (pages, 0..) |page, i| {
            const scroll = gtk.ScrolledWindow.new();
            scroll.setPolicy(.never, .automatic);
            scroll.setPropagateNaturalWidth(0);
            scroll.setPropagateNaturalHeight(0);
            scroll.as(gtk.Widget).addCssClass("pearl-control-scroll");
            const body = w.column(16);
            scroll.setChild(body.as(gtk.Widget));
            _ = stack.addNamed(scroll.as(gtk.Widget), page.id());
            self.viewports[i] = scroll;
            self.bodies[i] = body;
        }
        // After the page loop: destroy() reads every viewport and body.
        self.session_popover = session_popover;
        self.session_closed = gtk.Popover.signals.closed.connect(session_popover, *Control, sessionMenuClosed, self, .{});
        self.lifecycle = try @import("lifecycle.zig").View.create(session_host, models.lifecycle, models.auth, models.power);
        const tabs = w.flow(pages.len);
        tabs.setMinChildrenPerLine(pages.len);
        tabs.setColumnSpacing(4);
        tabs.setRowSpacing(4);
        tabs.as(gtk.Widget).addCssClass("pearl-tab-strip");
        host.append(tabs.as(gtk.Widget));
        for (pages, 0..) |page, i| {
            const tab = gtk.ToggleButton.new();
            const content = w.column(3);
            content.as(gtk.Widget).setHalign(.center);
            const glyph = w.icon(tabIcon(page));
            glyph.setPixelSize(18);
            content.append(glyph.as(gtk.Widget));
            const caption = w.label(shortTitle(page), null);
            caption.setXalign(0.5);
            caption.setWrap(0);
            caption.setEllipsize(.end);
            content.append(caption.as(gtk.Widget));
            tab.as(gtk.Button).setChild(content.as(gtk.Widget));
            w.name(tab.as(gtk.Widget), title(page));
            tab.as(gtk.Widget).setTooltipText(title(page));
            tab.as(gtk.Widget).setHexpand(1);
            tab.as(gtk.Widget).addCssClass("pearl-tab");
            focus_state.tag(tab.as(gtk.Widget), "tab:{s}", .{page.id()});
            self.tabs[i] = tab;
            self.tab_rows[i] = .{ .owner = self, .page = page };
            _ = gtk.Button.signals.clicked.connect(tab, *TabRow, tabClicked, &self.tab_rows[i], .{});
            tabs.insert(tab.as(gtk.Widget), -1);
        }
        try self.enterPage();
        stack.setVisibleChildName(self.page.id());
        self.focus_signal = object.Object.signals.notify.connect(window.as(object.Object), *Control, focusChanged, self, .{ .detail = "focus-widget" });
        self.queueRestore(.heading);
        _ = gtk.Button.signals.clicked.connect(settings_button, *Control, fullSettingsClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(network_settings_button, *Control, fullSettingsClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(network_close, *Control, closeNetwork, self, .{});
        network_settings_button.as(gtk.Widget).setVisible(@intFromBool(initial == .network));
        return self;
    }
    fn tabClicked(_: *gtk.ToggleButton, row: *TabRow) callconv(.c) void {
        row.owner.navigate(row.owner.context, row.page) catch {};
    }
    fn fullSettingsClicked(_: *gtk.Button, self: *Control) callconv(.c) void {
        if (self.page == .network) if (self.connection) |view| if (self.models.network.pending and self.models.network.ownsPrompt(view.owner)) return;
        self.task(self.context, .full_settings);
    }
    fn networkSettings(context: *anyopaque) void {
        const self: *Control = @ptrCast(@alignCast(context));
        fullSettingsClicked(self.settings_button, self);
    }
    fn closeNetwork(_: *gtk.Button, self: *Control) callconv(.c) void {
        self.task(self.context, .close);
    }
    pub fn launchFailed(self: *Control, err: anyerror) void {
        self.handoff_message.setText(if (err == error.SettingsNotInstalled) @import("i18n").dtr("pearl", "Full settings is not installed.") else @import("i18n").dtr("pearl", "Full settings could not be started. Try again after checking the installation."));
        self.handoff_message.as(gtk.Widget).setVisible(1);
        self.settings_button.as(gtk.Widget).setTooltipText(self.handoff_message.getText());
        self.update();
    }
    pub fn title(page: navigation.Route) [:0]const u8 {
        return @import("i18n").tr(page.title());
    }
    fn shortTitle(page: navigation.Route) [:0]const u8 {
        return if (page == .power) @import("i18n").dtr("pearl", "Power") else title(page);
    }
    fn tabIcon(page: navigation.Route) [*:0]const u8 {
        return switch (page) {
            .network => "pearl-network-wireless-symbolic",
            .bluetooth => "pearl-bluetooth-active-symbolic",
            .sound => "pearl-audio-volume-high-symbolic",
            .power => "pearl-battery-symbolic",
            else => "pearl-view-grid-symbolic",
        };
    }
    fn index(page: navigation.Route) usize {
        return std.mem.indexOfScalar(navigation.Route, &pages, page).?;
    }
    fn enterPage(self: *Control) !void {
        const body = self.bodies[index(self.page)];
        switch (self.page) {
            .overview => try self.composeOverview(body),
            .sound => self.sound = try services.Sound.create(body, self.models.audio),
            .power => self.power = try services.PowerView.create(body, self.models.power),
            .network => {
                self.connection = try connectivity.View.createNetwork(body, self.models.network, self.models.bluetooth);
                self.connection.?.open_settings = networkSettings;
                self.connection.?.settings_context = self;
            },
            .bluetooth => self.connection = try connectivity.View.createBluetooth(body, self.models.network, self.models.bluetooth),
            else => return error.InvalidRoute,
        }
    }
    fn composeOverview(self: *Control, body: *gtk.Box) !void {
        const i18n = @import("i18n");
        const quick = w.card();
        quick.as(gtk.Widget).addCssClass("pearl-quick-card");
        quick.setSpacing(4);
        const volume_title = w.label(i18n.dtr("pearl", "Volume"), "pearl-secondary");
        volume_title.as(gtk.Widget).setVisible(0);
        const volume = w.slider(volume_title, "pearl-audio-volume-high-symbolic", 0);
        self.volume_scale = volume.scale;
        self.volume_icon = volume.symbol;
        const volume_value = w.label("", "pearl-secondary");
        volume_value.as(gtk.Widget).setHexpand(0);
        volume_value.as(gtk.Widget).addCssClass("pearl-slider-value");
        object.ext.cast(gtk.Box, volume.scale.as(gtk.Widget).getParent().?).?.append(volume_value.as(gtk.Widget));
        self.volume_value = volume_value;
        focus_state.tag(volume.scale.as(gtk.Widget), "quick-volume", .{});
        _ = gtk.Range.signals.value_changed.connect(volume.scale.as(gtk.Range), *Control, volumeChanged, self, .{});
        quick.append(volume.box.as(gtk.Widget));
        body.append(quick.as(gtk.Widget));
        self.brightness_view = try @import("brightness_controls.zig").View.create(quick, self.models.power, &self.models.lifecycle.idle, true);
        // Equal trailing columns keep both sliders the same length.
        const trailing = gtk.SizeGroup.new(.horizontal);
        trailing.addWidget(volume_value.as(gtk.Widget));
        trailing.addWidget(self.brightness_view.?.trailing.as(gtk.Widget));
        trailing.as(object.Object).unref();
        const toggles = w.flow(2);
        toggles.setMinChildrenPerLine(2);
        toggles.setColumnSpacing(8);
        toggles.as(gtk.Widget).addCssClass("pearl-toggle-grid");
        if (self.models.night_light != null) {
            self.night_label = w.label("", "pearl-secondary");
            const tile = w.tile("pearl-weather-clear-night-symbolic", w.label(i18n.dtr("pearl", "Night Light"), null), self.night_label.?, false);
            self.night_toggle = tile.button;
            w.name(tile.button.as(gtk.Widget), i18n.dtr("pearl", "Toggle Night Light"));
            focus_state.tag(tile.button.as(gtk.Widget), "night-tile", .{});
            _ = gtk.ToggleButton.signals.toggled.connect(tile.button, *Control, nightToggled, self, .{});
            toggles.insert(tile.button.as(gtk.Widget), -1);
        }
        self.awake_label = w.label("", "pearl-secondary");
        const awake = w.tile("pearl-display-brightness-symbolic", w.label(i18n.dtr("pearl", "Keep awake"), null), self.awake_label.?, false);
        self.awake_toggle = awake.button;
        w.name(awake.button.as(gtk.Widget), i18n.dtr("pearl", "Keep awake"));
        focus_state.tag(awake.button.as(gtk.Widget), "awake-tile", .{});
        _ = gtk.ToggleButton.signals.toggled.connect(awake.button, *Control, awakeToggled, self, .{});
        toggles.insert(awake.button.as(gtk.Widget), -1);
        self.osk_label = w.label("", "pearl-secondary");
        const osk = w.tile("pearl-keyboard-symbolic", w.label(i18n.dtr("pearl", "Onscreen keyboard"), null), self.osk_label.?, false);
        self.osk_toggle = osk.button;
        w.name(osk.button.as(gtk.Widget), i18n.dtr("pearl", "Onscreen keyboard"));
        focus_state.tag(osk.button.as(gtk.Widget), "osk-tile", .{});
        _ = gtk.ToggleButton.signals.toggled.connect(osk.button, *Control, oskToggled, self, .{});
        toggles.insert(osk.button.as(gtk.Widget), -1);
        body.append(toggles.as(gtk.Widget));
        if (self.models.night_light != null) {
            // Shown only while a manual override replaces the saved schedule.
            self.night_resume = w.wrappingButton(i18n.dtr("pearl", "Resume saved policy"));
            self.night_resume.?.as(gtk.Widget).setHalign(.start);
            _ = gtk.Button.signals.clicked.connect(self.night_resume.?, *Control, nightResumed, self, .{});
            body.append(self.night_resume.?.as(gtk.Widget));
        }
        const section = w.column(8);
        section.as(gtk.Widget).addCssClass("pearl-layout-card");
        const title_row = w.row(8);
        title_row.append(w.label(i18n.dtr("pearl", "Workspace layout"), "pearl-section-caption").as(gtk.Widget));
        const more = gtk.Button.newWithLabel(i18n.dtr("pearl", "All layouts"));
        more.as(gtk.Widget).addCssClass("flat");
        more.as(gtk.Widget).addCssClass("pearl-link");
        _ = gtk.Button.signals.clicked.connect(more, *Control, moreLayouts, self, .{});
        self.layouts_more = more;
        title_row.append(more.as(gtk.Widget));
        const refresh = w.iconButton("pearl-view-refresh-symbolic", i18n.dtr("pearl", "Refresh layout"));
        refresh.as(gtk.Widget).addCssClass("flat");
        focus_state.tag(refresh.as(gtk.Widget), "layout-refresh", .{});
        _ = gtk.Button.signals.clicked.connect(refresh, *Control, refreshed, self, .{});
        title_row.append(refresh.as(gtk.Widget));
        section.append(title_row.as(gtk.Widget));
        self.label = w.label("", "pearl-secondary");
        self.label.?.setWrap(1);
        section.append(self.label.?.as(gtk.Widget));
        const layouts = w.flow(5);
        layouts.setMinChildrenPerLine(5);
        layouts.setColumnSpacing(6);
        layouts.setRowSpacing(6);
        section.append(layouts.as(gtk.Widget));
        var captions = std.heap.ArenaAllocator.init(a);
        defer captions.deinit();
        for (native.names, 0..) |name, i| {
            const button = gtk.Button.new();
            const content = w.column(4);
            content.append(@import("../ui/components/layout_diagram.zig").area(name, 44, 29).as(gtk.Widget));
            const caption = w.label(w.readable(captions.allocator(), name), null);
            caption.setXalign(0.5);
            caption.setWrap(0);
            caption.setEllipsize(.end);
            content.append(caption.as(gtk.Widget));
            button.setChild(content.as(gtk.Widget));
            button.as(gtk.Widget).addCssClass("pearl-layout-option");
            w.name(button.as(gtk.Widget), caption.getText());
            focus_state.tag(button.as(gtk.Widget), "layout:{s}", .{name});
            self.buttons[i] = button;
            self.rows[i] = .{ .owner = self, .name = name };
            _ = gtk.Button.signals.clicked.connect(button, *Choice, selected, &self.rows[i], .{});
            layouts.insert(button.as(gtk.Widget), -1);
        }
        body.append(section.as(gtk.Widget));
        const links = w.flow(2);
        links.setMinChildrenPerLine(2);
        links.setColumnSpacing(8);
        links.setRowSpacing(8);
        body.append(links.as(gtk.Widget));
        for ([_]Task{ .media, .overview, .settings, .aqueous_settings }, [_][:0]const u8{ i18n.dtr("pearl", "Media controls"), i18n.dtr("pearl", "Window overview"), i18n.dtr("pearl", "Pearl settings"), i18n.dtr("pearl", "Aqueous settings") }, [_][*:0]const u8{ "pearl-media-symbolic", "pearl-window-switcher-symbolic", "pearl-applications-graphics-symbolic", "pearl-window-symbolic" }, 0..) |task, text, symbol, i| {
            const item = w.menuItem(symbol, text);
            item.button.as(gtk.Widget).addCssClass("pearl-quick-link");
            focus_state.tag(item.button.as(gtk.Widget), "task:{s}", .{@tagName(task)});
            self.tasks[i] = .{ .owner = self, .task = task };
            _ = gtk.Button.signals.clicked.connect(item.button, *TaskLink, taskClicked, &self.tasks[i], .{});
            links.insert(item.button.as(gtk.Widget), -1);
        }
        self.update();
    }
    fn quickLayout(name: []const u8) bool {
        for ([_][]const u8{ "tile", "dwindle", "grid", "scrolling", "float" }) |quick| if (std.mem.eql(u8, quick, name)) return true;
        return false;
    }
    fn sessionMenuClosed(_: *gtk.Popover, self: *Control) callconv(.c) void {
        if (self.lifecycle) |view| view.dismiss();
    }
    fn moreLayouts(_: *gtk.Button, self: *Control) callconv(.c) void {
        self.layouts_expanded = !self.layouts_expanded;
        self.update();
    }
    fn awakeToggled(_: *gtk.ToggleButton, self: *Control) callconv(.c) void {
        if (self.awake_updating) return;
        if (self.lifecycle) |view| view.toggleIdle();
    }
    fn oskToggled(_: *gtk.ToggleButton, self: *Control) callconv(.c) void {
        if (self.osk_updating) return;
        // The manager owns visibility; it answers through setOsk.
        self.task(self.context, .osk_toggle);
    }
    fn destroyPage(self: *Control) void {
        // Null pointers before service cleanup can synchronously notify the host.
        const sound = self.sound;
        const power = self.power;
        const connection = self.connection;
        self.sound = null;
        self.power = null;
        self.connection = null;
        self.label = null;
        self.night_label = null;
        self.night_toggle = null;
        self.night_resume = null;
        self.volume_scale = null;
        self.volume_icon = null;
        self.volume_value = null;
        self.brightness_scale = null;
        if (self.brightness_view) |view| view.destroy();
        self.brightness_view = null;
        self.awake_toggle = null;
        self.awake_label = null;
        self.osk_toggle = null;
        self.osk_label = null;
        self.layouts_more = null;
        if (sound) |view| view.destroy();
        if (power) |view| view.destroy();
        if (connection) |view| view.destroy();
        const body = self.bodies[index(self.page)];
        while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
    }
    fn focusChanged(_: *object.Object, _: *object.ParamSpec, self: *Control) callconv(.c) void {
        if (self.changing or self.restore_tick != 0) return;
        self.rememberFocus();
    }
    fn rememberFocus(self: *Control) void {
        const body = self.bodies[index(self.page)].as(gtk.Widget);
        var widget = self.window.getFocus() orelse return;
        if (widget.isAncestor(body) == 0) return;
        while (widget != body) {
            if (widget.hasCssClass("pearl-authentication") != 0) return;
            // Prompts are never restoration targets, including their buttons.
            var ancestor: ?*gtk.Widget = widget;
            while (ancestor) |parent| : (ancestor = parent.getParent()) if (parent.hasCssClass("pearl-authentication") != 0) return;
            const name = std.mem.span(widget.getName());
            if (std.mem.startsWith(u8, name, focus_state.prefix)) {
                self.focus_ids[index(self.page)].set(name);
                return;
            }
            widget = widget.getParent() orelse return;
        }
    }
    fn expander(widget: *gtk.Widget) ?*gtk.Expander {
        if (object.ext.cast(gtk.Expander, widget)) |item| return item;
        var child = widget.getFirstChild();
        while (child) |item| : (child = item.getNextSibling()) if (expander(item)) |found| return found;
        return null;
    }
    fn applyExpansion(self: *Control) void {
        if (expander(self.bodies[index(self.page)].as(gtk.Widget))) |item| item.setExpanded(@intFromBool(self.expanded[index(self.page)]));
    }
    fn leavePage(self: *Control) void {
        self.cancelRestore();
        self.rememberFocus();
        const i = index(self.page);
        self.positions[i] = self.viewports[i].getVadjustment().getValue();
        if (expander(self.bodies[i].as(gtk.Widget))) |item| self.expanded[i] = item.getExpanded() != 0;
        self.destroyPage();
    }
    fn cancelRestore(self: *Control) void {
        if (self.restore_tick != 0) self.stack.as(gtk.Widget).removeTickCallback(self.restore_tick);
        self.restore_tick = 0;
    }
    fn queueRestore(self: *Control, position: navigation.Position) void {
        self.cancelRestore();
        self.restore_position = position;
        self.restore_frames = 0;
        if (position == .heading) {
            self.positions[index(self.page)] = 0;
            self.focus_ids[index(self.page)] = .{};
        }
        self.restore_tick = self.stack.as(gtk.Widget).addTickCallback(restoreFrame, self, null);
    }
    fn restoreFrame(_: *gtk.Widget, _: *@import("gdk4").FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Control = @ptrCast(@alignCast(data.?));
        self.restore_frames += 1;
        if (self.restore_frames == 1) return 1;
        const i = index(self.page);
        if (self.restore_frames == 2) {
            const target = if (self.restore_position == .restore and self.focus_ids[i].len != 0) focus_state.find(self.bodies[i].as(gtk.Widget), self.focus_ids[i].slice()) else null;
            if (target) |widget| {
                if (widget.grabFocus() == 0) _ = self.heading_focus.grabFocus();
            } else _ = self.heading_focus.grabFocus();
        }
        const adjustment = self.viewports[i].getVadjustment();
        adjustment.setValue(@min(self.positions[i], @max(0, adjustment.getUpper() - adjustment.getPageSize())));
        if (self.restore_frames < 3) return 1;
        self.heading.as(gtk.Accessible).announce(title(self.page), .low);
        self.restore_tick = 0;
        return 0;
    }
    pub fn selectPage(self: *Control, page: navigation.Route, position: navigation.Position) !void {
        if (!page.isCompact()) return error.InvalidRoute;
        if (self.changing) return;
        if (self.page == page) {
            if (position == .heading) self.queueRestore(.heading);
            return;
        }
        self.changing = true;
        defer self.changing = false;
        self.leavePage();
        self.page = page;
        self.enterPage() catch |err| {
            self.bodies[index(page)].append(w.label(@import("i18n").dtr("pearl", "Unable to open this section. Choose another section to retry."), "pearl-secondary").as(gtk.Widget));
            log.err("event=settings-page-failed page={s} error={s}", .{ page.id(), @errorName(err) });
        };
        self.stack.setVisibleChildName(page.id());
        self.heading.setText(title(page));
        w.name(self.heading_focus, title(page));
        self.applyExpansion();
        self.queueRestore(position);
        self.changing = false;
        self.update();
        if (@import("build_options").test_hooks) log.info("event=settings-page page={s}", .{page.id()});
    }
    pub fn destroy(self: *Control) void {
        self.changing = true;
        self.cancelRestore();
        if (self.focus_signal != 0) object.signalHandlerDisconnect(self.window.as(object.Object), self.focus_signal);
        self.leavePage();
        if (self.session_popover) |popover| {
            if (self.session_closed != 0) object.signalHandlerDisconnect(popover.as(object.Object), self.session_closed);
            popover.unref();
        }
        const lifecycle = self.lifecycle;
        self.lifecycle = null;
        if (lifecycle) |view| view.destroy();
        self.handoff_message.as(object.Object).unref();
        a.destroy(self);
    }
    fn nightToggled(_: *gtk.ToggleButton, self: *Control) callconv(.c) void {
        if (self.night_updating) return;
        self.models.night_light.?.act(.toggle) catch {};
        self.update();
    }
    fn nightResumed(_: *gtk.Button, self: *Control) callconv(.c) void {
        self.models.night_light.?.act(.@"resume") catch {};
        self.update();
    }
    /// The chip shows the account's picture when one is set, clipped to a
    /// circle like the Users summary; the default symbol otherwise.
    fn refreshUser(self: *Control) void {
        const service = self.accounts orelse return;
        const user = service.selfUser() orelse return;
        const icon = user.icon_file.slice();
        if (std.mem.eql(u8, icon, std.mem.sliceTo(&self.user_icon, 0))) return;
        @memset(&self.user_icon, 0);
        const len = @min(icon.len, self.user_icon.len - 1);
        @memcpy(self.user_icon[0..len], icon[0..len]);
        var photo: ?*gtk.Widget = null;
        if (user.icon_file.len > 0) {
            if (pixbuf.Pixbuf.newFromFileAtScale(user.icon_file.z(), 32, 32, 1, null)) |loaded| {
                defer loaded.unref();
                // Mask in pixels, not CSS: the shell may load an installed
                // libpearl stylesheet that predates the avatar-photo rule.
                const surface = cairo.Surface.imageCreate(.argb32, 32, 32);
                defer cairo.Surface.destroy(surface);
                const cr = cairo.Context.create(surface);
                defer cairo.Context.destroy(cr);
                cairo.Context.arc(cr, 16, 16, 16, 0, 2 * std.math.pi);
                cairo.Context.clip(cr);
                gdk.cairoSetSourcePixbuf(cr, loaded, 0, 0);
                cairo.Context.paint(cr);
                if (gdk.pixbufGetFromSurface(surface, 0, 0, 32, 32)) |masked| {
                    defer masked.unref();
                    const texture = gdk.Texture.newForPixbuf(masked);
                    defer texture.unref();
                    const image = gtk.Image.newFromPaintable(texture.as(gdk.Paintable));
                    image.setPixelSize(32);
                    image.as(gtk.Widget).addCssClass("pearl-avatar-photo");
                    photo = image.as(gtk.Widget);
                }
            }
        }
        const next = photo orelse blk: {
            const symbol = w.icon("pearl-avatar-default-symbolic");
            symbol.as(gtk.Widget).addCssClass("pearl-avatar");
            break :blk symbol.as(gtk.Widget);
        };
        self.user_chip.remove(self.user_avatar);
        self.user_chip.prepend(next);
        self.user_avatar = next;
    }

    pub fn update(self: *Control) void {
        if (self.changing) return;
        self.refreshUser();
        self.header.setVisible(@intFromBool(self.page != .network));
        self.network_close.as(gtk.Widget).setVisible(@intFromBool(self.page == .network));
        const blocked = if (self.page == .network) if (self.connection) |view| self.models.network.pending and self.models.network.ownsPrompt(view.owner) else false else false;
        const installed = @import("../settings/launch.zig").available();
        self.settings_button.as(gtk.Widget).setSensitive(@intFromBool(installed and !blocked));
        self.network_settings_button.as(gtk.Widget).setVisible(@intFromBool(self.page == .network));
        self.network_settings_button.as(gtk.Widget).setSensitive(@intFromBool(installed and !blocked));
        self.network_handoff.setText(if (blocked) @import("i18n").dtr("pearl", "Finish or cancel this connection first.") else if (!installed) @import("i18n").dtr("pearl", "Settings is not installed.") else self.handoff_message.getText());
        self.network_handoff.as(gtk.Widget).setVisible(@intFromBool(self.page == .network and (blocked or !installed or self.handoff_message.as(gtk.Widget).getVisible() != 0)));
        self.network_settings_button.as(gtk.Widget).setTooltipText(if (blocked) @import("i18n").dtr("pearl", "Finish or cancel this connection first.") else if (!installed) @import("i18n").dtr("pearl", "Full settings is not installed.") else null);
        if (self.night_label) |label| {
            const night = self.models.night_light.?;
            label.setText(switch (night.state()) {
                .active => @import("i18n").dtr("pearl", "Night Light is active."),
                .partial => @import("i18n").dtr("pearl", "Night Light is active on some displays."),
                .pending => @import("i18n").dtr("pearl", "Applying warmer colors…"),
                .restoring => @import("i18n").dtr("pearl", "Restoring display colors…"),
                .failed => @import("i18n").dtr("pearl", "Display colors could not be updated."),
                .scheduled => @import("i18n").dtr("pearl", "Waiting for the saved schedule."),
                .off => @import("i18n").dtr("pearl", "Night Light is off."),
                .unavailable => @import("i18n").dtr("pearl", "Warming is unavailable on these displays."),
            });
            self.night_resume.?.as(gtk.Widget).setVisible(@intFromBool(night.model.override != null));
            if (self.night_toggle) |toggle| {
                const wanted = @intFromBool(night.requested);
                if (toggle.getActive() != wanted) {
                    self.night_updating = true;
                    toggle.setActive(wanted);
                    self.night_updating = false;
                }
                toggle.as(gtk.Widget).setSensitive(@intFromBool(night.interactive and (night.requested or night.warming.available())));
            }
        }
        if (self.volume_scale) |scale| {
            const audio = self.models.audio;
            const sink = audio.default(.sink);
            scale.as(gtk.Widget).setSensitive(@intFromBool(sink != null and sink.?.writable));
            if (self.volume_icon) |glyph| {
                if (sink) |d| glyph.setFromIconName(w.volumeSymbol(audio.desiredMute(d.key), d.volume));
            }
            if (!(audio.active != null or audio.queue.len > 0 or audio.feedback != null)) {
                self.sliders_updating = true;
                if (sink) |device| scale.as(gtk.Range).setValue(@floatFromInt(device.volume));
                self.sliders_updating = false;
            }
            if (self.volume_value) |value| {
                var buf: [16]u8 = undefined;
                value.setText(if (sink == null) "—" else std.mem.printSentinel(&buf, "{d:.0}%", .{scale.as(gtk.Range).getValue()}, 0) catch "");
            }
        }
        if (self.brightness_view) |view| view.update();
        if (self.brightness_scale) |scale| {
            const power = self.models.power;
            scale.as(gtk.Widget).setSensitive(@intFromBool(power.brightnessAvailable()));
            if (!power.brightness_pending and power.brightness_wanted == null and power.feedback == null) {
                self.sliders_updating = true;
                scale.as(gtk.Range).setValue(@floatFromInt(power.backlight.percent()));
                self.sliders_updating = false;
            }
        }
        if (self.awake_toggle) |toggle| {
            const held = self.models.lifecycle.idle_held;
            if ((toggle.getActive() != 0) != held) {
                self.awake_updating = true;
                toggle.setActive(@intFromBool(held));
                self.awake_updating = false;
            }
            self.awake_label.?.setText(if (held) @import("i18n").dtr("pearl", "Idle paused") else @import("i18n").dtr("pearl", "Follows power settings"));
        }
        if (self.osk_toggle) |toggle| {
            const osk = self.models.osk;
            if ((toggle.getActive() != 0) != osk.visible) {
                self.osk_updating = true;
                toggle.setActive(@intFromBool(osk.visible));
                self.osk_updating = false;
            }
            toggle.as(gtk.Widget).setSensitive(@intFromBool(osk.enabled));
            self.osk_label.?.setText(if (osk.visible) @import("i18n").dtr("pearl", "Shown") else @import("i18n").dtr("pearl", "Hidden"));
            // Hide the flow box child, not the button, so no empty slot remains.
            if (toggle.as(gtk.Widget).getParent()) |slot| slot.setVisible(@intFromBool(osk.enabled));
        }
        for (self.tabs, pages) |tab, page| tab.setActive(@intFromBool(page == self.page));
        if (self.lifecycle) |view| view.update();
        if (self.sound) |view| view.update();
        if (self.power) |view| view.update();
        if (self.connection) |view| view.update();
        if (self.layouts_more) |more| more.setLabel(if (self.layouts_expanded) @import("i18n").dtr("pearl", "Fewer layouts") else @import("i18n").dtr("pearl", "All layouts"));
        const label = self.label orelse return;
        const layout = self.layout;
        var buffer: [100]u8 = undefined;
        const text = if (layout.manager != null) @import("i18n").dtr("pearl", "Waiting for Aqueous…") else if (layout.global == null or layout.err != null) @import("i18n").dtr("pearl", "Layout unavailable. Refresh to retry.") else if (layout.value_len == 0) @import("i18n").dtr("pearl", "Querying the active workspace") else std.mem.printSentinel(&buffer, "{s} · {d}", .{ layout.value[0..layout.value_len], layout.workspace }, 0) catch unreachable;
        label.setText(text);
        for (self.buttons, native.names) |button, name| {
            button.as(gtk.Widget).setSensitive(@intFromBool(layout.manager == null and layout.global != null));
            const current = std.mem.eql(u8, name, layout.value[0..layout.value_len]);
            if (current) button.as(gtk.Widget).addCssClass("pearl-selected") else button.as(gtk.Widget).removeCssClass("pearl-selected");
            // Hide the flow box child, not the button, so no empty slot remains.
            if (button.as(gtk.Widget).getParent()) |slot| slot.setVisible(@intFromBool(self.layouts_expanded or quickLayout(name) or current));
        }
    }
    /// Manager-driven onscreen keyboard state; refreshes the quick toggle the
    /// same way every other stateful tile refreshes, through update().
    pub fn setOsk(self: *Control, enabled: bool, visible: bool) void {
        self.models.osk = .{ .enabled = enabled, .visible = visible };
        self.update();
    }
    pub fn probe(self: *Control, window: *gtk.Window) void {
        if (self.power) |view| view.probe(window);
        if (self.connection) |view| view.probe(window);
        const focus = window.getFocus();
        if (focus == self.probe_focus) return;
        self.probe_focus = focus;
        const target = self.focusName(window);
        log.info("event=settings-focus target={s}", .{target});
    }
    fn focusName(self: *Control, window: *gtk.Window) []const u8 {
        const focus = window.getFocus() orelse return "none";
        return if (focus == self.heading_focus) "heading" else "body";
    }
    fn focusedButton(window: *gtk.Window) ?[]const u8 {
        // The window's focus also covers widgets inside an open popover.
        const focus = window.getFocus() orelse return null;
        const button = object.ext.cast(gtk.Button, focus) orelse if (focus.getAncestor(gtk.Button.getGObjectType())) |ancestor| object.ext.cast(gtk.Button, ancestor).? else return null;
        if (button.getLabel()) |label| return std.mem.span(label);
        // Menu rows hold an icon and a label; icon buttons only a tooltip.
        if (firstLabel(button.as(gtk.Widget))) |label| return std.mem.span(label.getText());
        if (button.as(gtk.Widget).getTooltipText()) |tooltip| return std.mem.span(tooltip);
        // A menu button's inner button carries no tooltip; its parent does.
        if (button.as(gtk.Widget).getParent()) |parent| if (parent.getTooltipText()) |tooltip| return std.mem.span(tooltip);
        return null;
    }
    fn firstLabel(widget: *gtk.Widget) ?*gtk.Label {
        var child = widget.getFirstChild();
        while (child) |item| : (child = item.getNextSibling()) {
            if (object.ext.cast(gtk.Label, item)) |label| return label;
            if (firstLabel(item)) |label| return label;
        }
        return null;
    }
    fn focusedTab(self: *Control, window: *gtk.Window) []const u8 {
        const focus = window.getFocus() orelse return "";
        const tab = object.ext.cast(gtk.ToggleButton, focus) orelse if (focus.getAncestor(gtk.ToggleButton.getGObjectType())) |ancestor| object.ext.cast(gtk.ToggleButton, ancestor).? else return "";
        // Tabs show short captions; report the full page title.
        for (self.tabs, pages) |item, page| if (item == tab) return title(page);
        return "";
    }
    fn focusedHeader(self: *Control, window: *gtk.Window) []const u8 {
        const focus = window.getFocus() orelse return "";
        if (focus.isAncestor(self.header) == 0) return "";
        const button = object.ext.cast(gtk.Button, focus) orelse return "";
        return if (button.as(gtk.Widget).getTooltipText()) |tooltip| std.mem.span(tooltip) else "";
    }
    // Private read-only evidence from the actual widget tree. Never inspect
    // editable widgets or their children, so credential text cannot be exposed.
    pub fn report(self: *Control, window: *gtk.Window, alloc: std.mem.Allocator) ![]const u8 {
        var labels: std.ArrayList([]const u8) = .empty;
        defer labels.deinit(alloc);
        const body = self.bodies[index(self.page)].as(gtk.Widget);
        try collectLabels(body, alloc, &labels);
        if (self.session_popover) |popover| if (popover.as(gtk.Widget).getVisible() != 0) try collectLabels(self.session_host.as(gtk.Widget), alloc, &labels);
        const scroll = self.viewports[index(self.page)];
        const panel = self.stack.as(gtk.Widget).getParent().?;
        var populated: usize = 0;
        for (self.bodies) |box| if (box.as(gtk.Widget).getFirstChild() != null) {
            populated += 1;
        };
        return std.json.Stringify.valueAlloc(alloc, .{ .handoff_available = self.settings_button.as(gtk.Widget).getSensitive() != 0, .handoff_error = std.mem.span(self.handoff_message.getText()), .page = self.page, .heading = std.mem.span(self.heading.getText()), .focus = self.focusName(window), .button = focusedButton(window), .tab = self.focusedTab(window), .header = self.focusedHeader(window), .saved_focus = self.focus_ids[index(self.page)].slice(), .restoring = self.restore_tick != 0, .labels = labels.items, .populated_pages = populated, .viewports = self.viewports.len, .panel_width = panel.getAllocatedWidth(), .panel_height = panel.getAllocatedHeight(), .header_height = self.header.getHeight(), .body_width = scroll.as(gtk.Widget).getWidth(), .body_height = scroll.as(gtk.Widget).getHeight(), .scroll = scroll.getVadjustment().getValue(), .scroll_upper = scroll.getVadjustment().getUpper(), .scroll_page_size = scroll.getVadjustment().getPageSize(), .interest = .{ .network = self.models.network.interest.count() != 0, .bluetooth = self.models.bluetooth.interest.count() != 0, .power = self.models.power.panel_open } }, .{});
    }
    fn collectLabels(widget: *gtk.Widget, alloc: std.mem.Allocator, labels: *std.ArrayList([]const u8)) !void {
        if (labels.items.len >= 32 or widget.getVisible() == 0 or widget.hasCssClass("pearl-authentication") != 0 or object.ext.cast(gtk.PasswordEntry, widget) != null or object.ext.cast(gtk.Entry, widget) != null) return;
        if (object.ext.cast(gtk.Label, widget)) |label| {
            const text = std.mem.span(label.getText());
            if (text.len <= 128) try labels.append(alloc, text);
        }
        var child = widget.getFirstChild();
        while (child) |item| : (child = item.getNextSibling()) try collectLabels(item, alloc, labels);
    }
    fn taskClicked(_: *gtk.Button, link: *TaskLink) callconv(.c) void {
        link.owner.task(link.owner.context, link.task);
    }
    fn selected(_: *gtk.Button, choice: *Choice) callconv(.c) void {
        choice.owner.action(choice.owner.context, choice.name);
    }
    fn refreshed(_: *gtk.Button, self: *Control) callconv(.c) void {
        self.action(self.context, null);
    }
    fn volumeChanged(range: *gtk.Range, self: *Control) callconv(.c) void {
        if (self.sliders_updating) return;
        const audio = self.models.audio;
        const device = audio.default(.sink) orelse return;
        audio.request(.{ .key = device.key, .volume = @intFromFloat(range.getValue()) }) catch {};
    }
    fn brightnessChanged(range: *gtk.Range, self: *Control) callconv(.c) void {
        if (self.sliders_updating) return;
        self.models.power.setBrightness(@intFromFloat(range.getValue())) catch {};
    }
};
