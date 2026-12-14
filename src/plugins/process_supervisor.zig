//! Supervisor-owned child processes for plugin process control. All mutation
//! runs on the GLib main context. Children are spawned with `gio.Subprocess`,
//! captured into bounded output rings, gracefully stopped (manifest signal +
//! finalize timeout) and force-killed on timeout or plugin stop/lock. Every child
//! is reaped; none outlive the table. The helper never forks.
const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const m = @import("model.zig");
const policy = @import("process_policy.zig");
const a = std.heap.c_allocator;
const log = std.log.scoped(.plugin_process);

const SIGINT = 2;
const SIGTERM = 15;

const Child = struct {
    handle: u32,
    process: *gio.Subprocess,
    cancel: *gio.Cancellable,
    stdout: policy.Ring,
    stderr: policy.Ring,
    state: m.ProcessState = .running,
    exit_code: i32 = 0,
    forced: bool = false,
    stop_timer: c_uint = 0,
    life_timer: c_uint = 0,
    stop_signal: m.StopSignal,
    stop_timeout_ms: u32,
    /// Outstanding async operations: stdout read, stderr read, wait. The child is
    /// freed only when all three have completed, so no callback touches freed memory.
    pending: u32 = 3,
    owner: *Table,

    fn complete(self: *Child) void {
        self.pending -= 1;
        if (self.pending == 0) self.destroy();
    }
    fn destroy(self: *Child) void {
        const owner = self.owner;
        if (self.stop_timer != 0) _ = glib.Source.remove(self.stop_timer);
        if (self.life_timer != 0) _ = glib.Source.remove(self.life_timer);
        for (owner.children.items, 0..) |c, i| if (c == self) {
            _ = owner.children.orderedRemove(i);
            break;
        };
        self.stdout.deinit(a);
        self.stderr.deinit(a);
        self.cancel.unref();
        self.process.unref();
        a.destroy(self);
        owner.release();
    }
    fn forceKill(self: *Child) void {
        self.forced = true;
        self.process.forceExit();
    }
};

pub const Table = struct {
    children: std.ArrayList(*Child) = .empty,
    next_handle: u32 = 1,
    recordings_dir: []const u8,
    refs: usize = 1,

    pub fn create(recordings_dir: []const u8) !*Table {
        const self = try a.create(Table);
        errdefer a.destroy(self);
        self.* = .{ .recordings_dir = try a.dupe(u8, recordings_dir) };
        return self;
    }
    pub fn retain(self: *Table) void {
        self.refs += 1;
    }
    pub fn release(self: *Table) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.children.deinit(a);
        a.free(self.recordings_dir);
        a.destroy(self);
    }
    fn activeCount(self: *const Table) usize {
        var n: usize = 0;
        for (self.children.items) |c| if (c.state == .running or c.state == .stopping) {
            n += 1;
        };
        return n;
    }
    fn find(self: *const Table, handle: u32) ?*Child {
        for (self.children.items) |c| if (c.handle == handle) return c;
        return null;
    }

    /// Spawn a declared process. `spec` is borrowed from the approved manifest;
    /// `args` are guest-supplied and validated against the schema. Returns a handle.
    pub fn start(self: *Table, spec: m.ProcessSpec, args: []const m.Setting) !u32 {
        if (self.activeCount() >= m.Limits.process_running) return error.LimitReached;
        const argv = try policy.buildArgv(a, spec, args, self.recordings_dir);
        defer policy.freeArgv(a, argv);
        const argv_z = try a.alloc(?[*:0]const u8, argv.len + 1);
        defer a.free(argv_z);
        for (argv, 0..) |arg, i| argv_z[i] = try a.dupeSentinel(u8, arg, 0);
        defer for (argv_z[0..argv.len]) |z| if (z) |p| a.free(std.mem.span(p));
        argv_z[argv.len] = null;
        var err: ?*glib.Error = null;
        const process = gio.Subprocess.newv(@ptrCast(argv_z.ptr), .{ .stdout_pipe = true, .stderr_pipe = true }, &err) orelse {
            if (err) |e| e.free();
            return error.SpawnFailed;
        };
        errdefer process.unref();
        const child = try a.create(Child);
        errdefer a.destroy(child);
        child.* = .{
            .handle = self.next_handle,
            .process = process,
            .cancel = gio.Cancellable.new(),
            .stdout = try policy.Ring.init(a, spec.max_output_bytes),
            .stderr = try policy.Ring.init(a, spec.max_output_bytes),
            .stop_signal = spec.stop_signal,
            .stop_timeout_ms = spec.stop_timeout_ms,
            .owner = self,
        };
        self.next_handle +%= 1;
        if (self.next_handle == 0) self.next_handle = 1;
        self.retain();
        try self.children.append(a, child);
        if (spec.timeout_ms > 0) child.life_timer = glib.timeoutAdd(spec.timeout_ms, lifeExpired, child);
        process.getStdoutPipe().?.readBytesAsync(16384, 0, child.cancel, stdoutChunk, child);
        process.getStderrPipe().?.readBytesAsync(16384, 0, child.cancel, stderrChunk, child);
        process.waitAsync(null, waited, child);
        return child.handle;
    }

    /// Graceful stop: send the manifest signal, then force-kill after the finalize
    /// timeout so a recorder can close its container.
    pub fn stop(self: *Table, handle: u32) !void {
        const child = self.find(handle) orelse return error.InvalidHandle;
        if (child.state != .running) return;
        child.state = .stopping;
        child.process.sendSignal(if (child.stop_signal == .sigint) SIGINT else SIGTERM);
        child.stop_timer = glib.timeoutAdd(child.stop_timeout_ms, stopExpired, child);
    }

    pub fn poll(self: *Table, handle: u32, alloc: std.mem.Allocator) !m.ProcessStatus {
        const child = self.find(handle) orelse return error.InvalidHandle;
        const out_buf = try alloc.alloc(u8, child.stdout.buf.len);
        const err_buf = try alloc.alloc(u8, child.stderr.buf.len);
        return .{
            .state = child.state,
            .exit_code = child.exit_code,
            .stdout = child.stdout.tail(out_buf),
            .stderr = child.stderr.tail(err_buf),
        };
    }

    /// Force-kill and reap every child (plugin stop/fail/lock/session loss).
    pub fn killAll(self: *Table) void {
        for (self.children.items) |c| {
            c.cancel.cancel();
            c.forceKill();
        }
    }

    fn lifeExpired(data: ?*anyopaque) callconv(.c) c_int {
        const child: *Child = @ptrCast(@alignCast(data.?));
        child.life_timer = 0;
        if (child.state == .running or child.state == .stopping) child.forceKill();
        return 0;
    }
    fn stopExpired(data: ?*anyopaque) callconv(.c) c_int {
        const child: *Child = @ptrCast(@alignCast(data.?));
        child.stop_timer = 0;
        if (child.state == .stopping) child.forceKill();
        return 0;
    }
    fn stdoutChunk(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        readChunk(@ptrCast(@alignCast(data.?)), result, true);
    }
    fn stderrChunk(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        readChunk(@ptrCast(@alignCast(data.?)), result, false);
    }
    fn readChunk(child: *Child, result: *gio.AsyncResult, is_stdout: bool) void {
        var err: ?*glib.Error = null;
        const stream = (if (is_stdout) child.process.getStdoutPipe() else child.process.getStderrPipe()) orelse {
            child.complete();
            return;
        };
        const bytes = stream.readBytesFinish(result, &err);
        if (err) |e| e.free();
        var count: usize = 0;
        if (bytes) |b| {
            defer b.unref();
            const ptr = b.getData(&count);
            if (count > 0) (if (is_stdout) &child.stdout else &child.stderr).write(ptr.?[0..count]);
        }
        if (bytes == null or count == 0 or child.cancel.isCancelled() != 0) {
            child.complete();
            return;
        }
        stream.readBytesAsync(16384, 0, child.cancel, if (is_stdout) stdoutChunk else stderrChunk, child);
    }
    fn waited(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const child: *Child = @ptrCast(@alignCast(data.?));
        var err: ?*glib.Error = null;
        _ = child.process.waitFinish(result, &err);
        if (err) |e| e.free();
        if (child.process.getIfExited() != 0) {
            child.exit_code = child.process.getExitStatus();
            child.state = .exited;
        } else if (child.process.getIfSignaled() != 0) {
            child.exit_code = 128 + child.process.getTermSig();
            child.state = if (child.forced) .killed else .failed;
        } else {
            child.state = .failed;
        }
        child.cancel.cancel();
        log.debug("event=plugin-process-exited handle={d} state={s} code={d}", .{ child.handle, @tagName(child.state), child.exit_code });
        child.complete();
    }
};
