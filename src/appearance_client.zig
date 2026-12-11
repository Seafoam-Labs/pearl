//! Shared read-only appearance boundary for standalone GTK applications.
pub const Subscription = @import("ui/appearance_subscription.zig").Subscription;
pub const Snapshot = @import("libpearl").appearance.Snapshot;
pub const theme = @import("libpearl").theme;
pub const style = @import("libpearl").style;
pub const diagnostics = @import("libpearl").safe_text;
