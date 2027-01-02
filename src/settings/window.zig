//! Ordinary GTK application window. Page bodies own their scroll/focus; host
//! chrome owns navigation, status and footer. No layer-shell or service objects.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const nav = @import("../desktop/settings_navigation.zig");
const search_index = @import("search_index.zig");
const w = @import("libpearl").widgets;
const theme = @import("libpearl").theme;
const appearance = @import("libpearl").appearance;
const log = std.log.scoped(.settings);
const a = std.heap.c_allocator;
const count = std.enums.values(nav.Route).len;
const Page = struct { scroll: *gtk.ScrolledWindow, body: *gtk.Widget, focus: ?*gtk.Widget = null };
const navigation_count = nav.entries.len;
/// The widest the page column grows, padding included.
const content_width = 940;
/// Below this window width the footer text sits above its buttons.
const footer_stack_width = 560;
const Link = struct { owner: *Window, target: nav.Target, button: *gtk.ToggleButton };
const CategoryLink = struct { owner: *Window, target: nav.Target, button: *gtk.Button };
const Shortcut = struct { owner: *Window, url: ?[:0]const u8 = null, target: ?nav.Target = null };
const SearchLink = struct { owner: *Window, index: usize };
const ResultLink = struct { owner: *Window, copy: usize, hit: usize };
const max_search_hits = 64;
const SectionState = struct { scroll: f64 = 0, focus: ?*gtk.Widget = null };
pub const Window = struct {
    window: *gtk.Window,
    root: *gtk.Box,
    sidebar: *gtk.Box,
    narrow_brand: *gtk.Box,
    sections: *gtk.MenuButton,
    popover: *gtk.Popover,
    popup_scroll: *gtk.ScrolledWindow,
    heading: *gtk.Label,
    heading_anchor: *gtk.Widget,
    heading_slot: *gtk.Widget,
    toolbar_row: *gtk.Widget,
    header_controls: *gtk.Widget,
    window_controls: [2]*gtk.WindowControls,
    aqueous_section: usize = 0,
    aqueous_accessibility_page_index: ?c_int = null,
    pending_aqueous_selection: ?@import("editor.zig").Selection = null,
    subtitle: *gtk.Label,
    stack: *gtk.Stack,
    footer: *gtk.Box,
    footer_line: *gtk.Box,
    footer_text: *gtk.Label,
    save: *gtk.Button,
    merge_button: *gtk.Button,
    actions: *gtk.Box,
    draft_badge: *gtk.Label,
    editor: *@import("editor.zig").Editor,
    aqueous: *@import("aqueous_editor.zig").Editor,
    aqueous_view: ?*@import("../desktop/aqueous_settings.zig").ViewFor(@import("aqueous_editor.zig").Editor) = null,
    aqueous_footer: *gtk.Box,
    review_button: *gtk.Button,
    /// Scheduler profiles share the bar flyout's service and helper.
    scheduler_service: ?*@import("../services/scheduling.zig").Service = null,
    scheduler_view: ?*@import("scheduler_view.zig").View = null,
    autostart_service: ?*@import("../services/autostart.zig").Service = null,
    autostart_view: ?*@import("autostart_view.zig").View = null,
    accounts_service: ?*@import("../services/accounts.zig").Service = null,
    accounts_view: ?*@import("users_view.zig").View = null,
    default_apps_view: ?*@import("default_apps_view.zig").View = null,
    plugins_view: ?*@import("plugins_view.zig").View = null,
    about_view: ?*@import("about_view.zig").View = null,
    notification_filters: ?*@import("notification_filters_view.zig").View = null,
    preferences_view: ?*@import("preferences_view.zig").View = null,
    accessibility_view: ?*@import("accessibility_view.zig").View = null,
    assistant_view: ?*@import("assistant_view.zig").View = null,
    preference_pages: [1]?*@import("preference_pages.zig").View = .{null},
    live_pages: [count]?*@import("live_view.zig").View = @splat(null),
    close_dialog: ?*gtk.Dialog = null,
    saved_dialog: ?*gtk.Dialog = null,
    defaults_button: ?*gtk.Button = null,
    defaults_dialog: ?*gtk.Dialog = null,
    saved_button: *gtk.Button,
    font_size: u8 = 14,
    discard: *gtk.Button,
    retry_button: *gtk.Button,
    status: *gtk.Label,
    display_count: *gtk.Label,
    aqueous_states: [nav.aqueous_page_sections.len]SectionState = @splat(.{}),
    aqueous_rebuilding: bool = false,
    display_focus_id: [64]u8 = @splat(0),
    navigation_signals: [2]c_ulong = @splat(0),
    navigation_reveal_id: c_uint = 0,
    nav_search: [128:0]u8 = @splat(0),
    nav_search_filling: bool = false,
    search_entries: [2]*gtk.SearchEntry = undefined,
    search_links: [2]SearchLink = undefined,
    nav_scrolls: [2]*gtk.ScrolledWindow = undefined,
    group_labels: [2][std.enums.values(nav.Group).len]*gtk.Label = undefined,
    no_results: [2]*gtk.Label = undefined,
    results_box: [2]*gtk.Box = undefined,
    result_buttons: [2][max_search_hits]*gtk.Button = undefined,
    result_links: [2][max_search_hits]ResultLink = undefined,
    search_hits: [max_search_hits]search_index.Hit = undefined,
    search_hit_count: usize = 0,
    results_arena: std.heap.ArenaAllocator,
    pending_pearl_reveal: [256:0]u8 = @splat(0),
    pearl_reveal_tries: u8 = 0,
    pages: [count]Page = undefined,
    links: [2 * navigation_count]Link = undefined,
    shortcut_buttons: [2][4]*gtk.Button = undefined,
    target: nav.Target = .{},
    arena: std.heap.ArenaAllocator,
    css: *gtk.CssProvider,
    native_css: *gtk.CssProvider,
    font_css: *gtk.CssProvider,
    context: *anyopaque,
    retry: *const fn (*anyopaque) void,
    close: *const fn (*anyopaque) void,
    connected: bool = false,
    fixture: bool,
    fixture_power: ?*@import("power_view.zig").View = null,
    narrow: bool = false,
    changing: bool = false,
    styled_revision: ?u64 = null,
    style_mode: []const u8 = "dark",
    appearance_updates: u64 = 0,
    activation_contexts: u64 = 0,
    key_events: u64 = 0,
    pointer_x: f64 = -1,
    pointer_y: f64 = -1,
    layout_id: c_ulong = 0,
    capabilities_id: c_ulong = 0,
    native: ?*gdk.Surface = null,
    resize_id: c_uint = 0,
    restore_id: c_uint = 0,
    restore_tick: c_uint = 0,
    restore_frame: bool = false,
    restore_new_focus: bool = false,
    pub fn create(app: *gtk.Application, context: *anyopaque, retry: @FieldType(Window, "retry"), close: @FieldType(Window, "close"), fixture: bool, editor: *@import("editor.zig").Editor, aqueous: *@import("aqueous_editor.zig").Editor) !*Window {
        const self = try a.create(Window);
        const win = gtk.ApplicationWindow.new(app).as(gtk.Window);
        _ = win.ref();
        const root = w.column(0);
        // An invisible titlebar keeps client-side decorations.
        const titlebar = gtk.Box.new(.horizontal, 0);
        titlebar.as(gtk.Widget).setVisible(0);
        const sections = gtk.MenuButton.new();
        sections.setLabel(@import("i18n").dtr("pearl", "Sections"));
        const popover = gtk.Popover.new();
        sections.setPopover(popover);
        const layout = w.row(0);
        layout.as(gtk.Widget).setVexpand(1);
        layout.as(gtk.Widget).addCssClass("settings-shell");
        const sidebar = w.column(0);
        sidebar.as(gtk.Widget).setHexpand(0);
        sidebar.as(gtk.Widget).addCssClass("settings-sidebar");
        // Begin compact so the first minimum-size hint fits narrow placement.
        // The first surface allocation reveals the sidebar on wide windows.
        sidebar.as(gtk.Widget).setVisible(0);
        const sidebar_handle = gtk.WindowHandle.new();
        const sidebar_brand = brandRow();
        sidebar_brand.as(gtk.Widget).addCssClass("settings-sidebar-header");
        sidebar_handle.setChild(sidebar_brand.as(gtk.Widget));
        sidebar.append(sidebar_handle.as(gtk.Widget));
        const sidebar_scroll = gtk.ScrolledWindow.new();
        // The navigation box pins its search box; the inner list scrolls. The
        // outer scroll only engages when the whole shell exceeds the viewport.
        sidebar_scroll.setPolicy(.never, .automatic);
        sidebar_scroll.as(gtk.Widget).setSizeRequest(220, -1);
        sidebar_scroll.as(gtk.Widget).setVexpand(1);
        sidebar.append(sidebar_scroll.as(gtk.Widget));
        const popup_scroll = gtk.ScrolledWindow.new();
        popup_scroll.setPolicy(.never, .automatic);
        popup_scroll.as(gtk.Widget).setSizeRequest(240, -1);
        popover.setChild(popup_scroll.as(gtk.Widget));
        layout.append(sidebar.as(gtk.Widget));
        const main = w.column(0);
        main.as(gtk.Widget).setHexpand(1);
        main.as(gtk.Widget).setVexpand(1);
        main.as(gtk.Widget).addCssClass("settings-content");
        // Clip the page and footer to the content card's rounded corners.
        main.as(gtk.Widget).setOverflow(.hidden);
        const toolbar_handle = gtk.WindowHandle.new();
        const toolbar = gtk.CenterBox.new();
        toolbar.as(gtk.Widget).addCssClass("settings-toolbar");
        const narrow_brand = brandRow();
        toolbar.setStartWidget(narrow_brand.as(gtk.Widget));
        const toolbar_end = w.row(10);
        sections.as(gtk.Widget).setValign(.center);
        toolbar_end.append(sections.as(gtk.Widget));
        const controls = gtk.WindowControls.new(.end);
        controls.setDecorationLayout("menu:minimize,maximize,close");
        toolbar_end.append(controls.as(gtk.Widget));
        toolbar.setEndWidget(toolbar_end.as(gtk.Widget));
        toolbar_handle.setChild(toolbar.as(gtk.Widget));
        main.append(toolbar_handle.as(gtk.Widget));
        const page_header = w.column(7);
        page_header.as(gtk.Widget).addCssClass("settings-page-header");
        const heading = w.label("", "settings-heading");
        heading.as(object.Object).set("accessible-role", @backingInt(gtk.AccessibleRole.heading), @as(?[*:0]const u8, null));
        heading.as(gtk.Accessible).updateProperty(.level, @as(c_int, 1), @as(c_int, -1));
        page_header.as(gtk.Widget).setFocusable(1);
        const subtitle = w.label("", "pearl-secondary");
        const heading_row = w.row(16);
        heading_row.as(gtk.Widget).addCssClass("settings-heading-row");
        const display_count = w.label("", "pearl-secondary");
        display_count.as(gtk.Widget).setHexpand(0);
        display_count.as(gtk.Widget).setHalign(.end);
        display_count.as(gtk.Widget).setValign(.center);
        display_count.as(gtk.Widget).setVisible(0);
        display_count.setMaxWidthChars(22);
        heading_row.append(heading.as(gtk.Widget));
        heading_row.append(display_count.as(gtk.Widget));
        const heading_slot = besideControls(heading_row.as(gtk.Widget));
        page_header.append(heading_slot);
        page_header.append(subtitle.as(gtk.Widget));
        const saved_button = w.wrappingButton(@import("i18n").dtr("pearl", "View saved JSON"));
        saved_button.as(gtk.Widget).setHalign(.start);
        saved_button.as(gtk.Widget).setVisible(0);
        page_header.append(saved_button.as(gtk.Widget));
        // The header doubles as the drag area the hidden toolbar provided.
        const header_controls = gtk.WindowControls.new(.end);
        header_controls.setDecorationLayout("menu:minimize,maximize,close");
        const header_controls_box = w.row(0);
        header_controls_box.as(gtk.Widget).addCssClass("settings-toolbar");
        header_controls_box.as(gtk.Widget).setHalign(.end);
        header_controls_box.as(gtk.Widget).setValign(.start);
        header_controls_box.append(header_controls.as(gtk.Widget));
        header_controls_box.as(gtk.Widget).setVisible(0);
        const header_overlay = gtk.Overlay.new();
        header_overlay.setChild(w.clamp(content_width, page_header.as(gtk.Widget)));
        header_overlay.addOverlay(header_controls_box.as(gtk.Widget));
        const header_handle = gtk.WindowHandle.new();
        header_handle.setChild(header_overlay.as(gtk.Widget));
        main.append(header_handle.as(gtk.Widget));
        const status_box = w.row(12);
        status_box.as(gtk.Widget).addCssClass("settings-status");
        const status = w.label("", "pearl-secondary");
        const retry_button = w.wrappingButton(@import("i18n").dtr("pearl", "Retry"));
        status_box.append(status.as(gtk.Widget));
        status_box.append(retry_button.as(gtk.Widget));
        main.append(w.clamp(content_width, status_box.as(gtk.Widget)));
        const stack = gtk.Stack.new();
        stack.setHhomogeneous(0);
        stack.setVhomogeneous(0);
        stack.setTransitionType(.none);
        stack.as(gtk.Widget).setVexpand(1);
        main.append(stack.as(gtk.Widget));
        const footer = w.column(8);
        footer.as(gtk.Widget).addCssClass("settings-footer");
        const footer_text = w.label("", "pearl-secondary");
        footer_text.setMaxWidthChars(64);
        const actions = w.row(8);
        actions.as(gtk.Widget).setHalign(.end);
        // Single-line labels and centred valign: the footer grows when a draft
        // badge appears, and stretched or wrapping buttons turn into pills.
        const review_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Review drafts"));
        const discard = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Discard"));
        const save = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Apply & save"));
        save.as(gtk.Widget).addCssClass("pearl-primary");
        const merge_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Merge changes"));
        for ([_]*gtk.Button{ review_button, discard, save, merge_button }) |button| button.as(gtk.Widget).setValign(.center);
        review_button.as(gtk.Widget).setVisible(0);
        actions.append(review_button.as(gtk.Widget));
        actions.append(merge_button.as(gtk.Widget));
        merge_button.as(gtk.Widget).setVisible(0);
        actions.append(discard.as(gtk.Widget));
        actions.append(save.as(gtk.Widget));
        const footer_labels = w.column(4);
        const draft_badge = w.label(@import("i18n").dtr("pearl", "Unsaved changes"), "settings-draft-badge");
        draft_badge.as(gtk.Widget).setVisible(0);
        footer_labels.as(gtk.Widget).setHexpand(1);
        footer_labels.as(gtk.Widget).setValign(.center);
        footer_labels.append(draft_badge.as(gtk.Widget));
        footer_labels.append(footer_text.as(gtk.Widget));
        const footer_line = w.row(16);
        footer_line.as(gtk.Widget).addCssClass("settings-footer-line");
        footer_line.append(footer_labels.as(gtk.Widget));
        footer_line.append(actions.as(gtk.Widget));
        footer.append(footer_line.as(gtk.Widget));
        const aqueous_footer = w.column(6);
        aqueous_footer.as(gtk.Widget).setVisible(0);
        footer.append(aqueous_footer.as(gtk.Widget));
        main.append(footer.as(gtk.Widget));
        layout.append(main.as(gtk.Widget));
        root.append(layout.as(gtk.Widget));
        win.setTitle(@import("i18n").dtr("pearl", "Pearl Settings"));
        win.setTitlebar(titlebar.as(gtk.Widget));
        win.setChild(root.as(gtk.Widget));
        @import("libpearl").scope(win.as(gtk.Widget), &.{ "settings-window", "settings-narrow" });
        win.setDefaultSize(1040, 760);
        const display = win.as(gtk.Widget).getDisplay();
        const monitors = display.getMonitors();
        if (monitors.getNItems() > 0) {
            const monitor: *gdk.Monitor = @ptrCast(monitors.getItem(0).?);
            defer monitor.unref();
            var rect: gdk.Rectangle = undefined;
            monitor.getGeometry(&rect);
            win.setDefaultSize(@min(1040, @max(240, rect.f_width - 32)), @min(760, @max(200, rect.f_height - 64)));
        }
        self.* = .{ .aqueous = aqueous, .aqueous_footer = aqueous_footer, .review_button = review_button, .window = win, .root = root, .sidebar = sidebar, .narrow_brand = narrow_brand, .sections = sections, .popover = popover, .popup_scroll = popup_scroll, .heading = heading, .heading_anchor = page_header.as(gtk.Widget), .heading_slot = heading_slot, .toolbar_row = toolbar_handle.as(gtk.Widget), .header_controls = header_controls_box.as(gtk.Widget), .window_controls = .{ controls, header_controls }, .subtitle = subtitle, .stack = stack, .footer = footer, .footer_line = footer_line, .footer_text = footer_text, .save = save, .discard = discard, .merge_button = merge_button, .actions = actions, .draft_badge = draft_badge, .editor = editor, .saved_button = saved_button, .retry_button = retry_button, .status = status, .display_count = display_count, .arena = .init(a), .results_arena = .init(a), .context = context, .retry = retry, .close = close, .fixture = fixture, .narrow = true, .css = gtk.CssProvider.new(), .native_css = gtk.CssProvider.new(), .font_css = gtk.CssProvider.new() };
        errdefer self.destroy();
        sidebar_scroll.setChild(self.navigationShell(0).as(gtk.Widget));
        popup_scroll.setChild(self.navigationShell(1).as(gtk.Widget));
        for (self.nav_scrolls, 0..) |scroll, i| {
            self.navigation_signals[i] = gtk.Adjustment.signals.changed.connect(scroll.getVadjustment(), *Window, navigationAllocated, self, .{});
        }
        for (std.enums.values(nav.Route)) |route| {
            const body = w.column(16);
            body.as(gtk.Widget).addCssClass("settings-body");
            body.as(gtk.Widget).setValign(.start);
            const scroll = gtk.ScrolledWindow.new();
            scroll.setPolicy(.never, .automatic);
            scroll.setChild(w.clamp(content_width, body.as(gtk.Widget)));
            _ = stack.addNamed(scroll.as(gtk.Widget), route.id());
            self.pages[@backingInt(route)] = .{ .scroll = scroll, .body = body.as(gtk.Widget) };
            self.compose(route, body);
        }
        var aqueous_advanced_host: ?*gtk.Box = null;
        if (!fixture) {
            const appearance_page = &self.pages[@backingInt(nav.Route.appearance)];
            const appearance_body = object.ext.cast(gtk.Box, appearance_page.body).?;
            while (appearance_body.as(gtk.Widget).getFirstChild()) |child| appearance_body.remove(child);
            self.preferences_view = try @import("preferences_view.zig").View.create(win, appearance_body, editor);
            const assistant_body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.assistant)].body).?;
            while (assistant_body.as(gtk.Widget).getFirstChild()) |child| assistant_body.remove(child);
            self.assistant_view = try @import("assistant_view.zig").View.create(assistant_body, editor);
            const advanced_page = &self.pages[@backingInt(nav.Route.advanced)];
            // One Advanced page owns both raw documents: Pearl preferences and
            // the former Aqueous Advanced section (status, receipts, raw TOML,
            // draft request). The two drafts and their footers stay separate.
            const advanced_body = w.column(16);
            advanced_body.as(gtk.Widget).addCssClass("settings-body");
            advanced_body.as(gtk.Widget).setValign(.start);
            const pearl_card = w.column(12);
            pearl_card.as(gtk.Widget).addCssClass("settings-card");
            pearl_card.as(gtk.Widget).addCssClass("settings-raw-card");
            pearl_card.append(w.label(@import("i18n").dtr("pearl", "Pearl preferences"), "pearl-card-title").as(gtk.Widget));
            pearl_card.append(w.label(@import("i18n").dtr("pearl", "The complete preferences document. Edits here change the draft the other pages show."), "pearl-secondary").as(gtk.Widget));
            pearl_card.append(self.preferences_view.?.raw_view.as(gtk.Widget));
            advanced_body.append(pearl_card.as(gtk.Widget));
            const aqueous_advanced = w.column(16);
            advanced_body.append(aqueous_advanced.as(gtk.Widget));
            aqueous_advanced_host = aqueous_advanced;
            advanced_page.body = advanced_body.as(gtk.Widget);
            advanced_page.scroll.setChild(w.clamp(content_width, advanced_page.body));
            // The global reset stays last on Advanced, below both raw documents.
            const reset = w.column(8);
            reset.append(w.label(@import("i18n").dtr("pearl", "Replace every Pearl preference with its default value. Aqueous compositor settings are not changed."), "pearl-secondary").as(gtk.Widget));
            const reset_button = w.wrappingButton(@import("i18n").dtr("pearl", "Restore default settings"));
            reset_button.as(gtk.Widget).addCssClass("pearl-destructive");
            reset_button.as(gtk.Widget).setHalign(.start);
            _ = gtk.Button.signals.clicked.connect(reset_button, *Window, defaultsClicked, self, .{});
            reset.append(reset_button.as(gtk.Widget));
            self.defaults_button = reset_button;
            advanced_body.append(reset.as(gtk.Widget));
            for ([_]nav.Route{.bar}, 0..) |route, i| {
                const host = object.ext.cast(gtk.Box, self.pages[@backingInt(route)].body).?;
                while (host.as(gtk.Widget).getFirstChild()) |child| host.remove(child);
                self.preference_pages[i] = try @import("preference_pages.zig").View.create(host, editor, self, invalidatePageFocus);
            }
            const bar_body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.bar)].body).?;
            bar_body.append(self.preferences_view.?.desktop_host.as(gtk.Widget));
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.plugins)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            self.plugins_view = try @import("plugins_view.zig").View.create(body, editor, self, invalidatePageFocus);
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.about)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            self.about_view = try @import("about_view.zig").View.create(body);
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.system)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            const service = try a.create(@import("../services/scheduling.zig").Service);
            service.* = .{ .app = app.as(gio.Application), .context = self, .changed = schedulerChanged, .enabled = true, .notify = false };
            self.scheduler_service = service;
            service.start();
            self.scheduler_view = try @import("scheduler_view.zig").View.create(body, service);
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.accessibility)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            self.accessibility_view = try @import("accessibility_view.zig").View.create(body, win, editor, aqueous, self.preferences_view.?.osk_host);
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.startup)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            const autostart = try a.create(@import("../services/autostart.zig").Service);
            autostart.* = .{ .app = app.as(gio.Application), .context = self, .changed = autostartChanged };
            self.autostart_service = autostart;
            autostart.start() catch {
                autostart.err = "Startup applications are unavailable.";
            };
            self.autostart_view = try @import("autostart_view.zig").View.create(body, autostart);
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.users)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            const accounts_service = try a.create(@import("../services/accounts.zig").Service);
            accounts_service.* = .{ .app = app.as(gio.Application), .context = self, .changed = accountsChanged };
            self.accounts_service = accounts_service;
            accounts_service.start();
            self.accounts_view = try @import("users_view.zig").View.create(body, accounts_service, self, invalidatePageFocus);
            self.accounts_view.?.password_action = usersPasswordRequested;
            self.accounts_view.?.cancel_action = usersPasswordCancelRequested;
            self.accounts_view.?.password_context = self;
        }
        if (!fixture) {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.defaults)].body).?;
            while (body.as(gtk.Widget).getFirstChild()) |child| body.remove(child);
            self.default_apps_view = try @import("default_apps_view.zig").View.create(body);
        }
        if (!fixture) for ([_]nav.Route{ .overview, .network, .bluetooth, .kdeconnect, .sound, .power, .notifications }) |route| {
            const body = object.ext.cast(gtk.Box, self.pages[@backingInt(route)].body).?;
            if (route != .overview) while (body.as(gtk.Widget).getFirstChild()) |child| {
                body.remove(child);
            };
            var notification_header: ?*gtk.Box = null;
            if (route == .notifications) {
                notification_header = w.column(12);
                body.append(notification_header.?.as(gtk.Widget));
                const filters = w.column(12);
                body.append(filters.as(gtk.Widget));
                self.notification_filters = try @import("notification_filters_view.zig").View.create(filters, win, editor, self, invalidatePageFocus);
            }
            const host = w.column(12);
            body.append(host.as(gtk.Widget));
            self.live_pages[@backingInt(route)] = try @import("live_view.zig").View.create(host, win, editor, route, self, invalidatePageFocus);
            self.live_pages[@backingInt(route)].?.header_host = notification_header;
        };
        if (!fixture) {
            const host = object.ext.cast(gtk.Box, self.pages[@backingInt(nav.Route.aqueous)].body).?;
            while (host.as(gtk.Widget).getFirstChild()) |child| host.remove(child);
            const accessibility = self.accessibility_view.?;
            self.aqueous_view = try @import("../desktop/aqueous_settings.zig").ViewFor(@import("aqueous_editor.zig").Editor).createInWithAccessibilityHosts(host, aqueous, win, aqueous_footer, aqueous_advanced_host, accessibility.colorblind_host, accessibility.screen_reader_host);
            self.aqueous_view.?.rebuild_observer = .{ .context = self, .notify = aqueousRebuilt };
            self.aqueous_view.?.open_appearance = .{ .context = self, .notify = aqueousAppearanceRequested };
            self.aqueous_view.?.open_section = .{ .context = self, .notify = aqueousSectionRequested };
            self.aqueous_view.?.open_route = .{ .context = self, .notify = aqueousRouteRequested };
        }
        _ = gtk.Button.signals.clicked.connect(review_button, *Window, reviewClicked, self, .{});
        gtk.StyleContext.addProviderForDisplay(display, self.css.as(gtk.StyleProvider), 600);
        gtk.StyleContext.addProviderForDisplay(display, self.font_css.as(gtk.StyleProvider), 601);
        gtk.StyleContext.addProviderForDisplay(display, self.native_css.as(gtk.StyleProvider), 599);
        _ = gtk.Window.signals.close_request.connect(win, *Window, closing, self, .{});
        _ = object.Object.signals.notify.connect(win.as(object.Object), *Window, focusChanged, self, .{ .detail = "focus-widget" });
        _ = gtk.Button.signals.clicked.connect(retry_button, *Window, retryClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(save, *Window, applyClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(discard, *Window, discardClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(merge_button, *Window, mergeClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(saved_button, *Window, savedClicked, self, .{});
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Window, keyPressed, self, .{});
        win.as(gtk.Widget).addController(keys.as(gtk.EventController));
        const popup_keys = gtk.EventControllerKey.new();
        popup_keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(popup_keys, *Window, keyPressed, self, .{});
        popover.as(gtk.Widget).addController(popup_keys.as(gtk.EventController));
        const wheel_guard = gtk.EventControllerScroll.new(.{ .vertical = true });
        wheel_guard.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerScroll.signals.scroll.connect(wheel_guard, *Window, wheelScrolled, self, .{});
        win.as(gtk.Widget).addController(wheel_guard.as(gtk.EventController));
        // The scroll guard needs the pointer position; the opaque GdkEvent in
        // this binding does not expose it, so track motion separately.
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Window, pointerMoved, self, .{});
        win.as(gtk.Widget).addController(motion.as(gtk.EventController));
        _ = gtk.Widget.signals.realize.connect(win.as(gtk.Widget), *Window, realized, self, .{});
        try self.style(.{});
        self.connection(false, null);
        self.select(.{}, true);
        return self;
    }
    pub fn destroy(self: *Window) void {
        if (self.fixture_power) |view| view.destroy();
        if (self.navigation_reveal_id != 0) _ = glib.Source.remove(self.navigation_reveal_id);
        for (self.nav_scrolls, self.navigation_signals) |scroll, signal| {
            if (signal != 0) object.signalHandlerDisconnect(scroll.getVadjustment().as(object.Object), signal);
        }
        if (self.saved_dialog) |dialog| {
            dialog.as(gtk.Window).destroy();
            dialog.unref();
        }
        if (self.close_dialog) |dialog| {
            dialog.as(gtk.Window).destroy();
            dialog.unref();
        }
        if (self.defaults_dialog) |dialog| {
            dialog.as(gtk.Window).destroy();
            dialog.unref();
        }
        if (self.aqueous_view) |view| {
            view.rebuild_observer = null;
            self.aqueous_rebuilding = true;
            view.destroy();
        }
        if (self.accessibility_view) |view| {
            view.destroy();
            self.accessibility_view = null;
        }
        if (self.notification_filters) |view| view.destroy();
        if (self.scheduler_view) |view| view.destroy();
        self.scheduler_view = null;
        if (self.scheduler_service) |service| {
            service.stop();
            a.destroy(service);
        }
        self.scheduler_service = null;
        if (self.autostart_view) |view| view.destroy();
        self.autostart_view = null;
        if (self.autostart_service) |service| {
            service.stop();
            a.destroy(service);
        }
        self.autostart_service = null;
        if (self.accounts_view) |view| view.destroy();
        self.accounts_view = null;
        if (self.accounts_service) |service| {
            service.stop();
            a.destroy(service);
        }
        self.accounts_service = null;
        if (self.default_apps_view) |view| view.destroy();
        self.default_apps_view = null;
        if (self.plugins_view) |view| view.destroy();
        if (self.about_view) |view| view.destroy();
        for (self.live_pages) |page| if (page) |view| view.destroy();
        for (self.preference_pages) |page| if (page) |view| view.destroy();
        if (self.preferences_view) |view| view.destroy();
        if (self.assistant_view) |view| view.destroy();
        if (self.restore_id != 0) _ = glib.Source.remove(self.restore_id);
        if (self.restore_tick != 0) self.stack.as(gtk.Widget).removeTickCallback(self.restore_tick);
        if (self.resize_id != 0) _ = glib.Source.remove(self.resize_id);
        if (self.native) |surface| for ([_]c_ulong{ self.layout_id, self.capabilities_id }) |id| {
            if (id != 0) object.signalHandlerDisconnect(surface.as(object.Object), id);
        };
        const display = self.window.as(gtk.Widget).getDisplay();
        for ([_]*gtk.CssProvider{ self.css, self.native_css, self.font_css }) |provider| {
            gtk.StyleContext.removeProviderForDisplay(display, provider.as(gtk.StyleProvider));
            provider.unref();
        }
        self.window.destroy();
        self.window.unref();
        self.arena.deinit();
        self.results_arena.deinit();
        a.destroy(self);
    }
    fn title(_: *Window, route: nav.Route) [:0]const u8 {
        return @import("i18n").tr(route.title());
    }
    fn description(_: *Window, route: nav.Route) [:0]const u8 {
        return switch (route) {
            .overview => @import("i18n").dtr("pearl", "Your desktop settings, together."),
            .appearance => @import("i18n").dtr("pearl", "Make Pearl feel at home on your desktop."),
            .assistant => @import("i18n").dtr("pearl", "Optional local answers with your chosen search engines."),
            .network => @import("i18n").dtr("pearl", "Manage your connections and nearby networks."),
            .bluetooth => @import("i18n").dtr("pearl", "Connect and manage your wireless devices."),
            .kdeconnect => @import("i18n").dtr("pearl", "Pair phones and manage connected phones, messages and sharing."),
            .sound => @import("i18n").dtr("pearl", "Choose where sound plays and how you are heard."),
            .power => @import("i18n").dtr("pearl", "Balance performance, battery life, sleep and locking."),
            .bar => @import("i18n").dtr("pearl", "Arrange your desktop bar and dock."),
            .notifications => @import("i18n").dtr("pearl", "Manage interruptions and notification history."),
            .defaults => @import("i18n").dtr("pearl", "Choose the applications that open links and files."),
            .system => @import("i18n").dtr("pearl", "Manage system performance and CPU scheduling."),
            .accessibility => @import("i18n").dtr("pearl", "Configure color filters, keyboard, screen reader and speech accessibility."),
            .startup => @import("i18n").dtr("pearl", "Choose which applications start when you log in."),
            .users => @import("i18n").dtr("pearl", "Manage accounts and your profile."),
            .aqueous => @import("i18n").dtr("pearl", "Configure your compositor by section."),
            .plugins => @import("i18n").dtr("pearl", "Manage installed plugins, permissions and placement."),
            .advanced => @import("i18n").dtr("pearl", "Review the complete Pearl preferences document."),
            .about => @import("i18n").dtr("pearl", "Your distribution, hardware and shell versions."),
        };
    }
    fn icon(route: nav.Route) [:0]const u8 {
        return switch (route) {
            .overview => "pearl-view-grid-symbolic",
            .network => "pearl-network-wireless-symbolic",
            .bluetooth => "pearl-bluetooth-active-symbolic",
            .kdeconnect => "pearl-phone-symbolic",
            .sound => "pearl-audio-volume-high-symbolic",
            .power => "pearl-battery-symbolic",
            .appearance => "pearl-applications-graphics-symbolic",
            .assistant => "pearl-user-available-symbolic",
            .bar, .aqueous => "pearl-window-symbolic",
            .notifications => "pearl-notifications-symbolic",
            .startup, .defaults => "pearl-application-x-executable-symbolic",
            .users => "pearl-avatar-default-symbolic",
            .system, .advanced, .plugins => "pearl-emblem-system-symbolic",
            .accessibility => "pearl-screen-reader-symbolic",
            .about => "pearl-about-symbolic",
        };
    }
    fn sectionTitle(_: *Window, index: usize) [:0]const u8 {
        const en = [_][:0]const u8{ @import("i18n").mark("Window appearance"), @import("i18n").mark("Layouts"), @import("i18n").mark("Input"), @import("i18n").mark("Shortcuts"), @import("i18n").mark("Rules"), @import("i18n").mark("Displays"), @import("i18n").mark("Advanced") };
        return @import("i18n").tr(en[index]);
    }
    fn sectionDescription(index: usize) [:0]const u8 {
        const en = [_][:0]const u8{ @import("i18n").mark("Window borders, effects and desktop details."), @import("i18n").mark("Arrange windows and shape your workspace."), @import("i18n").mark("Make your keyboard and pointer feel right."), @import("i18n").mark("Find actions and customize their shortcuts."), @import("i18n").mark("Choose how matching windows behave."), @import("i18n").mark("Make your screens match your workspace."), @import("i18n").mark("Configuration status, sources and recovery.") };
        return @import("i18n").tr(en[index]);
    }
    fn entryTitle(self: *Window, target: nav.Target) [:0]const u8 {
        if (target.section) |section| return self.sectionTitle(nav.aqueousSectionIndex(section) catch unreachable);
        return self.title(target.page);
    }
    fn entryDescription(self: *Window, target: nav.Target) [:0]const u8 {
        if (target.section) |section| return sectionDescription(nav.aqueousSectionIndex(section) catch unreachable);
        return self.description(target.page);
    }
    fn entryIcon(target: nav.Target) [:0]const u8 {
        if (target.section) |section| {
            if (std.mem.eql(u8, section, "displays")) return "pearl-display-brightness-symbolic";
            if (std.mem.eql(u8, section, "input")) return "pearl-keyboard-symbolic";
            if (std.mem.eql(u8, section, "keybinds")) return "pearl-shortcuts-symbolic";
            if (std.mem.eql(u8, section, "layouts")) return "pearl-window-symbolic";
            if (std.mem.eql(u8, section, "rules")) return "pearl-view-grid-symbolic";
            return "pearl-applications-graphics-symbolic";
        }
        return icon(target.page);
    }
    fn navigationLink(self: *Window, box: *gtk.Box, index: usize, target: nav.Target) void {
        const button = gtk.ToggleButton.new();
        button.as(gtk.Widget).setSizeRequest(-1, 44);
        button.as(gtk.Widget).addCssClass("settings-nav-item");
        const row = w.row(10);
        const title_ = self.entryTitle(target);
        row.append(w.icon(entryIcon(target)).as(gtk.Widget));
        w.name(button.as(gtk.Widget), title_);
        row.append(w.label(title_, null).as(gtk.Widget));
        button.as(gtk.Button).setChild(row.as(gtk.Widget));
        self.links[index] = .{ .owner = self, .target = target, .button = button };
        _ = gtk.Button.signals.clicked.connect(button.as(gtk.Button), *Link, navigated, &self.links[index], .{});
        box.append(button.as(gtk.Widget));
    }
    fn navigation(self: *Window, index: usize) *gtk.Box {
        const box = w.column(2);
        box.as(gtk.Widget).addCssClass("settings-nav");
        box.as(gtk.Widget).setVexpand(1);
        w.name(box.as(gtk.Widget), @import("i18n").dtr("pearl", "Settings sections"));
        const search = gtk.SearchEntry.new();
        search.setSearchDelay(0);
        search.setPlaceholderText(@import("i18n").dtr("pearl", "Search settings"));
        w.name(search.as(gtk.Widget), @import("i18n").dtr("pearl", "Search settings"));
        search.as(gtk.Widget).addCssClass("settings-nav-search");
        self.search_entries[index] = search;
        self.search_links[index] = .{ .owner = self, .index = index };
        _ = gtk.Editable.signals.changed.connect(search.as(gtk.Editable), *SearchLink, searchChanged, &self.search_links[index], .{});
        _ = gtk.SearchEntry.signals.activate.connect(search, *SearchLink, searchActivated, &self.search_links[index], .{});
        box.append(search.as(gtk.Widget));
        const list = w.column(2);
        // Results live inside the scroll's list, not as a sibling of the scroll:
        // showing/hiding them must change scroll content, never the viewport
        // size, which would resize the surface and crash the Vulkan renderer.
        const results = w.column(2);
        results.as(gtk.Widget).addCssClass("settings-search-results");
        results.as(gtk.Widget).setVisible(0);
        self.results_box[index] = results;
        list.append(results.as(gtk.Widget));
        var previous: ?nav.Group = null;
        for (nav.entries, 0..) |entry, i| {
            if (previous == null or previous.? != entry.group) {
                const label = w.label(@import("i18n").tr(nav.groupTitle(entry.group)), "settings-group");
                self.group_labels[index][@backingInt(entry.group)] = label;
                list.append(label.as(gtk.Widget));
            }
            previous = entry.group;
            self.navigationLink(list, index * navigation_count + i, entry.target);
        }
        const empty = w.label(@import("i18n").dtr("pearl", "No matching settings"), "pearl-secondary");
        empty.as(gtk.Widget).setVisible(0);
        self.no_results[index] = empty;
        list.append(empty.as(gtk.Widget));
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        // The list keeps a right gutter so the overlay bar sits beside the rows.
        list.as(gtk.Widget).addCssClass("settings-nav-list");
        scroll.setPropagateNaturalHeight(0);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setChild(list.as(gtk.Widget));
        self.nav_scrolls[index] = scroll;
        box.append(scroll.as(gtk.Widget));
        return box;
    }
    fn brandRow() *gtk.Box {
        const brand = w.row(10);
        brand.as(gtk.Widget).setValign(.center);
        const pearl = w.label(@import("i18n").dtr("pearl", "●"), "settings-pearl");
        pearl.as(gtk.Widget).setHexpand(0);
        // 20 px, the width of the navigation icons below.
        pearl.setXalign(0.5);
        pearl.as(gtk.Widget).setSizeRequest(20, -1);
        brand.append(pearl.as(gtk.Widget));
        const brand_name = w.label(@import("i18n").dtr("pearl", "Pearl Settings"), "settings-brand");
        brand_name.as(gtk.Widget).setHexpand(0);
        brand_name.setWrap(0);
        brand_name.setEllipsize(.end);
        brand_name.setMaxWidthChars(18);
        brand.append(brand_name.as(gtk.Widget));
        return brand;
    }
    /// The shortcut row lives outside the navigation box so it stays pinned to
    /// the sidebar bottom instead of riding along with the scrolling list.
    fn navigationShell(self: *Window, index: usize) *gtk.Box {
        const shell = w.column(0);
        shell.as(gtk.Widget).setVexpand(1);
        shell.append(self.navigation(index).as(gtk.Widget));
        shell.append(self.shortcuts(index).as(gtk.Widget));
        return shell;
    }
    /// Project links plus the About destination, pinned under the scrolling
    /// navigation in both the sidebar and the narrow sections popover.
    fn shortcuts(self: *Window, index: usize) *gtk.Box {
        const row = w.row(18);
        row.as(gtk.Widget).addCssClass("settings-links");
        row.as(gtk.Widget).setHalign(.center);
        row.as(gtk.Widget).setHexpand(0);
        const about = @import("about_view.zig");
        for ([_]struct { symbol: [:0]const u8, tip: [:0]const u8, url: ?[:0]const u8, target: ?nav.Target }{
            .{ .symbol = "pearl-link-repository-symbolic", .tip = @import("i18n").dtr("pearl", "GitHub"), .url = about.links.repository, .target = null },
            .{ .symbol = "pearl-link-chat-symbolic", .tip = @import("i18n").dtr("pearl", "Community chat"), .url = about.links.chat, .target = null },
            .{ .symbol = "pearl-link-heart-symbolic", .tip = @import("i18n").dtr("pearl", "Support on Patreon"), .url = about.links.donate, .target = null },
            .{ .symbol = "pearl-about-symbolic", .tip = @import("i18n").dtr("pearl", "About this system"), .url = null, .target = .{ .page = .about } },
        }, 0..) |entry, i| {
            const button = w.iconButton(entry.symbol, entry.tip);
            button.as(gtk.Widget).addCssClass("settings-link-item");
            const shortcut = self.arena.allocator().create(Shortcut) catch unreachable;
            shortcut.* = .{ .owner = self, .url = entry.url, .target = entry.target };
            _ = gtk.Button.signals.clicked.connect(button, *Shortcut, shortcutClicked, shortcut, .{});
            self.shortcut_buttons[index][i] = button;
            row.append(button.as(gtk.Widget));
        }
        return row;
    }
    fn shortcutClicked(_: *gtk.Button, shortcut: *Shortcut) callconv(.c) void {
        if (shortcut.url) |url| {
            _ = gio.AppInfo.launchDefaultForUri(url, null, null);
            return;
        }
        if (shortcut.target) |target| shortcut.owner.requestSelect(target, true);
    }
    fn searchChanged(_: *gtk.Editable, link: *SearchLink) callconv(.c) void {
        const self = link.owner;
        if (self.nav_search_filling) return;
        const text = std.mem.span(self.search_entries[link.index].as(gtk.Editable).getText());
        const len = @min(text.len, self.nav_search.len - 1);
        @memcpy(self.nav_search[0..len], text[0..len]);
        self.nav_search[len] = 0;
        // Both navigation copies share one query; keep the other entry in sync.
        self.nav_search_filling = true;
        self.search_entries[1 - link.index].as(gtk.Editable).setText(self.nav_search[0..len :0]);
        self.nav_search_filling = false;
        self.applySearchFilter();
    }
    fn clearSearch(self: *Window) void {
        self.nav_search[0] = 0;
        self.nav_search_filling = true;
        for (self.search_entries) |entry| entry.as(gtk.Editable).setText("");
        self.nav_search_filling = false;
        self.applySearchFilter();
    }
    fn searchActivated(_: *gtk.SearchEntry, link: *SearchLink) callconv(.c) void {
        const self = link.owner;
        if (self.search_hit_count > 0) {
            self.activateHit(self.search_hits[0]);
            return;
        }
        for (self.links[link.index * navigation_count ..][0..navigation_count]) |*item| {
            if (item.button.as(gtk.Widget).getVisible() != 0) {
                self.requestSelect(item.target, false);
                return;
            }
        }
    }
    fn resultClicked(_: *gtk.Button, link: *ResultLink) callconv(.c) void {
        const self = link.owner;
        if (link.hit < self.search_hit_count) self.activateHit(self.search_hits[link.hit]);
    }
    fn stagePendingReveal(self: *Window, id: []const u8) void {
        @memset(&self.pending_pearl_reveal, 0);
        const len = @min(id.len, self.pending_pearl_reveal.len - 1);
        @memcpy(self.pending_pearl_reveal[0..len], id[0..len]);
        self.pearl_reveal_tries = 0;
    }
    fn activateHit(self: *Window, hit: search_index.Hit) void {
        if (hit.kind == .aqueous) {
            if (hit.route == .accessibility) self.stagePendingReveal(hit.id);
            if (self.aqueous_view) |view| view.stageReveal(hit.id);
            self.requestSelect(.{ .page = hit.route, .section = hit.section }, false);
        } else {
            if (hit.route == .accessibility) if (self.aqueous_view) |view| @memset(&view.issue_focus, 0);
            self.stagePendingReveal(hit.id);
            self.requestSelect(.{ .page = hit.route }, false);
        }
    }
    /// Expand any collapsed ancestors and focus a resolved Pearl control.
    fn revealWidget(widget: *gtk.Widget) bool {
        var parent = widget.getParent();
        while (parent) |wgt| : (parent = wgt.getParent()) {
            if (object.ext.cast(gtk.Expander, wgt)) |expander| expander.setExpanded(1);
        }
        return widget.grabFocus() != 0;
    }
    fn aqueousWidget(self: *Window, id: []const u8) ?*gtk.Widget {
        const view = self.aqueous_view orelse return null;
        for (view.editors.items) |editor| {
            const field_id = @import("../config/aqueous_model.zig").str(@import("../config/aqueous_model.zig").get(editor.field, "id"));
            if (std.mem.eql(u8, field_id, id)) return editor.widget;
        }
        for (view.layout.controls.items) |control| if (std.mem.eql(u8, control.id, id)) return control.widget;
        return null;
    }
    fn revealAccessibilityFallback(self: *Window, view: *@import("accessibility_view.zig").View, id: []const u8) bool {
        view.revealed = null;
        view.reveal(id);
        const target = view.revealed orelse return false;
        if (self.window.getFocus()) |focus| {
            if (focus == target or focus.isAncestor(target) != 0) return true;
        }
        return revealWidget(target);
    }
    /// Resolve a Pearl manifest id against the current page's live controls.
    /// Returns false when unresolved so navigation falls back to the heading.
    fn revealPearl(self: *Window, id: []const u8) bool {
        switch (self.target.page) {
            .bar => {
                const pp = self.preference_pages[0] orelse return false;
                for (pp.fields) |field| if (std.mem.eql(u8, field.spec.path, id)) return revealWidget(field.widget);
                if (pp.presets) |picker| {
                    if (std.mem.eql(u8, id, "bar.presets") and picker.tiles.len > 0) return revealWidget(picker.tiles[0].button.as(gtk.Widget));
                    for (picker.controls.items) |control| if (std.mem.eql(u8, control.id, id)) return revealWidget(control.widget);
                }
                if (pp.bar) |bar| {
                    for (bar.controls.items) |control| if (std.mem.eql(u8, control.id, id)) return revealWidget(control.widget);
                    for (bar.menu_controls.items) |control| if (std.mem.eql(u8, control.id, id)) return revealWidget(control.widget);
                }
                if (pp.launchers) |launchers| {
                    if (std.mem.eql(u8, id, "launchers")) {
                        launchers.expander.setExpanded(1);
                        return launchers.expander.as(gtk.Widget).grabFocus() != 0;
                    }
                    for (launchers.controls.items) |control| if (std.mem.eql(u8, control.id, id)) return revealWidget(control.widget);
                }
            },
            .advanced => {
                if (std.mem.eql(u8, id, "raw")) if (self.preferences_view) |view| return revealWidget(view.raw_view.as(gtk.Widget));
            },
            .appearance => {
                const view = self.preferences_view orelse return false;
                if (std.mem.eql(u8, id, "background.provider")) return revealWidget(view.background_provider.as(gtk.Widget));
                if (std.mem.eql(u8, id, "background.status")) return revealWidget(view.background_status.as(gtk.Widget));
                if (std.mem.eql(u8, id, "background.retry")) return revealWidget(view.background_retry.as(gtk.Widget));
            },
            .accessibility => {
                const view = self.accessibility_view orelse return false;
                if (std.mem.startsWith(u8, id, "osk.")) {
                    const preferences = self.preferences_view orelse return false;
                    const widget: ?*gtk.Widget = if (std.mem.eql(u8, id, "osk.enabled"))
                        preferences.osk_enabled.as(gtk.Widget)
                    else if (std.mem.eql(u8, id, "osk.auto_show"))
                        preferences.osk_auto_show.as(gtk.Widget)
                    else if (std.mem.eql(u8, id, "osk.size"))
                        preferences.osk_size.as(gtk.Widget)
                    else if (std.mem.eql(u8, id, "osk.number_row"))
                        preferences.osk_number_row.as(gtk.Widget)
                    else if (std.mem.eql(u8, id, "osk.follow_layout"))
                        preferences.osk_follow_layout.as(gtk.Widget)
                    else
                        null;
                    if (widget) |target| return revealWidget(target);
                }
                for (view.speech_controls) |binding| if (std.mem.eql(u8, binding.id, id)) return revealWidget(binding.widget);
                if (self.aqueousWidget(id)) |widget| return revealWidget(widget);
                if (std.mem.startsWith(u8, id, "screen_reader.")) {
                    for (view.screen_reader_controls) |binding| if (std.mem.eql(u8, binding.id, id)) {
                        if (revealWidget(binding.widget)) return true;
                        return self.revealAccessibilityFallback(view, "screen_reader");
                    };
                }
                if (std.mem.startsWith(u8, id, "colorblind.")) return self.revealAccessibilityFallback(view, "colorblind");
                if (std.mem.eql(u8, id, "osk") or std.mem.startsWith(u8, id, "osk") or
                    std.mem.eql(u8, id, "screen_reader") or std.mem.eql(u8, id, "screen-reader") or std.mem.startsWith(u8, id, "accessibility.screen_reader") or
                    std.mem.eql(u8, id, "colorblind") or std.mem.startsWith(u8, id, "accessibility.color") or
                    std.mem.eql(u8, id, "speech") or std.mem.startsWith(u8, id, "speech.")) return self.revealAccessibilityFallback(view, id);
                return false;
            },
            .defaults => {
                const view = self.default_apps_view orelse return false;
                const prefix = "defaults.";
                if (!std.mem.startsWith(u8, id, prefix)) return false;
                const category = id[prefix.len..];
                for (view.rows) |*row| if (std.mem.eql(u8, @tagName(row.spec.category), category)) return revealWidget(row.dropdown.as(gtk.Widget));
            },
            .users => {
                const view = self.accounts_view orelse return false;
                const widget: ?*gtk.Widget = if (std.mem.eql(u8, id, "users.name"))
                    (if (view.name_entry) |entry| entry.as(gtk.Widget) else null)
                else if (std.mem.eql(u8, id, "users.name.save"))
                    (if (view.name_save) |button| button.as(gtk.Widget) else null)
                else if (std.mem.eql(u8, id, "users.avatar"))
                    (if (view.avatar_button) |button| button.as(gtk.Widget) else null)
                else if (std.mem.eql(u8, id, "users.password"))
                    (if (view.password_button) |button| button.as(gtk.Widget) else null)
                else if (std.mem.eql(u8, id, "users.add"))
                    (if (view.add_button) |button| button.as(gtk.Widget) else null)
                else if (std.mem.eql(u8, id, "users.retry"))
                    (if (view.retry_button) |button| button.as(gtk.Widget) else null)
                else if (std.mem.eql(u8, id, "users.enable"))
                    (if (view.enable_button) |button| button.as(gtk.Widget) else null)
                else
                    null;
                if (widget) |target| return revealWidget(target);
            },
            else => {},
        }
        return false;
    }
    fn entryMatches(self: *Window, entry: nav.Entry, needle_lower: []const u8) bool {
        return nav.containsIgnoreCase(self.entryTitle(entry.target), needle_lower) or
            nav.containsIgnoreCase(self.entryDescription(entry.target), needle_lower) or
            nav.containsIgnoreCase(entry.keywords, needle_lower);
    }
    fn applySearchFilter(self: *Window) void {
        var buffer: [128]u8 = undefined;
        const raw = std.mem.sliceTo(&self.nav_search, 0);
        const len = @min(raw.len, buffer.len);
        for (raw[0..len], 0..) |c, i| buffer[i] = std.ascii.toLower(c);
        const needle = buffer[0..len];
        var matched: usize = 0;
        var groups: [std.enums.values(nav.Group).len]bool = @splat(false);
        for (nav.entries, 0..) |entry, i| {
            const visible = needle.len == 0 or self.entryMatches(entry, needle);
            if (visible) {
                matched += 1;
                groups[@backingInt(entry.group)] = true;
            }
            for ([_]usize{ 0, 1 }) |copy| self.links[copy * navigation_count + i].button.as(gtk.Widget).setVisible(@intFromBool(visible));
        }
        // Field-level results: Aqueous schema fields plus the Pearl manifest.
        // Drop the previous rows before invalidating the arena that backs them.
        for ([_]usize{ 0, 1 }) |copy| {
            const box = self.results_box[copy];
            while (box.as(gtk.Widget).getFirstChild()) |child| box.remove(child);
        }
        _ = self.results_arena.reset(.retain_capacity);
        const alloc = self.results_arena.allocator();
        var hits: std.ArrayList(search_index.Hit) = .empty;
        if (needle.len > 0) {
            search_index.collectAqueous(alloc, self.aqueous.value(), needle, &hits) catch {};
            search_index.collectPearl(alloc, needle, &hits) catch {};
        }
        self.search_hit_count = @min(hits.items.len, max_search_hits);
        for (hits.items[0..self.search_hit_count], 0..) |hit, i| self.search_hits[i] = hit;
        for ([_]usize{ 0, 1 }) |copy| {
            const box = self.results_box[copy];
            for (self.search_hits[0..self.search_hit_count], 0..) |hit, i| {
                const button = gtk.Button.new();
                button.as(gtk.Widget).addCssClass("settings-search-result");
                const col = w.column(1);
                const title_label = w.label(hit.label, "settings-row-title");
                title_label.as(gtk.Widget).setHalign(.start);
                title_label.setWrap(1);
                col.append(title_label.as(gtk.Widget));
                const crumb = w.label(hit.breadcrumb, "pearl-secondary");
                crumb.as(gtk.Widget).setHalign(.start);
                col.append(crumb.as(gtk.Widget));
                button.as(gtk.Button).setChild(col.as(gtk.Widget));
                w.name(button.as(gtk.Widget), hit.label);
                self.result_links[copy][i] = .{ .owner = self, .copy = copy, .hit = i };
                _ = gtk.Button.signals.clicked.connect(button.as(gtk.Button), *ResultLink, resultClicked, &self.result_links[copy][i], .{});
                box.append(button.as(gtk.Widget));
                self.result_buttons[copy][i] = button;
            }
            box.as(gtk.Widget).setVisible(@intFromBool(self.search_hit_count > 0));
            for (std.enums.values(nav.Group)) |group| self.group_labels[copy][@backingInt(group)].as(gtk.Widget).setVisible(@intFromBool(groups[@backingInt(group)]));
            self.no_results[copy].as(gtk.Widget).setVisible(@intFromBool(needle.len > 0 and matched == 0 and self.search_hit_count == 0));
        }
    }
    fn updateNavigation(self: *Window) void {
        const changing = self.changing;
        self.changing = true;
        defer self.changing = changing;
        for (&self.links) |*link| {
            const selected = link.target.page == self.target.page and
                std.mem.eql(u8, link.target.section orelse "", self.target.section orelse "");
            link.button.setActive(@intFromBool(selected));
        }
    }
    fn selectedNavigation(self: *Window) *gtk.Widget {
        const index = nav.entryIndex(self.target) orelse 0;
        return self.links[index].button.as(gtk.Widget);
    }
    fn navigationAllocated(_: *gtk.Adjustment, self: *Window) callconv(.c) void {
        // Adjustment ranges change during layout, before rows have their final
        // allocations. Reveal the selected destination after that layout ends.
        if (self.navigation_reveal_id == 0) self.navigation_reveal_id = glib.idleAdd(navigationReady, self);
    }
    fn navigationReady(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(context.?));
        self.navigation_reveal_id = 0;
        self.revealNavigation();
        return 0;
    }
    fn revealNavigation(self: *Window) void {
        const scroll = self.nav_scrolls[if (self.narrow) @as(usize, 1) else 0];
        const index = (if (self.narrow) navigation_count else @as(usize, 0)) + (nav.entryIndex(self.target) orelse 0);
        const button = self.links[index].button.as(gtk.Widget);
        var rect: @import("graphene1").Rect = undefined;
        // Rows keep their place in the viewport until the next layout, so
        // measure in the list: two reveals in one frame must not add up.
        if (button.computeBounds(button.getParent() orelse return, &rect) == 0) return;
        const top = rect.f_origin.f_y;
        scroll.getVadjustment().clampPage(top, top + rect.f_size.f_height);
    }
    fn compose(self: *Window, route: nav.Route, body: *gtk.Box) void {
        if (route == .overview) {
            var group_card: ?*gtk.FlowBox = null;
            var group: ?nav.Group = null;
            for (nav.entries) |entry| {
                if (entry.target.page == .overview) continue;
                if (group != entry.group) {
                    group = entry.group;
                    body.append(w.label(@import("i18n").tr(nav.groupTitle(entry.group)), "settings-group-heading").as(gtk.Widget));
                    group_card = w.flow(2);
                    group_card.?.setColumnSpacing(0);
                    group_card.?.setRowSpacing(0);
                    group_card.?.as(gtk.Widget).setOverflow(.hidden);
                    group_card.?.as(gtk.Widget).addCssClass("settings-card");
                    group_card.?.as(gtk.Widget).addCssClass("settings-overview-group");
                    body.append(group_card.?.as(gtk.Widget));
                }
                // A plain button: a row only navigates, so it must not keep a checked state.
                const button = gtk.Button.new();
                button.as(gtk.Widget).addCssClass("settings-category");
                button.as(gtk.Widget).addCssClass("flat");
                const row = w.row(16);
                row.append(w.icon(entryIcon(entry.target)).as(gtk.Widget));
                const texts = w.column(2);
                texts.as(gtk.Widget).setHexpand(1);
                texts.append(w.label(self.entryTitle(entry.target), "settings-row-title").as(gtk.Widget));
                const detail = w.label(self.entryDescription(entry.target), "pearl-secondary");
                detail.setMaxWidthChars(32);
                texts.append(detail.as(gtk.Widget));
                row.append(texts.as(gtk.Widget));
                const chevron = gtk.Image.newFromIconName("pan-end-symbolic");
                chevron.as(gtk.Widget).addCssClass("settings-chevron");
                row.append(chevron.as(gtk.Widget));
                button.setChild(row.as(gtk.Widget));
                const link = self.arena.allocator().create(CategoryLink) catch unreachable;
                link.* = .{ .owner = self, .target = entry.target, .button = button };
                _ = gtk.Button.signals.clicked.connect(button, *CategoryLink, categoryChosen, link, .{});
                group_card.?.insert(button.as(gtk.Widget), -1);
            }
            return;
        }
        if (@import("build_options").test_hooks and self.fixture) {
            self.sample(route, body);
            return;
        }
        const card_ = self.card(body);
        card_.append(w.icon(icon(route)).as(gtk.Widget));
        card_.append(w.label(@import("i18n").dtr("pearl", "Waiting for settings"), "settings-row-title").as(gtk.Widget));
        card_.append(w.label(@import("i18n").dtr("pearl", "This page needs a compatible Pearl session. Your settings will appear here when they are available."), "pearl-secondary").as(gtk.Widget));
    }
    fn card(_: *Window, parent: *gtk.Box) *gtk.Box {
        const card_ = w.column(0);
        card_.as(gtk.Widget).addCssClass("settings-card");
        parent.append(card_.as(gtk.Widget));
        return card_;
    }
    fn sampleRow(_: *Window, card_: *gtk.Box, title_: [:0]const u8, detail: ?[:0]const u8, trailing: *gtk.Widget) void {
        const flow = gtk.FlowBox.new();
        flow.setSelectionMode(.none);
        flow.setHomogeneous(0);
        flow.setMinChildrenPerLine(1);
        flow.setMaxChildrenPerLine(2);
        flow.setColumnSpacing(16);
        flow.setRowSpacing(8);
        flow.as(gtk.Widget).addCssClass("settings-form-row");
        const text = w.column(4);
        text.as(gtk.Widget).setHexpand(1);
        text.append(w.label(title_, "settings-row-title").as(gtk.Widget));
        if (detail) |d| text.append(w.label(d, "pearl-secondary").as(gtk.Widget));
        flow.insert(text.as(gtk.Widget), -1);
        trailing.setHalign(.end);
        trailing.setValign(.center);
        flow.insert(trailing, -1);
        card_.append(flow.as(gtk.Widget));
    }
    fn value(text: [:0]const u8) *gtk.Widget {
        const button = w.wrappingButton(text);
        button.as(gtk.Widget).addCssClass("settings-value");
        return button.as(gtk.Widget);
    }
    fn sample(self: *Window, route: nav.Route, body: *gtk.Box) void {
        switch (route) {
            .appearance => {
                const card_ = self.card(body);
                self.sampleRow(card_, "Theme", @import("i18n").dtr("pearl", "Choose how Pearl is styled"), value("Material · static"));
                self.sampleRow(card_, "Color variant", null, value("Dark"));
                const colors = w.row(8);
                for ([_][:0]const u8{ "lavender", "blue", "green", "pink" }) |name| {
                    const b = gtk.Button.new();
                    b.as(gtk.Widget).addCssClass("settings-swatch");
                    b.as(gtk.Widget).addCssClass(name);
                    w.name(b.as(gtk.Widget), name);
                    colors.append(b.as(gtk.Widget));
                }
                self.sampleRow(card_, "Accent color", @import("i18n").dtr("pearl", "Used for selected controls and highlights"), colors.as(gtk.Widget));
                const wall = self.card(body);
                const preview = w.column(0);
                preview.as(gtk.Widget).addCssClass("settings-wallpaper");
                preview.as(gtk.Widget).setSizeRequest(-1, 100);
                wall.append(preview.as(gtk.Widget));
                self.sampleRow(wall, "Wallpaper", @import("i18n").dtr("pearl", "Lavender gradient"), value("Choose image…"));
                const fonts = self.card(body);
                self.sampleRow(fonts, "Font size", @import("i18n").dtr("pearl", "Pearl interface text"), value("14 px"));
                self.sampleRow(fonts, "Density", @import("i18n").dtr("pearl", "Spacing between controls"), value("Normal"));
                self.sampleRow(fonts, "Reduced motion", @import("i18n").dtr("pearl", "Keep transitions quiet"), gtk.Switch.new().as(gtk.Widget));
            },
            .sound => {
                const output = self.card(body);
                self.sampleRow(output, "Output", @import("i18n").dtr("pearl", "Built-in speakers · Default device"), value("Choose output"));
                self.sampleRow(output, "Output volume", null, value("68%"));
                const slider = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
                slider.as(gtk.Range).setValue(68);
                slider.setDrawValue(0);
                output.append(slider.as(gtk.Widget));
                const input = self.card(body);
                self.sampleRow(input, "Input", @import("i18n").dtr("pearl", "Built-in microphone · Default device"), value("Choose input"));
                self.sampleRow(input, "Input volume", null, value("52%"));
                const apps = self.card(body);
                self.sampleRow(apps, "Application sound", @import("i18n").dtr("pearl", "Firefox"), value("80%"));
                self.sampleRow(apps, "Music", @import("i18n").dtr("pearl", "Playing audio"), value("64%"));
            },
            .network => {
                self.sampleRow(self.card(body), "Internet available", @import("i18n").dtr("pearl", "Your device has internet access."), value("Connected"));
                const radio = gtk.Switch.new();
                radio.setActive(1);
                self.sampleRow(self.card(body), "Wi-Fi", @import("i18n").dtr("pearl", "On · Wireless connections"), radio.as(gtk.Widget));
                self.sampleRow(self.card(body), "Home network", @import("i18n").dtr("pearl", "Connected · Strong signal"), value("Disconnect"));
                const nearby = self.card(body);
                self.sampleRow(nearby, "Nearby networks", @import("i18n").dtr("pearl", "Choose a network to connect"), value("Refresh"));
                self.sampleRow(nearby, "Studio", @import("i18n").dtr("pearl", "Secured · Strong signal"), value("Connect"));
                self.sampleRow(nearby, "Guest", @import("i18n").dtr("pearl", "Open network · Good signal"), value("Connect"));
                self.sampleRow(self.card(body), "Ethernet", @import("i18n").dtr("pearl", "Disconnected · enp3s0"), value("Set up…"));
                self.sampleRow(self.card(body), "Saved networks", @import("i18n").dtr("pearl", "View saved connections"), value("View"));
                self.sampleRow(self.card(body), "Advanced network settings", @import("i18n").dtr("pearl", "VPN, hidden networks, IP & DNS"), value("Network editor…"));
            },
            .kdeconnect => {
                self.sampleRow(self.card(body), "Phone Connection", @import("i18n").dtr("pearl", "Phone and device integration"), gtk.Switch.new().as(gtk.Widget));
            },
            .bluetooth => {
                self.sampleRow(self.card(body), "Bluetooth", @import("i18n").dtr("pearl", "Built-in adapter · Available"), gtk.Switch.new().as(gtk.Widget));
                const devices = self.card(body);
                self.sampleRow(devices, "Studio headphones", @import("i18n").dtr("pearl", "Connected · Trusted"), value("Disconnect"));
                self.sampleRow(devices, "Wireless keyboard", @import("i18n").dtr("pearl", "Paired · Not connected"), value("Connect"));
                self.sampleRow(self.card(body), "Find nearby devices", @import("i18n").dtr("pearl", "Discovery starts when you choose Find devices."), value("Find devices"));
            },
            .power => {
                if (self.fixture) {
                    const view = @import("power_view.zig").View.create(body, self.window, self.editor) catch return;
                    self.fixture_power = view;
                    const ui = @import("live_protocol.zig");
                    const alloc = self.arena.allocator();
                    const controls = [_]ui.Control{
                        ui.button(alloc, "lock", "Lock", .@"lifecycle.action", .{ .action = "lock" }, true) catch return,
                        ui.button(alloc, "suspend", "Suspend", .@"lifecycle.action", .{ .action = "suspend" }, true) catch return,
                    };
                    view.update(.{ .available = true, .battery_present = true, .percentage = 73, .state = 2, .estimate = 14400, .health = 92, .history = &.{ .{ .seconds = 0, .percent = 100 }, .{ .seconds = 60, .percent = 90 }, .{ .seconds = 120, .percent = 73 } }, .on_battery = true, .profile = "balanced", .profiles = .{ true, true, true }, .brightness = 63, .brightness_available = true, .display_power_available = true, .idle_available = true, .config = .{ .battery = .{ .lock_seconds = 120, .screen_off_seconds = 300, .suspend_seconds = 900, .dim = true }, .automatic_saver = 20 } }, &.{.{ .id = "session", .title = "Session actions", .controls = &controls }});
                    return;
                }
                self.sampleRow(self.card(body), "Battery", @import("i18n").dtr("pearl", "Charging · About 35 minutes until full"), value("82%"));
                self.sampleRow(self.card(body), "Power mode", @import("i18n").dtr("pearl", "Balance performance and energy use"), value("Balanced"));
                self.sampleRow(self.card(body), "Brightness", @import("i18n").dtr("pearl", "Built-in display"), value("72%"));
                self.sampleRow(self.card(body), "Session & lock", @import("i18n").dtr("pearl", "Automatic locking and sleep"), value("Open settings"));
            },
            .users => {
                const me = self.card(body);
                self.sampleRow(me, "Zoey Rivera", @import("i18n").dtr("pearl", "@zoey · Administrator · Logged in"), value("Profile picture"));
                const account = self.card(body);
                self.sampleRow(account, @import("i18n").dtr("pearl", "Full name"), null, value("Zoey Rivera"));
                self.sampleRow(account, @import("i18n").dtr("pearl", "Profile picture"), null, value("Change…"));
                self.sampleRow(account, @import("i18n").dtr("pearl", "Password"), null, value("Change…"));
                const others = self.card(body);
                self.sampleRow(others, "Mika Tanaka", @import("i18n").dtr("pearl", "@mika · Standard"), value("Manage"));
                self.sampleRow(others, "Sam Okafor", @import("i18n").dtr("pearl", "@sam · Administrator · Logged in"), value("Manage"));
                self.sampleRow(others, @import("i18n").dtr("pearl", "Add an account"), null, value("Add user…"));
            },
            .accessibility => {
                const color = self.card(body);
                self.sampleRow(color, "Colorblind filter", @import("i18n").dtr("pearl", "Aqueous display color filtering"), value("Off"));
                const osk = self.card(body);
                self.sampleRow(osk, "On-screen keyboard", @import("i18n").dtr("pearl", "Pearl shell keyboard preferences"), gtk.Switch.new().as(gtk.Widget));
                const reader = self.card(body);
                self.sampleRow(reader, "Screen reader", @import("i18n").dtr("pearl", "Aqueous policy and live Orca owner status"), value("Orca running"));
                const speech = self.card(body);
                self.sampleRow(speech, "Speech", @import("i18n").dtr("pearl", "Speech Dispatcher defaults"), value("Speech Dispatcher"));
            },
            .about => {
                const header = self.card(body);
                header.append(w.label(@import("i18n").dtr("pearl", "Example Linux"), "pearl-title").as(gtk.Widget));
                const facts = self.card(body);
                self.sampleRow(facts, @import("i18n").dtr("pearl", "Kernel"), null, value("6.12.0-example"));
                self.sampleRow(facts, @import("i18n").dtr("pearl", "Processor"), null, value("Example CPU 8-Core · 16 threads"));
                self.sampleRow(facts, @import("i18n").dtr("pearl", "Memory"), null, value("15.6 GiB"));
                self.sampleRow(facts, @import("i18n").dtr("pearl", "Graphics driver"), null, value("Mesa 25.0.7"));
                self.sampleRow(facts, @import("i18n").dtr("pearl", "Pearl shell"), null, value(@import("../version.zig").string));
                self.sampleRow(facts, @import("i18n").dtr("pearl", "Aqueous compositor"), null, value("1.2.1"));
            },
            else => {
                const card_ = self.card(body);
                card_.append(w.label(self.title(route), "settings-row-title").as(gtk.Widget));
                card_.append(w.label(@import("i18n").dtr("pearl", "Page composition preview"), "pearl-secondary").as(gtk.Widget));
            },
        }
    }
    pub fn requestSelect(self: *Window, requested_in: nav.Target, external: bool) void {
        const requested = nav.normalize(requested_in);
        requested.validate() catch return;
        const target: nav.Target = .{ .page = requested.page, .section = if (requested.section) |section| nav.aqueous_sections[nav.aqueousSectionIndex(section) catch return] else if (requested.page == .aqueous) nav.aqueous_sections[if (external) 0 else self.aqueous_section] else null };
        if (!self.fixture and (self.target.page == .aqueous or self.target.page == .accessibility) and self.aqueous.online and !self.aqueous.recovery and (self.aqueous.dirty or self.aqueous.sending != null)) {
            self.pending_aqueous_selection = .{ .target = target, .external = external };
            self.aqueous.flush();
            return;
        }
        self.pending_aqueous_selection = null;
        if (self.fixture) self.select(target, external) else self.editor.navigate(target, external);
    }
    pub fn select(self: *Window, target: nav.Target, external: bool) void {
        target.validate() catch return;
        if (self.target.page == .accessibility and target.page != .accessibility) {
            if (self.aqueous_accessibility_page_index) |index| {
                if (self.aqueous_view) |view| view.page_index = index;
                self.aqueous_accessibility_page_index = null;
            }
        }
        if (target.page == .accessibility and self.target.page != .accessibility) {
            if (self.aqueous_view) |view| {
                self.aqueous_accessibility_page_index = view.page_index;
                if (self.aqueous.phase == 0) view.page_index = 0;
            }
        }
        if (target.page != .users) if (self.accounts_view) |view| view.dismiss();
        if (self.aqueous_view) |view| view.stopRecording();
        if (self.restore_id != 0) {
            _ = glib.Source.remove(self.restore_id);
            self.restore_id = 0;
        }
        if (self.restore_tick != 0) {
            self.stack.as(gtk.Widget).removeTickCallback(self.restore_tick);
            self.restore_tick = 0;
        }
        const previous = &self.pages[@backingInt(self.target.page)];
        if (self.target.page == .aqueous) self.aqueous_states[self.aqueous_section].scroll = previous.scroll.getVadjustment().getValue();
        if (self.window.getFocus()) |focus| if (focus == previous.body or focus.isAncestor(previous.body) != 0) {
            self.pageFocus().* = focus;
        };
        self.target = .{ .page = target.page, .section = if (target.section) |section| nav.aqueous_sections[nav.aqueousSectionIndex(section) catch unreachable] else null };
        self.changing = true;
        if (target.page == .aqueous) {
            self.aqueous_section = if (target.section) |section| nav.aqueousSectionIndex(section) catch 0 else if (external) 0 else self.aqueous_section;
            self.target.section = nav.aqueous_sections[self.aqueous_section];
        }
        self.updateNavigation();
        if (target.page == .aqueous) if (self.aqueous_view) |view| view.showPage(nav.aqueous_sections[self.aqueous_section]) catch {};
        self.changing = false;
        const heading = if (target.page == .aqueous) self.sectionTitle(self.aqueous_section) else self.title(target.page);
        self.heading.setText(heading);
        w.name(self.heading_anchor, heading);
        // The sidebar already names this page, so its card starts at the top.
        // The hidden header's top inset moves to the body to keep the gap.
        self.heading_anchor.setVisible(@intFromBool(target.page != .defaults));
        self.pages[@backingInt(target.page)].body.setMarginTop(if (target.page == .defaults) 24 else 0);
        self.subtitle.setText(if (target.page == .aqueous) sectionDescription(self.aqueous_section) else self.description(target.page));
        // The About body opens with the distribution identity card; a second
        // "About" heading above it would only duplicate it.
        self.heading_anchor.setVisible(@intFromBool(target.page != .about));
        self.placeControls();
        self.stack.setVisibleChildName(target.page.id());
        if (target.page == .defaults) if (self.default_apps_view) |view| view.update();
        if (target.page == .accessibility) if (self.accessibility_view) |view| view.update();
        if (target.page == .about) if (self.about_view) |view| view.load();
        self.popover.popdown();
        const page = &self.pages[@backingInt(target.page)];
        if (external) {
            page.scroll.getVadjustment().setValue(0);
            self.pageFocus().* = null;
            if (target.page == .aqueous) self.aqueous_states[self.aqueous_section].scroll = 0;
        }
        self.scheduleRestore(false);
        const preference = switch (target.page) {
            .appearance, .assistant, .bar, .notifications, .accessibility, .advanced, .plugins => true,
            else => false,
        };
        self.save.as(gtk.Widget).getParent().?.setVisible(@intFromBool(preference));
        self.save.as(gtk.Widget).setSensitive(0);
        self.discard.as(gtk.Widget).setSensitive(0);
        // About is read-only: no draft actions and no immediacy notice belong
        // in its footer, so the chrome collapses entirely.
        self.footer.as(gtk.Widget).setVisible(@intFromBool(target.page != .about));
        self.footer_text.setText(if (self.fixture) (if (preference) @import("i18n").dtr("pearl", "Pearl preferences · Preview only") else @import("i18n").dtr("pearl", "Preview only · Sample devices")) else @import("i18n").dtr("pearl", "Pearl preferences are managed by your session."));
        self.heading.as(gtk.Accessible).announce(heading, .medium);
        if (!self.fixture) self.editingChanged();
        log.info("event=settings-page page={s}", .{target.page.id()});
    }
    fn scheduleRestore(self: *Window, rebuilding: bool) void {
        self.restore_new_focus = rebuilding;
        if (self.target.page != .aqueous) {
            self.restore_id = glib.idleAdd(restore, self);
            return;
        }
        // Stack sections have independent heights. Wait until the first frame
        // allocated the destination before restoring its adjustment, otherwise
        // GTK clamps it against the preceding section's shorter scroll range.
        self.restore_frame = false;
        self.restore_tick = self.stack.as(gtk.Widget).addTickCallback(restoreFrame, self, null);
    }
    fn restoreFrame(_: *gtk.Widget, _: *gdk.FrameClock, context: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(context.?));
        if (!self.restore_frame) {
            self.restore_frame = true;
            return 1;
        }
        self.restore_tick = 0;
        _ = restore(self);
        return 0;
    }
    fn restore(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(context.?));
        self.restore_id = 0;
        if (self.popover.as(gtk.Widget).getVisible() != 0) {
            self.revealNavigation();
            return 0;
        }
        const page = &self.pages[@backingInt(self.target.page)];
        const scroll = if (self.target.page == .aqueous) self.aqueous_states[self.aqueous_section].scroll else page.scroll.getVadjustment().getValue();
        if (self.target.page == .aqueous or self.target.page == .advanced) if (self.aqueous_view) |view| if (view.focusIssue()) {
            self.revealNavigation();
            return 0;
        };
        if (self.target.page == .accessibility) if (self.aqueous_view) |view| {
            if (view.issue_focus[0] != 0) {
                const issue_id = std.mem.sliceTo(&view.issue_focus, 0);
                if (self.pending_pearl_reveal[0] == 0) self.stagePendingReveal(issue_id);
                const pending_id = std.mem.sliceTo(&self.pending_pearl_reveal, 0);
                if (std.mem.eql(u8, issue_id, pending_id) and view.focusIssue()) {
                    @memset(&self.pending_pearl_reveal, 0);
                    self.pearl_reveal_tries = 0;
                    self.revealNavigation();
                    return 0;
                }
            }
        };
        // A field-level search result asked to reveal a Pearl or external
        // Accessibility control; fall back to the heading when unresolved.
        if (self.pending_pearl_reveal[0] != 0) {
            const id = std.mem.sliceTo(&self.pending_pearl_reveal, 0);
            if (self.revealPearl(id)) {
                @memset(&self.pending_pearl_reveal, 0);
                self.pearl_reveal_tries = 0;
                self.revealNavigation();
                return 0;
            }
            // Pearl controls can populate a frame or two after the page shows;
            // retry briefly before falling back to the heading.
            if (self.pearl_reveal_tries < 6) {
                self.pearl_reveal_tries += 1;
                self.restore_id = glib.idleAdd(restore, self);
                return 0;
            }
            @memset(&self.pending_pearl_reveal, 0);
            self.pearl_reveal_tries = 0;
        }
        // A modal editor can restore its own trigger after rebuilding the page.
        // Do not let the deferred scroll restoration replace that newer focus.
        const current = self.window.getFocus();
        const focus = if (self.restore_new_focus and current != null and current.?.getMapped() != 0 and current.?.isAncestor(page.body) != 0) current else self.pageFocus().*;
        if (focus) |widget| {
            if (widget.getMapped() == 0 or widget.isAncestor(page.body) == 0 or widget.grabFocus() == 0) _ = self.heading_anchor.grabFocus();
        } else _ = self.heading_anchor.grabFocus();
        page.scroll.getVadjustment().setValue(scroll);
        self.revealNavigation();
        return 0;
    }
    fn pageFocus(self: *Window) *?*gtk.Widget {
        return if (self.target.page == .aqueous) &self.aqueous_states[self.aqueous_section].focus else &self.pages[@backingInt(self.target.page)].focus;
    }
    fn aqueousAppearanceRequested(context: *anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(context));
        self.requestSelect(.{ .page = .appearance }, false);
    }
    fn accessibilityRequested(self: *Window) void {
        if (self.aqueous_view) |view| {
            const id = std.mem.sliceTo(&view.issue_focus, 0);
            if (id.len > 0) self.stagePendingReveal(id);
        }
        self.requestSelect(.{ .page = .accessibility }, false);
    }
    fn aqueousRouteRequested(context: *anyopaque, route: nav.Route) void {
        const self: *Window = @ptrCast(@alignCast(context));
        if (route == .accessibility) {
            self.accessibilityRequested();
            return;
        }
        self.requestSelect(.{ .page = route }, false);
    }
    fn aqueousSectionRequested(context: *anyopaque, section: []const u8) void {
        const self: *Window = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, section, "advanced")) {
            self.requestSelect(.{ .page = .advanced }, false);
            return;
        }
        if (std.mem.eql(u8, section, "accessibility") or std.mem.eql(u8, section, "screen_reader") or std.mem.eql(u8, section, "screen-reader") or std.mem.eql(u8, section, "colorblind")) {
            self.accessibilityRequested();
            return;
        }
        self.requestSelect(.{ .page = .aqueous, .section = section }, false);
    }
    fn accessibilityFocusId(self: *Window, focus: *gtk.Widget) ?[]const u8 {
        const accessibility = self.accessibility_view orelse return null;
        const color_host = accessibility.colorblind_host.as(gtk.Widget);
        const reader_host = accessibility.screen_reader_host.as(gtk.Widget);
        const in_color = focus == color_host or focus.isAncestor(color_host) != 0;
        const in_reader = focus == reader_host or focus.isAncestor(reader_host) != 0;
        if (!in_color and !in_reader) return null;
        if (self.aqueous_view) |view| {
            for (view.editors.items) |editor| {
                const row = if (editor.row) |row| row.as(gtk.Widget) else editor.widget;
                const container = editor.container orelse editor.widget;
                if (focus == editor.widget or focus.isAncestor(editor.widget) != 0 or
                    focus == row or focus.isAncestor(row) != 0 or
                    focus == container or focus.isAncestor(container) != 0)
                    return @import("../config/aqueous_model.zig").str(@import("../config/aqueous_model.zig").get(editor.field, "id"));
            }
            for (view.layout.controls.items) |control| {
                if (focus == control.widget or focus.isAncestor(control.widget) != 0) return control.id;
            }
        }
        return if (in_color) "accessibility.color" else "accessibility.screen_reader";
    }
    fn aqueousRebuilt(context: *anyopaque, rebuilding: bool) void {
        const self: *Window = @ptrCast(@alignCast(context));
        self.aqueous_rebuilding = rebuilding;
        if (rebuilding) {
            @memset(&self.display_focus_id, 0);
            self.pages[@backingInt(nav.Route.advanced)].focus = null;
            const accessibility_page = &self.pages[@backingInt(nav.Route.accessibility)];
            var accessibility_focus = accessibility_page.focus;
            if (self.target.page == .accessibility) if (self.window.getFocus()) |current| {
                if (current == accessibility_page.body or current.isAncestor(accessibility_page.body) != 0)
                    accessibility_focus = current
                else
                    accessibility_focus = null;
            };
            if (accessibility_focus) |focus| if (self.accessibilityFocusId(focus)) |id| {
                self.stagePendingReveal(id);
                accessibility_page.focus = null;
            };
            const focused = if (self.target.page == .aqueous and self.aqueous_section == 5) self.window.getFocus() else self.aqueous_states[5].focus;
            if (focused) |focus| if (self.aqueous_view) |view| {
                for (view.display_controls.items) |control| if (focus == control.widget or focus.isAncestor(control.widget) != 0) {
                    const length = @min(control.id.len, self.display_focus_id.len - 1);
                    @memcpy(self.display_focus_id[0..length], control.id[0..length]);
                    break;
                };
            };
            if (!self.changing and self.target.page == .aqueous and self.restore_id == 0 and self.restore_tick == 0) self.aqueous_states[self.aqueous_section].scroll = self.pages[@backingInt(nav.Route.aqueous)].scroll.getVadjustment().getValue();
            for (&self.aqueous_states) |*state| state.focus = null;
        } else {
            if (self.display_focus_id[0] != 0) if (self.aqueous_view) |view| {
                for (view.display_controls.items) |control| if (std.mem.eql(u8, control.id, std.mem.sliceTo(&self.display_focus_id, 0))) {
                    self.aqueous_states[5].focus = control.widget;
                    break;
                };
            };
            if (!self.changing and (self.target.page == .aqueous or self.target.page == .advanced or self.target.page == .accessibility) and self.restore_id == 0 and self.restore_tick == 0 and self.popover.as(gtk.Widget).getVisible() == 0) self.scheduleRestore(true);
        }
    }
    pub fn usersPasswordChanged(self: *Window) void {
        const view = self.accounts_view orelse return;
        const text: ?[:0]const u8 = switch (self.editor.password_state) {
            .success => @import("i18n").dtr("pearl", "Password changed."),
            .failed => @import("i18n").dtr("pearl", "The password was not changed. Check the current password and the system password policy."),
            .cancelled => @import("i18n").dtr("pearl", "Password change cancelled."),
            else => null,
        };
        view.setPasswordStatus(text);
    }
    pub fn setShellVersion(self: *Window, version: []const u8) void {
        if (self.about_view) |view| view.setShellVersion(version);
    }
    pub fn connection(self: *Window, connected: bool, err: ?anyerror) void {
        self.connected = connected;
        // Revisions belong to one backend incarnation, not the app lifetime.
        if (!connected) self.styled_revision = null;
        self.status.setText(if (connected) @import("i18n").dtr("pearl", "Connected to Pearl.") else if (err == null) @import("i18n").dtr("pearl", "Connecting to your Pearl session…") else if (err.? == error.DisplayMismatch) @import("i18n").dtr("pearl", "Session mismatch. Open Settings from the matching Aqueous session.") else if (err.? == error.Version) @import("i18n").dtr("pearl", "This Pearl session uses an incompatible Settings version.") else @import("i18n").dtr("pearl", "Pearl session unavailable. Start Pearl, then choose Retry."));
        self.status.as(gtk.Widget).getParent().?.setVisible(@intFromBool(!self.fixture));
        self.retry_button.as(gtk.Widget).setVisible(@intFromBool(!connected));
        if (self.accounts_view) |view| view.setConnected(connected);
        if (!connected) if (self.accounts_view) |view| view.setPasswordStatus(null);
        if (connected and !self.fixture) self.editingChanged();
    }
    fn invalidatePageFocus(context: *anyopaque, route: nav.Route) void {
        const self: *Window = @ptrCast(@alignCast(context));
        self.pages[@backingInt(route)].focus = null;
    }
    pub fn editingChanged(self: *Window) void {
        if (self.fixture) return;
        const editor = self.editor;
        self.saved_button.as(gtk.Widget).setVisible(@intFromBool(self.target.page == .advanced));
        self.saved_button.as(gtk.Widget).setSensitive(@intFromBool(editor.ready and editor.current != null));
        if (self.notification_filters) |view| view.update();
        if (self.plugins_view) |view| view.update();
        if (self.preferences_view) |view| view.update();
        if (self.assistant_view) |view| view.update();
        for (self.preference_pages) |page| if (page) |view| view.update();
        for (self.live_pages) |page| if (page) |view| view.update();
        self.aqueousChanged();
        const dirty = editor.local != null or editor.state.dirty;
        // Aqueous pages badge their own drafts in the Aqueous footer line.
        self.draft_badge.as(gtk.Widget).setVisible(@intFromBool((dirty or (self.target.page != .aqueous and self.aqueous.draft != null)) and !(self.target.page == .aqueous and self.aqueous_section == 5)));
        self.review_button.as(gtk.Widget).setVisible(@intFromBool((dirty or self.aqueous.draft != null) and !(self.target.page == .aqueous and self.aqueous_section == 5)));
        self.syncFooterLine();
        const preference_page = self.target.page == .notifications or self.target.page == .appearance or self.target.page == .assistant or self.target.page == .bar or self.target.page == .advanced or self.target.page == .plugins;
        self.actions.as(gtk.Widget).setVisible(@intFromBool((editor.ready or dirty) and preference_page));
        self.merge_button.as(gtk.Widget).setVisible(@intFromBool(editor.state.conflict or editor.recovery));
        const available = editor.online and editor.ready and !editor.state.locked and !editor.state.busy and editor.download == .none and editor.operation == null;
        self.save.as(gtk.Widget).setSensitive(@intFromBool(available and dirty and (if (editor.local != null) editor.local_valid else editor.state.valid) and !editor.state.conflict and !editor.recovery));
        self.discard.as(gtk.Widget).setSensitive(@intFromBool(available and dirty));
        self.merge_button.as(gtk.Widget).setSensitive(@intFromBool(available));
        if (self.defaults_button) |button| button.as(gtk.Widget).setSensitive(@intFromBool(available and !editor.state.conflict and !editor.recovery));
        self.footer_text.setText(if (editor.recovery) @import("i18n").dtr("pearl", "Local changes need review. Merge them or discard only the local copy.") else if (editor.local != null) @import("i18n").dtr("pearl", "Pearl preferences · Retaining draft…") else if (editor.state.busy) @import("i18n").dtr("pearl", "Pearl preferences · Preparing settings…") else if (self.target.page == .system and self.scheduler_view != null) @import("i18n").dtr("pearl", "A profile applies immediately and stays selected after a restart.") else if (self.target.page == .system) @import("i18n").dtr("pearl", "Select a scheduler and mode, then use Apply scheduler. Boot defaults are unchanged.") else if (!preference_page) (if (dirty) @import("i18n").dtr("pearl", "Service controls take effect immediately. Pearl preference draft retained.") else if (self.target.page == .defaults) @import("i18n").dtr("pearl", "Changes apply immediately, in Pearl and in other applications that follow the system defaults.") else @import("i18n").dtr("pearl", "Changes on this page take effect immediately.")) else if (self.target.page == .notifications) @import("i18n").dtr("pearl", "Apply saves all Pearl preferences. Filters affect future arrivals; DND and history actions are immediate.") else if (editor.state.dirty) @import("i18n").dtr("pearl", "Pearl preferences · Draft retained in this session. Apply saves all Pearl changes.") else @import("i18n").dtr("pearl", "Pearl preferences · All changes are applied explicitly."));
        self.accessibilityFooter();
        if (!self.connected) return;
        const status_text: [:0]const u8 = if (!editor.ready) @import("i18n").dtr("pearl", "Loading Pearl preferences…") else if (editor.uncertain_operation) @import("i18n").dtr("pearl", "The connection ended during an operation. Review the current settings before applying again.") else if (editor.recovery or editor.state.conflict) @import("i18n").dtr("pearl", "Settings changed elsewhere. Your changes are retained. Merge independent changes, or review Advanced to resolve a conflict.") else if (editor.error_code.len > 0) self.errorMessage(editor.error_code.slice()) else if (!editor.state.valid) @import("i18n").dtr("pearl", "The draft is invalid. Correct the fields or review the JSON in Advanced before applying.") else if (editor.export_error.len > 0) @import("i18n").dtr("pearl", "Preferences were saved. An export needs attention; your changes remain applied.") else "";
        self.status.setText(status_text);
        self.status.as(gtk.Widget).getParent().?.setVisible(@intFromBool(status_text.len > 0));
        self.retry_button.as(gtk.Widget).setVisible(0);
    }
    pub fn aqueousChanged(self: *Window) void {
        self.display_count.as(gtk.Widget).setVisible(@intFromBool(self.target.page == .aqueous and self.aqueous_section == 5));
        var display_text: [80]u8 = undefined;
        const connected_displays = @import("../config/aqueous_display_setup.zig").outputs(self.aqueous.value()).len;
        self.display_count.setWidthChars(if (self.narrow) 12 else 23);
        self.display_count.setText(if (!self.aqueous.ready) @import("i18n").dtr("pearl", "Loading displays…") else std.mem.printSentinel(&display_text, "● {d} {s}{s}", .{ connected_displays, if (connected_displays == 1) @as([]const u8, "display") else "displays", if (self.narrow) @as([]const u8, "") else " connected" }, 0) catch "Displays");
        if (self.fixture) return;
        if (self.pending_aqueous_selection) |selection| {
            if (!self.aqueous.online or self.aqueous.recovery or (!self.aqueous.dirty and self.aqueous.sending == null)) {
                self.pending_aqueous_selection = null;
                self.editor.navigate(selection.target, selection.external);
            }
        }
        const accessibility_page = self.target.page == .accessibility;
        const aqueous_dirty = self.aqueous.dirty or self.aqueous.draft != null;
        if (accessibility_page and self.aqueous.phase == 0 and self.aqueous_accessibility_page_index != null) if (self.aqueous_view) |view| {
            if (view.page_index == 5) view.page_index = 0;
        };
        if (self.aqueous_view) |view| {
            if (view.rules_view) |rules| rules.visible = self.target.page == .aqueous;
            if (!self.aqueous.editing) view.update();
            const aqueous_page = self.target.page == .aqueous or self.target.page == .advanced;
            view.actions.as(gtk.Widget).setVisible(@intFromBool(aqueous_page or (accessibility_page and aqueous_dirty)));
            const sensitive = self.aqueous.online and self.aqueous.ready and !self.aqueous.locked and !self.aqueous.suspended and !self.aqueous.recovery;
            view.host.as(gtk.Widget).setSensitive(@intFromBool(sensitive));
            if (view.advanced_host) |host| host.as(gtk.Widget).setSensitive(@intFromBool(sensitive and self.aqueous.previewPhase() == 0 and !view.rule_move_pending));
            if (view.accessibility_host) |host| host.as(gtk.Widget).setSensitive(@intFromBool(sensitive and self.aqueous.previewPhase() == 0 and !view.rule_move_pending));
            if (view.screen_reader_host) |host| host.as(gtk.Widget).setSensitive(@intFromBool(sensitive and self.aqueous.previewPhase() == 0 and !view.rule_move_pending));
            if (self.aqueous.locked or self.aqueous.suspended or self.target.page != .aqueous) view.stopRecording();
        }
        if (self.accessibility_view) |view| view.update();
        self.aqueous_footer.as(gtk.Widget).setVisible(@intFromBool(self.target.page == .aqueous or self.target.page == .advanced or self.aqueous.phase != 0 or (accessibility_page and aqueous_dirty)));
        self.footer_text.as(gtk.Widget).setVisible(@intFromBool(self.target.page != .aqueous));
        self.review_button.as(gtk.Widget).setVisible(@intFromBool((self.editor.state.dirty or self.editor.local != null or self.aqueous.draft != null) and (self.target.page != .aqueous or self.aqueous.recovery)));
        self.syncFooterLine();
        self.accessibilityFooter();
    }
    fn accessibilityFooter(self: *Window) void {
        if (self.fixture or self.target.page != .accessibility) return;
        const pearl_dirty = self.editor.local != null or self.editor.state.dirty;
        const pearl_visible = pearl_dirty or self.editor.recovery or self.editor.state.conflict;
        const aqueous_dirty = self.aqueous.dirty or self.aqueous.draft != null;
        const aqueous_attention = aqueous_dirty or self.aqueous.sending != null or self.aqueous.recovery or self.aqueous.err != null or self.aqueous.phase != 0 or self.aqueous.unresolved;
        const available = self.editor.online and self.editor.ready and !self.editor.state.locked and !self.editor.state.busy and self.editor.download == .none and self.editor.operation == null;
        self.actions.as(gtk.Widget).setVisible(@intFromBool(pearl_visible));
        self.save.as(gtk.Widget).setSensitive(@intFromBool(pearl_dirty and available and (if (self.editor.local != null) self.editor.local_valid else self.editor.state.valid) and !self.editor.state.conflict and !self.editor.recovery));
        self.discard.as(gtk.Widget).setSensitive(@intFromBool(pearl_dirty and available));
        self.merge_button.as(gtk.Widget).setVisible(@intFromBool(pearl_visible and (self.editor.state.conflict or self.editor.recovery)));
        self.merge_button.as(gtk.Widget).setSensitive(@intFromBool(available));
        self.draft_badge.as(gtk.Widget).setVisible(@intFromBool(pearl_visible));
        self.review_button.as(gtk.Widget).setVisible(@intFromBool(pearl_visible));
        self.footer_text.as(gtk.Widget).setVisible(1);
        self.footer_text.setText(@import("i18n").dtr("pearl", "Pearl preferences and compositor accessibility settings save independently."));
        self.footer_line.as(gtk.Widget).setVisible(1);
        self.aqueous_footer.as(gtk.Widget).setVisible(@intFromBool(aqueous_attention));
        if (self.aqueous_view) |view| view.actions.as(gtk.Widget).setVisible(@intFromBool(aqueous_attention));
        self.syncFooterLine();
    }
    /// Run after the last change to the badge or Review button.
    fn syncFooterLine(self: *Window) void {
        const width = self.window.as(gtk.Widget).getWidth();
        const stacked = (width > 0 and width < footer_stack_width) or self.font_size > 18;
        self.footer_line.as(gtk.Orientable).setOrientation(if (stacked) .vertical else .horizontal);
        if (self.aqueous_view) |view| {
            view.footer_stacked = stacked;
            view.layoutFooter();
        }
        // On Aqueous pages the Pearl line shows only when it has something to say.
        self.footer_line.as(gtk.Widget).setVisible(@intFromBool(self.target.page != .aqueous or self.draft_badge.as(gtk.Widget).getVisible() != 0 or self.review_button.as(gtk.Widget).getVisible() != 0));
    }
    fn reviewClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.aqueous.recovery) {
            if (self.saved_dialog) |prior| {
                prior.as(gtk.Window).destroy();
                prior.unref();
                self.saved_dialog = null;
            }
            const text = a.dupeSentinel(u8, self.aqueous.draft orelse "", 0) catch return;
            defer a.free(text);
            const dialog = gtk.Dialog.new();
            _ = dialog.ref();
            self.saved_dialog = dialog;
            dialog.as(gtk.Window).setTitle(@import("i18n").dtr("pearl", "Local Aqueous draft — recovery"));
            dialog.as(gtk.Window).setTransientFor(self.window);
            dialog.as(gtk.Window).setModal(1);
            dialog.as(gtk.Window).setDefaultSize(600, 450);
            const view = gtk.TextView.new();
            view.setEditable(0);
            view.setMonospace(1);
            view.setWrapMode(.word_char);
            view.getBuffer().setText(text, -1);
            const scroll = gtk.ScrolledWindow.new();
            scroll.setChild(view.as(gtk.Widget));
            scroll.as(gtk.Widget).setVexpand(1);
            dialog.getContentArea().append(w.label(@import("i18n").dtr("pearl", "This local copy has not been resubmitted. Copy it before discarding, or use Rebase to reconcile independent changes."), null).as(gtk.Widget));
            dialog.getContentArea().append(scroll.as(gtk.Widget));
            _ = dialog.addButton("Close", @backingInt(gtk.ResponseType.close));
            _ = gtk.Dialog.signals.response.connect(dialog, *Window, savedClosed, self, .{});
            dialog.as(gtk.Window).present();
            return;
        }
        self.requestSelect(.{ .page = .advanced }, false);
    }
    fn errorMessage(self: *Window, code: []const u8) [:0]const u8 {
        if (self.target.page == .power) {
            if (std.mem.eql(u8, code, "LockBeforeSuspendRequired")) return @import("i18n").dtr("pearl", "Set an automatic lock time earlier than suspend in Session & lock. This change was not saved.");
            if (std.mem.eql(u8, code, "ScreenOffAfterSuspend")) return @import("i18n").dtr("pearl", "The screen must turn off before or at the suspend timeout. This change was not saved.");
            if (std.mem.eql(u8, code, "MergeConflict") or std.mem.eql(u8, code, "Conflict")) return @import("i18n").dtr("pearl", "Power settings changed in another editor. Review the retained draft in Advanced, then try again.");
            if (std.mem.eql(u8, code, "Busy")) return @import("i18n").dtr("pearl", "Power settings are still saving. Wait for completion, then try again.");
        }
        if (std.mem.eql(u8, code, "Busy")) return @import("i18n").dtr("pearl", "Pearl is busy. Your changes are retained; try again when the current work completes.");
        if (std.mem.eql(u8, code, "NetworkEditorMissing")) return @import("i18n").dtr("pearl", "Install Network Connections (nm-connection-editor) to change advanced settings.");
        if (std.mem.eql(u8, code, "NetworkEditorLaunchFailed")) return "The network connection editor could not be opened. You can keep using this window.";
        if (self.target.page == .system) return @import("i18n").dtr("pearl", "The scheduler action could not be completed. Review its status and refresh before retrying.");
        if (self.target.page == .network or self.target.page == .bluetooth or self.target.page == .sound or self.target.page == .power or self.target.page == .notifications or self.target.page == .overview) return "The service action could not be completed. Check the status on this page and try again.";

        if (std.mem.eql(u8, code, "DocumentTooLarge")) return @import("i18n").dtr("pearl", "The draft is limited to 64 KiB. The previous text is retained.");
        if (std.mem.eql(u8, code, "MergeConflict")) return @import("i18n").dtr("pearl", "The same field changed in both versions. Review Advanced before resolving or discarding the draft.");
        if (std.mem.eql(u8, code, "InvalidImage") or std.mem.eql(u8, code, "ImageDecodeFailed") or std.mem.eql(u8, code, "ImageRequired")) return @import("i18n").dtr("pearl", "The wallpaper image could not be used. Choose a readable PNG or JPEG, then apply again.");
        if (std.mem.eql(u8, code, "SaveFailed")) return @import("i18n").dtr("pearl", "Preferences could not be saved. Your draft and working settings are retained.");
        return @import("i18n").dtr("pearl", "The change could not be completed. Your draft is retained. Review Advanced and try again.");
    }
    fn applyClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (!self.fixture and self.target.page == .assistant) if (self.assistant_view) |view| {
            view.requestApply();
            return;
        };
        if (!self.fixture) self.editor.act(.apply);
    }
    fn discardClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (!self.fixture) self.editor.act(.discard);
    }
    fn mergeClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (!self.fixture) self.editor.act(.merge);
    }
    fn defaultsClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.fixture) return;
        if (self.defaults_dialog) |dialog| {
            dialog.as(gtk.Window).present();
            return;
        }
        const dialog = gtk.Dialog.new();
        _ = dialog.ref();
        self.defaults_dialog = dialog;
        dialog.as(gtk.Window).setTitle(@import("i18n").dtr("pearl", "Restore default settings"));
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(460, 220);
        const box = dialog.getContentArea();
        box.as(gtk.Widget).setMarginStart(20);
        box.as(gtk.Widget).setMarginEnd(20);
        box.as(gtk.Widget).setMarginTop(20);
        box.as(gtk.Widget).setMarginBottom(20);
        box.append(w.label(@import("i18n").dtr("pearl", "Every Pearl preference returns to its default value and is saved immediately. Unsaved draft edits are replaced. Aqueous compositor settings are not changed."), null).as(gtk.Widget));
        _ = dialog.addButton(@import("i18n").dtr("pearl", "Cancel"), @backingInt(gtk.ResponseType.cancel));
        const confirm = dialog.addButton(@import("i18n").dtr("pearl", "Restore defaults"), @backingInt(gtk.ResponseType.accept));
        confirm.addCssClass("pearl-destructive");
        dialog.setDefaultResponse(@backingInt(gtk.ResponseType.cancel));
        _ = gtk.Dialog.signals.response.connect(dialog, *Window, defaultsResponse, self, .{});
        dialog.as(gtk.Window).present();
    }
    fn defaultsResponse(dialog: *gtk.Dialog, response: c_int, self: *Window) callconv(.c) void {
        self.defaults_dialog = null;
        dialog.as(gtk.Window).destroy();
        dialog.unref();
        if (response != @backingInt(gtk.ResponseType.accept)) return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const defaults = std.json.Stringify.valueAlloc(arena.allocator(), @import("../config/preferences.zig").Preferences{}, .{ .whitespace = .indent_2 }) catch return;
        self.editor.edit(defaults) catch |err| {
            self.editor.error_code.set(@errorName(err));
            self.editingChanged();
            return;
        };
        self.editor.act(.apply);
    }
    pub fn closeFailure(self: *Window) void {
        if (self.close_dialog) |dialog| {
            dialog.as(gtk.Window).present();
            return;
        }
        const dialog = gtk.Dialog.new();
        _ = dialog.ref();
        self.close_dialog = dialog;
        dialog.as(gtk.Window).setTitle(@import("i18n").dtr("pearl", "Keep your changes"));
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(440, 220);
        const box = dialog.getContentArea();
        box.as(gtk.Widget).setMarginStart(20);
        box.as(gtk.Widget).setMarginEnd(20);
        box.as(gtk.Widget).setMarginTop(20);
        box.as(gtk.Widget).setMarginBottom(20);
        box.append(w.label(@import("i18n").dtr("pearl", "Some changes have not reached Pearl. Keep this window open to recover them, or close and discard only those untransferred changes. Drafts already retained by Pearl remain in the session."), null).as(gtk.Widget));
        _ = dialog.addButton(@import("i18n").dtr("pearl", "Keep open"), @backingInt(gtk.ResponseType.cancel));
        _ = dialog.addButton(@import("i18n").dtr("pearl", "Discard untransferred changes and close"), @backingInt(gtk.ResponseType.accept));
        dialog.setDefaultResponse(@backingInt(gtk.ResponseType.cancel));
        _ = gtk.Dialog.signals.response.connect(dialog, *Window, closeResponse, self, .{});
        dialog.as(gtk.Window).present();
    }
    fn closeResponse(dialog: *gtk.Dialog, response: c_int, self: *Window) callconv(.c) void {
        self.close_dialog = null;
        dialog.as(gtk.Window).destroy();
        dialog.unref();
        if (response == @backingInt(gtk.ResponseType.accept)) self.editor.abandonClose() else self.editor.keepOpen();
    }
    pub fn locked(self: *Window, is_locked: bool) void {
        if (is_locked) {
            if (self.saved_dialog) |dialog| {
                self.saved_dialog = null;
                dialog.as(gtk.Window).destroy();
                dialog.unref();
            }
            if (self.preferences_view) |view| {
                view.closePicker();
                view.closeFolderPicker();
                view.closeSharePicker();
            }
            if (self.close_dialog) |dialog| {
                self.close_dialog = null;
                dialog.as(gtk.Window).destroy();
                dialog.unref();
                self.editor.keepOpen();
            }
            if (self.defaults_dialog) |dialog| {
                self.defaults_dialog = null;
                dialog.as(gtk.Window).destroy();
                dialog.unref();
            }
            self.window.as(gtk.Widget).setVisible(0);
        }
        if (self.accounts_service) |service| service.enabled = !is_locked;
        if (self.accounts_view) |view| view.update();
        self.editingChanged();
    }
    fn savedClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.saved_dialog) |dialog| {
            dialog.as(gtk.Window).present();
            return;
        }
        const text_ = self.editor.current orelse return;
        const dialog = gtk.Dialog.new();
        _ = dialog.ref();
        self.saved_dialog = dialog;
        dialog.as(gtk.Window).setTitle(@import("i18n").dtr("pearl", "Saved Pearl preferences"));
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(680, 520);
        const box = dialog.getContentArea();
        box.append(w.label(@import("i18n").dtr("pearl", "Read-only saved settings. Your draft stays in Advanced. Copy values from here to resolve overlapping changes, or discard the draft to start from the saved settings."), "pearl-secondary").as(gtk.Widget));
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        const view = gtk.TextView.new();
        view.setEditable(0);
        view.setMonospace(1);
        view.setWrapMode(.word_char);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const formatted = if (@import("../config/preferences.zig").parse(arena.allocator(), text_)) |prefs| std.json.Stringify.valueAlloc(arena.allocator(), prefs, .{ .whitespace = .indent_2 }) catch text_ else |_| text_;
        const z = arena.allocator().dupeSentinel(u8, formatted, 0) catch return;
        view.getBuffer().setText(z, @intCast(z.len));
        scroll.setChild(view.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        _ = dialog.addButton(@import("i18n").dtr("pearl", "Close"), @backingInt(gtk.ResponseType.close));
        _ = gtk.Dialog.signals.response.connect(dialog, *Window, savedClosed, self, .{});
        dialog.as(gtk.Window).present();
    }
    fn savedClosed(dialog: *gtk.Dialog, _: c_int, self: *Window) callconv(.c) void {
        self.saved_dialog = null;
        dialog.as(gtk.Window).destroy();
        dialog.unref();
    }
    pub fn present(self: *Window, token: ?[]const u8) void {
        self.editor.resumeEditing();
        if (!self.aqueous.locked) self.aqueous.suspended = false;
        if (token) |value_| if (value_.len > 0 and value_.len <= 4096 and std.mem.indexOfScalar(u8, value_, 0) == null) {
            self.activation_contexts += 1;
            const z = a.dupeSentinel(u8, value_, 0) catch null;
            if (z) |id| {
                defer a.free(id);
                self.window.setStartupId(id);
            }
        };
        self.window.unminimize();
        self.window.present();
    }
    pub fn style(self: *Window, snapshot: appearance.Snapshot) !void {
        if (self.styled_revision == snapshot.revision) return;
        const display = self.window.as(gtk.Widget).getDisplay();
        self.window.as(gtk.Widget).removeCssClass("pearl-dark");
        self.window.as(gtk.Widget).removeCssClass("pearl-gtk");
        self.window.as(gtk.Widget).addCssClass(if (snapshot.mode == .gtk) "pearl-gtk" else "pearl-dark");
        if (snapshot.reduced_motion) self.window.as(gtk.Widget).addCssClass("pearl-reduced-motion") else self.window.as(gtk.Widget).removeCssClass("pearl-reduced-motion");
        if (snapshot.density == .compact) self.window.as(gtk.Widget).addCssClass("pearl-compact") else self.window.as(gtk.Widget).removeCssClass("pearl-compact");
        const material = try theme.scopedCss(a, @embedFile("settings_base_style"), "pearl-dark", snapshot.palette);
        defer a.free(material);
        const app_style = try theme.scopedCss(a, @embedFile("settings_colors"), "pearl-dark", snapshot.palette);
        defer a.free(app_style);
        const token_template = try @import("libpearl").style.tokenCss(a, snapshot.style_tokens, snapshot.reduced_motion);
        defer a.free(token_template);
        const token_css = try theme.scopedCss(a, token_template, "pearl-dark", snapshot.palette);
        defer a.free(token_css);
        const custom_css = try theme.scopedCss(a, snapshot.style_css, "pearl-dark", snapshot.palette);
        defer a.free(custom_css);
        const sheet = try std.fmt.allocPrintSentinel(a, "{s}\n{s}\n{s}\n{s}\n{s}", .{ if (snapshot.mode == .gtk) @embedFile("settings_native") else material, app_style, @embedFile("settings_layout"), token_css, custom_css }, 0);
        defer a.free(sheet);
        self.css.loadFromString(sheet);
        if (snapshot.mode == .gtk and snapshot.gtk_name.len > 0) {
            const name = try a.dupeSentinel(u8, snapshot.gtk_name, 0);
            defer a.free(name);
            self.native_css.loadNamed(name, if (snapshot.variant == .dark) "dark" else null);
        } else self.native_css.loadFromString("");
        const font = try std.fmt.allocPrintSentinel(a, ".settings-window {{ font-size: {d}px; {s}{s}{s} }}", .{ snapshot.font_size, if (snapshot.font.len > 0) "font-family: \"" else "", snapshot.font, if (snapshot.font.len > 0) "\";" else "" }, 0);
        defer a.free(font);
        self.font_css.loadFromString(font);
        gtk.Settings.getForDisplay(display).as(object.Object).set("gtk-enable-animations", @as(c_int, @intFromBool(!snapshot.reduced_motion)), @as(?*anyopaque, null));
        self.font_size = snapshot.font_size;
        if (self.resize_id == 0) self.resize_id = glib.idleAdd(reflow, self);
        self.styled_revision = snapshot.revision;
        self.style_mode = if (snapshot.mode == .gtk) "gtk" else @tagName(snapshot.variant);
        self.appearance_updates += 1;
    }
    fn navigated(_: *gtk.Button, link: *Link) callconv(.c) void {
        if (!link.owner.changing) {
            // A toggle changes itself before navigation has transferred the draft.
            link.owner.updateNavigation();
            link.owner.requestSelect(link.target, false);
        }
    }
    fn categoryChosen(_: *gtk.Button, link: *CategoryLink) callconv(.c) void {
        link.owner.requestSelect(link.target, false);
    }
    fn focusChanged(_: *object.Object, _: *object.ParamSpec, self: *Window) callconv(.c) void {
        if (self.changing or self.restore_id != 0 or self.restore_tick != 0 or self.aqueous_rebuilding) return;
        const page = &self.pages[@backingInt(self.target.page)];
        const focus = self.window.getFocus() orelse return;
        // The Users page rebuilds its body widgets, so a cached body focus would
        // dangle; restore() falls back to the always-alive heading instead.
        if (self.target.page == .users) return;
        // Remember body focus before a pointer click moves it to navigation.
        // S2 page widgets remain alive for the window lifetime.
        if (focus == page.body or focus.isAncestor(page.body) != 0) self.pageFocus().* = focus;
    }
    fn retryClicked(_: *gtk.Button, self: *Window) callconv(.c) void {
        self.connection(false, null);
        self.retry(self.context);
    }
    fn closing(_: *gtk.Window, self: *Window) callconv(.c) c_int {
        self.close(self.context);
        return 1;
    }
    fn realized(_: *gtk.Widget, self: *Window) callconv(.c) void {
        self.native = self.window.as(gtk.Native).getSurface();
        const surface = self.native orelse return;
        self.layout_id = gdk.Surface.signals.layout.connect(surface, *Window, resized, self, .{});
        self.capabilities_id = object.Object.signals.notify.connect(surface.as(object.Object), *Window, capabilitiesChanged, self, .{ .detail = "capabilities" });
        self.applyCapabilities(surface);
    }
    // GTK only greys out buttons the compositor refuses, so leave them out.
    fn capabilitiesChanged(_: *object.Object, _: *object.ParamSpec, self: *Window) callconv(.c) void {
        if (self.native) |surface| self.applyCapabilities(surface);
    }
    fn applyCapabilities(self: *Window, surface: *gdk.Surface) void {
        const toplevel = object.ext.cast(gdk.Toplevel, surface) orelse return;
        const caps = toplevel.getCapabilities();
        const layout: [*:0]const u8 = if (caps.minimize and caps.maximize)
            "menu:minimize,maximize,close"
        else if (caps.minimize)
            "menu:minimize,close"
        else if (caps.maximize)
            "menu:maximize,close"
        else
            "menu:close";
        for (self.window_controls) |controls| controls.setDecorationLayout(layout);
    }
    fn resized(_: *gdk.Surface, _: c_int, _: c_int, self: *Window) callconv(.c) void {
        if (self.resize_id == 0) self.resize_id = glib.idleAdd(reflow, self);
    }
    fn placeControls(self: *Window) void {
        const beside = !self.narrow and self.heading_anchor.getVisible() != 0;
        self.toolbar_row.setVisible(@intFromBool(!beside));
        self.header_controls.setVisible(@intFromBool(beside));
        if (beside) self.heading_slot.addCssClass("settings-heading-beside") else self.heading_slot.removeCssClass("settings-heading-beside");
        self.heading_slot.queueResize();
    }
    fn reflow(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(context.?));
        self.resize_id = 0;
        const width = self.window.as(gtk.Widget).getWidth();
        const narrow = width < 760;
        self.sidebar.as(gtk.Widget).setVisible(@intFromBool(!narrow));
        self.narrow_brand.as(gtk.Widget).setVisible(@intFromBool(narrow));
        self.sections.as(gtk.Widget).setVisible(@intFromBool(narrow));
        if (!narrow and self.narrow) self.popover.popdown();
        self.narrow = narrow;
        self.placeControls();
        self.popup_scroll.as(gtk.Widget).setSizeRequest(@min(280, @max(160, width - 60)), @max(80, @min(560, self.window.as(gtk.Widget).getHeight() - 120)));
        if (narrow) self.window.as(gtk.Widget).addCssClass("settings-narrow") else self.window.as(gtk.Widget).removeCssClass("settings-narrow");
        self.syncFooterLine();
        self.actions.as(gtk.Orientable).setOrientation(if (narrow and self.font_size > 18 and !self.fixture) .vertical else .horizontal);
        return 0;
    }
    /// Sliders and spin buttons never respond to the scroll wheel; the wheel
    /// keeps scrolling the page underneath them instead.
    fn wheelScrolled(_: *gtk.EventControllerScroll, _: f64, dy: f64, self: *Window) callconv(.c) c_int {
        if (self.pointer_x < 0) return 0;
        var widget = self.window.as(gtk.Widget).pick(self.pointer_x, self.pointer_y, .{});
        var adjuster: ?*gtk.Widget = null;
        while (widget) |wgt| : (widget = wgt.getParent()) {
            if (object.ext.cast(gtk.Scale, wgt) != null or object.ext.cast(gtk.SpinButton, wgt) != null) {
                adjuster = wgt;
                break;
            }
        }
        if (adjuster == null) return 0;
        widget = adjuster;
        while (widget) |wgt| : (widget = wgt.getParent()) {
            if (object.ext.cast(gtk.ScrolledWindow, wgt)) |scroll| {
                const vadj = scroll.getVadjustment();
                const step = vadj.getPageIncrement() / 10;
                if (step > 0) vadj.setValue(vadj.getValue() + dy * step);
                break;
            }
        }
        return 1;
    }
    fn pointerMoved(_: *gtk.EventControllerMotion, x: f64, y: f64, self: *Window) callconv(.c) void {
        self.pointer_x = x;
        self.pointer_y = y;
    }
    fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, modifiers: gdk.ModifierType, self: *Window) callconv(.c) c_int {
        if (@import("build_options").test_hooks) self.key_events += 1;
        if (modifiers.control_mask and (key == 'w' or key == 'W')) {
            self.close(self.context);
            return 1;
        }
        if (key == 0xff1b) {
            // Escape in a non-empty search clears the query first; only an empty
            // search lets Escape dismiss the Sections popover.
            const focused = self.window.getFocus();
            if (focused != null) {
                for (self.search_entries) |entry| {
                    if ((focused.? == entry.as(gtk.Widget) or focused.?.isAncestor(entry.as(gtk.Widget)) != 0) and std.mem.sliceTo(&self.nav_search, 0).len > 0) {
                        self.clearSearch();
                        return 1;
                    }
                }
            }
            if (self.popover.as(gtk.Widget).getVisible() != 0) {
                self.popover.popdown();
                _ = self.sections.as(gtk.Widget).grabFocus();
                return 1;
            }
        }
        const focus = self.window.getFocus() orelse return 0;
        // Down from the search box jumps to the first visible result. GTK focuses
        // the entry's internal text widget, so match by ancestry.
        for (self.search_entries, 0..) |entry, copy| {
            if ((focus == entry.as(gtk.Widget) or focus.isAncestor(entry.as(gtk.Widget)) != 0) and key == 0xff54) {
                if (self.search_hit_count > 0) {
                    _ = self.result_buttons[copy][0].as(gtk.Widget).grabFocus();
                    return 1;
                }
                for (self.links[copy * navigation_count ..][0..navigation_count]) |*link| {
                    if (link.button.as(gtk.Widget).getVisible() != 0) {
                        _ = link.button.as(gtk.Widget).grabFocus();
                        return 1;
                    }
                }
                return 1;
            }
        }
        // Arrow keys move through the field-level search results.
        for ([_]usize{ 0, 1 }) |copy| {
            for (self.result_buttons[copy][0..self.search_hit_count], 0..) |button, i| {
                if (focus == button.as(gtk.Widget)) {
                    const n = self.search_hit_count;
                    const next: usize = switch (key) {
                        0xff54 => (i + 1) % n,
                        0xff52 => (i + n - 1) % n,
                        0xff50 => 0,
                        0xff57 => n - 1,
                        else => return 0,
                    };
                    _ = self.result_buttons[copy][next].as(gtk.Widget).grabFocus();
                    return 1;
                }
            }
        }
        // GtkBox's focusable heading anchor does not traverse backward out of
        // itself. Return explicitly to navigation for both reverse-Tab forms.
        if (focus == self.heading_anchor and (key == 0xfe20 or (key == 0xff09 and modifiers.shift_mask))) {
            _ = (if (self.narrow) self.sections.as(gtk.Widget) else self.selectedNavigation()).grabFocus();
            return 1;
        }
        for (&self.links, 0..) |*link, i| if (focus == link.button.as(gtk.Widget)) {
            const base = i / navigation_count * navigation_count;
            const n = i % navigation_count;
            var next: usize = switch (key) {
                0xff54 => (n + 1) % navigation_count,
                0xff52 => (n + navigation_count - 1) % navigation_count,
                0xff50 => 0,
                0xff57 => navigation_count - 1,
                else => return 0,
            };
            while (self.links[base + next].button.as(gtk.Widget).getVisible() == 0) {
                next = (next + (if (key == 0xff52) navigation_count - 1 else @as(usize, 1))) % navigation_count;
            }
            _ = self.links[base + next].button.as(gtk.Widget).grabFocus();
            return 1;
        };
        return 0;
    }
    fn bounds(self: *Window, widget: *gtk.Widget) ?struct { x: f32, y: f32, width: f32, height: f32 } {
        var rect: @import("graphene1").Rect = undefined;
        if (widget.computeBounds(self.window.as(gtk.Widget), &rect) == 0) return null;
        return .{ .x = rect.f_origin.f_x, .y = rect.f_origin.f_y, .width = rect.f_size.f_width, .height = rect.f_size.f_height };
    }
    pub fn probe(self: *Window, alloc: std.mem.Allocator) ![]const u8 {
        const page = &self.pages[@backingInt(self.target.page)];
        var links: [navigation_count]struct { page: nav.Route, section: ?[]const u8, visible: bool, focused: bool, active: bool, bounds: @TypeOf(self.bounds(self.heading.as(gtk.Widget))) } = undefined;
        for (&links, 0..) |*link, i| {
            const item = &self.links[(if (self.narrow) @as(usize, navigation_count) else 0) + i];
            link.* = .{ .page = item.target.page, .section = item.target.section, .visible = item.button.as(gtk.Widget).getVisible() != 0, .focused = self.window.getFocus() == item.button.as(gtk.Widget), .active = item.button.getActive() != 0, .bounds = self.bounds(item.button.as(gtk.Widget)) };
        }
        var shortcut_bounds: [4]@TypeOf(self.bounds(self.heading.as(gtk.Widget))) = undefined;
        for (&shortcut_bounds, 0..) |*rect, i| rect.* = self.bounds(self.shortcut_buttons[if (self.narrow) @as(usize, 1) else 0][i].as(gtk.Widget));
        const ResultProbe = struct { id: []const u8, label: []const u8, route: nav.Route, section: ?[]const u8, kind: search_index.Kind, focused: bool, bounds: @TypeOf(self.bounds(self.heading.as(gtk.Widget))) };
        var search_results: std.ArrayList(ResultProbe) = .empty;
        defer search_results.deinit(alloc);
        const result_copy: usize = if (self.narrow) 1 else 0;
        for (self.search_hits[0..self.search_hit_count], 0..) |hit, i| {
            const button = self.result_buttons[result_copy][i].as(gtk.Widget);
            try search_results.append(alloc, .{ .id = hit.id, .label = hit.label, .route = hit.route, .section = hit.section, .kind = hit.kind, .focused = self.window.getFocus() == button, .bounds = self.bounds(button) });
        }
        const ControlProbe = struct { field: []const u8, focused: bool, enabled: bool = true, visible: bool = true, selected: ?bool = null, text: ?[]const u8 = null, bounds: @TypeOf(self.bounds(self.heading.as(gtk.Widget))) };
        var controls: std.ArrayList(ControlProbe) = .empty;
        const focus = self.window.getFocus();
        const search_entry = self.search_entries[if (self.narrow) @as(usize, 1) else 0].as(gtk.Widget);
        if (self.assistant_view) |view| if (self.target.page == .assistant) {
            inline for (.{ "model_options", "runtime_options", "engines_section", "resources_section" }) |name| {
                const section = @field(view, name);
                const widget = section.expander.getLabelWidget().?;
                try controls.append(alloc, .{ .field = "assistant." ++ name, .focused = focus == widget, .selected = section.expander.getExpanded() != 0, .text = std.mem.span(section.summary.getText()), .bounds = self.bounds(widget) });
            }
            for (view.compute_mode.buttons, 0..) |check, i| try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "assistant.compute.{d}", .{i}), .focused = focus == check.as(gtk.Widget), .selected = check.getActive() != 0, .enabled = check.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(check.as(gtk.Widget)) });
            if (view.comparison) |comparison| {
                const toggle = comparison.expander.getLabelWidget().?;
                try controls.append(alloc, .{ .field = "benchmark.open", .focused = focus == toggle, .bounds = self.bounds(toggle) });
                inline for (.{ "start", "stop_start", "download", "cancel_button", "skip_button", "refresh", "export_button", "delete_button", "mode", "detail", "sort", "history" }) |name| {
                    const widget = @field(comparison, name).as(gtk.Widget);
                    try controls.append(alloc, .{ .field = "benchmark." ++ name, .focused = focus == widget, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
                }
                for (comparison.candidates, 0..) |check, i| try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "benchmark.model.{d}", .{i}), .selected = check.getActive() != 0, .focused = focus == check.as(gtk.Widget), .enabled = check.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(check.as(gtk.Widget)) });
                for (comparison.row_controls.items) |row| {
                    try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "benchmark.use.{d}", .{row.index}), .focused = focus == row.use.as(gtk.Widget), .enabled = row.use.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(row.use.as(gtk.Widget)) });
                    try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "benchmark.show.{d}", .{row.index}), .focused = focus == row.show.as(gtk.Widget), .enabled = row.show.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(row.show.as(gtk.Widget)) });
                }
                try controls.append(alloc, .{ .field = "benchmark.status", .focused = false, .text = std.mem.span(comparison.status.getText()), .bounds = self.bounds(comparison.status.as(gtk.Widget)) });
                try controls.append(alloc, .{ .field = "benchmark.samples", .focused = false, .text = std.mem.span(comparison.details.getText()), .bounds = self.bounds(comparison.details.as(gtk.Widget)) });
            }
            inline for (.{ "enabled", "model", "custom", "endpoint", "provider", "provider_kind", "engine_id", "read_pages", "runtime_source", "runtime_path", "compute_mode", "backend", "device", "fallback", "layers", "gpu_memory", "threads", "context", "tokens" }) |name| {
                const widget = @field(view, name).as(gtk.Widget);
                try controls.append(alloc, .{ .field = "assistant." ++ name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .bounds = self.bounds(widget) });
            }
            inline for (.{ "enable_summary", "runtime_summary", "model_status", "runtime_status", "provider_status" }) |name| {
                const label = @field(view, name);
                try controls.append(alloc, .{ .field = "assistant." ++ name, .focused = false, .visible = label.as(gtk.Widget).getMapped() != 0, .text = std.mem.span(label.getText()), .bounds = self.bounds(label.as(gtk.Widget)) });
            }
            inline for (.{ "download", "verify", "remove", "test_provider", "store_key", "remove_key", "discover", "runtime_check", "benchmark", "setup_runtime" }, 0..) |name, i| {
                const widget = view.buttons[i].as(gtk.Widget);
                try controls.append(alloc, .{ .field = "assistant." ++ name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
        };
        if (self.preferences_view) |view| {
            const widgets = [_]*gtk.Widget{ view.mode.widget(), view.variant.as(gtk.Widget), view.source.as(gtk.Widget), view.entries[0].as(gtk.Widget), view.entries[1].as(gtk.Widget), view.entries[2].as(gtk.Widget), view.entries[3].as(gtk.Widget), view.font.dropdown.as(gtk.Widget), view.font_size.as(gtk.Widget), view.fit.as(gtk.Widget), view.density.as(gtk.Widget), view.motion.as(gtk.Widget), view.choose.as(gtk.Widget), view.raw_view.as(gtk.Widget), self.save.as(gtk.Widget), self.discard.as(gtk.Widget), self.merge_button.as(gtk.Widget) };
            for (widgets, [_][]const u8{ "mode", "variant", "source", "gtk_name", "seed", "wallpaper", "color", "font", "font_size", "fit", "density", "motion", "choose", "raw", "apply", "discard", "merge" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .bounds = self.bounds(widget) });
            }
        }
        if (self.preferences_view) |view| {
            for (view.mode.buttons, [_][]const u8{ "mode.static", "mode.dynamic", "mode.gtk", "mode.package" }) |button, name| {
                const widget = button.as(gtk.Widget);
                try controls.append(alloc, .{ .field = name, .focused = focus == widget, .enabled = widget.isSensitive() != 0, .selected = button.getActive() != 0, .bounds = self.bounds(widget) });
            }
            for ([_]@import("preferences_view.zig").Section{ view.image_section, view.text_section, view.night_section, view.qt_section, view.profiles_section, view.themes_section, view.login_section, view.share_section }, [_][]const u8{ "image", "text", "night", "qt", "profiles", "themes", "login", "share" }) |section, name| {
                try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "appearance.section.{s}", .{name}), .focused = focus == section.expander.as(gtk.Widget), .enabled = section.expander.as(gtk.Widget).isSensitive() != 0, .selected = section.expander.getExpanded() != 0, .text = std.mem.span(section.summary.getText()), .bounds = self.bounds(section.expander.getLabelWidget().?) });
            }
            try controls.append(alloc, .{ .field = "bar.section.desktop", .focused = focus == view.desktop_section.expander.as(gtk.Widget), .enabled = view.desktop_section.expander.as(gtk.Widget).isSensitive() != 0, .selected = view.desktop_section.expander.getExpanded() != 0, .text = std.mem.span(view.desktop_section.summary.getText()), .bounds = self.bounds(view.desktop_section.expander.getLabelWidget().?) });
            try controls.append(alloc, .{ .field = "appearance.preview", .focused = false, .text = std.mem.span(view.desktop_preview.status.getText()), .bounds = self.bounds(view.desktop_preview.root.as(gtk.Widget)) });
            const provider_widget = view.background_provider.as(gtk.Widget);
            try controls.append(alloc, .{ .field = "background.provider", .focused = if (focus) |f| f == provider_widget or f.isAncestor(provider_widget) != 0 else false, .enabled = provider_widget.isSensitive() != 0, .selected = view.background_provider.getSelected() == 1, .bounds = self.bounds(provider_widget) });
            const status_widget = view.background_status.as(gtk.Widget);
            try controls.append(alloc, .{ .field = "background.status", .focused = false, .visible = status_widget.getMapped() != 0, .text = std.mem.span(view.background_status.getText()), .bounds = self.bounds(status_widget) });
            const retry_widget = view.background_retry.as(gtk.Widget);
            try controls.append(alloc, .{ .field = "background.retry", .focused = if (focus) |f| f == retry_widget else false, .enabled = retry_widget.isSensitive() != 0, .visible = retry_widget.getMapped() != 0, .bounds = self.bounds(retry_widget) });
            for ([_]*gtk.Widget{ view.desktop_enabled.as(gtk.Widget), view.desktop_hidden.as(gtk.Widget), view.desktop_output.as(gtk.Widget), view.desktop_size.as(gtk.Widget), view.desktop_arrangement.as(gtk.Widget) }, [_][]const u8{ "desktop_enabled", "desktop_hidden", "desktop_output", "desktop_size", "desktop_arrangement" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .bounds = self.bounds(widget), .enabled = widget.isSensitive() != 0 });
            }
            if (self.target.page == .accessibility) {
                try controls.append(alloc, .{ .field = "accessibility.section.osk", .focused = focus == view.osk_section.expander.as(gtk.Widget), .enabled = view.osk_section.expander.as(gtk.Widget).isSensitive() != 0, .selected = view.osk_section.expander.getExpanded() != 0, .text = std.mem.span(view.osk_section.summary.getText()), .bounds = self.bounds(view.osk_section.expander.getLabelWidget().?) });
                for ([_]*gtk.Widget{ view.osk_enabled.as(gtk.Widget), view.osk_auto_show.as(gtk.Widget), view.osk_size.as(gtk.Widget), view.osk_number_row.as(gtk.Widget), view.osk_follow_layout.as(gtk.Widget) }, [_][]const u8{ "osk_enabled", "osk_auto_show", "osk_size", "osk_number_row", "osk_follow_layout" }) |widget, name| {
                    try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .bounds = self.bounds(widget), .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0 });
                }
            }
            for ([_]*gtk.Widget{ view.night_enabled.as(gtk.Widget), view.night_temperature.as(gtk.Widget), view.night_schedule.as(gtk.Widget), view.night_times[0].as(gtk.Widget), view.night_times[1].as(gtk.Widget), view.night_times[2].as(gtk.Widget), view.night_times[3].as(gtk.Widget) }, [_][]const u8{ "night_enabled", "night_temperature", "night_schedule", "night_start_hour", "night_start_minute", "night_end_hour", "night_end_minute" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
            try controls.append(alloc, .{ .field = "sync_borders", .focused = if (focus) |f| f == view.sync_borders.as(gtk.Widget) else false, .bounds = self.bounds(view.sync_borders.as(gtk.Widget)) });
            for ([_]*gtk.Widget{ view.login_editor.sync.as(gtk.Widget), view.greeter_sync.current.as(gtk.Widget) }, [_][]const u8{ "greeter_sync", "greeter_sync.current" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .bounds = self.bounds(widget) });
            }
            for ([_]*gtk.Widget{ view.login_editor.apply.as(gtk.Widget), view.login_editor.choose.as(gtk.Widget), view.login_editor.opacity.as(gtk.Widget) }, [_][]const u8{ "login.apply", "login.choose_image", "login.opacity" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .bounds = self.bounds(widget) });
            }
            for ([_]*gtk.Widget{view.login_editor.follow_opacity.as(gtk.Widget)}, [_][]const u8{"login.follow_opacity"}) |widget, name| {
                const toggle = object.ext.cast(gtk.Switch, widget).?;
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .selected = toggle.getActive() != 0, .bounds = self.bounds(widget) });
            }
            for ([_]*gtk.DropDown{ view.login_editor.background, view.login_editor.theme, view.login_editor.fit }, [_][]const u8{ "login.background", "login.theme", "login.fit" }) |dropdown, name| {
                const widget = dropdown.as(gtk.Widget);
                const list = object.ext.cast(gtk.StringList, dropdown.getModel().?).?;
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .text = std.mem.span(list.getString(dropdown.getSelected())), .bounds = self.bounds(widget) });
            }
            for ([_]*gtk.Entry{ view.login_editor.color, view.login_editor.gtk_name }, [_][]const u8{ "login.color", "login.gtk_name" }) |entry, name| {
                const widget = entry.as(gtk.Widget);
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .visible = widget.getMapped() != 0, .text = std.mem.span(entry.as(gtk.Editable).getText()), .bounds = self.bounds(widget) });
            }
            try controls.append(alloc, .{ .field = "login.preview", .focused = false, .text = std.mem.span(view.login_editor.preview.status.getText()), .bounds = self.bounds(view.login_editor.preview.root.as(gtk.Widget)) });
            for ([_]*gtk.Widget{ view.slideshow_enabled.as(gtk.Widget), view.slideshow_folder.as(gtk.Widget), view.slideshow_choose.as(gtk.Widget), view.slideshow_interval.as(gtk.Widget), view.slideshow_order.as(gtk.Widget), view.slideshow_transition.as(gtk.Widget), view.slideshow_duration.as(gtk.Widget) }, [_][]const u8{ "slideshow_enabled", "slideshow_folder", "slideshow_choose", "slideshow_interval", "slideshow_order", "slideshow_transition", "slideshow_duration" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
            for ([_][]const @import("themes_view.zig").Control{ view.themes.controls.items, view.themes.row_controls.items }) |bindings| for (bindings) |binding| {
                const entry_text: ?[]const u8 = blk: {
                    const palette_editor = view.themes.palette_editor;
                    for ([_]*gtk.Entry{ palette_editor.title, palette_editor.slug, palette_editor.colors[0], palette_editor.colors[1], palette_editor.colors[2] }) |entry| if (binding.widget == entry.as(gtk.Widget)) break :blk std.mem.span(entry.as(gtk.Editable).getText());
                    break :blk null;
                };
                try controls.append(alloc, .{ .field = binding.id, .focused = if (focus) |f| f == binding.widget or f.isAncestor(binding.widget) != 0 else false, .enabled = binding.widget.isSensitive() != 0, .text = entry_text, .bounds = self.bounds(binding.widget) });
            };
            for ([_]*gtk.Widget{ view.profiles.enabled.as(gtk.Widget), view.profiles.defaults.as(gtk.Widget), view.profiles.source.as(gtk.Widget), view.profiles.seed.as(gtk.Widget) }, [_][]const u8{ "applications.enabled", "applications.defaults", "applications.source", "applications.seed" }) |widget, name| {
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
            for (std.enums.values(@import("pearl-themes").matugen_profiles.Application), 0..) |application, i| {
                for ([_]*gtk.Widget{ view.profiles.modes[i].as(gtk.Widget), view.profiles.pickers[i].as(gtk.Widget) }, [_][]const u8{ "mode", "profile" }) |widget, name| {
                    try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "applications.{s}.{s}", .{ @tagName(application), name }), .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
                }
            }
            for (view.profiles.group_expanders, 0..) |expander, i| {
                const widget = expander.getLabelWidget().?;
                try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "applications.group.{d}", .{i}), .focused = focus == widget, .enabled = widget.isSensitive() != 0, .visible = widget.getVisible() != 0, .selected = expander.getExpanded() != 0, .bounds = self.bounds(widget) });
            }
            for ([_]*gtk.Widget{ view.qt_enabled.as(gtk.Widget), view.qt_retry.as(gtk.Widget), view.qt_review.as(gtk.Widget), view.qt_reapply.as(gtk.Widget), view.qt_kde.as(gtk.Widget) }, [_][]const u8{ "qt_enabled", "qt_retry", "qt_review", "qt_reapply", "qt_kde" }) |widget, name|
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .bounds = self.bounds(widget) });
            for ([_]*gtk.Widget{view.clock_12h.as(gtk.Widget)}, [_][]const u8{"login.clock_12h"}) |widget, name|
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .bounds = self.bounds(widget) });
            for ([_]*gtk.Widget{ view.share_export.as(gtk.Widget), view.share_import.as(gtk.Widget) }, [_][]const u8{ "appearance.share_export", "appearance.share_import" }) |widget, name|
                try controls.append(alloc, .{ .field = name, .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            try controls.append(alloc, .{ .field = "appearance.share_status", .focused = false, .text = std.mem.span(view.share_status.getText()), .bounds = self.bounds(view.share_status.as(gtk.Widget)) });
        }
        if (self.accessibility_view) |view| if (self.target.page == .accessibility) {
            const StatusBinding = struct { id: []const u8, widget: *gtk.Widget };
            for (view.screen_reader_controls) |binding| {
                const label = object.ext.cast(gtk.Label, binding.widget);
                try controls.append(alloc, .{ .field = binding.id, .focused = if (focus) |f| f == binding.widget or f.isAncestor(binding.widget) != 0 else false, .visible = binding.widget.getMapped() != 0, .text = if (label) |item| std.mem.span(item.getText()) else null, .bounds = self.bounds(binding.widget) });
            }
            const statuses = [_]StatusBinding{
                .{ .id = "colorblind.status", .widget = view.colorblind_status.as(gtk.Widget) },
                .{ .id = "colorblind.display_hint", .widget = view.colorblind_display_hint.as(gtk.Widget) },
                .{ .id = "colorblind.override_hint", .widget = view.colorblind_override_hint.as(gtk.Widget) },
                .{ .id = "osk.status", .widget = view.osk_status.as(gtk.Widget) },
                .{ .id = "screen_reader.lifecycle", .widget = view.screen_reader_lifecycle.as(gtk.Widget) },
                .{ .id = "speech.status", .widget = view.speech_status.as(gtk.Widget) },
                .{ .id = "speech.config", .widget = view.speech_config.as(gtk.Widget) },
                .{ .id = "speech.source", .widget = view.speech_source.as(gtk.Widget) },
                .{ .id = "speech.install_hint", .widget = view.speech_install_hint.as(gtk.Widget) },
                .{ .id = "speech.pending", .widget = view.speech_pending.as(gtk.Widget) },
                .{ .id = "speech.error", .widget = view.speech_error.as(gtk.Widget) },
                .{ .id = "speech.test_status", .widget = view.speech_test_status.as(gtk.Widget) },
                .{ .id = "speech.draft_status", .widget = view.speech_draft_status.as(gtk.Widget) },
            };
            for (statuses) |status| {
                try controls.append(alloc, .{ .field = status.id, .focused = false, .visible = status.widget.getMapped() != 0, .text = if (object.ext.cast(gtk.Label, status.widget)) |label| std.mem.span(label.getText()) else null, .bounds = self.bounds(status.widget) });
            }
            for (view.speech_controls) |binding| {
                try controls.append(alloc, .{ .field = binding.id, .focused = if (focus) |f| f == binding.widget or f.isAncestor(binding.widget) != 0 else false, .enabled = binding.widget.isSensitive() != 0, .visible = binding.widget.getMapped() != 0, .text = if (object.ext.cast(gtk.DropDown, binding.widget)) |dropdown| @import("accessibility_view.zig").speechDropdownValue(dropdown) else null, .bounds = self.bounds(binding.widget) });
            }
            const cards = [_]StatusBinding{
                .{ .id = "accessibility.section.colorblind", .widget = view.colorblind_card.as(gtk.Widget) },
                .{ .id = "accessibility.section.screen_reader", .widget = view.screen_reader_card.as(gtk.Widget) },
                .{ .id = "accessibility.section.speech", .widget = view.speech_card.as(gtk.Widget) },
            };
            for (cards) |card_binding| try controls.append(alloc, .{ .field = card_binding.id, .focused = false, .visible = card_binding.widget.getMapped() != 0, .bounds = self.bounds(card_binding.widget) });
        };
        if (self.plugins_view) |view| if (self.target.page == .plugins) {
            inline for (.{ "refresh", "search", "filter", "next", "previous" }) |name| {
                const widget = @field(view, name).as(gtk.Widget);
                try controls.append(alloc, .{ .field = "plugins." ++ name, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
        };
        if (self.plugins_view) |view| if (self.target.page == .plugins) for (view.rows.items) |row| {
            inline for (.{ "expand", "enabled", "activity", "overlay", "mode", "output", "x", "y", "width", "height", "interactive", "locked", "fullscreen", "diagnostic_expander" }) |name| {
                const widget = @field(row, name).as(gtk.Widget);
                try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ row.info.id, name }), .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
        };
        if (self.plugins_view) |view| if (self.target.page == .plugins) for (view.rows.items) |row| {
            for (row.actions, [_][]const u8{ "approve", "bar", "retry", "preview", "reset" }) |button, name| {
                const widget = button.as(gtk.Widget);
                try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ row.info.id, name }), .focused = if (focus) |f| f == widget else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
        };
        if (self.preference_pages[0]) |view| if (view.presets) |picker| {
            for (picker.controls.items) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |f| f == control.widget or f.isAncestor(control.widget) != 0 else false, .enabled = control.widget.isSensitive() != 0, .selected = if (object.ext.cast(gtk.CheckButton, control.widget)) |check| check.getActive() != 0 else null, .text = if (object.ext.cast(gtk.Label, control.widget)) |label| std.mem.span(label.getText()) else null, .bounds = self.bounds(control.widget) });
            };
        };
        if (self.preference_pages[0]) |view| if (view.bar) |bar| {
            if (bar.repair.as(gtk.Widget).getMapped() != 0) try controls.append(alloc, .{ .field = "bar.repair", .focused = focus == bar.repair.as(gtk.Widget), .enabled = true, .bounds = self.bounds(bar.repair.as(gtk.Widget)) });
            for ([_][]const @import("bar_view.zig").Control{ bar.controls.items, bar.menu_controls.items }) |list| for (list) |control| {
                if (control.widget.getMapped() != 0) try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |f| f == control.widget or f.isAncestor(control.widget) != 0 else false, .enabled = control.widget.isSensitive() != 0, .bounds = self.bounds(control.widget), .selected = if (object.ext.cast(gtk.CheckButton, control.widget)) |choice| choice.getActive() != 0 else null, .text = if (object.ext.cast(gtk.Label, control.widget)) |label| std.mem.span(label.getText()) else null });
            };
        };
        if (self.preference_pages[0]) |view| if (view.launchers) |launchers| {
            const header = launchers.expander.getLabelWidget().?;
            if (header.getMapped() != 0) try controls.append(alloc, .{ .field = "launchers.expand", .focused = false, .bounds = self.bounds(header) });
            for (launchers.controls.items) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = focus == control.widget, .enabled = control.widget.isSensitive() != 0, .bounds = self.bounds(control.widget) });
            };
        };
        for (self.preference_pages) |item| if (item) |view| for (view.fields) |field| {
            if (field.slider) |slider| if (slider.as(gtk.Widget).getMapped() != 0) {
                const suffix = ".percent";
                const base = if (std.mem.endsWith(u8, field.spec.path, suffix)) field.spec.path[0 .. field.spec.path.len - suffix.len] else field.spec.path;
                try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "{s}.slider", .{base}), .focused = slider.as(gtk.Widget).hasFocus() != 0, .bounds = self.bounds(slider.as(gtk.Widget)) });
            };
            if (field.widget.getMapped() != 0) try controls.append(alloc, .{ .field = field.spec.path, .focused = if (focus) |f| f == field.widget or f.isAncestor(field.widget) != 0 else false, .bounds = self.bounds(field.widget) });
        };
        if (self.notification_filters) |view| {
            for ([_][]const @import("notification_filters_view.zig").Control{view.controls.items}) |group| for (group) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |f| f == control.widget or f.isAncestor(control.widget) != 0 else false, .enabled = control.widget.getSensitive() != 0, .bounds = self.bounds(control.widget) });
            };
        }
        if (self.default_apps_view) |view| for (view.rows) |*row| {
            try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "defaults.{s}", .{@tagName(row.spec.category)}), .focused = if (focus) |f| f == row.dropdown.as(gtk.Widget) or f.isAncestor(row.dropdown.as(gtk.Widget)) != 0 else false, .enabled = row.dropdown.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(row.dropdown.as(gtk.Widget)) });
        };
        if (self.accounts_view) |view| {
            const pairs = [_]struct { id: [:0]const u8, widget: ?*gtk.Widget }{
                .{ .id = "users.name", .widget = if (view.name_entry) |entry| entry.as(gtk.Widget) else null },
                .{ .id = "users.name.save", .widget = if (view.name_save) |button| button.as(gtk.Widget) else null },
                .{ .id = "users.avatar", .widget = if (view.avatar_button) |button| button.as(gtk.Widget) else null },
                .{ .id = "users.password", .widget = if (view.password_button) |button| button.as(gtk.Widget) else null },
                .{ .id = "users.add", .widget = if (view.add_button) |button| button.as(gtk.Widget) else null },
                .{ .id = "users.retry", .widget = if (view.retry_button) |button| button.as(gtk.Widget) else null },
                .{ .id = "users.enable", .widget = if (view.enable_button) |button| button.as(gtk.Widget) else null },
            };
            for (pairs) |pair| {
                const widget = pair.widget orelse continue;
                if (widget.getMapped() == 0) continue;
                try controls.append(alloc, .{ .field = pair.id, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
            const dialog_pairs: []const struct { id: [:0]const u8, widget: ?*gtk.Widget } = switch (view.dialog_kind) {
                .add => if (view.add_dialog) |binding| &.{
                    .{ .id = "users.add.name", .widget = binding.name.as(gtk.Widget) },
                    .{ .id = "users.add.username", .widget = binding.username.as(gtk.Widget) },
                    .{ .id = "users.add.password", .widget = binding.pw.as(gtk.Widget) },
                    .{ .id = "users.add.confirm", .widget = binding.pw2.as(gtk.Widget) },
                    .{ .id = "users.dialog.accept", .widget = if (view.accept_button) |button| button.as(gtk.Widget) else null },
                } else &.{},
                .user => if (view.user_dialog) |binding| &.{
                    .{ .id = "users.dialog.type", .widget = binding.combo.as(gtk.Widget) },
                    .{ .id = "users.dialog.locked", .widget = binding.locked.as(gtk.Widget) },
                    .{ .id = "users.dialog.reset", .widget = binding.reset_button.as(gtk.Widget) },
                    .{ .id = "users.dialog.remove", .widget = binding.remove_button.as(gtk.Widget) },
                    .{ .id = "users.dialog.accept", .widget = if (view.accept_button) |button| button.as(gtk.Widget) else null },
                } else &.{},
                .reset => &.{
                    .{ .id = "users.reset.password", .widget = if (view.secrets[0]) |entry| entry.as(gtk.Widget) else null },
                    .{ .id = "users.reset.confirm", .widget = if (view.secrets[1]) |entry| entry.as(gtk.Widget) else null },
                    .{ .id = "users.dialog.accept", .widget = if (view.accept_button) |button| button.as(gtk.Widget) else null },
                },
                .remove => &.{
                    .{ .id = "users.remove.delete", .widget = if (view.remove_delete) |check| check.as(gtk.Widget) else null },
                    .{ .id = "users.dialog.accept", .widget = if (view.accept_button) |button| button.as(gtk.Widget) else null },
                },
                else => &.{},
            };
            for (dialog_pairs) |pair| {
                const widget = pair.widget orelse continue;
                if (widget.getMapped() == 0) continue;
                try controls.append(alloc, .{ .field = pair.id, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
            for (view.row_buttons.items) |row| {
                if (row.button.as(gtk.Widget).getMapped() == 0) continue;
                try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "users.row.{s}", .{row.username}), .focused = if (focus) |f| f == row.button.as(gtk.Widget) or f.isAncestor(row.button.as(gtk.Widget)) != 0 else false, .enabled = true, .bounds = self.bounds(row.button.as(gtk.Widget)) });
            }
        }
        if (self.live_pages[@backingInt(self.target.page)]) |view| for (view.bindings.items) |binding| {
            try controls.append(alloc, .{ .field = binding.id, .focused = if (focus) |f| f == binding.widget or f.isAncestor(binding.widget) != 0 else false, .bounds = self.bounds(binding.widget) });
        };
        if (self.live_pages[@backingInt(self.target.page)]) |view| if (view.sound_view) |sound| {
            for (sound.controls.items) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |f| f == control.widget or f.isAncestor(control.widget) != 0 else false, .enabled = control.widget.isSensitive() != 0, .bounds = self.bounds(control.widget) });
            };
        };
        if (self.live_pages[@backingInt(self.target.page)]) |view| if (view.power_view) |power| {
            for (power.controls.items) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |f| f == control.widget or f.isAncestor(control.widget) != 0 else false, .enabled = control.widget.isSensitive() != 0, .bounds = self.bounds(control.widget) });
            };
        };
        if (self.live_pages[@backingInt(self.target.page)]) |view| if (view.network_view) |network| {
            inline for (.{ .{ "network/radio", network.radio.as(gtk.Widget) }, .{ "network/refresh", network.refresh.as(gtk.Widget) }, .{ "network/adapter", network.selector.as(gtk.Widget) }, .{ "network/saved", network.saved.as(gtk.Widget) } }) |item| {
                const widget = item[1];
                if (widget.getMapped() != 0) try controls.append(alloc, .{ .field = item[0], .focused = focus == widget, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            }
            for (network.rows) |maybe| if (maybe) |row| {
                const widget = row.button.as(gtk.Widget);
                if (widget.getMapped() != 0) try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "network:{s}", .{row.key.slice()}), .focused = focus == widget, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
            };
        };
        if (self.target.page == .aqueous or self.target.page == .advanced or self.target.page == .accessibility) if (self.aqueous_view) |view| {
            if (view.issue_button.as(gtk.Widget).getMapped() != 0) try controls.append(alloc, .{ .field = "aqueous.issue", .focused = false, .bounds = self.bounds(view.issue_button.as(gtk.Widget)) });
            for (view.editors.items) |field| if (field.widget.getMapped() != 0) {
                const id = @import("../config/aqueous_model.zig").str(@import("../config/aqueous_model.zig").get(field.field, "id"));
                try controls.append(alloc, .{ .field = id, .focused = if (focus) |f| f == field.widget or f.isAncestor(field.widget) != 0 else false, .enabled = field.widget.isSensitive() != 0, .bounds = self.bounds(field.widget) });
                if (field.record) |record| try controls.append(alloc, .{ .field = try std.fmt.allocPrint(alloc, "record:{s}", .{id}), .focused = false, .bounds = self.bounds(record.as(gtk.Widget)) });
            };
            if (view.rules_view) |rules| for (rules.controls.items) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |widget| widget == control.widget else false, .enabled = control.widget.isSensitive() != 0, .bounds = self.bounds(control.widget) });
            };
            for (view.display_controls.items) |control| if (control.widget.getMapped() != 0) {
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |widget| widget == control.widget or widget.isAncestor(control.widget) != 0 else false, .enabled = control.widget.getSensitive() != 0, .bounds = self.bounds(control.widget) });
            };
            for (view.layout.controls.items) |control| if (control.widget.getMapped() != 0) {
                const widget = control.widget;
                try controls.append(alloc, .{ .field = control.id, .focused = if (focus) |f| f == widget or f.isAncestor(widget) != 0 else false, .enabled = widget.isSensitive() != 0, .selected = if (object.ext.cast(gtk.ToggleButton, widget)) |b| b.getActive() != 0 else if (object.ext.cast(gtk.CheckButton, widget)) |b| b.getActive() != 0 else false, .bounds = self.bounds(widget) });
            };
            for (view.draft_buttons, [_][]const u8{ "aqueous.discard", "aqueous.rebase" }) |button, id| if (button.as(gtk.Widget).getMapped() != 0) {
                try controls.append(alloc, .{ .field = id, .focused = false, .enabled = button.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(button.as(gtk.Widget)) });
            };
            for (view.buttons, [_][]const u8{ "aqueous.refresh", "aqueous.validate", "aqueous.apply" }) |button, id| if (button.as(gtk.Widget).getMapped() != 0) {
                try controls.append(alloc, .{ .field = id, .focused = false, .enabled = button.as(gtk.Widget).isSensitive() != 0, .bounds = self.bounds(button.as(gtk.Widget)) });
            };
        };
        if (self.target.page == .advanced) if (self.defaults_button) |button| {
            const widget = button.as(gtk.Widget);
            try controls.append(alloc, .{ .field = "advanced.restore_defaults", .focused = focus == widget, .enabled = widget.isSensitive() != 0, .bounds = self.bounds(widget) });
        };
        defer controls.deinit(alloc);
        const editor_state = .{ .ready = self.editor.ready, .online = self.editor.online, .recovery = self.editor.recovery, .state = self.editor.state, .local = self.editor.local != null, .upload = self.editor.upload, .download = self.editor.download, .error_code = self.editor.error_code.slice(), .validation = self.editor.validation.slice(), .export_error = self.editor.export_error.slice(), .bytes = self.editor.text().len, .sha256 = @import("editor_protocol.zig").digest(self.editor.text())[0..], .picker = if (self.preferences_view) |view| view.picker != null else false, .folder_picker = if (self.preferences_view) |view| view.folder_picker != null else false, .share_picker = if (self.preferences_view) |view| view.share_picker != null else false, .preview = if (self.preferences_view) |view| view.preview_ready else false, .close_dialog = self.close_dialog != null, .defaults_dialog = self.defaults_dialog != null, .can_apply = self.save.as(gtk.Widget).getSensitive() != 0, .can_edit = self.editor.editable() };
        const focus_name = if (focus == self.heading_anchor) "heading" else blk: {
            for (&self.links) |*link| if (focus == link.button.as(gtk.Widget)) break :blk if (link.target.section) |section| try std.fmt.allocPrint(alloc, "aqueous:{s}", .{section}) else link.target.page.id();
            break :blk "body";
        };
        var bar_groups: [3][]const u8 = .{ "", "", "" };
        const plugins_state = if (self.plugins_view) |view| try view.diagnostic(alloc) else null;
        if (self.preference_pages[0]) |view| if (view.bar) |bar| {
            for (bar.group_titles, 0..) |group_title, i| if (group_title) |label| {
                bar_groups[i] = std.mem.span(label.getText());
            };
        };
        return std.json.Stringify.valueAlloc(alloc, .{ .plugins = plugins_state, .assistant_state = if (self.assistant_view) |view| view.diagnostic() else null, .window_rules = if (self.aqueous_view) |view| if (view.rules_view) |rules| try rules.diagnostic(alloc) else null else null, .notification_filters = if (self.notification_filters) |view| try view.diagnostic(alloc) else null, .launcher_icon_picker = if (self.preference_pages[0]) |view| if (view.bar) |bar| bar.picker != null else false else false, .bar_groups = bar_groups, .links = links, .shortcuts = shortcut_bounds, .controls = controls.items, .editor = editor_state, .theme_busy = self.editor.theme_busy, .theme_status = if (self.preferences_view) |view| std.mem.span(view.themes.status.getText()) else "", .service_prompt = if (self.live_pages[@backingInt(self.target.page)]) |view| view.prompt != null else false, .aqueous = .{ .online = self.aqueous.online, .ready = self.aqueous.ready, .recovery = self.aqueous.recovery, .dirty = self.aqueous.dirty, .version = self.aqueous.version, .revision = self.aqueous.server_revision, .backend_version = self.aqueous.server_version, .mode = self.aqueous.mode, .phase = self.aqueous.phase, .busy = self.aqueous.job != null, .receipt_pending = self.aqueous.pending_receipt, .recording = self.aqueous.recording, .shared_focus = if (self.aqueous_view) |view| view.sharedFocus() else "", .shared_review = if (self.aqueous_view) |view| view.shared_dialog != null else false, .display_changes = if (self.aqueous_view) |view| view.display_changes else 0, .display_blocked = if (self.aqueous_view) |view| view.display_blocked else false, .fields = if (self.aqueous_view) |view| view.editors.items.len else 0, .err = if (self.aqueous.err) |err| @errorName(err) else null, .detail = std.mem.sliceTo(&self.aqueous.detail, 0) }, .users_dialog = if (self.accounts_view) |view| @tagName(view.dialog_kind) else "none", .users_status = if (self.accounts_view) |view| std.mem.span(view.status.getText()) else "", .users_password_state = @tagName(self.editor.password_state), .user_password_cap = self.editor.client.capabilities.user_password, .greeter_sync_status = if (self.preferences_view) |view| std.mem.span(view.greeter_sync.status.getText()) else "", .footer_text = std.mem.span(self.footer_text.getText()), .widget_focus = @import("../desktop/aqueous_settings.zig").ViewFor(@import("aqueous_editor.zig").Editor).focusName(self.window), .focus = focus_name, .active = self.window.isActive() != 0, .key_events = self.key_events, .header_bounds = self.bounds(if (self.heading_anchor.getVisible() != 0) self.heading.as(gtk.Widget) else self.stack.as(gtk.Widget)), .footer_bounds = self.bounds(self.footer.as(gtk.Widget)), .body_bounds = self.bounds(page.scroll.as(gtk.Widget)), .retry_bounds = self.bounds(self.retry_button.as(gtk.Widget)), .navigation_bounds = self.bounds(self.nav_scrolls[if (self.narrow) @as(usize, 1) else 0].as(gtk.Widget)), .sections_bounds = self.bounds(self.sections.as(gtk.Widget)), .nav_search = std.mem.sliceTo(&self.nav_search, 0), .search_results = search_results.items, .search_bounds = self.bounds(search_entry), .search_focused = focus == search_entry or (focus != null and focus.?.isAncestor(search_entry) != 0), .pid = std.os.linux.getpid(), .page = self.target.page, .section = self.target.section, .connected = self.connected, .fixture = self.fixture, .narrow = self.narrow, .width = self.window.as(gtk.Widget).getWidth(), .height = self.window.as(gtk.Widget).getHeight(), .visible = self.window.as(gtk.Widget).getVisible() != 0, .scroll = page.scroll.getVadjustment().getValue(), .heading = std.mem.span(self.heading.getText()), .status = std.mem.span(self.status.getText()), .style = self.style_mode, .appearance_updates = self.appearance_updates, .activation_contexts = self.activation_contexts, .sections_open = self.popover.as(gtk.Widget).getVisible() != 0 }, .{});
    }
};
/// Keeps the heading clear of the window controls without raising the window's minimum width.
fn besideControls(child: *gtk.Widget) *gtk.Widget {
    const Layout = struct {
        fn trailing(host: *gtk.Widget) c_int {
            return if (host.hasCssClass("settings-heading-beside") != 0) 112 else 0;
        }
        fn width(host: *gtk.Widget, inner: *gtk.Widget, available: c_int) c_int {
            var minimum: c_int = 0;
            inner.measure(.horizontal, -1, &minimum, null, null, null);
            return @max(minimum, available - trailing(host));
        }
        fn mode(_: *gtk.Widget) callconv(.c) gtk.SizeRequestMode {
            return .height_for_width;
        }
        fn measure(host: *gtk.Widget, orientation: gtk.Orientation, for_size: c_int, minimum: *c_int, natural: *c_int, minimum_baseline: *c_int, natural_baseline: *c_int) callconv(.c) void {
            minimum.* = 0;
            natural.* = 0;
            minimum_baseline.* = -1;
            natural_baseline.* = -1;
            const inner = host.getFirstChild() orelse return;
            if (inner.getVisible() == 0) return;
            if (orientation == .horizontal) {
                inner.measure(.horizontal, for_size, minimum, natural, null, null);
                natural.* += trailing(host);
            } else inner.measure(.vertical, if (for_size >= 0) width(host, inner, for_size) else -1, minimum, natural, null, null);
        }
        fn allocate(host: *gtk.Widget, available: c_int, height: c_int, baseline: c_int) callconv(.c) void {
            const inner = host.getFirstChild() orelse return;
            if (inner.getVisible() == 0) return;
            const area: gtk.Allocation = .{ .f_x = 0, .f_y = 0, .f_width = width(host, inner, available), .f_height = height };
            inner.sizeAllocate(&area, baseline);
        }
    };
    const host = w.column(0);
    host.as(gtk.Widget).setLayoutManager(gtk.CustomLayout.new(Layout.mode, Layout.measure, Layout.allocate).as(gtk.LayoutManager));
    host.append(child);
    return host.as(gtk.Widget);
}
fn schedulerChanged(context: *anyopaque) void {
    const self: *Window = @ptrCast(@alignCast(context));
    if (self.scheduler_view) |view| view.update();
}
fn autostartChanged(context: *anyopaque) void {
    const self: *Window = @ptrCast(@alignCast(context));
    if (self.autostart_view) |view| view.update();
}
fn accountsChanged(context: *anyopaque) void {
    const self: *Window = @ptrCast(@alignCast(context));
    if (self.accounts_view) |view| view.update();
}
fn usersPasswordRequested(context: *anyopaque) void {
    const self: *Window = @ptrCast(@alignCast(context));
    self.editor.startPassword();
}
fn usersPasswordCancelRequested(context: *anyopaque) void {
    const self: *Window = @ptrCast(@alignCast(context));
    self.editor.cancelPassword();
}
