//! Generates the emoji tables from the vendored Unicode emoji-test.txt and CLDR
//! annotations under resources/emoji/. `zig build emoji-data` writes the English
//! table (src/desktop/emoji_data.zig) plus one table per shipped language pack
//! (e.g. emoji_data_de.zig). The generated tables are committed; this tool only
//! rewrites them when inputs change.
const std = @import("std");
const A = std.mem.Allocator;

const Annotation = struct { keywords: []const []const u8, tts: []const u8 };
const Entry = struct {
    sequence: []const u8,
    name: []const u8,
    keywords: []const u8,
    group: []const u8,
    tone_id: u8,
};

fn stripVariationSelectors(a: A, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 2 < text.len and text[i] == 0xEF and text[i + 1] == 0xB8 and text[i + 2] == 0x8F) {
            i += 3;
            continue;
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.items;
}

fn codepoints(sequence: []const u8, buf: *[16]u21) []const u21 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < sequence.len and n < buf.len) {
        const len = std.unicode.utf8ByteSequenceLength(sequence[i]) catch break;
        if (i + len > sequence.len) break;
        buf[n] = std.unicode.utf8Decode(sequence[i .. i + len]) catch break;
        n += 1;
        i += len;
    }
    return buf[0..n];
}

/// 0 = no skin tone, 1..5 = a single distinct tone, 6 = several distinct tones.
fn toneId(sequence: []const u8) u8 {
    var buf: [16]u21 = undefined;
    var first: u21 = 0;
    var distinct: u8 = 0;
    for (codepoints(sequence, &buf)) |cp| {
        if (cp < 0x1F3FB or cp > 0x1F3FF) continue;
        if (distinct == 0) first = cp else if (cp != first) return 6;
        distinct = 1;
    }
    return if (distinct == 0) 0 else @intCast(first - 0x1F3FB + 1);
}

fn stripTones(a: A, sequence: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [16]u21 = undefined;
    for (codepoints(sequence, &buf)) |cp| {
        if (cp >= 0x1F3FB and cp <= 0x1F3FF) continue;
        var enc: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &enc);
        try out.appendSlice(a, enc[0..len]);
    }
    return out.items;
}

fn lowerAscii(a: A, text: []const u8) ![]u8 {
    const out = try a.dupe(u8, text);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

fn loadAnnotations(a: A, io: std.Io, path: []const u8, root_key: []const u8, map: *std.StringHashMap(Annotation)) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    const root = value.object.get(root_key) orelse return error.InvalidAnnotations;
    const table = root.object.get("annotations") orelse return error.InvalidAnnotations;
    var it = table.object.iterator();
    while (it.next()) |field| {
        const key = try stripVariationSelectors(a, field.key_ptr.*);
        const entry = field.value_ptr.object;
        var words: std.ArrayList([]const u8) = .empty;
        if (entry.get("default")) |default| if (default == .array) {
            for (default.array.items) |word| {
                if (word != .string) continue;
                try words.append(a, try lowerAscii(a, word.string));
            }
        };
        var tts: []const u8 = "";
        if (entry.get("tts")) |t| if (t == .array and t.array.items.len > 0 and t.array.items[0] == .string) {
            tts = t.array.items[0].string;
        };
        try map.put(key, .{ .keywords = words.items, .tts = tts });
    }
}

fn escape(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            '\t' => try out.writeAll("\\t"),
            else => try out.writeByte(c),
        }
    }
}

/// A plain string literal coerces to [:0]const u8 via its implicit sentinel,
/// so GTK label/tooltip APIs can use the field directly. Do not append \x00.
fn quote(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeByte('"');
    try escape(out, text);
    try out.writeByte('"');
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const locale = if (args.len > 1) args[1] else "en";
    const english = std.mem.eql(u8, locale, "en");

    var annotations: std.StringHashMap(Annotation) = .init(a);
    try loadAnnotations(a, io, try std.fmt.allocPrint(a, "resources/emoji/annotations-{s}.json", .{locale}), "annotations", &annotations);
    try loadAnnotations(a, io, try std.fmt.allocPrint(a, "resources/emoji/annotations-derived-{s}.json", .{locale}), "annotationsDerived", &annotations);

    const test_bytes = try std.Io.Dir.cwd().readFileAlloc(io, "resources/emoji/emoji-test.txt", a, .limited(16 * 1024 * 1024));
    var entries: std.ArrayList(Entry) = .empty;
    var groups: std.ArrayList([]const u8) = .empty;
    var group_index: std.StringHashMap(u8) = .init(a);
    var current_group: []const u8 = "";
    var lines = std.mem.splitScalar(u8, test_bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "# group: ")) {
            current_group = line["# group: ".len..];
            continue;
        }
        if (line.len == 0 or line[0] == '#') continue;
        const semi = std.mem.indexOfScalar(u8, line, ';') orelse continue;
        const status_rest = line[semi + 1 ..];
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, status_rest, " "), "fully-qualified")) continue;
        const hash = std.mem.indexOfScalar(u8, status_rest, '#') orelse continue;
        const comment = std.mem.trimStart(u8, status_rest[hash + 1 ..], " ");
        const e_pos = std.mem.indexOf(u8, comment, " E") orelse continue;
        const after_e = comment[e_pos + 2 ..];
        const space = std.mem.indexOfScalar(u8, after_e, ' ') orelse continue;
        const fallback_name = std.mem.trim(u8, after_e[space + 1 ..], " ");
        if (fallback_name.len == 0) continue;
        const cps_text = std.mem.trim(u8, line[0..semi], " ");
        var sequence: std.ArrayList(u8) = .empty;
        var cps = std.mem.tokenizeScalar(u8, cps_text, ' ');
        while (cps.next()) |cp_text| {
            const cp = try std.fmt.parseInt(u21, cp_text, 16);
            var buf: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(cp, &buf);
            try sequence.appendSlice(a, buf[0..len]);
        }
        if (!group_index.contains(current_group)) {
            try group_index.put(current_group, @intCast(groups.items.len));
            try groups.append(a, current_group);
        }
        const norm = try stripVariationSelectors(a, sequence.items);
        const ann = annotations.get(norm);
        const name = if (english) fallback_name else (if (ann) |x| (if (x.tts.len > 0) x.tts else fallback_name) else fallback_name);
        const keywords = if (ann) |x| (if (x.keywords.len > 0) try std.mem.join(a, " ", x.keywords) else try lowerAscii(a, name)) else try lowerAscii(a, name);
        try entries.append(a, .{
            .sequence = sequence.items,
            .name = name,
            .keywords = keywords,
            .group = current_group,
            .tone_id = toneId(sequence.items),
        });
    }

    // Map each single-tone variant to its tone-less base entry so the picker can
    // substitute a preferred tone while browsing.
    var base_index: std.StringHashMap(usize) = .init(a);
    for (entries.items, 0..) |entry, i| {
        if (entry.tone_id == 0) try base_index.put(try stripTones(a, entry.sequence), i);
    }
    const variants = try a.alloc([5]i32, entries.items.len);
    for (variants) |*v| v.* = .{ -1, -1, -1, -1, -1 };
    for (entries.items, 0..) |entry, i| {
        if (entry.tone_id < 1 or entry.tone_id > 5) continue;
        const base = base_index.get(try stripTones(a, entry.sequence)) orelse continue;
        variants[base][entry.tone_id - 1] = @intCast(i);
    }

    var output: std.Io.Writer.Allocating = .init(a);
    const w = &output.writer;
    try w.print("//! Generated by `zig build emoji-data` from resources/emoji/ ({s}). Do not edit.\n", .{locale});
    try w.writeAll("//! Source: Unicode emoji-test.txt 16.0 and CLDR annotations (Unicode License V3).\n");
    if (english) {
        try w.writeAll("pub const Entry = struct { sequence: [:0]const u8, name: [:0]const u8, keywords: []const u8, group: u8, tone_id: u8 };\n");
        try w.writeAll("pub const groups = [_][]const u8{\n");
        for (groups.items) |group| {
            try w.writeAll("    ");
            try quote(w, group);
            try w.writeAll(",\n");
        }
        try w.writeAll("};\n");
    } else {
        try w.writeAll("const Entry = @import(\"emoji_data.zig\").Entry;\n");
    }
    try w.writeAll("pub const entries = [_]Entry{\n");
    for (entries.items) |entry| {
        try w.writeAll("    .{ .sequence = ");
        try quote(w, entry.sequence);
        try w.writeAll(", .name = ");
        try quote(w, entry.name);
        try w.writeAll(", .keywords = ");
        try quote(w, entry.keywords);
        try w.print(", .group = {d}, .tone_id = {d} }},\n", .{ group_index.get(entry.group).?, entry.tone_id });
    }
    try w.writeAll("};\n");
    if (english) {
        try w.writeAll("pub const tone_variants = [_][5]i32{\n");
        for (variants) |v| {
            try w.print("    .{{ {d}, {d}, {d}, {d}, {d} }},\n", .{ v[0], v[1], v[2], v[3], v[4] });
        }
        try w.writeAll("};\n");
    }

    const source = try a.dupeSentinel(u8, output.written(), 0);
    var tree = try std.zig.Ast.parse(a, source, .{});
    defer tree.deinit(a);
    const rendered = try tree.renderAlloc(a);
    const out_path = if (english) "src/desktop/emoji_data.zig" else try std.fmt.allocPrint(a, "src/desktop/emoji_data_{s}.zig", .{locale});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = rendered });
    std.debug.print("emoji-data[{s}]: {d} entries, {d} groups\n", .{ locale, entries.items.len, groups.items.len });
}
