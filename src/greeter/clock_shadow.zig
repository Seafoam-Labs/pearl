//! Contrast detection for the login-screen clock drop shadow. Pure pixel and
//! color math so it can be unit-tested without a display.
const std = @import("std");

/// A shadow is needed when the background luminance sits this close to the
/// clock text luminance: white-on-white and dark-on-dark both wash out.
pub const margin = 0.45;

pub fn rgbaLuminance(r: f32, g: f32, b: f32) f64 {
    return @as(f64, r) * 0.2126 + @as(f64, g) * 0.7152 + @as(f64, b) * 0.0722;
}

pub fn colorRgb(hex: []const u8) ?[3]u8 {
    if (hex.len != 7 or hex[0] != '#') return null;
    const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return null;
    const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return null;
    const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return null;
    return .{ r, g, b };
}

pub fn colorLuminance(hex: []const u8) ?f64 {
    const rgb = colorRgb(hex) orelse return null;
    return rgbaLuminance(@as(f32, @floatFromInt(rgb[0])) / 255, @as(f32, @floatFromInt(rgb[1])) / 255, @as(f32, @floatFromInt(rgb[2])) / 255);
}

pub fn needed(text: f64, background: f64) bool {
    return @abs(text - background) < margin;
}

/// Dark clock text on a dark wallpaper cannot be rescued by a shadow without
/// a neon rim; the floating clock switches to light text instead.
pub fn needsLightClock(text: f64, background: f64) bool {
    return text < 0.5 and background < 0.5;
}

/// Samples the top-center band of an 8-bit RGB/RGBA image, where the clock
/// sits on a cover-fit wallpaper. Fully transparent pixels reveal the theme
/// background and are skipped; null means nothing opaque was sampled.
pub fn imageLuminance(pixels: []const u8, stride: usize, channels: usize, width: usize, height: usize) ?f64 {
    if (width == 0 or height == 0) return null;
    const row_end = @max(1, height * 3 / 10);
    const col_start = width / 5;
    const col_end = @max(col_start + 1, width * 4 / 5);
    const y_step = @max(1, row_end / 32);
    const x_step = @max(1, (col_end - col_start) / 64);
    var total: f64 = 0;
    var samples: usize = 0;
    var y: usize = 0;
    while (y < row_end) : (y += y_step) {
        var x = col_start;
        while (x < col_end) : (x += x_step) {
            const off = y * stride + x * channels;
            if (channels == 4 and pixels[off + 3] == 0) continue;
            total += rgbaLuminance(@as(f32, @floatFromInt(pixels[off])) / 255, @as(f32, @floatFromInt(pixels[off + 1])) / 255, @as(f32, @floatFromInt(pixels[off + 2])) / 255);
            samples += 1;
        }
    }
    if (samples == 0) return null;
    return total / @as(f64, @floatFromInt(samples));
}

test "colorLuminance" {
    try std.testing.expectApproxEqAbs(@as(f64, 1), colorLuminance("#ffffff").?, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0), colorLuminance("#000000").?, 0.001);
    try std.testing.expect(colorLuminance("#123456").? < 0.2);
    try std.testing.expect(colorLuminance("white") == null);
}

test "needed matches wash-out pairs only" {
    try std.testing.expect(needed(0.9, 1.0));
    try std.testing.expect(needed(0.1, 0.05));
    try std.testing.expect(!needed(0.9, 0.1));
    try std.testing.expect(!needed(0.1, 0.9));
}

test "needsLightClock only for dark-on-dark" {
    try std.testing.expect(needsLightClock(0.1, 0.05));
    try std.testing.expect(!needsLightClock(0.1, 0.9));
    try std.testing.expect(!needsLightClock(0.9, 0.05));
    try std.testing.expect(!needsLightClock(0.9, 1.0));
}

test "imageLuminance samples the clock region" {
    const w = 10;
    const h = 10;
    const stride = w * 3;
    var pixels: [stride * h]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const v: u8 = if (y < 5) 255 else 0;
            @memset(pixels[y * stride + x * 3 ..][0..3], v);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), imageLuminance(&pixels, stride, 3, w, h).?, 0.001);
    for (0..h) |y| {
        for (0..w) |x| {
            const v: u8 = if (y < 5) 0 else 255;
            @memset(pixels[y * stride + x * 3 ..][0..3], v);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 0), imageLuminance(&pixels, stride, 3, w, h).?, 0.001);
}

test "imageLuminance handles a one-pixel wallpaper" {
    const white = [_]u8{ 255, 255, 255 };
    try std.testing.expectApproxEqAbs(@as(f64, 1), imageLuminance(&white, 3, 3, 1, 1).?, 0.001);
    const dark = [_]u8{ 28, 26, 34 };
    try std.testing.expect(imageLuminance(&dark, 3, 3, 1, 1).? < 0.2);
}

test "imageLuminance skips transparent pixels" {
    var pixels: [4 * 4 * 4]u8 = @splat(0);
    try std.testing.expect(imageLuminance(&pixels, 16, 4, 4, 4) == null);
    for (0..4) |y| {
        for (0..4) |x| {
            @memset(pixels[y * 16 + x * 4 ..][0..3], 255);
            pixels[y * 16 + x * 4 + 3] = 255;
        }
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), imageLuminance(&pixels, 16, 4, 4, 4).?, 0.001);
}
