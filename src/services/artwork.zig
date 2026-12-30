//! One cancellable worker, 2 MiB input, validated PNG/JPEG dimensions, 256px output.
//! Local files read directly; http(s) art streams through GVFS under the same bounds.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const pixbuf = @import("gdkpixbuf2");
const Text = @import("policy.zig").Text;
const a = std.heap.c_allocator;
const limit = 2 * 1024 * 1024;
const Job = struct { art: *Art, uri: Text(512), epoch: u64, cancel: *gio.Cancellable };
pub const Art = struct {
    app: *gio.Application = undefined,
    context: *anyopaque = undefined,
    changed: *const fn (*anyopaque) void = undefined,
    uri: Text(512) = .{},
    epoch: u64 = 0,
    job: ?*Job = null,
    image: ?*pixbuf.Pixbuf = null,
    pub fn want(self: *Art, uri: []const u8) void {
        if (std.mem.eql(u8, self.uri.slice(), uri)) return;
        self.uri.set(uri);
        self.epoch += 1;
        if (self.image) |image| image.unref();
        self.image = null;
        if (self.job) |job| job.cancel.cancel() else self.launch();
    }
    fn launch(self: *Art) void {
        const uri = self.uri.slice();
        const remote = std.mem.startsWith(u8, uri, "http://") or std.mem.startsWith(u8, uri, "https://");
        if ((!remote and !std.mem.startsWith(u8, uri, "file:///")) or self.uri.len >= 512) return;
        const job = a.create(Job) catch return;
        job.* = .{ .art = self, .uri = self.uri, .epoch = self.epoch, .cancel = gio.Cancellable.new() };
        self.job = job;
        self.app.hold();
        const task = gio.Task.new(null, job.cancel, completed, job);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(job, null);
        task.runInThread(work);
        task.unref();
    }
    fn work(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, _: ?*gio.Cancellable) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(data.?));
        task.returnPointer(load(job), null);
    }
    fn load(job: *Job) ?*pixbuf.Pixbuf {
        const bytes = a.alloc(u8, limit + 1) catch return null;
        defer a.free(bytes);
        const used = if (std.mem.startsWith(u8, job.uri.slice(), "file:///")) readLocal(job, bytes) else readRemote(job, bytes);
        if (used == 0 or used > limit or !dimensions(bytes[0..used])) return null;
        const storage = glib.Bytes.new(bytes.ptr, used);
        defer storage.unref();
        const stream = gio.MemoryInputStream.newFromBytes(storage);
        defer stream.unref();
        var err: ?*glib.Error = null;
        const image = pixbuf.Pixbuf.newFromStreamAtScale(stream.as(gio.InputStream), 256, 256, 1, job.cancel, &err);
        if (err) |e| e.free();
        return image;
    }
    fn readLocal(job: *Job, bytes: []u8) usize {
        const file = gio.File.newForUri(job.uri.z());
        defer file.unref();
        const path = file.getPath() orelse return 0;
        defer glib.free(path);
        // O_NONBLOCK prevents malicious FIFO/device opens from hanging a worker.
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, @as(c_uint, 0));
        if (fd < 0) return 0;
        defer _ = std.c.close(fd);
        var stat: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &stat) != 0 or !stat.mask.TYPE or !stat.mask.SIZE or stat.mode & std.c.S.IFMT != std.c.S.IFREG or stat.size < 1 or stat.size > limit) return 0;
        var used: usize = 0;
        while (used < bytes.len) {
            if (job.cancel.isCancelled() != 0) return 0;
            const n = std.c.read(fd, bytes[used..].ptr, @min(65536, bytes.len - used));
            if (n < 0) return 0;
            if (n == 0) break;
            used += @intCast(n);
        }
        return used;
    }
    fn readRemote(job: *Job, bytes: []u8) usize {
        const file = gio.File.newForUri(job.uri.z());
        defer file.unref();
        var err: ?*glib.Error = null;
        const stream = file.read(job.cancel, &err) orelse {
            if (err) |e| e.free();
            return 0;
        };
        defer stream.unref();
        const input = stream.as(gio.InputStream);
        var used: usize = 0;
        while (used < bytes.len) {
            if (job.cancel.isCancelled() != 0) return 0;
            const n = input.read(bytes[used..].ptr, bytes.len - used, job.cancel, &err);
            if (err) |e| {
                e.free();
                return 0;
            }
            if (n <= 0) break;
            used += @intCast(n);
        }
        return used;
    }
    fn completed(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(data.?));
        const self = job.art;
        defer self.app.release();
        const task = object.ext.cast(gio.Task, result).?;
        const raw = task.propagatePointer(null);
        const image: ?*pixbuf.Pixbuf = if (raw) |p| @ptrCast(@alignCast(p)) else null;
        self.job = null;
        const current = job.epoch == self.epoch;
        job.cancel.unref();
        a.destroy(job);
        if (current) {
            self.image = image;
            self.changed(self.context);
        } else {
            if (image) |p| p.unref();
            self.launch();
        }
    }
};
fn valid(w: u32, h: u32, max_axis: u32, max_pixels: u64) bool {
    return w > 0 and h > 0 and w <= max_axis and h <= max_axis and @as(u64, w) * h <= max_pixels;
}
pub fn dimensions(bytes: []const u8) bool {
    return dimensionsWithin(bytes, 4096, 8 * 1024 * 1024);
}
pub fn dimensionsWithin(bytes: []const u8, max_axis: u32, max_pixels: u64) bool {
    if (bytes.len >= 33 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return valid(std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big), max_axis, max_pixels);
    if (bytes.len >= 16 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        if (bytes.len >= 30 and std.mem.eql(u8, bytes[12..16], "VP8X")) {
            const w = 1 + (@as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16));
            const h = 1 + (@as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16));
            return valid(w, h, max_axis, max_pixels);
        }
        if (bytes.len >= 25 and std.mem.eql(u8, bytes[12..16], "VP8L") and bytes[20] == 0x2f) {
            const bits = std.mem.readInt(u32, bytes[21..25], .little);
            const w = (bits & 0x3fff) + 1;
            const h = ((bits >> 14) & 0x3fff) + 1;
            return valid(w, h, max_axis, max_pixels);
        }
        if (bytes.len >= 30 and std.mem.eql(u8, bytes[12..16], "VP8 ") and bytes[23] == 0x9d and bytes[24] == 0x01 and bytes[25] == 0x2a) {
            const w = std.mem.readInt(u16, bytes[26..28], .little) & 0x3fff;
            const h = std.mem.readInt(u16, bytes[28..30], .little) & 0x3fff;
            return valid(w, h, max_axis, max_pixels);
        }
        return false;
    }
    if (bytes.len < 4 or bytes[0] != 0xff or bytes[1] != 0xd8) return false;
    var i: usize = 2;
    while (i + 4 <= bytes.len) {
        if (bytes[i] != 0xff) return false;
        const marker = bytes[i + 1];
        if (marker == 0xff) {
            i += 1;
            continue;
        }
        if (marker == 0xda or marker == 0xd9) return false;
        const size = std.mem.readInt(u16, bytes[i + 2 ..][0..2], .big);
        if (size < 2 or i + 2 + size > bytes.len) return false;
        if (marker == 0xc0 or marker == 0xc1 or marker == 0xc2) {
            if (size < 8) return false;
            return valid(std.mem.readInt(u16, bytes[i + 7 ..][0..2], .big), std.mem.readInt(u16, bytes[i + 5 ..][0..2], .big), max_axis, max_pixels);
        }
        i += 2 + size;
    }
    return false;
}

test "artwork rejects huge dimensions, unsupported formats and truncated JPEG headers" {
    const t = std.testing;
    var png: [33]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[16..20], 256, .big);
    std.mem.writeInt(u32, png[20..24], 256, .big);
    try t.expect(dimensions(&png));
    std.mem.writeInt(u32, png[16..20], 0x7fffffff, .big);
    try t.expect(!dimensions(&png));
    try t.expect(!dimensions("<svg width='1000000'/>"));
    try t.expect(!dimensions(&.{ 0xff, 0xd8, 0xff, 0xc0, 0, 8 }));
    try t.expect(dimensions(&.{ 0xff, 0xd8, 0xff, 0xc0, 0, 8, 8, 0, 32, 0, 32, 0 }));

    // WebP stills (skwd posters/thumbnails) report VP8X, VP8L and VP8 sizes.
    var vp8x: [30]u8 = @splat(0);
    @memcpy(vp8x[0..4], "RIFF");
    @memcpy(vp8x[8..12], "WEBP");
    @memcpy(vp8x[12..16], "VP8X");
    vp8x[24] = 0xff;
    vp8x[25] = 0x03;
    vp8x[27] = 0xff;
    vp8x[28] = 0x02;
    try t.expect(dimensions(&vp8x)); // 1024 x 768
    vp8x[26] = 0x7f;
    try t.expect(!dimensions(&vp8x));
    var vp8l: [25]u8 = @splat(0);
    @memcpy(vp8l[0..4], "RIFF");
    @memcpy(vp8l[8..12], "WEBP");
    @memcpy(vp8l[12..16], "VP8L");
    vp8l[20] = 0x2f;
    std.mem.writeInt(u32, vp8l[21..25], (255) | (@as(u32, 127) << 14), .little);
    try t.expect(dimensions(&vp8l)); // 256 x 128
    var vp8: [30]u8 = @splat(0);
    @memcpy(vp8[0..4], "RIFF");
    @memcpy(vp8[8..12], "WEBP");
    @memcpy(vp8[12..16], "VP8 ");
    @memcpy(vp8[23..26], "\x9d\x01\x2a");
    std.mem.writeInt(u16, vp8[26..28], 640, .little);
    std.mem.writeInt(u16, vp8[28..30], 360, .little);
    try t.expect(dimensions(&vp8));
    std.mem.writeInt(u16, vp8[26..28], 0xffff, .little);
    try t.expect(!dimensions(&vp8));
    try t.expect(!dimensions(vp8l[0..20]));
}
