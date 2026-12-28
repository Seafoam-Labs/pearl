//! Pure Speech Dispatcher default policy and lossless source editing.
//!
//! This module deliberately has no GTK/GIO, environment, filesystem, process,
//! or clock dependencies. A `Document` owns an exact copy of its input and
//! borrows no caller memory. `parse` validates only the seven supported
//! top-level directives; all other source bytes are retained verbatim.
//!
//! The grammar for a supported directive is intentionally small and strict:
//! `Name value`, with optional horizontal whitespace and a whitespace-separated
//! `#` comment. Names are matched ASCII case-insensitively like Speech
//! Dispatcher; new lines use the canonical spelling. String values may be
//! single unquoted tokens or single/double-quoted strings. Quoted strings
//! support escaped quotes and backslashes; other escapes are rejected.
//! Numeric values are decimal integers in the inclusive -100..100 range.
//! Client-specific `BeginClient`/`EndClient` blocks are not edited or validated
//! as global defaults. Includes are preserved but not expanded because this
//! module cannot perform filesystem I/O.

const std = @import("std");

pub const max_source_bytes = 1024 * 1024;
pub const max_string_bytes = 256;
pub const max_number_bytes = 8;
pub const max_path_bytes = 4096;
pub const min_number = -100;
pub const max_number = 100;
pub const max_option_count = 64;
pub const max_option_bytes = 64;

/// Standard Speech Dispatcher voice types. Other configured values are kept
/// visible by the UI instead of being silently discarded.
pub const voice_types = [_][]const u8{
    "MALE1",      "MALE2",        "MALE3",
    "FEMALE1",    "FEMALE2",      "FEMALE3",
    "CHILD_MALE", "CHILD_FEMALE",
};

/// Fallback choices shown before `spd-say -O`/`-L` query results arrive (or
/// when option queries are unavailable). Query results replace these lists.
pub const fallback_modules = [_][]const u8{
    "espeak-ng", "espeak", "festival", "flite",         "pico", "piper",
    "rhvoice",   "voxin",  "ibmtts",   "swift-generic", "ekho", "dummy",
    "generic",
};
pub const fallback_languages = [_][]const u8{
    "en", "en-US", "en-GB", "de", "es",    "fr",
    "it", "pt",    "pt-BR", "ru", "zh-CN", "zh-TW",
    "ja", "ko",    "ar",    "hi", "nl",    "pl",
    "sv", "tr",    "uk",    "cs", "da",    "fi",
    "el", "he",    "hu",    "id", "nb",    "ro",
    "sk", "th",    "vi",
};

/// Parse one option per line from a bounded `spd-say -O`/`-L` result. All
/// returned strings are owned by `allocator`; callers normally supply an
/// arena allocator. Empty, malformed, duplicate and unsafe tokens are ignored.
pub fn parseOptionLines(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var options: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (options.items) |item| allocator.free(item);
        options.deinit(allocator);
    }
    var offset: usize = 0;
    while (offset < text.len and options.items.len < max_option_count) {
        const line_end = std.mem.indexOfScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = std.mem.trim(u8, text[offset..line_end], " \t\r");
        offset = if (line_end < text.len) line_end + 1 else text.len;
        if (line.len == 0 or line.len > max_option_bytes or !std.unicode.utf8ValidateSlice(line)) continue;
        var valid = true;
        for (line) |ch| if (ch <= 0x20 or ch == 0x7f) {
            valid = false;
            break;
        };
        if (!valid) continue;
        var duplicate = false;
        for (options.items) |existing| if (std.mem.eql(u8, existing, line)) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        try options.append(allocator, try allocator.dupe(u8, line));
    }
    return options.toOwnedSlice(allocator);
}

pub const Directive = enum {
    DefaultModule,
    DefaultVoiceType,
    DefaultLanguage,
    DefaultRate,
    DefaultPitch,
    DefaultPitchRange,
    DefaultVolume,

    pub fn name(self: Directive) []const u8 {
        return @tagName(self);
    }

    pub fn index(self: Directive) usize {
        return @backingInt(self);
    }

    pub fn fromName(text: []const u8) ?Directive {
        if (std.ascii.eqlIgnoreCase(text, "DefaultModule")) return .DefaultModule;
        if (std.ascii.eqlIgnoreCase(text, "DefaultVoiceType")) return .DefaultVoiceType;
        if (std.ascii.eqlIgnoreCase(text, "DefaultLanguage")) return .DefaultLanguage;
        if (std.ascii.eqlIgnoreCase(text, "DefaultRate")) return .DefaultRate;
        if (std.ascii.eqlIgnoreCase(text, "DefaultPitch")) return .DefaultPitch;
        if (std.ascii.eqlIgnoreCase(text, "DefaultPitchRange")) return .DefaultPitchRange;
        if (std.ascii.eqlIgnoreCase(text, "DefaultVolume")) return .DefaultVolume;
        return null;
    }

    pub fn isNumeric(self: Directive) bool {
        return switch (self) {
            .DefaultRate, .DefaultPitch, .DefaultPitchRange, .DefaultVolume => true,
            else => false,
        };
    }
};

pub const directive_count = @typeInfo(Directive).@"enum".field_names.len;

pub const Value = union(enum) {
    string: []const u8,
    number: i16,

    pub fn eql(a: Value, b: Value) bool {
        return switch (a) {
            .string => |av| switch (b) {
                .string => |bv| std.mem.eql(u8, av, bv),
                else => false,
            },
            .number => |an| switch (b) {
                .number => |bn| an == bn,
                else => false,
            },
        };
    }
};

pub const Update = struct {
    directive: Directive,
    value: Value,
};

pub const Span = struct {
    start: usize,
    end: usize,
};

/// A validated directive and its exact location in the owned source.
pub const Entry = struct {
    directive: Directive,
    value: Value,
    raw_value: []const u8,
    value_span: Span,
    line_start: usize,
    line_end: usize,
};

/// An owned snapshot. Call `deinit` when finished. The source and all returned
/// string slices remain valid until then; the snapshot is not mutated by patch.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    source: []const u8,
    entries: [directive_count]?Entry,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
    }

    pub fn get(self: *const Document, directive: Directive) ?Value {
        const entry = self.entries[directive.index()] orelse return null;
        return entry.value;
    }

    /// Returns the exact source token, including quotes and escapes when present.
    pub fn rawValue(self: *const Document, directive: Directive) ?[]const u8 {
        const entry = self.entries[directive.index()] orelse return null;
        return entry.raw_value;
    }

    pub fn revision(self: *const Document) Revision {
        return revisionFor(self.source);
    }

    /// Applies updates to this snapshot without performing I/O. Existing values
    /// are replaced only at their value-token spans. Missing directives are
    /// appended in `Directive` declaration order. The returned bytes are owned
    /// by `alloc`.
    pub fn patch(self: *const Document, alloc: std.mem.Allocator, updates: []const Update) ![]u8 {
        var selected: [directive_count]?Update = @splat(null);
        for (updates) |update| {
            try validateValue(update.directive, update.value);
            const at = update.directive.index();
            if (selected[at] != null) return error.DuplicateUpdate;
            selected[at] = update;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        // Walk physical lines rather than directive order so replacements stay
        // in source order even when the caller supplies updates out of order.
        var offset: usize = 0;
        while (offset < self.source.len) {
            const line_end = if (std.mem.indexOfScalarPos(u8, self.source, offset, '\n')) |newline| newline + 1 else self.source.len;
            var matched: ?usize = null;
            for (self.entries, 0..) |maybe_entry, i| {
                if (maybe_entry) |entry| {
                    if (entry.line_start == offset) {
                        matched = i;
                        break;
                    }
                }
            }
            if (matched) |i| {
                const entry = self.entries[i].?;
                if (selected[i]) |update| {
                    if (!entry.value.eql(update.value)) {
                        try out.appendSlice(alloc, self.source[offset..entry.value_span.start]);
                        try appendRendered(alloc, &out, update.directive, update.value, entry.raw_value.len > 0 and entry.raw_value[0] == '"');
                        try out.appendSlice(alloc, self.source[entry.value_span.end..line_end]);
                        offset = line_end;
                        continue;
                    }
                }
            }
            try out.appendSlice(alloc, self.source[offset..line_end]);
            offset = line_end;
        }

        for (selected, 0..) |maybe_update, i| {
            if (maybe_update) |update| {
                if (self.entries[i] == null) {
                    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
                    try out.appendSlice(alloc, update.directive.name());
                    try out.append(alloc, ' ');
                    try appendRendered(alloc, &out, update.directive, update.value, false);
                    try out.append(alloc, '\n');
                }
            }
        }
        return out.toOwnedSlice(alloc);
    }

    /// Conflict-checked variant for a service that already has a snapshot.
    /// Exact source equality is stronger than comparing only a digest.
    pub fn patchCurrent(self: *const Document, alloc: std.mem.Allocator, current_source: []const u8, updates: []const Update) ![]u8 {
        if (!std.mem.eql(u8, self.source, current_source)) return error.Conflict;
        return self.patch(alloc, updates);
    }
};

/// Parse and own an exact source snapshot. No include or environment lookup is
/// performed. Supported values are validated; unrelated lines are not parsed.
pub fn parse(backing: std.mem.Allocator, bytes: []const u8) !Document {
    if (bytes.len > max_source_bytes) return error.SourceTooLarge;

    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const source = try alloc.dupe(u8, bytes);
    var entries: [directive_count]?Entry = @splat(null);

    var offset: usize = 0;
    var in_client_block = false;
    while (offset < source.len) {
        const line_end = if (std.mem.indexOfScalarPos(u8, source, offset, '\n')) |newline| newline + 1 else source.len;
        var content_end = line_end;
        if (content_end > offset and source[content_end - 1] == '\n') content_end -= 1;
        // Treat CRLF as a line ending for parsing, but retain both bytes in the
        // source and in all untouched source ranges.
        if (content_end > offset and source[content_end - 1] == '\r') content_end -= 1;

        if (lineName(source, offset, content_end)) |line| {
            if (in_client_block) {
                if (std.ascii.eqlIgnoreCase(line.text, "EndClient")) {
                    in_client_block = false;
                } else if (std.ascii.eqlIgnoreCase(line.text, "BeginClient")) {
                    return error.InvalidConfig;
                }
                offset = line_end;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(line.text, "BeginClient")) {
                in_client_block = true;
                offset = line_end;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(line.text, "EndClient")) return error.InvalidConfig;

            if (Directive.fromName(line.text)) |directive| {
                const at = directive.index();
                if (entries[at] != null) return error.AmbiguousDirective;
                if (line.end == content_end or !isHorizontal(source[line.end])) return error.InvalidDirectiveValue;
                const value_start = skipHorizontal(source, line.end, content_end);
                const parsed = try parseValue(alloc, directive, source, value_start, content_end);
                entries[at] = .{
                    .directive = directive,
                    .value = parsed.value,
                    .raw_value = parsed.raw,
                    .value_span = .{ .start = parsed.start, .end = parsed.end },
                    .line_start = offset,
                    .line_end = line_end,
                };
            }
        }
        offset = line_end;
    }
    if (in_client_block) return error.InvalidConfig;

    return .{
        .arena = arena,
        .source = source,
        .entries = entries,
    };
}

/// Validate an update value against its directive's type and bounds.
pub fn validateValue(directive: Directive, value: Value) !void {
    if (directive.isNumeric()) {
        const number = switch (value) {
            .number => |number| number,
            else => return error.InvalidValueType,
        };
        if (number < min_number or number > max_number) return error.NumericOutOfRange;
        return;
    }
    const text = switch (value) {
        .string => |text| text,
        else => return error.InvalidValueType,
    };
    try validateString(text);
}

/// String values are nonempty, bounded UTF-8 and contain no ASCII controls.
/// In particular NUL, CR, LF, and tab cannot inject another config line.
pub fn validateString(text: []const u8) !void {
    if (text.len == 0) return error.InvalidStringValue;
    if (text.len > max_string_bytes) return error.StringTooLong;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidStringValue;
    for (text) |ch| {
        if (ch < 32 or ch == 127) return error.InvalidStringValue;
    }
}

/// SHA-256 of the exact source bytes, plus their length. Length is included so
/// revisions have a cheap additional guard against accidental truncation.
pub const Revision = struct {
    digest: [32]u8,
    source_len: usize,

    pub fn eql(a: Revision, b: Revision) bool {
        return a.source_len == b.source_len and std.mem.eql(u8, &a.digest, &b.digest);
    }

    pub fn hex(self: Revision) [64]u8 {
        return std.fmt.bytesToHex(self.digest, .lower);
    }
};

pub fn revisionFor(bytes: []const u8) Revision {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return .{ .digest = digest, .source_len = bytes.len };
}

pub fn matchesRevision(bytes: []const u8, expected: Revision) bool {
    return revisionFor(bytes).eql(expected);
}

/// Parse the current source only after its exact-byte revision matches the
/// caller's snapshot. This is the convenience entry point for a later service;
/// it does not read or write the file itself.
pub fn patch(alloc: std.mem.Allocator, current_source: []const u8, expected: Revision, updates: []const Update) ![]u8 {
    if (!matchesRevision(current_source, expected)) return error.Conflict;
    var document = try parse(alloc, current_source);
    defer document.deinit();
    return document.patch(alloc, updates);
}

/// Location-aware variant for the later service. A system fallback snapshot is
/// read-only even when its bytes are supplied by the caller.
pub fn patchLocation(alloc: std.mem.Allocator, location: *const Location, current_source: []const u8, expected: Revision, updates: []const Update) ![]u8 {
    if (location.isReadOnly()) return error.ReadOnlySource;
    return patch(alloc, current_source, expected, updates);
}

pub const Environment = struct {
    /// Explicit values only: this module never reads the process environment.
    xdg_config_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

pub const LocationKind = enum {
    user,
    system_read_only,
};

/// A lexical config location. User paths are allocator-owned; the system
/// fallback is a static path and is always read-only by identity.
pub const Location = struct {
    path: []const u8,
    kind: LocationKind,
    owned: bool = false,

    pub fn deinit(self: *Location, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.path);
        self.path = "";
        self.owned = false;
    }

    pub fn isReadOnly(self: Location) bool {
        return self.kind == .system_read_only;
    }
};

pub const system_config_path = "/etc/speech-dispatcher/speechd.conf";

/// Return the read-only system fallback identity without touching the file.
pub fn systemConfigFallback() Location {
    return .{ .path = system_config_path, .kind = .system_read_only };
}

/// Resolve only the user path. Empty or relative XDG_CONFIG_HOME is ignored as
/// required by XDG; an absolute but malformed XDG path is rejected. HOME is
/// used when XDG_CONFIG_HOME is unset/empty/relative. No existence check is
/// made, so the later service must still perform symlink and permission checks.
pub fn resolveUserConfigPath(alloc: std.mem.Allocator, environment: Environment) !Location {
    const base = try selectBase(environment);
    const separator = if (base.path[base.path.len - 1] == '/') "" else "/";
    const middle = if (base.from_home) ".config/" else "";
    const path = try std.fmt.allocPrint(alloc, "{s}{s}{s}speech-dispatcher/speechd.conf", .{ base.path, separator, middle });
    errdefer alloc.free(path);
    if (!validPathSyntax(path)) return error.InvalidPath;
    return .{ .path = path, .kind = .user, .owned = true };
}

/// Lexical path validation only. It does not inspect symlinks or permissions.
pub fn validPathSyntax(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes or path[0] != '/') return false;
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |ch| {
        if (ch < 32 or ch == 127) return false;
    }
    var component_start: usize = 1;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or path[i] == '/') {
            const component = path[component_start..i];
            if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
            component_start = i + 1;
        }
    }
    return true;
}

const Base = struct {
    path: []const u8,
    from_home: bool,
};

fn selectBase(environment: Environment) !Base {
    if (environment.xdg_config_home) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/') {
            if (!validPathSyntax(xdg)) return error.InvalidPath;
            return .{ .path = xdg, .from_home = false };
        }
        // Ignore empty/relative XDG values, but never ignore malformed bytes.
        if (xdg.len > max_path_bytes or !std.unicode.utf8ValidateSlice(xdg)) return error.InvalidPath;
        for (xdg) |ch| if (ch < 32 or ch == 127) return error.InvalidPath;
    }
    const home = environment.home orelse return error.HomeNotSet;
    if (!validPathSyntax(home)) return error.InvalidPath;
    return .{ .path = home, .from_home = true };
}

const Name = struct {
    text: []const u8,
    end: usize,
};

fn isHorizontal(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn skipHorizontal(source: []const u8, start: usize, end: usize) usize {
    var i = start;
    while (i < end and isHorizontal(source[i])) : (i += 1) {}
    return i;
}

fn lineName(source: []const u8, start: usize, content_end: usize) ?Name {
    const name_start = skipHorizontal(source, start, content_end);
    if (name_start >= content_end or source[name_start] == '#' or source[name_start] == ';') return null;
    var end = name_start;
    while (end < content_end and !isHorizontal(source[end])) : (end += 1) {}
    return .{ .text = source[name_start..end], .end = end };
}

const ParsedValue = struct {
    value: Value,
    raw: []const u8,
    start: usize,
    end: usize,
};

fn validTrailing(source: []const u8, start: usize, content_end: usize) bool {
    const had_horizontal = start < content_end and isHorizontal(source[start]);
    const trailing = skipHorizontal(source, start, content_end);
    if (trailing == content_end) return true;
    return had_horizontal and source[trailing] == '#';
}

fn parseValue(alloc: std.mem.Allocator, directive: Directive, source: []const u8, start: usize, content_end: usize) !ParsedValue {
    if (start >= content_end) return error.InvalidDirectiveValue;

    if (directive.isNumeric()) {
        var end = start;
        while (end < content_end and !isHorizontal(source[end])) : (end += 1) {}
        if (!validTrailing(source, end, content_end)) return error.InvalidDirectiveValue;
        const raw = source[start..end];
        return .{
            .value = .{ .number = try parseNumber(raw) },
            .raw = raw,
            .start = start,
            .end = end,
        };
    }

    if (source[start] == '"' or source[start] == '\'') return parseQuotedString(alloc, source, start, content_end, source[start]);

    var end = start;
    while (end < content_end and !isHorizontal(source[end])) : (end += 1) {}
    if (!validTrailing(source, end, content_end)) return error.InvalidDirectiveValue;
    const raw = source[start..end];
    try validateString(raw);
    // These bytes have delimiter/comment meaning in the supported grammar.
    for (raw) |ch| {
        if (ch == '#' or ch == '"' or ch == '\'' or ch == '\\') return error.InvalidStringValue;
    }
    return .{
        .value = .{ .string = raw },
        .raw = raw,
        .start = start,
        .end = end,
    };
}

fn parseQuotedString(alloc: std.mem.Allocator, source: []const u8, start: usize, content_end: usize, quote: u8) !ParsedValue {
    const decoded = try alloc.alloc(u8, max_string_bytes);
    var len: usize = 0;
    var i = start + 1;
    while (i < content_end) {
        const ch = source[i];
        if (ch == quote) {
            const end = i + 1;
            if (!validTrailing(source, end, content_end)) return error.InvalidDirectiveValue;
            try validateString(decoded[0..len]);
            return .{
                .value = .{ .string = decoded[0..len] },
                .raw = source[start..end],
                .start = start,
                .end = end,
            };
        }
        if (ch == '\\') {
            i += 1;
            if (i >= content_end or (source[i] != '\\' and source[i] != quote and source[i] != '"' and source[i] != '\'')) return error.InvalidStringValue;
            if (len >= max_string_bytes) return error.StringTooLong;
            decoded[len] = source[i];
            len += 1;
            i += 1;
            continue;
        }
        if (ch < 32 or ch == 127) return error.InvalidStringValue;
        if (len >= max_string_bytes) return error.StringTooLong;
        decoded[len] = ch;
        len += 1;
        i += 1;
    }
    return error.InvalidStringValue;
}

fn parseNumber(text: []const u8) !i16 {
    if (text.len == 0 or text.len > max_number_bytes) return error.InvalidNumericValue;
    var at: usize = 0;
    var negative = false;
    if (text[0] == '+' or text[0] == '-') {
        negative = text[0] == '-';
        at = 1;
    }
    if (at == text.len) return error.InvalidNumericValue;

    var magnitude: i16 = 0;
    for (text[at..]) |ch| {
        if (!std.ascii.isDigit(ch)) return error.InvalidNumericValue;
        const digit: i16 = @intCast(ch - '0');
        // The previous iteration guarantees magnitude <= 100 here, so this
        // multiplication cannot overflow before the range check.
        magnitude = magnitude * 10 + digit;
        if (magnitude > max_number) return error.NumericOutOfRange;
    }
    const number = if (negative) -magnitude else magnitude;
    if (number < min_number or number > max_number) return error.NumericOutOfRange;
    return number;
}

fn canBeUnquoted(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |ch| {
        if (isHorizontal(ch) or ch == '#' or ch == '"' or ch == '\'' or ch == '\\' or ch < 32 or ch == 127) return false;
    }
    return true;
}

fn appendRendered(alloc: std.mem.Allocator, out: *std.ArrayList(u8), directive: Directive, value: Value, prefer_quoted: bool) !void {
    if (directive.isNumeric()) {
        const number = switch (value) {
            .number => |number| number,
            else => return error.InvalidValueType,
        };
        var buffer: [16]u8 = undefined;
        const rendered = try std.fmt.bufPrint(&buffer, "{d}", .{number});
        try out.appendSlice(alloc, rendered);
        return;
    }

    const text = switch (value) {
        .string => |text| text,
        else => return error.InvalidValueType,
    };
    if (!prefer_quoted and canBeUnquoted(text)) {
        try out.appendSlice(alloc, text);
        return;
    }
    try out.append(alloc, '"');
    for (text) |ch| {
        if (ch == '"' or ch == '\\') try out.append(alloc, '\\');
        try out.append(alloc, ch);
    }
    try out.append(alloc, '"');
}

test "parse retains exact source and validates all seven directives" {
    const alloc = std.testing.allocator;
    const source = "# heading\r\n" ++
        "DefaultModule \"espeak-ng\"\r\n" ++
        "DefaultVoiceType \"FEMALE1\"\r\n" ++
        "DefaultLanguage \"en-US\"\r\n" ++
        "DefaultRate -100\r\n" ++
        "DefaultPitch +100\r\n" ++
        "DefaultPitchRange 0\r\n" ++
        "DefaultVolume 100\r\n" ++
        "Unknown keep\r\n" ++
        "Include \"clients/*.conf\"\r\n";
    var document = try parse(alloc, source);
    defer document.deinit();

    try std.testing.expectEqualStrings(source, document.source);
    try std.testing.expectEqualStrings("espeak-ng", document.get(.DefaultModule).?.string);
    try std.testing.expectEqualStrings("FEMALE1", document.get(.DefaultVoiceType).?.string);
    try std.testing.expectEqualStrings("en-US", document.get(.DefaultLanguage).?.string);
    try std.testing.expectEqual(@as(i16, -100), document.get(.DefaultRate).?.number);
    try std.testing.expectEqual(@as(i16, 100), document.get(.DefaultPitch).?.number);
    try std.testing.expectEqual(@as(i16, 0), document.get(.DefaultPitchRange).?.number);
    try std.testing.expectEqual(@as(i16, 100), document.get(.DefaultVolume).?.number);
    try std.testing.expectEqualStrings("\"FEMALE1\"", document.rawValue(.DefaultVoiceType).?);
    try std.testing.expect(document.get(.DefaultModule) != null);
}

test "numeric directives accept boundaries and reject malformed or out-of-range values" {
    const alloc = std.testing.allocator;
    const numeric = [_]Directive{ .DefaultRate, .DefaultPitch, .DefaultPitchRange, .DefaultVolume };
    for (numeric) |directive| {
        const low = try std.fmt.allocPrint(alloc, "{s} -100\n", .{directive.name()});
        defer alloc.free(low);
        var low_document = try parse(alloc, low);
        defer low_document.deinit();
        try std.testing.expectEqual(@as(i16, -100), low_document.get(directive).?.number);

        const high = try std.fmt.allocPrint(alloc, "{s} +100", .{directive.name()});
        defer alloc.free(high);
        var high_document = try parse(alloc, high);
        defer high_document.deinit();
        try std.testing.expectEqual(@as(i16, 100), high_document.get(directive).?.number);
    }

    for ([_][]const u8{ "DefaultRate 101", "DefaultPitch -101", "DefaultPitchRange 1000", "DefaultVolume -1000" }) |source| {
        try std.testing.expectError(error.NumericOutOfRange, parse(alloc, source));
    }
    for ([_][]const u8{ "DefaultRate 1.5", "DefaultRate 0x10", "DefaultRate --1", "DefaultRate \"1\"", "DefaultRate +", "DefaultRate 000000000" }) |source| {
        try std.testing.expectError(error.InvalidNumericValue, parse(alloc, source));
    }
    try std.testing.expectError(error.InvalidDirectiveValue, parse(alloc, "DefaultRate"));
    try std.testing.expectError(error.InvalidDirectiveValue, parse(alloc, "DefaultRate 1 extra"));
}

test "strings are bounded UTF-8 and quoted escapes roundtrip" {
    const alloc = std.testing.allocator;
    const source = "DefaultModule \"héllo\"\nDefaultLanguage \"a\\\"b\\\\c # d\"\nDefaultVoiceType 'MALE1'\n";
    var document = try parse(alloc, source);
    defer document.deinit();
    try std.testing.expectEqualStrings("héllo", document.get(.DefaultModule).?.string);
    try std.testing.expectEqualStrings("a\"b\\c # d", document.get(.DefaultLanguage).?.string);
    try std.testing.expectEqualStrings("MALE1", document.get(.DefaultVoiceType).?.string);

    for ([_][]const u8{
        "DefaultModule \"\"",
        "DefaultModule bad\x00name",
        "DefaultModule \"bad\rname\"",
        "DefaultModule \"bad\tname\"",
        "DefaultModule \"bad\\nname\"",
        "DefaultModule \"bad\\qname\"",
        "DefaultModule \"unterminated",
        "DefaultModule 'unterminated",
        "DefaultModule foo'bar",
        "DefaultModule \xff",
    }) |bad| {
        try std.testing.expectError(error.InvalidStringValue, parse(alloc, bad));
    }

    const long = try alloc.alloc(u8, max_string_bytes + 1);
    defer alloc.free(long);
    @memset(long, 'a');
    const source_long = try std.fmt.allocPrint(alloc, "DefaultModule {s}", .{long});
    defer alloc.free(source_long);
    try std.testing.expectError(error.StringTooLong, parse(alloc, source_long));
    try std.testing.expectError(error.InvalidDirectiveValue, parse(alloc, "DefaultModule \"foo\"#comment"));
}

test "duplicates are rejected only for active top-level known directives" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.AmbiguousDirective, parse(alloc, "DefaultRate 1\nDefaultRate 1\n"));
    try std.testing.expectError(error.AmbiguousDirective, parse(alloc, "DefaultModule one\nDefaultModule two"));
    try std.testing.expectError(error.AmbiguousDirective, parse(alloc, "DefaultRate 1\ndefaultRate 2"));

    var mixed_case = try parse(alloc, "defaultrate 4\n");
    defer mixed_case.deinit();
    try std.testing.expectEqual(@as(i16, 4), mixed_case.get(.DefaultRate).?.number);
    const mixed_case_updated = try mixed_case.patch(alloc, &.{.{ .directive = .DefaultRate, .value = .{ .number = 5 } }});
    defer alloc.free(mixed_case_updated);
    try std.testing.expectEqualStrings("defaultrate 5\n", mixed_case_updated);

    const source = "# DefaultRate 99\n" ++
        "DefaultRateExtra 99\n" ++
        "Default_Rate 99\n" ++
        "beginclient \"emacs:*\"\n" ++
        "DefaultRate 1\n" ++
        "DefaultRate 2\n" ++
        "endclient\n" ++
        "DefaultRate 3\n";
    var document = try parse(alloc, source);
    defer document.deinit();
    try std.testing.expectEqual(@as(i16, 3), document.get(.DefaultRate).?.number);

    try std.testing.expectError(error.InvalidConfig, parse(alloc, "BeginClient \"x\"\nDefaultRate 1\n"));
    try std.testing.expectError(error.InvalidConfig, parse(alloc, "EndClient\n"));
    try std.testing.expectError(error.InvalidConfig, parse(alloc, "BeginClient \"x\"\nBeginClient \"y\"\nEndClient\n"));
}

test "patch preserves comments unknown includes ordering CRLF and unrelated bytes" {
    const alloc = std.testing.allocator;
    const source = "# keep\r\n" ++
        "DefaultVolume 100\r\n" ++
        "DefaultRate 10 # rate comment\r\n" ++
        "Unknown \xff\x00keep\r\n" ++
        "Include \"clients/*.conf\"\r\n" ++
        "DefaultModule espeak-ng";
    var document = try parse(alloc, source);
    defer document.deinit();
    const updates = [_]Update{
        .{ .directive = .DefaultRate, .value = .{ .number = 20 } },
        .{ .directive = .DefaultVolume, .value = .{ .number = -100 } },
        .{ .directive = .DefaultModule, .value = .{ .string = "piper" } },
        .{ .directive = .DefaultPitch, .value = .{ .number = -100 } },
    };
    const updated = try document.patch(alloc, &updates);
    defer alloc.free(updated);
    const expected = "# keep\r\n" ++
        "DefaultVolume -100\r\n" ++
        "DefaultRate 20 # rate comment\r\n" ++
        "Unknown \xff\x00keep\r\n" ++
        "Include \"clients/*.conf\"\r\n" ++
        "DefaultModule piper\n" ++
        "DefaultPitch -100\n";
    try std.testing.expectEqualSlices(u8, expected, updated);
    try std.testing.expectEqualStrings(source, document.source);
}

test "patch is a no-op for equal semantic values and appends missing keys deterministically" {
    const alloc = std.testing.allocator;
    const source = "# only\nDefaultRate +010 # unchanged spelling\n";
    var document = try parse(alloc, source);
    defer document.deinit();
    const same = try document.patch(alloc, &.{.{ .directive = .DefaultRate, .value = .{ .number = 10 } }});
    defer alloc.free(same);
    try std.testing.expectEqualStrings(source, same);

    const updated = try document.patch(alloc, &.{
        .{ .directive = .DefaultVolume, .value = .{ .number = 2 } },
        .{ .directive = .DefaultPitch, .value = .{ .number = 1 } },
    });
    defer alloc.free(updated);
    try std.testing.expectEqualStrings(source ++ "DefaultPitch 1\nDefaultVolume 2\n", updated);
}

test "patch quotes unsafe string delimiters and reparses the result" {
    const alloc = std.testing.allocator;
    const source = "DefaultModule \"old\"\nDefaultLanguage \"en-US\"\n";
    var document = try parse(alloc, source);
    defer document.deinit();
    const desired = "a\"b\\c # d";
    const updated = try document.patch(alloc, &.{.{ .directive = .DefaultModule, .value = .{ .string = desired } }});
    defer alloc.free(updated);
    try std.testing.expectEqualStrings("DefaultModule \"a\\\"b\\\\c # d\"\nDefaultLanguage \"en-US\"\n", updated);
    var reparsed = try parse(alloc, updated);
    defer reparsed.deinit();
    try std.testing.expectEqualStrings(desired, reparsed.get(.DefaultModule).?.string);
}

test "patch rejects duplicate updates wrong types and invalid values" {
    const alloc = std.testing.allocator;
    var document = try parse(alloc, "DefaultRate 1\n");
    defer document.deinit();
    try std.testing.expectError(error.DuplicateUpdate, document.patch(alloc, &.{
        .{ .directive = .DefaultRate, .value = .{ .number = 2 } },
        .{ .directive = .DefaultRate, .value = .{ .number = 3 } },
    }));
    try std.testing.expectError(error.InvalidValueType, document.patch(alloc, &.{.{ .directive = .DefaultRate, .value = .{ .string = "2" } }}));
    try std.testing.expectError(error.NumericOutOfRange, document.patch(alloc, &.{.{ .directive = .DefaultRate, .value = .{ .number = 101 } }}));
    try std.testing.expectError(error.InvalidStringValue, document.patch(alloc, &.{.{ .directive = .DefaultModule, .value = .{ .string = "bad\nvalue" } }}));
}

test "revision detects exact-source changes and patch rejects conflicts" {
    const alloc = std.testing.allocator;
    const original = "DefaultRate 1\n";
    const expected = revisionFor(original);
    try std.testing.expect(matchesRevision(original, expected));
    try std.testing.expect(!matchesRevision("DefaultRate 2\n", expected));
    try std.testing.expect(!expected.eql(revisionFor("DefaultRate 1\n\n")));
    const encoded = expected.hex();
    try std.testing.expectEqual(@as(usize, 64), encoded.len);

    const updated = try patch(alloc, original, expected, &.{.{ .directive = .DefaultRate, .value = .{ .number = 2 } }});
    defer alloc.free(updated);
    try std.testing.expectEqualStrings("DefaultRate 2\n", updated);
    try std.testing.expectError(error.Conflict, patch(alloc, "DefaultRate 3\n", expected, &.{.{ .directive = .DefaultRate, .value = .{ .number = 4 } }}));

    var document = try parse(alloc, original);
    defer document.deinit();
    const same = try document.patchCurrent(alloc, original, &.{.{ .directive = .DefaultRate, .value = .{ .number = 2 } }});
    defer alloc.free(same);
    try std.testing.expectError(error.Conflict, document.patchCurrent(alloc, "DefaultRate 3\n", &.{.{ .directive = .DefaultRate, .value = .{ .number = 4 } }}));
}

test "speech option lists parse bounded unique tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseOptionLines(arena.allocator(), " espeak-ng \r\n\npiper\nespeak-ng\nbad token\n\x7f\n");
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("espeak-ng", parsed[0]);
    try std.testing.expectEqualStrings("piper", parsed[1]);

    var many: std.ArrayList(u8) = .empty;
    var line_buffer: [32]u8 = undefined;
    for (0..max_option_count + 10) |i| {
        const line = try std.fmt.bufPrint(&line_buffer, "option-{d}\n", .{i});
        try many.appendSlice(arena.allocator(), line);
    }
    const truncated = try parseOptionLines(arena.allocator(), many.items);
    try std.testing.expectEqual(@as(usize, max_option_count), truncated.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(voice_types[0]));
}

test "revision hashes the complete source including comments" {
    const empty = revisionFor("");
    const encoded = empty.hex();
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &encoded);
    try std.testing.expect(!revisionFor("# one").eql(revisionFor("# two")));
}

test "user XDG and HOME paths resolve without environment or filesystem access" {
    const alloc = std.testing.allocator;
    var xdg = try resolveUserConfigPath(alloc, .{ .xdg_config_home = "/xdg", .home = "/home/ignored" });
    defer xdg.deinit(alloc);
    try std.testing.expectEqualStrings("/xdg/speech-dispatcher/speechd.conf", xdg.path);
    try std.testing.expect(!xdg.isReadOnly());

    var home = try resolveUserConfigPath(alloc, .{ .home = "/home/user" });
    defer home.deinit(alloc);
    try std.testing.expectEqualStrings("/home/user/.config/speech-dispatcher/speechd.conf", home.path);

    var empty_xdg = try resolveUserConfigPath(alloc, .{ .xdg_config_home = "", .home = "/home/user/" });
    defer empty_xdg.deinit(alloc);
    try std.testing.expectEqualStrings("/home/user/.config/speech-dispatcher/speechd.conf", empty_xdg.path);

    var relative_xdg = try resolveUserConfigPath(alloc, .{ .xdg_config_home = "relative", .home = "/home/user" });
    defer relative_xdg.deinit(alloc);
    try std.testing.expectEqualStrings("/home/user/.config/speech-dispatcher/speechd.conf", relative_xdg.path);

    try std.testing.expectError(error.HomeNotSet, resolveUserConfigPath(alloc, .{}));
    try std.testing.expectError(error.InvalidPath, resolveUserConfigPath(alloc, .{ .home = "relative" }));
    try std.testing.expectError(error.InvalidPath, resolveUserConfigPath(alloc, .{ .xdg_config_home = "/tmp/../bad", .home = "/home/user" }));
    try std.testing.expectError(error.InvalidPath, resolveUserConfigPath(alloc, .{ .xdg_config_home = "/tmp/\xff", .home = "/home/user" }));
}

test "system fallback has a stable read-only identity and paths are lexically bounded" {
    const alloc = std.testing.allocator;
    var system = systemConfigFallback();
    defer system.deinit(alloc);
    try std.testing.expectEqualStrings(system_config_path, system.path);
    try std.testing.expect(system.isReadOnly());
    try std.testing.expectEqual(LocationKind.system_read_only, system.kind);
    try std.testing.expectError(error.ReadOnlySource, patchLocation(alloc, &system, "", revisionFor(""), &.{}));

    try std.testing.expect(validPathSyntax("/tmp/speech-dispatcher/speechd.conf"));
    try std.testing.expect(!validPathSyntax("relative/speechd.conf"));
    try std.testing.expect(!validPathSyntax("/tmp/../speechd.conf"));
    try std.testing.expect(!validPathSyntax("/tmp/./speechd.conf"));
    try std.testing.expect(!validPathSyntax("/tmp/bad\x00path"));
    try std.testing.expect(!validPathSyntax("/tmp/bad\npath"));
}

test "source size is bounded before parsing" {
    const alloc = std.testing.allocator;
    const bytes = try alloc.alloc(u8, max_source_bytes + 1);
    defer alloc.free(bytes);
    @memset(bytes, '#');
    try std.testing.expectError(error.SourceTooLarge, parse(alloc, bytes));
}

test "empty snapshots and root path bases are deterministic" {
    const alloc = std.testing.allocator;
    var empty = try parse(alloc, "");
    defer empty.deinit();
    const unchanged = try empty.patch(alloc, &.{});
    defer alloc.free(unchanged);
    try std.testing.expectEqual(@as(usize, 0), unchanged.len);

    const inserted = try empty.patch(alloc, &.{.{ .directive = .DefaultRate, .value = .{ .number = 0 } }});
    defer alloc.free(inserted);
    try std.testing.expectEqualStrings("DefaultRate 0\n", inserted);
    var reparsed = try parse(alloc, inserted);
    defer reparsed.deinit();
    try std.testing.expectEqual(@as(i16, 0), reparsed.get(.DefaultRate).?.number);

    var root_xdg = try resolveUserConfigPath(alloc, .{ .xdg_config_home = "/" });
    defer root_xdg.deinit(alloc);
    try std.testing.expectEqualStrings("/speech-dispatcher/speechd.conf", root_xdg.path);
    var root_home = try resolveUserConfigPath(alloc, .{ .home = "/" });
    defer root_home.deinit(alloc);
    try std.testing.expectEqualStrings("/.config/speech-dispatcher/speechd.conf", root_home.path);
}
