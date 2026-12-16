//! Shared wire-contract foundation for the daemon, CLI and GTK-free app model.
//! Pure Zig: no GLib, GTK, libcurl or SQLite imports are allowed here.
const std = @import("std");

pub const contract_version: u32 = 1;

pub const Limits = struct {
    max_open_chats: u32 = 3,
    max_subject_chars: u32 = 100,
    max_message_chars: u32 = 4000,
    max_attachment_bytes: u64 = 10 * 1024 * 1024,
    attachments_per_message: u32 = 4,
    msg_rate_per_hour: u32 = 60,
    attach_rate_per_hour: u32 = 20,
    wss_connections_per_device: u32 = 3,
};

pub const default_limits: Limits = .{};

test "quota defaults match the support contract" {
    try std.testing.expectEqual(@as(u32, 1), contract_version);
    try std.testing.expectEqual(@as(u32, 3), default_limits.max_open_chats);
    try std.testing.expectEqual(@as(u32, 100), default_limits.max_subject_chars);
    try std.testing.expectEqual(@as(u32, 4000), default_limits.max_message_chars);
    try std.testing.expectEqual(@as(u64, 10485760), default_limits.max_attachment_bytes);
    try std.testing.expectEqual(@as(u32, 4), default_limits.attachments_per_message);
    try std.testing.expectEqual(@as(u32, 60), default_limits.msg_rate_per_hour);
    try std.testing.expectEqual(@as(u32, 20), default_limits.attach_rate_per_hour);
    try std.testing.expectEqual(@as(u32, 3), default_limits.wss_connections_per_device);
}
