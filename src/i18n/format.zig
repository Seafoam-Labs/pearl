//! Re-export shim: bounded message formatting lives in libpearl-i18n.
const f = @import("libpearl-i18n").format;
pub const Arg = f.Arg;
pub const render = f.render;
pub const compatible = f.compatible;
pub const sourceTemplate = f.sourceTemplate;
pub const spec = f.spec;
