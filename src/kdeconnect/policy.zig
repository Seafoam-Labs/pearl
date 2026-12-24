//! GTK-free validation and presentation policy for KDE Connect payloads.
const std = @import("std");

pub const max_filename_bytes = 255;
pub const max_download_directory_bytes = 4096;

/// Accept a single remote filename, never a path. The returned string is owned
/// by the caller. Rejecting rather than silently stripping path components is
/// important: a peer must not be able to choose a different destination.
pub fn sanitizeFilename(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    if (input.len == 0 or input.len > max_filename_bytes) return error.InvalidFilename;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (std.fs.path.isAbsolute(input)) return error.InvalidFilename;
    if (std.mem.eql(u8, input, ".") or std.mem.eql(u8, input, "..")) return error.InvalidFilename;
    if (std.mem.indexOf(u8, input, "..") != null) return error.InvalidFilename;
    for (input) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20 or c == 0x7f) return error.InvalidFilename;
    }
    return allocator.dupe(u8, input);
}

/// KDE-style collision suffix, with the extension preserved. The input has
/// already been validated by sanitizeFilename.
pub fn collisionFilename(allocator: std.mem.Allocator, filename: []const u8, serial: u32) ![]u8 {
    if (serial == 0) return allocator.dupe(u8, filename);
    const extension = std.fs.path.extension(filename);
    const stem = filename[0 .. filename.len - extension.len];
    return std.fmt.allocPrint(allocator, "{s} ({d}){s}", .{ stem, serial, extension });
}

pub fn validDownloadDirectory(path: []const u8) bool {
    if (path.len == 0 or path.len > max_download_directory_bytes) return false;
    if (!std.fs.path.isAbsolute(path)) return false;
    for (path) |c| if (c == 0 or c == '\n' or c == '\r') return false;
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

/// User-configured notification filters suppress mirrored phone
/// notifications whose application name or title contains an entry
/// (case-insensitive). Entries are local configuration, never peer input.
pub fn notificationFiltered(filters: []const []const u8, app_name: []const u8, title: []const u8) bool {
    for (filters) |filter| {
        if (filter.len == 0) continue;
        if (containsIgnoreCase(app_name, filter) or containsIgnoreCase(title, filter)) return true;
    }
    return false;
}

/// Convert the wire's signed payload size to a bounded optional byte count.
/// -1 means an unbounded stream, but Pearl still applies max_bytes while
/// streaming; it is never converted directly to usize.
pub fn payloadSize(size: i64, max_bytes: u64) !?u64 {
    if (size == -1) return null;
    if (size < 0 or @as(u64, @intCast(size)) > max_bytes) return error.PayloadTooLarge;
    return @intCast(size);
}

test "remote filenames cannot escape the download directory" {
    const testing = std.testing;
    const good = try sanitizeFilename(testing.allocator, "report final.txt");
    defer testing.allocator.free(good);
    try testing.expectEqualStrings("report final.txt", good);
    for ([_][]const u8{ "", "../secret", "/tmp/secret", "a/b", "a\\b", "..", "a..b", "bad\nname", "bad\x00name" }) |bad| {
        try testing.expectError(error.InvalidFilename, sanitizeFilename(testing.allocator, bad));
    }
    const collision = try collisionFilename(testing.allocator, "photo.jpg", 2);
    defer testing.allocator.free(collision);
    try testing.expectEqualStrings("photo (2).jpg", collision);
}

test "payload sizes retain signed unknown-stream semantics" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, null), try payloadSize(-1, 100));
    try testing.expectEqual(@as(?u64, 100), try payloadSize(100, 100));
    try testing.expectError(error.PayloadTooLarge, payloadSize(101, 100));
    try testing.expectError(error.PayloadTooLarge, payloadSize(-2, 100));
    try testing.expect(validDownloadDirectory("/home/user/Downloads"));
    try testing.expect(!validDownloadDirectory("relative/path"));
    try testing.expect(notificationFiltered(&.{"youtube"}, "YouTube", "New video"));
    try testing.expect(!notificationFiltered(&.{"youtube"}, "Signal", "Hello"));
    try testing.expect(!notificationFiltered(&.{}, "YouTube", "New video"));
}

test "notification filters match application or title case-insensitively" {
    const testing = std.testing;
    try testing.expect(notificationFiltered(&.{"CHAT"}, "chat", "x"));
    try testing.expect(notificationFiltered(&.{"secret"}, "App", "A SECRET message"));
    try testing.expect(!notificationFiltered(&.{ "", "zzz" }, "Signal", "Hello"));
    try testing.expect(!notificationFiltered(&.{"chat"}, "", "Hello"));
    try testing.expect(!validDownloadDirectory("/tmp/bad\npath"));
}
