//! Virtualized launcher. One cancellable ranking job per view; no GTK in workers.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const unix = @import("giounix2");
const glib = @import("glib2");
const object = @import("gobject2");
const apps = @import("apps.zig");
const policy = @import("policy.zig");
const dock_policy = @import("dock_policy.zig");
const calculator = @import("calculator.zig");
const test_hooks = @import("build_options").test_hooks;
const tr = @import("text.zig").tr;
const widgets = @import("libpearl").widgets;
const Client = @import("../aqueous/client.zig").Client;
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;
const Window = struct { id: [:0]const u8, name: [:0]const u8, detail: [:0]const u8, keywords: [:0]const u8, visible: bool };
const Document = @import("../search/service.zig").Document;
const Hit = struct { kind: enum { app, window, calculator, ask, conversation, document }, index: usize, score: i32, id: []const u8, name: [:0]const u8, detail: [:0]const u8 };
const Keep = struct { id: []const u8, kind: @FieldType(Hit, "kind") };
const Job = struct {
    arena: std.heap.ArenaAllocator,
    catalog: ?*apps.Catalog,
    query: []const u8,
    assistant_enabled: bool = false,
    calculation: calculator.Evaluation = .{},
    caret_epoch: u64,
    delay_us: u64 = 0,
    windows: std.ArrayList(Window) = .empty,
    hits: std.ArrayList(Hit) = .empty,
    generation: u64,
    started: i64,
    recent: []const []const u8,
    session: [32]u8,
    fn destroy(self: *Job) void {
        if (self.catalog) |c| c.release();
        self.arena.deinit();
        a.destroy(self);
    }
};
const SemanticJob = struct {
    arena: std.heap.ArenaAllocator,
    launcher: *Launcher,
    query: []const u8,
    revision: u64,
    generation: u64,
    session: [32]u8,
    cancel: *gio.Cancellable,
    documents: []const Document = &.{},
    fn destroy(self: *SemanticJob) void {
        self.cancel.unref();
        self.arena.deinit();
        a.destroy(self);
    }
};
pub const Launcher = struct {
    app: *gio.Application,
    display: *gdk.Display,
    index: *apps.Index,
    client: *Client,
    context: *anyopaque,
    dismiss: *const fn (*anyopaque) void,
    copy_text: *const fn (*anyopaque, []const u8) anyerror!void,
    ask: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    pin: ?*const fn (*anyopaque, []const u8, bool) anyerror!void = null,
    is_pinned: ?*const fn (*anyopaque, []const u8) bool = null,
    menu: ?*gtk.Popover = null,
    menu_id: ?[:0]const u8 = null,
    menu_pin: bool = false,
    assistant_enabled: bool = false,
    assistant_pending: ?u64 = null,
    semantic: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, *gio.Cancellable) anyerror![]Document = null,
    semantic_enabled: bool = false,
    semantic_timer: c_uint = 0,
    semantic_cancel: ?*gio.Cancellable = null,
    semantic_tasks: usize = 0,
    semantic_revision: u64 = 0,
    search: *gtk.SearchEntry,
    strings: *gtk.StringList,
    selection: *gtk.SingleSelection,
    list: *gtk.ListView,
    scroll: *gtk.ScrolledWindow,
    message: *gtk.Label,
    action_message: ?[:0]const u8 = null,
    shown: ?*Job = null,
    pending: bool = false,
    waiting: bool = false,
    // Pending Enter belongs to an edit revision, not whichever job finishes next.
    activate_pending: ?u64 = null,
    edit_revision: u64 = 0,
    caret_epoch: u64 = 0,
    continuation_epoch: u64 = 0,
    composing: bool = false,
    test_copy_unavailable: if (test_hooks) bool else void = if (test_hooks) false else {},
    test_delay_us: if (test_hooks) u64 else void = if (test_hooks) 0 else {},
    dirty: bool = false,
    stopping: bool = false,
    generation: u64 = 0,
    cancel: ?*gio.Cancellable = null,
    count: usize = 0,
    latency_us: i64 = 0,
    request_started: i64 = 0,
    render_started: ?i64 = null,
    scroll_restore: c_uint = 0,
    scroll_restore_value: f64 = 0,
    clock: ?*gdk.FrameClock = null,
    paint_signal: c_ulong = 0,
    connections: [12]struct { instance: *object.Object, id: c_ulong } = undefined,
    connection_count: usize = 0,
    pub fn observeFrame(self: *Launcher, clock: *gdk.FrameClock) void {
        self.clock = clock;
        _ = clock.ref();
        self.paint_signal = gdk.FrameClock.signals.after_paint.connect(clock, *Launcher, painted, self, .{});
    }
    fn painted(_: *gdk.FrameClock, self: *Launcher) callconv(.c) void {
        if (self.render_started) |start| {
            self.render_started = null;
            self.latency_us = glib.getMonotonicTime() - start;
            log.debug("event=launcher-painted latency_us={d}", .{self.latency_us});
        }
    }
    pub fn configureAssistant(self: *Launcher, enabled: bool, ask: @FieldType(Launcher, "ask")) void {
        self.assistant_enabled = enabled;
        self.ask = ask;
        self.search.setPlaceholderText(if (enabled) @import("i18n").dtr("pearl", "Search apps, calculate, or ask a question") else @import("i18n").dtr("pearl", "Search applications, windows or calculate"));
        self.refresh();
    }
    pub fn configureDock(self: *Launcher, pin: @FieldType(Launcher, "pin"), is_pinned: @FieldType(Launcher, "is_pinned")) void {
        self.pin = pin;
        self.is_pinned = is_pinned;
    }
    pub fn configureSemantic(self: *Launcher, enabled: bool, query: @FieldType(Launcher, "semantic")) void {
        self.semantic_enabled = enabled;
        self.semantic = query;
        if (!enabled) {
            self.cancelSemantic();
            self.refresh();
        }
    }
    fn cancelSemantic(self: *Launcher) void {
        if (self.semantic_timer != 0) _ = glib.Source.remove(self.semantic_timer);
        self.semantic_timer = 0;
        if (self.semantic_cancel) |cancel| cancel.cancel();
    }
    /// Semantic results are a second, debounced stage: instant hits never wait
    /// on a model, and stale document rows are discarded by revision checks.
    fn scheduleSemantic(self: *Launcher) void {
        if (!self.semantic_enabled or self.semantic == null or self.stopping) return;
        const job = self.shown orelse return;
        if (!self.fresh(job) or job.calculation.outcome == .value or job.calculation.explicit) return;
        const query = std.mem.trim(u8, job.query, " \t\r\n");
        if (query.len < 3 or query[0] == '?' or query[0] == '=') return;
        self.cancelSemantic();
        self.semantic_revision = self.edit_revision;
        self.semantic_timer = glib.timeoutAdd(200, semanticFire, self);
    }
    fn semanticFire(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Launcher = @ptrCast(@alignCast(data.?));
        self.semantic_timer = 0;
        if (self.stopping or !self.semantic_enabled or self.semantic == null) return 0;
        const shown = self.shown orelse return 0;
        if (!self.fresh(shown) or self.semantic_revision != self.edit_revision) return 0;
        const job = a.create(SemanticJob) catch return 0;
        job.* = .{ .arena = .init(a), .launcher = self, .query = "", .revision = self.edit_revision, .generation = self.generation, .session = self.client.model.session[0..32].*, .cancel = gio.Cancellable.new() };
        const alloc = job.arena.allocator();
        job.query = alloc.dupe(u8, shown.query) catch {
            job.destroy();
            return 0;
        };
        self.semantic_cancel = job.cancel;
        self.semantic_tasks += 1;
        self.app.hold();
        const task = gio.Task.new(null, job.cancel, semanticDone, self);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(job, null);
        task.runInThread(semanticRank);
        task.unref();
        return 0;
    }
    fn semanticRank(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, cancel: ?*gio.Cancellable) callconv(.c) void {
        const job: *SemanticJob = @ptrCast(@alignCast(data.?));
        const self = job.launcher;
        if (self.semantic) |query| {
            job.documents = query(self.context, job.arena.allocator(), job.query, cancel.?) catch &.{};
        }
        task.returnPointer(job, null);
    }
    fn semanticDone(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Launcher = @ptrCast(@alignCast(data.?));
        const job: *SemanticJob = @ptrCast(@alignCast(object.ext.cast(gio.Task, result).?.propagatePointer(null).?));
        defer job.destroy();
        self.semantic_tasks -= 1;
        if (self.semantic_cancel == job.cancel) self.semantic_cancel = null;
        defer if (self.stopping and !self.pending and self.semantic_tasks == 0) self.free();
        if (self.stopping) return;
        const shown = self.shown orelse return;
        if (job.revision != self.edit_revision or job.generation != self.generation or !std.mem.eql(u8, &job.session, self.client.model.session) or !self.fresh(shown) or !std.mem.eql(u8, job.query, shown.query)) return;
        if (job.documents.len == 0) return;
        // Snapshot the selection before re-ranking: render() must restore the
        // item the user actually had selected, not whatever lands at its old index.
        const keep = self.selectionKeep(shown);
        var i: usize = 0;
        while (i < shown.hits.items.len) {
            if (shown.hits.items[i].kind == .document) _ = shown.hits.orderedRemove(i) else i += 1;
        }
        for (job.documents) |doc| {
            // Documents are allocated in the semantic job's arena, which is freed
            // when this callback returns; copy the strings into the shown job so
            // the rows stay valid for later bind/open/selection-restore.
            const alloc = shown.arena.allocator();
            shown.hits.append(alloc, .{
                .kind = .document,
                .index = 0,
                .score = doc.score,
                .id = alloc.dupeSentinel(u8, doc.path, 0) catch return,
                .name = alloc.dupeSentinel(u8, doc.name, 0) catch return,
                .detail = alloc.dupeSentinel(u8, doc.detail, 0) catch return,
            }) catch return;
        }
        std.mem.sort(Hit, shown.hits.items, {}, less);
        self.render(keep);
        self.updateMessage(shown);
    }
    pub fn assistantAcknowledged(self: *Launcher, ok: bool) bool {
        const revision = self.assistant_pending orelse return false;
        self.assistant_pending = null;
        if (!ok) self.message.setText(@import("i18n").dtr("pearl", "Could not open Assistant. Your question is preserved; retry or check Settings."));
        return ok and revision == self.edit_revision;
    }
    fn connect(self: *Launcher, instance: *object.Object, id: c_ulong) void {
        self.connections[self.connection_count] = .{ .instance = instance, .id = id };
        self.connection_count += 1;
    }
    pub fn create(host: *gtk.Box, app: *gio.Application, display: *gdk.Display, index: *apps.Index, client: *Client, context: *anyopaque, dismiss: @FieldType(Launcher, "dismiss"), copy_text: @FieldType(Launcher, "copy_text")) !*Launcher {
        const self = try a.create(Launcher);
        host.as(gtk.Widget).addCssClass("pearl-launcher");
        const search = gtk.SearchEntry.new();
        search.setSearchDelay(0);
        search.setPlaceholderText(@import("i18n").dtr("pearl", "Search applications, windows or calculate"));
        search.as(gtk.Widget).setName("launcher-search");
        host.append(search.as(gtk.Widget));
        const strings = gtk.StringList.new(null);
        _ = strings.ref();
        const selection = gtk.SingleSelection.new(strings.as(gio.ListModel));
        _ = selection.ref();
        const factory = gtk.SignalListItemFactory.new();
        const list = gtk.ListView.new(selection.as(gtk.SelectionModel), factory.as(gtk.ListItemFactory));
        // GTK's single-click mode also selects rows on hover. Use the explicit
        // row gesture below to preserve click activation without wheel selection.
        list.setSingleClickActivate(0);
        list.setTabBehavior(.item);
        list.as(gtk.Widget).addCssClass("pearl-launcher-list");
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setChild(list.as(gtk.Widget));
        host.append(scroll.as(gtk.Widget));
        const message = widgets.label(@import("i18n").dtr("pearl", "Loading applications…"), "pearl-secondary");
        host.append(message.as(gtk.Widget));
        self.* = .{ .app = app, .display = display, .index = index, .client = client, .context = context, .dismiss = dismiss, .copy_text = copy_text, .search = search, .strings = strings, .selection = selection, .list = list, .scroll = scroll, .message = message };
        self.connect(factory.as(object.Object), gtk.SignalListItemFactory.signals.setup.connect(factory, *Launcher, setup, self, .{}));
        self.connect(factory.as(object.Object), gtk.SignalListItemFactory.signals.bind.connect(factory, *Launcher, bind, self, .{}));
        self.connect(search.as(object.Object), gtk.SearchEntry.signals.search_changed.connect(search, *Launcher, changed, self, .{}));
        self.connect(search.as(object.Object), gtk.SearchEntry.signals.activate.connect(search, *Launcher, entered, self, .{}));
        self.connect(list.as(object.Object), gtk.ListView.signals.activate.connect(list, *Launcher, activated, self, .{}));
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(1);
        self.connect(click.as(object.Object), gtk.GestureClick.signals.released.connect(click, *Launcher, rowClicked, self, .{}));
        list.as(gtk.Widget).addController(click.as(gtk.EventController));
        const context_click = gtk.GestureClick.new();
        context_click.as(gtk.GestureSingle).setButton(3);
        self.connect(context_click.as(object.Object), gtk.GestureClick.signals.released.connect(context_click, *Launcher, rowContext, self, .{}));
        list.as(gtk.Widget).addController(context_click.as(gtk.EventController));
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        self.connect(keys.as(object.Object), gtk.EventControllerKey.signals.key_pressed.connect(keys, *Launcher, key, self, .{}));
        search.as(gtk.Widget).addController(keys.as(gtk.EventController));
        const editable = search.as(gtk.Editable);
        self.connect(search.as(object.Object), gtk.Editable.signals.changed.connect(editable, *Launcher, edited, self, .{}));
        self.connect(search.as(object.Object), object.Object.signals.notify.connect(search.as(object.Object), *Launcher, caretChanged, self, .{ .detail = "cursor-position" }));
        self.connect(search.as(object.Object), object.Object.signals.notify.connect(search.as(object.Object), *Launcher, caretChanged, self, .{ .detail = "selection-bound" }));
        if (editable.getDelegate()) |delegate| if (object.ext.cast(gtk.Text, delegate)) |text| {
            self.connect(text.as(object.Object), gtk.Text.signals.preedit_changed.connect(text, *Launcher, preeditChanged, self, .{}));
        };
        self.refresh();
        return self;
    }
    pub fn destroy(self: *Launcher) void {
        self.stopping = true;
        self.closeMenu();
        if (self.scroll_restore != 0) {
            _ = glib.Source.remove(self.scroll_restore);
            self.scroll_restore = 0;
        }
        if (self.clock) |clock| {
            if (object.signalHandlerIsConnected(clock.as(object.Object), self.paint_signal) != 0) object.signalHandlerDisconnect(clock.as(object.Object), self.paint_signal);
            clock.unref();
            self.clock = null;
        }
        for (self.connections[0..self.connection_count]) |connection| {
            if (object.signalHandlerIsConnected(connection.instance, connection.id) != 0) object.signalHandlerDisconnect(connection.instance, connection.id);
        }
        self.connection_count = 0;
        if (self.cancel) |c| c.cancel();
        self.cancelSemantic();
        // The parent destroys widgets immediately after this call. Retained models
        // and job state survive only until the pending callback has drained.
        if (!self.pending and self.semantic_tasks == 0) self.free();
    }
    fn free(self: *Launcher) void {
        self.selection.unref();
        self.strings.unref();
        if (self.shown) |j| j.destroy();
        a.destroy(self);
    }
    pub fn refresh(self: *Launcher) void {
        if (self.stopping) return;
        self.generation += 1;
        self.request_started = glib.getMonotonicTime();
        if (self.pending) {
            self.dirty = true;
            return;
        }
        self.begin() catch |err| self.message.setText(if (err == error.Busy) @import("i18n").dtr("pearl", "Searching…") else @import("i18n").dtr("pearl", "Search is unavailable"));
    }
    fn begin(self: *Launcher) !void {
        if (self.index.searches >= 2) {
            self.index.search_waiter = true;
            self.waiting = true;
            return error.Busy;
        }
        self.waiting = false;
        const job = try a.create(Job);
        job.* = .{ .arena = std.heap.ArenaAllocator.init(a), .catalog = if (self.index.catalog) |c| c.retain() else null, .query = "", .generation = self.generation, .started = self.request_started, .recent = &.{}, .caret_epoch = self.continuation_epoch, .delay_us = if (test_hooks) self.test_delay_us else 0, .session = self.client.model.session[0..32].* };
        errdefer job.destroy();
        const alloc = job.arena.allocator();
        const query = std.mem.span(self.search.as(gtk.Editable).getText());
        if (query.len > (if (self.assistant_enabled) @as(usize, 2048) else 512)) return error.QueryTooLong;
        job.query = try alloc.dupe(u8, query);
        job.assistant_enabled = self.assistant_enabled;
        const recent = try alloc.alloc([]const u8, self.index.recent.items.len);
        for (self.index.recent.items, 0..) |id, i| recent[i] = try alloc.dupe(u8, id);
        job.recent = recent;
        var it = self.client.model.entities.valueIterator();
        while (it.next()) |entity| {
            if (entity.* != .window or !policy.eligible(entity.window)) continue;
            const w = entity.window;
            if (job.windows.items.len >= 4096) break;
            const output = if (w.output) |id| self.client.model.get(.output, id) else null;
            if (output == null or !output.?.enabled or !output.?.powered) continue;
            const workspace = if (w.workspace) |id| self.client.model.get(.workspace, id) else null;
            const app_id = w.app_id orelse w.class orelse "";
            const title = w.title orelse app_id;
            if (title.len > 4096 or app_id.len > 1024) continue;
            const detail = try std.fmt.allocPrintSentinel(alloc, "{s} · {s} · {s} · {s}", .{ app_id, output.?.name, if (workspace) |ws| ws.name else "—", if (w.minimized) @import("i18n").dtr("pearl", "Minimized") else if (w.visible) @import("i18n").dtr("pearl", "Visible window") else @import("i18n").dtr("pearl", "Other workspace") }, 0);
            try job.windows.append(alloc, .{ .id = try alloc.dupeSentinel(u8, w.id, 0), .name = try alloc.dupeSentinel(u8, title, 0), .detail = detail, .keywords = try alloc.dupeSentinel(u8, app_id, 0), .visible = w.visible });
        }
        self.pending = true;
        self.index.searches += 1;
        self.cancel = gio.Cancellable.new();
        self.app.hold();
        const task = gio.Task.new(null, self.cancel, completed, self);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(job, null);
        task.runInThread(rank);
        task.unref();
    }
    fn rank(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, cancel: ?*gio.Cancellable) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(data.?));
        rankJob(job, cancel.?) catch {
            job.hits.clearRetainingCapacity();
        };
        task.returnPointer(job, null);
    }
    fn rankJob(job: *Job, cancel: *gio.Cancellable) !void {
        const alloc = job.arena.allocator();
        if (test_hooks) if (job.delay_us > 0) glib.usleep(@intCast(job.delay_us));
        if (cancel.isCancelled() != 0) return error.Canceled;
        job.calculation = calculator.evaluate(job.query);
        if (job.calculation.outcome == .value) {
            const value = try alloc.dupeSentinel(u8, job.calculation.outcome.value.text(), 0);
            const detail = try std.fmt.allocPrintSentinel(alloc, "{s} · {s}", .{ job.query, @import("i18n").dtr("pearl", "Calculation · Enter to copy · = to continue") }, 0);
            try job.hits.append(alloc, .{ .kind = .calculator, .index = 0, .score = std.math.maxInt(i32), .id = job.query, .name = value, .detail = detail });
        }
        if (job.calculation.explicit) return;
        const query = try apps.fold(alloc, job.query);
        if (job.catalog) |catalog| for (catalog.entries.items, 0..) |entry, i| {
            if (cancel.isCancelled() != 0) return error.Canceled;
            if (entry.hidden) continue;
            var recent: i32 = 0;
            for (job.recent, 0..) |id, n| if (std.mem.eql(u8, id, entry.id)) {
                recent = @intCast(32 - n);
                break;
            };
            if (query.len == 0 and entry.action != null) continue;
            const score = policy.score(query, entry.folded, entry.keywords, recent != 0, false, false) orelse continue;
            try job.hits.append(alloc, .{ .kind = .app, .index = i, .score = score + recent, .id = entry.key, .name = entry.name, .detail = entry.detail });
        };
        for (job.windows.items, 0..) |w, i| {
            if (cancel.isCancelled() != 0) return error.Canceled;
            const score = policy.score(query, try apps.fold(alloc, w.name), try apps.fold(alloc, w.keywords), false, true, w.visible) orelse continue;
            try job.hits.append(alloc, .{ .kind = .window, .index = i, .score = score, .id = w.id, .name = w.name, .detail = w.detail });
        }
        var exact = false;
        for (job.hits.items) |hit| if (hit.kind != .calculator and std.ascii.eqlIgnoreCase(job.query, hit.name)) {
            exact = true;
            break;
        };
        if (@import("../agent/intent.zig").score(job.query, job.assistant_enabled, job.calculation.outcome == .value, exact)) |score| {
            try job.hits.append(alloc, .{ .kind = .ask, .index = 0, .score = score, .id = "pearl:ask", .name = @import("i18n").dtr("pearl", "Ask Pearl"), .detail = @import("i18n").dtr("pearl", "Web answer · Enter to ask") });
        }
        if (job.assistant_enabled and job.query.len == 0) try job.hits.append(alloc, .{ .kind = .conversation, .index = 0, .score = -1000, .id = "pearl:conversation", .name = @import("i18n").dtr("pearl", "Resume conversation"), .detail = @import("i18n").dtr("pearl", "Pearl Assistant · This session") });
        std.mem.sort(Hit, job.hits.items, {}, less);
    }
    fn less(_: void, x: Hit, y: Hit) bool {
        if (x.score != y.score) return x.score > y.score;
        const name_order = std.mem.order(u8, x.name, y.name);
        if (name_order != .eq) return name_order == .lt;
        if (x.kind != y.kind) return x.kind == .window;
        const id_order = std.mem.order(u8, x.id, y.id);
        return if (id_order == .eq) x.index < y.index else id_order == .lt;
    }
    fn completed(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Launcher = @ptrCast(@alignCast(data.?));
        const app = self.app;
        const index = self.index;
        index.searches -= 1;
        defer if (index.search_waiter and !index.stopping) {
            index.search_waiter = false;
            index.changed(index.context);
        };
        const job: *Job = @ptrCast(@alignCast(object.ext.cast(gio.Task, result).?.propagatePointer(null).?));
        self.pending = false;
        self.cancel.?.unref();
        self.cancel = null;
        if (self.stopping) {
            job.destroy();
            if (self.semantic_tasks == 0) self.free();
            app.release();
            return;
        }
        if (job.generation == self.generation and std.mem.eql(u8, &job.session, self.client.model.session)) self.publish(job) else job.destroy();
        if (self.dirty) {
            self.dirty = false;
            self.begin() catch {};
        }
        if (!self.pending and !self.waiting) {
            if (self.continueCalculation()) {
                // Editing starts a new search; never use this job after replacement.
                app.release();
                return;
            }
            if (self.activate_pending) |revision| {
                self.activate_pending = null;
                if (revision == self.edit_revision) self.activate(self.selection.getSelected());
            }
        }
        self.scheduleSemantic();
        app.release();
    }
    fn publish(self: *Launcher, job: *Job) void {
        const old = self.shown;
        self.shown = job;
        const keep = if (old) |j| (if (std.mem.eql(u8, j.query, job.query)) self.selectionKeep(j) else null) else null;
        self.render(keep);
        if (old) |j| j.destroy();
        self.updateMessage(job);
        self.render_started = job.started;
        log.debug("event=launcher-results count={d} shown={d} publish_us={d}", .{ job.hits.items.len, self.count, glib.getMonotonicTime() - job.started });
    }
    fn selectionKeep(self: *Launcher, job: *const Job) ?Keep {
        const position = self.selection.getSelected();
        if (position >= job.hits.items.len) return null;
        const hit = job.hits.items[position];
        return .{ .id = hit.id, .kind = hit.kind };
    }
    fn render(self: *Launcher, keep: ?Keep) void {
        const job = self.shown.?;
        // A same-query re-render (semantic re-rank or catalog refresh) replaces the
        // whole model, which drops GtkListView's scroll anchor and scrolls to the
        // selection. Capture the viewport and restore it after GTK settles so the
        // browsing position survives the update instead of jumping.
        const scroll_value = if (keep != null) self.scroll.getVadjustment().getValue() else 0;
        self.count = @min(job.hits.items.len, 200);
        var values: [201:null]?[*:0]const u8 = @splat(null);
        var selected: c_uint = 0;
        for (job.hits.items[0..self.count], 0..) |hit, i| {
            values[i] = hit.name;
            if (keep) |k| if (hit.kind == k.kind and std.mem.eql(u8, k.id, hit.id)) {
                selected = @intCast(i);
            };
        }
        self.strings.splice(0, self.strings.as(gio.ListModel).getNItems(), @ptrCast(&values));
        self.selection.setSelected(selected);
        if (keep != null) self.preserveScroll(scroll_value);
    }
    fn preserveScroll(self: *Launcher, value: f64) void {
        if (self.scroll_restore != 0) _ = glib.Source.remove(self.scroll_restore);
        self.scroll_restore_value = value;
        self.scroll_restore = glib.idleAdd(restoreScroll, self);
    }
    fn restoreScroll(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Launcher = @ptrCast(@alignCast(data.?));
        self.scroll_restore = 0;
        if (!self.stopping) self.scroll.getVadjustment().setValue(self.scroll_restore_value);
        return 0;
    }
    fn updateMessage(self: *Launcher, job: *Job) void {
        var buffer: [180]u8 = undefined;
        const message = if (self.count == 0) (if (self.index.pending) @import("i18n").dtr("pearl", "Loading applications…") else if (self.index.failed) @import("i18n").dtr("pearl", "Application discovery unavailable") else @import("i18n").dtr("pearl", "No matches. Try another name.")) else std.mem.printSentinel(&buffer, "{d} {s}", .{ job.hits.items.len, @import("i18n").dtr("pearl", "results · ↑ ↓ to choose · Enter to open") }, 0) catch unreachable;
        const detail = if (job.hits.items.len > self.count) std.mem.printSentinel(&buffer, "{d} / {d} · {s}", .{ self.count, job.hits.items.len, @import("i18n").dtr("pearl", "Refine your search for more results") }, 0) catch unreachable else message;
        self.message.setText(self.action_message orelse if (job.calculation.explicit and job.calculation.outcome != .value) calculationMessage(job.calculation.outcome) else if (job.calculation.outcome == .value) @import("i18n").dtr("pearl", "↑ ↓ to choose · Enter to copy calculation · = to continue") else detail);
    }
    fn edited(_: *gtk.Editable, self: *Launcher) callconv(.c) void {
        self.action_message = null;
        self.edit_revision +%= 1;
        self.generation +%= 1;
        self.activate_pending = null;
        self.cancelSemantic();
        // Invalidate synchronously, before SearchEntry's coalesced notification.
        self.count = 0;
        self.strings.splice(0, self.strings.as(gio.ListModel).getNItems(), null);
        self.message.setText(@import("i18n").dtr("pearl", "Searching…"));
    }
    fn changed(_: *gtk.SearchEntry, self: *Launcher) callconv(.c) void {
        self.continuation_epoch = self.caret_epoch;
        self.refresh();
    }
    fn caretChanged(_: *object.Object, _: *object.ParamSpec, self: *Launcher) callconv(.c) void {
        self.caret_epoch +%= 1;
    }
    fn preeditChanged(_: *gtk.Text, preedit: [*:0]u8, self: *Launcher) callconv(.c) void {
        self.composing = preedit[0] != 0;
        self.caret_epoch +%= 1;
        self.activate_pending = null;
    }
    fn fresh(self: *Launcher, job: *const Job) bool {
        return job.generation == self.generation and
            std.mem.eql(u8, job.query, std.mem.span(self.search.as(gtk.Editable).getText())) and
            self.client.availability == .ready and std.mem.eql(u8, &job.session, self.client.model.session) and
            !(if (self.client.model.get(.session, "session")) |session| session.locked else true);
    }
    fn continueCalculation(self: *Launcher) bool {
        const job = self.shown orelse return false;
        if (!job.calculation.continuation or job.calculation.outcome != .value or !self.fresh(job) or self.composing or job.caret_epoch != self.caret_epoch) return false;
        const editable = self.search.as(gtk.Editable);
        const length = glib.utf8Strlen(editable.getText(), -1);
        var start: c_int = 0;
        var end: c_int = 0;
        if (editable.getPosition() != length or editable.getSelectionBounds(&start, &end) != 0) return false;
        var buffer: [132]u8 = undefined;
        const text = std.mem.printSentinel(&buffer, "{s}{s}", .{ if (job.calculation.explicit) "=" else "", job.calculation.outcome.value.text() }, 0) catch unreachable;
        self.activate_pending = null;
        editable.setText(text);
        editable.setPosition(-1);
        return true;
    }
    fn calculationMessage(outcome: calculator.Outcome) [:0]const u8 {
        return switch (outcome) {
            .incomplete, .not_applicable => @import("i18n").dtr("pearl", "Complete the expression"),
            .value => @import("i18n").dtr("pearl", "Enter to copy"),
            .diagnostic => |d| switch (d.kind) {
                error.DivisionByZero => @import("i18n").dtr("pearl", "Cannot divide by zero"),
                error.Domain => @import("i18n").dtr("pearl", "Outside the function's real-number domain"),
                error.Overflow => @import("i18n").dtr("pearl", "The result is too large"),
                error.Limit => @import("i18n").dtr("pearl", "The expression is too long or complex"),
                error.UnknownFunction => @import("i18n").dtr("pearl", "Unknown function or constant"),
                error.NumberFormat => @import("i18n").dtr("pearl", "Use decimal points, without grouping or currency symbols"),
                error.Syntax => @import("i18n").dtr("pearl", "Unsupported expression; check operators and parentheses"),
                error.Incomplete => @import("i18n").dtr("pearl", "Complete the expression"),
            },
        };
    }
    fn entered(_: *gtk.SearchEntry, self: *Launcher) callconv(.c) void {
        self.activate(self.selection.getSelected());
    }
    fn activated(_: *gtk.ListView, position: c_uint, self: *Launcher) callconv(.c) void {
        self.activate(position);
    }
    fn rowClicked(_: *gtk.GestureClick, presses: c_int, x: f64, y: f64, self: *Launcher) callconv(.c) void {
        if (presses != 1) return;

        var widget = self.list.as(gtk.Widget).pick(x, y, .{}) orelse return;
        while (widget != self.list.as(gtk.Widget)) {
            if (widget.hasCssClass("pearl-launcher-row") != 0) {
                // Activate the row actually under the pointer, not the current
                // selection, which a concurrent re-rank may have moved.
                const tagged = widget.as(object.Object).getData("pearl-launcher-pos");
                const position: c_uint = if (tagged) |ptr| @intCast(@intFromPtr(ptr) - 1) else self.selection.getSelected();
                if (position < self.count) {
                    self.selection.setSelected(position);
                    self.activate(position);
                }
                return;
            }
            widget = widget.getParent() orelse return;
        }
    }
    fn rowContext(_: *gtk.GestureClick, presses: c_int, x: f64, y: f64, self: *Launcher) callconv(.c) void {
        if (presses != 1) return;
        var widget = self.list.as(gtk.Widget).pick(x, y, .{}) orelse return;
        while (widget != self.list.as(gtk.Widget)) {
            if (widget.hasCssClass("pearl-launcher-row") != 0) break;
            widget = widget.getParent() orelse return;
        }
        if (widget == self.list.as(gtk.Widget)) return;
        const tagged = widget.as(object.Object).getData("pearl-launcher-pos") orelse return;
        const position: c_uint = @intCast(@intFromPtr(tagged) - 1);
        self.openMenu(position, widget);
    }
    fn rowWidget(self: *Launcher, position: c_uint) ?*gtk.Widget {
        var child = self.list.as(gtk.Widget).getFirstChild();
        while (child) |widget| : (child = widget.getNextSibling()) {
            // The position tag lives on the row box inside the list item
            // widget; the rubberband sibling has no child at all.
            const row = widget.getFirstChild() orelse continue;
            const tagged = row.as(object.Object).getData("pearl-launcher-pos") orelse continue;
            if (@intFromPtr(tagged) - 1 == position) return row;
        }
        return null;
    }
    fn openMenu(self: *Launcher, position: c_uint, widget: *gtk.Widget) void {
        const is_pinned = self.is_pinned orelse return;
        if (self.pin == null) return;
        const job = self.shown orelse return;
        if (position >= self.count or position >= job.hits.items.len) return;
        const hit = job.hits.items[position];
        if (hit.kind != .app) return;
        const entry = job.catalog.?.entries.items[hit.index];
        if (!dock_policy.desktopId(entry.id)) return;
        const id = a.dupeSentinel(u8, entry.id, 0) catch return;
        const window = object.ext.cast(gtk.Window, self.list.as(gtk.Widget).getRoot() orelse return) orelse return;
        self.closeMenu();
        self.menu_id = id;
        self.menu_pin = !is_pinned(self.context, entry.id);
        self.selection.setSelected(position);
        const menu = gtk.Popover.new();
        self.menu = menu;
        // Parent to the toplevel, not the list or a recycled row: list children
        // participate in GtkListView's allocation, and a re-rank may rebind the
        // row while the menu is open. The copied desktop id stays valid.
        menu.as(gtk.Widget).setParent(window.as(gtk.Widget));
        menu.setAutohide(1);
        menu.as(gtk.Widget).addCssClass("pearl-desktop-menu");
        var bounds: @import("graphene1").Rect = undefined;
        if (widget.computeBounds(window.as(gtk.Widget), &bounds) != 0) {
            menu.setPointingTo(&.{ .f_x = @intFromFloat(bounds.f_origin.f_x), .f_y = @intFromFloat(bounds.f_origin.f_y), .f_width = @intFromFloat(bounds.f_size.f_width), .f_height = @intFromFloat(bounds.f_size.f_height) });
        }
        menu.setPosition(.bottom);
        const item = widgets.menuItem("view-pin-symbolic", if (self.menu_pin) @import("i18n").dtr("pearl", "Pin to dock") else @import("i18n").dtr("pearl", "Unpin from dock"));
        menu.setChild(item.button.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(item.button, *Launcher, menuPinClicked, self, .{});
        _ = gtk.Popover.signals.closed.connect(menu, *Launcher, menuClosed, self, .{});
        menu.popup();
        _ = item.button.as(gtk.Widget).grabFocus();
    }
    fn menuClosed(_: *gtk.Popover, self: *Launcher) callconv(.c) void {
        // Destroying the popover on close loses GTK's natural focus restore;
        // typing must continue in the search entry after pinning or Escape.
        if (!self.stopping) _ = self.search.as(gtk.Widget).grabFocus();
    }
    fn closeMenu(self: *Launcher) void {
        if (self.menu) |menu| {
            menu.popdown();
            menu.as(gtk.Widget).unparent();
            self.menu = null;
            if (!self.stopping) _ = self.search.as(gtk.Widget).grabFocus();
        }
        if (self.menu_id) |id| a.free(id);
        self.menu_id = null;
    }
    fn menuPinClicked(_: *gtk.Button, self: *Launcher) callconv(.c) void {
        const id = self.menu_id orelse return;
        const pin = self.pin orelse return;
        const value = self.menu_pin;
        pin(self.context, id, value) catch |err| {
            log.err("event=launcher-error error={s}", .{@errorName(err)});
            self.action_message = if (err == error.TooManyPins) @import("i18n").dtr("pearl", "The dock is full. Unpin an application to make room.") else @import("i18n").dtr("pearl", "Could not update the dock pin. Try again.");
            self.message.setText(self.action_message.?);
            self.closeMenu();
            return;
        };
        log.info("event=launcher-dock-pin id={s} pinned={}", .{ id, value });
        self.action_message = if (value) @import("i18n").dtr("pearl", "Pinned to dock") else @import("i18n").dtr("pearl", "Unpinned from dock");
        self.message.setText(self.action_message.?);
        self.closeMenu();
    }
    fn key(_: *gtk.EventControllerKey, value: c_uint, _: c_uint, modifiers: gdk.ModifierType, self: *Launcher) callconv(.c) c_int {
        if (value == 0xff67 or (value == 0xffc7 and modifiers.shift_mask)) { // Menu or Shift+F10
            if (self.count == 0) return 1;
            const position = @min(self.selection.getSelected(), @as(c_uint, @intCast(self.count - 1)));
            if (self.rowWidget(position)) |widget| self.openMenu(position, widget);
            return 1;
        }
        if (value != 0xff54 and value != 0xff52) return 0;
        if (self.count == 0) return 1;
        const old = @min(self.selection.getSelected(), @as(c_uint, @intCast(self.count - 1)));
        const position = if (value == 0xff54) @min(old + 1, @as(c_uint, @intCast(self.count - 1))) else old -| 1;
        self.selection.setSelected(position);
        self.list.scrollTo(position, .{}, null);
        return 1;
    }
    fn activate(self: *Launcher, position: c_uint) void {
        if (self.composing) return;
        if (self.pending or self.waiting) {
            self.activate_pending = self.edit_revision;
            return;
        }
        if (self.count == 0) return;
        self.open(position) catch |err| {
            log.err("event=launcher-error error={s}", .{@errorName(err)});
            const is_calculation = if (self.shown) |job| position < job.hits.items.len and job.hits.items[position].kind == .calculator else false;
            self.action_message = if (is_calculation) @import("i18n").dtr("pearl", "Could not copy: clipboard unavailable or paused. Try again.") else @import("i18n").dtr("pearl", "Could not open this result. Try again or choose another.");
            self.message.setText(self.action_message.?);
            return;
        };
        if (self.assistant_pending == null) self.dismiss(self.context);
    }
    fn open(self: *Launcher, position: c_uint) !void {
        const job = self.shown orelse return error.Unavailable;
        if (!self.fresh(job) or position >= self.count) return error.StaleResult;
        const hit = job.hits.items[position];
        if (hit.kind == .ask or hit.kind == .conversation) {
            if (!self.assistant_enabled or self.assistant_pending != null) return error.AssistantUnavailable;
            const ask = self.ask orelse return error.AssistantUnavailable;
            try ask(self.context, if (hit.kind == .ask) @import("../agent/intent.zig").question(job.query) else "");
            self.assistant_pending = self.edit_revision;
            self.message.setText(@import("i18n").dtr("pearl", "Opening Assistant…"));
            return;
        }
        if (hit.kind == .calculator) {
            try self.copy_text(self.context, hit.name);
            return;
        }
        if (hit.kind == .window) {
            const w = self.client.model.get(.window, hit.id) orelse return error.StaleResult;
            if (!policy.eligible(w.*)) return error.StaleResult;
            _ = try self.client.enqueue(.{ .window_activate = .{ .id = hit.id } });
            return;
        }
        if (hit.kind == .document) {
            // Document ids are owned sentinel paths; re-stat so a vanished file
            // never launches from an old result.
            const path_z: [*:0]const u8 = @ptrCast(hit.id.ptr);
            if (std.c.access(path_z, std.c.F_OK) != 0) return error.StaleResult;
            const file = gio.File.newForPath(path_z);
            defer file.unref();
            const uri = file.getUri();
            defer glib.free(uri);
            const context = self.display.getAppLaunchContext();
            defer context.unref();
            context.setTimestamp(0);
            var err: ?*glib.Error = null;
            defer if (err) |e| e.free();
            if (gio.AppInfo.launchDefaultForUri(uri, context.as(gio.AppLaunchContext), &err) == 0) return error.LaunchFailed;
            log.info("event=document-launch accepted=true", .{});
            return;
        }
        const entry = job.catalog.?.entries.items[hit.index];
        // Re-read by desktop ID: removed/hidden entries must not launch from an old result.
        const desktop = unix.DesktopAppInfo.new(entry.id) orelse return error.StaleResult;
        defer desktop.unref();
        if (desktop.as(gio.AppInfo).shouldShow() == 0) return error.StaleResult;
        const context = self.display.getAppLaunchContext();
        defer context.unref();
        context.setTimestamp(0);
        if (entry.action) |action| {
            var found = false;
            const actions: [*:null]const ?[*:0]const u8 = @ptrCast(desktop.listActions());
            var i: usize = 0;
            while (actions[i]) |v| : (i += 1) if (std.mem.eql(u8, action, std.mem.span(v))) {
                found = true;
                break;
            };
            if (!found) return error.StaleResult;
            desktop.launchAction(action, context.as(gio.AppLaunchContext));
        } else {
            var err: ?*glib.Error = null;
            defer if (err) |e| e.free();
            if (desktop.as(gio.AppInfo).launch(null, context.as(gio.AppLaunchContext), &err) == 0) return error.LaunchFailed;
        }
        self.index.remember(entry.id);
        log.info("event=application-launch accepted=true action={}", .{entry.action != null});
    }
    /// Compiled only when called by the private integration control hook.
    pub fn testReport(self: *Launcher, alloc: std.mem.Allocator, root: *gtk.Widget) ![]const u8 {
        if (!test_hooks) unreachable;
        const Row = struct { kind: []const u8, name: []const u8, detail: []const u8, x: f64, y: f64, width: i32, height: i32, accessible: bool };
        var rows: std.ArrayList(Row) = .empty;
        var child = self.list.as(gtk.Widget).getFirstChild();
        if (self.shown) |job| for (job.hits.items[0..@min(self.count, 8)]) |hit| {
            var x: f64 = 0;
            var y: f64 = 0;
            var width: i32 = 0;
            var height: i32 = 0;
            var accessible = false;
            // GtkListView also has a non-row rubberband child.
            while (child) |widget| {
                if (widget.getWidth() > 0 and widget.getHeight() > 0) break;
                child = widget.getNextSibling();
            }
            if (child) |widget| {
                _ = widget.translateCoordinates(root, 0, 0, &x, &y);
                width = widget.getWidth();
                height = widget.getHeight();
                if (glib.getenv("GTK_A11Y")) |backend| if (std.mem.eql(u8, std.mem.span(backend), "test")) {
                    const label_failure = gtk.testAccessibleCheckProperty(widget.as(gtk.Accessible), .label, hit.name.ptr);
                    const detail_failure = gtk.testAccessibleCheckProperty(widget.as(gtk.Accessible), .description, hit.detail.ptr);
                    accessible = @intFromPtr(label_failure) == 0 and @intFromPtr(detail_failure) == 0;
                    if (@intFromPtr(label_failure) != 0) glib.free(label_failure);
                    if (@intFromPtr(detail_failure) != 0) glib.free(detail_failure);
                };
                child = widget.getNextSibling();
            }
            try rows.append(alloc, .{ .kind = @tagName(hit.kind), .name = hit.name, .detail = hit.detail, .x = x, .y = y, .width = width, .height = height, .accessible = accessible });
        };
        return std.json.Stringify.valueAlloc(alloc, .{
            .query = std.mem.span(self.search.as(gtk.Editable).getText()),
            .message = std.mem.span(self.message.getText()),
            .rows = rows.items,
            .pending = self.pending or self.waiting or self.dirty,
            .semantic_pending = self.semantic_tasks != 0 or self.semantic_timer != 0,
            .fresh = if (self.shown) |job| self.fresh(job) else false,
            .composing = self.composing,
            .caret = self.search.as(gtk.Editable).getPosition(),
            .caret_epoch = self.caret_epoch,
            .continuation_epoch = self.continuation_epoch,
            .selected = self.selection.getSelected(),
            .menu = if (self.menu) |menu| blk: {
                var x: f64 = 0;
                var y: f64 = 0;
                var width: i32 = 0;
                var height: i32 = 0;
                if (menu.getChild()) |button| {
                    _ = button.translateCoordinates(root, 0, 0, &x, &y);
                    width = button.getWidth();
                    height = button.getHeight();
                }
                break :blk @as(?struct { id: []const u8, pin: bool, mapped: bool, x: f64, y: f64, width: i32, height: i32 }, .{ .id = self.menu_id orelse "", .pin = self.menu_pin, .mapped = menu.as(gtk.Widget).getMapped() != 0, .x = x, .y = y, .width = width, .height = height });
            } else null,
            .searches = self.index.searches,
            .latency_us = if (self.render_started == null) self.latency_us else 0,
        }, .{});
    }
    fn setup(_: *gtk.SignalListItemFactory, obj: *object.Object, _: *Launcher) callconv(.c) void {
        const item = object.ext.cast(gtk.ListItem, obj).?;
        const row = widgets.row(12);
        row.as(gtk.Widget).addCssClass("pearl-launcher-row");
        const icon = gtk.Image.new();
        icon.setPixelSize(32);
        row.append(icon.as(gtk.Widget));
        const labels = widgets.column(2);
        labels.as(gtk.Widget).setHexpand(1);
        for ([_]?[*:0]const u8{ null, "pearl-secondary" }) |class| {
            const label = gtk.Label.new("");
            label.setXalign(0);
            label.setEllipsize(.end);
            label.setMaxWidthChars(48);
            if (class) |v| label.as(gtk.Widget).addCssClass(v);
            labels.append(label.as(gtk.Widget));
        }
        row.append(labels.as(gtk.Widget));
        item.setChild(row.as(gtk.Widget));
    }
    fn bind(_: *gtk.SignalListItemFactory, obj: *object.Object, self: *Launcher) callconv(.c) void {
        const item = object.ext.cast(gtk.ListItem, obj).?;
        const job = self.shown orelse return;
        const position = item.getPosition();
        if (position >= self.count) return;
        const hit = job.hits.items[position];
        const row = item.getChild().?;
        row.as(object.Object).setData("pearl-launcher-pos", @as(?*anyopaque, @ptrFromInt(@as(usize, position) + 1)));
        const icon = object.ext.cast(gtk.Image, row.getFirstChild().?).?;
        icon.setFromIconName(switch (hit.kind) {
            .window => "pearl-window-symbolic",
            .app => "pearl-application-x-executable-symbolic",
            .calculator => "pearl-calculator-symbolic",
            .ask, .conversation => "user-available-symbolic",
            .document => "pearl-document-symbolic",
        });
        if (hit.kind == .app) if (job.catalog.?.entries.items[hit.index].info.getIcon()) |gicon| {
            if (object.ext.cast(gio.ThemedIcon, gicon)) |themed| {
                const names: [*:null]const ?[*:0]const u8 = @ptrCast(themed.getNames());
                const theme = gtk.IconTheme.getForDisplay(self.display);
                var i: usize = 0;
                while (names[i]) |name| : (i += 1) if (theme.hasIcon(name) != 0) {
                    icon.setFromIconName(name);
                    break;
                };
            } else icon.setFromGicon(gicon);
        };
        const labels = row.getLastChild().?;
        object.ext.cast(gtk.Label, labels.getFirstChild().?).?.setText(hit.name);
        object.ext.cast(gtk.Label, labels.getLastChild().?).?.setText(hit.detail);
        item.setAccessibleLabel(hit.name);
        item.setAccessibleDescription(hit.detail);
        row.setTooltipText(hit.detail);
    }
};
