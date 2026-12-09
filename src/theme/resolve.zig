//! Re-export shim: theme resolution lives in libpearl-integrations.
const r = @import("pearl-themes").resolve;
pub const Resolved = r.Resolved;
pub const resolve = r.resolve;
