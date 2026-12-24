//! `pearl-notes` internal board host.
//!
//! This binary is not a user-facing CLI: `pearlctl notes board|open` execs it
//! when no Pearl session is available. It accepts only
//! `--board [--open ID] [--store DIR]`, keeps the GApplication id used for
//! single-instance activation and reports failures as control-v1 envelopes so
//! the caller observes one consistent output contract.
const std = @import("std");
const paths = @import("paths.zig");
const host_args = @import("host_args.zig");
const board = @import("ui/board.zig");

fn write(io: std.Io, bytes: []const u8) void {
    if (bytes.len == 0) return;
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn writeOut(io: std.Io, bytes: []const u8) void {
    if (bytes.len == 0) return;
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

pub fn main(init: std.process.Init) void {
    @import("i18n").init(false);
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(alloc) catch std.process.exit(2);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        const line = std.fmt.allocPrint(alloc, "pearl-notes " ++ @import("../version.zig").string ++ "\n", .{}) catch "";
        writeOut(io, line);
        std.process.exit(0);
    }
    const parsed = host_args.parse(args[1..]) catch {
        write(io, host_args.usageHint());
        std.process.exit(2);
    };
    const store = paths.resolve(alloc, init.environ_map, parsed.store) catch |err| {
        if (host_args.errorEnvelope(alloc, @errorName(err))) |envelope| writeOut(io, envelope) else |_| {}
        std.process.exit(4);
    };
    const result = board.runStandalone(store, init.environ_map, args, io);
    if (result.error_code) |code| {
        if (result.message.len > 0) {
            const message = std.fmt.allocPrint(alloc, "pearl-notes: {s}\n", .{result.message}) catch "";
            write(io, message);
        }
        if (host_args.errorEnvelope(alloc, code)) |envelope| writeOut(io, envelope) else |_| {}
        std.process.exit(result.code);
    }
    std.process.exit(result.code);
}
