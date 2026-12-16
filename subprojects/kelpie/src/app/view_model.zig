//! GTK-free view-model scaffold. State projection and event/intent handling
//! will be built out with the chat UI; keeping this module free of GTK and
//! libpearl lets its tests run without a display.
const std = @import("std");
const build_options = @import("build_options");

pub const Screen = enum { main, new_chat, settings };
pub const DaemonState = enum { unavailable, connecting, ready };

pub const State = struct {
    screen: Screen = .main,
    daemon: DaemonState = .connecting,
};

pub fn initialState() State {
    return .{};
}

pub const app_version = build_options.app_version;

test "view-model scaffold starts on the main screen while connecting" {
    const state = initialState();
    try std.testing.expectEqual(Screen.main, state.screen);
    try std.testing.expectEqual(DaemonState.connecting, state.daemon);
    try std.testing.expect(app_version.len > 0);
}
