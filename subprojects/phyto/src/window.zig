const std = @import("std");
const u = @import("ui.zig");
const gtk = u.gtk;
const gio = u.gio;
const giounix = @import("giounix2");
const glib = u.glib;
const object = u.object;
const gdk = @import("gdk4");
const a = u.a;
const Tab = @import("tab.zig").Tab;
const model = @import("core/model.zig");
const Operations = @import("operations.zig").Operations;

pub const Options = struct { theme: ?@import("platform/preferences.zig").Theme = null, compact: bool = false, width: c_int = 1180, height: c_int = 760 };
const Pane = struct { host: *gtk.Box, tabs_row: *gtk.Box, stack: *gtk.Stack, tabs: std.ArrayList(*Tab) = .empty, selected: usize = 0 };
const Command = @import("actions.zig").Command;
const Action = struct { owner: *Window, command: Command };

pub const Window = struct {
    app: *gtk.Application,
    window: *gtk.Window,
    header: *gtk.HeaderBar,
    root: *gtk.Box,
    sidebar: *gtk.ScrolledWindow,
    sidebar_content: *gtk.Box,
    popup_content: *gtk.Box,
    places_button: *gtk.MenuButton,
    places_popover: *gtk.Popover,
    location_button: *gtk.Button,
    path: *gtk.Entry,
    search: *gtk.SearchEntry,
    search_row: *gtk.Box,
    search_scope: *gtk.Label,
    navigation: *gtk.Stack,
    details: *gtk.ScrolledWindow,
    details_body: *gtk.Box,
    status: *gtk.Label,
    pane_switch: *gtk.Button,
    grid_button: *gtk.Button,
    list_button: *gtk.Button,
    back_button: *gtk.Button,
    forward_button: *gtk.Button,
    up_button: *gtk.Button,
    home_button: *gtk.Button,
    details_button: *gtk.Button,
    split_button: *gtk.Button,
    jobs_button: *gtk.Button,
    empty_trash_button: *gtk.Button,
    paned: *gtk.Paned,
    panes: [2]Pane,
    active: usize = 0,
    split: bool = false,
    show_details: bool = true,
    quick_preview: ?*@import("preview.zig").Quick = null,
    details_key: ?[:0]u8 = null,
    details_measure_cancel: ?*gio.Cancellable = null,
    details_monitor: ?*gio.FileMonitor = null,
    trash_monitor: ?*gio.FileMonitor = null,
    trash_update_id: c_uint = 0,
    width: c_int = 1180,
    closed: bool = false,
    syncing: bool = false,
    update_id: c_uint = 0,
    resize_id: c_uint = 0,
    home: *gio.File,
    options: Options,
    actions: [std.enums.values(Command).len]Action = undefined,
    clipboard: @import("platform/clipboard.zig").Clipboard = undefined,
    context: @import("context_menu.zig").Menu = undefined,
    preferences: *@import("platform/preferences.zig").Preferences = undefined,
    next_tab_id: u64 = 0,
    background_cancel: *gio.Cancellable = undefined,
    volume_monitor: *gio.VolumeMonitor = undefined,
    volume_signals: [6]c_ulong = undefined,
    operations: Operations = undefined,
    network_ui: @import("network_ui.zig").UI = undefined,
    message_dialog: ?*gtk.Dialog = null,
    properties_dialog: ?*gtk.Dialog = null,
    status_message: ?[:0]u8 = null,
    native_surface: ?*gdk.Surface = null,
    native_signal: c_ulong = 0,
    capabilities_signal: c_ulong = 0,

    pub fn create(app: *gtk.Application, initial: *gio.File, opts: Options) *Window {
        const self = a.create(Window) catch @panic("Out of memory");
        const win = gtk.ApplicationWindow.new(app).as(gtk.Window);
        win.setTitle(@import("i18n").dtr("phyto", "Phyto"));
        win.setDefaultSize(opts.width, opts.height);
        win.setIconName("org.aqueous.Phyto");
        win.as(gtk.Widget).addCssClass("phyto-root");
        const root = u.box(.vertical, 0, null);
        win.setChild(root.as(gtk.Widget));
        const header = gtk.HeaderBar.new();
        header.setDecorationLayout("menu:minimize,maximize,close");
        const brand = u.box(.horizontal, 10, "brand");
        brand.append(u.image("folder-symbolic", 20).as(gtk.Widget));
        brand.append(u.label(@import("i18n").dtr("phyto", "Phyto"), null).as(gtk.Widget));
        header.packStart(brand.as(gtk.Widget));
        header.setTitleWidget(u.label(@import("i18n").dtr("phyto", "Files"), "secondary").as(gtk.Widget));
        win.setTitlebar(header.as(gtk.Widget));
        const work = u.box(.horizontal, 0, null);
        work.as(gtk.Widget).setVexpand(1);
        root.append(work.as(gtk.Widget));
        const sidebar_box = u.box(.vertical, 2, "places");
        const sidebar = u.scroll(sidebar_box.as(gtk.Widget));
        sidebar.as(gtk.Widget).addCssClass("sidebar");
        sidebar.as(gtk.Widget).setSizeRequest(208, -1);
        sidebar.as(gtk.Widget).setHexpand(0);
        work.append(sidebar.as(gtk.Widget));
        const browser = u.box(.vertical, 0, "browser");
        browser.as(gtk.Widget).setHexpand(1);
        work.append(browser.as(gtk.Widget));
        const toolbar = u.box(.horizontal, 4, "toolbar");
        browser.append(toolbar.as(gtk.Widget));
        const places_button = gtk.MenuButton.new();
        places_button.setIconName("sidebar-show-symbolic");
        places_button.as(gtk.Widget).addCssClass("icon-button");
        places_button.as(gtk.Widget).setTooltipText(@import("i18n").dtr("phyto", "Places"));
        u.name(places_button.as(gtk.Widget), "Places");
        const popover = gtk.Popover.new();
        const popup_places = u.box(.vertical, 2, "places");
        const popup_scroll = u.scroll(popup_places.as(gtk.Widget));
        popup_scroll.setMinContentHeight(320);
        popup_scroll.setMaxContentHeight(520);
        popup_scroll.setPropagateNaturalHeight(1);
        popover.setChild(popup_scroll.as(gtk.Widget));
        places_button.setPopover(popover);
        toolbar.append(places_button.as(gtk.Widget));
        const back = u.iconButton("go-previous-symbolic", @import("i18n").dtr("phyto", "Back · Alt+Left"));
        const forward = u.iconButton("go-next-symbolic", @import("i18n").dtr("phyto", "Forward · Alt+Right"));
        const up = u.iconButton("go-up-symbolic", @import("i18n").dtr("phyto", "Parent folder · Alt+Up"));
        const home_button = u.iconButton("user-home-symbolic", @import("i18n").dtr("phyto", "Home"));
        for ([_]*gtk.Button{ back, forward, up, home_button }) |b| toolbar.append(b.as(gtk.Widget));
        const navigation = gtk.Stack.new();
        navigation.setHhomogeneous(0);
        navigation.setVhomogeneous(0);
        navigation.as(gtk.Widget).setHexpand(1);
        const location = gtk.Button.newWithLabel(@import("i18n").dtr("phyto", "Home"));
        location.as(gtk.Widget).addCssClass("breadcrumb");
        location.as(gtk.Widget).setHalign(.start);
        object.ext.cast(gtk.Label, location.getChild().?).?.setEllipsize(.middle);
        object.ext.cast(gtk.Label, location.getChild().?).?.setMaxWidthChars(32);
        _ = navigation.addNamed(location.as(gtk.Widget), "breadcrumb");
        const path = gtk.Entry.new();
        u.name(path.as(gtk.Widget), "Location path or URI");
        _ = navigation.addNamed(path.as(gtk.Widget), "entry");
        toolbar.append(navigation.as(gtk.Widget));
        const search_button = u.iconButton("system-search-symbolic", @import("i18n").dtr("phyto", "Search this folder · Ctrl+F"));
        toolbar.append(search_button.as(gtk.Widget));
        const empty_trash_button = gtk.Button.newWithLabel(@import("i18n").dtr("phyto", "Empty Trash…"));
        empty_trash_button.as(gtk.Widget).addCssClass("destructive-action");
        empty_trash_button.as(gtk.Widget).setVisible(0);
        u.name(empty_trash_button.as(gtk.Widget), "Empty Trash");
        toolbar.append(empty_trash_button.as(gtk.Widget));
        const pane_switch = u.iconButton("go-next-symbolic", @import("i18n").dtr("phyto", "Switch active pane · F6"));
        toolbar.append(pane_switch.as(gtk.Widget));
        const jobs_button = u.iconButton("folder-download-symbolic", @import("i18n").dtr("phyto", "File operations"));
        toolbar.append(jobs_button.as(gtk.Widget));
        const split_button = u.iconButton("view-dual-symbolic", @import("i18n").dtr("phyto", "Split panes · F3"));
        toolbar.append(split_button.as(gtk.Widget));
        const views = u.box(.horizontal, 0, "segmented");
        const grid_button = u.iconButton("view-grid-symbolic", @import("i18n").dtr("phyto", "Icon view · Ctrl+1"));
        const list_button = u.iconButton("view-list-symbolic", @import("i18n").dtr("phyto", "Detailed list · Ctrl+2"));
        views.append(grid_button.as(gtk.Widget));
        views.append(list_button.as(gtk.Widget));
        toolbar.append(views.as(gtk.Widget));
        const details_button = u.iconButton("sidebar-show-right-symbolic", @import("i18n").dtr("phyto", "File details · Alt+Enter"));
        toolbar.append(details_button.as(gtk.Widget));
        const menu_button = gtk.MenuButton.new();
        menu_button.setIconName("open-menu-symbolic");
        menu_button.as(gtk.Widget).addCssClass("icon-button");
        menu_button.as(gtk.Widget).setTooltipText(@import("i18n").dtr("phyto", "More options"));
        u.name(menu_button.as(gtk.Widget), "More options");
        toolbar.append(menu_button.as(gtk.Widget));
        const search_row = u.box(.horizontal, 12, "search-row");
        const search = gtk.SearchEntry.new();
        search.as(gtk.Widget).setHexpand(1);
        search.setPlaceholderText(@import("i18n").dtr("phyto", "Search filenames in this folder…"));
        u.name(search.as(gtk.Widget), "Search filenames in current folder");
        search_row.append(search.as(gtk.Widget));
        const search_scope = u.label(@import("i18n").dtr("phyto", "Current folder"), "secondary");
        search_row.append(search_scope.as(gtk.Widget));
        const search_close = u.iconButton("window-close-symbolic", @import("i18n").dtr("phyto", "Close search"));
        search_row.append(search_close.as(gtk.Widget));
        search_row.as(gtk.Widget).setVisible(0);
        browser.append(search_row.as(gtk.Widget));
        const content = u.box(.horizontal, 12, "content");
        content.as(gtk.Widget).setVexpand(1);
        content.as(gtk.Widget).setHexpand(1);
        browser.append(content.as(gtk.Widget));
        const paned = gtk.Paned.new(.horizontal);
        paned.setShrinkStartChild(1);
        paned.setShrinkEndChild(1);
        paned.as(gtk.Widget).setHexpand(1);
        content.append(paned.as(gtk.Widget));
        var panes: [2]Pane = undefined;
        for (&panes) |*p| {
            const host = u.box(.vertical, 0, "pane");
            host.as(gtk.Widget).setOverflow(.hidden);
            const tabs = u.box(.horizontal, 4, "tabs");
            const tabs_scroll = gtk.ScrolledWindow.new();
            tabs_scroll.setPolicy(.automatic, .never);
            tabs_scroll.setChild(tabs.as(gtk.Widget));
            host.append(tabs_scroll.as(gtk.Widget));
            const stack = gtk.Stack.new();
            stack.setHhomogeneous(0);
            stack.setVhomogeneous(0);
            stack.as(gtk.Widget).setVexpand(1);
            host.append(stack.as(gtk.Widget));
            p.* = .{ .host = host, .tabs_row = tabs, .stack = stack };
        }
        paned.setStartChild(panes[0].host.as(gtk.Widget));
        paned.setEndChild(panes[1].host.as(gtk.Widget));
        const details_body = u.box(.vertical, 12, "details-body");
        const details = u.scroll(details_body.as(gtk.Widget));
        details.as(gtk.Widget).setHexpand(0);
        details.as(gtk.Widget).setSizeRequest(224, -1);
        details.as(gtk.Widget).addCssClass("details");
        content.append(details.as(gtk.Widget));
        const status = u.label(@import("i18n").dtr("phyto", "Loading folder…"), "status");
        status.setEllipsize(.end);
        browser.append(status.as(gtk.Widget));
        self.* = .{ .app = app, .window = win, .header = header, .root = root, .sidebar = sidebar, .sidebar_content = sidebar_box, .popup_content = popup_places, .places_button = places_button, .places_popover = popover, .location_button = location, .path = path, .search = search, .search_row = search_row, .search_scope = search_scope, .navigation = navigation, .details = details, .details_body = details_body, .status = status, .pane_switch = pane_switch, .grid_button = grid_button, .list_button = list_button, .back_button = back, .forward_button = forward, .up_button = up, .home_button = home_button, .details_button = details_button, .split_button = split_button, .jobs_button = jobs_button, .empty_trash_button = empty_trash_button, .paned = paned, .panes = panes, .options = opts, .home = gio.File.newForPath(glib.getHomeDir()), .width = opts.width };
        self.preferences = @import("platform/preferences.zig").Preferences.acquire();
        if (opts.theme) |mode| if (self.preferences.theme != mode) {
            self.preferences.theme = mode;
            @import("appearance.zig").current().setMode(mode);
            @import("main.zig").syncThemeAction();
        };
        self.operations = Operations.init(self);
        self.network_ui = .{ .owner = self };
        self.background_cancel = gio.Cancellable.new();
        self.clipboard = @import("platform/clipboard.zig").Clipboard.init(self);
        self.context = @import("context_menu.zig").Menu.init(self);
        self.context.start();
        self.volume_monitor = gio.VolumeMonitor.get();
        inline for (.{ "mount-added", "mount-removed", "mount-changed", "volume-added", "volume-removed", "volume-changed" }, 0..) |name, i| {
            self.volume_signals[i] = object.signalConnectData(self.volume_monitor.as(object.Object), name, @ptrCast(&volumesChanged), self, null, .{});
        }
        for (std.enums.values(Command)) |command| {
            const idx = @backingInt(command);
            self.actions[idx] = .{ .owner = self, .command = command };
            const action = if (command == .advanced or command == .allow_delete or command == .thumbnails or command == .preview_details) gio.SimpleAction.newStateful(@tagName(command), null, glib.Variant.newBoolean(@intFromBool(switch (command) {
                .advanced => self.preferences.advanced,
                .thumbnails => self.preferences.thumbnails,
                .preview_details => self.preferences.preview_details,
                else => self.preferences.allow_delete,
            }))) else gio.SimpleAction.new(@tagName(command), null);
            _ = gio.SimpleAction.signals.activate.connect(action, *Action, actionActivated, &self.actions[idx], .{});
            object.ext.cast(gtk.ApplicationWindow, win).?.as(gio.ActionMap).addAction(action.as(gio.Action));
            action.unref();
        }
        self.connect(back, .back);
        self.connect(forward, .forward);
        self.connect(up, .up);
        self.connect(home_button, .home);
        self.connect(location, .location);
        self.connect(search_button, .search);
        self.connect(search_close, .search);
        self.connect(split_button, .split);
        self.connect(jobs_button, .operations);
        self.connect(empty_trash_button, .empty_trash);
        self.connect(pane_switch, .switch_pane);
        self.connect(grid_button, .grid);
        self.connect(list_button, .list);
        self.connect(details_button, .details);
        const menu = gio.Menu.new();
        inline for (.{ .{ "Add connection…", "network_add" }, .{ "Saved network connections", "network" }, .{ "New tab", "new_tab" }, .{ "Close tab", "close_tab" }, .{ "New window", "new_window" }, .{ "Split panes", "split" }, .{ "New folder…", "new_folder" }, .{ "Rename…", "rename" }, .{ "Cut", "cut" }, .{ "Copy", "copy" }, .{ "Paste", "paste" }, .{ "Undo", "undo" }, .{ "Redo", "redo" }, .{ "File view options…", "menu_settings" }, .{ "Move to Trash…", "trash" }, .{ "File operations", "operations" }, .{ "Properties", "properties" }, .{ "Preview", "preview" }, .{ "Show / hide hidden files", "hidden" }, .{ "Refresh", "refresh" }, .{ "Compact density", "compact" } }) |entry| menu.append(entry[0], "win." ++ entry[1]);
        const themes = gio.Menu.new();
        inline for (.{ .{ "Follow Pearl", "follow_pearl" }, .{ "Light", "light" }, .{ "Dark", "dark" }, .{ "System GTK theme", "native_gtk" } }) |entry| themes.append(entry[0], "app.theme::" ++ entry[1]);
        menu.appendSubmenu("Appearance", themes.as(gio.MenuModel));
        themes.unref();
        menu_button.setMenuModel(menu.as(gio.MenuModel));
        menu.unref();
        self.fillPlaces(sidebar_box);
        self.fillPlaces(popup_places);
        const trash = gio.File.newForUri("trash:///");
        defer trash.unref();
        self.trash_monitor = trash.monitorDirectory(.{}, null, null);
        if (self.trash_monitor) |m| _ = gio.FileMonitor.signals.changed.connect(m, *Window, trashChanged, self, .{});
        self.updateTrashIcon();
        _ = gtk.Entry.signals.activate.connect(path, *Window, pathEntered, self, .{});
        _ = gtk.SearchEntry.signals.search_changed.connect(search, *Window, searchChanged, self, .{});
        _ = gtk.SearchEntry.signals.stop_search.connect(search, *Window, stopSearch, self, .{});
        _ = gtk.Window.signals.close_request.connect(win, *Window, closing, self, .{});
        _ = gtk.Widget.signals.realize.connect(win.as(gtk.Widget), *Window, realized, self, .{});
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Window, keyPressed, self, .{});
        win.as(gtk.Widget).addController(keys.as(gtk.EventController));
        const location_click = gtk.GestureClick.new();
        location_click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(location_click, *Window, locationContext, self, .{});
        location.as(gtk.Widget).addController(location_click.as(gtk.EventController));
        self.addTab(0, initial);
        self.addTab(1, initial);
        self.applyTheme();
        self.sync();
        self.layout();
        self.clipboard.start();
        win.present();
        return self;
    }
    fn connect(self: *Window, button: *gtk.Button, command: Command) void {
        _ = gtk.Button.signals.clicked.connect(button, *Action, buttonClicked, &self.actions[@backingInt(command)], .{});
    }
    fn actionActivated(_: *gio.SimpleAction, _: ?*glib.Variant, action: *Action) callconv(.c) void {
        action.owner.dispatch(action.command);
    }
    fn buttonClicked(_: *gtk.Button, action: *Action) callconv(.c) void {
        action.owner.dispatch(action.command);
    }
    pub fn current(self: *Window) *Tab {
        const p = &self.panes[self.active];
        return p.tabs.items[p.selected];
    }
    pub fn addTab(self: *Window, pane: usize, file: *gio.File) void {
        const p = &self.panes[pane];
        if (p.tabs.items.len >= 32) {
            self.message(@import("i18n").dtr("phyto", "Tab limit reached"), "Close an unused tab before opening another.");
            return;
        }
        const tab = Tab.create(self, pane, file);
        p.tabs.append(a, tab) catch unreachable;
        p.selected = p.tabs.items.len - 1;
        _ = p.stack.addChild(tab.root.as(gtk.Widget));
        p.stack.setVisibleChild(tab.root.as(gtk.Widget));
        self.rebuildTabs(pane);
    }
    pub fn rebuildTabs(self: *Window, pane: usize) void {
        self.context.close();
        const p = &self.panes[pane];
        u.clear(p.tabs_row);
        for (p.tabs.items, 0..) |tab, i| {
            const b = gtk.Button.newWithLabel(tab.title);
            b.as(gtk.Widget).addCssClass("tab");
            if (i == p.selected) b.as(gtk.Widget).addCssClass("selected-tab");
            object.ext.cast(gtk.Label, b.getChild().?).?.setEllipsize(.end);
            object.ext.cast(gtk.Label, b.getChild().?).?.setMaxWidthChars(20);
            b.as(gtk.Widget).setTooltipText(tab.uri);
            _ = gtk.Button.signals.clicked.connect(b, *Tab, tabClicked, tab, .{});
            b.as(object.Object).setData("phyto-tab", tab);
            const right = gtk.GestureClick.new();
            right.as(gtk.GestureSingle).setButton(3);
            _ = gtk.GestureClick.signals.pressed.connect(right, *Tab, tabContext, tab, .{});
            b.as(gtk.Widget).addController(right.as(gtk.EventController));
            const middle = gtk.GestureClick.new();
            middle.as(gtk.GestureSingle).setButton(2);
            _ = gtk.GestureClick.signals.pressed.connect(middle, *Tab, tabMiddlePressed, tab, .{});
            b.as(gtk.Widget).addController(middle.as(gtk.EventController));
            @import("dnd.zig").attachTabButton(self, b, tab);
            p.tabs_row.append(b.as(gtk.Widget));
        }
        const add = u.iconButton("list-add-symbolic", @import("i18n").dtr("phyto", "New tab · Ctrl+T"));
        _ = gtk.Button.signals.clicked.connect(add, *Tab, addTabClicked, p.tabs.items[p.selected], .{});
        p.tabs_row.append(add.as(gtk.Widget));
    }
    fn addTabClicked(_: *gtk.Button, tab: *Tab) callconv(.c) void {
        tab.owner.active = tab.pane;
        tab.owner.dispatch(.new_tab);
    }
    fn tabClicked(_: *gtk.Button, tab: *Tab) callconv(.c) void {
        const self = tab.owner;
        self.context.close();
        const p = &self.panes[tab.pane];
        for (p.tabs.items, 0..) |t, i| if (t == tab) {
            p.selected = i;
            break;
        };
        p.stack.setVisibleChild(tab.root.as(gtk.Widget));
        self.active = tab.pane;
        self.rebuildTabs(tab.pane);
        self.sync();
    }
    pub fn activatePane(self: *Window, pane: usize) void {
        if (self.active != pane) {
            self.context.close();
            self.active = pane;
            self.sync();
        }
    }
    fn place(self: *Window, container: *gtk.Box, title: [*:0]const u8, symbol: [*:0]const u8, file: *gio.File) void {
        const button = gtk.Button.new();
        button.as(gtk.Widget).addCssClass("place");
        const row = u.box(.horizontal, 12, null);
        const icon = u.image(symbol, 18);
        row.append(icon.as(gtk.Widget));
        const caption = u.label(title, null);
        caption.as(gtk.Widget).setHexpand(1);
        row.append(caption.as(gtk.Widget));
        button.setChild(row.as(gtk.Widget));
        file.ref();
        button.as(object.Object).setDataFull("phyto-file", file, unrefFile);
        if (@import("context.zig").fileIsTrash(file)) button.as(object.Object).setData("phyto-trash-icon", icon);
        _ = gtk.Button.signals.clicked.connect(button, *Window, placeClicked, self, .{});
        const right = gtk.GestureClick.new();
        right.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(right, *Window, placeContext, self, .{});
        button.as(gtk.Widget).addController(right.as(gtk.EventController));
        @import("dnd.zig").attachPlace(self, button);
        container.append(button.as(gtk.Widget));
    }
    fn unrefFile(data: ?*anyopaque) callconv(.c) void {
        const f: *gio.File = @ptrCast(@alignCast(data.?));
        f.unref();
    }
    fn placeHidden(self: *Window, f: *gio.File) bool {
        return self.preferences.contains("hidden_places", f);
    }
    fn fillPlaces(self: *Window, container: *gtk.Box) void {
        container.append(u.label(@import("i18n").dtr("phyto", "PLACES"), "section-label").as(gtk.Widget));
        if (!self.placeHidden(self.home)) self.place(container, @import("i18n").dtr("phyto", "Home"), "user-home-symbolic", self.home);
        inline for (.{ .{ "Documents", "folder-documents-symbolic", glib.UserDirectory.directory_documents }, .{ "Downloads", "folder-download-symbolic", glib.UserDirectory.directory_download }, .{ "Pictures", "folder-pictures-symbolic", glib.UserDirectory.directory_pictures }, .{ "Music", "folder-music-symbolic", glib.UserDirectory.directory_music }, .{ "Videos", "folder-videos-symbolic", glib.UserDirectory.directory_videos } }) |entry| {
            const f = if (glib.getUserSpecialDir(entry[2])) |path| gio.File.newForPath(path) else self.home.getChild(entry[0]);
            defer f.unref();
            if (!self.placeHidden(f)) self.place(container, entry[0], entry[1], f);
        }
        const trash = gio.File.newForUri("trash:///");
        defer trash.unref();
        if (!self.placeHidden(trash)) self.place(container, @import("i18n").dtr("phyto", "Trash"), "user-trash-symbolic", trash);
        container.append(u.label(@import("i18n").dtr("phyto", "LOCATIONS"), "section-label").as(gtk.Widget));
        const root = gio.File.newForPath("/");
        defer root.unref();
        if (!self.placeHidden(root)) self.place(container, @import("i18n").dtr("phyto", "File System"), "drive-harddisk-symbolic", root);
        const network = gio.File.newForUri(@import("network_ui.zig").overview_uri);
        defer network.unref();
        if (!self.placeHidden(network)) self.place(container, @import("i18n").dtr("phyto", "Network"), "network-workgroup-symbolic", network);
        inline for (.{ .{ "bookmarks", "BOOKMARKS" }, .{ "favorites", "FAVORITES" } }) |group| {
            if (self.preferences.strings(group[0])) |values| {
                defer glib.strfreev(values);
                if (values[0] != null) container.append(u.label(group[1], "section-label").as(gtk.Widget));
                for (std.mem.span(values)) |uri| {
                    const f = gio.File.newForUri(uri.?);
                    defer f.unref();
                    const name_ = self.preferences.bookmarkName(f);
                    defer glib.free(name_);
                    self.place(container, name_, if (std.mem.eql(u8, group[0], "favorites")) "starred-symbolic" else "folder-symbolic", f);
                }
            }
        }
        self.network_ui.fillPlaces(container);
        var devices_shown = false;
        const mounts = g_volume_monitor_get_mounts(self.volume_monitor);
        if (mounts) |head| {
            defer head.free();
            var node: ?*glib.List = head;
            while (node) |n| : (node = n.f_next) {
                const mount_: *gio.Mount = @ptrCast(@alignCast(n.f_data.?));
                if (@import("platform/network_mounts.zig").shared.?.represents(mount_)) {
                    mount_.unref();
                    continue;
                }
                const f = mount_.getRoot();
                defer f.unref();
                const name_ = mount_.getName();
                defer glib.free(name_);
                const path = f.getPath();
                const remote = path == null;
                if (path) |p| glib.free(p);
                if (remote) {
                    // An unsaved GVfs mount belongs with the network devices.
                    self.place(container, name_, "network-workgroup-symbolic", f);
                } else {
                    // OS mounts (/, /boot, fstab internals) are not user devices.
                    if (systemMount(f)) {
                        mount_.unref();
                        continue;
                    }
                    if (!devices_shown) {
                        container.append(u.label(@import("i18n").dtr("phyto", "DEVICES"), "section-label").as(gtk.Widget));
                        devices_shown = true;
                    }
                    self.place(container, name_, "drive-removable-media-symbolic", f);
                }
                container.as(gtk.Widget).getLastChild().?.as(object.Object).setDataFull("phyto-mount", mount_, unrefObject);
            }
        }
        const volumes = g_volume_monitor_get_volumes(self.volume_monitor);
        if (volumes) |head| {
            defer head.free();
            var node: ?*glib.List = head;
            while (node) |n| : (node = n.f_next) {
                const v: *gio.Volume = @ptrCast(@alignCast(n.f_data.?));
                if (v.getMount()) |mounted| {
                    mounted.unref();
                    v.unref();
                    continue;
                }
                const f = v.getActivationRoot() orelse gio.File.newForUri("computer:///");
                defer f.unref();
                const name_ = v.getName();
                defer glib.free(name_);
                if (!devices_shown) {
                    container.append(u.label(@import("i18n").dtr("phyto", "DEVICES"), "section-label").as(gtk.Widget));
                    devices_shown = true;
                }
                self.place(container, name_, "drive-removable-media-symbolic", f);
                container.as(gtk.Widget).getLastChild().?.as(object.Object).setDataFull("phyto-volume", v, unrefObject);
            }
        }
    }
    /// GLib's own heuristic for OS-internal mounts (fstab entries without user
    /// options, mounts outside /media, /mnt and /run/media): the same filter
    /// GVfs uses to decide what is a user-visible device.
    fn systemMount(root: *gio.File) bool {
        const path = root.getPath() orelse return false;
        defer glib.free(path);
        const entry = giounix.MountEntry.at(path, null) orelse return false;
        defer entry.free();
        return entry.isSystemInternal() != 0;
    }
    fn locationContext(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Window) callconv(.c) void {
        var c = @import("context.zig").Context.init(self.current(), .location);
        c.add(c.directory, self.current().directory_info);
        self.context.show(c, gesture.as(gtk.EventController).getWidget().?, x, y);
        _ = gesture.as(gtk.Gesture).setState(.claimed);
    }
    fn tabContext(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, tab: *Tab) callconv(.c) void {
        const c = @import("context.zig").Context.init(tab, .tab);
        tab.owner.context.show(c, gesture.as(gtk.EventController).getWidget().?, x, y);
        _ = gesture.as(gtk.Gesture).setState(.claimed);
    }
    fn tabMiddlePressed(gesture: *gtk.GestureClick, count: c_int, _: f64, _: f64, tab: *Tab) callconv(.c) void {
        if (count != 1) return;
        _ = gesture.as(gtk.Gesture).setState(.claimed);
        // Same path as Ctrl+W: closing the last tab un-splits or closes the window.
        tab.owner.tabCommand(tab, .close_tab);
    }
    fn placeContext(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Window) callconv(.c) void {
        const widget = gesture.as(gtk.EventController).getWidget().?;
        self.showPlaceContext(widget, x, y);
        _ = gesture.as(gtk.Gesture).setState(.claimed);
    }
    fn showPlaceContext(self: *Window, widget: *gtk.Widget, x: f64, y: f64) void {
        const file: *gio.File = @ptrCast(@alignCast(widget.as(object.Object).getData("phyto-file").?));
        var c = @import("context.zig").Context.init(self.current(), if (self.preferences.contains("bookmarks", file)) .bookmark else .place);
        c.add(file, null);
        if (widget.as(object.Object).getData("phyto-mount")) |raw| {
            const m: *gio.Mount = @ptrCast(@alignCast(raw));
            m.ref();
            c.mount = m;
            c.kind = .device;
        }
        if (widget.as(object.Object).getData("phyto-volume")) |raw| {
            const v: *gio.Volume = @ptrCast(@alignCast(raw));
            v.ref();
            c.volume = v;
            c.kind = .device;
        }
        self.context.show(c, widget, x, y);
    }
    fn volumesChanged(_: *gio.VolumeMonitor, _: *object.Object, self: *Window) callconv(.c) void {
        if (!self.closed) self.refreshPlaces();
    }
    fn trashChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, _: gio.FileMonitorEvent, self: *Window) callconv(.c) void {
        // Emptying or restoring fires one event per entry; coalesce them into
        // a single item-count query per main-loop iteration.
        if (!self.closed and self.trash_update_id == 0) self.trash_update_id = glib.idleAdd(trashUpdateIdle, self);
    }
    fn trashUpdateIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.trash_update_id = 0;
        if (!self.closed) self.updateTrashIcon();
        return 0;
    }
    fn updateTrashIcon(self: *Window) void {
        const trash = gio.File.newForUri("trash:///");
        defer trash.unref();
        self.app.as(gio.Application).hold();
        trash.queryInfoAsync("trash::item-count", .{}, 0, self.background_cancel, trashQueried, self);
    }
    /// Papirus and Adwaita both draw the "full" trash can with a closed lid;
    /// ship an open-top can with visible rubbish through the user's hicolor
    /// fallback theme so symbolic recoloring still applies.
    pub fn installTrashIcon() void {
        const dir_path = u.format("{s}/icons/hicolor/scalable/status", .{glib.getUserDataDir()});
        defer a.free(dir_path);
        const dir = gio.File.newForPath(dir_path);
        defer dir.unref();
        var err: ?*glib.Error = null;
        if (dir.makeDirectoryWithParents(null, &err) == 0) {
            // An existing directory is fine; anything else fails the write below.
            if (err) |e| e.free();
        }
        const path = u.format("{s}/phyto-trash-full-symbolic.svg", .{dir_path});
        defer a.free(path);
        const file = gio.File.newForPath(path);
        defer file.unref();
        const data = @embedFile("trash_full_icon");
        _ = file.replaceContents(data.ptr, data.len, null, 0, .{}, null, null, null);
    }
    fn trashQueried(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        defer self.app.as(gio.Application).release();
        const file: *gio.File = @ptrCast(source.?);
        var err: ?*glib.Error = null;
        const info = file.queryInfoFinish(result, &err);
        defer if (err) |e| e.free();
        defer if (info) |i| i.unref();
        if (self.closed) return;
        const full = if (info) |i| i.getAttributeUint32("trash::item-count") > 0 else false;
        const symbol: [*:0]const u8 = if (full) "phyto-trash-full-symbolic" else "user-trash-symbolic";
        const containers = [_]*gtk.Box{ self.sidebar_content, self.popup_content };
        for (containers) |container| {
            var child = container.as(gtk.Widget).getFirstChild();
            while (child) |w| : (child = w.getNextSibling()) {
                if (w.as(object.Object).getData("phyto-trash-icon")) |raw| {
                    const icon: *gtk.Image = @ptrCast(@alignCast(raw));
                    icon.setFromIconName(symbol);
                }
            }
        }
    }
    fn unrefObject(data: ?*anyopaque) callconv(.c) void {
        const obj: *object.Object = @ptrCast(@alignCast(data.?));
        obj.unref();
    }
    pub fn refreshPlaces(self: *Window) void {
        if (self.closed) return;
        self.context.close();
        u.clear(self.sidebar_content);
        self.fillPlaces(self.sidebar_content);
        u.clear(self.popup_content);
        self.fillPlaces(self.popup_content);
        self.updateTrashIcon();
        self.queueUpdate();
        if (self.preferences.save_error) self.message(@import("i18n").dtr("phyto", "Preferences were not saved"), "The preferences file could not be written. Check the configuration directory permissions.");
    }
    pub fn findTab(self: *Window, id: u64) ?*Tab {
        for (self.panes) |pane| for (pane.tabs.items) |tab| if (tab.id == id) return tab;
        return null;
    }
    pub fn setStatus(self: *Window, text: []const u8) void {
        if (self.status_message) |old| a.free(old);
        self.status_message = a.dupeSentinel(u8, text, 0) catch unreachable;
        self.queueUpdate();
    }
    pub fn resort(self: *Window) void {
        self.context.close();
        for (self.panes) |pane| for (pane.tabs.items) |tab| {
            var selected = @import("context.zig").Context.capture(tab);
            defer selected.deinit();
            // Drop any header-click sort so the menu choice applies.
            tab.list.sortByColumn(null, .ascending);
            tab.sorter.as(gtk.Sorter).changed(.different);
            const model_ = tab.selection.as(gio.ListModel);
            const selection = tab.selection.as(gtk.SelectionModel);
            _ = selection.unselectAll();
            var i: c_uint = 0;
            while (i < model_.getNItems()) : (i += 1) {
                const info: *gio.FileInfo = @ptrCast(model_.getItem(i).?);
                defer info.unref();
                for (selected.items.items) |item| if (item.file.equal(u.file(info)) != 0) {
                    _ = selection.selectItem(i, 0);
                    break;
                };
            }
        };
        self.preferences.save();
        self.queueUpdate();
    }
    /// Drop every tab of a pane that is not currently visible. Used when a
    /// split is created so the revealed pane starts fresh; the active pane is
    /// never cleared here.
    fn clearPane(self: *Window, pane: usize) void {
        const p = &self.panes[pane];
        for (p.tabs.items) |t| {
            p.stack.remove(t.root.as(gtk.Widget));
            t.destroy();
        }
        p.tabs.clearRetainingCapacity();
        p.selected = 0;
    }
    pub fn tabCommand(self: *Window, tab: *Tab, command: Command) void {
        self.context.close();
        const pane = tab.pane;
        const p = &self.panes[pane];
        var index: usize = 0;
        for (p.tabs.items, 0..) |t, i| if (t == tab) {
            index = i;
            break;
        };
        switch (command) {
            .tab_duplicate => {
                const file = gio.File.newForUri(tab.uri);
                defer file.unref();
                self.addTab(pane, file);
            },
            .tab_left, .tab_right => {
                const other = if (command == .tab_left) (if (index == 0) return else index - 1) else (if (index + 1 == p.tabs.items.len) return else index + 1);
                std.mem.swap(*Tab, &p.tabs.items[index], &p.tabs.items[other]);
                if (p.selected == index) p.selected = other else if (p.selected == other) p.selected = index;
            },
            .tab_other => {
                if (self.split and self.panes[1 - pane].tabs.items.len >= 32) return;
                // From an unsplit window this creates the split, placing the
                // tab next to the current one instead of requiring F3 first.
                if (!self.split) {
                    self.split = true;
                    self.paned.setPosition(@divTrunc(@max(400, self.width - 256), 2));
                    self.clearPane(1 - pane);
                }
                if (p.tabs.items.len == 1) self.addTab(pane, self.home);
                _ = p.tabs.orderedRemove(index);
                p.stack.remove(tab.root.as(gtk.Widget));
                p.selected = @min(p.selected, p.tabs.items.len - 1);
                p.stack.setVisibleChild(p.tabs.items[p.selected].root.as(gtk.Widget));
                const other = &self.panes[1 - pane];
                tab.pane = 1 - pane;
                other.tabs.append(a, tab) catch unreachable;
                _ = other.stack.addChild(tab.root.as(gtk.Widget));
                other.selected = other.tabs.items.len - 1;
                other.stack.setVisibleChild(tab.root.as(gtk.Widget));
                self.active = 1 - pane;
                self.rebuildTabs(1 - pane);
            },
            .tab_close_others => {
                var i = p.tabs.items.len;
                while (i > 0) {
                    i -= 1;
                    if (p.tabs.items[i] == tab) continue;
                    const old = p.tabs.orderedRemove(i);
                    p.stack.remove(old.root.as(gtk.Widget));
                    old.destroy();
                }
                p.selected = 0;
                p.stack.setVisibleChild(tab.root.as(gtk.Widget));
            },
            .close_tab => {
                if (p.tabs.items.len == 1) {
                    if (self.split) {
                        self.split = false;
                        self.active = 1 - pane;
                        self.sync();
                    } else self.window.close();
                    return;
                }
                const selected_tab = p.tabs.items[p.selected];
                _ = p.tabs.orderedRemove(index);
                p.stack.remove(tab.root.as(gtk.Widget));
                tab.destroy();
                if (selected_tab == tab) p.selected = @min(index, p.tabs.items.len - 1) else {
                    for (p.tabs.items, 0..) |t, i| if (t == selected_tab) {
                        p.selected = i;
                        break;
                    };
                }
                p.stack.setVisibleChild(p.tabs.items[p.selected].root.as(gtk.Widget));
            },
            else => {},
        }
        self.rebuildTabs(pane);
        self.sync();
    }
    fn placeClicked(button: *gtk.Button, self: *Window) callconv(.c) void {
        const f: *gio.File = @ptrCast(@alignCast(button.as(object.Object).getData("phyto-file").?));
        if (button.as(object.Object).getData("phyto-volume")) |raw| {
            const volume: *gio.Volume = @ptrCast(@alignCast(raw));
            var c = @import("context.zig").Context.init(self.current(), .device);
            defer c.deinit();
            c.add(f, null);
            volume.ref();
            c.volume = volume;
            @import("platform/applications.zig").volume(self, &c, .mount);
        } else if (self.preferences.contains("favorites", f)) {
            self.app.as(gio.Application).hold();
            const request = a.create(FavoriteRequest) catch unreachable;
            request.* = .{ .owner = self, .tab_id = self.current().id, .generation = self.current().generation };
            f.queryInfoAsync("standard::*,access::*", .{}, 0, self.background_cancel, favoriteQueried, request);
        } else self.current().navigate(f, true);
        self.places_popover.popdown();
    }
    const FavoriteRequest = struct { owner: *Window, tab_id: u64, generation: u64 };
    fn favoriteQueried(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const request: *FavoriteRequest = @ptrCast(@alignCast(data.?));
        const self = request.owner;
        defer {
            self.app.as(gio.Application).release();
            a.destroy(request);
        }
        const file: *gio.File = @ptrCast(source.?);
        var err: ?*glib.Error = null;
        const info = file.queryInfoFinish(result, &err);
        defer if (err) |e| e.free();
        defer if (info) |i| i.unref();
        if (self.closed) return;
        const tab = self.findTab(request.tab_id) orelse return;
        if (tab.generation != request.generation) return;
        if (info) |i| {
            if (i.getFileType() == .directory) tab.navigate(file, true) else self.openFile(file, i);
        } else self.message(@import("i18n").dtr("phyto", "Favorite is unavailable"), if (err) |e| e.f_message orelse "The item could not be opened." else "The item could not be opened.");
    }
    fn keyboardContext(self: *Window) void {
        var node = self.window.getFocus();
        while (node) |widget| : (node = widget.getParent()) {
            if (@import("network_ui.zig").showContext(self, widget, 8, @floatFromInt(widget.getHeight()))) return;
            if (widget.as(object.Object).getData("phyto-file") != null) {
                self.showPlaceContext(widget, 8, @floatFromInt(widget.getHeight()));
                return;
            }
            if (widget.as(object.Object).getData("phyto-tab")) |raw| {
                const tab: *Tab = @ptrCast(@alignCast(raw));
                self.context.show(@import("context.zig").Context.init(tab, .tab), widget, 8, @floatFromInt(widget.getHeight()));
                return;
            }
            if (widget == self.location_button.as(gtk.Widget)) {
                var c = @import("context.zig").Context.init(self.current(), .location);
                c.add(c.directory, self.current().directory_info);
                self.context.show(c, widget, 8, @floatFromInt(widget.getHeight()));
                return;
            }
        }
        self.context.keyboard(self.current());
    }
    pub fn sync(self: *Window) void {
        if (self.closed or self.panes[0].tabs.items.len == 0 or self.panes[1].tabs.items.len == 0) return;
        self.syncing = true;
        defer self.syncing = false;
        const tab = self.current();
        self.location_button.setLabel(tab.title);
        self.location_button.as(gtk.Widget).setTooltipText(tab.uri);
        object.ext.cast(gtk.Label, self.location_button.getChild().?).?.setEllipsize(.middle);
        object.ext.cast(gtk.Label, self.location_button.getChild().?).?.setMaxWidthChars(if (self.width < 760) 12 else 26);
        self.search.as(gtk.Editable).setText(tab.query);
        const scope = u.format("In {s}", .{tab.title});
        defer a.free(scope);
        self.search_scope.setText(scope);
        const title = u.format("{s} — Phyto", .{tab.title});
        defer a.free(title);
        self.window.setTitle(title);
        selectedClass(self.split_button.as(gtk.Widget), self.split);
        selectedClass(self.grid_button.as(gtk.Widget), !tab.list_mode);
        selectedClass(self.list_button.as(gtk.Widget), tab.list_mode);
        selectedClass(self.details_button.as(gtk.Widget), self.show_details);
        self.back_button.as(gtk.Widget).setSensitive(@intFromBool(tab.history.cursor > 0));
        self.forward_button.as(gtk.Widget).setSensitive(@intFromBool(tab.history.cursor + 1 < tab.history.items.items.len));
        const f = gio.File.newForUri(tab.uri);
        defer f.unref();
        const parent = f.getParent();
        self.up_button.as(gtk.Widget).setSensitive(@intFromBool(parent != null));
        if (parent) |p| p.unref();
        self.empty_trash_button.as(gtk.Widget).setVisible(@intFromBool(std.mem.startsWith(u8, tab.uri, "trash:")));
        for (&self.panes, 0..) |*p, i| {
            if (self.split and i == self.active) p.host.as(gtk.Widget).addCssClass("active-pane") else p.host.as(gtk.Widget).removeCssClass("active-pane");
        }
        self.updatePlaceSelection(self.sidebar.getChild().?, f);
        self.queueUpdate();
        self.layout();
    }
    fn updatePlaceSelection(self: *Window, parent: *gtk.Widget, file: *gio.File) void {
        if (parent.as(object.Object).getData("phyto-file")) |data| {
            const target: *gio.File = @ptrCast(@alignCast(data));
            selectedClass(parent, file.equal(target) != 0);
        }
        var child = parent.getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) self.updatePlaceSelection(w, file);
    }
    fn selectedClass(widget: *gtk.Widget, selected: bool) void {
        if (selected) widget.addCssClass("selected") else widget.removeCssClass("selected");
    }
    pub fn queueUpdate(self: *Window) void {
        if (!self.closed and self.update_id == 0) self.update_id = glib.idleAdd(updateIdle, self);
    }
    /// Force the details pane to rebuild and re-measure on the next idle,
    /// even when the selected item's cached identity has not changed.
    pub fn invalidateDetails(self: *Window) void {
        if (self.details_key) |key| {
            a.free(key);
            self.details_key = null;
        }
        self.queueUpdate();
    }
    fn updateIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.update_id = 0;
        if (self.closed) return 0;
        for (&self.panes) |*p| for (p.tabs.items) |t| t.update();
        const tab = self.current();
        const set = tab.selection.as(gtk.SelectionModel).getSelection();
        defer set.unref();
        const text = if (tab.isNetwork()) u.format("{d} saved network devices", .{@import("platform/network_mounts.zig").shared.?.store.profiles.items.len}) else u.format("{d} items · {d} selected{s}{s}", .{ tab.selection.as(gio.ListModel).getNItems(), set.getSize(), if (tab.directory.isLoading() != 0) " · Loading…" else "", if (tab.directory.getError() != null) " · Folder could not be fully read" else "" });
        defer a.free(text);
        self.status.setText(if (self.status_message) |msg| msg else text);
        self.updateDetails();
        self.context.update();
        var current_context = @import("context.zig").Context.capture(tab);
        defer current_context.deinit();
        for (std.enums.values(Command)) |cmd| if (@import("actions.zig").fileAction(cmd)) {
            const action: *gio.SimpleAction = @ptrCast(object.ext.cast(gtk.ApplicationWindow, self.window).?.as(gio.ActionMap).lookupAction(@tagName(cmd)).?);
            const enabled = self.context.allowed(&current_context, cmd);
            action.setEnabled(@intFromBool(enabled));
            if (cmd == .empty_trash) self.empty_trash_button.as(gtk.Widget).setSensitive(@intFromBool(enabled));
        };
        return 0;
    }
    fn updateDetails(self: *Window) void {
        const selection = self.current().selection.as(gtk.SelectionModel).getSelection();
        defer selection.unref();
        const visible = self.show_details and !self.split and self.width >= 1000 and !self.current().isNetwork();
        const selected_info = if (visible and selection.getSize() == 1) self.current().selected() else null;
        defer if (selected_info) |i| i.unref();
        const source_key = if (selected_info) |i| @import("previews").scheduler.identity(i, 512, self.preferences.thumbnail_limit, true) else u.format("selection:{d}:{d}", .{ selection.getSize(), @intFromBool(visible) });
        defer a.free(source_key);
        const key = u.format("{d}:{d}:{s}", .{ self.current().id, self.current().generation, source_key });
        if (self.details_key) |old| {
            if (std.mem.eql(u8, old, key)) {
                a.free(key);
                return;
            }
            a.free(old);
        }
        self.details_key = key;
        if (self.details_measure_cancel) |c| {
            c.cancel();
            c.unref();
            self.details_measure_cancel = null;
        }
        if (self.details_monitor) |m| {
            _ = m.cancel();
            m.unref();
            self.details_monitor = null;
        }
        u.clear(self.details_body);
        if (!visible) return;
        const top = u.box(.horizontal, 8, null);
        const heading = u.label(@import("i18n").dtr("phyto", "File details"), "secondary");
        heading.as(gtk.Widget).setHexpand(1);
        top.append(heading.as(gtk.Widget));
        const close = u.iconButton("window-close-symbolic", @import("i18n").dtr("phyto", "Close details"));
        self.connect(close, .details);
        top.append(close.as(gtk.Widget));
        self.details_body.append(top.as(gtk.Widget));
        const info = selected_info orelse {
            const selection_message = if (selection.getSize() > 1) u.format("{d} items selected. Open Properties for selection details.", .{selection.getSize()}) else u.format("Select a file to see its details.", .{});
            defer a.free(selection_message);
            const empty = u.label(selection_message, "secondary");
            empty.setWrap(1);
            self.details_body.append(empty.as(gtk.Widget));
            return;
        };
        const preview = @import("preview.zig").Slot.create(.details);
        preview.set(info);
        self.details_body.append(preview.root.as(gtk.Widget));
        const name = u.label(info.getDisplayName(), "file-title");
        name.setWrap(1);
        name.setWrapMode(.word_char);
        name.setMaxWidthChars(24);
        name.setSelectable(1);
        self.details_body.append(name.as(gtk.Widget));
        const type_ = if (info.getContentType()) |t| gio.contentTypeGetDescription(t) else glib.strdup("File");
        defer glib.free(type_);
        _ = self.detail(@import("i18n").dtr("phyto", "Type"), type_);
        _ = self.detail(@import("i18n").dtr("phyto", "Location"), self.current().title);
        const is_directory = info.getFileType() == .directory;
        const size = u.sizeText(info);
        defer glib.free(size);
        const size_label = self.detail(@import("i18n").dtr("phyto", "Size"), if (is_directory) "Calculating…" else size);
        if (is_directory) {
            self.measureDetails(info, size_label);
            // The parent listing's monitor never reports changes inside a
            // child folder, so its cached identity (and the details key)
            // would stay stale; watch the folder itself to re-measure.
            const folder = u.file(info);
            self.details_monitor = folder.monitorDirectory(.{}, null, null);
            if (self.details_monitor) |m| _ = gio.FileMonitor.signals.changed.connect(m, *Window, detailsChanged, self, .{});
        }
        const date = u.dateText(info);
        defer glib.free(date);
        _ = self.detail(@import("i18n").dtr("phyto", "Modified"), date);
        _ = self.detail(@import("i18n").dtr("phyto", "Access"), if (info.hasAttribute("access::can-write") == 0) "Not reported" else if (info.getAttributeBoolean("access::can-write") != 0) "You can read and write" else "Read only");
        const properties = gtk.Button.newWithLabel(@import("i18n").dtr("phyto", "Properties"));
        properties.as(gtk.Widget).addCssClass("tonal");
        self.connect(properties, .properties);
        self.details_body.append(properties.as(gtk.Widget));
    }
    fn detailsChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, _: gio.FileMonitorEvent, self: *Window) callconv(.c) void {
        if (!self.closed) self.invalidateDetails();
    }
    fn detail(self: *Window, title: [*:0]const u8, value: [*:0]const u8) *gtk.Label {
        const row = u.box(.vertical, 4, "metadata");
        row.append(u.label(title, "secondary").as(gtk.Widget));
        const text = u.label(value, null);
        text.setWrap(1);
        text.setWrapMode(.word_char);
        text.setMaxWidthChars(24);
        text.setSelectable(1);
        row.append(text.as(gtk.Widget));
        self.details_body.append(row.as(gtk.Widget));
        return text;
    }
    const MeasureRequest = struct { owner: *Window, key: [:0]u8, label: *gtk.Label, file: *gio.File, bytes: u64 = 0, ok: bool = false };
    fn measureDetails(self: *Window, info: *gio.FileInfo, label: *gtk.Label) void {
        const cancel = gio.Cancellable.new();
        self.details_measure_cancel = cancel;
        self.app.as(gio.Application).hold();
        const request = a.create(MeasureRequest) catch unreachable;
        const file = u.file(info);
        file.ref();
        request.* = .{ .owner = self, .key = a.dupeSentinel(u8, self.details_key.?, 0) catch unreachable, .label = label, .file = file };
        // Keep the value label alive even if the pane is cleared before the
        // measurement lands; the key check below decides whether to use it.
        _ = label.as(object.Object).ref();
        const task = gio.Task.new(null, cancel, detailsMeasured, request);
        defer task.unref();
        task.setTaskData(request, null);
        task.runInThread(measureWorker);
    }
    fn measureWorker(task: *gio.Task, _: *object.Object, data: ?*anyopaque, cancel: ?*gio.Cancellable) callconv(.c) void {
        const request: *MeasureRequest = @ptrCast(@alignCast(data.?));
        if (@import("platform/measure.zig").folderSize(request.file, cancel)) |m| {
            request.bytes = m.bytes;
            request.ok = true;
        }
        task.returnBoolean(1);
    }
    fn detailsMeasured(_: ?*object.Object, _: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const request: *MeasureRequest = @ptrCast(@alignCast(data.?));
        const self = request.owner;
        defer {
            self.app.as(gio.Application).release();
            request.label.as(object.Object).unref();
            request.file.unref();
            a.free(request.key);
            a.destroy(request);
        }
        if (self.closed) return;
        const key = self.details_key orelse return;
        if (!std.mem.eql(u8, key, request.key)) return;
        const text = if (request.ok) glib.formatSize(request.bytes) else glib.strdup("Unavailable");
        defer glib.free(text);
        request.label.setText(text);
    }
    fn layout(self: *Window) void {
        @import("preview.zig").schedule();
        self.queueUpdate();
        if (self.closed) return;
        const narrow = self.width < 760;
        self.sidebar.as(gtk.Widget).setVisible(@intFromBool(!narrow));
        self.places_button.as(gtk.Widget).setVisible(@intFromBool(narrow));
        self.split_button.as(gtk.Widget).setVisible(@intFromBool(self.width >= 1100));
        self.jobs_button.as(gtk.Widget).setVisible(@intFromBool(self.width >= 1100));
        self.forward_button.as(gtk.Widget).setVisible(@intFromBool(self.width >= 1000));
        self.up_button.as(gtk.Widget).setVisible(@intFromBool(self.width >= 1000));
        self.home_button.as(gtk.Widget).setVisible(@intFromBool(self.width >= 1000));
        self.back_button.as(gtk.Widget).setVisible(@intFromBool(!narrow));
        self.details_button.as(gtk.Widget).setVisible(@intFromBool(self.width >= 1000));
        self.details.as(gtk.Widget).setVisible(@intFromBool(self.show_details and !self.split and self.width >= 1000 and !self.current().isNetwork()));
        self.search_scope.as(gtk.Widget).setVisible(@intFromBool(!narrow));
        self.pane_switch.as(gtk.Widget).setVisible(@intFromBool(self.split));
        for (&self.panes, 0..) |*p, i| {
            const visible = if (!self.split) i == self.active else if (self.width < 980) i == self.active else true;
            p.host.as(gtk.Widget).setVisible(@intFromBool(visible));
            for (p.tabs.items) |t| {
                const columns = t.list.getColumns();
                const modified: *gtk.ColumnViewColumn = @ptrCast(columns.getItem(2).?);
                modified.setVisible(@intFromBool(!narrow and !self.split));
                modified.unref();
            }
        }
        if (narrow) self.window.as(gtk.Widget).addCssClass("narrow") else self.window.as(gtk.Widget).removeCssClass("narrow");
    }
    fn realized(_: *gtk.Widget, self: *Window) callconv(.c) void {
        self.native_surface = self.window.as(gtk.Native).getSurface();
        if (self.native_surface) |surface| {
            surface.ref();
            self.native_signal = gdk.Surface.signals.layout.connect(surface, *Window, resized, self, .{});
            self.capabilities_signal = object.Object.signals.notify.connect(surface.as(object.Object), *Window, capabilitiesChanged, self, .{ .detail = "capabilities" });
            self.applyCapabilities(surface);
        }
    }
    // GTK only greys out buttons the compositor refuses, so leave them out.
    fn capabilitiesChanged(_: *object.Object, _: *object.ParamSpec, self: *Window) callconv(.c) void {
        if (self.native_surface) |surface| self.applyCapabilities(surface);
    }
    fn applyCapabilities(self: *Window, surface: *gdk.Surface) void {
        const toplevel = object.ext.cast(gdk.Toplevel, surface) orelse return;
        const caps = toplevel.getCapabilities();
        const controls: [*:0]const u8 = if (caps.minimize and caps.maximize)
            "menu:minimize,maximize,close"
        else if (caps.minimize)
            "menu:minimize,close"
        else if (caps.maximize)
            "menu:maximize,close"
        else
            "menu:close";
        self.header.setDecorationLayout(controls);
    }
    fn resized(_: *gdk.Surface, _: c_int, _: c_int, self: *Window) callconv(.c) void {
        if (!self.closed and self.resize_id == 0) self.resize_id = glib.idleAdd(resizeIdle, self);
    }
    fn resizeIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.resize_id = 0;
        self.width = self.window.as(gtk.Widget).getWidth();
        self.layout();
        return 0;
    }
    pub fn applyTheme(self: *Window) void {
        for ([_][*:0]const u8{ "dark", "light", "native", "compact" }) |class| self.window.as(gtk.Widget).removeCssClass(class);
        self.window.as(gtk.Widget).addCssClass(@import("appearance.zig").themeClass());
        if (self.options.compact) self.window.as(gtk.Widget).addCssClass("compact");
    }
    fn pathEntered(entry: *gtk.Entry, self: *Window) callconv(.c) void {
        const text = entry.as(gtk.Editable).getText();
        if (text[0] == 0) return;
        const parent = gio.File.newForUri(self.current().uri);
        defer parent.unref();
        const value = std.mem.span(text);
        const file = if (std.mem.eql(u8, value, "~")) blk: {
            self.home.ref();
            break :blk self.home;
        } else if (std.mem.startsWith(u8, value, "~/")) self.home.resolveRelativePath(text + 2) else if (std.mem.indexOf(u8, value, "://") != null or std.fs.path.isAbsolute(value)) gio.File.newForCommandlineArg(text) else parent.resolveRelativePath(text);
        defer file.unref();
        self.current().navigate(file, true);
        self.navigation.setVisibleChildName("breadcrumb");
        _ = (if (self.current().list_mode) self.current().list.as(gtk.Widget) else self.current().grid.as(gtk.Widget)).grabFocus();
    }
    fn searchChanged(entry: *gtk.SearchEntry, self: *Window) callconv(.c) void {
        if (!self.syncing) self.current().setQuery(std.mem.span(entry.as(gtk.Editable).getText()));
    }
    fn stopSearch(_: *gtk.SearchEntry, self: *Window) callconv(.c) void {
        self.closeSearch();
    }
    fn closeSearch(self: *Window) void {
        self.search_row.as(gtk.Widget).setVisible(0);
        self.current().setQuery("");
        self.sync();
    }
    pub fn dispatch(self: *Window, command: Command) void {
        if (self.closed) return;
        if (@import("actions.zig").fileAction(command)) {
            self.context.fresh(command);
            return;
        }
        self.context.close();
        if (self.status_message) |msg| {
            a.free(msg);
            self.status_message = null;
        }
        const t = self.current();
        switch (command) {
            .network_add => self.network_ui.edit(null, null),
            .network => {
                const f = gio.File.newForUri(@import("network_ui.zig").overview_uri);
                defer f.unref();
                t.navigate(f, true);
            },
            .back, .forward => {
                const uri = (if (command == .back) t.history.back() else t.history.forward()) orelse return;
                const f = gio.File.newForUri(uri);
                defer f.unref();
                t.navigate(f, false);
            },
            .up => {
                const f = gio.File.newForUri(t.uri);
                defer f.unref();
                const parent = f.getParent() orelse return;
                defer parent.unref();
                t.navigate(parent, true);
            },
            .home => t.navigate(self.home, true),
            .location => {
                t.focus_pending = false;
                const f = gio.File.newForUri(t.uri);
                defer f.unref();
                const text = f.getParseName();
                defer glib.free(text);
                self.path.as(gtk.Editable).setText(text);
                self.navigation.setVisibleChildName("entry");
                _ = self.path.as(gtk.Widget).grabFocus();
                self.path.as(gtk.Editable).selectRegion(0, -1);
            },
            .search => {
                t.focus_pending = false;
                if (self.search_row.as(gtk.Widget).getVisible() != 0) self.closeSearch() else {
                    self.search_row.as(gtk.Widget).setVisible(1);
                    _ = self.search.as(gtk.Widget).grabFocus();
                }
            },
            .refresh => t.refresh(),
            .grid, .list => {
                t.setView(command == .list);
                const mode: @import("platform/preferences.zig").ViewMode = if (command == .list) .list else .grid;
                if (self.preferences.view_mode != mode or self.preferences.save_error) {
                    self.preferences.view_mode = mode;
                    self.saveViewPreferences();
                }
            },
            .split => {
                self.split = !self.split;
                if (!self.split) self.active = 0 else {
                    // A new split starts the revealed pane with a single fresh
                    // Home tab instead of exposing placeholder tabs duplicated
                    // from the window's initial location.
                    self.clearPane(1 - self.active);
                    self.addTab(1 - self.active, self.home);
                }
                self.paned.setPosition(@divTrunc(@max(400, self.width - 256), 2));
                self.sync();
            },
            .switch_pane => {
                if (self.split) self.activatePane(1 - self.active);
            },
            .details => {
                self.show_details = !self.show_details;
                self.sync();
            },
            .hidden => {
                t.hidden = !t.hidden;
                t.filter.as(gtk.Filter).changed(.different);
                self.queueUpdate();
                if (self.preferences.show_hidden != t.hidden or self.preferences.save_error) {
                    self.preferences.show_hidden = t.hidden;
                    self.saveViewPreferences();
                }
            },
            .new_tab => {
                const f = gio.File.newForUri(t.uri);
                defer f.unref();
                self.addTab(self.active, f);
                self.sync();
            },
            .close_tab => self.tabCommand(t, .close_tab),
            .new_window => {
                const f = gio.File.newForUri(t.uri);
                defer f.unref();
                // A startup flag must not re-override windows opened after a menu choice.
                var opts = self.options;
                opts.theme = null;
                @import("main.zig").newWindow(self.app, f, opts);
            },
            .compact => {
                self.options.compact = !self.options.compact;
                self.applyTheme();
            },
            .operations => self.operations.present(),
            .sort_name, .sort_size, .sort_type, .sort_modified => {
                self.preferences.sort = switch (command) {
                    .sort_size => .size,
                    .sort_type => .type,
                    .sort_modified => .modified,
                    else => .name,
                };
                self.resort();
            },
            .reverse => {
                self.preferences.reverse = !self.preferences.reverse;
                self.resort();
            },
            .folders_first => {
                self.preferences.folders_first = !self.preferences.folders_first;
                self.resort();
            },
            .thumbnails, .preview_details => {
                if (command == .thumbnails) self.preferences.thumbnails = !self.preferences.thumbnails else self.preferences.preview_details = !self.preferences.preview_details;
                self.preferences.save();
                @import("main.zig").previewPreferencesChanged();
            },
            .advanced, .allow_delete => {
                if (command == .advanced) self.preferences.advanced = !self.preferences.advanced else self.preferences.allow_delete = !self.preferences.allow_delete;
                self.preferences.save();
                const action: *gio.SimpleAction = @ptrCast(object.ext.cast(gtk.ApplicationWindow, self.window).?.as(gio.ActionMap).lookupAction(@tagName(command)).?);
                action.setState(glib.Variant.newBoolean(@intFromBool(if (command == .advanced) self.preferences.advanced else self.preferences.allow_delete)));
            },
            else => {},
        }
    }
    pub fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Window) callconv(.c) c_int {
        if (@import("build_options").test_hooks and key == gdk.KEY_F12) {
            self.probe();
            return 1;
        }
        if (self.context.active) {
            if (key == gdk.KEY_Escape) {
                self.context.close();
                return 1;
            }
            // Let the native menu process arrows, activation and mnemonics.
            if (!mods.control_mask and !mods.alt_mask) return 0;
        }
        if (mods.control_mask) {
            const command: ?Command = switch (key) {
                gdk.KEY_l => .location,
                gdk.KEY_f => .search,
                gdk.KEY_h => .hidden,
                gdk.KEY_t => .new_tab,
                gdk.KEY_w => .close_tab,
                gdk.KEY_n, gdk.KEY_N => if (mods.shift_mask) .new_folder else .new_window,
                gdk.KEY_1 => .grid,
                gdk.KEY_2 => .list,
                else => null,
            };
            if (command) |c| {
                self.dispatch(c);
                return 1;
            }
            if (key == gdk.KEY_Tab or key == gdk.KEY_ISO_Left_Tab) {
                const p = &self.panes[self.active];
                p.selected = (p.selected + (if (mods.shift_mask) p.tabs.items.len - 1 else @as(usize, 1))) % p.tabs.items.len;
                p.stack.setVisibleChild(p.tabs.items[p.selected].root.as(gtk.Widget));
                self.rebuildTabs(self.active);
                self.sync();
                return 1;
            }
        }
        if (mods.alt_mask) {
            const command: ?Command = switch (key) {
                gdk.KEY_Left => .back,
                gdk.KEY_Right => .forward,
                gdk.KEY_Up => .up,
                gdk.KEY_Return => .properties,
                else => null,
            };
            if (command) |c| {
                self.dispatch(c);
                return 1;
            }
        }
        const focus = self.window.getFocus();
        const editing = self.navigation.getVisibleChild() == self.path.as(gtk.Widget) or (if (focus) |f| f == self.search.as(gtk.Widget) or f.isAncestor(self.search.as(gtk.Widget)) != 0 else false);
        if (!editing) {
            const view = if (self.current().list_mode) self.current().list.as(gtk.Widget) else self.current().grid.as(gtk.Widget);
            const in_files = if (focus) |f| f == view or f.isAncestor(view) != 0 else false;
            if (in_files and key == gdk.KEY_space and !mods.control_mask and !mods.shift_mask and !mods.alt_mask and !mods.super_mask) {
                const set = self.current().selection.as(gtk.SelectionModel).getSelection();
                defer set.unref();
                if (set.getSize() == 1) {
                    const selected_info = self.current().selected() orelse return 0;
                    defer selected_info.unref();
                    if (selected_info.getFileType() == .directory) return 0;
                    self.dispatch(.preview);
                    return 1;
                }
            }
            if (key == gdk.KEY_Menu or (key == gdk.KEY_F10 and mods.shift_mask)) {
                self.keyboardContext();
                return 1;
            }
            if (mods.control_mask and key == gdk.KEY_x) {
                self.dispatch(.cut);
                return 1;
            }
            if (mods.control_mask and (key == gdk.KEY_z or key == gdk.KEY_Z)) {
                self.dispatch(if (mods.shift_mask) .redo else .undo);
                return 1;
            }
            if (mods.control_mask and key == gdk.KEY_o) {
                self.dispatch(.open);
                return 1;
            }
            if (key == gdk.KEY_F4 and mods.shift_mask) {
                self.dispatch(.terminal);
                return 1;
            }
            if (mods.control_mask and key == gdk.KEY_c) {
                self.dispatch(.copy);
                return 1;
            }
            if (mods.control_mask and key == gdk.KEY_v) {
                self.dispatch(.paste);
                return 1;
            }
            if (key == gdk.KEY_F2) {
                self.dispatch(.rename);
                return 1;
            }
            if (key == gdk.KEY_Delete) {
                self.dispatch(if (mods.shift_mask) .delete else .trash);
                return 1;
            }
        }
        if (key == gdk.KEY_F3) {
            self.dispatch(.split);
            return 1;
        }
        if (key == gdk.KEY_F5) {
            self.dispatch(.refresh);
            return 1;
        }
        if (key == gdk.KEY_F6) {
            self.dispatch(.switch_pane);
            return 1;
        }
        if (key == gdk.KEY_Escape) {
            self.navigation.setVisibleChildName("breadcrumb");
            self.closeSearch();
            self.places_popover.popdown();
            return 1;
        }
        return 0;
    }
    const ProbeWidget = struct { label: []const u8, kind: []const u8, x: f64, y: f64, width: c_int, height: c_int, menu: bool, sensitive: bool, thumbnail_uri: []const u8 = "" };
    fn probeWidgets(self: *Window, widget: *gtk.Widget, result: *std.ArrayList(ProbeWidget)) void {
        self.probeWidgetsAt(widget, self.window.as(gtk.Widget), result);
    }
    fn probeWidgetsAt(self: *Window, widget: *gtk.Widget, origin: *gtk.Widget, result: *std.ArrayList(ProbeWidget)) void {
        if (widget.getMapped() == 0) return;
        var label: ?[*:0]const u8 = null;
        var kind: []const u8 = "label";
        var thumbnail_uri: []const u8 = "";
        if (widget.as(object.Object).getData("phyto-item")) |raw| {
            const item: *gtk.ListItem = @ptrCast(@alignCast(raw));
            if (item.getItem()) |obj| {
                const info = object.ext.cast(gio.FileInfo, obj).?;
                label = info.getDisplayName();
                kind = "file";
                if (widget.getFirstChild()) |visual| if (visual.as(object.Object).getData("phyto-preview") != null) {
                    const slot = @import("preview.zig").Slot.from(visual);
                    if (slot.entry) |e| if (e.texture != null) {
                        thumbnail_uri = e.uri;
                    };
                };
            }
        } else if (object.ext.cast(gtk.Label, widget)) |text| label = text.getText();
        if (label) |text| if (text[0] != 0) {
            var x: f64 = 0;
            var y: f64 = 0;
            if (widget.translateCoordinates(origin, 0, 0, &x, &y) != 0) result.append(a, .{ .label = std.mem.span(text), .kind = kind, .x = x, .y = y, .width = widget.getWidth(), .height = widget.getHeight(), .menu = if (self.context.popover) |p| widget.isAncestor(p.as(gtk.Widget)) != 0 else false, .sensitive = widget.isSensitive() != 0, .thumbnail_uri = thumbnail_uri }) catch unreachable;
        };
        var child = widget.getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) self.probeWidgetsAt(w, origin, result);
    }
    pub fn probe(self: *Window) void {
        const t = self.current();
        const selection = t.selection.as(gtk.SelectionModel).getSelection();
        defer selection.unref();
        const selected = t.selected();
        defer if (selected) |i| i.unref();
        var realized_rows: usize = 0;
        var child = t.grid.as(gtk.Widget).getFirstChild();
        while (child) |c| : (child = c.getNextSibling()) {
            realized_rows += 1;
        }
        var widgets: std.ArrayList(ProbeWidget) = .empty;
        defer widgets.deinit(a);
        self.probeWidgets(self.window.as(gtk.Widget), &widgets);
        var dialog_widgets: std.ArrayList(ProbeWidget) = .empty;
        defer dialog_widgets.deinit(a);
        if (self.network_ui.editor) |e| self.probeWidgetsAt(e.dialog.as(gtk.Widget), e.dialog.as(gtk.Widget), &dialog_widgets);
        var operation_widgets: std.ArrayList(ProbeWidget) = .empty;
        defer operation_widgets.deinit(a);
        if (self.operations.dialog) |d| self.probeWidgetsAt(d.as(gtk.Widget), d.as(gtk.Widget), &operation_widgets);
        var message_widgets: std.ArrayList(ProbeWidget) = .empty;
        defer message_widgets.deinit(a);
        if (self.message_dialog) |d| self.probeWidgetsAt(d.as(gtk.Widget), d.as(gtk.Widget), &message_widgets);
        var properties_widgets: std.ArrayList(ProbeWidget) = .empty;
        defer properties_widgets.deinit(a);
        if (self.properties_dialog) |d| self.probeWidgetsAt(d.as(gtk.Widget), d.as(gtk.Widget), &properties_widgets);
        const json = std.json.Stringify.valueAlloc(a, .{
            .network_dialog_widgets = dialog_widgets.items,
            .operation_dialog_widgets = operation_widgets.items,
            .message_dialog_widgets = message_widgets.items,
            .properties_dialog_widgets = properties_widgets.items,
            .network_profiles = @import("platform/network_mounts.zig").shared.?.store.profiles.items,
            .network_states = @import("platform/network_mounts.zig").shared.?.entries.items,
            .network_attempts = @import("platform/network_mounts.zig").shared.?.attempts,
            .network_requests = @import("platform/network_mounts.zig").shared.?.requests.items.len,
            .network_editor = self.network_ui.editor != null,
            .network_error = if (self.network_ui.editor) |e| std.mem.span(e.error_label.getText()) else "",
            .realized_grid_children = realized_rows,
            .thumbnail_slots_ready = @import("preview.zig").readyCount(),
            .preview_memory = @import("previews").scheduler.memory,
            .preview_heavy_jobs = @import("previews").scheduler.heavy_running,
            .preview_jobs = @import("previews").scheduler.running,
            .preview_started = @import("previews").scheduler.started,
            .preview_max_main_loop_gap_us = @import("previews").scheduler.max_main_loop_gap_us,
            .preview_cache_hits = @import("previews").scheduler.hits,
            .quick_preview = self.quick_preview != null,
            .quick_surface = if (self.quick_preview) |q| std.mem.span(q.slot.root.getVisibleChildName() orelse "none") else "closed",
            .quick_paintable = if (self.quick_preview) |q| q.slot.picture.getPaintable() != null else false,
            .quick_caption = if (self.quick_preview) |q| if (q.slot.entry) |e| e.caption orelse "" else "" else "",
            .quick_kind = if (self.quick_preview) |q| if (q.slot.entry) |e| if (e.state == .ready) @tagName(e.kind) else "pending" else "pending" else "closed",
            .thumbnails_enabled = self.preferences.thumbnails,
            .details_preview_enabled = self.preferences.preview_details,
            .focus_name = if (self.window.getFocus()) |f| std.mem.span(f.getName()) else "none",
            .focus_empty_trash = if (self.window.getFocus()) |f| f == self.empty_trash_button.as(gtk.Widget) else false,
            .uri = t.uri,
            .title = t.title,
            .query = t.query,
            .count = t.selection.as(gio.ListModel).getNItems(),
            .loading = t.directory.isLoading() != 0,
            .failed = t.directory.getError() != null,
            .selected = selection.getSize(),
            .selected_name = if (selected) |i| std.mem.span(i.getDisplayName()) else "",
            .list = t.list_mode,
            .hidden = t.hidden,
            .view_child = std.mem.span(t.views.getVisibleChildName() orelse "none"),
            .preferences_save_error = self.preferences.save_error,
            .theme_mode = @import("appearance.zig").modeTag(),
            .theme_subscribed = @import("appearance.zig").subscribed(),
            .theme_revision = @import("appearance.zig").revision(),
            .theme_native = @import("appearance.zig").isNative(),
            .theme_class = @import("appearance.zig").themeClass(),
            .theme_accent = @import("appearance.zig").accent(),
            .theme_foreground = @import("appearance.zig").foreground(),
            .split = self.split,
            .active = self.active,
            .tabs = .{ self.panes[0].tabs.items.len, self.panes[1].tabs.items.len },
            .left_visible = self.panes[0].host.as(gtk.Widget).getVisible() != 0,
            .right_visible = self.panes[1].host.as(gtk.Widget).getVisible() != 0,
            .width = self.width,
            .height = self.window.as(gtk.Widget).getHeight(),
            .details = self.details.as(gtk.Widget).getVisible() != 0,
            .sidebar = self.sidebar.as(gtk.Widget).getVisible() != 0,
            .trash_icon = blk: {
                var place_child = self.sidebar_content.as(gtk.Widget).getFirstChild();
                while (place_child) |w| : (place_child = w.getNextSibling()) {
                    if (w.as(object.Object).getData("phyto-trash-icon")) |raw| {
                        const icon: *gtk.Image = @ptrCast(@alignCast(raw));
                        break :blk if (icon.getIconName()) |n| std.mem.span(n) else "";
                    }
                }
                break :blk "";
            },
            .widgets = widgets.items,
            .write_capable = if (t.directory_info) |i| i.getAttributeBoolean("access::can-write") != 0 else false,
            .operation_result = self.operations.result,
            .context_open = self.context.active,
            .context_count = if (self.context.snapshot) |c| c.items.items.len else 0,
            .context_kind = if (self.context.snapshot) |c| @tagName(c.kind) else "none",
            .clipboard_count = self.clipboard.files.items.len,
            .clipboard_cut = self.clipboard.cut,
            .undo_count = self.operations.undo_stack.items.len,
            .redo_count = self.operations.redo_stack.items.len,
            .busy = self.operations.busy,
            .conflict = self.operations.conflict,
        }, .{}) catch return;
        defer a.free(json);
        const text = u.format("PHYTO_PROBE {s}\n", .{json});
        defer a.free(text);
        glib.print("%s", text.ptr);
    }
    fn saveViewPreferences(self: *Window) void {
        self.preferences.save();
        if (self.preferences.save_error) self.message(@import("i18n").dtr("phyto", "Preferences were not saved"), "The preferences file could not be written. Check the configuration directory permissions.");
    }
    pub fn message(self: *Window, title: [*:0]const u8, text: [*:0]const u8) void {
        if (self.closed) return;
        if (self.message_dialog) |old| old.as(gtk.Window).destroy();
        const dialog = gtk.Dialog.new();
        self.message_dialog = dialog;
        dialog.as(gtk.Widget).addCssClass("phyto-root");
        dialog.as(gtk.Widget).addCssClass(@import("appearance.zig").themeClass());
        dialog.as(gtk.Window).setTitle(title);
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(420, -1);
        const body = dialog.getContentArea();
        body.as(gtk.Widget).addCssClass("dialog-body");
        body.append(u.label(title, "state-title").as(gtk.Widget));
        const caption = u.label(text, null);
        caption.setWrap(1);
        caption.setWrapMode(.word_char);
        caption.setMaxWidthChars(50);
        caption.setSelectable(1);
        const scroll = u.scroll(caption.as(gtk.Widget));
        scroll.setMaxContentHeight(420);
        scroll.setPropagateNaturalHeight(1);
        body.append(scroll.as(gtk.Widget));
        _ = dialog.addButton("Close", @backingInt(gtk.ResponseType.close));
        _ = gtk.Dialog.signals.response.connect(dialog, *Window, messageResponse, self, .{});
        if (@import("build_options").test_hooks) {
            const keys = gtk.EventControllerKey.new();
            _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Window, messageKey, self, .{});
            dialog.as(gtk.Widget).addController(keys.as(gtk.EventController));
        }
        dialog.as(gtk.Window).present();
    }
    fn messageResponse(dialog: *gtk.Dialog, _: c_int, self: *Window) callconv(.c) void {
        self.message_dialog = null;
        dialog.as(gtk.Window).destroy();
    }
    fn messageKey(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, _: gdk.ModifierType, self: *Window) callconv(.c) c_int {
        if (key == gdk.KEY_F12) {
            self.probe();
            return 1;
        }
        return 0;
    }
    const ExtractAsk = struct { owner: *Window, file: *gio.File, tool: @import("platform/applications.zig").Extractor };
    fn askExtract(self: *Window, file: *gio.File, info: *gio.FileInfo, tool: @import("platform/applications.zig").Extractor) void {
        const r = a.create(ExtractAsk) catch unreachable;
        file.ref();
        r.* = .{ .owner = self, .file = file, .tool = tool };
        self.app.as(gio.Application).hold();
        const title = @import("i18n").dtr("phyto", "Extract archive?");
        const dialog = gtk.Dialog.new();
        dialog.as(gtk.Widget).addCssClass("phyto-root");
        dialog.as(gtk.Widget).addCssClass(@import("appearance.zig").themeClass());
        dialog.as(gtk.Window).setTitle(title);
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setDestroyWithParent(1);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(420, -1);
        const body = dialog.getContentArea();
        body.as(gtk.Widget).addCssClass("dialog-body");
        body.append(u.label(info.getName(), "state-title").as(gtk.Widget));
        const caption = u.label(@import("i18n").dtr("phyto", "This is an archive. Extract its contents into a new folder named after it?"), null);
        caption.setWrap(1);
        caption.setWrapMode(.word_char);
        caption.setMaxWidthChars(50);
        body.append(caption.as(gtk.Widget));
        _ = dialog.addButton(@import("i18n").dtr("phyto", "Cancel"), 0);
        _ = dialog.addButton(@import("i18n").dtr("phyto", "Extract here"), 1);
        dialog.setDefaultResponse(1);
        dialog.as(object.Object).setDataFull("phyto-extract", r, extractAskFreed);
        _ = gtk.Dialog.signals.response.connect(dialog, *ExtractAsk, extractAskResponse, r, .{});
        dialog.as(gtk.Window).present();
    }
    fn extractAskResponse(dialog: *gtk.Dialog, response: c_int, r: *ExtractAsk) callconv(.c) void {
        if (response == 1 and !r.owner.closed) {
            @import("platform/applications.zig").extractHere(r.owner, r.file, r.tool);
            r.owner.current().scheduleRefresh();
        }
        dialog.as(gtk.Window).destroy();
    }
    fn extractAskFreed(data: ?*anyopaque) callconv(.c) void {
        const r: *ExtractAsk = @ptrCast(@alignCast(data.?));
        r.file.unref();
        r.owner.app.as(gio.Application).release();
        a.destroy(r);
    }
    const RunAsk = struct { owner: *Window, file: *gio.File, needs_chmod: bool };
    fn askRun(self: *Window, file: *gio.File, info: *gio.FileInfo, needs_chmod: bool) void {
        const r = a.create(RunAsk) catch unreachable;
        file.ref();
        r.* = .{ .owner = self, .file = file, .needs_chmod = needs_chmod };
        self.app.as(gio.Application).hold();
        const dialog = gtk.Dialog.new();
        dialog.as(gtk.Widget).addCssClass("phyto-root");
        dialog.as(gtk.Widget).addCssClass(@import("appearance.zig").themeClass());
        dialog.as(gtk.Window).setTitle(@import("i18n").dtr("phyto", "Run executable?"));
        dialog.as(gtk.Window).setTransientFor(self.window);
        dialog.as(gtk.Window).setDestroyWithParent(1);
        dialog.as(gtk.Window).setModal(1);
        dialog.as(gtk.Window).setDefaultSize(420, -1);
        const body = dialog.getContentArea();
        body.as(gtk.Widget).addCssClass("dialog-body");
        body.append(u.label(info.getName(), "state-title").as(gtk.Widget));
        const caption = u.label(if (needs_chmod)
            @import("i18n").dtr("phyto", "This file is not marked as executable. It will be made executable and run as a program. Only run programs from sources you trust.")
        else
            @import("i18n").dtr("phyto", "This file will be run as a program. Only run programs from sources you trust."), null);
        caption.setWrap(1);
        caption.setWrapMode(.word_char);
        caption.setMaxWidthChars(50);
        body.append(caption.as(gtk.Widget));
        _ = dialog.addButton(@import("i18n").dtr("phyto", "Cancel"), 0);
        const ok = dialog.addButton(if (needs_chmod) @import("i18n").dtr("phyto", "Make executable and run") else @import("i18n").dtr("phyto", "Run"), 1);
        ok.addCssClass("destructive-action");
        dialog.setDefaultResponse(0);
        dialog.as(object.Object).setDataFull("phyto-run", r, runAskFreed);
        _ = gtk.Dialog.signals.response.connect(dialog, *RunAsk, runAskResponse, r, .{});
        dialog.as(gtk.Window).present();
    }
    fn runAskResponse(dialog: *gtk.Dialog, response: c_int, r: *RunAsk) callconv(.c) void {
        defer dialog.as(gtk.Window).destroy();
        if (response != 1 or r.owner.closed) return;
        const apps = @import("platform/applications.zig");
        if (r.needs_chmod and !apps.makeExecutable(r.owner, r.file)) return;
        apps.runExecutable(r.owner, r.file);
    }
    fn runAskFreed(data: ?*anyopaque) callconv(.c) void {
        const r: *RunAsk = @ptrCast(@alignCast(data.?));
        r.file.unref();
        r.owner.app.as(gio.Application).release();
        a.destroy(r);
    }
    pub fn openFile(self: *Window, file: *gio.File, info: *gio.FileInfo) void {
        if (std.mem.endsWith(u8, std.mem.span(info.getName()), ".desktop")) {
            self.message(@import("i18n").dtr("phyto", "Executable file"), "Executable files are not launched by double-click. Open them deliberately using another application.");
            return;
        }
        if (@import("platform/applications.zig").runnable(info)) |needs_chmod| {
            if (file.getPath()) |path| {
                glib.free(path);
                self.askRun(file, info, needs_chmod);
                return;
            }
            self.message(@import("i18n").dtr("phyto", "Executable file"), "Executable files are not launched by double-click. Open them deliberately using another application.");
            return;
        }
        if (@import("platform/applications.zig").extractorForMime(std.mem.span(info.getContentType() orelse ""))) |tool| {
            self.askExtract(file, info, tool);
            return;
        }
        const uri = file.getUri();
        defer glib.free(uri);
        const context = gdk.Display.getDefault().?.getAppLaunchContext();
        defer context.unref();
        self.app.as(gio.Application).hold();
        gio.AppInfo.launchDefaultForUriAsync(uri, context.as(gio.AppLaunchContext), null, launched, self);
    }
    fn launched(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(data.?));
        var err: ?*glib.Error = null;
        if (gio.AppInfo.launchDefaultForUriFinish(result, &err) == 0) if (err) |e| {
            defer e.free();
            self.message(@import("i18n").dtr("phyto", "Could not open file"), e.f_message orelse "Unknown I/O error");
        };
        self.app.as(gio.Application).release();
    }
    fn closing(_: *gtk.Window, self: *Window) callconv(.c) c_int {
        if (self.operations.busy) {
            self.operations.present();
            return 1;
        }
        @import("main.zig").networkWindowClosing(self);
        self.network_ui.close();
        self.context.stop();
        self.clipboard.stop();
        self.background_cancel.cancel();
        if (self.details_measure_cancel) |c| {
            c.cancel();
            c.unref();
            self.details_measure_cancel = null;
        }
        if (self.details_monitor) |m| {
            _ = m.cancel();
            m.unref();
            self.details_monitor = null;
        }
        if (self.trash_monitor) |m| {
            _ = m.cancel();
            m.unref();
            self.trash_monitor = null;
        }
        if (self.trash_update_id != 0) {
            _ = glib.Source.remove(self.trash_update_id);
            self.trash_update_id = 0;
        }
        for (self.volume_signals) |signal| object.signalHandlerDisconnect(self.volume_monitor.as(object.Object), signal);
        self.closed = true;
        if (self.quick_preview) |q| q.window.close();
        if (self.update_id != 0) {
            _ = glib.Source.remove(self.update_id);
            self.update_id = 0;
        }
        if (self.resize_id != 0) {
            _ = glib.Source.remove(self.resize_id);
            self.resize_id = 0;
        }
        if (self.native_surface) |s| {
            if (self.native_signal != 0) object.signalHandlerDisconnect(s.as(object.Object), self.native_signal);
            if (self.capabilities_signal != 0) object.signalHandlerDisconnect(s.as(object.Object), self.capabilities_signal);
            self.native_signal = 0;
            self.capabilities_signal = 0;
            s.unref();
            self.native_surface = null;
        }
        self.operations.closeDialogs();
        if (self.message_dialog) |d| {
            d.as(gtk.Window).destroy();
            self.message_dialog = null;
        }
        if (self.properties_dialog) |d| {
            d.as(gtk.Window).destroy();
            self.properties_dialog = null;
        }
        for (&self.panes) |*p| for (p.tabs.items) |t| {
            t.ready = false;
            t.directory.setFile(null);
        };
        // Release closed-window widgets/models immediately, even if another
        // window or an outstanding launch request keeps the process alive.
        // The details container can be retained by GTK layout/focus bookkeeping
        // after its window is detached. Release the selected-file preview now.
        u.clear(self.details_body);
        self.window.setChild(null);
        for (&self.panes) |*p| {
            for (p.tabs.items) |t| t.destroy();
            p.tabs.clearRetainingCapacity();
        }
        return 0;
    }
    pub fn destroy(self: *Window) void {
        if (!self.closed) {
            _ = closing(self.window, self);
            self.window.destroy();
        }
        for (&self.panes) |*p| {
            for (p.tabs.items) |t| t.destroy();
            p.tabs.deinit(a);
        }
        self.operations.deinit();
        self.home.unref();
        self.context.deinit();
        self.clipboard.deinit();
        self.preferences.release();
        if (self.details_key) |key| a.free(key);
        if (self.details_measure_cancel) |c| c.unref();
        self.volume_monitor.unref();
        self.background_cancel.unref();
        if (self.status_message) |msg| a.free(msg);
        a.destroy(self);
    }
};

extern "c" fn g_volume_monitor_get_mounts(*gio.VolumeMonitor) ?*glib.List;
extern "c" fn g_volume_monitor_get_volumes(*gio.VolumeMonitor) ?*glib.List;
