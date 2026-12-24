//! Bounded clipboard packet models and privacy policy.
const std = @import("std");
const protocol = @import("../protocol.zig");
const policy = @import("../policy.zig");
const common = @import("common.zig");
const sms = @import("../sms_model.zig");
const notification = @import("notification.zig");

pub const Kind = enum { text, image, file };

pub const Content = struct {
    packet: protocol.Packet,
    kind: Kind,
    text_value: ?[]const u8 = null,
    base64_value: ?[]const u8 = null,
    filenames: []const []const u8 = &.{},
    timestamp: ?i64 = null,
    pub fn deinit(self: *Content) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

pub const Connect = struct {
    packet: protocol.Packet,
    enabled: bool,
    pub fn deinit(self: *Connect) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

fn kindFrom(value: []const u8) !Kind {
    if (std.ascii.eqlIgnoreCase(value, "text") or std.ascii.eqlIgnoreCase(value, "text/plain")) return .text;
    if (std.ascii.eqlIgnoreCase(value, "image") or std.mem.startsWith(u8, value, "image/")) return .image;
    if (std.ascii.eqlIgnoreCase(value, "file") or std.ascii.eqlIgnoreCase(value, "files")) return .file;
    return error.UnsupportedClipboardType;
}

fn parseFilenames(allocator: std.mem.Allocator, body: std.json.ObjectMap) ![]const []const u8 {
    if (body.get("file")) |single| {
        const filename = try common.text(single, policy.max_filename_bytes);
        const safe = try policy.sanitizeFilename(allocator, filename);
        defer allocator.free(safe);
        const result = try allocator.alloc([]const u8, 1);
        result[0] = filename;
        return result;
    }
    const value = body.get("files") orelse body.get("filenames") orelse return &.{};
    if (value != .array or value.array.items.len > 16) return error.InvalidClipboard;
    const result = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, 0..) |item, index| {
        const filename = try common.text(item, policy.max_filename_bytes);
        const safe = try policy.sanitizeFilename(allocator, filename);
        defer allocator.free(safe);
        result[index] = filename;
    }
    return result;
}

/// Parse standard `kdeconnect.clipboard` payloads (`content` plus optional
/// `timestamp`) as well as the mime-typed image/file variants. The legacy
/// `kdeconnect.clipboard.paste` request is accepted for compatibility.
pub fn parseContent(allocator: std.mem.Allocator, input: []const u8) !Content {
    var packet = try protocol.decodePacket(allocator, input, .{ .max_text_bytes = 192 * 1024 });
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_clipboard) and !std.mem.eql(u8, packet.packet_type, "kdeconnect.clipboard.paste")) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const kind_value = body.get("type") orelse body.get("mimeType");
    const kind: Kind = if (kind_value) |value| try kindFrom(try common.text(value, 64)) else if (body.get("base64Encoded") != null) .image else .text;
    const a = packet.arena.allocator();
    var text_value: ?[]const u8 = null;
    var base64_value: ?[]const u8 = null;
    if (body.get("text")) |value| {
        text_value = try common.text(value, 192 * 1024);
    } else if (body.get("content")) |value| {
        if (kind == .text) {
            if (value == .string) text_value = try common.text(value, 192 * 1024);
        } else if (value == .string) base64_value = try common.text(value, 192 * 1024);
    }
    if (body.get("base64Encoded")) |value| base64_value = try common.text(value, 192 * 1024);
    if (kind == .image and base64_value != null) _ = try sms.validateBase64(base64_value.?, 192 * 1024, 128 * 1024);
    const filenames = if (kind == .file) try parseFilenames(a, body) else &.{};
    const timestamp = if (common.optional(body, &.{"timestamp"})) |value| try common.integer(value) else null;
    if (kind == .text and text_value == null) return error.MissingClipboardText;
    if (kind == .image and base64_value == null) return error.MissingClipboardImage;
    if (kind == .file and filenames.len == 0) return error.MissingClipboardFiles;
    return .{ .packet = packet, .kind = kind, .text_value = text_value, .base64_value = base64_value, .filenames = filenames, .timestamp = timestamp };
}

pub fn parseConnect(allocator: std.mem.Allocator, input: []const u8) !Connect {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_clipboard_connect)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const content = try common.required(body, &.{"content"});
    return .{ .packet = packet, .enabled = try common.boolean(content) };
}

/// Standard text clipboard packet. The packet id doubles as the millisecond
/// timestamp used by peers to reject echoed content.
pub fn encodeText(allocator: std.mem.Allocator, packet_id: i64, value: []const u8) ![]u8 {
    if (value.len > 192 * 1024 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidClipboard;
    return protocol.encodePacket(allocator, packet_id, protocol.packet_clipboard, .{ .content = value, .timestamp = packet_id }, null, null);
}

/// Image clipboard packet carrying base64 image bytes. Bounded to the same
/// limits as the parser so a peer can reject it without allocating.
pub fn encodeImage(allocator: std.mem.Allocator, packet_id: i64, base64_value: []const u8, mime_type: []const u8) ![]u8 {
    _ = try sms.validateBase64(base64_value, 192 * 1024, 128 * 1024);
    if (!std.mem.startsWith(u8, mime_type, "image/") or mime_type.len > 64) return error.InvalidClipboard;
    return protocol.encodePacket(allocator, packet_id, protocol.packet_clipboard, .{ .type = mime_type, .base64Encoded = base64_value, .timestamp = packet_id }, null, null);
}

pub fn encodeConnect(allocator: std.mem.Allocator, packet_id: i64, enabled: bool) ![]u8 {
    return protocol.encodePacket(allocator, packet_id, protocol.packet_clipboard_connect, .{ .content = enabled, .timestamp = packet_id }, null, null);
}

pub fn sensitiveFilename(filename: []const u8) bool {
    // Filename checks are intentionally conservative; content is never logged.
    const needles = [_][]const u8{ "password", "secret", "credential", "keychain" };
    for (needles) |needle| {
        var index: usize = 0;
        while (index + needle.len <= filename.len) : (index += 1) {
            if (std.ascii.eqlIgnoreCase(filename[index .. index + needle.len], needle)) return true;
        }
    }
    return false;
}

pub fn allowed(send_enabled: bool, receive_enabled: bool, locked: bool, sensitive: bool, duplicate: bool) bool {
    return !locked and !sensitive and !duplicate and (send_enabled or receive_enabled);
}

test "clipboard models validate text image files and privacy" {
    const testing = std.testing;
    const encoded = try encodeText(testing.allocator, 1, "hello");
    defer testing.allocator.free(encoded);
    var content = try parseContent(testing.allocator, encoded);
    defer content.deinit();
    try testing.expectEqual(Kind.text, content.kind);
    try testing.expectEqualStrings("hello", content.text_value.?);
    try testing.expectEqual(@as(?i64, 1), content.timestamp);
    try testing.expect(sensitiveFilename("Passwords.kdbx"));
    try testing.expect(!sensitiveFilename("notes.txt"));
    try testing.expect(allowed(true, false, false, false, false));
    try testing.expect(!allowed(false, false, false, false, false));
    try testing.expect(!allowed(true, true, true, false, false));
    var guard: notification.EchoGuard = .{};
    try testing.expect(guard.shouldForward(false, false, false, "clip", "hello", 1));
    try testing.expect(!guard.shouldForward(false, false, false, "clip", "hello", 2));
}

test "standard clipboard content connect images and files round trip" {
    const testing = std.testing;
    const raw_text = "{\"id\":1,\"type\":\"kdeconnect.clipboard\",\"body\":{\"content\":\"hello\",\"timestamp\":1700000000000}}";
    var text = try parseContent(testing.allocator, raw_text);
    defer text.deinit();
    try testing.expectEqual(Kind.text, text.kind);
    try testing.expectEqualStrings("hello", text.text_value.?);
    try testing.expectEqual(@as(?i64, 1700000000000), text.timestamp);

    const legacy_request = "{\"id\":2,\"type\":\"kdeconnect.clipboard.request\",\"body\":{\"content\":\"no\"}}";
    try testing.expectError(error.UnexpectedPacket, parseContent(testing.allocator, legacy_request));

    const encoded_image = try encodeImage(testing.allocator, 3, "aGk=", "image/png");
    defer testing.allocator.free(encoded_image);
    var image = try parseContent(testing.allocator, encoded_image);
    defer image.deinit();
    try testing.expectEqual(Kind.image, image.kind);
    try testing.expectEqualStrings("aGk=", image.base64_value.?);

    const raw_image = "{\"id\":4,\"type\":\"kdeconnect.clipboard\",\"body\":{\"type\":\"image/png\",\"base64Encoded\":\"***\"}}";
    try testing.expectError(error.InvalidBase64, parseContent(testing.allocator, raw_image));

    const raw_file = "{\"id\":5,\"type\":\"kdeconnect.clipboard\",\"body\":{\"type\":\"file\",\"file\":\"report.txt\"}}";
    var file = try parseContent(testing.allocator, raw_file);
    defer file.deinit();
    try testing.expectEqual(Kind.file, file.kind);
    try testing.expectEqual(@as(usize, 1), file.filenames.len);
    try testing.expectEqualStrings("report.txt", file.filenames[0]);

    const unsafe_file = "{\"id\":6,\"type\":\"kdeconnect.clipboard\",\"body\":{\"type\":\"file\",\"file\":\"../secret\"}}";
    try testing.expectError(error.InvalidFilename, parseContent(testing.allocator, unsafe_file));

    const encoded_connect = try encodeConnect(testing.allocator, 7, true);
    defer testing.allocator.free(encoded_connect);
    var enabled = try parseConnect(testing.allocator, encoded_connect);
    defer enabled.deinit();
    try testing.expect(enabled.enabled);
    const disabled_encoded = try encodeConnect(testing.allocator, 8, false);
    defer testing.allocator.free(disabled_encoded);
    var disabled = try parseConnect(testing.allocator, disabled_encoded);
    defer disabled.deinit();
    try testing.expect(!disabled.enabled);
    try testing.expectError(error.UnexpectedPacket, parseConnect(testing.allocator, encoded_image));
}
