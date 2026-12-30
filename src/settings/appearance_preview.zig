//! A draft-only schematic. No service calls or preference writes.
const std = @import("std");
const gtk = @import("gtk4");
const prefs = @import("../config/preferences.zig");
const theme = @import("libpearl").theme;
const w = @import("libpearl").widgets;
const a = std.heap.c_allocator;

pub const View = struct {
    root: *gtk.Overlay,
    picture: *gtk.Picture,
    bar: *gtk.Box,
    dock: *gtk.Box,
    status: *gtk.Label,
    caption: *gtk.Box,
    provider: *gtk.CssProvider,
    signature: ?[64]u8 = null,
    skwd: bool = false,

    pub fn create(host: *gtk.Box) !*View {
        const self = try a.create(View);
        const root = gtk.Overlay.new();
        root.as(gtk.Widget).addCssClass("appearance-desktop-preview");
        root.as(gtk.Widget).setSizeRequest(200, 220);
        root.as(gtk.Widget).setOverflow(.hidden);
        const picture = gtk.Picture.new();
        picture.setCanShrink(1);
        picture.setContentFit(.cover);
        picture.as(gtk.Widget).addCssClass("settings-draft-preview");
        root.setChild(picture.as(gtk.Widget));
        const sample = w.column(6);
        sample.as(gtk.Widget).addCssClass("appearance-mini-surface");
        sample.as(gtk.Widget).setHalign(.center);
        sample.as(gtk.Widget).setValign(.center);
        sample.as(gtk.Widget).setSizeRequest(126, 68);
        sample.append(w.label(@import("i18n").dtr("pearl", "Sample window"), "appearance-mini-title").as(gtk.Widget));
        sample.append(w.label(@import("i18n").dtr("pearl", "Aa"), "appearance-mini-selection").as(gtk.Widget));
        root.addOverlay(sample.as(gtk.Widget));
        const bar = w.row(12);
        const dock = w.row(5);
        root.addOverlay(bar.as(gtk.Widget));
        root.addOverlay(dock.as(gtk.Widget));
        // The footer already explains drafts, so only live status sits here.
        root.as(gtk.Widget).setTooltipText(@import("i18n").dtr("pearl", "Illustrative · Default bar and dock."));
        const layout = w.column(8);
        layout.as(gtk.Widget).addCssClass("appearance-preview-layout");
        layout.append(root.as(gtk.Widget));
        const caption = w.column(4);
        const status = w.label("", "pearl-secondary");
        caption.append(status.as(gtk.Widget));
        layout.append(caption.as(gtk.Widget));
        host.append(layout.as(gtk.Widget));
        const provider = gtk.CssProvider.new();
        gtk.StyleContext.addProviderForDisplay(root.as(gtk.Widget).getDisplay(), provider.as(gtk.StyleProvider), 603);
        self.* = .{ .root = root, .picture = picture, .bar = bar, .dock = dock, .status = status, .caption = caption, .provider = provider };
        return self;
    }
    pub fn destroy(self: *View) void {
        gtk.StyleContext.removeProviderForDisplay(self.root.as(gtk.Widget).getDisplay(), self.provider.as(gtk.StyleProvider));
        self.provider.unref();
        a.destroy(self);
    }
    pub fn palette(self: *View, colors: ?theme.Palette, native: bool) void {
        if (native) {
            self.provider.loadFromString("");
            self.status.setText(if (self.skwd)
                @import("i18n").dtr("pearl", "skwd-wall-v2 paints the desktop · Pearl fallback shown here.")
            else
                @import("i18n").dtr("pearl", "GTK sample · native theme controls the appearance."));
            return;
        }
        const css = theme.scopedCss(a,
            \\.settings-window .$scope .appearance-mini-surface { background: var(--pearl-container); color: var(--pearl-text); }
            \\.settings-window .$scope .appearance-mini-selection { background: var(--pearl-primary); color: var(--pearl-on-primary); }
        , "appearance-desktop-preview", colors orelse theme.dark) catch return;
        defer a.free(css);
        self.provider.loadFromString(css);
        self.status.setText(if (self.skwd)
            (@import("i18n").dtr("pearl", "skwd-wall-v2 paints the desktop · Pearl fallback shown here."))
        else if (colors == null)
            (@import("i18n").dtr("pearl", "Sample colors · generated colors apply on save."))
        else
            (@import("i18n").dtr("pearl", "Draft colors · scoped to this preview.")));
    }
    pub fn update(self: *View, p: prefs.Preferences) void {
        const bytes = std.json.Stringify.valueAlloc(a, .{ p.theme, p.wallpaper, p.bar, p.dock, p.background.provider }, .{}) catch return;
        defer a.free(bytes);
        const signature = @import("editor_protocol.zig").digest(bytes);
        if (self.signature) |old| if (std.mem.eql(u8, &old, &signature)) return;
        self.signature = signature;
        self.skwd = p.background.provider == .skwd_wall_v2;
        // Dynamic and community palettes come from the render pipeline; resetting
        // them here would swap the preview back to defaults on every draft edit.
        if (p.theme.mode == .static) self.palette(if (p.theme.variant == .light) theme.light else theme.dark, false) else if (p.theme.mode == .gtk) self.palette(null, true) else if (self.skwd) self.status.setText(@import("i18n").dtr("pearl", "skwd-wall-v2 paints the desktop · Pearl fallback shown here."));
        clear(self.bar);
        clear(self.dock);
        position(self.bar, p.bar.edge);
        position(self.dock, if (p.dock.edge == p.bar.edge) switch (p.bar.edge) {
            .top => .bottom,
            .bottom => .top,
            .left => .right,
            .right => .left,
        } else p.dock.edge);
        if (!p.bar.islands) self.bar.as(gtk.Widget).addCssClass("appearance-mini-surface") else self.bar.as(gtk.Widget).removeCssClass("appearance-mini-surface");
        for ([_][]const u8{ p.bar.groups.left, p.bar.groups.center, p.bar.groups.right }) |group| {
            if (group.len == 0) continue;
            const label = w.label(@import("i18n").dtr("pearl", "• • •"), if (p.bar.islands) "appearance-mini-surface" else null);
            self.bar.append(label.as(gtk.Widget));
        }
        self.dock.as(gtk.Widget).addCssClass("appearance-mini-surface");
        self.dock.as(gtk.Widget).setVisible(@intFromBool(p.dock.enabled));
        for (0..4) |_| self.dock.append(w.label(@import("i18n").dtr("pearl", "▪"), "appearance-mini-selection").as(gtk.Widget));
    }
};
fn clear(box: *gtk.Box) void {
    while (box.as(gtk.Widget).getFirstChild()) |child| box.remove(child);
}
fn position(box: *gtk.Box, edge: prefs.Edge) void {
    const vertical = edge == .left or edge == .right;
    box.as(gtk.Orientable).setOrientation(if (vertical) .vertical else .horizontal);
    const widget = box.as(gtk.Widget);
    widget.setHalign(if (vertical) (if (edge == .left) .start else .end) else .center);
    widget.setValign(if (!vertical) (if (edge == .top) .start else .end) else .center);
    widget.setMarginStart(8);
    widget.setMarginEnd(8);
    widget.setMarginTop(8);
    widget.setMarginBottom(8);
}
