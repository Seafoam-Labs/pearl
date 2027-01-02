//! Once-per-login-session autostart launch claim. The shell launches XDG
//! autostart entries itself; a shell or compositor restarted within the same
//! login session (systemd Restart=on-failure, resume recovery) must not launch
//! them again. The claim is a marker keyed to the logind login-session id and
//! boot id under XDG_RUNTIME_DIR (tmpfs, cleared on logout/reboot), hashed into
//! a safe filename and created atomically with O_EXCL so only the first shell
//! instance wins. Pure std, so it is unit-testable without GTK or a compositor.
const std = @import("std");

pub const boot_id_max = 128;

/// Reads the kernel boot ID into `buffer`; empty when unavailable.
pub fn bootId(buffer: *[boot_id_max]u8) []const u8 {
    const fd = std.c.open("/proc/sys/kernel/random/boot_id", .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0));
    if (fd < 0) return "";
    defer _ = std.c.close(fd);
    var used: usize = 0;
    while (used < buffer.len) {
        const n = std.c.read(fd, buffer[used..].ptr, buffer.len - used);
        if (n <= 0) break;
        used += @intCast(n);
    }
    const id = std.mem.trim(u8, buffer[0..used], " \t\r\n");
    return if (id.len <= boot_id_max) id else "";
}

/// Returns true when this caller created the marker and should launch; false
/// when a previous instance already claimed the login session. Unavailable
/// marker storage fails open (true) so autostart is never worse than without
/// the guard; only a confirmed existing marker suppresses the launch.
pub fn claim(runtime: []const u8, boot_id: []const u8, login_session: []const u8) bool {
    if (runtime.len == 0 or runtime.len > 4096 or login_session.len == 0 or login_session.len > 128 or boot_id.len > boot_id_max) return true;
    var dir_buffer: [4096 + 8]u8 = undefined;
    const dir = std.mem.printSentinel(&dir_buffer, "{s}/pearl", .{runtime}, 0) catch return true;
    _ = std.c.mkdir(dir, 0o700);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("pearl-autostart-v2\x00");
    hash.update(boot_id);
    hash.update("\x00");
    hash.update(login_session);
    const key = std.fmt.bytesToHex(hash.finalResult(), .lower);
    var path_buffer: [4096 + 128]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "{s}/pearl/autostart-{s}.lock", .{ runtime, key }, 0) catch return true;
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c_uint, 0o600));
    if (fd >= 0) {
        _ = std.c.close(fd);
        return true;
    }
    return std.c.errno(fd) != .EXIST;
}

test "claim launches once per login session and again for a new login or boot" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [512]u8 = undefined;
    const runtime = try std.mem.printSentinel(&path_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    const boot_a: []const u8 = "11111111-1111-1111-1111-111111111111";
    const boot_b: []const u8 = "22222222-2222-2222-2222-222222222222";
    try t.expect(claim(runtime, boot_a, "3"));
    try t.expect(!claim(runtime, boot_a, "3"));
    try t.expect(claim(runtime, boot_a, "4"));
    try t.expect(!claim(runtime, boot_a, "4"));
    try t.expect(claim(runtime, boot_b, "3"));
    try t.expect(!claim(runtime, boot_b, "3"));
}

test "claim hashes the login session before naming the marker" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [512]u8 = undefined;
    const runtime = try std.mem.printSentinel(&path_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    const boot: []const u8 = "11111111-1111-1111-1111-111111111111";
    try t.expect(claim(runtime, boot, "../../escape/three"));
    try t.expect(!claim(runtime, boot, "../../escape/three"));
}

test "claim fails open when marker storage is unusable or identity is empty" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [512]u8 = undefined;
    const runtime = try std.mem.printSentinel(&path_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    try t.expect(claim("", "boot", "3"));
    try t.expect(claim("/nonexistent-pearl-autostart-runtime/nope", "boot", "3"));
    try t.expect(claim(runtime, "boot", ""));
    try t.expect(claim(runtime, "boot", ""));
}
