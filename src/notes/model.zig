//! Sticky Notes model: records, limits, colour palette, geometry clamping,
//! summaries and pure document mutations. No GTK or GLib imports so every rule
//! here runs in the ordinary pure test root.
const std = @import("std");
const i18n = @import("i18n");

pub const schema_version: u32 = 1;
pub const max_notes: usize = 2000;
pub const max_body_bytes: usize = 64 * 1024;
pub const max_images_per_note: usize = 8;
pub const max_image_bytes: usize = 10 * 1024 * 1024;
pub const max_image_dimension: u32 = 4096;
pub const max_store_image_bytes: u64 = 1024 * 1024 * 1024;
pub const catchup_window_seconds: i64 = 24 * 60 * 60;
pub const max_id_length: usize = 64;
pub const max_output_length: usize = 128;
pub const max_image_name: usize = 255;
pub const max_export_bytes: usize = 512 * 1024 * 1024;
pub const min_note_width: i32 = 250;
pub const max_note_width: i32 = 540;
pub const min_note_height: i32 = 196;
pub const max_note_height: i32 = 520;
pub const default_note_width: i32 = 320;
pub const default_note_height: i32 = 280;
pub const undo_window_seconds: i64 = 10;

pub const Color = enum {
    yellow,
    pink,
    green,
    blue,
    purple,
    peach,
    slate,

    pub fn parse(value: []const u8) Color {
        return std.meta.stringToEnum(Color, value) orelse .yellow;
    }

    pub fn label(self: Color) [:0]const u8 {
        return switch (self) {
            .yellow => "Sunflower",
            .pink => "Rose",
            .green => "Sage",
            .blue => "Sky",
            .purple => "Lilac",
            .peach => "Peach",
            .slate => "Slate",
        };
    }

    /// CSS custom-property token shared by the notes stylesheet.
    pub fn token(self: Color) [:0]const u8 {
        return switch (self) {
            .yellow => "yellow",
            .pink => "pink",
            .green => "green",
            .blue => "blue",
            .purple => "purple",
            .peach => "peach",
            .slate => "slate",
        };
    }
};

pub const colors = [_]Color{ .yellow, .pink, .green, .blue, .purple, .peach, .slate };

pub const ReminderState = enum { scheduled, fired, snoozed, missed };

pub const Reminder = struct {
    due_at: i64,
    state: ReminderState = .scheduled,

    pub fn pending(self: Reminder) bool {
        return self.state == .scheduled or self.state == .snoozed;
    }
};

pub const Geometry = struct {
    output: []const u8 = "",
    x: i32 = 48,
    y: i32 = 96,
    w: i32 = default_note_width,
    h: i32 = default_note_height,
};

pub const ImageRef = struct {
    id: []const u8,
    name: []const u8 = "",
    w: u32 = 0,
    h: u32 = 0,
};

pub const Note = struct {
    id: []const u8,
    color: Color = .yellow,
    pinned: bool = false,
    created_at: i64 = 0,
    updated_at: i64 = 0,
    geometry: Geometry = .{},
    reminder: ?Reminder = null,
    body: []const u8 = "",
    images: []const ImageRef = &.{},

    pub fn reminderPending(self: Note) bool {
        return if (self.reminder) |r| r.pending() else false;
    }
};

pub const Document = struct {
    schema: u32 = schema_version,
    notes: []const Note = &.{},
};

pub const Summary = struct {
    total: u32 = 0,
    pinned: u32 = 0,
    reminders: u32 = 0,
    next_due: ?i64 = null,
    warning: bool = false,
};

pub fn find(doc: Document, id: []const u8) ?usize {
    for (doc.notes, 0..) |note, i| if (std.mem.eql(u8, note.id, id)) return i;
    return null;
}

pub fn findNote(doc: *Document, id: []const u8) ?*Note {
    const notes = @constCast(doc.notes);
    for (notes) |*note| if (std.mem.eql(u8, note.id, id)) return note;
    return null;
}

pub fn summarize(doc: Document) Summary {
    var result: Summary = .{};
    result.total = @intCast(@min(doc.notes.len, std.math.maxInt(u32)));
    for (doc.notes) |note| {
        if (note.pinned) result.pinned += 1;
        if (note.reminder) |reminder| if (reminder.pending()) {
            result.reminders += 1;
            if (result.next_due == null or reminder.due_at < result.next_due.?) result.next_due = reminder.due_at;
        };
    }
    return result;
}

/// Time-sortable id: 12 hex digits of milliseconds since the epoch followed by
/// 8 hex digits of caller-supplied entropy. Never confusable with another id
/// unless both the clock and entropy repeat; the service mixes the clock with a
/// process counter and random bytes.
pub fn newId(alloc: std.mem.Allocator, now_ms: i64, nonce: u64) ![]const u8 {
    const millis: u64 = if (now_ms < 0) 0 else @intCast(now_ms);
    return std.fmt.allocPrint(alloc, "{x:0>12}{x:0>8}", .{ millis & 0xffff_ffff_ffff, nonce });
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_length) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

pub fn validImageId(id: []const u8) bool {
    if (id.len != 64) return false;
    for (id) |c| if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn validOutput(output: []const u8) bool {
    if (output.len > max_output_length) return false;
    for (output) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Clamp a note rectangle into a work area, preserving the size where possible.
pub fn clampGeometry(geometry: Geometry, area_w: i32, area_h: i32) Geometry {
    var result = geometry;
    const max_w = @max(1, area_w);
    const max_h = @max(1, area_h);
    result.w = std.math.clamp(geometry.w, @min(min_note_width, max_w), @min(max_note_width, max_w));
    result.h = std.math.clamp(geometry.h, @min(min_note_height, max_h), @min(max_note_height, max_h));
    result.x = std.math.clamp(geometry.x, 0, @max(0, area_w - result.w));
    result.y = std.math.clamp(geometry.y, 0, @max(0, area_h - result.h));
    return result;
}

pub fn previewFromBody(alloc: std.mem.Allocator, body: []const u8, limit: usize) []const u8 {
    return @import("rich.zig").plainPreview(alloc, body, limit) catch "";
}

fn replaceAt(alloc: std.mem.Allocator, doc: Document, index: usize, note: Note) !Document {
    const copy = try alloc.dupe(Note, doc.notes);
    copy[index] = note;
    return .{ .schema = doc.schema, .notes = copy };
}

pub fn addNote(alloc: std.mem.Allocator, doc: Document, note: Note) !Document {
    if (doc.notes.len >= max_notes) return error.TooManyNotes;
    if (!validId(note.id)) return error.InvalidNoteId;
    if (find(doc, note.id) != null) return error.DuplicateNoteId;
    if (note.body.len > max_body_bytes) return error.BodyTooLong;
    if (note.images.len > max_images_per_note) return error.TooManyImages;
    var list: std.ArrayList(Note) = .empty;
    try list.appendSlice(alloc, doc.notes);
    try list.append(alloc, note);
    return .{ .schema = doc.schema, .notes = try list.toOwnedSlice(alloc) };
}

pub fn removeNote(alloc: std.mem.Allocator, doc: Document, id: []const u8) !?Document {
    const index = find(doc, id) orelse return null;
    var list: std.ArrayList(Note) = .empty;
    for (doc.notes, 0..) |note, i| if (i != index) try list.append(alloc, note);
    return .{ .schema = doc.schema, .notes = try list.toOwnedSlice(alloc) };
}

/// Duplicate copies body, colour, size and images; drops pin and reminder and
/// offsets the new note by 24 device-independent pixels in each axis.
pub fn duplicateNote(alloc: std.mem.Allocator, doc: Document, id: []const u8, new_id: []const u8, now: i64) !?Document {
    const source = find(doc, id) orelse return null;
    var copy = doc.notes[source];
    copy.id = new_id;
    copy.pinned = false;
    copy.reminder = null;
    copy.created_at = now;
    copy.updated_at = now;
    copy.geometry = doc.notes[source].geometry;
    copy.geometry.x += 24;
    copy.geometry.y += 24;
    copy.geometry.w = std.math.clamp(copy.geometry.w, min_note_width, max_note_width);
    copy.geometry.h = std.math.clamp(copy.geometry.h, min_note_height, max_note_height);
    return try addNote(alloc, doc, copy);
}

pub fn replaceNote(alloc: std.mem.Allocator, doc: Document, id: []const u8, updated: Note) !?Document {
    const index = find(doc, id) orelse return null;
    if (updated.body.len > max_body_bytes) return error.BodyTooLong;
    if (updated.images.len > max_images_per_note) return error.TooManyImages;
    return try replaceAt(alloc, doc, index, updated);
}

pub fn relativeTime(alloc: std.mem.Allocator, then: i64, now: i64) ![]const u8 {
    const delta = now - then;
    if (delta < 60) return alloc.dupe(u8, i18n.tr("Just now"));
    if (delta < 3600) return i18n.fmtAlloc(alloc, "{d} min ago", .{@divTrunc(delta, 60)});
    if (delta < 86400) return i18n.fmtAlloc(alloc, "{d} h ago", .{@divTrunc(delta, 3600)});
    return i18n.fmtAlloc(alloc, "{d} d ago", .{@divTrunc(delta, 86400)});
}

/// Parse a colour name strictly (used only for validation/tests).
pub fn parseColor(value: []const u8) !Color {
    return std.meta.stringToEnum(Color, value) orelse error.UnknownColor;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "ids, colours and outputs are validated strictly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const id = try newId(alloc, 1_797_674_400_123, 0xab);
    try std.testing.expect(validId(id));
    try std.testing.expectEqualStrings("01a28dbe797b000000ab", id);
    try std.testing.expect(!validId(""));
    try std.testing.expect(!validId("../escape"));
    try std.testing.expect(!validId("has space"));
    try std.testing.expect(!validId(&@as([65]u8, @splat('a'))));
    try std.testing.expect(validImageId("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!validImageId("0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!validImageId("short"));
    try std.testing.expect(validOutput("DP-1"));
    try std.testing.expect(validOutput(""));
    try std.testing.expect(!validOutput("bad\noutput"));
    try std.testing.expectEqual(@as(usize, 7), colors.len);
    var seen = std.EnumSet(Color).empty;
    for (colors) |color| {
        try std.testing.expect(!seen.contains(color));
        seen.insert(color);
        try std.testing.expectEqual(color, try parseColor(@tagName(color)));
        try std.testing.expectEqual(color, Color.parse(@tagName(color)));
        try std.testing.expect(color.label().len > 0 and color.token().len > 0);
    }
    try std.testing.expectEqual(Color.yellow, Color.parse("not-a-colour"));
    try std.testing.expectError(error.UnknownColor, parseColor("chartreuse"));
}

test "summaries count pinned notes and pending reminders only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var doc: Document = .{};
    doc = try addNote(alloc, doc, .{ .id = "a", .pinned = true, .reminder = .{ .due_at = 500, .state = .scheduled } });
    doc = try addNote(alloc, doc, .{ .id = "b", .reminder = .{ .due_at = 300, .state = .snoozed } });
    doc = try addNote(alloc, doc, .{ .id = "c", .pinned = true, .reminder = .{ .due_at = 100, .state = .fired } });
    doc = try addNote(alloc, doc, .{ .id = "d" });
    const summary = summarize(doc);
    try std.testing.expectEqual(@as(u32, 4), summary.total);
    try std.testing.expectEqual(@as(u32, 2), summary.pinned);
    try std.testing.expectEqual(@as(u32, 2), summary.reminders);
    try std.testing.expectEqual(@as(?i64, 300), summary.next_due);
    try std.testing.expect(!summary.warning);
}

test "geometry clamps into small and normal work areas" {
    const normal = clampGeometry(.{ .x = 50, .y = 60, .w = 320, .h = 280 }, 1920, 1080);
    try std.testing.expectEqual(Geometry{ .x = 50, .y = 60, .w = 320, .h = 280 }, normal);
    // Oversized note shrinks to the work area.
    const small = clampGeometry(.{ .x = 900, .y = 700, .w = 500, .h = 500 }, 400, 300);
    try std.testing.expectEqual(@as(i32, 400), small.w);
    try std.testing.expectEqual(@as(i32, 300), small.h);
    try std.testing.expectEqual(@as(i32, 0), small.x);
    try std.testing.expectEqual(@as(i32, 0), small.y);
    // Off-screen coordinates from an unplugged monitor come back on screen.
    const recovered = clampGeometry(.{ .output = "HDMI-A-1", .x = 4000, .y = -500, .w = 600, .h = 100 }, 1280, 720);
    try std.testing.expectEqual(@as(i32, 540), recovered.w);
    try std.testing.expectEqual(@as(i32, 196), recovered.h);
    try std.testing.expectEqual(@as(i32, 740), recovered.x);
    try std.testing.expectEqual(@as(i32, 0), recovered.y);
    try std.testing.expectEqualStrings("HDMI-A-1", recovered.output);
    // Degenerate area never creates a negative size or position.
    const tiny = clampGeometry(.{ .x = 10, .y = 10, .w = 300, .h = 300 }, 1, 1);
    try std.testing.expectEqual(@as(i32, 1), tiny.w);
    try std.testing.expectEqual(@as(i32, 1), tiny.h);
    try std.testing.expectEqual(@as(i32, 0), tiny.x);
    try std.testing.expectEqual(@as(i32, 0), tiny.y);
}

test "add, duplicate, replace and remove preserve the rest of the document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var doc: Document = .{};
    doc = try addNote(alloc, doc, .{ .id = "one", .body = "<p>one</p>", .pinned = true, .color = .green, .geometry = .{ .x = 10, .y = 20, .w = 300, .h = 240 }, .reminder = .{ .due_at = 5, .state = .scheduled }, .images = &.{.{ .id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" }} });
    doc = try addNote(alloc, doc, .{ .id = "two", .body = "<p>two</p>" });
    try std.testing.expectError(error.DuplicateNoteId, addNote(alloc, doc, .{ .id = "one" }));
    try std.testing.expectError(error.InvalidNoteId, addNote(alloc, doc, .{ .id = "bad id" }));
    const dup = (try duplicateNote(alloc, doc, "one", "three", 1234)).?;
    try std.testing.expectEqual(@as(usize, 3), dup.notes.len);
    const copy = dup.notes[2];
    try std.testing.expectEqualStrings("three", copy.id);
    try std.testing.expectEqual(Color.green, copy.color);
    try std.testing.expectEqualStrings("<p>one</p>", copy.body);
    try std.testing.expect(!copy.pinned);
    try std.testing.expect(copy.reminder == null);
    try std.testing.expectEqual(@as(i32, 34), copy.geometry.x);
    try std.testing.expectEqual(@as(i32, 44), copy.geometry.y);
    try std.testing.expectEqual(@as(i64, 1234), copy.created_at);
    try std.testing.expectEqual(@as(usize, 1), copy.images.len);
    try std.testing.expect((try duplicateNote(alloc, doc, "missing", "x", 1)) == null);
    const replaced = (try replaceNote(alloc, doc, "two", .{ .id = "two", .body = "<p>updated</p>" })).?;
    try std.testing.expectEqualStrings("<p>updated</p>", replaced.notes[1].body);
    try std.testing.expectEqualStrings("<p>one</p>", replaced.notes[0].body);
    try std.testing.expect((try replaceNote(alloc, doc, "missing", .{ .id = "missing" })) == null);
    const removed = (try removeNote(alloc, doc, "one")).?;
    try std.testing.expectEqual(@as(usize, 1), removed.notes.len);
    try std.testing.expectEqualStrings("two", removed.notes[0].id);
    try std.testing.expect((try removeNote(alloc, doc, "missing")) == null);
}

test "previews, relative times and note limits behave" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("<p>a &lt; b</p>", try @import("rich.zig").plainDocument(alloc, "a < b"));
    try std.testing.expectEqualStrings("Hello world", previewFromBody(alloc, "<p><b>Hello</b> <script>x</script>world</p>", 80));
    try std.testing.expectEqualStrings("Just now", try relativeTime(alloc, 1000, 1030));
    try std.testing.expectEqualStrings("5 min ago", try relativeTime(alloc, 1000, 1300));
    try std.testing.expectEqualStrings("2 h ago", try relativeTime(alloc, 1000, 8200));
    try std.testing.expectEqualStrings("3 d ago", try relativeTime(alloc, 0, 3 * 86400 + 10));
    // The 2,000-note ceiling is a specific error, not a crash or partial add.
    var doc: Document = .{};
    const notes = try alloc.alloc(Note, max_notes);
    for (notes, 0..) |*note, i| note.* = .{ .id = try std.fmt.allocPrint(alloc, "n{d}", .{i}) };
    doc.notes = notes;
    try std.testing.expectError(error.TooManyNotes, addNote(alloc, doc, .{ .id = "overflow" }));
    // Body and image ceilings.
    try std.testing.expectError(error.BodyTooLong, addNote(alloc, .{}, .{ .id = "big", .body = try alloc.alloc(u8, max_body_bytes + 1) }));
    const many_images = try alloc.alloc(ImageRef, max_images_per_note + 1);
    for (many_images) |*image| image.* = .{ .id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" };
    try std.testing.expectError(error.TooManyImages, addNote(alloc, .{}, .{ .id = "img", .images = many_images }));
}
