//! Re-export shim: terminal color mapping lives in libpearl.
const t = @import("libpearl").terminal_colors;
pub const populate = t.populate;
