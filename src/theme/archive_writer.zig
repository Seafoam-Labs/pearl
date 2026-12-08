//! Re-export shim: reproducible archive authoring lives in libpearl-integrations.
const aw = @import("libpearl-integrations").archive_writer;
pub const pack = aw.pack;
