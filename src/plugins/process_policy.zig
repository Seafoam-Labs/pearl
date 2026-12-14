//! Pure process-control policy: validate guest-supplied arguments against a
//! declared schema, substitute them into a host-owned argv template (no shell),
//! and keep bounded output tails. No GTK, IPC or filesystem ownership.
const std = @import("std");
const m = @import("model.zig");

pub fn validateArg(spec: m.ArgSpec, value: []const u8) !void {
    switch (spec.kind) {
        .text => try m.text(value, spec.max_len),
        .int => {
            const n = std.fmt.parseInt(i32, value, 10) catch return error.InvalidPluginArg;
            if (n < spec.min or n > spec.max) return error.InvalidPluginArg;
        },
        .@"enum" => {
            for (spec.values) |v| if (std.mem.eql(u8, v, value)) return;
            return error.InvalidPluginArg;
        },
        .filename => try m.filenameBasename(value, spec.extensions),
    }
}

/// Supplied value for a declared arg, or its non-empty default, or null.
fn argValue(spec: m.ProcessSpec, args: []const m.Setting, key: []const u8) ?[]const u8 {
    for (args) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
    const aspec = spec.findArg(key) orelse return null;
    return if (aspec.default.len > 0) aspec.default else null;
}

fn resolveTemplate(alloc: std.mem.Allocator, spec: m.ProcessSpec, args: []const m.Setting, tmpl: []const u8, filename_dir: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var rest = tmpl;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        try out.appendSlice(alloc, rest[0..open]);
        const close = std.mem.indexOfScalar(u8, rest[open..], '}') orelse return error.InvalidPluginProcess;
        const key = rest[open + 1 .. open + close];
        const aspec = spec.findArg(key) orelse return error.InvalidPluginProcess;
        const value = argValue(spec, args, key) orelse return error.MissingPluginArg;
        try validateArg(aspec, value);
        if (aspec.kind == .filename) {
            try out.appendSlice(alloc, filename_dir);
            try out.append(alloc, '/');
        }
        try out.appendSlice(alloc, value);
        rest = rest[open + close + 1 ..];
    }
    try out.appendSlice(alloc, rest);
    return out.toOwnedSlice(alloc);
}

/// Build `argv = [exec] + substituted args`. Guest args are validated against the
/// declared schema; unknown args, missing required placeholders and invalid
/// values are rejected. `filename_dir` is the host-owned directory for filename
/// arguments. The caller owns the returned slices.
pub fn buildArgv(alloc: std.mem.Allocator, spec: m.ProcessSpec, args: []const m.Setting, filename_dir: []const u8) ![][]const u8 {
    for (args) |a| {
        const aspec = spec.findArg(a.key) orelse return error.UnknownPluginArg;
        try validateArg(aspec, a.value);
    }
    var argv = std.ArrayList([]const u8).empty;
    errdefer argv.deinit(alloc);
    try argv.append(alloc, try alloc.dupe(u8, spec.exec));
    for (spec.args) |tmpl| {
        const resolved = try resolveTemplate(alloc, spec, args, tmpl, filename_dir);
        try argv.append(alloc, resolved);
    }
    return argv.toOwnedSlice(alloc);
}

pub fn freeArgv(alloc: std.mem.Allocator, argv: [][]const u8) void {
    for (argv) |arg| alloc.free(arg);
    alloc.free(argv);
}

/// A bounded ring keeping the most recent `cap` bytes, used for stdout/stderr
/// tails. Overwrites oldest data when full; never grows.
pub const Ring = struct {
    buf: []u8,
    len: usize = 0,
    head: usize = 0,
    pub fn init(alloc: std.mem.Allocator, cap: usize) !Ring {
        return .{ .buf = try alloc.alloc(u8, cap) };
    }
    pub fn deinit(self: *Ring, alloc: std.mem.Allocator) void {
        alloc.free(self.buf);
    }
    pub fn write(self: *Ring, bytes: []const u8) void {
        for (bytes) |b| {
            self.buf[self.head] = b;
            self.head = (self.head + 1) % self.buf.len;
            if (self.len < self.buf.len) self.len += 1;
        }
    }
    /// Copy the retained tail (oldest→newest) into `out`; returns the written slice.
    pub fn tail(self: *const Ring, out: []u8) []const u8 {
        const n = @min(self.len, out.len);
        const start = if (self.len < self.buf.len) 0 else self.head;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            out[i] = self.buf[(start + (self.len - n) + i) % self.buf.len];
        }
        return out[0..n];
    }
};

test "argv substitutes declared args, applies defaults and rejects unknowns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const spec: m.ProcessSpec = .{
        .name = "record",
        .exec = "/usr/bin/wf-recorder",
        .args = &.{ "-o", "{monitor}", "-r", "{framerate}", "-f", "{output}" },
        .arg_schema = &.{
            .{ .key = "monitor", .kind = .text, .default = "DP-1" },
            .{ .key = "framerate", .kind = .int, .min = 1, .max = 240, .default = "60" },
            .{ .key = "output", .kind = .filename, .extensions = &.{".mp4"} },
        },
    };
    const argv = try buildArgv(alloc, spec, &.{.{ .key = "output", .value = "clip.mp4" }}, "/videos");
    try std.testing.expectEqual(@as(usize, 7), argv.len);
    try std.testing.expectEqualStrings("/usr/bin/wf-recorder", argv[0]);
    try std.testing.expectEqualStrings("DP-1", argv[2]);
    try std.testing.expectEqualStrings("60", argv[4]);
    try std.testing.expectEqualStrings("/videos/clip.mp4", argv[6]);
    try std.testing.expectError(error.UnknownPluginArg, buildArgv(alloc, spec, &.{.{ .key = "evil", .value = "x" }}, "/videos"));
    try std.testing.expectError(error.MissingPluginArg, buildArgv(alloc, spec, &.{}, "/videos"));
    try std.testing.expectError(error.InvalidPluginArg, buildArgv(alloc, spec, &.{ .{ .key = "output", .value = "clip.mp4" }, .{ .key = "framerate", .value = "999" } }, "/videos"));
    try std.testing.expectError(error.InvalidPluginArg, buildArgv(alloc, spec, &.{.{ .key = "output", .value = "../escape.mp4" }}, "/videos"));
}

test "enum args must be declared members" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const spec: m.ProcessSpec = .{
        .name = "rec",
        .exec = "/usr/bin/wf-recorder",
        .args = &.{ "-c", "{codec}" },
        .arg_schema = &.{.{ .key = "codec", .kind = .@"enum", .values = &.{ "libx264", "h264_vaapi" }, .default = "libx264" }},
    };
    const argv = try buildArgv(alloc, spec, &.{.{ .key = "codec", .value = "h264_vaapi" }}, "/videos");
    try std.testing.expectEqualStrings("h264_vaapi", argv[2]);
    try std.testing.expectError(error.InvalidPluginArg, buildArgv(alloc, spec, &.{.{ .key = "codec", .value = "evil" }}, "/videos"));
}

test "ring keeps the most recent bytes and reconstructs the tail in order" {
    var ring = try Ring.init(std.testing.allocator, 8);
    defer ring.deinit(std.testing.allocator);
    var out: [16]u8 = undefined;
    ring.write("abc");
    try std.testing.expectEqualStrings("abc", ring.tail(&out));
    ring.write("defghij"); // overflows: keeps "cdefghij"
    try std.testing.expectEqualStrings("cdefghij", ring.tail(&out));
    ring.write("kl");
    try std.testing.expectEqualStrings("efghijkl", ring.tail(&out));
}
