//! Searchable emoji picker. Selecting an emoji publishes it through the shared
//! clipboard service and dismisses the popup; paste stays an action in the
//! destination application, exactly like the clipboard history pane.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const object = @import("gobject2");
const w = @import("../ui/components/widgets.zig");
const Clipboard = @import("../services/clipboard.zig").Clipboard;
const model = @import("emoji_model.zig");
const emoji_state = @import("emoji_state.zig");
const test_hooks = @import("build_options").test_hooks;
const a = std.heap.c_allocator;

fn tr(msg: [:0]const u8) [:0]const u8 {
    return @import("i18n").dtr("pearl", msg);
}

const Selection = union(enum) { recent, group: u8 };
const EmojiButton = struct { view: *View, widget: *gtk.Button, signal: c_ulong, index: usize };
const Category = struct { view: *View, widget: *gtk.ToggleButton, signal: c_ulong, selection: Selection };
const ToneButton = struct { view: *View, widget: *gtk.ToggleButton, signal: c_ulong, tone: u8 };
const tone_glyphs = [_][:0]const u8{ "\u{1F44B}", "\u{1F3FB}", "\u{1F3FC}", "\u{1F3FD}", "\u{1F3FE}", "\u{1F3FF}" };
fn toneName(t: u8) [:0]const u8 {
    return switch (t) {
        1 => tr("Light skin tone"),
        2 => tr("Medium-light skin tone"),
        3 => tr("Medium skin tone"),
        4 => tr("Medium-dark skin tone"),
        5 => tr("Dark skin tone"),
        else => tr("Default skin tone"),
    };
}
const Rect = struct { x: i32, y: i32, width: i32, height: i32 };
fn bounds(widget: *gtk.Widget, root: *gtk.Widget) ?Rect {
    const width = widget.getWidth();
    const height = widget.getHeight();
    if (width <= 0 or height <= 0) return null;
    var x: f64 = 0;
    var y: f64 = 0;
    _ = widget.translateCoordinates(root, 0, 0, &x, &y);
    return .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = width, .height = height };
}

/// Localized label for a Unicode group name; unknown future groups fall back.
/// Each label is a literal translation call so the catalog extractor sees it.
fn categoryLabel(name: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, name, "Smileys & Emotion")) return tr("Smileys & Emotion");
    if (std.mem.eql(u8, name, "People & Body")) return tr("People & Body");
    if (std.mem.eql(u8, name, "Animals & Nature")) return tr("Animals & Nature");
    if (std.mem.eql(u8, name, "Food & Drink")) return tr("Food & Drink");
    if (std.mem.eql(u8, name, "Travel & Places")) return tr("Travel & Places");
    if (std.mem.eql(u8, name, "Activities")) return tr("Activities");
    if (std.mem.eql(u8, name, "Objects")) return tr("Objects");
    if (std.mem.eql(u8, name, "Symbols")) return tr("Symbols");
    if (std.mem.eql(u8, name, "Flags")) return tr("Flags");
    return tr("Other");
}

pub const View = struct {
    clipboard: *Clipboard,
    context: *anyopaque,
    dismiss: *const fn (*anyopaque) void,
    search: *gtk.SearchEntry,
    hint: *gtk.Label,
    message: *gtk.Label,
    flow: *gtk.FlowBox,
    categories: std.ArrayList(*Category) = .empty,
    tones: std.ArrayList(*ToneButton) = .empty,
    buttons: std.ArrayList(*EmojiButton) = .empty,
    selection: Selection = .{ .group = 0 },
    tone: u8 = 0,
    query: [256]u8 = undefined,
    query_len: usize = 0,
    composing: bool = false,
    visible: [model.count]usize = undefined,
    visible_count: usize = 0,
    /// Owned by the manager so recents survive closing and reopening the popup.
    recents: *model.Recents,
    connections: [8]struct { instance: *object.Object, id: c_ulong } = undefined,
    connection_count: usize = 0,

    pub fn create(host: *gtk.Box, clipboard: *Clipboard, recents: *model.Recents, context: *anyopaque, dismiss: @FieldType(View, "dismiss")) !*View {
        const self = try a.create(View);
        const search = gtk.SearchEntry.new();
        search.setSearchDelay(0);
        search.setPlaceholderText(tr("Search emoji"));
        search.as(gtk.Widget).setName("emoji-search");
        const flow = w.flow(10);
        flow.setColumnSpacing(4);
        flow.setRowSpacing(4);
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setChild(flow.as(gtk.Widget));
        const cat_box = w.flow(10);
        cat_box.setHomogeneous(0);
        cat_box.setColumnSpacing(4);
        cat_box.setRowSpacing(4);
        self.* = .{
            .clipboard = clipboard,
            .recents = recents,
            .context = context,
            .dismiss = dismiss,
            .search = search,
            .hint = w.label("", "pearl-secondary"),
            .message = w.label("", "pearl-secondary"),
            .flow = flow,
        };
        host.append(w.label(tr("Emoji"), "pearl-card-title").as(gtk.Widget));
        const filter = w.row(8);
        search.as(gtk.Widget).setHexpand(1);
        filter.append(search.as(gtk.Widget));
        host.append(filter.as(gtk.Widget));
        host.append(cat_box.as(gtk.Widget));
        const tone_row = w.row(4);
        host.append(tone_row.as(gtk.Widget));
        host.append(scroll.as(gtk.Widget));
        host.append(self.hint.as(gtk.Widget));
        host.append(self.message.as(gtk.Widget));

        try self.addCategory(cat_box, .recent, tr("Recent"));
        for (model.groups, 0..) |group, i| try self.addCategory(cat_box, .{ .group = @intCast(i) }, categoryLabel(group));
        for (0..6) |t| try self.addTone(tone_row, @intCast(t));
        self.markTone();

        self.connect(search.as(object.Object), gtk.SearchEntry.signals.search_changed.connect(search, *View, changed, self, .{}));
        self.connect(search.as(object.Object), gtk.SearchEntry.signals.activate.connect(search, *View, entered, self, .{}));
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        self.connect(keys.as(object.Object), gtk.EventControllerKey.signals.key_pressed.connect(keys, *View, key, self, .{}));
        search.as(gtk.Widget).addController(keys.as(gtk.EventController));
        if (search.as(gtk.Editable).getDelegate()) |delegate| if (object.ext.cast(gtk.Text, delegate)) |text| {
            self.connect(text.as(object.Object), gtk.Text.signals.preedit_changed.connect(text, *View, preeditChanged, self, .{}));
        };
        self.markCategory();
        self.rebuild();
        return self;
    }

    fn connect(self: *View, instance: *object.Object, id: c_ulong) void {
        self.connections[self.connection_count] = .{ .instance = instance, .id = id };
        self.connection_count += 1;
    }

    fn addCategory(self: *View, parent: *gtk.FlowBox, selection: Selection, label: [:0]const u8) !void {
        const c = try a.create(Category);
        errdefer a.destroy(c);
        const widget = gtk.ToggleButton.newWithLabel(label);
        widget.as(gtk.Widget).addCssClass("pearl-pill");
        _ = widget.as(object.Object).refSink();
        c.* = .{ .view = self, .widget = widget, .signal = 0, .selection = selection };
        try self.categories.append(a, c);
        c.signal = gtk.Button.signals.clicked.connect(widget.as(gtk.Button), *Category, categoryClicked, c, .{});
        parent.insert(widget.as(gtk.Widget), -1);
    }

    fn addTone(self: *View, parent: *gtk.Box, tone: u8) !void {
        const t = try a.create(ToneButton);
        errdefer a.destroy(t);
        const widget = gtk.ToggleButton.newWithLabel(tone_glyphs[tone]);
        widget.as(gtk.Widget).addCssClass("pearl-tone");
        widget.as(gtk.Widget).setTooltipText(toneName(tone));
        w.name(widget.as(gtk.Widget), toneName(tone));
        _ = widget.as(object.Object).refSink();
        t.* = .{ .view = self, .widget = widget, .signal = 0, .tone = tone };
        try self.tones.append(a, t);
        t.signal = gtk.Button.signals.clicked.connect(widget.as(gtk.Button), *ToneButton, toneClicked, t, .{});
        parent.append(widget.as(gtk.Widget));
    }

    pub fn focus(self: *View) void {
        _ = self.search.as(gtk.Widget).grabFocus();
    }

    pub fn destroy(self: *View) void {
        for (self.connections[0..self.connection_count]) |connection| {
            if (object.signalHandlerIsConnected(connection.instance, connection.id) != 0) object.signalHandlerDisconnect(connection.instance, connection.id);
        }
        self.connection_count = 0;
        self.clearButtons();
        self.buttons.deinit(a);
        for (self.categories.items) |c| {
            object.signalHandlerDisconnect(c.widget.as(object.Object), c.signal);
            c.widget.as(gtk.Widget).unref();
            a.destroy(c);
        }
        self.categories.deinit(a);
        for (self.tones.items) |t| {
            object.signalHandlerDisconnect(t.widget.as(object.Object), t.signal);
            t.widget.as(gtk.Widget).unref();
            a.destroy(t);
        }
        self.tones.deinit(a);
        a.destroy(self);
    }

    fn clearButtons(self: *View) void {
        for (self.buttons.items) |b| {
            object.signalHandlerDisconnect(b.widget.as(object.Object), b.signal);
            self.flow.remove(b.widget.as(gtk.Widget));
            b.widget.as(gtk.Widget).unref();
            a.destroy(b);
        }
        self.buttons.clearRetainingCapacity();
    }

    fn categoryClicked(_: *gtk.Button, c: *Category) callconv(.c) void {
        const self = c.view;
        self.selection = c.selection;
        self.markCategory();
        self.rebuild();
    }

    fn markCategory(self: *View) void {
        for (self.categories.items) |c| {
            const active = std.meta.eql(c.selection, self.selection);
            c.widget.setActive(@intFromBool(active));
        }
    }

    fn toneClicked(_: *gtk.Button, t: *ToneButton) callconv(.c) void {
        const self = t.view;
        self.tone = t.tone;
        self.markTone();
        self.rebuild();
    }

    fn markTone(self: *View) void {
        for (self.tones.items) |t| t.widget.setActive(@intFromBool(t.tone == self.tone));
    }

    fn changed(_: *gtk.SearchEntry, self: *View) callconv(.c) void {
        const text = std.mem.span(self.search.as(gtk.Editable).getText());
        self.query_len = model.lowerAscii(&self.query, text).len;
        self.rebuild();
    }

    fn preeditChanged(_: *gtk.Text, preedit: [*:0]u8, self: *View) callconv(.c) void {
        self.composing = preedit[0] != 0;
    }

    fn entered(_: *gtk.SearchEntry, self: *View) callconv(.c) void {
        self.activate(0);
    }

    /// Escape stays with the surface-level controller that dismisses the popup.
    fn key(_: *gtk.EventControllerKey, value: c_uint, _: c_uint, _: gdk.ModifierType, self: *View) callconv(.c) c_int {
        if (value != 0xff54) return 0; // Down moves focus into the grid.
        if (self.flow.getChildAtIndex(0)) |child| {
            if (child.getChild()) |button| {
                _ = button.grabFocus();
                return 1;
            }
        }
        return 0;
    }

    fn clicked(_: *gtk.Button, b: *EmojiButton) callconv(.c) void {
        b.view.activateIndex(b.index);
    }

    fn activate(self: *View, position: usize) void {
        if (self.composing) return;
        if (position >= self.visible_count) return;
        self.activateIndex(self.visible[position]);
    }

    fn activateIndex(self: *View, index: usize) void {
        const entry = model.entries[index];
        self.clipboard.copyText(entry.sequence) catch |err| {
            self.message.setText(if (err == error.Locked) tr("Clipboard is locked") else tr("Copy unavailable. Try again."));
            return;
        };
        self.recents.promote(index);
        emoji_state.save(self.recents);
        self.dismiss(self.context);
    }

    fn rebuild(self: *View) void {
        self.clearButtons();
        self.message.setText("");
        if (self.query_len > 0) {
            self.visible_count = model.filter(null, self.query[0..self.query_len], &self.visible);
        } else switch (self.selection) {
            .recent => {
                const recent = self.recents.slice();
                @memcpy(self.visible[0..recent.len], recent);
                self.visible_count = recent.len;
            },
            .group => |g| self.visible_count = model.browse(g, self.tone, &self.visible),
        }
        for (self.visible[0..self.visible_count]) |index| self.addButton(index) catch {};
        self.hint.setText(if (self.selection == .recent and self.query_len == 0) tr("Emoji you copy will appear here") else tr("No matching emoji"));
        self.hint.as(gtk.Widget).setVisible(@intFromBool(self.visible_count == 0));
    }

    fn addButton(self: *View, index: usize) !void {
        const b = try a.create(EmojiButton);
        errdefer a.destroy(b);
        const entry = model.entries[index];
        const widget = gtk.Button.newWithLabel(entry.sequence);
        widget.as(gtk.Widget).addCssClass("pearl-emoji");
        widget.as(gtk.Widget).setTooltipText(entry.name);
        w.name(widget.as(gtk.Widget), entry.name);
        _ = widget.as(object.Object).refSink();
        b.* = .{ .view = self, .widget = widget, .signal = 0, .index = index };
        try self.buttons.append(a, b);
        b.signal = gtk.Button.signals.clicked.connect(widget, *EmojiButton, clicked, b, .{});
        self.flow.insert(widget.as(gtk.Widget), -1);
    }

    /// Compiled only when called by the private integration control hook.
    pub fn testReport(self: *View, alloc: std.mem.Allocator, root: *gtk.Widget) ![]const u8 {
        if (!test_hooks) unreachable;
        const Probe = struct { sequence: []const u8, name: []const u8, rect: ?Rect };
        var probes: std.ArrayList(Probe) = .empty;
        // The control reply is frame-bounded; report a prefix and the true count.
        const report_limit = 32;
        for (self.buttons.items[0..@min(self.buttons.items.len, report_limit)]) |b| {
            const entry = model.entries[b.index];
            try probes.append(alloc, .{ .sequence = entry.sequence, .name = entry.name, .rect = bounds(b.widget.as(gtk.Widget), root) });
        }
        const CatProbe = struct { selection: []const u8, active: bool, rect: ?Rect };
        var cats: std.ArrayList(CatProbe) = .empty;
        for (self.categories.items) |c| {
            try cats.append(alloc, .{
                .selection = switch (c.selection) {
                    .recent => "recent",
                    .group => |g| model.groups[g],
                },
                .active = std.meta.eql(c.selection, self.selection),
                .rect = bounds(c.widget.as(gtk.Widget), root),
            });
        }
        const ToneProbe = struct { tone: u8, active: bool, rect: ?Rect };
        var tone_probes: std.ArrayList(ToneProbe) = .empty;
        for (self.tones.items) |t| {
            try tone_probes.append(alloc, .{ .tone = t.tone, .active = t.tone == self.tone, .rect = bounds(t.widget.as(gtk.Widget), root) });
        }
        return std.json.Stringify.valueAlloc(alloc, .{
            .categories = cats.items,
            .tones = tone_probes.items,
            .tone = self.tone,
            .query = self.query[0..self.query_len],
            .selection = switch (self.selection) {
                .recent => "recent",
                .group => |g| model.groups[g],
            },
            .message = std.mem.span(self.message.getText()),
            .hint_visible = self.hint.as(gtk.Widget).getVisible() != 0,
            .count = self.visible_count,
            .entries = probes.items,
        }, .{});
    }
};
