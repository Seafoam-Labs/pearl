//! Re-export shim: event-driven theme discovery lives in libpearl-integrations.
const d = @import("pearl-themes").discovery;
pub const Discovery = d.Discovery;
