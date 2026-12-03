//! About page: distribution identity, local hardware facts and project links.
//! Facts are read once at creation; nothing here writes to the session.
const std = @import("std");
const gtk = @import("gtk4");
const gio = @import("gio2");
const w = @import("../ui/components/widgets.zig");
const info = @import("system_info.zig");
const a = std.heap.c_allocator;

/// Project destinations shared with the navigation shortcut row.
pub const links = struct {
    pub const repository = "https://github.com/Seafoam-Labs";
    pub const chat = "https://fluxer.gg/ML39pObM";
    pub const donate = "https://www.patreon.com/cw/SeafoamLabs/membership";
};

const Url = struct { url: [:0]const u8 };
fn openUrl(_: *gtk.Button, url: *Url) callconv(.c) void {
    _ = gio.AppInfo.launchDefaultForUri(url.url, null, null);
}

pub const View = struct {
    arena: std.heap.ArenaAllocator,
    shell_label: ?*gtk.Label = null,
    shell_scratch: [128:0]u8 = @splat(0),
    pub fn create(body: *gtk.Box) !*View {
        const self = try a.create(View);
        self.* = .{ .arena = .init(a) };
        errdefer self.destroy();
        const alloc = self.arena.allocator();
        body.as(gtk.Widget).addCssClass("about-body");
        const id = info.identity(info.release(alloc) catch "");
        const graphics = info.probeGraphics(alloc);
        const header = w.column(12);
        header.as(gtk.Widget).addCssClass("settings-card");
        header.as(gtk.Widget).addCssClass("about-header");
        header.as(gtk.Widget).addCssClass("settings-hero");
        const row = w.row(20);
        row.append(logo(alloc, id));
        const texts = w.column(6);
        texts.as(gtk.Widget).setValign(.center);
        const name = if (id.pretty_name.len > 0) id.pretty_name else "Linux";
        texts.append(w.label(try alloc.dupeSentinel(u8, name, 0), "pearl-title").as(gtk.Widget));
        var meta: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ id.variant, id.version, id.build_id }) |part| {
            if (part.len == 0) continue;
            if (meta.items.len > 0) try meta.appendSlice(alloc, " · ");
            try meta.appendSlice(alloc, part);
        }
        if (meta.items.len > 0) texts.append(w.label(try alloc.dupeSentinel(u8, meta.items, 0), "pearl-secondary").as(gtk.Widget));
        row.append(texts.as(gtk.Widget));
        header.append(row.as(gtk.Widget));
        body.append(header.as(gtk.Widget));
        body.setSpacing(12);
        body.append(w.label(@import("i18n").dtr("pearl", "System"), "settings-group-heading").as(gtk.Widget));
        const card = w.column(0);
        card.as(gtk.Widget).addCssClass("settings-card");
        card.as(gtk.Widget).addCssClass("about-facts");
        const kernel = info.read(alloc, "/proc/sys/kernel/osrelease") catch "";
        _ = fact(card, alloc, @import("i18n").dtr("pearl", "Kernel"), kernel);
        const cpuinfo = info.read(alloc, "/proc/cpuinfo") catch "";
        const model = info.cpuModel(cpuinfo) orelse @import("i18n").dtr("pearl", "Unavailable");
        const threads = info.logicalCpus(cpuinfo);
        _ = fact(card, alloc, @import("i18n").dtr("pearl", "Processor"), if (threads > 0) try std.fmt.allocPrint(alloc, "{s} · {d} threads", .{ model, threads }) else model);
        const meminfo = info.read(alloc, "/proc/meminfo") catch "";
        _ = fact(card, alloc, @import("i18n").dtr("pearl", "Memory"), if (info.memTotalKiB(meminfo)) |kib| try std.fmt.allocPrint(alloc, "{d:.1} GiB", .{@as(f64, @floatFromInt(kib)) / 1048576.0}) else @import("i18n").dtr("pearl", "Unavailable"));
        _ = fact(card, alloc, @import("i18n").dtr("pearl", "Graphics"), if (graphics) |g| g.renderer else sysfsDriver(alloc));
        const nvidia = info.nvidiaVersion(info.read(alloc, "/proc/driver/nvidia/version") catch "");
        const driver = if (graphics) |g| (if (info.mesaVersion(g.version)) |mesa| try std.fmt.allocPrint(alloc, "Mesa {s}", .{mesa}) else if (nvidia) |version| try std.fmt.allocPrint(alloc, "NVIDIA {s}", .{version}) else g.version) else if (nvidia) |version| try std.fmt.allocPrint(alloc, "NVIDIA {s}", .{version}) else @import("i18n").dtr("pearl", "Unavailable");
        _ = fact(card, alloc, @import("i18n").dtr("pearl", "Graphics driver"), driver);
        self.shell_label = fact(card, alloc, @import("i18n").dtr("pearl", "Pearl shell"), @import("../version.zig").string);
        _ = fact(card, alloc, @import("i18n").dtr("pearl", "Aqueous compositor"), info.commandVersion(alloc, &.{ "aqueous", "-version" }) orelse @import("i18n").dtr("pearl", "Unavailable"));
        body.append(card.as(gtk.Widget));
        body.append(w.label(@import("i18n").dtr("pearl", "Project & support"), "settings-group-heading").as(gtk.Widget));
        const support = w.column(0);
        support.as(gtk.Widget).addCssClass("settings-card");
        support.as(gtk.Widget).addCssClass("about-support");
        const buttons = w.row(8);
        for ([_]struct { text: [:0]const u8, url: [:0]const u8, primary: bool }{
            .{ .text = @import("i18n").dtr("pearl", "GitHub"), .url = links.repository, .primary = false },
            .{ .text = @import("i18n").dtr("pearl", "Community chat"), .url = links.chat, .primary = false },
            .{ .text = @import("i18n").dtr("pearl", "Donate on Patreon"), .url = links.donate, .primary = true },
        }) |entry| {
            const button = w.wrappingButton(entry.text);
            button.as(gtk.Widget).addCssClass(if (entry.primary) "pearl-primary" else "settings-value");
            const url = try alloc.create(Url);
            url.* = .{ .url = entry.url };
            _ = gtk.Button.signals.clicked.connect(button, *Url, openUrl, url, .{});
            buttons.append(button.as(gtk.Widget));
        }
        w.formRow(support, @import("i18n").dtr("pearl", "Pearl project"), @import("i18n").dtr("pearl", "Source code, community chat and donations."), buttons.as(gtk.Widget));
        body.append(support.as(gtk.Widget));
        return self;
    }
    /// The handshake carries the hosting shell's release; the frontend's own
    /// injected version is only a pre-connection fallback.
    pub fn setShellVersion(self: *View, version: []const u8) void {
        const label = self.shell_label orelse return;
        if (version.len == 0 or version.len >= self.shell_scratch.len) return;
        @memcpy(self.shell_scratch[0..version.len], version);
        self.shell_scratch[version.len] = 0;
        label.setText(&self.shell_scratch);
    }
    pub fn destroy(self: *View) void {
        self.arena.deinit();
        a.destroy(self);
    }
};

fn fact(card: *gtk.Box, alloc: std.mem.Allocator, title: [:0]const u8, value: []const u8) ?*gtk.Label {
    const row = w.row(16);
    row.as(gtk.Widget).addCssClass("settings-form-row");
    row.append(w.label(title, "settings-row-title").as(gtk.Widget));
    // procfs values carry trailing newlines; a wrapping label would reserve
    // an empty second line and stretch the row.
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    const text = alloc.dupeSentinel(u8, if (trimmed.len > 0) trimmed else @import("i18n").dtr("pearl", "Unavailable"), 0) catch return null;
    const label = w.label(text, "about-value");
    label.as(gtk.Widget).setHexpand(0);
    label.as(gtk.Widget).setHalign(.end);
    label.setWrap(0);
    label.setEllipsize(.end);
    label.setMaxWidthChars(48);
    row.append(label.as(gtk.Widget));
    card.append(row.as(gtk.Widget));
    return label;
}

/// Distro logos are not standardized: os-release LOGO first, then the usual
/// installed artwork locations, then Pearl's own mark.
fn logo(alloc: std.mem.Allocator, id: info.Identity) *gtk.Widget {
    if (id.logo.len > 0) {
        if (alloc.dupeSentinel(u8, id.logo, 0)) |name| {
            const image = gtk.Image.newFromIconName(name);
            image.setPixelSize(128);
            image.as(gtk.Widget).setValign(.start);
            return image.as(gtk.Widget);
        } else |_| {}
    }
    if (id.id.len > 0) {
        const Candidate = struct { pattern: []const u8, twice: bool = false };
        inline for ([_]Candidate{
            .{ .pattern = "/usr/share/{s}/fastfetch/{s}-logo.png", .twice = true },
            .{ .pattern = "/usr/share/calamares/branding/{s}/mark.svg" },
            .{ .pattern = "/usr/share/pixmaps/{s}.png" },
            .{ .pattern = "/usr/share/pixmaps/{s}.svg" },
        }) |candidate| {
            const path = (if (candidate.twice) std.fmt.allocPrint(alloc, candidate.pattern, .{ id.id, id.id }) else std.fmt.allocPrint(alloc, candidate.pattern, .{id.id})) catch null;
            const sentinel = if (path) |p| alloc.dupeSentinel(u8, p, 0) catch null else null;
            if (sentinel) |file| {
                const fd = std.c.open(file, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
                if (fd >= 0) {
                    _ = std.c.close(fd);
                    const image = gtk.Image.newFromFile(file);
                    image.setPixelSize(128);
                    image.as(gtk.Widget).setValign(.start);
                    return image.as(gtk.Widget);
                }
            }
        }
    }
    const image = gtk.Image.newFromIconName("org.aqueous.Pearl.Settings");
    image.setPixelSize(128);
    image.as(gtk.Widget).setValign(.start);
    return image.as(gtk.Widget);
}

fn sysfsDriver(alloc: std.mem.Allocator) []const u8 {
    if (info.primaryCard(alloc)) |card| {
        if (info.gpuModel(alloc, card)) |model| return model;
        if (info.cardDriver(alloc, card)) |driver| return driver;
    }
    return @import("i18n").dtr("pearl", "Unavailable");
}
