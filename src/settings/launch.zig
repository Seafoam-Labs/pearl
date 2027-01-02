//! Fixed argv dispatch with synchronous exec failure reporting and GDK activation context.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const c = @import("pearl_libc");
const nav = @import("../desktop/settings_navigation.zig");
const distribution = @import("distribution.zig");
const a = std.heap.c_allocator;
pub fn activationInfo(program: [:0]const u8, name: [:0]const u8) !*@import("giounix2").DesktopAppInfo {
    // GDK's Wayland activation path reads desktop-entry keys. A synthetic
    // command-line AppInfo has no KeyFile in GLib and emits a critical warning.
    const key = glib.KeyFile.new();
    defer key.unref();
    key.setString("Desktop Entry", "Type", "Application");
    key.setString("Desktop Entry", "Name", name);
    const quoted = glib.shellQuote(program);
    defer glib.free(quoted);
    key.setString("Desktop Entry", "Exec", quoted);
    key.setBoolean("Desktop Entry", "StartupNotify", 1);
    return @import("giounix2").DesktopAppInfo.newFromKeyfile(key) orelse error.SettingsLaunchFailed;
}
/// Desktop ID of the session's default application for a category, resolved
/// from the XDG defaults (mimeapps.list through GIO, xdg-terminals.list for
/// terminals). Null when nothing is configured. Caller owns the result.
pub fn defaultDesktopId(alloc: std.mem.Allocator, category: @import("../services/default_apps.zig").Category) !?[]u8 {
    const policy = @import("../services/default_apps.zig");
    if (category == .terminal) {
        if (try policy.terminalDefault(alloc, try configHome(alloc))) |id| return id;
        return terminalFallback(alloc);
    }
    const spec = for (policy.specs) |s| {
        if (s.category == category) break s;
    } else unreachable;
    const info = gio.AppInfo.getDefaultForType(spec.mimes[0], 0) orelse return null;
    defer info.as(gobject.Object).unref();
    const raw = info.getId() orelse return null;
    return try alloc.dupe(u8, std.mem.span(raw));
}

/// First installed terminal emulator, for sessions where a terminal is
/// registered but never set up as the default. Caller owns the result.
pub fn terminalFallback(alloc: std.mem.Allocator) !?[]u8 {
    const policy = @import("../services/default_apps.zig");
    const get: *const fn () callconv(.c) ?*glib.List = @ptrCast(&gio.AppInfo.getAll);
    const list = get();
    defer if (list) |head| {
        var it: ?*glib.List = head;
        while (it) |node| : (it = node.f_next) {
            const info: *gio.AppInfo = @ptrCast(@alignCast(node.f_data.?));
            info.as(gobject.Object).unref();
        }
        head.free();
    };
    var it = list;
    while (it) |node| : (it = node.f_next) {
        const info: *gio.AppInfo = @ptrCast(@alignCast(node.f_data.?));
        const desktop = gobject.ext.cast(@import("giounix2").DesktopAppInfo, info) orelse continue;
        const raw = desktop.getCategories() orelse continue;
        if (!policy.hasCategory(std.mem.span(raw), "TerminalEmulator")) continue;
        const id = info.getId() orelse continue;
        return try alloc.dupe(u8, std.mem.span(id));
    }
    return null;
}

pub fn configHome(alloc: std.mem.Allocator) ![]const u8 {
    if (glib.getenv("XDG_CONFIG_HOME")) |raw| {
        const value = std.mem.span(raw);
        if (value.len > 0) return value;
    }
    const home = glib.getenv("HOME") orelse return error.NoConfigHome;
    return std.fs.path.join(alloc, &.{ std.mem.span(home), ".config" });
}

pub fn path() ![:0]u8 {
    var buffer: [4096]u8 = undefined;
    const result = try distribution.sibling(a, try distribution.executable(&buffer));
    errdefer a.free(result);
    if (std.c.access(result, std.c.X_OK) != 0) return error.SettingsNotInstalled;
    return result;
}
pub fn available() bool {
    const result = path() catch return false;
    a.free(result);
    return true;
}
pub fn orcaAvailable() ?bool {
    const program = orcaProgram() catch |err| {
        if (err == error.OrcaUnavailable) return false;
        return null;
    };
    a.free(program);
    return true;
}

fn orcaProgram() ![:0]u8 {
    const found = glib.findProgramInPath("orca") orelse return error.OrcaUnavailable;
    defer glib.free(found);
    if (std.c.access(found, std.c.X_OK) != 0 or glib.fileTest(found, .{ .is_regular = true }) == 0) return error.OrcaUnavailable;
    return a.dupeSentinel(u8, std.mem.span(found), 0);
}

pub fn openOrcaPreferences(context: *gio.AppLaunchContext) !void {
    if (@import("build_options").test_hooks) return error.Unsupported;
    context.setenv("PEARL_SESSION_LANGUAGES", @import("i18n").sessionLanguages());
    const program = try orcaProgram();
    defer a.free(program);
    const argv = [_:null]?[*:0]const u8{ program, "--setup" };
    launchFixed(context, program, "Orca Preferences", &argv, null) catch |err| {
        if (err == error.SettingsLaunchFailed) return error.OrcaLaunchFailed;
        return err;
    };
}

pub fn open(target: nav.Target, context: *gio.AppLaunchContext, activation: ?[]const u8) !void {
    context.setenv("PEARL_SESSION_LANGUAGES", @import("i18n").sessionLanguages());
    try target.validate();
    const program = try path();
    defer a.free(program);
    const section = if (target.section) |value| try a.dupeSentinel(u8, value, 0) else null;
    defer if (section) |value| a.free(value);
    const argv = [_:null]?[*:0]const u8{ program, "--page", target.page.id(), if (section != null) "--section" else null, if (section) |value| value.ptr else null };
    try launchFixed(context, program, "Pearl Settings", &argv, activation);
}

fn launchFixed(context: *gio.AppLaunchContext, program: [:0]const u8, name: [:0]const u8, argv: anytype, activation: ?[]const u8) !void {
    // AppInfo is used only to obtain native activation context, never to spawn.
    const info = try activationInfo(program, name);
    defer info.unref();
    const generated = if (activation == null) context.getStartupNotifyId(info.as(gio.AppInfo), null) else null;
    defer if (generated) |token| glib.free(token);
    const token = activation orelse if (generated) |value| std.mem.span(value) else null;
    const startup: ?[:0]u8 = if (token) |value| blk: {
        if (value.len == 0 or value.len > 4096 or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidActivation;
        break :blk try a.dupeSentinel(u8, value, 0);
    } else null;
    defer if (startup) |value| a.free(value);
    if (startup) |value| {
        context.setenv("XDG_ACTIVATION_TOKEN", value);
        context.setenv("DESKTOP_STARTUP_ID", value);
    }
    errdefer if (startup) |value| context.launchFailed(value);
    const environment = context.getEnvironment();
    defer glib.strfreev(@ptrCast(environment));
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SettingsLaunchFailed;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    // Shell service connections must never leak into the independent frontend.
    if (c.posix_spawn_file_actions_addclosefrom_np(&actions, 3) != 0) return error.SettingsLaunchFailed;
    var pid: c.pid_t = 0;
    if (c.posix_spawn(&pid, program, &actions, null, @ptrCast(@constCast(argv)), @ptrCast(environment)) != 0) return error.SettingsLaunchFailed;
    _ = glib.childWatchAdd(pid, reaped, null);
}
fn reaped(pid: glib.Pid, _: c_int, _: ?*anyopaque) callconv(.c) void {
    glib.spawnClosePid(pid);
}
