//! Re-export shim: theme resolution lives in libpearl-integrations.
const r = @import("libpearl-integrations").resolve;
pub const Resolved = r.Resolved;
pub const resolve = r.resolve;
