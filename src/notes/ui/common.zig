//! Small GTK/GLib helpers shared by the Sticky Notes surfaces (editor, desktop
//! layer, board). Keeps CSS installation, label text lifetime and time
//! formatting in one place so the three surfaces behave identically.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const pearl = @import("libpearl");
const model = @import("../model.zig");
const a = std.heap.c_allocator;
const tr = @import("../../desktop/text.zig").tr;

pub fn now() i64 {
    const seconds = std.Io.Clock.real.now(std.Options.debug_io).toSeconds();
    return if (seconds > 0 and seconds < std.math.maxInt(i64)) @intCast(seconds) else 0;
}

/// Copy `text` into a label without leaking the sentinel allocation.
pub fn setLabel(label: *gtk.Label, text: []const u8) void {
    const z = a.dupeSentinel(u8, text, 0) catch return;
    defer a.free(z);
    label.setText(z);
}

pub fn setTooltip(widget: *gtk.Widget, text: []const u8) void {
    const z = a.dupeSentinel(u8, text, 0) catch return;
    defer a.free(z);
    widget.setTooltipText(z);
}

pub fn scopeRoot(widget: *gtk.Widget) void {
    // Board windows are ordinary app windows, not transparent shell surfaces.
    // pearl-shell's transparent rule would otherwise win over notes-root's
    // container background and let the desktop show through the board.
    pearl.scope(widget, &.{"pearl-dark"});
}

pub fn scopeNote(widget: *gtk.Widget) void {
    pearl.scope(widget, &.{"pearl-dark"});
}

/// Set one of the seven sticky-note colour classes, removing the others.
pub fn applyColor(widget: *gtk.Widget, color: model.Color) void {
    for (model.colors) |c| {
        if (c == color) {
            widget.addCssClass(colorClass(c));
        } else {
            widget.removeCssClass(colorClass(c));
        }
    }
}

pub fn colorClass(color: model.Color) [:0]const u8 {
    return switch (color) {
        .yellow => "note-yellow",
        .pink => "note-pink",
        .green => "note-green",
        .blue => "note-blue",
        .purple => "note-purple",
        .peach => "note-peach",
        .slate => "note-slate",
    };
}

/// Translated display name for a note colour. `Color.label` stays raw English
/// for storage, CLI output and tests; surfaces call this helper instead.
pub fn colorLabel(color: model.Color) [:0]const u8 {
    return switch (color) {
        .yellow => tr("Sunflower"),
        .pink => tr("Rose"),
        .green => tr("Sage"),
        .blue => tr("Sky"),
        .purple => tr("Lilac"),
        .peach => tr("Peach"),
        .slate => tr("Slate"),
    };
}

/// Local short timestamp ("Mon 14:05") for a reminder. Writes into `buf` so
/// callers never own GLib memory.
pub fn formatDue(buf: []u8, due: i64) []const u8 {
    const dt = glib.DateTime.newFromUnixLocal(due) orelse return tr("Reminder");
    defer dt.unref();
    const raw = dt.format("%a %H:%M") orelse return tr("Reminder");
    defer glib.free(raw);
    const text = std.mem.span(raw);
    const n = @min(buf.len, text.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

pub fn formatDueLong(buf: []u8, due: i64) []const u8 {
    const dt = glib.DateTime.newFromUnixLocal(due) orelse return tr("Reminder");
    defer dt.unref();
    const raw = dt.format("%a %d %b %H:%M") orelse return tr("Reminder");
    defer glib.free(raw);
    const text = std.mem.span(raw);
    const n = @min(buf.len, text.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

pub const HtmlBytes = struct {
    bytes: []u8,
    fn deinit(self: *HtmlBytes) void {
        a.free(self.bytes);
    }
};

pub fn readFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit));
}

/// Install the bundled component sheet plus notes.css for the standalone
/// `pearl-notes --board` host launched by `pearlctl notes board`. In the
/// shell, core/application.zig folds notes.css into the session stylesheet
/// instead.
pub fn installStandaloneStyle(display: *gdk.Display) void {
    const raw = @embedFile("pearl_resources");
    const bytes = glib.Bytes.newStatic(raw.ptr, raw.len);
    defer bytes.unref();
    var resource_err: ?*glib.Error = null;
    const resource = gio.Resource.newFromData(bytes, &resource_err) orelse {
        if (resource_err) |e| e.free();
        return;
    };
    gio.resourcesRegister(resource);
    pearl.init();
    gtk.IconTheme.getForDisplay(display).addResourcePath("/org/libpearl/icons");
    var err: ?*glib.Error = null;
    defer if (err) |v| v.free();
    const notes_data = gio.resourcesLookupData("/org/aqueous/Pearl/notes/notes.css", .{}, &err) orelse return;
    defer notes_data.unref();
    var len: usize = 0;
    const ptr: [*]const u8 = @ptrCast(notes_data.getData(&len).?);
    const notes_css = ptr[0..len];
    const base = pearl.styleCss();
    const template = std.mem.concat(std.heap.page_allocator, u8, &.{ base, "\n", notes_css }) catch return;
    defer std.heap.page_allocator.free(template);
    const scoped = pearl.theme.css(std.heap.page_allocator, template) catch return;
    defer std.heap.page_allocator.free(scoped);
    const provider = gtk.CssProvider.new();
    provider.loadFromString(scoped);
    gtk.StyleContext.addProviderForDisplay(display, provider.as(gtk.StyleProvider), 600);
}

pub fn unrefData(p: ?*anyopaque) callconv(.c) void {
    if (p) |v| @as(*glib.Bytes, @ptrCast(@alignCast(v))).unref();
}
