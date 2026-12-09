//! Re-export shim: reproducible archive authoring lives in libpearl-integrations.
const aw = @import("pearl-themes").archive_writer;
pub const pack = aw.pack;
