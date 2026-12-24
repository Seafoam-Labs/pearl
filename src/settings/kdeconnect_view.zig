//! Retained KDE Connect settings page. The shell remains the only store writer.
const files = @import("file_chooser");
const std = @import("std");
const gtk = @import("gtk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const w = @import("libpearl").widgets;
const i18n = @import("i18n");
const kc = @import("../ui/components/kdeconnect.zig");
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
    window: *gtk.Window,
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
    download_picker: ?*gtk.Dialog = null,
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

    fn addButton(self: *View, row: *gtk.FlowBox, label: [:0]const u8, id: []const u8, action_name: []const u8, serial: ?u64) !void {
        const button = w.wrappingButton(label);
        button.as(gtk.Widget).setHalign(.start);
        button.as(gtk.Widget).setValign(.center);
        w.name(button.as(gtk.Widget), label);
        const action = try self.device_arena.allocator().create(DeviceAction);
        action.* = .{ .view = self, .id = try self.device_arena.allocator().dupe(u8, id), .action = try self.device_arena.allocator().dupe(u8, action_name), .serial = serial };
        try self.rememberDevice(button, gtk.Button.signals.clicked.connect(button, *DeviceAction, actionClicked, action, .{}));
        row.insert(button.as(gtk.Widget), -1);
    }

    fn clearDevices(self: *View) void {
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.device_connections.clearRetainingCapacity();
        while (self.devices.as(gtk.Widget).getFirstChild()) |child| self.devices.remove(child);
        self.device_arena.deinit();
        self.device_arena = .init(a);
    }

    fn addEntry(self: *View, parent: *gtk.Box, label: [:0]const u8, entry: *gtk.Entry, field: EntryField, description: ?[:0]const u8, extra: ?*gtk.Widget) !void {
        entry.as(gtk.Widget).setHexpand(1);
        w.name(entry.as(gtk.Widget), label);
        const response = w.row(8);
        const apply = w.wrappingButton(i18n.dtr("pearl", "Apply"));
        apply.as(gtk.Widget).setValign(.center);
        const apply_name = try std.fmt.allocPrintSentinel(self.arena.allocator(), "Apply {s}", .{label}, 0);
        w.name(apply.as(gtk.Widget), apply_name);
        const action = try self.arena.allocator().create(EntryAction);
        action.* = .{ .view = self, .field = field };
        try self.remember(apply, gtk.Button.signals.clicked.connect(apply, *EntryAction, entryApplied, action, .{}));
        response.append(entry.as(gtk.Widget));
        if (extra) |widget| {
            widget.as(gtk.Widget).setValign(.center);
            response.append(widget);
        }
        response.append(apply.as(gtk.Widget));
        _ = kc.fieldRow(parent, label, description, response.as(gtk.Widget));
    }

    pub fn create(host: *gtk.Box, window: *gtk.Window, editor: *Editor) !*View {
        const self = try a.create(View);
        const root = w.column(16);
        root.as(gtk.Widget).addCssClass("kdeconnect-view");
        const status = w.label("", "settings-notice");
        const firewall_status = w.label("", "pearl-secondary");
        const firewall_button = w.wrappingButton(i18n.dtr("pearl", "Open firewall ports"));
        const refresh_button = w.wrappingButton(i18n.dtr("pearl", "Refresh discovery"));
        const devices = w.column(12);
        const clipboard_send = gtk.Switch.new();
        const clipboard_receive = gtk.Switch.new();
        const indicator = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ i18n.dtr("pearl", "Single indicator"), i18n.dtr("pearl", "Per-device indicators"), null }));
        const download = gtk.Entry.new();
        download.setPlaceholderText(i18n.dtr("pearl", "Default Downloads folder"));
        const addresses = gtk.Entry.new();
        const filters = gtk.Entry.new();
        const commands = gtk.Entry.new();
        self.* = .{
            .editor = editor,
            .lease = editor.view,
            .window = window,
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
        const devices_header = w.row(8);
        const devices_heading = w.column(0);
        devices_heading.as(gtk.Widget).setHexpand(1);
        devices_heading.append(w.label(i18n.dtr("pearl", "Devices"), "settings-group-heading").as(gtk.Widget));
        devices_header.append(devices_heading.as(gtk.Widget));
        refresh_button.as(gtk.Widget).setValign(.end);
        devices_header.append(refresh_button.as(gtk.Widget));
        root.append(devices_header.as(gtk.Widget));
        root.append(devices.as(gtk.Widget));
        const firewall = kc.group(root, i18n.dtr("pearl", "Firewall and ports"));
        const firewall_body = w.column(8);
        firewall_body.as(gtk.Widget).addCssClass("settings-card-body");
        const firewall_help = w.label(policy_mod.firewall_guidance, "pearl-secondary");
        firewall_help.setSelectable(1);
        firewall_body.append(firewall_help.as(gtk.Widget));
        firewall_body.append(firewall_status.as(gtk.Widget));
        firewall_button.as(gtk.Widget).setHalign(.start);
        firewall_button.as(gtk.Widget).setVisible(@intFromBool(false));
        firewall_button.as(gtk.Widget).setSensitive(@intFromBool(false));
        firewall_body.append(firewall_button.as(gtk.Widget));
        firewall.append(firewall_body.as(gtk.Widget));
        const sharing = kc.group(root, i18n.dtr("pearl", "Clipboard and indicator"));
        _ = kc.formRow(sharing, i18n.dtr("pearl", "Send clipboard"), null, clipboard_send.as(gtk.Widget));
        _ = kc.formRow(sharing, i18n.dtr("pearl", "Receive clipboard"), null, clipboard_receive.as(gtk.Widget));
        _ = kc.formRow(sharing, i18n.dtr("pearl", "Indicator mode"), null, indicator.as(gtk.Widget));
        const discovery = kc.group(root, i18n.dtr("pearl", "Downloads and discovery"));
        const choose_download = w.wrappingButton(i18n.dtr("pearl", "Choose folder…"));
        try self.addEntry(discovery, i18n.dtr("pearl", "Download directory"), download, .download, i18n.dtr("pearl", "Where received files are saved. Leave empty to use your Downloads folder."), choose_download.as(gtk.Widget));
        try self.addEntry(discovery, i18n.dtr("pearl", "Custom addresses (JSON array)"), addresses, .addresses, i18n.dtr("pearl", "Pearl sends discovery directly to these addresses on Refresh and periodically. Add a phone's IP or IP:port when it is on another Wi-Fi network, VLAN or subnet and the router allows Phone Connection traffic, for example [\"192.168.1.50\"] or [\"192.168.2.50:1716\"]"), null);
        const notifications = kc.group(root, i18n.dtr("pearl", "Notifications and commands"));
        try self.addEntry(notifications, i18n.dtr("pearl", "Notification filters (JSON array)"), filters, .filters, null, null);
        try self.addEntry(notifications, i18n.dtr("pearl", "Command allowlist (JSON array)"), commands, .commands, null, null);
        try self.remember(clipboard_send, object.Object.signals.notify.connect(clipboard_send.as(object.Object), *View, clipboardChanged, self, .{ .detail = "active" }));
        try self.remember(clipboard_receive, object.Object.signals.notify.connect(clipboard_receive.as(object.Object), *View, clipboardChanged, self, .{ .detail = "active" }));
        try self.remember(indicator, object.Object.signals.notify.connect(indicator.as(object.Object), *View, indicatorChanged, self, .{ .detail = "selected" }));
        try self.remember(firewall_button, gtk.Button.signals.clicked.connect(firewall_button, *View, firewallClicked, self, .{}));
        try self.remember(refresh_button, gtk.Button.signals.clicked.connect(refresh_button, *View, refreshClicked, self, .{}));
        try self.remember(choose_download, gtk.Button.signals.clicked.connect(choose_download, *View, chooseDownloadFolder, self, .{}));
        w.name(firewall_button.as(gtk.Widget), i18n.dtr("pearl", "Open firewall ports"));
        w.name(refresh_button.as(gtk.Widget), i18n.dtr("pearl", "Refresh discovery"));
        w.name(choose_download.as(gtk.Widget), i18n.dtr("pearl", "Choose download folder"));
        w.name(firewall_status.as(gtk.Widget), i18n.dtr("pearl", "Firewall status"));
        w.name(clipboard_send.as(gtk.Widget), i18n.dtr("pearl", "Send clipboard"));
        w.name(clipboard_receive.as(gtk.Widget), i18n.dtr("pearl", "Receive clipboard"));
        w.name(indicator.as(gtk.Widget), i18n.dtr("pearl", "Indicator mode"));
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
        for (snapshot.devices) |device| self.addDevice(device);
        if (snapshot.devices.len == 0) self.addEmpty();
        if (snapshot.state.len != 0 and !std.mem.eql(u8, snapshot.state, "running")) self.addRetry();
    }

    fn addEmpty(self: *View) void {
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        const row = w.column(4);
        row.as(gtk.Widget).addCssClass("settings-form-row");
        row.append(w.label(i18n.dtr("pearl", "No devices discovered"), "settings-row-title").as(gtk.Widget));
        row.append(w.label(i18n.dtr("pearl", "Open KDE Connect on your phone and keep both devices on the same network."), "pearl-secondary").as(gtk.Widget));
        card.append(row.as(gtk.Widget));
        self.devices.append(card.as(gtk.Widget));
    }

    fn addDevice(self: *View, device: ui.KdeConnectDevice) void {
        const alloc = self.device_arena.allocator();
        const name_text = if (device.name.len != 0) device.name else i18n.dtr("pearl", "Unnamed device");
        const name = alloc.dupeSentinel(u8, name_text, 0) catch return;
        const id = alloc.dupeSentinel(u8, device.id, 0) catch return;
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
        labels.append(w.label(name, "settings-row-title").as(gtk.Widget));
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
            const key_text = if (device.verification_key.len != 0) device.verification_key else i18n.dtr("pearl", "Unavailable");
            const key = alloc.dupeSentinel(u8, key_text, 0) catch i18n.dtr("pearl", "Unavailable");
            const key_label = w.label(key, "settings-row-title");
            key_label.setSelectable(1);
            verify.append(key_label.as(gtk.Widget));
            verify.append(w.label(i18n.dtr("pearl", "Compare this key with the phone before accepting."), "pearl-secondary").as(gtk.Widget));
            card.append(verify.as(gtk.Widget));
        }

        const actions = w.actionFlow(4);
        actions.as(gtk.Widget).addCssClass("settings-form-row");
        if (device.pending_pairing_serial) |serial| {
            self.addButton(actions, i18n.dtr("pearl", "Accept"), id, "accept_pair", serial) catch {};
            self.addButton(actions, i18n.dtr("pearl", "Reject"), id, "reject_pair", serial) catch {};
        } else if (!device.paired) {
            self.addButton(actions, i18n.dtr("pearl", "Pair"), id, "pair", null) catch {};
        } else {
            self.addButton(actions, i18n.dtr("pearl", "Unpair"), id, "unpair", null) catch {};
        }
        if (!device.paired or !device.reachable) self.addButton(actions, i18n.dtr("pearl", "Connect"), id, "connect", null) catch {};
        card.append(actions.as(gtk.Widget));

        const plugin_flow = w.flow(4);
        plugin_flow.setHomogeneous(0);
        plugin_flow.setColumnSpacing(12);
        plugin_flow.setRowSpacing(8);
        var plugin_count: usize = 0;
        for (registry.descriptors) |descriptor| {
            if (!descriptor.implemented) continue;
            const mask: u64 = @intCast(registry.bit(descriptor.plugin));
            if ((device.supported_plugins & mask) == 0) continue;
            const label = alloc.dupeSentinel(u8, @tagName(descriptor.plugin), 0) catch continue;
            const check = gtk.CheckButton.newWithLabel(label);
            check.setActive(@intFromBool((device.enabled_plugins & mask) != 0));
            const toggle = alloc.create(PluginToggle) catch continue;
            toggle.* = .{ .view = self, .id = id, .plugin = descriptor.plugin };
            self.rememberDevice(check, gtk.CheckButton.signals.toggled.connect(check, *PluginToggle, pluginToggled, toggle, .{})) catch continue;
            plugin_flow.insert(check.as(gtk.Widget), -1);
            plugin_count += 1;
        }
        if (plugin_count > 0) {
            const plugins = w.column(6);
            plugins.as(gtk.Widget).addCssClass("settings-form-row");
            plugins.append(w.label(i18n.dtr("pearl", "Plugins"), "settings-row-title").as(gtk.Widget));
            plugins.append(plugin_flow.as(gtk.Widget));
            card.append(plugins.as(gtk.Widget));
        }
    }

    fn addRetry(self: *View) void {
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        const retry = w.wrappingButton(i18n.dtr("pearl", "Retry"));
        const action = self.device_arena.allocator().create(DeviceAction) catch return;
        action.* = .{ .view = self, .id = "", .action = "retry_conflict" };
        self.rememberDevice(retry, gtk.Button.signals.clicked.connect(retry, *DeviceAction, actionClicked, action, .{})) catch return;
        _ = kc.formRow(card, i18n.dtr("pearl", "Connection"), i18n.dtr("pearl", "Retry discovery and connection."), retry.as(gtk.Widget));
        self.devices.append(card.as(gtk.Widget));
    }

    fn closeDownloadPicker(self: *View) void {
        if (self.download_picker) |picker| {
            self.download_picker = null;
            picker.as(gtk.Window).destroy();
            picker.unref();
        }
    }

    fn chooseDownloadFolder(_: *gtk.Button, self: *View) callconv(.c) void {
        if (!self.editor.editable()) return;
        if (self.download_picker) |picker| {
            picker.as(gtk.Window).present();
            return;
        }
        const picker = files.create(i18n.dtr("pearl", "Choose download folder"), .select_folder);
        files.setStateKey(picker, "first-party/kdeconnect-download-folder");
        self.download_picker = picker;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(self.window);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        files.setLocalOnly(picker, 1);
        const dialog = picker.as(gtk.Dialog);
        const current = self.download.as(gtk.Editable).getText();
        if (current[0] == '/') {
            const file = gio.File.newForPath(current);
            defer file.unref();
            files.setFile(picker, file);
        }
        _ = gtk.Dialog.signals.response.connect(dialog, *View, downloadFolderChosen, self, .{});
        window.present();
    }

    fn downloadFolderChosen(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        defer self.closeDownloadPicker();
        if (response != @backingInt(gtk.ResponseType.accept) or !self.editor.editable()) return;
        const file = files.getFile(dialog) orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const folder = std.mem.span(path);
        if (!std.unicode.utf8ValidateSlice(folder) or !policy_mod.validDownloadDirectory(folder)) return;
        self.download_text.set(folder);
        self.download.as(gtk.Editable).setText(self.download_text.z());
        self.send(.@"kdeconnect.setting", .{ .revision = self.revision, .download_directory = self.download_text.slice() });
    }

    pub fn destroy(self: *View) void {
        self.closeDownloadPicker();
        for (self.connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        for (self.device_connections.items) |connection| object.signalHandlerDisconnect(connection.obj, connection.id);
        self.connections.deinit(a);
        self.device_connections.deinit(a);
        self.device_arena.deinit();
        self.arena.deinit();
        a.destroy(self);
    }
};
