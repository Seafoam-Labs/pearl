//! Host-side image intake for Sticky Notes. `image.zig` performs the pure,
//! pre-decode admission check; this module decodes with GdkPixbuf and always
//! re-encodes a fresh, metadata-free PNG before the blob reaches the store.
const std = @import("std");
const gdkpixbuf = @import("gdkpixbuf2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const image = @import("../image.zig");
const model = @import("../model.zig");
const tr = @import("../../desktop/text.zig").tr;

pub const Error = error{
    UnsupportedFormat,
    CorruptHeader,
    ImageTooLarge,
    EmptyImage,
    InvalidDimensions,
    DecodeFailed,
    EncodeFailed,
    OutOfMemory,
};

pub const Prepared = struct {
    bytes: []u8,
    name: []u8,
    width: u32,
    height: u32,

    pub fn deinit(self: *Prepared, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.name);
    }
};

/// Validate, decode, bound and re-encode an image. The returned PNG contains
/// only pixel data: GdkPixbuf's PNG saver never carries source metadata.
pub fn prepare(alloc: std.mem.Allocator, source: []const u8, name: []const u8) Error!Prepared {
    const info = image.validateSource(source) catch |err| return switch (err) {
        error.UnsupportedFormat => error.UnsupportedFormat,
        error.CorruptHeader => error.CorruptHeader,
        error.ImageTooLarge => error.ImageTooLarge,
        error.EmptyImage => error.EmptyImage,
        error.InvalidDimensions => error.InvalidDimensions,
    };
    if (source.len > image.max_source_bytes) return error.ImageTooLarge;
    const loader = gdkpixbuf.PixbufLoader.new();
    defer loader.as(gobject.Object).unref();
    var err: ?*glib.Error = null;
    defer if (err) |v| v.free();
    if (loader.write(source.ptr, source.len, &err) == 0) return error.DecodeFailed;
    if (loader.close(&err) == 0) return error.DecodeFailed;
    const pixbuf = loader.getPixbuf() orelse return error.DecodeFailed;
    const pw = pixbuf.getWidth();
    const ph = pixbuf.getHeight();
    if (pw <= 0 or ph <= 0) return error.DecodeFailed;
    // Decoded dimensions must match the admitted header and remain bounded.
    if (@as(u32, @intCast(pw)) != info.width or @as(u32, @intCast(ph)) != info.height) return error.CorruptHeader;
    if (pw > model.max_image_dimension or ph > model.max_image_dimension) return error.ImageTooLarge;
    var out_ptr: [*]u8 = undefined;
    var out_len: usize = 0;
    if (gdkpixbuf.Pixbuf.saveToBufferv(pixbuf, &out_ptr, &out_len, "png", null, null, &err) == 0) return error.EncodeFailed;
    defer glib.free(@ptrCast(out_ptr));
    if (out_len == 0) return error.EncodeFailed;
    if (out_len > model.max_image_bytes) return error.ImageTooLarge;
    const bytes = alloc.dupe(u8, out_ptr[0..out_len]) catch return error.OutOfMemory;
    const base = std.fs.path.basename(name);
    const clean = if (base.len == 0 or base.len > model.max_image_name) "image.png" else base;
    const owned_name = alloc.dupe(u8, clean) catch {
        alloc.free(bytes);
        return error.OutOfMemory;
    };
    return .{ .bytes = bytes, .name = owned_name, .width = @intCast(pw), .height = @intCast(ph) };
}

/// User-facing wording for intake failures, also used by tests.
pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedFormat => tr("Images must be PNG, JPEG, WebP or GIF"),
        error.ImageTooLarge => tr("Images are limited to 4096 × 4096 and 10 MiB after optimization"),
        error.EmptyImage, error.CorruptHeader, error.InvalidDimensions, error.DecodeFailed => tr("That image could not be read"),
        error.EncodeFailed => tr("That image could not be prepared for notes"),
        error.TooManyImages => tr("A note can hold up to 8 images"),
        error.ImageQuotaExceeded => tr("The notes image budget is full"),
        else => tr("The image could not be added"),
    };
}

test "intake prepares bounded PNG bytes and maps user-facing errors" {
    const t = std.testing;
    const pixbuf = gdkpixbuf.Pixbuf.new(.rgb, 0, 8, 2, 2) orelse return error.SkipZigTest;
    defer pixbuf.as(gobject.Object).unref();
    var out_ptr: [*]u8 = undefined;
    var out_len: usize = 0;
    var err: ?*glib.Error = null;
    defer if (err) |value| value.free();
    if (gdkpixbuf.Pixbuf.saveToBufferv(pixbuf, &out_ptr, &out_len, "png", null, null, &err) == 0) return error.SkipZigTest;
    defer glib.free(@ptrCast(out_ptr));

    var prepared = try prepare(t.allocator, out_ptr[0..out_len], "dir/photo metadata.png");
    defer prepared.deinit(t.allocator);
    try t.expectEqual(@as(u32, 2), prepared.width);
    try t.expectEqual(@as(u32, 2), prepared.height);
    try t.expect(std.mem.startsWith(u8, prepared.bytes, "\x89PNG\r\n\x1a\n"));
    try t.expectEqualStrings("photo metadata.png", prepared.name);

    try t.expectError(error.UnsupportedFormat, prepare(t.allocator, "not an image", "x"));
    try t.expectError(error.CorruptHeader, prepare(t.allocator, "\x89PNG\r\n\x1a\nshort", "x"));
    try t.expectError(error.EmptyImage, prepare(t.allocator, "", "x"));
    try t.expectEqualStrings("Images must be PNG, JPEG, WebP or GIF", message(error.UnsupportedFormat));
    try t.expectEqualStrings("The image could not be added", message(error.OutOfMemory));
}
