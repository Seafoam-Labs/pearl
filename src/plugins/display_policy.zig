//! Pure guest-facing display availability and bounded output-snapshot caching.
//! No GTK, IPC or filesystem ownership; mirrors `activity_policy.zig` so the
//! display feed uses the same four-state trust vocabulary as input activity.
const std = @import("std");
const m = @import("model.zig");

pub const Availability = enum { available, @"permission-denied", unsupported, suspended };
pub const HostState = struct { availability: Availability = .unsupported, epoch: u64 = 1 };

/// A bounded, ordered snapshot of per-output display facts. The first entry is
/// the primary/first output, used when a guest requests an empty connector.
/// Connector bytes are copied into internal storage so the snapshot owns its
/// strings and never borrows from a transient observation document.
pub const Snapshot = struct {
    state: HostState = .{},
    count: usize = 0,
    outputs: [m.Limits.outputs]m.DisplayInfo = undefined,
    connectors: [m.Limits.outputs][128]u8 = undefined,

    pub fn slice(self: *const Snapshot) []const m.DisplayInfo {
        return self.outputs[0..self.count];
    }
    pub fn find(self: *const Snapshot, connector: []const u8) ?m.DisplayInfo {
        const list = self.slice();
        if (connector.len == 0) return if (list.len > 0) list[0] else null;
        for (list) |o| if (std.mem.eql(u8, o.connector, connector)) return o;
        return null;
    }
    /// Replace the snapshot, clamping to the output cap and copying connector
    /// bytes (truncated to 128) into internal storage. Validation of individual
    /// facts is the producer's job; this only bounds the count.
    pub fn set(self: *Snapshot, state: HostState, outputs: []const m.DisplayInfo) void {
        self.state = state;
        self.count = @min(outputs.len, m.Limits.outputs);
        for (outputs[0..self.count], 0..) |o, i| {
            const len = @min(o.connector.len, 128);
            @memcpy(self.connectors[i][0..len], o.connector[0..len]);
            self.outputs[i] = o;
            self.outputs[i].connector = self.connectors[i][0..len];
        }
    }
    pub fn clear(self: *Snapshot) void {
        self.* = .{};
    }
};

/// A live sample older than this is treated as stale (idle output): the guest
/// should fall back to the mode rate rather than show a fabricated live rate.
pub const stale_age_ms: u32 = 1000;

pub fn isStale(info: m.DisplayInfo) bool {
    return info.source != .mode and info.age_ms > stale_age_ms;
}

test "snapshot finds by connector, treats empty as first and caps the count" {
    const t = std.testing;
    var snap: Snapshot = .{};
    try t.expectEqual(@as(?m.DisplayInfo, null), snap.find(""));
    try t.expectEqual(@as(?m.DisplayInfo, null), snap.find("DP-1"));
    var many: [m.Limits.outputs + 4]m.DisplayInfo = undefined;
    for (&many, 0..) |*o, i| o.* = .{ .connector = if (i == 0) "DP-1" else "X", .mode_mhz = 60000 };
    snap.set(.{ .availability = .available, .epoch = 3 }, &many);
    try t.expectEqual(m.Limits.outputs, snap.count);
    try t.expectEqualStrings("DP-1", snap.find("").?.connector);
    try t.expectEqualStrings("DP-1", snap.find("DP-1").?.connector);
    try t.expectEqual(@as(?m.DisplayInfo, null), snap.find("HDMI-A-1"));
    try t.expectEqual(Availability.available, snap.state.availability);
    snap.clear();
    try t.expectEqual(@as(usize, 0), snap.count);
    try t.expectEqual(Availability.unsupported, snap.state.availability);
}

test "stale detection only applies to measured samples past the idle window" {
    const t = std.testing;
    try t.expect(!isStale(.{ .source = .mode, .age_ms = 5000 }));
    try t.expect(!isStale(.{ .source = .present_delta, .age_ms = 999 }));
    try t.expect(isStale(.{ .source = .present_delta, .age_ms = 1001 }));
    try t.expect(isStale(.{ .source = .present_refresh, .age_ms = 2000 }));
}
