//! Re-export shim: content-addressed asset storage lives in libpearl-integrations.
const as = @import("pearl-themes").asset_store;
pub const save = as.save;
pub const load = as.load;
pub const prune = as.prune;
