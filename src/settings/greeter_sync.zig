//! Shared native sync button for the standalone application and settings flyout.
const files = @import("file_chooser");
const std = @import("std");
const gtk = @import("gtk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const pixbuf = @import("gdkpixbuf2");
const model = @import("../config/preferences.zig");
const background = @import("../config/background_policy.zig");
const still_manifest = @import("../config/skwd_wall_manifest.zig");
const writer = @import("../greeter/appearance_sync.zig");
const w = @import("libpearl").widgets;
const log = std.log.scoped(.settings);
const a = std.heap.c_allocator;
/// Bounds the user's source image only. What crosses the privileged boundary is
/// a re-encoded 3840x2160 PNG, still capped by `writer.max_image`.
const max_source_image = 64 * 1024 * 1024;
/// A layer-shell host must raise the chooser onto its own layer and hand the
/// keyboard back afterwards. Only the shell links layer-shell, so it supplies
/// both steps; the standalone application passes null.
pub const Layering = struct {
    prepare: *const fn (context: *anyopaque, picker: *gtk.Window, parent: *gtk.Window) void,
    restore: *const fn (context: *anyopaque, parent: *gtk.Window) void,
};
/// A login-screen appearance draft. `follow` sources copy the desktop draft
/// at apply time (the historical sync behavior); the rest override it.
pub const Draft = struct {
    background: enum { follow, image, color, gradient } = .follow,
    image_path: ?[]const u8 = null,
    color: ?[]const u8 = null,
    fit: enum { cover, contain } = .cover,
    follow_opacity: bool = true,
    opacity: u8 = 86,
    clock_12h: bool = false,
    theme: enum { follow, dark, light, gtk } = .follow,
    gtk_name: ?[]const u8 = null,
};
pub const View = struct {
    root: *gtk.Box,
    choose: *gtk.Button,
    current: *gtk.Button,
    hint: *gtk.Label,
    picker: ?*gtk.Dialog = null,
    layering: ?Layering = null,
    status: *gtk.Label,
    context: *anyopaque,
    get: *const fn (*anyopaque, std.mem.Allocator) anyerror!model.Preferences,
    job: ?*Job = null,
    provider: model.BackgroundProvider = .pearl,
    helper_ok: bool = true,
    has_result: bool = false,
    pub fn create(host: *gtk.Box, context: *anyopaque, get: @FieldType(View, "get"), layering: ?Layering) !*View {
        const self = try a.create(View);
        const box = w.column(8);
        box.as(gtk.Widget).setMarginTop(12);
        box.as(gtk.Widget).setMarginBottom(12);
        host.append(box.as(gtk.Widget));
        const current = w.wrappingButton(@import("i18n").dtr("pearl", "Sync current background"));
        current.as(gtk.Widget).setHalign(.start);
        current.as(gtk.Widget).setVisible(0);
        w.name(current.as(gtk.Widget), @import("i18n").dtr("pearl", "Sync current background"));
        box.append(current.as(gtk.Widget));
        const choose = w.wrappingButton(@import("i18n").dtr("pearl", "Choose image and sync…"));
        choose.as(gtk.Widget).setHalign(.start);
        w.name(choose.as(gtk.Widget), @import("i18n").dtr("pearl", "Choose image and sync"));
        box.append(choose.as(gtk.Widget));
        const hint = w.label(@import("i18n").dtr("pearl", "Uses the current skwd-wall-v2 still (static image or video/poster). Choosing an image overrides it for the login screen."), "pearl-secondary");
        hint.setWrap(1);
        hint.as(gtk.Widget).setVisible(0);
        box.append(hint.as(gtk.Widget));
        const status = w.label(@import("i18n").dtr("pearl", "Copies this background and theme. Administrator authentication is required."), "pearl-secondary");
        status.setWrap(1);
        box.append(status.as(gtk.Widget));
        self.* = .{ .root = box, .choose = choose, .current = current, .hint = hint, .status = status, .context = context, .get = get, .layering = layering };
        if (glib.fileTest(helper(), .{ .is_executable = true }) == 0) {
            self.helper_ok = false;
            choose.as(gtk.Widget).setSensitive(0);
            current.as(gtk.Widget).setSensitive(0);
            status.setText(@import("i18n").dtr("pearl", "Install Pearl Greeter to sync its appearance."));
        }
        _ = gtk.Button.signals.clicked.connect(choose, *View, chooseClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(current, *View, currentClicked, self, .{});
        return self;
    }
    /// Skwd still sync is offered only while the selected background provider is
    /// skwd-wall-v2; Pearl keeps the existing image/color path only.
    pub fn setProvider(self: *View, provider: model.BackgroundProvider) void {
        self.provider = provider;
        const skwd = provider == .skwd_wall_v2;
        self.current.as(gtk.Widget).setVisible(@intFromBool(skwd));
        self.hint.as(gtk.Widget).setVisible(@intFromBool(skwd));
        if (!self.has_result and self.job == null and self.helper_ok) {
            self.status.setText(if (skwd) @import("i18n").dtr("pearl", "Copies the current skwd-wall-v2 still and theme. Administrator authentication is required.") else @import("i18n").dtr("pearl", "Copies this background and theme. Administrator authentication is required."));
        }
    }
    fn currentClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.start(null);
    }
    pub fn destroy(self: *View) void {
        if (self.job) |job| job.owner = null;
        self.closePicker(false);
        a.destroy(self);
    }
    fn chooseClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        if (self.job != null or self.picker != null) return;
        const root = self.choose.as(gtk.Widget).getRoot() orelse return;
        const parent = object.ext.cast(gtk.Window, root) orelse return;
        // A native dialog cannot be parented to a layer-shell popup: it never
        // gains the seat, and the popup's focus-loss dismissal would free this
        // view while the dialog's response handler still points at it.
        const picker = files.create(@import("i18n").dtr("pearl", "Login screen background"), .open);
        files.setStateKey(picker, "first-party/greeter-sync-image");
        self.picker = picker;
        _ = picker.ref();
        const window = picker.as(gtk.Window);
        window.setTransientFor(parent);
        window.setModal(1);
        window.setDefaultSize(1040, 680);
        files.setLocalOnly(picker, 1);
        if (self.layering) |layering| layering.prepare(self.context, window, parent);
        const filter = gtk.FileFilter.new();
        filter.addMimeType("image/png");
        filter.addMimeType("image/jpeg");
        filter.setName(@import("i18n").dtr("pearl", "Images"));
        files.addFilter(picker, filter);
        filter.unref();
        _ = gtk.Dialog.signals.response.connect(picker, *View, picked, self, .{});
        window.present();
    }
    fn closePicker(self: *View, restore_parent: bool) void {
        const picker = self.picker orelse return;
        self.picker = null;
        const window = picker.as(gtk.Window);
        const layering = if (restore_parent) self.layering else null;
        const parent = if (layering != null) window.getTransientFor() else null;
        if (parent) |value| value.as(gtk.Widget).setVisible(0);
        window.destroy();
        window.unref();
        if (parent) |value| {
            // Mapping an on-demand layer restores focus without retaining a
            // permanent exclusive keyboard grab after the chooser closes.
            layering.?.restore(self.context, value);
            value.present();
        }
    }
    fn picked(dialog: *gtk.Dialog, response: c_int, self: *View) callconv(.c) void {
        defer self.closePicker(true);
        if (response != @backingInt(gtk.ResponseType.accept)) return;
        const file = files.getFile(dialog) orelse return;
        defer file.unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.start(std.mem.span(path));
    }
    /// Authenticated sync without the image picker: login-section controls
    /// save through the same writer using the already-configured appearance.
    pub fn syncNow(self: *View) void {
        if (@import("build_options").test_hooks) log.info("event=greeter-sync-now", .{});
        self.start(null);
    }
    /// Authenticated apply of an editor draft through the same writer.
    pub fn applyDraft(self: *View, draft: Draft) void {
        if (@import("build_options").test_hooks) log.info("event=greeter-apply-draft", .{});
        self.startWith(null, draft);
    }
    pub fn skwdStillSyncAvailable(self: *const View) bool {
        return self.provider == .skwd_wall_v2;
    }
    fn start(self: *View, override: ?[]const u8) void {
        self.startWith(override, null);
    }
    fn startWith(self: *View, override: ?[]const u8, draft: ?Draft) void {
        if (self.job != null) return;
        const job = a.create(Job) catch return;
        job.* = .{ .owner = self, .arena = .init(a), .cancel = gio.Cancellable.new() };
        const alloc = job.arena.allocator();
        if (override) |path| {
            job.override = alloc.dupeSentinel(u8, path, 0) catch {
                job.destroy();
                return;
            };
        }
        if (draft) |value| {
            var copy = value;
            if (value.image_path) |path| copy.image_path = alloc.dupe(u8, path) catch {
                job.destroy();
                return;
            };
            if (value.color) |color| copy.color = alloc.dupe(u8, color) catch {
                job.destroy();
                return;
            };
            if (value.gtk_name) |name| copy.gtk_name = alloc.dupe(u8, name) catch {
                job.destroy();
                return;
            };
            job.draft = copy;
        }
        job.prefs = self.get(self.context, alloc) catch {
            self.status.setText(@import("i18n").dtr("pearl", "Correct the invalid appearance settings before syncing."));
            job.destroy();
            return;
        };
        job.prefs.validate() catch {
            self.status.setText(@import("i18n").dtr("pearl", "Correct the invalid appearance settings before syncing."));
            job.destroy();
            return;
        };
        job.gtk_dark = job.prefs.theme.variant == .dark;
        // Resolve an empty GTK selection in the user's GTK context, before elevation.
        if (job.prefs.theme.mode == .gtk and job.prefs.theme.gtk_name.len == 0) {
            if (gtk.Settings.getDefault()) |settings| {
                var name: ?[*:0]u8 = null;
                var dark: c_int = 0;
                settings.as(object.Object).get("gtk-theme-name", &name, "gtk-application-prefer-dark-theme", &dark, @as(?[*:0]const u8, null));
                job.gtk_dark = dark != 0;
                if (name) |value| {
                    defer glib.free(value);
                    job.prefs.theme.gtk_name = alloc.dupe(u8, std.mem.span(value)) catch "";
                }
            }
            if (glib.getenv("GTK_THEME")) |theme_override| {
                job.prefs.theme.gtk_name = alloc.dupe(u8, std.mem.span(theme_override)) catch "";
                job.gtk_dark = false; // The override includes its own optional variant.
            }
        }
        const runtime = std.mem.span(glib.getUserRuntimeDir());
        job.runtime_dir = alloc.dupe(u8, runtime) catch "";
        self.job = job;
        self.has_result = false;
        self.choose.as(gtk.Widget).setSensitive(0);
        self.current.as(gtk.Widget).setSensitive(0);
        self.status.setText(@import("i18n").dtr("pearl", "Syncing appearance…"));
        job.timer = glib.timeoutAdd(180000, Job.timedOut, job);
        const task = gio.Task.new(null, job.cancel, Job.completed, job);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(job, null);
        task.runInThread(Job.work);
        task.unref();
    }
};
fn helper() [*:0]const u8 {
    if (@import("build_options").test_hooks) if (glib.getenv("PEARL_TEST_GREETER_SYNC")) |value| return value;
    return "/usr/lib/pearl/pearl-greeter-sync";
}
const socket_path = "/run/pearl/greeter-sync.sock";
const SocketResult = enum { ok, denied, failed, system_theme };
const SocketAddress = extern struct { family: u16, path: [108]u8 };
/// null means no service socket: the caller falls back to pkexec.
fn socketSync(input: [:0]u8) ?SocketResult {
    const fd = std.c.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var addr = SocketAddress{ .family = std.os.linux.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..socket_path.len], socket_path);
    const rc = std.c.connect(fd, @ptrCast(&addr), @sizeOf(SocketAddress));
    if (rc < 0) return null;
    var offset: usize = 0;
    while (offset < input.len) {
        const n = std.c.write(fd, input.ptr + offset, input.len - offset);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return .failed;
        }
        offset += @intCast(n);
    }
    var line: [256]u8 = undefined;
    var used: usize = 0;
    while (used < line.len) {
        var one: [1]u8 = undefined;
        const n = std.c.read(fd, &one, 1);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            return .failed;
        }
        if (n == 0 or one[0] == '\n') break;
        line[used] = one[0];
        used += 1;
    }
    const text = std.mem.trim(u8, line[0..used], " \r");
    if (std.mem.eql(u8, text, "ok")) return .ok;
    if (std.mem.eql(u8, text, "denied")) return .denied;
    if (std.mem.eql(u8, text, "SystemThemeRequired")) return .system_theme;
    return .failed;
}
fn readWallpaper(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try alloc.dupeSentinel(u8, path, 0);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return error.ImageUnavailable;
    defer _ = std.c.close(fd);
    var stat: std.os.linux.Statx = undefined;
    if (std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stat) != 0 or !std.c.S.ISREG(stat.mode)) return error.InvalidImage;
    return writer.read(fd, max_source_image) catch |err| switch (err) {
        error.TooLarge => error.SourceTooLarge,
        else => err,
    };
}
const Job = struct {
    owner: ?*View,
    arena: std.heap.ArenaAllocator,
    cancel: *gio.Cancellable,
    prefs: model.Preferences = .{},
    override: ?[:0]u8 = null,
    draft: ?Draft = null,
    runtime_dir: []const u8 = "",
    skwd_used: bool = false,
    skwd_fallback: bool = false,
    skwd_kind: []const u8 = "",
    timer: c_uint = 0,
    err: ?anyerror = null,
    denied: bool = false,
    gtk_dark: bool = false,
    fn destroy(self: *Job) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.cancel.unref();
        self.arena.deinit();
        a.destroy(self);
    }
    fn timedOut(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Job = @ptrCast(@alignCast(data.?));
        self.timer = 0;
        self.cancel.cancel();
        return 0;
    }
    fn work(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, _: ?*gio.Cancellable) callconv(.c) void {
        const self: *Job = @ptrCast(@alignCast(data.?));
        self.run() catch |err| {
            self.err = err;
        };
        task.returnBoolean(1);
    }
    fn run(self: *Job) !void {
        const alloc = self.arena.allocator();
        const prefs = self.prefs;
        const draft = self.draft;
        const draft_theme: ?@FieldType(Draft, "theme") = if (draft) |d| d.theme else null;
        const independent_theme = draft_theme != null and draft_theme.? != .follow;
        const desktop_theme: @FieldType(writer.Request, "theme") = if (prefs.theme.mode == .gtk) .gtk else if (prefs.theme.variant == .light) .material_light else .material_dark;
        const draft_background: ?@FieldType(Draft, "background") = if (draft) |d| d.background else null;
        const follow_background = draft_background == null or draft_background.? == .follow;
        var request: writer.Request = .{
            .theme = if (draft_theme) |t| switch (t) {
                .follow => desktop_theme,
                .dark => .material_dark,
                .light => .material_light,
                .gtk => .gtk,
            } else desktop_theme,
            .gtk_theme = if (draft_theme) |t| (if (t == .gtk) draft.?.gtk_name else null) else if (prefs.theme.mode == .gtk and prefs.theme.gtk_name.len != 0) prefs.theme.gtk_name else null,
            .wallpaper_fit = if (prefs.wallpaper.mode == .contain) .contain else .cover,
            .wallpaper_color = if (draft) |d| switch (d.background) {
                .color => d.color,
                .gradient => null,
                .follow, .image => if (prefs.wallpaper.mode == .gradient) null else prefs.wallpaper.color,
            } else if (prefs.wallpaper.mode == .gradient) null else prefs.wallpaper.color,
        };
        // The greeter's frost matches the bar's custom opacity; automatic stays
        // theme-owned on both sides. An editor draft may pin its own percent.
        request.surface_opacity = if (draft) |d| (if (d.follow_opacity) (if (prefs.bar.background_opacity.mode == .custom) prefs.bar.background_opacity.percent else null) else d.opacity) else if (prefs.bar.background_opacity.mode == .custom) prefs.bar.background_opacity.percent else null;
        request.clock_12h = if (draft) |d| d.clock_12h else prefs.login.clock_12h;
        if (!independent_theme) if (request.gtk_theme) |name| {
            if (self.gtk_dark) request.gtk_theme = try std.fmt.allocPrint(alloc, "{s}:dark", .{name});
        };
        // Mirror the shell's own palette gate: dynamic mode derives the desktop
        // colors from wallpaper/seed regardless of the matugen application
        // toggle, which only gates per-app theming. The palette is always
        // Pearl-owned, even when the synced still comes from skwd. An
        // independent login theme keeps the stock Material pair instead.
        const palette_wanted = request.theme != .gtk and prefs.theme.mode == .dynamic and (draft_theme == null or draft_theme.? == .follow);
        const manual = self.override != null or (draft_background != null and draft_background.? == .image);
        const skwd_selected = !manual and follow_background and prefs.background.provider == .skwd_wall_v2;
        var skwd_bytes: ?[]const u8 = null;
        if (skwd_selected) {
            if (still_manifest.currentStill(alloc, self.runtime_dir)) |current| {
                skwd_bytes = current.image;
                self.skwd_used = true;
                self.skwd_kind = @tagName(current.entry.kind);
                request.wallpaper_fit = switch (background.greeterFit(current.entry.fill)) {
                    .contain => .contain,
                    .cover => .cover,
                };
                request.wallpaper_origin = "skwd_wall_v2";
                request.wallpaper_kind = @tagName(current.entry.kind);
                request.wallpaper_fingerprint = current.entry.fingerprint;
            } else |err| {
                self.skwd_fallback = true;
                log.warn("event=greeter-skwd-fallback reason={s}", .{@errorName(err)});
            }
        }
        const pearl_image_wanted = manual or (follow_background and (prefs.wallpaper.mode == .cover or prefs.wallpaper.mode == .contain));
        const wants_image = skwd_bytes != null or pearl_image_wanted;
        const draft_path: ?[]const u8 = if (draft) |d| (if (d.background == .image) d.image_path else null) else null;
        const pearl_path: []const u8 = self.override orelse draft_path orelse prefs.wallpaper.path;
        var pearl_bytes: ?[]u8 = null;
        defer if (pearl_bytes) |bytes| a.free(bytes);
        if ((wants_image and skwd_bytes == null) or (palette_wanted and prefs.theme.source == .wallpaper)) {
            pearl_bytes = readWallpaper(alloc, pearl_path) catch |err| blk: {
                if (wants_image and skwd_bytes == null) return err;
                break :blk null;
            };
        }
        if (wants_image) {
            const bytes = skwd_bytes orelse pearl_bytes orelse return error.ImageUnavailable;
            if (!@import("../services/artwork.zig").dimensionsWithin(bytes, 16384, 64 * 1024 * 1024)) return error.InvalidImage;
            const storage = glib.Bytes.new(bytes.ptr, bytes.len);
            defer storage.unref();
            const stream = gio.MemoryInputStream.newFromBytes(storage);
            defer stream.unref();
            const image = pixbuf.Pixbuf.newFromStreamAtScale(stream.as(gio.InputStream), 3840, 2160, 1, self.cancel, null) orelse return error.InvalidImage;
            defer image.unref();
            var png: [*]u8 = undefined;
            var png_len: usize = 0;
            if (image.saveToBufferv(&png, &png_len, "png", null, null, null) == 0) return error.InvalidImage;
            defer glib.free(png);
            if (png_len > writer.max_image) return error.ResultTooLarge;
            const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png_len));
            request.image = std.base64.standard.Encoder.encode(encoded, png[0..png_len]);
            if (skwd_bytes == null) {
                request.wallpaper_origin = if (manual) "manual" else "pearl";
                request.wallpaper_kind = "image";
            }
        } else if (skwd_bytes == null) {
            request.wallpaper_origin = "pearl";
            request.wallpaper_kind = "color";
        }
        // An explicit editor fit wins over the desktop/skwd-derived fit only
        // for a custom image; other sources keep their derived fit.
        if (draft) |d| if (d.background == .image) {
            request.wallpaper_fit = if (d.fit == .contain) .contain else .cover;
        };
        if (palette_wanted) {
            // Reuse the shell's matugen cache; the greeter never runs matugen.
            const cache = try std.fmt.allocPrintSentinel(alloc, "{s}/pearl/matugen", .{std.mem.span(glib.getUserCacheDir())}, 0);
            @import("pearl-themes").io.mkdir(cache) catch {};
            var hit = false;
            if (@import("pearl-themes").generator.full(alloc, prefs.theme, pearl_bytes, cache, self.cancel, &hit)) |render| {
                const theme_mod = @import("libpearl").theme;
                // Ship only JSON the greeter can expand for both variants.
                if (theme_mod.matugenPalette(alloc, render.json, "dark")) |dark| {
                    if (theme_mod.validate(dark)) |_| {
                        if (theme_mod.matugenPalette(alloc, render.json, "light")) |light| {
                            if (theme_mod.validate(light)) |_| {
                                const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(render.json.len));
                                request.palette = std.base64.standard.Encoder.encode(encoded, render.json);
                                log.info("event=greeter-palette-sent bytes={d}", .{render.json.len});
                            } else |_| log.warn("event=greeter-palette-skip reason=light-contrast", .{});
                        } else |_| log.warn("event=greeter-palette-skip reason=light-parse", .{});
                    } else |_| log.warn("event=greeter-palette-skip reason=dark-contrast", .{});
                } else |_| log.warn("event=greeter-palette-skip reason=dark-parse", .{});
            } else |err| {
                log.warn("event=greeter-palette-skip reason={s}", .{@errorName(err)});
            }
        } else {
            log.info("event=greeter-palette-skip reason={s}", .{if (request.theme == .gtk) "gtk-theme" else "static-mode"});
        }
        if (self.cancel.isCancelled() != 0) return error.Cancelled;
        const json = try std.json.Stringify.valueAlloc(alloc, request, .{});
        const input = try alloc.dupeSentinel(u8, json, 0);
        const test_bypass = @import("build_options").test_hooks and glib.getenv("PEARL_TEST_GREETER_SYNC") != null;
        // Prefer the socket-activated root service: it authorizes against the
        // caller's login session, which pkexec cannot resolve when Pearl runs
        // outside a logind session scope.
        if (!test_bypass) {
            if (socketSync(input)) |result| {
                switch (result) {
                    .ok => return,
                    .denied => {
                        self.denied = true;
                        return;
                    },
                    .system_theme => return error.SystemThemeRequired,
                    // A broken or mismatched service (rolling upgrade with an
                    // old helper behind the socket) must not block the pkexec
                    // path that worked before the socket existed.
                    .failed => {},
                }
            }
        }
        var args = [_:null]?[*:0]const u8{ "/usr/bin/pkexec", helper(), "--apply" };
        var start: usize = 0;
        if (test_bypass) start = 1;
        const process = gio.Subprocess.newv(@ptrCast(args[start..].ptr), .{ .stdin_pipe = true, .stdout_silence = true, .stderr_pipe = true }, null) orelse return error.HelperUnavailable;
        defer process.unref();
        var stderr: [*:0]u8 = undefined;
        if (process.communicateUtf8(input, self.cancel, null, &stderr, null) == 0) {
            process.forceExit();
            return error.Cancelled;
        }
        defer glib.free(stderr);
        if (process.getIfExited() == 0) return error.SyncFailed;
        const code = process.getExitStatus();
        if (code == 126 or code == 127) {
            self.denied = true;
            return;
        }
        if (code != 0) {
            if (std.mem.indexOf(u8, std.mem.span(stderr), "SystemThemeRequired") != null) return error.SystemThemeRequired;
            return error.SyncFailed;
        }
    }
    fn completed(_: ?*object.Object, _: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Job = @ptrCast(@alignCast(data.?));
        defer self.destroy();
        if (self.owner) |owner| {
            owner.job = null;
            owner.has_result = true;
            if (owner.helper_ok) {
                owner.choose.as(gtk.Widget).setSensitive(1);
                owner.current.as(gtk.Widget).setSensitive(1);
            }
            const message: [:0]const u8 = if (self.denied)
                (@import("i18n").dtr("pearl", "Sync cancelled or not authorized."))
            else if (self.err) |err| switch (err) {
                error.SourceTooLarge => @import("i18n").dtr("pearl", "Choose an image smaller than 64 MiB."),
                error.ResultTooLarge => @import("i18n").dtr("pearl", "The resized login screen copy is still larger than 16 MiB. Choose a simpler image."),
                error.InvalidImage, error.ImageUnavailable => @import("i18n").dtr("pearl", "Choose a readable PNG/JPEG up to 64 megapixels."),
                error.SystemThemeRequired => @import("i18n").dtr("pearl", "Install this GTK theme system-wide before syncing."),
                else => @import("i18n").dtr("pearl", "Could not sync. Check that Pearl Greeter is installed and authentication completed."),
            } else if (self.skwd_used) blk: {
                const source_label: [:0]const u8 = if (std.mem.eql(u8, self.skwd_kind, "video"))
                    @import("i18n").dtr("pearl", "video still")
                else if (std.mem.eql(u8, self.skwd_kind, "we"))
                    @import("i18n").dtr("pearl", "Wallpaper Engine still")
                else if (std.mem.eql(u8, self.skwd_kind, "static"))
                    @import("i18n").dtr("pearl", "static image")
                else
                    @import("i18n").dtr("pearl", "still");
                break :blk std.fmt.allocPrintSentinel(self.arena.allocator(), "Synced. The login screen will use the current skwd-wall-v2 {s} next time it starts.", .{source_label}, 0) catch @import("i18n").dtr("pearl", "Synced. The login screen will use the current skwd-wall-v2 still next time it starts.");
            } else if (self.skwd_fallback)
                @import("i18n").dtr("pearl", "Synced. The skwd-wall-v2 still was unavailable, so the login screen will use Pearl's background.")
            else
                @import("i18n").dtr("pearl", "Synced. The login screen will use this appearance next time it starts.");
            owner.status.setText(message);
            log.info("event=greeter-appearance-sync success={}", .{self.err == null and !self.denied});
        }
    }
};
