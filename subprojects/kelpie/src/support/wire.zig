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
