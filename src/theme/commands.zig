//! Shared backend/author-tool operations. Call only from a worker.
const std = @import("std");
pub const request_limit = 192 * 1024;
const gio = @import("gio2");
const model = @import("libpearl").package_model;
const repository = @import("pearl-themes").repository;
const install = @import("pearl-themes").install;
const io = @import("pearl-themes").io;
const diagnostics = @import("libpearl").safe_text;
const log = std.log.scoped(.theme);
extern fn mkdtemp([*:0]u8) ?[*:0]u8;
pub const Request = struct {
    action: enum { catalog, profiles_catalog, application_review, application_install, application_retry, application_refresh, validate, verify_profiles, validate_index, pack, publish_build, preview, preview_render, source_add, source_remove, source_default, refresh, install, import_archive, remove, rollback, palette_init, palette_read, palette_validate, palette_preview, palette_write, palette_import, palette_export },
    id: []const u8 = "",
    name: []const u8 = "",
    url: []const u8 = "",
    path: []const u8 = "",
    output: []const u8 = "",
    repository: []const u8 = "",
    version: []const u8 = "",
    sha256: []const u8 = "",
    offset: u16 = 0,
    revision: []const u8 = "",
    theme: ?@import("../config/preferences.zig").Theme = null,
    wallpaper: @import("../config/preferences.zig").Wallpaper = .{},
    contents: []const u8 = "",
    expected: []const u8 = "",
    publication: ?@import("libpearl").palette_model.Publication = null,
    metadata_path: []const u8 = "",
};
pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    author: []const u8,
    version: []const u8,
    digest: []const u8,
    dark: bool,
    light: bool,
    style: bool,
    error_code: ?[]const u8 = null,
    editable: bool = false,
    path: []const u8 = "",
    fallback: []const u8 = "",
};
pub fn run(a: std.mem.Allocator, request: Request, cancel: *gio.Cancellable, report: ?*@import("libpearl").progress.Progress) ![]const u8 {
    return runWithAssets(a, request, cancel, report, null);
}
pub fn runWithAssets(a: std.mem.Allocator, request: Request, cancel: *gio.Cancellable, report: ?*@import("libpearl").progress.Progress, blobs: ?*[]const @import("pearl-themes").assets.Blob) ![]const u8 {
    return runWithAssetsGuarded(a, request, cancel, report, blobs, .{});
}
pub fn runWithAssetsGuarded(a: std.mem.Allocator, request: Request, cancel: *gio.Cancellable, report: ?*@import("libpearl").progress.Progress, blobs: ?*[]const @import("pearl-themes").assets.Blob, guard: @import("pearl-themes").publication.Guard) ![]const u8 {
    return runGuarded(a, request, cancel, report, blobs, guard) catch |err| {
        // Cancellation is a normal outcome of navigation and shutdown.
        if (err != error.Cancelled) log.err("event=theme-command-failed action={s} target={f} error={s}", .{ @tagName(request.action), diagnostics.safe(targetOf(request)), @errorName(err) });
        return err;
    };
}
/// Most specific identifier the request carries; remote URLs pass through
/// redaction at the log call site.
fn targetOf(request: Request) []const u8 {
    if (request.id.len > 0) return request.id;
    if (request.url.len > 0) return request.url;
    return request.path;
}
fn runGuarded(a: std.mem.Allocator, request: Request, cancel: *gio.Cancellable, report: ?*@import("libpearl").progress.Progress, blobs: ?*[]const @import("pearl-themes").assets.Blob, guard: @import("pearl-themes").publication.Guard) ![]const u8 {
    if (cancel.isCancelled() != 0) return error.Cancelled;
    switch (request.action) {
        .palette_init, .palette_read, .palette_validate, .palette_preview, .palette_write, .palette_import, .palette_export => return @import("palette_commands.zig").run(a, request, cancel),
        .application_review, .application_install, .application_retry, .application_refresh => {
            const glib = @import("glib2");
            const config = std.mem.span(glib.getUserConfigDir());
            const root = try std.fmt.allocPrint(a, "{s}/pearl", .{config});
            const snapshot = try @import("pearl-themes").application_profiles.load(a, root, request.sha256);
            if (request.action == .application_refresh) {
                if (!std.mem.eql(u8, request.id, "pywalfox")) return error.UnsupportedApplicationRefresh;
                var selected = false;
                for (snapshot.profiles) |profile| if (profile.application == .pywalfox and profile.error_code == null) {
                    selected = true;
                };
                if (!selected) return error.ProfileUnavailable;
                if (@import("glib2").findProgramInPath("pywalfox")) |path| @import("glib2").free(path) else return error.ApplicationHelperUnavailable;
                try guard.begin(cancel);
                defer guard.end();
                _ = try @import("pearl-themes").generator.run(a, &.{ "pywalfox", "update" }, cancel);
                return "{\"application_action\":true,\"refreshed\":\"pywalfox\"}";
            }
            if (request.action == .application_review) return std.json.Stringify.valueAlloc(a, .{ .application_review = try @import("pearl-themes").application_profiles.reviewStarship(a, config, snapshot, cancel) }, .{});
            if (request.action == .application_install) {
                try @import("pearl-themes").application_profiles.installStarshipGuarded(a, config, snapshot, request.id, cancel, guard);
                return "{\"application_action\":true}";
            }
            var context: @import("pearl-themes").generator.Context = .{};
            const application_status = try @import("pearl-themes").application_profiles.reconcileGuarded(a, config, true, snapshot, cancel, &context, guard);
            var successful = true;
            for (application_status.targets) |target| switch (target.state) {
                .failed, .conflict, .unavailable, .unsupported => successful = false,
                else => {},
            };
            if (successful) {
                const preferences = @import("../config/preferences.zig");
                const file = try io.read(a, try std.fmt.allocPrintSentinel(a, "{s}/preferences.json", .{root}, 0), preferences.max_bytes, cancel);
                if (!file.missing) {
                    const p = try preferences.parseRecovering(a, file.bytes);
                    if (p.matugen.enabled and std.mem.eql(u8, snapshot.selection_key, try @import("pearl-themes").theme_provider.selectionKey(a, .{ .theme = p.theme, .matugen = p.matugen }))) {
                        try guard.begin(cancel);
                        defer guard.end();
                        try @import("pearl-themes").application_profiles.saveRuntime(a, root, .{ .theme = p.theme, .matugen = p.matugen, .wallpaper_path = p.wallpaper.path }, snapshot);
                    }
                }
            }
            return std.json.Stringify.valueAlloc(a, .{ .application_status = application_status }, .{});
        },
        .profiles_catalog => {
            const choices = try @import("pearl-themes").theme_provider.catalog(a, try @import("pearl-themes").catalog.scan(a));
            if (request.revision.len > 0 and !std.mem.eql(u8, request.revision, &choices.revision)) return error.ProfileCatalogChanged;
            if (request.offset > choices.entries.len) return error.InvalidCatalogOffset;
            const end = @min(choices.entries.len, @as(usize, request.offset) + 16);
            const Brief = struct { descriptor: struct { id: []const u8, name: []const u8, application: @import("pearl-themes").matugen_profiles.Application }, origin: []const u8 };
            const brief = try a.alloc(Brief, end - request.offset);
            for (choices.entries[request.offset..end], brief) |entry, *out| out.* = .{ .descriptor = .{ .id = entry.descriptor.id, .name = entry.descriptor.name, .application = entry.descriptor.application }, .origin = entry.origin };
            return std.json.Stringify.valueAlloc(a, .{ .profile_catalog = true, .revision = choices.revision[0..], .entries = brief, .next_offset = if (end < choices.entries.len) @as(?usize, end) else null }, .{});
        },
        .publish_build => return @import("pearl-themes").publishing.build(a, try a.dupeSentinel(u8, request.path, 0), try a.dupeSentinel(u8, request.output, 0), cancel),
        .verify_profiles => return @import("pearl-themes").application_profiles.verifyPackage(a, try a.dupeSentinel(u8, request.path, 0), request.output, cancel),
        .validate => {
            const package = try @import("pearl-themes").package.load(a, try a.dupeSentinel(u8, request.path, 0));
            return std.json.Stringify.valueAlloc(a, package.manifest, .{});
        },
        .validate_index => {
            const file = try io.read(a, try a.dupeSentinel(u8, request.path, 0), 1048576, cancel);
            if (file.missing) return error.ThemeIndexMissing;
            try model.identifier(request.id);
            return std.json.Stringify.valueAlloc(a, try repository.parseIndex(a, file.bytes, .{ .id = request.id, .name = request.id, .url = request.url }), .{});
        },
        .pack => {
            if (request.output.len == 0) return error.ThemeArchiveOutputRequired;
            const package = try @import("pearl-themes").package.load(a, try a.dupeSentinel(u8, request.path, 0));
            const bytes = try @import("pearl-themes").archive_writer.pack(a, package.files);
            if (cancel.isCancelled() != 0) return error.Cancelled;
            try io.atomic(try a.dupeSentinel(u8, request.output, 0), bytes, true);
            return std.json.Stringify.valueAlloc(a, .{ .manifest = package.manifest, .sha256 = model.hash(bytes)[0..], .size = bytes.len }, .{});
        },
        .catalog => {
            const catalog = try @import("pearl-themes").catalog.scan(a);
            if (request.revision.len > 0 and !std.mem.eql(u8, request.revision, &catalog.revision)) return error.ThemeCatalogChanged;
            if (request.offset > catalog.entries.len) return error.InvalidCatalogOffset;
            var entries: std.ArrayList(Entry) = .empty;
            var ids: std.ArrayList([]const u8) = .empty;
            for (catalog.entries) |entry| try ids.append(a, entry.id());
            const end = @min(catalog.entries.len, @as(usize, request.offset) + 16);
            for (catalog.entries[request.offset..end]) |entry| {
                const p = entry.package;
                var failure: ?[]const u8 = null;
                _ = catalog.get(entry.id()) catch |err| blk: {
                    failure = @errorName(err);
                    break :blk entry;
                };
                try entries.append(a, .{ .id = entry.id(), .name = entry.name(), .author = if (p) |package| package.manifest.author else "Local palette", .version = if (p) |package| package.manifest.asset_version else "editable", .digest = try a.dupe(u8, &entry.digest()), .dark = if (p) |package| package.dark != null else true, .light = if (p) |package| package.light != null else true, .style = if (p) |package| package.manifest.style != null else false, .error_code = failure, .editable = entry.palette_file != null, .path = if (entry.palette_file != null) entry.path else "", .fallback = if (entry.palette_file) |file| if (file.document.source.dark == null) "light" else if (file.document.source.light == null) "dark" else "" else "" });
            }
            return std.json.Stringify.valueAlloc(a, .{ .entries = entries.items, .ids = ids.items, .next_offset = if (end < catalog.entries.len) @as(?usize, end) else null, .diagnostics = catalog.diagnostics[0..@min(8, catalog.diagnostics.len)], .diagnostic_count = catalog.diagnostics.len, .revision = catalog.revision[0..], .sources = (try repository.sources(a)).sources }, .{});
        },
        .preview, .preview_render => {
            const theme = request.theme orelse return error.ThemeSelectionRequired;
            const preferences: @import("../config/preferences.zig").Preferences = .{ .theme = theme, .wallpaper = request.wallpaper };
            try preferences.validate();
            var resolved = try @import("pearl-themes").resolve.resolve(a, theme, try @import("pearl-themes").catalog.scan(a), true);
            if (request.action == .preview_render and resolved.palette == null) {
                if (theme.mode == .gtk) return error.NativeGtkPreviewUnsupported;
                if (theme.mode == .dynamic) {
                    if (report) |p| p.set(.generating);
                    const glib = @import("glib2");
                    const root = try std.fmt.allocPrintSentinel(a, "{s}/pearl/theme-previews", .{std.mem.span(glib.getUserCacheDir())}, 0);
                    try io.mkdir(root);
                    const temporary = try std.fmt.allocPrintSentinel(a, "{s}/preview-XXXXXX", .{root}, 0);
                    if (mkdtemp(temporary) == null) return error.ThemeStagingFailed;
                    defer install.removeTree(a, temporary) catch {};
                    var image: ?[]const u8 = null;
                    if (theme.source == .wallpaper) {
                        const file = try io.read(a, try a.dupeSentinel(u8, request.wallpaper.path, 0), 64 * 1024 * 1024, cancel);
                        if (file.missing or (!std.mem.startsWith(u8, file.bytes, "\x89PNG\r\n\x1a\n") and !std.mem.startsWith(u8, file.bytes, "\xff\xd8\xff"))) return error.InvalidImage;
                        image = file.bytes;
                    }
                    var hit = false;
                    resolved.palette = try @import("pearl-themes").generator.palette(a, preferences.theme, image, temporary, cancel, &hit);
                } else resolved.palette = if (theme.variant == .dark) @import("libpearl").theme.dark else @import("libpearl").theme.light;
            }
            if (blobs) |sink| sink.* = resolved.blobs;
            return std.json.Stringify.valueAlloc(a, resolved, .{});
        },
        else => {},
    }
    var store = try install.Store.init(a);
    defer store.deinit();
    switch (request.action) {
        .source_default => {
            if (!repository.default_enabled) return error.DefaultRepositoryNotLaunched;
            const old = try repository.sources(a);
            for (old.sources) |source| if (std.mem.eql(u8, source.id, repository.default_source.id) or std.mem.eql(u8, source.url, repository.default_source.url)) return error.ThemeRepositoryAlreadyConfigured;
            const next = try a.alloc(repository.Source, old.sources.len + 1);
            @memcpy(next[0..old.sources.len], old.sources);
            next[old.sources.len] = repository.default_source;
            const result: repository.Sources = .{ .sources = next };
            try repository.saveSources(a, result);
            return std.json.Stringify.valueAlloc(a, result, .{});
        },
        .source_add, .source_remove => {
            try model.identifier(request.id);
            const old = try repository.sources(a);
            var next: std.ArrayList(repository.Source) = .empty;
            for (old.sources) |s| if (!std.mem.eql(u8, s.id, request.id)) {
                try next.append(a, s);
            };
            if (request.action == .source_add) {
                // Changing a source's URL is explicit and does not transfer receipts.
                try next.append(a, .{ .id = request.id, .name = request.name, .url = request.url });
            }
            const value: repository.Sources = .{ .sources = next.items };
            try repository.saveSources(a, value);
            return std.json.Stringify.valueAlloc(a, value, .{});
        },
        .refresh, .install => {
            const sources = try repository.sources(a);
            var selected: ?repository.Source = null;
            const key = if (request.action == .refresh) request.id else request.repository;
            for (sources.sources) |s| if (std.mem.eql(u8, s.id, key)) {
                selected = s;
            };
            const source = selected orelse return error.UnknownThemeRepository;
            const url = if (request.url.len == 0) source.url else request.url;
            if (request.action == .refresh) {
                if (report) |p| p.set(.fetching_index);
                return std.json.Stringify.valueAlloc(a, try repository.refresh(a, source, url, cancel, report), .{});
            }
            const cached = try io.read(a, try repository.cachePath(a, source, url), 1048576, cancel);
            if (cached.missing) return error.RefreshRepositoryFirst;
            const index = try repository.parseIndex(a, cached.bytes, source);
            var found: ?repository.Release = null;
            for (index.releases) |r| if (std.mem.eql(u8, r.id, request.id) and std.mem.eql(u8, r.version, request.version) and std.mem.eql(u8, r.sha256, request.sha256)) {
                found = r;
            };
            const release = found orelse return error.ThemeReleaseChanged;
            if (!release.requires.supported()) return error.UnsupportedThemeApi;
            if (report) |p| p.set(.downloading);
            const package = if (release.github != null)
                try @import("pearl-themes").github.load(a, release, cancel, report)
            else blk: {
                const bytes = try repository.download(a, release.url, model.max_bytes, cancel, report);
                if (bytes.len != release.size or !std.mem.eql(u8, &model.hash(bytes), release.sha256)) return error.ThemeDownloadDigestMismatch;
                if (report) |p| p.set(.validating);
                break :blk try store.unpack(bytes, cancel);
            };
            const m = package.manifest;
            inline for (.{ .{ "id", "id" }, .{ "name", "name" }, .{ "author", "author" }, .{ "license", "license" }, .{ "source", "source" }, .{ "version", "asset_version" } }) |pair| {
                if (!std.mem.eql(u8, @field(release, pair[0]), @field(m, pair[1]))) return error.ThemeReleaseManifestMismatch;
            }
            if (!std.meta.eql(m.requires, release.requires) or release.style != (m.style != null)) return error.ThemeReleaseManifestMismatch;
            var dark = false;
            var light = false;
            for (release.variants) |v| {
                if (std.mem.eql(u8, v, "dark")) dark = true else light = true;
            }
            if (dark != (package.dark != null) or light != (package.light != null)) return error.ThemeReleaseManifestMismatch;
            if (cancel.isCancelled() != 0) return error.Cancelled;
            if (report) |p| p.set(.installing);
            return std.json.Stringify.valueAlloc(a, try store.publish(package, try std.fmt.allocPrint(a, "{s}:{s}", .{ source.id, source.url })), .{});
        },
        .import_archive => {
            const file = try io.read(a, try a.dupeSentinel(u8, request.path, 0), model.max_bytes, cancel);
            if (file.missing) return error.ThemeArchiveMissing;
            const package = try store.unpack(file.bytes, cancel);
            if (cancel.isCancelled() != 0) return error.Cancelled;
            return std.json.Stringify.valueAlloc(a, try store.publish(package, "local"), .{});
        },
        .remove => {
            try model.identifier(request.id);
            try store.remove(request.id);
            return "{}";
        },
        .rollback => {
            try model.identifier(request.id);
            return std.json.Stringify.valueAlloc(a, try store.rollback(request.id), .{});
        },
        else => return error.UnsupportedThemeOperation,
    }
}
