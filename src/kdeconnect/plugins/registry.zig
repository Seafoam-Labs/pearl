//! Capability registry for implemented KDE Connect plugins.
//! Capability names are data, never commands or object paths.
const std = @import("std");
const protocol = @import("../protocol.zig");
const sms = @import("../sms_model.zig");
const contacts = @import("../contacts.zig");
const notification = @import("notification.zig");

pub const Plugin = enum(u8) {
    battery,
    connectivity_report,
    ping,
    findmyphone,
    share,
    notification,
    clipboard,
    runcommand,
    mpris,
    telephony,
    systemvolume,
    contacts,
    sms,
};

pub const Descriptor = struct {
    plugin: Plugin,
    incoming: []const []const u8,
    outgoing: []const []const u8,
    /// Only plugins with real packet handlers may be advertised as local
    /// capabilities. Models without an end-to-end integration stay hidden.
    implemented: bool = true,
};

const battery_in = [_][]const u8{"kdeconnect.battery"};
const battery_out = [_][]const u8{"kdeconnect.battery.request"};
const connectivity_in = [_][]const u8{"kdeconnect.connectivity_report"};
const connectivity_out = [_][]const u8{"kdeconnect.connectivity_report.request"};
const ping_in = [_][]const u8{protocol.packet_ping};
const ping_out = [_][]const u8{protocol.packet_ping};
const find_in = [_][]const u8{ "kdeconnect.findmyphone.request", "kdeconnect.findmyphone.ack" };
const find_out = [_][]const u8{ "kdeconnect.findmyphone.request", "kdeconnect.findmyphone.ack" };
const share_in = [_][]const u8{protocol.packet_share};
const share_out = [_][]const u8{protocol.packet_share};
const notification_in = [_][]const u8{ protocol.packet_notification, notification.reply_packet, notification.action_packet, notification.remove_packet };
const notification_out = notification_in;
const clipboard_in = [_][]const u8{ protocol.packet_clipboard, "kdeconnect.clipboard.paste" };
const clipboard_out = clipboard_in;
const command_in = [_][]const u8{ "kdeconnect.runcommand.request", "kdeconnect.runcommand.display", "kdeconnect.remotecommands.request", "kdeconnect.remotecommands.display" };
const command_out = [_][]const u8{ "kdeconnect.runcommand.request", "kdeconnect.runcommand.display", "kdeconnect.remotecommands.request", "kdeconnect.remotecommands.display" };
const mpris_in = [_][]const u8{ "kdeconnect.mpris.request", "kdeconnect.mpris.change", "kdeconnect.mpris.export", "kdeconnect.mpris.remove", "kdeconnect.mpris.get", "kdeconnect.mpris.signal" };
const mpris_out = [_][]const u8{ "kdeconnect.mpris.request", "kdeconnect.mpris.change", "kdeconnect.mpris.export", "kdeconnect.mpris.remove", "kdeconnect.mpris.get", "kdeconnect.mpris.signal" };
const telephony_in = [_][]const u8{ "kdeconnect.telephony.request", "kdeconnect.telephony.sms", "kdeconnect.telephony.calls", "kdeconnect.telephony.volume" };
const telephony_out = [_][]const u8{ "kdeconnect.telephony.request", "kdeconnect.telephony.sms", "kdeconnect.telephony.calls", "kdeconnect.telephony.volume" };
const volume_in = [_][]const u8{protocol.packet_system_volume};
const volume_out = [_][]const u8{protocol.packet_system_volume};
const contacts_in = [_][]const u8{ contacts.response_vcards_packet_type, contacts.request_all_uids_timestamps_packet_type, contacts.request_vcards_by_uid_packet_type };
const contacts_out = contacts_in;
const sms_in = [_][]const u8{ sms.messages_packet, sms.attachment_file_packet };
const sms_out = [_][]const u8{ sms.request_packet, sms.conversations_request_packet, sms.conversation_request_packet, sms.attachment_request_packet };

pub const descriptors = [_]Descriptor{
    .{ .plugin = .battery, .incoming = &battery_in, .outgoing = &battery_out },
    .{ .plugin = .connectivity_report, .incoming = &connectivity_in, .outgoing = &connectivity_out },
    .{ .plugin = .ping, .incoming = &ping_in, .outgoing = &ping_out },
    .{ .plugin = .findmyphone, .incoming = &find_in, .outgoing = &find_out },
    .{ .plugin = .share, .incoming = &share_in, .outgoing = &share_out },
    .{ .plugin = .notification, .incoming = &notification_in, .outgoing = &notification_out },
    .{ .plugin = .clipboard, .incoming = &clipboard_in, .outgoing = &clipboard_out },
    .{ .plugin = .runcommand, .incoming = &command_in, .outgoing = &command_out, .implemented = false },
    .{ .plugin = .mpris, .incoming = &mpris_in, .outgoing = &mpris_out, .implemented = false },
    .{ .plugin = .telephony, .incoming = &telephony_in, .outgoing = &telephony_out, .implemented = false },
    .{ .plugin = .systemvolume, .incoming = &volume_in, .outgoing = &volume_out, .implemented = false },
    .{ .plugin = .contacts, .incoming = &contacts_in, .outgoing = &contacts_out },
    .{ .plugin = .sms, .incoming = &sms_in, .outgoing = &sms_out },
};

pub fn bit(plugin: Plugin) u128 {
    return @as(u128, 1) << @intCast(@backingInt(plugin));
}

pub fn allMask() u128 {
    var result: u128 = 0;
    for (descriptors) |descriptor| result |= bit(descriptor.plugin);
    return result;
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

/// Map only known, implemented capabilities. Unknown remote input or future
/// plugin names are ignored rather than being accidentally advertised.
pub fn maskFor(capabilities: []const []const u8) u128 {
    var result: u128 = 0;
    for (descriptors) |descriptor| {
        if (!descriptor.implemented) continue;
        var matches = false;
        for (capabilities) |capability| {
            if (contains(descriptor.incoming, capability) or contains(descriptor.outgoing, capability)) {
                matches = true;
                break;
            }
        }
        if (matches) result |= bit(descriptor.plugin);
    }
    return result;
}

pub const CapabilitySide = enum { incoming, outgoing };

/// Build the de-duplicated local capability list advertised in the identity.
pub fn localCapabilities(allocator: std.mem.Allocator, side: CapabilitySide) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(allocator);
    for (descriptors) |descriptor| {
        if (!descriptor.implemented) continue;
        const source = if (side == .incoming) descriptor.incoming else descriptor.outgoing;
        for (source) |capability| {
            if (contains(result.items, capability)) continue;
            try result.append(allocator, capability);
        }
    }
    return result.toOwnedSlice(allocator);
}

pub fn supportsPacket(mask: u128, plugin: Plugin, packet_type: []const u8) bool {
    if ((mask & bit(plugin)) == 0) return false;
    for (descriptors) |descriptor| {
        if (descriptor.plugin != plugin) continue;
        return contains(descriptor.incoming, packet_type) or contains(descriptor.outgoing, packet_type);
    }
    return false;
}

pub fn validateCommand(program: []const u8, allowlist: []const []const u8) !void {
    if (program.len == 0 or program.len > 4096) return error.InvalidCommand;
    for (program) |c| if (c == 0 or c < 0x20 or c == 0x7f) return error.InvalidCommand;
    for (allowlist) |allowed| if (std.mem.eql(u8, allowed, program)) return;
    return error.CommandNotAllowed;
}

test "registry advertises implemented plugins and never remote input" {
    const testing = std.testing;
    try testing.expect((allMask() & bit(.sms)) != 0);
    const mask = maskFor(&.{ "kdeconnect.ping", "kdeconnect.mousepad", "kdeconnect.presenter", "kdeconnect.remotekeyboard", "future.plugin" });
    try testing.expect((mask & bit(.ping)) != 0);
    try testing.expectEqual(@as(u128, bit(.ping)), mask);
    try testing.expect(!supportsPacket(mask, .ping, "kdeconnect.mousepad"));
}

test "remote commands require an exact user allowlist entry" {
    const testing = std.testing;
    const allowed = [_][]const u8{"/usr/bin/notify-send"};
    try validateCommand("/usr/bin/notify-send", &allowed);
    try testing.expectError(error.CommandNotAllowed, validateCommand("/bin/sh", &allowed));
    try testing.expectError(error.CommandNotAllowed, validateCommand("/usr/bin/notify-send;id", &allowed));
    try testing.expectError(error.InvalidCommand, validateCommand("bad\ncommand", &allowed));
}
