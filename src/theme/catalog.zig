//! Re-export shim: the theme catalog lives in libpearl-integrations.
const c = @import("pearl-themes").catalog;
pub const Entry = c.Entry;
pub const Diagnostic = c.Diagnostic;
pub const Catalog = c.Catalog;
pub const roots = c.roots;
pub const scan = c.scan;
