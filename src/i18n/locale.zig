//! Re-export shim: locale policy lives in libpearl-i18n.
const l = @import("libpearl-i18n").locale;
pub const max_locale = l.max_locale;
pub const valid = l.valid;
pub const isCanonical = l.isCanonical;
pub const canonical = l.canonical;
pub const Preferences = l.Preferences;
