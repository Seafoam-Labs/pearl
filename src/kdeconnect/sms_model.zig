//! Bounded KDE Connect SMS v2 packets and in-memory thread state.
//! Message bodies and addresses are never persisted by this module.
const std = @import("std");
const protocol = @import("protocol.zig");
const policy = @import("policy.zig");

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

fn optionalId(allocator: std.mem.Allocator, object: std.json.ObjectMap, first: []const u8, second: []const u8, maximum: usize) !?[]const u8 {
    const value = any(object, first, second) orelse return null;
    if (value == .null) return null;
    if (value == .string) return try text(value, maximum);
    const number = try integer(value);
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
};
pub const Messages = struct {
    packet: protocol.Packet,
    messages: []const Message,
    pub fn deinit(self: *Messages) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

fn parseAddress(value: std.json.Value, limits: Limits) !Address {
    if (value != .object) return error.InvalidAddress;
    const address = try text(try required(value.object, "address", "number"), limits.max_address_bytes);
    if (address.len == 0) return error.InvalidAddress;
    return .{ .address = address };
}

fn parseAttachment(value: std.json.Value, limits: Limits) !Attachment {
    if (value != .object) return error.InvalidAttachment;
    const part_id = try integer(try required(value.object, "part_id", "partID"));
    if (part_id < 0) return error.InvalidPartId;
    const mime_type = try text(try required(value.object, "mime_type", "mimeType"), limits.max_text_bytes);
    const identifier = try text(try required(value.object, "unique_identifier", "uniqueIdentifier"), limits.max_text_bytes);
    if (identifier.len == 0) return error.InvalidAttachment;
    var thumbnail: ?[]const u8 = null;
    if (value.object.get("encoded_thumbnail")) |encoded| {
        if (encoded != .null) {
            thumbnail = try text(encoded, limits.max_base64_bytes);
            _ = try validateBase64(thumbnail.?, limits.max_base64_bytes, limits.max_decoded_bytes);
        }
    }
    return .{ .part_id = part_id, .mime_type = mime_type, .encoded_thumbnail = thumbnail, .unique_identifier = identifier };
}

fn parseMessage(allocator: std.mem.Allocator, value: std.json.Value, limits: Limits) !Message {
    if (value != .object) return error.InvalidMessage;
    const object = value.object;
    const addresses_value = try required(object, "addresses", "address");
    if (addresses_value != .array or addresses_value.array.items.len == 0 or addresses_value.array.items.len > limits.max_addresses) return error.InvalidAddresses;
    const addresses = try allocator.alloc(Address, addresses_value.array.items.len);
    for (addresses_value.array.items, 0..) |item, index| addresses[index] = try parseAddress(item, limits);
    var attachments: []const Attachment = &.{};
    if (object.get("attachments")) |attachment_value| {
        if (attachment_value != .null) {
            if (attachment_value != .array or attachment_value.array.items.len > limits.max_attachments) return error.InvalidAttachments;
            const parsed = try allocator.alloc(Attachment, attachment_value.array.items.len);
            for (attachment_value.array.items, 0..) |item, index| parsed[index] = try parseAttachment(item, limits);
            attachments = parsed;
        }
    }
    const result: Message = .{
        .id = try optionalId(allocator, object, "_id", "id", limits.max_text_bytes),
        .event = try integer(try required(object, "event", "event")),
        .body = try text(try required(object, "body", "messageBody"), limits.max_body_bytes),
        .addresses = addresses,
        .date = try integer(try required(object, "date", "timestamp")),
        .message_type = try integer(try required(object, "type", "type")),
        .thread_id = try integer(try required(object, "thread_id", "threadID")),
        .read = try boolean(try required(object, "read", "read")),
        .sub_id = try optionalInteger(object, "sub_id", "subId"),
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
    for (values.array.items, 0..) |value, index| messages[index] = try parseMessage(a, value, limits);
    return .{ .packet = packet, .messages = messages };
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

fn duplicateMessage(a: Message, b: Message) bool {
    if (a.id != null or b.id != null) return a.id != null and b.id != null and std.mem.eql(u8, a.id.?, b.id.?);
    return sameMessage(a, b);
}

pub const MergeResult = struct { added: usize, duplicates: usize };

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
        var result: MergeResult = .{ .added = 0, .duplicates = 0 };
        for (incoming) |message| {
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

pub fn validateBase64(encoded: []const u8, max_encoded: usize, max_decoded: usize) !usize {
    if (encoded.len > max_encoded) return error.Base64TooLarge;
    const decoded = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.InvalidBase64;
    if (decoded > max_decoded) return error.Base64TooLarge;
    return decoded;
}

pub fn decodeBase64(allocator: std.mem.Allocator, encoded: []const u8, limits: Limits) ![]u8 {
    const decoded_len = try validateBase64(encoded, limits.max_base64_bytes, limits.max_decoded_bytes);
    const output = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(output);
    std.base64.standard.Decoder.decode(output, encoded) catch return error.InvalidBase64;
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
