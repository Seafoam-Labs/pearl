//! Atomic publication of skwd stills and the user-private lock/greeter manifest
//! under `$XDG_RUNTIME_DIR/pearl/`. Runs off the GTK thread.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const pixbuf = @import("gdkpixbuf2");
const io = @import("pearl-themes").io;
const artwork = @import("../services/artwork.zig");
const background = @import("background_policy.zig");
const protocol = @import("skwd_wall_protocol.zig");
const still_policy = @import("skwd_wall_still.zig");
const a = std.heap.c_allocator;

pub const stills_subdir = "skwd-stills";
pub const manifest_name = "skwd-background.json";
pub const max_input_bytes = 64 * 1024 * 1024;
pub const max_still_bytes = 32 * 1024 * 1024;
pub const max_output_edge = 3840;
pub const max_output_height = 2160;
pub const max_output_pixels = 16 * 1024 * 1024;
pub const max_input_edge = 16384;
pub const max_input_pixels = 64 * 1024 * 1024;

fn runtimeDir() []const u8 {
    const value = glib.getUserRuntimeDir();
    return std.mem.span(value);
}

pub fn manifestPath(alloc: std.mem.Allocator, runtime: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, "{s}/pearl/{s}", .{ runtime, manifest_name }, 0);
}

pub fn stillsDir(alloc: std.mem.Allocator, runtime: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, "{s}/pearl/{s}", .{ runtime, stills_subdir }, 0);
}

/// Reads a bounded regular file without following symlinks or opening FIFOs.
/// The returned slice is owned by `alloc`.
pub fn readRegular(alloc: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    if (path.len == 0 or path.len > 4096 or path[0] != '/' or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidFile;
    const z = try alloc.dupeSentinel(u8, path, 0);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) return error.FileUnavailable;
    defer _ = std.c.close(fd);
    var st: std.os.linux.Statx = undefined;
    if (std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st) != 0 or !st.mask.TYPE or !st.mask.SIZE or !std.c.S.ISREG(st.mode)) return error.InvalidFile;
    if (st.size == 0 or st.size > limit) return error.InvalidFile;
    const size: usize = @intCast(st.size);
    const bytes = try alloc.alloc(u8, size);
    errdefer alloc.free(bytes);
    var used: usize = 0;
    while (used < size) {
        const n = std.c.read(fd, bytes[used..].ptr, size - used);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        used += @intCast(n);
    }
    if (used != size) return error.FileChanged;
    return bytes;
}

/// Decodes any PNG/JPEG/WebP still under the input caps and re-encodes it as a
/// bounded PNG for the lock screen and greeter. WebP posters are decoded by
/// GdkPixbuf's loader (verified at runtime); undecodable or oversized inputs
/// fail cleanly so callers fall back to Pearl.
pub fn normalizePng(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len == 0 or bytes.len > max_input_bytes) return error.InvalidImage;
    if (!artwork.dimensionsWithin(bytes, max_input_edge, max_input_pixels)) return error.InvalidImage;
    const storage = glib.Bytes.new(bytes.ptr, bytes.len);
    defer storage.unref();
    const stream = gio.MemoryInputStream.newFromBytes(storage);
    defer stream.unref();
    const image = pixbuf.Pixbuf.newFromStreamAtScale(stream.as(gio.InputStream), max_output_edge, max_output_height, 1, null, null) orelse return error.InvalidImage;
    defer image.unref();
    if (image.getWidth() <= 0 or image.getHeight() <= 0) return error.InvalidImage;
    var png: [*]u8 = undefined;
    var png_len: usize = 0;
    if (image.saveToBufferv(&png, &png_len, "png", null, null, null) == 0) return error.InvalidImage;
    defer glib.free(png);
    if (png_len == 0 or png_len > max_still_bytes) return error.ResultTooLarge;
    if (!std.mem.startsWith(u8, png[0..png_len], "\x89PNG\r\n\x1a\n")) return error.InvalidImage;
    return alloc.dupe(u8, png[0..png_len]);
}

fn sanitizedConnector(alloc: std.mem.Allocator, connector: []const u8) ![]const u8 {
    const len = @min(connector.len, 48);
    const out = try alloc.alloc(u8, len);
    for (connector[0..len], out) |ch, *dst| dst.* = if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_') ch else '_';
    return out;
}

fn writeStill(alloc: std.mem.Allocator, runtime: []const u8, connector: []const u8, png: []const u8) ![]const u8 {
    const dir = try stillsDir(alloc, runtime);
    io.mkdir(dir) catch {};
    var raw: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(png, &raw, .{});
    const hex = std.fmt.bytesToHex(raw, .lower);
    const name = try sanitizedConnector(alloc, connector);
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}-{s}.png", .{ dir, name, hex[0..16] }, 0);
    io.atomic(path, png, false) catch return error.PublishFailed;
    return alloc.dupe(u8, path[0..path.len]);
}

fn deleteManifestAndStills(alloc: std.mem.Allocator, runtime: []const u8) void {
    const mp = manifestPath(alloc, runtime) catch return;
    const mpz = alloc.dupeSentinel(u8, mp, 0) catch return;
    _ = std.c.unlink(mpz.ptr);
    const dir = stillsDir(alloc, runtime) catch return;
    var failure: ?*glib.Error = null;
    defer if (failure) |e| e.free();
    const root = gio.File.newForPath(dir);
    defer root.unref();
    const enumerator = root.enumerateChildren("standard::name,standard::type", .{ .nofollow_symlinks = true }, null, &failure) orelse return;
    defer enumerator.unref();
    while (true) {
        const info = enumerator.nextFile(null, &failure) orelse break;
        defer info.unref();
        if (failure) |e| {
            e.free();
            failure = null;
        }
        if (info.getFileType() != .regular) continue;
        const name = std.mem.span(info.getName());
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) continue;
        const full = std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, name }, 0) catch continue;
        _ = std.c.unlink(full.ptr);
    }
}

/// Removes the manifest and every published still. Used when switching back to
/// Pearl or when skwd becomes unavailable.
pub fn clear(runtime: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    deleteManifestAndStills(arena.allocator(), runtime);
}

pub fn read(alloc: std.mem.Allocator, runtime: []const u8) !still_policy.Manifest {
    const mp = try manifestPath(alloc, runtime);
    const bytes = try readRegular(alloc, mp, still_policy.max_manifest_bytes);
    const manifest = try still_policy.parseManifest(alloc, bytes);
    const dir = try stillsDir(alloc, runtime);
    if (manifest.default) |entry| if (!still_policy.validStillPath(entry.still, dir)) return error.InvalidManifest;
    for (manifest.outputs) |entry| if (!still_policy.validStillPath(entry.still, dir)) return error.InvalidManifest;
    return manifest;
}

/// Reads a manifest entry's normalized PNG after re-checking its confinement,
/// regular-file status, size, PNG signature and dimensions.
pub fn readStillImage(alloc: std.mem.Allocator, runtime: []const u8, entry: still_policy.ManifestEntry) ![]u8 {
    const dir = try stillsDir(alloc, runtime);
    if (!still_policy.validStillPath(entry.still, dir)) return error.InvalidStillPath;
    const bytes = try readRegular(alloc, entry.still, max_still_bytes);
    if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return error.InvalidImage;
    if (!artwork.dimensionsWithin(bytes, 4096, max_output_pixels)) return error.InvalidImage;
    return bytes;
}

fn prune(alloc: std.mem.Allocator, runtime: []const u8, keep: []const []const u8) void {
    const dir = stillsDir(alloc, runtime) catch return;
    var failure: ?*glib.Error = null;
    defer if (failure) |e| e.free();
    const root = gio.File.newForPath(dir);
    defer root.unref();
    const enumerator = root.enumerateChildren("standard::name,standard::type", .{ .nofollow_symlinks = true }, null, &failure) orelse return;
    defer enumerator.unref();
    while (true) {
        const info = enumerator.nextFile(null, &failure) orelse break;
        defer info.unref();
        if (failure) |e| {
            e.free();
            failure = null;
        }
        if (info.getFileType() != .regular) continue;
        const name = std.mem.span(info.getName());
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) continue;
        const full = std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, name }, 0) catch continue;
        var wanted = false;
        for (keep) |path| if (std.mem.eql(u8, path, full)) {
            wanted = true;
            break;
        };
        if (!wanted) _ = std.c.unlink(full.ptr);
    }
}

fn decodeCandidate(alloc: std.mem.Allocator, candidate: still_policy.Choice, output: protocol.Output) ![]u8 {
    switch (candidate.source) {
        .none => return error.NoStill,
        .sibling_poster => {
            const list = try still_policy.siblingPosterCandidates(alloc, output.path);
            for (list) |path| {
                const bytes = readRegular(alloc, path, max_input_bytes) catch continue;
                return normalizePng(alloc, bytes) catch continue;
            }
            return error.NoStill;
        },
        .static_original, .video_preview, .video_thumb, .we_thumb => {
            if (candidate.path.len == 0) return error.NoStill;
            const bytes = try readRegular(alloc, candidate.path, max_input_bytes);
            return try normalizePng(alloc, bytes);
        },
    }
}

/// Resolves every connected output's still and publishes a new manifest plus
/// normalized PNGs atomically. Removes the publication when nothing resolves.
/// On success the new manifest is authoritative; previous stills referenced by
/// the previous manifest are kept for one generation and then pruned.
pub fn publish(alloc: std.mem.Allocator, runtime: []const u8, preferred_connector: ?[]const u8, outputs: []const protocol.Output, items: []const protocol.WallItem) !void {
    const pearl_dir = try std.fmt.allocPrintSentinel(alloc, "{s}/pearl", .{runtime}, 0);
    io.mkdir(pearl_dir) catch {};
    const old_manifest: ?still_policy.Manifest = read(alloc, runtime) catch null;
    var entries: std.ArrayList(still_policy.ManifestEntry) = .empty;
    var keep: std.ArrayList([]const u8) = .empty;
    if (old_manifest) |old| {
        if (old.default) |entry| try keep.append(alloc, entry.still);
        for (old.outputs) |entry| try keep.append(alloc, entry.still);
    }
    for (outputs) |output| {
        if (!output.connected) continue;
        const candidates = try still_policy.resolveCandidates(alloc, output, items);
        var png: ?[]u8 = null;
        for (candidates) |candidate| {
            png = decodeCandidate(alloc, candidate, output) catch continue;
            break;
        }
        const image = png orelse continue;
        const connector = output.connector();
        if (connector.len == 0 or !background.safeIdentifier(connector, background.max_output)) continue;
        const still_path = try writeStill(alloc, runtime, connector, image);
        var fingerprint_raw: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(image, &fingerprint_raw, .{});
        const fingerprint_hex = std.fmt.bytesToHex(fingerprint_raw, .lower);
        const fingerprint = try alloc.dupe(u8, &fingerprint_hex);
        const source = if (output.path.len > 0) output.path else output.we_id;
        try entries.append(alloc, .{
            .connector = connector,
            .kind = still_policy.outputKind(output),
            .still = still_path,
            .source = source,
            .fingerprint = fingerprint,
            .fill = if (output.fill.len > 0) output.fill else "fill",
        });
        try keep.append(alloc, still_path);
    }
    if (entries.items.len == 0) {
        clear(runtime);
        return;
    }
    var default_entry = entries.items[0];
    if (still_policy.primaryIndex(outputs, preferred_connector)) |index| {
        const name = outputs[index].connector();
        for (entries.items) |entry| if (std.mem.eql(u8, entry.connector, name)) {
            default_entry = entry;
            break;
        };
    }
    const manifest: still_policy.Manifest = .{ .version = 1, .available = true, .default = default_entry, .outputs = entries.items };
    const json = try std.json.Stringify.valueAlloc(alloc, manifest, .{ .whitespace = .indent_2 });
    if (json.len > still_policy.max_manifest_bytes) return error.ManifestTooLarge;
    const mp = try manifestPath(alloc, runtime);
    const parent = std.fs.path.dirname(mp) orelse return error.InvalidPath;
    const parent_z = try alloc.dupeSentinel(u8, parent, 0);
    io.mkdir(parent_z) catch {};
    try io.atomic(mp, json, false);
    prune(alloc, runtime, keep.items);
}

pub const CurrentStill = struct { entry: still_policy.ManifestEntry, image: []u8 };

/// Resolves a single current still for greeter sync: default entry first, then
/// the first output entry. Runs in the user's session off the GTK thread.
pub fn currentStill(alloc: std.mem.Allocator, runtime: []const u8) !CurrentStill {
    const manifest = try read(alloc, runtime);
    if (!manifest.available) return error.Unavailable;
    const entry = manifest.default orelse if (manifest.outputs.len > 0) manifest.outputs[0] else return error.NoStill;
    const image = try readStillImage(alloc, runtime, entry);
    const bytes = try alloc.dupe(u8, image);
    return .{ .entry = entry, .image = bytes };
}
