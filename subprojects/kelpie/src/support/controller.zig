//! Daemon controller: registration, connection state machine, WebSocket push
//! handling, catch-up paging and persistent outbox flushing.
//!
//! The controller is single-owner on the GLib main loop. Network work is
//! delegated through `Host` callbacks (`submit_api`, `ws_connect`/`ws_cancel`)
//! and timers through `arm_timer`/`cancel_timer`; the daemon wires those to the
//! HTTP/WS worker threads and GLib timers, while unit tests inject a fake host
//! with a deterministic clock, jitter and network.

const std = @import("std");
const api = @import("api");
const wire = @import("wire");
const outbox = @import("outbox");
const store = @import("store");
const signing = @import("signing");
const identity = @import("identity");
const ws = @import("ws");
const log = @import("log");

pub const max_catchup_pages: u32 = 100;
pub const catchup_page_limit: u32 = 100;
pub const default_rollover_min_ms: u32 = 105 * 60 * 1000;
pub const default_rollover_max_ms: u32 = 115 * 60 * 1000;
pub const purge_interval_ms: u32 = 24 * 60 * 60 * 1000;
pub const max_outbox_delay_ms: u32 = 60 * 1000;

pub const TimerKind = enum {
    registration_retry,
    ws_backoff,
    rollover,
    outbox,
    purge,
};

pub const ApiResponse = struct {
    outcome: api.Outcome,
    clock_offset_seconds: i64 = 0,
    clock_offset_updated: bool = false,
};

pub const ApiCompletion = struct {
    context: ?*anyopaque = null,
    function: *const fn (?*anyopaque, ApiResponse) void,
};

pub const Listener = struct {
    state_changed: ?*const fn (?*anyopaque, wire.ConnectionState) void = null,
    message_received: ?*const fn (?*anyopaque, []const u8, *const wire.Message) void = null,
    messages_changed: ?*const fn (?*anyopaque, []const u8) void = null,
    chat_list_changed: ?*const fn (?*anyopaque) void = null,
    chat_closed: ?*const fn (?*anyopaque, []const u8) void = null,
    chat_removed: ?*const fn (?*anyopaque, []const u8, []const u8) void = null,
};

pub const Host = struct {
    context: ?*anyopaque = null,
    now_unix: *const fn (?*anyopaque) i64,
    jitter_sample: *const fn (?*anyopaque) u32,
    new_nonce: *const fn (?*anyopaque) error{NonceUnavailable}!signing.Nonce,
    submit_api: *const fn (?*anyopaque, api.Job, api.Priority, ApiCompletion) bool,
    ws_connect: *const fn (?*anyopaque, []const u8) bool,
    ws_cancel: *const fn (?*anyopaque) void,
    arm_timer: *const fn (?*anyopaque, TimerKind, delay_ms: u32) void,
    cancel_timer: *const fn (?*anyopaque, TimerKind) void,
    persist_identity: ?*const fn (?*anyopaque) void = null,
    log_event: ?*const fn (?*anyopaque, log.Level, []const u8, ?[]const u8) void = null,
    system_info: ?*const fn (?*anyopaque) wire.SystemInfo = null,
    listener: Listener = .{},
};

pub const Options = struct {
    ws_url: []const u8,
    allow_insecure_http: bool = false,
    key_pair: signing.KeyPair,
    rollover_min_ms: u32 = default_rollover_min_ms,
    rollover_max_ms: u32 = default_rollover_max_ms,
    host: Host,
};

pub const OpenChatOutcome = union(enum) {
    success: struct { chat: wire.Chat, message: wire.Message },
    failure: wire.ErrorInfo,
};

pub const OpenChatCompletion = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (?*anyopaque, OpenChatOutcome) void = null,
};

pub const MessageOutcome = union(enum) {
    ok: wire.Message,
    failure: wire.ErrorInfo,
};

pub const MessageResult = struct {
    arena: std.heap.ArenaAllocator,
    outcome: MessageOutcome,

    pub fn deinit(self: *MessageResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const ChatOutcome = union(enum) {
    ok: wire.Chat,
    failure: wire.ErrorInfo,
};

pub const ChatResult = struct {
    arena: std.heap.ArenaAllocator,
    outcome: ChatOutcome,

    pub fn deinit(self: *ChatResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const ActionOutcome = union(enum) {
    ok,
    failure: wire.ErrorInfo,
};

pub const RegisterCompletion = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (?*anyopaque, ActionOutcome) void = null,
};

pub const SyncChatOutcome = union(enum) {
    ok: struct {
        chat: wire.Chat,
        new_messages: u32,
    },
    failure: wire.ErrorInfo,
};

pub const SyncChatCompletion = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (?*anyopaque, SyncChatOutcome) void = null,
};

pub const AttachmentCreatedOutcome = union(enum) {
    ok: wire.AttachmentCreatedResponse,
    failure: wire.ErrorInfo,
};

pub const AttachmentCreatedCompletion = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (?*anyopaque, AttachmentCreatedOutcome) void = null,
};

pub const AttachmentUrlOutcome = union(enum) {
    ok: wire.AttachmentUrlResponse,
    failure: wire.ErrorInfo,
};

pub const AttachmentUrlCompletion = struct {
    context: ?*anyopaque = null,
    function: ?*const fn (?*anyopaque, AttachmentUrlOutcome) void = null,
};

const RegistrationWaiter = struct {
    context: ?*anyopaque = null,
    function: *const fn (?*anyopaque, ActionOutcome) void,
};

const OwnedError = struct {
    code: []u8,
    message: []u8,
    retry_after: ?u32 = null,
    server_time: ?i64 = null,
};

const PendingCreate = struct {
    client_msg_id: [signing.uuid_len]u8,
    subject: []u8,
    body: []u8,
    include_system_info: bool,

    fn deinit(self: *PendingCreate, allocator: std.mem.Allocator) void {
        allocator.free(self.subject);
        allocator.free(self.body);
    }
};

const CatchUp = struct {
    active: bool = false,
    initial: bool = true,
    epoch: u64 = 0,
    chats: [][]u8 = &.{},
    index: usize = 0,
    page: u32 = 0,
};

const OutboxFlight = struct {
    client_msg_id: []u8,
    chat_id: []u8,
    kind: outbox.Kind,
};

const OpenChatPending = struct {
    client_msg_id: []u8,
    subject: []u8,
    message: []u8,
    include_system_info: bool,
    attempt: u8,
    completion: OpenChatCompletion,
};

const SyncChatPending = struct {
    chat_id: []u8,
    new_messages: u32 = 0,
    pages: u32 = 0,
    cursor: ?[]u8 = null,
    completion: SyncChatCompletion,
};

const CreateAttachmentPending = struct {
    completion: AttachmentCreatedCompletion,
};

const AttachmentUrlPending = struct {
    completion: AttachmentUrlCompletion,
};

const ApiKind = union(enum) {
    register,
    handshake_probe: struct { epoch: u64 },
    catchup_list: struct { epoch: u64, initial: bool },
    catchup_messages: struct { epoch: u64 },
    outbox,
    open_chat: OpenChatPending,
    sync_chat: SyncChatPending,
    create_attachment: CreateAttachmentPending,
    attachment_url: AttachmentUrlPending,
};

const PendingApi = struct {
    controller: *Controller,
    kind: ApiKind,

    fn deinit(self: *PendingApi) void {
        const allocator = self.controller.allocator;
        switch (self.kind) {
            .open_chat => |*k| {
                allocator.free(k.client_msg_id);
                allocator.free(k.subject);
                allocator.free(k.message);
            },
            .sync_chat => |*k| {
                allocator.free(k.chat_id);
                if (k.cursor) |cursor| allocator.free(cursor);
            },
            else => {},
        }
        allocator.destroy(self);
    }
};

fn sameText(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn staticError(code: []const u8, message: []const u8) wire.ErrorInfo {
    return .{ .code = code, .message = message };
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, std.ascii.whitespace[0..]).len == 0;
}

/// Derive a fresh 32-hex `client_msg_id` from the UUIDv4 nonce. The contract
/// allows `[A-Za-z0-9-]{8,64}`, but the deployed backend forwards this value
/// as the Fluxer webhook nonce, which only accepts 32 hex characters.
fn clientMsgIdFromNonce(nonce: signing.Nonce) error{NonceUnavailable}![32]u8 {
    var out: [32]u8 = undefined;
    var index: usize = 0;
    for (nonce) |byte| {
        if (byte == '-') continue;
        if (index >= out.len or !std.ascii.isHex(byte)) return error.NonceUnavailable;
        out[index] = std.ascii.toLower(byte);
        index += 1;
    }
    if (index != out.len) return error.NonceUnavailable;
    return out;
}

/// Rollover delay for a jitter sample in 0..=1000, bounded to [min, max].
pub fn rolloverDelayMs(sample: u32, min_ms: u32, max_ms: u32) u32 {
    if (max_ms <= min_ms) return min_ms;
    const clamped = @min(sample, 1000);
    const span: u64 = max_ms - min_ms;
    return min_ms + @as(u32, @intCast((span * clamped) / 1000));
}

pub const Controller = struct {
    allocator: std.mem.Allocator,
    store: *store.Store,
    identity: *identity.Identity,
    key_pair: signing.KeyPair,
    ws_origin: []u8,
    ws_path: []u8,
    ws_base: ws.ParsedBase,
    allow_insecure_http: bool,
    rollover_min_ms: u32,
    rollover_max_ms: u32,
    host: Host,
    stopping: bool = false,
    started: bool = false,
    state: wire.ConnectionState = .unregistered,
    last_error: ?OwnedError = null,
    registration_in_flight: bool = false,
    registration_attempts: u32 = 0,
    registration_halted: bool = false,
    ws_attempts: u32 = 0,
    connection_epoch: u64 = 0,
    ws_connected: bool = false,
    catching_up: bool = false,
    catchup: CatchUp = .{},
    rollover_pending: bool = false,
    outbox_in_flight: ?OutboxFlight = null,
    pauses: outbox.Pauses = .{},
    pending_create: ?PendingCreate = null,
    probe_in_flight: bool = false,
    last_sync_at: ?i64 = null,
    pending_api_count: usize = 0,
    registration_waiters: std.ArrayList(RegistrationWaiter) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        db_store: *store.Store,
        id: *identity.Identity,
        options: Options,
    ) !Controller {
        const base = ws.parseBase(options.ws_url, options.allow_insecure_http) catch return error.InvalidWsUrl;
        const origin_copy = try allocator.dupe(u8, base.origin);
        errdefer allocator.free(origin_copy);
        const path_copy = try allocator.dupe(u8, base.signed_path);
        errdefer allocator.free(path_copy);
        return .{
            .allocator = allocator,
            .store = db_store,
            .identity = id,
            .key_pair = options.key_pair,
            .ws_origin = origin_copy,
            .ws_path = path_copy,
            .ws_base = .{
                .origin = origin_copy,
                .signed_path = path_copy,
            },
            .allow_insecure_http = options.allow_insecure_http,
            .rollover_min_ms = options.rollover_min_ms,
            .rollover_max_ms = options.rollover_max_ms,
            .host = options.host,
        };
    }

    pub fn deinit(self: *Controller) void {
        self.clearCatchup();
        self.clearPendingCreate();
        self.clearOutboxFlight();
        self.registration_waiters.deinit(self.allocator);
        self.setLastError(null);
        self.allocator.free(self.ws_origin);
        self.allocator.free(self.ws_path);
        self.* = undefined;
    }

    pub fn connectionState(self: *const Controller) wire.ConnectionState {
        return self.state;
    }

    pub fn lastError(self: *const Controller) ?wire.ErrorInfo {
        if (self.last_error) |err| {
            return .{
                .code = err.code,
                .message = err.message,
                .retry_after = err.retry_after,
                .server_time = err.server_time,
            };
        }
        return null;
    }

    pub fn isCatchingUp(self: *const Controller) bool {
        return self.catching_up;
    }

    pub fn lastSyncAt(self: *const Controller) ?i64 {
        return self.last_sync_at;
    }

    pub fn outboxPauses(self: *const Controller) *const outbox.Pauses {
        return &self.pauses;
    }

    pub fn pausedUntil(self: *const Controller, kind: outbox.Kind) i64 {
        return self.pauses.pausedUntil(kind);
    }

    // --------------------------------------------------------------- helpers

    fn nowUnix(self: *const Controller) i64 {
        return self.host.now_unix(self.host.context);
    }

    fn jitter(self: *const Controller) u32 {
        return @min(self.host.jitter_sample(self.host.context), 1000);
    }

    fn logEvent(self: *const Controller, level: log.Level, event: []const u8, detail: ?[]const u8) void {
        if (self.host.log_event) |cb| cb(self.host.context, level, event, detail);
    }

    fn setLastError(self: *Controller, info: ?wire.ErrorInfo) void {
        if (self.last_error) |*old| {
            self.allocator.free(old.code);
            self.allocator.free(old.message);
        }
        self.last_error = null;
        const value = info orelse return;
        const code = self.allocator.dupe(u8, value.code) catch return;
        const message = self.allocator.dupe(u8, value.message) catch {
            self.allocator.free(code);
            return;
        };
        self.last_error = .{
            .code = code,
            .message = message,
            .retry_after = value.retry_after,
            .server_time = value.server_time,
        };
    }

    fn setState(self: *Controller, new_state: wire.ConnectionState) void {
        if (self.state == new_state) return;
        self.state = new_state;
        self.logEvent(.info, "connection.state", new_state.text());
        if (self.host.listener.state_changed) |cb| cb(self.host.context, new_state);
    }

    fn persistIdentity(self: *Controller) void {
        if (self.host.persist_identity) |cb| cb(self.host.context);
    }

    fn emitMessagesChanged(self: *Controller, chat_id: []const u8) void {
        if (self.host.listener.messages_changed) |cb| cb(self.host.context, chat_id);
    }

    fn emitChatListChanged(self: *Controller) void {
        if (self.host.listener.chat_list_changed) |cb| cb(self.host.context);
    }

    fn emitChatClosed(self: *Controller, chat_id: []const u8) void {
        if (self.host.listener.chat_closed) |cb| cb(self.host.context, chat_id);
    }

    fn emitChatRemoved(self: *Controller, chat_id: []const u8, reason: []const u8) void {
        if (self.host.listener.chat_removed) |cb| cb(self.host.context, chat_id, reason);
    }

    fn emitMessageReceived(self: *Controller, chat_id: []const u8, message: *const wire.Message) void {
        if (self.host.listener.message_received) |cb| cb(self.host.context, chat_id, message);
    }

    fn cancelTimer(self: *Controller, kind: TimerKind) void {
        self.host.cancel_timer(self.host.context, kind);
    }

    fn armTimer(self: *Controller, kind: TimerKind, delay_ms: u32) void {
        self.host.arm_timer(self.host.context, kind, delay_ms);
    }

    fn clearPendingCreate(self: *Controller) void {
        if (self.pending_create) |*pending| pending.deinit(self.allocator);
        self.pending_create = null;
    }

    fn clearPendingCreateIf(self: *Controller, client_msg_id: []const u8) void {
        if (self.pending_create) |*pending| {
            if (!std.mem.eql(u8, &pending.client_msg_id, client_msg_id)) return;
            pending.deinit(self.allocator);
            self.pending_create = null;
        }
    }

    fn clearOutboxFlight(self: *Controller) void {
        if (self.outbox_in_flight) |*flight| {
            self.allocator.free(flight.client_msg_id);
            self.allocator.free(flight.chat_id);
        }
        self.outbox_in_flight = null;
    }

    fn clearCatchup(self: *Controller) void {
        if (self.catchup.chats.len != 0) {
            for (self.catchup.chats) |chat_id| self.allocator.free(chat_id);
            self.allocator.free(self.catchup.chats);
        }
        self.catchup = .{};
        self.catching_up = false;
    }

    fn applyClockOffset(self: *Controller, offset: i64) void {
        if (self.identity.clock_offset_seconds == offset) return;
        self.identity.clock_offset_seconds = offset;
        self.persistIdentity();
        self.logEvent(.info, "clock.offset_updated", null);
    }

    fn handleResponseOffset(self: *Controller, response: ApiResponse) void {
        if (response.clock_offset_updated) self.applyClockOffset(response.clock_offset_seconds);
    }

    // ------------------------------------------------------------ lifecycle

    pub fn start(self: *Controller) !void {
        if (self.started) return;
        self.started = true;
        self.runPurge();
        self.armTimer(.purge, purge_interval_ms);
        if (self.identity.isRegistered()) {
            self.state = .registered;
            self.beginConnecting();
        } else {
            self.state = .unregistered;
            self.beginRegistration();
        }
    }

    pub fn stop(self: *Controller) void {
        if (self.stopping) return;
        self.stopping = true;
        self.cancelTimer(.registration_retry);
        self.cancelTimer(.ws_backoff);
        self.cancelTimer(.rollover);
        self.cancelTimer(.outbox);
        self.cancelTimer(.purge);
        self.connection_epoch += 1;
        self.clearCatchup();
        self.rollover_pending = false;
        self.ws_connected = false;
        self.host.ws_cancel(self.host.context);
        self.finishRegistrationWaiters(.{ .failure = staticError("INVALID_STATE", "Support service is stopping") });
    }

    /// Explicit manual registration attempt (used after a rejected/unregistered
    /// state). Terminal conflict/revoked states stay terminal until restart.
    pub fn requestRegister(self: *Controller) ActionOutcome {
        if (self.stopping) return .{ .failure = staticError("INVALID_STATE", "Support service is stopping") };
        switch (self.state) {
            .revoked => return .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") },
            .conflict => return .{ .failure = staticError("DEVICE_KEY_CONFLICT", "This machine already has a support identity.") },
            .unregistered => {},
            else => return .{ .ok = {} },
        }
        if (self.registration_in_flight) return .{ .ok = {} };
        self.registration_halted = false;
        self.registration_attempts = 0;
        self.cancelTimer(.registration_retry);
        self.beginRegistration();
        return .{ .ok = {} };
    }

    /// Explicit registration request that reports the result of the attempt
    /// (immediately when already registered/terminal, otherwise when the HTTP
    /// registration response arrives).
    pub fn register(self: *Controller, completion: RegisterCompletion) void {
        const callback = completion.function orelse return;
        if (self.stopping) {
            callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support service is stopping") });
            return;
        }
        switch (self.state) {
            .revoked => {
                callback(completion.context, .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") });
                return;
            },
            .conflict => {
                callback(completion.context, .{ .failure = staticError("DEVICE_KEY_CONFLICT", "This machine already has a support identity.") });
                return;
            },
            .unregistered => {},
            else => {
                callback(completion.context, .{ .ok = {} });
                return;
            },
        }
        self.registration_waiters.append(self.allocator, .{
            .context = completion.context,
            .function = callback,
        }) catch {
            callback(completion.context, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        if (!self.registration_in_flight) {
            self.registration_halted = false;
            self.registration_attempts = 0;
            self.cancelTimer(.registration_retry);
            self.beginRegistration();
        }
    }

    fn finishRegistrationWaiters(self: *Controller, outcome: ActionOutcome) void {
        if (self.registration_waiters.items.len == 0) return;
        var waiters = self.registration_waiters;
        self.registration_waiters = .empty;
        defer waiters.deinit(self.allocator);
        for (waiters.items) |waiter| waiter.function(waiter.context, outcome);
    }

    fn beginRegistration(self: *Controller) void {
        if (self.stopping or self.registration_in_flight or self.registration_halted) return;
        if (self.state != .unregistered) return;
        self.cancelTimer(.registration_retry);
        const pending = self.allocPending(.register) catch {
            self.handleRegistrationSubmitFailure();
            return;
        };
        self.registration_in_flight = true;
        if (!self.submitPending(pending, .register, .background)) {
            self.registration_in_flight = false;
            pending.deinit();
            self.handleRegistrationSubmitFailure();
        }
    }

    fn handleRegistrationSubmitFailure(self: *Controller) void {
        if (self.stopping) return;
        const failure = staticError("NETWORK", "Support service is unreachable");
        self.setLastError(failure);
        self.registration_attempts +|= 1;
        const delay_s = outbox.jitteredBackoff(self.registration_attempts, self.jitter());
        self.armTimer(.registration_retry, delay_s * 1000);
        self.logEvent(.warn, "registration.retry", "NETWORK");
        self.finishRegistrationWaiters(.{ .failure = failure });
    }

    fn handleRegistrationResponse(self: *Controller, response: ApiResponse) void {
        self.registration_in_flight = false;
        if (response.outcome == .failure) {
            const failure = response.outcome.failure;
            const info = failure.error_info;
            self.logEvent(.warn, "registration.failed", info.code);
            if (sameText(info.code, "DEVICE_REVOKED")) {
                self.handleRevoked(info);
                self.finishRegistrationWaiters(.{ .failure = info });
                return;
            }
            if (sameText(info.code, "DEVICE_KEY_CONFLICT")) {
                self.setLastError(info);
                self.cancelTimer(.registration_retry);
                self.setState(.conflict);
                self.finishRegistrationWaiters(.{ .failure = info });
                return;
            }
            if (sameText(info.code, "INVALID_ATTESTATION") or sameText(info.code, "INVALID_BODY")) {
                self.setLastError(info);
                self.registration_halted = true;
                self.cancelTimer(.registration_retry);
                self.finishRegistrationWaiters(.{ .failure = info });
                return;
            }
            self.setLastError(info);
            self.registration_attempts +|= 1;
            const backoff_s = outbox.jitteredBackoff(self.registration_attempts, self.jitter());
            const retry_after_s: u32 = info.retry_after orelse 0;
            const delay_s = @max(backoff_s, retry_after_s);
            self.armTimer(.registration_retry, delay_s * 1000);
            self.logEvent(.info, "registration.retry", info.code);
            self.finishRegistrationWaiters(.{ .failure = info });
            return;
        }

        const registered = response.outcome.register;
        self.registration_attempts = 0;
        self.setLastError(null);
        self.identity.setDeviceId(registered.device_id) catch {};
        self.identity.setRegisteredAt(registered.registered_at) catch {};
        self.persistIdentity();
        self.logEvent(.info, "registration.ok", null);
        self.setState(.registered);
        self.beginConnecting();
        self.finishRegistrationWaiters(.{ .ok = {} });
    }

    fn beginConnecting(self: *Controller) void {
        if (self.stopping) return;
        switch (self.state) {
            .revoked, .conflict, .unregistered => return,
            else => {},
        }
        self.cancelTimer(.registration_retry);
        self.setState(.connecting);
        self.startWsConnect();
    }

    fn buildWsUrl(self: *Controller) ![]u8 {
        const nonce = try self.host.new_nonce(self.host.context);
        return ws.buildSignedUrl(
            self.allocator,
            self.ws_base,
            self.key_pair,
            self.identity.deviceId(),
            self.nowUnix(),
            self.identity.clock_offset_seconds,
            nonce,
        );
    }

    fn startWsConnect(self: *Controller) void {
        if (self.stopping) return;
        if (!self.identity.isRegistered()) return;
        self.connection_epoch += 1;
        self.ws_connected = false;
        self.rollover_pending = false;
        self.cancelTimer(.rollover);
        self.clearCatchup();
        const url = self.buildWsUrl() catch |err| {
            self.logEvent(.warn, "ws.url_failed", @errorName(err));
            self.enterOffline(staticError("OFFLINE", "Could not start support connection"), false);
            return;
        };
        defer self.allocator.free(url);
        if (!self.host.ws_connect(self.host.context, url)) {
            self.enterOffline(staticError("OFFLINE", "Could not start support connection"), false);
        }
    }

    fn enterOffline(self: *Controller, info: wire.ErrorInfo, cancel_ws: bool) void {
        if (self.stopping) return;
        switch (self.state) {
            .revoked, .conflict, .unregistered => return,
            else => {},
        }
        self.connection_epoch += 1;
        self.ws_connected = false;
        self.rollover_pending = false;
        self.clearCatchup();
        self.cancelTimer(.rollover);
        self.cancelTimer(.ws_backoff);
        self.setLastError(info);
        self.logEvent(.warn, "connection.offline", info.code);
        self.setState(.offline);
        if (cancel_ws) self.host.ws_cancel(self.host.context);
        self.ws_attempts +|= 1;
        const delay_s = outbox.jitteredBackoff(self.ws_attempts, self.jitter());
        self.armTimer(.ws_backoff, delay_s * 1000);
    }

    fn handleRevoked(self: *Controller, info: wire.ErrorInfo) void {
        if (self.state == .revoked) return;
        self.connection_epoch += 1;
        self.clearCatchup();
        self.clearOutboxFlight();
        self.probe_in_flight = false;
        self.rollover_pending = false;
        self.ws_connected = false;
        self.cancelTimer(.registration_retry);
        self.cancelTimer(.ws_backoff);
        self.cancelTimer(.rollover);
        self.cancelTimer(.outbox);
        self.cancelTimer(.purge);
        self.clearPendingCreate();
        self.setLastError(info);
        self.logEvent(.@"error", "device.revoked", info.code);
        self.setState(.revoked);
        self.host.ws_cancel(self.host.context);

        // Collect chats with pending outbox rows so the app refreshes them.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var chat_ids: std.ArrayList([]const u8) = .empty;
        if (self.store.listOutbox(self.allocator)) |list| {
            var owned = list;
            defer owned.deinit();
            for (owned.items) |item| {
                if (item.state != .pending) continue;
                var seen = false;
                for (chat_ids.items) |existing| {
                    if (std.mem.eql(u8, existing, item.chat_id)) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) {
                    const copy = arena.allocator().dupe(u8, item.chat_id) catch continue;
                    chat_ids.append(arena.allocator(), copy) catch {};
                }
            }
        } else |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
        }
        const failed = self.store.failAllPending("DEVICE_REVOKED", "Support access for this device has been revoked.") catch |err| blk: {
            self.logEvent(.warn, "db.error", @errorName(err));
            break :blk 0;
        };
        if (failed > 0) {
            self.logEvent(.warn, "outbox.revoked", "DEVICE_REVOKED");
            for (chat_ids.items) |chat_id| self.emitMessagesChanged(chat_id);
            self.emitChatListChanged();
        }
    }

    // -------------------------------------------------------------- WS events

    pub fn onWsConnected(self: *Controller) void {
        if (self.stopping) return;
        if (self.state != .connecting) return;
        self.ws_connected = true;
        self.rollover_pending = false;
        self.logEvent(.info, "ws.connected", null);
        const sample = self.jitter();
        self.armTimer(.rollover, rolloverDelayMs(sample, self.rollover_min_ms, self.rollover_max_ms));
        self.startCatchUp(true);
    }

    pub fn onWsPing(self: *Controller) void {
        if (self.stopping) return;
        self.logEvent(.debug, "ws.ping", null);
    }

    pub fn onWsSkipped(self: *Controller, kind: ws.SkippedKind) void {
        if (self.stopping) return;
        self.logEvent(.debug, "ws.event_skipped", switch (kind) {
            .invalid_event => "INVALID_EVENT",
            .unknown_event_type => "UNKNOWN_EVENT",
        });
    }

    pub fn onWsClosed(self: *Controller, info: ws.ClosedInfo) void {
        if (self.stopping) return;
        self.logEvent(.info, "ws.closed", switch (info.reason) {
            .requested => "REQUESTED",
            .server_close => "SERVER_CLOSE",
            .network => "NETWORK",
            .protocol_error => "PROTOCOL_ERROR",
            .handshake_failed => "HANDSHAKE_FAILED",
        });
        switch (info.reason) {
            .requested => {
                if (self.rollover_pending) {
                    self.rollover_pending = false;
                    if (self.state == .connecting) self.startWsConnect();
                }
            },
            .handshake_failed => {
                if (self.state != .connecting) return;
                self.ws_connected = false;
                self.cancelTimer(.rollover);
                if (info.error_info) |err_info| {
                    if (sameText(err_info.code, "DEVICE_REVOKED")) {
                        self.handleRevoked(err_info);
                        return;
                    }
                    if (sameText(err_info.code, "QUOTA_EXCEEDED")) {
                        self.enterOffline(err_info, false);
                        return;
                    }
                }
                if (info.http_status == 401 or info.http_status == 403) {
                    if (self.startHandshakeProbe()) return;
                }
                const err_info = info.error_info orelse staticError("NETWORK", "Support connection failed");
                self.enterOffline(err_info, false);
            },
            .server_close, .network, .protocol_error => {
                if (self.state == .offline) return;
                self.enterOffline(staticError("NETWORK", "Support connection failed"), false);
            },
        }
    }

    fn startHandshakeProbe(self: *Controller) bool {
        if (self.probe_in_flight) return true;
        const pending = self.allocPending(.{ .handshake_probe = .{ .epoch = self.connection_epoch } }) catch return false;
        self.probe_in_flight = true;
        if (!self.submitPending(pending, .list_chats, .background)) {
            self.probe_in_flight = false;
            pending.deinit();
            return false;
        }
        return true;
    }

    fn handleProbeResponse(self: *Controller, response: ApiResponse, epoch: u64) void {
        self.probe_in_flight = false;
        if (self.stopping or epoch != self.connection_epoch) return;
        if (response.outcome == .failure) {
            const info = response.outcome.failure.error_info;
            if (sameText(info.code, "DEVICE_REVOKED")) {
                self.handleRevoked(info);
                return;
            }
            self.enterOffline(info, false);
            return;
        }
        self.enterOffline(staticError("OFFLINE", "Support connection failed"), false);
    }

    pub fn onWsPush(self: *Controller, event: wire.PushEvent) void {
        if (self.stopping) return;
        switch (event) {
            .message_new => |push| self.handlePushMessage(push.chat_id, &push.message),
            .chat_closed => |closed| self.handlePushClosed(closed.chat_id),
            .ignored => self.logEvent(.debug, "ws.event_ignored", "UNKNOWN_EVENT"),
        }
    }

    fn handlePushMessage(self: *Controller, chat_id: []const u8, message: *const wire.Message) void {
        var chat_result = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return;
        };
        if (chat_result == null) {
            self.logEvent(.warn, "push.unknown_chat", "UNKNOWN_CHAT");
            return;
        }
        chat_result.?.deinit();

        var inserted = false;
        var changed = false;
        var acked_outbox = false;

        if (message.client_msg_id) |client_msg_id| {
            var existing = self.store.getOutbox(self.allocator, client_msg_id) catch null;
            if (existing) |*row| {
                const exists = row.item.chat_id.len != 0 and std.mem.eql(u8, row.item.chat_id, chat_id);
                row.deinit();
                if (exists) {
                    if (self.store.ackOutboxMessage(client_msg_id, message)) |was_inserted| {
                        inserted = was_inserted;
                        changed = true;
                        acked_outbox = true;
                    } else |err| switch (err) {
                        error.OutboxNotFound => {
                            // Already acknowledged by the HTTP send response.
                            inserted = self.store.insertMessage(message) catch false;
                            changed = inserted;
                        },
                        else => {
                            self.logEvent(.warn, "outbox.ack_failed", @errorName(err));
                            inserted = self.store.insertMessage(message) catch false;
                            changed = inserted;
                        },
                    }
                }
            }
        }
        if (!acked_outbox) {
            inserted = self.store.insertMessage(message) catch |err| switch (err) {
                error.NotFound => {
                    self.logEvent(.warn, "push.unknown_chat", "UNKNOWN_CHAT");
                    return;
                },
                else => {
                    self.logEvent(.warn, "db.error", @errorName(err));
                    return;
                },
            };
            changed = inserted;
        }
        if (changed) {
            self.emitMessagesChanged(chat_id);
            if (inserted) {
                self.emitChatListChanged();
                self.emitMessageReceived(chat_id, message);
            }
        }
    }

    fn handlePushClosed(self: *Controller, chat_id: []const u8) void {
        var before = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return;
        };
        if (before == null) {
            self.logEvent(.warn, "push.unknown_chat", "UNKNOWN_CHAT");
            return;
        }
        const was_open = before.?.chat.status == .open;
        before.?.deinit();

        const failed = self.store.markChatClosed(chat_id) catch |err| switch (err) {
            error.NotFound => return,
            else => {
                self.logEvent(.warn, "db.error", @errorName(err));
                return;
            },
        };
        self.logEvent(.info, "chat.closed", null);
        if (was_open) self.emitChatClosed(chat_id);
        if (was_open or failed > 0) {
            self.emitMessagesChanged(chat_id);
            self.emitChatListChanged();
        }
    }

    // --------------------------------------------------------------- timers

    pub fn onTimer(self: *Controller, kind: TimerKind) void {
        if (self.stopping) return;
        switch (kind) {
            .registration_retry => {
                if (self.state == .unregistered and !self.registration_halted and !self.registration_in_flight)
                    self.beginRegistration();
            },
            .ws_backoff => {
                if (self.state == .offline and self.identity.isRegistered()) {
                    self.setState(.connecting);
                    self.startWsConnect();
                }
            },
            .rollover => {
                if (self.state == .online and self.ws_connected) {
                    self.logEvent(.info, "ws.rollover", null);
                    self.rollover_pending = true;
                    self.cancelTimer(.rollover);
                    self.setState(.connecting);
                    self.host.ws_cancel(self.host.context);
                }
            },
            .outbox => self.flushOutbox(),
            .purge => {
                self.runPurge();
                self.armTimer(.purge, purge_interval_ms);
            },
        }
    }

    fn runPurge(self: *Controller) void {
        const effective_now = std.math.add(i64, self.nowUnix(), self.identity.clock_offset_seconds) catch self.nowUnix();
        const now_iso = store.formatUnixSeconds(effective_now) catch return;
        var purged = self.store.purgeExpired(self.allocator, &now_iso) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return;
        };
        defer purged.deinit();
        if (purged.removed_chat_ids.len == 0) return;
        for (purged.removed_chat_ids) |chat_id| {
            self.emitChatRemoved(chat_id, "expired");
        }
        self.emitChatListChanged();
    }

    // ------------------------------------------------------------- catch-up

    fn startCatchUp(self: *Controller, initial: bool) void {
        if (self.catchup.active) return;
        self.clearCatchup();
        self.catchup = .{
            .active = true,
            .initial = initial,
            .epoch = self.connection_epoch,
        };
        self.catching_up = true;
        const pending = self.allocPending(.{ .catchup_list = .{ .epoch = self.catchup.epoch, .initial = initial } }) catch {
            self.handleCatchupFailure(staticError("DB_ERROR", "Out of memory"));
            return;
        };
        if (!self.submitPending(pending, .list_chats, .background)) {
            pending.deinit();
            self.handleCatchupFailure(staticError("NETWORK", "Support service is unreachable"));
        }
    }

    fn handleCatchupListResponse(self: *Controller, response: ApiResponse, epoch: u64, initial: bool) void {
        if (!self.catchup.active or self.catchup.epoch != epoch or self.connection_epoch != epoch) return;
        _ = initial;
        if (response.outcome == .failure) {
            self.handleCatchupFailure(response.outcome.failure.error_info);
            return;
        }
        const list = response.outcome.list_chats;
        for (list.chats) |chat| {
            self.store.upsertChat(&chat) catch |err| {
                self.logEvent(.warn, "db.error", @errorName(err));
            };
        }
        self.emitChatListChanged();

        var chats = self.store.listChats(self.allocator) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            self.handleCatchupFailure(staticError("DB_ERROR", "Could not read cached chats"));
            return;
        };
        defer chats.deinit();
        var open_ids: std.ArrayList([]u8) = .empty;
        for (chats.items) |chat| {
            if (chat.status != .open) continue;
            const copy = self.allocator.dupe(u8, chat.chat_id) catch {
                for (open_ids.items) |id| self.allocator.free(id);
                open_ids.deinit(self.allocator);
                self.handleCatchupFailure(staticError("DB_ERROR", "Out of memory"));
                return;
            };
            open_ids.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                for (open_ids.items) |id| self.allocator.free(id);
                open_ids.deinit(self.allocator);
                self.handleCatchupFailure(staticError("DB_ERROR", "Out of memory"));
                return;
            };
        }
        self.catchup.chats = open_ids.toOwnedSlice(self.allocator) catch {
            for (open_ids.items) |id| self.allocator.free(id);
            open_ids.deinit(self.allocator);
            self.handleCatchupFailure(staticError("DB_ERROR", "Out of memory"));
            return;
        };
        self.catchup.index = 0;
        self.catchup.page = 0;
        if (self.catchup.chats.len == 0) {
            self.finishCatchup();
            return;
        }
        self.submitCatchupPage();
    }

    fn submitCatchupPage(self: *Controller) void {
        if (!self.catchup.active) return;
        if (self.catchup.index >= self.catchup.chats.len) {
            self.finishCatchup();
            return;
        }
        const chat_id = self.catchup.chats[self.catchup.index];
        const chat_info = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            self.handleCatchupFailure(staticError("DB_ERROR", "Could not read cached chat"));
            return;
        };
        if (chat_info == null) {
            self.advanceCatchupChat();
            return;
        }
        var info_owned = chat_info.?;
        defer info_owned.deinit();
        const pending = self.allocPending(.{ .catchup_messages = .{ .epoch = self.catchup.epoch } }) catch {
            self.handleCatchupFailure(staticError("DB_ERROR", "Out of memory"));
            return;
        };
        const job: api.Job = .{ .get_messages = .{
            .chat_id = chat_id,
            .after = info_owned.last_seen_id,
            .limit = catchup_page_limit,
        } };
        if (!self.submitPending(pending, job, .background)) {
            pending.deinit();
            self.handleCatchupFailure(staticError("NETWORK", "Support service is unreachable"));
        }
    }

    fn advanceCatchupChat(self: *Controller) void {
        if (!self.catchup.active) return;
        self.catchup.index += 1;
        self.catchup.page = 0;
        if (self.catchup.index >= self.catchup.chats.len) {
            self.finishCatchup();
        } else {
            self.submitCatchupPage();
        }
    }

    fn handleCatchupMessagesResponse(self: *Controller, response: ApiResponse, epoch: u64) void {
        if (!self.catchup.active or self.catchup.epoch != epoch or self.connection_epoch != epoch) return;
        if (self.catchup.index >= self.catchup.chats.len) return;
        const chat_id = self.catchup.chats[self.catchup.index];

        if (response.outcome == .failure) {
            const info = response.outcome.failure.error_info;
            if (sameText(info.code, "DEVICE_REVOKED")) {
                self.handleRevoked(info);
                return;
            }
            if (sameText(info.code, "CHAT_EXPIRED")) {
                _ = self.store.removeChat(chat_id) catch false;
                self.emitChatRemoved(chat_id, "expired");
                self.emitChatListChanged();
                self.advanceCatchupChat();
                return;
            }
            if (sameText(info.code, "UNKNOWN_CHAT")) {
                _ = self.store.removeChat(chat_id) catch false;
                self.emitChatRemoved(chat_id, "unknown");
                self.emitChatListChanged();
                self.advanceCatchupChat();
                return;
            }
            if (sameText(info.code, "CHAT_CLOSED")) {
                self.handleChatClosedFromServer(chat_id);
                self.advanceCatchupChat();
                return;
            }
            self.handleCatchupFailure(info);
            return;
        }

        const page = response.outcome.get_messages;
        if (!std.mem.eql(u8, page.chat_id, chat_id)) {
            self.handleCatchupFailure(staticError("INVALID_RESPONSE", "Unexpected response from support service"));
            return;
        }

        const merged = self.store.mergeMessages(page.messages) catch |err| switch (err) {
            error.NotFound => {
                self.advanceCatchupChat();
                return;
            },
            else => {
                self.logEvent(.warn, "db.error", @errorName(err));
                self.handleCatchupFailure(staticError("DB_ERROR", "Could not store messages"));
                return;
            },
        };
        const now = self.nowUnix();
        self.store.setChatLastSynced(chat_id, now) catch {};
        if (merged.inserted > 0 or merged.updated > 0) {
            self.emitMessagesChanged(chat_id);
            if (merged.inserted > 0) self.emitChatListChanged();
        }

        self.catchup.page += 1;
        if (page.messages.len == 0 or !page.has_more) {
            self.advanceCatchupChat();
            return;
        }
        if (self.catchup.page >= max_catchup_pages) {
            self.logEvent(.warn, "catchup.page_cap", null);
            self.advanceCatchupChat();
            return;
        }
        // Continue paging from the highest confirmed id we have stored.
        const updated = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            self.handleCatchupFailure(staticError("DB_ERROR", "Could not read cached chat"));
            return;
        };
        if (updated == null or updated.?.last_seen_id == null) {
            self.advanceCatchupChat();
            return;
        }
        var updated_owned = updated.?;
        defer updated_owned.deinit();
        const pending = self.allocPending(.{ .catchup_messages = .{ .epoch = self.catchup.epoch } }) catch {
            self.handleCatchupFailure(staticError("DB_ERROR", "Out of memory"));
            return;
        };
        const job: api.Job = .{ .get_messages = .{
            .chat_id = chat_id,
            .after = updated_owned.last_seen_id,
            .limit = catchup_page_limit,
        } };
        if (!self.submitPending(pending, job, .background)) {
            pending.deinit();
            self.handleCatchupFailure(staticError("NETWORK", "Support service is unreachable"));
        }
    }

    fn finishCatchup(self: *Controller) void {
        const was_initial = self.catchup.initial;
        self.clearCatchup();
        self.last_sync_at = self.nowUnix();
        if (was_initial) {
            self.ws_attempts = 0;
            self.setLastError(null);
            self.setState(.online);
            self.logEvent(.info, "connection.online", null);
        } else {
            self.logEvent(.info, "sync.complete", null);
        }
        self.flushOutbox();
    }

    fn handleCatchupFailure(self: *Controller, info: wire.ErrorInfo) void {
        if (self.stopping) return;
        if (sameText(info.code, "DEVICE_REVOKED")) {
            self.handleRevoked(info);
            return;
        }
        self.enterOffline(info, true);
    }

    /// Explicit user-triggered refresh when online.
    pub fn refresh(self: *Controller) ActionOutcome {
        if (self.stopping) return .{ .failure = staticError("INVALID_STATE", "Support service is stopping") };
        if (self.state != .online) return .{ .failure = staticError("OFFLINE", "Support service is offline") };
        if (!self.catchup.active) self.startCatchUp(false);
        return .{ .ok = {} };
    }

    // ---------------------------------------------------------------- outbox

    pub fn flushOutbox(self: *Controller) void {
        if (self.stopping or self.state != .online) return;
        if (self.outbox_in_flight != null) return;
        const now = self.nowUnix();
        self.pauses.clearExpired(now);

        var list = self.store.listOutbox(self.allocator) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return;
        };
        defer list.deinit();
        const due = outbox.selectDue(self.allocator, list.items, &self.pauses, now) catch {
            self.logEvent(.warn, "outbox.schedule_failed", null);
            return;
        };
        defer self.allocator.free(due);
        if (due.len == 0) {
            self.armOutboxTimer(list.items, now);
            return;
        }
        self.dispatchOutboxItem(&list.items[due[0]], now);
    }

    fn armOutboxTimer(self: *Controller, items: []const outbox.Item, now: i64) void {
        var has_pending = false;
        var earliest: ?i64 = null;
        for (items) |*item| {
            if (item.state != .pending) continue;
            has_pending = true;
            const paused_until = self.pauses.pausedUntil(item.kind);
            const effective = @max(item.next_attempt_at, paused_until);
            if (earliest == null or effective < earliest.?) earliest = effective;
        }
        if (!has_pending) {
            self.cancelTimer(.outbox);
            return;
        }
        const due_at = earliest.?;
        if (due_at <= now) {
            self.armTimer(.outbox, 1);
            return;
        }
        const diff = due_at - now;
        const delay_ms_i64 = std.math.mul(i64, diff, 1000) catch std.math.maxInt(i64);
        const delay: u32 = if (delay_ms_i64 > max_outbox_delay_ms)
            max_outbox_delay_ms
        else
            @intCast(@max(delay_ms_i64, 1));
        self.armTimer(.outbox, delay);
    }

    fn dispatchOutboxItem(self: *Controller, item: *const outbox.Item, now: i64) void {
        var temp = std.heap.ArenaAllocator.init(self.allocator);
        defer temp.deinit();
        const temp_alloc = temp.allocator();

        var job: api.Job = undefined;
        switch (item.kind) {
            .message => {
                const ids = parseAttachmentIds(temp_alloc, item.attachment_ids_json) catch {
                    self.store.failOutboxItem(item.client_msg_id, "INVALID_BODY", "Invalid attachment metadata") catch {};
                    self.emitMessagesChanged(item.chat_id);
                    self.logEvent(.warn, "outbox.invalid", "INVALID_BODY");
                    self.armTimer(.outbox, 1);
                    return;
                };
                job = .{ .send_message = .{
                    .chat_id = item.chat_id,
                    .body = item.body,
                    .client_msg_id = item.client_msg_id,
                    .attachment_ids = ids,
                } };
            },
            .close => {
                job = .{ .close_chat = .{ .chat_id = item.chat_id } };
            },
        }

        const client_copy = self.allocator.dupe(u8, item.client_msg_id) catch {
            self.armTimer(.outbox, 1000);
            return;
        };
        const chat_copy = self.allocator.dupe(u8, item.chat_id) catch {
            self.allocator.free(client_copy);
            self.armTimer(.outbox, 1000);
            return;
        };
        self.outbox_in_flight = .{
            .client_msg_id = client_copy,
            .chat_id = chat_copy,
            .kind = item.kind,
        };
        const pending = self.allocPending(.outbox) catch {
            self.clearOutboxFlight();
            self.armTimer(.outbox, 1000);
            return;
        };
        if (!self.submitPending(pending, job, .background)) {
            pending.deinit();
            self.clearOutboxFlight();
            self.recordOutboxRetry(item, now, staticError("NETWORK", "Support service is unreachable"), false);
            self.armTimer(.outbox, 1000);
        }
    }

    fn recordOutboxRetry(self: *Controller, item: *const outbox.Item, now: i64, info: wire.ErrorInfo, rate_limited: bool) void {
        const attempts = item.attempts +| 1;
        if (rate_limited) {
            const retry_after = info.retry_after orelse outbox.default_rate_limit_seconds;
            const delay: i64 = @max(@as(i64, retry_after), 1);
            const until = now + delay;
            self.store.updateOutboxRetry(item.client_msg_id, attempts, until, info.code, info.message) catch |err| switch (err) {
                error.OutboxNotFound => return,
                else => {
                    self.logEvent(.warn, "db.error", @errorName(err));
                    return;
                },
            };
            self.pauses.pause(item.kind, until);
            self.logEvent(.warn, "outbox.rate_limited", info.code);
            return;
        }
        const next = outbox.nextAttemptAt(now, attempts, self.jitter());
        self.store.updateOutboxRetry(item.client_msg_id, attempts, next, info.code, info.message) catch |err| switch (err) {
            error.OutboxNotFound => return,
            else => {
                self.logEvent(.warn, "db.error", @errorName(err));
                return;
            },
        };
        self.logEvent(.warn, "outbox.retry", info.code);
    }

    fn handleOutboxResponse(self: *Controller, response: ApiResponse) void {
        const flight = self.outbox_in_flight orelse return;
        self.outbox_in_flight = null;
        defer {
            self.allocator.free(flight.client_msg_id);
            self.allocator.free(flight.chat_id);
        }

        if (response.outcome == .failure) {
            const info = response.outcome.failure.error_info;
            switch (outbox.classifyCode(info.code)) {
                .revoked => {
                    self.handleRevoked(info);
                    return;
                },
                .rate_limited => {
                    var row = self.store.getOutbox(self.allocator, flight.client_msg_id) catch null;
                    if (row) |*owned| {
                        defer owned.deinit();
                        self.recordOutboxRetry(&owned.item, self.nowUnix(), info, true);
                    }
                },
                .retry => {
                    var row = self.store.getOutbox(self.allocator, flight.client_msg_id) catch null;
                    if (row) |*owned| {
                        defer owned.deinit();
                        self.recordOutboxRetry(&owned.item, self.nowUnix(), info, false);
                    }
                },
                .terminal_item => {
                    self.store.failOutboxItem(flight.client_msg_id, info.code, info.message) catch |err| switch (err) {
                        error.OutboxNotFound => {},
                        else => self.logEvent(.warn, "db.error", @errorName(err)),
                    };
                    self.logEvent(.warn, "outbox.failed", info.code);
                    self.emitMessagesChanged(flight.chat_id);
                },
                .chat_closed => self.handleOutboxChatClosed(&flight, info),
                .chat_removed => self.handleOutboxChatRemoved(&flight, info),
            }
        } else {
            switch (response.outcome) {
                .send_message => |sent| {
                    var acked = false;
                    var inserted = false;
                    if (self.store.ackOutboxMessage(flight.client_msg_id, &sent.message)) |was_inserted| {
                        acked = true;
                        inserted = was_inserted;
                    } else |err| switch (err) {
                        error.OutboxNotFound => {
                            // A push echo already acknowledged this row.
                            _ = self.store.insertMessage(&sent.message) catch false;
                        },
                        else => self.logEvent(.warn, "outbox.ack_failed", @errorName(err)),
                    }
                    if (acked) {
                        self.emitMessagesChanged(flight.chat_id);
                        if (inserted) self.emitChatListChanged();
                    }
                },
                .close_chat => |closed| {
                    _ = closed;
                    var acked = false;
                    if (self.store.ackOutboxClose(flight.client_msg_id)) |_| {
                        acked = true;
                    } else |err| switch (err) {
                        error.OutboxNotFound => {},
                        else => self.logEvent(.warn, "outbox.ack_failed", @errorName(err)),
                    }
                    if (acked) {
                        self.emitMessagesChanged(flight.chat_id);
                        self.emitChatListChanged();
                    }
                },
                else => self.logEvent(.warn, "outbox.unexpected_response", null),
            }
        }

        if (self.state == .online) self.flushOutbox();
    }

    fn handleOutboxChatClosed(self: *Controller, flight: *const OutboxFlight, info: wire.ErrorInfo) void {
        var before = self.store.getChat(self.allocator, flight.chat_id) catch null;
        var was_open = false;
        if (before) |*owned| {
            was_open = owned.chat.status == .open;
            owned.deinit();
        }
        if (flight.kind == .close) {
            _ = self.store.ackOutboxClose(flight.client_msg_id) catch |err| switch (err) {
                error.OutboxNotFound => {},
                else => self.logEvent(.warn, "outbox.ack_failed", @errorName(err)),
            };
        } else {
            _ = self.store.markChatClosed(flight.chat_id) catch |err| switch (err) {
                error.NotFound => {},
                else => self.logEvent(.warn, "db.error", @errorName(err)),
            };
        }
        if (was_open) self.emitChatClosed(flight.chat_id);
        self.emitMessagesChanged(flight.chat_id);
        self.emitChatListChanged();
        self.logEvent(.warn, "outbox.chat_closed", info.code);
    }

    fn handleOutboxChatRemoved(self: *Controller, flight: *const OutboxFlight, info: wire.ErrorInfo) void {
        const removed = self.store.removeChat(flight.chat_id) catch |err| blk: {
            self.logEvent(.warn, "db.error", @errorName(err));
            break :blk false;
        };
        const reason = if (sameText(info.code, "CHAT_EXPIRED")) "expired" else "unknown";
        if (removed) {
            self.emitChatRemoved(flight.chat_id, reason);
            self.emitChatListChanged();
        }
        self.logEvent(.warn, "outbox.chat_removed", info.code);
    }

    fn handleChatClosedFromServer(self: *Controller, chat_id: []const u8) void {
        var before = self.store.getChat(self.allocator, chat_id) catch null;
        var was_open = false;
        if (before) |*owned| {
            was_open = owned.chat.status == .open;
            owned.deinit();
        }
        const failed = self.store.markChatClosed(chat_id) catch |err| switch (err) {
            error.NotFound => return,
            else => {
                self.logEvent(.warn, "db.error", @errorName(err));
                return;
            },
        };
        if (was_open) self.emitChatClosed(chat_id);
        if (was_open or failed > 0) {
            self.emitMessagesChanged(chat_id);
            self.emitChatListChanged();
        }
    }

    // ------------------------------------------------------------ operations

    pub fn sendMessage(
        self: *Controller,
        allocator: std.mem.Allocator,
        chat_id: []const u8,
        body: []const u8,
        attachment_ids: []const []const u8,
    ) !MessageResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const out = arena.allocator();
        if (self.stopping) return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_STATE", "Support service is stopping") } };
        if (self.state == .revoked) return .{ .arena = arena, .outcome = .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") } };
        if (self.state == .unregistered or self.state == .conflict)
            return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_STATE", "Support is not available") } };
        if (!wire.validChatId(chat_id)) return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_BODY", "chat_id is invalid") } };
        if (!wire.validMessageBody(body)) return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_BODY", "body must be 1-4000 characters or empty with attachments") } };
        if (attachment_ids.len > wire.max_attachments_per_message)
            return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_BODY", "attachment_ids must be a list of at most 4 valid attachment ids") } };
        for (attachment_ids) |id| {
            if (!wire.validAttachmentId(id))
                return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_BODY", "attachment_ids must be a list of at most 4 valid attachment ids") } };
        }
        if (attachment_ids.len == 0 and isBlank(body))
            return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_BODY", "body must be 1-4000 characters or empty with attachments") } };

        var chat_result = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return .{ .arena = arena, .outcome = .{ .failure = staticError("DB_ERROR", "Could not read chat") } };
        };
        if (chat_result == null) return .{ .arena = arena, .outcome = .{ .failure = staticError("UNKNOWN_CHAT", "Chat not found") } };
        const chat_status = chat_result.?.chat.status;
        chat_result.?.deinit();
        if (chat_status == .closed) return .{ .arena = arena, .outcome = .{ .failure = staticError("CHAT_CLOSED", "This chat is closed") } };

        const nonce = self.host.new_nonce(self.host.context) catch {
            return .{ .arena = arena, .outcome = .{ .failure = staticError("BUSY", "Could not generate a message id") } };
        };
        const client_id_bytes = clientMsgIdFromNonce(nonce) catch {
            return .{ .arena = arena, .outcome = .{ .failure = staticError("BUSY", "Could not generate a message id") } };
        };
        const client_msg_id = try out.dupe(u8, &client_id_bytes);
        const attachment_json = std.json.Stringify.valueAlloc(out, attachment_ids, .{ .whitespace = .minified }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        const created_at = self.nowUnix();
        const created_iso = try out.dupe(u8, &(store.formatUnixSeconds(created_at) catch {
            return .{ .arena = arena, .outcome = .{ .failure = staticError("DB_ERROR", "Invalid clock") } };
        }));
        self.store.enqueueMessage(client_msg_id, chat_id, body, attachment_json, created_at) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return .{ .arena = arena, .outcome = .{ .failure = staticError("DB_ERROR", "Could not queue message") } };
        };
        self.emitMessagesChanged(chat_id);
        const message = wire.Message{
            .id = "",
            .chat_id = try out.dupe(u8, chat_id),
            .direction = .user,
            .author = "You",
            .body = try out.dupe(u8, body),
            .attachments = &.{},
            .created_at = created_iso,
            .client_msg_id = client_msg_id,
            .state = .pending,
        };
        if (self.state == .online) self.flushOutbox();
        return .{ .arena = arena, .outcome = .{ .ok = message } };
    }

    pub fn closeChat(self: *Controller, allocator: std.mem.Allocator, chat_id: []const u8) !ChatResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const out = arena.allocator();
        if (self.stopping) return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_STATE", "Support service is stopping") } };
        if (!wire.validChatId(chat_id)) return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_BODY", "chat_id is invalid") } };
        var chat_result = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return .{ .arena = arena, .outcome = .{ .failure = staticError("DB_ERROR", "Could not read chat") } };
        };
        defer if (chat_result) |*owned| owned.deinit();
        if (chat_result == null) return .{ .arena = arena, .outcome = .{ .failure = staticError("UNKNOWN_CHAT", "Chat not found") } };
        if (chat_result.?.chat.status == .closed) {
            return .{ .arena = arena, .outcome = .{ .ok = try cloneChat(out, chat_result.?.chat) } };
        }
        switch (self.state) {
            .revoked => return .{ .arena = arena, .outcome = .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") } },
            .unregistered, .conflict => return .{ .arena = arena, .outcome = .{ .failure = staticError("INVALID_STATE", "Support is not available") } },
            else => {},
        }

        const nonce = self.host.new_nonce(self.host.context) catch {
            return .{ .arena = arena, .outcome = .{ .failure = staticError("BUSY", "Could not generate a close id") } };
        };
        const close_id = try out.dupe(u8, &nonce);
        self.store.setChatStatus(chat_id, .closed) catch |err| switch (err) {
            error.NotFound => return .{ .arena = arena, .outcome = .{ .failure = staticError("UNKNOWN_CHAT", "Chat not found") } },
            else => {
                self.logEvent(.warn, "db.error", @errorName(err));
                return .{ .arena = arena, .outcome = .{ .failure = staticError("DB_ERROR", "Could not close chat") } };
            },
        };
        self.store.enqueueClose(close_id, chat_id, self.nowUnix()) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            return .{ .arena = arena, .outcome = .{ .failure = staticError("DB_ERROR", "Could not queue close") } };
        };
        self.emitChatClosed(chat_id);
        self.emitMessagesChanged(chat_id);
        self.emitChatListChanged();

        const updated = self.store.getChat(self.allocator, chat_id) catch null;
        const result_chat: wire.Chat = if (updated) |owned_val| blk: {
            var owned = owned_val;
            defer owned.deinit();
            break :blk try cloneChat(out, owned.chat);
        } else blk: {
            var copy = chat_result.?.chat;
            copy.status = .closed;
            break :blk try cloneChat(out, copy);
        };
        if (self.state == .online) self.flushOutbox();
        return .{ .arena = arena, .outcome = .{ .ok = result_chat } };
    }

    fn cloneChat(allocator: std.mem.Allocator, chat: wire.Chat) !wire.Chat {
        return .{
            .chat_id = try allocator.dupe(u8, chat.chat_id),
            .subject = try allocator.dupe(u8, chat.subject),
            .status = chat.status,
            .short_code = try allocator.dupe(u8, chat.short_code),
            .created_at = try allocator.dupe(u8, chat.created_at),
            .last_activity = try allocator.dupe(u8, chat.last_activity),
            .expires_at = try allocator.dupe(u8, chat.expires_at),
        };
    }

    pub fn retryOutboxItem(self: *Controller, chat_id: []const u8, client_msg_id: []const u8) ActionOutcome {
        if (self.stopping) return .{ .failure = staticError("INVALID_STATE", "Support service is stopping") };
        if (self.state == .revoked) return .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") };
        self.store.retryOutboxItem(chat_id, client_msg_id, self.nowUnix()) catch |err| switch (err) {
            error.OutboxNotFound => return .{ .failure = staticError("NOT_FOUND", "Outbox item not found") },
            error.OutboxNotFailed => return .{ .failure = staticError("INVALID_STATE", "Outbox item is not failed") },
            else => return .{ .failure = staticError("DB_ERROR", "Could not retry outbox item") },
        };
        self.emitMessagesChanged(chat_id);
        if (self.state == .online) self.flushOutbox();
        return .{ .ok = {} };
    }

    pub fn discardOutboxItem(self: *Controller, chat_id: []const u8, client_msg_id: []const u8) ActionOutcome {
        if (self.stopping) return .{ .failure = staticError("INVALID_STATE", "Support service is stopping") };
        if (self.outbox_in_flight) |flight| {
            if (std.mem.eql(u8, flight.client_msg_id, client_msg_id))
                return .{ .failure = staticError("BUSY", "Outbox item is being sent") };
        }
        self.store.discardOutboxItem(chat_id, client_msg_id) catch |err| switch (err) {
            error.OutboxNotFound => return .{ .failure = staticError("NOT_FOUND", "Outbox item not found") },
            else => return .{ .failure = staticError("DB_ERROR", "Could not discard outbox item") },
        };
        self.emitMessagesChanged(chat_id);
        if (self.state == .online) self.flushOutbox();
        return .{ .ok = {} };
    }

    /// Fetch full history for one cached chat now (paged from the beginning so
    /// refreshed staff attachment URLs are picked up), merge/dedupe into the
    /// store and report the number of new messages.
    pub fn syncChat(self: *Controller, chat_id: []const u8, completion: SyncChatCompletion) void {
        const callback = completion.function orelse return;
        if (self.stopping) {
            callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support service is stopping") });
            return;
        }
        switch (self.state) {
            .revoked => {
                callback(completion.context, .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") });
                return;
            },
            .unregistered, .conflict => {
                callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support is not available") });
                return;
            },
            .online => {},
            else => {
                callback(completion.context, .{ .failure = staticError("OFFLINE", "Support service is offline") });
                return;
            },
        }
        if (!wire.validChatId(chat_id)) {
            callback(completion.context, .{ .failure = staticError("INVALID_BODY", "chat_id is invalid") });
            return;
        }
        const chat_info = self.store.getChat(self.allocator, chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            callback(completion.context, .{ .failure = staticError("DB_ERROR", "Could not read chat") });
            return;
        };
        if (chat_info == null) {
            callback(completion.context, .{ .failure = staticError("UNKNOWN_CHAT", "Chat not found") });
            return;
        }
        var info_owned = chat_info.?;
        defer info_owned.deinit();

        const chat_copy = self.allocator.dupe(u8, chat_id) catch {
            callback(completion.context, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const pending = self.allocPending(.{ .sync_chat = .{
            .chat_id = chat_copy,
            .completion = completion,
        } }) catch {
            self.allocator.free(chat_copy);
            callback(completion.context, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const job: api.Job = .{ .get_messages = .{
            .chat_id = chat_id,
            .after = null,
            .limit = catchup_page_limit,
        } };
        if (!self.submitPending(pending, job, .interactive)) {
            pending.deinit();
            callback(completion.context, .{ .failure = staticError("NETWORK", "Support service is unreachable") });
        }
    }

    fn handleSyncChatResponse(self: *Controller, pending: *PendingApi, response: ApiResponse) bool {
        const k = &pending.kind.sync_chat;
        if (self.stopping) return false;
        if (response.outcome == .failure) {
            const info = response.outcome.failure.error_info;
            if (sameText(info.code, "DEVICE_REVOKED")) {
                self.handleRevoked(info);
            } else if (sameText(info.code, "CHAT_EXPIRED") or sameText(info.code, "UNKNOWN_CHAT")) {
                _ = self.store.removeChat(k.chat_id) catch false;
                const reason = if (sameText(info.code, "CHAT_EXPIRED")) "expired" else "unknown";
                self.emitChatRemoved(k.chat_id, reason);
                self.emitChatListChanged();
            } else if (sameText(info.code, "CHAT_CLOSED")) {
                self.handleChatClosedFromServer(k.chat_id);
            }
            notifySyncChat(k.completion, .{ .failure = info });
            return false;
        }
        if (response.outcome != .get_messages) {
            notifySyncChat(k.completion, .{ .failure = staticError("INVALID_RESPONSE", "Unexpected response from support service") });
            return false;
        }
        const page = response.outcome.get_messages;
        if (!std.mem.eql(u8, page.chat_id, k.chat_id)) {
            notifySyncChat(k.completion, .{ .failure = staticError("INVALID_RESPONSE", "Unexpected response from support service") });
            return false;
        }
        const merged = self.store.mergeMessages(page.messages) catch |err| switch (err) {
            error.NotFound => {
                notifySyncChat(k.completion, .{ .failure = staticError("UNKNOWN_CHAT", "Chat not found") });
                return false;
            },
            else => {
                self.logEvent(.warn, "db.error", @errorName(err));
                notifySyncChat(k.completion, .{ .failure = staticError("DB_ERROR", "Could not store messages") });
                return false;
            },
        };
        self.store.setChatLastSynced(k.chat_id, self.nowUnix()) catch {};
        k.new_messages +|= merged.inserted;
        if (merged.inserted > 0 or merged.updated > 0) {
            self.emitMessagesChanged(k.chat_id);
            if (merged.inserted > 0) self.emitChatListChanged();
        }
        k.pages +|= 1;
        if (page.messages.len == 0 or !page.has_more) {
            self.finishSyncChat(k, true);
            return false;
        }
        if (k.pages >= max_catchup_pages) {
            self.logEvent(.warn, "sync.page_cap", null);
            self.finishSyncChat(k, true);
            return false;
        }
        const last_id = page.messages[page.messages.len - 1].id;
        const cursor = self.allocator.dupe(u8, last_id) catch {
            notifySyncChat(k.completion, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return false;
        };
        if (k.cursor) |old| self.allocator.free(old);
        k.cursor = cursor;
        const job: api.Job = .{ .get_messages = .{
            .chat_id = k.chat_id,
            .after = k.cursor,
            .limit = catchup_page_limit,
        } };
        if (!self.submitPending(pending, job, .interactive)) {
            notifySyncChat(k.completion, .{ .failure = staticError("NETWORK", "Support service is unreachable") });
            return false;
        }
        return true;
    }

    fn finishSyncChat(self: *Controller, k: *SyncChatPending, ok: bool) void {
        if (!ok) {
            notifySyncChat(k.completion, .{ .failure = staticError("INVALID_STATE", "Sync failed") });
            return;
        }
        const chat_info = self.store.getChat(self.allocator, k.chat_id) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
            notifySyncChat(k.completion, .{ .failure = staticError("DB_ERROR", "Could not read chat") });
            return;
        };
        if (chat_info == null) {
            notifySyncChat(k.completion, .{ .failure = staticError("UNKNOWN_CHAT", "Chat not found") });
            return;
        }
        var owned = chat_info.?;
        defer owned.deinit();
        notifySyncChat(k.completion, .{ .ok = .{ .chat = owned.chat, .new_messages = k.new_messages } });
    }

    pub fn createAttachment(
        self: *Controller,
        chat_id: []const u8,
        filename: []const u8,
        size_bytes: u64,
        content_type: []const u8,
        completion: AttachmentCreatedCompletion,
    ) void {
        const callback = completion.function orelse return;
        if (self.stopping) {
            callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support service is stopping") });
            return;
        }
        switch (self.state) {
            .revoked => {
                callback(completion.context, .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") });
                return;
            },
            .unregistered, .conflict => {
                callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support is not available") });
                return;
            },
            else => {},
        }
        if (!wire.validChatId(chat_id)) {
            callback(completion.context, .{ .failure = staticError("INVALID_BODY", "chat_id is invalid") });
            return;
        }
        if (filename.len == 0 or filename.len > 255 or !std.unicode.utf8ValidateSlice(filename)) {
            callback(completion.context, .{ .failure = staticError("INVALID_BODY", "filename is required") });
            return;
        }
        for (filename) |byte| {
            if (byte < 0x20 or byte == 0x7f) {
                callback(completion.context, .{ .failure = staticError("INVALID_BODY", "filename is required") });
                return;
            }
        }
        if (size_bytes == 0 or size_bytes > wire.default_limits.max_attachment_bytes) {
            callback(completion.context, .{ .failure = staticError("ATTACHMENT_TOO_LARGE", "Attachments must be 1-10485760 bytes") });
            return;
        }
        if (!wire.validContentType(content_type)) {
            callback(completion.context, .{ .failure = staticError("INVALID_BODY", "content_type not allowed") });
            return;
        }
        const pending = self.allocPending(.{ .create_attachment = .{ .completion = completion } }) catch {
            callback(completion.context, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const job: api.Job = .{ .create_attachment = .{
            .chat_id = chat_id,
            .filename = filename,
            .size_bytes = size_bytes,
            .content_type = content_type,
        } };
        if (!self.submitPending(pending, job, .interactive)) {
            pending.deinit();
            callback(completion.context, .{ .failure = staticError("NETWORK", "Support service is unreachable") });
        }
    }

    pub fn attachmentUrl(
        self: *Controller,
        chat_id: []const u8,
        attachment_id: []const u8,
        completion: AttachmentUrlCompletion,
    ) void {
        const callback = completion.function orelse return;
        if (self.stopping) {
            callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support service is stopping") });
            return;
        }
        switch (self.state) {
            .revoked => {
                callback(completion.context, .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") });
                return;
            },
            .unregistered, .conflict => {
                callback(completion.context, .{ .failure = staticError("INVALID_STATE", "Support is not available") });
                return;
            },
            else => {},
        }
        if (!wire.validChatId(chat_id)) {
            callback(completion.context, .{ .failure = staticError("INVALID_BODY", "chat_id is invalid") });
            return;
        }
        if (!wire.validAttachmentId(attachment_id)) {
            callback(completion.context, .{ .failure = staticError("INVALID_BODY", "attachment_id is invalid") });
            return;
        }
        const pending = self.allocPending(.{ .attachment_url = .{ .completion = completion } }) catch {
            callback(completion.context, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const job: api.Job = .{ .attachment_url = .{
            .chat_id = chat_id,
            .attachment_id = attachment_id,
        } };
        if (!self.submitPending(pending, job, .interactive)) {
            pending.deinit();
            callback(completion.context, .{ .failure = staticError("NETWORK", "Support service is unreachable") });
        }
    }

    fn handleCreateAttachmentResponse(self: *Controller, pending: *PendingApi, response: ApiResponse) void {
        const completion = pending.kind.create_attachment.completion;
        if (response.outcome == .failure) {
            const info = response.outcome.failure.error_info;
            if (sameText(info.code, "DEVICE_REVOKED")) self.handleRevoked(info);
            notifyAttachmentCreated(completion, .{ .failure = info });
            return;
        }
        if (response.outcome != .create_attachment) {
            notifyAttachmentCreated(completion, .{ .failure = staticError("INVALID_RESPONSE", "Unexpected response from support service") });
            return;
        }
        notifyAttachmentCreated(completion, .{ .ok = response.outcome.create_attachment });
    }

    fn handleAttachmentUrlResponse(self: *Controller, pending: *PendingApi, response: ApiResponse) void {
        const completion = pending.kind.attachment_url.completion;
        if (response.outcome == .failure) {
            const info = response.outcome.failure.error_info;
            if (sameText(info.code, "DEVICE_REVOKED")) self.handleRevoked(info);
            notifyAttachmentUrl(completion, .{ .failure = info });
            return;
        }
        if (response.outcome != .attachment_url) {
            notifyAttachmentUrl(completion, .{ .failure = staticError("INVALID_RESPONSE", "Unexpected response from support service") });
            return;
        }
        notifyAttachmentUrl(completion, .{ .ok = response.outcome.attachment_url });
    }

    pub fn openChat(
        self: *Controller,
        subject: []const u8,
        body: []const u8,
        include_system_info: bool,
        completion: OpenChatCompletion,
    ) void {
        if (self.stopping) {
            notifyOpen(completion, .{ .failure = staticError("INVALID_STATE", "Support service is stopping") });
            return;
        }
        if (self.state == .revoked) {
            notifyOpen(completion, .{ .failure = staticError("DEVICE_REVOKED", "Support access for this device has been revoked.") });
            return;
        }
        if (self.state == .conflict or self.state == .unregistered) {
            notifyOpen(completion, .{ .failure = staticError("INVALID_STATE", "Support is not available") });
            return;
        }
        const trimmed = std.mem.trim(u8, subject, std.ascii.whitespace[0..]);
        if (!wire.validSubject(trimmed)) {
            notifyOpen(completion, .{ .failure = staticError("INVALID_BODY", "subject must be 1-100 characters") });
            return;
        }
        const body_count = wire.codepointCount(body) orelse {
            notifyOpen(completion, .{ .failure = staticError("INVALID_BODY", "message must be 1-4000 characters") });
            return;
        };
        if (body_count < 1 or body_count > wire.max_message_chars) {
            notifyOpen(completion, .{ .failure = staticError("INVALID_BODY", "message must be 1-4000 characters") });
            return;
        }

        if (!self.ensurePendingCreate(trimmed, body, include_system_info)) {
            notifyOpen(completion, .{ .failure = staticError("BUSY", "Could not generate a chat id") });
            return;
        }
        const pending_create = &self.pending_create.?;
        const client_copy = self.allocator.dupe(u8, &pending_create.client_msg_id) catch {
            notifyOpen(completion, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const subject_copy = self.allocator.dupe(u8, pending_create.subject) catch {
            self.allocator.free(client_copy);
            notifyOpen(completion, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const body_copy = self.allocator.dupe(u8, pending_create.body) catch {
            self.allocator.free(client_copy);
            self.allocator.free(subject_copy);
            notifyOpen(completion, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        const pending = self.allocator.create(PendingApi) catch {
            self.allocator.free(client_copy);
            self.allocator.free(subject_copy);
            self.allocator.free(body_copy);
            notifyOpen(completion, .{ .failure = staticError("DB_ERROR", "Out of memory") });
            return;
        };
        pending.* = .{
            .controller = self,
            .kind = .{ .open_chat = .{
                .client_msg_id = client_copy,
                .subject = subject_copy,
                .message = body_copy,
                .include_system_info = include_system_info,
                .attempt = 0,
                .completion = completion,
            } },
        };
        if (!self.submitOpenChat(pending)) {
            finishOpenChatFailure(&pending.kind.open_chat, staticError("NETWORK", "Support service is unreachable"));
            pending.deinit();
        }
    }

    fn ensurePendingCreate(self: *Controller, subject: []const u8, body: []const u8, include_system_info: bool) bool {
        if (self.pending_create) |*existing| {
            if (existing.include_system_info == include_system_info and
                std.mem.eql(u8, existing.subject, subject) and
                std.mem.eql(u8, existing.body, body))
            {
                return true;
            }
            existing.deinit(self.allocator);
            self.pending_create = null;
        }
        const nonce = self.host.new_nonce(self.host.context) catch return false;
        const subject_copy = self.allocator.dupe(u8, subject) catch return false;
        errdefer self.allocator.free(subject_copy);
        const body_copy = self.allocator.dupe(u8, body) catch {
            self.allocator.free(subject_copy);
            return false;
        };
        self.pending_create = .{
            .client_msg_id = nonce,
            .subject = subject_copy,
            .body = body_copy,
            .include_system_info = include_system_info,
        };
        return true;
    }

    fn openChatSystemInfo(self: *Controller, include_system_info: bool) ?wire.SystemInfo {
        if (!include_system_info) return null;
        if (self.host.system_info) |cb| {
            const info = cb(self.host.context);
            if (!info.isEmpty()) return info;
        }
        return .{ .app_version = self.identity.appVersion() };
    }

    fn submitOpenChat(self: *Controller, pending: *PendingApi) bool {
        const k = &pending.kind.open_chat;
        const job: api.Job = .{ .create_chat = .{
            .subject = k.subject,
            .message = k.message,
            .client_msg_id = k.client_msg_id,
            .system_info = self.openChatSystemInfo(k.include_system_info),
        } };
        return self.submitPending(pending, job, .interactive);
    }

    fn handleOpenChatResponse(self: *Controller, pending: *PendingApi, response: ApiResponse) bool {
        const k = &pending.kind.open_chat;
        if (response.outcome == .failure) {
            const failure = response.outcome.failure;
            const info = failure.error_info;
            if (sameText(info.code, "DEVICE_REVOKED")) {
                self.handleRevoked(info);
                finishOpenChatFailure(k, info);
                return false;
            }
            if (failure.create_retry_safe and k.attempt == 0 and !sameText(info.code, "RATE_LIMITED")) {
                k.attempt = 1;
                if (!self.submitOpenChat(pending)) {
                    finishOpenChatFailure(k, staticError("NETWORK", "Support service is unreachable"));
                    return false;
                }
                return true;
            }
            finishOpenChatFailure(k, info);
            return false;
        }

        const created = response.outcome.create_chat;
        self.store.upsertChat(&created.chat) catch |err| {
            self.logEvent(.warn, "db.error", @errorName(err));
        };
        const inserted = self.store.insertMessage(&created.message) catch |err| switch (err) {
            error.NotFound => false,
            else => blk: {
                self.logEvent(.warn, "db.error", @errorName(err));
                break :blk false;
            },
        };
        self.clearPendingCreateIf(k.client_msg_id);
        self.emitMessagesChanged(created.chat.chat_id);
        if (inserted) self.emitChatListChanged();
        if (k.completion.function) |cb| {
            cb(k.completion.context, .{ .success = .{ .chat = created.chat, .message = created.message } });
        }
        return false;
    }

    // ------------------------------------------------------------ API plumbing

    fn allocPending(self: *Controller, kind: ApiKind) !*PendingApi {
        const pending = try self.allocator.create(PendingApi);
        pending.* = .{ .controller = self, .kind = kind };
        return pending;
    }

    fn submitPending(self: *Controller, pending: *PendingApi, job: api.Job, priority: api.Priority) bool {
        if (self.stopping) return false;
        self.pending_api_count += 1;
        const ok = self.host.submit_api(self.host.context, job, priority, .{
            .context = pending,
            .function = pendingApiCallback,
        });
        if (!ok) self.pending_api_count -|= 1;
        return ok;
    }

    fn pendingApiCallback(context: ?*anyopaque, response: ApiResponse) void {
        const pending: *PendingApi = @ptrCast(@alignCast(context.?));
        const self = pending.controller;
        self.pending_api_count -|= 1;
        self.handleApiResponse(pending, response);
    }

    fn handleApiResponse(self: *Controller, pending: *PendingApi, response: ApiResponse) void {
        if (self.stopping) {
            notifyPendingStopping(pending);
            pending.deinit();
            return;
        }
        self.handleResponseOffset(response);
        switch (pending.kind) {
            .register => {
                self.handleRegistrationResponse(response);
                pending.deinit();
            },
            .handshake_probe => |k| {
                self.handleProbeResponse(response, k.epoch);
                pending.deinit();
            },
            .catchup_list => |k| {
                self.handleCatchupListResponse(response, k.epoch, k.initial);
                pending.deinit();
            },
            .catchup_messages => |k| {
                self.handleCatchupMessagesResponse(response, k.epoch);
                pending.deinit();
            },
            .outbox => {
                self.handleOutboxResponse(response);
                pending.deinit();
            },
            .open_chat => {
                const keep = self.handleOpenChatResponse(pending, response);
                if (!keep) pending.deinit();
            },
            .sync_chat => {
                const keep = self.handleSyncChatResponse(pending, response);
                if (!keep) pending.deinit();
            },
            .create_attachment => {
                self.handleCreateAttachmentResponse(pending, response);
                pending.deinit();
            },
            .attachment_url => {
                self.handleAttachmentUrlResponse(pending, response);
                pending.deinit();
            },
        }
    }
};

fn finishOpenChatFailure(k: *const OpenChatPending, info: wire.ErrorInfo) void {
    notifyOpen(k.completion, .{ .failure = info });
}

/// The shutdown drain delivers a failure for every in-flight job; forward it
/// to interactive callers so no D-Bus invocation is left unanswered.
fn notifyPendingStopping(pending: *PendingApi) void {
    const failure = staticError("INVALID_STATE", "Support service is stopping");
    switch (pending.kind) {
        .open_chat => |k| notifyOpen(k.completion, .{ .failure = failure }),
        .sync_chat => |k| notifySyncChat(k.completion, .{ .failure = failure }),
        .create_attachment => |k| notifyAttachmentCreated(k.completion, .{ .failure = failure }),
        .attachment_url => |k| notifyAttachmentUrl(k.completion, .{ .failure = failure }),
        else => {},
    }
}

fn notifyOpen(completion: OpenChatCompletion, outcome: OpenChatOutcome) void {
    if (completion.function) |cb| cb(completion.context, outcome);
}

fn notifySyncChat(completion: SyncChatCompletion, outcome: SyncChatOutcome) void {
    if (completion.function) |cb| cb(completion.context, outcome);
}

fn notifyAttachmentCreated(completion: AttachmentCreatedCompletion, outcome: AttachmentCreatedOutcome) void {
    if (completion.function) |cb| cb(completion.context, outcome);
}

fn notifyAttachmentUrl(completion: AttachmentUrlCompletion, outcome: AttachmentUrlOutcome) void {
    if (completion.function) |cb| cb(completion.context, outcome);
}

fn parseAttachmentIds(allocator: std.mem.Allocator, json_text: []const u8) ![]const []const u8 {
    if (json_text.len > 64 * 1024) return error.InvalidAttachments;
    const ids = std.json.parseFromSliceLeaky([]const []const u8, allocator, json_text, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidAttachments;
    if (ids.len > wire.max_attachments_per_message) return error.InvalidAttachments;
    for (ids) |id| {
        if (!wire.validAttachmentId(id)) return error.InvalidAttachments;
    }
    return ids;
}

test "rollover delay uses the full ±5 minute jitter range" {
    try std.testing.expectEqual(default_rollover_min_ms, rolloverDelayMs(0, default_rollover_min_ms, default_rollover_max_ms));
    try std.testing.expectEqual(@as(u32, 6_600_000), rolloverDelayMs(500, default_rollover_min_ms, default_rollover_max_ms));
    try std.testing.expectEqual(default_rollover_max_ms, rolloverDelayMs(1000, default_rollover_min_ms, default_rollover_max_ms));
    try std.testing.expectEqual(default_rollover_max_ms, rolloverDelayMs(99_999, default_rollover_min_ms, default_rollover_max_ms));
    try std.testing.expectEqual(@as(u32, 1234), rolloverDelayMs(500, 1234, 1234));
}

// ------------------------------------------------------------------- tests

const fake_device_id = "cb68a62a2740c9cf2468df253f0b2478dda5de9d9e42855e2a7c50cfa2c94cd4";
const test_chat_a = "dvr_abcdefghijklmnopqrstuvwxyz";
const test_chat_b = "dvr_bbbbbbbbbbbbbbbbbbbbbbbbbb";
const test_chat_c = "dvr_cccccccccccccccccccccccccc";
const test_att_id = "att_0123456789abcdef0123456789abcdef";

fn testChat(id: []const u8, status: wire.ChatStatus) wire.Chat {
    return .{
        .chat_id = id,
        .subject = "Printer",
        .status = status,
        .short_code = "A1B2C3D4",
        .created_at = "2026-12-17T11:00:00Z",
        .last_activity = "2026-12-17T11:30:00Z",
        .expires_at = "2027-01-16T11:30:00Z",
    };
}

fn testMessage(id: []const u8, chat_id: []const u8, direction: wire.Direction, body: []const u8, client_msg_id: ?[]const u8) wire.Message {
    return .{
        .id = id,
        .chat_id = chat_id,
        .direction = direction,
        .author = if (direction == .user) "You" else "Support",
        .body = body,
        .created_at = "2026-12-17T11:31:00Z",
        .client_msg_id = client_msg_id,
    };
}

fn failureOutcome(code: []const u8, message: []const u8, retry_after: ?u32, status: u16, safe: bool) api.Outcome {
    return .{ .failure = .{
        .error_info = .{ .code = code, .message = message, .retry_after = retry_after },
        .http_status = status,
        .kind = .api,
        .create_retry_safe = safe,
    } };
}

const RemovedEvent = struct {
    chat_id: []u8,
    reason: []u8,
};

const LogEvent = struct {
    level: log.Level,
    event: []u8,
    detail: ?[]u8,
};

const FakeHost = struct {
    allocator: std.mem.Allocator,
    now: i64 = 1_797_508_800,
    jitter_value: u32 = 500,
    nonce_counter: u32 = 0,
    submit_ok: bool = true,
    ws_connect_ok: bool = true,
    pending: std.ArrayList(*Submission) = .empty,
    ws_urls: std.ArrayList([]u8) = .empty,
    ws_cancel_count: u32 = 0,
    persist_count: u32 = 0,
    timer_delay: [timer_count_for_test]u32 = @splat(0),
    timer_armed: [timer_count_for_test]bool = @splat(false),
    states: std.ArrayList(wire.ConnectionState) = .empty,
    messages_changed: std.ArrayList([]u8) = .empty,
    chat_list_changed_count: u32 = 0,
    chat_closed: std.ArrayList([]u8) = .empty,
    chat_removed: std.ArrayList(RemovedEvent) = .empty,
    message_received_count: u32 = 0,
    logs: std.ArrayList(LogEvent) = .empty,
    system_info: wire.SystemInfo = .{ .os_version = "Devario OS test", .kernel = "6.12-test", .app_version = "0.1.0" },

    const timer_count_for_test = @backingInt(TimerKind.purge) + 1;

    fn deinit(self: *FakeHost) void {
        for (self.pending.items) |sub| sub.deinit();
        self.pending.deinit(self.allocator);
        for (self.ws_urls.items) |url| self.allocator.free(url);
        self.ws_urls.deinit(self.allocator);
        self.states.deinit(self.allocator);
        for (self.messages_changed.items) |id| self.allocator.free(id);
        self.messages_changed.deinit(self.allocator);
        for (self.chat_closed.items) |id| self.allocator.free(id);
        self.chat_closed.deinit(self.allocator);
        for (self.chat_removed.items) |event| {
            self.allocator.free(event.chat_id);
            self.allocator.free(event.reason);
        }
        self.chat_removed.deinit(self.allocator);
        for (self.logs.items) |item| {
            self.allocator.free(item.event);
            if (item.detail) |detail| self.allocator.free(detail);
        }
        self.logs.deinit(self.allocator);
    }

    fn nowUnix(ctx: ?*anyopaque) i64 {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        return self.now;
    }

    fn jitterSample(ctx: ?*anyopaque) u32 {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        return self.jitter_value;
    }

    fn newNonce(ctx: ?*anyopaque) error{NonceUnavailable}!signing.Nonce {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.nonce_counter += 1;
        var nonce: signing.Nonce = undefined;
        _ = std.fmt.bufPrint(&nonce, "00000000-0000-4000-8000-{d:0>12}", .{self.nonce_counter}) catch
            return error.NonceUnavailable;
        if (!signing.validUuidV4(&nonce)) return error.NonceUnavailable;
        return nonce;
    }

    fn submitApi(ctx: ?*anyopaque, job: api.Job, priority: api.Priority, completion: ApiCompletion) bool {
        _ = priority;
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        if (!self.submit_ok) return false;
        const sub = self.allocator.create(Submission) catch return false;
        sub.* = .{
            .allocator = self.allocator,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .job = undefined,
            .completion = completion,
        };
        sub.job = copyJobForTest(sub.arena.allocator(), job) catch {
            sub.deinit();
            return false;
        };
        self.pending.append(self.allocator, sub) catch {
            sub.deinit();
            return false;
        };
        return true;
    }

    fn wsConnect(ctx: ?*anyopaque, url: []const u8) bool {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        if (!self.ws_connect_ok) return false;
        const copy = self.allocator.dupe(u8, url) catch return false;
        self.ws_urls.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            return false;
        };
        return true;
    }

    fn wsCancel(ctx: ?*anyopaque) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.ws_cancel_count += 1;
    }

    fn armTimer(ctx: ?*anyopaque, kind: TimerKind, delay_ms: u32) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const idx = @backingInt(kind);
        self.timer_delay[idx] = delay_ms;
        self.timer_armed[idx] = true;
    }

    fn cancelTimer(ctx: ?*anyopaque, kind: TimerKind) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const idx = @backingInt(kind);
        self.timer_delay[idx] = 0;
        self.timer_armed[idx] = false;
    }

    fn persistIdentity(ctx: ?*anyopaque) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.persist_count += 1;
    }

    fn logEvent(ctx: ?*anyopaque, level: log.Level, event: []const u8, detail: ?[]const u8) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const event_copy = self.allocator.dupe(u8, event) catch return;
        const detail_copy: ?[]u8 = if (detail) |value| self.allocator.dupe(u8, value) catch null else null;
        self.logs.append(self.allocator, .{ .level = level, .event = event_copy, .detail = detail_copy }) catch {
            self.allocator.free(event_copy);
            if (detail_copy) |value| self.allocator.free(value);
        };
    }

    fn systemInfo(ctx: ?*anyopaque) wire.SystemInfo {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        return self.system_info;
    }

    fn onState(ctx: ?*anyopaque, state: wire.ConnectionState) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.states.append(self.allocator, state) catch {};
    }

    fn onMessageReceived(ctx: ?*anyopaque, _: []const u8, _: *const wire.Message) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.message_received_count += 1;
    }

    fn onMessagesChanged(ctx: ?*anyopaque, chat_id: []const u8) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const copy = self.allocator.dupe(u8, chat_id) catch return;
        self.messages_changed.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    fn onChatListChanged(ctx: ?*anyopaque) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        self.chat_list_changed_count += 1;
    }

    fn onChatClosed(ctx: ?*anyopaque, chat_id: []const u8) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const copy = self.allocator.dupe(u8, chat_id) catch return;
        self.chat_closed.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    fn onChatRemoved(ctx: ?*anyopaque, chat_id: []const u8, reason: []const u8) void {
        const self: *FakeHost = @ptrCast(@alignCast(ctx.?));
        const id_copy = self.allocator.dupe(u8, chat_id) catch return;
        const reason_copy = self.allocator.dupe(u8, reason) catch {
            self.allocator.free(id_copy);
            return;
        };
        self.chat_removed.append(self.allocator, .{ .chat_id = id_copy, .reason = reason_copy }) catch {
            self.allocator.free(id_copy);
            self.allocator.free(reason_copy);
        };
    }

    fn host(self: *FakeHost) Host {
        return .{
            .context = self,
            .now_unix = nowUnix,
            .jitter_sample = jitterSample,
            .new_nonce = newNonce,
            .submit_api = submitApi,
            .ws_connect = wsConnect,
            .ws_cancel = wsCancel,
            .arm_timer = armTimer,
            .cancel_timer = cancelTimer,
            .persist_identity = persistIdentity,
            .log_event = logEvent,
            .system_info = systemInfo,
            .listener = .{
                .state_changed = onState,
                .message_received = onMessageReceived,
                .messages_changed = onMessagesChanged,
                .chat_list_changed = onChatListChanged,
                .chat_closed = onChatClosed,
                .chat_removed = onChatRemoved,
            },
        };
    }

    fn findJob(self: *FakeHost, tag: std.meta.Tag(api.Job)) ?usize {
        for (self.pending.items, 0..) |sub, index| {
            if (std.meta.activeTag(sub.job) == tag) return index;
        }
        return null;
    }

    fn jobCount(self: *FakeHost) usize {
        return self.pending.items.len;
    }

    fn deliver(self: *FakeHost, index: usize, outcome: api.Outcome) void {
        self.deliverResponse(index, .{ .outcome = outcome });
    }

    fn deliverResponse(self: *FakeHost, index: usize, response: ApiResponse) void {
        const sub = self.pending.orderedRemove(index);
        const completion = sub.completion;
        const callback_context = completion.context;
        const callback = completion.function;
        callback(callback_context, response);
        sub.deinit();
    }
};

const Submission = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    job: api.Job,
    completion: ApiCompletion,

    fn deinit(self: *Submission) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

fn dupeOpt(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    const text = value orelse return null;
    return try arena.dupe(u8, text);
}

fn copyJobForTest(arena: std.mem.Allocator, job: api.Job) !api.Job {
    switch (job) {
        .healthz, .register, .list_chats => return job,
        .create_chat => |req| {
            var info: ?wire.SystemInfo = null;
            if (req.system_info) |raw| {
                info = .{
                    .os_version = try dupeOpt(arena, raw.os_version),
                    .kernel = try dupeOpt(arena, raw.kernel),
                    .app_version = try dupeOpt(arena, raw.app_version),
                };
            }
            return .{ .create_chat = .{
                .subject = try arena.dupe(u8, req.subject),
                .message = try arena.dupe(u8, req.message),
                .client_msg_id = try arena.dupe(u8, req.client_msg_id),
                .system_info = info,
            } };
        },
        .get_messages => |req| return .{ .get_messages = .{
            .chat_id = try arena.dupe(u8, req.chat_id),
            .after = try dupeOpt(arena, req.after),
            .limit = req.limit,
        } },
        .send_message => |req| {
            const ids = try arena.alloc([]const u8, req.attachment_ids.len);
            for (req.attachment_ids, 0..) |id, index| ids[index] = try arena.dupe(u8, id);
            return .{ .send_message = .{
                .chat_id = try arena.dupe(u8, req.chat_id),
                .body = try arena.dupe(u8, req.body),
                .client_msg_id = try arena.dupe(u8, req.client_msg_id),
                .attachment_ids = ids,
            } };
        },
        .close_chat => |req| return .{ .close_chat = .{ .chat_id = try arena.dupe(u8, req.chat_id) } },
        .create_attachment => |req| return .{ .create_attachment = .{
            .chat_id = try arena.dupe(u8, req.chat_id),
            .filename = try arena.dupe(u8, req.filename),
            .size_bytes = req.size_bytes,
            .content_type = try arena.dupe(u8, req.content_type),
        } },
        .attachment_url => |req| return .{ .attachment_url = .{
            .chat_id = try arena.dupe(u8, req.chat_id),
            .attachment_id = try arena.dupe(u8, req.attachment_id),
        } },
    }
}

const TestEnv = struct {
    fake: FakeHost,
    store: store.Store,
    identity: identity.Identity,
    controller: Controller,

    fn init(self: *TestEnv, tmp: *std.testing.TmpDir, registered: bool) !void {
        self.fake = .{ .allocator = std.testing.allocator };
        var path_buf: [512]u8 = undefined;
        const db_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/state.db", .{tmp.sub_path});
        self.store = try store.Store.open(std.testing.io, std.testing.allocator, db_path);
        var machine_id: signing.MachineId = undefined;
        @memcpy(&machine_id, "0123456789abcdef0123456789abcdef");
        var seed: signing.Seed = undefined;
        for (&seed, 0..) |*byte, index| byte.* = @intCast(index);
        self.identity = try identity.initialIdentity(machine_id, seed, "0.1.0");
        if (registered) try self.identity.setRegisteredAt("2026-12-17T12:00:00Z");
        self.controller = try Controller.init(std.testing.allocator, &self.store, &self.identity, .{
            .ws_url = "wss://ws.example.test/prod",
            .allow_insecure_http = false,
            .key_pair = try signing.keyPairFromSeed(seed),
            .host = self.fake.host(),
        });
    }

    fn deinit(self: *TestEnv) void {
        self.controller.deinit();
        self.store.deinit();
        self.fake.deinit();
    }

    fn startOnline(self: *TestEnv) !void {
        try self.controller.start();
        self.controller.onWsConnected();
        try std.testing.expect(self.fake.findJob(.list_chats) != null);
        const index = self.fake.findJob(.list_chats).?;
        self.fake.deliver(index, .{ .list_chats = .{ .chats = &.{} } });
        try std.testing.expectEqual(wire.ConnectionState.online, self.controller.connectionState());
    }

    fn addOpenChat(self: *TestEnv, chat_id: []const u8) !void {
        const chat = testChat(chat_id, .open);
        try self.store.upsertChat(&chat);
    }
};

fn expectRegisterTransition(env: *TestEnv) !void {
    try env.controller.start();
    const index = env.fake.findJob(.register).?;
    var device_buf: [64]u8 = undefined;
    @memcpy(&device_buf, fake_device_id);
    env.fake.deliver(index, .{ .register = .{
        .device_id = &device_buf,
        .registered_at = "2026-12-17T12:00:00Z",
        .created = true,
    } });
}

test "controller registers, connects with a signed URL, catches up and goes online" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, false);
    defer env.deinit();

    try env.controller.start();
    try std.testing.expectEqual(wire.ConnectionState.unregistered, env.controller.connectionState());
    try std.testing.expectEqual(@as(usize, 1), env.fake.jobCount());
    try std.testing.expect(env.fake.findJob(.register) != null);

    var device_buf: [64]u8 = undefined;
    @memcpy(&device_buf, fake_device_id);
    const reg_index = env.fake.findJob(.register).?;
    env.fake.deliver(reg_index, .{ .register = .{
        .device_id = &device_buf,
        .registered_at = "2026-12-17T12:00:00Z",
        .created = true,
    } });

    try std.testing.expectEqual(wire.ConnectionState.connecting, env.controller.connectionState());
    try std.testing.expectEqualStrings(fake_device_id, env.identity.deviceId());
    try std.testing.expectEqualStrings("2026-12-17T12:00:00Z", env.identity.registeredAt());
    try std.testing.expectEqual(@as(u32, 1), env.fake.persist_count);
    try std.testing.expectEqual(@as(usize, 1), env.fake.ws_urls.items.len);
    try std.testing.expect(std.mem.startsWith(u8, env.fake.ws_urls.items[0], "wss://ws.example.test/prod?"));
    try std.testing.expect(std.mem.indexOf(u8, env.fake.ws_urls.items[0], "device_id=") != null);
    try std.testing.expect(std.mem.indexOf(u8, env.fake.ws_urls.items[0], "timestamp=1797508800") != null);
    try std.testing.expect(std.mem.indexOf(u8, env.fake.ws_urls.items[0], "nonce=00000000-0000-4000-8000-000000000001") != null);
    try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.purge)]);
    try std.testing.expect(!env.fake.timer_armed[@backingInt(TimerKind.rollover)]);

    env.controller.onWsConnected();
    try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.rollover)]);
    try std.testing.expectEqual(
        rolloverDelayMs(env.fake.jitter_value, default_rollover_min_ms, default_rollover_max_ms),
        env.fake.timer_delay[@backingInt(TimerKind.rollover)],
    );
    const list_index = env.fake.findJob(.list_chats).?;
    env.fake.deliver(list_index, .{ .list_chats = .{ .chats = &.{} } });
    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());
    try std.testing.expect(env.controller.lastError() == null);
    try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.purge)]);
}

test "registration retry schedule, terminal conflict and rejected attestation stop rules" {
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, false);
        defer env.deinit();
        env.fake.jitter_value = 1000;

        try env.controller.start();
        const first = env.fake.findJob(.register).?;
        env.fake.deliver(first, failureOutcome("NETWORK", "unreachable", null, 0, false));
        try std.testing.expectEqual(wire.ConnectionState.unregistered, env.controller.connectionState());
        try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.registration_retry)]);
        try std.testing.expectEqual(@as(u32, 1000), env.fake.timer_delay[@backingInt(TimerKind.registration_retry)]);

        env.controller.onTimer(.registration_retry);
        const second = env.fake.findJob(.register).?;
        env.fake.deliver(second, failureOutcome("RATE_LIMITED", "slow", 42, 429, false));
        try std.testing.expectEqual(@as(u32, 42_000), env.fake.timer_delay[@backingInt(TimerKind.registration_retry)]);

        env.controller.onTimer(.registration_retry);
        const third = env.fake.findJob(.register).?;
        env.fake.deliver(third, failureOutcome("DEVICE_KEY_CONFLICT", "conflict", null, 409, false));
        try std.testing.expectEqual(wire.ConnectionState.conflict, env.controller.connectionState());
        try std.testing.expect(!env.fake.timer_armed[@backingInt(TimerKind.registration_retry)]);
        try std.testing.expectEqual(@as(usize, 0), env.fake.jobCount());
        try std.testing.expectEqualStrings("DEVICE_KEY_CONFLICT", env.controller.lastError().?.code);
        try std.testing.expectEqual(@as(usize, 0), env.fake.ws_urls.items.len);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, false);
        defer env.deinit();

        try env.controller.start();
        const first = env.fake.findJob(.register).?;
        env.fake.deliver(first, failureOutcome("INVALID_ATTESTATION", "denied", null, 401, false));
        try std.testing.expectEqual(wire.ConnectionState.unregistered, env.controller.connectionState());
        try std.testing.expect(!env.fake.timer_armed[@backingInt(TimerKind.registration_retry)]);
        try std.testing.expectEqual(@as(usize, 0), env.fake.jobCount());
        try std.testing.expectEqualStrings("INVALID_ATTESTATION", env.controller.lastError().?.code);

        // Explicit retry is allowed after a halted rejection.
        const action = env.controller.requestRegister();
        try std.testing.expect(action == .ok);
        try std.testing.expect(env.fake.findJob(.register) != null);
        const retry = env.fake.findJob(.register).?;
        env.fake.deliver(retry, failureOutcome("DEVICE_REVOKED", "revoked", null, 403, false));
        try std.testing.expectEqual(wire.ConnectionState.revoked, env.controller.connectionState());
    }
}

test "ws reconnect backoff stays within jitter bounds and resets after catch-up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();
    env.fake.jitter_value = 1000;

    try env.controller.start();
    try std.testing.expectEqual(wire.ConnectionState.connecting, env.controller.connectionState());
    const first_url = env.fake.ws_urls.items[0].len;

    const expected_base = [_]u32{ 1, 2, 4, 8, 16, 32, 60 };
    for (expected_base, 1..) |base, attempt| {
        env.controller.onWsClosed(.{ .reason = .network });
        try std.testing.expectEqual(wire.ConnectionState.offline, env.controller.connectionState());
        try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.ws_backoff)]);
        const delay_s = env.fake.timer_delay[@backingInt(TimerKind.ws_backoff)] / 1000;
        const bounds = outbox.jitterBounds(base);
        try std.testing.expect(delay_s >= bounds.min and delay_s <= bounds.max);
        try std.testing.expectEqual(outbox.jitteredBackoff(@intCast(attempt), 1000), delay_s);

        env.controller.onTimer(.ws_backoff);
        try std.testing.expectEqual(wire.ConnectionState.connecting, env.controller.connectionState());
        try std.testing.expectEqual(@as(usize, attempt + 1), env.fake.ws_urls.items.len);
        try std.testing.expect(!std.mem.eql(u8, env.fake.ws_urls.items[attempt - 1], env.fake.ws_urls.items[attempt]));
    }
    try std.testing.expect(env.fake.ws_urls.items[0].len > 0);
    _ = first_url;

    // A successful catch-up resets the reconnect backoff to the first step.
    env.controller.onWsConnected();
    const list_index = env.fake.findJob(.list_chats).?;
    env.fake.deliver(list_index, .{ .list_chats = .{ .chats = &.{} } });
    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());
    env.controller.onWsClosed(.{ .reason = .server_close });
    try std.testing.expectEqual(wire.ConnectionState.offline, env.controller.connectionState());
    try std.testing.expectEqual(@as(u32, 1000), env.fake.timer_delay[@backingInt(TimerKind.ws_backoff)]);
}

test "rollover closes, reconnects with a fresh URL and catches up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();

    try env.startOnline();
    try std.testing.expectEqual(@as(usize, 1), env.fake.ws_urls.items.len);
    const first_url = try std.testing.allocator.dupe(u8, env.fake.ws_urls.items[0]);
    defer std.testing.allocator.free(first_url);

    env.controller.onTimer(.rollover);
    try std.testing.expectEqual(wire.ConnectionState.connecting, env.controller.connectionState());
    try std.testing.expectEqual(@as(u32, 1), env.fake.ws_cancel_count);
    try std.testing.expect(!env.fake.timer_armed[@backingInt(TimerKind.ws_backoff)]);

    env.controller.onWsClosed(.{ .reason = .requested });
    try std.testing.expectEqual(@as(usize, 2), env.fake.ws_urls.items.len);
    try std.testing.expect(!std.mem.eql(u8, first_url, env.fake.ws_urls.items[1]));
    try std.testing.expectEqual(wire.ConnectionState.connecting, env.controller.connectionState());

    env.controller.onWsConnected();
    try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.rollover)]);
    const list_index = env.fake.findJob(.list_chats).?;
    env.fake.deliver(list_index, .{ .list_chats = .{ .chats = &.{} } });
    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());
}

test "catch-up pages until has_more is false, dedupes and catches per-chat removal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();
    try env.controller.start();

    env.controller.onWsConnected();
    const list_index = env.fake.findJob(.list_chats).?;
    const chats = [_]wire.Chat{ testChat(test_chat_a, .open), testChat(test_chat_b, .open) };
    env.fake.deliver(list_index, .{ .list_chats = .{ .chats = &chats } });

    // First open chat page 1 (ordered by store last_activity/created_at then id).
    var first_job = env.fake.findJob(.get_messages).?;
    const msg10 = testMessage("10", test_chat_a, .staff, "a10", null);
    const msg20 = testMessage("20", test_chat_a, .staff, "a20", null);
    const page1 = [_]wire.Message{ msg10, msg20 };
    env.fake.deliver(first_job, .{ .get_messages = .{
        .chat_id = test_chat_a,
        .messages = &page1,
        .has_more = true,
    } });

    first_job = env.fake.findJob(.get_messages).?;
    _ = env.fake.pending.items[first_job].job.get_messages.after orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("20", env.fake.pending.items[first_job].job.get_messages.after.?);
    try std.testing.expectEqual(@as(u32, catchup_page_limit), env.fake.pending.items[first_job].job.get_messages.limit.?);
    // Duplicate id 20 is ignored; new id 30 inserted.
    const msg20_dup = testMessage("20", test_chat_a, .staff, "a20 dup", null);
    const msg30 = testMessage("30", test_chat_a, .staff, "a30", null);
    const page2 = [_]wire.Message{ msg20_dup, msg30 };
    env.fake.deliver(first_job, .{ .get_messages = .{
        .chat_id = test_chat_a,
        .messages = &page2,
        .has_more = false,
    } });

    // Second chat fails with CHAT_EXPIRED and is removed while catch-up continues.
    const second_job = env.fake.findJob(.get_messages).?;
    try std.testing.expectEqualStrings(test_chat_b, env.fake.pending.items[second_job].job.get_messages.chat_id);
    env.fake.deliver(second_job, failureOutcome("CHAT_EXPIRED", "expired", null, 410, false));

    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());
    try std.testing.expect((try env.store.getChat(std.testing.allocator, test_chat_b)) == null);
    try std.testing.expectEqual(@as(usize, 1), env.fake.chat_removed.items.len);
    try std.testing.expectEqualStrings(test_chat_b, env.fake.chat_removed.items[0].chat_id);
    try std.testing.expectEqualStrings("expired", env.fake.chat_removed.items[0].reason);

    var messages = try env.store.listMessages(std.testing.allocator, test_chat_a, null, 0);
    defer messages.deinit();
    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqualStrings("10", messages.items[0].id);
    try std.testing.expectEqualStrings("20", messages.items[1].id);
    try std.testing.expectEqualStrings("30", messages.items[2].id);
    try std.testing.expectEqualStrings("a20", messages.items[1].body);
}

test "catch-up page cap keeps the cursor and completes online" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();
    try env.controller.start();

    env.controller.onWsConnected();
    const list_index = env.fake.findJob(.list_chats).?;
    const chats = [_]wire.Chat{testChat(test_chat_a, .open)};
    env.fake.deliver(list_index, .{ .list_chats = .{ .chats = &chats } });

    var id_buf: [24]u8 = undefined;
    var page_index: u32 = 0;
    while (page_index < max_catchup_pages) : (page_index += 1) {
        const job_index = env.fake.findJob(.get_messages) orelse return error.TestUnexpectedResult;
        const id_text = try std.fmt.bufPrint(&id_buf, "{d}", .{page_index + 1});
        const msg = testMessage(id_text, test_chat_a, .staff, "page", null);
        const page = [_]wire.Message{msg};
        env.fake.deliver(job_index, .{ .get_messages = .{
            .chat_id = test_chat_a,
            .messages = &page,
            .has_more = true,
        } });
    }
    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());
    try std.testing.expect(env.fake.findJob(.get_messages) == null);
    var chat = (try env.store.getChat(std.testing.allocator, test_chat_a)).?;
    defer chat.deinit();
    var last_id_buf: [24]u8 = undefined;
    const last_id = try std.fmt.bufPrint(&last_id_buf, "{d}", .{max_catchup_pages});
    try std.testing.expectEqualStrings(last_id, chat.last_seen_id.?);
}

test "push events store messages, ack pending outbox rows and close chats" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();
    try env.startOnline();
    try env.addOpenChat(test_chat_a);

    const staff = testMessage("100", test_chat_a, .staff, "hello", null);
    env.controller.onWsPush(.{ .message_new = .{ .chat_id = test_chat_a, .message = staff } });
    try std.testing.expectEqual(@as(u32, 1), env.fake.message_received_count);
    try std.testing.expect(env.fake.messages_changed.items.len >= 1);
    try std.testing.expect(env.fake.chat_list_changed_count >= 1);

    // Duplicate push is ignored.
    env.controller.onWsPush(.{ .message_new = .{ .chat_id = test_chat_a, .message = staff } });
    try std.testing.expectEqual(@as(u32, 1), env.fake.message_received_count);
    try std.testing.expectEqual(@as(usize, 1), blk: {
        var list = try env.store.listMessages(std.testing.allocator, test_chat_a, null, 0);
        defer list.deinit();
        break :blk list.items.len;
    });

    // Own echo replaces a pending outbox row instead of duplicating it.
    try env.store.enqueueMessage("client-pend1", test_chat_a, "queued", "[]", env.fake.now);
    const echo = testMessage("200", test_chat_a, .user, "queued", "client-pend1");
    env.controller.onWsPush(.{ .message_new = .{ .chat_id = test_chat_a, .message = echo } });
    try std.testing.expect((try env.store.getOutbox(std.testing.allocator, "client-pend1")) == null);
    var count: usize = 0;
    var list = try env.store.listMessages(std.testing.allocator, test_chat_a, null, 0);
    defer list.deinit();
    for (list.items) |item| if (item.id.len != 0) {
        count += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), count);

    // chat.closed marks the chat closed, fails pending rows and emits once.
    try env.store.enqueueMessage("client-pend2", test_chat_a, "late", "[]", env.fake.now);
    const closed_before = env.fake.chat_closed.items.len;
    env.controller.onWsPush(.{ .chat_closed = .{ .chat_id = test_chat_a } });
    try std.testing.expectEqual(closed_before + 1, env.fake.chat_closed.items.len);
    var chat = (try env.store.getChat(std.testing.allocator, test_chat_a)).?;
    defer chat.deinit();
    try std.testing.expectEqual(wire.ChatStatus.closed, chat.chat.status);
    var item = (try env.store.getOutbox(std.testing.allocator, "client-pend2")).?;
    defer item.deinit();
    try std.testing.expectEqual(outbox.State.failed, item.item.state);
    try std.testing.expectEqualStrings("CHAT_CLOSED", item.item.last_error_code.?);
    env.controller.onWsPush(.{ .chat_closed = .{ .chat_id = test_chat_a } });
    try std.testing.expectEqual(closed_before + 1, env.fake.chat_closed.items.len);

    // Unknown chat push and skipped events are harmless.
    env.controller.onWsPush(.{ .chat_closed = .{ .chat_id = test_chat_b } });
    env.controller.onWsSkipped(.invalid_event);
    env.controller.onWsPush(.{ .ignored = .{ .event_type = "chat.renamed" } });
    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());
}

test "outbox flushes FIFO per chat, retries with the same client_msg_id and respects 429 pauses" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();
    try env.startOnline();
    try env.addOpenChat(test_chat_a);
    try env.addOpenChat(test_chat_b);

    // Queue while offline.
    env.controller.onWsClosed(.{ .reason = .network });
    try std.testing.expectEqual(wire.ConnectionState.offline, env.controller.connectionState());
    var a1 = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "a1", &.{});
    defer a1.deinit();
    try std.testing.expect(a1.outcome == .ok and a1.outcome.ok.state == .pending);
    try std.testing.expectEqual(@as(usize, 32), a1.outcome.ok.client_msg_id.?.len);
    try std.testing.expect(wire.validClientMsgId(a1.outcome.ok.client_msg_id.?));
    for (a1.outcome.ok.client_msg_id.?) |byte| try std.testing.expect(std.ascii.isHex(byte));
    env.fake.now += 1;
    var a2 = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "a2", &.{});
    defer a2.deinit();
    env.fake.now += 1;
    var b1 = try env.controller.sendMessage(std.testing.allocator, test_chat_b, "b1", &.{});
    defer b1.deinit();
    try std.testing.expectEqual(@as(usize, 0), env.fake.jobCount());

    // Reconnect and complete catch-up; outbox flush begins automatically.
    env.controller.onTimer(.ws_backoff);
    env.controller.onWsConnected();
    const list_index = env.fake.findJob(.list_chats).?;
    const chats = [_]wire.Chat{ testChat(test_chat_a, .open), testChat(test_chat_b, .open) };
    // Catch-up would page both chats; answer each with an empty page.
    env.fake.deliver(list_index, .{ .list_chats = .{ .chats = &chats } });
    while (env.fake.findJob(.get_messages)) |job_index| {
        const chat_id = env.fake.pending.items[job_index].job.get_messages.chat_id;
        var empty = [_]wire.Message{};
        env.fake.deliver(job_index, .{ .get_messages = .{
            .chat_id = chat_id,
            .messages = &empty,
            .has_more = false,
        } });
    }
    try std.testing.expectEqual(wire.ConnectionState.online, env.controller.connectionState());

    // A1 is first; make it hit a 502 retryable failure.
    const send1 = env.fake.findJob(.send_message).?;
    const send1_id = try std.testing.allocator.dupe(u8, env.fake.pending.items[send1].job.send_message.client_msg_id);
    defer std.testing.allocator.free(send1_id);
    try std.testing.expectEqualStrings("a1", env.fake.pending.items[send1].job.send_message.body);
    env.fake.deliver(send1, failureOutcome("FLUXER_ERROR", "upstream", null, 502, false));

    // A2 is blocked behind retry-delayed A1; B1 is dispatched instead.
    const send_b = env.fake.findJob(.send_message).?;
    try std.testing.expectEqualStrings("b1", env.fake.pending.items[send_b].job.send_message.body);
    // 429 with retry_after pauses the message kind for both chats.
    env.fake.deliver(send_b, failureOutcome("RATE_LIMITED", "slow", 7, 429, false));
    try std.testing.expectEqual(@as(i64, env.fake.now + 7), env.controller.pausedUntil(.message));
    try std.testing.expect(env.fake.findJob(.send_message) == null);
    try std.testing.expect(env.fake.timer_armed[@backingInt(TimerKind.outbox)]);
    try std.testing.expectEqual(@as(u32, 7000), env.fake.timer_delay[@backingInt(TimerKind.outbox)]);

    // No dispatch before the pause expires even if the retry timer fires early.
    env.controller.onTimer(.outbox);
    try std.testing.expect(env.fake.findJob(.send_message) == null);

    env.fake.now += 7;
    env.controller.onTimer(.outbox);
    const send_a1_retry = env.fake.findJob(.send_message).?;
    try std.testing.expectEqualStrings("a1", env.fake.pending.items[send_a1_retry].job.send_message.body);
    try std.testing.expectEqualStrings(send1_id, env.fake.pending.items[send_a1_retry].job.send_message.client_msg_id);
    const ack1 = testMessage("300", test_chat_a, .user, "a1", send1_id);
    env.fake.deliver(send_a1_retry, .{ .send_message = .{ .message = ack1, .deduplicated = false } });

    // A2 becomes eligible after A1 acks.
    const send_a2 = env.fake.findJob(.send_message).?;
    try std.testing.expectEqualStrings("a2", env.fake.pending.items[send_a2].job.send_message.body);
    const ack2 = testMessage("301", test_chat_a, .user, "a2", env.fake.pending.items[send_a2].job.send_message.client_msg_id);
    env.fake.deliver(send_a2, .{ .send_message = .{ .message = ack2, .deduplicated = false } });

    // B1 still has its paused row pending (same 7s pause already expired).
    env.controller.onTimer(.outbox);
    const send_b_retry = env.fake.findJob(.send_message).?;
    try std.testing.expectEqualStrings("b1", env.fake.pending.items[send_b_retry].job.send_message.body);
    const ack_b = testMessage("302", test_chat_b, .user, "b1", env.fake.pending.items[send_b_retry].job.send_message.client_msg_id);
    env.fake.deliver(send_b_retry, .{ .send_message = .{ .message = ack_b, .deduplicated = false } });

    const counts = try env.store.outboxCounts();
    try std.testing.expectEqual(@as(u32, 0), counts.pending);
    try std.testing.expectEqual(@as(u32, 0), counts.failed);
    try std.testing.expectEqual(@as(usize, 0), env.fake.jobCount());
}

test "outbox terminal failures: closed, removed, revoked and retry/discard" {
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, true);
        defer env.deinit();
        try env.startOnline();
        try env.addOpenChat(test_chat_a);
        var sent = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "bad", &.{});
        defer sent.deinit();
        const job = env.fake.findJob(.send_message).?;
        env.fake.deliver(job, failureOutcome("INVALID_BODY", "rejected", null, 400, false));
        var item = (try env.store.getOutbox(std.testing.allocator, sent.outcome.ok.client_msg_id.?)).?;
        defer item.deinit();
        try std.testing.expectEqual(outbox.State.failed, item.item.state);
        try std.testing.expectEqualStrings("INVALID_BODY", item.item.last_error_code.?);

        const retry = env.controller.retryOutboxItem(test_chat_a, sent.outcome.ok.client_msg_id.?);
        try std.testing.expect(retry == .ok);
        const retry_job = env.fake.findJob(.send_message).?;
        env.fake.deliver(retry_job, failureOutcome("INVALID_BODY", "rejected", null, 400, false));
        const discard = env.controller.discardOutboxItem(test_chat_a, sent.outcome.ok.client_msg_id.?);
        try std.testing.expect(discard == .ok);
        try std.testing.expect((try env.store.getOutbox(std.testing.allocator, sent.outcome.ok.client_msg_id.?)) == null);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, true);
        defer env.deinit();
        try env.startOnline();
        try env.addOpenChat(test_chat_a);
        var sent = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "hello", &.{});
        defer sent.deinit();
        const job = env.fake.findJob(.send_message).?;
        env.fake.deliver(job, failureOutcome("CHAT_CLOSED", "closed", null, 409, false));
        var chat = (try env.store.getChat(std.testing.allocator, test_chat_a)).?;
        defer chat.deinit();
        try std.testing.expectEqual(wire.ChatStatus.closed, chat.chat.status);
        try std.testing.expectEqual(@as(usize, 1), env.fake.chat_closed.items.len);
        var item = (try env.store.getOutbox(std.testing.allocator, sent.outcome.ok.client_msg_id.?)).?;
        defer item.deinit();
        try std.testing.expectEqual(outbox.State.failed, item.item.state);
        try std.testing.expectEqualStrings("CHAT_CLOSED", item.item.last_error_code.?);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, true);
        defer env.deinit();
        try env.startOnline();
        try env.addOpenChat(test_chat_a);
        var sent = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "hello", &.{});
        defer sent.deinit();
        const job = env.fake.findJob(.send_message).?;
        env.fake.deliver(job, failureOutcome("CHAT_EXPIRED", "expired", null, 410, false));
        try std.testing.expect((try env.store.getChat(std.testing.allocator, test_chat_a)) == null);
        try std.testing.expectEqual(@as(usize, 1), env.fake.chat_removed.items.len);
        try std.testing.expectEqualStrings("expired", env.fake.chat_removed.items[0].reason);
        const counts = try env.store.outboxCounts();
        try std.testing.expectEqual(@as(u32, 0), counts.pending + counts.failed);
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, true);
        defer env.deinit();
        try env.startOnline();
        try env.addOpenChat(test_chat_a);
        var sent = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "hello", &.{});
        defer sent.deinit();
        const job = env.fake.findJob(.send_message).?;
        env.fake.deliver(job, failureOutcome("DEVICE_REVOKED", "revoked", null, 403, false));
        try std.testing.expectEqual(wire.ConnectionState.revoked, env.controller.connectionState());
        try std.testing.expect(env.fake.ws_cancel_count > 0);
        try std.testing.expect(!env.fake.timer_armed[@backingInt(TimerKind.outbox)]);
        try std.testing.expect(!env.fake.timer_armed[@backingInt(TimerKind.purge)]);
        const counts = try env.store.outboxCounts();
        try std.testing.expectEqual(@as(u32, 1), counts.failed);
        var item = (try env.store.getOutbox(std.testing.allocator, sent.outcome.ok.client_msg_id.?)).?;
        defer item.deinit();
        try std.testing.expectEqualStrings("DEVICE_REVOKED", item.item.last_error_code.?);
        // Terminal revocation rejects new sends and never retries.
        var rejected = try env.controller.sendMessage(std.testing.allocator, test_chat_a, "again", &.{});
        defer rejected.deinit();
        try std.testing.expect(rejected.outcome == .failure);
        try std.testing.expectEqualStrings("DEVICE_REVOKED", rejected.outcome.failure.code);
    }
}

test "open chat policy never retries ambiguous creates, reuses the pending key and retries safe failures once" {
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, true);
        defer env.deinit();
        try env.startOnline();

        const Capture = struct {
            called: bool = false,
            ok: bool = false,
            code: []const u8 = "",
        };
        var capture = Capture{};
        const Callback = struct {
            fn called(ctx: ?*anyopaque, outcome: OpenChatOutcome) void {
                const out: *Capture = @ptrCast(@alignCast(ctx.?));
                out.called = true;
                switch (outcome) {
                    .success => out.ok = true,
                    .failure => |info| out.code = info.code,
                }
            }
        };

        env.controller.openChat("  Help  ", "hello", false, .{ .context = &capture, .function = Callback.called });
        const first = env.fake.findJob(.create_chat).?;
        const first_id = try std.testing.allocator.dupe(u8, env.fake.pending.items[first].job.create_chat.client_msg_id);
        defer std.testing.allocator.free(first_id);
        try std.testing.expectEqualStrings("Help", env.fake.pending.items[first].job.create_chat.subject);
        try std.testing.expect(env.fake.pending.items[first].job.create_chat.system_info == null);
        env.fake.deliver(first, failureOutcome("AMBIGUOUS_CREATE", "timeout", null, 0, false));
        try std.testing.expect(capture.called and !capture.ok);
        try std.testing.expectEqualStrings("AMBIGUOUS_CREATE", capture.code);
        try std.testing.expect(env.fake.findJob(.create_chat) == null);

        // Manual retry of the same intent reuses the key.
        capture = .{};
        env.controller.openChat("Help", "hello", false, .{ .context = &capture, .function = Callback.called });
        const second = env.fake.findJob(.create_chat).?;
        try std.testing.expectEqualStrings(first_id, env.fake.pending.items[second].job.create_chat.client_msg_id);
        const chat = testChat(test_chat_a, .open);
        const msg = testMessage("500", test_chat_a, .user, "hello", first_id);
        env.fake.deliver(second, .{ .create_chat = .{ .chat = chat, .message = msg, .deduplicated = false } });
        try std.testing.expect(capture.called and capture.ok);
        var stored_chat = (try env.store.getChat(std.testing.allocator, test_chat_a)).?;
        defer stored_chat.deinit();
        try std.testing.expectEqualStrings(test_chat_a, stored_chat.chat.chat_id);
        try std.testing.expectEqual(@as(usize, 1), blk: {
            var list = try env.store.listMessages(std.testing.allocator, test_chat_a, null, 0);
            defer list.deinit();
            break :blk list.items.len;
        });

        // A fresh intent after success gets a new key.
        capture = .{};
        env.controller.openChat("Help", "hello", false, .{ .context = &capture, .function = Callback.called });
        const third = env.fake.findJob(.create_chat).?;
        try std.testing.expect(!std.mem.eql(u8, first_id, env.fake.pending.items[third].job.create_chat.client_msg_id));
        env.fake.deliver(third, .{ .create_chat = .{ .chat = chat, .message = msg, .deduplicated = true } });
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env: TestEnv = undefined;
        try env.init(&tmp, true);
        defer env.deinit();
        try env.startOnline();

        const Capture = struct {
            called: bool = false,
            ok: bool = false,
            code: []const u8 = "",
            retry_after: ?u32 = null,
        };
        var capture = Capture{};
        const Callback = struct {
            fn called(ctx: ?*anyopaque, outcome: OpenChatOutcome) void {
                const out: *Capture = @ptrCast(@alignCast(ctx.?));
                out.called = true;
                switch (outcome) {
                    .success => out.ok = true,
                    .failure => |info| {
                        out.code = info.code;
                        out.retry_after = info.retry_after;
                    },
                }
            }
        };

        env.controller.openChat("Safe", "retry", true, .{ .context = &capture, .function = Callback.called });
        const first = env.fake.findJob(.create_chat).?;
        const first_id = try std.testing.allocator.dupe(u8, env.fake.pending.items[first].job.create_chat.client_msg_id);
        defer std.testing.allocator.free(first_id);
        try std.testing.expect(env.fake.pending.items[first].job.create_chat.system_info != null);
        env.fake.deliver(first, failureOutcome("FLUXER_ERROR", "upstream", null, 502, true));
        try std.testing.expect(!capture.called);
        const retried = env.fake.findJob(.create_chat).?;
        try std.testing.expectEqualStrings(first_id, env.fake.pending.items[retried].job.create_chat.client_msg_id);
        const chat = testChat(test_chat_b, .open);
        const msg = testMessage("501", test_chat_b, .user, "retry", first_id);
        env.fake.deliver(retried, .{ .create_chat = .{ .chat = chat, .message = msg, .deduplicated = false } });
        try std.testing.expect(capture.called and capture.ok);

        capture = .{};
        env.controller.openChat("Rate", "limited", false, .{ .context = &capture, .function = Callback.called });
        const limited = env.fake.findJob(.create_chat).?;
        env.fake.deliver(limited, failureOutcome("RATE_LIMITED", "slow", 9, 429, true));
        try std.testing.expect(capture.called and !capture.ok);
        try std.testing.expectEqualStrings("RATE_LIMITED", capture.code);
        try std.testing.expectEqual(@as(?u32, 9), capture.retry_after);
        try std.testing.expect(env.fake.findJob(.create_chat) == null);
    }
}

test "clock offset updates persist and feed the next websocket URL, purge emits removals and refresh requires online" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();

    try env.store.upsertChat(&testChat(test_chat_c, .open));
    try env.controller.start();
    // Startup purge removed the chat expired in the past.
    // (testChat expires 2027 so it stays; insert an expired one explicitly.)
    const expired = wire.Chat{
        .chat_id = test_chat_b,
        .subject = "Old",
        .status = .open,
        .short_code = "OLD",
        .created_at = "2026-11-01T00:00:00Z",
        .last_activity = "2026-11-10T00:00:00Z",
        .expires_at = "2026-12-01T00:00:00Z",
    };
    try env.store.upsertChat(&expired);
    env.fake.now += 0;
    env.controller.onTimer(.purge);
    try std.testing.expectEqual(@as(usize, 1), env.fake.chat_removed.items.len);
    try std.testing.expectEqualStrings(test_chat_b, env.fake.chat_removed.items[0].chat_id);
    try std.testing.expectEqualStrings("expired", env.fake.chat_removed.items[0].reason);

    // Refresh offline fails immediately.
    const offline_refresh = env.controller.refresh();
    try std.testing.expect(offline_refresh == .failure);
    try std.testing.expectEqualStrings("OFFLINE", offline_refresh.failure.code);

    // A 401 handshake failure falls back to one signed chat-list probe; the
    // clock offset from that response is persisted and used by the next WS URL.
    env.controller.onWsClosed(.{ .reason = .handshake_failed, .http_status = 401 });
    try std.testing.expectEqual(@as(usize, 1), env.fake.ws_urls.items.len);
    const probe_or_list = env.fake.findJob(.list_chats).?;
    env.fake.deliverResponse(probe_or_list, .{
        .outcome = .{ .list_chats = .{ .chats = &.{} } },
        .clock_offset_seconds = 600,
        .clock_offset_updated = true,
    });
    try std.testing.expectEqual(@as(i64, 600), env.identity.clock_offset_seconds);
    try std.testing.expectEqual(@as(u32, 1), env.fake.persist_count);
    try std.testing.expectEqual(wire.ConnectionState.offline, env.controller.connectionState());

    env.controller.onTimer(.ws_backoff);
    try std.testing.expectEqual(@as(usize, 2), env.fake.ws_urls.items.len);
    const last_url = env.fake.ws_urls.items[env.fake.ws_urls.items.len - 1];
    try std.testing.expect(std.mem.indexOf(u8, last_url, "timestamp=1797509400") != null);
}

test "stopping answers in-flight interactive callers instead of stranding them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, true);
    defer env.deinit();
    try env.startOnline();
    try env.addOpenChat(test_chat_a);

    const Captures = struct {
        sync: ?SyncChatOutcome = null,
        created: ?AttachmentCreatedOutcome = null,
        url: ?AttachmentUrlOutcome = null,

        fn onSync(ctx: ?*anyopaque, outcome: SyncChatOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.sync = outcome;
        }
        fn onCreated(ctx: ?*anyopaque, outcome: AttachmentCreatedOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.created = outcome;
        }
        fn onUrl(ctx: ?*anyopaque, outcome: AttachmentUrlOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.url = outcome;
        }
    };
    var captures: Captures = .{};
    env.controller.syncChat(test_chat_a, .{ .context = &captures, .function = Captures.onSync });
    env.controller.createAttachment(test_chat_a, "crash.log", 16, "text/plain", .{ .context = &captures, .function = Captures.onCreated });
    env.controller.attachmentUrl(test_chat_a, test_att_id, .{ .context = &captures, .function = Captures.onUrl });
    try std.testing.expectEqual(@as(usize, 3), env.fake.jobCount());
    try std.testing.expect(captures.sync == null);

    env.controller.stop();
    while (env.fake.jobCount() > 0) {
        env.fake.deliver(0, failureOutcome("BUSY", "Support service is stopping", null, 0, false));
    }

    try std.testing.expect(captures.sync != null and captures.sync.? == .failure);
    try std.testing.expectEqualStrings("INVALID_STATE", captures.sync.?.failure.code);
    try std.testing.expect(captures.created != null and captures.created.? == .failure);
    try std.testing.expectEqualStrings("INVALID_STATE", captures.created.?.failure.code);
    try std.testing.expect(captures.url != null and captures.url.? == .failure);
    try std.testing.expectEqualStrings("INVALID_STATE", captures.url.?.failure.code);
}

test "stopping flushes pending registration waiters" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: TestEnv = undefined;
    try env.init(&tmp, false);
    defer env.deinit();

    try env.controller.start();
    try std.testing.expect(env.fake.findJob(.register) != null);

    const Capture = struct {
        outcome: ?ActionOutcome = null,

        fn onRegister(ctx: ?*anyopaque, outcome: ActionOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.outcome = outcome;
        }
    };
    var capture: Capture = .{};
    env.controller.register(.{ .context = &capture, .function = Capture.onRegister });
    try std.testing.expect(capture.outcome == null);

    env.controller.stop();
    try std.testing.expect(capture.outcome != null and capture.outcome.? == .failure);
    try std.testing.expectEqualStrings("INVALID_STATE", capture.outcome.?.failure.code);

    // The shutdown drain still delivers a failure for the in-flight job.
    const index = env.fake.findJob(.register).?;
    env.fake.deliver(index, failureOutcome("BUSY", "Support service is stopping", null, 0, false));
}
