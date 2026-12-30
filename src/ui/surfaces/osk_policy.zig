//! Pure OSK preferences and tray geometry in logical pixels; no GTK or Wayland.
const std = @import("std");
pub const Size = enum { comfortable, compact };
pub const Config = struct {
    enabled: bool = true,
    auto_show: bool = false,
    size: Size = .comfortable,
    number_row: bool = false,
    follow_layout: bool = true,
    layout: []const u8 = "us",
    pub fn validate(self: Config) !void {
        if (self.layout.len == 0 or self.layout.len > 32) return error.InvalidOskLayout;
        for (self.layout) |c| {
            if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-')) return error.InvalidOskLayout;
        }
    }
};
pub const gap: i32 = 6;
pub const padding: i32 = 10;
pub const header_height: i32 = 30;
pub const radius_control: i32 = 12;
pub const radius_surface: i32 = 20;
pub fn trayWidth(usable_width: i32) i32 {
    return @max(320, @min(860, usable_width - 32));
}
pub fn bottomMargin(bar_clearance: i32) i32 {
    return 12 + @max(0, bar_clearance);
}
pub fn keyHeight(size: Size) i32 {
    return switch (size) {
        .comfortable => 52,
        .compact => 40,
    };
}
pub fn keyFontSize(size: Size) i32 {
    return switch (size) {
        .comfortable => 18,
        .compact => 15,
    };
}
/// padding*2 + header_height + gap (header separator) + rows*keyHeight + (rows-1)*gap,
/// where rows = row_count plus one when number_row is on. An empty page keeps
/// just padding and header (no separator).
pub fn trayHeight(size: Size, number_row: bool, row_count: usize) i32 {
    const rows: i32 = @intCast(row_count + @intFromBool(number_row));
    if (rows == 0) return padding * 2 + header_height;
    return padding * 2 + header_height + gap + rows * keyHeight(size) + (rows - 1) * gap;
}

test "osk config defaults and layout validation" {
    const c: Config = .{};
    try c.validate();
    try std.testing.expect(c.enabled);
    try std.testing.expect(!c.auto_show);
    try std.testing.expectEqual(Size.comfortable, c.size);
    try std.testing.expect(!c.number_row);
    try std.testing.expect(c.follow_layout);
    try std.testing.expectEqualStrings("us", c.layout);
    try (Config{ .layout = "de" }).validate();
    try (Config{ .layout = "us-intl-2" }).validate();
    try (Config{ .layout = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }).validate();
    try std.testing.expectError(error.InvalidOskLayout, (Config{ .layout = "" }).validate());
    try std.testing.expectError(error.InvalidOskLayout, (Config{ .layout = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }).validate());
    try std.testing.expectError(error.InvalidOskLayout, (Config{ .layout = "US" }).validate());
    try std.testing.expectError(error.InvalidOskLayout, (Config{ .layout = "us intl" }).validate());
    try std.testing.expectError(error.InvalidOskLayout, (Config{ .layout = "us_intl" }).validate());
}
test "tray width clamps between 320 and 860" {
    try std.testing.expectEqual(@as(i32, 860), trayWidth(1920));
    try std.testing.expectEqual(@as(i32, 860), trayWidth(892));
    try std.testing.expectEqual(@as(i32, 736), trayWidth(768));
    try std.testing.expectEqual(@as(i32, 320), trayWidth(352));
    try std.testing.expectEqual(@as(i32, 320), trayWidth(100));
    try std.testing.expectEqual(@as(i32, 320), trayWidth(0));
}
test "bottom margin adds nonnegative bar clearance" {
    try std.testing.expectEqual(@as(i32, 12), bottomMargin(0));
    try std.testing.expectEqual(@as(i32, 12), bottomMargin(-5));
    try std.testing.expectEqual(@as(i32, 60), bottomMargin(48));
}
test "key metrics and tray height follow the documented formula" {
    try std.testing.expectEqual(@as(i32, 52), keyHeight(.comfortable));
    try std.testing.expectEqual(@as(i32, 40), keyHeight(.compact));
    try std.testing.expectEqual(@as(i32, 18), keyFontSize(.comfortable));
    try std.testing.expectEqual(@as(i32, 15), keyFontSize(.compact));
    // 20 padding + 30 header + 6 separator + 4*52 keys + 3*6 gaps = 282.
    try std.testing.expectEqual(@as(i32, 282), trayHeight(.comfortable, false, 4));
    try std.testing.expectEqual(@as(i32, 340), trayHeight(.comfortable, true, 4));
    try std.testing.expectEqual(@as(i32, 234), trayHeight(.compact, false, 4));
    try std.testing.expectEqual(@as(i32, 50), trayHeight(.comfortable, false, 0));
    try std.testing.expectEqual(@as(i32, 108), trayHeight(.comfortable, true, 0));
}
