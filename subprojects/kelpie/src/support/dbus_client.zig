//! GIO system-bus client shared by the app and the CLI.
//! The service coordinates are fixed by the daemon D-Bus interface; async
//! calls and signal subscriptions are layered on these in the D-Bus work.
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const wire = @import("wire");

pub const bus_name = "org.devario.Kelpie1";
pub const object_path = "/org/devario/Kelpie1";
pub const interface_name = "org.devario.Kelpie1";

pub const Timeouts = struct {
    /// Cache-only methods and enqueue operations.
    cache_ms: u32 = 5_000,
    /// Network-backed methods (daemon HTTP timeout plus one clock retry).
    network_ms: u32 = 45_000,
};

pub const default_timeouts: Timeouts = .{};

comptime {
    _ = gio;
    _ = glib;
    _ = gobject;
    _ = wire;
}
