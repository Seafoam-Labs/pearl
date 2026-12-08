//! Re-export shim: the deterministic palette compiler lives in libpearl.
const r = @import("libpearl").palette_resolver;
pub const Document = r.Document;
pub const shellCss = r.shellCss;
pub const hoverCss = r.hoverCss;
pub const shell_roles = r.shell_roles;
pub const contrast = r.contrast;
pub const foreground = r.foreground;
pub const ensureContrast = r.ensureContrast;
pub const compile = r.compile;
