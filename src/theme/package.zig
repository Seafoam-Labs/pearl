//! Re-export shim: immutable theme package snapshots live in libpearl-integrations.
const p = @import("libpearl-integrations").package;
pub const c = p.c;
pub const File = p.File;
pub const read = p.read;
pub const remaining = p.remaining;
pub const Package = p.Package;
pub const load = p.load;
