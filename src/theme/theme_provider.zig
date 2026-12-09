//! Re-export shim: application-profile capture lives in libpearl-integrations.
//! Functions take the narrow Input{theme, matugen}; callers project Preferences.
const tp = @import("pearl-themes").theme_provider;
pub const Entry = tp.Entry;
pub const Catalog = tp.Catalog;
pub const roots = tp.roots;
pub const catalog = tp.catalog;
pub const Captured = tp.Captured;
pub const Snapshot = tp.Snapshot;
pub const capture = tp.capture;
pub const Input = tp.Input;
pub const baseMaterial = tp.baseMaterial;
pub const selectionKey = tp.selectionKey;
pub const wallpaperColors = tp.wallpaperColors;
pub const refreshColors = tp.refreshColors;
