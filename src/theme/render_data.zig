//! Re-export shim: matugen render-data validation lives in libpearl.
const r = @import("libpearl").render_data;
pub const Document = r.Document;
pub const validate = r.validate;
