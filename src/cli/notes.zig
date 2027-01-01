//! `pearlctl notes` argument parsing and offline execution. GTK-free and
//! GLib-free so it runs in the ordinary pure test root and keeps `pearlctl`
//! free of the board's GTK dependency.
const std = @import("std");
const model = @import("../notes/model.zig");
const rich = @import("../notes/rich.zig");
const store = @import("../notes/store.zig");
const core_mod = @import("../notes/service_core.zig");
const scheduler = @import("../notes/scheduler.zig");
const paths = @import("../notes/paths.zig");
const protocol = @import("protocol.zig");

pub const usage_text =
    \\Usage: pearlctl notes [--store DIR] <command> [options]
    \\
    \\Commands:
    \\  list                              List notes
    \\  new [TEXT] [--color C]            Create a note and print its id
    \\      [--output OUTPUT]
    \\  open [ID]                         Open the notes board, optionally on a note
    \\  board                             Open the notes board
    \\  export [FILE]                     Export notes and images; stdout when FILE is omitted
    \\  import FILE                       Validate and merge an export
    \\  help
    \\
    \\Options:
    \\  --store DIR                       Use DIR instead of $PEARL_NOTES_DIR or
    \\                                    $XDG_DATA_HOME/pearl/notes
    \\  --color C                         yellow, pink, green, blue, purple, peach or slate
    \\  --output OUTPUT                   Output connector recorded on a new note
    \\
    \\Output is Pearl control v1 JSON, except `export` without FILE which writes
    \\the raw export document. Exit codes: 0 success, 2 usage, 3 session/display
    \\required, 4 operational or service error.
    \\
;

pub const NewOptions = struct {
    text: ?[]const u8 = null,
    color: model.Color = .yellow,
    output: []const u8 = "",
    store_path: ?[]const u8 = null,
};

pub const Command = union(enum) {
    help,
    list: struct { store_path: ?[]const u8 = null },
    new: NewOptions,
    open: struct { id: ?[]const u8 = null, store_path: ?[]const u8 = null },
    export_: struct { path: ?[]const u8 = null, store_path: ?[]const u8 = null },
    import_: struct { path: []const u8, store_path: ?[]const u8 = null },
    board: struct { store_path: ?[]const u8 = null },

    pub fn explicitStore(self: Command) ?[]const u8 {
        return switch (self) {
            .help => null,
            .list => |cmd| cmd.store_path,
            .new => |cmd| cmd.store_path,
            .open => |cmd| cmd.store_path,
            .export_ => |cmd| cmd.store_path,
            .import_ => |cmd| cmd.store_path,
            .board => |cmd| cmd.store_path,
        };
    }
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
    InvalidStorePath,
};

pub fn parse(alloc: std.mem.Allocator, args: []const []const u8) ParseError!Command {
    if (args.len == 0) return error.MissingCommand;
    var store_path: ?[]const u8 = null;
    var color: model.Color = .yellow;
    var color_seen = false;
    var output: []const u8 = "";
    var output_seen = false;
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
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return .help;
            } else if (std.mem.eql(u8, arg, "--store") or std.mem.eql(u8, arg, "--color") or std.mem.eql(u8, arg, "--output")) {
                index += 1;
                if (index >= args.len) return error.MissingValue;
                const value = args[index];
                if (value.len == 0) return error.MissingValue;
                if (std.mem.eql(u8, arg, "--store")) {
                    if (value.len >= paths.max_store_path) return error.StorePathTooLong;
                    if (value.len < 2 or value[0] != '/') return error.InvalidStorePath;
                    store_path = value;
                } else if (std.mem.eql(u8, arg, "--color")) {
                    if (color_seen) return error.UnexpectedArgument;
                    color = std.meta.stringToEnum(model.Color, value) orelse return error.InvalidColor;
                    color_seen = true;
                } else {
                    if (output_seen) return error.UnexpectedArgument;
                    if (!model.validOutput(value)) return error.UnexpectedArgument;
                    output = value;
                    output_seen = true;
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
    const pos = pos_buf[1..token_len];

    if (std.mem.eql(u8, first, "board")) {
        if (pos.len != 0 or color_seen or output_seen) return error.UnexpectedArgument;
        return .{ .board = .{ .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "list")) {
        if (pos.len != 0 or color_seen or output_seen) return error.UnexpectedArgument;
        return .{ .list = .{ .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "new")) {
        var text: ?[]const u8 = null;
        if (pos.len > 0) {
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
        return .{ .new = .{ .text = text, .color = color, .output = output, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "open")) {
        if (pos.len > 1 or color_seen or output_seen) return error.UnexpectedArgument;
        if (pos.len == 1 and !model.validId(pos[0])) return error.UnexpectedArgument;
        return .{ .open = .{ .id = if (pos.len == 1) pos[0] else null, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "export")) {
        if (pos.len > 1 or color_seen or output_seen) return error.UnexpectedArgument;
        const target = if (pos.len == 1) pos[0] else null;
        if (target) |t| if (t.len == 0 or t.len >= 4096) return error.UnexpectedArgument;
        return .{ .export_ = .{ .path = target, .store_path = store_path } };
    } else if (std.mem.eql(u8, first, "import")) {
        if (pos.len > 1 or color_seen or output_seen) return error.UnexpectedArgument;
        const source = if (pos.len == 1) pos[0] else return error.MissingFile;
        if (source.len == 0 or source.len >= 4096) return error.UnexpectedArgument;
        return .{ .import_ = .{ .path = source, .store_path = store_path } };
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
        error.InvalidStorePath => "store path must be absolute",
    };
}

pub const Outcome = struct {
    code: u8 = 0,
    out: []const u8 = "",
    err: []const u8 = "",
};

pub fn okEnvelope(alloc: std.mem.Allocator, result_json: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{{\"pearl\":1,\"id\":\"1\",\"ok\":true,\"result\":{s}}}\n", .{result_json});
}

pub fn errorEnvelope(alloc: std.mem.Allocator, code: []const u8) ![]const u8 {
    const encoded = try std.json.Stringify.valueAlloc(alloc, code, .{});
    return std.fmt.allocPrint(alloc, "{{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{{\"code\":{s}}}}}\n", .{encoded});
}

pub fn errorCode(err: anyerror) []const u8 {
    return switch (err) {
        error.FileTooBig, error.TransferTooLarge => "ExportTooLarge",
        error.UnknownColor => "InvalidColor",
        error.UnexpectedArgument, error.MissingValue => "InvalidRequest",
        error.NoSpaceLeft => "NoSpaceLeft",
        error.NotesBusy => "NotesBusy",
        error.NoteNotFound => "NoteNotFound",
        error.FileNotFound => "FileNotFound",
        else => @errorName(err),
    };
}

fn errorOutcome(alloc: std.mem.Allocator, err: anyerror) Outcome {
    const text = errorEnvelope(alloc, errorCode(err)) catch "{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{\"code\":\"OutOfMemory\"}}\n";
    return .{ .code = 4, .out = text };
}

pub fn nowSeconds() i64 {
    const seconds = std.Io.Clock.real.now(std.Options.debug_io).toSeconds();
    return if (seconds > 0 and seconds < std.math.maxInt(i64)) @intCast(seconds) else 0;
}

fn randomNonce() u64 {
    var bytes: [8]u8 = undefined;
    const count = std.os.linux.getrandom(&bytes, bytes.len, 0);
    if (count != bytes.len) return @as(u64, @intCast(@max(nowSeconds(), 1)));
    return std.mem.readInt(u64, &bytes, .little);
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

fn summaryView(s: model.Summary) SummaryView {
    return .{ .total = s.total, .pinned = s.pinned, .reminders = s.reminders, .next_due = s.next_due, .warning = s.warning };
}

fn listJson(alloc: std.mem.Allocator, doc: model.Document, recovered: bool) ![]const u8 {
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
    var summary = summaryView(model.summarize(doc));
    summary.warning = recovered;
    const Payload = struct {
        schema: u32 = model.schema_version,
        notes: []const ListNote,
        summary: SummaryView,
    };
    return std.json.Stringify.valueAlloc(alloc, Payload{ .notes = notes.items, .summary = summary }, .{});
}

pub fn resolvePath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map, explicit: ?[]const u8) ![]const u8 {
    return paths.resolve(alloc, env, explicit);
}

fn openStore(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, explicit: ?[]const u8) !store.Store {
    const path = try resolvePath(alloc, env, explicit);
    return store.Store.open(alloc, io, path);
}

pub fn openCheck(alloc: std.mem.Allocator, io: std.Io, command: Command, env: *const std.process.Environ.Map, now_sec: i64) !void {
    const cmd = switch (command) {
        .open => |value| value,
        else => return,
    };
    const id = cmd.id orelse return;
    const path = try resolvePath(alloc, env, cmd.store_path);
    try openCheckAt(alloc, io, id, path, now_sec);
}

/// Validate an `open ID` target against an already-resolved store snapshot.
pub fn openCheckAt(alloc: std.mem.Allocator, io: std.Io, id: []const u8, path: []const u8, now_sec: i64) !void {
    var s = try store.Store.open(alloc, io, path);
    defer s.close();
    const loaded = try s.load(alloc, now_sec);
    if (model.find(loaded.doc, id) == null) return error.NoteNotFound;
}

/// Run a local command against an already-resolved absolute store path.
pub fn runAt(alloc: std.mem.Allocator, io: std.Io, command: Command, path: []const u8, now_sec: i64) Outcome {
    return offlineAt(alloc, io, command, path, now_sec) catch |err| errorOutcome(alloc, err);
}

fn offlineAt(alloc: std.mem.Allocator, io: std.Io, command: Command, path: []const u8, now_sec: i64) !Outcome {
    switch (command) {
        .help => return .{ .out = usage_text },
        .list => {
            var s = try store.Store.open(alloc, io, path);
            defer s.close();
            const loaded = try s.load(alloc, now_sec);
            const result = try listJson(alloc, loaded.doc, loaded.recovered);
            return .{ .out = try okEnvelope(alloc, result) };
        },
        .new => |cmd| {
            var s = try store.Store.open(alloc, io, path);
            defer s.close();
            var lock = try s.lock();
            defer lock.release();
            const loaded = try s.load(alloc, now_sec);
            var recycled: std.heap.ArenaAllocator = .init(alloc);
            defer recycled.deinit();
            const ra = recycled.allocator();
            var core: core_mod.Core = .{};
            core.reset(loaded.doc);
            core.recovered = loaded.recovered;
            const id = try model.newId(ra, now_sec * 1000 + @mod(@as(i64, @intCast(randomNonce() % 1000)), 1000), randomNonce());
            _ = try core.create(ra, id, now_sec, cmd.color, cmd.output);
            if (cmd.text) |text| {
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidRequest;
                const html = try rich.plainDocument(ra, text);
                try core.setBody(ra, id, html, now_sec);
            }
            try s.save(ra, core.doc, .{});
            core.markSaved();
            const Result = struct { id: []const u8, summary: SummaryView };
            const result = try std.json.Stringify.valueAlloc(alloc, Result{ .id = id, .summary = summaryView(core.summary()) }, .{});
            return .{ .out = try okEnvelope(alloc, result) };
        },
        .export_ => |cmd| {
            var s = try store.Store.open(alloc, io, path);
            defer s.close();
            const loaded = try s.load(alloc, now_sec);
            const data = try s.exportJson(alloc, loaded.doc, now_sec);
            if (cmd.path) |target| {
                const file = try std.Io.Dir.cwd().createFile(io, target, .{ .permissions = .fromMode(store.mode_file), .truncate = true });
                defer file.close(io);
                try file.writeStreamingAll(io, data);
                const Result = struct { path: []const u8, notes: usize };
                const result = try std.json.Stringify.valueAlloc(alloc, Result{ .path = target, .notes = loaded.doc.notes.len }, .{});
                return .{ .out = try okEnvelope(alloc, result) };
            }
            return .{ .out = try std.fmt.allocPrint(alloc, "{s}\n", .{data}) };
        },
        .import_ => |cmd| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, cmd.path, alloc, .limited(model.max_export_bytes)) catch |err| switch (err) {
                error.FileTooBig => return error.ExportTooLarge,
                else => return err,
            };
            var s = try store.Store.open(alloc, io, path);
            defer s.close();
            var lock = try s.lock();
            defer lock.release();
            const loaded = try s.load(alloc, now_sec);
            const before = loaded.doc.notes.len;
            const result = try s.importJson(alloc, loaded.doc, bytes, now_sec);
            const added = result.doc.notes.len - before;
            const Result = struct { added: usize, total: usize, written_images: usize };
            const result_json = try std.json.Stringify.valueAlloc(alloc, Result{ .added = added, .total = result.doc.notes.len, .written_images = result.written_images }, .{});
            return .{ .out = try okEnvelope(alloc, result_json) };
        },
        .open, .board => {
            const text = try errorEnvelope(alloc, "DisplayUnavailable");
            return .{ .code = 3, .out = text };
        },
    }
}

/// Execute a read-only or offline mutation command against the store resolved
/// from `env` and the optional explicit path.
pub fn runOffline(alloc: std.mem.Allocator, io: std.Io, command: Command, env: *const std.process.Environ.Map, now_sec: i64) Outcome {
    const path = resolvePath(alloc, env, command.explicitStore()) catch |err| return errorOutcome(alloc, err);
    return runAt(alloc, io, command, path, now_sec);
}

pub const ControlReply = struct {
    ok: bool,
    result: ?std.json.Value = null,
    code: ?[]const u8 = null,
};

/// Parse a Pearl control v1 reply. Borrowed strings live in `alloc` (use an
/// arena for the reply lifetime).
pub fn parseControlReply(alloc: std.mem.Allocator, bytes: []const u8) !ControlReply {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{ .max_value_len = protocol.max_frame });
    if (value != .object) return error.InvalidReply;
    const obj = value.object;
    const pearl = obj.get("pearl") orelse return error.InvalidReply;
    if (pearl != .integer or pearl.integer != 1) return error.InvalidReply;
    const id = obj.get("id") orelse return error.InvalidReply;
    if (id != .string) return error.InvalidReply;
    const ok = obj.get("ok") orelse return error.InvalidReply;
    if (ok != .bool) return error.InvalidReply;
    if (ok.bool) {
        return .{ .ok = true, .result = obj.get("result") orelse return error.InvalidReply };
    }
    const err_obj = obj.get("err") orelse return error.InvalidReply;
    if (err_obj != .object) return error.InvalidReply;
    const code = err_obj.object.get("code") orelse return error.InvalidReply;
    if (code != .string) return error.InvalidReply;
    return .{ .ok = false, .code = code.string };
}

pub fn resultEnvelope(alloc: std.mem.Allocator, result: std.json.Value) ![]const u8 {
    const rendered = try std.json.Stringify.valueAlloc(alloc, result, .{});
    return okEnvelope(alloc, rendered);
}

pub fn openResultJson(alloc: std.mem.Allocator, id: ?[]const u8) ![]const u8 {
    const Payload = struct { opened: []const u8, id: ?[]const u8 = null };
    return std.json.Stringify.valueAlloc(alloc, Payload{ .opened = if (id != null) "note" else "board", .id = id }, .{ .emit_null_optional_fields = false });
}

pub fn boardResultJson() []const u8 {
    return "{\"opened\":true}";
}

pub const Status = struct {
    available: bool,
    locked: bool,
    store: ?[]const u8,
};

/// Outcome of the routing/status check before a mutating command.
pub const Route = union(enum) {
    offline,
    shell,
    error_code: []const u8,
};

pub const RouteStatus = struct {
    available: bool,
    locked: bool,
    store_match: bool,
};

pub const StatusProbe = union(enum) {
    not_queried,
    no_shell,
    error_code: []const u8,
    ok: RouteStatus,
};

/// Decide between the shell service, the offline store, and a reported shell
/// error. Explicit `--store` and an absent shell use the offline path; any
/// answer from a running shell (locked, unavailable, parse/domain error) is an
/// error rather than a silent offline write. A reachable shell bound to a
/// different store is treated as not owning this store, so the command runs
/// offline against the selected directory.
pub fn route(explicit_store: bool, has_shell_env: bool, probe: StatusProbe) Route {
    if (explicit_store or !has_shell_env) return .offline;
    return switch (probe) {
        .not_queried, .no_shell => .offline,
        .error_code => |code| .{ .error_code = code },
        .ok => |status| if (!status.available) .{ .error_code = "Unavailable" } else if (status.locked) .{ .error_code = "Locked" } else if (!status.store_match) .offline else .shell,
    };
}

pub fn parseStatus(value: std.json.Value) !Status {
    if (value != .object) return error.InvalidReply;
    const obj = value.object;
    const available = obj.get("available") orelse return error.InvalidReply;
    if (available != .bool) return error.InvalidReply;
    const locked = obj.get("locked") orelse return error.InvalidReply;
    if (locked != .bool) return error.InvalidReply;
    var store_path: ?[]const u8 = null;
    if (obj.get("store")) |field| {
        if (field == .string) store_path = field.string else if (field != .null) return error.InvalidReply;
    }
    return .{ .available = available.bool, .locked = locked.bool, .store = store_path };
}

/// Serialize one control request as a newline-delimited frame for sending.
pub fn controlFrame(alloc: std.mem.Allocator, request: protocol.Request) ![]const u8 {
    const payload = try std.json.Stringify.valueAlloc(alloc, request, .{ .emit_null_optional_fields = false });
    defer alloc.free(payload);
    return std.fmt.allocPrint(alloc, "{s}\n", .{payload});
}

pub fn fitsFrame(frame_with_newline: []const u8) bool {
    if (frame_with_newline.len == 0 or frame_with_newline[frame_with_newline.len - 1] != '\n') return false;
    return frame_with_newline.len - 1 <= protocol.max_frame;
}

fn baseRequest(op: protocol.Op, session: []const u8, display: []const u8) protocol.Request {
    return .{ .op = op, .session = session, .display = display };
}

pub fn newRequest(session: []const u8, display: []const u8, cmd: NewOptions, text: ?[]const u8, blob: ?[]const u8) protocol.Request {
    var request = baseRequest(.notes_new, session, display);
    request.text = if (blob == null) text else null;
    request.blob = blob;
    request.color = @tagName(cmd.color);
    request.output = if (cmd.output.len > 0) cmd.output else null;
    return request;
}

pub fn importRequest(session: []const u8, display: []const u8, blob: []const u8) protocol.Request {
    var request = baseRequest(.notes_import, session, display);
    request.blob = blob;
    return request;
}

pub fn openRequest(session: []const u8, display: []const u8, id: ?[]const u8) protocol.Request {
    var request = baseRequest(.notes_open, session, display);
    request.note_id = id;
    return request;
}

pub fn boardRequest(session: []const u8, display: []const u8) protocol.Request {
    return baseRequest(.notes_board, session, display);
}

pub fn statusRequest(session: []const u8, display: []const u8) protocol.Request {
    return baseRequest(.notes_status, session, display);
}

/// Decide whether `notes new` can travel inline. When the serialized request
/// would exceed the control frame limit the caller stages a spool blob.
pub fn newFitsInline(alloc: std.mem.Allocator, session: []const u8, display: []const u8, cmd: NewOptions) bool {
    if (cmd.text == null) return true;
    const frame = controlFrame(alloc, newRequest(session, display, cmd, cmd.text, null)) catch return false;
    defer alloc.free(frame);
    return fitsFrame(frame);
}

/// Arguments for the internal GTK board host. The resolved store path is
/// always explicit so the helper and `pearlctl` cannot disagree.
pub fn boardHelperArgv(alloc: std.mem.Allocator, helper: []const u8, id: ?[]const u8, store_path: []const u8) ![][]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, helper);
    try argv.append(alloc, "--board");
    if (id) |note_id| {
        try argv.append(alloc, "--open");
        try argv.append(alloc, note_id);
    }
    try argv.append(alloc, "--store");
    try argv.append(alloc, store_path);
    return argv.toOwnedSlice(alloc);
}

/// Arguments for forwarding a mutation to a running standalone board host
/// through the GApplication command-line signal.
pub fn standaloneMutationArgv(
    alloc: std.mem.Allocator,
    helper: []const u8,
    store_path: []const u8,
    command: Command,
    import_path: ?[]const u8,
) ![][]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, helper);
    switch (command) {
        .new => |cmd| {
            try argv.append(alloc, "--new");
            try argv.append(alloc, "--store");
            try argv.append(alloc, store_path);
            try argv.append(alloc, "--color");
            try argv.append(alloc, @tagName(cmd.color));
            if (cmd.output.len > 0) {
                try argv.append(alloc, "--output");
                try argv.append(alloc, cmd.output);
            }
            if (cmd.text) |text| {
                try argv.append(alloc, "--text");
                try argv.append(alloc, text);
            }
        },
        .import_ => {
            try argv.append(alloc, "--import");
            try argv.append(alloc, "--store");
            try argv.append(alloc, store_path);
            try argv.append(alloc, "--file");
            try argv.append(alloc, import_path orelse return error.InvalidRequest);
        },
        else => return error.InvalidRequest,
    }
    return argv.toOwnedSlice(alloc);
}

fn expectArgvEqual(expected: []const []const u8, actual: []const []const u8) !void {
    const t = std.testing;
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_arg, actual_arg| {
        try t.expectEqualStrings(expected_arg, actual_arg);
    }
}

test "control reply parsing and frame helpers keep the 8 KiB boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const t = std.testing;
    const ok = try parseControlReply(alloc, "{\"pearl\":1,\"id\":\"1\",\"ok\":true,\"result\":{\"id\":\"a\"}}\n");
    try t.expect(ok.ok);
    try t.expectEqualStrings("a", ok.result.?.object.get("id").?.string);
    const bad = try parseControlReply(alloc, "{\"pearl\":1,\"id\":\"1\",\"ok\":false,\"err\":{\"code\":\"Locked\"}}\n");
    try t.expect(!bad.ok);
    try t.expectEqualStrings("Locked", bad.code.?);
    try t.expectError(error.InvalidReply, parseControlReply(alloc, "{\"pearl\":1,\"id\":\"1\",\"ok\":true}\n"));
    const status = try parseStatus(try std.json.parseFromSliceLeaky(std.json.Value, alloc, "{\"available\":true,\"locked\":false,\"store\":\"/tmp/n\",\"summary\":{\"total\":1}}", .{}));
    try t.expect(status.available and !status.locked);
    try t.expectEqualStrings("/tmp/n", status.store.?);
    try t.expectError(error.InvalidReply, parseStatus(try std.json.parseFromSliceLeaky(std.json.Value, alloc, "{\"available\":\"yes\"}", .{})));
    const session = "0123456789abcdef0123456789abcdef";
    const display = "/run/user/1/wayland-1";
    const small: NewOptions = .{ .text = "hello", .color = .pink, .output = "DP-1" };
    try t.expect(newFitsInline(alloc, session, display, small));
    const huge_text = try alloc.alloc(u8, model.max_body_bytes);
    @memset(huge_text, 'x');
    const huge: NewOptions = .{ .text = huge_text };
    try t.expect(!newFitsInline(alloc, session, display, huge));
    const staged_frame = try controlFrame(alloc, newRequest(session, display, huge, null, "0123456789abcdef0123456789abcdef"));
    try t.expect(fitsFrame(staged_frame));
    const staged_req = try protocol.parse(alloc, staged_frame[0 .. staged_frame.len - 1]);
    try t.expectEqual(protocol.Op.notes_new, staged_req.op);
    try t.expectEqualStrings("0123456789abcdef0123456789abcdef", staged_req.blob.?);
    const argv = try boardHelperArgv(alloc, "/usr/bin/pearl-notes", "note123", "/tmp/store");
    try expectArgvEqual(&.{ "/usr/bin/pearl-notes", "--board", "--open", "note123", "--store", "/tmp/store" }, argv);
    const board_argv = try boardHelperArgv(alloc, "pearl-notes", null, "/tmp/store");
    try expectArgvEqual(&.{ "pearl-notes", "--board", "--store", "/tmp/store" }, board_argv);
    const mutation_argv = try standaloneMutationArgv(alloc, "pearl-notes", "/tmp/store", .{ .new = .{ .text = "hello", .color = .pink, .output = "DP-1" } }, null);
    try expectArgvEqual(&.{ "pearl-notes", "--new", "--store", "/tmp/store", "--color", "pink", "--output", "DP-1", "--text", "hello" }, mutation_argv);
    const import_argv = try standaloneMutationArgv(alloc, "pearl-notes", "/tmp/store", .{ .import_ = .{ .path = "/tmp/in.json" } }, "/tmp/in.json");
    try expectArgvEqual(&.{ "pearl-notes", "--import", "--store", "/tmp/store", "--file", "/tmp/in.json" }, import_argv);
    try t.expectError(error.InvalidRequest, standaloneMutationArgv(alloc, "pearl-notes", "/tmp/store", .{ .board = .{} }, null));
    try t.expectEqualStrings("{\"opened\":\"note\",\"id\":\"note123\"}", try openResultJson(alloc, "note123"));
    try t.expectEqualStrings("{\"opened\":\"board\"}", try openResultJson(alloc, null));
}

test "routing distinguishes offline, shell and shell errors without fallback" {
    const t = std.testing;
    const ok = StatusProbe{ .ok = .{ .available = true, .locked = false, .store_match = true } };
    try t.expectEqual(Route.shell, route(false, true, ok));
    try t.expectEqual(Route.offline, route(true, true, ok));
    try t.expectEqual(Route.offline, route(false, false, ok));
    try t.expectEqual(Route.offline, route(false, true, .no_shell));
    try t.expectEqual(Route.offline, route(false, true, .not_queried));
    try t.expectEqual(Route.offline, route(false, true, .{ .ok = .{ .available = true, .locked = false, .store_match = false } }));
    try t.expectEqual(Route.offline, route(false, true, .{ .ok = .{ .available = true, .locked = false, .store_match = false } }));
    const locked = route(false, true, .{ .ok = .{ .available = true, .locked = true, .store_match = true } });
    try t.expectEqualStrings("Locked", locked.error_code);
    const unavailable = route(false, true, .{ .ok = .{ .available = false, .locked = false, .store_match = true } });
    try t.expectEqualStrings("Unavailable", unavailable.error_code);
    const shell_err = route(false, true, .{ .error_code = "StaleSession" });
    try t.expectEqualStrings("StaleSession", shell_err.error_code);
    // Even with explicit --store or a missing environment, an attempted shell
    // error is never silently downgraded to offline; callers never probe then.
    try t.expectEqualStrings("InvalidReply", route(false, true, .{ .error_code = "InvalidReply" }).error_code);
}

test "offline error mapping matches control domain codes" {
    const t = std.testing;
    try t.expectEqualStrings("NotesBusy", errorCode(error.NotesBusy));
    try t.expectEqualStrings("NoteNotFound", errorCode(error.NoteNotFound));
    try t.expectEqualStrings("InvalidColor", errorCode(error.UnknownColor));
    try t.expectEqualStrings("ExportTooLarge", errorCode(error.TransferTooLarge));
    try t.expectEqualStrings("ExportTooLarge", errorCode(error.FileTooBig));
    try t.expectEqualStrings("NoSpaceLeft", errorCode(error.NoSpaceLeft));
    try t.expectEqualStrings("BodyTooLong", errorCode(error.BodyTooLong));
    try t.expectEqualStrings("InvalidRequest", errorCode(error.MissingValue));
}

test "notes parser accepts new syntax and rejects legacy flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const t = std.testing;
    try t.expectEqual(Command.help, try parse(alloc, &.{"--help"}));
    const made = (try parse(alloc, &.{ "--store", "/tmp/notes", "new", "buy", "milk", "--color", "pink", "--output", "DP-1" })).new;
    try t.expectEqualStrings("/tmp/notes", made.store_path.?);
    try t.expectEqualStrings("buy milk", made.text.?);
    try t.expectEqual(model.Color.pink, made.color);
    try t.expectEqualStrings("DP-1", made.output);
    const listing = (try parse(alloc, &.{ "list", "--store", "/tmp/notes" })).list;
    try t.expectEqualStrings("/tmp/notes", listing.store_path.?);
    const board = (try parse(alloc, &.{ "--store", "/tmp/x", "board" })).board;
    try t.expectEqualStrings("/tmp/x", board.store_path.?);
    const opened = (try parse(alloc, &.{ "open", "note123" })).open;
    try t.expectEqualStrings("note123", opened.id.?);
    const exported = (try parse(alloc, &.{ "export", "/tmp/out.json" })).export_;
    try t.expectEqualStrings("/tmp/out.json", exported.path.?);
    const imported = (try parse(alloc, &.{ "import", "/tmp/out.json" })).import_;
    try t.expectEqualStrings("/tmp/out.json", imported.path);
    try t.expectError(error.UnknownOption, parse(alloc, &.{ "list", "--json" }));
    try t.expectError(error.UnknownOption, parse(alloc, &.{ "list", "--bogus" }));
    try t.expectError(error.UnknownOption, parse(alloc, &.{ "export", "--file", "/tmp/out.json" }));
    try t.expectError(error.InvalidColor, parse(alloc, &.{ "new", "--color", "chartreuse" }));
    try t.expectError(error.MissingFile, parse(alloc, &.{"import"}));
    try t.expectError(error.MissingValue, parse(alloc, &.{ "list", "--store" }));
    try t.expectError(error.UnexpectedArgument, parse(alloc, &.{ "list", "extra" }));
    try t.expectError(error.InvalidStorePath, parse(alloc, &.{ "--store", "relative", "list" }));
}

fn testEnv(alloc: std.mem.Allocator) std.process.Environ.Map {
    return std.process.Environ.Map.init(alloc);
}

test "offline notes commands emit control envelopes and respect locks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];
    const store1 = try std.fmt.allocPrint(alloc, "{s}/store1", .{base});
    const store2 = try std.fmt.allocPrint(alloc, "{s}/store2", .{base});
    const export_file = try std.fmt.allocPrint(alloc, "{s}/export.pearlnotes.json", .{base});
    var env = testEnv(alloc);

    const made = runOffline(alloc, io, try parse(alloc, &.{ "new", "Hello <world> & friends", "--color", "pink", "--output", "DP-1", "--store", store1 }), &env, 1_700_000_000);
    try t.expectEqual(@as(u8, 0), made.code);
    const made_parsed = try std.json.parseFromSlice(std.json.Value, alloc, made.out, .{});
    try t.expect(made_parsed.value.object.get("ok").?.bool);
    const made_result = made_parsed.value.object.get("result").?.object;
    const id = made_result.get("id").?.string;
    try t.expect(model.validId(id));
    try t.expectEqual(@as(i64, 1), made_result.get("summary").?.object.get("total").?.integer);

    const listed = runOffline(alloc, io, try parse(alloc, &.{ "list", "--store", store1 }), &env, 1_700_000_100);
    try t.expectEqual(@as(u8, 0), listed.code);
    const listed_parsed = try std.json.parseFromSlice(std.json.Value, alloc, listed.out, .{});
    const result = listed_parsed.value.object.get("result").?.object;
    const notes = result.get("notes").?.array.items;
    try t.expectEqual(@as(usize, 1), notes.len);
    try t.expectEqualStrings(id, notes[0].object.get("id").?.string);
    try t.expectEqualStrings("pink", notes[0].object.get("color").?.string);
    try t.expectEqualStrings("Hello <world> & friends", notes[0].object.get("preview").?.string);

    const exported = runOffline(alloc, io, try parse(alloc, &.{ "export", export_file, "--store", store1 }), &env, 1_700_000_200);
    try t.expectEqual(@as(u8, 0), exported.code);
    const exported_parsed = try std.json.parseFromSlice(std.json.Value, alloc, exported.out, .{});
    try t.expectEqual(@as(i64, 1), exported_parsed.value.object.get("result").?.object.get("notes").?.integer);

    const imported = runOffline(alloc, io, try parse(alloc, &.{ "import", export_file, "--store", store2 }), &env, 1_700_000_300);
    try t.expectEqual(@as(u8, 0), imported.code);
    const imported_parsed = try std.json.parseFromSlice(std.json.Value, alloc, imported.out, .{});
    try t.expectEqual(@as(i64, 1), imported_parsed.value.object.get("result").?.object.get("added").?.integer);

    var s = try store.Store.open(alloc, io, store1);
    defer s.close();
    var held = try s.lock();
    defer held.release();
    const blocked = runOffline(alloc, io, try parse(alloc, &.{ "new", "blocked", "--store", store1 }), &env, 1_700_000_500);
    try t.expectEqual(@as(u8, 4), blocked.code);
    const blocked_parsed = try std.json.parseFromSlice(std.json.Value, alloc, blocked.out, .{});
    try t.expectEqualStrings("NotesBusy", blocked_parsed.value.object.get("err").?.object.get("code").?.string);

    // PEARL_NOTES_DIR selects the store when --store is omitted.
    try env.put("PEARL_NOTES_DIR", store2);
    const env_list = runOffline(alloc, io, try parse(alloc, &.{"list"}), &env, 1_700_000_600);
    try t.expectEqual(@as(u8, 0), env_list.code);
    try t.expect(std.mem.indexOf(u8, env_list.out, id) != null);
}

test "open validation rejects missing ids and export streams the raw document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const target = try std.fmt.allocPrint(alloc, "{s}/store", .{path_buf[0..base_len]});
    var env = testEnv(alloc);
    const made = runOffline(alloc, io, try parse(alloc, &.{ "new", "hello", "--store", target }), &env, 1_700_000_000);
    try t.expectEqual(@as(u8, 0), made.code);
    const made_parsed = try std.json.parseFromSlice(std.json.Value, alloc, made.out, .{});
    const id = made_parsed.value.object.get("result").?.object.get("id").?.string;
    try openCheckAt(alloc, io, id, target, 1_700_000_100);
    try t.expectError(error.NoteNotFound, openCheckAt(alloc, io, "missing", target, 1_700_000_100));
    const streaming = runOffline(alloc, io, try parse(alloc, &.{ "export", "--store", target }), &env, 1_700_000_200);
    try t.expectEqual(@as(u8, 0), streaming.code);
    const export_parsed = try std.json.parseFromSlice(std.json.Value, alloc, streaming.out, .{});
    try t.expectEqualStrings("pearlnotes", export_parsed.value.object.get("format").?.string);
    const open_board = runOffline(alloc, io, try parse(alloc, &.{ "board", "--store", target }), &env, 1_700_000_300);
    try t.expectEqual(@as(u8, 3), open_board.code);
    try t.expect(std.mem.indexOf(u8, open_board.out, "DisplayUnavailable") != null);
}
