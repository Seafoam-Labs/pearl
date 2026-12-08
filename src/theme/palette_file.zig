//! Re-export shim: editable-palette file operations live in libpearl-integrations.
const f = @import("libpearl-integrations").palette_file;
pub const starter = f.starter;
pub const File = f.File;
pub const root = f.root;
pub const filename = f.filename;
pub const selected = f.selected;
pub const editable = f.editable;
pub const load = f.load;
pub const inspect = f.inspect;
pub const write = f.write;
pub const exportPackage = f.exportPackage;
