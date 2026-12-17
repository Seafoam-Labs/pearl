//! GIO system-bus client shared by the app and the CLI.
//!
//! Provides typed envelope parsing on top of GDBus calls, a long-lived async
//! client with signal subscriptions and a name-owner watch, and simple
//! synchronous helpers for the CLI.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const wire = @import("wire");

pub const bus_name = "org.devario.Kelpie1";
pub const object_path = "/org/devario/Kelpie1";
pub const interface_name = "org.devario.Kelpie1";

pub const Timeouts = struct {
    /// Cache-only methods and enqueue operations.
    cache_ms: u32 = 5_000,
    /// Network-backed methods (daemon HTTP timeout plus one clock retry).
    network_ms: u32 = 45_000,
};

pub const default_timeouts: Timeouts = .{};

pub const TransportError = enum {
    unavailable,
    timeout,
    failed,
    invalid_reply,
    out_of_memory,
};

pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        daemon_error: wire.ErrorInfo,
        transport: TransportError,
    };
}

pub const RawOutcome = union(enum) {
    ok: []u8,
    transport: TransportError,
};

pub fn stringVariant(allocator: std.mem.Allocator, text: []const u8) !*glib.Variant {
    const z = try allocator.dupeSentinel(u8, text, 0);
    defer allocator.free(z);
    return glib.Variant.newString(z.ptr);
}

pub fn tuple(children: []const *glib.Variant) *glib.Variant {
    return glib.Variant.newTuple(children.ptr, children.len);
}

pub fn connectSystem() ?*gio.DBusConnection {
    var err: ?*glib.Error = null;
    const conn = gio.busGetSync(.system, null, &err) orelse {
        if (err) |e| e.free();
        return null;
    };
    if (err) |e| e.free();
    conn.setExitOnClose(0);
    return conn;
}

fn classifyError(err: *glib.Error) TransportError {
    const domain = gio.DBusError.quark();
    const codes = [_]struct { code: gio.DBusError, kind: TransportError }{
        .{ .code = .service_unknown, .kind = .unavailable },
        .{ .code = .name_has_no_owner, .kind = .unavailable },
        .{ .code = .no_server, .kind = .unavailable },
        .{ .code = .disconnected, .kind = .unavailable },
        .{ .code = .no_reply, .kind = .timeout },
        .{ .code = .timeout, .kind = .timeout },
        .{ .code = .timed_out, .kind = .timeout },
    };
    for (codes) |entry| {
        if (glib.Error.matches(err, domain, @intFromEnum(entry.code)) != 0) return entry.kind;
    }
    if (gio.DBusError.isRemoteError(err) != 0) {
        const remote = gio.DBusError.getRemoteError(err);
        if (remote) |name_z| {
            defer glib.free(name_z);
            const name = std.mem.span(name_z);
            if (std.mem.indexOf(u8, name, "ServiceUnknown") != null or
                std.mem.indexOf(u8, name, "NameHasNoOwner") != null or
                std.mem.indexOf(u8, name, "Disconnected") != null) return .unavailable;
            if (std.mem.indexOf(u8, name, "NoReply") != null or
                std.mem.indexOf(u8, name, "Timeout") != null) return .timeout;
        }
        return .failed;
    }
    return .failed;
}

/// Perform a synchronous method call and return the raw JSON envelope string.
/// Takes care of ref-sinking a floating params variant for the call duration.
pub fn callRawSync(
    allocator: std.mem.Allocator,
    conn: *gio.DBusConnection,
    method: [:0]const u8,
    params: ?*glib.Variant,
    timeout_ms: u32,
) RawOutcome {
    if (params) |p| {
        _ = p.refSink();
    }
    defer if (params) |p| p.unref();
    var err: ?*glib.Error = null;
    const reply = conn.callSync(
        bus_name,
        object_path,
        interface_name,
        method,
        params,
        null,
        .{ .no_auto_start = false },
        @intCast(timeout_ms),
        null,
        &err,
    );
    if (err) |e| {
        const kind = classifyError(e);
        e.free();
        return .{ .transport = kind };
    }
    const reply_v = reply orelse return .{ .transport = .failed };
    defer reply_v.unref();
    if (reply_v.nChildren() < 1) return .{ .transport = .invalid_reply };
    const child = reply_v.getChildValue(0);
    defer child.unref();
    if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "s")) return .{ .transport = .invalid_reply };
    var len: usize = 0;
    const ptr = child.getString(&len);
    const text = allocator.dupe(u8, ptr[0..len]) catch return .{ .transport = .out_of_memory };
    return .{ .ok = text };
}

pub fn callSync(
    comptime T: type,
    allocator: std.mem.Allocator,
    conn: *gio.DBusConnection,
    method: [:0]const u8,
    params: ?*glib.Variant,
    timeout_ms: u32,
) Outcome(T) {
    const raw = callRawSync(allocator, conn, method, params, timeout_ms);
    const text = switch (raw) {
        .ok => |value| value,
        .transport => |kind| return .{ .transport = kind },
    };
    defer allocator.free(text);
    const parsed = wire.parseDbusReply(T, allocator, text) catch |err| return .{
        .transport = if (err == error.OutOfMemory) .out_of_memory else .invalid_reply,
    };
    return switch (parsed) {
        .ok => |value| .{ .ok = value },
        .failure => |info| .{ .daemon_error = info },
    };
}

// ------------------------------------------------------------- async client

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    /// Called when the service name owner appears (true) or vanishes (false).
    availability_changed: ?*const fn (?*anyopaque, bool) void = null,
    /// Called for each subscribed signal; parameters are borrowed for the call.
    signal_received: ?*const fn (?*anyopaque, []const u8, *glib.Variant) void = null,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    callbacks: Callbacks,
    connection: ?*gio.DBusConnection = null,
    cancellable: ?*gio.Cancellable = null,
    watcher_id: c_uint = 0,
    subscription_id: c_uint = 0,
    running: bool = false,
    available: bool = false,

    pub fn init(allocator: std.mem.Allocator, callbacks: Callbacks) Client {
        return .{ .allocator = allocator, .callbacks = callbacks };
    }

    pub fn start(self: *Client) void {
        if (self.running) return;
        self.running = true;
        self.cancellable = gio.Cancellable.new();
        gio.busGet(.system, self.cancellable, busConnected, self);
    }

    pub fn stop(self: *Client) void {
        if (!self.running) return;
        self.running = false;
        self.available = false;
        if (self.watcher_id != 0) {
            gio.busUnwatchName(self.watcher_id);
            self.watcher_id = 0;
        }
        if (self.connection) |conn| {
            if (self.subscription_id != 0) {
                conn.signalUnsubscribe(self.subscription_id);
                self.subscription_id = 0;
            }
            conn.unref();
            self.connection = null;
        }
        if (self.cancellable) |cancel| {
            cancel.cancel();
            cancel.unref();
            self.cancellable = null;
        }
    }

    pub fn isAvailable(self: *const Client) bool {
        return self.available;
    }

    fn busConnected(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Client = @ptrCast(@alignCast(data.?));
        var err: ?*glib.Error = null;
        const conn = gio.busGetFinish(result, &err);
        if (err) |e| e.free();
        if (!self.running) {
            if (conn) |c| c.unref();
            return;
        }
        if (conn) |c| {
            self.connection = c;
            c.setExitOnClose(0);
            self.watcher_id = gio.busWatchNameOnConnection(
                c,
                bus_name,
                .{},
                nameAppeared,
                nameVanished,
                self,
                null,
            );
        } else {
            if (self.callbacks.availability_changed) |cb| cb(self.callbacks.context, false);
        }
    }

    fn nameAppeared(
        conn: *gio.DBusConnection,
        _: [*:0]const u8,
        _: [*:0]const u8,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Client = @ptrCast(@alignCast(data.?));
        if (!self.running) return;
        if (self.subscription_id == 0) {
            self.subscription_id = conn.signalSubscribe(
                bus_name,
                interface_name,
                null,
                object_path,
                null,
                gio.DBusSignalFlags.flags_none,
                signalReceived,
                self,
                null,
            );
        }
        if (!self.available) {
            self.available = true;
            if (self.callbacks.availability_changed) |cb| cb(self.callbacks.context, true);
        }
    }

    fn nameVanished(
        conn: *gio.DBusConnection,
        _: [*:0]const u8,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Client = @ptrCast(@alignCast(data.?));
        if (!self.running) return;
        if (self.subscription_id != 0) {
            conn.signalUnsubscribe(self.subscription_id);
            self.subscription_id = 0;
        }
        if (self.available) {
            self.available = false;
            if (self.callbacks.availability_changed) |cb| cb(self.callbacks.context, false);
        }
    }

    fn signalReceived(
        _: *gio.DBusConnection,
        _: ?[*:0]const u8,
        _: [*:0]const u8,
        _: [*:0]const u8,
        signal_name: [*:0]const u8,
        params: *glib.Variant,
        data: ?*anyopaque,
    ) callconv(.c) void {
        const self: *Client = @ptrCast(@alignCast(data.?));
        if (!self.running) return;
        if (self.callbacks.signal_received) |cb| {
            cb(self.callbacks.context, std.mem.span(signal_name), params);
        }
    }

    fn Job(comptime T: type) type {
        return struct {
            connection: *gio.DBusConnection,
            token: u64,
            context: ?*anyopaque,
            callback: *const fn (?*anyopaque, u64, Outcome(T)) void,
            arena: std.heap.ArenaAllocator,

            fn finished(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
                const job: *@This() = @ptrCast(@alignCast(data.?));
                defer {
                    job.connection.unref();
                    job.arena.deinit();
                    std.heap.c_allocator.destroy(job);
                }
                var err: ?*glib.Error = null;
                const reply = job.connection.callFinish(result, &err);
                if (err) |e| {
                    const kind = classifyError(e);
                    e.free();
                    job.callback(job.context, job.token, .{ .transport = kind });
                    return;
                }
                const reply_v = reply orelse {
                    job.callback(job.context, job.token, .{ .transport = .failed });
                    return;
                };
                defer reply_v.unref();
                if (reply_v.nChildren() < 1) {
                    job.callback(job.context, job.token, .{ .transport = .invalid_reply });
                    return;
                }
                const child = reply_v.getChildValue(0);
                defer child.unref();
                if (!std.mem.eql(u8, std.mem.span(child.getTypeString()), "s")) {
                    job.callback(job.context, job.token, .{ .transport = .invalid_reply });
                    return;
                }
                var len: usize = 0;
                const ptr = child.getString(&len);
                const parsed = wire.parseDbusReply(T, job.arena.allocator(), ptr[0..len]) catch |parse_err| {
                    job.callback(job.context, job.token, .{
                        .transport = if (parse_err == error.OutOfMemory) .out_of_memory else .invalid_reply,
                    });
                    return;
                };
                switch (parsed) {
                    .ok => |value| job.callback(job.context, job.token, .{ .ok = value }),
                    .failure => |info| job.callback(job.context, job.token, .{ .daemon_error = info }),
                }
            }
        };
    }

    /// Issue an async method call; returns false when the service is not
    /// currently available. The callback receives owned data valid only for
    /// the duration of the call.
    pub fn callAsync(
        comptime T: type,
        self: *Client,
        method: [:0]const u8,
        params: ?*glib.Variant,
        timeout_ms: u32,
        token: u64,
        context: ?*anyopaque,
        callback: *const fn (?*anyopaque, u64, Outcome(T)) void,
    ) bool {
        const conn = self.connection orelse return false;
        if (!self.available or !self.running) return false;
        const cancel = self.cancellable orelse return false;
        const JobT = Job(T);
        const job = std.heap.c_allocator.create(JobT) catch return false;
        job.* = .{
            .connection = conn,
            .token = token,
            .context = context,
            .callback = callback,
            .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
        };
        conn.ref();
        if (params) |p| _ = p.refSink();
        defer if (params) |p| p.unref();
        conn.call(
            bus_name,
            object_path,
            interface_name,
            method,
            params,
            null,
            .{ .no_auto_start = false },
            @intCast(timeout_ms),
            cancel,
            JobT.finished,
            job,
        );
        return true;
    }
};

test "async client call path type-checks when unavailable" {
    var client = Client.init(std.testing.allocator, .{});
    const Callback = struct {
        fn done(_: ?*anyopaque, _: u64, _: Outcome(wire.EmptyResult)) void {}
    };
    try std.testing.expect(!client.callAsync(
        wire.EmptyResult,
        "GetStatus",
        null,
        1_000,
        1,
        null,
        Callback.done,
    ));
    try std.testing.expect(!client.isAvailable());
    client.stop();
    // Reference the lifecycle entry points so they are analyzed without a bus.
    _ = &Client.start;
    _ = &Client.stop;
}

test "shared envelope parsing splits typed results from daemon errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = try wire.parseDbusReply(
        wire.EmptyResult,
        a,
        "{\"ok\":true,\"result\":{}}",
    );
    try std.testing.expect(ok == .ok);
    const failed = try wire.parseDbusReply(
        wire.EmptyResult,
        a,
        "{\"ok\":false,\"error\":{\"code\":\"OFFLINE\",\"message\":\"offline\",\"retry_after\":5}}",
    );
    try std.testing.expect(failed == .failure);
    try std.testing.expectEqualStrings("OFFLINE", failed.failure.code);
    try std.testing.expectEqual(@as(?u32, 5), failed.failure.retry_after);
    try std.testing.expectError(error.InvalidResponse, wire.parseDbusReply(
        wire.EmptyResult,
        a,
        "not json",
    ));
}
