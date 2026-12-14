//! Local persistence: call history and text messages, stored as JSON lines
//! under the configured data directory.

const std = @import("std");
const util = @import("util.zig");

pub const CallRecord = struct {
    id: []u8,
    direction: []u8, // "in" | "out"
    peer: []u8,
    started_ms: i64 = 0,
    duration_s: u32 = 0,
    status: []u8, // answered | missed | failed | cancelled | declined
    recording: []u8 = &.{},
    transcript: []u8 = &.{},
    summary: []u8 = &.{},

    pub fn deinit(self: *CallRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.direction);
        allocator.free(self.peer);
        allocator.free(self.status);
        if (self.recording.len > 0) allocator.free(self.recording);
        if (self.transcript.len > 0) allocator.free(self.transcript);
        if (self.summary.len > 0) allocator.free(self.summary);
    }
};

pub const MessageRecord = struct {
    id: []u8,
    direction: []u8, // "in" | "out"
    peer: []u8,
    body: []u8,
    ts_ms: i64 = 0,
    read: bool = false,

    pub fn deinit(self: *MessageRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.direction);
        allocator.free(self.peer);
        allocator.free(self.body);
    }
};

/// One row per conversation, for listings that only need the counts and the
/// last line. `peers()` followed by `messagesWith()` per peer walked the whole
/// message list once per conversation and copied every body to show one; this
/// counts in a single backward pass and copies only the last body. A query
/// matches against the body and narrows the counts and the line shown, so a
/// filtered list says what was found rather than the thread's latest words.
pub const ThreadSummary = struct {
    peer: []u8,
    count: usize,
    unread: usize,
    last_body: []u8,
    last_ms: i64,

    pub fn deinit(self: *ThreadSummary, allocator: std.mem.Allocator) void {
        allocator.free(self.peer);
        allocator.free(self.last_body);
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    dir: []u8,
    calls: std.ArrayList(CallRecord),
    messages: std.ArrayList(MessageRecord),
    mutex: std.Thread.Mutex = .{},

    pub fn init(allocator: std.mem.Allocator, dir_setting: []const u8) !Store {
        const expanded = try util.expandHome(allocator, dir_setting);
        errdefer allocator.free(expanded);
        try util.ensureDir(expanded);

        var store = Store{
            .allocator = allocator,
            .dir = expanded,
            .calls = std.ArrayList(CallRecord).init(allocator),
            .messages = std.ArrayList(MessageRecord).init(allocator),
        };
        errdefer store.deinit();
        try store.loadFile("calls.jsonl", loadCall);
        try store.loadFile("messages.jsonl", loadMessage);
        return store;
    }

    pub fn deinit(self: *Store) void {
        for (self.calls.items) |*rec| rec.deinit(self.allocator);
        self.calls.deinit();
        for (self.messages.items) |*rec| rec.deinit(self.allocator);
        self.messages.deinit();
        self.allocator.free(self.dir);
        self.* = undefined;
    }

    fn pathFor(self: *Store, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.dir, name });
    }

    fn loadFile(self: *Store, comptime name: []const u8, comptime loader: fn (*Store, []const u8) anyerror!void) !void {
        const path = try self.pathFor(self.allocator, name);
        defer self.allocator.free(path);

        const data = util.readFileAlloc(self.allocator, path, 32 << 20) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return e,
        };
        defer self.allocator.free(data);

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            loader(self, trimmed) catch |e| {
                util.warn("skipping unreadable {s} entry: {s}", .{ name, @errorName(e) });
            };
        }
    }

    fn loadCall(self: *Store, line: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidRecord,
        };

        var rec = CallRecord{
            .id = try dupField(self.allocator, obj, "id", ""),
            .direction = try dupField(self.allocator, obj, "direction", "out"),
            .peer = try dupField(self.allocator, obj, "peer", ""),
            .started_ms = intField(obj, "started_ms", 0),
            .duration_s = @intCast(@max(@as(i64, 0), intField(obj, "duration_s", 0))),
            .status = try dupField(self.allocator, obj, "status", "failed"),
            .recording = try dupField(self.allocator, obj, "recording", ""),
            .transcript = try dupField(self.allocator, obj, "transcript", ""),
            .summary = try dupField(self.allocator, obj, "summary", ""),
        };
        errdefer rec.deinit(self.allocator);
        try self.calls.append(rec);
    }

    fn loadMessage(self: *Store, line: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidRecord,
        };

        var rec = MessageRecord{
            .id = try dupField(self.allocator, obj, "id", ""),
            .direction = try dupField(self.allocator, obj, "direction", "in"),
            .peer = try dupField(self.allocator, obj, "peer", ""),
            .body = try dupField(self.allocator, obj, "body", ""),
            .ts_ms = intField(obj, "ts_ms", 0),
            .read = boolField(obj, "read", false),
        };
        errdefer rec.deinit(self.allocator);
        try self.messages.append(rec);
    }

    fn makeId(self: *Store, prefix: []const u8) ![]u8 {
        const rand = try util.randomHex(self.allocator, 3);
        defer self.allocator.free(rand);
        return std.fmt.allocPrint(self.allocator, "{s}-{d}-{s}", .{ prefix, util.nowMs(), rand });
    }

    /// Store a call record (takes ownership) and append it to disk.
    pub fn addCall(self: *Store, rec_in: CallRecord) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var rec = rec_in;
        if (rec.id.len == 0) {
            self.allocator.free(rec.id);
            rec.id = try self.makeId("c");
        }
        try self.calls.append(rec);
        self.writeCallsLocked() catch |e| util.warn("could not persist call history: {s}", .{@errorName(e)});
        return self.calls.items[self.calls.items.len - 1].id;
    }

    /// Update an existing call record by id; rewrites the history file.
    pub fn updateCall(self: *Store, id: []const u8, update: struct {
        duration_s: ?u32 = null,
        status: ?[]const u8 = null,
        recording: ?[]const u8 = null,
        transcript: ?[]const u8 = null,
        summary: ?[]const u8 = null,
    }) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.calls.items) |*rec| {
            if (!std.mem.eql(u8, rec.id, id)) continue;
            if (update.duration_s) |v| rec.duration_s = v;
            if (update.status) |v| {
                self.allocator.free(rec.status);
                rec.status = self.allocator.dupe(u8, v) catch return false;
            }
            if (update.recording) |v| {
                if (rec.recording.len > 0) self.allocator.free(rec.recording);
                rec.recording = self.allocator.dupe(u8, v) catch return false;
            }
            if (update.transcript) |v| {
                if (rec.transcript.len > 0) self.allocator.free(rec.transcript);
                rec.transcript = self.allocator.dupe(u8, v) catch return false;
            }
            if (update.summary) |v| {
                if (rec.summary.len > 0) self.allocator.free(rec.summary);
                rec.summary = self.allocator.dupe(u8, v) catch return false;
            }
            self.writeCallsLocked() catch {};
            return true;
        }
        return false;
    }

    pub fn addMessage(self: *Store, rec_in: MessageRecord) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var rec = rec_in;
        if (rec.id.len == 0) {
            self.allocator.free(rec.id);
            rec.id = try self.makeId("m");
        }
        if (rec.ts_ms == 0) rec.ts_ms = util.nowMs();

        try self.messages.append(rec);
        const line = messageJson(self.allocator, self.messages.items[self.messages.items.len - 1]) catch |e| {
            util.warn("could not serialise message: {s}", .{@errorName(e)});
            return self.messages.items[self.messages.items.len - 1].id;
        };
        defer self.allocator.free(line);
        self.appendLocked("messages.jsonl", line) catch |e| {
            util.warn("could not persist message: {s}", .{@errorName(e)});
        };
        return self.messages.items[self.messages.items.len - 1].id;
    }

    /// Mark one conversation read. The GUI shows threads side by side, so
    /// opening a thread must not clear the unread count of the others.
    pub fn markRead(self: *Store, peer: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var changed = false;
        for (self.messages.items) |*rec| {
            if (rec.direction.len > 0 and rec.direction[0] == 'i' and !rec.read and peerMatches(rec.peer, peer)) {
                rec.read = true;
                changed = true;
            }
        }
        if (changed) self.writeMessagesLocked() catch {};
    }

    /// Conversations, newest first. The newest message of each peer decides the
    /// position, and the summary carries the counts and that message's text, so
    /// a listing does not need to copy every body. With a query, only messages
    /// holding every word count, and the newest match decides both the position
    /// and the line a listing prints.
    pub fn threadSummaries(self: *Store, allocator: std.mem.Allocator, query: []const []const u8) ![]ThreadSummary {
        self.mutex.lock();
        defer self.mutex.unlock();

        var index = std.StringHashMap(usize).init(allocator);
        defer index.deinit();
        var list = std.ArrayList(ThreadSummary).init(allocator);
        errdefer {
            for (list.items) |*t| t.deinit(allocator);
            list.deinit();
        }

        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const rec = self.messages.items[i];
            if (query.len > 0 and !messageMatches(rec, query)) continue;
            const unread = rec.direction.len > 0 and rec.direction[0] == 'i' and !rec.read;
            if (index.get(rec.peer)) |at| {
                const summary = &list.items[at];
                summary.count += 1;
                if (unread) summary.unread += 1;
                continue;
            }
            const peer = try allocator.dupe(u8, rec.peer);
            const body = allocator.dupe(u8, rec.body) catch |e| {
                allocator.free(peer);
                return e;
            };
            list.append(.{
                .peer = peer,
                .count = 1,
                .unread = if (unread) 1 else 0,
                .last_body = body,
                .last_ms = rec.ts_ms,
            }) catch |e| {
                allocator.free(peer);
                allocator.free(body);
                return e;
            };
            // The row owns `peer` and `body` now: on a failed insert it has to
            // leave the list again, or the errdefer above would free them twice.
            index.put(peer, list.items.len - 1) catch |e| {
                list.items.len -= 1;
                allocator.free(peer);
                allocator.free(body);
                return e;
            };
        }
        return list.toOwnedSlice();
    }

    pub fn unreadCount(self: *Store) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.messages.items) |rec| {
            if (rec.direction.len > 0 and rec.direction[0] == 'i' and !rec.read) n += 1;
        }
        return n;
    }

    pub fn findCallById(self: *Store, id: []const u8) ?CallRecord {
        for (self.calls.items) |rec| {
            if (std.mem.eql(u8, rec.id, id)) return rec;
        }
        return null;
    }

    pub fn lastCall(self: *Store) ?CallRecord {
        if (self.calls.items.len == 0) return null;
        return self.calls.items[self.calls.items.len - 1];
    }

    /// Messages exchanged with `peer`, oldest first. Caller frees the slice
    /// and each record.
    pub fn messagesWith(self: *Store, peer: []const u8) ![]MessageRecord {
        self.mutex.lock();
        defer self.mutex.unlock();

        var out = std.ArrayList(MessageRecord).init(self.allocator);
        errdefer {
            for (out.items) |*r| r.deinit(self.allocator);
            out.deinit();
        }
        for (self.messages.items) |rec| {
            if (peerMatches(rec.peer, peer)) try out.append(try copyMessage(self.allocator, rec));
        }
        return out.toOwnedSlice();
    }

    /// Every message whose text holds all the words, newest first; `peer`
    /// narrows the search to one conversation. The search looks at what was
    /// written, which is the part of an inbox a peer list cannot show, and it
    /// reads only: a match does not mark the conversation read.
    pub fn searchMessages(
        self: *Store,
        allocator: std.mem.Allocator,
        peer: ?[]const u8,
        words: []const []const u8,
    ) ![]MessageRecord {
        self.mutex.lock();
        defer self.mutex.unlock();

        var out = std.ArrayList(MessageRecord).init(allocator);
        errdefer {
            for (out.items) |*r| r.deinit(allocator);
            out.deinit();
        }
        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const rec = self.messages.items[i];
            if (peer) |p| {
                if (!peerMatches(rec.peer, p)) continue;
            }
            if (!messageMatches(rec, words)) continue;
            try out.append(try copyMessage(allocator, rec));
        }
        return out.toOwnedSlice();
    }

    pub fn messageCount(self: *Store) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.messages.items.len;
    }

    fn writeCallsLocked(self: *Store) !void {
        const path = try self.pathFor(self.allocator, "calls.jsonl");
        defer self.allocator.free(path);

        var buf = std.ArrayList(u8).init(self.allocator);
        defer buf.deinit();
        for (self.calls.items) |rec| {
            const line = try callJson(self.allocator, rec);
            defer self.allocator.free(line);
            try buf.appendSlice(line);
            try buf.append('\n');
        }
        try util.writeFileAtomic(path, buf.items);
    }

    fn writeMessagesLocked(self: *Store) !void {
        const path = try self.pathFor(self.allocator, "messages.jsonl");
        defer self.allocator.free(path);

        var buf = std.ArrayList(u8).init(self.allocator);
        defer buf.deinit();
        for (self.messages.items) |rec| {
            const line = try messageJson(self.allocator, rec);
            defer self.allocator.free(line);
            try buf.appendSlice(line);
            try buf.append('\n');
        }
        try util.writeFileAtomic(path, buf.items);
    }

    fn appendLocked(self: *Store, comptime name: []const u8, line: []const u8) !void {
        const path = try self.pathFor(self.allocator, name);
        defer self.allocator.free(path);

        const file = try std.fs.cwd().createFile(path, .{ .truncate = false });
        defer file.close();
        try file.seekFromEnd(0);
        try file.writeAll(line);
        try file.writeAll("\n");
    }
};

/// A copy the caller owns, as `messagesWith` and `searchMessages` hand out.
fn copyMessage(allocator: std.mem.Allocator, rec: MessageRecord) !MessageRecord {
    const id = try allocator.dupe(u8, rec.id);
    errdefer allocator.free(id);
    const direction = try allocator.dupe(u8, rec.direction);
    errdefer allocator.free(direction);
    const peer = try allocator.dupe(u8, rec.peer);
    errdefer allocator.free(peer);
    const body = try allocator.dupe(u8, rec.body);
    return .{
        .id = id,
        .direction = direction,
        .peer = peer,
        .body = body,
        .ts_ms = rec.ts_ms,
        .read = rec.read,
    };
}

/// Every word has to appear in the message text, case aside. Words are not
/// required to be adjacent: `inbox --find invoice friday` reads naturally.
fn messageMatches(rec: MessageRecord, words: []const []const u8) bool {
    for (words) |word| {
        if (std.ascii.indexOfIgnoreCase(rec.body, word) == null) return false;
    }
    return true;
}

/// Whether a stored message belongs to the conversation asked for. The same
/// number can be spelled several ways - `1001`, `tel:1001`, `1 0 0 1` - so a
/// match on digits alone is a match too, which is what makes a thread open from
/// a number typed with punctuation.
fn peerMatches(stored: []const u8, wanted: []const u8) bool {
    if (std.mem.eql(u8, stored, wanted)) return true;
    if (std.ascii.eqlIgnoreCase(stored, wanted)) return true;
    return sameDigits(stored, wanted);
}

/// True when both strings carry digits and the same sequence of them. Two
/// strings with no digits at all never match on this alone.
fn sameDigits(a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    var digits: usize = 0;
    while (true) {
        while (ia < a.len and !std.ascii.isDigit(a[ia])) ia += 1;
        while (ib < b.len and !std.ascii.isDigit(b[ib])) ib += 1;
        if (ia == a.len and ib == b.len) return digits > 0;
        if (ia == a.len or ib == b.len) return false;
        if (a[ia] != b[ib]) return false;
        digits += 1;
        ia += 1;
        ib += 1;
    }
}

fn objField(obj: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    return obj.get(key);
}

fn dupField(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8, default: []const u8) ![]u8 {
    if (objField(obj, key)) |v| {
        if (v == .string) return allocator.dupe(u8, v.string);
    }
    return allocator.dupe(u8, default);
}

fn intField(obj: std.json.ObjectMap, key: []const u8, default: i64) i64 {
    if (objField(obj, key)) |v| {
        return switch (v) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            .string => |s| std.fmt.parseInt(i64, s, 10) catch default,
            else => default,
        };
    }
    return default;
}

fn boolField(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    if (objField(obj, key)) |v| {
        return switch (v) {
            .bool => |b| b,
            .string => |s| std.ascii.eqlIgnoreCase(s, "true"),
            else => default,
        };
    }
    return default;
}

const CallDto = struct {
    id: []const u8,
    direction: []const u8,
    peer: []const u8,
    started_ms: i64,
    duration_s: u32,
    status: []const u8,
    recording: []const u8,
    transcript: []const u8,
    summary: []const u8,
};

const MessageDto = struct {
    id: []const u8,
    direction: []const u8,
    peer: []const u8,
    body: []const u8,
    ts_ms: i64,
    read: bool,
};

pub fn callJson(allocator: std.mem.Allocator, rec: CallRecord) ![]u8 {
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();
    try std.json.stringify(CallDto{
        .id = rec.id,
        .direction = rec.direction,
        .peer = rec.peer,
        .started_ms = rec.started_ms,
        .duration_s = rec.duration_s,
        .status = rec.status,
        .recording = rec.recording,
        .transcript = rec.transcript,
        .summary = rec.summary,
    }, .{}, buf.writer());
    return buf.toOwnedSlice();
}

pub fn messageJson(allocator: std.mem.Allocator, rec: MessageRecord) ![]u8 {
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();
    try std.json.stringify(MessageDto{
        .id = rec.id,
        .direction = rec.direction,
        .peer = rec.peer,
        .body = rec.body,
        .ts_ms = rec.ts_ms,
        .read = rec.read,
    }, .{}, buf.writer());
    return buf.toOwnedSlice();
}

test "store round trip" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/store";
    std.fs.cwd().deleteTree(dir) catch {};

    var store = try Store.init(allocator, dir);
    const call_id = try allocator.dupe(u8, try store.addCall(.{
        .id = try allocator.dupe(u8, ""),
        .direction = try allocator.dupe(u8, "out"),
        .peer = try allocator.dupe(u8, "5551234"),
        .started_ms = 1000,
        .duration_s = 42,
        .status = try allocator.dupe(u8, "answered"),
        .recording = try allocator.dupe(u8, "/tmp/a.wav"),
        .transcript = try allocator.dupe(u8, "hello"),
        .summary = try allocator.dupe(u8, "a summary"),
    }));
    defer allocator.free(call_id);
    _ = try store.addMessage(.{
        .id = try allocator.dupe(u8, ""),
        .direction = try allocator.dupe(u8, "in"),
        .peer = try allocator.dupe(u8, "5551234"),
        .body = try allocator.dupe(u8, "hi \"there\"\nnow"),
        .ts_ms = 2000,
        .read = false,
    });
    try std.testing.expectEqual(@as(usize, 1), store.unreadCount());
    store.markRead("5551234");
    try std.testing.expectEqual(@as(usize, 0), store.unreadCount());

    const msgs = try store.messagesWith("5551234");
    defer {
        for (msgs) |*m| m.deinit(allocator);
        allocator.free(msgs);
    }
    try std.testing.expectEqual(@as(usize, 1), msgs.len);
    try std.testing.expectEqualStrings("hi \"there\"\nnow", msgs[0].body);
    store.deinit();

    // Reload from disk and confirm everything persisted.
    var again = try Store.init(allocator, dir);
    defer {
        again.deinit();
        std.fs.cwd().deleteTree(dir) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), again.calls.items.len);
    try std.testing.expectEqualStrings(call_id, again.calls.items[0].id);
    try std.testing.expectEqual(@as(u32, 42), again.calls.items[0].duration_s);
    try std.testing.expectEqual(@as(usize, 1), again.messages.items.len);
    try std.testing.expect(again.messages.items[0].read);

    try std.testing.expect(again.updateCall(call_id, .{ .summary = "new summary" }));
    try std.testing.expectEqualStrings("new summary", again.calls.items[0].summary);
}

test "thread summaries are one row per peer, newest first" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/store-threads";
    std.fs.cwd().deleteTree(dir) catch {};

    var store = try Store.init(allocator, dir);
    defer {
        store.deinit();
        std.fs.cwd().deleteTree(dir) catch {};
    }

    const rows = [_]struct {
        peer: []const u8,
        direction: []const u8,
        body: []const u8,
        ts: i64,
        read: bool,
    }{
        .{ .peer = "1001", .direction = "in", .body = "first", .ts = 1000, .read = true },
        .{ .peer = "1002", .direction = "in", .body = "other", .ts = 2000, .read = false },
        .{ .peer = "1001", .direction = "out", .body = "latest", .ts = 3000, .read = true },
    };
    for (rows) |row| {
        _ = try store.addMessage(.{
            .id = try allocator.dupe(u8, ""),
            .direction = try allocator.dupe(u8, row.direction),
            .peer = try allocator.dupe(u8, row.peer),
            .body = try allocator.dupe(u8, row.body),
            .ts_ms = row.ts,
            .read = row.read,
        });
    }

    const threads = try store.threadSummaries(allocator, &.{});
    defer {
        for (threads) |*t| t.deinit(allocator);
        allocator.free(threads);
    }

    try std.testing.expectEqual(@as(usize, 2), threads.len);
    // 1001's newest message is the last one written, so its row comes first and
    // its "last" line is that message, not the thread's first.
    try std.testing.expectEqualStrings("1001", threads[0].peer);
    try std.testing.expectEqual(@as(usize, 2), threads[0].count);
    try std.testing.expectEqual(@as(usize, 0), threads[0].unread);
    try std.testing.expectEqualStrings("latest", threads[0].last_body);
    try std.testing.expectEqual(@as(i64, 3000), threads[0].last_ms);

    try std.testing.expectEqualStrings("1002", threads[1].peer);
    try std.testing.expectEqual(@as(usize, 1), threads[1].count);
    try std.testing.expectEqual(@as(usize, 1), threads[1].unread);
    try std.testing.expectEqualStrings("other", threads[1].last_body);

    // A word only one message holds leaves one thread, counted by matches and
    // showing the line that matched rather than the thread's latest.
    const found = try store.threadSummaries(allocator, &[_][]const u8{"FIRST"});
    defer {
        for (found) |*t| t.deinit(allocator);
        allocator.free(found);
    }
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("1001", found[0].peer);
    try std.testing.expectEqual(@as(usize, 1), found[0].count);
    try std.testing.expectEqualStrings("first", found[0].last_body);

    // The same conversation opens from the number spelled another way, which is
    // how a thread typed as `tel:1001` used to come back empty.
    const spelled = try store.messagesWith("tel:1001");
    defer {
        for (spelled) |*m| m.deinit(allocator);
        allocator.free(spelled);
    }
    try std.testing.expectEqual(@as(usize, 2), spelled.len);
    try std.testing.expectEqualStrings("first", spelled[0].body);
    // A name is not a number: two peers with no digits are different people.
    const nobody = try store.messagesWith("someone");
    defer allocator.free(nobody);
    try std.testing.expectEqual(@as(usize, 0), nobody.len);

    // The message search reads every conversation, newest first, and every word
    // has to be there - not next to each other, just somewhere in the text.
    const all = try store.searchMessages(allocator, null, &[_][]const u8{"LATE"});
    defer {
        for (all) |*m| m.deinit(allocator);
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("latest", all[0].body);

    const none = try store.searchMessages(allocator, null, &[_][]const u8{ "latest", "first" });
    defer allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const one_peer = try store.searchMessages(allocator, "1002", &[_][]const u8{"other"});
    defer {
        for (one_peer) |*m| m.deinit(allocator);
        allocator.free(one_peer);
    }
    try std.testing.expectEqual(@as(usize, 1), one_peer.len);
    try std.testing.expectEqualStrings("1002", one_peer[0].peer);
    // Searching is not reading: the unread message stays unread.
    try std.testing.expectEqual(@as(usize, 1), store.unreadCount());
}

test "markRead clears only one conversation" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/store-markread";
    std.fs.cwd().deleteTree(dir) catch {};

    var store = try Store.init(allocator, dir);
    defer {
        store.deinit();
        std.fs.cwd().deleteTree(dir) catch {};
    }

    for ([_][]const u8{ "1001", "1002" }) |peer| {
        _ = try store.addMessage(.{
            .id = try allocator.dupe(u8, ""),
            .direction = try allocator.dupe(u8, "in"),
            .peer = try allocator.dupe(u8, peer),
            .body = try allocator.dupe(u8, "hello"),
        });
    }
    try std.testing.expectEqual(@as(usize, 2), store.unreadCount());

    store.markRead("1001");
    try std.testing.expectEqual(@as(usize, 1), store.unreadCount());

    const one = try store.messagesWith("1001");
    defer {
        for (one) |*m| m.deinit(allocator);
        allocator.free(one);
    }
    try std.testing.expect(one[0].read);

    const two = try store.messagesWith("1002");
    defer {
        for (two) |*m| m.deinit(allocator);
        allocator.free(two);
    }
    try std.testing.expect(!two[0].read);
}
