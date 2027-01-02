//! Borrowed live-service adapters. Leases and confirmations belong to a peer.
const std = @import("std");
const glib = @import("glib2");
const p = @import("editor_protocol.zig");
const ui = @import("live_protocol.zig");
const nav = @import("../desktop/settings_navigation.zig");
const Owner = @import("../services/view_ownership.zig").Owner;
const speech_runtime = @import("../services/speech.zig");
const a = std.heap.c_allocator;
pub const Scope = struct {
    media: bool = false,
    network: ?Owner = null,
    bluetooth: ?Owner = null,
    kdeconnect: ?Owner = null,
    power: ?Owner = null,
    confirmation: ?u64 = null,
    power_confirmation: ?struct { serial: u64, reboot: bool, deadline: i64 } = null,
    bluetooth_service_confirmation: ?struct { serial: u64, deadline: i64 } = null,
};
pub const Pending = enum { none, audio, network, scan, bluetooth, kdeconnect, kdeconnect_firewall, discovery, brightness, charge, profile, power, media, lifecycle, layout, speech };
pub const Live = struct {
    preferences: ?*@import("../config/service.zig").Service = null,
    night_light: ?*@import("../services/night_light.zig").NightLight = null,
    plugins: ?*@import("../plugins/manager.zig").Manager = null,
    audio: *@import("../services/audio.zig").Audio,
    network: *@import("../services/network.zig").Network,
    bluetooth: *@import("../services/bluetooth.zig").Bluetooth,
    kdeconnect: ?*@import("../services/kdeconnect.zig").KdeConnect = null,
    power: *@import("../services/power.zig").Power,
    session: *@import("../services/session.zig").Session,
    lifecycle: *@import("../services/lifecycle.zig").Lifecycle,
    layout: ?*@import("../platform/wayland/layout.zig").Layout = null,
    layout_context: ?*anyopaque = null,
    layout_rows: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]const ui.Row = null,
    launcher_icon_retry: ?*const fn (*anyopaque, @import("../desktop/launcher_icon_policy.zig").Config) anyerror!void = null,
    layout_action: ?*const fn (*anyopaque, ui.Layout) anyerror!void = null,
    password: ?*@import("../services/password.zig").Service = null,
    speech: ?*speech_runtime.Service = null,
    speech_test_pending: bool = false,
    accessibility_context: ?*anyopaque = null,
    accessibility_session: ?*const fn (*anyopaque) ?*const @import("../aqueous/entities.zig").Session = null,
    accessibility_orca_available: ?*const fn (*anyopaque) ?bool = null,
    accessibility_orca_preferences: ?*const fn (*anyopaque) anyerror!void = null,
    pub fn release(self: *Live, scope: *Scope) void {
        const previous = scope.*;
        scope.* = .{};
        if (previous.media) self.session.media.view(false);
        if (previous.network) |owner| self.network.releaseView(owner);
        if (previous.bluetooth) |owner| self.bluetooth.releaseView(owner);
        if (previous.kdeconnect) |owner| if (self.kdeconnect) |service| service.releaseView(owner);
        if (previous.power) |owner| self.power.releaseView(owner);
        if (previous.confirmation != null and previous.confirmation == self.lifecycle.confirmation and self.lifecycle.pending != null) self.lifecycle.act("cancel", null) catch {};
    }
    pub fn enter(self: *Live, scope: *Scope, route: nav.Route) !void {
        var next: Scope = .{};
        switch (route) {
            .overview => {
                self.session.media.view(true);
                next.media = true;
            },
            .network => next.network = try self.network.acquireView(),
            .bluetooth => next.bluetooth = try self.bluetooth.acquireView(),
            .kdeconnect => next.kdeconnect = try (self.kdeconnect orelse return error.Unsupported).openView(),
            .power => next.power = try self.power.acquireView(),
            else => {},
        }
        self.release(scope);
        scope.* = next;
    }
    pub fn busy(self: *Live, pending: Pending) bool {
        return switch (pending) {
            .none => false,
            .layout => if (self.layout) |layout| layout.manager != null else false,
            .speech => if (self.speech) |service| service.busy() else false,
            .audio => self.audio.active != null or self.audio.queue.len > 0 or self.audio.feedback != null,
            .network => self.network.pending,
            .scan => self.network.scan_pending,
            .bluetooth => self.bluetooth.pending or self.bluetooth.unit.pending != null,
            .kdeconnect => if (self.kdeconnect) |service| service.pending else false,
            .kdeconnect_firewall => if (self.kdeconnect) |service| service.firewall_busy else false,
            .discovery => self.bluetooth.discovery_waiting,
            .brightness => self.power.brightnessBusy(),
            .charge => self.power.charge_pending or self.power.charge_wanted != null,
            .profile => self.power.profile_pending or self.power.profile_wanted != null,
            .power => self.power.action_pending,
            .lifecycle => self.lifecycle.action_busy,
            .media => blk: {
                for (&self.session.media.players) |*player| if (player.busy) break :blk true;
                break :blk false;
            },
        };
    }
    pub fn failure(self: *Live, pending: Pending) ?[]const u8 {
        return switch (pending) {
            .layout => if (self.layout) |layout| layout.err else "Unavailable",
            .audio => self.audio.err,
            .network, .scan => self.network.err,
            .bluetooth, .discovery => self.bluetooth.err orelse self.bluetooth.unit.err,
            .kdeconnect => if (self.kdeconnect) |service| service.err else "Unavailable",
            .kdeconnect_firewall => if (self.kdeconnect) |service| service.firewall_err else "Unavailable",
            .brightness, .charge, .profile, .power => self.power.err,
            .lifecycle => self.lifecycle.err,
            .media => self.session.media.err,
            .speech => self.speechFailureMessage(),
            .none => null,
        };
    }
    fn speechFailureMessage(self: *Live) ?[]const u8 {
        const service = self.speech orelse return null;
        const diagnostic = service.failure() orelse return null;
        return diagnostic.message;
    }
    pub fn failureError(self: *Live, pending: Pending) ?anyerror {
        if (pending == .speech) {
            const service = self.speech orelse return error.SpeechUnavailable;
            const diagnostic = service.failure();
            if (service.reloadRequired()) {
                if (diagnostic) |problem| {
                    if (problem.code == .reload_required) return error.SpeechReloadRequired;
                }
                return error.SpeechConfigConflict;
            }
            const problem = diagnostic orelse return null;
            return switch (problem.code) {
                .config_conflict => error.SpeechConfigConflict,
                .reload_required => error.SpeechReloadRequired,
                .unavailable => error.SpeechUnavailable,
                else => error.SpeechServiceFailed,
            };
        }
        return if (self.failure(pending) != null) error.ServiceFailed else null;
    }
    fn speechSnapshot(self: *Live, alloc: std.mem.Allocator) !ui.SpeechSnapshot {
        const service = self.speech orelse return .{
            .install_hint = speech_runtime.install_hint_text,
            .error_code = "SpeechUnavailable",
            .error_message = "Speech Dispatcher is unavailable.",
        };
        if (self.speech_test_pending and !service.busy()) self.speech_test_pending = false;
        var result: ui.SpeechSnapshot = .{
            .install_hint = speech_runtime.install_hint_text,
            .pending = service.busy(),
            .conflict = service.reloadRequired(),
            .reload_required = service.reloadRequired(),
        };
        if (service.snapshot()) |snapshot| {
            result.available = snapshot.available;
            result.install_hint = snapshot.install_hint;
            result.config_path = snapshot.source_path;
            result.source = switch (snapshot.source_kind) {
                .user => .user,
                .system_read_only => .system_read_only,
                .missing => .missing,
            };
            result.read_only = snapshot.isReadOnly();
            result.revision = try std.fmt.allocPrint(alloc, "{d}", .{snapshot.revision.source_len});
            result.digest = snapshot.digest[0..];
            for (std.enums.values(speech_runtime.Directive)) |directive| {
                if (snapshot.get(directive)) |value| result.values[directive.index()] = ui.SpeechValue.fromPolicy(value);
            }
        }
        if (service.queryResult(.modules)) |query| {
            if (query.success()) result.modules = try speech_runtime.policy.parseOptionLines(alloc, query.stdout);
        }
        if (service.queryResult(.languages)) |query| {
            if (query.success()) result.languages = try speech_runtime.policy.parseOptionLines(alloc, query.stdout);
        }
        if (service.failure()) |diagnostic| {
            if (service.reloadRequired() and diagnostic.code != .reload_required) {
                result.error_code = "SpeechConfigConflict";
            } else {
                result.error_code = speechFailureCode(diagnostic.code);
            }
            result.error_message = diagnostic.message;
            if (diagnostic.code == .config_conflict) result.conflict = true;
            if (diagnostic.code == .reload_required) result.reload_required = true;
        }
        if (result.conflict) result.reload_required = true;
        if (result.error_code == null and result.conflict) {
            result.error_code = "SpeechConfigConflict";
            result.error_message = "The speech configuration changed elsewhere. Reload to review the current file.";
        } else if (result.error_code == null and result.reload_required) {
            result.error_code = "SpeechReloadRequired";
            result.error_message = "Reload the speech configuration before making another change.";
        }
        if (self.speech_test_pending) {
            result.@"test".status = .pending;
        } else if (service.lastTest()) |test_result| {
            const succeeded = test_result.success();
            result.@"test".status = if (succeeded) .succeeded else .failed;
            if (!succeeded) {
                result.@"test".error_code = "SpeechTestFailed";
                result.@"test".message = "The speech test failed.";
                if (service.failure()) |diagnostic| switch (diagnostic.code) {
                    .command_failed, .command_timeout, .output_limit, .spawn_failed, .cancelled => {
                        result.@"test".error_code = speechFailureCode(diagnostic.code);
                        result.@"test".message = try speechFailureDetail(alloc, diagnostic.message, diagnostic.detail);
                    },
                    else => {},
                };
            }
        }
        return result;
    }
    fn accessibilitySession(self: *Live) ?*const @import("../aqueous/entities.zig").Session {
        const get = self.accessibility_session orelse return null;
        const context = self.accessibility_context orelse return null;
        return get(context);
    }
    pub fn accessibilityStatus(self: *Live) ui.ScreenReaderStatus {
        const session = self.accessibilitySession();
        var status = ui.screenReaderStatus(session);
        status.orca_available = null;
        if (session == null or session.?.locked) return status;
        const probe = self.accessibility_orca_available orelse return status;
        const context = self.accessibility_context orelse return status;
        status.orca_available = probe(context);
        return status;
    }
    pub fn perform(self: *Live, scope: *Scope, route: nav.Route, revision: u64, op: ui.Op, params: std.json.Value, alloc: std.mem.Allocator) !Pending {
        switch (op) {
            .@"launcher-icon.retry" => {
                if (route != .bar) return error.WrongPage;
                const v = try p.fields(ui.LauncherIconRetry, alloc, params);
                try v.selection.validate();
                try (self.launcher_icon_retry orelse return error.Unsupported)(self.layout_context.?, v.selection);
                return .none;
            },
            .@"night-light.action" => {
                if (route != .appearance and route != .overview) return error.WrongPage;
                const v = try p.fields(ui.NightLight, alloc, params);
                const service = self.night_light orelse return error.Unsupported;
                service.refresh();
                if (try p.number(v.generation) != service.generation) return error.Stale;
                try service.act(v.action);
                return .none;
            },
            .@"plugin.refresh" => {
                if (route != .plugins) return error.WrongPage;
                _ = try p.fields(ui.PluginRefresh, alloc, params);
                const plugins = self.plugins orelse return error.Unavailable;
                _ = plugins.requestRefresh();
                return .none;
            },
            .@"plugin.action" => {
                if (route != .plugins) return error.WrongPage;
                const v = try p.fields(ui.Plugin, alloc, params);
                const plugins = self.plugins orelse return error.Unavailable;
                switch (v.action) {
                    .retry => try plugins.retry(v.id),
                    .preview => {
                        for (plugins.slots.items) |slot| if (std.mem.eql(u8, slot.id(), v.id) and slot.status == .active) {
                            try slot.send(.{ .kind = .preview, .reduced_motion = plugins.reduced_motion });
                            return .none;
                        };
                        return error.Unavailable;
                    },
                }
                return .none;
            },
            .@"layout.set", .@"layout.get" => {
                if (route != .overview) return error.WrongPage;
                const v = try p.fields(ui.Layout, alloc, params);
                const action = self.layout_action orelse return error.Unsupported;
                try action(self.layout_context.?, v);
                return .layout;
            },
            .@"audio.set" => {
                if (route != .sound) return error.WrongPage;
                const v = try p.fields(ui.Audio, alloc, params);
                try self.audio.request(.{ .key = .{ .generation = try p.number(v.generation), .kind = v.kind, .index = v.device }, .volume = v.volume, .mute = v.mute, .default = v.make_default orelse false, .move = v.target });
                return .audio;
            },
            .@"brightness.set" => {
                if (route != .power or scope.power == null) return error.WrongPage;
                const v = try p.fields(ui.Brightness, alloc, params);
                if (try p.number(v.generation) != self.power.brightnessGeneration()) return error.Stale;
                if (v.target) |target| {
                    if (v.percent == null) {
                        try self.power.selectDisplay(target);
                        return .none;
                    }
                }
                try self.power.setDisplayBrightness(v.target, v.percent orelse return error.InvalidRequest);
                return .brightness;
            },
            .@"charge-limit.set" => {
                if (route != .power or scope.power == null) return error.WrongPage;
                const v = try p.fields(ui.ChargeLimit, alloc, params);
                if (try p.number(v.generation) != self.power.chargeGeneration()) return error.Stale;
                try self.power.setChargeLimit(v.enabled, v.percent orelse self.power.charge_end);
                return .charge;
            },
            .@"profile.set" => {
                if (route != .power or scope.power == null) return error.WrongPage;
                const v = try p.fields(ui.Profile, alloc, params);
                if (try p.number(v.generation) != self.power.profileGeneration()) return error.Stale;
                for (@import("../services/power.zig").Power.profile_names, 0..) |name, i| {
                    if (std.mem.eql(u8, name, v.profile)) {
                        try self.power.setProfile(@intCast(i));
                        return .profile;
                    }
                }
                return error.InvalidProfile;
            },
            .@"network.editor" => {
                if (route != .network or scope.network == null) return error.WrongPage;
                _ = try p.fields(ui.NetworkEditor, alloc, params);
                return .none;
            },
            .@"network.action" => {
                if (route != .network) return error.WrongPage;
                const owner = scope.network orelse return error.Unavailable;
                const v = try p.fields(ui.Network, alloc, params);
                const generation = try p.number(v.generation);
                if (generation != self.network.peer.epoch) return error.Stale;
                switch (v.action) {
                    .scan => {
                        try self.network.scan(owner, generation, v.path);
                        return .scan;
                    },
                    .connect => try self.network.connectAP(owner, generation, v.path),
                    .connect_saved => try self.network.connectSaved(owner, generation, v.path),
                    .disconnect => try self.network.disconnect(generation, v.path),
                    .enable, .disable => try self.network.setEnabled(v.action == .enable),
                    .cancel => self.network.cancelOwned(owner),
                }
                return .network;
            },
            .@"bluetooth.action" => {
                if (route != .bluetooth) return error.WrongPage;
                const owner = scope.bluetooth orelse return error.Unavailable;
                const v = try p.fields(ui.Bluetooth, alloc, params);
                const generation = try p.number(v.generation);
                if (generation != self.bluetooth.peer.epoch) return error.Stale;
                switch (v.action) {
                    .discover => {
                        try self.bluetooth.discover(owner, generation, v.path);
                        return .discovery;
                    },
                    .stop_discovery => self.bluetooth.stopDiscoveryOwned(owner),
                    .cancel => self.bluetooth.cancelOwned(owner),
                    else => try self.bluetooth.request(owner, generation, v.path, std.meta.stringToEnum(@import("../services/bluetooth.zig").Action, @tagName(v.action)).?),
                }
                return .bluetooth;
            },
            .@"bluetooth.service" => {
                if (route != .bluetooth) return error.WrongPage;
                const owner = scope.bluetooth orelse return error.Unavailable;
                const v = try p.fields(ui.BluetoothService, alloc, params);
                const generation = try p.number(v.generation);
                if (generation != self.bluetooth.unit.peer.epoch) return error.Stale;
                // Stopping the service disconnects every device; confirm first.
                if (v.action == .service_off) {
                    if (v.confirmation) |serial| {
                        const confirmation = scope.bluetooth_service_confirmation orelse return error.StaleConfirmation;
                        if (confirmation.serial != try p.number(serial) or confirmation.deadline < glib.getMonotonicTime()) return error.StaleConfirmation;
                        scope.bluetooth_service_confirmation = null;
                        if (v.cancel) return .none;
                    } else {
                        if (v.cancel) return error.StaleConfirmation;
                        scope.bluetooth_service_confirmation = .{ .serial = revision, .deadline = glib.getMonotonicTime() + 20000000 };
                        return .none;
                    }
                }
                try self.bluetooth.unit.request(owner, generation, std.meta.stringToEnum(@import("../services/bluetooth_unit.zig").Action, @tagName(v.action)).?);
                return .bluetooth;
            },
            .@"prompt.answer" => {
                const v = try p.fields(ui.Answer, alloc, params);
                if (v.text) |text| if (text.len > 1024 or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidSecret;
                if (v.service == .network) {
                    if (route != .network) return error.WrongPage;
                    const owner = scope.network orelse return error.Unavailable;
                    if (!self.network.ownsPrompt(owner) or try p.number(v.prompt) != self.network.prompt_serial) return error.StalePrompt;
                    if (v.accept) try self.network.answer(owner, try p.number(v.prompt), v.text orelse "") else self.network.cancelOwned(owner);
                } else {
                    if (route != .bluetooth) return error.WrongPage;
                    const owner = scope.bluetooth orelse return error.Unavailable;
                    if (!self.bluetooth.ownsPrompt(owner) or try p.number(v.prompt) != self.bluetooth.prompt_serial) return error.StalePrompt;
                    if (!v.accept and self.bluetooth.prompt_kind == .display) self.bluetooth.cancelOwned(owner) else try self.bluetooth.answer(owner, try p.number(v.prompt), v.accept, v.text orelse "");
                }
                return .none; // Answer delivery, not connection/pairing completion.
            },
            .@"kdeconnect.action" => {
                if (route != .kdeconnect) return error.WrongPage;
                const v = try p.fields(ui.KdeConnectAction, alloc, params);
                const service = self.kdeconnect orelse return error.Unsupported;
                const owner = scope.kdeconnect orelse return error.Unavailable;
                const action = std.meta.stringToEnum(@import("../services/kdeconnect.zig").Action, @tagName(v.action)) orelse return error.InvalidRequest;
                try service.action(owner, v.generation, v.device_id, action, v.serial);
                return .kdeconnect;
            },
            .@"kdeconnect.setting" => {
                if (route != .kdeconnect) return error.WrongPage;
                const v = try p.fields(ui.KdeConnectSetting, alloc, params);
                const service = self.kdeconnect orelse return error.Unsupported;
                const owner = scope.kdeconnect orelse return error.Unavailable;
                var patch: @import("../services/kdeconnect.zig").SettingPatch = .{};
                patch.device_name = v.device_name;
                patch.custom_addresses = v.custom_addresses;
                patch.download_directory = v.download_directory;
                patch.clipboard_send = v.clipboard_send;
                patch.clipboard_receive = v.clipboard_receive;
                patch.indicator_mode = v.indicator_mode;
                patch.notification_filters = v.notification_filters;
                patch.command_allowlist = v.command_allowlist;
                try service.setSetting(owner, v.revision, patch);
                if (v.plugin_enabled) |enabled| {
                    const id = v.device_id orelse return error.InvalidDevice;
                    const plugin_name = v.plugin orelse return error.InvalidPlugin;
                    const plugin = std.meta.stringToEnum(@import("../kdeconnect/plugins/registry.zig").Plugin, plugin_name) orelse return error.InvalidPlugin;
                    try service.setPlugin(owner, service.generation, id, plugin, enabled);
                }
                return .kdeconnect;
            },
            .@"kdeconnect.firewall" => {
                if (route != .kdeconnect) return error.WrongPage;
                const v = try p.fields(ui.KdeConnectFirewall, alloc, params);
                const service = self.kdeconnect orelse return error.Unsupported;
                const owner = scope.kdeconnect orelse return error.Unavailable;
                try service.openFirewall(owner, v.generation);
                return .kdeconnect_firewall;
            },
            .@"notifications.action" => {
                if (route != .notifications) return error.WrongPage;
                const v = try p.fields(ui.Notifications, alloc, params);
                const n = &self.session.notifications;
                if (!n.available) return error.Unavailable;
                switch (v.action) {
                    .dnd_on, .dnd_off => n.setDnd(v.action == .dnd_on),
                    .clear_history => {
                        n.model.clearHistory();
                        n.update();
                    },
                    .dismiss, .invoke => {
                        const record = n.model.find(v.notification orelse return error.InvalidRequest) orelse return error.StaleNotification;
                        if (record.serial != try p.number(v.serial orelse return error.InvalidRequest) or !record.active) return error.StaleNotification;
                        if (v.action == .invoke) try n.invoke(record.id, v.key orelse return error.InvalidRequest) else if (!n.close(record.id, 2)) return error.StaleNotification;
                    },
                }
                return .none;
            },
            .@"lifecycle.action" => {
                if (route != .overview and route != .power) return error.WrongPage;
                const v = try p.fields(ui.Lifecycle, alloc, params);
                if (v.action == .confirm or v.action == .cancel) {
                    if (scope.confirmation == null or self.lifecycle.confirmation != scope.confirmation.? or try p.number(v.confirmation orelse return error.InvalidRequest) != scope.confirmation.?) return error.StaleConfirmation;
                } else if (self.lifecycle.pending != null and (v.action == .logout or v.action == .@"suspend" or v.action == .hibernate)) return error.Busy;
                try self.lifecycle.act(@tagName(v.action), if (v.confirmation) |serial| try p.number(serial) else null);
                if (v.action == .logout or v.action == .@"suspend" or v.action == .hibernate) scope.confirmation = self.lifecycle.confirmation;
                return .lifecycle;
            },
            .@"power.action" => {
                if (route != .overview and route != .power) return error.WrongPage;
                const v = try p.fields(ui.Power, alloc, params);
                if (v.confirmation) |serial| {
                    const confirmation = scope.power_confirmation orelse return error.StaleConfirmation;
                    if (confirmation.serial != try p.number(serial) or confirmation.reboot != v.reboot or confirmation.deadline < glib.getMonotonicTime()) return error.StaleConfirmation;
                    scope.power_confirmation = null;
                    if (v.cancel) return .none;
                    try self.power.powerAction(v.reboot);
                    return .power;
                }
                if (v.cancel) return error.StaleConfirmation;
                scope.power_confirmation = .{ .serial = revision, .reboot = v.reboot, .deadline = glib.getMonotonicTime() + 20000000 };
                return .none;
            },
            .@"media.action" => {
                if (route != .overview and route != .sound) return error.WrongPage;
                const v = try p.fields(ui.Media, alloc, params);
                try self.session.media.act(try p.number(v.generation), std.meta.stringToEnum(@import("../services/mpris.zig").Action, @tagName(v.action)).?, v.position orelse 0);
                return .media;
            },
            .@"accessibility.action" => {
                if (route != .accessibility) return error.WrongPage;
                const v = try p.fields(ui.AccessibilityAction, alloc, params);
                if (v.action != .orca_preferences) return error.InvalidRequest;
                const session = self.accessibilitySession() orelse return error.OrcaSessionUnavailable;
                if (session.locked) return error.Locked;
                const probe = self.accessibility_orca_available orelse return error.OrcaAvailabilityUnknown;
                const context = self.accessibility_context orelse return error.OrcaAvailabilityUnknown;
                const available = probe(context) orelse return error.OrcaAvailabilityUnknown;
                if (!available) return error.OrcaUnavailable;
                const launch = self.accessibility_orca_preferences orelse return error.OrcaUnavailable;
                try launch(context);
                return .none;
            },
            .@"speech.action" => {
                if (route != .accessibility) return error.WrongPage;
                const v = try p.fields(ui.SpeechAction, alloc, params);
                const service = self.speech orelse return error.SpeechUnavailable;
                switch (v.action) {
                    .set => {
                        const expected = try speechRevision(v);
                        var updates: [speech_runtime.policy.directive_count]speech_runtime.Update = undefined;
                        const converted = try speechUpdates(v.updates, &updates);
                        service.setExpected(expected, converted) catch |err| return speechError(err);
                        return .speech;
                    },
                    .@"test" => {
                        if (v.updates.len != 0) return error.InvalidRequest;
                        if (service.reloadRequired()) return error.SpeechReloadRequired;
                        const expected = try speechRevision(v);
                        const current = service.snapshot() orelse return error.SpeechUnavailable;
                        if (!current.revision.eql(expected)) {
                            // setExpected rejects before enqueueing when the
                            // revision differs; an empty update set therefore
                            // latches the conflict without writing a file.
                            service.setExpected(expected, &.{}) catch |err| return speechError(err);
                            return error.SpeechConfigConflict;
                        }
                        if (!current.available or !current.spd_say_found) return error.SpeechUnavailable;
                        self.speech_test_pending = true;
                        service.testSpeech() catch |err| {
                            self.speech_test_pending = false;
                            return speechError(err);
                        };
                        return .speech;
                    },
                    .reload => {
                        if (v.updates.len != 0) return error.InvalidRequest;
                        _ = try p.number(v.revision);
                        if (v.digest.len != 0) _ = try p.hash(v.digest);
                        service.reload() catch |err| return speechError(err);
                        return .speech;
                    },
                    .query_options => {
                        if (v.updates.len != 0) return error.InvalidRequest;
                        if (service.reloadRequired()) return error.SpeechReloadRequired;
                        const current = service.snapshot() orelse return error.SpeechUnavailable;
                        if (!current.available or !current.spd_say_found) return error.SpeechUnavailable;
                        service.queryModules() catch |err| return speechError(err);
                        service.queryLanguages() catch |err| return speechError(err);
                        return .speech;
                    },
                }
            },
            else => return error.Unsupported,
        }
    }
    pub fn page(self: *Live, alloc: std.mem.Allocator, scope: *Scope, route: nav.Route, _: u64, offset: usize) !ui.Page {
        if (route == .accessibility) {
            const status = self.accessibilityStatus();
            return .{
                .accessibility = status,
                .speech = try self.speechSnapshot(alloc),
                .summary = status.label,
                .pending = self.busy(.speech),
                .rows = &.{},
                .offset = p.num(0),
            };
        }
        // Settings drives scheduler profiles through its own service.
        if (route == .system) return .{ .summary = "Scheduler profiles", .rows = &.{}, .offset = p.num(0) };
        if (route == .bar) {
            var widgets: std.ArrayList(@import("bar_model.zig").Plugin) = .empty;
            if (self.plugins) |plugins| for (plugins.slots.items) |slot| {
                if (widgets.items.len == @import("../plugins/model.zig").Limits.packages) break;
                const manifest = slot.entry.package.manifest;
                try widgets.append(alloc, .{ .id = manifest.id, .name = manifest.name, .digest = &slot.entry.package.digest, .available = slot.discovery_error == null, .status = @tagName(slot.status) });
            };
            return .{ .summary = "Default bar layout", .rows = &.{}, .offset = p.num(0), .bar_widgets = widgets.items };
        }
        if (route == .plugins) {
            const plugins = self.plugins orelse return .{ .summary = "Plugin service unavailable", .rows = &.{}, .offset = p.num(0) };
            var infos: std.ArrayList(ui.PluginInfo) = .empty;
            for (plugins.slots.items) |slot| {
                const manifest = slot.entry.package.manifest;
                try infos.append(alloc, .{ .available = slot.discovery_error == null, .sources = try plugins.sources(alloc, slot.id()), .source = if (slot.entry.root == 0) "user" else "system", .path = slot.entry.path, .shadowed = slot.shadowed, .id = manifest.id, .name = manifest.name, .version = manifest.version, .digest = &slot.entry.package.digest, .capabilities = manifest.capabilities, .settings = manifest.settings, .artwork = try plugins.artworkChoices(alloc, slot), .status = @tagName(slot.status), .input_activity = @tagName(slot.activityState().availability), .display_info = @tagName(slot.displayHostState().availability), .process_control = slot.process_granted, .error_code = slot.error_code });
            }
            const saved = try std.json.parseFromSliceLeaky(@import("../plugins/model.zig").Preferences, alloc, plugins.prefs orelse "{}", .{});
            for (saved.entries) |cfg| {
                var found = false;
                for (plugins.slots.items) |slot| if (std.mem.eql(u8, slot.id(), cfg.id)) {
                    found = true;
                    break;
                };
                if (!found) try infos.append(alloc, .{ .installed = false, .id = cfg.id, .name = cfg.id, .version = "missing", .digest = "", .capabilities = cfg.grants, .settings = &.{}, .status = "missing", .error_code = "PluginPackageMissing" });
            }
            std.mem.sort(ui.PluginInfo, infos.items, {}, struct {
                fn less(_: void, left: ui.PluginInfo, right: ui.PluginInfo) bool {
                    return std.mem.lessThan(u8, left.id, right.id);
                }
            }.less);
            const start = @min(offset, infos.items.len);
            const end = @min(start + 4, infos.items.len);
            const summary = if (plugins.discovery_error) |err| err else if (plugins.registry == null) "Discovering local plugins…" else try std.fmt.allocPrint(alloc, "{d} installed packages · {d} rejected · {s}{s}{s} · {s}", .{ plugins.slots.items.len, plugins.registry.?.rejected, if (plugins.registry.?.issues.items.len > 0) plugins.registry.?.issues.items[0].path else "", if (plugins.registry.?.issues.items.len > 0) ": " else "", if (plugins.registry.?.issues.items.len > 0) plugins.registry.?.issues.items[0].code else "", plugins.activityReason() });
            return .{ .discovery_issue = if (plugins.discovery_error != null or (plugins.registry != null and plugins.registry.?.rejected != 0)) summary else null, .refresh_available = true, .pending = plugins.scanning or plugins.refresh_source != 0, .requested = p.num(plugins.requested), .completed = p.num(plugins.completed), .discovery_revision = p.num(plugins.revision), .monitoring = if (plugins.discovery.degraded) "polling (30 seconds)" else "watching", .summary = summary, .rows = &.{}, .plugins = infos.items[start..end], .offset = p.num(start), .next_offset = if (end < infos.items.len) p.num(end) else null };
        }
        var rows: std.ArrayList(ui.Row) = .empty;
        var summary: []const u8 = "";
        var pending = false;
        var truncated = false;
        var prompt: ?ui.Prompt = null;
        var sound_snapshot: ?ui.Sound = null;
        var power_snapshot: ?@import("../services/power_presentation.zig").Snapshot = null;
        switch (route) {
            .network => {
                const n = self.network;
                summary = n.err orelse n.peer.err orelse if (n.peer.owner.len == 0) "NetworkManager unavailable" else if (!n.hardware_enabled) "Wi-Fi blocked by hardware" else if (!n.enabled) "Wi-Fi off" else if (n.pending) "Connecting…" else if (n.connectivity == 4) "Online" else "Network connections";
                pending = n.pending or n.scan_pending;
                truncated = n.truncated;
                try rows.append(alloc, .{ .id = "network", .title = "Wi-Fi", .controls = try alloc.dupe(ui.Control, &.{
                    try ui.button(alloc, "radio", if (n.enabled) "Turn off" else "Turn on", .@"network.action", .{ .generation = p.num(n.peer.epoch), .path = "", .action = if (n.enabled) "disable" else "enable" }, n.peer.owner.len != 0 and n.hardware_enabled and !n.pending),
                    try ui.button(alloc, "editor", "Network editor…", .@"network.editor", .{ .view = "", .operation = "" }, true),
                    try ui.button(alloc, "cancel", "Cancel request", .@"network.action", .{ .generation = p.num(n.peer.epoch), .path = "", .action = "cancel" }, n.operation_owner == scope.network and n.pending),
                }) });
                for (n.devices[0..n.device_count]) |*device| try rows.append(alloc, .{ .id = device.path.slice(), .title = device.name.slice(), .detail = try std.fmt.allocPrint(alloc, "Adapter · state {d}", .{device.state}), .controls = try alloc.dupe(ui.Control, &.{
                    try ui.button(alloc, "scan", "Scan", .@"network.action", .{ .generation = p.num(n.peer.epoch), .path = device.path.slice(), .action = "scan" }, device.kind == 2 and n.enabled and n.hardware_enabled and !n.scan_pending),
                    try ui.button(alloc, "disconnect", "Disconnect", .@"network.action", .{ .generation = p.num(n.peer.epoch), .path = device.path.slice(), .action = "disconnect" }, device.active.len > 1),
                }) });
                for (n.aps[0..n.ap_count]) |*ap| try rows.append(alloc, .{ .id = ap.path.slice(), .title = ap.label.slice(), .detail = try std.fmt.allocPrint(alloc, "{d}% · {s}", .{ ap.strength, @tagName(ap.security) }), .controls = try alloc.dupe(ui.Control, &.{try ui.button(alloc, "connect", if (ap.security == .advanced) "Configure…" else "Connect", if (ap.security == .advanced) .@"network.editor" else .@"network.action", if (ap.security == .advanced) try json(alloc, .{ .view = "", .operation = "" }) else try json(alloc, .{ .generation = p.num(n.peer.epoch), .path = ap.path.slice(), .action = "connect" }), !n.pending and (ap.security == .advanced or (if (n.findDevice(ap.device.slice())) |device| n.canConnectDevice(device) else false)))}) });
                for (n.saved[0..n.saved_count]) |*saved| try rows.append(alloc, .{ .id = saved.path.slice(), .title = saved.label.slice(), .detail = "Saved connection", .controls = try alloc.dupe(ui.Control, &.{try ui.button(alloc, "connect", if (saved.security == .advanced) "Configure…" else "Connect saved", if (saved.security == .advanced) .@"network.editor" else .@"network.action", if (saved.security == .advanced) try json(alloc, .{ .view = "", .operation = "" }) else try json(alloc, .{ .generation = p.num(n.peer.epoch), .path = saved.path.slice(), .action = "connect_saved" }), saved.loaded and !n.pending and (saved.security == .advanced or (if (n.findDevice(saved.device.slice())) |device| n.canConnectDevice(device) else false)))}) });
                if (scope.network) |owner| if (n.ownsPrompt(owner) and n.prompt != null) {
                    prompt = .{ .service = .network, .serial = p.num(n.prompt_serial), .kind = "password", .title = n.title.slice(), .secret = true };
                };
            },
            .bluetooth => {
                const b = self.bluetooth;
                const unit = &b.unit;
                summary = b.err orelse b.peer.err orelse if (b.peer.owner.len == 0) (if (unit.isStarting()) "Starting Bluetooth service…" else if (unit.isActive()) "Bluetooth service running" else if (unit.canStart()) "Bluetooth service is off" else "Bluetooth service unavailable") else "Bluetooth devices";
                pending = b.pending or b.discovery_waiting or unit.pending != null;
                truncated = b.truncated;
                const searching = scope.bluetooth != null and b.discovery_owner == scope.bluetooth;
                // Kept for protocol clients; the device row offers Cancel instead.
                try rows.append(alloc, .{ .id = "bluetooth", .title = "Bluetooth requests", .hidden = true, .controls = try alloc.dupe(ui.Control, &.{
                    try ui.button(alloc, "stop", "Stop searching", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = "", .action = "stop_discovery" }, searching),
                    try ui.button(alloc, "cancel", "Cancel", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = "", .action = "cancel" }, scope.bluetooth != null and b.operation_owner == scope.bluetooth and b.pending),
                }) });
                // The systemd unit row recovers a stopped service and exposes boot state.
                const confirm = if (scope.bluetooth_service_confirmation) |c| if (c.deadline > glib.getMonotonicTime()) @as(?p.Number, p.num(c.serial)) else null else null;
                const running = unit.isActive();
                var service_controls: std.ArrayList(ui.Control) = .empty;
                try service_controls.append(alloc, try ui.button(alloc, "service", if (running) (if (confirm != null) "Confirm stop" else "Stop service…") else "Start service", .@"bluetooth.service", .{ .generation = p.num(unit.peer.epoch), .action = if (running) "service_off" else "service_on", .confirmation = confirm }, if (running) unit.managerPresent() and unit.pending == null else unit.canStart()));
                if (confirm) |serial| try service_controls.append(alloc, try ui.button(alloc, "service-cancel", "Cancel service stop", .@"bluetooth.service", .{ .generation = p.num(unit.peer.epoch), .action = "service_off", .confirmation = serial, .cancel = true }, true));
                var boot = try ui.button(alloc, "boot", "Start at boot", .@"bluetooth.service", .{ .generation = p.num(unit.peer.epoch), .action = if (unit.bootEnabled()) "boot_off" else "boot_on" }, unit.canBoot());
                boot.kind = .toggle;
                boot.value = if (unit.bootEnabled()) 1 else 0;
                try service_controls.append(alloc, boot);
                const service_detail = unit.err orelse blk: {
                    if (!unit.managerPresent()) break :blk "Service manager unavailable";
                    if (!unit.resolved) break :blk "Reading service state…";
                    if (!unit.found) break :blk "bluetooth.service was not found";
                    const boot_text = if (unit.bootEnabled()) "enabled at boot" else if (std.mem.eql(u8, unit.file_state.slice(), "masked")) "masked" else if (std.mem.eql(u8, unit.file_state.slice(), "static")) "static unit" else "disabled at boot";
                    break :blk try std.fmt.allocPrint(alloc, "{s} · {s}", .{ if (running) "Running" else if (unit.isStarting()) "Starting" else if (std.mem.eql(u8, unit.active_state.slice(), "failed")) "Failed" else "Stopped", boot_text });
                };
                try rows.append(alloc, .{ .id = "bluetooth-service", .icon = "pearl-bluetooth-active-symbolic", .title = "Bluetooth service", .detail = service_detail, .controls = service_controls.items });
                for (b.adapters[0..b.adapter_count]) |*adapter| {
                    var power = try ui.button(alloc, "power", if (adapter.powered) "Turn off" else "Turn on", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = adapter.path.slice(), .action = if (adapter.powered) "power_off" else "power_on" }, !b.pending);
                    power.kind = .toggle;
                    power.value = if (b.poweredView(adapter)) 1 else 0;
                    const here = searching and std.mem.eql(u8, b.discovery_path.slice(), adapter.path.slice());
                    var stop = try ui.button(alloc, "stop", "Stop searching", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = "", .action = "stop_discovery" }, here);
                    stop.hidden = !here;
                    var discover = try ui.button(alloc, "discover", "Search for devices", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = adapter.path.slice(), .action = "discover" }, adapter.powered and b.discovery_path.len == 0);
                    discover.hidden = searching or !adapter.powered;
                    try rows.append(alloc, .{ .id = adapter.path.slice(), .icon = "pearl-bluetooth-active-symbolic", .title = if (b.adapter_count > 1) adapter.label.slice() else "Bluetooth", .detail = try std.fmt.allocPrint(alloc, "{s} · {s}", .{ if (!adapter.powered) "Off" else if (adapter.discovering) "On, searching for devices…" else "On", adapter.label.slice() }), .controls = try alloc.dupe(ui.Control, &.{ discover, stop, power }) });
                }
                for ([_]bool{ true, false }) |paired| for (b.devices[0..b.device_count]) |*device| {
                    if (device.paired != paired) continue;
                    const powered = if (b.findAdapter(device.adapter.slice())) |adapter| adapter.powered else false;
                    const state: []const u8 = if (device.connected) "Connected" else if (device.paired) "Not connected" else "Ready to pair";
                    const detail = if (device.battery) |level| try std.fmt.allocPrint(alloc, "{s} · {d}% battery", .{ state, level }) else state;
                    var trust = try ui.button(alloc, "trust", "More", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = device.path.slice(), .action = if (device.trusted) "untrust" else "trust" }, powered and device.paired and !device.blocked and !b.pending);
                    trust.kind = .menu;
                    trust.choices = try alloc.dupe(ui.Choice, &.{.{ .label = if (device.trusted) "Stop trusting" else "Trust this device", .value = trust.params }});
                    trust.hidden = !device.paired;
                    try rows.append(alloc, .{ .id = device.path.slice(), .icon = @import("../services/bluetooth.zig").iconName(device.icon.slice()), .section = if (paired) "My devices" else "Other devices", .title = device.label.slice(), .detail = detail, .controls = try alloc.dupe(ui.Control, &.{
                        if (b.pending and scope.bluetooth != null and b.operation_owner == scope.bluetooth and std.mem.eql(u8, b.target.slice(), device.path.slice()))
                            try ui.button(alloc, "cancel", "Cancel", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = "", .action = "cancel" }, !b.cancelling)
                        else
                            try ui.button(alloc, "connect", if (device.connected) "Disconnect" else if (device.paired) "Connect" else "Pair", .@"bluetooth.action", .{ .generation = p.num(b.peer.epoch), .path = device.path.slice(), .action = if (device.connected) "disconnect" else if (device.paired) "connect" else "pair" }, powered and !device.blocked and !b.pending),
                        trust,
                    }) });
                };
                if (scope.bluetooth) |owner| if (b.ownsPrompt(owner) and b.prompt_kind != .none) {
                    prompt = .{ .service = .bluetooth, .serial = p.num(b.prompt_serial), .kind = @tagName(b.prompt_kind), .title = b.title.slice(), .challenge = b.prompt_text.slice(), .secret = b.prompt_kind == .pin or b.prompt_kind == .passkey, .editable = b.prompt_kind != .display };
                };
            },
            .sound => {
                const sound = self.audio;
                summary = sound.err orelse if (sound.ready) "Sound devices and application streams" else "Audio service unavailable";
                pending = self.busy(.audio);
                truncated = sound.truncated;
                const hide = if (self.preferences) |svc| svc.prefs() else @import("../config/preferences.zig").Preferences{};
                const revision = try std.fmt.allocPrint(alloc, "{d}", .{if (self.preferences) |svc| svc.revision else 0});
                const saving = if (self.preferences) |svc| svc.job != null or svc.pending_reload else false;
                var device_list: std.ArrayList(ui.SoundDevice) = .empty;
                for (sound.devices[0..sound.count]) |*device| {
                    const current = if (device.key.kind == .sink or device.key.kind == .source) sound.default(device.key.kind) else null;
                    const is_default = if (current) |d| d.key.index == device.key.index else false;
                    // Hidden devices leave the enabled list, except the current default,
                    // which stays visible so the page never claims "no default".
                    if (hide.soundHidden(device.name.slice()) and !is_default) continue;
                    try device_list.append(alloc, .{ .kind = device.key.kind, .index = device.key.index, .name = device.name.slice(), .label = device.label.slice(), .volume = device.volume, .muted = device.mute, .writable = device.writable, .is_default = is_default, .target = device.target, .monitor = device.key.kind == .source and std.mem.endsWith(u8, device.name.slice(), ".monitor") });
                }
                const devices = device_list.items;
                var hidden_list: std.ArrayList(ui.SoundHidden) = .empty;
                for (hide.sound_hidden_devices) |name| {
                    var label: []const u8 = name;
                    var kind: ?@import("../services/policy.zig").Kind = null;
                    var present = false;
                    var is_default = false;
                    for (sound.devices[0..sound.count]) |*device| {
                        if (!std.mem.eql(u8, device.name.slice(), name)) continue;
                        present = true;
                        label = device.label.slice();
                        kind = device.key.kind;
                        const current = if (device.key.kind == .sink or device.key.kind == .source) sound.default(device.key.kind) else null;
                        is_default = current != null and current.?.key.index == device.key.index;
                        break;
                    }
                    if (present and is_default) continue;
                    try hidden_list.append(alloc, .{ .name = name, .label = label, .kind = kind, .present = present });
                }
                sound_snapshot = .{ .generation = try std.fmt.allocPrint(alloc, "{d}", .{sound.generation}), .ready = sound.ready, .pending = pending, .truncated = truncated, .error_message = sound.err orelse "", .devices = devices, .revision = revision, .saving = saving, .hidden = hidden_list.items };
                for (devices) |device| {
                    var controls: std.ArrayList(ui.Control) = .empty;
                    var volume = try ui.button(alloc, "volume", "Volume", .@"audio.set", .{ .generation = p.num(sound.generation), .kind = device.kind, .device = device.index }, device.writable and sound.ready);
                    volume.kind = .number;
                    volume.field = "volume";
                    volume.value = @floatFromInt(device.volume);
                    volume.max = 100;
                    try controls.append(alloc, volume);
                    try controls.append(alloc, try ui.button(alloc, "mute", if (device.muted) "Unmute" else "Mute", .@"audio.set", .{ .generation = p.num(sound.generation), .kind = device.kind, .device = device.index, .mute = !device.muted }, device.writable and sound.ready));
                    if (device.kind == .sink or device.kind == .source) {
                        try controls.append(alloc, try ui.button(alloc, "default", "Use by default", .@"audio.set", .{ .generation = p.num(sound.generation), .kind = device.kind, .device = device.index, .make_default = true }, !device.is_default));
                        if (!device.is_default) try controls.append(alloc, try ui.button(alloc, "hide", "Hide", .@"sound.hide", .{ .revision = revision, .name = device.name, .hidden = true }, sound.ready and !saving));
                    } else {
                        var choices: std.ArrayList(ui.Choice) = .empty;
                        for (devices) |target| if ((device.kind == .playback and target.kind == .sink) or (device.kind == .recording and target.kind == .source)) try choices.append(alloc, .{ .label = try shortLabel(alloc, target.label, target.index), .value = try std.fmt.allocPrint(alloc, "{d}", .{target.index}) });
                        var target = try ui.button(alloc, "target", "Device", .@"audio.set", .{ .generation = p.num(sound.generation), .kind = device.kind, .device = device.index }, choices.items.len > 0);
                        target.kind = .choice;
                        target.field = "target";
                        target.choices = choices.items;
                        target.value = @floatFromInt(device.target);
                        try controls.append(alloc, target);
                    }
                    try rows.append(alloc, .{ .id = try std.fmt.allocPrint(alloc, "{s}:{d}", .{ @tagName(device.kind), device.index }), .title = device.label, .detail = switch (device.kind) {
                        .sink => "Audio output",
                        .source => "Audio input",
                        .playback => "Application playback",
                        .recording => "Application recording",
                    }, .controls = controls.items });
                }
                for (hidden_list.items) |hidden| {
                    var controls: std.ArrayList(ui.Control) = .empty;
                    try controls.append(alloc, try ui.button(alloc, "show", "Show", .@"sound.hide", .{ .revision = revision, .name = hidden.name, .hidden = false }, !saving));
                    try rows.append(alloc, .{ .id = try std.fmt.allocPrint(alloc, "hidden:{s}", .{hidden.name}), .title = hidden.label, .detail = if (!hidden.present) "Not connected" else if (hidden.kind == .source) "Audio input" else "Audio output", .controls = controls.items, .section = "Hidden devices" });
                }
            },
            .power => {
                const power = self.power;
                summary = power.err orelse "";
                power_snapshot = .{
                    .available = power.battery_available,
                    .battery_present = power.battery_present,
                    .percentage = if (power.battery_present and power.percentage_valid) power.percentage else null,
                    .state = power.battery_state,
                    .estimate = if (power.battery_state == 1) power.time_to_full else if (power.battery_state == 2) power.time_to_empty else 0,
                    .health = if (power.battery_present) power.health else null,
                    .history = if (power.battery_present) try alloc.dupe(@import("../services/power_presentation.zig").Point, power.history.points[0..power.history.len]) else &.{},
                    .on_battery = power.on_battery,
                    .charge_limit_supported = power.battery_present and power.charge_supported and power.charge_end_supported,
                    .charge_limit_enabled = power.charge_enabled,
                    .charge_limit = power.charge_end,
                    .charge_limit_pending = self.busy(.charge),
                    .charge_limit_generation = try std.fmt.allocPrint(alloc, "{d}", .{power.chargeGeneration()}),
                    .profile = power.profile.slice(),
                    .profiles = power.profiles,
                    .profile_generation = try std.fmt.allocPrint(alloc, "{d}", .{power.profileGeneration()}),
                    .profile_pending = self.busy(.profile),
                    .degraded = power.degraded.slice(),
                    .displays = try power.displaySnapshot(alloc),
                    .selected_display = try alloc.dupe(u8, power.selected_display.slice()),
                    .brightness = power.backlight.percent(),
                    .brightness_available = power.brightnessAvailable(),
                    .brightness_pending = self.busy(.brightness),
                    .brightness_generation = try std.fmt.allocPrint(alloc, "{d}", .{power.brightnessGeneration()}),
                    .display_power_available = self.lifecycle.idle.screenAvailable(),
                    .idle_available = self.lifecycle.idle.notifier != null and self.lifecycle.idle.seat != null,
                    .config = if (self.preferences) |prefs| prefs.prefs().idle else self.lifecycle.config,
                    .revision = try std.fmt.allocPrint(alloc, "{d}", .{if (self.preferences) |prefs| prefs.revision else 0}),
                    .saving = if (self.preferences) |prefs| prefs.job != null or prefs.pending_reload else false,
                    .error_message = power.err orelse "",
                };
                pending = self.busy(.brightness) or self.busy(.charge) or self.busy(.profile) or self.busy(.power);
                if (power.battery_present) {
                    var battery_controls: std.ArrayList(ui.Control) = .empty;
                    if (power.charge_supported and power.charge_end_supported) {
                        var limit = try ui.button(alloc, "charge-limit", "Enable battery charge limit", .@"charge-limit.set", .{ .generation = p.num(power.chargeGeneration()), .enabled = !power.charge_enabled }, !self.busy(.charge));
                        limit.kind = .toggle;
                        limit.field = "enabled";
                        limit.value = @floatFromInt(@intFromBool(power.charge_enabled));
                        try battery_controls.append(alloc, limit);
                        var cap = try ui.button(alloc, "charge-limit-value", "Battery charge limit", .@"charge-limit.set", .{ .generation = p.num(power.chargeGeneration()), .enabled = true }, power.charge_enabled and !self.busy(.charge));
                        cap.kind = .number;
                        cap.field = "percent";
                        cap.min = 50;
                        cap.value = @floatFromInt(power.charge_end);
                        try battery_controls.append(alloc, cap);
                    }
                    try rows.append(alloc, .{ .id = "battery", .title = if (power.on_battery) "On battery" else "AC power", .detail = if (power.percentage_valid) try std.fmt.allocPrint(alloc, "{d:.0}%", .{power.percentage}) else "Charge unavailable", .controls = battery_controls.items });
                }
                var controls: std.ArrayList(ui.Control) = .empty;
                var brightness = try ui.button(alloc, "brightness", "Brightness", .@"brightness.set", .{ .generation = p.num(power.brightnessGeneration()) }, power.brightnessAvailable());
                brightness.kind = .number;
                brightness.field = "percent";
                brightness.value = @floatFromInt(power.backlight.percent());
                try controls.append(alloc, brightness);
                for (@import("../services/power.zig").Power.profile_names, 0..) |name, i| try controls.append(alloc, try ui.button(alloc, name, switch (i) {
                    0 => "Power saver",
                    1 => "Balanced",
                    else => "Performance",
                }, .@"profile.set", .{ .generation = p.num(power.profileGeneration()), .profile = name }, power.profiles[i] and !std.mem.eql(u8, power.profile.slice(), name)));
                try rows.append(alloc, .{ .id = "power", .title = "Brightness and performance", .detail = power.degraded.slice(), .controls = controls.items });
            },
            .notifications => {
                const n = &self.session.notifications;
                summary = if (!n.available) "Filters apply when Pearl handles notifications. Another notification service is active." else if (n.model.dnd) "Do Not Disturb is on" else "Notification history";
                try rows.append(alloc, .{ .id = "notifications", .title = "Do Not Disturb", .detail = "Takes effect immediately. Filter edits use Apply & save.", .controls = try alloc.dupe(ui.Control, &.{
                    try ui.button(alloc, "dnd", if (n.model.dnd) "Turn Do Not Disturb off" else "Turn Do Not Disturb on", .@"notifications.action", .{ .action = if (n.model.dnd) "dnd_off" else "dnd_on" }, n.available),
                }) });
                try rows.append(alloc, .{ .id = "notification-history", .title = "Recent notifications", .controls = try alloc.dupe(ui.Control, &.{
                    try ui.button(alloc, "clear", "Clear history", .@"notifications.action", .{ .action = "clear_history" }, n.available),
                }) });
                for (&n.model.records) |*record| if (record.id != 0) {
                    var controls: std.ArrayList(ui.Control) = .empty;
                    if (record.active) {
                        try controls.append(alloc, try ui.button(alloc, "dismiss", "Dismiss", .@"notifications.action", .{ .action = "dismiss", .notification = record.id, .serial = p.num(record.serial) }, true));
                        for (record.actions[0..record.action_count]) |*action| try controls.append(alloc, try ui.button(alloc, action.key.slice(), action.label.slice(), .@"notifications.action", .{ .action = "invoke", .notification = record.id, .serial = p.num(record.serial), .key = action.key.slice() }, true));
                    }
                    try rows.append(alloc, .{ .id = try std.fmt.allocPrint(alloc, "{d}:{d}", .{ record.id, record.serial }), .title = record.summary.slice(), .detail = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ record.app.slice(), record.body.slice() }), .controls = controls.items });
                };
            },
            .overview => summary = "Workspace and session controls",
            else => {},
        }
        if (route == .overview or route == .power) {
            const life = self.lifecycle;
            var controls: std.ArrayList(ui.Control) = .empty;
            for ([_][]const u8{ "lock", "suspend", "hibernate", "logout", if (life.idle_held) "uninhibit" else "inhibit" }) |action| try controls.append(alloc, try ui.button(alloc, action, if (std.mem.eql(u8, action, "inhibit")) "Pause automatic idle" else if (std.mem.eql(u8, action, "uninhibit")) "Resume automatic idle" else if (std.mem.eql(u8, action, "lock")) "Lock" else if (std.mem.eql(u8, action, "suspend")) "Suspend" else if (std.mem.eql(u8, action, "hibernate")) "Hibernate" else "Log out…", .@"lifecycle.action", .{ .action = action }, life.gate.active and life.gate.available and !life.gate.preparing and (if (std.mem.eql(u8, action, "lock")) life.lock_supported else if (std.mem.eql(u8, action, "suspend")) life.can_suspend and life.delay_fd >= 0 else if (std.mem.eql(u8, action, "hibernate")) life.can_hibernate and life.delay_fd >= 0 else true)));
            if (scope.confirmation != null and scope.confirmation == life.confirmation and life.pending != null) {
                try controls.append(alloc, try ui.button(alloc, "confirm", "Confirm session action", .@"lifecycle.action", .{ .action = "confirm", .confirmation = p.num(scope.confirmation.?) }, true));
                try controls.append(alloc, try ui.button(alloc, "cancel", "Cancel session action", .@"lifecycle.action", .{ .action = "cancel", .confirmation = p.num(scope.confirmation.?) }, true));
            }
            for ([_]bool{ false, true }) |reboot| {
                const confirmation = if (scope.power_confirmation) |c| if (c.reboot == reboot and c.deadline > glib.getMonotonicTime()) @as(?p.Number, p.num(c.serial)) else null else null;
                try controls.append(alloc, try ui.button(alloc, if (reboot) "reboot" else "shutdown", if (confirmation != null) (if (reboot) "Confirm restart" else "Confirm power off") else if (reboot) "Restart…" else "Power off…", .@"power.action", .{ .reboot = reboot, .confirmation = confirmation }, if (reboot) self.power.can_reboot else self.power.can_off));
            }
            if (scope.power_confirmation) |confirmation| if (confirmation.deadline > glib.getMonotonicTime()) {
                try controls.append(alloc, try ui.button(alloc, "power-cancel", "Cancel power action", .@"power.action", .{ .reboot = confirmation.reboot, .confirmation = p.num(confirmation.serial), .cancel = true }, true));
            };
            const session: ui.Row = .{ .id = "session", .title = "Session", .detail = life.err orelse "", .controls = controls.items };
            // The Overview shows Session directly under Workspace layout.
            if (route == .overview) if (self.layout_rows) |get| try rows.appendSlice(alloc, try get(self.layout_context.?, alloc));
            try rows.append(alloc, session);
        }
        if (route == .overview) {
            for (&self.session.media.players) |*player| if (player.name.len > 0) {
                var controls: std.ArrayList(ui.Control) = .empty;
                // Kept for protocol clients; the toggle replaces them on screen.
                const playing = std.mem.eql(u8, player.playback.slice(), "Playing");
                for ([_][]const u8{ "select", "previous", "play_pause", "next", "stop", "play", "pause" }, [_][]const u8{ "Use this player", "Previous", if (playing) "Pause" else "Play", "Next", "Stop", "Play", "Pause" }, [_][]const u8{ "", "pearl-media-skip-backward-symbolic", if (playing) "pearl-media-playback-pause-symbolic" else "pearl-media-playback-start-symbolic", "pearl-media-skip-forward-symbolic", "pearl-media-playback-stop-symbolic", "", "" }) |action, label, icon| {
                    var control = try ui.button(alloc, action, label, .@"media.action", .{ .generation = p.num(player.generation), .action = action }, player.ready and !player.busy and (if (std.mem.eql(u8, action, "select")) true else player.control and (if (std.mem.eql(u8, action, "play")) player.play else if (std.mem.eql(u8, action, "pause")) player.pause else if (std.mem.eql(u8, action, "next")) player.next else if (std.mem.eql(u8, action, "previous")) player.previous else if (std.mem.eql(u8, action, "play_pause")) (if (std.mem.eql(u8, player.playback.slice(), "Playing")) player.pause else player.play) else true)));
                    control.icon = icon;
                    control.hidden = std.mem.eql(u8, action, "play") or std.mem.eql(u8, action, "pause");
                    try controls.append(alloc, control);
                }
                var seek = try ui.button(alloc, "seek", "Position (seconds)", .@"media.action", .{ .generation = p.num(player.generation), .action = "seek" }, player.seek and !player.busy);
                seek.kind = .number;
                seek.field = "position";
                seek.max = @as(f64, @floatFromInt(@max(0, player.length))) / 1_000_000;
                seek.value = @as(f64, @floatFromInt(player.progress())) / 1_000_000;
                try controls.append(alloc, seek);
                try rows.append(alloc, .{ .id = player.name.slice(), .title = player.identity.slice(), .detail = player.title.slice(), .controls = controls.items });
            };
        }
        const first = @min(offset, rows.items.len);
        const end = @min(first + 16, rows.items.len);
        var kdeconnect: ?ui.KdeConnectPage = null;
        if (route == .kdeconnect) {
            if (self.kdeconnect) |service| {
                const bytes = try service.statusPageJson(alloc, @intCast(@min(offset, std.math.maxInt(u16))));
                defer alloc.free(bytes);
                kdeconnect = try ui.decodeKdeConnectPage(alloc, bytes);
                if (service.firewall_busy) pending = true;
            } else kdeconnect = .{ .available = false, .state = "stopped", .settings = .{ .device_name = "Pearl" } };
        }
        var network: ?@import("../services/network_presentation.zig").Snapshot = null;
        if (route == .network) {
            network = try @import("../services/network_presentation.zig").build(alloc, self.network, scope.network, glib.getMonotonicTime());
        }
        const page_offset = if (kdeconnect) |value| value.offset else first;
        const page_next: ?p.Number = if (kdeconnect) |value|
            if (value.next_offset) |next| p.num(@intCast(next)) else null
        else if (end < rows.items.len) p.num(end) else null;
        return .{ .kdeconnect = kdeconnect, .power = power_snapshot, .sound = sound_snapshot, .network = network, .notification_header = if (route == .notifications and rows.items.len > 0) rows.items[0] else null, .summary = summary, .pending = pending, .truncated = truncated, .rows = rows.items[first..end], .offset = p.num(page_offset), .next_offset = page_next, .prompt = prompt };
    }
};

fn speechRevision(v: ui.SpeechAction) !speech_runtime.Revision {
    const source_len = try p.number(v.revision);
    const encoded = try p.hash(v.digest);
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, &encoded) catch return error.InvalidDigest;
    return .{
        .digest = digest,
        .source_len = std.math.cast(usize, source_len) orelse return error.InvalidRequest,
    };
}

fn speechUpdates(input: []const ui.SpeechUpdate, output: *[speech_runtime.policy.directive_count]speech_runtime.Update) ![]const speech_runtime.Update {
    if (input.len == 0 or input.len > speech_runtime.policy.directive_count) return error.InvalidRequest;
    var seen: [speech_runtime.policy.directive_count]bool = @splat(false);
    for (input, 0..) |update, i| {
        const at = update.directive.index();
        if (seen[at]) return error.DuplicateUpdate;
        seen[at] = true;
        output[i] = try update.toPolicy();
    }
    return output[0..input.len];
}

fn speechError(err: anyerror) anyerror {
    return switch (err) {
        error.ConfigConflict, error.Conflict => error.SpeechConfigConflict,
        error.ReloadRequired => error.SpeechReloadRequired,
        error.Unavailable => error.SpeechUnavailable,
        else => err,
    };
}

fn speechFailureDetail(alloc: std.mem.Allocator, message: []const u8, detail: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, detail, " \t\r\n");
    if (trimmed.len == 0) return message;
    var end = @min(trimmed.len, 512);
    while (end > 0 and !std.unicode.utf8ValidateSlice(trimmed[0..end])) end -= 1;
    if (end == 0) return message;
    return std.fmt.allocPrint(alloc, "{s}: {s}{s}", .{ message, trimmed[0..end], if (end < trimmed.len) "…" else "" });
}

fn speechFailureCode(code: speech_runtime.FailureCode) []const u8 {
    return switch (code) {
        .unavailable => "SpeechUnavailable",
        .invalid_path => "SpeechInvalidPath",
        .symlink_rejected => "SpeechSymlinkRejected",
        .unsafe_permissions => "SpeechUnsafePermissions",
        .invalid_config => "SpeechInvalidConfig",
        .source_too_large => "SpeechSourceTooLarge",
        .config_conflict => "SpeechConfigConflict",
        .reload_required => "SpeechReloadRequired",
        .busy => "SpeechBusy",
        .stopped => "SpeechStopped",
        .cancelled => "SpeechCancelled",
        .read_failed => "SpeechReadFailed",
        .write_failed => "SpeechWriteFailed",
        .read_only => "SpeechReadOnly",
        .command_failed => "SpeechCommandFailed",
        .command_timeout => "SpeechCommandTimeout",
        .output_limit => "SpeechOutputLimit",
        .spawn_failed => "SpeechSpawnFailed",
        .reload_failed => "SpeechReloadFailed",
        .user_session_unavailable => "SpeechUserSessionUnavailable",
    };
}

fn json(alloc: std.mem.Allocator, value: anytype) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, value, .{}), .{});
}

fn shortLabel(alloc: std.mem.Allocator, label: []const u8, index: u32) ![]const u8 {
    var end = @min(label.len, 32);
    while (end < label.len and end > 0 and label[end] & 0xc0 == 0x80) end -= 1;
    const short = try alloc.dupe(u8, label[0..end]);
    for (short) |*byte| if (byte.* < 32) {
        byte.* = ' ';
    };
    return std.fmt.allocPrint(alloc, "{s}{s} ({d})", .{ short, if (end < label.len) "…" else "", index });
}
