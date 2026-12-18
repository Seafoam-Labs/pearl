//! Small GTK/libpearl widget helpers shared by the Kelpie app screens.
//! Keeps sentinel-string handling and timestamp/size formatting in one place.

const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const w = @import("libpearl").widgets;

pub const allocator = std.heap.c_allocator;

pub fn zstr(text: []const u8) ?[:0]const u8 {
    return allocator.dupeSentinel(u8, text, 0) catch null;
}

pub fn label(text: []const u8, class: ?[*:0]const u8) *gtk.Label {
    const z = zstr(text) orelse {
        const empty = gtk.Label.new("");
        empty.setXalign(0);
        if (class) |css| empty.as(gtk.Widget).addCssClass(css);
        return empty;
    };
    defer allocator.free(z);
    return w.label(z.ptr, class);
}

pub fn setLabel(target: *gtk.Label, text: []const u8) void {
    const z = zstr(text) orelse return;
    defer allocator.free(z);
    target.setText(z.ptr);
}

pub fn wrappingButton(text: []const u8) *gtk.Button {
    const z = zstr(text) orelse return gtk.Button.new();
    defer allocator.free(z);
    return w.wrappingButton(z.ptr);
}

/// Single-line action button whose label keeps its natural width.
pub fn button(text: []const u8) *gtk.Button {
    const z = zstr(text) orelse return gtk.Button.new();
    defer allocator.free(z);
    return gtk.Button.newWithLabel(z.ptr);
}

pub fn iconButton(symbol: [*:0]const u8, tooltip: []const u8) *gtk.Button {
    const z = zstr(tooltip) orelse return w.iconButton(symbol, "");
    defer allocator.free(z);
    return w.iconButton(symbol, z.ptr);
}

pub fn linkButton(uri: [*:0]const u8, text: []const u8) *gtk.LinkButton {
    const z = zstr(text) orelse return gtk.LinkButton.newWithLabel(uri, "");
    defer allocator.free(z);
    return gtk.LinkButton.newWithLabel(uri, z.ptr);
}

pub fn pill(text: []const u8, active: bool) *gtk.ToggleButton {
    const z = zstr(text) orelse return w.pill("", active);
    defer allocator.free(z);
    const result = w.pill(z.ptr, active);
    w.name(result.as(gtk.Widget), z.ptr);
    // Status chips are display-only, not interactive toggles.
    result.as(gtk.Widget).setSensitive(0);
    result.as(gtk.Widget).setCanFocus(0);
    return result;
}

pub fn setPillText(target: *gtk.ToggleButton, text: []const u8) void {
    const z = zstr(text) orelse return;
    defer allocator.free(z);
    target.as(gtk.Button).setLabel(z.ptr);
    w.name(target.as(gtk.Widget), z.ptr);
}

pub fn name(widget: *gtk.Widget, text: []const u8) void {
    const z = zstr(text) orelse return;
    defer allocator.free(z);
    w.name(widget, z.ptr);
}

pub fn addClass(widget: *gtk.Widget, class: [*:0]const u8) void {
    widget.addCssClass(class);
}

pub fn formatBytes(buffer: *[32]u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buffer, "{d} B", .{bytes}) catch "";
    if (bytes < 1024 * 1024) {
        const tenths = (bytes * 10 + 512) / 1024;
        return std.fmt.bufPrint(buffer, "{d}.{d} KB", .{ tenths / 10, tenths % 10 }) catch "";
    }
    const tenths = (bytes *| 10 +| 512 * 1024) / (1024 * 1024);
    return std.fmt.bufPrint(buffer, "{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch "";
}

/// Localized short time for a server ISO-8601 UTC timestamp. Falls back to
/// the literal time portion if GLib cannot parse it.
pub fn formatTimestamp(buffer: *[64]u8, iso: []const u8) []const u8 {
    if (iso.len < 19) return iso;
    const fallback = iso[11..16];
    const z = zstr(iso) orelse return fallback;
    defer allocator.free(z);
    const utc = glib.DateTime.newFromIso8601(z.ptr, null) orelse {
        @memcpy(buffer[0..fallback.len], fallback);
        return buffer[0..fallback.len];
    };
    defer utc.unref();
    const local = utc.toLocal();
    defer if (local) |value| value.unref();
    const source = local orelse utc;
    const text = source.format("%b %e, %H:%M") orelse {
        @memcpy(buffer[0..fallback.len], fallback);
        return buffer[0..fallback.len];
    };
    defer glib.free(text);
    const slice = std.mem.span(text);
    const len = @min(slice.len, buffer.len);
    @memcpy(buffer[0..len], slice[0..len]);
    return buffer[0..len];
}
