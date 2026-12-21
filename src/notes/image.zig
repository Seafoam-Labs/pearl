//! GTK-free image intake bounds. The host decodes pixels with GdkPixbuf and
//! re-encodes a metadata-free PNG; this module decides from the container
//! header alone whether a file is even allowed to reach the decoder. That
//! keeps a decompression bomb or a mislabeled file from being decoded first.
const std = @import("std");
const model = @import("model.zig");

pub const max_source_bytes: usize = 64 * 1024 * 1024;
pub const max_dimension: u32 = model.max_image_dimension;

pub const Format = enum { png, jpeg, webp, gif };

pub const Info = struct {
    format: Format,
    width: u32,
    height: u32,
};

pub const Error = error{
    UnsupportedFormat,
    CorruptHeader,
    ImageTooLarge,
    EmptyImage,
    InvalidDimensions,
};

pub fn detect(bytes: []const u8) ?Format {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff) return .jpeg;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (bytes.len >= 6 and (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a"))) return .gif;
    return null;
}

fn be16(bytes: []const u8) u16 {
    return (@as(u16, bytes[0]) << 8) | bytes[1];
}

fn be32(bytes: []const u8) u32 {
    return (@as(u32, bytes[0]) << 24) | (@as(u32, bytes[1]) << 16) | (@as(u32, bytes[2]) << 8) | bytes[3];
}

fn le16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

/// Parse the pixel dimensions from the container header without allocating
/// or decoding pixels.
pub fn dimensions(bytes: []const u8) Error!Info {
    if (bytes.len == 0) return error.EmptyImage;
    if (bytes.len > max_source_bytes) return error.ImageTooLarge;
    const format = detect(bytes) orelse return error.UnsupportedFormat;
    var width: u32 = 0;
    var height: u32 = 0;
    switch (format) {
        .png => {
            if (bytes.len < 24 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.CorruptHeader;
            width = be32(bytes[16..20]);
            height = be32(bytes[20..24]);
        },
        .gif => {
            if (bytes.len < 10) return error.CorruptHeader;
            width = le16(bytes[6..8]);
            height = le16(bytes[8..10]);
        },
        .jpeg => {
            // Walk the marker segments until a start-of-frame marker.
            var i: usize = 2;
            while (i + 4 <= bytes.len) {
                if (bytes[i] != 0xff) return error.CorruptHeader;
                while (i < bytes.len and bytes[i] == 0xff) i += 1;
                if (i >= bytes.len) return error.CorruptHeader;
                const marker = bytes[i];
                i += 1;
                if (marker == 0xd8 or marker == 0x01 or (marker >= 0xd0 and marker <= 0xd7)) continue;
                if (marker == 0xd9 or marker == 0xda) return error.CorruptHeader;
                if (i + 2 > bytes.len) return error.CorruptHeader;
                const length = be16(bytes[i .. i + 2]);
                if (length < 2 or i + length > bytes.len) return error.CorruptHeader;
                const is_sof = (marker >= 0xc0 and marker <= 0xc3) or (marker >= 0xc5 and marker <= 0xc7) or (marker >= 0xc9 and marker <= 0xcb) or (marker >= 0xcd and marker <= 0xcf);
                if (is_sof) {
                    if (length < 7) return error.CorruptHeader;
                    height = be16(bytes[i + 3 .. i + 5]);
                    width = be16(bytes[i + 5 .. i + 7]);
                    break;
                }
                i += length;
            }
            if (width == 0 or height == 0) return error.CorruptHeader;
        },
        .webp => {
            if (bytes.len < 30) return error.CorruptHeader;
            const chunk = bytes[12..16];
            if (std.mem.eql(u8, chunk, "VP8 ")) {
                if (bytes[23] != 0x9d or bytes[24] != 0x01 or bytes[25] != 0x2a) return error.CorruptHeader;
                width = le16(bytes[26..28]) & 0x3fff;
                height = le16(bytes[28..30]) & 0x3fff;
            } else if (std.mem.eql(u8, chunk, "VP8L")) {
                if (bytes[20] != 0x2f) return error.CorruptHeader;
                const bits = std.mem.readInt(u32, bytes[21..25], .little);
                width = (bits & 0x3fff) + 1;
                height = ((bits >> 14) & 0x3fff) + 1;
            } else if (std.mem.eql(u8, chunk, "VP8X")) {
                width = (@as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16)) + 1;
                height = (@as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16)) + 1;
            } else return error.UnsupportedFormat;
        },
    }
    if (width == 0 or height == 0) return error.InvalidDimensions;
    return .{ .format = format, .width = width, .height = height };
}

/// Full pre-decode admission check: supported container, bounded source size,
/// bounded pixel dimensions (before any allocation proportional to pixels).
pub fn validateSource(bytes: []const u8) Error!Info {
    const info = try dimensions(bytes);
    if (info.width > max_dimension or info.height > max_dimension) return error.ImageTooLarge;
    // Refuse absurd megapixel counts even if each side fits the dimension cap
    // (nothing here should exceed the 4096x4096 square; kept explicit).
    if (@as(u64, info.width) * @as(u64, info.height) > 4096 * 4096) return error.ImageTooLarge;
    return info;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn pngHeader(w: u32, h: u32) [33]u8 {
    var out: [33]u8 = @splat(0);
    @memcpy(out[0..8], "\x89PNG\r\n\x1a\n");
    @memcpy(out[12..16], "IHDR");
    std.mem.writeInt(u32, out[16..20], w, .big);
    std.mem.writeInt(u32, out[20..24], h, .big);
    return out;
}

test "PNG, GIF, JPEG and WebP headers are parsed without pixel data" {
    const png = pngHeader(640, 360);
    const info = try validateSource(&png);
    try std.testing.expectEqual(Format.png, info.format);
    try std.testing.expectEqual(@as(u32, 640), info.width);
    try std.testing.expectEqual(@as(u32, 360), info.height);

    var gif: [16]u8 = @splat(0);
    @memcpy(gif[0..6], "GIF89a");
    std.mem.writeInt(u16, gif[6..8], 320, .little);
    std.mem.writeInt(u16, gif[8..10], 200, .little);
    const gif_info = try validateSource(&gif);
    try std.testing.expectEqual(Format.gif, gif_info.format);
    try std.testing.expectEqual(@as(u32, 320), gif_info.width);
    try std.testing.expectEqual(@as(u32, 200), gif_info.height);

    // Minimal JPEG: SOI, APP0 stub, SOF0 with dimensions, EOI.
    const jpeg = [_]u8{
        0xff, 0xd8,
        0xff, 0xe0,
        0x00, 0x10,
        'J',  'F',
        'I',  'F',
        0x00, 0x01,
        0x01, 0x00,
        0x00, 0x01,
        0x00, 0x01,
        0x00, 0x00,
        0xff, 0xc0,
        0x00, 0x0b,
        0x08, 0x01,
        0x2c, 0x00,
        0xc8, 0x01,
        0x01, 0x11,
        0x00, 0xff,
        0xd9,
    };
    const jpeg_info = try validateSource(&jpeg);
    try std.testing.expectEqual(Format.jpeg, jpeg_info.format);
    try std.testing.expectEqual(@as(u32, 200), jpeg_info.width);
    try std.testing.expectEqual(@as(u32, 300), jpeg_info.height);

    // Minimal VP8X WebP header.
    var webp: [32]u8 = @splat(0);
    @memcpy(webp[0..4], "RIFF");
    @memcpy(webp[8..12], "WEBP");
    @memcpy(webp[12..16], "VP8X");
    // VP8X stores width-1 (399 = 0x00018f) and height-1 (299 = 0x00012b)
    // as 24-bit little-endian values.
    webp[24] = 0x8f;
    webp[25] = 0x01;
    webp[27] = 0x2b;
    webp[28] = 0x01;
    const webp_info = try validateSource(&webp);
    try std.testing.expectEqual(Format.webp, webp_info.format);
    try std.testing.expectEqual(@as(u32, 400), webp_info.width);
    try std.testing.expectEqual(@as(u32, 300), webp_info.height);
}

test "image admission rejects empty, huge, corrupt and unsupported input" {
    try std.testing.expectError(error.EmptyImage, validateSource(""));
    try std.testing.expectError(error.UnsupportedFormat, validateSource("<svg></svg>"));
    try std.testing.expectError(error.UnsupportedFormat, validateSource("hello world, not an image"));
    try std.testing.expectError(error.CorruptHeader, validateSource("\x89PNG\r\n\x1a\nshort"));
    const big = pngHeader(4097, 100);
    try std.testing.expectError(error.ImageTooLarge, validateSource(&big));
    const zero = pngHeader(0, 10);
    try std.testing.expectError(error.InvalidDimensions, validateSource(&zero));
    // A PNG with a bad IHDR name is corrupt rather than silently accepted.
    var bad = pngHeader(10, 10);
    @memcpy(bad[12..16], "IDAT");
    try std.testing.expectError(error.CorruptHeader, validateSource(&bad));
    // A GIF is limited to 16-bit dimensions by its header; 65535 is over cap.
    var wide: [16]u8 = @splat(0);
    @memcpy(wide[0..6], "GIF87a");
    std.mem.writeInt(u16, wide[6..8], 65535, .little);
    std.mem.writeInt(u16, wide[8..10], 10, .little);
    try std.testing.expectError(error.ImageTooLarge, validateSource(&wide));
    const max = pngHeader(4096, 4096);
    const ok = try validateSource(&max);
    try std.testing.expectEqual(@as(u32, 4096), ok.width);
}
