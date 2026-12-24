//! Libpearl widgets and labels shared by the KDE Connect bar popup and
//! messaging window. Callers use the Settings flow classes; the host window
//! carries `settings-window` and the active libpearl theme scope.
const std = @import("std");
const gtk = @import("gtk4");
const w = @import("libpearl").widgets;
const i18n = @import("i18n");

/// A titled card of form rows, like a Settings app group.
pub fn group(host: *gtk.Box, title: [:0]const u8) *gtk.Box {
    host.append(w.label(title, "settings-group-heading").as(gtk.Widget));
    const card = w.column(0);
    card.as(gtk.Widget).addCssClass("settings-card");
    host.append(card.as(gtk.Widget));
    return card;
}

/// A horizontal settings form row with a title, optional description and a
/// trailing control. Returns the description label so callers can update it.
pub fn formRow(host: *gtk.Box, title: [:0]const u8, description: ?[:0]const u8, control: *gtk.Widget) *gtk.Label {
    const line = w.row(16);
    line.as(gtk.Widget).addCssClass("settings-form-row");
    const heading = w.column(2);
    heading.as(gtk.Widget).setHexpand(1);
    heading.as(gtk.Widget).setValign(.center);
    heading.append(w.label(title, "settings-row-title").as(gtk.Widget));
    const detail = w.label(description orelse "", "pearl-secondary");
    detail.as(gtk.Widget).addCssClass("settings-row-description");
    detail.setWrap(1);
    detail.setMaxWidthChars(64);
    detail.as(gtk.Widget).setVisible(@intFromBool(description != null and description.?.len > 0));
    heading.append(detail.as(gtk.Widget));
    line.append(heading.as(gtk.Widget));
    control.setHalign(.end);
    control.setValign(.center);
    w.name(control, title);
    control.as(gtk.Accessible).updateRelation(.described_by, detail.as(gtk.Accessible), @as(?*anyopaque, null), @as(c_int, -1));
    line.append(control);
    host.append(line.as(gtk.Widget));
    return detail;
}

/// A full-width settings form field whose control sits under its label.
pub fn fieldRow(host: *gtk.Box, title: [:0]const u8, description: ?[:0]const u8, control: *gtk.Widget) *gtk.Label {
    const field = w.column(4);
    field.as(gtk.Widget).addCssClass("settings-form-row");
    field.append(w.label(title, "settings-row-title").as(gtk.Widget));
    const detail = w.label(description orelse "", "pearl-secondary");
    detail.as(gtk.Widget).addCssClass("settings-row-description");
    detail.setWrap(1);
    detail.as(gtk.Widget).setVisible(@intFromBool(description != null and description.?.len > 0));
    field.append(detail.as(gtk.Widget));
    control.setHexpand(1);
    w.name(control, title);
    control.as(gtk.Accessible).updateRelation(.described_by, detail.as(gtk.Accessible), @as(?*anyopaque, null), @as(c_int, -1));
    field.append(control);
    host.append(field.as(gtk.Widget));
    return detail;
}

/// A title/value form row, matching Settings' read-only fact rows.
pub fn factRow(host: *gtk.Box, title: [:0]const u8, value: []const u8, selectable: bool) void {
    const line = w.row(16);
    line.as(gtk.Widget).addCssClass("settings-form-row");
    const key = w.label(title, "settings-row-title");
    key.as(gtk.Widget).setHexpand(1);
    line.append(key.as(gtk.Widget));
    var buffer: [640]u8 = undefined;
    const clipped = if (value.len < buffer.len) value else value[0 .. buffer.len - 1];
    const text = std.mem.printSentinel(&buffer, "{s}", .{clipped}, 0) catch return;
    const val = w.label(text, "pearl-secondary");
    val.as(gtk.Widget).setHexpand(0);
    val.as(gtk.Widget).setHalign(.end);
    val.setXalign(1);
    if (selectable) val.setSelectable(1);
    line.append(val.as(gtk.Widget));
    host.append(line.as(gtk.Widget));
}

pub fn deviceIcon(device_type: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, device_type, "phone") or std.mem.eql(u8, device_type, "tablet")) return "pearl-phone-symbolic";
    return "pearl-computer-symbolic";
}

pub fn connectionText(connection: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, connection, "connected")) return i18n.dtr("pearl", "Connected");
    if (std.mem.eql(u8, connection, "connecting")) return i18n.dtr("pearl", "Connecting…");
    if (std.mem.eql(u8, connection, "pairing")) return i18n.dtr("pearl", "Pairing…");
    if (std.mem.eql(u8, connection, "disconnected")) return i18n.dtr("pearl", "Disconnected");
    if (std.mem.eql(u8, connection, "unreachable")) return i18n.dtr("pearl", "Unreachable");
    if (std.mem.eql(u8, connection, "conflict")) return i18n.dtr("pearl", "Conflict");
    return i18n.dtr("pearl", "Unknown");
}

pub fn cellularText(kind: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, kind, "mobile_2g")) return i18n.dtr("pearl", "2G");
    if (std.mem.eql(u8, kind, "mobile_3g")) return i18n.dtr("pearl", "3G");
    if (std.mem.eql(u8, kind, "mobile_4g")) return i18n.dtr("pearl", "4G");
    if (std.mem.eql(u8, kind, "mobile_5g")) return i18n.dtr("pearl", "5G");
    if (std.mem.eql(u8, kind, "wifi")) return i18n.dtr("pearl", "Wi-Fi");
    if (std.mem.eql(u8, kind, "ethernet")) return i18n.dtr("pearl", "Ethernet");
    return i18n.dtr("pearl", "Mobile signal");
}

pub fn errorText(err: anyerror) [:0]const u8 {
    return switch (err) {
        error.Locked, error.InvalidView => i18n.dtr("pearl", "Session is locked"),
        error.NotConnected => i18n.dtr("pearl", "Device is not connected"),
        error.PluginDisabled => i18n.dtr("pearl", "That plugin is turned off for this device"),
        error.StaleGeneration => i18n.dtr("pearl", "The device list changed. Try again."),
        error.DeviceNotFound => i18n.dtr("pearl", "Device not found"),
        error.Unavailable => i18n.dtr("pearl", "Phone Connection is unavailable"),
        else => @errorName(err),
    };
}
