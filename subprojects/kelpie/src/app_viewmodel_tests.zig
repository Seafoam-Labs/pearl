//! GTK-free view-model test root. Runs from `zig build test` without display,
//! GTK, libpearl or daemon-only dependencies.
test {
    _ = @import("app/view_model.zig");
}
