//! `pearl-notes` binary entry. Shares the `src/` module root so the notes
//! modules can reuse the session transport and host helpers.
const std = @import("std");
pub fn main(init: std.process.Init) void {
    @import("notes/app.zig").main(init);
}
