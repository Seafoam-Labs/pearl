//! Bounded access-point cache: NetworkManager exposes one AccessPoint object per
//! BSSID, while the UI lists one row per network (SSID, security and adapter).
const std = @import("std");
const policy = @import("connectivity_policy.zig");
const Text = @import("policy.zig").Text;

/// Distinct displayable networks retained by the service. The presentation and
/// settings frame budgets are sized for this many nearby rows.
pub const capacity = 64;
pub const AccessPoint = struct {
    path: Text(512),
    device: Text(512),
    label: Text(128),
    ssid: [32]u8 = @splat(0),
    len: usize = 0,
    strength: u8,
    security: policy.Security,
    /// Active or pending AP whose object path must stay addressable.
    pinned: bool = false,
};

pub fn sameGroup(left: *const AccessPoint, right: *const AccessPoint) bool {
    if (left.len == 0 or right.len == 0) return std.mem.eql(u8, left.path.slice(), right.path.slice());
    return left.security == right.security and std.mem.eql(u8, left.device.slice(), right.device.slice()) and
        std.mem.eql(u8, left.ssid[0..left.len], right.ssid[0..right.len]);
}

/// Keep one representative per distinct network, preferring pinned APs and the
/// strongest BSSID. `truncated` is set only when a distinct network cannot fit.
pub fn insert(aps: []AccessPoint, count: *usize, truncated: *bool, ap: AccessPoint) void {
    for (aps[0..count.*]) |*existing| {
        if (!std.mem.eql(u8, existing.path.slice(), ap.path.slice())) continue;
        existing.* = ap;
        return;
    }
    for (aps[0..count.*]) |*existing| {
        if (!sameGroup(existing, &ap)) continue;
        if (existing.pinned) {
            // Active and selected BSSIDs of one network must both stay addressable.
            if (ap.pinned) put(aps, count, truncated, ap);
            return;
        }
        if (ap.pinned or ap.strength > existing.strength) existing.* = ap;
        return;
    }
    put(aps, count, truncated, ap);
}

fn put(aps: []AccessPoint, count: *usize, truncated: *bool, ap: AccessPoint) void {
    if (count.* < aps.len) {
        aps[count.*] = ap;
        count.* += 1;
        return;
    }
    truncated.* = true;
    var weakest: ?usize = null;
    for (aps[0..count.*], 0..) |*existing, index| {
        if (existing.pinned) continue;
        if (weakest == null or existing.strength < aps[weakest.?].strength) weakest = index;
    }
    const index = weakest orelse return;
    if (ap.pinned or ap.strength > aps[index].strength) aps[index] = ap;
}

fn sample(path: []const u8, ssid: []const u8, strength: u8) AccessPoint {
    var ap: AccessPoint = .{ .path = .{}, .device = .{}, .label = .{}, .strength = strength, .security = .open };
    ap.path.set(path);
    ap.device.set("/dev/wlan0");
    ap.label.set(ssid);
    ap.len = @min(ssid.len, ap.ssid.len);
    @memcpy(ap.ssid[0..ap.len], ssid[0..ap.len]);
    return ap;
}

fn find(aps: []const AccessPoint, count: usize, path: []const u8) ?*const AccessPoint {
    for (aps[0..count]) |*ap| if (std.mem.eql(u8, ap.path.slice(), path)) return ap;
    return null;
}

test "BSSIDs collapse into distinct networks before the capacity cap" {
    const t = std.testing;
    var aps: [capacity]AccessPoint = undefined;
    var count: usize = 0;
    var truncated = false;
    var path_buffer: [32]u8 = undefined;
    var name_buffer: [16]u8 = undefined;
    for (0..80) |i| {
        const path = try std.fmt.bufPrint(&path_buffer, "/ap/{d}", .{i});
        const name = try std.fmt.bufPrint(&name_buffer, "Shared {d}", .{i % 8});
        insert(&aps, &count, &truncated, sample(path, name, @intCast(40 + i / 8)));
    }
    try t.expectEqual(@as(usize, 8), count);
    try t.expect(!truncated);
    // Each group keeps the strongest BSSID.
    try t.expect(find(&aps, count, "/ap/79") != null);
    // An open guest AP listed after 80 BSSIDs is still represented.
    insert(&aps, &count, &truncated, sample("/ap/guest", "Guest portal", 25));
    try t.expectEqual(@as(usize, 9), count);
    try t.expect(!truncated);
    try t.expect(find(&aps, count, "/ap/guest") != null);
}

test "more than capacity distinct networks keep the strongest and report truncation" {
    const t = std.testing;
    var aps: [capacity]AccessPoint = undefined;
    var count: usize = 0;
    var truncated = false;
    var path_buffer: [32]u8 = undefined;
    var name_buffer: [16]u8 = undefined;
    for (0..70) |i| {
        const path = try std.fmt.bufPrint(&path_buffer, "/network/{d}", .{i});
        const name = try std.fmt.bufPrint(&name_buffer, "Network {d}", .{i});
        insert(&aps, &count, &truncated, sample(path, name, @intCast(i)));
    }
    try t.expectEqual(@as(usize, capacity), count);
    try t.expect(truncated);
    try t.expect(find(&aps, count, "/network/69") != null);
    try t.expect(find(&aps, count, "/network/6") != null);
    try t.expect(find(&aps, count, "/network/5") == null);
}

test "active and selected access points stay representatives" {
    const t = std.testing;
    var aps: [capacity]AccessPoint = undefined;
    var count: usize = 0;
    var truncated = false;
    var active = sample("/ap/active", "Home", 40);
    active.pinned = true;
    insert(&aps, &count, &truncated, active);
    insert(&aps, &count, &truncated, sample("/ap/stronger", "Home", 95));
    try t.expectEqual(@as(usize, 1), count);
    try t.expect(find(&aps, count, "/ap/active") != null);
    try t.expect(find(&aps, count, "/ap/stronger") == null);

    insert(&aps, &count, &truncated, sample("/ap/guest-strong", "Guest", 90));
    var selected = sample("/ap/selected", "Guest", 20);
    selected.pinned = true;
    insert(&aps, &count, &truncated, selected);
    try t.expect(find(&aps, count, "/ap/selected") != null);
    try t.expect(find(&aps, count, "/ap/guest-strong") == null);

    // Active and selected BSSIDs of one network both remain addressable.
    var second = sample("/ap/active-2", "Home", 10);
    second.pinned = true;
    insert(&aps, &count, &truncated, second);
    try t.expect(find(&aps, count, "/ap/active") != null);
    try t.expect(find(&aps, count, "/ap/active-2") != null);
    try t.expect(!truncated);
}

test "hidden networks and repeated object paths keep their identities" {
    const t = std.testing;
    var aps: [capacity]AccessPoint = undefined;
    var count: usize = 0;
    var truncated = false;
    insert(&aps, &count, &truncated, sample("/ap/hidden-1", "", 30));
    insert(&aps, &count, &truncated, sample("/ap/hidden-2", "", 70));
    try t.expectEqual(@as(usize, 2), count);
    insert(&aps, &count, &truncated, sample("/ap/hidden-1", "", 80));
    try t.expectEqual(@as(usize, 2), count);
    try t.expectEqual(@as(u8, 80), find(&aps, count, "/ap/hidden-1").?.strength);
}
