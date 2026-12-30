//! `pearl-notes` board-host entry point. Every user-facing notes command lives
//! in `pearlctl notes`; this GTK binary only opens the standalone board.
const std = @import("std");
pub fn main(init: std.process.Init) void {
    @import("notes/app.zig").main(init);
}
