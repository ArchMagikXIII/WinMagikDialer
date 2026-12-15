//! Typed configuration loaded from a TOML file.

const std = @import("std");
const toml = @import("toml.zig");
const transport = @import("transport.zig");
const util = @import("util.zig");

pub const Config = struct {
    allocator: std.mem.Allocator,
    table: toml.Table,
    path: []u8,

    server: Server = .{},
    account: Account = .{},
    audio: Audio = .{},
    video: Video = .{},
    ai: Ai = .{},
    dial: Dial = .{},
    contacts: Contacts = .{},
    storage: Storage = .{},

    pub const Server = struct {
        host: []const u8 = "",
        port: u16 = 5060,
        /// SIP domain used in URIs; defaults to `host` when empty.
        domain: []const u8 = "",
        transport: []const u8 = "udp",
        /// Verify the TLS certificate (set false for self-signed PBX certs).
        tls_verify: bool = true,
        outbound_proxy: []const u8 = "",
        local_ip: []const u8 = "",
        local_port: u16 = 0,
        register: bool = true,
        expiry: u32 = 300,
        keepalive_secs: u32 = 30,
    };

    pub const Account = struct {
        username: []const u8 = "",
        auth_id: []const u8 = "",
        password: []const u8 = "",
        display_name: []const u8 = "",
        /// The AOR used in From/Contact of REGISTER; usually the extension.
        number: []const u8 = "",
        /// Number presented on outbound calls and texts. Empty keeps `number`.
        /// Registration and the Contact URI always stay on `localNumber()`, so
        /// an extension can register while its calls show the trunk's DID.
        caller_id: []const u8 = "",
    };

    pub const Audio = struct {
        enabled: bool = true,
        capture: bool = true,
        playback: bool = true,
        capture_device: []const u8 = "",
        playback_device: []const u8 = "",
        codec: []const u8 = "ulaw",
        record: bool = true,
        /// Encrypt media with SRTP (SDES key exchange in SDP).
        srtp: bool = false,
    };

    pub const Video = struct {
        enabled: bool = false,
        /// testsrc | v4l2 | x11grab | pipewire
        source: []const u8 = "testsrc",
        device: []const u8 = "",
        width: u32 = 640,
        height: u32 = 480,
        fps: u32 = 15,
        display: bool = true,
    };

    pub const Ai = struct {
        enabled: bool = false,
        base_url: []const u8 = "https://api.openai.com/v1",
        api_key: []const u8 = "",
        model: []const u8 = "gpt-4o-mini",
        transcribe_model: []const u8 = "whisper-1",
        /// Local transcriber to run instead of the API, e.g.
        /// `whisper-cli -m model.bin -f {wav}`. Empty means use the API.
        transcribe_cmd: []const u8 = "",
        /// Seconds a local transcriber may run before it is stopped; 0 waits
        /// forever. Generous on purpose: it bounds a wedged process, it does
        /// not race a slow model.
        transcribe_timeout_secs: u32 = 900,
        /// Cut each side at its own silences and transcribe every utterance, so
        /// a transcript follows the turns. Off by default: each turn is one
        /// transcriber run, which costs about a second per utterance.
        split_turns: bool = false,
        language: []const u8 = "en",
        max_tokens: u32 = 400,
        auto_summarize: bool = true,
    };

    pub const Dial = struct {
        auto_answer: bool = false,
        ring_timeout_secs: u32 = 45,
        /// Digits to strip from the front before dialling (e.g. "0").
        strip_prefix: []const u8 = "",
        /// Prepended to every dialled number (e.g. "9").
        dial_prefix: []const u8 = "",
        /// Play a local ringback while an outgoing call rings. The far end's
        /// `180 Ringing` carries no audio and a PBX often sends no early
        /// media, so without this a call is silent until it is answered.
        ringback: bool = true,
        ringback_on_secs: u32 = 2,
        ringback_off_secs: u32 = 4,
        /// Play a ring tone for an incoming call until it is answered or
        /// declined. Off leaves the phone silent and the panel to show it.
        ringtone: bool = true,
    };

    pub const Storage = struct {
        dir: []const u8 = "~/.local/share/voipdialer",
    };

    pub const Contacts = struct {
        /// Phone-book URL on the PBX or provider (http or https).
        url: []const u8 = "",
        /// Verify the TLS certificate; set false for a self-signed PBX UI.
        tls_verify: bool = true,
    };

    pub fn deinit(self: *Config) void {
        self.allocator.free(self.path);
        self.table.deinit();
        self.* = undefined;
    }

    pub fn sipDomain(self: *const Config) []const u8 {
        return if (self.server.domain.len > 0) self.server.domain else self.server.host;
    }

    pub fn authUser(self: *const Config) []const u8 {
        return if (self.account.auth_id.len > 0) self.account.auth_id else self.account.username;
    }

    pub fn localNumber(self: *const Config) []const u8 {
        if (self.account.number.len > 0) return self.account.number;
        if (self.account.username.len > 0) return self.account.username;
        return self.account.auth_id;
    }

    /// The number a call or text says it is from. A PBX routes and registers
    /// us by `localNumber()` (the extension), but presents whatever is in the
    /// From of an outbound request as the caller ID, so that is where the
    /// public number belongs.
    pub fn callerId(self: *const Config) []const u8 {
        if (self.account.caller_id.len > 0) return self.account.caller_id;
        return self.localNumber();
    }

    pub fn outboundProxy(self: *const Config) ?[]const u8 {
        return if (self.server.outbound_proxy.len > 0) self.server.outbound_proxy else null;
    }

    pub const Target = struct { host: []const u8, port: u16 };

    /// Where signalling is actually sent: the outbound proxy when it is set,
    /// otherwise the SIP server. URIs and the SIP domain keep using
    /// `sipDomain()` either way.
    pub fn signallingTarget(self: *const Config) Target {
        if (self.outboundProxy()) |proxy| {
            if (parseHostPort(proxy, sipPort(self))) |target| return target;
        }
        return .{ .host = self.server.host, .port = sipPort(self) };
    }

    /// Apply dial-prefix/strip rules to a user-entered number.
    pub fn formatDialTarget(self: *const Config, allocator: std.mem.Allocator, input: []const u8) ![]u8 {
        var number = util.normalizeNumber(input);
        if (self.dial.strip_prefix.len > 0 and std.mem.startsWith(u8, number, self.dial.strip_prefix)) {
            number = number[self.dial.strip_prefix.len..];
        }
        if (self.dial.dial_prefix.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ self.dial.dial_prefix, number });
        }
        return allocator.dupe(u8, number);
    }
};

pub const LoadError = error{
    ConfigNotFound,
    InvalidConfig,
    OutOfMemory,
};

/// Locate the config file: explicit path, $VOIPDIALER_CONFIG, ./dialer.toml,
/// then the per-user default (`~/.config/voipdialer/dialer.toml`, or
/// `%APPDATA%/voipdialer/dialer.toml` on Windows).
pub fn findConfigPath(allocator: std.mem.Allocator, explicit: ?[]const u8) ![]u8 {
    if (explicit) |p| {
        const expanded = try util.expandHome(allocator, p);
        std.fs.cwd().access(expanded, .{}) catch {
            allocator.free(expanded);
            return error.ConfigNotFound;
        };
        return expanded;
    }
    if (util.envVar(allocator, "VOIPDIALER_CONFIG")) |env_path| {
        const expanded = try util.expandHome(allocator, env_path);
        std.fs.cwd().access(expanded, .{}) catch {
            allocator.free(expanded);
            return error.ConfigNotFound;
        };
        return expanded;
    }
    if (std.fs.cwd().access("dialer.toml", .{})) |_| {
        return allocator.dupe(u8, "dialer.toml");
    } else |_| {}

    const path = try util.defaultConfigPath(allocator);
    std.fs.cwd().access(path, .{}) catch {
        allocator.free(path);
        return error.ConfigNotFound;
    };
    return path;
}

pub fn load(allocator: std.mem.Allocator, explicit_path: ?[]const u8) !Config {
    const path = try findConfigPath(allocator, explicit_path);
    errdefer allocator.free(path);

    const text = util.readFileAlloc(allocator, path, 1 << 20) catch |e| switch (e) {
        error.FileNotFound => return error.ConfigNotFound,
        else => return e,
    };
    defer allocator.free(text);

    var table = toml.parse(allocator, text) catch {
        util.err("could not parse {s}", .{path});
        return error.InvalidConfig;
    };
    errdefer table.deinit();

    var cfg = Config{
        .allocator = allocator,
        .table = table,
        .path = path,
    };

    const t = &cfg.table;
    cfg.server = .{
        .host = t.getString("server.host", ""),
        .port = clampU16(t.getInt("server.port", 5060)),
        .domain = t.getString("server.domain", ""),
        .transport = t.getString("server.transport", "udp"),
        .tls_verify = t.getBool("server.tls_verify", true),
        .outbound_proxy = t.getString("server.outbound_proxy", ""),
        .local_ip = t.getString("server.local_ip", ""),
        .local_port = clampU16(t.getInt("server.local_port", 0)),
        .register = t.getBool("server.register", true),
        .expiry = clampU32(t.getInt("server.expiry", 300)),
        .keepalive_secs = clampU32(t.getInt("server.keepalive_secs", 30)),
    };
    cfg.account = .{
        .username = t.getString("account.username", ""),
        .auth_id = t.getString("account.auth_id", ""),
        .password = t.getString("account.password", ""),
        .display_name = t.getString("account.display_name", t.getString("account.username", "")),
        .number = t.getString("account.number", ""),
        .caller_id = t.getString("account.caller_id", ""),
    };
    cfg.audio = .{
        .enabled = t.getBool("audio.enabled", true),
        .capture = t.getBool("audio.capture", true),
        .playback = t.getBool("audio.playback", true),
        .capture_device = t.getString("audio.capture_device", ""),
        .playback_device = t.getString("audio.playback_device", ""),
        .codec = t.getString("audio.codec", "ulaw"),
        .record = t.getBool("audio.record", true),
        .srtp = t.getBool("audio.srtp", false),
    };
    cfg.video = .{
        .enabled = t.getBool("video.enabled", false),
        .source = t.getString("video.source", "testsrc"),
        .device = t.getString("video.device", ""),
        .width = clampU32(t.getInt("video.width", 640)),
        .height = clampU32(t.getInt("video.height", 480)),
        .fps = clampU32(t.getInt("video.fps", 15)),
        .display = t.getBool("video.display", true),
    };
    cfg.ai = .{
        .enabled = t.getBool("ai.enabled", false),
        .base_url = t.getString("ai.base_url", "https://api.openai.com/v1"),
        .api_key = t.getString("ai.api_key", ""),
        .model = t.getString("ai.model", "gpt-4o-mini"),
        .transcribe_model = t.getString("ai.transcribe_model", "whisper-1"),
        .transcribe_cmd = t.getString("ai.transcribe_cmd", ""),
        .transcribe_timeout_secs = clampU32(t.getInt("ai.transcribe_timeout_secs", 900)),
        .split_turns = t.getBool("ai.split_turns", false),
        .language = t.getString("ai.language", "en"),
        .max_tokens = clampU32(t.getInt("ai.max_tokens", 400)),
        .auto_summarize = t.getBool("ai.auto_summarize", true),
    };
    cfg.dial = .{
        .auto_answer = t.getBool("dial.auto_answer", false),
        .ring_timeout_secs = clampU32(t.getInt("dial.ring_timeout_secs", 45)),
        .strip_prefix = t.getString("dial.strip_prefix", ""),
        .dial_prefix = t.getString("dial.dial_prefix", ""),
        .ringback = t.getBool("dial.ringback", true),
        .ringback_on_secs = clampU32(t.getInt("dial.ringback_on_secs", 2)),
        .ringback_off_secs = clampU32(t.getInt("dial.ringback_off_secs", 4)),
        .ringtone = t.getBool("dial.ringtone", true),
    };
    cfg.contacts = .{
        .url = t.getString("contacts.url", ""),
        .tls_verify = t.getBool("contacts.tls_verify", true),
    };
    cfg.storage = .{ .dir = t.getString("storage.dir", "~/.local/share/voipdialer") };

    return cfg;
}

/// SIP port for the configured transport. TLS defaults to 5061.
pub fn sipPort(cfg: *const Config) u16 {
    if (std.ascii.eqlIgnoreCase(cfg.server.transport, "tls") and cfg.server.port == 5060) return 5061;
    return cfg.server.port;
}

/// Split a proxy address (`host`, `host:port`, `sip:host:port`, `[v6]:port`)
/// into a host and a port, falling back to `default_port`.
fn parseHostPort(value: []const u8, default_port: u16) ?Config.Target {
    var rest = std.mem.trim(u8, value, " \t");
    if (std.mem.startsWith(u8, rest, "sips:")) {
        rest = rest[5..];
    } else if (std.mem.startsWith(u8, rest, "sip:")) {
        rest = rest[4..];
    }
    if (std.mem.indexOfAny(u8, rest, ";?")) |end| rest = rest[0..end];
    if (rest.len == 0) return null;

    if (rest[0] == '[') {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
        const host = rest[1..close];
        if (host.len == 0) return null;
        const tail = rest[close + 1 ..];
        if (tail.len == 0) return .{ .host = host, .port = default_port };
        if (tail[0] != ':') return null;
        const port = std.fmt.parseInt(u16, tail[1..], 10) catch return null;
        if (port == 0) return null;
        return .{ .host = host, .port = port };
    }

    // One colon is host:port; a bare IPv6 literal has several and no port.
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |at| {
        if (std.mem.indexOfScalar(u8, rest, ':').? == at) {
            const host = rest[0..at];
            const port = std.fmt.parseInt(u16, rest[at + 1 ..], 10) catch return null;
            if (host.len == 0 or port == 0) return null;
            return .{ .host = host, .port = port };
        }
    }
    return .{ .host = rest, .port = default_port };
}

/// Codec selected in the config, defaulting to G.711 mu-law.
pub fn codecKind(cfg: *const Config) @import("codec.zig").Kind {
    const kind = @import("codec.zig").Kind.fromName(cfg.audio.codec) orelse return .pcmu;
    // A codec whose runtime library is missing falls back to mu-law, which
    // every SIP endpoint understands. `doctor` reports the misconfiguration.
    if (!kind.available()) return .pcmu;
    return kind;
}

/// Describe the configured codec for `doctor`.
pub fn codecStatus(cfg: *const Config) struct { kind: @import("codec.zig").Kind, available: bool } {
    const kind = codecKind(cfg);
    return .{ .kind = kind, .available = kind.available() };
}

fn clampU16(v: i64) u16 {
    if (v <= 0) return 0;
    if (v > 65535) return 65535;
    return @intCast(v);
}

fn clampU32(v: i64) u32 {
    if (v <= 0) return 0;
    if (v > std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(v);
}

/// Problems with the configuration, in human-readable form.
pub fn problems(cfg: *const Config, list: *std.ArrayList([]const u8)) !void {
    if (cfg.server.host.len == 0) try Add(list, cfg.allocator, "server.host is not set", .{});
    if (cfg.account.username.len == 0) try Add(list, cfg.allocator, "account.username is not set", .{});
    if (transport.Kind.fromName(cfg.server.transport) == null) {
        try Add(list, cfg.allocator, "server.transport = '{s}' is not supported (use udp, tcp or tls)", .{cfg.server.transport});
    }
    // A local transcriber needs no key: only the summary half does.
    if (cfg.ai.enabled and cfg.ai.api_key.len == 0 and cfg.ai.transcribe_cmd.len == 0) {
        try Add(list, cfg.allocator, "ai.enabled is true but ai.api_key is empty", .{});
    }
    if (cfg.video.enabled and !cfg.audio.enabled) {
        try Add(list, cfg.allocator, "video.enabled requires audio.enabled (SDP needs an audio stream)", .{});
    }
    if (cfg.server.outbound_proxy.len > 0 and parseHostPort(cfg.server.outbound_proxy, sipPort(cfg)) == null) {
        try Add(list, cfg.allocator, "server.outbound_proxy = '{s}' is not valid (use host or host:port)", .{cfg.server.outbound_proxy});
    }
}

fn Add(list: *std.ArrayList([]const u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(allocator, fmt, args);
    errdefer allocator.free(s);
    try list.append(s);
}

test "load a config file from disk" {
    const allocator = std.testing.allocator;
    const dir = "zig-cache-test/config";
    util.ensureDir(dir) catch {};
    // std.testing allocator cannot be used with page-allocator helpers; write directly.
    const path = "zig-cache-test/config/dialer-test.toml";
    {
        const f = try std.fs.cwd().createFile(path, .{});
        defer f.close();
        try f.writeAll(
            \\[server]
            \\host = "pbx.example.com"
            \\port = 5070
            \\[account]
            \\username = "1001"
            \\password = "secret"
            \\number = "102"
            \\caller_id = "3527821543"
            \\[ai]
            \\enabled = true
            \\api_key = "sk-test"
            \\
        );
    }
    defer std.fs.cwd().deleteTree(dir) catch {};

    var cfg = try load(allocator, path);
    defer cfg.deinit();

    try std.testing.expectEqualStrings("pbx.example.com", cfg.server.host);
    try std.testing.expectEqual(@as(u16, 5070), cfg.server.port);
    try std.testing.expectEqualStrings("1001", cfg.account.username);
    try std.testing.expectEqualStrings("102", cfg.localNumber());
    try std.testing.expectEqualStrings("3527821543", cfg.callerId());
    // Without a caller id the presented number stays the account's own.
    var fallback = cfg;
    fallback.account.caller_id = "";
    try std.testing.expectEqualStrings("102", fallback.callerId());
    try std.testing.expect(cfg.ai.enabled);
    try std.testing.expectEqualStrings("pbx.example.com", cfg.sipDomain());
    try std.testing.expectEqualStrings("1001", cfg.authUser());
}

test "dial target formatting" {
    const allocator = std.testing.allocator;
    var cfg = Config{
        .allocator = allocator,
        .table = toml.Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.dial.dial_prefix = "9";
    cfg.dial.strip_prefix = "0";

    const target = try cfg.formatDialTarget(allocator, " 0555-1234 ");
    defer allocator.free(target);
    try std.testing.expectEqualStrings("9555-1234", target);
}

test "outbound proxy is the signalling target" {
    const allocator = std.testing.allocator;
    var cfg = Config{
        .allocator = allocator,
        .table = toml.Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.server.host = "pbx.example.com";

    // Without a proxy, requests go straight to the server.
    try std.testing.expectEqualStrings("pbx.example.com", cfg.signallingTarget().host);
    try std.testing.expectEqual(@as(u16, 5060), cfg.signallingTarget().port);

    cfg.server.outbound_proxy = "192.0.2.10:5070";
    try std.testing.expectEqualStrings("192.0.2.10", cfg.signallingTarget().host);
    try std.testing.expectEqual(@as(u16, 5070), cfg.signallingTarget().port);

    // Scheme prefixes are accepted and a missing port takes the transport's.
    cfg.server.outbound_proxy = "sip:proxy.example.com";
    try std.testing.expectEqualStrings("proxy.example.com", cfg.signallingTarget().host);
    try std.testing.expectEqual(@as(u16, 5060), cfg.signallingTarget().port);

    cfg.server.transport = "tls";
    try std.testing.expectEqual(@as(u16, 5061), cfg.signallingTarget().port);

    cfg.server.outbound_proxy = "[2001:db8::1]:5080";
    try std.testing.expectEqualStrings("2001:db8::1", cfg.signallingTarget().host);
    try std.testing.expectEqual(@as(u16, 5080), cfg.signallingTarget().port);

    // A malformed proxy falls back to the server rather than guessing; doctor
    // reports the bad value through problems().
    cfg.server.outbound_proxy = "proxy:notaport";
    try std.testing.expectEqualStrings("pbx.example.com", cfg.signallingTarget().host);
    var list = std.ArrayList([]const u8).init(allocator);
    defer {
        for (list.items) |p| allocator.free(p);
        list.deinit();
    }
    try problems(&cfg, &list);
    var found = false;
    for (list.items) |p| {
        if (std.mem.indexOf(u8, p, "outbound_proxy") != null) found = true;
    }
    try std.testing.expect(found);
}

test "feature codes reach the PBX untouched" {
    const allocator = std.testing.allocator;
    var cfg = Config{
        .allocator = allocator,
        .table = toml.Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();

    // Voicemail (*97) and other star codes must not be rewritten.
    const target = try cfg.formatDialTarget(allocator, "*97");
    defer allocator.free(target);
    try std.testing.expectEqualStrings("*97", target);
}
