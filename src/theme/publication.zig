//! Re-export shim: the publication gate lives in libpearl-integrations.
const p = @import("pearl-themes").publication;
pub const Gate = p.Gate;
pub const Guard = p.Guard;
