//! Argument parsing and error envelopes shared by the `pearl-notes` board
//! host entry point and its single-instance command-line forwarding. Kept
//! GTK-free so both the initial process and the primary instance parse a
//! forwarded command line identically.
const std = @import("std");
const model = @import("model.zig");
const paths = @import("paths.zig");

pub const usage_hint =
    \\pearl-notes is the internal Sticky Notes board host.
    \\Use `pearlctl notes list|new|open|board|export|import` instead.
    \\
;

pub const Parsed = struct {
    target: ?[]const u8 = null,
    store: ?[]const u8 = null,
};

pub fn parse(args: []const []const u8) !Parsed {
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

/// Format the control-v1 error envelope used by the board host. Callers own
/// the returned bytes.
pub fn errorEnvelope(alloc: std.mem.Allocator, code: []const u8) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(alloc, code, .{});
    return std.fmt.allocPrint(alloc, "{{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{{\"code\":{s}}}}}\n", .{encoded});
}

test "board host args require --board and validate open/store" {
    const t = std.testing;
    try t.expectError(error.Usage, parse(&.{}));
    try t.expectError(error.Usage, parse(&.{ "--open", "note123" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--open" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--open", "bad id" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--store", "relative" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--store", "/tmp/a", "--store", "/tmp/b" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--unknown" }));

    const parsed = try parse(&.{ "--board", "--open", "note123", "--store", "/tmp/store" });
    try t.expectEqualStrings("note123", parsed.target.?);
    try t.expectEqualStrings("/tmp/store", parsed.store.?);
    const board_only = try parse(&.{"--board"});
    try t.expect(board_only.target == null);
    try t.expect(board_only.store == null);
}
