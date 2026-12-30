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
    const git_variant = b.option(bool, "git-variant", "Use the Git runtime preview helper") orelse false;
    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const scanner = @import("wayland").Scanner.create(b, .{ .wayland_xml = b.path("../../bindings/protocols/wayland.xml"), .wayland_protocols = b.path("../../bindings/protocols") });
    scanner.addCustomProtocol(b.path("../../bindings/protocols/aqueous-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("../../bindings/protocols/ext-workspace-v1.xml"));
    scanner.generate("aqueous_shell_manager_v1", 2);
    const native = createModule(b, .{ .root_source_file = scanner.result, .target = target, .optimize = optimize });
    // Shared read-only appearance boundary with the parent tree, identical to Dome's.
    const appearance = createModule(b, .{ .root_source_file = b.path("../../src/appearance_client.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2", "gdkwayland4" }) |name| appearance.addImport(name, bindings.module(name));
    appearance.addImport("wayland", native);
    for ([_][]const u8{ "gtk4", "wayland-client", "libpng" }) |name| appearance.linkSystemLibrary(name, .{ .use_pkg_config = .yes });
    const options = b.addOptions();
    options.addOption(bool, "test_hooks", b.option(bool, "test-hooks", "Enable test-only state inspection") orelse false);
    const module = createModule(b, .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "giounix2", "glib2", "gobject2", "pango1", "gdkpixbuf2", "graphene1", "gsk4" }) |name| module.addImport(name, bindings.module(name));
    module.addAnonymousImport("style", .{ .root_source_file = b.path("resources/style.css") });
    module.addAnonymousImport("theme_style", .{ .root_source_file = b.path("resources/theme.css") });
    module.addAnonymousImport("trash_full_icon", .{ .root_source_file = b.path("resources/phyto-trash-full-symbolic.svg") });
    module.addImport("appearance_client", appearance);
    module.addOptions("build_options", options);
    module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    // Shared by path with the parent tree so every executable renders identical
    // log lines and redacts untrusted text the same way.
    const logging = createModule(b, .{ .root_source_file = b.path("../../src/core/logging.zig"), .target = target, .optimize = optimize });
    const diagnostics = createModule(b, .{ .root_source_file = b.path("../../src/diagnostics_bridge.zig"), .target = target, .optimize = optimize });
    diagnostics.addImport("appearance_client", appearance);
    module.addImport("logging", logging);
    module.addImport("diagnostics", diagnostics);
    module.addImport("previews", previewModule(b, bindings, target, optimize, b.path("../../src/files/preview/root.zig"), module.import_table.get("build_options").?, diagnostics));
    module.addImport("file_chooser", chooserModule(b, b.path("../../src/files/chooser.zig"), module, bindings, module.import_table.get("previews").?, git_variant));
    const exe = b.addExecutable(.{ .name = "phyto", .root_module = module });
    b.installArtifact(exe);
    b.installFile("packaging/org.aqueous.Phyto.desktop", "share/applications/org.aqueous.Phyto.desktop");
    b.installFile("resources/org.aqueous.Phyto.svg", "share/icons/hicolor/scalable/apps/org.aqueous.Phyto.svg");
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Launch the native Phyto application").dependOn(&run.step);
    const tests = b.addTest(.{ .root_module = createModule(b, .{ .root_source_file = b.path("src/core/model.zig"), .target = target, .optimize = optimize }) });
    const test_step = b.step("test", "Test navigation, capability policy and file operations");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const preview_tests = b.addTest(.{ .root_module = createModule(b, .{ .root_source_file = b.path("../../src/files/preview/core/preview.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(preview_tests).step);
    const context_tests = b.addTest(.{ .root_module = createModule(b, .{ .root_source_file = b.path("src/core/context.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(context_tests).step);
    const dnd_tests = b.addTest(.{ .root_module = createModule(b, .{ .root_source_file = b.path("src/core/dnd.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(dnd_tests).step);
    const dnd_formats_module = createModule(b, .{ .root_source_file = b.path("src/dnd_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2" }) |name| dnd_formats_module.addImport(name, bindings.module(name));
    dnd_formats_module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    const dnd_formats_tests = b.addTest(.{ .root_module = dnd_formats_module });
    test_step.dependOn(&b.addRunArtifact(dnd_formats_tests).step);
    const engine_module = createModule(b, .{ .root_source_file = b.path("src/operations/engine.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gio2", "glib2" }) |name| engine_module.addImport(name, bindings.module(name));
    const engine_tests = b.addTest(.{ .root_module = engine_module });
    const engine_run = b.addRunArtifact(engine_tests);
    // Replace tests move existing destinations to Trash. Give the whole test
    // process a cache-local data directory: the tests run in parallel, so a
    // per-test environment change would race, and the real Trash stays clean.
    engine_run.setEnvironmentVariable("XDG_DATA_HOME", b.pathResolve(&.{ ".zig-cache", "phyto-engine-test-data" }));
    test_step.dependOn(&engine_run.step);
    const admin_module = createModule(b, .{ .root_source_file = b.path("src/platform/admin.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gio2", "glib2" }) |name| admin_module.addImport(name, bindings.module(name));
    const admin_tests = b.addTest(.{ .root_module = admin_module });
    test_step.dependOn(&b.addRunArtifact(admin_tests).step);
    const io_priority_module = createModule(b, .{ .root_source_file = b.path("src/platform/io_priority.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const io_priority_tests = b.addTest(.{ .root_module = io_priority_module });
    test_step.dependOn(&b.addRunArtifact(io_priority_tests).step);
    const measure_module = createModule(b, .{ .root_source_file = b.path("src/platform/measure.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gio2", "glib2", "gobject2" }) |name| measure_module.addImport(name, bindings.module(name));
    measure_module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    const measure_tests = b.addTest(.{ .root_module = measure_module });
    test_step.dependOn(&b.addRunArtifact(measure_tests).step);
    const network_module = createModule(b, .{ .root_source_file = b.path("src/network_tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2", "pango1", "gdkpixbuf2" }) |name| network_module.addImport(name, bindings.module(name));
    const network_tests = b.addTest(.{ .root_module = network_module });
    test_step.dependOn(&b.addRunArtifact(network_tests).step);
    const appearance_module = createModule(b, .{ .root_source_file = b.path("src/appearance.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2" }) |name| appearance_module.addImport(name, bindings.module(name));
    appearance_module.addImport("appearance_client", appearance);
    appearance_module.addAnonymousImport("theme_style", .{ .root_source_file = b.path("resources/theme.css") });
    appearance_module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    const appearance_tests = b.addTest(.{ .root_module = appearance_module });
    test_step.dependOn(&b.addRunArtifact(appearance_tests).step);
    const test_module = createModule(b, .{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "giounix2", "glib2", "gobject2", "pango1", "gdkpixbuf2", "graphene1", "gsk4" }) |name| test_module.addImport(name, bindings.module(name));
    test_module.addAnonymousImport("style", .{ .root_source_file = b.path("resources/style.css") });
    test_module.addAnonymousImport("theme_style", .{ .root_source_file = b.path("resources/theme.css") });
    test_module.addAnonymousImport("trash_full_icon", .{ .root_source_file = b.path("resources/phyto-trash-full-symbolic.svg") });
    test_module.addImport("appearance_client", appearance);
    const test_options = b.addOptions();
    test_options.addOption(bool, "test_hooks", true);
    test_module.addOptions("build_options", test_options);
    test_module.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    test_module.addImport("logging", logging);
    test_module.addImport("diagnostics", diagnostics);
    test_module.addImport("previews", previewModule(b, bindings, target, optimize, b.path("../../src/files/preview/root.zig"), test_module.import_table.get("build_options").?, diagnostics));
    test_module.addImport("file_chooser", chooserModule(b, b.path("../../src/files/chooser.zig"), test_module, bindings, test_module.import_table.get("previews").?, git_variant));
    const test_exe = b.addExecutable(.{ .name = "phyto-test", .root_module = test_module });
    const integration = b.addSystemCommand(&.{ "python3", "tests/native.py", "--binary" });
    integration.addArtifactArg(test_exe);
    integration.addPassthruArgs();
    const menus = b.addSystemCommand(&.{ "python3", "tests/context_native.py", "--binary" });
    menus.addArtifactArg(test_exe);
    menus.addPassthruArgs();
    b.step("test-context-menus", "Exercise native context menus and batch operations").dependOn(&menus.step);
    const trash = b.addSystemCommand(&.{ "python3", "tests/trash_native.py", "--binary" });
    trash.addArtifactArg(test_exe);
    trash.addPassthruArgs();
    b.step("test-trash", "Exercise the Empty Trash toolbar button in an isolated session").dependOn(&trash.step);
    const properties = b.addSystemCommand(&.{ "python3", "tests/properties_native.py", "--binary" });
    properties.addArtifactArg(test_exe);
    properties.addPassthruArgs();
    b.step("test-properties", "Exercise the Properties dialog and permission editing in an isolated session").dependOn(&properties.step);
    b.step("integration", "Exercise native GTK in a private Aqueous session and capture evidence").dependOn(&integration.step);
    const themes = b.addSystemCommand(&.{ "python3", "tests/themes.py", "--binary" });
    themes.addArtifactArg(test_exe);
    themes.addPassthruArgs();
    b.step("integration-themes", "Verify live committed Pearl appearance in a private session").dependOn(&themes.step);
    const networks = b.addSystemCommand(&.{ "python3", "tests/network_native.py", "--binary" });
    networks.addArtifactArg(test_exe);
    networks.addPassthruArgs();
    b.step("test-network", "Test saved connections and real GVfs mounts in an isolated session").dependOn(&networks.step);
    const providers = b.addSystemCommand(&.{ "python3", "tests/providers_helper.py", "--faults", "--binary" });
    providers.addArtifactArg(test_exe);
    b.step("test-preview-providers", "Test PDF/video rendering and sandbox lifecycle without a display").dependOn(&providers.step);
    const previews = b.addSystemCommand(&.{ "python3", "tests/previews_native.py", "--binary" });
    previews.addArtifactArg(test_exe);
    previews.addPassthruArgs();
    b.step("test-previews", "Test bounded decoding, cache and native file previews").dependOn(&previews.step);
}

fn previewModule(b: *std.Build, bindings: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, root: std.Build.LazyPath, options: *std.Build.Module, diagnostics: *std.Build.Module) *std.Build.Module {
    const m = createModule(b, .{ .root_source_file = root, .target = target, .optimize = optimize, .link_libc = true });
    for ([_][]const u8{ "gdk4", "gio2", "glib2", "gobject2", "gdkpixbuf2" }) |name| m.addImport(name, bindings.module(name));
    m.addImport("build_options", options);
    m.addImport("diagnostics", diagnostics);
    m.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    return m;
}

fn chooserModule(b: *std.Build, root: std.Build.LazyPath, host: *std.Build.Module, bindings: *std.Build.Dependency, previews: *std.Build.Module, git_variant: bool) *std.Build.Module {
    const m = createModule(b, .{ .root_source_file = root, .target = host.resolved_target, .optimize = host.optimize, .link_libc = true });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2" }) |name| m.addImport(name, bindings.module(name));
    m.addImport("previews", previews);
    const options = b.addOptions();
    options.addOption([:0]const u8, "helper_path", if (git_variant) "/usr/lib/pearl-git/pearl-preview-helper" else "/usr/lib/pearl/pearl-preview-helper");
    m.addOptions("chooser_options", options);
    m.linkSystemLibrary("gtk4", .{ .use_pkg_config = .yes });
    return m;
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
    m.addImport("i18n", runtime);
    m.addImport("libpearl", libpearl_module);
    m.addImport("pearl-themes", pearl_themes_module);
    return m;
}
