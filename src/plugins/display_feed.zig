//! Pure mapping from the Aqueous display observation to bounded plugin display
//! facts. No GTK or IPC ownership; testable against JSON fixtures. The shell
//! feeds the result to `plugins.Manager.setDisplay`.
const std = @import("std");
const am = @import("../config/aqueous_model.zig");
const m = @import("model.zig");

fn rate(v: am.Value) u32 {
    return switch (v) {
        .integer => if (v.integer >= 0 and v.integer <= 1_000_000) @intCast(v.integer) else 0,
        .float => if (v.float >= 0 and v.float <= 1_000_000) @intFromFloat(v.float) else 0,
        .number_string => std.fmt.parseInt(u32, v.number_string, 10) catch 0,
        else => 0,
    };
}
fn flag(v: am.Value) bool {
    return v == .bool and v.bool;
}

/// Derive the guest-facing adaptive-sync state from observation facts.
pub fn vrrState(out: am.Value) m.VrrState {
    if (am.str(am.get(out, "adaptive_sync_error")).len > 0) return .@"error";
    const support = am.get(am.get(out, "support"), "vrr");
    const actual = flag(am.get(out, "actual_vrr"));
    const supported = flag(am.get(support, "test")) or flag(am.get(support, "preview")) or actual;
    if (!supported) return .unsupported;
    if (actual) return .active;
    const actual_obj = am.get(out, "actual");
    const configured = flag(am.get(actual_obj, "adaptive_sync"));
    const fullscreen_only = flag(am.get(actual_obj, "fullscreen_only_adaptive_sync"));
    if (configured and fullscreen_only) return .fullscreen_only;
    if (configured or flag(am.get(out, "effective_adaptive_sync"))) return .enabled;
    return .off;
}

fn refreshSource(v: am.Value) m.RefreshSource {
    const s = am.str(v);
    if (std.mem.eql(u8, s, "present_refresh")) return .present_refresh;
    if (std.mem.eql(u8, s, "present_delta")) return .present_delta;
    return .mode;
}

/// Fill `out` with enabled-output facts in observation order (first = primary).
/// Returns the number written, clamped to `out.len`. Connector strings borrow
/// from `observation`; the caller copies them into owned storage immediately.
pub fn fromObservation(observation: am.Value, out: []m.DisplayInfo) usize {
    var n: usize = 0;
    for (am.list(am.get(observation, "outputs"))) |o| {
        if (n >= out.len) break;
        const connector = am.str(am.get(o, "connector"));
        if (connector.len == 0) continue;
        const actual = am.get(o, "actual");
        if (!flag(am.get(actual, "enabled"))) continue;
        out[n] = .{
            .connector = connector,
            .mode_mhz = rate(am.get(am.get(actual, "mode"), "refresh_mhz")),
            .live_mhz = rate(am.get(o, "live_refresh_mhz")),
            .vrr = vrrState(o),
            .source = refreshSource(am.get(o, "refresh_source")),
            .age_ms = rate(am.get(o, "refresh_age_ms")),
        };
        n += 1;
    }
    return n;
}

test "observation maps mode and live rates, VRR state and source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const obs = try std.json.parseFromSliceLeaky(am.Value, alloc,
        \\{"outputs":[
        \\ {"connector":"DP-1","actual":{"enabled":true,"adaptive_sync":true,"fullscreen_only_adaptive_sync":false,"mode":{"refresh_mhz":144000}},"actual_vrr":true,"effective_adaptive_sync":true,"adaptive_sync_error":"","live_refresh_mhz":143700,"refresh_age_ms":120,"refresh_source":"present_delta","support":{"vrr":{"test":true,"preview":true}}},
        \\ {"connector":"HDMI-A-1","actual":{"enabled":true,"adaptive_sync":false,"mode":{"refresh_mhz":60000}},"actual_vrr":false,"effective_adaptive_sync":false,"support":{"vrr":{"test":false,"preview":false}}}
        \\]}
    , .{});
    var buf: [m.Limits.outputs]m.DisplayInfo = undefined;
    const n = fromObservation(obs, &buf);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("DP-1", buf[0].connector);
    try std.testing.expectEqual(@as(u32, 144000), buf[0].mode_mhz);
    try std.testing.expectEqual(@as(u32, 143700), buf[0].live_mhz);
    try std.testing.expectEqual(m.VrrState.active, buf[0].vrr);
    try std.testing.expectEqual(m.RefreshSource.present_delta, buf[0].source);
    try std.testing.expectEqual(m.VrrState.unsupported, buf[1].vrr);
    try std.testing.expectEqual(@as(u32, 0), buf[1].live_mhz);
}

test "disabled outputs are skipped and fullscreen-only and error states map" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const obs = try std.json.parseFromSliceLeaky(am.Value, alloc,
        \\{"outputs":[
        \\ {"connector":"DP-2","actual":{"enabled":false}},
        \\ {"connector":"DP-3","actual":{"enabled":true,"adaptive_sync":true,"fullscreen_only_adaptive_sync":true,"mode":{"refresh_mhz":120000}},"actual_vrr":false,"effective_adaptive_sync":false,"support":{"vrr":{"preview":true}}},
        \\ {"connector":"DP-4","actual":{"enabled":true,"adaptive_sync":true,"mode":{"refresh_mhz":60000}},"actual_vrr":false,"adaptive_sync_error":"vrr_failed","support":{"vrr":{"preview":true}}}
        \\]}
    , .{});
    var buf: [m.Limits.outputs]m.DisplayInfo = undefined;
    const n = fromObservation(obs, &buf);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("DP-3", buf[0].connector);
    try std.testing.expectEqual(m.VrrState.fullscreen_only, buf[0].vrr);
    try std.testing.expectEqual(m.VrrState.@"error", buf[1].vrr);
}

test "empty observation yields no facts" {
    var buf: [m.Limits.outputs]m.DisplayInfo = undefined;
    try std.testing.expectEqual(@as(usize, 0), fromObservation(.null, &buf));
}
