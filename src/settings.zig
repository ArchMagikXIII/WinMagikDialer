//! The panel's Setup tab sees the configuration as one flat JSON object and
//! sends it back edited. This module turns a loaded config into that object,
//! applies an edited object back onto it, and rewrites the config file.
//!
//! Keys are the dotted TOML names (`server.host`, `audio.codec`, ...). Everything
//! the dialer uses except `server.domain` is exposed; keys this program does not
//! know, and comments, are not preserved by a save.

const std = @import("std");
const config = @import("config.zig");
const util = @import("util.zig");

pub const Error = error{ InvalidSettings, OutOfMemory };

pub const Config = config.Config;

/// Every editable setting, in the order the panel lists them.
pub const keys = [_][]const u8{
    "server.host",            "server.port",                "server.transport",
    "server.register",        "server.tls_verify",          "server.outbound_proxy",
    "server.local_ip",        "server.local_port",          "server.expiry",
    "server.keepalive_secs",  "account.username",           "account.auth_id",
    "account.password",       "account.display_name",       "account.number",
    "account.caller_id",      "audio.enabled",              "audio.capture",
    "audio.playback",         "audio.codec",                "audio.capture_device",
    "audio.playback_device",  "audio.record",               "audio.srtp",
    "video.enabled",          "video.source",               "video.device",
    "video.width",            "video.height",               "video.fps",
    "video.display",          "ai.enabled",                 "ai.base_url",
    "ai.api_key",             "ai.model",                   "ai.transcribe_model",
    "ai.transcribe_cmd",      "ai.transcribe_timeout_secs", "ai.split_turns",
    "ai.language",            "ai.max_tokens",              "ai.auto_summarize",
    "dial.auto_answer",       "dial.ring_timeout_secs",     "dial.strip_prefix",
    "dial.dial_prefix",       "dial.ringback",              "dial.ringback_on_secs",
    "dial.ringback_off_secs", "dial.ringtone",              "contacts.url",
    "contacts.tls_verify",    "storage.dir",
};

/// The config as one JSON object, no surrounding envelope.
pub fn toJson(allocator: std.mem.Allocator, cfg: *const Config) ![]u8 {
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();

    var out = Json{ .w = buf.writer() };
    try out.open();
    try out.str("server.host", cfg.server.host);
    try out.num("server.port", cfg.server.port);
    try out.str("server.transport", cfg.server.transport);
    try out.flag("server.register", cfg.server.register);
    try out.flag("server.tls_verify", cfg.server.tls_verify);
    try out.str("server.outbound_proxy", cfg.server.outbound_proxy);
    try out.str("server.local_ip", cfg.server.local_ip);
    try out.num("server.local_port", cfg.server.local_port);
    try out.num("server.expiry", cfg.server.expiry);
    try out.num("server.keepalive_secs", cfg.server.keepalive_secs);
    try out.str("account.username", cfg.account.username);
    try out.str("account.auth_id", cfg.account.auth_id);
    try out.str("account.password", cfg.account.password);
    try out.str("account.display_name", cfg.account.display_name);
    try out.str("account.number", cfg.account.number);
    try out.str("account.caller_id", cfg.account.caller_id);
    try out.flag("audio.enabled", cfg.audio.enabled);
    try out.flag("audio.capture", cfg.audio.capture);
    try out.flag("audio.playback", cfg.audio.playback);
    try out.str("audio.codec", cfg.audio.codec);
    try out.str("audio.capture_device", cfg.audio.capture_device);
    try out.str("audio.playback_device", cfg.audio.playback_device);
    try out.flag("audio.record", cfg.audio.record);
    try out.flag("audio.srtp", cfg.audio.srtp);
    try out.flag("video.enabled", cfg.video.enabled);
    try out.str("video.source", cfg.video.source);
    try out.str("video.device", cfg.video.device);
    try out.num("video.width", cfg.video.width);
    try out.num("video.height", cfg.video.height);
    try out.num("video.fps", cfg.video.fps);
    try out.flag("video.display", cfg.video.display);
    try out.flag("ai.enabled", cfg.ai.enabled);
    try out.str("ai.base_url", cfg.ai.base_url);
    try out.str("ai.api_key", cfg.ai.api_key);
    try out.str("ai.model", cfg.ai.model);
    try out.str("ai.transcribe_model", cfg.ai.transcribe_model);
    try out.str("ai.transcribe_cmd", cfg.ai.transcribe_cmd);
    try out.num("ai.transcribe_timeout_secs", cfg.ai.transcribe_timeout_secs);
    try out.flag("ai.split_turns", cfg.ai.split_turns);
    try out.str("ai.language", cfg.ai.language);
    try out.num("ai.max_tokens", cfg.ai.max_tokens);
    try out.flag("ai.auto_summarize", cfg.ai.auto_summarize);
    try out.flag("dial.auto_answer", cfg.dial.auto_answer);
    try out.num("dial.ring_timeout_secs", cfg.dial.ring_timeout_secs);
    try out.str("dial.strip_prefix", cfg.dial.strip_prefix);
    try out.str("dial.dial_prefix", cfg.dial.dial_prefix);
    try out.flag("dial.ringback", cfg.dial.ringback);
    try out.num("dial.ringback_on_secs", cfg.dial.ringback_on_secs);
    try out.num("dial.ringback_off_secs", cfg.dial.ringback_off_secs);
    try out.flag("dial.ringtone", cfg.dial.ringtone);
    try out.str("contacts.url", cfg.contacts.url);
    try out.flag("contacts.tls_verify", cfg.contacts.tls_verify);
    try out.str("storage.dir", cfg.storage.dir);
    try out.end();
    return buf.toOwnedSlice();
}

/// Apply an edited JSON object onto `cfg`. Values are copied into `arena`, so
/// `cfg` borrows them and nothing has to be freed individually. A missing key
/// keeps its current value; a value of the wrong type, an out-of-range port or
/// an unknown transport/codec rejects the whole object so a save never writes
/// a config the dialer cannot start with.
pub fn apply(cfg: *Config, arena: std.mem.Allocator, text: []const u8) Error!void {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, text, .{}) catch
        return error.InvalidSettings;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidSettings,
    };

    var next = cfg.*;
    if (try str(arena, obj, "server.host")) |v| next.server.host = v;
    if (try num(obj, "server.port")) |v| next.server.port = try port(v);
    if (try str(arena, obj, "server.transport")) |v| next.server.transport = try choice(v, &transport_names);
    if (try flag(obj, "server.register")) |v| next.server.register = v;
    if (try flag(obj, "server.tls_verify")) |v| next.server.tls_verify = v;
    if (try str(arena, obj, "server.outbound_proxy")) |v| next.server.outbound_proxy = v;
    if (try str(arena, obj, "server.local_ip")) |v| next.server.local_ip = v;
    if (try num(obj, "server.local_port")) |v| next.server.local_port = try port(v);
    if (try num(obj, "server.expiry")) |v| next.server.expiry = try count(v);
    if (try num(obj, "server.keepalive_secs")) |v| next.server.keepalive_secs = try count(v);
    if (try str(arena, obj, "account.username")) |v| next.account.username = v;
    if (try str(arena, obj, "account.auth_id")) |v| next.account.auth_id = v;
    if (try str(arena, obj, "account.password")) |v| next.account.password = v;
    if (try str(arena, obj, "account.display_name")) |v| next.account.display_name = v;
    if (try str(arena, obj, "account.number")) |v| next.account.number = v;
    if (try str(arena, obj, "account.caller_id")) |v| next.account.caller_id = v;
    if (try flag(obj, "audio.enabled")) |v| next.audio.enabled = v;
    if (try flag(obj, "audio.capture")) |v| next.audio.capture = v;
    if (try flag(obj, "audio.playback")) |v| next.audio.playback = v;
    if (try str(arena, obj, "audio.codec")) |v| next.audio.codec = try choice(v, &codec_names);
    if (try str(arena, obj, "audio.capture_device")) |v| next.audio.capture_device = v;
    if (try str(arena, obj, "audio.playback_device")) |v| next.audio.playback_device = v;
    if (try flag(obj, "audio.record")) |v| next.audio.record = v;
    if (try flag(obj, "audio.srtp")) |v| next.audio.srtp = v;
    if (try flag(obj, "video.enabled")) |v| next.video.enabled = v;
    if (try str(arena, obj, "video.source")) |v| next.video.source = try choice(v, &video_sources);
    if (try str(arena, obj, "video.device")) |v| next.video.device = v;
    if (try num(obj, "video.width")) |v| next.video.width = try positive(v);
    if (try num(obj, "video.height")) |v| next.video.height = try positive(v);
    if (try num(obj, "video.fps")) |v| next.video.fps = try positive(v);
    if (try flag(obj, "video.display")) |v| next.video.display = v;
    if (try flag(obj, "ai.enabled")) |v| next.ai.enabled = v;
    if (try str(arena, obj, "ai.base_url")) |v| next.ai.base_url = v;
    if (try str(arena, obj, "ai.api_key")) |v| next.ai.api_key = v;
    if (try str(arena, obj, "ai.model")) |v| next.ai.model = v;
    if (try str(arena, obj, "ai.transcribe_model")) |v| next.ai.transcribe_model = v;
    if (try str(arena, obj, "ai.transcribe_cmd")) |v| next.ai.transcribe_cmd = v;
    if (try num(obj, "ai.transcribe_timeout_secs")) |v| next.ai.transcribe_timeout_secs = try count(v);
    if (try flag(obj, "ai.split_turns")) |v| next.ai.split_turns = v;
    if (try str(arena, obj, "ai.language")) |v| next.ai.language = v;
    if (try num(obj, "ai.max_tokens")) |v| next.ai.max_tokens = try count(v);
    if (try flag(obj, "ai.auto_summarize")) |v| next.ai.auto_summarize = v;
    if (try flag(obj, "dial.auto_answer")) |v| next.dial.auto_answer = v;
    if (try num(obj, "dial.ring_timeout_secs")) |v| next.dial.ring_timeout_secs = try count(v);
    if (try str(arena, obj, "dial.strip_prefix")) |v| next.dial.strip_prefix = v;
    if (try str(arena, obj, "dial.dial_prefix")) |v| next.dial.dial_prefix = v;
    if (try flag(obj, "dial.ringback")) |v| next.dial.ringback = v;
    if (try num(obj, "dial.ringback_on_secs")) |v| next.dial.ringback_on_secs = try count(v);
    if (try num(obj, "dial.ringback_off_secs")) |v| next.dial.ringback_off_secs = try count(v);
    if (try flag(obj, "dial.ringtone")) |v| next.dial.ringtone = v;
    if (try str(arena, obj, "contacts.url")) |v| next.contacts.url = v;
    if (try flag(obj, "contacts.tls_verify")) |v| next.contacts.tls_verify = v;
    if (try str(arena, obj, "storage.dir")) |v| next.storage.dir = v;

    if (next.storage.dir.len == 0) next.storage.dir = "~/.local/share/voipdialer";
    cfg.* = next;
}

const transport_names = [_][]const u8{ "udp", "tcp", "tls" };
const codec_names = [_][]const u8{ "ulaw", "alaw", "g722", "opus" };
const video_sources = [_][]const u8{ "testsrc", "v4l2", "x11grab", "pipewire" };

fn port(value: i64) Error!u16 {
    if (value < 0 or value > 65535) return error.InvalidSettings;
    return @intCast(value);
}

fn count(value: i64) Error!u32 {
    if (value < 0 or value > std.math.maxInt(u32)) return error.InvalidSettings;
    return @intCast(value);
}

/// Frame dimensions and rates: zero would make the capture command fail.
fn positive(value: i64) Error!u32 {
    if (value <= 0 or value > 100000) return error.InvalidSettings;
    return @intCast(value);
}

fn choice(value: []const u8, allowed: []const []const u8) Error![]const u8 {
    for (allowed) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return name;
    }
    return error.InvalidSettings;
}

fn str(arena: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) Error!?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| try arena.dupe(u8, s),
        else => error.InvalidSettings,
    };
}

/// Numbers may arrive as numbers or as text: the panel's fields are strings.
fn num(obj: std.json.ObjectMap, key: []const u8) Error!?i64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .string => |s| std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t"), 10) catch
            return error.InvalidSettings,
        else => error.InvalidSettings,
    };
}

fn flag(obj: std.json.ObjectMap, key: []const u8) Error!?bool {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .bool => |b| b,
        .string => |s| if (std.ascii.eqlIgnoreCase(s, "true"))
            true
        else if (std.ascii.eqlIgnoreCase(s, "false"))
            false
        else
            error.InvalidSettings,
        else => error.InvalidSettings,
    };
}

/// Write the whole config back to `cfg.path`. Comments and keys this program
/// does not know are not preserved; the panel warns about that instead of
/// pretending an edited file keeps its hand-written notes.
pub fn save(cfg: *const Config) !void {
    var buf = std.ArrayList(u8).init(cfg.allocator);
    defer buf.deinit();
    const w = buf.writer();

    try w.writeAll(
        \\# voipdialer configuration, rewritten by the panel's Setup tab.
        \\# Everything the dialer uses is here; `voipdialer init` writes a
        \\# commented template if you want the annotations back.
        \\
    );

    try w.writeAll("\n[server]\n");
    try keyString(w, "host", cfg.server.host);
    try w.print("port = {d}\n", .{cfg.server.port});
    try keyString(w, "domain", cfg.server.domain);
    try keyString(w, "transport", cfg.server.transport);
    try w.print("tls_verify = {s}\n", .{boolText(cfg.server.tls_verify)});
    try keyString(w, "outbound_proxy", cfg.server.outbound_proxy);
    try keyString(w, "local_ip", cfg.server.local_ip);
    try w.print("local_port = {d}\n", .{cfg.server.local_port});
    try w.print("register = {s}\n", .{boolText(cfg.server.register)});
    try w.print("expiry = {d}\n", .{cfg.server.expiry});
    try w.print("keepalive_secs = {d}\n", .{cfg.server.keepalive_secs});

    try w.writeAll("\n[account]\n");
    try keyString(w, "username", cfg.account.username);
    try keyString(w, "auth_id", cfg.account.auth_id);
    try keyString(w, "password", cfg.account.password);
    try keyString(w, "display_name", cfg.account.display_name);
    try keyString(w, "number", cfg.account.number);
    try keyString(w, "caller_id", cfg.account.caller_id);

    try w.writeAll("\n[audio]\n");
    try w.print("enabled = {s}\n", .{boolText(cfg.audio.enabled)});
    try w.print("capture = {s}\n", .{boolText(cfg.audio.capture)});
    try w.print("playback = {s}\n", .{boolText(cfg.audio.playback)});
    try keyString(w, "capture_device", cfg.audio.capture_device);
    try keyString(w, "playback_device", cfg.audio.playback_device);
    try keyString(w, "codec", cfg.audio.codec);
    try w.print("record = {s}\n", .{boolText(cfg.audio.record)});
    try w.print("srtp = {s}\n", .{boolText(cfg.audio.srtp)});

    try w.writeAll("\n[video]\n");
    try w.print("enabled = {s}\n", .{boolText(cfg.video.enabled)});
    try keyString(w, "source", cfg.video.source);
    try keyString(w, "device", cfg.video.device);
    try w.print("width = {d}\n", .{cfg.video.width});
    try w.print("height = {d}\n", .{cfg.video.height});
    try w.print("fps = {d}\n", .{cfg.video.fps});
    try w.print("display = {s}\n", .{boolText(cfg.video.display)});

    try w.writeAll("\n[ai]\n");
    try w.print("enabled = {s}\n", .{boolText(cfg.ai.enabled)});
    try keyString(w, "base_url", cfg.ai.base_url);
    try keyString(w, "api_key", cfg.ai.api_key);
    try keyString(w, "model", cfg.ai.model);
    try keyString(w, "transcribe_model", cfg.ai.transcribe_model);
    try keyString(w, "transcribe_cmd", cfg.ai.transcribe_cmd);
    try w.print("transcribe_timeout_secs = {d}\n", .{cfg.ai.transcribe_timeout_secs});
    try w.print("split_turns = {s}\n", .{boolText(cfg.ai.split_turns)});
    try keyString(w, "language", cfg.ai.language);
    try w.print("max_tokens = {d}\n", .{cfg.ai.max_tokens});
    try w.print("auto_summarize = {s}\n", .{boolText(cfg.ai.auto_summarize)});

    try w.writeAll("\n[dial]\n");
    try w.print("auto_answer = {s}\n", .{boolText(cfg.dial.auto_answer)});
    try w.print("ring_timeout_secs = {d}\n", .{cfg.dial.ring_timeout_secs});
    try keyString(w, "strip_prefix", cfg.dial.strip_prefix);
    try keyString(w, "dial_prefix", cfg.dial.dial_prefix);
    try w.print("ringback = {s}\n", .{boolText(cfg.dial.ringback)});
    try w.print("ringback_on_secs = {d}\n", .{cfg.dial.ringback_on_secs});
    try w.print("ringback_off_secs = {d}\n", .{cfg.dial.ringback_off_secs});
    try w.print("ringtone = {s}\n", .{boolText(cfg.dial.ringtone)});

    try w.writeAll("\n[contacts]\n");
    try keyString(w, "url", cfg.contacts.url);
    try w.print("tls_verify = {s}\n", .{boolText(cfg.contacts.tls_verify)});

    try w.writeAll("\n[storage]\n");
    try keyString(w, "dir", cfg.storage.dir);

    try util.writeFileAtomic(cfg.path, buf.items);
}

fn boolText(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn keyString(w: anytype, key: []const u8, value: []const u8) !void {
    try w.print("{s} = ", .{key});
    try tomlString(w, value);
    try w.writeByte('\n');
}

fn tomlString(w: anytype, value: []const u8) !void {
    try w.writeByte('"');
    for (value) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => {
            if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c);
        },
    };
    try w.writeByte('"');
}

const Json = struct {
    w: std.ArrayList(u8).Writer,
    first: bool = true,

    fn open(self: *Json) !void {
        try self.w.writeByte('{');
    }

    fn begin(self: *Json, key: []const u8) !void {
        if (!self.first) try self.w.writeByte(',');
        self.first = false;
        try writeJsonString(self.w, key);
        try self.w.writeByte(':');
    }

    fn str(self: *Json, key: []const u8, value: []const u8) !void {
        try self.begin(key);
        try writeJsonString(self.w, value);
    }

    fn num(self: *Json, key: []const u8, value: anytype) !void {
        try self.begin(key);
        try self.w.print("{d}", .{value});
    }

    fn flag(self: *Json, key: []const u8, value: bool) !void {
        try self.begin(key);
        try self.w.writeAll(boolText(value));
    }

    fn end(self: *Json) !void {
        try self.w.writeByte('}');
    }
};

fn writeJsonString(w: anytype, value: []const u8) !void {
    try w.writeByte('"');
    for (value) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => {
            if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c);
        },
    };
    try w.writeByte('"');
}

test "settings round-trip through json and back to a file" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/settings";
    util.ensureDir(dir) catch {};
    const path = dir ++ "/round-trip.toml";
    defer std.fs.cwd().deleteTree(dir) catch {};

    var cfg = Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, path),
    };
    defer cfg.deinit();
    cfg.server.host = "pbx.example.com";
    cfg.server.port = 5070;
    cfg.server.transport = "tls";
    cfg.account.username = "1001";
    cfg.account.password = "s3cret";
    cfg.account.caller_id = "3527821543";
    cfg.audio.codec = "g722";
    cfg.audio.srtp = true;
    cfg.video.source = "v4l2";
    cfg.video.width = 1280;
    cfg.ai.enabled = true;
    cfg.ai.model = "gpt-4o";
    cfg.ai.transcribe_cmd = "sh -c \"printf hi\" -f {wav}";
    cfg.ai.transcribe_timeout_secs = 42;
    cfg.dial.ringback = false;
    cfg.dial.ringback_on_secs = 1;
    cfg.dial.ringback_off_secs = 3;
    cfg.dial.ringtone = false;
    cfg.storage.dir = "/tmp/voipdialer-test";

    const json = try toJson(allocator, &cfg);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"server.host\":\"pbx.example.com\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"audio.srtp\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"video.source\":\"v4l2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ai.model\":\"gpt-4o\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ai.transcribe_cmd\":\"sh -c") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ai.transcribe_timeout_secs\":42") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"account.caller_id\":\"3527821543\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dial.ringback\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dial.ringback_off_secs\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dial.ringtone\":false") != null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var edited = Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, path),
    };
    defer edited.deinit();
    try apply(&edited, arena.allocator(), json);
    try std.testing.expectEqualStrings("pbx.example.com", edited.server.host);
    try std.testing.expectEqual(@as(u16, 5070), edited.server.port);
    try std.testing.expectEqualStrings("tls", edited.server.transport);
    try std.testing.expect(edited.audio.srtp);
    try std.testing.expectEqualStrings("v4l2", edited.video.source);
    try std.testing.expectEqual(@as(u32, 1280), edited.video.width);
    try std.testing.expect(edited.ai.enabled);
    try std.testing.expectEqualStrings("gpt-4o", edited.ai.model);
    try std.testing.expectEqualStrings("sh -c \"printf hi\" -f {wav}", edited.ai.transcribe_cmd);
    try std.testing.expectEqual(@as(u32, 42), edited.ai.transcribe_timeout_secs);
    try std.testing.expect(!edited.dial.ringback);
    try std.testing.expectEqual(@as(u32, 1), edited.dial.ringback_on_secs);
    try std.testing.expectEqual(@as(u32, 3), edited.dial.ringback_off_secs);
    try std.testing.expect(!edited.dial.ringtone);
    try std.testing.expectEqualStrings("/tmp/voipdialer-test", edited.storage.dir);
    try std.testing.expectEqualStrings("3527821543", edited.account.caller_id);

    try save(&edited);
    var reloaded = try config.load(allocator, path);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("pbx.example.com", reloaded.server.host);
    try std.testing.expectEqual(@as(u16, 5070), reloaded.server.port);
    try std.testing.expectEqualStrings("g722", reloaded.audio.codec);
    try std.testing.expect(reloaded.audio.srtp);
    try std.testing.expectEqualStrings("v4l2", reloaded.video.source);
    try std.testing.expectEqual(@as(u32, 1280), reloaded.video.width);
    try std.testing.expect(reloaded.ai.enabled);
    try std.testing.expectEqualStrings("gpt-4o", reloaded.ai.model);
    try std.testing.expectEqualStrings("sh -c \"printf hi\" -f {wav}", reloaded.ai.transcribe_cmd);
    try std.testing.expectEqual(@as(u32, 42), reloaded.ai.transcribe_timeout_secs);
    try std.testing.expect(!reloaded.dial.ringback);
    try std.testing.expectEqual(@as(u32, 1), reloaded.dial.ringback_on_secs);
    try std.testing.expectEqual(@as(u32, 3), reloaded.dial.ringback_off_secs);
    try std.testing.expect(!reloaded.dial.ringtone);
    try std.testing.expectEqualStrings("/tmp/voipdialer-test", reloaded.storage.dir);
    try std.testing.expectEqualStrings("3527821543", reloaded.account.caller_id);
    try std.testing.expectEqualStrings("3527821543", reloaded.callerId());
}

test "settings reject values the dialer cannot start with" {
    const allocator = std.testing.allocator;
    var cfg = Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.server.port = 5060;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "{\"server.transport\":\"sctp\"}"));
    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "{\"server.port\":70000}"));
    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "{\"audio.codec\":\"mp3\"}"));
    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "{\"audio.enabled\":\"maybe\"}"));
    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "{\"video.source\":\"webcam\"}"));
    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "{\"video.width\":0}"));
    try std.testing.expectError(error.InvalidSettings, apply(&cfg, arena.allocator(), "not json"));
    // Nothing was half-applied.
    try std.testing.expectEqual(@as(u16, 5060), cfg.server.port);

    // Text numbers and mixed case choices are accepted.
    try apply(&cfg, arena.allocator(), "{\"server.port\":\"5080\",\"server.transport\":\"TCP\",\"audio.enabled\":\"false\"}");
    try std.testing.expectEqual(@as(u16, 5080), cfg.server.port);
    try std.testing.expectEqualStrings("tcp", cfg.server.transport);
    try std.testing.expect(!cfg.audio.enabled);
}
