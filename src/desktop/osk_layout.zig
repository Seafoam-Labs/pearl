//! OSK layout tables, pages, shift state and generated ONE_LEVEL XKB keymap text.
//! Pure data and logic; tables mirror docs/mockups/onscreen-keyboard/index.html.
const std = @import("std");

pub const KeyKind = enum { letter, function, modifier, enter, space, page, emoji };
/// label "" derives from id at render time; keysym 0 derives from the character
/// at inject time; accents "" means look up accentsFor(id).
pub const Key = struct { id: []const u8, label: []const u8 = "", kind: KeyKind = .letter, weight: f32 = 1, keysym: u32 = 0, accents: []const u8 = "" };
pub const Row = []const Key;
pub const Layout = struct { id: []const u8, name: []const u8, rows: []const Row };

/// Spacers are non-interactive keys with an empty id (the mockup's {sp: w}).
fn sp(comptime weight: f32) Key {
    return .{ .id = "", .kind = .function, .weight = weight };
}
fn letterKeys(comptime ids: []const []const u8, comptime weight: f32) [ids.len]Key {
    var keys: [ids.len]Key = undefined;
    for (ids, 0..) |id, i| keys[i] = .{ .id = id, .weight = weight };
    return keys;
}

const bottom_row = [_]Key{
    .{ .id = "sym", .kind = .page, .weight = 1.2 },
    .{ .id = "emoji", .kind = .emoji, .weight = 0.9 },
    .{ .id = "ctrl", .kind = .modifier, .weight = 0.9 },
    .{ .id = "alt", .kind = .modifier, .weight = 0.9 },
    .{ .id = "super", .kind = .modifier, .weight = 0.9 },
    .{ .id = "space", .kind = .space, .weight = 2.8 },
    .{ .id = ".", .weight = 0.8 },
    .{ .id = "enter", .kind = .enter, .weight = 1.6 },
};
const us_row1 = letterKeys(&.{ "q", "w", "e", "r", "t", "y", "u", "i", "o", "p" }, 1);
const us_row2 = [_]Key{sp(0.5)} ++ letterKeys(&.{ "a", "s", "d", "f", "g", "h", "j", "k", "l" }, 1) ++ [_]Key{sp(0.5)};
const us_row3 = [_]Key{.{ .id = "shift", .kind = .modifier, .weight = 1.5 }} ++ letterKeys(&.{ "z", "x", "c", "v", "b", "n", "m" }, 1) ++ [_]Key{.{ .id = "back", .kind = .function, .weight = 1.5 }};
const de_row1 = letterKeys(&.{ "q", "w", "e", "r", "t", "z", "u", "i", "o", "p", "ü" }, 10.0 / 11.0);
const de_row2 = [_]Key{sp(0.27)} ++ letterKeys(&.{ "a", "s", "d", "f", "g", "h", "j", "k", "l", "ö", "ä" }, 0.86) ++ [_]Key{sp(0.27)};
const de_row3 = [_]Key{.{ .id = "shift", .kind = .modifier, .weight = 1.4 }} ++ letterKeys(&.{ "y", "x", "c", "v", "b", "n", "m", ",", "." }, 0.8) ++ [_]Key{.{ .id = "back", .kind = .function, .weight = 1.4 }};

pub const layouts = [_]Layout{
    .{ .id = "us", .name = "English (US)", .rows = &.{ &us_row1, &us_row2, &us_row3, &bottom_row } },
    .{ .id = "de", .name = "Deutsch", .rows = &.{ &de_row1, &de_row2, &de_row3, &bottom_row } },
};

const number_row = letterKeys(&.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" }, 1);
const sym_row2 = letterKeys(&.{ "@", "#", "$", "%", "&", "-", "_", "+", "=", "/" }, 1);
const sym_row3 = letterKeys(&.{ "(", ")", "'", "\"", ":", ";", "!", "?", "~", "…" }, 1);
const sym_nav = [_]Key{
    .{ .id = "left", .kind = .function, .weight = 1.5 },
    .{ .id = "up", .kind = .function, .weight = 1.5 },
    .{ .id = "down", .kind = .function, .weight = 1.5 },
    .{ .id = "right", .kind = .function, .weight = 1.5 },
    .{ .id = "tab", .kind = .function, .weight = 2 },
    .{ .id = "esc", .kind = .function, .weight = 2 },
};
const sym_bottom = [_]Key{
    .{ .id = "abc", .kind = .page, .weight = 1.2 },
    .{ .id = "ctrl", .kind = .modifier, .weight = 1 },
    .{ .id = "alt", .kind = .modifier, .weight = 1 },
    .{ .id = "super", .kind = .modifier, .weight = 1 },
    .{ .id = "space", .kind = .space, .weight = 3.4 },
    .{ .id = "back", .kind = .function, .weight = 1.2 },
    .{ .id = "enter", .kind = .enter, .weight = 1.2 },
};
const symbol_rows = [_]Row{ &number_row, &sym_row2, &sym_row3, &sym_nav, &sym_bottom };
// The emoji grid itself comes from the emoji catalog in the view; only the
// persistent bottom row is layout data.
const emoji_bottom = [_]Key{
    .{ .id = "abc", .kind = .page, .weight = 1.4 },
    .{ .id = "back", .kind = .function, .weight = 1.5 },
    .{ .id = "space", .kind = .space, .weight = 5.6 },
    .{ .id = "enter", .kind = .enter, .weight = 1.5 },
};
const emoji_rows = [_]Row{&emoji_bottom};

pub const Page = enum { letters, symbols, emoji };
pub fn rows(page: Page, layout: *const Layout) []const Row {
    return switch (page) {
        .letters => layout.rows,
        .symbols => &symbol_rows,
        .emoji => &emoji_rows,
    };
}
pub fn numberRow() Row {
    return &number_row;
}
pub fn find(id: []const u8) ?*const Layout {
    for (&layouts) |*layout| if (std.mem.eql(u8, layout.id, id)) return layout;
    return null;
}
pub fn accentsFor(id: []const u8) []const u8 {
    const map = [_]struct { id: []const u8, variants: []const u8 }{
        .{ .id = "a", .variants = "à á â ä å æ" },
        .{ .id = "e", .variants = "è é ê ë" },
        .{ .id = "i", .variants = "ì í î ï" },
        .{ .id = "o", .variants = "ò ó ô ö ø œ" },
        .{ .id = "u", .variants = "ù ú û ü" },
        .{ .id = "c", .variants = "ç" },
        .{ .id = "n", .variants = "ñ" },
        .{ .id = "s", .variants = "ß ś" },
        .{ .id = "y", .variants = "ý ÿ" },
        .{ .id = "z", .variants = "ź ż" },
    };
    for (map) |entry| if (std.mem.eql(u8, entry.id, id)) return entry.variants;
    return "";
}

/// Single tap latches for one character; a second tap within 350 ms is Caps
/// lock; tapping Caps releases it. consume() runs after a character insert.
pub const Shift = struct {
    state: enum { off, once, caps } = .off,
    last_tap_ms: i64 = 0,
    pub fn tap(self: *Shift, now_ms: i64) void {
        self.state = switch (self.state) {
            .off => .once,
            .once => if (now_ms - self.last_tap_ms < 350) .caps else .off,
            .caps => .off,
        };
        self.last_tap_ms = now_ms;
    }
    pub fn consume(self: *Shift) void {
        if (self.state == .once) self.state = .off;
    }
    pub fn upper(self: *const Shift) bool {
        return self.state != .off;
    }
    pub fn latched(self: *const Shift) bool {
        return self.state != .off;
    }
};

/// Names mirror XKB keysym names so keymap text can emit them verbatim.
pub const keysym = struct {
    pub const space: u32 = 0x20;
    pub const Return: u32 = 0xff0d;
    pub const BackSpace: u32 = 0xff08;
    pub const Tab: u32 = 0xff09;
    pub const Escape: u32 = 0xff1b;
    pub const Left: u32 = 0xff51;
    pub const Up: u32 = 0xff52;
    pub const Right: u32 = 0xff53;
    pub const Down: u32 = 0xff54;
    pub const Shift_L: u32 = 0xffe1;
    pub const Caps_Lock: u32 = 0xffe5;
    pub const Control_L: u32 = 0xffe3;
    pub const Alt_L: u32 = 0xffe9;
    pub const Super_L: u32 = 0xffeb;
};
/// Wire modifier mask bits for the toggleable left modifiers (shift is handled
/// by character case, not by a held modifier).
pub fn modifierBit(id: []const u8) u32 {
    if (std.mem.eql(u8, id, "ctrl")) return 4;
    if (std.mem.eql(u8, id, "alt")) return 8;
    if (std.mem.eql(u8, id, "super")) return 64;
    return 0;
}
pub fn keysymForCodepoint(cp: u21) u32 {
    return if (cp <= 0xff) @as(u32, cp) else 0x01000000 | @as(u32, cp);
}
/// ASCII plus the Latin-1 supplement case pairs (à..þ except ÷) cover every
/// shipped layout; ß and wider Unicode stay unchanged (no full case folding).
fn upperCodepoint(cp: u21) u21 {
    if (cp < 0x80) return std.ascii.toUpper(@intCast(cp));
    if (cp >= 0xe0 and cp <= 0xfe and cp != 0xf7) return cp - 0x20;
    return cp;
}
pub fn keysymForKey(key: Key, upper: bool) u32 {
    if (key.keysym != 0) return key.keysym;
    const named = [_]struct { id: []const u8, ks: u32 }{
        .{ .id = "space", .ks = keysym.space },
        .{ .id = "enter", .ks = keysym.Return },
        .{ .id = "back", .ks = keysym.BackSpace },
        .{ .id = "tab", .ks = keysym.Tab },
        .{ .id = "esc", .ks = keysym.Escape },
        .{ .id = "left", .ks = keysym.Left },
        .{ .id = "up", .ks = keysym.Up },
        .{ .id = "down", .ks = keysym.Down },
        .{ .id = "right", .ks = keysym.Right },
        .{ .id = "shift", .ks = keysym.Shift_L },
        .{ .id = "ctrl", .ks = keysym.Control_L },
        .{ .id = "alt", .ks = keysym.Alt_L },
        .{ .id = "super", .ks = keysym.Super_L },
    };
    for (named) |entry| if (std.mem.eql(u8, entry.id, key.id)) return entry.ks;
    // Page keys, emoji and spacers never inject a keysym of their own.
    if (key.id.len == 0 or key.kind != .letter) return 0;
    const cp = std.unicode.utf8Decode(key.id) catch return 0;
    return keysymForCodepoint(if (upper) upperCodepoint(cp) else cp);
}

/// Named keysyms use their XKB names; everything else uses lowercase hex,
/// exactly the form scripts/wayland_test_input.py emits (`[ 0x10020ac ]`).
pub fn keysymName(alloc: std.mem.Allocator, ks: u32) ![]u8 {
    const name: ?[]const u8 = switch (ks) {
        keysym.space => "space",
        keysym.Return => "Return",
        keysym.BackSpace => "BackSpace",
        keysym.Tab => "Tab",
        keysym.Escape => "Escape",
        keysym.Left => "Left",
        keysym.Up => "Up",
        keysym.Right => "Right",
        keysym.Down => "Down",
        keysym.Shift_L => "Shift_L",
        keysym.Caps_Lock => "Caps_Lock",
        keysym.Control_L => "Control_L",
        keysym.Alt_L => "Alt_L",
        keysym.Super_L => "Super_L",
        else => null,
    };
    if (name) |n| return alloc.dupe(u8, n);
    return std.fmt.allocPrint(alloc, "0x{x}", .{ks});
}

/// ONE_LEVEL keymap in the shape proven by scripts/wayland_test_input.py:
/// keycodes 8..250 map one deduped symbol each (order preserved), 251..254 are
/// the fixed modifier keys. The returned text includes the trailing NUL the
/// virtual-keyboard protocol counts in the keymap size. Caller frees.
pub fn keymapText(alloc: std.mem.Allocator, symbols: []const u32) ![]u8 {
    var dedup: std.ArrayList(u32) = .empty;
    defer dedup.deinit(alloc);
    for (symbols) |symbol| {
        if (std.mem.indexOfScalar(u32, dedup.items, symbol) == null) try dedup.append(alloc, symbol);
    }
    if (dedup.items.len > 243) return error.TooManyKeysyms;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "xkb_keymap { xkb_keycodes \"pearl-osk\" { minimum=8; maximum=255; " ++
        "<CTRL>=254; <SHFT>=253; <ALT>=252; <META>=251; ");
    var buf: [96]u8 = undefined;
    for (dedup.items, 0..) |_, i| {
        const code = 8 + i;
        try out.appendSlice(alloc, try std.fmt.bufPrint(&buf, "<KC{d}> = {d}; ", .{ code, code }));
    }
    try out.appendSlice(alloc, "}; xkb_types \"pearl-osk\" { type \"ONE_LEVEL\" { modifiers=None; map[None]=Level1; }; }; " ++
        "xkb_compatibility \"pearl-osk\" { include \"complete\" }; " ++
        "xkb_symbols \"pearl-osk\" { name[Group1]=\"Pearl OSK\"; " ++
        "key <CTRL> { [ Control_L ] }; key <SHFT> { [ Shift_L ] }; key <ALT> { [ Alt_L ] }; key <META> { [ Super_L ] }; " ++
        "modifier_map Control { <CTRL> }; modifier_map Shift { <SHFT> }; modifier_map Mod1 { <ALT> }; modifier_map Mod4 { <META> }; ");
    for (dedup.items, 0..) |symbol, i| {
        const name = try keysymName(alloc, symbol);
        defer alloc.free(name);
        try out.appendSlice(alloc, try std.fmt.bufPrint(&buf, "key <KC{d}> {{ type=\"ONE_LEVEL\", [ {s} ] }}; ", .{ 8 + i, name }));
    }
    try out.appendSlice(alloc, "}; };\x00");
    return out.toOwnedSlice(alloc);
}

test "left modifier toggles map to wire bits and keysyms" {
    try std.testing.expectEqual(@as(u32, 4), modifierBit("ctrl"));
    try std.testing.expectEqual(@as(u32, 8), modifierBit("alt"));
    try std.testing.expectEqual(@as(u32, 64), modifierBit("super"));
    try std.testing.expectEqual(@as(u32, 0), modifierBit("shift"));
    try std.testing.expectEqual(@as(u32, 0), modifierBit("q"));
    try std.testing.expectEqual(keysym.Control_L, keysymForKey(.{ .id = "ctrl", .kind = .modifier }, false));
    try std.testing.expectEqual(keysym.Alt_L, keysymForKey(.{ .id = "alt", .kind = .modifier }, false));
    try std.testing.expectEqual(keysym.Super_L, keysymForKey(.{ .id = "super", .kind = .modifier }, false));
}

test "keymap compatibility include carries no stray semicolon" {
    // XKB include statements take no terminator; a stray ';' rejects the whole
    // map at the compositor (real-compositor OSK gate regression).
    const text = try keymapText(std.testing.allocator, &.{ 0x61, 0x62 });
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "include \"complete\" };") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "include \"complete\";") == null);
}

fn rowWeight(row: Row) f32 {
    var sum: f32 = 0;
    for (row) |key| sum += key.weight;
    return sum;
}

test "every row of every page totals ten width units" {
    for (&layouts) |*layout| {
        for (layout.rows) |row| try std.testing.expectApproxEqAbs(@as(f32, 10), rowWeight(row), 1e-4);
    }
    for (rows(.symbols, &layouts[0])) |row| try std.testing.expectApproxEqAbs(@as(f32, 10), rowWeight(row), 1e-4);
    for (rows(.emoji, &layouts[0])) |row| try std.testing.expectApproxEqAbs(@as(f32, 10), rowWeight(row), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 10), rowWeight(numberRow()), 1e-4);
}
test "layout tables mirror the mockup and find resolves ids" {
    const us = find("us").?;
    try std.testing.expectEqualStrings("English (US)", us.name);
    try std.testing.expectEqualStrings("de", find("de").?.id);
    try std.testing.expect(find("fr") == null);
    try std.testing.expectEqual(us.rows, rows(.letters, us));
    try std.testing.expectEqual(@as(usize, 4), us.rows.len);
    try std.testing.expectEqualStrings("q", us.rows[0][0].id);
    // Spacers are empty-id function keys carrying only a weight.
    try std.testing.expectEqualStrings("", us.rows[1][0].id);
    try std.testing.expectEqual(@as(f32, 0.5), us.rows[1][0].weight);
    try std.testing.expectEqual(@as(usize, 11), us.rows[1].len);
    const de = find("de").?;
    try std.testing.expectEqualStrings("ü", de.rows[0][10].id);
    try std.testing.expectEqualStrings("ä", de.rows[1][11].id);
    try std.testing.expectEqual(@as(f32, 0.27), de.rows[1][0].weight);
    try std.testing.expectEqual(@as(usize, 10), numberRow().len);
    try std.testing.expectEqualStrings("0", numberRow()[9].id);
    try std.testing.expectEqual(@as(usize, 5), rows(.symbols, us).len);
    try std.testing.expectEqual(@as(usize, 1), rows(.emoji, us).len);
    // Toggleable left modifiers sit on the letters and symbols bottom rows.
    try std.testing.expectEqualStrings("ctrl", us.rows[3][2].id);
    try std.testing.expectEqualStrings("alt", us.rows[3][3].id);
    try std.testing.expectEqualStrings("super", us.rows[3][4].id);
    try std.testing.expectEqualStrings("ctrl", rows(.symbols, us)[4][1].id);
    try std.testing.expectEqualStrings("super", rows(.symbols, us)[4][3].id);
}
test "shift latches once, double-taps to caps and releases" {
    var s: Shift = .{};
    try std.testing.expect(!s.upper());
    try std.testing.expect(!s.latched());
    s.tap(1000);
    try std.testing.expect(s.state == .once);
    try std.testing.expect(s.upper());
    try std.testing.expect(s.latched());
    s.consume();
    try std.testing.expect(s.state == .off);
    // 349 ms apart is a double tap; caps survives consume until tapped again.
    s.tap(2000);
    s.tap(2349);
    try std.testing.expect(s.state == .caps);
    s.consume();
    try std.testing.expect(s.state == .caps);
    s.tap(3000);
    try std.testing.expect(s.state == .off);
    // Exactly 350 ms is not a double tap: the latch simply releases.
    s.tap(4000);
    s.tap(4350);
    try std.testing.expect(s.state == .off);
    try std.testing.expectEqual(@as(i64, 4350), s.last_tap_ms);
}
test "codepoints map to Latin-1 passthrough or Unicode keysyms" {
    try std.testing.expectEqual(@as(u32, 0x61), keysymForCodepoint('a'));
    try std.testing.expectEqual(@as(u32, 0xe9), keysymForCodepoint('é'));
    try std.testing.expectEqual(@as(u32, 0x010020ac), keysymForCodepoint('€'));
    try std.testing.expectEqual(@as(u32, 0x0101f600), keysymForCodepoint('😀'));
}
test "keys resolve functional keysyms and uppercased letters" {
    try std.testing.expectEqual(@as(u32, 0xff0d), keysymForKey(.{ .id = "enter", .kind = .enter }, false));
    try std.testing.expectEqual(@as(u32, 0xff08), keysymForKey(.{ .id = "back", .kind = .function }, false));
    try std.testing.expectEqual(@as(u32, 0xff09), keysymForKey(.{ .id = "tab", .kind = .function }, false));
    try std.testing.expectEqual(@as(u32, 0xff1b), keysymForKey(.{ .id = "esc", .kind = .function }, false));
    try std.testing.expectEqual(@as(u32, 0xff51), keysymForKey(.{ .id = "left", .kind = .function }, false));
    try std.testing.expectEqual(@as(u32, 0xffe3), keysymForKey(.{ .id = "ctrl", .kind = .modifier }, false));
    try std.testing.expectEqual(@as(u32, 0xffe1), keysymForKey(.{ .id = "shift", .kind = .modifier }, false));
    try std.testing.expectEqual(@as(u32, 0x20), keysymForKey(.{ .id = "space", .kind = .space }, false));
    try std.testing.expectEqual(@as(u32, 0x61), keysymForKey(.{ .id = "a" }, false));
    try std.testing.expectEqual(@as(u32, 0x41), keysymForKey(.{ .id = "a" }, true));
    try std.testing.expectEqual(@as(u32, 0xfc), keysymForKey(.{ .id = "ü" }, false));
    try std.testing.expectEqual(@as(u32, 0xdc), keysymForKey(.{ .id = "ü" }, true));
    try std.testing.expectEqual(@as(u32, 0x2e), keysymForKey(.{ .id = "." }, true));
    try std.testing.expectEqual(@as(u32, 0), keysymForKey(.{ .id = "sym", .kind = .page }, false));
    try std.testing.expectEqual(@as(u32, 0), keysymForKey(sp(0.5), false));
    // An explicit keysym overrides derivation.
    try std.testing.expectEqual(@as(u32, 0xffe5), keysymForKey(.{ .id = "x", .keysym = 0xffe5 }, false));
}
test "accents follow the mockup map and are empty otherwise" {
    try std.testing.expectEqualStrings("à á â ä å æ", accentsFor("a"));
    try std.testing.expectEqualStrings("è é ê ë", accentsFor("e"));
    try std.testing.expectEqualStrings("ò ó ô ö ø œ", accentsFor("o"));
    try std.testing.expectEqualStrings("ß ś", accentsFor("s"));
    try std.testing.expectEqualStrings("ź ż", accentsFor("z"));
    try std.testing.expectEqualStrings("", accentsFor("q"));
    try std.testing.expectEqualStrings("", accentsFor(""));
}
test "keysym names use XKB names and harness hex for Unicode" {
    const alloc = std.testing.allocator;
    const ret = try keysymName(alloc, keysym.Return);
    defer alloc.free(ret);
    try std.testing.expectEqualStrings("Return", ret);
    const back = try keysymName(alloc, keysym.BackSpace);
    defer alloc.free(back);
    try std.testing.expectEqualStrings("BackSpace", back);
    const euro = try keysymName(alloc, 0x010020ac);
    defer alloc.free(euro);
    try std.testing.expectEqualStrings("0x10020ac", euro);
    const a = try keysymName(alloc, 0x61);
    defer alloc.free(a);
    try std.testing.expectEqualStrings("0x61", a);
}
test "keymap text mirrors the harness ONE_LEVEL shape with deduped symbols" {
    const alloc = std.testing.allocator;
    const text = try keymapText(alloc, &.{ 0x61, 0xff0d, 0x61, 0x010020ac });
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "ONE_LEVEL") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "minimum=8; maximum=255;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "name[Group1]=\"Pearl OSK\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<KC8> = 8;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<KC9> = 9;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<KC10> = 10;") != null);
    // The repeated 'a' was deduped, so no fourth keycode exists.
    try std.testing.expect(std.mem.indexOf(u8, text, "<KC11>") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "key <KC8> { type=\"ONE_LEVEL\", [ 0x61 ] };") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "key <KC9> { type=\"ONE_LEVEL\", [ Return ] };") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "key <KC10> { type=\"ONE_LEVEL\", [ 0x10020ac ] };") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "modifier_map Shift { <SHFT> };") != null);
    // The wire size counts the trailing NUL, exactly like the harness.
    try std.testing.expectEqual(@as(u8, 0), text[text.len - 1]);
    const empty = try keymapText(alloc, &.{});
    defer alloc.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "<KC8>") == null);
}
