//! Device identity helpers and byte-exact request signing primitives for the
//! Kelpie support contract.
//!
//! Pure Zig: no GLib/GIO, GTK, libcurl or SQLite imports are allowed here.
//! Runtime nonce/seed generation happens in the daemon (for example via
//! `glib.uuidStringRandom()`); tests inject timestamps and nonces so the
//! signing vectors stay deterministic.

const std = @import("std");

const Ed25519 = std.crypto.sign.Ed25519;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const KeyPair = Ed25519.KeyPair;

pub const timestamp_window_seconds: i64 = 300;
pub const max_timestamp_len = 20;

pub const machine_id_len = 32;
pub const device_id_len = 64;
pub const public_key_len = 32;
pub const signature_len = 64;
pub const seed_len = 32;
pub const uuid_len = 36;

pub const MachineId = [machine_id_len]u8;
pub const DeviceId = [device_id_len]u8;
pub const Seed = [seed_len]u8;
pub const PublicKeyBytes = [public_key_len]u8;
pub const SignatureBytes = [signature_len]u8;
pub const PublicKeyBase64 = [std.base64.standard.Encoder.calcSize(public_key_len)]u8;
pub const SignatureBase64 = [std.base64.standard.Encoder.calcSize(signature_len)]u8;
pub const AttestationBase64 = [std.base64.standard.Encoder.calcSize(32)]u8;
pub const Uuid = [uuid_len]u8;
pub const Nonce = Uuid;

pub const header_device_id = "X-Device-Id";
pub const header_timestamp = "X-Timestamp";
pub const header_nonce = "X-Nonce";
pub const header_signature = "X-Signature";

pub const empty_body_sha256: [64]u8 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".*;

pub const QueryParam = struct {
    key: []const u8,
    value: []const u8,
};

pub const AuthHeaders = struct {
    device_id: DeviceId,
    timestamp: [max_timestamp_len]u8,
    timestamp_len: usize,
    nonce: Nonce,
    signature_b64: SignatureBase64,

    pub fn timestampText(self: *const AuthHeaders) []const u8 {
        return self.timestamp[0..self.timestamp_len];
    }

    pub fn nonceText(self: *const AuthHeaders) []const u8 {
        return &self.nonce;
    }

    pub fn signatureText(self: *const AuthHeaders) []const u8 {
        return &self.signature_b64;
    }
};

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

pub fn encodeBase64(dest: []u8, bytes: []const u8) []const u8 {
    return std.base64.standard.Encoder.encode(dest, bytes);
}

/// Decode standard padded base64 into a buffer of the exact expected size.
pub fn decodeBase64(dest: []u8, text: []const u8) error{InvalidBase64}!void {
    const size = std.base64.standard.Decoder.calcSizeForSlice(text) catch return error.InvalidBase64;
    if (size != dest.len) return error.InvalidBase64;
    std.base64.standard.Decoder.decode(dest, text) catch return error.InvalidBase64;
}

pub fn decodeBase64Exact(comptime N: usize, text: []const u8) error{InvalidBase64}![N]u8 {
    var out: [N]u8 = undefined;
    try decodeBase64(&out, text);
    return out;
}

/// Strict standard padded base64 check: standard alphabet, length multiple of
/// 4, padding only in the final quartet, and canonical trailing bits.
pub fn validBase64(text: []const u8) bool {
    if (text.len % 4 != 0) return false;
    var scratch: [3]u8 = undefined;
    var index: usize = 0;
    while (index < text.len) : (index += 4) {
        const chunk = text[index..][0..4];
        if (index + 4 == text.len) {
            const size = std.base64.standard.Decoder.calcSizeForSlice(chunk) catch return false;
            std.base64.standard.Decoder.decode(scratch[0..size], chunk) catch return false;
        } else {
            if (std.mem.indexOfScalar(u8, chunk, '=') != null) return false;
            std.base64.standard.Decoder.decode(&scratch, chunk) catch return false;
        }
    }
    return true;
}

/// Trim whitespace, lowercase, and validate a 32-hex machine id.
pub fn normalizeMachineId(raw: []const u8) error{InvalidMachineId}!MachineId {
    const trimmed = std.mem.trim(u8, raw, std.ascii.whitespace[0..]);
    if (trimmed.len != machine_id_len) return error.InvalidMachineId;
    var out: MachineId = undefined;
    for (trimmed, 0..) |c, i| {
        const lower = std.ascii.toLower(c);
        if (!isLowerHex(lower)) return error.InvalidMachineId;
        out[i] = lower;
    }
    return out;
}

pub fn validMachineId(machine_id: []const u8) bool {
    if (machine_id.len != machine_id_len) return false;
    for (machine_id) |c| {
        if (!isLowerHex(c)) return false;
    }
    return true;
}

/// `device_id = SHA-256("devario:" + machine_id)` as lowercase hex.
/// The caller should normalize/validate `machine_id` first.
pub fn deriveDeviceId(machine_id: []const u8) DeviceId {
    var hasher = Sha256.init(.{});
    hasher.update("devario:");
    hasher.update(machine_id);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn validDeviceId(device_id: []const u8) bool {
    if (device_id.len != device_id_len) return false;
    for (device_id) |c| {
        if (!isLowerHex(c)) return false;
    }
    return true;
}

pub fn validUuidV4(text: []const u8) bool {
    if (text.len != uuid_len) return false;
    if (text[8] != '-' or text[13] != '-' or text[18] != '-' or text[23] != '-') return false;
    for (text, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) continue;
        if (!isLowerHex(c)) return false;
    }
    return text[14] == '4' and
        (text[19] == '8' or text[19] == '9' or text[19] == 'a' or text[19] == 'b');
}

/// Format 16 random bytes as a lowercase RFC 4122 UUIDv4 string.
pub fn uuidV4FromBytes(random_bytes: [16]u8) Uuid {
    var bytes = random_bytes;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    var out: Uuid = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    return out;
}

pub fn decodePublicKey(public_key_b64: []const u8) error{InvalidPublicKey}!PublicKeyBytes {
    return decodeBase64Exact(public_key_len, public_key_b64) catch error.InvalidPublicKey;
}

pub fn validPublicKey(public_key_b64: []const u8) bool {
    _ = decodePublicKey(public_key_b64) catch return false;
    return true;
}

pub fn encodePublicKey(public_key: PublicKeyBytes) PublicKeyBase64 {
    var out: PublicKeyBase64 = undefined;
    _ = encodeBase64(&out, &public_key);
    return out;
}

pub fn decodeSignature(signature_b64: []const u8) error{InvalidSignature}!SignatureBytes {
    return decodeBase64Exact(signature_len, signature_b64) catch error.InvalidSignature;
}

pub fn keyPairFromSeed(seed: Seed) !KeyPair {
    return Ed25519.KeyPair.generateDeterministic(seed);
}

pub fn publicKeyBytes(key_pair: KeyPair) PublicKeyBytes {
    return key_pair.public_key.toBytes();
}

pub fn signMessage(key_pair: KeyPair, message: []const u8) !SignatureBytes {
    const signature = try key_pair.sign(message, null);
    return signature.toBytes();
}

pub fn signBase64(key_pair: KeyPair, message: []const u8) !SignatureBase64 {
    const signature = try signMessage(key_pair, message);
    var out: SignatureBase64 = undefined;
    _ = encodeBase64(&out, &signature);
    return out;
}

pub fn verifySignature(public_key: PublicKeyBytes, signature: SignatureBytes, message: []const u8) bool {
    const key = Ed25519.PublicKey.fromBytes(public_key) catch return false;
    const sig = Ed25519.Signature.fromBytes(signature);
    sig.verify(message, key) catch return false;
    return true;
}

pub fn verifySignatureBase64(public_key_b64: []const u8, signature_b64: []const u8, message: []const u8) bool {
    const public_key = decodePublicKey(public_key_b64) catch return false;
    const signature = decodeSignature(signature_b64) catch return false;
    return verifySignature(public_key, signature, message);
}

fn isUnreserved(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or
        (c >= 'a' and c <= 'z') or
        (c >= '0' and c <= '9') or
        c == '-' or c == '.' or c == '_' or c == '~';
}

pub fn percentEncodedLen(value: []const u8) usize {
    var len: usize = 0;
    for (value) |c| {
        len += if (isUnreserved(c)) 1 else 3;
    }
    return len;
}

/// RFC 3986 percent-encoding with uppercase hex and `%20` for spaces.
pub fn percentEncode(dest: []u8, value: []const u8) []const u8 {
    std.debug.assert(dest.len >= percentEncodedLen(value));
    const hex = "0123456789ABCDEF";
    var index: usize = 0;
    for (value) |c| {
        if (isUnreserved(c)) {
            dest[index] = c;
            index += 1;
        } else {
            dest[index] = '%';
            dest[index + 1] = hex[c >> 4];
            dest[index + 2] = hex[c & 0x0f];
            index += 3;
        }
    }
    return dest[0..index];
}

fn queryParamLessThan(_: void, lhs: QueryParam, rhs: QueryParam) bool {
    const key_order = std.mem.order(u8, lhs.key, rhs.key);
    if (key_order != .eq) return key_order == .lt;
    return std.mem.order(u8, lhs.value, rhs.value) == .lt;
}

/// Sort by key then value, percent-encode each side, join with `&`.
pub fn canonicalQuery(allocator: std.mem.Allocator, params: []const QueryParam) ![]u8 {
    const sorted = try allocator.dupe(QueryParam, params);
    defer allocator.free(sorted);
    std.mem.sort(QueryParam, sorted, {}, queryParamLessThan);

    var total_len: usize = 0;
    for (sorted, 0..) |param, index| {
        if (index != 0) total_len += 1;
        total_len += percentEncodedLen(param.key) + 1 + percentEncodedLen(param.value);
    }

    const out = try allocator.alloc(u8, total_len);
    errdefer allocator.free(out);
    var cursor: usize = 0;
    for (sorted, 0..) |param, index| {
        if (index != 0) {
            out[cursor] = '&';
            cursor += 1;
        }
        const encoded_key = percentEncode(out[cursor..], param.key);
        cursor += encoded_key.len;
        out[cursor] = '=';
        cursor += 1;
        const encoded_value = percentEncode(out[cursor..], param.value);
        cursor += encoded_value.len;
    }
    std.debug.assert(cursor == total_len);
    return out;
}

pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn bodySha256Hex(body: []const u8) [64]u8 {
    if (body.len == 0) return empty_body_sha256;
    return sha256Hex(body);
}

pub fn stringToSign(
    allocator: std.mem.Allocator,
    method: []const u8,
    path: []const u8,
    query: []const QueryParam,
    body: []const u8,
    timestamp: []const u8,
    nonce: []const u8,
) ![]u8 {
    const canonical_query = try canonicalQuery(allocator, query);
    defer allocator.free(canonical_query);

    const body_hash = bodySha256Hex(body);
    const total_len = method.len + 1 + path.len + 1 + canonical_query.len + 1 +
        body_hash.len + 1 + timestamp.len + 1 + nonce.len;
    const out = try allocator.alloc(u8, total_len);
    errdefer allocator.free(out);

    var cursor: usize = 0;
    for (method) |c| {
        out[cursor] = std.ascii.toUpper(c);
        cursor += 1;
    }
    out[cursor] = '\n';
    cursor += 1;
    @memcpy(out[cursor..][0..path.len], path);
    cursor += path.len;
    out[cursor] = '\n';
    cursor += 1;
    @memcpy(out[cursor..][0..canonical_query.len], canonical_query);
    cursor += canonical_query.len;
    out[cursor] = '\n';
    cursor += 1;
    @memcpy(out[cursor..][0..body_hash.len], &body_hash);
    cursor += body_hash.len;
    out[cursor] = '\n';
    cursor += 1;
    @memcpy(out[cursor..][0..timestamp.len], timestamp);
    cursor += timestamp.len;
    out[cursor] = '\n';
    cursor += 1;
    @memcpy(out[cursor..][0..nonce.len], nonce);
    cursor += nonce.len;
    std.debug.assert(cursor == total_len);
    return out;
}

pub fn requestSignatureBase64(
    allocator: std.mem.Allocator,
    key_pair: KeyPair,
    method: []const u8,
    path: []const u8,
    query: []const QueryParam,
    body: []const u8,
    timestamp: []const u8,
    nonce: []const u8,
) !SignatureBase64 {
    const sts = try stringToSign(allocator, method, path, query, body, timestamp, nonce);
    defer allocator.free(sts);
    return signBase64(key_pair, sts);
}

pub fn effectiveTimestamp(now_unix: i64, clock_offset_seconds: i64) i64 {
    return now_unix + clock_offset_seconds;
}

pub fn formatTimestamp(buf: *[max_timestamp_len]u8, timestamp: i64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{timestamp}) catch unreachable;
}

/// Build the four signed-request header values with a fresh timestamp derived
/// from `now_unix + clock_offset_seconds`. The device id and nonce shapes are
/// validated; the nonce must be a fresh UUIDv4 per attempt (never reused
/// across retries).
pub fn buildAuthHeaders(
    allocator: std.mem.Allocator,
    key_pair: KeyPair,
    device_id: []const u8,
    method: []const u8,
    path: []const u8,
    query: []const QueryParam,
    body: []const u8,
    now_unix: i64,
    clock_offset_seconds: i64,
    nonce: Nonce,
) !AuthHeaders {
    if (!validDeviceId(device_id)) return error.InvalidDeviceId;
    if (!validUuidV4(&nonce)) return error.InvalidNonce;

    const timestamp_value = effectiveTimestamp(now_unix, clock_offset_seconds);
    var timestamp_buf: [max_timestamp_len]u8 = undefined;
    const timestamp_text = formatTimestamp(&timestamp_buf, timestamp_value);
    const signature_b64 = try requestSignatureBase64(
        allocator,
        key_pair,
        method,
        path,
        query,
        body,
        timestamp_text,
        &nonce,
    );

    var headers: AuthHeaders = .{
        .device_id = @splat(0),
        .timestamp = @splat(0),
        .timestamp_len = timestamp_text.len,
        .nonce = nonce,
        .signature_b64 = signature_b64,
    };
    @memcpy(&headers.device_id, device_id);
    @memcpy(headers.timestamp[0..timestamp_text.len], timestamp_text);
    return headers;
}

pub const max_attestation_payload_len = 512;

fn attestationMac(
    secret: []const u8,
    machine_id: []const u8,
    public_key_b64: []const u8,
    app_version: []const u8,
    timestamp: []const u8,
) error{PayloadTooLong}![32]u8 {
    var payload_buf: [max_attestation_payload_len]u8 = undefined;
    const payload = std.fmt.bufPrint(&payload_buf, "{s}\n{s}\n{s}\n{s}", .{
        machine_id,
        public_key_b64,
        app_version,
        timestamp,
    }) catch return error.PayloadTooLong;

    var mac: [32]u8 = undefined;
    HmacSha256.create(&mac, payload, secret);
    return mac;
}

pub fn computeAttestation(
    secret: []const u8,
    machine_id: []const u8,
    public_key_b64: []const u8,
    app_version: []const u8,
    timestamp: []const u8,
) error{PayloadTooLong}!AttestationBase64 {
    const mac = try attestationMac(secret, machine_id, public_key_b64, app_version, timestamp);
    var out: AttestationBase64 = undefined;
    _ = encodeBase64(&out, &mac);
    return out;
}

pub fn verifyAttestation(
    secret: []const u8,
    machine_id: []const u8,
    public_key_b64: []const u8,
    app_version: []const u8,
    timestamp: []const u8,
    attestation_b64: []const u8,
) bool {
    const expected = attestationMac(secret, machine_id, public_key_b64, app_version, timestamp) catch return false;
    const given = decodeBase64Exact(32, attestation_b64) catch return false;
    return std.crypto.timing_safe.eql([32]u8, expected, given);
}

pub fn parseTimestamp(text: []const u8) ?i64 {
    if (text.len == 0) return null;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(i64, text, 10) catch null;
}

pub fn timestampWithinWindow(timestamp: i64, now_unix: i64) bool {
    const delta = @as(i128, now_unix) - @as(i128, timestamp);
    return delta >= -@as(i128, timestamp_window_seconds) and
        delta <= @as(i128, timestamp_window_seconds);
}

/// Inclusive ±300 s freshness check for a decimal timestamp string.
pub fn timestampFresh(timestamp: []const u8, now_unix: i64) bool {
    const parsed = parseTimestamp(timestamp) orelse return false;
    return timestampWithinWindow(parsed, now_unix);
}

test "canonical query sorts and encodes" {
    const allocator = std.testing.allocator;

    const params = [_]QueryParam{
        .{ .key = "b", .value = "2" },
        .{ .key = "a", .value = "hello world" },
        .{ .key = "c", .value = "x&y=z" },
    };
    const got = try canonicalQuery(allocator, &params);
    defer allocator.free(got);
    try std.testing.expectEqualStrings("a=hello%20world&b=2&c=x%26y%3Dz", got);

    const empty = try canonicalQuery(allocator, &.{});
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);

    const edge = [_]QueryParam{
        .{ .key = "tilde", .value = "~._-" },
        .{ .key = "plus", .value = "a+b" },
        .{ .key = "pct", .value = "%2F" },
        .{ .key = "slash", .value = "a/b" },
        .{ .key = "unicode", .value = "caf\xc3\xa9" },
        .{ .key = "empty", .value = "" },
        .{ .key = "high", .value = "\x7f" },
    };
    const edge_out = try canonicalQuery(allocator, &edge);
    defer allocator.free(edge_out);
    try std.testing.expectEqualStrings(
        "empty=&high=%7F&pct=%252F&plus=a%2Bb&slash=a%2Fb&tilde=~._-&unicode=caf%C3%A9",
        edge_out,
    );

    const duplicates = [_]QueryParam{
        .{ .key = "a", .value = "2" },
        .{ .key = "a", .value = "1" },
    };
    const duplicates_out = try canonicalQuery(allocator, &duplicates);
    defer allocator.free(duplicates_out);
    try std.testing.expectEqualStrings("a=1&a=2", duplicates_out);
}

test "string to sign exact format uppercases method and preserves path" {
    const allocator = std.testing.allocator;
    const query = [_]QueryParam{.{ .key = "after", .value = "1" }};
    const sts = try stringToSign(
        allocator,
        "post",
        "/v1/chats/dvr_x/messages",
        &query,
        "{\"body\":\"hi\"}",
        "1763500123",
        "nonce-1",
    );
    defer allocator.free(sts);
    try std.testing.expectEqualStrings(
        "POST\n/v1/chats/dvr_x/messages\nafter=1\n" ++
            "8f1de4697a700dd8df293b4b51025bff262ca9f65a2af030cd50acb3818eebfd\n" ++
            "1763500123\nnonce-1",
        sts,
    );
}

test "string to sign empty body uses the contract constant" {
    const allocator = std.testing.allocator;
    const sts = try stringToSign(allocator, "GET", "/v1/chats", &.{}, "", "1", "n");
    defer allocator.free(sts);
    try std.testing.expectEqualStrings(
        "GET\n/v1/chats\n\n" ++
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n" ++
            "1\nn",
        sts,
    );
    try std.testing.expectEqualSlices(u8, &empty_body_sha256, &bodySha256Hex(""));
    try std.testing.expectEqualStrings(
        "b9ee8025a0185596d051adc59507b1bd1c2dc7d2a8b7d7d079b6c56288ce68ab",
        &bodySha256Hex("{\"subject\":\"s\",\"message\":\"m\"}"),
    );
}

test "interop vectors are byte-exact" {
    const allocator = std.testing.allocator;

    const Vector = struct {
        method: []const u8,
        path: []const u8,
        query: []const QueryParam,
        body: []const u8,
        timestamp: []const u8,
        nonce: []const u8,
        expected: []const u8,
    };
    const empty_hash_line = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";

    const vectors = [_]Vector{
        .{
            .method = "GET",
            .path = "/v1/chats",
            .query = &.{},
            .body = "",
            .timestamp = "1796799000",
            .nonce = "nonce-abc",
            .expected = "GET\n/v1/chats\n\n" ++ empty_hash_line ++ "\n1796799000\nnonce-abc",
        },
        .{
            .method = "GET",
            .path = "/v1/chats/dvr_x/messages",
            .query = &.{
                .{ .key = "after", .value = "123" },
                .{ .key = "limit", .value = "50" },
            },
            .body = "",
            .timestamp = "1796799000",
            .nonce = "nonce-abc",
            .expected = "GET\n/v1/chats/dvr_x/messages\nafter=123&limit=50\n" ++
                empty_hash_line ++ "\n1796799000\nnonce-abc",
        },
        .{
            .method = "GET",
            .path = "/v1/chats",
            .query = &.{
                .{ .key = "empty", .value = "" },
                .{ .key = "uni", .value = "caf\xc3\xa9" },
            },
            .body = "",
            .timestamp = "1796799000",
            .nonce = "n",
            .expected = "GET\n/v1/chats\nempty=&uni=caf%C3%A9\n" ++
                empty_hash_line ++ "\n1796799000\nn",
        },
        .{
            .method = "POST",
            .path = "/v1/chats",
            .query = &.{},
            .body = "{\"subject\":\"s\",\"message\":\"m\"}",
            .timestamp = "1796799000",
            .nonce = "n",
            .expected = "POST\n/v1/chats\n\n" ++
                "b9ee8025a0185596d051adc59507b1bd1c2dc7d2a8b7d7d079b6c56288ce68ab\n" ++
                "1796799000\nn",
        },
        .{
            .method = "GET",
            .path = "/prod",
            .query = &.{
                .{ .key = "device_id", .value = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" },
                .{ .key = "nonce", .value = "n" },
                .{ .key = "timestamp", .value = "1796799000" },
            },
            .body = "",
            .timestamp = "1796799000",
            .nonce = "n",
            .expected = "GET\n/prod\ndevice_id=" ++
                "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" ++
                "&nonce=n&timestamp=1796799000\n" ++ empty_hash_line ++ "\n1796799000\nn",
        },
    };

    for (vectors) |vector| {
        const got = try stringToSign(
            allocator,
            vector.method,
            vector.path,
            vector.query,
            vector.body,
            vector.timestamp,
            vector.nonce,
        );
        defer allocator.free(got);
        try std.testing.expectEqualStrings(vector.expected, got);
    }
}

test "fixed-seed Ed25519 signature matches the PyNaCl interop vector" {
    var seed: Seed = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index);

    const key_pair = try keyPairFromSeed(seed);
    const public_key = publicKeyBytes(key_pair);
    const public_key_b64 = encodePublicKey(public_key);
    try std.testing.expectEqualStrings("A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg=", &public_key_b64);
    try std.testing.expect(validPublicKey(&public_key_b64));
    try std.testing.expectEqualSlices(u8, &public_key, &(try decodePublicKey(&public_key_b64)));

    const sts = "GET\n/v1/chats\n\n" ++
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n" ++
        "1796799000\nnonce-abc";
    const signature_b64 = try signBase64(key_pair, sts);
    try std.testing.expectEqualStrings(
        "Mwgv/qXVkWVQnUMwTqZdMeLMFvPwu9P/JAegP5v7ZiYkpr2opqdrdEwKQs83zeSi+HRhFDgU1n75HwwatIrUDQ==",
        &signature_b64,
    );
    try std.testing.expect(verifySignatureBase64(&public_key_b64, &signature_b64, sts));

    const other_message = sts ++ "x";
    try std.testing.expect(!verifySignatureBase64(&public_key_b64, &signature_b64, other_message));

    const raw_signature = try decodeSignature(&signature_b64);
    const zero_signature: SignatureBytes = @splat(0);
    try std.testing.expect(!verifySignature(public_key, zero_signature, sts));

    var other_seed = seed;
    other_seed[0] ^= 0xff;
    const other_key_pair = try keyPairFromSeed(other_seed);
    const other_public_key = publicKeyBytes(other_key_pair);
    try std.testing.expect(!verifySignature(other_public_key, raw_signature, sts));

    try std.testing.expect(!verifySignatureBase64("not-base64!", &signature_b64, sts));
    try std.testing.expect(!verifySignatureBase64(&public_key_b64, "!!!", sts));
}

test "attestation vector, tamper and malformed base64 rejection" {
    const machine_id = "99999999999999999999999999999999";
    const attestation = try computeAttestation(
        "secret",
        machine_id,
        "pk-b64",
        "devario/1.4.2",
        "1763500000",
    );
    try std.testing.expectEqualStrings("LMUKDm+Oj/N+mPS+LZg5wQzk5uX7uoeyHknFzbHbUfE=", &attestation);

    try std.testing.expect(verifyAttestation(
        "secret",
        machine_id,
        "pk-b64",
        "devario/1.4.2",
        "1763500000",
        &attestation,
    ));
    try std.testing.expect(!verifyAttestation(
        "wrong-secret",
        machine_id,
        "pk-b64",
        "devario/1.4.2",
        "1763500000",
        &attestation,
    ));
    try std.testing.expect(!verifyAttestation(
        "secret",
        "88888888888888888888888888888888",
        "pk-b64",
        "devario/1.4.2",
        "1763500000",
        &attestation,
    ));
    try std.testing.expect(!verifyAttestation(
        "secret",
        machine_id,
        "pk-b64",
        "devario/1.4.2",
        "1763500000",
        "!!!",
    ));
    try std.testing.expect(!verifyAttestation(
        "secret",
        machine_id,
        "pk-b64",
        "devario/1.4.2",
        "1763500000",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
    ));

    var long_timestamp: [max_attestation_payload_len + 1]u8 = @splat('1');
    try std.testing.expectError(error.PayloadTooLong, computeAttestation(
        "secret",
        machine_id,
        "pk-b64",
        "devario/1.4.2",
        long_timestamp[0..],
    ));
}

test "derive device id vector" {
    const device_id = deriveDeviceId("0123456789abcdef0123456789abcdef");
    try std.testing.expectEqualStrings(
        "cb68a62a2740c9cf2468df253f0b2478dda5de9d9e42855e2a7c50cfa2c94cd4",
        &device_id,
    );
    try std.testing.expect(validDeviceId(&device_id));

    const other = deriveDeviceId("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    // Independently matches SHA-256("devario:" + machine_id).
    try std.testing.expectEqualSlices(u8, &sha256Hex("devario:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), &other);
}

test "machine id validation and normalization" {
    const valid = "0123456789abcdef0123456789abcdef";
    try std.testing.expect(validMachineId(valid));
    try std.testing.expect(!validMachineId("0123456789ABCDEF0123456789ABCDEF"));
    try std.testing.expect(!validMachineId("too-short"));
    try std.testing.expect(!validMachineId("g123456789abcdef0123456789abcdef"));

    const normalized = try normalizeMachineId(" \t0123456789ABCDEF0123456789ABCDEF\r\n");
    try std.testing.expectEqualStrings(valid, &normalized);
    try std.testing.expectError(error.InvalidMachineId, normalizeMachineId("too-short"));
    try std.testing.expectError(error.InvalidMachineId, normalizeMachineId("g123456789abcdef0123456789abcdef"));
}

test "base64 helpers are strict and validate public keys" {
    try std.testing.expect(validBase64(""));
    try std.testing.expect(validBase64("AA=="));
    try std.testing.expect(validBase64("SGVsbG8="));
    try std.testing.expect(!validBase64("SGVsbG8"));
    try std.testing.expect(!validBase64("SGVs bG8="));
    try std.testing.expect(!validBase64("!!!"));
    try std.testing.expect(!validBase64("A==="));
    try std.testing.expect(!validBase64("AA==AA=="));
    try std.testing.expect(!validBase64("AA==\n"));

    var encoded_buf: [8]u8 = undefined;
    const encoded = encodeBase64(&encoded_buf, "short");
    try std.testing.expectEqualStrings("c2hvcnQ=", encoded);

    try std.testing.expect(!validPublicKey(encoded));
    try std.testing.expect(!validPublicKey("!!!"));
    const raw_key: PublicKeyBytes = @splat(1);
    const raw_key_b64 = encodePublicKey(raw_key);
    try std.testing.expect(validPublicKey(&raw_key_b64));
    try std.testing.expect(validBase64(&raw_key_b64));
    try std.testing.expectEqualSlices(u8, &raw_key, &(try decodePublicKey(&raw_key_b64)));
}

test "uuidv4 formatting from injected bytes" {
    var random_bytes: [16]u8 = undefined;
    for (&random_bytes, 0..) |*byte, index| byte.* = @intCast(index);
    const uuid = uuidV4FromBytes(random_bytes);
    try std.testing.expectEqualStrings("00010203-0405-4607-8809-0a0b0c0d0e0f", &uuid);
    try std.testing.expect(validUuidV4(&uuid));

    const zero = uuidV4FromBytes(@splat(0));
    try std.testing.expectEqualStrings("00000000-0000-4000-8000-000000000000", &zero);
    try std.testing.expect(validUuidV4(&zero));

    try std.testing.expect(!validUuidV4("00000000-0000-3000-8000-000000000000"));
    try std.testing.expect(!validUuidV4("00000000-0000-4000-c000-000000000000"));
    try std.testing.expect(!validUuidV4("00000000000040008000000000000000"));
}

test "timestamp window and clock offset" {
    const now: i64 = 1763500000;
    try std.testing.expect(timestampFresh("1763500000", now));
    try std.testing.expect(timestampFresh("1763499700", now));
    try std.testing.expect(timestampFresh("1763500300", now));
    try std.testing.expect(!timestampFresh("1763499699", now));
    try std.testing.expect(!timestampFresh("1763500301", now));
    try std.testing.expect(!timestampFresh("garbage", now));
    try std.testing.expect(!timestampFresh("", now));
    try std.testing.expectEqual(@as(?i64, 1763500000), parseTimestamp("1763500000"));
    try std.testing.expectEqual(@as(?i64, null), parseTimestamp("1763500000 "));

    try std.testing.expectEqual(@as(i64, 1763499400), effectiveTimestamp(1763500000, -600));
    try std.testing.expectEqual(@as(i64, 1763500600), effectiveTimestamp(1763500000, 600));

    var buf: [max_timestamp_len]u8 = undefined;
    try std.testing.expectEqualStrings("900", formatTimestamp(&buf, 900));
}

test "build auth headers applies offset and verifies against canonical string" {
    const allocator = std.testing.allocator;
    var seed: Seed = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index);
    const key_pair = try keyPairFromSeed(seed);
    const public_key_b64 = encodePublicKey(publicKeyBytes(key_pair));

    const device_id = deriveDeviceId("0123456789abcdef0123456789abcdef");
    const nonce: Nonce = "01234567-89ab-4cde-8fab-0123456789ab".*;
    const query = [_]QueryParam{.{ .key = "limit", .value = "50" }};

    const headers = try buildAuthHeaders(
        allocator,
        key_pair,
        &device_id,
        "POST",
        "/v1/chats/dvr_x/messages",
        &query,
        "{\"body\":\"hi\"}",
        1763500000,
        -600,
        nonce,
    );

    try std.testing.expectEqualStrings(&device_id, &headers.device_id);
    try std.testing.expectEqualStrings("1763499400", headers.timestampText());
    try std.testing.expectEqualStrings(&nonce, headers.nonceText());
    try std.testing.expect(validBase64(headers.signatureText()));

    const sts = try stringToSign(
        allocator,
        "POST",
        "/v1/chats/dvr_x/messages",
        &query,
        "{\"body\":\"hi\"}",
        "1763499400",
        &nonce,
    );
    defer allocator.free(sts);
    try std.testing.expect(verifySignatureBase64(&public_key_b64, headers.signatureText(), sts));

    try std.testing.expectError(error.InvalidDeviceId, buildAuthHeaders(
        allocator,
        key_pair,
        "not-a-device-id",
        "GET",
        "/v1/chats",
        &.{},
        "",
        1763500000,
        0,
        nonce,
    ));

    const bad_nonce: Nonce = "01234567-89ab-3cde-8fab-0123456789ab".*;
    try std.testing.expectError(error.InvalidNonce, buildAuthHeaders(
        allocator,
        key_pair,
        &device_id,
        "GET",
        "/v1/chats",
        &.{},
        "",
        1763500000,
        0,
        bad_nonce,
    ));
}
