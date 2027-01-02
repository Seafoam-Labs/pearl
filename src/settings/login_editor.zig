//! Draft editor for the login screen appearance with a live mini preview.
//! Edits never write the administrator-owned greeter config; Apply runs the
//! authenticated sync writer with the draft, and the one-shot sync shortcut
//! keeps copying the current desktop appearance.
const files = @import("file_chooser");
const std = @import("std");
const gtk = @import("gtk4");
const glib = @import("glib2");
const object = @import("gobject2");
const model = @import("../config/preferences.zig");
const cfg = @import("../greeter/config.zig");
const greeter_sync = @import("greeter_sync.zig");
const preview_mod = @import("login_preview.zig");
const theme = @import("libpearl").theme;
const w = @import("libpearl").widgets;
const io = @import("pearl-themes").io;
const i18n = @import("i18n");
const a = std.heap.c_allocator;

pub const View = struct {
    root: *gtk.Box,
    preview: *preview_mod.View,
    sync_view: *greeter_sync.View,
    buttons: *gtk.Box,
    background: *gtk.DropDown,
    choose: *gtk.Button,
    file_label: *gtk.Label,
    image_row: *gtk.FlowBox,
    color: *gtk.Entry,
    color_row: *gtk.FlowBox,
    fit: *gtk.DropDown,
    fit_row: *gtk.FlowBox,
    follow_opacity: *gtk.Switch,
    opacity: *gtk.Scale,
    opacity_percent: *gtk.Label,
    opacity_row: *gtk.FlowBox,
    clock_12h: *gtk.Switch,
    theme: *gtk.DropDown,
    gtk_name: *gtk.Entry,
    gtk_row: *gtk.FlowBox,
    apply: *gtk.Button,
    sync: *gtk.Button,
    picker: ?*gtk.Dialog = null,
    draft: greeter_sync.Draft = .{},
    prefs: model.Preferences = .{},
    draft_palette: ?theme.Palette = null,
    filling: bool = false,

    pub fn create(host: *gtk.Box, sync_view: *greeter_sync.View, clock_12h: *gtk.Switch) !*View {
        const self = try a.create(View);
        const root = w.column(8);
        host.append(root.as(gtk.Widget));
        const preview = try preview_mod.View.create(root);
        const background = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ i18n.dtr("pearl", "Match desktop"), i18n.dtr("pearl", "Image"), i18n.dtr("pearl", "Solid color"), i18n.dtr("pearl", "Gradient"), null }));
        w.formRow(root, i18n.dtr("pearl", "Background"), i18n.dtr("pearl", "Match desktop copies the desktop wallpaper when applying"), background.as(gtk.Widget));
        const choose = w.wrappingButton(i18n.dtr("pearl", "Choose image…"));
        choose.as(gtk.Widget).addCssClass("settings-value");
        w.name(choose.as(gtk.Widget), i18n.dtr("pearl", "Choose image"));
        const image_row = w.formLine(root, i18n.dtr("pearl", "Custom image"), null, blk: {
            const row = w.row(8);
            row.append(choose.as(gtk.Widget));
            break :blk row.as(gtk.Widget);
        });
        const file_label = w.label("", "pearl-secondary");
        file_label.setWrap(1);
        root.append(file_label.as(gtk.Widget));
        const color = gtk.Entry.new();
        color.setMaxLength(7);
        color.as(gtk.Editable).setWidthChars(10);
        const color_row = w.formLine(root, i18n.dtr("pearl", "Background color"), null, color.as(gtk.Widget));
        const fit = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ i18n.dtr("pearl", "Cover"), i18n.dtr("pearl", "Contain"), null }));
        const fit_row = w.formLine(root, i18n.dtr("pearl", "Fit"), null, fit.as(gtk.Widget));
        const follow_opacity = gtk.Switch.new();
        w.formRow(root, i18n.dtr("pearl", "Match desktop frost"), i18n.dtr("pearl", "Use the bar's custom opacity for the login card"), follow_opacity.as(gtk.Widget));
        const opacity = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
        opacity.setDrawValue(0);
        opacity.as(gtk.Widget).setHexpand(1);
        const opacity_percent = w.label("", null);
        const opacity_slider = w.row(8);
        opacity_slider.append(opacity.as(gtk.Widget));
        opacity_slider.append(opacity_percent.as(gtk.Widget));
        const opacity_row = w.formLine(root, i18n.dtr("pearl", "Frost opacity"), null, opacity_slider.as(gtk.Widget));
        // formLine end-aligns controls at natural width; the slider needs the
        // remaining row width like the power page's sliders get.
        opacity_slider.as(gtk.Widget).setHalign(.fill);
        opacity_slider.as(gtk.Widget).setHexpand(1);
        w.formRow(root, i18n.dtr("pearl", "12-hour clock"), i18n.dtr("pearl", "Show a small AM/PM beside the login screen time"), clock_12h.as(gtk.Widget));
        const theme_menu = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ i18n.dtr("pearl", "Match desktop"), i18n.dtr("pearl", "Material dark"), i18n.dtr("pearl", "Material light"), i18n.dtr("pearl", "GTK theme"), null }));
        w.formRow(root, i18n.dtr("pearl", "Theme"), i18n.dtr("pearl", "Match desktop copies the theme and generated colors when applying"), theme_menu.as(gtk.Widget));
        const gtk_name = gtk.Entry.new();
        gtk_name.setMaxLength(96);
        gtk_name.setPlaceholderText("Adwaita");
        gtk_name.as(gtk.Editable).setWidthChars(16);
        const gtk_row = w.formLine(root, i18n.dtr("pearl", "GTK theme name"), i18n.dtr("pearl", "Must be installed system-wide"), gtk_name.as(gtk.Widget));
        const buttons = w.row(8);
        const apply = w.wrappingButton(i18n.dtr("pearl", "Apply to login screen…"));
        apply.as(gtk.Widget).addCssClass("settings-value");
        w.name(apply.as(gtk.Widget), i18n.dtr("pearl", "Apply to login screen"));
        const sync = w.wrappingButton(i18n.dtr("pearl", "Sync current appearance"));
        sync.as(gtk.Widget).addCssClass("settings-value");
        w.name(sync.as(gtk.Widget), i18n.dtr("pearl", "Sync current appearance"));
        buttons.append(apply.as(gtk.Widget));
        buttons.append(sync.as(gtk.Widget));
        root.append(buttons.as(gtk.Widget));
        const hint = w.label(i18n.dtr("pearl", "Edits stay in this preview until Apply. Administrator authentication is required."), "pearl-secondary");
        hint.setWrap(1);
        root.append(hint.as(gtk.Widget));
        self.* = .{
            .root = root,
            .preview = preview,
            .sync_view = sync_view,
            .buttons = buttons,
            .background = background,
            .choose = choose,
            .file_label = file_label,
            .image_row = image_row,
            .color = color,
            .color_row = color_row,
            .fit = fit,
            .fit_row = fit_row,
            .follow_opacity = follow_opacity,
            .opacity = opacity,
            .opacity_percent = opacity_percent,
            .opacity_row = opacity_row,
            .clock_12h = clock_12h,
            .theme = theme_menu,
            .gtk_name = gtk_name,
            .gtk_row = gtk_row,
            .apply = apply,
            .sync = sync,
        };
        self.draft = installedDraft();
        self.filling = true;
        follow_opacity.setActive(1);
        opacity.as(gtk.Range).setValue(@floatFromInt(self.draft.opacity));
        var seed: [128]u8 = undefined;
        if (self.draft.color) |value| self.color.as(gtk.Editable).setText(std.mem.printSentinel(&seed, "{s}", .{value}, 0) catch "");
        if (self.draft.gtk_name) |value| self.gtk_name.as(gtk.Editable).setText(std.mem.printSentinel(&seed, "{s}", .{value}, 0) catch "");
        self.filling = false;
        if (!sync_view.helper_ok) {
            apply.as(gtk.Widget).setSensitive(0);
            sync.as(gtk.Widget).setSensitive(0);
            choose.as(gtk.Widget).setSensitive(0);
        }
        _ = object.Object.signals.notify.connect(background.as(object.Object), *View, backgroundSelected, self, .{ .detail = "selected" });
        _ = gtk.Button.signals.clicked.connect(choose, *View, chooseClicked, self, .{});
        _ = gtk.Editable.signals.changed.connect(color.as(gtk.Editable), *View, colorEdited, self, .{});
        _ = object.Object.signals.notify.connect(fit.as(object.Object), *View, fitSelected, self, .{ .detail = "selected" });
        _ = object.Object.signals.notify.connect(follow_opacity.as(object.Object), *View, followOpacity, self, .{ .detail = "active" });
        _ = gtk.Range.signals.value_changed.connect(opacity.as(gtk.Range), *View, opacityChanged, self, .{});
        _ = object.Object.signals.notify.connect(clock_12h.as(object.Object), *View, clockToggled, self, .{ .detail = "active" });
        _ = object.Object.signals.notify.connect(theme_menu.as(object.Object), *View, themeSelected, self, .{ .detail = "selected" });
        _ = gtk.Editable.signals.changed.connect(gtk_name.as(gtk.Editable), *View, gtkNameEdited, self, .{});
        _ = gtk.Button.signals.clicked.connect(apply, *View, applyClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(sync, *View, syncClicked, self, .{});
        self.disclose();
        return self;
    }
    pub fn destroy(self: *View) void {
        self.filling = true;
        self.closePicker();
        if (self.draft.image_path) |path| a.free(path);
        if (self.draft.color) |value| a.free(value);
        if (self.draft.gtk_name) |value| a.free(value);
        if (self.draft_palette) |colors| freePalette(colors);
        self.preview.destroy();
        a.destroy(self);
    }
    /// Seed the draft from the installed greeter config when readable; the
    /// follow toggles start on so Apply reproduces the classic sync until the
    /// user diverges.
    fn installedDraft() greeter_sync.Draft {
        var draft: greeter_sync.Draft = .{};
        const path_z = a.dupeSentinel(u8, cfg.path(), 0) catch return draft;
        defer a.free(path_z);
        const disk = io.read(a, path_z, 65536, null) catch return draft;
        defer a.free(disk.bytes);
        const Subset = struct {
            wallpaper: ?[]const u8 = null,
            wallpaper_fit: ?[]const u8 = null,
            wallpaper_color: ?[]const u8 = null,
            gtk_theme: ?[]const u8 = null,
            surface_opacity: ?u8 = null,
            clock_12h: ?bool = null,
        };
        const parsed = std.json.parseFromSliceLeaky(Subset, a, disk.bytes, .{ .ignore_unknown_fields = true }) catch return draft;
        if (parsed.wallpaper_fit) |value| draft.fit = if (std.mem.eql(u8, value, "contain")) .contain else .cover;
        if (parsed.surface_opacity) |value| draft.opacity = @min(value, 100);
        if (parsed.clock_12h) |value| draft.clock_12h = value;
        if (parsed.wallpaper) |value| draft.image_path = a.dupe(u8, value) catch null;
        if (parsed.wallpaper_color) |value| draft.color = a.dupe(u8, value) catch null;
        if (parsed.gtk_theme) |value| draft.gtk_name = a.dupe(u8, value) catch null;
        return draft;
    }
    /// Called with the current desktop draft whenever the appearance form
    /// changes; follow-mode controls mirror it and the preview re-renders.
    pub fn refresh(self: *View, p: model.Preferences) void {
        self.prefs = p;
        self.filling = true;
        if (self.draft.background == .follow) self.fit.setSelected(if (p.wallpaper.mode == .contain) 1 else 0);
        if (self.draft.follow_opacity) {
            const percent: u8 = if (p.bar.background_opacity.mode == .custom) p.bar.background_opacity.percent else 86;
            self.draft.opacity = percent;
            self.opacity.as(gtk.Range).setValue(@floatFromInt(percent));
        }
        self.draft.clock_12h = self.clock_12h.getActive() != 0;
        self.filling = false;
        self.updateFileLabel();
        self.disclose();
        self.preview.update(p, self.draft, self.draft_palette);
    }
    /// Generated draft colors from the themes preview pipeline. The callback's
    /// palette aliases a temporary arena, so keep an owned copy for later
    /// refreshes instead of retaining the borrowed slices.
    pub fn palette(self: *View, colors: ?theme.Palette) void {
        if (self.draft_palette) |old| freePalette(old);
        self.draft_palette = if (colors) |value| copyPalette(value) else null;
        self.preview.update(self.prefs, self.draft, self.draft_palette);
    }
    fn disclose(self: *View) void {
        const image = self.draft.background == .image;
        self.image_row.as(gtk.Widget).setVisible(@intFromBool(image));
        self.file_label.as(gtk.Widget).setVisible(@intFromBool(image));
        self.fit_row.as(gtk.Widget).setVisible(@intFromBool(image));
        self.color_row.as(gtk.Widget).setVisible(@intFromBool(self.draft.background == .color));
        self.opacity_row.as(gtk.Widget).setVisible(@intFromBool(!self.draft.follow_opacity));
        self.gtk_row.as(gtk.Widget).setVisible(@intFromBool(self.draft.theme == .gtk));
        var buf: [16]u8 = undefined;
        self.opacity_percent.setText(std.mem.printSentinel(&buf, "{d}%", .{self.draft.opacity}, 0) catch "");
    }
    fn updateFileLabel(self: *View) void {
        const path = if (self.draft.background == .follow) self.prefs.wallpaper.path else (self.draft.image_path orelse "");
        if (path.len == 0) {
            self.file_label.setText(i18n.dtr("pearl", "No image selected"));
            return;
        }
        const name = a.dupeSentinel(u8, std.fs.path.basename(path), 0) catch return;
        defer a.free(name);
        self.file_label.setText(name);
    }
    fn previewUpdate(self: *View) void {
        self.preview.update(self.prefs, self.draft, self.draft_palette);
    }
    fn backgroundSelected(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.draft.background = switch (self.background.getSelected()) {
            1 => .image,
            2 => .color,
            3 => .gradient,
            else => .follow,
        };
        if (self.draft.background == .image) {
            // The fit dropdown mirrors the desktop while following; carry its
            // value into the independent draft.
            self.draft.fit = if (self.fit.getSelected() == 1) .contain else .cover;
            if (self.draft.image_path == null and self.prefs.wallpaper.path.len > 0) {
                self.draft.image_path = a.dupe(u8, self.prefs.wallpaper.path) catch null;
            }
        }
        if (self.draft.background == .color and self.draft.color == null) {
            self.draft.color = a.dupe(u8, self.prefs.wallpaper.color) catch null;
            var buf: [16]u8 = undefined;
            self.filling = true;
            self.color.as(gtk.Editable).setText(std.mem.printSentinel(&buf, "{s}", .{self.draft.color orelse "#141218"}, 0) catch "");
            self.filling = false;
        }
        self.updateFileLabel();
        self.disclose();
        self.previewUpdate();
    }
    fn colorEdited(_: *gtk.Editable, self: *View) callconv(.c) void {
        if (self.filling) return;
        const text = std.mem.span(self.color.as(gtk.Editable).getText());
        if (self.draft.color) |old| a.free(old);
        self.draft.color = a.dupe(u8, text) catch null;
        self.previewUpdate();
    }
    fn fitSelected(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.draft.fit = if (self.fit.getSelected() == 1) .contain else .cover;
        self.previewUpdate();
    }
    fn followOpacity(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.draft.follow_opacity = self.follow_opacity.getActive() != 0;
        self.disclose();
        self.previewUpdate();
    }
    fn opacityChanged(_: *gtk.Range, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.draft.opacity = @intFromFloat(@round(self.opacity.as(gtk.Range).getValue()));
        self.disclose();
        self.previewUpdate();
    }
    fn clockToggled(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.draft.clock_12h = self.clock_12h.getActive() != 0;
        self.previewUpdate();
    }
    fn themeSelected(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.draft.theme = switch (self.theme.getSelected()) {
            1 => .dark,
            2 => .light,
            3 => .gtk,
            else => .follow,
        };
        self.disclose();
        self.previewUpdate();
    }
    fn gtkNameEdited(_: *gtk.Editable, self: *View) callconv(.c) void {
        if (self.filling) return;
        const text = std.mem.span(self.gtk_name.as(gtk.Editable).getText());
        if (self.draft.gtk_name) |old| a.free(old);
        self.draft.gtk_name = if (text.len > 0) a.dupe(u8, text) catch null else null;
        self.previewUpdate();
    }
    fn applyClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.sync_view.job != null) return;
        self.draft.clock_12h = self.clock_12h.getActive() != 0;
        self.sync_view.applyDraft(self.draft);
    }
    fn syncClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.sync_view.job != null) return;
        self.filling = true;
        self.draft.background = .follow;
        self.draft.follow_opacity = true;
        self.draft.theme = .follow;
        self.background.setSelected(0);
        self.follow_opacity.setActive(1);
        self.theme.setSelected(0);
        self.filling = false;
        self.disclose();
        self.sync_view.syncNow();
    }
    fn chooseClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.picker != null or self.sync_view.job != null) return;
        const root = self.choose.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root) orelse return;
        const picker = files.create(i18n.dtr("pearl", "Login screen background"), .open);
        files.setStateKey(picker, "first-party/login-editor-image");
        self.picker = picker;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(parent);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        files.setLocalOnly(picker, 1);
        const filter = gtk.FileFilter.new();
        filter.addMimeType("image/png");
        filter.addMimeType("image/jpeg");
        filter.setName(i18n.dtr("pearl", "Images"));
        files.addFilter(picker, filter);
        filter.unref();
        _ = gtk.Dialog.signals.response.connect(picker, *View, picked, self, .{});
        window.present();
    }
    fn closePicker(self: *View) void {
        const picker = self.picker orelse return;
        self.picker = null;
        const window = picker.as(gtk.Window);
        window.destroy();
        window.unref();
    }
    fn picked(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        defer self.closePicker();
        if (response != @backingInt(gtk.ResponseType.accept)) return;
        const file = files.getFile(dialog) orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const copy = a.dupe(u8, std.mem.span(path)) catch return;
        if (self.draft.image_path) |old| a.free(old);
        self.draft.image_path = copy;
        self.draft.background = .image;
        self.draft.fit = if (self.fit.getSelected() == 1) .contain else .cover;
        self.filling = true;
        self.background.setSelected(1);
        self.filling = false;
        self.updateFileLabel();
        self.disclose();
        self.previewUpdate();
    }
};
fn copyPalette(colors: theme.Palette) ?theme.Palette {
    const names = @typeInfo(theme.Palette).@"struct".field_names;
    var out: theme.Palette = undefined;
    var done: usize = 0;
    inline for (names) |name| {
        @field(out, name) = a.dupe(u8, @field(colors, name)) catch {
            inline for (names, 0..) |prev, i| if (i < done) a.free(@field(out, prev));
            return null;
        };
        done += 1;
    }
    return out;
}
fn freePalette(colors: theme.Palette) void {
    inline for (@typeInfo(theme.Palette).@"struct".field_names) |name| a.free(@field(colors, name));
}
