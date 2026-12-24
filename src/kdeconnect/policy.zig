//! GTK-free validation and presentation policy for KDE Connect payloads.
const std = @import("std");

pub const max_filename_bytes = 255;
pub const max_download_directory_bytes = 4096;

/// Incoming firewall rules required by Pearl's KDE Connect listener and
/// payload listeners. Each entry is the exact rule argument passed to
/// `ufw allow`; no shell, user input, `--force`, or disable operation is used.
pub const firewall_rules = [_][:0]const u8{ "1716/udp", "1716/tcp", "1739:1764/tcp" };
pub const firewall_ufw_paths = [_][:0]const u8{ "/usr/bin/ufw", "/usr/sbin/ufw" };
pub const firewall_ufw: [:0]const u8 = "/usr/bin/ufw";
pub const firewall_pkexec: [:0]const u8 = "/usr/bin/pkexec";

/// Fixed argv for a single firewall rule. The first element can only be
/// `/usr/bin/pkexec`, the second must be an absolute `ufw` path, and the only
/// verbs are `allow` with one of `firewall_rules`.
pub fn firewallArgv(ufw_path: [*:0]const u8, rule: [*:0]const u8) [4:null]?[*:0]const u8 {
    return .{ firewall_pkexec, ufw_path, "allow", rule };
}

pub const firewall_guidance: [:0]const u8 =
    "Allow incoming Phone Connection traffic:\n" ++
    "  UDP 1716 — discovery\n" ++
    "  TCP 1716 — control\n" ++
    "  TCP 1739–1764 — payload transfers\n" ++
    "\nWith ufw, the exact commands are:\n" ++
    "  pkexec ufw allow 1716/udp\n" ++
    "  pkexec ufw allow 1716/tcp\n" ++
    "  pkexec ufw allow 1739:1764/tcp\n" ++
    "\nWhen ufw is available, the button below runs only these incoming allow rules sequentially and never disables the firewall. Other firewalls (firewalld, nftables), router isolation and access-point isolation must allow the same ports manually.";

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

test "firewall rules cover the KDE Connect ports and use fixed pkexec ufw argv" {
    const testing = std.testing;
    const protocol = @import("protocol.zig");
    try testing.expectEqual(@as(u16, 1716), protocol.discovery_port);
    try testing.expectEqual(@as(u16, 1716), protocol.min_tcp_port);
    try testing.expectEqual(@as(u16, 1739), protocol.min_payload_port);
    try testing.expectEqual(@as(u16, 1764), protocol.max_payload_port);
    try testing.expectEqualStrings("1716/udp", firewall_rules[0]);
    try testing.expectEqualStrings("1716/tcp", firewall_rules[1]);
    try testing.expectEqualStrings("1739:1764/tcp", firewall_rules[2]);
    try testing.expectEqualStrings("/usr/bin/ufw", firewall_ufw);
    const argv = firewallArgv(firewall_ufw.ptr, firewall_rules[0].ptr);
    try testing.expectEqualStrings("/usr/bin/pkexec", std.mem.span(argv[0].?));
    try testing.expectEqualStrings("/usr/bin/ufw", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("allow", std.mem.span(argv[2].?));
    try testing.expectEqualStrings("1716/udp", std.mem.span(argv[3].?));
    try testing.expect(std.mem.indexOf(u8, firewall_guidance, "pkexec ufw allow 1716/udp") != null);
    try testing.expect(std.mem.indexOf(u8, firewall_guidance, "pkexec ufw allow 1716/tcp") != null);
    try testing.expect(std.mem.indexOf(u8, firewall_guidance, "pkexec ufw allow 1739:1764/tcp") != null);
    try testing.expect(std.mem.indexOf(u8, firewall_guidance, "never disables the firewall") != null);
    try testing.expect(std.mem.indexOf(u8, firewall_guidance, "firewalld") != null);
}
