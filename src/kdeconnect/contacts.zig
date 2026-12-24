//! Bounded KDE Connect contacts and vCard 2.1 packet models.
//!
//! Contacts own all of their strings and avatar bytes. The parser never keeps
//! slices into a packet, and the cache is memory-only; in particular, no SMS
//! bodies or other message data are retained here.

const std = @import("std");
const protocol = @import("protocol.zig");

pub const max_vcard_len = 256 * 1024;
pub const max_packet_len = 4 * 1024 * 1024;
pub const max_name_len = 256;
pub const max_uid_len = 256;
pub const max_phone_len = 128;
pub const max_phone_type_len = 32;
pub const max_media_type_len = 64;
pub const max_avatar_uri_len = 512;
pub const max_avatar_bytes = 1024;
pub const max_phones_per_contact = 16;
pub const max_contacts = 4096;
pub const max_response_contacts = 512;
pub const default_cache_capacity = 2048;
pub const max_cache_contacts = 4096;
pub const vcard_request_batch_size = 8;

pub const response_vcards_packet_type = "kdeconnect.contacts.response_vcards";
pub const response_uids_timestamps_packet_type = "kdeconnect.contacts.response_uids_timestamps";
pub const request_all_uids_timestamps_packet_type = "kdeconnect.contacts.request_all_uids_timestamps";
pub const request_vcards_by_uid_packet_type = "kdeconnect.contacts.request_vcards_by_uid";

/// A small owned string with a compile-time bound. The storage is zeroed so a
/// default value is always safe to copy or inspect.
pub fn BoundedString(comptime max_len: usize) type {
    return struct {
        storage: [max_len]u8 = @splat(0),
        len: usize = 0,

        const Self = @This();

        pub fn init(value: []const u8) error{StringTooLong}!Self {
            if (value.len > max_len) return error.StringTooLong;
            var result: Self = .{};
            @memcpy(result.storage[0..value.len], value);
            result.len = value.len;
            return result;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.storage[0..self.len];
        }

        pub fn eql(self: *const Self, value: []const u8) bool {
            return std.mem.eql(u8, self.slice(), value);
        }
    };
}

pub const Name = BoundedString(max_name_len);
pub const Uid = BoundedString(max_uid_len);
pub const NormalizedPhone = BoundedString(max_phone_len);

/// Normalize using the same general rules as GSConnect/KDE Connect: remove
/// spaces, parentheses, plus and minus signs, then remove leading zeroes. If
/// nothing remains, retain the raw value so non-numeric addresses remain
/// matchable instead of turning into an empty key.
pub fn normalizePhone(input: []const u8) error{PhoneTooLong}!NormalizedPhone {
    if (input.len > max_phone_len) return error.PhoneTooLong;

    var result: NormalizedPhone = .{};
    for (input) |c| {
        if (c == ' ' or c == '(' or c == ')' or c == '+' or c == '-') continue;
        result.storage[result.len] = c;
        result.len += 1;
    }

    var first_nonzero: usize = 0;
    while (first_nonzero < result.len and result.storage[first_nonzero] == '0') : (first_nonzero += 1) {}
    if (first_nonzero != 0) {
        const remaining = result.len - first_nonzero;
        for (0..remaining) |i| result.storage[i] = result.storage[first_nonzero + i];
        result.len = remaining;
    }

    if (result.len == 0) return NormalizedPhone.init(input) catch unreachable;
    return result;
}

fn normalizedSuffixMatch(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    return std.mem.endsWith(u8, a, b) or std.mem.endsWith(u8, b, a);
}

/// Compare two raw numbers using normalized suffix matching. Exact nonempty
/// raw equality is also accepted, including addresses for which normalization
/// had to fall back to the raw representation.
pub fn phoneMatches(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    if (std.mem.eql(u8, a, b)) return true;

    const normalized_a = normalizePhone(a) catch return false;
    const normalized_b = normalizePhone(b) catch return false;
    return normalizedSuffixMatch(normalized_a.slice(), normalized_b.slice());
}

pub const PhoneNumber = struct {
    raw: BoundedString(max_phone_len) = .{},
    normalized: NormalizedPhone = .{},
    kind: BoundedString(max_phone_type_len) = .{},

    pub fn init(raw_value: []const u8, kind_value: []const u8) !PhoneNumber {
        var result: PhoneNumber = .{};
        result.raw = BoundedString(max_phone_len).init(raw_value) catch return error.PhoneTooLong;
        result.normalized = try normalizePhone(raw_value);
        if (kind_value.len != 0) {
            result.kind = BoundedString(max_phone_type_len).init(kind_value) catch return error.PhoneTypeTooLong;
        }
        return result;
    }

    pub fn rawNumber(self: *const PhoneNumber) []const u8 {
        return self.raw.slice();
    }

    pub fn normalizedNumber(self: *const PhoneNumber) []const u8 {
        return self.normalized.slice();
    }

    pub fn phoneType(self: *const PhoneNumber) []const u8 {
        return if (self.kind.len == 0) "unknown" else self.kind.slice();
    }

    pub fn matches(self: *const PhoneNumber, other_raw: []const u8) bool {
        if (other_raw.len == 0) return false;
        if (self.raw.eql(other_raw)) return true;
        if (self.normalized.len == 0) return false;
        const other = normalizePhone(other_raw) catch return false;
        return normalizedSuffixMatch(self.normalized.slice(), other.slice());
    }
};

pub const Avatar = struct {
    media_type: BoundedString(max_media_type_len) = .{},
    uri: BoundedString(max_avatar_uri_len) = .{},
    payload_storage: [max_avatar_bytes]u8 = @splat(0),
    payload_len: usize = 0,

    pub fn mediaType(self: *const Avatar) []const u8 {
        return if (self.media_type.len == 0) "application/octet-stream" else self.media_type.slice();
    }

    /// A URI is present for PHOTO;VALUE=URI cards. Inline cards return null.
    pub fn uriSlice(self: *const Avatar) ?[]const u8 {
        return if (self.uri.len == 0) null else self.uri.slice();
    }

    /// Decoded inline bytes. URI-only avatars return an empty slice.
    pub fn payload(self: *const Avatar) []const u8 {
        return self.payload_storage[0..self.payload_len];
    }

    pub fn isInline(self: *const Avatar) bool {
        return self.payload_len != 0;
    }
};

pub const Contact = struct {
    uid: Uid = .{},
    name: Name = .{},
    phones: [max_phones_per_contact]PhoneNumber = @splat(.{}),
    phone_count: usize = 0,
    avatar: ?Avatar = null,
    timestamp: i64 = 0,

    pub fn nameSlice(self: *const Contact) []const u8 {
        return self.name.slice();
    }

    pub fn uidSlice(self: *const Contact) []const u8 {
        return self.uid.slice();
    }

    pub fn phoneNumbers(self: *const Contact) []const PhoneNumber {
        return self.phones[0..self.phone_count];
    }
};

const Encoding = enum {
    none,
    base64,
    quoted_printable,
    unsupported,
};

const Charset = enum {
    utf8,
    unsupported,
};

const Params = struct {
    encoding: Encoding = .none,
    charset: Charset = .utf8,
    type_value: ?[]const u8 = null,
    value_uri: bool = false,
};

const Property = struct {
    name: []const u8,
    value: []const u8,
    params: Params,
};

fn unquote(value: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn parseProperty(line: []const u8) ?Property {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const header = line[0..colon];
    var segments = std.mem.splitScalar(u8, header, ';');
    const raw_name = segments.next() orelse return null;
    const name = if (std.mem.lastIndexOfScalar(u8, raw_name, '.')) |dot| raw_name[dot + 1 ..] else raw_name;

    var params: Params = .{};
    while (segments.next()) |segment| {
        const equals = std.mem.indexOfScalar(u8, segment, '=');
        const key = unquote(if (equals) |index| segment[0..index] else segment);
        const value = unquote(if (equals) |index| segment[index + 1 ..] else segment);

        if (std.ascii.eqlIgnoreCase(key, "ENCODING")) {
            if (std.ascii.eqlIgnoreCase(value, "BASE64") or std.ascii.eqlIgnoreCase(value, "B")) {
                params.encoding = .base64;
            } else if (std.ascii.eqlIgnoreCase(value, "QUOTED-PRINTABLE")) {
                params.encoding = .quoted_printable;
            } else {
                params.encoding = .unsupported;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "CHARSET")) {
            params.charset = if (std.ascii.eqlIgnoreCase(value, "UTF-8") or std.ascii.eqlIgnoreCase(value, "UTF8")) .utf8 else .unsupported;
        } else if (std.ascii.eqlIgnoreCase(key, "VALUE")) {
            params.value_uri = std.ascii.eqlIgnoreCase(value, "URI");
        } else if (std.ascii.eqlIgnoreCase(key, "TYPE") or equals == null) {
            // vCard 2.1 producers use both TYPE=JPEG and bare ;JPEG forms.
            if (equals == null and std.ascii.eqlIgnoreCase(value, "BASE64")) {
                params.encoding = .base64;
            } else if (equals == null and std.ascii.eqlIgnoreCase(value, "QUOTED-PRINTABLE")) {
                params.encoding = .quoted_printable;
            } else if (params.type_value == null) {
                params.type_value = value;
            }
        }
    }

    return .{ .name = name, .value = line[colon + 1 ..], .params = params };
}

const Unfolded = struct {
    storage: []u8,
    len: usize,

    fn deinit(self: *Unfolded, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
    }
};

fn appendUnfolded(output: []u8, out_len: *usize, bytes: []const u8) void {
    @memcpy(output[out_len.* .. out_len.* + bytes.len], bytes);
    out_len.* += bytes.len;
}

fn currentPropertyIsQp(output: []const u8, line_start: usize, out_len: usize) bool {
    if (out_len == 0 or output[out_len - 1] != '=') return false;
    const property = parseProperty(output[line_start..out_len]) orelse return false;
    return property.params.encoding == .quoted_printable;
}

/// Unfold physical vCard lines into an owned buffer. Standard folded lines
/// (newline followed by whitespace) and quoted-printable soft breaks are
/// removed without confusing base64 padding with a quoted-printable break.
fn unfoldVCard(allocator: std.mem.Allocator, input: []const u8) !Unfolded {
    if (input.len > max_vcard_len) return error.VCardTooLarge;
    const storage = try allocator.alloc(u8, input.len);
    errdefer allocator.free(storage);

    var out_len: usize = 0;
    var line_start: usize = 0;
    var have_line = false;
    var pos: usize = 0;

    while (pos < input.len) {
        const start = pos;
        while (pos < input.len and input[pos] != '\n' and input[pos] != '\r') : (pos += 1) {}
        const end = pos;
        const had_ending = pos < input.len;
        if (had_ending) {
            if (input[pos] == '\r') {
                pos += 1;
                if (pos < input.len and input[pos] == '\n') pos += 1;
            } else {
                pos += 1;
            }
        }

        var content = input[start..end];
        const standard_continuation = have_line and content.len != 0 and (content[0] == ' ' or content[0] == '\t');
        const qp_continuation = had_ending and have_line and currentPropertyIsQp(storage[0..out_len], line_start, out_len);

        if (qp_continuation) {
            out_len -= 1; // the quoted-printable soft-break '='.
            if (content.len != 0 and (content[0] == ' ' or content[0] == '\t')) content = content[1..];
            appendUnfolded(storage, &out_len, content);
        } else if (standard_continuation) {
            appendUnfolded(storage, &out_len, content[1..]);
        } else {
            if (have_line) {
                storage[out_len] = '\n';
                out_len += 1;
            }
            line_start = out_len;
            appendUnfolded(storage, &out_len, content);
            have_line = true;
        }
    }

    return .{ .storage = storage, .len = out_len };
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn decodeQuotedPrintable(value: []const u8, out: []u8) !usize {
    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < value.len) {
        if (value[read_index] == '=') {
            if (read_index + 2 >= value.len) return error.InvalidQuotedPrintable;
            const high = hexNibble(value[read_index + 1]) orelse return error.InvalidQuotedPrintable;
            const low = hexNibble(value[read_index + 2]) orelse return error.InvalidQuotedPrintable;
            if (write_index >= out.len) return error.TextTooLong;
            out[write_index] = (high << 4) | low;
            write_index += 1;
            read_index += 3;
        } else {
            if (write_index >= out.len) return error.TextTooLong;
            out[write_index] = value[read_index];
            write_index += 1;
            read_index += 1;
        }
    }
    return write_index;
}

fn unescapeInPlace(value: []u8) usize {
    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < value.len) {
        if (value[read_index] == '\\' and read_index + 1 < value.len) {
            const next = value[read_index + 1];
            const decoded: ?u8 = switch (next) {
                'n', 'N' => '\n',
                '\\' => '\\',
                ',' => ',',
                ';' => ';',
                ':' => ':',
                else => null,
            };
            if (decoded) |c| {
                value[write_index] = c;
                write_index += 1;
                read_index += 2;
                continue;
            }
        }
        value[write_index] = value[read_index];
        write_index += 1;
        read_index += 1;
    }
    return write_index;
}

fn decodeText(value: []const u8, params: Params, out: []u8) !usize {
    var len: usize = 0;
    switch (params.encoding) {
        .none => {
            if (value.len > out.len) return error.TextTooLong;
            @memcpy(out[0..value.len], value);
            len = value.len;
        },
        .quoted_printable => len = try decodeQuotedPrintable(value, out),
        else => return error.UnsupportedTextEncoding,
    }
    return unescapeInPlace(out[0..len]);
}

fn setName(contact: *Contact, property: Property) !void {
    if (property.params.charset == .unsupported) return error.UnsupportedCharset;
    const len = decodeText(property.value, property.params, contact.name.storage[0..]) catch |err| switch (err) {
        error.TextTooLong => return error.NameTooLong,
        else => return err,
    };
    if (!std.unicode.utf8ValidateSlice(contact.name.storage[0..len])) return error.InvalidUtf8;
    contact.name.len = len;
}

fn setUid(contact: *Contact, property: Property) !void {
    if (property.value.len == 0) return;
    const len = decodeText(property.value, property.params, contact.uid.storage[0..]) catch |err| switch (err) {
        error.TextTooLong => return error.UidTooLong,
        else => return err,
    };
    if (!std.unicode.utf8ValidateSlice(contact.uid.storage[0..len])) return error.InvalidUtf8;
    contact.uid.len = len;
}

fn firstTypeValue(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    const comma = std.mem.indexOfScalar(u8, raw, ',') orelse raw.len;
    const result = std.mem.trim(u8, raw[0..comma], " \t");
    return if (result.len == 0) null else result;
}

fn phoneKind(value: ?[]const u8) []const u8 {
    const kind = firstTypeValue(value) orelse return "";
    if (std.ascii.eqlIgnoreCase(kind, "cell") or std.ascii.eqlIgnoreCase(kind, "mobile")) return "cell";
    if (std.ascii.eqlIgnoreCase(kind, "home")) return "home";
    if (std.ascii.eqlIgnoreCase(kind, "work")) return "work";
    return kind;
}

fn setPhone(contact: *Contact, property: Property) !void {
    if (contact.phone_count >= max_phones_per_contact) return error.TooManyPhones;
    var raw_storage: [max_phone_len]u8 = undefined;
    const len = decodeText(property.value, property.params, raw_storage[0..]) catch |err| switch (err) {
        error.TextTooLong => return error.PhoneTooLong,
        else => return err,
    };
    if (len == 0) return;
    const phone = try PhoneNumber.init(raw_storage[0..len], phoneKind(property.params.type_value));
    contact.phones[contact.phone_count] = phone;
    contact.phone_count += 1;
}

fn canonicalMediaType(value: ?[]const u8) []const u8 {
    const media_type = firstTypeValue(value) orelse return "application/octet-stream";
    if (std.ascii.eqlIgnoreCase(media_type, "jpeg") or std.ascii.eqlIgnoreCase(media_type, "jpg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(media_type, "png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(media_type, "gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(media_type, "bmp")) return "image/bmp";
    if (std.ascii.eqlIgnoreCase(media_type, "webp")) return "image/webp";
    return media_type;
}

fn setAvatarMediaType(avatar: *Avatar, value: ?[]const u8) !void {
    avatar.media_type = BoundedString(max_media_type_len).init(canonicalMediaType(value)) catch return error.MediaTypeTooLong;
    for (avatar.media_type.storage[0..avatar.media_type.len]) |*c| c.* = std.ascii.toLower(c.*);
}

fn looksLikeUri(value: []const u8) bool {
    return startsWithIgnoreCase(value, "http://") or
        startsWithIgnoreCase(value, "https://") or
        startsWithIgnoreCase(value, "file:") or
        startsWithIgnoreCase(value, "cid:");
}

fn setAvatar(contact: *Contact, property: Property) !void {
    var avatar: Avatar = .{};
    try setAvatarMediaType(&avatar, property.params.type_value);

    const is_uri = property.params.value_uri or (property.params.encoding == .none and looksLikeUri(property.value));
    if (is_uri) {
        if (property.value.len == 0) return error.EmptyAvatar;
        avatar.uri = BoundedString(max_avatar_uri_len).init(property.value) catch return error.AvatarUriTooLong;
        contact.avatar = avatar;
        return;
    }

    if (property.params.encoding == .quoted_printable or property.params.encoding == .unsupported) return error.UnsupportedAvatarEncoding;
    if (property.value.len == 0) return error.EmptyAvatar;

    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const decoded_len = decoder.decode(avatar.payload_storage[0..], property.value) catch |err| switch (err) {
        error.NoSpaceLeft => return error.AvatarTooLarge,
        else => return error.InvalidAvatar,
    };
    if (decoded_len == 0) return error.EmptyAvatar;
    avatar.payload_len = decoded_len;
    contact.avatar = avatar;
}

/// Parse one vCard 2.1 value. BEGIN/END are required; VERSION is checked when
/// present, while a missing VERSION is tolerated for Android producers that
/// omit it. Unknown properties are ignored, but recognized fields are bounded.
pub fn parseVCard(allocator: std.mem.Allocator, input: []const u8) !Contact {
    var unfolded = try unfoldVCard(allocator, input);
    defer unfolded.deinit(allocator);
    const lines = unfolded.storage[0..unfolded.len];

    var result: Contact = .{};
    var saw_begin = false;
    var in_card = false;
    var saw_end = false;
    var line_iterator = std.mem.splitScalar(u8, lines, '\n');

    while (line_iterator.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        if (saw_end) return error.TrailingData;

        const property = parseProperty(line) orelse {
            if (!in_card) return error.InvalidVCard;
            continue;
        };

        if (std.ascii.eqlIgnoreCase(property.name, "BEGIN")) {
            if (saw_begin or in_card or !std.ascii.eqlIgnoreCase(std.mem.trim(u8, property.value, " \t"), "VCARD")) return error.InvalidVCard;
            saw_begin = true;
            in_card = true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(property.name, "END")) {
            if (!in_card or !std.ascii.eqlIgnoreCase(std.mem.trim(u8, property.value, " \t"), "VCARD")) return error.InvalidVCard;
            in_card = false;
            saw_end = true;
            continue;
        }
        if (!in_card) return error.InvalidVCard;

        if (std.ascii.eqlIgnoreCase(property.name, "VERSION")) {
            if (!std.mem.eql(u8, std.mem.trim(u8, property.value, " \t"), "2.1")) return error.UnsupportedVersion;
        } else if (std.ascii.eqlIgnoreCase(property.name, "FN")) {
            try setName(&result, property);
        } else if (std.ascii.eqlIgnoreCase(property.name, "TEL")) {
            setPhone(&result, property) catch {};
        } else if (std.ascii.eqlIgnoreCase(property.name, "PHOTO")) {
            setAvatar(&result, property) catch {};
        } else if (std.ascii.eqlIgnoreCase(property.name, "UID")) {
            setUid(&result, property) catch {};
        } else if (std.ascii.eqlIgnoreCase(property.name, "X-KDECONNECT-TIMESTAMP")) {
            const value = std.mem.trim(u8, property.value, " \t");
            result.timestamp = std.fmt.parseInt(i64, value, 10) catch 0;
        } else if (property.name.len >= "X-KDECONNECT-ID-DEV-".len and
            std.ascii.eqlIgnoreCase(property.name[0.."X-KDECONNECT-ID-DEV-".len], "X-KDECONNECT-ID-DEV-"))
        {
            var uid_property = property;
            uid_property.value = property.value;
            setUid(&result, uid_property) catch {};
        }
    }

    if (!saw_begin or !saw_end or in_card) return error.InvalidVCard;
    return result;
}

pub const Response = struct {
    allocator: std.mem.Allocator,
    contacts: std.ArrayList(Contact) = .empty,

    pub fn deinit(self: *Response) void {
        self.contacts.deinit(self.allocator);
    }

    pub fn items(self: *const Response) []const Contact {
        return self.contacts.items;
    }
};

fn packetBody(value: std.json.Value, expected_type: []const u8) !std.json.ObjectMap {
    if (value != .object) return error.InvalidPacket;
    const type_value = value.object.get("type") orelse return error.InvalidPacket;
    if (type_value != .string or !std.mem.eql(u8, type_value.string, expected_type)) return error.UnexpectedPacketType;
    const body_value = value.object.get("body") orelse return error.InvalidPacket;
    if (body_value != .object) return error.InvalidPacket;
    return body_value.object;
}

/// Parse a kdeconnect.contacts.response_vcards JSON packet. Each body value
/// other than `uids` is one vCard; the body key becomes the contact UID.
pub fn parseResponse(allocator: std.mem.Allocator, packet_json: []const u8) !Response {
    if (packet_json.len > max_packet_len) return error.PacketTooLarge;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, packet_json, .{});
    defer parsed.deinit();

    var body = try packetBody(parsed.value, response_vcards_packet_type);
    if (body.get("uids")) |uids_value| {
        if (uids_value == .array) {
            if (uids_value.array.items.len > max_contacts) return error.InvalidPacket;
            for (uids_value.array.items) |uid| if (uid != .string) return error.InvalidPacket;
        } else if (uids_value != .object) return error.InvalidPacket;
    }

    var result: Response = .{ .allocator = allocator };
    errdefer result.deinit();
    var iterator = body.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "uids")) continue;
        if (result.contacts.items.len >= max_response_contacts) break;
        const vcard = switch (entry.value_ptr.*) {
            .string => |value| value,
            else => continue,
        };
        var contact = parseVCard(allocator, vcard) catch continue;
        contact.uid = Uid.init(entry.key_ptr.*) catch continue;
        result.contacts.append(allocator, contact) catch continue;
    }
    return result;
}

pub const RequestKind = enum {
    all_uids_timestamps,
    vcards_by_uid,
};

pub const Request = struct {
    allocator: std.mem.Allocator,
    kind: RequestKind,
    uids: std.ArrayList(Uid) = .empty,

    pub fn deinit(self: *Request) void {
        self.uids.deinit(self.allocator);
    }

    pub fn items(self: *const Request) []const Uid {
        return self.uids.items;
    }

    pub fn packetType(self: *const Request) []const u8 {
        return switch (self.kind) {
            .all_uids_timestamps => request_all_uids_timestamps_packet_type,
            .vcards_by_uid => request_vcards_by_uid_packet_type,
        };
    }
};

pub const UidsResponse = struct {
    allocator: std.mem.Allocator,
    uids: std.ArrayList(Uid) = .empty,

    pub fn deinit(self: *UidsResponse) void {
        self.uids.deinit(self.allocator);
    }

    pub fn items(self: *const UidsResponse) []const Uid {
        return self.uids.items;
    }
};

/// Parse the UID/timestamp map returned after request_all_uids_timestamps.
/// Android and GSConnect have both used an array of UID strings and an object
/// keyed by UID; both forms are accepted with the same bounded UID rules.
pub fn parseUidsResponse(allocator: std.mem.Allocator, packet_json: []const u8) !UidsResponse {
    if (packet_json.len > max_packet_len) return error.PacketTooLarge;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, packet_json, .{});
    defer parsed.deinit();
    const body = try packetBody(parsed.value, response_uids_timestamps_packet_type);
    const value = body.get("uids") orelse return error.InvalidPacket;
    var result: UidsResponse = .{ .allocator = allocator };
    errdefer result.deinit();
    if (value == .array) {
        if (value.array.items.len > max_contacts) return error.InvalidPacket;
        for (value.array.items) |item| {
            if (item != .string) return error.InvalidPacket;
            const uid = Uid.init(item.string) catch return error.UidTooLong;
            try result.uids.append(allocator, uid);
        }
    } else if (value == .object) {
        var iterator = value.object.iterator();
        while (iterator.next()) |entry| {
            if (result.uids.items.len >= max_contacts) return error.InvalidPacket;
            const uid = Uid.init(entry.key_ptr.*) catch return error.UidTooLong;
            if (entry.value_ptr.* != .integer) return error.InvalidPacket;
            try result.uids.append(allocator, uid);
        }
    } else return error.InvalidPacket;
    return result;
}

pub fn encodeRequestVcards(allocator: std.mem.Allocator, packet_id: i64, uids: []const []const u8) ![]u8 {
    if (uids.len == 0 or uids.len > max_contacts) return error.InvalidUids;
    for (uids) |uid| if (uid.len == 0 or uid.len > max_uid_len) return error.InvalidUids;
    return protocol.encodePacket(allocator, packet_id, request_vcards_by_uid_packet_type, .{ .uids = uids }, null, null);
}

/// Validate either request in the contacts packet family and retain its UID
/// list for callers that construct the outgoing packet.
pub fn parseRequest(allocator: std.mem.Allocator, packet_json: []const u8) !Request {
    if (packet_json.len > max_packet_len) return error.PacketTooLarge;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, packet_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPacket;
    const type_value = parsed.value.object.get("type") orelse return error.InvalidPacket;
    if (type_value != .string) return error.InvalidPacket;

    if (std.mem.eql(u8, type_value.string, request_all_uids_timestamps_packet_type)) {
        _ = try packetBody(parsed.value, request_all_uids_timestamps_packet_type);
        return .{ .allocator = allocator, .kind = .all_uids_timestamps };
    }
    if (!std.mem.eql(u8, type_value.string, request_vcards_by_uid_packet_type)) return error.UnexpectedPacketType;

    var body = try packetBody(parsed.value, request_vcards_by_uid_packet_type);
    const uids_value = body.get("uids") orelse return error.InvalidPacket;
    if (uids_value != .array or uids_value.array.items.len > max_contacts) return error.InvalidPacket;

    var result: Request = .{ .allocator = allocator, .kind = .vcards_by_uid };
    errdefer result.deinit();
    for (uids_value.array.items) |uid_value| {
        if (uid_value != .string) return error.InvalidPacket;
        const uid = Uid.init(uid_value.string) catch return error.UidTooLong;
        try result.uids.append(allocator, uid);
    }
    return result;
}

pub const Lookup = union(enum) {
    contact: *const Contact,
    /// Borrowed from the caller when no cached contact matches.
    raw_number: []const u8,
};

/// A bounded, clearable in-memory contact cache. Contacts are copied into the
/// cache; returned pointers are invalidated by mutation or deinit.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    contacts: std.ArrayList(Contact) = .empty,

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{ .allocator = allocator, .capacity = default_cache_capacity };
    }

    pub fn initCapacity(allocator: std.mem.Allocator, capacity: usize) error{InvalidCacheCapacity}!Cache {
        if (capacity == 0 or capacity > max_cache_contacts) return error.InvalidCacheCapacity;
        return .{ .allocator = allocator, .capacity = capacity };
    }

    pub fn deinit(self: *Cache) void {
        self.contacts.deinit(self.allocator);
    }

    pub fn clear(self: *Cache) void {
        self.contacts.clearAndFree(self.allocator);
    }

    pub fn len(self: *const Cache) usize {
        return self.contacts.items.len;
    }

    pub fn items(self: *const Cache) []const Contact {
        return self.contacts.items;
    }

    /// Insert or replace by UID. Contacts without a UID are appended.
    pub fn put(self: *Cache, contact: Contact) !void {
        if (contact.uid.len != 0) {
            for (self.contacts.items) |*existing| {
                if (existing.uid.eql(contact.uid.slice())) {
                    existing.* = contact;
                    return;
                }
            }
        }
        if (self.contacts.items.len >= self.capacity) return error.CacheFull;
        try self.contacts.append(self.allocator, contact);
    }

    /// Exact raw matches take precedence, followed by normalized suffix/format
    /// matches. A null result lets the caller use the original raw number.
    pub fn find(self: *const Cache, raw_number: []const u8) ?*const Contact {
        if (raw_number.len == 0) return null;
        for (self.contacts.items) |*contact| {
            for (contact.phoneNumbers()) |*phone| {
                if (phone.raw.eql(raw_number)) return contact;
            }
        }
        for (self.contacts.items) |*contact| {
            for (contact.phoneNumbers()) |*phone| {
                if (phone.matches(raw_number)) return contact;
            }
        }
        return null;
    }

    /// Return a cached contact or the untouched input number as the fallback.
    pub fn resolve(self: *const Cache, raw_number: []const u8) Lookup {
        if (self.find(raw_number)) |contact| return .{ .contact = contact };
        return .{ .raw_number = raw_number };
    }
};

test "phone normalization and suffix matching follow KDE Connect rules" {
    const normalized = try normalizePhone("+1 (202) 555-0100");
    try std.testing.expectEqualStrings("12025550100", normalized.slice());
    try std.testing.expect(phoneMatches("0012025550100", "+1 (202) 555-0100"));
    try std.testing.expect(phoneMatches("2025550100", "+1 202 555 0100"));
    try std.testing.expect(!phoneMatches("202555", "12025550100"));
    try std.testing.expect(phoneMatches("raw address", "raw address"));
    try std.testing.expect(!phoneMatches("", ""));

    const fallback = try normalizePhone("000");
    try std.testing.expectEqualStrings("000", fallback.slice());
}

test "vCard parser owns names phones and inline avatar metadata" {
    const card =
        "BEGIN:VCARD\r\n" ++
        "VERSION:2.1\r\n" ++
        "UID:contact-1\r\n" ++
        "FN;CHARSET=UTF-8;ENCODING=QUOTED-PRINTABLE:Zo=C3=AB=20Example\r\n" ++
        "TEL;CELL:+1 (202) 555-0100\r\n" ++
        "TEL;TYPE=WORK:020 7946 0000\r\n" ++
        "PHOTO;ENCODING=BASE64;TYPE=JPEG:/9j/2Q==\r\n" ++
        "X-KDECONNECT-TIMESTAMP:1234\r\n" ++
        "END:VCARD\r\n";

    const contact = try parseVCard(std.testing.allocator, card);
    try std.testing.expectEqualStrings("contact-1", contact.uidSlice());
    try std.testing.expectEqualStrings("Zoë Example", contact.nameSlice());
    try std.testing.expectEqual(@as(usize, 2), contact.phone_count);
    try std.testing.expectEqualStrings("cell", contact.phoneNumbers()[0].phoneType());
    try std.testing.expectEqualStrings("12025550100", contact.phoneNumbers()[0].normalizedNumber());
    try std.testing.expectEqualStrings("work", contact.phoneNumbers()[1].phoneType());
    try std.testing.expectEqual(@as(i64, 1234), contact.timestamp);

    const avatar = contact.avatar.?;
    try std.testing.expectEqualStrings("image/jpeg", avatar.mediaType());
    try std.testing.expect(avatar.isInline());
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xd8, 0xff, 0xd9 }, avatar.payload());
}

test "vCard unfolding handles quoted printable and folded phone values" {
    const card =
        "BEGIN:VCARD\n" ++
        "VERSION:2.1\n" ++
        "FN;ENCODING=QUOTED-PRINTABLE:Jane=\n" ++
        "Doe\n" ++
        "TEL:+1 202-\n" ++
        " 555-0100\n" ++
        "PHOTO;VALUE=URI;TYPE=PNG:https://example.test/avatar.png\n" ++
        "END:VCARD\n";
    const contact = try parseVCard(std.testing.allocator, card);
    try std.testing.expectEqualStrings("JaneDoe", contact.nameSlice());
    try std.testing.expect(phoneMatches("2025550100", contact.phoneNumbers()[0].rawNumber()));
    try std.testing.expectEqualStrings("image/png", contact.avatar.?.mediaType());
    try std.testing.expectEqualStrings("https://example.test/avatar.png", contact.avatar.?.uriSlice().?);
    try std.testing.expect(!contact.avatar.?.isInline());
}

test "response and request packets are validated and bounded" {
    const response_json = "{\"id\":1,\"type\":\"kdeconnect.contacts.response_vcards\",\"body\":{\"uids\":[\"one\"],\"one\":\"BEGIN:VCARD\\nVERSION:2.1\\nFN:Alice\\nTEL;CELL:123-456\\nEND:VCARD\"}}";
    var response = try parseResponse(std.testing.allocator, response_json);
    defer response.deinit();
    try std.testing.expectEqual(@as(usize, 1), response.items().len);
    try std.testing.expectEqualStrings("one", response.items()[0].uidSlice());
    try std.testing.expectEqualStrings("Alice", response.items()[0].nameSlice());

    const request_json = "{\"id\":2,\"type\":\"kdeconnect.contacts.request_vcards_by_uid\",\"body\":{\"uids\":[\"one\",\"two\"]}}";
    var request = try parseRequest(std.testing.allocator, request_json);
    defer request.deinit();
    try std.testing.expectEqual(RequestKind.vcards_by_uid, request.kind);
    try std.testing.expectEqual(@as(usize, 2), request.items().len);
    try std.testing.expectEqualStrings("two", request.items()[1].slice());
    try std.testing.expectError(error.UnexpectedPacketType, parseRequest(std.testing.allocator, response_json));
    const uids_map = "{\"id\":3,\"type\":\"kdeconnect.contacts.response_uids_timestamps\",\"body\":{\"uids\":{\"one\":10,\"two\":20}}}";
    var uids = try parseUidsResponse(std.testing.allocator, uids_map);
    defer uids.deinit();
    try std.testing.expectEqual(@as(usize, 2), uids.items().len);
    const uids_array = "{\"id\":4,\"type\":\"kdeconnect.contacts.response_uids_timestamps\",\"body\":{\"uids\":[\"alpha\"]}}";
    var array = try parseUidsResponse(std.testing.allocator, uids_array);
    defer array.deinit();
    try std.testing.expectEqualStrings("alpha", array.items()[0].slice());
    const encoded = try encodeRequestVcards(std.testing.allocator, 5, &.{"one"});
    defer std.testing.allocator.free(encoded);
    var parsed_request = try parseRequest(std.testing.allocator, encoded);
    defer parsed_request.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed_request.items().len);
}

test "large uid responses are accepted and batched requests stay bounded" {
    const testing = std.testing;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try list.appendSlice(testing.allocator, "{\"id\":1,\"type\":\"kdeconnect.contacts.response_uids_timestamps\",\"body\":{\"uids\":[");
    for (0..300) |index| {
        if (index != 0) try list.append(testing.allocator, ',');
        const item = try std.fmt.allocPrint(testing.allocator, "\"uid{d}\"", .{index});
        defer testing.allocator.free(item);
        try list.appendSlice(testing.allocator, item);
    }
    try list.appendSlice(testing.allocator, "]}}");
    var response = try parseUidsResponse(testing.allocator, list.items);
    defer response.deinit();
    try testing.expectEqual(@as(usize, 300), response.items().len);
    try testing.expectEqualStrings("uid299", response.items()[299].slice());
    try testing.expect(vcard_request_batch_size > 0 and vcard_request_batch_size <= max_contacts);
}

test "contact response skips malformed cards and oversized photos" {
    const testing = std.testing;
    const oversized_photo = try testing.allocator.alloc(u8, max_avatar_bytes * 4);
    defer testing.allocator.free(oversized_photo);
    @memset(oversized_photo, 'A');
    const valid = "BEGIN:VCARD\\nVERSION:2.1\\nFN:Alice\\nTEL;CELL:+1 202 555 0100\\nEND:VCARD";
    const bad = "BEGIN:VCARD\\nVERSION:3.0\\nEND:VCARD";
    const huge_photo = try std.fmt.allocPrint(testing.allocator, "BEGIN:VCARD\\nVERSION:2.1\\nFN:Bob\\nTEL:3177744621\\nPHOTO;ENCODING=BASE64;TYPE=JPEG:{s}\\nEND:VCARD", .{oversized_photo});
    defer testing.allocator.free(huge_photo);
    const json = try std.fmt.allocPrint(testing.allocator, "{{\"id\":1,\"type\":\"{s}\",\"body\":{{\"uids\":[\"one\",\"two\",\"three\"],\"one\":\"{s}\",\"two\":\"{s}\",\"three\":\"{s}\"}}}}", .{ response_vcards_packet_type, valid, bad, huge_photo });
    defer testing.allocator.free(json);
    var response = try parseResponse(testing.allocator, json);
    defer response.deinit();
    try testing.expectEqual(@as(usize, 2), response.items().len);
    try testing.expectEqualStrings("Alice", response.items()[0].nameSlice());
    try testing.expectEqualStrings("Bob", response.items()[1].nameSlice());
    try testing.expect(response.items()[1].avatar == null);
    try testing.expect(phoneMatches("3177744621", response.items()[1].phoneNumbers()[0].rawNumber()));
}

test "cache is bounded clearable and falls back to the raw number" {
    const first_card = "BEGIN:VCARD\nVERSION:2.1\nUID:first\nFN:First\nTEL;CELL:+1 202 555 0100\nEND:VCARD";
    const second_card = "BEGIN:VCARD\nVERSION:2.1\nUID:second\nFN:Second\nTEL;CELL:999\nEND:VCARD";
    const first = try parseVCard(std.testing.allocator, first_card);
    const second = try parseVCard(std.testing.allocator, second_card);

    var cache = try Cache.initCapacity(std.testing.allocator, 1);
    defer cache.deinit();
    try cache.put(first);
    try std.testing.expectError(error.CacheFull, cache.put(second));
    try std.testing.expect(cache.find("2025550100") != null);
    try std.testing.expectEqualStrings("First", cache.find("+1 (202) 555-0100").?.nameSlice());

    switch (cache.resolve("not-in-cache")) {
        .contact => return error.UnexpectedContactMatch,
        .raw_number => |raw| try std.testing.expectEqualStrings("not-in-cache", raw),
    }

    cache.clear();
    try std.testing.expectEqual(@as(usize, 0), cache.len());
    try std.testing.expect(cache.find("2025550100") == null);
    try std.testing.expectError(error.InvalidCacheCapacity, Cache.initCapacity(std.testing.allocator, 0));
}

test "vCard parser rejects invalid versions and overlong recognized fields" {
    try std.testing.expectError(error.UnsupportedVersion, parseVCard(std.testing.allocator, "BEGIN:VCARD\nVERSION:3.0\nEND:VCARD"));
    var long_name: [max_name_len + 1]u8 = undefined;
    @memset(long_name[0..], 'a');
    const card = try std.fmt.allocPrint(std.testing.allocator, "BEGIN:VCARD\nVERSION:2.1\nFN:{s}\nEND:VCARD", .{long_name[0..]});
    defer std.testing.allocator.free(card);
    try std.testing.expectError(error.NameTooLong, parseVCard(std.testing.allocator, card));
}

test "uids response and vcard requests reject malformed and oversized values" {
    const testing = std.testing;
    const bad_element = "{\"id\":1,\"type\":\"kdeconnect.contacts.response_uids_timestamps\",\"body\":{\"uids\":[1]}}";
    try testing.expectError(error.InvalidPacket, parseUidsResponse(testing.allocator, bad_element));
    const bad_timestamp = "{\"id\":2,\"type\":\"kdeconnect.contacts.response_uids_timestamps\",\"body\":{\"uids\":{\"one\":\"10\"}}}";
    try testing.expectError(error.InvalidPacket, parseUidsResponse(testing.allocator, bad_timestamp));
    const empty = "{\"id\":3,\"type\":\"kdeconnect.contacts.response_uids_timestamps\",\"body\":{\"uids\":[]}}";
    var response = try parseUidsResponse(testing.allocator, empty);
    defer response.deinit();
    try testing.expectEqual(@as(usize, 0), response.items().len);
    const missing = "{\"id\":4,\"type\":\"kdeconnect.contacts.request_vcards_by_uid\",\"body\":{}}";
    try testing.expectError(error.InvalidPacket, parseRequest(testing.allocator, missing));
    try testing.expectError(error.InvalidUids, encodeRequestVcards(testing.allocator, 5, &.{}));
    var long_uid: [max_uid_len + 1]u8 = undefined;
    @memset(long_uid[0..], 'u');
    try testing.expectError(error.InvalidUids, encodeRequestVcards(testing.allocator, 6, &.{long_uid[0..]}));
}
