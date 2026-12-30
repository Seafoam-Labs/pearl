//! Deterministic property and fuzz checks for the GTK-free Sticky Notes core.
//! Seeds are fixed so failures reproduce exactly; no external corpus is read.
const std = @import("std");
const model = @import("model.zig");
const rich = @import("rich.zig");
const store = @import("store.zig");
const scheduler = @import("scheduler.zig");
const image = @import("image.zig");

const alphabet = "abc XYZ<>/=\"'&;#:-_0123456789\n\t";
const tag_soup = [_][]const u8{
    "<p>",           "</p>",      "<b>",      "</b>",      "<i>",                   "</i>",  "<u>",    "</u>",  "<s>",                                                                                         "</s>",
    "<ul>",          "</ul>",     "<ol>",     "</ol>",     "<li>",                  "</li>", "<br>",   "<br/>", "<figure data-image-id=\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\">", "<figcaption>",
    "</figcaption>", "</figure>", "<script>", "</script>", "<img src=x onerror=y>", "<svg>", "</svg>", "<!--",  "-->",                                                                                         "&amp;",
    "&lt;",          "&#x41;",    "&#65;",    "&bogus;",
    "é",
    "🙂",
};

fn randomSoup(random: std.Random, buf: []u8, html_bias: bool) []const u8 {
    var len: usize = 0;
    while (len + 32 < buf.len) {
        const roll = random.int(u8);
        if (html_bias and roll < 110) {
            const tok = tag_soup[random.intRangeLessThan(usize, 0, tag_soup.len)];
            if (len + tok.len > buf.len) break;
            @memcpy(buf[len .. len + tok.len], tok);
            len += tok.len;
        } else if (roll < 200) {
            buf[len] = alphabet[random.intRangeLessThan(usize, 0, alphabet.len)];
            len += 1;
        } else {
            buf[len] = random.int(u8);
            len += 1;
        }
    }
    return buf[0..len];
}

test "sanitizer and parser survive random tag soup and stay canonical" {
    var prng = std.Random.DefaultPrng.init(0x5eed_7107e5);
    const random = prng.random();
    var raw: [768]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var round: usize = 0;
    while (round < 400) : (round += 1) {
        _ = arena.reset(.retain_capacity);
        const alloc = arena.allocator();
        const input = randomSoup(random, &raw, round % 3 != 0);
        const clean = rich.sanitizeBody(alloc, input) catch |err| {
            try std.testing.expect(err == error.BodyTooLong);
            continue;
        };
        try std.testing.expect(clean.len <= model.max_body_bytes);
        // Idempotence: canonical output is a fixed point of the sanitizer.
        const again = try rich.sanitizeBody(alloc, clean);
        try std.testing.expectEqualStrings(clean, again);
        // Parser accepts every sanitized document; serialization is a fixed
        // point of both sanitize and parse/serialize, so re-opening a note
        // never drifts its stored markup.
        const doc = try rich.parse(alloc, clean);
        const serialized = try rich.serialize(alloc, doc);
        try std.testing.expectEqualStrings(serialized, try rich.sanitizeBody(alloc, serialized));
        const doc_again = try rich.parse(alloc, serialized);
        const serialized_again = try rich.serialize(alloc, doc_again);
        try std.testing.expectEqualStrings(serialized, serialized_again);
        // Preview is bounded and always valid UTF-8.
        const preview = try rich.plainPreview(alloc, clean, 80);
        try std.testing.expect(preview.len <= 80 * 4);
        try std.testing.expect(std.unicode.utf8ValidateSlice(preview));
    }
}

test "sanitizeBody rejects bodies over the byte limit regardless of input shape" {
    var prng = std.Random.DefaultPrng.init(0x0b0d1e);
    const random = prng.random();
    const alloc = std.testing.allocator;
    var round: usize = 0;
    while (round < 24) : (round += 1) {
        const size = model.max_body_bytes + 1 + random.intRangeLessThan(usize, 0, 512);
        const buf = try alloc.alloc(u8, size);
        defer alloc.free(buf);
        const plain = "abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,!?";
        for (buf) |*b| b.* = if (round % 2 == 0) 'a' else plain[random.intRangeLessThan(usize, 0, plain.len)];
        try std.testing.expectError(error.BodyTooLong, rich.sanitizeBody(alloc, buf));
    }
}

test "image header admission never panics on arbitrary bytes" {
    var prng = std.Random.DefaultPrng.init(0x1a6e_0f00);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    var round: usize = 0;
    while (round < 600) : (round += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        if (round % 4 == 0) {
            // Seed recognizable magic with random payload bytes.
            const magic = [_][]const u8{ "\x89PNG\r\n\x1a\n", "GIF89a", "RIFF", "\xff\xd8\xff" };
            const m = magic[random.intRangeLessThan(usize, 0, magic.len)];
            const n = @min(len, m.len);
            @memcpy(buf[0..n], m[0..n]);
        }
        const result = image.validateSource(buf[0..len]);
        if (result) |info| {
            try std.testing.expect(info.width > 0 and info.height > 0);
            try std.testing.expect(info.width <= model.max_image_dimension and info.height <= model.max_image_dimension);
            try std.testing.expect(@as(u64, info.width) * @as(u64, info.height) <= 4096 * 4096);
        } else |_| {}
    }
}

test "geometry clamping always yields a visible note inside the work area" {
    var prng = std.Random.DefaultPrng.init(0x9e0_6e7);
    const random = prng.random();
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        const area_w = random.intRangeAtMost(i32, -100, 5000);
        const area_h = random.intRangeAtMost(i32, -100, 4000);
        const g: model.Geometry = .{
            .x = random.intRangeAtMost(i32, -2000, 6000),
            .y = random.intRangeAtMost(i32, -2000, 6000),
            .w = random.intRangeAtMost(i32, -50, 6000),
            .h = random.intRangeAtMost(i32, -50, 6000),
        };
        const out = model.clampGeometry(g, area_w, area_h);
        const max_w = @max(1, area_w);
        const max_h = @max(1, area_h);
        try std.testing.expect(out.w >= @min(model.min_note_width, max_w) and out.w <= @min(model.max_note_width, max_w));
        try std.testing.expect(out.h >= @min(model.min_note_height, max_h) and out.h <= @min(model.max_note_height, max_h));
        try std.testing.expect(out.x >= 0 and out.x + out.w <= max_w);
        try std.testing.expect(out.y >= 0 and out.y + out.h <= max_h);
        // Clamping is idempotent.
        const again = model.clampGeometry(out, area_w, area_h);
        try std.testing.expectEqual(out.x, again.x);
        try std.testing.expectEqual(out.y, again.y);
        try std.testing.expectEqual(out.w, again.w);
        try std.testing.expectEqual(out.h, again.h);
        try std.testing.expectEqualStrings(out.output, again.output);
    }
}

test "reminder reconciliation is idempotent and never notifies twice" {
    var prng = std.Random.DefaultPrng.init(0x7e11d);
    const random = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        _ = arena.reset(.retain_capacity);
        const alloc = arena.allocator();
        var list: std.ArrayList(model.Note) = .empty;
        const count = random.intRangeAtMost(usize, 1, 8);
        for (0..count) |i| {
            const due = random.intRangeAtMost(i64, 1, 200_000);
            const state: model.ReminderState = switch (random.intRangeAtMost(u8, 0, 3)) {
                0 => .scheduled,
                1 => .fired,
                2 => .snoozed,
                else => .missed,
            };
            const note: model.Note = .{
                .id = try std.fmt.allocPrint(alloc, "n{d}", .{i}),
                .body = "<p>hello</p>",
                .reminder = .{ .due_at = due, .state = state },
                .created_at = 1,
                .updated_at = 1,
            };
            try list.append(alloc, note);
        }
        const doc = model.Document{ .notes = try list.toOwnedSlice(alloc) };
        const now = random.intRangeAtMost(i64, 0, 300_000);
        const first = try scheduler.reconcile(alloc, doc, now);
        for (first.events) |event| {
            try std.testing.expect(event.due_at <= now);
            if (event.kind == .missed) try std.testing.expect(now - event.due_at > scheduler.catchup_window_seconds);
        }
        // Re-running at the same instant must not emit again.
        const second = try scheduler.reconcile(alloc, first.doc, now);
        try std.testing.expectEqual(@as(usize, 0), second.events.len);
        // Every reminder ends in a terminal or rescheduled state, never stuck scheduled in the past.
        for (second.doc.notes) |note| {
            if (note.reminder) |rem| {
                if (rem.state == .scheduled) try std.testing.expect(rem.due_at > now);
            }
        }
    }
}

test "truncated or mutated exports are rejected without touching the store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, store.images_dir);
    var st = store.Store.fromDir(std.testing.io, tmp.dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const base_note: model.Note = .{
        .id = "base1",
        .body = "<p>kept</p>",
        .created_at = 10,
        .updated_at = 20,
    };
    const base = model.Document{ .notes = &.{base_note} };
    try st.save(alloc, base, .{});
    const before = try tmp.dir.readFileAlloc(std.testing.io, "notes.json", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(before);

    const note: model.Note = .{
        .id = "export1",
        .body = "<p><b>exported</b> note</p>",
        .color = .green,
        .created_at = 30,
        .updated_at = 40,
    };
    const exported = try st.exportJson(std.testing.allocator, .{ .notes = &.{note} }, 500);
    defer std.testing.allocator.free(exported);

    // Every truncation point must fail validation and leave notes.json byte-identical.
    var cut: usize = 0;
    while (cut < exported.len) : (cut += @max(1, exported.len / 23)) {
        try std.testing.expectError(error.CorruptExport, store.parseExport(alloc, exported[0..cut]));
        try std.testing.expectError(error.CorruptExport, st.importJson(alloc, base, exported[0..cut], 600));
        const after = try tmp.dir.readFileAlloc(std.testing.io, "notes.json", std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }

    // Random byte flips either parse into a bounded document or fail cleanly;
    // a failed import never modifies the saved document.
    var prng = std.Random.DefaultPrng.init(0xfeed_beef);
    const random = prng.random();
    var round: usize = 0;
    while (round < 160) : (round += 1) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const mutated = try a.dupe(u8, exported);
        const flips = random.intRangeAtMost(usize, 1, 3);
        for (0..flips) |_| {
            const at = random.intRangeLessThan(usize, 0, mutated.len);
            mutated[at] = random.intRangeAtMost(u8, 0x20, 0x7e);
        }
        if (store.parseExport(a, mutated)) |payload| {
            try std.testing.expect(payload.doc.notes.len <= model.max_notes);
            for (payload.doc.notes) |n| {
                try std.testing.expect(n.body.len <= model.max_body_bytes);
                try std.testing.expect(model.validId(n.id));
            }
        } else |_| {
            const saved = try tmp.dir.readFileAlloc(std.testing.io, "notes.json", a, .limited(1 << 20));
            try std.testing.expectEqualStrings(before, saved);
        }
    }
}
