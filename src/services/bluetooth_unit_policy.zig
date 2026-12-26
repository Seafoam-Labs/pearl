//! Pure state policy for the systemd bluetooth.service companion. Adapter
//! radio power stays in bluetooth.zig; these rules only govern the unit itself.
const std = @import("std");

pub const unit_name = "bluetooth.service";
pub const Action = enum { service_on, service_off, boot_on, boot_off };

fn is(value: []const u8, want: []const u8) bool {
    return std.mem.eql(u8, value, want);
}
pub fn active(state: []const u8) bool {
    return is(state, "active");
}
pub fn starting(pending: ?Action, state: []const u8) bool {
    return pending == .service_on or is(state, "activating");
}
pub fn bootEnabled(file_state: []const u8) bool {
    return is(file_state, "enabled") or is(file_state, "enabled-runtime");
}
pub fn masked(file_state: []const u8) bool {
    return is(file_state, "masked") or is(file_state, "masked-runtime");
}
/// Start is offered only for an installed, unmasked unit while no job is running.
pub fn canStart(found: bool, file_state: []const u8, pending: ?Action) bool {
    return found and !masked(file_state) and pending == null;
}
/// Boot changes need an installable unit; static and masked units cannot change.
pub fn canBoot(found: bool, file_state: []const u8, pending: ?Action) bool {
    if (!found or pending != null) return false;
    for ([_][]const u8{ "enabled", "disabled", "enabled-runtime", "indirect" }) |candidate| if (is(file_state, candidate)) return true;
    return false;
}
/// A request completes only when a fresh property read shows the wanted state.
pub fn confirmed(action: Action, active_state: []const u8, file_state: []const u8) bool {
    return switch (action) {
        .service_on => active(active_state),
        .service_off => is(active_state, "inactive") or is(active_state, "failed"),
        .boot_on => bootEnabled(file_state),
        .boot_off => !bootEnabled(file_state),
    };
}
pub fn errorText(remote: ?[]const u8) []const u8 {
    const name = remote orelse return "The Bluetooth service request failed.";
    if (is(name, "org.freedesktop.DBus.Error.AccessDenied")) return "Not authorized to manage the Bluetooth service.";
    if (is(name, "org.freedesktop.systemd1.NoSuchUnit") or is(name, "org.freedesktop.DBus.Error.FileNotFound")) return "bluetooth.service was not found.";
    if (is(name, "org.freedesktop.systemd1.UnitMasked")) return "bluetooth.service is masked.";
    return "The Bluetooth service request failed.";
}

test "bluetooth unit policy gates start, boot and confirmation" {
    const t = std.testing;
    try t.expect(canStart(true, "disabled", null));
    try t.expect(!canStart(true, "masked", null));
    try t.expect(!canStart(true, "masked-runtime", null));
    try t.expect(!canStart(false, "disabled", null));
    try t.expect(!canStart(true, "disabled", .service_on));
    try t.expect(canBoot(true, "enabled", null));
    try t.expect(canBoot(true, "disabled", null));
    try t.expect(canBoot(true, "indirect", null));
    try t.expect(!canBoot(true, "static", null));
    try t.expect(!canBoot(true, "masked", null));
    try t.expect(!canBoot(false, "enabled", null));
    try t.expect(!canBoot(true, "enabled", .boot_on));
    try t.expect(confirmed(.service_on, "active", "enabled"));
    try t.expect(!confirmed(.service_on, "activating", "enabled"));
    try t.expect(confirmed(.service_off, "inactive", "enabled"));
    try t.expect(confirmed(.service_off, "failed", "enabled"));
    try t.expect(!confirmed(.service_off, "active", "enabled"));
    try t.expect(confirmed(.boot_on, "inactive", "enabled"));
    try t.expect(confirmed(.boot_on, "inactive", "enabled-runtime"));
    try t.expect(confirmed(.boot_off, "inactive", "disabled"));
    try t.expect(!confirmed(.boot_off, "inactive", "enabled"));
    try t.expect(starting(.service_on, "inactive"));
    try t.expect(starting(null, "activating"));
    try t.expect(!starting(null, "active"));
    try t.expect(bootEnabled("enabled-runtime"));
    try t.expect(!bootEnabled("indirect"));
    try t.expect(active("active"));
    try t.expect(!active("reloading"));
}

test "bluetooth unit errors map denial, missing and masked units" {
    const t = std.testing;
    try t.expectEqualStrings("Not authorized to manage the Bluetooth service.", errorText("org.freedesktop.DBus.Error.AccessDenied"));
    try t.expectEqualStrings("bluetooth.service was not found.", errorText("org.freedesktop.systemd1.NoSuchUnit"));
    try t.expectEqualStrings("bluetooth.service was not found.", errorText("org.freedesktop.DBus.Error.FileNotFound"));
    try t.expectEqualStrings("bluetooth.service is masked.", errorText("org.freedesktop.systemd1.UnitMasked"));
    try t.expectEqualStrings("The Bluetooth service request failed.", errorText("org.freedesktop.DBus.Error.Timeout"));
    try t.expectEqualStrings("The Bluetooth service request failed.", errorText(null));
}
