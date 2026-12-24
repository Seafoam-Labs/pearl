//! Local notes store: one JSON document, atomic replacement, `.bak` fallback,
//! corrupt-file quarantine, a cross-process `.lock`, content-addressed image
//! blobs and validated export/import.
//!
//! Everything here is GTK-free. Documents and decoded export payloads are
//! allocated from the caller's allocator (typically an arena owned by the
//! service, CLI command or test); there is no per-note free function.
const std = @import("std");
const model = @import("model.zig");
const rich = @import("rich.zig");

pub const document_name = "notes.json";
pub const backup_name = "notes.json.bak";
pub const temp_name = "notes.json.tmp";
pub const lock_name = ".lock";
pub const images_dir = "images";
pub const max_document_bytes: usize = 256 * 1024 * 1024;
pub const export_format = "pearlnotes";
pub const export_extension = ".pearlnotes.json";
pub const mode_dir = 0o700;
pub const mode_file = 0o600;

pub const SaveOptions = struct {
    /// Test hook: stop writing after this many bytes and fail, as a full disk
    /// or short write would. The current document must remain untouched.
    fail_after: ?usize = null,
};

pub const LoadResult = struct {
    doc: model.Document = .{},
    /// A backup was used or the store was reset after corruption. The board
    /// shows a non-blocking banner and the bar widget a status dot.
    recovered: bool = false,
    /// File name of the quarantined document, when one was moved aside.
    quarantined: ?[]const u8 = null,
};

pub const Lock = struct {
    file: std.Io.File,
    io: std.Io,

    pub fn release(self: *Lock) void {
        self.file.close(self.io);
        self.* = undefined;
    }
};

pub const Store = struct {
    io: std.Io,
    dir: std.Io.Dir,
    owns_dir: bool = false,
    path: ?[]const u8 = null,

    /// Open (creating if needed) the notes directory at `path` with private
    /// permissions and an `images/` subdirectory.
    pub fn open(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Store {
        const cwd = std.Io.Dir.cwd();
        const status = try cwd.createDirPathStatus(io, path, .fromMode(mode_dir));
        _ = status;
        var dir = try cwd.createDirPathOpen(io, path, .{ .permissions = .fromMode(mode_dir) });
        errdefer dir.close(io);
        _ = try dir.createDirPathStatus(io, images_dir, .fromMode(mode_dir));
        return .{ .io = io, .dir = dir, .owns_dir = true, .path = try alloc.dupe(u8, path) };
    }

    /// Wrap an already-open directory (tests use a temporary directory).
    pub fn fromDir(io: std.Io, dir: std.Io.Dir) Store {
        return .{ .io = io, .dir = dir, .owns_dir = false };
    }

    pub fn close(self: *Store) void {
        if (self.owns_dir) self.dir.close(self.io);
        self.* = undefined;
    }

    fn existsFile(self: *Store, name: []const u8) bool {
        self.dir.access(self.io, name, .{}) catch return false;
        return true;
    }

    fn readLimited(self: *Store, alloc: std.mem.Allocator, name: []const u8, limit: usize) ![]u8 {
        return self.dir.readFileAlloc(self.io, name, alloc, .limited(limit));
    }

    /// Acquire the single-writer lock. A second store in this or another
    /// process gets `error.NotesBusy` instead of waiting or corrupting data.
    pub fn lock(self: *Store) !Lock {
        const file = self.dir.createFile(self.io, lock_name, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = .fromMode(mode_file),
        }) catch |err| switch (err) {
            error.WouldBlock => return error.NotesBusy,
            else => return err,
        };
        return .{ .file = file, .io = self.io };
    }

    /// Load the current document. If the current file is missing or invalid,
    /// falls back to `.bak`; a corrupt current file is never deleted or
    /// overwritten, it is renamed to `notes.corrupt-<now>.json`.
    pub fn load(self: *Store, alloc: std.mem.Allocator, now_sec: i64) !LoadResult {
        const current = self.readLimited(alloc, document_name, max_document_bytes) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (current) |bytes| {
            if (parseDocument(alloc, bytes)) |doc| {
                return .{ .doc = doc };
            } else |_| {
                const quarantined = self.quarantine(alloc, document_name, now_sec) catch null;
                return self.recoverFromBackup(alloc, true, quarantined);
            }
        }
        // No current file. A crash between the two renames of save() leaves
        // only the backup; otherwise this is a fresh store.
        if (self.existsFile(backup_name)) {
            const backup = self.readLimited(alloc, backup_name, max_document_bytes) catch null;
            if (backup) |bytes| {
                if (parseDocument(alloc, bytes)) |doc| {
                    return .{ .doc = doc, .recovered = true };
                } else |_| {}
            }
            return .{ .doc = .{}, .recovered = true };
        }
        return .{ .doc = .{} };
    }

    fn recoverFromBackup(self: *Store, alloc: std.mem.Allocator, had_corrupt: bool, quarantined: ?[]const u8) !LoadResult {
        _ = had_corrupt;
        if (self.existsFile(backup_name)) {
            const backup = self.readLimited(alloc, backup_name, max_document_bytes) catch null;
            if (backup) |bytes| {
                if (parseDocument(alloc, bytes)) |doc| {
                    return .{ .doc = doc, .recovered = true, .quarantined = quarantined };
                } else |_| {}
            }
        }
        return .{ .doc = .{}, .recovered = true, .quarantined = quarantined };
    }

    fn quarantine(self: *Store, alloc: std.mem.Allocator, name: []const u8, now_sec: i64) ![]const u8 {
        var suffix: usize = 0;
        var target_buf: [128]u8 = undefined;
        while (suffix < 1000) : (suffix += 1) {
            const target = if (suffix == 0)
                std.fmt.bufPrint(&target_buf, "notes.corrupt-{d}.json", .{now_sec}) catch return error.NameTooLong
            else
                std.fmt.bufPrint(&target_buf, "notes.corrupt-{d}-{d}.json", .{ now_sec, suffix }) catch return error.NameTooLong;
            if (self.existsFile(target)) continue;
            try self.dir.rename(name, self.dir, target, self.io);
            return try alloc.dupe(u8, target);
        }
        return error.QuarantineFailed;
    }

    /// Atomically replace `notes.json` with `doc`, rotating the previous good
    /// file to `notes.json.bak`. The document is sanitized and validated before
    /// anything is written. A failed write leaves both files as they were.
    pub fn save(self: *Store, alloc: std.mem.Allocator, doc: model.Document, options: SaveOptions) !void {
        const clean = try canonicalDocument(alloc, doc);
        const bytes = try std.json.Stringify.valueAlloc(alloc, clean, .{});
        try self.saveRaw(alloc, bytes, options);
    }

    /// Replace `notes.json` with already-canonical JSON bytes (used by save()
    /// and by tests that need a byte-level failure).
    pub fn saveRaw(self: *Store, alloc: std.mem.Allocator, bytes: []const u8, options: SaveOptions) !void {
        if (bytes.len > max_document_bytes) return error.DocumentTooLarge;
        var tmp_created = false;
        errdefer if (tmp_created) self.dir.deleteFile(self.io, temp_name) catch {};
        self.dir.deleteFile(self.io, temp_name) catch {};
        var file = try self.dir.createFile(self.io, temp_name, .{ .permissions = .fromMode(mode_file) });
        tmp_created = true;
        var closed = false;
        defer if (!closed) file.close(self.io);
        if (options.fail_after) |limit| {
            if (limit < bytes.len) {
                try file.writeStreamingAll(self.io, bytes[0..limit]);
                file.close(self.io);
                closed = true;
                return error.InjectedWriteFailure;
            }
        }
        file.writeStreamingAll(self.io, bytes) catch |err| {
            file.close(self.io);
            closed = true;
            return err;
        };
        file.sync(self.io) catch |err| {
            file.close(self.io);
            closed = true;
            return err;
        };
        file.close(self.io);
        closed = true;

        const had_current = self.existsFile(document_name);
        var rotated = false;
        if (had_current) {
            self.dir.deleteFile(self.io, backup_name) catch {};
            self.dir.rename(document_name, self.dir, backup_name, self.io) catch |err| return err;
            rotated = true;
        }
        self.dir.rename(temp_name, self.dir, document_name, self.io) catch |err| {
            if (rotated) self.dir.rename(backup_name, self.dir, document_name, self.io) catch {};
            self.dir.deleteFile(self.io, temp_name) catch {};
            tmp_created = false;
            return err;
        };
        tmp_created = false;
        _ = alloc;
    }

    /// Write an image blob (already decoded and re-encoded without metadata by
    /// the caller) under its SHA-256 name. Returns the hex digest.
    pub fn putImage(self: *Store, alloc: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        if (bytes.len == 0) return error.EmptyImage;
        if (bytes.len > model.max_image_bytes) return error.ImageTooLarge;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const rel = try std.fmt.allocPrint(alloc, images_dir ++ "/{s}", .{hex});
        if (self.existsFile(rel)) return try alloc.dupe(u8, &hex);
        const total = try self.totalImageBytes();
        if (total > model.max_store_image_bytes or @as(u64, bytes.len) > model.max_store_image_bytes - total) return error.ImageQuotaExceeded;
        const tmp = try std.fmt.allocPrint(alloc, images_dir ++ "/.tmp-{s}", .{hex});
        defer self.dir.deleteFile(self.io, tmp) catch {};
        {
            var file = try self.dir.createFile(self.io, tmp, .{ .permissions = .fromMode(mode_file) });
            defer file.close(self.io);
            try file.writeStreamingAll(self.io, bytes);
            try file.sync(self.io);
        }
        try self.dir.rename(tmp, self.dir, rel, self.io);
        return try alloc.dupe(u8, &hex);
    }

    pub fn readImage(self: *Store, alloc: std.mem.Allocator, id: []const u8) ![]u8 {
        if (!model.validImageId(id)) return error.InvalidImageId;
        const rel = try std.fmt.allocPrint(alloc, images_dir ++ "/{s}", .{id});
        return self.dir.readFileAlloc(self.io, rel, alloc, .limited(model.max_image_bytes));
    }

    pub fn hasImage(self: *Store, id: []const u8) bool {
        if (!model.validImageId(id)) return false;
        var buf: [96]u8 = undefined;
        const rel = std.fmt.bufPrint(&buf, images_dir ++ "/{s}", .{id}) catch return false;
        return self.existsFile(rel);
    }

    pub fn totalImageBytes(self: *Store) !u64 {
        var dir = self.dir.openDir(self.io, images_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer dir.close(self.io);
        var iterator = dir.iterate();
        var total: u64 = 0;
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .file or !model.validImageId(entry.name)) continue;
            const stat = dir.statFile(self.io, entry.name, .{}) catch continue;
            total = std.math.add(u64, total, stat.size) catch return error.ImageQuotaExceeded;
        }
        return total;
    }

    /// Delete image blobs not referenced by the current document or the backup
    /// document (the `.bak` file is parsed when `keep_backup` is true).
    pub fn gcImages(self: *Store, alloc: std.mem.Allocator, doc: model.Document, keep_backup: bool) !usize {
        var keep = std.StringHashMap(void).init(alloc);
        for (doc.notes) |note| for (note.images) |image| try keep.put(image.id, {});
        if (keep_backup) {
            if (self.readLimited(alloc, backup_name, max_document_bytes)) |bytes| {
                if (parseDocument(alloc, bytes)) |backup| {
                    for (backup.notes) |note| for (note.images) |image| try keep.put(image.id, {});
                } else |_| {}
            } else |_| {}
        }
        var dir = self.dir.openDir(self.io, images_dir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer dir.close(self.io);
        var iterator = dir.iterate();
        var removed: usize = 0;
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .file or !model.validImageId(entry.name)) continue;
            if (keep.contains(entry.name)) continue;
            dir.deleteFile(self.io, entry.name) catch continue;
            removed += 1;
        }
        return removed;
    }

    /// Export the current document and all referenced blobs as one file.
    pub fn exportJson(self: *Store, alloc: std.mem.Allocator, doc: model.Document, now_sec: i64) ![]const u8 {
        // All scratch data (canonical copy, decoded blobs, base64) is freed
        // when this function returns; only the JSON string is caller-owned.
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const work = arena.allocator();
        const clean = try canonicalDocument(work, doc);
        var ids: std.ArrayList([]const u8) = .empty;
        for (clean.notes) |note| for (note.images) |image| {
            var seen = false;
            for (ids.items) |old| if (std.mem.eql(u8, old, image.id)) {
                seen = true;
                break;
            };
            if (!seen) try ids.append(work, image.id);
        };
        const ExportImage = struct { id: []const u8, data: []const u8 };
        var blobs: std.ArrayList(ExportImage) = .empty;
        for (ids.items) |id| {
            const bytes = self.readImage(work, id) catch |err| switch (err) {
                error.FileNotFound => return error.MissingImageBlob,
                else => return err,
            };
            const encoded = try work.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
            _ = std.base64.standard.Encoder.encode(encoded, bytes);
            try blobs.append(work, .{ .id = id, .data = encoded });
        }
        const Payload = struct {
            format: []const u8 = export_format,
            schema: u32 = model.schema_version,
            exported_at: i64,
            notes: []const model.Note,
            images: []const ExportImage,
        };
        return std.json.Stringify.valueAlloc(alloc, Payload{
            .exported_at = now_sec,
            .notes = clean.notes,
            .images = blobs.items,
        }, .{});
    }

    pub const ImportResult = struct {
        doc: model.Document,
        written_images: usize = 0,
    };

    /// Validate and merge an export into `base`. Nothing is written unless the
    /// whole import validates. Referenced images are verified by digest.
    pub fn importJson(self: *Store, alloc: std.mem.Allocator, base: model.Document, bytes: []const u8, now_sec: i64) !ImportResult {
        const parsed = try parseExport(alloc, bytes);
        const merged = try mergeDocuments(alloc, base, parsed.doc);
        // Write blobs only after all validation; orphaned blobs after a later
        // failure are harmless and are removed by gcImages.
        var written: usize = 0;
        for (parsed.blobs) |blob| {
            if (self.hasImage(blob.id)) continue;
            _ = try self.putImage(alloc, blob.bytes);
            written += 1;
        }
        try self.save(alloc, merged, .{});
        _ = now_sec;
        return .{ .doc = merged, .written_images = written };
    }
};

pub const ExportBlob = struct { id: []const u8, bytes: []const u8 };
pub const ExportPayload = struct { doc: model.Document, blobs: []const ExportBlob };

/// Parse and fully validate an export file without touching the store.
pub fn parseExport(alloc: std.mem.Allocator, bytes: []const u8) !ExportPayload {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return error.CorruptExport;
    if (root != .object) return error.CorruptExport;
    if (root.object.get("format")) |format| {
        if (format != .string or !std.mem.eql(u8, format.string, export_format)) return error.InvalidExportFormat;
    }
    const doc_value: std.json.Value = .{ .object = root.object };
    const doc = parseDocumentValue(alloc, doc_value) catch |err| return err;
    var blobs: std.ArrayList(ExportBlob) = .empty;
    var blob_ids = std.StringHashMap(void).init(alloc);
    if (root.object.get("images")) |images_value| {
        if (images_value != .array) return error.CorruptExport;
        if (images_value.array.items.len > model.max_notes * model.max_images_per_note) return error.TooManyImages;
        for (images_value.array.items) |entry| {
            if (entry != .object) return error.CorruptExport;
            const id_value = entry.object.get("id") orelse return error.CorruptExport;
            const data_value = entry.object.get("data") orelse return error.CorruptExport;
            if (id_value != .string or data_value != .string) return error.CorruptExport;
            const id = id_value.string;
            if (!model.validImageId(id)) return error.InvalidImageId;
            if (blob_ids.contains(id)) return error.DuplicateImageId;
            const data = data_value.string;
            if (data.len > std.base64.standard.Encoder.calcSize(model.max_image_bytes)) return error.ImageTooLarge;
            const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data) catch return error.InvalidImageData;
            if (decoded_len > model.max_image_bytes) return error.ImageTooLarge;
            const decoded = try alloc.alloc(u8, decoded_len);
            std.base64.standard.Decoder.decode(decoded, data) catch return error.InvalidImageData;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(decoded, &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.mem.eql(u8, &hex, id)) return error.ImageDigestMismatch;
            try blobs.append(alloc, .{ .id = id, .bytes = decoded });
            try blob_ids.put(id, {});
        }
    }
    for (doc.notes) |note| for (note.images) |image| {
        if (!blob_ids.contains(image.id)) return error.MissingImageBlob;
    };
    return .{ .doc = doc, .blobs = blobs.items };
}

fn mergeDocuments(alloc: std.mem.Allocator, base: model.Document, incoming: model.Document) !model.Document {
    if (base.notes.len + incoming.notes.len > model.max_notes) return error.TooManyNotes;
    var list: std.ArrayList(model.Note) = .empty;
    try list.appendSlice(alloc, base.notes);
    for (incoming.notes) |note| {
        if (model.find(.{ .notes = list.items }, note.id) != null) return error.DuplicateNoteId;
        try list.append(alloc, note);
    }
    return .{ .schema = model.schema_version, .notes = try list.toOwnedSlice(alloc) };
}

/// Canonicalize a document (sanitize bodies, validate ids, limits and image
/// references). Used on load and before every save.
pub fn canonicalDocument(alloc: std.mem.Allocator, doc: model.Document) !model.Document {
    if (doc.notes.len > model.max_notes) return error.TooManyNotes;
    var notes: std.ArrayList(model.Note) = .empty;
    for (doc.notes) |note| {
        try notes.append(alloc, try canonicalNote(alloc, note));
    }
    // Duplicate ids are never accepted.
    for (notes.items, 0..) |note, i| for (notes.items[0..i]) |earlier| {
        if (std.mem.eql(u8, note.id, earlier.id)) return error.DuplicateNoteId;
    };
    return .{ .schema = model.schema_version, .notes = try notes.toOwnedSlice(alloc) };
}

fn canonicalNote(alloc: std.mem.Allocator, note: model.Note) !model.Note {
    if (!model.validId(note.id)) return error.InvalidNoteId;
    if (note.body.len > model.max_body_bytes * 4) return error.BodyTooLong;
    if (note.images.len > model.max_images_per_note) return error.TooManyImages;
    var images: std.ArrayList(model.ImageRef) = .empty;
    for (note.images) |image| {
        if (!model.validImageId(image.id)) return error.InvalidImageId;
        if (image.w > model.max_image_dimension or image.h > model.max_image_dimension) return error.ImageTooLarge;
        var duplicate = false;
        for (images.items) |old| if (std.mem.eql(u8, old.id, image.id)) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        try images.append(alloc, .{ .id = try alloc.dupe(u8, image.id), .name = try sanitizeFileName(alloc, image.name), .w = image.w, .h = image.h });
        if (images.items.len > model.max_images_per_note) return error.TooManyImages;
    }
    const sanitized = try rich.sanitizeBody(alloc, note.body);
    const body = try rich.filterImages(alloc, sanitized, images.items);
    var out = note;
    out.id = try alloc.dupe(u8, note.id);
    out.body = body;
    out.images = images.items;
    out.created_at = @max(0, note.created_at);
    out.updated_at = @max(0, note.updated_at);
    out.geometry.w = std.math.clamp(note.geometry.w, model.min_note_width, model.max_note_width);
    out.geometry.h = std.math.clamp(note.geometry.h, model.min_note_height, model.max_note_height);
    out.geometry.x = std.math.clamp(note.geometry.x, -100_000, 100_000);
    out.geometry.y = std.math.clamp(note.geometry.y, -100_000, 100_000);
    if (!model.validOutput(note.geometry.output)) return error.InvalidOutput;
    out.geometry.output = try alloc.dupe(u8, note.geometry.output);
    return out;
}

fn sanitizeFileName(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var name = raw;
    if (std.mem.lastIndexOfAny(u8, name, "/\\")) |idx| name = name[idx + 1 ..];
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (name) |c| {
        if (count >= model.max_image_name) break;
        if (c < 0x20 or c == 0x7f) continue;
        try out.append(alloc, c);
        count += 1;
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    return alloc.dupe(u8, trimmed);
}

/// Parse a stored document from JSON. Throws on any structural or semantic
/// invalidity so the caller can quarantine instead of silently shedding data.
pub fn parseDocument(alloc: std.mem.Allocator, bytes: []const u8) !model.Document {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return error.CorruptStore;
    if (root != .object) return error.CorruptStore;
    return parseDocumentValue(alloc, root);
}

fn parseDocumentValue(alloc: std.mem.Allocator, root: std.json.Value) !model.Document {
    if (root != .object) return error.CorruptStore;
    const schema_value = root.object.get("schema") orelse return error.CorruptStore;
    if (schema_value != .integer) return error.CorruptStore;
    if (schema_value.integer != @as(i64, model.schema_version)) return error.UnsupportedSchema;
    const notes_value = root.object.get("notes") orelse return error.CorruptStore;
    if (notes_value != .array) return error.CorruptStore;
    if (notes_value.array.items.len > model.max_notes) return error.TooManyNotes;
    var notes: std.ArrayList(model.Note) = .empty;
    for (notes_value.array.items) |entry| {
        const note = parseNote(alloc, entry) catch |err| return err;
        // Duplicate ids make the document ambiguous: reject it.
        for (notes.items) |old| if (std.mem.eql(u8, old.id, note.id)) return error.CorruptStore;
        try notes.append(alloc, note);
    }
    return .{ .schema = model.schema_version, .notes = try notes.toOwnedSlice(alloc) };
}

fn intField(obj: std.json.ObjectMap, key: []const u8, default: i64) i64 {
    const value = obj.get(key) orelse return default;
    return switch (value) {
        .integer => |n| n,
        else => default,
    };
}

fn parseNote(alloc: std.mem.Allocator, value: std.json.Value) !model.Note {
    if (value != .object) return error.CorruptStore;
    const obj = value.object;
    const id_value = obj.get("id") orelse return error.CorruptStore;
    if (id_value != .string or !model.validId(id_value.string)) return error.CorruptStore;
    var note: model.Note = .{ .id = id_value.string };
    if (obj.get("color")) |color_value| {
        if (color_value == .string) note.color = model.Color.parse(color_value.string);
    }
    if (obj.get("pinned")) |pinned_value| {
        if (pinned_value == .bool) note.pinned = pinned_value.bool;
    }
    note.created_at = @max(0, intField(obj, "created_at", 0));
    note.updated_at = @max(0, intField(obj, "updated_at", note.created_at));
    if (obj.get("geometry")) |geometry_value| {
        if (geometry_value == .object) {
            const g = geometry_value.object;
            if (g.get("output")) |output_value| {
                if (output_value == .string and model.validOutput(output_value.string)) note.geometry.output = output_value.string;
            }
            note.geometry.x = @intCast(std.math.clamp(intField(g, "x", note.geometry.x), -100_000, 100_000));
            note.geometry.y = @intCast(std.math.clamp(intField(g, "y", note.geometry.y), -100_000, 100_000));
            note.geometry.w = @intCast(std.math.clamp(intField(g, "w", note.geometry.w), model.min_note_width, model.max_note_width));
            note.geometry.h = @intCast(std.math.clamp(intField(g, "h", note.geometry.h), model.min_note_height, model.max_note_height));
        }
    }
    if (obj.get("reminder")) |reminder_value| {
        if (reminder_value == .object) {
            const r = reminder_value.object;
            const due_value = r.get("due_at") orelse .null;
            if (due_value == .integer) {
                var state: model.ReminderState = .scheduled;
                if (r.get("state")) |state_value| {
                    if (state_value == .string) state = std.meta.stringToEnum(model.ReminderState, state_value.string) orelse .scheduled;
                }
                note.reminder = .{ .due_at = due_value.integer, .state = state };
            }
        }
    }
    if (obj.get("body")) |body_value| {
        if (body_value != .string) return error.CorruptStore;
        if (body_value.string.len > model.max_body_bytes * 4) return error.BodyTooLong;
        note.body = body_value.string;
    }
    var images: std.ArrayList(model.ImageRef) = .empty;
    if (obj.get("images")) |images_value| {
        if (images_value == .array) {
            for (images_value.array.items) |image_value| {
                if (image_value != .object) continue;
                const img = image_value.object;
                const image_id = img.get("id") orelse continue;
                if (image_id != .string or !model.validImageId(image_id.string)) continue;
                var duplicate = false;
                for (images.items) |old| if (std.mem.eql(u8, old.id, image_id.string)) {
                    duplicate = true;
                    break;
                };
                if (duplicate) continue;
                var name: []const u8 = "";
                if (img.get("name")) |name_value| if (name_value == .string) {
                    name = try sanitizeFileName(alloc, name_value.string);
                };
                const w = std.math.clamp(intField(img, "w", 0), 0, model.max_image_dimension);
                const h = std.math.clamp(intField(img, "h", 0), 0, model.max_image_dimension);
                try images.append(alloc, .{ .id = image_id.string, .name = name, .w = @intCast(w), .h = @intCast(h) });
                if (images.items.len > model.max_images_per_note) return error.TooManyImages;
            }
        }
    }
    const sanitized = try rich.sanitizeBody(alloc, note.body);
    const body = try rich.filterImages(alloc, sanitized, images.items);
    note.images = images.items;
    note.body = body;
    return note;
}

/// Default store path: `$XDG_DATA_HOME/pearl/notes`, falling back to
/// `$HOME/.local/share/pearl/notes`.
pub fn defaultPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/') return std.fmt.allocPrint(alloc, "{s}/pearl/notes", .{xdg});
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0 and home[0] == '/') return std.fmt.allocPrint(alloc, "{s}/.local/share/pearl/notes", .{home});
    }
    return error.DataDirectoryUnavailable;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testNote(alloc: std.mem.Allocator, id: []const u8, body: []const u8) !model.Note {
    return .{
        .id = id,
        .body = try rich.plainDocument(alloc, body),
        .created_at = 100,
        .updated_at = 200,
    };
}

fn testStore(tmp: *std.testing.TmpDir) !Store {
    try tmp.dir.createDirPath(std.testing.io, images_dir);
    return Store.fromDir(std.testing.io, tmp.dir);
}

test "store saves atomically, rotates backup and reloads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const first = model.Document{ .notes = &.{try testNote(alloc, "note1", "Hello world\nline two")} };
    try store.save(alloc, first, .{});
    try std.testing.expect(tmp.dir.access(std.testing.io, "notes.json", .{}) != error.FileNotFound);
    const second = model.Document{ .notes = &.{ try testNote(alloc, "note1", "Changed"), try testNote(alloc, "note2", "Second") } };
    try store.save(alloc, second, .{});
    try tmp.dir.access(std.testing.io, backup_name, .{});
    const loaded = try store.load(alloc, 1000);
    try std.testing.expect(!loaded.recovered);
    try std.testing.expectEqual(@as(usize, 2), loaded.doc.notes.len);
    try std.testing.expectEqualStrings("Changed", try rich.plainPreview(alloc, loaded.doc.notes[0].body, 100));
    // The backup holds the previous good document.
    const backup_bytes = try tmp.dir.readFileAlloc(std.testing.io, backup_name, alloc, .limited(1 << 20));
    const backup = try parseDocument(alloc, backup_bytes);
    try std.testing.expectEqual(@as(usize, 1), backup.notes.len);
    try std.testing.expectEqualStrings("Hello world line two", try rich.plainPreview(alloc, backup.notes[0].body, 100));
}

test "store keeps the previous file intact after an injected write failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const first = model.Document{ .notes = &.{try testNote(alloc, "note1", "Good")} };
    try store.save(alloc, first, .{});
    const before = try tmp.dir.readFileAlloc(std.testing.io, document_name, alloc, .limited(1 << 20));
    const second = model.Document{ .notes = &.{try testNote(alloc, "note1", "Do not persist")} };
    try std.testing.expectError(error.InjectedWriteFailure, store.save(alloc, second, .{ .fail_after = 10 }));
    const after = try tmp.dir.readFileAlloc(std.testing.io, document_name, alloc, .limited(1 << 20));
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expect(tmp.dir.access(std.testing.io, temp_name, .{}) == error.FileNotFound);
    const loaded = try store.load(alloc, 1000);
    try std.testing.expectEqualStrings("Good", try rich.plainPreview(alloc, loaded.doc.notes[0].body, 100));
}

test "corrupt current file is quarantined and backup is used" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    try store.save(alloc, .{ .notes = &.{try testNote(alloc, "good", "Backup content")} }, .{});
    try store.save(alloc, .{ .notes = &.{try testNote(alloc, "newer", "Current content")} }, .{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = document_name, .data = "{ this is not json" });
    const loaded = try store.load(alloc, 12345);
    try std.testing.expect(loaded.recovered);
    try std.testing.expectEqual(@as(usize, 1), loaded.doc.notes.len);
    try std.testing.expectEqualStrings("good", loaded.doc.notes[0].id);
    // The corrupt bytes are preserved under a timestamped name, never dropped.
    const kept = try tmp.dir.readFileAlloc(std.testing.io, "notes.corrupt-12345.json", alloc, .limited(1024));
    try std.testing.expectEqualStrings("{ this is not json", kept);
}

test "corrupt current and missing backup yield an empty recovered store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a2 = arena.allocator();
    var store = try testStore(&tmp);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = document_name, .data = "{\"schema\":1,\"notes\":\"nope\"}" });
    const loaded = try store.load(a2, 77);
    try std.testing.expect(loaded.recovered);
    try std.testing.expectEqual(@as(usize, 0), loaded.doc.notes.len);
    try tmp.dir.access(std.testing.io, "notes.corrupt-77.json", .{});
}

test "second writer cannot acquire the lock while the first holds it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    var store2 = Store.fromDir(std.testing.io, tmp.dir);
    {
        var held = try store.lock();
        defer held.release();
        try std.testing.expectError(error.NotesBusy, store2.lock());
    }
    // Releasing makes the lock available again.
    var again = try store2.lock();
    again.release();
}

test "loader normalizes unknown colours, unknown image references and unsafe HTML" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const raw =
        \\{"schema":1,"notes":[{"id":"n1","color":"chartreuse","pinned":true,
        \\"geometry":{"output":"DP-1","x":-50,"y":999999,"w":9999,"h":1},
        \\"body":"<p>Hi<script>alert(1)</script><img src=x onerror=alert(2)><b>there</b></p><figure data-image-id=\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"></figure>",
        \\"images":[{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"../../secret.png","w":10,"h":10}]}]}
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = document_name, .data = raw });
    const loaded = try store.load(alloc, 1);
    try std.testing.expect(!loaded.recovered);
    const note = loaded.doc.notes[0];
    try std.testing.expectEqual(model.Color.yellow, note.color);
    try std.testing.expect(note.pinned);
    try std.testing.expectEqual(@as(i32, model.max_note_width), note.geometry.w);
    try std.testing.expectEqual(@as(i32, model.min_note_height), note.geometry.h);
    try std.testing.expect(std.mem.indexOf(u8, note.body, "script") == null);
    try std.testing.expect(std.mem.indexOf(u8, note.body, "onerror") == null);
    try std.testing.expect(std.mem.indexOf(u8, note.body, "img") == null);
    try std.testing.expectEqualStrings("secret.png", note.images[0].name);
    // Unknown image reference in the fixture was stripped from body.
    const no_images = try rich.filterImages(alloc, note.body, &.{});
    try std.testing.expect(std.mem.indexOf(u8, no_images, "data-image-id") == null);
}

test "image blobs are content addressed, quota-checked and garbage collected" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const png = "\x89PNG\r\n\x1a\nfake image bytes";
    const id = try store.putImage(alloc, png);
    try std.testing.expect(model.validImageId(id));
    try std.testing.expect(store.hasImage(id));
    try std.testing.expectEqualStrings(png, try store.readImage(alloc, id));
    // Same bytes map to the same blob and do not duplicate storage.
    const again = try store.putImage(alloc, png);
    try std.testing.expectEqualStrings(id, again);
    try std.testing.expectEqual(@as(u64, png.len), try store.totalImageBytes());
    try std.testing.expectError(error.EmptyImage, store.putImage(alloc, ""));
    try std.testing.expectError(error.ImageTooLarge, store.putImage(alloc, &@as([model.max_image_bytes + 1]u8, @splat(1))));
    var note = try testNote(alloc, "with-image", "<p>pic</p>");
    note.images = &.{.{ .id = id, .name = "pic.png", .w = 10, .h = 10 }};
    const doc = model.Document{ .notes = &.{note} };
    try store.save(alloc, doc, .{});
    try store.save(alloc, doc, .{});
    try std.testing.expectEqual(@as(usize, 0), try store.gcImages(alloc, doc, true));
    try std.testing.expect(store.hasImage(id));
    // Once neither the document nor its backup references the blob, GC frees it.
    const empty_doc: model.Document = .{};
    try store.save(alloc, empty_doc, .{});
    try store.save(alloc, empty_doc, .{});
    try std.testing.expectEqual(@as(usize, 1), try store.gcImages(alloc, empty_doc, true));
    try std.testing.expect(!store.hasImage(id));
}

test "export and import round-trip notes, colours, geometry and images" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const png = "\x89PNG\r\n\x1a\nfake image bytes for export";
    const id = try store.putImage(alloc, png);
    var note: model.Note = .{
        .id = "exported1",
        .color = .blue,
        .pinned = true,
        .geometry = .{ .output = "HDMI-A-1", .x = 12, .y = 34, .w = 400, .h = 300 },
        .body = try rich.sanitizeBody(alloc, "<p><b>Bold</b> and <i>italic</i></p><ul><li>one</li></ul><!-- gone -->"),
        .created_at = 10,
        .updated_at = 20,
    };
    note.images = &.{.{ .id = id, .name = "shot.png", .w = 640, .h = 360 }};
    const doc = model.Document{ .notes = &.{note} };
    try store.save(alloc, doc, .{});
    const exported = try store.exportJson(alloc, doc, 500);
    // Import into a fresh store.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    var store2 = try testStore(&tmp2);
    const result = try store2.importJson(alloc, .{}, exported, 600);
    try std.testing.expectEqual(@as(usize, 1), result.written_images);
    try std.testing.expectEqual(@as(usize, 1), result.doc.notes.len);
    const got = result.doc.notes[0];
    try std.testing.expectEqual(model.Color.blue, got.color);
    try std.testing.expect(got.pinned);
    try std.testing.expectEqualStrings("HDMI-A-1", got.geometry.output);
    try std.testing.expectEqual(@as(i32, 400), got.geometry.w);
    try std.testing.expectEqualStrings(note.body, got.body);
    try std.testing.expectEqualStrings(png, try store2.readImage(alloc, id));
    // Export/import through disk reproduces the same bytes.
    const loaded = try store2.load(alloc, 700);
    try std.testing.expectEqualStrings(got.body, loaded.doc.notes[0].body);
}

test "invalid import writes nothing and leaves the store unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const base = model.Document{ .notes = &.{try testNote(alloc, "existing", "keep me")} };
    try store.save(alloc, base, .{});
    const before = try tmp.dir.readFileAlloc(std.testing.io, document_name, alloc, .limited(1 << 20));
    // Digest mismatch.
    const bad_digest =
        \\{"format":"pearlnotes","schema":1,"notes":[{"id":"imp","body":"<p>x</p>","images":[{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"a.png"}]}],"images":[{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","data":"aGVsbG8="}]}
    ;
    try std.testing.expectError(error.ImageDigestMismatch, store.importJson(alloc, base, bad_digest, 1));
    // Missing blob reference.
    const missing_blob =
        \\{"format":"pearlnotes","schema":1,"notes":[{"id":"imp","body":"<p>x</p>","images":[{"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","name":"a.png"}]}],"images":[]}
    ;
    try std.testing.expectError(error.MissingImageBlob, store.importJson(alloc, base, missing_blob, 1));
    // Duplicate id against existing notes.
    const dup =
        \\{"format":"pearlnotes","schema":1,"notes":[{"id":"existing","body":"<p>dup</p>"}],"images":[]}
    ;
    try std.testing.expectError(error.DuplicateNoteId, store.importJson(alloc, base, dup, 1));
    const after = try tmp.dir.readFileAlloc(std.testing.io, document_name, alloc, .limited(1 << 20));
    try std.testing.expectEqualStrings(before, after);
    // Saved document has sanitized bodies even if the caller handed in markup.
    const dirty = model.Document{ .notes = &.{.{ .id = "dirty", .body = "<p>ok</p><script>bad()</script>" }} };
    try store.save(alloc, dirty, .{});
    const loaded = try store.load(alloc, 5);
    try std.testing.expect(std.mem.indexOf(u8, loaded.doc.notes[0].body, "bad()") == null);
}

test "limits reject invalid documents before writing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = try testStore(&tmp);
    const long = try alloc.alloc(u8, model.max_body_bytes + 100);
    @memset(long, 'x');
    const doc = model.Document{ .notes = &.{.{ .id = "too-big", .body = long }} };
    try std.testing.expectError(error.BodyTooLong, store.save(alloc, doc, .{}));
    try std.testing.expect(tmp.dir.access(std.testing.io, document_name, .{}) == error.FileNotFound);
    try std.testing.expectError(error.InvalidNoteId, store.save(alloc, .{ .notes = &.{.{ .id = "../bad", .body = "" }} }, .{}));
    try std.testing.expectError(error.DuplicateNoteId, store.save(alloc, .{ .notes = &.{ .{ .id = "same", .body = "" }, .{ .id = "same", .body = "" } } }, .{}));
}
