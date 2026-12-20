//! Bar/dock forms share the existing Pearl draft coordinator.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const object = @import("gobject2");
const model = @import("../config/preferences.zig");
const w = @import("libpearl").widgets;
const Editor = @import("editor.zig").Editor;
const a = std.heap.c_allocator;
const form = @import("bar_dock_fields.zig");
const Spec = form.Spec;
const bar_fields = form.fields;
const Field = struct { view: *View, spec: Spec, widget: *gtk.Widget, signal: c_ulong, slider: ?*gtk.Scale = null, lock: ?*gtk.Widget = null };
/// One "show the bar here" switch per connected display. The connector names
/// come from GDK, so this works on any Wayland compositor.
const DisplayField = struct { view: *View, connector: [:0]u8, widget: *gtk.Switch, signal: c_ulong };
pub const View = struct {
    editor: *Editor,
    host: *gtk.Box,
    fields: []Field,
    displays: []DisplayField = &.{},
    filling: bool = false,
    editing: bool = false,
    own_invalid: ?[64]u8 = null,
    presets: ?*@import("presets_view.zig").View = null,
    notice: *gtk.Label = undefined,
    bar: ?*@import("bar_view.zig").View = null,
    launchers: ?*@import("application_launchers_view.zig").View = null,
    pub fn create(host: *gtk.Box, editor: *Editor, context: *anyopaque, invalidate: *const fn (*anyopaque, @import("../desktop/settings_navigation.zig").Route) void) !*View {
        const self = try a.create(View);
        const specs: []const Spec = &bar_fields;
        self.* = .{ .editor = editor, .host = host, .fields = try a.alloc(Field, specs.len) };
        var card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        host.append(card.as(gtk.Widget));
        self.notice = w.label("", "pearl-secondary");
        self.notice.setWrap(1);
        self.notice.as(gtk.Widget).setVisible(0);
        card.append(self.notice.as(gtk.Widget));
        for (specs, self.fields) |spec, *field| {
            const dock_start = std.mem.eql(u8, spec.path, "dock.enabled");
            if (dock_start or std.mem.eql(u8, spec.path, "popup.dismiss_outside")) {
                if (dock_start) self.bar = try @import("bar_view.zig").View.create(host, editor, context, invalidate);
                const title: [:0]const u8 = if (dock_start) "Dock" else "Flyouts";
                const expander_section = w.disclosure(title, null);
                const expander = expander_section.expander;
                card = w.column(0);
                card.as(gtk.Widget).addCssClass("settings-card");
                expander.setChild(card.as(gtk.Widget));
                w.appendStacked(host, expander.as(gtk.Widget));
            }
            const widget = switch (spec.kind) {
                .text => blk: {
                    const entry = gtk.Entry.new();
                    entry.setMaxLength(512);
                    entry.as(gtk.Editable).setWidthChars(16);
                    break :blk entry.as(gtk.Widget);
                },
                .number, .percent => gtk.SpinButton.newWithRange(spec.min, spec.max, 1).as(gtk.Widget),
                .toggle => gtk.Switch.new().as(gtk.Widget),
                .choice => blk: {
                    var names: [8]?[*:0]const u8 = @splat(null);
                    for (spec.choices, 0..) |choice, i| names[i] = choiceLabel(choice);
                    if (std.mem.eql(u8, spec.path, "bar.mode") or std.mem.eql(u8, spec.path, "dock.mode")) names[0] = @import("i18n").dtr("pearl", "Always visible");
                    break :blk gtk.DropDown.newFromStrings(@ptrCast(&names)).as(gtk.Widget);
                },
            };
            const description: ?[:0]const u8 = if (std.mem.eql(u8, spec.path, "bar.mode"))
                @import("i18n").dtr("pearl", "Autohide reveals the bar at the screen edge. Display overrides in Advanced take priority.")
            else if (std.mem.eql(u8, spec.path, "bar.background_opacity.mode"))
                @import("i18n").dtr("pearl", "Automatic follows the theme and blur. Custom sets only the bar background.")
            else
                null;
            // Percentages are edited with one slider; the spin button stays as
            // the value holder the draft code reads, hidden beside it.
            const control = if (spec.kind == .percent) w.row(12) else null;
            _ = w.formLine(card, spec.label, description, if (control) |box| box.as(gtk.Widget) else widget);
            if (control == null) w.name(widget, spec.label);
            if (std.mem.eql(u8, spec.path, "bar.mode")) {
                // Presets sit directly above the per-display switches.
                self.presets = try @import("presets_view.zig").View.create(host, editor);
                try self.buildDisplays();
            }
            field.* = .{ .view = self, .spec = spec, .widget = widget, .signal = 0 };
            if (spec.kind == .percent) {
                const dock_slider = std.mem.eql(u8, spec.path, "dock.background_opacity.percent");
                const box = control.?;
                const slider = gtk.Scale.new(.horizontal, object.ext.cast(gtk.SpinButton, widget).?.getAdjustment());
                slider.setDrawValue(1);
                slider.setValuePos(.right);
                slider.setDigits(0);
                slider.as(gtk.Widget).setSizeRequest(220, -1);
                w.name(slider.as(gtk.Widget), spec.label);
                box.append(slider.as(gtk.Widget));
                const holder = w.row(0);
                holder.as(gtk.Widget).setVisible(0);
                holder.append(widget);
                box.append(holder.as(gtk.Widget));
                if (dock_slider) {
                    const lock = w.label(@import("i18n").dtr("pearl", "Locked to bar"), "pearl-secondary");
                    lock.as(gtk.Widget).setValign(.center);
                    box.append(lock.as(gtk.Widget));
                    field.lock = lock.as(gtk.Widget);
                }
                field.slider = slider;
            }
            field.signal = switch (spec.kind) {
                .text => gtk.Editable.signals.changed.connect(object.ext.cast(gtk.Entry, widget).?.as(gtk.Editable), *Field, textChanged, field, .{}),
                .number, .percent => gtk.SpinButton.signals.value_changed.connect(object.ext.cast(gtk.SpinButton, widget).?, *Field, numberChanged, field, .{}),
                .toggle => object.Object.signals.notify.connect(widget.as(object.Object), *Field, changed, field, .{ .detail = "active" }),
                .choice => object.Object.signals.notify.connect(widget.as(object.Object), *Field, changed, field, .{ .detail = "selected" }),
            };
        }
        self.launchers = try @import("application_launchers_view.zig").View.create(host, editor);
        self.update();
        return self;
    }
    fn buildDisplays(self: *View) !void {
        var connectors: std.ArrayList([:0]const u8) = .empty;
        defer {
            for (connectors.items) |connector| a.free(connector);
            connectors.deinit(a);
        }
        const display = self.host.as(gtk.Widget).getDisplay();
        const monitors = display.getMonitors();
        outer: for (0..monitors.getNItems()) |i| {
            const item = monitors.getItem(@intCast(i)) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer monitor.unref();
            if (monitor.isValid() == 0) continue;
            const name = monitor.getConnector() orelse continue;
            for (connectors.items) |previous| if (std.mem.eql(u8, previous, std.mem.span(name))) continue :outer;
            try connectors.append(a, try a.dupeSentinel(u8, std.mem.span(name), 0));
        }
        if (connectors.items.len == 0) return;
        // Collapsed like the Dock and Flyouts sections; the bar fields card
        // stays compact when the user has nothing to switch off.
        const expander_section = w.disclosure(@import("i18n").dtr("pearl", "Bar displays"), null);
        const expander = expander_section.expander;
        const body = w.column(0);
        body.as(gtk.Widget).addCssClass("settings-card");
        expander.setChild(body.as(gtk.Widget));
        const hint = w.label(@import("i18n").dtr("pearl", "Switch the bar off on displays you do not want it on. One display always keeps its bar."), "pearl-secondary");
        hint.setWrap(1);
        body.append(hint.as(gtk.Widget));
        var list: std.ArrayList(DisplayField) = .empty;
        errdefer {
            for (list.items) |field| object.signalHandlerDisconnect(field.widget.as(object.Object), field.signal);
            list.deinit(a);
        }
        for (connectors.items) |name| {
            const row = w.flow(2);
            row.setHomogeneous(0);
            row.as(gtk.Widget).addCssClass("settings-form-row");
            const title = w.label(try std.fmt.allocPrintSentinel(a, "{s} {s}", .{ @import("i18n").dtr("pearl", "Show bar on"), name }, 0), "settings-row-title");
            row.insert(title.as(gtk.Widget), -1);
            const toggle = gtk.Switch.new();
            toggle.as(gtk.Widget).setHalign(.end);
            toggle.as(gtk.Widget).setValign(.center);
            w.name(toggle.as(gtk.Widget), title.getText());
            row.insert(toggle.as(gtk.Widget), -1);
            body.append(row.as(gtk.Widget));
            const connector = try a.dupeSentinel(u8, name, 0);
            errdefer a.free(connector);
            const field = try list.addOne(a);
            field.* = .{ .view = self, .connector = connector, .widget = toggle, .signal = 0 };
            field.signal = object.Object.signals.notify.connect(toggle.as(gtk.Widget).as(object.Object), *DisplayField, displayChanged, field, .{ .detail = "active" });
        }
        w.appendStacked(self.host, expander.as(gtk.Widget));
        self.displays = try list.toOwnedSlice(a);
    }
    fn displayChanged(_: *object.Object, _: *object.ParamSpec, field: *DisplayField) callconv(.c) void {
        field.view.saveDisplay(field);
    }
    fn saveDisplay(self: *View, field: *DisplayField) void {
        if (self.filling or self.editing or !self.editor.editable()) return;
        self.editing = true;
        defer {
            self.editing = false;
            self.update();
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const text = patchBarDisplay(alloc, self.editor.text(), field.connector, field.widget.getActive() != 0, self.own_invalid) catch |err| {
            self.editor.error_code.set(@errorName(err));
            return;
        };
        const previous = self.own_invalid;
        self.own_invalid = @import("editor_protocol.zig").digest(text);
        self.editor.edit(text) catch |err| {
            self.own_invalid = previous;
            self.editor.error_code.set(@errorName(err));
        };
    }
    pub fn destroy(self: *View) void {
        if (self.launchers) |view| view.destroy();
        if (self.bar) |bar| bar.destroy();
        if (self.presets) |picker| picker.destroy();
        for (self.fields) |field| object.signalHandlerDisconnect(field.widget.as(object.Object), field.signal);
        for (self.displays) |field| {
            object.signalHandlerDisconnect(field.widget.as(object.Object), field.signal);
            a.free(field.connector);
        }
        a.free(self.displays);
        a.free(self.fields);
        a.destroy(self);
    }
    pub fn update(self: *View) void {
        if (self.launchers) |view| view.update();
        if (self.bar) |bar| bar.update();
        if (self.presets) |picker| picker.update();
        if (self.editing) return;
        self.filling = true;
        defer self.filling = false;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const document = formDocument(alloc, self.editor.text(), self.own_invalid) catch {
            for (self.fields) |field| {
                field.widget.setSensitive(0);
                if (field.slider) |slider| slider.as(gtk.Widget).setSensitive(0);
            }
            for (self.displays) |field| field.widget.as(gtk.Widget).setSensitive(0);
            self.notice.as(gtk.Widget).setVisible(0);
            return;
        };
        for (self.fields) |field| field.widget.setSensitive(@intFromBool(self.editor.editable()));
        for (self.fields) |field| {
            const value = lookup(document, field.spec.path) orelse continue;
            if (field.slider) |slider| {
                const usable = if (std.mem.eql(u8, field.spec.path, "dock.background_opacity.percent")) blk: {
                    // The dock owns its opacity only while bar sync is off.
                    const sync = lookup(document, "dock.opacity_sync");
                    const own = sync != null and sync.? == .bool and !sync.?.bool;
                    field.widget.setVisible(@intFromBool(own));
                    if (field.lock) |lock| lock.setVisible(@intFromBool(!own));
                    slider.as(gtk.Widget).setVisible(@intFromBool(own));
                    break :blk own;
                } else blk: {
                    const mode = lookup(document, "bar.background_opacity.mode");
                    break :blk mode != null and mode.? == .string and std.mem.eql(u8, mode.?.string, "custom");
                };
                const sensitive = @intFromBool(usable and self.editor.editable());
                field.widget.setSensitive(sensitive);
                slider.as(gtk.Widget).setSensitive(sensitive);
            }
            // Acknowledgments must not reset the cursor in an active entry.
            if (field.spec.kind != .percent and (field.widget.hasFocus() != 0 or (field.widget.getRoot() != null and field.spec.kind == .text and field.widget.getFocusChild() != null))) continue;
            switch (field.spec.kind) {
                .text => object.ext.cast(gtk.Entry, field.widget).?.as(gtk.Editable).setText(alloc.dupeSentinel(u8, value.string, 0) catch continue),
                .number => object.ext.cast(gtk.SpinButton, field.widget).?.setValue(@floatFromInt(value.integer)),
                .percent => {
                    const spin = object.ext.cast(gtk.SpinButton, field.widget).?;
                    if (spin.getValueAsInt() != value.integer) spin.setValue(@floatFromInt(value.integer));
                },
                .toggle => object.ext.cast(gtk.Switch, field.widget).?.setActive(@intFromBool(value.bool)),
                .choice => for (field.spec.choices, 0..) |choice, i| {
                    if (std.mem.eql(u8, choice, value.string)) object.ext.cast(gtk.DropDown, field.widget).?.setSelected(@intCast(i));
                },
            }
        }
        var shown: usize = 0;
        for (self.displays) |field| {
            if (!barHiddenIn(document, field.connector)) shown += 1;
        }
        for (self.displays) |field| {
            const hidden = barHiddenIn(document, field.connector);
            // The last display showing a bar cannot be switched off.
            field.widget.as(gtk.Widget).setSensitive(@intFromBool(self.editor.editable() and (hidden or shown > 1)));
            field.widget.setActive(@intFromBool(!hidden));
        }
        // Make override shadowing and pending drafts visible: a control showing
        // "off" here must not silently disagree with the bar on another display.
        var overridden = std.array_list.Managed([]const u8).init(alloc);
        defer overridden.deinit();
        for (self.displays) |field| {
            if (outputBarOverride(document, field.connector)) overridden.append(field.connector) catch {};
        }
        if (overridden.items.len > 0) {
            const list = std.mem.join(alloc, ", ", overridden.items) catch "";
            const text = @import("i18n").fmtAlloc(alloc, "Display overrides replace these defaults on: {s}. Edit or remove them in Advanced.", .{list}) catch "";
            self.notice.setText(text);
            self.notice.as(gtk.Widget).setVisible(1);
        } else if (self.editor.state.dirty or self.editor.local != null) {
            self.notice.setText(@import("i18n").dtr("pearl", "Changes are retained as a draft. Use Apply & save to make them active."));
            self.notice.as(gtk.Widget).setVisible(1);
        } else self.notice.as(gtk.Widget).setVisible(0);
    }
    fn save(field: *Field) void {
        const self = field.view;
        if (self.filling or !self.editor.editable()) return;
        self.editing = true;
        defer {
            self.editing = false;
            self.update();
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const value: std.json.Value = switch (field.spec.kind) {
            .text => .{ .string = std.mem.span(object.ext.cast(gtk.Entry, field.widget).?.as(gtk.Editable).getText()) },
            .number, .percent => .{ .integer = object.ext.cast(gtk.SpinButton, field.widget).?.getValueAsInt() },
            .toggle => .{ .bool = object.ext.cast(gtk.Switch, field.widget).?.getActive() != 0 },
            .choice => .{ .string = field.spec.choices[object.ext.cast(gtk.DropDown, field.widget).?.getSelected()] },
        };
        const text = patch(alloc, self.editor.text(), field.spec.path, value, self.own_invalid) catch |err| {
            self.editor.error_code.set(@errorName(err));
            return;
        };
        const previous = self.own_invalid;
        self.own_invalid = @import("editor_protocol.zig").digest(text);
        self.editor.edit(text) catch |err| {
            self.own_invalid = previous;
            self.editor.error_code.set(@errorName(err));
        };
    }
    fn changed(_: *object.Object, _: *object.ParamSpec, field: *Field) callconv(.c) void {
        save(field);
    }
    fn textChanged(_: *gtk.Editable, field: *Field) callconv(.c) void {
        save(field);
    }
    fn numberChanged(_: *gtk.SpinButton, field: *Field) callconv(.c) void {
        save(field);
    }
};
fn lookup(document: std.json.Value, path: []const u8) ?std.json.Value {
    var value = document;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| value = if (value == .object) value.object.get(part) orelse return null else return null;
    return value;
}
/// True when `connector` has an explicit per-output bar override object, which
/// replaces the global bar defaults shown on this page.
fn outputBarOverride(document: std.json.Value, connector: []const u8) bool {
    const outputs = lookup(document, "outputs") orelse return false;
    if (outputs != .array) return false;
    for (outputs.array.items) |entry| {
        if (entry != .object) continue;
        const conn = entry.object.get("connector") orelse continue;
        if (conn != .string or !std.mem.eql(u8, conn.string, connector)) continue;
        const bar = entry.object.get("bar") orelse return false;
        return bar == .object;
    }
    return false;
}
fn barHiddenIn(document: std.json.Value, connector: []const u8) bool {
    const value = lookup(document, "bar_hidden_outputs") orelse return false;
    if (value != .array) return false;
    for (value.array.items) |entry| if (entry == .string and std.mem.eql(u8, entry.string, connector)) return true;
    return false;
}
fn patchBarDisplay(alloc: std.mem.Allocator, text: []const u8, connector: []const u8, shown: bool, own: ?[64]u8) ![]const u8 {
    var document = try formDocument(alloc, text, own);
    var hidden = std.json.Array.init(alloc);
    if (lookup(document, "bar_hidden_outputs")) |value| if (value == .array) for (value.array.items) |entry| {
        if (entry == .string and std.mem.eql(u8, entry.string, connector)) continue;
        try hidden.append(entry);
    };
    if (!shown) try hidden.append(.{ .string = connector });
    try document.object.put(alloc, "bar_hidden_outputs", .{ .array = hidden });
    const result = try std.json.Stringify.valueAlloc(alloc, document, .{ .whitespace = .indent_2 });
    _ = try model.parse(alloc, result);
    return result;
}
fn formDocument(alloc: std.mem.Allocator, text: []const u8, own: ?[64]u8) !std.json.Value {
    if (own) |hash| if (std.mem.eql(u8, &hash, &@import("editor_protocol.zig").digest(text)))
        return std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{});
    const prefs = try model.parse(alloc, text);
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, try std.json.Stringify.valueAlloc(alloc, prefs, .{}), .{});
}
fn patch(alloc: std.mem.Allocator, text: []const u8, path: []const u8, value: std.json.Value, own: ?[64]u8) ![]const u8 {
    var document = try formDocument(alloc, text, own);
    var current = &document;
    var parts = std.mem.splitScalar(u8, path, '.');
    var part = parts.next().?;
    while (parts.next()) |next| {
        current = current.object.getPtr(part) orelse return error.InvalidField;
        part = next;
    }
    try current.object.put(alloc, part, value);
    // Editing a setting a preset owns makes the layout the user's own again.
    if (std.mem.startsWith(u8, path, "bar.") or std.mem.startsWith(u8, path, "dock."))
        try document.object.put(alloc, "bar_dock_preset", .{ .string = "" });
    return std.json.Stringify.valueAlloc(alloc, document, .{ .whitespace = .indent_2 });
}

/// Display names for stored choice values; the stored value stays lowercase.
fn choiceLabel(choice: [:0]const u8) [*:0]const u8 {
    const i18n = @import("i18n");
    const pairs = .{
        .{ "top", i18n.mark("Top") },                    .{ "bottom", i18n.mark("Bottom") },
        .{ "left", i18n.mark("Left") },                  .{ "right", i18n.mark("Right") },
        .{ "always", i18n.mark("Always") },              .{ "autohide", i18n.mark("Autohide") },
        .{ "intelligent", i18n.mark("Intelligent") },    .{ "automatic", i18n.mark("Automatic") },
        .{ "custom", i18n.mark("Custom") },              .{ "anchored", i18n.mark("Anchored") },
        .{ "centered", i18n.mark("Centered") },          .{ "button", i18n.mark("At launcher button") },
        .{ "window", i18n.mark("Near focused window") },
    };
    inline for (pairs) |pair| if (std.mem.eql(u8, choice, pair[0])) return i18n.tr(pair[1]);
    return choice;
}
