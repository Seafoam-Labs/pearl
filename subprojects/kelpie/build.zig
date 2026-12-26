const std = @import("std");
const builtin = @import("builtin");

const default_api_url = "https://yr19kot2yd.execute-api.us-east-1.amazonaws.com";
const default_ws_url = "wss://75n0bdsj96.execute-api.us-east-1.amazonaws.com/prod";
const default_app_version = "0.1.0";

pub fn build(b: *std.Build) void {
    if (!std.mem.eql(u8, builtin.zig_version_string, "0.17.1"))
        @panic("kelpie requires Zig 0.17.1; see .zigversion");

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const system_core = b.option(bool, "system-core", "Link the installed libpearl-1 core instead of building it in-tree") orelse false;
    const test_hooks = b.option(bool, "test-hooks", "Enable test-only daemon overrides (--machine-id-file, clock injection)") orelse false;
    const api_url = b.option([]const u8, "api-url", "Build-time support HTTP API base URL") orelse default_api_url;
    const ws_url = b.option([]const u8, "ws-url", "Build-time support WebSocket URL") orelse default_ws_url;
    const app_version = b.option([]const u8, "app-version", "Version reported by support binaries and device registration") orelse default_app_version;
    const i18n_prefix = b.option([]const u8, "i18n-prefix", "Installed locale catalog prefix") orelse "/usr";

    if (api_url.len == 0 or !(std.mem.startsWith(u8, api_url, "https://") or std.mem.startsWith(u8, api_url, "http://")))
        @panic("-Dapi-url must be an http(s) URL");
    if (ws_url.len == 0 or !(std.mem.startsWith(u8, ws_url, "wss://") or std.mem.startsWith(u8, ws_url, "ws://")))
        @panic("-Dws-url must be a ws(s) URL");
    if (app_version.len == 0 or app_version.len > 64)
        @panic("-Dapp-version must be 1..64 bytes");
    if (i18n_prefix.len == 0 or i18n_prefix[0] != '/')
        @panic("-Di18n-prefix must be an absolute path");

    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const translate_c = b.dependency("translate_c", .{});
    const libpearl = b.dependency("libpearl", .{
        .target = target,
        .optimize = optimize,
        .@"system-core" = system_core,
        .@"test-hooks" = false,
    });
    const libpearl_i18n = b.dependency("libpearl_i18n", .{ .target = target, .optimize = optimize });

    const options = b.addOptions();
    options.addOption([]const u8, "api_url", api_url);
    options.addOption([]const u8, "ws_url", ws_url);
    options.addOption([]const u8, "app_version", app_version);
    options.addOption(bool, "test_hooks", test_hooks);
    options.addOption(bool, "system_core", system_core);
    options.addOption([]const u8, "i18n_prefix", i18n_prefix);
    const build_options_mod = options.createModule();

    const Translator = @import("translate_c").Translator;
    const curl_c = Translator.init(translate_c, .{
        .name = "kelpie_curl",
        .c_source_file = b.path("bindings/c/curl.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{.{ .name = "libcurl" }},
    });
    const sqlite_c = Translator.init(translate_c, .{
        .name = "kelpie_sqlite",
        .c_source_file = b.path("bindings/c/sqlite.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{.{ .name = "sqlite3" }},
    });

    // Pure shared wire model: no GLib/GTK/daemon dependencies.
    const wire = b.createModule(.{
        .root_source_file = b.path("src/support/wire.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Pure signing/crypto helpers: no GLib/GTK/C dependencies.
    const signing = b.createModule(.{
        .root_source_file = b.path("src/support/signing.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Pure state path layout and filesystem helpers.
    const support_paths = b.createModule(.{
        .root_source_file = b.path("src/support/paths.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Pure redacting structured logger.
    const support_log = b.createModule(.{
        .root_source_file = b.path("src/support/log.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Pure identity persistence: seed/identity files and machine-id handling.
    const identity = b.createModule(.{
        .root_source_file = b.path("src/support/identity.zig"),
        .target = target,
        .optimize = optimize,
    });
    identity.addImport("signing", signing);
    identity.addImport("paths", support_paths);

    // Pure config parsing and precedence (build defaults, QA file, CLI).
    const config = b.createModule(.{
        .root_source_file = b.path("src/support/config.zig"),
        .target = target,
        .optimize = optimize,
    });
    config.addImport("paths", support_paths);
    config.addImport("log", support_log);
    config.addImport("build_options", build_options_mod);

    // Pure outbox state helpers: no GLib/GTK/C/SQLite dependencies.
    const support_outbox = b.createModule(.{
        .root_source_file = b.path("src/support/outbox.zig"),
        .target = target,
        .optimize = optimize,
    });

    // SQLite persistence for chats, messages and the outbox.
    const support_store = b.createModule(.{
        .root_source_file = b.path("src/support/store.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    support_store.addImport("kelpie_sqlite", sqlite_c.mod);
    support_store.addImport("wire", wire);
    support_store.addImport("outbox", support_outbox);
    support_store.addImport("paths", support_paths);
    support_store.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });

    // Signed HTTP API client and worker thread (daemon-only).
    const support_api = b.createModule(.{
        .root_source_file = b.path("src/support/api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    support_api.addImport("glib2", bindings.module("glib2"));
    support_api.addImport("kelpie_curl", curl_c.mod);
    support_api.addImport("wire", wire);
    support_api.addImport("signing", signing);
    support_api.linkSystemLibrary("libcurl", .{ .use_pkg_config = .yes });
    support_api.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .yes });

    // WebSocket push client and its libcurl/GLib worker thread (daemon-only).
    const support_ws = b.createModule(.{
        .root_source_file = b.path("src/support/ws.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    support_ws.addImport("glib2", bindings.module("glib2"));
    support_ws.addImport("kelpie_curl", curl_c.mod);
    support_ws.addImport("wire", wire);
    support_ws.addImport("signing", signing);
    support_ws.linkSystemLibrary("libcurl", .{ .use_pkg_config = .yes });
    support_ws.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .yes });

    // Connection state machine, catch-up paging and outbox flushing.
    const support_controller = b.createModule(.{
        .root_source_file = b.path("src/support/controller.zig"),
        .target = target,
        .optimize = optimize,
    });
    support_controller.addImport("api", support_api);
    support_controller.addImport("wire", wire);
    support_controller.addImport("outbox", support_outbox);
    support_controller.addImport("store", support_store);
    support_controller.addImport("signing", signing);
    support_controller.addImport("identity", identity);
    support_controller.addImport("ws", support_ws);
    support_controller.addImport("log", support_log);

    // System-bus service exporting org.devario.Kelpie1 (daemon-only).
    const support_dbus = b.createModule(.{
        .root_source_file = b.path("src/support/dbus.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gio2", "glib2", "gobject2" }) |name|
        support_dbus.addImport(name, bindings.module(name));
    support_dbus.addImport("wire", wire);
    support_dbus.addImport("controller", support_controller);
    support_dbus.addImport("store", support_store);
    support_dbus.addImport("identity", identity);
    for ([_][]const u8{ "gio-2.0", "glib-2.0" }) |lib|
        support_dbus.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    // GIO system-bus client shared by the app and CLI (never GTK/libpearl).
    const dbus_client = b.createModule(.{
        .root_source_file = b.path("src/support/dbus_client.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gio2", "glib2", "gobject2" }) |name|
        dbus_client.addImport(name, bindings.module(name));
    dbus_client.addImport("wire", wire);
    dbus_client.addImport("build_options", build_options_mod);

    // Daemon: GLib/GIO + libcurl + SQLite; no GTK or libpearl.
    const daemon = b.createModule(.{
        .root_source_file = b.path("src/supportd_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gio2", "glib2", "gobject2", "glibunix2" }) |name|
        daemon.addImport(name, bindings.module(name));
    daemon.addImport("kelpie_curl", curl_c.mod);
    daemon.addImport("kelpie_sqlite", sqlite_c.mod);
    daemon.addImport("wire", wire);
    daemon.addImport("signing", signing);
    daemon.addImport("paths", support_paths);
    daemon.addImport("log", support_log);
    daemon.addImport("identity", identity);
    daemon.addImport("config", config);
    daemon.addImport("outbox", support_outbox);
    daemon.addImport("store", support_store);
    daemon.addImport("api", support_api);
    daemon.addImport("ws", support_ws);
    daemon.addImport("controller", support_controller);
    daemon.addImport("dbus", support_dbus);
    daemon.addImport("build_options", build_options_mod);
    for ([_][]const u8{ "gio-2.0", "glib-2.0", "libcurl", "sqlite3" }) |lib|
        daemon.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    // App: GTK4 + libpearl facade + libcurl; never daemon-only storage/crypto.
    const app = b.createModule(.{
        .root_source_file = b.path("src/app_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gtk4", "gdk4", "gio2", "glib2", "gobject2" }) |name|
        app.addImport(name, bindings.module(name));
    app.addImport("libpearl", libpearl.module("libpearl"));
    app.addImport("libpearl-i18n", libpearl_i18n.module("libpearl-i18n"));
    app.addImport("kelpie_curl", curl_c.mod);
    app.addImport("wire", wire);
    app.addImport("dbus_client", dbus_client);
    app.addImport("build_options", build_options_mod);
    for ([_][]const u8{ "gtk4", "libcurl" }) |lib|
        app.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    // Presigned S3 transfer worker (GTK-free; app and integration driver).
    const s3_upload = b.createModule(.{
        .root_source_file = b.path("src/app/s3_upload.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    s3_upload.addImport("glib2", bindings.module("glib2"));
    s3_upload.addImport("kelpie_curl", curl_c.mod);
    s3_upload.addImport("wire", wire);
    s3_upload.linkSystemLibrary("libcurl", .{ .use_pkg_config = .yes });
    s3_upload.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .yes });

    // Session-bus desktop notifications for the app (GIO/GLib only).
    const app_notifications = b.createModule(.{
        .root_source_file = b.path("src/app/notifications.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gio2", "glib2", "gobject2" }) |name|
        app_notifications.addImport(name, bindings.module(name));
    for ([_][]const u8{ "gio-2.0", "glib-2.0" }) |lib|
        app_notifications.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    // CLI: GIO/GLib + shared wire/D-Bus client; no GTK, libpearl or libcurl.
    const ctl = b.createModule(.{
        .root_source_file = b.path("src/ctl_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gio2", "glib2", "gobject2" }) |name|
        ctl.addImport(name, bindings.module(name));
    ctl.addImport("wire", wire);
    ctl.addImport("dbus_client", dbus_client);
    ctl.addImport("build_options", build_options_mod);
    for ([_][]const u8{ "gio-2.0", "glib-2.0" }) |lib|
        ctl.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    enforceBoundaries(daemon, app, ctl, wire, dbus_client, signing, support_paths, support_log, identity, config, support_outbox, support_store, support_api, support_ws, support_controller, support_dbus);
    forbidImports(app_notifications, &.{ "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "api" }, "app notifications");
    requireImports(app_notifications, &.{ "gio2", "glib2", "gobject2" }, "app notifications");

    const daemon_exe = b.addExecutable(.{ .name = "kelpied", .root_module = daemon });
    b.installArtifact(daemon_exe);
    const app_exe = b.addExecutable(.{ .name = "kelpie", .root_module = app });
    b.installArtifact(app_exe);
    const ctl_exe = b.addExecutable(.{ .name = "kelpictl", .root_module = ctl });
    b.installArtifact(ctl_exe);

    // Desktop surface, system integration and reference configuration.
    for ([_]struct { source: []const u8, dest: []const u8 }{
        .{ .source = "resources/org.devario.Kelpie.desktop", .dest = "share/applications/org.devario.Kelpie.desktop" },
        .{ .source = "resources/org.devario.Kelpie.metainfo.xml", .dest = "share/metainfo/org.devario.Kelpie.metainfo.xml" },
        .{ .source = "resources/org.devario.Kelpie.svg", .dest = "share/icons/hicolor/scalable/apps/org.devario.Kelpie.svg" },
        .{ .source = "packaging/systemd/kelpied.service", .dest = "lib/systemd/system/kelpied.service" },
        .{ .source = "packaging/sysusers/kelpie.conf", .dest = "lib/sysusers.d/kelpie.conf" },
        .{ .source = "packaging/tmpfiles/kelpie.conf", .dest = "lib/tmpfiles.d/kelpie.conf" },
        .{ .source = "packaging/dbus-1/system.d/org.devario.Kelpie1.conf", .dest = "share/dbus-1/system.d/org.devario.Kelpie1.conf" },
        .{ .source = "packaging/dbus-1/system-services/org.devario.Kelpie1.service", .dest = "share/dbus-1/system-services/org.devario.Kelpie1.service" },
        .{ .source = "packaging/kelpie.conf.example", .dest = "share/doc/kelpie/kelpie.conf.example" },
    }) |asset| {
        const install = b.addInstallFile(b.path(asset.source), asset.dest);
        b.getInstallStep().dependOn(&install.step);
    }

    for ([_]struct { name: []const u8, description: []const u8, exe: *std.Build.Step.Compile }{
        .{ .name = "run-daemon", .description = "Run kelpied", .exe = daemon_exe },
        .{ .name = "run-app", .description = "Run kelpie", .exe = app_exe },
    }) |entry| {
        const run = b.addRunArtifact(entry.exe);
        run.addPassthruArgs();
        b.step(entry.name, entry.description).dependOn(&run.step);
    }

    // Shared/daemon unit tests: pure plus GIO/C-lib links, never GTK/libpearl.
    const support_test_module = b.createModule(.{
        .root_source_file = b.path("src/support_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "gio2", "glib2", "gobject2" }) |name|
        support_test_module.addImport(name, bindings.module(name));
    support_test_module.addImport("kelpie_curl", curl_c.mod);
    support_test_module.addImport("kelpie_sqlite", sqlite_c.mod);
    support_test_module.addImport("wire", wire);
    support_test_module.addImport("dbus_client", dbus_client);
    support_test_module.addImport("build_options", build_options_mod);
    for ([_][]const u8{ "gio-2.0", "glib-2.0", "libcurl", "sqlite3" }) |lib|
        support_test_module.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });

    // GTK-free view-model tests: no GTK/libpearl/daemon-only bindings.
    const view_model_test_module = b.createModule(.{
        .root_source_file = b.path("src/app_viewmodel_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    view_model_test_module.addImport("wire", wire);
    view_model_test_module.addImport("build_options", build_options_mod);
    forbidImports(view_model_test_module, &.{ "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "gio2" }, "view-model tests");
    requireImports(view_model_test_module, &.{ "wire", "build_options" }, "view-model tests");

    const support_tests = b.addTest(.{ .root_module = support_test_module });
    const wire_tests = b.addTest(.{ .root_module = wire });
    const api_tests = b.addTest(.{ .root_module = support_api });
    const signing_tests = b.addTest(.{ .root_module = signing });
    const paths_tests = b.addTest(.{ .root_module = support_paths });
    const log_tests = b.addTest(.{ .root_module = support_log });
    const identity_tests = b.addTest(.{ .root_module = identity });
    const config_tests = b.addTest(.{ .root_module = config });
    const outbox_tests = b.addTest(.{ .root_module = support_outbox });
    const store_tests = b.addTest(.{ .root_module = support_store });
    const ws_tests = b.addTest(.{ .root_module = support_ws });
    const controller_tests = b.addTest(.{ .root_module = support_controller });
    const dbus_tests = b.addTest(.{ .root_module = support_dbus });
    const view_model_tests = b.addTest(.{ .root_module = view_model_test_module });
    const s3_upload_tests = b.addTest(.{ .root_module = s3_upload });
    const notifications_tests = b.addTest(.{ .root_module = app_notifications });

    // App-local prefs/i18n tests: pure std + libpearl-i18n, no GTK/GIO.
    const app_aux_test_module = b.createModule(.{
        .root_source_file = b.path("src/app_aux_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    app_aux_test_module.addImport("libpearl-i18n", libpearl_i18n.module("libpearl-i18n"));
    app_aux_test_module.addImport("glib2", bindings.module("glib2"));
    app_aux_test_module.addImport("wire", wire);
    app_aux_test_module.addImport("build_options", build_options_mod);
    forbidImports(app_aux_test_module, &.{ "gtk4", "gdk4", "libpearl", "kelpie_curl", "kelpie_sqlite", "gio2" }, "app auxiliary tests");
    requireImports(app_aux_test_module, &.{ "libpearl-i18n", "build_options" }, "app auxiliary tests");
    const app_aux_tests = b.addTest(.{ .root_module = app_aux_test_module });

    const test_step = b.step("test", "Run daemon/shared unit tests and GTK-free view-model tests");
    test_step.dependOn(&b.addRunArtifact(support_tests).step);
    test_step.dependOn(&b.addRunArtifact(wire_tests).step);
    test_step.dependOn(&b.addRunArtifact(api_tests).step);
    test_step.dependOn(&b.addRunArtifact(signing_tests).step);
    test_step.dependOn(&b.addRunArtifact(paths_tests).step);
    test_step.dependOn(&b.addRunArtifact(log_tests).step);
    test_step.dependOn(&b.addRunArtifact(identity_tests).step);
    test_step.dependOn(&b.addRunArtifact(config_tests).step);
    test_step.dependOn(&b.addRunArtifact(outbox_tests).step);
    test_step.dependOn(&b.addRunArtifact(store_tests).step);
    test_step.dependOn(&b.addRunArtifact(ws_tests).step);
    test_step.dependOn(&b.addRunArtifact(controller_tests).step);
    test_step.dependOn(&b.addRunArtifact(dbus_tests).step);
    test_step.dependOn(&b.addRunArtifact(view_model_tests).step);
    test_step.dependOn(&b.addRunArtifact(s3_upload_tests).step);
    test_step.dependOn(&b.addRunArtifact(app_aux_tests).step);
    test_step.dependOn(&b.addRunArtifact(notifications_tests).step);

    // Headless test driver for the offline fake-server harness (not installed).
    const api_driver_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/api_driver.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    api_driver_module.addImport("glib2", bindings.module("glib2"));
    api_driver_module.addImport("api", support_api);
    api_driver_module.addImport("wire", wire);
    api_driver_module.addImport("signing", signing);
    api_driver_module.addImport("build_options", build_options_mod);
    api_driver_module.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .yes });
    api_driver_module.linkSystemLibrary("libcurl", .{ .use_pkg_config = .yes });
    const api_driver_exe = b.addExecutable(.{ .name = "kelpie-api-driver", .root_module = api_driver_module });

    const controller_driver_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/controller_driver.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    controller_driver_module.addImport("glib2", bindings.module("glib2"));
    controller_driver_module.addImport("wire", wire);
    controller_driver_module.addImport("signing", signing);
    controller_driver_module.addImport("identity", identity);
    controller_driver_module.addImport("paths", support_paths);
    controller_driver_module.addImport("store", support_store);
    controller_driver_module.addImport("api", support_api);
    controller_driver_module.addImport("ws", support_ws);
    controller_driver_module.addImport("controller", support_controller);
    controller_driver_module.addImport("log", support_log);
    controller_driver_module.addImport("build_options", build_options_mod);
    controller_driver_module.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .yes });
    controller_driver_module.linkSystemLibrary("libcurl", .{ .use_pkg_config = .yes });
    controller_driver_module.linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes });
    const controller_driver_exe = b.addExecutable(.{ .name = "kelpie-controller-driver", .root_module = controller_driver_module });

    const s3_driver_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/s3_driver.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    s3_driver_module.addImport("glib2", bindings.module("glib2"));
    s3_driver_module.addImport("s3_upload", s3_upload);
    s3_driver_module.linkSystemLibrary("glib-2.0", .{ .use_pkg_config = .yes });
    s3_driver_module.linkSystemLibrary("libcurl", .{ .use_pkg_config = .yes });
    const s3_driver_exe = b.addExecutable(.{ .name = "kelpie-s3-driver", .root_module = s3_driver_module });

    const notification_driver_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/notification_driver.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    notification_driver_module.addImport("glib2", bindings.module("glib2"));
    notification_driver_module.addImport("notifications", app_notifications);
    for ([_][]const u8{ "gio-2.0", "glib-2.0" }) |lib|
        notification_driver_module.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });
    const notification_driver_exe = b.addExecutable(.{ .name = "kelpie-notification-driver", .root_module = notification_driver_module });

    const activation_driver_module = b.createModule(.{
        .root_source_file = b.path("tests/integration/activation_driver.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    activation_driver_module.addImport("glib2", bindings.module("glib2"));
    activation_driver_module.addImport("dbus_client", dbus_client);
    for ([_][]const u8{ "gio-2.0", "glib-2.0" }) |lib|
        activation_driver_module.linkSystemLibrary(lib, .{ .use_pkg_config = .yes });
    const activation_driver_exe = b.addExecutable(.{ .name = "kelpie-activation-driver", .root_module = activation_driver_module });

    const integration = b.addSystemCommand(&.{ "python3", "tests/integration/run.py" });
    integration.setCwd(b.path("."));
    integration.addArtifactArg(api_driver_exe);
    integration.addArtifactArg(controller_driver_exe);
    integration.addArtifactArg(daemon_exe);
    integration.addArtifactArg(ctl_exe);
    integration.addArtifactArg(s3_driver_exe);
    integration.addArtifactArg(notification_driver_exe);
    integration.addArtifactArg(activation_driver_exe);
    b.step("test-integration", "Run the opt-in Python fake-server/private-bus harness").dependOn(&integration.step);

    const e2e = b.addSystemCommand(&.{ "python3", "tests/e2e/run.py" });
    e2e.setCwd(b.path("."));
    e2e.addArtifactArg(daemon_exe);
    e2e.addArtifactArg(ctl_exe);
    e2e.addArtifactArg(s3_driver_exe);
    b.step("test-e2e", "Run the opt-in dev-stack end-to-end harness (requires KELPIE_DEV_E2E=1)").dependOn(&e2e.step);

    const staging = b.addSystemCommand(&.{ "python3", "tests/packaging/run.py" });
    staging.setCwd(b.path("."));
    b.step("test-package", "Stage-install and validate packaging manifests (opt-in, offline)").dependOn(&staging.step);
}

fn enforceBoundaries(
    daemon: *std.Build.Module,
    app: *std.Build.Module,
    ctl: *std.Build.Module,
    wire: *std.Build.Module,
    dbus_client: *std.Build.Module,
    signing: *std.Build.Module,
    support_paths: *std.Build.Module,
    support_log: *std.Build.Module,
    identity: *std.Build.Module,
    config: *std.Build.Module,
    support_outbox: *std.Build.Module,
    support_store: *std.Build.Module,
    support_api: *std.Build.Module,
    support_ws: *std.Build.Module,
    support_controller: *std.Build.Module,
    support_dbus: *std.Build.Module,
) void {
    forbidImports(daemon, &.{ "gtk4", "gdk4", "libpearl", "libpearl-i18n", "dbus_client" }, "kelpied");
    requireImports(daemon, &.{ "gio2", "glib2", "kelpie_curl", "kelpie_sqlite", "wire", "signing", "paths", "log", "identity", "config", "outbox", "store", "api", "ws", "controller", "dbus" }, "kelpied");

    forbidImports(app, &.{ "kelpie_sqlite", "signing", "api" }, "kelpie");
    requireImports(app, &.{ "gtk4", "libpearl", "libpearl-i18n", "kelpie_curl", "wire", "dbus_client" }, "kelpie");

    forbidImports(ctl, &.{ "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "api" }, "kelpictl");
    requireImports(ctl, &.{ "gio2", "glib2", "wire", "dbus_client" }, "kelpictl");

    forbidImports(wire, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "api" }, "shared wire module");
    forbidImports(dbus_client, &.{ "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing" }, "shared D-Bus client");
    requireImports(dbus_client, &.{ "gio2", "glib2", "gobject2", "wire" }, "shared D-Bus client");

    forbidImports(signing, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite" }, "signing module");

    forbidImports(support_paths, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "wire" }, "paths module");
    forbidImports(support_log, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "wire" }, "log module");
    forbidImports(identity, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "wire" }, "identity module");
    requireImports(identity, &.{ "signing", "paths" }, "identity module");
    forbidImports(config, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "wire" }, "config module");
    requireImports(config, &.{ "paths", "log", "build_options" }, "config module");

    forbidImports(support_outbox, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "signing", "wire", "paths" }, "outbox module");
    forbidImports(support_store, &.{ "gio2", "glib2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "signing" }, "store module");
    requireImports(support_store, &.{ "kelpie_sqlite", "wire", "outbox", "paths" }, "store module");

    forbidImports(support_api, &.{ "gio2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_sqlite", "store", "outbox", "identity", "config", "paths" }, "api module");
    requireImports(support_api, &.{ "glib2", "kelpie_curl", "wire", "signing" }, "api module");

    forbidImports(support_ws, &.{ "gio2", "gobject2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_sqlite", "store", "outbox", "identity", "config", "paths", "api" }, "ws module");
    requireImports(support_ws, &.{ "glib2", "kelpie_curl", "wire", "signing" }, "ws module");

    forbidImports(support_controller, &.{ "gio2", "gobject2", "glib2", "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "paths", "config" }, "controller module");
    requireImports(support_controller, &.{ "api", "wire", "outbox", "store", "signing", "identity", "ws", "log" }, "controller module");

    forbidImports(support_dbus, &.{ "gtk4", "gdk4", "libpearl", "libpearl-i18n", "kelpie_curl", "kelpie_sqlite", "api", "ws" }, "dbus module");
    requireImports(support_dbus, &.{ "gio2", "glib2", "gobject2", "wire", "controller", "store", "identity" }, "dbus module");
}

fn forbidImports(module: *std.Build.Module, names: []const []const u8, owner: []const u8) void {
    for (names) |name| if (module.import_table.contains(name)) {
        std.debug.print("module boundary violation: {s} must not import '{s}'\n", .{ owner, name });
        @panic("module boundary violation");
    };
}

fn requireImports(module: *std.Build.Module, names: []const []const u8, owner: []const u8) void {
    for (names) |name| if (!module.import_table.contains(name)) {
        std.debug.print("module boundary violation: {s} must import '{s}'\n", .{ owner, name });
        @panic("module boundary violation");
    };
}
