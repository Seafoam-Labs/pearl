//! Onscreen keyboard tray: pages, weighted key grid, shift/Caps latching and
//! long-press accents. View only — the manager owns the layer surface and the
//! virtual-keyboard injector; every key press leaves through `Deps`.
//!
//! The tray never takes keyboard focus (layer-shell keyboard mode none), so
//! all interaction is pointer/touch. Rebuilds are deferred to an idle source
//! so a key never destroys its own widget inside its click emission.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const glib = @import("glib2");
const w = @import("libpearl").widgets;
const layout = @import("../../desktop/osk_layout.zig");
const osk_policy = @import("osk_policy.zig");
const emoji_model = @import("../../desktop/emoji_model.zig");
const tr = @import("../../desktop/text.zig").tr;
const a = std.heap.c_allocator;

pub const Deps = struct {
    context: ?*anyopaque = null,
    tap: *const fn (?*anyopaque, u32) void,
    set_modifiers: *const fn (?*anyopaque, u32) void,
    hide: *const fn (?*anyopaque) void,
    settings: *const fn (?*anyopaque) void,
    layout_next: *const fn (?*anyopaque) void,
};

const KeyCtx = struct {
    view: *View,
    key: layout.Key,
    widget: *gtk.Widget,
    held: bool = false,
};

const repeat_delay_ms: c_uint = 400;
const repeat_rate_ms: c_uint = 25;
const emoji_columns: c_uint = 12;
const emoji_limit = 72;
const accent_height: i32 = 56;
/// Sentinel fallback for label allocation failure (empty key label).
var empty_buf: [1:0]u8 = .{0};
var empty_z: [:0]u8 = &empty_buf;

pub const View = struct {
    root: *gtk.Box,
    overlay: *gtk.Overlay,
    head: *gtk.Box,
    layout_button: *gtk.Button,
    layout_label: *gtk.Label,
    pages: *gtk.Box,
    accent: ?*gtk.Box = null,
    accent_key: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    /// Per-rebuild storage (key contexts, labels); reset on every rebuild so
    /// typing never grows the allocation without bound.
    key_arena: std.heap.ArenaAllocator,
    deps: Deps,
    config: osk_policy.Config,
    layout_id: []const u8,
    page: layout.Page = .letters,
    emoji_category: u8 = 0,
    shift: layout.Shift = .{},
    mods: u32 = 0,
    rebuild_source: c_uint = 0,
    repeat_delay: c_uint = 0,
    repeat_rate: c_uint = 0,

    pub fn create(parent: *gtk.Box, deps: Deps, config: osk_policy.Config, layout_id: []const u8) !*View {
        const self = try a.create(View);
        errdefer a.destroy(self);
        self.* = .{
            .root = gtk.Box.new(.vertical, 0),
            .overlay = gtk.Overlay.new(),
            .head = gtk.Box.new(.horizontal, 6),
            .layout_button = gtk.Button.new(),
            .layout_label = gtk.Label.new(""),
            .pages = gtk.Box.new(.vertical, 6),
            .arena = std.heap.ArenaAllocator.init(a),
            .key_arena = std.heap.ArenaAllocator.init(a),
            .deps = deps,
            .config = config,
            .layout_id = "",
        };
        self.root.as(gtk.Widget).addCssClass("osk-panel");
        self.overlay.setChild(self.root.as(gtk.Widget));
        parent.append(self.overlay.as(gtk.Widget));

        self.head.as(gtk.Widget).addCssClass("osk-head");
        self.layout_button.as(gtk.Widget).addCssClass("osk-layout");
        self.layout_button.setChild(self.layout_label.as(gtk.Widget));
        self.layout_button.as(gtk.Widget).setTooltipText(tr("Switch keyboard layout"));
        w.name(self.layout_button.as(gtk.Widget), tr("Switch keyboard layout"));
        _ = gtk.Button.signals.clicked.connect(self.layout_button, *View, layoutClicked, self, .{});
        self.head.append(self.layout_button.as(gtk.Widget));
        const grow = gtk.Box.new(.horizontal, 0);
        grow.as(gtk.Widget).setHexpand(1);
        self.head.append(grow.as(gtk.Widget));
        const prefs = w.iconButton("pearl-emblem-system-symbolic", tr("Onscreen keyboard settings"));
        _ = gtk.Button.signals.clicked.connect(prefs, *View, settingsClicked, self, .{});
        self.head.append(prefs.as(gtk.Widget));
        const hide = w.iconButton("pearl-keyboard-hide-symbolic", tr("Hide keyboard"));
        _ = gtk.Button.signals.clicked.connect(hide, *View, hideClicked, self, .{});
        self.head.append(hide.as(gtk.Widget));
        self.root.append(self.head.as(gtk.Widget));
        self.root.append(self.pages.as(gtk.Widget));

        self.setLayout(layout_id);
        self.configure(config, layout_id);
        return self;
    }

    pub fn destroy(self: *View) void {
        // Release held modifiers so physical typing is never left modified.
        self.deps.set_modifiers(self.deps.context, 0);
        self.cancelTimers();
        if (self.rebuild_source != 0) _ = glib.Source.remove(self.rebuild_source);
        self.rebuild_source = 0;
        self.closeAccents();
        self.arena.deinit();
        self.key_arena.deinit();
        a.destroy(self);
    }

    fn cancelTimers(self: *View) void {
        if (self.repeat_delay != 0) _ = glib.Source.remove(self.repeat_delay);
        if (self.repeat_rate != 0) _ = glib.Source.remove(self.repeat_rate);
        self.repeat_delay = 0;
        self.repeat_rate = 0;
    }

    pub fn configure(self: *View, config: osk_policy.Config, layout_id: []const u8) void {
        self.config = config;
        if (config.size == .compact) self.root.as(gtk.Widget).addCssClass("osk-compact") else self.root.as(gtk.Widget).removeCssClass("osk-compact");
        self.setLayout(layout_id);
        self.requestRebuild();
    }

    pub fn setLayout(self: *View, layout_id: []const u8) void {
        const found = layout.find(layout_id) orelse layout.find("us").?;
        if (std.mem.eql(u8, self.layout_id, found.id)) return;
        const owned = self.arena.allocator().dupe(u8, found.id) catch return;
        self.layout_id = owned;
        const name_z = self.arena.allocator().dupeSentinel(u8, found.name, 0) catch return;
        self.layout_label.setText(name_z.ptr);
        self.requestRebuild();
    }

    pub fn setPage(self: *View, page: layout.Page) void {
        if (self.page == page) return;
        self.page = page;
        self.requestRebuild();
    }

    pub fn modifiers(self: *const View) u32 {
        return self.mods;
    }

    fn requestRebuild(self: *View) void {
        if (self.rebuild_source == 0) self.rebuild_source = glib.idleAdd(rebuildIdle, self);
    }

    fn rebuildIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        self.rebuild_source = 0;
        self.rebuild();
        return 0;
    }

    fn rebuild(self: *View) void {
        self.cancelTimers();
        self.closeAccents();
        _ = self.key_arena.reset(.retain_capacity);
        var child = self.pages.as(gtk.Widget).getFirstChild();
        while (child) |widget| {
            const next = widget.getNextSibling();
            self.pages.remove(widget);
            child = next;
        }
        const current = layout.find(self.layout_id) orelse layout.find("us").?;
        if (self.page == .emoji) {
            self.buildEmoji();
        } else {
            const grid = gtk.Grid.new();
            grid.setColumnHomogeneous(1);
            grid.setColumnSpacing(osk_policy.gap);
            grid.setRowSpacing(osk_policy.gap);
            grid.as(gtk.Widget).setHexpand(1);
            var row_index: c_int = 0;
            if (self.page == .letters and self.config.number_row) {
                self.attachRow(grid, layout.numberRow(), row_index);
                row_index += 1;
            }
            for (layout.rows(self.page, current)) |row| {
                self.attachRow(grid, row, row_index);
                row_index += 1;
            }
            self.pages.append(grid.as(gtk.Widget));
        }
        self.announceState();
    }

    fn attachRow(self: *View, grid: *gtk.Grid, row: layout.Row, row_index: c_int) void {
        var column: c_int = 0;
        for (row) |key| {
            const span: c_int = @max(1, @as(c_int, @intFromFloat(@round(key.weight * 10))));
            defer column += span;
            if (key.id.len == 0) continue;
            const button = self.makeKey(key);
            grid.attach(button.as(gtk.Widget), column, row_index, span, 1);
        }
    }

    fn makeKey(self: *View, key: layout.Key) *gtk.Button {
        const alloc = self.key_arena.allocator();
        const upper = self.shift.upper();
        const toggle: ?*gtk.ToggleButton = if (key.kind == .modifier) gtk.ToggleButton.new() else null;
        const button: *gtk.Button = if (toggle) |t| t.as(gtk.Button) else gtk.Button.new();
        const widget = button.as(gtk.Widget);
        const ctx = alloc.create(KeyCtx) catch unreachable;
        ctx.* = .{ .view = self, .key = key, .widget = widget };
        widget.addCssClass("osk-key");
        widget.setHexpand(1);
        const label_text: []const u8 = switch (key.kind) {
            .letter => if (upper) upperLabel(alloc, key.id) else key.id,
            .space => tr("space"),
            .page => if (std.mem.eql(u8, key.id, "sym")) "?123" else "ABC",
            .modifier => if (std.mem.eql(u8, key.id, "shift")) "" else modifierText(key.id),
            .function => functionText(key.id),
            else => "",
        };
        const icon_name: ?[*:0]const u8 = switch (key.kind) {
            .modifier => if (std.mem.eql(u8, key.id, "shift")) "pearl-keyboard-shift-symbolic" else null,
            .enter => "pearl-keyboard-enter-symbolic",
            .emoji => "pearl-face-smile-symbolic",
            .function => if (std.mem.eql(u8, key.id, "back")) "pearl-keyboard-backspace-symbolic" else null,
            else => null,
        };
        if (icon_name) |name| {
            button.setChild(w.icon(name).as(gtk.Widget));
        } else {
            const label_z = alloc.dupeSentinel(u8, label_text, 0) catch empty_z;
            button.setLabel(label_z.ptr);
        }
        switch (key.kind) {
            .function => widget.addCssClass("osk-fn"),
            .enter => widget.addCssClass("osk-enter"),
            .space => widget.addCssClass("osk-space"),
            .modifier => widget.addCssClass("osk-mod"),
            else => {},
        }
        if (toggle) |t| {
            const active = if (std.mem.eql(u8, key.id, "shift")) self.shift.latched() else (self.mods & layout.modifierBit(key.id)) != 0;
            t.setActive(@intFromBool(active));
            if (std.mem.eql(u8, key.id, "shift") and self.shift.state == .caps) widget.addCssClass("osk-caps");
        }
        const accessible: [*:0]const u8 = switch (key.kind) {
            .letter => (alloc.dupeSentinel(u8, label_text, 0) catch empty_z).ptr,
            .space => tr("Space"),
            .enter => tr("Enter"),
            .modifier => if (std.mem.eql(u8, key.id, "shift")) tr("Shift") else modifierName(key.id),
            .page => if (std.mem.eql(u8, key.id, "sym")) tr("Symbols and numbers") else tr("Letters"),
            .emoji => tr("Emoji"),
            .function => functionLabel(key.id),
        };
        w.name(widget, accessible);
        widget.setTooltipText(accessible);
        _ = gtk.Button.signals.clicked.connect(button, *KeyCtx, keyClicked, ctx, .{});
        if (std.mem.eql(u8, key.id, "back")) {
            const click = gtk.GestureClick.new();
            click.as(gtk.EventController).setPropagationPhase(.capture);
            _ = gtk.GestureClick.signals.pressed.connect(click, *KeyCtx, backPressed, ctx, .{});
            _ = gtk.GestureClick.signals.released.connect(click, *KeyCtx, backReleased, ctx, .{});
            _ = gtk.Gesture.signals.cancel.connect(click.as(gtk.Gesture), *KeyCtx, backCancelled, ctx, .{});
            widget.addController(click.as(gtk.EventController));
        }
        if (key.kind == .letter and layout.accentsFor(key.id).len != 0) {
            const long = gtk.GestureLongPress.new();
            long.setDelayFactor(0.7);
            _ = gtk.GestureLongPress.signals.pressed.connect(long, *KeyCtx, accentPressed, ctx, .{});
            widget.addController(long.as(gtk.EventController));
            const drag = gtk.GestureDrag.new();
            _ = gtk.GestureDrag.signals.drag_update.connect(drag, *KeyCtx, accentDrag, ctx, .{});
            _ = gtk.GestureDrag.signals.drag_end.connect(drag, *KeyCtx, accentEnd, ctx, .{});
            widget.addController(drag.as(gtk.EventController));
        }
        return button;
    }

    fn buildEmoji(self: *View) void {
        const alloc = self.key_arena.allocator();
        const cats = gtk.Box.new(.horizontal, 6);
        cats.as(gtk.Widget).addCssClass("osk-cats");
        for (emoji_model.groups, 0..) |group, i| {
            const pill = w.pill((alloc.dupeSentinel(u8, group, 0) catch empty_z).ptr, self.emoji_category == i);
            const ctx = alloc.create(KeyCtx) catch unreachable;
            ctx.* = .{ .view = self, .key = .{ .id = "emoji-cat", .kind = .function, .keysym = @intCast(i) }, .widget = pill.as(gtk.Widget) };
            _ = gtk.Button.signals.clicked.connect(pill.as(gtk.Button), *KeyCtx, categoryClicked, ctx, .{});
            cats.append(pill.as(gtk.Widget));
        }
        self.pages.append(cats.as(gtk.Widget));
        const flow = w.flow(emoji_columns);
        flow.setColumnSpacing(osk_policy.gap);
        flow.setRowSpacing(osk_policy.gap);
        var visible: [emoji_limit]usize = undefined;
        const count = emoji_model.browse(self.emoji_category, 0, &visible);
        for (visible[0..count]) |index| {
            const entry = emoji_model.entries[index];
            const button = gtk.Button.newWithLabel(entry.sequence);
            button.as(gtk.Widget).addCssClass("pearl-emoji");
            button.as(gtk.Widget).setTooltipText(entry.name);
            w.name(button.as(gtk.Widget), entry.name);
            const ctx = alloc.create(KeyCtx) catch unreachable;
            ctx.* = .{ .view = self, .key = .{ .id = entry.sequence, .kind = .emoji }, .widget = button.as(gtk.Widget) };
            _ = gtk.Button.signals.clicked.connect(button, *KeyCtx, keyClicked, ctx, .{});
            flow.insert(button.as(gtk.Widget), -1);
        }
        self.pages.append(flow.as(gtk.Widget));
        const grid = gtk.Grid.new();
        grid.setColumnHomogeneous(1);
        grid.setColumnSpacing(osk_policy.gap);
        grid.setRowSpacing(osk_policy.gap);
        grid.as(gtk.Widget).setHexpand(1);
        self.attachRow(grid, layout.rows(.emoji, layout.find("us").?)[0], 0);
        self.pages.append(grid.as(gtk.Widget));
    }

    fn announceState(self: *View) void {
        var buffer: [160]u8 = undefined;
        const state = switch (self.shift.state) {
            .off => tr("Shift off"),
            .once => tr("Shift on"),
            .caps => tr("Caps lock on"),
        };
        const page = switch (self.page) {
            .letters => tr("Letters"),
            .symbols => tr("Symbols and numbers"),
            .emoji => tr("Emoji"),
        };
        const text = std.fmt.bufPrintSentinel(&buffer, "{s} · {s}", .{ page, state }, 0) catch return;
        self.root.as(gtk.Accessible).updateProperty(.label, text.ptr, @as(c_int, -1));
    }

    // Key dispatch -----------------------------------------------------------

    fn keyClicked(_: *gtk.Button, ctx: *KeyCtx) callconv(.c) void {
        const self = ctx.view;
        const key = ctx.key;
        if (ctx.held) {
            ctx.held = false;
            return;
        }
        if (self.accent != null) {
            const cancel = key.kind == .letter and std.mem.eql(u8, key.id, self.accent_key);
            self.closeAccents();
            if (cancel) return;
        }
        switch (key.kind) {
            .letter => {
                const ks = layout.keysymForKey(key, self.shift.upper());
                self.deps.tap(self.deps.context, ks);
                self.shift.consume();
                self.requestRebuild();
            },
            .emoji => {
                for (key.id) |byte| self.deps.tap(self.deps.context, layout.keysymForCodepoint(@as(u21, byte)));
            },
            .space => self.deps.tap(self.deps.context, layout.keysym.space),
            .enter => self.deps.tap(self.deps.context, layout.keysym.Return),
            .function => {
                const ks = layout.keysymForKey(key, false);
                if (ks != 0) self.deps.tap(self.deps.context, ks);
            },
            .modifier => {
                if (std.mem.eql(u8, key.id, "shift")) {
                    self.shift.tap(@divTrunc(glib.getMonotonicTime(), 1000));
                } else {
                    self.mods ^= layout.modifierBit(key.id);
                    self.deps.set_modifiers(self.deps.context, self.mods);
                }
                self.requestRebuild();
            },
            .page => {
                if (std.mem.eql(u8, key.id, "sym")) {
                    self.page = .symbols;
                } else if (std.mem.eql(u8, key.id, "abc")) {
                    self.page = .letters;
                } else if (std.mem.eql(u8, key.id, "emoji")) {
                    self.page = .emoji;
                }
                self.requestRebuild();
            },
        }
    }

    fn categoryClicked(_: *gtk.Button, ctx: *KeyCtx) callconv(.c) void {
        ctx.view.emoji_category = @intCast(ctx.key.keysym);
        ctx.view.requestRebuild();
    }

    fn layoutClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.deps.layout_next(self.deps.context);
    }
    fn settingsClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.deps.settings(self.deps.context);
    }
    fn hideClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.deps.hide(self.deps.context);
    }

    // Backspace hold-repeat ---------------------------------------------------

    fn backPressed(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, ctx: *KeyCtx) callconv(.c) void {
        const self = ctx.view;
        ctx.held = true;
        self.cancelTimers();
        self.deps.tap(self.deps.context, layout.keysym.BackSpace);
        self.repeat_delay = glib.timeoutAdd(repeat_delay_ms, repeatStart, ctx);
    }
    fn backReleased(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, ctx: *KeyCtx) callconv(.c) void {
        const self = ctx.view;
        if (self.repeat_delay != 0) _ = glib.Source.remove(self.repeat_delay);
        if (self.repeat_rate != 0) _ = glib.Source.remove(self.repeat_rate);
        self.repeat_delay = 0;
        self.repeat_rate = 0;
    }
    fn backCancelled(_: *gtk.Gesture, _: ?*gdk.EventSequence, ctx: *KeyCtx) callconv(.c) void {
        const self = ctx.view;
        if (self.repeat_delay != 0) _ = glib.Source.remove(self.repeat_delay);
        if (self.repeat_rate != 0) _ = glib.Source.remove(self.repeat_rate);
        self.repeat_delay = 0;
        self.repeat_rate = 0;
    }
    fn repeatStart(data: ?*anyopaque) callconv(.c) c_int {
        const ctx: *KeyCtx = @ptrCast(@alignCast(data.?));
        ctx.view.repeat_delay = 0;
        ctx.view.repeat_rate = glib.timeoutAdd(repeat_rate_ms, repeatTick, ctx);
        return 0;
    }
    fn repeatTick(data: ?*anyopaque) callconv(.c) c_int {
        const ctx: *KeyCtx = @ptrCast(@alignCast(data.?));
        ctx.view.deps.tap(ctx.view.deps.context, layout.keysym.BackSpace);
        return 1;
    }

    // Long-press accents -------------------------------------------------------

    fn accentPressed(_: *gtk.GestureLongPress, _: f64, _: f64, ctx: *KeyCtx) callconv(.c) void {
        ctx.view.openAccents(ctx);
    }
    fn accentDrag(_: *gtk.GestureDrag, offset_x: f64, offset_y: f64, ctx: *KeyCtx) callconv(.c) void {
        const self = ctx.view;
        const accent = self.accent orelse return;
        var key_x: f64 = 0;
        var key_y: f64 = 0;
        if (ctx.widget.translateCoordinates(accent.as(gtk.Widget), 0, 0, &key_x, &key_y) == 0) return;
        const pointer_x = key_x + offset_x;
        const pointer_y = key_y + offset_y;
        var child = accent.as(gtk.Widget).getFirstChild();
        while (child) |widget| {
            var x: f64 = 0;
            var y: f64 = 0;
            if (widget.translateCoordinates(accent.as(gtk.Widget), 0, 0, &x, &y) != 0) {
                const inside = pointer_x >= x and pointer_x < x + @as(f64, @floatFromInt(widget.getAllocatedWidth())) and
                    pointer_y >= y and pointer_y < y + @as(f64, @floatFromInt(widget.getAllocatedHeight()));
                if (inside) widget.addCssClass("osk-accent-hover") else widget.removeCssClass("osk-accent-hover");
            }
            child = widget.getNextSibling();
        }
    }
    fn accentEnd(_: *gtk.GestureDrag, _: f64, _: f64, ctx: *KeyCtx) callconv(.c) void {
        const self = ctx.view;
        const accent = self.accent orelse return;
        var chosen: ?[*:0]const u8 = null;
        var child = accent.as(gtk.Widget).getFirstChild();
        while (child) |widget| {
            if (widget.hasCssClass("osk-accent-hover") != 0) chosen = widget.getName();
            child = widget.getNextSibling();
        }
        self.closeAccents();
        if (chosen) |name| {
            for (std.mem.span(name)) |byte| self.deps.tap(self.deps.context, layout.keysymForCodepoint(@as(u21, byte)));
            self.shift.consume();
            self.requestRebuild();
        }
    }

    fn openAccents(self: *View, ctx: *KeyCtx) void {
        self.closeAccents();
        const variants = layout.accentsFor(ctx.key.id);
        if (variants.len == 0) return;
        const alloc = self.key_arena.allocator();
        const box = gtk.Box.new(.horizontal, 4);
        box.as(gtk.Widget).addCssClass("osk-accent");
        box.as(gtk.Widget).setHalign(.start);
        box.as(gtk.Widget).setValign(.start);
        var iter = std.mem.splitScalar(u8, variants, ' ');
        while (iter.next()) |variant| {
            if (variant.len == 0) continue;
            const text = if (self.shift.upper()) upperLabel(alloc, variant) else variant;
            const text_z = alloc.dupeSentinel(u8, text, 0) catch continue;
            const button = gtk.Button.newWithLabel(text_z.ptr);
            button.as(gtk.Widget).setName(text_z.ptr);
            const vctx = alloc.create(KeyCtx) catch unreachable;
            vctx.* = .{ .view = self, .key = .{ .id = text, .kind = .emoji }, .widget = button.as(gtk.Widget) };
            _ = gtk.Button.signals.clicked.connect(button, *KeyCtx, keyClicked, vctx, .{});
            box.append(button.as(gtk.Widget));
        }
        // Anchor above the pressed key inside the tray overlay: no compositor
        // popup surface is needed, so the tray keeps keyboard mode none.
        var x: f64 = 0;
        var y: f64 = 0;
        if (ctx.widget.translateCoordinates(self.overlay.as(gtk.Widget), 0, 0, &x, &y) != 0) {
            box.as(gtk.Widget).setMarginStart(@max(0, @as(i32, @intFromFloat(x))));
            box.as(gtk.Widget).setMarginTop(@max(0, @as(i32, @intFromFloat(y)) - accent_height));
        }
        self.overlay.addOverlay(box.as(gtk.Widget));
        self.accent = box;
        self.accent_key = ctx.key.id;
    }

    fn closeAccents(self: *View) void {
        if (self.accent) |box| {
            self.overlay.removeOverlay(box.as(gtk.Widget));
            self.accent = null;
        }
        self.accent_key = "";
    }
};

/// Uppercase for key labels: ASCII plus the Latin-1 supplement case pairs, so
/// shifted layouts (ü → Ü) and accent variants (à → À) read correctly.
fn upperLabel(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    const out = alloc.alloc(u8, text.len) catch return text;
    var view = std.unicode.Utf8View.init(text) catch return text;
    var iter = view.iterator();
    var i: usize = 0;
    while (iter.nextCodepoint()) |cp| {
        const upper: u21 = if (cp >= 'a' and cp <= 'z') cp - 0x20 else if (cp >= 0xe0 and cp <= 0xfe and cp != 0xf7) cp - 0x20 else cp;
        const len = std.unicode.utf8CodepointSequenceLength(upper) catch 1;
        _ = std.unicode.utf8Encode(upper, out[i..][0..len]) catch 1;
        i += len;
    }
    return out[0..i];
}

fn modifierText(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "ctrl")) return "Ctrl";
    if (std.mem.eql(u8, id, "alt")) return "Alt";
    if (std.mem.eql(u8, id, "super")) return "Super";
    return "";
}

fn modifierName(id: []const u8) [*:0]const u8 {
    if (std.mem.eql(u8, id, "ctrl")) return tr("Left Control");
    if (std.mem.eql(u8, id, "alt")) return tr("Left Alt");
    if (std.mem.eql(u8, id, "super")) return tr("Left Super");
    return tr("Modifier");
}

fn functionText(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "left")) return "←";
    if (std.mem.eql(u8, id, "right")) return "→";
    if (std.mem.eql(u8, id, "up")) return "↑";
    if (std.mem.eql(u8, id, "down")) return "↓";
    if (std.mem.eql(u8, id, "tab")) return "Tab";
    if (std.mem.eql(u8, id, "esc")) return "Esc";
    return "";
}

fn functionLabel(id: []const u8) [*:0]const u8 {
    if (std.mem.eql(u8, id, "back")) return tr("Backspace");
    if (std.mem.eql(u8, id, "left")) return tr("Left arrow");
    if (std.mem.eql(u8, id, "right")) return tr("Right arrow");
    if (std.mem.eql(u8, id, "up")) return tr("Up arrow");
    if (std.mem.eql(u8, id, "down")) return tr("Down arrow");
    if (std.mem.eql(u8, id, "tab")) return tr("Tab");
    if (std.mem.eql(u8, id, "esc")) return tr("Escape");
    return tr("Key");
}
