//! Bounded per-device lifecycle and presentation state.
const std = @import("std");
const protocol = @import("protocol.zig");
const cert = @import("cert.zig");
const pairing = @import("pairing.zig");
const registry = @import("plugins/registry.zig");

pub fn Text(comptime maximum: usize) type {
    return struct {
        storage: [maximum]u8 = @splat(0),
        len: usize = 0,
        const Self = @This();
        pub fn init(value: []const u8) !Self {
            if (value.len > maximum or !std.unicode.utf8ValidateSlice(value)) return error.TextTooLong;
            var result: Self = .{};
            @memcpy(result.storage[0..value.len], value);
            result.len = value.len;
            return result;
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.storage[0..self.len];
        }
    };
}

pub const State = enum { disconnected, connecting, connected, pairing, @"unreachable", conflict };
pub const CellularType = enum { unknown, mobile_2g, mobile_3g, mobile_4g, mobile_5g, wifi, ethernet };

pub fn cellularType(value: []const u8) CellularType {
    if (std.ascii.eqlIgnoreCase(value, "2g")) return .mobile_2g;
    if (std.ascii.eqlIgnoreCase(value, "3g")) return .mobile_3g;
    if (std.ascii.eqlIgnoreCase(value, "4g") or std.ascii.eqlIgnoreCase(value, "lte")) return .mobile_4g;
    if (std.ascii.eqlIgnoreCase(value, "5g")) return .mobile_5g;
    if (std.ascii.eqlIgnoreCase(value, "wifi") or std.ascii.eqlIgnoreCase(value, "wi-fi")) return .wifi;
    if (std.ascii.eqlIgnoreCase(value, "ethernet")) return .ethernet;
    return .unknown;
}

pub const Device = struct {
    id: Text(38) = .{},
    name: Text(256) = .{},
    device_type: protocol.DeviceType = .unknown,
    state: State = .disconnected,
    paired: bool = false,
    reachable: bool = false,
    battery: ?u8 = null,
    charging: bool = false,
    cellular_type: CellularType = .unknown,
    signal: ?u8 = null,
    supported: u128 = 0,
    enabled: u128 = 0,
    capabilities_initialized: bool = false,
    /// Whether this link has asked the phone to start pushing SMS updates.
    /// Reset on disconnect so the request is re-sent after reconnecting.
    sms_sync_requested: bool = false,
    generation: u64 = 0,
    pairing_state: pairing.Pairing = .{},
    /// Heap-owned certificate observed on the current link, allocated only
    /// while an unpaired device could be paired. Paired devices compare against
    /// the certificate pinned in pairing_state instead of keeping a duplicate.
    peer_certificate: ?*cert.Certificate = null,

    pub fn setPeerCertificate(self: *Device, allocator: std.mem.Allocator, certificate: *const cert.Certificate) !void {
        const owned = try allocator.create(cert.Certificate);
        errdefer allocator.destroy(owned);
        owned.* = certificate.*;
        self.clearPeerCertificate(allocator);
        self.peer_certificate = owned;
    }

    pub fn clearPeerCertificate(self: *Device, allocator: std.mem.Allocator) void {
        if (self.peer_certificate) |certificate| allocator.destroy(certificate);
        self.peer_certificate = null;
    }

    pub fn deinit(self: *Device, allocator: std.mem.Allocator) void {
        self.clearPeerCertificate(allocator);
        self.pairing_state.deinit(allocator);
        self.* = .{};
    }

    pub fn updateDiscovery(self: *Device, identity: *const protocol.Identity) !void {
        self.id = try Text(38).init(identity.device_id);
        self.name = try Text(256).init(identity.device_name);
        self.device_type = identity.device_type;
        self.generation +|= 1;
    }

    pub fn updateIdentity(self: *Device, identity: *const protocol.Identity) !void {
        self.id = try Text(38).init(identity.device_id);
        self.name = try Text(256).init(identity.device_name);
        self.device_type = identity.device_type;
        self.supported = registry.maskFor(identity.incoming_capabilities);
        if (!self.capabilities_initialized) {
            self.enabled = self.supported;
            self.capabilities_initialized = true;
        } else self.enabled &= self.supported;
        self.generation +|= 1;
    }

    pub fn setBattery(self: *Device, level: u8, charging: bool) !void {
        if (level > 100) return error.InvalidBattery;
        self.battery = level;
        self.charging = charging;
    }

    pub fn setConnectivity(self: *Device, kind: CellularType, signal: ?u8) !void {
        if (signal) |value| if (value > 100) return error.InvalidSignal;
        self.cellular_type = kind;
        self.signal = signal;
    }

    pub fn setEnabled(self: *Device, plugin: registry.Plugin, enabled: bool) void {
        if (enabled) self.enabled |= registry.bit(plugin) else self.enabled &= ~registry.bit(plugin);
    }

    pub fn canSend(self: *const Device, locked: bool) bool {
        return !locked and self.paired and self.reachable and self.state == .connected;
    }

    pub fn pluginEnabled(self: *const Device, plugin: registry.Plugin) bool {
        return (self.enabled & registry.bit(plugin)) != 0;
    }
};

pub const List = struct {
    pub const max_devices = 32;
    entries: [max_devices]*Device = undefined,
    count: usize = 0,
    truncated: bool = false,

    pub fn items(self: *const List) []const *Device {
        return self.entries[0..self.count];
    }

    pub fn find(self: *List, id: []const u8) ?*Device {
        for (self.items()) |device| if (std.mem.eql(u8, device.id.slice(), id)) return device;
        return null;
    }

    pub fn findConst(self: *const List, id: []const u8) ?*const Device {
        for (self.items()) |device| if (std.mem.eql(u8, device.id.slice(), id)) return device;
        return null;
    }

    /// Allocate a device slot on demand. Only actual devices pay for a Device.
    pub fn allocate(self: *List, allocator: std.mem.Allocator) !*Device {
        if (self.count == self.entries.len) {
            self.truncated = true;
            return error.TooManyDevices;
        }
        const device = try allocator.create(Device);
        device.* = .{};
        self.entries[self.count] = device;
        self.count += 1;
        return device;
    }

    pub fn removeLast(self: *List, allocator: std.mem.Allocator) void {
        if (self.count == 0) return;
        self.count -= 1;
        const device = self.entries[self.count];
        self.entries[self.count] = undefined;
        device.deinit(allocator);
        allocator.destroy(device);
    }

    pub fn upsertDiscovery(self: *List, allocator: std.mem.Allocator, identity: *const protocol.Identity) !*Device {
        if (self.find(identity.device_id)) |device| {
            try device.updateDiscovery(identity);
            return device;
        }
        const device = try self.allocate(allocator);
        errdefer self.removeLast(allocator);
        try device.updateDiscovery(identity);
        return device;
    }

    pub fn upsert(self: *List, allocator: std.mem.Allocator, identity: *const protocol.Identity) !*Device {
        if (self.find(identity.device_id)) |device| {
            try device.updateIdentity(identity);
            return device;
        }
        const device = try self.allocate(allocator);
        errdefer self.removeLast(allocator);
        try device.updateIdentity(identity);
        return device;
    }

    pub fn remove(self: *List, allocator: std.mem.Allocator, id: []const u8) bool {
        for (self.items(), 0..) |device, index| {
            if (!std.mem.eql(u8, device.id.slice(), id)) continue;
            const last = self.count - 1;
            if (index != last) self.entries[index] = self.entries[last];
            self.entries[last] = undefined;
            self.count = last;
            device.deinit(allocator);
            allocator.destroy(device);
            return true;
        }
        return false;
    }

    pub fn clear(self: *List, allocator: std.mem.Allocator) void {
        while (self.count > 0) self.removeLast(allocator);
        self.truncated = false;
    }
};

test "device and certificate state remain small enough for lazy allocation" {
    const testing = std.testing;
    try testing.expect(@sizeOf(Device) < 2048);
    try testing.expect(@sizeOf(cert.Certificate) <= 5 * 1024);
}

test "device state gates sends and tracks bounded battery and signal" {
    const testing = std.testing;
    var device: Device = .{};
    defer device.deinit(testing.allocator);
    device.paired = true;
    device.reachable = true;
    device.state = .connected;
    try device.setBattery(100, true);
    try device.setConnectivity(.mobile_5g, 90);
    try testing.expect(device.canSend(false));
    try testing.expect(!device.canSend(true));
    try testing.expectError(error.InvalidBattery, device.setBattery(101, false));
    try testing.expectError(error.InvalidSignal, device.setConnectivity(.wifi, 101));
    device.setEnabled(.sms, false);
    try testing.expect(!device.pluginEnabled(.sms));
}

test "device list frees owned certificates when removed" {
    const testing = std.testing;
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    const identity = try cert.generateDeterministic(@splat(8), id);
    var list: List = .{};
    defer list.clear(testing.allocator);
    const device = try list.allocate(testing.allocator);
    device.id = try Text(38).init(id);
    try device.setPeerCertificate(testing.allocator, &identity.certificate);
    try device.pairing_state.restore(testing.allocator, &identity.certificate);
    try testing.expect(list.remove(testing.allocator, id));
    try testing.expectEqual(@as(usize, 0), list.count);
}

test "device list deduplicates identities and bounds capacity" {
    const testing = std.testing;
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    const json = "{\"id\":1,\"type\":\"kdeconnect.identity\",\"body\":{\"deviceId\":\"" ++ id ++ "\",\"deviceName\":\"Phone\",\"deviceType\":\"phone\",\"protocolVersion\":8,\"incomingCapabilities\":[\"kdeconnect.ping\"],\"outgoingCapabilities\":[]}}";
    var identity = try protocol.parseIdentity(testing.allocator, json, .full);
    defer identity.deinit();
    var list: List = .{};
    defer list.clear(testing.allocator);
    const first = try list.upsert(testing.allocator, &identity);
    try testing.expectEqual(@as(usize, 1), list.count);
    const second = try list.upsert(testing.allocator, &identity);
    try testing.expect(first == second);
    try testing.expectEqual(@as(usize, 1), list.count);
    try testing.expect((second.supported & @import("plugins/registry.zig").bit(.ping)) != 0);
    try testing.expect(list.remove(testing.allocator, id));
    try testing.expectEqual(@as(usize, 0), list.count);
}
