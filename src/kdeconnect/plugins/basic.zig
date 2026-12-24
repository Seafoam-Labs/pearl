//! Initial battery, connectivity, ping, ring and share packet models.
const std = @import("std");
const protocol = @import("../protocol.zig");
const policy = @import("../policy.zig");
const common = @import("common.zig");

pub const BatteryReport = struct {
    packet: protocol.Packet,
    level: u8,
    charging: bool,
    pub fn deinit(self: *BatteryReport) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

pub fn parseBattery(allocator: std.mem.Allocator, input: []const u8) !BatteryReport {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_battery)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const level = try common.integer(try common.required(body, &.{ "level", "battery" }));
    if (level < 0 or level > 100) return error.InvalidBattery;
    const charging = if (common.optional(body, &.{"charging"})) |value| try common.boolean(value) else false;
    return .{ .packet = packet, .level = @intCast(level), .charging = charging };
}

pub fn encodeBatteryRequest(allocator: std.mem.Allocator, id: i64) ![]u8 {
    const Body = struct { request: bool = true };
    return protocol.encodePacket(allocator, id, "kdeconnect.battery.request", Body{}, null, null);
}

pub const ConnectivityReport = struct {
    packet: protocol.Packet,
    cellular_type: []const u8,
    signal: ?u8,
    pub fn deinit(self: *ConnectivityReport) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

pub fn parseConnectivity(allocator: std.mem.Allocator, input: []const u8) !ConnectivityReport {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_connectivity)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const cellular_value = try common.required(body, &.{"cellular"});
    const cellular = try common.asObject(cellular_value);
    const kind = try common.text(try common.required(cellular, &.{"type"}), 32);
    var signal: ?u8 = null;
    if (common.optional(cellular, &.{"signal"})) |value| {
        const number = try common.integer(value);
        if (number < 0 or number > 100) return error.InvalidSignal;
        signal = @intCast(number);
    }
    return .{ .packet = packet, .cellular_type = kind, .signal = signal };
}

pub fn encodeConnectivityRequest(allocator: std.mem.Allocator, id: i64) ![]u8 {
    const Body = struct { request: bool = true };
    return protocol.encodePacket(allocator, id, "kdeconnect.connectivity_report.request", Body{}, null, null);
}

pub fn parsePing(allocator: std.mem.Allocator, input: []const u8) !protocol.Packet {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_ping)) return error.UnexpectedPacket;
    _ = try packet.bodyObject();
    return packet;
}

pub fn encodePing(allocator: std.mem.Allocator, id: i64) ![]u8 {
    return protocol.encodePacket(allocator, id, protocol.packet_ping, .{}, null, null);
}

pub fn parseFindMyPhone(allocator: std.mem.Allocator, input: []const u8) !protocol.Packet {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, "kdeconnect.findmyphone.request") and !std.mem.eql(u8, packet.packet_type, "kdeconnect.findmyphone.ack")) return error.UnexpectedPacket;
    _ = try packet.bodyObject();
    return packet;
}

pub fn encodeFindMyPhone(allocator: std.mem.Allocator, id: i64) ![]u8 {
    return protocol.encodePacket(allocator, id, "kdeconnect.findmyphone.request", .{}, null, null);
}

pub const Share = struct {
    packet: protocol.Packet,
    text_value: ?[]const u8 = null,
    urls: []const []const u8 = &.{},
    filenames: []const []const u8 = &.{},
    /// Standard single-file share field (`filename`) in addition to the
    /// multi-file `files` array used by some peers.
    filename: ?[]const u8 = null,
    pub fn deinit(self: *Share) void {
        self.packet.deinit();
        self.* = undefined;
    }
};

fn stringArray(allocator: std.mem.Allocator, body: std.json.ObjectMap, name: []const u8, maximum: usize) ![]const []const u8 {
    const value = body.get(name) orelse return &.{};
    if (value != .array or value.array.items.len > 32) return error.InvalidShare;
    const result = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, 0..) |item, index| {
        const item_text = try common.text(item, maximum);
        if (item_text.len == 0) return error.InvalidShare;
        result[index] = item_text;
    }
    return result;
}

pub fn parseShare(allocator: std.mem.Allocator, input: []const u8) !Share {
    var packet = try protocol.decodePacket(allocator, input, .{});
    errdefer packet.deinit();
    if (!std.mem.eql(u8, packet.packet_type, protocol.packet_share)) return error.UnexpectedPacket;
    const body = try packet.bodyObject();
    const a = packet.arena.allocator();
    const text_value = try common.optionalText(body, &.{"text"}, 64 * 1024);
    const urls = try stringArray(a, body, "urls", 2048);
    const singular = try common.optionalText(body, &.{"filename"}, policy.max_filename_bytes);
    if (singular) |filename| {
        const safe = try policy.sanitizeFilename(a, filename);
        defer a.free(safe);
    }
    const filenames = try stringArray(a, body, "files", policy.max_filename_bytes);
    for (filenames) |filename| {
        const safe = try policy.sanitizeFilename(a, filename);
        defer a.free(safe);
    }
    if (text_value == null and urls.len == 0 and filenames.len == 0 and singular == null) return error.InvalidShare;
    return .{ .packet = packet, .text_value = text_value, .urls = urls, .filenames = filenames, .filename = singular };
}

pub fn encodeShareText(allocator: std.mem.Allocator, id: i64, value: []const u8) ![]u8 {
    if (value.len == 0 or value.len > 64 * 1024 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidShare;
    return protocol.encodePacket(allocator, id, protocol.packet_share, .{ .text = value }, null, null);
}

pub fn encodeShareUrls(allocator: std.mem.Allocator, id: i64, urls: []const []const u8) ![]u8 {
    if (urls.len == 0 or urls.len > 32) return error.InvalidShare;
    for (urls) |url| {
        if (url.len == 0 or url.len > 2048 or !std.unicode.utf8ValidateSlice(url)) return error.InvalidShare;
        if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return error.InvalidUrl;
    }
    return protocol.encodePacket(allocator, id, protocol.packet_share, .{ .urls = urls }, null, null);
}

pub fn encodeShareFile(allocator: std.mem.Allocator, id: i64, filename: []const u8, payload_size: ?i64, payload_port: u16) ![]u8 {
    const safe = try policy.sanitizeFilename(allocator, filename);
    defer allocator.free(safe);
    if (payload_port < protocol.min_payload_port or payload_port > protocol.max_payload_port) return error.InvalidPort;
    return protocol.encodePacket(allocator, id, protocol.packet_share, .{ .filename = safe }, payload_size orelse -1, payload_port);
}

test "battery connectivity ping and share models validate their packet families" {
    const testing = std.testing;
    const battery_json = "{\"id\":1,\"type\":\"kdeconnect.battery\",\"body\":{\"level\":87,\"charging\":true}}";
    var battery = try parseBattery(testing.allocator, battery_json);
    defer battery.deinit();
    try testing.expectEqual(@as(u8, 87), battery.level);
    try testing.expect(battery.charging);
    const connectivity_json = "{\"id\":2,\"type\":\"kdeconnect.connectivity_report\",\"body\":{\"cellular\":{\"type\":\"5g\",\"signal\":\"92\"}}}";
    var connectivity = try parseConnectivity(testing.allocator, connectivity_json);
    defer connectivity.deinit();
    try testing.expectEqualStrings("5g", connectivity.cellular_type);
    try testing.expectEqual(@as(?u8, 92), connectivity.signal);
    const share_json = "{\"id\":3,\"type\":\"kdeconnect.share.request\",\"body\":{\"text\":\"hello\"}}";
    var share = try parseShare(testing.allocator, share_json);
    defer share.deinit();
    try testing.expectEqualStrings("hello", share.text_value.?);
    const file_json = "{\"id\":5,\"type\":\"kdeconnect.share.request\",\"body\":{\"filename\":\"photo.jpg\"},\"payloadSize\":12,\"payloadTransferInfo\":{\"port\":1739}}";
    var file_share = try parseShare(testing.allocator, file_json);
    defer file_share.deinit();
    try testing.expectEqualStrings("photo.jpg", file_share.filename.?);
    try testing.expectEqual(@as(?u16, 1739), file_share.packet.payload_port);
    const encoded_file = try encodeShareFile(testing.allocator, 6, "note.txt", 4, 1740);
    defer testing.allocator.free(encoded_file);
    var parsed_file = try parseShare(testing.allocator, encoded_file);
    defer parsed_file.deinit();
    try testing.expectEqualStrings("note.txt", parsed_file.filename.?);
    try testing.expectEqual(@as(?i64, 4), parsed_file.packet.payload_size);
    const ping = try encodePing(testing.allocator, 4);
    defer testing.allocator.free(ping);
    var parsed_ping = try parsePing(testing.allocator, ping);
    defer parsed_ping.deinit();
}

test "share file encoding rejects traversal and invalid ports" {
    const testing = std.testing;
    try testing.expectError(error.InvalidFilename, encodeShareFile(testing.allocator, 1, "../secret", 3, protocol.min_payload_port));
    try testing.expectError(error.InvalidFilename, encodeShareFile(testing.allocator, 1, "/tmp/secret", 3, protocol.min_payload_port));
    try testing.expectError(error.InvalidPort, encodeShareFile(testing.allocator, 1, "safe.txt", 3, protocol.min_payload_port - 1));
    const unsafe = "{\"id\":2,\"type\":\"kdeconnect.share.request\",\"body\":{\"filename\":\"../secret\"}}";
    try testing.expectError(error.InvalidFilename, parseShare(testing.allocator, unsafe));
    const empty = "{\"id\":3,\"type\":\"kdeconnect.share.request\",\"body\":{}}";
    try testing.expectError(error.InvalidShare, parseShare(testing.allocator, empty));
    const too_many_json = "{\"id\":4,\"type\":\"kdeconnect.share.request\",\"body\":{\"urls\":[\"https://a\",\"https://b\",\"https://c\",\"https://d\",\"https://e\",\"https://f\",\"https://g\",\"https://h\",\"https://i\",\"https://j\",\"https://k\",\"https://l\",\"https://m\",\"https://n\",\"https://o\",\"https://p\",\"https://q\",\"https://r\",\"https://s\",\"https://t\",\"https://u\",\"https://v\",\"https://w\",\"https://x\",\"https://y\",\"https://z\",\"https://aa\",\"https://ab\",\"https://ac\",\"https://ad\",\"https://ae\",\"https://af\",\"https://ag\"]}}";
    try testing.expectError(error.InvalidShare, parseShare(testing.allocator, too_many_json));
}
