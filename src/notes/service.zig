//! Session notes service. Owns the document on the GLib main context, holds
//! the store lock, debounces autosave (400 ms), checkpoints every 30 s,
//! reconciles reminders, publishes the bar summary and serves the session
//! notes socket used by `pearl-notes`.
//!
//! All UI surfaces and the CLI observe this one object; no other code writes
//! the store while the service is available.
const std = @import("std");
const glib = @import("glib2");
const model = @import("model.zig");
const rich = @import("rich.zig");
const store = @import("store.zig");
const scheduler = @import("scheduler.zig");
const service_core = @import("service_core.zig");
const rpc = @import("rpc.zig");
const a = std.heap.c_allocator;
const log = std.log.scoped(.notes);

pub const autosave_ms: u32 = 400;
pub const checkpoint_ms: u32 = 30_000;
pub const service_version = "0.1.0";

pub const NotifyFn = *const fn (context: *anyopaque, summary: []const u8, body: []const u8, urgent: bool, replaces: u32) u32;
pub const PresentFn = *const fn (context: *anyopaque, note_id: ?[]const u8) void;

pub const ImportInfo = struct {
    added: usize = 0,
    total: usize = 0,
    written_images: usize = 0,
};

const NotificationSlot = struct {
    id: [model.max_id_length]u8 = @splat(0),
    len: u8 = 0,
    notification: u32 = 0,
};

pub const Service = struct {
    core: service_core.Core = .{},
    arena: std.heap.ArenaAllocator = .init(a),
    threaded: std.Io.Threaded = .init_single_threaded,

    context: ?*anyopaque = null,
    changed: ?*const fn (*anyopaque) void = null,
    document_changed: ?*const fn (*anyopaque) void = null,
    notify: ?NotifyFn = null,
    present: ?PresentFn = null,

    store_state: ?store.Store = null,
    held: ?store.Lock = null,
    dir_path: ?[]const u8 = null,
    available: bool = false,
    started: bool = false,
    locked: bool = false,
    saving_failed: bool = false,

    autosave_source: c_uint = 0,
    reminder_source: c_uint = 0,
    checkpoint_source: c_uint = 0,
    undo_source: c_uint = 0,

    server: ?rpc.Server = null,
    import_buf: std.ArrayList(u8) = .empty,
    notification_slots: [32]NotificationSlot = @splat(.{}),

    fn io(self: *Service) std.Io {
        return self.threaded.io();
    }

    fn publish(self: *Service) void {
        if (self.changed) |f| if (self.context) |ctx| f(ctx);
        if (self.document_changed) |f| if (self.context) |ctx| f(ctx);
    }

    fn storePath(_: *Service) ![]const u8 {
        if (glib.getenv("PEARL_NOTES_DIR")) |value| {
            const path = std.mem.span(value);
            if (path.len > 0 and path[0] == '/') return a.dupe(u8, path);
        }
        if (glib.getenv("XDG_DATA_HOME")) |value| {
            const xdg = std.mem.span(value);
            if (xdg.len > 0 and xdg[0] == '/') return std.fmt.allocPrint(a, "{s}/pearl/notes", .{xdg});
        }
        if (glib.getenv("HOME")) |value| {
            const home = std.mem.span(value);
            if (home.len > 0 and home[0] == '/') return std.fmt.allocPrint(a, "{s}/.local/share/pearl/notes", .{home});
        }
        return error.DataDirectoryUnavailable;
    }

    pub fn start(self: *Service) void {
        if (self.started) return;
        self.started = true;
        const path = self.storePath() catch |err| {
            log.warn("event=notes-store-unavailable error={s}", .{@errorName(err)});
            self.publish();
            return;
        };
        self.dir_path = path;
        var s = store.Store.open(a, self.io(), path) catch |err| {
            log.warn("event=notes-open-failed error={s}", .{@errorName(err)});
            self.publish();
            return;
        };
        const held = s.lock() catch |err| {
            log.warn("event=notes-lock-failed error={s}", .{@errorName(err)});
            s.close();
            self.publish();
            return;
        };
        self.store_state = s;
        self.held = held;
        const loaded = s.load(self.arena.allocator(), nowSeconds()) catch |err| {
            log.warn("event=notes-load-failed error={s}", .{@errorName(err)});
            self.releaseStore();
            self.publish();
            return;
        };
        self.core = .{ .doc = loaded.doc, .recovered = loaded.recovered, .quarantined = loaded.quarantined };
        self.core.revision = 1;
        self.core.saved_revision = 1;
        self.available = true;
        self.saving_failed = false;
        if (loaded.recovered) log.warn("event=notes-store-recovered quarantined={s}", .{loaded.quarantined orelse "none"});
        if (self.checkpoint_source == 0) self.checkpoint_source = glib.timeoutAdd(checkpoint_ms, checkpointCb, self);
        self.reconcileReminders();
        self.armReminder();
        self.publish();
    }

    fn releaseStore(self: *Service) void {
        if (self.autosave_source != 0) _ = glib.Source.remove(self.autosave_source);
        self.autosave_source = 0;
        if (self.checkpoint_source != 0) _ = glib.Source.remove(self.checkpoint_source);
        self.checkpoint_source = 0;
        if (self.reminder_source != 0) _ = glib.Source.remove(self.reminder_source);
        self.reminder_source = 0;
        if (self.undo_source != 0) _ = glib.Source.remove(self.undo_source);
        self.undo_source = 0;
        if (self.server) |*server| server.deinit();
        self.server = null;
        self.import_buf.deinit(a);
        self.import_buf = .empty;
        if (self.held) |*lock| lock.release();
        self.held = null;
        if (self.store_state) |*s| s.close();
        self.store_state = null;
        if (self.dir_path) |p| a.free(p);
        self.dir_path = null;
        self.available = false;
    }

    pub fn stop(self: *Service) void {
        if (!self.started) return;
        if (self.available) _ = self.flushNow();
        self.releaseStore();
        self.started = false;
        self.core = .{};
        self.releaseArena();
    }

    fn releaseArena(self: *Service) void {
        const old = self.arena;
        self.arena = std.heap.ArenaAllocator.init(a);
        old.deinit();
    }

    /// Write any dirty document immediately. Returns false on a store error;
    /// the in-memory document stays dirty and is retried at the next trigger.
    pub fn flushNow(self: *Service) bool {
        if (!self.available) return false;
        if (!self.core.dirty()) return true;
        const s = &(self.store_state orelse return false);
        var tmp = std.heap.ArenaAllocator.init(a);
        defer tmp.deinit();
        s.save(tmp.allocator(), self.core.doc, .{}) catch |err| {
            self.saving_failed = true;
            log.warn("event=notes-save-failed error={s}", .{@errorName(err)});
            self.publish();
            return false;
        };
        self.compact();
        self.core.markSaved();
        self.saving_failed = false;
        return true;
    }

    fn compact(self: *Service) void {
        var next = std.heap.ArenaAllocator.init(a);
        const na = next.allocator();
        const canon = store.canonicalDocument(na, self.core.doc) catch {
            next.deinit();
            return;
        };
        var undo_copy: ?service_core.Deleted = null;
        if (self.core.undo) |entry| {
            const note = copyNote(na, entry.note) catch {
                next.deinit();
                return;
            };
            undo_copy = .{ .note = note, .index = entry.index, .deleted_at = entry.deleted_at };
        }
        const old = self.arena;
        self.arena = next;
        old.deinit();
        self.core.doc = canon;
        self.core.undo = undo_copy;
    }

    fn copyNote(alloc: std.mem.Allocator, note: model.Note) !model.Note {
        var copy = note;
        copy.id = try alloc.dupe(u8, note.id);
        copy.body = try alloc.dupe(u8, note.body);
        copy.geometry.output = try alloc.dupe(u8, note.geometry.output);
        const imgs = try alloc.alloc(model.ImageRef, note.images.len);
        for (note.images, 0..) |img, i| {
            imgs[i] = .{
                .id = try alloc.dupe(u8, img.id),
                .name = try alloc.dupe(u8, img.name),
                .w = img.w,
                .h = img.h,
            };
        }
        copy.images = imgs;
        return copy;
    }

    fn scheduleAutosave(self: *Service) void {
        if (!self.available) return;
        if (self.autosave_source != 0) _ = glib.Source.remove(self.autosave_source);
        self.autosave_source = glib.timeoutAdd(autosave_ms, autosaveCb, self);
    }

    fn autosaveCb(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(context.?));
        self.autosave_source = 0;
        if (!self.available) return 0;
        _ = self.flushNow();
        self.publish();
        return 0;
    }

    fn checkpointCb(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(context.?));
        self.checkpoint_source = 0;
        if (!self.available) return 0;
        if (self.core.dirty()) {
            _ = self.flushNow();
            self.publish();
        }
        self.checkpoint_source = glib.timeoutAdd(checkpoint_ms, checkpointCb, self);
        return 0;
    }

    fn undoExpiredCb(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(context.?));
        self.undo_source = 0;
        self.core.expireUndo(nowSeconds());
        self.publish();
        return 0;
    }

    fn newId(_: *Service, alloc: std.mem.Allocator) ![]const u8 {
        const now = nowSeconds();
        var bytes: [8]u8 = undefined;
        const count = std.os.linux.getrandom(&bytes, bytes.len, 0);
        const nonce: u64 = if (count == bytes.len) std.mem.readInt(u64, &bytes, .little) else @intCast(@max(now, 1));
        const millis = now *| 1000 +| @as(i64, @intCast(nonce % 1000));
        return model.newId(alloc, millis, nonce ^ (@as(u64, @intCast(std.os.linux.getpid())) << 32));
    }

    pub fn setLocked(self: *Service, locked: bool) void {
        if (self.locked == locked) return;
        self.locked = locked;
        if (locked) {
            if (self.reminder_source != 0) _ = glib.Source.remove(self.reminder_source);
            self.reminder_source = 0;
        } else if (self.available) {
            self.reconcileReminders();
            self.armReminder();
        }
        self.publish();
    }

    /// Note id behind a reminder notification raised by this service, if any.
    /// The returned slice borrows the slot table and is valid until the next
    /// reminder mutation.
    pub fn noteForNotification(self: *Service, notification_id: u32) ?[]const u8 {
        if (notification_id == 0) return null;
        for (self.notification_slots) |slot| {
            if (slot.len > 0 and slot.notification == notification_id) return slot.id[0..slot.len];
        }
        return null;
    }

    fn clearNotificationSlot(self: *Service, note_id: []const u8) void {
        for (&self.notification_slots) |*slot| {
            if (slot.len > 0 and std.mem.eql(u8, slot.id[0..slot.len], note_id)) {
                slot.len = 0;
                slot.notification = 0;
                return;
            }
        }
    }

    fn takeNotificationSlot(self: *Service, note_id: []const u8) u32 {
        for (&self.notification_slots) |*slot| {
            if (slot.len > 0 and std.mem.eql(u8, slot.id[0..slot.len], note_id)) return slot.notification;
        }
        return 0;
    }

    fn storeNotificationSlot(self: *Service, note_id: []const u8, id: u32) void {
        if (note_id.len > model.max_id_length or id == 0) return;
        var free_slot: ?*NotificationSlot = null;
        for (&self.notification_slots) |*slot| {
            if (slot.len > 0 and std.mem.eql(u8, slot.id[0..slot.len], note_id)) {
                slot.notification = id;
                return;
            }
            if (slot.len == 0 and free_slot == null) free_slot = slot;
        }
        const slot = free_slot orelse &self.notification_slots[0];
        @memcpy(slot.id[0..note_id.len], note_id);
        slot.len = @intCast(note_id.len);
        slot.notification = id;
    }

    fn reconcileReminders(self: *Service) void {
        if (!self.available or self.locked) return;
        const now = nowSeconds();
        const alloc = self.arena.allocator();
        const result = scheduler.reconcile(alloc, self.core.doc, now) catch |err| {
            log.warn("event=notes-reminder-reconcile-failed error={s}", .{@errorName(err)});
            return;
        };
        if (result.events.len == 0) return;
        // Copy due events out of the arena before flushNow may compact it.
        var tmp = std.heap.ArenaAllocator.init(a);
        defer tmp.deinit();
        const ta = tmp.allocator();
        const DueCopy = struct { id: []const u8, body: []const u8 };
        var due: std.ArrayList(DueCopy) = .empty;
        for (result.events) |event| {
            if (event.kind != .due) continue;
            const note = if (model.find(self.core.doc, event.note_id)) |idx| self.core.doc.notes[idx] else continue;
            const preview = rich.plainPreview(ta, note.body, 80) catch "";
            due.append(ta, .{ .id = ta.dupe(u8, note.id) catch event.note_id, .body = preview }) catch {};
        }
        self.core.applyDocument(result.doc);
        _ = self.flushNow();
        self.publish();
        const notify = self.notify orelse return;
        const context = self.context orelse return;
        if (due.items.len == 0) return;
        if (due.items.len > 1) {
            const body = std.fmt.allocPrint(ta, "{d} reminders due", .{due.items.len}) catch "Reminders due";
            _ = notify(context, "Sticky Notes", body, false, 0);
            return;
        }
        const item = due.items[0];
        const replaces = self.takeNotificationSlot(item.id);
        const body = if (item.body.len > 0) item.body else "Reminder due";
        const id = notify(context, "Sticky Notes reminder", body, false, replaces);
        self.storeNotificationSlot(item.id, id);
    }

    fn armReminder(self: *Service) void {
        if (self.reminder_source != 0) _ = glib.Source.remove(self.reminder_source);
        self.reminder_source = 0;
        if (!self.available or self.locked) return;
        const delay = scheduler.nextWakeDelayMs(self.core.doc, nowSeconds()) orelse return;
        self.reminder_source = glib.timeoutAdd(@max(delay, 25), reminderCb, self);
    }

    fn reminderCb(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(context.?));
        self.reminder_source = 0;
        if (!self.available or self.locked) return 0;
        self.reconcileReminders();
        self.armReminder();
        return 0;
    }

    // ---- mutations -------------------------------------------------------

    pub fn createNote(self: *Service, color: model.Color, output: []const u8, text: ?[]const u8) ![]u8 {
        if (!self.available) return error.Unavailable;
        const alloc = self.arena.allocator();
        const now = nowSeconds();
        const id = try self.newId(alloc);
        _ = try self.core.create(alloc, id, now, color, output);
        if (text) |plain| {
            const html = try rich.plainDocument(alloc, plain);
            try self.core.setBody(alloc, id, html, now);
        }
        _ = self.flushNow();
        self.publish();
        return a.dupe(u8, id);
    }

    /// Copy a note (body, colour, size and images; pin and reminder are
    /// dropped, position offset by 24 px) and persist it. Returns a heap copy
    /// of the new id, or null when the source note is gone.
    pub fn duplicateNote(self: *Service, id: []const u8) !?[]u8 {
        if (!self.available) return error.Unavailable;
        const alloc = self.arena.allocator();
        const now = nowSeconds();
        const new_id = try self.newId(alloc);
        const duplicate = try self.core.duplicate(alloc, id, new_id, now);
        if (duplicate == null) return null;
        self.afterStructural();
        return try a.dupe(u8, new_id);
    }

    pub fn setBody(self: *Service, id: []const u8, html: []const u8) !void {
        if (!self.available) return error.Unavailable;
        try self.core.setBody(self.arena.allocator(), id, html, nowSeconds());
        self.scheduleAutosave();
        self.publish();
    }

    pub fn setContent(self: *Service, id: []const u8, html: []const u8, images: []const model.ImageRef) !void {
        if (!self.available) return error.Unavailable;
        const alloc = self.arena.allocator();
        var owned: std.ArrayList(model.ImageRef) = .empty;
        for (images) |image| {
            try owned.append(alloc, .{
                .id = try alloc.dupe(u8, image.id),
                .name = try alloc.dupe(u8, image.name),
                .w = image.w,
                .h = image.h,
            });
        }
        try self.core.setContent(alloc, id, html, owned.items, nowSeconds());
        self.scheduleAutosave();
        self.publish();
    }

    pub fn setColor(self: *Service, id: []const u8, color: model.Color) !void {
        if (!self.available) return error.Unavailable;
        try self.core.setColor(self.arena.allocator(), id, color, nowSeconds());
        self.afterStructural();
    }

    pub fn setPinned(self: *Service, id: []const u8, pinned: bool) !void {
        if (!self.available) return error.Unavailable;
        try self.core.setPinned(self.arena.allocator(), id, pinned, nowSeconds());
        self.afterStructural();
    }

    pub fn setGeometry(self: *Service, id: []const u8, geometry: model.Geometry) !void {
        if (!self.available) return error.Unavailable;
        try self.core.setGeometry(self.arena.allocator(), id, geometry, nowSeconds());
        self.scheduleAutosave();
        self.publish();
    }

    fn afterStructural(self: *Service) void {
        const now = nowSeconds();
        self.core.expireUndo(now);
        _ = self.flushNow();
        self.armReminder();
        self.publish();
    }

    pub fn deleteNote(self: *Service, id: []const u8) !bool {
        if (!self.available) return error.Unavailable;
        const now = nowSeconds();
        const removed = try self.core.delete(self.arena.allocator(), id, now);
        if (removed == null) return false;
        self.clearNotificationSlot(id);
        _ = self.flushNow();
        if (self.undo_source != 0) _ = glib.Source.remove(self.undo_source);
        self.undo_source = glib.timeoutAdd((model.undo_window_seconds + 1) * 1000, undoExpiredCb, self);
        self.armReminder();
        self.publish();
        return true;
    }

    pub fn undoDelete(self: *Service) !bool {
        if (!self.available) return error.Unavailable;
        const restored = self.core.undoDelete(self.arena.allocator(), nowSeconds()) catch |err| switch (err) {
            error.DuplicateNoteId, error.TooManyNotes => return err,
            else => return err,
        };
        if (restored == null) {
            self.publish();
            return false;
        }
        _ = self.flushNow();
        self.armReminder();
        self.publish();
        return true;
    }

    pub fn expireUndo(self: *Service) void {
        self.core.expireUndo(nowSeconds());
    }

    pub fn importBytes(self: *Service, bytes: []const u8) !ImportInfo {
        if (!self.available) return error.Unavailable;
        const s = &(self.store_state orelse return error.Unavailable);
        const now = nowSeconds();
        const before = self.core.doc.notes.len;
        const result = try s.importJson(self.arena.allocator(), self.core.doc, bytes, now);
        const added = result.doc.notes.len - before;
        self.core.reset(result.doc);
        self.compact();
        self.afterStructural();
        return .{ .added = added, .total = self.core.doc.notes.len, .written_images = result.written_images };
    }

    pub fn exportJson(self: *Service, alloc: std.mem.Allocator) ![]const u8 {
        if (!self.available) return error.Unavailable;
        const s = &(self.store_state orelse return error.Unavailable);
        return s.exportJson(alloc, self.core.doc, nowSeconds());
    }

    pub fn noteExists(self: *Service, id: []const u8) bool {
        return model.find(self.core.doc, id) != null;
    }

    pub fn setReminder(self: *Service, id: []const u8, due_at: i64) !void {
        if (!self.available) return error.Unavailable;
        try self.core.setReminder(self.arena.allocator(), id, due_at, nowSeconds());
        _ = self.flushNow();
        self.armReminder();
        self.publish();
    }

    pub fn removeReminder(self: *Service, id: []const u8) !void {
        if (!self.available) return error.Unavailable;
        try self.core.removeReminder(self.arena.allocator(), id, nowSeconds());
        self.clearNotificationSlot(id);
        _ = self.flushNow();
        self.armReminder();
        self.publish();
    }

    pub fn reminderAction(self: *Service, action: scheduler.Action, id: []const u8) !scheduler.ActionResult {
        if (!self.available) return error.Unavailable;
        const result = try self.core.applyReminderAction(self.arena.allocator(), .{ .action = action, .note_id = id }, nowSeconds());
        switch (action) {
            .dismiss => {
                self.clearNotificationSlot(id);
                _ = self.flushNow();
            },
            .open => {},
            .snooze_short, .snooze_long => {
                if (result.doc != null) _ = self.flushNow();
            },
        }
        self.armReminder();
        self.publish();
        if (result.focus_note) {
            if (self.present) |f| if (self.context) |ctx| f(ctx, id);
        }
        return result;
    }

    // ---- session socket --------------------------------------------------

    pub fn startServer(self: *Service, runtime: []const u8, session: []const u8) void {
        if (self.server != null or !self.available) return;
        const path = rpc.endpoint(a, runtime, session) catch |err| {
            log.warn("event=notes-socket-path-failed error={s}", .{@errorName(err)});
            return;
        };
        var server = rpc.Server.init(a, path, self, rpcHandle) catch |err| {
            log.warn("event=notes-socket-failed error={s}", .{@errorName(err)});
            a.free(path);
            return;
        };
        a.free(path);
        server.start() catch |err| {
            log.warn("event=notes-socket-start-failed error={s}", .{@errorName(err)});
            server.deinit();
            return;
        };
        self.server = server;
        log.info("event=notes-socket-ready", .{});
    }

    fn rpcHandle(context: *anyopaque, alloc: std.mem.Allocator, request: rpc.Request) ![]const u8 {
        const self: *Service = @ptrCast(@alignCast(context));
        switch (request.op) {
            .ping => {
                const Payload = struct { version: []const u8 = service_version, summary: SummaryJson };
                return std.json.Stringify.valueAlloc(alloc, Payload{ .summary = summaryJson(self.core.summary()) }, .{});
            },
            .new => {
                const color = if (request.color) |c| try model.parseColor(c) else model.Color.yellow;
                const id_owned = try self.createNote(color, request.output orelse "", request.text);
                defer a.free(id_owned);
                const Payload = struct { id: []const u8, summary: SummaryJson };
                return std.json.Stringify.valueAlloc(alloc, Payload{ .id = id_owned, .summary = summaryJson(self.core.summary()) }, .{});
            },
            .open => {
                if (request.id) |id| if (!self.noteExists(id)) return error.NoteNotFound;
                if (self.present) |f| if (self.context) |ctx| f(ctx, request.id);
                return "{}";
            },
            .board => {
                if (self.present) |f| if (self.context) |ctx| f(ctx, null);
                return "{}";
            },
            .import_begin => {
                self.import_buf.clearRetainingCapacity();
                return "{}";
            },
            .import_chunk => {
                const data = request.data orelse return error.InvalidRequest;
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data) catch return error.InvalidImageData;
                if (self.import_buf.items.len + decoded_len > model.max_export_bytes) return error.ExportTooLarge;
                const chunk_start = self.import_buf.items.len;
                try self.import_buf.resize(a, chunk_start + decoded_len);
                std.base64.standard.Decoder.decode(self.import_buf.items[chunk_start..], data) catch return error.InvalidImageData;
                const Payload = struct { bytes: usize };
                return std.json.Stringify.valueAlloc(alloc, Payload{ .bytes = self.import_buf.items.len }, .{});
            },
            .import_commit => {
                const bytes = self.import_buf.items;
                const info = try self.importBytes(bytes);
                self.import_buf.clearRetainingCapacity();
                const Payload = struct { added: usize, total: usize, written_images: usize };
                return std.json.Stringify.valueAlloc(alloc, Payload{ .added = info.added, .total = info.total, .written_images = info.written_images }, .{});
            },
        }
    }
};

const SummaryJson = struct {
    total: u32,
    pinned: u32,
    reminders: u32,
    next_due: ?i64,
    warning: bool,
};

fn summaryJson(s: model.Summary) SummaryJson {
    return .{ .total = s.total, .pinned = s.pinned, .reminders = s.reminders, .next_due = s.next_due, .warning = s.warning };
}

fn nowSeconds() i64 {
    const seconds = std.Io.Clock.real.now(std.Options.debug_io).toSeconds();
    return if (seconds > 0 and seconds < std.math.maxInt(i64)) @intCast(seconds) else 0;
}

test "service constants are bounded" {
    try std.testing.expect(autosave_ms == 400);
    try std.testing.expect(checkpoint_ms == 30_000);
}
