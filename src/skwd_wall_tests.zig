//! Real Unix-socket tests for the skwd-wall-v2 supervisor, client and manifest
//! publication. A tiny in-process fake daemon stands in for skwd-walld; no
//! external daemon, compositor or GTK display is required.
const std = @import("std");
const glib = @import("glib2");
const linux = std.os.linux;
const background = @import("config/background_policy.zig");
const prefs_model = @import("config/preferences.zig");
const supervisor_mod = @import("config/skwd_wall_background.zig");
const manifest = @import("config/skwd_wall_manifest.zig");
const still_policy = @import("config/skwd_wall_still.zig");
const a = std.heap.c_allocator;

const SocketAddress = extern struct { family: u16, path: [108]u8 };

const tiny_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

fn writeFile(path: []const u8, bytes: []const u8) !void {
    const z = try a.dupeSentinel(u8, path, 0);
    defer a.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) return error.WriteFailed;
    defer _ = std.c.close(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + offset, bytes.len - offset);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        offset += @intCast(n);
    }
}

fn fileExists(path: []const u8) bool {
    const z = a.dupeSentinel(u8, path, 0) catch return false;
    defer a.free(z);
    return glib.fileTest(z, .{ .is_regular = true }) != 0;
}

fn waitEffective(sup: *supervisor_mod.Supervisor, wanted: background.Renderer, timeout_ms: usize) bool {
    var waited: usize = 0;
    while (waited <= timeout_ms) : (waited += 25) {
        if (sup.effective() == wanted) return true;
        glib.usleep(25_000);
    }
    return sup.effective() == wanted;
}

fn waitFile(path: []const u8, timeout_ms: usize) bool {
    var waited: usize = 0;
    while (waited <= timeout_ms) : (waited += 25) {
        if (fileExists(path)) return true;
        glib.usleep(25_000);
    }
    return fileExists(path);
}

fn waitGone(path: []const u8, timeout_ms: usize) bool {
    var waited: usize = 0;
    while (waited <= timeout_ms) : (waited += 25) {
        if (!fileExists(path)) return true;
        glib.usleep(25_000);
    }
    return !fileExists(path);
}

const Fake = struct {
    fd: c_int,
    path: [:0]const u8,
    png_path: []const u8,
    stop: std.atomic.Value(bool) = .init(false),
    active_fd: std.atomic.Value(i32) = .init(-1),
    connections: std.atomic.Value(usize) = .init(0),
    statuses: std.atomic.Value(usize) = .init(0),
    subscribes: std.atomic.Value(usize) = .init(0),
    applies: std.atomic.Value(usize) = .init(0),
    outputs_calls: std.atomic.Value(usize) = .init(0),
    lists: std.atomic.Value(usize) = .init(0),
    last_apply_mutex: glib.Mutex = .{ .f_p = null },
    last_apply: [1024]u8 = undefined,
    last_apply_len: usize = 0,
    thread: ?std.Thread = null,

    fn start(self: *Fake) !void {
        _ = std.c.unlink(self.path.ptr);
        const fd = std.c.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);
        var addr = SocketAddress{ .family = linux.AF.UNIX, .path = undefined };
        @memset(&addr.path, 0);
        @memcpy(addr.path[0..self.path.len], self.path);
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(SocketAddress)) != 0) return error.BindFailed;
        if (std.c.listen(fd, 8) != 0) return error.ListenFailed;
        self.fd = fd;
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    fn stopAndJoin(self: *Fake) void {
        self.stop.store(true, .release);
        const active = self.active_fd.load(.acquire);
        if (active >= 0) _ = std.c.shutdown(active, linux.SHUT.RDWR);
        _ = std.c.shutdown(self.fd, linux.SHUT.RDWR);
        if (self.thread) |handle| {
            handle.join();
            self.thread = null;
        }
        _ = std.c.close(self.fd);
        self.active_fd.store(-1, .release);
        _ = std.c.unlink(self.path.ptr);
    }

    fn threadMain(self: *Fake) void {
        while (!self.stop.load(.acquire)) {
            var fds = [_]std.c.pollfd{.{ .fd = self.fd, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&fds, fds.len, 50);
            if (ready <= 0) continue;
            if (fds[0].revents & std.c.POLL.IN == 0) continue;
            const conn = std.c.accept(self.fd, null, null);
            if (conn < 0) continue;
            self.active_fd.store(conn, .release);
            _ = self.connections.fetchAdd(1, .monotonic);
            self.serve(conn);
            self.active_fd.store(-1, .release);
            _ = std.c.close(conn);
        }
    }

    fn serve(self: *Fake, conn: c_int) void {
        var buffer: [8192]u8 = undefined;
        var used: usize = 0;
        while (!self.stop.load(.acquire)) {
            var fds = [_]std.c.pollfd{.{ .fd = conn, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&fds, fds.len, 50);
            if (ready <= 0) continue;
            if (fds[0].revents & (std.c.POLL.ERR | std.c.POLL.NVAL) != 0) return;
            const n = std.c.read(conn, buffer[used..].ptr, buffer.len - used);
            if (n == 0) return;
            if (n < 0) {
                if (std.posix.errno(n) == .INTR) continue;
                return;
            }
            used += @intCast(n);
            while (std.mem.indexOfScalar(u8, buffer[0..used], '\n')) |end| {
                const line = buffer[0..end];
                self.respond(conn, line);
                const consume = end + 1;
                std.mem.copyForwards(u8, buffer[0 .. used - consume], buffer[consume..used]);
                used -= consume;
                if (used == 0) break;
            }
            if (used == buffer.len) used = 0;
        }
    }

    fn sendAll(conn: c_int, bytes: []const u8) void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = std.c.write(conn, bytes.ptr + offset, bytes.len - offset);
            if (n < 0) {
                if (std.posix.errno(n) == .INTR) continue;
                return;
            }
            if (n == 0) return;
            offset += @intCast(n);
        }
    }

    fn respond(self: *Fake, conn: c_int, line: []const u8) void {
        const method_marker = "\"method\":\"";
        const method_start = std.mem.indexOf(u8, line, method_marker) orelse return;
        const after_method = line[method_start + method_marker.len ..];
        const method_end = std.mem.indexOfScalar(u8, after_method, '"') orelse return;
        const method = after_method[0..method_end];
        const id_marker = "\"id\":";
        const id_start = std.mem.indexOf(u8, line, id_marker) orelse return;
        const after_id = line[id_start + id_marker.len ..];
        var id_len: usize = 0;
        while (id_len < after_id.len and std.ascii.isDigit(after_id[id_len])) : (id_len += 1) {}
        if (id_len == 0) return;
        const id = std.fmt.parseInt(u64, after_id[0..id_len], 10) catch return;

        var response: [2048]u8 = undefined;
        const text: []const u8 = if (std.mem.eql(u8, method, "status")) blk: {
            _ = self.statuses.fetchAdd(1, .monotonic);
            break :blk std.fmt.bufPrint(&response, "{{\"id\":{d},\"result\":{{\"protocol\":{{\"name\":\"skwd-wall\",\"version\":1}},\"service\":{{\"component\":\"skwd-walld\"}},\"version\":\"fake-1\",\"capabilities\":[\"wall.list\"]}}}}\n", .{id}) catch return;
        } else if (std.mem.eql(u8, method, "subscribe")) blk: {
            _ = self.subscribes.fetchAdd(1, .monotonic);
            break :blk std.fmt.bufPrint(&response, "{{\"id\":{d},\"result\":{{}}}}\n", .{id}) catch return;
        } else if (std.mem.eql(u8, method, "wall.outputs")) blk: {
            _ = self.outputs_calls.fetchAdd(1, .monotonic);
            break :blk std.fmt.bufPrint(&response, "{{\"id\":{d},\"result\":{{\"outputs\":[{{\"name\":\"DP-1\",\"target\":\"DP-1\",\"connected\":true,\"current\":\"static:{s}\",\"type\":\"static\",\"path\":\"{s}\",\"fill\":\"fit\",\"width\":1920,\"height\":1080}}]}}}}\n", .{ id, self.png_path, self.png_path }) catch return;
        } else if (std.mem.eql(u8, method, "wall.list")) blk: {
            _ = self.lists.fetchAdd(1, .monotonic);
            break :blk std.fmt.bufPrint(&response, "{{\"id\":{d},\"result\":{{\"wallpapers\":[]}}}}\n", .{id}) catch return;
        } else if (std.mem.eql(u8, method, "wall.apply")) blk: {
            _ = self.applies.fetchAdd(1, .monotonic);
            const params_marker = "\"params\":";
            if (std.mem.indexOf(u8, line, params_marker)) |param_start| {
                const rest = line[param_start + params_marker.len ..];
                const end = std.mem.indexOf(u8, rest, ",\"id\":") orelse rest.len;
                glib.Mutex.lock(&self.last_apply_mutex);
                defer glib.Mutex.unlock(&self.last_apply_mutex);
                const n = @min(rest.len, @min(end, self.last_apply.len));
                @memcpy(self.last_apply[0..n], rest[0..n]);
                self.last_apply_len = n;
            }
            break :blk std.fmt.bufPrint(&response, "{{\"id\":{d},\"result\":{{}}}}\n", .{id}) catch return;
        } else blk: {
            break :blk std.fmt.bufPrint(&response, "{{\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"unknown method\"}}}}\n", .{id}) catch return;
        };
        sendAll(conn, text);
    }

    fn lastApply(self: *Fake, out: []u8) []const u8 {
        glib.Mutex.lock(&self.last_apply_mutex);
        defer glib.Mutex.unlock(&self.last_apply_mutex);
        const copy = out[0..@min(out.len, self.last_apply_len)];
        @memcpy(copy, self.last_apply[0..copy.len]);
        return copy;
    }
};

test "supervisor gates Pearl mode, applies picker items, publishes stills and falls back on daemon loss" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const root_template = try alloc.dupeSentinel(u8, "/tmp/pearl-skwd-test-XXXXXX", 0);
    if (glib.mkdtemp(root_template.ptr) == null) return error.TempUnavailable;
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer std.Io.Dir.cwd().deleteTree(threaded.io(), root_template) catch {};

    const runtime = try std.fmt.allocPrintSentinel(alloc, "{s}/runtime", .{root_template}, 0);
    const runtime_z = try alloc.dupeSentinel(u8, runtime, 0);
    if (std.c.mkdir(runtime_z.ptr, 0o700) != 0) return error.TempUnavailable;
    const socket_path = try std.fmt.allocPrintSentinel(alloc, "{s}/wall.sock", .{root_template}, 0);
    const png_path = try std.fmt.allocPrint(alloc, "{s}/wall.png", .{root_template});
    const png_size = try std.base64.standard.Decoder.calcSizeForSlice(tiny_png_b64);
    const png_bytes = try alloc.alloc(u8, png_size);
    try std.base64.standard.Decoder.decode(png_bytes, tiny_png_b64);
    try writeFile(png_path, png_bytes);

    try t.expect(glib.setenv("XDG_RUNTIME_DIR", runtime_z.ptr, 1) != 0);
    try t.expect(glib.setenv("SKWD_WALL_V2_SOCK", socket_path.ptr, 1) != 0);

    var fake: Fake = .{ .fd = -1, .path = socket_path, .png_path = png_path };
    try fake.start();
    defer fake.stopAndJoin();

    const sup = try supervisor_mod.Supervisor.create(@ptrFromInt(1), noopChanged);
    defer {
        sup.shutdown();
        a.destroy(sup);
    }

    const manifest_path = try manifest.manifestPath(alloc, runtime);
    // A stale published manifest must be removed on Pearl startup without any
    // probe, connection or still resolution.
    const stale_dir = try std.fmt.allocPrintSentinel(alloc, "{s}/pearl", .{runtime}, 0);
    _ = std.c.mkdir(stale_dir.ptr, 0o700);
    try writeFile(manifest_path, "{\"version\":1,\"outputs\":[]}");

    var pearl_prefs = prefs_model.Preferences{};
    sup.configure(pearl_prefs);
    glib.usleep(150_000);
    try t.expectEqual(@as(usize, 0), fake.connections.load(.acquire));
    try t.expectEqual(@as(usize, 0), fake.statuses.load(.acquire));
    try t.expectEqual(@as(usize, 0), fake.subscribes.load(.acquire));
    try t.expectEqual(@as(usize, 0), fake.applies.load(.acquire));
    try t.expectEqual(background.Renderer.pearl, sup.effective());
    try t.expect(!fileExists(manifest_path));
    // Publication must create $XDG_RUNTIME_DIR/pearl itself when absent.
    _ = std.c.rmdir(stale_dir.ptr);
    {
        const snap = try sup.snapshot(alloc);
        try t.expectEqual(background.Provider.pearl, snap.provider);
        try t.expectEqual(background.Availability.pearl, snap.availability);
        try t.expect(snap.item == null);
    }

    pearl_prefs.background.provider = .skwd_wall_v2;
    pearl_prefs.background.item = .{ .kind = .static, .path = png_path };
    sup.configure(pearl_prefs);
    try t.expect(waitEffective(sup, .skwd, 4000));

    var apply_buffer: [1024]u8 = undefined;
    const apply_text = fake.lastApply(&apply_buffer);
    try t.expect(std.mem.indexOf(u8, apply_text, "\"type\":\"static\"") != null);
    try t.expect(std.mem.indexOf(u8, apply_text, png_path) != null);
    try t.expect(std.mem.indexOf(u8, apply_text, "\"output\":\"*\"") != null);
    try t.expect(fake.statuses.load(.acquire) >= 1);
    try t.expect(fake.subscribes.load(.acquire) >= 1);
    try t.expect(waitFile(manifest_path, 4000));

    const current = try manifest.currentStill(alloc, runtime);
    try t.expectEqual(background.ItemKind.static, current.entry.kind);
    try t.expectEqualStrings("DP-1", current.entry.connector);
    try t.expectEqualStrings("fit", current.entry.fill);
    try t.expectEqual(@as(usize, 64), current.entry.fingerprint.len);
    try t.expect(std.mem.startsWith(u8, current.image, "\x89PNG\r\n\x1a\n"));
    try t.expect(still_policy.validStillPath(current.entry.still, try manifest.stillsDir(alloc, runtime)));
    var snap: background.Status = .{};
    var tries: usize = 0;
    while (tries < 160) : (tries += 1) {
        snap = try sup.snapshot(alloc);
        if (snap.outputs.len == 1) break;
        glib.usleep(25_000);
    }
    try t.expectEqual(background.Provider.skwd_wall_v2, snap.provider);
    try t.expectEqual(background.Availability.connected, snap.availability);
    try t.expectEqual(background.Renderer.skwd, snap.effective);
    try t.expectEqualStrings("fake-1", snap.version);
    try t.expectEqual(@as(usize, 1), snap.outputs.len);
    try t.expectEqualStrings("DP-1", snap.outputs[0].connector);
    try t.expectEqualStrings("static_original", snap.outputs[0].still_kind);
    try t.expectEqualStrings("fit", snap.outputs[0].fill);
    try t.expect(snap.applied_item != null);
    try t.expectEqualStrings(png_path, snap.applied_item.?.path);

    // Losing the daemon restores Pearl fallback and clears the publication.
    fake.stopAndJoin();
    try t.expect(waitEffective(sup, .fallback, 3000));
    try t.expect(waitGone(manifest_path, 300));
    {
        const loss_snap = try sup.snapshot(alloc);
        try t.expectEqual(background.Availability.unavailable, loss_snap.availability);
        try t.expectEqual(background.Renderer.fallback, loss_snap.effective);
    }

    // Daemon reappearance reconnects and reapplies the saved item.
    var fake2: Fake = .{ .fd = -1, .path = socket_path, .png_path = png_path };
    try fake2.start();
    defer fake2.stopAndJoin();
    try t.expect(waitEffective(sup, .skwd, 6000));
    try t.expect(fake2.applies.load(.acquire) >= 1);
    try t.expect(waitFile(manifest_path, 3000));

    // Returning to Pearl stops socket use and removes the manifest.
    pearl_prefs.background.provider = .pearl;
    sup.configure(pearl_prefs);
    try t.expect(waitEffective(sup, .pearl, 2000));
    try t.expect(waitGone(manifest_path, 2000));
}

fn noopChanged(_: *anyopaque) void {}
