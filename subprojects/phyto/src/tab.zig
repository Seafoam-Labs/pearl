const std = @import("std");
const u = @import("ui.zig");
const gtk = u.gtk;
const gio = u.gio;
const glib = u.glib;
const object = u.object;
const a = u.a;
const preview = @import("preview.zig");
const Window = @import("window.zig").Window;
const History = @import("core/model.zig").History;
const Sort = @import("platform/preferences.zig").Sort;

pub const Tab = struct {
    owner: *Window,
    id: u64,
    generation: u64 = 0,
    directory_info: ?*gio.FileInfo = null,
    metadata_cancel: ?*gio.Cancellable = null,
    sorter: *gtk.CustomSorter,
    pane: usize,
    root: *gtk.Stack,
    views: *gtk.Stack,
    network_body: *gtk.Box,
    grid: *gtk.GridView,
    list: *gtk.ColumnView,
    directory: *gtk.DirectoryList,
    filter: *gtk.CustomFilter,
    selection: *gtk.MultiSelection,
    error_label: *gtk.Label,
    error_title: *gtk.Label,
    history: History = .{ .allocator = a },
    uri: [:0]u8,
    title: [:0]u8,
    query: [:0]u8,
    hidden: bool = false,
    list_mode: bool = false,
    alive: bool = true,
    ready: bool = false,
    focus_pending: bool = false,
    refresh_id: c_uint = 0,
    diff: *@import("directory_model.zig").Model,
    pub fn create(owner: *Window, pane: usize, file: *gio.File) *Tab {
        const self = a.create(Tab) catch @panic("Out of memory");
        const root = gtk.Stack.new();
        root.setHhomogeneous(0);
        root.setVhomogeneous(0);
        _ = root.as(object.Object).refSink();
        root.as(gtk.Widget).setVexpand(1);
        root.as(gtk.Widget).setHexpand(1);
        const directory = gtk.DirectoryList.new("standard::*,time::modified,time::modified-usec,access::*,trash::*", null);
        directory.setIoPriority(200);
        directory.setMonitored(1);
        const filter = gtk.CustomFilter.new(matches, self, null);
        filter.ref();
        const diff = @import("directory_model.zig").Model.new(directory);
        diff.ref();
        const filtered = gtk.FilterListModel.new(diff.as(gio.ListModel), filter.as(gtk.Filter));
        const sorter = gtk.CustomSorter.new(compare, self, null);
        sorter.ref();
        const sorted = gtk.SortListModel.new(filtered.as(gio.ListModel), sorter.as(gtk.Sorter));
        const selection = gtk.MultiSelection.new(sorted.as(gio.ListModel));
        selection.ref();
        const gf = factory(.grid);
        const grid = gtk.GridView.new(selection.as(gtk.SelectionModel), gf.as(gtk.ListItemFactory));
        grid.setMinColumns(1);
        grid.setMaxColumns(16);
        grid.setEnableRubberband(1);
        grid.as(gtk.Widget).addCssClass("files-grid");
        u.name(grid.as(gtk.Widget), "Files in icon view");
        selection.ref();
        const list = gtk.ColumnView.new(selection.as(gtk.SelectionModel));
        list.setEnableRubberband(1);
        list.as(gtk.Widget).addCssClass("files-list");
        u.name(list.as(gtk.Widget), "Files in detailed list");
        inline for (.{ .{ "Name", Column.name, compareName }, .{ "Size", Column.size, compareSize }, .{ "Modified", Column.modified, compareModified } }) |col| {
            const f = factory(col[1]);
            const c = gtk.ColumnViewColumn.new(col[0], f.as(gtk.ListItemFactory));
            const column_sorter = gtk.CustomSorter.new(col[2], self, null);
            c.setSorter(column_sorter.as(gtk.Sorter));
            column_sorter.unref();
            c.setExpand(@intFromBool(col[1] == .name));
            if (col[1] != .name) c.setFixedWidth(if (col[1] == .size) 88 else 156);
            list.appendColumn(c);
            c.unref();
        }
        // The column view's sorter drives header-click sorting in the list; the
        // preferences sorter keeps grid view (and unsorted headers) in order.
        const multi = gtk.MultiSorter.new();
        // append() is transfer-full: hand it an owned ref. The column view's
        // sorter is borrowed (get_sorter is transfer-none), and the preferences
        // sorter's Tab-owned ref must survive for destroy(), so ref both first.
        if (list.getSorter()) |view_sorter| {
            view_sorter.ref();
            multi.append(view_sorter);
        }
        sorter.ref();
        multi.append(sorter.as(gtk.Sorter));
        sorted.setSorter(multi.as(gtk.Sorter));
        multi.unref();
        const views = gtk.Stack.new();
        views.setHhomogeneous(0);
        views.setVhomogeneous(0);
        const grid_scroll = u.scroll(grid.as(gtk.Widget));
        const list_scroll = u.scroll(list.as(gtk.Widget));
        for ([_]*gtk.ScrolledWindow{ grid_scroll, list_scroll }) |scroll| {
            _ = gtk.Adjustment.signals.value_changed.connect(scroll.getVadjustment(), ?*anyopaque, preview.scrolled, null, .{});
            _ = gtk.Adjustment.signals.changed.connect(scroll.getVadjustment(), ?*anyopaque, preview.scrolled, null, .{});
        }
        _ = views.addNamed(grid_scroll.as(gtk.Widget), "grid");
        _ = views.addNamed(list_scroll.as(gtk.Widget), "list");
        _ = root.addNamed(views.as(gtk.Widget), "files");
        const empty = u.box(.vertical, 12, "empty-state");
        empty.as(gtk.Widget).setHalign(.center);
        empty.as(gtk.Widget).setValign(.center);
        empty.append(u.image("folder-symbolic", 48).as(gtk.Widget));
        const error_title = u.label(@import("i18n").dtr("phyto", "This folder is empty"), "state-title");
        empty.append(error_title.as(gtk.Widget));
        const error_label = u.label(@import("i18n").dtr("phyto", "Create a folder, or choose another location."), "secondary");
        error_label.setWrap(1);
        error_label.setMaxWidthChars(42);
        error_label.setJustify(.center);
        empty.append(error_label.as(gtk.Widget));
        const retry = gtk.Button.newWithLabel(@import("i18n").dtr("phyto", "Refresh folder"));
        _ = gtk.Button.signals.clicked.connect(retry, *Tab, refreshClicked, self, .{});
        retry.as(gtk.Widget).setHalign(.center);
        empty.append(retry.as(gtk.Widget));
        _ = root.addNamed(empty.as(gtk.Widget), "empty");
        const network_body = u.box(.vertical, 12, "network-page");
        _ = root.addNamed(u.scroll(network_body.as(gtk.Widget)).as(gtk.Widget), "network");
        owner.next_tab_id += 1;
        self.* = .{ .id = owner.next_tab_id, .sorter = sorter, .owner = owner, .pane = pane, .root = root, .views = views, .network_body = network_body, .grid = grid, .list = list, .directory = directory, .diff = diff, .filter = filter, .selection = selection, .error_label = error_label, .error_title = error_title, .uri = a.dupeSentinel(u8, "", 0) catch unreachable, .title = a.dupeSentinel(u8, "", 0) catch unreachable, .query = a.dupeSentinel(u8, "", 0) catch unreachable };
        // Restore before enumeration, without syncing a tab not yet in its pane.
        self.list_mode = owner.preferences.view_mode == .list;
        self.hidden = owner.preferences.show_hidden;
        views.setVisibleChildName(if (self.list_mode) "list" else "grid");
        _ = object.Object.signals.notify.connect(directory.as(object.Object), *Tab, directoryChanged, self, .{});
        _ = gtk.SelectionModel.signals.selection_changed.connect(selection.as(gtk.SelectionModel), *Tab, selectionChanged, self, .{});
        _ = gio.ListModel.signals.items_changed.connect(selection.as(gio.ListModel), *Tab, itemsChanged, self, .{});
        _ = gtk.GridView.signals.activate.connect(grid, *Tab, activated, self, .{});
        _ = gtk.ColumnView.signals.activate.connect(list, *Tab, activatedList, self, .{});
        const click = gtk.GestureClick.new();
        click.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.pressed.connect(click, *Tab, pressed, self, .{});
        root.as(gtk.Widget).addController(click.as(gtk.EventController));
        const secondary = gtk.GestureClick.new();
        secondary.as(gtk.GestureSingle).setButton(3);
        secondary.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.pressed.connect(secondary, *Tab, secondaryPressed, self, .{});
        root.as(gtk.Widget).addController(secondary.as(gtk.EventController));
        const touch = gtk.GestureLongPress.new();
        touch.as(gtk.GestureSingle).setTouchOnly(1);
        _ = gtk.GestureLongPress.signals.pressed.connect(touch, *Tab, longPressed, self, .{});
        root.as(gtk.Widget).addController(touch.as(gtk.EventController));
        @import("dnd.zig").attachTab(self);
        self.navigate(file, true);
        self.ready = true;
        return self;
    }
    pub fn destroy(self: *Tab) void {
        self.invalidate();
        self.alive = false;
        if (self.refresh_id != 0) {
            _ = glib.Source.remove(self.refresh_id);
            self.refresh_id = 0;
        }
        self.diff.destroy();
        if (self.metadata_cancel) |c| {
            c.cancel();
            c.unref();
        }
        if (self.directory_info) |i| i.unref();
        self.sorter.unref();
        self.directory.setFile(null);
        self.root.unref();
        self.selection.unref();
        self.filter.unref();
        self.diff.unref();
        self.directory.unref();
        self.history.deinit();
        a.free(self.uri);
        a.free(self.title);
        a.free(self.query);
        a.destroy(self);
    }
    pub fn isNetwork(self: *Tab) bool {
        return std.mem.eql(u8, self.uri, @import("network_ui.zig").overview_uri);
    }
    pub fn refreshNetwork(self: *Tab) void {
        if (self.isNetwork()) self.owner.network_ui.fillNetwork(self.network_body, self.id);
    }
    pub fn navigate(self: *Tab, file: *gio.File, add_history: bool) void {
        if (file.hasUriScheme("phyto-network") != 0) {
            self.invalidate();
            self.generation += 1;
            if (self.metadata_cancel) |cancel| cancel.cancel();
            if (self.directory_info) |info| info.unref();
            self.directory_info = null;
            self.directory.setFile(null);
            a.free(self.uri);
            a.free(self.title);
            self.uri = a.dupeSentinel(u8, @import("network_ui.zig").overview_uri, 0) catch unreachable;
            self.title = a.dupeSentinel(u8, "Network", 0) catch unreachable;
            if (add_history) self.history.visit(self.uri) catch {};
            self.refreshNetwork();
            self.root.setVisibleChildName("network");
            if (self.ready) {
                self.owner.rebuildTabs(self.pane);
                self.owner.sync();
            }
            self.owner.queueUpdate();
            return;
        }
        self.invalidate();
        self.generation += 1;
        if (self.directory_info) |i| i.unref();
        self.directory_info = null;
        if (self.metadata_cancel) |c| {
            c.cancel();
            c.unref();
        }
        self.metadata_cancel = gio.Cancellable.new();
        const request = a.create(Metadata) catch unreachable;
        request.* = .{ .owner = self.owner, .id = self.id, .generation = self.generation };
        self.owner.app.as(gio.Application).hold();
        file.queryInfoAsync("standard::*,access::*", .{}, 0, self.metadata_cancel, metadataReady, request);
        const uri = file.getUri();
        defer glib.free(uri);
        if (add_history) self.history.visit(std.mem.span(uri)) catch return;
        const title = file.getBasename() orelse glib.strdup("Files");
        defer glib.free(title);
        a.free(self.uri);
        a.free(self.title);
        self.uri = a.dupeSentinel(u8, std.mem.span(uri), 0) catch unreachable;
        self.title = a.dupeSentinel(u8, if (file.equal(self.owner.home) != 0) "Home" else std.mem.span(title), 0) catch unreachable;
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        self.directory.setFile(file);
        if (self.ready) {
            self.focus_pending = true;
            self.owner.rebuildTabs(self.pane);
            self.owner.sync();
        }
    }
    pub fn refresh(self: *Tab) void {
        if (self.isNetwork()) {
            self.refreshNetwork();
            return;
        }
        self.invalidate();
        self.generation += 1;
        const f = gio.File.newForUri(self.uri);
        defer f.unref();
        self.directory.setFile(null);
        self.directory.setFile(f);
    }
    /// Spawned writers (archives, extractions) change the directory outside
    /// the operation engine. Re-enumerate and diff against the live listing so
    /// only new or changed items update (correct size/icon) without flashing
    /// every icon or dropping the selection. Coalesced per tab so a burst of
    /// spawns schedules a single refresh.
    pub fn scheduleRefresh(self: *Tab) void {
        if (self.refresh_id == 0) self.refresh_id = glib.timeoutAdd(500, refreshTimeout, self);
    }
    fn refreshTimeout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Tab = @ptrCast(@alignCast(data.?));
        self.refresh_id = 0;
        if (self.alive and !self.owner.closed) {
            self.diff.refresh();
            self.owner.invalidateDetails();
        }
        return 0;
    }
    pub fn setQuery(self: *Tab, query: []const u8) void {
        self.invalidate();
        a.free(self.query);
        self.query = a.dupeSentinel(u8, query, 0) catch unreachable;
        self.filter.as(gtk.Filter).changed(.different);
        self.owner.queueUpdate();
    }
    pub fn setView(self: *Tab, list: bool) void {
        self.invalidate();
        self.list_mode = list;
        self.views.setVisibleChildName(if (list) "list" else "grid");
        self.owner.sync();
    }
    pub fn selected(self: *Tab) ?*gio.FileInfo {
        const set = self.selection.as(gtk.SelectionModel).getSelection();
        defer set.unref();
        if (set.isEmpty() != 0) return null;
        return @ptrCast(self.selection.as(gio.ListModel).getItem(set.getMinimum()) orelse return null);
    }
    pub fn update(self: *Tab) void {
        if (self.isNetwork()) {
            self.root.setVisibleChildName("network");
            self.focus_pending = false;
            return;
        }
        const count = self.selection.as(gio.ListModel).getNItems();
        if (self.directory.getError()) |err| {
            self.error_title.setText(@import("i18n").dtr("phyto", "Cannot open this folder"));
            self.error_label.setText(err.f_message orelse "Could not load directory");
        } else if (self.directory.isLoading() != 0) {
            self.error_title.setText(@import("i18n").dtr("phyto", "Loading folder…"));
            self.error_label.setText(@import("i18n").dtr("phyto", "You can navigate elsewhere while files load."));
        } else if (self.query.len != 0) {
            self.error_title.setText(@import("i18n").dtr("phyto", "No matching filenames"));
            self.error_label.setText(@import("i18n").dtr("phyto", "Try a shorter name, or clear the search."));
        } else {
            self.error_title.setText(@import("i18n").dtr("phyto", "This folder is empty"));
            self.error_label.setText(@import("i18n").dtr("phyto", "Create a folder, or choose another location."));
        }
        self.root.setVisibleChildName(if (count == 0) "empty" else "files");
        if (self.focus_pending and self.directory.isLoading() == 0) {
            self.focus_pending = false;
            if (self.owner.current() == self and count > 0) {
                const view = if (self.list_mode) self.list.as(gtk.Widget) else self.grid.as(gtk.Widget);
                _ = view.grabFocus();
                _ = view.childFocus(.tab_forward);
            }
        }
    }
    fn matches(item: *object.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Tab = @ptrCast(@alignCast(data.?));
        const info = object.ext.cast(gio.FileInfo, item).?;
        if (!self.hidden and info.getAttributeBoolean("standard::is-hidden") != 0) return 0;
        if (self.query.len == 0) return 1;
        const folded = glib.utf8Casefold(info.getDisplayName(), -1);
        defer glib.free(folded);
        const needle = glib.utf8Casefold(self.query, -1);
        defer glib.free(needle);
        return @intFromBool(std.mem.indexOf(u8, std.mem.span(folded), std.mem.span(needle)) != null);
    }
    fn keyOrder(l: *gio.FileInfo, r: *gio.FileInfo, key: Sort) c_int {
        return switch (key) {
            .name => glib.utf8Collate(l.getDisplayName(), r.getDisplayName()),
            .size => if (l.getSize() < r.getSize()) -1 else if (l.getSize() > r.getSize()) 1 else 0,
            .type => glib.strcmp0(l.getContentType(), r.getContentType()),
            .modified => if (l.getAttributeUint64("time::modified") < r.getAttributeUint64("time::modified")) -1 else if (l.getAttributeUint64("time::modified") > r.getAttributeUint64("time::modified")) 1 else 0,
        };
    }
    fn compareKeyed(left: ?*const anyopaque, right: ?*const anyopaque, data: ?*anyopaque, key: Sort) c_int {
        const l: *gio.FileInfo = @ptrCast(@alignCast(@constCast(left.?)));
        const r: *gio.FileInfo = @ptrCast(@alignCast(@constCast(right.?)));
        const ld = l.getFileType() == .directory;
        const rd = r.getFileType() == .directory;
        const self: *Tab = @ptrCast(@alignCast(data.?));
        const pref = self.owner.preferences;
        const lp = pref.contains("pinned", u.file(l));
        const rp = pref.contains("pinned", u.file(r));
        if (lp != rp) return if (lp) -1 else 1;
        if (pref.folders_first and ld != rd) return if (ld) -1 else 1;
        var order: c_int = keyOrder(l, r, key);
        if (order == 0) order = glib.utf8Collate(l.getDisplayName(), r.getDisplayName());
        return std.math.sign(order);
    }
    fn compare(left: ?*const anyopaque, right: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Tab = @ptrCast(@alignCast(data.?));
        const pref = self.owner.preferences;
        const order = compareKeyed(left, right, data, pref.sort);
        return if (pref.reverse) -order else order;
    }
    fn compareName(left: ?*const anyopaque, right: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        return compareKeyed(left, right, data, .name);
    }
    fn compareSize(left: ?*const anyopaque, right: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        return compareKeyed(left, right, data, .size);
    }
    fn compareModified(left: ?*const anyopaque, right: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        return compareKeyed(left, right, data, .modified);
    }
    fn directoryChanged(_: *object.Object, _: *object.ParamSpec, self: *Tab) callconv(.c) void {
        if (self.alive and self.ready) self.owner.queueUpdate();
    }
    fn selectionChanged(_: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *Tab) callconv(.c) void {
        self.invalidate();
        if (self.alive and self.ready) self.owner.queueUpdate();
    }
    fn itemsChanged(_: *gio.ListModel, _: c_uint, _: c_uint, _: c_uint, self: *Tab) callconv(.c) void {
        self.invalidate();
        if (self.alive and self.ready) self.owner.queueUpdate();
    }
    fn pressed(gesture: *gtk.GestureClick, count: c_int, x: f64, y: f64, self: *Tab) callconv(.c) void {
        self.owner.activatePane(self.pane);
        // A left click on dead space deselects, like the background right-click;
        // presses on items keep the view's own selection behavior.
        if (count != 1 or gesture.as(gtk.GestureSingle).getCurrentButton() != 1) return;
        const root = self.root.as(gtk.Widget);
        const picked = root.pick(x, y, .{}) orelse return;
        // Headers, scrollbars and buttons retain their own interaction behavior.
        var ancestor: ?*gtk.Widget = picked;
        while (ancestor) |w| : (ancestor = w.getParent()) {
            if (object.ext.cast(gtk.Scrollbar, w) != null or object.ext.cast(gtk.Button, w) != null or w.as(gtk.Accessible).getAccessibleRole() == .column_header) return;
            if (w == root) break;
        }
        if (itemAt(picked, root) != null) return;
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
    }
    pub fn invalidate(self: *Tab) void {
        if (self.owner.context.snapshot) |c| if (c.tab_id == self.id) self.owner.context.close();
    }
    const Metadata = struct { owner: *Window, id: u64, generation: u64 };
    fn metadataReady(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const r: *Metadata = @ptrCast(@alignCast(data.?));
        defer {
            r.owner.app.as(gio.Application).release();
            a.destroy(r);
        }
        const f: *gio.File = @ptrCast(source.?);
        var err: ?*glib.Error = null;
        const info = f.queryInfoFinish(result, &err);
        if (err) |e| e.free();
        const tab = r.owner.findTab(r.id);
        if (tab == null or tab.?.generation != r.generation or r.owner.closed) {
            if (info) |i| i.unref();
            return;
        }
        if (tab.?.directory_info) |i| i.unref();
        tab.?.directory_info = info;
        r.owner.queueUpdate();
    }
    pub fn itemAt(widget: *gtk.Widget, boundary: *gtk.Widget) ?*gtk.ListItem {
        var node: ?*gtk.Widget = widget;
        while (node) |w| : (node = w.getParent()) {
            if (w.as(object.Object).getData("phyto-item")) |data| return @ptrCast(@alignCast(data));
            if (w == boundary) break;
        }
        return null;
    }
    pub fn itemWithin(widget: *gtk.Widget) ?*gtk.ListItem {
        if (widget.as(object.Object).getData("phyto-item")) |data| return @ptrCast(@alignCast(data));
        var child = widget.getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) if (itemWithin(w)) |item| return item;
        return null;
    }
    fn secondaryPressed(gesture: *gtk.GestureClick, count: c_int, x: f64, y: f64, self: *Tab) callconv(.c) void {
        if (count != 1) return;
        if (self.popupAt(x, y)) _ = gesture.as(gtk.Gesture).setState(.claimed);
    }
    fn longPressed(gesture: *gtk.GestureLongPress, x: f64, y: f64, self: *Tab) callconv(.c) void {
        if (self.popupAt(x, y)) _ = gesture.as(gtk.Gesture).setState(.claimed);
    }
    fn popupAt(self: *Tab, x: f64, y: f64) bool {
        const root = self.root.as(gtk.Widget);
        const picked = root.pick(x, y, .{}) orelse return false;
        // Headers and scrollbars retain their own interaction behavior.
        var ancestor: ?*gtk.Widget = picked;
        while (ancestor) |w| : (ancestor = w.getParent()) {
            if (object.ext.cast(gtk.Scrollbar, w) != null or object.ext.cast(gtk.Button, w) != null or w.as(gtk.Accessible).getAccessibleRole() == .column_header) return false;
            if (w == root) break;
        }
        self.owner.activatePane(self.pane);
        const selection = self.selection.as(gtk.SelectionModel);
        if (itemAt(picked, root)) |item| {
            const pos = item.getPosition();
            if (pos == std.math.maxInt(c_uint)) return false;
            if (selection.isSelected(pos) == 0) _ = selection.selectItem(pos, 1);
        } else _ = selection.unselectAll();
        self.owner.context.show(@import("context.zig").Context.capture(self), root, x, y);
        return true;
    }
    fn refreshClicked(_: *gtk.Button, self: *Tab) callconv(.c) void {
        self.refresh();
    }
    fn activated(_: *gtk.GridView, position: c_uint, self: *Tab) callconv(.c) void {
        self.open(position);
    }
    fn activatedList(_: *gtk.ColumnView, position: c_uint, self: *Tab) callconv(.c) void {
        self.open(position);
    }
    fn open(self: *Tab, position: c_uint) void {
        const info: *gio.FileInfo = @ptrCast(self.selection.as(gio.ListModel).getItem(position) orelse return);
        defer info.unref();
        const f = u.file(info);
        if (info.getFileType() == .directory) self.navigate(f, true) else self.owner.openFile(f, info);
    }
};

const Column = enum(usize) { grid, name, size, modified };
fn factory(kind: Column) *gtk.SignalListItemFactory {
    const f = gtk.SignalListItemFactory.new();
    _ = gtk.SignalListItemFactory.signals.setup.connect(f, ?*anyopaque, setup, @ptrFromInt(@backingInt(kind)), .{});
    _ = gtk.SignalListItemFactory.signals.bind.connect(f, ?*anyopaque, bind, @ptrFromInt(@backingInt(kind)), .{});
    _ = gtk.SignalListItemFactory.signals.unbind.connect(f, ?*anyopaque, unbind, null, .{});
    return f;
}
fn setup(_: *gtk.SignalListItemFactory, item_object: *object.Object, data: ?*anyopaque) callconv(.c) void {
    const item = object.ext.cast(gtk.ListItem, item_object).?;
    const kind: Column = @fromBackingInt(@intCast(@intFromPtr(data)));
    if (kind == .grid or kind == .name) {
        const row = u.box(if (kind == .grid) .vertical else .horizontal, if (kind == .grid) 6 else 12, if (kind == .grid) "file-card" else "file-name");
        const visual = preview.Slot.create(if (kind == .grid) .grid else .list);
        row.append(visual.root.as(gtk.Widget));
        const text = u.label("", null);
        text.setEllipsize(.end);
        text.setMaxWidthChars(if (kind == .grid) 16 else 48);
        text.setWidthChars(if (kind == .grid) 12 else 10);
        text.as(gtk.Widget).setHexpand(1);
        if (kind == .grid) {
            text.setWrap(1);
            text.setWrapMode(.word_char);
            text.setLines(2);
            text.setXalign(0.5);
            text.setJustify(.center);
        }
        row.append(text.as(gtk.Widget));
        item.setChild(row.as(gtk.Widget));
    } else item.setChild(u.label("", "secondary").as(gtk.Widget));
}
fn bind(_: *gtk.SignalListItemFactory, item_object: *object.Object, data: ?*anyopaque) callconv(.c) void {
    const item = object.ext.cast(gtk.ListItem, item_object).?;
    const info = object.ext.cast(gio.FileInfo, item.getItem().?).?;
    const kind: Column = @fromBackingInt(@intCast(@intFromPtr(data)));
    item.setAccessibleLabel(info.getDisplayName());
    item.getChild().?.as(object.Object).setData("phyto-item", item);
    item.getChild().?.setVexpand(1);
    item.getChild().?.setHexpand(1);
    if (kind == .grid or kind == .name) {
        const row = item.getChild().?;
        preview.Slot.from(row.getFirstChild().?).set(info);
        object.ext.cast(gtk.Label, row.getLastChild().?).?.setText(info.getDisplayName());
        row.setTooltipText(info.getDisplayName());
    } else {
        const value = if (kind == .size) u.sizeText(info) else u.dateText(info);
        defer glib.free(value);
        object.ext.cast(gtk.Label, item.getChild().?).?.setText(value);
    }
}

fn unbind(_: *gtk.SignalListItemFactory, obj: *object.Object, _: ?*anyopaque) callconv(.c) void {
    const item = object.ext.cast(gtk.ListItem, obj).?;
    if (item.getChild()) |child| {
        child.as(object.Object).setData("phyto-item", null);
        if (child.getFirstChild()) |visual| if (visual.as(object.Object).getData("phyto-preview") != null) preview.Slot.from(visual).set(null);
    }
}
