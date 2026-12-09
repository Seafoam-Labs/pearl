//! Re-export shim: offline publication building lives in libpearl-integrations.
const p = @import("pearl-themes").publishing;
pub const Input = p.Input;
pub const build = p.build;
