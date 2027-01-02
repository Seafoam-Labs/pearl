//! Pearl editor facade. Borrows the session preference authority; never owns a
//! popup, window, persistence writer, service agent or frontend widget.
const std = @import("std");
const glib = @import("glib2");
const Service = @import("../config/service.zig").Service;
const model = @import("../config/preferences.zig");
const protocol = @import("protocol.zig");
const p = @import("editor_protocol.zig");
const Transfer = @import("transfer.zig").Transfer;
const a = std.heap.c_allocator;
fn now() i64 {
    return @divTrunc(glib.getMonotonicTime(), 1000);
}
pub const Peer = struct {
    scope: @import("live_backend.zig").Scope = .{},
    target: ?protocol.navigation.Target = null,
    view: u64 = 0,
    serial: u64 = 0,
    subscribed: bool = false,
    transfer: ?Transfer = null,
    pub fn clearTransfer(self: *Peer) void {
        if (self.transfer) |*t| t.deinit(a);
        self.transfer = null;
    }
    pub fn deinit(self: *Peer) void {
        self.clearTransfer();
        self.* = .{};
    }
    pub fn expire(self: *Peer) void {
        if (self.transfer) |t| if (now() >= t.deadline) self.clearTransfer();
    }
    fn next(self: *Peer) !u64 {
        if (self.serial == std.math.maxInt(u64)) return error.ResourceLimit;
        self.serial += 1;
        return self.serial;
    }
};
const Receipt = struct {
    nonce: [32]u8,
    fingerprint: [64]u8,
    state: enum { pending, succeeded, failed } = .pending,
    job: ?u64 = null,
    completed: i64 = 0,
    failure: ?anyerror = null,
    aqueous_job: ?u64 = null,
    virtual_job: ?u64 = null,
    aqueous_reload: bool = false,
    live_pending: @import("live_backend.zig").Pending = .none,
    draft_revision: u64 = 0,
    revision: u64 = 0,
};
pub const Backend = struct {
    service: *Service,
    live: ?@import("live_backend.zig").Live = null,
    aqueous: ?*@import("../config/aqueous_client.zig").Client = null,
    preview_owner: ?*Peer = null,
    context: *anyopaque,
    allowed: *const fn (*anyopaque) anyerror!void,
    revision: u64 = 1,
    ledger: [64]?Receipt = @splat(null),
    pub fn locked(self: *Backend) bool {
        self.allowed(self.context) catch return true;
        return false;
    }
    pub fn release(self: *Backend, peer: *Peer) void {
        if (self.live) |*live| live.release(&peer.scope);
        if (self.preview_owner == peer) {
            if (self.aqueous) |client| client.choose(false) catch {};
            self.preview_owner = null;
        }
    }
    pub fn changed(self: *Backend) void {
        if (self.locked()) if (self.service.theme_jobs.job) |job| job.cancel.cancel();
        self.revision +|= 1;
        for (&self.ledger) |*slot| if (slot.*) |*entry| {
            if (entry.state != .pending) continue;
            if (self.aqueous) |client| {
                if (entry.aqueous_job != null and entry.aqueous_job == client.completed_job) self.complete(entry, client.completed_error);
                if (entry.virtual_job != null and entry.virtual_job == client.virtual_completed_job) self.complete(entry, client.virtual_completed_error);
                if (entry.aqueous_reload and client.reload_ticket == null) self.complete(entry, if (client.reload_state == .applied) null else error.ReloadFailed);
            }
            if (entry.job != null and entry.job == self.service.completed_job) self.complete(entry, self.service.completed_error);
            if (entry.live_pending != .none) if (self.live) |*live| {
                if (!live.busy(entry.live_pending)) self.complete(entry, live.failureError(entry.live_pending));
            };
        };
    }
    fn complete(self: *Backend, entry: *Receipt, err: ?anyerror) void {
        entry.state = if (err == null) .succeeded else .failed;
        entry.failure = err;
        entry.completed = now();
        entry.draft_revision = self.service.draft.revision;
        entry.revision = self.service.revision;
    }
    fn receipt(_: *Backend, alloc: std.mem.Allocator, entry: Receipt) ![]const u8 {
        return std.json.Stringify.valueAlloc(alloc, .{ .operation = entry.nonce[0..], .state = entry.state, .receipt = .{ .draft_revision = p.num(entry.draft_revision), .revision = p.num(entry.revision) }, .error_code = if (entry.failure) |err| @errorName(err) else null }, .{});
    }
    fn find(self: *Backend, nonce: []const u8) ?*Receipt {
        for (&self.ledger) |*slot| if (slot.*) |*entry| {
            if (std.mem.eql(u8, &entry.nonce, nonce)) return entry;
        };
        return null;
    }
    fn reserve(self: *Backend, nonce: []const u8, fingerprint: [64]u8) !struct { entry: *Receipt, fresh: bool } {
        try @import("../aqueous/entities.zig").sessionToken(nonce);
        if (self.find(nonce)) |entry| {
            if (!std.mem.eql(u8, &entry.fingerprint, &fingerprint)) return error.Conflict;
            return .{ .entry = entry, .fresh = false };
        }
        for (&self.ledger) |*slot| {
            if (slot.*) |entry| if (entry.state == .pending or now() - entry.completed < 600000) continue;
            slot.* = .{ .nonce = nonce[0..32].*, .fingerprint = fingerprint };
            return .{ .entry = &slot.*.?, .fresh = true };
        }
        return error.Busy;
    }
    fn validation(self: *Backend, alloc: std.mem.Allocator) ?anyerror {
        const text = self.service.draft.text orelse return null;
        _ = model.parse(alloc, text) catch |err| return err;
        return null;
    }
    pub fn snapshot(self: *Backend, alloc: std.mem.Allocator) ![]const u8 {
        const s = self.service;
        const validation_error = self.validation(alloc);
        return std.json.Stringify.valueAlloc(alloc, .{
            .revision = p.num(s.revision),
            .theme_catalog_generation = p.num(s.theme_discovery.generation),
            .theme_discovery_degraded = s.theme_discovery.degraded,
            .draft_revision = p.num(s.draft.revision),
            .base_revision = p.num(if (s.draft.text != null) s.draft.base_revision else s.revision),
            .dirty = s.draft.text != null,
            .valid = validation_error == null,
            .validation = if (validation_error) |err| @errorName(err) else null,
            .conflict = s.draft.text != null and s.draft.base_revision != s.revision,
            .busy = s.job != null or s.pending_reload,
            .error_code = if (s.err) |err| @errorName(err) else null,
            .night_light = if (self.live) |live| if (live.night_light) |service| try service.snapshot(alloc) else null else null,
            .qt = s.qt_status,
            .applications = s.application_status,
            .qt_review_text = s.qt_review_text.slice(),
            .qt_review_digest = if (s.qt_review_digest) |*hash| @as(?[]const u8, hash) else null,
            .background = s.backgroundStatus(alloc) catch null,
            .export_error = if (s.export_error) |err| @errorName(err) else null,
            .locked = self.locked(),
        }, .{});
    }
    fn envelope(self: *Backend, peer: *Peer, alloc: std.mem.Allocator) ![]const u8 {
        const target = peer.target orelse return error.NoView;
        const kde_available = if (self.live) |live| live.kdeconnect != null else false;
        const available = (target.page != .aqueous or self.aqueous != null) and (target.page != .kdeconnect or kde_available) and (target.page != .accessibility or self.live != null);
        const state = try self.snapshot(alloc);
        const metadata = try std.json.Stringify.valueAlloc(alloc, .{ .page = target.page, .view = p.num(peer.view), .revision = p.num(self.revision), .available = available and !self.locked(), .reason = @as(?[]const u8, if (self.locked()) "Locked" else if (!available) "Unavailable" else null) }, .{});
        const data = if (self.live) |*live| if (!self.locked()) try std.json.Stringify.valueAlloc(alloc, try live.page(alloc, &peer.scope, target.page, self.revision, 0), .{}) else "null" else "null";
        return std.fmt.allocPrint(alloc, "{s},\"snapshot\":{s},\"live\":{s}}}", .{ metadata[0 .. metadata.len - 1], state, data });
    }
    pub fn handle(self: *Backend, peer: *Peer, request: protocol.Request, alloc: std.mem.Allocator) ![]const u8 {
        if (self.live) |*live| live.preferences = self.service;
        const params = request.params orelse return error.InvalidRequest;
        peer.expire();
        switch (request.op) {
            .@"power.settings" => {
                const v = try p.fields(@import("live_protocol.zig").PowerSettings, alloc, params);
                try self.allowed(self.context);
                if (try p.number(v.view) != peer.view or peer.target == null or peer.target.?.page != .power or peer.scope.power == null) return error.StaleView;
                const revision = try p.number(v.revision);
                const live = if (self.live) |*live| live else return error.Unavailable;
                if ((v.source == .battery or v.field == .automatic_saver) and !live.power.battery_present) return error.Unavailable;
                if (v.field == .dim and (!live.power.brightnessAvailable() or !live.lifecycle.idle.screenAvailable())) return error.Unavailable;
                if (v.field == .screen_off_seconds and !live.lifecycle.idle.screenAvailable()) return error.Unavailable;
                if (v.field == .panel_off_seconds and !live.lifecycle.idle.screenAvailable()) return error.Unavailable;
                if (v.field == .automatic_saver and !live.power.profiles[0]) return error.Unavailable;
                const canonical = try std.json.Stringify.valueAlloc(alloc, .{ .op = request.op, .params = v }, .{});
                const reserved = try self.reserve(v.operation, p.digest(canonical));
                if (!reserved.fresh) return self.receipt(alloc, reserved.entry.*);
                self.service.applyPower(revision, v.source, v.field, v.value) catch |err| {
                    self.complete(reserved.entry, err);
                    return self.receipt(alloc, reserved.entry.*);
                };
                reserved.entry.job = self.service.jobs;
                return self.receipt(alloc, reserved.entry.*);
            },
            .@"sound.hide" => {
                const v = try p.fields(@import("live_protocol.zig").SoundHide, alloc, params);
                try self.allowed(self.context);
                if (try p.number(v.view) != peer.view or peer.target == null or peer.target.?.page != .sound) return error.StaleView;
                const revision = try p.number(v.revision);
                const live = if (self.live) |*live| live else return error.Unavailable;
                if (v.name.len == 0 or v.name.len > 256) return error.InvalidRequest;
                if (v.hidden) {
                    // Only a present, non-default sink/source can be hidden; hiding
                    // changes no server state, so the default must stay visible.
                    var found = false;
                    for (live.audio.devices[0..live.audio.count]) |*device| {
                        if ((device.key.kind != .sink and device.key.kind != .source) or !std.mem.eql(u8, device.name.slice(), v.name)) continue;
                        const current = live.audio.default(device.key.kind);
                        if (current != null and current.?.key.index == device.key.index) return error.InvalidRequest;
                        found = true;
                        break;
                    }
                    if (!found) return error.Unavailable;
                }
                const canonical = try std.json.Stringify.valueAlloc(alloc, .{ .op = request.op, .params = v }, .{});
                const reserved = try self.reserve(v.operation, p.digest(canonical));
                if (!reserved.fresh) return self.receipt(alloc, reserved.entry.*);
                self.service.applySoundHide(revision, v.name, v.hidden) catch |err| {
                    self.complete(reserved.entry, err);
                    return self.receipt(alloc, reserved.entry.*);
                };
                reserved.entry.job = self.service.jobs;
                return self.receipt(alloc, reserved.entry.*);
            },
            .@"notifications.test" => {
                const f = @import("../services/notification_filter_policy.zig");
                const v = try p.fields(struct { view: []const u8, draft_revision: []const u8, revision: []const u8, sample_serial: []const u8, sample: f.Sample }, alloc, params);
                try self.allowed(self.context);
                if (peer.target == null or peer.target.?.page != .notifications) return error.WrongPage;
                if (try p.number(v.view) != peer.view) return error.StaleView;
                if (try p.number(v.draft_revision) != self.service.draft.revision or try p.number(v.revision) != self.service.revision) return error.StaleDraft;
                if (self.service.job != null or self.service.pending_reload) return error.Busy;
                _ = try p.number(v.sample_serial);
                const sample = try p.fields(f.Sample, alloc, params.object.get("sample") orelse return error.InvalidRequest);
                try sample.validate();
                const config = if (self.service.draft.text) |bytes| (try model.parse(alloc, bytes)).notifications else self.service.prefs().notifications;
                var compiled = try f.Compiled.init(alloc, config);
                defer compiled.deinit();
                const result = try compiled.evaluate(sample.record());
                const Match = struct { id: []const u8, name: []const u8 };
                var matches: [f.max_rules]Match = undefined;
                for (result.indices[0..result.count], matches[0..result.count]) |index, *match| match.* = .{ .id = config.rules[index].id, .name = config.rules[index].name };
                return std.json.Stringify.valueAlloc(alloc, .{ .decision = result.decision, .matches = matches[0..result.count], .draft_revision = v.draft_revision, .revision = v.revision, .sample_serial = v.sample_serial, .dirty = self.service.draft.text != null, .filters_enabled = config.filters_enabled }, .{});
            },
            .@"theme.asset" => {
                const v = try p.fields(struct { preview: bool, revision: []const u8, digest: []const u8, offset: u32 }, alloc, params);
                try self.allowed(self.context);
                const revision = try p.number(v.revision);
                try @import("libpearl").package_model.digest(v.digest);
                const blobs = if (v.preview) blk: {
                    if (revision != self.service.theme_jobs.serial or self.service.theme_jobs.job != null) return error.StaleThemeAsset;
                    break :blk self.service.theme_jobs.blobs;
                } else blk: {
                    if (revision != self.service.appearance) return error.StaleThemeAsset;
                    const job = self.service.live orelse return error.StaleThemeAsset;
                    break :blk job.custom.blobs;
                };
                for (blobs) |blob| if (std.mem.eql(u8, blob.digest, v.digest)) {
                    if (v.offset > blob.bytes.len) return error.InvalidAssetOffset;
                    const chunk = blob.bytes[v.offset..@min(blob.bytes.len, v.offset + 48 * 1024)];
                    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(chunk.len));
                    _ = std.base64.standard.Encoder.encode(encoded, chunk);
                    return std.json.Stringify.valueAlloc(alloc, .{ .digest = blob.digest, .offset = v.offset, .total = blob.bytes.len, .data = encoded }, .{});
                };
                return error.ThemeAssetUnavailable;
            },
            .@"theme.start" => {
                const v = try p.fields(struct { request: []const u8 }, alloc, params);
                try self.allowed(self.context);
                var command = try @import("libpearl").package_model.parse(@import("../theme/commands.zig").Request, alloc, v.request, @import("../theme/commands.zig").request_limit);
                self.service.theme_jobs.publication_guard = .{};
                if (command.action == .application_review or command.action == .application_install or command.action == .application_retry or command.action == .application_refresh) {
                    if (self.service.job != null or self.service.pending_reload) return error.Busy;
                    if (try p.number(command.revision) != self.service.revision) return error.Conflict;
                    const preferences = self.service.prefs();
                    if (!preferences.matugen.enabled) return error.ApplicationManagementDisabled;
                    if (command.action == .application_refresh) {
                        if (!std.mem.eql(u8, command.id, "pywalfox")) return error.UnsupportedApplicationRefresh;
                        const target = self.service.application_status.targets[@backingInt(@import("pearl-themes").matugen_profiles.Application.pywalfox)];
                        if ((target.state != .activation_required and target.state != .applied) or target.applied_generation != self.service.application_status.desired_generation) return error.ApplicationColorsNotApplied;
                    }
                    command.sha256 = (self.service.live orelse return error.Unavailable).application_digest;
                    if (command.sha256.len == 0) return error.ProfileUnavailable;
                    self.service.application_action_generation = self.service.appearance;
                    self.service.theme_jobs.publication_guard = .{ .gate = &self.service.publication, .generation = self.service.publication.generation };
                }
                try self.service.theme_jobs.start(self.service.app, try std.json.Stringify.valueAlloc(alloc, command, .{}));
                return self.service.theme_jobs.status(alloc);
            },
            .@"theme.get", .@"theme.cancel" => {
                self.service.updateApplicationJob();
                const v = try p.fields(struct { serial: ?[]const u8 = null }, alloc, params);
                try self.allowed(self.context);
                if (v.serial) |serial| if (try p.number(serial) != self.service.theme_jobs.serial) return error.StaleThemeJob;
                if (request.op == .@"theme.cancel") if (self.service.theme_jobs.job) |job| job.cancel.cancel();
                return self.service.theme_jobs.status(alloc);
            },
            .@"qt.retry", .@"qt.review", .@"qt.reapply" => {
                const v = try p.fields(struct { revision: []const u8, digest: ?[]const u8 = null }, alloc, params);
                if (self.locked()) return error.Locked;
                const digest = if (v.digest) |value| try p.hash(value) else null;
                if (request.op == .@"qt.reapply") {
                    const expected = self.service.qt_review_digest orelse return error.QtReviewRequired;
                    if (digest == null or !std.mem.eql(u8, &expected, &digest.?)) return error.QtReviewChanged;
                } else if (digest != null) return error.InvalidRequest;
                try self.service.retryQt(try p.number(v.revision), request.op == .@"qt.review", digest);
                return "{}";
            },
            .@"background.retry" => {
                _ = try p.fields(struct {}, alloc, params);
                try self.allowed(self.context);
                self.service.retryBackground();
                return "{}";
            },
            .@"aqueous.get" => {
                _ = try p.fields(struct {}, alloc, params);
                peer.subscribed = true;
                return self.aqueousState(peer, alloc);
            },
            .@"aqueous.action" => return self.aqueousAction(peer, request, alloc),
            .@"page.enter" => {
                const v = try p.fields(p.Enter, alloc, params);
                const target = protocol.navigation.normalize(protocol.navigation.Target{ .page = v.page, .section = v.section });
                try target.validate();
                if (self.live) |*live| {
                    if (!self.locked()) {
                        const needs_lease = switch (target.page) {
                            .network => peer.scope.network == null,
                            .bluetooth => peer.scope.bluetooth == null,
                            .kdeconnect => peer.scope.kdeconnect == null,
                            .power => peer.scope.power == null,
                            .overview => !peer.scope.media,
                            else => false,
                        };
                        if (peer.target == null or peer.target.?.page != target.page or needs_lease) try live.enter(&peer.scope, target.page);
                    } else live.release(&peer.scope);
                }
                peer.view = try peer.next();
                // Canonical section storage never borrows a request arena.
                peer.target = .{ .page = target.page, .section = if (target.section) |section| protocol.navigation.aqueous_sections[try protocol.navigation.aqueousSectionIndex(section)] else null };
                peer.subscribed = true;
                return self.envelope(peer, alloc);
            },
            .@"page.leave" => {
                const v = try p.fields(p.Leave, alloc, params);
                if (try p.number(v.view) != peer.view) return error.StaleView;
                self.release(peer);
                peer.target = null;
                return "{}";
            },
            .@"page.get" => {
                const v = try p.fields(p.GetPage, alloc, params);
                if (try p.number(v.view) != peer.view or peer.target == null) return error.StaleView;
                if (v.revision) |revision| if (try p.number(revision) == self.revision) return "{\"unchanged\":true}";
                return self.envelope(peer, alloc);
            },
            .@"list.get" => {
                const v = try p.fields(@import("live_protocol.zig").List, alloc, params);
                if (try p.number(v.view) != peer.view or peer.target == null) return error.StaleView;
                if (try p.number(v.revision) != self.revision) return error.Stale;
                try self.allowed(self.context);
                const live = if (self.live) |*live| live else return error.Unsupported;
                const offset = try p.number(v.offset);
                if (offset > 128) return error.InvalidOffset;
                return std.json.Stringify.valueAlloc(alloc, try live.page(alloc, &peer.scope, peer.target.?.page, self.revision, @intCast(offset)), .{});
            },
            .@"users.password" => {
                const v = try p.fields(struct { action: []const u8 }, alloc, params);
                try self.allowed(self.context);
                const live = self.live orelse return error.Unsupported;
                const service = live.password orelse return error.Unsupported;
                if (std.mem.eql(u8, v.action, "start")) try service.start();
                if (std.mem.eql(u8, v.action, "cancel")) service.cancel();
                return std.json.Stringify.valueAlloc(alloc, service.statusSnapshot(), .{});
            },
            .@"launcher-icon.retry", .@"night-light.action", .@"plugin.refresh", .@"plugin.action", .@"audio.set", .@"brightness.set", .@"charge-limit.set", .@"profile.set", .@"network.action", .@"network.editor", .@"bluetooth.action", .@"bluetooth.service", .@"kdeconnect.action", .@"kdeconnect.setting", .@"kdeconnect.firewall", .@"prompt.answer", .@"notifications.action", .@"lifecycle.action", .@"power.action", .@"media.action", .@"layout.get", .@"layout.set", .@"speech.action", .@"accessibility.action" => return self.liveMutate(peer, request, alloc),
            .@"document.get" => {
                const v = try p.fields(p.GetDocument, alloc, params);
                if (peer.transfer != null) return error.TransferBusy;
                if (v.domain == .aqueous) return self.aqueousDocument(peer, v, alloc);
                const expected = if (v.kind == .committed) self.service.revision else self.service.draft.revision;
                if (try p.number(v.revision) != expected) return error.StaleDraft;
                const bytes = switch (v.kind) {
                    .committed => try std.json.Stringify.valueAlloc(alloc, self.service.prefs(), .{}),
                    .draft => self.service.draft.text orelse try std.json.Stringify.valueAlloc(alloc, self.service.prefs(), .{}),
                    .base => self.service.draft.base orelse try std.json.Stringify.valueAlloc(alloc, self.service.prefs(), .{}),
                    else => return error.InvalidRequest,
                };
                const id = try peer.next();
                const hash = p.digest(bytes);
                const t = try Transfer.create(a, id, bytes.len, hash, now(), false);
                @memcpy(t.data, bytes);
                peer.transfer = t;
                return std.json.Stringify.valueAlloc(alloc, .{ .transfer = p.num(id), .revision = p.num(expected), .bytes = p.num(bytes.len), .sha256 = hash[0..], .chunks = p.num((bytes.len + 32767) / 32768) }, .{});
            },
            .@"document.read" => {
                const v = try p.fields(p.ReadDocument, alloc, params);
                const t = if (peer.transfer) |*t| t else return error.StaleTransfer;
                const offset = try p.number(v.offset);
                const chunk = try t.read(try p.number(v.transfer), offset, now());
                const payload = try std.json.Stringify.valueAlloc(alloc, .{ .offset = p.num(offset), .text = chunk, .done = t.offset == t.data.len }, .{});
                if (t.offset == t.data.len) peer.clearTransfer();
                return payload;
            },
            .@"document.begin" => {
                const v = try p.fields(p.BeginDocument, alloc, params);
                try self.allowed(self.context);
                if (peer.transfer != null) return error.TransferBusy;
                const expected = try p.number(v.expected_draft_revision);
                const base = try p.number(v.base_revision);
                if (v.domain == .aqueous) {
                    const client = self.aqueous orelse return error.Unsupported;
                    try client.checkDraft(expected, base);
                    var t = try Transfer.createBounded(a, try peer.next(), std.math.cast(usize, try p.number(v.bytes)) orelse return error.DocumentTooLarge, try p.hash(v.sha256), now(), true, (protocol.Limits{}).aqueous_request_bytes);
                    t.domain = .aqueous;
                    t.draft_revision = expected;
                    t.base_revision = base;
                    peer.transfer = t;
                    return std.json.Stringify.valueAlloc(alloc, .{ .transfer = p.num(t.id) }, .{});
                }
                try self.service.draft.check(expected);
                if (base != (if (self.service.draft.text != null) self.service.draft.base_revision else self.service.revision)) return error.Conflict;
                var t = try Transfer.create(a, try peer.next(), std.math.cast(usize, try p.number(v.bytes)) orelse return error.DocumentTooLarge, try p.hash(v.sha256), now(), true);
                t.draft_revision = expected;
                t.base_revision = base;
                peer.transfer = t;
                return std.json.Stringify.valueAlloc(alloc, .{ .transfer = p.num(t.id) }, .{});
            },
            .@"document.write" => {
                const v = try p.fields(p.WriteDocument, alloc, params);
                try self.allowed(self.context);
                const t = if (peer.transfer) |*t| t else return error.StaleTransfer;
                try t.write(try p.number(v.transfer), try p.number(v.offset), v.text, now());
                return std.json.Stringify.valueAlloc(alloc, .{ .next_offset = p.num(t.offset) }, .{});
            },
            .@"document.cancel" => {
                const v = try p.fields(p.CancelDocument, alloc, params);
                if (peer.transfer) |t| if (t.id != try p.number(v.transfer)) return error.StaleTransfer;
                peer.clearTransfer();
                return "{}";
            },
            .@"operation.get" => {
                const v = try p.fields(p.GetOperation, alloc, params);
                try @import("../aqueous/entities.zig").sessionToken(v.operation);
                return if (self.find(v.operation)) |entry| self.receipt(alloc, entry.*) else "{\"state\":\"not_found\"}";
            },
            .@"frontend.close" => {
                const v = try p.fields(p.Close, alloc, params);
                // Later acknowledgments from another editor also prove retention.
                if (v.last_draft_revision) |revision| if (try p.number(revision) > self.service.draft.revision) return error.StaleDraft;
                if (self.preview_owner == peer) if (self.aqueous) |client| {
                    if (client.job != null) {
                        client.choose(false) catch {};
                        return error.PreviewPending;
                    }
                };
                self.release(peer);
                peer.deinit();
                return "{\"closed\":true}";
            },
            .@"document.finish", .@"draft.discard", .@"draft.merge", .@"draft.validate", .@"draft.apply" => return self.mutate(peer, request, alloc),
            else => return error.Unsupported,
        }
    }
    fn liveMutate(self: *Backend, peer: *Peer, request: protocol.Request, alloc: std.mem.Allocator) ![]const u8 {
        const ui = @import("live_protocol.zig");
        const e = @import("../aqueous/entities.zig");
        const params = request.params.?;
        const operation = try e.read([]const u8, alloc, try e.field(params, "operation"));
        const view = try e.read([]const u8, alloc, try e.field(params, "view"));
        try self.allowed(self.context);
        if (try p.number(view) != peer.view or peer.target == null) return error.StaleView;
        const canonical = switch (request.op) {
            inline .@"launcher-icon.retry", .@"night-light.action", .@"plugin.refresh", .@"plugin.action", .@"audio.set", .@"brightness.set", .@"charge-limit.set", .@"profile.set", .@"network.action", .@"network.editor", .@"bluetooth.action", .@"bluetooth.service", .@"kdeconnect.action", .@"kdeconnect.setting", .@"kdeconnect.firewall", .@"prompt.answer", .@"notifications.action", .@"lifecycle.action", .@"power.action", .@"media.action", .@"layout.get", .@"layout.set", .@"speech.action", .@"accessibility.action" => |op| blk: {
                const T = switch (op) {
                    .@"launcher-icon.retry" => ui.LauncherIconRetry,
                    .@"night-light.action" => ui.NightLight,
                    .@"plugin.refresh" => ui.PluginRefresh,
                    .@"plugin.action" => ui.Plugin,
                    .@"audio.set" => ui.Audio,
                    .@"brightness.set" => ui.Brightness,
                    .@"charge-limit.set" => ui.ChargeLimit,
                    .@"profile.set" => ui.Profile,
                    .@"network.action" => ui.Network,
                    .@"network.editor" => ui.NetworkEditor,
                    .@"bluetooth.action" => ui.Bluetooth,
                    .@"bluetooth.service" => ui.BluetoothService,
                    .@"kdeconnect.action" => ui.KdeConnectAction,
                    .@"kdeconnect.setting" => ui.KdeConnectSetting,
                    .@"kdeconnect.firewall" => ui.KdeConnectFirewall,
                    .@"prompt.answer" => ui.Answer,
                    .@"notifications.action" => ui.Notifications,
                    .@"lifecycle.action" => ui.Lifecycle,
                    .@"power.action" => ui.Power,
                    .@"media.action" => ui.Media,
                    .@"layout.get", .@"layout.set" => ui.Layout,
                    .@"speech.action" => ui.SpeechAction,
                    .@"accessibility.action" => ui.AccessibilityAction,
                    else => unreachable,
                };
                break :blk try std.json.Stringify.valueAlloc(alloc, .{ .op = op, .params = try p.fields(T, alloc, params) }, .{});
            },
            else => return error.Unsupported,
        };
        const reserved = try self.reserve(operation, p.digest(canonical));
        if (!reserved.fresh) return self.receipt(alloc, reserved.entry.*);
        const live = if (self.live) |*live| live else return error.Unsupported;
        const pending = live.perform(&peer.scope, peer.target.?.page, self.revision, request.op, params, alloc) catch |err| {
            self.complete(reserved.entry, err);
            return self.receipt(alloc, reserved.entry.*);
        };
        reserved.entry.live_pending = pending;
        if (pending == .none or !live.busy(pending)) self.complete(reserved.entry, null);
        self.revision +|= 1;
        return self.receipt(alloc, reserved.entry.*);
    }
    fn mutate(self: *Backend, peer: *Peer, request: protocol.Request, alloc: std.mem.Allocator) ![]const u8 {
        const params = request.params.?;
        const nonce = switch (request.op) {
            .@"document.finish" => (try p.fields(p.FinishDocument, alloc, params)).operation,
            .@"draft.apply" => (try p.fields(p.ApplyDraft, alloc, params)).operation,
            else => (try p.fields(p.DraftAction, alloc, params)).operation,
        };
        const canonical = switch (request.op) {
            .@"document.finish" => try std.json.Stringify.valueAlloc(alloc, .{ .op = request.op, .params = try p.fields(p.FinishDocument, alloc, params) }, .{}),
            .@"draft.apply" => try std.json.Stringify.valueAlloc(alloc, .{ .op = request.op, .params = try p.fields(p.ApplyDraft, alloc, params) }, .{}),
            else => try std.json.Stringify.valueAlloc(alloc, .{ .op = request.op, .params = try p.fields(p.DraftAction, alloc, params) }, .{}),
        };
        try self.allowed(self.context);
        const reserved = try self.reserve(nonce, p.digest(canonical));
        if (!reserved.fresh) return self.receipt(alloc, reserved.entry.*);
        self.perform(peer, request, alloc, reserved.entry) catch |err| {
            self.complete(reserved.entry, err);
            return self.receipt(alloc, reserved.entry.*);
        };
        if (reserved.entry.job == null) self.complete(reserved.entry, null);
        return self.receipt(alloc, reserved.entry.*);
    }
    fn perform(self: *Backend, peer: *Peer, r: protocol.Request, alloc: std.mem.Allocator, receipt_: *Receipt) !void {
        const params = r.params.?;
        switch (r.op) {
            .@"document.finish" => {
                const v = try p.fields(p.FinishDocument, alloc, params);
                const t = peer.transfer orelse return error.StaleTransfer;
                defer peer.clearTransfer();
                const bytes = try t.finish(try p.number(v.transfer), now());
                if (t.domain == .aqueous) {
                    const client = self.aqueous orelse return error.Unsupported;
                    try client.keepDraftExpected(bytes, t.draft_revision, t.base_revision);
                } else _ = try self.service.keepDraft(bytes, t.draft_revision, t.base_revision);
            },
            .@"draft.apply" => {
                const v = try p.fields(p.ApplyDraft, alloc, params);
                if (v.domain != .pearl) return error.InvalidRequest;
                try self.service.applyDraft(try p.number(v.expected_draft_revision), try p.number(v.base_revision));
                receipt_.job = self.service.jobs;
            },
            else => {
                const v = try p.fields(p.DraftAction, alloc, params);
                if (v.domain != .pearl) return error.InvalidRequest;
                const expected = try p.number(v.expected_draft_revision);
                switch (r.op) {
                    .@"draft.discard" => try self.service.discardDraft(expected),
                    .@"draft.merge" => try self.service.mergeDraft(expected),
                    .@"draft.validate" => {
                        try self.service.draft.check(expected);
                        if (self.validation(alloc)) |err| return err;
                    },
                    else => unreachable,
                }
            },
        }
    }
    fn aqueousState(self: *Backend, peer: *Peer, alloc: std.mem.Allocator) ![]const u8 {
        const c = self.aqueous orelse return error.Unsupported;
        return std.json.Stringify.valueAlloc(alloc, .{
            .version = p.num(c.version),
            .revision = p.num(c.revision),
            .review_version = p.num(c.review_version),
            .report_version = p.num(c.report_version),
            .review_revision = if (c.review_revision) |revision| @as(?p.Number, p.num(revision)) else null,
            .live = c.live != null,
            .draft = c.draft != null,
            .busy = c.job != null or c.reload_ticket != null or c.virtualBusy(),
            .locked = self.locked(),
            .can_record = c.can_record(c.context),
            .can_reload = c.can_reload(c.context),
            .conflict = c.conflict(),
            .unresolved = c.unresolved,
            .outcome = c.outcome,
            .reload_state = c.reload_state,
            .toolkit = c.toolkit,
            .save_state = c.save_state,
            .receipt = c.receipt,
            .display_state = c.display_state,
            .impact_route = c.impact_route,
            .error_code = if (c.err) |err| @errorName(err) else null,
            .detail = std.mem.sliceTo(&c.detail, 0),
            .phase = c.previewPhase(),
            .seconds = c.remaining(),
            .owns_preview = self.preview_owner == peer,
            .virtual_busy = c.virtualBusy(),
            .virtual_failure = c.virtualFailure(),
            .virtual_result_id = p.num(c.virtualResultId()),
            .virtual_result = c.virtualResultKind(),
            .virtual_result_name = c.virtualResultName(),
        }, .{});
    }
    fn aqueousDocument(self: *Backend, peer: *Peer, v: p.GetDocument, alloc: std.mem.Allocator) ![]const u8 {
        try self.allowed(self.context);
        const c = self.aqueous orelse return error.Unsupported;
        const revision = switch (v.kind) {
            .committed => c.version,
            .draft, .base => c.revision,
            .review => c.review_version,
            .report, .preview => c.report_version,
        };
        if (try p.number(v.revision) != revision) return error.StaleDraft;
        const generated: ?[]u8 = switch (v.kind) {
            .committed => try std.json.Stringify.valueAlloc(a, c.value(), .{}),
            .base => try std.json.Stringify.valueAlloc(a, c.baseValue(), .{}),
            else => null,
        };
        defer if (generated) |bytes| a.free(bytes);
        const bytes = switch (v.kind) {
            .committed, .base => generated.?,
            .draft => c.draft orelse "null",
            .review => c.review orelse "null",
            .report => c.report orelse "null",
            .preview => c.preview_report orelse "null",
        };
        const hash = p.digest(bytes);
        var t = try Transfer.createBounded(a, try peer.next(), bytes.len, hash, now(), false, (protocol.Limits{}).aqueous_response_bytes);
        t.domain = .aqueous;
        @memcpy(t.data, bytes);
        peer.transfer = t;
        return std.json.Stringify.valueAlloc(alloc, .{ .transfer = p.num(t.id), .revision = p.num(revision), .bytes = p.num(bytes.len), .sha256 = hash[0..], .chunks = p.num((bytes.len + 32767) / 32768) }, .{});
    }
    fn aqueousAction(self: *Backend, peer: *Peer, r: protocol.Request, alloc: std.mem.Allocator) ![]const u8 {
        const v = try p.fields(@import("aqueous_protocol.zig").Action, alloc, r.params.?);
        try self.allowed(self.context);
        const c = self.aqueous orelse return error.Unsupported;
        const canonical = try std.json.Stringify.valueAlloc(alloc, .{ .op = r.op, .params = v }, .{});
        const reserved = try self.reserve(v.operation, p.digest(canonical));
        if (!reserved.fresh) return self.receipt(alloc, reserved.entry.*);
        self.aqueousPerform(peer, c, v, reserved.entry) catch |err| {
            self.complete(reserved.entry, err);
            return self.receipt(alloc, reserved.entry.*);
        };
        if (reserved.entry.aqueous_job == null and reserved.entry.virtual_job == null and !reserved.entry.aqueous_reload) self.complete(reserved.entry, null);
        c.changed(c.context);
        return self.receipt(alloc, reserved.entry.*);
    }
    fn aqueousPerform(self: *Backend, peer: *Peer, c: *@import("../config/aqueous_client.zig").Client, v: @import("aqueous_protocol.zig").Action, entry: *Receipt) !void {
        if (v.action == .revert) {
            if (self.preview_owner != peer) return error.NotOwner;
            return c.choose(false);
        }
        if (v.action == .resolve) {
            try c.resolve();
            entry.aqueous_job = c.jobs;
            return;
        }
        if (v.action == .create_virtual) {
            try c.createVirtual();
            entry.virtual_job = c.virtual_jobs;
            return;
        }
        if (v.action == .remove_virtual) {
            const name = v.name orelse return error.InvalidRequest;
            try c.removeVirtual(name);
            entry.virtual_job = c.virtual_jobs;
            return;
        }
        try c.checkDraft(try p.number(v.expected_draft_revision), try p.number(v.version));
        switch (v.action) {
            .refresh, .validate, .apply => {
                try c.begin(switch (v.action) {
                    .refresh => .refresh,
                    .validate => .validate,
                    else => .apply,
                });
                entry.aqueous_job = c.jobs;
                if (v.action == .apply) self.preview_owner = peer;
            },
            .discard => {
                if (c.job != null) return error.Busy;
                c.discard();
            },
            .rebase => try c.rebase(),
            .identify => try c.identify(),
            .reload => {
                try c.requestReload();
                entry.aqueous_reload = true;
            },
            .keep => {
                if (self.preview_owner != peer) return error.NotOwner;
                try c.choose(true);
            },
            .revert, .resolve, .create_virtual, .remove_virtual => unreachable,
        }
    }
};
