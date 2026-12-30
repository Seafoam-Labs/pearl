//! Argument parsing and error envelopes shared by the `pearl-notes` board
//! host entry point and its single-instance command-line forwarding. Kept
//! GTK-free so both the initial process and the primary instance parse a
//! forwarded command line identically.
const std = @import("std");
const model = @import("model.zig");
const paths = @import("paths.zig");
const tr = @import("../desktop/text.zig").tr;

pub fn usageHint() [:0]const u8 {
    return tr("pearl-notes is the internal Sticky Notes board host.\nUse `pearlctl notes list|new|open|board|export|import` instead.\n");
}

pub const Mode = enum { board, new, import_ };

pub const Parsed = struct {
    mode: Mode = .board,
    target: ?[]const u8 = null,
    store: ?[]const u8 = null,
    text: ?[]const u8 = null,
    color: ?[]const u8 = null,
    output: ?[]const u8 = null,
    file: ?[]const u8 = null,
};

pub fn parse(args: []const []const u8) !Parsed {
    var result: Parsed = .{};
    var mode: ?Mode = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--board")) {
            if (mode != null) return error.Usage;
            mode = .board;
        } else if (std.mem.eql(u8, arg, "--new")) {
            if (mode != null) return error.Usage;
            mode = .new;
        } else if (std.mem.eql(u8, arg, "--import")) {
            if (mode != null) return error.Usage;
            mode = .import_;
        } else if (std.mem.eql(u8, arg, "--open")) {
            index += 1;
            if (index >= args.len or result.target != null) return error.Usage;
            const id = args[index];
            if (!model.validId(id)) return error.Usage;
            result.target = id;
        } else if (std.mem.eql(u8, arg, "--text")) {
            index += 1;
            if (index >= args.len or result.text != null) return error.Usage;
            result.text = args[index];
        } else if (std.mem.eql(u8, arg, "--color")) {
            index += 1;
            if (index >= args.len or result.color != null) return error.Usage;
            const value = args[index];
            if (value.len == 0 or std.meta.stringToEnum(model.Color, value) == null) return error.Usage;
            result.color = value;
        } else if (std.mem.eql(u8, arg, "--output")) {
            index += 1;
            if (index >= args.len or result.output != null) return error.Usage;
            const value = args[index];
            if (value.len == 0 or !model.validOutput(value)) return error.Usage;
            result.output = value;
        } else if (std.mem.eql(u8, arg, "--file")) {
            index += 1;
            if (index >= args.len or result.file != null) return error.Usage;
            const value = args[index];
            if (value.len < 2 or value[0] != '/' or value.len >= paths.max_store_path) return error.Usage;
            result.file = value;
        } else if (std.mem.eql(u8, arg, "--store")) {
            index += 1;
            if (index >= args.len or result.store != null) return error.Usage;
            const value = args[index];
            if (value.len < 2 or value[0] != '/' or value.len >= paths.max_store_path) return error.Usage;
            result.store = value;
        } else return error.Usage;
    }
    const selected = mode orelse return error.Usage;
    result.mode = selected;
    switch (selected) {
        .board => if (result.text != null or result.color != null or result.output != null or result.file != null) return error.Usage,
        .new => if (result.target != null or result.file != null) return error.Usage,
        .import_ => if (result.target != null or result.text != null or result.color != null or result.output != null or result.file == null) return error.Usage,
    }
    return result;
}

/// Format the control-v1 success envelope used by the board host. Callers own
/// the returned bytes.
pub fn okEnvelope(alloc: std.mem.Allocator, result_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"pearl\":1,\"id\":\"1\",\"ok\":true,\"result\":{s}}}\n", .{result_json});
}

/// Format the control-v1 error envelope used by the board host. Callers own
/// the returned bytes.
pub fn errorEnvelope(alloc: std.mem.Allocator, code: []const u8) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(alloc, code, .{});
    return std.fmt.allocPrint(alloc, "{{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{{\"code\":{s}}}}}\n", .{encoded});
}

test "board host args require a mode and validate open, new, import and store" {
    const t = std.testing;
    try t.expectError(error.Usage, parse(&.{}));
    try t.expectError(error.Usage, parse(&.{ "--open", "note123" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--open" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--open", "bad id" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--store", "relative" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--store", "/tmp/a", "--store", "/tmp/b" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--unknown" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--new" }));
    try t.expectError(error.Usage, parse(&.{ "--board", "--text", "x" }));
    try t.expectError(error.Usage, parse(&.{ "--new", "--open", "note123" }));
    try t.expectError(error.Usage, parse(&.{ "--new", "--color", "chartreuse" }));
    try t.expectError(error.Usage, parse(&.{"--import"}));
    try t.expectError(error.Usage, parse(&.{ "--import", "--file", "relative" }));
    try t.expectError(error.Usage, parse(&.{ "--import", "--file", "/tmp/a", "--file", "/tmp/b" }));

    const parsed = try parse(&.{ "--board", "--open", "note123", "--store", "/tmp/store" });
    try t.expectEqual(Mode.board, parsed.mode);
    try t.expectEqualStrings("note123", parsed.target.?);
    try t.expectEqualStrings("/tmp/store", parsed.store.?);
    const board_only = try parse(&.{"--board"});
    try t.expect(board_only.target == null);
    try t.expect(board_only.store == null);

    const made = try parse(&.{ "--new", "--text", "hello", "--color", "pink", "--output", "DP-1", "--store", "/tmp/store" });
    try t.expectEqual(Mode.new, made.mode);
    try t.expectEqualStrings("hello", made.text.?);
    try t.expectEqualStrings("pink", made.color.?);
    try t.expectEqualStrings("DP-1", made.output.?);
    const empty_new = try parse(&.{"--new"});
    try t.expectEqual(Mode.new, empty_new.mode);
    try t.expect(empty_new.text == null and empty_new.color == null);
    const empty_text = try parse(&.{ "--new", "--text", "" });
    try t.expectEqualStrings("", empty_text.text.?);

    const imported = try parse(&.{ "--import", "--file", "/tmp/export.pearlnotes.json", "--store", "/tmp/store" });
    try t.expectEqual(Mode.import_, imported.mode);
    try t.expectEqualStrings("/tmp/export.pearlnotes.json", imported.file.?);
}
