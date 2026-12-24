//! KDE Connect service ownership, protocol dispatch, settings and snapshots.
//!
//! Network links live in `transport.zig` and payload streams in `payload.zig`;
//! this module owns service state, pairing/device policy, hooks into Pearl's
//! notification/clipboard services and bounded status output. Actions report
//! queued packets honestly and never claim delivery before the peer confirms.
const std = @import("std");
const glib = @import("glib2");
const gio = @import("gio2");
const gobject = @import("gobject2");
const store = @import("../kdeconnect/store.zig");
const protocol = @import("../kdeconnect/protocol.zig");
const cert_mod = @import("../kdeconnect/cert.zig");
const device_mod = @import("../kdeconnect/device.zig");
const pairing = @import("../kdeconnect/pairing.zig");
const registry = @import("../kdeconnect/plugins/registry.zig");
const basic = @import("../kdeconnect/plugins/basic.zig");
const sms_model = @import("../kdeconnect/sms_model.zig");
const contacts = @import("../kdeconnect/contacts.zig");
const clipboard_plugin = @import("../kdeconnect/plugins/clipboard.zig");
const notification_plugin = @import("../kdeconnect/plugins/notification.zig");
const policy_mod = @import("../kdeconnect/policy.zig");
const transport_mod = @import("../kdeconnect/transport.zig");
const link_mod = @import("../kdeconnect/link.zig");
const payload_mod = @import("../kdeconnect/payload.zig");
const ownership = @import("view_ownership.zig");

pub const Owner = ownership.Owner;
pub const State = enum { disabled, stopped, conflict, running };
pub const Action = enum { pair, cancel_pair, accept_pair, reject_pair, unpair, connect, refresh, retry_conflict };

pub const SettingPatch = struct {
    device_name: ?[]const u8 = null,
    custom_addresses: ?[]const []const u8 = null,
    download_directory: ?[]const u8 = null,
    clipboard_send: ?bool = null,
    clipboard_receive: ?bool = null,
    indicator_mode: ?[]const u8 = null,
    notification_filters: ?[]const []const u8 = null,
    command_allowlist: ?[]const []const u8 = null,
};

pub const max_status_bytes = 8192;
const sms_refresh_interval_us: i64 = 5 * 1000 * 1000;

pub const Hooks = struct {
    context: ?*anyopaque = null,
    notify: ?*const fn (?*anyopaque, title: []const u8, body: []const u8, urgent: bool) void = null,
    clipboard_text: ?*const fn (?*anyopaque, text: []const u8) void = null,
    clipboard_image: ?*const fn (?*anyopaque, png: []const u8) void = null,
    notification: ?*const fn (?*anyopaque, HookNotification) ?u32 = null,
    notification_close: ?*const fn (?*anyopaque, pearl_id: u32) void = null,
    pair_request: ?*const fn (?*anyopaque, device_id: []const u8, device_name: []const u8, verification_key: []const u8, serial: u64) void = null,
    pair_request_close: ?*const fn (?*anyopaque, device_id: []const u8) void = null,
};

/// Injectable runner used by tests and embedders to observe firewall rules
/// without invoking pkexec. Production uses fixed argv through GIO; wire input
/// never selects a command, path, or rule.
pub const FirewallRunner = struct {
    context: ?*anyopaque = null,
    available: ?*const fn (?*anyopaque) bool = null,
    run: ?*const fn (?*anyopaque, rule: [:0]const u8) c_int = null,
};

const FirewallCommand = struct {
    owner: ?*KdeConnect,
    cancel: *gio.Cancellable,
    rule_index: usize,
};

pub const HookAction = struct { key: []const u8, label: []const u8 };

/// Mirrored phone notification passed to the host notification service.
pub const HookNotification = struct {
    device_id: []const u8,
    remote_id: []const u8,
    app_name: []const u8 = "",
    title: []const u8,
    body: []const u8,
    urgent: bool = false,
    replace_id: ?u32 = null,
    actions: []const HookAction = &.{},
    default_action: ?[]const u8 = null,
    replyable: bool = false,
    reply_id: ?[]const u8 = null,
};

pub const ReceivedAttachment = struct {
    file_name: []u8,
    bytes: []u8,
};

pub const MirroredNotice = struct {
    pearl_id: u32,
    app_name: []const u8,
    title: []const u8,
    body: []const u8,
    replyable: bool,
    received_ms: i64,
};

const RemoteAction = struct {
    key: device_mod.Text(256) = .{},
    label: device_mod.Text(160) = .{},
};

const RemoteNotice = struct {
    pearl_id: u32 = 0,
    device_id: device_mod.Text(38) = .{},
    remote_id: device_mod.Text(256) = .{},
    reply_id: device_mod.Text(256) = .{},
    default_action: device_mod.Text(256) = .{},
    actions: [8]RemoteAction = @splat(.{}),
    action_count: usize = 0,
    app_name: device_mod.Text(160) = .{},
    title: device_mod.Text(256) = .{},
    body: device_mod.Text(2048) = .{},
    received_ms: i64 = 0,
    /// Non-zero marks a local pairing-request prompt rather than a mirrored
    /// phone notification.
    pair_serial: u64 = 0,
};

const PayloadKind = enum { share_file, sms_attachment, share_file_out };

const PayloadSlot = struct {
    service: ?*KdeConnect = null,
    receiver: ?*payload_mod.Receive = null,
    sender: ?*payload_mod.Sender = null,
    kind: PayloadKind = .share_file,
    device_id: device_mod.Text(38) = .{},
    filename: device_mod.Text(255) = .{},
};

const LocalRead = struct { thread_id: i64, until_date: i64 };

const SmsCache = struct {
    device_id: device_mod.Text(38),
    thread: sms_model.Thread,
    contacts_cache: contacts.Cache,
    attachments: std.ArrayList(ReceivedAttachment) = .empty,
    attachment_bytes: usize = 0,
    rejected_messages: usize = 0,
    next_local_thread_id: i64 = -1,
    next_local_message_id: u64 = 1,
    local_read: std.ArrayList(LocalRead) = .empty,

    fn deinit(self: *SmsCache, allocator: std.mem.Allocator) void {
        for (self.attachments.items) |attachment| {
            allocator.free(attachment.file_name);
            allocator.free(attachment.bytes);
        }
        self.attachments.deinit(allocator);
        self.thread.deinit();
        self.contacts_cache.deinit();
        self.local_read.deinit(allocator);
        allocator.destroy(self);
    }

    fn isLocallyRead(self: *const SmsCache, thread_id: i64, date: i64) bool {
        for (self.local_read.items) |entry| {
            if (entry.thread_id == thread_id and date <= entry.until_date) return true;
        }
        return false;
    }
};

pub const KdeConnect = struct {
    allocator: std.mem.Allocator,
    context: ?*anyopaque = null,
    changed: ?*const fn (?*anyopaque) void = null,
    store: ?store.Store = null,
    state: State = .stopped,
    conflict_reason: ?[]const u8 = null,
    generation: u64 = 0,
    revision: u64 = 0,
    locked: bool = false,
    devices: device_mod.List = .{},
    interest: ownership.Interest = .{},
    operation_owner: ?Owner = null,
    pending: bool = false,
    err: ?[]const u8 = null,
    transport: ?*transport_mod.Transport = null,
    /// Network configuration; embedders and tests may point this at loopback
    /// ports before startTransport().
    hooks: Hooks = .{},
    conflict_retry: c_uint = 0,
    idle_check: c_uint = 0,
    sms: [16]?*SmsCache = @splat(null),
    remote_notices: [32]?*RemoteNotice = @splat(null),
    clipboard_echo: notification_plugin.EchoGuard = .{},
    payloads: [8]PayloadSlot = @splat(.{}),
    stopping: bool = false,
    ports: link_mod.Ports = .{},
    firewall_available: bool = false,
    firewall_busy: bool = false,
    firewall_status: []const u8 = "not_checked",
    firewall_err: ?[]const u8 = null,
    firewall_command: ?*FirewallCommand = null,
    firewall_runner: ?FirewallRunner = null,

    pub fn init(allocator: std.mem.Allocator, context: ?*anyopaque, changed: ?*const fn (?*anyopaque) void) KdeConnect {
        return .{ .allocator = allocator, .context = context, .changed = changed };
    }

    fn emit(self: *KdeConnect) void {
        self.generation +%= 1;
        if (self.changed) |callback| callback(self.context);
    }

    /// Load identity and settings, and start discovery only when a stored
    /// paired device needs live links. With no paired devices the transport
    /// wakes lazily when a UI view opens or discovery is explicitly requested.
    pub fn start(self: *KdeConnect, io: std.Io) !void {
        const config_home = try store.defaultConfigHome(self.allocator);
        defer self.allocator.free(config_home);
        const cache_home = try store.defaultCacheHome(self.allocator);
        defer self.allocator.free(cache_home);
        try self.startWithRoots(io, config_home, cache_home);
        if (self.hasPairedDevices()) self.startTransport();
    }

    /// Deterministic root injection for tests and embedders. This loads the
    /// identity and trusted devices without binding network sockets; call
    /// startTransport() when a live link is wanted.
    pub fn startWithRoots(self: *KdeConnect, io: std.Io, config_home: []const u8, cache_home: []const u8) !void {
        if (self.store == null) self.store = try store.Store.init(self.allocator, io, config_home, cache_home);
        try self.loadStoredDevices();
        self.state = .stopped;
        self.conflict_reason = null;
        self.err = null;
        self.cancelFirewall();
        self.firewall_err = null;
        self.refreshFirewallAvailability();
        if (self.firewall_available) self.firewall_status = "not_checked";
        self.emit();
    }

    fn firewallUfwPath(self: *KdeConnect) ?[:0]const u8 {
        if (self.firewall_runner) |runner| {
            if (runner.available) |available| {
                return if (available(runner.context)) policy_mod.firewall_ufw else null;
            }
            return policy_mod.firewall_ufw;
        }
        for (policy_mod.firewall_ufw_paths) |path| {
            if (std.c.access(path, std.c.X_OK) == 0) return path;
        }
        return null;
    }

    /// Refresh whether a ufw executable is present. Detection is read-only and
    /// never prompts or changes firewall state.
    pub fn refreshFirewallAvailability(self: *KdeConnect) void {
        const available = self.firewallUfwPath() != null;
        self.firewall_available = available;
        if (!available) {
            self.firewall_status = "unavailable";
            self.firewall_err = null;
        } else if (std.mem.eql(u8, self.firewall_status, "unavailable")) {
            self.firewall_status = "not_checked";
        }
    }

    fn cancelFirewall(self: *KdeConnect) void {
        if (self.firewall_command) |command| {
            self.firewall_command = null;
            command.owner = null;
            gio.Cancellable.cancel(command.cancel);
        }
        self.firewall_busy = false;
    }

    /// Apply only the fixed incoming allow rules through pkexec/ufw. This is
    /// explicit and opt-in; it never disables the firewall or uses --force.
    pub fn openFirewall(self: *KdeConnect, owner: Owner, generation: u64) !void {
        try self.checkView(owner, generation);
        if (self.firewall_busy) return error.Busy;
        if (self.firewallUfwPath() == null) {
            self.firewall_available = false;
            self.firewall_status = "unavailable";
            self.firewall_err = "ufw was not found. Configure your firewall manually.";
            self.emit();
            return error.FirewallUnavailable;
        }
        self.firewall_available = true;
        self.firewall_busy = true;
        self.firewall_err = null;
        self.firewall_status = "applying";
        self.emit();
        self.startFirewallRule(0) catch |err| {
            self.finishFirewall(null);
            return err;
        };
    }

    fn finishFirewall(self: *KdeConnect, code: ?c_int) void {
        self.firewall_busy = false;
        if (code) |value| {
            if (value == 0) {
                self.firewall_err = null;
                self.firewall_status = "applied";
            } else if (value == 126 or value == 127) {
                self.firewall_err = "Administrator authorization was denied or cancelled.";
                self.firewall_status = "denied";
            } else {
                self.firewall_err = "The firewall rules could not be applied.";
                self.firewall_status = "failed";
            }
        } else {
            self.firewall_err = "The firewall rules could not be applied.";
            self.firewall_status = "failed";
        }
        self.emit();
    }

    fn startFirewallRule(self: *KdeConnect, index: usize) !void {
        if (index >= policy_mod.firewall_rules.len) return error.InvalidState;
        if (self.firewall_runner) |runner| {
            if (runner.run) |run| {
                var current = index;
                while (current < policy_mod.firewall_rules.len) : (current += 1) {
                    const code = run(runner.context, policy_mod.firewall_rules[current]);
                    if (code != 0) {
                        self.finishFirewall(code);
                        return;
                    }
                }
                self.finishFirewall(0);
                return;
            }
        }
        const ufw_path = self.firewallUfwPath() orelse return error.FirewallUnavailable;
        const command = std.heap.c_allocator.create(FirewallCommand) catch return error.OutOfMemory;
        command.* = .{ .owner = self, .cancel = gio.Cancellable.new(), .rule_index = index };
        var argv = policy_mod.firewallArgv(ufw_path.ptr, policy_mod.firewall_rules[index].ptr);
        var err: ?*glib.Error = null;
        const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true, .stderr_pipe = true }, &err) orelse {
            if (err) |e| e.free();
            command.cancel.unref();
            std.heap.c_allocator.destroy(command);
            return error.FirewallUnavailable;
        };
        self.firewall_command = command;
        process.communicateUtf8Async(null, command.cancel, firewallDone, command);
    }

    fn firewallDone(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const command: *FirewallCommand = @ptrCast(@alignCast(data.?));
        const process = gobject.ext.cast(gio.Subprocess, source.?).?;
        var stdout: [*:0]u8 = undefined;
        var stderr: [*:0]u8 = undefined;
        var err: ?*glib.Error = null;
        const finished = process.communicateUtf8Finish(result, &stdout, &stderr, &err) != 0;
        if (err) |e| e.free();
        const code: ?c_int = if (finished and process.getIfExited() != 0) process.getExitStatus() else null;
        if (finished) {
            glib.free(stdout);
            glib.free(stderr);
        } else process.forceExit();
        process.unref();
        command.cancel.unref();
        const owner = command.owner;
        const index = command.rule_index;
        if (owner) |self| {
            if (self.firewall_command == command) {
                self.firewall_command = null;
            } else {
                std.heap.c_allocator.destroy(command);
                return;
            }
        }
        std.heap.c_allocator.destroy(command);
        const self = owner orelse return;
        if (self.stopping) {
            self.firewall_busy = false;
            return;
        }
        if (finished and code != null and code.? == 0) {
            if (index + 1 < policy_mod.firewall_rules.len) {
                self.startFirewallRule(index + 1) catch self.finishFirewall(null);
            } else {
                self.finishFirewall(0);
            }
        } else {
            self.finishFirewall(code);
        }
    }

    fn clearCaches(self: *KdeConnect) void {
        for (&self.sms) |*slot| if (slot.*) |cache| {
            cache.deinit(self.allocator);
            slot.* = null;
        };
    }

    fn smsCache(self: *KdeConnect, device_id: []const u8, create: bool) ?*SmsCache {
        for (self.sms) |slot| if (slot) |cache| {
            if (std.mem.eql(u8, cache.device_id.slice(), device_id)) return cache;
        };
        if (!create) return null;
        for (&self.sms) |*slot| {
            if (slot.* != null) continue;
            const cache = self.allocator.create(SmsCache) catch return null;
            cache.* = .{
                .device_id = device_mod.Text(38).init(device_id) catch {
                    self.allocator.destroy(cache);
                    return null;
                },
                .thread = sms_model.Thread.init(self.allocator),
                .contacts_cache = contacts.Cache.init(self.allocator),
            };
            slot.* = cache;
            return cache;
        }
        return null;
    }

    fn removeCache(self: *KdeConnect, device_id: []const u8) void {
        for (&self.sms) |*slot| if (slot.*) |cache| {
            if (std.mem.eql(u8, cache.device_id.slice(), device_id)) {
                cache.deinit(self.allocator);
                slot.* = null;
                return;
            }
        };
    }

    fn loadStoredDevices(self: *KdeConnect) !void {
        self.clearCaches();
        self.devices.clear(self.allocator);
        const current = if (self.store) |*value| value else return;
        const records = try current.loadDeviceRecords(self.allocator);
        defer self.allocator.free(records);
        for (records) |*record| {
            defer record.deinit();
            if (self.devices.count >= device_mod.List.max_devices) break;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var name: []const u8 = "Device";
            var device_type: protocol.DeviceType = .unknown;
            if (std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), record.metadata, .{})) |value| {
                if (value == .object) {
                    if (value.object.get("name")) |item| {
                        if (item == .string) name = item.string;
                    }
                    if (value.object.get("device_type")) |item| {
                        if (item == .string) device_type = protocol.DeviceType.parse(item.string);
                    }
                }
            } else |_| {}
            const device = try self.devices.allocate(self.allocator);
            errdefer self.devices.removeLast(self.allocator);
            device.id = try device_mod.Text(38).init(record.device_id);
            device.name = device_mod.Text(256).init(name) catch try device_mod.Text(256).init("Device");
            device.device_type = device_type;
            device.paired = true;
            try device.pairing_state.restore(self.allocator, &record.certificate);
        }
    }

    fn disconnectDevices(self: *KdeConnect) void {
        for (self.devices.items()) |device| {
            if (!device.reachable and device.state == .disconnected) continue;
            device.reachable = false;
            device.state = .disconnected;
            device.clearPeerCertificate(self.allocator);
        }
    }

    pub fn startTransport(self: *KdeConnect) void {
        const current = if (self.store) |*value| value else return;
        if (self.transport) |old| {
            self.transport = null;
            old.stop();
            self.disconnectDevices();
        }
        const incoming = registry.localCapabilities(self.allocator, .incoming) catch {
            self.enterConflict("capabilities_unavailable");
            return;
        };
        defer self.allocator.free(incoming);
        const outgoing = registry.localCapabilities(self.allocator, .outgoing) catch {
            self.enterConflict("capabilities_unavailable");
            return;
        };
        defer self.allocator.free(outgoing);
        const config: transport_mod.Config = .{
            .device_id = current.device_id,
            .device_name = current.settings.device_name,
            .device_type = .desktop,
            .incoming_capabilities = incoming,
            .outgoing_capabilities = outgoing,
            .ports = self.ports,
            .custom_addresses = current.settings.custom_addresses,
        };
        const result = transport_mod.start(config, &current.identity, .{
            .context = self,
            .discovery = onDiscovery,
            .identity = onIdentity,
            .packet = onPacket,
            .disconnected = onDisconnected,
            .conflict = onConflict,
            .tick = onTick,
        }) catch |err| {
            self.enterConflict(if (err == error.CertificateRejected) "certificate_unavailable" else "transport_unavailable");
            return;
        };
        switch (result) {
            .running => |transport| {
                self.transport = transport;
                self.state = .running;
                self.conflict_reason = null;
                self.err = null;
                self.emit();
            },
            .conflict => |reason| self.enterConflict(reason),
        }
    }

    fn enterConflict(self: *KdeConnect, reason: []const u8) void {
        self.disconnectDevices();
        self.state = .conflict;
        self.conflict_reason = reason;
        self.err = switch (reason[0]) {
            'b' => "Another Phone Connection service is running.",
            't' => "The Phone Connection control port is occupied.",
            'u' => "The Phone Connection discovery port is occupied.",
            'c' => "The Phone Connection identity certificate was rejected.",
            else => "The Phone Connection transport is unavailable.",
        };
        if (std.mem.eql(u8, reason, "bus_name_occupied")) {
            if (self.conflict_retry == 0) self.conflict_retry = glib.timeoutAddSeconds(2, conflictRetry, self);
        } else if (self.conflict_retry != 0) {
            _ = glib.Source.remove(self.conflict_retry);
            self.conflict_retry = 0;
        }
        self.emit();
    }

    fn conflictRetry(data: ?*anyopaque) callconv(.c) c_int {
        const self: *KdeConnect = @ptrCast(@alignCast(data.?));
        if (self.state != .conflict or !std.mem.eql(u8, self.conflict_reason orelse "", "bus_name_occupied")) {
            self.conflict_retry = 0;
            return 0;
        }
        self.startTransport();
        if (self.state == .running or !std.mem.eql(u8, self.conflict_reason orelse "", "bus_name_occupied")) {
            self.conflict_retry = 0;
            return 0;
        }
        return 1;
    }

    fn hasPairedDevices(self: *const KdeConnect) bool {
        for (self.devices.items()) |device| if (device.paired) return true;
        return false;
    }

    fn cancelIdleCheck(self: *KdeConnect) void {
        if (self.idle_check != 0) {
            _ = glib.Source.remove(self.idle_check);
            self.idle_check = 0;
        }
    }

    fn scheduleIdleCheck(self: *KdeConnect) void {
        if (self.idle_check != 0 or self.stopping) return;
        self.idle_check = glib.idleAdd(idleCheck, self);
    }

    fn stopIfIdle(self: *KdeConnect) void {
        if (self.stopping) return;
        if (self.interest.count() != 0 or self.hasPairedDevices()) return;
        if (self.state == .stopped and self.transport == null and self.devices.count == 0) return;
        self.stop();
    }

    /// Start the network transport on demand after the idle sleep.
    pub fn wake(self: *KdeConnect) void {
        if (self.stopping or self.locked or self.state == .disabled or self.store == null) return;
        if (self.state == .stopped) self.startTransport();
    }

    pub fn stop(self: *KdeConnect) void {
        self.stopping = true;
        self.cancelIdleCheck();
        self.revokeViewLeases();
        const firewall_was_busy = self.firewall_busy or self.firewall_command != null;
        self.cancelFirewall();
        if (firewall_was_busy) {
            self.firewall_status = "cancelled";
            self.firewall_err = "The firewall operation was cancelled.";
        } else {
            self.firewall_err = null;
            self.firewall_status = if (self.firewall_available) "not_checked" else "unavailable";
        }
        for (&self.payloads) |*slot| {
            if (slot.receiver) |receiver| {
                slot.receiver = null;
                payload_mod.cancel(receiver);
            }
            if (slot.sender) |sender| {
                slot.sender = null;
                payload_mod.cancelSender(sender);
            }
            slot.* = .{};
        }
        self.clearRemoteNotices(true);
        if (self.hooks.pair_request_close) |hook| hook(self.hooks.context, "");
        if (self.conflict_retry != 0) {
            _ = glib.Source.remove(self.conflict_retry);
            self.conflict_retry = 0;
        }
        if (self.transport) |transport| {
            self.transport = null;
            transport.stop();
        }
        self.clearCaches();
        self.state = .stopped;
        self.conflict_reason = null;
        self.err = null;
        self.devices.clear(self.allocator);
        self.operation_owner = null;
        self.pending = false;
        self.stopping = false;
        self.emit();
    }

    pub fn deinit(self: *KdeConnect) void {
        self.stop();
        if (self.store) |*value| value.deinit();
        self.store = null;
    }

    pub fn setLocked(self: *KdeConnect, locked: bool) void {
        if (self.locked == locked) return;
        self.locked = locked;
        if (locked) {
            if (self.firewall_busy or self.firewall_command != null) {
                self.cancelFirewall();
                self.firewall_status = "cancelled";
                self.firewall_err = "The Phone Connection service was locked.";
            }
            self.revokeViews();
            self.operation_owner = null;
            self.pending = false;
        }
        self.emit();
    }

    pub fn acquireView(self: *KdeConnect) !Owner {
        if (self.locked or self.state == .disabled) return error.Locked;
        return self.interest.acquire();
    }

    /// Acquire a UI view and wake idle discovery/pairing transport.
    pub fn openView(self: *KdeConnect) !Owner {
        const owner = try self.acquireView();
        self.wake();
        return owner;
    }

    pub fn releaseView(self: *KdeConnect, owner: Owner) void {
        if (!self.interest.release(owner)) return;
        if (self.operation_owner == owner) {
            self.operation_owner = null;
            self.pending = false;
        }
        if (self.interest.count() == 0) self.stopIfIdle();
    }

    fn revokeViewLeases(self: *KdeConnect) void {
        self.interest.revoke();
        self.operation_owner = null;
        self.pending = false;
    }

    pub fn revokeViews(self: *KdeConnect) void {
        self.revokeViewLeases();
        self.stopIfIdle();
    }

    fn checkView(self: *KdeConnect, owner: Owner, generation: u64) !void {
        if (self.locked) return error.Locked;
        if (!self.interest.contains(owner)) return error.InvalidView;
        if (generation != self.generation) return error.StaleGeneration;
    }

    pub fn action(self: *KdeConnect, owner: Owner, generation: u64, device_id: ?[]const u8, action_value: Action, serial: ?u64) !void {
        try self.checkView(owner, generation);
        if (action_value == .retry_conflict) {
            if (self.state != .conflict) return error.InvalidState;
            if (device_id != null or serial != null) return error.InvalidRequest;
            self.state = .stopped;
            self.conflict_reason = null;
            self.err = null;
            self.startTransport();
            return;
        }
        if (self.state != .running) return error.Unavailable;
        if (self.operation_owner != null and self.operation_owner != owner) return error.Busy;
        if (action_value == .refresh) {
            if (self.transport) |transport| transport.refresh();
            self.emit();
            return;
        }
        self.operation_owner = owner;
        self.pending = true;
        const id = device_id orelse {
            self.operation_owner = null;
            self.pending = false;
            return error.InvalidDevice;
        };
        const device = self.devices.find(id) orelse {
            self.operation_owner = null;
            self.pending = false;
            return error.DeviceNotFound;
        };
        const changed = self.performAction(device, action_value, serial) catch |err| {
            self.operation_owner = null;
            self.pending = false;
            return err;
        };
        self.operation_owner = null;
        self.pending = false;
        if (changed) self.emit();
    }

    fn saveDevice(self: *KdeConnect, device: *const device_mod.Device) !void {
        const current = if (self.store) |*value| value else return error.Unavailable;
        const certificate = device.pairing_state.pinned_certificate orelse return error.MissingCertificate;
        const metadata = try std.json.Stringify.valueAlloc(self.allocator, .{
            .name = device.name.slice(),
            .device_type = device.device_type.text(),
            .paired = device.paired,
        }, .{});
        defer self.allocator.free(metadata);
        try current.saveDevice(device.id.slice(), certificate, metadata);
    }

    fn sendEmpty(self: *KdeConnect, device_id: []const u8, packet_type: []const u8) !void {
        const transport = self.transport orelse return error.Unavailable;
        const encoded = try protocol.encodePacket(self.allocator, nowMillis(), packet_type, .{}, null, null);
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
    }

    fn requestInitialState(self: *KdeConnect, device: *device_mod.Device) void {
        if (!device.canSend(false)) return;
        const id = device.id.slice();
        if (device.pluginEnabled(.battery)) {
            const encoded = basic.encodeBatteryRequest(self.allocator, nowMillis()) catch return;
            defer self.allocator.free(encoded);
            if (self.transport) |transport| transport.sendPacket(id, encoded) catch {};
        }
        if (device.pluginEnabled(.connectivity_report)) {
            const encoded = basic.encodeConnectivityRequest(self.allocator, nowMillis()) catch return;
            defer self.allocator.free(encoded);
            if (self.transport) |transport| transport.sendPacket(id, encoded) catch {};
        }
        if (device.pluginEnabled(.sms)) {
            if (self.sendEmpty(id, sms_model.conversations_request_packet)) |_| {
                device.sms_last_sync_us = glib.getMonotonicTime();
            } else |_| {}
        }
        if (device.pluginEnabled(.contacts)) self.sendEmpty(id, contacts.request_all_uids_timestamps_packet_type) catch {};
        if (device.pluginEnabled(.clipboard)) {
            const enabled = if (self.store) |*value| value.settings.clipboard_send or value.settings.clipboard_receive else false;
            const encoded = clipboard_plugin.encodeConnect(self.allocator, nowMillis(), enabled) catch return;
            defer self.allocator.free(encoded);
            if (self.transport) |transport| transport.sendPacket(id, encoded) catch {};
        }
    }

    fn broadcastClipboardState(self: *KdeConnect) void {
        const settings = if (self.store) |*value| &value.settings else return;
        const enabled = settings.clipboard_send or settings.clipboard_receive;
        const transport = self.transport orelse return;
        const now = nowMillis();
        for (self.devices.items()) |device| {
            if (!device.canSend(self.locked) or !device.pluginEnabled(.clipboard)) continue;
            const encoded = clipboard_plugin.encodeConnect(self.allocator, now, enabled) catch continue;
            transport.sendPacket(device.id.slice(), encoded) catch {};
            self.allocator.free(encoded);
        }
    }

    fn sendPair(self: *KdeConnect, device_id: []const u8, accepted: bool, timestamp: ?i64) !void {
        const transport = self.transport orelse return error.Unavailable;
        const Body = struct { pair: bool, timestamp: ?i64 = null };
        const encoded = try protocol.encodePacket(self.allocator, nowMillis(), protocol.packet_pair, Body{ .pair = accepted, .timestamp = timestamp }, null, null);
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
    }

    fn performAction(self: *KdeConnect, device: *device_mod.Device, action_value: Action, serial: ?u64) !bool {
        switch (action_value) {
            .unpair => {
                if (self.store) |*value| try value.removeDevice(device.id.slice());
                device.pairing_state.unpair(self.allocator);
                device.clearPeerCertificate(self.allocator);
                device.paired = false;
                device.reachable = false;
                device.state = .disconnected;
                device.sms_last_sync_us = 0;
                if (self.transport) |transport| transport.dropDevice(device.id.slice());
                self.removeCache(device.id.slice());
                self.dropDeviceNotices(device.id.slice());
                self.cancelDevicePayloads(device.id.slice());
            },
            .accept_pair => {
                const requested = serial orelse return error.MissingPairingSerial;
                if (!device.pairing_state.pending() or device.pairing_state.serial != requested) return error.StalePairingRequest;
                try device.pairing_state.accept(self.allocator, requested, nowSeconds());
                device.clearPeerCertificate(self.allocator);
                device.paired = true;
                device.state = .connected;
                try self.saveDevice(device);
                self.closePairNotices(device.id.slice());
                if (self.transport) |transport| transport.markTrusted(device.id.slice());
                self.sendPair(device.id.slice(), true, null) catch {};
                self.requestInitialState(device);
            },
            .reject_pair => {
                const requested = serial orelse return error.MissingPairingSerial;
                if (!device.pairing_state.pending() or device.pairing_state.serial != requested) return error.StalePairingRequest;
                try device.pairing_state.reject(self.allocator, requested, nowSeconds());
                self.closePairNotices(device.id.slice());
                self.sendPair(device.id.slice(), false, null) catch {};
            },
            .cancel_pair => {
                const requested = serial orelse return error.MissingPairingSerial;
                if (device.pairing_state.serial != requested or !device.pairing_state.pending()) return error.StalePairingRequest;
                try device.pairing_state.cancel(self.allocator, requested, nowSeconds());
                self.closePairNotices(device.id.slice());
                self.sendPair(device.id.slice(), false, null) catch {};
            },
            .pair => {
                if (device.paired) return error.AlreadyPaired;
                if (device.pairing_state.pending()) return error.PairingPending;
                const peer = device.peer_certificate orelse return error.NotConnected;
                const current = if (self.store) |*value| value else return error.Unavailable;
                const local = &current.identity.certificate;
                const timestamp = nowSeconds();
                _ = try device.pairing_state.request(self.allocator, timestamp, timestamp, peer, local);
                self.sendPair(device.id.slice(), true, timestamp) catch |err| {
                    device.pairing_state.unpair(self.allocator);
                    return err;
                };
            },
            .connect, .refresh => {
                const transport = self.transport orelse return error.Unavailable;
                transport.refresh();
            },
            .retry_conflict => unreachable,
        }
        return true;
    }

    pub fn setPlugin(self: *KdeConnect, owner: Owner, generation: u64, device_id: []const u8, plugin: registry.Plugin, enabled: bool) !void {
        try self.checkView(owner, generation);
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        device.setEnabled(plugin, enabled);
        self.emit();
    }

    pub fn ringPhone(self: *KdeConnect, owner: Owner, generation: u64, device_id: []const u8) !void {
        try self.checkView(owner, generation);
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.findmyphone)) return error.PluginDisabled;
        const transport = self.transport orelse return error.Unavailable;
        const encoded = try basic.encodeFindMyPhone(self.allocator, nowMillis());
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
    }

    pub fn markThreadRead(self: *KdeConnect, device_id: []const u8, thread_id: i64) void {
        if (self.locked) return;
        const cache = self.smsCache(device_id, true) orelse return;
        var cutoff: i64 = 0;
        for (cache.thread.messages.items) |message| {
            if (message.thread_id != thread_id) continue;
            if (message.date > cutoff) cutoff = message.date;
        }
        var changed = false;
        var found = false;
        for (cache.local_read.items) |*entry| {
            if (entry.thread_id != thread_id) continue;
            found = true;
            if (cutoff > entry.until_date) {
                entry.until_date = cutoff;
                changed = true;
            }
            break;
        }
        if (!found) {
            cache.local_read.append(self.allocator, .{ .thread_id = thread_id, .until_date = cutoff }) catch {};
        }
        for (cache.thread.messages.items) |*message| {
            if (message.thread_id != thread_id) continue;
            if (message.message_type == 2 or message.read) continue;
            if (message.date <= cutoff) {
                message.read = true;
                changed = true;
            }
        }
        if (changed) self.emit();
    }

    pub fn mirroredNotices(self: *const KdeConnect, device_id: []const u8, out: []MirroredNotice) usize {
        var count: usize = 0;
        for (self.remote_notices) |slot| if (slot) |notice| {
            if (notice.pair_serial != 0) continue;
            if (!std.mem.eql(u8, notice.device_id.slice(), device_id)) continue;
            if (count >= out.len) break;
            out[count] = .{
                .pearl_id = notice.pearl_id,
                .app_name = notice.app_name.slice(),
                .title = notice.title.slice(),
                .body = notice.body.slice(),
                .replyable = notice.reply_id.len != 0,
                .received_ms = notice.received_ms,
            };
            count += 1;
        };
        return count;
    }

    pub fn smsThread(self: *const KdeConnect, device_id: []const u8) ?*const sms_model.Thread {
        for (self.sms) |slot| if (slot) |cache| {
            if (std.mem.eql(u8, cache.device_id.slice(), device_id)) return &cache.thread;
        };
        return null;
    }

    pub fn smsRejected(self: *const KdeConnect, device_id: []const u8) usize {
        for (self.sms) |slot| if (slot) |cache| {
            if (std.mem.eql(u8, cache.device_id.slice(), device_id)) return cache.rejected_messages;
        };
        return 0;
    }

    pub fn contactsFor(self: *const KdeConnect, device_id: []const u8) ?*const contacts.Cache {
        for (self.sms) |slot| if (slot) |cache| {
            if (std.mem.eql(u8, cache.device_id.slice(), device_id)) return &cache.contacts_cache;
        };
        return null;
    }

    pub fn attachmentsFor(self: *const KdeConnect, device_id: []const u8) []const ReceivedAttachment {
        for (self.sms) |slot| if (slot) |cache| {
            if (std.mem.eql(u8, cache.device_id.slice(), device_id)) return cache.attachments.items;
        };
        return &.{};
    }

    fn storeAttachment(self: *KdeConnect, device_id: []const u8, filename: []const u8, bytes: []const u8) void {
        if (bytes.len == 0 or bytes.len > 128 * 1024) return;
        const cache = self.smsCache(device_id, true) orelse return;
        const safe_name = policy_mod.sanitizeFilename(self.allocator, filename) catch return;
        const copy = self.allocator.dupe(u8, bytes) catch {
            self.allocator.free(safe_name);
            return;
        };
        while (cache.attachments.items.len >= 8 or cache.attachment_bytes + copy.len > 512 * 1024) {
            if (cache.attachments.items.len == 0) {
                self.allocator.free(copy);
                self.allocator.free(safe_name);
                return;
            }
            const old = cache.attachments.orderedRemove(0);
            cache.attachment_bytes -= old.bytes.len;
            self.allocator.free(old.file_name);
            self.allocator.free(old.bytes);
        }
        cache.attachments.append(self.allocator, .{ .file_name = safe_name, .bytes = copy }) catch {
            self.allocator.free(safe_name);
            self.allocator.free(copy);
            return;
        };
        cache.attachment_bytes += copy.len;
    }

    fn clearRemoteNotices(self: *KdeConnect, close_pearl: bool) void {
        for (&self.remote_notices) |*slot| self.releaseRemoteNotice(slot, close_pearl);
    }

    fn releaseRemoteNotice(self: *KdeConnect, slot: *?*RemoteNotice, close_pearl: bool) void {
        const notice = slot.* orelse return;
        if (close_pearl) if (self.hooks.notification_close) |hook| hook(self.hooks.context, notice.pearl_id);
        self.allocator.destroy(notice);
        slot.* = null;
    }

    fn removeRemoteNotice(self: *KdeConnect, notice: *RemoteNotice, close_pearl: bool) void {
        for (&self.remote_notices) |*slot| {
            if (slot.* == notice) {
                self.releaseRemoteNotice(slot, close_pearl);
                return;
            }
        }
    }

    fn dropDeviceNotices(self: *KdeConnect, device_id: []const u8) void {
        for (&self.remote_notices) |*slot| {
            const notice = slot.* orelse continue;
            if (!std.mem.eql(u8, notice.device_id.slice(), device_id)) continue;
            self.releaseRemoteNotice(slot, true);
        }
        if (self.hooks.pair_request_close) |hook| hook(self.hooks.context, device_id);
    }

    fn findRemoteNotice(self: *KdeConnect, device_id: []const u8, remote_id: []const u8) ?*RemoteNotice {
        for (self.remote_notices) |slot| if (slot) |notice| {
            if (std.mem.eql(u8, notice.device_id.slice(), device_id) and std.mem.eql(u8, notice.remote_id.slice(), remote_id)) return notice;
        };
        return null;
    }

    fn findNoticeByPearl(self: *KdeConnect, pearl_id: u32) ?*RemoteNotice {
        if (pearl_id == 0) return null;
        for (self.remote_notices) |slot| if (slot) |notice| {
            if (notice.pearl_id == pearl_id) return notice;
        };
        return null;
    }

    fn fillRemoteNotice(notice: *RemoteNotice, device_id: []const u8, remote_id: []const u8, pearl_id: u32, record: *const notification_plugin.Record) bool {
        notice.* = .{ .pearl_id = pearl_id };
        notice.device_id = device_mod.Text(38).init(device_id) catch return false;
        notice.remote_id = device_mod.Text(256).init(remote_id) catch return false;
        if (record.reply_id) |reply_id| notice.reply_id = device_mod.Text(256).init(reply_id) catch .{};
        if (record.default_action) |default_value| notice.default_action = device_mod.Text(256).init(default_value) catch .{};
        notice.app_name = device_mod.Text(160).init(record.app_name) catch .{};
        notice.title = device_mod.Text(256).init(record.title) catch .{};
        notice.body = device_mod.Text(2048).init(record.body) catch .{};
        notice.received_ms = nowMillis();
        for (record.actions) |entry_action| {
            if (notice.action_count >= notice.actions.len) break;
            if (entry_action.id.len == 0 or entry_action.id.len > 256) continue;
            notice.actions[notice.action_count].key = device_mod.Text(256).init(entry_action.id) catch continue;
            notice.actions[notice.action_count].label = device_mod.Text(160).init(entry_action.label) catch .{};
            notice.action_count += 1;
        }
        return true;
    }

    fn findPairNoticeByPearl(self: *KdeConnect, pearl_id: u32) ?*RemoteNotice {
        if (pearl_id == 0) return null;
        for (self.remote_notices) |slot| if (slot) |notice| {
            if (notice.pair_serial != 0 and notice.pearl_id == pearl_id) return notice;
        };
        return null;
    }

    fn findPairNoticeForDevice(self: *KdeConnect, device_id: []const u8) ?*RemoteNotice {
        for (self.remote_notices) |slot| if (slot) |notice| {
            if (notice.pair_serial != 0 and std.mem.eql(u8, notice.device_id.slice(), device_id)) return notice;
        };
        return null;
    }

    fn closePairNotices(self: *KdeConnect, device_id: ?[]const u8) void {
        for (&self.remote_notices) |*slot| {
            const notice = slot.* orelse continue;
            if (notice.pair_serial == 0) continue;
            if (device_id) |id| if (!std.mem.eql(u8, notice.device_id.slice(), id)) continue;
            self.releaseRemoteNotice(slot, true);
        }
        if (device_id) |id| if (self.hooks.pair_request_close) |hook| hook(self.hooks.context, id);
    }

    fn savePairNotice(self: *KdeConnect, existing: ?*RemoteNotice, device_id: []const u8, pearl_id: u32, serial: u64) void {
        var fresh: RemoteNotice = .{ .pearl_id = pearl_id, .pair_serial = serial };
        fresh.device_id = device_mod.Text(38).init(device_id) catch return;
        if (existing) |notice| {
            notice.* = fresh;
            return;
        }
        for (&self.remote_notices) |*slot| {
            if (slot.* != null) continue;
            const notice = self.allocator.create(RemoteNotice) catch break;
            notice.* = fresh;
            slot.* = notice;
            return;
        }
        if (self.hooks.notification_close) |hook| hook(self.hooks.context, pearl_id);
    }

    fn notifyPairRequest(self: *KdeConnect, device: *const device_mod.Device) void {
        if (self.hooks.pair_request) |hook| {
            hook(self.hooks.context, device.id.slice(), device.name.slice(), device.pairing_state.verification_key[0..], device.pairing_state.serial);
            return;
        }
        const previous = self.findPairNoticeForDevice(device.id.slice());
        var title_buffer: [320]u8 = undefined;
        var body_buffer: [512]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buffer, "Pairing request from {s}", .{device.name.slice()}) catch "Pairing request";
        const body = std.fmt.bufPrint(&body_buffer, "Verification key: {s}\nCompare this key with the phone before accepting.", .{device.pairing_state.verification_key[0..]}) catch "Compare the verification key on your phone.";
        const actions = [_]HookAction{
            .{ .key = "a0", .label = "Accept" },
            .{ .key = "a1", .label = "Reject" },
        };
        if (self.hooks.notification) |hook| {
            if (hook(self.hooks.context, .{
                .device_id = device.id.slice(),
                .remote_id = "",
                .app_name = "Phone Connection",
                .title = title,
                .body = body,
                .urgent = true,
                .replace_id = if (previous) |notice| notice.pearl_id else null,
                .actions = actions[0..],
            })) |pearl_id| {
                if (pearl_id != 0) self.savePairNotice(previous, device.id.slice(), pearl_id, device.pairing_state.serial);
                return;
            }
        }
        if (self.hooks.notify) |hook| hook(self.hooks.context, title, body, true);
    }

    fn saveRemoteNotice(self: *KdeConnect, existing: ?*RemoteNotice, device_id: []const u8, remote_id: []const u8, pearl_id: u32, record: *const notification_plugin.Record) void {
        var fresh: RemoteNotice = .{};
        if (!fillRemoteNotice(&fresh, device_id, remote_id, pearl_id, record)) return;
        if (existing) |notice| {
            notice.* = fresh;
            return;
        }
        for (&self.remote_notices) |*slot| {
            if (slot.* != null) continue;
            const notice = self.allocator.create(RemoteNotice) catch return;
            notice.* = fresh;
            slot.* = notice;
            return;
        }
    }

    fn presentPhoneNotification(self: *KdeConnect, device_id: []const u8, record: *const notification_plugin.Record) void {
        const existing = self.findRemoteNotice(device_id, record.id);
        if (record.cancel) {
            if (existing) |notice| {
                self.removeRemoteNotice(notice, true);
                self.emit();
            }
            return;
        }
        const filters = if (self.store) |*value| value.settings.notification_filters else &.{};
        if (policy_mod.notificationFiltered(filters, record.app_name, record.title)) return;
        var keys: [8][8]u8 = undefined;
        var actions: [8]HookAction = undefined;
        var action_count: usize = 0;
        for (record.actions) |entry_action| {
            if (action_count >= actions.len or entry_action.id.len == 0 or entry_action.label.len == 0) continue;
            const key = std.fmt.bufPrint(&keys[action_count], "a{d}", .{action_count}) catch continue;
            actions[action_count] = .{ .key = key, .label = entry_action.label };
            action_count += 1;
        }
        const urgent = record.priority > 0 and !record.silent;
        if (self.hooks.notification) |hook| {
            const pearl_id = hook(self.hooks.context, .{
                .device_id = device_id,
                .remote_id = record.id,
                .app_name = record.app_name,
                .title = record.title,
                .body = record.body,
                .urgent = urgent,
                .replace_id = if (existing) |notice| if (notice.pearl_id != 0) notice.pearl_id else null else null,
                .actions = actions[0..action_count],
                .default_action = record.default_action,
                .replyable = record.replyable,
                .reply_id = record.reply_id,
            }) orelse return;
            if (pearl_id != 0) {
                self.saveRemoteNotice(existing, device_id, record.id, pearl_id, record);
                self.emit();
            }
            return;
        }
        if (self.hooks.notify) |hook| {
            var title_buffer: [256]u8 = undefined;
            var body_buffer: [1024]u8 = undefined;
            const title = if (record.title.len != 0) clipUtf8(&title_buffer, record.title) else "Phone notification";
            const body = clipUtf8(&body_buffer, record.body);
            hook(self.hooks.context, title, body, urgent);
        }
    }

    /// Resolve an explicit local accept/reject decision for a pending request.
    pub fn resolvePairRequest(self: *KdeConnect, device_id: []const u8, serial: u64, accept: bool) bool {
        if (self.locked) return false;
        const device = self.devices.find(device_id) orelse return false;
        if (!device.pairing_state.pending() or device.pairing_state.serial != serial) return false;
        const changed = self.performAction(device, if (accept) .accept_pair else .reject_pair, serial) catch return false;
        if (changed) self.emit();
        return changed;
    }

    /// Route a user action on a mirrored notification back to the phone, or
    /// resolve a local pairing-request prompt.
    pub fn notificationAction(self: *KdeConnect, pearl_id: u32, key: []const u8) bool {
        if (self.findPairNoticeByPearl(pearl_id)) |notice| {
            const accept = std.mem.eql(u8, key, "a0");
            const reject = std.mem.eql(u8, key, "a1");
            if (!accept and !reject) return false;
            const device_id = notice.device_id;
            const serial = notice.pair_serial;
            self.removeRemoteNotice(notice, false);
            return self.resolvePairRequest(device_id.slice(), serial, accept);
        }
        if (self.locked) return false;
        const notice = self.findNoticeByPearl(pearl_id) orelse return false;
        const transport = self.transport orelse return false;
        var action_id: []const u8 = "";
        if (std.mem.eql(u8, key, "default")) {
            if (notice.default_action.len == 0) return false;
            action_id = notice.default_action.slice();
        } else if (key.len >= 2 and key[0] == 'a') {
            const index = std.fmt.parseInt(usize, key[1..], 10) catch return false;
            if (index >= notice.action_count) return false;
            action_id = notice.actions[index].key.slice();
        } else return false;
        const encoded = notification_plugin.encodeAction(self.allocator, nowMillis(), notice.remote_id.slice(), action_id) catch return false;
        defer self.allocator.free(encoded);
        transport.sendPacket(notice.device_id.slice(), encoded) catch return false;
        return true;
    }

    /// Send a reply to a mirrored notification if the caller collected one.
    pub fn notificationReply(self: *KdeConnect, pearl_id: u32, message: []const u8) bool {
        if (self.locked) return false;
        const notice = self.findNoticeByPearl(pearl_id) orelse return false;
        if (notice.reply_id.len == 0) return false;
        const transport = self.transport orelse return false;
        const encoded = notification_plugin.encodeReply(self.allocator, nowMillis(), notice.remote_id.slice(), notice.reply_id.slice(), message) catch return false;
        defer self.allocator.free(encoded);
        transport.sendPacket(notice.device_id.slice(), encoded) catch return false;
        return true;
    }

    /// Forward a local application notification to paired phones. Mirrored
    /// phone notifications are local records in Pearl's model and are never
    /// forwarded again, which keeps the mirror loop-free.
    pub fn forwardNotification(self: *KdeConnect, local_id: u32, app_name: []const u8, title: []const u8, body: []const u8, silent: bool) void {
        if (self.locked or self.stopping) return;
        if (self.store) |*value| {
            if (policy_mod.notificationFiltered(value.settings.notification_filters, app_name, title)) return;
        }
        const transport = self.transport orelse return;
        var id_buffer: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buffer, "p{d}", .{local_id}) catch return;
        const now = nowMillis();
        for (self.devices.items()) |device| {
            if (!device.canSend(self.locked) or !device.pluginEnabled(.notification)) continue;
            const encoded = notification_plugin.encodeNotification(self.allocator, now, .{
                .id = id,
                .app_name = app_name,
                .title = title,
                .body = body,
                .silent = silent,
            }) catch continue;
            transport.sendPacket(device.id.slice(), encoded) catch {};
            self.allocator.free(encoded);
        }
    }

    pub fn dismissForwardedNotification(self: *KdeConnect, local_id: u32) void {
        if (self.locked or self.stopping) return;
        const transport = self.transport orelse return;
        var id_buffer: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buffer, "p{d}", .{local_id}) catch return;
        const now = nowMillis();
        for (self.devices.items()) |device| {
            if (!device.canSend(self.locked) or !device.pluginEnabled(.notification)) continue;
            const encoded = notification_plugin.encodeDismiss(self.allocator, now, id) catch continue;
            transport.sendPacket(device.id.slice(), encoded) catch {};
            self.allocator.free(encoded);
        }
    }

    /// The user dismissed a mirrored notification locally; tell the phone.
    pub fn notificationDismissed(self: *KdeConnect, pearl_id: u32) void {
        if (self.findPairNoticeByPearl(pearl_id)) |notice| {
            const device_id = notice.device_id;
            const serial = notice.pair_serial;
            self.removeRemoteNotice(notice, false);
            _ = self.resolvePairRequest(device_id.slice(), serial, false);
            return;
        }
        const notice = self.findNoticeByPearl(pearl_id) orelse return;
        const device_id = notice.device_id;
        const remote_id = notice.remote_id;
        self.removeRemoteNotice(notice, false);
        self.emit();
        if (self.locked) return;
        const transport = self.transport orelse return;
        const encoded = notification_plugin.encodeDismiss(self.allocator, nowMillis(), remote_id.slice()) catch return;
        defer self.allocator.free(encoded);
        transport.sendPacket(device_id.slice(), encoded) catch {};
    }

    /// Forward a locally copied clipboard value to eligible paired devices when
    /// clipboard send is enabled. Echo suppression is content- and
    /// device-scoped, so a value received from one phone is never sent back to
    /// that phone or bounced between devices.
    pub fn forwardClipboard(self: *KdeConnect, kind: clipboard_plugin.Kind, bytes: []const u8) void {
        if (self.locked or kind == .file) return;
        const settings = if (self.store) |*value| &value.settings else return;
        if (!settings.clipboard_send) return;
        const transport = self.transport orelse return;
        if (kind == .text and (bytes.len == 0 or bytes.len > 192 * 1024 or !std.unicode.utf8ValidateSlice(bytes))) return;
        if (kind == .image and (bytes.len == 0 or bytes.len > 128 * 1024)) return;
        const now = nowMillis();
        for (self.devices.items()) |device| {
            if (!device.canSend(self.locked) or !device.pluginEnabled(.clipboard)) continue;
            if (!self.clipboard_echo.shouldForward(false, self.locked, false, device.id.slice(), bytes, now)) continue;
            if (kind == .text) {
                const encoded = clipboard_plugin.encodeText(self.allocator, now, bytes) catch continue;
                transport.sendPacket(device.id.slice(), encoded) catch {};
                self.allocator.free(encoded);
            } else {
                const encoder = std.base64.standard.Encoder;
                const size = encoder.calcSize(bytes.len);
                if (size > 192 * 1024) continue;
                const b64 = self.allocator.alloc(u8, size) catch continue;
                _ = encoder.encode(b64, bytes);
                const encoded = clipboard_plugin.encodeImage(self.allocator, now, b64, "image/png") catch {
                    self.allocator.free(b64);
                    continue;
                };
                self.allocator.free(b64);
                transport.sendPacket(device.id.slice(), encoded) catch {};
                self.allocator.free(encoded);
            }
        }
    }

    pub fn shareText(self: *KdeConnect, owner: Owner, generation: u64, device_id: []const u8, text: []const u8) !void {
        try self.checkView(owner, generation);
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.share)) return error.PluginDisabled;
        const transport = self.transport orelse return error.Unavailable;
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const is_url = (std.mem.startsWith(u8, trimmed, "http://") or std.mem.startsWith(u8, trimmed, "https://")) and std.mem.indexOfAny(u8, trimmed, " \t\r\n") == null;
        const encoded = if (is_url)
            try basic.encodeShareUrls(self.allocator, nowMillis(), &.{trimmed})
        else
            try basic.encodeShareText(self.allocator, nowMillis(), text);
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
    }

    pub fn shareFile(self: *KdeConnect, owner: Owner, generation: u64, device_id: []const u8, path: []const u8) !void {
        try self.checkView(owner, generation);
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.share)) return error.PluginDisabled;
        const transport = self.transport orelse return error.Unavailable;
        const current = if (self.store) |*value| value else return error.Unavailable;
        const pinned = device.pairing_state.pinned_certificate orelse return error.NotPaired;
        const basename = std.fs.path.basename(path);
        if (basename.len == 0 or basename.len > 255) return error.InvalidRequest;
        var slot: ?*PayloadSlot = null;
        for (&self.payloads) |*candidate| if (candidate.receiver == null and candidate.sender == null) {
            slot = candidate;
            break;
        };
        const entry = slot orelse return error.Busy;
        entry.* = .{
            .service = self,
            .kind = .share_file_out,
            .device_id = device_mod.Text(38).init(device_id) catch return error.InvalidDevice,
            .filename = device_mod.Text(255).init(basename) catch return error.InvalidRequest,
        };
        const sender = payload_mod.createSender(.{
            .identity = &current.identity,
            .expected_certificate = pinned.*,
            .device_id = device_id,
            .source = .{ .file = path },
            .max_bytes = payload_mod.max_file_bytes,
            .completion = .{ .context = entry, .callback = onSenderDone },
        }) catch |err| {
            entry.* = .{};
            return err;
        };
        entry.sender = sender;
        const encoded = basic.encodeShareFile(self.allocator, nowMillis(), basename, @intCast(sender.payloadSize()), sender.transferPort()) catch |err| {
            entry.sender = null;
            entry.* = .{};
            payload_mod.cancelSender(sender);
            return err;
        };
        defer self.allocator.free(encoded);
        transport.sendPacket(device_id, encoded) catch |err| {
            entry.sender = null;
            entry.* = .{};
            payload_mod.cancelSender(sender);
            return err;
        };
        sender.begin();
        if (self.hooks.notify) |hook| {
            var name_buffer: [256]u8 = undefined;
            hook(self.hooks.context, "Sending file", clipUtf8(&name_buffer, basename), false);
        }
    }

    fn startPayloadReceive(self: *KdeConnect, device_id: []const u8, host: []const u8, port: u16, size: i64, target: payload_mod.Target, kind: PayloadKind, filename: []const u8) bool {
        if (self.locked or self.stopping) return false;
        if (!protocol.validPayloadPort(port)) return false;
        const device = self.devices.find(device_id) orelse return false;
        const pinned = device.pairing_state.pinned_certificate orelse return false;
        const current = if (self.store) |*value| value else return false;
        var slot: ?*PayloadSlot = null;
        for (&self.payloads) |*candidate| if (candidate.receiver == null) {
            slot = candidate;
            break;
        };
        const entry = slot orelse return false;
        entry.* = .{
            .service = self,
            .kind = kind,
            .device_id = device_mod.Text(38).init(device_id) catch return false,
            .filename = device_mod.Text(255).init(filename) catch device_mod.Text(255){},
        };
        const max_bytes: u64 = if (kind == .sms_attachment) payload_mod.max_memory_bytes else payload_mod.max_file_bytes;
        entry.receiver = payload_mod.receive(.{
            .host = host,
            .port = port,
            .device_id = device_id,
            .expected_certificate = pinned.*,
            .identity = &current.identity,
            .payload_size = size,
            .max_bytes = max_bytes,
            .target = target,
            .completion = .{ .context = entry, .callback = onPayloadDone },
        }) catch |err| {
            entry.* = .{};
            if (!self.locked and !self.stopping) {
                if (self.hooks.notify) |hook| hook(self.hooks.context, "File transfer failed", @errorName(err), false);
            }
            return false;
        };
        return true;
    }

    fn cancelDevicePayloads(self: *KdeConnect, device_id: []const u8) void {
        for (&self.payloads) |*slot| {
            if (!std.mem.eql(u8, slot.device_id.slice(), device_id)) continue;
            if (slot.receiver) |receiver| {
                slot.receiver = null;
                payload_mod.cancel(receiver);
            }
            if (slot.sender) |sender| {
                slot.sender = null;
                payload_mod.cancelSender(sender);
            }
            slot.* = .{};
        }
    }

    /// Queue an SMS/MMS send. Success means queued for the phone, not
    /// delivered; the phone confirms by pushing the updated message back.
    pub fn sendSms(self: *KdeConnect, owner: Owner, generation: u64, device_id: []const u8, request: sms_model.SendRequest) !void {
        try self.checkView(owner, generation);
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.sms)) return error.PluginDisabled;
        const transport = self.transport orelse return error.Unavailable;
        const now = nowMillis();
        const encoded = try sms_model.encodeSend(self.allocator, now, request, .{});
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
        const cache = self.smsCache(device_id, true) orelse {
            self.emit();
            return;
        };
        const thread_id = findThreadForAddress(&cache.thread, request.addresses[0]) orelse blk: {
            const id = cache.next_local_thread_id;
            cache.next_local_thread_id -= 1;
            break :blk id;
        };
        var address_storage: [16]sms_model.Address = undefined;
        const address_count = @min(request.addresses.len, address_storage.len);
        for (request.addresses[0..address_count], 0..) |address, index| address_storage[index] = .{ .address = address };
        var id_buffer: [64]u8 = undefined;
        const local_id = std.fmt.bufPrint(&id_buffer, "local:{d}", .{cache.next_local_message_id}) catch "local:0";
        cache.next_local_message_id +%= 1;
        const optimistic = [_]sms_model.Message{.{
            .id = local_id,
            .event = 1,
            .body = request.message_body,
            .addresses = address_storage[0..address_count],
            .date = now,
            .message_type = 2,
            .thread_id = thread_id,
            .read = true,
            .sub_id = request.sub_id,
            .attachments = &.{},
            .pending = true,
        }};
        _ = cache.thread.merge(&optimistic) catch {};
        self.emit();
    }

    pub fn requestConversations(self: *KdeConnect, device_id: []const u8) !void {
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.sms)) return error.PluginDisabled;
        try self.sendEmpty(device_id, sms_model.conversations_request_packet);
        device.sms_last_sync_us = glib.getMonotonicTime();
    }

    pub fn requestContacts(self: *KdeConnect, device_id: []const u8) !void {
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.contacts)) return error.PluginDisabled;
        try self.sendEmpty(device_id, contacts.request_all_uids_timestamps_packet_type);
    }

    pub fn requestConversation(self: *KdeConnect, device_id: []const u8, thread_id: i64, range_start: ?i64, count: u32) !void {
        if (self.locked) return error.Locked;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.sms)) return error.PluginDisabled;
        const transport = self.transport orelse return error.Unavailable;
        const Body = struct { threadID: i64, rangeStartTimestamp: ?i64 = null, numberToRequest: u32 };
        if (thread_id < 0 or count == 0 or count > 512) return error.InvalidRequest;
        const encoded = try protocol.encodePacket(self.allocator, nowMillis(), sms_model.conversation_request_packet, Body{ .threadID = thread_id, .rangeStartTimestamp = range_start, .numberToRequest = count }, null, null);
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
    }

    pub fn requestAttachment(self: *KdeConnect, device_id: []const u8, part_id: i64, unique_identifier: []const u8) !void {
        if (self.locked) return error.Locked;
        if (part_id < 0 or unique_identifier.len == 0 or unique_identifier.len > 4096) return error.InvalidRequest;
        const device = self.devices.find(device_id) orelse return error.DeviceNotFound;
        if (!device.canSend(self.locked)) return error.NotConnected;
        if (!device.pluginEnabled(.sms)) return error.PluginDisabled;
        const transport = self.transport orelse return error.Unavailable;
        const Body = struct { part_id: i64, unique_identifier: []const u8 };
        const encoded = try protocol.encodePacket(self.allocator, nowMillis(), sms_model.attachment_request_packet, Body{ .part_id = part_id, .unique_identifier = unique_identifier }, null, null);
        defer self.allocator.free(encoded);
        try transport.sendPacket(device_id, encoded);
    }

    fn putString(object: *std.json.ObjectMap, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        try object.put(allocator, name, .{ .string = value });
    }

    fn putStrings(object: *std.json.ObjectMap, allocator: std.mem.Allocator, name: []const u8, values: []const []const u8) !void {
        var array = std.json.Array.init(allocator);
        for (values) |value| try array.append(.{ .string = value });
        try object.put(allocator, name, .{ .array = array });
    }

    pub fn setSetting(self: *KdeConnect, owner: Owner, revision: u64, patch: SettingPatch) !void {
        try self.checkView(owner, self.generation);
        if (revision != self.revision) return error.StaleRevision;
        const current = if (self.store) |*value| value else return error.Unavailable;
        const current_json = try store.encodeSettings(self.allocator, current.settings);
        defer self.allocator.free(current_json);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var value = try std.json.parseFromSliceLeaky(std.json.Value, a, current_json, .{});
        if (value != .object) return error.InvalidSettings;
        if (patch.device_name) |name| try putString(&value.object, a, "device_name", name);
        if (patch.custom_addresses) |addresses| try putStrings(&value.object, a, "custom_addresses", addresses);
        if (patch.download_directory) |directory| try putString(&value.object, a, "download_directory", directory);
        if (patch.clipboard_send) |enabled| try value.object.put(a, "clipboard_send", .{ .bool = enabled });
        if (patch.clipboard_receive) |enabled| try value.object.put(a, "clipboard_receive", .{ .bool = enabled });
        if (patch.indicator_mode) |mode| try putString(&value.object, a, "indicator_mode", mode);
        if (patch.notification_filters) |filters| try putStrings(&value.object, a, "notification_filters", filters);
        if (patch.command_allowlist) |commands| try putStrings(&value.object, a, "command_allowlist", commands);
        const encoded = try std.json.Stringify.valueAlloc(a, value, .{});
        var updated = try store.parseSettings(self.allocator, encoded);
        errdefer updated.deinit();
        try current.saveSettings(updated);
        self.revision +%= 1;
        const identity_changed = patch.device_name != null or patch.custom_addresses != null;
        if (identity_changed and self.state == .running) {
            self.startTransport();
            return;
        }
        if (patch.clipboard_send != null or patch.clipboard_receive != null) self.broadcastClipboardState();
        if (self.transport) |transport| transport.refresh();
        self.emit();
    }

    const DeviceJson = struct {
        id: []const u8,
        name: []const u8,
        device_type: []const u8,
        paired: bool,
        reachable: bool,
        connection: []const u8,
        battery: ?u8,
        charging: bool,
        cellular_type: []const u8,
        signal: ?u8,
        supported_plugins: u64,
        enabled_plugins: u64,
        pending_pairing_serial: ?u64,
        verification_key: []const u8,
    };
    const SettingsJson = struct {
        device_name: []const u8,
        custom_addresses: []const []const u8,
        download_directory: []const u8,
        clipboard_send: bool,
        clipboard_receive: bool,
        indicator_mode: []const u8,
        notification_filters: []const []const u8,
        command_allowlist: []const []const u8,
    };
    const FirewallJson = struct {
        available: bool,
        busy: bool,
        status: []const u8,
        @"error": ?[]const u8,
    };

    fn deviceJson(device: *const device_mod.Device) DeviceJson {
        const pending = device.pairing_state.pending();
        return .{
            .id = device.id.slice(),
            .name = device.name.slice(),
            .device_type = device.device_type.text(),
            .paired = device.paired,
            .reachable = device.reachable,
            .connection = @tagName(device.state),
            .battery = device.battery,
            .charging = device.charging,
            .cellular_type = @tagName(device.cellular_type),
            .signal = device.signal,
            .supported_plugins = @intCast(device.supported),
            .enabled_plugins = @intCast(device.enabled),
            .pending_pairing_serial = if (pending) device.pairing_state.serial else null,
            .verification_key = if (pending) device.pairing_state.verification_key[0..] else "",
        };
    }

    fn settingsJson(settings: ?store.Settings, addresses: []const []const u8, filters: []const []const u8, commands: []const []const u8, device_name: ?[]const u8, directory: ?[]const u8) SettingsJson {
        return .{
            .device_name = device_name orelse if (settings) |value| value.device_name else "Pearl",
            .custom_addresses = addresses,
            .download_directory = directory orelse if (settings) |value| value.download_directory else "",
            .clipboard_send = if (settings) |value| value.clipboard_send else false,
            .clipboard_receive = if (settings) |value| value.clipboard_receive else false,
            .indicator_mode = if (settings) |value| @tagName(value.indicator_mode) else "single",
            .notification_filters = filters,
            .command_allowlist = commands,
        };
    }

    fn encodeStatus(self: *KdeConnect, allocator: std.mem.Allocator, settings: SettingsJson, devices: []const DeviceJson, offset: u64, total_devices: u64, next_offset: ?u64, truncated: bool, settings_truncated: bool) ![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{
            .available = self.store != null,
            .state = @tagName(self.state),
            .conflict_reason = self.conflict_reason orelse "",
            .generation = self.generation,
            .revision = self.revision,
            .pending = self.pending,
            .error_code = self.err,
            .offset = offset,
            .total_devices = total_devices,
            .next_offset = next_offset,
            .truncated = truncated,
            .settings_truncated = settings_truncated,
            .settings = settings,
            .devices = devices,
            .firewall = FirewallJson{
                .available = self.firewall_available,
                .busy = self.firewall_busy,
                .status = self.firewall_status,
                .@"error" = self.firewall_err,
            },
        }, .{ .emit_null_optional_fields = false });
    }

    /// Full snapshot shared by the settings live backend and UI views.
    /// It contains no certificates, keys, message bodies or notification text.
    pub fn statusJson(self: *KdeConnect, allocator: std.mem.Allocator) ![]u8 {
        var devices: std.ArrayList(DeviceJson) = .empty;
        defer devices.deinit(allocator);
        for (self.devices.items()) |device| try devices.append(allocator, deviceJson(device));
        const settings = if (self.store) |*value| value.settings else null;
        return self.encodeStatus(allocator, settingsJson(settings, if (settings) |value| value.custom_addresses else &.{}, if (settings) |value| value.notification_filters else &.{}, if (settings) |value| value.command_allowlist else &.{}, null, null), devices.items, 0, self.devices.count, null, false, false);
    }

    fn trimUtf8(value: []const u8, maximum: usize) []const u8 {
        if (value.len <= maximum) return value;
        var end = maximum;
        while (end > 0 and (value[end] & 0xc0) == 0x80) end -= 1;
        return value[0..end];
    }

    /// Byte-bounded snapshot for `pearlctl kdeconnect status`. Devices are
    /// paginated and large settings lists are truncated explicitly so the
    /// response always fits the control frame limit.
    pub fn statusPageJson(self: *KdeConnect, allocator: std.mem.Allocator, requested_offset: u16) ![]u8 {
        const total = self.devices.count;
        const offset: usize = @min(@as(usize, requested_offset), total);
        var projections: std.ArrayList(DeviceJson) = .empty;
        defer projections.deinit(allocator);
        for (self.devices.items()) |device| try projections.append(allocator, deviceJson(device));
        const settings = if (self.store) |*value| value.settings else null;
        var addresses = if (settings) |value| value.custom_addresses else &.{};
        var filters = if (settings) |value| value.notification_filters else &.{};
        var commands = if (settings) |value| value.command_allowlist else &.{};
        var device_name: []const u8 = if (settings) |value| value.device_name else "Pearl";
        var directory: []const u8 = if (settings) |value| value.download_directory else "";
        var settings_truncated = false;
        const reserve: usize = if (offset < total) 3200 else 0;
        const empty: []const DeviceJson = &.{};
        while (true) {
            const settings_value = settingsJson(settings, addresses, filters, commands, device_name, directory);
            const bytes = try self.encodeStatus(allocator, settings_value, empty, offset, total, if (offset < total) offset else null, true, settings_truncated);
            defer allocator.free(bytes);
            if (bytes.len <= max_status_bytes - reserve) break;
            if (commands.len != 0) {
                commands = commands[0 .. commands.len - 1];
                settings_truncated = true;
            } else if (filters.len != 0) {
                filters = filters[0 .. filters.len - 1];
                settings_truncated = true;
            } else if (addresses.len != 0) {
                addresses = addresses[0 .. addresses.len - 1];
                settings_truncated = true;
            } else if (directory.len != 0) {
                directory = trimUtf8(directory, directory.len / 2);
                settings_truncated = true;
            } else if (device_name.len != 0) {
                device_name = trimUtf8(device_name, device_name.len / 2);
                settings_truncated = true;
            } else {
                break;
            }
        }
        const available = total - offset;
        var count: usize = 0;
        while (count < available) {
            const next_count = count + 1;
            const next = if (offset + next_count < total) @as(?u64, offset + next_count) else null;
            const candidate = projections.items[offset .. offset + next_count];
            const bytes = try self.encodeStatus(allocator, settingsJson(settings, addresses, filters, commands, device_name, directory), candidate, offset, total, next, true, settings_truncated);
            defer allocator.free(bytes);
            if (bytes.len > max_status_bytes) break;
            count = next_count;
        }
        const next_offset: ?u64 = if (offset + count < total) offset + count else null;
        const truncated = settings_truncated or next_offset != null;
        return self.encodeStatus(allocator, settingsJson(settings, addresses, filters, commands, device_name, directory), projections.items[offset .. offset + count], offset, total, next_offset, truncated, settings_truncated);
    }
};

fn serviceFromContext(ptr: ?*anyopaque) *KdeConnect {
    return @ptrCast(@alignCast(ptr.?));
}

fn idleCheck(data: ?*anyopaque) callconv(.c) c_int {
    const self = serviceFromContext(data);
    self.idle_check = 0;
    self.stopIfIdle();
    return 0;
}

fn nowSeconds() i64 {
    return std.Io.Clock.real.now(std.Options.debug_io).toSeconds();
}

fn nowMillis() i64 {
    return std.Io.Clock.real.now(std.Options.debug_io).toMilliseconds();
}

fn findThreadForAddress(thread: *const sms_model.Thread, address: []const u8) ?i64 {
    var local: ?i64 = null;
    for (thread.messages.items) |message| {
        for (message.addresses) |entry| {
            if (!contacts.phoneMatches(entry.address, address)) continue;
            if (message.thread_id >= 0) return message.thread_id;
            if (local == null) local = message.thread_id;
        }
    }
    return local;
}

fn onDiscovery(ptr: ?*anyopaque, device_id: []const u8, identity: *const protocol.Identity, _: []const u8) void {
    const self = serviceFromContext(ptr);
    _ = device_id;
    if (self.devices.find(identity.device_id)) |device| {
        if (!device.reachable) device.updateDiscovery(identity) catch return;
    } else {
        _ = self.devices.upsertDiscovery(self.allocator, identity) catch return;
    }
    self.emit();
}

fn onIdentity(ptr: ?*anyopaque, identity: *const protocol.Identity, peer: *const cert_mod.Certificate) transport_mod.IdentityDecision {
    const self = serviceFromContext(ptr);
    const device = self.devices.upsert(self.allocator, identity) catch return .reject;
    if (device.pairing_state.pinned_certificate != null) {
        device.pairing_state.checkCertificate(self.allocator, peer) catch {
            device.pairing_state.unpair(self.allocator);
            device.paired = false;
            device.reachable = false;
            device.state = .disconnected;
            device.clearPeerCertificate(self.allocator);
            if (self.store) |*value| value.removeDevice(identity.device_id) catch {};
            self.dropDeviceNotices(identity.device_id);
            self.err = "Peer certificate changed; the device was unpaired.";
            self.emit();
            self.scheduleIdleCheck();
            return .reject;
        };
        device.clearPeerCertificate(self.allocator);
        device.paired = true;
        device.reachable = true;
        device.state = .connected;
        self.requestInitialState(device);
        self.emit();
        return .accept_trusted;
    }
    device.setPeerCertificate(self.allocator, peer) catch return .reject;
    if (device.paired) {
        device.pairing_state.unpair(self.allocator);
        device.paired = false;
    }
    device.reachable = true;
    device.state = if (device.pairing_state.pending()) .pairing else .connected;
    self.emit();
    return .accept_untrusted;
}

fn handlePairPacket(self: *KdeConnect, device_id: []const u8, packet: *const protocol.Packet, peer: *const cert_mod.Certificate) void {
    const body = packet.bodyObject() catch return;
    const pair_value = body.get("pair") orelse return;
    if (pair_value != .bool) return;
    const device = self.devices.find(device_id) orelse return;
    const now = nowSeconds();
    if (!pair_value.bool) {
        if (device.pairing_state.pending()) {
            device.pairing_state.unpair(self.allocator);
            device.state = .connected;
            self.closePairNotices(device.id.slice());
            self.emit();
        }
        return;
    }
    if (body.get("timestamp")) |timestamp_value| {
        if (timestamp_value != .integer) return;
        if (device.pairing_state.pending() or device.pairing_state.state == .paired) return;
        const current = if (self.store) |*value| value else return;
        _ = device.pairing_state.receiveRequest(self.allocator, timestamp_value.integer, now, peer, &current.identity.certificate) catch return;
        device.paired = false;
        device.state = .pairing;
        self.notifyPairRequest(device);
        self.emit();
        return;
    }
    if (device.pairing_state.state != .requested) return;
    device.pairing_state.confirm(self.allocator, device.pairing_state.serial, now) catch return;
    device.clearPeerCertificate(self.allocator);
    device.paired = true;
    device.state = .connected;
    self.saveDevice(device) catch {};
    if (self.transport) |transport| transport.markTrusted(device.id.slice());
    self.requestInitialState(device);
    self.emit();
}

fn onPacket(ptr: ?*anyopaque, device_id: []const u8, frame: []const u8, peer: *const cert_mod.Certificate) void {
    const self = serviceFromContext(ptr);
    var packet = protocol.decodePacket(self.allocator, frame, .{}) catch return;
    defer packet.deinit();
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_pair)) {
        if (!self.locked) handlePairPacket(self, device_id, &packet, peer);
        return;
    }
    const device = self.devices.find(device_id) orelse return;
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_ping)) {
        if (!self.locked) if (self.hooks.notify) |hook| {
            var buffer: [256]u8 = undefined;
            hook(self.hooks.context, "Ping", clipUtf8(&buffer, device.name.slice()), false);
        };
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_battery)) {
        var report = basic.parseBattery(self.allocator, frame) catch return;
        defer report.deinit();
        device.setBattery(report.level, report.charging) catch return;
        self.emit();
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_connectivity)) {
        var report = basic.parseConnectivity(self.allocator, frame) catch return;
        defer report.deinit();
        device.setConnectivity(device_mod.cellularType(report.cellular_type), report.signal) catch return;
        self.emit();
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, sms_model.messages_packet)) {
        var parsed = sms_model.parseMessages(self.allocator, frame, .{}) catch return;
        defer parsed.deinit();
        const cache = self.smsCache(device_id, true) orelse return;
        var incoming: []const sms_model.Message = parsed.messages;
        var normalized: std.ArrayList(sms_model.Message) = .empty;
        defer normalized.deinit(self.allocator);
        if (cache.local_read.items.len != 0) {
            normalized.ensureTotalCapacity(self.allocator, parsed.messages.len) catch return;
            for (parsed.messages) |message| {
                var copy = message;
                if (copy.message_type != 2 and cache.isLocallyRead(copy.thread_id, copy.date)) copy.read = true;
                normalized.appendAssumeCapacity(copy);
            }
            incoming = normalized.items;
        }
        const merged = cache.thread.merge(incoming) catch return;
        const rejected_changed = cache.rejected_messages != parsed.rejected;
        cache.rejected_messages = parsed.rejected;
        if (merged.added != 0 or merged.updated != 0 or rejected_changed) self.emit();
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, sms_model.attachment_file_packet)) {
        if (self.locked) return;
        var attachment = sms_model.parseAttachmentFile(self.allocator, frame, .{}) catch return;
        defer attachment.deinit();
        if (attachment.payload_base64) |encoded| {
            const decoded = sms_model.decodeBase64(self.allocator, encoded, .{}) catch return;
            defer self.allocator.free(decoded);
            self.storeAttachment(device_id, attachment.filename, decoded);
            self.emit();
            return;
        }
        if (attachment.packet.payload_port) |port| {
            const transport = self.transport orelse return;
            var host_buffer: [64]u8 = undefined;
            const host = transport.peerAddress(device_id, &host_buffer) orelse return;
            _ = self.startPayloadReceive(device_id, host, port, attachment.packet.payload_size orelse -1, .{ .memory = .{ .limit = @intCast(payload_mod.max_memory_bytes) } }, .sms_attachment, attachment.filename);
        }
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, contacts.response_uids_timestamps_packet_type)) {
        if (self.locked) return;
        var response = contacts.parseUidsResponse(self.allocator, frame) catch return;
        defer response.deinit();
        if (response.items().len == 0) return;
        var batch: [contacts.vcard_request_batch_size][]const u8 = undefined;
        var start: usize = 0;
        while (start < response.items().len) : (start += contacts.vcard_request_batch_size) {
            const end = @min(start + contacts.vcard_request_batch_size, response.items().len);
            for (response.items()[start..end], 0..) |uid, index| batch[index] = uid.slice();
            const encoded = contacts.encodeRequestVcards(self.allocator, nowMillis(), batch[0 .. end - start]) catch continue;
            defer self.allocator.free(encoded);
            if (self.transport) |transport| transport.sendPacket(device_id, encoded) catch {};
        }
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, contacts.response_vcards_packet_type)) {
        var response = contacts.parseResponse(self.allocator, frame) catch return;
        defer response.deinit();
        const cache = self.smsCache(device_id, true) orelse return;
        for (response.items()) |contact| cache.contacts_cache.put(contact) catch continue;
        self.emit();
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_share)) {
        var share = basic.parseShare(self.allocator, frame) catch return;
        defer share.deinit();
        if (self.locked) return;
        const filename = share.filename orelse if (share.filenames.len != 0) share.filenames[0] else null;
        if (filename) |name| {
            if (share.packet.payload_port) |port| {
                const transport = self.transport orelse return;
                var host_buffer: [64]u8 = undefined;
                const host = transport.peerAddress(device_id, &host_buffer) orelse return;
                const settings = if (self.store) |*value| &value.settings else return;
                var directory_buffer: [4096]u8 = undefined;
                const directory = if (settings.download_directory.len != 0) settings.download_directory else defaultDownloadDirectory(&directory_buffer) orelse {
                    if (self.hooks.notify) |hook| hook(self.hooks.context, "File transfer failed", "Download directory unavailable", false);
                    return;
                };
                if (self.startPayloadReceive(device_id, host, port, share.packet.payload_size orelse -1, .{ .file = .{ .directory = directory, .filename = name } }, .share_file, name)) {
                    if (self.hooks.notify) |hook| {
                        var name_buffer: [256]u8 = undefined;
                        hook(self.hooks.context, "Receiving file", clipUtf8(&name_buffer, name), false);
                    }
                }
                return;
            }
        }
        var body_buffer: [512]u8 = undefined;
        if (share.text_value) |text| {
            const clipped = clipUtf8(&body_buffer, text);
            if (self.hooks.notify) |hook| hook(self.hooks.context, "Shared text", clipped, false);
        } else if (share.urls.len != 0) {
            const clipped = clipUtf8(&body_buffer, share.urls[0]);
            if (self.hooks.notify) |hook| hook(self.hooks.context, "Shared link", clipped, false);
        } else if (filename) |name| {
            const clipped = clipUtf8(&body_buffer, name);
            if (self.hooks.notify) |hook| hook(self.hooks.context, "Shared file", clipped, false);
        }
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_find_my_phone)) {
        if (self.locked) return;
        self.sendEmpty(device_id, "kdeconnect.findmyphone.ack") catch {};
        if (self.hooks.notify) |hook| hook(self.hooks.context, "Phone", "Find-my-phone request received", true);
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_clipboard) or std.mem.eql(u8, packet.packet_type, "kdeconnect.clipboard.paste")) {
        if (self.locked) return;
        const settings = if (self.store) |*value| &value.settings else return;
        if (!settings.clipboard_receive) return;
        var content = clipboard_plugin.parseContent(self.allocator, frame) catch return;
        defer content.deinit();
        if (!clipboard_plugin.allowed(settings.clipboard_send, settings.clipboard_receive, self.locked, false, false)) return;
        const now = nowMillis();
        switch (content.kind) {
            .text => {
                const text = content.text_value orelse return;
                if (!self.clipboard_echo.shouldForward(false, self.locked, false, device_id, text, now)) return;
                if (self.hooks.clipboard_text) |hook| hook(self.hooks.context, text);
            },
            .image => {
                const encoded = content.base64_value orelse return;
                const decoded = sms_model.decodeBase64(self.allocator, encoded, .{}) catch return;
                defer self.allocator.free(decoded);
                if (!self.clipboard_echo.shouldForward(false, self.locked, false, device_id, decoded, now)) return;
                if (self.hooks.clipboard_image) |hook| hook(self.hooks.context, decoded);
            },
            .file => {},
        }
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_clipboard_connect)) {
        var connect = clipboard_plugin.parseConnect(self.allocator, frame) catch return;
        defer connect.deinit();
        _ = connect.enabled;
        return;
    }
    if (std.mem.eql(u8, packet.packet_type, protocol.packet_notification)) {
        if (self.locked) return;
        var record = notification_plugin.parseRecord(self.allocator, frame) catch return;
        defer record.deinit();
        self.presentPhoneNotification(device_id, &record);
        return;
    }
}

fn clipUtf8(buffer: []u8, input: []const u8) []const u8 {
    if (input.len <= buffer.len) {
        @memcpy(buffer[0..input.len], input);
        return buffer[0..input.len];
    }
    var end = buffer.len;
    while (end > 0 and (input[end] & 0xc0) == 0x80) end -= 1;
    @memcpy(buffer[0..end], input[0..end]);
    return buffer[0..end];
}

fn defaultDownloadDirectory(buffer: []u8) ?[]const u8 {
    const home = std.c.getenv("HOME") orelse return null;
    const home_slice = std.mem.span(home);
    if (!std.fs.path.isAbsolute(home_slice)) return null;
    return std.fmt.bufPrint(buffer, "{s}/Downloads", .{home_slice}) catch null;
}

fn onPayloadDone(ptr: ?*anyopaque, outcome: payload_mod.Outcome) void {
    const slot: *PayloadSlot = @ptrCast(@alignCast(ptr.?));
    const service = slot.service orelse return;
    const kind = slot.kind;
    const device_id = slot.device_id;
    const filename = slot.filename;
    slot.* = .{};
    if (service.stopping) return;
    switch (outcome) {
        .memory => |memory| {
            service.storeAttachment(device_id.slice(), filename.slice(), memory.bytes);
            service.emit();
        },
        .file => {
            if (!service.locked) if (service.hooks.notify) |hook| {
                var name_buffer: [256]u8 = undefined;
                const name = clipUtf8(&name_buffer, filename.slice());
                hook(service.hooks.context, "File received", name, false);
            };
        },
        .failed => |reason| {
            if (!service.locked) if (service.hooks.notify) |hook| {
                var name_buffer: [256]u8 = undefined;
                var body_buffer: [512]u8 = undefined;
                const name = clipUtf8(&name_buffer, filename.slice());
                const body = std.fmt.bufPrint(&body_buffer, "{s}: {s}", .{ name, reason }) catch reason;
                hook(service.hooks.context, "File transfer failed", body, false);
            };
        },
    }
    _ = kind;
}

fn onSenderDone(ptr: ?*anyopaque, outcome: payload_mod.SenderOutcome) void {
    const slot: *PayloadSlot = @ptrCast(@alignCast(ptr.?));
    const service = slot.service orelse return;
    const filename = slot.filename;
    slot.* = .{};
    if (service.stopping or service.locked) return;
    switch (outcome) {
        .completed => if (service.hooks.notify) |hook| {
            var name_buffer: [256]u8 = undefined;
            const name = clipUtf8(&name_buffer, filename.slice());
            hook(service.hooks.context, "File sent", name, false);
        },
        .failed => |reason| if (service.hooks.notify) |hook| {
            var name_buffer: [256]u8 = undefined;
            var body_buffer: [512]u8 = undefined;
            const name = clipUtf8(&name_buffer, filename.slice());
            const body = std.fmt.bufPrint(&body_buffer, "{s}: {s}", .{ name, reason }) catch reason;
            hook(service.hooks.context, "File transfer failed", body, false);
        },
    }
}

fn onDisconnected(ptr: ?*anyopaque, device_id: []const u8) void {
    const self = serviceFromContext(ptr);
    const device = self.devices.find(device_id) orelse return;
    device.reachable = false;
    device.state = .disconnected;
    device.sms_last_sync_us = 0;
    device.clearPeerCertificate(self.allocator);
    self.emit();
}

fn onConflict(ptr: ?*anyopaque, reason: []const u8) void {
    const self = serviceFromContext(ptr);
    if (self.transport) |transport| {
        self.transport = null;
        transport.stop();
    }
    self.enterConflict(reason);
}

fn onTick(ptr: ?*anyopaque) void {
    const self = serviceFromContext(ptr);
    const now = nowSeconds();
    const now_us = glib.getMonotonicTime();
    var changed = false;
    for (self.devices.items()) |device| {
        if (device.pairing_state.expire(self.allocator, now)) {
            device.state = if (device.paired) .connected else .disconnected;
            self.closePairNotices(device.id.slice());
            changed = true;
        }
        if (device.canSend(self.locked) and device.pluginEnabled(.sms) and self.interest.count() != 0 and (device.sms_last_sync_us == 0 or now_us - device.sms_last_sync_us >= sms_refresh_interval_us)) {
            if (self.sendEmpty(device.id.slice(), sms_model.conversations_request_packet)) |_| {
                device.sms_last_sync_us = now_us;
            } else |_| {}
        }
    }
    if (changed) self.emit();
}

test "service lock and view leases block mutations" {
    const testing = std.testing;
    var service = KdeConnect.init(testing.allocator, null, null);
    const owner = try service.acquireView();
    try testing.expectError(error.StaleGeneration, service.checkView(owner, service.generation + 1));
    service.setLocked(true);
    try testing.expectError(error.Locked, service.acquireView());
    try testing.expect(!service.interest.contains(owner));
}

test "bounded status pages fit the control frame and paginate every device" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    var service = KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    try service.startWithRoots(testing.io, root, cache);
    const owner = try service.acquireView();
    var long_commands: [64][]const u8 = undefined;
    var long_filters: [64][]const u8 = undefined;
    var addresses: [16][]const u8 = undefined;
    const long_storage: [200]u8 = @splat('x');
    const long_text = long_storage[0..];
    for (&long_commands) |*item| item.* = long_text;
    for (&long_filters) |*item| item.* = long_text;
    for (&addresses) |*item| item.* = long_text;
    try service.setSetting(owner, service.revision, .{ .command_allowlist = &long_commands, .notification_filters = &long_filters, .custom_addresses = &addresses });
    for (0..32) |index| {
        const device = try service.devices.allocate(testing.allocator);
        var id: [40]u8 = undefined;
        const id_text = try std.fmt.bufPrint(&id, "abcdefghijklmnopqrstuvwxyzABCDE{d}", .{index});
        device.id = try device_mod.Text(38).init(id_text);
        device.name = try device_mod.Text(256).init("Phone name that is bounded 32 char");
        device.paired = true;
        device.reachable = true;
    }
    var offset: u16 = 0;
    var seen: usize = 0;
    while (true) {
        const json = try service.statusPageJson(testing.allocator, offset);
        defer testing.allocator.free(json);
        try testing.expect(json.len <= max_status_bytes);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
        try testing.expectEqual(@as(i64, 32), value.object.get("total_devices").?.integer);
        const devices = value.object.get("devices").?.array.items;
        seen += devices.len;
        const next_value = value.object.get("next_offset");
        if (next_value) |next| {
            const next_offset: u16 = @intCast(next.integer);
            try testing.expect(next_offset > offset);
            try testing.expect(devices.len != 0);
            offset = next_offset;
        } else break;
    }
    try testing.expectEqual(@as(usize, 32), seen);
}

test "kde connect lazy pools keep service state bounded" {
    const testing = std.testing;
    try testing.expect(@sizeOf(KdeConnect) < 64 * 1024);
    var service = KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    try testing.expectEqual(@as(usize, 0), service.devices.count);
    for (service.remote_notices) |slot| try testing.expect(slot == null);
}

test "status snapshot is bounded and contains no certificate material" {
    const testing = std.testing;
    var service = KdeConnect.init(testing.allocator, null, null);
    const json = try service.statusJson(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "certificate") == null);
    try testing.expect(std.mem.indexOf(u8, json, "private") == null);
    try testing.expect(std.mem.indexOf(u8, json, "conflict_reason") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"firewall\":") != null);
    for (service.remote_notices) |slot| try testing.expect(slot == null);
}

const FirewallTestState = struct {
    available: bool = true,
    calls: usize = 0,
    codes: [3]c_int = .{ 0, 0, 0 },
    seen: [3][:0]const u8 = .{ "", "", "" },

    fn availableFn(ptr: ?*anyopaque) bool {
        const state: *FirewallTestState = @ptrCast(@alignCast(ptr.?));
        return state.available;
    }

    fn runFn(ptr: ?*anyopaque, rule: [:0]const u8) c_int {
        const state: *FirewallTestState = @ptrCast(@alignCast(ptr.?));
        if (state.calls < state.seen.len) state.seen[state.calls] = rule;
        const code = if (state.calls < state.codes.len) state.codes[state.calls] else 0;
        state.calls += 1;
        return code;
    }
};

test "firewall action applies fixed rules sequentially and reports denial or failure" {
    const testing = std.testing;
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try std.fmt.allocPrint(testing.allocator, "/proc/self/fd/{d}", .{temporary.dir.handle});
    defer testing.allocator.free(root);
    const cache = try std.fmt.allocPrint(testing.allocator, "{s}/cache", .{root});
    defer testing.allocator.free(cache);
    var state = FirewallTestState{};
    var service = KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    service.firewall_runner = .{ .context = &state, .available = FirewallTestState.availableFn, .run = FirewallTestState.runFn };
    try service.startWithRoots(testing.io, root, cache);
    try testing.expect(service.firewall_available);
    try testing.expectEqualStrings("not_checked", service.firewall_status);
    const owner = try service.acquireView();
    try testing.expectError(error.StaleGeneration, service.openFirewall(owner, service.generation + 1));
    try service.openFirewall(owner, service.generation);
    try testing.expect(!service.firewall_busy);
    try testing.expectEqualStrings("applied", service.firewall_status);
    try testing.expect(service.firewall_err == null);
    try testing.expectEqual(@as(usize, 3), state.calls);
    for (policy_mod.firewall_rules, state.seen) |expected, actual| try testing.expectEqualStrings(expected, actual);

    const json = try service.statusJson(testing.allocator);
    defer testing.allocator.free(json);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Snapshot = struct {
        firewall: struct {
            available: bool,
            busy: bool,
            status: []const u8,
            @"error": ?[]const u8 = null,
        },
    };
    const snapshot = try std.json.parseFromSliceLeaky(Snapshot, arena.allocator(), json, .{ .ignore_unknown_fields = true });
    try testing.expect(snapshot.firewall.available);
    try testing.expect(!snapshot.firewall.busy);
    try testing.expectEqualStrings("applied", snapshot.firewall.status);
    try testing.expect(snapshot.firewall.@"error" == null);

    state = .{ .codes = .{ 0, 126, 0 } };
    try service.openFirewall(owner, service.generation);
    try testing.expectEqual(@as(usize, 2), state.calls);
    try testing.expectEqualStrings("denied", service.firewall_status);
    try testing.expectEqualStrings("Administrator authorization was denied or cancelled.", service.firewall_err.?);

    state = .{ .codes = .{ 1, 0, 0 } };
    try service.openFirewall(owner, service.generation);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expectEqualStrings("failed", service.firewall_status);
    try testing.expectEqualStrings("The firewall rules could not be applied.", service.firewall_err.?);

    state = .{ .available = false };
    service.firewall_runner = .{ .context = &state, .available = FirewallTestState.availableFn, .run = FirewallTestState.runFn };
    try testing.expectError(error.FirewallUnavailable, service.openFirewall(owner, service.generation));
    try testing.expect(!service.firewall_available);
    try testing.expectEqualStrings("unavailable", service.firewall_status);
    try testing.expect(service.firewall_err != null);
}

test "firewall action rejects busy locked and stale views" {
    const testing = std.testing;
    var state = FirewallTestState{};
    var service = KdeConnect.init(testing.allocator, null, null);
    defer service.deinit();
    service.firewall_runner = .{ .context = &state, .available = FirewallTestState.availableFn, .run = FirewallTestState.runFn };
    const owner = try service.acquireView();
    try testing.expectError(error.StaleGeneration, service.openFirewall(owner, service.generation + 1));
    service.firewall_busy = true;
    try testing.expectError(error.Busy, service.openFirewall(owner, service.generation));
    service.firewall_busy = false;
    service.setLocked(true);
    try testing.expectError(error.Locked, service.openFirewall(owner, service.generation));
}
