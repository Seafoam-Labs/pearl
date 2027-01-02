//! A draft-only login screen schematic. No service calls or privileged writes.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const pixbuf = @import("gdkpixbuf2");
const prefs = @import("../config/preferences.zig");
const greeter_sync = @import("greeter_sync.zig");
const presentation = @import("../ui/auth/prompt_view.zig");
const theme = @import("libpearl").theme;
const w = @import("libpearl").widgets;
const a = std.heap.c_allocator;

pub const View = struct {
    root: *gtk.Overlay,
    picture: *gtk.Picture,
    clock: *gtk.Label,
    date: *gtk.Label,
    status: *gtk.Label,
    provider: *gtk.CssProvider,
    signature: ?[64]u8 = null,
    twelve: bool = false,
    clock_source: c_uint = 0,
    decode: ?*Decode = null,
    path_key: ?[]u8 = null,

    pub fn create(host: *gtk.Box) !*View {
        const self = try a.create(View);
        const root = gtk.Overlay.new();
        root.as(gtk.Widget).addCssClass("appearance-login-preview");
        // Full section width with room for the clock band and the card below
        // it; a shorter box let the card overlap the clock.
        root.as(gtk.Widget).setSizeRequest(-1, 240);
        root.as(gtk.Widget).setHalign(.fill);
        root.as(gtk.Widget).setOverflow(.hidden);
        const picture = gtk.Picture.new();
        picture.setCanShrink(1);
        picture.setContentFit(.cover);
        root.setChild(picture.as(gtk.Widget));
        const clockbox = w.column(0);
        clockbox.as(gtk.Widget).setHalign(.center);
        clockbox.as(gtk.Widget).setValign(.start);
        clockbox.as(gtk.Widget).setMarginTop(12);
        const date = w.label("", "login-preview-date");
        date.as(gtk.Widget).setHalign(.center);
        const clock = w.label("", "login-preview-clock");
        clock.as(gtk.Widget).setHalign(.center);
        clockbox.append(date.as(gtk.Widget));
        clockbox.append(clock.as(gtk.Widget));
        root.addOverlay(clockbox.as(gtk.Widget));
        // Schematic card, like the desktop mini-preview's sample surfaces: a
        // frosted silhouette miniaturizing the real login card (avatar, name
        // line, entry field, button), not literal credentials widgets.
        const card = w.column(6);
        card.as(gtk.Widget).addCssClass("login-preview-card");
        card.as(gtk.Widget).setHalign(.center);
        card.as(gtk.Widget).setValign(.end);
        card.as(gtk.Widget).setMarginBottom(12);
        const avatar = w.label("", "login-preview-avatar");
        avatar.as(gtk.Widget).setSizeRequest(22, 22);
        avatar.as(gtk.Widget).setHalign(.center);
        card.append(avatar.as(gtk.Widget));
        const name = w.label("", "login-preview-name");
        name.as(gtk.Widget).setSizeRequest(46, 6);
        name.as(gtk.Widget).setHalign(.center);
        card.append(name.as(gtk.Widget));
        const entry = w.label("", "login-preview-entry");
        entry.as(gtk.Widget).setSizeRequest(88, 18);
        entry.as(gtk.Widget).setHalign(.center);
        card.append(entry.as(gtk.Widget));
        const pill = w.label("", "login-preview-pill");
        pill.as(gtk.Widget).setSizeRequest(52, 16);
        pill.as(gtk.Widget).setHalign(.center);
        card.append(pill.as(gtk.Widget));
        root.addOverlay(card.as(gtk.Widget));
        const layout = w.column(8);
        layout.append(root.as(gtk.Widget));
        const status = w.label("", "pearl-secondary");
        status.setWrap(1);
        layout.append(status.as(gtk.Widget));
        host.append(layout.as(gtk.Widget));
        const provider = gtk.CssProvider.new();
        gtk.StyleContext.addProviderForDisplay(root.as(gtk.Widget).getDisplay(), provider.as(gtk.StyleProvider), 603);
        self.* = .{ .root = root, .picture = picture, .clock = clock, .date = date, .status = status, .provider = provider };
        presentation.updateClockFormat(clock, date, false);
        self.clock_source = glib.timeoutAdd(1000, tick, self);
        return self;
    }
    pub fn destroy(self: *View) void {
        if (self.clock_source != 0) _ = glib.Source.remove(self.clock_source);
        self.clock_source = 0;
        self.cancelDecode();
        if (self.path_key) |key| a.free(key);
        self.path_key = null;
        gtk.StyleContext.removeProviderForDisplay(self.root.as(gtk.Widget).getDisplay(), self.provider.as(gtk.StyleProvider));
        self.provider.unref();
        a.destroy(self);
    }
    fn tick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        presentation.updateClockFormat(self.clock, self.date, self.twelve);
        return 1;
    }
    fn cancelDecode(self: *View) void {
        if (self.decode) |decode| {
            self.decode = null;
            decode.owner = null;
            decode.cancel.cancel();
        }
    }
    /// Effective draft values render the schematic; `palette` carries the
    /// desktop draft's generated colors when the login theme follows it.
    pub fn update(self: *View, p: prefs.Preferences, draft: greeter_sync.Draft, palette: ?theme.Palette) void {
        const follow_bg = draft.background == .follow;
        const skwd = follow_bg and p.background.provider == .skwd_wall_v2;
        const native = draft.theme == .gtk or (draft.theme == .follow and p.theme.mode == .gtk);
        const light = switch (draft.theme) {
            .follow => p.theme.variant == .light,
            .light => true,
            .dark, .gtk => false,
        };
        const path: ?[]const u8 = switch (draft.background) {
            .follow => if (p.wallpaper.mode == .cover or p.wallpaper.mode == .contain) p.wallpaper.path else null,
            .image => draft.image_path,
            .color, .gradient => null,
        };
        const contain = if (draft.background == .image) draft.fit == .contain else (follow_bg and p.wallpaper.mode == .contain);
        const color: ?[]const u8 = switch (draft.background) {
            .follow => if (p.wallpaper.mode == .solid) p.wallpaper.color else null,
            .color => draft.color,
            .image, .gradient => null,
        };
        const gradient = draft.background == .gradient or (follow_bg and p.wallpaper.mode == .gradient);
        const opacity: u8 = if (draft.follow_opacity)
            (if (p.bar.background_opacity.mode == .custom) p.bar.background_opacity.percent else 86)
        else
            draft.opacity;
        const bytes = std.json.Stringify.valueAlloc(a, .{ path, contain, color, gradient, opacity, light, native, skwd, draft.clock_12h, draft.background, draft.theme, palette }, .{}) catch return;
        defer a.free(bytes);
        const signature = @import("editor_protocol.zig").digest(bytes);
        if (self.signature) |old| if (std.mem.eql(u8, &old, &signature)) return;
        self.signature = signature;
        self.twelve = draft.clock_12h;
        presentation.updateClockFormat(self.clock, self.date, self.twelve);
        self.picture.setContentFit(if (contain) .contain else .cover);
        self.setWallpaper(path);
        if (native) {
            self.provider.loadFromString(
                \\.settings-window .appearance-login-preview { background: @theme_bg_color; }
                \\.settings-window .appearance-login-preview .login-preview-card { background: @theme_bg_color; box-shadow: none; }
                \\.settings-window .appearance-login-preview .login-preview-avatar, .settings-window .appearance-login-preview .login-preview-name, .settings-window .appearance-login-preview .login-preview-pill { background: @theme_fg_color; }
                \\.settings-window .appearance-login-preview .login-preview-entry { background: alpha(@theme_fg_color, 0.25); }
                \\.settings-window .appearance-login-preview .login-preview-clock, .settings-window .appearance-login-preview .login-preview-date { color: @theme_fg_color; text-shadow: none; }
            );
            self.status.setText(if (skwd)
                @import("i18n").dtr("pearl", "skwd-wall-v2 paints the login screen · Pearl fallback shown here.")
            else
                @import("i18n").dtr("pearl", "GTK sample · native theme controls the appearance."));
            return;
        }
        const colors = if (draft.theme == .follow) (palette orelse (if (light) theme.light else theme.dark)) else (if (light) theme.light else theme.dark);
        // The surface fallback also paints contain letterbox bands, so the
        // clock band keeps palette contrast instead of sitting on black.
        const background: []const u8 = if (gradient) "linear-gradient(155deg, #211a2b, #9576b5)" else if (color) |value| (if (prefs.hex(value)) value else "$surface$") else "$surface$";
        const template = std.fmt.allocPrint(a,
            \\.settings-window .$scope {{ background: {s}; }}
            \\.settings-window .$scope .login-preview-clock {{ font-size: 26px; font-weight: 700; letter-spacing: -0.02em; color: $text$; text-shadow: 0 2px 13px alpha($surface$, 0.75); }}
            \\.settings-window .$scope .login-preview-date {{ font-size: 10px; font-weight: 600; color: $text$; text-shadow: 0 1px 7px alpha($surface$, 0.9); }}
            \\.settings-window .$scope .login-preview-card {{ background: alpha($container$, {d:.2}); border-radius: 14px; padding: 12px 16px; box-shadow: 0 8px 24px rgb(0 0 0 / 12%); }}
            \\.settings-window .$scope .login-preview-avatar {{ background: $secondary$; border-radius: 999px; }}
            \\.settings-window .$scope .login-preview-name {{ background: $secondary$; border-radius: 999px; }}
            \\.settings-window .$scope .login-preview-entry {{ background: $high$; border-radius: 8px; }}
            \\.settings-window .$scope .login-preview-pill {{ background: $primary$; border-radius: 999px; }}
        , .{ background, @as(f32, @floatFromInt(opacity)) / 100 }) catch return;
        defer a.free(template);
        const css = theme.scopedCss(a, template, "appearance-login-preview", colors) catch return;
        defer a.free(css);
        self.provider.loadFromString(css);
        self.status.setText(if (skwd)
            @import("i18n").dtr("pearl", "skwd-wall-v2 paints the login screen · Pearl fallback shown here.")
        else if (draft.theme == .follow and palette == null and p.theme.mode == .dynamic)
            @import("i18n").dtr("pearl", "Sample colors · generated colors apply on save.")
        else
            "");
    }
    fn setWallpaper(self: *View, path: ?[]const u8) void {
        const key: ?[]const u8 = if (path) |value| (if (value.len > 0) value else null) else null;
        if (self.path_key) |old| {
            if (key != null and std.mem.eql(u8, old, key.?)) return;
            a.free(old);
            self.path_key = null;
        }
        self.cancelDecode();
        self.picture.setPaintable(null);
        const value = key orelse return;
        self.path_key = a.dupe(u8, value) catch return;
        const z = a.dupeSentinel(u8, value, 0) catch return;
        defer a.free(z);
        const decode = a.create(Decode) catch return;
        decode.* = .{ .owner = self, .file = gio.File.newForPath(z), .cancel = gio.Cancellable.new() };
        self.decode = decode;
        decode.file.readAsync(0, decode.cancel, Decode.opened, decode);
    }
};
const Decode = struct {
    owner: ?*View,
    file: *gio.File,
    cancel: *gio.Cancellable,
    stream: ?*gio.InputStream = null,
    fn destroy(self: *Decode) void {
        if (self.stream) |stream| {
            _ = stream.close(null, null);
            stream.unref();
        }
        self.file.unref();
        self.cancel.unref();
        a.destroy(self);
    }
    fn failed(self: *Decode) void {
        if (self.owner) |owner| {
            owner.decode = null;
            owner.status.setText(@import("i18n").dtr("pearl", "Could not preview this image. Apply will validate the file."));
        }
        self.destroy();
    }
    fn opened(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Decode = @ptrCast(@alignCast(data.?));
        const stream = self.file.readFinish(result, null) orelse {
            self.failed();
            return;
        };
        self.stream = stream.as(gio.InputStream);
        if (self.owner == null) {
            self.destroy();
            return;
        }
        pixbuf.Pixbuf.newFromStreamAtScaleAsync(self.stream.?, 640, 400, 1, self.cancel, decoded, self);
    }
    fn decoded(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Decode = @ptrCast(@alignCast(data.?));
        const image = pixbuf.Pixbuf.newFromStreamFinish(result, null) orelse {
            self.failed();
            return;
        };
        defer image.unref();
        if (self.owner) |owner| {
            const texture = gdk.Texture.newForPixbuf(image);
            defer texture.unref();
            owner.picture.setPaintable(texture.as(gdk.Paintable));
            owner.decode = null;
        }
        self.destroy();
    }
};
