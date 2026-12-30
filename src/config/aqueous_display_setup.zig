//! Pure display presentation and source-bound editing. Aqueous resolves the candidate.
const std = @import("std");
const m = @import("aqueous_model.zig");
const mutations = @import("aqueous_display_mutations.zig");
const A = std.mem.Allocator;
pub fn num(v: m.Value, fallback: f64) f64 {
    return switch (v) {
        .integer => @floatFromInt(v.integer),
        .float => if (std.math.isFinite(v.float)) v.float else fallback,
        else => fallback,
    };
}
pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 1920,
    height: f64 = 1080,
    pub fn overlaps(s: Rect, t: Rect) bool {
        return @min(s.x + s.width, t.x + t.width) > @max(s.x, t.x) and @min(s.y + s.height, t.y + t.height) > @max(s.y, t.y);
    }
    /// Which edge of `t` does `s` abut: 0 left, 1 right, 2 above, 3 below, 4 custom.
    pub fn side(s: Rect, t: Rect) usize {
        if (@abs(s.x + s.width - t.x) < 1) return 0;
        if (@abs(s.x - t.x - t.width) < 1) return 1;
        if (@abs(s.y + s.height - t.y) < 1) return 2;
        if (@abs(s.y - t.y - t.height) < 1) return 3;
        return 4;
    }
    /// Edge alignment of `s` against `t` on the given side: 0 start, 1 center, 2 end.
    pub fn alignment(s: Rect, t: Rect, against: usize) ?usize {
        const start = if (against < 2) s.y else s.x;
        const end = start + (if (against < 2) s.height else s.width);
        const ref_start = if (against < 2) t.y else t.x;
        const ref_end = ref_start + (if (against < 2) t.height else t.width);
        if (@abs(start - ref_start) < 1) return 0;
        if (@abs(end - ref_end) < 1) return 2;
        if (@abs(start + end - ref_start - ref_end) < 2) return 1;
        return null;
    }
    pub fn place(s: *Rect, t: Rect, against: usize, align_idx: usize) void {
        const factor: f64 = switch (align_idx) {
            0 => 0,
            2 => 1,
            else => 0.5,
        };
        if (against < 2) {
            s.x = if (against == 0) t.x - s.width else t.x + t.width;
            s.y = @round(t.y + (t.height - s.height) * factor);
        } else {
            s.y = if (against == 2) t.y - s.height else t.y + t.height;
            s.x = @round(t.x + (t.width - s.width) * factor);
        }
    }
    pub fn snap(s: *Rect, t: Rect, threshold: f64) void {
        var dx = threshold;
        var dy = threshold;
        var x = s.x;
        var y = s.y;
        for ([_]f64{ t.x - s.width, t.x + t.width, t.x, t.x + t.width - s.width }) |v| if (@abs(s.x - v) < dx) {
            dx = @abs(s.x - v);
            x = v;
        };
        for ([_]f64{ t.y - s.height, t.y + t.height, t.y, t.y + t.height - s.height }) |v| if (@abs(s.y - v) < dy) {
            dy = @abs(s.y - v);
            y = v;
        };
        s.x = @round(x);
        s.y = @round(y);
    }
};
pub fn outputs(base: m.Value) []const m.Value {
    return m.list(m.get(m.get(base, "display_observation"), "outputs"));
}
pub fn virtualOutputsSupported(base: m.Value) bool {
    return m.equal(m.get(m.get(base, "display_observation"), @import("aqueous_virtual_output.zig").capability), .{ .bool = true });
}
pub fn isVirtual(output: m.Value) bool {
    return m.equal(m.get(output, "virtual"), .{ .bool = true });
}
pub fn connector(output: m.Value) []const u8 {
    return m.str(m.get(output, "connector"));
}
pub fn declarationName(d: m.Value) []const u8 {
    for (m.list(m.get(d, "entries"))) |e| {
        if (!std.mem.eql(u8, m.str(m.get(e, "key")), "name")) continue;
        const raw = std.mem.trim(u8, m.str(m.get(e, "raw")), " \t");
        if (raw.len >= 2 and (raw[0] == '\'' or raw[0] == '"') and raw[raw.len - 1] == raw[0]) return raw[1 .. raw.len - 1];
        return raw;
    }
    return "";
}
fn exactName(d: m.Value, name: []const u8) bool {
    return name.len > 0 and std.mem.eql(u8, declarationName(d), name);
}
pub fn activeParent(base: m.Value) m.Value {
    const profile = m.str(m.get(m.get(base, "display_observation"), "active_profile"));
    if (profile.len == 0) return .null;
    var result: m.Value = .null;
    for (m.list(m.get(base, "display_declarations"))) |d| {
        if (!std.mem.eql(u8, m.str(m.get(d, "kind")), "profile") or !std.mem.eql(u8, m.str(m.get(d, "source")), "outputs") or !exactName(d, profile)) continue;
        if (result != .null) return .null; // Ambiguous profile names require the advanced editor.
        result = d;
    }
    return result;
}
pub fn target(base: m.Value, output: m.Value) m.Value {
    var result: m.Value = .null;
    const parent = activeParent(base);
    for (m.list(m.get(base, "display_declarations"))) |d| {
        const kind = m.str(m.get(d, "kind"));
        const eligible = if (parent == .null) std.mem.eql(u8, kind, "output") else std.mem.eql(u8, kind, "member") and m.equal(m.get(d, "parent_id"), m.get(parent, "id"));
        if (eligible and std.mem.eql(u8, m.str(m.get(d, "source")), "outputs") and exactName(d, connector(output))) result = d;
    }
    return result;
}
/// A saved output declaration whose connector no longer exists, paired with the
/// live head that now carries that monitor. A port swap (DP-2 -> DP-1) renames the
/// connector but not the monitor, so name matching alone orphans the declaration
/// and the head looks unconfigured. Reported only when exactly one orphan and one
/// unmatched head exist and the head's monitor identity is unambiguous, so the
/// pairing is certain rather than a guess.
pub const RenamedDisplay = struct { declaration: m.Value, output: m.Value };
pub fn renamedDisplay(base: m.Value) ?RenamedDisplay {
    if (activeParent(base) != .null) return null; // profiles reconcile in the advanced editor
    const heads = outputs(base);
    var orphan: m.Value = .null;
    var orphans: usize = 0;
    for (m.list(m.get(base, "display_declarations"))) |d| {
        if (!std.mem.eql(u8, m.str(m.get(d, "kind")), "output") or !std.mem.eql(u8, m.str(m.get(d, "source")), "outputs")) continue;
        const name = declarationName(d);
        if (name.len == 0) continue;
        var live = false;
        for (heads) |h| if (std.mem.eql(u8, connector(h), name)) {
            live = true;
            break;
        };
        if (!live) {
            orphan = d;
            orphans += 1;
        }
    }
    if (orphans != 1) return null;
    var found: m.Value = .null;
    var unmatched: usize = 0;
    for (heads) |h| {
        if (isVirtual(h)) continue;
        if (m.get(m.get(h, "monitor_identity"), "value") == .null) continue;
        if (target(base, h) != .null) continue;
        if (m.equal(m.get(m.get(h, "monitor_identity"), "ambiguous"), .{ .bool = true })) continue;
        found = h;
        unmatched += 1;
    }
    if (unmatched != 1) return null;
    return .{ .declaration = orphan, .output = found };
}
/// Reconcile a renamed connector by renaming its orphaned declaration to the live
/// connector, so the monitor's saved settings follow it across ports. Reuses the
/// declaration-update machinery and source-token guarding the normal editor uses.
pub fn stageReconcile(a: A, base: m.Value, bytes: []const u8) ![]u8 {
    const pair = renamedDisplay(base) orelse return error.NoDisplayToReconcile;
    var req = try m.request(a, base, bytes, "");
    _ = req.object.swapRemove("backup_dir");
    var batch = m.get(req, "display_declaration_changes");
    if (batch == .null) batch = try m.parse(a, "{\"version\":1,\"sources\":{},\"operations\":[]}", 1024);
    var ops = m.get(batch, "operations");
    var index: ?usize = null;
    for (ops.array.items, 0..) |op, i| if (m.equal(m.get(op, "id"), m.get(pair.declaration, "id"))) {
        index = i;
        break;
    };
    var op: m.Value = if (index) |i| ops.array.items[i] else try m.parse(a, "{\"source\":\"outputs\",\"op\":\"update\",\"set\":{},\"unset\":[]}", 1024);
    if (index == null) try op.object.put(a, "id", m.get(pair.declaration, "id"));
    var set = m.get(op, "set");
    if (set == .null) set = .{ .object = .empty };
    try set.object.put(a, "name", .{ .string = connector(pair.output) });
    try op.object.put(a, "set", set);
    if (index) |i| ops.array.items[i] = op else try ops.array.append(op);
    var tokens: m.Value = .{ .object = .empty };
    for (ops.array.items) |o| {
        const src = m.str(m.get(o, "source"));
        try tokens.object.put(a, src, m.get(m.get(base, "display_source_ids"), src));
    }
    try batch.object.put(a, "sources", tokens);
    try batch.object.put(a, "operations", ops);
    try req.object.put(a, "display_declaration_changes", batch);
    try mutations.check(base, req);
    return std.json.Stringify.valueAlloc(a, req, .{ .whitespace = .indent_2 });
}
pub fn reference(a: A, output: m.Value) ![]const u8 {
    return std.fmt.allocPrint(a, "pearl{X}", .{std.hash.Wyhash.hash(0, connector(output))});
}
fn matches(base: m.Value, op: m.Value, d: m.Value, output: m.Value) bool {
    if (d != .null and m.equal(m.get(op, "id"), m.get(d, "id"))) return true;
    return std.mem.eql(u8, m.str(m.get(op, "source")), "outputs") and m.equal(m.get(op, "parent"), m.get(activeParent(base), "id")) and std.mem.eql(u8, m.str(m.get(op, "op")), "add") and std.mem.eql(u8, m.str(m.get(m.get(op, "set"), "name")), connector(output));
}
pub fn value(base: m.Value, draft: m.Value, output: m.Value, key: []const u8) m.Value {
    const actual = m.get(output, "actual");
    var v = m.get(m.get(m.get(output, "configured"), key), "value");
    if (v == .null) v = m.get(actual, key);
    if (std.mem.eql(u8, key, "primary")) {
        const configured = m.get(m.get(output, "configured"), "primary");
        v = m.get(output, "primary");
        const declarations = m.get(configured, "matching_declarations");
        if (declarations == .array) {
            v = .{ .bool = false };
            for (declarations.array.items) |spec| {
                if (m.get(spec, "primary") == .bool) v = m.get(spec, "primary");
            }
        }
        if (v == .null) v = .{ .bool = false };
    }
    const d = target(base, output);
    for (m.list(m.get(m.get(draft, "display_declaration_changes"), "operations"))) |op| {
        if (!matches(base, op, d, output)) continue;
        if (m.get(m.get(op, "set"), key) != .null) v = m.get(m.get(op, "set"), key);
        if (std.mem.eql(u8, key, "x") or std.mem.eql(u8, key, "y")) {
            const pos = m.list(m.get(m.get(op, "set"), "position"));
            if (pos.len == 2) v = pos[if (std.mem.eql(u8, key, "x")) @as(usize, 0) else 1];
        }
        for (m.list(m.get(op, "unset"))) |k| if (std.mem.eql(u8, m.str(k), key)) {
            v = .null;
        };
    }
    return v;
}
pub fn geometry(base: m.Value, draft: m.Value, output: m.Value) Rect {
    return dimensions(value(base, draft, output, "mode"), num(value(base, draft, output, "scale"), 1), m.str(value(base, draft, output, "transform")), num(value(base, draft, output, "x"), 0), num(value(base, draft, output, "y"), 0));
}
pub fn resolvedGeometry(resolved: m.Value) Rect {
    return dimensions(m.get(resolved, "mode"), num(m.get(resolved, "scale"), 1), m.str(m.get(resolved, "transform")), num(m.get(resolved, "x"), 0), num(m.get(resolved, "y"), 0));
}
fn dimensions(mode: m.Value, scale_value: f64, transform: []const u8, x: f64, y: f64) Rect {
    var width = num(m.get(mode, "width"), 1920);
    var height = num(m.get(mode, "height"), 1080);
    if (mode == .string) {
        var parts = std.mem.tokenizeAny(u8, mode.string, "x@");
        width = std.fmt.parseFloat(f64, parts.next() orelse "1920") catch 1920;
        height = std.fmt.parseFloat(f64, parts.next() orelse "1080") catch 1080;
    }
    const scale = std.math.clamp(scale_value, 0.5, 3);
    if (!std.math.isFinite(width) or width <= 0 or width > 100000) width = 1920;
    if (!std.math.isFinite(height) or height <= 0 or height > 100000) height = 1080;
    if (std.mem.endsWith(u8, transform, "90") or std.mem.endsWith(u8, transform, "270")) std.mem.swap(f64, &width, &height);
    // The compositor works in whole logical pixels (wlr_output_effective_resolution
    // truncates width/scale). Model the same integers so abutting displays never
    // appear to overlap by a fraction of a pixel after positions are rounded.
    return .{ .x = x, .y = y, .width = @max(1, @trunc(width / scale)), .height = @max(1, @trunc(height / scale)) };
}
pub fn modeText(a: A, mode: m.Value) ![]const u8 {
    if (mode == .string) return mode.string;
    const hz = num(m.get(mode, "refresh_mhz"), 0) / 1000;
    if (hz <= 0) return std.fmt.allocPrint(a, "{d:.0}x{d:.0}", .{ num(m.get(mode, "width"), 1920), num(m.get(mode, "height"), 1080) });
    return std.fmt.allocPrint(a, "{d:.0}x{d:.0}@{d:.3}", .{ num(m.get(mode, "width"), 1920), num(m.get(mode, "height"), 1080), hz });
}
fn refreshHz(mode: []const u8) f64 {
    const at = std.mem.indexOfScalar(u8, mode, '@') orelse return 0;
    return std.fmt.parseFloat(f64, mode[at + 1 ..]) catch 0;
}
fn higherRefresh(_: void, lhs: []const u8, rhs: []const u8) bool {
    return refreshHz(lhs) > refreshHz(rhs);
}
pub fn sortedRefreshRates(rates: [][]const u8, current: []const u8) struct { []const []const u8, u32 } {
    std.mem.sort([]const u8, rates, {}, higherRefresh);
    for (rates, 0..) |rate, i| {
        if (std.mem.eql(u8, rate, current)) return .{ rates, @intCast(i) };
    }
    unreachable; // The current mode is always included.
}
pub fn stage(a: A, base: m.Value, bytes: []const u8, output: m.Value, key: []const u8, v: m.Value) ![]u8 {
    return stageField(a, base, bytes, output, key, v, false);
}
fn stageField(a: A, base: m.Value, bytes: []const u8, output: m.Value, key: []const u8, v: m.Value, explicit: bool) ![]u8 {
    if (connector(output).len == 0) return error.DisplayUnavailable;
    var req = try m.request(a, base, bytes, "");
    _ = req.object.swapRemove("backup_dir");
    const d = target(base, output);
    const profile = m.get(m.get(base, "display_observation"), "active_profile");
    if (m.str(profile).len > 0 and activeParent(base) == .null) return error.ActiveDisplayProfileNeedsAdvancedEditor;
    var batch = m.get(req, "display_declaration_changes");
    if (batch == .null) batch = try m.parse(a, "{\"version\":1,\"sources\":{},\"operations\":[]}", 1024);
    var ops = m.get(batch, "operations");
    var index: ?usize = null;
    for (ops.array.items, 0..) |op, i| if (matches(base, op, d, output)) {
        if (index != null) return error.AmbiguousDisplayDraft;
        index = i;
    };
    var op: m.Value = if (index) |i| ops.array.items[i] else try m.parse(a, "{\"source\":\"outputs\",\"set\":{},\"unset\":[]}", 1024);
    if (index == null) {
        try op.object.put(a, "op", .{ .string = if (d == .null) "add" else "update" });
        if (d == .null) {
            try op.object.put(a, "kind", .{ .string = "output" });
            try op.object.put(a, "parent", m.get(activeParent(base), "id"));
            try op.object.put(a, "ref", .{ .string = try reference(a, output) });
        } else try op.object.put(a, "id", m.get(d, "id"));
    } else if (!std.mem.eql(u8, m.str(m.get(op, "op")), "add") and !std.mem.eql(u8, m.str(m.get(op, "op")), "update")) return error.DisplayOperationAlreadyStaged;
    var set = m.get(op, "set");
    if (set == .null) set = .{ .object = .empty };
    var unset = m.get(op, "unset");
    if (unset == .null) unset = .{ .array = .init(a) };
    _ = set.object.swapRemove(key);
    var i = unset.array.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, m.str(unset.array.items[i]), key)) _ = unset.array.orderedRemove(i);
    }
    var baseline = value(base, .null, output, key);
    if (std.mem.eql(u8, key, "position")) {
        baseline = .{ .array = .init(a) };
        try baseline.array.append(.{ .integer = @intFromFloat(num(value(base, .null, output, "x"), 0)) });
        try baseline.array.append(.{ .integer = @intFromFloat(num(value(base, .null, output, "y"), 0)) });
    }
    if (std.mem.eql(u8, key, "mode")) baseline = .{ .string = try modeText(a, baseline) };
    const same = m.equal(v, baseline) or ((v == .float or v == .integer) and (baseline == .float or baseline == .integer) and num(v, 0) == num(baseline, 0));
    if (v == .null) {
        if (d != .null) try unset.array.append(.{ .string = key });
    } else if (explicit or !same) try set.object.put(a, key, v);
    if (d == .null) try set.object.put(a, "name", .{ .string = connector(output) });
    try op.object.put(a, "set", set);
    _ = op.object.swapRemove("unset");
    if (unset.array.items.len > 0) try op.object.put(a, "unset", unset);
    const empty = set.object.count() == @as(usize, if (d == .null) 1 else 0) and unset.array.items.len == 0;
    if (index) |n| {
        if (empty) _ = ops.array.orderedRemove(n) else ops.array.items[n] = op;
    } else if (!empty) try ops.array.append(op);
    if (ops.array.items.len == 0) {
        _ = req.object.swapRemove("display_declaration_changes");
    } else {
        var tokens: m.Value = .{ .object = .empty };
        for (ops.array.items) |o| {
            const src = m.str(m.get(o, "source"));
            try tokens.object.put(a, src, m.get(m.get(base, "display_source_ids"), src));
        }
        try batch.object.put(a, "sources", tokens);
        try batch.object.put(a, "operations", ops);
        try req.object.put(a, "display_declaration_changes", batch);
    }
    try mutations.check(base, req);
    return std.json.Stringify.valueAlloc(a, req, .{ .whitespace = .indent_2 });
}
/// Capture the displayed candidate, including outputs still placed automatically.
pub const ArrangementHead = struct { output: m.Value, rect: Rect, enabled: bool };

/// Publish all positions together. Exact-coordinate edits retain their origin;
/// graphical arrangements and primary changes anchor the primary at (0, 0).
pub fn stageArrangement(a: A, base: m.Value, bytes: []const u8, heads: []const ArrangementHead, anchor_primary: bool) ![]u8 {
    const draft = try m.parse(a, bytes, m.max_request);
    var anchor: ?Rect = null;
    for (heads) |head| {
        if (!head.enabled or m.str(value(base, draft, head.output, "mirror_of")).len != 0) continue;
        if (anchor == null) anchor = head.rect;
        if (m.equal(value(base, draft, head.output, "primary"), .{ .bool = true })) {
            anchor = head.rect;
            break;
        }
    }
    const origin = if (anchor_primary) anchor orelse Rect{} else Rect{};
    var next = try a.dupe(u8, bytes);
    errdefer a.free(next);
    for (heads) |head| {
        if (!head.enabled or m.str(value(base, draft, head.output, "mirror_of")).len != 0) continue;
        var position: m.Value = .{ .array = .init(a) };
        for ([_]f64{ @round(head.rect.x) - @round(origin.x), @round(head.rect.y) - @round(origin.y) }) |coordinate| {
            if (!std.math.isFinite(coordinate) or coordinate < -2147483648 or coordinate > 2147483647) return error.InvalidDisplayPosition;
            try position.array.append(.{ .integer = @intFromFloat(coordinate) });
        }
        // Even an unchanged automatic head must acquire an explicit position.
        const updated = try stageField(a, base, next, head.output, "position", position, true);
        a.free(next);
        next = updated;
    }
    return next;
}

/// Build the complete primary transfer before publishing any part of the draft.
pub fn stagePrimary(a: A, base: m.Value, bytes: []const u8, output: m.Value) ![]u8 {
    var next = try a.dupe(u8, bytes);
    errdefer a.free(next);
    for (outputs(base)) |other| {
        const updated = try stage(a, base, next, other, "primary", .{ .bool = std.mem.eql(u8, connector(other), connector(output)) });
        a.free(next);
        next = updated;
    }
    return next;
}
pub fn changeCount(draft: m.Value) usize {
    var count: usize = m.list(m.get(draft, "monitor_changes")).len;
    for (m.list(m.get(m.get(draft, "display_declaration_changes"), "operations"))) |op| {
        const set = m.get(op, "set");
        count += if (set == .object) set.object.count() else 0;
        if (std.mem.eql(u8, m.str(m.get(op, "op")), "add") and m.get(set, "name") != .null) count -= 1;
        count += m.list(m.get(op, "unset")).len;
        if (!std.mem.eql(u8, m.str(m.get(op, "op")), "add") and !std.mem.eql(u8, m.str(m.get(op, "op")), "update")) count += 1;
    }
    return count;
}
test "logical alignment and snapping support portrait and negative coordinates" {
    var r: Rect = .{ .width = 1080, .height = 1920 };
    const t: Rect = .{ .x = -2560, .width = 2560, .height = 1440 };
    r.place(t, 0, 2);
    try std.testing.expectEqual(@as(f64, -3640), r.x);
    try std.testing.expectEqual(@as(f64, -480), r.y);
    r.x += 5;
    r.snap(t, 10);
    try std.testing.expectEqual(@as(f64, -3640), r.x);
    try std.testing.expect(!r.overlaps(t));
    r.place(t, 3, 1);
    try std.testing.expectEqual(@as(f64, 1440), r.y);
    try std.testing.expectEqual(@as(f64, -1820), r.x);
}

/// Every non-display edit participates in the same Aqueous transaction.
pub fn otherChanges(draft: m.Value) usize {
    if (draft != .object) return 0;
    var count: usize = 0;
    var it = draft.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "protocol") or std.mem.eql(u8, e.key_ptr.*, "expected_generation") or std.mem.eql(u8, e.key_ptr.*, "display_declaration_changes") or std.mem.eql(u8, e.key_ptr.*, "monitor_changes")) continue;
        count += switch (e.value_ptr.*) {
            .array => e.value_ptr.array.items.len,
            .object => e.value_ptr.object.count(),
            .null => 0,
            .bool => @intFromBool(e.value_ptr.bool),
            else => 1,
        };
    }
    return count;
}
pub fn number(output: m.Value, fallback: usize) usize {
    return std.fmt.parseInt(usize, m.str(m.get(output, "instance")), 10) catch fallback;
}

test "refresh rates sort numerically and keep the selected mode" {
    var modes = [_][]const u8{ "3840x1600@99.970", "3840x1600@59.994", "3840x1600@143.999", "3840x1600@120.000" };
    const rates, const selected = sortedRefreshRates(&modes, modes[0]);
    try std.testing.expectEqualStrings("3840x1600@143.999", rates[0]);
    try std.testing.expectEqualStrings("3840x1600@120.000", rates[1]);
    try std.testing.expectEqualStrings("3840x1600@99.970", rates[2]);
    try std.testing.expectEqualStrings("3840x1600@59.994", rates[3]);
    try std.testing.expectEqual(@as(u32, 2), selected);
}

test "simple display edits coalesce and leave unrelated fields intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_declarations":[]}
    , 4096);
    const output = try m.parse(a,
        \\{"connector":"DP-1","actual":{"x":0,"y":0,"scale":1,"hdr":false,"mode":{"width":1920,"height":1080,"refresh_mhz":59940}},"configured":{}}
    , 4096);
    const empty = try @import("aqueous_draft.zig").empty(a, base);
    const first = try stage(a, base, empty, output, "hdr", .{ .bool = true });
    const second = try stage(a, base, first, output, "hdr_level", .{ .string = "auto" });
    var draft = try m.parse(a, second, m.max_request);
    try std.testing.expectEqual(@as(usize, 1), m.list(m.get(m.get(draft, "display_declaration_changes"), "operations")).len);
    try std.testing.expectEqual(@as(usize, 2), changeCount(draft));
    try std.testing.expect(m.equal(value(base, draft, output, "hdr"), .{ .bool = true }));
    try std.testing.expectEqualStrings("1920x1080@59.940", try modeText(a, value(base, draft, output, "mode")));
    const hdr600 = try stage(a, base, second, output, "hdr_level", .{ .string = "600" });
    draft = try m.parse(a, hdr600, m.max_request);
    try std.testing.expectEqualStrings("600", m.str(value(base, draft, output, "hdr_level")));
    const third = try stage(a, base, second, output, "hdr", .{ .bool = false });
    draft = try m.parse(a, third, m.max_request);
    try std.testing.expectEqual(@as(usize, 1), changeCount(draft));
    const fourth = try stage(a, base, third, output, "hdr_level", .null);
    draft = try m.parse(a, fourth, m.max_request);
    try std.testing.expectEqual(@as(usize, 0), changeCount(draft));
    try std.testing.expect(m.get(draft, "display_declaration_changes") == .null);
    const scale_back = try stage(a, base, empty, output, "scale", .{ .float = 1 });
    try std.testing.expectEqual(@as(usize, 0), changeCount(try m.parse(a, scale_back, m.max_request)));
}

test "a renamed connector reconciles to its orphaned declaration by identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_observation":{"active_profile":"","outputs":[{"connector":"DP-1","instance":"3","monitor_identity":{"value":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ambiguous":false},"actual":{},"configured":{}}]},"display_declarations":[{"id":"display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"output","source":"outputs","entries":[{"key":"name","raw":"'DP-2'"},{"key":"mode","raw":"'1920x1080@60'"}]}]}
    , 4096);
    const pair = renamedDisplay(base) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("DP-1", connector(pair.output));
    try std.testing.expectEqualStrings("DP-2", declarationName(pair.declaration));
    const empty = try @import("aqueous_draft.zig").empty(a, base);
    const bytes = try stageReconcile(a, base, empty);
    const draft = try m.parse(a, bytes, m.max_request);
    const ops = m.list(m.get(m.get(draft, "display_declaration_changes"), "operations"));
    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expectEqualStrings("update", m.str(m.get(ops[0], "op")));
    try std.testing.expectEqualStrings("display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", m.str(m.get(ops[0], "id")));
    try std.testing.expectEqualStrings("DP-1", m.str(m.get(m.get(ops[0], "set"), "name")));
    // Once the declaration names the live connector, there is nothing to reconcile.
    const matched = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_observation":{"active_profile":"","outputs":[{"connector":"DP-1","instance":"3","monitor_identity":{"value":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ambiguous":false},"actual":{},"configured":{}}]},"display_declarations":[{"id":"display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"output","source":"outputs","entries":[{"key":"name","raw":"'DP-1'"}]}]}
    , 4096);
    try std.testing.expect(renamedDisplay(matched) == null);
    try std.testing.expectError(error.NoDisplayToReconcile, stageReconcile(a, matched, try @import("aqueous_draft.zig").empty(a, matched)));
    // An ambiguous monitor identity must not guess a pairing.
    const ambiguous = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_observation":{"active_profile":"","outputs":[{"connector":"DP-1","instance":"3","monitor_identity":{"value":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ambiguous":true},"actual":{},"configured":{}}]},"display_declarations":[{"id":"display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"output","source":"outputs","entries":[{"key":"name","raw":"'DP-2'"}]}]}
    , 4096);
    try std.testing.expect(renamedDisplay(ambiguous) == null);
    // A virtual/headless head without a physical identity must never inherit an
    // orphaned physical declaration.
    const virtual = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_observation":{"active_profile":"","outputs":[{"connector":"HEADLESS-1","virtual":true,"instance":"4","monitor_identity":{"value":null,"ambiguous":false},"actual":{},"configured":{}}]},"display_declarations":[{"id":"display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"output","source":"outputs","entries":[{"key":"name","raw":"'DP-2'"}]}]}
    , 4096);
    try std.testing.expect(renamedDisplay(virtual) == null);
}

test "virtual capability and output marker are additive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a,
        \\{"display_observation":{"virtual_outputs_v1":true,"outputs":[{"connector":"HEADLESS-1","virtual":true},{"connector":"DP-1"}]}}
    , 4096);
    try std.testing.expect(virtualOutputsSupported(base));
    try std.testing.expect(isVirtual(outputs(base)[0]));
    try std.testing.expect(!isVirtual(outputs(base)[1]));
    const legacy = try m.parse(a, "{\"display_observation\":{\"outputs\":[{\"connector\":\"HEADLESS-1\"}]}}", 4096);
    try std.testing.expect(!virtualOutputsSupported(legacy));
    try std.testing.expect(!isVirtual(outputs(legacy)[0]));
}

/// Plain-language disclosure for the other sections in the shared draft.
pub fn sharedSummary(a: A, base: m.Value, draft: m.Value) ![]const u8 {
    var lines: std.ArrayList(u8) = .empty;
    for (m.list(m.get(draft, "changes"))) |change| {
        const field = m.field(base, m.str(m.get(change, "id"))) orelse continue;
        try lines.appendSlice(a, try std.fmt.allocPrint(a, "• {s}: {s}\n", .{ m.fieldCategory(field), m.str(m.get(field, "label")) }));
    }
    if (draft == .object) {
        var it = draft.object.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (std.mem.eql(u8, key, "protocol") or std.mem.eql(u8, key, "expected_generation") or std.mem.eql(u8, key, "changes") or std.mem.eql(u8, key, "display_declaration_changes") or std.mem.eql(u8, key, "monitor_changes")) continue;
            if (e.value_ptr.* == .null or (e.value_ptr.* == .object and e.value_ptr.object.count() == 0) or (e.value_ptr.* == .array and e.value_ptr.array.items.len == 0) or m.equal(e.value_ptr.*, .{ .bool = false })) continue;
            const label = if (std.mem.eql(u8, key, "raw_files")) "Advanced configuration files" else if (std.mem.eql(u8, key, "custom_keybind_changes")) "Shortcuts" else if (std.mem.eql(u8, key, "window_rule_changes")) "Window rules" else if (std.mem.startsWith(u8, key, "snap_") or std.mem.eql(u8, key, "default_snap_layout")) "Layouts" else "Aqueous preferences";
            try lines.appendSlice(a, try std.fmt.allocPrint(a, "• {s}\n", .{label}));
        }
    }
    return lines.toOwnedSlice(a);
}

test "HDR automatic reset preserves unrelated profile member edits and source binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_observation":{"active_profile":"desk"},"display_declarations":[{"id":"display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"profile","source":"outputs","entries":[{"key":"name","raw":"'desk'"}]},{"id":"display-v1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","parent_id":"display-v1:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"member","source":"outputs","entries":[{"key":"name","raw":"'DP-1'"},{"key":"hdr_level","raw":"'400'"},{"key":"sdr_white_level","raw":"200"}]}]}
    , 8192);
    const output = try m.parse(a,
        \\{"connector":"DP-1","actual":{"scale":1,"hdr":false,"auto_hdr":false,"hdr_level":400,"sdr_white_level":200},"configured":{"hdr_level":{"value":"400"},"sdr_white_level":{"value":200}}}
    , 4096);
    const d = target(base, output);
    try std.testing.expectEqualStrings("member", m.str(m.get(d, "kind")));
    var bytes = try @import("aqueous_draft.zig").empty(a, base);
    bytes = try stage(a, base, bytes, output, "scale", .{ .float = 1.25 });
    bytes = try stage(a, base, bytes, output, "hdr", .{ .bool = true });
    var draft = try m.parse(a, bytes, m.max_request);
    try std.testing.expectEqualStrings("400", m.str(value(base, draft, output, "hdr_level")));
    bytes = try stage(a, base, bytes, output, "hdr_level", .{ .string = "auto" });
    bytes = try stage(a, base, bytes, output, "sdr_white_level", .null);
    draft = try m.parse(a, bytes, m.max_request);
    const ops = m.list(m.get(m.get(draft, "display_declaration_changes"), "operations"));
    try std.testing.expectEqual(@as(usize, 1), ops.len);
    try std.testing.expect(m.equal(m.get(ops[0], "id"), m.get(d, "id")));
    const set = m.get(ops[0], "set");
    try std.testing.expectEqual(@as(f64, 1.25), num(m.get(set, "scale"), 0));
    try std.testing.expectEqualStrings("auto", m.str(m.get(set, "hdr_level")));
    try std.testing.expect(m.get(set, "auto_hdr") == .null);
    try std.testing.expect(m.get(set, "sdr_white_level") == .null);
    try std.testing.expectEqualStrings("sdr_white_level", m.str(m.list(m.get(ops[0], "unset"))[0]));
    // Exact connectors without a local declaration become narrowly matched members,
    // never edits to the shared profile itself.
    const another = try m.parse(a, "{\"connector\":\"DP-2\",\"actual\":{\"scale\":1}}", 1024);
    bytes = try stage(a, base, bytes, another, "scale", .{ .float = 1.5 });
    const both = m.list(m.get(m.get(try m.parse(a, bytes, m.max_request), "display_declaration_changes"), "operations"));
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try std.testing.expect(m.equal(m.get(both[1], "parent"), m.get(activeParent(base), "id")));
    const raw = "{\"protocol\":1,\"expected_generation\":\"1111111111111111\",\"raw_files\":{\"outputs\":\"# raw edit\"}}";
    try std.testing.expectError(error.ConflictingEdits, stage(a, base, raw, output, "hdr", .{ .bool = true }));
    const stale = "{\"protocol\":1,\"expected_generation\":\"2222222222222222\"}";
    try std.testing.expectError(error.StaleDraft, stage(a, base, stale, output, "hdr", .{ .bool = true }));
}

test "canonical geometry uses fractional scale and reflected portrait transforms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try m.parse(arena.allocator(), "{\"x\":-100,\"y\":50,\"mode\":{\"width\":2560,\"height\":1440},\"scale\":1.25,\"transform\":\"flipped-90\"}", 1024);
    const r = resolvedGeometry(v);
    try std.testing.expectEqual(@as(f64, -100), r.x);
    try std.testing.expectEqual(@as(f64, 1152), r.width);
    try std.testing.expectEqual(@as(f64, 2048), r.height);
}

test "fractional logical sizes truncate like the compositor so abutting heads never overlap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 2560x1440 at 75% is 3413.33... logical pixels; wlroots truncates to 3413.
    const v = try m.parse(arena.allocator(), "{\"x\":0,\"y\":0,\"mode\":{\"width\":2560,\"height\":1440},\"scale\":0.75}", 1024);
    const left = resolvedGeometry(v);
    try std.testing.expectEqual(@as(f64, 3413), left.width);
    try std.testing.expectEqual(@as(f64, 1920), left.height);
    var right = left;
    right.x = left.x + left.width;
    try std.testing.expect(!left.overlaps(right));
    try std.testing.expectEqual(@as(usize, 1), right.side(left));
    try std.testing.expectEqual(@as(?usize, 0), right.alignment(left, 1));
    // A rounded staged position must still abut, not overlap by a sub-pixel sliver.
    var arranged = left;
    arranged.x = @round(left.x + left.width);
    try std.testing.expect(!left.overlaps(arranged));
}

test "primary transfer clears competing declarations and preserves other display edits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_declarations":[],"display_observation":{"outputs":[{"connector":"DP-1","primary":true,"configured":{"primary":{"matching_declarations":[{"primary":true}]}}},{"connector":"DP-2","primary":false,"configured":{"primary":{"matching_declarations":[{"primary":true},{"primary":false}]}}}]}}
    , 4096);
    const heads = outputs(base);
    const empty = try @import("aqueous_draft.zig").empty(a, base);
    var bytes = try stage(a, base, empty, heads[1], "scale", .{ .float = 1.5 });
    bytes = try stagePrimary(a, base, bytes, heads[1]);
    var draft = try m.parse(a, bytes, m.max_request);
    try std.testing.expect(m.equal(value(base, draft, heads[0], "primary"), .{ .bool = false }));
    try std.testing.expect(m.equal(value(base, draft, heads[1], "primary"), .{ .bool = true }));
    try std.testing.expectEqual(@as(usize, 3), changeCount(draft));
    bytes = try stagePrimary(a, base, bytes, heads[0]);
    draft = try m.parse(a, bytes, m.max_request);
    try std.testing.expect(m.equal(value(base, draft, heads[0], "primary"), .{ .bool = true }));
    try std.testing.expect(m.equal(value(base, draft, heads[1], "primary"), .{ .bool = false }));
    try std.testing.expect(m.equal(value(base, draft, heads[1], "scale"), .{ .float = 1.5 }));
    try std.testing.expectEqual(@as(usize, 1), changeCount(draft));
}

test "arrangements pin unchanged automatic heads and anchor the primary, including negative origins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try m.parse(a,
        \\{"generation":"1111111111111111","capabilities":["display_declaration_mutations_v1"],"display_source_ids":{"outputs":"display-v1:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"display_declarations":[],"display_observation":{"outputs":[
        \\{"connector":"HDMI-A-1","primary":true,"actual":{"x":0,"y":0,"enabled":true,"scale":2,"mode":{"width":3840,"height":2160}},"configured":{}},
        \\{"connector":"DP-1","primary":false,"actual":{"x":1920,"y":0,"enabled":true,"scale":2,"mode":{"width":3840,"height":2160}},"configured":{}},
        \\{"connector":"DP-2","actual":{"enabled":false},"configured":{}},
        \\{"connector":"DP-3","actual":{"enabled":true,"mirror_of":"DP-1"},"configured":{}}
        \\]}}
    , 4096);
    const outs = outputs(base);
    var heads = [_]ArrangementHead{
        .{ .output = outs[0], .rect = geometry(base, .null, outs[0]), .enabled = true },
        .{ .output = outs[1], .rect = geometry(base, .null, outs[1]), .enabled = true },
        .{ .output = outs[2], .rect = .{}, .enabled = false },
        .{ .output = outs[3], .rect = .{}, .enabled = true },
    };
    const empty = try @import("aqueous_draft.zig").empty(a, base);
    const hdr = try stage(a, base, empty, outs[0], "hdr", .{ .bool = true });
    // Move the primary past its neighbour. The primary stays at zero and the
    // untouched automatic head receives an explicit negative position.
    heads[0].rect.x = 3840;
    var bytes = try stageArrangement(a, base, hdr, &heads, true);
    var draft = try m.parse(a, bytes, m.max_request);
    try std.testing.expectEqual(@as(f64, 0), num(value(base, draft, outs[0], "x"), -1));
    try std.testing.expectEqual(@as(f64, -1920), num(value(base, draft, outs[1], "x"), -1));
    try std.testing.expect(m.equal(value(base, draft, outs[0], "hdr"), .{ .bool = true }));
    var ops = m.list(m.get(m.get(draft, "display_declaration_changes"), "operations"));
    try std.testing.expectEqual(@as(usize, 2), ops.len);
    for (ops) |op| try std.testing.expectEqual(@as(usize, 2), m.list(m.get(m.get(op, "set"), "position")).len);
    // Repeated swaps retain explicit positions even when back at the baseline.
    heads[0].rect.x = 0;
    heads[1].rect.x = 1920;
    bytes = try stageArrangement(a, base, bytes, &heads, true);
    draft = try m.parse(a, bytes, m.max_request);
    ops = m.list(m.get(m.get(draft, "display_declaration_changes"), "operations"));
    try std.testing.expectEqual(@as(usize, 2), ops.len);
    for (ops) |op| try std.testing.expectEqual(@as(usize, 2), m.list(m.get(m.get(op, "set"), "position")).len);
    // Selecting the right-hand head as primary rebases both axes consistently.
    heads[1].rect.y = 120;
    bytes = try stagePrimary(a, base, bytes, outs[1]);
    bytes = try stageArrangement(a, base, bytes, &heads, true);
    draft = try m.parse(a, bytes, m.max_request);
    try std.testing.expectEqual(@as(f64, -1920), num(value(base, draft, outs[0], "x"), 1));
    try std.testing.expectEqual(@as(f64, -120), num(value(base, draft, outs[0], "y"), 1));
    try std.testing.expectEqual(@as(f64, 0), num(value(base, draft, outs[1], "x"), 1));
    try std.testing.expectEqual(@as(f64, 0), num(value(base, draft, outs[1], "y"), 1));
    // Exact coordinates preserve the caller's origin rather than normalizing.
    bytes = try stageArrangement(a, base, bytes, &heads, false);
    draft = try m.parse(a, bytes, m.max_request);
    try std.testing.expectEqual(@as(f64, 1920), num(value(base, draft, outs[1], "x"), 1));
    try std.testing.expectEqual(@as(f64, 120), num(value(base, draft, outs[1], "y"), 1));
}
