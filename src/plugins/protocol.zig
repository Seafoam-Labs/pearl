const std = @import("std");
const m = @import("model.zig");
pub const HostState = @import("activity_policy.zig").HostState;
pub const DisplayAvailability = @import("display_policy.zig").Availability;
/// Bounded display facts pushed from the supervisor to the helper each request.
/// Wire-friendly (slice, not fixed array) so JSON stays compact.
pub const DisplayState = struct {
    availability: DisplayAvailability = .unsupported,
    epoch: u64 = 1,
    outputs: []const m.DisplayInfo = &.{},
};
pub const Request = struct { version: u8 = 4, generation: u64, sequence: u64, state: HostState = .{}, display: DisplayState = .{}, event: ?m.Event = null };
pub const Reply = struct { version: u8 = 4, generation: u64, sequence: u64, activity_requested: bool = false, activity_epoch: u64 = 1, display_requested: bool = false, scene: ?m.Scene = null, timer_ms: u32 = 0, timer_changed: bool = false, error_code: ?[]const u8 = null };

/// Process-control operation requested by a guest host import mid-callback.
pub const Op = enum { start, stop, poll };
/// Helper → supervisor request issued *during* a callback (nested in the
/// outstanding Request/Reply). `hc` discriminates it from the final Reply.
pub const HostCall = struct {
    version: u8 = 4,
    generation: u64,
    sequence: u64,
    call_seq: u32,
    hc: bool = true,
    op: Op,
    name: []const u8 = "",
    handle: u32 = 0,
    args: []const m.Setting = &.{},
};
/// Supervisor → helper response to a HostCall.
pub const HostReply = struct {
    version: u8 = 4,
    generation: u64,
    sequence: u64,
    call_seq: u32,
    ok: bool,
    handle: u32 = 0,
    status: ?m.ProcessStatus = null,
    error_code: ?[]const u8 = null,
};

pub fn parse(comptime T: type, alloc: std.mem.Allocator, bytes: []const u8) !T {
    try @import("../config/preferences.zig").boundedJson(bytes, m.Limits.frame, 12);
    const value = try std.json.parseFromSliceLeaky(T, alloc, bytes, .{ .allocate = .alloc_always });
    if (value.version != 4 or value.generation == 0 or value.sequence == 0) return error.PluginProtocol;
    return value;
}

/// True when a frame is a mid-callback HostCall rather than the final Reply.
pub fn isHostCall(alloc: std.mem.Allocator, bytes: []const u8) bool {
    @import("../config/preferences.zig").boundedJson(bytes, m.Limits.frame, 12) catch return false;
    const Peek = struct { hc: bool = false };
    const value = std.json.parseFromSliceLeaky(Peek, alloc, bytes, .{ .ignore_unknown_fields = true }) catch return false;
    return value.hc;
}

test "wire rejects stale version and repeated JSON keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.PluginProtocol, parse(Request, arena.allocator(), "{\"version\":1,\"generation\":1,\"sequence\":1,\"event\":{\"kind\":\"activate\"}}"));
    try std.testing.expectError(error.PluginProtocol, parse(Request, arena.allocator(), "{\"version\":3,\"generation\":1,\"sequence\":1,\"event\":{\"kind\":\"activate\"}}"));
    try std.testing.expectError(error.DuplicateField, parse(Request, arena.allocator(), "{\"generation\":1,\"generation\":2,\"sequence\":1,\"event\":{\"kind\":\"activate\"}}"));
}

test "wire carries bounded display facts and subscription intent at version 4" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const req = try parse(Request, alloc, "{\"version\":4,\"generation\":7,\"sequence\":2,\"display\":{\"availability\":\"available\",\"epoch\":4,\"outputs\":[{\"connector\":\"DP-1\",\"mode_mhz\":144000,\"live_mhz\":143700,\"vrr\":\"active\",\"source\":\"present_delta\",\"age_ms\":120}]},\"event\":{\"kind\":\"timer\"}}");
    try std.testing.expectEqual(DisplayAvailability.available, req.display.availability);
    try std.testing.expectEqual(@as(usize, 1), req.display.outputs.len);
    try std.testing.expectEqualStrings("DP-1", req.display.outputs[0].connector);
    try std.testing.expectEqual(@as(u32, 143700), req.display.outputs[0].live_mhz);
    const reply = try parse(Reply, alloc, "{\"version\":4,\"generation\":7,\"sequence\":2,\"display_requested\":true,\"timer_ms\":500,\"timer_changed\":true}");
    try std.testing.expect(reply.display_requested);
    try std.testing.expectEqual(@as(u32, 500), reply.timer_ms);
}

test "host-call frames are distinguished from replies and carry process ops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const call_bytes = "{\"version\":4,\"generation\":7,\"sequence\":2,\"call_seq\":1,\"hc\":true,\"op\":\"start\",\"name\":\"record\",\"args\":[{\"key\":\"output\",\"value\":\"clip.mp4\"}]}";
    try std.testing.expect(isHostCall(alloc, call_bytes));
    const call = try parse(HostCall, alloc, call_bytes);
    try std.testing.expectEqual(Op.start, call.op);
    try std.testing.expectEqualStrings("record", call.name);
    try std.testing.expectEqual(@as(usize, 1), call.args.len);
    const reply_bytes = "{\"version\":4,\"generation\":7,\"sequence\":2,\"timer_ms\":500}";
    try std.testing.expect(!isHostCall(alloc, reply_bytes));
    const host_reply = try parse(HostReply, alloc, "{\"version\":4,\"generation\":7,\"sequence\":2,\"call_seq\":1,\"ok\":true,\"handle\":3,\"status\":{\"state\":\"running\",\"exit_code\":0,\"stdout\":\"\",\"stderr\":\"\"}}");
    try std.testing.expect(host_reply.ok);
    try std.testing.expectEqual(@as(u32, 3), host_reply.handle);
    try std.testing.expectEqual(m.ProcessState.running, host_reply.status.?.state);
}
