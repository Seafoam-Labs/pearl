//! Pure pinboard affordance policy: bar button state and dock menu labeling.
const std = @import("std");
pub const Tooltip = enum { unavailable, empty, pending, show, hide };
pub const Button = struct { visible: bool, sensitive: bool, active: bool, tooltip: Tooltip };
/// `ready` means the manager and a seat object are bound; `shown` is null
/// until the seat's initial shown/hidden event arrives (unknown, not hidden).
pub fn button(ready: bool, pinned: bool, shown: ?bool) Button {
    if (!ready) return .{ .visible = false, .sensitive = false, .active = false, .tooltip = .unavailable };
    if (!pinned) return .{ .visible = true, .sensitive = false, .active = false, .tooltip = .empty };
    const state = shown orelse return .{ .visible = true, .sensitive = false, .active = false, .tooltip = .pending };
    return .{ .visible = true, .sensitive = true, .active = state, .tooltip = if (state) .hide else .show };
}
pub fn isPinned(pinned_id: ?[]const u8, window_id: []const u8) bool {
    const id = pinned_id orelse return false;
    return id.len > 0 and std.mem.eql(u8, id, window_id);
}
test "button hides without the protocol and stays inert until state is known" {
    try std.testing.expectEqual(Button{ .visible = false, .sensitive = false, .active = false, .tooltip = .unavailable }, button(false, true, true));
    const empty = button(true, false, null);
    try std.testing.expect(empty.visible and !empty.sensitive and !empty.active and empty.tooltip == .empty);
    const pending = button(true, true, null);
    try std.testing.expect(pending.visible and !pending.sensitive and !pending.active and pending.tooltip == .pending);
    const shown = button(true, true, true);
    try std.testing.expect(shown.visible and shown.sensitive and shown.active and shown.tooltip == .hide);
    const hidden = button(true, true, false);
    try std.testing.expect(hidden.visible and hidden.sensitive and !hidden.active and hidden.tooltip == .show);
}
test "menu labeling tracks the pinned identifier exactly" {
    try std.testing.expect(!isPinned(null, "1"));
    try std.testing.expect(!isPinned("", "1"));
    try std.testing.expect(!isPinned("2", "1"));
    try std.testing.expect(isPinned("1", "1"));
}
