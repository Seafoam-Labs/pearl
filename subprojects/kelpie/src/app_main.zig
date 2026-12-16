//! kelpie — standalone libpearl GTK4 support client entry point.
//! Scaffold only: the window, view-model bindings and notifications arrive
//! with the chat UI implementation.
const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const pearl = @import("libpearl");
const build_options = @import("build_options");
const i18n = @import("app/i18n.zig");

fn printLine(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buffer, fmt, args, 0) catch return;
    glib.print("%s", text.ptr);
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        printLine("kelpie {s} ({s})\n", .{ build_options.app_version, i18n.domain });
        return;
    }
    gtk.init();
    pearl.init();
    glib.printerr("kelpie: window is not implemented yet\n");
}
