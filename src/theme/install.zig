//! Re-export shim: archive installation lives in libpearl-integrations.
const i = @import("libpearl-integrations").install;
pub const Receipt = i.Receipt;
pub const Journal = i.Journal;
pub const Store = i.Store;
pub const readFiles = i.readFiles;
pub const removeTree = i.removeTree;
