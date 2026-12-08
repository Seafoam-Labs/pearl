//! Resolve task buttons against the launcher first, then their live windows.
const std = @import("std");
const gio = @import("gio2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const Apps = @import("apps.zig");
const Client = @import("../aqueous/client.zig").Client;
const IconKey = @import("../aqueous/client.zig").IconKey;
const TaskIcon = @This();

pub const fallback = "pearl-application-x-executable-symbolic";

image: *gtk.Image,
window_ids: []const []const u8,
displayed_pixels: ?u64 = null,

pub fn launcherImage(host: *gtk.Widget, entry: ?Apps.Entry, size: c_int) *gtk.Image {
    const image = image: {
        if (entry) |app| if (app.info.getIcon()) |icon| {
            // GtkIconTheme accepts any GFileIcon, including a missing file.
            const available = if (gobject.ext.cast(gio.FileIcon, icon)) |file_icon|
                file_icon.getFile().queryFileType(.{}, null) == .regular
            else
                gtk.IconTheme.getForDisplay(host.getDisplay()).hasGicon(icon) != 0;
            if (available) break :image gtk.Image.newFromGicon(icon);
        };
        break :image gtk.Image.newFromIconName(fallback);
    };
    image.setPixelSize(size);
    return image;
}

pub fn watch(arena: std.mem.Allocator, image: *gtk.Image, windows: anytype) !?TaskIcon {
    if (image.getGicon() != null or windows.len == 0) return null;
    const ids = try arena.alloc([]const u8, windows.len);
    for (windows, ids) |window, *id| id.* = try arena.dupe(u8, window.id);
    return .{ .image = image, .window_ids = ids };
}

pub fn refresh(self: *TaskIcon, client: *Client) void {
    const widget = self.image.as(gtk.Widget);
    const theme = gtk.IconTheme.getForDisplay(widget.getDisplay());
    const scale: u16 = @intCast(std.math.clamp(widget.getScaleFactor(), 1, 8));
    const size: u16 = @intCast(@min(self.image.getPixelSize(), 256 / scale));
    for (self.window_ids) |id| {
        const window = client.model.get(.window, id) orelse continue;
        const icon = window.icon orelse continue;
        if (icon.name) |name| if (name.len != 0) {
            var buf: [1025]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch null) |zname| {
                if (theme.hasIcon(zname) != 0) return self.setName(zname);
            }
        };
        if (!icon.has_pixels) continue;
        const key: IconKey = .{ .id = id, .revision = icon.revision, .size = size, .scale = scale };
        var hash = std.hash.Wyhash.init(client.generation);
        std.hash.autoHashStrat(&hash, key, .Deep);
        const signature = hash.final();
        if (self.displayed_pixels == signature) return;
        const pixels = (client.icon(key) catch null) orelse continue;
        self.image.setFromPixbuf(pixels);
        self.displayed_pixels = signature;
        return;
    }
    self.setName(fallback);
}

fn setName(self: *TaskIcon, name: [:0]const u8) void {
    self.displayed_pixels = null;
    if (self.image.getIconName()) |current| if (std.mem.eql(u8, std.mem.span(current), name)) return;
    self.image.setFromIconName(name);
}
