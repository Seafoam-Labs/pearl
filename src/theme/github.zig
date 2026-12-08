//! Re-export shim: GitHub theme discovery lives in libpearl-integrations.
const g = @import("libpearl-integrations").github;
pub const legacy_url = g.legacy_url;
pub const Snapshot = g.Snapshot;
pub const location = g.location;
pub const validate = g.validate;
pub const index = g.index;
pub const load = g.load;
