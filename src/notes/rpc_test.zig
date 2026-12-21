//! Loopback checks for the notes socket protocol. These need a GLib main
//! context and the system GIO socket bindings, so they run as their own
//! `test-notes-rpc` target instead of the pure `src/tests.zig` root.
const std = @import("std");
const glib = @import("glib2");
const rpc = @import("rpc.zig");

const session = "0123456789abcdef0123456789abcdef";

fn handler(_: *anyopaque, alloc: std.mem.Allocator, request: rpc.Request) ![]const u8 {
    return switch (request.op) {
        .ping => std.json.Stringify.valueAlloc(alloc, .{ .pong = true, .version = "test" }, .{}),
        .new => blk: {
            const Payload = struct { id: []const u8 = "abc123", text: []const u8, color: []const u8 };
            break :blk std.json.Stringify.valueAlloc(alloc, Payload{ .text = request.text orelse "", .color = request.color orelse "" }, .{});
        },
        else => error.Unsupported,
    };
}

const Outcome = struct {
    reply: ?[]u8 = null,
    err: ?anyerror = null,
};

fn clientThread(path: [:0]const u8, request: []const u8, done: *std.atomic.Value(bool), out: *Outcome) void {
    out.reply = rpc.call(path, std.testing.allocator, request) catch |err| {
        out.err = err;
        done.store(true, .release);
        return;
    };
    done.store(true, .release);
}

fn exchange(path: [:0]const u8, alloc: std.mem.Allocator, request: []const u8) ![]u8 {
    var done = std.atomic.Value(bool).init(false);
    var out: Outcome = .{};
    const thread = try std.Thread.spawn(.{}, clientThread, .{ path, request, &done, &out });
    defer thread.join();
    var spins: usize = 0;
    while (!done.load(.acquire)) {
        _ = glib.MainContext.default().iteration(0);
        glib.usleep(1000);
        spins += 1;
        if (spins > 5000) return error.Timeout;
    }
    if (out.err) |err| return err;
    const reply = out.reply orelse return error.EmptyReply;
    defer std.testing.allocator.free(reply);
    return alloc.dupe(u8, reply);
}

test "notes socket round-trips ping and new over a private runtime path" {
    const alloc = std.testing.allocator;
    var root_buf: [128]u8 = undefined;
    const root = try std.mem.printSentinel(&root_buf, "/tmp/opencode/notes-rpc-{d}", .{std.os.linux.getpid()}, 0);
    try std.testing.expect(glib.mkdirWithParents(root.ptr, 0o700) == 0);
    defer {
        var threaded: std.Io.Threaded = .init_single_threaded;
        std.Io.Dir.cwd().deleteTree(threaded.io(), root) catch {};
    }

    const path = try rpc.endpoint(alloc, std.mem.span(root.ptr), session);
    defer alloc.free(path);

    var server = try rpc.Server.init(alloc, path, undefined, handler);
    defer server.deinit();
    try server.start();

    {
        const reply = try exchange(path, alloc, "{\"v\":1,\"op\":\"ping\"}");
        defer alloc.free(reply);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = try rpc.parseReply(arena.allocator(), reply);
        try std.testing.expect(parsed.ok);
        const result = parsed.result orelse return error.TestUnexpectedResult;
        try std.testing.expect(result.object.get("pong").?.bool);
        try std.testing.expect(parsed.code == null);
    }
    {
        const req = try rpc.new_request.build(alloc, "buy milk", "blue", "DP-1");
        defer alloc.free(req);
        const reply = try exchange(path, alloc, req);
        defer alloc.free(reply);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = try rpc.parseReply(arena.allocator(), reply);
        try std.testing.expect(parsed.ok);
        const result = parsed.result orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("buy milk", result.object.get("text").?.string);
        try std.testing.expectEqualStrings("blue", result.object.get("color").?.string);
        try std.testing.expectEqualStrings("abc123", result.object.get("id").?.string);
    }
}

test "notes socket rejects malformed requests and reports handler errors" {
    const alloc = std.testing.allocator;
    var root_buf: [128]u8 = undefined;
    const root = try std.mem.printSentinel(&root_buf, "/tmp/opencode/notes-rpc-bad-{d}", .{std.os.linux.getpid()}, 0);
    try std.testing.expect(glib.mkdirWithParents(root.ptr, 0o700) == 0);
    defer {
        var threaded: std.Io.Threaded = .init_single_threaded;
        std.Io.Dir.cwd().deleteTree(threaded.io(), root) catch {};
    }
    const path = try rpc.endpoint(alloc, std.mem.span(root.ptr), session);
    defer alloc.free(path);

    var server = try rpc.Server.init(alloc, path, undefined, handler);
    defer server.deinit();
    try server.start();

    {
        const reply = try exchange(path, alloc, "{\"v\":1,\"op\":\"nope\"}");
        defer alloc.free(reply);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = try rpc.parseReply(arena.allocator(), reply);
        try std.testing.expect(!parsed.ok);
        try std.testing.expectEqualStrings("InvalidRequest", parsed.code.?);
    }
    {
        const req = try rpc.requestSimple(alloc, .board);
        defer alloc.free(req);
        const reply = try exchange(path, alloc, req);
        defer alloc.free(reply);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = try rpc.parseReply(arena.allocator(), reply);
        try std.testing.expect(!parsed.ok);
        try std.testing.expectEqualStrings("Unsupported", parsed.code.?);
    }
    {
        const req = try rpc.requestOpen(alloc, "not a valid id!");
        defer alloc.free(req);
        const reply = try exchange(path, alloc, req);
        defer alloc.free(reply);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = try rpc.parseReply(arena.allocator(), reply);
        try std.testing.expect(!parsed.ok);
        try std.testing.expectEqualStrings("InvalidRequest", parsed.code.?);
    }
}
