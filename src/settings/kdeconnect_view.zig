//! Retained KDE Connect settings page. The shell remains the only store writer.
const std = @import("std");
const gtk = @import("gtk4");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const ui = @import("live_protocol.zig");
const registry = @import("../kdeconnect/plugins/registry.zig");
const policy_mod = @import("../kdeconnect/policy.zig");
const Editor = @import("editor.zig").Editor;
const Text = @import("../services/policy.zig").Text;
const a = std.heap.c_allocator;

const Connection = struct { obj: *object.Object, id: c_ulong };
const DeviceAction = struct { view: *View, id: []const u8, action: []const u8, serial: ?u64 = null };
const PluginToggle = struct { view: *View, id: []const u8, plugin: registry.Plugin };
const EntryField = enum { download, addresses, filters, commands };
const EntryAction = struct { view: *View, field: EntryField };

pub const View = struct {
    editor: *Editor,
    lease: u64,
    root: *gtk.Box,
    status: *gtk.Label,
    firewall_status: *gtk.Label,
    firewall_button: *gtk.Button,
    refresh_button: *gtk.Button,
    devices: *gtk.Box,
    clipboard_send: *gtk.Switch,
    clipboard_receive: *gtk.Switch,
    indicator: *gtk.DropDown,
    download: *gtk.Entry,
    addresses: *gtk.Entry,
    filters: *gtk.Entry,
    commands: *gtk.Entry,
    generation: u64 = 0,
    revision: u64 = 0,
    filling: bool = false,
    status_text: Text(1024) = .{},
    firewall_text: Text(1024) = .{},
    download_text: Text(4096) = .{},
    addresses_text: Text(4096) = .{},
    filters_text: Text(4096) = .{},
    commands_text: Text(4096) = .{},
    arena: std.heap.ArenaAllocator,
    device_arena: std.heap.ArenaAllocator,
    connections: std.ArrayList(Connection) = .empty,
    device_connections: std.ArrayList(Connection) = .empty,

    fn remember(self: *View, widget: anytype, id: c_ulong) !void {
        try self.connections.append(a, .{ .obj = widget.as(object.Object), .id = id });
    }
    fn rememberDevice(self: *View, widget: anytype, id: c_ulong) !void {
        try self.device_connections.append(a, .{ .obj = widget.as(object.Object), .id = id });
    }

    fn send(self: *View, op: @import("client.zig").Operation, value: anytype) void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const bytes = std.json.Stringify.valueAlloc(alloc, value, .{ .emit_null_optional_fields = false }) catch return;
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return;
        self.editor.liveAction(op, params) catch |err| self.editor.error_code.set(@errorName(err));
    }

    fn firewallClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.send(.@"kdeconnect.firewall", .{ .generation = self.generation });
    }

    fn refreshClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.send(.@"kdeconnect.action", .{ .generation = self.generation, .action = "refresh" });
    }

    fn actionClicked(_: *gtk.Button, action: *DeviceAction) callconv(.c) void {
        action.view.send(.@"kdeconnect.action", .{
            .generation = action.view.generation,
            .device_id = action.id,
            .action = action.action,
            .serial = action.serial,
        });
    }

    fn pluginToggled(button: *gtk.CheckButton, toggle: *PluginToggle) callconv(.c) void {
        if (toggle.view.filling) return;
        toggle.view.send(.@"kdeconnect.setting", .{
            .revision = toggle.view.revision,
            .device_id = toggle.id,
            .plugin = @tagName(toggle.plugin),
            .plugin_enabled = button.getActive() != 0,
        });
    }

    fn clipboardChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.send(.@"kdeconnect.setting", .{
            .revision = self.revision,
            .clipboard_send = self.clipboard_send.getActive() != 0,
            .clipboard_receive = self.clipboard_receive.getActive() != 0,
        });
    }

    fn indicatorChanged(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.send(.@"kdeconnect.setting", .{
            .revision = self.revision,
            .indicator_mode = if (self.indicator.getSelected() == 0) "single" else "per_device",
        });
    }

    fn entryApplied(_: *gtk.Button, action: *EntryAction) callconv(.c) void {
        const self = action.view;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const entry = switch (action.field) {
            .download => self.download,
            .addresses => self.addresses,
            .filters => self.filters,
            .commands => self.commands,
        };
        const entered = std.mem.span(entry.as(gtk.Editable).getText());
        switch (action.field) {
            .download => self.download_text.set(entered),
            .addresses => self.addresses_text.set(entered),
            .filters => self.filters_text.set(entered),
            .commands => self.commands_text.set(entered),
        }
        switch (action.field) {
            .download => self.send(.@"kdeconnect.setting", .{ .revision = self.revision, .download_directory = self.download_text.slice() }),
            .addresses, .filters, .commands => {
                const source = switch (action.field) {
                    .addresses => self.addresses_text.slice(),
                    .filters => self.filters_text.slice(),
                    .commands => self.commands_text.slice(),
                    else => unreachable,
                };
                const values = if (source.len == 0) &.{} else std.json.parseFromSliceLeaky([]const []const u8, alloc, source, .{}) catch return;
                switch (action.field) {
                    .addresses => self.send(.@"kdeconnect.setting", .{ .revision = self.revision, .custom_addresses = values }),
                    .filters => self.send(.@"kdeconnect.setting", .{ .revision = self.revision, .notification_filters = values }),
                    .commands => self.send(.@"kdeconnect.setting", .{ .revision = self.revision, .command_allowlist = values }),
                    else => unreachable,
                }
            },
        }
    }

    fn addButton(self: *View, row: *gtk.Box, label: [:0]const u8, id: []const u8, action_name: []const u8, serial: ?u64) !void {
        const button = gtk.Button.newWithLabel(label);
        const action = try self.device_arena.allocator().create(DeviceAction);
        action.* = .{ .view = self, .id = try self.device_arena.allocator().dupe(u8, id), .action = try self.device_arena.allocator().dupe(u8, action_name), .serial = serial };
        try self.rememberDevice(button, gtk.Button.signals.clicked.connect(button, *DeviceAction, actionClicked, action, .{}));
        row.append(button.as(gtk.Widget));
    }

    fn clearDevices(self: *View) void {
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.device_connections.clearRetainingCapacity();
        while (self.devices.as(gtk.Widget).getFirstChild()) |child| self.devices.remove(child);
        self.device_arena.deinit();
        self.device_arena = .init(a);
    }

    fn addEntry(self: *View, parent: *gtk.Box, label: [:0]const u8, entry: *gtk.Entry, field: EntryField) !void {
        _ = w.formLine(parent, label, null, entry.as(gtk.Widget));
        const apply = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Apply"));
        const action = try self.arena.allocator().create(EntryAction);
        action.* = .{ .view = self, .field = field };
        try self.remember(apply, gtk.Button.signals.clicked.connect(apply, *EntryAction, entryApplied, action, .{}));
        parent.append(apply.as(gtk.Widget));
    }

    pub fn create(host: *gtk.Box, window: *gtk.Window, editor: *Editor) !*View {
        _ = window;
        const self = try a.create(View);
        const root = w.column(16);
        const status = w.label("", "settings-notice");
        const firewall_status = w.label("", "pearl-secondary");
        const firewall_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Open firewall ports"));
        const refresh_button = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Refresh discovery"));
        const devices = w.column(8);
        const clipboard_send = gtk.Switch.new();
        const clipboard_receive = gtk.Switch.new();
        const indicator = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ @import("i18n").dtr("pearl", "Single indicator"), @import("i18n").dtr("pearl", "Per-device indicators"), null }));
        const download = gtk.Entry.new();
        const addresses = gtk.Entry.new();
        const filters = gtk.Entry.new();
        const commands = gtk.Entry.new();
        self.* = .{
            .editor = editor,
            .lease = editor.view,
            .root = root,
            .status = status,
            .firewall_status = firewall_status,
            .firewall_button = firewall_button,
            .refresh_button = refresh_button,
            .devices = devices,
            .clipboard_send = clipboard_send,
            .clipboard_receive = clipboard_receive,
            .indicator = indicator,
            .download = download,
            .addresses = addresses,
            .filters = filters,
            .commands = commands,
            .arena = .init(a),
            .device_arena = .init(a),
        };
        host.append(root.as(gtk.Widget));
        errdefer {
            self.destroy();
            host.remove(root.as(gtk.Widget));
        }
        root.append(status.as(gtk.Widget));
        const discovery_row = w.row(8);
        discovery_row.append(refresh_button.as(gtk.Widget));
        root.append(discovery_row.as(gtk.Widget));
        const firewall = w.column(8);
        firewall.append(w.label(@import("i18n").dtr("pearl", "Firewall and ports"), "settings-group-heading").as(gtk.Widget));
        const firewall_help = w.label(policy_mod.firewall_guidance, "pearl-secondary");
        firewall_help.setSelectable(1);
        firewall.append(firewall_help.as(gtk.Widget));
        firewall.append(firewall_status.as(gtk.Widget));
        firewall_button.as(gtk.Widget).setVisible(@intFromBool(false));
        firewall_button.as(gtk.Widget).setSensitive(@intFromBool(false));
        firewall.append(firewall_button.as(gtk.Widget));
        root.append(firewall.as(gtk.Widget));
        root.append(devices.as(gtk.Widget));
        const global = w.column(8);
        _ = w.formLine(global, @import("i18n").dtr("pearl", "Send clipboard"), null, clipboard_send.as(gtk.Widget));
        _ = w.formLine(global, @import("i18n").dtr("pearl", "Receive clipboard"), null, clipboard_receive.as(gtk.Widget));
        _ = w.formLine(global, @import("i18n").dtr("pearl", "Indicator mode"), null, indicator.as(gtk.Widget));
        try self.addEntry(global, @import("i18n").dtr("pearl", "Download directory"), download, .download);
        try self.addEntry(global, @import("i18n").dtr("pearl", "Custom addresses (JSON array)"), addresses, .addresses);
        global.append(w.label(@import("i18n").dtr("pearl", "Pearl sends discovery directly to these addresses on Refresh and periodically. Add a phone's IP or IP:port when it is on another Wi-Fi network, VLAN or subnet and the router allows KDE Connect traffic, for example [\"192.168.1.50\"] or [\"192.168.2.50:1716\"]."), "pearl-secondary").as(gtk.Widget));
        try self.addEntry(global, @import("i18n").dtr("pearl", "Notification filters (JSON array)"), filters, .filters);
        try self.addEntry(global, @import("i18n").dtr("pearl", "Command allowlist (JSON array)"), commands, .commands);
        root.append(global.as(gtk.Widget));
        try self.remember(clipboard_send, object.Object.signals.notify.connect(clipboard_send.as(object.Object), *View, clipboardChanged, self, .{ .detail = "active" }));
        try self.remember(clipboard_receive, object.Object.signals.notify.connect(clipboard_receive.as(object.Object), *View, clipboardChanged, self, .{ .detail = "active" }));
        try self.remember(indicator, object.Object.signals.notify.connect(indicator.as(object.Object), *View, indicatorChanged, self, .{ .detail = "selected" }));
        try self.remember(firewall_button, gtk.Button.signals.clicked.connect(firewall_button, *View, firewallClicked, self, .{}));
        try self.remember(refresh_button, gtk.Button.signals.clicked.connect(refresh_button, *View, refreshClicked, self, .{}));
        w.name(firewall_button.as(gtk.Widget), @import("i18n").dtr("pearl", "Open firewall ports"));
        w.name(refresh_button.as(gtk.Widget), @import("i18n").dtr("pearl", "Refresh discovery"));
        w.name(firewall_status.as(gtk.Widget), @import("i18n").dtr("pearl", "Firewall status"));
        w.name(clipboard_send.as(gtk.Widget), @import("i18n").dtr("pearl", "Send clipboard"));
        w.name(clipboard_receive.as(gtk.Widget), @import("i18n").dtr("pearl", "Receive clipboard"));
        return self;
    }

    fn setJsonText(text: *Text(4096), values: []const []const u8) void {
        var buffer: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const json = std.json.Stringify.valueAlloc(fixed.allocator(), values, .{}) catch return;
        text.set(json);
    }

    pub fn update(self: *View, snapshot: ui.KdeConnectPage) void {
        if (self.lease != self.editor.view) return;
        self.generation = snapshot.generation;
        self.revision = snapshot.revision;
        self.filling = true;
        defer self.filling = false;
        self.status_text.set(if (snapshot.conflict_reason.len != 0) snapshot.conflict_reason else if (snapshot.error_code) |err| err else snapshot.state);
        self.status.setText(self.status_text.z());
        const firewall = snapshot.firewall;
        if (firewall.@"error") |err| {
            self.firewall_text.set(err);
        } else if (firewall.busy) {
            self.firewall_text.set(@import("i18n").dtr("pearl", "Applying firewall rules…"));
        } else if (std.mem.eql(u8, firewall.status, "applied")) {
            self.firewall_text.set(@import("i18n").dtr("pearl", "Firewall rules applied with ufw."));
        } else if (std.mem.eql(u8, firewall.status, "denied")) {
            self.firewall_text.set(@import("i18n").dtr("pearl", "Administrator authorization was denied or cancelled."));
        } else if (std.mem.eql(u8, firewall.status, "cancelled")) {
            self.firewall_text.set(@import("i18n").dtr("pearl", "Firewall changes were cancelled."));
        } else if (std.mem.eql(u8, firewall.status, "failed")) {
            self.firewall_text.set(@import("i18n").dtr("pearl", "The firewall rules could not be applied."));
        } else if (!firewall.available) {
            if (snapshot.available) {
                self.firewall_text.set(@import("i18n").dtr("pearl", "ufw was not found. Configure your firewall manually."));
            } else {
                self.firewall_text.set(@import("i18n").dtr("pearl", "Firewall status unavailable."));
            }
        } else {
            self.firewall_text.set(@import("i18n").dtr("pearl", "No firewall changes have been made."));
        }
        self.firewall_status.setText(self.firewall_text.z());
        self.firewall_button.as(gtk.Widget).setVisible(@intFromBool(firewall.available));
        self.firewall_button.as(gtk.Widget).setSensitive(@intFromBool(firewall.available and !firewall.busy));
        self.refresh_button.as(gtk.Widget).setSensitive(@intFromBool(std.mem.eql(u8, snapshot.state, "running")));
        self.clipboard_send.setActive(@intFromBool(snapshot.settings.clipboard_send));
        self.clipboard_receive.setActive(@intFromBool(snapshot.settings.clipboard_receive));
        self.indicator.setSelected(if (std.mem.eql(u8, snapshot.settings.indicator_mode, "per_device")) 1 else 0);
        if (self.download.as(gtk.Widget).hasFocus() == 0) {
            self.download_text.set(snapshot.settings.download_directory);
            self.download.as(gtk.Editable).setText(self.download_text.z());
        }
        if (self.addresses.as(gtk.Widget).hasFocus() == 0) {
            setJsonText(&self.addresses_text, snapshot.settings.custom_addresses);
            self.addresses.as(gtk.Editable).setText(self.addresses_text.z());
        }
        if (self.filters.as(gtk.Widget).hasFocus() == 0) {
            setJsonText(&self.filters_text, snapshot.settings.notification_filters);
            self.filters.as(gtk.Editable).setText(self.filters_text.z());
        }
        if (self.commands.as(gtk.Widget).hasFocus() == 0) {
            setJsonText(&self.commands_text, snapshot.settings.command_allowlist);
            self.commands.as(gtk.Editable).setText(self.commands_text.z());
        }
        self.clearDevices();
        for (snapshot.devices) |device| {
            const row = w.row(8);
            const name = self.device_arena.allocator().dupeSentinel(u8, device.name, 0) catch continue;
            const id = self.device_arena.allocator().dupeSentinel(u8, device.id, 0) catch continue;
            row.append(w.label(name, "settings-row-title").as(gtk.Widget));
            row.append(w.label(id, "pearl-secondary").as(gtk.Widget));
            if (device.battery) |level| {
                const text = std.fmt.allocPrintSentinel(self.device_arena.allocator(), "{d}%{s}", .{ level, if (device.charging) " charging" else "" }, 0) catch continue;
                row.append(w.label(text, "pearl-secondary").as(gtk.Widget));
            }
            if (device.pending_pairing_serial) |serial| {
                row.append(w.label(@import("i18n").dtr("pearl", "Verification key"), "pearl-secondary").as(gtk.Widget));
                const key = self.device_arena.allocator().dupeSentinel(u8, device.verification_key, 0) catch continue;
                row.append(w.label(key, "settings-row-title").as(gtk.Widget));
                self.addButton(row, @import("i18n").dtr("pearl", "Accept"), device.id, "accept_pair", serial) catch continue;
                self.addButton(row, @import("i18n").dtr("pearl", "Reject"), device.id, "reject_pair", serial) catch continue;
            } else if (!device.paired) self.addButton(row, @import("i18n").dtr("pearl", "Pair"), device.id, "pair", null) catch continue else self.addButton(row, @import("i18n").dtr("pearl", "Unpair"), device.id, "unpair", null) catch continue;
            if (!device.paired or !device.reachable) self.addButton(row, @import("i18n").dtr("pearl", "Connect"), device.id, "connect", null) catch continue;
            for (registry.descriptors) |descriptor| {
                if (!descriptor.implemented) continue;
                const mask: u64 = @intCast(registry.bit(descriptor.plugin));
                if ((device.supported_plugins & mask) == 0) continue;
                const label = self.device_arena.allocator().dupeSentinel(u8, @tagName(descriptor.plugin), 0) catch continue;
                const check = gtk.CheckButton.newWithLabel(label);
                check.setActive(@intFromBool((device.enabled_plugins & mask) != 0));
                const toggle = self.device_arena.allocator().create(PluginToggle) catch continue;
                toggle.* = .{ .view = self, .id = id, .plugin = descriptor.plugin };
                self.rememberDevice(check, gtk.CheckButton.signals.toggled.connect(check, *PluginToggle, pluginToggled, toggle, .{})) catch continue;
                row.append(check.as(gtk.Widget));
            }
            self.devices.append(row.as(gtk.Widget));
        }
        if (snapshot.devices.len == 0) self.devices.append(w.label(@import("i18n").dtr("pearl", "No devices discovered"), "pearl-secondary").as(gtk.Widget));
        if (snapshot.state.len != 0 and !std.mem.eql(u8, snapshot.state, "running")) {
            const retry = gtk.Button.newWithLabel(@import("i18n").dtr("pearl", "Retry"));
            const action = self.device_arena.allocator().create(DeviceAction) catch return;
            action.* = .{ .view = self, .id = "", .action = "retry_conflict" };
            self.rememberDevice(retry, gtk.Button.signals.clicked.connect(retry, *DeviceAction, actionClicked, action, .{})) catch return;
            self.devices.append(retry.as(gtk.Widget));
        }
    }

    pub fn destroy(self: *View) void {
        for (self.connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.connections.deinit(a);
        self.device_connections.deinit(a);
        self.device_arena.deinit();
        self.arena.deinit();
        a.destroy(self);
    }
};
