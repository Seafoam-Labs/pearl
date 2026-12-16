//! kelpied — machine-wide support daemon entry point.
//! Scaffold only: the GLib main loop, HTTP/WSS workers and D-Bus service are
//! added with the daemon implementation.
const std = @import("std");
const glib = @import("glib2");
const build_options = @import("build_options");
const curl = @import("kelpie_curl");
const sqlite = @import("kelpie_sqlite");
const wire = @import("wire");

fn cString(ptr: anytype) []const u8 {
    if (ptr == null) return "?";
    const z: [*:0]const u8 = @ptrCast(ptr);
    return std.mem.span(z);
}

fn token(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
}

fn printLine(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buffer, fmt, args, 0) catch return;
    glib.print("%s", text.ptr);
}

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        printLine("kelpied {s} (contract v{d}, curl {s}, sqlite {s})\n", .{
            build_options.app_version,
            wire.contract_version,
            token(cString(curl.curl_version())),
            cString(sqlite.sqlite3_libversion()),
        });
        return;
    }
    glib.printerr("kelpied: daemon lifecycle is not implemented yet\n");
    std.process.exit(1);
}
