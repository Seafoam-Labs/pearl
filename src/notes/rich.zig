//! Constrained rich-text subset for notes.
//!
//! Stored bodies are a small, auditable HTML subset (paragraphs, inline
//! emphasis, bullet/numbered lists and image figures). The sanitizer is the
//! single gateway for load, paste, import and save; the editor works on the
//! parsed block/span form so it never embeds a browser or HTML renderer.
const std = @import("std");
const model = @import("model.zig");

pub const Flags = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    _pad: u4 = 0,

    pub fn eql(a: Flags, b: Flags) bool {
        return a.bold == b.bold and a.italic == b.italic and a.underline == b.underline and a.strike == b.strike;
    }
};

pub const BlockKind = enum { paragraph, bullet, number, image };

pub const Span = struct {
    text: []const u8 = "",
    flags: Flags = .{},
};

pub const Block = struct {
    kind: BlockKind = .paragraph,
    spans: []const Span = &.{},
    image_id: ?[]const u8 = null,
};

pub const RichDoc = struct {
    blocks: []const Block = &.{},
};

const allowed_tags = [_][]const u8{ "p", "div", "br", "b", "strong", "i", "em", "u", "s", "strike", "ul", "ol", "li", "figure", "figcaption", "span" };
const drop_with_content = [_][]const u8{ "script", "style", "iframe", "object", "svg", "math", "template", "noscript", "textarea", "title", "xmp" };

fn tagAllowed(name: []const u8) bool {
    for (allowed_tags) |tag| if (std.mem.eql(u8, tag, name)) return true;
    return false;
}

fn isVoid(name: []const u8) bool {
    return std.mem.eql(u8, name, "br");
}

fn isDropWithContent(name: []const u8) bool {
    for (drop_with_content) |tag| if (std.mem.eql(u8, tag, name)) return true;
    return false;
}

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    return true;
}

fn isBlockTag(name: []const u8) bool {
    return std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "div") or std.mem.eql(u8, name, "li") or
        std.mem.eql(u8, name, "ul") or std.mem.eql(u8, name, "ol") or std.mem.eql(u8, name, "figure") or
        std.mem.eql(u8, name, "figcaption") or std.mem.eql(u8, name, "br");
}

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Length of a syntactically valid character reference at `text[start] == '&'`,
/// including the trailing semicolon. Only references the subset can emit are
/// preserved; all others are escaped so they display literally.
fn validEntity(text: []const u8, start: usize) ?usize {
    const named = [_][]const u8{ "&amp;", "&lt;", "&gt;", "&quot;", "&apos;", "&nbsp;" };
    for (named) |entity| {
        if (std.mem.startsWith(u8, text[start..], entity)) return entity.len;
    }
    if (start + 2 >= text.len or text[start] != '&' or text[start + 1] != '#') return null;
    var i = start + 2;
    var hex = false;
    if (i < text.len and (text[i] == 'x' or text[i] == 'X')) {
        hex = true;
        i += 1;
    }
    const digits_start = i;
    var value: u32 = 0;
    var overflow = false;
    while (i < text.len and text[i] != ';') : (i += 1) {
        const digit = if (hex) hexValue(text[i]) else if (text[i] >= '0' and text[i] <= '9') text[i] - '0' else null;
        const d = digit orelse return null;
        const base: u32 = if (hex) 16 else 10;
        if (value > 0x10ffff / base) overflow = true;
        if (!overflow) value = value * base + d;
    }
    if (i == digits_start or i >= text.len or text[i] != ';' or overflow) return null;
    if (value == 0 or value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) return null;
    return i + 1 - start;
}

fn appendEscapedText(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8, limit: usize) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        switch (c) {
            '&' => {
                if (validEntity(text, i)) |len| {
                    if (out.items.len + len > limit) return error.BodyTooLong;
                    try out.appendSlice(alloc, text[i .. i + len]);
                    i += len;
                    continue;
                }
                try appendLimited(out, alloc, "&amp;", limit);
            },
            '<' => try appendLimited(out, alloc, "&lt;", limit),
            '>' => try appendLimited(out, alloc, "&gt;", limit),
            '\r' => {},
            '\n', '\t' => {
                if (out.items.len + 1 > limit) return error.BodyTooLong;
                try out.append(alloc, ' ');
            },
            0...8, 11, 12, 14...31, 127 => {},
            else => {
                // Keep every stored body well-formed UTF-8: valid sequences
                // pass through unchanged, stray bytes become U+FFFD.
                if (c < 0x80) {
                    if (out.items.len + 1 > limit) return error.BodyTooLong;
                    try out.append(alloc, c);
                } else {
                    const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
                        try appendLimited(out, alloc, "\u{FFFD}", limit);
                        i += 1;
                        continue;
                    };
                    if (i + seq_len > text.len) {
                        try appendLimited(out, alloc, "\u{FFFD}", limit);
                        i += 1;
                        continue;
                    }
                    const seq = text[i .. i + seq_len];
                    if (std.unicode.utf8Decode(seq)) |_| {
                        if (out.items.len + seq.len > limit) return error.BodyTooLong;
                        try out.appendSlice(alloc, seq);
                        i += seq_len;
                        continue;
                    } else |_| {
                        try appendLimited(out, alloc, "\u{FFFD}", limit);
                        i += 1;
                        continue;
                    }
                }
            },
        }
        i += 1;
    }
}

fn appendLimited(out: *std.ArrayList(u8), alloc: std.mem.Allocator, bytes: []const u8, limit: usize) !void {
    if (out.items.len + bytes.len > limit) return error.BodyTooLong;
    try out.appendSlice(alloc, bytes);
}

const Tag = struct {
    closing: bool = false,
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,
    self_closing: bool = false,
    image_id: ?[]const u8 = null,

    fn name(self: *const Tag) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

fn findTagEnd(input: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    var i = start;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return i;
        }
    }
    return null;
}

fn parseTag(raw: []const u8) ?Tag {
    var tag: Tag = .{};
    var i: usize = 0;
    while (i < raw.len and std.ascii.isWhitespace(raw[i])) : (i += 1) {}
    if (i < raw.len and raw[i] == '/') {
        tag.closing = true;
        i += 1;
    }
    while (i < raw.len and std.ascii.isWhitespace(raw[i])) : (i += 1) {}
    const name_start = i;
    while (i < raw.len and (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '-' or raw[i] == '_')) : (i += 1) {}
    if (i == name_start) return null;
    const raw_name = raw[name_start..i];
    const len = @min(raw_name.len, tag.name_buf.len);
    for (raw_name[0..len], 0..) |c, j| tag.name_buf[j] = std.ascii.toLower(c);
    tag.name_len = len;
    if (tag.closing) return tag;
    // Attributes: only data-image-id on figure matters; every other attribute
    // (including event handlers, style, class and href) is dropped.
    while (i < raw.len) {
        while (i < raw.len and (std.ascii.isWhitespace(raw[i]) or raw[i] == '/')) : (i += 1) {
            if (raw[i] == '/') tag.self_closing = true;
        }
        if (i >= raw.len) break;
        const attr_start = i;
        while (i < raw.len and !std.ascii.isWhitespace(raw[i]) and raw[i] != '=' and raw[i] != '/') : (i += 1) {}
        const attr_name = raw[attr_start..i];
        while (i < raw.len and std.ascii.isWhitespace(raw[i])) : (i += 1) {}
        var value: []const u8 = "";
        if (i < raw.len and raw[i] == '=') {
            i += 1;
            while (i < raw.len and std.ascii.isWhitespace(raw[i])) : (i += 1) {}
            if (i < raw.len and (raw[i] == '"' or raw[i] == '\'')) {
                const quote = raw[i];
                i += 1;
                const value_start = i;
                while (i < raw.len and raw[i] != quote) : (i += 1) {}
                value = raw[value_start..i];
                if (i < raw.len) i += 1;
            } else {
                const value_start = i;
                while (i < raw.len and !std.ascii.isWhitespace(raw[i]) and raw[i] != '>') : (i += 1) {}
                value = raw[value_start..i];
            }
        }
        if (std.mem.eql(u8, tag.name(), "figure") and asciiEqlIgnoreCase(attr_name, "data-image-id") and model.validImageId(value)) {
            tag.image_id = value;
        }
    }
    return tag;
}

fn skipDroppedContent(input: []const u8, start: usize, name: []const u8) usize {
    var i = start;
    while (i < input.len) {
        const lt = std.mem.indexOfScalarPos(u8, input, i, '<') orelse return input.len;
        if (lt + 2 + name.len <= input.len and input[lt + 1] == '/') {
            var j = lt + 2;
            while (j < input.len and std.ascii.isWhitespace(input[j])) : (j += 1) {}
            if (j + name.len <= input.len and asciiEqlIgnoreCase(input[j .. j + name.len], name)) {
                const end = findTagEnd(input, j + name.len) orelse return input.len;
                return end + 1;
            }
        }
        i = lt + 1;
    }
    return input.len;
}

/// Sanitize a stored/pasted/imported body to the allowlisted subset.
pub fn sanitizeBody(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    return sanitizeBodyLimit(alloc, input, model.max_body_bytes);
}

pub fn sanitizeBodyLimit(alloc: std.mem.Allocator, input: []const u8, limit: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var stack: [32][]const u8 = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const lt = std.mem.indexOfScalarPos(u8, input, i, '<') orelse input.len;
        if (lt > i) try appendEscapedText(&out, alloc, input[i..lt], limit);
        if (lt == input.len) break;
        i = lt;
        if (std.mem.startsWith(u8, input[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, input, i + 4, "-->") orelse break;
            i = end + 3;
            continue;
        }
        if (i + 1 < input.len and (input[i + 1] == '!' or input[i + 1] == '?')) {
            const end = findTagEnd(input, i + 1) orelse break;
            i = end + 1;
            continue;
        }
        const end = findTagEnd(input, i + 1) orelse {
            try appendLimited(&out, alloc, "&lt;", limit);
            i += 1;
            continue;
        };
        const tag = parseTag(input[i + 1 .. end]) orelse {
            i = end + 1;
            continue;
        };
        i = end + 1;
        const name = tag.name();
        if (isDropWithContent(name)) {
            if (!tag.closing and !tag.self_closing) i = skipDroppedContent(input, i, name);
            continue;
        }
        if (!tagAllowed(name)) continue;
        if (std.mem.eql(u8, name, "figure") and (tag.closing == false and tag.image_id == null)) continue;
        if (tag.closing) {
            if (isVoid(name)) continue;
            // Close the nearest matching open element, auto-closing anything
            // left open inside it so malformed input can never escape its nest.
            var found: ?usize = null;
            var probe = depth;
            while (probe > 0) {
                probe -= 1;
                if (std.mem.eql(u8, stack[probe], name)) {
                    found = probe;
                    break;
                }
            }
            const target = found orelse continue;
            while (depth > target) {
                depth -= 1;
                try appendLimited(&out, alloc, "</", limit);
                try appendLimited(&out, alloc, stack[depth], limit);
                try appendLimited(&out, alloc, ">", limit);
            }
            continue;
        }
        try appendLimited(&out, alloc, "<", limit);
        try appendLimited(&out, alloc, name, limit);
        if (tag.image_id) |id| {
            try appendLimited(&out, alloc, " data-image-id=\"", limit);
            try appendLimited(&out, alloc, id, limit);
            try appendLimited(&out, alloc, "\"", limit);
        }
        try appendLimited(&out, alloc, ">", limit);
        // Canonicalize an allowed self-closing non-void tag (`<b/>`) to an
        // explicit empty pair so re-sanitizing the output is a no-op.
        if (tag.self_closing and !isVoid(name)) {
            try appendLimited(&out, alloc, "</", limit);
            try appendLimited(&out, alloc, name, limit);
            try appendLimited(&out, alloc, ">", limit);
        }
        if (!isVoid(name) and !tag.self_closing and depth < stack.len) {
            stack[depth] = if (std.mem.eql(u8, name, "strong")) "strong" else if (std.mem.eql(u8, name, "em")) "em" else if (std.mem.eql(u8, name, "strike")) "strike" else if (std.mem.eql(u8, name, "div")) "div" else if (std.mem.eql(u8, name, "ul")) "ul" else if (std.mem.eql(u8, name, "ol")) "ol" else if (std.mem.eql(u8, name, "li")) "li" else if (std.mem.eql(u8, name, "p")) "p" else if (std.mem.eql(u8, name, "b")) "b" else if (std.mem.eql(u8, name, "i")) "i" else if (std.mem.eql(u8, name, "u")) "u" else if (std.mem.eql(u8, name, "s")) "s" else if (std.mem.eql(u8, name, "figure")) "figure" else if (std.mem.eql(u8, name, "figcaption")) "figcaption" else "span";
            depth += 1;
        }
    }
    while (depth > 0) {
        depth -= 1;
        try appendLimited(&out, alloc, "</", limit);
        try appendLimited(&out, alloc, stack[depth], limit);
        try appendLimited(&out, alloc, ">", limit);
    }
    return out.toOwnedSlice(alloc);
}

fn decodeEntity(alloc: std.mem.Allocator, text: []const u8, start: usize) !?struct { bytes: []const u8, len: usize } {
    const len = validEntity(text, start) orelse return null;
    const entity = text[start .. start + len];
    if (std.mem.eql(u8, entity, "&amp;")) return .{ .bytes = "&", .len = len };
    if (std.mem.eql(u8, entity, "&lt;")) return .{ .bytes = "<", .len = len };
    if (std.mem.eql(u8, entity, "&gt;")) return .{ .bytes = ">", .len = len };
    if (std.mem.eql(u8, entity, "&quot;")) return .{ .bytes = "\"", .len = len };
    if (std.mem.eql(u8, entity, "&apos;")) return .{ .bytes = "'", .len = len };
    if (std.mem.eql(u8, entity, "&nbsp;")) return .{ .bytes = " ", .len = len };
    // Numeric reference: decode to UTF-8 in the caller arena.
    var i: usize = start + 2;
    const hex = i < text.len and (text[i] == 'x' or text[i] == 'X');
    if (hex) i += 1;
    var value: u32 = 0;
    while (i < start + len - 1) : (i += 1) {
        const d = if (hex) hexValue(text[i]).? else text[i] - '0';
        value = value * (if (hex) @as(u32, 16) else 10) + d;
    }
    // Drop numeric references to NUL, C0/C1 controls and DEL so decoded
    // text never reintroduces bytes the sanitizer strips from raw input.
    if (value == 0 or value == 0x7f or (value < 0x20 and value != '\t' and value != '\n' and value != '\r') or (value >= 0x80 and value <= 0x9f)) return .{ .bytes = "", .len = len };
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(value), &buf) catch return .{ .bytes = "", .len = len };
    return .{ .bytes = try alloc.dupe(u8, buf[0..n]), .len = len };
}

fn spanFlags(bold: usize, italic: usize, underline: usize, strike: usize) Flags {
    return .{ .bold = bold > 0, .italic = italic > 0, .underline = underline > 0, .strike = strike > 0 };
}

/// Parse a body into blocks and styled spans. Input is sanitized first, so
/// callers may pass stored, pasted or imported text alike.
pub fn parse(alloc: std.mem.Allocator, html: []const u8) !RichDoc {
    const clean = try sanitizeBody(alloc, html);
    defer alloc.free(clean);
    var blocks: std.ArrayList(Block) = .empty;
    errdefer blocks.deinit(alloc);
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(alloc);
    var kind: BlockKind = .paragraph;
    var lists: [8]BlockKind = undefined;
    var list_depth: usize = 0;
    var bold: usize = 0;
    var italic: usize = 0;
    var underline: usize = 0;
    var strike: usize = 0;

    const Ctx = struct {
        alloc: std.mem.Allocator,
        blocks: *std.ArrayList(Block),
        spans: *std.ArrayList(Span),
        kind: *BlockKind,
        fn flush(ctx: @This()) !void {
            if (ctx.spans.items.len == 0) {
                if (ctx.kind.* == .paragraph) return;
            }
            var total: usize = 0;
            for (ctx.spans.items) |span| total += span.text.len;
            const text_buf = try ctx.alloc.alloc(u8, total);
            var at: usize = 0;
            for (ctx.spans.items) |span| {
                @memcpy(text_buf[at .. at + span.text.len], span.text);
                at += span.text.len;
            }
            var merged: std.ArrayList(Span) = .empty;
            var cursor: usize = 0;
            for (ctx.spans.items) |span| {
                const piece = text_buf[cursor .. cursor + span.text.len];
                cursor += span.text.len;
                if (piece.len == 0) continue;
                try merged.append(ctx.alloc, .{ .text = piece, .flags = span.flags });
            }
            if (merged.items.len > 0 or ctx.kind.* != .paragraph) {
                try ctx.blocks.append(ctx.alloc, .{ .kind = ctx.kind.*, .spans = try merged.toOwnedSlice(ctx.alloc) });
            }
            ctx.spans.clearRetainingCapacity();
            ctx.kind.* = .paragraph;
        }
    };
    const ctx: Ctx = .{ .alloc = alloc, .blocks = &blocks, .spans = &spans, .kind = &kind };

    var i: usize = 0;
    while (i < clean.len) {
        const lt = std.mem.indexOfScalarPos(u8, clean, i, '<') orelse clean.len;
        if (lt > i) {
            const text = clean[i..lt];
            var j: usize = 0;
            var buf = try alloc.alloc(u8, text.len);
            var used: usize = 0;
            j = 0;
            while (j < text.len) {
                if (text[j] == '&') {
                    if (try decodeEntity(alloc, text, j)) |decoded| {
                        if (decoded.bytes.len + used <= buf.len) {
                            @memcpy(buf[used .. used + decoded.bytes.len], decoded.bytes);
                            used += decoded.bytes.len;
                        }
                        j += decoded.len;
                        continue;
                    }
                }
                if (used == buf.len) break;
                buf[used] = text[j];
                used += 1;
                j += 1;
            }
            const decoded_text = try alloc.dupe(u8, buf[0..used]);
            alloc.free(buf);
            if (decoded_text.len > 0) {
                const flags = spanFlags(bold, italic, underline, strike);
                if (spans.items.len > 0 and spans.items[spans.items.len - 1].flags.eql(flags)) {
                    const previous = spans.items[spans.items.len - 1].text;
                    const merged = try std.mem.concat(alloc, u8, &.{ previous, decoded_text });
                    spans.items[spans.items.len - 1].text = merged;
                } else {
                    try spans.append(alloc, .{ .text = decoded_text, .flags = flags });
                }
            }
        }
        if (lt == clean.len) break;
        const gt = std.mem.indexOfScalarPos(u8, clean, lt, '>') orelse break;
        const tag = parseTag(clean[lt + 1 .. gt]) orelse {
            i = gt + 1;
            continue;
        };
        i = gt + 1;
        const name = tag.name();
        if (tag.closing) {
            if (std.mem.eql(u8, name, "b") or std.mem.eql(u8, name, "strong")) bold -|= 1 else if (std.mem.eql(u8, name, "i") or std.mem.eql(u8, name, "em")) italic -|= 1 else if (std.mem.eql(u8, name, "u")) underline -|= 1 else if (std.mem.eql(u8, name, "s") or std.mem.eql(u8, name, "strike")) strike -|= 1 else if (std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "div") or std.mem.eql(u8, name, "li") or std.mem.eql(u8, name, "figcaption")) try ctx.flush() else if (std.mem.eql(u8, name, "ul") or std.mem.eql(u8, name, "ol")) {
                if (list_depth > 0) list_depth -= 1;
                try ctx.flush();
            } else if (std.mem.eql(u8, name, "figure")) {
                try ctx.flush();
            }
            continue;
        }
        if (std.mem.eql(u8, name, "b") or std.mem.eql(u8, name, "strong")) bold += 1 else if (std.mem.eql(u8, name, "i") or std.mem.eql(u8, name, "em")) italic += 1 else if (std.mem.eql(u8, name, "u")) underline += 1 else if (std.mem.eql(u8, name, "s") or std.mem.eql(u8, name, "strike")) strike += 1 else if (std.mem.eql(u8, name, "br")) {
            try spans.append(alloc, .{ .text = "\n", .flags = spanFlags(bold, italic, underline, strike) });
        } else if (std.mem.eql(u8, name, "p") or std.mem.eql(u8, name, "div") or std.mem.eql(u8, name, "figcaption")) {
            try ctx.flush();
        } else if (std.mem.eql(u8, name, "ul") or std.mem.eql(u8, name, "ol")) {
            try ctx.flush();
            if (list_depth < lists.len) {
                lists[list_depth] = if (std.mem.eql(u8, name, "ol")) .number else .bullet;
                list_depth += 1;
            }
        } else if (std.mem.eql(u8, name, "li")) {
            try ctx.flush();
            kind = if (list_depth > 0) lists[list_depth - 1] else .bullet;
        } else if (std.mem.eql(u8, name, "figure")) {
            try ctx.flush();
            if (tag.image_id) |id| {
                const owned = try alloc.dupe(u8, id);
                try blocks.append(alloc, .{ .kind = .image, .spans = &.{.{ .text = "" }}, .image_id = owned });
            }
        }
    }
    try ctx.flush();
    return .{ .blocks = try blocks.toOwnedSlice(alloc) };
}

fn appendEscaped(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(alloc, "&amp;"),
        '<' => try out.appendSlice(alloc, "&lt;"),
        '>' => try out.appendSlice(alloc, "&gt;"),
        else => try out.append(alloc, c),
    };
}

fn appendSpans(out: *std.ArrayList(u8), alloc: std.mem.Allocator, spans: []const Span) !void {
    for (spans) |span| {
        if (span.text.len == 0) continue;
        if (span.flags.bold) try out.appendSlice(alloc, "<b>");
        if (span.flags.italic) try out.appendSlice(alloc, "<i>");
        if (span.flags.underline) try out.appendSlice(alloc, "<u>");
        if (span.flags.strike) try out.appendSlice(alloc, "<s>");
        var start: usize = 0;
        while (start <= span.text.len) {
            const newline = std.mem.indexOfScalarPos(u8, span.text, start, '\n');
            const end = newline orelse span.text.len;
            try appendEscaped(out, alloc, span.text[start..end]);
            if (newline == null) break;
            try out.appendSlice(alloc, "<br>");
            start = end + 1;
        }
        if (span.flags.strike) try out.appendSlice(alloc, "</s>");
        if (span.flags.underline) try out.appendSlice(alloc, "</u>");
        if (span.flags.italic) try out.appendSlice(alloc, "</i>");
        if (span.flags.bold) try out.appendSlice(alloc, "</b>");
    }
}

/// Serialize blocks to the allowlisted HTML subset.
pub fn serialize(alloc: std.mem.Allocator, doc: RichDoc) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < doc.blocks.len) {
        const block = doc.blocks[i];
        switch (block.kind) {
            .paragraph => {
                try out.appendSlice(alloc, "<p>");
                try appendSpans(&out, alloc, block.spans);
                try out.appendSlice(alloc, "</p>");
                i += 1;
            },
            .bullet, .number => {
                const tag = if (block.kind == .bullet) "ul" else "ol";
                try out.appendSlice(alloc, "<");
                try out.appendSlice(alloc, tag);
                try out.appendSlice(alloc, ">");
                while (i < doc.blocks.len and doc.blocks[i].kind == block.kind) : (i += 1) {
                    try out.appendSlice(alloc, "<li>");
                    try appendSpans(&out, alloc, doc.blocks[i].spans);
                    try out.appendSlice(alloc, "</li>");
                }
                try out.appendSlice(alloc, "</");
                try out.appendSlice(alloc, tag);
                try out.appendSlice(alloc, ">");
            },
            .image => {
                if (block.image_id) |id| {
                    try out.appendSlice(alloc, "<figure data-image-id=\"");
                    try out.appendSlice(alloc, id);
                    try out.appendSlice(alloc, "\">");
                    try appendSpans(&out, alloc, block.spans);
                    try out.appendSlice(alloc, "</figure>");
                }
                i += 1;
            },
        }
        if (out.items.len > model.max_body_bytes) return error.BodyTooLong;
    }
    if (out.items.len > model.max_body_bytes) return error.BodyTooLong;
    return out.toOwnedSlice(alloc);
}

/// Parse and re-serialize a body while dropping image figures whose ids are
/// not in `images`. This runs on load, save, paste and import so a body can
/// never reference a blob that the note does not list.
pub fn filterImages(alloc: std.mem.Allocator, html: []const u8, images: []const model.ImageRef) ![]const u8 {
    const doc = try parse(alloc, html);
    var kept: std.ArrayList(Block) = .empty;
    for (doc.blocks) |block| {
        if (block.kind == .image) {
            const id = block.image_id orelse continue;
            var found = false;
            for (images) |image| if (std.mem.eql(u8, image.id, id)) {
                found = true;
                break;
            };
            if (!found) continue;
        }
        try kept.append(alloc, block);
    }
    return serialize(alloc, .{ .blocks = kept.items });
}

/// First-line plain-text preview for cards, titles and reminder bodies.
pub fn plainPreview(alloc: std.mem.Allocator, html: []const u8, limit: usize) ![]const u8 {
    if (limit == 0) return alloc.dupe(u8, "");
    const clean = try sanitizeBody(alloc, html);
    defer alloc.free(clean);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var pending_space = false;
    var i: usize = 0;
    while (i < clean.len and out.items.len < limit) {
        const c = clean[i];
        if (c == '<') {
            const gt = std.mem.indexOfScalarPos(u8, clean, i, '>') orelse break;
            const tag = parseTag(clean[i + 1 .. gt]) orelse {
                i = gt + 1;
                continue;
            };
            if (isBlockTag(tag.name())) pending_space = out.items.len > 0;
            i = gt + 1;
            continue;
        }
        if (c == '&') {
            if (try decodeEntity(alloc, clean, i)) |decoded| {
                for (decoded.bytes) |b| {
                    if (std.ascii.isWhitespace(b)) {
                        if (out.items.len > 0) pending_space = true;
                        continue;
                    }
                    if (pending_space and out.items.len < limit) {
                        try out.append(alloc, ' ');
                        pending_space = false;
                    }
                    if (out.items.len >= limit) break;
                    try out.append(alloc, b);
                }
                i += decoded.len;
                continue;
            }
        }
        if (std.ascii.isWhitespace(c)) {
            if (out.items.len > 0) pending_space = true;
        } else {
            if (pending_space and out.items.len < limit) {
                try out.append(alloc, ' ');
                pending_space = false;
            }
            if (out.items.len < limit) try out.append(alloc, c);
        }
        i += 1;
    }
    if (out.items.len > limit) out.items.len = limit;
    while (out.items.len > 0 and std.ascii.isWhitespace(out.items[out.items.len - 1])) out.items.len -= 1;
    // Never cut in the middle of a UTF-8 sequence: walk back to the last lead
    // byte and drop an incomplete trailing sequence.
    var floor = out.items.len;
    while (floor > 0 and (out.items[floor - 1] & 0xc0) == 0x80) floor -= 1;
    if (floor > 0) {
        const lead = out.items[floor - 1];
        const need: usize = if (lead < 0x80) 1 else if ((lead & 0xe0) == 0xc0) 2 else if ((lead & 0xf0) == 0xe0) 3 else if ((lead & 0xf8) == 0xf0) 4 else 1;
        if (out.items.len - (floor - 1) < need) out.items.len = floor - 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Convenience constructor for a single paragraph of plain text.
pub fn plainDocument(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    errdefer escaped.deinit(alloc);
    try escaped.appendSlice(alloc, "<p>");
    for (text) |c| switch (c) {
        '&' => try escaped.appendSlice(alloc, "&amp;"),
        '<' => try escaped.appendSlice(alloc, "&lt;"),
        '>' => try escaped.appendSlice(alloc, "&gt;"),
        '\n' => try escaped.appendSlice(alloc, "<br>"),
        else => try escaped.append(alloc, c),
    };
    try escaped.appendSlice(alloc, "</p>");
    if (escaped.items.len > model.max_body_bytes) return error.BodyTooLong;
    return escaped.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "rich text round-trips every allowed construct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source = "<p><b>Bold</b> <i>italic</i> <u>under</u> <s>strike</s><br>next line</p><ul><li>one</li><li><strong>two</strong></li></ul><ol><li>first</li><li>second</li></ol>";
    const clean = try sanitizeBody(alloc, source);
    try std.testing.expectEqualStrings(source, clean);
    const doc = try parse(alloc, source);
    try std.testing.expectEqual(@as(usize, 5), doc.blocks.len);
    try std.testing.expectEqual(BlockKind.paragraph, doc.blocks[0].kind);
    var seen_bold = false;
    var seen_italic = false;
    var seen_underline = false;
    var seen_strike = false;
    for (doc.blocks[0].spans) |span| {
        if (std.mem.eql(u8, span.text, "Bold")) seen_bold = span.flags.bold;
        if (std.mem.eql(u8, span.text, "italic")) seen_italic = span.flags.italic;
        if (std.mem.eql(u8, span.text, "under")) seen_underline = span.flags.underline;
        if (std.mem.eql(u8, span.text, "strike")) seen_strike = span.flags.strike;
    }
    try std.testing.expect(seen_bold and seen_italic and seen_underline and seen_strike);
    try std.testing.expectEqual(BlockKind.bullet, doc.blocks[1].kind);
    try std.testing.expectEqual(BlockKind.bullet, doc.blocks[2].kind);
    try std.testing.expectEqual(BlockKind.number, doc.blocks[3].kind);
    try std.testing.expectEqual(BlockKind.number, doc.blocks[4].kind);
    const reserialized = try serialize(alloc, doc);
    try std.testing.expectEqualStrings("<p><b>Bold</b> <i>italic</i> <u>under</u> <s>strike</s><br>next line</p><ul><li>one</li><li><b>two</b></li></ul><ol><li>first</li><li>second</li></ol>", reserialized);
    // Plain preview flattens blocks and strips markup.
    try std.testing.expectEqualStrings("Bold italic under strike next line one two first second", try plainPreview(alloc, source, 200));
}

test "sanitizer drops dangerous markup and unwraps allowed text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const corpus = [_][]const u8{
        "<script>alert(1)</script><p>safe</p>",
        "<SCRIPT SRC=//evil>x</SCRIPT><p>safe</p>",
        "<style>body{display:none}</style><p>safe</p>",
        "<iframe src='https://evil'>fallback</iframe><p>safe</p>",
        "<object data=x><param name=a></object><p>safe</p>",
        "<embed src=x><p>safe</p>",
        "<svg><script>alert(1)</script></svg><p>safe</p>",
        "<math><mi>x</mi></math><p>safe</p>",
        "<template><b>x</b></template><p>safe</p>",
        "<!-- comment --><?php evil ?><p>safe</p>",
    };
    for (corpus) |input| {
        const clean = try sanitizeBody(alloc, input);
        try std.testing.expectEqualStrings("<p>safe</p>", clean);
    }
    const cases = [_]struct { input: []const u8, forbidden: []const u8, expected: []const u8 }{
        .{ .input = "<img src=x onerror=alert(1)><p>safe</p>", .forbidden = "img", .expected = "<p>safe</p>" },
        .{ .input = "<p onclick=\"alert(1)\" style=\"color:red\" class=\"x\">safe</p>", .forbidden = "onclick", .expected = "<p>safe</p>" },
        .{ .input = "<a href=\"javascript:alert(1)\">click</a>", .forbidden = "href", .expected = "click" },
        .{ .input = "<div><span style=\"x\" data-image-id=\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\">text</span></div>", .forbidden = "data-image-id", .expected = "<div><span>text</span></div>" },
        .{ .input = "<p>a</p>&lt;script&gt;", .forbidden = "<script>", .expected = "<p>a</p>&lt;script&gt;" },
        .{ .input = "<p title=\"x\">a\x00b</p>", .forbidden = "\x00", .expected = "<p>ab</p>" },
        .{ .input = "<b><i>x</b></i>", .forbidden = "i>x</i>", .expected = "<b><i>x</i></b>" },
    };
    for (cases) |case| {
        const clean = try sanitizeBody(alloc, case.input);
        try std.testing.expectEqualStrings(case.expected, clean);
        try std.testing.expect(std.mem.indexOf(u8, clean, case.forbidden) == null or std.mem.indexOf(u8, clean, case.expected) != null);
        // Sanitizing twice is stable.
        try std.testing.expectEqualStrings(clean, try sanitizeBody(alloc, clean));
    }
}

test "figure image ids are allowlisted and filtered against the note" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const good = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const bad = "zzzz";
    try std.testing.expect(model.validImageId(good));
    try std.testing.expect(!model.validImageId(bad));
    const input = "<p>before</p><figure data-image-id=\"" ++ good ++ "\"><figcaption>caption</figcaption></figure><figure data-image-id=\"" ++ bad ++ "\"></figure>";
    const clean = try sanitizeBody(alloc, input);
    try std.testing.expect(std.mem.indexOf(u8, clean, bad) == null);
    try std.testing.expect(std.mem.indexOf(u8, clean, good) != null);
    const images = [_]model.ImageRef{.{ .id = good }};
    const filtered = try filterImages(alloc, clean, &images);
    try std.testing.expect(std.mem.indexOf(u8, filtered, good) != null);
    const none = try filterImages(alloc, clean, &.{});
    try std.testing.expect(std.mem.indexOf(u8, none, "data-image-id") == null);
    try std.testing.expect(std.mem.indexOf(u8, none, "before") != null);
}

test "plain preview handles entities, whitespace and UTF-8 boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const html = "<p>Hello&nbsp;&amp;&nbsp;welcome<br>to <b>notes</b></p><p>Second &lt;line&gt; &#x1F600;</p>";
    try std.testing.expectEqualStrings("Hello & welcome to notes Second <line> 😀", try plainPreview(alloc, html, 100));
    // A byte limit never splits a multi-byte sequence.
    const truncated = try plainPreview(alloc, "<p>ab😀cd</p>", 4);
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated));
    try std.testing.expectEqualStrings("ab", truncated);
    try std.testing.expectEqualStrings("", try plainPreview(alloc, html, 0));
    const escaped = try plainDocument(alloc, "a < b & c\nnext");
    try std.testing.expectEqualStrings("<p>a &lt; b &amp; c<br>next</p>", escaped);
}

test "sanitizer rejects oversized bodies and preserves numeric references safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const huge = try alloc.alloc(u8, model.max_body_bytes + 10);
    @memset(huge, 'a');
    try std.testing.expectError(error.BodyTooLong, sanitizeBody(alloc, huge));
    try std.testing.expectError(error.BodyTooLong, sanitizeBodyLimit(alloc, "<p>x</p>", 3));
    const refs = try sanitizeBody(alloc, "<p>&#60;script&#62; &#38; &bogus; &amp;</p>");
    try std.testing.expectEqualStrings("<p>&#60;script&#62; &#38; &amp;bogus; &amp;</p>", refs);
    const parsed = try parse(alloc, refs);
    const out = try serialize(alloc, parsed);
    try std.testing.expect(std.mem.indexOf(u8, out, "<script>") == null);
    try std.testing.expectEqualStrings("<p>&lt;script&gt; &amp; &amp;bogus; &amp;</p>", out);
}
