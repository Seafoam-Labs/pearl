//! KDE Connect identity certificates using only Zig's standard library.
//!
//! The generated private key is unencrypted PKCS#8 PEM (`PRIVATE KEY`) with an
//! inner SEC1 ECPrivateKey. The certificate is a minimal X.509 v3 certificate
//! signed with ECDSA P-256/SHA-256. No private key or private-key PEM is logged
//! by this module.

const std = @import("std");

pub const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;

const Sha256 = std.crypto.hash.sha2.Sha256;
const UncompressedPoint = [EcdsaP256.PublicKey.uncompressed_sec1_encoded_length]u8;

pub const max_device_id_len = 128;
// KDE Connect identity certificates are small ECDSA P-256 certificates. Keep
// bounds generous enough for peer certificates while avoiding the previous
// 16 KiB inline reservation per certificate.
pub const max_certificate_der_len = 4096;
pub const max_certificate_pem_len = 8 * 1024;
pub const max_spki_der_len = 512;
pub const max_common_name_len = 256;
pub const max_private_key_pem_len = 2048;
pub const verification_key_len = 8;

const max_private_key_der_len = 512;
const pem_whitespace = " \t\r\n";
const certificate_begin_marker = "-----BEGIN CERTIFICATE-----";
const certificate_end_marker = "-----END CERTIFICATE-----";

const oid_common_name = [_]u8{ 0x55, 0x04, 0x03 }; // 2.5.4.3
const oid_ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 }; // 1.2.840.10045.2.1
const oid_prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 }; // 1.2.840.10045.3.1.7
const oid_ecdsa_sha256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 }; // 1.2.840.10045.4.3.2

/// An owned, bounded certificate and the fields needed for KDE Connect checks.
/// All slices returned by this type remain valid for the lifetime of the value.
pub const Certificate = struct {
    der_storage: [max_certificate_der_len]u8 = @splat(0),
    der_len: usize = 0,
    spki_storage: [max_spki_der_len]u8 = @splat(0),
    spki_len: usize = 0,
    cn_storage: [max_common_name_len]u8 = @splat(0),
    cn_len: usize = 0,

    /// The exact DER certificate, including its outer SEQUENCE.
    pub fn der(self: *const Certificate) []const u8 {
        return self.der_storage[0..self.der_len];
    }

    /// The exact DER SubjectPublicKeyInfo, including its outer SEQUENCE.
    pub fn spkiDer(self: *const Certificate) []const u8 {
        return self.spki_storage[0..self.spki_len];
    }

    /// The subject common name (CN), without ASN.1 string encoding.
    pub fn commonName(self: *const Certificate) []const u8 {
        return self.cn_storage[0..self.cn_len];
    }

    /// Compare exact certificate DER using a constant-time byte comparison
    /// when the lengths match. PEM formatting is deliberately irrelevant.
    pub fn eql(self: *const Certificate, other: *const Certificate) bool {
        return certificatesEqual(self.der(), other.der());
    }
};

/// A generated identity. Both PEM values are owned by this value and remain
/// valid for its lifetime. Callers must not log `privateKeyPem()`.
pub const Identity = struct {
    certificate: Certificate = .{},
    certificate_pem_storage: [max_certificate_pem_len]u8 = @splat(0),
    certificate_pem_len: usize = 0,
    private_key_pem_storage: [max_private_key_pem_len]u8 = @splat(0),
    private_key_pem_len: usize = 0,

    pub fn certificatePem(self: *const Identity) []const u8 {
        return self.certificate_pem_storage[0..self.certificate_pem_len];
    }

    /// Unencrypted PKCS#8 PEM suitable for a GIO/GnuTLS private-key import.
    pub fn privateKeyPem(self: *const Identity) []const u8 {
        return self.private_key_pem_storage[0..self.private_key_pem_len];
    }
};

/// Generate a fresh random P-256 key and a self-signed identity certificate.
/// `io` supplies the cryptographically secure random source used by Zig's
/// ECDSA implementation and for signature noise.
pub fn generate(io: std.Io, device_id: []const u8) !Identity {
    try validateDeviceId(device_id);
    const key_pair = EcdsaP256.KeyPair.generate(io);
    var noise: [EcdsaP256.noise_length]u8 = undefined;
    io.random(&noise);
    defer @memset(noise[0..], 0);
    return generateWithKeyPair(key_pair, device_id, noise);
}

/// Deterministic generation for tests or explicit key recovery. Production
/// callers should normally use `generate` so that keys are freshly random.
pub fn generateDeterministic(seed: [EcdsaP256.KeyPair.seed_length]u8, device_id: []const u8) !Identity {
    try validateDeviceId(device_id);
    const key_pair = try EcdsaP256.KeyPair.generateDeterministic(seed);
    return generateWithKeyPair(key_pair, device_id, null);
}

/// Parse either one PEM certificate or one DER certificate. PEM input may have
/// leading/trailing ASCII whitespace and whitespace inside its base64 body.
pub fn parseCertificate(input: []const u8) !Certificate {
    if (input.len > max_certificate_pem_len) return error.InputTooLarge;
    const trimmed = std.mem.trim(u8, input, pem_whitespace);
    if (std.mem.startsWith(u8, trimmed, "-----BEGIN")) return parsePem(input);
    return parseDer(input);
}

/// Parse one bounded DER certificate. Trailing bytes are rejected.
pub fn parseDer(der: []const u8) !Certificate {
    if (der.len == 0) return error.InvalidDer;
    if (der.len > max_certificate_der_len) return error.CertificateTooLarge;

    var result: Certificate = .{};
    @memcpy(result.der_storage[0..der.len], der);
    result.der_len = der.len;
    try parseDerInto(&result, result.der());
    return result;
}

/// Parse one bounded `CERTIFICATE` PEM block. Other PEM labels and additional
/// non-whitespace data after the block are rejected.
pub fn parsePem(pem: []const u8) !Certificate {
    const trimmed = std.mem.trim(u8, pem, pem_whitespace);
    if (trimmed.len > max_certificate_pem_len) return error.InputTooLarge;
    if (!std.mem.startsWith(u8, trimmed, certificate_begin_marker)) return error.InvalidPem;

    const body_start = certificate_begin_marker.len;
    const end_relative = std.mem.indexOf(u8, trimmed[body_start..], certificate_end_marker) orelse
        return error.InvalidPem;
    const body_end = body_start + end_relative;
    const after_end = trimmed[body_end + certificate_end_marker.len ..];
    if (std.mem.trim(u8, after_end, pem_whitespace).len != 0) return error.InvalidPem;

    var result: Certificate = .{};
    const decoder = std.base64.standard.decoderWithIgnore(pem_whitespace);
    const decoded_len = decoder.decode(result.der_storage[0..], trimmed[body_start..body_end]) catch |err| switch (err) {
        error.NoSpaceLeft => return error.CertificateTooLarge,
        else => return error.InvalidPem,
    };
    if (decoded_len == 0) return error.InvalidDer;
    result.der_len = decoded_len;
    try parseDerInto(&result, result.der());
    return result;
}

/// Encode a DER certificate as 64-column PEM. The returned slice aliases
/// `out`; `out` must remain alive while the slice is used.
pub fn encodeCertificatePem(der: []const u8, out: []u8) ![]const u8 {
    if (der.len == 0) return error.InvalidDer;
    if (der.len > max_certificate_der_len) return error.CertificateTooLarge;
    return encodePemInto("CERTIFICATE", der, out);
}

/// Exact DER certificate equality. Length is public metadata and is checked
/// first; equal-length certificate bytes are compared without an early exit.
pub fn certificatesEqual(a: []const u8, b: []const u8) bool {
    if (a.len > max_certificate_der_len or b.len > max_certificate_der_len) return false;
    if (a.len != b.len) return false;
    if (a.len == 0) return true;
    return std.crypto.timing_safe.compare(u8, a, b, .big) == .eq;
}

/// Derive the KDE Connect pairing verification key. The two SPKI values are
/// sorted lexicographically larger-first, concatenated without separators,
/// followed by the signed decimal timestamp in ASCII. The first eight
/// uppercase hexadecimal characters of SHA-256 are returned.
pub fn verificationKey(peer_spki_der: []const u8, local_spki_der: []const u8, timestamp: i64) ![verification_key_len]u8 {
    if (peer_spki_der.len == 0 or local_spki_der.len == 0) return error.EmptySpki;
    if (peer_spki_der.len > max_spki_der_len or local_spki_der.len > max_spki_der_len) return error.SpkiTooLarge;

    var larger = peer_spki_der;
    var smaller = local_spki_der;
    if (std.mem.order(u8, larger, smaller) == .lt) {
        larger = local_spki_der;
        smaller = peer_spki_der;
    }

    var timestamp_storage: [32]u8 = undefined;
    const timestamp_ascii = std.fmt.bufPrint(&timestamp_storage, "{d}", .{timestamp}) catch
        return error.TimestampTooLong;

    var hash = Sha256.init(.{});
    hash.update(larger);
    hash.update(smaller);
    hash.update(timestamp_ascii);
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);

    const hex = std.fmt.bytesToHex(digest, .upper);
    var result: [verification_key_len]u8 = undefined;
    @memcpy(result[0..], hex[0..verification_key_len]);
    return result;
}

fn validateDeviceId(device_id: []const u8) !void {
    if (device_id.len == 0) return error.InvalidDeviceId;
    if (device_id.len > max_device_id_len) return error.DeviceIdTooLong;
    if (!std.unicode.utf8ValidateSlice(device_id)) return error.InvalidDeviceId;
    if (std.mem.indexOfScalar(u8, device_id, 0) != null) return error.InvalidDeviceId;
}

fn generateWithKeyPair(key_pair: EcdsaP256.KeyPair, device_id: []const u8, noise: ?[EcdsaP256.noise_length]u8) !Identity {
    try validateDeviceId(device_id);
    var identity: Identity = .{};
    try buildCertificate(key_pair, device_id, noise, &identity.certificate);

    var point = key_pair.public_key.toUncompressedSec1();
    var pkcs8_storage: [max_private_key_der_len]u8 = undefined;
    const pkcs8 = try buildPkcs8(&key_pair, &point, &pkcs8_storage);
    const private_pem = try encodePemInto("PRIVATE KEY", pkcs8, &identity.private_key_pem_storage);
    identity.private_key_pem_len = private_pem.len;

    const certificate_pem = try encodePemInto("CERTIFICATE", identity.certificate.der(), &identity.certificate_pem_storage);
    identity.certificate_pem_len = certificate_pem.len;
    return identity;
}

const DerWriter = struct {
    buffer: []u8,
    pos: usize = 0,

    fn init(buffer: []u8) DerWriter {
        return .{ .buffer = buffer };
    }

    fn bytes(self: *const DerWriter) []const u8 {
        return self.buffer[0..self.pos];
    }

    fn writeByte(self: *DerWriter, byte: u8) !void {
        if (self.pos == self.buffer.len) return error.NoSpaceLeft;
        self.buffer[self.pos] = byte;
        self.pos += 1;
    }

    fn writeAll(self: *DerWriter, bytes_to_write: []const u8) !void {
        if (bytes_to_write.len > self.buffer.len - self.pos) return error.NoSpaceLeft;
        @memcpy(self.buffer[self.pos..][0..bytes_to_write.len], bytes_to_write);
        self.pos += bytes_to_write.len;
    }

    fn writeLength(self: *DerWriter, length: usize) !void {
        if (length < 128) return self.writeByte(@intCast(length));
        if (length <= 0xff) {
            try self.writeByte(0x81);
            return self.writeByte(@intCast(length));
        }
        if (length <= 0xffff) {
            try self.writeByte(0x82);
            try self.writeByte(@intCast(length >> 8));
            return self.writeByte(@intCast(length & 0xff));
        }
        return error.LengthTooLarge;
    }

    fn element(self: *DerWriter, tag: u8, content: []const u8) !void {
        try self.writeByte(tag);
        try self.writeLength(content.len);
        try self.writeAll(content);
    }

    fn bitString(self: *DerWriter, content: []const u8) !void {
        const content_len = std.math.add(usize, content.len, 1) catch return error.LengthTooLarge;
        try self.writeByte(0x03);
        try self.writeLength(content_len);
        try self.writeByte(0); // zero unused bits
        try self.writeAll(content);
    }

    fn constructed(self: *DerWriter, tag: u8, parts: []const []const u8) !void {
        var content_len: usize = 0;
        for (parts) |part| {
            content_len = std.math.add(usize, content_len, part.len) catch return error.LengthTooLarge;
        }
        try self.writeByte(tag);
        try self.writeLength(content_len);
        for (parts) |part| try self.writeAll(part);
    }

    fn sequence(self: *DerWriter, parts: []const []const u8) !void {
        return self.constructed(0x30, parts);
    }
};

fn tlvLength(content_len: usize) usize {
    const length_field_len: usize = if (content_len < 128)
        1
    else if (content_len <= 0xff)
        2
    else
        3;
    return 1 + length_field_len + content_len;
}

fn writeAlgorithmIdentifier(writer: *DerWriter, oid: []const u8, parameters: ?[]const u8) !void {
    const oid_len = tlvLength(oid.len);
    const parameters_len = if (parameters) |value| tlvLength(value.len) else 0;
    try writer.writeByte(0x30);
    try writer.writeLength(oid_len + parameters_len);
    try writer.element(0x06, oid);
    if (parameters) |value| try writer.element(0x06, value);
}

fn writeName(writer: *DerWriter, common_name: []const u8) !void {
    const oid_len = tlvLength(oid_common_name.len);
    const value_len = tlvLength(common_name.len);
    const attribute_content_len = oid_len + value_len;
    const attribute_len = tlvLength(attribute_content_len);
    const rdn_len = tlvLength(attribute_len);

    // Name ::= RDNSequence; one RDN containing one CN AttributeTypeAndValue.
    try writer.writeByte(0x30);
    try writer.writeLength(rdn_len);
    try writer.writeByte(0x31);
    try writer.writeLength(attribute_len);
    try writer.writeByte(0x30);
    try writer.writeLength(attribute_content_len);
    try writer.element(0x06, &oid_common_name);
    try writer.element(0x0c, common_name); // UTF8String
}

fn writeValidity(writer: *DerWriter) !void {
    const not_before = "20200101000000Z";
    const not_after = "21200101000000Z";
    const before_len = tlvLength(not_before.len);
    const after_len = tlvLength(not_after.len);
    try writer.writeByte(0x30);
    try writer.writeLength(before_len + after_len);
    try writer.element(0x18, not_before); // GeneralizedTime
    try writer.element(0x18, not_after);
}

fn writeSpki(writer: *DerWriter, point: *const UncompressedPoint) !void {
    const algorithm_content_len = tlvLength(oid_ec_public_key.len) + tlvLength(oid_prime256v1.len);
    const algorithm_len = tlvLength(algorithm_content_len);
    const bit_string_len = tlvLength(1 + point.len);
    try writer.writeByte(0x30);
    try writer.writeLength(algorithm_len + bit_string_len);
    try writeAlgorithmIdentifier(writer, &oid_ec_public_key, &oid_prime256v1);
    try writer.bitString(point);
}

fn buildTbs(device_id: []const u8, point: *const UncompressedPoint, out: []u8) ![]const u8 {
    var version_storage: [8]u8 = undefined;
    var version_writer = DerWriter.init(&version_storage);
    try version_writer.element(0xa0, &.{ 0x02, 0x01, 0x02 }); // explicit v3

    var serial_storage: [4]u8 = undefined;
    var serial_writer = DerWriter.init(&serial_storage);
    try serial_writer.element(0x02, &.{1});

    var signature_algorithm_storage: [32]u8 = undefined;
    var signature_algorithm_writer = DerWriter.init(&signature_algorithm_storage);
    try writeAlgorithmIdentifier(&signature_algorithm_writer, &oid_ecdsa_sha256, null);

    var name_storage: [max_device_id_len + 64]u8 = undefined;
    var name_writer = DerWriter.init(&name_storage);
    try writeName(&name_writer, device_id);

    var validity_storage: [64]u8 = undefined;
    var validity_writer = DerWriter.init(&validity_storage);
    try writeValidity(&validity_writer);

    var spki_storage: [128]u8 = undefined;
    var spki_writer = DerWriter.init(&spki_storage);
    try writeSpki(&spki_writer, point);

    var tbs_writer = DerWriter.init(out);
    try tbs_writer.sequence(&.{
        version_writer.bytes(),
        serial_writer.bytes(),
        signature_algorithm_writer.bytes(),
        name_writer.bytes(), // issuer == subject
        validity_writer.bytes(),
        name_writer.bytes(),
        spki_writer.bytes(),
    });
    return tbs_writer.bytes();
}

fn buildCertificate(key_pair: EcdsaP256.KeyPair, device_id: []const u8, noise: ?[EcdsaP256.noise_length]u8, certificate: *Certificate) !void {
    var point = key_pair.public_key.toUncompressedSec1();
    var tbs_storage: [max_certificate_der_len]u8 = undefined;
    const tbs = try buildTbs(device_id, &point, &tbs_storage);

    var signature_storage: [EcdsaP256.Signature.der_encoded_length_max]u8 = undefined;
    const signature = try key_pair.sign(tbs, noise);
    const signature_der = signature.toDer(&signature_storage);

    var signature_algorithm_storage: [32]u8 = undefined;
    var signature_algorithm_writer = DerWriter.init(&signature_algorithm_storage);
    try writeAlgorithmIdentifier(&signature_algorithm_writer, &oid_ecdsa_sha256, null);

    var signature_bit_storage: [EcdsaP256.Signature.der_encoded_length_max + 4]u8 = undefined;
    var signature_bit_writer = DerWriter.init(&signature_bit_storage);
    try signature_bit_writer.bitString(signature_der);

    var output = DerWriter.init(&certificate.der_storage);
    try output.sequence(&.{
        tbs,
        signature_algorithm_writer.bytes(),
        signature_bit_writer.bytes(),
    });
    certificate.der_len = output.pos;
    try parseDerInto(certificate, certificate.der());
}

fn buildPkcs8(key_pair: *const EcdsaP256.KeyPair, point: *const UncompressedPoint, out: []u8) ![]const u8 {
    var secret = key_pair.secret_key.toBytes();
    var inner_content_storage: [256]u8 = undefined;
    var inner_content_writer = DerWriter.init(&inner_content_storage);
    try inner_content_writer.element(0x02, &.{1}); // ECPrivateKey version
    try inner_content_writer.element(0x04, &secret);

    var public_storage: [68]u8 = undefined;
    var public_writer = DerWriter.init(&public_storage);
    try public_writer.bitString(point);
    try inner_content_writer.element(0xa1, public_writer.bytes()); // explicit publicKey [1]

    var inner_storage: [256]u8 = undefined;
    var inner_writer = DerWriter.init(&inner_storage);
    try inner_writer.sequence(&.{inner_content_writer.bytes()});

    var version_storage: [4]u8 = undefined;
    var version_writer = DerWriter.init(&version_storage);
    try version_writer.element(0x02, &.{0}); // OneAsymmetricKey version

    var algorithm_storage: [32]u8 = undefined;
    var algorithm_writer = DerWriter.init(&algorithm_storage);
    try writeAlgorithmIdentifier(&algorithm_writer, &oid_ec_public_key, &oid_prime256v1);

    var private_storage: [max_private_key_der_len]u8 = undefined;
    var private_writer = DerWriter.init(&private_storage);
    try private_writer.element(0x04, inner_writer.bytes());

    var outer_writer = DerWriter.init(out);
    try outer_writer.sequence(&.{
        version_writer.bytes(),
        algorithm_writer.bytes(),
        private_writer.bytes(),
    });
    return outer_writer.bytes();
}

fn encodePemInto(label: []const u8, der: []const u8, out: []u8) ![]const u8 {
    var writer = DerWriter.init(out);
    try writer.writeAll("-----BEGIN ");
    try writer.writeAll(label);
    try writer.writeAll("-----\n");

    const encoder = std.base64.standard.Encoder;
    var encoded_storage: [64]u8 = undefined;
    var offset: usize = 0;
    while (offset < der.len) {
        const chunk_len = @min(@as(usize, 48), der.len - offset);
        const encoded = encoder.encode(&encoded_storage, der[offset .. offset + chunk_len]);
        try writer.writeAll(encoded);
        try writer.writeByte('\n');
        offset += chunk_len;
    }

    try writer.writeAll("-----END ");
    try writer.writeAll(label);
    try writer.writeAll("-----\n");
    return writer.bytes();
}

const DerElement = struct {
    tag: u8,
    value: []const u8,
    encoded: []const u8,
};

const DerReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn init(data: []const u8) DerReader {
        return .{ .data = data };
    }

    fn next(self: *DerReader) !DerElement {
        if (self.pos == self.data.len) return error.EndOfDer;
        const start = self.pos;
        if (self.data.len - self.pos < 2) return error.TruncatedDer;

        const tag = self.data[self.pos];
        self.pos += 1;
        if ((tag & 0x1f) == 0x1f) return error.LengthTooLarge; // high-tag form is not needed here

        const first_length = self.data[self.pos];
        self.pos += 1;
        var content_len: usize = 0;
        if ((first_length & 0x80) == 0) {
            content_len = first_length;
        } else {
            const count: usize = first_length & 0x7f;
            if (count == 0) return error.IndefiniteLength;
            if (count > 4) return error.LengthTooLarge;
            if (count > self.data.len - self.pos) return error.TruncatedDer;
            if (self.data[self.pos] == 0) return error.NonMinimalDer;
            for (0..count) |_| {
                const byte = self.data[self.pos];
                self.pos += 1;
                if (content_len > (std.math.maxInt(usize) >> 8)) return error.LengthTooLarge;
                content_len = (content_len << 8) | byte;
            }
            if (content_len < 128) return error.NonMinimalDer;
        }

        if (content_len > max_certificate_der_len) return error.CertificateTooLarge;
        if (content_len > self.data.len - self.pos) return error.TruncatedDer;
        const value = self.data[self.pos .. self.pos + content_len];
        self.pos += content_len;
        return .{
            .tag = tag,
            .value = value,
            .encoded = self.data[start..self.pos],
        };
    }

    fn finish(self: *const DerReader) !void {
        if (self.pos != self.data.len) return error.TrailingDer;
    }
};

fn nextExpected(reader: *DerReader, tag: u8) !DerElement {
    const element = try reader.next();
    if (element.tag != tag) return error.UnexpectedDerTag;
    return element;
}

fn validateInteger(element: DerElement) !void {
    if (element.value.len == 0) return error.InvalidDer;
    if (element.value.len > 1) {
        if (element.value[0] == 0x00 and (element.value[1] & 0x80) == 0) return error.NonMinimalDer;
        if (element.value[0] == 0xff and (element.value[1] & 0x80) != 0) return error.NonMinimalDer;
    }
}

fn validateSerial(element: DerElement) !void {
    try validateInteger(element);
    if ((element.value[0] & 0x80) != 0) return error.InvalidDer;
    var nonzero = false;
    for (element.value) |byte| nonzero = nonzero or byte != 0;
    if (!nonzero) return error.InvalidDer;
}

fn validateTime(element: DerElement) !void {
    const expected_len: usize = switch (element.tag) {
        0x17 => 13, // UTCTime: YYMMDDHHMMSSZ
        0x18 => 15, // GeneralizedTime: YYYYMMDDHHMMSSZ
        else => return error.InvalidDer,
    };
    if (element.value.len != expected_len or element.value[element.value.len - 1] != 'Z') return error.InvalidDer;
    for (element.value[0 .. element.value.len - 1]) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidDer;
    }
}

fn validateValidity(element: DerElement) !void {
    if (element.tag != 0x30) return error.UnexpectedDerTag;
    var reader = DerReader.init(element.value);
    const not_before = try reader.next();
    const not_after = try reader.next();
    try reader.finish();
    try validateTime(not_before);
    try validateTime(not_after);
}

fn validateBitString(element: DerElement) !void {
    if (element.tag != 0x03 or element.value.len == 0) return error.InvalidDer;
    const unused = element.value[0];
    if (unused > 7) return error.InvalidDer;
    if (unused == 0) return;
    if (element.value.len < 2) return error.InvalidDer;

    // The high-order bits in the final byte must be zero.
    const mask: u16 = (@as(u16, 0xff) << @intCast(8 - unused)) & 0xff;
    if ((@as(u16, element.value[element.value.len - 1]) & mask) != 0) return error.InvalidDer;
}

const AlgorithmIdentifier = struct {
    oid: []const u8,
    parameters: ?DerElement,
};

fn parseAlgorithmIdentifier(element: DerElement) !AlgorithmIdentifier {
    if (element.tag != 0x30) return error.UnexpectedDerTag;
    var reader = DerReader.init(element.value);
    const oid = try nextExpected(&reader, 0x06);
    if (oid.value.len == 0) return error.InvalidDer;
    var parameters: ?DerElement = null;
    if (reader.pos < reader.data.len) parameters = try reader.next();
    try reader.finish();
    return .{ .oid = oid.value, .parameters = parameters };
}

fn copyRawCommonName(element: DerElement, out: []u8) !usize {
    if (element.value.len > out.len) return error.CommonNameTooLong;
    @memcpy(out[0..element.value.len], element.value);
    return element.value.len;
}

fn copyBmpCommonName(element: DerElement, out: []u8) !usize {
    if (element.value.len == 0 or (element.value.len & 1) != 0) return error.InvalidCommonName;
    var input_pos: usize = 0;
    var output_pos: usize = 0;
    while (input_pos < element.value.len) {
        const first = std.mem.readInt(u16, element.value[input_pos..][0..2], .big);
        input_pos += 2;
        var codepoint: u21 = first;
        if (std.unicode.utf16IsHighSurrogate(first)) {
            if (input_pos >= element.value.len) return error.InvalidCommonName;
            const second = std.mem.readInt(u16, element.value[input_pos..][0..2], .big);
            input_pos += 2;
            codepoint = std.unicode.utf16DecodeSurrogatePair(&.{ first, second }) catch return error.InvalidCommonName;
        } else if (std.unicode.utf16IsLowSurrogate(first)) {
            return error.InvalidCommonName;
        }

        const encoded_len: usize = std.unicode.utf8CodepointSequenceLength(codepoint) catch return error.InvalidCommonName;
        if (encoded_len > out.len - output_pos) return error.CommonNameTooLong;
        _ = std.unicode.utf8Encode(codepoint, out[output_pos..]) catch return error.InvalidCommonName;
        output_pos += encoded_len;
    }
    if (output_pos == 0) return error.InvalidCommonName;
    return output_pos;
}

fn copyCommonName(element: DerElement, out: []u8) !usize {
    if (element.value.len == 0) return error.InvalidCommonName;
    switch (element.tag) {
        0x0c => { // UTF8String
            if (!std.unicode.utf8ValidateSlice(element.value)) return error.InvalidCommonName;
            return copyRawCommonName(element, out);
        },
        0x13, 0x14, 0x16 => return copyRawCommonName(element, out), // PrintableString, T61String, IA5String
        0x1e => return copyBmpCommonName(element, out), // BMPString (UTF-16BE)
        else => return error.UnsupportedCommonName,
    }
}

fn parseName(name: DerElement, output: ?[]u8, output_len: ?*usize) !void {
    if (name.tag != 0x30) return error.UnexpectedDerTag;
    var reader = DerReader.init(name.value);
    var found: usize = 0;
    while (reader.pos < reader.data.len) {
        const rdn = try nextExpected(&reader, 0x31);
        var rdn_reader = DerReader.init(rdn.value);
        while (rdn_reader.pos < rdn_reader.data.len) {
            const attribute = try nextExpected(&rdn_reader, 0x30);
            var attribute_reader = DerReader.init(attribute.value);
            const oid = try nextExpected(&attribute_reader, 0x06);
            const value = try attribute_reader.next();
            try attribute_reader.finish();

            if (std.mem.eql(u8, oid.value, &oid_common_name)) {
                if (output) |out| {
                    if (found != 0) return error.MultipleCommonNames;
                    const copied_len = try copyCommonName(value, out);
                    if (output_len) |len_ptr| len_ptr.* = copied_len;
                }
                found += 1;
            }
        }
    }
    if (output != null and found == 0) return error.MissingCommonName;
}

fn validateSpki(element: DerElement) !void {
    if (element.tag != 0x30) return error.UnexpectedDerTag;
    var reader = DerReader.init(element.value);
    const algorithm_element = try nextExpected(&reader, 0x30);
    const algorithm = try parseAlgorithmIdentifier(algorithm_element);
    const bit_string = try nextExpected(&reader, 0x03);
    try reader.finish();
    try validateBitString(bit_string);

    if (std.mem.eql(u8, algorithm.oid, &oid_ec_public_key)) {
        const parameters = algorithm.parameters orelse return error.InvalidSpki;
        if (parameters.tag != 0x06 or !std.mem.eql(u8, parameters.value, &oid_prime256v1)) return error.InvalidSpki;
        if (bit_string.value.len < 2 or bit_string.value[0] != 0) return error.InvalidSpki;
        const point = bit_string.value[1..];
        if ((point.len != 65 and point.len != 33) or
            (point[0] != 0x04 and point[0] != 0x02 and point[0] != 0x03)) return error.InvalidSpki;
        _ = EcdsaP256.PublicKey.fromSec1(point) catch return error.InvalidSpki;
    }
}

fn parseDerInto(certificate: *Certificate, der: []const u8) !void {
    certificate.spki_len = 0;
    certificate.cn_len = 0;
    @memset(certificate.spki_storage[0..], 0);
    @memset(certificate.cn_storage[0..], 0);

    var outer_reader = DerReader.init(der);
    const certificate_element = try nextExpected(&outer_reader, 0x30);
    try outer_reader.finish();

    var certificate_reader = DerReader.init(certificate_element.value);
    const tbs = try nextExpected(&certificate_reader, 0x30);
    const signature_algorithm = try nextExpected(&certificate_reader, 0x30);
    const signature = try nextExpected(&certificate_reader, 0x03);
    try certificate_reader.finish();
    _ = try parseAlgorithmIdentifier(signature_algorithm);
    try validateBitString(signature);
    if (signature.value.len <= 1) return error.InvalidDer;

    var tbs_reader = DerReader.init(tbs.value);
    if (tbs_reader.pos < tbs_reader.data.len and tbs_reader.data[tbs_reader.pos] == 0xa0) {
        const version_wrapper = try nextExpected(&tbs_reader, 0xa0);
        var version_reader = DerReader.init(version_wrapper.value);
        const version = try nextExpected(&version_reader, 0x02);
        try validateInteger(version);
        try version_reader.finish();
    }

    const serial = try nextExpected(&tbs_reader, 0x02);
    try validateSerial(serial);
    const tbs_signature_algorithm = try nextExpected(&tbs_reader, 0x30);
    _ = try parseAlgorithmIdentifier(tbs_signature_algorithm);
    const issuer = try nextExpected(&tbs_reader, 0x30);
    try parseName(issuer, null, null);
    const validity = try nextExpected(&tbs_reader, 0x30);
    try validateValidity(validity);
    const subject = try nextExpected(&tbs_reader, 0x30);
    try parseName(subject, certificate.cn_storage[0..], &certificate.cn_len);
    const spki = try nextExpected(&tbs_reader, 0x30);
    if (spki.encoded.len > certificate.spki_storage.len) return error.SpkiTooLarge;
    try validateSpki(spki);

    // Unique IDs and extensions are allowed after SPKI, but their DER framing
    // must still be bounded and well formed.
    while (tbs_reader.pos < tbs_reader.data.len) _ = try tbs_reader.next();

    @memcpy(certificate.spki_storage[0..spki.encoded.len], spki.encoded);
    certificate.spki_len = spki.encoded.len;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectParseFailure(input: []const u8) !void {
    if (parseCertificate(input)) |_| {
        return error.ExpectedParseFailure;
    } else |_| {}
}

fn expectDerParseFailure(input: []const u8) !void {
    if (parseDer(input)) |_| {
        return error.ExpectedParseFailure;
    } else |_| {}
}

fn testVerifySelfSignature(certificate: *const Certificate) !void {
    var outer = DerReader.init(certificate.der());
    const certificate_element = try nextExpected(&outer, 0x30);
    try outer.finish();
    var certificate_reader = DerReader.init(certificate_element.value);
    const tbs = try nextExpected(&certificate_reader, 0x30);
    _ = try nextExpected(&certificate_reader, 0x30);
    const signature_bit = try nextExpected(&certificate_reader, 0x03);
    try certificate_reader.finish();
    if (signature_bit.value.len < 2 or signature_bit.value[0] != 0) return error.InvalidDer;
    const signature = try EcdsaP256.Signature.fromDer(signature_bit.value[1..]);

    var spki_reader = DerReader.init(certificate.spkiDer());
    const spki = try nextExpected(&spki_reader, 0x30);
    try spki_reader.finish();
    var spki_contents = DerReader.init(spki.value);
    _ = try nextExpected(&spki_contents, 0x30);
    const public_bit = try nextExpected(&spki_contents, 0x03);
    try spki_contents.finish();
    if (public_bit.value.len != 66 or public_bit.value[0] != 0) return error.InvalidDer;
    const public_key = try EcdsaP256.PublicKey.fromSec1(public_bit.value[1..]);
    try signature.verify(tbs.encoded, public_key);
}

fn testCheckPrivateKey(identity: *const Identity) !void {
    const pem = identity.privateKeyPem();
    const begin = "-----BEGIN PRIVATE KEY-----\n";
    const end = "-----END PRIVATE KEY-----\n";
    try testing.expect(std.mem.startsWith(u8, pem, begin));
    try testing.expect(std.mem.endsWith(u8, pem, end));
    const body_start = begin.len;
    const body_end = std.mem.indexOf(u8, pem, end) orelse return error.InvalidPem;
    const decoder = std.base64.standard.decoderWithIgnore(pem_whitespace);
    var der_storage: [max_private_key_der_len]u8 = undefined;
    const decoded_len = try decoder.decode(&der_storage, pem[body_start..body_end]);
    const der = der_storage[0..decoded_len];

    var outer = DerReader.init(der);
    const private_key_info = try nextExpected(&outer, 0x30);
    try outer.finish();
    var info = DerReader.init(private_key_info.value);
    const version = try nextExpected(&info, 0x02);
    try testing.expectEqualSlices(u8, &.{0}, version.value);
    const algorithm_element = try nextExpected(&info, 0x30);
    const algorithm = try parseAlgorithmIdentifier(algorithm_element);
    try testing.expect(std.mem.eql(u8, algorithm.oid, &oid_ec_public_key));
    try testing.expect(algorithm.parameters != null);
    try testing.expect(std.mem.eql(u8, algorithm.parameters.?.value, &oid_prime256v1));
    const private_octets = try nextExpected(&info, 0x04);
    try info.finish();

    var inner_outer = DerReader.init(private_octets.value);
    const inner = try nextExpected(&inner_outer, 0x30);
    try inner_outer.finish();
    var inner_reader = DerReader.init(inner.value);
    const inner_version = try nextExpected(&inner_reader, 0x02);
    try testing.expectEqualSlices(u8, &.{1}, inner_version.value);
    const secret = try nextExpected(&inner_reader, 0x04);
    try testing.expectEqual(@as(usize, 32), secret.value.len);
    const public_wrapper = try nextExpected(&inner_reader, 0xa1);
    try inner_reader.finish();
    var public_reader = DerReader.init(public_wrapper.value);
    const public_bit = try nextExpected(&public_reader, 0x03);
    try public_reader.finish();
    try testing.expectEqual(@as(usize, 66), public_bit.value.len);

    var spki_outer = DerReader.init(identity.certificate.spkiDer());
    const spki = try nextExpected(&spki_outer, 0x30);
    try spki_outer.finish();
    var spki_contents = DerReader.init(spki.value);
    _ = try nextExpected(&spki_contents, 0x30);
    const certificate_public_bit = try nextExpected(&spki_contents, 0x03);
    try spki_contents.finish();
    try testing.expectEqualSlices(u8, certificate_public_bit.value, public_bit.value);
}

test "deterministic identity round trips DER, PEM, and self signature" {
    var seed: [EcdsaP256.KeyPair.seed_length]u8 = undefined;
    for (&seed, 0..) |*byte, index| byte.* = @intCast(index + 1);
    const device_id = "0123456789abcdef0123456789abcdef";
    var identity = try generateDeterministic(seed, device_id);

    try testing.expectEqualStrings(device_id, identity.certificate.commonName());
    try testing.expectEqual(@as(usize, 91), identity.certificate.spkiDer().len);
    try testing.expect(std.mem.startsWith(u8, identity.certificatePem(), certificate_begin_marker));
    try testing.expect(std.mem.endsWith(u8, identity.certificatePem(), "-----END CERTIFICATE-----\n"));
    try testVerifySelfSignature(&identity.certificate);
    try testCheckPrivateKey(&identity);

    const from_der = try parseDer(identity.certificate.der());
    const from_pem = try parsePem(identity.certificatePem());
    const from_auto_der = try parseCertificate(identity.certificate.der());
    const from_auto_pem = try parseCertificate(identity.certificatePem());
    try testing.expectEqualStrings(device_id, from_der.commonName());
    try testing.expectEqualSlices(u8, identity.certificate.spkiDer(), from_pem.spkiDer());
    try testing.expectEqualSlices(u8, identity.certificate.der(), from_pem.der());
    try testing.expect(from_der.eql(&from_pem));
    try testing.expect(from_auto_der.eql(&from_auto_pem));

    var encoded_storage: [max_certificate_pem_len]u8 = undefined;
    const encoded_pem = try encodeCertificatePem(identity.certificate.der(), &encoded_storage);
    const from_encoded = try parsePem(encoded_pem);
    try testing.expect(from_der.eql(&from_encoded));

    var spaced_storage: [max_certificate_pem_len + 32]u8 = undefined;
    const body_start = certificate_begin_marker.len + 1;
    const spaced_pem = try std.fmt.bufPrint(
        &spaced_storage,
        " \r\n{s}\r\n \t{s}\r\n \t",
        .{ certificate_begin_marker, identity.certificatePem()[body_start..] },
    );
    const from_spaced = try parsePem(spaced_pem);
    try testing.expect(from_der.eql(&from_spaced));

    var changed = from_der;
    changed.der_storage[changed.der_len - 1] ^= 1;
    try testing.expect(!from_der.eql(&changed));
}

test "random generation produces a parseable identity" {
    var identity = try generate(testing.io, "random-device-id");
    try testing.expectEqualStrings("random-device-id", identity.certificate.commonName());
    const parsed = try parseCertificate(identity.certificatePem());
    try testing.expect(identity.certificate.eql(&parsed));
    try testVerifySelfSignature(&identity.certificate);
}

test "verification key fixed vector is order independent" {
    const spki_prefix = "3059" ++
        "3013" ++
        "06072a8648ce3d0201" ++
        "06082a8648ce3d030107" ++
        "034200";
    const peer_point = "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5";
    const local_point = "2927b10512bae3eddcfe467828128bad2903269919f7086069c8c4df6c732838c7787964eaac00e5921fb1498a60f4606766b3d9685001558d1a974e7341513e";
    var peer_storage: [91]u8 = undefined;
    var local_storage: [91]u8 = undefined;
    const peer = try std.fmt.hexToBytes(&peer_storage, spki_prefix ++ "04" ++ peer_point);
    const local = try std.fmt.hexToBytes(&local_storage, spki_prefix ++ "04" ++ local_point);
    try testing.expectEqual(@as(usize, 91), peer.len);
    try testing.expectEqual(@as(usize, 91), local.len);
    _ = try EcdsaP256.PublicKey.fromSec1(peer[26..]);
    _ = try EcdsaP256.PublicKey.fromSec1(local[26..]);

    const key = try verificationKey(peer, local, 1700000000);
    const reversed = try verificationKey(local, peer, 1700000000);
    try testing.expectEqualSlices(u8, &key, &reversed);
    try testing.expectEqualStrings("E670B72C", &key);

    // The generator point sorts after the other fixed point. Check the vector
    // independently of verificationKey's streaming implementation as well.
    try testing.expect(std.mem.order(u8, peer, local) == .gt);
    var input_storage: [91 + 91 + 10]u8 = undefined;
    @memcpy(input_storage[0..91], peer);
    @memcpy(input_storage[91..182], local);
    @memcpy(input_storage[182..], "1700000000");
    var direct_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&input_storage, &direct_digest, .{});
    const direct_hex = std.fmt.bytesToHex(direct_digest, .upper);
    try testing.expectEqualStrings("E670B72C", direct_hex[0..verification_key_len]);
}

test "verification key enforces SPKI bounds and decimal timestamps" {
    try testing.expectError(error.EmptySpki, verificationKey("", "abc", 1));
    var oversized: [max_spki_der_len + 1]u8 = @splat(1);
    try testing.expectError(error.SpkiTooLarge, verificationKey(&oversized, "abc", 1));
    const key = try verificationKey("a", "b", -42);
    try testing.expectEqual(@as(usize, verification_key_len), key.len);
    for (key) |byte| try testing.expect(std.ascii.isHex(byte));
}

test "malformed DER and PEM inputs are rejected without overreads" {
    const seed: [EcdsaP256.KeyPair.seed_length]u8 = @splat(7);
    var identity = try generateDeterministic(seed, "malformed-test-device");
    const valid = identity.certificate.der();

    for (0..valid.len) |length| try expectDerParseFailure(valid[0..length]);

    var changed_storage: [max_certificate_der_len]u8 = @splat(0);
    @memcpy(changed_storage[0..valid.len], valid);
    changed_storage[0] = 0x31;
    try expectDerParseFailure(changed_storage[0..valid.len]);
    changed_storage[0] = valid[0];
    changed_storage[1] = 0x80;
    try expectDerParseFailure(changed_storage[0..valid.len]);
    changed_storage[1] = valid[1];
    changed_storage[2] = 0xff;
    try expectDerParseFailure(changed_storage[0..valid.len]);

    var trailing_storage: [max_certificate_der_len + 1]u8 = @splat(0);
    @memcpy(trailing_storage[0..valid.len], valid);
    trailing_storage[valid.len] = 0;
    try expectDerParseFailure(trailing_storage[0 .. valid.len + 1]);

    const malformed: []const []const u8 = &.{
        "",
        "\x30",
        "\x30\x00",
        "\x30\x03\x02\x01\x01",
        "\x30\x80",
        "\x30\x82\x01\x00",
        "\x30\x81\x01\x00",
        "\x31\x00",
    };
    for (malformed) |input| try expectDerParseFailure(input);

    try expectParseFailure("-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----\n");
    try expectParseFailure("-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n");
    try expectParseFailure("-----BEGIN CERTIFICATE-----\nAA==\n");
    try expectParseFailure("-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----\ntrailing");

    var trailing_pem_storage: [max_certificate_pem_len + 16]u8 = undefined;
    const trailing_pem = try std.fmt.bufPrint(&trailing_pem_storage, "{s}garbage", .{identity.certificatePem()});
    try expectParseFailure(trailing_pem);

    var oversized: [max_certificate_pem_len + 1]u8 = @splat('A');
    try testing.expectError(error.InputTooLarge, parseCertificate(&oversized));
}

test "device ID and output bounds are enforced" {
    try testing.expectError(error.InvalidDeviceId, generateDeterministic(@splat(1), ""));
    var long_id: [max_device_id_len + 1]u8 = @splat('x');
    try testing.expectError(error.DeviceIdTooLong, generateDeterministic(@splat(1), &long_id));
    try testing.expectError(error.InvalidDeviceId, generateDeterministic(@splat(1), "bad\x00id"));

    var tiny: [4]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, encodeCertificatePem("abc", &tiny));
    try testing.expectError(error.InvalidDer, encodeCertificatePem("", &tiny));
}

test "long device IDs and BMP common names stay bounded" {
    var long_id: [max_device_id_len]u8 = @splat('x');
    var identity = try generateDeterministic(@splat(9), &long_id);
    try testing.expectEqual(max_device_id_len, identity.certificate.commonName().len);
    const parsed = try parseDer(identity.certificate.der());
    try testing.expectEqualSlices(u8, &long_id, parsed.commonName());
    const reparsed_pem = try parsePem(identity.certificatePem());
    try testing.expect(parsed.eql(&reparsed_pem));

    var out: [max_common_name_len]u8 = undefined;
    const bmp = DerElement{
        .tag = 0x1e,
        .value = &.{ 0x00, 'A', 0xd8, 0x3d, 0xdc, 0xa9 },
        .encoded = &.{},
    };
    const bmp_len = try copyCommonName(bmp, &out);
    try testing.expectEqualSlices(u8, &.{ 'A', 0xf0, 0x9f, 0x92, 0xa9 }, out[0..bmp_len]);

    const dangling = DerElement{
        .tag = 0x1e,
        .value = &.{ 0xd8, 0x00 },
        .encoded = &.{},
    };
    try testing.expectError(error.InvalidCommonName, copyCommonName(dangling, &out));
}

test "certificate equality handles length and content differences" {
    try testing.expect(certificatesEqual("abc", "abc"));
    try testing.expect(!certificatesEqual("abc", "abd"));
    try testing.expect(!certificatesEqual("abc", "ab"));
    try testing.expect(!certificatesEqual("abc", "abc\x00"));
}
