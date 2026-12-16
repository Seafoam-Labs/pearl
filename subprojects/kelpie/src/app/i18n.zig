//! Thin app-local i18n seam over the libpearl-i18n primitives. Runtime catalog
//! lookup and formatting are added alongside the user-facing screens.
const primitives = @import("libpearl-i18n");

pub const domain = "kelpie";
pub const locale = primitives.locale;
pub const format = primitives.format;
pub const Catalog = primitives.catalog.Catalog;
