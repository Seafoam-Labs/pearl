//! Daemon/shared unit-test root. Runs from `zig build test` without touching
//! the network, GTK, or libpearl.
const std = @import("std");
const gio = @import("gio2");
const build_options = @import("build_options");
const curl = @import("kelpie_curl");
const sqlite = @import("kelpie_sqlite");
const wire = @import("wire");
const dbus_client = @import("dbus_client");

fn cString(ptr: anytype) []const u8 {
    if (ptr == null) return "";
    const z: [*:0]const u8 = @ptrCast(ptr);
    return std.mem.span(z);
}

test "build options expose valid defaults" {
    try std.testing.expect(std.mem.startsWith(u8, build_options.api_url, "https://") or
        std.mem.startsWith(u8, build_options.api_url, "http://"));
    try std.testing.expect(std.mem.startsWith(u8, build_options.ws_url, "wss://") or
        std.mem.startsWith(u8, build_options.ws_url, "ws://"));
    try std.testing.expect(build_options.app_version.len > 0);
    try std.testing.expect(build_options.app_version.len <= 64);
    try std.testing.expect(build_options.i18n_prefix.len > 0);
    try std.testing.expectEqual(@as(u8, '/'), build_options.i18n_prefix[0]);
    try std.testing.expectEqual(bool, @TypeOf(build_options.test_hooks));
    try std.testing.expectEqual(bool, @TypeOf(build_options.system_core));
}

test "translated libcurl and sqlite bindings resolve" {
    try std.testing.expect(cString(curl.curl_version()).len > 0);
    try std.testing.expect(cString(sqlite.sqlite3_libversion()).len > 0);
    try std.testing.expectEqual(@as(c_int, 0), sqlite.SQLITE_OK);
}

test "GIO binding links and cancellation works" {
    const cancellable = gio.Cancellable.new();
    defer cancellable.unref();
    cancellable.cancel();
    try std.testing.expect(cancellable.isCancelled() != 0);
}

test "shared wire limits and service identity match the daemon contract" {
    try std.testing.expectEqual(@as(u32, 3), wire.default_limits.max_open_chats);
    try std.testing.expectEqualStrings("org.devario.Kelpie1", dbus_client.bus_name);
    try std.testing.expectEqualStrings("/org/devario/Kelpie1", dbus_client.object_path);
    try std.testing.expectEqualStrings("org.devario.Kelpie1", dbus_client.interface_name);
    try std.testing.expectEqual(@as(u32, 5_000), dbus_client.default_timeouts.cache_ms);
    try std.testing.expectEqual(@as(u32, 45_000), dbus_client.default_timeouts.network_ms);
}
