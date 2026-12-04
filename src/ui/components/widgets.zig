//! Constructors return floating GTK widgets. The receiving parent owns them.
const std = @import("std");
const gtk = @import("gtk4");
const gobject = @import("gobject2");

/// `reverse-dwindle` becomes `Reverse dwindle`; text with a space or capital stays.
pub fn readable(alloc: std.mem.Allocator, text: []const u8) [:0]const u8 {
    const out = alloc.dupeSentinel(u8, text, 0) catch return "";
    for (text) |c| if (c == ' ' or std.ascii.isUpper(c)) return out;
    for (out) |*c| if (c.* == '_' or c.* == '-') {
        c.* = ' ';
    };
    if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
    return out;
}
test "readable labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Reverse dwindle", readable(a, "reverse-dwindle"));
    try std.testing.expectEqualStrings("Focus workspace 1", readable(a, "focus_workspace_1"));
    try std.testing.expectEqualStrings("Wi-Fi", readable(a, "Wi-Fi"));
    try std.testing.expectEqualStrings("HDMI-A-1 · Workspace layout", readable(a, "HDMI-A-1 · Workspace layout"));
}
pub fn label(text: [*:0]const u8, class: ?[*:0]const u8) *gtk.Label {
    const result = gtk.Label.new(text);
    result.setXalign(0);
    result.setWrap(1);
    result.setWrapMode(.word_char);
    result.as(gtk.Widget).setHexpand(1);
    if (class) |css_class| result.as(gtk.Widget).addCssClass(css_class);
    return result;
}
pub fn column(spacing: c_int) *gtk.Box {
    return gtk.Box.new(.vertical, spacing);
}
pub fn row(spacing: c_int) *gtk.Box {
    return gtk.Box.new(.horizontal, spacing);
}
/// Compact forms can wrap button text instead of imposing a wide minimum size.
pub fn wrappingButton(text: [*:0]const u8) *gtk.Button {
    const button = gtk.Button.newWithLabel(text);
    const caption = gobject.ext.cast(gtk.Label, button.getChild().?).?;
    caption.setWrap(1);
    caption.setWrapMode(.word_char);
    return button;
}
pub const SessionTile = struct { button: *gtk.Button, caption: *gtk.Label };
pub const SessionContent = struct { box: *gtk.Box, caption: *gtk.Label };
pub fn sessionContent(icon_name: [*:0]const u8, text: [*:0]const u8) SessionContent {
    const content = column(8);
    content.as(gtk.Widget).setHalign(.center);
    content.as(gtk.Widget).setValign(.center);
    const image = icon(icon_name);
    image.setPixelSize(22);
    content.append(image.as(gtk.Widget));
    const caption = label(text, null);
    caption.setXalign(0.5);
    content.append(caption.as(gtk.Widget));
    return .{ .box = content, .caption = caption };
}
pub fn sessionTile(icon_name: [*:0]const u8, text: [*:0]const u8) SessionTile {
    const button = gtk.Button.new();
    const content = sessionContent(icon_name, text);
    button.setChild(content.box.as(gtk.Widget));
    button.as(gtk.Widget).addCssClass("settings-session-tile");
    return .{ .button = button, .caption = content.caption };
}
pub fn name(widget: *gtk.Widget, text: [*:0]const u8) void {
    widget.as(gtk.Accessible).updateProperty(.label, text, @as(c_int, -1));
}
/// The expander's arrow is an internal widget that no stylesheet selector
/// reaches in this GTK build: type selectors on `expander` never match, and
/// the icon node takes no positional rule. Tag it so CSS can style it.
pub fn expander(title: ?[*:0]const u8) *gtk.Expander {
    const result = gtk.Expander.new(title);
    tagExpanderArrow(result, "settings-section-arrow");
    return result;
}
pub fn tagExpanderArrow(target: *gtk.Expander, css_class: [*:0]const u8) void {
    const title = target.as(gtk.Widget).getFirstChild() orelse return;
    const inner = title.getFirstChild() orelse return;
    const arrow = inner.getFirstChild() orelse return;
    arrow.addCssClass(css_class);
    // Reversing only this box moves the arrow to the end; children keep their direction.
    inner.setDirection(.rtl);
    // A plain-text title must fill the row so it stays at the start.
    if (target.getLabelWidget()) |title_widget| {
        title_widget.setHexpand(1);
        if (gobject.ext.cast(gtk.Label, title_widget)) |text| text.setXalign(0);
    }
}
pub fn icon(symbol: [*:0]const u8) *gtk.Image {
    const image = gtk.Image.newFromIconName(symbol);
    image.setPixelSize(20);
    return image;
}
/// Mirrored for right-to-left languages.
pub fn backIcon() [*:0]const u8 {
    return if (@import("i18n").rtl()) "pearl-go-next-symbolic" else "pearl-go-previous-symbolic";
}
pub fn forwardIcon() [*:0]const u8 {
    return if (@import("i18n").rtl()) "pearl-go-previous-symbolic" else "pearl-go-next-symbolic";
}
pub fn iconButton(symbol: [*:0]const u8, tooltip: [*:0]const u8) *gtk.Button {
    const button = gtk.Button.new();
    button.setChild(icon(symbol).as(gtk.Widget));
    button.as(gtk.Widget).addCssClass("pearl-icon");
    button.as(gtk.Widget).setTooltipText(tooltip);
    name(button.as(gtk.Widget), tooltip);
    return button;
}
/// Returns the label so callers can rename the action.
pub const MenuItem = struct { button: *gtk.Button, label: *gtk.Label };
/// A null symbol keeps the icon column empty so labels stay aligned.
pub fn menuItem(symbol: ?[*:0]const u8, text: [*:0]const u8) MenuItem {
    const button = gtk.Button.new();
    const content = row(12);
    const image = if (symbol) |glyph| icon(glyph) else gtk.Image.new();
    image.setPixelSize(20);
    content.append(image.as(gtk.Widget));
    const caption = label(text, null);
    caption.setWrap(0);
    content.append(caption.as(gtk.Widget));
    button.setChild(content.as(gtk.Widget));
    button.as(gtk.Widget).addCssClass("pearl-menu-item");
    return .{ .button = button, .label = caption };
}
pub fn card() *gtk.Box {
    const box = column(16);
    box.as(gtk.Widget).addCssClass("pearl-card");
    box.as(gtk.Widget).setHexpand(1);
    box.as(gtk.Widget).setValign(.start);
    return box;
}
pub const Disclosure = struct { expander: *gtk.Expander, heading: *gtk.Box, summary: *gtk.Label };
pub fn disclosure(title: [*:0]const u8, summary: ?[*:0]const u8) Disclosure {
    const result = expander(null);
    result.as(gtk.Widget).addCssClass("settings-card");
    result.as(gtk.Widget).addCssClass("settings-section");
    const heading = column(5);
    heading.as(gtk.Widget).addCssClass("settings-section-heading");
    heading.append(label(title, "pearl-section-title").as(gtk.Widget));
    const detail = label(summary orelse "", "pearl-secondary");
    detail.as(gtk.Widget).setVisible(@intFromBool(summary != null));
    heading.append(detail.as(gtk.Widget));
    result.setLabelWidget(heading.as(gtk.Widget));
    name(result.as(gtk.Widget), title);
    return .{ .expander = result, .heading = heading, .summary = detail };
}
/// Consecutive collapsed sections share one card.
pub fn appendStacked(host: *gtk.Box, child: *gtk.Widget) void {
    if (host.as(gtk.Widget).hasCssClass("settings-disclosure-stack") != 0 or host.as(gtk.Widget).hasCssClass("settings-disclosure-member") != 0) return host.append(child);
    if (host.as(gtk.Widget).getLastChild()) |last| if (last.hasCssClass("settings-disclosure-stack") != 0) {
        gobject.ext.cast(gtk.Box, last).?.append(child);
        return;
    };
    disclosureStack(host).append(child);
}
/// Members carry `settings-disclosure-member` so sections inside them do not nest.
pub fn disclosureStack(host: *gtk.Box) *gtk.Box {
    const stack = column(0);
    stack.as(gtk.Widget).addCssClass("settings-card");
    stack.as(gtk.Widget).addCssClass("settings-disclosure-stack");
    // Rows' hover fills follow the card's rounded corners.
    stack.as(gtk.Widget).setOverflow(.hidden);
    host.append(stack.as(gtk.Widget));
    return stack;
}
pub fn clamp(comptime maximum: c_int, child: *gtk.Widget) *gtk.Widget {
    const Layout = struct {
        fn width(inner: *gtk.Widget, available: c_int) c_int {
            var minimum: c_int = 0;
            inner.measure(.horizontal, -1, &minimum, null, null, null);
            return @max(minimum, @min(available, maximum));
        }
        fn mode(_: *gtk.Widget) callconv(.c) gtk.SizeRequestMode {
            return .height_for_width;
        }
        fn measure(host: *gtk.Widget, orientation: gtk.Orientation, for_size: c_int, minimum: *c_int, natural: *c_int, minimum_baseline: *c_int, natural_baseline: *c_int) callconv(.c) void {
            minimum.* = 0;
            natural.* = 0;
            minimum_baseline.* = -1;
            natural_baseline.* = -1;
            const inner = host.getFirstChild() orelse return;
            if (inner.getVisible() == 0) return;
            const size = if (orientation == .vertical and for_size >= 0) width(inner, for_size) else for_size;
            inner.measure(orientation, size, minimum, natural, null, null);
            if (orientation == .horizontal) natural.* = @max(minimum.*, @min(natural.*, maximum));
        }
        fn allocate(host: *gtk.Widget, available: c_int, height: c_int, baseline: c_int) callconv(.c) void {
            const inner = host.getFirstChild() orelse return;
            if (inner.getVisible() == 0) return;
            const used = width(inner, available);
            const area: gtk.Allocation = .{ .f_x = @divTrunc(available - used, 2), .f_y = 0, .f_width = used, .f_height = height };
            inner.sizeAllocate(&area, baseline);
        }
    };
    const host = column(0);
    host.as(gtk.Widget).setLayoutManager(gtk.CustomLayout.new(Layout.mode, Layout.measure, Layout.allocate).as(gtk.LayoutManager));
    host.append(child);
    return host.as(gtk.Widget);
}
/// A flow box otherwise stretches its children across the full width.
pub fn actionFlow(maximum: c_uint) *gtk.FlowBox {
    const box = flow(maximum);
    box.setHomogeneous(0);
    box.setColumnSpacing(8);
    box.setRowSpacing(8);
    box.as(gtk.Widget).setHalign(.start);
    return box;
}
pub fn formRow(host: *gtk.Box, title: [:0]const u8, description: ?[:0]const u8, control: *gtk.Widget) void {
    _ = formLine(host, title, description, control);
}
/// `formRow` that returns the row, for callers that show or hide it.
pub fn formLine(host: *gtk.Box, title: [:0]const u8, description: ?[:0]const u8, control: *gtk.Widget) *gtk.FlowBox {
    const box = flow(2);
    box.setHomogeneous(0);
    box.setColumnSpacing(16);
    box.setRowSpacing(8);
    box.as(gtk.Widget).addCssClass("settings-form-row");
    const heading = column(2);
    heading.as(gtk.Widget).setValign(.center);
    heading.append(label(title, "settings-row-title").as(gtk.Widget));
    const detail = label(description orelse "", "pearl-secondary");
    detail.as(gtk.Widget).addCssClass("settings-row-description");
    detail.setWrap(1);
    detail.setMaxWidthChars(64);
    // Schema fields can have an empty description.
    detail.as(gtk.Widget).setVisible(@intFromBool(description != null and description.?.len > 0));
    heading.append(detail.as(gtk.Widget));
    box.insert(heading.as(gtk.Widget), -1);
    control.setHalign(.end);
    control.setValign(.center);
    name(control, title);
    box.insert(control, -1);
    host.append(box.as(gtk.Widget));
    return box;
}
/// Set the description of the form row that holds `control`.
pub fn describeRow(control: *gtk.Widget, description: [:0]const u8) void {
    const detail = rowDescription(control);
    detail.setText(description);
    detail.as(gtk.Widget).setVisible(1);
}
/// The description label of the form row that holds `control`.
pub fn rowDescription(control: *gtk.Widget) *gtk.Label {
    const row_box = control.getParent().?.getParent().?;
    const heading = gobject.ext.cast(gtk.FlowBoxChild, row_box.getFirstChild().?).?.getChild().?;
    return gobject.ext.cast(gtk.Label, heading.getLastChild().?).?;
}
pub fn flow(maximum: c_uint) *gtk.FlowBox {
    const box = gtk.FlowBox.new();
    box.setSelectionMode(.none);
    box.setMinChildrenPerLine(1);
    box.setMaxChildrenPerLine(maximum);
    box.setColumnSpacing(12);
    box.setRowSpacing(12);
    box.setHomogeneous(1);
    return box;
}
pub fn section(title: *gtk.Label, detail: ?*gtk.Label, trailing: *gtk.Widget) *gtk.Box {
    const box = row(16);
    box.as(gtk.Widget).addCssClass("pearl-row");
    const labels = column(4);
    labels.as(gtk.Widget).setHexpand(1);
    labels.append(title.as(gtk.Widget));
    if (detail) |subtitle| labels.append(subtitle.as(gtk.Widget));
    trailing.setValign(.center);
    box.append(labels.as(gtk.Widget));
    box.append(trailing);
    return box;
}
pub const Tile = struct { button: *gtk.ToggleButton, subtitle: *gtk.Label };
pub fn tile(symbol: [*:0]const u8, title: *gtk.Label, subtitle: *gtk.Label, active: bool) Tile {
    const button = gtk.ToggleButton.new();
    const box = row(12);
    const labels = column(3);
    labels.append(title.as(gtk.Widget));
    labels.append(subtitle.as(gtk.Widget));
    box.append(icon(symbol).as(gtk.Widget));
    box.append(labels.as(gtk.Widget));
    button.as(gtk.Button).setChild(box.as(gtk.Widget));
    button.setActive(@intFromBool(active));
    button.as(gtk.Widget).addCssClass("pearl-tile");
    return .{ .button = button, .subtitle = subtitle };
}
pub fn pill(text: [*:0]const u8, active: bool) *gtk.ToggleButton {
    const button = gtk.ToggleButton.newWithLabel(text);
    button.setActive(@intFromBool(active));
    button.as(gtk.Widget).addCssClass("pearl-pill");
    return button;
}
pub fn slider(title: *gtk.Label, symbol: [*:0]const u8, value: f64) struct { box: *gtk.Box, scale: *gtk.Scale, symbol: *gtk.Image } {
    const box = column(4);
    box.append(title.as(gtk.Widget));
    const line = row(12);
    const glyph = icon(symbol);
    line.append(glyph.as(gtk.Widget));
    const scale = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
    scale.setDrawValue(0);
    scale.as(gtk.Range).setValue(value);
    scale.as(gtk.Widget).setHexpand(1);
    name(scale.as(gtk.Widget), title.getText());
    line.append(scale.as(gtk.Widget));
    box.append(line.as(gtk.Widget));
    return .{ .box = box, .scale = scale, .symbol = glyph };
}
/// Speaker glyph matching the mute state and the number of sound waves to the level.
pub fn volumeSymbol(muted: bool, percent: u8) [*:0]const u8 {
    if (muted or percent == 0) return "pearl-audio-volume-muted-symbolic";
    if (percent <= 33) return "pearl-audio-volume-low-symbolic";
    if (percent <= 66) return "pearl-audio-volume-medium-symbolic";
    return "pearl-audio-volume-high-symbolic";
}
pub const Status = enum { empty, failure, pending };
pub fn status(kind: Status, title: *gtk.Label, detail: *gtk.Label) *gtk.Box {
    const box = row(12);
    box.as(gtk.Widget).addCssClass("pearl-state");
    if (kind == .failure) box.as(gtk.Widget).addCssClass("pearl-error");
    // Pending is deliberately static: it communicates state without an idle spinner.
    const image = icon(switch (kind) {
        .empty => "pearl-emblem-ok-symbolic",
        .failure => "pearl-dialog-warning-symbolic",
        .pending => "pearl-content-loading-symbolic",
    });
    image.as(gtk.Widget).addCssClass("pearl-state-icon");
    const labels = column(4);
    labels.append(title.as(gtk.Widget));
    labels.append(detail.as(gtk.Widget));
    box.append(image.as(gtk.Widget));
    box.append(labels.as(gtk.Widget));
    return box;
}

pub fn listSetup(_: *gtk.SignalListItemFactory, object: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
    const item = gobject.ext.cast(gtk.ListItem, object).?;
    const box = row(12);
    box.as(gtk.Widget).addCssClass("pearl-list-row");
    box.append(icon("pearl-application-x-executable-symbolic").as(gtk.Widget));
    box.append(label("", null).as(gtk.Widget));
    item.setChild(box.as(gtk.Widget));
}
pub fn listBind(_: *gtk.SignalListItemFactory, object: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
    const item = gobject.ext.cast(gtk.ListItem, object).?;
    const string = gobject.ext.cast(gtk.StringObject, item.getItem().?).?;
    const text = gobject.ext.cast(gtk.Label, item.getChild().?.getLastChild().?).?;
    text.setText(string.getString());
    item.setAccessibleLabel(string.getString());
}
