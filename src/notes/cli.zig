//! Pure `pearl-notes` argument parsing and offline store commands.
//!
//! GTK-free so it runs in the ordinary pure test root. `app.zig` calls this
//! when no shell notes service is reachable; when a shell is running, the
//! mutation verbs are forwarded to the service over the session socket first.
const std = @import("std");
const model = @import("model.zig");
const rich = @import("rich.zig");
const store = @import("store.zig");
const core_mod = @import("service_core.zig");
const scheduler = @import("scheduler.zig");

pub const version = "0.1.0";

pub const usage_text =
    \\Usage: pearl-notes <command> [options]
    \\
    \\Commands:
    \\  list [--json]                 List notes (read-only snapshot)
    \\  new [TEXT] [--color C]        Create a note and print its id
    \\      [--output OUTPUT] [--json]
    \\  open [ID]                     Open the notes board, optionally on a note
    \\  export [FILE] [--json]        Export all notes and images; stdout when FILE is omitted
    \\  import FILE [--json]          Validate and merge an export
    \\  --board                       Open the notes board (single instance)
    \\  version | help
    \\
    \\Options:
    \\  --store PATH                  Use PATH instead of $XDG_DATA_HOME/pearl/notes
    \\  --color C                     yellow, pink, green, blue, purple, peach or slate
    \\  --output OUTPUT               Output connector recorded on a new note
    \\  --file PATH                   Alias for FILE on export/import
    \\  --json                        Machine-readable output
    \\
;

pub const NewOptions = struct {
    text: ?[]const u8 = null,
    color: model.Color = .yellow,
    output: []const u8 = "",
    json: bool = false,
    store_path: ?[]const u8 = null,
};

pub const Command = union(enum) {
    help,
    version,
    list: struct { json: bool = false, store_path: ?[]const u8 = null },
    new: NewOptions,
    open: struct { id: ?[]const u8 = null, store_path: ?[]const u8 = null },
    export_: struct { path: ?[]const u8 = null, json: bool = false, store_path: ?[]const u8 = null },
    import_: struct { path: []const u8, json: bool = false, store_path: ?[]const u8 = null },
    board: struct { store_path: ?[]const u8 = null },
};

pub const ParseError = error{
    MissingCommand,
    UnknownCommand,
    UnknownOption,
    MissingValue,
    UnexpectedArgument,
    InvalidColor,
    MissingFile,
    StorePathTooLong,
};

pub fn parse(alloc: std.mem.Allocator, args: []const []const u8) ParseError!Command {
    if (args.len == 0) return error.MissingCommand;
    var store_path: ?[]const u8 = null;
    var json = false;
    var color: model.Color = .yellow;
    var output: []const u8 = "";
    var path: ?[]const u8 = null;
    // Callers pass a short argv; cap collected tokens on the stack. The first
    // positional is the command, so global options may also precede it.
    var pos_buf: [65][]const u8 = undefined;
    var token_len: usize = 0;
    var literal = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (!literal and std.mem.eql(u8, arg, "--")) {
            literal = true;
            continue;
        }
        if (!literal and std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            if (std.mem.eql(u8, arg, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return .help;
            } else if (std.mem.eql(u8, arg, "--version")) {
                return .version;
            } else if (std.mem.eql(u8, arg, "--board")) {
                if (token_len != 0) return error.UnexpectedArgument;
                pos_buf[token_len] = arg;
                token_len += 1;
            } else if (std.mem.eql(u8, arg, "--store") or std.mem.eql(u8, arg, "--color") or std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "--file")) {
                index += 1;
                if (index >= args.len) return error.MissingValue;
                const value = args[index];
                if (value.len == 0) return error.MissingValue;
                if (std.mem.eql(u8, arg, "--store")) {
                    if (value.len >= 4096) return error.StorePathTooLong;
                    store_path = value;
                } else if (std.mem.eql(u8, arg, "--color")) {
                    color = model.parseColor(value) catch return error.InvalidColor;
                } else if (std.mem.eql(u8, arg, "--output")) {
                    if (!model.validOutput(value)) return error.UnexpectedArgument;
                    output = value;
                } else {
                    path = value;
                }
            } else return error.UnknownOption;
        } else {
            if (token_len >= pos_buf.len) return error.UnexpectedArgument;
            pos_buf[token_len] = arg;
            token_len += 1;
        }
    }
    if (token_len == 0) return error.MissingCommand;
    const first = pos_buf[0];
    if (std.mem.eql(u8, first, "help")) return .help;
    if (std.mem.eql(u8, first, "version")) return .version;
    const pos = pos_buf[1..token_len];

    if (std.mem.eql(u8, first, "--board") or std.mem.eql(u8, first, "board")) {
        if (pos.len != 0 or color != .yellow or output.len != 0 or path != null or json) return error.UnexpectedArgument;
        return .{ .board = .{ .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "list")) {
        if (pos.len != 0 or color != .yellow or output.len != 0 or path != null) return error.UnexpectedArgument;
        return .{ .list = .{ .json = json, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "new")) {
        if (path != null) return error.UnexpectedArgument;
        var text: ?[]const u8 = null;
        if (pos.len > 0) {
            // Join separate arguments with single spaces so `new buy milk`
            // works like a shell would expect without quoting.
            if (pos.len == 1) {
                text = pos[0];
            } else {
                var total: usize = pos.len - 1;
                for (pos) |part| total += part.len;
                const joined = alloc.alloc(u8, total) catch return error.UnexpectedArgument;
                var at: usize = 0;
                for (pos, 0..) |part, i| {
                    if (i > 0) {
                        joined[at] = ' ';
                        at += 1;
                    }
                    @memcpy(joined[at .. at + part.len], part);
                    at += part.len;
                }
                text = joined;
            }
        }
        return .{ .new = .{ .text = text, .color = color, .output = output, .json = json, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "open")) {
        if (pos.len > 1 or color != .yellow or output.len != 0 or path != null or json) return error.UnexpectedArgument;
        if (pos.len == 1 and !model.validId(pos[0])) return error.UnexpectedArgument;
        return .{ .open = .{ .id = if (pos.len == 1) pos[0] else null, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "export")) {
        if (pos.len > 1 or color != .yellow or output.len != 0) return error.UnexpectedArgument;
        if (pos.len == 1 and path != null) return error.UnexpectedArgument;
        const target = if (pos.len == 1) pos[0] else path;
        if (target) |t| if (t.len == 0 or t.len >= 4096) return error.UnexpectedArgument;
        return .{ .export_ = .{ .path = target, .json = json, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "import")) {
        if (pos.len > 1 or color != .yellow or output.len != 0) return error.UnexpectedArgument;
        if (pos.len == 1 and path != null) return error.UnexpectedArgument;
        const source = if (pos.len == 1) pos[0] else path orelse return error.MissingFile;
        if (source.len == 0 or source.len >= 4096) return error.UnexpectedArgument;
        return .{ .import_ = .{ .path = source, .json = json, .store_path = store_path } };
    }
    return error.UnknownCommand;
}

pub fn parseErrorText(err: ParseError) []const u8 {
    return switch (err) {
        error.MissingCommand => "missing command",
        error.UnknownCommand => "unknown command",
        error.UnknownOption => "unknown option",
        error.MissingValue => "option requires a value",
        error.UnexpectedArgument => "unexpected argument",
        error.InvalidColor => "unknown colour (expected yellow, pink, green, blue, purple, peach or slate)",
        error.MissingFile => "import requires an export FILE",
        error.StorePathTooLong => "store path is too long",
    };
}

pub const Outcome = struct {
    code: u8 = 0,
    out: []const u8 = "",
    err: []const u8 = "",
};

pub fn explainError(err: anyerror) []const u8 {
    return switch (err) {
        error.NotesBusy => "notes are busy: another Pearl notes writer is active",
        error.TooManyNotes => "note limit reached: at most 2000 notes per store",
        error.BodyTooLong => "note body exceeds the 64 KiB limit",
        error.TooManyImages => "image limit reached: at most 8 images per note",
        error.ImageTooLarge => "image exceeds the 10 MiB stored size limit",
        error.ImageDimensionsTooLarge => "image exceeds the 4096 x 4096 pixel limit",
        error.SourceImageTooLarge => "image source exceeds the 64 MiB limit",
        error.InvalidImageFormat => "image format is not supported (PNG, JPEG, WebP or GIF)",
        error.StoreQuotaExceeded => "notes image storage would exceed the 1 GiB quota",
        error.UnknownColor => "unknown colour",
        error.FileNotFound => "file not found",
        error.AccessDenied => "permission denied",
        error.UnsupportedSchema => "store or export uses an unsupported schema version",
        error.CorruptExport, error.InvalidExportFormat, error.InvalidExport, error.InvalidImageData, error.ImageDigestMismatch, error.DuplicateImageId, error.InvalidImageId, error.MissingImageBlob => "export file is invalid or incomplete",
        error.DuplicateNoteId => "import contains a note id that already exists in this store",
        error.CorruptStore => "notes store is unreadable",
        error.NoSpaceLeft => "not enough disk space to save notes",
        error.DataDirectoryUnavailable => "cannot locate a notes directory (set --store or XDG_DATA_HOME)",
        error.InvalidOutput => "invalid output identifier",
        error.Unavailable => "notes service is busy or unavailable",
        error.NoteNotFound, error.NoNotes => "no note with that id",
        error.StorePathNotAbsolute => "store path must be absolute",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

fn fail(alloc: std.mem.Allocator, code: u8, message: []const u8) Outcome {
    const text = std.fmt.allocPrint(alloc, "pearl-notes: {s}\n", .{message}) catch "pearl-notes: error\n";
    return .{ .code = code, .err = text };
}

fn resolveStore(alloc: std.mem.Allocator, env: *const std.process.Environ.Map, explicit: ?[]const u8) ![]const u8 {
    if (explicit) |path| {
        if (path.len < 2 or path[0] != '/') return error.StorePathNotAbsolute;
        return path;
    }
    return store.defaultPath(alloc, env);
}

pub fn randomNonce() u64 {
    var bytes: [8]u8 = undefined;
    const count = std.os.linux.getrandom(&bytes, bytes.len, 0);
    if (count != bytes.len) return @as(u64, @intCast(@max(nowSeconds(), 1)));
    return std.mem.readInt(u64, &bytes, .little);
}

pub fn nowSeconds() i64 {
    const seconds = std.Io.Clock.real.now(std.Options.debug_io).toSeconds();
    return if (seconds > 0 and seconds < std.math.maxInt(i64)) @intCast(seconds) else 0;
}

const SummaryView = struct {
    total: u32,
    pinned: u32,
    reminders: u32,
    next_due: ?i64,
    warning: bool,
};

const ListNote = struct {
    id: []const u8,
    color: model.Color,
    pinned: bool,
    created_at: i64,
    updated_at: i64,
    preview: []const u8,
    images: usize,
    reminder: ?model.Reminder,
    geometry: model.Geometry,
};

fn listJson(alloc: std.mem.Allocator, doc: model.Document) ![]const u8 {
    var notes: std.ArrayList(ListNote) = .empty;
    for (doc.notes) |note| {
        try notes.append(alloc, .{
            .id = note.id,
            .color = note.color,
            .pinned = note.pinned,
            .created_at = note.created_at,
            .updated_at = note.updated_at,
            .preview = try rich.plainPreview(alloc, note.body, 120),
            .images = note.images.len,
            .reminder = note.reminder,
            .geometry = note.geometry,
        });
    }
    const summary = model.summarize(doc);
    const Payload = struct {
        schema: u32 = model.schema_version,
        notes: []const ListNote,
        summary: SummaryView,
    };
    return std.json.Stringify.valueAlloc(alloc, Payload{
        .notes = notes.items,
        .summary = .{ .total = summary.total, .pinned = summary.pinned, .reminders = summary.reminders, .next_due = summary.next_due, .warning = false },
    }, .{ .whitespace = .indent_2 });
}

fn openExisting(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !store.Store {
    return store.Store.open(alloc, io, path);
}

/// Execute an offline command under the single-writer lock where required.
/// `app.zig` calls this only when no shell notes service answered.
pub fn runOffline(alloc: std.mem.Allocator, io: std.Io, command: Command, env: *const std.process.Environ.Map, now_sec: i64) !Outcome {
    switch (command) {
        .help => return .{ .out = usage_text },
        .version => return .{ .out = "pearl-notes " ++ version ++ " (Zig 0.17.1, schema 1)\n" },
        .list => |cmd| {
            const path = resolveStore(alloc, env, cmd.store_path) catch |err| return fail(alloc, 1, explainError(err));
            var s = openExisting(alloc, io, path) catch |err| return fail(alloc, 1, explainError(err));
            defer s.close();
            const loaded = s.load(alloc, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            if (cmd.json) {
                const text = listJson(alloc, loaded.doc) catch |err| return fail(alloc, 1, explainError(err));
                const out = try std.fmt.allocPrint(alloc, "{s}\n", .{text});
                return .{ .out = out };
            }
            var out: std.Io.Writer.Allocating = .init(alloc);
            const w = &out.writer;
            if (loaded.doc.notes.len == 0) {
                w.writeAll("No notes.\n") catch |err| return fail(alloc, 1, explainError(err));
            } else {
                if (loaded.recovered) w.writeAll("# warning: notes store recovered from a backup\n") catch {};
                for (loaded.doc.notes) |note| {
                    const preview = rich.plainPreview(alloc, note.body, 60) catch "";
                    const flags: []const u8 = if (note.pinned and note.reminder != null) " pinned reminder" else if (note.pinned) " pinned" else if (note.reminder != null) " reminder" else "";
                    w.print("{s}\t{s}{s}\t{s}\n", .{ note.id, @tagName(note.color), flags, preview }) catch |err| return fail(alloc, 1, explainError(err));
                }
            }
            return .{ .out = out.written() };
        },
        .new => |cmd| {
            const path = resolveStore(alloc, env, cmd.store_path) catch |err| return fail(alloc, 1, explainError(err));
            var s = store.Store.open(alloc, io, path) catch |err| return fail(alloc, 1, explainError(err));
            defer s.close();
            var lock = s.lock() catch |err| return fail(alloc, 1, explainError(err));
            defer lock.release();
            const loaded = s.load(alloc, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            var recycled: std.heap.ArenaAllocator = .init(alloc);
            defer recycled.deinit();
            const ra = recycled.allocator();
            var core: core_mod.Core = .{};
            core.reset(loaded.doc);
            core.recovered = loaded.recovered;
            const id = model.newId(ra, now_sec * 1000 + @mod(@as(i64, @intCast(randomNonce() % 1000)), 1000), randomNonce()) catch |err| return fail(alloc, 1, explainError(err));
            _ = core.create(ra, id, now_sec, cmd.color, cmd.output) catch |err| return fail(alloc, 1, explainError(err));
            if (cmd.text) |text| {
                const html = rich.plainDocument(ra, text) catch |err| return fail(alloc, 1, explainError(err));
                core.setBody(ra, id, html, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            }
            s.save(ra, core.doc, .{}) catch |err| return fail(alloc, 1, explainError(err));
            core.markSaved();
            const note = model.findNote(&core.doc, id).?;
            if (cmd.json) {
                const Payload = struct {
                    ok: bool = true,
                    id: []const u8,
                    note: model.Note,
                    summary: SummaryView,
                };
                const summary = model.summarize(core.doc);
                const text = std.json.Stringify.valueAlloc(alloc, Payload{ .id = id, .note = note.*, .summary = .{ .total = summary.total, .pinned = summary.pinned, .reminders = summary.reminders, .next_due = summary.next_due, .warning = core.recovered } }, .{}) catch |err| return fail(alloc, 1, explainError(err));
                return .{ .out = try std.fmt.allocPrint(alloc, "{s}\n", .{text}) };
            }
            return .{ .out = try std.fmt.allocPrint(alloc, "{s}\n", .{id}) };
        },
        .open => |cmd| {
            const path = resolveStore(alloc, env, cmd.store_path) catch |err| return fail(alloc, 1, explainError(err));
            var s = openExisting(alloc, io, path) catch |err| return fail(alloc, 1, explainError(err));
            defer s.close();
            const loaded = s.load(alloc, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            if (cmd.id) |id| {
                if (model.find(loaded.doc, id) == null) return fail(alloc, 1, "no note with that id");
            }
            return .{ .out = if (cmd.id) |id| try std.fmt.allocPrint(alloc, "opened note {s}\n", .{id}) else "opened notes board\n" };
        },
        .export_ => |cmd| {
            const path = resolveStore(alloc, env, cmd.store_path) catch |err| return fail(alloc, 1, explainError(err));
            var s = openExisting(alloc, io, path) catch |err| return fail(alloc, 1, explainError(err));
            defer s.close();
            const loaded = s.load(alloc, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            const data = s.exportJson(alloc, loaded.doc, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            if (cmd.path) |target| {
                const file = std.Io.Dir.cwd().createFile(io, target, .{ .permissions = .fromMode(store.mode_file), .truncate = true }) catch |err| return fail(alloc, 2, explainError(err));
                defer file.close(io);
                file.writeStreamingAll(io, data) catch |err| return fail(alloc, 1, explainError(err));
                if (cmd.json) {
                    const Payload = struct { ok: bool = true, path: []const u8, notes: usize };
                    const text = std.json.Stringify.valueAlloc(alloc, Payload{ .path = target, .notes = loaded.doc.notes.len }, .{}) catch |err| return fail(alloc, 1, explainError(err));
                    return .{ .out = try std.fmt.allocPrint(alloc, "{s}\n", .{text}) };
                }
                return .{ .out = try std.fmt.allocPrint(alloc, "Exported {d} notes to {s}\n", .{ loaded.doc.notes.len, target }) };
            }
            return .{ .out = try std.fmt.allocPrint(alloc, "{s}\n", .{data}) };
        },
        .import_ => |cmd| {
            const path = resolveStore(alloc, env, cmd.store_path) catch |err| return fail(alloc, 1, explainError(err));
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, cmd.path, alloc, .limited(model.max_export_bytes)) catch |err| return fail(alloc, 1, explainError(err));
            var s = store.Store.open(alloc, io, path) catch |err| return fail(alloc, 1, explainError(err));
            defer s.close();
            var lock = s.lock() catch |err| return fail(alloc, 1, explainError(err));
            defer lock.release();
            const loaded = s.load(alloc, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            const before = loaded.doc.notes.len;
            const result = s.importJson(alloc, loaded.doc, bytes, now_sec) catch |err| return fail(alloc, 1, explainError(err));
            const added = result.doc.notes.len - before;
            if (cmd.json) {
                const Payload = struct { ok: bool = true, added: usize, total: usize, written_images: usize };
                const text = std.json.Stringify.valueAlloc(alloc, Payload{ .added = added, .total = result.doc.notes.len, .written_images = result.written_images }, .{}) catch |err| return fail(alloc, 1, explainError(err));
                return .{ .out = try std.fmt.allocPrint(alloc, "{s}\n", .{text}) };
            }
            return .{ .out = try std.fmt.allocPrint(alloc, "Imported {d} notes ({d} total, {d} new images)\n", .{ added, result.doc.notes.len, result.written_images }) };
        },
        .board => return fail(alloc, 2, "the board requires a graphical session; run pearl-notes --board from the desktop"),
    }
}

/// Entry point used by the `pearl-notes` binary for everything except the
/// graphical board and forwarded mutations. Parse failures are usage errors.
pub fn runOfflineArgs(alloc: std.mem.Allocator, io: std.Io, args: []const []const u8, env: *const std.process.Environ.Map, now_sec: i64) Outcome {
    const command = parse(alloc, args) catch |err| {
        const detail = std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ parseErrorText(err), usage_text }) catch "invalid arguments";
        const text = std.fmt.allocPrint(alloc, "pearl-notes: {s}", .{detail}) catch return .{ .code = 2 };
        return .{ .code = 2, .err = text };
    };
    return runOffline(alloc, io, command, env, now_sec) catch |err| fail(alloc, 1, explainError(err));
}

test "cli parses every command form and rejects unknown options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    try t.expectEqual(Command.help, try parse(a, &.{"--help"}));
    try t.expectEqual(Command.version, try parse(a, &.{"version"}));
    const leading = (try parse(a, &.{ "--store", "/tmp/notes", "new", "buy", "milk" })).new;
    try t.expectEqualStrings("/tmp/notes", leading.store_path.?);
    try t.expectEqualStrings("buy milk", leading.text.?);
    const leading_board = try parse(a, &.{ "--store", "/tmp/x", "--board" });
    try t.expectEqualStrings("/tmp/x", leading_board.board.store_path.?);
    const listing = (try parse(a, &.{ "list", "--json", "--store", "/tmp/notes" })).list;
    try t.expect(listing.json);
    try t.expectEqualStrings("/tmp/notes", listing.store_path.?);
    const created = (try parse(a, &.{ "new", "buy", "milk", "--color", "pink", "--output", "DP-1", "--json" })).new;
    try t.expectEqualStrings("buy milk", created.text.?);
    try t.expectEqual(model.Color.pink, created.color);
    try t.expectEqualStrings("DP-1", created.output);
    try t.expect(created.json);
    const board = try parse(a, &.{ "--board", "--store", "/tmp/x" });
    try t.expectEqualStrings("/tmp/x", board.board.store_path.?);
    const opened = (try parse(a, &.{ "open", "note123" })).open;
    try t.expectEqualStrings("note123", opened.id.?);
    const exported = (try parse(a, &.{ "export", "--file", "/tmp/out.json" })).export_;
    try t.expectEqualStrings("/tmp/out.json", exported.path.?);
    const imported = (try parse(a, &.{ "import", "/tmp/out.json" })).import_;
    try t.expectEqualStrings("/tmp/out.json", imported.path);
    try t.expectError(error.UnknownOption, parse(a, &.{ "list", "--bogus" }));
    try t.expectError(error.InvalidColor, parse(a, &.{ "new", "--color", "chartreuse" }));
    try t.expectError(error.MissingFile, parse(a, &.{"import"}));
    try t.expectError(error.MissingValue, parse(a, &.{ "list", "--store" }));
    try t.expectError(error.UnexpectedArgument, parse(a, &.{ "list", "extra" }));
}

fn testEnv(a: std.mem.Allocator) std.process.Environ.Map {
    return std.process.Environ.Map.init(a);
}

test "offline cli creates, lists, exports, imports and reports busy locks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    const t = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const store1 = try std.fmt.allocPrint(alloc, "{s}/store1", .{base});
    const store2 = try std.fmt.allocPrint(alloc, "{s}/store2", .{base});
    const export_file = try std.fmt.allocPrint(alloc, "{s}/export.pearlnotes.json", .{base});
    var env = testEnv(alloc);

    const made = runOfflineArgs(alloc, io, &.{ "new", "Hello <world> & friends", "--color", "pink", "--output", "DP-1", "--store", store1 }, &env, 1_700_000_000);
    try t.expectEqual(@as(u8, 0), made.code);
    const id = std.mem.trim(u8, made.out, "\n");
    try t.expect(model.validId(id));

    const listed = runOfflineArgs(alloc, io, &.{ "list", "--json", "--store", store1 }, &env, 1_700_000_100);
    try t.expectEqual(@as(u8, 0), listed.code);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, listed.out, .{});
    const notes = parsed.value.object.get("notes").?.array.items;
    try t.expectEqual(@as(usize, 1), notes.len);
    try t.expectEqualStrings(id, notes[0].object.get("id").?.string);
    try t.expectEqualStrings("pink", notes[0].object.get("color").?.string);
    try t.expectEqualStrings("DP-1", notes[0].object.get("geometry").?.object.get("output").?.string);
    try t.expectEqualStrings("Hello <world> & friends", notes[0].object.get("preview").?.string);
    try t.expectEqual(@as(i64, 1), parsed.value.object.get("summary").?.object.get("total").?.integer);

    // Human list format has one tab-separated line per note.
    const human = runOfflineArgs(alloc, io, &.{ "list", "--store", store1 }, &env, 1_700_000_100);
    try t.expectEqual(@as(u8, 0), human.code);
    try t.expect(std.mem.indexOf(u8, human.out, id) != null);
    try t.expect(std.mem.indexOf(u8, human.out, "pink") != null);
    try t.expect(std.mem.indexOf(u8, human.out, "Hello <world>") != null);

    // Export to a file, then import into a fresh store.
    const exported = runOfflineArgs(alloc, io, &.{ "export", export_file, "--json", "--store", store1 }, &env, 1_700_000_200);
    try t.expectEqual(@as(u8, 0), exported.code);
    const export_meta = try std.json.parseFromSlice(std.json.Value, alloc, exported.out, .{});
    try t.expectEqual(@as(i64, 1), export_meta.value.object.get("notes").?.integer);
    const imported = runOfflineArgs(alloc, io, &.{ "import", export_file, "--store", store2 }, &env, 1_700_000_300);
    try t.expectEqual(@as(u8, 0), imported.code);
    try t.expect(std.mem.indexOf(u8, imported.out, "Imported 1 notes") != null);
    const listed2 = runOfflineArgs(alloc, io, &.{ "list", "--json", "--store", store2 }, &env, 1_700_000_400);
    try t.expectEqual(@as(u8, 0), listed2.code);
    try t.expect(std.mem.indexOf(u8, listed2.out, id) != null);

    // A second writer cannot create while the store lock is held.
    var s = try store.Store.open(alloc, io, store1);
    defer s.close();
    var held = try s.lock();
    defer held.release();
    const blocked = runOfflineArgs(alloc, io, &.{ "new", "blocked", "--store", store1 }, &env, 1_700_000_500);
    try t.expectEqual(@as(u8, 1), blocked.code);
    try t.expect(std.mem.indexOf(u8, blocked.err, "notes are busy") != null);

    // Opening an unknown id fails clearly; unsupported colours are usage errors.
    const missing = runOfflineArgs(alloc, io, &.{ "open", "nope", "--store", store1 }, &env, 1_700_000_500);
    try t.expectEqual(@as(u8, 1), missing.code);
    try t.expect(std.mem.indexOf(u8, missing.err, "no note") != null);
    const bad = runOfflineArgs(alloc, io, &.{ "new", "--color", "teal", "--store", store1 }, &env, 1_700_000_500);
    try t.expectEqual(@as(u8, 2), bad.code);
    try t.expect(std.mem.indexOf(u8, bad.err, "unknown colour") != null);
}
