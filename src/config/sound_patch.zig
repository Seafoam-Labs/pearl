//! Allowlisted immediate edits, isolated from the global preference draft.
const std = @import("std");
const model = @import("preferences.zig");
/// Add or remove one Pulse device name from the Sound hide list. Hiding is
/// presentation-only: the server keeps the device and its routing. The whole
/// document is revalidated so unrelated configuration cannot drift.
pub fn patch(alloc: std.mem.Allocator, current: model.Preferences, name: []const u8, hidden: bool) ![]const u8 {
    var next = current;
    var list: std.ArrayList([]const u8) = .empty;
    for (current.sound_hidden_devices) |entry| {
        if (std.mem.eql(u8, entry, name)) continue;
        try list.append(alloc, entry);
    }
    if (hidden) try list.append(alloc, name);
    next.sound_hidden_devices = list.items;
    try next.validate();
    return std.json.Stringify.valueAlloc(alloc, next, .{});
}
test "scoped sound hide preserves unrelated configuration and rejects unsafe names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var current: model.Preferences = .{};
    current.font_size = 18;
    current.bar_hidden_outputs = &.{"DP-2"};
    const hid = try model.parse(a, try patch(a, current, "test_output_b", true));
    try std.testing.expectEqual(@as(u8, 18), hid.font_size);
    try std.testing.expectEqualDeep(current.bar_hidden_outputs, hid.bar_hidden_outputs);
    try std.testing.expect(hid.soundHidden("test_output_b"));
    // Hiding twice keeps a single entry; showing removes it and leaves others.
    const twice = try model.parse(a, try patch(a, hid, "test_output_b", true));
    try std.testing.expectEqual(@as(usize, 1), twice.sound_hidden_devices.len);
    const other = try model.parse(a, try patch(a, twice, "test_output_a", true));
    const shown = try model.parse(a, try patch(a, other, "test_output_b", false));
    try std.testing.expect(!shown.soundHidden("test_output_b") and shown.soundHidden("test_output_a"));
    const empty = try model.parse(a, try patch(a, shown, "test_output_a", false));
    try std.testing.expectEqual(@as(usize, 0), empty.sound_hidden_devices.len);
    try std.testing.expectError(error.InvalidDeviceName, patch(a, current, "", true));
    try std.testing.expectError(error.InvalidText, patch(a, current, "a\x00b", true));
    // An open draft that also edits the hide list conflicts instead of silently losing edits.
    const ours = "{\"font_size\":20}";
    const encoded = try patch(a, .{}, "test_output_b", true);
    const merged = try model.parse(a, try @import("merge.zig").json(a, "{}", ours, encoded));
    try std.testing.expectEqual(@as(u8, 20), merged.font_size);
    try std.testing.expectError(error.MergeConflict, @import("merge.zig").json(a, "{}", "{\"sound_hidden_devices\":[\"test_output_a\"]}", encoded));
}
