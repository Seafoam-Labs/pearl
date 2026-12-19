//! Shared pure field editing. Both hosts retain candidates through their client.
const std = @import("std");
const m = @import("aqueous_model.zig");
pub fn empty(a: std.mem.Allocator, snapshot: m.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .protocol = @as(u32, 1), .expected_generation = m.str(m.get(snapshot, "generation")), .changes = [_]struct {}{}, .raw_files = struct {}{} }, .{ .whitespace = .indent_2 });
}
fn lastMatching(changes: *std.json.Array, id: []const u8) !?usize {
    var result: ?usize = null;
    for (changes.items, 0..) |change, index| {
        if (!std.mem.eql(u8, m.str(m.get(change, "id")), id)) continue;
        if (change != .object) return error.InvalidRequest;
        result = index;
    }
    return result;
}

fn removeOtherMatches(changes: *std.json.Array, id: []const u8, keep: usize) void {
    // The retained operation is already the last match, so removing earlier
    // entries cannot invalidate its position before it has been processed.
    var index = changes.items.len;
    while (index > 0) {
        index -= 1;
        if (index == keep) continue;
        if (std.mem.eql(u8, m.str(m.get(changes.items[index], "id")), id)) _ = changes.orderedRemove(index);
    }
}

pub fn field(a: std.mem.Allocator, snapshot: m.Value, current: ?[]const u8, id: []const u8, value: m.Value) ![]u8 {
    var v = try m.parse(a, current orelse try empty(a, snapshot), m.max_request);
    const spec = m.field(snapshot, id) orelse return error.UnknownField;
    try m.checkRawOverlap(m.get(v, "raw_files"), spec, false);
    if (v != .object) return error.InvalidRequest;
    var changes = m.get(v, "changes");
    if (changes != .array) return error.InvalidRequest;
    if (try lastMatching(&changes.array, id)) |index| {
        var change = &changes.array.items[index];
        _ = change.object.swapRemove("operation");
        try change.object.put(a, "value", value);
        if (m.isRemovable(spec)) try change.object.put(a, "operation", .{ .string = "set" });
        removeOtherMatches(&changes.array, id, index);
    } else {
        var change: m.Value = .{ .object = .empty };
        try change.object.put(a, "id", .{ .string = id });
        if (m.isRemovable(spec)) try change.object.put(a, "operation", .{ .string = "set" });
        try change.object.put(a, "value", value);
        try changes.array.append(change);
    }
    try v.object.put(a, "changes", changes);
    return std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 });
}
pub fn unset(a: std.mem.Allocator, snapshot: m.Value, current: ?[]const u8, id: []const u8) ![]u8 {
    var v = try m.parse(a, current orelse try empty(a, snapshot), m.max_request);
    const spec = m.field(snapshot, id) orelse return error.UnknownField;
    if (!m.isRemovable(spec)) return error.NotRemovable;
    try m.checkRawOverlap(m.get(v, "raw_files"), spec, true);
    if (v != .object) return error.InvalidRequest;
    var changes = m.get(v, "changes");
    if (changes != .array) return error.InvalidRequest;
    if (try lastMatching(&changes.array, id)) |index| {
        var replacement: m.Value = .{ .object = .empty };
        try replacement.object.put(a, "id", .{ .string = id });
        try replacement.object.put(a, "operation", .{ .string = "unset" });
        changes.array.items[index] = replacement;
        removeOtherMatches(&changes.array, id, index);
    } else {
        var change: m.Value = .{ .object = .empty };
        try change.object.put(a, "id", .{ .string = id });
        try change.object.put(a, "operation", .{ .string = "unset" });
        try changes.array.append(change);
    }
    try v.object.put(a, "changes", changes);
    return std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 });
}
test "field edits preserve unrelated data and reject raw overlap without mutating the source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try m.parse(a, "{\"generation\":\"abc\",\"fields\":[{\"id\":\"gap\",\"file\":\"layout\"}]}", 1024);
    const first = try field(a, snapshot, null, "gap", .{ .integer = 2 });
    const second = try field(a, snapshot, first, "gap", .{ .integer = 3 });
    try std.testing.expectEqual(@as(i64, 2), m.get(m.list(m.get(try m.parse(a, first, 1024), "changes"))[0], "value").integer);
    try std.testing.expectEqual(@as(i64, 3), m.get(m.list(m.get(try m.parse(a, second, 1024), "changes"))[0], "value").integer);
    const ordinary = m.list(m.get(try m.parse(a, second, 1024), "changes"))[0];
    try std.testing.expect(ordinary.object.get("operation") == null);
    const raw = "{\"changes\":[],\"raw_files\":{\"layout\":\"unmodified text\"}}";
    try std.testing.expectError(error.ConflictingEdits, field(a, snapshot, raw, "gap", .{ .integer = 4 }));
    try std.testing.expectError(error.UnknownField, field(a, snapshot, first, "unknown", .null));
    try std.testing.expectError(error.InvalidRequest, field(a, snapshot, "{\"changes\":{}}", "gap", .null));
}
fn testNumber(v: m.Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}
test "removable set unset set replaces operations and preserves numeric drafts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "input.mouse.rotation_angle";
    const snapshot = try m.parse(a, "{\"generation\":\"abc\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true}]}", 1024);
    const set = try field(a, snapshot, null, id, .{ .float = 45.25 });
    var draft = try m.parse(a, set, 1024);
    var change = m.list(m.get(draft, "changes"))[0];
    try std.testing.expectEqualStrings("set", m.str(m.get(change, "operation")));
    try std.testing.expectEqual(@as(f64, 45.25), testNumber(m.get(change, "value")));

    const removed = try unset(a, snapshot, set, id);
    draft = try m.parse(a, removed, 1024);
    change = m.list(m.get(draft, "changes"))[0];
    try std.testing.expectEqual(@as(usize, 2), change.object.count());
    try std.testing.expect(change.object.get("value") == null);
    try std.testing.expectEqualStrings("unset", m.str(m.get(change, "operation")));

    const restored = try field(a, snapshot, removed, id, .{ .float = 0 });
    draft = try m.parse(a, restored, 1024);
    change = m.list(m.get(draft, "changes"))[0];
    try std.testing.expectEqualStrings("set", m.str(m.get(change, "operation")));
    try std.testing.expectEqual(@as(f64, 0), testNumber(m.get(change, "value")));

    // Range and type validation belong to the helper, not this draft editor.
    const invalid = try field(a, snapshot, restored, id, .{ .float = 360 });
    draft = try m.parse(a, invalid, 1024);
    change = m.list(m.get(draft, "changes"))[0];
    try std.testing.expectEqualStrings("set", m.str(m.get(change, "operation")));
    try std.testing.expectEqual(@as(f64, 360), testNumber(m.get(change, "value")));
}
test "field and unset coalesce duplicate operations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "input.mouse.rotation_angle";
    const snapshot = try m.parse(a, "{\"generation\":\"abc\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true},{\"id\":\"gap\",\"file\":\"layout\"}]}", 1024);
    const current = "{\"protocol\":1,\"expected_generation\":\"abc\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":10},{\"id\":\"gap\",\"value\":7},{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":20}]}";

    const removed = try unset(a, snapshot, current, id);
    var draft = try m.parse(a, removed, 1024);
    var changes = m.list(m.get(draft, "changes"));
    try std.testing.expectEqual(@as(usize, 2), changes.len);
    try std.testing.expectEqualStrings("gap", m.str(m.get(changes[0], "id")));
    try std.testing.expectEqualStrings(id, m.str(m.get(changes[1], "id")));
    try std.testing.expectEqualStrings("unset", m.str(m.get(changes[1], "operation")));

    const restored = try field(a, snapshot, removed, id, .{ .float = 30 });
    draft = try m.parse(a, restored, 1024);
    changes = m.list(m.get(draft, "changes"));
    try std.testing.expectEqual(@as(usize, 2), changes.len);
    try std.testing.expectEqualStrings("set", m.str(m.get(changes[1], "operation")));
    try std.testing.expectEqual(@as(f64, 30), testNumber(m.get(changes[1], "value")));

    const edited = try field(a, snapshot, current, id, .{ .float = 40 });
    draft = try m.parse(a, edited, 1024);
    changes = m.list(m.get(draft, "changes"));
    try std.testing.expectEqual(@as(usize, 2), changes.len);
    try std.testing.expectEqualStrings("gap", m.str(m.get(changes[0], "id")));
    try std.testing.expectEqualStrings("set", m.str(m.get(changes[1], "operation")));
    try std.testing.expectEqual(@as(f64, 40), testNumber(m.get(changes[1], "value")));
}

test "unset preserves unrelated changes raw files and collections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "input.mouse.rotation_angle";
    const snapshot = try m.parse(a, "{\"generation\":\"abc\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true}]}", 1024);
    const current = "{\"protocol\":1,\"expected_generation\":\"abc\",\"changes\":[{\"id\":\"gap\",\"value\":7},{\"id\":\"input.mouse.rotation_angle\",\"value\":12}],\"raw_files\":{\"outputs\":\"keep\"},\"window_rule_changes\":[{\"op\":\"update\",\"id\":\"rule\"}],\"collection_preconditions\":{\"rule\":\"token\"}}";
    const original = try m.parse(a, current, 1024);
    const result = try unset(a, snapshot, current, id);
    const draft = try m.parse(a, result, 1024);
    const changes = m.list(m.get(draft, "changes"));
    try std.testing.expectEqual(@as(usize, 2), changes.len);
    try std.testing.expect(m.equal(changes[0], m.list(m.get(original, "changes"))[0]));
    try std.testing.expectEqual(@as(usize, 2), changes[1].object.count());
    try std.testing.expect(changes[1].object.get("value") == null);
    try std.testing.expectEqualStrings("unset", m.str(m.get(changes[1], "operation")));
    try std.testing.expectEqualStrings("keep", m.str(m.get(m.get(draft, "raw_files"), "outputs")));
    try std.testing.expect(m.equal(m.get(draft, "window_rule_changes"), m.get(original, "window_rule_changes")));
    try std.testing.expect(m.equal(m.get(draft, "collection_preconditions"), m.get(original, "collection_preconditions")));
}
test "rotation set and unset use operation-specific raw overlap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try m.parse(a, "{\"generation\":\"abc\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true}]}", 1024);
    for ([_][]const u8{
        "{\"changes\":[],\"raw_files\":{\"wm\":\"raw\"}}",
        "{\"changes\":[],\"raw_files\":{\"layout\":\"raw\"}}",
        "{\"changes\":[],\"raw_files\":{\"input\":\"raw\"}}",
    }) |current| {
        try std.testing.expectError(error.ConflictingEdits, unset(a, snapshot, current, "input.mouse.rotation_angle"));
    }
    for ([_][]const u8{
        "{\"changes\":[],\"raw_files\":{\"wm\":\"raw\"}}",
        "{\"changes\":[],\"raw_files\":{\"layout\":\"raw\"}}",
    }) |current| {
        _ = try field(a, snapshot, current, "input.mouse.rotation_angle", .{ .float = 20 });
    }
    try std.testing.expectError(error.ConflictingEdits, field(a, snapshot, "{\"changes\":[],\"raw_files\":{\"input\":\"raw\"}}", "input.mouse.rotation_angle", .{ .float = 20 }));
}
