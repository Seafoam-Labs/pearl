//! Signed HTTP client for the Kelpie support contract.
//!
//! `runJob` is the pure protocol pipeline (request signing, bounded response
//! parsing, central 401 clock-skew retry, create-chat retry/ambiguous policy)
//! over an injectable transport/clock/nonce so unit tests stay offline.
//! `Worker` owns the single long-lived libcurl easy handle on its worker
//! thread, the priority job queue, and main-loop completion delivery.
//!
//! Daemon-only module: no GTK/libpearl imports are allowed here.

const std = @import("std");
const glib = @import("glib2");
const curl = @import("kelpie_curl");
const wire = @import("wire");
const signing = @import("signing");

pub const max_response_bytes: usize = 2 * 1024 * 1024;
pub const default_connect_timeout_ms: u32 = 5_000;
pub const default_total_timeout_ms: u32 = 30_000;
pub const max_attestation_secret_bytes: usize = 4096;
pub const max_queue_length: usize = 256;
pub const default_rate_limit_seconds: u32 = 300;

pub const Timeouts = struct {
    connect_ms: u32 = default_connect_timeout_ms,
    total_ms: u32 = default_total_timeout_ms,
};

pub const Method = enum {
    GET,
    POST,

    pub fn text(self: Method) []const u8 {
        return @tagName(self);
    }
};

pub const Credentials = struct {
    device_id: signing.DeviceId,
    key_pair: signing.KeyPair,
    machine_id: signing.MachineId,
    public_key_b64: signing.PublicKeyBase64,
    app_version: []const u8,
    attestation_secret: ?[]const u8 = null,
};

pub fn credentialsFromSeed(
    machine_id: signing.MachineId,
    seed: signing.Seed,
    app_version: []const u8,
    attestation_secret: ?[]const u8,
) !Credentials {
    const key_pair = try signing.keyPairFromSeed(seed);
    return .{
        .device_id = signing.deriveDeviceId(machine_id[0..]),
        .key_pair = key_pair,
        .machine_id = machine_id,
        .public_key_b64 = signing.encodePublicKey(signing.publicKeyBytes(key_pair)),
        .app_version = app_version,
        .attestation_secret = attestation_secret,
    };
}

pub const RuntimeCallbacks = struct {
    context: ?*anyopaque = null,
    now_unix: *const fn (?*anyopaque) i64,
    new_nonce: *const fn (?*anyopaque) error{NonceUnavailable}!signing.Nonce,
};

fn glibNowUnix(_: ?*anyopaque) i64 {
    return @divTrunc(glib.getRealTime(), 1_000_000);
}

fn secureRandomBytes(buf: []u8) error{EntropyUnavailable}!void {
    // Fresh kernel entropy per call (the stateless-callback equivalent of
    // std.Io.randomSecure); GLib's GRand is a non-cryptographic Mersenne Twister.
    if (@TypeOf(std.c.getrandom) == void) return error.EntropyUnavailable;
    const rc = std.c.getrandom(buf.ptr, buf.len, 0);
    if (rc < 0 or @as(usize, @intCast(rc)) != buf.len) return error.EntropyUnavailable;
}

fn glibNewNonce(_: ?*anyopaque) error{NonceUnavailable}!signing.Nonce {
    // Nonces are replay-protection credentials: draw them from a CSPRNG.
    var bytes: [16]u8 = undefined;
    secureRandomBytes(&bytes) catch return error.NonceUnavailable;
    return signing.uuidV4FromBytes(bytes);
}

pub const glib_runtime: RuntimeCallbacks = .{
    .now_unix = glibNowUnix,
    .new_nonce = glibNewNonce,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Attempt = struct {
    method: Method,
    url: []const u8,
    signed_path: []const u8,
    query: []const signing.QueryParam,
    body: []const u8,
    headers: []const Header,
    signed: bool,
};

pub const TransportErrorKind = enum {
    connect,
    timeout,
    reset,
    response_too_large,
    aborted,
    other,
};

pub const TransportFailure = struct {
    kind: TransportErrorKind,
    uploaded_bytes: u64 = 0,
};

pub const RawResponse = struct {
    status: u16,
    body: []const u8 = "",
    retry_after_header: ?[]const u8 = null,
};

pub const TransportOutcome = union(enum) {
    response: RawResponse,
    failure: TransportFailure,
};

pub const Transport = struct {
    context: ?*anyopaque = null,
    send: *const fn (?*anyopaque, std.mem.Allocator, *const Attempt) TransportOutcome,
};

pub const CreateChatParams = struct {
    subject: []const u8,
    message: []const u8,
    client_msg_id: []const u8,
    system_info: ?wire.SystemInfo = null,
};

pub const GetMessagesParams = struct {
    chat_id: []const u8,
    after: ?[]const u8 = null,
    limit: ?u32 = null,
};

pub const SendMessageParams = struct {
    chat_id: []const u8,
    body: []const u8,
    client_msg_id: []const u8,
    attachment_ids: []const []const u8 = &.{},
};

pub const CloseChatParams = struct {
    chat_id: []const u8,
};

pub const CreateAttachmentParams = struct {
    chat_id: []const u8,
    filename: []const u8,
    size_bytes: u64,
    content_type: []const u8,
};

pub const AttachmentUrlParams = struct {
    chat_id: []const u8,
    attachment_id: []const u8,
};

pub const Job = union(enum) {
    healthz,
    register,
    list_chats,
    create_chat: CreateChatParams,
    get_messages: GetMessagesParams,
    send_message: SendMessageParams,
    close_chat: CloseChatParams,
    create_attachment: CreateAttachmentParams,
    attachment_url: AttachmentUrlParams,
};

pub const FailureKind = enum {
    api,
    transport,
    protocol,
    local,
};

pub const Failure = struct {
    error_info: wire.ErrorInfo,
    http_status: u16 = 0,
    kind: FailureKind = .api,
    create_retry_safe: bool = false,
};

pub const Outcome = union(enum) {
    healthz: wire.HealthStatus,
    register: wire.RegisterResponse,
    list_chats: wire.ChatListResponse,
    create_chat: wire.CreateChatResponse,
    get_messages: wire.GetMessagesResponse,
    send_message: wire.SendMessageResponse,
    close_chat: wire.CloseChatResponse,
    create_attachment: wire.AttachmentCreatedResponse,
    attachment_url: wire.AttachmentUrlResponse,
    failure: Failure,
};

pub const RunResult = struct {
    outcome: Outcome,
    clock_offset_seconds: i64 = 0,
    clock_offset_updated: bool = false,
};

pub const SessionState = struct {
    clock_offset_seconds: i64 = 0,
};

pub const SessionContext = struct {
    credentials: *const Credentials,
    origin: []const u8,
    base_path: []const u8,
    user_agent: []const u8,
    allow_insecure_http: bool = false,
    runtime: RuntimeCallbacks,
    transport: Transport,
};

const LocalError = struct {
    code: []const u8,
    message: []const u8,
};

fn invalid(message: []const u8) LocalError {
    return .{ .code = "INVALID_BODY", .message = message };
}

fn isBlankBody(text: []const u8) bool {
    return std.mem.trim(u8, text, std.ascii.whitespace[0..]).len == 0;
}

fn validateSystemInfo(info: ?wire.SystemInfo) ?LocalError {
    const value = info orelse return null;
    if (value.os_version) |text| if (!wire.validSystemInfoValue(text)) return invalid("system_info values must be at most 200 characters");
    if (value.kernel) |text| if (!wire.validSystemInfoValue(text)) return invalid("system_info values must be at most 200 characters");
    if (value.app_version) |text| if (!wire.validSystemInfoValue(text)) return invalid("system_info values must be at most 200 characters");
    return null;
}

fn validateJob(job: Job) ?LocalError {
    switch (job) {
        .healthz, .register, .list_chats => return null,
        .create_chat => |req| {
            const subject = std.mem.trim(u8, req.subject, std.ascii.whitespace[0..]);
            if (!wire.validSubject(subject)) return invalid("subject must be 1-100 characters");
            const message_count = wire.codepointCount(req.message) orelse return invalid("message must be 1-4000 characters");
            if (message_count < 1 or message_count > wire.max_message_chars)
                return invalid("message must be 1-4000 characters");
            if (!wire.validClientMsgId(req.client_msg_id))
                return invalid("client_msg_id must be 8-64 chars of [A-Za-z0-9-]");
            return validateSystemInfo(req.system_info);
        },
        .get_messages => |req| {
            if (!wire.validChatId(req.chat_id)) return invalid("chat_id is invalid");
            if (req.after) |after| {
                if (after.len != 0 and !wire.validMessageId(after))
                    return invalid("after must be a message id");
            }
            if (req.limit) |limit| {
                if (limit < 1 or limit > 100) return invalid("limit must be an integer between 1 and 100");
            }
        },
        .send_message => |req| {
            if (!wire.validChatId(req.chat_id)) return invalid("chat_id is invalid");
            if (!wire.validClientMsgId(req.client_msg_id))
                return invalid("client_msg_id must be 8-64 chars of [A-Za-z0-9-]");
            if (!wire.validMessageBody(req.body))
                return invalid("body must be 1-4000 characters or empty with attachments");
            if (req.attachment_ids.len > wire.max_attachments_per_message)
                return invalid("attachment_ids must be a list of at most 4 valid attachment ids");
            for (req.attachment_ids) |id| {
                if (!wire.validAttachmentId(id))
                    return invalid("attachment_ids must be a list of at most 4 valid attachment ids");
            }
            if (req.attachment_ids.len == 0 and isBlankBody(req.body))
                return invalid("body must be 1-4000 characters or empty with attachments");
        },
        .close_chat => |req| {
            if (!wire.validChatId(req.chat_id)) return invalid("chat_id is invalid");
        },
        .create_attachment => |req| {
            if (!wire.validChatId(req.chat_id)) return invalid("chat_id is invalid");
            if (req.filename.len == 0 or req.filename.len > 255 or !std.unicode.utf8ValidateSlice(req.filename))
                return invalid("filename is required");
            for (req.filename) |byte| {
                if (byte < 0x20 or byte == 0x7f) return invalid("filename is required");
            }
            if (req.size_bytes == 0 or req.size_bytes > wire.default_limits.max_attachment_bytes)
                return .{ .code = "ATTACHMENT_TOO_LARGE", .message = "Attachments must be 1-10485760 bytes" };
            if (!wire.validContentType(req.content_type))
                return invalid("content_type not allowed");
        },
        .attachment_url => |req| {
            if (!wire.validChatId(req.chat_id)) return invalid("chat_id is invalid");
            if (!wire.validAttachmentId(req.attachment_id)) return invalid("attachment_id is invalid");
        },
    }
    return null;
}

const PreparedJob = struct {
    method: Method,
    endpoint_path: []const u8,
    query: []const signing.QueryParam = &.{},
    body: []const u8 = "",
    signed: bool,
    is_register: bool = false,
    is_create_chat: bool = false,
};

fn chatPath(allocator: std.mem.Allocator, comptime suffix: []const u8, chat_id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "/v1/chats/{s}" ++ suffix, .{chat_id});
}

fn prepareJob(allocator: std.mem.Allocator, job: Job) !PreparedJob {
    switch (job) {
        .healthz => return .{ .method = .GET, .endpoint_path = "/healthz", .signed = false },
        .register => return .{
            .method = .POST,
            .endpoint_path = "/v1/devices/register",
            .signed = false,
            .is_register = true,
        },
        .list_chats => return .{ .method = .GET, .endpoint_path = "/v1/chats", .signed = true },
        .create_chat => |req| {
            const subject = std.mem.trim(u8, req.subject, std.ascii.whitespace[0..]);
            const body = try wire.serializeCreateChatBody(
                allocator,
                subject,
                req.message,
                req.client_msg_id,
                req.system_info,
            );
            return .{
                .method = .POST,
                .endpoint_path = "/v1/chats",
                .body = body,
                .signed = true,
                .is_create_chat = true,
            };
        },
        .get_messages => |req| {
            var query: std.ArrayList(signing.QueryParam) = .empty;
            if (req.after) |after| {
                if (after.len != 0) try query.append(allocator, .{ .key = "after", .value = after });
            }
            if (req.limit) |limit| {
                const limit_text = try std.fmt.allocPrint(allocator, "{d}", .{limit});
                try query.append(allocator, .{ .key = "limit", .value = limit_text });
            }
            return .{
                .method = .GET,
                .endpoint_path = try chatPath(allocator, "/messages", req.chat_id),
                .query = try query.toOwnedSlice(allocator),
                .signed = true,
            };
        },
        .send_message => |req| {
            const body = try wire.serializeSendMessageBody(allocator, req.body, req.client_msg_id, req.attachment_ids);
            return .{
                .method = .POST,
                .endpoint_path = try chatPath(allocator, "/messages", req.chat_id),
                .body = body,
                .signed = true,
            };
        },
        .close_chat => |req| return .{
            .method = .POST,
            .endpoint_path = try chatPath(allocator, "/close", req.chat_id),
            .signed = true,
        },
        .create_attachment => |req| {
            const body = try wire.serializeCreateAttachmentBody(allocator, req.filename, req.size_bytes, req.content_type);
            return .{
                .method = .POST,
                .endpoint_path = try chatPath(allocator, "/attachments", req.chat_id),
                .body = body,
                .signed = true,
            };
        },
        .attachment_url => |req| {
            const path = try std.fmt.allocPrint(
                allocator,
                "/v1/chats/{s}/attachments/{s}/url",
                .{ req.chat_id, req.attachment_id },
            );
            return .{ .method = .GET, .endpoint_path = path, .signed = true };
        },
    }
}

fn makeFailure(code: []const u8, message: []const u8, kind: FailureKind, status: u16) Failure {
    return .{
        .error_info = .{ .code = code, .message = message },
        .http_status = status,
        .kind = kind,
    };
}

fn buildAttempt(
    allocator: std.mem.Allocator,
    ctx: *const SessionContext,
    state: *const SessionState,
    prepared: PreparedJob,
    now: i64,
) error{ OutOfMemory, NonceUnavailable, InvalidRequest, ClockOverflow }!Attempt {
    const credentials = ctx.credentials;
    const request_path = if (ctx.base_path.len == 0)
        prepared.endpoint_path
    else
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ ctx.base_path, prepared.endpoint_path });

    var body: []const u8 = prepared.body;
    var headers: std.ArrayList(Header) = .empty;

    if (prepared.is_register) {
        const timestamp = std.math.add(i64, now, state.clock_offset_seconds) catch return error.ClockOverflow;
        var ts_buf: [signing.max_timestamp_len]u8 = undefined;
        const ts_text = std.fmt.bufPrint(&ts_buf, "{d}", .{timestamp}) catch return error.ClockOverflow;
        var attestation: ?[]const u8 = null;
        if (credentials.attestation_secret) |secret| {
            const computed = signing.computeAttestation(
                secret,
                credentials.machine_id[0..],
                credentials.public_key_b64[0..],
                credentials.app_version,
                ts_text,
            ) catch return error.InvalidRequest;
            attestation = try allocator.dupe(u8, &computed);
        }
        body = try wire.serializeRegisterBody(
            allocator,
            credentials.machine_id[0..],
            credentials.public_key_b64[0..],
            credentials.app_version,
            timestamp,
            attestation,
        );
    }

    try headers.append(allocator, .{ .name = "Accept", .value = "application/json" });
    try headers.append(allocator, .{ .name = "User-Agent", .value = ctx.user_agent });
    if (body.len != 0) {
        try headers.append(allocator, .{ .name = "Content-Type", .value = "application/json" });
    }

    if (prepared.signed) {
        _ = std.math.add(i64, now, state.clock_offset_seconds) catch return error.ClockOverflow;
        const nonce = try ctx.runtime.new_nonce(ctx.runtime.context);
        const auth = signing.buildAuthHeaders(
            allocator,
            credentials.key_pair,
            credentials.device_id[0..],
            prepared.method.text(),
            request_path,
            prepared.query,
            body,
            now,
            state.clock_offset_seconds,
            nonce,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidRequest,
        };
        try headers.append(allocator, .{ .name = signing.header_device_id, .value = credentials.device_id[0..] });
        try headers.append(allocator, .{ .name = signing.header_timestamp, .value = try allocator.dupe(u8, auth.timestampText()) });
        try headers.append(allocator, .{ .name = signing.header_nonce, .value = try allocator.dupe(u8, auth.nonceText()) });
        try headers.append(allocator, .{ .name = signing.header_signature, .value = try allocator.dupe(u8, auth.signatureText()) });
    }

    const canonical_query = try signing.canonicalQuery(allocator, prepared.query);
    const url = if (canonical_query.len == 0)
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ ctx.origin, request_path })
    else
        try std.fmt.allocPrint(allocator, "{s}{s}?{s}", .{ ctx.origin, request_path, canonical_query });

    return .{
        .method = prepared.method,
        .url = url,
        .signed_path = request_path,
        .query = prepared.query,
        .body = body,
        .headers = try headers.toOwnedSlice(allocator),
        .signed = prepared.signed,
    };
}

pub fn parseRetryAfterHeader(header: ?[]const u8) ?u32 {
    const raw = header orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u32, trimmed, 10) catch null;
}

fn parseErrorForStatus(
    allocator: std.mem.Allocator,
    status: u16,
    body: []const u8,
    retry_after_header: ?[]const u8,
) error{OutOfMemory}!wire.ErrorInfo {
    if (try wire.parseErrorEnvelope(allocator, body)) |info| {
        var parsed = info;
        if (status == 429) {
            parsed.retry_after = parseRetryAfterHeader(retry_after_header) orelse parsed.retry_after orelse default_rate_limit_seconds;
        }
        return parsed;
    }
    if (status == 404) {
        return .{ .code = "NOT_FOUND", .message = "Not Found" };
    }
    if (status == 429) {
        return .{
            .code = "RATE_LIMITED",
            .message = "Rate limit exceeded",
            .retry_after = parseRetryAfterHeader(retry_after_header) orelse default_rate_limit_seconds,
        };
    }
    if (status == 401) return .{ .code = "INVALID_SIGNATURE", .message = "Authentication failed" };
    if (status >= 500) return .{ .code = "HTTP_ERROR", .message = "Support service unavailable" };
    return .{ .code = "INVALID_RESPONSE", .message = "Unexpected response from support service" };
}

fn transportFailure(is_create_chat: bool, failure: TransportFailure) Failure {
    const sent = failure.uploaded_bytes > 0;
    if (failure.kind == .aborted) {
        return makeFailure("BUSY", "Request canceled", .transport, 0);
    }
    if (failure.kind == .response_too_large) {
        return makeFailure("INVALID_RESPONSE", "Support service response was too large", .transport, 0);
    }
    if (is_create_chat and sent) {
        return .{
            .error_info = .{
                .code = "AMBIGUOUS_CREATE",
                .message = "Could not confirm that the chat was created. Refresh the chat list before trying again.",
            },
            .http_status = 0,
            .kind = .transport,
            .create_retry_safe = false,
        };
    }
    const message = switch (failure.kind) {
        .timeout => "Request timed out",
        else => "Support service is unreachable",
    };
    var out = makeFailure("NETWORK", message, .transport, 0);
    out.create_retry_safe = is_create_chat;
    return out;
}

fn createRetrySafeStatus(status: u16) bool {
    return status == 401 or status == 429 or status >= 500;
}

fn parseSuccess(
    allocator: std.mem.Allocator,
    job: Job,
    response: RawResponse,
) error{ OutOfMemory, InvalidResponse }!Outcome {
    switch (job) {
        .healthz => {
            if (response.status != 200) return error.InvalidResponse;
            return .{ .healthz = try wire.parseHealthzResponse(allocator, response.body) };
        },
        .register => {
            if (response.status != 200) return error.InvalidResponse;
            return .{ .register = try wire.parseRegisterResponse(allocator, response.body) };
        },
        .list_chats => {
            if (response.status != 200) return error.InvalidResponse;
            return .{ .list_chats = try wire.parseChatListResponse(allocator, response.body) };
        },
        .create_chat => {
            if (response.status != 200 and response.status != 201) return error.InvalidResponse;
            return .{ .create_chat = try wire.parseCreateChatResponse(allocator, response.body) };
        },
        .get_messages => |req| {
            if (response.status != 200) return error.InvalidResponse;
            const parsed = try wire.parseGetMessagesResponse(allocator, response.body);
            if (!std.mem.eql(u8, parsed.chat_id, req.chat_id)) return error.InvalidResponse;
            return .{ .get_messages = parsed };
        },
        .send_message => |req| {
            if (response.status != 200 and response.status != 201) return error.InvalidResponse;
            const parsed = try wire.parseSendMessageResponse(allocator, response.body);
            if (!std.mem.eql(u8, parsed.message.chat_id, req.chat_id)) return error.InvalidResponse;
            return .{ .send_message = parsed };
        },
        .close_chat => |req| {
            if (response.status != 200) return error.InvalidResponse;
            const parsed = try wire.parseCloseChatResponse(allocator, response.body);
            if (!std.mem.eql(u8, parsed.chat.chat_id, req.chat_id)) return error.InvalidResponse;
            return .{ .close_chat = parsed };
        },
        .create_attachment => {
            if (response.status != 200) return error.InvalidResponse;
            return .{ .create_attachment = try wire.parseCreateAttachmentResponse(allocator, response.body) };
        },
        .attachment_url => {
            if (response.status != 200) return error.InvalidResponse;
            return .{ .attachment_url = try wire.parseAttachmentUrlResponse(allocator, response.body) };
        },
    }
}

pub fn runJob(
    job_arena: std.mem.Allocator,
    result_arena: std.mem.Allocator,
    ctx: *const SessionContext,
    state: *SessionState,
    job: Job,
) error{OutOfMemory}!RunResult {
    if (validateJob(job)) |local| {
        return .{
            .outcome = .{ .failure = makeFailure(local.code, local.message, .local, 0) },
            .clock_offset_seconds = state.clock_offset_seconds,
        };
    }

    const prepared = try prepareJob(job_arena, job);

    var retried = false;
    var clock_updated = false;
    while (true) {
        const now = ctx.runtime.now_unix(ctx.runtime.context);
        const attempt = buildAttempt(job_arena, ctx, state, prepared, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{
                .outcome = .{ .failure = makeFailure("INVALID_STATE", "Could not build request", .local, 0) },
                .clock_offset_seconds = state.clock_offset_seconds,
                .clock_offset_updated = clock_updated,
            },
        };
        const transport_outcome = ctx.transport.send(ctx.transport.context, job_arena, &attempt);
        switch (transport_outcome) {
            .failure => |failure| return .{
                .outcome = .{ .failure = transportFailure(prepared.is_create_chat, failure) },
                .clock_offset_seconds = state.clock_offset_seconds,
                .clock_offset_updated = clock_updated,
            },
            .response => |response| {
                if (response.status >= 200 and response.status <= 299) {
                    const outcome = parseSuccess(result_arena, job, response) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.InvalidResponse => return .{
                            .outcome = .{ .failure = makeFailure("INVALID_RESPONSE", "Unexpected response from support service", .protocol, response.status) },
                            .clock_offset_seconds = state.clock_offset_seconds,
                            .clock_offset_updated = clock_updated,
                        },
                    };
                    return .{
                        .outcome = outcome,
                        .clock_offset_seconds = state.clock_offset_seconds,
                        .clock_offset_updated = clock_updated,
                    };
                }

                const error_info = try parseErrorForStatus(
                    result_arena,
                    response.status,
                    response.body,
                    response.retry_after_header,
                );
                if (response.status == 401 and !retried and
                    !std.mem.eql(u8, error_info.code, "INVALID_ATTESTATION"))
                {
                    if (error_info.server_time) |server_time| {
                        const local_now = ctx.runtime.now_unix(ctx.runtime.context);
                        const diff = @as(i128, server_time) - @as(i128, local_now);
                        if (diff >= std.math.minInt(i64) and diff <= std.math.maxInt(i64)) {
                            const new_offset: i64 = @intCast(diff);
                            if (new_offset != state.clock_offset_seconds) {
                                state.clock_offset_seconds = new_offset;
                                clock_updated = true;
                            }
                            retried = true;
                            continue;
                        }
                    }
                }
                return .{
                    .outcome = .{ .failure = .{
                        .error_info = error_info,
                        .http_status = response.status,
                        .kind = .api,
                        .create_retry_safe = prepared.is_create_chat and createRetrySafeStatus(response.status),
                    } },
                    .clock_offset_seconds = state.clock_offset_seconds,
                    .clock_offset_updated = clock_updated,
                };
            },
        }
    }
}

/// Read the optional attestation secret file (trimmed, bounded).
pub fn loadAttestationSecret(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return error.InvalidSecretFile;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_attestation_secret_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.SecretTooLarge,
        else => return err,
    };
    defer allocator.free(bytes);
    if (bytes.len > max_attestation_secret_bytes) return error.SecretTooLarge;
    const trimmed = std.mem.trim(u8, bytes, std.ascii.whitespace[0..]);
    if (trimmed.len == 0 or !std.unicode.utf8ValidateSlice(trimmed)) return error.InvalidSecretFile;
    return try allocator.dupe(u8, trimmed);
}

// ------------------------------------------------------------- libcurl layer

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

const Transfer = struct {
    arena: std.mem.Allocator,
    body: std.ArrayList(u8) = .empty,
    received: usize = 0,
    retry_after_buf: [64]u8 = undefined,
    retry_after_len: usize = 0,
    uploaded_bytes: u64 = 0,
    failure: ?TransportErrorKind = null,
    stopping: *const std.atomic.Value(bool),
};

fn curlWrite(ptr: [*]u8, size: usize, nitems: usize, data: ?*anyopaque) callconv(.c) usize {
    const transfer: *Transfer = @ptrCast(@alignCast(data.?));
    const len = std.math.mul(usize, size, nitems) catch {
        transfer.failure = .response_too_large;
        return 0;
    };
    if (len > max_response_bytes -| transfer.received) {
        transfer.failure = .response_too_large;
        return 0;
    }
    transfer.body.appendSlice(transfer.arena, ptr[0..len]) catch {
        transfer.failure = .other;
        return 0;
    };
    transfer.received += len;
    return len;
}

fn captureHeaderValue(line: []const u8, dest: *[64]u8, dest_len: *usize) void {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return;
    const key = std.mem.trim(u8, line[0..colon], " \t\r\n");
    if (!std.ascii.eqlIgnoreCase(key, "Retry-After")) return;
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r\n");
    if (value.len > dest.len) return;
    @memcpy(dest[0..value.len], value);
    dest_len.* = value.len;
}

fn curlHeader(ptr: [*]u8, size: usize, nitems: usize, data: ?*anyopaque) callconv(.c) usize {
    const transfer: *Transfer = @ptrCast(@alignCast(data.?));
    const len = std.math.mul(usize, size, nitems) catch return 0;
    captureHeaderValue(ptr[0..len], &transfer.retry_after_buf, &transfer.retry_after_len);
    return len;
}

fn curlProgress(
    data: ?*anyopaque,
    _: curl.curl_off_t,
    _: curl.curl_off_t,
    _: curl.curl_off_t,
    ulnow: curl.curl_off_t,
) callconv(.c) c_int {
    const transfer: *Transfer = @ptrCast(@alignCast(data.?));
    if (ulnow > 0) transfer.uploaded_bytes = @intCast(ulnow);
    if (transfer.stopping.load(.acquire)) {
        transfer.failure = .aborted;
        return 1;
    }
    return 0;
}

const CurlSender = struct {
    handle: ?*curl.CURL,
    timeouts: Timeouts,
    stopping: *const std.atomic.Value(bool),
    allow_insecure_http: bool = false,
};

fn setopt(handle: ?*curl.CURL, key: curl.CURLoption, value: anytype) !void {
    if (curl.curl_easy_setopt(handle, key, value) != curl.CURLE_OK) return error.CurlSetOpt;
}

fn mapCurlError(code: curl.CURLcode) TransportErrorKind {
    return switch (code) {
        curl.CURLE_OPERATION_TIMEDOUT => .timeout,
        curl.CURLE_GOT_NOTHING, curl.CURLE_SEND_ERROR, curl.CURLE_RECV_ERROR, curl.CURLE_PARTIAL_FILE, curl.CURLE_WEIRD_SERVER_REPLY, curl.CURLE_HTTP2, curl.CURLE_HTTP2_STREAM => .reset,
        curl.CURLE_ABORTED_BY_CALLBACK => .aborted,
        curl.CURLE_COULDNT_RESOLVE_PROXY,
        curl.CURLE_COULDNT_RESOLVE_HOST,
        curl.CURLE_COULDNT_CONNECT,
        curl.CURLE_SSL_CONNECT_ERROR,
        curl.CURLE_PEER_FAILED_VERIFICATION,
        curl.CURLE_SSL_CACERT_BADFILE,
        curl.CURLE_SSL_CERTPROBLEM,
        curl.CURLE_SSL_CIPHER,
        curl.CURLE_SSL_ENGINE_NOTFOUND,
        curl.CURLE_SSL_ENGINE_SETFAILED,
        curl.CURLE_USE_SSL_FAILED,
        curl.CURLE_SSL_SHUTDOWN_FAILED,
        curl.CURLE_UNSUPPORTED_PROTOCOL,
        curl.CURLE_URL_MALFORMAT,
        curl.CURLE_NOT_BUILT_IN,
        curl.CURLE_FAILED_INIT,
        curl.CURLE_SSL_PINNEDPUBKEYNOTMATCH,
        curl.CURLE_SSL_INVALIDCERTSTATUS,
        => .connect,
        else => .other,
    };
}

const other_failure: TransportOutcome = .{ .failure = .{ .kind = .other } };

fn applyOptions(
    sender: *const CurlSender,
    handle: ?*curl.CURL,
    attempt: *const Attempt,
    url_z: [:0]const u8,
    slist: ?*curl.curl_slist,
    transfer: *Transfer,
) !void {
    const protocols: [*:0]const u8 = if (sender.allow_insecure_http) "http,https" else "https";
    try setopt(handle, curl.CURLOPT_URL, url_z.ptr);
    try setopt(handle, curl.CURLOPT_PROTOCOLS_STR, protocols);
    try setopt(handle, curl.CURLOPT_REDIR_PROTOCOLS_STR, @as([*:0]const u8, "https"));
    try setopt(handle, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
    try setopt(handle, curl.CURLOPT_MAXREDIRS, @as(c_long, 0));
    try setopt(handle, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, @intCast(sender.timeouts.connect_ms)));
    try setopt(handle, curl.CURLOPT_TIMEOUT_MS, @as(c_long, @intCast(sender.timeouts.total_ms)));
    try setopt(handle, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
    try setopt(handle, curl.CURLOPT_PROXY, @as([*:0]const u8, ""));
    try setopt(handle, curl.CURLOPT_ACCEPT_ENCODING, @as([*:0]const u8, ""));
    try setopt(handle, curl.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
    try setopt(handle, curl.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
    try setopt(handle, curl.CURLOPT_NOPROGRESS, @as(c_long, 0));
    try setopt(handle, curl.CURLOPT_WRITEFUNCTION, &curlWrite);
    try setopt(handle, curl.CURLOPT_WRITEDATA, transfer);
    try setopt(handle, curl.CURLOPT_HEADERFUNCTION, &curlHeader);
    try setopt(handle, curl.CURLOPT_HEADERDATA, transfer);
    try setopt(handle, curl.CURLOPT_XFERINFOFUNCTION, &curlProgress);
    try setopt(handle, curl.CURLOPT_XFERINFODATA, transfer);
    try setopt(handle, curl.CURLOPT_HTTPHEADER, slist);

    if (attempt.method == .GET) {
        try setopt(handle, curl.CURLOPT_HTTPGET, @as(c_long, 1));
    } else {
        try setopt(handle, curl.CURLOPT_POST, @as(c_long, 1));
        try setopt(handle, curl.CURLOPT_POSTFIELDSIZE, @as(c_long, @intCast(attempt.body.len)));
        if (attempt.body.len != 0) try setopt(handle, curl.CURLOPT_POSTFIELDS, attempt.body.ptr);
    }
}

fn curlSend(context: ?*anyopaque, arena: std.mem.Allocator, attempt: *const Attempt) TransportOutcome {
    const sender: *CurlSender = @ptrCast(@alignCast(context.?));
    const handle = sender.handle orelse return other_failure;

    curl.curl_easy_reset(handle);
    var transfer = Transfer{ .arena = arena, .stopping = sender.stopping };

    const url_z = arena.dupeSentinel(u8, attempt.url, 0) catch return other_failure;
    var slist: ?*curl.curl_slist = null;
    defer if (slist) |list| curl.curl_slist_free_all(list);

    var has_content_type = false;
    for (attempt.headers) |header| {
        if (std.mem.indexOfAny(u8, header.name, "\r\n\x00") != null or
            std.mem.indexOfAny(u8, header.value, "\r\n\x00") != null)
        {
            return other_failure;
        }
        if (std.ascii.eqlIgnoreCase(header.name, "Content-Type")) has_content_type = true;
        const line = std.fmt.allocPrint(arena, "{s}: {s}", .{ header.name, header.value }) catch return other_failure;
        const line_z = arena.dupeSentinel(u8, line, 0) catch return other_failure;
        const updated = curl.curl_slist_append(slist, line_z.ptr);
        if (updated == null) return other_failure;
        slist = updated;
    }
    if (attempt.method == .POST and !has_content_type) {
        const suppression: [:0]const u8 = "Content-Type:";
        const updated = curl.curl_slist_append(slist, suppression.ptr);
        if (updated == null) return other_failure;
        slist = updated;
    }

    applyOptions(sender, handle, attempt, url_z, slist, &transfer) catch return other_failure;

    const performed = curl.curl_easy_perform(handle);
    if (performed != curl.CURLE_OK) {
        var uploaded_info: curl.curl_off_t = 0;
        _ = curl.curl_easy_getinfo(handle, curl.CURLINFO_SIZE_UPLOAD_T, &uploaded_info);
        if (uploaded_info > 0) {
            const uploaded: u64 = @intCast(uploaded_info);
            if (uploaded > transfer.uploaded_bytes) transfer.uploaded_bytes = uploaded;
        }
        const kind = transfer.failure orelse mapCurlError(performed);
        return .{ .failure = .{ .kind = kind, .uploaded_bytes = transfer.uploaded_bytes } };
    }

    var status_long: c_long = 0;
    _ = curl.curl_easy_getinfo(handle, curl.CURLINFO_RESPONSE_CODE, &status_long);
    const status: u16 = if (status_long >= 0 and status_long <= 599) @intCast(status_long) else 0;
    const body = transfer.body.toOwnedSlice(arena) catch return other_failure;
    const retry_header: ?[]const u8 = if (transfer.retry_after_len != 0)
        arena.dupe(u8, transfer.retry_after_buf[0..transfer.retry_after_len]) catch return other_failure
    else
        null;
    return .{ .response = .{ .status = status, .body = body, .retry_after_header = retry_header } };
}

// -------------------------------------------------------------- worker queue

pub const Priority = enum(u8) {
    background = 0,
    interactive = 1,
};

pub const Completion = struct {
    context: ?*anyopaque = null,
    function: *const fn (?*anyopaque, *Result) void,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    outcome: Outcome,
    clock_offset_seconds: i64 = 0,
    clock_offset_updated: bool = false,
    completion: Completion,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

pub const SubmitError = error{ Stopped, QueueFull, OutOfMemory };

pub const WorkerOptions = struct {
    api_base: []const u8,
    allow_insecure_http: bool = false,
    credentials: Credentials,
    clock_offset_seconds: i64 = 0,
    timeouts: Timeouts = .{},
    main_context: ?*glib.MainContext = null,
    runtime: RuntimeCallbacks = glib_runtime,
};

const OwnedJob = struct {
    arena: std.heap.ArenaAllocator,
    job: Job,
    result: ?*Result,

    fn destroy(self: *OwnedJob) void {
        if (self.result) |result| result.deinit();
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

fn copyOptionalText(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    const text = value orelse return null;
    return try arena.dupe(u8, text);
}

fn copyJob(arena: std.mem.Allocator, job: Job) !Job {
    switch (job) {
        .healthz, .register, .list_chats => return job,
        .create_chat => |req| {
            var info: ?wire.SystemInfo = null;
            if (req.system_info) |raw| {
                info = .{
                    .os_version = try copyOptionalText(arena, raw.os_version),
                    .kernel = try copyOptionalText(arena, raw.kernel),
                    .app_version = try copyOptionalText(arena, raw.app_version),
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
            .after = try copyOptionalText(arena, req.after),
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

fn createOwnedJob(job: Job, completion: Completion) !*OwnedJob {
    const allocator = std.heap.c_allocator;
    const owned = try allocator.create(OwnedJob);
    errdefer allocator.destroy(owned);
    owned.* = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .job = undefined,
        .result = null,
    };
    errdefer owned.arena.deinit();
    owned.job = try copyJob(owned.arena.allocator(), job);

    // Allocate the result up front so the worker loop never allocates: an OOM
    // there would silently drop the completion and strand the caller.
    const result = try allocator.create(Result);
    errdefer allocator.destroy(result);
    result.* = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .outcome = undefined,
        .completion = completion,
    };
    errdefer result.arena.deinit();
    owned.result = result;
    return owned;
}

fn resultCallback(data: ?*anyopaque) callconv(.c) c_int {
    const result: *Result = @ptrCast(@alignCast(data.?));
    result.completion.function(result.completion.context, result);
    return 0;
}

const ParsedBase = struct {
    origin: []const u8,
    base_path: []const u8,
};

fn parseApiBase(api_base: []const u8, allow_insecure_http: bool) !ParsedBase {
    if (api_base.len == 0 or api_base.len > 8192) return error.InvalidApiBase;
    for (api_base) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidApiBase;
    const uri = std.Uri.parse(api_base) catch return error.InvalidApiBase;
    if (uri.user != null or uri.password != null or uri.host == null or uri.query != null or uri.fragment != null)
        return error.InvalidApiBase;
    const is_https = std.mem.eql(u8, uri.scheme, "https");
    const is_http = std.mem.eql(u8, uri.scheme, "http");
    if (!is_https and !(is_http and allow_insecure_http)) return error.InvalidApiBase;

    var trimmed = api_base;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (trimmed.len == 0) return error.InvalidApiBase;
    const scheme_end = std.mem.indexOf(u8, trimmed, "://") orelse return error.InvalidApiBase;
    const path_start = std.mem.indexOfScalarPos(u8, trimmed, scheme_end + 3, '/');
    return .{
        .origin = if (path_start) |index| trimmed[0..index] else trimmed,
        .base_path = if (path_start) |index| trimmed[index..] else "",
    };
}

pub const Worker = struct {
    origin: []u8,
    base_path: []u8,
    allow_insecure_http: bool,
    user_agent: []u8,
    credentials: Credentials,
    timeouts: Timeouts,
    main_context: *glib.MainContext,
    runtime: RuntimeCallbacks,
    session_state: SessionState,
    mutex: glib.Mutex = undefined,
    cond: glib.Cond = undefined,
    interactive: std.ArrayList(*OwnedJob) = .empty,
    background: std.ArrayList(*OwnedJob) = .empty,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    initialized: bool = false,
    started: bool = false,

    pub fn init(options: WorkerOptions) !Worker {
        if (options.credentials.app_version.len == 0 or options.credentials.app_version.len > 64)
            return error.InvalidAppVersion;
        if (!std.unicode.utf8ValidateSlice(options.credentials.app_version)) return error.InvalidAppVersion;
        if (!signing.validDeviceId(options.credentials.device_id[0..])) return error.InvalidDeviceId;
        if (options.credentials.attestation_secret) |secret| {
            if (secret.len == 0 or secret.len > max_attestation_secret_bytes) return error.InvalidSecret;
        }

        const allocator = std.heap.c_allocator;
        const base = try parseApiBase(options.api_base, options.allow_insecure_http);
        const app_version = try allocator.dupe(u8, options.credentials.app_version);
        errdefer allocator.free(app_version);
        const user_agent = try std.fmt.allocPrint(allocator, "kelpie/{s}", .{app_version});
        errdefer allocator.free(user_agent);
        const origin = try allocator.dupe(u8, base.origin);
        errdefer allocator.free(origin);
        const base_path = try allocator.dupe(u8, base.base_path);
        errdefer allocator.free(base_path);
        const secret: ?[]u8 = if (options.credentials.attestation_secret) |value|
            try allocator.dupe(u8, value)
        else
            null;
        errdefer if (secret) |value| allocator.free(value);

        return .{
            .origin = origin,
            .base_path = base_path,
            .allow_insecure_http = options.allow_insecure_http,
            .user_agent = user_agent,
            .credentials = .{
                .device_id = options.credentials.device_id,
                .key_pair = options.credentials.key_pair,
                .machine_id = options.credentials.machine_id,
                .public_key_b64 = signing.encodePublicKey(signing.publicKeyBytes(options.credentials.key_pair)),
                .app_version = app_version,
                .attestation_secret = secret,
            },
            .timeouts = options.timeouts,
            .main_context = options.main_context orelse glib.MainContext.default(),
            .runtime = options.runtime,
            .session_state = .{ .clock_offset_seconds = options.clock_offset_seconds },
        };
    }

    pub fn start(self: *Worker) !void {
        if (self.started) return;
        try ensureCurlGlobal();
        if (!self.initialized) {
            glib.Mutex.init(&self.mutex);
            glib.Cond.init(&self.cond);
            self.initialized = true;
        }
        self.stopping.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        self.started = true;
    }

    pub fn submit(self: *Worker, job: Job, priority: Priority, completion: Completion) SubmitError!void {
        if (!self.initialized) return error.Stopped;
        if (self.stopping.load(.acquire)) return error.Stopped;
        const owned = createOwnedJob(job, completion) catch return error.OutOfMemory;
        errdefer owned.destroy();

        glib.Mutex.lock(&self.mutex);
        if (self.stopping.load(.acquire)) {
            glib.Mutex.unlock(&self.mutex);
            return error.Stopped;
        }
        if (self.interactive.items.len + self.background.items.len >= max_queue_length) {
            glib.Mutex.unlock(&self.mutex);
            return error.QueueFull;
        }
        const list = if (priority == .interactive) &self.interactive else &self.background;
        list.append(std.heap.c_allocator, owned) catch {
            glib.Mutex.unlock(&self.mutex);
            return error.OutOfMemory;
        };
        glib.Cond.signal(&self.cond);
        glib.Mutex.unlock(&self.mutex);
    }

    pub fn stop(self: *Worker) void {
        if (!self.started) return;
        self.stopping.store(true, .release);
        glib.Mutex.lock(&self.mutex);
        glib.Cond.broadcast(&self.cond);
        glib.Mutex.unlock(&self.mutex);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.started = false;
    }

    pub fn deinit(self: *Worker) void {
        self.stop();
        // Normally empty: the worker drains the queue on stop. Jobs can only
        // remain if the thread never ran (e.g. spawn failure).
        for (self.interactive.items) |owned| owned.destroy();
        for (self.background.items) |owned| owned.destroy();
        if (self.initialized) {
            glib.Cond.clear(&self.cond);
            glib.Mutex.clear(&self.mutex);
            self.initialized = false;
        }
        if (self.credentials.attestation_secret) |secret| std.heap.c_allocator.free(secret);
        std.heap.c_allocator.free(self.credentials.app_version);
        std.heap.c_allocator.free(self.user_agent);
        std.heap.c_allocator.free(self.base_path);
        std.heap.c_allocator.free(self.origin);
        self.interactive.deinit(std.heap.c_allocator);
        self.background.deinit(std.heap.c_allocator);
        self.* = undefined;
    }

    fn popLocked(self: *Worker) ?*OwnedJob {
        if (self.interactive.items.len != 0) return self.interactive.orderedRemove(0);
        if (self.background.items.len != 0) return self.background.orderedRemove(0);
        return null;
    }

    fn postResult(self: *Worker, result: *Result) void {
        glib.MainContext.invokeFull(
            self.main_context,
            glib.PRIORITY_DEFAULT,
            resultCallback,
            result,
            null,
        );
    }

    fn workerMain(self: *Worker) void {
        const handle = curl.curl_easy_init();
        defer if (handle) |h| curl.curl_easy_cleanup(h);
        var sender = CurlSender{
            .handle = handle,
            .timeouts = self.timeouts,
            .stopping = &self.stopping,
            .allow_insecure_http = self.allow_insecure_http,
        };
        const transport = Transport{ .context = &sender, .send = curlSend };
        var ctx = SessionContext{
            .credentials = &self.credentials,
            .origin = self.origin,
            .base_path = self.base_path,
            .user_agent = self.user_agent,
            .allow_insecure_http = self.allow_insecure_http,
            .runtime = self.runtime,
            .transport = transport,
        };

        while (true) {
            glib.Mutex.lock(&self.mutex);
            var owned: ?*OwnedJob = null;
            while (true) {
                owned = self.popLocked();
                if (owned != null) break;
                if (self.stopping.load(.acquire)) {
                    glib.Mutex.unlock(&self.mutex);
                    return;
                }
                glib.Cond.wait(&self.cond, &self.mutex);
            }
            glib.Mutex.unlock(&self.mutex);

            const job = owned.?;
            const result = job.result.?;
            job.result = null;
            defer job.destroy();

            if (self.stopping.load(.acquire)) {
                result.outcome = .{ .failure = makeFailure("BUSY", "Support service is stopping", .local, 0) };
                result.clock_offset_seconds = self.session_state.clock_offset_seconds;
            } else {
                const run = runJob(
                    job.arena.allocator(),
                    result.arena.allocator(),
                    &ctx,
                    &self.session_state,
                    job.job,
                ) catch {
                    result.outcome = .{ .failure = makeFailure("INVALID_STATE", "Out of memory", .local, 0) };
                    result.clock_offset_seconds = self.session_state.clock_offset_seconds;
                    self.postResult(result);
                    continue;
                };
                result.outcome = run.outcome;
                result.clock_offset_seconds = run.clock_offset_seconds;
                result.clock_offset_updated = run.clock_offset_updated;
            }
            self.postResult(result);
        }
    }
};

// ------------------------------------------------------------------- tests

test "api base parsing supports path prefixes and requires QA override for http" {
    const root = try parseApiBase("https://api.example.test/", false);
    try std.testing.expectEqualStrings("https://api.example.test", root.origin);
    try std.testing.expectEqualStrings("", root.base_path);

    const with_path = try parseApiBase("https://api.example.test/base/", false);
    try std.testing.expectEqualStrings("https://api.example.test", with_path.origin);
    try std.testing.expectEqualStrings("/base", with_path.base_path);

    try std.testing.expectError(error.InvalidApiBase, parseApiBase("http://127.0.0.1:8080", false));
    const insecure = try parseApiBase("http://127.0.0.1:8080/prefix/", true);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", insecure.origin);
    try std.testing.expectEqualStrings("/prefix", insecure.base_path);
    try std.testing.expectError(error.InvalidApiBase, parseApiBase("https://api.example.test?x=1", false));
    try std.testing.expectError(error.InvalidApiBase, parseApiBase("https://user:pass@api.example.test", false));
}

test "base path prefixes are part of the signed path" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();
    h.ctx.origin = "https://api.example.test";
    h.ctx.base_path = "/base";
    const responses = [_]TransportOutcome{
        .{ .response = .{ .status = 200, .body = "{\"chats\":[]}" } },
    };
    h.scripted.responses = &responses;
    const run = try h.run(.list_chats);
    try std.testing.expect(run.outcome == .list_chats);
    const attempt = h.scripted.attempts.items[0];
    try std.testing.expectEqualStrings("https://api.example.test/base/v1/chats", attempt.url);
    try std.testing.expectEqualStrings("/base/v1/chats", attempt.signed_path);
    try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
}

const TestRuntime = struct {
    now: i64,
    nonce_counter: u32 = 0,
};

fn testNowUnix(context: ?*anyopaque) i64 {
    const runtime: *TestRuntime = @ptrCast(@alignCast(context.?));
    return runtime.now;
}

fn testNewNonce(context: ?*anyopaque) error{NonceUnavailable}!signing.Nonce {
    const runtime: *TestRuntime = @ptrCast(@alignCast(context.?));
    runtime.nonce_counter += 1;
    var nonce: signing.Nonce = undefined;
    _ = std.fmt.bufPrint(
        &nonce,
        "00000000-0000-4000-8000-{d:0>12}",
        .{runtime.nonce_counter},
    ) catch return error.NonceUnavailable;
    if (!signing.validUuidV4(&nonce)) return error.NonceUnavailable;
    return nonce;
}

const ScriptedTransport = struct {
    responses: []const TransportOutcome = &.{},
    index: usize = 0,
    attempts: std.ArrayList(Attempt) = .empty,
    allocator: std.mem.Allocator,
};

fn scriptedSend(context: ?*anyopaque, _: std.mem.Allocator, attempt: *const Attempt) TransportOutcome {
    const scripted: *ScriptedTransport = @ptrCast(@alignCast(context.?));
    scripted.attempts.append(scripted.allocator, attempt.*) catch return .{ .failure = .{ .kind = .other } };
    if (scripted.index >= scripted.responses.len) return .{ .failure = .{ .kind = .other } };
    const outcome = scripted.responses[scripted.index];
    scripted.index += 1;
    return outcome;
}

fn testCredentials(attestation_secret: ?[]const u8) !Credentials {
    var machine_id: signing.MachineId = undefined;
    @memcpy(&machine_id, "0123456789abcdef0123456789abcdef");
    var seed: signing.Seed = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index);
    return credentialsFromSeed(machine_id, seed, "0.1.0", attestation_secret);
}

const Harness = struct {
    job_arena: std.heap.ArenaAllocator,
    result_arena: std.heap.ArenaAllocator,
    runtime: TestRuntime,
    scripted: ScriptedTransport,
    credentials: Credentials,
    state: SessionState,
    ctx: SessionContext,

    fn init(
        self: *Harness,
        responses: []const TransportOutcome,
        attestation_secret: ?[]const u8,
        initial_offset: i64,
    ) !void {
        self.job_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.job_arena.deinit();
        self.result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.result_arena.deinit();
        self.runtime = .{ .now = 1_763_500_000 };
        self.scripted = .{ .responses = responses, .allocator = std.testing.allocator };
        self.state = .{ .clock_offset_seconds = initial_offset };
        self.credentials = try testCredentials(attestation_secret);
        self.ctx = .{
            .credentials = &self.credentials,
            .origin = "https://api.example.test",
            .base_path = "",
            .user_agent = "kelpie/0.1.0",
            .allow_insecure_http = false,
            .runtime = .{ .context = &self.runtime, .now_unix = testNowUnix, .new_nonce = testNewNonce },
            .transport = .{ .context = &self.scripted, .send = scriptedSend },
        };
    }

    fn deinit(self: *Harness) void {
        self.scripted.attempts.deinit(std.testing.allocator);
        self.job_arena.deinit();
        self.result_arena.deinit();
    }

    fn run(self: *Harness, job: Job) !RunResult {
        return runJob(self.job_arena.allocator(), self.result_arena.allocator(), &self.ctx, &self.state, job);
    }
};

fn resetScripted(h: *Harness, responses: []const TransportOutcome) void {
    h.scripted.responses = responses;
    h.scripted.index = 0;
    h.scripted.attempts.clearRetainingCapacity();
}

fn headerValue(attempt: *const Attempt, name: []const u8) ?[]const u8 {
    for (attempt.headers) |header| {
        if (std.mem.eql(u8, header.name, name)) return header.value;
    }
    return null;
}

fn verifyAttempt(credentials: *const Credentials, attempt: *const Attempt) !bool {
    if (!attempt.signed) {
        if (headerValue(attempt, signing.header_device_id) != null) return false;
        if (headerValue(attempt, signing.header_signature) != null) return false;
        return true;
    }
    const device_id = headerValue(attempt, signing.header_device_id) orelse return false;
    const timestamp = headerValue(attempt, signing.header_timestamp) orelse return false;
    const nonce = headerValue(attempt, signing.header_nonce) orelse return false;
    const signature = headerValue(attempt, signing.header_signature) orelse return false;
    if (!std.mem.eql(u8, device_id, credentials.device_id[0..])) return false;
    if (!signing.validUuidV4(nonce)) return false;
    const sts = try signing.stringToSign(
        std.testing.allocator,
        attempt.method.text(),
        attempt.signed_path,
        attempt.query,
        attempt.body,
        timestamp,
        nonce,
    );
    defer std.testing.allocator.free(sts);
    return signing.verifySignatureBase64(credentials.public_key_b64[0..], signature, sts);
}

const test_chat_id = "dvr_abcdefghijklmnopqrstuvwxyz";
const test_att_id = "att_0123456789abcdef0123456789abcdef";
const test_chat_json =
    "{\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"subject\":\"Help\",\"status\":\"open\"," ++
    "\"short_code\":\"A1B2C3D4\",\"created_at\":\"2026-11-19T15:04:05Z\"," ++
    "\"last_activity\":\"2026-11-19T15:05:05Z\",\"expires_at\":\"2026-12-19T15:04:05Z\"}";
const test_message_json =
    "{\"id\":\"1700000000000000001\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\"," ++
    "\"direction\":\"user\",\"author\":\"You\",\"body\":\"hello\",\"created_at\":\"2026-11-19T15:04:05Z\"," ++
    "\"client_msg_id\":\"abcd1234\",\"attachments\":[]}";
const test_create_json =
    "{\"chat\":" ++ test_chat_json ++ ",\"message\":" ++ test_message_json ++ "}";
const test_send_json = "{\"message\":" ++ test_message_json ++ "}";
const test_page_json =
    "{\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"messages\":[" ++ test_message_json ++ "],\"has_more\":false}";
const test_close_json = "{\"chat\":" ++ test_chat_json ++ "}";
const test_attachment_json =
    "{\"attachment_id\":\"att_0123456789abcdef0123456789abcdef\"," ++
    "\"upload_url\":\"https://s3.example.test/upload?X-Amz-Signature=abc\"," ++
    "\"expires_at\":\"2026-11-19T15:10:00Z\",\"content_type\":\"text/plain\"}";
const test_attachment_url_json =
    "{\"url\":\"https://s3.example.test/object?X-Amz-Signature=def\"," ++
    "\"expires_at\":\"2026-11-19T15:10:00Z\"}";

test "signed endpoints build canonical headers, bodies and queries" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();
    const a = h.job_arena.allocator();

    var responses: [9]TransportOutcome = undefined;
    responses[0] = .{ .response = .{ .status = 200, .body = "{\"ok\":true}" } };
    var reg_response_buf: [256]u8 = undefined;
    const reg_response = try std.fmt.bufPrint(
        &reg_response_buf,
        "{{\"device_id\":\"{s}\",\"registered_at\":\"2026-11-19T15:04:05Z\",\"created\":true}}",
        .{h.credentials.device_id[0..]},
    );
    responses[1] = .{ .response = .{ .status = 200, .body = reg_response } };
    responses[2] = .{ .response = .{ .status = 200, .body = "{\"chats\":[" ++ test_chat_json ++ "]}" } };
    responses[3] = .{ .response = .{ .status = 201, .body = test_create_json } };
    responses[4] = .{ .response = .{ .status = 200, .body = test_page_json } };
    responses[5] = .{ .response = .{ .status = 201, .body = test_send_json } };
    responses[6] = .{ .response = .{ .status = 200, .body = test_close_json } };
    responses[7] = .{ .response = .{ .status = 200, .body = test_attachment_json } };
    responses[8] = .{ .response = .{ .status = 200, .body = test_attachment_url_json } };
    h.scripted.responses = &responses;

    // healthz: unsigned, no auth headers, no content type.
    {
        const run = try h.run(.healthz);
        try std.testing.expect(run.outcome == .healthz and run.outcome.healthz.ok);
        const attempt = h.scripted.attempts.items[0];
        try std.testing.expectEqual(Method.GET, attempt.method);
        try std.testing.expectEqualStrings("https://api.example.test/healthz", attempt.url);
        try std.testing.expectEqualStrings("", attempt.body);
        try std.testing.expect(headerValue(&attempt, "Content-Type") == null);
        try std.testing.expect(headerValue(&attempt, "Accept").?[0] == 'a');
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }

    // register without attestation: unsigned with compact JSON body.
    {
        const run = try h.run(.register);
        try std.testing.expect(run.outcome == .register);
        try std.testing.expect(run.outcome.register.created);
        const attempt = h.scripted.attempts.items[1];
        try std.testing.expectEqual(Method.POST, attempt.method);
        try std.testing.expectEqualStrings("https://api.example.test/v1/devices/register", attempt.url);
        try std.testing.expect(headerValue(&attempt, "Content-Type") != null);
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
        const expected_body = try wire.serializeRegisterBody(
            a,
            h.credentials.machine_id[0..],
            h.credentials.public_key_b64[0..],
            "0.1.0",
            1_763_500_000,
            null,
        );
        try std.testing.expectEqualStrings(expected_body, attempt.body);
    }

    // list chats signed GET without body/content type.
    {
        const run = try h.run(.list_chats);
        try std.testing.expectEqual(@as(usize, 1), run.outcome.list_chats.chats.len);
        const attempt = h.scripted.attempts.items[2];
        try std.testing.expectEqual(Method.GET, attempt.method);
        try std.testing.expectEqualStrings("https://api.example.test/v1/chats", attempt.url);
        try std.testing.expectEqualStrings("", attempt.body);
        try std.testing.expect(headerValue(&attempt, "Content-Type") == null);
        try std.testing.expectEqualStrings("1763500000", headerValue(&attempt, signing.header_timestamp).?);
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }

    // create chat trims subject and serializes optional system info.
    {
        const run = try h.run(.{ .create_chat = .{
            .subject = "  Help me  ",
            .message = "caf\xc3\xa9 \xf0\x9f\x9a\x80",
            .client_msg_id = "abcd1234",
            .system_info = .{ .os_version = "Devario OS 1.4.2", .kernel = "6.12", .app_version = "0.1.0" },
        } });
        try std.testing.expect(run.outcome == .create_chat);
        try std.testing.expect(!run.outcome.create_chat.deduplicated);
        const attempt = h.scripted.attempts.items[3];
        try std.testing.expectEqual(Method.POST, attempt.method);
        try std.testing.expectEqualStrings("https://api.example.test/v1/chats", attempt.url);
        try std.testing.expect(headerValue(&attempt, "Content-Type") != null);
        const expected_body = try wire.serializeCreateChatBody(
            a,
            "Help me",
            "caf\xc3\xa9 \xf0\x9f\x9a\x80",
            "abcd1234",
            .{ .os_version = "Devario OS 1.4.2", .kernel = "6.12", .app_version = "0.1.0" },
        );
        try std.testing.expectEqualStrings(expected_body, attempt.body);
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }

    // messages query canonical order and signing over the query.
    {
        const run = try h.run(.{ .get_messages = .{
            .chat_id = test_chat_id,
            .after = "1700000000000000000",
            .limit = 100,
        } });
        try std.testing.expectEqual(@as(usize, 1), run.outcome.get_messages.messages.len);
        const attempt = h.scripted.attempts.items[4];
        try std.testing.expectEqualStrings(
            "https://api.example.test/v1/chats/" ++ test_chat_id ++ "/messages?after=1700000000000000000&limit=100",
            attempt.url,
        );
        try std.testing.expectEqual(@as(usize, 2), attempt.query.len);
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }

    // send message with attachments and empty body allowed.
    {
        const run = try h.run(.{ .send_message = .{
            .chat_id = test_chat_id,
            .body = "",
            .client_msg_id = "abcd1234",
            .attachment_ids = &.{test_att_id},
        } });
        try std.testing.expect(run.outcome == .send_message);
        const attempt = h.scripted.attempts.items[5];
        try std.testing.expectEqualStrings(
            "https://api.example.test/v1/chats/" ++ test_chat_id ++ "/messages",
            attempt.url,
        );
        const expected_body = try wire.serializeSendMessageBody(a, "", "abcd1234", &.{test_att_id});
        try std.testing.expectEqualStrings(expected_body, attempt.body);
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }

    // close chat: signed POST with empty body and no content type.
    {
        const run = try h.run(.{ .close_chat = .{ .chat_id = test_chat_id } });
        try std.testing.expect(run.outcome == .close_chat);
        const attempt = h.scripted.attempts.items[6];
        try std.testing.expectEqual(Method.POST, attempt.method);
        try std.testing.expectEqualStrings("", attempt.body);
        try std.testing.expect(headerValue(&attempt, "Content-Type") == null);
        try std.testing.expectEqualStrings(
            "https://api.example.test/v1/chats/" ++ test_chat_id ++ "/close",
            attempt.url,
        );
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }

    // create attachment and presigned URL route.
    {
        const run = try h.run(.{ .create_attachment = .{
            .chat_id = test_chat_id,
            .filename = "crash.log",
            .size_bytes = 123,
            .content_type = "text/plain",
        } });
        try std.testing.expect(run.outcome == .create_attachment);
        try std.testing.expectEqualStrings(test_att_id, run.outcome.create_attachment.attachment_id);
        const attempt = h.scripted.attempts.items[7];
        const expected_body = try wire.serializeCreateAttachmentBody(a, "crash.log", 123, "text/plain");
        try std.testing.expectEqualStrings(expected_body, attempt.body);
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }
    {
        const run = try h.run(.{ .attachment_url = .{ .chat_id = test_chat_id, .attachment_id = test_att_id } });
        try std.testing.expect(run.outcome == .attachment_url);
        const attempt = h.scripted.attempts.items[8];
        try std.testing.expectEqual(Method.GET, attempt.method);
        try std.testing.expectEqualStrings(
            "https://api.example.test/v1/chats/" ++ test_chat_id ++ "/attachments/" ++ test_att_id ++ "/url",
            attempt.url,
        );
        try std.testing.expect(try verifyAttempt(&h.credentials, &attempt));
    }
}

test "local validation rejects malformed requests before transport" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();

    const long_subject: [101]u8 = @splat('x');
    const long_body: [4001]u8 = @splat('x');
    const long_info: [201]u8 = @splat('x');
    const five_ids = [_][]const u8{ test_att_id, test_att_id, test_att_id, test_att_id, test_att_id };
    const invalid_jobs = [_]struct { job: Job, code: []const u8 }{
        .{ .job = .{ .create_chat = .{ .subject = "   ", .message = "m", .client_msg_id = "abcd1234" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_chat = .{ .subject = &long_subject, .message = "m", .client_msg_id = "abcd1234" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_chat = .{ .subject = "s", .message = "", .client_msg_id = "abcd1234" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_chat = .{ .subject = "s", .message = &long_body, .client_msg_id = "abcd1234" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_chat = .{ .subject = "s", .message = "m", .client_msg_id = "short" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_chat = .{ .subject = "s", .message = "m", .client_msg_id = "abcd1234", .system_info = .{ .os_version = &long_info } } }, .code = "INVALID_BODY" },
        .{ .job = .{ .get_messages = .{ .chat_id = "bad" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .get_messages = .{ .chat_id = test_chat_id, .after = "abc" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .get_messages = .{ .chat_id = test_chat_id, .limit = 101 } }, .code = "INVALID_BODY" },
        .{ .job = .{ .get_messages = .{ .chat_id = test_chat_id, .limit = 0 } }, .code = "INVALID_BODY" },
        .{ .job = .{ .send_message = .{ .chat_id = test_chat_id, .body = "   ", .client_msg_id = "abcd1234" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .send_message = .{ .chat_id = test_chat_id, .body = "hi", .client_msg_id = "short" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .send_message = .{ .chat_id = test_chat_id, .body = "hi", .client_msg_id = "abcd1234", .attachment_ids = &five_ids } }, .code = "INVALID_BODY" },
        .{ .job = .{ .send_message = .{ .chat_id = test_chat_id, .body = "hi", .client_msg_id = "abcd1234", .attachment_ids = &.{"att_bad"} } }, .code = "INVALID_BODY" },
        .{ .job = .{ .close_chat = .{ .chat_id = "bad" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_attachment = .{ .chat_id = test_chat_id, .filename = "", .size_bytes = 1, .content_type = "text/plain" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .create_attachment = .{ .chat_id = test_chat_id, .filename = "a.log", .size_bytes = 0, .content_type = "text/plain" } }, .code = "ATTACHMENT_TOO_LARGE" },
        .{ .job = .{ .create_attachment = .{ .chat_id = test_chat_id, .filename = "a.log", .size_bytes = 10 * 1024 * 1024 + 1, .content_type = "text/plain" } }, .code = "ATTACHMENT_TOO_LARGE" },
        .{ .job = .{ .create_attachment = .{ .chat_id = test_chat_id, .filename = "a.gif", .size_bytes = 1, .content_type = "image/gif" } }, .code = "INVALID_BODY" },
        .{ .job = .{ .attachment_url = .{ .chat_id = test_chat_id, .attachment_id = "att_bad" } }, .code = "INVALID_BODY" },
    };

    for (invalid_jobs) |case| {
        const run = try h.run(case.job);
        try std.testing.expect(run.outcome == .failure);
        try std.testing.expectEqualStrings(case.code, run.outcome.failure.error_info.code);
        try std.testing.expectEqual(FailureKind.local, run.outcome.failure.kind);
        try std.testing.expectEqual(@as(u16, 0), run.outcome.failure.http_status);
    }
    try std.testing.expectEqual(@as(usize, 0), h.scripted.attempts.items.len);
}

test "error envelope matrix maps statuses, codes and retry-after" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();

    const send_job: Job = .{ .send_message = .{ .chat_id = test_chat_id, .body = "hi", .client_msg_id = "abcd1234" } };
    const create_job: Job = .{ .create_chat = .{ .subject = "s", .message = "m", .client_msg_id = "abcd1234" } };
    const cases = [_]struct {
        response: RawResponse,
        job: Job,
        code: []const u8,
        message: []const u8 = "",
        retry_after: ?u32 = null,
        safe: bool = false,
        kind: FailureKind = .api,
    }{
        .{ .response = .{ .status = 400, .body = "{\"error\":{\"code\":\"INVALID_BODY\",\"message\":\"bad body\"}}" }, .job = send_job, .code = "INVALID_BODY", .message = "bad body" },
        .{ .response = .{ .status = 403, .body = "{\"error\":{\"code\":\"DEVICE_REVOKED\",\"message\":\"revoked\"}}" }, .job = send_job, .code = "DEVICE_REVOKED" },
        .{ .response = .{ .status = 403, .body = "{\"error\":{\"code\":\"QUOTA_EXCEEDED\",\"message\":\"open limit\"}}" }, .job = create_job, .code = "QUOTA_EXCEEDED" },
        .{ .response = .{ .status = 404, .body = "{\"error\":{\"code\":\"UNKNOWN_CHAT\",\"message\":\"missing\"}}" }, .job = send_job, .code = "UNKNOWN_CHAT" },
        .{ .response = .{ .status = 404, .body = "{\"message\":\"Not Found\"}" }, .job = send_job, .code = "NOT_FOUND", .message = "Not Found" },
        .{ .response = .{ .status = 409, .body = "{\"error\":{\"code\":\"DEVICE_KEY_CONFLICT\",\"message\":\"conflict\"}}" }, .job = .register, .code = "DEVICE_KEY_CONFLICT" },
        .{ .response = .{ .status = 409, .body = "{\"error\":{\"code\":\"CHAT_CLOSED\",\"message\":\"closed\"}}" }, .job = send_job, .code = "CHAT_CLOSED" },
        .{ .response = .{ .status = 410, .body = "{\"error\":{\"code\":\"CHAT_EXPIRED\",\"message\":\"expired\"}}" }, .job = send_job, .code = "CHAT_EXPIRED" },
        .{ .response = .{ .status = 413, .body = "{\"error\":{\"code\":\"ATTACHMENT_TOO_LARGE\",\"message\":\"too large\"}}" }, .job = send_job, .code = "ATTACHMENT_TOO_LARGE" },
        .{ .response = .{ .status = 429, .body = "{\"error\":{\"code\":\"RATE_LIMITED\",\"message\":\"slow\",\"retry_after\":7}}", .retry_after_header = " 42 " }, .job = send_job, .code = "RATE_LIMITED", .retry_after = 42 },
        .{ .response = .{ .status = 429, .body = "{\"error\":{\"code\":\"RATE_LIMITED\",\"message\":\"slow\",\"retry_after\":7}}" }, .job = send_job, .code = "RATE_LIMITED", .retry_after = 7 },
        .{ .response = .{ .status = 429, .body = "{\"error\":{\"code\":\"RATE_LIMITED\",\"message\":\"slow\"}}" }, .job = send_job, .code = "RATE_LIMITED", .retry_after = 300 },
        .{ .response = .{ .status = 502, .body = "{\"error\":{\"code\":\"FLUXER_ERROR\",\"message\":\"upstream\"}}" }, .job = create_job, .code = "FLUXER_ERROR", .safe = true },
        .{ .response = .{ .status = 500, .body = "<html>gateway error</html>" }, .job = send_job, .code = "HTTP_ERROR" },
        .{ .response = .{ .status = 418, .body = "{\"error\":{\"code\":\"WEIRD_CODE\",\"message\":\"unknown\"}}" }, .job = send_job, .code = "WEIRD_CODE" },
        .{ .response = .{ .status = 200, .body = "not json" }, .job = send_job, .code = "INVALID_RESPONSE", .kind = .protocol },
    };

    var responses: [cases.len]TransportOutcome = undefined;
    for (cases, 0..) |case, index| responses[index] = .{ .response = case.response };
    h.scripted.responses = &responses;

    for (cases) |case| {
        const run = try h.run(case.job);
        try std.testing.expect(run.outcome == .failure);
        const failure = run.outcome.failure;
        try std.testing.expectEqualStrings(case.code, failure.error_info.code);
        if (case.message.len != 0) try std.testing.expectEqualStrings(case.message, failure.error_info.message);
        try std.testing.expectEqual(case.retry_after, failure.error_info.retry_after);
        try std.testing.expectEqual(case.safe, failure.create_retry_safe);
        try std.testing.expectEqual(case.kind, failure.kind);
        try std.testing.expectEqual(case.response.status, failure.http_status);
    }
}

test "401 clock skew updates offset and retries once with a fresh nonce" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();

    const responses = [_]TransportOutcome{
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"INVALID_TIMESTAMP\",\"message\":\"stale\",\"server_time\":1763500600}}" } },
        .{ .response = .{ .status = 200, .body = "{\"chats\":[]}" } },
    };
    h.scripted.responses = &responses;

    const run = try h.run(.list_chats);
    try std.testing.expect(run.outcome == .list_chats);
    try std.testing.expect(run.clock_offset_updated);
    try std.testing.expectEqual(@as(i64, 600), run.clock_offset_seconds);
    try std.testing.expectEqual(@as(i64, 600), h.state.clock_offset_seconds);
    try std.testing.expectEqual(@as(usize, 2), h.scripted.attempts.items.len);
    const first = h.scripted.attempts.items[0];
    const second = h.scripted.attempts.items[1];
    try std.testing.expectEqualStrings("1763500000", headerValue(&first, signing.header_timestamp).?);
    try std.testing.expectEqualStrings("1763500600", headerValue(&second, signing.header_timestamp).?);
    try std.testing.expect(!std.mem.eql(
        u8,
        headerValue(&first, signing.header_nonce).?,
        headerValue(&second, signing.header_nonce).?,
    ));
    try std.testing.expect(try verifyAttempt(&h.credentials, &first));
    try std.testing.expect(try verifyAttempt(&h.credentials, &second));
}

test "registration retries once on stale attestation timestamp and recomputes attestation" {
    var h: Harness = undefined;
    try h.init(&.{}, "secret", 0);
    defer h.deinit();

    var reg_response_buf: [256]u8 = undefined;
    const reg_response = try std.fmt.bufPrint(
        &reg_response_buf,
        "{{\"device_id\":\"{s}\",\"registered_at\":\"2026-11-19T15:04:05Z\"}}",
        .{h.credentials.device_id[0..]},
    );
    const responses = [_]TransportOutcome{
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"ATTESTATION_EXPIRED\",\"message\":\"stale\",\"server_time\":1763500600}}" } },
        .{ .response = .{ .status = 200, .body = reg_response } },
    };
    h.scripted.responses = &responses;

    const run = try h.run(.register);
    try std.testing.expect(run.outcome == .register);
    try std.testing.expect(run.clock_offset_updated);
    try std.testing.expectEqual(@as(i64, 600), run.clock_offset_seconds);
    try std.testing.expectEqual(@as(usize, 2), h.scripted.attempts.items.len);
    try std.testing.expect(try verifyAttempt(&h.credentials, &h.scripted.attempts.items[0]));
    try std.testing.expect(try verifyAttempt(&h.credentials, &h.scripted.attempts.items[1]));

    const ParsedBody = struct { timestamp: i64, attestation: []const u8 };
    var parsed0 = try std.json.parseFromSlice(ParsedBody, std.testing.allocator, h.scripted.attempts.items[0].body, .{ .ignore_unknown_fields = true });
    defer parsed0.deinit();
    var parsed1 = try std.json.parseFromSlice(ParsedBody, std.testing.allocator, h.scripted.attempts.items[1].body, .{ .ignore_unknown_fields = true });
    defer parsed1.deinit();
    try std.testing.expectEqual(@as(i64, 1_763_500_000), parsed0.value.timestamp);
    try std.testing.expectEqual(@as(i64, 1_763_500_600), parsed1.value.timestamp);
    try std.testing.expect(!std.mem.eql(u8, parsed0.value.attestation, parsed1.value.attestation));

    var ts0_buf: [20]u8 = undefined;
    const ts0 = try std.fmt.bufPrint(&ts0_buf, "{d}", .{parsed0.value.timestamp});
    try std.testing.expect(signing.verifyAttestation(
        "secret",
        h.credentials.machine_id[0..],
        h.credentials.public_key_b64[0..],
        "0.1.0",
        ts0,
        parsed0.value.attestation,
    ));
    var ts1_buf: [20]u8 = undefined;
    const ts1 = try std.fmt.bufPrint(&ts1_buf, "{d}", .{parsed1.value.timestamp});
    try std.testing.expect(signing.verifyAttestation(
        "secret",
        h.credentials.machine_id[0..],
        h.credentials.public_key_b64[0..],
        "0.1.0",
        ts1,
        parsed1.value.attestation,
    ));
}

test "persistent 401 and INVALID_ATTESTATION do not loop" {
    var h: Harness = undefined;
    try h.init(&.{}, "secret", 0);
    defer h.deinit();

    const responses = [_]TransportOutcome{
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"INVALID_TIMESTAMP\",\"message\":\"stale\",\"server_time\":1763500600}}" } },
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"INVALID_TIMESTAMP\",\"message\":\"still stale\",\"server_time\":1763500600}}" } },
    };
    h.scripted.responses = &responses;
    const run = try h.run(.list_chats);
    try std.testing.expect(run.outcome == .failure);
    try std.testing.expectEqualStrings("INVALID_TIMESTAMP", run.outcome.failure.error_info.code);
    try std.testing.expectEqualStrings("still stale", run.outcome.failure.error_info.message);
    try std.testing.expectEqual(@as(usize, 2), h.scripted.attempts.items.len);
    try std.testing.expect(run.clock_offset_updated);

    var h2: Harness = undefined;
    try h2.init(&.{}, "secret", 0);
    defer h2.deinit();
    const invalid_attestation = [_]TransportOutcome{
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"INVALID_ATTESTATION\",\"message\":\"denied\",\"server_time\":1763500600}}" } },
    };
    h2.scripted.responses = &invalid_attestation;
    const run2 = try h2.run(.register);
    try std.testing.expect(run2.outcome == .failure);
    try std.testing.expectEqualStrings("INVALID_ATTESTATION", run2.outcome.failure.error_info.code);
    try std.testing.expectEqual(@as(usize, 1), h2.scripted.attempts.items.len);
    try std.testing.expect(!run2.clock_offset_updated);
    try std.testing.expectEqual(@as(i64, 0), h2.state.clock_offset_seconds);

    var h3: Harness = undefined;
    try h3.init(&.{}, null, 0);
    defer h3.deinit();
    const no_server_time = [_]TransportOutcome{
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"INVALID_TIMESTAMP\",\"message\":\"stale\"}}" } },
    };
    h3.scripted.responses = &no_server_time;
    const run3 = try h3.run(.list_chats);
    try std.testing.expect(run3.outcome == .failure);
    try std.testing.expectEqualStrings("INVALID_TIMESTAMP", run3.outcome.failure.error_info.code);
    try std.testing.expectEqual(@as(usize, 1), h3.scripted.attempts.items.len);
    try std.testing.expect(!run3.clock_offset_updated);
}

test "create-chat failures distinguish ambiguous timeouts from safe retries" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();
    const create_job: Job = .{ .create_chat = .{
        .subject = "s",
        .message = "m",
        .client_msg_id = "abcd1234",
    } };

    const ambiguous = [_]TransportOutcome{
        .{ .failure = .{ .kind = .timeout, .uploaded_bytes = 64 } },
    };
    resetScripted(&h, &ambiguous);
    {
        const run = try h.run(create_job);
        try std.testing.expect(run.outcome == .failure);
        try std.testing.expectEqualStrings("AMBIGUOUS_CREATE", run.outcome.failure.error_info.code);
        try std.testing.expectEqual(FailureKind.transport, run.outcome.failure.kind);
        try std.testing.expect(!run.outcome.failure.create_retry_safe);
        try std.testing.expectEqual(@as(u16, 0), run.outcome.failure.http_status);
        try std.testing.expectEqual(@as(usize, 1), h.scripted.attempts.items.len);
    }

    const connect_failure = [_]TransportOutcome{
        .{ .failure = .{ .kind = .connect, .uploaded_bytes = 0 } },
    };
    resetScripted(&h, &connect_failure);
    {
        const run = try h.run(create_job);
        try std.testing.expect(run.outcome == .failure);
        try std.testing.expectEqualStrings("NETWORK", run.outcome.failure.error_info.code);
        try std.testing.expect(run.outcome.failure.create_retry_safe);
        try std.testing.expectEqual(@as(usize, 1), h.scripted.attempts.items.len);
    }

    const server_error = [_]TransportOutcome{
        .{ .response = .{ .status = 500, .body = "{\"error\":{\"code\":\"INTERNAL\",\"message\":\"oops\"}}" } },
    };
    resetScripted(&h, &server_error);
    {
        const run = try h.run(create_job);
        try std.testing.expect(run.outcome == .failure);
        try std.testing.expectEqualStrings("INTERNAL", run.outcome.failure.error_info.code);
        try std.testing.expect(run.outcome.failure.create_retry_safe);
        try std.testing.expectEqual(@as(usize, 1), h.scripted.attempts.items.len);
    }

    const body_invalid = [_]TransportOutcome{
        .{ .response = .{ .status = 400, .body = "{\"error\":{\"code\":\"INVALID_BODY\",\"message\":\"bad\"}}" } },
    };
    resetScripted(&h, &body_invalid);
    {
        const run = try h.run(create_job);
        try std.testing.expect(run.outcome == .failure);
        try std.testing.expect(!run.outcome.failure.create_retry_safe);
    }

    const deduplicated = [_]TransportOutcome{
        .{ .response = .{ .status = 200, .body = "{\"chat\":" ++ test_chat_json ++ ",\"message\":" ++ test_message_json ++ ",\"deduplicated\":true}" } },
    };
    resetScripted(&h, &deduplicated);
    {
        const run = try h.run(create_job);
        try std.testing.expect(run.outcome == .create_chat);
        try std.testing.expect(run.outcome.create_chat.deduplicated);
    }
}

test "401 retry on create-chat keeps the body and client_msg_id stable" {
    var h: Harness = undefined;
    try h.init(&.{}, null, 0);
    defer h.deinit();
    const responses = [_]TransportOutcome{
        .{ .response = .{ .status = 401, .body = "{\"error\":{\"code\":\"INVALID_SIGNATURE\",\"message\":\"stale\",\"server_time\":1763500500}}" } },
        .{ .response = .{ .status = 201, .body = test_create_json } },
    };
    h.scripted.responses = &responses;
    const run = try h.run(.{ .create_chat = .{
        .subject = "s",
        .message = "m",
        .client_msg_id = "abcd1234",
    } });
    try std.testing.expect(run.outcome == .create_chat);
    try std.testing.expectEqual(@as(usize, 2), h.scripted.attempts.items.len);
    const first = h.scripted.attempts.items[0];
    const second = h.scripted.attempts.items[1];
    try std.testing.expectEqualStrings(first.body, second.body);
    try std.testing.expect(!std.mem.eql(
        u8,
        headerValue(&first, signing.header_nonce).?,
        headerValue(&second, signing.header_nonce).?,
    ));
    try std.testing.expectEqual(@as(i64, 500), h.state.clock_offset_seconds);
}

test "retry-after parser and attestation secret loader validate input" {
    try std.testing.expectEqual(@as(?u32, 42), parseRetryAfterHeader(" 42 "));
    try std.testing.expectEqual(@as(?u32, 0), parseRetryAfterHeader("0"));
    try std.testing.expect(parseRetryAfterHeader("") == null);
    try std.testing.expect(parseRetryAfterHeader("abc") == null);
    try std.testing.expect(parseRetryAfterHeader("-1") == null);
    try std.testing.expect(parseRetryAfterHeader(null) == null);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "  s3cr3t\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/secret", .{tmp.sub_path});
    const secret = try loadAttestationSecret(io, std.testing.allocator, path);
    defer std.testing.allocator.free(secret);
    try std.testing.expectEqualStrings("s3cr3t", secret);

    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = " \n\t " });
    const empty_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/empty", .{tmp.sub_path});
    try std.testing.expectError(error.InvalidSecretFile, loadAttestationSecret(io, std.testing.allocator, empty_path));

    var huge: [max_attestation_secret_bytes + 10]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "huge", .data = &huge });
    const huge_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/huge", .{tmp.sub_path});
    try std.testing.expectError(error.SecretTooLarge, loadAttestationSecret(io, std.testing.allocator, huge_path));
}

const WorkerProbe = struct {
    result: ?*Result = null,
};

fn workerProbeCompletion(context: ?*anyopaque, result: *Result) void {
    const probe: *WorkerProbe = @ptrCast(@alignCast(context.?));
    probe.result = result;
}

fn drainMainContextUntil(probe: *WorkerProbe, timeout_ms: i64) !*Result {
    const deadline = glib.getRealTime() + timeout_ms * 1000;
    while (probe.result == null) {
        if (glib.getRealTime() >= deadline) return error.TestUnexpectedResult;
        if (glib.MainContext.pending(null) != 0) {
            _ = glib.MainContext.iteration(null, 0);
        } else {
            glib.usleep(1000);
        }
    }
    return probe.result.?;
}

test "worker rejects submissions before start and after stop" {
    var worker = try Worker.init(.{
        .api_base = "http://127.0.0.1:1",
        .allow_insecure_http = true,
        .credentials = try testCredentials(null),
    });
    defer worker.deinit();
    const completion: Completion = .{ .function = workerProbeCompletion };
    try std.testing.expectError(error.Stopped, worker.submit(.healthz, .interactive, completion));
    try worker.start();
    worker.stop();
    try std.testing.expectError(error.Stopped, worker.submit(.healthz, .interactive, completion));
}

test "worker delivers results on the main loop and restarts cleanly" {
    var worker = try Worker.init(.{
        .api_base = "http://127.0.0.1:1",
        .allow_insecure_http = true,
        .credentials = try testCredentials(null),
        .timeouts = .{ .connect_ms = 1000, .total_ms = 3000 },
    });
    defer worker.deinit();

    var probe = WorkerProbe{};
    try worker.start();
    try worker.submit(.healthz, .interactive, .{ .context = &probe, .function = workerProbeCompletion });
    const first = try drainMainContextUntil(&probe, 5000);
    try std.testing.expect(first.outcome == .failure);
    try std.testing.expectEqualStrings("NETWORK", first.outcome.failure.error_info.code);
    try std.testing.expectEqual(FailureKind.transport, first.outcome.failure.kind);
    first.deinit();

    worker.stop();
    probe.result = null;
    try worker.start();
    try worker.submit(.healthz, .background, .{ .context = &probe, .function = workerProbeCompletion });
    const second = try drainMainContextUntil(&probe, 5000);
    try std.testing.expect(second.outcome == .failure);
    second.deinit();
    worker.stop();
}
