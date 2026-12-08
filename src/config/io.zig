//! Re-export shim: bounded file I/O lives in libpearl-integrations.
const io = @import("libpearl-integrations").io;
pub const a = io.a;
pub const Read = io.Read;
pub const digest = io.digest;
pub const read = io.read;
pub const mkdir = io.mkdir;
pub const replace = io.replace;
pub const atomic = io.atomic;
