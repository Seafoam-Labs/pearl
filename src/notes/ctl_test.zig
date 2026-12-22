//! Control v1 loopback checks for the notes operations, spool transfers and
//! server error passthrough. The fake handler stands in for Manager.control()
//! so these run without an Aqueous session.
const std = @import("std");
const glib = @import("glib2");
const protocol = @import("../cli/protocol.zig");
const server_mod = @import("../cli/server.zig");
const notes_cli = @import("../cli/notes.zig");
const spool = @import("spool.zig");
const model = @import("model.zig");
const wire = @import("../aqueous/transport.zig");

const session = "0123456789abcdef0123456789abcdef";

const Fake = struct {
    runtime: []const u8,
    session: [32]u8,
    io: std.Io,
    locked: bool = false,
    saw_text: bool = false,
    last_text: [256]u8 = undefined,
    last_text_len: usize = 0,
    last_color: [16]u8 = undefined,
    last_color_len: usize = 0,
    last_output: [64]u8 = undefined,
    last_output_len: usize = 0,
    last_import: [256]u8 = undefined,
    last_import_len: usize = 0,
    open_called: bool = false,
    board_called: bool = false,
    handler_calls: usize = 0,

    fn copy(dst: []u8, text: []const u8) usize {
        const n = @min(dst.len, text.len);
        @memcpy(dst[0..n], text[0..n]);
        return n;
    }

    fn handle(context: *anyopaque, request: protocol.Request, alloc: std.mem.Allocator) anyerror![]const u8 {
        const self: *Fake = @ptrCast(@alignCast(context));
        self.handler_calls += 1;
        switch (request.op) {
            .notes_status => return std.fmt.allocPrint(alloc, "{{\"available\":true,\"locked\":{s},\"store\":{s}}}", .{ if (self.locked) "true" else "false", try std.json.Stringify.valueAlloc(alloc, self.runtime, .{}) }),
            .notes_new => {
                self.saw_text = false;
                self.last_text_len = 0;
                if (request.text) |text| {
                    if (std.mem.eql(u8, text, "huge")) {
                        const huge: [9000]u8 = @splat('x');
                        return std.fmt.allocPrint(alloc, "\"{s}\"", .{huge[0..]});
                    }
                    self.saw_text = true;
                    self.last_text_len = copy(&self.last_text, text);
                }
                if (request.blob) |token| {
                    const bytes = try spool.readAndConsume(alloc, self.io, self.runtime, &self.session, token, model.max_body_bytes);
                    self.saw_text = true;
                    self.last_text_len = copy(&self.last_text, bytes);
                }
                self.last_color_len = copy(&self.last_color, request.color orelse "yellow");
                self.last_output_len = copy(&self.last_output, request.output orelse "");
                return std.json.Stringify.valueAlloc(alloc, .{ .id = "note1", .summary = .{ .total = 1, .pinned = 0, .reminders = 0, .next_due = @as(?i64, null), .warning = false } }, .{ .emit_null_optional_fields = false });
            },
            .notes_open => {
                self.open_called = true;
                if (request.note_id) |id| {
                    if (std.mem.eql(u8, id, "missing")) return error.NoteNotFound;
                    if (std.mem.eql(u8, id, "boom")) return error.Unexpected;
                }
                return "{}";
            },
            .notes_board => {
                self.board_called = true;
                return "{}";
            },
            .notes_import => {
                const bytes = try spool.readAndConsume(alloc, self.io, self.runtime, &self.session, request.blob.?, model.max_export_bytes);
                if (std.mem.eql(u8, bytes, "busy")) return error.NotesBusy;
                if (std.mem.eql(u8, bytes, "big")) return error.BodyTooLong;
                self.last_import_len = copy(&self.last_import, bytes);
                return std.json.Stringify.valueAlloc(alloc, .{ .added = 1, .total = 1, .written_images = 0 }, .{});
            },
            else => return error.Unsupported,
        }
    }

    fn quit(_: *anyopaque) void {}
};

const WaitState = struct { loop: *glib.MainLoop, timed_out: bool = false };
fn timeoutCb(context: ?*anyopaque) callconv(.c) c_int {
    const state: *WaitState = @ptrCast(@alignCast(context.?));
    state.timed_out = true;
    state.loop.quit();
    return 0;
}

const TestClient = struct {
    alloc: std.mem.Allocator,
    loop: *glib.MainLoop,
    frame: []const u8,
    transport: wire.Transport = undefined,
    reply: ?[]u8 = null,
    err: ?anyerror = null,
    done: bool = false,

    fn finish(self: *TestClient) void {
        if (self.done) return;
        self.done = true;
        self.loop.quit();
    }
    fn event(context: *anyopaque, value: wire.Event) void {
        const self: *TestClient = @ptrCast(@alignCast(context));
        switch (value) {
            .connected => self.transport.send(self.frame) catch |err| {
                self.err = err;
                self.finish();
            },
            .frame => |bytes| {
                self.reply = self.alloc.dupe(u8, bytes) catch null;
                self.finish();
            },
            .failed => |err| {
                self.err = err;
                self.finish();
            },
            .sent => {},
        }
    }
};

fn exchange(alloc: std.mem.Allocator, runtime: []const u8, req: protocol.Request) !notes_cli.ControlReply {
    const path = try protocol.endpoint(alloc, runtime, session);
    const payload = try std.json.Stringify.valueAlloc(alloc, req, .{ .emit_null_optional_fields = false });
    const frame = try std.fmt.allocPrint(alloc, "{s}\n", .{payload});
    const loop = glib.MainLoop.new(null, 0);
    defer loop.unref();
    var wait: WaitState = .{ .loop = loop };
    const source = glib.timeoutAdd(2000, timeoutCb, &wait);
    var client: TestClient = .{ .alloc = alloc, .loop = loop, .frame = frame };
    client.transport = wire.Transport.init(&client, TestClient.event);
    defer client.transport.deinit();
    client.transport.open(path) catch |err| return err;
    loop.run();
    if (source != 0) _ = glib.Source.remove(source);
    if (wait.timed_out) return error.Timeout;
    if (client.reply) |reply| return notes_cli.parseControlReply(alloc, reply);
    if (client.err) |err| return err;
    return error.EmptyReply;
}

fn mkRequest(display: []const u8, op: protocol.Op) protocol.Request {
    return .{ .op = op, .session = session, .display = display };
}

test "notes control ops validate requests, keep domain errors and consume spool blobs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const t = std.testing;
    var root_buf: [96]u8 = undefined;
    const root = try std.mem.printSentinel(&root_buf, "/tmp/opencode/notes-ctl-{d}", .{std.os.linux.getpid()}, 0);
    try t.expect(glib.mkdirWithParents(root.ptr, 0o700) == 0);
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const runtime = std.mem.span(root.ptr);
    const display = try protocol.displayPath(alloc, runtime, "wayland-1");
    var fake: Fake = .{ .runtime = runtime, .session = session[0..32].*, .io = io };
    var server = try server_mod.Server.init(runtime, session, "wayland-1", &fake, Fake.handle, Fake.quit);
    defer server.deinit();
    try server.start();

    // Status stays answerable and reports locked state without an error.
    const status_req = mkRequest(display, .notes_status);
    const status_reply = try exchange(alloc, runtime, status_req);
    try t.expect(status_reply.ok);
    const status_val = try std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, status_reply.result.?, .{}), .{});
    const status = try notes_cli.parseStatus(status_val);
    try t.expect(status.available and !status.locked);
    try t.expectEqualStrings(runtime, status.store.?);
    fake.locked = true;
    const locked_reply = try exchange(alloc, runtime, status_req);
    const locked_val = try std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, locked_reply.result.?, .{}), .{});
    try t.expect((try notes_cli.parseStatus(locked_val)).locked);
    fake.locked = false;

    // Session/display mismatches are rejected before the handler.
    const before = fake.handler_calls;
    var wrong_session = mkRequest(display, .notes_status);
    wrong_session.session = "ffffffffffffffffffffffffffffffff";
    const stale = try exchange(alloc, runtime, wrong_session);
    try t.expect(!stale.ok);
    try t.expectEqualStrings("StaleSession", stale.code.?);
    var wrong_display = mkRequest(display, .notes_status);
    wrong_display.display = "/run/user/1/other-wayland";
    const mismatch = try exchange(alloc, runtime, wrong_display);
    try t.expect(!mismatch.ok);
    try t.expectEqualStrings("DisplayMismatch", mismatch.code.?);
    try t.expectEqual(before, fake.handler_calls);

    // Inline new carries text/color/output and returns the result directly.
    var new_req = mkRequest(display, .notes_new);
    new_req.text = "hello";
    new_req.color = "pink";
    new_req.output = "DP-1";
    const created = try exchange(alloc, runtime, new_req);
    try t.expect(created.ok);
    try t.expectEqualStrings("note1", created.result.?.object.get("id").?.string);
    try t.expect(fake.saw_text);
    try t.expectEqualStrings("hello", fake.last_text[0..fake.last_text_len]);
    try t.expectEqualStrings("pink", fake.last_color[0..fake.last_color_len]);
    try t.expectEqualStrings("DP-1", fake.last_output[0..fake.last_output_len]);

    // Validation failures reject before the handler.
    const valid_before = fake.handler_calls;
    var both = mkRequest(display, .notes_new);
    both.text = "a";
    both.blob = "0123456789abcdef0123456789abcdef";
    const invalid_both = try exchange(alloc, runtime, both);
    try t.expectEqualStrings("InvalidRequest", invalid_both.code.?);
    var bad_token = mkRequest(display, .notes_import);
    bad_token.blob = "../0123456789abcdef0123456789abcd";
    try t.expectEqualStrings("InvalidRequest", (try exchange(alloc, runtime, bad_token)).code.?);
    var bad_open = mkRequest(display, .notes_open);
    bad_open.note_id = "bad/id";
    try t.expectEqualStrings("InvalidRequest", (try exchange(alloc, runtime, bad_open)).code.?);
    var extra = mkRequest(display, .notes_board);
    extra.output = "DP-1";
    try t.expectEqualStrings("InvalidRequest", (try exchange(alloc, runtime, extra)).code.?);
    try t.expectEqual(valid_before, fake.handler_calls);

    // Open existence/domain errors and generic error mapping.
    var open_req = mkRequest(display, .notes_open);
    open_req.note_id = "note123";
    const opened = try exchange(alloc, runtime, open_req);
    try t.expect(opened.ok);
    try t.expectEqualStrings("{}", try std.json.Stringify.valueAlloc(alloc, opened.result.?, .{}));
    open_req.note_id = "missing";
    try t.expectEqualStrings("NoteNotFound", (try exchange(alloc, runtime, open_req)).code.?);
    open_req.note_id = "boom";
    try t.expectEqualStrings("Internal", (try exchange(alloc, runtime, open_req)).code.?);
    const board_reply = try exchange(alloc, runtime, mkRequest(display, .notes_board));
    try t.expect(board_reply.ok);
    try t.expect(fake.board_called);

    // Oversized replies are replaced with ResponseTooLarge.
    var huge = mkRequest(display, .notes_new);
    huge.text = "huge";
    const huge_reply = try exchange(alloc, runtime, huge);
    try t.expect(!huge_reply.ok);
    try t.expectEqualStrings("ResponseTooLarge", huge_reply.code.?);

    // Staged blobs travel by token, are consumed once and unlinked, and domain
    // errors from the handler reach the client with their own code.
    const import_token = "11111111111111111111111111111111";
    const staged = try spool.stage(alloc, io, runtime, session, import_token, "payload");
    var import_req = mkRequest(display, .notes_import);
    import_req.blob = import_token;
    const imported = try exchange(alloc, runtime, import_req);
    try t.expect(imported.ok);
    try t.expectEqual(@as(i64, 1), imported.result.?.object.get("added").?.integer);
    try t.expectEqualStrings("payload", fake.last_import[0..fake.last_import_len]);
    try t.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, staged, .{}));
    const consumed = try exchange(alloc, runtime, import_req);
    try t.expectEqualStrings("StaleTransfer", consumed.code.?);

    const busy_token = "22222222222222222222222222222222";
    const busy_path = try spool.stage(alloc, io, runtime, session, busy_token, "busy");
    import_req.blob = busy_token;
    try t.expectEqualStrings("NotesBusy", (try exchange(alloc, runtime, import_req)).code.?);
    try t.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, busy_path, .{}));
    const big_token = "33333333333333333333333333333333";
    const big_path = try spool.stage(alloc, io, runtime, session, big_token, "big");
    import_req.blob = big_token;
    try t.expectEqualStrings("BodyTooLong", (try exchange(alloc, runtime, import_req)).code.?);
    try t.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, big_path, .{}));

    // Larger new bodies also travel through a one-shot staged blob.
    const text_token = "44444444444444444444444444444444";
    _ = try spool.stage(alloc, io, runtime, session, text_token, "staged body");
    var staged_new = mkRequest(display, .notes_new);
    staged_new.blob = text_token;
    const staged_reply = try exchange(alloc, runtime, staged_new);
    try t.expect(staged_reply.ok);
    try t.expectEqualStrings("staged body", fake.last_text[0..fake.last_text_len]);
}
