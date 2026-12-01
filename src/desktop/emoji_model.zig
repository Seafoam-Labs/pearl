//! Pure emoji selection, search, tone and recents policy over the generated
//! Unicode tables. No GTK: the view folds the query and renders what this returns.
const std = @import("std");
const data = @import("emoji_data.zig");
const data_de = @import("emoji_data_de.zig");

pub const Entry = data.Entry;
/// Comptime size shared by every locale table (same sequences, same order).
pub const count = data.entries.len;
/// Active locale table; switched once at startup from the UI language.
pub var entries: []const Entry = &data.entries;
pub const groups: []const []const u8 = &data.groups;
pub const tone_variants: []const [5]i32 = &data.tone_variants;
pub const recent_limit = 32;

/// Select the annotation table for a UI language. Shipped locales override the
/// English names/keywords; everything else falls back to English.
pub fn selectLanguage(lang: []const u8) void {
    entries = if (std.mem.startsWith(u8, lang, "de")) &data_de.entries else &data.entries;
}

/// ASCII-lowercase `src` into `dest`, returning the written prefix. Folds the
/// query and display-case names for matching; keywords are stored lowercased.
pub fn lowerAscii(dest: []u8, src: []const u8) []u8 {
    const n = @min(dest.len, src.len);
    for (src[0..n], 0..) |c, i| dest[i] = std.ascii.toLower(c);
    return dest[0..n];
}

/// `query_lower` must already be ASCII-lowercased. Empty query matches all.
/// Names keep their display case; keywords are stored lowercased.
pub fn matches(entry: Entry, query_lower: []const u8) bool {
    if (query_lower.len == 0) return true;
    if (std.mem.indexOf(u8, entry.keywords, query_lower) != null) return true;
    var buf: [128]u8 = undefined;
    return std.mem.indexOf(u8, lowerAscii(&buf, entry.name), query_lower) != null;
}

/// Fill `out` with matching entry indices and return the count. With a query it
/// searches every entry (including skin-tone variants); without one it lists the
/// base (tone-less) entries of `category`. Recents are handled by the view.
pub fn filter(category: ?u8, query_lower: []const u8, out: []usize) usize {
    var n: usize = 0;
    for (entries, 0..) |entry, i| {
        if (query_lower.len == 0) {
            const c = category orelse continue;
            if (entry.group != c or entry.tone_id != 0) continue;
        } else if (!matches(entry, query_lower)) continue;
        if (n == out.len) break;
        out[n] = i;
        n += 1;
    }
    return n;
}

/// Browse a category with a preferred skin tone (0 = default). Each base emoji
/// is substituted by its single-tone variant when one exists for that tone.
pub fn browse(category: u8, tone: u8, out: []usize) usize {
    var n: usize = 0;
    for (entries, 0..) |entry, i| {
        if (entry.group != category or entry.tone_id != 0) continue;
        var index = i;
        if (tone >= 1 and tone <= 5) {
            const variant = tone_variants[i][tone - 1];
            if (variant >= 0) index = @intCast(variant);
        }
        if (n == out.len) break;
        out[n] = index;
        n += 1;
    }
    return n;
}

/// Resolve a stored sequence back to its entry index (for persisted recents).
pub fn findBySequence(sequence: []const u8) ?usize {
    for (entries, 0..) |entry, i| if (std.mem.eql(u8, entry.sequence, sequence)) return i;
    return null;
}

/// Memory-only most-recently-used list, bounded and deduplicated.
pub const Recents = struct {
    items: [recent_limit]usize = undefined,
    count: usize = 0,
    pub fn promote(self: *Recents, index: usize) void {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (self.items[i] != index) continue;
            var j = i;
            while (j + 1 < self.count) : (j += 1) self.items[j] = self.items[j + 1];
            self.count -= 1;
            break;
        }
        if (self.count == recent_limit) self.count -= 1;
        var j = self.count;
        while (j > 0) : (j -= 1) self.items[j] = self.items[j - 1];
        self.items[0] = index;
        self.count += 1;
    }
    pub fn slice(self: *const Recents) []const usize {
        return self.items[0..self.count];
    }
};

test "search matches names and keywords case-insensitively and empty matches all" {
    selectLanguage("en");
    var buf: [64]u8 = undefined;
    const grin = lowerAscii(&buf, "GRIN");
    var found = false;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, "grinning face")) {
            try std.testing.expect(matches(entry, grin));
            found = true;
        }
    }
    try std.testing.expect(found);
    const happy = lowerAscii(&buf, "happy");
    var happy_count: usize = 0;
    for (entries) |entry| if (matches(entry, happy)) {
        happy_count += 1;
    };
    try std.testing.expect(happy_count > 0);
    for (entries) |entry| try std.testing.expect(matches(entry, ""));
    const nonsense = lowerAscii(&buf, "zzzznotanemoji");
    for (entries) |entry| try std.testing.expect(!matches(entry, nonsense));
}

test "filter lists only base entries of a category and searches across all with a query" {
    selectLanguage("en");
    var out: [count]usize = undefined;
    const n = filter(0, "", &out);
    try std.testing.expect(n > 0);
    for (out[0..n]) |i| {
        try std.testing.expectEqual(@as(u8, 0), entries[i].group);
        try std.testing.expectEqual(@as(u8, 0), entries[i].tone_id);
    }
    var buf: [64]u8 = undefined;
    const q = lowerAscii(&buf, "thumbs up");
    const m = filter(null, q, &out);
    try std.testing.expect(m >= 6); // base plus five skin tones
    var saw_tone = false;
    for (out[0..m]) |i| if (entries[i].tone_id != 0) {
        saw_tone = true;
    };
    try std.testing.expect(saw_tone);
}

test "browse substitutes the preferred single skin tone and keeps tone-less bases" {
    selectLanguage("en");
    var out: [count]usize = undefined;
    const people: u8 = 1;
    const base_n = browse(people, 0, &out);
    try std.testing.expect(base_n > 0);
    try std.testing.expectEqualStrings("👋", entries[out[0]].sequence);
    const medium_n = browse(people, 3, &out);
    try std.testing.expectEqual(base_n, medium_n);
    try std.testing.expectEqualStrings("👋🏽", entries[out[0]].sequence);
    try std.testing.expectEqual(@as(u8, 3), entries[out[0]].tone_id);
    // A tone-less emoji (grinning face) is unchanged under any tone.
    const smileys = browse(0, 3, &out);
    try std.testing.expect(smileys > 0);
    try std.testing.expectEqualStrings("😀", entries[out[0]].sequence);
}

test "localized table swaps names and keywords and falls back to English" {
    defer selectLanguage("en");
    selectLanguage("de");
    try std.testing.expectEqual(@as(usize, count), entries.len);
    try std.testing.expectEqualStrings("grinsendes Gesicht", entries[0].name);
    var buf: [64]u8 = undefined;
    try std.testing.expect(matches(entries[0], lowerAscii(&buf, "grinsen")));
    try std.testing.expect(matches(entries[0], lowerAscii(&buf, "fröhlich")));
    selectLanguage("en");
    try std.testing.expectEqualStrings("grinning face", entries[0].name);
    selectLanguage("fr");
    try std.testing.expectEqualStrings("grinning face", entries[0].name);
}

test "recents promote to front, deduplicate and evict the tail" {
    var r: Recents = .{};
    r.promote(5);
    r.promote(9);
    r.promote(5);
    try std.testing.expectEqualSlices(usize, &.{ 5, 9 }, r.slice());
    var i: usize = 0;
    while (i < recent_limit + 10) : (i += 1) r.promote(100 + i);
    try std.testing.expectEqual(@as(usize, recent_limit), r.count);
    try std.testing.expectEqual(@as(usize, 100 + recent_limit + 9), r.items[0]);
    for (r.slice()) |index| try std.testing.expect(index != 100);
}

test "sequences resolve back to indices for persisted recents" {
    selectLanguage("en");
    const index = findBySequence("😀").?;
    try std.testing.expectEqualStrings("grinning face", entries[index].name);
    try std.testing.expectEqual(@as(?usize, null), findBySequence("not-an-emoji"));
}

test "generated table is well-formed" {
    try std.testing.expect(entries.len > 0);
    try std.testing.expect(groups.len > 0);
    var group_counts: [16]usize = @splat(0);
    for (entries) |entry| {
        try std.testing.expect(entry.group < groups.len);
        try std.testing.expect(entry.sequence.len > 0);
        try std.testing.expect(std.unicode.utf8ValidateSlice(entry.sequence));
        try std.testing.expect(entry.name.len > 0);
        try std.testing.expect(entry.tone_id <= 6);
        group_counts[entry.group] += 1;
    }
    for (group_counts[0..groups.len]) |c| try std.testing.expect(c > 0);
}
