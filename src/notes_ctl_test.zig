//! Root for Sticky Notes control protocol loopback tests. These link GLib/GIO
//! and the control server, so they run as the `test-notes-ctl` target instead
//! of the pure test root.
test {
    _ = @import("notes/ctl_test.zig");
    _ = @import("notes/service.zig");
    _ = @import("notes/ui/image_intake.zig");
}
