//! Searchable dropdowns over installed font families and cursor themes.
const std = @import("std");
const gtk = @import("gtk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const w = @import("../ui/components/widgets.zig");
const a = std.heap.c_allocator;

pub const Kind = enum { font, cursor };

pub const Choice = struct {
    dropdown: *gtk.DropDown,
    model: *gtk.StringList,
    extra: bool = false,

    pub fn create(kind: Kind, default_label: [*:0]const u8) Choice {
        const model = gtk.StringList.new(null);
        model.append(default_label);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const names = (if (kind == .font) fonts(arena.allocator()) else cursors(arena.allocator())) catch &.{};
        for (names) |name| model.append(name);
        const expression = gtk.PropertyExpression.new(gtk.StringObject.getGObjectType(), null, "string");
        const dropdown = gtk.DropDown.new(model.as(gio.ListModel), expression.as(gtk.Expression));
        dropdown.setEnableSearch(1);
        dropdown.setSearchMatchMode(.substring);
        const button = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(button, ?*anyopaque, buttonSetup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(button, ?*anyopaque, buttonBind, null, .{});
        dropdown.setFactory(button.as(gtk.ListItemFactory));
        button.unref();
        const list = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(list, ?*anyopaque, listSetup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(list, ?*anyopaque, if (kind == .font) fontBind else listBind, null, .{});
        dropdown.setListFactory(list.as(gtk.ListItemFactory));
        list.unref();
        return .{ .dropdown = dropdown, .model = model };
    }

    pub fn text(self: Choice) []const u8 {
        const index = self.dropdown.getSelected();
        if (index == gtk.INVALID_LIST_POSITION or index == 0) return "";
        return std.mem.span(self.model.getString(index) orelse return "");
    }

    pub fn set(self: *Choice, value: []const u8) void {
        if (self.extra) self.model.remove(self.model.as(gio.ListModel).getNItems() - 1);
        self.extra = false;
        if (value.len == 0) return self.dropdown.setSelected(0);
        const count = self.model.as(gio.ListModel).getNItems();
        var i: c_uint = 1;
        while (i < count) : (i += 1) if (std.mem.eql(u8, std.mem.span(self.model.getString(i).?), value)) return self.dropdown.setSelected(i);
        const owned = a.dupeSentinel(u8, value, 0) catch return;
        defer a.free(owned);
        self.model.append(owned);
        self.extra = true;
        self.dropdown.setSelected(count);
    }
};

fn lessThan(_: void, left: [:0]const u8, right: [:0]const u8) bool {
    return switch (std.ascii.orderIgnoreCase(left, right)) {
        .eq => std.mem.lessThan(u8, left, right),
        else => |order| order == .lt,
    };
}

fn unique(alloc: std.mem.Allocator, names: *std.ArrayList([:0]const u8)) []const [:0]const u8 {
    std.mem.sort([:0]const u8, names.items, {}, lessThan);
    var kept: std.ArrayList([:0]const u8) = .empty;
    for (names.items) |name| {
        if (kept.items.len > 0 and std.mem.eql(u8, kept.items[kept.items.len - 1], name)) continue;
        kept.append(alloc, name) catch break;
    }
    return kept.items;
}

fn fonts(alloc: std.mem.Allocator) ![]const [:0]const u8 {
    const probe = gtk.Label.new(null);
    _ = probe.as(object.Object).refSink();
    defer probe.unref();
    const context = probe.as(gtk.Widget).getPangoContext();
    // Settings modules do not import Pango, so take its types from the call.
    const Families = @typeInfo(@typeInfo(@TypeOf(@typeInfo(@TypeOf(context)).pointer.child.listFamilies)).@"fn".param_types[1].?).pointer.child;
    var families: Families = undefined;
    var count: c_int = 0;
    context.listFamilies(&families, &count);
    defer glib.free(@ptrCast(families));
    var names: std.ArrayList([:0]const u8) = .empty;
    for (families[0..@intCast(count)]) |family| try names.append(alloc, try alloc.dupeSentinel(u8, std.mem.span(family.getName()), 0));
    return unique(alloc, &names);
}

fn cursors(alloc: std.mem.Allocator) ![]const [:0]const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(alloc, try std.fmt.allocPrint(alloc, "{s}/.icons", .{std.mem.span(glib.getHomeDir())}));
    try roots.append(alloc, try std.fmt.allocPrint(alloc, "{s}/icons", .{std.mem.span(glib.getUserDataDir())}));
    const dirs: [*:null]const ?[*:0]const u8 = @ptrCast(glib.getSystemDataDirs());
    var i: usize = 0;
    while (dirs[i]) |dir| : (i += 1) try roots.append(alloc, try std.fmt.allocPrint(alloc, "{s}/icons", .{std.mem.span(dir)}));
    var names: std.ArrayList([:0]const u8) = .empty;
    for (roots.items) |root| {
        const path = try alloc.dupeSentinel(u8, root, 0);
        const dir = glib.Dir.open(path, 0, null) orelse continue;
        defer dir.close();
        // The binding marks the name non-null, but it is NULL after the last entry.
        while (@as(?[*:0]const u8, @ptrCast(dir.readName()))) |entry| {
            const name = std.mem.span(entry);
            const theme = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}/cursors", .{ root, name }, 0);
            if (glib.fileTest(theme, .{ .is_dir = true }) != 0) try names.append(alloc, try alloc.dupeSentinel(u8, name, 0));
        }
    }
    return unique(alloc, &names);
}

fn buttonSetup(_: *gtk.SignalListItemFactory, obj: *object.Object, _: ?*anyopaque) callconv(.c) void {
    const label = w.label("", null);
    label.setWrap(0);
    label.setEllipsize(.end);
    label.setMaxWidthChars(24);
    object.ext.cast(gtk.ListItem, obj).?.setChild(label.as(gtk.Widget));
}
fn buttonBind(_: *gtk.SignalListItemFactory, obj: *object.Object, _: ?*anyopaque) callconv(.c) void {
    const item = object.ext.cast(gtk.ListItem, obj).?;
    object.ext.cast(gtk.Label, item.getChild().?).?.setText(itemText(item));
}
fn listSetup(_: *gtk.SignalListItemFactory, obj: *object.Object, _: ?*anyopaque) callconv(.c) void {
    const item = object.ext.cast(gtk.ListItem, obj).?;
    const line = w.row(8);
    const label = w.label("", null);
    label.setWrap(0);
    label.as(gtk.Widget).setHexpand(0);
    line.append(label.as(gtk.Widget));
    const check = gtk.Image.newFromIconName("pearl-emblem-ok-symbolic");
    line.append(check.as(gtk.Widget));
    item.setChild(line.as(gtk.Widget));
    _ = object.Object.signals.notify.connect(item.as(object.Object), *gtk.Image, listSelected, check, .{ .detail = "selected" });
}
fn listBind(_: *gtk.SignalListItemFactory, obj: *object.Object, _: ?*anyopaque) callconv(.c) void {
    const item = object.ext.cast(gtk.ListItem, obj).?;
    object.ext.cast(gtk.Label, item.getChild().?.getFirstChild().?).?.setText(itemText(item));
    item.getChild().?.getLastChild().?.setVisible(item.getSelected());
}
fn fontBind(factory: *gtk.SignalListItemFactory, obj: *object.Object, data: ?*anyopaque) callconv(.c) void {
    listBind(factory, obj, data);
    const item = object.ext.cast(gtk.ListItem, obj).?;
    const label = object.ext.cast(gtk.Label, item.getChild().?.getFirstChild().?).?;
    const escaped = glib.markupEscapeText(itemText(item), -1);
    defer glib.free(escaped);
    const markup = std.fmt.allocPrintSentinel(a, "<span font_family=\"{s}\">{s}</span>", .{ escaped, escaped }, 0) catch return;
    defer a.free(markup);
    label.setMarkup(markup);
}
fn listSelected(obj: *object.Object, _: *object.ParamSpec, check: *gtk.Image) callconv(.c) void {
    check.as(gtk.Widget).setVisible(object.ext.cast(gtk.ListItem, obj).?.getSelected());
}
fn itemText(item: *gtk.ListItem) [*:0]const u8 {
    return object.ext.cast(gtk.StringObject, item.getItem().?).?.getString();
}
