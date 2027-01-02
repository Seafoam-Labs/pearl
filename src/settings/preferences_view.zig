//! Appearance and Advanced presentation for the normal application host.
//! Form extraction preserves every other Pearl preference; only Editor retains
//! drafts. Wallpaper preview/chooser never changes committed appearance.
const files = @import("file_chooser");
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const pixbuf = @import("gdkpixbuf2");
const model = @import("../config/preferences.zig");
const log = std.log.scoped(.settings);
const Editor = @import("editor.zig").Editor;
const w = @import("libpearl").widgets;
const bundle = @import("../config/appearance_bundle.zig");
const io = @import("pearl-themes").io;
const archive_writer = @import("pearl-themes").archive_writer;
const install = @import("pearl-themes").install;
const package_model = @import("libpearl").package_model;
const palette_file = @import("pearl-themes").palette_file;
const artwork = @import("../services/artwork.zig");
const a = std.heap.c_allocator;
pub const Section = struct {
    expander: *gtk.Expander,
    body: *gtk.Box,
    summary: *gtk.Label,
    fn create(host: *gtk.Box, title: [:0]const u8, description: [:0]const u8) Section {
        const expander_section = w.disclosure(title, description);
        const expander = expander_section.expander;
        expander.as(gtk.Widget).addCssClass("appearance-section");
        const summary = expander_section.summary;
        const body = w.column(8);
        // A collapsed expander drops its body from the child list, so body
        // rules must key on a class, never on child position.
        body.as(gtk.Widget).addCssClass("appearance-section-body");
        expander.setChild(body.as(gtk.Widget));
        host.append(expander.as(gtk.Widget));
        return .{ .expander = expander, .body = body, .summary = summary };
    }
};
pub const ModeChoice = struct {
    buttons: [4]*gtk.CheckButton,
    fn create(host: *gtk.Box) ModeChoice {
        const flow = w.flow(4);
        flow.setHomogeneous(1);
        flow.as(gtk.Widget).addCssClass("appearance-modes");
        var result: ModeChoice = undefined;
        const titles: [4][:0]const u8 = .{ @import("i18n").dtr("pearl", "Material"), @import("i18n").dtr("pearl", "Dynamic"), @import("i18n").dtr("pearl", "GTK"), @import("i18n").dtr("pearl", "Community") };
        const descriptions: [4][:0]const u8 = .{ @import("i18n").dtr("pearl", "Built-in colors"), @import("i18n").dtr("pearl", "Wallpaper or seed"), @import("i18n").dtr("pearl", "System theme"), @import("i18n").dtr("pearl", "Installed themes") };
        for (titles, descriptions, 0..) |title, description, i| {
            const button = gtk.CheckButton.new();
            if (i > 0) button.setGroup(result.buttons[0]);
            button.as(gtk.Widget).addCssClass("appearance-mode");
            const content = w.column(6);
            content.append(w.label(title, "settings-row-title").as(gtk.Widget));
            const subtitle = w.label(description, "pearl-secondary");
            subtitle.setMaxWidthChars(13);
            content.append(subtitle.as(gtk.Widget));
            button.setChild(content.as(gtk.Widget));
            w.name(button.as(gtk.Widget), title);
            flow.insert(button.as(gtk.Widget), -1);
            result.buttons[i] = button;
        }
        result.buttons[0].setActive(1);
        host.append(flow.as(gtk.Widget));
        return result;
    }
    pub fn getSelected(self: ModeChoice) c_uint {
        for (self.buttons, 0..) |button, i| if (button.getActive() != 0) return @intCast(i);
        return 0;
    }
    fn setSelected(self: ModeChoice, index: c_uint) void {
        self.buttons[@min(index, 3)].setActive(1);
    }
    pub fn widget(self: ModeChoice) *gtk.Widget {
        return self.buttons[self.getSelected()].as(gtk.Widget);
    }
};
pub const View = struct {
    editor: *Editor,
    window: *gtk.Window,
    host: *gtk.Box,
    raw_view: *gtk.TextView,
    raw: *gtk.TextBuffer,
    raw_insert_signal: c_ulong = 0,
    raw_changed_signal: c_ulong = 0,
    arena: std.heap.ArenaAllocator,
    prefs: model.Preferences = .{},
    shown: ?[:0]u8 = null,
    filling: bool = false,
    editing_form: bool = false,
    raw_invalid: bool = false,
    mode: ModeChoice,
    desktop_preview: *@import("appearance_preview.zig").View,
    wallpaper_summary: *gtk.Label,
    wallpaper_thumbnail: *gtk.Picture,
    background_provider: *gtk.DropDown,
    background_help: *gtk.Label,
    background_status: *gtk.Label,
    background_retry: *gtk.Button,
    /// Display selector for the wallpaper card: dropdown index 0 edits the
    /// global default; index i (i>0) edits the connector named by that row.
    wallpaper_output: *gtk.DropDown = undefined,
    image_section: Section,
    text_section: Section,
    desktop_section: Section = undefined,
    /// Desktop icon fields; the window places this box on Bar & dock.
    desktop_host: *gtk.Box = undefined,
    night_section: Section = undefined,
    qt_section: Section = undefined,
    profiles_section: Section = undefined,
    themes_section: Section = undefined,
    login_section: Section = undefined,
    clock_12h: *gtk.Switch = undefined,
    sync_borders: *gtk.Switch = undefined,
    variant: *gtk.DropDown,
    source: *gtk.DropDown,
    scheme: *gtk.DropDown,
    fit: *gtk.DropDown,
    density: *gtk.DropDown,
    entries: [4]*gtk.Entry,
    font: @import("installed_choice.zig").Choice,
    font_size: *gtk.SpinButton,
    language: *gtk.DropDown = undefined,
    language_arena: std.heap.ArenaAllocator = .init(a),
    language_codes: std.ArrayList([:0]const u8) = .empty,
    motion: *gtk.Switch,
    picture: *gtk.Picture,
    preview_note: *gtk.Label,
    preview_css: *gtk.CssProvider,
    preview_key: ?[]u8 = null,
    preview_idle: c_uint = 0,
    palette_key: ?[]u8 = null,
    palette_idle: c_uint = 0,
    preview: ?*Preview = null,
    preview_ready: bool = false,
    choose: *gtk.Button,
    picker: ?*gtk.Dialog = null,
    slideshow_enabled: *gtk.Switch = undefined,
    slideshow_folder: *gtk.Entry = undefined,
    slideshow_choose: *gtk.Button = undefined,
    slideshow_interval: *gtk.SpinButton = undefined,
    slideshow_order: *gtk.DropDown = undefined,
    slideshow_transition: *gtk.DropDown = undefined,
    slideshow_duration: *gtk.SpinButton = undefined,
    folder_picker: ?*gtk.Dialog = null,
    message: *gtk.Label,
    mode_hint: *gtk.Label,
    qt_enabled: *gtk.Switch,
    qt5: *gtk.Switch,
    qt6: *gtk.Switch,
    qt_palette: *gtk.DropDown,
    qt_font: *gtk.Switch,
    qt_icon: *gtk.Entry,
    qt_radius: *gtk.SpinButton,
    qt_motion: *gtk.Switch,
    qt_density: *gtk.Switch,
    qt_kde: *gtk.Switch,
    qt_status: *gtk.Label,
    qt_retry: *gtk.Button,
    qt_review: *gtk.Button,
    qt_reapply: *gtk.Button,
    qt_comparison: *gtk.Label,
    night_enabled: *gtk.Switch = undefined,
    desktop_enabled: *gtk.Switch = undefined,
    desktop_hidden: *gtk.Switch = undefined,
    desktop_output: *gtk.Entry = undefined,
    desktop_size: *gtk.DropDown = undefined,
    desktop_arrangement: *gtk.DropDown = undefined,
    osk_section: Section = undefined,
    /// Onscreen keyboard fields; the window places this box on Accessibility.
    osk_host: *gtk.Box = undefined,
    osk_enabled: *gtk.Switch = undefined,
    osk_auto_show: *gtk.Switch = undefined,
    osk_size: *gtk.DropDown = undefined,
    osk_number_row: *gtk.Switch = undefined,
    osk_follow_layout: *gtk.Switch = undefined,
    night_temperature: *gtk.SpinButton = undefined,
    night_schedule: *gtk.DropDown = undefined,
    night_times: [4]*gtk.SpinButton = undefined,
    night_status: *gtk.Label = undefined,
    night_resume: *gtk.Button = undefined,
    themes: *@import("themes_view.zig").View = undefined,
    profiles: *@import("profiles_view.zig").View = undefined,
    greeter_sync: *@import("greeter_sync.zig").View = undefined,
    login_editor: *@import("login_editor.zig").View = undefined,
    share_section: Section = undefined,
    share_export: *gtk.Button = undefined,
    share_import: *gtk.Button = undefined,
    share_status: *gtk.Label = undefined,
    share_picker: ?*gtk.Dialog = null,
    share_save: bool = false,

    pub fn create(window: *gtk.Window, host: *gtk.Box, editor: *Editor) !*View {
        const self = try a.create(View);
        host.as(gtk.Widget).addCssClass("appearance-view");
        host.setSpacing(12);
        const appearance = card(host);
        appearance.as(gtk.Widget).addCssClass("appearance-stage");
        const desktop_preview = try @import("appearance_preview.zig").View.create(appearance);
        const preview_note = w.label("", "pearl-secondary");
        preview_note.as(gtk.Widget).addCssClass("appearance-preview-note");
        preview_note.as(gtk.Widget).setVisible(0);
        const mode = ModeChoice.create(appearance);
        const variant = dropdown(appearance, @import("i18n").dtr("pearl", "Color variant"), &.{ "Dark", "Light" });
        const source = dropdown(appearance, @import("i18n").dtr("pearl", "Dynamic colors from"), &.{ "Seed color", "Wallpaper" });
        const scheme = dropdown(appearance, @import("i18n").dtr("pearl", "Matugen scheme"), &.{ "Content", "Expressive", "Fidelity", "Fruit salad", "Monochrome", "Neutral", "Rainbow", "Tonal spot", "Vibrant", "Smart" });
        const gtk_name = entry(appearance, @import("i18n").dtr("pearl", "GTK theme name"), 96);
        gtk_name.setPlaceholderText(@import("i18n").dtr("pearl", "System default"));
        const seed = entry(appearance, @import("i18n").dtr("pearl", "Seed color"), 7);
        seed.setPlaceholderText(@import("i18n").dtr("pearl", "#6750a4"));
        const hint = w.label("", "pearl-secondary");
        hint.as(gtk.Widget).addCssClass("appearance-mode-hint");
        appearance.append(hint.as(gtk.Widget));
        const wallpaper = appearance;
        const wallpaper_divider = gtk.Separator.new(.horizontal);
        wallpaper_divider.as(gtk.Widget).addCssClass("appearance-stage-divider");
        wallpaper.append(wallpaper_divider.as(gtk.Widget));
        const background_provider = dropdown(wallpaper, @import("i18n").dtr("pearl", "Background provider"), &.{ "Pearl", "skwd-wall-v2" });
        const background_help = w.label("", "pearl-secondary");
        background_help.setWrap(1);
        background_help.as(gtk.Widget).setMarginStart(20);
        background_help.as(gtk.Widget).setMarginEnd(20);
        background_help.as(gtk.Widget).setVisible(0);
        wallpaper.append(background_help.as(gtk.Widget));
        const background_status_row = w.row(8);
        background_status_row.as(gtk.Widget).setMarginStart(20);
        background_status_row.as(gtk.Widget).setMarginEnd(20);
        const background_status = w.label("", "pearl-secondary");
        background_status.setWrap(1);
        background_status.setSelectable(1);
        background_status.as(gtk.Widget).setHexpand(1);
        const background_retry = w.wrappingButton(@import("i18n").dtr("pearl", "Check again"));
        background_status_row.append(background_status.as(gtk.Widget));
        background_status_row.append(background_retry.as(gtk.Widget));
        background_status_row.as(gtk.Widget).setVisible(0);
        wallpaper.append(background_status_row.as(gtk.Widget));
        // Per-display selector: index 0 edits the global default, the rest edit
        // one connected display's own wallpaper override. The dropdown's string
        // list copies the labels, so the enumerated connectors are temporary.
        const wallpaper_output = blk: {
            const connectors = listConnectors(window.as(gtk.Widget).getDisplay(), a) catch @panic("OOM");
            defer {
                for (connectors) |connector| a.free(connector);
                if (connectors.len > 0) a.free(connectors);
            }
            const labels = a.alloc(?[*:0]const u8, connectors.len + 2) catch @panic("OOM");
            defer a.free(labels);
            labels[0] = @import("i18n").dtr("pearl", "All displays (default)");
            for (connectors, 0..) |connector, i| labels[i + 1] = connector.ptr;
            labels[connectors.len + 1] = null;
            break :blk gtk.DropDown.newFromStrings(@ptrCast(labels.ptr));
        };
        w.name(wallpaper_output.as(gtk.Widget), @import("i18n").dtr("pearl", "Display"));
        wallpaper_output.as(gtk.Widget).setTooltipText(@import("i18n").dtr("pearl", "Give one display its own image, fit and color. The slideshow and dynamic colors always follow the default."));
        wallpaper_output.as(gtk.Widget).setValign(.center);
        // showDisplayChoice() sets this.
        wallpaper_output.as(gtk.Widget).setVisible(0);
        const picture = desktop_preview.picture;
        w.name(picture.as(gtk.Widget), @import("i18n").dtr("pearl", "Wallpaper draft preview"));
        const wallpaper_row = w.row(16);
        wallpaper_row.as(gtk.Widget).addCssClass("appearance-wallpaper-row");
        const wallpaper_detail = w.column(8);
        wallpaper_detail.as(gtk.Widget).setValign(.center);
        wallpaper_detail.as(gtk.Widget).setHexpand(1);
        const wallpaper_actions = w.flow(2);
        wallpaper_actions.setHomogeneous(0);
        wallpaper_actions.as(gtk.Widget).setHalign(.start);
        wallpaper_actions.setColumnSpacing(8);
        wallpaper_actions.setRowSpacing(8);
        const thumbnail = gtk.Picture.new();
        thumbnail.setCanShrink(1);
        thumbnail.setContentFit(.cover);
        thumbnail.as(gtk.Widget).setSizeRequest(96, 60);
        thumbnail.as(gtk.Widget).setHalign(.start);
        thumbnail.as(gtk.Widget).addCssClass("settings-draft-preview");
        thumbnail.as(gtk.Widget).setValign(.center);
        wallpaper_row.append(thumbnail.as(gtk.Widget));
        const wallpaper_summary = w.label("", "settings-row-title");
        wallpaper_summary.setMaxWidthChars(28);
        wallpaper_summary.setSelectable(1);
        wallpaper_detail.append(wallpaper_summary.as(gtk.Widget));
        const choose = w.wrappingButton(@import("i18n").dtr("pearl", "Choose image…"));
        wallpaper_actions.insert(choose.as(gtk.Widget), -1);
        wallpaper_actions.insert(wallpaper_output.as(gtk.Widget), -1);
        wallpaper_detail.append(wallpaper_actions.as(gtk.Widget));
        wallpaper_row.append(wallpaper_detail.as(gtk.Widget));
        wallpaper.append(wallpaper_row.as(gtk.Widget));
        wallpaper.append(preview_note.as(gtk.Widget));
        const image_section = Section.create(wallpaper, @import("i18n").dtr("pearl", "Fit & slideshow"), "");
        const path = entry(image_section.body, @import("i18n").dtr("pearl", "Wallpaper image"), 1024);
        path.setPlaceholderText(@import("i18n").dtr("pearl", "No image selected"));
        const fit = dropdown(image_section.body, @import("i18n").dtr("pearl", "Wallpaper fit"), &.{ @import("i18n").dtr("pearl", "Material gradient"), @import("i18n").dtr("pearl", "Solid color"), @import("i18n").dtr("pearl", "Cover"), @import("i18n").dtr("pearl", "Contain") });
        const color = entry(image_section.body, @import("i18n").dtr("pearl", "Background color"), 7);
        // One card owns the whole wallpaper area; the slideshow is a section of it.
        // Built from locals because `self` is only assigned after every card exists.
        const slideshow = image_section.body;
        const divider = gtk.Separator.new(.horizontal);
        divider.as(gtk.Widget).setMarginTop(8);
        divider.as(gtk.Widget).setMarginBottom(8);
        slideshow.append(divider.as(gtk.Widget));
        const slideshow_enabled = toggle(slideshow, @import("i18n").dtr("pearl", "Slideshow"));
        w.describeRow(slideshow_enabled.as(gtk.Widget), @import("i18n").dtr("pearl", "Rotates through the images (and videos with skwd-wall-v2) in one folder."));
        const slideshow_folder = entry(slideshow, @import("i18n").dtr("pearl", "Image folder"), 1024);
        slideshow_folder.setPlaceholderText(@import("i18n").dtr("pearl", "No folder selected"));
        const slideshow_choose = w.wrappingButton(@import("i18n").dtr("pearl", "Choose folder…"));
        slideshow_choose.as(gtk.Widget).setHalign(.end);
        slideshow_choose.as(gtk.Widget).setMarginEnd(20);
        slideshow_choose.as(gtk.Widget).setMarginBottom(12);
        slideshow.append(slideshow_choose.as(gtk.Widget));
        const slideshow_interval = gtk.SpinButton.newWithRange(10, 86400, 10);
        row(slideshow, @import("i18n").dtr("pearl", "Change every (seconds)"), slideshow_interval.as(gtk.Widget));
        const slideshow_order = dropdown(slideshow, @import("i18n").dtr("pearl", "Order"), &.{ @import("i18n").dtr("pearl", "Sequential"), @import("i18n").dtr("pearl", "Random") });
        const slideshow_transition = dropdown(slideshow, @import("i18n").dtr("pearl", "Transition"), &.{ @import("i18n").dtr("pearl", "None"), @import("i18n").dtr("pearl", "Fade"), @import("i18n").dtr("pearl", "Slide"), @import("i18n").dtr("pearl", "Rotate"), @import("i18n").dtr("pearl", "Cover"), @import("i18n").dtr("pearl", "Random") });
        const slideshow_duration = gtk.SpinButton.newWithRange(100, 5000, 20);
        row(slideshow, @import("i18n").dtr("pearl", "Animation length (ms)"), slideshow_duration.as(gtk.Widget));
        const display_group = group(host, @import("i18n").dtr("pearl", "Text & display"));
        const apps_group = group(host, @import("i18n").dtr("pearl", "Apps and login"));
        const text_section = Section.create(display_group, @import("i18n").dtr("pearl", "Text & layout"), "");
        const language = gtk.DropDown.newFromStrings(@ptrCast(&[_]?[*:0]const u8{ @import("i18n").tr("Follow system").ptr, @import("i18n").dtr("pearl", "English"), null }));
        row(text_section.body, @import("i18n").tr("Interface language"), language.as(gtk.Widget));
        w.describeRow(language.as(gtk.Widget), @import("i18n").tr("Install language packs with your package manager. Changes take full effect after signing out and back in."));
        const typography = text_section.body;
        const font = @import("installed_choice.zig").Choice.create(.font, @import("i18n").dtr("pearl", "System default"));
        row(typography, @import("i18n").dtr("pearl", "Font family"), font.dropdown.as(gtk.Widget));
        const font_size = gtk.SpinButton.newWithRange(10, 24, 1);
        row(typography, @import("i18n").dtr("pearl", "Font size"), font_size.as(gtk.Widget));
        const density = dropdown(typography, @import("i18n").dtr("pearl", "Density"), &.{ "Comfortable", "Compact" });
        const motion = gtk.Switch.new();
        row(typography, @import("i18n").dtr("pearl", "Reduced motion"), motion.as(gtk.Widget));
        // Qt and profile controls live in their own disclosures so the border
        // toggle is not buried under a wall of integration details.
        const sync_borders = toggle(apps_group, @import("i18n").dtr("pearl", "Window borders follow Pearl theme"));
        w.describeRow(sync_borders.as(gtk.Widget), @import("i18n").dtr("pearl", "Waits for pending Aqueous edits. Turning off keeps the last colors; GTK mode pauses synchronization."));
        const profiles_section = Section.create(apps_group, @import("i18n").dtr("pearl", "Application themes"), @import("i18n").dtr("pearl", "Matugen profiles · per-application colors"));
        const qt_section = Section.create(apps_group, @import("i18n").dtr("pearl", "Qt applications"), @import("i18n").dtr("pearl", "QtEngine + Darkly · shared Qt 5 and Qt 6 configuration"));
        const qt_card = qt_section.body;
        const qt_enabled = toggle(qt_card, @import("i18n").dtr("pearl", "Manage Qt appearance"));
        w.describeRow(qt_enabled.as(gtk.Widget), @import("i18n").dtr("pearl", "One configuration for Qt 5 and Qt 6 in this account. Turning it off restores previous values you have not changed elsewhere."));
        const qt5 = toggle(qt_card, @import("i18n").dtr("pearl", "Check Qt 5"));
        const qt6 = toggle(qt_card, @import("i18n").dtr("pearl", "Check Qt 6"));
        const qt_palette = dropdown(qt_card, @import("i18n").dtr("pearl", "Qt colors"), &.{ @import("i18n").dtr("pearl", "Follow Pearl"), @import("i18n").dtr("pearl", "Static dark"), @import("i18n").dtr("pearl", "Static light") });
        const qt_font = toggle(qt_card, @import("i18n").dtr("pearl", "Synchronize font"));
        const qt_icon = entry(qt_card, @import("i18n").dtr("pearl", "Qt icon theme"), 96);
        qt_icon.setPlaceholderText(@import("i18n").dtr("pearl", "Keep existing setting"));
        const qt_radius = gtk.SpinButton.newWithRange(0, 16, 1);
        row(qt_card, @import("i18n").dtr("pearl", "Corner radius"), qt_radius.as(gtk.Widget));
        w.describeRow(qt_radius.as(gtk.Widget), @import("i18n").dtr("pearl", "0 keeps the existing value."));
        const qt_motion = toggle(qt_card, @import("i18n").dtr("pearl", "Synchronize reduced motion"));
        const qt_density = toggle(qt_card, @import("i18n").dtr("pearl", "Synchronize density"));
        const qt_kde = toggle(qt_card, @import("i18n").dtr("pearl", "Synchronize Darkly focus colors in KDE"));
        const qt_status = w.label("", "pearl-secondary");
        qt_status.setSelectable(1);
        qt_card.append(qt_status.as(gtk.Widget));
        const qt_retry = w.wrappingButton(@import("i18n").dtr("pearl", "Retry saved Qt settings"));
        qt_card.append(qt_retry.as(gtk.Widget));
        const qt_review = w.wrappingButton(@import("i18n").dtr("pearl", "Review external Qt changes"));
        qt_card.append(qt_review.as(gtk.Widget));
        const qt_comparison = w.label("", "pearl-secondary");
        qt_comparison.setSelectable(1);
        qt_card.append(qt_comparison.as(gtk.Widget));
        const qt_reapply = w.wrappingButton(@import("i18n").dtr("pearl", "Replace reviewed values with saved Qt settings"));
        qt_card.append(qt_reapply.as(gtk.Widget));
        // The card column has no spacing; match the 20px form-row inset so the
        // actions do not sit flush against the card edge.
        for ([_]*gtk.Button{ qt_retry, qt_review, qt_reapply }) |button| {
            button.as(gtk.Widget).setMarginStart(20);
            button.as(gtk.Widget).setMarginEnd(20);
            button.as(gtk.Widget).setMarginTop(4);
            button.as(gtk.Widget).setMarginBottom(4);
            button.as(gtk.Widget).setHalign(.start);
        }
        const message = w.label("", "pearl-secondary");
        host.append(message.as(gtk.Widget));
        const raw_view = gtk.TextView.new();
        raw_view.setMonospace(1);
        raw_view.setWrapMode(.word_char);
        raw_view.setTopMargin(12);
        raw_view.setBottomMargin(20);
        raw_view.setLeftMargin(24);
        raw_view.setRightMargin(24);
        w.name(raw_view.as(gtk.Widget), @import("i18n").dtr("pearl", "Full Pearl preferences JSON"));
        // The caller installs raw_view directly in Advanced's sole viewport.
        self.* = .{ .editor = editor, .window = window, .host = host, .raw_view = raw_view, .raw = raw_view.getBuffer(), .arena = .init(a), .mode = mode, .desktop_preview = desktop_preview, .wallpaper_summary = wallpaper_summary, .wallpaper_thumbnail = thumbnail, .background_provider = background_provider, .background_help = background_help, .background_status = background_status, .background_retry = background_retry, .wallpaper_output = wallpaper_output, .image_section = image_section, .text_section = text_section, .variant = variant, .source = source, .scheme = scheme, .fit = fit, .density = density, .entries = .{ gtk_name, seed, path, color }, .font = font, .font_size = font_size, .motion = motion, .picture = picture, .preview_note = preview_note, .preview_css = gtk.CssProvider.new(), .choose = choose, .message = message, .mode_hint = hint, .qt_enabled = qt_enabled, .qt5 = qt5, .qt6 = qt6, .qt_palette = qt_palette, .qt_font = qt_font, .qt_icon = qt_icon, .qt_radius = qt_radius, .qt_motion = qt_motion, .qt_density = qt_density, .qt_kde = qt_kde, .qt_status = qt_status, .qt_retry = qt_retry, .qt_review = qt_review, .qt_reapply = qt_reapply, .qt_comparison = qt_comparison, .slideshow_enabled = slideshow_enabled, .slideshow_folder = slideshow_folder, .slideshow_choose = slideshow_choose, .slideshow_interval = slideshow_interval, .slideshow_order = slideshow_order, .slideshow_transition = slideshow_transition, .slideshow_duration = slideshow_duration };
        self.language = language;
        self.qt_section = qt_section;
        self.profiles_section = profiles_section;
        const language_alloc = self.language_arena.allocator();
        try self.language_codes.appendSlice(language_alloc, &.{ "", "en" });
        const language_strings = object.ext.cast(gtk.StringList, language.getModel().?).?;
        for (try @import("i18n").installed(language_alloc)) |pack| {
            if (std.mem.eql(u8, pack.locale, "en")) continue;
            try self.language_codes.append(language_alloc, pack.locale);
            const label = if (pack.total == 0 or pack.translated == pack.total) pack.name else try std.fmt.allocPrintSentinel(language_alloc, "{s} · {d}%", .{ pack.name, @as(u64, pack.translated) * 100 / pack.total }, 0);
            language_strings.append(label);
        }
        _ = object.Object.signals.notify.connect(language.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        self.desktop_host = w.column(0);
        _ = self.desktop_host.as(object.Object).refSink();
        self.desktop_section = Section.create(self.desktop_host, @import("i18n").dtr("pearl", "Desktop icons"), "");
        const desktop = self.desktop_section.body;
        self.desktop_enabled = toggle(desktop, @import("i18n").dtr("pearl", "Show desktop icons"));
        w.describeRow(self.desktop_enabled.as(gtk.Widget), @import("i18n").dtr("pearl", "Files and application shortcuts from your Desktop folder."));
        self.desktop_output = entry(desktop, @import("i18n").dtr("pearl", "Display connector"), 128);
        self.desktop_output.setPlaceholderText(@import("i18n").dtr("pearl", "Automatic (first connected display)"));
        self.desktop_size = dropdown(desktop, @import("i18n").dtr("pearl", "Icon size"), &.{ "32", "48", "64", "96" });
        self.desktop_arrangement = dropdown(desktop, @import("i18n").dtr("pearl", "Arrangement"), &.{ @import("i18n").dtr("pearl", "Automatic · Name"), @import("i18n").dtr("pearl", "Manual") });
        self.desktop_hidden = toggle(desktop, @import("i18n").dtr("pearl", "Show hidden files"));
        for ([_]*gtk.Switch{ self.desktop_enabled, self.desktop_hidden }) |control| _ = object.Object.signals.notify.connect(control.as(object.Object), *View, selected, self, .{ .detail = "active" });
        for ([_]*gtk.DropDown{ self.desktop_size, self.desktop_arrangement }) |control| _ = object.Object.signals.notify.connect(control.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        _ = gtk.Editable.signals.changed.connect(self.desktop_output.as(gtk.Editable), *View, edited, self, .{});
        self.osk_host = w.column(0);
        _ = self.osk_host.as(object.Object).refSink();
        self.osk_section = Section.create(self.osk_host, @import("i18n").dtr("pearl", "Onscreen keyboard"), "");
        const osk = self.osk_section.body;
        self.osk_enabled = toggle(osk, @import("i18n").dtr("pearl", "Enable onscreen keyboard"));
        w.describeRow(self.osk_enabled.as(gtk.Widget), @import("i18n").dtr("pearl", "Available from the bar, control center and pearlctl. The tray stays hidden until you summon it."));
        self.osk_auto_show = toggle(osk, @import("i18n").dtr("pearl", "Show automatically when a text field is focused"));
        w.describeRow(self.osk_auto_show.as(gtk.Widget), @import("i18n").dtr("pearl", "Claims this session's input-method slot, so a third-party input method cannot run at the same time."));
        self.osk_size = dropdown(osk, @import("i18n").dtr("pearl", "Key size"), &.{ @import("i18n").dtr("pearl", "Comfortable"), @import("i18n").dtr("pearl", "Compact") });
        self.osk_number_row = toggle(osk, @import("i18n").dtr("pearl", "Number row"));
        self.osk_follow_layout = toggle(osk, @import("i18n").dtr("pearl", "Follow the active keyboard layout"));
        for ([_]*gtk.Switch{ self.osk_enabled, self.osk_auto_show, self.osk_number_row, self.osk_follow_layout }) |control| _ = object.Object.signals.notify.connect(control.as(object.Object), *View, selected, self, .{ .detail = "active" });
        _ = object.Object.signals.notify.connect(self.osk_size.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        self.night_section = Section.create(display_group, @import("i18n").dtr("pearl", "Night Light"), "");
        const night = self.night_section.body;
        self.night_enabled = toggle(night, @import("i18n").dtr("pearl", "Enable Night Light"));
        w.describeRow(self.night_enabled.as(gtk.Widget), @import("i18n").dtr("pearl", "Warmer screen colors on supported displays."));
        self.night_temperature = gtk.SpinButton.newWithRange(2500, 6500, 100);
        row(night, @import("i18n").dtr("pearl", "Color temperature (K)"), self.night_temperature.as(gtk.Widget));
        w.describeRow(self.night_temperature.as(gtk.Widget), @import("i18n").dtr("pearl", "Lower is warmer."));
        self.night_schedule = dropdown(night, @import("i18n").dtr("pearl", "Schedule"), &.{ @import("i18n").dtr("pearl", "Manual"), @import("i18n").dtr("pearl", "Custom times") });
        for (0..2) |i| {
            const time_row = w.row(4);
            const hour = gtk.SpinButton.newWithRange(0, 23, 1);
            const minute = gtk.SpinButton.newWithRange(0, 59, 1);
            w.name(hour.as(gtk.Widget), if (i == 0) @import("i18n").dtr("pearl", "Start hour") else @import("i18n").dtr("pearl", "End hour"));
            w.name(minute.as(gtk.Widget), if (i == 0) @import("i18n").dtr("pearl", "Start minute") else @import("i18n").dtr("pearl", "End minute"));
            time_row.append(hour.as(gtk.Widget));
            time_row.append(w.label(@import("i18n").dtr("pearl", ":"), null).as(gtk.Widget));
            time_row.append(minute.as(gtk.Widget));
            row(night, if (i == 0) @import("i18n").dtr("pearl", "Start (local time)") else @import("i18n").dtr("pearl", "End (local time)"), time_row.as(gtk.Widget));
            self.night_times[i * 2] = hour;
            self.night_times[i * 2 + 1] = minute;
        }
        self.night_status = w.label("", "pearl-secondary");
        night.append(self.night_status.as(gtk.Widget));
        self.night_resume = w.wrappingButton(@import("i18n").dtr("pearl", "Resume saved policy"));
        night.append(self.night_resume.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(self.night_resume, *View, resumeNight, self, .{});
        _ = object.Object.signals.notify.connect(self.night_enabled.as(object.Object), *View, selected, self, .{ .detail = "active" });
        _ = object.Object.signals.notify.connect(self.night_schedule.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        _ = gtk.SpinButton.signals.value_changed.connect(self.night_temperature, *View, spun, self, .{});
        for (self.night_times) |control| _ = gtk.SpinButton.signals.value_changed.connect(control, *View, spun, self, .{});
        self.themes_section = Section.create(appearance, @import("i18n").dtr("pearl", "Themes & customization"), @import("i18n").dtr("pearl", "Installed themes, palettes and widget styles"));
        appearance.reorderChildAfter(self.themes_section.expander.as(gtk.Widget), hint.as(gtk.Widget));
        self.themes = try @import("themes_view.zig").View.create(self.themes_section.body, editor);
        self.themes.preview_context = self;
        self.themes.preview_callback = previewPalette;
        self.share_section = Section.create(appearance, @import("i18n").dtr("pearl", "Share appearance"), @import("i18n").dtr("pearl", "Export your whole look as one file, or import a look a friend shared"));
        const share_row = w.row(8);
        self.share_export = w.wrappingButton(@import("i18n").dtr("pearl", "Export appearance…"));
        self.share_import = w.wrappingButton(@import("i18n").dtr("pearl", "Import appearance…"));
        share_row.append(self.share_export.as(gtk.Widget));
        share_row.append(self.share_import.as(gtk.Widget));
        self.share_section.body.append(share_row.as(gtk.Widget));
        self.share_status = w.label("", "pearl-secondary");
        self.share_status.setWrap(1);
        self.share_status.as(gtk.Widget).setHexpand(1);
        self.share_status.as(gtk.Widget).setHalign(.fill);
        self.share_status.as(gtk.Widget).setVisible(0);
        self.share_section.body.append(self.share_status.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(self.share_export, *View, shareExport, self, .{});
        _ = gtk.Button.signals.clicked.connect(self.share_import, *View, shareImport, self, .{});
        self.profiles = try @import("profiles_view.zig").View.create(self.profiles_section.body, editor);
        self.login_section = Section.create(apps_group, @import("i18n").dtr("pearl", "Login screen"), @import("i18n").dtr("pearl", "Preview and edit the login screen appearance"));
        self.greeter_sync = try @import("greeter_sync.zig").View.create(self.login_section.body, self, syncPreferences, null);
        self.clock_12h = gtk.Switch.new();
        self.login_editor = try @import("login_editor.zig").View.create(self.login_section.body, self.greeter_sync, self.clock_12h);
        // The editor owns the image choice and apply actions; the sync view
        // keeps only its skwd still shortcut, hosted in the editor's row.
        self.greeter_sync.choose.as(gtk.Widget).setVisible(0);
        const skwd_sync = self.greeter_sync.current.as(gtk.Widget);
        // GTK4 boxes own their children's only ref: hold one across the move
        // or remove finalizes the button before append sees it.
        _ = skwd_sync.ref();
        if (skwd_sync.getParent()) |parent| object.ext.cast(gtk.Box, parent).?.remove(skwd_sync);
        self.login_editor.buttons.append(skwd_sync);
        skwd_sync.unref();
        self.greeter_sync.root.as(gtk.Widget).setVisible(0);
        // The section header shows this status; the body keeps only the action.
        self.greeter_sync.status.as(gtk.Widget).setVisible(0);
        host.reorderChildAfter(message.as(gtk.Widget), null);
        self.sync_borders = sync_borders;
        _ = object.Object.signals.notify.connect(sync_borders.as(object.Object), *View, selected, self, .{ .detail = "active" });
        gtk.StyleContext.addProviderForDisplay(window.as(gtk.Widget).getDisplay(), self.preview_css.as(gtk.StyleProvider), 602);
        _ = gtk.Button.signals.clicked.connect(qt_retry, *View, retryQt, self, .{});
        _ = gtk.Button.signals.clicked.connect(qt_review, *View, reviewQt, self, .{});
        _ = gtk.Button.signals.clicked.connect(qt_reapply, *View, reapplyQt, self, .{});
        for ([_]*gtk.Switch{ qt_enabled, qt5, qt6, qt_font, qt_motion, qt_density, qt_kde }) |control| _ = object.Object.signals.notify.connect(control.as(object.Object), *View, selected, self, .{ .detail = "active" });
        _ = object.Object.signals.notify.connect(qt_palette.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        _ = gtk.Editable.signals.changed.connect(qt_icon.as(gtk.Editable), *View, edited, self, .{});
        _ = gtk.SpinButton.signals.value_changed.connect(qt_radius, *View, spun, self, .{});
        for (self.entries) |control| _ = gtk.Editable.signals.changed.connect(control.as(gtk.Editable), *View, edited, self, .{});
        _ = object.Object.signals.notify.connect(self.font.dropdown.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        for (mode.buttons) |control| _ = gtk.CheckButton.signals.toggled.connect(control, *View, modeChosen, self, .{});
        for ([_]*gtk.DropDown{ variant, source, scheme, fit, density }) |control| _ = object.Object.signals.notify.connect(control.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        _ = object.Object.signals.notify.connect(self.background_provider.as(object.Object), *View, providerChosen, self, .{ .detail = "selected" });
        _ = gtk.Button.signals.clicked.connect(self.background_retry, *View, backgroundRetry, self, .{});
        _ = object.Object.signals.notify.connect(self.wallpaper_output.as(object.Object), *View, displaySelected, self, .{ .detail = "selected" });
        _ = gtk.SpinButton.signals.value_changed.connect(font_size, *View, spun, self, .{});
        _ = object.Object.signals.notify.connect(motion.as(object.Object), *View, selected, self, .{ .detail = "active" });
        _ = object.Object.signals.notify.connect(self.clock_12h.as(object.Object), *View, clock12hToggled, self, .{ .detail = "active" });
        _ = gtk.Button.signals.clicked.connect(choose, *View, chooseWallpaper, self, .{});
        _ = gtk.Button.signals.clicked.connect(self.slideshow_choose, *View, chooseFolder, self, .{});
        _ = object.Object.signals.notify.connect(self.slideshow_enabled.as(object.Object), *View, selected, self, .{ .detail = "active" });
        _ = object.Object.signals.notify.connect(self.slideshow_order.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        _ = object.Object.signals.notify.connect(self.slideshow_transition.as(object.Object), *View, selected, self, .{ .detail = "selected" });
        _ = gtk.SpinButton.signals.value_changed.connect(self.slideshow_interval, *View, spun, self, .{});
        _ = gtk.SpinButton.signals.value_changed.connect(self.slideshow_duration, *View, spun, self, .{});
        _ = gtk.Editable.signals.changed.connect(self.slideshow_folder.as(gtk.Editable), *View, edited, self, .{});
        self.raw_insert_signal = gtk.TextBuffer.signals.insert_text.connect(self.raw, *View, inserting, self, .{});
        self.raw_changed_signal = gtk.TextBuffer.signals.changed.connect(self.raw, *View, rawEdited, self, .{});
        self.update();
        return self;
    }
    pub fn destroy(self: *View) void {
        self.filling = true;
        self.language_arena.deinit();
        self.themes.destroy();
        self.profiles.destroy();
        self.login_editor.destroy();
        self.greeter_sync.destroy();
        self.closePicker();
        self.closeFolderPicker();
        if (self.preview_idle != 0) _ = glib.Source.remove(self.preview_idle);
        if (self.palette_idle != 0) _ = glib.Source.remove(self.palette_idle);
        self.palette_idle = 0;
        self.cancelPreview();
        self.desktop_preview.destroy();
        gtk.StyleContext.removeProviderForDisplay(self.window.as(gtk.Widget).getDisplay(), self.preview_css.as(gtk.StyleProvider));
        self.preview_css.unref();
        if (self.shown) |s| a.free(s);
        if (self.preview_key) |s| a.free(s);
        if (self.palette_key) |s| a.free(s);
        self.arena.deinit();
        // Widget destruction disconnects callbacks before this struct is freed.
        while (self.host.as(gtk.Widget).getFirstChild()) |child| self.host.remove(child);
        if (self.desktop_host.as(gtk.Widget).getParent()) |parent| if (object.ext.cast(gtk.Box, parent)) |box| box.remove(self.desktop_host.as(gtk.Widget));
        self.desktop_host.unref();
        if (self.osk_host.as(gtk.Widget).getParent()) |parent| if (object.ext.cast(gtk.Box, parent)) |box| box.remove(self.osk_host.as(gtk.Widget));
        self.osk_host.unref();
        // raw_view remains owned by the window until its destruction; disconnect
        // its buffer callbacks explicitly because the host destroys us first.
        object.signalHandlerDisconnect(self.raw.as(object.Object), self.raw_insert_signal);
        object.signalHandlerDisconnect(self.raw.as(object.Object), self.raw_changed_signal);
        a.destroy(self);
    }
    fn syncPreferences(context: *anyopaque, alloc: std.mem.Allocator) !model.Preferences {
        const self: *View = @ptrCast(@alignCast(context));
        if (!self.editor.editable() or self.raw_invalid) return error.Unavailable;
        return model.parse(alloc, self.editor.text());
    }
    pub fn update(self: *View) void {
        self.night_status.setText(self.editor.night_summary.z());
        self.night_resume.as(gtk.Widget).setVisible(@intFromBool(self.editor.night_override));
        self.themes.update();
        self.profiles.update();
        const text_ = self.editor.text();
        const changed = self.shown == null or !std.mem.eql(u8, self.shown.?, text_);
        if (changed and !self.filling) {
            const copy = a.dupeSentinel(u8, text_, 0) catch return;
            if (self.shown) |old| a.free(old);
            self.shown = copy;
            self.filling = true;
            defer self.filling = false;
            self.raw.setText(copy, @intCast(copy.len));
            var arena = std.heap.ArenaAllocator.init(a);
            const parsed = model.parse(arena.allocator(), text_) catch null;
            if (parsed) |prefs| {
                self.arena.deinit();
                self.arena = arena;
                self.prefs = prefs;
                self.raw_invalid = false;
                if (!self.editing_form) self.fill(prefs);
            } else {
                arena.deinit();
                if (!self.editing_form) self.raw_invalid = true;
            }
            self.queuePreview();
        }
        self.qt_status.setText(self.editor.qt_summary.z());
        self.qt_comparison.setText(self.editor.qt_review_text.z());
        self.qt_reapply.as(gtk.Widget).setVisible(@intFromBool(self.editor.qt_review_digest.len == 64 and self.editor.qt_review_text.len != 0));
        self.disclose();
        self.updateWallpaperSensitivity();
        const editable = self.editor.editable();
        self.host.as(gtk.Widget).setSensitive(@intFromBool(editable and !self.raw_invalid));
        self.desktop_host.as(gtk.Widget).setSensitive(@intFromBool(editable and !self.raw_invalid));
        self.osk_host.as(gtk.Widget).setSensitive(@intFromBool(editable and !self.raw_invalid));
        self.raw_view.setEditable(@intFromBool(self.editor.online and self.editor.ready and !self.editor.state.locked and self.editor.download == .none));
        self.raw_view.as(gtk.Widget).setSensitive(@intFromBool(self.editor.ready));
        self.source.as(gtk.Widget).setSensitive(@intFromBool(self.mode.getSelected() == 1));
        self.entries[0].as(gtk.Widget).setSensitive(@intFromBool(self.mode.getSelected() == 2));
        self.entries[1].as(gtk.Widget).setSensitive(@intFromBool(self.mode.getSelected() == 1 and self.source.getSelected() == 0));
        showRow(self.source.as(gtk.Widget), self.mode.getSelected() == 1);
        showRow(self.scheme.as(gtk.Widget), self.mode.getSelected() == 1);
        showRow(self.entries[0].as(gtk.Widget), self.mode.getSelected() == 2);
        showRow(self.entries[1].as(gtk.Widget), self.mode.getSelected() == 1 and self.source.getSelected() == 0);
        // Only Dynamic has a requirement worth a line.
        self.mode_hint.as(gtk.Widget).setVisible(@intFromBool(self.mode.getSelected() == 1));
        self.mode_hint.setText(@import("i18n").dtr("pearl", "Dynamic colors need matugen 4.x."));
        self.message.setText(if (self.raw_invalid) @import("i18n").dtr("pearl", "Advanced JSON is invalid. Correct it there to use these controls.") else "");
        self.message.as(gtk.Widget).setVisible(@intFromBool(self.raw_invalid));
        self.presentation();
        self.queuePreview();
        self.queuePalettePreview();
    }
    fn disclose(self: *View) void {
        const night_on = self.night_enabled.getActive() != 0;
        for ([_]*gtk.Widget{ self.night_temperature.as(gtk.Widget), self.night_schedule.as(gtk.Widget) }) |control| showRow(control, night_on);
        for ([_]*gtk.SpinButton{ self.night_times[0], self.night_times[2] }) |hour| showRow(hour.as(gtk.Widget).getParent().?, night_on and self.night_schedule.getSelected() == 1);
        self.night_status.as(gtk.Widget).setVisible(@intFromBool(night_on));
        const icons_on = self.desktop_enabled.getActive() != 0;
        for ([_]*gtk.Widget{ self.desktop_output.as(gtk.Widget), self.desktop_size.as(gtk.Widget), self.desktop_arrangement.as(gtk.Widget), self.desktop_hidden.as(gtk.Widget) }) |control| showRow(control, icons_on);
        const osk_on = self.osk_enabled.getActive() != 0;
        for ([_]*gtk.Widget{ self.osk_auto_show.as(gtk.Widget), self.osk_size.as(gtk.Widget), self.osk_number_row.as(gtk.Widget), self.osk_follow_layout.as(gtk.Widget) }) |control| showRow(control, osk_on);
        const qt_on = self.qt_enabled.getActive() != 0;
        for ([_]*gtk.Widget{ self.qt5.as(gtk.Widget), self.qt6.as(gtk.Widget), self.qt_palette.as(gtk.Widget), self.qt_font.as(gtk.Widget), self.qt_icon.as(gtk.Widget), self.qt_radius.as(gtk.Widget), self.qt_motion.as(gtk.Widget), self.qt_density.as(gtk.Widget), self.qt_kde.as(gtk.Widget) }) |control| showRow(control, qt_on);
        for ([_]*gtk.Widget{ self.qt_status.as(gtk.Widget), self.qt_review.as(gtk.Widget) }) |control| control.setVisible(@intFromBool(qt_on));
    }
    fn presentation(self: *View) void {
        if (self.raw_invalid) return;
        const p = self.prefs;
        self.greeter_sync.setProvider(p.background.provider);
        self.login_editor.refresh(p);
        // The card previews whichever display is selected, so its override (or
        // the global default) drives the mock desktop and the summary below.
        var preview_prefs = p;
        if (self.selectedOutput()) |connector| preview_prefs.wallpaper = p.wallpaperForOutput(connector);
        if (self.editor.target.page == .appearance) self.desktop_preview.update(preview_prefs);
        if (self.themes.preview_is_draft and self.editor.theme_error.len > 0 and !self.themes.preview_cancel_requested) self.desktop_preview.status.setText(self.editor.theme_error.z());
        var buf: [1024]u8 = undefined;
        self.text_section.summary.setText(std.mem.printSentinel(&buf, "{s} · {d} px · {s}{s}", .{ if (p.font.len == 0) @import("i18n").dtr("pearl", "System font") else p.font, p.font_size, if (p.density == .compact) @import("i18n").dtr("pearl", "Compact") else @import("i18n").dtr("pearl", "Comfortable"), if (p.reduced_motion) @import("i18n").dtr("pearl", " · Reduced motion") else "" }, 0) catch "");
        self.desktop_section.summary.setText(std.mem.printSentinel(&buf, "{s} · {d} px · {s}", .{ if (p.desktop_icons.enabled) @import("i18n").dtr("pearl", "On") else @import("i18n").dtr("pearl", "Off"), p.desktop_icons.icon_size, if (@backingInt(p.desktop_icons.arrangement) == 0) @import("i18n").dtr("pearl", "Automatic arrangement") else @import("i18n").dtr("pearl", "Manual arrangement") }, 0) catch "");
        self.osk_section.summary.setText(std.mem.printSentinel(&buf, "{s} · {s}{s}", .{ if (p.osk.enabled) @import("i18n").dtr("pearl", "On") else @import("i18n").dtr("pearl", "Off"), if (p.osk.size == .compact) @import("i18n").dtr("pearl", "Compact") else @import("i18n").dtr("pearl", "Comfortable"), if (p.osk.auto_show) @import("i18n").dtr("pearl", " · Auto-show") else "" }, 0) catch "");
        const night_summary = self.editor.night_summary.slice();
        self.night_section.summary.setText(if (night_summary.len > 0) std.mem.printSentinel(&buf, "{s}", .{night_summary[0 .. std.mem.indexOfScalar(u8, night_summary, '\n') orelse night_summary.len]}, 0) catch "" else if (p.night_light.enabled) @import("i18n").dtr("pearl", "On · warmer screen colors") else @import("i18n").dtr("pearl", "Off · warmer screen colors on supported displays"));
        var qt_attention = false;
        for ([_][]const u8{ "failed", "conflict", "missing_dependency", "restore_incomplete", "Restart", "Log in" }) |needle| if (std.mem.indexOf(u8, self.editor.qt_summary.slice(), needle) != null) {
            qt_attention = true;
            break;
        };
        self.qt_retry.as(gtk.Widget).setVisible(@intFromBool(qt_attention and self.qt_enabled.getActive() != 0));
        self.qt_section.summary.setText(if (self.editor.qt_review_text.len > 0) @import("i18n").dtr("pearl", "External Qt changes need review") else if (qt_attention) @import("i18n").dtr("pearl", "Qt needs attention · expand to review status") else @import("i18n").dtr("pearl", "QtEngine + Darkly · shared Qt 5 and Qt 6 configuration"));
        self.themes_section.summary.setText(if (self.editor.theme_error.len > 0 and !self.editor.application_command) self.editor.theme_error.z() else std.mem.span(self.themes.selection.getText()));
        self.profiles_section.summary.setText(if (self.editor.application_command and self.editor.theme_error.len > 0) self.editor.theme_error.z() else @import("i18n").dtr("pearl", "Matugen profiles · per-application colors"));
        self.login_section.summary.setText(std.mem.span(self.greeter_sync.status.getText()));
        const fit_names: [4][:0]const u8 = .{ @import("i18n").dtr("pearl", "Material gradient"), @import("i18n").dtr("pearl", "Solid color"), @import("i18n").dtr("pearl", "Cover"), @import("i18n").dtr("pearl", "Contain") };
        const wp = preview_prefs.wallpaper;
        const fit_name = fit_names[@backingInt(wp.mode)];
        const filename = if (wp.path.len > 0) std.fs.path.basename(wp.path) else @import("i18n").dtr("pearl", "No image selected");
        const draft_skwd = p.background.provider == .skwd_wall_v2;
        const applied_skwd = self.editor.background_provider == .skwd_wall_v2;
        self.background_help.as(gtk.Widget).setVisible(@intFromBool(draft_skwd));
        self.background_help.setText(if (applied_skwd) @import("i18n").dtr("pearl", "skwd-wall-v2 controls fit, placement, transitions, video and Wallpaper Engine rendering and audio. Pearl's picker and slideshow choose items; Pearl's fit and crop controls apply only to the Pearl fallback.") else @import("i18n").dtr("pearl", "Apply & save to switch the background renderer. Pearl's picker and slideshow remain the selection source."));
        if (draft_skwd) {
            if (p.background.item) |item| {
                switch (item.kind) {
                    .we => self.wallpaper_summary.setText(std.mem.printSentinel(&buf, "skwd-wall-v2 · Wallpaper Engine {s}", .{item.we_id}, 0) catch "skwd-wall-v2"),
                    .video => self.wallpaper_summary.setText(std.mem.printSentinel(&buf, "skwd-wall-v2 · {s}", .{std.fs.path.basename(item.path)}, 0) catch "skwd-wall-v2"),
                    .static => self.wallpaper_summary.setText(std.mem.printSentinel(&buf, "skwd-wall-v2 · {s}", .{std.fs.path.basename(item.path)}, 0) catch "skwd-wall-v2"),
                }
            } else self.wallpaper_summary.setText(@import("i18n").dtr("pearl", "skwd-wall-v2 · No item selected"));
            self.image_section.summary.setText(std.mem.printSentinel(&buf, "skwd-wall-v2 · {s}", .{if (p.wallpaper.slideshow.enabled) @import("i18n").dtr("pearl", "Slideshow on") else @import("i18n").dtr("pearl", "Slideshow off")}, 0) catch "skwd-wall-v2");
        } else {
            self.wallpaper_summary.setText(if (@backingInt(wp.mode) < 2) fit_name else std.mem.printSentinel(&buf, "{s}", .{filename}, 0) catch fit_name);
            self.image_section.summary.setText(std.mem.printSentinel(&buf, "{s} · {s}", .{ fit_name, if (p.wallpaper.slideshow.enabled) @import("i18n").dtr("pearl", "Slideshow on") else @import("i18n").dtr("pearl", "Slideshow off") }, 0) catch fit_name);
        }
        // Status and retry are only shown once the applied provider is skwd;
        // a Pearl-applied shell is never probed from Settings.
        self.background_status.as(gtk.Widget).getParent().?.setVisible(@intFromBool(applied_skwd));
        if (applied_skwd) {
            var status_buffer: [2048]u8 = undefined;
            self.background_status.setText(self.backgroundStatusText(&status_buffer));
            self.background_retry.as(gtk.Widget).setSensitive(@intFromBool(self.editor.online and self.editor.ready and !self.editor.state.locked));
        }
    }
    fn backgroundStatusText(self: *View, buffer: []u8) [:0]const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        switch (self.editor.background_availability) {
            .pearl => writer.print("{s}", .{@import("i18n").dtr("pearl", "Pearl")}) catch return "",
            .checking => writer.print("{s}", .{@import("i18n").dtr("pearl", "Checking skwd-walld…")}) catch return "",
            .connected => {
                if (self.editor.background_version.len > 0) writer.print("{s} {s}", .{ @import("i18n").dtr("pearl", "Connected to skwd-walld"), self.editor.background_version.slice() }) catch return "";
                if (self.editor.background_version.len == 0) writer.print("{s}", .{@import("i18n").dtr("pearl", "Connected to skwd-walld")}) catch return "";
                if (self.editor.background_applying) writer.print("\n{s}", .{@import("i18n").dtr("pearl", "Applying selection…")}) catch {};
                if (self.editor.background_error.len > 0) writer.print("\n{s}", .{self.editor.background_error.slice()}) catch {};
                if (self.editor.background_outputs.len > 0) writer.print("\n{s}", .{std.mem.trimEnd(u8, self.editor.background_outputs.slice(), "\n")}) catch {};
            },
            .unsupported => {
                writer.print("{s}", .{@import("i18n").dtr("pearl", "skwd-walld uses an unsupported skwd-wall protocol version.")}) catch return "";
                if (self.editor.background_error.len > 0) writer.print("\n{s}", .{self.editor.background_error.slice()}) catch {};
            },
            .unavailable => {
                writer.print("{s}", .{@import("i18n").dtr("pearl", "skwd-walld is unavailable. Start it with: systemctl --user enable --now skwd-walld.service")}) catch return "";
                if (self.editor.background_error.len > 0 and std.mem.indexOf(u8, self.editor.background_error.slice(), "systemctl") == null) writer.print("\n{s}", .{self.editor.background_error.slice()}) catch {};
            },
        }
        const buffered = writer.buffered();
        const end = @min(buffered.len, buffer.len - 1);
        buffer[end] = 0;
        return buffer[0..end :0];
    }
    fn providerChosen(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        const to_skwd = self.background_provider.getSelected() == 1;
        self.filling = true;
        const path = if (to_skwd) blk: {
            if (self.prefs.background.item) |item| break :blk if (item.kind == .we) "" else item.path;
            break :blk self.prefs.wallpaper.path;
        } else self.prefs.wallpaper.path;
        self.entries[2].as(gtk.Editable).setText(self.arena.allocator().dupeSentinel(u8, path, 0) catch "");
        self.filling = false;
        self.saveForm();
    }
    fn backgroundRetry(_: *gtk.Button, self: *View) callconv(.c) void {
        self.editor.retryBackground();
    }
    fn modeChosen(button: *gtk.CheckButton, self: *View) callconv(.c) void {
        if (button.getActive() == 0 or self.filling) return;
        // Community needs a concrete selection. Keep the valid current draft
        // while opening its picker, rather than stranding it in an invalid mode.
        if (self.mode.getSelected() == 3 and self.prefs.theme.package_id.len == 0 and self.prefs.theme.palette_id.len == 0) {
            self.filling = true;
            self.mode.setSelected(@backingInt(self.prefs.theme.mode));
            self.filling = false;
            self.themes_section.expander.setExpanded(1);
            _ = self.themes_section.expander.as(gtk.Widget).grabFocus();
            return;
        }
        self.saveForm();
        if (self.mode.getSelected() == 3) self.themes_section.expander.setExpanded(1);
    }
    fn previewPalette(context: *anyopaque, palette: ?@import("libpearl").theme.Palette) void {
        const self: *View = @ptrCast(@alignCast(context));
        self.desktop_preview.palette(palette, self.prefs.theme.mode == .gtk);
        self.login_editor.palette(palette);
    }
    fn fill(self: *View, prefs: model.Preferences) void {
        var language_index: ?usize = null;
        for (self.language_codes.items, 0..) |code, i| if (std.mem.eql(u8, code, prefs.language)) {
            language_index = i;
            break;
        };
        if (language_index == null) {
            const alloc = self.language_arena.allocator();
            const code = alloc.dupeSentinel(u8, prefs.language, 0) catch return;
            const label = @import("i18n").fmtAlloc(alloc, "{s} (language pack not installed)", .{code}) catch return;
            language_index = self.language_codes.items.len;
            self.language_codes.append(alloc, code) catch return;
            object.ext.cast(gtk.StringList, self.language.getModel().?).?.append(label);
        }
        self.language.setSelected(@intCast(language_index.?));
        self.desktop_enabled.setActive(@intFromBool(prefs.desktop_icons.enabled));
        self.desktop_hidden.setActive(@intFromBool(prefs.desktop_icons.show_hidden));
        self.desktop_output.as(gtk.Editable).setText(self.arena.allocator().dupeSentinel(u8, prefs.desktop_icons.output, 0) catch "");
        self.desktop_size.setSelected(@intCast(std.mem.indexOfScalar(u16, &@import("../desktop/icons/model.zig").sizes, prefs.desktop_icons.icon_size) orelse 1));
        self.desktop_arrangement.setSelected(@backingInt(prefs.desktop_icons.arrangement));
        self.osk_enabled.setActive(@intFromBool(prefs.osk.enabled));
        self.osk_auto_show.setActive(@intFromBool(prefs.osk.auto_show));
        self.osk_size.setSelected(@backingInt(prefs.osk.size));
        self.osk_number_row.setActive(@intFromBool(prefs.osk.number_row));
        self.osk_follow_layout.setActive(@intFromBool(prefs.osk.follow_layout));
        self.night_enabled.setActive(@intFromBool(prefs.night_light.enabled));
        self.night_temperature.setValue(@floatFromInt(prefs.night_light.temperature_kelvin));
        self.night_schedule.setSelected(@backingInt(prefs.night_light.schedule));
        const night_times = [_]u16{ prefs.night_light.start_minute / 60, prefs.night_light.start_minute % 60, prefs.night_light.end_minute / 60, prefs.night_light.end_minute % 60 };
        for (self.night_times, night_times) |control, number| control.setValue(@floatFromInt(number));
        self.mode.setSelected(switch (prefs.theme.mode) {
            .static => 0,
            .dynamic => 1,
            .gtk => 2,
            .package => 3,
        });
        self.sync_borders.setActive(@intFromBool(prefs.theme.sync_borders));
        self.variant.setSelected(@backingInt(prefs.theme.variant));
        self.source.setSelected(@backingInt(prefs.theme.source));
        self.scheme.setSelected(@backingInt(prefs.theme.scheme));
        self.density.setSelected(@backingInt(prefs.density));
        for ([_]*gtk.Entry{ self.entries[0], self.entries[1] }, [_][]const u8{ prefs.theme.gtk_name, prefs.theme.seed }) |control, value| control.as(gtk.Editable).setText(self.arena.allocator().dupeSentinel(u8, value, 0) catch "");
        self.background_provider.setSelected(if (prefs.background.provider == .skwd_wall_v2) 1 else 0);
        self.font.set(prefs.font);
        self.fillWallpaper(prefs);
        self.font_size.setValue(@floatFromInt(prefs.font_size));
        self.motion.setActive(@intFromBool(prefs.reduced_motion));
        self.clock_12h.setActive(@intFromBool(prefs.login.clock_12h));
        self.qt_enabled.setActive(@intFromBool(prefs.qt.enabled));
        self.qt5.setActive(@intFromBool(prefs.qt.targets.qt5));
        self.qt6.setActive(@intFromBool(prefs.qt.targets.qt6));
        self.qt_palette.setSelected(@backingInt(prefs.qt.palette));
        self.qt_font.setActive(@intFromBool(prefs.qt.sync_font));
        self.qt_icon.as(gtk.Editable).setText(self.arena.allocator().dupeSentinel(u8, prefs.qt.icon_theme, 0) catch "");
        self.qt_radius.setValue(@floatFromInt(prefs.qt.darkly.corner_radius orelse 0));
        self.qt_motion.setActive(@intFromBool(prefs.qt.darkly.sync_reduced_motion));
        self.qt_kde.setActive(@intFromBool(prefs.qt.darkly.sync_kde_colors));
        self.qt_density.setActive(@intFromBool(prefs.qt.darkly.sync_density));
    }
    /// The connector whose override the wallpaper controls currently edit, or
    /// null when the dropdown is on "All displays" (the global default).
    fn selectedOutput(self: *const View) ?[]const u8 {
        const index = self.wallpaper_output.getSelected();
        // Index 0 is "All displays (default)"; every later row's label is the
        // connector it edits, read back from the dropdown's own string list.
        if (index == 0) return null;
        const strings = object.ext.cast(gtk.StringList, self.wallpaper_output.getModel().?) orelse return null;
        const label = strings.getString(index) orelse return null;
        return std.mem.span(label);
    }
    /// One display needs no choice, unless it already has its own override.
    fn showDisplayChoice(self: *View, prefs: model.Preferences) void {
        const strings = object.ext.cast(gtk.StringList, self.wallpaper_output.getModel().?) orelse return;
        const count = self.wallpaper_output.getModel().?.getNItems();
        var visible = count > 2;
        var index: c_uint = 1;
        while (!visible and index < count) : (index += 1) {
            const connector = std.mem.span(strings.getString(index) orelse continue);
            for (prefs.outputs) |output| if (output.wallpaper != null and std.mem.eql(u8, output.connector, connector)) {
                visible = true;
            };
        }
        self.wallpaper_output.as(gtk.Widget).setVisible(@intFromBool(visible));
    }
    /// Fills the wallpaper controls for the currently selected display: its own
    /// override when one is chosen, else the global default. The slideshow is
    /// global-only, so it always reflects the default and is disabled per-display.
    fn fillWallpaper(self: *View, prefs: model.Preferences) void {
        self.showDisplayChoice(prefs);
        const alloc = self.arena.allocator();
        const wp = if (self.selectedOutput()) |connector| prefs.wallpaperForOutput(connector) else prefs.wallpaper;
        self.fit.setSelected(@backingInt(wp.mode));
        const display_path: []const u8 = if (prefs.background.provider == .skwd_wall_v2 and self.selectedOutput() == null) blk: {
            if (prefs.background.item) |item| break :blk if (item.kind == .we) "" else item.path;
            break :blk wp.path;
        } else wp.path;
        self.entries[2].as(gtk.Editable).setText(alloc.dupeSentinel(u8, display_path, 0) catch "");
        self.entries[3].as(gtk.Editable).setText(alloc.dupeSentinel(u8, wp.color, 0) catch "");
        self.slideshow_enabled.setActive(@intFromBool(prefs.wallpaper.slideshow.enabled));
        self.slideshow_folder.as(gtk.Editable).setText(alloc.dupeSentinel(u8, prefs.wallpaper.slideshow.folder, 0) catch "");
        self.slideshow_interval.setValue(@floatFromInt(prefs.wallpaper.slideshow.interval_seconds));
        self.slideshow_order.setSelected(@backingInt(prefs.wallpaper.slideshow.order));
        self.slideshow_transition.setSelected(@backingInt(prefs.wallpaper.slideshow.transition));
        self.slideshow_duration.setValue(@floatFromInt(prefs.wallpaper.slideshow.transition_ms));
        self.updateWallpaperSensitivity();
    }
    /// The slideshow belongs to the global default only; grey it out while a
    /// single display's override is being edited, and keep its timing controls
    /// off unless the slideshow is enabled.
    fn updateWallpaperSensitivity(self: *View) void {
        const per_display = self.selectedOutput() != null;
        self.slideshow_enabled.as(gtk.Widget).setSensitive(@intFromBool(!per_display));
        const slideshow_on = self.slideshow_enabled.getActive() != 0 and !per_display;
        for ([_]*gtk.Widget{ self.slideshow_folder.as(gtk.Widget), self.slideshow_interval.as(gtk.Widget), self.slideshow_order.as(gtk.Widget), self.slideshow_transition.as(gtk.Widget), self.slideshow_duration.as(gtk.Widget) }) |control| showRow(control, slideshow_on);
        self.slideshow_choose.as(gtk.Widget).setVisible(@intFromBool(slideshow_on));
        // skwd owns fit and placement; keep picker and slideshow active.
        const skwd_applied = self.editor.background_provider == .skwd_wall_v2;
        self.fit.as(gtk.Widget).setSensitive(@intFromBool(!skwd_applied));
        self.entries[3].as(gtk.Widget).setSensitive(@intFromBool(!skwd_applied));
    }
    /// Switching display re-points the controls at that display's wallpaper; it
    /// must not save, or the outgoing display's values would land on the new one.
    fn displaySelected(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (self.filling) return;
        self.filling = true;
        defer self.filling = false;
        self.fillWallpaper(self.prefs);
        self.presentation();
        self.queuePreview();
    }
    fn saveForm(self: *View) void {
        if (self.filling or !self.editor.editable() or self.raw_invalid) return;
        var prefs = self.prefs;
        prefs.desktop_icons = .{ .enabled = self.desktop_enabled.getActive() != 0, .show_hidden = self.desktop_hidden.getActive() != 0, .output = text(self.desktop_output), .icon_size = @import("../desktop/icons/model.zig").sizes[@min(3, self.desktop_size.getSelected())], .arrangement = @fromBackingInt(@intCast(self.desktop_arrangement.getSelected())) };
        // Field-wise like qt: the form has no layout picker, so the saved
        // fallback layout must survive a save.
        prefs.osk.enabled = self.osk_enabled.getActive() != 0;
        prefs.osk.auto_show = self.osk_auto_show.getActive() != 0;
        prefs.osk.size = @fromBackingInt(@intCast(self.osk_size.getSelected()));
        prefs.osk.number_row = self.osk_number_row.getActive() != 0;
        prefs.osk.follow_layout = self.osk_follow_layout.getActive() != 0;
        prefs.night_light = .{
            .enabled = self.night_enabled.getActive() != 0,
            .temperature_kelvin = @intCast(self.night_temperature.getValueAsInt()),
            .schedule = @fromBackingInt(@intCast(self.night_schedule.getSelected())),
            .start_minute = @intCast(self.night_times[0].getValueAsInt() * 60 + self.night_times[1].getValueAsInt()),
            .end_minute = @intCast(self.night_times[2].getValueAsInt() * 60 + self.night_times[3].getValueAsInt()),
        };
        prefs.theme.mode = switch (self.mode.getSelected()) {
            1 => .dynamic,
            2 => .gtk,
            3 => .package,
            else => .static,
        };
        prefs.theme.sync_borders = self.sync_borders.getActive() != 0;
        prefs.theme.variant = @fromBackingInt(@intCast(self.variant.getSelected()));
        prefs.theme.source = @fromBackingInt(@intCast(self.source.getSelected()));
        prefs.theme.scheme = @fromBackingInt(@intCast(self.scheme.getSelected()));
        prefs.theme.gtk_name = text(self.entries[0]);
        prefs.theme.seed = text(self.entries[1]);
        // A rotating image is only visible in an image fit, so enabling the
        // slideshow moves a gradient or solid fit to cover rather than failing.
        const bg = @import("../config/background_policy.zig");
        const slideshow_on = self.slideshow_enabled.getActive() != 0;
        const chosen_fit = self.fit.getSelected();
        const new_path = text(self.entries[2]);
        const new_color = text(self.entries[3]);
        const old_provider = prefs.background.provider;
        const provider: bg.Provider = if (self.background_provider.getSelected() == 1) .skwd_wall_v2 else .pearl;
        prefs.background.provider = provider;
        const slideshow: @TypeOf(prefs.wallpaper.slideshow) = .{
            .enabled = slideshow_on,
            .folder = text(self.slideshow_folder),
            .interval_seconds = @intCast(self.slideshow_interval.getValueAsInt()),
            .order = @fromBackingInt(@intCast(self.slideshow_order.getSelected())),
            .transition = @fromBackingInt(@intCast(self.slideshow_transition.getSelected())),
            .transition_ms = @intCast(self.slideshow_duration.getValueAsInt()),
        };
        if (self.selectedOutput()) |connector| {
            // Editing one display's override. The slideshow stays on the global
            // default, and a save must not drop placements the shell recorded.
            const override: model.Wallpaper = .{
                .mode = @fromBackingInt(@intCast(chosen_fit)),
                .path = new_path,
                .color = new_color,
                .crops = prefs.wallpaperForOutput(connector).crops,
            };
            prefs.outputs = setOutputWallpaper(self.arena.allocator(), prefs.outputs, connector, override) catch {
                self.rejectForm();
                return;
            };
        } else {
            const requested_fit: @TypeOf(prefs.wallpaper.mode) = @fromBackingInt(@intCast(if (slideshow_on and chosen_fit != 2 and chosen_fit != 3) @as(c_uint, 2) else chosen_fit));
            if (provider == .pearl) {
                prefs.wallpaper = .{
                    .mode = requested_fit,
                    .path = new_path,
                    .color = new_color,
                    .crops = prefs.wallpaper.crops,
                    .slideshow = slideshow,
                };
            } else {
                // Switching to skwd retains the saved item. If there is none,
                // an unchanged Pearl fallback path initializes skwd on connect
                // instead of recording a synthetic picker item.
                const keep_fallback_only = old_provider == .pearl and prefs.background.item == null and std.mem.eql(u8, new_path, prefs.wallpaper.path);
                const existing_we = if (prefs.background.item) |item| item.kind == .we else false;
                if (keep_fallback_only) {
                    prefs.wallpaper = .{ .mode = requested_fit, .path = new_path, .color = new_color, .crops = prefs.wallpaper.crops, .slideshow = slideshow };
                } else if (new_path.len == 0) {
                    if (existing_we) {
                        prefs.wallpaper = .{ .mode = requested_fit, .path = prefs.wallpaper.path, .color = new_color, .crops = prefs.wallpaper.crops, .slideshow = slideshow };
                    } else {
                        const had_item = prefs.background.item != null;
                        prefs.background.item = null;
                        prefs.wallpaper = .{ .mode = requested_fit, .path = if (had_item) prefs.wallpaper.path else new_path, .color = new_color, .crops = prefs.wallpaper.crops, .slideshow = slideshow };
                    }
                } else {
                    const selected_item = bg.itemForPath(new_path);
                    prefs.background.item = selected_item;
                    if (selected_item.kind == .static) {
                        var mode = requested_fit;
                        if (mode != .cover and mode != .contain) mode = .cover;
                        prefs.wallpaper = .{ .mode = mode, .path = new_path, .color = new_color, .crops = prefs.wallpaper.crops, .slideshow = slideshow };
                    } else {
                        // Video/WE items never enter Pearl's PNG/JPEG wallpaper path.
                        prefs.wallpaper = .{ .mode = prefs.wallpaper.mode, .path = prefs.wallpaper.path, .color = new_color, .crops = prefs.wallpaper.crops, .slideshow = slideshow };
                    }
                }
            }
        }
        prefs.font = self.font.text();
        prefs.language = self.language_codes.items[@min(self.language.getSelected(), self.language_codes.items.len - 1)];
        prefs.font_size = @intCast(self.font_size.getValueAsInt());
        prefs.density = @fromBackingInt(@intCast(self.density.getSelected()));
        prefs.reduced_motion = self.motion.getActive() != 0;
        prefs.login.clock_12h = self.clock_12h.getActive() != 0;
        prefs.qt.enabled = self.qt_enabled.getActive() != 0;
        prefs.qt.targets = .{ .qt5 = self.qt5.getActive() != 0, .qt6 = self.qt6.getActive() != 0 };
        prefs.qt.palette = @fromBackingInt(@intCast(self.qt_palette.getSelected()));
        prefs.qt.sync_font = self.qt_font.getActive() != 0;
        prefs.qt.icon_theme = text(self.qt_icon);
        const radius = self.qt_radius.getValueAsInt();
        prefs.qt.darkly.corner_radius = if (radius == 0) null else @intCast(radius);
        prefs.qt.darkly.sync_reduced_motion = self.qt_motion.getActive() != 0;
        prefs.qt.darkly.sync_kde_colors = self.qt_kde.getActive() != 0;
        prefs.qt.darkly.sync_density = self.qt_density.getActive() != 0;
        const json = std.json.Stringify.valueAlloc(a, prefs, .{ .whitespace = .indent_2 }) catch {
            self.rejectForm();
            return;
        };
        defer a.free(json);
        self.editing_form = true;
        defer self.editing_form = false;
        self.editor.edit(json) catch {
            self.rejectForm();
        };
    }
    fn rejectForm(self: *View) void {
        self.filling = true;
        self.fill(self.prefs);
        self.filling = false;
        self.editor.error_code.set("OutOfMemory");
        self.editor.notify(self.editor.context, .changed);
    }
    fn resumeNight(_: *gtk.Button, self: *View) callconv(.c) void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const params = std.json.Stringify.valueAlloc(alloc, .{ .generation = @import("editor_protocol.zig").num(self.editor.night_generation), .action = "resume" }, .{}) catch return;
        const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, params, .{}) catch return;
        self.editor.liveAction(.@"night-light.action", value) catch |err| {
            self.editor.error_code.set(@errorName(err));
        };
    }
    fn retryQt(_: *gtk.Button, self: *View) callconv(.c) void {
        self.editor.retryQt(.@"qt.retry");
    }
    fn reviewQt(_: *gtk.Button, self: *View) callconv(.c) void {
        self.editor.retryQt(.@"qt.review");
    }
    fn reapplyQt(_: *gtk.Button, self: *View) callconv(.c) void {
        self.editor.retryQt(.@"qt.reapply");
    }
    fn edited(_: *gtk.Editable, self: *View) callconv(.c) void {
        self.saveForm();
    }
    fn selected(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        self.saveForm();
    }
    fn clock12hToggled(_: *object.Object, _: *object.ParamSpec, self: *View) callconv(.c) void {
        if (@import("build_options").test_hooks) log.info("event=settings-clock-12h-toggled active={}", .{self.clock_12h.getActive() != 0});
        if (self.filling or !self.editor.editable()) return;
        // Draft-only: the login editor preview updates through the form save;
        // the greeter config changes on its authenticated Apply action.
        self.saveForm();
    }
    fn spun(_: *gtk.SpinButton, self: *View) callconv(.c) void {
        self.saveForm();
    }
    fn inserting(buffer: *gtk.TextBuffer, _: *gtk.TextIter, _: [*:0]u8, length: c_int, self: *View) callconv(.c) void {
        if (self.filling) return;
        const bytes = rawText(buffer);
        defer glib.free(bytes);
        if (length < 0 or std.mem.span(bytes).len + @as(usize, @intCast(length)) > model.max_bytes) {
            object.signalStopEmissionByName(buffer.as(object.Object), "insert-text");
            self.editor.error_code.set("DocumentTooLarge");
            self.editor.notify(self.editor.context, .changed);
        }
    }
    fn rawEdited(buffer: *gtk.TextBuffer, self: *View) callconv(.c) void {
        if (self.filling) return;
        const bytes = rawText(buffer);
        defer glib.free(bytes);
        // Avoid resetting the buffer/selection during its own changed signal.
        self.filling = true;
        self.editor.edit(std.mem.span(bytes)) catch |err| {
            // Reject visibly: never leave GTK text that the coordinator cannot
            // flush on close. An explicit byte count permits the borrowed slice.
            const previous = self.editor.text();
            buffer.setText(@ptrCast(previous.ptr), @intCast(previous.len));
            self.filling = false;
            self.editor.error_code.set(@errorName(err));
            self.editor.notify(self.editor.context, .changed);
            return;
        };
        self.filling = false;
        if (self.shown) |old| a.free(old);
        self.shown = a.dupeSentinel(u8, std.mem.span(bytes), 0) catch null;
        var arena = std.heap.ArenaAllocator.init(a);
        const prefs = model.parse(arena.allocator(), std.mem.span(bytes)) catch null;
        if (prefs) |value| {
            self.arena.deinit();
            self.arena = arena;
            self.prefs = value;
            self.filling = true;
            self.fill(value);
            self.filling = false;
            self.raw_invalid = false;
            self.queuePreview();
        } else {
            arena.deinit();
            self.raw_invalid = true;
        }
        self.update();
    }
    pub fn closePicker(self: *View) void {
        if (self.picker) |picker| {
            self.picker = null;
            picker.as(gtk.Window).destroy();
            picker.unref();
        }
    }
    fn chooseWallpaper(_: *gtk.Button, self: *View) callconv(.c) void {
        if (!self.editor.editable()) return;
        if (self.picker) |picker| {
            picker.as(gtk.Window).present();
            return;
        }
        const picker = files.create(@import("i18n").dtr("pearl", "Choose wallpaper image"), .open);
        files.setStateKey(picker, "first-party/wallpaper-image");
        self.picker = picker;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(self.window);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        files.setLocalOnly(picker, 1);
        const dialog = picker.as(gtk.Dialog);
        const skwd_draft = self.background_provider.getSelected() == 1;
        const filter = gtk.FileFilter.new();
        filter.setName(if (skwd_draft) @import("i18n").dtr("pearl", "Images and videos") else @import("i18n").dtr("pearl", "PNG and JPEG images"));
        filter.addMimeType("image/png");
        filter.addMimeType("image/jpeg");
        if (skwd_draft) {
            for ([_][:0]const u8{ "video/mp4", "video/webm", "video/x-matroska", "video/quicktime", "video/x-msvideo", "video/mpeg", "video/ogg", "video/x-m4v" }) |mime| filter.addMimeType(mime);
            for ([_][:0]const u8{ "*.mp4", "*.webm", "*.mkv", "*.mov", "*.avi", "*.m4v", "*.mpg", "*.mpeg", "*.ogv", "*.3gp", "*.ts" }) |pattern| filter.addPattern(pattern);
        }
        files.addFilter(picker, filter);
        filter.unref();
        const current = self.entries[2].as(gtk.Editable).getText();
        if (current[0] == '/') {
            const file = gio.File.newForPath(current);
            defer file.unref();
            files.setFile(picker, file);
        }
        _ = gtk.Dialog.signals.response.connect(dialog, *View, wallpaperChosen, self, .{});
        window.present();
    }
    fn wallpaperChosen(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        defer self.closePicker();
        if (response != @backingInt(gtk.ResponseType.accept) or !self.editor.editable()) return;
        const file = files.getFile(dialog) orelse return;
        defer file.unref();
        const path = file.getPath() orelse {
            self.message.setText(@import("i18n").dtr("pearl", "Choose an image stored on this computer."));
            self.message.as(gtk.Widget).setVisible(1);
            return;
        };
        defer glib.free(path);
        if (std.mem.span(path).len > 1024 or !std.unicode.utf8ValidateSlice(std.mem.span(path))) {
            self.message.setText(@import("i18n").dtr("pearl", "The image path is too long or is not valid UTF-8."));
            self.message.as(gtk.Widget).setVisible(1);
            return;
        }
        self.filling = true;
        self.entries[2].as(gtk.Editable).setText(path);
        const skwd_draft = self.background_provider.getSelected() == 1;
        if (!(skwd_draft and @import("../config/background_policy.zig").isVideoPath(std.mem.span(path)))) {
            self.fit.setSelected(@backingInt(@as(model.Wallpaper, .{ .mode = .cover }).mode));
        }
        self.filling = false;
        self.saveForm();
    }
    pub fn closeFolderPicker(self: *View) void {
        if (self.folder_picker) |picker| {
            self.folder_picker = null;
            picker.as(gtk.Window).destroy();
            picker.unref();
        }
    }
    fn chooseFolder(_: *gtk.Button, self: *View) callconv(.c) void {
        if (!self.editor.editable()) return;
        if (self.folder_picker) |picker| {
            picker.as(gtk.Window).present();
            return;
        }
        const picker = files.create(@import("i18n").dtr("pearl", "Choose wallpaper folder"), .select_folder);
        files.setStateKey(picker, "first-party/wallpaper-folder");
        self.folder_picker = picker;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(self.window);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        files.setLocalOnly(picker, 1);
        const dialog = picker.as(gtk.Dialog);
        const current = self.slideshow_folder.as(gtk.Editable).getText();
        if (current[0] == '/') {
            const file = gio.File.newForPath(current);
            defer file.unref();
            files.setFile(picker, file);
        }
        _ = gtk.Dialog.signals.response.connect(dialog, *View, folderChosen, self, .{});
        window.present();
    }
    fn folderChosen(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        defer self.closeFolderPicker();
        if (response != @backingInt(gtk.ResponseType.accept) or !self.editor.editable()) return;
        const file = files.getFile(dialog) orelse return;
        defer file.unref();
        const path = file.getPath() orelse {
            self.message.setText(@import("i18n").dtr("pearl", "Choose a folder stored on this computer."));
            self.message.as(gtk.Widget).setVisible(1);
            return;
        };
        defer glib.free(path);
        const folder = std.mem.span(path);
        if (folder.len > 1024 or !std.unicode.utf8ValidateSlice(folder)) {
            self.message.setText(@import("i18n").dtr("pearl", "The folder path is too long or is not valid UTF-8."));
            self.message.as(gtk.Widget).setVisible(1);
            return;
        }
        self.filling = true;
        self.slideshow_folder.as(gtk.Editable).setText(path);
        // Validation needs an image fit and an initial image once the slideshow runs.
        if (self.fit.getSelected() != 2 and self.fit.getSelected() != 3) self.fit.setSelected(@backingInt(@as(model.Wallpaper, .{ .mode = .cover }).mode));
        if (self.entries[2].as(gtk.Editable).getText()[0] != '/') {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const provider: @import("../config/background_policy.zig").Provider = if (self.background_provider.getSelected() == 1) .skwd_wall_v2 else .pearl;
            if (@import("../config/slideshow.zig").firstImageFor(arena.allocator(), folder, provider)) |first| self.entries[2].as(gtk.Editable).setText(first.ptr);
        }
        self.filling = false;
        self.saveForm();
    }
    fn shareStatus(self: *View, text_: [:0]const u8) void {
        self.share_status.setText(text_);
        self.share_status.as(gtk.Widget).setVisible(1);
    }
    fn bundleError(err: anyerror) [:0]const u8 {
        return switch (err) {
            error.WallpaperImageRequired => @import("i18n").dtr("pearl", "This look needs a wallpaper image that is missing."),
            error.UnsupportedWallpaperFormat => @import("i18n").dtr("pearl", "The wallpaper format is not supported."),
            error.WallpaperTooLarge, error.BundleTooLarge, error.DocumentTooLarge => @import("i18n").dtr("pearl", "This appearance is too large to share."),
            error.InvalidPaletteSource => @import("i18n").dtr("pearl", "The bundled palette is not valid."),
            error.InvalidBundle, error.InvalidBundleName, error.UnsupportedBundleVersion => @import("i18n").dtr("pearl", "This file is not a supported appearance bundle."),
            else => @import("i18n").dtr("pearl", "The appearance could not be processed."),
        };
    }
    pub fn closeSharePicker(self: *View) void {
        if (self.share_picker) |picker| {
            self.share_picker = null;
            picker.as(gtk.Window).destroy();
            picker.unref();
        }
    }
    fn shareExport(_: *gtk.Button, self: *View) callconv(.c) void {
        if (!self.editor.editable()) return;
        if (self.share_picker) |picker| {
            picker.as(gtk.Window).present();
            return;
        }
        const picker = files.create(@import("i18n").dtr("pearl", "Export appearance"), .save);
        files.setStateKey(picker, "first-party/appearance-export");
        files.setName(picker, "pearl-appearance.tar.gz");
        files.setLocalOnly(picker, 1);
        self.share_picker = picker;
        self.share_save = true;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(self.window);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        _ = gtk.Dialog.signals.response.connect(picker.as(gtk.Dialog), *View, shareChosen, self, .{});
        window.present();
    }
    fn shareImport(_: *gtk.Button, self: *View) callconv(.c) void {
        if (!self.editor.editable()) return;
        if (self.share_picker) |picker| {
            picker.as(gtk.Window).present();
            return;
        }
        const picker = files.create(@import("i18n").dtr("pearl", "Import appearance"), .open);
        files.setStateKey(picker, "first-party/appearance-import");
        files.setLocalOnly(picker, 1);
        self.share_picker = picker;
        self.share_save = false;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(self.window);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        const filter = gtk.FileFilter.new();
        filter.setName(@import("i18n").dtr("pearl", "Appearance bundles"));
        filter.addPattern("*.tar.gz");
        filter.addMimeType("application/gzip");
        files.addFilter(picker, filter);
        filter.unref();
        _ = gtk.Dialog.signals.response.connect(picker.as(gtk.Dialog), *View, shareChosen, self, .{});
        window.present();
    }
    fn shareChosen(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        const saving = self.share_save;
        defer self.closeSharePicker();
        if (response != @backingInt(gtk.ResponseType.accept) or !self.editor.editable()) return;
        const file = files.getFile(dialog) orelse return;
        defer file.unref();
        const path = file.getPath() orelse {
            self.shareStatus(@import("i18n").dtr("pearl", "Choose a location stored on this computer."));
            return;
        };
        defer glib.free(path);
        const span = std.mem.span(path);
        if (span.len > 1024 or !std.unicode.utf8ValidateSlice(span)) {
            self.shareStatus(@import("i18n").dtr("pearl", "The path is too long or is not valid UTF-8."));
            return;
        }
        const target = a.dupeSentinel(u8, span, 0) catch return;
        defer a.free(target);
        if (saving) self.doExport(target) else self.doImport(target);
    }
    fn doExport(self: *View, path: [:0]const u8) void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const prefs = model.parse(alloc, self.editor.text()) catch {
            self.shareStatus(@import("i18n").dtr("pearl", "Could not read the current appearance."));
            return;
        };
        var image: ?bundle.Image = null;
        if (prefs.wallpaper.mode == .cover or prefs.wallpaper.mode == .contain) {
            const wallpaper_path = alloc.dupeSentinel(u8, prefs.wallpaper.path, 0) catch {
                self.shareStatus(@import("i18n").dtr("pearl", "Could not read the wallpaper image."));
                return;
            };
            const read = io.read(alloc, wallpaper_path, bundle.max_wallpaper_bytes, null) catch {
                self.shareStatus(@import("i18n").dtr("pearl", "Could not read the wallpaper image."));
                return;
            };
            if (read.missing) {
                self.shareStatus(@import("i18n").dtr("pearl", "The wallpaper image is missing."));
                return;
            }
            if (!artwork.dimensionsWithin(read.bytes, 8192, 8192 * 8192)) {
                self.shareStatus(@import("i18n").dtr("pearl", "The wallpaper image is too large to share."));
                return;
            }
            image = .{ .bytes = read.bytes, .extension = std.fs.path.extension(prefs.wallpaper.path) };
        }
        var palette: ?[]const u8 = null;
        if (prefs.theme.mode == .package) {
            const id = palette_file.selected(prefs.theme);
            if (palette_file.editable(id)) {
                if (palette_file.filename(alloc, id["local.palette.".len..])) |palette_path| {
                    if (io.read(alloc, palette_path, package_model.max_bytes, null)) |read| {
                        if (!read.missing) palette = read.bytes;
                    } else |_| {}
                } else |_| {}
            }
        }
        const members = bundle.collect(alloc, prefs, @import("i18n").dtr("pearl", "Pearl appearance"), "", image, palette) catch |err| {
            self.shareStatus(bundleError(err));
            return;
        };
        const archive = archive_writer.pack(alloc, members) catch {
            self.shareStatus(@import("i18n").dtr("pearl", "Could not pack the appearance."));
            return;
        };
        io.atomic(path, archive, false) catch {
            self.shareStatus(@import("i18n").dtr("pearl", "Could not write the file."));
            return;
        };
        self.shareStatus(@import("i18n").dtr("pearl", "Exported your appearance."));
    }
    fn doImport(self: *View, path: [:0]const u8) void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const read = io.read(alloc, path, package_model.max_bytes, null) catch {
            self.shareStatus(@import("i18n").dtr("pearl", "Could not read the file."));
            return;
        };
        if (read.missing) {
            self.shareStatus(@import("i18n").dtr("pearl", "The file is missing."));
            return;
        }
        const members = install.readFiles(alloc, read.bytes, null) catch {
            self.shareStatus(@import("i18n").dtr("pearl", "This file is not a supported appearance bundle."));
            return;
        };
        const files_ = alloc.alloc(bundle.File, members.len) catch return;
        for (members, 0..) |member, i| files_[i] = .{ .path = member.path, .bytes = member.bytes };
        const parsed = bundle.parse(alloc, files_) catch |err| {
            self.shareStatus(bundleError(err));
            return;
        };
        var wallpaper_path: ?[]const u8 = null;
        if (parsed.wallpaper) |wallpaper| {
            if (!artwork.dimensionsWithin(wallpaper.bytes, 8192, 8192 * 8192)) {
                self.shareStatus(@import("i18n").dtr("pearl", "The bundled wallpaper is too large."));
                return;
            }
            const storage = glib.Bytes.new(wallpaper.bytes.ptr, wallpaper.bytes.len);
            defer storage.unref();
            const stream = gio.MemoryInputStream.newFromBytes(storage);
            defer stream.unref();
            const image = pixbuf.Pixbuf.newFromStreamAtScale(stream.as(gio.InputStream), 8192, 8192, 1, null, null) orelse {
                self.shareStatus(@import("i18n").dtr("pearl", "The bundled wallpaper is not a readable image."));
                return;
            };
            image.unref();
            const dir = std.fmt.allocPrintSentinel(alloc, "{s}/pearl/wallpapers", .{std.mem.span(glib.getUserDataDir())}, 0) catch return;
            io.mkdir(dir) catch {};
            const digest = io.digest(wallpaper.bytes);
            const dest = std.fmt.allocPrintSentinel(alloc, "{s}/{s}{s}", .{ dir, digest, std.fs.path.extension(wallpaper.path) }, 0) catch return;
            io.atomic(dest, wallpaper.bytes, true) catch |err| {
                if (err != error.Conflict) {
                    self.shareStatus(@import("i18n").dtr("pearl", "Could not install the wallpaper."));
                    return;
                }
            };
            wallpaper_path = dest;
        }
        var palette_id: ?[]const u8 = null;
        if (parsed.palette) |source| {
            const digest = io.digest(source);
            const slug = std.fmt.allocPrint(alloc, "bundle-{s}", .{digest[0..16]}) catch return;
            const palette_path = palette_file.filename(alloc, slug) catch {
                self.shareStatus(@import("i18n").dtr("pearl", "Could not install the palette."));
                return;
            };
            if (palette_file.root(alloc)) |root| io.mkdir(root) catch {} else |_| {}
            io.atomic(palette_path, source, true) catch |err| {
                if (err != error.Conflict) {
                    self.shareStatus(@import("i18n").dtr("pearl", "Could not install the palette."));
                    return;
                }
            };
            palette_id = std.fmt.allocPrint(alloc, "local.palette.{s}", .{slug}) catch return;
        }
        const text_ = bundle.applyToDraft(alloc, self.editor.text(), parsed, wallpaper_path, palette_id) catch |err| {
            self.shareStatus(bundleError(err));
            return;
        };
        self.editor.edit(text_) catch {
            self.shareStatus(@import("i18n").dtr("pearl", "Could not update the draft."));
            return;
        };
        self.shareStatus(@import("i18n").dtr("pearl", "Imported the appearance. Review the changes, then Apply."));
    }
    fn cancelPreview(self: *View) void {
        if (self.preview) |preview| {
            self.preview = null;
            preview.owner = null;
            preview.cancel.cancel();
        }
    }
    fn queuePreview(self: *View) void {
        if (self.editor.target.page != .appearance or self.raw_invalid) {
            if (self.preview_idle != 0) _ = glib.Source.remove(self.preview_idle);
            self.preview_idle = 0;
            if (self.preview != null) {
                self.cancelPreview();
                if (self.preview_key) |key| a.free(key);
                self.preview_key = null;
            }
            return;
        }
        const key = std.fmt.allocPrint(a, "{d}:{s}:{s}", .{ self.fit.getSelected(), text(self.entries[3]), text(self.entries[2]) }) catch return;
        defer a.free(key);
        if (self.preview_key) |old| if (std.mem.eql(u8, old, key)) return;
        // A superseded decoder must lose its owner immediately, including during
        // the debounce window. Its completion only releases its own resources.
        if (self.preview != null) {
            self.cancelPreview();
            if (self.preview_key) |old| a.free(old);
            self.preview_key = null;
        }
        if (self.preview_idle == 0) self.preview_idle = glib.timeoutAdd(150, refreshPreview, self);
    }
    fn paletteKey(self: *View) ?[]u8 {
        const p = self.prefs;
        return std.fmt.allocPrint(a, "{s}:{s}:{s}:{s}:{s}:{s}:{s}:{s}:{s}", .{ @tagName(p.theme.mode), @tagName(p.theme.variant), @tagName(p.theme.source), @tagName(p.theme.scheme), p.theme.seed, p.theme.package_id, p.theme.palette_id, p.theme.style_id, p.wallpaper.path }) catch null;
    }
    fn setPaletteKey(self: *View, key: []const u8) void {
        if (self.palette_key) |old| a.free(old);
        self.palette_key = a.dupe(u8, key) catch null;
    }
    /// The mini desktop preview renders through the themes helper, so draft
    /// color inputs (dynamic seed, source, package picks) re-render it
    /// debounced instead of waiting for the manual Preview button.
    fn queuePalettePreview(self: *View) void {
        if (self.palette_idle != 0) _ = glib.Source.remove(self.palette_idle);
        self.palette_idle = 0;
        if (self.raw_invalid) return;
        const key = self.paletteKey() orelse return;
        defer a.free(key);
        if (self.prefs.theme.mode == .gtk) {
            self.setPaletteKey(key);
            self.desktop_preview.palette(null, true);
            return;
        }
        if (self.palette_key) |old| if (std.mem.eql(u8, old, key)) return;
        self.palette_idle = glib.timeoutAdd(300, paletteIdle, self);
    }
    fn paletteIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        self.palette_idle = 0;
        if (self.editor.target.page != .appearance or self.raw_invalid) return 0;
        if (self.prefs.theme.mode == .gtk) return 0;
        if (!self.editor.editable() or !self.editor.client.capabilities.community_themes) return 0;
        if (self.editor.theme_busy) {
            self.palette_idle = glib.timeoutAdd(500, paletteIdle, self);
            return 0;
        }
        const key = self.paletteKey() orelse return 0;
        defer a.free(key);
        self.setPaletteKey(key);
        self.desktop_preview.status.setText(@import("i18n").dtr("pearl", "Rendering draft colors…"));
        self.themes.previewDraft() catch |err| {
            self.desktop_preview.status.setText(@errorName(err));
        };
        return 0;
    }
    fn refreshPreview(data: ?*anyopaque) callconv(.c) c_int {
        const self: *View = @ptrCast(@alignCast(data.?));
        self.preview_idle = 0;
        const path = text(self.entries[2]);
        const mode = self.fit.getSelected();
        const color = text(self.entries[3]);
        const key = std.fmt.allocPrint(a, "{d}:{s}:{s}", .{ mode, color, path }) catch return 0;
        if (self.preview_key) |old| if (std.mem.eql(u8, old, key)) {
            a.free(key);
            return 0;
        };
        if (self.preview_key) |old| a.free(old);
        self.preview_key = key;
        self.cancelPreview();
        self.preview_ready = false;
        self.picture.setPaintable(null);
        self.wallpaper_thumbnail.setPaintable(null);
        self.picture.setContentFit(if (mode == 3) .contain else .cover);
        self.wallpaper_thumbnail.setContentFit(if (mode == 3) .contain else .cover);
        const css = std.fmt.allocPrintSentinel(a, ".settings-window .appearance-view .settings-draft-preview {{ background: {s}; }}", .{if (mode == 0) "linear-gradient(155deg, #211a2b, #9576b5)" else if (model.hex(color)) color else "#141218"}, 0) catch return 0;
        defer a.free(css);
        self.preview_css.loadFromString(css);
        showNote(self.preview_note, "");
        if (mode < 2 or path.len == 0 or path[0] != '/') return 0;
        const z = a.dupeSentinel(u8, path, 0) catch return 0;
        defer a.free(z);
        const preview = a.create(Preview) catch return 0;
        showNote(self.preview_note, @import("i18n").dtr("pearl", "Loading wallpaper preview…"));
        preview.* = .{ .owner = self, .file = gio.File.newForPath(z), .cancel = gio.Cancellable.new() };
        self.preview = preview;
        preview.file.readAsync(0, preview.cancel, Preview.opened, preview);
        return 0;
    }
};
const Preview = struct {
    owner: ?*View,
    file: *gio.File,
    cancel: *gio.Cancellable,
    stream: ?*gio.InputStream = null,
    fn destroy(self: *Preview) void {
        if (self.stream) |stream| {
            _ = stream.close(null, null);
            stream.unref();
        }
        self.file.unref();
        self.cancel.unref();
        a.destroy(self);
    }
    fn failed(self: *Preview) void {
        if (self.owner) |owner| {
            owner.preview = null;
            showNote(owner.preview_note, @import("i18n").dtr("pearl", "Could not preview this image. Apply will validate the file."));
        }
        self.destroy();
    }
    fn opened(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Preview = @ptrCast(@alignCast(data.?));
        const stream = self.file.readFinish(result, null) orelse {
            self.failed();
            return;
        };
        self.stream = stream.as(gio.InputStream);
        if (self.owner == null) {
            self.destroy();
            return;
        }
        pixbuf.Pixbuf.newFromStreamAtScaleAsync(self.stream.?, 720, 200, 1, self.cancel, decoded, self);
    }
    fn decoded(_: ?*object.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Preview = @ptrCast(@alignCast(data.?));
        const image = pixbuf.Pixbuf.newFromStreamFinish(result, null) orelse {
            self.failed();
            return;
        };
        defer image.unref();
        if (self.owner) |owner| {
            const texture = gdk.Texture.newForPixbuf(image);
            defer texture.unref();
            owner.picture.setPaintable(texture.as(gdk.Paintable));
            owner.wallpaper_thumbnail.setPaintable(texture.as(gdk.Paintable));
            showNote(owner.preview_note, "");
            owner.preview_ready = true;
            owner.preview = null;
        }
        self.destroy();
    }
};
fn rawText(buffer: *gtk.TextBuffer) [*:0]u8 {
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    buffer.getBounds(&start, &end);
    return buffer.getText(&start, &end, 1);
}
fn text(entry_: *gtk.Entry) []const u8 {
    return std.mem.span(entry_.as(gtk.Editable).getText());
}
/// The connected displays' connector names, de-duplicated, for the wallpaper
/// display selector. Mirrors the shell's own monitor enumeration.
fn listConnectors(display: *gdk.Display, alloc: std.mem.Allocator) ![][:0]const u8 {
    var list: std.ArrayList([:0]const u8) = .empty;
    const monitors = display.getMonitors();
    outer: for (0..monitors.getNItems()) |i| {
        const item = monitors.getItem(@intCast(i)) orelse continue;
        const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
        defer monitor.unref();
        if (monitor.isValid() == 0) continue;
        const name = monitor.getConnector() orelse continue;
        const spanned = std.mem.span(name);
        for (list.items) |previous| if (std.mem.eql(u8, previous, spanned)) continue :outer;
        try list.append(alloc, try alloc.dupeSentinel(u8, spanned, 0));
    }
    return try list.toOwnedSlice(alloc);
}
/// Returns `outputs` with `connector`'s wallpaper override set, preserving every
/// other field and any unrelated output. The new list is allocated in `alloc`.
fn setOutputWallpaper(alloc: std.mem.Allocator, outputs: []const model.Output, connector: []const u8, wallpaper: model.Wallpaper) ![]const model.Output {
    var list: std.ArrayList(model.Output) = .empty;
    var replaced = false;
    for (outputs) |o| {
        if (std.mem.eql(u8, o.connector, connector)) {
            replaced = true;
            try list.append(alloc, o.withWallpaper(wallpaper));
        } else try list.append(alloc, o);
    }
    if (!replaced) try list.append(alloc, .{ .connector = try alloc.dupe(u8, connector), .wallpaper = wallpaper });
    return try list.toOwnedSlice(alloc);
}
fn card(host: *gtk.Box) *gtk.Box {
    const box = w.column(0);
    box.as(gtk.Widget).addCssClass("settings-card");
    host.append(box.as(gtk.Widget));
    return box;
}
fn group(host: *gtk.Box, title: [:0]const u8) *gtk.Box {
    const heading = w.label(title, "settings-group-heading");
    host.append(heading.as(gtk.Widget));
    const box = card(host);
    box.as(gtk.Widget).addCssClass("appearance-group");
    return box;
}
fn row(host: *gtk.Box, title: [:0]const u8, control: *gtk.Widget) void {
    w.formRow(host, title, null, control);
}
/// Shown only for loading and failure text; the footer explains drafts.
fn showNote(note: *gtk.Label, message: [:0]const u8) void {
    note.setText(message);
    note.as(gtk.Widget).setVisible(@intFromBool(message.len > 0));
}
fn showRow(control: *gtk.Widget, visible: bool) void {
    // Every form control is wrapped by a FlowBoxChild in its own form row.
    control.getParent().?.getParent().?.setVisible(@intFromBool(visible));
}
fn entry(host: *gtk.Box, title: [:0]const u8, max: c_int) *gtk.Entry {
    const control = gtk.Entry.new();
    control.setMaxLength(max);
    control.as(gtk.Editable).setWidthChars(16);
    control.as(gtk.Editable).setMaxWidthChars(24);
    row(host, title, control.as(gtk.Widget));
    return control;
}
fn dropdown(host: *gtk.Box, title: [:0]const u8, choices: []const [*:0]const u8) *gtk.DropDown {
    // Room for the longest choice list plus the NULL terminator newFromStrings needs.
    var strings: [16]?[*:0]const u8 = @splat(null);
    for (choices, 0..) |choice, i| strings[i] = choice;
    const control = gtk.DropDown.newFromStrings(@ptrCast(&strings));
    row(host, title, control.as(gtk.Widget));
    return control;
}

fn toggle(host: *gtk.Box, title: [:0]const u8) *gtk.Switch {
    const control = gtk.Switch.new();
    row(host, title, control.as(gtk.Widget));
    return control;
}
