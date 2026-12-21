//! `pearl-notes` command-line entry point.
//!
//! Read-only commands (`list`, `export`) take an atomic snapshot of the store.
//! Mutations (`new`, `import`, `open`, `--board`) are forwarded to the session
//! notes service when a Pearl session is reachable, so the running shell sees
//! them immediately; otherwise they run offline under the store lock.
const std = @import("std");
const glib = @import("glib2");
const cli = @import("cli.zig");
const rpc = @import("rpc.zig");
const store = @import("store.zig");

const a = std.heap.c_allocator;

fn env(name: [*:0]const u8) []const u8 {
    return if (glib.getenv(name)) |v| std.mem.span(v) else "";
}

fn writeOut(io: std.Io, bytes: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

fn writeErr(io: std.Io, bytes: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn fail(io: std.Io, alloc: std.mem.Allocator, code: u8, message: []const u8) noreturn {
    const text = std.fmt.allocPrint(alloc, "pearl-notes: {s}\n", .{message}) catch "pearl-notes: error\n";
    writeErr(io, text);
    std.process.exit(code);
}

/// Path of the running session's notes socket, or null when no Aqueous session
/// is reachable. Returns an owned sentinel string.
fn serviceSocket(alloc: std.mem.Allocator) ?[:0]u8 {
    const runtime = env("XDG_RUNTIME_DIR");
    const aqueous = env("AQUEOUS_SOCKET");
    if (runtime.len == 0 or aqueous.len == 0) return null;
    const session = rpc.helloSession(alloc, runtime, aqueous) orelse return null;
    return rpc.endpoint(alloc, runtime, session) catch null;
}

const Forwarded = union(enum) {
    offline,
    failed: []const u8,
    ok: []const u8,
};

fn forward(alloc: std.mem.Allocator, socket: [:0]const u8, request: []const u8) Forwarded {
    const raw = rpc.call(socket, alloc, request) catch |err| switch (err) {
        error.Connect, error.Socket => return .offline,
        else => return .{ .failed = "OutOfMemory" },
    };
    const reply = rpc.parseReply(alloc, raw) catch return .{ .failed = "OutOfMemory" };
    if (!reply.ok) return .{ .failed = reply.code orelse "ServiceError" };
    const result = reply.result orelse std.json.Value{ .null = {} };
    const text = std.json.Stringify.valueAlloc(alloc, result, .{}) catch return .{ .failed = "OutOfMemory" };
    return .{ .ok = text };
}

fn forwardNew(alloc: std.mem.Allocator, socket: [:0]const u8, cmd: cli.NewOptions) Forwarded {
    const output: ?[]const u8 = if (cmd.output.len == 0) null else cmd.output;
    const req = rpc.new_request.build(alloc, cmd.text, @tagName(cmd.color), output) catch return .{ .failed = "OutOfMemory" };
    return forward(alloc, socket, req);
}

fn forwardImport(alloc: std.mem.Allocator, socket: [:0]const u8, path: []const u8, io: std.Io) Forwarded {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(192 * 1024 * 1024)) catch |err| {
        return .{ .failed = errorName(err) };
    };
    const begin = rpc.requestSimple(alloc, .import_begin) catch return .{ .failed = "OutOfMemory" };
    switch (forward(alloc, socket, begin)) {
        .ok => {},
        .failed => |code| return .{ .failed = code },
        .offline => return .offline,
    }
    const chunk_raw: usize = 48 * 1024;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + chunk_raw, bytes.len);
        const encoded = alloc.alloc(u8, std.base64.standard.Encoder.calcSize(end - offset)) catch return .{ .failed = "OutOfMemory" };
        _ = std.base64.standard.Encoder.encode(encoded, bytes[offset..end]);
        const req = rpc.requestImportChunk(alloc, encoded) catch return .{ .failed = "OutOfMemory" };
        switch (forward(alloc, socket, req)) {
            .ok => {},
            .failed => |code| return .{ .failed = code },
            .offline => return .offline,
        }
        offset = end;
    }
    const commit = rpc.requestSimple(alloc, .import_commit) catch return .{ .failed = "OutOfMemory" };
    return forward(alloc, socket, commit);
}

fn errorName(err: anyerror) []const u8 {
    return @errorName(err);
}

fn failureMessage(alloc: std.mem.Allocator, raw: []const u8) []const u8 {
    const pairs = [_]struct { name: []const u8, err: anyerror }{
        .{ .name = "NotesBusy", .err = error.NotesBusy },
        .{ .name = "TooManyNotes", .err = error.TooManyNotes },
        .{ .name = "BodyTooLong", .err = error.BodyTooLong },
        .{ .name = "TooManyImages", .err = error.TooManyImages },
        .{ .name = "ImageTooLarge", .err = error.ImageTooLarge },
        .{ .name = "StoreQuotaExceeded", .err = error.StoreQuotaExceeded },
        .{ .name = "InvalidImageData", .err = error.InvalidImageData },
        .{ .name = "CorruptExport", .err = error.CorruptExport },
        .{ .name = "InvalidExportFormat", .err = error.InvalidExportFormat },
        .{ .name = "InvalidExport", .err = error.InvalidExport },
        .{ .name = "DuplicateNoteId", .err = error.DuplicateNoteId },
        .{ .name = "NoteNotFound", .err = error.NoteNotFound },
        .{ .name = "NoNotes", .err = error.NoNotes },
        .{ .name = "UnsupportedSchema", .err = error.UnsupportedSchema },
        .{ .name = "FileNotFound", .err = error.FileNotFound },
        .{ .name = "AccessDenied", .err = error.AccessDenied },
        .{ .name = "Unavailable", .err = error.Unavailable },
        .{ .name = "InvalidColor", .err = error.UnknownColor },
        .{ .name = "InvalidRequest", .err = error.UnexpectedArgument },
        .{ .name = "OutOfMemory", .err = error.OutOfMemory },
        .{ .name = "ExportTooLarge", .err = error.ImageTooLarge },
    };
    for (pairs) |pair| if (std.mem.eql(u8, pair.name, raw)) return cli.explainError(pair.err);
    return std.fmt.allocPrint(alloc, "notes service error ({s})", .{raw}) catch "notes service error";
}

fn printJsonLine(io: std.Io, alloc: std.mem.Allocator, value: anytype) void {
    const text = std.json.Stringify.valueAlloc(alloc, value, .{}) catch return fail(io, alloc, 1, "out of memory");
    const line = std.fmt.allocPrint(alloc, "{s}\n", .{text}) catch return fail(io, alloc, 1, "out of memory");
    writeOut(io, line);
}

pub fn main(init: std.process.Init) void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(alloc) catch std.process.exit(2);
    const command = cli.parse(alloc, args[1..]) catch |err| {
        const msg = std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ cli.parseErrorText(err), cli.usage_text }) catch cli.usage_text;
        fail(io, alloc, 2, std.mem.trimEnd(u8, msg, "\n"));
    };
    const now_sec = cli.nowSeconds();

    // Snapshots and help never contact the service.
    switch (command) {
        .help, .version, .list, .export_ => {
            const outcome = cli.runOfflineArgs(alloc, io, args[1..], init.environ_map, now_sec);
            if (outcome.out.len > 0) writeOut(io, outcome.out);
            if (outcome.err.len > 0) writeErr(io, outcome.err);
            std.process.exit(outcome.code);
        },
        else => {},
    }

    const socket_opt = serviceSocket(alloc);
    if (socket_opt) |socket| {
        switch (command) {
            .new => |cmd| switch (forwardNew(alloc, socket, cmd)) {
                .ok => |result| {
                    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, result, .{}) catch return fail(io, alloc, 1, "service returned an invalid reply");
                    const id = if (parsed == .object) (if (parsed.object.get("id")) |v| (if (v == .string) v.string else "") else "") else "";
                    if (cmd.json) {
                        const summary = if (parsed == .object) parsed.object.get("summary") else null;
                        const Payload = struct { ok: bool = true, id: []const u8, summary: ?std.json.Value };
                        printJsonLine(io, alloc, Payload{ .id = id, .summary = summary });
                    } else {
                        writeOut(io, id);
                        writeOut(io, "\n");
                    }
                    std.process.exit(0);
                },
                .failed => |code| fail(io, alloc, 1, failureMessage(alloc, code)),
                .offline => {},
            },
            .import_ => |cmd| switch (forwardImport(alloc, socket, cmd.path, io)) {
                .ok => |result| {
                    if (cmd.json) {
                        writeOut(io, result);
                        writeOut(io, "\n");
                    } else {
                        const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, result, .{}) catch return fail(io, alloc, 1, "service returned an invalid reply");
                        const added = jsonInt(parsed, "added");
                        const total = jsonInt(parsed, "total");
                        const images = jsonInt(parsed, "written_images");
                        const line = std.fmt.allocPrint(alloc, "Imported {d} notes ({d} total, {d} new images)\n", .{ added, total, images }) catch return fail(io, alloc, 1, "out of memory");
                        writeOut(io, line);
                    }
                    std.process.exit(0);
                },
                .failed => |code| fail(io, alloc, 1, failureMessage(alloc, code)),
                .offline => {},
            },
            .board => switch (forward(alloc, socket, rpc.requestSimple(alloc, .board) catch return fail(io, alloc, 1, "out of memory"))) {
                .ok => {
                    writeOut(io, "opened notes board\n");
                    std.process.exit(0);
                },
                .failed => |code| fail(io, alloc, 1, failureMessage(alloc, code)),
                .offline => {},
            },
            .open => |cmd| {
                const req = rpc.requestOpen(alloc, cmd.id) catch return fail(io, alloc, 1, "out of memory");
                switch (forward(alloc, socket, req)) {
                    .ok => {
                        const line = if (cmd.id) |id| std.fmt.allocPrint(alloc, "opened note {s}\n", .{id}) catch "" else "opened notes board\n";
                        writeOut(io, line);
                        std.process.exit(0);
                    },
                    .failed => |code| fail(io, alloc, 1, failureMessage(alloc, code)),
                    .offline => {},
                }
            },
            else => {},
        }
    }

    switch (command) {
        .board, .open => {
            const outcome = @import("ui/board.zig").runStandalone(alloc, io, command, init.environ_map, now_sec);
            if (outcome.out.len > 0) writeOut(io, outcome.out);
            if (outcome.err.len > 0) writeErr(io, outcome.err);
            std.process.exit(outcome.code);
        },
        .new, .import_ => {
            const outcome = cli.runOfflineArgs(alloc, io, args[1..], init.environ_map, now_sec);
            if (outcome.out.len > 0) writeOut(io, outcome.out);
            if (outcome.err.len > 0) writeErr(io, outcome.err);
            std.process.exit(outcome.code);
        },
        else => std.process.exit(0),
    }
}

fn jsonInt(value: std.json.Value, key: []const u8) i64 {
    if (value != .object) return 0;
    const field = value.object.get(key) orelse return 0;
    return if (field == .integer) field.integer else 0;
}

/// Re-exported for the standalone board.
pub const notes_store = store;
