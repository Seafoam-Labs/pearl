//! Re-export shim: the local-palette runtime cache lives in libpearl-integrations.
const pr = @import("pearl-themes").palette_runtime;
pub const Record = pr.Record;
pub const key = pr.key;
pub const load = pr.load;
pub const save = pr.save;
