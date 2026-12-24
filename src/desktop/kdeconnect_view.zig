//! Compact KDE Connect device popup. It never owns the dedicated store.
const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const i18n = @import("i18n");
const service_mod = @import("../services/kdeconnect.zig");
const registry = @import("../kdeconnect/plugins/registry.zig");
const ui = @import("../settings/live_protocol.zig");
const Service = @import("../config/service.zig").Service;
const kc = @import("../ui/components/kdeconnect.zig");
const a = std.heap.c_allocator;

const Connection = struct { object: *object.Object, id: c_ulong };
const ActionKind = enum { pair, accept_pair, reject_pair, unpair, connect, refresh, retry_conflict, messages, ring, share_text, share_file };
const Action = struct { view: *View, id: []const u8, kind: ActionKind, serial: ?u64 = null };
const ButtonStyle = enum { normal, primary, destructive };

pub const View = struct {
    service: *service_mod.KdeConnect,
    preferences: ?*Service,
    owner: ?service_mod.Owner,
    root: *gtk.Box,
    status_box: *gtk.Box,
    status_icon: *gtk.Image,
    status_title: *gtk.Label,
    status_detail: *gtk.Label,
    devices: *gtk.Box,
    message: *gtk.Label,
    global_action: *gtk.Button,
    global_action_kind: ActionKind = .refresh,
    global_signal: c_ulong = 0,
    arena: std.heap.ArenaAllocator,
    device_connections: std.ArrayList(Connection) = .empty,
    picker: ?*gtk.FileChooserNative = null,
    share_device: [38]u8 = @splat(0),
    share_device_len: usize = 0,
    text_window: ?*gtk.Window = null,
    text_entry: ?*gtk.Entry = null,
    text_message: ?*gtk.Label = null,
    text_device: [38]u8 = @splat(0),
    text_device_len: usize = 0,

    fn validOwner(self: *View) ?service_mod.Owner {
        if (self.service.locked) return null;
        const owner = self.owner orelse return null;
        if (!self.service.interest.contains(owner)) return null;
        return owner;
    }

    fn setMessage(self: *View, text: [:0]const u8) void {
        if (std.mem.eql(u8, std.mem.span(self.message.getText()), text)) return;
        self.message.setText(text);
        if (text.len != 0) self.message.as(gtk.Accessible).announce(text, .low);
    }

    fn styleWindow(self: *View, window: *gtk.Window, panel: *gtk.Widget) void {
        @import("libpearl").scope(window.as(gtk.Widget), &.{ "pearl-dark", "settings-window" });
        if (self.preferences) |preferences| preferences.style(window.as(gtk.Widget), panel);
    }

    fn showShareTextMessage(self: *View, text: [:0]const u8) void {
        if (self.text_message) |label| label.setText(text);
    }

    fn openShareText(self: *View, id: []const u8) void {
        if (self.text_window != null or id.len == 0 or id.len > self.text_device.len) return;
        if (self.validOwner() == null) {
            self.setMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        }
        const window = gtk.Window.new();
        window.setTitle(i18n.dtr("pearl", "Share text"));
        window.setDefaultSize(480, 250);
        window.setModal(1);
        if (self.root.as(gtk.Widget).getRoot()) |root_widget| if (object.ext.cast(gtk.Window, root_widget)) |parent| window.setTransientFor(parent);
        const root = w.column(0);
        self.styleWindow(window, root.as(gtk.Widget));

        const header = w.column(4);
        header.as(gtk.Widget).addCssClass("settings-page-header");
        header.append(w.label(i18n.dtr("pearl", "Share text"), "pearl-title").as(gtk.Widget));
        var subtitle_buffer: [320]u8 = undefined;
        const subtitle = if (self.service.devices.findConst(id)) |device|
            if (device.name.slice().len != 0) i18n.fmt(&subtitle_buffer, "Share with {s}", .{device.name.slice()}) else i18n.dtr("pearl", "Share with the paired device")
        else
            i18n.dtr("pearl", "Share with the paired device");
        header.append(w.label(subtitle, "pearl-secondary").as(gtk.Widget));
        root.append(header.as(gtk.Widget));

        const body = w.column(16);
        body.as(gtk.Widget).addCssClass("settings-body");
        const card = kc.group(body, i18n.dtr("pearl", "Text or URL"));
        const entry = gtk.Entry.new();
        entry.setPlaceholderText(i18n.dtr("pearl", "Text or URL"));
        entry.as(gtk.Widget).setHexpand(1);
        _ = kc.fieldRow(card, i18n.dtr("pearl", "Content"), null, entry.as(gtk.Widget));
        root.append(body.as(gtk.Widget));

        const footer = w.column(8);
        footer.as(gtk.Widget).addCssClass("settings-footer");
        const line = w.row(16);
        line.as(gtk.Widget).addCssClass("settings-footer-line");
        const message = w.label("", "pearl-secondary");
        message.setWrap(1);
        message.as(gtk.Widget).setHexpand(1);
        message.as(gtk.Widget).setValign(.center);
        line.append(message.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setValign(.center);
        actions.as(gtk.Widget).setHalign(.end);
        const cancel = w.wrappingButton(i18n.dtr("pearl", "Cancel"));
        const share = w.wrappingButton(i18n.dtr("pearl", "Share"));
        share.as(gtk.Widget).addCssClass("pearl-primary");
        for ([_]*gtk.Button{ cancel, share }) |button| button.as(gtk.Widget).setValign(.center);
        actions.append(cancel.as(gtk.Widget));
        actions.append(share.as(gtk.Widget));
        line.append(actions.as(gtk.Widget));
        footer.append(line.as(gtk.Widget));
        root.append(footer.as(gtk.Widget));

        window.setChild(root.as(gtk.Widget));
        self.text_window = window;
        self.text_entry = entry;
        self.text_message = message;
        @memcpy(self.text_device[0..id.len], id);
        self.text_device_len = id.len;
        _ = gtk.Button.signals.clicked.connect(share, *View, shareTextSend, self, .{});
        _ = gtk.Button.signals.clicked.connect(cancel, *View, shareTextCancel, self, .{});
        _ = gtk.Window.signals.close_request.connect(window, *View, shareTextClose, self, .{});
        window.present();
    }

    fn closeShareText(self: *View) void {
        const window = self.text_window orelse return;
        if (self.text_entry) |entry| entry.as(gtk.Editable).setText("");
        self.text_window = null;
        self.text_entry = null;
        self.text_message = null;
        window.destroy();
        window.unref();
    }

    fn shareTextSend(_: *gtk.Button, self: *View) callconv(.c) void {
        const owner = self.validOwner() orelse {
            self.showShareTextMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        };
        const entry = self.text_entry orelse {
            self.closeShareText();
            return;
        };
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            self.showShareTextMessage(i18n.dtr("pearl", "Enter text or a URL"));
            return;
        }
        self.service.shareText(owner, self.service.generation, self.text_device[0..self.text_device_len], text) catch |err| {
            self.showShareTextMessage(kc.errorText(err));
            return;
        };
        self.closeShareText();
    }

    fn shareTextCancel(_: *gtk.Button, self: *View) callconv(.c) void {
        self.closeShareText();
    }

    fn shareTextClose(_: *gtk.Window, self: *View) callconv(.c) c_int {
        self.closeShareText();
        return 1;
    }

    fn pickShare(self: *View, id: []const u8) void {
        if (self.picker != null or id.len == 0 or id.len > self.share_device.len) return;
        if (self.validOwner() == null) {
            self.setMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        }
        const root_widget = self.root.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root_widget) orelse return;
        const picker = gtk.FileChooserNative.new(i18n.dtr("pearl", "Choose a file to share"), parent, .open, i18n.dtr("pearl", "Share"), i18n.dtr("pearl", "Cancel"));
        self.picker = picker;
        @memcpy(self.share_device[0..id.len], id);
        self.share_device_len = id.len;
        _ = gtk.NativeDialog.signals.response.connect(picker.as(gtk.NativeDialog), *View, sharePicked, self, .{});
        picker.as(gtk.NativeDialog).show();
    }

    fn sharePicked(_: *gtk.NativeDialog, response: c_int, self: *View) callconv(.c) void {
        const picker = self.picker orelse return;
        self.picker = null;
        defer {
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        if (response != @backingInt(gtk.ResponseType.accept)) return;
        const owner = self.validOwner() orelse return;
        const file = picker.as(gtk.FileChooser).getFile() orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.service.shareFile(owner, self.service.generation, self.share_device[0..self.share_device_len], std.mem.span(path)) catch |err| {
            self.setMessage(kc.errorText(err));
        };
    }

    fn send(self: *View, id: []const u8, kind: ActionKind, serial: ?u64) void {
        self.setMessage("");
        const owner = self.validOwner() orelse {
            self.setMessage(i18n.dtr("pearl", "Session is locked"));
            return;
        };
        switch (kind) {
            .messages => {
                const device = self.service.devices.findConst(id) orelse {
                    self.setMessage(kc.errorText(error.DeviceNotFound));
                    return;
                };
                _ = @import("kdeconnect_messaging.zig").View.open(self.service, self.preferences, id, device.name.slice()) catch |err| {
                    self.setMessage(kc.errorText(err));
                };
            },
            .share_file => self.pickShare(id),
            .share_text => self.openShareText(id),
            .ring => self.service.ringPhone(owner, self.service.generation, id) catch |err| self.setMessage(kc.errorText(err)),
            .refresh => self.service.action(owner, self.service.generation, null, .refresh, null) catch |err| self.setMessage(kc.errorText(err)),
            .pair, .accept_pair, .reject_pair, .unpair, .connect, .retry_conflict => {
                const action: service_mod.Action = switch (kind) {
                    .pair => .pair,
                    .accept_pair => .accept_pair,
                    .reject_pair => .reject_pair,
                    .unpair => .unpair,
                    .connect => .connect,
                    .retry_conflict => .retry_conflict,
                    else => unreachable,
                };
                self.service.action(owner, self.service.generation, if (id.len == 0) null else id, action, serial) catch |err| {
                    self.setMessage(kc.errorText(err));
                };
            },
        }
    }

    fn actionClicked(_: *gtk.Button, action: *Action) callconv(.c) void {
        action.view.send(action.id, action.kind, action.serial);
    }

    fn globalClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.send("", self.global_action_kind, null);
    }

    fn clearDevices(self: *View) void {
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.object, connection.id);
        self.device_connections.clearRetainingCapacity();
        while (self.devices.as(gtk.Widget).getFirstChild()) |child| self.devices.remove(child);
        self.arena.deinit();
        self.arena = .init(a);
    }

    fn addAction(self: *View, flow: *gtk.FlowBox, label: [:0]const u8, id: []const u8, kind: ActionKind, serial: ?u64, style: ButtonStyle) !void {
        const button = w.wrappingButton(label);
        switch (style) {
            .normal => {},
            .primary => button.as(gtk.Widget).addCssClass("pearl-primary"),
            .destructive => button.as(gtk.Widget).addCssClass("pearl-destructive"),
        }
        button.as(gtk.Widget).setHalign(.start);
        button.as(gtk.Widget).setValign(.center);
        button.as(gtk.Widget).setSensitive(@intFromBool(self.validOwner() != null));
        w.name(button.as(gtk.Widget), label);
        const action = try self.arena.allocator().create(Action);
        action.* = .{
            .view = self,
            .id = try self.arena.allocator().dupe(u8, id),
            .kind = kind,
            .serial = serial,
        };
        const connection = gtk.Button.signals.clicked.connect(button, *Action, actionClicked, action, .{});
        try self.device_connections.append(a, .{ .object = button.as(object.Object), .id = connection });
        flow.insert(button.as(gtk.Widget), -1);
    }

    fn addEmpty(self: *View) !void {
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        const row = w.column(4);
        row.as(gtk.Widget).addCssClass("settings-form-row");
        row.append(w.label(i18n.dtr("pearl", "No devices discovered"), "settings-row-title").as(gtk.Widget));
        row.append(w.label(i18n.dtr("pearl", "Open KDE Connect on your phone and keep both devices on the same network."), "pearl-secondary").as(gtk.Widget));
        card.append(row.as(gtk.Widget));
        self.devices.append(card.as(gtk.Widget));
    }

    fn addDevice(self: *View, device: ui.KdeConnectDevice) !void {
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        self.devices.append(card.as(gtk.Widget));

        const header = w.row(12);
        header.as(gtk.Widget).addCssClass("settings-form-row");
        const glyph = w.icon(kc.deviceIcon(device.device_type));
        glyph.setPixelSize(22);
        glyph.as(gtk.Widget).setValign(.center);
        header.append(glyph.as(gtk.Widget));
        const labels = w.column(2);
        labels.as(gtk.Widget).setHexpand(1);
        labels.as(gtk.Widget).setValign(.center);
        var name_buffer: [320]u8 = undefined;
        const name_text = if (device.name.len != 0) device.name else i18n.dtr("pearl", "Unnamed device");
        const name_z = std.mem.printSentinel(&name_buffer, "{s}", .{name_text}, 0) catch i18n.dtr("pearl", "Unnamed device");
        labels.append(w.label(name_z, "settings-row-title").as(gtk.Widget));
        labels.append(w.label(kc.connectionText(device.connection), "pearl-secondary").as(gtk.Widget));
        header.append(labels.as(gtk.Widget));
        card.append(header.as(gtk.Widget));

        if (device.battery) |level| {
            var battery_buffer: [80]u8 = undefined;
            const battery = if (device.charging) i18n.fmt(&battery_buffer, "{d}% · charging", .{level}) else i18n.fmt(&battery_buffer, "{d}%", .{level});
            kc.factRow(card, i18n.dtr("pearl", "Battery"), battery, false);
        }
        if (device.signal) |signal| {
            var signal_buffer: [96]u8 = undefined;
            const cellular = i18n.fmt(&signal_buffer, "{s} · {d}%", .{ kc.cellularText(device.cellular_type), signal });
            kc.factRow(card, i18n.dtr("pearl", "Mobile network"), cellular, false);
        }
        kc.factRow(card, i18n.dtr("pearl", "Device ID"), device.id, false);

        if (device.pending_pairing_serial != null) {
            const verify = w.column(2);
            verify.as(gtk.Widget).addCssClass("settings-form-row");
            verify.append(w.label(i18n.dtr("pearl", "Verification key"), "settings-row-title").as(gtk.Widget));
            var key_buffer: [160]u8 = undefined;
            const key_z = std.mem.printSentinel(&key_buffer, "{s}", .{device.verification_key}, 0) catch i18n.dtr("pearl", "Unavailable");
            const key_label = w.label(key_z, "settings-row-title");
            key_label.setSelectable(1);
            verify.append(key_label.as(gtk.Widget));
            verify.append(w.label(i18n.dtr("pearl", "Compare this key with the phone before accepting."), "pearl-secondary").as(gtk.Widget));
            card.append(verify.as(gtk.Widget));
        }

        const flow = w.actionFlow(4);
        flow.as(gtk.Widget).addCssClass("settings-form-row");
        if (device.pending_pairing_serial) |serial| {
            try self.addAction(flow, i18n.dtr("pearl", "Accept"), device.id, .accept_pair, serial, .primary);
            try self.addAction(flow, i18n.dtr("pearl", "Reject"), device.id, .reject_pair, serial, .normal);
        } else if (!device.paired) {
            try self.addAction(flow, i18n.dtr("pearl", "Pair"), device.id, .pair, null, .primary);
        } else {
            if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.sms)))) != 0) {
                try self.addAction(flow, i18n.dtr("pearl", "Messages"), device.id, .messages, null, .primary);
            }
            if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.findmyphone)))) != 0) {
                try self.addAction(flow, i18n.dtr("pearl", "Ring"), device.id, .ring, null, .normal);
            }
            if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.share)))) != 0) {
                try self.addAction(flow, i18n.dtr("pearl", "Share text"), device.id, .share_text, null, .normal);
                try self.addAction(flow, i18n.dtr("pearl", "Send file"), device.id, .share_file, null, .normal);
            }
            if (!device.reachable) try self.addAction(flow, i18n.dtr("pearl", "Connect"), device.id, .connect, null, .primary);
            try self.addAction(flow, i18n.dtr("pearl", "Unpair"), device.id, .unpair, null, .destructive);
        }
        card.append(flow.as(gtk.Widget));
    }

    fn updateStatus(self: *View, snapshot: *const ui.KdeConnectPage) void {
        self.status_box.as(gtk.Widget).removeCssClass("pearl-error");
        if (std.mem.eql(u8, snapshot.state, "running")) {
            self.status_title.setText(i18n.dtr("pearl", "KDE Connect is running"));
            var buffer: [160]u8 = undefined;
            const detail = if (snapshot.error_code) |err|
                err
            else if (snapshot.devices.len == 0)
                i18n.dtr("pearl", "Searching for devices on your network.")
            else if (snapshot.devices.len == 1)
                i18n.dtr("pearl", "1 device discovered.")
            else
                i18n.fmt(&buffer, "{d} devices discovered.", .{snapshot.devices.len});
            setTextSlice(self.status_detail, detail);
            self.status_icon.setFromIconName("pearl-emblem-ok-symbolic");
            return;
        }
        if (std.mem.eql(u8, snapshot.state, "conflict")) {
            self.status_title.setText(i18n.dtr("pearl", "KDE Connect is unavailable"));
            const detail = if (snapshot.error_code) |err|
                err
            else if (snapshot.conflict_reason.len != 0)
                snapshot.conflict_reason
            else
                i18n.dtr("pearl", "Another KDE Connect service may be using the connection.");
            setTextSlice(self.status_detail, detail);
            self.status_icon.setFromIconName("pearl-dialog-warning-symbolic");
            self.status_box.as(gtk.Widget).addCssClass("pearl-error");
            return;
        }
        self.status_title.setText(if (std.mem.eql(u8, snapshot.state, "disabled"))
            i18n.dtr("pearl", "KDE Connect is disabled")
        else
            i18n.dtr("pearl", "KDE Connect is stopped"));
        setTextSlice(self.status_detail, if (snapshot.error_code) |err| err else i18n.dtr("pearl", "KDE Connect is not active in this session."));
        self.status_icon.setFromIconName("pearl-content-loading-symbolic");
    }

    fn updateGlobalAction(self: *View, snapshot: *const ui.KdeConnectPage) void {
        const running = std.mem.eql(u8, snapshot.state, "running");
        self.global_action_kind = if (running) .refresh else .retry_conflict;
        self.global_action.setLabel(if (running) i18n.dtr("pearl", "Refresh") else i18n.dtr("pearl", "Retry"));
        if (running) self.global_action.as(gtk.Widget).removeCssClass("pearl-primary") else self.global_action.as(gtk.Widget).addCssClass("pearl-primary");
        self.global_action.as(gtk.Widget).setSensitive(@intFromBool((running or std.mem.eql(u8, snapshot.state, "conflict")) and self.validOwner() != null));
    }

    pub fn create(host: *gtk.Box, service: *service_mod.KdeConnect, preferences: ?*Service) !*View {
        const self = try a.create(View);
        const root = w.column(12);
        root.as(gtk.Widget).setVexpand(1);
        root.as(gtk.Widget).setHexpand(1);

        const title = w.label(i18n.dtr("pearl", "KDE Connect"), "pearl-title");
        title.as(object.Object).set("accessible-role", @backingInt(gtk.AccessibleRole.heading), @as(?[*:0]const u8, null));
        title.as(gtk.Accessible).updateProperty(.level, @as(c_int, 1), @as(c_int, -1));
        root.append(title.as(gtk.Widget));

        const status_title = w.label("", "pearl-card-title");
        const status_detail = w.label("", "pearl-secondary");
        const status_box = w.status(.empty, status_title, status_detail);
        const status_icon = object.ext.cast(gtk.Image, status_box.as(gtk.Widget).getFirstChild().?).?;
        root.append(status_box.as(gtk.Widget));

        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.as(gtk.Widget).setHexpand(1);
        const content = w.column(12);
        content.append(w.label(i18n.dtr("pearl", "Devices"), "settings-group-heading").as(gtk.Widget));
        const devices = w.column(12);
        content.append(devices.as(gtk.Widget));
        scroll.setChild(content.as(gtk.Widget));
        root.append(scroll.as(gtk.Widget));

        const footer = w.row(16);
        footer.as(gtk.Widget).addCssClass("settings-footer-line");
        const message = w.label("", "pearl-secondary");
        message.setWrap(1);
        message.as(gtk.Widget).setHexpand(1);
        message.as(gtk.Widget).setValign(.center);
        footer.append(message.as(gtk.Widget));
        const actions = w.row(8);
        actions.as(gtk.Widget).setHalign(.end);
        actions.as(gtk.Widget).setValign(.center);
        const global_action = w.wrappingButton(i18n.dtr("pearl", "Refresh"));
        global_action.as(gtk.Widget).setValign(.center);
        actions.append(global_action.as(gtk.Widget));
        footer.append(actions.as(gtk.Widget));
        root.append(footer.as(gtk.Widget));

        self.* = .{
            .service = service,
            .preferences = preferences,
            .owner = service.acquireView() catch null,
            .root = root,
            .status_box = status_box,
            .status_icon = status_icon,
            .status_title = status_title,
            .status_detail = status_detail,
            .devices = devices,
            .message = message,
            .global_action = global_action,
            .arena = .init(a),
        };
        host.append(root.as(gtk.Widget));
        self.global_signal = gtk.Button.signals.clicked.connect(global_action, *View, globalClicked, self, .{});
        errdefer self.destroy();
        try self.update();
        return self;
    }

    pub fn update(self: *View) !void {
        const bytes = try self.service.statusPageJson(a, 0);
        defer a.free(bytes);
        var snapshot_arena = std.heap.ArenaAllocator.init(a);
        defer snapshot_arena.deinit();
        const snapshot = try ui.decodeKdeConnectPage(snapshot_arena.allocator(), bytes);
        self.updateStatus(&snapshot);
        self.updateGlobalAction(&snapshot);
        self.clearDevices();
        for (snapshot.devices) |device| try self.addDevice(device);
        if (snapshot.devices.len == 0) try self.addEmpty();
    }

    pub fn destroy(self: *View) void {
        self.closeShareText();
        if (self.picker) |picker| {
            self.picker = null;
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        if (self.global_signal != 0) object.signalHandlerDisconnect(self.global_action.as(object.Object), self.global_signal);
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.object, connection.id);
        self.device_connections.deinit(a);
        if (self.owner) |owner| self.service.releaseView(owner);
        self.arena.deinit();
        a.destroy(self);
    }
};

fn setTextSlice(label: *gtk.Label, text: []const u8) void {
    var buffer: [1024]u8 = undefined;
    const clipped = if (text.len < buffer.len) text else text[0 .. buffer.len - 1];
    const z = std.mem.printSentinel(&buffer, "{s}", .{clipped}, 0) catch return;
    label.setText(z);
}
