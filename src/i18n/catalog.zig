//! Re-export shim: the GNU MO catalog parser lives in libpearl-i18n.
const c = @import("libpearl-i18n").catalog;
pub const max_bytes = c.max_bytes;
pub const Catalog = c.Catalog;
