//! Pure KDE Connect pairing state machine.
//!
//! Network transport and UI decide when to call these methods. No method in
//! this file auto-accepts a request or trusts a certificate implicitly.
const std = @import("std");
const cert = @import("cert.zig");

pub const pairing_timeout_seconds: i64 = 30;
pub const max_timestamp_skew_seconds: i64 = 1800;
pub const verification_key_len = cert.verification_key_len;

pub const State = enum {
    unpaired,
    requested,
    requested_by_peer,
    paired,
};

pub const Request = struct {
    serial: u64,
    timestamp: i64,
    verification_key: [verification_key_len]u8,
};

pub fn validateTimestamp(timestamp: i64, now: i64) !void {
    const difference = if (timestamp >= now)
        timestamp -| now
    else
        now -| timestamp;
    if (difference > max_timestamp_skew_seconds) return error.TimestampSkew;
}

fn nextSerial(current: u64) !u64 {
    if (current == std.math.maxInt(u64)) return error.SerialExhausted;
    return current + 1;
}

pub const Pairing = struct {
    state: State = .unpaired,
    serial: u64 = 0,
    /// Peer-supplied timestamp used only for verification-key derivation.
    timestamp: i64 = 0,
    /// Local receipt time used for the 30-second pairing timeout.
    started: i64 = 0,
    verification_key: [verification_key_len]u8 = @splat(0),
    /// Heap-owned certificate for an in-flight pairing request.
    peer_certificate: ?*cert.Certificate = null,
    /// Heap-owned pinned certificate; only allocated for paired devices.
    pinned_certificate: ?*cert.Certificate = null,

    fn begin(self: *Pairing, allocator: std.mem.Allocator, timestamp: i64, now: i64, peer: *const cert.Certificate, local: *const cert.Certificate, incoming: bool) !Request {
        if (self.state == .paired) return error.AlreadyPaired;
        if (self.state != .unpaired) return error.PairingPending;
        try validateTimestamp(timestamp, now);
        const serial = try nextSerial(self.serial);
        const key = try cert.verificationKey(peer.spkiDer(), local.spkiDer(), timestamp);
        const owned = try allocator.create(cert.Certificate);
        errdefer allocator.destroy(owned);
        owned.* = peer.*;
        self.clearRequestCertificates(allocator);
        self.peer_certificate = owned;
        self.serial = serial;
        self.timestamp = timestamp;
        self.started = now;
        self.verification_key = key;
        self.state = if (incoming) .requested_by_peer else .requested;
        return .{ .serial = serial, .timestamp = timestamp, .verification_key = key };
    }

    /// Start an outgoing pairing request. The peer must still explicitly accept.
    pub fn request(self: *Pairing, allocator: std.mem.Allocator, timestamp: i64, now: i64, peer: *const cert.Certificate, local: *const cert.Certificate) !Request {
        return self.begin(allocator, timestamp, now, peer, local, false);
    }

    /// Record a request received from a peer. The local user must call accept or
    /// reject with the returned serial; merely receiving it changes no trust.
    pub fn receiveRequest(self: *Pairing, allocator: std.mem.Allocator, timestamp: i64, now: i64, peer: *const cert.Certificate, local: *const cert.Certificate) !Request {
        return self.begin(allocator, timestamp, now, peer, local, true);
    }

    fn checkSerial(self: *Pairing, allocator: std.mem.Allocator, serial: u64, now: i64) !void {
        if (serial == 0 or serial != self.serial) return error.StalePairingRequest;
        if (self.state == .unpaired or self.state == .paired) return error.NoPairingRequest;
        if (now < self.started or now -| self.started > pairing_timeout_seconds) {
            self.state = .unpaired;
            self.clearRequestCertificates(allocator);
            return error.PairingTimeout;
        }
    }

    /// Accept a request received from the peer and pin its certificate.
    pub fn accept(self: *Pairing, allocator: std.mem.Allocator, serial: u64, now: i64) !void {
        try self.checkSerial(allocator, serial, now);
        if (self.state != .requested_by_peer) return error.WrongPairingDirection;
        const peer = self.peer_certificate orelse return error.MissingCertificate;
        if (self.pinned_certificate) |old| allocator.destroy(old);
        self.pinned_certificate = peer;
        self.peer_certificate = null;
        self.state = .paired;
    }

    /// Confirm an outgoing request after the peer's affirmative response.
    pub fn confirm(self: *Pairing, allocator: std.mem.Allocator, serial: u64, now: i64) !void {
        try self.checkSerial(allocator, serial, now);
        if (self.state != .requested) return error.WrongPairingDirection;
        const peer = self.peer_certificate orelse return error.MissingCertificate;
        if (self.pinned_certificate) |old| allocator.destroy(old);
        self.pinned_certificate = peer;
        self.peer_certificate = null;
        self.state = .paired;
    }

    /// Reject a pending request without changing an existing trusted device.
    pub fn reject(self: *Pairing, allocator: std.mem.Allocator, serial: u64, now: i64) !void {
        try self.checkSerial(allocator, serial, now);
        self.state = .unpaired;
        self.clearRequestCertificates(allocator);
    }

    pub fn cancel(self: *Pairing, allocator: std.mem.Allocator, serial: u64, now: i64) !void {
        return self.reject(allocator, serial, now);
    }

    pub fn expire(self: *Pairing, allocator: std.mem.Allocator, now: i64) bool {
        if (self.state == .unpaired or self.state == .paired) return false;
        if (now < self.started or now -| self.started > pairing_timeout_seconds) {
            self.state = .unpaired;
            self.clearRequestCertificates(allocator);
            return true;
        }
        return false;
    }

    fn clearRequestCertificates(self: *Pairing, allocator: std.mem.Allocator) void {
        if (self.peer_certificate) |peer| allocator.destroy(peer);
        self.peer_certificate = null;
    }

    fn freeCertificates(self: *Pairing, allocator: std.mem.Allocator) void {
        if (self.peer_certificate) |peer| allocator.destroy(peer);
        if (self.pinned_certificate) |pinned| allocator.destroy(pinned);
        self.peer_certificate = null;
        self.pinned_certificate = null;
    }

    /// Restore a trusted device from the dedicated store. This is the only
    /// operation that marks a device paired without a fresh request.
    pub fn restore(self: *Pairing, allocator: std.mem.Allocator, peer: *const cert.Certificate) !void {
        const owned = try allocator.create(cert.Certificate);
        errdefer allocator.destroy(owned);
        owned.* = peer.*;
        self.freeCertificates(allocator);
        self.* = .{ .state = .paired, .pinned_certificate = owned };
    }

    pub fn unpair(self: *Pairing, allocator: std.mem.Allocator) void {
        self.freeCertificates(allocator);
        self.* = .{};
    }

    pub fn deinit(self: *Pairing, allocator: std.mem.Allocator) void {
        self.unpair(allocator);
    }

    /// Check a newly observed certificate. A mismatch revokes the trust state;
    /// callers must persist that revocation before accepting more packets.
    pub fn checkCertificate(self: *Pairing, allocator: std.mem.Allocator, observed: *const cert.Certificate) !void {
        const pinned = self.pinned_certificate orelse {
            if (self.state == .paired) return error.MissingCertificate;
            return;
        };
        if (!pinned.eql(observed)) {
            self.unpair(allocator);
            return error.CertificateMismatch;
        }
    }

    pub fn certificateMatches(self: *Pairing, observed: *const cert.Certificate) bool {
        const pinned = self.pinned_certificate orelse return false;
        return pinned.eql(observed);
    }

    pub fn checkProtocol(self: *Pairing, version: u32) !void {
        if (version < cert_protocol_version) return error.ProtocolDowngrade;
        if (self.state == .paired and version != cert_protocol_version) return error.UnsupportedProtocol;
    }

    pub fn pending(self: *const Pairing) bool {
        return self.state == .requested or self.state == .requested_by_peer;
    }
};

// Keep the protocol constant in one place for callers that do not import both
// modules just to perform a downgrade check.
const cert_protocol_version = @import("protocol.zig").protocol_version;

test "pairing requires explicit serial-checked acceptance and expiry" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(1);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(2);
    const a = try cert.generateDeterministic(seed_a, "abcdefghijklmnopqrstuvwxyzABCDEF12");
    const b = try cert.generateDeterministic(seed_b, "zyxwvutsrqponmlkjihgfedcbaABCDEF12");
    var pairing: Pairing = .{};
    defer pairing.deinit(testing.allocator);
    const request = try pairing.receiveRequest(testing.allocator, 1000, 1000, &a.certificate, &b.certificate);
    try testing.expectEqual(State.requested_by_peer, pairing.state);
    try testing.expect(!pairing.certificateMatches(&a.certificate));
    try testing.expectError(error.StalePairingRequest, pairing.accept(testing.allocator, request.serial + 1, 1001));
    try pairing.accept(testing.allocator, request.serial, 1001);
    try testing.expectEqual(State.paired, pairing.state);
    try testing.expect(pairing.certificateMatches(&a.certificate));
    try testing.expectError(error.AlreadyPaired, pairing.receiveRequest(testing.allocator, 1002, 1002, &a.certificate, &b.certificate));
    pairing.unpair(testing.allocator);
    const outgoing = try pairing.request(testing.allocator, 2000, 2000, &a.certificate, &b.certificate);
    try testing.expectEqual(State.requested, pairing.state);
    try testing.expectError(error.PairingTimeout, pairing.confirm(testing.allocator, outgoing.serial, 2000 + pairing_timeout_seconds + 1));
    try testing.expectEqual(State.unpaired, pairing.state);
}

test "peer clock skew does not shorten the local pairing timeout" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(7);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(8);
    const a = try cert.generateDeterministic(seed_a, "abcdefghijklmnopqrstuvwxyzABCDEF12");
    const b = try cert.generateDeterministic(seed_b, "zyxwvutsrqponmlkjihgfedcbaABCDEF12");
    var pairing: Pairing = .{};
    defer pairing.deinit(testing.allocator);
    const ahead = try pairing.receiveRequest(testing.allocator, 1000 + 900, 1000, &a.certificate, &b.certificate);
    try testing.expect(!pairing.expire(testing.allocator, 1030));
    try testing.expectError(error.PairingTimeout, pairing.accept(testing.allocator, ahead.serial, 1031));
    pairing.unpair(testing.allocator);
    const behind = try pairing.receiveRequest(testing.allocator, 1000 - 900, 1000, &a.certificate, &b.certificate);
    try pairing.accept(testing.allocator, behind.serial, 1001);
    try testing.expectEqual(State.paired, pairing.state);
}

test "timestamp skew and certificate changes revoke trust" {
    const testing = std.testing;
    try testing.expectError(error.TimestampSkew, validateTimestamp(0, max_timestamp_skew_seconds + 1));
    try validateTimestamp(0, max_timestamp_skew_seconds);
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(3);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(4);
    const a = try cert.generateDeterministic(seed_a, "abcdefghijklmnopqrstuvwxyzABCDEF12");
    const b = try cert.generateDeterministic(seed_b, "zyxwvutsrqponmlkjihgfedcbaABCDEF12");
    var pairing: Pairing = .{};
    defer pairing.deinit(testing.allocator);
    try pairing.restore(testing.allocator, &a.certificate);
    try pairing.checkCertificate(testing.allocator, &a.certificate);
    try testing.expectError(error.CertificateMismatch, pairing.checkCertificate(testing.allocator, &b.certificate));
    try testing.expectEqual(State.unpaired, pairing.state);
    try testing.expectError(error.ProtocolDowngrade, pairing.checkProtocol(7));
}

test "verification key is bound to both certificates and timestamp" {
    const testing = std.testing;
    const seed_a: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(5);
    const seed_b: [cert.EcdsaP256.KeyPair.seed_length]u8 = @splat(6);
    const a = try cert.generateDeterministic(seed_a, "abcdefghijklmnopqrstuvwxyzABCDEF12");
    const b = try cert.generateDeterministic(seed_b, "zyxwvutsrqponmlkjihgfedcbaABCDEF12");
    const first = try cert.verificationKey(a.certificate.spkiDer(), b.certificate.spkiDer(), 1234);
    const second = try cert.verificationKey(b.certificate.spkiDer(), a.certificate.spkiDer(), 1234);
    try testing.expectEqual(first, second);
    const later = try cert.verificationKey(a.certificate.spkiDer(), b.certificate.spkiDer(), 1235);
    try testing.expect(!std.mem.eql(u8, &first, &later));
}
