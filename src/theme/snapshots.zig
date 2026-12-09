//! Re-export shim: bounded durable theme history lives in libpearl-integrations.
const s = @import("pearl-themes").snapshots;
pub const write = s.write;
pub const prune = s.prune;
