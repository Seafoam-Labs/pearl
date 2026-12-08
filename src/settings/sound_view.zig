//! Retained Sound controls. Only inventory/default changes rebuild widgets;
//! volume, mute and stream routing updates preserve focus and slider gestures.
const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const object = @import("gobject2");
const ui = @import("live_protocol.zig");
const policy = @import("../services/policy.zig");
const w = @import("../ui/components/widgets.zig");
const Editor = @import("editor.zig").Editor;
const a = std.heap.c_allocator;

pub const Control = struct { id: []const u8, widget: *gtk.Widget };
const Connection = struct { obj: *object.Object, id: c_ulong };
const Action = struct { view: *View, write: policy.Write, popover: ?*gtk.Popover = null };
const Visibility = struct { view: *View, name: []const u8, hidden: bool };
const Row = struct {
    view: *View,
    device: ui.SoundDevice,
    key: policy.Key,
    detail: *gtk.Label,
    scale: *gtk.Scale,
    number: *gtk.SpinButton,
    mute: *gtk.Button,
    desired_mute: ?bool = null,
    choices: []const View.Choice = &.{},
    targets: []const u32 = &.{},
    use_default: ?*Action = null,
    default_button: ?*gtk.Button = null,
};

pub const View = struct {
    editor: *Editor,
    window: *gtk.Window,
    root: *gtk.Box,
    status: *gtk.Label,
    body: *gtk.Box,
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(*Row) = .empty,
    controls: std.ArrayList(Control) = .empty,
    connections: std.ArrayList(Connection) = .empty,
    expanders: [2]?*gtk.Expander = .{ null, null },
    generation: u64 = 0,
    lease: u64,
    filling: bool = false,
    initialized: bool = false,
    queue: policy.Queue = .{},
    timer: c_uint = 0,
    deadline: i64 = 0,
    revision: policy.Text(32) = .{},
    saving: bool = false,
    hidden_hash: u64 = 0,
    visibility_buttons: std.ArrayList(*gtk.Widget) = .empty,

    pub fn create(host: *gtk.Box, window: *gtk.Window, editor: *Editor) !*View {
        const self = try a.create(View);
        const root = w.column(20);
        root.as(gtk.Widget).addCssClass("sound-view");
        const status = w.label("", "pearl-secondary");
        status.as(gtk.Widget).addCssClass("settings-notice");
        root.append(status.as(gtk.Widget));
        const body = w.column(22);
        root.append(body.as(gtk.Widget));
        self.* = .{ .editor = editor, .window = window, .root = root, .body = body, .status = status, .arena = .init(a), .lease = editor.view };
        host.append(root.as(gtk.Widget));
        return self;
    }

    pub fn cancel(self: *View) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        self.queue.len = 0;
    }

    fn clear(self: *View) void {
        for (self.connections.items) |c| object.signalHandlerDisconnect(c.obj, c.id);
        self.connections.clearRetainingCapacity();
        while (self.body.as(gtk.Widget).getFirstChild()) |child| self.body.remove(child);
        self.rows.clearRetainingCapacity();
        self.controls.clearRetainingCapacity();
        self.visibility_buttons.clearRetainingCapacity();
        self.expanders = .{ null, null };
        self.arena.deinit();
        self.arena = .init(a);
    }

    pub fn destroy(self: *View) void {
        self.cancel();
        self.clear();
        self.rows.deinit(a);
        self.controls.deinit(a);
        self.connections.deinit(a);
        self.visibility_buttons.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }

    fn remember(self: *View, widget: anytype, signal: c_ulong) !void {
        try self.connections.append(a, .{ .obj = widget.as(object.Object), .id = signal });
    }

    fn control(self: *View, id: []const u8, widget: *gtk.Widget) !void {
        try self.controls.append(a, .{ .id = try self.arena.allocator().dupe(u8, id), .widget = widget });
    }

    fn action(self: *View, host: *gtk.Box, label: [:0]const u8, id: []const u8, write: policy.Write, popover: ?*gtk.Popover) !*Action {
        const binding = try self.arena.allocator().create(Action);
        binding.* = .{ .view = self, .write = write, .popover = popover };
        const button = w.wrappingButton(label);
        object.ext.cast(gtk.Label, button.getChild().?).?.setMaxWidthChars(28);
        host.append(button.as(gtk.Widget));
        try self.remember(button, gtk.Button.signals.clicked.connect(button, *Action, actionClicked, binding, .{}));
        try self.control(id, button.as(gtk.Widget));
        return binding;
    }

    /// Hide/Show write the persisted hide list through sound.hide, not the audio
    /// queue: they are preference edits, acknowledged like power settings.
    fn visibilityButton(self: *View, host: *gtk.Box, caption: [:0]const u8, id: []const u8, name: []const u8, hidden: bool, subject: []const u8) !void {
        const alloc = self.arena.allocator();
        const binding = try alloc.create(Visibility);
        binding.* = .{ .view = self, .name = try alloc.dupe(u8, name), .hidden = hidden };
        const button = w.wrappingButton(caption);
        object.ext.cast(gtk.Label, button.getChild().?).?.setMaxWidthChars(28);
        host.append(button.as(gtk.Widget));
        try self.remember(button, gtk.Button.signals.clicked.connect(button, *Visibility, visibilityClicked, binding, .{}));
        try self.control(id, button.as(gtk.Widget));
        try self.visibility_buttons.append(a, button.as(gtk.Widget));
        w.name(button.as(gtk.Widget), try std.fmt.allocPrintSentinel(alloc, "{s}: {s}", .{ subject, caption }, 0));
    }
    fn visibilityClicked(_: *gtk.Button, binding: *Visibility) callconv(.c) void {
        const self = binding.view;
        if (self.filling or self.saving) return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const bytes = std.json.Stringify.valueAlloc(alloc, .{ .revision = self.revision.slice(), .name = binding.name, .hidden = binding.hidden }, .{}) catch return;
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return;
        self.editor.liveAction(.@"sound.hide", params) catch |err| {
            self.editor.error_code.set(@errorName(err));
            return;
        };
        self.editor.error_code = .{};
    }

    const Choice = struct { button: *gtk.Button, check: *gtk.Image, action: *Action };
    fn choice(self: *View, host: *gtk.Box, label: [:0]const u8, id: []const u8, write: policy.Write, popover: *gtk.Popover) !Choice {
        const binding = try self.arena.allocator().create(Action);
        binding.* = .{ .view = self, .write = write, .popover = popover };
        const button = gtk.Button.new();
        const content = w.row(8);
        const caption = w.label(label, null);
        caption.setMaxWidthChars(40);
        content.append(caption.as(gtk.Widget));
        const check = gtk.Image.newFromIconName("pearl-emblem-ok-symbolic");
        check.as(gtk.Widget).setVisible(0);
        content.append(check.as(gtk.Widget));
        button.setChild(content.as(gtk.Widget));
        button.as(gtk.Widget).addCssClass("pearl-menu-item");
        host.append(button.as(gtk.Widget));
        try self.remember(button, gtk.Button.signals.clicked.connect(button, *Action, actionClicked, binding, .{}));
        try self.control(id, button.as(gtk.Widget));
        return .{ .button = button, .check = check, .action = binding };
    }
    fn mark(item: Choice, current: bool) void {
        item.check.as(gtk.Widget).setVisible(@intFromBool(current));
        item.button.as(gtk.Widget).setSensitive(@intFromBool(!current));
        item.button.as(gtk.Accessible).updateState(.checked, @as(c_int, @backingInt(if (current) gtk.AccessibleTristate.true else gtk.AccessibleTristate.false)), @as(c_int, -1));
    }

    fn card() *gtk.Box {
        const box = w.column(12);
        box.as(gtk.Widget).addCssClass("sound-card");
        return box;
    }

    fn menu(label: ?[:0]const u8) struct { button: *gtk.MenuButton, popover: *gtk.Popover, box: *gtk.Box } {
        const button = gtk.MenuButton.new();
        if (label) |text| button.setLabel(text) else button.setIconName("pearl-view-more-symbolic");
        const popover = gtk.Popover.new();
        const box = w.column(2);
        box.as(gtk.Widget).addCssClass("sound-menu");
        // Large device inventories must not create a screen-height popup.
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setMaxContentHeight(320);
        scroll.setPropagateNaturalHeight(1);
        scroll.setPropagateNaturalWidth(1);
        scroll.setChild(box.as(gtk.Widget));
        popover.setChild(scroll.as(gtk.Widget));
        button.setPopover(popover);
        return .{ .button = button, .popover = popover, .box = box };
    }

    fn addRow(self: *View, host: *gtk.Box, device: ui.SoundDevice, snapshot: ui.Sound) !void {
        const alloc = self.arena.allocator();
        const row = try alloc.create(Row);
        const box = w.column(10);
        box.as(gtk.Widget).addCssClass("sound-device");
        host.append(box.as(gtk.Widget));
        const head = w.flow(2);
        head.setHomogeneous(0);
        head.setColumnSpacing(16);
        const labels = w.column(3);
        labels.as(gtk.Widget).setHexpand(1);
        labels.append(w.label(try alloc.dupeSentinel(u8, device.label, 0), "settings-row-title").as(gtk.Widget));
        const detail = w.label("", "pearl-secondary");
        labels.append(detail.as(gtk.Widget));
        head.insert(labels.as(gtk.Widget), -1);
        box.append(head.as(gtk.Widget));
        const line = w.row(10);
        const mute = w.iconButton("pearl-audio-volume-high-symbolic", @import("i18n").dtr("pearl", "Mute"));
        mute.as(gtk.Widget).addCssClass("sound-mute");
        line.append(mute.as(gtk.Widget));
        const scale = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
        scale.setDrawValue(0);
        scale.setDigits(0);
        scale.as(gtk.Range).setValue(@floatFromInt(device.volume));
        scale.as(gtk.Widget).setHexpand(1);
        line.append(scale.as(gtk.Widget));
        const number = gtk.SpinButton.newWithRange(0, 100, 1);
        number.setValue(@floatFromInt(device.volume));
        number.as(gtk.Editable).setWidthChars(3);
        number.as(gtk.Editable).setMaxWidthChars(3);
        number.as(gtk.Widget).addCssClass("sound-percent");
        // Typing stays; the slider does the stepping.
        var part = number.as(gtk.Widget).getFirstChild();
        while (part) |child| : (part = child.getNextSibling()) if (object.ext.cast(gtk.Button, child) != null) child.setVisible(0);
        line.append(number.as(gtk.Widget));
        const percent = w.label(@import("i18n").dtr("pearl", "%"), "pearl-secondary");
        percent.as(gtk.Widget).setHexpand(0);
        line.append(percent.as(gtk.Widget));
        box.append(line.as(gtk.Widget));
        row.* = .{ .view = self, .device = device, .key = .{ .generation = self.generation, .kind = device.kind, .index = device.index }, .detail = detail, .scale = scale, .number = number, .mute = mute };
        row.device.label = try alloc.dupe(u8, device.label);
        try self.rows.append(a, row);
        inline for (.{ .{ "volume", number.as(gtk.Widget) }, .{ "slider", scale.as(gtk.Widget) }, .{ "mute", mute.as(gtk.Widget) } }) |entry| {
            try self.control(try std.fmt.allocPrint(alloc, "{s}:{d}/{s}", .{ @tagName(device.kind), device.index, entry[0] }), entry[1]);
            w.name(entry[1], try std.fmt.allocPrintSentinel(alloc, "{s}: {s}", .{ device.label, if (std.mem.eql(u8, entry[0], "mute")) "Mute" else "Volume" }, 0));
        }
        try self.remember(scale, gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Row, scaled, row, .{}));
        try self.remember(number, gtk.SpinButton.signals.value_changed.connect(number, *Row, numbered, row, .{}));
        try self.remember(mute, gtk.Button.signals.clicked.connect(mute, *Row, muted, row, .{}));
        const hardware = device.kind == .sink or device.kind == .source;
        if (hardware and !device.is_default) {
            // A stretched flow box child turns the button into a slab.
            const actions = w.column(0);
            actions.as(gtk.Widget).setHalign(.end);
            actions.as(gtk.Widget).setValign(.center);
            _ = try self.action(actions, @import("i18n").dtr("pearl", "Use by default"), try std.fmt.allocPrint(alloc, "{s}:{d}/default", .{ @tagName(device.kind), device.index }), .{ .key = row.key, .default = true }, null);
            try self.visibilityButton(actions, @import("i18n").dtr("pearl", "Hide"), try std.fmt.allocPrint(alloc, "{s}:{d}/hide", .{ @tagName(device.kind), device.index }), device.name, true, device.label);
            head.insert(actions.as(gtk.Widget), -1);
        } else {
            const popup = menu(if (hardware) try alloc.dupeSentinel(u8, device.label, 0) else null);
            popup.button.as(gtk.Widget).setHalign(if (hardware) .start else .end);
            if (hardware) popup.button.as(gtk.Widget).addCssClass("sound-device-picker");
            w.name(popup.button.as(gtk.Widget), try std.fmt.allocPrintSentinel(alloc, "{s}: {s}", .{ device.label, if (hardware) "Change device" else "Routing options" }, 0));
            try self.control(try std.fmt.allocPrint(alloc, "{s}:{d}/menu", .{ @tagName(device.kind), device.index }), popup.button.as(gtk.Widget));
            if (hardware) {
                // The picker names the device, above the state line.
                labels.remove(labels.as(gtk.Widget).getFirstChild().?);
                labels.prepend(popup.button.as(gtk.Widget));
            } else head.insert(popup.button.as(gtk.Widget), -1);
            if (hardware) {
                for (snapshot.devices) |target| if (target.kind == device.kind and listed(target)) {
                    const item = try self.choice(popup.box, try alloc.dupeSentinel(u8, target.label, 0), try std.fmt.allocPrint(alloc, "{s}:{d}/default", .{ @tagName(target.kind), target.index }), .{ .key = .{ .generation = self.generation, .kind = target.kind, .index = target.index }, .default = true }, popup.popover);
                    mark(item, target.is_default);
                };
            } else {
                const use_default = try self.choice(popup.box, @import("i18n").dtr("pearl", "Move to default"), try std.fmt.allocPrint(alloc, "{s}:{d}/default", .{ @tagName(device.kind), device.index }), .{ .key = row.key }, popup.popover);
                row.use_default = use_default.action;
                row.default_button = use_default.button;
                popup.box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
                w.name(popup.popover.as(gtk.Widget), try std.fmt.allocPrintSentinel(alloc, "{s}: Device", .{device.label}, 0));
                var choices: std.ArrayList(Choice) = .empty;
                var targets: std.ArrayList(u32) = .empty;
                for (snapshot.devices) |target| if (target.kind == targetKind(device.kind)) {
                    const item = try self.choice(popup.box, try alloc.dupeSentinel(u8, target.label, 0), try std.fmt.allocPrint(alloc, "{s}:{d}/target:{d}", .{ @tagName(device.kind), device.index, target.index }), .{ .key = row.key, .move = target.index }, popup.popover);
                    try choices.append(alloc, item);
                    try targets.append(alloc, target.index);
                };
                row.choices = choices.items;
                row.targets = targets.items;
            }
        }
    }

    /// Monitor sources stay hidden unless one is the default input.
    fn listed(device: ui.SoundDevice) bool {
        return !device.monitor or device.is_default;
    }

    fn rebuild(self: *View, snapshot: ui.Sound) !void {
        var expanded = [2]bool{ false, false };
        for (self.expanders, 0..) |expander, i| if (expander) |e| {
            expanded[i] = e.getExpanded() != 0;
        };
        var focused: policy.Text(128) = .{};
        if (self.window.getFocus()) |focus| for (self.controls.items) |c| {
            if (focus == c.widget or focus.isAncestor(c.widget) != 0) {
                focused.set(c.id);
                break;
            }
        };
        self.clear();
        const alloc = self.arena.allocator();
        for ([_]policy.Kind{ .sink, .source }, 0..) |kind, section| {
            const group = w.column(8);
            self.body.append(group.as(gtk.Widget));
            group.append(w.label(if (kind == .sink) @import("i18n").dtr("pearl", "Output") else @import("i18n").dtr("pearl", "Input"), "settings-group-heading").as(gtk.Widget));
            const main = card();
            group.append(main.as(gtk.Widget));
            var total: usize = 0;
            var default: ?ui.SoundDevice = null;
            for (snapshot.devices) |device| if (device.kind == kind and listed(device)) {
                total += 1;
                if (device.is_default) default = device;
            };
            if (default) |device| try self.addRow(main, device, snapshot) else main.append(w.label(if (kind == .sink) @import("i18n").dtr("pearl", "No default output device") else @import("i18n").dtr("pearl", "No default input device"), "pearl-secondary").as(gtk.Widget));
            if (total == 0) main.append(w.label(if (kind == .sink) @import("i18n").dtr("pearl", "Connect speakers or headphones to play sound.") else @import("i18n").dtr("pearl", "Connect a microphone to record sound."), "pearl-secondary").as(gtk.Widget));
            const others = total - @as(usize, if (default != null) 1 else 0);
            if (others > 0) {
                const expander = w.expander(try std.fmt.allocPrintSentinel(alloc, "{s} ({d})", .{ if (kind == .sink) "Other output devices" else "Other input devices", others }, 0));
                const list = w.column(16);
                list.as(gtk.Widget).addCssClass("sound-others");
                expander.setChild(list.as(gtk.Widget));
                expander.setExpanded(@intFromBool(expanded[section] or default == null));
                self.expanders[section] = expander;
                main.append(expander.as(gtk.Widget));
                try self.control(if (kind == .sink) "sound/other-outputs" else "sound/other-inputs", expander.as(gtk.Widget));
                for (snapshot.devices) |device| if (device.kind == kind and !device.is_default and listed(device)) try self.addRow(list, device, snapshot);
            }
        }
        if (snapshot.hidden.len > 0) {
            const group = w.column(8);
            self.body.append(group.as(gtk.Widget));
            group.append(w.label(@import("i18n").dtr("pearl", "Hidden devices"), "settings-group-heading").as(gtk.Widget));
            const list = card();
            group.append(list.as(gtk.Widget));
            try self.control("sound/hidden-devices", list.as(gtk.Widget));
            for (snapshot.hidden) |hidden| {
                const box = w.column(3);
                box.as(gtk.Widget).addCssClass("sound-device");
                list.append(box.as(gtk.Widget));
                const head = w.flow(2);
                head.setHomogeneous(0);
                head.setColumnSpacing(16);
                const labels = w.column(3);
                labels.as(gtk.Widget).setHexpand(1);
                labels.append(w.label(try alloc.dupeSentinel(u8, hidden.label, 0), "settings-row-title").as(gtk.Widget));
                labels.append(w.label(if (!hidden.present) @import("i18n").dtr("pearl", "Not connected") else if (hidden.kind == .source) @import("i18n").dtr("pearl", "Input device") else @import("i18n").dtr("pearl", "Output device"), "pearl-secondary").as(gtk.Widget));
                head.insert(labels.as(gtk.Widget), -1);
                const actions = w.column(0);
                actions.as(gtk.Widget).setHalign(.end);
                actions.as(gtk.Widget).setValign(.center);
                try self.visibilityButton(actions, @import("i18n").dtr("pearl", "Show"), try std.fmt.allocPrint(alloc, "sound/hidden:{s}/show", .{hidden.name}), hidden.name, false, hidden.label);
                head.insert(actions.as(gtk.Widget), -1);
                box.append(head.as(gtk.Widget));
            }
        }
        const apps = w.column(8);
        self.body.append(apps.as(gtk.Widget));
        apps.append(w.label(@import("i18n").dtr("pearl", "Applications"), "settings-group-heading").as(gtk.Widget));
        const list = card();
        apps.append(list.as(gtk.Widget));
        var count: usize = 0;
        for (snapshot.devices) |device| if (device.kind == .playback or device.kind == .recording) {
            try self.addRow(list, device, snapshot);
            count += 1;
        };
        if (count == 0) list.append(w.label(@import("i18n").dtr("pearl", "Applications appear here when they play or record audio."), "pearl-secondary").as(gtk.Widget));
        if (focused.len > 0) for (self.controls.items) |c| if (std.mem.eql(u8, c.id, focused.slice()) and c.widget.getVisible() != 0) {
            _ = c.widget.grabFocus();
            break;
        };
    }

    pub fn update(self: *View, snapshot: ui.Sound) void {
        const generation = std.fmt.parseInt(u64, snapshot.generation, 10) catch return;
        self.revision.set(snapshot.revision);
        self.saving = snapshot.saving;
        var hidden_hash: u64 = snapshot.hidden.len;
        for (snapshot.hidden) |hidden| {
            hidden_hash = std.hash.Wyhash.hash(hidden_hash, hidden.name);
            hidden_hash = std.hash.Wyhash.hash(hidden_hash, &.{@intFromBool(hidden.present)});
        }
        var different = !self.initialized or generation != self.generation or self.rows.items.len != snapshot.devices.len or hidden_hash != self.hidden_hash;
        self.hidden_hash = hidden_hash;
        if (!different) for (snapshot.devices) |device| {
            const row = self.find(device.kind, device.index) orelse {
                different = true;
                break;
            };
            if (row.device.is_default != device.is_default or !std.mem.eql(u8, row.device.label, device.label)) {
                different = true;
                break;
            }
        };
        if (generation != self.generation or !snapshot.ready) self.cancel();
        self.generation = generation;
        self.filling = true;
        defer self.filling = false;
        if (different) {
            self.rebuild(snapshot) catch {
                self.status.setText(@import("i18n").dtr("pearl", "Unable to display sound controls."));
                return;
            };
            self.initialized = true;
        }
        var buffer: [1024]u8 = undefined;
        const status = if (snapshot.error_message.len > 0) snapshot.error_message else if (!snapshot.ready) "Audio service unavailable. Reconnecting…" else if (snapshot.truncated) "Some audio devices could not be listed." else if (snapshot.pending) "Applying changes…" else if (snapshot.saving) @import("i18n").dtr("pearl", "Saving…") else "";
        self.status.setText(std.mem.printSentinel(&buffer, "{s}", .{status}, 0) catch "Audio unavailable");
        self.status.as(gtk.Widget).setVisible(@intFromBool(status.len > 0));
        self.body.as(gtk.Widget).setSensitive(@intFromBool(snapshot.ready));
        for (self.visibility_buttons.items) |widget| widget.setSensitive(@intFromBool(snapshot.ready and !snapshot.saving));
        for (snapshot.devices) |device| {
            const row = self.find(device.kind, device.index) orelse continue;
            row.device.volume = device.volume;
            row.device.muted = device.muted;
            row.device.target = device.target;
            row.device.writable = device.writable;
            var queued = false;
            for (self.queue.items[0..self.queue.len]) |write| if (std.meta.eql(write.key, row.key)) {
                queued = true;
                break;
            };
            if (!queued and !snapshot.pending and self.editor.live_command == null) {
                row.number.setValue(@floatFromInt(device.volume));
                row.scale.as(gtk.Range).setValue(@floatFromInt(device.volume));
                row.desired_mute = null;
            }
            for ([_]*gtk.Widget{ row.number.as(gtk.Widget), row.scale.as(gtk.Widget), row.mute.as(gtk.Widget) }) |widget| widget.setSensitive(@intFromBool(device.writable));
            row.mute.setChild(w.icon(if (targetKind(device.kind) == .source) (if (device.muted) "pearl-microphone-muted-symbolic" else "pearl-microphone-symbolic") else if (device.muted) "pearl-audio-volume-muted-symbolic" else "pearl-audio-volume-high-symbolic").as(gtk.Widget));
            const mute_name = std.mem.printSentinel(&buffer, "{s}: {s}", .{ device.label, if (device.muted) "Unmute" else "Mute" }, 0) catch "Mute";
            w.name(row.mute.as(gtk.Widget), mute_name);
            row.mute.as(gtk.Widget).setTooltipText(mute_name);
            if (device.muted) row.mute.as(gtk.Widget).addCssClass("sound-muted") else row.mute.as(gtk.Widget).removeCssClass("sound-muted");
            const hardware = device.kind == .sink or device.kind == .source;
            var route: []const u8 = "Device unavailable";
            var default: ?u32 = null;
            for (snapshot.devices) |target| if (target.kind == targetKind(device.kind)) {
                if (target.index == device.target) route = target.label;
                if (target.is_default) default = target.index;
            };
            const detail = if (hardware) (if (device.is_default) (if (device.kind == .sink) "Default output" else "Default input") else (if (device.kind == .sink) "Output device" else "Input device")) else (if (device.kind == .playback) "Output" else "Input");
            row.detail.setText(std.mem.printSentinel(&buffer, "{s}{s}{s}{s}{s}", .{ detail, if (hardware) "" else " · ", if (hardware) "" else route, if (device.muted) " · Muted" else "", if (!device.writable) " · Volume unavailable" else "" }, 0) catch "Audio");
            for (row.choices, row.targets) |item, target| mark(item, target == device.target);
            if (row.use_default) |action_binding| {
                action_binding.write.move = default;
                row.default_button.?.as(gtk.Widget).setSensitive(@intFromBool(default != null and default.? != device.target));
            }
        }
    }

    fn find(self: *View, kind: policy.Kind, index: u32) ?*Row {
        for (self.rows.items) |row| if (row.key.kind == kind and row.key.index == index) return row;
        return null;
    }

    fn enqueue(self: *View, write: policy.Write) void {
        if (self.filling) return;
        self.queue.put(write) catch {
            self.editor.error_code.set("Busy");
            return;
        };
        self.deadline = glib.getMonotonicTime() + 5_000_000;
        if (self.timer == 0) self.timer = glib.timeoutAdd(100, dispatch, self);
    }

    fn dispatch(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        if (!self.editor.online or self.editor.suspended or self.editor.state.locked or self.editor.target.page != .sound or self.editor.view != self.lease or glib.getMonotonicTime() > self.deadline) {
            self.queue.len = 0;
            self.timer = 0;
            return 0;
        }
        if (self.editor.live_command != null) return 1;
        const write = self.queue.take() orelse {
            self.timer = 0;
            return 0;
        };
        // Inventory changes can invalidate queued gestures without a reconnect.
        if (write.key.generation != self.generation or self.find(write.key.kind, write.key.index) == null) return 1;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const bytes = std.json.Stringify.valueAlloc(alloc, .{ .generation = @import("editor_protocol.zig").num(write.key.generation), .kind = write.key.kind, .device = write.key.index, .volume = write.volume, .mute = write.mute, .make_default = if (write.default) @as(?bool, true) else null, .target = write.move }, .{ .emit_null_optional_fields = false }) catch return 1;
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return 1;
        self.editor.liveAction(.@"audio.set", params) catch |err| {
            if (err == error.Busy) self.queue.put(write) catch {} else self.editor.error_code.set(@errorName(err));
            return 1;
        };
        self.editor.error_code = .{};
        return 1;
    }

    fn scaled(range: *gtk.Range, row: *Row) callconv(.c) void {
        if (row.view.filling) return;
        row.view.filling = true;
        row.number.setValue(range.getValue());
        row.view.filling = false;
        row.view.enqueue(.{ .key = row.key, .volume = @intFromFloat(range.getValue()) });
    }
    fn numbered(number: *gtk.SpinButton, row: *Row) callconv(.c) void {
        if (row.view.filling) return;
        row.view.filling = true;
        row.scale.as(gtk.Range).setValue(number.getValue());
        row.view.filling = false;
        row.view.enqueue(.{ .key = row.key, .volume = @intFromFloat(number.getValue()) });
    }
    fn muted(_: *gtk.Button, row: *Row) callconv(.c) void {
        const desired = !(row.desired_mute orelse row.device.muted);
        row.desired_mute = desired;
        row.view.enqueue(.{ .key = row.key, .mute = desired });
    }
    fn actionClicked(_: *gtk.Button, action_binding: *Action) callconv(.c) void {
        action_binding.view.enqueue(action_binding.write);
        if (action_binding.popover) |popover| popover.popdown();
    }
};

fn targetKind(kind: policy.Kind) policy.Kind {
    return if (kind == .source or kind == .recording) .source else .sink;
}
