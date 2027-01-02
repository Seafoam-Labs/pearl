//! Output surfaces reconcile by connector identity, never by monitor list position.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const layer = @import("gtk4layershell1");
const native = @import("../../platform/wayland/effects.zig");
const decorations_native = @import("../../platform/wayland/decorations.zig");
const adapter = @import("../../aqueous/client.zig");
const protocol = @import("../../cli/protocol.zig");
const diagnostics = @import("libpearl").safe_text;
const policy = @import("policy.zig");
const Bar = @import("../../desktop/bar.zig");
const BarOpacity = @import("../../desktop/bar_opacity.zig");
const BarVisibility = @import("../../desktop/bar_visibility.zig");
const BarAutohide = @import("../../desktop/bar_autohide.zig").Controller;
const Osd = @import("osd.zig");
const Osk = @import("osk.zig");
const osk_policy = @import("osk_policy.zig");
const VirtualKeyboard = @import("../../platform/wayland/virtual_keyboard.zig").VirtualKeyboard;
const InputMethodObserver = @import("../../platform/wayland/input_method.zig").Observer;
const Apps = @import("../../desktop/apps.zig");
const DesktopDirectory = @import("../../desktop/icons/directory.zig");
const DesktopIcons = @import("../../desktop/icons/view.zig");
const Running = @import("../../desktop/running_apps.zig");
const LauncherPicker = @import("../../desktop/launcher_picker.zig");
const Launcher = @import("../../desktop/launcher.zig").Launcher;
const Panels = @import("../../desktop/panels.zig");
const navigation = @import("../../desktop/settings_navigation.zig");
const Owner = @import("../../services/view_ownership.zig").Owner;
const Layout = @import("../../platform/wayland/layout.zig").Layout;
const Groups = @import("../../desktop/policy.zig").Groups;
const slideshow_policy = @import("../../config/slideshow_policy.zig");
const crop_policy = @import("../../config/crop_policy.zig");
const prefs_model = @import("../../config/preferences.zig");
const background_policy = @import("../../config/background_policy.zig");
const Crop = @import("../../desktop/wallpaper_crop.zig");
const pixbuf = @import("gdkpixbuf2");
const tr = @import("../../desktop/text.zig").tr;
const power_presentation = @import("../../services/power_presentation.zig");
const log = std.log.scoped(.ui);
const a = std.heap.c_allocator;
const Rect = policy.Rect;
const Edge = policy.Edge;

const Switcher = @import("../../desktop/window_switcher.zig");
const Kind = enum { switcher, wallpaper, desktop, bar, popup, osd, osk, frame, notification };
const Surface = struct {
    manager: *Manager,
    output: *Output,
    kind: Kind,
    window: *gtk.Window,
    panel: *gtk.Widget,
    viewport: ?*gtk.ScrolledWindow = null,
    popup_had_focus: bool = false,
    popup_had_seat_focus: bool = false,
    effects: native.Surface = undefined,
    edge: Edge = .top,
    switcher_label: ?*gtk.Label = null,
    switcher_location: ?*gtk.Label = null,
    switcher_controls: ?*gtk.Widget = null,
    switcher_spoken: ?[:0]u8 = null,
    bar: ?*Bar.Bar = null,
    autohide: ?*BarAutohide = null,
    /// Bar switched off for this output; guards exclusive-zone writes on the
    /// rare path where the autohide controller is unavailable.
    bar_off: bool = false,
    launcher: ?*Launcher = null,
    launcher_picker: ?*LauncherPicker.View = null,
    running_apps: ?*Running.Chooser = null,
    control: ?*Panels.Control = null,
    calendar: ?*@import("../../desktop/calendar.zig").View = null,
    wallpapers: ?*@import("../../desktop/wallpapers.zig").View = null,
    scheduling: ?*@import("../../desktop/scheduling.zig").View = null,
    resources: ?*@import("../../desktop/resource_view.zig").Detail = null,
    weather: ?*@import("../../desktop/weather_view.zig").View = null,
    notifications: ?*@import("../../desktop/notifications.zig").View = null,
    media: ?*@import("../../desktop/media.zig").View = null,
    tray: ?*@import("../../desktop/tray.zig").View = null,
    kdeconnect: ?*@import("../../desktop/kdeconnect_view.zig").View = null,
    aqueous_settings: ?*@import("../../desktop/aqueous_settings.zig").View = null,
    clipboard_capture: ?*@import("../../desktop/clipboard_capture.zig").View = null,
    emoji: ?*@import("../../desktop/emoji.zig").View = null,
    osk: ?*Osk.View = null,
    settings: ?*@import("../../desktop/settings.zig").View = null,
    wallpaper_stack: ?*gtk.Stack = null,
    wallpaper_overlay: ?*gtk.Overlay = null,
    desktop_icons: ?*DesktopIcons.View = null,
    wallpaper_pictures: [2]?*gtk.Picture = .{ null, null },
    wallpaper_index: u8 = 0,
    wallpaper_texture: ?*gdk.Texture = null,
    /// This output's own wallpaper, decoded and cropped here instead of sharing
    /// the service's single global texture. `override_key` (path + crop) gates a
    /// re-decode so an unrelated preference change does not reload the image;
    /// `override_css`/`override_color` repaint the background for a solid fit.
    override_texture: ?*gdk.Texture = null,
    override_key: ?[:0]u8 = null,
    override_css: ?*gtk.CssProvider = null,
    override_color: ?[:0]u8 = null,
    /// High-priority transparent sheet for the external skwd desktop surface.
    transparent_css: ?*gtk.CssProvider = null,
    appearance_revision: u64 = std.math.maxInt(u64),
    measure_signal: c_ulong = 0,
    measure_clock: ?*gdk.FrameClock = null,
    fn destroy(self: *Surface) void {
        if (self.desktop_icons) |view| view.destroy();
        if (self.switcher_spoken) |spoken| a.free(spoken);
        if (self.autohide) |controller| controller.destroy();
        self.autohide = null;
        if (self.aqueous_settings) |view| view.destroy();
        if (self.settings) |view| view.destroy();
        if (self.notifications) |view| view.destroy();
        if (self.media) |view| view.destroy();
        if (self.tray) |view| view.destroy();
        if (self.kdeconnect) |view| view.destroy();
        if (self.bar) |bar| bar.destroy();
        if (self.launcher) |launcher| launcher.destroy();
        if (self.launcher_picker) |view| view.destroy();
        if (self.running_apps) |view| view.destroy();
        if (self.clipboard_capture) |view| view.destroy();
        if (self.emoji) |view| view.destroy();
        if (self.osk) |view| view.destroy();
        if (self.control) |control| control.destroy();
        if (self.calendar) |view| view.destroy();
        if (self.wallpapers) |view| view.destroy();
        if (self.scheduling) |view| view.destroy();
        if (self.resources) |view| view.destroy();
        if (self.weather) |view| view.destroy();
        if (self.measure_clock) |clock| {
            if (object.signalHandlerIsConnected(clock.as(object.Object), self.measure_signal) != 0) object.signalHandlerDisconnect(clock.as(object.Object), self.measure_signal);
            clock.unref();
        }
        self.effects.deinit();

        if (self.override_texture) |texture| texture.unref();
        if (self.override_key) |key| a.free(key);
        if (self.override_css) |provider| {
            self.window.as(gtk.Widget).getStyleContext().removeProvider(provider.as(gtk.StyleProvider));
            provider.unref();
        }
        if (self.override_color) |color| a.free(color);
        if (self.transparent_css) |provider| {
            self.window.as(gtk.Widget).getStyleContext().removeProvider(provider.as(gtk.StyleProvider));
            provider.unref();
        }
        self.window.destroy();
        self.window.unref();
        self.panel.unref();
        a.destroy(self);
    }
};
const Output = struct {
    manager: *Manager,
    id: []u8,
    connector: [:0]u8,
    monitor: *gdk.Monitor,
    bounds: Rect,
    usable: Rect,
    scale: f64,
    reservations: policy.Reservation = .{},
    wallpaper: ?*Surface = null,
    background_plan: background_policy.SurfacePlan = .wallpaper,
    bar: ?*Surface = null,
    plugin_overlays: std.ArrayList(*@import("../../plugins/overlay.zig").Overlay) = .empty,
    dock: ?*@import("../../desktop/dock.zig").Dock = null,
    frames: [4]?*Surface = .{ null, null, null, null },
    seen: bool = false,
    preferences_revision: u64 = 0,
    bar_content_hash: ?u64 = null,
    fn destroy(self: *Output) void {
        for (self.plugin_overlays.items) |overlay| overlay.destroy();
        self.plugin_overlays.deinit(a);
        if (self.dock) |dock| dock.destroy();
        if (self.wallpaper) |s| s.destroy();
        if (self.bar) |s| s.destroy();
        for (self.frames) |s| if (s) |v| v.destroy();
        self.monitor.unref();
        a.free(self.id);
        a.free(self.connector);
        a.destroy(self);
    }
};
pub const Manager = struct {
    app: *gtk.Application,
    display: *gdk.Display,
    client: *adapter.Client,
    effects: native.Effects = undefined,
    decorations: ?decorations_native.Decorations = null,
    window_menu: ?*@import("../../desktop/window_menu.zig").Menu = null,
    outputs: std.ArrayList(*Output) = .empty,
    popup: ?*Surface = null,
    popup_rect: ?Rect = null,
    /// At most one crop editor, modal over whichever surface opened it.
    crop: ?*Crop.Window = null,
    pane: Bar.Pane = .launcher,
    emoji_recents: @import("../../desktop/emoji_model.zig").Recents = .{},
    picker_request: ?LauncherPicker.Request = null,
    settings_page: ?navigation.Route = null,
    /// Set while a control center link opens a pane, which then offers a way back.
    from_control: bool = false,
    owner_probe: if (@import("build_options").test_hooks) @import("../../desktop/settings_owner_probe.zig").Probe else void = if (@import("build_options").test_hooks) .{} else {},
    audio: @import("../../services/audio.zig").Audio = undefined,
    lifecycle: @import("../../services/lifecycle.zig").Lifecycle = undefined,
    auth: @import("../../services/polkit.zig").Agent = undefined,
    password: @import("../../services/password.zig").Service = undefined,
    night_light: @import("../../services/night_light.zig").NightLight = undefined,
    weather: @import("../../services/weather.zig").Service = .{},
    notes: @import("../../notes/service.zig").Service = .{},
    notes_desktop: ?*@import("../../notes/ui/desktop.zig").Desktop = null,
    scheduling: @import("../../services/scheduling.zig").Service = undefined,
    power: @import("../../services/power.zig").Power = undefined,
    accounts: @import("../../services/accounts.zig").Service = undefined,
    network: @import("../../services/network.zig").Network = undefined,
    bluetooth: @import("../../services/bluetooth.zig").Bluetooth = undefined,
    session_services: @import("../../services/session.zig").Session = undefined,
    speech: @import("../../services/speech.zig").Service = undefined,
    speech_ready: bool = false,
    kdeconnect: @import("../../services/kdeconnect.zig").KdeConnect = undefined,
    kdeconnect_started: bool = false,
    autostart: @import("../../services/autostart.zig").Service = undefined,
    autostart_launched: bool = false,
    clipboard: @import("../../services/clipboard.zig").Clipboard = undefined,
    capture: @import("../../services/capture.zig").Capture = undefined,
    capture_hide: bool = false,
    capture_feedback: bool = false,
    services_started: bool = false,
    activity: ?*@import("../../platform/wayland/input_activity.zig").Broker = null,
    pinboard: ?*@import("../../platform/wayland/pinboard.zig").Broker = null,
    plugins: ?*@import("../../plugins/manager.zig").Manager = null,
    settings_observer_context: ?*anyopaque = null,
    settings_observer: ?*const fn (*anyopaque) void = null,
    aqueous_settings: @import("../../config/aqueous_client.zig").Client = undefined,
    preferences: @import("../../config/service.zig").Service = undefined,
    agent: @import("../../agent/host.zig").Host = .{},
    semantic: @import("../../search/service.zig").Service = .{},
    power_profile: ?*gio.PowerProfileMonitor = null,
    slideshow: @import("../../config/slideshow.zig").Engine = undefined,
    border_theme: @import("../../config/border_theme.zig").Sync = .{},
    outputs_sync: @import("../../config/aqueous_client.zig").OutputsSync = .{},
    display_refresh_source: c_uint = 0,
    display_signature: u64 = 0,
    identifiers: std.ArrayList(*Surface) = .empty,
    identify_timer: c_uint = 0,
    osd_view: ?Osd.View = null,
    osd_content: ?Osd.Content = null,
    osd_text: @import("../../services/policy.zig").Text(512) = .{},
    osd_pending: ?Osd.Content = null,
    osd_pending_output: ?*Output = null,
    osd_flush: c_uint = 0,
    /// The shell-raised low-battery notification, replaced as the level escalates
    /// and retired once power returns so a stale warning cannot outlive its cause.
    battery_warning: u32 = 0,
    index: Apps.Index = undefined,
    desktop_directory: ?*DesktopDirectory.Store = null,
    tasks: @import("../../desktop/task_apps.zig").Store = .{},
    layout: ?Layout = null,
    layout_stamp: u64 = 0,
    clock_source: c_uint = 0,
    clock_monitor: c_uint = 0,
    clock_last_real: i64 = 0,
    clock_last_monotonic: i64 = 0,
    clock_zone_stamp: u64 = 0,
    error_pending: bool = false,
    switcher: ?*Surface = null,
    switcher_serial: u64 = 0,
    switcher_announcement: c_uint = 0,
    osd: ?*Surface = null,
    osk: ?*Surface = null,
    osk_pinned: bool = false,
    osk_grace: c_uint = 0,
    vk: ?*VirtualKeyboard = null,
    im: ?*InputMethodObserver = null,
    notification: ?*Surface = null,
    osd_source: c_uint = 0,
    sync_source: c_uint = 0,
    monitor_signal: c_ulong = 0,
    gtk_settings_signal: c_ulong = 0,
    monitor_watches: std.ArrayList(struct { monitor: *gdk.Monitor, signal: c_ulong }) = .empty,
    running: bool = false,
    context: ?*anyopaque = null,
    changed: ?*const fn (*anyopaque) void = null,
    logout: ?*const fn (*anyopaque) void = null,
    pub fn init(app: *gtk.Application, display: *gdk.Display, client: *adapter.Client) !*Manager {
        const self = try a.create(Manager);
        self.* = .{ .app = app, .display = display, .client = client };
        return self;
    }
    pub fn start(self: *Manager) !void {
        if (layer.isSupported() == 0) return error.LayerShellUnavailable;
        @import("../../desktop/emoji_model.zig").selectLanguage(@import("i18n").effectiveLanguage());
        @import("../../desktop/emoji_state.zig").load(&self.emoji_recents);
        self.index = .{ .app = self.app.as(gio.Application), .context = self, .changed = appsChanged };
        self.effects = try native.Effects.init(self.display);
        self.running = true;
        self.activity = @import("../../platform/wayland/input_activity.zig").Broker.create(self.display) catch null;
        if (self.activity) |broker| {
            broker.context = self;
            broker.changed = activityChanged;
            broker.activity = activityEvent;
        }
        self.pinboard = @import("../../platform/wayland/pinboard.zig").Broker.create(self.display) catch null;
        if (self.pinboard) |broker| {
            broker.context = self;
            broker.changed = pinboardChanged;
        }
        self.vk = VirtualKeyboard.create(self.display) catch |err| blk: {
            log.warn("event=osk-virtual-keyboard-unavailable error={s}", .{@errorName(err)});
            break :blk null;
        };
        if (self.vk) |broker| {
            broker.context = self;
            broker.changed = oskNativeChanged;
        }
        self.effects.context = self;
        self.effects.changed = nativeChanged;
        self.effects.start();
        self.decorations = decorations_native.Decorations.init(self.display) catch |err| blk: {
            log.warn("event=shell-decorations-unavailable error={s}", .{@errorName(err)});
            break :blk null;
        };
        if (self.decorations) |*decorations| {
            decorations.context = self;
            decorations.action = decorationAction;
            decorations.icon = decorationIcon;
            decorations.menu = decorationMenu;
            decorations.start();
        }
        self.layout = try Layout.init(self.display, self, layoutChanged);
        self.layout.?.start();
        self.index.start();
        @import("../../desktop/steam_library.zig").startAsync(self.app.as(gio.Application));
        self.desktop_directory = try DesktopDirectory.Store.create(self.app.as(gio.Application));
        self.desktop_directory.?.context = self;
        self.desktop_directory.?.changed = desktopChanged;
        self.audio = .{ .context = self, .changed = audioChanged };
        self.night_light = .{ .display = self.display, .context = self, .changed = nightLightChanged };
        self.scheduling = .{ .app = self.app.as(gio.Application), .context = self, .changed = schedulingChanged };
        self.power = .{ .app = self.app.as(gio.Application), .context = self, .changed = powerChanged };
        self.accounts = .{ .app = self.app.as(gio.Application), .context = self, .changed = accountsChanged };
        if (@import("build_options").test_hooks) if (glib.getenv("PEARL_TEST_BACKLIGHT")) |root| self.power.backlight_root.set(std.mem.span(root));
        if (@import("build_options").test_hooks) if (glib.getenv("PEARL_TEST_DRM")) |root| self.power.drm_root.set(std.mem.span(root));
        self.network = .{ .app = self.app.as(gio.Application), .context = self, .changed = connectivityChanged };
        self.bluetooth = .{ .app = self.app.as(gio.Application), .context = self, .changed = connectivityChanged };
        self.clipboard = .{ .display = self.display, .context = self, .changed = nativeChanged, .export_context = self, .export_value = kdeconnectClipboardExported };
        self.capture = .{ .app = self.app.as(gio.Application), .display = self.display, .context = self, .changed = captureChanged };
        self.session_services = .{ .app = self.app.as(gio.Application), .context = self, .changed = sessionChanged };
        self.kdeconnect = .init(a, self, kdeconnectChanged);
        self.kdeconnect.hooks = .{ .context = self, .notify = kdeconnectNotify, .clipboard_text = kdeconnectClipboardText, .clipboard_image = kdeconnectClipboardImage, .notification = kdeconnectNotification, .notification_close = kdeconnectNotificationDismiss, .pair_request = kdeconnectPairRequest, .pair_request_close = kdeconnectPairRequestClose };
        self.preferences = .{ .app = self.app.as(gio.Application), .display = self.display, .context = self, .changed = preferencesChanged, .validate = validatePreferences, .shell_appearance = true };
        try self.preferences.start();
        self.slideshow = .{ .service = &self.preferences };
        self.slideshow.configure();
        self.aqueous_settings = .{ .app = self.app.as(gio.Application), .context = self, .changed = aqueousSettingsChanged, .reload = aqueousReload, .can_reload = aqueousCanReload, .can_record = aqueousCanRecord, .identify_outputs = identifyDisplays, .peer_pid = aqueousPeerPid };
        self.aqueous_settings.start();
        self.services_started = true;
        var speech_options: @import("../../services/speech.zig").Options = .{
            .app = self.app.as(gio.Application),
            .context = self,
            .changed = speechChanged,
        };
        if (@import("build_options").test_hooks) {
            if (glib.getenv("PEARL_TEST_SPEECH_DISPATCHER")) |value| speech_options.executables.speech_dispatcher = std.mem.span(value);
            if (glib.getenv("PEARL_TEST_SPEECH_SPD_SAY")) |value| speech_options.executables.spd_say = std.mem.span(value);
            if (glib.getenv("PEARL_TEST_SPEECH_SYSTEMCTL")) |value| speech_options.systemctl_path = std.mem.span(value);
            if (glib.getenv("PEARL_TEST_SPEECH_SYSTEM_CONFIG")) |value| speech_options.system_config_path = std.mem.span(value);
        }
        if (@import("../../services/speech.zig").Service.init(a, speech_options)) |service| {
            self.speech = service;
            self.speech_ready = true;
            self.speech.start() catch |err| {
                log.warn("speech-start-failed error={s}", .{@errorName(err)});
                self.speech.stop();
                self.speech.deinit();
                self.speech_ready = false;
            };
        } else |err| {
            log.warn("speech-init-failed error={s}", .{@errorName(err)});
        }
        self.night_light.start();
        self.night_light.configure(self.preferences.prefs().night_light);
        self.weather = .{ .app = self.app.as(gio.Application), .context = self, .changed = weatherChanged };
        self.weather.configure(self.preferences.prefs().weather);
        self.weather.start();
        self.audio.start();
        self.lifecycle = .{ .app = self.app.as(gio.Application), .display = self.display, .client = self.client, .context = self, .changed = lifecycleChanged, .request_logout = logoutRequested, .activity_broker = self.activity, .power = &self.power };
        self.auth = .{ .app = self.app.as(gio.Application), .context = self, .changed = authChanged, .activity_broker = self.activity, .focused_monitor = authMonitor };
        self.auth.start();
        self.password = .{ .app = self.app.as(gio.Application), .context = self, .changed = passwordChanged, .activity_broker = self.activity };
        try self.lifecycle.start();
        self.power.start();
        self.accounts.start();
        self.scheduling.start();
        self.power.useSession(self.lifecycle.sessionObjectPath());
        self.network.start();
        self.bluetooth.start();
        gtk.IconTheme.getForDisplay(self.display).addResourcePath("/org/libpearl/icons");
        // Notes start before the session services: when the notification bus
        // name is acquired, the readiness hook must already be listening or
        // catch-up reminders could fire before delivery is usable.
        self.notes.context = self;
        self.notes.changed = notesChanged;
        self.notes.document_changed = notesDocumentChanged;
        self.notes.notify = notesNotify;
        self.notes.present = notesPresent;
        self.notes.setLocked(self.privacyLocked());
        self.notes.start();
        try self.session_services.start(if (self.preferences.live != null) self.preferences.prefs().notifications else null);
        self.session_services.notifications.remote = .{ .context = self, .action = kdeconnectNotificationAction, .close = kdeconnectNotificationClosed };
        self.session_services.notifications.forward = .{ .context = self, .notify = kdeconnectForwardNotification, .close = kdeconnectForwardClose };
        var kdeconnect_io: std.Io.Threaded = .init_single_threaded;
        defer kdeconnect_io.deinit();
        self.kdeconnect.start(kdeconnect_io.io()) catch |err| {
            self.kdeconnect.state = .conflict;
            self.kdeconnect.conflict_reason = "store_unavailable";
            self.kdeconnect.err = "Phone Connection storage is unavailable.";
            log.warn("event=kdeconnect-start-failed error={s}", .{@errorName(err)});
        };
        self.kdeconnect_started = true;
        self.autostart = .{ .app = self.app.as(gio.Application), .context = self, .changed = autostartChanged };
        self.autostart.start() catch |err| log.warn("event=autostart-unavailable error={s}", .{@errorName(err)});
        try self.clipboard.start();
        try self.capture.start();
        self.plugins = try @import("../../plugins/manager.zig").Manager.create(self.app.as(gio.Application), self, pluginsChanged);
        self.plugins.?.broker = self.activity;
        if (self.activity) |broker| self.plugins.?.setActivity(broker.state());
        self.plugins.?.configure(self.preferences.prefs().plugins, self.preferences.prefs().reduced_motion);
        self.syncClipboardPrivacy();
        self.armClock();
        self.monitor_signal = gio.ListModel.signals.items_changed.connect(self.display.getMonitors(), *Manager, monitorsChanged, self, .{});
        self.gtk_settings_signal = object.Object.signals.notify.connect(gtk.Settings.getForDisplay(self.display).as(object.Object), *Manager, gtkSettingsChanged, self, .{});
        self.watchMonitors();
        self.semantic.chat_busy = chatBusy;
        self.semantic.chat_context = self;
        self.semantic.host = semanticHostSignals;
        self.semantic.host_context = self;
        self.lifecycle.maintenance = semanticMaintenance;
        self.lifecycle.maintenance_context = self;
        self.lifecycle.configureMaintenance(if (self.preferences.prefs().assistant.semantic.enabled) @import("../../search/schedule.zig").maintenance_idle_seconds else 0);
        self.semantic.start();
        self.semantic.configure(self.preferences.prefs().assistant);
        self.configureOsk();
        self.schedule();
    }
    pub fn deinit(self: *Manager) void {
        self.agent.stop();
        self.semantic.deinit();
        if (self.power_profile) |monitor| monitor.unref();
        self.power_profile = null;
        if (!self.running) return;
        self.running = false;
        if (self.desktop_directory) |store| {
            store.context = null;
            store.changed = null;
        }
        if (self.clock_source != 0) _ = glib.Source.remove(self.clock_source);
        self.clock_source = 0;
        if (self.clock_monitor != 0) _ = glib.Source.remove(self.clock_monitor);
        self.clock_monitor = 0;
        self.slideshow.stop();
        self.index.stop();
        if (self.sync_source != 0) _ = glib.Source.remove(self.sync_source);
        self.sync_source = 0;
        if (self.monitor_signal != 0) object.signalHandlerDisconnect(self.display.getMonitors().as(object.Object), self.monitor_signal);
        if (self.gtk_settings_signal != 0) object.signalHandlerDisconnect(gtk.Settings.getForDisplay(self.display).as(object.Object), self.gtk_settings_signal);
        self.unwatchMonitors();
        self.monitor_watches.deinit(a);
        if (self.notes_desktop) |desk| desk.destroy();
        self.notes_desktop = null;
        self.notes.changed = null;
        self.notes.document_changed = null;
        self.notes.notify = null;
        self.notes.present = null;
        self.notes.stop();
        self.clear();
        if (self.desktop_directory) |store| store.destroy();
        self.desktop_directory = null;
        self.tasks.deinit();
        self.tasks = .{};
        if (self.plugins) |plugins| plugins.stop();
        self.plugins = null;
        if (self.services_started) {
            self.aqueous_settings.stop();
            self.preferences.stop();
            self.audio.stop();
            self.lifecycle.stop();
            self.auth.stop();
            self.password.stop();
            self.night_light.stop();
            self.weather.stop();
            self.scheduling.stop();
            self.power.stop();
            self.accounts.stop();
            self.network.stop();
            self.bluetooth.stop();
            self.clipboard.stop();
            self.capture.stop();
            if (self.kdeconnect_started) {
                self.kdeconnect.deinit();
                self.kdeconnect_started = false;
            }
            if (self.speech_ready) {
                self.speech.stop();
                self.speech.deinit();
                self.speech_ready = false;
            }
            self.session_services.stop();
            self.autostart.stop();
            self.services_started = false;
        }
        if (self.osd_flush != 0) _ = glib.Source.remove(self.osd_flush);
        self.osd_flush = 0;
        if (self.display_refresh_source != 0) _ = glib.Source.remove(self.display_refresh_source);
        self.display_refresh_source = 0;
        self.outputs.deinit(a);
        if (self.activity) |broker| broker.destroy();
        self.activity = null;
        if (self.pinboard) |broker| broker.destroy();
        self.pinboard = null;
        if (self.vk) |broker| broker.destroy();
        self.vk = null;
        if (self.im) |observer| observer.destroy();
        self.im = null;
        if (self.decorations) |*decorations| decorations.deinit();
        self.decorations = null;
        self.effects.deinit();
        if (self.layout) |*layout| layout.deinit();
        self.layout = null;
    }
    pub fn destroy(self: *Manager) void {
        self.deinit();
        a.destroy(self);
    }
    pub fn schedule(self: *Manager) void {
        if (self.running and self.sync_source == 0) self.sync_source = glib.idleAdd(syncIdle, self);
    }
    fn gtkSettingsChanged(_: *object.Object, _: *object.ParamSpec, self: *Manager) callconv(.c) void {
        self.schedule();
    }
    /// Opens the crop editor for one image against the output it has to fill.
    /// `save_connector` names the output whose override receives the crop, or
    /// null to edit the global wallpaper (the bar picker is a global control).
    /// A second request is dropped: the editor is modal, so whatever is behind
    /// it is already unreachable.
    pub fn openCrop(self: *Manager, parent: *gtk.Window, output: *Output, path: []const u8, save_connector: ?[]const u8) void {
        if (self.crop != null) return;
        // skwd owns placement; Pearl's crop editor is only for its own renderer.
        if (self.preferences.prefs().background.provider == .skwd_wall_v2) return;
        self.crop = Crop.Window.open(parent, &self.preferences, &self.effects, path, save_connector, output.bounds.width, output.bounds.height, .{ .context = self, .closed = cropClosed }) catch |err| {
            log.warn("event=wallpaper-crop-open-failed path={s} error={s}", .{ path, @errorName(err) });
            return;
        };
    }
    fn currentBackgroundPlan(self: *const Manager) background_policy.SurfacePlan {
        const prefs = self.preferences.prefs();
        return background_policy.surfacePlan(prefs.background.provider, self.preferences.backgroundMode(), prefs.desktop_icons.enabled);
    }
    fn replaceBackgroundSurface(self: *Manager, output: *Output, plan: background_policy.SurfacePlan) !void {
        const replacement: ?*Surface = if (plan == .none) null else try self.create(output, if (plan == .desktop) .desktop else .wallpaper);
        if (output.wallpaper) |old| {
            self.closeCropFor(old.window);
            old.destroy();
        }
        output.wallpaper = replacement;
        output.background_plan = plan;
        if (plan != .wallpaper and self.crop != null) self.closeCrop();
    }
    fn syncBackgroundPlan(self: *Manager) !void {
        const plan = self.currentBackgroundPlan();
        const skwd_selected = self.preferences.prefs().background.provider == .skwd_wall_v2;
        if ((plan != .wallpaper or skwd_selected) and self.crop != null) self.closeCrop();
        for (self.outputs.items) |o| if (o.background_plan != plan) try self.replaceBackgroundSurface(o, plan);
    }
    pub fn closeCrop(self: *Manager) void {
        if (self.crop) |window| window.destroy();
    }
    /// Closes the editor only when it belongs to `window`, so tearing one
    /// surface down does not dismiss an editor another surface opened.
    fn closeCropFor(self: *Manager, window: *gtk.Window) void {
        if (self.crop) |editor| if (editor.parentIs(window)) self.closeCrop();
    }
    fn cropClosed(context: *anyopaque, parent: *gtk.Window) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.crop = null;
        // The editor held activation while it was open; the surface that opened
        // it has to wait for a fresh focus grant before a loss reads as a
        // dismissal, exactly like a chooser remapping its parent.
        if (self.popup) |popup| if (popup.window == parent) {
            popup.popup_had_focus = false;
            popup.popup_had_seat_focus = false;
        };
    }
    /// Double-clicking the background crops the wallpaper filling that output.
    fn wallpaperPressed(_: *gtk.GestureClick, presses: c_int, _: f64, _: f64, s: *Surface) callconv(.c) void {
        if (s.desktop_icons != null) return;
        if (presses != 2) return;
        const path = s.manager.preferences.prefs().wallpaperForOutput(s.output.connector).path;
        if (path.len == 0) return;
        s.manager.openCrop(s.window, s.output, path, s.output.connector);
    }
    /// The picker names an image; the popup's own output decides its shape. The
    /// picker is a global control, so its crop edits the global wallpaper.
    fn pickerCrop(context: *anyopaque, path: []const u8) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        const s = self.popup orelse return;
        self.openCrop(s.window, s.output, path, null);
    }
    pub fn clear(self: *Manager) void {
        // The editor is transient for a surface window, so it goes first.
        self.closeCrop();
        self.hideSwitcher();
        self.hideIdentifiers();
        self.hidePopup();
        self.hideOsd();
        self.hideOsk();
        self.hideNotifications();
        if (self.decorations) |*decorations| decorations.clear();
        if (self.window_menu) |menu| {
            menu.close();
            self.window_menu = null;
        }
        for (self.outputs.items) |o| o.destroy();
        self.outputs.clearRetainingCapacity();
        self.tasks.snapshot.reset();
    }
    fn aqueousSettingsChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.popup) |surface| if (surface.aqueous_settings) |view| view.update();
        if (self.settings_observer) |notify| notify(self.settings_observer_context.?);
        self.schedule();
    }
    fn syncBorderTheme(self: *Manager) void {
        const borders = @import("../../config/border_theme.zig");
        const live = self.preferences.live orelse return;
        const c = &self.aqueous_settings;
        const enabled = live.prefs.theme.sync_borders and live.prefs.theme.mode != .gtk;
        if (enabled and self.client.model.session.len != 32) return;
        const desired: ?borders.Target = if (enabled) .{ .colors = borders.colors(live.palette) catch return, .session = self.client.model.session[0..32].* } else null;
        const action = self.border_theme.next(desired, .{
            .allowed = self.running and self.preferences.integration_allowed and self.preferences.job == null and aqueousCanReload(self),
            .busy = c.job != null or c.reload_ticket != null or c.recording,
            .draft = c.draft != null,
            .unresolved = c.unresolved,
            .jobs = c.jobs,
            .completed_job = c.completed_job,
            .failed = c.err != null,
        });
        switch (action) {
            .none => return,
            .refresh => c.begin(.refresh) catch |err| {
                self.border_theme.pending = false;
                c.err = err;
                c.changed(c.context);
            },
            .apply => {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const draft = borders.request(arena.allocator(), c.value(), desired.?.colors) catch |err| {
                    c.err = err;
                    c.changed(c.context);
                    return;
                };
                if (draft) |bytes| {
                    c.keepDraft(bytes) catch |err| {
                        c.err = err;
                        c.changed(c.context);
                        return;
                    };
                    c.begin(.apply) catch |err| {
                        c.err = err;
                        c.changed(c.context);
                    };
                }
            },
        }
    }
    /// Hotplug and external mode changes invalidate the cached config snapshot
    /// that Settings serves. Re-read it once the client is idle so the displays
    /// page never keeps reporting a connector the compositor has already gone.
    fn syncAqueousOutputs(self: *Manager) void {
        const c = &self.aqueous_settings;
        const idle = c.job == null and c.reload_ticket == null and !c.recording and !c.unresolved;
        if (!self.outputs_sync.next(self.client.model.outputsSignature(), c.live != null, idle)) return;
        log.debug("event=aqueous-outputs-refresh", .{});
        c.begin(.refresh) catch |err| {
            log.debug("event=aqueous-outputs-refresh-failed error={s}", .{@errorName(err)});
            self.outputs_sync.pending = true;
        };
    }
    /// Feed bounded display facts to the plugin host and drive a demand-gated
    /// observation refresh so a VRR tracker sees live rates without spamming the
    /// settings snapshot when no guest wants display data.
    fn syncPluginDisplay(self: *Manager) void {
        const plugins = self.plugins orelse return;
        const am = @import("../../config/aqueous_model.zig");
        const feed = @import("../../plugins/display_feed.zig");
        const dp = @import("../../plugins/display_policy.zig");
        const pm = @import("../../plugins/model.zig");
        var buf: [pm.Limits.outputs]pm.DisplayInfo = undefined;
        const observation = am.get(self.aqueous_settings.value(), "display_observation");
        const n = feed.fromObservation(observation, &buf);
        const gate = self.lifecycle.gate;
        const locked = gate.locked or gate.requesting or gate.preparing;
        const availability: dp.Availability = if (locked) .suspended else if (n > 0) .available else .unsupported;
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&availability));
        for (buf[0..n]) |o| {
            h.update(o.connector);
            h.update(std.mem.asBytes(&o.mode_mhz));
            h.update(std.mem.asBytes(&o.live_mhz));
            h.update(std.mem.asBytes(&o.vrr));
            h.update(std.mem.asBytes(&o.source));
            h.update(std.mem.asBytes(&o.age_ms));
        }
        const sig = h.final();
        if (sig != self.display_signature or availability != plugins.display_state.availability) {
            self.display_signature = sig;
            plugins.setDisplay(.{ .availability = availability, .epoch = plugins.display_state.epoch }, buf[0..n]);
        }
        self.armDisplayRefresh(plugins.displayDemand());
    }
    fn armDisplayRefresh(self: *Manager, want: bool) void {
        if (want and self.display_refresh_source == 0) {
            self.display_refresh_source = glib.timeoutAdd(500, displayRefreshTick, self);
        } else if (!want and self.display_refresh_source != 0) {
            _ = glib.Source.remove(self.display_refresh_source);
            self.display_refresh_source = 0;
        }
    }
    fn displayRefreshTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        const plugins = self.plugins orelse {
            self.display_refresh_source = 0;
            return 0;
        };
        if (!plugins.displayDemand()) {
            self.display_refresh_source = 0;
            return 0;
        }
        const c = &self.aqueous_settings;
        const idle = c.job == null and c.reload_ticket == null and !c.recording and !c.unresolved;
        if (idle and c.live != null) c.begin(.refresh) catch {};
        return 1;
    }
    fn aqueousCanRecord(context: *anyopaque) bool {
        const self: *Manager = @ptrCast(@alignCast(context));
        return aqueousCanReload(context) and self.client.capabilities.shortcut_inhibition;
    }
    /// Titlebar button/double-click actions route through the validated IPC
    /// command queue, exactly like the dock and running-apps controls.
    fn decorationAction(context: *anyopaque, window_id: []const u8, action: decorations_native.Action) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.client.availability != .ready) return;
        const commands = @import("../../aqueous/commands.zig");
        const mapped: commands.Action = switch (action) {
            .close => .{ .window_close = .{ .id = window_id } },
            .activate => .{ .window_activate = .{ .id = window_id } },
            .minimize => |value| .{ .window_minimized = .{ .id = window_id, .value = value } },
            .maximize => |value| .{ .window_maximized = .{ .id = window_id, .value = value } },
        };
        _ = self.client.enqueue(mapped) catch |err| {
            log.debug("event=decoration-action-failed error={s}", .{@errorName(err)});
        };
    }
    /// Borrowed icon lookup for titlebar drawing; only valid for the call.
    fn decorationIcon(context: *anyopaque, window_id: []const u8, size: u16, scale: u16) ?*pixbuf.Pixbuf {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.client.availability != .ready) return null;
        const window = self.client.model.get(.window, window_id) orelse return null;
        const icon = window.icon orelse return null;
        if (!icon.has_pixels) return null;
        return self.client.icon(.{ .id = window_id, .revision = icon.revision, .size = size, .scale = scale }) catch null;
    }
    /// Right-click on a titlebar: open the window menu at the pointer.
    fn decorationMenu(context: *anyopaque, window_id: []const u8, x: i32, y: i32) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.window_menu) |menu| {
            menu.close();
            self.window_menu = null;
        }
        if (self.client.availability != .ready) return;
        var target: ?*Output = null;
        for (self.outputs.items) |o| {
            if (x >= o.bounds.x and x < o.bounds.x + o.bounds.width and y >= o.bounds.y and y < o.bounds.y + o.bounds.height) {
                target = o;
                break;
            }
        }
        const output = target orelse return;
        self.window_menu = @import("../../desktop/window_menu.zig").Menu.open(.{
            .app = self.app,
            .client = self.client,
            .monitor = output.monitor,
            .x = x,
            .y = y,
            .origin_x = output.bounds.x,
            .origin_y = output.bounds.y,
            .window_id = window_id,
            .dark = self.preferences.prefs().theme.variant != .light,
        }) catch |err| {
            log.debug("event=decoration-menu-open-failed error={s}", .{@errorName(err)});
            return;
        };
    }
    /// Match the titlebar's top corners to the compositor's window rounding.
    fn decorationCornerRadius(self: *Manager) i32 {
        const m = @import("../../config/aqueous_model.zig");
        const value = self.aqueous_settings.value();
        const fields = m.get(value, "fields");
        if (fields != .array) return 15;
        for (fields.array.items) |field| {
            if (!std.mem.eql(u8, m.str(m.get(field, "id")), "decoration.corner_radius")) continue;
            const raw = m.get(field, "value");
            if (raw == .integer) return std.math.clamp(@as(i32, @intCast(raw.integer)), 0, 128);
            return 15;
        }
        return 15;
    }
    fn aqueousCanReload(context: *anyopaque) bool {
        const self: *Manager = @ptrCast(@alignCast(context));
        @import("../../aqueous/commands.zig").validate(.session_reload, &self.client.model, self.client.capabilities) catch return false;
        return true;
    }
    fn aqueousPeerPid(context: *anyopaque) ?u32 {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.client.availability != .ready) return null;
        return self.client.request.wire.peerPid();
    }
    fn aqueousReload(context: *anyopaque) !u64 {
        const self: *Manager = @ptrCast(@alignCast(context));
        return self.client.enqueue(.session_reload);
    }
    fn validatePreferences(context: *anyopaque, prefs: @import("../../config/preferences.zig").Preferences, requested: bool) !void {
        const self: *Manager = @ptrCast(@alignCast(context));
        try self.validatePlugins(prefs, requested);
        for (self.outputs.items) |output| {
            var reservations = output.reservations;
            const bar = prefs.forOutput(output.connector);
            try reservations.bar(bar.edge, bar.size);
        }
    }
    fn validatePlugins(self: *Manager, prefs: @import("../../config/preferences.zig").Preferences, requested: bool) !void {
        const plugins = self.plugins orelse return;
        for (prefs.plugins.entries) |cfg| {
            const old = self.preferences.prefs().plugins.find(cfg.id);
            // Only a requested apply can introduce a new approval; a disk load
            // carries previously saved approvals. A package updated since then
            // must suspend just that plugin (reconcile reports
            // PluginApprovalRequired), not reject the whole document and force
            // the safe-mode appearance.
            const new_approval = requested and cfg.digest.len > 0 and (old == null or !std.mem.eql(u8, old.?.digest, cfg.digest));
            var found_package = false;
            for (plugins.slots.items) |slot| if (std.mem.eql(u8, cfg.id, slot.id())) {
                found_package = true;
                if (new_approval and (slot.discovery_error != null or !std.mem.eql(u8, cfg.digest, &slot.entry.package.digest))) return error.PluginContentChanged;
                if ((cfg.enabled or new_approval) and std.mem.eql(u8, cfg.digest, &slot.entry.package.digest)) try slot.entry.package.manifest.config(cfg);
            };
            if (new_approval and !found_package) return error.PluginPackageMissing;
        }
    }
    fn logoutRequested(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.logout) |callback| callback(self.context.?);
    }
    fn askAssistant(context: *anyopaque, question: []const u8) anyerror!void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.agent.context = self;
        self.agent.palette = if (self.preferences.live) |live| live.palette else @import("libpearl").theme.dark;
        self.agent.acknowledge = assistantAcknowledged;
        self.agent.open_settings = assistantSettings;
        self.agent.launch_application = assistantLaunch;
        const launch = self.display.getAppLaunchContext();
        defer launch.unref();
        const info = @import("../../settings/launch.zig").activationInfo("/proc/self/exe", "Pearl Assistant") catch null;
        defer if (info) |i| i.unref();
        const token = if (info) |i| launch.as(gio.AppLaunchContext).getStartupNotifyId(i.as(gio.AppInfo), null) else null;
        defer if (token) |t| glib.free(t);
        try self.agent.ask(self.preferences.prefs().assistant, question, if (token) |t| std.mem.span(t) else "");
    }
    fn assistantAcknowledged(context: *anyopaque, ok: bool) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.popup) |surface| if (surface.launcher) |view| if (view.assistantAcknowledged(ok)) dismiss(self);
    }
    fn assistantSettings(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.openSettings(.{ .page = .assistant }, null) catch {};
    }
    fn assistantLaunch(context: *anyopaque, request: @import("../../agent/protocol.zig").LaunchRequest) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        const applications = @import("../../agent/applications.zig");
        if (!applications.openAppsEnabled(self.preferences.prefs().assistant)) {
            self.agent.launchResult(request.request_id, false, "AppLaunchDisabled");
            return;
        }
        const id = a.dupeSentinel(u8, request.application_id, 0) catch {
            self.agent.launchResult(request.request_id, false, "LaunchFailed");
            return;
        };
        defer a.free(id);
        const desktop = @import("giounix2").DesktopAppInfo.new(id) orelse {
            self.agent.launchResult(request.request_id, false, "ApplicationNotFound");
            return;
        };
        defer desktop.unref();
        applications.checkLaunchable(desktop) catch |err| {
            self.agent.launchResult(request.request_id, false, @errorName(err));
            return;
        };
        const launch = self.display.getAppLaunchContext();
        defer launch.unref();
        const info = @import("../../settings/launch.zig").activationInfo("/proc/self/exe", "Pearl Assistant") catch null;
        defer if (info) |i| i.unref();
        const token = if (info) |i| launch.as(gio.AppLaunchContext).getStartupNotifyId(i.as(gio.AppInfo), null) else null;
        defer if (token) |t| glib.free(t);
        if (token) |t| {
            launch.as(gio.AppLaunchContext).setenv("XDG_ACTIVATION_TOKEN", std.mem.span(t));
            launch.as(gio.AppLaunchContext).setenv("DESKTOP_STARTUP_ID", std.mem.span(t));
        }
        var err: ?*glib.Error = null;
        defer if (err) |e| e.free();
        if (desktop.as(gio.AppInfo).launch(null, launch.as(gio.AppLaunchContext), &err) == 0) {
            self.agent.launchResult(request.request_id, false, "LaunchFailed");
            return;
        }
        self.index.remember(request.application_id);
        self.agent.launchResult(request.request_id, true, null);
    }
    fn semanticQuery(context: *anyopaque, alloc: std.mem.Allocator, query: []const u8, cancel: *gio.Cancellable) anyerror![]@import("../../search/service.zig").Document {
        const self: *Manager = @ptrCast(@alignCast(context));
        return self.semantic.query(alloc, query, cancel);
    }
    fn chatBusy(context: *anyopaque) bool {
        const self: *Manager = @ptrCast(@alignCast(context));
        return self.agent.compute.busy or self.agent.pending != 0;
    }
    fn semanticMaintenance(context: *anyopaque, idle: bool) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.semantic.noteIdle(idle);
    }
    fn semanticHostSignals(context: *anyopaque) @import("../../search/service.zig").HostSignals {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (self.power_profile == null) self.power_profile = gio.PowerProfileMonitor.dupDefault();
        return .{
            .inhibited = if (self.activity) |broker| broker.inhibited() else false,
            .on_battery = self.power.on_battery,
            .battery_present = self.power.battery_present,
            .battery_charging = self.power.battery_state == 1 or self.power.battery_state == 4,
            .battery_percent = if (self.power.percentage_valid) @intFromFloat(std.math.clamp(self.power.percentage, 0, 100)) else 0,
            .power_saver = if (self.power_profile) |monitor| monitor.getPowerSaverEnabled() != 0 else false,
            .sleep_pending = self.lifecycle.gate.sleep_pending or self.lifecycle.gate.preparing,
            .idle_available = self.lifecycle.idleAvailable(),
        };
    }
    fn copyCalculator(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.syncClipboardPrivacy();
        if (@import("build_options").test_hooks) if (self.popup) |popup| if (popup.launcher) |view| if (view.test_copy_unavailable) {
            const device = self.clipboard.device;
            self.clipboard.device = null;
            defer self.clipboard.device = device;
            return self.clipboard.copyText(text);
        };
        try self.clipboard.copyText(text);
    }
    fn launcherPin(context: *anyopaque, id: []const u8, value: bool) anyerror!void {
        const self: *Manager = @ptrCast(@alignCast(context));
        const output = if (self.popup) |popup| popup.output else try self.selected(null);
        const dock = output.dock orelse return error.Unavailable;
        if (dock.locked) return error.Locked;
        try dock.pin(id, value);
    }
    fn launcherPinned(context: *anyopaque, id: []const u8) bool {
        const self: *Manager = @ptrCast(@alignCast(context));
        for (self.preferences.prefs().pinned_apps) |pinned| if (std.mem.eql(u8, pinned, id)) return true;
        return false;
    }
    fn privacyLocked(self: *Manager) bool {
        const gate = self.lifecycle.gate;
        const matched = if (self.effects.display_session) |identity| std.mem.eql(u8, &identity, self.client.model.session) else false;
        return (if (self.activity) |broker| broker.inhibited() else false) or !matched or self.client.availability != .ready or !gate.available or !gate.active or gate.locked or gate.requesting or gate.preparing or self.auth.request != null or self.password.state == .running or (if (self.client.model.get(.session, "session")) |session| session.locked else true);
    }
    pub fn syncClipboardPrivacy(self: *Manager) void {
        const locked = self.privacyLocked();
        for (self.outputs.items) |output| if (output.bar) |surface| if (surface.autohide) |controller| controller.inhibit(self.barInhibited(), self.lifecycle.saver_on);
        // A lock request may originate inside a flyout button callback. Revoke
        // reveal immediately, but destroy that callback's view from syncIdle.
        if (self.barInhibited() and self.popup != null) self.schedule();
        self.night_light.interactive = !locked;
        self.clipboard.setLocked(locked);
        if (self.kdeconnect_started) self.kdeconnect.setLocked(locked);
        self.agent.setLocked(locked);
        self.semantic.setLocked(locked);
        self.capture.setLocked(locked);
        // Lock immediately so note surfaces disappear with the session; unlock
        // waits for the update pass below, after notifications are unlocked,
        // so catch-up reminders can toast.
        if (locked and self.notes.started) self.notes.setLocked(true);
        if (self.plugins) |plugins| plugins.setLocked(locked);
        if (locked) for (self.outputs.items) |output| {
            for (output.plugin_overlays.items) |overlay| overlay.window.as(gtk.Widget).setVisible(0);
            if (output.bar) |surface| if (surface.bar) |bar| for (bar.plugin_views.items) |view| view.update();
        };
    }
    fn lifecycleChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.syncClipboardPrivacy();
        if (!self.osdAllowed()) self.hideOsd();
        if (!self.osdAllowed()) self.hideOsk();
        if (self.lifecycle.gate.locked or self.lifecycle.gate.requesting or self.lifecycle.gate.preparing or (self.lifecycle.session_id.slice().len != 0 and !self.lifecycle.gate.active)) self.hideIdentifiers();
        if (self.settings_observer) |notify| notify(self.settings_observer_context.?);
        self.auth.setSession(self.lifecycle.session_id.slice(), self.lifecycle.gate.available and self.lifecycle.gate.active and !self.lifecycle.gate.locked and !self.lifecycle.gate.requesting and !self.lifecycle.gate.preparing);
        self.power.useSession(self.lifecycle.sessionObjectPath());
        self.schedule();
    }
    /// The authentication prompt is a layer surface; without an explicit monitor
    /// the compositor parks it on the first output, away from the user. Hand it
    /// the monitor that currently holds seat focus.
    fn authMonitor(context: *anyopaque) ?*gdk.Monitor {
        const self: *Manager = @ptrCast(@alignCast(context));
        const focus = self.client.model.focus(null) catch return null;
        const wanted = focus.output orelse return null;
        for (self.outputs.items) |o| if (std.mem.eql(u8, wanted.id, o.id)) return o.monitor;
        return null;
    }
    fn authChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.syncClipboardPrivacy();
        if (self.auth.window) |window| self.preferences.style(window.as(gtk.Widget), self.auth.panel.?.as(gtk.Widget));
        self.schedule();
    }
    fn passwordChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.syncClipboardPrivacy();
        if (self.password.window) |window| self.preferences.style(window.as(gtk.Widget), self.password.panel.?.as(gtk.Widget));
        self.schedule();
    }
    fn activityChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.syncClipboardPrivacy();
        if (self.plugins) |plugins| if (self.activity) |broker| plugins.setActivity(broker.state());
        if (self.settings_observer) |notify| notify(self.settings_observer_context.?);
        self.schedule();
    }
    fn pinboardChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.schedule();
    }
    fn activityEvent(context: *anyopaque, mask: u32, epoch: u64) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.syncClipboardPrivacy();
        self.semantic.noteInput();
        if (self.plugins) |plugins| plugins.noteActivity(mask, epoch);
    }
    fn pluginsChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
    }
    fn preferencesChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.syncBackgroundPlan() catch |err| log.debug("event=background-surface-error error={s}", .{@errorName(err)});
        self.syncDesktop() catch |err| log.debug("event=desktop-surface-error error={s}", .{@errorName(err)});
        self.agent.palette = if (self.preferences.live) |live| live.palette else @import("libpearl").theme.dark;
        self.agent.configure(self.preferences.prefs().assistant);
        self.semantic.configure(self.preferences.prefs().assistant);
        self.lifecycle.configureMaintenance(if (self.preferences.prefs().assistant.semantic.enabled) @import("../../search/schedule.zig").maintenance_idle_seconds else 0);
        self.weather.configure(self.preferences.prefs().weather);
        if (self.popup) |surface| if (surface.launcher) |view| {
            view.configureAssistant(self.preferences.prefs().assistant.enabled, askAssistant);
            view.configureSemantic(self.preferences.prefs().assistant.semantic.enabled, semanticQuery);
        };
        if (self.session_services.started and self.preferences.live != null) {
            self.session_services.notifications.configure(self.preferences.prefs().notifications) catch |err| {
                log.err("event=notification-filter-config error={s}", .{@errorName(err)});
            };
        }
        for (self.outputs.items) |o| {
            if (o.wallpaper) |surface| self.styleSurface(surface);
            if (o.bar) |surface| self.styleSurface(surface);
        }
        for ([_]?*Surface{ self.popup, self.osd, self.osk, self.notification, self.switcher }) |maybe| if (maybe) |surface| self.styleSurface(surface);
        if (self.notes_desktop) |desk| styleNotesDesktop(self, desk);
        if (self.popup) |surface| if (surface.settings) |view| view.update();
        if (self.popup) |surface| if (surface.wallpapers) |view| view.update();
        if (self.popup) |surface| if (surface.resources) |view| view.update(self.preferences.prefs().forOutput(surface.output.connector).resource_series);
        self.lifecycle.configure(self.preferences.prefs().idle, self.power.on_battery, self.preferences.prefs().reduced_motion);
        self.power.configureSaver(self.preferences.prefs().idle.automatic_saver);
        self.slideshow.configure();
        if (self.plugins) |plugins| plugins.configure(self.preferences.prefs().plugins, self.preferences.prefs().reduced_motion);
        self.authChangedSelf();
        self.configureOsk();
        self.positionPopup();
        self.schedule();
    }
    fn desktopChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        for (self.outputs.items) |output| if (output.wallpaper) |surface| if (surface.desktop_icons) |view| view.update();
        if (self.changed) |notify| notify(self.context.?);
    }
    fn desktopSettings(context: *anyopaque) void {
        const surface: *Surface = @ptrCast(@alignCast(context));
        surface.manager.openSettings(.{ .page = .bar }, null) catch {};
    }
    fn desktopCrop(context: *anyopaque) void {
        const surface: *Surface = @ptrCast(@alignCast(context));
        if (surface.manager.preferences.prefs().background.provider == .skwd_wall_v2) return;
        const path = surface.manager.preferences.prefs().wallpaperForOutput(surface.output.connector).path;
        if (path.len != 0) surface.manager.openCrop(surface.window, surface.output, path, surface.output.connector);
    }
    fn desktopArrange(context: *anyopaque) void {
        const surface: *Surface = @ptrCast(@alignCast(context));
        const self = surface.manager;
        for (self.outputs.items) |o| if (o.wallpaper) |s| if (s.desktop_icons) |view| {
            if (!view.menu_only) {
                view.arrangeByName();
                return;
            }
        };
    }
    fn syncDesktop(self: *Manager) !void {
        const store = self.desktop_directory orelse return;
        const prefs = self.preferences.prefs();
        store.enable(prefs.desktop_icons.enabled);
        // Icons render on one output; every enabled output keeps the desktop menu.
        var desktop_output: ?*Output = null;
        for (self.outputs.items) |o| {
            if (std.mem.eql(u8, o.connector, prefs.desktop_icons.output)) {
                desktop_output = o;
                break;
            }
            if (desktop_output == null or std.mem.order(u8, o.connector, desktop_output.?.connector) == .lt) desktop_output = o;
        }
        for (self.outputs.items) |o| if (o.wallpaper) |surface| {
            const enabled = prefs.desktop_icons.enabled;
            if (!enabled) {
                if (surface.desktop_icons) |view| {
                    surface.wallpaper_overlay.?.removeOverlay(view.root.as(gtk.Widget));
                    view.destroy();
                    surface.desktop_icons = null;
                }
                layer.setKeyboardMode(surface.window, .none);
                continue;
            }
            if (surface.desktop_icons == null) {
                surface.desktop_icons = try DesktopIcons.View.create(surface.window, store, &self.index, surface, desktopSettings, desktopCrop, desktopArrange);
                surface.wallpaper_overlay.?.addOverlay(surface.desktop_icons.?.root.as(gtk.Widget));
            }
            const view = surface.desktop_icons.?;
            // Usable coordinates already contain compositor reservations. Keep
            // a stable additional dock/reveal clearance on the configured edge.
            var left = @max(12, o.usable.x - o.bounds.x + 12);
            var top = @max(12, o.usable.y - o.bounds.y + 12);
            var right = @max(12, o.bounds.width - (o.usable.x - o.bounds.x + o.usable.width) + 12);
            var bottom = @max(12, o.bounds.height - (o.usable.y - o.bounds.y + o.usable.height) + 12);
            const dock = prefs.dockForOutput(o.connector);
            if (dock.enabled) switch (dock.edge) {
                .top => top += 80,
                .bottom => bottom += 80,
                .left => left += 80,
                .right => right += 80,
            };
            if (prefs.forOutput(o.connector).mode == .autohide) switch (o.reservations.bar_edge) {
                .top => top = @max(top, 12 + o.reservations.bar_size),
                .bottom => bottom = @max(bottom, 12 + o.reservations.bar_size),
                .left => left = @max(left, 12 + o.reservations.bar_size),
                .right => right = @max(right, 12 + o.reservations.bar_size),
            };
            const widget = view.root.as(gtk.Widget);
            widget.setMarginStart(left);
            widget.setMarginEnd(right);
            widget.setMarginTop(top);
            widget.setMarginBottom(bottom);
            view.configure(prefs.desktop_icons, prefs.font_size, o.bounds.width - left - right, o.bounds.height - top - bottom, !self.barInhibited() and self.popup == null, desktop_output != o);
            layer.setKeyboardMode(surface.window, if (view.allowed) .on_demand else .none);
        };
    }
    fn authChangedSelf(self: *Manager) void {
        authChanged(self);
    }
    /// The reveal sensor is a window of its own; without the scope class the
    /// transparent `.pearl-shell` rule misses and GTK paints the default background.
    fn styleReveal(self: *Manager, controller: *BarAutohide) void {
        const child = controller.sensor.getChild().?;
        self.preferences.style(controller.sensor.as(gtk.Widget), child);
        child.removeCssClass("background");
    }
    fn styleSurface(self: *Manager, surface: *Surface) void {
        if (surface.appearance_revision == self.preferences.appearance) return;
        surface.appearance_revision = self.preferences.appearance;
        self.preferences.style(surface.window.as(gtk.Widget), surface.panel);
        if (surface.autohide) |controller| self.styleReveal(controller);
        if (surface.kind == .wallpaper or surface.kind == .desktop or surface.kind == .frame) surface.panel.removeCssClass("background");
        if (surface.bar) |bar| bar.styleIslands();
        if (surface.kind == .desktop) {
            releaseOverride(surface);
            styleWallpaperBackground(surface, .{}, false);
        }
        if (surface.wallpaper_stack) |stack| {
            const prefs = self.preferences.prefs();
            const connector = surface.output.connector;
            const wp = prefs.wallpaperForOutput(connector);
            const override = prefs.hasWallpaperOverride(connector);
            const transition = prefs.wallpaper.slideshow.transition;
            // An output with its own wallpaper decodes and crops that image here;
            // every other output shares the service's single global texture.
            const image = if (override) overrideWallpaperTexture(surface, wp) else blk: {
                releaseOverride(surface);
                break :blk if (self.preferences.live) |live| live.texture else null;
            };
            styleWallpaperBackground(surface, wp, override);
            const shown = image != null and (wp.mode == .cover or wp.mode == .contain);
            // Only a replacement image animates; the first paint must not.
            const animated = shown and !prefs.reduced_motion and
                surface.wallpaper_texture != null and image.? != surface.wallpaper_texture.?;
            // Seeded per change so `.random` re-rolls on every rotation.
            const animation = if (animated) slideshow_policy.animation(transition, @intFromPtr(image.?) ^ self.preferences.appearance) else null;
            stack.setTransitionDuration(prefs.wallpaper.slideshow.transition_ms);
            stack.setTransitionType(if (animation) |kind| switch (kind) {
                .fade => .crossfade,
                .slide => .slide_left,
                .rotate => .rotate_left,
                .cover => .over_left,
            } else .none);
            if (shown) {
                const index: u8 = if (animated) surface.wallpaper_index ^ 1 else surface.wallpaper_index;
                const picture = surface.wallpaper_pictures[index].?;
                picture.setPaintable(image.?.as(gdk.Paintable));
                picture.setContentFit(if (wp.mode == .cover) .cover else .contain);
                if (animated) {
                    surface.wallpaper_index = index;
                    stack.setVisibleChildName(if (index == 0) "a" else "b");
                }
            } else {
                for (surface.wallpaper_pictures) |maybe| if (maybe) |picture| picture.setPaintable(null);
            }
            surface.wallpaper_texture = image;
        }
    }
    fn sessionChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
    }
    fn speechChanged(context: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.servicesChanged();
    }
    pub fn settingsAccessibilitySession(context: *anyopaque) ?*const @import("../../aqueous/entities.zig").Session {
        const self: *Manager = @ptrCast(@alignCast(context));
        return self.client.model.get(.session, "session");
    }
    fn checkSettingsSession(self: *Manager) !void {
        if (self.client.availability != .ready) return error.Unavailable;
        const display_session = self.effects.display_session orelse return error.Unavailable;
        if (!std.mem.eql(u8, &display_session, self.client.model.session)) return error.Unavailable;
        const session = self.client.model.get(.session, "session") orelse return error.Unavailable;
        const gate = self.lifecycle.gate;
        if (session.locked or gate.locked or gate.requesting or gate.preparing) return error.Locked;
    }
    pub fn settingsOrcaAvailable(context: *anyopaque) ?bool {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.checkSettingsSession() catch return null;
        return @import("../../settings/launch.zig").orcaAvailable();
    }
    pub fn settingsOrcaPreferences(context: *anyopaque) anyerror!void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (@import("build_options").test_hooks) return error.Unsupported;
        try self.checkSettingsSession();
        const available = @import("../../settings/launch.zig").orcaAvailable() orelse return error.OrcaAvailabilityUnknown;
        if (!available) return error.OrcaUnavailable;
        const launch_context = self.display.getAppLaunchContext();
        defer launch_context.unref();
        launch_context.setTimestamp(0);
        try @import("../../settings/launch.zig").openOrcaPreferences(launch_context.as(gio.AppLaunchContext));
    }
    fn schedulingChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
    }
    fn accountsChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
    }
    fn autostartChanged(_: *anyopaque) void {
        // The shell only launches entries once per session; Settings keeps
        // its own service instance and does not observe this copy.
    }
    fn servicesChanged(self: *Manager) void {
        if (!self.running) return;
        if (self.settings_observer) |notify| notify(self.settings_observer_context.?);
        // Reconcile UI only in an idle callback, outside service signal stacks.
        self.schedule();
    }
    fn kdeconnectChanged(context: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.servicesChanged();
    }
    fn kdeconnectNotify(context: ?*anyopaque, title: []const u8, body: []const u8, urgent: bool) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (!self.session_services.notifications.available) return;
        _ = self.session_services.notifications.warn(title, body, "pearl-phone-symbolic", urgent, 0);
    }
    fn kdeconnectClipboardText(context: ?*anyopaque, text: []const u8) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (self.clipboard.locked) return;
        self.clipboard.copyText(text) catch {};
    }
    fn kdeconnectClipboardImage(context: ?*anyopaque, png: []const u8) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (self.clipboard.locked) return;
        self.clipboard.copyImage(png) catch {};
    }
    fn kdeconnectClipboardExported(context: ?*anyopaque, kind: @import("../../services/clipboard.zig").policy.Kind, bytes: []const u8) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (!self.kdeconnect_started) return;
        const plugin_kind: @import("../../kdeconnect/plugins/clipboard.zig").Kind = switch (kind) {
            .text => .text,
            .png => .image,
        };
        self.kdeconnect.forwardClipboard(plugin_kind, bytes);
    }
    fn kdeconnectNotification(context: ?*anyopaque, note: @import("../../services/kdeconnect.zig").HookNotification) ?u32 {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        const notifications = &self.session_services.notifications;
        if (!notifications.available) return null;
        var record: @import("../../services/notification_policy.zig").Record = .{};
        record.app.set(if (note.app_name.len != 0) note.app_name else "Phone");
        record.summary.set(note.title);
        record.body.set(note.body);
        record.icon.set("pearl-phone-symbolic");
        record.urgency = if (note.urgent) 2 else 1;
        var action_count: usize = 0;
        for (note.actions) |action| {
            if (action_count >= record.actions.len) break;
            record.actions[action_count].key.set(action.key);
            record.actions[action_count].label.set(action.label);
            action_count += 1;
        }
        if (note.replyable and note.reply_id != null and action_count < record.actions.len) {
            record.actions[action_count].key.set("reply");
            record.actions[action_count].label.set(@import("i18n").dtr("pearl", "Reply"));
            action_count += 1;
        }
        record.action_count = action_count;
        if (note.default_action != null) record.default_key.set("default");
        return notifications.postRemote(record, note.replace_id orelse 0);
    }
    fn kdeconnectNotificationAction(context: ?*anyopaque, id: u32, key: []const u8) bool {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, key, "reply")) {
            const view = self.kdeconnectView() orelse return false;
            view.showReply(id);
            self.positionPopup();
            return true;
        }
        return self.kdeconnect.notificationAction(id, key);
    }
    fn kdeconnectPairRequest(context: ?*anyopaque, device_id: []const u8, device_name: []const u8, verification_key: []const u8, serial: u64) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        const view = self.kdeconnectView() orelse return;
        view.showPairRequest(device_id, device_name, verification_key, serial);
        self.positionPopup();
    }
    fn kdeconnectPairRequestClose(context: ?*anyopaque, device_id: []const u8) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (self.popup) |popup| if (popup.kdeconnect) |view| {
            view.closePairRequest(device_id);
            self.positionPopup();
        };
    }
    fn kdeconnectView(self: *Manager) ?*@import("../../desktop/kdeconnect_view.zig").View {
        if (!self.running) return null;
        if (self.popup) |popup| if (self.pane == .kdeconnect) if (popup.kdeconnect) |view| return view;
        const output = blk: {
            if (self.popup) |popup| break :blk popup.output;
            if (self.selected(null)) |current| break :blk current else |_| {}
            if (self.outputs.items.len != 0) break :blk self.outputs.items[0];
            return null;
        };
        self.showPane(output, .kdeconnect) catch return null;
        const popup = self.popup orelse return null;
        return popup.kdeconnect;
    }
    fn kdeconnectNotificationDismiss(context: ?*anyopaque, id: u32) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        _ = self.session_services.notifications.dismissRemote(id, 2);
    }
    fn kdeconnectNotificationClosed(context: ?*anyopaque, id: u32, _: u32) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.kdeconnect.notificationDismissed(id);
    }
    fn kdeconnectForwardNotification(context: ?*anyopaque, record: *const @import("../../services/notification_policy.zig").Record) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (self.session_services.notifications.model.dnd) return;
        self.kdeconnect.forwardNotification(record.id, record.app.slice(), record.summary.slice(), record.body.slice(), record.urgency == 0 or record.history_only);
    }
    fn kdeconnectForwardClose(context: ?*anyopaque, id: u32, _: u32) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.kdeconnect.dismissForwardedNotification(id);
    }
    fn connectivityChanged(context: *anyopaque, _: @import("../../services/audio.zig").Event) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
    }
    fn audioChanged(context: *anyopaque, event: @import("../../services/audio.zig").Event) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
        // Invalidate stale cards even on service loss, before considering new feedback.
        if (self.osd_content) |content| if (content == .volume and !self.validVolume(&content.volume)) self.hideOsd();
        if (self.osd_pending) |content| if (content == .volume and !self.validVolume(&content.volume)) self.cancelPendingOsd();
        if (event == .failure and self.audio.err != null) {
            self.queueOsd(self.audio.err.?);
            return;
        }
        if (self.audio.snapshot_change == .volume) {
            if (self.audio.observed.baseline) |volume| self.queueOsdContent(.{ .volume = volume });
        }
        if (event == .applied) {
            if (self.audio.feedback_write) |write| if (self.audio.find(write.key)) |d| {
                const default = self.audio.default(.sink);
                // The complete-snapshot observer owns default-output volume/mute feedback.
                if (default != null and std.meta.eql(default.?.key, write.key) and (write.volume != null or write.mute != null)) return;
                var buffer: [512]u8 = undefined;
                self.queueOsd(std.fmt.bufPrint(&buffer, "{s} · {d}%{s}", .{ d.label.slice(), d.volume, if (d.mute) " · Muted" else "" }) catch "Audio updated");
            };
        }
    }
    fn validVolume(self: *Manager, volume: *const Osd.Volume) bool {
        const device = self.audio.default(.sink) orelse return false;
        const current = Osd.Volume.from(device);
        return self.audio.ready and volume.sameDevice(&current);
    }
    fn barInhibited(self: *Manager) bool {
        const gate = self.lifecycle.gate;
        const matched = if (self.effects.display_session) |identity| std.mem.eql(u8, &identity, self.client.model.session) else false;
        return (if (self.activity) |broker| broker.inhibited() else false) or !matched or self.client.availability != .ready or (self.lifecycle.session_id.len != 0 and (!gate.available or !gate.active)) or gate.locked or gate.requesting or gate.preparing or self.auth.request != null or self.password.state == .running or (if (self.client.model.get(.session, "session")) |session| session.locked else true);
    }
    /// The bar is switched off for this output. A hand-edited draft hiding
    /// every output still keeps the first bar, so the shell never disappears.
    fn barOff(self: *Manager, o: *const Output) bool {
        const prefs = self.preferences.prefs();
        if (!prefs.barHidden(o.connector)) return false;
        for (self.outputs.items) |other| if (!prefs.barHidden(other.connector)) return true;
        return self.outputs.items.len != 0 and self.outputs.items[0] != o;
    }
    fn osdAllowed(self: *Manager) bool {
        if (!self.running or self.client.availability != .ready) return false;
        const session = self.client.model.get(.session, "session") orelse return false;
        const gate = self.lifecycle.gate;
        return !session.locked and !gate.locked and !gate.requesting and !gate.preparing and
            (self.lifecycle.session_id.slice().len == 0 or (gate.available and gate.active));
    }

    fn weatherChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        for (self.outputs.items) |o| if (o.bar) |s| if (s.bar) |bar| bar.update();
        // An open forecast popup follows the refreshed snapshot live.
        if (self.popup) |surface| if (surface.weather) |view| view.update();
    }

    fn powerChanged(context: *anyopaque, event: @import("../../services/power.zig").Event) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
        // Invalidate stale cards even on service loss, before considering new feedback.
        if (self.osd_content) |content| if (content == .brightness and !self.validBrightness(&content.brightness)) self.hideOsd();
        if (self.osd_pending) |content| if (content == .brightness and !self.validBrightness(&content.brightness)) self.cancelPendingOsd();
        if (event == .failure and self.power.err != null) {
            self.queueOsd(self.power.err.?);
            return;
        }
        if (self.power.brightness_change == .brightness) {
            if (self.power.observed.baseline) |brightness| self.queueOsdContent(.{ .brightness = brightness });
        }
        // The complete-snapshot observer owns brightness feedback; a failed write
        // changes no sysfs file, so it only ever produces the error text above.
        if (event == .applied and self.power.feedback != .brightness) self.queueOsd("Power service accepted the change");
        self.batteryAlarm();
    }
    /// Low-battery warnings reach both surfaces on purpose: the notification
    /// persists and stays readable on the lock screen, while the OSD catches an
    /// unlocked desktop. Only a level actually crossed produces anything.
    fn batteryAlarm(self: *Manager) void {
        const level = self.power.takeAlarm();
        if (self.battery_warning != 0 and self.power.plugged()) {
            _ = self.session_services.notifications.close(self.battery_warning, 3);
            self.battery_warning = 0;
        }
        const crossed = level orelse return;
        const critical = crossed == .critical;
        const summary = switch (crossed) {
            .low => @import("i18n").dtr("pearl", "Low battery"),
            .very_low => @import("i18n").dtr("pearl", "Battery very low"),
            .critical => @import("i18n").dtr("pearl", "Critical battery level"),
        };
        const percent = if (self.power.percentage_valid) self.power.percentage else null;
        // An absent estimate stays absent; it is never reported as zero time left.
        const minutes = @divTrunc(self.power.time_to_empty, 60);
        var buffer: [512]u8 = undefined;
        const charge: [:0]const u8 = if (percent) |n|
            (if (minutes > 0) @import("i18n").fmt(&buffer, "{d:.0}% remaining · about {d} h {d} min left", .{ n, @divTrunc(self.power.time_to_empty, 3600), @mod(minutes, 60) }) else @import("i18n").fmt(&buffer, "{d:.0}% charge remaining", .{n}))
        else if (minutes > 0)
            @import("i18n").fmt(&buffer, "About {d} h {d} min left", .{ @divTrunc(self.power.time_to_empty, 3600), minutes })
        else
            "";
        const advice: [:0]const u8 = if (critical) @import("i18n").dtr("pearl", "Connect power now to avoid losing unsaved work.") else "";
        var detail: [1024]u8 = undefined;
        const text: [:0]const u8 = if (charge.len != 0 and advice.len != 0)
            @import("i18n").fmt(&detail, "{s} {s}", .{ charge, advice })
        else if (charge.len != 0) charge else if (advice.len != 0) advice else @import("i18n").dtr("pearl", "Charge is running low.");
        const notifications = &self.session_services.notifications;
        self.battery_warning = notifications.warn(summary, text, power_presentation.icon(self.power.battery_state, percent), critical, self.battery_warning) orelse self.battery_warning;
        var osd: [256]u8 = undefined;
        self.queueOsd(if (percent) |n| @import("i18n").fmt(&osd, "{s} · {d:.0}%", .{ summary, n }) else summary);
    }
    fn validBrightness(self: *Manager, brightness: *const Osd.Brightness) bool {
        const device = self.power.displays.find(brightness.name.slice()) orelse return false;
        return self.power.deviceAvailable(device);
    }
    fn queueOsd(self: *Manager, text: []const u8) void {
        var content: Osd.Content = .{ .text = .{} };
        content.text.set(text);
        self.queueOsdContent(content);
    }
    fn queueOsdContent(self: *Manager, content: Osd.Content) void {
        if (!self.osdAllowed()) return;
        var output = if (self.osd) |surface| surface.output else self.osd_pending_output orelse (self.selected(null) catch return);
        if (content == .brightness) if (self.power.displays.find(content.brightness.name.slice())) |device| {
            for (self.outputs.items) |candidate| {
                if (self.client.model.get(.output, candidate.id)) |entity| {
                    if (device.output.len != 0 and std.mem.eql(u8, entity.name, device.output.slice())) {
                        output = candidate;
                        break;
                    }
                }
            }
        };
        self.osd_pending = content;
        self.osd_pending_output = output;
        if (self.osd_flush == 0) self.osd_flush = glib.timeoutAdd(80, flushOsd, self);
    }
    fn cancelPendingOsd(self: *Manager) void {
        if (self.osd_flush != 0) _ = glib.Source.remove(self.osd_flush);
        self.osd_flush = 0;
        self.osd_pending = null;
        self.osd_pending_output = null;
    }
    fn flushOsd(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        self.osd_flush = 0;
        const content = self.osd_pending orelse return 0;
        const output = self.osd_pending_output orelse return 0;
        self.osd_pending = null;
        self.osd_pending_output = null;
        if (content == .volume and !self.validVolume(&content.volume)) return 0;
        if (content == .brightness and !self.validBrightness(&content.brightness)) return 0;
        self.showOsd(output, content, 1800) catch {};
        return 0;
    }
    fn positionOsd(surface: *Surface) void {
        const output = surface.output;
        // A zero exclusive zone already places the surface inside the compositor's
        // usable area. Adding our reservation again would double the bottom gap.
        const clearance = barPlacementBounds(output);
        const extra = (output.usable.y + output.usable.height) - (clearance.y + clearance.height);
        layer.setMargin(surface.window, .bottom, @min(24 + extra, @max(0, output.usable.height - 100)));
        surface.window.setDefaultSize(@max(1, @min(320, output.usable.width - 32)), -1);
    }
    fn showOsd(self: *Manager, output: *Output, content: Osd.Content, duration: u32) !void {
        if (!self.osdAllowed()) return error.Unavailable;
        _ = try self.selected(output.id);
        if (self.osd != null and self.osd.?.output != output) self.hideOsd();
        const surface = self.osd orelse try self.create(output, .osd);
        self.osd = surface;
        if (self.osd_view == null) self.osd_view = Osd.View.init(object.ext.cast(gtk.Box, surface.panel).?);
        self.osd_content = content;
        self.osd_text = content.summary();
        self.osd_view.?.update(&content);
        positionOsd(surface);
        surface.window.present();
        if (self.osd_source != 0) _ = glib.Source.remove(self.osd_source);
        self.osd_source = glib.timeoutAdd(duration, osdExpired, self);
    }
    fn chooseLauncher(context: *anyopaque, output_id: []const u8, request: LauncherPicker.Request) !void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.picker_request = request;
        defer self.picker_request = null;
        try self.showPane(try self.selected(output_id), .launcher_picker);
    }
    fn appsChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.schedule();
    }
    fn refreshClocks(self: *Manager, zones_changed: bool) void {
        const now = glib.DateTime.newNowUtc() orelse return;
        defer now.unref();
        // Release zones across all bars before re-resolving GLib's shared objects.
        if (zones_changed) for (self.outputs.items) |o| if (o.bar) |surface| if (surface.bar) |bar| {
            for (bar.clock_views.items) |*view| view.deinit();
        };
        for (self.outputs.items) |o| if (o.bar) |surface| if (surface.bar) |bar| {
            if (zones_changed) bar.reloadClockZones();
            bar.tickAt(now);
        };
    }
    fn monitorClock(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        const real = glib.getRealTime();
        const monotonic = glib.getMonotonicTime();
        const stamp = @import("../../desktop/clock_time.zig").databaseStamp();
        const changed = stamp != self.clock_zone_stamp;
        const gap = monotonic - self.clock_last_monotonic;
        if (changed or gap > 2000000 or @abs((real - self.clock_last_real) - gap) > 500000) {
            self.refreshClocks(changed);
            if (self.clock_source != 0) _ = glib.Source.remove(self.clock_source);
            self.clock_source = 0;
            self.armClock();
        }
        self.clock_zone_stamp = stamp;
        self.clock_last_real = real;
        self.clock_last_monotonic = monotonic;
        return 1;
    }
    fn armClock(self: *Manager) void {
        if (self.clock_monitor == 0) {
            self.clock_last_real = glib.getRealTime();
            self.clock_last_monotonic = glib.getMonotonicTime();
            self.clock_zone_stamp = @import("../../desktop/clock_time.zig").databaseStamp();
            self.clock_monitor = glib.timeoutAdd(1000, monitorClock, self);
        }
        const now = glib.DateTime.newNowLocal() orelse return;
        defer now.unref();
        const ms: c_uint = @intCast((60 - now.getSecond()) * 1000);
        self.clock_source = glib.timeoutAdd(ms, clockTick, self);
    }
    fn clockTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        self.clock_source = 0;
        self.refreshClocks(false);
        if (self.running) self.armClock();
        return 0;
    }
    pub fn settingsLauncherIconRetry(context: *anyopaque, selection: @import("../../desktop/launcher_icon_policy.zig").Config) !void {
        const self: *Manager = @ptrCast(@alignCast(context));
        // Retry only artwork already committed for a display. An unsaved
        // preview can never change that display's selected artwork.
        for (self.outputs.items) |output| {
            if (output.bar) |surface| if (surface.bar) |bar| {
                if (bar.launcher_icon.selection.eql(selection)) try bar.launcher_icon.want(selection, true);
            };
        }
    }
    pub fn settingsLayoutRows(context: *anyopaque, alloc: std.mem.Allocator) ![]const @import("../../settings/live_protocol.zig").Row {
        const self: *Manager = @ptrCast(@alignCast(context));
        const ui = @import("../../settings/live_protocol.zig");
        const p = @import("../../settings/editor_protocol.zig");
        var rows: std.ArrayList(ui.Row) = .empty;
        const layout = if (self.layout) |*v| v else return &.{};
        for (self.outputs.items) |output| {
            const stamp = self.workspaceStamp(output);
            const current = self.layout_stamp == stamp and std.mem.eql(u8, output.connector, layout.output[0..layout.output_len]);
            var controls: std.ArrayList(ui.Control) = .empty;
            try controls.append(alloc, try ui.button(alloc, "query", "Read workspace layout", .@"layout.get", .{ .output = output.id, .generation = p.num(stamp) }, layout.global != null and layout.manager == null));
            for (@import("../../platform/wayland/layout.zig").names) |name| try controls.append(alloc, try ui.button(alloc, name, name, .@"layout.set", .{ .output = output.id, .generation = p.num(stamp), .layout = name }, layout.global != null and layout.manager == null));
            try rows.append(alloc, .{ .id = output.id, .title = try std.fmt.allocPrint(alloc, "{s} · Workspace layout", .{output.connector}), .detail = if (current) layout.err orelse layout.value[0..layout.value_len] else "Choose a layout for this output’s active workspace.", .controls = controls.items });
        }
        return rows.items;
    }
    pub fn settingsLayoutAction(context: *anyopaque, value: @import("../../settings/live_protocol.zig").Layout) !void {
        const self: *Manager = @ptrCast(@alignCast(context));
        const output = try self.selected(value.output);
        if (try @import("../../settings/editor_protocol.zig").number(value.generation) != self.workspaceStamp(output)) return error.Stale;
        try self.queryLayout(output, value.layout);
    }
    fn layoutChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        if (self.popup) |popup| if (popup.control) |panel| panel.update();
        if (self.settings_observer) |notify| notify(self.settings_observer_context.?);
    }
    fn captureChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        if (self.capture_feedback and !self.capture.pending()) {
            self.capture_feedback = false;
            if (!self.capture.locked) self.queueOsd(self.capture.message);
        }
        self.schedule();
    }
    fn nightLightChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.servicesChanged();
    }
    fn nativeChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.schedule();
        if (self.changed) |notify| notify(self.context.?);
    }
    fn unwatchMonitors(self: *Manager) void {
        for (self.monitor_watches.items) |watch| {
            if (object.signalHandlerIsConnected(watch.monitor.as(object.Object), watch.signal) != 0) object.signalHandlerDisconnect(watch.monitor.as(object.Object), watch.signal);
            watch.monitor.unref();
        }
        self.monitor_watches.clearRetainingCapacity();
    }
    fn watchMonitors(self: *Manager) void {
        self.unwatchMonitors();
        const monitors = self.display.getMonitors();
        for (0..@min(monitors.getNItems(), 64)) |i| {
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(monitors.getItem(@intCast(i)) orelse continue));
            const signal = object.Object.signals.notify.connect(monitor.as(object.Object), *Manager, monitorChanged, self, .{});
            self.monitor_watches.append(a, .{ .monitor = monitor, .signal = signal }) catch {
                object.signalHandlerDisconnect(monitor.as(object.Object), signal);
                monitor.unref();
            };
        }
    }
    fn monitorChanged(_: *object.Object, _: *object.ParamSpec, self: *Manager) callconv(.c) void {
        if (self.notes_desktop) |desk| desk.reapplyGeometry();
        self.schedule();
    }
    fn monitorsChanged(_: *gio.ListModel, position: c_uint, removed: c_uint, _: c_uint, self: *Manager) callconv(.c) void {
        // GDK removes a disconnected output from its monitor model before it
        // emits GdkMonitor::invalidate. gtk4-layer-shell reacts to that signal
        // from a connect_after handler by remapping every window on the monitor
        // with no requested output, and Aqueous then assigns those windows to
        // another output. Retire the removed monitors' outputs while the model
        // change is still being delivered, before the invalidation and remap.
        if (removed != 0) {
            const first: usize = @min(position, self.monitor_watches.items.len);
            const end: usize = @min(first + removed, self.monitor_watches.items.len);
            var i: usize = 0;
            while (i < self.outputs.items.len) {
                const monitor = self.outputs.items[i].monitor;
                var gone = false;
                for (self.monitor_watches.items[first..end]) |watch| {
                    if (watch.monitor == monitor) {
                        gone = true;
                        break;
                    }
                }
                if (gone) self.retireOutput(i) else i += 1;
            }
        }
        self.watchMonitors();
        if (self.notes_desktop) |desk| desk.reapplyGeometry();
        self.schedule();
    }
    /// Remove one output and every surface that belongs to it. Used by the
    /// normal model sweep and by monitor removal, which must destroy the
    /// layer-shell windows before gtk4-layer-shell remaps them onto another output.
    fn retireOutput(self: *Manager, index: usize) void {
        const o = self.outputs.items[index];
        if (self.capture.target) |target| if (std.mem.eql(u8, target.name.slice(), o.connector)) self.capture.cancel();
        if (self.popup != null and self.popup.?.output == o) {
            log.info("event=popup-close-reason reason=output-removed", .{});
            self.hidePopup();
        }
        self.hideIdentifiers();
        if ((self.osd != null and self.osd.?.output == o) or self.osd_pending_output == o) self.hideOsd();
        if (self.osk != null and self.osk.?.output == o) self.hideOsk();
        if (self.notification != null and self.notification.?.output == o) self.hideNotifications();
        if (self.switcher != null and self.switcher.?.output == o) self.hideSwitcher();
        if (o.wallpaper) |surface| self.closeCropFor(surface.window);
        _ = self.outputs.orderedRemove(index);
        o.destroy();
    }
    fn syncIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        self.sync_source = 0;
        self.sync() catch |err| log.debug("event=surface-error error={s}", .{@errorName(err)});
        return 0;
    }
    fn sync(self: *Manager) !void {
        if (self.popup) |popup| {
            const picker_open = (if (popup.settings) |view| view.wallpaper_picker != null or view.greeter_sync.picker != null else false) or (if (popup.kdeconnect) |view| view.hasPicker() else false);
            // The crop editor is a layer-shell window of its own, so while it is
            // open it holds the activation the popup would otherwise keep; that
            // is the editor working, not the popup being dismissed.
            const crop_open = if (self.crop) |editor| editor.parentIs(popup.window) else false;
            var seat_focus_lost = false;
            if (self.client.model.focus(null)) |focus| {
                if (focus.seat.focus_kind == .layer_surface) {
                    popup.popup_had_seat_focus = true;
                } else seat_focus_lost = popup.popup_had_seat_focus;
            } else |_| {}
            if (!picker_open and !crop_open and (seat_focus_lost or (popup.popup_had_focus and popup.window.isActive() == 0))) {
                log.debug("event=popup-close-reason reason=focus-lost", .{});
                self.hidePopup();
            }
        }
        self.night_light.configure(self.preferences.prefs().night_light);
        self.night_light.refresh();
        if (self.capture_hide) {
            self.capture_hide = false;
            if (self.pane == .clipboard_capture) {
                log.info("event=popup-close-reason reason=capture-hide", .{});
                self.hidePopup();
            }
        }
        self.lifecycle.sync();
        self.lifecycle.configure(self.preferences.prefs().idle, self.power.on_battery, self.preferences.prefs().reduced_motion);
        if (self.plugins) |plugins| plugins.configure(self.preferences.prefs().plugins, self.preferences.prefs().reduced_motion);
        self.syncClipboardPrivacy();
        if (self.barInhibited()) {
            log.info("event=popup-close-reason reason=bar-inhibited", .{});
            self.hidePopup();
        }
        if (!self.osdAllowed()) self.hideOsd();
        if (!self.osdAllowed()) self.hideOsk();
        if (self.lifecycle.gate.locked or self.lifecycle.gate.requesting or self.lifecycle.gate.preparing or (self.lifecycle.session_id.slice().len != 0 and !self.lifecycle.gate.active)) self.hideIdentifiers();
        if (self.settings_observer) |notify| notify(self.settings_observer_context.?);
        self.auth.setSession(self.lifecycle.session_id.slice(), self.lifecycle.gate.available and self.lifecycle.gate.active and !self.lifecycle.gate.locked and !self.lifecycle.gate.requesting and !self.lifecycle.gate.preparing);
        self.syncSettingsAccess();
        self.syncBorderTheme();
        self.syncPluginDisplay();
        if (self.client.availability != .ready) {
            self.notes.clearSpoolScope();
            self.session_services.notifications.setLocked(true);
            self.clear();
            return;
        }
        const identity = self.effects.display_session orelse {
            self.notes.clearSpoolScope();
            return;
        };
        if (!std.mem.eql(u8, &identity, self.client.model.session)) {
            self.notes.clearSpoolScope();
            self.clear();
            return error.SessionDisplayMismatch;
        }
        syncNotesSpoolScope(self);
        self.syncAqueousOutputs();
        if (self.decorations) |*decorations| {
            const live_palette = if (self.preferences.live) |live| live.palette else @import("libpearl").theme.dark;
            const decoration_theme = @import("../../config/decoration_theme.zig");
            const prefs = self.preferences.prefs();
            decorations.sync(&self.client.model, live_palette, .{
                .font = prefs.font,
                .font_size_px = prefs.font_size,
                .corner_radius = self.decorationCornerRadius(),
                .shadows = !prefs.reduced_motion,
                .border = decoration_theme.settings(self.aqueous_settings.value(), live_palette),
            });
        }
        if (self.window_menu) |menu| {
            if (self.client.model.get(.window, menu.window_id) == null) {
                menu.close();
                self.window_menu = null;
            }
        }
        // Autostart runs once per login session, after the compositor session
        // is verified and unlocked; a session that starts locked defers to the
        // first unlocked sync. The service claims a login-session marker so a
        // shell or compositor restarted within the same login does not launch
        // entries again.
        if (!self.autostart_launched) {
            const locked = if (self.client.model.get(.session, "session")) |session| session.locked else true;
            if (!locked) {
                switch (self.lifecycle.loginSession()) {
                    .resolved => |login_session| {
                        self.autostart_launched = true;
                        self.autostart.launch(self.display, login_session);
                    },
                    .pending => {},
                    .unavailable => {
                        self.autostart_launched = true;
                        log.warn("event=autostart-session-fallback reason=login-session-unavailable", .{});
                        self.autostart.launch(self.display, self.client.model.session);
                    },
                }
            }
        }
        try self.tasks.update(&self.client.model, &self.index, self.preferences.prefs().application_launchers, self.preferences.prefs().pinned_apps);
        for (self.outputs.items) |o| o.seen = false;
        const background_plan = self.currentBackgroundPlan();
        const monitors = self.display.getMonitors();
        var values = self.client.model.entities.valueIterator();
        while (values.next()) |entity| {
            if (entity.* != .output or !entity.output.enabled or !entity.output.powered) continue;
            const record = entity.output;
            var found: ?*gdk.Monitor = null;
            var matches: usize = 0;
            for (0..monitors.getNItems()) |i| {
                const item = monitors.getItem(@intCast(i)) orelse continue;
                const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
                defer monitor.unref();
                const connector = monitor.getConnector() orelse continue;
                if (std.mem.eql(u8, record.name, std.mem.span(connector)) and monitor.isValid() != 0) {
                    found = monitor;
                    matches += 1;
                }
            }
            if (matches != 1) continue;
            var output: ?*Output = null;
            for (self.outputs.items) |o| if (std.mem.eql(u8, o.id, record.id) and std.mem.eql(u8, o.connector, record.name) and o.monitor == found.?) {
                output = o;
                break;
            };
            const bounds = try rectangle(record.bounds);
            const usable = try rectangle(record.usable_bounds);
            if (output == null) {
                if (self.outputs.items.len >= 16) return error.TooManyOutputs;
                const o = try a.create(Output);
                errdefer a.destroy(o);
                const id = try a.dupe(u8, record.id);
                errdefer a.free(id);
                const connector = try a.dupeSentinel(u8, record.name, 0);
                errdefer a.free(connector);
                _ = found.?.ref();
                o.* = .{ .manager = self, .id = id, .connector = connector, .monitor = found.?, .bounds = bounds, .usable = usable, .scale = record.scale };
                errdefer o.monitor.unref();
                o.background_plan = background_plan;
                if (background_plan != .none) {
                    o.wallpaper = try self.create(o, if (background_plan == .desktop) .desktop else .wallpaper);
                    errdefer o.wallpaper.?.destroy();
                }
                const bar_pref = self.preferences.prefs().forOutput(o.connector);
                try o.reservations.bar(bar_pref.edge, bar_pref.size);
                o.bar = try self.create(o, .bar);
                errdefer o.bar.?.destroy();
                try o.bar.?.bar.?.configure(bar_pref.groups, bar_pref.clocks);
                o.bar_content_hash = try self.barContentHash(bar_pref);
                o.dock = try @import("../../desktop/dock.zig").Dock.create(self.app, o.monitor, &self.effects, self.client, &self.index, &self.tasks, &self.preferences, o.id, self, appsChanged);
                o.dock.?.choose_launcher = chooseLauncher;
                o.dock.?.pinboard = self.pinboard;
                errdefer o.dock.?.destroy();
                try self.outputs.append(a, o);
                output = o;
                log.info("event=output-mapped id={s} connector={s} scale={d} renderer={s} gpu_agreement=unverified session_hash={f}", .{ o.id, o.connector, o.scale, rendererName(o.bar.?.window), diagnostics.fingerprint(self.client.model.session) });
            }
            const o = output.?;
            o.seen = true;
            if (o.background_plan != background_plan) try self.replaceBackgroundSurface(o, background_plan);
            if (o.preferences_revision != self.preferences.appearance) {
                if (self.popup != null and self.pane == .running_apps) {
                    log.info("event=popup-close-reason reason=running-apps-appearance", .{});
                    self.hidePopup();
                }
                const pref = self.preferences.prefs().forOutput(o.connector);
                try o.reservations.bar(pref.edge, pref.size);
                o.bar.?.edge = pref.edge;
                sizeEdge(o.bar.?, pref.edge, pref.size);
                if (pref.attached) o.bar.?.panel.addCssClass("pearl-bar-attached") else o.bar.?.panel.removeCssClass("pearl-bar-attached");
                try o.bar.?.bar.?.launcher_icon.want(pref.launcher_icon, false);
                o.bar.?.bar.?.setWorkspaceMode(pref.workspace_mode);
                o.bar.?.bar.?.running_apps_per_window = pref.running_apps_per_window;
                o.bar.?.bar.?.setResourceMode(pref.resource_mode);
                o.bar.?.bar.?.setMediaArt(pref.media_art);
                o.bar.?.bar.?.setTrayMaxIcons(pref.tray_max_icons);
                if (o.bar.?.bar.?.islands != pref.islands) if (o.bar.?.autohide) |controller| controller.clearGesture();
                o.bar.?.bar.?.setIslands(pref.islands);
                const content_hash = try self.barContentHash(pref);
                if (o.bar_content_hash == null or o.bar_content_hash.? != content_hash) {
                    if (o.bar.?.autohide) |controller| controller.clearGesture();
                    if (self.popup != null and self.popup.?.output == o) {
                        log.info("event=popup-close-reason reason=bar-content", .{});
                        self.hidePopup();
                    }
                    try o.bar.?.bar.?.configure(pref.groups, pref.clocks);
                    o.bar_content_hash = content_hash;
                }
                self.preferences.style(o.bar.?.window.as(gtk.Widget), o.bar.?.panel);
                o.bar.?.bar.?.styleIslands();
                try o.bar.?.bar.?.setBorderRadius(pref.radius);
                o.bar.?.effects.islands = if (pref.islands) &o.bar.?.bar.?.sections else null;
                o.bar.?.effects.radius = pref.radius;
                o.preferences_revision = self.preferences.appearance;
            }
            const changed = !std.meta.eql(o.bounds, bounds) or !std.meta.eql(o.usable, usable);
            self.capture.validateTarget(o.connector, bounds.width, bounds.height);
            o.bounds = bounds;
            o.usable = usable;
            o.scale = record.scale;
            if (o.bar) |s| if (s.bar) |bar| {
                const vertical = s.edge == .left or s.edge == .right;
                bar.geometry(vertical, (if (vertical) bounds.height else bounds.width) - 2 * barEnds(s));
                try bar.setBackgroundOpacity(self.preferences.prefs().forOutput(o.connector).background_opacity, self.preferences.barBackgroundColor(s.panel));
                bar.setThemeVariant(self.preferences.prefs().theme.variant == .dark);
                bar.update();
            };
            const gate = self.lifecycle.gate;
            const dock_locked = self.client.model.get(.session, "session").?.locked or gate.locked or gate.requesting or gate.preparing or self.auth.request != null or (self.lifecycle.session_id.slice().len != 0 and (!gate.available or !gate.active)) or self.lifecycle.saver_on;
            if (dock_locked and (self.pane == .running_apps or self.pane == .launcher_picker)) {
                log.info("event=popup-close-reason reason=dock-locked", .{});
                self.hidePopup();
            }
            if (suspendTasks(o)) |host| host.setSensitive(@intFromBool(!dock_locked));
            const off = self.barOff(o);
            o.bar.?.bar_off = off;
            if (o.bar.?.autohide) |controller| {
                var fullscreen = false;
                var windows = self.client.model.entities.valueIterator();
                while (windows.next()) |entity_| if (entity_.* == .window) {
                    const win = entity_.window;
                    if (win.visible and !win.minimized and win.fullscreen and win.output != null and std.mem.eql(u8, win.output.?, o.id)) fullscreen = true;
                };
                controller.configure(self.preferences.prefs().forOutput(o.connector).mode, o.bar.?.edge, o.reservations.bar_size, self.barInhibited(), fullscreen, self.lifecycle.saver_on, off);
            } else {
                o.bar.?.window.as(gtk.Widget).setVisible(@intFromBool(!off));
                layer.setExclusiveZone(o.bar.?.window, if (off) -1 else o.reservations.bar_size);
            }
            if (o.dock) |dock| {
                const dock_prefs = self.preferences.prefs().dockForOutput(o.connector);
                const opacity: BarOpacity.Config = if (dock_prefs.opacity_sync) self.preferences.prefs().forOutput(o.connector).background_opacity else .{ .mode = .custom, .percent = dock_prefs.background_opacity.percent };
                try dock.setBackgroundOpacity(opacity, self.preferences.barBackgroundColor(dock.scroll.as(gtk.Widget)));
                try dock.update(dock_prefs, o.reservations.bar_edge, bounds, dock_locked);
            }
            // The bar-widget dock shares the standalone dock's preferences;
            // the bar itself owns background, blur and visibility. Icons stay
            // at the configured dock size, only shrinking when the inner bar
            // thickness cannot fit them plus the measured strip chrome, and
            // the scrolled window clamps the strip's request to that same
            // thickness so the bar never resizes and the dots never clip.
            if (o.bar.?.bar.?.dock_widget) |widget| {
                var dock_prefs = self.preferences.prefs().dockForOutput(o.connector);
                // Use the configured size, not reservations.bar_size: the bar's
                // measured height is written back there after each paint, so a
                // stretched bar would otherwise feed its own oversize icons.
                const bar_pref = self.preferences.prefs().forOutput(o.connector);
                const vertical = o.reservations.bar_edge == .left or o.reservations.bar_edge == .right;
                // The panel keeps the configured thickness in both modes; a
                // floating gap lives outside it, in the surface, so the strip
                // gets the same budget attached or floating.
                const inner = @as(i32, bar_pref.size);
                dock_prefs.icon_size = @import("../../desktop/dock_policy.zig").embeddedIconSize(dock_prefs.icon_size, inner, widget.crossChrome(vertical));
                try widget.update(dock_prefs, o.reservations.bar_edge, bounds, dock_locked);
                widget.scroll.setMaxContentWidth(if (vertical) inner else -1);
                widget.scroll.setMaxContentHeight(if (vertical) -1 else inner);
            }
            try self.syncPluginOverlays(o, dock_locked);
            if (self.osd) |surface| if (surface.output == o) positionOsd(surface);
            if (self.osk) |surface| if (surface.output == o) positionOsk(surface);
            if (changed and self.popup != null and self.popup.?.output == o) self.positionPopup();
        }
        var i: usize = 0;
        while (i < self.outputs.items.len) {
            if (!self.outputs.items[i].seen) {
                self.retireOutput(i);
            } else i += 1;
        }
        try self.syncDesktop();
        self.syncOsk();
        self.syncPopupDismissRegions();
        try self.syncSwitcher();
        if (self.popup) |popup| if (popup.launcher_picker) |view| {
            if (view.update()) {
                log.debug("event=popup-close-reason reason=launcher-picker", .{});
                self.hidePopup();
            }
        };
        if (self.popup) |popup| {
            if (popup.running_apps) |view| try view.update();
            if (popup.launcher) |launcher| launcher.refresh();
            if (popup.clipboard_capture) |view| view.update();
            if (popup.scheduling) |view| view.update();
            if (popup.control) |panel| panel.update();
            if (popup.notifications) |view| view.update();
            if (popup.media) |view| view.update();
            if (popup.kdeconnect) |view| view.update() catch {};
            if (popup.tray) |view| {
                const bar = if (popup.output.bar) |surface| surface.bar else null;
                view.setBar(if (bar) |b| b.tray else null);
                view.update();
            }
            // A longer status line, such as a failure reason, can add a line.
            if (self.pane == .tray or self.pane == .scheduling or self.pane == .media) self.positionPopup();
            if (popup.control != null and self.layout_stamp != self.workspaceStamp(popup.output)) {
                self.layout.?.cancel();
                self.queryLayout(popup.output, null) catch {};
            }
        }
        if (self.error_pending) {
            self.error_pending = false;
            if (self.popup) |popup| {
                if (popup.launcher) |launcher| launcher.message.setText(@import("i18n").dtr("pearl", "The desktop action could not be confirmed."));
            }
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            _ = self.control(.{ .op = .osd_show, .text = @import("i18n").dtr("pearl", "The desktop action could not be completed."), .duration_ms = 3000 }, arena.allocator()) catch "";
        }
        self.session_services.notifications.setLocked(self.client.model.get(.session, "session").?.locked);
        if (self.notes.started) {
            self.notes.setLocked(self.privacyLocked());
            self.notes.setNotificationsUsable(self.session_services.started and self.session_services.notifications.available);
            if (!self.notes.locked) if (ensureNotesDesktop(self)) |desk| desk.sync();
        }
        try self.syncNotifications();
        if (self.client.model.get(.session, "session").?.locked) {
            self.syncSettingsAccess();
            log.info("event=popup-close-reason reason=locked", .{});
            self.hidePopup();
            self.hideIdentifiers();
            self.hideOsd();
        }
    }
    fn barContentHash(self: *Manager, bar_prefs: anytype) !u64 {
        const content = try std.json.Stringify.valueAlloc(a, .{ .groups = bar_prefs.groups, .clocks = bar_prefs.clocks, .resource_mode = bar_prefs.resource_mode, .plugins = self.preferences.prefs().plugins }, .{});
        defer a.free(content);
        return std.hash.Wyhash.hash(0, content);
    }
    fn create(self: *Manager, output: *Output, kind: Kind) !*Surface {
        const s = try a.create(Surface);
        errdefer a.destroy(s);
        const window = gtk.ApplicationWindow.new(self.app).as(gtk.Window);
        _ = window.ref();
        errdefer {
            window.destroy();
            window.unref();
        }
        window.setTitle(@import("i18n").dtr("pearl", "Pearl"));
        @import("libpearl").scope(window.as(gtk.Widget), &.{ "pearl-dark", "pearl-shell" });
        layer.initForWindow(window);
        layer.setMonitor(window, output.monitor);
        layer.setNamespace(window, switch (kind) {
            .wallpaper => "pearl:wallpaper",
            .desktop => "pearl:desktop",
            .bar => "pearl:bar",
            .popup => "pearl:popup",
            .switcher => "pearl:window-switcher",
            .osd => "pearl:osd",
            .osk => "pearl:osk",
            .notification => "pearl:notification",
            .frame => "pearl:frame-exclusion",
        });
        layer.setLayer(window, switch (kind) {
            .wallpaper => .background,
            .desktop => .bottom,
            .bar, .frame => .top,
            .switcher, .popup, .osd, .osk, .notification => .overlay,
        });
        layer.setExclusiveZone(window, 0);
        // Flyouts must yield to application activation and monitor/workspace bindings.
        layer.setKeyboardMode(window, if (kind == .popup) .on_demand else .none);
        const panel = gtk.Box.new(.vertical, 12);
        const panel_widget = panel.as(gtk.Widget);
        _ = panel_widget.ref();
        errdefer panel_widget.unref();
        if (kind != .wallpaper and kind != .desktop and kind != .frame) panel_widget.addCssClass("pearl-surface-panel");
        s.* = .{ .manager = self, .output = output, .kind = kind, .window = window, .panel = panel_widget };
        errdefer {
            if (s.bar) |bar| bar.destroy();
            if (s.launcher) |launcher| launcher.destroy();
            if (s.launcher_picker) |view| view.destroy();
            if (s.running_apps) |view| view.destroy();
            if (s.clipboard_capture) |view| view.destroy();
            if (s.emoji) |view| view.destroy();
            if (s.osk) |view| view.destroy();
            if (s.control) |panel_control| panel_control.destroy();
            if (s.calendar) |view| view.destroy();
            if (s.wallpapers) |view| view.destroy();
            if (s.scheduling) |view| view.destroy();
            if (s.resources) |view| view.destroy();
            if (s.weather) |view| view.destroy();
            if (s.notifications) |view| view.destroy();
            if (s.media) |view| view.destroy();
            if (s.tray) |view| view.destroy();
            if (s.kdeconnect) |view| view.destroy();
            if (s.aqueous_settings) |view| view.destroy();
            if (s.settings) |view| view.destroy();
        }
        if (kind == .wallpaper or kind == .bar or kind == .desktop) {
            const click = gtk.GestureClick.new();
            click.as(gtk.GestureSingle).setButton(0);
            click.as(gtk.EventController).setPropagationPhase(.capture);
            _ = gtk.GestureClick.signals.pressed.connect(click, *Surface, otherOutputPressed, s, .{});
            window.as(gtk.Widget).addController(click.as(gtk.EventController));
        }
        switch (kind) {
            .wallpaper => {
                window.as(gtk.Widget).addCssClass("pearl-wallpaper");
                anchors(window, null);
                layer.setExclusiveZone(window, -1);
                // Two stacked pictures so a wallpaper change can crossfade or slide.
                const stack = gtk.Stack.new();
                stack.as(gtk.Widget).setHexpand(1);
                stack.as(gtk.Widget).setVexpand(1);
                for (0..2) |i| {
                    const picture = gtk.Picture.new();
                    picture.setCanShrink(1);
                    picture.as(gtk.Widget).setHexpand(1);
                    picture.as(gtk.Widget).setVexpand(1);
                    _ = stack.addNamed(picture.as(gtk.Widget), if (i == 0) "a" else "b");
                    s.wallpaper_pictures[i] = picture;
                }
                stack.setVisibleChildName("a");
                const overlay = gtk.Overlay.new();
                overlay.setChild(stack.as(gtk.Widget));
                overlay.as(gtk.Widget).setVexpand(1);
                overlay.as(gtk.Widget).setHexpand(1);
                panel.append(overlay.as(gtk.Widget));
                s.wallpaper_overlay = overlay;
                s.wallpaper_stack = stack;
                window.setChild(panel_widget);
                const crop_click = gtk.GestureClick.new();
                crop_click.as(gtk.GestureSingle).setButton(1);
                _ = gtk.GestureClick.signals.pressed.connect(crop_click, *Surface, wallpaperPressed, s, .{});
                window.as(gtk.Widget).addController(crop_click.as(gtk.EventController));
            },
            .desktop => {
                window.as(gtk.Widget).addCssClass("pearl-desktop");
                anchors(window, null);
                layer.setExclusiveZone(window, -1);
                const overlay = gtk.Overlay.new();
                overlay.as(gtk.Widget).setHexpand(1);
                overlay.as(gtk.Widget).setVexpand(1);
                const pixels = glib.Bytes.newStatic(&[_]u8{ 0, 0, 0, 0 }, 4);
                defer pixels.unref();
                const texture = gdk.MemoryTexture.new(1, 1, .r8g8b8a8_premultiplied, pixels, 4);
                defer texture.unref();
                const fill = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
                fill.setCanShrink(1);
                fill.setContentFit(.fill);
                fill.as(gtk.Widget).setHexpand(1);
                fill.as(gtk.Widget).setVexpand(1);
                overlay.setChild(fill.as(gtk.Widget));
                panel.append(overlay.as(gtk.Widget));
                s.wallpaper_overlay = overlay;
                window.setChild(panel_widget);
                // Theme gradients and solid colors must not show through the
                // external painter; override them at a priority above themes.
                const transparent = gtk.CssProvider.new();
                transparent.loadFromString(".pearl-root.pearl-shell.pearl-desktop { background: none; background-color: transparent; }");
                window.as(gtk.Widget).getStyleContext().addProvider(transparent.as(gtk.StyleProvider), 604);
                s.transparent_css = transparent;
            },
            .bar => {
                panel_widget.addCssClass("pearl-bar-panel");
                const bar_pref = self.preferences.prefs().forOutput(output.connector);
                if (bar_pref.attached) panel_widget.addCssClass("pearl-bar-attached");
                s.bar = try Bar.Bar.create(panel, self.client, output.id, .{ .bounds = &output.bounds, .edge = &s.edge }, s, barAction, &self.audio, &self.power, &self.network, &self.bluetooth, &self.session_services, self.plugins, &self.tasks.snapshot, &self.index, &self.scheduling, &self.weather, &self.notes);
                s.bar.?.pinboard = self.pinboard;
                s.bar.?.setDockDeps(.{ .preferences = &self.preferences, .tasks = &self.tasks, .context = self, .changed = appsChanged, .choose_launcher = chooseLauncher, .pinboard = self.pinboard });
                s.bar.?.setThemeVariant(self.preferences.prefs().theme.variant == .dark);
                window.setChild(panel_widget);
                s.edge = output.reservations.bar_edge;
                sizeEdge(s, s.edge, output.reservations.bar_size);
            },
            .frame => {
                // A transparent texture still creates a render node and buffer.
                // An empty transparent GtkBox may never map a layer surface.
                const pixels = glib.Bytes.newStatic(&[_]u8{ 0, 0, 0, 0 }, 4);
                defer pixels.unref();
                const texture = gdk.MemoryTexture.new(1, 1, .r8g8b8a8_premultiplied, pixels, 4);
                defer texture.unref();
                const picture = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
                picture.setCanShrink(1);
                picture.setContentFit(.fill);
                picture.as(gtk.Widget).setHexpand(1);
                picture.as(gtk.Widget).setVexpand(1);
                panel.append(picture.as(gtk.Widget));
                window.setChild(panel_widget);
            },
            .popup => {
                // The settings-style panes share the Settings app's stylesheets, scoped to this class.
                if (self.pane == .settings or self.pane == .aqueous_settings or self.pane == .kdeconnect) window.as(gtk.Widget).addCssClass("settings-window");
                _ = gtk.Widget.signals.map.connect(window.as(gtk.Widget), *Manager, popupMapped, self, .{});
                _ = object.Object.signals.notify.connect(window.as(object.Object), *Manager, popupFocusChanged, self, .{ .detail = "is-active" });
                anchors(window, null);
                const fixed = gtk.Fixed.new();
                if (self.pane == .aqueous_settings or self.pane == .launcher_picker) {
                    // GtkFixed otherwise allocates the child's natural width,
                    // which can exceed the popup rectangle with enlarged text.
                    const viewport = gtk.ScrolledWindow.new();
                    viewport.setPolicy(.never, .automatic);
                    viewport.setPropagateNaturalWidth(0);
                    viewport.setPropagateNaturalHeight(0);
                    viewport.setChild(panel_widget);
                    s.viewport = viewport;
                    fixed.put(viewport.as(gtk.Widget), 0, 0);
                } else fixed.put(panel_widget, 0, 0);
                window.setChild(fixed.as(gtk.Widget));
                panel_widget.addCssClass("pearl-popup-panel");
                if (self.pane == .tray) panel_widget.addCssClass("pearl-menu-panel");
                switch (self.pane) {
                    .aqueous_settings => s.aqueous_settings = try @import("../../desktop/aqueous_settings.zig").View.create(panel, &self.aqueous_settings, window),
                    .settings => s.settings = try @import("../../desktop/settings.zig").View.create(panel, &self.preferences),
                    .launcher_picker => s.launcher_picker = try LauncherPicker.View.create(panel, &self.index, &self.preferences, self.client, self.picker_request orelse return error.InvalidRequest),
                    .running_apps => s.running_apps = try Running.Chooser.create(panel, &self.tasks.snapshot, &self.index, s, runningAction),
                    .launcher => {
                        s.launcher = try Launcher.create(panel, self.app.as(gio.Application), self.display, &self.index, self.client, self, dismiss, copyCalculator);
                        s.launcher.?.configureDock(launcherPin, launcherPinned);
                        s.launcher.?.configureAssistant(self.preferences.prefs().assistant.enabled, askAssistant);
                        s.launcher.?.configureSemantic(self.preferences.prefs().assistant.semantic.enabled, semanticQuery);
                    },
                    .calendar => s.calendar = try @import("../../desktop/calendar.zig").View.create(panel),
                    .wallpapers => s.wallpapers = try @import("../../desktop/wallpapers.zig").View.create(panel, &self.preferences, .{ .context = self, .open = pickerCrop }),
                    .resources => s.resources = try @import("../../desktop/resource_view.zig").Detail.create(panel, self.preferences.prefs().forOutput(output.connector).resource_series),
                    .weather => s.weather = try @import("../../desktop/weather_view.zig").View.create(panel, &self.weather),
                    .notifications => s.notifications = try @import("../../desktop/notifications.zig").View.create(panel, &self.session_services.notifications, false),
                    .media => {
                        const scroll = gtk.ScrolledWindow.new();
                        scroll.setPolicy(.never, .automatic);
                        // Report the content height so positionPopup can hug it.
                        scroll.setPropagateNaturalHeight(1);
                        scroll.as(gtk.Widget).setVexpand(1);
                        const content = gtk.Box.new(.vertical, 12);
                        scroll.setChild(content.as(gtk.Widget));
                        panel.append(scroll.as(gtk.Widget));
                        s.media = try @import("../../desktop/media.zig").View.create(content, &self.session_services.media);
                    },
                    .kdeconnect => {
                        const view = try @import("../../desktop/kdeconnect_view.zig").View.create(panel, &self.kdeconnect, &self.preferences);
                        view.setLayoutChanged(self, kdeconnectLayoutChanged);
                        s.kdeconnect = view;
                    },
                    .tray => {
                        s.tray = try @import("../../desktop/tray.zig").View.create(panel, &self.session_services.tray, .{ .bounds = &output.usable });
                        const bar = if (output.bar) |surface| surface.bar else null;
                        s.tray.?.setBar(if (bar) |b| b.tray else null);
                        s.tray.?.update();
                    },
                    .clipboard_capture => s.clipboard_capture = try @import("../../desktop/clipboard_capture.zig").View.create(panel, &self.clipboard, &self.capture, s, captureRequested, dismissSurface),
                    .emoji => s.emoji = try @import("../../desktop/emoji.zig").View.create(panel, &self.clipboard, &self.emoji_recents, s, dismissSurface),
                    .scheduling => s.scheduling = try @import("../../desktop/scheduling.zig").View.create(panel, &self.scheduling, s, editSchedulingProfiles),
                    .control => {
                        if (self.client.model.get(.output, output.id)) |entity| self.power.preferOutput(entity.name);
                        s.control = try Panels.Control.create(panel, &self.layout.?, s, layoutAction, controlTask, settingsNavigate, self.settings_page.?, window, .{ .audio = &self.audio, .power = &self.power, .night_light = &self.night_light, .network = &self.network, .bluetooth = &self.bluetooth, .lifecycle = &self.lifecycle, .auth = &self.auth, .accounts = &self.accounts, .osk = .{ .enabled = self.preferences.prefs().osk.enabled, .visible = self.osk != null } });
                    },
                }
                if (self.from_control) addBack(s, panel);
                const keys = gtk.EventControllerKey.new();
                keys.as(gtk.EventController).setPropagationPhase(.capture);
                _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Manager, keyPressed, self, .{});
                window.as(gtk.Widget).addController(keys.as(gtk.EventController));
                const click = gtk.GestureClick.new();
                click.as(gtk.GestureSingle).setButton(0);
                click.as(gtk.EventController).setPropagationPhase(.capture);
                _ = gtk.GestureClick.signals.released.connect(click, *Manager, outsideReleased, self, .{});
                window.as(gtk.Widget).addController(click.as(gtk.EventController));
            },
            .notification => {
                layer.setAnchor(window, .top, 1);
                layer.setAnchor(window, .right, 1);
                layer.setMargin(window, .top, 16);
                layer.setMargin(window, .right, 16);
                window.setDefaultSize(@min(400, output.bounds.width - 32), -1);
                window.setChild(panel_widget);
                s.notifications = try @import("../../desktop/notifications.zig").View.create(panel, &self.session_services.notifications, true);
            },
            .switcher => {
                layer.setAnchor(window, .bottom, 1);
                layer.setMargin(window, .bottom, 24);
                const title = gtk.Label.new("");
                title.setEllipsize(.end);
                title.setMaxWidthChars(40);
                panel.append(title.as(gtk.Widget));
                s.switcher_label = title;
                const location = gtk.Label.new("");
                location.setEllipsize(.middle);
                location.setMaxWidthChars(40);
                panel.append(location.as(gtk.Widget));
                s.switcher_location = location;
                const row = gtk.Box.new(.horizontal, 8);
                row.setHomogeneous(1);
                s.switcher_controls = row.as(gtk.Widget);
                const w = @import("libpearl").widgets;
                const previous = w.iconButton(w.backIcon(@import("i18n").rtl()), @import("i18n").dtr("pearl", "Previous window"));
                const next = w.iconButton(w.forwardIcon(@import("i18n").rtl()), @import("i18n").dtr("pearl", "Next window"));
                next.as(gtk.Widget).addCssClass("suggested-action");
                _ = gtk.Button.signals.clicked.connect(previous, *Surface, switcherPrevious, s, .{});
                _ = gtk.Button.signals.clicked.connect(next, *Surface, switcherNext, s, .{});
                row.append(previous.as(gtk.Widget));
                row.append(next.as(gtk.Widget));
                panel.append(row.as(gtk.Widget));
                window.setDefaultSize(320, -1);
                window.setChild(panel_widget);
            },
            .osd => {
                layer.setAnchor(window, .bottom, 1);
                layer.setMargin(window, .bottom, 24);
                panel_widget.addCssClass("pearl-osd-panel");
                window.setDefaultSize(320, 72);
                window.setChild(panel_widget);
            },
            .osk => {
                // Bottom-anchored and centered; the height follows the content.
                // Keyboard mode stays none so the typed-into app keeps focus.
                layer.setAnchor(window, .bottom, 1);
                window.setDefaultSize(320, 72);
                window.setChild(panel_widget);
            },
        }
        self.styleSurface(s);
        const effect_panel = if (kind == .switcher) s.switcher_controls.? else if (kind == .popup and s.viewport != null) s.viewport.?.as(gtk.Widget) else panel_widget;
        try s.effects.init(&self.effects, window, effect_panel, kind == .bar or kind == .popup or kind == .osd or kind == .osk or kind == .notification or kind == .switcher, if (kind == .popup) .full else if (kind == .bar or kind == .notification or kind == .switcher or kind == .osk) .panel else .empty);
        if (s.bar) |bar| {
            s.effects.islands = if (bar.islands) &bar.sections else null;
            s.effects.radius = self.preferences.prefs().forOutput(output.connector).radius;
        }
        if (kind == .bar) {
            _ = gtk.Widget.signals.map.connect(window.as(gtk.Widget), *Surface, barMapped, s, .{});
            s.bar_off = self.barOff(output);
            s.autohide = BarAutohide.create(window, output.monitor, s, barVisibilityChanged) catch |err| blk: {
                log.err("event=bar-autohide-unavailable error={s}", .{@errorName(err)});
                break :blk null;
            };
            if (s.autohide) |controller| {
                self.styleReveal(controller);
                controller.configure(self.preferences.prefs().forOutput(output.connector).mode, s.edge, output.reservations.bar_size, self.barInhibited(), false, self.lifecycle.saver_on, s.bar_off);
            } else if (s.bar_off) layer.setExclusiveZone(window, -1) else window.present();
        } else if (kind != .popup and kind != .osd and kind != .osk and kind != .frame and kind != .notification and kind != .switcher) window.present();
        return s;
    }
    fn hideSwitcher(self: *Manager) void {
        if (self.switcher_announcement != 0) _ = glib.Source.remove(self.switcher_announcement);
        self.switcher_announcement = 0;
        if (self.switcher) |surface| {
            self.switcher = null;
            surface.destroy();
        }
    }
    fn cycleWindow(self: *Manager, output: *Output, direction: Switcher.Direction) !void {
        if (self.barInhibited()) return error.Locked;
        const action = try Switcher.action(&self.client.model, output.id, direction, self.preferences.prefs().reduced_motion, self.client.capabilities.global_window_switcher_v1);
        if (direction != .dismiss) {
            log.debug("event=popup-close-reason reason=switcher", .{});
            self.hidePopup();
        }
        _ = try self.client.enqueue(action);
    }
    fn syncSwitcher(self: *Manager) !void {
        const state = self.client.model.get(.session, "session") orelse {
            self.hideSwitcher();
            return;
        };
        if (state.switcher_pending) return;
        const id = state.switcher_output orelse {
            self.hideSwitcher();
            return;
        };
        if (self.barInhibited() or self.popup != null) {
            self.hideSwitcher();
            return;
        }
        const output = self.selected(id) catch {
            self.hideSwitcher();
            return;
        };
        if (self.switcher) |surface| if (surface.output != output) self.hideSwitcher();
        const surface = self.switcher orelse try self.create(output, .switcher);
        self.switcher = surface;
        const window = self.client.model.get(.window, state.switcher_window orelse "");
        const title = if (window) |w| w.title orelse w.app_id orelse "Window" else "Window";
        const workspace = if (state.switcher_workspace) |workspace_id| self.client.model.get(.workspace, workspace_id) else self.client.model.activeWorkspace(output.id);
        const destination = if (state.switcher_destination_output) |destination_id| self.client.model.get(.output, destination_id) else self.client.model.get(.output, output.id);
        const location = try std.fmt.allocPrintSentinel(a, "{d} / {d} · {s} {s} · {s}", .{ state.switcher_position, state.switcher_total, @import("i18n").dtr("pearl", "Workspace"), if (workspace) |ws| ws.name else "", if (destination) |dest| dest.name else "" }, 0);
        defer a.free(location);
        const title_z = try a.dupeSentinel(u8, title, 0);
        defer a.free(title_z);
        const label = try std.fmt.allocPrintSentinel(a, "{s} · {s}", .{ title, location }, 0);
        defer a.free(label);
        const spoken = try std.fmt.allocPrintSentinel(a, "{s}, {s}", .{ if (window) |w| w.app_id orelse "Window" else "Window", label }, 0);
        if (surface.switcher_spoken) |old| a.free(old);
        surface.switcher_spoken = spoken;
        surface.switcher_label.?.setText(title_z);
        surface.switcher_location.?.setText(location);
        surface.switcher_location.?.as(gtk.Widget).setTooltipText(location);
        surface.switcher_label.?.as(gtk.Widget).setTooltipText(label);
        surface.panel.as(gtk.Accessible).updateProperty(.label, spoken.ptr, @as(c_int, -1));
        if (self.switcher_serial != state.switcher_serial) {
            if (self.switcher_announcement != 0) _ = glib.Source.remove(self.switcher_announcement);
            self.switcher_announcement = glib.timeoutAdd(100, announceSwitcher, self);
        }
        self.switcher_serial = state.switcher_serial;
        positionOsd(surface);
        surface.window.present();
    }
    fn selected(self: *Manager, id: ?[]const u8) !*Output {
        if (self.client.availability != .ready) return error.Unavailable;
        const target = id orelse blk: {
            const focus = try self.client.model.focus(null);
            break :blk (focus.output orelse return error.Unavailable).id;
        };
        for (self.outputs.items) |o| if (std.mem.eql(u8, target, o.id)) return o;
        // CLI callers pass a connector name (as reported by `aqueousctl outputs`);
        // accept it when no opaque shell id matched.
        for (self.outputs.items) |o| if (std.mem.eql(u8, target, o.connector)) return o;
        return error.OutputUnavailable;
    }
    pub fn showPopup(self: *Manager, output: *Output) !void {
        return self.showPane(output, .launcher);
    }
    fn syncPluginOverlays(self: *Manager, output: *Output, locked: bool) !void {
        const plugins = self.plugins orelse return;
        for (output.plugin_overlays.items) |overlay| overlay.seen = false;
        var fullscreen = false;
        var entities = self.client.model.entities.valueIterator();
        while (entities.next()) |entity| if (entity.* == .window and entity.window.fullscreen and entity.window.visible) {
            if (entity.window.output) |id| if (std.mem.eql(u8, id, output.id)) {
                fullscreen = true;
            };
        };
        for (self.preferences.prefs().plugins.entries) |cfg| {
            if (!cfg.enabled or cfg.placement.mode != .overlay or !cfg.grants.overlay) continue;
            if (cfg.placement.output.len > 0) {
                if (!std.mem.eql(u8, cfg.placement.output, output.connector)) continue;
            } else if (self.outputs.items.len == 0 or self.outputs.items[0] != output) continue;
            var active = false;
            for (plugins.slots.items) |slot| if (std.mem.eql(u8, slot.id(), cfg.id) and slot.status == .active and slot.scene != null) {
                active = true;
                break;
            };
            if (!active or locked) continue;
            var found: ?*@import("../../plugins/overlay.zig").Overlay = null;
            for (output.plugin_overlays.items) |overlay| if (std.mem.eql(u8, overlay.view.id, cfg.id)) {
                found = overlay;
                break;
            };
            if (found == null) {
                const overlay = try @import("../../plugins/overlay.zig").Overlay.create(self.app, output.monitor, &self.effects, plugins, &self.preferences, cfg.id);
                try output.plugin_overlays.append(a, overlay);
                found = overlay;
            }
            found.?.update(cfg.placement, output.bounds.width, output.bounds.height, cfg.placement.hide_fullscreen and fullscreen, fullscreen);
        }
        var i: usize = 0;
        while (i < output.plugin_overlays.items.len) {
            if (!output.plugin_overlays.items[i].seen) {
                const overlay = output.plugin_overlays.orderedRemove(i);
                overlay.destroy();
            } else i += 1;
        }
    }
    fn syncSettingsAccess(self: *Manager) void {
        const matched = if (self.effects.display_session) |identity| std.mem.eql(u8, &identity, self.client.model.session) else false;
        const allowed = matched and self.client.availability == .ready and if (self.client.model.get(.session, "session")) |session| !session.locked else false;
        self.preferences.setIntegrationAllowed(allowed);
        self.network.interest.enabled = allowed;
        self.bluetooth.interest.enabled = allowed;
        if (self.kdeconnect_started) self.kdeconnect.interest.enabled = allowed;
        self.power.interest.enabled = allowed;
        self.scheduling.enabled = allowed;
        if (allowed) return;
        if (self.network.interest.count() != 0) self.network.revokeViews();
        if (self.bluetooth.interest.count() != 0) self.bluetooth.revokeViews();
        if (self.kdeconnect_started and self.kdeconnect.interest.count() != 0) self.kdeconnect.revokeViews();
        if (self.power.interest.count() != 0) self.power.revokeViews();
    }
    fn openSettings(self: *Manager, target: navigation.Target, activation: ?[]const u8) !void {
        if (self.client.availability != .ready) return error.Unavailable;
        if (self.client.model.get(.session, "session").?.locked) return error.Locked;
        const display = gdk.Display.getDefault() orelse return error.Unavailable;
        const context = display.getAppLaunchContext();
        defer context.unref();
        context.setTimestamp(0);
        try @import("../../settings/launch.zig").open(target, context.as(gio.AppLaunchContext), activation);
        log.debug("event=popup-close-reason reason=open-settings", .{});
        self.hidePopup();
    }
    fn settingsAction(self: *Manager, output_id: ?[]const u8, page: navigation.Route, intent: navigation.Intent) !void {
        if (!page.isCompact()) return error.InvalidRequest;
        const output = try self.selected(output_id);
        if (self.client.model.get(.session, "session").?.locked) return error.Locked;
        const current: ?navigation.Selection = if (self.popup) |popup| if (self.settings_page) |visible| .{ .page = visible, .output = popup.output.id } else null else null;
        const decision = try navigation.transition(current, .{ .page = page, .output = output.id }, intent, &.{output.id});
        switch (decision.action) {
            .close => self.hidePopup(),
            .select => {
                try self.popup.?.control.?.selectPage(page, decision.position);
                self.settings_page = page;
            },
            .open, .replace => try self.showPaneAt(output, .control, page),
        }
    }
    fn connectivityOwner(self: *Manager, page: navigation.Route) !Owner {
        const popup = self.popup orelse return error.Unavailable;
        const panel = popup.control orelse return error.Unavailable;
        if (panel.page != page) return error.Unavailable;
        return (panel.connection orelse return error.Unavailable).owner;
    }
    fn suspendTasks(output: *Output) ?*gtk.Widget {
        const bar = (output.bar orelse return null).bar orelse return null;
        return if (bar.running_apps) |view| view.host.as(gtk.Widget) else null;
    }
    pub fn showPane(self: *Manager, output: *Output, pane: Bar.Pane) !void {
        return self.showPaneAt(output, pane, .overview);
    }
    fn showPaneAt(self: *Manager, output: *Output, pane: Bar.Pane, page: navigation.Route) !void {
        if (self.switcher) |surface| {
            self.cycleWindow(surface.output, .dismiss) catch {};
            self.hideSwitcher();
        }
        if (self.barInhibited()) return error.Locked;
        if ((pane == .running_apps or pane == .launcher_picker) and (self.lifecycle.gate.locked or self.lifecycle.gate.requesting or self.lifecycle.gate.preparing or self.auth.request != null)) return error.Locked;
        if (pane == .clipboard_capture) {
            self.syncClipboardPrivacy();
            if (self.clipboard.locked) return error.Locked;
            self.clipboard.resetMessage();
        }
        if (self.client.model.get(.session, "session").?.locked) return error.Locked;
        for (self.outputs.items) |o| if (o.dock) |dock| {
            if (dock.keyboard) dock.reveal(false);
        };
        log.debug("event=popup-close-reason reason=show-pane", .{});
        self.hidePopup();
        self.pane = pane;
        self.settings_page = if (pane == .control) page else null;
        errdefer self.settings_page = null;
        self.popup = try self.create(output, .popup);
        self.syncPopupDismissRegions();
        if (output.bar.?.autohide) |controller| controller.holdPopup(true);
        self.positionPopup();
        self.popup.?.window.present();
        if (@import("build_options").test_hooks and pane != .launcher and pane != .calendar) {
            const surface = self.popup.?;
            if (surface.window.as(gtk.Widget).getFrameClock()) |clock| {
                _ = clock.ref();
                surface.measure_clock = clock;
                surface.measure_signal = gdk.FrameClock.signals.after_paint.connect(clock, *Surface, serviceProbe, surface, .{});
            }
        }
        if (self.popup.?.running_apps) |view| view.focus();
        if (self.popup.?.launcher_picker) |view| _ = view.search.as(gtk.Widget).grabFocus();
        if (self.popup.?.clipboard_capture) |view| view.focus();
        if (self.popup.?.emoji) |view| view.focus();
        if (self.popup.?.launcher) |launcher| {
            if (self.popup.?.window.as(gtk.Widget).getFrameClock()) |clock| launcher.observeFrame(clock);
            _ = launcher.search.as(gtk.Widget).grabFocus();
        }
        if (pane == .control) self.queryLayout(output, null) catch {};
        log.debug("event=popup-opened output={s}", .{output.id});
    }
    fn positionPopup(self: *Manager) void {
        const s = self.popup orelse return;
        const o = s.output;
        const prefs = self.preferences.prefs().popup;
        const launcher = self.pane == .launcher or self.pane == .launcher_picker;
        const settings = self.pane == .settings or self.pane == .aqueous_settings;
        // The launcher has its own placement preference; the picker stays
        // centered. Other keybind panes follow the popup placement preference.
        const launcher_centered = self.pane == .launcher_picker or (self.pane == .launcher and prefs.launcher_placement == .centered);
        const centered = (prefs.placement == .centered and self.pane != .tray and self.pane != .launcher) or launcher_centered or self.pane == .clipboard_capture or self.pane == .emoji;
        if (self.pane == .launcher and prefs.launcher_placement == .button) {
            if (o.bar) |surface| if (surface.bar) |bar| bar.anchorLauncher();
        }
        var width = @min(@as(i32, if (launcher) 620 else if (settings or self.pane == .control) 700 else if (self.pane == .clipboard_capture) 600 else if (self.pane == .emoji) 520 else if (self.pane == .wallpapers or self.pane == .resources) 640 else 440), prefs.max_width);
        var height = @min(@as(i32, if (launcher) 600 else if (settings or self.pane == .control) 800 else if (self.pane == .calendar) 480 else if (self.pane == .resources) 280 else 560), prefs.max_height);
        if (self.pane == .kdeconnect) if (s.kdeconnect) |view| {
            const size = view.preferredSize();
            width = @min(size.width, prefs.max_width);
            height = @min(size.height, prefs.max_height);
        };
        if (self.pane == .tray) {
            // Tray menus hug their entries instead of reserving a full pane.
            if (s.tray) |view| {
                const size = view.preferred();
                width = @min(@max(size.width + 16, 48), width);
                height = @min(@max(size.height + 16, 48), height);
            }
        }
        if (self.pane == .scheduling or self.pane == .media or self.pane == .calendar or self.pane == .weather) {
            // These cards hug their content instead of reserving the full pane;
            // scrolled panes scroll once their content exceeds the max height.
            var natural: c_int = 0;
            s.panel.measure(.vertical, width, null, &natural, null, null);
            if (natural > 0) height = @min(natural, height);
        }
        var rect = if (centered) policy.popup(o.bounds, o.usable, width, height) else policy.anchored(o.bounds, barPlacementBounds(o), width, height, o.reservations.bar_edge, self.pane != .calendar);
        // Any pane opened from a bar widget sits under that widget, whatever
        // island it lives in; centered panes (capture) and panes opened
        // elsewhere keep their placement.
        if (!centered) if (o.bar) |surface| if (surface.bar) |bar| if (bar.pane_anchor) |anchor| {
            rect = policy.followAnchor(rect, o.bounds, o.usable, .{
                .x = anchor.x,
                .y = anchor.y,
                .width = anchor.width,
                .height = anchor.height,
            }, o.reservations.bar_edge);
        };
        if (self.popup_rect) |previous| if (std.meta.eql(previous, rect)) return;
        self.popup_rect = rect;
        const fixed = object.ext.cast(gtk.Fixed, s.window.getChild().?).?;
        const positioned = if (s.viewport) |viewport| viewport.as(gtk.Widget) else s.panel;
        fixed.move(positioned, @floatFromInt(rect.x - (o.usable.x - o.bounds.x)), @floatFromInt(rect.y - (o.usable.y - o.bounds.y)));
        positioned.setSizeRequest(rect.width, rect.height);
        self.positionNotifications();
    }
    fn syncPopupDismissRegions(self: *Manager) void {
        // Wallpapers normally pass all input through to the compositor. While
        // a flyout is open, let them dismiss it on otherwise empty monitors.
        for (self.outputs.items) |output| if (output.wallpaper) |wallpaper| {
            if (wallpaper.desktop_icons) |view| {
                const allowed = !self.barInhibited() and self.popup == null;
                view.configure(view.config, view.font, view.width, view.height, allowed, view.menu_only);
                layer.setKeyboardMode(wallpaper.window, if (allowed) .on_demand else .none);
            }
            const input: @FieldType(native.Surface, "input") = if (!self.barInhibited() and (wallpaper.desktop_icons != null or (self.popup != null and self.preferences.prefs().popup.dismiss_outside))) .full else .empty;
            if (wallpaper.effects.input == input) continue;
            wallpaper.effects.input = input;
            wallpaper.effects.last = null;
            wallpaper.effects.refresh();
            wallpaper.window.as(gtk.Widget).queueDraw();
        };
    }
    pub fn hidePopup(self: *Manager) void {
        if (self.popup) |s| {
            // The editor may be transient for this window; it has to go first.
            self.closeCropFor(s.window);
            self.popup = null;
            self.syncPopupDismissRegions();
            self.settings_page = null;
            self.popup_rect = null;
            if (s.output.bar.?.autohide) |controller| controller.holdPopup(false);
            // A recorded anchor belongs to the opening click only; a later
            // keyboard or CLI popup must fall back to edge placement.
            if (s.output.bar) |surface| if (surface.bar) |bar| {
                bar.pane_anchor = null;
            };
            if (self.layout) |*layout| layout.cancel();
            s.destroy();
            self.positionNotifications();
            log.debug("event=popup-closed", .{});
        }
    }
    fn positionNotifications(self: *Manager) void {
        const s = self.notification orelse return;
        const left = self.popup != null;
        layer.setAnchor(s.window, .right, @intFromBool(!left));
        layer.setAnchor(s.window, .left, @intFromBool(left));
        const usable = s.output.usable;
        const clearance = barPlacementBounds(s.output);
        layer.setMargin(s.window, .top, 16 + clearance.y - usable.y);
        layer.setMargin(s.window, .right, if (left) 0 else 16 + usable.x + usable.width - clearance.x - clearance.width);
        layer.setMargin(s.window, .left, if (left) 16 + clearance.x - usable.x else 0);
    }
    fn hideNotifications(self: *Manager) void {
        if (self.notification) |s| {
            self.notification = null;
            s.destroy();
        }
    }
    fn syncNotifications(self: *Manager) !void {
        const model = &self.session_services.notifications.model;
        var count: usize = 0;
        if (!model.locked and !model.dnd) for (&model.records) |*r| {
            if (r.toast_until > glib.getMonotonicTime()) count += 1;
        };
        if (count == 0) {
            self.hideNotifications();
            return;
        }
        if (self.notification == null) {
            const output = self.selected(null) catch return;
            self.notification = try self.create(output, .notification);
            self.notification.?.window.present();
        }
        self.notification.?.notifications.?.display_limit = @intCast(@min(3, @max(1, @divTrunc(self.notification.?.output.usable.height - 32, 210))));
        self.positionNotifications();
        self.notification.?.notifications.?.update();
    }
    fn identifyDisplays(context: *anyopaque) !void {
        const self: *Manager = @ptrCast(@alignCast(context));
        const session = self.client.model.get(.session, "session") orelse return error.Unavailable;
        if (session.locked or self.lifecycle.gate.locked or self.lifecycle.gate.requesting or self.lifecycle.gate.preparing or (self.lifecycle.session_id.slice().len != 0 and !self.lifecycle.gate.active)) return error.SessionInactive;
        self.hideIdentifiers();
        errdefer self.hideIdentifiers();
        const model = @import("../../config/aqueous_model.zig");
        const outputs = model.list(model.get(model.get(self.aqueous_settings.baseValue(), "display_observation"), "outputs"));
        for (outputs, 0..) |output, i| {
            const connector = model.str(model.get(output, "connector"));
            for (self.outputs.items) |o| {
                if (!std.mem.eql(u8, o.connector, connector)) continue;
                const surface = try self.create(o, .osd);
                self.identifiers.append(a, surface) catch |err| {
                    surface.destroy();
                    return err;
                };
                var buffer: [256]u8 = undefined;
                const label = gtk.Label.new(try std.mem.printSentinel(&buffer, "{d}  ·  {s}", .{ @import("../../config/aqueous_display_setup.zig").number(output, i + 1), connector }, 0));
                label.as(gtk.Widget).addCssClass("pearl-title");
                object.ext.cast(gtk.Box, surface.panel).?.append(label.as(gtk.Widget));
                surface.window.present();
            }
        }
        self.identify_timer = glib.timeoutAdd(3000, identifiersExpired, self);
    }
    fn identifiersExpired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        self.identify_timer = 0;
        self.hideIdentifiers();
        return 0;
    }
    fn hideIdentifiers(self: *Manager) void {
        if (self.identify_timer != 0) _ = glib.Source.remove(self.identify_timer);
        self.identify_timer = 0;
        for (self.identifiers.items) |surface| surface.destroy();
        self.identifiers.deinit(a);
        self.identifiers = .empty;
    }
    fn hideOsd(self: *Manager) void {
        self.cancelPendingOsd();
        self.dismissOsd();
    }
    fn dismissOsd(self: *Manager) void {
        if (self.osd_source != 0) _ = glib.Source.remove(self.osd_source);
        self.osd_source = 0;
        self.osd_view = null;
        self.osd_content = null;
        self.osd_text = .{};
        if (self.osd) |s| {
            self.osd = null;
            s.destroy();
        }
    }
    // Onscreen keyboard -------------------------------------------------------
    pub fn showOsk(self: *Manager, output_id: ?[]const u8, pinned: bool) !void {
        if (!self.preferences.prefs().osk.enabled) return error.Unavailable;
        if (!self.osdAllowed()) return error.Unavailable;
        if (self.vk == null or !self.vk.?.available()) return error.Unavailable;
        const output = try self.selected(output_id);
        if (self.osk != null and self.osk.?.output != output) self.hideOsk();
        const surface = self.osk orelse try self.create(output, .osk);
        self.osk = surface;
        if (surface.osk == null) surface.osk = try Osk.View.create(object.ext.cast(gtk.Box, surface.panel).?, .{
            .context = self,
            .tap = oskTap,
            .set_modifiers = oskModifiers,
            .hide = oskHideDep,
            .settings = oskSettingsDep,
            .layout_next = oskLayoutNext,
        }, self.preferences.prefs().osk, self.oskLayoutId());
        self.osk_pinned = pinned;
        if (self.osk_grace != 0) {
            _ = glib.Source.remove(self.osk_grace);
            self.osk_grace = 0;
        }
        positionOsk(surface);
        surface.window.present();
        self.syncOskState();
    }
    pub fn hideOsk(self: *Manager) void {
        if (self.osk_grace != 0) {
            _ = glib.Source.remove(self.osk_grace);
            self.osk_grace = 0;
        }
        self.osk_pinned = false;
        if (self.osk) |surface| {
            self.osk = null;
            surface.destroy();
        }
        self.syncOskState();
    }
    pub fn toggleOsk(self: *Manager, output_id: ?[]const u8) void {
        if (self.osk != null) self.hideOsk() else self.showOsk(output_id, true) catch |err| {
            log.warn("event=osk-show-failed error={s}", .{@errorName(err)});
        };
    }
    fn positionOsk(surface: *Surface) void {
        const output = surface.output;
        // Like the OSD: a zero exclusive zone already places the surface inside
        // the compositor usable area, so only the bar clearance is added.
        const clearance = barPlacementBounds(output);
        const extra = (output.usable.y + output.usable.height) - (clearance.y + clearance.height);
        layer.setMargin(surface.window, .bottom, osk_policy.bottomMargin(extra));
        surface.window.setDefaultSize(osk_policy.trayWidth(output.usable.width), -1);
    }
    fn oskRect(surface: *Surface) Rect {
        const output = surface.output;
        const width = surface.window.as(gtk.Widget).getAllocatedWidth();
        const height = surface.window.as(gtk.Widget).getAllocatedHeight();
        const margin = layer.getMargin(surface.window, .bottom);
        return .{
            .x = output.usable.x + @divTrunc(output.usable.width - width, 2),
            .y = output.usable.y + output.usable.height - margin - height,
            .width = width,
            .height = height,
        };
    }
    fn oskLayoutId(self: *Manager) []const u8 {
        const prefs = self.preferences.prefs();
        if (prefs.osk.follow_layout) {
            if (self.client.model.focus(null)) |focus| {
                if (focus.keyboard) |keyboard| {
                    if (keyboard.index < keyboard.layouts.len) {
                        const id = keyboard.layouts[keyboard.index];
                        if (id.len != 0 and @import("../../desktop/osk_layout.zig").find(id) != null) return id;
                    }
                }
            } else |_| {}
        }
        return prefs.osk.layout;
    }
    fn syncOskState(self: *Manager) void {
        const enabled = self.preferences.prefs().osk.enabled;
        const visible = self.osk != null;
        for (self.outputs.items) |o| if (o.bar) |s| if (s.bar) |bar| bar.setOsk(enabled, visible);
        if (self.popup) |p| if (p.control) |center| center.setOsk(enabled, visible);
    }
    fn syncOsk(self: *Manager) void {
        if (self.osk) |surface| {
            var found = false;
            for (self.outputs.items) |o| if (o == surface.output) {
                found = true;
                break;
            };
            if (!found) {
                self.hideOsk();
                return;
            }
            if (surface.osk) |view| view.setLayout(self.oskLayoutId());
            positionOsk(surface);
        }
        self.syncOskState();
    }
    fn configureOsk(self: *Manager) void {
        const config = self.preferences.prefs().osk;
        if (!config.enabled) self.hideOsk();
        if (config.auto_show and self.im == null) {
            self.im = InputMethodObserver.create(self.display) catch |err| blk: {
                log.warn("event=osk-input-method-unavailable error={s}", .{@errorName(err)});
                break :blk null;
            };
            if (self.im) |observer| {
                observer.context = self;
                observer.event = oskImEvent;
            }
        } else if (!config.auto_show and self.im != null) {
            // Releasing the observer returns the seat's input-method slot.
            self.im.?.destroy();
            self.im = null;
        }
        if (self.osk) |surface| {
            if (surface.osk) |view| view.configure(config, self.oskLayoutId());
            positionOsk(surface);
        }
        self.syncOskState();
    }
    fn oskNativeChanged(context: *anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        if (self.vk == null or !self.vk.?.available()) self.hideOsk() else self.syncOskState();
    }
    fn oskImEvent(context: *anyopaque, event: @import("../../platform/wayland/input_method.zig").Event) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        if (!self.running) return;
        switch (event) {
            .active => |purpose| {
                if (!self.preferences.prefs().osk.auto_show or !self.osdAllowed()) return;
                // Terminals keep their physical keyboard; auto-show stays out.
                if (purpose == .terminal) return;
                self.showOsk(null, false) catch return;
                if (purpose == .password) if (self.osk) |surface| if (surface.osk) |view| view.setPage(.letters);
            },
            .inactive => {
                if (self.osk == null or self.osk_pinned or !self.preferences.prefs().osk.auto_show) return;
                if (self.osk_grace == 0) self.osk_grace = glib.timeoutAdd(250, oskGraceExpired, self);
            },
            .unavailable => {
                log.warn("event=osk-input-method-slot-lost", .{});
                if (self.im) |observer| {
                    observer.destroy();
                    self.im = null;
                }
            },
        }
    }
    fn oskGraceExpired(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Manager = @ptrCast(@alignCast(data.?));
        self.osk_grace = 0;
        if (!self.osk_pinned) self.hideOsk();
        return 0;
    }
    fn oskTap(context: ?*anyopaque, keysym: u32) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (self.vk) |keyboard| keyboard.tap(keysym);
    }
    fn oskModifiers(context: ?*anyopaque, mask: u32) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        if (self.vk) |keyboard| keyboard.setModifiers(mask);
    }
    fn oskHideDep(context: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.hideOsk();
    }
    fn oskSettingsDep(context: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.openSettings(.{ .page = .system }, null) catch {};
    }
    fn oskLayoutNext(context: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(context.?));
        self.enqueueAction(.{ .keyboard_next = .{} });
    }
    fn workspaceStamp(self: *Manager, output: *Output) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(output.id);
        if (self.client.model.get(.output, output.id)) |record| if (record.active_workspace) |workspace| hash.update(workspace);
        return hash.final();
    }
    fn queryLayout(self: *Manager, output: *Output, value: ?[]const u8) !void {
        if (self.client.availability != .ready) return error.Unavailable;
        if (self.client.model.get(.session, "session").?.locked) return error.Locked;
        self.layout_stamp = self.workspaceStamp(output);
        try self.layout.?.request(output.connector, value);
    }
    fn enqueueAction(self: *Manager, action: adapter.Action) void {
        _ = self.client.enqueue(action) catch |err| {
            self.error_pending = true;
            self.schedule();
            log.err("event=desktop-action-dropped error={s}", .{@errorName(err)});
            return;
        };
    }
    pub fn completion(self: *Manager, result: adapter.Completion) void {
        if (self.aqueous_settings.completion(result)) return;
        if (result.status == .rejected or result.status == .unknown or result.status == .dropped) {
            self.error_pending = true;
            self.schedule();
            log.info("event=desktop-action status={s} detail={f}", .{ @tagName(result.status), diagnostics.safe(result.detail) });
        }
    }
    fn rendererName(window: *gtk.Window) []const u8 {
        const renderer = window.as(gtk.Native).getRenderer() orelse return "unrealized";
        return std.mem.span(object.typeNameFromInstance(@ptrCast(@alignCast(renderer))));
    }

    pub fn control(self: *Manager, request: protocol.Request, alloc: std.mem.Allocator) ![]const u8 {
        self.syncSettingsAccess();
        self.syncClipboardPrivacy();
        if (request.op == .desktop_focus) {
            if (self.barInhibited()) return error.Locked;
            for (self.outputs.items) |output| if (output.wallpaper) |surface| if (surface.desktop_icons) |view| {
                if (view.menu_only) continue;
                if (request.output) |id| if (!std.mem.eql(u8, output.id, id)) return error.InvalidOutput;
                self.hidePopup();
                // Aqueous grants nonexclusive focus when an on-demand layer
                // maps. Remap only for an explicit user focus request.
                surface.window.as(gtk.Widget).setVisible(0);
                layer.setKeyboardMode(surface.window, .on_demand);
                surface.window.present();
                _ = view.fixed.as(gtk.Widget).grabFocus();
                return "{\"focused\":true}";
            };
            return error.Unavailable;
        }
        if (request.op == .assistant_status) return std.json.Stringify.valueAlloc(alloc, .{
            .enabled = self.preferences.prefs().assistant.enabled,
            .running = self.agent.process != null,
            .locked = self.agent.locked,
            .handoff_pending = self.agent.pending != 0,
            .compute = self.agent.compute,
            .runtime_source = self.preferences.prefs().assistant.runtime.source,
            .compute_mode = self.preferences.prefs().assistant.compute.mode,
        }, .{});
        if (request.op == .semantic_status) return std.json.Stringify.valueAlloc(alloc, self.semantic.status(), .{});
        if (request.op == .clipboard_status) return self.clipboard.status(alloc);
        if (request.op == .capture_status) return self.capture.status(alloc);
        if (request.op == .capture_windows) return self.capture.native.status(alloc, request.offset orelse 0);
        if (request.op == .lifecycle_status) return self.lifecycle.status(alloc, &self.auth);
        if (request.op == .lifecycle_action) {
            try self.lifecycle.act(request.text.?, request.generation);
            return "{\"queued\":true}";
        }
        if (request.op == .session_status) {
            self.session_services.notifications.setLocked(self.client.availability != .ready or (if (self.client.model.get(.session, "session")) |session| session.locked else true));
            return self.session_services.status(alloc, request.offset orelse 0);
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and (std.mem.startsWith(u8, request.text orelse "", "test-launcher-calculator") or std.mem.eql(u8, request.text orelse "", "test-launcher-report"))) {
            const popup = self.popup orelse return error.Unavailable;
            const view = popup.launcher orelse return error.Unavailable;
            if (std.mem.startsWith(u8, request.text.?, "test-launcher-calculator:delay:")) {
                const delay = try std.fmt.parseInt(u16, request.text.?["test-launcher-calculator:delay:".len..], 10);
                view.test_delay_us = @as(u64, @min(delay, 1000)) * 1000;
            }
            if (std.mem.eql(u8, request.text.?, "test-launcher-calculator:copy-unavailable")) view.test_copy_unavailable = true;
            if (std.mem.eql(u8, request.text.?, "test-launcher-calculator:copy-available")) view.test_copy_unavailable = false;
            if (std.mem.startsWith(u8, request.text.?, "test-launcher-calculator:preedit:")) {
                const delegate = view.search.as(gtk.Editable).getDelegate() orelse return error.Unavailable;
                const text = object.ext.cast(gtk.Text, delegate) orelse return error.Unavailable;
                const preedit: [*:0]const u8 = if (std.mem.endsWith(u8, request.text.?, ":start")) "x" else "";
                object.signalEmitByName(text.as(object.Object), "preedit-changed", preedit);
            }
            return view.testReport(alloc, popup.window.as(gtk.Widget));
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-clipboard-capture")) {
            const popup = self.popup orelse return error.Unavailable;
            const view = popup.clipboard_capture orelse return error.Unavailable;
            return view.testReport(alloc, popup.window.as(gtk.Widget));
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-emoji")) {
            const popup = self.popup orelse return error.Unavailable;
            const view = popup.emoji orelse return error.Unavailable;
            return view.testReport(alloc, popup.window.as(gtk.Widget));
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-launcher-picker")) {
            const popup = self.popup orelse return error.Unavailable;
            const view = popup.launcher_picker orelse return error.Unavailable;
            return std.json.Stringify.valueAlloc(alloc, .{ .rows = try view.report(alloc, popup.window.as(gtk.Widget)), .selected = view.selected_id, .pending = view.pending != null }, .{});
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.startsWith(u8, request.text orelse "", "test-running-apps")) {
            const text = request.text.?;
            if (std.mem.startsWith(u8, text, "test-running-apps:bar:")) {
                const output = try self.selected(text["test-running-apps:bar:".len..]);
                const surface = output.bar orelse return error.Unavailable;
                const strip = surface.bar.?.running_apps orelse return error.Unavailable;
                return std.json.Stringify.valueAlloc(alloc, try strip.report(alloc, surface.window.as(gtk.Widget)), .{});
            }
            if (std.mem.startsWith(u8, text, "test-running-apps:rows:")) {
                const offset = try std.fmt.parseInt(usize, text["test-running-apps:rows:".len..], 10);
                const surface = self.popup orelse return error.Unavailable;
                const view = surface.running_apps orelse return error.Unavailable;
                const rows = try view.report(alloc, surface.window.as(gtk.Widget));
                const begin = @min(offset, rows.len);
                return std.json.Stringify.valueAlloc(alloc, rows[begin..@min(begin + 20, rows.len)], .{});
            }
            const Group = struct { key: []const u8, name: []const u8, count: usize };
            var groups: std.ArrayList(Group) = .empty;
            for (self.tasks.snapshot.groups) |g| try groups.append(alloc, .{ .key = g.key, .name = g.name, .count = g.windows.items.len });
            const Strip = struct { output: []const u8, shown: usize, slots: usize, keyboard_mode: []const u8 };
            var strips: std.ArrayList(Strip) = .empty;
            for (self.outputs.items) |o| if (o.bar) |surface| if (surface.bar.?.running_apps) |strip| {
                try strips.append(alloc, .{ .output = o.id, .shown = strip.shown, .slots = strip.slots, .keyboard_mode = @tagName(layer.getKeyboardMode(surface.window)) });
            };
            var rows: []const Running.ProbeRow = &.{};
            var popup_output: ?[]const u8 = null;
            if (self.popup) |surface| if (surface.running_apps) |view| {
                rows = try view.report(alloc, surface.window.as(gtk.Widget));
                popup_output = surface.output.id;
            };
            return std.json.Stringify.valueAlloc(alloc, .{ .revision = self.tasks.snapshot.revision, .groups = groups.items, .strips = strips.items, .row_count = rows.len, .popup_output = popup_output }, .{});
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-focus")) {
            const popup = self.popup orelse return error.Unavailable;
            const viewport = if (popup.viewport) |v| v.as(gtk.Widget) else popup.panel;
            return std.json.Stringify.valueAlloc(alloc, .{ .focus = @import("../../desktop/aqueous_settings.zig").View.focusName(popup.window), .width = viewport.getWidth(), .height = viewport.getHeight(), .content_width = popup.panel.getWidth(), .limit = self.popup_rect }, .{});
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.startsWith(u8, request.text orelse "", "test-desktop-icons")) {
            const suffix = request.text.?["test-desktop-icons".len..];
            if (suffix.len > 0 and suffix[0] == ':') {
                const output = try self.selected(suffix[1..]);
                const surface = output.wallpaper orelse return error.Unavailable;
                const view = surface.desktop_icons orelse return alloc.dupe(u8, "{\"enabled\":false}");
                return view.report(alloc, output.id, @tagName(layer.getKeyboardMode(surface.window)));
            }
            for (self.outputs.items) |output| if (output.wallpaper) |surface| if (surface.desktop_icons) |view| {
                if (!view.menu_only) return view.report(alloc, output.id, @tagName(layer.getKeyboardMode(surface.window)));
            };
            return alloc.dupe(u8, "{\"enabled\":false}");
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.startsWith(u8, request.text orelse "", "test-bar-autohide:")) {
            const output = try self.selected(request.text.?["test-bar-autohide:".len..]);
            const c = output.bar.?.autohide orelse return error.Unavailable;
            return std.json.Stringify.valueAlloc(alloc, .{ .state = c.state, .sensor_mapped = c.sensor.as(gtk.Widget).getMapped() != 0, .sensor_width = c.sensor.as(gtk.Widget).getWidth(), .sensor_height = c.sensor.as(gtk.Widget).getHeight(), .bar_mapped = c.window.as(gtk.Widget).getMapped() != 0, .layer = @tagName(layer.getLayer(c.window)), .sensor_layer = @tagName(layer.getLayer(c.sensor)), .keyboard_mode = @tagName(layer.getKeyboardMode(c.window)) }, .{});
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and (std.mem.eql(u8, request.text orelse "", "test-bar-layout") or std.mem.startsWith(u8, request.text orelse "", "test-bar-layout:"))) {
            if (self.outputs.items.len == 0) return error.Unavailable;
            const output = if (request.text.?.len == "test-bar-layout".len) self.outputs.items[0] else try self.selected(request.text.?["test-bar-layout:".len..]);
            const surface = output.bar orelse return error.Unavailable;
            return surface.bar.?.layoutReport(alloc, @tagName(layer.getKeyboardMode(surface.window)));
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-notifications:toast")) {
            const surface = self.notification orelse return error.Unavailable;
            const view = surface.notifications orelse return error.Unavailable;
            const usable = surface.output.usable;
            const window = surface.window.as(gtk.Widget);
            // A toast hugs an edge instead of spanning the output, so fold the window origin
            // in here and leave the driver one usable-space addition for either surface.
            const x: f64 = if (layer.getAnchor(surface.window, .left) != 0) layer.getMargin(surface.window, .left) else usable.width - layer.getMargin(surface.window, .right) - window.getWidth();
            const y: f64 = if (layer.getAnchor(surface.window, .top) != 0) layer.getMargin(surface.window, .top) else usable.height - layer.getMargin(surface.window, .bottom) - window.getHeight();
            return view.report(alloc, window, x, y);
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-notifications:centre")) {
            const surface = self.popup orelse return error.Unavailable;
            const view = surface.notifications orelse return error.Unavailable;
            return view.report(alloc, surface.window.as(gtk.Widget), 0, 0);
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_status and std.mem.eql(u8, request.text orelse "", "test-settings-page")) {
            log.info("event=settings-page-probe popup={} control={} pane={s}", .{ self.popup != null, if (self.popup) |p| p.control != null else false, @tagName(self.pane) });
            const popup = self.popup orelse return error.Unavailable;
            const control_page = popup.control orelse return error.Unavailable;
            return control_page.report(popup.window, alloc);
        }
        if (request.op == .aqueous_status) return self.aqueous_settings.status(alloc, request.text);
        if (request.op == .plugin_refresh) {
            const plugins = self.plugins orelse return error.Unavailable;
            return std.json.Stringify.valueAlloc(alloc, .{ .version = 1, .requested = plugins.requestRefresh(), .pending = true }, .{});
        }
        if (request.op == .plugin_list or request.op == .plugin_inspect) return (self.plugins orelse return error.Unavailable).report(alloc, request.path, request.offset orelse 0);
        if (request.op == .preferences_status) return self.preferences.status(alloc);
        if (request.op == .status) return self.status(alloc);
        if (request.op == .connectivity_status) return @import("../../services/connectivity_status.zig").encode(alloc, &self.network, &self.bluetooth, request.offset orelse 0);
        if (request.op == .kdeconnect_status) return self.kdeconnect.statusPageJson(alloc, request.offset orelse 0);
        if (request.op == .night_light_status) return std.json.Stringify.valueAlloc(alloc, try self.night_light.snapshot(alloc), .{});
        if (request.op == .services_status) return std.json.Stringify.valueAlloc(alloc, try self.serviceStatus(alloc, request.offset orelse 0), .{});
        if (request.op == .notes_status) return self.notes.statusJson(alloc, self.privacyLocked() or self.notes.locked);
        if (self.client.availability != .ready) return error.Unavailable;
        if (request.op != .quit and self.client.model.get(.session, "session").?.locked) return error.Locked;
        switch (request.op) {
            .notes_new, .notes_open, .notes_board, .notes_import => syncNotesSpoolScope(self),
            else => {},
        }
        if (@import("build_options").test_hooks and request.op == .aqueous_draft and std.mem.startsWith(u8, request.text orelse "", "{\"test_owner\":"))
            return self.owner_probe.command(alloc, request.text.?, &self.network, &self.bluetooth, &self.power);
        switch (request.op) {
            .desktop_focus, .assistant_status, .semantic_status => unreachable,
            .assistant_show => try askAssistant(self, ""),
            .assistant_stop => self.agent.stop(),
            .assistant_release => try self.agent.releaseRuntime(),
            .assistant_cancel => try self.agent.cancelAnswer(),
            .assistant_clear => try self.agent.clear(),
            .semantic_index => try self.semantic.indexNow(),
            .semantic_stop => self.semantic.stopIndexing(),
            .semantic_delete => try self.semantic.deleteIndex(),
            .night_light_action => {
                self.syncClipboardPrivacy();
                try self.night_light.act(std.meta.stringToEnum(@import("../../services/night_light_policy.zig").Action, request.text.?).?);
                return std.json.Stringify.valueAlloc(alloc, try self.night_light.snapshot(alloc), .{});
            },
            .night_light_status, .plugin_refresh, .plugin_list, .plugin_inspect, .clipboard_status, .capture_status, .capture_windows, .lifecycle_action, .lifecycle_status, .aqueous_status, .preferences_status, .status, .report, .services_status, .connectivity_status, .kdeconnect_status, .session_status, .notes_status => unreachable,
            .notes_new => {
                const notes_model = @import("../../notes/model.zig");
                const color = if (request.color) |c| try notes_model.parseColor(c) else notes_model.Color.yellow;
                const text: ?[]const u8 = if (request.blob) |token| self.notes.readSpool(alloc, token, notes_model.max_body_bytes) catch |err| switch (err) {
                    error.TransferTooLarge => return error.BodyTooLong,
                    else => return err,
                } else request.text;
                if (text) |body| if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidRequest;
                return self.notes.createNoteJson(alloc, color, request.output orelse "", text);
            },
            .notes_open => {
                try self.notes.openNote(request.note_id);
                return "{}";
            },
            .notes_board => {
                try self.notes.openBoard();
                return "{}";
            },
            .notes_import => {
                const notes_model = @import("../../notes/model.zig");
                const bytes = self.notes.readSpool(alloc, request.blob.?, notes_model.max_export_bytes) catch |err| switch (err) {
                    error.TransferTooLarge => return error.ExportTooLarge,
                    else => return err,
                };
                return self.notes.importBytesJson(alloc, bytes);
            },
            .dock_show, .dock_hide, .dock_pin, .dock_unpin => {
                const dock = (try self.selected(request.output)).dock orelse return error.Unavailable;
                if (dock.locked) return error.Locked;
                if (request.op == .dock_show) {
                    self.hidePopup();
                    for (self.outputs.items) |o| if (o.dock) |other| {
                        if (other != dock and other.keyboard) other.reveal(false);
                    };
                }
                if (request.op == .dock_pin or request.op == .dock_unpin) try dock.pin(request.text.?, request.op == .dock_pin) else dock.reveal(request.op == .dock_show);
            },
            .clipboard_show, .capture_show => {
                try self.showPane(try self.selected(request.output), .clipboard_capture);
                if (request.op == .capture_show) self.popup.?.clipboard_capture.?.showCapture();
            },
            .emoji_show => try self.showPane(try self.selected(request.output), .emoji),
            .clipboard_clear => self.clipboard.clear(),
            .clipboard_select => try self.clipboard.select(request.generation.?),
            .clipboard_delete => try self.clipboard.delete(request.generation.?),
            .wm_action => {
                const action = try std.json.parseFromSliceLeaky(@import("../../aqueous/commands.zig").Action, alloc, request.text.?, .{ .allocate = .alloc_always });
                if (action == .session_exit) return error.UseLifecycleLogout;
                if (action == .session_reload) try self.aqueous_settings.requestReload() else _ = try self.client.enqueue(action);
            },
            .capture_window => try self.capture.native.takeWindow(request.text.?),
            .capture_cancel => self.capture.cancel(),
            .capture_copy => try self.capture.copy(&self.clipboard, request.generation.?),
            .capture_save => try self.capture.save(request.generation.?, request.path),
            .capture_output, .capture_region => {
                const output = try self.selected(request.output);
                const crop = if (request.op == .capture_region) try @import("../../services/clipboard_policy.zig").region(request.text.?, output.bounds.width, output.bounds.height) else null;
                try self.capture.take(output.connector, output.bounds.width, output.bounds.height, crop);
                return "{\"queued\":true}";
            },
            .plugin_reload => {
                try (self.plugins orelse return error.Unavailable).retry(request.path.?);
            },
            .plugin_enable, .plugin_disable => {
                const plugins = self.plugins orelse return error.Unavailable;
                if (plugins.locked) return error.Locked;
                if (self.preferences.draft.text != null) return error.Conflict;
                const m = @import("../../plugins/model.zig");
                var prefs = self.preferences.prefs();
                var configs: std.ArrayList(m.Config) = .empty;
                const previous = prefs.plugins.find(request.path.?) orelse m.Config{ .id = request.path.? };
                var cfg = previous;
                cfg.enabled = request.op == .plugin_enable;
                if (cfg.enabled) {
                    if (!std.mem.eql(u8, cfg.digest, request.text.?)) cfg.grants = .{};
                    cfg.digest = request.text.?;
                    var found = false;
                    for (plugins.slots.items) |slot| if (std.mem.eql(u8, slot.id(), cfg.id) and std.mem.eql(u8, &slot.entry.package.digest, cfg.digest)) {
                        try slot.entry.package.manifest.config(cfg);
                        found = true;
                        break;
                    };
                    if (!found) return error.PluginContentChanged;
                }
                for (prefs.plugins.entries) |old| if (!std.mem.eql(u8, old.id, cfg.id)) {
                    try configs.append(alloc, old);
                };
                try @import("../../plugins/placement.zig").update(alloc, &prefs, previous, &cfg, false);
                try configs.append(alloc, cfg);
                prefs.plugins.entries = configs.items;
                try self.preferences.apply(try std.json.Stringify.valueAlloc(alloc, prefs, .{}), request.revision.?);
            },
            .preferences_apply => {
                try self.preferences.apply(request.text.?, request.revision.?);
                return "{\"queued\":true}";
            },
            .preferences_reload => {
                self.preferences.reload();
                return "{\"queued\":true}";
            },
            .aqueous_show, .settings_show => {
                if (request.output != null) _ = try self.selected(request.output);
                try self.openSettings(request.settingsTarget(), request.activation);
                return "{\"launched\":true}";
            },
            .aqueous_reload => try self.aqueous_settings.requestReload(),
            .aqueous_keep => try self.aqueous_settings.choose(true),
            .aqueous_revert => try self.aqueous_settings.choose(false),
            .aqueous_rebase => try self.aqueous_settings.rebase(),
            .aqueous_resolve => try self.aqueous_settings.resolve(),
            .aqueous_record => {
                const view = if (self.popup) |p| p.aqueous_settings else null;
                try (view orelse return error.Unavailable).record(request.text.?);
            },
            .aqueous_refresh => try self.aqueous_settings.begin(.refresh),
            .aqueous_validate => try self.aqueous_settings.begin(.validate),
            .aqueous_apply => try self.aqueous_settings.begin(.apply),
            .aqueous_draft => {
                try self.aqueous_settings.keepDraft(request.text.?);
                aqueousSettingsChanged(self);
            },
            .aqueous_discard => {
                self.aqueous_settings.discard();
                aqueousSettingsChanged(self);
            },
            .session_action => {
                try self.session_services.act(request);
                return "{\"queued\":true}";
            },
            .apps_launch => {
                const defaults_policy = @import("../../services/default_apps.zig");
                const launch = @import("../../settings/launch.zig");
                const category = std.meta.stringToEnum(defaults_policy.Category, request.text orelse return error.InvalidValue) orelse return error.InvalidValue;
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const id = (try launch.defaultDesktopId(arena.allocator(), category)) orelse return error.Unavailable;
                const idz = try arena.allocator().dupeSentinel(u8, id, 0);
                const desktop = @import("giounix2").DesktopAppInfo.new(idz) orelse return error.Unavailable;
                defer desktop.unref();
                const context = self.display.getAppLaunchContext();
                defer context.unref();
                const info = launch.activationInfo("/proc/self/exe", "Pearl") catch null;
                defer if (info) |i| i.unref();
                const token = if (info) |i| context.as(gio.AppLaunchContext).getStartupNotifyId(i.as(gio.AppInfo), null) else null;
                defer if (token) |t| glib.free(t);
                if (token) |t| {
                    context.as(gio.AppLaunchContext).setenv("XDG_ACTIVATION_TOKEN", std.mem.span(t));
                    context.as(gio.AppLaunchContext).setenv("DESKTOP_STARTUP_ID", std.mem.span(t));
                }
                var err: ?*glib.Error = null;
                defer if (err) |e| e.free();
                if (desktop.as(gio.AppInfo).launch(null, context.as(gio.AppLaunchContext), &err) == 0) return error.Unavailable;
                self.index.remember(id);
                return "{\"launched\":true}";
            },
            .notifications_toggle, .media_toggle, .tray_toggle, .clipboard_toggle, .emoji_toggle => {
                const pane: Bar.Pane = switch (request.op) {
                    .notifications_toggle => .notifications,
                    .media_toggle => .media,
                    .clipboard_toggle => .clipboard_capture,
                    .emoji_toggle => .emoji,
                    else => .tray,
                };
                const output = try self.selected(request.output);
                if (self.popup != null and self.popup.?.output == output and self.pane == pane) {
                    log.debug("event=popup-close-reason reason=pane-toggle", .{});
                    self.hidePopup();
                } else try self.showPane(output, pane);
            },
            .kdeconnect_action => {
                if (request.generation.? != self.kdeconnect.generation) return error.Unavailable;
                const action_value = std.meta.stringToEnum(@import("../../services/kdeconnect.zig").Action, @tagName(request.kde_action.?)) orelse return error.InvalidRequest;
                const owner = try self.kdeconnect.openView();
                defer self.kdeconnect.releaseView(owner);
                try self.kdeconnect.action(owner, self.kdeconnect.generation, request.kde_device, action_value, request.kde_serial);
                return "{\"queued\":true}";
            },
            .connectivity_action => {
                if (request.service.? == .network) {
                    if (request.generation.? != self.network.peer.epoch) return error.Unavailable;
                    switch (request.action.?) {
                        .scan => try self.network.scan(try self.connectivityOwner(.network), request.generation.?, request.path.?),
                        .connect => try self.network.connectAP(try self.connectivityOwner(.network), request.generation.?, request.path.?),
                        .connect_saved => try self.network.connectSaved(try self.connectivityOwner(.network), request.generation.?, request.path.?),
                        .disconnect => try self.network.disconnect(request.generation.?, request.path.?),
                        .enable, .disable => try self.network.setEnabled(request.action.? == .enable),
                        .cancel => self.network.cancelOwned(try self.connectivityOwner(.network)),
                        else => return error.InvalidRequest,
                    }
                } else {
                    const unit_action: ?@import("../../services/bluetooth_unit_policy.zig").Action = switch (request.action.?) {
                        .service_on => .service_on,
                        .service_off => .service_off,
                        .boot_on => .boot_on,
                        .boot_off => .boot_off,
                        else => null,
                    };
                    if (unit_action) |action| {
                        if (request.generation.? != self.bluetooth.unit.peer.epoch) return error.Unavailable;
                        try self.bluetooth.unit.request(try self.connectivityOwner(.bluetooth), request.generation.?, action);
                    } else {
                        if (request.generation.? != self.bluetooth.peer.epoch) return error.Unavailable;
                        switch (request.action.?) {
                            .discover => try self.bluetooth.discover(try self.connectivityOwner(.bluetooth), request.generation.?, request.path.?),
                            .stop_discovery => self.bluetooth.stopDiscoveryOwned(try self.connectivityOwner(.bluetooth)),
                            .cancel => self.bluetooth.cancelOwned(try self.connectivityOwner(.bluetooth)),
                            else => try self.bluetooth.request(try self.connectivityOwner(.bluetooth), request.generation.?, request.path.?, switch (request.action.?) {
                                .pair => .pair,
                                .connect => .connect,
                                .disconnect => .disconnect,
                                .trust => .trust,
                                .untrust => .untrust,
                                .enable => .power_on,
                                .disable => .power_off,
                                else => return error.InvalidRequest,
                            }),
                        }
                    }
                }
                return "{\"queued\":true}";
            },
            .audio_set => {
                const device = if (request.device) |id| self.audio.find(.{ .generation = request.generation.?, .kind = request.kind.?, .index = id }) else self.audio.default(request.kind.?);
                try self.audio.request(.{ .key = (device orelse return error.Unavailable).key, .volume = request.volume, .mute = request.mute, .default = request.make_default orelse false, .move = request.target });
                return "{\"queued\":true}";
            },
            .brightness_set => {
                if (request.delta) |delta| try self.power.adjustBrightness(request.output, delta) else try self.power.setDisplayBrightness(request.output, request.percent.?);
                return "{\"queued\":true}";
            },
            .profile_set => {
                try self.power.setProfile(request.profile.?);
                return "{\"queued\":true}";
            },
            .quit => {},
            .launcher_hide => if (self.pane == .launcher) {
                log.debug("event=popup-close-reason reason=launcher-hide", .{});
                self.hidePopup();
            },
            .control_show, .control_toggle => try self.settingsAction(request.output, request.compactPage(), if (request.op == .control_toggle) .toggle else .show),
            .running_apps_show, .launcher_show, .launcher_toggle, .calendar_toggle => {
                const output = try self.selected(request.output);
                const pane: Bar.Pane = switch (request.op) {
                    .running_apps_show => .running_apps,
                    .calendar_toggle => .calendar,
                    else => .launcher,
                };
                const toggle = request.op == .launcher_toggle or request.op == .calendar_toggle;
                if (toggle and self.popup != null and self.popup.?.output == output and self.pane == pane) {
                    log.debug("event=popup-close-reason reason=pane-toggle", .{});
                    self.hidePopup();
                } else try self.showPane(output, pane);
            },
            .bar_groups => {
                const output = try self.selected(request.output);
                const bar = output.bar.?.bar.?;
                const groups: @import("../../desktop/policy.zig").Groups = .{ .left = request.left.?, .center = request.center.?, .right = request.right.? };
                try groups.validate();
                try @import("../../desktop/clock_policy.zig").validate(bar.clock_definitions, groups);
                if (self.popup != null and self.popup.?.output == output) {
                    log.debug("event=popup-close-reason reason=bar-groups", .{});
                    self.hidePopup();
                }
                try bar.configure(groups, bar.clock_definitions);
            },
            .layout_get, .layout_set => {
                try self.queryLayout(try self.selected(request.output), request.layout);
                return "{\"queued\":true}";
            },
            .window_switcher_next, .window_switcher_previous, .window_switcher_dismiss => {
                try self.cycleWindow(try self.selected(request.output), switch (request.op) {
                    .window_switcher_next => .next,
                    .window_switcher_previous => .previous,
                    else => .dismiss,
                });
                return "{\"queued\":true}";
            },
            .overview_toggle => {
                const output = try self.selected(request.output);
                _ = try self.client.enqueue(.{ .overview_toggle = .{ .output = output.id } });
                self.hidePopup();
                return "{\"queued\":true}";
            },
            .popup_hide => {
                log.debug("event=popup-close-reason reason=popup-hide", .{});
                self.hidePopup();
            },
            .popup_show => try self.showPopup(try self.selected(request.output)),
            .popup_toggle => {
                const o = try self.selected(request.output);
                if (self.popup != null and self.popup.?.output == o) self.hidePopup() else try self.showPopup(o);
            },
            .bar_set => {
                const o = try self.selected(request.output);
                try o.reservations.bar(request.edge.?, request.size.?);
                const s = o.bar.?;
                s.edge = request.edge.?;
                sizeEdge(s, s.edge, request.size.?);
                if (s.autohide) |controller| controller.configure(controller.state.mode, s.edge, request.size.?, controller.state.inhibited, controller.fullscreen, controller.state.saver, controller.state.off);
            },
            .frame_set => {
                const o = try self.selected(request.output);
                const edge = request.edge.?;
                try o.reservations.frame(edge, request.size.?);
                const index = @backingInt(edge);
                if (o.frames[index]) |s| {
                    s.destroy();
                    o.frames[index] = null;
                }
                if (request.size.? != 0) {
                    const s = try self.create(o, .frame);
                    o.frames[index] = s;
                    s.edge = edge;
                    sizeEdge(s, edge, request.size.?);
                    s.window.present();
                }
            },
            .osd_show => {
                self.cancelPendingOsd();
                const output = try self.selected(request.output);
                var content: Osd.Content = .{ .text = .{} };
                content.text.set(request.text.?);
                try self.showOsd(output, content, request.duration_ms orelse 2000);
            },
            .osk_show => {
                const output = try self.selected(request.output);
                try self.showOsk(output.id, true);
            },
            .osk_hide => self.hideOsk(),
            .osk_toggle => self.toggleOsk(request.output),
        }
        return "{\"applied\":true}";
    }
    const OsdStatus = struct { kind: enum { text, volume, brightness }, output: []const u8, device: ?@import("../../services/policy.zig").Key = null, name: ?[]const u8 = null, percent: ?u8 = null, muted: ?bool = null };
    fn osdStatus(self: *Manager) ?OsdStatus {
        const surface = self.osd orelse return null;
        const content = if (self.osd_content) |*value| value else return null;
        return switch (content.*) {
            .text => .{ .kind = .text, .output = surface.output.id },
            .volume => |*v| .{ .kind = .volume, .output = surface.output.id, .device = v.key, .name = v.name.slice(), .percent = v.percent, .muted = v.muted },
            .brightness => |*b| .{ .kind = .brightness, .output = surface.output.id, .name = b.name.slice(), .percent = b.percent },
        };
    }
    const ServiceStatus = struct {
        audio: struct { ready: bool, generation: u64, count: usize, truncated: bool, pending: bool, in_flight: bool, err: ?[]const u8, default_sink: ?u32, default_source: ?u32, devices: []const DeviceStatus, next_offset: ?usize },
        power: struct { battery_present: bool, percentage: f64, state: u32, on_battery: bool, time_to_empty: i64, time_to_full: i64, profile: []const u8, profiles: [3]bool, degraded: []const u8, can_power_off: bool, can_reboot: bool, session_active: bool, session_source: ?[]const u8, preparing: bool, pending: bool, profile_in_flight: bool, err: ?[]const u8 },
        displays: []const @import("../../services/power_presentation.zig").DisplayBrightness,
        brightness: struct { available: bool, device: []const u8, maximum: u32, value: u32, percent: u8, pending: bool, in_flight: bool },
    };
    const DeviceStatus = struct { kind: @import("../../services/audio.zig").Kind, index: u32, name: []const u8, label: []const u8, volume: u8, mute: bool, target: u32, writable: bool };
    fn serviceStatus(self: *Manager, alloc: std.mem.Allocator, offset: ?u16) !ServiceStatus {
        var devices: std.ArrayList(DeviceStatus) = .empty;
        const first: usize = @min(offset orelse self.audio.count, self.audio.count);
        const end = @min(first + 4, self.audio.count);
        for (self.audio.devices[first..end]) |*d| try devices.append(alloc, .{ .kind = d.key.kind, .index = d.key.index, .name = textPreview(d.name.slice(), 64), .label = textPreview(d.label.slice(), 96), .volume = d.volume, .mute = d.mute, .target = d.target, .writable = d.writable });
        const power = &self.power;
        return .{
            .audio = .{ .ready = self.audio.ready, .generation = self.audio.generation, .count = self.audio.count, .truncated = self.audio.truncated, .pending = self.audio.active != null or self.audio.queue.len > 0 or self.audio.feedback != null, .in_flight = self.audio.active != null, .err = self.audio.err, .default_sink = if (self.audio.default(.sink)) |d| d.key.index else null, .default_source = if (self.audio.default(.source)) |d| d.key.index else null, .devices = devices.items, .next_offset = if (end < self.audio.count) end else null },
            .power = .{ .battery_present = power.battery_present, .percentage = power.percentage, .state = power.battery_state, .on_battery = power.on_battery, .time_to_empty = power.time_to_empty, .time_to_full = power.time_to_full, .profile = power.profile.slice(), .profiles = power.profiles, .degraded = power.degraded.slice(), .can_power_off = power.can_off, .can_reboot = power.can_reboot, .session_active = power.session_active, .session_source = if (power.session_path.len != 0) @tagName(self.lifecycle.session_source) else null, .preparing = power.preparing, .pending = power.profile_pending or power.profile_wanted != null or power.action_pending, .profile_in_flight = power.profile_pending, .err = power.err },
            .displays = try power.displaySnapshot(alloc),
            .brightness = .{ .available = power.brightnessAvailable(), .device = power.backlight.name.slice(), .maximum = power.backlight.maximum, .value = power.backlight.value, .percent = power.backlight.percent(), .pending = power.brightness_pending or power.brightness_wanted != null, .in_flight = power.brightness_pending },
        };
    }
    fn textPreview(value: []const u8, maximum: usize) []const u8 {
        var end = @min(value.len, maximum);
        while (end > 0 and !std.unicode.utf8ValidateSlice(value[0..end])) end -= 1;
        return value[0..end];
    }
    fn status(self: *Manager, alloc: std.mem.Allocator) ![]const u8 {
        const Item = struct { keyboard: []const u8, title: []const u8, groups: Groups, id: []const u8, connector: []const u8, scale: f64, bounds: Rect, usable: Rect, bar_edge: Edge, bar_size: u16, bar_mode: BarVisibility.Mode, bar_visible: bool, bar_visibility_reason: BarVisibility.Reason, bar_sensor_visible: bool, bar_exclusive_zone: i32, frames: [4]u16, islands: bool, island_rects: [3]?Rect, background_surface: []const u8, background_layer: []const u8, dock: struct { reason: @import("../../desktop/dock_policy.zig").Reason, groups: usize, truncated: bool, rect: Rect, edge: Edge, sensor_layer: []const u8 } };
        var items: std.ArrayList(Item) = .empty;
        for (self.outputs.items) |o| try items.append(alloc, .{ .keyboard = if (o.bar.?.bar.?.keyboard) |label| std.mem.span(label.getText()) else "", .title = if (o.bar.?.bar.?.title) |label| titlePreview(std.mem.span(label.getText())) else "", .groups = .{ .left = o.bar.?.bar.?.groups[0], .center = o.bar.?.bar.?.groups[1], .right = o.bar.?.bar.?.groups[2] }, .id = o.id, .connector = o.connector, .scale = o.scale, .bounds = o.bounds, .usable = o.usable, .bar_edge = o.reservations.bar_edge, .bar_size = o.reservations.bar_size, .bar_mode = if (o.bar.?.autohide) |c| c.state.mode else .always, .bar_visible = o.bar.?.window.as(gtk.Widget).getVisible() != 0, .bar_visibility_reason = if (o.bar.?.autohide) |c| c.state.reason else .always, .bar_sensor_visible = if (o.bar.?.autohide) |c| c.sensor.as(gtk.Widget).getVisible() != 0 else false, .bar_exclusive_zone = layer.getExclusiveZone(o.bar.?.window), .frames = o.reservations.frames, .islands = o.bar.?.bar.?.islands, .island_rects = o.bar.?.effects.last_shapes, .background_surface = if (o.wallpaper) |s| @tagName(s.kind) else "none", .background_layer = if (o.wallpaper) |s| @tagName(layer.getLayer(s.window)) else "", .dock = .{ .reason = o.dock.?.reason, .groups = o.dock.?.count, .truncated = o.dock.?.truncated, .rect = o.dock.?.rect, .edge = o.dock.?.config.edge, .sensor_layer = if (o.dock.?.sensor) |s| @tagName(layer.getLayer(s)) else "" } });
        return std.json.Stringify.valueAlloc(alloc, .{ .background = self.preferences.backgroundStatus(alloc) catch null, .services = try self.serviceStatus(alloc, null), .apps = .{ .ready = self.index.catalog != null, .truncated = if (self.index.catalog) |c| c.truncated else false, .count = if (self.index.catalog) |c| c.entries.items.len else 0, .generation = self.index.generation, .icon_reloads = self.index.icon_reloads, .sync_requests = self.index.sync_requests }, .layout = .{ .available = self.layout.?.global != null, .pending = self.layout.?.manager != null, .output = self.layout.?.output[0..self.layout.?.output_len], .value = self.layout.?.value[0..self.layout.?.value_len], .workspace = self.layout.?.workspace, .err = self.layout.?.err }, .session = self.client.model.session, .availability = self.client.availability, .graphics = .{ .renderer = if (self.outputs.items.len > 0) rendererName(self.outputs.items[0].bar.?.window) else "unrealized", .gpu_agreement = "unverified" }, .blur = self.effects.available, .outputs = items.items, .popup = if (self.popup) |s| @as(?struct { output: []const u8, rect: Rect, pane: Bar.Pane, page: ?navigation.Route, results: usize, latency_us: i64 }, .{ .output = s.output.id, .rect = self.popup_rect.?, .pane = self.pane, .page = self.settings_page, .results = if (s.launcher) |l| l.count else 0, .latency_us = if (s.launcher) |l| l.latency_us else 0 }) else null, .notification = self.notification != null, .media_views = self.session_services.media.viewers, .artwork = self.session_services.media.art.image != null, .artwork_pending = self.session_services.media.art.job != null, .identifying = self.identifiers.items.len, .osd = self.osd != null, .osk = if (self.osk) |s| @as(?struct { output: []const u8, rect: Rect, keyboard_mode: []const u8, pinned: bool, mods: u32 }, .{ .output = s.output.id, .rect = oskRect(s), .keyboard_mode = @tagName(layer.getKeyboardMode(s.window)), .pinned = self.osk_pinned, .mods = if (s.osk) |view| view.modifiers() else 0 }) else null, .osd_text = self.osd_text.slice(), .osd_detail = self.osdStatus(), .window_switcher = if (self.switcher) |surface| @as(?struct { output: []const u8, keyboard_mode: []const u8, text: []const u8, serial: u64, rect: Rect }, .{ .output = surface.output.id, .keyboard_mode = @tagName(layer.getKeyboardMode(surface.window)), .text = surface.switcher_spoken orelse "", .serial = self.switcher_serial, .rect = .{ .x = surface.output.usable.x + @divTrunc(surface.output.usable.width - surface.window.as(gtk.Widget).getWidth(), 2), .y = surface.output.usable.y + surface.output.usable.height - layer.getMargin(surface.window, .bottom) - surface.window.as(gtk.Widget).getHeight(), .width = surface.window.as(gtk.Widget).getWidth(), .height = surface.window.as(gtk.Widget).getHeight() } }) else null }, .{});
    }
};
/// Drops a surface's cached override wallpaper, so the texture lives exactly
/// while the output has an override of its own.
fn releaseOverride(surface: *Surface) void {
    if (surface.override_texture) |old| old.unref();
    surface.override_texture = null;
    if (surface.override_key) |old| a.free(old);
    surface.override_key = null;
}
/// The texture for one output's own wallpaper, decoded and cropped on demand and
/// cached on the surface until its path or crop changes. Returns null when the
/// fit shows no image or the file cannot be decoded, so the surface falls back to
/// its background color. Outputs without an override keep using the service's
/// single global texture instead.
fn overrideWallpaperTexture(surface: *Surface, wp: prefs_model.Wallpaper) ?*gdk.Texture {
    if (wp.mode != .cover and wp.mode != .contain) return null;
    if (wp.path.len == 0) return null;
    const saved = crop_policy.find(wp.crops, wp.path);
    // Key on path + crop so an unrelated preference edit does not re-decode.
    const key = std.fmt.allocPrintSentinel(a, "{s}|{d}|{d}|{d}|{d}", .{
        wp.path,
        if (saved) |c| c.x else @as(f32, 0),
        if (saved) |c| c.y else @as(f32, 0),
        if (saved) |c| c.width else @as(f32, 1),
        if (saved) |c| c.height else @as(f32, 1),
    }, 0) catch return null;
    defer a.free(key);
    if (surface.override_key) |current| if (std.mem.eql(u8, current, key)) return surface.override_texture;
    releaseOverride(surface);
    const path = a.dupeSentinel(u8, wp.path, 0) catch return null;
    defer a.free(path);
    const image = pixbuf.Pixbuf.newFromFile(path.ptr, null) orelse {
        log.warn("event=wallpaper-override-decode-failed path={s}", .{wp.path});
        return null;
    };
    defer image.unref();
    // Mirrors the service's global wallpaperTexture: a saved crop sub-sets the
    // image, otherwise the whole frame is used.
    const texture = if (saved) |c| blk: {
        if (crop_policy.pixels(c, image.getWidth(), image.getHeight())) |rect| {
            const part = image.newSubpixbuf(rect.x, rect.y, rect.width, rect.height);
            defer part.unref();
            break :blk gdk.Texture.newForPixbuf(part);
        }
        break :blk gdk.Texture.newForPixbuf(image);
    } else gdk.Texture.newForPixbuf(image);
    surface.override_texture = texture;
    surface.override_key = a.dupeSentinel(u8, key, 0) catch null;
    return texture;
}
/// Repaints one output's wallpaper background when it overrides the global
/// color. Gradient mode derives from the theme and stays global, so only a solid
/// or image fit carries an explicit color; the rule matches the global selector
/// and wins on provider priority, scoped to this surface's window alone.
fn styleWallpaperBackground(surface: *Surface, wp: prefs_model.Wallpaper, override: bool) void {
    const want: ?[]const u8 = if (override and wp.mode != .gradient and wp.color.len > 0) wp.color else null;
    if (want == null and surface.override_color == null) return;
    if (want != null and surface.override_color != null and std.mem.eql(u8, surface.override_color.?, want.?)) return;
    if (want) |color| {
        const css = std.fmt.allocPrintSentinel(a, ".pearl-root.pearl-shell.pearl-wallpaper {{ background: {s}; }}", .{color}, 0) catch return;
        defer a.free(css);
        if (surface.override_css == null) {
            surface.override_css = gtk.CssProvider.new();
            surface.window.as(gtk.Widget).getStyleContext().addProvider(surface.override_css.?.as(gtk.StyleProvider), 602);
        }
        surface.override_css.?.loadFromString(css);
        if (surface.override_color) |old| a.free(old);
        surface.override_color = a.dupeSentinel(u8, color, 0) catch null;
    } else {
        if (surface.override_css) |provider| provider.loadFromString("");
        if (surface.override_color) |old| a.free(old);
        surface.override_color = null;
    }
}
fn rectangle(r: anytype) !Rect {
    return .{ .x = std.math.cast(i32, r.x) orelse return error.InvalidGeometry, .y = std.math.cast(i32, r.y) orelse return error.InvalidGeometry, .width = std.math.cast(i32, r.width) orelse return error.InvalidGeometry, .height = std.math.cast(i32, r.height) orelse return error.InvalidGeometry };
}
fn anchors(window: *gtk.Window, edge: ?Edge) void {
    for ([_]Edge{ .top, .right, .bottom, .left }) |e| {
        const enabled = if (edge) |selected| e != opposite(selected) else true;
        layer.setAnchor(window, switch (e) {
            .top => .top,
            .bottom => .bottom,
            .left => .left,
            .right => .right,
        }, @intFromBool(enabled));
    }
}
fn opposite(edge: Edge) Edge {
    return switch (edge) {
        .top => .bottom,
        .bottom => .top,
        .left => .right,
        .right => .left,
    };
}
fn sizeEdge(s: *Surface, edge: Edge, size: u16) void {
    anchors(s.window, edge);
    // Per-edge class lets CSS square only the attached bar's screen-side corners.
    for ([_]struct { e: Edge, c: [:0]const u8 }{ .{ .e = .top, .c = "pearl-bar-top" }, .{ .e = .bottom, .c = "pearl-bar-bottom" }, .{ .e = .left, .c = "pearl-bar-left" }, .{ .e = .right, .c = "pearl-bar-right" } }) |tag| {
        if (tag.e == edge) s.panel.addCssClass(tag.c) else s.panel.removeCssClass(tag.c);
    }
    const horizontal = edge == .top or edge == .bottom;
    // A floating panel keeps the configured thickness: the surface grows by
    // the screen-edge gap instead of letting the inset shrink the panel (and
    // with it the dock icons and running dots).
    const gap: u16 = if (s.bar != null and !s.manager.preferences.prefs().forOutput(s.output.connector).attached) 4 else 0;
    const thickness = size + gap;
    if (s.bar) |bar| {
        bar.thickness = size;
        bar.geometry(!horizontal, (if (horizontal) s.output.bounds.width else s.output.bounds.height) - 2 * barEnds(s));
        if (!horizontal and s.viewport == null) {
            // Retain the panel's existing reference while changing parents.
            // A short output scrolls vertically instead of widening the bar.
            s.window.setChild(null);
            const scroll = gtk.ScrolledWindow.new();
            scroll.setPolicy(.never, .automatic);
            scroll.setPropagateNaturalHeight(0);
            scroll.setChild(s.panel);
            s.window.setChild(scroll.as(gtk.Widget));
            s.viewport = scroll;
        } else if (horizontal) {
            if (s.viewport) |scroll| {
                scroll.setChild(null);
                s.window.setChild(s.panel);
                s.viewport = null;
            }
        }
    }
    s.window.setDefaultSize(if (horizontal) 1 else thickness, if (horizontal) thickness else 1);
    const content = if (s.kind == .frame) size else size -| 8;
    s.panel.setSizeRequest(if (horizontal) -1 else content, if (horizontal) content else -1);
    barMargins(s, edge);
    if (s.autohide) |controller| controller.measured(thickness) else layer.setExclusiveZone(s.window, if (s.bar_off) -1 else thickness);
}
/// Both bar ends inset by the floating gap plus the configured end offset,
/// attached or floating.
fn barEnds(s: *Surface) i32 {
    const pref = s.manager.preferences.prefs().forOutput(s.output.connector);
    return @as(i32, if (pref.attached) 0 else 4) + pref.offset;
}
/// Floating bars inset 4px from the screen edge; the end offset insets both
/// ends in either mode, squishing the bar toward the screen center. Vertical
/// bars carry the insets on the scroll viewport so they never become
/// scrollable content. The side facing applications stays flush so the panel
/// keeps its full thickness.
fn barMargins(s: *Surface, edge: Edge) void {
    const pref = s.manager.preferences.prefs().forOutput(s.output.connector);
    const gap: c_int = if (pref.attached) 0 else 4;
    const ends: c_int = gap + @as(c_int, pref.offset);
    const horizontal = edge == .top or edge == .bottom;
    const host = if (s.viewport) |scroll| scroll.as(gtk.Widget) else s.panel;
    host.setMarginStart(if (edge == .right) 0 else if (horizontal) ends else gap);
    host.setMarginEnd(if (edge == .left) 0 else if (horizontal) ends else gap);
    host.setMarginTop(if (edge == .bottom) 0 else if (horizontal) gap else ends);
    host.setMarginBottom(if (edge == .top) 0 else if (horizontal) gap else ends);
    if (s.viewport != null) {
        s.panel.setMarginStart(0);
        s.panel.setMarginEnd(0);
        s.panel.setMarginTop(0);
        s.panel.setMarginBottom(0);
    }
}
fn serviceProbe(_: *gdk.FrameClock, s: *Surface) callconv(.c) void {
    if (s.settings) |view| view.probe(s.window);
    if (s.notifications) |view| view.probe(s.window);
    if (s.media) |view| view.probe(s.window);
    if (s.tray) |view| view.probe(s.window);
    if (s.control) |panel| panel.probe(s.window);
}
fn barMapped(_: *gtk.Widget, s: *Surface) callconv(.c) void {
    if (s.measure_clock) |clock| {
        if (object.signalHandlerIsConnected(clock.as(object.Object), s.measure_signal) != 0) object.signalHandlerDisconnect(clock.as(object.Object), s.measure_signal);
        clock.unref();
        s.measure_clock = null;
    }
    if (s.window.as(gtk.Widget).getFrameClock()) |clock| {
        _ = clock.ref();
        s.measure_clock = clock;
        s.measure_signal = gdk.FrameClock.signals.after_paint.connect(clock, *Surface, measured, s, .{});
    }
}
fn barVisibilityChanged(context: *anyopaque) void {
    const s: *Surface = @ptrCast(@alignCast(context));
    if (s.manager.popup) |popup| if (popup.output == s.output) s.manager.positionPopup();
    if (s.manager.osd) |osd| if (osd.output == s.output) Manager.positionOsd(osd);
    s.manager.positionNotifications();
}
fn barPlacementBounds(o: *Output) Rect {
    const surface = o.bar orelse return o.usable;
    const controller = surface.autohide orelse return o.usable;
    if (controller.state.mode != .autohide) return o.usable;
    return policy.withBarFootprint(o.bounds, o.usable, surface.edge, o.reservations.bar_size);
}
fn measured(_: *gdk.FrameClock, s: *Surface) callconv(.c) void {
    const horizontal = s.edge == .top or s.edge == .bottom;
    const size = if (horizontal) s.window.as(gtk.Widget).getHeight() else s.window.as(gtk.Widget).getWidth();
    if (size > 0 and size <= 65535) {
        if (s.autohide) |controller| controller.measured(size) else layer.setExclusiveZone(s.window, if (s.bar_off) -1 else size);
        if (s.output.reservations.bar_size != size) {
            s.output.reservations.bar_size = @intCast(size);
            barVisibilityChanged(s);
        }
    }
}
fn notesChanged(context: *anyopaque) void {
    const self: *Manager = @ptrCast(@alignCast(context));
    if (!self.running) return;
    const summary = self.notes.core.summary();
    for (self.outputs.items) |output| if (output.bar) |surface| if (surface.bar) |bar| bar.notesChanged(summary);
    if (self.notes_desktop) |desk| desk.sync() else if (!self.notes.locked) if (ensureNotesDesktop(self)) |desk| desk.sync();
}
fn notesDocumentChanged(context: *anyopaque) void {
    const self: *Manager = @ptrCast(@alignCast(context));
    if (!self.running) return;
    if (self.notes_desktop) |desk| desk.sync() else if (!self.notes.locked) if (ensureNotesDesktop(self)) |desk| desk.sync();
}
fn syncNotesSpoolScope(self: *Manager) void {
    if (self.client.availability != .ready or self.client.model.session.len != 32) {
        self.notes.clearSpoolScope();
        return;
    }
    const identity = self.effects.display_session orelse {
        self.notes.clearSpoolScope();
        return;
    };
    if (!std.mem.eql(u8, &identity, self.client.model.session)) {
        self.notes.clearSpoolScope();
        return;
    }
    const runtime = glib.getenv("XDG_RUNTIME_DIR") orelse {
        self.notes.clearSpoolScope();
        return;
    };
    self.notes.setSpoolScope(std.mem.span(runtime), self.client.model.session);
}
fn ensureNotesDesktop(self: *Manager) ?*@import("../../notes/ui/desktop.zig").Desktop {
    if (self.notes_desktop) |desk| return desk;
    const desk = @import("../../notes/ui/desktop.zig").Desktop.create(&self.notes, false, null) catch |err| {
        log.warn("event=notes-desktop-open-failed error={s}", .{@errorName(err)});
        return null;
    };
    desk.style_window = notesStyleWindow;
    desk.style_ctx = self;
    self.notes_desktop = desk;
    styleNotesDesktop(self, desk);
    return desk;
}
/// Mirror `config/service.zig:style` for Sticky Notes windows: same scope
/// classes and preference-driven density/motion, without a panel argument.
fn notesStyleWindow(context: *anyopaque, window: *gtk.Window) void {
    const self: *Manager = @ptrCast(@alignCast(context));
    const widget = window.as(gtk.Widget);
    for ([_][*:0]const u8{ "pearl-dark", "pearl-light", "pearl-custom", "pearl-gtk", "pearl-compact", "pearl-reduced-motion" }) |class| widget.removeCssClass(class);
    const p = self.preferences.prefs();
    widget.addCssClass(if (self.preferences.live == null) "pearl-dark" else if (p.theme.mode == .gtk) "pearl-gtk" else "pearl-custom");
    if (p.density == .compact) widget.addCssClass("pearl-compact");
    if (p.reduced_motion) widget.addCssClass("pearl-reduced-motion");
}
fn styleNotesDesktop(self: *Manager, desk: *@import("../../notes/ui/desktop.zig").Desktop) void {
    if (desk.board_win) |board| notesStyleWindow(self, board.window);
    for (desk.entries.items) |win| notesStyleWindow(self, win.window);
}
fn notesPresent(context: *anyopaque, note_id: ?[]const u8) void {
    const self: *Manager = @ptrCast(@alignCast(context));
    if (!self.running or self.notes.locked) return;
    const desk = ensureNotesDesktop(self) orelse return;
    desk.present(note_id);
}
fn notesNotify(context: *anyopaque, summary: []const u8, body: []const u8, urgent: bool, replaces: u32) u32 {
    const self: *Manager = @ptrCast(@alignCast(context));
    const notifications = &self.session_services.notifications;
    notifications.local_context = self;
    notifications.local_invoke = notesLocalAction;
    const actions = [_]@import("../../services/notifications.zig").LocalAction{
        .{ .key = "open", .label = tr("Open") },
        .{ .key = "snooze-short", .label = tr("Snooze 10 min") },
        .{ .key = "snooze-long", .label = tr("Snooze 1 h") },
        .{ .key = "dismiss", .label = tr("Dismiss") },
    };
    return notifications.warnLocal(summary, body, "pearl-sticky-notes-symbolic", urgent, replaces, &actions) orelse 0;
}
fn notesLocalAction(context: *anyopaque, notifications: *@import("../../services/notifications.zig").Notifications, id: u32, key: []const u8) void {
    const self: *Manager = @ptrCast(@alignCast(context));
    var targets: @import("../../notes/service.zig").NotificationTargets = .{};
    self.notes.notesForNotification(id, &targets);
    if (targets.count == 0) {
        _ = notifications.close(id, 2);
        return;
    }
    // The notification is closed by this action; release every slot it owned
    // before presenting or snoozing so a later reminder cannot reuse a stale id.
    self.notes.clearNotification(id);
    if (std.mem.eql(u8, key, "open") or std.mem.eql(u8, key, "default")) {
        notesPresent(self, if (targets.count == 1) targets.slice(0) else null);
    } else if (std.mem.eql(u8, key, "snooze-short")) {
        for (0..targets.count) |i| _ = self.notes.reminderAction(.snooze_short, targets.slice(i)) catch {};
    } else if (std.mem.eql(u8, key, "snooze-long")) {
        for (0..targets.count) |i| _ = self.notes.reminderAction(.snooze_long, targets.slice(i)) catch {};
    } else if (std.mem.eql(u8, key, "dismiss")) {
        for (0..targets.count) |i| _ = self.notes.reminderAction(.dismiss, targets.slice(i)) catch {};
    }
    _ = notifications.close(id, 2);
}

fn barAction(context: *anyopaque, event: Bar.Event) void {
    const s: *Surface = @ptrCast(@alignCast(context));
    const self = s.manager;
    switch (event) {
        .running_apps => |task| runningAction(s, task),
        // Pages without a control center card open in Settings.
        .settings => |page| if (page.isCompact()) self.settingsAction(s.output.id, page, .toggle) catch {} else self.openSettings(.{ .page = page }, null) catch |err| log.warn("event=open-settings page={s} result={s}", .{ page.id(), @errorName(err) }),
        .pane => |pane| {
            if (pane == .control) {
                self.settingsAction(s.output.id, .overview, .toggle) catch {};
                return;
            }
            if (pane == .tray and self.popup != null and self.popup.?.output == s.output and self.pane == .tray) {
                self.popup.?.tray.?.update();
                self.positionPopup();
                return;
            }
            if (self.popup != null and self.popup.?.output == s.output and self.pane == pane) {
                log.debug("event=popup-close-reason reason=bar-pane-toggle", .{});
                self.hidePopup();
            } else self.showPane(s.output, pane) catch {};
        },
        .workspace => |id| {
            self.enqueueAction(.{ .workspace_activate = .{ .id = id } });
        },
        .keyboard => {
            self.enqueueAction(.{ .keyboard_next = .{} });
        },
        .osk => self.toggleOsk(s.output.id),
        .window_switcher => self.cycleWindow(s.output, .next) catch {
            self.error_pending = true;
            self.schedule();
        },
        .overview => {
            self.enqueueAction(.{ .overview_toggle = .{ .output = s.output.id } });
            self.hidePopup();
        },
        .pinboard_toggle => {
            // Wayland protocol, not IPC: the seat object owns visibility.
            if (self.pinboard) |broker| broker.toggle();
        },
        .notes_board => {
            if (self.notes.locked) return;
            if (ensureNotesDesktop(self)) |desk| desk.toggleBoard();
            self.hidePopup();
        },
        .notes_open_board => {
            if (self.notes.locked) return;
            if (ensureNotesDesktop(self)) |desk| desk.present(null);
            self.hidePopup();
        },
        .notes_new => {
            if (self.notes.locked) return;
            const id = self.notes.createNote(.yellow, "", null) catch |err| {
                log.warn("event=notes-new-failed error={s}", .{@errorName(err)});
                return;
            };
            defer a.free(id);
            if (ensureNotesDesktop(self)) |desk| desk.present(id);
            self.hidePopup();
        },
        .toggle_theme => {
            // Same lever the Settings "Color variant" dropdown edits: flip the
            // theme variant and apply it live through the preferences service.
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const alloc = arena.allocator();
            var p = self.preferences.prefs();
            p.theme.variant = if (p.theme.variant == .dark) .light else .dark;
            const json = std.json.Stringify.valueAlloc(alloc, p, .{}) catch |err| {
                log.warn("event=toggle-theme result={s}", .{@errorName(err)});
                return;
            };
            self.preferences.apply(json, self.preferences.revision) catch |err| log.warn("event=toggle-theme result={s}", .{@errorName(err)});
        },
    }
}
fn runningAction(context: *anyopaque, event: Running.Event) void {
    const surface: *Surface = @ptrCast(@alignCast(context));
    const self = surface.manager;
    switch (event) {
        .activate => |id| {
            // enqueue copies opaque IDs and validates current model/capabilities.
            self.enqueueAction(.{ .window_activate = .{ .id = id } });
            self.hidePopup();
        },
        .minimize => |id| {
            self.enqueueAction(.{ .window_minimized = .{ .id = id, .value = true } });
            self.hidePopup();
        },
        .group => |group| {
            const owned = a.dupe(u8, group) catch return;
            defer a.free(owned);
            const output = surface.output;
            self.showPane(output, .running_apps) catch return;
            self.popup.?.running_apps.?.select(owned, 0) catch {};
        },
        .overflow => |skip| {
            const output = surface.output;
            self.showPane(output, .running_apps) catch return;
            self.popup.?.running_apps.?.select(null, skip) catch {};
        },
    }
}
fn dismiss(context: *anyopaque) void {
    const self: *Manager = @ptrCast(@alignCast(context));
    log.debug("event=popup-close-reason reason=dismiss", .{});
    self.hidePopup();
}
fn editSchedulingProfiles(context: *anyopaque) void {
    const s: *Surface = @ptrCast(@alignCast(context));
    barAction(s, .{ .settings = .system });
}
fn dismissSurface(context: *anyopaque) void {
    const s: *Surface = @ptrCast(@alignCast(context));
    dismiss(s.manager);
}
fn layoutAction(context: *anyopaque, value: ?[]const u8) void {
    const s: *Surface = @ptrCast(@alignCast(context));
    s.manager.queryLayout(s.output, value) catch {
        if (s.control.?.label) |label| label.setText(@import("i18n").dtr("pearl", "Layout change unavailable"));
    };
}
fn settingsNavigate(context: *anyopaque, page: navigation.Route) anyerror!void {
    const s: *Surface = @ptrCast(@alignCast(context));
    try s.manager.settingsAction(s.output.id, page, .navigate);
}
/// The arrow sits beside the pane title; a pane without one gets a labeled row.
fn addBack(s: *Surface, panel: *gtk.Box) void {
    const w = @import("libpearl").widgets;
    const first = panel.as(gtk.Widget).getFirstChild();
    const title = if (first) |child| if (child.hasCssClass("pearl-title") != 0) child else null else null;
    const back = if (title != null) w.iconButton("go-previous-symbolic", @import("i18n").dtr("pearl", "Back to control center")) else w.menuItem("go-previous-symbolic", @import("i18n").dtr("pearl", "Control center")).button;
    back.as(gtk.Widget).addCssClass("flat");
    back.as(gtk.Widget).addCssClass("pearl-pane-back");
    back.as(gtk.Widget).setHalign(.start);
    back.as(gtk.Widget).setValign(.center);
    w.name(back.as(gtk.Widget), @import("i18n").dtr("pearl", "Back to control center"));
    _ = gtk.Button.signals.clicked.connect(back, *Surface, backToControl, s, .{});
    const heading = title orelse return panel.prepend(back.as(gtk.Widget));
    const header = w.row(8);
    _ = heading.ref();
    panel.remove(heading);
    header.append(back.as(gtk.Widget));
    header.append(heading);
    heading.unref();
    panel.prepend(header.as(gtk.Widget));
}
fn backToControl(_: *gtk.Button, s: *Surface) callconv(.c) void {
    s.manager.showPaneAt(s.output, .control, .overview) catch {};
}
fn controlTask(context: *anyopaque, task: Panels.Control.Task) void {
    const s: *Surface = @ptrCast(@alignCast(context));
    switch (task) {
        .osk_toggle => s.manager.toggleOsk(null),
        .full_settings => {
            const manager = s.manager;
            const page: navigation.Route = manager.settings_page orelse .overview;
            manager.openSettings(.{ .page = page }, null) catch |err| {
                s.control.?.launchFailed(err);
                return;
            };
        },
        .media, .settings, .aqueous_settings => {
            // Opening the pane frees this surface, so keep the manager.
            const manager = s.manager;
            manager.from_control = true;
            defer manager.from_control = false;
            barAction(s, .{ .pane = switch (task) {
                .media => .media,
                .settings => .settings,
                else => .aqueous_settings,
            } });
        },
        .overview => barAction(s, .overview),
        .close => {
            log.debug("event=popup-close-reason reason=panel-close", .{});
            s.manager.hidePopup();
        },
    }
}
fn kdeconnectLayoutChanged(context: ?*anyopaque) void {
    const self: *Manager = @ptrCast(@alignCast(context.?));
    self.positionPopup();
}
fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, _: gdk.ModifierType, self: *Manager) callconv(.c) c_int {
    if (key != 0xff1b) return 0;
    if (self.popup) |popup| if (popup.control) |control| if (control.connection) |connection| {
        if (connection.page == .network and connection.network.ownsPrompt(connection.owner) and connection.network.pending) {
            connection.network.cancelOwned(connection.owner);
            connection.update();
            return 1;
        }
    };
    if (self.popup) |popup| if (popup.aqueous_settings) |view| {
        if (view.recording != null) return 0; // The recorder owns Escape and restores entry focus.
    };
    if (self.popup) |popup| if (popup.kdeconnect) |view| {
        if (view.handleEscape()) return 1;
    };
    log.debug("event=popup-close-reason reason=escape", .{});
    self.hidePopup();
    return 1;
}
fn otherOutputPressed(click: *gtk.GestureClick, _: c_int, _: f64, _: f64, surface: *Surface) callconv(.c) void {
    const self = surface.manager;
    const popup = self.popup orelse return;
    if (!self.preferences.prefs().popup.dismiss_outside) return;
    if (surface.kind == .bar and popup.output == surface.output) return;
    log.debug("event=popup-close-reason reason=other-output-click", .{});
    self.hidePopup();
    _ = click.as(gtk.Gesture).setState(.claimed);
}
fn popupMapped(widget: *gtk.Widget, self: *Manager) callconv(.c) void {
    const popup = self.popup orelse return;
    if (widget != popup.window.as(gtk.Widget)) return;
    // A chooser may remap its parent to restore nonexclusive keyboard focus.
    // Wait for the new focus grant before interpreting a focus loss.
    popup.popup_had_focus = false;
    popup.popup_had_seat_focus = false;
}
fn popupFocusChanged(window: *object.Object, _: *object.ParamSpec, self: *Manager) callconv(.c) void {
    const popup = self.popup orelse return;
    if (window != popup.window.as(object.Object)) return;
    if (popup.window.isActive() != 0) popup.popup_had_focus = true;
    self.schedule();
}
fn outsideReleased(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Manager) callconv(.c) void {
    if (!self.preferences.prefs().popup.dismiss_outside) return;
    const s = self.popup orelse return;
    const picked = s.window.as(gtk.Widget).pick(x, y, .{});
    const inside = if (s.viewport) |viewport| viewport.as(gtk.Widget) else s.panel;
    if (picked) |widget| if (widget == inside or widget.isAncestor(inside) != 0) return;
    log.debug("event=popup-close-reason reason=outside-click", .{});
    self.hidePopup();
}
fn osdExpired(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Manager = @ptrCast(@alignCast(data.?));
    self.osd_source = 0;
    self.dismissOsd();
    return 0;
}

fn titlePreview(text: []const u8) []const u8 {
    var n = @min(text.len, 128);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

fn captureRequested(context: *anyopaque, region: ?[]const u8) !void {
    const surface: *Surface = @ptrCast(@alignCast(context));
    const manager = surface.manager;
    manager.syncClipboardPrivacy();
    const output = surface.output;
    const crop = if (region) |text| try @import("../../services/clipboard_policy.zig").region(text, output.bounds.width, output.bounds.height) else null;
    try manager.capture.take(output.connector, output.bounds.width, output.bounds.height, crop);
    manager.capture_hide = true;
    manager.capture_feedback = true;
    manager.schedule();
}

fn switcherPrevious(_: *gtk.Button, surface: *Surface) callconv(.c) void {
    surface.manager.cycleWindow(surface.output, .previous) catch {
        surface.manager.error_pending = true;
        surface.manager.schedule();
    };
}
fn switcherNext(_: *gtk.Button, surface: *Surface) callconv(.c) void {
    surface.manager.cycleWindow(surface.output, .next) catch {
        surface.manager.error_pending = true;
        surface.manager.schedule();
    };
}

fn announceSwitcher(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Manager = @ptrCast(@alignCast(data.?));
    self.switcher_announcement = 0;
    if (self.switcher) |surface| surface.panel.as(gtk.Accessible).announce((surface.switcher_spoken orelse return 0).ptr, .medium);
    return 0;
}
