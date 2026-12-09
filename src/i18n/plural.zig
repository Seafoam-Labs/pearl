//! Re-export shim: the gettext plural interpreter lives in libpearl-i18n.
const p = @import("libpearl-i18n").plural;
pub const evaluate = p.evaluate;
