//! skwd-wall-v2 background supervision. A dedicated worker thread owns the
//! direct socket connection, event subscription, apply coalescing and still
//! publication; the GTK main thread only reads/writes fixed-size guarded state.
//! Pearl mode never creates the thread, probes the socket, resolves stills or
//! touches the published manifest.
const std = @import("std");
const glib = @import("glib2");
const background = @import("background_policy.zig");
const picker = @import("background_picker.zig");
const protocol = @import("skwd_wall_protocol.zig");
const client_mod = @import("skwd_wall_client.zig");
const still_policy = @import("skwd_wall_still.zig");
const manifest = @import("skwd_wall_manifest.zig");
const prefs_model = @import("preferences.zig");
const log = std.log.scoped(.config);
const a = std.heap.c_allocator;

fn FixedBuf(comptime cap: usize) type {
    return struct {
        data: [cap]u8 = undefined,
        len: usize = 0,
        const Self = @This();
        pub fn set(self: *Self, value: []const u8) void {
            const n = @min(value.len, cap);
            @memcpy(self.data[0..n], value[0..n]);
            self.len = n;
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.data[0..self.len];
        }
        pub fn clear(self: *Self) void {
            self.len = 0;
        }
    };
}

const max_targets = 32;

const ItemCopy = struct {
    valid: bool = false,
    kind: background.ItemKind = .static,
    path: FixedBuf(background.max_path) = .{},
    we_id: FixedBuf(background.max_we_id) = .{},

    fn set(self: *ItemCopy, item: background.Item) void {
        self.valid = true;
        self.kind = item.kind;
        self.path.set(item.path);
        self.we_id.set(item.we_id);
    }
    fn clear(self: *ItemCopy) void {
        self.valid = false;
        self.kind = .static;
        self.path.clear();
        self.we_id.clear();
    }
    fn view(self: *const ItemCopy) background.Item {
        return .{ .kind = self.kind, .path = self.path.slice(), .we_id = self.we_id.slice() };
    }
};

const TargetCopy = struct {
    output: FixedBuf(background.max_output) = .{},
    item: ItemCopy = .{},

    fn set(self: *TargetCopy, target: picker.Target) void {
        self.output.set(target.output);
        self.item.set(target.item);
    }
};

const OutputCopy = struct {
    connector: FixedBuf(background.max_output) = .{},
    kind: FixedBuf(32) = .{},
    path: FixedBuf(256) = .{},
    we_id: FixedBuf(background.max_we_id) = .{},
    fill: FixedBuf(32) = .{},
    still_kind: FixedBuf(32) = .{},
    connected: bool = false,
};

const clear_available = "skwd-walld is unavailable. Start it with: systemctl --user enable --now skwd-walld.service";

pub const Supervisor = struct {
    mutex: glib.Mutex = .{ .f_p = null },
    cond: glib.Cond = .{ .f_p = null, .f_i = .{ 0, 0 } },
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    notify_pending: std.atomic.Value(bool) = .init(false),
    active_fd: std.atomic.Value(i32) = .init(-1),
    effective_atomic: std.atomic.Value(u8) = .init(@backingInt(background.Renderer.pearl)),
    context: ?*anyopaque = null,
    on_change: ?*const fn (*anyopaque) void = null,
    runtime_dir: FixedBuf(1024) = .{},

    // Guarded state.
    provider: background.Provider = .pearl,
    availability: background.Availability = .pearl,
    effective_mode: background.Renderer = .pearl,
    version: FixedBuf(64) = .{},
    err: FixedBuf(256) = .{},
    applying: bool = false,
    applied: ItemCopy = .{},
    outputs: [protocol.max_outputs]OutputCopy = @splat(.{}),
    output_count: usize = 0,
    preferred: FixedBuf(background.max_output) = .{},

    targets: [max_targets]TargetCopy = @splat(.{}),
    target_count: usize = 0,
    targets_sig: u64 = 0,
    desired_gen: u64 = 0,
    manifest_gen: u64 = 0,
    refresh_gen: u64 = 0,
    force_retry: bool = false,
    has_targets: bool = false,
    pearl_cleared: bool = false,

    pub fn create(context: *anyopaque, on_change: *const fn (*anyopaque) void) !*Supervisor {
        const self = try a.create(Supervisor);
        self.* = .{ .context = context, .on_change = on_change };
        glib.Mutex.init(&self.mutex);
        glib.Cond.init(&self.cond);
        const runtime = glib.getUserRuntimeDir();
        self.runtime_dir.set(std.mem.span(runtime));
        return self;
    }

    fn lock(self: *Supervisor) void {
        glib.Mutex.lock(&self.mutex);
    }
    fn unlock(self: *Supervisor) void {
        glib.Mutex.unlock(&self.mutex);
    }

    pub fn effective(self: *const Supervisor) background.Renderer {
        const raw: u2 = @intCast(self.effective_atomic.load(.acquire));
        return @fromBackingInt(raw);
    }
    fn setEffectiveLocked(self: *Supervisor, mode: background.Renderer) void {
        self.effective_mode = mode;
        self.effective_atomic.store(@backingInt(mode), .release);
    }

    fn wake(self: *Supervisor) void {
        self.lock();
        const active = self.on_change != null;
        self.unlock();
        if (!active) return;
        if (!self.notify_pending.swap(true, .acq_rel)) _ = glib.idleAdd(notifyIdle, self);
    }
    fn notifyIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Supervisor = @ptrCast(@alignCast(data.?));
        self.notify_pending.store(false, .release);
        self.lock();
        const cb = self.on_change;
        const ctx = self.context;
        self.unlock();
        if (cb) |f| if (ctx) |c| f(c);
        return 0;
    }

    fn interrupt(self: *Supervisor) void {
        const fd = self.active_fd.load(.acquire);
        if (fd >= 0) _ = std.c.shutdown(fd, std.os.linux.SHUT.RDWR);
    }

    /// Main-thread configuration. Only `skwd_wall_v2` can start work; every
    /// Pearl state takes the earliest path to quiescence with no socket access.
    pub fn configure(self: *Supervisor, prefs: prefs_model.Preferences) void {
        if (prefs.background.provider == .pearl) {
            var was = background.Provider.pearl;
            self.lock();
            was = self.provider;
            const had_thread = self.thread != null;
            const need_clear = !self.pearl_cleared;
            self.pearl_cleared = true;
            self.provider = .pearl;
            self.availability = .pearl;
            self.applying = false;
            self.err.clear();
            self.version.clear();
            self.desired_gen +%= 1;
            self.target_count = 0;
            self.has_targets = false;
            self.targets_sig = 0;
            self.manifest_gen +%= 1;
            self.applied.clear();
            self.output_count = 0;
            self.preferred.clear();
            self.setEffectiveLocked(.pearl);
            self.unlock();
            if (was != .pearl or need_clear) {
                // With a worker, it owns publication and clears the manifest
                // immediately after leaving its connection loop.
                if (!had_thread) manifest.clear(self.runtime_dir.slice());
                glib.Cond.signal(&self.cond);
                self.interrupt();
                self.wake();
            }
            return;
        }

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var list: std.ArrayList(picker.Target) = .empty;
        picker.targets(arena.allocator(), prefs, &list) catch list.clearRetainingCapacity();
        if (list.items.len > max_targets) list.shrinkRetainingCapacity(max_targets);

        var sig: u64 = 0;
        sig = hashBytes(sig, "targets");
        for (list.items) |target| {
            sig = hashBytes(sig, target.output);
            sig = hashBytes(sig, @tagName(target.item.kind));
            sig = hashBytes(sig, target.item.path);
            sig = hashBytes(sig, target.item.we_id);
        }

        var start_thread = false;
        var reset = false;
        var changed = false;
        var manifest_changed = false;
        self.lock();
        self.pearl_cleared = false;
        if (self.provider != .skwd_wall_v2) {
            reset = true;
            self.provider = .skwd_wall_v2;
            self.availability = .checking;
            self.err.clear();
            self.version.clear();
            self.applied.clear();
            self.output_count = 0;
            self.setEffectiveLocked(.fallback);
            self.applying = list.items.len > 0;
            changed = true;
        }
        if (self.targets_sig != sig or reset) {
            self.targets_sig = sig;
            self.target_count = list.items.len;
            self.has_targets = list.items.len > 0;
            for (list.items, 0..) |target, i| self.targets[i].set(target);
            if (!reset or list.items.len > 0) {
                self.desired_gen +%= 1;
                self.applying = list.items.len > 0;
                changed = true;
            } else self.desired_gen +%= 1;
        }
        if (!equalBuf(self.preferred.slice(), prefs.desktop_icons.output)) {
            self.preferred.set(prefs.desktop_icons.output);
            self.manifest_gen +%= 1;
            manifest_changed = true;
        }
        if (self.thread == null) {
            start_thread = true;
            changed = true;
        }
        self.unlock();

        if (start_thread) {
            const handle = std.Thread.spawn(.{}, workerLoop, .{self}) catch |err| {
                self.lock();
                self.availability = .unavailable;
                self.err.set(@errorName(err));
                self.setEffectiveLocked(.fallback);
                self.applying = false;
                self.unlock();
                log.warn("event=skwd-worker-unavailable error={s}", .{@errorName(err)});
                self.wake();
                return;
            };
            self.lock();
            self.thread = handle;
            self.unlock();
        }
        glib.Cond.signal(&self.cond);
        if (changed or manifest_changed) self.wake();
    }

    pub fn retry(self: *Supervisor) void {
        self.lock();
        if (self.provider != .skwd_wall_v2) {
            self.unlock();
            return;
        }
        self.force_retry = true;
        if (self.availability == .unavailable or self.availability == .unsupported) {
            self.availability = .checking;
            self.err.clear();
        }
        self.refresh_gen +%= 1;
        self.manifest_gen +%= 1;
        self.unlock();
        glib.Cond.signal(&self.cond);
        self.wake();
    }

    pub fn shutdown(self: *Supervisor) void {
        self.stop.store(true, .release);
        self.lock();
        self.on_change = null;
        self.context = null;
        self.provider = .pearl;
        self.unlock();
        glib.Cond.broadcast(&self.cond);
        self.interrupt();
        if (self.thread) |handle| {
            handle.join();
            self.thread = null;
        }
        _ = glib.idleRemoveByData(self);
        glib.Cond.clear(&self.cond);
        glib.Mutex.clear(&self.mutex);
    }

    pub fn snapshot(self: *Supervisor, alloc: std.mem.Allocator) !background.Status {
        self.lock();
        defer self.unlock();
        const outputs = try alloc.alloc(background.OutputSummary, self.output_count);
        for (self.outputs[0..self.output_count], outputs) |src, *dst| {
            dst.* = .{
                .connector = try alloc.dupe(u8, src.connector.slice()),
                .kind = try alloc.dupe(u8, src.kind.slice()),
                .path = try alloc.dupe(u8, src.path.slice()),
                .we_id = try alloc.dupe(u8, src.we_id.slice()),
                .fill = try alloc.dupe(u8, src.fill.slice()),
                .connected = src.connected,
                .still_kind = try alloc.dupe(u8, src.still_kind.slice()),
            };
        }
        const applied_item: ?background.Item = if (self.applied.valid) .{
            .kind = self.applied.kind,
            .path = try alloc.dupe(u8, self.applied.path.slice()),
            .we_id = try alloc.dupe(u8, self.applied.we_id.slice()),
        } else null;
        return .{
            .provider = self.provider,
            .effective = self.effective_mode,
            .availability = self.availability,
            .version = try alloc.dupe(u8, self.version.slice()),
            .@"error" = try alloc.dupe(u8, self.err.slice()),
            .applied_item = applied_item,
            .applying = self.applying,
            .outputs = outputs,
            .updated_ms = nowMs(),
        };
    }
};

fn nowMs() i64 {
    var clock: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &clock) != 0) return 0;
    return @intCast(@divTrunc(clock.sec *| std.time.ns_per_s +| clock.nsec, std.time.ns_per_ms));
}
fn equalBuf(lhs: []const u8, rhs: []const u8) bool {
    return std.mem.eql(u8, lhs, rhs);
}
fn hashBytes(seed: u64, value: []const u8) u64 {
    const len = std.mem.toBytes(@as(u64, @intCast(value.len)));
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(seed, &len), value);
}

fn errorName(err: anyerror) []const u8 {
    return @errorName(err);
}

fn setUnavailable(self: *Supervisor, availability: background.Availability, message: []const u8, clear_effective: bool) void {
    self.lock();
    self.availability = availability;
    self.err.set(message);
    self.applying = false;
    if (clear_effective) self.setEffectiveLocked(.fallback);
    self.output_count = 0;
    self.applied.clear();
    self.unlock();
    self.wake();
}

fn setConnected(self: *Supervisor, version: []const u8) void {
    self.lock();
    self.availability = .connected;
    self.version.set(version);
    self.err.clear();
    self.unlock();
    self.wake();
}

fn workerLoop(self: *Supervisor) void {
    // Wait for the first skwd selection. Pearl never spawns this thread.
    self.lock();
    while (!self.stop.load(.acquire) and self.provider == .pearl) glib.Cond.wait(&self.cond, &self.mutex);
    self.unlock();

    var backoff_ms: u64 = 300;
    while (!self.stop.load(.acquire)) {
        self.lock();
        const active = self.provider == .skwd_wall_v2;
        self.unlock();
        if (!active) {
            manifest.clear(self.runtime_dir.slice());
            self.lock();
            while (!self.stop.load(.acquire) and self.provider == .pearl) glib.Cond.wait(&self.cond, &self.mutex);
            self.unlock();
            backoff_ms = 300;
            continue;
        }
        var client = connectClient(self) catch |err| {
            const unsupported = err == error.UnsupportedProtocol or err == error.UnsupportedProtocolVersion or err == error.UnsupportedComponent;
            const message = switch (err) {
                error.Unavailable => "Cannot reach skwd-walld. " ++ clear_available,
                error.UnsupportedProtocol, error.UnsupportedProtocolVersion, error.UnsupportedComponent => "skwd-walld uses an unsupported protocol version.",
                error.Timeout => "Timed out connecting to skwd-walld.",
                else => errorName(err),
            };
            setUnavailable(self, if (unsupported) .unsupported else .unavailable, message, true);
            manifest.clear(self.runtime_dir.slice());
            if (!sleepBackoff(self, &backoff_ms)) break;
            continue;
        };
        defer client.deinit();
        defer self.active_fd.store(-1, .release);
        backoff_ms = 300;
        runConnection(self, &client) catch |err| {
            log.debug("event=skwd-connection-ended error={s}", .{@errorName(err)});
            self.lock();
            const still_selected = self.provider == .skwd_wall_v2;
            self.unlock();
            if (still_selected and !self.stop.load(.acquire)) {
                setUnavailable(self, .unavailable, "Connection to skwd-walld was lost. " ++ clear_available, true);
                manifest.clear(self.runtime_dir.slice());
                if (!sleepBackoff(self, &backoff_ms)) break;
            } else {
                manifest.clear(self.runtime_dir.slice());
            }
        };
    }
    self.lock();
    const was_selected = self.provider == .skwd_wall_v2;
    if (!was_selected) manifest.clear(self.runtime_dir.slice());
    self.unlock();
}

fn connectClient(self: *Supervisor) !client_mod.Client {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const env_sock = if (glib.getenv("SKWD_WALL_V2_SOCK")) |value| std.mem.span(value) else null;
    const runtime = self.runtime_dir.slice();
    const path = try protocol.socketPath(alloc, env_sock, runtime);
    var client = client_mod.Client.connect(path, client_mod.connect_timeout_ms) catch |err| return switch (err) {
        error.InvalidSocketPath, error.Unreachable, error.PeerRejected => error.Unavailable,
        error.Timeout => error.Timeout,
    };
    self.active_fd.store(client.fd, .release);
    errdefer {
        self.active_fd.store(-1, .release);
        client.deinit();
    }
    const status = client.status(alloc) catch |err| return switch (err) {
        error.UnsupportedProtocol, error.UnsupportedProtocolVersion, error.UnsupportedComponent => err,
        error.Timeout => error.Timeout,
        else => error.Unavailable,
    };
    client.subscribe(alloc) catch return error.Unavailable;
    self.lock();
    self.version.set(status.version);
    self.unlock();
    setConnected(self, status.version);
    return client;
}

fn sleepBackoff(self: *Supervisor, backoff_ms: *u64) bool {
    const target: u64 = backoff_ms.*;
    if (backoff_ms.* < 5000) backoff_ms.* = @min(5000, backoff_ms.* * 2);
    var waited: u64 = 0;
    while (waited < target) {
        if (self.stop.load(.acquire)) return false;
        self.lock();
        const keep = self.provider == .skwd_wall_v2;
        const forced = self.force_retry;
        if (forced) self.force_retry = false;
        self.unlock();
        if (!keep) return true;
        if (forced) {
            backoff_ms.* = 300;
            return true;
        }
        const slice: u64 = @min(50, target - waited);
        glib.usleep(@intCast(slice * 1000));
        waited += slice;
    }
    return true;
}

fn runConnection(self: *Supervisor, client: *client_mod.Client) !void {
    self.lock();
    const start_gen = self.desired_gen;
    self.unlock();
    var applied_gen: u64 = start_gen -% 1;
    self.lock();
    var published_gen: u64 = self.manifest_gen;
    const initial_refresh = self.refresh_gen;
    self.unlock();
    var refreshed: u64 = initial_refresh -% 1;
    var first = true;

    while (true) {
        if (self.stop.load(.acquire)) return error.Stopped;
        self.lock();
        const provider = self.provider;
        const desired_gen = self.desired_gen;
        const manifest_gen = self.manifest_gen;
        const refresh_gen = self.refresh_gen;
        const forced = self.force_retry;
        if (forced) self.force_retry = false;
        self.unlock();
        if (provider != .skwd_wall_v2) return error.ProviderChanged;

        // Coalesce applies: the newest desired generation wins and a stale
        // result is discarded without changing status or effective mode.
        if (desired_gen != applied_gen) {
            const outcome = applyDesired(self, client, desired_gen) catch |err| return err;
            if (outcome == .stale) continue;
            applied_gen = desired_gen;
            self.lock();
            self.manifest_gen +%= 1;
            self.unlock();
        }

        if (first or manifest_gen != published_gen or refresh_gen != refreshed) {
            if (first) first = false;
            published_gen = manifest_gen;
            refreshed = refresh_gen;
            refreshOutputs(self, client) catch |err| switch (err) {
                error.Disconnected, error.Timeout, error.RpcRejected => return err,
                else => {},
            };
        }

        // Wait for an event or a main-thread state change. The short poll lets
        // desired/manifest updates apply promptly without blocking shutdown.
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const event = client.readEvent(arena.allocator(), 100) catch |err| switch (err) {
            error.Timeout => null,
            else => return err,
        };
        if (event) |ev| {
            if (protocol.eventTriggersRefresh(ev.name)) {
                self.lock();
                self.refresh_gen +%= 1;
                self.unlock();
            }
        }
        if (client.takeRefresh()) {
            self.lock();
            self.refresh_gen +%= 1;
            self.unlock();
        }
    }
}

const ApplyOutcome = enum { applied, stale };

fn applyDesired(self: *Supervisor, client: *client_mod.Client, gen: u64) !ApplyOutcome {
    var local: [max_targets]TargetCopy = undefined;
    var count: usize = 0;
    self.lock();
    if (self.desired_gen != gen) {
        self.unlock();
        return .stale;
    }
    count = self.target_count;
    for (self.targets[0..count], 0..) |target, i| local[i] = target;
    self.unlock();

    if (count == 0) {
        self.lock();
        if (self.desired_gen == gen) {
            self.applying = false;
            self.err.clear();
            self.applied.clear();
            self.setEffectiveLocked(.skwd);
        }
        self.unlock();
        self.wake();
        return .applied;
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (local[0..count]) |*target| {
        const item = target.item.view();
        const output = target.output.slice();
        const result = client.apply(arena.allocator(), item, output) catch |err| return err;
        // Drop stale results as soon as the newest selection has superseded us.
        self.lock();
        const stale = self.desired_gen != gen or self.provider != .skwd_wall_v2;
        self.unlock();
        if (stale) return .stale;
        switch (result) {
            .ok => {},
            .rpc_error => |rpc| {
                var message: [256]u8 = undefined;
                const text = std.fmt.bufPrint(&message, "wall.apply failed ({d}): {s}", .{ rpc.code, rpc.message }) catch "wall.apply failed";
                self.lock();
                if (self.desired_gen == gen) {
                    self.err.set(truncateDisplay(text));
                    self.applying = false;
                    // Keep Pearl visible until an apply succeeds; if skwd was
                    // already painting, leave its previous successful item up.
                }
                self.unlock();
                self.wake();
                return .applied;
            },
        }
    }
    self.lock();
    if (self.desired_gen == gen) {
        self.applying = false;
        self.err.clear();
        self.applied.set(local[0].item.view());
        self.setEffectiveLocked(.skwd);
    }
    self.unlock();
    self.wake();
    return .applied;
}

fn refreshOutputs(self: *Supervisor, client: *client_mod.Client) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const outputs = try client.outputs(alloc);
    var needs_list = false;
    for (outputs) |output| {
        if (still_policy.outputKind(output) != .static) needs_list = true;
    }
    const items: []protocol.WallItem = if (needs_list) try client.list(alloc) else &.{};

    self.lock();
    const preferred = self.preferred.slice();
    var preferred_copy: [background.max_output]u8 = undefined;
    const preferred_len = @min(preferred.len, preferred_copy.len);
    @memcpy(preferred_copy[0..preferred_len], preferred[0..preferred_len]);
    self.unlock();

    manifest.publish(alloc, self.runtime_dir.slice(), preferred_copy[0..preferred_len], outputs, items) catch |err| {
        log.debug("event=skwd-manifest-publish-failed error={s}", .{@errorName(err)});
    };

    self.lock();
    const n = @min(outputs.len, protocol.max_outputs);
    self.output_count = n;
    for (outputs[0..n], 0..) |output, i| {
        const dst = &self.outputs[i];
        dst.connector.set(output.connector());
        dst.kind.set(output.kind);
        dst.path.set(truncateDisplay(output.path));
        dst.we_id.set(output.we_id);
        dst.fill.set(output.fill);
        dst.connected = output.connected;
        const choice = still_policy.resolveOutput(output, items);
        dst.still_kind.set(@tagName(choice.source));
    }
    self.unlock();
    self.wake();
}

fn truncateDisplay(value: []const u8) []const u8 {
    var end = @min(value.len, 256);
    while (end > 0 and !std.unicode.utf8ValidateSlice(value[0..end])) end -= 1;
    return value[0..end];
}
