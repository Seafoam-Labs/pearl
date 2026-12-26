//! Thin app-local i18n seam over the libpearl-i18n primitives.
//!
//! Catalogs live at `<prefix>/share/locale/<lang>/LC_MESSAGES/kelpie.mo`.
//! Locale preferences follow LANGUAGE/LC_ALL/LC_MESSAGES/LANG with a fallback
//! chain ending in English source strings; missing or corrupt catalogs are
//! ignored without affecting startup. No `.pot`/`.po` files are shipped yet.

const std = @import("std");
const Io = std.Io;
const primitives = @import("libpearl-i18n");
const build_options = @import("build_options");

pub const domain = "kelpie";
pub const locale = primitives.locale;
pub const format = primitives.format;
pub const Catalog = primitives.catalog.Catalog;

const Loaded = struct {
    language: []u8,
    bytes: []u8,
    catalog: Catalog,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Loaded) = .empty,
    language: []const u8 = "en",

    pub fn initEnv(
        allocator: std.mem.Allocator,
        io: Io,
        prefix: []const u8,
        env: *const std.process.Environ.Map,
    ) Runtime {
        return initValues(
            allocator,
            io,
            prefix,
            "",
            value(env, "LANGUAGE"),
            value(env, "LC_ALL"),
            value(env, "LC_MESSAGES"),
            value(env, "LANG"),
        );
    }

    pub fn initValues(
        allocator: std.mem.Allocator,
        io: Io,
        prefix: []const u8,
        override: []const u8,
        language: []const u8,
        all: []const u8,
        messages: []const u8,
        lang: []const u8,
    ) Runtime {
        var runtime: Runtime = .{ .allocator = allocator };
        const preferences = locale.Preferences.resolve(override, language, all, messages, lang);
        var trimmed_prefix = prefix;
        while (trimmed_prefix.len > 1 and trimmed_prefix[trimmed_prefix.len - 1] == '/')
            trimmed_prefix = trimmed_prefix[0 .. trimmed_prefix.len - 1];

        for (0..preferences.len) |index| {
            const candidate = preferences.get(index);
            if (std.mem.eql(u8, candidate, "en")) break;
            if (!locale.valid(candidate)) continue;
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(
                &path_buf,
                "{s}/share/locale/{s}/LC_MESSAGES/{s}.mo",
                .{ trimmed_prefix, candidate, domain },
            ) catch continue;
            const bytes = Io.Dir.cwd().readFileAlloc(
                io,
                path,
                allocator,
                .limited(primitives.catalog.max_bytes + 1),
            ) catch continue;
            if (bytes.len > primitives.catalog.max_bytes) {
                allocator.free(bytes);
                continue;
            }
            const catalog = Catalog.parse(bytes) catch {
                allocator.free(bytes);
                continue;
            };
            const owned_language = allocator.dupe(u8, candidate) catch {
                allocator.free(bytes);
                continue;
            };
            runtime.entries.append(allocator, .{
                .language = owned_language,
                .bytes = bytes,
                .catalog = catalog,
            }) catch {
                allocator.free(owned_language);
                allocator.free(bytes);
                continue;
            };
            if (std.mem.eql(u8, runtime.language, "en")) runtime.language = owned_language;
        }
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.language);
            self.allocator.free(entry.bytes);
        }
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn tr(self: *const Runtime, source: [:0]const u8) [:0]const u8 {
        for (self.entries.items) |entry| {
            if (entry.catalog.translate(source, null)) |translated| return translated;
        }
        return source;
    }

    pub fn render(self: *const Runtime, buffer: []u8, source: [:0]const u8, args: []const format.Arg) [:0]const u8 {
        const translated = self.tr(source);
        if (format.compatible(source, translated)) {
            if (format.render(buffer, translated, args)) |result| return result else |_| {}
        }
        return format.render(buffer, source, args) catch "";
    }
};

fn value(env: *const std.process.Environ.Map, name: []const u8) []const u8 {
    return env.get(name) orelse "";
}

var global: ?Runtime = null;

/// Initialize the process-wide catalog runtime from the locale environment.
/// Idempotent; callers can call `deinit` on shutdown and tests never touch it.
pub fn init(io: Io, env: *const std.process.Environ.Map) void {
    if (global != null) return;
    global = Runtime.initEnv(std.heap.c_allocator, io, build_options.i18n_prefix, env);
}

pub fn deinit() void {
    if (global) |*runtime| runtime.deinit();
    global = null;
}

pub fn effectiveLanguage() []const u8 {
    if (global) |*runtime| return runtime.language;
    return "en";
}

pub fn tr(source: [:0]const u8) [:0]const u8 {
    if (global) |*runtime| return runtime.tr(source);
    return source;
}

pub fn render(buffer: []u8, source: [:0]const u8, args: []const format.Arg) [:0]const u8 {
    if (global) |*runtime| return runtime.render(buffer, source, args);
    return renderSource(buffer, source, args);
}

fn renderSource(buffer: []u8, source: [:0]const u8, args: []const format.Arg) [:0]const u8 {
    return format.render(buffer, source, args) catch "";
}

/// Render a translated source format with Zig-style placeholders (converted
/// to numbered catalog placeholders at compile time).
pub fn fmt(buffer: []u8, comptime source: []const u8, args: anytype) [:0]const u8 {
    var values: [args.len][4096]u8 = undefined;
    var named: [args.len]format.Arg = undefined;
    inline for (args, 0..) |arg, index| {
        const printed = std.fmt.bufPrint(
            &values[index],
            "{" ++ format.spec(source, index) ++ "}",
            .{arg},
        ) catch return "";
        named[index] = .{
            .name = std.fmt.comptimePrint("{d}", .{index}),
            .value = printed,
        };
    }
    return render(buffer, format.sourceTemplate(source), &named);
}

const TestEntry = struct { key: []const u8, value: []const u8 };

fn writeTestCatalog(io: Io, dir: Io.Dir, language: []const u8, entries: []const TestEntry) !void {
    const header = "Content-Type: text/plain; charset=UTF-8\n";
    var bytes: [2048]u8 = @splat(0);
    const count = entries.len + 1;
    const original_table: u32 = 28;
    const translation_table: u32 = @intCast(original_table + count * 8);
    var position: usize = @intCast(translation_table + count * 8);

    std.mem.writeInt(u32, bytes[0..4], 0x950412de, .little);
    std.mem.writeInt(u32, bytes[4..8], 0, .little);
    std.mem.writeInt(u32, bytes[8..12], @intCast(count), .little);
    std.mem.writeInt(u32, bytes[12..16], original_table, .little);
    std.mem.writeInt(u32, bytes[16..20], translation_table, .little);

    for (0..count) |index| {
        const key = if (index == 0) "" else entries[index - 1].key;
        const translated = if (index == 0) header else entries[index - 1].value;
        const key_offset = position;
        @memcpy(bytes[position..][0..key.len], key);
        position += key.len + 1;
        const value_offset = position;
        @memcpy(bytes[position..][0..translated.len], translated);
        position += translated.len + 1;

        std.mem.writeInt(u32, bytes[original_table + index * 8 ..][0..4], @intCast(key.len), .little);
        std.mem.writeInt(u32, bytes[original_table + index * 8 + 4 ..][0..4], @intCast(key_offset), .little);
        std.mem.writeInt(u32, bytes[translation_table + index * 8 ..][0..4], @intCast(translated.len), .little);
        std.mem.writeInt(u32, bytes[translation_table + index * 8 + 4 ..][0..4], @intCast(value_offset), .little);
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "share/locale/{s}/LC_MESSAGES", .{language});
    try dir.createDirPath(io, path);
    const file_path = try std.fmt.bufPrint(&path_buf, "share/locale/{s}/LC_MESSAGES/{s}.mo", .{ language, domain });
    try dir.writeFile(io, .{ .sub_path = file_path, .data = bytes[0..position] });
}

test "i18n loads catalogs in locale order and falls back to source English" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestCatalog(io, tmp.dir, "de", &.{
        .{ .key = "Open chat", .value = "Chat öffnen" },
        .{ .key = "Seafoam Community", .value = "Seafoam-Gemeinschaft" },
        .{ .key = "{0} files", .value = "{0} Dateien" },
    });
    var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&prefix_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var runtime = Runtime.initValues(allocator, io, prefix, "", "", "", "", "de_DE.UTF-8");
    defer runtime.deinit();
    try std.testing.expectEqualStrings("de", runtime.language);
    try std.testing.expectEqualStrings("Chat öffnen", runtime.tr("Open chat"));
    try std.testing.expectEqualStrings("Seafoam-Gemeinschaft", runtime.tr("Seafoam Community"));
    try std.testing.expectEqualStrings("Missing", runtime.tr("Missing"));

    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("2 Dateien", runtime.render(&buffer, "{0} files", &.{
        .{ .name = "0", .value = "2" },
    }));
    try std.testing.expectEqualStrings("2 missing", runtime.render(&buffer, "{0} missing", &.{
        .{ .name = "0", .value = "2" },
    }));

    // C/POSIX locale disables catalogs and falls back to English source.
    var c_runtime = Runtime.initValues(allocator, io, prefix, "", "", "C", "", "de_DE.UTF-8");
    defer c_runtime.deinit();
    try std.testing.expectEqualStrings("en", c_runtime.language);
    try std.testing.expectEqualStrings("Open chat", c_runtime.tr("Open chat"));

    // Missing and corrupt catalogs are ignored safely.
    var fr_runtime = Runtime.initValues(allocator, io, prefix, "", "", "", "", "fr_FR.UTF-8");
    defer fr_runtime.deinit();
    try std.testing.expectEqualStrings("en", fr_runtime.language);
    try std.testing.expectEqualStrings("Seafoam Community", fr_runtime.tr("Seafoam Community"));

    var bad_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bad_dir = try std.fmt.bufPrint(&bad_path_buf, "share/locale/fr/LC_MESSAGES", .{});
    try tmp.dir.createDirPath(io, bad_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "share/locale/fr/LC_MESSAGES/kelpie.mo", .data = "corrupt" });
    var corrupt_runtime = Runtime.initValues(allocator, io, prefix, "", "", "", "", "fr_FR.UTF-8");
    defer corrupt_runtime.deinit();
    try std.testing.expectEqualStrings("en", corrupt_runtime.language);
}

test "i18n fmt formats source placeholders when no catalog is active" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("2 files", fmt(&buffer, "{d} files", .{@as(u32, 2)}));
    try std.testing.expectEqualStrings("plain", fmt(&buffer, "plain", .{}));
}
