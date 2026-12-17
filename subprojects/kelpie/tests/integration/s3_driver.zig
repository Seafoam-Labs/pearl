//! Headless driver for the app presigned-S3 transfer worker. Test-only: never
//! installed. Exercises the real s3_upload.zig worker against fake local S3
//! endpoints (upload/download/progress/cancel/modes/404) or a real presigned
//! URL in the opt-in dev e2e harness.

const std = @import("std");
const glib = @import("glib2");
const s3 = @import("s3_upload");

const allocator = std.heap.c_allocator;

const Args = struct {
    command: []const u8 = "",
    url: ?[]const u8 = null,
    file: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    size_bytes: ?u64 = null,
    cache_root: ?[]const u8 = null,
    attachment_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    allow_insecure_http: bool = false,
    connect_timeout_ms: u32 = 10_000,
    timeout_ms: u32 = 120_000,
    cancel_on_progress: bool = false,
    cancel_immediately: bool = false,
    token: u64 = 1,
};

fn failUsage(message: []const u8) noreturn {
    glib.printerr("s3-driver: %s\n", message.ptr);
    std.process.exit(2);
}

fn requireValue(args: []const []const u8, index: *usize) []const u8 {
    if (index.* + 1 >= args.len) failUsage("missing option value");
    index.* += 1;
    return args[index.*];
}

fn parseArgs(raw: []const []const u8) !Args {
    var parsed: Args = .{};
    if (raw.len == 0) failUsage("missing command");
    parsed.command = raw[0];
    var index: usize = 1;
    while (index < raw.len) : (index += 1) {
        const arg = raw[index];
        if (std.mem.eql(u8, arg, "--url")) {
            parsed.url = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--file")) {
            parsed.file = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--content-type")) {
            parsed.content_type = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--size")) {
            parsed.size_bytes = try std.fmt.parseInt(u64, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--cache-root")) {
            parsed.cache_root = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--attachment-id")) {
            parsed.attachment_id = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--name")) {
            parsed.name = requireValue(raw, &index);
        } else if (std.mem.eql(u8, arg, "--allow-insecure-http")) {
            parsed.allow_insecure_http = true;
        } else if (std.mem.eql(u8, arg, "--connect-timeout-ms")) {
            parsed.connect_timeout_ms = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            parsed.timeout_ms = try std.fmt.parseInt(u32, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--cancel-on-progress")) {
            parsed.cancel_on_progress = true;
        } else if (std.mem.eql(u8, arg, "--cancel-immediately")) {
            parsed.cancel_immediately = true;
        } else if (std.mem.eql(u8, arg, "--token")) {
            parsed.token = try std.fmt.parseInt(u64, requireValue(raw, &index), 10);
        } else if (std.mem.eql(u8, arg, "--version")) {
            glib.print("%s", @as([*:0]const u8, "kelpie-s3-driver\n"));
            std.process.exit(0);
        } else {
            failUsage("unknown option");
        }
    }
    return parsed;
}

const Output = struct {
    ok: bool,
    outcome: []const u8,
    kind: ?[]const u8 = null,
    http_status: u16 = 0,
    bytes: u64 = 0,
    path: ?[]const u8 = null,
    progress_events: u32 = 0,
    token: u64 = 0,
};

const RunState = struct {
    loop: *glib.MainLoop,
    cancel: *s3.CancelToken,
    cancel_on_progress: bool,
    progress_events: u32 = 0,
    token: u64 = 1,
    done: bool = false,
    outcome: ?s3.Outcome = null,
    path: ?[]u8 = null,
};

fn progress(context: ?*anyopaque, _: u64, _: u64, _: u64) void {
    const state: *RunState = @ptrCast(@alignCast(context.?));
    state.progress_events += 1;
    if (state.cancel_on_progress) state.cancel.cancel();
}

fn completed(context: ?*anyopaque, _: u64, outcome: s3.Outcome) void {
    const state: *RunState = @ptrCast(@alignCast(context.?));
    state.done = true;
    state.outcome = outcome;
    if (outcome == .download_ok) {
        state.path = allocator.dupe(u8, outcome.download_ok.path) catch null;
    }
    state.loop.quit();
}

pub fn main(init: std.process.Init) void {
    const raw_args = init.minimal.args.toSlice(init.arena.allocator()) catch std.process.exit(2);
    const args = parseArgs(raw_args[1..]) catch failUsage("invalid arguments");
    const url = args.url orelse failUsage("--url is required");
    const token = allocator.create(s3.CancelToken) catch failUsage("out of memory");
    defer allocator.destroy(token);
    token.* = .{};

    var job: s3.Job = undefined;
    if (std.mem.eql(u8, args.command, "upload")) {
        job = .{ .upload = .{
            .url = url,
            .file_path = args.file orelse failUsage("upload requires --file"),
            .content_type = args.content_type orelse failUsage("upload requires --content-type"),
            .size_bytes = args.size_bytes orelse failUsage("upload requires --size"),
        } };
    } else if (std.mem.eql(u8, args.command, "download")) {
        job = .{ .download = .{
            .url = url,
            .cache_root = args.cache_root orelse failUsage("download requires --cache-root"),
            .attachment_id = args.attachment_id orelse failUsage("download requires --attachment-id"),
            .name = args.name orelse failUsage("download requires --name"),
        } };
    } else {
        failUsage("unknown command");
    }

    if (args.cancel_immediately) token.cancel();
    const loop = glib.MainLoop.new(null, 0);
    defer loop.unref();
    var state = RunState{
        .loop = loop,
        .cancel = token,
        .cancel_on_progress = args.cancel_on_progress,
        .token = args.token,
    };
    var worker = s3.Worker.init(.{
        .io = init.io,
        .allow_insecure_http = args.allow_insecure_http,
        .connect_timeout_ms = args.connect_timeout_ms,
        .total_timeout_ms = args.timeout_ms,
        .progress = .{ .context = &state, .function = progress },
    });
    worker.start() catch failUsage("could not start S3 worker");
    defer worker.deinit();
    worker.submit(job, .{
        .token = args.token,
        .cancel = token,
        .completion = .{ .context = &state, .function = completed },
    }) catch failUsage("could not queue transfer");
    loop.run();
    worker.stop();

    const outcome = state.outcome orelse failUsage("no result delivered");
    var output: Output = undefined;
    var ok = false;
    switch (outcome) {
        .upload_ok => |value| {
            ok = true;
            output = .{
                .ok = true,
                .outcome = "upload_ok",
                .bytes = value.bytes,
                .progress_events = state.progress_events,
                .token = state.token,
            };
        },
        .download_ok => |value| {
            ok = true;
            output = .{
                .ok = true,
                .outcome = "download_ok",
                .bytes = value.bytes,
                .path = state.path,
                .progress_events = state.progress_events,
                .token = state.token,
            };
        },
        .failure => |value| {
            output = .{
                .ok = false,
                .outcome = "failure",
                .kind = @tagName(value.kind),
                .http_status = value.http_status,
                .progress_events = state.progress_events,
                .token = state.token,
            };
        },
    }
    const json = std.json.Stringify.valueAlloc(allocator, output, .{ .whitespace = .minified }) catch
        failUsage("could not format result");
    const z = allocator.dupeSentinel(u8, json, 0) catch failUsage("out of memory");
    glib.print("%s\n", z.ptr);
    if (state.path) |path| allocator.free(path);
    allocator.free(json);
    allocator.free(z);
    std.process.exit(if (ok) 0 else 1);
}
