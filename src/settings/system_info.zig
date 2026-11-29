//! Local identity and hardware facts for the About page. Text parsers are pure
//! so tests feed fixture documents; the graphics probe is best-effort only.
const std = @import("std");

pub const Identity = struct {
    name: []const u8 = "",
    pretty_name: []const u8 = "",
    variant: []const u8 = "",
    version: []const u8 = "",
    build_id: []const u8 = "",
    id: []const u8 = "",
    logo: []const u8 = "",
};

/// os-release style `KEY=value` lookup with optional quoting.
pub fn field(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), key)) continue;
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
        return value;
    }
    return null;
}

pub fn identity(text: []const u8) Identity {
    return .{
        .name = field(text, "NAME") orelse "",
        .pretty_name = field(text, "PRETTY_NAME") orelse field(text, "NAME") orelse "",
        .variant = field(text, "VARIANT") orelse "",
        .version = field(text, "IMAGE_VERSION") orelse field(text, "VERSION_ID") orelse "",
        .build_id = field(text, "BUILD_ID") orelse "",
        .id = field(text, "ID") orelse "",
        .logo = field(text, "LOGO") orelse "",
    };
}

pub fn read(a: std.mem.Allocator, path: [:0]const u8) ![]const u8 {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return error.Unavailable;
    defer _ = std.c.close(fd);
    // procfs seq_file hands out short reads; one call truncates cpuinfo.
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(a);
    var chunk: [8192]u8 = undefined;
    while (list.items.len < 256 * 1024) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) return error.Unavailable;
        if (n == 0) break;
        try list.appendSlice(a, chunk[0..@intCast(n)]);
    }
    if (list.items.len == 0) return error.Unavailable;
    return list.toOwnedSlice(a);
}

pub fn release(a: std.mem.Allocator) ![]const u8 {
    return read(a, "/etc/os-release") catch read(a, "/usr/lib/os-release");
}

pub fn cpuModel(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "model name", "Hardware", "Processor", "cpu model" }) |key| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), key)) return std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        }
    }
    return null;
}

pub fn logicalCpus(text: []const u8) u32 {
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), "processor")) count += 1;
    }
    return count;
}

pub fn memTotalKiB(text: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "MemTotal:")) continue;
        const rest = std.mem.trim(u8, line["MemTotal:".len..], " \t");
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
    }
    return null;
}

/// `/proc/driver/nvidia/version` carries the module version as the first
/// version-shaped token; proprietary and open banners place it differently.
pub fn nvidiaVersion(text: []const u8) ?[]const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    var tokens = std.mem.tokenizeAny(u8, text[0..end], " \t");
    while (tokens.next()) |token| {
        if (!std.ascii.isDigit(token[0])) continue;
        if (std.mem.indexOfScalar(u8, token, '.') == null) continue;
        for (token) |ch| {
            if (!std.ascii.isDigit(ch) and ch != '.') break;
        } else return token;
    }
    return null;
}

/// GL_VERSION embeds the userspace driver version, e.g. "… Mesa 25.0.7-2".
pub fn mesaVersion(text: []const u8) ?[]const u8 {
    const marker = "Mesa ";
    const start = (std.mem.indexOf(u8, text, marker) orelse return null) + marker.len;
    const rest = text[start..];
    const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    return if (end == 0) null else rest[0..end];
}

pub const Graphics = struct { renderer: []const u8, version: []const u8 };

pub fn cardDriver(a: std.mem.Allocator, card: usize) ?[]const u8 {
    const path = std.fmt.allocPrintSentinel(a, "/sys/class/drm/card{d}/device/uevent", .{card}, 0) catch return null;
    return field(read(a, path) catch return null, "DRIVER");
}

/// The firmware boot GPU drives the session; hybrid machines otherwise report
/// whichever integrated card happens to be card0.
pub fn primaryCard(a: std.mem.Allocator) ?usize {
    var fallback: ?usize = null;
    for (0..16) |card| {
        if (cardDriver(a, card) == null) continue;
        if (fallback == null) fallback = card;
        const path = std.fmt.allocPrintSentinel(a, "/sys/class/drm/card{d}/device/boot_vga", .{card}, 0) catch continue;
        const boot = std.mem.trim(u8, read(a, path) catch continue, " \t\r\n");
        if (std.mem.eql(u8, boot, "1")) return card;
    }
    return fallback;
}

/// NVIDIA publishes the marketing model per GPU in procfs; other vendors only
/// leave the driver name, so callers fall back accordingly.
pub fn gpuModel(a: std.mem.Allocator, card: usize) ?[]const u8 {
    const uevent_path = std.fmt.allocPrintSentinel(a, "/sys/class/drm/card{d}/device/uevent", .{card}, 0) catch return null;
    const slot = field(read(a, uevent_path) catch return null, "PCI_SLOT_NAME") orelse return null;
    const path = std.fmt.allocPrintSentinel(a, "/proc/driver/nvidia/gpus/{s}/information", .{slot}, 0) catch return null;
    const text = read(a, path) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), "Model")) return std.mem.trim(u8, line[colon + 1 ..], " \t\r");
    }
    return null;
}

fn renderNode(a: std.mem.Allocator, card: usize) ?[:0]const u8 {
    for (0..16) |index| {
        const path = std.fmt.allocPrintSentinel(a, "/sys/class/drm/card{d}/device/drm/renderD{d}", .{ card, 128 + index }, 0) catch continue;
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (fd < 0) continue;
        _ = std.c.close(fd);
        return std.fmt.allocPrintSentinel(a, "/dev/dri/renderD{d}", .{128 + index}, 0) catch continue;
    }
    return null;
}

/// Surfaceless EGL context on the session GPU, the same route fastfetch uses.
/// Any missing library, extension or context yields null, never a guess.
pub fn probeGraphics(a: std.mem.Allocator) ?Graphics {
    const lib = std.c.dlopen("libEGL.so.1", .{ .LAZY = true }) orelse return null;
    defer _ = std.c.dlclose(lib);
    const getPlatformDisplay: *const fn (c_uint, ?*anyopaque, ?[*]const c_int) callconv(.c) ?*anyopaque = @ptrCast(std.c.dlsym(lib, "eglGetPlatformDisplayEXT") orelse return null);
    const initialize: *const fn (?*anyopaque, ?*c_int, ?*c_int) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglInitialize") orelse return null);
    const bindAPI: *const fn (c_uint) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglBindAPI") orelse return null);
    const chooseConfig: *const fn (?*anyopaque, [*]const c_int, [*]?*anyopaque, c_int, *c_int) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglChooseConfig") orelse return null);
    const createContext: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?[*]const c_int) callconv(.c) ?*anyopaque = @ptrCast(std.c.dlsym(lib, "eglCreateContext") orelse return null);
    const makeCurrent: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglMakeCurrent") orelse return null);
    const destroyContext: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglDestroyContext") orelse return null);
    const terminate: *const fn (?*anyopaque) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglTerminate") orelse return null);
    const getProcAddress: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque = @ptrCast(std.c.dlsym(lib, "eglGetProcAddress") orelse return null);
    const queryDevices: *const fn (c_int, [*]?*anyopaque, *c_int) callconv(.c) c_uint = @ptrCast(std.c.dlsym(lib, "eglQueryDevicesEXT") orelse return null);
    const queryDeviceString: *const fn (?*anyopaque, c_int) callconv(.c) ?[*:0]const u8 = @ptrCast(std.c.dlsym(lib, "eglQueryDeviceStringEXT") orelse return null);
    var device: ?*anyopaque = null;
    if (primaryCard(a)) |card| if (renderNode(a, card)) |node| {
        var devices: [16]?*anyopaque = undefined;
        var num: c_int = 0;
        if (queryDevices(devices.len, &devices, &num) != 0) {
            for (devices[0..@intCast(num)]) |dev| {
                const file = queryDeviceString(dev, 0x3233) orelse continue; // EGL_DRM_DEVICE_FILE_EXT
                if (std.mem.eql(u8, std.mem.span(file), node)) {
                    device = dev;
                    break;
                }
            }
        }
    };
    const dpy = (if (device) |dev| blk: {
        const attribs = [_]c_int{ 0x322C, @intCast(@intFromPtr(dev)), 0x3038 }; // EGL_DEVICE_EXT
        break :blk getPlatformDisplay(0x31DD, null, &attribs);
    } else getPlatformDisplay(0x31DD, null, null)) orelse return null; // EGL_PLATFORM_SURFACELESS_MESA
    if (initialize(dpy, null, null) == 0) return null;
    defer _ = terminate(dpy);
    const api: c_uint = if (bindAPI(0x30A2) != 0) 0x30A2 else if (bindAPI(0x30A0) != 0) 0x30A0 else return null;
    const attribs = [_]c_int{ 0x3040, if (api == 0x30A2) 0x0008 else 0x0040, 0x3038 };
    var config: ?*anyopaque = null;
    var count: c_int = 0;
    if (chooseConfig(dpy, &attribs, @ptrCast(&config), 1, &count) == 0 or count == 0) return null;
    const ctx = createContext(dpy, config, null, null) orelse return null;
    defer _ = destroyContext(dpy, ctx);
    if (makeCurrent(dpy, null, null, ctx) == 0) return null;
    defer _ = makeCurrent(dpy, null, null, null);
    const getString: *const fn (c_uint) callconv(.c) ?[*:0]const u8 = @ptrCast(getProcAddress("glGetString") orelse return null);
    const renderer = getString(0x1F01) orelse return null;
    const version = getString(0x1F00) orelse return null;
    return .{
        .renderer = a.dupe(u8, std.mem.span(renderer)) catch return null,
        .version = a.dupe(u8, std.mem.span(version)) catch return null,
    };
}

/// One-shot version banners (`aqueous -version`); failures stay unavailable.
pub fn commandVersion(a: std.mem.Allocator, argv: []const [:0]const u8) ?[]const u8 {
    const gio = @import("gio2");
    const pointers = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return null;
    defer a.free(pointers);
    for (argv, 0..) |arg, i| pointers[i] = arg.ptr;
    const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_silence = true });
    defer launcher.unref();
    const proc = launcher.spawnv(@ptrCast(pointers.ptr), null) orelse return null;
    defer proc.unref();
    defer {
        proc.forceExit();
        _ = proc.wait(null, null);
    }
    var buffer: [4096]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const n = proc.getStdoutPipe().?.read(buffer[used..].ptr, @min(1024, buffer.len - used), null, null);
        if (n <= 0) break;
        used += @intCast(n);
    }
    if (proc.waitCheck(null, null) == 0) return null;
    const text = std.mem.trim(u8, buffer[0..used], " \t\r\n");
    if (text.len == 0) return null;
    return a.dupe(u8, text) catch null;
}

test "os-release identity unquotes values and prefers image version" {
    const t = std.testing;
    const text =
        \\NAME="Devario"
        \\PRETTY_NAME="Devario"
        \\ID=devario
        \\BUILD_ID=rolling
        \\VARIANT="Community"
        \\VARIANT_ID=community
        \\IMAGE_VERSION=2026.10.28
        \\LOGO=devario-logo
        \\
    ;
    const id = identity(text);
    try t.expectEqualStrings("Devario", id.pretty_name);
    try t.expectEqualStrings("devario", id.id);
    try t.expectEqualStrings("Community", id.variant);
    try t.expectEqualStrings("2026.10.28", id.version);
    try t.expectEqualStrings("rolling", id.build_id);
    try t.expectEqualStrings("devario-logo", id.logo);
    try t.expectEqualStrings("Example", identity("NAME=Example\n").pretty_name);
    try t.expect(field("EMPTY=\"\"\n", "EMPTY") != null);
    try t.expectEqual(@as(usize, 0), field("EMPTY=\"\"\n", "EMPTY").?.len);
    try t.expect(field(text, "MISSING") == null);
}

test "cpu, memory and driver parsers read proc and sysfs documents" {
    const t = std.testing;
    const cpuinfo = "processor\t: 0\nmodel name\t: Example CPU 8-Core\nflags\t: x\nprocessor\t: 1\nmodel name\t: Example CPU 8-Core\n";
    try t.expectEqualStrings("Example CPU 8-Core", cpuModel(cpuinfo).?);
    try t.expectEqual(@as(u32, 2), logicalCpus(cpuinfo));
    try t.expectEqualStrings("Board", cpuModel("Hardware\t: Board\n").?);
    try t.expect(cpuModel("nothing\n") == null);
    try t.expectEqual(@as(u64, 16384000), memTotalKiB("MemTotal:       16384000 kB\nMemFree: 1 kB\n").?);
    try t.expect(memTotalKiB("MemFree: 1 kB\n") == null);
    const nvidia = "NVRM version: NVIDIA UNIX x86_64 Kernel Module  580.105.08  Tue Oct 28 2025\nGCC version: 14\n";
    try t.expectEqualStrings("580.105.08", nvidiaVersion(nvidia).?);
    const open = "NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  620.73.04  Release Build  (root@)\n";
    try t.expectEqualStrings("620.73.04", nvidiaVersion(open).?);
    try t.expect(nvidiaVersion("nothing\n") == null);
    try t.expectEqualStrings("25.0.7-2", mesaVersion("4.6 (Core Profile) Mesa 25.0.7-2").?);
    try t.expect(mesaVersion("4.6 (Core Profile) NVIDIA 580.105.08") == null);
    try t.expectEqualStrings("amdgpu", field("DRIVER=amdgpu\nPCI_ID=1002:1234\n", "DRIVER").?);
    const information = "Model: \t\t NVIDIA GeForce RTX 3080 Ti\nIRQ:   82\nGPU UUID:  GPU-253b\n";
    var lines = std.mem.splitScalar(u8, information, '\n');
    var model: ?[]const u8 = null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \t"), "Model")) model = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
    }
    try t.expectEqualStrings("NVIDIA GeForce RTX 3080 Ti", model.?);
}
