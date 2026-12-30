//! One coalesced worker prepares immutable settings/appearance, then commits them.
//! GTK providers are validated on the main thread before saving or swapping.
const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const object = @import("gobject2");
const pixbuf = @import("gdkpixbuf2");
const model = @import("preferences.zig");
const crop = @import("crop_policy.zig");
const io = @import("pearl-themes").io;
const theme = @import("libpearl").theme;
const published = @import("published_appearance.zig");
const background_policy = @import("background_policy.zig");
const background_picker = @import("background_picker.zig");
const SkwdBackground = @import("skwd_wall_background.zig").Supervisor;
const qt = @import("pearl-themes").qt;
const qt_integration = @import("qt_integration.zig");
const generator = @import("pearl-themes").generator;
const log = std.log.scoped(.config);
const a = std.heap.c_allocator;
const applications = @import("pearl-themes").application_profiles;
const app_provider = @import("pearl-themes").theme_provider;
pub const Job = struct {
    service: *Service,
    arena: std.heap.ArenaAllocator,
    cancel: *gio.Cancellable,
    stage: enum { prepare, recover, persist, applications, integrate } = .prepare,
    generation: u64 = 0,
    image_event: bool = false,
    palette_event: bool = false,
    local_palette: ?@import("pearl-themes").palette_file.File = null,
    image_hash: ?[64]u8 = null,
    verify_image: bool = false,
    image_changed: bool = false,
    watch_path: []const u8 = "",
    application_digest: []const u8 = "",
    disk_application_digest: []const u8 = "",
    renderer: generator.Context = .{},
    started_us: i64 = 0,
    timed_out: bool = false,
    previous_desired_generation: u64 = 0,
    previous_applied_generation: u64 = 0,
    previous_target_generations: [@import("pearl-themes").matugen_profiles.count]u64 = @splat(0),
    requested: ?[]const u8 = null,
    first_install: bool = false,
    draft_revision: ?u64 = null,
    scoped_patch: bool = false,
    expected: [64]u8,
    disk: ?io.Read = null,
    prefs: model.Preferences = .{},
    json: []const u8 = "{}",
    css: [:0]const u8 = "",
    appearance_style_css: []const u8 = "",
    image: ?*pixbuf.Pixbuf = null,
    texture: ?*gdk.Texture = null,
    provider: ?*gtk.CssProvider = null,
    native_provider: ?*gtk.CssProvider = null,
    native_name: [:0]const u8 = "",
    palette: theme.Palette = theme.dark,
    custom: @import("pearl-themes").resolve.Resolved = .{},
    asset_provider: @import("pearl-themes").assets.Provider = .{},
    dynamic_json: ?[]const u8 = null,
    application_snapshot: @import("pearl-themes").theme_provider.Snapshot = .{},
    application_result: @import("pearl-themes").matugen_profiles.Status = .{},
    application_error: ?anyerror = null,
    applications_unchanged: bool = false,
    failure: ?anyerror = null,
    warning: ?anyerror = null,
    export_error: ?anyerror = null,
    qt_result: qt.Status = .{},
    qt_review_only: bool = false,
    qt_review: ?qt_integration.Review = null,
    qt_reviewed: ?[64]u8 = null,
    cache_hit: bool = false,
    recovered: bool = false,
    obsolete: bool = false,
    unchanged: bool = false,
    skip_unchanged: bool = false,
    fn destroy(self: *Job) void {
        if (self.qt_review) |review_| a.free(review_.text);
        if (self.image) |p| p.unref();
        if (self.texture) |p| p.unref();
        if (self.provider) |p| p.unref();
        if (self.native_provider) |p| p.unref();
        self.asset_provider.deinit();
        self.cancel.unref();
        self.arena.deinit();
        a.destroy(self);
    }
};
pub const Service = struct {
    app: *gio.Application,
    display: *gdk.Display,
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
    observer_context: ?*anyopaque = null,
    observer: ?*const fn (*anyopaque) void = null,
    completed_job: u64 = 0,
    completed_error: ?anyerror = null,
    /// Third argument: true for a user-requested apply, false for a disk load.
    validate: ?*const fn (*anyopaque, model.Preferences, bool) anyerror!void = null,
    dir: [:0]u8 = undefined,
    cache_dir: [:0]u8 = undefined,
    path: [:0]u8 = undefined,
    good_path: [:0]u8 = undefined,
    monitor: ?*gio.FileMonitor = null,
    wallpaper_watch: @import("wallpaper_watch.zig").Watch = .{},
    candidate_watch: @import("wallpaper_watch.zig").Watch = .{},
    publication: @import("pearl-themes").publication.Gate = .{},
    publication_initialized: bool = false,
    integration_retry: bool = false,
    pending_image: bool = false,
    pending_palette: bool = false,
    image_retry: bool = false,
    watcher_error: ?[]const u8 = null,
    application_action_generation: u64 = 0,
    live: ?*Job = null,
    job: ?*Job = null,
    running: bool = false,
    pending_reload: bool = false,
    force_reload: bool = false,
    debounce: c_uint = 0,
    deadline: c_uint = 0,
    revision: u64 = 0,
    appearance: u64 = 0,
    observed: [64]u8 = io.digest("missing"),
    err: ?anyerror = null,
    export_error: ?anyerror = null,
    qt_status: qt.Status = .{},
    application_status: @import("pearl-themes").matugen_profiles.Status = .{},
    application_job_serial: u64 = 0,
    integration_allowed: bool = false,
    shell_appearance: bool = false,
    qt_review_text: @import("../services/policy.zig").Text(16385) = .{},
    qt_review_digest: ?[64]u8 = null,
    jobs: u64 = 0,
    theme_jobs: @import("../theme/jobs.zig").Manager = .{},
    theme_discovery: @import("pearl-themes").discovery.Discovery = .{},
    draft: @import("draft.zig").Draft = .{},
    /// Owned only by the shell's appearance service; lock/greeter never probe skwd.
    skwd: ?*SkwdBackground = null,
    pub fn notify(self: *Service) void {
        self.changed(self.context);
        if (self.observer) |observer| observer(self.observer_context.?);
    }
    pub fn keepDraft(self: *Service, json: []const u8, expected: u64, revision: u64) !u64 {
        const current = try std.json.Stringify.valueAlloc(a, self.prefs(), .{});
        defer a.free(current);
        const serial = try self.draft.keep(a, json, expected, revision, self.revision, current);
        self.notify();
        return serial;
    }
    pub fn discardDraft(self: *Service, expected: u64) !void {
        try self.draft.discard(a, expected);
        self.notify();
    }
    pub fn mergeDraft(self: *Service, expected: u64) !void {
        if (self.job != null or self.pending_reload) return error.Busy;
        const current = try std.json.Stringify.valueAlloc(a, self.prefs(), .{});
        defer a.free(current);
        try self.draft.merge(a, expected, self.revision, current);
        self.notify();
    }
    pub fn applyDraft(self: *Service, expected: u64, revision: u64) !void {
        try self.draft.check(expected);
        if (self.draft.base_revision != revision) return error.Conflict;
        try self.apply(self.draft.text orelse return error.NoDraft, revision);
    }

    pub fn prefs(self: *const Service) model.Preferences {
        return if (self.live) |v| v.prefs else .{};
    }
    pub fn start(self: *Service) !void {
        self.dir = try std.fmt.allocPrintSentinel(a, "{s}/pearl", .{std.mem.span(glib.getUserConfigDir())}, 0);
        errdefer a.free(self.dir);
        self.cache_dir = try std.fmt.allocPrintSentinel(a, "{s}/pearl/themes", .{std.mem.span(glib.getUserCacheDir())}, 0);
        errdefer a.free(self.cache_dir);
        self.path = try std.fmt.allocPrintSentinel(a, "{s}/preferences.json", .{self.dir}, 0);
        errdefer a.free(self.path);
        self.good_path = try std.fmt.allocPrintSentinel(a, "{s}/last-good.json", .{self.dir}, 0);
        errdefer a.free(self.good_path);
        try io.mkdir(self.dir);
        try io.mkdir(self.cache_dir);
        const file = gio.File.newForPath(self.dir);
        defer file.unref();
        self.monitor = file.monitorDirectory(.{ .watch_moves = true }, null, null) orelse return error.MonitorUnavailable;
        if (self.monitor) |m| _ = gio.FileMonitor.signals.changed.connect(m, *Service, fileChanged, self, .{});
        self.wallpaper_watch.context = self;
        self.wallpaper_watch.changed = wallpaperChanged;
        self.candidate_watch.context = self;
        self.candidate_watch.changed = candidateWallpaperChanged;
        self.publication.mutex.init();
        self.publication_initialized = true;
        if (self.shell_appearance) self.skwd = SkwdBackground.create(self, backgroundChanged) catch null;
        self.running = true;
        self.theme_jobs.context = self;
        self.theme_jobs.finished = themeJobFinished;
        if (self.shell_appearance) try self.theme_discovery.start(self.app, self, themeCatalogChanged);
        self.reload();
    }
    pub fn stop(self: *Service) void {
        if (!self.running) return;
        self.running = false;
        if (self.skwd) |background| {
            background.shutdown();
            a.destroy(background);
            self.skwd = null;
        }
        self.wallpaper_watch.stop();
        self.candidate_watch.stop();
        _ = self.publication.advance();
        self.theme_jobs.stop();
        if (self.theme_discovery.active) self.theme_discovery.stop();
        self.draft.deinit(a);
        if (self.monitor) |m| {
            _ = m.cancel();
            m.unref();
            self.monitor = null;
        }
        if (self.debounce != 0) _ = glib.Source.remove(self.debounce);
        self.debounce = 0;
        if (self.job) |j| {
            j.obsolete = true;
            j.cancel.cancel();
        }
        if (self.live) |j| {
            self.removeProviders(j);
            if (self.job != j) j.destroy();
            self.live = null;
        }
        // Active workers keep paths alive until their application hold drains.
        if (self.job == null) self.freePaths();
    }
    fn freePaths(self: *Service) void {
        self.clearPublication();
        a.free(self.dir);
        a.free(self.path);
        a.free(self.good_path);
        a.free(self.cache_dir);
    }
    fn clearPublication(self: *Service) void {
        if (!self.running and self.job == null and self.theme_jobs.job == null and self.publication_initialized) {
            self.publication.mutex.clear();
            self.publication_initialized = false;
        }
    }
    fn themeCatalogChanged(context: *anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (self.running) {
            if (@import("pearl-themes").palette_file.editable(@import("pearl-themes").palette_file.selected(self.prefs().theme))) {
                self.pending_palette = true;
                self.queueReload(true);
            }
            self.notify();
        }
    }
    fn backgroundChanged(context: *anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (self.running) self.notify();
    }
    fn configureBackground(self: *Service, preferences: model.Preferences) void {
        if (self.skwd) |background| background.configure(preferences);
    }
    /// Runtime background renderer for surface/picker decisions.
    pub fn backgroundMode(self: *const Service) background_policy.Renderer {
        const provider = self.prefs().background.provider;
        if (provider != .skwd_wall_v2) return .pearl;
        if (self.skwd) |background| return background.effective();
        return .fallback;
    }
    pub fn backgroundStatus(self: *Service, alloc: std.mem.Allocator) !background_policy.Status {
        const current = self.prefs();
        const provider = current.background.provider;
        if (provider != .skwd_wall_v2) return .{ .provider = .pearl, .effective = .pearl, .availability = .pearl };
        var current_status: background_policy.Status = if (self.skwd) |background| background.snapshot(alloc) catch .{ .provider = .skwd_wall_v2, .effective = .fallback, .availability = .unavailable } else .{ .provider = .skwd_wall_v2, .effective = .fallback, .availability = .unavailable };
        current_status.provider = provider;
        current_status.effective = self.backgroundMode();
        if (current.background.item) |item| {
            current_status.item = .{ .kind = item.kind, .path = try alloc.dupe(u8, item.path), .we_id = try alloc.dupe(u8, item.we_id) };
        } else current_status.item = null;
        return current_status;
    }
    pub fn retryBackground(self: *Service) void {
        if (self.skwd) |background| background.retry();
    }
    pub fn backgroundStatusAvailable(self: *Service) bool {
        return self.skwd != null;
    }
    pub fn backgroundTargets(self: *Service, alloc: std.mem.Allocator, out: *std.ArrayList(background_picker.Target)) !void {
        try background_picker.targets(alloc, self.prefs(), out);
    }
    fn themeJobFinished(context: *anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (!self.running) {
            self.clearPublication();
            return;
        }
        self.updateApplicationJob();
        if (self.pending_reload and self.debounce == 0) self.debounce = glib.timeoutAdd(1, debounced, self);
        if (self.theme_jobs.error_code == null) switch (self.theme_jobs.last_action) {
            .catalog, .install, .import_archive, .remove, .rollback, .palette_init, .palette_write, .palette_import => self.theme_discovery.request(),
            else => {},
        };
    }
    pub fn setIntegrationAllowed(self: *Service, allowed: bool) void {
        const was_allowed = self.integration_allowed;
        self.integration_allowed = allowed;
        if (!allowed) {
            if (self.job) |j| if (j.stage == .integrate or j.stage == .applications) {
                _ = self.publication.advance();
                j.cancel.cancel();
                self.integration_retry = true;
            };
        } else if (!was_allowed) {
            self.integration_retry = true;
            self.resumeIntegration();
        }
    }
    fn resumeIntegration(self: *Service) void {
        if (self.running and self.integration_allowed and self.integration_retry and self.job == null and !self.pending_reload and self.live != null) {
            self.integration_retry = false;
            self.retryQt(self.revision, false, null) catch {};
        }
    }
    pub fn retryQt(self: *Service, revision: u64, review_only: bool, reviewed: ?[64]u8) !void {
        if (!self.running or !self.integration_allowed) return error.Unavailable;
        if (self.job != null or self.pending_reload) return error.Busy;
        if (self.cancelApplicationActionBusy()) return error.Busy;
        if (revision != self.revision) return error.Conflict;
        const j = self.live orelse return error.Unavailable;
        if (j.recovered) return error.Unavailable;
        j.cancel.unref();
        j.cancel = gio.Cancellable.new();
        j.qt_review_only = review_only;
        j.qt_reviewed = reviewed;
        j.qt_review = null;
        j.timed_out = false;
        j.stage = if (review_only) .integrate else .applications;
        if (!review_only) {
            j.previous_applied_generation = self.application_status.applied_generation;
            for (self.application_status.targets, &j.previous_target_generations) |target, *generation| generation.* = target.applied_generation;
            j.generation = self.publication.advance();
            j.renderer = .{};
            j.applications_unchanged = false;
            self.application_status.busy = true;
            self.application_status.desired_generation = j.generation;
        }
        j.started_us = glib.getMonotonicTime();
        self.job = j;
        self.qt_status.busy = true;
        self.deadline = glib.timeoutAdd(15000, timedOut, self);
        self.dispatch(j);
        self.notify();
    }
    pub fn reload(self: *Service) void {
        self.queueReload(true);
    }
    fn wallpaperChanged(context: *anyopaque, invalid: bool) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (!self.running) return;
        if (invalid) {
            self.watcher_error = "WallpaperMonitorUnavailable";
            self.application_status.watcher_error = self.watcher_error;
            self.wallpaper_watch.stop();
        }
        self.pending_image = true;
        self.image_retry = false;
        log.debug("event=wallpaper-changed", .{});
        self.queueReload(true);
    }
    fn candidateWallpaperChanged(context: *anyopaque, _: bool) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (!self.running) return;
        self.pending_image = true;
        self.image_retry = false;
        self.queueReload(true);
    }
    fn queueReload(self: *Service, force: bool) void {
        if (!self.running) return;
        self.cancelApplicationAction();
        if (force) _ = self.publication.advance();
        self.force_reload = self.force_reload or force;
        self.pending_reload = true;
        if (self.job) |j| {
            if (j.stage == .applications or j.stage == .integrate) {
                if (force) j.cancel.cancel();
            } else if (j.requested == null and !(j.stage == .persist and j.first_install)) {
                // First installation writes preferences too. Its own file
                // monitor event must not cancel that commit.
                self.force_reload = self.force_reload or !j.skip_unchanged;
                self.pending_image = self.pending_image or j.image_event;
                self.pending_palette = self.pending_palette or j.palette_event;
                j.obsolete = true;
                j.cancel.cancel();
            }
        }
        if (self.debounce != 0) _ = glib.Source.remove(self.debounce);
        self.debounce = glib.timeoutAdd(180, debounced, self);
    }
    fn debounced(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(data.?));
        self.debounce = 0;
        // Preferences writes may be our own commit. Interrupt only after the
        // burst settles; the next read distinguishes an external edit from an
        // unchanged document and resumes integration without another shell swap.
        if (self.pending_reload) if (self.job) |j| {
            if (j.stage == .applications or j.stage == .integrate) {
                _ = self.publication.advance();
                j.cancel.cancel();
            }
        };
        if (self.job == null and self.pending_reload and !self.cancelApplicationActionBusy()) {
            self.pending_reload = false;
            self.launch(null) catch |err| {
                self.err = err;
                self.notify();
            };
        }
        return 0;
    }
    pub fn apply(self: *Service, json: []const u8, revision: u64) !void {
        if (!self.running or self.job != null or self.pending_reload) return error.Busy;
        if (self.cancelApplicationActionBusy()) return error.Busy;
        if (revision != self.revision) return error.Conflict;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try model.parse(arena.allocator(), json);
        try self.launch(json);
    }
    pub fn applyPower(self: *Service, revision: u64, source: @import("power_patch.zig").Source, field: @import("power_patch.zig").Field, value: u32) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const json = try @import("power_patch.zig").patch(alloc, self.prefs(), source, field, value);
        if (self.draft.text) |draft| {
            // Preflight overlap, invalid drafts, and combined validation before disk writes.
            _ = try @import("merge.zig").json(alloc, self.draft.base orelse return error.Conflict, draft, json);
        }
        try self.apply(json, revision);
        self.job.?.draft_revision = null;
        self.job.?.scoped_patch = true;
    }
    pub fn applySoundHide(self: *Service, revision: u64, name: []const u8, hidden: bool) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const json = try @import("sound_patch.zig").patch(alloc, self.prefs(), name, hidden);
        if (self.draft.text) |draft| {
            // Preflight overlap, invalid drafts, and combined validation before disk writes.
            _ = try @import("merge.zig").json(alloc, self.draft.base orelse return error.Conflict, draft, json);
        }
        try self.apply(json, revision);
        self.job.?.draft_revision = null;
        self.job.?.scoped_patch = true;
    }
    fn cancelApplicationActionBusy(self: *Service) bool {
        if (self.theme_jobs.job) |job| if (job.request.action == .application_install or job.request.action == .application_retry or job.request.action == .application_review) {
            _ = self.publication.advance();
            job.cancel.cancel();
            return true;
        };
        return false;
    }
    fn cancelApplicationAction(self: *Service) void {
        _ = self.cancelApplicationActionBusy();
    }
    pub fn updateApplicationJob(self: *Service) void {
        if (self.theme_jobs.job != null or self.theme_jobs.error_code != null or self.application_job_serial == self.theme_jobs.serial or self.theme_jobs.application_revision != self.revision or self.application_action_generation != self.appearance or self.pending_reload) return;
        const bytes = self.theme_jobs.result orelse return;
        const job = self.live orelse return;
        const alloc = job.arena.allocator();
        if (self.theme_jobs.last_action == .application_retry) {
            const Result = struct { application_status: @import("pearl-themes").matugen_profiles.Status };
            const result = @import("libpearl").package_model.parse(Result, alloc, bytes, 120000) catch return;
            self.application_status = result.application_status;
            for (&self.application_status.targets) |*target| if (target.applied_generation != 0) {
                target.applied_generation = job.generation;
            };
            job.application_result = self.application_status;
            self.application_status.watcher_error = self.watcher_error;
            self.application_status.desired_generation = job.generation;
            self.application_status.desired_revision = self.revision;
            var successful = true;
            for (self.application_status.targets) |target| switch (target.state) {
                .failed, .conflict, .unavailable, .unsupported => successful = false,
                else => {},
            };
            if (successful) {
                self.application_status.applied_revision = self.revision;
                self.application_status.applied_generation = job.generation;
            }
        } else if (self.theme_jobs.last_action == .application_install) {
            self.application_status.targets[@backingInt(@import("pearl-themes").matugen_profiles.Application.starship)].state = .applied;
        } else return;
        self.application_job_serial = self.theme_jobs.serial;
        self.notify();
    }
    fn launch(self: *Service, requested: ?[]const u8) !void {
        const j = try a.create(Job);
        j.* = .{ .service = self, .arena = std.heap.ArenaAllocator.init(a), .cancel = gio.Cancellable.new(), .expected = self.observed, .skip_unchanged = !self.force_reload };
        errdefer j.destroy();
        j.generation = self.publication.advance();
        j.previous_desired_generation = self.application_status.desired_generation;
        j.previous_applied_generation = self.application_status.applied_generation;
        for (self.application_status.targets, &j.previous_target_generations) |target, *generation| generation.* = target.applied_generation;
        self.application_status.desired_generation = j.generation;
        self.application_status.busy = true;
        j.image_event = self.pending_image;
        j.palette_event = self.pending_palette;
        j.started_us = glib.getMonotonicTime();
        self.pending_image = false;
        self.pending_palette = false;
        if (requested) |json| {
            j.requested = try j.arena.allocator().dupe(u8, json);
            if (self.draft.text) |draft| {
                if (std.mem.eql(u8, draft, json)) j.draft_revision = self.draft.revision;
            }
        }
        self.job = j;
        self.jobs += 1;
        self.force_reload = false;
        self.deadline = glib.timeoutAdd(15000, timedOut, self);
        self.dispatch(j);
        self.notify();
    }
    fn dispatch(self: *Service, j: *Job) void {
        self.app.hold();
        const task = gio.Task.new(null, j.cancel, completed, j);
        task.setCheckCancellable(0);
        _ = task.setReturnOnCancel(0);
        task.setTaskData(j, null);
        task.runInThread(work);
        task.unref();
    }
    fn timedOut(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Service = @ptrCast(@alignCast(data.?));
        self.deadline = 0;
        if (self.job) |j| {
            j.timed_out = true;
            j.cancel.cancel();
        }
        return 0;
    }
    fn fileChanged(_: *gio.FileMonitor, file: *gio.File, other: ?*gio.File, _: gio.FileMonitorEvent, self: *Service) callconv(.c) void {
        const name = file.getBasename();
        defer if (name) |v| glib.free(v);
        const next = if (other) |o| o.getBasename() else null;
        defer if (next) |v| glib.free(v);
        if ((if (name) |v| std.mem.eql(u8, std.mem.span(v), "preferences.json") else false) or (if (next) |v| std.mem.eql(u8, std.mem.span(v), "preferences.json") else false)) self.queueReload(false);
    }
    fn work(task: *gio.Task, _: ?*object.Object, data: ?*anyopaque, _: ?*gio.Cancellable) callconv(.c) void {
        const j: *Job = @ptrCast(@alignCast(data.?));
        if (j.stage == .prepare) prepare(j) catch |err| {
            if (j.service.appearance == 0 and j.requested == null and j.cancel.isCancelled() == 0) {
                recover(j, err) catch |failure| {
                    j.failure = failure;
                };
            } else j.failure = err;
        } else if (j.stage == .recover) {
            if (j.recovered) {
                if (j.image) |image| {
                    image.unref();
                    j.image = null;
                }
                j.native_name = "";
                j.prefs.theme.mode = .static;
                j.prefs.theme.package_id = "";
                j.prefs.theme.style_id = "";
                j.prefs.wallpaper.mode = .solid;
                j.prefs.matugen.enabled = false;
                prepareAppearance(j) catch |err| {
                    j.failure = err;
                };
            } else recover(j, j.warning.?) catch |err| {
                j.failure = err;
            };
        } else if (j.stage == .integrate) {
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            if (j.qt_review_only) {
                j.qt_review = qt_integration.review(scratch.allocator(), std.mem.span(glib.getUserConfigDir()), j.cancel) catch |err| {
                    j.qt_result.environment = .{ .state = .failed, .error_code = @errorName(err) };
                    task.returnBoolean(1);
                    return;
                };
                if (j.qt_review) |*review_| review_.text = a.dupe(u8, review_.text) catch {
                    j.qt_review = null;
                    j.qt_result.environment = .{ .state = .failed, .error_code = "OutOfMemory" };
                    task.returnBoolean(1);
                    return;
                };
            } else j.qt_result = qt_integration.reconcile(scratch.allocator(), std.mem.span(glib.getUserConfigDir()), j.prefs, j.palette, j.cancel, j.qt_reviewed) catch |err| .{
                .qt5 = .{ .state = .failed, .error_code = @errorName(err) },
                .qt6 = .{ .state = .failed, .error_code = @errorName(err) },
            };
        } else if (j.stage == .applications) {
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            if (!j.applications_unchanged and j.prefs.matugen.enabled and j.application_snapshot.profiles.len > 0 and j.renderer.version == null)
                _ = j.renderer.getVersion(j.arena.allocator(), j.cancel) catch {};
            const application_result = if (j.applications_unchanged) j.application_result else applications.reconcileGuarded(scratch.allocator(), std.mem.span(glib.getUserConfigDir()), j.prefs.matugen.enabled, j.application_snapshot, j.cancel, &j.renderer, .{ .gate = &j.service.publication, .generation = j.generation }) catch |err| blk: {
                var failed: @import("pearl-themes").matugen_profiles.Status = .{};
                for (&failed.targets) |*target| target.* = .{ .state = .failed, .error_code = @errorName(err) };
                break :blk failed;
            };
            // Rendering buffers belong to this worker iteration, not the
            // long-lived appearance arena (Qt retry can reuse this Job).
            const new_status = std.json.Stringify.valueAlloc(scratch.allocator(), application_result, .{}) catch null;
            const old_status = std.json.Stringify.valueAlloc(scratch.allocator(), j.application_result, .{}) catch null;
            if (new_status != null and (old_status == null or !std.mem.eql(u8, new_status.?, old_status.?))) {
                j.application_result = @import("libpearl").package_model.parse(@import("pearl-themes").matugen_profiles.Status, j.arena.allocator(), new_status.?, 65536) catch .{ .targets = @splat(.{ .state = .failed, .error_code = "ApplicationStatusUnavailable" }) };
            }
            if (new_status == null) j.application_result = .{ .targets = @splat(.{ .state = .failed, .error_code = "ApplicationStatusUnavailable" }) };
            if (j.application_error) |err| for (&j.application_result.targets) |*target| {
                target.* = .{ .state = .unavailable, .error_code = @errorName(err) };
            };
            if (j.cancel.isCancelled() == 0 and j.prefs.matugen.enabled and applicationSucceeded(j.application_result)) {
                const guard: @import("pearl-themes").publication.Guard = .{ .gate = &j.service.publication, .generation = j.generation };
                if (guard.begin(j.cancel)) |_| {
                    defer guard.end();
                    applications.saveRuntime(scratch.allocator(), j.service.dir, .{ .theme = j.prefs.theme, .matugen = j.prefs.matugen, .wallpaper_path = j.prefs.wallpaper.path }, j.application_snapshot) catch |err| {
                        j.application_result.targets[0].error_code = @errorName(err);
                        j.application_result.targets[0].state = .failed;
                    };
                } else |_| {}
            }
        } else persist(j) catch |err| {
            j.failure = err;
        };
        task.returnBoolean(1);
    }
    fn recover(j: *Job, failure: anyerror) !void {
        const alloc = j.arena.allocator();
        if (j.image) |image| {
            image.unref();
            j.image = null;
        }
        j.native_name = "";
        const good = io.read(alloc, j.service.good_path, model.max_bytes, j.cancel) catch null;
        j.prefs = if (good) |file| model.parseRecovering(alloc, if (file.missing) "{}" else file.bytes) catch .{} else .{};
        j.recovered = true;
        j.warning = failure;
        prepareAppearance(j) catch {
            if (j.image) |image| {
                image.unref();
                j.image = null;
            }
            j.native_name = "";
            // A last-good file may refer to a removed font/theme/image too.
            // Keep it on disk; show a static fallback with an explicit error.
            j.prefs.theme.mode = .static;
            j.prefs.theme.package_id = "";
            j.prefs.theme.style_id = "";
            j.prefs.wallpaper.mode = .solid;
            j.prefs.matugen.enabled = false;
            try prepareAppearance(j);
        };
    }
    fn prepare(j: *Job) !void {
        const alloc = j.arena.allocator();
        const self = j.service;
        j.disk = io.read(alloc, self.path, model.max_bytes, j.cancel) catch |err| blk: {
            if (j.requested != null) return err;
            j.warning = err;
            break :blk null;
        };
        if (j.requested == null and self.appearance != 0 and j.skip_unchanged) if (j.disk) |disk| if (std.mem.eql(u8, &disk.hash, &j.expected)) {
            j.unchanged = true;
            return;
        };
        if (j.requested != null) {
            if (j.disk == null or !std.mem.eql(u8, &j.disk.?.hash, &j.expected)) return error.Conflict;
            j.prefs = try model.parse(alloc, j.requested.?);
        } else {
            // Recovering parse: a valid-JSON document never resets the whole
            // installation, only unreadable fields fall back to defaults.
            j.prefs = (if (j.disk) |disk| model.parseRecovering(alloc, if (disk.missing) "{}" else disk.bytes) else error.InvalidFile) catch |err| blk: {
                j.warning = err;
                if (self.appearance != 0) return err;
                const good = try io.read(alloc, self.good_path, model.max_bytes, j.cancel);
                j.recovered = true;
                break :blk try model.parseRecovering(alloc, if (good.missing) "{}" else good.bytes);
            };
        }
        if (j.requested == null and !j.recovered and self.shell_appearance and self.appearance == 0) {
            if (j.disk) |disk| if (disk.missing) {
                const good = try io.read(alloc, self.good_path, model.max_bytes, j.cancel);
                if (good.missing) {
                    j.prefs = try model.firstInstall(alloc);
                    j.first_install = true;
                } else {
                    // A missing main file in an established installation is
                    // recovery, not a new installation or a reset to defaults.
                    j.prefs = try model.parseRecovering(alloc, good.bytes);
                    j.recovered = true;
                }
            };
        }
        j.disk_application_digest = j.prefs.matugen.snapshot_digest;
        j.watch_path = if (usesWallpaper(j.prefs, j.service.shell_appearance)) try alloc.dupe(u8, j.prefs.wallpaper.path) else "";
        try prepareAppearance(j);
    }
    fn usesWallpaper(p: model.Preferences, application_colors: bool) bool {
        return p.wallpaper.mode == .cover or p.wallpaper.mode == .contain or
            (p.theme.mode == .dynamic and p.theme.source == .wallpaper) or (application_colors and app_provider.wallpaperColors(.{ .theme = p.theme, .matugen = p.matugen }));
    }
    fn prepareAppearance(j: *Job) !void {
        const alloc = j.arena.allocator();
        const self = j.service;
        j.json = try std.json.Stringify.valueAlloc(alloc, j.prefs, .{ .whitespace = .indent_2 });
        var image_bytes: ?[]const u8 = null;
        const p = j.prefs;
        if (usesWallpaper(p, self.shell_appearance)) {
            const path = try alloc.dupeSentinel(u8, p.wallpaper.path, 0);
            const image = try io.read(alloc, path, null, j.cancel);
            if (image.missing or (!std.mem.startsWith(u8, image.bytes, "\x89PNG\r\n\x1a\n") and !std.mem.startsWith(u8, image.bytes, "\xff\xd8\xff"))) return error.InvalidImage;
            image_bytes = image.bytes;
            j.image_hash = image.hash;
            if (j.image_event and j.requested == null and self.live != null and !self.live.?.recovered and
                self.live.?.cancel.isCancelled() == 0 and self.live.?.image_hash != null and
                std.mem.eql(u8, &self.live.?.image_hash.?, &image.hash) and j.disk != null and
                std.mem.eql(u8, &j.disk.?.hash, &j.expected))
            {
                j.unchanged = true;
                return;
            }
            if (p.wallpaper.mode == .cover or p.wallpaper.mode == .contain) {
                const bytes = glib.Bytes.new(image.bytes.ptr, image.bytes.len);
                defer bytes.unref();
                const stream = gio.MemoryInputStream.newFromBytes(bytes);
                defer stream.unref();
                j.image = pixbuf.Pixbuf.newFromStream(stream.as(gio.InputStream), j.cancel, null) orelse return error.ImageDecodeFailed;
            }
        }
        j.palette = if (p.theme.variant == .dark) theme.dark else theme.light;
        if (p.theme.mode != .gtk and (p.theme.mode == .package or p.theme.package_id.len > 0 or p.theme.style_id.len > 0)) {
            const custom = @import("pearl-themes").resolve;
            const palette_file = @import("pearl-themes").palette_file;
            const local_id = palette_file.selected(p.theme);
            const local = palette_file.editable(local_id);
            const snapshot = try std.fmt.allocPrintSentinel(alloc, "{s}/theme-snapshots/{s}.json", .{ j.service.dir, p.theme.snapshot_digest }, 0);
            // A restart reuses the committed appearance, even after package updates.
            const saved = if (j.requested == null and p.theme.snapshot_digest.len == 64) io.read(alloc, snapshot, 16384, j.cancel) catch null else null;
            if (saved != null and !saved.?.missing) {
                if (!std.mem.eql(u8, &io.digest(saved.?.bytes), p.theme.snapshot_digest)) return error.ThemeSnapshotCorrupt;
                j.custom = try modelParseCustom(alloc, saved.?.bytes);
                j.custom.blobs = try @import("pearl-themes").asset_store.load(alloc, try std.fmt.allocPrintSentinel(alloc, "{s}/theme-assets", .{self.dir}, 0), j.custom.images);
            } else {
                if (j.requested == null and p.theme.snapshot_digest.len == 64 and !local) return error.ThemeSnapshotMissing;
                if (!local or j.requested != null) j.custom = try custom.resolve(alloc, p.theme, try @import("pearl-themes").catalog.scan(alloc), j.requested != null);
            }
            if (local) {
                if (j.requested == null) {
                    if (@import("pearl-themes").palette_runtime.load(alloc, self.dir, p.theme) catch null) |runtime| {
                        j.custom = try modelParseCustom(alloc, try std.json.Stringify.valueAlloc(alloc, runtime.custom, .{}));
                        j.custom.blobs = try @import("pearl-themes").asset_store.load(alloc, try std.fmt.allocPrintSentinel(alloc, "{s}/theme-assets", .{self.dir}, 0), j.custom.images);
                        var diagnostic: @import("libpearl").palette_model.Diagnostic = .{};
                        const document = try @import("libpearl").palette_resolver.compile(alloc, try std.json.Stringify.valueAlloc(alloc, runtime.source, .{}), &diagnostic);
                        j.local_palette = .{ .id = local_id, .name = runtime.source.name, .document = document };
                    }
                }
                var diagnostic: @import("libpearl").palette_model.Diagnostic = .{};
                const path = try palette_file.filename(alloc, local_id["local.palette.".len..]);
                const current = palette_file.load(alloc, path, j.cancel, &diagnostic) catch |err| blk: {
                    if (j.requested != null or j.custom.palette == null) return err;
                    j.warning = err;
                    break :blk null;
                };
                if (current) |file| {
                    j.local_palette = file;
                    j.custom.palette = if (p.theme.variant == .dark) file.document.dark else file.document.light;
                    j.custom.palette_css = try @import("libpearl").palette_resolver.shellCss(alloc, file.document, p.theme.variant == .light);
                    j.custom.digest = "";
                    j.custom.digest = try alloc.dupe(u8, &io.digest(try std.json.Stringify.valueAlloc(alloc, .{ .source = file.document.digest, .appearance = j.custom }, .{})));
                }
                if (j.palette_event and !j.image_event and j.requested == null and self.live != null and
                    j.disk != null and std.mem.eql(u8, &j.disk.?.hash, &j.expected) and std.mem.eql(u8, j.custom.digest, self.live.?.custom.digest))
                {
                    j.unchanged = true;
                    return;
                }
            }
            if (j.custom.palette) |value| j.palette = value;
        } else j.custom = .{};
        if (p.theme.mode == .dynamic) {
            const previous = self.live;
            const same_source = if (previous) |live| live.prefs.theme.mode == .dynamic and
                p.theme.variant == live.prefs.theme.variant and p.theme.source == live.prefs.theme.source and
                std.mem.eql(u8, p.theme.seed, live.prefs.theme.seed) and std.mem.eql(u8, p.wallpaper.path, live.prefs.wallpaper.path) else false;
            // Wallpaper content may have changed in place: only seed palettes can
            // bypass the generator/cache adapter based on preference equality alone.
            if (same_source and p.theme.source == .seed) {
                inline for (@typeInfo(theme.Palette).@"struct".field_names) |field|
                    @field(j.palette, field) = try alloc.dupe(u8, @field(previous.?.palette, field));
                j.cache_hit = true;
                if (previous.?.dynamic_json) |json| j.dynamic_json = try alloc.dupe(u8, json);
                if (previous.?.renderer.version) |version| j.renderer.version = try alloc.dupe(u8, version);
            } else {
                const generated = try generator.fullWithContext(alloc, p.theme, image_bytes, self.cache_dir, j.cancel, &j.cache_hit, &j.renderer);
                j.palette = generated.palette;
                j.dynamic_json = generated.json;
            }
        }
        if (p.theme.mode == .gtk and p.theme.gtk_name.len > 0) {
            j.native_name = try alloc.dupeSentinel(u8, p.theme.gtk_name, 0);
            try installedTheme(alloc, j.native_name);
        }
        const bytes = blk: {
            const layout = try resourceText(alloc, "/org/aqueous/Pearl/settings-layout.css");
            if (p.theme.mode == .gtk) {
                const resource = gio.resourcesLookupData("/org/aqueous/Pearl/gtk-theme.css", .{}, null) orelse return error.MissingResource;
                defer resource.unref();
                var n: usize = 0;
                const raw = resource.getData(&n).?;
                break :blk try std.mem.concatWithSentinel(alloc, u8, &.{ @as([*]const u8, @ptrCast(raw))[0..n], "\n", layout }, 0);
            }
            // Tier 1: installed component stylesheet overrides the bundle.
            const raw = @import("libpearl").styleCss();
            if (raw.len == 0) return error.MissingResource;
            // Sticky Notes shares the shell's scoped sheet: expanding notes.css
            // for `pearl-custom` lets notes windows follow the live palette.
            const template = try std.mem.concat(alloc, u8, &.{ raw, "\n", try resourceText(alloc, "/org/aqueous/Pearl/settings.css"), "\n", try resourceText(alloc, "/org/aqueous/Pearl/notes/notes.css") });
            break :blk try std.mem.concatWithSentinel(alloc, u8, &.{ try theme.scopedCss(alloc, template, "pearl-custom", j.palette), "\n", layout }, 0);
        };
        const font = if (p.font.len > 0) try std.fmt.allocPrint(alloc, ".pearl-root.pearl-shell {{ font-family: \"{s}\", sans-serif; font-size: {d}px; }}\n", .{ p.font, p.font_size }) else if (p.theme.mode != .gtk or p.font_size != 14) try std.fmt.allocPrint(alloc, ".pearl-root.pearl-shell {{ font-size: {d}px; }}\n", .{p.font_size}) else "";
        const wallpaper = if (p.wallpaper.mode == .gradient) "" else try std.fmt.allocPrint(alloc, ".pearl-root.pearl-shell.pearl-wallpaper {{ background: {s}; }}\n", .{p.wallpaper.color});
        const token_template = try @import("libpearl").style.tokenCss(alloc, j.custom.tokens, p.reduced_motion);
        const tokens = try theme.scopedCss(alloc, token_template, "pearl-custom", j.palette);
        // Authentication surfaces keep built-in layout and receive colors only.
        const custom_css = if (self.shell_appearance) j.custom.css else "";
        j.appearance_style_css = if (j.custom.palette_css.len > 0) try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ custom_css, j.custom.palette_css }) else custom_css;
        const extra = try theme.scopedCss(alloc, j.appearance_style_css, "pearl-custom", j.palette);
        j.css = try std.fmt.allocPrintSentinel(alloc, "{s}\n{s}\n{s}\n{s}{s}", .{ bytes, if (self.shell_appearance) tokens else "", extra, font, wallpaper }, 0);
        if (j.custom.digest.len > 0) {
            const snapshot_bytes = try std.json.Stringify.valueAlloc(alloc, j.custom, .{});
            j.prefs.theme.snapshot_digest = try alloc.dupe(u8, &io.digest(snapshot_bytes));
        } else j.prefs.theme.snapshot_digest = "";
        if (self.shell_appearance and p.matugen.enabled) {
            prepareApplications(j, image_bytes) catch |err| {
                j.application_error = err;
                j.application_snapshot.error_code = @errorName(err);
            };
        } else if (!p.matugen.enabled) j.prefs.matugen.snapshot_digest = "";
        j.json = try std.json.Stringify.valueAlloc(alloc, j.prefs, .{ .whitespace = .indent_2 });
        if (j.cancel.isCancelled() != 0) return error.Cancelled;
    }
    fn prepareApplications(j: *Job, image: ?[]const u8) !void {
        const alloc = j.arena.allocator();
        const p = j.prefs;
        const scratch = try std.fmt.allocPrintSentinel(alloc, "{s}/applications", .{j.service.cache_dir}, 0);
        var reused = false;
        if (p.matugen.snapshot_digest.len > 0) {
            j.application_snapshot = try applications.load(alloc, j.service.dir, p.matugen.snapshot_digest);
            const key = try app_provider.selectionKey(alloc, .{ .theme = p.theme, .matugen = p.matugen });
            reused = std.mem.eql(u8, j.application_snapshot.selection_key, key) or
                (j.application_snapshot.selection_key.len == 0 and (j.requested == null or
                    (j.service.live != null and std.mem.eql(u8, j.service.live.?.prefs.matugen.snapshot_digest, p.matugen.snapshot_digest) and
                        std.mem.eql(u8, try app_provider.selectionKey(alloc, .{ .theme = j.service.live.?.prefs.theme, .matugen = j.service.live.?.prefs.matugen }), key))));
            if (reused) j.application_snapshot.selection_key = key;
        }
        const previous = j.service.live;
        const same_preferences = j.requested == null and j.disk != null and std.mem.eql(u8, &j.disk.?.hash, &j.expected);
        if (reused and j.image_event and same_preferences and !app_provider.wallpaperColors(.{ .theme = p.theme, .matugen = p.matugen }) and previous != null and previous.?.application_digest.len > 0) {
            j.application_snapshot = try applications.load(alloc, j.service.dir, previous.?.application_digest);
        } else if (reused) {
            if (applications.loadRuntime(alloc, j.service.dir, .{ .theme = p.theme, .matugen = p.matugen, .wallpaper_path = p.wallpaper.path }) catch null) |runtime| j.application_snapshot = runtime;
            try app_provider.refreshColors(alloc, &j.application_snapshot, .{ .theme = p.theme, .matugen = p.matugen }, j.dynamic_json, image, j.cancel, scratch, &j.renderer);
        } else {
            j.application_snapshot = try app_provider.capture(alloc, .{ .theme = p.theme, .matugen = p.matugen }, j.dynamic_json, image, j.cancel, scratch, &j.renderer);
            j.prefs.matugen.snapshot_digest = try alloc.dupe(u8, &io.digest(try std.json.Stringify.valueAlloc(alloc, j.application_snapshot, .{})));
        }
        if (j.local_palette) |local| if (p.matugen.colors.source == .follow_pearl) {
            j.application_snapshot.render_json = local.document.render_json;
            try app_provider.refreshColors(alloc, &j.application_snapshot, .{ .theme = p.theme, .matugen = p.matugen }, j.dynamic_json, image, j.cancel, scratch, &j.renderer);
        };
        j.application_digest = try alloc.dupe(u8, &io.digest(try std.json.Stringify.valueAlloc(alloc, j.application_snapshot, .{})));
        if (previous) |old| if (old.prefs.matugen.enabled and std.mem.eql(u8, old.application_digest, j.application_digest) and
            old.cancel.isCancelled() == 0 and applicationSucceeded(old.application_result))
        {
            j.applications_unchanged = true;
            j.application_result = try @import("libpearl").package_model.parse(@import("pearl-themes").matugen_profiles.Status, alloc, try std.json.Stringify.valueAlloc(alloc, old.application_result, .{}), 65536);
        };
    }
    fn applicationSucceeded(result: @import("pearl-themes").matugen_profiles.Status) bool {
        for (result.targets) |target| switch (target.state) {
            .failed, .conflict, .unavailable, .unsupported => return false,
            else => {},
        };
        return true;
    }
    fn persist(j: *Job) !void {
        const self = j.service;
        // The new path was not watched during extraction. With its candidate
        // watch now attached, close that gap before committing the selection.
        if (j.verify_image) {
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const current = io.read(scratch.allocator(), try scratch.allocator().dupeSentinel(u8, j.watch_path, 0), null, j.cancel) catch null;
            j.image_changed = current == null or current.?.missing or !std.mem.eql(u8, &current.?.hash, &j.image_hash.?);
        }
        if (!j.recovered and self.shell_appearance and j.prefs.matugen.enabled and j.application_error == null) {
            _ = try @import("pearl-themes").application_profiles.save(j.arena.allocator(), self.dir, j.application_snapshot);
        }
        if (!j.recovered and j.custom.digest.len > 0) {
            const alloc = j.arena.allocator();
            const directory = try std.fmt.allocPrintSentinel(alloc, "{s}/theme-snapshots", .{self.dir}, 0);
            try io.mkdir(directory);
            try @import("pearl-themes").asset_store.save(alloc, try std.fmt.allocPrintSentinel(alloc, "{s}/theme-assets", .{self.dir}, 0), j.custom.blobs);
            try @import("pearl-themes").snapshots.write(alloc, directory, j.prefs.theme.snapshot_digest, try std.json.Stringify.valueAlloc(alloc, j.custom, .{}));
        }
        if (j.requested != null or (j.first_install and !j.recovered)) try io.replace(self.path, j.json, j.disk.?, j.cancel);
        if (j.requested == null and j.cancel.isCancelled() != 0) return error.Cancelled;
        if (j.local_palette) |local| {
            const guard: @import("pearl-themes").publication.Guard = .{ .gate = &self.publication, .generation = j.generation };
            try guard.begin(j.cancel);
            defer guard.end();
            try @import("pearl-themes").palette_runtime.save(j.arena.allocator(), self.dir, j.prefs.theme, local.document.source, j.custom);
        }
        if (!j.recovered) io.atomic(self.good_path, j.json, false) catch |err| {
            j.warning = err;
        };
        if (j.recovered) return;
        if (j.warning == null) {
            const alloc = j.arena.allocator();
            const directory = try std.fmt.allocPrintSentinel(alloc, "{s}/theme-snapshots", .{self.dir}, 0);
            @import("pearl-themes").snapshots.prune(alloc, directory, j.prefs.theme.snapshot_digest, if (self.live) |old| old.prefs.theme.snapshot_digest else "") catch {};
            @import("pearl-themes").asset_store.prune(alloc, try std.fmt.allocPrintSentinel(alloc, "{s}/theme-assets", .{self.dir}, 0), directory) catch {};
            if (self.shell_appearance) applications.prune(alloc, self.dir, &.{
                j.prefs.matugen.snapshot_digest,                                j.application_digest,                                j.disk_application_digest,
                if (self.live) |old| old.prefs.matugen.snapshot_digest else "", if (self.live) |old| old.application_digest else "",
            }) catch {};
        }
        // Export failure is independent: it must never undo a successful shell save.
        exports(j) catch |err| {
            j.export_error = err;
        };
    }
    fn completed(_: ?*object.Object, _: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const j: *Job = @ptrCast(@alignCast(data.?));
        const self = j.service;
        defer self.app.release();
        if (j.stage == .applications) {
            if (self.running and j.cancel.isCancelled() == 0 and j.generation == self.publication.generation) {
                self.application_status = j.application_result;
                self.application_status.desired_revision = self.revision;
                self.application_status.desired_generation = j.generation;
                self.application_status.watcher_error = self.watcher_error;
                self.application_status.applied_generation = j.previous_applied_generation;
                for (&self.application_status.targets, j.previous_target_generations) |*target, previous| {
                    if (target.applied_generation == 0) target.applied_generation = previous;
                }
                if (j.applications_unchanged) for (&self.application_status.targets) |*target| {
                    target.applied_generation = j.generation;
                };
                if (applicationSucceeded(self.application_status)) {
                    self.application_status.applied_revision = self.revision;
                    self.application_status.applied_generation = j.generation;
                }
                log.info("event=wallpaper-applications-applied generation={d} elapsed_us={d} success={}", .{ j.generation, glib.getMonotonicTime() - j.started_us, applicationSucceeded(self.application_status) });
                self.notify();
                if (!self.pending_reload or !self.force_reload) {
                    j.stage = .integrate;
                    j.timed_out = false;
                    if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
                    self.deadline = glib.timeoutAdd(15000, timedOut, self);
                    self.dispatch(j);
                    return;
                }
            }
            if (self.running and j.timed_out and !self.pending_reload) {
                self.application_status.desired_generation = j.generation;
                self.application_status.applied_generation = j.previous_applied_generation;
                for (j.application_snapshot.profiles) |profile| {
                    self.application_status.targets[@backingInt(profile.application)] = .{
                        .profile = profile.id,
                        .state = .failed,
                        .error_code = "ApplicationDeadlineExceeded",
                    };
                }
            }
            self.application_status.busy = false;
            self.finishIntegration(j);
            return;
        }
        if (j.stage == .integrate) {
            self.job = null;
            if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
            self.deadline = 0;
            if (!self.running) {
                j.destroy();
                self.freePaths();
                return;
            }
            if (j.cancel.isCancelled() != 0 and !j.timed_out) {
                self.qt_status.busy = false;
                self.resumeIntegration();
                self.notify();
                if (self.pending_reload and self.debounce == 0) self.debounce = glib.timeoutAdd(1, debounced, self);
                return;
            }
            if (j.qt_review_only) {
                self.qt_status.busy = false;
                self.qt_review_digest = null;
                if (j.qt_review) |review_| {
                    self.qt_review_digest = review_.digest;
                    self.qt_review_text.set(review_.text);
                    a.free(review_.text);
                    j.qt_review = null;
                } else self.qt_review_text.set(j.qt_result.environment.error_code orelse "Qt review failed");
                self.notify();
                if (self.pending_reload and self.debounce == 0) self.debounce = glib.timeoutAdd(180, debounced, self);
                return;
            }
            self.qt_review_digest = null;
            self.qt_review_text.set("");
            const previously_applied = self.qt_status.applied_revision;
            self.qt_status = j.qt_result;
            self.qt_status.applied_revision = previously_applied;
            self.qt_status.desired_revision = self.revision;
            const states = [_]qt.Target{ j.qt_result.qt5, j.qt_result.qt6, j.qt_result.engine, j.qt_result.darkly, j.qt_result.kde, j.qt_result.environment };
            var success = true;
            for (states) |target| if (target.state != .applied and target.state != .disabled) {
                success = false;
            };
            if (success) self.qt_status.applied_revision = self.revision;
            self.notify();
            if (self.pending_reload and self.debounce == 0) self.debounce = glib.timeoutAdd(180, debounced, self);
            return;
        }
        if (self.running and !j.obsolete and j.failure == null and !j.unchanged and j.stage != .persist) {
            validateProviders(j) catch |err| {
                j.failure = err;
            };
            if (j.failure != null and self.appearance == 0 and j.requested == null and j.cancel.isCancelled() == 0 and (!j.recovered or j.prefs.theme.mode == .gtk)) {
                // CSS is parsed on the GTK thread. Give this failure the same
                // last-good recovery path as worker-side validation failures.
                if (j.provider) |provider| {
                    provider.unref();
                    j.provider = null;
                }
                if (j.native_provider) |provider| {
                    provider.unref();
                    j.native_provider = null;
                }
                if (j.texture) |texture| {
                    texture.unref();
                    j.texture = null;
                }
                j.warning = j.failure;
                j.failure = null;
                j.stage = .recover;
                self.dispatch(j);
                return;
            }
            if (j.failure == null) {
                j.verify_image = j.image_hash != null and (self.wallpaper_watch.path == null or !std.mem.eql(u8, self.wallpaper_watch.path.?, j.watch_path));
                if (j.verify_image) self.candidate_watch.bind(j.watch_path) catch {};
                j.stage = .persist;
                self.dispatch(j);
                return;
            }
        }
        self.job = null;
        self.candidate_watch.stop();
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.deadline = 0;
        if (!self.running) {
            j.destroy();
            self.freePaths();
            return;
        }
        if (j.requested != null) {
            self.completed_job = self.jobs;
            self.completed_error = j.failure;
        }
        if (!j.obsolete and !j.unchanged) {
            if (j.disk) |disk| if (!std.mem.eql(u8, &self.observed, &disk.hash)) {
                self.observed = disk.hash;
                self.revision += 1;
            };
            self.err = j.failure orelse j.warning;
            if (j.failure == null) {
                if (j.image_changed) {
                    _ = self.publication.advance();
                    self.pending_image = true;
                    self.force_reload = true;
                    self.pending_reload = true;
                }
                if (j.draft_revision) |expected| {
                    // Completion can clear only the exact draft captured by Apply.
                    self.draft.discard(a, expected) catch {};
                }
                self.removeLive();
                self.application_status = .{ .desired_revision = self.revision, .desired_generation = j.generation, .busy = self.integration_allowed and !j.recovered, .watcher_error = self.watcher_error };
                self.live = j;
                self.configureBackground(j.prefs);
                // The lock reads this at startup so its first frame matches the
                // palette the shell is showing; best-effort by design.
                published.write(j.palette);
                self.wallpaper_watch.bind(j.watch_path) catch |err| {
                    self.watcher_error = @errorName(err);
                };
                if (self.wallpaper_watch.monitor != null or j.watch_path.len == 0) self.watcher_error = null;
                self.application_status.watcher_error = self.watcher_error;
                self.appearance += 1;
                if (j.requested != null or (j.first_install and !j.recovered)) {
                    self.observed = io.digest(j.json);
                    self.revision += 1;
                }
                if (j.scoped_patch and self.draft.text != null) {
                    // Concurrent edits are merged again; on conflict the original draft survives.
                    self.draft.merge(a, self.draft.revision, self.revision, j.json) catch {};
                }
                gtk.StyleContext.addProviderForDisplay(self.display, j.provider.?.as(gtk.StyleProvider), 601);
                if (j.native_provider) |p| gtk.StyleContext.addProviderForDisplay(self.display, p.as(gtk.StyleProvider), 599);
                self.export_error = j.export_error;
                if (!j.recovered and self.integration_allowed and self.pending_reload and self.force_reload) {
                    j.cancel.cancel();
                    self.application_status.busy = false;
                } else if (!j.recovered and self.integration_allowed) {
                    self.integration_retry = false;
                    j.stage = .applications;
                    self.job = j;
                    self.qt_status.busy = true;
                    self.qt_status.desired_revision = self.revision;
                    self.deadline = glib.timeoutAdd(15000, timedOut, self);
                    self.dispatch(j);
                }
                log.info("event=preferences-applied revision={d} mode={s} cache={}", .{ self.revision, @tagName(j.prefs.theme.mode), j.cache_hit });
            } else {
                if (j.image_event and !self.image_retry) {
                    self.image_retry = true;
                    self.pending_image = true;
                    self.force_reload = true;
                    self.pending_reload = true;
                }
                self.application_status.busy = false;
                if (j.requested != null) self.application_status.desired_generation = j.previous_desired_generation;
                log.info("event=preferences-error detail={s}", .{@errorName(j.failure.?)});
                j.destroy();
            }
        } else {
            const resume_integration = j.unchanged and !j.obsolete and !self.pending_reload and self.live != null and self.live.?.cancel.isCancelled() != 0 and
                self.integration_allowed and !self.live.?.recovered;
            if (j.unchanged and !j.obsolete) {
                if (j.image_event) self.err = null;
                if (j.palette_event) self.err = j.warning;
                self.application_status.desired_generation = j.previous_desired_generation;
            }
            self.application_status.busy = false;
            j.destroy();
            if (resume_integration) self.retryQt(self.revision, false, null) catch |err| {
                self.err = err;
            };
        }
        self.notify();
        if (self.pending_reload and self.debounce == 0) self.debounce = glib.timeoutAdd(180, debounced, self);
    }
    fn finishIntegration(self: *Service, j: *Job) void {
        self.job = null;
        if (self.deadline != 0) _ = glib.Source.remove(self.deadline);
        self.deadline = 0;
        self.qt_status.busy = false;
        if (!self.running) {
            j.destroy();
            self.freePaths();
            return;
        }
        self.notify();
        self.resumeIntegration();
        if (self.pending_reload and self.debounce == 0) self.debounce = glib.timeoutAdd(1, debounced, self);
    }
    fn removeProviders(self: *Service, j: *Job) void {
        if (j.provider) |p| gtk.StyleContext.removeProviderForDisplay(self.display, p.as(gtk.StyleProvider));
        if (j.native_provider) |p| gtk.StyleContext.removeProviderForDisplay(self.display, p.as(gtk.StyleProvider));
    }
    fn removeLive(self: *Service) void {
        if (self.live) |j| {
            self.removeProviders(j);
            j.destroy();
            self.live = null;
        }
    }
    pub fn status(self: *Service, alloc: std.mem.Allocator) ![]const u8 {
        const encoded = try std.json.Stringify.valueAlloc(alloc, self.prefs(), .{});
        return std.json.Stringify.valueAlloc(alloc, .{ .revision = self.revision, .appearance = self.appearance, .busy = self.job != null or self.pending_reload, .jobs = self.jobs, .err = if (self.err) |e| @errorName(e) else null, .qt = self.qt_status, .export_error = if (self.export_error) |e| @errorName(e) else null, .cache_hit = if (self.live) |j| j.cache_hit else false, .recovered = if (self.live) |j| j.recovered else false, .draft_dirty = self.draft.text != null, .draft_revision = if (self.draft.text != null) @as(?u64, self.draft.base_revision) else null, .draft_serial = self.draft.revision, .background = self.backgroundStatus(alloc) catch null, .path = self.path, .preferences_truncated = encoded.len > 5500, .preferences = if (encoded.len <= 5500) @as(?model.Preferences, self.prefs()) else null }, .{});
    }
    pub fn style(self: *Service, widget: *gtk.Widget, panel: *gtk.Widget) void {
        const p = self.prefs();
        for ([_][*:0]const u8{ "pearl-dark", "pearl-light", "pearl-custom", "pearl-gtk", "pearl-compact", "pearl-reduced-motion" }) |class| widget.removeCssClass(class);
        widget.addCssClass(if (self.live == null) "pearl-dark" else if (p.theme.mode == .gtk) "pearl-gtk" else "pearl-custom");
        if (p.density == .compact) widget.addCssClass("pearl-compact");
        if (p.reduced_motion) widget.addCssClass("pearl-reduced-motion");
        if (p.theme.mode == .gtk) panel.addCssClass("background") else panel.removeCssClass("background");
    }
    pub fn barBackgroundColor(self: *Service, panel: *gtk.Widget) gdk.RGBA {
        var color: gdk.RGBA = undefined;
        if (self.prefs().theme.mode == .gtk and panel.getStyleContext().lookupColor("theme_bg_color", &color) != 0) return color;
        const palette = if (self.live) |job| job.palette else theme.dark;
        var buffer: [8]u8 = undefined;
        const hex = std.mem.printSentinel(&buffer, "{s}", .{palette.container}, 0) catch unreachable;
        _ = color.parse(hex);
        return color;
    }
};
fn resourceText(alloc: std.mem.Allocator, path: [*:0]const u8) ![]const u8 {
    const resource = gio.resourcesLookupData(path, .{}, null) orelse return error.MissingResource;
    defer resource.unref();
    var n: usize = 0;
    const raw: [*]const u8 = @ptrCast(resource.getData(&n).?);
    return alloc.dupe(u8, raw[0..n]);
}
fn cssError(_: *gtk.CssProvider, _: *gtk.CssSection, err: *glib.Error, failed: *bool) callconv(.c) void {
    // Deprecated CSS warnings in otherwise usable third party themes aren't errors.
    if (err.f_domain == gtk.cssParserErrorQuark()) failed.* = true;
}
/// The painted wallpaper honours a saved crop. The palette keeps reading the
/// whole image, so editing a placement does not shift dynamic colors.
fn wallpaperTexture(wallpaper: model.Wallpaper, image: *pixbuf.Pixbuf) *gdk.Texture {
    if (crop.find(wallpaper.crops, wallpaper.path)) |saved| {
        if (crop.pixels(saved, image.getWidth(), image.getHeight())) |rect| {
            // A sub-pixbuf shares its parent's pixels and holds a reference to
            // it, and the texture keeps its own reference to the sub-pixbuf.
            const part = image.newSubpixbuf(rect.x, rect.y, rect.width, rect.height);
            defer part.unref();
            return gdk.Texture.newForPixbuf(part);
        }
    }
    return gdk.Texture.newForPixbuf(image);
}
fn validateProviders(j: *Job) !void {
    j.asset_provider.deinit();
    if (j.service.shell_appearance) j.asset_provider = try @import("pearl-themes").assets.Provider.init(j.custom.blobs);
    if (j.service.validate) |validate| try validate(j.service.context, j.prefs, j.requested != null);
    if (j.image) |image| j.texture = wallpaperTexture(j.prefs.wallpaper, image);
    var failed = false;
    j.provider = gtk.CssProvider.new();
    const id = gtk.CssProvider.signals.parsing_error.connect(j.provider.?, *bool, cssError, &failed, .{});
    j.provider.?.loadFromString(j.css);
    object.signalHandlerDisconnect(j.provider.?.as(object.Object), id);
    if (failed) return error.InvalidCss;
    if (j.native_name.len > 0) {
        j.native_provider = gtk.CssProvider.new();
        const signal = gtk.CssProvider.signals.parsing_error.connect(j.native_provider.?, *bool, cssError, &failed, .{});
        j.native_provider.?.loadNamed(j.native_name, if (j.prefs.theme.variant == .dark) "dark" else null);
        object.signalHandlerDisconnect(j.native_provider.?.as(object.Object), signal);
        if (failed) return error.InvalidGtkTheme;
    }
}
fn installedTheme(alloc: std.mem.Allocator, name: [:0]const u8) !void {
    if (std.mem.eql(u8, name, "Adwaita") or std.mem.eql(u8, name, "HighContrast")) return;
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.append(alloc, try std.fmt.allocPrint(alloc, "{s}/themes", .{std.mem.span(glib.getUserDataDir())}));
    try roots.append(alloc, try std.fmt.allocPrint(alloc, "{s}/.themes", .{std.mem.span(glib.getHomeDir())}));
    const dirs: [*:null]const ?[*:0]const u8 = @ptrCast(glib.getSystemDataDirs());
    var i: usize = 0;
    while (dirs[i]) |dir| : (i += 1) try roots.append(alloc, try std.fmt.allocPrint(alloc, "{s}/themes", .{std.mem.span(dir)}));
    for (roots.items) |root| {
        var minor: u32 = gtk.getMinorVersion();
        while (true) {
            const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}/gtk-4.{d}/gtk.css", .{ root, name, minor }, 0);
            if (glib.fileTest(path, .{ .is_regular = true }) != 0) return;
            if (minor == 0) break;
            minor -= 1;
        }
    }
    return error.GtkThemeNotInstalled;
}
fn exports(j: *Job) !void {
    if (j.prefs.exports.len == 0) return;
    if (j.prefs.theme.mode == .gtk) return error.GtkThemeHasNoMaterialPalette;
    const alloc = j.arena.allocator();
    const dir = try std.fmt.allocPrintSentinel(alloc, "{s}/exports", .{j.service.dir}, 0);
    try io.mkdir(dir);
    for (j.prefs.exports) |e| {
        if (j.cancel.isCancelled() != 0) return error.Cancelled;
        const path = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, e.name }, 0);
        const marker = try std.fmt.allocPrintSentinel(alloc, "{s}/.{s}.pearl-owner", .{ dir, e.name }, 0);
        const old = try io.read(alloc, path, 65536, j.cancel);
        const owner = try io.read(alloc, marker, 64, j.cancel);
        // A digest sidecar grants ownership of precisely the last exported bytes.
        if (!old.missing and (owner.missing or !std.mem.eql(u8, owner.bytes, &old.hash))) return error.ExportOwnershipConflict;
        var text = e.template;
        inline for (@typeInfo(theme.Palette).@"struct".field_names) |field| text = try std.mem.replaceOwned(u8, alloc, text, "{{" ++ field ++ "}}", @field(j.palette, field));
        if (std.mem.indexOf(u8, text, "{{") != null) return error.UnknownExportToken;
        if (std.mem.eql(u8, text, old.bytes) and !old.missing) continue;
        if (!old.missing) {
            const backup = try std.fmt.allocPrintSentinel(alloc, "{s}.bak", .{path}, 0);
            // Never replace an existing backup that might belong to the user.
            io.atomic(backup, old.bytes, true) catch |err| {
                if (err != error.Conflict) return err;
            };
        }
        try io.replace(path, text, old, j.cancel);
        try io.atomic(marker, &io.digest(text), false);
    }
}

fn modelParseCustom(alloc: std.mem.Allocator, bytes: []const u8) !@import("pearl-themes").resolve.Resolved {
    const result = try @import("libpearl").package_model.parse(@import("pearl-themes").resolve.Resolved, alloc, bytes, 16384);
    if (result.palette_api != 1 or (result.style_api != 1 and result.style_api != 2)) return error.UnsupportedThemeSnapshot;
    try @import("pearl-themes").assets.bounds(result.images);
    if (result.palette) |p| try theme.validate(p);
    try result.tokens.validate();
    if (result.css.len > 3072) return error.ThemeCssTooLarge;
    if (result.palette_css.len > 256) return error.ThemeCssTooLarge;
    return result;
}
