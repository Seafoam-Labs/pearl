//! Validates the concrete gpu-screen-recorder and refresh-tracker example
//! manifests against the plugin contract. Isolated here (imported only by the
//! pure test root) so the embedded fixture imports do not leak into modules
//! that lack them.
const std = @import("std");
const m = @import("model.zig");

test "gpu-screen-recorder example manifest is valid" {
    const bytes = @embedFile("gpu_recorder_manifest");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try std.json.parseFromSliceLeaky(m.Manifest, arena.allocator(), bytes, .{});
    try manifest.validate();
    try std.testing.expect(manifest.capabilities.process_control);
    try std.testing.expectEqualStrings(m.api_v2, manifest.interface);
    const proc = manifest.findProcess("record") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/usr/bin/gpu-screen-recorder", proc.exec);
    try std.testing.expectEqual(m.StopSignal.sigint, proc.stop_signal);
    try std.testing.expect(proc.findArg("output") != null);
    try std.testing.expect(proc.findArg("framerate") != null);
}

test "refresh-tracker example manifest declares display and desktop overlay capabilities" {
    const bytes = @embedFile("refresh_tracker_manifest");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try std.json.parseFromSliceLeaky(m.Manifest, arena.allocator(), bytes, .{});
    try manifest.validate();
    try std.testing.expect(manifest.capabilities.display_info);
    try std.testing.expect(manifest.capabilities.overlay);
    try std.testing.expectEqualStrings(m.api_v2, manifest.interface);
    // A floating overlay kept visible over fullscreen is a valid configuration.
    try manifest.config(.{ .id = manifest.id, .grants = .{ .display_info = true, .overlay = true }, .placement = .{ .mode = .overlay, .hide_fullscreen = false } });
    try std.testing.expectError(error.PluginOverlayDenied, manifest.config(.{ .id = manifest.id, .grants = .{ .display_info = true }, .placement = .{ .mode = .overlay } }));
}
