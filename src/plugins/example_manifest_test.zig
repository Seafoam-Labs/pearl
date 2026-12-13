//! Validates the concrete gpu-screen-recorder example manifest against the
//! plugin contract. Isolated here (imported only by the pure test root) so the
//! embedded fixture import does not leak into modules that lack it.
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
