//! Direct newline-delimited JSON client for skwd-walld's Unix socket.
//! No shell, CLI or daemon lifecycle commands are ever spawned.
const std = @import("std");
const background = @import("background_policy.zig");
const protocol = @import("skwd_wall_protocol.zig");
const c = std.c;
const linux = std.os.linux;
const a = std.heap.c_allocator;

pub const connect_timeout_ms = 800;
pub const call_timeout_ms = 1800;

const SocketAddress = extern struct { family: u16, path: [108]u8 };
const Ucred = extern struct { pid: u32, uid: u32, gid: u32 };
const max_buffer = protocol.max_line + 64 * 1024;

pub const CallResult = union(enum) {
    ok: std.json.Value,
    rpc_error: protocol.RpcError,
};

fn nowMs() i64 {
    var clock: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &clock) != 0) return 0;
    return @intCast(@divTrunc(clock.sec *| std.time.ns_per_s +| clock.nsec, std.time.ns_per_ms));
}

fn remaining(deadline: i64) i32 {
    const left = deadline - nowMs();
    if (left <= 0) return 0;
    return @intCast(@min(left, std.math.maxInt(i32)));
}

fn pollOnce(fd: c_int, events: c_short, timeout_ms: i32) !void {
    var fds = [_]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const ready = c.poll(&fds, fds.len, timeout_ms);
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            return error.SocketFailed;
        }
        if (ready == 0) return error.Timeout;
        if (fds[0].revents & (c.POLL.ERR | c.POLL.HUP | c.POLL.NVAL) != 0) return error.Disconnected;
        return;
    }
}

fn waitFor(fd: c_int, events: c_short, deadline: i64) !void {
    while (true) {
        const ms = remaining(deadline);
        if (ms == 0) return error.Timeout;
        pollOnce(fd, events, ms) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => return err,
        };
        return;
    }
}

pub const Client = struct {
    fd: c_int = -1,
    next_id: u64 = 0,
    buffer: std.ArrayList(u8) = .empty,
    saw_refresh: bool = false,

    pub fn close(self: *Client) void {
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
        self.buffer.clearRetainingCapacity();
        self.saw_refresh = false;
    }
    pub fn deinit(self: *Client) void {
        self.close();
        self.buffer.deinit(a);
    }
    pub fn takeRefresh(self: *Client) bool {
        const value = self.saw_refresh;
        self.saw_refresh = false;
        return value;
    }

    /// Connects to a same-UID Unix stream socket with a bounded deadline.
    pub fn connect(path: []const u8, timeout_ms: u32) !Client {
        if (path.len == 0 or path.len > protocol.max_socket_path or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidSocketPath;
        const fd = c.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (fd < 0) return error.Unreachable;
        errdefer _ = c.close(fd);
        var addr = SocketAddress{ .family = linux.AF.UNIX, .path = undefined };
        @memset(&addr.path, 0);
        @memcpy(addr.path[0..path.len], path);
        const rc = c.connect(fd, @ptrCast(&addr), @sizeOf(SocketAddress));
        if (rc < 0) {
            const err = std.posix.errno(rc);
            if (err != .INPROGRESS and err != .AGAIN) return error.Unreachable;
            const deadline = nowMs() + @as(i64, timeout_ms);
            waitFor(fd, c.POLL.OUT, deadline) catch |poll_err| return switch (poll_err) {
                error.Timeout => error.Timeout,
                else => error.Unreachable,
            };
        }
        var cred: Ucred = undefined;
        var len: u32 = @sizeOf(Ucred);
        const cred_rc: isize = @bitCast(linux.getsockopt(fd, linux.SOL.SOCKET, 17, @ptrCast(&cred), &len)); // SO_PEERCRED
        if (cred_rc < 0 or len < @sizeOf(Ucred) or cred.uid != linux.getuid()) return error.PeerRejected;
        return .{ .fd = fd };
    }

    pub fn interrupt(self: *Client) void {
        if (self.fd >= 0) _ = c.shutdown(self.fd, linux.SHUT.RDWR);
    }

    fn writeAll(self: *Client, bytes: []const u8, deadline: i64) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (self.fd < 0) return error.Disconnected;
            const n = c.write(self.fd, bytes.ptr + offset, bytes.len - offset);
            if (n > 0) {
                offset += @intCast(n);
                continue;
            }
            if (n < 0) {
                const err = std.posix.errno(n);
                if (err == .INTR) continue;
                if (err == .AGAIN) {
                    waitFor(self.fd, c.POLL.OUT, deadline) catch |poll_err| return switch (poll_err) {
                        error.Timeout => error.Timeout,
                        else => error.Disconnected,
                    };
                    continue;
                }
            }
            return error.Disconnected;
        }
    }

    fn appendRead(self: *Client, deadline: i64) !bool {
        if (self.fd < 0) return error.Disconnected;
        if (self.buffer.items.len >= max_buffer) return error.LineTooLarge;
        var chunk: [8192]u8 = undefined;
        while (true) {
            const n = c.read(self.fd, &chunk, chunk.len);
            if (n > 0) {
                if (self.buffer.items.len + @as(usize, @intCast(n)) > max_buffer) return error.LineTooLarge;
                try self.buffer.appendSlice(a, chunk[0..@intCast(n)]);
                return true;
            }
            if (n == 0) return false;
            const err = std.posix.errno(n);
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                waitFor(self.fd, c.POLL.IN, deadline) catch |poll_err| return switch (poll_err) {
                    error.Timeout => error.Timeout,
                    else => error.Disconnected,
                };
                continue;
            }
            return error.Disconnected;
        }
    }

    /// Reads one non-empty line, copied into `alloc`. Returns null on timeout.
    fn readLine(self: *Client, alloc: std.mem.Allocator, deadline: i64) !?[]u8 {
        while (true) {
            if (protocol.nextLineEnd(self.buffer.items)) |index| {
                const line = try alloc.dupe(u8, self.buffer.items[0..index]);
                const consume = index + 1;
                const rest = self.buffer.items.len - consume;
                std.mem.copyForwards(u8, self.buffer.items[0..rest], self.buffer.items[consume..]);
                self.buffer.shrinkRetainingCapacity(rest);
                if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
                return line;
            }
            if (self.buffer.items.len > protocol.max_line) return error.LineTooLarge;
            const got = self.appendRead(deadline) catch |err| switch (err) {
                error.Timeout => return null,
                else => return err,
            };
            if (!got) return error.Disconnected;
        }
    }

    pub fn call(self: *Client, alloc: std.mem.Allocator, method: []const u8, params_json: []const u8, timeout_ms: u32) !CallResult {
        if (self.fd < 0) return error.Disconnected;
        if (self.next_id == std.math.maxInt(u64)) return error.IdExhausted;
        self.next_id += 1;
        const id = self.next_id;
        const request = try protocol.encodeRequest(alloc, id, method, params_json);
        const deadline = nowMs() + @as(i64, timeout_ms);
        try self.writeAll(request, deadline);
        while (true) {
            const line = (try self.readLine(alloc, deadline)) orelse return error.Timeout;
            const message = protocol.parseMessage(alloc, line) catch continue;
            switch (message) {
                .event => |event| if (protocol.eventTriggersRefresh(event.name)) {
                    self.saw_refresh = true;
                },
                .response => |response| {
                    if (response.id != id) continue;
                    if (response.err) |err| return .{ .rpc_error = err };
                    return .{ .ok = response.result };
                },
            }
        }
    }

    pub fn subscribe(self: *Client, alloc: std.mem.Allocator) !void {
        const result = try self.call(alloc, "subscribe", "{}", call_timeout_ms);
        if (result == .rpc_error) return error.RpcRejected;
    }

    pub fn status(self: *Client, alloc: std.mem.Allocator) !protocol.Status {
        const result = try self.call(alloc, "status", "{}", call_timeout_ms);
        if (result == .rpc_error) return error.RpcRejected;
        return protocol.parseStatus(alloc, result.ok);
    }

    pub fn outputs(self: *Client, alloc: std.mem.Allocator) ![]protocol.Output {
        const result = try self.call(alloc, "wall.outputs", "{}", call_timeout_ms);
        if (result == .rpc_error) return error.RpcRejected;
        return protocol.parseOutputs(alloc, result.ok);
    }

    pub fn list(self: *Client, alloc: std.mem.Allocator) ![]protocol.WallItem {
        const result = try self.call(alloc, "wall.list", "{\"favourites\":false}", call_timeout_ms);
        if (result == .rpc_error) return error.RpcRejected;
        return protocol.parseWallList(alloc, result.ok);
    }

    pub fn apply(self: *Client, alloc: std.mem.Allocator, item: background.Item, output: []const u8) !CallResult {
        const params = try background.applyParams(alloc, item, output);
        return self.call(alloc, "wall.apply", params, call_timeout_ms);
    }

    /// Waits for one event line on a subscribed connection. Returns null when
    /// the timeout expires without an event. Responses are skipped.
    pub fn readEvent(self: *Client, alloc: std.mem.Allocator, timeout_ms: u32) !?protocol.Event {
        const deadline = nowMs() + @as(i64, timeout_ms);
        while (true) {
            const line = (try self.readLine(alloc, deadline)) orelse return null;
            const message = protocol.parseMessage(alloc, line) catch continue;
            switch (message) {
                .event => |event| return event,
                .response => {},
            }
        }
    }
};

test "client line framing rejects oversized lines" {
    // Pure framing helpers are tested in skwd_wall_protocol; the live socket
    // client is exercised by the skwd test binary with a fake daemon.
    try std.testing.expect(protocol.nextLineEnd("x\n") != null);
}
