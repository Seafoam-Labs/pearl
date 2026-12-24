//! Bounded per-device lifecycle and presentation state.
const std = @import("std");
const protocol = @import("protocol.zig");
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
    generation: u64 = 0,
    pairing_state: pairing.Pairing = .{},
    /// Certificate observed on the current link; only used for pairing while
    /// the device is not pinned.
    peer_certificate: ?@import("cert.zig").Certificate = null,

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
    devices: [32]Device = undefined,
    count: usize = 0,
    truncated: bool = false,

    pub fn find(self: *List, id: []const u8) ?*Device {
        for (self.devices[0..self.count]) |*device| if (std.mem.eql(u8, device.id.slice(), id)) return device;
        return null;
    }

    pub fn findConst(self: *const List, id: []const u8) ?*const Device {
        for (self.devices[0..self.count]) |*device| if (std.mem.eql(u8, device.id.slice(), id)) return device;
        return null;
    }

    pub fn upsertDiscovery(self: *List, identity: *const protocol.Identity) !*Device {
        if (self.find(identity.device_id)) |device| {
            try device.updateDiscovery(identity);
            return device;
        }
        if (self.count == self.devices.len) {
            self.truncated = true;
            return error.TooManyDevices;
        }
        const device = &self.devices[self.count];
        device.* = .{};
        try device.updateDiscovery(identity);
        self.count += 1;
        return device;
    }

    pub fn upsert(self: *List, identity: *const protocol.Identity) !*Device {
        if (self.find(identity.device_id)) |device| {
            try device.updateIdentity(identity);
            return device;
        }
        if (self.count == self.devices.len) {
            self.truncated = true;
            return error.TooManyDevices;
        }
        const device = &self.devices[self.count];
        device.* = .{};
        try device.updateIdentity(identity);
        self.count += 1;
        return device;
    }

    pub fn remove(self: *List, id: []const u8) bool {
        for (self.devices[0..self.count], 0..) |*device, index| {
            if (!std.mem.eql(u8, device.id.slice(), id)) continue;
            const last = self.count - 1;
            if (index != last) self.devices[index] = self.devices[last];
            self.devices[last] = .{};
            self.count -= 1;
            return true;
        }
        return false;
    }
};

test "device state gates sends and tracks bounded battery and signal" {
    const testing = std.testing;
    var device: Device = .{};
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

test "device list deduplicates identities and bounds capacity" {
    const testing = std.testing;
    const id = "abcdefghijklmnopqrstuvwxyzABCDEF12";
    const json = "{\"deviceId\":\"" ++ id ++ "\",\"deviceName\":\"Phone\",\"deviceType\":\"phone\",\"protocolVersion\":8,\"incomingCapabilities\":[\"kdeconnect.ping\"],\"outgoingCapabilities\":[]}";
    var identity = try protocol.parseIdentity(testing.allocator, json, .full);
    defer identity.deinit();
    var list: List = .{};
    const first = try list.upsert(&identity);
    try testing.expectEqual(@as(usize, 1), list.count);
    const second = try list.upsert(&identity);
    try testing.expect(first == second);
    try testing.expectEqual(@as(usize, 1), list.count);
    try testing.expect((second.supported & @import("plugins/registry.zig").bit(.ping)) != 0);
    try testing.expect(list.remove(id));
    try testing.expectEqual(@as(usize, 0), list.count);
}
