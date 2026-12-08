//! Re-export shim: the theme engine now lives in libpearl.
const t = @import("libpearl").theme;
pub const Palette = t.Palette;
pub const dark = t.dark;
pub const light = t.light;
pub const spacing = t.spacing;
pub const radius = t.radius;
pub const motion_ms = t.motion_ms;
pub const css = t.css;
pub const cssPalettes = t.cssPalettes;
pub const cssVar = t.cssVar;
pub const scopedCss = t.scopedCss;
pub const paletteVars = t.paletteVars;
pub const validate = t.validate;
pub const matugenPalette = t.matugenPalette;
