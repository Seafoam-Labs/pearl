//! Shared wire-contract foundation for the daemon, CLI and GTK-free app model.
//! Pure Zig: no GLib, GTK, libcurl or SQLite imports are allowed here.
const std = @import("std");

pub const contract_version: u32 = 1;

pub const Limits = struct {
    max_open_chats: u32 = 3,
    max_subject_chars: u32 = 100,
    max_message_chars: u32 = 4000,
    max_attachment_bytes: u64 = 10 * 1024 * 1024,
    attachments_per_message: u32 = 4,
    msg_rate_per_hour: u32 = 60,
    attach_rate_per_hour: u32 = 20,
    wss_connections_per_device: u32 = 3,
};

pub const default_limits: Limits = .{};

pub const ChatStatus = enum {
    open,
    closed,

    pub fn text(self: ChatStatus) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?ChatStatus {
        return std.meta.stringToEnum(ChatStatus, raw);
    }
};

pub const Direction = enum {
    user,
    staff,

    pub fn text(self: Direction) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?Direction {
        return std.meta.stringToEnum(Direction, raw);
    }
};

pub const MessageState = enum {
    sent,
    pending,
    failed,

    pub fn text(self: MessageState) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?MessageState {
        return std.meta.stringToEnum(MessageState, raw);
    }
};

pub const ConnectionState = enum {
    unregistered,
    registered,
    connecting,
    online,
    offline,
    revoked,
    conflict,

    pub fn text(self: ConnectionState) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?ConnectionState {
        return std.meta.stringToEnum(ConnectionState, raw);
    }
};

/// Server message attachment metadata; slices borrow from the API response
/// or a store result arena. Presigned URLs are short-lived bearer capabilities
/// and are stripped before SQLite persistence.
pub const Attachment = struct {
    id: []const u8,
    name: []const u8,
    size_bytes: u64,
    content_type: []const u8,
    url: []const u8 = "",
};

pub const ErrorInfo = struct {
    code: []const u8,
    message: []const u8,
    retry_after: ?u32 = null,
    server_time: ?i64 = null,
};

pub const PushEvent = union(enum) {
    message_new: struct {
        chat_id: []const u8,
        message: Message,
    },
    chat_closed: struct {
        chat_id: []const u8,
    },
    ignored: struct {
        event_type: []const u8,
    },
};

pub const max_push_type_len: usize = 64;

/// Server chat shape, with ISO-8601 timestamps kept verbatim so
/// lexicographic comparison matches chronological order.
pub const Chat = struct {
    chat_id: []const u8,
    subject: []const u8,
    status: ChatStatus,
    short_code: []const u8,
    created_at: []const u8,
    last_activity: []const u8,
    expires_at: []const u8,
};

/// Confirmed or synthesized outbox message. Pending/failed outbox rows use an
/// empty `id` and are keyed by `client_msg_id`.
pub const Message = struct {
    id: []const u8,
    chat_id: []const u8,
    direction: Direction,
    author: []const u8,
    body: []const u8,
    attachments: []const Attachment = &.{},
    created_at: []const u8,
    client_msg_id: ?[]const u8 = null,
    state: MessageState = .sent,
    @"error": ?ErrorInfo = null,
};

// --------------------------------------------------------------- validators

pub const max_error_code_len: usize = 64;
pub const max_error_message_len: usize = 512;
pub const max_subject_chars: usize = 100;
pub const max_message_chars: usize = 4000;
pub const max_attachments_per_message: usize = 4;
pub const max_author_len: usize = 512;
pub const max_attachment_id_len: usize = 128;
pub const max_attachment_name_len: usize = 256;
pub const max_content_type_len: usize = 128;
pub const max_url_len: usize = 8192;
pub const max_short_code_len: usize = 32;
/// Chat ids are `dvr_` + 26 base32 characters; fixed-width by contract.
pub const chat_id_len: usize = 30;
pub const max_chat_list: usize = 100;
pub const max_messages_per_page: usize = 100;
pub const max_system_info_chars: usize = 200;
pub const min_client_msg_id_len: usize = 8;
pub const max_client_msg_id_len: usize = 64;
pub const max_json_value_len: usize = 64 * 1024;

pub const allowed_content_types = [_][]const u8{
    "text/plain",
    "text/x-log",
    "text/csv",
    "application/json",
    "application/pdf",
    "application/zip",
    "application/gzip",
    "application/x-tar",
    "application/x-gzip",
    "image/png",
    "image/jpeg",
    "image/webp",
};

pub fn codepointCount(text: []const u8) ?usize {
    return std.unicode.utf8CountCodepoints(text) catch null;
}

pub fn validChatId(text: []const u8) bool {
    if (text.len != chat_id_len or !std.mem.startsWith(u8, text, "dvr_")) return false;
    for (text[4..]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '2' and c <= '7'))) return false;
    }
    return true;
}

pub fn validAttachmentId(text: []const u8) bool {
    if (text.len != 36 or !std.mem.startsWith(u8, text, "att_")) return false;
    for (text[4..]) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub fn validClientMsgId(text: []const u8) bool {
    if (text.len < min_client_msg_id_len or text.len > max_client_msg_id_len) return false;
    for (text) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-')) return false;
    }
    return true;
}

pub fn validContentType(text: []const u8) bool {
    for (allowed_content_types) |allowed| {
        if (std.mem.eql(u8, text, allowed)) return true;
    }
    return false;
}

pub fn validIsoTimestamp(text: []const u8) bool {
    if (text.len < 20) return false;
    if (text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':')
        return false;
    if (text.len == 20) {
        if (text[19] != 'Z') return false;
    } else {
        // Lazy-synced Fluxer messages carry fractional seconds; accept 1-9
        // digits before the trailing Z (the regular server shape has none).
        if (text.len < 22 or text.len > 30 or text[19] != '.' or text[text.len - 1] != 'Z') return false;
        for (text[20 .. text.len - 1]) |digit| {
            if (!std.ascii.isDigit(digit)) return false;
        }
    }
    for ([_]usize{ 0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18 }) |index| {
        if (!std.ascii.isDigit(text[index])) return false;
    }
    const month = (text[5] - '0') * 10 + (text[6] - '0');
    const day = (text[8] - '0') * 10 + (text[9] - '0');
    const hour = (text[11] - '0') * 10 + (text[12] - '0');
    const minute = (text[14] - '0') * 10 + (text[15] - '0');
    const second = (text[17] - '0') * 10 + (text[18] - '0');
    return month >= 1 and month <= 12 and
        day >= 1 and day <= 31 and
        hour <= 23 and minute <= 59 and second <= 59;
}

pub fn validMessageId(text: []const u8) bool {
    if (text.len == 0 or text.len > 20) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    _ = std.fmt.parseInt(i64, text, 10) catch return false;
    return true;
}

pub fn validHttpUrl(text: []const u8) bool {
    if (text.len == 0 or text.len > max_url_len) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return false;
    }
    const uri = std.Uri.parse(text) catch return false;
    if (!(std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "http"))) return false;
    if (uri.host == null or uri.user != null or uri.password != null) return false;
    return true;
}

pub fn validSubject(text: []const u8) bool {
    const count = codepointCount(text) orelse return false;
    return count >= 1 and count <= max_subject_chars;
}

pub fn validMessageBody(text: []const u8) bool {
    const count = codepointCount(text) orelse return false;
    return count <= max_message_chars;
}

pub fn validSystemInfoValue(text: []const u8) bool {
    const count = codepointCount(text) orelse return false;
    return count <= max_system_info_chars;
}

pub fn validDeviceId(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

// -------------------------------------------------------------- serializers

pub const SystemInfo = struct {
    os_version: ?[]const u8 = null,
    kernel: ?[]const u8 = null,
    app_version: ?[]const u8 = null,

    pub fn isEmpty(self: SystemInfo) bool {
        return self.os_version == null and self.kernel == null and self.app_version == null;
    }
};

const minified_json_options: std.json.Stringify.Options = .{
    .whitespace = .minified,
    .emit_null_optional_fields = false,
};

pub fn serializeRegisterBody(
    allocator: std.mem.Allocator,
    machine_id: []const u8,
    public_key_b64: []const u8,
    app_version: []const u8,
    timestamp: i64,
    attestation: ?[]const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, struct {
        machine_id: []const u8,
        public_key: []const u8,
        app_version: []const u8,
        timestamp: i64,
        attestation: ?[]const u8 = null,
    }{
        .machine_id = machine_id,
        .public_key = public_key_b64,
        .app_version = app_version,
        .timestamp = timestamp,
        .attestation = attestation,
    }, minified_json_options);
}

pub fn serializeCreateChatBody(
    allocator: std.mem.Allocator,
    subject: []const u8,
    message: []const u8,
    client_msg_id: ?[]const u8,
    system_info: ?SystemInfo,
) ![]u8 {
    const info: ?SystemInfo = if (system_info) |value| if (value.isEmpty()) null else value else null;
    return std.json.Stringify.valueAlloc(allocator, struct {
        subject: []const u8,
        message: []const u8,
        client_msg_id: ?[]const u8 = null,
        system_info: ?SystemInfo = null,
    }{
        .subject = subject,
        .message = message,
        .client_msg_id = client_msg_id,
        .system_info = info,
    }, minified_json_options);
}

pub fn serializeSendMessageBody(
    allocator: std.mem.Allocator,
    body: []const u8,
    client_msg_id: []const u8,
    attachment_ids: []const []const u8,
) ![]u8 {
    const ids: ?[]const []const u8 = if (attachment_ids.len == 0) null else attachment_ids;
    return std.json.Stringify.valueAlloc(allocator, struct {
        body: []const u8,
        client_msg_id: []const u8,
        attachment_ids: ?[]const []const u8 = null,
    }{
        .body = body,
        .client_msg_id = client_msg_id,
        .attachment_ids = ids,
    }, minified_json_options);
}

pub fn serializeCreateAttachmentBody(
    allocator: std.mem.Allocator,
    filename: []const u8,
    size_bytes: u64,
    content_type: []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, struct {
        filename: []const u8,
        size_bytes: u64,
        content_type: []const u8,
    }{
        .filename = filename,
        .size_bytes = size_bytes,
        .content_type = content_type,
    }, minified_json_options);
}

// ---------------------------------------------------------------- responses

pub const ParseError = error{ OutOfMemory, InvalidResponse };

fn parseJsonLeaky(
    comptime T: type,
    allocator: std.mem.Allocator,
    body: []const u8,
    max_value_len: usize,
) ParseError!T {
    if (body.len == 0) return error.InvalidResponse;
    return std.json.parseFromSliceLeaky(T, allocator, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
        .max_value_len = max_value_len,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
}

pub const HealthStatus = struct { ok: bool };

pub const RegisterResponse = struct {
    device_id: []const u8,
    registered_at: []const u8,
    created: bool = false,
};

pub const ChatListResponse = struct { chats: []const Chat };

pub const CreateChatResponse = struct {
    chat: Chat,
    message: Message,
    deduplicated: bool = false,
};

pub const GetMessagesResponse = struct {
    chat_id: []const u8,
    messages: []const Message,
    has_more: bool,
};

pub const SendMessageResponse = struct {
    message: Message,
    deduplicated: bool = false,
};

pub const CloseChatResponse = struct { chat: Chat };

pub const AttachmentCreatedResponse = struct {
    attachment_id: []const u8,
    upload_url: []const u8,
    expires_at: []const u8,
    content_type: []const u8,
};

pub const AttachmentUrlResponse = struct {
    url: []const u8,
    expires_at: []const u8,
};

// --------------------------------------------------------------- D-Bus model

pub const OutboxStatus = struct {
    pending: u32 = 0,
    failed: u32 = 0,
};

pub const SyncStatus = struct {
    catching_up: bool = false,
    last_sync_at: ?i64 = null,
};

pub const Status = struct {
    version: u32 = 1,
    state: ConnectionState,
    device_id: []const u8,
    registered_at: []const u8,
    app_version: []const u8,
    last_error: ?ErrorInfo = null,
    outbox: OutboxStatus,
    limits: Limits = .{},
    server_offset_seconds: i64 = 0,
    sync: SyncStatus,
    storage_bytes: u64 = 0,
    api_base: []const u8,
    ws_url: []const u8,
    open_chats: u32 = 0,
};

pub const EmptyResult = struct {};

pub const OpenChatResult = struct {
    chat: Chat,
    message: Message,
};

pub const MessagesResult = struct {
    messages: []const Message,
};

pub const SyncChatResult = struct {
    chat: Chat,
    new_messages: u32,
};

pub const SendMessageResult = struct {
    message: Message,
};

pub const CloseChatResult = struct {
    chat: Chat,
};

pub fn DbusReply(comptime T: type) type {
    return union(enum) {
        ok: T,
        failure: ErrorInfo,
    };
}

const dbus_json_options: std.json.Stringify.Options = .{
    .whitespace = .minified,
    .emit_null_optional_fields = false,
};

pub fn serializeDbusOk(allocator: std.mem.Allocator, result: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, struct {
        ok: bool = true,
        result: @TypeOf(result),
    }{ .result = result }, dbus_json_options);
}

pub fn serializeDbusError(allocator: std.mem.Allocator, info: ErrorInfo) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, struct {
        ok: bool = false,
        @"error": ErrorInfo,
    }{ .@"error" = info }, dbus_json_options);
}

pub fn serializeMessageJson(allocator: std.mem.Allocator, message: *const Message) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, message.*, dbus_json_options);
}

fn validErrorEnvelopeInfo(info: ErrorInfo) bool {
    if (info.code.len == 0 or info.code.len > max_error_code_len) return false;
    for (info.code) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    }
    if (info.message.len > max_error_message_len) return false;
    return std.unicode.utf8ValidateSlice(info.message);
}

/// Parse the daemon's single-string JSON envelope into a typed result or a
/// structured error. Unknown result fields are ignored for forward compatibility.
pub fn parseDbusReply(comptime T: type, allocator: std.mem.Allocator, text: []const u8) ParseError!DbusReply(T) {
    const Raw = struct {
        ok: bool,
        result: ?T = null,
        @"error": ?ErrorInfo = null,
    };
    const raw = try parseJsonLeaky(Raw, allocator, text, max_json_value_len);
    if (raw.ok) {
        const value = raw.result orelse return error.InvalidResponse;
        return .{ .ok = value };
    }
    const info = raw.@"error" orelse return error.InvalidResponse;
    if (!validErrorEnvelopeInfo(info)) return error.InvalidResponse;
    return .{ .failure = info };
}

const RawAttachment = struct {
    id: []const u8,
    name: []const u8,
    size_bytes: u64,
    content_type: []const u8 = "",
    url: []const u8 = "",
};

const RawMessage = struct {
    id: []const u8,
    chat_id: []const u8,
    direction: []const u8,
    author: []const u8,
    body: []const u8,
    attachments: []const RawAttachment,
    created_at: []const u8,
    client_msg_id: ?[]const u8 = null,
};

const RawChat = struct {
    chat_id: []const u8,
    subject: []const u8,
    status: []const u8,
    short_code: []const u8,
    created_at: []const u8,
    last_activity: []const u8,
    expires_at: []const u8,
};

fn parseRawAttachment(raw: RawAttachment) ParseError!Attachment {
    if (raw.id.len == 0 or raw.id.len > max_attachment_id_len) return error.InvalidResponse;
    if (!std.unicode.utf8ValidateSlice(raw.id)) return error.InvalidResponse;
    for (raw.id) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidResponse;
    }
    const name_count = codepointCount(raw.name) orelse return error.InvalidResponse;
    if (name_count == 0 or name_count > max_attachment_name_len) return error.InvalidResponse;
    if (raw.content_type.len > max_content_type_len or !std.unicode.utf8ValidateSlice(raw.content_type))
        return error.InvalidResponse;
    for (raw.content_type) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidResponse;
    }
    if (raw.url.len != 0 and !validHttpUrl(raw.url)) return error.InvalidResponse;
    return .{
        .id = raw.id,
        .name = raw.name,
        .size_bytes = raw.size_bytes,
        .content_type = raw.content_type,
        .url = raw.url,
    };
}

fn parseRawMessage(allocator: std.mem.Allocator, raw: RawMessage) ParseError!Message {
    if (!validMessageId(raw.id)) return error.InvalidResponse;
    if (!validChatId(raw.chat_id)) return error.InvalidResponse;
    const direction = Direction.parse(raw.direction) orelse return error.InvalidResponse;
    if (raw.author.len == 0 or raw.author.len > max_author_len or !std.unicode.utf8ValidateSlice(raw.author))
        return error.InvalidResponse;
    if (raw.body.len > max_message_chars * 4 or !validMessageBody(raw.body)) return error.InvalidResponse;
    if (!validIsoTimestamp(raw.created_at)) return error.InvalidResponse;
    if (raw.attachments.len > max_attachments_per_message) return error.InvalidResponse;

    var attachments: []const Attachment = &.{};
    if (raw.attachments.len != 0) {
        const out = try allocator.alloc(Attachment, raw.attachments.len);
        for (raw.attachments, 0..) |item, index| {
            out[index] = try parseRawAttachment(item);
        }
        attachments = out;
    }

    var client_msg_id: ?[]const u8 = null;
    if (raw.client_msg_id) |id| {
        if (id.len != 0) {
            if (!validClientMsgId(id)) return error.InvalidResponse;
            client_msg_id = id;
        }
    }

    return .{
        .id = raw.id,
        .chat_id = raw.chat_id,
        .direction = direction,
        .author = raw.author,
        .body = raw.body,
        .attachments = attachments,
        .created_at = raw.created_at,
        .client_msg_id = client_msg_id,
        .state = .sent,
    };
}

fn parseRawChat(raw: RawChat) ParseError!Chat {
    if (!validChatId(raw.chat_id)) return error.InvalidResponse;
    if (!validSubject(raw.subject)) return error.InvalidResponse;
    const status = ChatStatus.parse(raw.status) orelse return error.InvalidResponse;
    if (raw.short_code.len > max_short_code_len or !std.unicode.utf8ValidateSlice(raw.short_code))
        return error.InvalidResponse;
    for (raw.short_code) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidResponse;
    }
    if (!validIsoTimestamp(raw.created_at) or
        !validIsoTimestamp(raw.last_activity) or
        !validIsoTimestamp(raw.expires_at)) return error.InvalidResponse;
    return .{
        .chat_id = raw.chat_id,
        .subject = raw.subject,
        .status = status,
        .short_code = raw.short_code,
        .created_at = raw.created_at,
        .last_activity = raw.last_activity,
        .expires_at = raw.expires_at,
    };
}

pub fn parsePushEvent(allocator: std.mem.Allocator, body: []const u8) ParseError!PushEvent {
    const raw = try parseJsonLeaky(struct {
        type: []const u8,
        chat_id: ?[]const u8 = null,
        message: ?RawMessage = null,
    }, allocator, body, max_json_value_len);
    if (raw.type.len == 0 or raw.type.len > max_push_type_len or !std.unicode.utf8ValidateSlice(raw.type))
        return error.InvalidResponse;
    for (raw.type) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidResponse;
    }
    if (std.mem.eql(u8, raw.type, "message.new")) {
        const chat_id = raw.chat_id orelse return error.InvalidResponse;
        if (!validChatId(chat_id)) return error.InvalidResponse;
        const raw_message = raw.message orelse return error.InvalidResponse;
        const message = try parseRawMessage(allocator, raw_message);
        if (!std.mem.eql(u8, message.chat_id, chat_id)) return error.InvalidResponse;
        return .{ .message_new = .{ .chat_id = chat_id, .message = message } };
    }
    if (std.mem.eql(u8, raw.type, "chat.closed")) {
        const chat_id = raw.chat_id orelse return error.InvalidResponse;
        if (!validChatId(chat_id)) return error.InvalidResponse;
        return .{ .chat_closed = .{ .chat_id = chat_id } };
    }
    return .{ .ignored = .{ .event_type = raw.type } };
}

/// Parse a daemon-serialized `Message` (including the local `state` and
/// optional `error` fields) as sent by the `MessageReceived` signal or
/// embedded in cache replies.
pub fn parseMessageJson(allocator: std.mem.Allocator, body: []const u8) ParseError!Message {
    const RawError = struct {
        code: []const u8,
        message: []const u8 = "",
        retry_after: ?u32 = null,
        server_time: ?i64 = null,
    };
    const raw = try parseJsonLeaky(struct {
        id: []const u8,
        chat_id: []const u8,
        direction: []const u8,
        author: []const u8,
        body: []const u8,
        attachments: []const RawAttachment,
        created_at: []const u8,
        client_msg_id: ?[]const u8 = null,
        state: ?[]const u8 = null,
        @"error": ?RawError = null,
    }, allocator, body, max_json_value_len);
    const pending_row = raw.id.len == 0;
    var message = try parseRawMessage(allocator, .{
        .id = if (pending_row) "0" else raw.id,
        .chat_id = raw.chat_id,
        .direction = raw.direction,
        .author = raw.author,
        .body = raw.body,
        .attachments = raw.attachments,
        .created_at = raw.created_at,
        .client_msg_id = raw.client_msg_id,
    });
    if (pending_row) message.id = "";
    if (raw.state) |state_text| {
        if (state_text.len != 0) message.state = MessageState.parse(state_text) orelse return error.InvalidResponse;
    }
    if (raw.@"error") |err_raw| {
        if (!validErrorCode(err_raw.code)) return error.InvalidResponse;
        if (err_raw.message.len > max_error_message_len or !std.unicode.utf8ValidateSlice(err_raw.message))
            return error.InvalidResponse;
        message.@"error" = .{
            .code = err_raw.code,
            .message = err_raw.message,
            .retry_after = err_raw.retry_after,
            .server_time = err_raw.server_time,
        };
    }
    return message;
}

pub fn parseHealthzResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!HealthStatus {
    const raw = try parseJsonLeaky(struct { ok: bool }, allocator, body, max_json_value_len);
    return .{ .ok = raw.ok };
}

pub fn parseRegisterResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!RegisterResponse {
    const raw = try parseJsonLeaky(struct {
        device_id: []const u8,
        registered_at: []const u8,
        created: bool = false,
    }, allocator, body, max_json_value_len);
    if (!validDeviceId(raw.device_id)) return error.InvalidResponse;
    if (!validIsoTimestamp(raw.registered_at)) return error.InvalidResponse;
    return .{
        .device_id = raw.device_id,
        .registered_at = raw.registered_at,
        .created = raw.created,
    };
}

pub fn parseChatListResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!ChatListResponse {
    const raw = try parseJsonLeaky(struct { chats: []const RawChat }, allocator, body, max_json_value_len);
    if (raw.chats.len > max_chat_list) return error.InvalidResponse;
    const chats = try allocator.alloc(Chat, raw.chats.len);
    for (raw.chats, 0..) |item, index| chats[index] = try parseRawChat(item);
    return .{ .chats = chats };
}

pub fn parseCreateChatResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!CreateChatResponse {
    const raw = try parseJsonLeaky(struct {
        chat: RawChat,
        message: RawMessage,
        deduplicated: bool = false,
    }, allocator, body, max_json_value_len);
    const chat = try parseRawChat(raw.chat);
    const message = try parseRawMessage(allocator, raw.message);
    if (!std.mem.eql(u8, chat.chat_id, message.chat_id)) return error.InvalidResponse;
    return .{ .chat = chat, .message = message, .deduplicated = raw.deduplicated };
}

pub fn parseGetMessagesResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!GetMessagesResponse {
    const raw = try parseJsonLeaky(struct {
        chat_id: []const u8,
        messages: []const RawMessage,
        has_more: bool,
    }, allocator, body, max_json_value_len);
    if (!validChatId(raw.chat_id)) return error.InvalidResponse;
    if (raw.messages.len > max_messages_per_page) return error.InvalidResponse;
    const messages = try allocator.alloc(Message, raw.messages.len);
    for (raw.messages, 0..) |item, index| {
        messages[index] = try parseRawMessage(allocator, item);
        if (!std.mem.eql(u8, messages[index].chat_id, raw.chat_id)) return error.InvalidResponse;
    }
    return .{
        .chat_id = raw.chat_id,
        .messages = messages,
        .has_more = raw.has_more,
    };
}

pub fn parseSendMessageResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!SendMessageResponse {
    const raw = try parseJsonLeaky(struct {
        message: RawMessage,
        deduplicated: bool = false,
    }, allocator, body, max_json_value_len);
    const message = try parseRawMessage(allocator, raw.message);
    return .{ .message = message, .deduplicated = raw.deduplicated };
}

pub fn parseCloseChatResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!CloseChatResponse {
    const raw = try parseJsonLeaky(struct { chat: RawChat }, allocator, body, max_json_value_len);
    return .{ .chat = try parseRawChat(raw.chat) };
}

pub fn parseCreateAttachmentResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!AttachmentCreatedResponse {
    const raw = try parseJsonLeaky(struct {
        attachment_id: []const u8,
        upload_url: []const u8,
        expires_at: []const u8,
        content_type: []const u8,
    }, allocator, body, max_json_value_len);
    if (!validAttachmentId(raw.attachment_id)) return error.InvalidResponse;
    if (!validHttpUrl(raw.upload_url)) return error.InvalidResponse;
    if (!validIsoTimestamp(raw.expires_at)) return error.InvalidResponse;
    if (!validContentType(raw.content_type)) return error.InvalidResponse;
    return .{
        .attachment_id = raw.attachment_id,
        .upload_url = raw.upload_url,
        .expires_at = raw.expires_at,
        .content_type = raw.content_type,
    };
}

pub fn parseAttachmentUrlResponse(allocator: std.mem.Allocator, body: []const u8) ParseError!AttachmentUrlResponse {
    const raw = try parseJsonLeaky(struct {
        url: []const u8,
        expires_at: []const u8,
    }, allocator, body, max_json_value_len);
    if (!validHttpUrl(raw.url)) return error.InvalidResponse;
    if (!validIsoTimestamp(raw.expires_at)) return error.InvalidResponse;
    return .{ .url = raw.url, .expires_at = raw.expires_at };
}

fn validErrorCode(code: []const u8) bool {
    if (code.len == 0 or code.len > max_error_code_len) return false;
    for (code) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    }
    return true;
}

fn boundMessage(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (text.len <= max_error_message_len) return try allocator.dupe(u8, text);
    var end = max_error_message_len;
    while (end > 0 and (text[end] & 0b1100_0000) == 0b1000_0000) end -= 1;
    if (end == 0) return "";
    return try allocator.dupe(u8, text[0..end]);
}

/// Parse the nested `{"error": {...}}` envelope. Returns null for non-envelope
/// or malformed bodies (gateway plain 404s, HTML error pages) so the caller can
/// apply status-level fallbacks. `retry_after`/`server_time` live inside the
/// error object per the deployed backend.
pub fn parseErrorEnvelope(allocator: std.mem.Allocator, body: []const u8) error{OutOfMemory}!?ErrorInfo {
    const raw = parseJsonLeaky(struct {
        @"error": ?struct {
            code: ?[]const u8 = null,
            message: ?[]const u8 = null,
            retry_after: ?i64 = null,
            server_time: ?i64 = null,
        } = null,
    }, allocator, body, max_json_value_len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidResponse => return null,
    };
    const envelope = raw.@"error" orelse return null;
    const code = envelope.code orelse return null;
    if (!validErrorCode(code)) return null;
    const message_raw = envelope.message orelse "";
    var info = ErrorInfo{
        .code = try allocator.dupe(u8, code),
        .message = try boundMessage(allocator, message_raw),
    };
    if (envelope.retry_after) |value| {
        if (value >= 0 and value <= std.math.maxInt(u32)) info.retry_after = @intCast(value);
    }
    if (envelope.server_time) |value| info.server_time = value;
    return info;
}

test "wire enums parse their contract strings" {
    try std.testing.expectEqual(ChatStatus.open, ChatStatus.parse("open").?);
    try std.testing.expectEqual(ChatStatus.closed, ChatStatus.parse("closed").?);
    try std.testing.expect(ChatStatus.parse("pending") == null);
    try std.testing.expectEqual(Direction.staff, Direction.parse("staff").?);
    try std.testing.expect(Direction.parse("unknown") == null);
    try std.testing.expectEqual(MessageState.sent, MessageState.parse("sent").?);
    try std.testing.expectEqualStrings("failed", MessageState.failed.text());
    try std.testing.expect(MessageState.parse("queued") == null);
}

test "quota defaults match the support contract" {
    try std.testing.expectEqual(@as(u32, 1), contract_version);
    try std.testing.expectEqual(@as(u32, 3), default_limits.max_open_chats);
    try std.testing.expectEqual(@as(u32, 100), default_limits.max_subject_chars);
    try std.testing.expectEqual(@as(u32, 4000), default_limits.max_message_chars);
    try std.testing.expectEqual(@as(u64, 10485760), default_limits.max_attachment_bytes);
    try std.testing.expectEqual(@as(u32, 4), default_limits.attachments_per_message);
    try std.testing.expectEqual(@as(u32, 60), default_limits.msg_rate_per_hour);
    try std.testing.expectEqual(@as(u32, 20), default_limits.attach_rate_per_hour);
    try std.testing.expectEqual(@as(u32, 3), default_limits.wss_connections_per_device);
}

test "chat, attachment, client id and timestamp validators match the contract" {
    try std.testing.expect(validChatId("dvr_abcdefghijklmnopqrstuvwxyz"));
    try std.testing.expect(validChatId("dvr_22222222222222222222222222"));
    try std.testing.expect(!validChatId("dvr_ABCDEFGHIJKLMNOPQRSTUVWXYZ"));
    try std.testing.expect(!validChatId("dvr_11111111111111111111111111"));
    try std.testing.expect(!validChatId("dvr_short"));
    try std.testing.expect(validAttachmentId("att_0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!validAttachmentId("att_0123456789ABCDEF0123456789abcdef"));
    try std.testing.expect(!validAttachmentId("att_short"));
    try std.testing.expect(validClientMsgId("1234-abcd"));
    try std.testing.expect(validClientMsgId("3f6b1c2e-1111-4222-8333-444455556666"));
    try std.testing.expect(!validClientMsgId("short"));
    try std.testing.expect(!validClientMsgId("bad_underscore"));
    try std.testing.expect(validContentType("text/plain"));
    try std.testing.expect(validContentType("image/webp"));
    try std.testing.expect(!validContentType("image/gif"));
    try std.testing.expect(validIsoTimestamp("2026-11-19T15:04:05Z"));
    try std.testing.expect(validIsoTimestamp("2026-12-18T18:30:18.781Z"));
    try std.testing.expect(validIsoTimestamp("2026-12-18T18:30:18.1Z"));
    try std.testing.expect(validIsoTimestamp("2026-12-18T18:30:18.123456789Z"));
    try std.testing.expect(!validIsoTimestamp("2026-12-18T18:30:18.Z"));
    try std.testing.expect(!validIsoTimestamp("2026-12-18T18:30:18.1234567890Z"));
    try std.testing.expect(!validIsoTimestamp("2026-12-18T18:30:18.78"));
    try std.testing.expect(!validIsoTimestamp("2026-13-19T15:04:05Z"));
    try std.testing.expect(!validIsoTimestamp("2026-11-19 15:04:05Z"));
    try std.testing.expect(validMessageId("1700000000000000001"));
    try std.testing.expect(!validMessageId("12x"));
    try std.testing.expect(!validMessageId(""));
    try std.testing.expect(validHttpUrl("https://example.test/path?x=1"));
    try std.testing.expect(!validHttpUrl("ftp://example.test"));
    try std.testing.expect(!validHttpUrl("https://user:pass@example.test"));
    try std.testing.expectEqual(@as(?usize, 4), codepointCount("caf\xc3\xa9"));
    try std.testing.expect(validSubject("hello"));
    try std.testing.expect(!validSubject(""));
    try std.testing.expect(validMessageBody(""));
    const too_long: [4001]u8 = @splat('x');
    try std.testing.expect(!validMessageBody(&too_long));
}

test "request serializers produce compact JSON and omit absent optional fields" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings(
        "{\"machine_id\":\"m\",\"public_key\":\"pk\",\"app_version\":\"1.0\",\"timestamp\":1763500000}",
        try serializeRegisterBody(a, "m", "pk", "1.0", 1763500000, null),
    );
    try std.testing.expectEqualStrings(
        "{\"machine_id\":\"m\",\"public_key\":\"pk\",\"app_version\":\"1.0\",\"timestamp\":1763500000,\"attestation\":\"att\"}",
        try serializeRegisterBody(a, "m", "pk", "1.0", 1763500000, "att"),
    );
    try std.testing.expectEqualStrings(
        "{\"subject\":\"s\",\"message\":\"m\",\"client_msg_id\":\"abcd1234\"}",
        try serializeCreateChatBody(a, "s", "m", "abcd1234", null),
    );
    try std.testing.expectEqualStrings(
        "{\"subject\":\"s\",\"message\":\"m\",\"client_msg_id\":\"abcd1234\",\"system_info\":{\"os_version\":\"Devario OS 1.4.2\",\"kernel\":\"6.12\"}}",
        try serializeCreateChatBody(a, "s", "m", "abcd1234", .{ .os_version = "Devario OS 1.4.2", .kernel = "6.12" }),
    );
    try std.testing.expectEqualStrings(
        "{\"body\":\"hi\",\"client_msg_id\":\"abcd1234\"}",
        try serializeSendMessageBody(a, "hi", "abcd1234", &.{}),
    );
    try std.testing.expectEqualStrings(
        "{\"body\":\"\",\"client_msg_id\":\"abcd1234\",\"attachment_ids\":[\"att_0123456789abcdef0123456789abcdef\"]}",
        try serializeSendMessageBody(a, "", "abcd1234", &.{"att_0123456789abcdef0123456789abcdef"}),
    );
    try std.testing.expectEqualStrings(
        "{\"filename\":\"crash.log\",\"size_bytes\":123,\"content_type\":\"text/plain\"}",
        try serializeCreateAttachmentBody(a, "crash.log", 123, "text/plain"),
    );
}

test "response parsers accept contract shapes and ignore unknown fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch: [4096]u8 = undefined;

    const health = try parseHealthzResponse(a, "{\"ok\":true,\"extra\":1}");
    try std.testing.expect(health.ok);

    const device_hex: [64]u8 = @splat('a');
    const reg_body = try std.fmt.bufPrint(
        &scratch,
        "{{\"device_id\":\"{s}\",\"registered_at\":\"2026-11-19T15:04:05Z\",\"created\":true,\"future\":42}}",
        .{device_hex[0..]},
    );
    const reg = try parseRegisterResponse(a, reg_body);
    try std.testing.expect(std.mem.eql(u8, reg.device_id, &device_hex));
    try std.testing.expect(reg.created);

    const chat_json =
        "{\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"subject\":\"Help\",\"status\":\"open\"," ++
        "\"short_code\":\"A1B2C3D4\",\"created_at\":\"2026-11-19T15:04:05Z\"," ++
        "\"last_activity\":\"2026-11-19T15:05:05Z\",\"expires_at\":\"2026-12-19T15:04:05Z\"}";
    const list = try parseChatListResponse(a, "{\"chats\":[" ++ chat_json ++ "],\"extra\":true}");
    try std.testing.expectEqual(@as(usize, 1), list.chats.len);
    try std.testing.expectEqual(ChatStatus.open, list.chats[0].status);

    const message_json =
        "{\"id\":\"1700000000000000001\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\"," ++
        "\"direction\":\"staff\",\"author\":\"Support · Ada\",\"body\":\"\xc3\xa9\",\"created_at\":\"2026-11-19T15:06:05Z\"," ++
        "\"client_msg_id\":\"abcd1234\",\"attachments\":[{\"id\":\"att_0123456789abcdef0123456789abcdef\"," ++
        "\"name\":\"crash.log\",\"size_bytes\":12,\"content_type\":\"text/plain\",\"url\":\"\"}],\"future\":1}";
    const created = try parseCreateChatResponse(
        a,
        "{\"chat\":" ++ chat_json ++ ",\"message\":" ++ message_json ++ ",\"deduplicated\":true}",
    );
    try std.testing.expect(created.deduplicated);
    try std.testing.expectEqual(@as(usize, 1), created.message.attachments.len);
    try std.testing.expectEqualStrings("abcd1234", created.message.client_msg_id.?);

    const page = try parseGetMessagesResponse(
        a,
        "{\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"messages\":[" ++ message_json ++ "],\"has_more\":true}",
    );
    try std.testing.expect(page.has_more);
    try std.testing.expectEqual(@as(usize, 1), page.messages.len);
    const fractional_page = try parseGetMessagesResponse(
        a,
        "{\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"messages\":[" ++
            "{\"id\":\"1700000000000000002\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\"," ++
            "\"direction\":\"staff\",\"author\":\"Support · Ada\",\"body\":\"sync\",\"attachments\":[]," ++
            "\"created_at\":\"2026-12-18T18:30:18.781Z\"}],\"has_more\":false}",
    );
    try std.testing.expectEqualStrings("2026-12-18T18:30:18.781Z", fractional_page.messages[0].created_at);

    const sent = try parseSendMessageResponse(a, "{\"message\":" ++ message_json ++ ",\"deduplicated\":true}");
    try std.testing.expect(sent.deduplicated);
    const closed = try parseCloseChatResponse(a, "{\"chat\":" ++ chat_json ++ "}");
    try std.testing.expectEqual(ChatStatus.open, closed.chat.status);

    const att = try parseCreateAttachmentResponse(
        a,
        "{\"attachment_id\":\"att_0123456789abcdef0123456789abcdef\"," ++
            "\"upload_url\":\"https://s3.example.test/upload?X-Amz-Signature=abc\",\"expires_at\":\"2026-11-19T15:10:00Z\"," ++
            "\"content_type\":\"text/plain\"}",
    );
    try std.testing.expect(std.mem.endsWith(u8, att.upload_url, "abc"));
    const url = try parseAttachmentUrlResponse(
        a,
        "{\"url\":\"https://s3.example.test/object?X-Amz-Signature=def\",\"expires_at\":\"2026-11-19T15:10:00Z\"}",
    );
    try std.testing.expect(std.mem.endsWith(u8, url.url, "def"));
}

test "parsers reject invalid shapes and bounds strictly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.InvalidResponse, parseHealthzResponse(a, "{}"));
    try std.testing.expectError(error.InvalidResponse, parseHealthzResponse(a, "not json"));
    try std.testing.expectError(error.InvalidResponse, parseHealthzResponse(a, ""));
    try std.testing.expectError(error.InvalidResponse, parseChatListResponse(a, "{\"chats\":[{}]}"));
    try std.testing.expectError(error.InvalidResponse, parseRegisterResponse(
        a,
        "{\"device_id\":\"short\",\"registered_at\":\"2026-11-19T15:04:05Z\"}",
    ));
    try std.testing.expectError(error.InvalidResponse, parseCreateAttachmentResponse(
        a,
        "{\"attachment_id\":\"att_0123456789abcdef0123456789abcdef\"," ++
            "\"upload_url\":\"https://s3.example.test/u\",\"expires_at\":\"2026-11-19T15:10:00Z\"," ++
            "\"content_type\":\"image/gif\"}",
    ));
    var too_many: [4096]u8 = undefined;
    var pos: usize = 0;
    const prefix = "{\"chats\":[";
    @memcpy(too_many[pos..][0..prefix.len], prefix);
    pos += prefix.len;
    for (0..101) |i| {
        if (i != 0) {
            too_many[pos] = ',';
            pos += 1;
        }
        too_many[pos] = '{';
        too_many[pos + 1] = '}';
        pos += 2;
    }
    too_many[pos] = ']';
    too_many[pos + 1] = '}';
    pos += 2;
    try std.testing.expectError(error.InvalidResponse, parseChatListResponse(a, too_many[0..pos]));
}

test "connection states and push events parse the contract shapes" {
    try std.testing.expectEqual(ConnectionState.online, ConnectionState.parse("online").?);
    try std.testing.expectEqual(ConnectionState.conflict, ConnectionState.parse("conflict").?);
    try std.testing.expect(ConnectionState.parse("connected") == null);
    try std.testing.expectEqualStrings("revoked", ConnectionState.revoked.text());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const message_json =
        "{\"id\":\"1700000000000000001\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\"," ++
        "\"direction\":\"staff\",\"author\":\"Support · Ada\",\"body\":\"hello\"," ++
        "\"attachments\":[],\"created_at\":\"2026-11-19T15:06:05Z\"}";
    const pushed = try parsePushEvent(
        a,
        "{\"type\":\"message.new\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"message\":" ++ message_json ++ ",\"extra\":1}",
    );
    try std.testing.expect(pushed == .message_new);
    try std.testing.expectEqualStrings("dvr_abcdefghijklmnopqrstuvwxyz", pushed.message_new.chat_id);
    try std.testing.expectEqualStrings("hello", pushed.message_new.message.body);
    try std.testing.expectEqual(Direction.staff, pushed.message_new.message.direction);

    const closed = try parsePushEvent(
        a,
        "{\"type\":\"chat.closed\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\"}",
    );
    try std.testing.expect(closed == .chat_closed);
    try std.testing.expectEqualStrings("dvr_abcdefghijklmnopqrstuvwxyz", closed.chat_closed.chat_id);

    const future = try parsePushEvent(a, "{\"type\":\"chat.renamed\",\"chat_id\":\"x\"}");
    try std.testing.expect(future == .ignored);
    try std.testing.expectEqualStrings("chat.renamed", future.ignored.event_type);

    try std.testing.expectError(error.InvalidResponse, parsePushEvent(a, "not json"));
    try std.testing.expectError(error.InvalidResponse, parsePushEvent(a, "{}"));
    try std.testing.expectError(error.InvalidResponse, parsePushEvent(a, "{\"type\":\"message.new\"}"));
    try std.testing.expectError(error.InvalidResponse, parsePushEvent(
        a,
        "{\"type\":\"chat.closed\",\"chat_id\":\"bad\"}",
    ));
    try std.testing.expectError(error.InvalidResponse, parsePushEvent(
        a,
        "{\"type\":\"message.new\",\"chat_id\":\"dvr_bbbbbbbbbbbbbbbbbbbbbbbbbb\",\"message\":" ++ message_json ++ "}",
    ));
}

test "daemon message JSON parses state and failed error fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try parseMessageJson(
        a,
        "{\"id\":\"\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"direction\":\"user\"," ++
            "\"author\":\"You\",\"body\":\"oops\",\"attachments\":[]," ++
            "\"created_at\":\"2026-11-19T15:06:05Z\",\"client_msg_id\":\"abcd1234\"," ++
            "\"state\":\"failed\",\"error\":{\"code\":\"CHAT_CLOSED\",\"message\":\"closed\"}}",
    );
    try std.testing.expectEqual(MessageState.failed, parsed.state);
    try std.testing.expectEqualStrings("CHAT_CLOSED", parsed.@"error".?.code);
    try std.testing.expectEqualStrings("abcd1234", parsed.client_msg_id.?);

    try std.testing.expectError(error.InvalidResponse, parseMessageJson(
        a,
        "{\"id\":\"10\",\"chat_id\":\"dvr_abcdefghijklmnopqrstuvwxyz\",\"direction\":\"staff\"," ++
            "\"author\":\"Ada\",\"body\":\"hi\",\"attachments\":[]," ++
            "\"created_at\":\"2026-11-19T15:06:05Z\",\"state\":\"bogus\"}",
    ));
}

test "error envelope parses nested fields and truncates oversized messages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expect((try parseErrorEnvelope(a, "{\"message\":\"Not Found\"}")) == null);
    try std.testing.expect((try parseErrorEnvelope(a, "not json")) == null);
    try std.testing.expect((try parseErrorEnvelope(a, "{\"error\":{}}")) == null);
    try std.testing.expect((try parseErrorEnvelope(a, "{\"error\":{\"code\":\"bad code\",\"message\":\"x\"}}")) == null);

    const parsed = (try parseErrorEnvelope(
        a,
        "{\"error\":{\"code\":\"INVALID_TIMESTAMP\",\"message\":\"stale\",\"server_time\":1763500000,\"future\":1}}",
    )).?;
    try std.testing.expectEqualStrings("INVALID_TIMESTAMP", parsed.code);
    try std.testing.expectEqualStrings("stale", parsed.message);
    try std.testing.expectEqual(@as(?i64, 1763500000), parsed.server_time);
    try std.testing.expect(parsed.retry_after == null);

    const rate = (try parseErrorEnvelope(
        a,
        "{\"error\":{\"code\":\"RATE_LIMITED\",\"message\":\"slow\",\"retry_after\":300}}",
    )).?;
    try std.testing.expectEqual(@as(?u32, 300), rate.retry_after);

    var big: [700]u8 = @splat('a');
    var body: [1024]u8 = undefined;
    const encoded = try std.fmt.bufPrint(
        &body,
        "{{\"error\":{{\"code\":\"INVALID_BODY\",\"message\":\"{s}\"}}}}",
        .{big[0..]},
    );
    const truncated = (try parseErrorEnvelope(a, encoded)).?;
    try std.testing.expectEqual(@as(usize, max_error_message_len), truncated.message.len);
}
