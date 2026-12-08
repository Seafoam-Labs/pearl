//! Re-export shim: the theme-package contract lives in libpearl.
const m = @import("libpearl").package_model;
pub const max_bytes = m.max_bytes;
pub const max_entries = m.max_entries;
pub const APIs = m.APIs;
pub const Manifest = m.Manifest;
pub const parse = m.parse;
pub const identifier = m.identifier;
pub const text = m.text;
pub const relative = m.relative;
pub const version = m.version;
pub const hash = m.hash;
pub const digest = m.digest;
pub const palette = m.palette;
