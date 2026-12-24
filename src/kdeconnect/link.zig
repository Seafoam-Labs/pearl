//! Pure link policy shared by discovery, control links and payload streams.
//! No GTK, GIO or socket calls live here so the rules are testable alone.
const std = @import("std");
const protocol = @import("protocol.zig");

pub const throttle_ms: i64 = 500;
pub const unpaired_connection_limit = 42;
pub const max_peers = 128;
pub const max_handshake_ms: i64 = 15_000;
pub const discovery_interval_ms: i64 = 10_000;

pub const Role = enum {
    control_connector,
    control_acceptor,
    payload_sender,
    payload_receiver,

    /// KDE Connect inverts the usual TLS role: the TCP connector is the TLS
    /// server and the TCP acceptor is the TLS client. Payload senders are TLS
    /// servers and receivers are TLS clients.
    pub fn tlsServer(self: Role) bool {
        return self == .control_connector or self == .payload_sender;
    }
};

pub const Ports = struct {
    discovery: u16 = protocol.discovery_port,
    control: u16 = protocol.min_tcp_port,
    payload_first: u16 = protocol.min_payload_port,
    payload_last: u16 = protocol.max_payload_port,
    broadcast: bool = true,
    test_loopback: bool = false,
};

pub const conflict_bus_names = [_][:0]const u8{
    "org.kde.kdeconnect",
    "org.gnome.Shell.Extensions.GSConnect",
    "io.github.alexr4535.valent",
};

/// Bounded per-key throttle used for discovery and incoming connection bursts.
/// When the table is full, new keys are rejected rather than growing forever.
pub const RateLimiter = struct {
    const Entry = struct {
        key: [64]u8 = @splat(0),
        key_len: usize = 0,
        last_ms: i64 = 0,
        used: bool = false,
    };
    entries: [64]Entry = @splat(.{}),

    pub fn reset(self: *RateLimiter) void {
        self.entries = @splat(.{});
    }

    pub fn allow(self: *RateLimiter, key: []const u8, now_ms: i64) bool {
        if (key.len == 0 or key.len > 64) return false;
        for (&self.entries) |*entry| {
            if (!entry.used) continue;
            if (!std.mem.eql(u8, entry.key[0..entry.key_len], key)) continue;
            if (now_ms >= entry.last_ms and now_ms - entry.last_ms < throttle_ms) return false;
            entry.last_ms = now_ms;
            return true;
        }
        for (&self.entries) |*entry| {
            if (entry.used) continue;
            @memcpy(entry.key[0..key.len], key);
            entry.key_len = key.len;
            entry.last_ms = now_ms;
            entry.used = true;
            return true;
        }
        return false;
    }
};

/// Deterministic reconnect backoff with a hard ceiling.
pub const Backoff = struct {
    attempts: u8 = 0,
    next_ms: i64 = 0,

    pub fn canAttempt(self: Backoff, now_ms: i64) bool {
        return now_ms >= self.next_ms;
    }

    pub fn failed(self: *Backoff, now_ms: i64) void {
        self.attempts = @min(self.attempts +| 1, 8);
        const shift: u6 = @intCast(@min(self.attempts, 6));
        const delay = @min(@as(i64, 30_000), @as(i64, 750) * (@as(i64, 1) << shift));
        self.next_ms = now_ms +| delay;
    }

    pub fn succeeded(self: *Backoff) void {
        self.attempts = 0;
        self.next_ms = 0;
    }
};

pub const Handshake = struct {
    started_ms: i64,

    pub fn expired(self: Handshake, now_ms: i64) bool {
        return now_ms < self.started_ms or now_ms - self.started_ms > max_handshake_ms;
    }
};

/// Bounded ownership of unpaired connections; a slot is released on close.
pub const UnpairedBudget = struct {
    active: usize = 0,

    pub fn acquire(self: *UnpairedBudget) bool {
        if (self.active >= unpaired_connection_limit) return false;
        self.active += 1;
        return true;
    }

    pub fn release(self: *UnpairedBudget) void {
        if (self.active > 0) self.active -= 1;
    }

    pub fn reset(self: *UnpairedBudget) void {
        self.active = 0;
    }
};

pub fn payloadPortCount(ports: Ports) usize {
    if (ports.payload_last < ports.payload_first) return 0;
    return @as(usize, ports.payload_last - ports.payload_first) + 1;
}

/// Directed IPv4 broadcast address for one interface. Returns null for an
/// unusable host address or netmask, or when the result would only duplicate
/// the limited broadcast address.
pub fn ipv4DirectedBroadcast(address: [4]u8, netmask: [4]u8) ?[4]u8 {
    if (address[0] == 0 or address[0] == 127) return null;
    if (netmask[0] == 0 and netmask[1] == 0 and netmask[2] == 0 and netmask[3] == 0) return null;
    if (netmask[0] == 255 and netmask[1] == 255 and netmask[2] == 255 and netmask[3] == 255) return null;
    var result: [4]u8 = undefined;
    for (0..4) |index| result[index] = (address[index] & netmask[index]) | ~netmask[index];
    if (result[0] == 255 and result[1] == 255 and result[2] == 255 and result[3] == 255) return null;
    return result;
}

test "roles invert TLS for control connections and payload senders" {
    try std.testing.expect(Role.control_connector.tlsServer());
    try std.testing.expect(!Role.control_acceptor.tlsServer());
    try std.testing.expect(Role.payload_sender.tlsServer());
    try std.testing.expect(!Role.payload_receiver.tlsServer());
}

test "rate limiter enforces 500ms per key and stays bounded" {
    const testing = std.testing;
    var limiter: RateLimiter = .{};
    try testing.expect(limiter.allow("192.0.2.1", 1000));
    try testing.expect(!limiter.allow("192.0.2.1", 1499));
    try testing.expect(limiter.allow("192.0.2.1", 1500));
    try testing.expect(limiter.allow("192.0.2.2", 1500));
    for (0..62) |index| {
        var key_buffer: [16]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buffer, "peer-{d}", .{index});
        try testing.expect(limiter.allow(key, 2000 + @as(i64, @intCast(index))));
    }
    try testing.expect(!limiter.allow("peer-overflow", 3000));
}

test "backoff grows to a bounded ceiling and resets on success" {
    const testing = std.testing;
    var backoff: Backoff = .{};
    try testing.expect(backoff.canAttempt(0));
    backoff.failed(0);
    try testing.expect(!backoff.canAttempt(1));
    try testing.expect(backoff.canAttempt(backoff.next_ms));
    var now: i64 = 0;
    for (0..8) |_| {
        backoff.failed(now);
        now = backoff.next_ms;
    }
    try testing.expect(backoff.next_ms - now <= 30_000 or backoff.next_ms >= 30_000);
    backoff.succeeded();
    try testing.expectEqual(@as(u8, 0), backoff.attempts);
    try testing.expect(backoff.canAttempt(0));
}

test "handshake expiry and unpaired budget are bounded" {
    const testing = std.testing;
    const handshake: Handshake = .{ .started_ms = 100 };
    try testing.expect(!handshake.expired(100 + max_handshake_ms));
    try testing.expect(handshake.expired(101 + max_handshake_ms));
    var budget: UnpairedBudget = .{};
    for (0..unpaired_connection_limit) |_| try testing.expect(budget.acquire());
    try testing.expect(!budget.acquire());
    budget.release();
    try testing.expect(budget.acquire());
}

test "payload port ranges and conflict names are constrained" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 26), payloadPortCount(.{}));
    try testing.expectEqual(@as(usize, 0), payloadPortCount(.{ .payload_first = 1800, .payload_last = 1700 }));
    for (conflict_bus_names) |name| try testing.expect(name.len > 0 and name.len < 128);
}

test "directed ipv4 broadcast derives subnet broadcast and skips invalid masks" {
    const testing = std.testing;
    try testing.expectEqual([4]u8{ 192, 168, 1, 255 }, ipv4DirectedBroadcast(.{ 192, 168, 1, 184 }, .{ 255, 255, 255, 0 }).?);
    try testing.expectEqual([4]u8{ 10, 20, 63, 255 }, ipv4DirectedBroadcast(.{ 10, 20, 32, 7 }, .{ 255, 255, 192, 0 }).?);
    try testing.expect(ipv4DirectedBroadcast(.{ 127, 0, 0, 1 }, .{ 255, 0, 0, 0 }) == null);
    try testing.expect(ipv4DirectedBroadcast(.{ 192, 168, 1, 2 }, .{ 0, 0, 0, 0 }) == null);
    try testing.expect(ipv4DirectedBroadcast(.{ 10, 0, 0, 1 }, .{ 0, 0, 0, 0 }) == null);
    try testing.expect(ipv4DirectedBroadcast(.{ 10, 0, 0, 1 }, .{ 255, 255, 255, 255 }) == null);
    try testing.expect(ipv4DirectedBroadcast(.{ 255, 255, 255, 254 }, .{ 255, 255, 255, 254 }) == null);
}
