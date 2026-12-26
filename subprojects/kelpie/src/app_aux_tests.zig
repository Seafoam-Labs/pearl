//! GTK-free app auxiliary tests: preferences persistence and the i18n seam.
//! No GTK, GIO, libpearl or daemon-only modules are linked here.
test {
    _ = @import("app/prefs.zig");
    _ = @import("app/i18n.zig");
    _ = @import("app/variant.zig");
    _ = @import("app/attachment_rules.zig");
}
