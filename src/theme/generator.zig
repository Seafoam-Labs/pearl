//! Re-export shim: the matugen generator lives in libpearl-integrations.
//! Signatures now take the library selection.Theme; callers pass prefs.theme.
const g = @import("libpearl-integrations").generator;
pub const run = g.run;
pub const palette = g.palette;
pub const Full = g.Full;
pub const Context = g.Context;
pub const full = g.full;
pub const fullWithContext = g.fullWithContext;
