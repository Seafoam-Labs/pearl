//! Re-export shim: asset wire/persistence metadata lives in libpearl.
const a = @import("libpearl").asset_model;
pub const Declaration = a.Declaration;
pub const Image = a.Image;
pub const Blob = a.Blob;
