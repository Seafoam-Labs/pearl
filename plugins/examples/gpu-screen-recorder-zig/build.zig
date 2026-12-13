const std = @import("std");

pub fn build(b: *std.Build) void {
    // Requires the pearl:plugin@0.2.0 C SDK (wit-bindgen 0.62.0 output) generated
    // from plugins/wit-v2/plugin.wit, including the process-control imports.
    const sdk = b.option([]const u8, "sdk-dir", "Generated WIT 0.2.0 C bindings directory") orelse @panic("provide -Dsdk-dir");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const translated: @import("translate_c").Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "plugin_c",
        .c_source_file = .{ .cwd_relative = b.pathJoin(&.{ sdk, "plugin.h" }) },
        .target = target,
        .optimize = .small,
    });
    const root = b.createModule(.{ .root_source_file = b.path("plugin.zig"), .target = target, .optimize = .small, .link_libc = true });
    root.addImport("plugin_c", translated.mod);
    const object = b.addObject(.{ .name = "gpu-screen-recorder-zig", .root_module = root });
    b.getInstallStep().dependOn(&b.addInstallFile(object.getEmittedBin(), "gpu-screen-recorder-zig.o").step);
}
