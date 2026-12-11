const std = @import("std");
var libpearl_module: *std.Build.Module = undefined;
var pearl_themes_module: *std.Build.Module = undefined;
pub fn build(b: *std.Build) void {
    defer @import("pearl_ffi").attach(b, b.path("../../bindings/c"));
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const system_core = b.option(bool, "system-core", "Link the installed libpearl-1 core instead of building it in-tree") orelse false;
    const libpearl = b.dependency("libpearl", .{ .target = target, .optimize = optimize, .@"system-core" = system_core });
    libpearl_module = libpearl.module("libpearl");
    pearl_themes_module = libpearl.module("pearl-themes");
    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const scanner = @import("wayland").Scanner.create(b, .{ .wayland_xml = b.path("../../bindings/protocols/wayland.xml"), .wayland_protocols = b.path("../../bindings/protocols") });
    scanner.addCustomProtocol(b.path("../../bindings/protocols/aqueous-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("../../bindings/protocols/ext-workspace-v1.xml"));
    scanner.generate("aqueous_shell_manager_v1", 2);
    const native = createModule(b, .{ .root_source_file = scanner.result, .target = target, .optimize = optimize });
    const appearance = createModule(b, .{ .root_source_file = b.path("../../src/appearance_client.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2", "gdkwayland4" }) |name| appearance.addImport(name, bindings.module(name));
    appearance.addImport("wayland", native);
    for ([_][]const u8{ "gtk4", "wayland-client", "libpng" }) |name| appearance.linkSystemLibrary(name, .{ .use_pkg_config = .yes });
    const options = b.addOptions();
    options.addOption(bool, "test_hooks", b.option(bool, "test-hooks", "Enable isolated integration instrumentation") orelse false);
    const git_variant = b.option(bool, "git-variant", "Use the Git application identity") orelse false;
    options.addOption(bool, "git_variant", git_variant);
    const module = createModule(b, .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    module.linkSystemLibrary("gio-unix-2.0", .{ .use_pkg_config = .yes });
    module.addOptions("build_options", options);
    module.addAnonymousImport("style", .{ .root_source_file = b.path("resources/style.css") });
    module.addAnonymousImport("theme_style", .{ .root_source_file = b.path("resources/theme.css") });
    module.addImport("appearance_client", appearance);
    // Shared by path with the parent tree so every executable renders identical
    // log lines and redacts untrusted text the same way.
    const logging = createModule(b, .{ .root_source_file = b.path("../../src/core/logging.zig"), .target = target, .optimize = optimize });
    module.addImport("logging", logging);
    const exe = b.addExecutable(.{ .name = if (git_variant) "dome-git" else "dome", .root_module = module });
    b.installArtifact(exe);
    const generated = b.addWriteFiles();
    const identity = if (git_variant) "org.aqueous.Dome.Git" else "org.aqueous.Dome";
    inline for (.{ .{ "packaging/org.aqueous.Dome.desktop", "share/applications", "desktop" }, .{ "packaging/org.aqueous.Dome.metainfo.xml", "share/metainfo", "metainfo.xml" } }) |entry| {
        const original = @embedFile(entry[0]);
        const named = std.mem.replaceOwned(u8, b.allocator, original, "org.aqueous.Dome", identity) catch @panic("Out of memory");
        const launcher = if (git_variant) std.mem.replaceOwned(u8, b.allocator, named, "Exec=dome", "Exec=dome-git") catch @panic("Out of memory") else named;
        const content = if (git_variant) std.mem.replaceOwned(u8, b.allocator, launcher, "<binary>dome</binary>", "<binary>dome-git</binary>") catch @panic("Out of memory") else launcher;
        const file = generated.add(entry[2], content);
        b.getInstallStep().dependOn(&b.addInstallFile(file, b.fmt("{s}/{s}.{s}", .{ entry[1], identity, entry[2] })).step);
    }
    b.installFile("resources/org.aqueous.Dome.svg", b.fmt("share/icons/hicolor/scalable/apps/{s}.svg", .{identity}));
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Launch Dome").dependOn(&run.step);
    const test_step = b.step("test", "Test metric contracts, parsers, identities and live collector lifecycle");
    for ([_][]const u8{ "src/core/model.zig", "src/collectors/linux.zig" }) |path| {
        const tm = createModule(b, .{ .root_source_file = b.path(path), .target = target, .optimize = optimize, .link_libc = true });
        // A common root permits collector tests to import the pure model.
        const tests = if (std.mem.eql(u8, path, "src/core/model.zig")) b.addTest(.{ .root_module = tm }) else blk: {
            tm.root_source_file = b.path("src/tests.zig");
            tm.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
            tm.linkSystemLibrary("gio-unix-2.0", .{ .use_pkg_config = .yes });
            tm.addImport("appearance_client", appearance);
            tm.addAnonymousImport("theme_style", .{ .root_source_file = b.path("resources/theme.css") });
            break :blk b.addTest(.{ .root_module = tm });
        };
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const test_options = b.addOptions();
    test_options.addOption(bool, "test_hooks", true);
    test_options.addOption(bool, "git_variant", false);
    const im = createModule(b, .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    im.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    im.linkSystemLibrary("gio-unix-2.0", .{ .use_pkg_config = .yes });
    im.addOptions("build_options", test_options);
    im.addAnonymousImport("style", .{ .root_source_file = b.path("resources/style.css") });
    im.addAnonymousImport("theme_style", .{ .root_source_file = b.path("resources/theme.css") });
    im.addImport("appearance_client", appearance);
    im.addImport("logging", logging);
    const ie = b.addExecutable(.{ .name = "dome-test", .root_module = im });
    const integration = b.addSystemCommand(&.{ "python3", "tests/native.py", "--binary" });
    integration.addArtifactArg(ie);
    integration.addPassthruArgs();
    b.step("integration", "Run native GTK tests in a private Aqueous session").dependOn(&integration.step);
    const themes = b.addSystemCommand(&.{ "python3", "tests/themes.py", "--binary" });
    themes.addArtifactArg(ie);
    themes.addPassthruArgs();
    b.step("integration-themes", "Verify live committed Pearl appearance in a private session").dependOn(&themes.step);
    const bm = createModule(b, .{ .root_source_file = b.path("src/benchmark.zig"), .target = target, .optimize = optimize, .link_libc = true });
    bm.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    bm.linkSystemLibrary("gio-unix-2.0", .{ .use_pkg_config = .yes });
    const benchmark = b.addExecutable(.{ .name = "dome-graph-benchmark", .root_module = bm });
    b.step("benchmark", "Measure Cairo graph drawing on a software image surface").dependOn(&b.addRunArtifact(benchmark).step);
}

fn createModule(b: *std.Build, opts: std.Build.Module.CreateOptions) *std.Build.Module {
    const m = b.addModule(b.fmt("pearl_root_{d}", .{b.modules.count()}), opts);
    const runtime = b.modules.get("pearl_i18n") orelse blk: {
        const runtime = b.addModule("pearl_i18n", .{ .root_source_file = b.path("../../src/i18n/runtime.zig"), .target = opts.target orelse b.graph.host, .optimize = opts.optimize orelse .debug, .link_libc = true });
        const options = b.addOptions();
        options.addOption([]const u8, "prefix", b.option([]const u8, "i18n-prefix", "Language pack installation prefix") orelse "/usr");
        runtime.addOptions("i18n_options", options);
        runtime.addImport("libpearl-i18n", b.dependency("libpearl_i18n", .{ .target = opts.target orelse b.graph.host, .optimize = opts.optimize orelse .debug }).module("libpearl-i18n"));
        break :blk runtime;
    };
    const app_c: @import("translate_c").Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "app_c",
        .c_source_file = b.path("src/platform/c.h"),
        .target = opts.target orelse b.graph.host,
        .optimize = opts.optimize orelse .debug,
        .link_system_libs = &.{ .{ .name = "gtk4" }, .{ .name = "gio-unix-2.0" } },
    });
    m.addImport("pearl_app_c", app_c.mod);
    m.addImport("i18n", runtime);
    m.addImport("libpearl", libpearl_module);
    m.addImport("pearl-themes", pearl_themes_module);
    return m;
}
