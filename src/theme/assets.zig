//! Re-export shim: PNG validation and memory GResource providers live in libpearl-integrations.
const a = @import("libpearl-integrations").assets;
pub const c = a.c;
pub const max_image = a.max_image;
pub const max_encoded = a.max_encoded;
pub const max_decoded = a.max_decoded;
pub const Declaration = a.Declaration;
pub const Image = a.Image;
pub const Blob = a.Blob;
pub const Validated = a.Validated;
pub const validate = a.validate;
pub const bounds = a.bounds;
pub const uri = a.uri;
pub const resourceBytes = a.resourceBytes;
pub const Provider = a.Provider;
