//! Presigned S3 transfer worker for the Kelpie app: PUT uploads and GET
//! downloads on one libcurl worker thread with progress/cancellation delivered
//! on the GLib main loop. No device-signing headers are ever sent to S3; the
//! only upload header is the exact Content-Type bound into the presigned URL.
//! HTTPS is mandatory (plain HTTP loopback is allowed only when the caller
//! enables `allow_insecure_http` from test hooks).

const std = @import("std");
const glib = @import("glib2");
const curl = @import("kelpie_curl");
const wire = @import("wire");
const rules = @import("attachment_rules.zig");

pub const max_queue_length: usize = 32;
pub const default_connect_timeout_ms: u32 = 10_000;
pub const default_total_timeout_ms: u32 = 120_000;
pub const max_download_bytes: u64 = wire.default_limits.max_attachment_bytes;

pub const FailureKind = enum {
    invalid_url,
    invalid_file,
    invalid_request,
    connect,
    timeout,
    reset,
    aborted,
    http,
    not_found,
    io,
    out_of_memory,
    other,
};

pub const UploadSpec = struct {
    url: []const u8,
    file_path: []const u8,
    content_type: []const u8,
    size_bytes: u64,
};

pub const DownloadSpec = struct {
    url: []const u8,
    cache_root: []const u8,
    attachment_id: []const u8,
    name: []const u8,
};

pub const Job = union(enum) {
    upload: UploadSpec,
    download: DownloadSpec,
};

pub const UploadOutcome = struct { bytes: u64 };
pub const DownloadOutcome = struct { path: []const u8, bytes: u64 };
pub const Failure = struct { kind: FailureKind, http_status: u16 = 0 };

pub const Outcome = union(enum) {
    upload_ok: UploadOutcome,
    download_ok: DownloadOutcome,
    failure: Failure,
};

pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
    }

    pub fn reset(self: *CancelToken) void {
        self.cancelled.store(false, .release);
    }

    fn isCancelled(self: *const CancelToken) bool {
        return self.cancelled.load(.acquire);
    }
};

pub const Completion = struct {
    context: ?*anyopaque = null,
    function: *const fn (?*anyopaque, u64, Outcome) void,
};

pub const ProgressCallback = struct {
    context: ?*anyopaque = null,
    function: *const fn (?*anyopaque, u64, u64, u64) void,
};

pub const SubmitOptions = struct {
    token: u64 = 0,
    cancel: ?*CancelToken = null,
    completion: Completion,
};

pub const WorkerOptions = struct {
    io: std.Io,
    allow_insecure_http: bool = false,
    connect_timeout_ms: u32 = default_connect_timeout_ms,
    total_timeout_ms: u32 = default_total_timeout_ms,
    main_context: ?*glib.MainContext = null,
    progress: ?ProgressCallback = null,
};

pub const SubmitError = error{ Stopped, QueueFull, OutOfMemory };

fn loopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "[::1]")) return true;
    return false;
}

/// Validate a presigned URL before handing it to libcurl. The URL must be
/// HTTPS, or plain HTTP to loopback when `allow_insecure_http` is set.
pub fn validPresignedUrl(url: []const u8, allow_insecure_http: bool) bool {
    if (url.len == 0 or url.len > wire.max_url_len) return false;
    if (!std.unicode.utf8ValidateSlice(url)) return false;
    for (url) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return false;
    }
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null) return false;
    if (uri.fragment != null) return false;
    here: {
        const host_component = uri.host orelse return false;
        if (std.mem.eql(u8, uri.scheme, "https")) {
            var buf: [256]u8 = undefined;
            const host = host_component.toRaw(&buf) catch return false;
            if (host.len == 0) return false;
            break :here;
        }
        if (std.mem.eql(u8, uri.scheme, "http")) {
            if (!allow_insecure_http) return false;
            var buf: [256]u8 = undefined;
            const host = host_component.toRaw(&buf) catch return false;
            if (!loopbackHost(host)) return false;
            break :here;
        }
        return false;
    }
    return true;
}

var curl_global_state = std.atomic.Value(u8).init(0);

fn ensureCurlGlobal() !void {
    while (true) {
        const state = curl_global_state.load(.acquire);
        if (state == 2) return;
        if (state == 0) {
            if (curl_global_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
                if (curl.curl_global_init(curl.CURL_GLOBAL_DEFAULT) == curl.CURLE_OK) {
                    curl_global_state.store(2, .release);
                    return;
                }
                curl_global_state.store(0, .release);
                return error.CurlInitFailed;
            }
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn setopt(handle: ?*curl.CURL, key: curl.CURLoption, value: anytype) !void {
    if (curl.curl_easy_setopt(handle, key, value) != curl.CURLE_OK) return error.CurlSetOpt;
}

fn mapCurlError(code: curl.CURLcode) FailureKind {
    return switch (code) {
        curl.CURLE_OPERATION_TIMEDOUT => .timeout,
        curl.CURLE_GOT_NOTHING, curl.CURLE_SEND_ERROR, curl.CURLE_RECV_ERROR, curl.CURLE_PARTIAL_FILE, curl.CURLE_WEIRD_SERVER_REPLY, curl.CURLE_HTTP2, curl.CURLE_HTTP2_STREAM => .reset,
        curl.CURLE_ABORTED_BY_CALLBACK, curl.CURLE_WRITE_ERROR, curl.CURLE_READ_ERROR => .aborted,
        curl.CURLE_COULDNT_RESOLVE_PROXY,
        curl.CURLE_COULDNT_RESOLVE_HOST,
        curl.CURLE_COULDNT_CONNECT,
        curl.CURLE_SSL_CONNECT_ERROR,
        curl.CURLE_PEER_FAILED_VERIFICATION,
        curl.CURLE_SSL_CACERT_BADFILE,
        curl.CURLE_SSL_CERTPROBLEM,
        curl.CURLE_SSL_CIPHER,
        curl.CURLE_USE_SSL_FAILED,
        curl.CURLE_UNSUPPORTED_PROTOCOL,
        curl.CURLE_URL_MALFORMAT,
        curl.CURLE_NOT_BUILT_IN,
        curl.CURLE_FAILED_INIT,
        curl.CURLE_SSL_PINNEDPUBKEYNOTMATCH,
        curl.CURLE_SSL_INVALIDCERTSTATUS,
        => .connect,
        else => .other,
    };
}

const CurlMode = enum { upload, download };

const TransferState = struct {
    io: std.Io,
    mode: CurlMode,
    cancel: ?*CancelToken,
    stopping: *const std.atomic.Value(bool),
    progress: ?ProgressCallback,
    token: u64,
    total: u64,
    last_posted: u64 = 0,
    read_file: ?std.Io.File = null,
    read_bytes: u64 = 0,
    write_file: ?std.Io.File = null,
    written: u64 = 0,
    failed: ?FailureKind = null,

    fn aborted(self: *const TransferState) bool {
        if (self.stopping.load(.acquire)) return true;
        if (self.cancel) |token| {
            if (token.isCancelled()) return true;
        }
        return false;
    }
};

const ProgressEvent = struct {
    token: u64,
    done: u64,
    total: u64,
    callback: ProgressCallback,
};

fn progressEventCallback(data: ?*anyopaque) callconv(.c) c_int {
    const event: *ProgressEvent = @ptrCast(@alignCast(data.?));
    defer std.heap.c_allocator.destroy(event);
    event.callback.function(event.callback.context, event.token, event.done, event.total);
    return 0;
}

fn uploadRead(
    buffer: [*c]u8,
    size: usize,
    nitems: usize,
    data: ?*anyopaque,
) callconv(.c) usize {
    const transfer: *TransferState = @ptrCast(@alignCast(data.?));
    if (transfer.aborted()) {
        transfer.failed = .aborted;
        return @intCast(curl.CURL_READFUNC_ABORT);
    }
    const want = std.math.mul(usize, size, nitems) catch {
        transfer.failed = .io;
        return @intCast(curl.CURL_READFUNC_ABORT);
    };
    if (want == 0) return 0;
    const file = transfer.read_file orelse return 0;
    const read = file.readStreaming(transfer.io, &.{buffer[0..want]}) catch |err| switch (err) {
        error.EndOfStream => return 0,
        else => {
            transfer.failed = .io;
            return @intCast(curl.CURL_READFUNC_ABORT);
        },
    };
    if (read == 0) return 0;
    transfer.read_bytes += read;
    return read;
}

fn uploadWrite(
    _: [*c]u8,
    size: usize,
    nitems: usize,
    _: ?*anyopaque,
) callconv(.c) usize {
    return std.math.mul(usize, size, nitems) catch 0;
}

fn downloadWrite(
    buffer: [*c]u8,
    size: usize,
    nitems: usize,
    data: ?*anyopaque,
) callconv(.c) usize {
    const transfer: *TransferState = @ptrCast(@alignCast(data.?));
    if (transfer.aborted()) {
        transfer.failed = .aborted;
        return 0;
    }
    const len = std.math.mul(usize, size, nitems) catch {
        transfer.failed = .io;
        return 0;
    };
    if (transfer.written + len > max_download_bytes) {
        transfer.failed = .invalid_file;
        return 0;
    }
    const file = transfer.write_file orelse {
        transfer.failed = .io;
        return 0;
    };
    file.writeStreamingAll(transfer.io, buffer[0..len]) catch {
        transfer.failed = .io;
        return 0;
    };
    transfer.written += len;
    return len;
}

// `CurlTransfer` bundles TransferState with the worker main context so the
// progress callback can enqueue main-loop events without a global.
const CurlTransfer = struct {
    state: TransferState,
    main_context: *glib.MainContext,

    fn maybeProgressOnMain(self: *CurlTransfer, done: u64, total: u64) void {
        const callback = self.state.progress orelse return;
        const effective_total = if (total != 0) total else self.state.total;
        if (effective_total == 0) return;
        if (done < effective_total and self.state.last_posted != 0) {
            const threshold = @max(effective_total / 100, 64 * 1024);
            if (done -| self.state.last_posted < threshold) return;
        }
        if (done == self.state.last_posted and done != effective_total) return;
        self.state.last_posted = done;
        const event = std.heap.c_allocator.create(ProgressEvent) catch return;
        event.* = .{
            .token = self.state.token,
            .done = @min(done, effective_total),
            .total = effective_total,
            .callback = callback,
        };
        glib.MainContext.invokeFull(
            self.main_context,
            glib.PRIORITY_DEFAULT,
            progressEventCallback,
            event,
            null,
        );
    }
};

// Keep the curl progress callback typed on CurlTransfer rather than the plain
// state so progress events carry the worker's main context.
fn curlProgressCb(
    data: ?*anyopaque,
    dltotal: curl.curl_off_t,
    dlnow: curl.curl_off_t,
    ultotal: curl.curl_off_t,
    ulnow: curl.curl_off_t,
) callconv(.c) c_int {
    const transfer: *CurlTransfer = @ptrCast(@alignCast(data.?));
    if (transfer.state.aborted()) {
        transfer.state.failed = .aborted;
        return 1;
    }
    switch (transfer.state.mode) {
        .upload => {
            const done: u64 = if (ulnow > 0) @intCast(ulnow) else transfer.state.read_bytes;
            const total: u64 = if (ultotal > 0) @intCast(ultotal) else transfer.state.total;
            transfer.maybeProgressOnMain(done, total);
        },
        .download => {
            const done: u64 = if (dlnow > 0) @intCast(dlnow) else transfer.state.written;
            const total: u64 = if (dltotal > 0) @intCast(dltotal) else 0;
            transfer.maybeProgressOnMain(done, if (total != 0) total else done);
        },
    }
    return 0;
}

const OwnedJob = struct {
    arena: std.heap.ArenaAllocator,
    job: Job,
    token: u64,
    cancel: ?*CancelToken,
    completion: Completion,
    outcome: Outcome = .{ .failure = .{ .kind = .other } },

    fn destroy(self: *OwnedJob) void {
        self.arena.deinit();
        std.heap.c_allocator.destroy(self);
    }
};

fn copyJob(allocator: std.mem.Allocator, job: Job) !Job {
    return switch (job) {
        .upload => |spec| .{ .upload = .{
            .url = try allocator.dupe(u8, spec.url),
            .file_path = try allocator.dupe(u8, spec.file_path),
            .content_type = try allocator.dupe(u8, spec.content_type),
            .size_bytes = spec.size_bytes,
        } },
        .download => |spec| .{ .download = .{
            .url = try allocator.dupe(u8, spec.url),
            .cache_root = try allocator.dupe(u8, spec.cache_root),
            .attachment_id = try allocator.dupe(u8, spec.attachment_id),
            .name = try allocator.dupe(u8, spec.name),
        } },
    };
}

fn createOwnedJob(job: Job, options: SubmitOptions) !*OwnedJob {
    const allocator = std.heap.c_allocator;
    const owned = try allocator.create(OwnedJob);
    errdefer allocator.destroy(owned);
    owned.* = .{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .job = undefined,
        .token = options.token,
        .cancel = options.cancel,
        .completion = options.completion,
    };
    errdefer owned.arena.deinit();
    owned.job = try copyJob(owned.arena.allocator(), job);
    return owned;
}

fn resultCallback(data: ?*anyopaque) callconv(.c) c_int {
    const job: *OwnedJob = @ptrCast(@alignCast(data.?));
    const completion = job.completion;
    const token = job.token;
    const outcome = job.outcome;
    completion.function(completion.context, token, outcome);
    job.destroy();
    return 0;
}

pub const Worker = struct {
    io: std.Io,
    allow_insecure_http: bool,
    connect_timeout_ms: u32,
    total_timeout_ms: u32,
    main_context: *glib.MainContext,
    progress: ?ProgressCallback,
    mutex: glib.Mutex = undefined,
    cond: glib.Cond = undefined,
    queue: std.ArrayList(*OwnedJob) = .empty,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    initialized: bool = false,
    started: bool = false,

    pub fn init(options: WorkerOptions) Worker {
        return .{
            .io = options.io,
            .allow_insecure_http = options.allow_insecure_http,
            .connect_timeout_ms = options.connect_timeout_ms,
            .total_timeout_ms = options.total_timeout_ms,
            .main_context = options.main_context orelse glib.MainContext.default(),
            .progress = options.progress,
        };
    }

    pub fn start(self: *Worker) !void {
        if (self.started) return;
        try ensureCurlGlobal();
        if (!self.initialized) {
            glib.Mutex.init(&self.mutex);
            glib.Cond.init(&self.cond);
            self.initialized = true;
        }
        self.stopping.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        self.started = true;
    }

    pub fn submit(self: *Worker, job: Job, options: SubmitOptions) SubmitError!void {
        if (!self.initialized or self.stopping.load(.acquire)) return error.Stopped;
        const owned = createOwnedJob(job, options) catch return error.OutOfMemory;
        errdefer owned.destroy();
        glib.Mutex.lock(&self.mutex);
        if (self.stopping.load(.acquire)) {
            glib.Mutex.unlock(&self.mutex);
            return error.Stopped;
        }
        if (self.queue.items.len >= max_queue_length) {
            glib.Mutex.unlock(&self.mutex);
            return error.QueueFull;
        }
        self.queue.append(std.heap.c_allocator, owned) catch {
            glib.Mutex.unlock(&self.mutex);
            return error.OutOfMemory;
        };
        glib.Cond.signal(&self.cond);
        glib.Mutex.unlock(&self.mutex);
    }

    pub fn stop(self: *Worker) void {
        if (!self.started) return;
        self.stopping.store(true, .release);
        glib.Mutex.lock(&self.mutex);
        glib.Cond.broadcast(&self.cond);
        glib.Mutex.unlock(&self.mutex);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.started = false;
    }

    pub fn deinit(self: *Worker) void {
        self.stop();
        for (self.queue.items) |owned| owned.destroy();
        if (self.initialized) {
            glib.Cond.clear(&self.cond);
            glib.Mutex.clear(&self.mutex);
            self.initialized = false;
        }
        self.queue.deinit(std.heap.c_allocator);
        self.* = undefined;
    }

    fn popLocked(self: *Worker) ?*OwnedJob {
        if (self.queue.items.len == 0) return null;
        return self.queue.orderedRemove(0);
    }

    fn postResult(self: *Worker, owned: *OwnedJob) void {
        glib.MainContext.invokeFull(
            self.main_context,
            glib.PRIORITY_DEFAULT,
            resultCallback,
            owned,
            null,
        );
    }

    fn workerMain(self: *Worker) void {
        const handle = curl.curl_easy_init();
        defer if (handle) |h| curl.curl_easy_cleanup(h);
        while (true) {
            glib.Mutex.lock(&self.mutex);
            var owned: ?*OwnedJob = null;
            while (true) {
                owned = self.popLocked();
                if (owned != null) break;
                if (self.stopping.load(.acquire)) {
                    glib.Mutex.unlock(&self.mutex);
                    return;
                }
                glib.Cond.wait(&self.cond, &self.mutex);
            }
            glib.Mutex.unlock(&self.mutex);

            const job = owned.?;
            if (self.stopping.load(.acquire)) {
                job.destroy();
                continue;
            }
            job.outcome = self.runJob(handle, job) catch .{ .failure = .{ .kind = .other } };
            if (self.stopping.load(.acquire)) {
                job.destroy();
                continue;
            }
            self.postResult(job);
        }
    }

    fn runJob(self: *Worker, handle: ?*curl.CURL, owned: *OwnedJob) !Outcome {
        if (handle == null) return .{ .failure = .{ .kind = .connect } };
        const arena = owned.arena.allocator();
        return switch (owned.job) {
            .upload => |spec| try self.runUpload(handle, arena, spec, owned),
            .download => |spec| try self.runDownload(handle, arena, spec, owned),
        };
    }

    fn prepareHandle(
        self: *Worker,
        handle: ?*curl.CURL,
        url: []const u8,
        slist: ?*curl.curl_slist,
        transfer: *CurlTransfer,
    ) !void {
        // URL was already validated, but re-check before configuring curl.
        if (!validPresignedUrl(url, self.allow_insecure_http)) return error.InvalidUrl;
        const url_z = try std.heap.c_allocator.dupeSentinel(u8, url, 0);
        defer std.heap.c_allocator.free(url_z);
        const protocols: [*:0]const u8 = if (self.allow_insecure_http) "http,https" else "https";
        try setopt(handle, curl.CURLOPT_URL, url_z.ptr);
        try setopt(handle, curl.CURLOPT_PROTOCOLS_STR, protocols);
        try setopt(handle, curl.CURLOPT_REDIR_PROTOCOLS_STR, @as([*:0]const u8, "https"));
        try setopt(handle, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
        try setopt(handle, curl.CURLOPT_MAXREDIRS, @as(c_long, 0));
        try setopt(handle, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, @intCast(self.connect_timeout_ms)));
        try setopt(handle, curl.CURLOPT_TIMEOUT_MS, @as(c_long, @intCast(self.total_timeout_ms)));
        try setopt(handle, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
        try setopt(handle, curl.CURLOPT_PROXY, @as([*:0]const u8, ""));
        try setopt(handle, curl.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
        try setopt(handle, curl.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
        try setopt(handle, curl.CURLOPT_NOPROGRESS, @as(c_long, 0));
        try setopt(handle, curl.CURLOPT_XFERINFOFUNCTION, &curlProgressCb);
        try setopt(handle, curl.CURLOPT_XFERINFODATA, transfer);
        try setopt(handle, curl.CURLOPT_HTTPHEADER, slist);
    }

    fn runUpload(self: *Worker, handle: ?*curl.CURL, arena: std.mem.Allocator, spec: UploadSpec, owned: *OwnedJob) !Outcome {
        if (!validPresignedUrl(spec.url, self.allow_insecure_http)) return .{ .failure = .{ .kind = .invalid_url } };
        if (!wire.validContentType(spec.content_type)) return .{ .failure = .{ .kind = .invalid_request } };
        if (spec.size_bytes == 0 or spec.size_bytes > wire.default_limits.max_attachment_bytes)
            return .{ .failure = .{ .kind = .invalid_request } };
        const cwd = std.Io.Dir.cwd();
        const file = cwd.openFile(self.io, spec.file_path, .{}) catch return .{ .failure = .{ .kind = .invalid_file } };
        defer file.close(self.io);
        const stat = file.stat(self.io) catch return .{ .failure = .{ .kind = .invalid_file } };
        if (stat.kind != .file or stat.size != spec.size_bytes) return .{ .failure = .{ .kind = .invalid_file } };
        if (owned.cancel) |token| {
            if (token.isCancelled()) return .{ .failure = .{ .kind = .aborted } };
        }

        curl.curl_easy_reset(handle);
        var slist: ?*curl.curl_slist = null;
        defer if (slist) |list| curl.curl_slist_free_all(list);
        const header_text = try std.fmt.allocPrint(arena, "Content-Type: {s}", .{spec.content_type});
        const header_z = try arena.dupeSentinel(u8, header_text, 0);
        slist = curl.curl_slist_append(slist, header_z.ptr);
        if (slist == null) return .{ .failure = .{ .kind = .out_of_memory } };
        const expect_suppress: [:0]const u8 = "Expect:";
        const updated = curl.curl_slist_append(slist, expect_suppress.ptr);
        if (updated == null) return .{ .failure = .{ .kind = .out_of_memory } };
        slist = updated;

        var transfer = CurlTransfer{
            .state = .{
                .io = self.io,
                .mode = .upload,
                .cancel = owned.cancel,
                .stopping = &self.stopping,
                .progress = self.progress,
                .token = owned.token,
                .total = spec.size_bytes,
                .read_file = file,
            },
            .main_context = self.main_context,
        };
        self.prepareHandle(handle, spec.url, slist, &transfer) catch |err| return switch (err) {
            error.InvalidUrl => .{ .failure = .{ .kind = .invalid_url } },
            else => .{ .failure = .{ .kind = .other } },
        };
        try setopt(handle, curl.CURLOPT_UPLOAD, @as(c_long, 1));
        try setopt(handle, curl.CURLOPT_INFILESIZE_LARGE, @as(curl.curl_off_t, @intCast(spec.size_bytes)));
        try setopt(handle, curl.CURLOPT_READFUNCTION, &uploadRead);
        try setopt(handle, curl.CURLOPT_READDATA, &transfer.state);
        try setopt(handle, curl.CURLOPT_WRITEFUNCTION, &uploadWrite);
        try setopt(handle, curl.CURLOPT_WRITEDATA, &transfer.state);

        const performed = curl.curl_easy_perform(handle);
        if (performed != curl.CURLE_OK) {
            const kind = transfer.state.failed orelse mapCurlError(performed);
            return .{ .failure = .{ .kind = kind } };
        }
        var status_long: c_long = 0;
        _ = curl.curl_easy_getinfo(handle, curl.CURLINFO_RESPONSE_CODE, &status_long);
        const status: u16 = if (status_long >= 0 and status_long <= 599) @intCast(status_long) else 0;
        if (status < 200 or status >= 300) {
            return .{ .failure = .{ .kind = if (status == 404) .not_found else .http, .http_status = status } };
        }
        transfer.maybeProgressOnMain(spec.size_bytes, spec.size_bytes);
        return .{ .upload_ok = .{ .bytes = spec.size_bytes } };
    }

    fn runDownload(self: *Worker, handle: ?*curl.CURL, arena: std.mem.Allocator, spec: DownloadSpec, owned: *OwnedJob) !Outcome {
        if (!validPresignedUrl(spec.url, self.allow_insecure_http)) return .{ .failure = .{ .kind = .invalid_url } };
        const paths = rules.cachePaths(arena, spec.cache_root, spec.attachment_id, spec.name) catch
            return .{ .failure = .{ .kind = .invalid_request } };
        const cwd = std.Io.Dir.cwd();
        _ = cwd.createDirPathStatus(self.io, spec.cache_root, rules.cache_dir_mode) catch
            return .{ .failure = .{ .kind = .io } };
        cwd.setFilePermissions(self.io, spec.cache_root, rules.cache_dir_mode, .{}) catch {};
        _ = cwd.createDirPathStatus(self.io, paths.dir, rules.cache_dir_mode) catch
            return .{ .failure = .{ .kind = .io } };
        cwd.setFilePermissions(self.io, paths.dir, rules.cache_dir_mode, .{}) catch {};
        cwd.deleteFile(self.io, paths.part) catch {};

        const file = cwd.createFile(self.io, paths.part, .{
            .truncate = true,
            .permissions = rules.cache_file_mode,
        }) catch return .{ .failure = .{ .kind = .io } };
        var file_open = true;
        defer if (file_open) file.close(self.io);
        if (owned.cancel) |token| {
            if (token.isCancelled()) {
                file.close(self.io);
                file_open = false;
                cwd.deleteFile(self.io, paths.part) catch {};
                return .{ .failure = .{ .kind = .aborted } };
            }
        }

        curl.curl_easy_reset(handle);
        var transfer = CurlTransfer{
            .state = .{
                .io = self.io,
                .mode = .download,
                .cancel = owned.cancel,
                .stopping = &self.stopping,
                .progress = self.progress,
                .token = owned.token,
                .total = 0,
                .write_file = file,
            },
            .main_context = self.main_context,
        };
        self.prepareHandle(handle, spec.url, null, &transfer) catch |err| {
            file.close(self.io);
            file_open = false;
            cwd.deleteFile(self.io, paths.part) catch {};
            return switch (err) {
                error.InvalidUrl => .{ .failure = .{ .kind = .invalid_url } },
                else => .{ .failure = .{ .kind = .other } },
            };
        };
        try setopt(handle, curl.CURLOPT_HTTPGET, @as(c_long, 1));
        try setopt(handle, curl.CURLOPT_WRITEFUNCTION, &downloadWrite);
        try setopt(handle, curl.CURLOPT_WRITEDATA, &transfer.state);

        const performed = curl.curl_easy_perform(handle);
        if (performed != curl.CURLE_OK) {
            file.close(self.io);
            file_open = false;
            cwd.deleteFile(self.io, paths.part) catch {};
            const kind = transfer.state.failed orelse mapCurlError(performed);
            return .{ .failure = .{ .kind = kind } };
        }
        var status_long: c_long = 0;
        _ = curl.curl_easy_getinfo(handle, curl.CURLINFO_RESPONSE_CODE, &status_long);
        const status: u16 = if (status_long >= 0 and status_long <= 599) @intCast(status_long) else 0;
        if (status < 200 or status >= 300) {
            file.close(self.io);
            file_open = false;
            cwd.deleteFile(self.io, paths.part) catch {};
            return .{ .failure = .{ .kind = if (status == 404) .not_found else .http, .http_status = status } };
        }
        file.sync(self.io) catch {};
        file.setPermissions(self.io, rules.cache_file_mode) catch {};
        file.close(self.io);
        file_open = false;
        cwd.rename(paths.part, cwd, paths.file, self.io) catch {
            cwd.deleteFile(self.io, paths.part) catch {};
            return .{ .failure = .{ .kind = .io } };
        };
        cwd.setFilePermissions(self.io, paths.file, rules.cache_file_mode, .{}) catch {};
        transfer.maybeProgressOnMain(transfer.state.written, transfer.state.written);
        return .{ .download_ok = .{ .path = paths.file, .bytes = transfer.state.written } };
    }
};

const testing = std.testing;

test "presigned URL validation requires HTTPS except loopback test override" {
    try testing.expect(validPresignedUrl("https://s3.example.test/upload?X-Amz-Signature=abc", false));
    try testing.expect(validPresignedUrl("https://s3.example.test/upload", true));
    try testing.expect(!validPresignedUrl("http://127.0.0.1:9000/s3/upload", false));
    try testing.expect(validPresignedUrl("http://127.0.0.1:9000/s3/upload", true));
    try testing.expect(validPresignedUrl("http://localhost:9000/x", true));
    try testing.expect(validPresignedUrl("http://[::1]:9000/x", true));
    try testing.expect(!validPresignedUrl("http://s3.example.test/upload", true));
    try testing.expect(!validPresignedUrl("https://user:pass@s3.example.test/upload", true));
    try testing.expect(!validPresignedUrl("ftp://s3.example.test/upload", true));
    try testing.expect(!validPresignedUrl("https://s3.example.test/upload#frag", true));
    try testing.expect(!validPresignedUrl("https://s3.example.test/bad path", true));
    try testing.expect(!validPresignedUrl("", true));
}

test "worker rejects invalid URL and missing file without network" {
    const loop = glib.MainLoop.new(null, 0);
    defer loop.unref();
    var result: ?Outcome = null;
    const Catcher = struct {
        loop: *glib.MainLoop,
        result: *?Outcome,
        fn done(ctx: ?*anyopaque, _: u64, outcome: Outcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.result.* = outcome;
            self.loop.quit();
        }
    };
    var catcher = Catcher{ .loop = loop, .result = &result };
    var worker = Worker.init(.{
        .io = testing.io,
        .allow_insecure_http = false,
    });
    try worker.start();
    defer worker.deinit();

    try worker.submit(.{ .upload = .{
        .url = "http://127.0.0.1:1/upload",
        .file_path = "/does/not/matter.txt",
        .content_type = "text/plain",
        .size_bytes = 1,
    } }, .{ .completion = .{ .context = &catcher, .function = Catcher.done } });
    var spins: usize = 0;
    while (result == null and spins < 1000) : (spins += 1) {
        if (glib.MainContext.pending(null) != 0) {
            _ = glib.MainContext.iteration(null, 0);
        } else {
            std.Io.sleep(testing.io, std.Io.Duration.fromMilliseconds(1), .real) catch {};
        }
    }
    try testing.expect(result != null);
    try testing.expect(result.? == .failure);
    try testing.expectEqual(FailureKind.invalid_url, result.?.failure.kind);

    result = null;
    try worker.submit(.{ .upload = .{
        .url = "https://s3.example.test/upload",
        .file_path = "/does/not/exist.txt",
        .content_type = "text/plain",
        .size_bytes = 1,
    } }, .{ .completion = .{ .context = &catcher, .function = Catcher.done } });
    spins = 0;
    while (result == null and spins < 1000) : (spins += 1) {
        if (glib.MainContext.pending(null) != 0) {
            _ = glib.MainContext.iteration(null, 0);
        } else {
            std.Io.sleep(testing.io, std.Io.Duration.fromMilliseconds(1), .real) catch {};
        }
    }
    try testing.expect(result != null);
    try testing.expect(result.? == .failure);
    try testing.expectEqual(FailureKind.invalid_file, result.?.failure.kind);
}
