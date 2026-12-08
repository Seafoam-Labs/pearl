//! Re-export shim: the editable-palette author contract lives in libpearl.
const m = @import("libpearl").palette_model;
pub const max_bytes = m.max_bytes;
pub const compiler_version = m.compiler_version;
pub const Publication = m.Publication;
pub const Source = m.Source;
pub const Diagnostic = m.Diagnostic;
pub const roles = m.roles;
pub const ansi_names = m.ansi_names;
pub const object = m.object;
pub const get = m.get;
pub const set = m.set;
pub const parse = m.parse;
