//! Reminder due-time math, catch-up reconciliation, snooze/dismiss state
//! transitions and quick-pick due times. Pure: every function takes an explicit
//! "now" so tests drive a fake clock across clock jumps, suspend/resume, lock
//! and restart boundaries.
const std = @import("std");
const model = @import("model.zig");
const i18n = @import("i18n");

pub const snooze_short_seconds: i64 = 10 * 60;
pub const snooze_long_seconds: i64 = 60 * 60;
pub const catchup_window_seconds: i64 = model.catchup_window_seconds;

pub const EventKind = enum { due, missed };
pub const Event = struct {
    note_id: []const u8,
    due_at: i64,
    kind: EventKind,
};

pub const Reconcile = struct {
    doc: model.Document,
    events: []const Event,
    /// More than one reminder became due in this reconciliation. The service
    /// posts one coalesced notification unless the session is locked; the
    /// notification service applies DND and lock policy.
    coalesced: bool,
    pub fn dueCount(self: Reconcile) usize {
        var n: usize = 0;
        for (self.events) |event| if (event.kind == .due) {
            n += 1;
        };
        return n;
    }
    pub fn hasDue(self: Reconcile) bool {
        return self.dueCount() > 0;
    }
};

/// True when `reminder` is awaiting delivery and its due time has arrived.
pub fn isDue(reminder: model.Reminder, now: i64) bool {
    return reminder.pending() and reminder.due_at <= now;
}

/// Move every due pending reminder to `fired` (delivered now) or `missed`
/// (overdue by more than the 24-hour catch-up window). Each due time produces
/// at most one event because the state change is returned in the document the
/// caller persists before notifying. Callers pass the same `now` for every
/// catch-up trigger: startup, unlock, resume from suspend or the timer tick.
pub fn reconcile(alloc: std.mem.Allocator, doc: model.Document, now: i64) !Reconcile {
    var changed = false;
    var events: std.ArrayList(Event) = .empty;
    var due_count: usize = 0;
    // First pass decides whether anything changes without copying the notes.
    for (doc.notes) |note| {
        const reminder = note.reminder orelse continue;
        if (!isDue(reminder, now)) continue;
        changed = true;
        const overdue = now - reminder.due_at;
        const missed = overdue > catchup_window_seconds;
        if (!missed) due_count += 1;
        try events.append(alloc, .{
            .note_id = note.id,
            .due_at = reminder.due_at,
            .kind = if (missed) .missed else .due,
        });
    }
    if (!changed) return .{ .doc = doc, .events = &.{}, .coalesced = false };
    const notes = try alloc.dupe(model.Note, doc.notes);
    var event_index: usize = 0;
    for (notes) |*note| {
        const request = &(note.reminder orelse continue);
        if (!isDue(request.*, now)) continue;
        const event = events.items[event_index];
        event_index += 1;
        var reminder = request.*;
        reminder.state = if (event.kind == .missed) .missed else .fired;
        note.reminder = reminder;
    }
    const coalesced = due_count > 1;
    return .{
        .doc = .{ .schema = model.schema_version, .notes = notes },
        .events = try events.toOwnedSlice(alloc),
        .coalesced = coalesced,
    };
}

pub fn nextDue(doc: model.Document) ?i64 {
    var next: ?i64 = null;
    for (doc.notes) |note| {
        const reminder = note.reminder orelse continue;
        if (!reminder.pending()) continue;
        if (next == null or reminder.due_at < next.?) next = reminder.due_at;
    }
    return next;
}

/// Milliseconds until the next wake-up, zero when a reminder is already due,
/// or null when no reminder is pending. Clamped to a 32-bit GLib timeout.
pub fn nextWakeDelayMs(doc: model.Document, now: i64) ?u32 {
    const due = nextDue(doc) orelse return null;
    if (due <= now) return 0;
    const delta_seconds: i64 = due - now;
    const max_ms: i64 = std.math.maxInt(u32);
    if (delta_seconds > @divTrunc(max_ms, 1000)) return @intCast(max_ms);
    return @intCast(@max(1, delta_seconds * 1000));
}

fn replaceNote(alloc: std.mem.Allocator, doc: model.Document, id: []const u8, updated: model.Note) !?model.Document {
    const index = model.find(doc, id) orelse return null;
    const notes = try alloc.dupe(model.Note, doc.notes);
    notes[index] = updated;
    return .{ .schema = model.schema_version, .notes = notes };
}

/// Set or replace a note's reminder as an absolute Unix due time.
pub fn setReminder(alloc: std.mem.Allocator, doc: model.Document, id: []const u8, due_at: i64, now: i64) !?model.Document {
    const index = model.find(doc, id) orelse return null;
    var note = doc.notes[index];
    note.reminder = .{ .due_at = due_at, .state = .scheduled };
    note.updated_at = now;
    return try replaceNote(alloc, doc, id, note);
}

pub fn removeReminder(alloc: std.mem.Allocator, doc: model.Document, id: []const u8, now: i64) !?model.Document {
    const index = model.find(doc, id) orelse return null;
    var note = doc.notes[index];
    if (note.reminder == null) return doc;
    note.reminder = null;
    note.updated_at = now;
    return try replaceNote(alloc, doc, id, note);
}

/// Snooze reschedules the reminder relative to `now` and marks it `snoozed`.
/// The notification's replace id stays owned by the service; the state change
/// happens before the replacement notification is posted.
pub fn snooze(alloc: std.mem.Allocator, doc: model.Document, id: []const u8, now: i64, duration_seconds: i64) !?model.Document {
    if (duration_seconds <= 0 or duration_seconds > 366 * 24 * 60 * 60) return error.InvalidSnooze;
    const index = model.find(doc, id) orelse return null;
    var note = doc.notes[index];
    if (note.reminder == null) return null;
    const due_at = std.math.add(i64, now, duration_seconds) catch return error.InvalidSnooze;
    note.reminder = .{ .due_at = due_at, .state = .snoozed };
    note.updated_at = now;
    return try replaceNote(alloc, doc, id, note);
}

/// Dismiss clears the reminder. A dismissed reminder can never re-fire after a
/// restart or catch-up.
pub fn dismiss(alloc: std.mem.Allocator, doc: model.Document, id: []const u8, now: i64) !?model.Document {
    return removeReminder(alloc, doc, id, now);
}

pub const Quick = enum { later_today, tomorrow_morning, next_week };

/// Resolve a quick-pick relative to local wall time. `utc_offset_seconds` is
/// the local offset east of UTC (for example +3600 for CET); the result is an
/// absolute Unix timestamp.
pub fn quickDue(now: i64, quick: Quick, utc_offset_seconds: i64) i64 {
    const local = now + utc_offset_seconds;
    const day = @divFloor(local, 86_400) * 86_400;
    const result_local: i64 = switch (quick) {
        .later_today => blk: {
            const evening = day + 18 * 3600;
            break :blk if (evening > local) evening else local + 3 * 3600;
        },
        .tomorrow_morning => day + 86_400 + 9 * 3600,
        .next_week => day + 7 * 86_400 + 9 * 3600,
    };
    return result_local - utc_offset_seconds;
}

/// Short relative label for tooltips ("in 5 min", "due now"). Never includes
/// note text.
pub fn formatRelative(alloc: std.mem.Allocator, due_at: i64, now: i64) ![]const u8 {
    const delta = due_at - now;
    if (delta <= 0) return alloc.dupe(u8, i18n.tr("due now"));
    if (delta < 60) return alloc.dupe(u8, i18n.tr("in <1 min"));
    if (delta < 3600) return i18n.fmtAlloc(alloc, "in {d} min", .{@divTrunc(delta, 60)});
    if (delta < 86_400) return i18n.fmtAlloc(alloc, "in {d} h", .{@divTrunc(delta, 3600)});
    return i18n.fmtAlloc(alloc, "in {d} d", .{@divTrunc(delta, 86_400)});
}

pub const Action = enum { open, snooze_short, snooze_long, dismiss };
pub const ActionRequest = struct { action: Action, note_id: []const u8 };
pub const ActionResult = struct {
    doc: ?model.Document = null,
    duration_seconds: i64 = 0,
    /// True when the action only identifies the note (Open).
    focus_note: bool = false,
};

/// Apply a notification action to the current document. Unknown notes report
/// success without changing anything because the notification may outlive its
/// note.
pub fn applyAction(alloc: std.mem.Allocator, doc: model.Document, request: ActionRequest, now: i64) !ActionResult {
    switch (request.action) {
        .open => return .{ .focus_note = true },
        .snooze_short => return .{ .doc = try snooze(alloc, doc, request.note_id, now, snooze_short_seconds), .duration_seconds = snooze_short_seconds },
        .snooze_long => return .{ .doc = try snooze(alloc, doc, request.note_id, now, snooze_long_seconds), .duration_seconds = snooze_long_seconds },
        .dismiss => return .{ .doc = try dismiss(alloc, doc, request.note_id, now), .duration_seconds = 0 },
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn noteWithReminder(_: std.mem.Allocator, id: []const u8, due_at: i64, state: model.ReminderState) !model.Note {
    return .{
        .id = id,
        .body = "<p>test</p>",
        .created_at = 1,
        .updated_at = 2,
        .reminder = .{ .due_at = due_at, .state = state },
    };
}

test "a due reminder fires exactly once and stays fired across restarts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const doc = model.Document{ .notes = &.{try noteWithReminder(alloc, "a", 1_000, .scheduled)} };
    try std.testing.expectEqual(@as(?i64, 1_000), nextDue(doc));
    const before = try reconcile(alloc, doc, 999);
    try std.testing.expect(!before.hasDue());
    const first = try reconcile(alloc, doc, 1_000);
    try std.testing.expectEqual(@as(usize, 1), first.dueCount());
    try std.testing.expectEqual(EventKind.due, first.events[0].kind);
    try std.testing.expectEqualStrings("a", first.events[0].note_id);
    try std.testing.expectEqual(model.ReminderState.fired, first.doc.notes[0].reminder.?.state);
    try std.testing.expectEqual(@as(?i64, null), nextDue(first.doc));
    // Restart after firing: the persisted document never fires again.
    const again = try reconcile(alloc, first.doc, 10_000);
    try std.testing.expectEqual(@as(usize, 0), again.events.len);
    try std.testing.expect(again.doc.notes[0].reminder.?.state == .fired);
}

test "snooze reschedules relative to now and dismiss cancels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = model.Document{ .notes = &.{try noteWithReminder(alloc, "a", 1_000, .scheduled)} };
    const fired = (try reconcile(alloc, base, 1_000)).doc;
    // Snooze 10 minutes from the notification time.
    const snoozed = (try snooze(alloc, fired, "a", 1_005, snooze_short_seconds)).?;
    try std.testing.expectEqual(model.ReminderState.snoozed, snoozed.notes[0].reminder.?.state);
    try std.testing.expectEqual(@as(i64, 1_605), snoozed.notes[0].reminder.?.due_at);
    try std.testing.expect(!(try reconcile(alloc, snoozed, 1_604)).hasDue());
    const refired = try reconcile(alloc, snoozed, 1_605);
    try std.testing.expectEqual(@as(usize, 1), refired.dueCount());
    // Snooze again for an hour, then dismiss; it never fires.
    const snoozed2 = (try snooze(alloc, refired.doc, "a", 1_700, snooze_long_seconds)).?;
    try std.testing.expectEqual(@as(i64, 5_300), snoozed2.notes[0].reminder.?.due_at);
    const dismissed = (try dismiss(alloc, snoozed2, "a", 1_701)).?;
    try std.testing.expect(dismissed.notes[0].reminder == null);
    try std.testing.expect(!(try reconcile(alloc, dismissed, 100_000)).hasDue());
    try std.testing.expectError(error.InvalidSnooze, snooze(alloc, snoozed2, "a", 1_700, 0));
    try std.testing.expectError(error.InvalidSnooze, snooze(alloc, snoozed2, "a", 1_700, -5));
    try std.testing.expect((try snooze(alloc, snoozed2, "missing", 1_700, 60)) == null);
}

test "overdue reminders older than 24 hours are missed without a notification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const doc = model.Document{
        .notes = &.{
            try noteWithReminder(alloc, "old", 1_000, .scheduled),
            try noteWithReminder(alloc, "edge", 2_000, .snoozed),
        },
    };
    // At now = 2000 + 86400: "old" is overdue by > 24h, "edge" by exactly 24h.
    const now: i64 = 2_000 + catchup_window_seconds;
    const result = try reconcile(alloc, doc, now);
    try std.testing.expectEqual(@as(usize, 2), result.events.len);
    try std.testing.expectEqual(EventKind.missed, result.events[0].kind);
    try std.testing.expectEqual(EventKind.due, result.events[1].kind);
    try std.testing.expectEqual(@as(usize, 1), result.dueCount());
    try std.testing.expectEqual(model.ReminderState.missed, result.doc.notes[0].reminder.?.state);
    try std.testing.expectEqual(model.ReminderState.fired, result.doc.notes[1].reminder.?.state);
    try std.testing.expect(!result.coalesced);
    // Missed reminders stay visible on the board but never notify again.
    const next = try reconcile(alloc, result.doc, now + 100);
    try std.testing.expectEqual(@as(usize, 0), next.events.len);
}

test "catch-up coalesces multiple due reminders and ignores fired ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const doc = model.Document{
        .notes = &.{
            try noteWithReminder(alloc, "a", 1_000, .scheduled),
            try noteWithReminder(alloc, "b", 1_100, .snoozed),
            try noteWithReminder(alloc, "c", 1_200, .scheduled),
            try noteWithReminder(alloc, "d", 900, .fired),
            try noteWithReminder(alloc, "e", 5_000, .scheduled),
        },
    };
    const result = try reconcile(alloc, doc, 2_000);
    try std.testing.expect(result.coalesced);
    try std.testing.expectEqual(@as(usize, 3), result.events.len);
    try std.testing.expectEqual(@as(usize, 3), result.dueCount());
    try std.testing.expectEqual(model.ReminderState.fired, result.doc.notes[3].reminder.?.state);
    try std.testing.expectEqual(model.ReminderState.scheduled, result.doc.notes[4].reminder.?.state);
    try std.testing.expectEqual(@as(?i64, 5_000), nextDue(result.doc));
}

test "absolute due times survive clock jumps backwards and forwards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = model.Document{ .notes = &.{try noteWithReminder(alloc, "a", 10_000, .scheduled)} };
    // Clock jumps backwards: the reminder is simply not due yet.
    try std.testing.expect(!(try reconcile(alloc, base, 5_000)).hasDue());
    // Clock jumps forwards past the due time: it fires once.
    const fired = try reconcile(alloc, base, 20_000);
    try std.testing.expectEqual(@as(usize, 1), fired.dueCount());
    // Clock jumps backwards again; the fired record stays fired.
    try std.testing.expect(!(try reconcile(alloc, fired.doc, 1_000)).hasDue());
    // A later-run scheduled reminder is absolute, never shifted by the jump.
    const rescheduled = (try setReminder(alloc, fired.doc, "a", 30_000, 1_000)).?;
    try std.testing.expectEqual(@as(?i64, 30_000), nextDue(rescheduled));
    try std.testing.expect(!(try reconcile(alloc, rescheduled, 29_999)).hasDue());
    try std.testing.expect((try reconcile(alloc, rescheduled, 30_000)).hasDue());
}

test "wake delays bound timers and quick picks resolve local morning and evening" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const empty: model.Document = .{};
    try std.testing.expectEqual(@as(?u32, null), nextWakeDelayMs(empty, 0));
    const doc = model.Document{ .notes = &.{try noteWithReminder(alloc, "a", 1_000, .scheduled)} };
    try std.testing.expectEqual(@as(?u32, 0), nextWakeDelayMs(doc, 2_000));
    try std.testing.expectEqual(@as(?u32, 5_000), nextWakeDelayMs(doc, 995));
    const far = model.Document{ .notes = &.{try noteWithReminder(alloc, "a", 1_000_000_000, .scheduled)} };
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), nextWakeDelayMs(far, 0));
    // 2026-12-19 10:00 UTC at UTC+1 is 11:00 local. "Later today" -> 18:00 local.
    const now: i64 = 1_797_674_400; // 2026-12-19T10:00:00Z
    try std.testing.expectEqual(now + 7 * 3600, quickDue(now, .later_today, 3600));
    try std.testing.expectEqual(now + 22 * 3600, quickDue(now, .tomorrow_morning, 3600));
    try std.testing.expectEqual(now + 7 * 86_400 - 2 * 3600, quickDue(now, .next_week, 3600));
    // After 18:00 local, "Later today" falls back to three hours from now.
    const evening = now + 8 * 3600; // 19:00 local
    try std.testing.expectEqual(evening + 3 * 3600, quickDue(evening, .later_today, 3600));
    // Tooltip relative labels never include note text.
    try std.testing.expectEqualStrings("due now", try formatRelative(alloc, 100, 100));
    try std.testing.expectEqualStrings("in <1 min", try formatRelative(alloc, 130, 100));
    try std.testing.expectEqualStrings("in 5 min", try formatRelative(alloc, 400, 100));
    try std.testing.expectEqualStrings("in 2 h", try formatRelative(alloc, 7_300, 100));
    try std.testing.expectEqualStrings("in 3 d", try formatRelative(alloc, 3 * 86_400, 0));
}

test "notification actions open, snooze or dismiss and missing notes are harmless" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = model.Document{ .notes = &.{try noteWithReminder(alloc, "a", 1_000, .scheduled)} };
    const fired = (try reconcile(alloc, base, 1_000)).doc;
    const opened = try applyAction(alloc, fired, .{ .action = .open, .note_id = "a" }, 1_001);
    try std.testing.expect(opened.focus_note);
    try std.testing.expect(opened.doc == null);
    const short = try applyAction(alloc, fired, .{ .action = .snooze_short, .note_id = "a" }, 1_001);
    try std.testing.expectEqual(@as(i64, 1_601), short.doc.?.notes[0].reminder.?.due_at);
    try std.testing.expectEqual(@as(i64, 600), short.duration_seconds);
    const long = try applyAction(alloc, fired, .{ .action = .snooze_long, .note_id = "a" }, 1_001);
    try std.testing.expectEqual(@as(i64, 4_601), long.doc.?.notes[0].reminder.?.due_at);
    const dismissed = try applyAction(alloc, fired, .{ .action = .dismiss, .note_id = "a" }, 1_001);
    try std.testing.expect(dismissed.doc.?.notes[0].reminder == null);
    const missing = try applyAction(alloc, fired, .{ .action = .dismiss, .note_id = "gone" }, 1_001);
    try std.testing.expect(missing.doc == null);
    // Reminder edits update the note timestamp and leave other notes alone.
    const set = (try setReminder(alloc, base, "a", 5_000, 2_000)).?;
    try std.testing.expectEqual(@as(i64, 2_000), set.notes[0].updated_at);
    const removed = (try removeReminder(alloc, set, "a", 2_001)).?;
    try std.testing.expect(removed.notes[0].reminder == null);
}
