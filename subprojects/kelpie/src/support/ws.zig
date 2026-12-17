//! Native libcurl WebSocket client for Kelpie push events.
//!
//! `parseBase`/`buildSignedUrl` are pure URL/signature helpers. `FrameAssembler`
//! implements bounded RFC 6455 frame/message reassembly over libcurl's
//! `curl_ws_recv` metadata so fragmentation rules stay testable offline.
//! `WsWorker` owns one long-lived thread and curl easy handle, performs the
//! signed `CURLOPT_CONNECT_ONLY=2L` handshake, polls the active socket, emits
//! 5-minute PING frames and posts parsed push events to the GLib main loop.
//!
//! Daemon-only module: no GTK/libpearl imports are allowed here.

const std = @import("std");
const glib = @import("glib2");
const curl = @import("kelpie_curl");
const wire = @import("wire");
const signing = @import("signing");

pub const default_ping_interval_ms: u32 = 5 * 60 * 1000;
pub const default_connect_timeout_ms: u32 = 10 * 1000;
pub const default_total_timeout_ms: u32 = 15 * 1000;
pub const max_message_bytes: usize = 64 * 1024;
pub const max_frame_bytes: usize = 128 * 1024;
pub const max_handshake_body_bytes: usize = 4096;

// Flags mirror curl/websockets.h CURLWS_* bit values; checked at compile time.
pub const flag_text: u32 = 1 << 0;
pub const flag_binary: u32 = 1 << 1;
pub const flag_cont: u32 = 1 << 2;
pub const flag_close: u32 = 1 << 3;
pub const flag_ping: u32 = 1 << 4;
pub const flag_offset: u32 = 1 << 5;
pub const flag_pong: u32 = 1 << 6;

comptime {
    if (@as(u32, @intCast(curl.CURLWS_TEXT)) != flag_text or
        @as(u32, @intCast(curl.CURLWS_BINARY)) != flag_binary or
        @as(u32, @intCast(curl.CURLWS_CONT)) != flag_cont or
        @as(u32, @intCast(curl.CURLWS_CLOSE)) != flag_close or
        @as(u32, @intCast(curl.CURLWS_PING)) != flag_ping or
        @as(u32, @intCast(curl.CURLWS_OFFSET)) != flag_offset or
        @as(u32, @intCast(curl.CURLWS_PONG)) != flag_pong)
        @compileError("CURLWS flag values changed");
}

// ------------------------------------------------------------- URL building

pub const ParsedBase = struct {
    origin: []const u8,
    signed_path: []const u8,
};

/// Parse the configured `ws_url` into origin + signed path. Only `wss://` is
/// accepted unless the QA `allow_insecure_http` override is enabled.
pub fn parseBase(ws_url: []const u8, allow_insecure_http: bool) error{InvalidWsUrl}!ParsedBase {
    if (ws_url.len == 0 or ws_url.len > 8192) return error.InvalidWsUrl;
    for (ws_url) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidWsUrl;
    const scheme_end = std.mem.indexOf(u8, ws_url, "://") orelse return error.InvalidWsUrl;
    const scheme = ws_url[0..scheme_end];
    const is_wss = std.mem.eql(u8, scheme, "wss");
    const is_ws = std.mem.eql(u8, scheme, "ws");
    if (!is_wss and !(is_ws and allow_insecure_http)) return error.InvalidWsUrl;

    const authority_start = scheme_end + 3;
    var authority_end = authority_start;
    while (authority_end < ws_url.len and ws_url[authority_end] != '/' and
        ws_url[authority_end] != '?' and ws_url[authority_end] != '#') : (authority_end += 1)
    {}
    if (authority_end == authority_start) return error.InvalidWsUrl;
    const authority = ws_url[authority_start..authority_end];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidWsUrl;
    if (ws_url.len > authority_end and (ws_url[authority_end] == '?' or ws_url[authority_end] == '#'))
        return error.InvalidWsUrl;

    const origin = ws_url[0..authority_end];
    const path = if (authority_end < ws_url.len) ws_url[authority_end..] else "/";
    if (path.len == 0 or path[0] != '/') return error.InvalidWsUrl;
    if (std.mem.indexOfAny(u8, path, "?#") != null) return error.InvalidWsUrl;
    return .{ .origin = origin, .signed_path = path };
}

/// Build a fresh signed WebSocket connect URL. The canonical query signed is
/// `{device_id, nonce, timestamp}`; `signature` is appended afterwards.
pub fn buildSignedUrl(
    allocator: std.mem.Allocator,
    base: ParsedBase,
    key_pair: signing.KeyPair,
    device_id: []const u8,
    now_unix: i64,
    clock_offset_seconds: i64,
    nonce: signing.Nonce,
) ![]u8 {
    if (!signing.validDeviceId(device_id)) return error.InvalidDeviceId;
    if (!signing.validUuidV4(&nonce)) return error.InvalidNonce;
    const timestamp = std.math.add(i64, now_unix, clock_offset_seconds) catch return error.ClockOverflow;
    var timestamp_buf: [signing.max_timestamp_len]u8 = undefined;
    const timestamp_text = signing.formatTimestamp(&timestamp_buf, timestamp);
    const nonce_text: []const u8 = &nonce;

    const signed_params = [_]signing.QueryParam{
        .{ .key = "device_id", .value = device_id },
        .{ .key = "nonce", .value = nonce_text },
        .{ .key = "timestamp", .value = timestamp_text },
    };
    const signature = try signing.requestSignatureBase64(
        allocator,
        key_pair,
        "GET",
        base.signed_path,
        &signed_params,
        "",
        timestamp_text,
        nonce_text,
    );
    var params: [4]signing.QueryParam = undefined;
    for (signed_params, 0..) |param, index| params[index] = param;
    params[3] = .{ .key = "signature", .value = &signature };

    const query = try signing.canonicalQuery(allocator, &params);
    defer allocator.free(query);
    return std.fmt.allocPrint(allocator, "{s}{s}?{s}", .{ base.origin, base.signed_path, query });
}

// --------------------------------------------------------- frame assembling

pub const AssemblerError = error{
    OutOfMemory,
    MessageTooLarge,
    FrameTooLarge,
    ProtocolError,
};

pub const Assembled = union(enum) {
    incomplete,
    ignored,
    closed,
    text: []const u8,
};

/// Bounded reassembly of libcurl's WebSocket frame chunks. libcurl delivers a
/// frame's payload in chunks (meta.offset > 0 for later chunks) and signals
/// more fragments of a text message with CURLWS_CONT. The buffer is borrowed
/// until the next frame starts.
pub const FrameAssembler = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8) = .empty,
    frame_active: bool = false,
    frame_kind: enum { none, text, ignore } = .none,
    frame_flags: u32 = 0,
    frame_bytes: usize = 0,
    in_text_message: bool = false,

    pub fn init(allocator: std.mem.Allocator) FrameAssembler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FrameAssembler) void {
        self.buffer.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn feed(
        self: *FrameAssembler,
        flags: u32,
        offset: i64,
        bytesleft: i64,
        data: []const u8,
    ) AssemblerError!Assembled {
        if (offset == 0) {
            if (self.frame_active) return error.ProtocolError;
            self.frame_active = true;
            self.frame_flags = flags;
            self.frame_bytes = 0;
            if ((flags & flag_close) != 0) {
                self.frame_kind = .ignore;
            } else if ((flags & (flag_ping | flag_pong)) != 0) {
                self.frame_kind = .ignore;
            } else if ((flags & flag_binary) != 0) {
                if (self.in_text_message) {
                    self.frame_active = false;
                    return error.ProtocolError;
                }
                self.frame_kind = .ignore;
            } else if ((flags & flag_text) != 0) {
                self.frame_kind = .text;
                if (!self.in_text_message) self.buffer.clearRetainingCapacity();
            } else if ((flags & flag_cont) != 0) {
                if (!self.in_text_message) {
                    self.frame_active = false;
                    return error.ProtocolError;
                }
                self.frame_kind = .text;
            } else {
                self.frame_kind = .ignore;
            }
        } else if (!self.frame_active) {
            return error.ProtocolError;
        }

        self.frame_bytes = std.math.add(usize, self.frame_bytes, data.len) catch return error.FrameTooLarge;
        if (self.frame_bytes > max_frame_bytes) return error.FrameTooLarge;

        if (self.frame_kind == .text) {
            if (self.buffer.items.len > max_message_bytes -| data.len) return error.MessageTooLarge;
            try self.buffer.appendSlice(self.allocator, data);
        }

        if (bytesleft > 0) return .incomplete;
        if (bytesleft < 0) return error.ProtocolError;

        self.frame_active = false;
        const completed_flags = flags;
        if ((self.frame_flags & flag_close) != 0 or (completed_flags & flag_close) != 0) return .closed;
        if (self.frame_kind != .text) return .ignored;

        const continues = (completed_flags & flag_cont) != 0;
        if (self.in_text_message) {
            if (continues) {
                return .incomplete;
            }
            self.in_text_message = false;
            return .{ .text = self.buffer.items };
        }
        if (continues) {
            self.in_text_message = true;
            return .incomplete;
        }
        return .{ .text = self.buffer.items };
    }
};

// ------------------------------------------------------------ ping schedule

pub fn pingDue(last_activity_ms: u64, now_ms: u64, interval_ms: u32) bool {
    if (interval_ms == 0) return false;
    if (now_ms < last_activity_ms) return false;
    return now_ms - last_activity_ms >= interval_ms;
}

pub fn nextPollTimeoutMs(last_activity_ms: u64, now_ms: u64, interval_ms: u32) i32 {
    // Ping disabled: block until the socket or the wake fd is ready instead of
    // spinning on a zero timeout.
    if (interval_ms == 0) return -1;
    const due_at = last_activity_ms +| @as(u64, interval_ms);
    if (now_ms >= due_at) return 0;
    const remaining = due_at - now_ms;
    return if (remaining > std.math.maxInt(i32)) std.math.maxInt(i32) else @intCast(remaining);
}

// --------------------------------------------------------------- worker API

pub const CloseReason = enum {
    requested,
    server_close,
    network,
    protocol_error,
    handshake_failed,
};

pub const SkippedKind = enum {
    invalid_event,
    unknown_event_type,
};

pub const ClosedInfo = struct {
    reason: CloseReason,
    http_status: u16 = 0,
    error_info: ?wire.ErrorInfo = null,
};

pub const Event = union(enum) {
    connected,
    ping,
    push: wire.PushEvent,
    skipped: SkippedKind,
    closed: ClosedInfo,
};

pub const Completion = struct {
    context: ?*anyopaque = null,
    function: *const fn (?*anyopaque, *Delivery) void,
};

pub const Delivery = struct {
    arena: std.heap.ArenaAllocator,
    event: Event,
    completion: Completion,

    pub fn deinit(self: *Delivery) void {
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub const Options = struct {
    allow_insecure_http: bool = false,
    ping_interval_ms: u32 = default_ping_interval_ms,
    connect_timeout_ms: u32 = default_connect_timeout_ms,
    total_timeout_ms: u32 = default_total_timeout_ms,
    main_context: ?*glib.MainContext = null,
    completion: Completion,
};

const HandshakeCapture = struct {
    buf: [max_handshake_body_bytes]u8 = undefined,
    len: usize = 0,
};

const ProgressState = struct {
    cancel: *const std.atomic.Value(bool),
    stopping: *const std.atomic.Value(bool),
};

var curl_global_state = std.atomic.Value(u8).init(0);

fn ensureCurlGlobal() !void {
    while (true) {
        const state = curl_global_state.load(.acquire);
        if (state == 2) return;
        if (state == 0) {
            if (curl_global_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                if (curl.curl_global_init(curl.CURL_GLOBAL_DEFAULT) == curl.CURLE_OK) {
                    curl_global_state.store(2, .release);
                    return;
                }
                curl_global_state.store(0, .release);
                return error.CurlInitFailed;
            }
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn setopt(handle: ?*curl.CURL, key: curl.CURLoption, value: anytype) !void {
    if (curl.curl_easy_setopt(handle, key, value) != curl.CURLE_OK) return error.CurlSetOpt;
}

fn handshakeWrite(ptr: [*]u8, size: usize, nitems: usize, data: ?*anyopaque) callconv(.c) usize {
    const capture: *HandshakeCapture = @ptrCast(@alignCast(data.?));
    const total = std.math.mul(usize, size, nitems) catch return 0;
    const room = capture.buf.len -| capture.len;
    const take = @min(total, room);
    if (take > 0) {
        @memcpy(capture.buf[capture.len..][0..take], ptr[0..take]);
        capture.len += take;
    }
    return total;
}

fn handshakeProgress(
    data: ?*anyopaque,
    _: curl.curl_off_t,
    _: curl.curl_off_t,
    _: curl.curl_off_t,
    _: curl.curl_off_t,
) callconv(.c) c_int {
    const progress: *ProgressState = @ptrCast(@alignCast(data.?));
    if (progress.cancel.load(.acquire) or progress.stopping.load(.acquire)) return 1;
    return 0;
}

fn monotonicMs() u64 {
    const us = glib.getMonotonicTime();
    return if (us <= 0) 0 else @intCast(@divTrunc(us, 1000));
}

fn deliveryCallback(data: ?*anyopaque) callconv(.c) c_int {
    const delivery: *Delivery = @ptrCast(@alignCast(data.?));
    delivery.completion.function(delivery.completion.context, delivery);
    delivery.deinit();
    return 0;
}

pub const WsWorker = struct {
    allow_insecure_http: bool,
    ping_interval_ms: u32,
    connect_timeout_ms: u32,
    total_timeout_ms: u32,
    main_context: *glib.MainContext,
    completion: Completion,
    mutex: glib.Mutex = undefined,
    cond: glib.Cond = undefined,
    wake_fd: c_int = -1,
    pending_url: ?[]u8 = null,
    reserved_connected: ?*Delivery = null,
    reserved_closed: ?*Delivery = null,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    initialized: bool = false,
    started: bool = false,

    pub fn init(options: Options) !WsWorker {
        const fd = std.c.eventfd(0, 0x800 | 0x80000); // EFD_NONBLOCK | EFD_CLOEXEC
        if (fd < 0) return error.EventFdFailed;
        return .{
            .allow_insecure_http = options.allow_insecure_http,
            .ping_interval_ms = options.ping_interval_ms,
            .connect_timeout_ms = options.connect_timeout_ms,
            .total_timeout_ms = options.total_timeout_ms,
            .main_context = options.main_context orelse glib.MainContext.default(),
            .completion = options.completion,
            .wake_fd = fd,
        };
    }

    pub fn start(self: *WsWorker) !void {
        if (self.started) return;
        try ensureCurlGlobal();
        if (!self.initialized) {
            glib.Mutex.init(&self.mutex);
            glib.Cond.init(&self.cond);
            self.initialized = true;
        }
        self.stopping.store(false, .release);
        self.cancel_requested.store(false, .release);
        self.busy.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        self.started = true;
    }

    /// Queue one signed connect URL. Rejected while a connection is active or
    /// when the worker is stopping.
    pub fn connect(self: *WsWorker, url: []const u8) bool {
        if (!self.initialized or self.stopping.load(.acquire)) return false;
        if (self.busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;
        const owned = std.heap.c_allocator.dupe(u8, url) catch {
            self.busy.store(false, .release);
            return false;
        };
        // Reserve the lifecycle deliveries up front so the worker never has to
        // allocate on the connected/closed path. An OOM there would otherwise
        // drop the terminal event and strand the controller in `connecting`.
        const connected = self.makeDelivery(.connected) orelse {
            std.heap.c_allocator.free(owned);
            self.busy.store(false, .release);
            return false;
        };
        const closed = self.makeDelivery(.{ .closed = .{ .reason = .network } }) orelse {
            connected.deinit();
            std.heap.c_allocator.free(owned);
            self.busy.store(false, .release);
            return false;
        };
        glib.Mutex.lock(&self.mutex);
        if (self.stopping.load(.acquire) or self.pending_url != null) {
            glib.Mutex.unlock(&self.mutex);
            closed.deinit();
            connected.deinit();
            std.heap.c_allocator.free(owned);
            self.busy.store(false, .release);
            return false;
        }
        self.pending_url = owned;
        self.reserved_connected = connected;
        self.reserved_closed = closed;
        glib.Cond.signal(&self.cond);
        glib.Mutex.unlock(&self.mutex);
        return true;
    }

    pub fn cancel(self: *WsWorker) void {
        self.cancel_requested.store(true, .release);
        self.wake();
    }

    pub fn stop(self: *WsWorker) void {
        if (!self.started) return;
        self.stopping.store(true, .release);
        self.cancel_requested.store(true, .release);
        self.wake();
        glib.Mutex.lock(&self.mutex);
        glib.Cond.broadcast(&self.cond);
        glib.Mutex.unlock(&self.mutex);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.started = false;
    }

    pub fn deinit(self: *WsWorker) void {
        self.stop();
        if (self.initialized) {
            glib.Mutex.lock(&self.mutex);
            if (self.pending_url) |url| std.heap.c_allocator.free(url);
            self.pending_url = null;
            if (self.reserved_connected) |delivery| delivery.deinit();
            self.reserved_connected = null;
            if (self.reserved_closed) |delivery| delivery.deinit();
            self.reserved_closed = null;
            glib.Mutex.unlock(&self.mutex);
            glib.Cond.clear(&self.cond);
            glib.Mutex.clear(&self.mutex);
            self.initialized = false;
        }
        if (self.wake_fd >= 0) {
            _ = std.c.close(self.wake_fd);
            self.wake_fd = -1;
        }
    }

    fn wake(self: *WsWorker) void {
        if (self.wake_fd < 0) return;
        const value: u64 = 1;
        _ = std.c.write(self.wake_fd, @ptrCast(&value), @sizeOf(u64));
    }

    fn drainWake(self: *WsWorker) void {
        var buf: [8]u8 = undefined;
        while (true) {
            const rc = std.c.read(self.wake_fd, &buf, buf.len);
            if (rc <= 0) break;
        }
    }

    fn makeDelivery(self: *WsWorker, event: Event) ?*Delivery {
        const delivery = std.heap.c_allocator.create(Delivery) catch return null;
        delivery.* = .{
            .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
            .event = event,
            .completion = self.completion,
        };
        return delivery;
    }

    fn emitSimple(self: *WsWorker, event: Event) void {
        const delivery = self.makeDelivery(event) orelse return;
        self.postDelivery(delivery);
    }

    fn postDelivery(self: *WsWorker, delivery: *Delivery) void {
        glib.MainContext.invokeFull(
            self.main_context,
            glib.PRIORITY_DEFAULT,
            deliveryCallback,
            delivery,
            null,
        );
    }

    fn postClosed(self: *WsWorker, delivery: *Delivery, reason: CloseReason, http_status: u16, capture: []const u8) void {
        delivery.event = .{ .closed = .{ .reason = reason, .http_status = http_status } };
        if (reason == .handshake_failed and capture.len != 0) {
            const arena = delivery.arena.allocator();
            const parsed = wire.parseErrorEnvelope(arena, capture) catch null;
            if (parsed) |info| {
                delivery.event = .{ .closed = .{ .reason = reason, .http_status = http_status, .error_info = info } };
            }
        }
        self.busy.store(false, .release);
        self.postDelivery(delivery);
    }

    fn handleText(self: *WsWorker, text: []const u8) void {
        const delivery = std.heap.c_allocator.create(Delivery) catch return;
        delivery.* = .{
            .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
            .event = .{ .skipped = .invalid_event },
            .completion = self.completion,
        };
        const arena = delivery.arena.allocator();
        const parsed = wire.parsePushEvent(arena, text) catch |err| switch (err) {
            error.OutOfMemory => {
                delivery.arena.deinit();
                std.heap.c_allocator.destroy(delivery);
                return;
            },
            error.InvalidResponse => {
                self.postDelivery(delivery);
                return;
            },
        };
        switch (parsed) {
            .ignored => delivery.event = .{ .skipped = .unknown_event_type },
            else => delivery.event = .{ .push = parsed },
        }
        self.postDelivery(delivery);
    }

    fn sendControl(handle: ?*curl.CURL, flags: c_uint) curl.CURLcode {
        var dummy: u8 = 0;
        var sent: usize = 0;
        return curl.curl_ws_send(handle, @ptrCast(&dummy), 0, &sent, 0, flags);
    }

    fn workerMain(self: *WsWorker) void {
        const allocator = std.heap.c_allocator;
        while (true) {
            glib.Mutex.lock(&self.mutex);
            while (self.pending_url == null and !self.stopping.load(.acquire)) {
                glib.Cond.wait(&self.cond, &self.mutex);
            }
            if (self.stopping.load(.acquire)) {
                if (self.pending_url) |url| {
                    allocator.free(url);
                    self.pending_url = null;
                }
                if (self.reserved_connected) |delivery| delivery.deinit();
                self.reserved_connected = null;
                if (self.reserved_closed) |delivery| delivery.deinit();
                self.reserved_closed = null;
                self.busy.store(false, .release);
                glib.Mutex.unlock(&self.mutex);
                return;
            }
            const url = self.pending_url.?;
            self.pending_url = null;
            const connected = self.reserved_connected.?;
            self.reserved_connected = null;
            const closed = self.reserved_closed.?;
            self.reserved_closed = null;
            glib.Mutex.unlock(&self.mutex);

            self.cancel_requested.store(false, .release);
            self.drainWake();
            self.runConnection(url, connected, closed);
            allocator.free(url);
        }
    }

    fn runConnection(self: *WsWorker, url: []const u8, connected_in: *Delivery, closed: *Delivery) void {
        // Freed only if the handshake never reached the point of emitting it.
        var connected: ?*Delivery = connected_in;
        defer if (connected) |delivery| delivery.deinit();
        const allocated_handle = curl.curl_easy_init();
        if (allocated_handle == null) {
            self.postClosed(closed, .network, 0, "");
            return;
        }
        const handle: ?*curl.CURL = allocated_handle;
        defer curl.curl_easy_cleanup(handle);

        const allocator = std.heap.c_allocator;
        const url_z = allocator.dupeSentinel(u8, url, 0) catch {
            self.postClosed(closed, .network, 0, "");
            return;
        };
        defer allocator.free(url_z);

        var capture = HandshakeCapture{};
        var progress = ProgressState{
            .cancel = &self.cancel_requested,
            .stopping = &self.stopping,
        };
        const protocols: [*:0]const u8 = if (self.allow_insecure_http) "http,https,ws,wss" else "https,wss";
        const setup = blk: {
            setopt(handle, curl.CURLOPT_URL, url_z.ptr) catch break :blk false;
            setopt(handle, curl.CURLOPT_PROTOCOLS_STR, protocols) catch break :blk false;
            setopt(handle, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 0)) catch break :blk false;
            setopt(handle, curl.CURLOPT_MAXREDIRS, @as(c_long, 0)) catch break :blk false;
            setopt(handle, curl.CURLOPT_NOSIGNAL, @as(c_long, 1)) catch break :blk false;
            setopt(handle, curl.CURLOPT_PROXY, @as([*:0]const u8, "")) catch break :blk false;
            setopt(handle, curl.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1)) catch break :blk false;
            setopt(handle, curl.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2)) catch break :blk false;
            setopt(handle, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, @intCast(self.connect_timeout_ms))) catch break :blk false;
            setopt(handle, curl.CURLOPT_TIMEOUT_MS, @as(c_long, @intCast(self.total_timeout_ms))) catch break :blk false;
            setopt(handle, curl.CURLOPT_CONNECT_ONLY, @as(c_long, 2)) catch break :blk false;
            setopt(handle, curl.CURLOPT_NOPROGRESS, @as(c_long, 0)) catch break :blk false;
            setopt(handle, curl.CURLOPT_XFERINFOFUNCTION, &handshakeProgress) catch break :blk false;
            setopt(handle, curl.CURLOPT_XFERINFODATA, &progress) catch break :blk false;
            setopt(handle, curl.CURLOPT_WRITEFUNCTION, &handshakeWrite) catch break :blk false;
            setopt(handle, curl.CURLOPT_WRITEDATA, &capture) catch break :blk false;
            break :blk true;
        };
        if (!setup) {
            self.postClosed(closed, .network, 0, "");
            return;
        }

        const performed = curl.curl_easy_perform(handle);
        var status_long: c_long = 0;
        _ = curl.curl_easy_getinfo(handle, curl.CURLINFO_RESPONSE_CODE, &status_long);
        const http_status: u16 = if (status_long >= 0 and status_long <= 599) @intCast(status_long) else 0;

        if (performed != curl.CURLE_OK or http_status != 101) {
            const reason: CloseReason = if (self.cancel_requested.load(.acquire) or self.stopping.load(.acquire))
                .requested
            else if (http_status != 0)
                .handshake_failed
            else
                .network;
            self.postClosed(closed, reason, http_status, capture.buf[0..capture.len]);
            return;
        }

        // The total timeout bounds only the handshake; WebSocket reads are
        // governed by poll/ping intervals after the upgrade.
        _ = setopt(handle, curl.CURLOPT_TIMEOUT_MS, @as(c_long, 0)) catch {};

        self.postDelivery(connected.?);
        connected = null;

        var sock: curl.curl_socket_t = curl.CURL_SOCKET_BAD;
        _ = curl.curl_easy_getinfo(handle, curl.CURLINFO_ACTIVESOCKET, &sock);
        if (sock < 0) {
            self.postClosed(closed, .network, http_status, "");
            return;
        }

        var assembler = FrameAssembler.init(allocator);
        defer assembler.deinit();
        var last_activity_ms = monotonicMs();
        var reason: CloseReason = .network;
        var chunk: [4096]u8 = undefined;

        loop: while (true) {
            if (self.cancel_requested.load(.acquire) or self.stopping.load(.acquire)) {
                _ = sendControl(handle, @intCast(curl.CURLWS_CLOSE));
                reason = .requested;
                break :loop;
            }

            const now = monotonicMs();
            if (pingDue(last_activity_ms, now, self.ping_interval_ms)) {
                const ping_result = sendControl(handle, @intCast(curl.CURLWS_PING));
                if (ping_result == curl.CURLE_AGAIN) {
                    // Avoid a hot loop if the send buffer is momentarily full.
                    last_activity_ms = monotonicMs();
                } else if (ping_result != curl.CURLE_OK) {
                    reason = .network;
                    break :loop;
                } else {
                    last_activity_ms = monotonicMs();
                    self.emitSimple(.ping);
                }
            }

            var got_data = false;
            while (true) {
                var received: usize = 0;
                var meta: [*c]const curl.struct_curl_ws_frame = null;
                const recv_rc = curl.curl_ws_recv(handle, @ptrCast(&chunk), chunk.len, &received, &meta);
                if (recv_rc == curl.CURLE_AGAIN) break;
                if (recv_rc != curl.CURLE_OK) {
                    reason = .network;
                    break :loop;
                }
                if (meta == null or received > chunk.len) {
                    _ = sendControl(handle, @intCast(curl.CURLWS_CLOSE));
                    reason = .protocol_error;
                    break :loop;
                }
                got_data = true;
                const flags: u32 = @intCast(meta.*.flags);
                const assembled = assembler.feed(flags, meta.*.offset, meta.*.bytesleft, chunk[0..received]) catch |err| {
                    _ = sendControl(handle, @intCast(curl.CURLWS_CLOSE));
                    reason = switch (err) {
                        error.OutOfMemory => .network,
                        else => .protocol_error,
                    };
                    break :loop;
                };
                switch (assembled) {
                    .incomplete, .ignored => {},
                    .closed => {
                        _ = sendControl(handle, @intCast(curl.CURLWS_CLOSE));
                        reason = .server_close;
                        break :loop;
                    },
                    .text => |text| self.handleText(text),
                }
            }
            if (got_data) last_activity_ms = monotonicMs();

            if (self.cancel_requested.load(.acquire) or self.stopping.load(.acquire)) continue :loop;

            const poll_now = monotonicMs();
            const timeout_ms = nextPollTimeoutMs(last_activity_ms, poll_now, self.ping_interval_ms);
            var fds = [_]std.posix.pollfd{
                .{ .fd = sock, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.wake_fd, .events = std.posix.POLL.IN, .revents = 0 },
            };
            const ready = std.posix.poll(&fds, timeout_ms) catch {
                reason = .network;
                break :loop;
            };
            if (ready == 0) continue :loop;
            if ((fds[1].revents & std.posix.POLL.IN) != 0) {
                self.drainWake();
                continue :loop;
            }
            if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                reason = .network;
                break :loop;
            }
            if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0) continue :loop;
        }

        self.postClosed(closed, reason, http_status, "");
    }
};

// ------------------------------------------------------------------- tests

const test_machine_id = "0123456789abcdef0123456789abcdef";

fn testKeyPair() !struct { credentials: struct { device_id: signing.DeviceId, key_pair: signing.KeyPair }, machine_id: signing.MachineId } {
    var machine_id: signing.MachineId = undefined;
    @memcpy(&machine_id, test_machine_id);
    var seed: signing.Seed = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index);
    const key_pair = try signing.keyPairFromSeed(seed);
    return .{
        .credentials = .{
            .device_id = signing.deriveDeviceId(&machine_id),
            .key_pair = key_pair,
        },
        .machine_id = machine_id,
    };
}

test "ws base parsing accepts configured paths and rejects insecure or malformed URLs" {
    const base = try parseBase("wss://ws.example.test/prod", false);
    try std.testing.expectEqualStrings("wss://ws.example.test", base.origin);
    try std.testing.expectEqualStrings("/prod", base.signed_path);

    const root = try parseBase("wss://ws.example.test", false);
    try std.testing.expectEqualStrings("/", root.signed_path);

    try std.testing.expectError(error.InvalidWsUrl, parseBase("ws://127.0.0.1:9000/prod", false));
    const insecure = try parseBase("ws://127.0.0.1:9000/prod", true);
    try std.testing.expectEqualStrings("ws://127.0.0.1:9000", insecure.origin);
    try std.testing.expectEqualStrings("/prod", insecure.signed_path);

    try std.testing.expectError(error.InvalidWsUrl, parseBase("https://ws.example.test/prod", false));
    try std.testing.expectError(error.InvalidWsUrl, parseBase("wss://", false));
    try std.testing.expectError(error.InvalidWsUrl, parseBase("wss://user:pass@ws.example.test/prod", false));
    try std.testing.expectError(error.InvalidWsUrl, parseBase("wss://ws.example.test/prod?x=1", false));
    try std.testing.expectError(error.InvalidWsUrl, parseBase("wss://ws.example.test/prod#frag", false));
}

test "ws signed URL covers device, nonce and timestamp with fresh signature" {
    const allocator = std.testing.allocator;
    const pair = try testKeyPair();
    const base = try parseBase("wss://ws.example.test/prod", false);
    var nonce: signing.Nonce = undefined;
    @memcpy(&nonce, "11111111-2222-4333-8444-555555555555");

    const url = try buildSignedUrl(
        allocator,
        base,
        pair.credentials.key_pair,
        &pair.credentials.device_id,
        1_763_500_000,
        600,
        nonce,
    );
    defer allocator.free(url);

    try std.testing.expect(std.mem.startsWith(u8, url, "wss://ws.example.test/prod?"));
    const query = url["wss://ws.example.test/prod?".len..];
    const timestamp_text = "1763500600";
    const signed_params = [_]signing.QueryParam{
        .{ .key = "device_id", .value = &pair.credentials.device_id },
        .{ .key = "nonce", .value = &nonce },
        .{ .key = "timestamp", .value = timestamp_text },
    };
    const signature = try signing.requestSignatureBase64(
        allocator,
        pair.credentials.key_pair,
        "GET",
        "/prod",
        &signed_params,
        "",
        timestamp_text,
        &nonce,
    );
    var all_params: [4]signing.QueryParam = undefined;
    for (signed_params, 0..) |param, index| all_params[index] = param;
    all_params[3] = .{ .key = "signature", .value = &signature };
    const expected_query = try signing.canonicalQuery(allocator, &all_params);
    defer allocator.free(expected_query);
    try std.testing.expectEqualStrings(expected_query, query);

    // The signature verifies against the exact string-to-sign.
    const sts = try signing.stringToSign(
        allocator,
        "GET",
        "/prod",
        &signed_params,
        "",
        timestamp_text,
        &nonce,
    );
    defer allocator.free(sts);
    const public_key_b64 = signing.encodePublicKey(pair.credentials.key_pair.public_key.toBytes());
    try std.testing.expect(signing.verifySignatureBase64(&public_key_b64, &signature, sts));
}

test "frame assembler handles single, partial, fragmented, control and ignored frames" {
    var assembler = FrameAssembler.init(std.testing.allocator);
    defer assembler.deinit();

    const single = try assembler.feed(flag_text, 0, 0, "hello");
    try std.testing.expect(single == .text);
    try std.testing.expectEqualStrings("hello", single.text);

    // New message clears the previous text buffer.
    const two = try assembler.feed(flag_text, 0, 0, "two");
    try std.testing.expectEqualStrings("two", two.text);

    // Partial frame chunks share one frame (offset > 0 means frame continues).
    const part1 = try assembler.feed(flag_text, 0, 3, "abc");
    try std.testing.expect(part1 == .incomplete);
    const part2 = try assembler.feed(flag_text, 3, 0, "def");
    try std.testing.expect(part2 == .text);
    try std.testing.expectEqualStrings("abcdef", part2.text);

    // Fragmented text message: TEXT|CONT frames, final frame without CONT.
    const frag1 = try assembler.feed(flag_text | flag_cont, 0, 0, "one ");
    try std.testing.expect(frag1 == .incomplete);
    const frag2 = try assembler.feed(flag_text | flag_cont, 0, 0, "two ");
    try std.testing.expect(frag2 == .incomplete);
    const frag3 = try assembler.feed(flag_text, 0, 0, "three");
    try std.testing.expect(frag3 == .text);
    try std.testing.expectEqualStrings("one two three", frag3.text);

    // Control frames may interleave without disturbing fragmented text.
    const f1 = try assembler.feed(flag_text | flag_cont, 0, 0, "a");
    try std.testing.expect(f1 == .incomplete);
    const pong = try assembler.feed(flag_pong, 0, 0, "p");
    try std.testing.expect(pong == .ignored);
    const ping = try assembler.feed(flag_ping, 0, 0, "");
    try std.testing.expect(ping == .ignored);
    const f2 = try assembler.feed(flag_text, 0, 0, "b");
    try std.testing.expect(f2 == .text);
    try std.testing.expectEqualStrings("ab", f2.text);

    // Binary frames and unknown flags are ignored.
    const binary = try assembler.feed(flag_binary, 0, 0, "ignored");
    try std.testing.expect(binary == .ignored);
    const unknown = try assembler.feed(1 << 20, 0, 0, "ignored");
    try std.testing.expect(unknown == .ignored);

    const closed = try assembler.feed(flag_close, 0, 0, "");
    try std.testing.expect(closed == .closed);
}

test "frame assembler enforces message/frame bounds and rejects malformed sequences" {
    var assembler = FrameAssembler.init(std.testing.allocator);
    defer assembler.deinit();

    try std.testing.expectError(error.ProtocolError, assembler.feed(flag_text, 5, 0, "x"));
    try std.testing.expectError(error.ProtocolError, assembler.feed(flag_cont, 0, 0, "x"));

    const chunk: [4096]u8 = @splat('a');
    var total: usize = 0;
    var reached_limit = false;
    while (total <= max_message_bytes) : (total += chunk.len) {
        _ = assembler.feed(flag_text | flag_cont, 0, 0, &chunk) catch |err| {
            try std.testing.expectEqual(error.MessageTooLarge, err);
            reached_limit = true;
            break;
        };
    }
    try std.testing.expect(reached_limit);

    // An oversized frame is rejected even when its payload is ignored.
    var big_frame = FrameAssembler.init(std.testing.allocator);
    defer big_frame.deinit();
    const ignored_chunk: [4096]u8 = @splat('x');
    var frame_total: usize = 0;
    var frame_limit = false;
    while (frame_total <= max_frame_bytes) : (frame_total += ignored_chunk.len) {
        const offset: i64 = if (frame_total == 0) 0 else @intCast(frame_total);
        _ = big_frame.feed(flag_binary, offset, 1, &ignored_chunk) catch |err| {
            try std.testing.expectEqual(error.FrameTooLarge, err);
            frame_limit = true;
            break;
        };
    }
    try std.testing.expect(frame_limit);
}

test "ping scheduling stays bounded and triggered by idle time" {
    try std.testing.expect(pingDue(1000, 1000, 5000) == false);
    try std.testing.expect(pingDue(1000, 5999, 5000) == false);
    try std.testing.expect(pingDue(1000, 6000, 5000));
    try std.testing.expect(pingDue(2000, 1000, 5000) == false);
    try std.testing.expect(pingDue(0, 0, 0) == false);
    try std.testing.expectEqual(@as(i32, 5000), nextPollTimeoutMs(1000, 1000, 5000));
    try std.testing.expectEqual(@as(i32, 1), nextPollTimeoutMs(1000, 5999, 5000));
    try std.testing.expectEqual(@as(i32, 0), nextPollTimeoutMs(1000, 6000, 5000));
    try std.testing.expectEqual(@as(i32, -1), nextPollTimeoutMs(0, 0, 0));
}
