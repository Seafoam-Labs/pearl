const std = @import("std");

/// The catalog data that affects Pearl's behavior. Strings are owned by the
/// catalog arena; this comparison view never owns or reorders the live entries.
/// Exec is excluded because activation re-reads DesktopAppInfo by desktop ID.
/// Icon file contents and mtimes are outside this catalog-content contract.
pub const Record = struct {
    id: []const u8,
    key: []const u8,
    action: ?[]const u8,
    name: []const u8,
    detail: []const u8,
    folded: []const u8,
    keywords: []const u8,
    hidden: bool,
    icon: ?[]const u8,
    icon_known: bool,
    startup_wm_class: ?[]const u8,
    source: ?[]const u8,
    user_local: bool,
};

pub const View = struct {
    entries: []const Record,
    truncated: bool = false,
};

pub const Decision = struct {
    publish: bool = false,
    notify: bool = false,
    unchanged: bool = false,
    scan_again: bool = false,
};

const Group = struct {
    entries: []const Record,
};

fn optionalOrder(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    if (a == null or b == null) {
        if (a == null and b == null) return .eq;
        return if (a == null) .lt else .gt;
    }
    return std.mem.order(u8, a.?, b.?);
}

fn valueOrder(a: anytype, b: @TypeOf(a)) std.math.Order {
    return switch (@TypeOf(a)) {
        []const u8 => std.mem.order(u8, a, b),
        ?[]const u8 => optionalOrder(a, b),
        bool => std.math.order(@intFromBool(a), @intFromBool(b)),
        else => @compileError("unsupported behavioral field type " ++ @typeName(@TypeOf(a))),
    };
}

fn recordOrder(a: Record, b: Record) std.math.Order {
    inline for (@typeInfo(Record).@"struct".field_names) |field| {
        const order = valueOrder(@field(a, field), @field(b, field));
        if (order != .eq) return order;
    }
    return .eq;
}

fn groupOrder(a: Group, b: Group) std.math.Order {
    const common = @min(a.entries.len, b.entries.len);
    for (a.entries[0..common], b.entries[0..common]) |left, right| {
        const order = recordOrder(left, right);
        if (order != .eq) return order;
    }
    return std.math.order(a.entries.len, b.entries.len);
}

fn groupLess(_: void, a: Group, b: Group) bool {
    return groupOrder(a, b) == .lt;
}

/// Each main entry and its following actions form one group. Keeping that
/// sequence intact makes top-level order irrelevant without hiding action
/// reordering. Orphaned actions remain ordered in their own group as well.
fn canonicalGroups(allocator: std.mem.Allocator, entries: []const Record) ![]Group {
    var groups: std.ArrayList(Group) = .empty;
    errdefer groups.deinit(allocator);
    var start: usize = 0;
    while (start < entries.len) {
        var end = start + 1;
        while (end < entries.len and entries[end].action != null) : (end += 1) {}
        try groups.append(allocator, .{ .entries = entries[start..end] });
        start = end;
    }
    return groups.toOwnedSlice(allocator);
}

pub fn equivalent(allocator: std.mem.Allocator, old: View, new: View) bool {
    if (old.truncated != new.truncated or old.entries.len != new.entries.len) return false;
    // An unknown GIcon identity must never suppress a later refresh.
    for (old.entries) |entry| if (!entry.icon_known) return false;
    for (new.entries) |entry| if (!entry.icon_known) return false;

    const old_groups = canonicalGroups(allocator, old.entries) catch return false;
    defer allocator.free(old_groups);
    const new_groups = canonicalGroups(allocator, new.entries) catch return false;
    defer allocator.free(new_groups);
    if (old_groups.len != new_groups.len) return false;
    std.mem.sort(Group, old_groups, {}, groupLess);
    std.mem.sort(Group, new_groups, {}, groupLess);
    for (old_groups, new_groups) |left, right| {
        if (groupOrder(left, right) != .eq) return false;
    }
    return true;
}

pub fn decide(allocator: std.mem.Allocator, current: ?View, previous_failed: bool, result: ?View, stopping: bool, dirty: bool) Decision {
    if (stopping) return .{};
    const new = result orelse return .{ .notify = true, .scan_again = dirty };
    var unchanged = false;
    if (current) |old| {
        if (!previous_failed) unchanged = equivalent(allocator, old, new);
    }
    if (unchanged) return .{ .unchanged = true, .scan_again = dirty };
    return .{ .publish = true, .notify = true, .scan_again = dirty };
}

fn testRecord(id: []const u8) Record {
    return .{
        .id = id,
        .key = id,
        .action = "open",
        .name = id,
        .detail = "detail",
        .folded = id,
        .keywords = "keywords",
        .hidden = false,
        .icon = "themed-icon",
        .icon_known = true,
        .startup_wm_class = "WindowClass",
        .source = "/usr/share/applications/app.desktop",
        .user_local = false,
    };
}

fn mainRecord(id: []const u8) Record {
    var result = testRecord(id);
    result.action = null;
    return result;
}

fn actionRecord(id: []const u8, action: []const u8) Record {
    var result = testRecord(id);
    result.action = action;
    return result;
}

test "identical content and top-level reordering compare equal" {
    const a = mainRecord("A.desktop");
    const a1 = actionRecord("A.desktop", "one");
    const a2 = actionRecord("A.desktop", "two");
    const b = mainRecord("B.desktop");
    const original = [_]Record{ a, a1, a2, b };
    const same = original;
    const reordered = [_]Record{ b, a, a1, a2 };
    try std.testing.expect(equivalent(std.testing.allocator, .{ .entries = &original }, .{ .entries = &same }));
    try std.testing.expect(equivalent(std.testing.allocator, .{ .entries = &original }, .{ .entries = &reordered }));
}

test "every behavioral record field participates in equivalence" {
    const base = testRecord("A.desktop");
    const original = [_]Record{base};
    inline for (@typeInfo(Record).@"struct".field_names) |field| {
        var changed = [_]Record{base};
        const current = @field(changed[0], field);
        @field(changed[0], field) = switch (@TypeOf(current)) {
            []const u8 => "changed",
            ?[]const u8 => "changed",
            bool => !current,
            else => @compileError("unsupported behavioral field " ++ field),
        };
        try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &original }, .{ .entries = &changed }));

        if (@TypeOf(current) == ?[]const u8) {
            var missing = [_]Record{base};
            @field(missing[0], field) = null;
            try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &original }, .{ .entries = &missing }));
        }
    }
}

test "action order and membership remain significant" {
    const a = mainRecord("A.desktop");
    const one = actionRecord("A.desktop", "one");
    const two = actionRecord("A.desktop", "two");
    const original = [_]Record{ a, one, two };
    const reordered = [_]Record{ a, two, one };
    const added = [_]Record{ a, one, two, actionRecord("A.desktop", "three") };
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &original }, .{ .entries = &reordered }));
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &original }, .{ .entries = &added }));
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &added }, .{ .entries = &original }));
}

test "added and removed top-level apps and truncation compare different" {
    const a = mainRecord("A.desktop");
    const b = mainRecord("B.desktop");
    const one = [_]Record{a};
    const two = [_]Record{ a, b };
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &one }, .{ .entries = &two }));
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &two }, .{ .entries = &one }));
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &one }, .{ .entries = &one, .truncated = true }));
}

test "capped membership is significant after top-level canonicalization" {
    var old_records: [4096]Record = undefined;
    var storage: [old_records.len][32]u8 = undefined;
    for (&old_records, &storage, 0..) |*entry, *buffer, index| {
        const id = try std.fmt.bufPrint(buffer[0..], "App{d}.desktop", .{index});
        entry.* = mainRecord(id);
    }
    var new_records = old_records;
    new_records[new_records.len - 1] = mainRecord("Replacement.desktop");
    std.mem.reverse(Record, &new_records);
    try std.testing.expect(!equivalent(
        std.testing.allocator,
        .{ .entries = &old_records, .truncated = true },
        .{ .entries = &new_records, .truncated = true },
    ));
}

test "icon serialization failure always forces a refresh" {
    var uncertain = testRecord("A.desktop");
    uncertain.icon = null;
    uncertain.icon_known = false;
    const old = [_]Record{uncertain};
    const new = [_]Record{uncertain};
    try std.testing.expect(!equivalent(std.testing.allocator, .{ .entries = &old }, .{ .entries = &new }));
}

test "completion publishes initial and changed catalogs but gates healthy duplicates" {
    const a = mainRecord("A.desktop");
    const b = mainRecord("B.desktop");
    const original = [_]Record{a};
    const reordered = [_]Record{ b, a };
    const current = View{ .entries = &original };
    const initial = decide(std.testing.allocator, null, false, current, false, false);
    try std.testing.expectEqual(Decision{ .publish = true, .notify = true }, initial);

    const duplicate = decide(std.testing.allocator, current, false, current, false, true);
    try std.testing.expectEqual(Decision{ .unchanged = true, .scan_again = true }, duplicate);

    const two = [_]Record{ a, b };
    const changed = decide(std.testing.allocator, current, false, .{ .entries = &two }, false, false);
    try std.testing.expectEqual(Decision{ .publish = true, .notify = true }, changed);

    const old_order = [_]Record{ a, b };
    const retained = decide(std.testing.allocator, .{ .entries = &old_order }, false, .{ .entries = &reordered }, false, false);
    try std.testing.expectEqual(Decision{ .unchanged = true }, retained);
}

test "completion notifies failures and forces recovery publication" {
    const a = mainRecord("A.desktop");
    const entries = [_]Record{a};
    const current = View{ .entries = &entries };
    const failed = decide(std.testing.allocator, current, false, null, false, true);
    try std.testing.expectEqual(Decision{ .notify = true, .scan_again = true }, failed);

    const initial_failure = decide(std.testing.allocator, null, false, null, false, false);
    try std.testing.expectEqual(Decision{ .notify = true }, initial_failure);

    const recovery = decide(std.testing.allocator, current, true, current, false, false);
    try std.testing.expectEqual(Decision{ .publish = true, .notify = true }, recovery);
}

test "stopping with dirty set neither publishes nor notifies nor restarts" {
    const a = mainRecord("A.desktop");
    const entries = [_]Record{a};
    const current = View{ .entries = &entries };
    try std.testing.expectEqual(Decision{}, decide(std.testing.allocator, current, false, current, true, true));
    try std.testing.expectEqual(Decision{}, decide(std.testing.allocator, current, false, null, true, true));
}
