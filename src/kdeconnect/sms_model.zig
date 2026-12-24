//! Bounded KDE Connect SMS v2 packets and in-memory thread state.
//! Message bodies and addresses are never persisted by this module.
const std = @import("std");
const protocol = @import("protocol.zig");
const policy = @import("policy.zig");
const contacts = @import("contacts.zig");

pub const messages_packet = "kdeconnect.sms.messages";
pub const request_packet = "kdeconnect.sms.request";
pub const conversations_request_packet = "kdeconnect.sms.request_conversations";
pub const conversation_request_packet = "kdeconnect.sms.request_conversation";
pub const attachment_request_packet = "kdeconnect.sms.request_attachment";
pub const attachment_file_packet = "kdeconnect.sms.attachment_file";

pub const Limits = struct {
    max_messages: usize = 512,
    max_addresses: usize = 16,
    max_attachments: usize = 16,
    max_body_bytes: usize = 64 * 1024,
    max_address_bytes: usize = 256,
    max_text_bytes: usize = 4096,
    max_base64_bytes: usize = 192 * 1024,
    max_decoded_bytes: usize = 128 * 1024,

    fn validate(self: Limits) !void {
        if (self.max_messages == 0 or self.max_messages > 4096) return error.InvalidLimits;
        if (self.max_addresses == 0 or self.max_addresses > 128) return error.InvalidLimits;
        if (self.max_attachments == 0 or self.max_attachments > 128) return error.InvalidLimits;
        if (self.max_body_bytes == 0 or self.max_body_bytes > 256 * 1024) return error.InvalidLimits;
        if (self.max_address_bytes == 0 or self.max_address_bytes > 4096) return error.InvalidLimits;
        if (self.max_base64_bytes == 0 or self.max_base64_bytes > 256 * 1024) return error.InvalidLimits;
        if (self.max_decoded_bytes == 0 or self.max_decoded_bytes > 192 * 1024) return error.InvalidLimits;
    }
};

fn integer(value: std.json.Value) !i64 {
    return switch (value) {
        .integer => |number| number,
        .string => |text_value| std.fmt.parseInt(i64, text_value, 10) catch return error.InvalidNumber,
        .float => |number| blk: {
            if (!std.math.isFinite(number) or @trunc(number) != number) return error.InvalidNumber;
            if (number < @as(f64, @floatFromInt(std.math.minInt(i64))) or number > @as(f64, @floatFromInt(std.math.maxInt(i64)))) return error.InvalidNumber;
            break :blk @intFromFloat(number);
        },
        else => error.InvalidNumber,
    };
}

fn boolean(value: std.json.Value) !bool {
    return switch (value) {
        .bool => |value_bool| value_bool,
        .integer => |number| if (number == 0) false else if (number == 1) true else error.InvalidBoolean,
        .string => |text_value| if (std.mem.eql(u8, text_value, "true") or std.mem.eql(u8, text_value, "1")) true else if (std.mem.eql(u8, text_value, "false") or std.mem.eql(u8, text_value, "0")) false else error.InvalidBoolean,
        else => error.InvalidBoolean,
    };
}

fn text(value: std.json.Value, maximum: usize) ![]const u8 {
    if (value != .string) return error.ExpectedString;
    if (value.string.len > maximum) return error.TextTooLong;
    if (!std.unicode.utf8ValidateSlice(value.string)) return error.InvalidUtf8;
    return value.string;
}

fn any(object: std.json.ObjectMap, first: []const u8, second: []const u8) ?std.json.Value {
    return object.get(first) orelse object.get(second);
}

fn required(object: std.json.ObjectMap, first: []const u8, second: []const u8) !std.json.Value {
    return any(object, first, second) orelse error.MissingField;
}

fn optionalInteger(object: std.json.ObjectMap, first: []const u8, second: []const u8) !?i64 {
    const value = any(object, first, second) orelse return null;
    if (value == .null) return null;
    return try integer(value);
}

fn optionalText(object: std.json.ObjectMap, first: []const u8, second: []const u8, maximum: usize) !?[]const u8 {
    const value = any(object, first, second) orelse return null;
    if (value == .null) return null;
    return try text(value, maximum);
}

fn optionalIntegerDefault(object: std.json.ObjectMap, first: []const u8, second: []const u8, default: i64) !i64 {
    const value = any(object, first, second) orelse return default;
    if (value == .null) return default;
    return try integer(value);
}

fn optionalBooleanDefault(object: std.json.ObjectMap, name: []const u8, default: bool) !bool {
    const value = object.get(name) orelse return default;
    if (value == .null) return default;
    return try boolean(value);
}

fn optionalBody(object: std.json.ObjectMap, maximum: usize) ![]const u8 {
    const value = any(object, "body", "messageBody") orelse return "";
    if (value == .null) return "";
    return try text(value, maximum);
}

fn optionalId(allocator: std.mem.Allocator, object: std.json.ObjectMap, maximum: usize) !?[]const u8 {
    const value = object.get("_id") orelse object.get("id") orelse object.get("u_id") orelse return null;
    if (value == .null) return null;
    if (value == .string) {
        const id = text(value, maximum) catch return null;
        return if (id.len == 0) null else id;
    }
    const number = integer(value) catch return null;
    return try std.fmt.allocPrint(allocator, "{d}", .{number});
}

pub const Address = struct { address: []const u8 };
pub const Attachment = struct {
    part_id: i64,
    mime_type: []const u8,
    encoded_thumbnail: ?[]const u8 = null,
    unique_identifier: []const u8,
};
pub const Message = struct {
    id: ?[]const u8 = null,
    event: i64,
    body: []const u8,
    addresses: []const Address,
    date: i64,
    message_type: i64,
    thread_id: i64,
    read: bool,
    sub_id: ?i64 = null,
    attachments: []const Attachment = &.{},
    /// Local optimistic message waiting for a matching phone-side message.
    pending: bool = false,
};
pub const Messages = struct {
    packet: protocol.Packet,
    messages: []const Message,
    rejected: usize = 0,
    pub fn deinit(self: *Messages) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

fn parseAddress(value: std.json.Value, limits: Limits) !Address {
    const address = switch (value) {
        .string => try text(value, limits.max_address_bytes),
        .object => try text(try required(value.object, "address", "number"), limits.max_address_bytes),
        else => return error.InvalidAddress,
    };
    if (address.len == 0) return error.InvalidAddress;
    return .{ .address = address };
}

fn parseAddresses(allocator: std.mem.Allocator, value: std.json.Value, limits: Limits) ![]const Address {
    if (value == .null) return &.{};
    if (value == .array) {
        if (value.array.items.len > limits.max_addresses) return error.InvalidAddresses;
        const addresses = try allocator.alloc(Address, value.array.items.len);
        var count: usize = 0;
        for (value.array.items) |item| {
            const address = parseAddress(item, limits) catch continue;
            addresses[count] = address;
            count += 1;
        }
        return addresses[0..count];
    }
    const single = parseAddress(value, limits) catch return &.{};
    const addresses = try allocator.alloc(Address, 1);
    addresses[0] = single;
    return addresses;
}

fn parseAttachment(value: std.json.Value, limits: Limits) !Attachment {
    if (value != .object) return error.InvalidAttachment;
    const part_id = try integer(try required(value.object, "part_id", "partID"));
    if (part_id < 0) return error.InvalidPartId;
    const mime_type = try text(try required(value.object, "mime_type", "mimeType"), limits.max_text_bytes);
    const identifier = try text(try required(value.object, "unique_identifier", "uniqueIdentifier"), limits.max_text_bytes);
    if (identifier.len == 0) return error.InvalidAttachment;
    var thumbnail: ?[]const u8 = null;
    if (value.object.get("encoded_thumbnail") orelse value.object.get("encodedThumbnail")) |encoded| {
        if (encoded != .null) {
            if (text(encoded, limits.max_base64_bytes)) |candidate| {
                if (validateBase64(candidate, limits.max_base64_bytes, limits.max_decoded_bytes)) |_| {
                    thumbnail = candidate;
                } else |_| {}
            } else |_| {}
        }
    }
    return .{ .part_id = part_id, .mime_type = mime_type, .encoded_thumbnail = thumbnail, .unique_identifier = identifier };
}

fn parseAttachments(allocator: std.mem.Allocator, value: std.json.Value, limits: Limits) ![]const Attachment {
    if (value == .null) return &.{};
    if (value != .array) return error.InvalidAttachments;
    if (value.array.items.len > limits.max_attachments) return error.InvalidAttachments;
    const attachments = try allocator.alloc(Attachment, value.array.items.len);
    var count: usize = 0;
    for (value.array.items) |item| {
        const attachment = parseAttachment(item, limits) catch continue;
        attachments[count] = attachment;
        count += 1;
    }
    return attachments[0..count];
}

fn parseMessage(allocator: std.mem.Allocator, value: std.json.Value, limits: Limits) !Message {
    if (value != .object) return error.InvalidMessage;
    const object = value.object;
    const addresses = if (object.get("addresses") orelse object.get("address")) |addresses_value|
        try parseAddresses(allocator, addresses_value, limits)
    else
        &.{};
    const attachments = if (object.get("attachments")) |attachment_value|
        parseAttachments(allocator, attachment_value, limits) catch &.{}
    else
        &.{};
    var sub_id: ?i64 = null;
    if (object.get("sub_id") orelse object.get("subId") orelse object.get("subscription_id")) |sub_value| {
        if (sub_value != .null) sub_id = integer(sub_value) catch null;
    }
    const result: Message = .{
        .id = try optionalId(allocator, object, limits.max_text_bytes),
        .event = try optionalIntegerDefault(object, "event", "event", 0),
        .body = try optionalBody(object, limits.max_body_bytes),
        .addresses = addresses,
        .date = try optionalIntegerDefault(object, "date", "timestamp", 0),
        .message_type = try optionalIntegerDefault(object, "type", "type", 0),
        .thread_id = try optionalIntegerDefault(object, "thread_id", "threadID", -1),
        .read = try optionalBooleanDefault(object, "read", true),
        .sub_id = sub_id,
        .attachments = attachments,
    };
    if (result.thread_id < 0) return error.InvalidThread;
    return result;
}

pub fn parseMessages(allocator: std.mem.Allocator, input: []const u8, limits: Limits) !Messages {
    try limits.validate();
    var packet = try protocol.decodePacket(allocator, input, .{ .max_text_bytes = @max(limits.max_body_bytes, limits.max_base64_bytes) });
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, messages_packet)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    if (try integer(try required(body, "version", "version")) != 2) return error.UnsupportedVersion;
    const values = try required(body, "messages", "messages");
    if (values != .array or values.array.items.len > limits.max_messages) return error.TooManyMessages;
    const a = packet.arena.allocator();
    const messages = try a.alloc(Message, values.array.items.len);
    var count: usize = 0;
    var rejected: usize = 0;
    for (values.array.items) |value| {
        const message = parseMessage(a, value, limits) catch {
            rejected += 1;
            continue;
        };
        messages[count] = message;
        count += 1;
    }
    return .{ .packet = packet, .messages = messages[0..count], .rejected = rejected };
}

fn cloneMessage(allocator: std.mem.Allocator, message: Message) !Message {
    var result = message;
    result.id = if (message.id) |id| try allocator.dupe(u8, id) else null;
    result.body = try allocator.dupe(u8, message.body);
    const addresses = try allocator.alloc(Address, message.addresses.len);
    for (message.addresses, 0..) |address, index| addresses[index] = .{ .address = try allocator.dupe(u8, address.address) };
    result.addresses = addresses;
    const attachments = try allocator.alloc(Attachment, message.attachments.len);
    for (message.attachments, 0..) |attachment, index| {
        attachments[index] = .{
            .part_id = attachment.part_id,
            .mime_type = try allocator.dupe(u8, attachment.mime_type),
            .encoded_thumbnail = if (attachment.encoded_thumbnail) |thumbnail| try allocator.dupe(u8, thumbnail) else null,
            .unique_identifier = try allocator.dupe(u8, attachment.unique_identifier),
        };
    }
    result.attachments = attachments;
    return result;
}

fn sameMessage(a: Message, b: Message) bool {
    if (a.event != b.event or a.date != b.date or a.message_type != b.message_type or a.thread_id != b.thread_id or a.read != b.read or a.sub_id != b.sub_id) return false;
    if (!std.mem.eql(u8, a.body, b.body) or a.addresses.len != b.addresses.len or a.attachments.len != b.attachments.len) return false;
    for (a.addresses, b.addresses) |left, right| if (!std.mem.eql(u8, left.address, right.address)) return false;
    for (a.attachments, b.attachments) |left, right| {
        if (left.part_id != right.part_id or !std.mem.eql(u8, left.mime_type, right.mime_type) or !std.mem.eql(u8, left.unique_identifier, right.unique_identifier)) return false;
        if (!std.mem.eql(u8, left.encoded_thumbnail orelse "", right.encoded_thumbnail orelse "")) return false;
    }
    return true;
}

fn sameMessageId(a: Message, b: Message) bool {
    return a.id != null and b.id != null and std.mem.eql(u8, a.id.?, b.id.?);
}

fn addressListsOverlap(a: []const Address, b: []const Address) bool {
    for (a) |left| for (b) |right| {
        if (contacts.phoneMatches(left.address, right.address)) return true;
    };
    return false;
}

fn pendingMessageMatches(pending: Message, incoming: Message) bool {
    if (!pending.pending or incoming.pending) return false;
    if (pending.message_type != 2 or incoming.message_type != 2) return false;
    if (!std.mem.eql(u8, pending.body, incoming.body)) return false;
    if (!addressListsOverlap(pending.addresses, incoming.addresses)) return false;
    if (pending.date == 0 or incoming.date == 0) return true;
    const delta = if (pending.date > incoming.date) pending.date - incoming.date else incoming.date - pending.date;
    return delta <= 5 * 60 * 1000;
}

fn sameMessageIdentity(a: Message, b: Message) bool {
    // Android row IDs are only unique within the SMS table and the MMS table
    // respectively, so the same `_id` can appear in different threads or at a
    // different timestamp. Keep those messages distinct.
    return sameMessageId(a, b) and a.thread_id == b.thread_id and a.date == b.date;
}

fn duplicateMessage(a: Message, b: Message) bool {
    if (a.id != null and b.id != null) return sameMessageIdentity(a, b);
    if (a.id == null and b.id == null) return sameMessage(a, b);
    return false;
}

pub const MergeResult = struct { added: usize = 0, updated: usize = 0, duplicates: usize = 0 };

pub const Thread = struct {
    backing: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    messages: std.ArrayList(Message) = .empty,

    pub fn init(allocator: std.mem.Allocator) Thread {
        return .{ .backing = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }
    pub fn deinit(self: *Thread) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn clear(self: *Thread) void {
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.backing);
        self.messages = .empty;
    }
    pub fn merge(self: *Thread, incoming: []const Message) !MergeResult {
        const allocator = self.arena.allocator();
        var result: MergeResult = .{};
        for (incoming) |message| {
            if (!message.pending and message.thread_id >= 0) {
                for (self.messages.items) |*existing| {
                    if (!existing.pending or existing.thread_id >= 0) continue;
                    if (!addressListsOverlap(existing.addresses, message.addresses)) continue;
                    existing.thread_id = message.thread_id;
                    result.updated += 1;
                }
            }
            var pending_index: ?usize = null;
            for (self.messages.items, 0..) |existing, index| {
                if (pendingMessageMatches(existing, message)) {
                    pending_index = index;
                    break;
                }
            }
            if (pending_index) |index| {
                self.messages.items[index] = try cloneMessage(allocator, message);
                result.updated += 1;
                continue;
            }
            var matched_index: ?usize = null;
            for (self.messages.items, 0..) |existing, index| {
                if (sameMessageIdentity(existing, message)) {
                    matched_index = index;
                    break;
                }
                if ((existing.id == null or message.id == null) and sameMessage(existing, message)) {
                    matched_index = index;
                    break;
                }
            }
            if (matched_index) |index| {
                const existing = self.messages.items[index];
                if (sameMessage(existing, message)) {
                    result.duplicates += 1;
                    continue;
                }
                var replacement = try cloneMessage(allocator, message);
                if (replacement.id == null and existing.id != null) replacement.id = try allocator.dupe(u8, existing.id.?);
                self.messages.items[index] = replacement;
                result.updated += 1;
                continue;
            }
            var duplicate = false;
            for (self.messages.items) |existing| if (duplicateMessage(existing, message)) {
                duplicate = true;
                break;
            };
            if (duplicate) {
                result.duplicates += 1;
                continue;
            }
            try self.messages.append(allocator, try cloneMessage(allocator, message));
            result.added += 1;
        }
        return result;
    }
};

pub const Cursor = struct { timestamp: i64, message_id: ?[]const u8 = null, index: usize = 0 };
pub const Page = struct { messages: []const Message, next_cursor: ?Cursor = null };

fn cursorFor(message: Message, index: usize) Cursor {
    return .{ .timestamp = message.date, .message_id = message.id, .index = index };
}

/// Page a chronologically ordered thread. The index component makes ties with
/// missing stable IDs deterministic instead of dropping equal timestamps.
pub fn paginate(messages: []const Message, cursor: ?Cursor, limit: usize) Page {
    if (limit == 0) return .{ .messages = &.{} };
    var start: usize = 0;
    if (cursor) |position| {
        while (start < messages.len) : (start += 1) {
            const message = messages[start];
            if (message.date < position.timestamp) continue;
            if (message.date == position.timestamp) {
                if (message.id != null and position.message_id != null) {
                    if (std.mem.order(u8, message.id.?, position.message_id.?) != .gt) continue;
                } else if (start <= position.index) continue;
            }
            break;
        }
    }
    const end = @min(messages.len, start + limit);
    return .{
        .messages = messages[start..end],
        .next_cursor = if (end < messages.len and end > start) cursorFor(messages[end - 1], end - 1) else null,
    };
}

pub const OutgoingAttachment = struct {
    file_name: []const u8,
    base64_encoded_file: []const u8,
    mime_type: []const u8,
};
pub const SendRequest = struct {
    addresses: []const []const u8,
    message_body: []const u8,
    attachments: []const OutgoingAttachment = &.{},
    sub_id: ?i64 = null,
    phone_number: ?[]const u8 = null,
};

fn base64Whitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn base64Value(c: u8) ?u8 {
    if (c >= 'A' and c <= 'Z') return c - 'A';
    if (c >= 'a' and c <= 'z') return c - 'a' + 26;
    if (c >= '0' and c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return null;
}

pub fn validateBase64(encoded: []const u8, max_encoded: usize, max_decoded: usize) !usize {
    if (encoded.len > max_encoded) return error.Base64TooLarge;
    var compact_len: usize = 0;
    var padding: usize = 0;
    var last_value: ?u8 = null;
    var seen_padding = false;
    for (encoded) |c| {
        if (base64Whitespace(c)) continue;
        compact_len += 1;
        if (c == '=') {
            seen_padding = true;
            padding += 1;
            if (padding > 2) return error.InvalidBase64;
            continue;
        }
        if (seen_padding) return error.InvalidBase64;
        last_value = base64Value(c) orelse return error.InvalidBase64;
    }
    if (compact_len == 0) return 0;
    if (compact_len % 4 != 0) return error.InvalidBase64;
    if (padding == 0) {
        if (compact_len == 0) return error.InvalidBase64;
    } else if (padding == 1) {
        const value = last_value orelse return error.InvalidBase64;
        if ((value & 0x3) != 0) return error.InvalidBase64;
    } else {
        const value = last_value orelse return error.InvalidBase64;
        if ((value & 0xf) != 0) return error.InvalidBase64;
    }
    const decoded = (compact_len / 4) * 3 - padding;
    if (decoded > max_decoded) return error.Base64TooLarge;
    return decoded;
}

pub fn decodeBase64(allocator: std.mem.Allocator, encoded: []const u8, limits: Limits) ![]u8 {
    const decoded_len = try validateBase64(encoded, limits.max_base64_bytes, limits.max_decoded_bytes);
    const output = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(output);
    var has_whitespace = false;
    for (encoded) |c| if (base64Whitespace(c)) {
        has_whitespace = true;
        break;
    };
    if (!has_whitespace) {
        std.base64.standard.Decoder.decode(output, encoded) catch return error.InvalidBase64;
        return output;
    }
    var compact_len: usize = 0;
    for (encoded) |c| if (!base64Whitespace(c)) {
        compact_len += 1;
    };
    const compact = try allocator.alloc(u8, compact_len);
    defer allocator.free(compact);
    var index: usize = 0;
    for (encoded) |c| if (!base64Whitespace(c)) {
        compact[index] = c;
        index += 1;
    };
    std.base64.standard.Decoder.decode(output, compact) catch return error.InvalidBase64;
    return output;
}

/// Serialize a v2 send request. Success means queued for the phone, not delivered.
pub fn encodeSend(allocator: std.mem.Allocator, packet_id: i64, request: SendRequest, limits: Limits) ![]u8 {
    try limits.validate();
    if (request.addresses.len == 0 or request.addresses.len > limits.max_addresses) return error.InvalidAddresses;
    if (request.message_body.len > limits.max_body_bytes or !std.unicode.utf8ValidateSlice(request.message_body)) return error.InvalidMessageBody;
    if (request.attachments.len > limits.max_attachments) return error.InvalidAttachments;
    for (request.addresses) |address| if (address.len == 0 or address.len > limits.max_address_bytes or !std.unicode.utf8ValidateSlice(address)) return error.InvalidAddress;
    for (request.attachments) |attachment| {
        _ = try validateBase64(attachment.base64_encoded_file, limits.max_base64_bytes, limits.max_decoded_bytes);
        if (attachment.mime_type.len == 0 or attachment.mime_type.len > limits.max_text_bytes) return error.InvalidMimeType;
    }
    const WireAddress = struct { address: []const u8 };
    const addresses = try allocator.alloc(WireAddress, request.addresses.len);
    defer allocator.free(addresses);
    for (request.addresses, 0..) |address, index| addresses[index] = .{ .address = address };
    const WireAttachment = struct { fileName: []const u8, base64EncodedFile: []const u8, mimeType: []const u8 };
    const names = try allocator.alloc([]u8, request.attachments.len);
    defer allocator.free(names);
    var initialized: usize = 0;
    defer for (names[0..initialized]) |name| allocator.free(name);
    const wire = try allocator.alloc(WireAttachment, request.attachments.len);
    defer allocator.free(wire);
    for (request.attachments, 0..) |attachment, index| {
        names[index] = try policy.sanitizeFilename(allocator, attachment.file_name);
        initialized += 1;
        wire[index] = .{ .fileName = names[index], .base64EncodedFile = attachment.base64_encoded_file, .mimeType = attachment.mime_type };
    }
    const Body = struct {
        version: u32 = 2,
        addresses: []const WireAddress,
        messageBody: []const u8,
        attachments: []const WireAttachment,
        subID: ?i64 = null,
        phoneNumber: ?[]const u8 = null,
    };
    return protocol.encodePacket(allocator, packet_id, request_packet, Body{
        .addresses = addresses,
        .messageBody = request.message_body,
        .attachments = wire,
        .subID = request.sub_id,
        .phoneNumber = request.phone_number,
    }, null, null);
}

pub const AttachmentFile = struct {
    packet: protocol.Packet,
    filename: []const u8,
    payload_base64: ?[]const u8,
    decoded_size: ?usize,
    pub fn deinit(self: *AttachmentFile) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

pub fn parseAttachmentFile(allocator: std.mem.Allocator, input: []const u8, limits: Limits) !AttachmentFile {
    try limits.validate();
    var packet = try protocol.decodePacket(allocator, input, .{ .max_text_bytes = limits.max_base64_bytes });
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, attachment_file_packet)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const filename = try text(try required(body, "filename", "fileName"), limits.max_text_bytes);
    const a = packet.arena.allocator();
    const safe = try policy.sanitizeFilename(a, filename);
    defer a.free(safe);
    var payload: ?[]const u8 = null;
    var decoded_size: ?usize = null;
    if (any(body, "base64EncodedFile", "payloadBase64")) |value| {
        if (value != .null) {
            payload = try text(value, limits.max_base64_bytes);
            decoded_size = try validateBase64(payload.?, limits.max_base64_bytes, limits.max_decoded_bytes);
        }
    } else if (body.get("payload")) |value| {
        if (value != .null) {
            payload = try text(value, limits.max_base64_bytes);
            decoded_size = try validateBase64(payload.?, limits.max_base64_bytes, limits.max_decoded_bytes);
        }
    }
    if (packet.payload_size) |size| {
        if (size < 0) return error.InvalidPayloadSize;
        if (decoded_size) |decoded| if (decoded != @as(usize, @intCast(size))) return error.PayloadSizeMismatch;
    }
    return .{ .packet = packet, .filename = filename, .payload_base64 = payload, .decoded_size = decoded_size };
}

test "SMS v2 messages merge deduplicate and preserve SIM" {
    const testing = std.testing;
    const input = "{\"id\":1,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":2,\"messages\":[{\"_id\":\"m1\",\"event\":1,\"body\":\"hello\",\"addresses\":[{\"address\":\"+1 202 555 0100\"}],\"date\":100,\"type\":1,\"thread_id\":7,\"read\":false,\"sub_id\":2}]}}";
    var parsed = try parseMessages(testing.allocator, input, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.messages.len);
    try testing.expectEqual(@as(?i64, 2), parsed.messages[0].sub_id);
    var thread = Thread.init(testing.allocator);
    defer thread.deinit();
    const first = try thread.merge(parsed.messages);
    try testing.expectEqual(@as(usize, 1), first.added);
    const second = try thread.merge(parsed.messages);
    try testing.expectEqual(@as(usize, 1), second.duplicates);
    try testing.expectEqual(@as(usize, 1), thread.messages.items.len);
}

test "SMS send serialization validates attachments and unknown versions fail" {
    const testing = std.testing;
    const request = SendRequest{ .addresses = &.{"+12025550100"}, .message_body = "hello", .attachments = &.{.{ .file_name = "image.jpg", .base64_encoded_file = "aGVsbG8=", .mime_type = "image/jpeg" }}, .sub_id = 3 };
    const encoded = try encodeSend(testing.allocator, 9, request, .{});
    defer testing.allocator.free(encoded);
    var packet = try protocol.decodePacket(testing.allocator, encoded, .{});
    defer packet.deinit();
    try testing.expectEqualStrings(request_packet, packet.packet_type);
    const body = try packet.bodyObject();
    try testing.expectEqual(@as(i64, 2), (body.get("version") orelse return error.MissingField).integer);
    try testing.expect(body.get("sub_id") == null);
    try testing.expectEqual(@as(i64, 3), (body.get("subID") orelse return error.MissingField).integer);
    const addresses = (body.get("addresses") orelse return error.MissingField).array;
    try testing.expectEqual(@as(usize, 1), addresses.items.len);
    try testing.expectEqualStrings("+12025550100", (addresses.items[0].object.get("address") orelse return error.MissingField).string);
    const bad = "{\"id\":1,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":1,\"messages\":[]}}";
    try testing.expectError(error.UnsupportedVersion, parseMessages(testing.allocator, bad, .{}));
}

test "SMS message ids accept Android numeric values" {
    const testing = std.testing;
    const input = "{\"id\":2,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":2,\"messages\":[{\"_id\":101,\"event\":1,\"body\":\"hi\",\"addresses\":[{\"address\":\"+1\"}],\"date\":10,\"type\":2,\"thread_id\":7,\"read\":1,\"sub_id\":2}]}}";
    var parsed = try parseMessages(testing.allocator, input, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.messages.len);
    try testing.expectEqualStrings("101", parsed.messages[0].id.?);
    try testing.expect(parsed.messages[0].read);
    try testing.expectEqual(@as(?i64, 2), parsed.messages[0].sub_id);
}

test "SMS batches keep valid messages and tolerate peer field variants" {
    const testing = std.testing;
    const input = "{\"id\":3,\"type\":\"kdeconnect.sms.messages\",\"body\":{\"version\":2,\"messages\":[" ++
        "{\"_id\":201,\"thread_id\":\"9\",\"event\":1,\"body\":\"photo\",\"addresses\":[{\"address\":\"+1555\"}],\"date\":\"1700000000000\",\"type\":2,\"read\":0,\"sub_id\":1,\"attachments\":[{\"part_id\":7,\"mime_type\":\"image/png\",\"unique_identifier\":\"a.png\",\"encoded_thumbnail\":\"aGVs\\r\\nbG8=\"}]}," ++
        "{\"_id\":202,\"thread_id\":9,\"addresses\":[],\"date\":1700000000001,\"type\":1}," ++
        "{\"_id\":203,\"thread_id\":9,\"date\":{},\"type\":1}" ++
        "]}}";
    var parsed = try parseMessages(testing.allocator, input, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.messages.len);
    try testing.expectEqual(@as(usize, 1), parsed.rejected);
    try testing.expectEqualStrings("201", parsed.messages[0].id.?);
    try testing.expectEqual(@as(i64, 9), parsed.messages[0].thread_id);
    try testing.expectEqual(@as(usize, 1), parsed.messages[0].attachments.len);
    try testing.expectEqualStrings("aGVs\r\nbG8=", parsed.messages[0].attachments[0].encoded_thumbnail.?);
    try testing.expectEqualStrings("202", parsed.messages[1].id.?);
    try testing.expectEqualStrings("", parsed.messages[1].body);
    try testing.expect(parsed.messages[1].read);
}

test "optimistic sent messages reconcile and migrate to the phone thread" {
    const testing = std.testing;
    var thread = Thread.init(testing.allocator);
    defer thread.deinit();
    const local_addresses = [_]Address{.{ .address = "3177744621" }};
    const phone_addresses = [_]Address{.{ .address = "+1 317-774-4621" }};
    const local = [_]Message{.{ .id = "local:1", .event = 1, .body = "hello", .addresses = &local_addresses, .date = 1000, .message_type = 2, .thread_id = -1, .read = true, .pending = true }};
    try testing.expectEqual(@as(usize, 1), (try thread.merge(&local)).added);
    const reply = [_]Message{.{ .id = "70", .event = 1, .body = "reply", .addresses = &phone_addresses, .date = 2000, .message_type = 1, .thread_id = 42, .read = false }};
    try testing.expectEqual(@as(usize, 1), (try thread.merge(&reply)).added);
    try testing.expectEqual(@as(i64, 42), thread.messages.items[0].thread_id);
    try testing.expect(thread.messages.items[0].pending);
    const confirmed = [_]Message{.{ .id = "71", .event = 1, .body = "hello", .addresses = &phone_addresses, .date = 3000, .message_type = 2, .thread_id = 42, .read = true }};
    const result = try thread.merge(&confirmed);
    try testing.expectEqual(@as(usize, 1), result.updated);
    try testing.expectEqual(@as(usize, 2), thread.messages.items.len);
    var found_confirmed = false;
    for (thread.messages.items) |message| {
        try testing.expect(!message.pending);
        if (std.mem.eql(u8, message.id orelse "", "71")) {
            found_confirmed = true;
            try testing.expectEqual(@as(i64, 42), message.thread_id);
        }
    }
    try testing.expect(found_confirmed);
}

test "SMS thread merge keeps distinct messages with colliding Android row ids" {
    const testing = std.testing;
    const addresses = [_]Address{.{ .address = "+1555" }};
    var thread = Thread.init(testing.allocator);
    defer thread.deinit();
    const first = [_]Message{.{ .id = "42", .event = 1, .body = "sms", .addresses = &addresses, .date = 10, .message_type = 1, .thread_id = 3, .read = false }};
    const second = [_]Message{.{ .id = "42", .event = 1, .body = "mms", .addresses = &addresses, .date = 20, .message_type = 1, .thread_id = 4, .read = false }};
    const same_thread = [_]Message{.{ .id = "42", .event = 1, .body = "other table", .addresses = &addresses, .date = 30, .message_type = 1, .thread_id = 3, .read = false }};
    try testing.expectEqual(@as(usize, 1), (try thread.merge(&first)).added);
    try testing.expectEqual(@as(usize, 1), (try thread.merge(&second)).added);
    try testing.expectEqual(@as(usize, 1), (try thread.merge(&same_thread)).added);
    try testing.expectEqual(@as(usize, 3), thread.messages.items.len);
    try testing.expectEqual(@as(i64, 3), thread.messages.items[0].thread_id);
    try testing.expectEqual(@as(i64, 4), thread.messages.items[1].thread_id);
    try testing.expectEqualStrings("other table", thread.messages.items[2].body);
}

test "SMS thread merge upserts changed messages by stable id" {
    const testing = std.testing;
    const addresses = [_]Address{.{ .address = "+1555" }};
    var thread = Thread.init(testing.allocator);
    defer thread.deinit();
    const first = [_]Message{.{ .id = "55", .event = 1, .body = "old", .addresses = &addresses, .date = 10, .message_type = 1, .thread_id = 3, .read = false }};
    const merged_add = try thread.merge(&first);
    try testing.expectEqual(@as(usize, 1), merged_add.added);
    const second = [_]Message{.{ .id = "55", .event = 1, .body = "new", .addresses = &addresses, .date = 10, .message_type = 2, .thread_id = 3, .read = true }};
    const merged_update = try thread.merge(&second);
    try testing.expectEqual(@as(usize, 1), merged_update.updated);
    try testing.expectEqual(@as(usize, 1), thread.messages.items.len);
    try testing.expectEqualStrings("new", thread.messages.items[0].body);
    try testing.expect(thread.messages.items[0].read);
    const merged_duplicate = try thread.merge(&second);
    try testing.expectEqual(@as(usize, 1), merged_duplicate.duplicates);
}

test "base64 accepts line-wrapped input and rejects invalid padding bits" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 5), try validateBase64("aGVs\r\nbG8=", 1024, 1024));
    const decoded = try decodeBase64(testing.allocator, "aG\nVs\tbG8=", .{});
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings("hello", decoded);
    try testing.expectError(error.InvalidBase64, validateBase64("AB==", 1024, 1024));
}

test "pagination retains equal timestamp messages" {
    const testing = std.testing;
    const addresses = [_]Address{.{ .address = "1" }};
    const messages = [_]Message{
        .{ .id = "a", .event = 1, .body = "a", .addresses = &addresses, .date = 10, .message_type = 1, .thread_id = 1, .read = false },
        .{ .id = "b", .event = 1, .body = "b", .addresses = &addresses, .date = 10, .message_type = 1, .thread_id = 1, .read = false },
        .{ .id = "c", .event = 1, .body = "c", .addresses = &addresses, .date = 11, .message_type = 1, .thread_id = 1, .read = false },
    };
    const first = paginate(&messages, null, 1);
    try testing.expectEqualStrings("a", first.messages[0].id.?);
    const second = paginate(&messages, first.next_cursor, 1);
    try testing.expectEqualStrings("b", second.messages[0].id.?);
    const third = paginate(&messages, second.next_cursor, 1);
    try testing.expectEqualStrings("c", third.messages[0].id.?);
}

test "attachment files validate base64 filenames sizes and limits" {
    const testing = std.testing;
    const good = "{\"id\":1,\"type\":\"kdeconnect.sms.attachment_file\",\"body\":{\"filename\":\"photo.png\",\"base64EncodedFile\":\"aGk=\"}}";
    var file = try parseAttachmentFile(testing.allocator, good, .{});
    defer file.deinit();
    try testing.expectEqualStrings("photo.png", file.filename);
    try testing.expectEqual(@as(?usize, 2), file.decoded_size);
    try testing.expectEqualStrings("aGk=", file.payload_base64.?);

    const traversal = "{\"id\":2,\"type\":\"kdeconnect.sms.attachment_file\",\"body\":{\"filename\":\"../evil\",\"base64EncodedFile\":\"aGk=\"}}";
    try testing.expectError(error.InvalidFilename, parseAttachmentFile(testing.allocator, traversal, .{}));
    const invalid_base64 = "{\"id\":3,\"type\":\"kdeconnect.sms.attachment_file\",\"body\":{\"filename\":\"ok.png\",\"base64EncodedFile\":\"***\"}}";
    try testing.expectError(error.InvalidBase64, parseAttachmentFile(testing.allocator, invalid_base64, .{}));
    const mismatch = "{\"id\":4,\"type\":\"kdeconnect.sms.attachment_file\",\"body\":{\"filename\":\"ok.png\",\"base64EncodedFile\":\"aGk=\"},\"payloadSize\":3,\"payloadTransferInfo\":{\"port\":1739}}";
    try testing.expectError(error.PayloadSizeMismatch, parseAttachmentFile(testing.allocator, mismatch, .{}));
    try testing.expectError(error.Base64TooLarge, parseAttachmentFile(testing.allocator, good, .{ .max_decoded_bytes = 1 }));
}
