//! Re-export shim: the local VSIX builder lives in pearl-themes.
const v = @import("pearl-themes").vscode_theme;
pub const pack = v.pack;
