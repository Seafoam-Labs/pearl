//! Session-scoped notes socket shared by the shell notes service and the
//! `pearl-notes` CLI. One bounded newline-delimited JSON request per
//! connection; replies are small and never contain note bodies.
//!
//! This complements Pearl's public control endpoint for the shell-owned
//! service. It lives beside `control.sock` under the verified session runtime
//! directory and is same-UID only.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const wire = @import("../aqueous/transport.zig");
const model = @import("model.zig");
const a = std.heap.c_allocator;

pub const max_request = 256 * 1024;
pub const max_reply = 16 * 1024;
pub const max_connections = 4;
const idle_ms: c_uint = 5000;

pub const Op = enum { ping, new, open, board, import_begin, import_chunk, import_commit };

pub const Request = struct {
    op: Op,
    text: ?[]const u8 = null,
    color: ?[]const u8 = null,
    output: ?[]const u8 = null,
    id: ?[]const u8 = null,
    data: ?[]const u8 = null,
};

pub fn endpoint(alloc: std.mem.Allocator, runtime: []const u8, session: []const u8) ![:0]u8 {
    const base = try @import("../cli/protocol.zig").endpoint(alloc, runtime, session);
    defer alloc.free(base);
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/notes.sock", .{std.fs.path.dirname(base).?}, 0);
    errdefer alloc.free(path);
    if (path.len >= 108) return error.InvalidEndpoint;
    return path;
}

pub fn parseRequest(alloc: std.mem.Allocator, bytes: []const u8) !Request {
    if (bytes.len == 0 or bytes.len > max_request or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRequest;
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{ .max_value_len = max_request }) catch return error.InvalidRequest;
    if (value != .object) return error.InvalidRequest;
    const obj = value.object;
    var it = obj.iterator();
    while (it.next()) |field| {
        const key = field.key_ptr.*;
        const known = std.mem.eql(u8, key, "v") or std.mem.eql(u8, key, "op") or std.mem.eql(u8, key, "text") or std.mem.eql(u8, key, "color") or std.mem.eql(u8, key, "output") or std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "data");
        if (!known) return error.InvalidRequest;
    }
    const version = obj.get("v") orelse return error.InvalidRequest;
    if (version != .integer or version.integer != 1) return error.Version;
    const op_value = obj.get("op") orelse return error.InvalidRequest;
    if (op_value != .string) return error.InvalidRequest;
    const op = std.meta.stringToEnum(Op, op_value.string) orelse return error.InvalidRequest;
    var r: Request = .{ .op = op };
    for ([_][]const u8{ "text", "color", "output", "id", "data" }) |name| {
        if (obj.get(name)) |v| {
            if (v == .null) continue;
            if (v != .string) return error.InvalidRequest;
            if (v.string.len > max_request) return error.InvalidRequest;
            if (std.mem.eql(u8, name, "text")) r.text = v.string else if (std.mem.eql(u8, name, "color")) r.color = v.string else if (std.mem.eql(u8, name, "output")) r.output = v.string else if (std.mem.eql(u8, name, "id")) r.id = v.string else r.data = v.string;
        }
    }
    switch (op) {
        .ping, .board, .import_begin, .import_commit => {
            if (r.text != null or r.color != null or r.output != null or r.id != null or r.data != null) return error.InvalidRequest;
        },
        .new => {
            if (r.data != null or r.id != null) return error.InvalidRequest;
            if (r.text) |text| if (text.len > model.max_body_bytes) return error.BodyTooLong;
            if (r.color) |color| _ = model.parseColor(color) catch return error.InvalidRequest;
            if (r.output) |output| if (!model.validOutput(output)) return error.InvalidRequest;
        },
        .open => {
            if (r.text != null or r.color != null or r.output != null or r.data != null) return error.InvalidRequest;
            if (r.id) |id| if (!model.validId(id)) return error.InvalidRequest;
        },
        .import_chunk => {
            if (r.text != null or r.color != null or r.output != null or r.id != null) return error.InvalidRequest;
            const data = r.data orelse return error.InvalidRequest;
            if (data.len == 0 or data.len > 96 * 1024) return error.InvalidRequest;
            _ = std.base64.standard.Decoder.calcSizeForSlice(data) catch return error.InvalidRequest;
        },
    }
    return r;
}

pub fn parseReply(alloc: std.mem.Allocator, bytes: []const u8) !struct { ok: bool, result: ?std.json.Value, code: ?[]const u8 } {
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{ .max_value_len = max_reply }) catch return error.InvalidReply;
    if (value != .object) return error.InvalidReply;
    const version = value.object.get("v") orelse return error.InvalidReply;
    if (version != .integer or version.integer != 1) return error.InvalidReply;
    const ok_value = value.object.get("ok") orelse return error.InvalidReply;
    if (ok_value != .bool) return error.InvalidReply;
    const code: ?[]const u8 = if (value.object.get("code")) |c| (if (c == .string) c.string else return error.InvalidReply) else null;
    return .{ .ok = ok_value.bool, .result = value.object.get("result"), .code = code };
}

pub const new_request = struct {
    pub fn build(alloc: std.mem.Allocator, text: ?[]const u8, color: ?[]const u8, output: ?[]const u8) ![]u8 {
        const Payload = struct { v: u32 = 1, op: Op = .new, text: ?[]const u8, color: ?[]const u8, output: ?[]const u8 };
        return std.json.Stringify.valueAlloc(alloc, Payload{ .text = text, .color = color, .output = output }, .{ .emit_null_optional_fields = false });
    }
};
pub fn requestOpen(alloc: std.mem.Allocator, id: ?[]const u8) ![]u8 {
    const Payload = struct { v: u32 = 1, op: Op = .open, id: ?[]const u8 };
    return std.json.Stringify.valueAlloc(alloc, Payload{ .id = id }, .{ .emit_null_optional_fields = false });
}
pub fn requestSimple(alloc: std.mem.Allocator, op: Op) ![]u8 {
    const Payload = struct { v: u32 = 1, op: Op };
    return std.json.Stringify.valueAlloc(alloc, Payload{ .op = op }, .{});
}
pub fn requestImportChunk(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const Payload = struct { v: u32 = 1, op: Op = .import_chunk, data: []const u8 };
    return std.json.Stringify.valueAlloc(alloc, Payload{ .data = data }, .{});
}

/// Blocking one-shot request used by the CLI. Each connection carries one
/// request and one reply; the server closes after replying.
pub fn call(path: [:0]const u8, alloc: std.mem.Allocator, request_bytes: []const u8) ![]u8 {
    if (request_bytes.len == 0 or request_bytes.len > max_request) return error.RequestTooLarge;
    if (std.mem.indexOfScalar(u8, request_bytes, '\n') != null) return error.InvalidRequest;
    var err: ?*glib.Error = null;
    defer if (err) |e| {
        e.free();
        err = null;
    };
    const socket = gio.Socket.new(.unix, .stream, .default, &err) orelse return error.Socket;
    defer {
        _ = socket.close(null);
        socket.unref();
    }
    socket.setBlocking(1);
    const address = gio.UnixSocketAddress.new(path.ptr);
    defer address.unref();
    if (socket.connect(address.as(gio.SocketAddress), null, &err) == 0) return error.Connect;
    var cred = socket.getCredentials(&err) orelse return error.Connect;
    defer cred.unref();
    if (err != null or cred.getUnixUser(&err) != std.os.linux.getuid()) return error.Connect;
    const frame = try std.fmt.allocPrint(alloc, "{s}\n", .{request_bytes});
    defer alloc.free(frame);
    var offset: usize = 0;
    while (offset < frame.len) {
        const n = socket.send(frame.ptr + offset, frame.len - offset, null, &err);
        if (n <= 0) return error.Write;
        offset += @intCast(n);
    }
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = socket.receive(&buf, buf.len, null, &err);
        if (n < 0) return error.Read;
        if (n == 0) break;
        const chunk = buf[0..@intCast(n)];
        if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
            try list.appendSlice(alloc, chunk[0..nl]);
            break;
        }
        try list.appendSlice(alloc, chunk);
        if (list.items.len > max_reply) return error.ReplyTooLarge;
    }
    if (list.items.len == 0) return error.EmptyReply;
    return list.toOwnedSlice(alloc);
}

/// Ask the running Aqueous session for its session token over a blocking
/// one-shot connection. Returns null when no session is reachable.
pub fn helloSession(alloc: std.mem.Allocator, runtime: []const u8, aqueous_socket: []const u8) ?[]const u8 {
    _ = runtime;
    if (aqueous_socket.len == 0 or aqueous_socket[0] != '/' or aqueous_socket.len >= 108) return null;
    const path = alloc.dupeSentinel(u8, aqueous_socket, 0) catch return null;
    defer alloc.free(path);
    const reply = call(path, alloc, "{\"ipc\":1,\"id\":\"1\",\"op\":\"hello\",\"params\":{}}") catch return null;
    defer alloc.free(reply);
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, reply, .{ .max_value_len = max_reply * 4 }) catch return null;
    if (value != .object) return null;
    const result = value.object.get("result") orelse return null;
    if (result != .object) return null;
    const session = result.object.get("session") orelse return null;
    if (session != .string or session.string.len != 32) return null;
    for (session.string) |c| if (!std.ascii.isHex(c)) return null;
    return session.string;
}

pub const Server = struct {
    path: [:0]const u8,
    socket: ?*gio.Socket = null,
    source: ?*glib.Source = null,
    slots: [max_connections]Slot = undefined,
    initialized: bool = false,
    context: *anyopaque,
    handle: *const fn (*anyopaque, std.mem.Allocator, Request) anyerror![]const u8,
    owns_path: bool = false,

    pub fn init(alloc: std.mem.Allocator, path: []const u8, context: *anyopaque, handle: @FieldType(Server, "handle")) !Server {
        if (path.len == 0 or path.len >= 108 or path[0] != '/') return error.InvalidEndpoint;
        _ = alloc;
        return .{ .path = try a.dupeSentinel(u8, path, 0), .context = context, .handle = handle };
    }

    pub fn start(self: *Server) !void {
        for (&self.slots) |*slot| {
            slot.* = .{ .owner = self, .wire = undefined };
            slot.wire = wire.Transport.init(slot, slotEvent);
            slot.wire.framer.limit = max_request;
        }
        self.initialized = true;
        const parent = std.fs.path.dirname(self.path).?;
        const base = std.fs.path.dirname(parent).?;
        try @import("../cli/server.zig").privateDirectory(base);
        try @import("../cli/server.zig").privateDirectory(parent);
        const file = gio.File.newForPath(self.path);
        defer file.unref();
        var err: ?*glib.Error = null;
        defer if (err) |v| v.free();
        if (file.queryInfo("standard::type,unix::uid,unix::mode", .{ .nofollow_symlinks = true }, null, &err)) |info| {
            defer info.unref();
            if (info.getAttributeUint32("unix::uid") != std.os.linux.getuid() or info.getAttributeUint32("unix::mode") & 0o170000 != 0o140000) return error.UnsafeEndpoint;
            if (file.delete(null, &err) == 0) return error.UnsafeEndpoint;
        } else if (err.?.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.not_found)) == 0) return error.UnsafeEndpoint;
        if (err) |v| {
            v.free();
            err = null;
        }
        const socket = gio.Socket.new(.unix, .stream, .default, &err) orelse return error.Socket;
        self.socket = socket;
        socket.setBlocking(0);
        const address = gio.UnixSocketAddress.new(self.path.ptr);
        defer address.unref();
        if (socket.bind(address.as(gio.SocketAddress), 0, &err) == 0) return error.Bind;
        self.owns_path = true;
        if (socket.listen(&err) == 0) return error.Listen;
        self.source = socket.createSource(.{ .in = true }, null);
        self.source.?.setCallback(@ptrCast(&accept), self, null);
        _ = self.source.?.attach(null);
    }

    pub fn deinit(self: *Server) void {
        if (self.source) |s| {
            s.destroy();
            s.unref();
        }
        if (self.initialized) for (&self.slots) |*slot| {
            slot.close();
            slot.wire.deinit();
        };
        if (self.socket) |s| {
            _ = s.close(null);
            s.unref();
        }
        if (self.owns_path) {
            const file = gio.File.newForPath(self.path);
            defer file.unref();
            _ = file.delete(null, null);
        }
        a.free(self.path);
    }

    fn accept(socket: *gio.Socket, _: glib.IOCondition, context: ?*anyopaque) callconv(.c) c_int {
        const self: *Server = @ptrCast(@alignCast(context.?));
        for (0..max_connections) |_| {
            const connection = socket.accept(null, null) orelse break;
            const target: ?*Slot = blk: {
                for (&self.slots) |*slot| if (!slot.active) break :blk slot;
                break :blk null;
            };
            if (target) |slot| {
                slot.wire.adopt(connection) catch continue;
                slot.active = true;
                slot.responding = false;
                slot.closing = false;
                slot.deadline = glib.timeoutAdd(idle_ms, expired, slot);
            } else {
                _ = connection.close(null);
                connection.unref();
            }
        }
        return 1;
    }

    fn slotEvent(context: *anyopaque, event: wire.Event) void {
        const slot: *Slot = @ptrCast(@alignCast(context));
        switch (event) {
            .connected => {},
            .sent => {
                if (slot.closing) slot.close() else slot.responding = false;
            },
            .failed => slot.close(),
            .frame => |bytes| {
                if (slot.responding) {
                    slot.close();
                    return;
                }
                slot.responding = true;
                slot.reply(bytes) catch slot.close();
            },
        }
    }

    fn expired(context: ?*anyopaque) callconv(.c) c_int {
        const slot: *Slot = @ptrCast(@alignCast(context.?));
        slot.deadline = 0;
        slot.close();
        return 0;
    }
};

const Slot = struct {
    owner: *Server,
    wire: wire.Transport,
    active: bool = false,
    responding: bool = false,
    deadline: c_uint = 0,
    closing: bool = false,

    fn close(self: *Slot) void {
        self.wire.close();
        self.active = false;
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.deadline = 0;
        self.closing = false;
    }

    fn reply(self: *Slot, bytes: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const request = parseRequest(alloc, bytes) catch |err| return self.failure(alloc, err);
        const result = self.owner.handle(self.owner.context, alloc, request) catch |err| return self.failure(alloc, err);
        self.closing = true;
        const frame = try std.fmt.allocPrint(alloc, "{{\"v\":1,\"ok\":true,\"result\":{s}}}\n", .{result});
        if (frame.len > max_reply) return self.failure(alloc, error.ResponseTooLarge);
        try self.wire.send(frame);
    }

    fn failure(self: *Slot, alloc: std.mem.Allocator, err: anyerror) !void {
        self.closing = true;
        const payload = try std.json.Stringify.valueAlloc(alloc, .{ .v = 1, .ok = false, .code = @errorName(err) }, .{});
        try self.wire.send(try std.fmt.allocPrint(alloc, "{s}\n", .{payload}));
    }
};
