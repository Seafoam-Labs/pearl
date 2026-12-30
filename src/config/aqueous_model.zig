//! Helper JSON is the authority. Pearl never parses or serializes Aqueous TOML.
const std = @import("std");

/// Presentation categories may differ from the compositor's storage schema.
pub fn fieldCategory(metadata: Value) []const u8 {
    if (std.mem.startsWith(u8, str(get(metadata, "id")), "layout.border_")) return "appearance";
    return str(get(metadata, "category"));
}
pub const Value = std.json.Value;
pub const max_request = 4 * 1024 * 1024;
pub const max_response = 16 * 1024 * 1024;
pub const Reload = enum { applied, failed, unknown };
pub fn reloadReport(stderr: []const u8) Reload {
    const text = std.mem.trimEnd(u8, stderr, "\r\n");
    const start = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |n| n + 1 else 0;
    const line = text[start..];
    if (std.mem.eql(u8, line, "reload=applied")) return .applied;
    if (std.mem.eql(u8, line, "reload=failed")) return .failed;
    return .unknown;
}
test "missing or unconfirmed reload acknowledgement remains unknown" {
    try std.testing.expectEqual(Reload.applied, reloadReport("diagnostic\nreload=applied\n"));
    try std.testing.expectEqual(Reload.failed, reloadReport("reload=failed\n"));
    try std.testing.expectEqual(Reload.unknown, reloadReport("reload=accepted\n"));
    try std.testing.expectEqual(Reload.unknown, reloadReport(""));
}
pub fn parse(a: std.mem.Allocator, bytes: []const u8, limit: usize) !Value {
    if (bytes.len > limit or !std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidHelperJson;
    // Bound nesting before allocating the DOM, including raw editor requests.
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (bytes) |c| {
        if (quoted) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') quoted = false;
        } else switch (c) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > 32) return error.InvalidHelperJson;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidHelperJson;
                depth -= 1;
            },
            else => {},
        }
    }
    const value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    try strings(value);
    return value;
}
fn strings(v: Value) !void {
    switch (v) {
        .string => |s| if (std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidHelperJson,
        .array => |items| for (items.items) |item| try strings(item),
        .object => |items| {
            var it = items.iterator();
            while (it.next()) |e| {
                if (std.mem.indexOfScalar(u8, e.key_ptr.*, 0) != null) return error.InvalidHelperJson;
                try strings(e.value_ptr.*);
            }
        },
        else => {},
    }
}
pub fn get(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
pub fn str(v: Value) []const u8 {
    return if (v == .string) v.string else "";
}
pub fn list(v: Value) []const Value {
    return if (v == .array) v.array.items else &.{};
}
pub fn has(v: Value, capability: []const u8) bool {
    for (list(get(v, "capabilities"))) |c| if (std.mem.eql(u8, str(c), capability)) return true;
    return false;
}
pub fn check(v: Value) !void {
    if (get(v, "ok") != .bool or !get(v, "ok").bool) return error.HelperRejected;
    if (get(v, "protocol") != .integer or get(v, "protocol").integer != 1) return error.UnsupportedHelper;
}
pub fn snapshot(v: Value) !void {
    try check(v);
    const gen = str(get(v, "generation"));
    if (gen.len != 16 or get(v, "fields") != .array or get(v, "raw_files") != .object) return error.InvalidSnapshot;
    for (gen) |c| if (!std.ascii.isHex(c)) return error.InvalidSnapshot;
    if (list(get(v, "fields")).len > 4096) return error.InvalidSnapshot;
    for (list(get(v, "fields"))) |f| {
        for ([_][]const u8{ "id", "category", "label", "type", "file" }) |key| if (str(get(f, key)).len == 0) return error.InvalidSnapshot;
    }
}
pub fn field(v: Value, id: []const u8) ?Value {
    for (list(get(v, "fields"))) |f| if (std.mem.eql(u8, str(get(f, "id")), id)) return f;
    return null;
}
pub fn isUnset(change: Value) bool {
    return std.mem.eql(u8, str(get(change, "operation")), "unset");
}
/// An unset operation has no desired value, even if a stale value key remains.
pub fn desiredValue(change: Value) Value {
    return if (isUnset(change)) .null else get(change, "value");
}
pub fn isRemovable(spec: Value) bool {
    const removable = get(spec, "removable");
    return removable == .bool and removable.bool;
}
const input_source_names = [_][]const u8{ "wm", "layout", "input" };

/// Structured edits and raw replacement of the same source are conflicting.
/// Input unsets can remove inherited assignments from wm as well as input;
/// layout is included conservatively for backends that track it there too.
pub fn rawConflict(raw: Value, spec: Value, unset: bool) bool {
    const file = str(get(spec, "file"));
    if (unset and isRemovable(spec) and std.mem.eql(u8, file, "input")) {
        for (input_source_names) |name| {
            if (get(raw, name) != .null) return true;
        }
        return false;
    }
    return get(raw, file) != .null;
}
pub fn checkRawOverlap(raw: Value, spec: Value, unset: bool) !void {
    if (rawConflict(raw, spec, unset)) return error.ConflictingEdits;
}
pub fn equal(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => a.bool == b.bool,
        .integer => a.integer == b.integer,
        .float => a.float == b.float,
        .string => std.mem.eql(u8, a.string, b.string),
        .number_string => std.mem.eql(u8, a.number_string, b.number_string),
        .array => blk: {
            if (a.array.items.len != b.array.items.len) break :blk false;
            for (a.array.items, b.array.items) |x, y| if (!equal(x, y)) break :blk false;
            break :blk true;
        },
        .object => blk: {
            if (a.object.count() != b.object.count()) break :blk false;
            var it = a.object.iterator();
            while (it.next()) |e| if (!equal(e.value_ptr.*, b.object.get(e.key_ptr.*) orelse break :blk false)) break :blk false;
            break :blk true;
        },
    };
}
fn integerFloatEqual(integer: i64, float: f64) bool {
    if (!std.math.isFinite(float)) return false;
    const minimum: f64 = @floatFromInt(std.math.minInt(i64));
    const maximum_exclusive: f64 = 9223372036854775808.0;
    if (float < minimum or float >= maximum_exclusive) return false;
    const converted: i64 = @intFromFloat(float);
    return converted == integer and @as(f64, @floatFromInt(converted)) == float;
}

/// JSON integer and floating-point tags can represent the same configured
/// number after a snapshot round trip. Keep this exception scoped to removable
/// numeric fields; arbitrary-precision number_strings remain textual here.
fn fieldValueEqual(spec: Value, a: Value, b: Value) bool {
    if (equal(a, b)) return true;
    if (!isRemovable(spec)) return false;
    const kind = str(get(spec, "type"));
    if (!std.mem.eql(u8, kind, "integer") and !std.mem.eql(u8, kind, "double")) return false;
    return switch (a) {
        .integer => |integer| switch (b) {
            .float => |float| integerFloatEqual(integer, float),
            else => false,
        },
        .float => |float| switch (b) {
            .integer => |integer| integerFloatEqual(integer, float),
            else => false,
        },
        else => false,
    };
}

pub fn request(a: std.mem.Allocator, base: Value, bytes: []const u8, backups: []const u8) !Value {
    var v = try parse(a, bytes, max_request);
    if (v != .object) return error.InvalidRequest;
    if (!equal(get(v, "expected_generation"), get(base, "generation"))) return error.StaleDraft;
    if (!equal(get(v, "protocol"), .{ .integer = 1 })) return error.UnsupportedHelper;
    // Never let advanced edits redirect the backend's backup directory.
    const allowed = [_][]const u8{ "protocol", "expected_generation", "changes", "raw_files", "monitor_changes", "custom_keybind_changes", "window_rule_changes", "snap_zone_changes", "snap_layouts", "default_snap_layout", "normalize_stacking", "sync_cursor", "sync_typography", "create_user_override", "collection_preconditions", "display_declaration_changes" };
    var it = v.object.iterator();
    while (it.next()) |e| {
        var found = false;
        for (allowed) |key| if (std.mem.eql(u8, key, e.key_ptr.*)) {
            found = true;
            break;
        };
        if (!found) return error.UnknownRequestField;
    }
    const raw = get(v, "raw_files");
    if (raw != .null and raw != .object) return error.InvalidRawFiles;
    const changes = list(get(v, "changes"));
    for (changes, 0..) |change, index| {
        const id = str(get(change, "id"));
        const f = field(base, id) orelse return error.UnknownField;
        for (changes[0..index]) |previous| {
            if (std.mem.eql(u8, id, str(get(previous, "id")))) return error.DuplicateFieldChange;
        }
        try checkRawOverlap(raw, f, isUnset(change));
    }
    inline for (.{ .{ "monitor_changes", "outputs" }, .{ "custom_keybind_changes", "wm" }, .{ "window_rule_changes", "rules" }, .{ "snap_zone_changes", "layout" }, .{ "snap_layouts", "layout" } }) |pair| {
        if (get(v, pair[0]) != .null and list(get(v, pair[0])).len > 0 and get(raw, pair[1]) != .null) return error.ConflictingEdits;
    }
    try @import("aqueous_rule_editor.zig").checkMove(v);
    try @import("aqueous_display_mutations.zig").check(base, v);
    try v.object.put(a, "backup_dir", .{ .string = backups });
    return v;
}

/// Apply's user-session scope authorizes personal copies of system defaults.
/// Normalize at the backend boundary so old drafts work without inserting
/// housekeeping flags into the frontend's edit counts or shared-page review.
pub fn userRequest(a: std.mem.Allocator, base: Value, bytes: []const u8, backups: []const u8) !Value {
    var v = try request(a, base, bytes, backups);
    try v.object.put(a, "create_user_override", .{ .bool = true });
    return v;
}

test "user session requests authorize personal overrides without changing retained edits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"input.repeat_rate\",\"file\":\"input\"}]}", 4096);
    for ([_][]const u8{
        "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.repeat_rate\",\"value\":31}],\"raw_files\":{\"wm\":\"# retained edit\\n\"}}",
        "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"create_user_override\":false,\"window_rule_changes\":[]}",
    }) |bytes| {
        const original = try parse(a, bytes, 4096);
        const prepared = try userRequest(a, base, bytes, "/private/backups");
        try std.testing.expectEqual(Value{ .bool = true }, get(prepared, "create_user_override"));
        for ([_][]const u8{ "expected_generation", "changes", "raw_files", "window_rule_changes" }) |key|
            try std.testing.expect(equal(get(original, key), get(prepared, key)));
        try std.testing.expectEqualStrings("/private/backups", str(get(prepared, "backup_dir")));
    }
}
pub fn displayChanged(base: Value, candidate: Value) bool {
    if (!equal(get(base, "monitors"), get(candidate, "monitors"))) return true;
    for (list(get(base, "fields"))) |f| {
        if (!std.mem.eql(u8, str(get(f, "category")), "displays")) continue;
        const next = field(candidate, str(get(f, "id"))) orelse return true;
        if (!equal(get(f, "value"), get(next, "value"))) return true;
    }
    return false;
}
/// A conservative safety filter, not a TOML parser. The helper does not expose
/// every output/HDR/profile property. Raw output files, and legacy wm files
/// containing display sections, cannot be proven safe from its field snapshot.
pub fn rawDisplayRisk(base: Value, req: Value) bool {
    const raw = get(req, "raw_files");
    for ([_][]const u8{ "wm", "outputs" }) |key| {
        const proposed = get(raw, key);
        if (proposed == .null) continue;
        const original = get(get(base, "raw_files"), key);
        if (equal(proposed, original)) continue;
        if (std.mem.eql(u8, key, "outputs") or displaySections(str(original)) or displaySections(str(proposed))) return true;
    }
    return false;
}
fn displaySections(bytes: []const u8) bool {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] != '[') continue;
        var name: [7]u8 = undefined;
        var used: usize = 0;
        for (trimmed) |c| {
            if (std.mem.indexOfScalar(u8, "[ \t\"'", c) != null) continue;
            if (used == name.len) break;
            name[used] = std.ascii.toLower(c);
            used += 1;
        }
        if (std.mem.startsWith(u8, name[0..used], "output") or std.mem.startsWith(u8, name[0..used], "display")) return true;
    }
    return false;
}
test "raw display filter covers fields absent from helper projection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"raw_files\":{\"wm\":\"[actions]\\nterminal='foot'\",\"outputs\":\"[[output]]\\nname='DP-1'\"}}", 1024);
    try std.testing.expect(rawDisplayRisk(base, try parse(a, "{\"raw_files\":{\"outputs\":\"[[output]]\\nname='DP-1'\\nenabled=false\"}}", 1024)));
    try std.testing.expect(rawDisplayRisk(base, try parse(a, "{\"raw_files\":{\"wm\":\"[[ 'display' . profile ]]\\nname='unsafe'\"}}", 1024)));
    try std.testing.expect(!rawDisplayRisk(base, try parse(a, "{\"raw_files\":{\"wm\":\"[actions]\\nterminal='other'\"}}", 1024)));
}
/// Rebase independent edits, treating collections/raw files as indivisible units.
/// Never merge TOML text or reuse document-index IDs across changed collections.
pub fn rebase(a: std.mem.Allocator, base: Value, live: Value, bytes: []const u8) ![]u8 {
    var v = try request(a, base, bytes, "unused");
    _ = v.object.swapRemove("backup_dir");
    if (get(v, "display_declaration_changes") != .null and !equal(get(base, "generation"), get(live, "generation"))) return error.DisplayDraftRequiresFreshIdentities;
    for (list(get(v, "changes"))) |change| {
        const id = str(get(change, "id"));
        const old = field(base, id) orelse return error.UnknownField;
        const now = field(live, id) orelse return error.UnknownField;
        if (!fieldValueEqual(old, get(old, "value"), get(now, "value")) and
            !fieldValueEqual(old, desiredValue(change), get(now, "value"))) return error.MergeConflict;
        // A removable input set writes only input.toml; an unset also removes
        // inherited assignments from wm.toml and layout.toml. The projected
        // value can stay unchanged when another source hides an external edit,
        // so compare precisely the sources touched by this operation.
        if (isRemovable(old) and std.mem.eql(u8, str(get(old, "file")), "input")) {
            if (isUnset(change)) {
                for (input_source_names) |name| {
                    if (!equal(get(get(base, "raw_files"), name), get(get(live, "raw_files"), name))) return error.MergeConflict;
                }
            } else if (!equal(get(get(base, "raw_files"), "input"), get(get(live, "raw_files"), "input"))) {
                return error.MergeConflict;
            }
        }
    }
    if (get(v, "raw_files") == .object) {
        var it = get(v, "raw_files").object.iterator();
        while (it.next()) |e| {
            const old = get(get(base, "raw_files"), e.key_ptr.*);
            const now = get(get(live, "raw_files"), e.key_ptr.*);
            if (!equal(old, now) and !equal(e.value_ptr.*, now)) return error.MergeConflict;
        }
    }
    inline for (.{ .{ "monitor_changes", "monitors" }, .{ "snap_layouts", "snap_layouts" } }) |pair| {
        if (get(v, pair[0]) != .null and !equal(get(base, pair[1]), get(live, pair[1]))) return error.MergeConflict;
    }
    inline for (.{ .{ "custom_keybind_changes", "wm" }, .{ "window_rule_changes", "rules" }, .{ "snap_zone_changes", "layout" }, .{ "normalize_stacking", "layout" } }) |pair| {
        if (get(v, pair[0]) != .null and !equal(get(get(base, "raw_files"), pair[1]), get(get(live, "raw_files"), pair[1]))) return error.MergeConflict;
    }
    if (get(v, "collection_preconditions") != .null) try v.object.put(a, "collection_preconditions", get(live, "collection_preconditions"));
    try v.object.put(a, "expected_generation", get(live, "generation"));
    return std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 });
}
test "rebase merges independent fields, rejects overlap and preserves malformed drafts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"gap\",\"file\":\"layout\",\"value\":1}]}", 1024);
    const live = try parse(a, "{\"generation\":\"123456789abcdef1\",\"fields\":[{\"id\":\"gap\",\"file\":\"layout\",\"value\":1}]}", 1024);
    const draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"gap\",\"value\":2}]}";
    const merged = try parse(a, try rebase(a, base, live, draft), 1024);
    try std.testing.expectEqualStrings("123456789abcdef1", str(get(merged, "expected_generation")));
    const conflict = try parse(a, "{\"generation\":\"123456789abcdef2\",\"fields\":[{\"id\":\"gap\",\"file\":\"layout\",\"value\":3}]}", 1024);
    try std.testing.expectError(error.MergeConflict, rebase(a, base, conflict, draft));
}
test "requests retain generation and reject structured/raw overlap before helper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"gap\",\"file\":\"layout\"}]}", 1024);
    try std.testing.expectError(error.StaleDraft, request(a, base, "{\"protocol\":1,\"expected_generation\":\"other\"}", "/tmp"));
    try std.testing.expectError(error.ConflictingEdits, request(a, base, "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"gap\",\"value\":2}],\"raw_files\":{\"layout\":\"raw\"}}", "/tmp"));
    const v = try request(a, base, "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"gap\",\"value\":2}]}", "/tmp/backups");
    try std.testing.expectEqualStrings("123456789abcdef0", str(get(v, "expected_generation")));
}
test "display comparison sees raw-derived monitor changes and ignores unrelated fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try parse(a, "{\"monitors\":[{\"scale\":1}],\"fields\":[]}", 1024);
    const y = try parse(a, "{\"monitors\":[{\"scale\":2}],\"fields\":[]}", 1024);
    try std.testing.expect(displayChanged(x, y));
    try std.testing.expect(!displayChanged(x, x));
}
test "operation helpers and requests handle unset without trusting stale values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":10}]}", 1024);
    const stale = try parse(a, "{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\",\"value\":45}", 1024);
    try std.testing.expect(isUnset(stale));
    try std.testing.expect(desiredValue(stale) == .null);
    const set = try parse(a, "{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":0}", 1024);
    try std.testing.expect(!isUnset(set));
    try std.testing.expect(equal(desiredValue(set), .{ .integer = 0 }));

    const valid = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\"}]}";
    const prepared = try request(a, base, valid, "/tmp/backups");
    try std.testing.expectEqualStrings("123456789abcdef0", str(get(prepared, "expected_generation")));
    const invalid_number = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":360}]}";
    const preserved = try request(a, base, invalid_number, "/tmp/backups");
    try std.testing.expectEqual(@as(i64, 360), get(list(get(preserved, "changes"))[0], "value").integer);
    for ([_][]const u8{ "wm", "layout", "input" }) |name| {
        var req = try parse(a, valid, 1024);
        var raw: Value = .{ .object = .empty };
        try raw.object.put(a, name, .{ .string = "raw" });
        try req.object.put(a, "raw_files", raw);
        const bytes = try std.json.Stringify.valueAlloc(a, req, .{});
        try std.testing.expectError(error.ConflictingEdits, request(a, base, bytes, "/tmp"));
    }
}
test "rebase merges independent unset edits and rejects external value conflicts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":10},{\"id\":\"gap\",\"file\":\"layout\",\"value\":1}]}", 1024);
    const live = try parse(a, "{\"generation\":\"123456789abcdef1\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":10},{\"id\":\"gap\",\"file\":\"layout\",\"value\":2}]}", 1024);
    const draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\"}]}";
    const merged = try parse(a, try rebase(a, base, live, draft), 1024);
    try std.testing.expectEqualStrings("123456789abcdef1", str(get(merged, "expected_generation")));
    try std.testing.expect(isUnset(list(get(merged, "changes"))[0]));

    const conflict = try parse(a, "{\"generation\":\"123456789abcdef2\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":20},{\"id\":\"gap\",\"file\":\"layout\",\"value\":1}]}", 1024);
    try std.testing.expectError(error.MergeConflict, rebase(a, base, conflict, draft));
    const already_unset = try parse(a, "{\"generation\":\"123456789abcdef3\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":null},{\"id\":\"gap\",\"file\":\"layout\",\"value\":2}]}", 1024);
    _ = try rebase(a, base, already_unset, draft);
}
test "rebase treats stale value plus unset as null during conflict detection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":10}]}", 1024);
    const draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\",\"value\":45}]}";
    const external_set = try parse(a, "{\"generation\":\"123456789abcdef1\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":45}]}", 1024);
    try std.testing.expectError(error.MergeConflict, rebase(a, base, external_set, draft));
    const external_unset = try parse(a, "{\"generation\":\"123456789abcdef2\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"removable\":true,\"value\":null}]}", 1024);
    _ = try rebase(a, base, external_unset, draft);
}

test "rebase rejects hidden input source edits but merges independent changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var base = try parse(a,
        \\{"generation":"123456789abcdef0","fields":[{"id":"input.mouse.rotation_angle","file":"input","removable":true,"value":10},{"id":"gap","file":"layout","value":1}],"raw_files":{}}
    , 1024);
    var base_raw = get(base, "raw_files");
    for (input_source_names) |name| try base_raw.object.put(a, name, .{ .string = "rotation_angle = 10" });
    try base.object.put(a, "raw_files", base_raw);
    const encoded_base = try std.json.Stringify.valueAlloc(a, base, .{});
    const draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\"}]}";

    for (input_source_names) |name| {
        var live = try parse(a, encoded_base, 1024);
        try live.object.put(a, "generation", .{ .string = "123456789abcdef1" });
        var live_raw = get(live, "raw_files");
        var text: []const u8 = "rotation_angle = 10";
        if (std.mem.eql(u8, name, "input")) {
            text = "rotation_angle = 10 # external edit";
        } else {
            text = "rotation_angle = 20";
        }
        try live_raw.object.put(a, name, .{ .string = text });
        try live.object.put(a, "raw_files", live_raw);
        try std.testing.expectError(error.MergeConflict, rebase(a, base, live, draft));
    }

    var independent = try parse(a, encoded_base, 1024);
    try independent.object.put(a, "generation", .{ .string = "123456789abcdef2" });
    var gap = field(independent, "gap").?;
    try gap.object.put(a, "value", .{ .integer = 2 });
    _ = try rebase(a, base, independent, draft);
}

test "rebase uses exact numeric equality only for removable numeric fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const removable = try parse(a, "{\"id\":\"input.mouse.rotation_angle\",\"type\":\"double\",\"removable\":true}", 1024);
    try std.testing.expect(fieldValueEqual(removable, .{ .integer = 90 }, .{ .float = 90.0 }));
    try std.testing.expect(fieldValueEqual(removable, .{ .float = 0 }, .{ .integer = 0 }));
    try std.testing.expect(!fieldValueEqual(removable, .{ .integer = 9007199254740993 }, .{ .float = 9007199254740992.0 }));
    try std.testing.expect(!fieldValueEqual(removable, .{ .number_string = "9007199254740993" }, .{ .float = 9007199254740992.0 }));
    const ordinary = try parse(a, "{\"id\":\"gap\",\"type\":\"integer\"}", 1024);
    try std.testing.expect(!fieldValueEqual(ordinary, .{ .integer = 0 }, .{ .float = 0 }));

    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":0},{\"id\":\"gap\",\"file\":\"layout\",\"type\":\"integer\",\"value\":0}]}", 2048);
    const live = try parse(a, "{\"generation\":\"123456789abcdef1\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":0.0},{\"id\":\"gap\",\"file\":\"layout\",\"type\":\"integer\",\"value\":0.0}]}", 2048);
    const rotation_draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":90}]}";
    _ = try rebase(a, base, live, rotation_draft);
    const live_rotation = try parse(a, "{\"generation\":\"123456789abcdef2\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":90.0},{\"id\":\"gap\",\"file\":\"layout\",\"type\":\"integer\",\"value\":0}]}", 2048);
    _ = try rebase(a, base, live_rotation, rotation_draft);
    const gap_draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"gap\",\"value\":2}]}";
    try std.testing.expectError(error.MergeConflict, rebase(a, base, live, gap_draft));
}

test "requests reject duplicate field operations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "{\"generation\":\"123456789abcdef0\",\"fields\":[{\"id\":\"input.mouse.rotation_angle\",\"file\":\"input\",\"type\":\"double\",\"removable\":true,\"value\":10}]}", 1024);
    const duplicate = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":20},{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"unset\"}]}";
    try std.testing.expectError(error.DuplicateFieldChange, request(a, base, duplicate, "/tmp/backups"));
}

test "rotation set rebase checks only the input source it writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a,
        \\{"generation":"123456789abcdef0","fields":[{"id":"input.mouse.rotation_angle","file":"input","removable":true,"value":10}],"raw_files":{"wm":"rotation_angle = 10","layout":"rotation_angle = 10","input":"rotation_angle = 10"}}
    , 1024);
    const encoded_base = try std.json.Stringify.valueAlloc(a, base, .{});
    const set_draft = "{\"protocol\":1,\"expected_generation\":\"123456789abcdef0\",\"changes\":[{\"id\":\"input.mouse.rotation_angle\",\"operation\":\"set\",\"value\":20}]}";

    for (input_source_names) |name| {
        var live = try parse(a, encoded_base, 1024);
        try live.object.put(a, "generation", .{ .string = "123456789abcdef1" });
        var live_raw = get(live, "raw_files");
        try live_raw.object.put(a, name, .{ .string = "rotation_angle = 10 # external edit" });
        try live.object.put(a, "raw_files", live_raw);
        if (std.mem.eql(u8, name, "input")) {
            try std.testing.expectError(error.MergeConflict, rebase(a, base, live, set_draft));
        } else {
            _ = try rebase(a, base, live, set_draft);
        }
    }
}
