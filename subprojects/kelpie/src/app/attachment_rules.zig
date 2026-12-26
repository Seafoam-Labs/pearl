//! Pure attachment validation and cache-path helpers shared by the app
//! view-model, GTK file picker and S3 transfer worker.
//! No GTK/GIO/libcurl dependencies; only the shared wire constants.

const std = @import("std");
const wire = @import("wire");

pub const max_picked_name_bytes: usize = 255;
pub const max_cache_name_bytes: usize = 100;
pub const max_cache_id_bytes: usize = 128;
pub const cache_max_age_seconds: i64 = 30 * 24 * 60 * 60;
pub const cache_dir_mode: std.Io.File.Permissions = .fromMode(0o700);
pub const cache_file_mode: std.Io.File.Permissions = .fromMode(0o600);

pub const PickedFile = struct {
    name: []const u8,
    content_type: []const u8,
};

pub const PickedError = error{
    InvalidName,
    InvalidSize,
    InvalidContentType,
};

/// Outgoing composer attachments exclude media and PDF, while received
/// messages may still contain them under the shared wire contract.
pub fn isExcludedContentType(content_type: []const u8) bool {
    return std.ascii.eqlIgnoreCase(content_type, "application/pdf") or
        std.ascii.startsWithIgnoreCase(content_type, "image/") or
        std.ascii.startsWithIgnoreCase(content_type, "video/");
}

pub fn hasExcludedExtension(filename: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, filename, '.') orelse return false;
    if (dot == filename.len - 1) return false;
    const ext = filename[dot + 1 ..];
    const excluded_extensions = [_][]const u8{
        "pdf", "png",  "jpg",  "jpeg", "webp", "gif", "bmp", "svg", "tif",  "tiff",
        "ico", "heic", "heif", "avif", "mp4",  "mov", "avi", "mkv", "webm", "m4v",
        "mpg", "mpeg", "wmv",  "flv",  "3gp",
    };
    for (excluded_extensions) |excluded_ext| {
        if (std.ascii.eqlIgnoreCase(ext, excluded_ext)) return true;
    }
    return false;
}

/// Extension fallback for the server's exact content-type allowlist.
pub fn extensionContentType(filename: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, filename, '.') orelse return null;
    if (dot == filename.len - 1) return null;
    const ext = filename[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(ext, "txt")) return "text/plain";
    if (std.ascii.eqlIgnoreCase(ext, "log")) return "text/x-log";
    if (std.ascii.eqlIgnoreCase(ext, "csv")) return "text/csv";
    if (std.ascii.eqlIgnoreCase(ext, "json")) return "application/json";
    if (std.ascii.eqlIgnoreCase(ext, "pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, "zip")) return "application/zip";
    if (std.ascii.eqlIgnoreCase(ext, "gz") or std.ascii.eqlIgnoreCase(ext, "gzip")) return "application/gzip";
    if (std.ascii.eqlIgnoreCase(ext, "tar")) return "application/x-tar";
    if (std.ascii.eqlIgnoreCase(ext, "png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, "jpg") or std.ascii.eqlIgnoreCase(ext, "jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, "webp")) return "image/webp";
    return null;
}

/// Resolve the content type sent to the daemon: trust a detected MIME type
/// when it is in the exact allowlist, otherwise fall back to the extension.
pub fn detectContentType(filename: []const u8, detected_mime: ?[]const u8) ?[]const u8 {
    if (detected_mime) |mime| {
        if (mime.len != 0 and wire.validContentType(mime)) return mime;
    }
    return extensionContentType(filename);
}

pub fn basename(path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    var end = path.len;
    while (end > 0 and path[end - 1] == '/') end -= 1;
    if (end == 0) return null;
    const slash = std.mem.lastIndexOfScalar(u8, path[0..end], '/');
    const start = if (slash) |index| index + 1 else 0;
    const name = path[start..end];
    if (name.len == 0) return null;
    return name;
}

fn validBaseName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_picked_name_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// Validate a picked file path/size/detected type. Returns the basename and
/// exact allowlisted content type; rejects non-regular files upstream via
/// GFileInfo before calling this.
pub fn validatePickedFile(
    path: []const u8,
    size_bytes: u64,
    detected_mime: ?[]const u8,
) PickedError!PickedFile {
    const name = basename(path) orelse return error.InvalidName;
    if (!validBaseName(name)) return error.InvalidName;
    if (size_bytes == 0 or size_bytes > wire.default_limits.max_attachment_bytes) return error.InvalidSize;
    if (hasExcludedExtension(name)) return error.InvalidContentType;
    if (detected_mime) |mime| {
        if (isExcludedContentType(mime)) return error.InvalidContentType;
    }
    const content_type = detectContentType(name, detected_mime) orelse return error.InvalidContentType;
    if (isExcludedContentType(content_type)) return error.InvalidContentType;
    return .{ .name = name, .content_type = content_type };
}

/// Sanitize an attachment filename into one cache path component. Rejects
/// separators and traversal sequences instead of rewriting them.
pub fn sanitizeCacheName(name: []const u8, buffer: *[max_cache_name_bytes]u8) ?[]const u8 {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return null;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    if (std.mem.indexOf(u8, name, "..") != null) return null;
    for (name) |byte| {
        if (byte == '/' or byte == '\\' or byte < 0x20 or byte == 0x7f) return null;
    }
    var len: usize = 0;
    for (name) |byte| {
        if (len >= buffer.len) break;
        const safe = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
        buffer[len] = if (safe) byte else '_';
        len += 1;
    }
    if (len == 0) return null;
    const result = buffer[0..len];
    if (std.mem.eql(u8, result, ".") or std.mem.eql(u8, result, "..")) return null;
    return result;
}

/// Sanitize an attachment id into one cache directory component.
pub fn sanitizeCacheId(id: []const u8, buffer: *[max_cache_id_bytes]u8) ?[]const u8 {
    if (id.len == 0 or id.len > max_cache_id_bytes or !std.unicode.utf8ValidateSlice(id)) return null;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..") or std.mem.indexOf(u8, id, "..") != null) return null;
    for (id) |byte| {
        if (byte == '/' or byte == '\\' or byte < 0x20 or byte == 0x7f) return null;
    }
    for (id, 0..) |byte, index| {
        const safe = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
        buffer[index] = if (safe) byte else '_';
    }
    return buffer[0..id.len];
}

pub const CachePaths = struct {
    dir: []u8,
    file: []u8,
    part: []u8,

    pub fn deinit(self: CachePaths, allocator: std.mem.Allocator) void {
        allocator.free(self.dir);
        allocator.free(self.file);
        allocator.free(self.part);
    }
};

/// Layout `<cache_root>/<attachment_id>/<sanitized-name>` plus its `.part`
/// sibling, rejecting unsafe components.
pub fn cachePaths(
    allocator: std.mem.Allocator,
    cache_root: []const u8,
    attachment_id: []const u8,
    name: []const u8,
) !CachePaths {
    if (cache_root.len == 0) return error.InvalidName;
    var id_buf: [max_cache_id_bytes]u8 = undefined;
    const id_component = sanitizeCacheId(attachment_id, &id_buf) orelse return error.InvalidName;
    var name_buf: [max_cache_name_bytes]u8 = undefined;
    const name_component = sanitizeCacheName(name, &name_buf) orelse return error.InvalidName;
    const dir = try std.fs.path.join(allocator, &.{ cache_root, id_component });
    errdefer allocator.free(dir);
    const file = try std.fs.path.join(allocator, &.{ dir, name_component });
    errdefer allocator.free(file);
    const part = try std.fmt.allocPrint(allocator, "{s}.part", .{file});
    return .{ .dir = dir, .file = file, .part = part };
}

pub const PruneStats = struct {
    files_removed: u32 = 0,
    bytes_removed: u64 = 0,
    dirs_removed: u32 = 0,
};

const StaleEntry = struct {
    path: []u8,
    size: u64,
};

/// Delete cached attachment files older than `max_age_seconds` and remove
/// empty attachment directories. Missing or unreadable trees are ignored.
pub fn pruneCache(
    io: std.Io,
    allocator: std.mem.Allocator,
    cache_root: []const u8,
    now_seconds: i64,
    max_age_seconds: i64,
) PruneStats {
    var stats: PruneStats = .{};
    if (cache_root.len == 0) return stats;
    var dir = (if (std.fs.path.isAbsolute(cache_root))
        std.Io.Dir.openDirAbsolute(io, cache_root, .{ .iterate = true })
    else
        std.Io.Dir.cwd().openDir(io, cache_root, .{ .iterate = true })) catch return stats;
    defer dir.close(io);

    var stale: std.ArrayList(StaleEntry) = .empty;
    defer {
        for (stale.items) |entry| allocator.free(entry.path);
        stale.deinit(allocator);
    }

    {
        var walker = dir.walk(allocator) catch return stats;
        defer walker.deinit();
        while (true) {
            const maybe_entry = walker.next(io) catch break;
            const entry = maybe_entry orelse break;
            if (entry.kind != .file) continue;
            const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
            const incomplete = std.mem.endsWith(u8, entry.basename, ".part");
            if (!incomplete and stat.mtime.toSeconds() + max_age_seconds > now_seconds) continue;
            const path_copy = allocator.dupe(u8, entry.path) catch continue;
            stale.append(allocator, .{ .path = path_copy, .size = stat.size }) catch {
                allocator.free(path_copy);
                continue;
            };
        }
    }

    for (stale.items) |entry| {
        dir.deleteFile(io, entry.path) catch continue;
        stats.files_removed += 1;
        stats.bytes_removed +|= entry.size;
    }

    var iter = dir.iterate();
    while (true) {
        const maybe_entry = iter.next(io) catch break;
        const entry = maybe_entry orelse break;
        if (entry.kind != .directory) continue;
        dir.deleteDir(io, entry.name) catch continue;
        stats.dirs_removed += 1;
    }
    return stats;
}

/// Remove the cache directory for one attachment id (used when a chat is
/// purged/expired). Unsafe ids and missing directories are ignored.
pub fn removeCachedAttachment(
    io: std.Io,
    allocator: std.mem.Allocator,
    cache_root: []const u8,
    attachment_id: []const u8,
) bool {
    if (cache_root.len == 0) return false;
    var id_buf: [max_cache_id_bytes]u8 = undefined;
    const id_component = sanitizeCacheId(attachment_id, &id_buf) orelse return false;
    if (std.fs.path.isAbsolute(cache_root)) {
        var root_dir = std.Io.Dir.openDirAbsolute(io, cache_root, .{}) catch return false;
        defer root_dir.close(io);
        _ = root_dir.statFile(io, id_component, .{}) catch return false;
        root_dir.deleteTree(io, id_component) catch return false;
        return true;
    }
    const dir_path = std.fs.path.join(allocator, &.{ cache_root, id_component }) catch return false;
    defer allocator.free(dir_path);
    _ = std.Io.Dir.cwd().statFile(io, dir_path, .{}) catch return false;
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch return false;
    return true;
}

const testing = std.testing;

test "content-type detection uses detected MIME then extension fallback" {
    try testing.expectEqualStrings("text/plain", extensionContentType("notes.txt").?);
    try testing.expectEqualStrings("text/x-log", extensionContentType("crash.LOG").?);
    try testing.expectEqualStrings("text/csv", extensionContentType("data.csv").?);
    try testing.expectEqualStrings("application/json", extensionContentType("config.json").?);
    try testing.expectEqualStrings("application/pdf", extensionContentType("report.pdf").?);
    try testing.expectEqualStrings("application/zip", extensionContentType("bundle.zip").?);
    try testing.expectEqualStrings("application/gzip", extensionContentType("archive.gz").?);
    try testing.expectEqualStrings("application/x-tar", extensionContentType("backup.tar").?);
    try testing.expectEqualStrings("image/png", extensionContentType("shot.png").?);
    try testing.expectEqualStrings("image/jpeg", extensionContentType("shot.jpeg").?);
    try testing.expectEqualStrings("image/webp", extensionContentType("shot.webp").?);
    try testing.expect(extensionContentType("tool.bin") == null);
    try testing.expect(extensionContentType("noextension") == null);

    try testing.expectEqualStrings("image/png", detectContentType("x.log", "image/png").?);
    try testing.expectEqualStrings("text/x-log", detectContentType("x.log", "application/octet-stream").?);
    try testing.expectEqualStrings("text/plain", detectContentType("x.txt", null).?);
    try testing.expect(detectContentType("x.exe", "application/x-executable") == null);
}

test "picked file validation enforces basename, size and allowlist" {
    const ok = try validatePickedFile("/home/user/crash.log", 123, "application/octet-stream");
    try testing.expectEqualStrings("crash.log", ok.name);
    try testing.expectEqualStrings("text/x-log", ok.content_type);

    try testing.expectError(error.InvalidSize, validatePickedFile("/tmp/a.txt", 0, "text/plain"));
    try testing.expectError(
        error.InvalidSize,
        validatePickedFile("/tmp/a.txt", wire.default_limits.max_attachment_bytes + 1, "text/plain"),
    );
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/a.gif", 10, null));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/a.bin", 10, "application/octet-stream"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/shot.png", 10, "image/png"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/shot.txt", 10, "image/png"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/movie.txt", 10, "video/mp4"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/movie.mp4", 10, "text/plain"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/report.pdf", 10, "application/pdf"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/report.txt", 10, "application/pdf"));
    try testing.expectError(error.InvalidContentType, validatePickedFile("/tmp/report.pdf", 10, "text/plain"));
    try testing.expect(isExcludedContentType("application/pdf"));
    try testing.expect(isExcludedContentType("IMAGE/PNG"));
    try testing.expect(isExcludedContentType("video/mp4"));
    try testing.expect(!isExcludedContentType("text/plain"));
    try testing.expect(hasExcludedExtension("report.PDF"));
    try testing.expect(hasExcludedExtension("shot.PNG"));
    try testing.expect(hasExcludedExtension("movie.webm"));
    try testing.expect(!hasExcludedExtension("notes.txt"));
    try testing.expectError(error.InvalidName, validatePickedFile("/", 10, "text/plain"));
    try testing.expectError(error.InvalidName, validatePickedFile("/tmp/a\x01.txt", 10, "text/plain"));
    const long_name: [256]u8 = @splat('a');
    try testing.expectError(error.InvalidName, validatePickedFile(&long_name, 10, "text/plain"));
}

test "cache paths sanitize names and reject traversal" {
    var buf: [max_cache_name_bytes]u8 = undefined;
    try testing.expectEqualStrings("weird_name_.log", sanitizeCacheName("weird name?.log", &buf).?);
    try testing.expectEqualStrings("caf__.txt", sanitizeCacheName("café.txt", &buf).?);
    try testing.expect(sanitizeCacheName("../evil", &buf) == null);
    try testing.expect(sanitizeCacheName("a/b", &buf) == null);
    try testing.expect(sanitizeCacheName("a\\b", &buf) == null);
    try testing.expect(sanitizeCacheName("..", &buf) == null);
    try testing.expect(sanitizeCacheName("", &buf) == null);
    const long: [120]u8 = @splat('x');
    try testing.expectEqual(@as(usize, max_cache_name_bytes), sanitizeCacheName(&long, &buf).?.len);

    var id_buf: [max_cache_id_bytes]u8 = undefined;
    try testing.expectEqualStrings("att_0123", sanitizeCacheId("att_0123", &id_buf).?);
    try testing.expect(sanitizeCacheId("att/../x", &id_buf) == null);
    try testing.expect(sanitizeCacheId("", &id_buf) == null);

    const paths = try cachePaths(testing.allocator, "/cache/attachments", "att_abc", "weird name?.log");
    defer paths.deinit(testing.allocator);
    try testing.expectEqualStrings("/cache/attachments/att_abc/weird_name_.log", paths.file);
    try testing.expectEqualStrings("/cache/attachments/att_abc/weird_name_.log.part", paths.part);
    try testing.expectError(
        error.InvalidName,
        cachePaths(testing.allocator, "/cache/attachments", "att_abc", "../evil"),
    );
}

test "cache pruning removes old files and empty dirs but keeps fresh ones" {
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cache/att_old");
    try tmp.dir.createDirPath(io, "cache/att_mixed");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/att_old/old.txt", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/att_mixed/old.txt", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/att_mixed/fresh.txt", .data = "fresh" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/cache", .{tmp.sub_path});

    // A future "now" makes both files stale; the first pass also keeps mixed dir?
    // Use a cutoff so only att_old is stale by making one file fresh through a
    // second prune with an earlier now.
    const future = std.Io.Timestamp.now(io, .real).toSeconds() + cache_max_age_seconds + 10;
    const stats = pruneCache(io, allocator, root, future, cache_max_age_seconds);
    try testing.expectEqual(@as(u32, 3), stats.files_removed);
    try testing.expectEqual(@as(u64, 11), stats.bytes_removed);
    try testing.expectEqual(@as(u32, 2), stats.dirs_removed);
    var gone_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_path = try std.fmt.bufPrint(&gone_buf, ".zig-cache/tmp/{s}/cache/att_old/old.txt", .{tmp.sub_path});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, old_path, .{}));

    // Fresh files are kept; stale `.part` downloads are always removed.
    try tmp.dir.createDirPath(io, "cache/att_fresh");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/att_fresh/fresh.txt", .data = "fresh" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/att_fresh/crash.txt.part", .data = "partial" });
    const kept = pruneCache(io, allocator, root, 0, cache_max_age_seconds);
    try testing.expectEqual(@as(u32, 1), kept.files_removed);
    try testing.expectEqual(@as(u32, 0), kept.dirs_removed);
    const fresh_path = try std.fmt.bufPrint(&gone_buf, ".zig-cache/tmp/{s}/cache/att_fresh/fresh.txt", .{tmp.sub_path});
    _ = try std.Io.Dir.cwd().statFile(io, fresh_path, .{});

    // Removing one attachment's directory leaves sibling chat caches intact.
    try testing.expect(removeCachedAttachment(io, allocator, root, "att_fresh"));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, fresh_path, .{}));
    try testing.expect(!removeCachedAttachment(io, allocator, root, "../evil"));
    try testing.expect(!removeCachedAttachment(io, allocator, root, "att_missing"));
}
