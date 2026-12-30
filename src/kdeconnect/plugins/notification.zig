//! Notification packet mapping and hash-only loop prevention.
const std = @import("std");
const protocol = @import("../protocol.zig");
const common = @import("common.zig");

pub const reply_packet = "kdeconnect.notification.reply";
pub const action_packet = "kdeconnect.notification.action";
pub const remove_packet = "kdeconnect.notification.remove";
pub const request_packet = "kdeconnect.notification.request";

pub const Action = struct { id: []const u8, label: []const u8 };

pub const Record = struct {
    packet: protocol.Packet,
    id: []const u8,
    app_name: []const u8 = "",
    title: []const u8 = "",
    body: []const u8 = "",
    icon: ?[]const u8 = null,
    actions: []const Action = &.{},
    default_action: ?[]const u8 = null,
    replyable: bool = false,
    reply_id: ?[]const u8 = null,
    silent: bool = false,
    cancel: bool = false,
    priority: i64 = 0,

    pub fn deinit(self: *Record) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

fn parseActions(allocator: std.mem.Allocator, value: std.json.Value) ![]const Action {
    if (value != .array or value.array.items.len > 16) return error.InvalidActions;
    const result = try allocator.alloc(Action, value.array.items.len);
    for (value.array.items, 0..) |item, index| {
        if (item != .object) return error.InvalidActions;
        result[index] = .{
            .id = try common.text(try common.required(item.object, &.{ "id", "actionId" }), 256),
            .label = try common.text(try common.required(item.object, &.{ "label", "name" }), 256),
        };
    }
    return result;
}

pub fn parseRecord(allocator: std.mem.Allocator, input: []const u8) !Record {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_notification)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const id = try common.text(try common.required(body, &.{"id"}), 256);
    if (id.len == 0) return error.InvalidNotification;
    var actions: []const Action = &.{};
    if (body.get("actions")) |value| actions = try parseActions(packet.arena.allocator(), value);
    const replyable = if (common.optional(body, &.{ "replyable", "isReplyable" })) |value| try common.boolean(value) else false;
    const reply_id = try common.optionalText(body, &.{ "replyId", "reply_id" }, 256);
    if (replyable and reply_id == null) return error.MissingReplyId;
    return .{
        .packet = packet,
        .id = id,
        .app_name = try common.optionalText(body, &.{"appName"}, 256) orelse "",
        .title = try common.optionalText(body, &.{"title"}, 1024) orelse "",
        .body = try common.optionalText(body, &.{ "body", "text" }, 64 * 1024) orelse "",
        .icon = try common.optionalText(body, &.{"icon"}, 2048),
        .actions = actions,
        .default_action = try common.optionalText(body, &.{ "defaultAction", "default_action" }, 256),
        .replyable = replyable,
        .reply_id = reply_id,
        .silent = if (common.optional(body, &.{"silent"})) |value| try common.boolean(value) else false,
        .cancel = if (common.optional(body, &.{"isCancel"})) |value| try common.boolean(value) else false,
        .priority = try common.optionalInteger(body, &.{"priority"}) orelse 0,
    };
}

pub const Reply = struct {
    packet: protocol.Packet,
    id: []const u8,
    reply_id: []const u8,
    message: []const u8,
    pub fn deinit(self: *Reply) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

pub fn parseReply(allocator: std.mem.Allocator, input: []const u8) !Reply {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, reply_packet)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const message = try common.text(try common.required(body, &.{ "message", "body" }), 64 * 1024);
    return .{
        .packet = packet,
        .id = try common.text(try common.required(body, &.{"id"}), 256),
        .reply_id = try common.text(try common.required(body, &.{ "replyId", "reply_id" }), 256),
        .message = message,
    };
}

pub fn encodeReply(allocator: std.mem.Allocator, packet_id: i64, id: []const u8, reply_id: []const u8, message: []const u8) ![]u8 {
    if (id.len == 0 or id.len > 256 or reply_id.len == 0 or reply_id.len > 256 or message.len > 64 * 1024 or !std.unicode.utf8ValidateSlice(message)) return error.InvalidReply;
    return protocol.encodePacket(allocator, packet_id, reply_packet, .{ .id = id, .replyId = reply_id, .reply = message, .message = message }, null, null);
}

pub const ActionRequest = struct {
    packet: protocol.Packet,
    id: []const u8,
    action_id: []const u8,
    pub fn deinit(self: *ActionRequest) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

pub fn parseAction(allocator: std.mem.Allocator, input: []const u8) !ActionRequest {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, action_packet)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    return .{
        .packet = packet,
        .id = try common.text(try common.required(body, &.{"id"}), 256),
        .action_id = try common.text(try common.required(body, &.{ "actionId", "action_id" }), 256),
    };
}

pub fn encodeAction(allocator: std.mem.Allocator, packet_id: i64, id: []const u8, action_id: []const u8) ![]u8 {
    if (id.len == 0 or action_id.len == 0 or id.len > 256 or action_id.len > 256) return error.InvalidAction;
    return protocol.encodePacket(allocator, packet_id, action_packet, .{ .id = id, .actionId = action_id, .action = action_id }, null, null);
}

pub const Outgoing = struct {
    id: []const u8,
    app_name: []const u8,
    title: []const u8,
    body: []const u8,
    is_clearable: bool = true,
    silent: bool = false,
};

/// Encode a local Pearl notification for mirroring to a phone. `id` is a
/// bounded opaque identifier chosen by the sender, never local notification
/// contents or object paths.
pub fn encodeNotification(allocator: std.mem.Allocator, packet_id: i64, record: Outgoing) ![]u8 {
    if (record.id.len == 0 or record.id.len > 256) return error.InvalidNotification;
    if (record.app_name.len > 256 or record.title.len > 1024 or record.body.len > 64 * 1024) return error.InvalidNotification;
    if (!std.unicode.utf8ValidateSlice(record.app_name) or !std.unicode.utf8ValidateSlice(record.title) or !std.unicode.utf8ValidateSlice(record.body)) return error.InvalidNotification;
    return protocol.encodePacket(allocator, packet_id, protocol.packet_notification, .{
        .id = record.id,
        .appName = record.app_name,
        .title = record.title,
        .text = record.body,
        .isClearable = record.is_clearable,
        .silent = record.silent,
    }, null, null);
}

pub fn encodeCancel(allocator: std.mem.Allocator, packet_id: i64, id: []const u8) ![]u8 {
    if (id.len == 0 or id.len > 256) return error.InvalidNotification;
    return protocol.encodePacket(allocator, packet_id, protocol.packet_notification, .{ .id = id, .isCancel = true }, null, null);
}

pub fn encodeRemove(allocator: std.mem.Allocator, packet_id: i64, id: []const u8) ![]u8 {
    if (id.len == 0 or id.len > 256) return error.InvalidNotification;
    return protocol.encodePacket(allocator, packet_id, remove_packet, .{ .id = id }, null, null);
}

/// Dismiss a notification on the peer using the notification request packet
/// (`cancel: true` plus the remote notification id).
pub fn encodeDismiss(allocator: std.mem.Allocator, packet_id: i64, id: []const u8) ![]u8 {
    if (id.len == 0 or id.len > 256) return error.InvalidNotification;
    return protocol.encodePacket(allocator, packet_id, request_packet, .{ .id = id, .cancel = true }, null, null);
}

fn hashText(id: []const u8, text_value: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (id) |c| {
        hash ^= c;
        hash *%= 0x100000001b3;
    }
    hash ^= 0xff;
    hash *%= 0x100000001b3;
    for (text_value) |c| {
        hash ^= c;
        hash *%= 0x100000001b3;
    }
    return hash;
}

/// Stores only short hashes and timestamps, never notification or clipboard
/// contents. Entries expire after ten seconds and the table is bounded.
pub const EchoGuard = struct {
    const Entry = struct { hash: u64 = 0, timestamp: i64 = 0, used: bool = false };
    entries: [64]Entry = @splat(.{}),
    cursor: usize = 0,

    pub fn remember(self: *EchoGuard, id: []const u8, text_value: []const u8, now: i64) void {
        const entry = &self.entries[self.cursor];
        self.cursor = (self.cursor + 1) % self.entries.len;
        entry.* = .{ .hash = hashText(id, text_value), .timestamp = now, .used = true };
    }

    pub fn duplicate(self: *const EchoGuard, id: []const u8, text_value: []const u8, now: i64) bool {
        const hash = hashText(id, text_value);
        for (self.entries) |entry| {
            if (!entry.used or entry.hash != hash) continue;
            if (now >= entry.timestamp and now - entry.timestamp <= 10_000) return true;
        }
        return false;
    }

    pub fn shouldForward(self: *EchoGuard, remote_origin: bool, locked: bool, dnd: bool, id: []const u8, text_value: []const u8, now: i64) bool {
        if (remote_origin or locked or dnd or self.duplicate(id, text_value, now)) return false;
        self.remember(id, text_value, now);
        return true;
    }
};

test "notification replies actions and echo guard are bounded" {
    const testing = std.testing;
    const encoded = try encodeReply(testing.allocator, 1, "n1", "r1", "hello");
    defer testing.allocator.free(encoded);
    var reply = try parseReply(testing.allocator, encoded);
    defer reply.deinit();
    try testing.expectEqualStrings("n1", reply.id);
    try testing.expectEqualStrings("r1", reply.reply_id);
    try testing.expectEqualStrings("hello", reply.message);
    var guard: EchoGuard = .{};
    try testing.expect(guard.shouldForward(false, false, false, "n1", "hello", 100));
    try testing.expect(!guard.shouldForward(false, false, false, "n1", "hello", 101));
    try testing.expect(!guard.shouldForward(true, false, false, "n2", "other", 102));
    try testing.expect(!guard.shouldForward(false, true, false, "n2", "other", 102));
}

test "notification fields encode aliases cancel and dismiss packets" {
    const testing = std.testing;
    const raw = "{\"id\":1,\"type\":\"kdeconnect.notification\",\"body\":{\"id\":\"n1\",\"appName\":\"Chat\",\"title\":\"Title\",\"text\":\"Body\",\"isCancel\":true,\"silent\":true,\"priority\":2}}";
    var record = try parseRecord(testing.allocator, raw);
    defer record.deinit();
    try testing.expectEqualStrings("Chat", record.app_name);
    try testing.expectEqualStrings("Title", record.title);
    try testing.expectEqualStrings("Body", record.body);
    try testing.expect(record.cancel);
    try testing.expect(record.silent);
    try testing.expectEqual(@as(i64, 2), record.priority);

    const encoded = try encodeNotification(testing.allocator, 9, .{ .id = "p7", .app_name = "Mail", .title = "Subject", .body = "Preview", .silent = true });
    defer testing.allocator.free(encoded);
    var outgoing = try parseRecord(testing.allocator, encoded);
    defer outgoing.deinit();
    try testing.expectEqualStrings("p7", outgoing.id);
    try testing.expectEqualStrings("Mail", outgoing.app_name);
    try testing.expectEqualStrings("Subject", outgoing.title);
    try testing.expectEqualStrings("Preview", outgoing.body);
    try testing.expect(outgoing.silent);
    try testing.expect(!outgoing.cancel);

    const canceled = try encodeCancel(testing.allocator, 10, "p7");
    defer testing.allocator.free(canceled);
    var cancel_record = try parseRecord(testing.allocator, canceled);
    defer cancel_record.deinit();
    try testing.expect(cancel_record.cancel);

    const dismissed = try encodeDismiss(testing.allocator, 11, "p7");
    defer testing.allocator.free(dismissed);
    var packet = try protocol.decodePacket(testing.allocator, dismissed, .{});
    defer packet.deinit();
    try testing.expectEqualStrings(request_packet, packet.packet_type);
    const dismiss_body = try packet.bodyObject();
    try testing.expect(dismiss_body.get("cancel").?.bool);
    try testing.expectEqualStrings("p7", dismiss_body.get("id").?.string);

    const action = try encodeAction(testing.allocator, 12, "n1", "mark");
    defer testing.allocator.free(action);
    var action_request = try parseAction(testing.allocator, action);
    defer action_request.deinit();
    try testing.expectEqualStrings("mark", action_request.action_id);

    const reply = try encodeReply(testing.allocator, 13, "n1", "r1", "hi");
    defer testing.allocator.free(reply);
    var parsed_reply = try parseReply(testing.allocator, reply);
    defer parsed_reply.deinit();
    try testing.expectEqualStrings("hi", parsed_reply.message);

    try testing.expectError(error.InvalidNotification, encodeNotification(testing.allocator, 14, .{ .id = "", .app_name = "", .title = "", .body = "" }));
    try testing.expectError(error.InvalidNotification, encodeCancel(testing.allocator, 15, ""));
    try testing.expectError(error.InvalidAction, encodeAction(testing.allocator, 16, "n1", ""));
}
