//! KDE Connect protocol v8 wire values and bounded JSON framing.
//!
//! This module is deliberately independent of GTK and GIO. Transport code owns
//! sockets; this module owns only validation and serialization.
const std = @import("std");

pub const protocol_version = 8;
pub const discovery_port = 1716;
pub const min_tcp_port = 1716;
pub const max_tcp_port = 1764;
pub const min_payload_port = 1739;
pub const max_payload_port = 1764;
pub const identity_line_bytes = 8 * 1024;
pub const max_packet_bytes = 1024 * 1024;
pub const max_json_depth = 32;
pub const max_json_items = 4096;
pub const max_text_bytes = 256 * 1024;
pub const max_payload_bytes = 1024 * 1024 * 1024;
pub const max_capabilities = 64;
pub const max_capability_bytes = 128;
pub const max_device_name_characters = 32;

pub const packet_identity = "kdeconnect.identity";
pub const packet_ping = "kdeconnect.ping";
pub const packet_pair = "kdeconnect.pair";
pub const packet_battery = "kdeconnect.battery";
pub const packet_connectivity = "kdeconnect.connectivity_report";
pub const packet_find_my_phone = "kdeconnect.findmyphone.request";
pub const packet_share = "kdeconnect.share.request";
pub const packet_notification = "kdeconnect.notification";
pub const packet_clipboard = "kdeconnect.clipboard";
pub const packet_clipboard_connect = "kdeconnect.clipboard.connect";
pub const packet_remote_command = "kdeconnect.remotecommands.request";
pub const packet_mpris = "kdeconnect.mpris.request";
pub const packet_telephony = "kdeconnect.telephony.request";
pub const packet_system_volume = "kdeconnect.systemvolume.request";

pub const Limits = struct {
    max_bytes: usize = max_packet_bytes,
    max_depth: usize = max_json_depth,
    max_items: usize = max_json_items,
    max_text_bytes: usize = max_text_bytes,
    max_payload_bytes: usize = max_payload_bytes,

    pub fn validate(self: Limits) !void {
        const hard: Limits = .{};
        inline for (@typeInfo(Limits).@"struct".field_names) |f| {
            const value = @field(self, f);
            const ceiling = @field(hard, f);
            if (value == 0 or value > ceiling) return error.InvalidLimits;
        }
    }
};

pub const DeviceType = enum {
    desktop,
    laptop,
    phone,
    tablet,
    tv,
    unknown,

    pub fn parse(value: []const u8) DeviceType {
        if (std.ascii.eqlIgnoreCase(value, "desktop")) return .desktop;
        if (std.ascii.eqlIgnoreCase(value, "laptop")) return .laptop;
        if (std.ascii.eqlIgnoreCase(value, "phone") or std.ascii.eqlIgnoreCase(value, "smartphone")) return .phone;
        if (std.ascii.eqlIgnoreCase(value, "tablet")) return .tablet;
        if (std.ascii.eqlIgnoreCase(value, "tv")) return .tv;
        return .unknown;
    }

    pub fn text(self: DeviceType) []const u8 {
        return switch (self) {
            .desktop => "desktop",
            .laptop => "laptop",
            .phone => "phone",
            .tablet => "tablet",
            .tv => "tv",
            .unknown => "unknown",
        };
    }
};

pub fn validDeviceId(value: []const u8) bool {
    if (value.len < 32 or value.len > 38) return false;
    for (value) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

pub fn validTcpPort(port: u16) bool {
    return port >= min_tcp_port and port <= max_tcp_port;
}

pub fn validPayloadPort(port: u16) bool {
    return port >= min_payload_port and port <= max_payload_port;
}

fn forbiddenDeviceNameByte(c: u8) bool {
    return switch (c) {
        '"', '\'', ',', ';', ':', '.', '!', '?', '(', ')', '[', ']', '<', '>' => true,
        else => false,
    };
}

/// Filter the protocol's punctuation and truncate by Unicode codepoint without
/// splitting UTF-8. The input must already be valid UTF-8.
pub fn sanitizeDeviceName(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (input.len > 4 * max_device_name_characters * 16) return error.DeviceNameTooLong;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var characters: usize = 0;
    var index: usize = 0;
    while (index < input.len and characters < max_device_name_characters) {
        const first = input[index];
        const sequence_len = std.unicode.utf8ByteSequenceLength(first) catch return error.InvalidUtf8;
        if (index + sequence_len > input.len) return error.InvalidUtf8;
        const sequence = input[index .. index + sequence_len];
        index += sequence_len;
        characters += 1;
        if (sequence_len == 1 and forbiddenDeviceNameByte(first)) continue;
        try result.appendSlice(allocator, sequence);
    }
    return result.toOwnedSlice(allocator);
}

pub fn hasCapability(capabilities: []const []const u8, wanted: []const u8) bool {
    for (capabilities) |capability| {
        if (std.mem.eql(u8, capability, wanted)) return true;
    }
    return false;
}

pub fn validateCapabilities(capabilities: []const []const u8) !void {
    if (capabilities.len > max_capabilities) return error.TooManyCapabilities;
    for (capabilities) |capability| {
        if (capability.len == 0 or capability.len > max_capability_bytes) return error.InvalidCapability;
        for (capability) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return error.InvalidCapability;
        }
    }
}

fn scanJson(bytes: []const u8, max_depth: usize) !void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return error.JsonTooDeep;
            },
            '}', ']' => {
                if (depth == 0) return error.InvalidJson;
                depth -= 1;
            },
            else => {},
        }
    }
    if (in_string or escaped or depth != 0) return error.InvalidJson;
}

fn validateValue(value: std.json.Value, depth: usize, limits: Limits, budget: *usize) !void {
    if (depth > limits.max_depth) return error.JsonTooDeep;
    budget.* += 1;
    if (budget.* > limits.max_items) return error.TooManyJsonItems;
    switch (value) {
        .string => |text| if (text.len > limits.max_text_bytes) return error.TextTooLong,
        .array => |array| {
            if (array.items.len > limits.max_items) return error.TooManyJsonItems;
            for (array.items) |item| try validateValue(item, depth + 1, limits, budget);
        },
        .object => |object| {
            if (object.count() > limits.max_items) return error.TooManyJsonItems;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (entry.key_ptr.*.len > limits.max_text_bytes) return error.TextTooLong;
                try validateValue(entry.value_ptr.*, depth + 1, limits, budget);
            }
        },
        else => {},
    }
}

fn parseDocument(allocator: std.mem.Allocator, bytes: []const u8, limits: Limits) !std.json.Value {
    try limits.validate();
    if (bytes.len == 0 or bytes.len > limits.max_bytes) return error.InputTooLarge;
    try scanJson(bytes, limits.max_depth);
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
        .max_value_len = limits.max_bytes,
    });
    var budget: usize = 0;
    try validateValue(value, 1, limits, &budget);
    return value;
}

fn integer(value: std.json.Value) !i64 {
    return switch (value) {
        .integer => |number| number,
        else => error.ExpectedInteger,
    };
}

/// Android serializes `targetProtocolVersion` in connection identities as a
/// decimal string, so identity fields accept either a JSON integer or a
/// decimal string containing one.
fn identityInteger(value: std.json.Value) !i64 {
    return switch (value) {
        .integer => |number| number,
        .string => |text| std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t\r\n"), 10) catch error.ExpectedInteger,
        else => error.ExpectedInteger,
    };
}

fn string(value: std.json.Value) ![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.ExpectedString,
    };
}

fn field(object: std.json.ObjectMap, name: []const u8) !std.json.Value {
    return object.get(name) orelse error.MissingField;
}

fn optionalField(object: std.json.ObjectMap, name: []const u8) ?std.json.Value {
    return object.get(name);
}

fn parseCapabilities(allocator: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array) return error.ExpectedArray;
    if (value.array.items.len > max_capabilities) return error.TooManyCapabilities;
    const result = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, 0..) |item, index| result[index] = try string(item);
    try validateCapabilities(result);
    return result;
}

pub const IdentityKind = enum { discovery, connection, full };

pub const Identity = struct {
    arena: std.heap.ArenaAllocator,
    device_id: []const u8,
    device_name: []const u8,
    device_type: DeviceType = .unknown,
    protocol_version: u32,
    tcp_port: ?u16 = null,
    target_device_id: ?[]const u8 = null,
    target_protocol_version: ?u32 = null,
    incoming_capabilities: []const []const u8 = &.{},
    outgoing_capabilities: []const []const u8 = &.{},

    pub fn deinit(self: *Identity) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Parse a plaintext discovery/connection identity or a post-TLS full identity.
/// The returned value owns its JSON arena and all sanitized strings.
pub fn parseIdentity(allocator: std.mem.Allocator, bytes: []const u8, kind: IdentityKind) !Identity {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const value = try parseDocument(a, bytes, .{ .max_bytes = identity_line_bytes, .max_depth = max_json_depth, .max_items = 256, .max_text_bytes = 4096, .max_payload_bytes = max_payload_bytes });
    if (value != .object) return error.InvalidIdentity;
    const envelope = value.object;
    const packet_type = try string(try field(envelope, "type"));
    if (!std.mem.eql(u8, packet_type, packet_identity)) return error.InvalidIdentityType;
    const body_value = try field(envelope, "body");
    if (body_value != .object) return error.InvalidIdentity;
    const object = body_value.object;
    const id = try string(try field(object, "deviceId"));
    if (!validDeviceId(id)) return error.InvalidDeviceId;
    const raw_name = try string(try field(object, "deviceName"));
    const name = try sanitizeDeviceName(a, raw_name);
    const version = try identityInteger(try field(object, "protocolVersion"));
    if (version < protocol_version) return error.ProtocolDowngrade;
    if (version != protocol_version) return error.UnsupportedProtocol;
    var result: Identity = .{
        .arena = arena,
        .device_id = id,
        .device_name = name,
        .protocol_version = @intCast(version),
    };
    if (optionalField(object, "deviceType")) |device_type| result.device_type = DeviceType.parse(try string(device_type));
    if (optionalField(object, "tcpPort")) |port_value| {
        const port = try identityInteger(port_value);
        if (port < min_tcp_port or port > max_tcp_port or port > std.math.maxInt(u16)) return error.InvalidPort;
        result.tcp_port = @intCast(port);
    }
    // Only UDP discovery carries the listener port. Real connection identity
    // packets sent by KDE Connect desktop and Android omit tcpPort.
    if (kind == .discovery and result.tcp_port == null) return error.MissingField;
    if (kind == .connection) {
        const target = try string(try field(object, "targetDeviceId"));
        if (!validDeviceId(target)) return error.InvalidDeviceId;
        const target_version = try identityInteger(try field(object, "targetProtocolVersion"));
        if (target_version < protocol_version) return error.ProtocolDowngrade;
        if (target_version != protocol_version) return error.UnsupportedProtocol;
        result.target_device_id = target;
        result.target_protocol_version = @intCast(target_version);
    }
    if (kind == .full) {
        result.incoming_capabilities = try parseCapabilities(a, try field(object, "incomingCapabilities"));
        result.outgoing_capabilities = try parseCapabilities(a, try field(object, "outgoingCapabilities"));
    }
    result.arena = arena;
    return result;
}

pub const Packet = struct {
    arena: std.heap.ArenaAllocator,
    id: i64,
    packet_type: []const u8,
    body: std.json.Value,
    payload_size: ?i64 = null,
    payload_port: ?u16 = null,

    pub fn deinit(self: *Packet) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn bodyObject(self: *const Packet) !std.json.ObjectMap {
        if (self.body != .object) return error.InvalidBody;
        return self.body.object;
    }
};

/// Decode one newline-free packet. A single trailing LF is accepted for
/// convenience, but no other framing bytes are ignored.
pub fn decodePacket(allocator: std.mem.Allocator, input: []const u8, limits: Limits) !Packet {
    const bytes = if (std.mem.endsWith(u8, input, "\n")) input[0 .. input.len - 1] else input;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const value = try parseDocument(a, bytes, limits);
    if (value != .object) return error.InvalidPacket;
    const object = value.object;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!std.mem.eql(u8, name, "id") and !std.mem.eql(u8, name, "type") and !std.mem.eql(u8, name, "body") and !std.mem.eql(u8, name, "payloadSize") and !std.mem.eql(u8, name, "payloadTransferInfo")) return error.UnknownPacketField;
    }
    const id = try integer(try field(object, "id"));
    const packet_type = try string(try field(object, "type"));
    if (packet_type.len == 0 or packet_type.len > max_capability_bytes) return error.InvalidPacketType;
    const body = try field(object, "body");
    if (body != .object) return error.InvalidBody;
    var payload_size: ?i64 = null;
    if (optionalField(object, "payloadSize")) |size_value| {
        payload_size = try integer(size_value);
        if (payload_size.? < -1 or payload_size.? > limits.max_payload_bytes) return error.InvalidPayloadSize;
    }
    var payload_port: ?u16 = null;
    if (optionalField(object, "payloadTransferInfo")) |info_value| {
        if (info_value != .object) return error.InvalidTransferInfo;
        const port = try integer(try field(info_value.object, "port"));
        if (port < min_payload_port or port > max_payload_port or port > std.math.maxInt(u16)) return error.InvalidPort;
        payload_port = @intCast(port);
    }
    if ((payload_size == null) != (payload_port == null)) return error.IncompletePayloadMetadata;
    return .{
        .arena = arena,
        .id = id,
        .packet_type = packet_type,
        .body = body,
        .payload_size = payload_size,
        .payload_port = payload_port,
    };
}

fn isEmptyStruct(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| info.field_names.len == 0,
        else => false,
    };
}

/// Serialize a compact packet with exactly one terminating LF.
pub fn encodePacket(allocator: std.mem.Allocator, id: i64, packet_type: []const u8, body: anytype, payload_size: ?i64, payload_port: ?u16) ![]u8 {
    if (comptime isEmptyStruct(@TypeOf(body))) {
        var object = try std.json.ObjectMap.init(allocator, &.{}, &.{});
        defer object.deinit(allocator);
        return encodePacketImpl(allocator, id, packet_type, std.json.Value{ .object = object }, payload_size, payload_port);
    }
    return encodePacketImpl(allocator, id, packet_type, body, payload_size, payload_port);
}

fn encodePacketImpl(allocator: std.mem.Allocator, id: i64, packet_type: []const u8, body: anytype, payload_size: ?i64, payload_port: ?u16) ![]u8 {
    if (packet_type.len == 0 or packet_type.len > max_capability_bytes) return error.InvalidPacketType;
    if ((payload_size == null) != (payload_port == null)) return error.IncompletePayloadMetadata;
    if (payload_size) |size| if (size < -1 or size > max_payload_bytes) return error.InvalidPayloadSize;
    if (payload_port) |port| if (!validPayloadPort(port)) return error.InvalidPort;
    const Transfer = struct { port: u16 };
    const Envelope = struct {
        id: i64,
        type: []const u8,
        body: @TypeOf(body),
        payloadSize: ?i64 = null,
        payloadTransferInfo: ?Transfer = null,
    };
    const envelope: Envelope = .{
        .id = id,
        .type = packet_type,
        .body = body,
        .payloadSize = payload_size,
        .payloadTransferInfo = if (payload_port) |port| .{ .port = port } else null,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, envelope, .{ .emit_null_optional_fields = false });
    defer allocator.free(json);
    return std.mem.concat(allocator, u8, &.{ json, "\n" });
}

fn identityEnvelope(allocator: std.mem.Allocator, id: i64, body: anytype) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(allocator, .{
        .id = id,
        .type = packet_identity,
        .body = body,
    }, .{});
    defer allocator.free(json);
    return std.mem.concat(allocator, u8, &.{ json, "\n" });
}

/// Serialize a complete `kdeconnect.identity` NetworkPacket envelope.
pub fn encodeIdentity(allocator: std.mem.Allocator, kind: IdentityKind, id: i64, value: anytype) ![]u8 {
    switch (kind) {
        .discovery => {
            const body = .{
                .deviceId = value.device_id,
                .deviceName = value.device_name,
                .deviceType = value.device_type.text(),
                .protocolVersion = value.protocol_version,
                .tcpPort = value.tcp_port orelse return error.MissingField,
                .incomingCapabilities = value.incoming_capabilities,
                .outgoingCapabilities = value.outgoing_capabilities,
            };
            return identityEnvelope(allocator, id, body);
        },
        .connection => {
            const body = .{
                .deviceId = value.device_id,
                .deviceName = value.device_name,
                .protocolVersion = value.protocol_version,
                .targetDeviceId = value.target_device_id orelse return error.MissingField,
                .targetProtocolVersion = value.target_protocol_version orelse return error.MissingField,
            };
            return identityEnvelope(allocator, id, body);
        },
        .full => {
            const body = .{
                .deviceId = value.device_id,
                .deviceName = value.device_name,
                .deviceType = value.device_type.text(),
                .protocolVersion = value.protocol_version,
                .incomingCapabilities = value.incoming_capabilities,
                .outgoingCapabilities = value.outgoing_capabilities,
            };
            return identityEnvelope(allocator, id, body);
        },
    }
}

/// Incremental LF framing. A failed stream remains poisoned until reset.
pub const Framer = struct {
    allocator: std.mem.Allocator,
    limit: usize,
    buffer: std.ArrayList(u8) = .empty,
    failed: bool = false,
    delivered: bool = false,

    pub const Read = struct { consumed: usize, frame: ?[]const u8 };

    pub fn init(allocator: std.mem.Allocator, limit: usize) !Framer {
        if (limit == 0 or limit > max_packet_bytes) return error.InvalidLimits;
        return .{ .allocator = allocator, .limit = limit };
    }

    pub fn deinit(self: *Framer) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn reset(self: *Framer) void {
        self.buffer.clearRetainingCapacity();
        self.failed = false;
        self.delivered = false;
    }

    pub fn push(self: *Framer, input: []const u8) !Read {
        if (self.failed) return error.FailedStream;
        errdefer self.failed = true;
        if (self.delivered) {
            self.buffer.clearRetainingCapacity();
            self.delivered = false;
        }
        const end = std.mem.indexOfScalar(u8, input, '\n');
        const count = end orelse input.len;
        if (self.buffer.items.len > self.limit or count > self.limit - self.buffer.items.len) return error.FrameTooLarge;
        try self.buffer.appendSlice(self.allocator, input[0..count]);
        if (end != null) {
            if (self.buffer.items.len == 0) return error.EmptyFrame;
            if (!std.unicode.utf8ValidateSlice(self.buffer.items)) return error.InvalidUtf8;
            self.delivered = true;
            return .{ .consumed = count + 1, .frame = self.buffer.items };
        }
        return .{ .consumed = count, .frame = null };
    }

    pub fn finish(self: *Framer) !void {
        if (self.failed) return error.FailedStream;
        if (!self.delivered and self.buffer.items.len != 0) {
            self.failed = true;
            return error.TruncatedFrame;
        }
    }
};

test "device identity validation and UTF-8 name filtering" {
    const testing = std.testing;
    try testing.expect(validDeviceId("abcdefghijklmnopqrstuvwxyzABCDEF12"));
    try testing.expect(!validDeviceId("short"));
    try testing.expect(!validDeviceId("abcdefghijklmnopqrstuvwxyzABCDEF1!"));
    const name = try sanitizeDeviceName(testing.allocator, "  Phone: [Test]!  ");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("  Phone Test  ", name);
    const long = try sanitizeDeviceName(testing.allocator, "ééééééééééééééééééééééééééééééééé");
    defer testing.allocator.free(long);
    try testing.expect(std.unicode.utf8ValidateSlice(long));
    try testing.expectEqual(@as(usize, 64), long.len);
}

test "packet round trip enforces envelope and payload metadata" {
    const testing = std.testing;
    const Body = struct { value: []const u8, count: u32 };
    const encoded = try encodePacket(testing.allocator, 1234, packet_ping, Body{ .value = "hello", .count = 2 }, null, null);
    defer testing.allocator.free(encoded);
    try testing.expect(std.mem.endsWith(u8, encoded, "\n"));
    var packet = try decodePacket(testing.allocator, encoded, .{});
    defer packet.deinit();
    try testing.expectEqual(@as(i64, 1234), packet.id);
    try testing.expectEqualStrings(packet_ping, packet.packet_type);
    const body = try packet.bodyObject();
    try testing.expectEqualStrings("hello", try string(try field(body, "value")));
    const payload = try encodePacket(testing.allocator, 1, packet_share, Body{ .value = "x", .count = 1 }, 10, 1739);
    defer testing.allocator.free(payload);
    var with_payload = try decodePacket(testing.allocator, payload, .{});
    defer with_payload.deinit();
    try testing.expectEqual(@as(?i64, 10), with_payload.payload_size);
    try testing.expectEqual(@as(?u16, 1739), with_payload.payload_port);
    try testing.expectError(error.IncompletePayloadMetadata, decodePacket(testing.allocator, "{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{},\"payloadSize\":2}", .{}));
    const downgrade = "{\"id\":1,\"type\":\"kdeconnect.identity\",\"body\":{\"deviceId\":\"abcdefghijklmnopqrstuvwxyzABCDEF12\",\"deviceName\":\"Phone\",\"protocolVersion\":7,\"tcpPort\":1716}}";
    try testing.expectError(error.ProtocolDowngrade, parseIdentity(testing.allocator, downgrade, .discovery));
    try testing.expectError(error.InvalidIdentityType, parseIdentity(testing.allocator, "{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{}}", .discovery));
    try testing.expectError(error.MissingField, parseIdentity(testing.allocator, "{\"id\":1,\"type\":\"kdeconnect.identity\"}", .discovery));
}

test "identity parser validates enveloped full and connection identities" {
    const testing = std.testing;
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    const full = try std.fmt.allocPrint(testing.allocator, "{{\"id\":10,\"type\":\"kdeconnect.identity\",\"body\":{{\"deviceId\":\"{s}\",\"deviceName\":\"Phone\",\"deviceType\":\"smartphone\",\"protocolVersion\":8,\"incomingCapabilities\":[\"kdeconnect.ping\"],\"outgoingCapabilities\":[]}}}}", .{id});
    defer testing.allocator.free(full);
    var identity = try parseIdentity(testing.allocator, full, .full);
    defer identity.deinit();
    try testing.expectEqual(DeviceType.phone, identity.device_type);
    try testing.expect(hasCapability(identity.incoming_capabilities, packet_ping));
    // Android and KDE Connect desktop omit tcpPort from connection identities.
    const connection = try std.fmt.allocPrint(testing.allocator, "{{\"id\":11,\"type\":\"kdeconnect.identity\",\"body\":{{\"deviceId\":\"{s}\",\"deviceName\":\"Phone\",\"protocolVersion\":8,\"targetDeviceId\":\"{s}\",\"targetProtocolVersion\":8}}}}", .{ id, id });
    defer testing.allocator.free(connection);
    var target = try parseIdentity(testing.allocator, connection, .connection);
    defer target.deinit();
    try testing.expectEqualStrings(id, target.target_device_id.?);
    try testing.expect(target.tcp_port == null);
    // KDE Connect Android writes targetProtocolVersion as a JSON string.
    const android_connection = try std.fmt.allocPrint(testing.allocator, "{{\"id\":12,\"type\":\"kdeconnect.identity\",\"body\":{{\"deviceId\":\"{s}\",\"deviceName\":\"Phone\",\"protocolVersion\":8,\"targetDeviceId\":\"{s}\",\"targetProtocolVersion\":\"8\"}}}}", .{ id, id });
    defer testing.allocator.free(android_connection);
    var android_target = try parseIdentity(testing.allocator, android_connection, .connection);
    defer android_target.deinit();
    try testing.expectEqualStrings(id, android_target.target_device_id.?);
    try testing.expectEqual(@as(?u32, protocol_version), android_target.target_protocol_version);
}

test "identity encoder wraps every kind in a kdeconnect identity envelope" {
    const testing = std.testing;
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    const view = .{
        .device_id = id,
        .device_name = "Pearl",
        .device_type = DeviceType.desktop,
        .protocol_version = protocol_version,
        .tcp_port = @as(?u16, 1716),
        .target_device_id = @as(?[]const u8, id),
        .target_protocol_version = @as(?u32, protocol_version),
        .incoming_capabilities = @as([]const []const u8, &.{packet_ping}),
        .outgoing_capabilities = @as([]const []const u8, &.{packet_ping}),
    };
    inline for ([_]IdentityKind{ .discovery, .connection, .full }) |kind| {
        const encoded = try encodeIdentity(testing.allocator, kind, 77, view);
        defer testing.allocator.free(encoded);
        try testing.expect(std.mem.endsWith(u8, encoded, "\n"));
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const parsed = try parseDocument(arena.allocator(), encoded[0 .. encoded.len - 1], .{});
        switch (parsed) {
            .object => |envelope| {
                try testing.expectEqual(@as(i64, 77), try integer(try field(envelope, "id")));
                try testing.expectEqualStrings(packet_identity, try string(try field(envelope, "type")));
                const body = try field(envelope, "body");
                try testing.expect(body == .object);
                try testing.expectEqualStrings("Pearl", try string(try field(body.object, "deviceName")));
            },
            else => return error.ExpectedObject,
        }
        var identity = try parseIdentity(testing.allocator, encoded, kind);
        defer identity.deinit();
        try testing.expectEqualStrings(id, identity.device_id);
        try testing.expectEqualStrings("Pearl", identity.device_name);
    }
}

test "framer bounds lines and detects truncation" {
    const testing = std.testing;
    var framer = try Framer.init(testing.allocator, 16);
    defer framer.deinit();
    const first = try framer.push("abc");
    try testing.expectEqual(@as(usize, 3), first.consumed);
    try testing.expect(first.frame == null);
    const second = try framer.push("def\nrest");
    try testing.expectEqualStrings("abcdef", second.frame.?);
    try testing.expectEqual(@as(usize, 4), second.consumed);
    _ = try framer.push("partial");
    try testing.expectError(error.TruncatedFrame, framer.finish());
    framer.reset();
    try testing.expectError(error.FrameTooLarge, framer.push("12345678901234567\n"));
}

test "JSON depth item and text limits are checked before use" {
    const testing = std.testing;
    try testing.expectError(error.JsonTooDeep, decodePacket(testing.allocator, "{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{\"x\":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}}", .{ .max_depth = 4 }));
    try testing.expectError(error.InputTooLarge, decodePacket(testing.allocator, "{}", .{ .max_bytes = 1 }));
}

test "packet envelope rejects unknown fields and invalid payload metadata" {
    const testing = std.testing;
    const unknown = "{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{},\"extra\":true}";
    try testing.expectError(error.UnknownPacketField, decodePacket(testing.allocator, unknown, .{}));
    const negative_size = "{\"id\":1,\"type\":\"kdeconnect.share.request\",\"body\":{},\"payloadSize\":-2,\"payloadTransferInfo\":{\"port\":1739}}";
    try testing.expectError(error.InvalidPayloadSize, decodePacket(testing.allocator, negative_size, .{}));
    const bad_port = "{\"id\":1,\"type\":\"kdeconnect.share.request\",\"body\":{},\"payloadSize\":1,\"payloadTransferInfo\":{\"port\":1700}}";
    try testing.expectError(error.InvalidPort, decodePacket(testing.allocator, bad_port, .{}));
    const encoded = try encodePacket(testing.allocator, 1, packet_ping, .{}, null, null);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings("{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{}}\n", encoded);
    try testing.expectEqualStrings("kdeconnect.clipboard", packet_clipboard);
    try testing.expectEqualStrings("kdeconnect.clipboard.connect", packet_clipboard_connect);
}
