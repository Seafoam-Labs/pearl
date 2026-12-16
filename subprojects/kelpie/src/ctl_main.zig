//! kelpictl — GTK-free CLI over the daemon D-Bus interface.
//! Scaffold only: the status/list/open/close commands arrive with the D-Bus
//! service implementation.
const std = @import("std");
const glib = @import("glib2");
const build_options = @import("build_options");
const wire = @import("wire");
const dbus_client = @import("dbus_client");

fn printLine(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buffer, fmt, args, 0) catch return;
    glib.print("%s", text.ptr);
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        printLine("kelpictl {s} (contract v{d})\n", .{ build_options.app_version, wire.contract_version });
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        printLine("kelpictl — control {s} ({s})\nUsage: kelpictl status|list|open|close\n", .{ dbus_client.bus_name, dbus_client.object_path });
        return;
    }
    glib.printerr("kelpictl: commands are not implemented yet\n");
    std.process.exit(2);
}
