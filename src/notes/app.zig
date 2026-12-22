//! `pearl-notes` internal board host.
//!
//! This binary is not a user-facing CLI: `pearlctl notes board|open` execs it
//! when no Pearl session is available. It accepts only
//! `--board [--open ID] [--store DIR]`, keeps the GApplication id used for
//! single-instance activation and reports failures as control-v1 envelopes so
//! the caller observes one consistent output contract.
const std = @import("std");
const model = @import("model.zig");
const paths = @import("paths.zig");
const board = @import("ui/board.zig");

const usage_hint =
    \\pearl-notes is the internal Sticky Notes board host.
    \\Use `pearlctl notes list|new|open|board|export|import` instead.
    \\
;

const Parsed = struct {
    target: ?[]const u8 = null,
    store: ?[]const u8 = null,
};

fn parse(args: []const []const u8) !Parsed {
    var result: Parsed = .{};
    var saw_board = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--board")) {
            if (saw_board) return error.Usage;
            saw_board = true;
        } else if (std.mem.eql(u8, arg, "--open")) {
            index += 1;
            if (index >= args.len or result.target != null) return error.Usage;
            const id = args[index];
            if (!model.validId(id)) return error.Usage;
            result.target = id;
        } else if (std.mem.eql(u8, arg, "--store")) {
            index += 1;
            if (index >= args.len or result.store != null) return error.Usage;
            const value = args[index];
            if (value.len < 2 or value[0] != '/' or value.len >= paths.max_store_path) return error.Usage;
            result.store = value;
        } else return error.Usage;
    }
    if (!saw_board) return error.Usage;
    return result;
}

fn write(io: std.Io, bytes: []const u8) void {
    if (bytes.len == 0) return;
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn writeOut(io: std.Io, bytes: []const u8) void {
    if (bytes.len == 0) return;
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn writeErrorEnvelope(alloc: std.mem.Allocator, io: std.Io, code: []const u8) void {
    const encoded = std.json.Stringify.valueAlloc(alloc, code, .{}) catch return;
    const text = std.fmt.allocPrint(alloc, "{{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{{\"code\":{s}}}}}\n", .{encoded}) catch return;
    writeOut(io, text);
}

pub fn main(init: std.process.Init) void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(alloc) catch std.process.exit(2);
    const parsed = parse(args[1..]) catch {
        write(io, usage_hint);
        std.process.exit(2);
    };
    const store = paths.resolve(alloc, init.environ_map, parsed.store) catch |err| {
        writeErrorEnvelope(alloc, io, @errorName(err));
        std.process.exit(4);
    };
    const result = board.runStandalone(parsed.target, store);
    if (result.error_code) |code| {
        if (result.message.len > 0) {
            const message = std.fmt.allocPrint(alloc, "pearl-notes: {s}\n", .{result.message}) catch "";
            write(io, message);
        }
        writeErrorEnvelope(alloc, io, code);
        std.process.exit(result.code);
    }
    std.process.exit(result.code);
}
