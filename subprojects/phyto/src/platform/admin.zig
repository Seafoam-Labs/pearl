const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");

/// GVFS keeps one admin mount for the requesting client at `/`. Opening another
/// directory therefore reports ALREADY_MOUNTED even though that mount is usable.
pub fn shouldOpen(mounted: bool, err: ?*glib.Error) bool {
    if (mounted) return true;
    const e = err orelse return false;
    return e.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.already_mounted)) != 0;
}

test "admin open succeeds for a new mount and reuses an existing mount" {
    try std.testing.expect(shouldOpen(true, null));

    const err = glib.Error.newLiteral(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.already_mounted), "Location is already mounted");
    defer err.free();
    try std.testing.expect(shouldOpen(false, err));
}

test "admin open still rejects authentication and other mount failures" {
    const denied = glib.Error.newLiteral(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.permission_denied), "Permission denied");
    defer denied.free();
    try std.testing.expect(!shouldOpen(false, denied));

    const failed = glib.Error.newLiteral(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.failed), "Mount failed");
    defer failed.free();
    try std.testing.expect(!shouldOpen(false, failed));
    try std.testing.expect(!shouldOpen(false, null));
}
