//! Session notes service. Owns the document on the GLib main context, holds
//! the store lock, debounces autosave (400 ms), checkpoints every 30 s,
//! reconciles reminders and publishes the bar summary. `pearlctl notes`
//! reaches it through the shell's control endpoint; the standalone board uses
//! the same service directly.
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
const paths = @import("paths.zig");
const spool = @import("spool.zig");
const i18n = @import("i18n");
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

/// Bounded snapshot of the notes behind one notification id. Owned by the
/// caller so service mutations during action handling cannot invalidate it.
pub const NotificationTargets = struct {
    ids: [32][model.max_id_length]u8 = @splat(@splat(0)),
    lens: [32]u8 = @splat(0),
    count: usize = 0,

    pub fn slice(self: *const NotificationTargets, index: usize) []const u8 {
        return self.ids[index][0..self.lens[index]];
    }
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
    /// Explicit store selected by the standalone board host (`--store`).
    store_override: ?[]const u8 = null,
    available: bool = false,
    started: bool = false,
    locked: bool = false,
    /// True only once the shell's notification service can actually deliver.
    /// Standalone hosts leave this false so due reminders stay pending instead
    /// of being marked fired without a notification.
    notifications_usable: bool = false,
    saving_failed: bool = false,

    autosave_source: c_uint = 0,
    reminder_source: c_uint = 0,
    checkpoint_source: c_uint = 0,
    undo_source: c_uint = 0,

    spool_runtime: ?[]u8 = null,
    spool_session: [32]u8 = @splat(0),
    spool_ready: bool = false,
    notification_slots: [32]NotificationSlot = @splat(.{}),

    fn io(self: *Service) std.Io {
        return self.threaded.io();
    }

    fn publish(self: *Service) void {
        if (self.changed) |f| if (self.context) |ctx| f(ctx);
        if (self.document_changed) |f| if (self.context) |ctx| f(ctx);
    }

    fn envSlice(name: [*:0]const u8) ?[]const u8 {
        const value = glib.getenv(name) orelse return null;
        return std.mem.span(value);
    }

    fn storePath(self: *Service) ![]const u8 {
        if (self.store_override) |explicit| return a.dupe(u8, explicit);
        return paths.resolveValues(a, null, envSlice("PEARL_NOTES_DIR"), envSlice("XDG_DATA_HOME"), envSlice("HOME"));
    }

    /// Remember the session scope used for one-shot stdin/blob transfers.
    /// Invalid or mismatched scopes clear the scope rather than leaving a
    /// stale directory readable by a later control request.
    pub fn setSpoolScope(self: *Service, runtime: []const u8, session: []const u8) void {
        if (!spool.validScope(runtime, session)) {
            self.clearSpoolScope();
            return;
        }
        if (self.spool_ready) {
            if (self.spool_runtime) |current| {
                if (std.mem.eql(u8, current, runtime) and std.mem.eql(u8, &self.spool_session, session[0..32])) return;
            }
        }
        const owned = a.dupe(u8, runtime) catch {
            self.clearSpoolScope();
            return;
        };
        if (self.spool_runtime) |old| a.free(old);
        self.spool_runtime = owned;
        @memcpy(&self.spool_session, session[0..32]);
        self.spool_ready = true;
        if (self.started) spool.sweep(a, self.io(), self.spool_runtime.?, &self.spool_session);
    }

    pub fn clearSpoolScope(self: *Service) void {
        if (self.spool_runtime) |runtime| a.free(runtime);
        self.spool_runtime = null;
        self.spool_session = @splat(0);
        self.spool_ready = false;
    }

    pub fn start(self: *Service) void {
        if (self.started) return;
        self.started = true;
        if (self.spool_ready) if (self.spool_runtime) |runtime| spool.sweep(a, self.io(), runtime, &self.spool_session);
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
        if (self.reconcileReminders()) self.armReminder();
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
        if (self.held) |*lock| lock.release();
        self.held = null;
        if (self.store_state) |*s| s.close();
        self.store_state = null;
        if (self.dir_path) |p| a.free(p);
        self.dir_path = null;
        self.available = false;
    }

    pub fn stop(self: *Service) void {
        self.clearSpoolScope();
        if (!self.started) return;
        if (self.available) _ = self.flushNow();
        self.releaseStore();
        self.started = false;
        self.notification_slots = @splat(.{});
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
        var quarantined_copy: ?[]const u8 = null;
        if (self.core.quarantined) |path| {
            quarantined_copy = na.dupe(u8, path) catch {
                next.deinit();
                return;
            };
        }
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
        self.core.quarantined = quarantined_copy;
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
        if (self.spool_ready) if (self.spool_runtime) |runtime| spool.sweepOlder(a, self.io(), runtime, &self.spool_session, 3_600_000_000_000);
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
            if (self.reconcileReminders()) self.armReminder();
        }
        self.publish();
    }

    /// The shell reports the notification service readiness here. While it is
    /// unusable reminders are left scheduled (never consumed or marked fired);
    /// when it becomes usable a pending due reminder is reconciled immediately
    /// and the timer is re-armed.
    pub fn setNotificationsUsable(self: *Service, usable: bool) void {
        if (self.notifications_usable == usable) return;
        self.notifications_usable = usable;
        if (!self.available or self.locked) return;
        if (usable) {
            if (self.reconcileReminders()) self.armReminder();
        } else if (self.reminder_source != 0) {
            _ = glib.Source.remove(self.reminder_source);
            self.reminder_source = 0;
        }
    }

    fn notificationReady(self: *Service) bool {
        return self.notifications_usable and self.notify != null and self.context != null;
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

    /// Copy every note id associated with `notification_id`. A coalesced
    /// reminder notification owns one id shared by all due notes.
    pub fn notesForNotification(self: *Service, notification_id: u32, targets: *NotificationTargets) void {
        targets.* = .{};
        if (notification_id == 0) return;
        for (self.notification_slots) |slot| {
            if (slot.len == 0 or slot.notification != notification_id) continue;
            if (targets.count >= targets.ids.len) break;
            @memcpy(targets.ids[targets.count][0..slot.len], slot.id[0..slot.len]);
            targets.lens[targets.count] = slot.len;
            targets.count += 1;
        }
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

    /// Release every note slot owned by a handled reminder notification. A
    /// coalesced catch-up notification shares one id across its due notes.
    pub fn clearNotification(self: *Service, notification_id: u32) void {
        if (notification_id == 0) return;
        for (&self.notification_slots) |*slot| {
            if (slot.len > 0 and slot.notification == notification_id) {
                slot.len = 0;
                slot.notification = 0;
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

    /// Returns true when no due notification is still deferred, so callers
    /// know whether it is safe to arm the next reminder timer. Delivery is
    /// attempted before the reconciled document is committed: if the
    /// notification cannot be posted, due reminders stay scheduled instead of
    /// being marked fired without a notification.
    fn reconcileReminders(self: *Service) bool {
        if (!self.available or self.locked or !self.notificationReady()) return false;
        const now = nowSeconds();
        const alloc = self.arena.allocator();
        const result = scheduler.reconcile(alloc, self.core.doc, now) catch |err| {
            log.warn("event=notes-reminder-reconcile-failed error={s}", .{@errorName(err)});
            return false;
        };
        if (result.events.len == 0) return true;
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
        if (due.items.len > 0) {
            const notify = self.notify orelse return false;
            const context = self.context orelse return false;
            if (due.items.len > 1) {
                var body_buf: [64]u8 = undefined;
                const body = i18n.fmt(&body_buf, "{d} reminders due", .{due.items.len});
                const id = notify(context, i18n.tr("Sticky Notes"), body, false, 0);
                if (id == 0) {
                    log.warn("event=notes-reminder-notify-failed", .{});
                    return false;
                }
                self.core.applyDocument(result.doc);
                _ = self.flushNow();
                self.publish();
                // Track every due note under the coalesced notification id so
                // Open, Snooze and Dismiss resolve all of them.
                for (due.items) |item| self.storeNotificationSlot(item.id, id);
                return true;
            }
            const item = due.items[0];
            const replaces = self.takeNotificationSlot(item.id);
            const body = if (item.body.len > 0) item.body else i18n.tr("Reminder due");
            const id = notify(context, i18n.tr("Sticky Notes reminder"), body, false, replaces);
            if (id == 0) {
                log.warn("event=notes-reminder-notify-failed", .{});
                return false;
            }
            self.core.applyDocument(result.doc);
            _ = self.flushNow();
            self.publish();
            self.storeNotificationSlot(item.id, id);
            return true;
        }
        // Only missed reminders remain: mark them missed without notifying.
        self.core.applyDocument(result.doc);
        _ = self.flushNow();
        self.publish();
        return true;
    }

    fn armReminder(self: *Service) void {
        if (self.reminder_source != 0) _ = glib.Source.remove(self.reminder_source);
        self.reminder_source = 0;
        if (!self.available or self.locked or !self.notificationReady()) return;
        const delay = scheduler.nextWakeDelayMs(self.core.doc, nowSeconds()) orelse return;
        self.reminder_source = glib.timeoutAdd(@max(delay, 25), reminderCb, self);
    }

    fn reminderCb(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(context.?));
        self.reminder_source = 0;
        if (!self.available or self.locked or !self.notificationReady()) return 0;
        if (self.reconcileReminders()) self.armReminder();
        return 0;
    }

    // ---- mutations -------------------------------------------------------

    pub fn createNote(self: *Service, color: model.Color, output: []const u8, text: ?[]const u8) ![]u8 {
        if (!self.available) return error.Unavailable;
        const alloc = self.arena.allocator();
        const now = nowSeconds();
        const id = try self.newId(alloc);
        // flushNow() may compact and free the arena that owns `id`.
        const id_copy = try a.dupe(u8, id);
        errdefer a.free(id_copy);
        _ = try self.core.create(alloc, id, now, color, output);
        if (text) |plain| {
            const html = try rich.plainDocument(alloc, plain);
            try self.core.setBody(alloc, id, html, now);
        }
        _ = self.flushNow();
        self.publish();
        return id_copy;
    }

    /// Copy a note (body, colour, size and images; pin and reminder are
    /// dropped, position offset by 24 px) and persist it. Returns a heap copy
    /// of the new id, or null when the source note is gone.
    pub fn duplicateNote(self: *Service, id: []const u8) !?[]u8 {
        if (!self.available) return error.Unavailable;
        const alloc = self.arena.allocator();
        const now = nowSeconds();
        const new_id = try self.newId(alloc);
        // afterStructural() may compact and free the arena that owns `new_id`.
        const owned = try a.dupe(u8, new_id);
        const duplicate = self.core.duplicate(alloc, id, new_id, now) catch |err| {
            a.free(owned);
            return err;
        };
        if (duplicate == null) {
            a.free(owned);
            return null;
        }
        self.afterStructural();
        return owned;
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

    /// Small control-v1 status document. The caller supplies the session lock
    /// state because privacy locking is owned by the surrounding session.
    pub fn statusJson(self: *Service, alloc: std.mem.Allocator, locked: bool) ![]const u8 {
        const owned = if (self.dir_path == null) self.storePath() catch null else null;
        defer if (owned) |path| a.free(path);
        const Payload = struct {
            available: bool,
            locked: bool,
            store: ?[]const u8 = null,
            summary: ?SummaryJson = null,
        };
        const summary: ?SummaryJson = if (self.available) summaryJson(self.core.summary()) else null;
        return std.json.Stringify.valueAlloc(alloc, Payload{
            .available = self.available,
            .locked = locked,
            .store = self.dir_path orelse owned,
            .summary = summary,
        }, .{ .emit_null_optional_fields = false });
    }

    pub fn createNoteJson(self: *Service, alloc: std.mem.Allocator, color: model.Color, output: []const u8, text: ?[]const u8) ![]const u8 {
        const id_owned = try self.createNote(color, output, text);
        defer a.free(id_owned);
        const Payload = struct { id: []const u8, summary: SummaryJson };
        return std.json.Stringify.valueAlloc(alloc, Payload{ .id = id_owned, .summary = summaryJson(self.core.summary()) }, .{});
    }

    pub fn importBytesJson(self: *Service, alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        const info = try self.importBytes(bytes);
        const Payload = struct { added: usize, total: usize, written_images: usize };
        return std.json.Stringify.valueAlloc(alloc, Payload{ .added = info.added, .total = info.total, .written_images = info.written_images }, .{});
    }

    pub fn openNote(self: *Service, id: ?[]const u8) !void {
        if (!self.available) return error.Unavailable;
        if (id) |note_id| if (!self.noteExists(note_id)) return error.NoteNotFound;
        const present = self.present orelse return error.Unavailable;
        const ctx = self.context orelse return error.Unavailable;
        present(ctx, id);
    }

    pub fn openBoard(self: *Service) !void {
        try self.openNote(null);
    }

    /// Read and consume one staged transfer. The token never names a path on
    /// disk; the spool helper validates and unlinks it.
    pub fn readSpool(self: *Service, alloc: std.mem.Allocator, token: []const u8, limit: usize) ![]u8 {
        const runtime = self.spool_runtime orelse return error.StaleTransfer;
        if (!self.spool_ready or !spool.validScope(runtime, &self.spool_session)) return error.StaleTransfer;
        return spool.readAndConsume(alloc, self.io(), runtime, &self.spool_session, token, limit);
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
        var result = try self.core.applyReminderAction(self.arena.allocator(), .{ .action = action, .note_id = id }, nowSeconds());
        switch (action) {
            .dismiss => {
                self.clearNotificationSlot(id);
                _ = self.flushNow();
            },
            .open => self.clearNotificationSlot(id),
            .snooze_short, .snooze_long => {
                if (result.doc != null) _ = self.flushNow();
            },
        }
        self.armReminder();
        self.publish();
        if (result.focus_note) {
            if (self.present) |f| if (self.context) |ctx| f(ctx, id);
        }
        // The returned document is owned by the arena that flushNow() may
        // have just compacted; callers use the service's current core doc.
        result.doc = null;
        return result;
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

const NotifyRecorder = struct {
    calls: usize = 0,
    next_id: u32 = 1,
    replaces: u32 = 0,
    summary: [64]u8 = undefined,
    summary_len: usize = 0,
    body: [96]u8 = undefined,
    body_len: usize = 0,

    fn notify(context: *anyopaque, summary: []const u8, body: []const u8, urgent: bool, replaces: u32) u32 {
        _ = urgent;
        const self: *NotifyRecorder = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.replaces = replaces;
        self.summary_len = @min(summary.len, self.summary.len);
        @memcpy(self.summary[0..self.summary_len], summary[0..self.summary_len]);
        self.body_len = @min(body.len, self.body.len);
        @memcpy(self.body[0..self.body_len], body[0..self.body_len]);
        return self.next_id;
    }
};

fn dueDocument(alloc: std.mem.Allocator, ids: []const []const u8, due_at: i64) !model.Document {
    const notes = try alloc.alloc(model.Note, ids.len);
    for (ids, 0..) |id, index| {
        notes[index] = .{
            .id = id,
            .body = "<p>item</p>",
            .reminder = .{ .due_at = due_at, .state = .scheduled },
        };
    }
    return .{ .notes = notes };
}

test "reminders wait for notification readiness and successful delivery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var service: Service = .{};
    defer {
        if (service.reminder_source != 0) _ = glib.Source.remove(service.reminder_source);
        service.clearSpoolScope();
        service.arena.deinit();
    }
    var recorder: NotifyRecorder = .{ .next_id = 0 };
    service.available = true;
    service.context = &recorder;
    service.notify = NotifyRecorder.notify;
    service.core = .{
        .doc = try dueDocument(arena.allocator(), &.{"due1"}, nowSeconds() - 5),
        .revision = 1,
        .saved_revision = 1,
    };

    // Unusable notification service: defer without consuming the reminder.
    try std.testing.expect(!service.reconcileReminders());
    try std.testing.expectEqual(@as(usize, 0), recorder.calls);
    try std.testing.expectEqual(model.ReminderState.scheduled, service.core.doc.notes[0].reminder.?.state);
    try std.testing.expectEqual(@as(u32, 0), service.takeNotificationSlot("due1"));

    // Usable service whose warning could not be posted also defers.
    service.notifications_usable = true;
    try std.testing.expect(!service.reconcileReminders());
    try std.testing.expectEqual(@as(usize, 1), recorder.calls);
    try std.testing.expectEqual(model.ReminderState.scheduled, service.core.doc.notes[0].reminder.?.state);
    try std.testing.expectEqual(@as(u32, 0), service.takeNotificationSlot("due1"));

    // Once delivery succeeds the reminder is marked fired and mapped to its id.
    recorder.next_id = 41;
    try std.testing.expect(service.reconcileReminders());
    try std.testing.expectEqual(@as(usize, 2), recorder.calls);
    try std.testing.expectEqual(model.ReminderState.fired, service.core.doc.notes[0].reminder.?.state);
    try std.testing.expectEqual(@as(u32, 41), service.takeNotificationSlot("due1"));
    var targets: NotificationTargets = .{};
    service.notesForNotification(41, &targets);
    try std.testing.expectEqual(@as(usize, 1), targets.count);
    try std.testing.expectEqualStrings("due1", targets.slice(0));
}

test "coalesced reminder notifications track every due note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var service: Service = .{};
    defer {
        if (service.reminder_source != 0) _ = glib.Source.remove(service.reminder_source);
        service.clearSpoolScope();
        service.arena.deinit();
    }
    var recorder: NotifyRecorder = .{ .next_id = 77 };
    service.available = true;
    service.notifications_usable = true;
    service.context = &recorder;
    service.notify = NotifyRecorder.notify;
    service.core = .{
        .doc = try dueDocument(arena.allocator(), &.{ "a", "b" }, nowSeconds() - 5),
        .revision = 1,
        .saved_revision = 1,
    };

    try std.testing.expect(service.reconcileReminders());
    try std.testing.expectEqualStrings("Sticky Notes", recorder.summary[0..recorder.summary_len]);
    try std.testing.expectEqualStrings("2 reminders due", recorder.body[0..recorder.body_len]);
    try std.testing.expectEqual(model.ReminderState.fired, service.core.doc.notes[0].reminder.?.state);
    try std.testing.expectEqual(model.ReminderState.fired, service.core.doc.notes[1].reminder.?.state);

    var targets: NotificationTargets = .{};
    service.notesForNotification(77, &targets);
    try std.testing.expectEqual(@as(usize, 2), targets.count);
    try std.testing.expectEqualStrings("a", targets.slice(0));
    try std.testing.expectEqualStrings("b", targets.slice(1));
}

test "reminder open action releases its note slot" {
    var service: Service = .{ .available = true };
    service.storeNotificationSlot("a", 9);
    const result = try service.reminderAction(.open, "a");
    try std.testing.expect(result.focus_note);
    try std.testing.expectEqual(@as(u32, 0), service.takeNotificationSlot("a"));
}

test "handled reminder notifications release their note slots" {
    var service: Service = .{};
    service.storeNotificationSlot("a", 61);
    service.storeNotificationSlot("b", 61);
    service.storeNotificationSlot("c", 62);
    var targets: NotificationTargets = .{};
    service.notesForNotification(61, &targets);
    try std.testing.expectEqual(@as(usize, 2), targets.count);
    try std.testing.expectEqualStrings("a", service.noteForNotification(61).?);

    service.clearNotification(61);
    service.notesForNotification(61, &targets);
    try std.testing.expectEqual(@as(usize, 0), targets.count);
    try std.testing.expect(service.noteForNotification(61) == null);
    try std.testing.expectEqual(@as(u32, 0), service.takeNotificationSlot("a"));
    try std.testing.expectEqual(@as(u32, 0), service.takeNotificationSlot("b"));
    try std.testing.expectEqual(@as(u32, 62), service.takeNotificationSlot("c"));

    service.clearNotification(0);
    try std.testing.expectEqual(@as(u32, 62), service.takeNotificationSlot("c"));
}

test "service returns owned ids and preserves quarantine across compaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp_arena.deinit();
    const alloc = tmp_arena.allocator();
    var path_buf: [4096]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const path = path_buf[0..path_len];

    var service: Service = .{};
    defer {
        if (service.held) |*held| held.release();
        if (service.store_state) |*st| st.close();
        service.arena.deinit();
    }
    service.store_state = try store.Store.open(alloc, service.io(), path);
    service.held = try service.store_state.?.lock();
    service.available = true;
    service.core = .{ .revision = 1, .saved_revision = 1 };

    const first = try service.createNote(.yellow, "eDP-1", "first");
    defer a.free(first);
    try std.testing.expect(service.noteExists(first));
    try std.testing.expectEqualStrings(first, service.core.doc.notes[0].id);

    const second = (try service.duplicateNote(first)) orelse return error.TestUnexpectedResult;
    defer a.free(second);
    try std.testing.expect(service.noteExists(second));
    try std.testing.expect(model.find(service.core.doc, second) != null);
    try std.testing.expectEqualStrings(second, service.core.doc.notes[1].id);

    const quarantine = "notes.corrupt-12345.json";
    service.core.quarantined = try service.arena.allocator().dupe(u8, quarantine);
    try service.setReminder(second, nowSeconds() + 3600);
    try std.testing.expectEqualStrings(quarantine, service.core.quarantined.?);
    const index = model.find(service.core.doc, second).?;
    try std.testing.expect(service.core.doc.notes[index].reminder != null);

    const result = try service.reminderAction(.dismiss, second);
    try std.testing.expect(result.doc == null);
    try std.testing.expectEqualStrings(quarantine, service.core.quarantined.?);
    const after = model.find(service.core.doc, second).?;
    try std.testing.expect(service.core.doc.notes[after].reminder == null);
}
