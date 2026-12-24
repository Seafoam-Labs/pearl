//! Compact KDE Connect device popup. It never owns the dedicated store.
const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const service_mod = @import("../services/kdeconnect.zig");
const registry = @import("../kdeconnect/plugins/registry.zig");
const ui = @import("../settings/live_protocol.zig");
const Text = @import("../services/policy.zig").Text;
const a = std.heap.c_allocator;

const Action = struct { view: *View, id: []const u8, name: []const u8, serial: ?u64 = null };

pub const View = struct {
    service: *service_mod.KdeConnect,
    owner: ?service_mod.Owner,
    root: *gtk.Box,
    status: *gtk.Label,
    devices: *gtk.Box,
    status_text: Text(1024) = .{},
    arena: std.heap.ArenaAllocator,
    picker: ?*gtk.FileChooserNative = null,
    share_device: [38]u8 = @splat(0),
    share_device_len: usize = 0,
    text_window: ?*gtk.Window = null,
    text_entry: ?*gtk.Entry = null,
    text_device: [38]u8 = @splat(0),
    text_device_len: usize = 0,

    fn openShareText(self: *View, id: []const u8) void {
        if (self.text_window != null or id.len == 0 or id.len > self.text_device.len) return;
        const window = gtk.Window.new();
        window.setTitle(@import("i18n").dtr("pearl", "Share text"));
        window.setDefaultSize(420, 120);
        const box = gtk.Box.new(.vertical, 8);
        const entry = gtk.Entry.new();
        entry.setPlaceholderText(@import("i18n").dtr("pearl", "Text or URL"));
        const share = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Share"));
        self.text_window = window;
        self.text_entry = entry;
        @memcpy(self.text_device[0..id.len], id);
        self.text_device_len = id.len;
        _ = gtk.Button.signals.clicked.connect(share, *View, shareTextSend, self, .{});
        _ = gtk.Window.signals.close_request.connect(window, *View, shareTextClose, self, .{});
        box.append(entry.as(gtk.Widget));
        box.append(share.as(gtk.Widget));
        window.setChild(box.as(gtk.Widget));
        window.present();
    }

    fn closeShareText(self: *View) void {
        const window = self.text_window orelse return;
        self.text_window = null;
        self.text_entry = null;
        window.destroy();
        window.unref();
    }

    fn shareTextSend(_: *gtk.Button, self: *View) callconv(.c) void {
        const owner = self.owner orelse {
            self.closeShareText();
            return;
        };
        const entry = self.text_entry orelse {
            self.closeShareText();
            return;
        };
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        if (text.len != 0) {
            self.service.shareText(owner, self.service.generation, self.text_device[0..self.text_device_len], text) catch |err| {
                self.status_text.set(@errorName(err));
                self.status.setText(self.status_text.z());
            };
        }
        self.closeShareText();
    }

    fn shareTextClose(_: *gtk.Window, self: *View) callconv(.c) c_int {
        self.closeShareText();
        return 1;
    }

    fn pickShare(self: *View, id: []const u8) void {
        if (self.picker != null or id.len == 0 or id.len > self.share_device.len) return;
        const root_widget = self.root.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root_widget) orelse return;
        const picker = gtk.FileChooserNative.new(@import("i18n").dtr("pearl", "Choose a file to share"), parent, .open, @import("i18n").dtr("pearl", "Share"), @import("i18n").dtr("pearl", "Cancel"));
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
        const owner = self.owner orelse return;
        const file = picker.as(gtk.FileChooser).getFile() orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.service.shareFile(owner, self.service.generation, self.share_device[0..self.share_device_len], std.mem.span(path)) catch |err| {
            self.status_text.set(@errorName(err));
            self.status.setText(self.status_text.z());
        };
    }

    fn send(self: *View, id: []const u8, name: []const u8, serial: ?u64) void {
        const owner = self.owner orelse return;
        if (std.mem.eql(u8, name, "messages")) {
            const device = self.service.devices.findConst(id) orelse return;
            _ = @import("kdeconnect_messaging.zig").View.open(self.service, id, device.name.slice()) catch |err| {
                self.status_text.set(@errorName(err));
                self.status.setText(self.status_text.z());
            };
            return;
        }
        if (std.mem.eql(u8, name, "share_file")) {
            self.pickShare(id);
            return;
        }
        if (std.mem.eql(u8, name, "share_text")) {
            self.openShareText(id);
            return;
        }
        if (std.mem.eql(u8, name, "ring")) {
            self.service.ringPhone(owner, self.service.generation, id) catch |err| {
                self.status_text.set(@errorName(err));
                self.status.setText(self.status_text.z());
            };
            return;
        }
        if (std.mem.eql(u8, name, "refresh")) {
            self.service.action(owner, self.service.generation, null, .refresh, null) catch |err| {
                self.status_text.set(@errorName(err));
                self.status.setText(self.status_text.z());
            };
            return;
        }
        const action = std.meta.stringToEnum(service_mod.Action, name) orelse return;
        self.service.action(owner, self.service.generation, if (id.len == 0) null else id, action, serial) catch |err| {
            self.status_text.set(@errorName(err));
            self.status.setText(self.status_text.z());
        };
    }

    fn clicked(_: *gtk.Button, action: *Action) callconv(.c) void {
        action.view.send(action.id, action.name, action.serial);
    }

    fn addButton(self: *View, row: *gtk.Box, label: [:0]const u8, id: []const u8, name: []const u8, serial: ?u64) !void {
        const button = gtk.Button.newWithLabel(label);
        const action = try self.arena.allocator().create(Action);
        action.* = .{ .view = self, .id = try self.arena.allocator().dupe(u8, id), .name = try self.arena.allocator().dupe(u8, name), .serial = serial };
        _ = gtk.Button.signals.clicked.connect(button, *Action, clicked, action, .{});
        row.append(button.as(gtk.Widget));
    }

    pub fn create(host: *gtk.Box, service: *service_mod.KdeConnect) !*View {
        const self = try a.create(View);
        const root = w.column(12);
        const status = w.label("", "settings-notice");
        const devices = w.column(8);
        self.* = .{
            .service = service,
            .owner = service.acquireView() catch null,
            .root = root,
            .status = status,
            .devices = devices,
            .arena = .init(a),
        };
        host.append(root.as(gtk.Widget));
        root.append(status.as(gtk.Widget));
        root.append(devices.as(gtk.Widget));
        errdefer self.destroy();
        try self.update();
        return self;
    }

    pub fn update(self: *View) !void {
        const bytes = try self.service.statusPageJson(a, 0);
        defer a.free(bytes);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const snapshot = try std.json.parseFromSliceLeaky(ui.KdeConnectPage, arena.allocator(), bytes, .{ .ignore_unknown_fields = true });
        self.status_text.set(if (snapshot.conflict_reason.len != 0) snapshot.conflict_reason else if (snapshot.error_code) |err| err else snapshot.state);
        self.status.setText(self.status_text.z());
        while (self.devices.as(gtk.Widget).getFirstChild()) |child| self.devices.remove(child);
        self.arena.deinit();
        self.arena = .init(a);
        for (snapshot.devices) |device| {
            const row = w.row(8);
            const name = try self.arena.allocator().dupeSentinel(u8, device.name, 0);
            row.append(w.label(name, "settings-row-title").as(gtk.Widget));
            const id = try self.arena.allocator().dupeSentinel(u8, device.id, 0);
            row.append(w.label(id, "pearl-secondary").as(gtk.Widget));
            const status = try self.arena.allocator().dupeSentinel(u8, device.connection, 0);
            row.append(w.label(status, "pearl-secondary").as(gtk.Widget));
            if (device.battery) |level| {
                const battery = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{d}%{s}", .{ level, if (device.charging) " charging" else "" }, 0);
                row.append(w.label(battery, "pearl-secondary").as(gtk.Widget));
            }
            if (device.signal) |signal| {
                const cellular = try std.fmt.allocPrintSentinel(self.arena.allocator(), "{s} {d}%", .{ device.cellular_type, signal }, 0);
                row.append(w.label(cellular, "pearl-secondary").as(gtk.Widget));
            }
            if (device.pending_pairing_serial) |serial| {
                const key = try self.arena.allocator().dupeSentinel(u8, device.verification_key, 0);
                row.append(w.label(key, "settings-row-title").as(gtk.Widget));
                try self.addButton(row, @import("i18n").dtr("pearl", "Accept"), device.id, "accept_pair", serial);
                try self.addButton(row, @import("i18n").dtr("pearl", "Reject"), device.id, "reject_pair", serial);
            } else if (!device.paired) {
                try self.addButton(row, @import("i18n").dtr("pearl", "Pair"), device.id, "pair", null);
            } else {
                if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.sms)))) != 0) {
                    try self.addButton(row, @import("i18n").dtr("pearl", "Messages"), device.id, "messages", null);
                }
                if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.findmyphone)))) != 0) {
                    try self.addButton(row, @import("i18n").dtr("pearl", "Ring"), device.id, "ring", null);
                }
                if (device.reachable and (device.enabled_plugins & @as(u64, @intCast(registry.bit(.share)))) != 0) {
                    try self.addButton(row, @import("i18n").dtr("pearl", "Share text"), device.id, "share_text", null);
                    try self.addButton(row, @import("i18n").dtr("pearl", "Send file"), device.id, "share_file", null);
                }
                try self.addButton(row, @import("i18n").dtr("pearl", "Unpair"), device.id, "unpair", null);
            }
            if (device.paired and !device.reachable) try self.addButton(row, @import("i18n").dtr("pearl", "Connect"), device.id, "connect", null);
            self.devices.append(row.as(gtk.Widget));
        }
        if (snapshot.devices.len == 0) self.devices.append(w.label(@import("i18n").dtr("pearl", "No devices discovered"), "pearl-secondary").as(gtk.Widget));
        if (!std.mem.eql(u8, snapshot.state, "running")) {
            try self.addButton(self.devices, @import("i18n").dtr("pearl", "Retry"), "", "retry_conflict", null);
        } else {
            try self.addButton(self.devices, @import("i18n").dtr("pearl", "Refresh"), "", "refresh", null);
        }
    }

    pub fn destroy(self: *View) void {
        self.closeShareText();
        if (self.picker) |picker| {
            self.picker = null;
            picker.as(gtk.NativeDialog).destroy();
            picker.unref();
        }
        if (self.owner) |owner| self.service.releaseView(owner);
        self.arena.deinit();
        a.destroy(self);
    }
};
