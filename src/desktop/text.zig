const std = @import("std");
const presentation = @import("../services/power_presentation.zig");
pub const tr = @import("i18n").tr;
/// Charge label shared by the bar and the control panel. Pending charge is the
/// plugged-in-but-held state that charge-threshold firmware reports on AC, so it
/// must not read as ordinary battery use.
pub fn chargeState(state: u32) [:0]const u8 {
    return switch (presentation.Charge.of(state)) {
        .charging => @import("i18n").dtr("pearl", "Charging"),
        .pending_charge => @import("i18n").dtr("pearl", "Plugged in, not charging"),
        .discharging, .pending_discharge => @import("i18n").dtr("pearl", "On battery"),
        .full => @import("i18n").dtr("pearl", "Fully charged"),
        .empty => @import("i18n").dtr("pearl", "Battery empty"),
        .unknown => @import("i18n").dtr("pearl", "Battery"),
    };
}
/// Time estimate shared by the bar tooltip and the power panel, worded like
/// the Settings estimate. An absent estimate stays absent; it is never
/// reported as zero time left.
pub fn chargeEstimate(state: u32, time_to_empty: i64, time_to_full: i64, buffer: []u8) ?[:0]const u8 {
    const seconds = if (state == 1) time_to_full else if (state == 2) time_to_empty else 0;
    if (seconds <= 0) return null;
    const hours = @divTrunc(seconds, 3600);
    const minutes = @divTrunc(@mod(seconds, 3600), 60);
    return if (state == 1)
        @import("i18n").fmt(buffer, "About {d} h {d} min until full", .{ hours, minutes })
    else
        @import("i18n").fmt(buffer, "About {d} h {d} min remaining", .{ hours, minutes });
}

test "charge estimate follows the charge state and never invents a duration" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("About 4 h 30 min remaining", chargeEstimate(2, 16200, 0, &buffer).?);
    try std.testing.expectEqualStrings("About 1 h 5 min until full", chargeEstimate(1, 0, 3900, &buffer).?);
    try std.testing.expect(chargeEstimate(2, 0, 9999, &buffer) == null);
    try std.testing.expect(chargeEstimate(1, 9999, 0, &buffer) == null);
    try std.testing.expect(chargeEstimate(4, 100, 100, &buffer) == null);
    try std.testing.expect(chargeEstimate(0, 100, 100, &buffer) == null);
}
