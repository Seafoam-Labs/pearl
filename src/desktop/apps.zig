//! One monitored, immutable app catalog shared by every launcher/output.
const std = @import("std");
const gio = @import("gio2");
const unix = @import("giounix2");
const glib = @import("glib2");
const object = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const icon_theme = @import("icon_theme.zig");
const app_index = @import("app_index.zig");
const log = std.log.scoped(.desktop);
const a = std.heap.c_allocator;
pub const Entry = struct {
    info: *gio.AppInfo,
    id: [:0]const u8,
    key: [:0]const u8,
    action: ?[:0]const u8,
    name: [:0]const u8,
    detail: [:0]const u8,
    folded: [:0]const u8,
    keywords: [:0]const u8,
    /// NoDisplay entries stay matchable for running windows but never appear
    /// in launcher lists.
    hidden: bool = false,
};

const IconIdentity = struct {
    text: ?[:0]const u8 = null,
    known: bool = true,
};

fn iconIdentity(alloc: std.mem.Allocator, info: *gio.AppInfo) !IconIdentity {
    const icon = info.getIcon() orelse return .{};
    const serialized = gio.Icon.toString(icon) orelse return .{ .known = false };
    defer glib.free(serialized);
    return .{ .text = try alloc.dupeSentinel(u8, std.mem.span(serialized), 0) };
}

pub const Catalog = struct {
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    comparison: std.ArrayList(app_index.Record) = .empty,
    truncated: bool = false,

    fn view(self: *const Catalog) app_index.View {
        return .{ .entries = self.comparison.items, .truncated = self.truncated };
    }
    pub fn retain(self: *Catalog) *Catalog {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn release(self: *Catalog) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        for (self.entries.items) |entry| entry.info.as(object.Object).unref();
        self.arena.deinit();
        a.destroy(self);
    }
    fn add(self: *Catalog, info: *gio.AppInfo, action: ?[*:0]const u8, name: [*:0]const u8, hidden: bool) !void {
        const alloc = self.arena.allocator();
        const id = info.getId() orelse return;
        const title = (if (action == null) @import("application_metadata.zig").text(std.mem.span(id), .name, std.mem.span(name)) else null) orelse std.mem.span(name);
        if (title.len > 4096 or std.mem.span(id).len > 1024 or !std.unicode.utf8ValidateSlice(title)) return;
        const detail = if (action != null) info.getDisplayName() else info.getDescription() orelse @import("i18n").dtr("pearl", "Application").ptr;
        const description = (if (action == null) @import("application_metadata.zig").text(std.mem.span(id), .description, std.mem.span(detail)) else null) orelse std.mem.span(detail);
        if (description.len > 4096 or !std.unicode.utf8ValidateSlice(description)) return;
        const desktop = object.ext.cast(unix.DesktopAppInfo, info).?;
        var keywords: std.ArrayList(u8) = .empty;
        try keywords.appendSlice(alloc, std.mem.span(id));
        try keywords.appendSlice(alloc, " ");
        try keywords.appendSlice(alloc, description);
        if (desktop.getKeywords()) |raw_words| {
            const words: [*:null]const ?[*:0]const u8 = @ptrCast(raw_words);
            var n: usize = 0;
            while (words[n]) |word| : (n += 1) {
                if (n >= 32 or std.mem.span(word).len > 256) break;
                try keywords.appendSlice(alloc, " ");
                try keywords.appendSlice(alloc, std.mem.span(word));
            }
        }
        const entry: Entry = .{
            .info = info,
            .key = try std.fmt.allocPrintSentinel(alloc, "{d}:{s}{s}", .{ std.mem.span(id).len, std.mem.span(id), if (action) |v| std.mem.span(v) else "" }, 0),
            .id = try alloc.dupeSentinel(u8, std.mem.span(id), 0),
            .action = if (action) |v| try alloc.dupeSentinel(u8, std.mem.span(v), 0) else null,
            .name = try alloc.dupeSentinel(u8, title, 0),
            .detail = try alloc.dupeSentinel(u8, description, 0),
            .folded = try fold(alloc, title),
            .keywords = try fold(alloc, keywords.items),
            .hidden = hidden,
        };
        const identity = try iconIdentity(alloc, info);
        const source: ?[:0]const u8 = if (desktop.getFilename()) |path| try alloc.dupeSentinel(u8, std.mem.span(path), 0) else null;
        const startup_wm_class: ?[:0]const u8 = if (desktop.getStartupWmClass()) |value| try alloc.dupeSentinel(u8, std.mem.span(value), 0) else null;
        const user_local = if (source) |path| try @import("app_identity.zig").userDesktopFile(alloc, path, std.mem.span(glib.getUserDataDir())) else false;

        // Reserve both views before publishing either one so an allocation
        // failure cannot leave the live entries and comparison view divergent.
        try self.entries.ensureUnusedCapacity(alloc, 1);
        try self.comparison.ensureUnusedCapacity(alloc, 1);
        self.entries.appendAssumeCapacity(entry);
        self.comparison.appendAssumeCapacity(.{
            .id = entry.id,
            .key = entry.key,
            .action = entry.action,
            .name = entry.name,
            .detail = entry.detail,
            .folded = entry.folded,
            .keywords = entry.keywords,
            .hidden = entry.hidden,
            .icon = identity.text,
            .icon_known = identity.known,
            .startup_wm_class = startup_wm_class,
            .source = source,
            .user_local = user_local,
        });
        _ = info.as(object.Object).ref();
    }
};
pub fn fold(alloc: std.mem.Allocator, value: []const u8) ![:0]u8 {
    const text = glib.utf8Casefold(@ptrCast(value.ptr), @intCast(value.len));
    defer glib.free(text);
    return alloc.dupeSentinel(u8, std.mem.span(text), 0);
}
pub const Index = struct {
    app: *gio.Application,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    recent: std.ArrayList([]u8) = .empty,
    monitor: ?*gio.AppInfoMonitor = null,
    signal: c_ulong = 0,
    catalog: ?*Catalog = null,
    pending: bool = false,
    searches: usize = 0,
    search_waiter: bool = false,
    dirty: bool = false,
    stopping: bool = false,
    failed: bool = false,
    generation: u64 = 0,
    icon_reloads: u64 = 0,
    sync_requests: u64 = 0,
    debounce: c_uint = 0,
    cancel: ?*gio.Cancellable = null,
    pub fn lookup(self: *const Index, id: []const u8) ?Entry {
        if (self.catalog) |catalog| for (catalog.entries.items) |entry| {
            if (entry.action == null and std.mem.eql(u8, id, entry.id)) return entry;
        };
        return null;
    }
    pub fn remember(self: *Index, id: []const u8) void {
        const copy = a.dupe(u8, id) catch return;
        for (self.recent.items, 0..) |old, i| if (std.mem.eql(u8, old, id)) {
            a.free(self.recent.orderedRemove(i));
            break;
        };
        if (self.recent.items.len == 32) a.free(self.recent.pop().?);
        self.recent.insert(a, 0, copy) catch a.free(copy);
    }
    pub fn start(self: *Index) void {
        self.monitor = gio.AppInfoMonitor.get();
        self.signal = gio.AppInfoMonitor.signals.changed.connect(self.monitor.?, *Index, monitorChanged, self, .{});
        self.refresh();
    }
    pub fn stop(self: *Index) void {
        if (self.stopping) return;
        self.stopping = true;
        if (self.debounce != 0) _ = glib.Source.remove(self.debounce);
        if (self.monitor) |m| {
            object.signalHandlerDisconnect(m.as(object.Object), self.signal);
            m.unref();
        }
        if (self.cancel) |c| c.cancel();
        if (self.catalog) |c| c.release();
        self.catalog = null;
        for (self.recent.items) |id| a.free(id);
        self.recent.deinit(a);
        self.recent = .empty;
        // Pending GTasks hold the application until the callback has drained.
    }
    fn monitorChanged(_: *gio.AppInfoMonitor, self: *Index) callconv(.c) void {
        if (!self.stopping and self.debounce == 0) self.debounce = glib.timeoutAdd(200, refreshLater, self);
    }
    fn refreshLater(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Index = @ptrCast(@alignCast(data.?));
        self.debounce = 0;
        self.refresh();
        return 0;
    }
    fn refresh(self: *Index) void {
        if (self.pending) {
            self.dirty = true;
            return;
        }
        self.pending = true;
        self.cancel = gio.Cancellable.new();
        self.app.hold();
        const task = gio.Task.new(null, self.cancel, completed, self);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.runInThread(scan);
        task.unref();
    }
    fn scan(task: *gio.Task, _: ?*object.Object, _: ?*anyopaque, cancel: ?*gio.Cancellable) callconv(.c) void {
        const result = collect(cancel.?) catch null;
        task.returnPointer(result, null);
    }
    fn collect(cancel: *gio.Cancellable) !*Catalog {
        const result = try a.create(Catalog);
        result.* = .{ .arena = std.heap.ArenaAllocator.init(a) };
        errdefer result.release();
        // GIR marks this list non-null, but the C API returns NULL for no apps.
        const get: *const fn () callconv(.c) ?*glib.List = @ptrCast(&gio.AppInfo.getAll);
        const all = get();
        defer if (all) |head| {
            var it: ?*glib.List = head;
            while (it) |node| : (it = node.f_next) {
                const info: *gio.AppInfo = @ptrCast(@alignCast(node.f_data.?));
                info.as(object.Object).unref();
            }
            head.free();
        };
        var it = all;
        while (it) |node| : (it = node.f_next) {
            if (cancel.isCancelled() != 0) return error.Canceled;
            if (result.entries.items.len >= 4096) {
                result.truncated = true;
                break;
            }
            const info: *gio.AppInfo = @ptrCast(@alignCast(node.f_data.?));
            const desktop = object.ext.cast(unix.DesktopAppInfo, info) orelse continue;
            // NoDisplay entries (Electron installers like Fluxer generate them and
            // report their ID as the window app_id) stay matchable so running
            // windows resolve a dock icon; Hidden=true entries are gone for good.
            const hidden = info.shouldShow() == 0;
            if (hidden and (desktop.getNodisplay() == 0 or desktop.getIsHidden() != 0)) continue;
            try result.add(info, null, info.getDisplayName(), hidden);
            const actions: [*:null]const ?[*:0]const u8 = @ptrCast(desktop.listActions());
            var i: usize = 0;
            while (actions[i]) |action| : (i += 1) {
                if (i >= 16 or result.entries.items.len >= 4096) {
                    result.truncated = true;
                    break;
                }
                const name = desktop.getActionName(action);
                defer glib.free(name);
                try result.add(info, action, name, hidden);
            }
        }
        return result;
    }
    fn completed(_: ?*object.Object, reply: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Index = @ptrCast(@alignCast(data.?));
        const result: ?*Catalog = @ptrCast(@alignCast(object.ext.cast(gio.Task, reply).?.propagatePointer(null)));
        self.pending = false;
        self.cancel.?.unref();
        self.cancel = null;

        const current: ?app_index.View = if (self.catalog) |old| old.view() else null;
        const new: ?app_index.View = if (result) |c| c.view() else null;
        const decision = app_index.decide(a, current, self.failed, new, self.stopping, self.dirty);
        if (!self.stopping) self.failed = result == null;
        if (result) |c| {
            if (decision.publish) {
                if (self.catalog) |old| old.release();
                self.catalog = c;
                self.generation += 1;
                if (rescanIconTheme()) self.icon_reloads += 1;
                log.info("event=app-index-ready entries={d} truncated={}", .{ c.entries.items.len, c.truncated });
            } else {
                if (decision.unchanged) log.info("event=app-index-unchanged entries={d} truncated={} generation={d}", .{ c.entries.items.len, c.truncated, self.generation });
                c.release();
            }
        }
        if (decision.notify) {
            self.sync_requests += 1;
            self.changed(self.context);
        }
        if (decision.scan_again) {
            self.dirty = false;
            self.refresh();
        }
        // Every exit, including stopping with dirty set, drops the scan hold.
        self.app.release();
    }
};

fn rescanIconTheme() bool {
    const display = gdk.Display.getDefault() orelse return false;
    return icon_theme.reload(gtk.IconTheme.getForDisplay(display));
}
