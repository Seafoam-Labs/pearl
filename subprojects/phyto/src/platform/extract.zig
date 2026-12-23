//! Progress-tracked archive work for the CLI tools Phyto drives directly.
//! file-roller keeps its own progress dialog; bsdtar, unzip and tar report
//! through a short-lived transfer notification card instead, so extraction and
//! compression stay cancellable and leave a final result even if the window
//! closes while the tool is running.
const std = @import("std");
const u = @import("../ui.zig");
const gio = u.gio;
const glib = u.glib;
const object = u.object;
const a = u.a;
const Window = @import("../window.zig").Window;
const notify = @import("notifications.zig");
const Extractor = @import("applications.zig").Extractor;

const Kind = enum { extract, compress };

/// No daemon ever answered the name watch; after a short grace period there is
/// no card to deliver and the short-lived reporter can be freed.
const no_daemon_grace_us: i64 = 1_000_000;
/// Upper bound for a straggling D-Bus call after completion (the longest call
/// timeout in notifications.zig is 3 s).
const settle_limit_us: i64 = 5_000_000;

const Job = struct {
    owner: *Window,
    reporter: notify.Reporter,
    kind: Kind,
    /// Destination folder (extract) or archive (compress) basename.
    target: [:0]u8,
    process: ?*gio.Subprocess = null,
    cancelled: bool = false,
    finished: bool = false,
    completed_at: i64 = 0,
};

/// Extract `path` into the already-created `dest_path` directory. `base` is the
/// archive's basename for the progress card; file-roller never reaches here.
pub fn start(owner: *Window, path: []const u8, dest_path: []const u8, base: []const u8, tool: Extractor) void {
    const source = a.dupeSentinel(u8, path, 0) catch unreachable;
    defer a.free(source);
    const dest = a.dupeSentinel(u8, dest_path, 0) catch unreachable;
    defer a.free(dest);
    const argv: [5][*:0]const u8 = switch (tool) {
        .file_roller => return,
        .bsdtar => .{ "bsdtar", "-xf", source, "-C", dest },
        .unzip => .{ "unzip", "-q", source, "-d", dest },
        .tar => .{ "tar", "-xf", source, "-C", dest },
    };
    var summary_buf: [512]u8 = undefined;
    const summary = std.fmt.bufPrint(&summary_buf, "Extracting {s}", .{base}) catch "Extracting archive";
    launch(owner, .extract, summary, &argv, std.fs.path.basename(dest_path), null);
}

/// Compress the selected `names` (basenames relative to `cwd`) into `dest_path`.
pub fn compress(owner: *Window, tool: Extractor, dest_path: []const u8, cwd: [*:0]const u8, names: []const [*:0]u8) void {
    if (names.len == 0) return;
    const dest = a.dupeSentinel(u8, dest_path, 0) catch unreachable;
    defer a.free(dest);
    var argv: std.ArrayList([*:0]const u8) = .empty;
    defer argv.deinit(a);
    argv.append(a, if (tool == .bsdtar) "bsdtar" else "tar") catch unreachable;
    argv.appendSlice(a, &.{ "-cJf", dest, "--" }) catch unreachable;
    for (names) |name| argv.append(a, name) catch unreachable;
    var summary_buf: [512]u8 = undefined;
    const summary = if (names.len == 1)
        std.fmt.bufPrint(&summary_buf, "Compressing {s}", .{std.mem.span(names[0])}) catch "Compressing files"
    else
        std.fmt.bufPrint(&summary_buf, "Compressing {d} items", .{names.len}) catch "Compressing files";
    launch(owner, .compress, summary, argv.items, std.fs.path.basename(dest_path), cwd);
}

fn launch(owner: *Window, kind: Kind, summary: []const u8, argv: []const [*:0]const u8, target: []const u8, cwd: ?[*:0]const u8) void {
    const launcher = gio.SubprocessLauncher.new(.{ .stdout_silence = true, .stderr_silence = true });
    defer launcher.unref();
    if (cwd) |dir| launcher.setCwd(dir);
    var args: std.ArrayList(?[*:0]const u8) = .empty;
    defer args.deinit(a);
    for (argv) |arg| args.append(a, arg) catch unreachable;
    args.append(a, null) catch unreachable;
    var err: ?*glib.Error = null;
    const process = launcher.spawnv(@ptrCast(args.items.ptr), &err) orelse {
        if (err) |e| {
            defer e.free();
            showFailure(owner, kind, e.f_message orelse genericFailure(kind));
        }
        return;
    };
    const job = a.create(Job) catch unreachable;
    job.* = .{
        .owner = owner,
        .kind = kind,
        .target = a.dupeSentinel(u8, target, 0) catch unreachable,
        .process = process,
        .reporter = notify.Reporter.init(@ptrCast(job), action),
    };
    // Like file operations, keep the app alive until the tool and the final
    // card settle; the window may close while an archive is still being built.
    owner.app.as(gio.Application).hold();
    var body_buf: [512]u8 = undefined;
    const body = switch (kind) {
        .extract => std.fmt.bufPrint(&body_buf, "Into {s}", .{target}) catch "Starting…",
        .compress => std.fmt.bufPrint(&body_buf, "Creating {s}", .{target}) catch "Starting…",
    };
    job.reporter.begin(summary, body, -1);
    process.waitCheckAsync(null, waitDone, job);
}

fn waitDone(source: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(data.?));
    const process: *gio.Subprocess = @ptrCast(@alignCast(source.?));
    var err: ?*glib.Error = null;
    const ok = process.waitCheckFinish(result, &err) != 0;
    defer if (err) |e| e.free();
    process.unref();
    job.process = null;
    job.finished = true;
    if (job.cancelled) {
        job.reporter.complete(switch (job.kind) {
            .extract => "Extract cancelled",
            .compress => "Compress cancelled",
        }, "Stopped");
    } else if (ok) {
        var body_buf: [512]u8 = undefined;
        const body = switch (job.kind) {
            .extract => std.fmt.bufPrint(&body_buf, "Extracted into {s}", .{job.target}) catch "Finished",
            .compress => std.fmt.bufPrint(&body_buf, "Created {s}", .{job.target}) catch "Finished",
        };
        job.reporter.complete(switch (job.kind) {
            .extract => "Extract complete",
            .compress => "Compress complete",
        }, body);
    } else {
        const message: [*:0]const u8 = if (err) |e| e.f_message orelse genericFailure(job.kind) else genericFailure(job.kind);
        job.reporter.complete(switch (job.kind) {
            .extract => "Extract failed",
            .compress => "Compress failed",
        }, std.mem.span(message));
        showFailure(job.owner, job.kind, message);
    }
    if (!job.owner.closed) job.owner.current().scheduleRefresh();
    job.completed_at = glib.getMonotonicTime();
    _ = glib.timeoutAdd(100, cleanup, job);
}

/// Notification action route: Cancel kills the running tool, the reserved card
/// click presents the originating window (matching file transfer cards).
fn action(context: *anyopaque, id: u32, key: []const u8) void {
    const job: *Job = @ptrCast(@alignCast(context));
    if (id == 0 or id != job.reporter.id) return;
    if (std.mem.eql(u8, key, "cancel")) {
        if (job.finished) return;
        job.cancelled = true;
        if (job.process) |p| p.forceExit();
    } else if (std.mem.eql(u8, key, "default")) {
        if (!job.owner.closed) job.owner.window.present();
    }
}

/// A short-lived Reporter must outlive its final Notify reply and capability
/// probe. Once it is idle (or no daemon ever appeared, or the straggler window
/// has elapsed) the job can release the app hold and free everything.
fn cleanup(data: ?*anyopaque) callconv(.c) c_int {
    const job: *Job = @ptrCast(@alignCast(data.?));
    const elapsed = glib.getMonotonicTime() - job.completed_at;
    const never_reached = !job.reporter.available and job.reporter.conn == null and
        !job.reporter.caps_pending and !job.reporter.inflight;
    if (!job.reporter.idle() and !(never_reached and elapsed > no_daemon_grace_us) and elapsed <= settle_limit_us) return 1;
    job.reporter.deinit();
    job.owner.app.as(gio.Application).release();
    a.free(job.target);
    a.destroy(job);
    return 0;
}

fn showFailure(owner: *Window, kind: Kind, text: [*:0]const u8) void {
    if (owner.closed) return;
    const title: [:0]const u8 = switch (kind) {
        .extract => @import("i18n").dtr("phyto", "Could not extract archive"),
        .compress => @import("i18n").dtr("phyto", "Could not create archive"),
    };
    owner.message(title, text);
}

fn genericFailure(kind: Kind) [:0]const u8 {
    return switch (kind) {
        .extract => @import("i18n").dtr("phyto", "The archive could not be extracted."),
        .compress => @import("i18n").dtr("phyto", "The archive could not be created."),
    };
}
