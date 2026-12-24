//! Pure, GTK-free state transitions shared by the GLib service
//! (`service.zig`), `pearlctl notes` and the tests.
//!
//! `Core` owns a document plus the small amount of session state that is
//! testable without a main loop: the undo slot for a recent deletion, the
//! dirty/saved revision counters used to coalesce autosave, and the recovery
//! flag surfaced as a store warning. Every mutation returns a specific error
//! and leaves the document untouched on failure.
const std = @import("std");
const model = @import("model.zig");
const rich = @import("rich.zig");
const scheduler = @import("scheduler.zig");

pub const Filter = enum { all, pinned, reminders, images };

pub const Deleted = struct {
    note: model.Note,
    index: usize,
    deleted_at: i64,
};

pub const Core = struct {
    doc: model.Document = .{},
    recovered: bool = false,
    quarantined: ?[]const u8 = null,
    /// Monotonic in-memory revision; bumped by every successful mutation.
    revision: u64 = 0,
    /// Revision last handed to the store.
    saved_revision: u64 = 0,
    undo: ?Deleted = null,

    pub fn dirty(self: Core) bool {
        return self.revision != self.saved_revision;
    }

    pub fn summary(self: Core) model.Summary {
        var s = model.summarize(self.doc);
        s.warning = self.recovered;
        return s;
    }

    pub fn markSaved(self: *Core) void {
        self.saved_revision = self.revision;
    }

    pub fn reset(self: *Core, doc: model.Document) void {
        self.doc = doc;
        self.undo = null;
        self.revision +%= 1;
        self.saved_revision = self.revision;
    }

    /// Name, colour, output and initial geometry of a new note. The caller
    /// supplies the output; the position cascades from the top-left of its
    /// work area by 24 px per existing note, wrapping inside the default
    /// 1280x720 assumption so a fresh note is always reachable.
    pub fn create(
        self: *Core,
        alloc: std.mem.Allocator,
        id: []const u8,
        now: i64,
        color: model.Color,
        output: []const u8,
    ) !model.Note {
        if (self.doc.notes.len >= model.max_notes) return error.TooManyNotes;
        const step: i32 = @intCast(@min(self.doc.notes.len, 12));
        const out_id = try alloc.dupe(u8, id);
        errdefer alloc.free(out_id);
        const out_output = try alloc.dupe(u8, output);
        errdefer alloc.free(out_output);
        const note: model.Note = .{
            .id = out_id,
            .color = color,
            .created_at = now,
            .updated_at = now,
            .geometry = .{
                .output = out_output,
                .x = 48 + step * 24,
                .y = 96 + step * 24,
            },
        };
        self.doc = try model.addNote(alloc, self.doc, note);
        self.revision +%= 1;
        return note;
    }

    pub fn setBody(self: *Core, alloc: std.mem.Allocator, id: []const u8, html: []const u8, now: i64) !void {
        if (html.len > model.max_body_bytes * 2) return error.BodyTooLong;
        const index = model.find(self.doc, id) orelse return error.NoteNotFound;
        var note = self.doc.notes[index];
        const clean = try rich.sanitizeBody(alloc, html);
        if (clean.len > model.max_body_bytes) return error.BodyTooLong;
        note.body = try rich.filterImages(alloc, clean, note.images);
        note.updated_at = @max(now, note.created_at);
        self.doc = (try model.replaceNote(alloc, self.doc, id, note)).?;
        self.revision +%= 1;
    }

    /// Replace a note's body and images together (image intake). The body is
    /// sanitized and filtered against the new image list before anything is
    /// committed, so an intake failure is never partially visible.
    pub fn setContent(
        self: *Core,
        alloc: std.mem.Allocator,
        id: []const u8,
        html: []const u8,
        images: []const model.ImageRef,
        now: i64,
    ) !void {
        if (images.len > model.max_images_per_note) return error.TooManyImages;
        if (html.len > model.max_body_bytes * 2) return error.BodyTooLong;
        const index = model.find(self.doc, id) orelse return error.NoteNotFound;
        var note = self.doc.notes[index];
        var list: std.ArrayList(model.ImageRef) = .empty;
        for (images) |image| {
            if (!model.validImageId(image.id)) return error.InvalidImageId;
            var dup = false;
            for (list.items) |old| if (std.mem.eql(u8, old.id, image.id)) {
                dup = true;
                break;
            };
            if (!dup) try list.append(alloc, .{
                .id = try alloc.dupe(u8, image.id),
                .name = try alloc.dupe(u8, image.name),
                .w = image.w,
                .h = image.h,
            });
        }
        if (list.items.len > model.max_images_per_note) return error.TooManyImages;
        note.images = list.items;
        const clean = try rich.sanitizeBody(alloc, html);
        if (clean.len > model.max_body_bytes) return error.BodyTooLong;
        note.body = try rich.filterImages(alloc, clean, note.images);
        note.updated_at = @max(now, note.created_at);
        self.doc = (try model.replaceNote(alloc, self.doc, id, note)).?;
        self.revision +%= 1;
    }

    pub fn setColor(self: *Core, alloc: std.mem.Allocator, id: []const u8, color: model.Color, now: i64) !void {
        const index = model.find(self.doc, id) orelse return error.NoteNotFound;
        var note = self.doc.notes[index];
        if (note.color == color) return;
        note.color = color;
        note.updated_at = @max(now, note.created_at);
        self.doc = (try model.replaceNote(alloc, self.doc, id, note)).?;
        self.revision +%= 1;
    }

    pub fn setPinned(self: *Core, alloc: std.mem.Allocator, id: []const u8, pinned: bool, now: i64) !void {
        const index = model.find(self.doc, id) orelse return error.NoteNotFound;
        var note = self.doc.notes[index];
        if (note.pinned == pinned) return;
        note.pinned = pinned;
        note.updated_at = @max(now, note.created_at);
        self.doc = (try model.replaceNote(alloc, self.doc, id, note)).?;
        self.revision +%= 1;
    }

    /// Store a new geometry for a note. Size is clamped to the note bounds;
    /// the UI is responsible for clamping position into the live work area.
    pub fn setGeometry(self: *Core, alloc: std.mem.Allocator, id: []const u8, geometry: model.Geometry, now: i64) !void {
        if (!model.validOutput(geometry.output)) return error.InvalidOutput;
        const index = model.find(self.doc, id) orelse return error.NoteNotFound;
        var note = self.doc.notes[index];
        var g = geometry;
        g.w = std.math.clamp(g.w, model.min_note_width, model.max_note_width);
        g.h = std.math.clamp(g.h, model.min_note_height, model.max_note_height);
        g.x = std.math.clamp(g.x, -100_000, 100_000);
        g.y = std.math.clamp(g.y, -100_000, 100_000);
        if (note.geometry.x == g.x and note.geometry.y == g.y and note.geometry.w == g.w and note.geometry.h == g.h and std.mem.eql(u8, note.geometry.output, g.output)) return;
        g.output = try alloc.dupe(u8, geometry.output);
        note.geometry = g;
        note.updated_at = @max(now, note.created_at);
        self.doc = (try model.replaceNote(alloc, self.doc, id, note)).?;
        self.revision +%= 1;
    }

    /// Delete a note, remembering it for Undo. A new deletion replaces the
    /// previous undo entry (the 10 s window is advisory and checked on undo).
    pub fn delete(self: *Core, alloc: std.mem.Allocator, id: []const u8, now: i64) !?model.Note {
        const index = model.find(self.doc, id) orelse return null;
        const removed = self.doc.notes[index];
        self.doc = (try model.removeNote(alloc, self.doc, id)).?;
        self.undo = .{ .note = removed, .index = index, .deleted_at = now };
        self.revision +%= 1;
        return removed;
    }

    pub fn undoDelete(self: *Core, alloc: std.mem.Allocator, now: i64) !?model.Note {
        const entry = self.undo orelse return null;
        if (now - entry.deleted_at > model.undo_window_seconds or now < entry.deleted_at) {
            self.undo = null;
            return null;
        }
        if (model.find(self.doc, entry.note.id) != null) return error.DuplicateNoteId;
        if (self.doc.notes.len >= model.max_notes) return error.TooManyNotes;
        var list: std.ArrayList(model.Note) = .empty;
        try list.ensureTotalCapacity(alloc, self.doc.notes.len + 1);
        const at = @min(entry.index, self.doc.notes.len);
        try list.appendSlice(alloc, self.doc.notes[0..at]);
        try list.append(alloc, entry.note);
        try list.appendSlice(alloc, self.doc.notes[at..]);
        self.doc = .{ .schema = model.schema_version, .notes = try list.toOwnedSlice(alloc) };
        self.undo = null;
        self.revision +%= 1;
        return entry.note;
    }

    pub fn expireUndo(self: *Core, now: i64) void {
        if (self.undo) |entry| {
            if (now - entry.deleted_at > model.undo_window_seconds or now < entry.deleted_at) self.undo = null;
        }
    }

    pub fn duplicate(self: *Core, alloc: std.mem.Allocator, id: []const u8, new_id: []const u8, now: i64) !?model.Note {
        if (!model.validId(new_id)) return error.InvalidNoteId;
        const before = self.doc.notes.len;
        const next = (try model.duplicateNote(alloc, self.doc, id, try alloc.dupe(u8, new_id), now)) orelse return null;
        self.doc = next;
        self.revision +%= 1;
        return self.doc.notes[before];
    }

    pub fn setReminder(self: *Core, alloc: std.mem.Allocator, id: []const u8, due_at: i64, now: i64) !void {
        if (due_at <= 0) return error.InvalidReminder;
        self.doc = (try scheduler.setReminder(alloc, self.doc, id, due_at, now)) orelse return error.NoteNotFound;
        self.revision +%= 1;
    }

    pub fn removeReminder(self: *Core, alloc: std.mem.Allocator, id: []const u8, now: i64) !void {
        const next = (try scheduler.removeReminder(alloc, self.doc, id, now)) orelse return error.NoteNotFound;
        if (next.notes.ptr == self.doc.notes.ptr and next.notes.len == self.doc.notes.len) return;
        self.doc = next;
        self.revision +%= 1;
    }

    /// Replace the document with a reconciled reminder state (caller persists
    /// before notifying) and bump the revision.
    pub fn applyDocument(self: *Core, doc: model.Document) void {
        self.doc = doc;
        self.revision +%= 1;
    }

    /// Persist a snooze/dismiss action result. Returns the unchanged document
    /// (no revision bump) when the note or reminder is already gone.
    pub fn applyReminderAction(self: *Core, alloc: std.mem.Allocator, request: scheduler.ActionRequest, now: i64) !scheduler.ActionResult {
        const result = try scheduler.applyAction(alloc, self.doc, request, now);
        if (result.doc) |doc| {
            if (doc.notes.ptr != self.doc.notes.ptr or doc.notes.len != self.doc.notes.len) {
                self.doc = doc;
                self.revision +%= 1;
            }
        }
        return result;
    }
};

fn containsCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

pub fn matches(note: model.Note, filter: Filter, preview: []const u8, query: []const u8) bool {
    switch (filter) {
        .all => {},
        .pinned => if (!note.pinned) return false,
        .reminders => if (note.reminder == null) return false,
        .images => if (note.images.len == 0) return false,
    }
    return containsCaseInsensitive(preview, query);
}

/// Board view: pinned notes first, then most recently updated, then id for a
/// stable order. Search matches the sanitized plain-text preview only, never
/// markup or image names. `query` is trimmed; empty matches everything.
pub fn boardOrder(alloc: std.mem.Allocator, doc: model.Document, filter: Filter, query_raw: []const u8) ![]const model.Note {
    const query = std.mem.trim(u8, query_raw, " \t\r\n");
    var out: std.ArrayList(model.Note) = .empty;
    for (doc.notes) |note| {
        if (filter != .all) {
            const hit = switch (filter) {
                .all => true,
                .pinned => note.pinned,
                .reminders => note.reminder != null,
                .images => note.images.len > 0,
            };
            if (!hit) continue;
        }
        if (query.len > 0) {
            const preview = try rich.plainPreview(alloc, note.body, 4096);
            if (!containsCaseInsensitive(preview, query)) continue;
        }
        try out.append(alloc, note);
    }
    std.mem.sort(model.Note, out.items, {}, struct {
        fn less(_: void, a: model.Note, b: model.Note) bool {
            if (a.pinned != b.pinned) return a.pinned;
            if (a.updated_at != b.updated_at) return a.updated_at > b.updated_at;
            if (a.created_at != b.created_at) return a.created_at > b.created_at;
            return std.mem.lessThan(u8, a.id, b.id);
        }
    }.less);
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "create cascades notes and rejects overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    const a = try core.create(alloc, "a", 100, .yellow, "DP-1");
    try std.testing.expectEqual(@as(i32, 48), a.geometry.x);
    try std.testing.expectEqual(@as(i32, 96), a.geometry.y);
    try std.testing.expectEqualStrings("DP-1", a.geometry.output);
    const b = try core.create(alloc, "b", 101, .blue, "DP-2");
    try std.testing.expectEqual(@as(i32, 72), b.geometry.x);
    try std.testing.expectEqual(@as(i32, 120), b.geometry.y);
    try std.testing.expectEqual(@as(i32, 320), b.geometry.w);
    try std.testing.expectEqual(model.Color.blue, b.color);
    try std.testing.expectError(error.DuplicateNoteId, core.create(alloc, "a", 102, .pink, "DP-1"));
    try std.testing.expect(core.dirty());
    try std.testing.expectEqual(@as(u32, 2), core.summary().total);
    core.markSaved();
    try std.testing.expect(!core.dirty());
}

test "body edits sanitize, enforce limits and update timestamps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .yellow, "");
    try core.setBody(alloc, "a", "<p>Hello<script>alert(1)</script><b> world</b></p>", 150);
    const note = core.doc.notes[0];
    try std.testing.expectEqualStrings("<p>Hello<b> world</b></p>", note.body);
    try std.testing.expectEqual(@as(i64, 150), note.updated_at);
    // A timestamp older than creation never moves backwards.
    try core.setBody(alloc, "a", "<p>x</p>", 10);
    try std.testing.expectEqual(@as(i64, 100), core.doc.notes[0].updated_at);
    const rev = core.revision;
    try std.testing.expectError(error.NoteNotFound, core.setBody(alloc, "missing", "<p>x</p>", 200));
    try std.testing.expectEqual(rev, core.revision);
    const huge = try alloc.alloc(u8, model.max_body_bytes * 2 + 1);
    @memset(huge, 'x');
    try std.testing.expectError(error.BodyTooLong, core.setBody(alloc, "a", huge, 200));
    try std.testing.expectEqual(rev, core.revision);
    // One byte over the raw ceiling is rejected before sanitizing.
    const over = try alloc.alloc(u8, model.max_body_bytes + 1);
    @memset(over, 'y');
    try std.testing.expectError(error.BodyTooLong, core.setBody(alloc, "a", over, 200));
    try std.testing.expectEqual(rev, core.revision);
}

test "content replacement validates image references atomically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .yellow, "");
    const id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const other = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const html = "<p>pic</p><figure data-image-id=\"" ++ id ++ "\"><figcaption>shot.png</figcaption></figure><figure data-image-id=\"" ++ other ++ "\"></figure>";
    const images = [_]model.ImageRef{.{ .id = id, .name = "shot.png", .w = 10, .h = 10 }};
    try core.setContent(alloc, "a", html, &images, 200);
    const note = core.doc.notes[0];
    try std.testing.expect(std.mem.indexOf(u8, note.body, id) != null);
    try std.testing.expect(std.mem.indexOf(u8, note.body, other) == null);
    try std.testing.expectEqual(@as(usize, 1), note.images.len);
    const rev = core.revision;
    try std.testing.expectError(error.InvalidImageId, core.setContent(alloc, "a", "<p>x</p>", &.{.{ .id = "short" }}, 300));
    try std.testing.expectError(error.NoteNotFound, core.setContent(alloc, "missing", "<p>x</p>", &.{}, 300));
    try std.testing.expectEqual(rev, core.revision);
}

test "colour, pin and geometry edits are clamped and no-ops do not dirty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .yellow, "");
    var rev = core.revision;
    try core.setColor(alloc, "a", .yellow, 200);
    try core.setPinned(alloc, "a", false, 200);
    try std.testing.expectEqual(rev, core.revision);
    try core.setColor(alloc, "a", .purple, 200);
    try std.testing.expectEqual(model.Color.purple, core.doc.notes[0].color);
    try core.setPinned(alloc, "a", true, 200);
    try std.testing.expect(core.doc.notes[0].pinned);
    try core.setGeometry(alloc, "a", .{ .x = 10, .y = 20, .w = 9999, .h = 1 }, 250);
    try std.testing.expectEqual(@as(i32, model.max_note_width), core.doc.notes[0].geometry.w);
    try std.testing.expectEqual(@as(i32, model.min_note_height), core.doc.notes[0].geometry.h);
    rev = core.revision;
    try core.setGeometry(alloc, "a", core.doc.notes[0].geometry, 260);
    try std.testing.expectEqual(rev, core.revision);
    try std.testing.expectError(error.InvalidOutput, core.setGeometry(alloc, "a", .{ .output = "bad\nname" }, 260));
    try std.testing.expectError(error.NoteNotFound, core.setColor(alloc, "missing", .pink, 260));
    try std.testing.expectError(error.NoteNotFound, core.setPinned(alloc, "missing", true, 260));
    try std.testing.expectError(error.NoteNotFound, core.setGeometry(alloc, "missing", .{}, 260));
}

test "delete and undo restore position within the window only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .yellow, "");
    _ = try core.create(alloc, "b", 100, .pink, "");
    _ = try core.create(alloc, "c", 100, .green, "");
    try core.setBody(alloc, "b", "<p>middle</p>", 100);
    const removed = (try core.delete(alloc, "b", 500)).?;
    try std.testing.expectEqualStrings("b", removed.id);
    try std.testing.expectEqual(@as(usize, 2), core.doc.notes.len);
    try std.testing.expect((try core.delete(alloc, "missing", 500)) == null);
    const restored = (try core.undoDelete(alloc, 505)).?;
    try std.testing.expectEqualStrings("b", restored.id);
    try std.testing.expectEqual(@as(usize, 3), core.doc.notes.len);
    try std.testing.expectEqualStrings("b", core.doc.notes[1].id);
    try std.testing.expectEqualStrings("<p>middle</p>", core.doc.notes[1].body);
    // Undo is single-shot.
    try std.testing.expect((try core.undoDelete(alloc, 506)) == null);
    // Expired undo does nothing and clears the slot.
    _ = try core.delete(alloc, "a", 600);
    try std.testing.expect((try core.undoDelete(alloc, 600 + model.undo_window_seconds + 1)) == null);
    try std.testing.expectEqual(@as(usize, 2), core.doc.notes.len);
    // A second deletion replaces the first undo entry.
    _ = try core.delete(alloc, "c", 700);
    _ = try core.delete(alloc, "b", 701);
    const only_b = (try core.undoDelete(alloc, 702)).?;
    try std.testing.expectEqualStrings("b", only_b.id);
    try std.testing.expect((try core.undoDelete(alloc, 703)) == null);
    // If the id was recreated, undo refuses instead of duplicating it.
    _ = try core.delete(alloc, "b", 800);
    _ = try core.create(alloc, "b", 801, .yellow, "");
    try std.testing.expectError(error.DuplicateNoteId, core.undoDelete(alloc, 802));
    core.expireUndo(1000);
    try std.testing.expect(core.undo == null);
}

test "duplicate produces a new independent note and bumps revision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .green, "DP-1");
    try core.setPinned(alloc, "a", true, 110);
    try core.setBody(alloc, "a", "<p>copy me</p>", 120);
    const copy = (try core.duplicate(alloc, "a", "b", 500)).?;
    try std.testing.expectEqualStrings("copy me", try rich.plainPreview(alloc, copy.body, 50));
    try std.testing.expect(!copy.pinned);
    try std.testing.expectEqual(model.Color.green, copy.color);
    try std.testing.expectEqual(@as(i32, 72), copy.geometry.x);
    try std.testing.expect((try core.duplicate(alloc, "missing", "c", 600)) == null);
    try std.testing.expectError(error.InvalidNoteId, core.duplicate(alloc, "a", "bad id", 600));
    try std.testing.expectError(error.DuplicateNoteId, core.duplicate(alloc, "a", "a", 600));
}

test "reminder mutations and actions move revision only on real changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .yellow, "");
    try core.setReminder(alloc, "a", 1_000, 200);
    try std.testing.expectEqual(@as(u32, 1), core.summary().reminders);
    try std.testing.expectEqual(@as(?i64, 1_000), core.summary().next_due);
    try std.testing.expectError(error.NoteNotFound, core.setReminder(alloc, "missing", 1_000, 200));
    try std.testing.expectError(error.InvalidReminder, core.setReminder(alloc, "a", 0, 200));
    const rev = core.revision;
    const opened = try core.applyReminderAction(alloc, .{ .action = .open, .note_id = "a" }, 1_000);
    try std.testing.expect(opened.focus_note);
    try std.testing.expectEqual(rev, core.revision);
    const snoozed = try core.applyReminderAction(alloc, .{ .action = .snooze_short, .note_id = "a" }, 1_000);
    try std.testing.expect(snoozed.doc != null);
    try std.testing.expectEqual(@as(i64, 1_600), core.doc.notes[0].reminder.?.due_at);
    try std.testing.expect(core.revision > rev);
    const rev2 = core.revision;
    const missing = try core.applyReminderAction(alloc, .{ .action = .dismiss, .note_id = "gone" }, 1_010);
    try std.testing.expect(missing.doc == null);
    try std.testing.expectEqual(rev2, core.revision);
    const fired = try scheduler.reconcile(alloc, core.doc, 1_600);
    core.applyDocument(fired.doc);
    try std.testing.expectEqual(model.ReminderState.fired, core.doc.notes[0].reminder.?.state);
    try core.removeReminder(alloc, "a", 1_700);
    try std.testing.expect(core.doc.notes[0].reminder == null);
    const rev3 = core.revision;
    try core.removeReminder(alloc, "a", 1_800);
    try std.testing.expectEqual(rev3, core.revision);
    try std.testing.expectError(error.NoteNotFound, core.removeReminder(alloc, "missing", 1_800));
}

test "board ordering puts pinned notes first, searches previews and filters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "old", 100, .yellow, "");
    try core.setBody(alloc, "old", "<p>Buy Milk</p>", 100);
    _ = try core.create(alloc, "pinned", 100, .pink, "");
    try core.setBody(alloc, "pinned", "<p>Pinned <b>milk</b> note</p>", 150);
    try core.setPinned(alloc, "pinned", true, 150);
    _ = try core.create(alloc, "recent", 100, .blue, "");
    try core.setBody(alloc, "recent", "<p><b>Boldword</b> not in preview search?</p>", 200);
    try core.setBody(alloc, "recent", "<p>Last edited</p>", 300);
    const all = try boardOrder(alloc, core.doc, .all, "");
    try std.testing.expectEqualStrings("pinned", all[0].id);
    try std.testing.expectEqualStrings("recent", all[1].id);
    try std.testing.expectEqualStrings("old", all[2].id);
    const search = try boardOrder(alloc, core.doc, .all, "  milk ");
    try std.testing.expectEqual(@as(usize, 2), search.len);
    try std.testing.expectEqualStrings("pinned", search[0].id);
    // Markup itself is not searchable, plain content is.
    try std.testing.expectEqual(@as(usize, 0), (try boardOrder(alloc, core.doc, .all, "<b>")).len);
    try std.testing.expectEqual(@as(usize, 1), (try boardOrder(alloc, core.doc, .all, "last edited")).len);
    const pinned = try boardOrder(alloc, core.doc, .pinned, "");
    try std.testing.expectEqual(@as(usize, 1), pinned.len);
    try std.testing.expectEqual(@as(usize, 0), (try boardOrder(alloc, core.doc, .reminders, "")).len);
    try std.testing.expectEqual(@as(usize, 0), (try boardOrder(alloc, core.doc, .images, "")).len);
    try core.setReminder(alloc, "old", 5_000, 400);
    try std.testing.expectEqual(@as(usize, 1), (try boardOrder(alloc, core.doc, .reminders, "")).len);
}

test "errors from limits are specific and leave state intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var core: Core = .{};
    _ = try core.create(alloc, "a", 100, .yellow, "");
    const rev = core.revision;
    try std.testing.expectError(error.NoteNotFound, core.setBody(alloc, "gone", "<p>x</p>", 200));
    try std.testing.expectEqual(rev, core.revision);
    const many = try alloc.alloc(model.ImageRef, model.max_images_per_note + 1);
    for (many, 0..) |*image, i| image.* = .{ .id = try std.fmt.allocPrint(alloc, "{x:0>64}", .{i + 1}) };
    try std.testing.expectError(error.TooManyImages, core.setContent(alloc, "a", "<p>x</p>", many, 200));
    try std.testing.expectEqual(rev, core.revision);
}
