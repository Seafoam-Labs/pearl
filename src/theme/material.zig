//! Re-export shim: the embedded Base Material profiles live in libpearl-integrations.
const m = @import("libpearl-integrations").material;
pub const revision = m.revision;
pub const palette = m.palette;
pub const descriptor = m.descriptor;
pub const files = m.files;
