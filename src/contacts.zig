//! Phone book: parse the PBX contact list, cache it, and dial people by name.
//!
//! The payload shape of a PBX phone book is not standardised, so `parse`
//! accepts the three formats that show up in practice: JSON (any nesting of
//! objects with name/number fields), HTML (tel: links and two-column table
//! rows) and delimited text (CSV/TSV exports, "Alice, 101", "Alice <101>").

const std = @import("std");
const util = @import("util.zig");

pub const Entry = struct {
    name: []u8,
    number: []u8,

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.number);
    }
};

const name_keys = [_][]const u8{
    "name",      "display_name", "displayName", "display-name",
    "full_name", "fullName",     "full-name",   "display",
    "label",     "contact",      "title",
};

const first_keys = [_][]const u8{ "first_name", "firstName", "given_name", "givenName" };
const last_keys = [_][]const u8{ "last_name", "lastName", "family_name", "familyName", "surname" };

const number_keys = [_][]const u8{
    "number",       "phone",  "phone_number", "phoneNumber",
    "phone-number", "tel",    "telephone",    "extension",
    "ext",          "sip",    "sip_uri",      "sipUri",
    "uri",          "msisdn",
};

/// Parse a phone-book payload into entries. The caller owns the slice and each
/// entry (free with `Entry.deinit`, then the slice).
pub fn parse(allocator: std.mem.Allocator, body: []const u8) ![]Entry {
    const text = stripBom(body);
    var out = std.ArrayList(Entry).init(allocator);
    errdefer {
        for (out.items) |*e| e.deinit(allocator);
        out.deinit();
    }

    const trimmed = std.mem.trimLeft(u8, text, " \t\r\n");
    if (trimmed.len == 0) return out.toOwnedSlice();

    if (trimmed[0] == '{' or trimmed[0] == '[') {
        try parseJson(allocator, &out, text);
    } else if (std.mem.indexOfScalar(u8, trimmed, '<') != null) {
        try parseHtml(allocator, &out, text);
        if (out.items.len == 0) try parseLines(allocator, &out, text);
    } else {
        try parseLines(allocator, &out, text);
    }
    try dedupeByNumber(allocator, &out);
    return out.toOwnedSlice();
}

const NumberContext = struct {
    pub fn hash(_: NumberContext, key: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < key.len) : (i += buf.len) {
            const n = @min(buf.len, key.len - i);
            h.update(std.ascii.lowerString(buf[0..n], key[i .. i + n]));
        }
        return h.final();
    }

    pub fn eql(_: NumberContext, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// Keep the first entry for each number, as `appendEntry` used to do with a
/// scan of everything already collected. A PBX directory repeats numbers (one
/// line per label) and the one this was tried against holds 41010 entries, so
/// that scan made loading it quadratic: 12 s for one `contacts` listing.
fn dedupeByNumber(allocator: std.mem.Allocator, list: *std.ArrayList(Entry)) !void {
    var seen = std.HashMap([]const u8, void, NumberContext, 80).init(allocator);
    defer seen.deinit();

    var keep: usize = 0;
    for (list.items) |entry| {
        const gop = try seen.getOrPut(entry.number);
        if (gop.found_existing) {
            var dropped = entry;
            dropped.deinit(allocator);
            continue;
        }
        list.items[keep] = entry;
        keep += 1;
    }
    list.shrinkRetainingCapacity(keep);
}

fn stripBom(body: []const u8) []const u8 {
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) return body[3..];
    return body;
}

// --- JSON -------------------------------------------------------------------

fn parseJson(allocator: std.mem.Allocator, out: *std.ArrayList(Entry), text: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    try walkJson(allocator, parsed.value, null, out);
}

fn walkJson(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    inherited_name: ?[]const u8,
    out: *std.ArrayList(Entry),
) !void {
    switch (value) {
        .object => |obj| {
            if (try entryFromObject(allocator, obj, inherited_name, out)) return;

            var name_buf: [256]u8 = undefined;
            const inherited = jsonName(obj, &name_buf) orelse inherited_name;

            var it = obj.iterator();
            while (it.next()) |kv| {
                const child = kv.value_ptr.*;
                switch (child) {
                    .array => |arr| {
                        // {"name":"Alice","numbers":["101","102"]}
                        var scalars = true;
                        for (arr.items) |item| {
                            switch (item) {
                                .string, .integer => {},
                                else => {
                                    scalars = false;
                                    break;
                                },
                            }
                        }
                        if (scalars and inherited != null) {
                            for (arr.items) |item| {
                                var num_buf: [128]u8 = undefined;
                                const number = switch (item) {
                                    .string => |s| s,
                                    .integer => |i| std.fmt.bufPrint(&num_buf, "{d}", .{i}) catch continue,
                                    else => continue,
                                };
                                try appendEntry(allocator, out, inherited.?, number);
                            }
                        } else {
                            for (arr.items) |item| try walkJson(allocator, item, inherited, out);
                        }
                    },
                    else => |v| try walkJson(allocator, v, inherited, out),
                }
            }
        },
        .array => |arr| {
            for (arr.items) |item| try walkJson(allocator, item, inherited_name, out);
        },
        else => {},
    }
}

fn entryFromObject(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    inherited_name: ?[]const u8,
    out: *std.ArrayList(Entry),
) !bool {
    var num_buf: [128]u8 = undefined;
    const number = jsonNumber(obj, &num_buf) orelse return false;

    var name_buf: [256]u8 = undefined;
    var name = jsonName(obj, &name_buf) orelse inherited_name orelse number;
    // {"label":"Home","value":"+1555"} uses label for the phone type.
    if (plausibleNumber(name)) name = inherited_name orelse number;

    try appendEntry(allocator, out, name, number);
    return true;
}

fn jsonName(obj: std.json.ObjectMap, buf: []u8) ?[]const u8 {
    for (name_keys) |key| {
        if (stringField(obj, key)) |v| {
            if (trimmedInto(buf, v)) |s| {
                if (s.len > 0) return s;
            }
        }
    }
    const first = firstString(obj, &first_keys) orelse "";
    const last = firstString(obj, &last_keys) orelse "";
    if (first.len == 0 and last.len == 0) return null;
    const joined = std.fmt.bufPrint(buf, "{s} {s}", .{
        std.mem.trim(u8, first, " \t"),
        std.mem.trim(u8, last, " \t"),
    }) catch return null;
    const result = std.mem.trim(u8, joined, " \t");
    if (result.len == 0) return null;
    return result;
}

fn jsonNumber(obj: std.json.ObjectMap, buf: []u8) ?[]const u8 {
    for (number_keys) |key| {
        if (obj.get(key)) |v| {
            switch (v) {
                .string => |s| if (trimmedInto(buf, s)) |t| {
                    if (t.len > 0) return t;
                },
                .integer => |i| return std.fmt.bufPrint(buf, "{d}", .{i}) catch null,
                else => {},
            }
        }
    }
    // Generic {"type":"home","value":"+1555"} entries.
    if (obj.get("value")) |v| {
        switch (v) {
            .string => |s| if (trimmedInto(buf, s)) |t| {
                if (t.len > 0) return t;
            },
            .integer => |i| return std.fmt.bufPrint(buf, "{d}", .{i}) catch null,
            else => {},
        }
    }
    return null;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        .integer => null,
        else => null,
    };
}

fn firstString(obj: std.json.ObjectMap, keys: []const []const u8) ?[]const u8 {
    for (keys) |k| {
        if (stringField(obj, k)) |v| return v;
    }
    return null;
}

fn trimmedInto(buf: []u8, value: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, value, " \t\r\n\"'");
    if (t.len > buf.len) return null;
    @memcpy(buf[0..t.len], t);
    return buf[0..t.len];
}

// --- HTML -------------------------------------------------------------------

fn parseHtml(allocator: std.mem.Allocator, out: *std.ArrayList(Entry), text: []const u8) !void {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "tel:")) |at| {
        pos = at + 4;
        var end = pos;
        while (end < text.len) : (end += 1) {
            const c = text[end];
            if (c == '"' or c == '\'' or c == '<' or c == '>' or c == ')' or c == '&' or std.ascii.isWhitespace(c)) break;
        }
        const number = std.mem.trim(u8, text[pos..end], " \t\r\n");
        if (!plausibleNumber(number)) continue;

        var name_buf: [256]u8 = undefined;
        var name: []const u8 = "";
        if (std.mem.indexOfScalarPos(u8, text, end, '>')) |tag_end| {
            if (std.mem.indexOfPos(u8, text, tag_end, "</a>")) |close| {
                name = stripTags(text[tag_end + 1 .. close], &name_buf);
            }
        }
        try appendEntry(allocator, out, name, number);
    }

    try parseTableRows(allocator, out, text);
}

fn parseTableRows(allocator: std.mem.Allocator, out: *std.ArrayList(Entry), text: []const u8) !void {
    var cell_bufs: [8][192]u8 = undefined;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, "<tr")) |open| {
        pos = open + 3;
        const close = std.mem.indexOfPos(u8, text, pos, "</tr>") orelse break;
        pos = close + 5;
        const row = text[open..close];

        var cells: [8][]const u8 = undefined;
        var count: usize = 0;
        var q: usize = 0;
        while (count < cells.len) {
            const cell_open = indexOfCellOpen(row, q) orelse break;
            const tag_end = std.mem.indexOfScalarPos(u8, row, cell_open, '>') orelse break;
            const is_th = std.mem.startsWith(u8, row[cell_open..], "<th");
            const closing = if (is_th) "</th>" else "</td>";
            const cell_close = std.mem.indexOfPos(u8, row, tag_end, closing) orelse break;
            const html_cell = row[tag_end + 1 .. cell_close];

            if (std.mem.indexOf(u8, html_cell, "tel:")) |at| {
                const start = at + 4;
                var stop = start;
                while (stop < html_cell.len) : (stop += 1) {
                    const c = html_cell[stop];
                    if (c == '"' or c == '\'' or c == '<' or c == '>' or c == ')' or c == '&' or std.ascii.isWhitespace(c)) break;
                }
                cells[count] = std.mem.trim(u8, html_cell[start..stop], " \t\r\n");
            } else {
                cells[count] = stripTags(html_cell, &cell_bufs[count]);
            }
            count += 1;
            q = cell_close + closing.len;
        }

        var number_index: ?usize = null;
        for (cells[0..count], 0..) |cell, i| {
            if (plausibleNumber(cell)) {
                number_index = i;
                break;
            }
        }
        const num_i = number_index orelse continue;
        var name: []const u8 = "";
        for (cells[0..count], 0..) |cell, i| {
            if (i == num_i or cell.len == 0) continue;
            name = cell;
            break;
        }
        try appendEntry(allocator, out, name, cells[num_i]);
    }
}

fn indexOfCellOpen(haystack: []const u8, from: usize) ?usize {
    var i = from;
    while (i + 3 <= haystack.len) : (i += 1) {
        if (haystack[i] != '<') continue;
        const is_cell = std.mem.startsWith(u8, haystack[i..], "<td") or
            std.mem.startsWith(u8, haystack[i..], "<th");
        if (!is_cell) continue;
        const after = i + 3;
        if (after >= haystack.len) return null;
        const c = haystack[after];
        if (c == '>' or c == ' ' or c == '\t' or c == '\r' or c == '\n') return i;
    }
    return null;
}

fn stripTags(input: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    var last_space = true;
    while (i < input.len) {
        if (input[i] == '<') {
            const gt = std.mem.indexOfScalarPos(u8, input, i, '>') orelse break;
            i = gt + 1;
            continue;
        }
        if (input[i] == '&') {
            if (entityAt(input[i..])) |entity| {
                for (entity.bytes) |b| {
                    if (n < buf.len) {
                        buf[n] = b;
                        n += 1;
                    }
                }
                last_space = false;
                i += entity.len;
                continue;
            }
        }
        const c = input[i];
        i += 1;
        if (std.ascii.isWhitespace(c)) {
            if (last_space or n == 0) continue;
            last_space = true;
            if (n < buf.len) {
                buf[n] = ' ';
                n += 1;
            }
            continue;
        }
        last_space = false;
        if (n < buf.len) {
            buf[n] = c;
            n += 1;
        }
    }
    return std.mem.trim(u8, buf[0..n], " ");
}

const Entity = struct { bytes: []const u8, len: usize };

fn entityAt(text: []const u8) ?Entity {
    const entities = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "&amp;", .value = "&" },
        .{ .name = "&lt;", .value = "<" },
        .{ .name = "&gt;", .value = ">" },
        .{ .name = "&quot;", .value = "\"" },
        .{ .name = "&#39;", .value = "'" },
        .{ .name = "&apos;", .value = "'" },
        .{ .name = "&nbsp;", .value = " " },
    };
    for (entities) |e| {
        if (std.mem.startsWith(u8, text, e.name)) return .{ .bytes = e.value, .len = e.name.len };
    }
    return null;
}

// --- delimited text ---------------------------------------------------------

fn parseLines(allocator: std.mem.Allocator, out: *std.ArrayList(Entry), text: []const u8) !void {
    var name_col: ?usize = null;
    var num_col: ?usize = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        // "Alice <101>"
        if (std.mem.indexOfScalar(u8, line, '<')) |lt| {
            if (std.mem.indexOfScalarPos(u8, line, lt, '>')) |gt| {
                const number = std.mem.trim(u8, line[lt + 1 .. gt], " \t");
                if (plausibleNumber(number)) {
                    try appendEntry(allocator, out, line[0..lt], number);
                    continue;
                }
            }
        }

        const delim = detectDelimiter(line) orelse continue;

        var fields: [6][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, line, delim);
        while (it.next()) |field| {
            if (count == fields.len) {
                count = fields.len + 1;
                break;
            }
            fields[count] = std.mem.trim(u8, field, " \t\"'");
            count += 1;
        }
        if (count == 0 or count > fields.len) continue;

        if (name_col == null and isHeader(fields[0..count])) {
            var i: usize = 0;
            while (i < count) : (i += 1) {
                if (std.ascii.eqlIgnoreCase(fields[i], "name")) name_col = i;
                if (isNumberHeader(fields[i])) num_col = i;
            }
            continue;
        }

        // Use the header columns only while they hold a real number; mixed
        // exports ("103,Charlie") fall through to the positional heuristic.
        if (name_col) |nc| {
            if (num_col) |xc| {
                if (nc < count and xc < count and plausibleNumber(fields[xc])) {
                    try appendEntry(allocator, out, fields[nc], fields[xc]);
                    continue;
                }
            }
        }

        if (count < 2) continue;
        if (!plausibleNumber(fields[0]) and plausibleNumber(fields[1])) {
            try appendEntry(allocator, out, fields[0], fields[1]);
        } else if (plausibleNumber(fields[0]) and !plausibleNumber(fields[1])) {
            try appendEntry(allocator, out, fields[1], fields[0]);
        } else if (plausibleNumber(fields[1])) {
            try appendEntry(allocator, out, fields[0], fields[1]);
        }
    }
}

fn detectDelimiter(line: []const u8) ?u8 {
    const candidates = [_]u8{ ',', '\t', ';', '|' };
    var best: ?usize = null;
    var found: ?u8 = null;
    for (candidates) |c| {
        if (std.mem.indexOfScalar(u8, line, c)) |at| {
            if (best == null or at < best.?) {
                best = at;
                found = c;
            }
        }
    }
    return found;
}

fn isHeader(fields: []const []const u8) bool {
    if (fields.len == 0) return false;
    var has_name = false;
    var has_number = false;
    for (fields) |f| {
        if (std.ascii.eqlIgnoreCase(f, "name")) has_name = true;
        if (isNumberHeader(f)) has_number = true;
    }
    return has_name and has_number;
}

fn isNumberHeader(field: []const u8) bool {
    const headers = [_][]const u8{ "number", "phone", "telephone", "tel", "extension", "ext", "msisdn", "sip" };
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(field, h)) return true;
    }
    return false;
}

// --- shared helpers ---------------------------------------------------------

fn appendEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(Entry),
    name_raw: []const u8,
    number_raw: []const u8,
) !void {
    const number = std.mem.trim(u8, number_raw, " \t\r\n\"'");
    if (!plausibleNumber(number)) return;

    var name = std.mem.trim(u8, name_raw, " \t\r\n\"'");
    if (std.mem.indexOfAny(u8, name, "\r\n") != null) {
        name = std.mem.trim(u8, name[0..std.mem.indexOfAny(u8, name, "\r\n").?], " \t");
    }

    const number_copy = try allocator.dupe(u8, number);
    errdefer allocator.free(number_copy);
    const name_copy = try allocator.dupe(u8, if (name.len == 0) number else name);
    errdefer allocator.free(name_copy);
    try out.append(.{ .name = name_copy, .number = number_copy });
}

/// True when `s` looks like something that can be dialled, not a person's name.
fn plausibleNumber(s: []const u8) bool {
    if (s.len == 0 or s.len > 96) return false;
    if (std.ascii.startsWithIgnoreCase(s, "sip:") or
        std.ascii.startsWithIgnoreCase(s, "sips:") or
        std.ascii.startsWithIgnoreCase(s, "tel:"))
    {
        return s.len > 4 and std.mem.indexOfAny(u8, s[4..], " \t\r\n") == null;
    }
    var digits: usize = 0;
    for (s) |c| {
        if (std.ascii.isDigit(c)) {
            digits += 1;
            continue;
        }
        switch (c) {
            '+', '-', ' ', '(', ')', '.', '#', '*', '/' => {},
            else => return false,
        }
    }
    return digits > 0;
}

// --- cached book ------------------------------------------------------------

pub const Book = struct {
    allocator: std.mem.Allocator,
    dir: []u8,
    entries: std.ArrayList(Entry),

    pub fn init(allocator: std.mem.Allocator, dir_setting: []const u8) !Book {
        const dir = try util.expandHome(allocator, dir_setting);
        errdefer allocator.free(dir);
        try util.ensureDir(dir);

        var book = Book{
            .allocator = allocator,
            .dir = dir,
            .entries = std.ArrayList(Entry).init(allocator),
        };
        errdefer book.deinit();
        try book.load();
        return book;
    }

    pub fn deinit(self: *Book) void {
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.deinit();
        self.allocator.free(self.dir);
        self.* = undefined;
    }

    fn path(self: *Book) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/contacts.jsonl", .{self.dir});
    }

    pub fn count(self: *const Book) usize {
        return self.entries.items.len;
    }

    pub fn load(self: *Book) !void {
        const p = try self.path();
        defer self.allocator.free(p);

        const data = util.readFileAlloc(self.allocator, p, 8 << 20) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer self.allocator.free(data);

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch continue;
            defer parsed.deinit();
            const obj = switch (parsed.value) {
                .object => |o| o,
                else => continue,
            };
            const name = stringField(obj, "name") orelse continue;
            const number = stringField(obj, "number") orelse continue;
            try appendEntry(self.allocator, &self.entries, name, number);
        }
        try dedupeByNumber(self.allocator, &self.entries);
    }

    pub fn save(self: *Book) !void {
        const p = try self.path();
        defer self.allocator.free(p);

        var buf = std.ArrayList(u8).init(self.allocator);
        defer buf.deinit();
        const w = buf.writer();
        for (self.entries.items) |e| {
            try std.json.stringify(.{ .name = e.name, .number = e.number }, .{}, w);
            try w.writeByte('\n');
        }
        try util.writeFileAtomic(p, buf.items);
    }

    /// Replace the cached book with `list`, taking ownership of its entries.
    pub fn replace(self: *Book, list: []Entry) void {
        self.entries.ensureTotalCapacity(list.len) catch |e| {
            for (list) |*entry| entry.deinit(self.allocator);
            util.warn("could not store contacts: {s}", .{@errorName(e)});
            return;
        };
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.entries.appendSliceAssumeCapacity(list);
    }

    /// Save one contact from a frontend: an entry on the same number is
    /// renamed in place, so saving the same person twice does not add a second
    /// line. An empty name falls back to the number, as a parsed entry does.
    pub fn upsert(self: *Book, name: []const u8, number: []const u8) !void {
        const clean_number = std.mem.trim(u8, number, " \t\r\n");
        const clean_name = std.mem.trim(u8, name, " \t\r\n");

        for (self.entries.items) |*entry| {
            if (!sameDigits(entry.number, clean_number)) continue;
            const fresh = try self.allocator.dupe(u8, if (clean_name.len == 0) clean_number else clean_name);
            self.allocator.free(entry.name);
            entry.name = fresh;
            return;
        }
        try appendEntry(self.allocator, &self.entries, clean_name, clean_number);
    }

    /// Look a name up: exact match first, then prefix, then substring.
    /// The entry that owns `number`, comparing digits only, so `055 123-4567`
    /// and `0551234567` are the same line. Used to label a thread with the name
    /// the cached book knows instead of the bare number.
    pub fn findByNumber(self: *const Book, number: []const u8) ?*const Entry {
        if (number.len == 0) return null;
        for (self.entries.items) |*e| if (sameDigits(e.number, number)) return e;
        return null;
    }

    pub fn find(self: *const Book, query: []const u8) ?*const Entry {
        const q = std.mem.trim(u8, query, " \t");
        if (q.len == 0) return null;

        for (self.entries.items) |*e| if (std.ascii.eqlIgnoreCase(e.name, q)) return e;
        for (self.entries.items) |*e| if (std.ascii.startsWithIgnoreCase(e.name, q)) return e;
        for (self.entries.items) |*e| if (indexOfIgnoreCase(e.name, q) != null) return e;
        for (self.entries.items) |*e| if (std.mem.eql(u8, e.number, q)) return e;
        return null;
    }
};

/// True when both strings carry the same digit sequence, whatever separators
/// or `+`/`tel:` decoration surrounds them.
fn sameDigits(a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    while (true) {
        while (ia < a.len and !std.ascii.isDigit(a[ia])) ia += 1;
        while (ib < b.len and !std.ascii.isDigit(b[ib])) ib += 1;
        if (ia == a.len or ib == b.len) return ia == a.len and ib == b.len;
        if (a[ia] != b[ib]) return false;
        ia += 1;
        ib += 1;
    }
}

/// Case-insensitive substring test used by `contacts find`.
pub fn nameMatches(name: []const u8, query: []const u8) bool {
    return indexOfIgnoreCase(name, query) != null;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

// --- tests ------------------------------------------------------------------

test "json phone books in several shapes" {
    const allocator = std.testing.allocator;
    const body =
        \\{"contacts":[
        \\  {"display_name":"Alice Smith","number":"101"},
        \\  {"name":"Bob Jones","numbers":["102","103"]},
        \\  {"name":"Carol","phones":[{"type":"home","value":"+1 555 0100"}]},
        \\  {"label":"Reception","value":"0"}
        \\]}
    ;
    const entries = try parse(allocator, body);
    defer {
        for (entries) |*e| e.deinit(allocator);
        allocator.free(entries);
    }

    try std.testing.expectEqual(@as(usize, 5), entries.len);
    try std.testing.expectEqualStrings("Alice Smith", entries[0].name);
    try std.testing.expectEqualStrings("101", entries[0].number);
    try std.testing.expectEqualStrings("Bob Jones", entries[1].name);
    try std.testing.expectEqualStrings("103", entries[2].number);
    try std.testing.expectEqualStrings("Carol", entries[3].name);
    try std.testing.expectEqualStrings("+1 555 0100", entries[3].number);
    try std.testing.expectEqualStrings("Reception", entries[4].name);
    try std.testing.expectEqualStrings("0", entries[4].number);
}

test "html tel links and table rows" {
    const allocator = std.testing.allocator;
    const body =
        \\<html><body><ul>
        \\  <li><a href="tel:101">Alice &amp; Co</a></li>
        \\  <li><a href="tel:102">Bob</a></li>
        \\</ul>
        \\<table>
        \\  <tr><td>Charlie</td><td>103</td></tr>
        \\  <tr><td>Delta</td><td>+1 555 0199</td></tr>
        \\</table>
        \\</body></html>
    ;
    const entries = try parse(allocator, body);
    defer {
        for (entries) |*e| e.deinit(allocator);
        allocator.free(entries);
    }

    try std.testing.expectEqual(@as(usize, 4), entries.len);
    try std.testing.expectEqualStrings("Alice & Co", entries[0].name);
    try std.testing.expectEqualStrings("103", entries[2].number);
    try std.testing.expectEqualStrings("Charlie", entries[2].name);
    try std.testing.expectEqualStrings("+1 555 0199", entries[3].number);
}

test "csv, tsv and name-angle forms" {
    const allocator = std.testing.allocator;
    const body =
        \\# exported contacts
        \\Name,Number
        \\Alice,101
        \\Bob,102
        \\103,Charlie
        \\Dave <104>
        \\"Eve",105
    ;
    const entries = try parse(allocator, body);
    defer {
        for (entries) |*e| e.deinit(allocator);
        allocator.free(entries);
    }

    try std.testing.expectEqual(@as(usize, 5), entries.len);
    try std.testing.expectEqualStrings("Alice", entries[0].name);
    try std.testing.expectEqualStrings("Charlie", entries[2].name);
    try std.testing.expectEqualStrings("Dave", entries[3].name);
    try std.testing.expectEqualStrings("104", entries[3].number);
    try std.testing.expectEqualStrings("Eve", entries[4].name);
}

test "names are not mistaken for numbers" {
    try std.testing.expect(plausibleNumber("102"));
    try std.testing.expect(plausibleNumber("*97"));
    try std.testing.expect(plausibleNumber("+1 (555) 010-0"));
    try std.testing.expect(plausibleNumber("sip:102@10.0.0.145"));
    try std.testing.expect(!plausibleNumber("Alice"));
    try std.testing.expect(!plausibleNumber("ext 102"));
    try std.testing.expect(!plausibleNumber(""));
}

test "a number finds its contact whatever the punctuation" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/contacts-number";
    std.fs.cwd().deleteTree(dir) catch {};

    var book = try Book.init(allocator, dir);
    defer {
        book.deinit();
        std.fs.cwd().deleteTree(dir) catch {};
    }

    const entries = try parse(allocator,
        \\[{"name":"Carol","number":"+1 (555) 010-0199"},{"name":"Alice","number":"101"}]
    );
    book.replace(entries);
    allocator.free(entries);

    try std.testing.expectEqualStrings("Carol", book.findByNumber("+15550100199").?.name);
    try std.testing.expectEqualStrings("Alice", book.findByNumber("101").?.name);
    try std.testing.expect(book.findByNumber("999") == null);
    try std.testing.expect(book.findByNumber("") == null);
}

test "cache round trip and lookup" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/contacts";
    std.fs.cwd().deleteTree(dir) catch {};

    const body =
        \\[{"name":"Alice Smith","number":"101"},{"name":"Bob","number":"102"}]
    ;
    var book = try Book.init(allocator, dir);
    defer {
        book.deinit();
        std.fs.cwd().deleteTree(dir) catch {};
    }

    const entries = try parse(allocator, body);
    book.replace(entries);
    allocator.free(entries);
    try book.save();

    var again = try Book.init(allocator, dir);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 2), again.count());
    try std.testing.expectEqualStrings("101", again.find("alice").?.number);
    try std.testing.expectEqualStrings("102", again.find("BOB").?.number);
    try std.testing.expectEqualStrings("102", again.find("o").?.number);
    try std.testing.expect(again.find("nobody") == null);
}

test "a number listed twice is kept once, first line wins" {
    const allocator = std.testing.allocator;
    const entries = try parse(allocator,
        \\[{"name":"Ada (work)","number":"101"},{"name":"Ada (home)","number":"101"},{"name":"Ada","number":"102"}]
    );
    defer {
        for (entries) |*e| e.deinit(allocator);
        allocator.free(entries);
    }

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("Ada (work)", entries[0].name);
    try std.testing.expectEqualStrings("102", entries[1].number);
}
