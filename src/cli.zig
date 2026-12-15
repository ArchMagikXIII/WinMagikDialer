//! Command line interface and interactive shell.

const std = @import("std");
const builtin = @import("builtin");

const config = @import("config.zig");
const store_mod = @import("store.zig");
const endpoint = @import("endpoint.zig");
const settings = @import("settings.zig");
const devices = @import("devices.zig");
const panel = @import("panel.zig");
const codec = @import("codec.zig");
const ai = @import("ai.zig");
const audio = @import("audio.zig");
const contacts_mod = @import("contacts.zig");
const http = @import("http.zig");
const util = @import("util.zig");
const sip = @import("sip.zig");
const video_mod = @import("video.zig");
const win_audio = @import("win_audio.zig");

const Endpoint = endpoint.Endpoint;
const Store = store_mod.Store;
const Config = config.Config;

const version = "0.2.7";

/// A PBX phone book is one JSON document holding every shared entry. The
/// directory this was tried against is 5.3 MB, which the general 4 MiB
/// response cap refuses, so the contacts fetch gets room for a large one.
const contacts_response_max: usize = 32 << 20;

pub fn run(allocator: std.mem.Allocator) !u8 {
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var config_path: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            index += 1;
            if (index >= args.len) {
                util.err("--config needs a path", .{});
                return 2;
            }
            config_path = args[index];
        } else if (std.mem.eql(u8, arg, "--log-level")) {
            index += 1;
            if (index >= args.len) {
                util.err("--log-level needs a level: debug, info, warn or error", .{});
                return 2;
            }
            util.min_level = util.parseLevel(args[index]) orelse {
                util.err("unknown log level '{s}' (debug, info, warn, error)", .{args[index]});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            util.min_level = .debug;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            util.use_color = false;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try printUsage();
            return 0;
        } else {
            break;
        }
    }

    const command = if (index < args.len) args[index] else "shell";
    const rest = if (index + 1 < args.len) args[index + 1 ..] else &[_][]const u8{};

    if (std.mem.eql(u8, command, "init")) return cmdInit(allocator, config_path, rest);
    if (std.mem.eql(u8, command, "import-microsip")) return cmdImportMicroSip(allocator, config_path, rest);
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version")) {
        std.debug.print("voipdialer {s}\n", .{version});
        return 0;
    }
    if (std.mem.eql(u8, command, "help")) {
        try printUsage();
        return 0;
    }

    var cfg = config.load(allocator, config_path) catch |e| switch (e) {
        error.ConfigNotFound => {
            util.err("no dialer.toml found.", .{});
            std.debug.print(
                \\
                \\Create one with:
                \\  voipdialer init --host pbx.example.com --user 1001 --password secret
                \\
                \\Or copy dialer.toml.example to dialer.toml and fill in your SIP server.
                \\
            , .{});
            return 2;
        },
        error.InvalidConfig => return 2,
        else => return e,
    };

    var store = Store.init(allocator, cfg.storage.dir) catch |e| {
        util.err("cannot open data directory '{s}': {s}", .{ cfg.storage.dir, @errorName(e) });
        return 1;
    };

    if (std.mem.eql(u8, command, "doctor")) return cmdDoctor(allocator, &cfg, &store, rest);
    if (std.mem.eql(u8, command, "audio-test")) return cmdAudioTest(allocator, &cfg, rest);
    if (std.mem.eql(u8, command, "register")) return cmdRegister(allocator, &cfg, &store);
    if (std.mem.eql(u8, command, "daemon")) return cmdDaemon(allocator, &cfg, &store);
    if (std.mem.eql(u8, command, "call") or std.mem.eql(u8, command, "dial")) {
        if (rest.len == 0) {
            util.err("usage: voipdialer call <number|sip:user@domain> [--video]", .{});
            return 2;
        }
        var video = false;
        var target: []const u8 = "";
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "--video")) video = true else target = arg;
        }
        if (target.len == 0) {
            util.err("no target given", .{});
            return 2;
        }
        return cmdCall(allocator, &cfg, &store, target, video);
    }
    if (std.mem.eql(u8, command, "redial")) return cmdRedial(allocator, &cfg, &store);
    if (std.mem.eql(u8, command, "video")) {
        if (rest.len == 0) {
            util.err("usage: voipdialer video <number|sip:user@domain>", .{});
            return 2;
        }
        return cmdCall(allocator, &cfg, &store, rest[0], true);
    }
    if (std.mem.eql(u8, command, "sms") or std.mem.eql(u8, command, "text")) {
        if (rest.len == 0) {
            util.err("usage: voipdialer sms <number> [message]", .{});
            return 2;
        }
        return cmdSms(allocator, &cfg, &store, rest[0], rest[1..]);
    }
    if (std.mem.eql(u8, command, "contacts") or std.mem.eql(u8, command, "phonebook")) {
        return cmdContacts(allocator, &cfg, rest);
    }
    if (std.mem.eql(u8, command, "inbox")) return cmdInbox(allocator, &cfg, &store, rest);
    if (std.mem.eql(u8, command, "calls")) return cmdCalls(allocator, &cfg, &store, rest);
    if (std.mem.eql(u8, command, "transcript")) return cmdTranscript(allocator, &cfg, &store, rest);
    if (std.mem.eql(u8, command, "summarize")) return cmdSummarize(allocator, &cfg, &store, rest);
    if (std.mem.eql(u8, command, "shell")) return cmdShell(allocator, &cfg, &store);
    if (std.mem.eql(u8, command, "ipc")) return cmdIpc(allocator, &cfg, &store);
    if (std.mem.eql(u8, command, "gui")) return cmdGui(allocator, &cfg);
    if (std.mem.eql(u8, command, "panel")) return panel.run(allocator, &cfg);

    util.err("unknown command '{s}'", .{command});
    try printUsage();
    return 2;
}

fn printUsage() !void {
    std.debug.print(
        \\voipdialer {s} - SIP dialer, SMS and AI call summaries
        \\
        \\Usage: voipdialer [--config PATH] [--log-level LEVEL] [-v] <command> [args]
        \\
        \\  --log-level LEVEL     debug, info, warn or error (default: info,
        \\                        -v, which is the same as --log-level debug)
        \\
        \\Commands:
        \\  init [--host H] [--port P] [--user U] [--password P] [--domain D]
        \\                        write a starter dialer.toml
        \\  init --from-microsip [--microsip PATH] [--force]
        \\                        import SIP account from MicroSIP.ini
        \\  import-microsip [--path PATH] [--out dialer.toml] [--force]
        \\                        same as init --from-microsip
        \\  register              register with the SIP server and exit
        \\  daemon                stay registered and take incoming calls headless
        \\                        (what the systemd user unit runs)
        \\  call <target> [--video]
        \\                        place an audio (or video) call
        \\  video <target>        place a video call (needs video.enabled)
        \\  redial                call the peer of the most recent call
        \\  sms <target> [text]   send a SIP text message
        \\  contacts [list]       show the cached phone book
        \\  contacts sync         download it from contacts.url
        \\  contacts add <number> [name]  save a contact here
        \\  contacts find <name>  search the phone book
        \\  inbox [peer] [--find words] [--summarize]
        \\                        read messages; --find searches what was written
        \\  calls [--limit N] [words]
        \\                        call history with summaries; the words filter it
        \\  transcript <id|last>  print the stored transcript of a call
        \\  summarize <id|last>   transcribe + summarize a recorded call
        \\  doctor [--json] [--capture] [--transcribe]
        \\                        check config, tools, codecs, server and AI settings
        \\                        (--json prints the checks on stdout; --capture
        \\                        records a second, --transcribe times a model run)
        \\  audio-test [--seconds N]
        \\                        record from the mic and play a test tone
        \\  shell                 interactive mode (default)
        \\  gui                   open the Quickshell panel, or the VoIP Dialer
        \\                        window on Windows (its only GUI there)
        \\  panel                 serve the panel page; opens a browser off
        \\                        Windows, and waits for the desktop app on it
        \\  ipc                   JSON-lines control channel (used by the panel)
        \\  version | help
        \\
        \\Config: ./dialer.toml, $VOIPDIALER_CONFIG or ~/.config/voipdialer/dialer.toml
        \\
    , .{version});
}

// --- init -------------------------------------------------------------------

fn cmdInit(allocator: std.mem.Allocator, config_path: ?[]const u8, args: []const []const u8) !u8 {
    // `init --from-microsip` imports the SIP account from a MicroSIP.ini.
    for (args) |a| {
        if (std.mem.eql(u8, a, "--from-microsip")) return cmdImportMicroSip(allocator, config_path, args);
    }

    var host: []const u8 = "pbx.example.com";
    var port: u16 = 5060;
    var user: []const u8 = "1001";
    var password: []const u8 = "";
    var domain: []const u8 = "";
    var number: []const u8 = "";
    var force = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--host") and i + 1 < args.len) {
            host = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            port = std.fmt.parseInt(u16, args[i + 1], 10) catch 5060;
            i += 1;
        } else if (std.mem.eql(u8, a, "--user") and i + 1 < args.len) {
            user = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--password") and i + 1 < args.len) {
            password = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--domain") and i + 1 < args.len) {
            domain = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--number") and i + 1 < args.len) {
            number = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else {
            util.warn("ignoring unknown option '{s}'", .{a});
        }
    }
    if (password.len == 0) {
        util.warn("no --password given; edit the generated file before registering", .{});
    }
    if (domain.len == 0) domain = host;
    if (number.len == 0) number = user;

    const out_path = config_path orelse "dialer.toml";
    if (!force) {
        if (std.fs.cwd().access(out_path, .{})) |_| {
            util.err("{s} already exists (use --force to overwrite)", .{out_path});
            return 1;
        } else |_| {}
    }

    const text = try std.fmt.allocPrint(allocator,
        \\# voipdialer configuration
        \\# Works with any standard SIP server: Asterisk/FreePBX, 3CX, Twilio,
        \\# Telnyx, or a hosted XBS/ISP SIP trunk. Fill in your provider details.
        \\
        \\[server]
        \\host = "{s}"
        \\port = {d}
        \\# domain defaults to host when left empty
        \\domain = "{s}"
        \\transport = "udp"        # udp | tcp | tls (tls uses port 5061 by default)
        \\# For TLS, set false only for a PBX with a self-signed certificate
        \\tls_verify = true
        \\# Optional: send everything through an outbound proxy ("host:port")
        \\outbound_proxy = ""
        \\# Leave 0 to pick a free local port
        \\local_port = 0
        \\register = true
        \\expiry = 300
        \\keepalive_secs = 30
        \\
        \\[account]
        \\username = "{s}"
        \\# auth_id defaults to username; set it if your provider uses a separate auth name
        \\auth_id = ""
        \\password = "{s}"
        \\display_name = "{s}"
        \\number = "{s}"
        \\
        \\[audio]
        \\enabled = true
        \\capture = true
        \\playback = true
        \\# PipeWire/Pulse device names, e.g. "alsa_input.usb-..." or leave empty for default
        \\capture_device = ""
        \\playback_device = ""
        \\codec = "ulaw"          # ulaw, alaw, g722 or opus (last two need system libraries)
        \\record = true
        \\
        \\[video]
        \\enabled = false         # experimental; needs ffmpeg and ffplay
        \\source = "testsrc"      # testsrc | v4l2 | x11grab | pipewire
        \\device = ""             # /dev/video0, :0.0, or a pipewire node id
        \\width = 640
        \\height = 480
        \\fps = 15
        \\display = true
        \\
        \\[ai]
        \\enabled = false
        \\base_url = "https://api.openai.com/v1"
        \\api_key = ""
        \\model = "gpt-4o-mini"
        \\transcribe_model = "whisper-1"
        \\# Local transcriber run instead of the API, e.g.
        \\# "whisper-cli -m ggml-base.bin -f {{wav}} -l {{lang}}". Empty = use the API.
        \\transcribe_cmd = ""
        \\# Seconds a local transcriber may run before it is stopped (0 = forever).
        \\transcribe_timeout_secs = 900
        \\language = "en"
        \\max_tokens = 400
        \\auto_summarize = true
        \\
        \\[dial]
        \\auto_answer = false
        \\ring_timeout_secs = 45
        \\strip_prefix = ""
        \\dial_prefix = ""
        \\ringback = true          # local tone while an outgoing call rings
        \\ringback_on_secs = 2
        \\ringback_off_secs = 4
        \\ringtone = true          # local tone for an incoming call
        \\
        \\[contacts]
        \\# Optional phone book; `contacts sync` downloads and caches it.
        \\url = ""
        \\tls_verify = true
        \\
        \\[storage]
        \\dir = "~/.local/share/voipdialer"
        \\
    , .{ host, port, domain, user, password, user, number });

    util.writeFileAtomic(out_path, text) catch |e| {
        util.err("cannot write {s}: {s}", .{ out_path, @errorName(e) });
        return 1;
    };
    util.info("wrote {s}", .{out_path});
    std.debug.print("Next: edit the file, then run `voipdialer doctor` and `voipdialer register`.\n", .{});
    return 0;
}

fn cmdImportMicroSip(allocator: std.mem.Allocator, config_path: ?[]const u8, args: []const []const u8) !u8 {
    var microsip_path: ?[]const u8 = null;
    var out_path: []const u8 = config_path orelse "dialer.toml";
    var force = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--from-microsip")) {
            // optional value: --from-microsip [path]
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "--")) {
                microsip_path = args[i + 1];
                i += 1;
            }
        } else if ((std.mem.eql(u8, a, "--microsip") or std.mem.eql(u8, a, "--path") or std.mem.eql(u8, a, "--in")) and i + 1 < args.len) {
            microsip_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            out_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print(
                \\Usage: voipdialer init --from-microsip [--microsip PATH] [--force]
                \\       voipdialer import-microsip [--path PATH] [--out dialer.toml] [--force]
                \\
                \\Reads a MicroSIP.ini account and writes a voipdialer config.
                \\Default MicroSIP path: %APPDATA%\\MicroSIP\\MicroSIP.ini
                \\
            , .{});
            return 0;
        } else {
            // allow a bare path as first positional for `import-microsip <path>`
            if (microsip_path == null and !std.mem.startsWith(u8, a, "--")) {
                microsip_path = a;
            } else {
                util.warn("ignoring unknown option '{s}'", .{a});
            }
        }
    }

    const ini_path = microsip_path orelse (defaultMicroSipIniPath(allocator) catch {
        util.err("could not find MicroSIP.ini in %APPDATA%\\MicroSIP", .{});
        util.err("pass the file explicitly: voipdialer init --from-microsip --microsip PATH", .{});
        return 1;
    });
    defer if (microsip_path == null) allocator.free(ini_path);

    const raw = util.readFileAlloc(allocator, ini_path, 1 << 20) catch |e| {
        util.err("cannot read MicroSIP config {s}: {s}", .{ ini_path, @errorName(e) });
        if (microsip_path == null) {
            util.err("pass the file explicitly with --microsip PATH", .{});
        }
        return 1;
    };
    defer allocator.free(raw);
    const text = try decodeTextAlloc(allocator, raw);
    defer allocator.free(text);

    var ini = Ini.parse(allocator, text);
    defer ini.deinit();

    const account_id = ini.get("Settings", "accountId", "1");
    const section = try std.fmt.allocPrint(allocator, "Account{s}", .{account_id});
    defer allocator.free(section);

    // MicroSIP fields
    const server_raw = ini.get(section, "server", "");
    const proxy = ini.get(section, "proxy", "");
    const domain_raw = ini.get(section, "domain", "");
    const username = ini.get(section, "username", "");
    const auth_id = ini.get(section, "authID", "");
    const password_raw = ini.get(section, "password", "");
    const display_name = ini.get(section, "displayName", username);
    const transport_raw = ini.get(section, "transport", "udp");
    const reg_refresh = ini.getInt(section, "registerRefresh", 300);
    const keepalive = ini.getInt(section, "keepAlive", 30);
    const srtp_raw = ini.get(section, "SRTP", "");
    const dialing_prefix = ini.get(section, "dialingPrefix", "");
    const contacts_url = ini.get("Settings", "usersDirectory", "");

    const host_port = parseHostPortSimple(if (server_raw.len > 0) server_raw else domain_raw);
    const host = host_port.host;
    const port = host_port.port;
    const domain = if (domain_raw.len > 0) domain_raw else host;

    if (host.len == 0 or username.len == 0) {
        util.err("MicroSIP account {s} in {s} is missing server or username", .{ section, ini_path });
        return 1;
    }

    const transport_name = normalizeTransport(transport_raw);
    const srtp_enabled = std.ascii.eqlIgnoreCase(srtp_raw, "mandatory") or std.ascii.eqlIgnoreCase(srtp_raw, "optional");

    // MicroSIP stores passwords encrypted (a long hex blob). Importing it as-is
    // would be wrong, so we only carry over a value that looks like plaintext.
    const password_is_encrypted = looksEncryptedMicroSipPassword(password_raw);
    const password: []const u8 = if (password_is_encrypted) "" else password_raw;

    if (!force) {
        if (std.fs.cwd().access(out_path, .{})) |_| {
            util.err("{s} already exists (use --force to overwrite)", .{out_path});
            return 1;
        } else |_| {}
    }

    const number = username;
    // MicroSIP values are user data - a plaintext password can hold a quote or
    // a backslash - so each is escaped as a TOML basic string, not pasted raw.
    const host_q = try tomlString(allocator, host);
    const domain_q = try tomlString(allocator, domain);
    const proxy_q = try tomlString(allocator, proxy);
    const username_q = try tomlString(allocator, username);
    const auth_id_q = try tomlString(allocator, auth_id);
    const password_q = try tomlString(allocator, password);
    const display_name_q = try tomlString(allocator, display_name);
    const number_q = try tomlString(allocator, number);
    const dialing_prefix_q = try tomlString(allocator, dialing_prefix);
    const contacts_url_q = try tomlString(allocator, contacts_url);

    const text_out = try std.fmt.allocPrint(allocator,
        \\# voipdialer configuration (imported from MicroSIP)
        \\# Source: {s} [{s}]
        \\
        \\[server]
        \\host = {s}
        \\port = {d}
        \\domain = {s}
        \\transport = "{s}"        # udp | tcp | tls
        \\tls_verify = true
        \\outbound_proxy = {s}
        \\local_ip = ""
        \\local_port = 0
        \\register = true
        \\expiry = {d}
        \\keepalive_secs = {d}
        \\
        \\[account]
        \\username = {s}
        \\auth_id = {s}
        \\password = {s}
        \\display_name = {s}
        \\number = {s}
        \\
        \\[audio]
        \\enabled = true
        \\capture = true
        \\playback = true
        \\capture_device = ""
        \\playback_device = ""
        \\codec = "ulaw"          # ulaw, alaw, g722 or opus
        \\record = true
        \\srtp = {s}
        \\
        \\[video]
        \\enabled = false
        \\source = "testsrc"
        \\device = ""
        \\width = 640
        \\height = 480
        \\fps = 15
        \\display = true
        \\
        \\[ai]
        \\enabled = false
        \\base_url = "https://api.openai.com/v1"
        \\api_key = ""
        \\model = "gpt-4o-mini"
        \\transcribe_model = "whisper-1"
        \\transcribe_cmd = ""
        \\transcribe_timeout_secs = 900
        \\language = "en"
        \\max_tokens = 400
        \\auto_summarize = true
        \\
        \\[dial]
        \\auto_answer = false
        \\ring_timeout_secs = 45
        \\strip_prefix = ""
        \\dial_prefix = {s}
        \\
        \\[contacts]
        \\url = {s}
        \\tls_verify = true
        \\
        \\[storage]
        \\dir = "~/.local/share/voipdialer"
        \\
    , .{
        ini_path,
        section,
        host_q,
        port,
        domain_q,
        transport_name,
        proxy_q,
        reg_refresh,
        keepalive,
        username_q,
        auth_id_q,
        password_q,
        display_name_q,
        number_q,
        if (srtp_enabled) "true" else "false",
        dialing_prefix_q,
        contacts_url_q,
    });

    util.writeFileAtomic(out_path, text_out) catch |e| {
        util.err("cannot write {s}: {s}", .{ out_path, @errorName(e) });
        return 1;
    };

    util.info("imported MicroSIP account {s} ({s}@{s}) from {s}", .{ section, username, host, ini_path });
    util.info("wrote {s}", .{out_path});
    if (password_is_encrypted) {
        util.warn("MicroSIP stores the SIP password encrypted; it cannot be imported automatically", .{});
        util.warn("edit {s} and set [account].password before registering", .{out_path});
    } else if (password.len == 0) {
        util.warn("no password found; edit {s} and set [account].password before registering", .{out_path});
    }
    if (contacts_url.len > 0) {
        util.info("contacts URL imported: {s}", .{contacts_url});
    }
    std.debug.print("Next: run `voipdialer doctor --config {s}` then `voipdialer register --config {s}`.\n", .{ out_path, out_path });
    return 0;
}

fn defaultMicroSipIniPath(allocator: std.mem.Allocator) ![]u8 {
    const appdata = util.envVar(allocator, "APPDATA") orelse return error.ConfigNotFound;
    defer allocator.free(appdata);
    // Prefer MicroSIP.ini, fall back to microsip.ini.
    const primary = try std.fmt.allocPrint(allocator, "{s}\\MicroSIP\\MicroSIP.ini", .{appdata});
    if (std.fs.cwd().access(primary, .{})) |_| return primary else |_| allocator.free(primary);
    const secondary = try std.fmt.allocPrint(allocator, "{s}\\MicroSIP\\microsip.ini", .{appdata});
    if (std.fs.cwd().access(secondary, .{})) |_| return secondary else |_| {
        allocator.free(secondary);
        return error.ConfigNotFound;
    }
}

/// Decode MicroSIP config text. MicroSIP.ini is commonly UTF-16LE with a BOM.
fn decodeTextAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len >= 2 and raw[0] == 0xFF and raw[1] == 0xFE) {
        // UTF-16LE BOM
        const bytes = raw[2..];
        const u16_len = bytes.len / 2;
        const tmp = try allocator.alloc(u16, u16_len);
        defer allocator.free(tmp);
        for (0..u16_len) |idx| {
            const off = idx * 2;
            tmp[idx] = std.mem.readInt(u16, bytes[off..][0..2], .little);
        }
        return std.unicode.utf16LeToUtf8Alloc(allocator, tmp) catch {
            // Fallback: keep ASCII-range bytes.
            var out = try allocator.alloc(u8, u16_len);
            var n: usize = 0;
            for (tmp) |ch| {
                if (ch < 0x80) {
                    out[n] = @intCast(ch);
                    n += 1;
                }
            }
            return allocator.realloc(out, n);
        };
    }
    if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) {
        return allocator.dupe(u8, raw[3..]);
    }
    return allocator.dupe(u8, raw);
}

const HostPort = struct { host: []const u8, port: u16 };

fn parseHostPortSimple(raw: []const u8) HostPort {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return .{ .host = "", .port = 5060 };
    // Handle host:port (but not an IPv6 literal without brackets; unlikely here).
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |colon| {
        // avoid mistaking an IPv6 address for host:port
        if (std.mem.indexOfScalar(u8, s, '[') == null and std.mem.indexOfScalar(u8, s[0..colon], ':') == null) {
            const port = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch 5060;
            return .{ .host = s[0..colon], .port = port };
        }
    }
    return .{ .host = s, .port = 5060 };
}

fn normalizeTransport(raw: []const u8) []const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    // MicroSIP writes either the name or pjsua's transport id
    // (0 = UDP, 1 = TCP, 2 = TLS), so both spellings are understood.
    if (std.ascii.eqlIgnoreCase(s, "tcp") or std.mem.eql(u8, s, "1")) return "tcp";
    if (std.ascii.eqlIgnoreCase(s, "tls") or std.mem.eql(u8, s, "2")) return "tls";
    return "udp";
}

/// Quote a value as a TOML basic string, so a quote or backslash in a
/// MicroSIP display name or password cannot break the generated config.
fn tomlString(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.append('"');
    for (value) |c| switch (c) {
        '"' => try out.appendSlice("\\\""),
        '\\' => try out.appendSlice("\\\\"),
        '\n' => try out.appendSlice("\\n"),
        '\r' => try out.appendSlice("\\r"),
        '\t' => try out.appendSlice("\\t"),
        else => try out.append(c),
    };
    try out.append('"');
    return out.toOwnedSlice();
}

fn looksEncryptedMicroSipPassword(value: []const u8) bool {
    const s = std.mem.trim(u8, value, " \t\r\n");
    if (s.len < 32) return false;
    // MicroSIP encrypted passwords are long hex strings.
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return s.len >= 64;
}

/// Minimal INI reader for MicroSIP.ini (sections + key=value).
const Ini = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap([]const u8),

    fn parse(allocator: std.mem.Allocator, text: []const u8) Ini {
        var self = Ini{ .allocator = allocator, .map = std.StringHashMap([]const u8).init(allocator) };
        var current_section: []const u8 = "";
        var owned_section: ?[]u8 = null;

        var it = std.mem.splitAny(u8, text, "\n");
        while (it.next()) |raw_line| {
            const line = std.mem.trimRight(u8, std.mem.trimRight(u8, raw_line, "\r"), " \t");
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or trimmed[0] == ';' or trimmed[0] == '#') continue;
            if (trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') {
                if (owned_section) |s| allocator.free(s);
                owned_section = allocator.dupe(u8, trimmed[1 .. trimmed.len - 1]) catch null;
                current_section = owned_section orelse "";
                continue;
            }
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const key = std.mem.trim(u8, trimmed[0..eq], " \t");
            var value = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
            // strip surrounding quotes
            if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
                value = value[1 .. value.len - 1];
            }
            const full_key = std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ current_section, key }) catch continue;
            // replace existing
            if (self.map.fetchRemove(full_key)) |old| {
                allocator.free(old.key);
            }
            self.map.put(full_key, value) catch {
                allocator.free(full_key);
            };
        }
        if (owned_section) |s| allocator.free(s);
        return self;
    }

    fn deinit(self: *Ini) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.map.deinit();
    }

    fn get(self: *const Ini, section: []const u8, key: []const u8, default: []const u8) []const u8 {
        var buf: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ section, key }) catch return default;
        return self.map.get(full) orelse default;
    }

    fn getInt(self: *const Ini, section: []const u8, key: []const u8, default: i64) i64 {
        const v = self.get(section, key, "");
        if (v.len == 0) return default;
        return std.fmt.parseInt(i64, v, 10) catch default;
    }
};

// --- doctor -----------------------------------------------------------------

/// One doctor check: the section it belongs to, its verdict and the text
/// either renderer shows.
const DoctorStatus = enum {
    ok,
    missing,
    failed,

    fn mark(self: DoctorStatus) []const u8 {
        return switch (self) {
            .ok => "[ok]",
            .missing => "[ ]",
            .failed => "[x]",
        };
    }
};

const DoctorCheck = struct {
    section: []const u8,
    status: DoctorStatus,
    message: []const u8,
};

const DoctorJsonCheck = struct { status: DoctorStatus, message: []const u8 };
const DoctorJsonSection = struct { name: []const u8, checks: []const DoctorJsonCheck };
const DoctorJson = struct {
    ok: bool,
    version: []const u8,
    config: []const u8,
    sections: []const DoctorJsonSection,
};

/// Runs the doctor checks once and renders them either as the familiar text on
/// stderr or, with `--json`, as one object on stdout. One set of checks feeds
/// both renderers, so the JSON cannot drift away from what a person sees.
const DoctorReport = struct {
    arena: std.heap.ArenaAllocator,
    checks: std.ArrayList(DoctorCheck),
    config_path: []const u8,
    section: []const u8 = "",
    json: bool,
    all_ok: bool = true,

    fn init(backing: std.mem.Allocator, config_path: []const u8, json: bool) DoctorReport {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .checks = std.ArrayList(DoctorCheck).init(backing),
            .config_path = config_path,
            .json = json,
        };
    }

    fn deinit(self: *DoctorReport) void {
        self.checks.deinit();
        self.arena.deinit();
    }

    /// The title and config line, and the section the config problems land in.
    fn begin(self: *DoctorReport) void {
        self.section = "config";
        if (self.json) return;
        std.debug.print("\nvoipdialer doctor\n-----------------\n", .{});
        std.debug.print("config: {s}\n", .{self.config_path});
    }

    /// Start a section: a blank line and a heading in text, a name in JSON.
    fn heading(self: *DoctorReport, name: []const u8) void {
        self.section = name;
        if (!self.json) std.debug.print("\n{s}\n", .{name});
    }

    fn ok(self: *DoctorReport, comptime fmt: []const u8, args: anytype) void {
        self.write(.ok, fmt, args);
    }

    /// `[ ]`: something optional is missing or turned off.
    fn missing(self: *DoctorReport, comptime fmt: []const u8, args: anytype) void {
        self.write(.missing, fmt, args);
    }

    /// `[x]`: a failed check, which also fails the whole run.
    fn failed(self: *DoctorReport, comptime fmt: []const u8, args: anytype) void {
        self.write(.failed, fmt, args);
    }

    fn write(self: *DoctorReport, status: DoctorStatus, comptime fmt: []const u8, args: anytype) void {
        const message = std.fmt.allocPrint(self.arena.allocator(), fmt, args) catch return;
        if (!self.json) std.debug.print("  {s} {s}\n", .{ status.mark(), message });
        self.checks.append(.{ .section = self.section, .status = status, .message = message }) catch return;
        if (status == .failed) self.all_ok = false;
    }

    /// Group the checks into sections (they are made in section order) and
    /// write the JSON object.
    fn renderJson(self: *DoctorReport, writer: anytype) !void {
        const a = self.arena.allocator();
        var sections = std.ArrayList(DoctorJsonSection).init(a);
        var start: usize = 0;
        for (self.checks.items, 0..) |check, i| {
            if (i + 1 < self.checks.items.len and
                std.mem.eql(u8, self.checks.items[i + 1].section, check.section)) continue;
            const entries = try a.alloc(DoctorJsonCheck, i + 1 - start);
            for (self.checks.items[start .. i + 1], 0..) |c, j| {
                entries[j] = .{ .status = c.status, .message = c.message };
            }
            try sections.append(.{ .name = check.section, .checks = entries });
            start = i + 1;
        }
        try std.json.stringify(DoctorJson{
            .ok = self.all_ok,
            .version = version,
            .config = self.config_path,
            .sections = sections.items,
        }, .{ .whitespace = .indent_2 }, writer);
        try writer.writeByte('\n');
    }

    fn finish(self: *DoctorReport) !u8 {
        if (self.json) {
            try self.renderJson(std.io.getStdOut().writer());
        } else {
            std.debug.print("\n{s}\n", .{if (self.all_ok) "all good" else "some checks need attention"});
        }
        return if (self.all_ok) 0 else 1;
    }
};

/// PulseAudio and PipeWire call a source that records what is played
/// `<sink>.monitor`. Used as `audio.capture_device` it puts the far end on the
/// microphone channel too, which makes everyone's transcript say `Me`.
fn isMonitorSource(device: []const u8) bool {
    return std.mem.endsWith(u8, device, ".monitor");
}

/// Device names are exact strings: a stale or mistyped `audio.capture_device`
/// makes `parec` exit at once, so the call connects without a microphone and
/// the transcript loses one side. When no sound server answers both lists come
/// back empty, which is not a verdict either way.
fn checkDeviceName(report: *DoctorReport, allocator: std.mem.Allocator, capture: bool, name: []const u8) void {
    if (name.len == 0) return;

    // Windows names a device by its friendly name, which is what the config
    // carries there; PulseAudio names are checked against `pactl` instead.
    if (comptime win_audio.enabled) {
        var listed = win_audio.devices(allocator, capture);
        defer listed.deinit();
        if (listed.names.len == 0) return;
        for (listed.names) |listed_name| {
            if (std.ascii.eqlIgnoreCase(listed_name, name)) return;
        }
        report.failed("{s} '{s}' is not one of the Windows {s} - fix the name, or leave it empty for the default", .{
            if (capture) "capture device" else "playback device",
            name,
            if (capture) "microphones" else "speakers",
        });
        var seen = std.ArrayList(u8).init(allocator);
        defer seen.deinit();
        for (listed.names, 0..) |listed_name, i| {
            if (i > 0) seen.appendSlice(", ") catch break;
            seen.appendSlice(listed_name) catch break;
        }
        if (seen.items.len > 0) report.missing("Windows lists {s}", .{seen.items});
        return;
    }

    var list = devices.detect(allocator, capture);
    defer list.deinit();
    if (list.items.len == 0) return;
    for (list.items) |d| {
        if (std.mem.eql(u8, d.name, name)) return;
    }
    report.failed("{s} '{s}' is not in `pactl list {s}` - fix the name, or leave it empty for the default", .{
        if (capture) "capture device" else "playback device",
        name,
        if (capture) "sources" else "sinks",
    });
}

/// One second from the configured capture device, as numbers rather than
/// words: `doctor --capture` and the panel's Setup tab both want the same
/// measurement and disagree only on how to say it.
const CaptureProbe = union(enum) {
    /// No `parec` on this platform.
    unavailable,
    /// `parec` could not be started at all.
    failed: anyerror,
    /// The device answered but delivered no samples.
    empty,
    level: struct { rms: f64, peak: i32 },
};

/// True when `file` has data or reached EOF within `timeout_ms`. A device that
/// accepts the connection but never delivers would otherwise block the read
/// forever - and inside `ipc` the reader is the state loop, which owes a
/// running call its timer. POSIX only; Windows never runs the probe.
fn waitReadable(file: std.fs.File, timeout_ms: i32) bool {
    if (comptime builtin.os.tag == .windows) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&fds, timeout_ms) catch 0) > 0;
}

/// Opens the microphone, so only a caller the user asked for may run it.
fn probeCapture(allocator: std.mem.Allocator, cfg: *Config) !CaptureProbe {
    // Windows has no `parec`: the same second comes straight from WASAPI.
    if (comptime win_audio.enabled) return probeCaptureWasapi(cfg.audio.capture_device);

    const rate: u32 = 16000;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var argv = std.ArrayList([]const u8).init(a);
    const rate_arg = try std.fmt.allocPrint(a, "--rate={d}", .{rate});
    try argv.appendSlice(&.{ "parec", "--format=s16le", rate_arg, "--channels=1", "--latency-msec=20" });
    if (cfg.audio.capture_device.len > 0) {
        try argv.append(try std.fmt.allocPrint(a, "--device={s}", .{cfg.audio.capture_device}));
    }

    var child = std.process.Child.init(argv.items, a);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    child.spawn() catch |e| return .{ .failed = e };

    const frame_bytes = @as(usize, rate / 50) * 2; // 20 ms of 16-bit mono
    var buf: [2048]u8 = undefined;
    var level = Level{};
    var frames: u32 = 0;
    while (frames < 50) : (frames += 1) {
        // One frame is 20 ms, so a 100 ms wait is already five frames late:
        // that is a device that is not delivering, not a slow one.
        if (!waitReadable(child.stdout.?, 100)) break;
        readFully(child.stdout.?, buf[0..frame_bytes]) catch break;
        level.add(buf[0..frame_bytes]);
    }
    _ = child.kill() catch {};
    _ = child.wait() catch {};

    if (level.samples == 0) return .empty;
    return .{ .level = .{ .rms = level.rms(), .peak = level.peak } };
}

/// One second from the default WASAPI microphone. Windows has no `parec`, and
/// the built-in capture opens the system default only, so a configured
/// `audio.capture_device` is ignored here exactly as `audio-test` says.
fn probeCaptureWasapi(wanted: []const u8) CaptureProbe {
    const rate: u32 = 16000;
    var cap = win_audio.Capture.open(rate, wanted) catch |e| return .{ .failed = e };
    defer cap.close();

    var buf: [640]u8 = undefined; // 20 ms at 16 kHz mono
    var level = Level{};
    var frames: u32 = 0;
    while (frames < 50) : (frames += 1) {
        cap.read(&buf) catch break;
        level.add(&buf);
    }
    if (level.samples == 0) return .empty;
    return .{ .level = .{ .rms = level.rms(), .peak = level.peak } };
}

/// Record one second from the configured capture device and report what came
/// back. Only `doctor --capture` does this: it opens the microphone, which a
/// doctor run should not do unless asked. `audio-test` checks both directions.
fn captureProbe(allocator: std.mem.Allocator, cfg: *Config, report: *DoctorReport) !void {
    const default_where = if (comptime win_audio.enabled) "the default microphone" else "the default source";
    const where = if (cfg.audio.capture_device.len == 0) default_where else cfg.audio.capture_device;
    // Windows can mute the input in its own sound settings; a name that does
    // not match a device falls back to the default with a warning.
    const no_audio_hint = if (comptime win_audio.enabled)
        "device busy, or muted in the sound settings"
    else
        "device busy, or the wrong name";
    switch (probeCapture(allocator, cfg) catch |e| CaptureProbe{ .failed = e }) {
        .unavailable => report.missing("capture probe: needs `parec`; audio is not checked on this platform", .{}),
        .failed => |e| {
            if (comptime win_audio.enabled) {
                report.failed("capture probe: cannot open {s} ({s})", .{ where, @errorName(e) });
            } else {
                report.failed("capture probe: cannot start parec ({s})", .{@errorName(e)});
            }
        },
        .empty => report.failed("capture probe: no audio from {s} ({s})", .{ where, no_audio_hint }),
        .level => |l| {
            if (l.rms < 30) {
                // One silent second is ordinary when nobody is talking, so
                // this is a nudge rather than a failure.
                report.missing("capture probe: 1s was silent (rms {d:.0}) - speak while it records, and check the input is unmuted", .{l.rms});
            } else {
                report.ok("capture probe: rms {d:.0}, peak {d} over 1s", .{ l.rms, l.peak });
                if (l.peak >= 32760) {
                    report.missing("capture probe: the input hits full scale - lower the microphone level for cleaner calls", .{});
                }
            }
        },
    }
}

/// A second of tone as a mono 8 kHz WAV. The probe only needs a file for the
/// transcriber to open; what the file holds is not the point.
fn writeProbeWav(path: []const u8) !void {
    var w = try audio.WavWriter.createWithChannels(path, 8000, 1);
    var frame: [2]u8 = undefined;
    var i: usize = 0;
    while (i < 8000) : (i += 1) {
        std.mem.writeInt(i16, frame[0..2], if (i % 8 < 4) 8000 else -8000, .little);
        try w.writePcm(&frame);
    }
    try w.close();
}

/// One timed transcriber run on that second of tone. With `ai.split_turns` a
/// call costs one run per turn, and starting the model is most of what a run
/// costs, so one measurement says what the setting would cost here. Only
/// `doctor --transcribe` does this: it runs the user's command, which a plain
/// doctor run should not.
fn transcribeProbe(allocator: std.mem.Allocator, cfg: *Config, report: *DoctorReport) !void {
    if (!cfg.ai.enabled or cfg.ai.transcribe_cmd.len == 0) {
        report.missing("transcriber probe: no ai.transcribe_cmd to time", .{});
        return;
    }

    const dir = try util.tempDir(allocator);
    defer allocator.free(dir);
    const rand = try util.randomHex(allocator, 4);
    defer allocator.free(rand);
    const name = try std.fmt.allocPrint(allocator, "voipdialer-doctor-{s}.wav", .{rand});
    defer allocator.free(name);
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    // A failed probe leaves nothing behind either.
    defer std.fs.cwd().deleteFile(path) catch {};

    writeProbeWav(path) catch |e| {
        report.missing("transcriber probe: cannot write a scratch WAV in {s} ({s})", .{ dir, @errorName(e) });
        return;
    };

    var client = ai.Client.init(allocator, cfg);
    const started = util.monoMs();
    const text = client.transcribeWav(path) catch |e| {
        report.failed("transcriber probe: the command failed ({s}) - a call would keep no transcript", .{@errorName(e)});
        return;
    };
    defer allocator.free(text);
    const run_s = @as(f64, @floatFromInt(util.monoMs() - started)) / 1000.0;

    report.ok("transcriber probe: one run took {d:.1}s on a one-second file", .{run_s});
    if (cfg.ai.split_turns) {
        report.ok("at that rate a 10-turn call is about {d:.1}s of transcription, one run per turn", .{run_s * 10});
    } else {
        report.ok("turn splitting is off, so a call is at most two runs ({d:.1}s)", .{run_s * 2});
    }
}

fn cmdDoctor(allocator: std.mem.Allocator, cfg: *Config, store: *Store, args: []const []const u8) !u8 {
    var json = false;
    var probe = false;
    var transcribe = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--capture")) {
            probe = true;
        } else if (std.mem.eql(u8, arg, "--transcribe")) {
            transcribe = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print("usage: voipdialer doctor [--json] [--capture] [--transcribe]\n", .{});
            return 0;
        } else {
            util.warn("ignoring unknown option '{s}'", .{arg});
        }
    }

    var report = DoctorReport.init(allocator, cfg.path, json);
    defer report.deinit();
    report.begin();

    var problems = std.ArrayList([]const u8).init(allocator);
    defer {
        for (problems.items) |p| allocator.free(p);
        problems.deinit();
    }
    try config.problems(cfg, &problems);
    if (problems.items.len > 0) {
        for (problems.items) |p| report.failed("{s}", .{p});
    } else {
        report.ok("configuration looks complete", .{});
    }

    report.heading("network");
    const target = cfg.signallingTarget();
    const resolved = endpoint.resolveAddress(allocator, target.host, target.port) catch null;
    if (resolved) |addr| {
        if (cfg.outboundProxy() != null) {
            report.ok("outbound proxy {s} -> {}", .{ target.host, addr });
        } else {
            report.ok("resolved {s} -> {}", .{ target.host, addr });
        }
    } else {
        report.failed("cannot resolve {s}", .{target.host});
    }

    report.heading("tools");
    const tools = [_][]const u8{ "parec", "pacat", "ffmpeg", "ffplay" };
    if (comptime win_audio.enabled) {
        report.ok("audio: WASAPI shared mode (built in, devices by friendly name)", .{});
    }
    for (tools) |tool| {
        const present = util.commandExists(allocator, tool);
        const required = std.mem.eql(u8, tool, "parec") or std.mem.eql(u8, tool, "pacat");
        // Windows gets its audio from WASAPI, so the PulseAudio tools are not
        // part of the picture there.
        if (comptime win_audio.enabled) {
            if (required) continue;
        }
        if (present) {
            report.ok("{s}", .{tool});
        } else if (required and cfg.audio.enabled) {
            report.missing("{s} missing - audio in/out will be skipped", .{tool});
        } else {
            report.missing("{s} missing - video unavailable", .{tool});
        }
    }

    report.heading("audio");
    report.ok("capture: {s}", .{if (cfg.audio.capture_device.len == 0) "system default" else cfg.audio.capture_device});
    report.ok("playback: {s}", .{if (cfg.audio.playback_device.len == 0) "system default" else cfg.audio.playback_device});
    if (isMonitorSource(cfg.audio.capture_device)) {
        report.missing("capture is a monitor source: it records what is played, not the microphone, " ++
            "so a call recording cannot tell the two sides apart", .{});
    }
    checkDeviceName(&report, allocator, true, cfg.audio.capture_device);
    checkDeviceName(&report, allocator, false, cfg.audio.playback_device);
    if (probe) try captureProbe(allocator, cfg, &report);

    report.heading("codecs");
    const configured = codec.Kind.fromName(cfg.audio.codec);
    for ([_]codec.Kind{ .pcmu, .pcma, .g722, .opus }) |k| {
        const is_configured = configured != null and configured.? == k;
        const available = k.available();
        if (available) {
            report.ok("{s}{s}", .{ k.label(), if (is_configured) " (configured)" else "" });
        } else {
            report.missing("{s} unavailable{s} (missing runtime library)", .{ k.label(), if (is_configured) " - configured, will fall back to PCMU" else "" });
        }
    }

    report.heading("media encryption");
    if (cfg.audio.srtp) {
        report.ok("SRTP enabled (SDES, AES_CM_128_HMAC_SHA1_80)", .{});
    } else {
        report.missing("SRTP disabled (set audio.srtp = true to encrypt audio)", .{});
    }

    report.heading("storage");
    report.ok("{s}", .{cfg.storage.dir});

    report.heading("contacts");
    if (cfg.contacts.url.len == 0) {
        report.missing("no contacts.url set (optional phone book)", .{});
    } else {
        report.ok("{s}{s}", .{
            cfg.contacts.url,
            if (cfg.contacts.tls_verify) "" else " (certificate not verified)",
        });
        var book: ?contacts_mod.Book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch null;
        defer if (book) |*b| b.deinit();
        if (book) |*b| {
            if (b.count() == 0) {
                report.missing("no cached contacts - run 'voipdialer contacts sync'", .{});
            } else {
                report.ok("{d} contacts cached", .{b.count()});
            }
        }
    }

    report.heading("AI");
    if (!cfg.ai.enabled) {
        report.missing("disabled (set ai.enabled = true to summarize calls)", .{});
    } else if (cfg.ai.transcribe_cmd.len > 0) {
        report.ok("local transcription: {s}", .{cfg.ai.transcribe_cmd});
        if (cfg.ai.transcribe_timeout_secs > 0) {
            report.ok("transcriber timeout: {d}s", .{cfg.ai.transcribe_timeout_secs});
        } else {
            report.missing("no transcriber timeout (a wedged command is never stopped)", .{});
        }
        if (cfg.ai.api_key.len == 0) {
            report.missing("no ai.api_key - transcripts are stored, summaries are skipped", .{});
        } else {
            report.ok("summaries: {s} ({s})", .{ cfg.ai.base_url, cfg.ai.model });
        }
        if (cfg.ai.split_turns) {
            report.ok("turn splitting: on - one transcriber run per turn", .{});
        } else {
            report.missing("turn splitting: off - one run per side, however many turns", .{});
        }
    } else if (cfg.ai.api_key.len == 0) {
        report.failed("ai.enabled but ai.api_key is empty", .{});
    } else {
        report.ok("{s} ({s})", .{ cfg.ai.base_url, cfg.ai.model });
    }
    if (transcribe) try transcribeProbe(allocator, cfg, &report);

    if (resolved != null and target.host.len > 0) {
        report.heading("server");
        const ep = Endpoint.init(allocator, cfg, store) catch |e| {
            report.failed("cannot start endpoint: {s}", .{@errorName(e)});
            return report.finish();
        };
        defer ep.deinit();
        if (ep.ping()) {
            report.ok("{s}:{d} answered OPTIONS", .{ target.host, target.port });
        } else {
            report.missing("no response to OPTIONS (firewall, wrong port, or UDP blocked)", .{});
        }
        if (cfg.server.register) {
            if (ep.register() catch false) {
                report.ok("registration succeeded", .{});
            } else {
                var buf: [256]u8 = undefined;
                report.failed("{s}", .{registerFailedText(&buf, ep.registerFailure())});
            }
        }
    }

    return report.finish();
}

test "the doctor report groups its checks and fails when one failed" {
    var report = DoctorReport.init(std.testing.allocator, "/tmp/dialer.toml", true);
    defer report.deinit();
    report.begin();
    report.ok("configuration looks complete", .{});
    report.heading("network");
    report.ok("resolved {s} -> {s}", .{ "pbx.example.com", "1.2.3.4:5060" });
    report.failed("cannot resolve {s}", .{"nope.example.com"});
    try std.testing.expect(!report.all_ok);

    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    try report.renderJson(buf.writer());

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(!root.get("ok").?.bool);
    try std.testing.expectEqualStrings("/tmp/dialer.toml", root.get("config").?.string);
    try std.testing.expectEqualStrings(version, root.get("version").?.string);

    const sections = root.get("sections").?.array;
    try std.testing.expectEqual(@as(usize, 2), sections.items.len);
    try std.testing.expectEqualStrings("config", sections.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("network", sections.items[1].object.get("name").?.string);

    const checks = sections.items[1].object.get("checks").?.array;
    try std.testing.expectEqual(@as(usize, 2), checks.items.len);
    try std.testing.expectEqualStrings("ok", checks.items[0].object.get("status").?.string);
    try std.testing.expectEqualStrings("failed", checks.items[1].object.get("status").?.string);
    try std.testing.expectEqualStrings("cannot resolve nope.example.com", checks.items[1].object.get("message").?.string);
}

test "a monitor source is recognised by its device name" {
    try std.testing.expect(isMonitorSource("alsa_output.usb-Plantronics_Blackwire-00.analog-stereo.monitor"));
    try std.testing.expect(!isMonitorSource("alsa_input.usb-Plantronics_Blackwire-00.mono-fallback"));
    try std.testing.expect(!isMonitorSource(""));
}

test "the transcriber probe times one run and extrapolates it" {
    const allocator = std.testing.allocator;
    var cfg = Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    cfg.ai.split_turns = true;
    // Windows has no `sh`, and the probe only needs a command that succeeds.
    cfg.ai.transcribe_cmd = if (comptime builtin.os.tag == .windows)
        "cmd.exe /C \"echo probe text\""
    else
        "sh -c \"printf 'probe text'\"";

    var report = DoctorReport.init(allocator, "dialer.toml", true);
    defer report.deinit();
    report.begin();
    report.heading("AI");
    try transcribeProbe(allocator, &cfg, &report);

    try std.testing.expect(report.all_ok);
    try std.testing.expectEqual(@as(usize, 2), report.checks.items.len);
    try std.testing.expect(std.mem.indexOf(u8, report.checks.items[0].message, "one run took ") != null);
    // With the setting on, the second line says what ten turns cost.
    try std.testing.expect(std.mem.indexOf(u8, report.checks.items[1].message, "10-turn call") != null);
}

test "the transcriber probe has nothing to time without a command" {
    const allocator = std.testing.allocator;
    var cfg = Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;

    var report = DoctorReport.init(allocator, "dialer.toml", true);
    defer report.deinit();
    report.begin();
    report.heading("AI");
    try transcribeProbe(allocator, &cfg, &report);

    // Nothing to time is not a failure: the rest of the report still stands.
    try std.testing.expect(report.all_ok);
    try std.testing.expectEqualStrings("transcriber probe: no ai.transcribe_cmd to time", report.checks.items[0].message);
}

test "a missing check does not fail the run" {
    var report = DoctorReport.init(std.testing.allocator, "dialer.toml", true);
    defer report.deinit();
    report.begin();
    report.ok("configuration looks complete", .{});
    report.heading("tools");
    report.missing("parec missing", .{});
    try std.testing.expect(report.all_ok);
}

// --- audio test --------------------------------------------------------------

/// Record from the microphone, report the signal level, then play a tone.
fn cmdAudioTest(allocator: std.mem.Allocator, cfg: *Config, args: []const []const u8) !u8 {
    var seconds: u32 = 3;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--seconds") and i + 1 < args.len) {
            seconds = std.fmt.parseInt(u32, args[i + 1], 10) catch 3;
            i += 1;
        }
    }
    if (seconds == 0) seconds = 1;
    if (seconds > 30) seconds = 30;

    // Windows has no parec/pacat; the same check runs on WASAPI instead.
    if (comptime win_audio.enabled) return audioTestWasapi(cfg, seconds);

    const rate: u32 = 16000;
    std.debug.print("\nvoipdialer audio-test\n--------------------\n", .{});
    std.debug.print("microphone: {s}\n", .{if (cfg.audio.capture_device.len == 0) "system default" else cfg.audio.capture_device});
    std.debug.print("speaker:    {s}\n", .{if (cfg.audio.playback_device.len == 0) "system default" else cfg.audio.playback_device});

    var ok = true;

    // --- capture -----------------------------------------------------------
    var rec_argv = std.ArrayList([]const u8).init(allocator);
    const rec_rate = try std.fmt.allocPrint(allocator, "--rate={d}", .{rate});
    try rec_argv.appendSlice(&.{ "parec", "--format=s16le", rec_rate, "--channels=1", "--latency-msec=20" });
    if (cfg.audio.capture_device.len > 0) {
        try rec_argv.append(try std.fmt.allocPrint(allocator, "--device={s}", .{cfg.audio.capture_device}));
    }

    var rec = std.process.Child.init(rec_argv.items, allocator);
    rec.stdin_behavior = .Ignore;
    rec.stdout_behavior = .Pipe;
    rec.stderr_behavior = .Ignore;
    rec.spawn() catch |e| {
        util.err("cannot start parec: {s}", .{@errorName(e)});
        return 1;
    };

    const frame_bytes = @as(usize, rate / 50) * 2;
    var buf: [2048]u8 = undefined;
    var level = Level{};
    var frames: u32 = 0;
    while (frames < seconds * 50) : (frames += 1) {
        readFully(rec.stdout.?, buf[0..frame_bytes]) catch break;
        level.add(buf[0..frame_bytes]);
    }
    _ = rec.kill() catch {};
    _ = rec.wait() catch {};

    if (!reportMicrophone(level, seconds)) ok = false;

    // --- playback ----------------------------------------------------------
    var play_argv = std.ArrayList([]const u8).init(allocator);
    const play_rate = try std.fmt.allocPrint(allocator, "--rate={d}", .{rate});
    try play_argv.appendSlice(&.{ "pacat", "--format=s16le", play_rate, "--channels=1", "--latency-msec=40" });
    if (cfg.audio.playback_device.len > 0) {
        try play_argv.append(try std.fmt.allocPrint(allocator, "--device={s}", .{cfg.audio.playback_device}));
    }

    var play = std.process.Child.init(play_argv.items, allocator);
    play.stdin_behavior = .Pipe;
    play.stdout_behavior = .Ignore;
    play.stderr_behavior = .Ignore;
    play.spawn() catch |e| {
        util.err("cannot start pacat: {s}", .{@errorName(e)});
        return 1;
    };

    const stdin = play.stdin orelse {
        util.err("pacat has no stdin", .{});
        _ = play.kill() catch {};
        return 1;
    };
    var tone: [frame_bytes]u8 = undefined;
    var t: usize = 0;
    var write_ok = true;
    while (t < rate) : (t += rate / 50) {
        var j: usize = 0;
        while (j < rate / 50) : (j += 1) {
            const phase = 2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(t + j)) / @as(f64, @floatFromInt(rate));
            const sample: i16 = @intFromFloat(6000.0 * @sin(phase));
            std.mem.writeInt(i16, tone[j * 2 ..][0..2], sample, .little);
        }
        stdin.writeAll(&tone) catch {
            write_ok = false;
            break;
        };
    }
    stdin.close();
    play.stdin = null;
    _ = play.wait() catch {};

    if (write_ok) {
        std.debug.print("  [ok] speaker: played a 1s 440 Hz tone\n", .{});
    } else {
        ok = false;
        std.debug.print("  [x] speaker: pacat rejected the audio (device busy or wrong --device?)\n", .{});
    }

    std.debug.print("\n{s}\n", .{if (ok) "audio path looks usable" else "audio path needs attention"});
    return if (ok) 0 else 1;
}

/// Signal statistics for the microphone check, shared by both backends.
const Level = struct {
    samples: u64 = 0,
    sum_sq: f64 = 0,
    peak: i32 = 0,

    fn add(self: *Level, pcm: []const u8) void {
        var j: usize = 0;
        while (j + 1 < pcm.len) : (j += 2) {
            const v: i32 = std.mem.readInt(i16, pcm[j..][0..2], .little);
            const magnitude: i32 = if (v < 0) -v else v;
            if (magnitude > self.peak) self.peak = magnitude;
            self.sum_sq += @as(f64, @floatFromInt(v)) * @as(f64, @floatFromInt(v));
            self.samples += 1;
        }
    }

    fn rms(self: Level) f64 {
        if (self.samples == 0) return 0;
        return std.math.sqrt(self.sum_sq / @as(f64, @floatFromInt(self.samples)));
    }
};

/// Print what the microphone delivered. False when nothing arrived at all.
fn reportMicrophone(level: Level, seconds: u32) bool {
    if (level.samples == 0) {
        std.debug.print("  [x] microphone: no audio data (device busy or wrong --device?)\n", .{});
        return false;
    }

    const rms = level.rms();
    if (rms < 30) {
        std.debug.print("  [!] microphone: silent (rms {d:.0}, peak {d}) - check the input is unmuted\n", .{ rms, level.peak });
    } else {
        std.debug.print("  [ok] microphone: rms {d:.0}, peak {d} over {d}s\n", .{ rms, level.peak, seconds });
        if (level.peak >= 32760) {
            std.debug.print("  [!] input is clipping - lower the microphone level for cleaner calls\n", .{});
        }
    }
    return true;
}

/// Windows: the same check through WASAPI instead of parec/pacat. Only
/// reachable when `win_audio.enabled`, so it is not analysed elsewhere.
fn audioTestWasapi(cfg: *Config, seconds: u32) !u8 {
    const rate: u32 = 16000;
    std.debug.print("\nvoipdialer audio-test\n--------------------\n", .{});
    std.debug.print("backend:    WASAPI shared mode\n", .{});
    std.debug.print("microphone: {s}\n", .{if (cfg.audio.capture_device.len == 0) "system default" else cfg.audio.capture_device});
    std.debug.print("speaker:    {s}\n", .{if (cfg.audio.playback_device.len == 0) "system default" else cfg.audio.playback_device});

    var ok = true;

    // --- capture -----------------------------------------------------------
    var capture: ?win_audio.Capture = win_audio.Capture.open(rate, cfg.audio.capture_device) catch |e| blk: {
        ok = false;
        std.debug.print("  [x] microphone: cannot open the default device ({s})\n", .{@errorName(e)});
        break :blk null;
    };
    if (capture != null) {
        const cap = &capture.?;
        var buf: [640]u8 = undefined; // 20 ms at 16 kHz mono
        var level = Level{};
        var frames: u32 = 0;
        while (frames < seconds * 50) : (frames += 1) {
            cap.read(&buf) catch break;
            level.add(&buf);
        }
        cap.close();
        capture = null;
        if (!reportMicrophone(level, seconds)) ok = false;
    }

    // --- playback ----------------------------------------------------------
    var render: ?win_audio.Render = win_audio.Render.open(rate, cfg.audio.playback_device) catch |e| blk: {
        ok = false;
        std.debug.print("  [x] speaker: cannot open the default device ({s})\n", .{@errorName(e)});
        break :blk null;
    };
    if (render != null) {
        const play = &render.?;
        var tone: [640]u8 = undefined;
        var t: usize = 0;
        var write_ok = true;
        while (t < rate) : (t += rate / 50) {
            var j: usize = 0;
            while (j < rate / 50) : (j += 1) {
                const phase = 2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(t + j)) / @as(f64, @floatFromInt(rate));
                const sample: i16 = @intFromFloat(6000.0 * @sin(phase));
                std.mem.writeInt(i16, tone[j * 2 ..][0..2], sample, .little);
            }
            play.write(&tone) catch {
                write_ok = false;
                break;
            };
        }
        play.close();
        render = null;

        if (write_ok) {
            std.debug.print("  [ok] speaker: played a 1s 440 Hz tone\n", .{});
        } else {
            ok = false;
            std.debug.print("  [x] speaker: the device rejected the audio\n", .{});
        }
    }

    std.debug.print("\n{s}\n", .{if (ok) "audio path looks usable" else "audio path needs attention"});
    return if (ok) 0 else 1;
}

fn readFully(file: std.fs.File, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try file.read(buf[off..]);
        if (n == 0) return error.EndOfStream;
        off += n;
    }
}

// --- register ---------------------------------------------------------------

/// Bind the SIP socket, or return null once the bind itself has explained a
/// taken `server.local_port`. Letting `error.AddressInUse` reach `main` adds a
/// generic "fatal: AddressInUse" right under that explanation and buries it.
fn initEndpoint(allocator: std.mem.Allocator, cfg: *Config, store: *Store) !?*Endpoint {
    return Endpoint.init(allocator, cfg, store) catch |e| switch (e) {
        error.AddressInUse => null,
        else => return e,
    };
}

/// `registration failed: <reason>`, or the bare sentence when the endpoint
/// kept no reason (a path it does not cover).
fn registerFailedText(buf: []u8, reason: []const u8) []const u8 {
    if (reason.len == 0) return "registration failed";
    return std.fmt.bufPrint(buf, "registration failed: {s}", .{reason}) catch "registration failed";
}

fn cmdRegister(allocator: std.mem.Allocator, cfg: *Config, store: *Store) !u8 {
    const ep = (try initEndpoint(allocator, cfg, store)) orelse return 1;
    defer ep.deinit();
    if (!cfg.server.register) {
        util.warn("server.register is false; sending one registration anyway", .{});
    }
    const registered = ep.register() catch false;
    if (!registered) {
        util.err("registration failed", .{});
        return 1;
    }
    std.debug.print("Registered. Local socket: {s}:{d}\n", .{ ep.localUri(), ep.sip_port });
    return 0;
}

// --- daemon -----------------------------------------------------------------

/// Set by SIGTERM/SIGINT on POSIX and by a console control event on Windows.
/// Every handler only stores to an atomic, so it stays async-signal-safe.
var daemon_stop = std.atomic.Value(bool).init(false);

fn stopDaemon(_: i32) callconv(.c) void {
    daemon_stop.store(true, .release);
}

/// Windows has no SIGTERM. The graceful stop a console user sends - Ctrl+C,
/// Ctrl+Break, closing the console - arrives as a console control event, so it
/// takes the SIGTERM path: finish the call, unregister, say `daemon: stopped`
/// and exit 0. Returning TRUE keeps the console from killing the process
/// outright. Windows runs the handler on its own thread, so it only stores.
const console_stop = if (builtin.os.tag == .windows) struct {
    fn handler(ctrl_type: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
        _ = ctrl_type;
        daemon_stop.store(true, .release);
        return std.os.windows.TRUE;
    }

    fn install() void {
        std.os.windows.SetConsoleCtrlHandler(handler, true) catch {};
    }
} else struct {
    fn install() void {}
};

/// Headless mode: register, take (or refuse) incoming calls, store texts and
/// stay up until SIGTERM/SIGINT, or Ctrl+C / Ctrl+Break on Windows. This is
/// what `packaging/voipdialer.service` runs, so a machine can be reachable
/// with no shell or GUI open.
///
/// A process nobody is sitting at cannot ask a person, so the policy comes
/// from the config: with `dial.auto_answer` a call is answered at once, and
/// without it the call rings for `dial.ring_timeout_secs` and is then
/// declined `480` (temporarily unavailable, which is literally true). A
/// second caller while a call is up is refused `486`, because answering it
/// would silently put the first call on hold.
fn cmdDaemon(allocator: std.mem.Allocator, cfg: *Config, store: *Store) !u8 {
    daemon_stop.store(false, .release);
    if (builtin.os.tag == .windows) {
        console_stop.install();
    } else {
        const act = std.posix.Sigaction{
            .handler = .{ .handler = stopDaemon },
            .mask = std.posix.empty_sigset,
            .flags = 0,
        };
        for ([_]u6{ std.posix.SIG.TERM, std.posix.SIG.INT }) |sig| {
            std.posix.sigaction(sig, &act, null);
        }
    }

    const ep = (try initEndpoint(allocator, cfg, store)) orelse return 1;
    defer ep.deinit();

    if (cfg.server.register) {
        if (!(ep.register() catch false)) {
            util.err("daemon: registration failed", .{});
            return 1;
        }
    } else {
        util.warn("daemon: server.register is false; nothing is registered", .{});
    }
    util.info("daemon: {s}@{s} on {s}:{d}{s}", .{
        cfg.localNumber(),
        cfg.sipDomain(),
        ep.localUri(),
        ep.sip_port,
        if (ep.isRegistered()) " (registered)" else "",
    });
    util.info("daemon: incoming calls are {s}", .{
        if (cfg.dial.auto_answer) "answered" else "declined after dial.ring_timeout_secs",
    });

    var prev = ep.info();
    var ring_deadline: ?u64 = null;

    while (!daemon_stop.load(.acquire)) {
        ep.pump();

        if (ep.waitEvent(200)) |event| {
            switch (event) {
                .incoming_call => |call| {
                    const from = if (call.display.len > 0) call.display else call.from_user;
                    util.info("daemon: incoming call from {s}", .{from});
                    if (cfg.dial.auto_answer) {
                        if (ep.info().state == .active) {
                            ep.decline(486);
                            util.warn("daemon: line busy; {s} refused with 486", .{from});
                        } else {
                            ep.answer() catch |e| util.err("daemon: cannot answer: {s}", .{errorText(e)});
                        }
                    } else {
                        ring_deadline = util.monoMs() +
                            @as(u64, cfg.dial.ring_timeout_secs) * std.time.ms_per_s;
                        util.info("daemon: nothing here to answer; declining in {d}s", .{cfg.dial.ring_timeout_secs});
                    }
                    ep.destroyEvent(event);
                },
                .incoming_message => |msg| {
                    saveMessage(store, "in", msg.from_user, msg.body, false);
                    util.info("daemon: message from {s}: {s}", .{ msg.from_user, msg.body });
                    ep.destroyEvent(event);
                },
                .dtmf => |d| {
                    util.info("daemon: DTMF {c} from the far end", .{d});
                    ep.destroyEvent(event);
                },
                .socket_error => |e| {
                    util.err("daemon: socket: {s}", .{e});
                    ep.destroyEvent(event);
                },
                .remote_bye, .remote_cancel => {
                    ep.destroyEvent(event);
                    ep.remoteHangup();
                },
                .remote_bye_parked => ep.destroyEvent(event),
            }
        }

        // A caller nobody answered: the ring timeout is how long it rang.
        if (ring_deadline) |deadline| {
            if (util.monoMs() >= deadline) {
                if (ep.info().state != .idle) ep.decline(480);
                ring_deadline = null;
            }
        }

        const now_info = ep.info();
        if (now_info.state != prev.state) {
            switch (now_info.state) {
                .active => util.info("daemon: call with {s} is up", .{now_info.peer}),
                .idle => util.info("daemon: the call is over after {d}s", .{prev.duration_s}),
                else => {},
            }
        }
        prev = now_info;
    }

    if (ep.info().state != .idle) ep.hangup("answered");
    if (ep.isRegistered()) ep.unregister();
    util.info("daemon: stopped", .{});
    return 0;
}

// --- calls ------------------------------------------------------------------

fn cmdCall(allocator: std.mem.Allocator, cfg: *Config, store: *Store, target: []const u8, video: bool) !u8 {
    const ep = (try initEndpoint(allocator, cfg, store)) orelse return 1;
    defer ep.deinit();

    if (cfg.server.register) _ = ep.register() catch false;

    const number = try resolveTarget(allocator, cfg, target);
    defer allocator.free(number);

    util.info("calling {s}...", .{number});
    ep.placeCall(number, video) catch |e| {
        util.err("call failed: {s}", .{errorText(e)});
        return 1;
    };

    const reader = try LineReader.start(allocator);
    defer reader.stop();
    try callLoop(allocator, ep, store, reader);
    return 0;
}

/// Call the peer of the most recent call, the way a desk phone's redial key
/// works. A missed or received call counts too: redial after one is calling
/// back, which is what the key means on a handset.
fn cmdRedial(allocator: std.mem.Allocator, cfg: *Config, store: *Store) !u8 {
    const rec = store.lastCall() orelse {
        util.err("no calls yet, so there is nothing to redial", .{});
        return 1;
    };
    if (rec.peer.len == 0) {
        util.err("the last call has no number to redial", .{});
        return 1;
    }
    util.info("redialling {s}", .{rec.peer});
    return cmdCall(allocator, cfg, store, rec.peer, false);
}

fn errorText(e: anyerror) []const u8 {
    return switch (e) {
        error.Timeout => "no answer",
        error.Cancelled => "call cancelled",
        error.CallRejected => "call rejected by the far end",
        error.CallFailed => "call failed",
        error.AuthFailed => "authentication failed",
        error.BadSdp => "incompatible media (SDP)",
        error.MediaRejected => "far end rejected the media stream",
        error.MessageRejected => "message rejected",
        error.NoActiveCall => "no active call",
        error.NoWaitingCall => "no call waiting",
        error.TransferRejected => "transfer rejected by the far end",
        error.Busy => "already in a call",
        error.InvalidTarget => "invalid number or SIP address",
        else => @errorName(e),
    };
}

fn cmdSms(allocator: std.mem.Allocator, cfg: *Config, store: *Store, target: []const u8, words: []const []const u8) !u8 {
    var body = try joinWords(allocator, words);
    defer allocator.free(body);

    if (body.len == 0) {
        std.debug.print("Message to {s}: ", .{target});
        const line = readLine(allocator, 4096) catch null;
        if (line) |l| {
            allocator.free(body);
            body = l;
        }
    }
    if (body.len == 0) {
        util.err("empty message", .{});
        return 2;
    }

    const ep = (try initEndpoint(allocator, cfg, store)) orelse return 1;
    defer ep.deinit();
    if (cfg.server.register) _ = ep.register() catch false;

    const number = try resolveTarget(allocator, cfg, target);
    defer allocator.free(number);

    ep.sendMessage(number, body) catch |e| {
        util.err("could not send message: {s}", .{errorText(e)});
        return 1;
    };

    saveMessage(store, "out", peerOf(number), body, true);

    std.debug.print("sent to {s}: {s}\n", .{ number, body });
    return 0;
}

fn joinWords(allocator: std.mem.Allocator, words: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    for (words, 0..) |w, i| {
        if (i > 0) try out.append(' ');
        try out.appendSlice(w);
    }
    return out.toOwnedSlice();
}

/// The label a listing shows for a peer: `Ada Lovelace <1001>` when the cached
/// phone book owns the number, otherwise the number alone. Caller owns it.
fn peerLabel(allocator: std.mem.Allocator, book: ?*contacts_mod.Book, peer: []const u8) ![]u8 {
    if (book) |b| {
        if (b.findByNumber(peer)) |entry| {
            return std.fmt.allocPrint(allocator, "{s} <{s}>", .{ entry.name, peer });
        }
    }
    return allocator.dupe(u8, peer);
}

fn peerOf(target: []const u8) []const u8 {
    const uri = sip.parseUri(target) catch return target;
    return uri.user orelse target;
}

/// Persist a message, ignoring storage failures (the call/message already went out).
fn saveMessage(store: *Store, direction: []const u8, peer: []const u8, body: []const u8, read: bool) void {
    const dir = store.allocator.dupe(u8, direction) catch return;
    const peer_copy = store.allocator.dupe(u8, peer) catch {
        store.allocator.free(dir);
        return;
    };
    const body_copy = store.allocator.dupe(u8, body) catch {
        store.allocator.free(dir);
        store.allocator.free(peer_copy);
        return;
    };
    const id = store.allocator.dupe(u8, "") catch {
        store.allocator.free(dir);
        store.allocator.free(peer_copy);
        store.allocator.free(body_copy);
        return;
    };
    _ = store.addMessage(.{
        .id = id,
        .direction = dir,
        .peer = peer_copy,
        .body = body_copy,
        .ts_ms = util.nowMs(),
        .read = read,
    }) catch {};
}

fn cmdInbox(allocator: std.mem.Allocator, cfg: *Config, store: *Store, args: []const []const u8) !u8 {
    var peer: ?[]const u8 = null;
    var summarize = false;
    var find = std.ArrayList([]const u8).init(allocator);
    defer find.deinit();
    var finding = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--summarize")) {
            summarize = true;
        } else if (std.mem.eql(u8, a, "--find")) {
            finding = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            // Nothing else is a flag; keep it out of the words and the peer.
        } else if (finding) {
            try find.append(a);
        } else {
            peer = a;
        }
    }

    if (find.items.len > 0) {
        if (summarize) {
            util.err("--find lists matches; summarize one conversation with: voipdialer inbox <number> --summarize", .{});
            return 2;
        }
        return searchInbox(allocator, cfg, store, peer, find.items);
    }

    // One pass over the message list for the whole listing; the phone book is
    // opened once so each row can carry the name behind a number.
    const threads = try store.threadSummaries(allocator, &.{});
    defer {
        for (threads) |*t| t.deinit(allocator);
        allocator.free(threads);
    }

    if (threads.len == 0) {
        std.debug.print("No messages yet.\n", .{});
        return 0;
    }

    if (peer == null) {
        var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch null;
        defer if (book) |*b| b.deinit();

        std.debug.print("\nConversations ({d}):\n", .{threads.len});
        for (threads) |t| {
            const label = try peerLabel(allocator, if (book) |*b| b else null, t.peer);
            std.debug.print("  {s:<20} {d} message(s)", .{ label, t.count });
            if (t.unread > 0) std.debug.print(", {d} unread", .{t.unread});
            std.debug.print("   last: {s}\n", .{t.last_body});
            allocator.free(label);
        }
        std.debug.print("\nView one with: voipdialer inbox <number>\n", .{});
        return 0;
    }

    const msgs = try store.messagesWith(peer.?);
    defer {
        for (msgs) |*m| m.deinit(allocator);
        allocator.free(msgs);
    }
    if (msgs.len == 0) {
        std.debug.print("No messages with {s}.\n", .{peer.?});
        return 0;
    }

    var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch null;
    defer if (book) |*b| b.deinit();
    const label = try peerLabel(allocator, if (book) |*b| b else null, peer.?);
    defer allocator.free(label);
    std.debug.print("\nMessages with {s}\n", .{label});
    for (msgs) |m| {
        const when = try util.isoTime(allocator, m.ts_ms);
        defer allocator.free(when);
        const who = if (m.direction.len > 0 and m.direction[0] == 'i') "them" else "me  ";
        std.debug.print("{s} [{s}] {s}\n", .{ when, who, m.body });
    }
    // Only this conversation was read: the other threads keep their unread
    // count, which is what the listing above and the panel's badge show.
    store.markRead(peer.?);

    if (summarize) {
        var client = ai.Client.init(allocator, cfg);
        if (!client.available()) {
            std.debug.print("\nAI is not configured. Set ai.enabled and ai.api_key in dialer.toml.\n", .{});
            return 0;
        }
        var transcript = std.ArrayList(u8).init(allocator);
        defer transcript.deinit();
        for (msgs) |m| {
            const who = if (m.direction.len > 0 and m.direction[0] == 'i') "them" else "me";
            try transcript.writer().print("[{s}] {s}\n", .{ who, m.body });
        }
        std.debug.print("\nSummarizing...\n", .{});
        const summary = client.summarizeConversation(peer.?, transcript.items) catch |e| {
            util.err("summary failed: {s}", .{@errorName(e)});
            return 1;
        };
        defer allocator.free(summary);
        std.debug.print("\n{s}\n", .{summary});
    }
    return 0;
}

/// `inbox --find <words>`: messages holding every word, newest first. Unlike
/// the conversation listing, a match is judged on what was written, which is
/// the part of an inbox neither the peer list nor a summary shows.
fn searchInbox(
    allocator: std.mem.Allocator,
    cfg: *Config,
    store: *Store,
    peer: ?[]const u8,
    words: []const []const u8,
) !u8 {
    const total = store.messageCount();
    const msgs = try store.searchMessages(allocator, peer, words);
    defer {
        for (msgs) |*m| m.deinit(allocator);
        allocator.free(msgs);
    }

    const joined = try std.mem.join(allocator, " ", words);
    defer allocator.free(joined);

    if (msgs.len == 0) {
        std.debug.print("No messages match '{s}' ({d} stored).\n", .{ joined, total });
        return 0;
    }

    var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch null;
    defer if (book) |*b| b.deinit();

    std.debug.print("\n{d} of {d} messages match '{s}'\n", .{ msgs.len, total, joined });
    for (msgs) |m| {
        const when = try util.isoTime(allocator, m.ts_ms);
        defer allocator.free(when);
        const label = try peerLabel(allocator, if (book) |*b| b else null, m.peer);
        defer allocator.free(label);
        const who = if (m.direction.len > 0 and m.direction[0] == 'i') "them" else "me  ";
        std.debug.print("{s} [{s}] {s}  {s}\n", .{ when, who, label, m.body });
    }
    return 0;
}

/// Every word has to appear somewhere in the call - who it was with, how it
/// ended, the summary or the stored transcript - so `calls invoice` finds the
/// call where the word was said, not only the one with a matching number.
fn callMatches(rec: store_mod.CallRecord, words: []const []const u8) bool {
    for (words) |word| {
        if (std.ascii.indexOfIgnoreCase(rec.peer, word) != null) continue;
        if (std.ascii.indexOfIgnoreCase(rec.status, word) != null) continue;
        if (std.ascii.indexOfIgnoreCase(rec.summary, word) != null) continue;
        if (std.ascii.indexOfIgnoreCase(rec.transcript, word) != null) continue;
        return false;
    }
    return true;
}

/// The line that made a search match, for showing under a row: the line of the
/// summary or the stored transcript holding the most of the query's words, and
/// the first such line when two hold as many. Null when no single line holds
/// one - the words can still match the peer, or across different lines - and
/// the caller then shows no excerpt.
fn callMatchLine(rec: store_mod.CallRecord, words: []const []const u8) ?[]const u8 {
    if (words.len == 0) return null;
    var best: ?[]const u8 = null;
    var best_hits: usize = 0;
    for ([_][]const u8{ rec.summary, rec.transcript }) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            var hits: usize = 0;
            for (words) |word| {
                if (std.ascii.indexOfIgnoreCase(line, word) != null) hits += 1;
            }
            if (hits > best_hits) {
                best_hits = hits;
                best = line;
            }
        }
    }
    return best;
}

/// The first non-empty line of a summary, which is what the listing prints.
fn firstLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > 0) return line;
    }
    return null;
}

fn cmdCalls(allocator: std.mem.Allocator, cfg: *Config, store: *Store, args: []const []const u8) !u8 {
    _ = cfg;
    var limit: usize = 20;
    var query = std.ArrayList([]const u8).init(allocator);
    defer query.deinit();
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--limit") and i + 1 < args.len) {
            limit = std.fmt.parseInt(usize, args[i + 1], 10) catch 20;
            i += 1;
        } else {
            try query.append(a);
        }
    }

    if (store.calls.items.len == 0 and query.items.len == 0) {
        std.debug.print("No calls recorded yet.\n", .{});
        return 0;
    }

    // The search looks at the whole store, not just the `--limit` window, and
    // says how many calls it found before listing them.
    const total = store.calls.items.len;
    if (query.items.len > 0) {
        var matched: usize = 0;
        for (store.calls.items) |rec| {
            if (callMatches(rec, query.items)) matched += 1;
        }
        const joined = try std.mem.join(allocator, " ", query.items);
        defer allocator.free(joined);
        if (matched == 0) {
            std.debug.print("No calls match '{s}' ({d} recorded).\n", .{ joined, total });
            return 0;
        }
        std.debug.print("\n{d} of {d} calls match '{s}'\n", .{ matched, total, joined });
    }

    var shown: usize = 0;
    var cursor = store.calls.items.len;
    std.debug.print("\n{s:<6} {s:<17} {s:<12} {s:<10} {s}\n", .{ "id", "when", "peer", "duration", "status" });
    while (cursor > 0 and shown < limit) {
        cursor -= 1;
        const rec = store.calls.items[cursor];
        if (!callMatches(rec, query.items)) continue;
        shown += 1;
        const when = try util.isoTime(allocator, rec.started_ms);
        defer allocator.free(when);

        var dur = std.ArrayList(u8).init(allocator);
        defer dur.deinit();
        try util.writeDuration(dur.writer(), rec.duration_s);

        std.debug.print("{s:<6} {s:<17} {s:<12} {s:<10} {s}\n", .{
            rec.id[0..@min(rec.id.len, 6)],
            when,
            rec.peer,
            dur.items,
            rec.status,
        });
        const summary_line = firstLine(rec.summary);
        if (summary_line) |line| std.debug.print("        {s}\n", .{line});
        // The transcript already carries the per-side numbers, so the listing
        // shows them without a second copy in the call record.
        if (ai.transcriptTalkTime(rec.transcript)) |talk| {
            std.debug.print("        talk time: {s}\n", .{talk});
        }
        // How many times the transcriber ran for this call: one per utterance
        // with `ai.split_turns`, one per side without it.
        if (ai.transcriptTurns(rec.transcript)) |turns| {
            std.debug.print("        turns: {d}\n", .{turns});
        }
        // What matched, unless it is the line above anyway: a transcript line
        // is the useful one, since the summary's first line is already shown.
        if (query.items.len > 0) {
            if (callMatchLine(rec, query.items)) |line| {
                const already = summary_line != null and std.mem.eql(u8, summary_line.?, line);
                if (!already) std.debug.print("        match: {s}\n", .{line});
            }
        }
    }
    std.debug.print("\nFull summary: voipdialer summarize <id|last>\nTranscript:   voipdialer transcript <id|last>\n", .{});
    std.debug.print("Search:       voipdialer calls <words> - number, summary or what was said\n", .{});
    return 0;
}

/// `voipdialer transcript <id|last>`: the text already in the store, so it
/// needs no transcriber and no key, and it is the same text the panel shows.
fn cmdTranscript(allocator: std.mem.Allocator, cfg: *Config, store: *Store, args: []const []const u8) !u8 {
    _ = allocator;
    _ = cfg;
    if (args.len == 0) {
        util.err("usage: voipdialer transcript <id|last>", .{});
        return 2;
    }
    const call = findCall(store, args[0]) orelse {
        util.err("no such call '{s}'", .{args[0]});
        return 1;
    };
    const short = call.id[0..@min(call.id.len, 6)];
    if (call.transcript.len == 0) {
        util.err("call {s} has no transcript - `voipdialer summarize {s}` makes one when a transcriber is configured", .{ short, short });
        return 1;
    }
    std.debug.print("{s}", .{call.transcript});
    if (call.transcript[call.transcript.len - 1] != '\n') std.debug.print("\n", .{});
    return 0;
}

/// The call a transcript request means: `last`, an exact id, or the six
/// characters the `calls` listing prints (a prefix match, newest first).
fn findCall(store: *Store, which: []const u8) ?store_mod.CallRecord {
    if (std.mem.eql(u8, which, "last")) return store.lastCall();
    if (store.findCallById(which)) |rec| return rec;
    if (which.len == 0) return null;
    var i = store.calls.items.len;
    while (i > 0) {
        i -= 1;
        const rec = store.calls.items[i];
        if (std.mem.startsWith(u8, rec.id, which)) return rec;
    }
    return null;
}

fn cmdSummarize(allocator: std.mem.Allocator, cfg: *Config, store: *Store, args: []const []const u8) !u8 {
    const which = if (args.len > 0) args[0] else "last";

    const call = findCall(store, which) orelse {
        util.err("no such call '{s}'", .{which});
        return 1;
    };

    if (call.summary.len > 0 and !std.mem.eql(u8, which, "last")) {
        std.debug.print("{s}\n", .{call.summary});
        return 0;
    }

    var client = ai.Client.init(allocator, cfg);
    if (!client.canTranscribe()) {
        util.err("transcription is not configured (ai.transcribe_cmd, or ai.enabled and ai.api_key)", .{});
        return 1;
    }
    if (call.recording.len == 0) {
        util.err("call {s} has no recording to transcribe", .{call.id});
        return 1;
    }

    util.info("transcribing {s}...", .{call.recording});
    const transcript = client.transcribeWav(call.recording) catch |e| {
        util.err("transcription failed: {s}", .{@errorName(e)});
        return 1;
    };
    defer allocator.free(transcript);
    _ = store.updateCall(call.id, .{ .transcript = transcript });

    if (transcript.len == 0) {
        util.info("no speech detected in {s}", .{call.recording});
        return 0;
    }
    // The turns are also the transcriber runs, which is what a split
    // transcript costs more of.
    if (ai.transcriptTurns(transcript)) |turns| util.info("transcribed {d} turns", .{turns});

    // A local transcriber needs no key, so a transcript on its own is a
    // complete result here: only the summary needs the chat endpoint.
    if (!client.available()) {
        std.debug.print("\nTranscript:\n{s}\n\nNo summary: ai.api_key is empty.\n", .{transcript});
        return 0;
    }

    util.info("summarizing...", .{});
    const summary = client.summarizeTranscript(transcript, call.peer, call.duration_s) catch |e| {
        util.err("summary failed: {s}", .{@errorName(e)});
        return 1;
    };
    defer allocator.free(summary);
    _ = store.updateCall(call.id, .{ .summary = summary });

    std.debug.print("\nTranscript:\n{s}\n\nSummary:\n{s}\n", .{ transcript, summary });
    return 0;
}

// --- contacts ---------------------------------------------------------------

fn cmdContacts(allocator: std.mem.Allocator, cfg: *Config, args: []const []const u8) !u8 {
    const action = if (args.len > 0) args[0] else "list";

    var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch |e| {
        util.err("cannot open the contact cache: {s}", .{@errorName(e)});
        return 1;
    };
    defer book.deinit();

    if (std.mem.eql(u8, action, "sync") or std.mem.eql(u8, action, "import") or std.mem.eql(u8, action, "refresh")) {
        if (cfg.contacts.url.len == 0) {
            util.err("contacts.url is not set; add it to [contacts] in {s}", .{cfg.path});
            return 2;
        }
        util.info("fetching {s}...", .{cfg.contacts.url});
        var response = http.get(allocator, cfg.contacts.url, .{
            .verify_tls = cfg.contacts.tls_verify,
            .max_bytes = contacts_response_max,
        }) catch return 1;
        defer response.deinit(allocator);
        if (!response.ok()) {
            util.err("server returned HTTP {d}", .{response.status});
            return 1;
        }

        const entries = contacts_mod.parse(allocator, response.body) catch |e| {
            util.err("cannot parse contacts: {s}", .{@errorName(e)});
            return 1;
        };
        defer allocator.free(entries);
        if (entries.len == 0) {
            util.err("no contacts found in the {d}-byte response", .{response.body.len});
            const preview = std.mem.trim(u8, response.body[0..@min(response.body.len, 120)], " \t\r\n");
            std.debug.print("  starts with: {s}\n", .{preview});
            return 1;
        }

        book.replace(entries);
        book.save() catch |e| {
            util.err("cannot save the contact cache: {s}", .{@errorName(e)});
            return 1;
        };
        util.info("imported {d} contacts", .{book.count()});
        return 0;
    }

    if (std.mem.eql(u8, action, "add") or std.mem.eql(u8, action, "save")) {
        if (args.len < 2) {
            util.err("usage: voipdialer contacts add <number> [name]", .{});
            return 2;
        }
        const number = args[1];
        // A name holds spaces, so the rest of the words are joined back.
        const name = try std.mem.join(allocator, " ", args[2..]);
        defer allocator.free(name);

        book.upsert(name, number) catch |e| {
            util.err("cannot save the contact: {s}", .{@errorName(e)});
            return 1;
        };
        book.save() catch |e| {
            util.err("cannot save the contact cache: {s}", .{@errorName(e)});
            return 1;
        };
        util.info("{s} saved as {s}", .{ number, if (name.len == 0) number else name });
        return 0;
    }

    if (std.mem.eql(u8, action, "find")) {
        const query = if (args.len > 1) args[1] else "";
        if (query.len == 0) {
            util.err("usage: voipdialer contacts find <name>", .{});
            return 2;
        }
        var found: usize = 0;
        for (book.entries.items) |entry| {
            if (contacts_mod.nameMatches(entry.name, query) or std.mem.eql(u8, entry.number, query)) {
                std.debug.print("{s:<28} {s}\n", .{ entry.name, entry.number });
                found += 1;
            }
        }
        if (found == 0) util.warn("no contact matches '{s}'", .{query});
        return 0;
    }

    if (!std.mem.eql(u8, action, "list") and !std.mem.eql(u8, action, "ls")) {
        util.err("usage: voipdialer contacts [list | sync | find <name>]", .{});
        return 2;
    }

    if (book.count() == 0) {
        std.debug.print("No contacts cached. Run `voipdialer contacts sync`.\n", .{});
        return 0;
    }
    for (book.entries.items) |entry| {
        std.debug.print("{s:<28} {s}\n", .{ entry.name, entry.number });
    }
    return 0;
}

/// Turn a contact name into its number; anything dialable passes through.
/// The caller owns the returned string.
fn resolveTarget(allocator: std.mem.Allocator, cfg: *const Config, target: []const u8) ![]u8 {
    if (looksLikeDialTarget(target)) return allocator.dupe(u8, target);

    var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch
        return allocator.dupe(u8, target);
    defer book.deinit();
    if (book.find(target)) |entry| {
        util.info("{s}: dialling {s}", .{ target, entry.number });
        return allocator.dupe(u8, entry.number);
    }
    return allocator.dupe(u8, target);
}

fn looksLikeDialTarget(target: []const u8) bool {
    if (target.len == 0) return true;
    for (target) |c| {
        if (std.ascii.isDigit(c)) return true;
    }
    if (std.mem.indexOfScalar(u8, target, '@') != null) return true;
    if (std.ascii.startsWithIgnoreCase(target, "sip:")) return true;
    if (std.ascii.startsWithIgnoreCase(target, "sips:")) return true;
    return false;
}

// --- shell ------------------------------------------------------------------

fn cmdShell(allocator: std.mem.Allocator, cfg: *Config, store: *Store) !u8 {
    const ep = (try initEndpoint(allocator, cfg, store)) orelse return 1;
    defer ep.deinit();

    if (cfg.server.register) _ = ep.register() catch false;

    const reader = try LineReader.start(allocator);
    defer reader.stop();

    std.debug.print(
        \\
        \\voipdialer {s} - type 'help' for commands
        \\SIP {s}@{s} from {s}:{d}{s}
        \\
        \\
    , .{
        version,
        cfg.localNumber(),
        cfg.sipDomain(),
        ep.localUri(),
        ep.sip_port,
        if (ep.isRegistered()) " (registered)" else "",
    });

    var prompted = false;

    while (true) {
        ep.pump();

        // While a call is running, callLoop consumes events instead.
        if (ep.waitEvent(120)) |event| {
            switch (event) {
                .incoming_call => |call| {
                    const ev = event;
                    std.debug.print("\nIncoming call from {s}{s}\n", .{
                        if (call.display.len > 0) call.display else call.from_user,
                        if (call.from_user.len > 0 and call.display.len > 0) "" else "",
                    });
                    const auto = cfg.dial.auto_answer;
                    if (auto) {
                        ep.answer() catch |e| util.err("cannot answer: {s}", .{errorText(e)});
                        if (ep.info().state == .active) {
                            ep.destroyEvent(ev);
                            try callLoop(allocator, ep, store, reader);
                            prompted = false;
                            continue;
                        }
                    } else {
                        std.debug.print("  type 'answer' or 'decline'\n", .{});
                    }
                    ep.destroyEvent(ev);
                    prompted = false;
                },
                .incoming_message => |msg| {
                    const ev = event;
                    saveMessage(store, "in", msg.from_user, msg.body, false);
                    // Print while the event still owns the message fields;
                    // destroyEvent frees them.
                    std.debug.print("\nSMS from {s}: {s}\n", .{ msg.from_user, msg.body });
                    ep.destroyEvent(ev);
                    prompted = false;
                },
                .remote_bye, .remote_cancel => {
                    ep.destroyEvent(event);
                },
                .remote_bye_parked => {
                    // Only the call behind the active one ended.
                    ep.destroyEvent(event);
                },
                .dtmf => |d| {
                    ep.destroyEvent(event);
                    std.debug.print("\nDTMF from peer: {c}\n", .{d});
                    prompted = false;
                },
                .socket_error => |e| {
                    util.err("socket: {s}", .{e});
                    ep.destroyEvent(event);
                },
            }
        }

        if (!prompted) {
            std.debug.print("voipdialer> ", .{});
            prompted = true;
        }

        const line = reader.next(60) orelse continue;
        defer allocator.free(line);
        if (line.len == 0) {
            prompted = false;
            continue;
        }
        prompted = false;

        var words = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = words.next() orelse continue;

        if (std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "exit")) {
            if (ep.info().state != .idle) ep.hangup("answered");
            break;
        } else if (std.mem.eql(u8, cmd, "help")) {
            printShellHelp();
        } else if (std.mem.eql(u8, cmd, "status")) {
            printStatus(ep, store);
        } else if (std.mem.eql(u8, cmd, "calls")) {
            _ = try cmdCalls(allocator, cfg, store, &.{});
        } else if (std.mem.eql(u8, cmd, "transcript")) {
            const which = words.next() orelse "last";
            _ = try cmdTranscript(allocator, cfg, store, &.{which});
        } else if (std.mem.eql(u8, cmd, "contacts") or std.mem.eql(u8, cmd, "phonebook")) {
            var rest_buf: [2][]const u8 = undefined;
            var n: usize = 0;
            while (words.next()) |w| {
                if (n >= rest_buf.len) break;
                rest_buf[n] = w;
                n += 1;
            }
            _ = try cmdContacts(allocator, cfg, rest_buf[0..n]);
        } else if (std.mem.eql(u8, cmd, "inbox")) {
            var rest_buf: [8][]const u8 = undefined;
            var n: usize = 0;
            while (words.next()) |w| {
                if (n >= rest_buf.len) break;
                rest_buf[n] = w;
                n += 1;
            }
            _ = try cmdInbox(allocator, cfg, store, rest_buf[0..n]);
        } else if (std.mem.eql(u8, cmd, "register")) {
            if (ep.register() catch false) {
                std.debug.print("registered\n", .{});
            } else {
                std.debug.print("registration failed\n", .{});
            }
        } else if (std.mem.eql(u8, cmd, "sms") or std.mem.eql(u8, cmd, "text")) {
            const target = words.next() orelse {
                std.debug.print("usage: sms <number> <message>\n", .{});
                continue;
            };
            var rest = std.ArrayList([]const u8).init(allocator);
            defer rest.deinit();
            while (words.next()) |w| try rest.append(w);

            var body = try joinWords(allocator, rest.items);
            defer allocator.free(body);
            if (body.len == 0) {
                std.debug.print("message: ", .{});
                if (reader.next(60_000)) |typed| {
                    allocator.free(body);
                    body = typed;
                }
            }
            if (body.len == 0) continue;

            const number = try resolveTarget(allocator, cfg, target);
            defer allocator.free(number);
            ep.sendMessage(number, body) catch |e| {
                std.debug.print("send failed: {s}\n", .{errorText(e)});
                continue;
            };
            saveMessage(store, "out", peerOf(number), body, true);
            std.debug.print("sent\n", .{});
        } else if (std.mem.eql(u8, cmd, "call") or std.mem.eql(u8, cmd, "video") or
            std.mem.eql(u8, cmd, "dial") or std.mem.eql(u8, cmd, "redial") or std.mem.eql(u8, cmd, "r"))
        {
            const with_video = std.mem.eql(u8, cmd, "video");
            const redial = std.mem.eql(u8, cmd, "redial") or std.mem.eql(u8, cmd, "r");
            var target: ?[]const u8 = null;
            if (redial) {
                if (store.lastCall()) |rec| {
                    target = rec.peer;
                } else {
                    std.debug.print("no calls yet, so there is nothing to redial\n", .{});
                    continue;
                }
            } else {
                while (words.next()) |w| {
                    if (std.mem.eql(u8, w, "--video")) continue;
                    target = w;
                }
            }
            if (target == null or target.?.len == 0) {
                std.debug.print("usage: call <number|sip:user@domain>\n", .{});
                continue;
            }
            std.debug.print("{s} {s}...\n", .{ if (redial) "redialling" else "calling", target.? });
            const number = try resolveTarget(allocator, cfg, target.?);
            defer allocator.free(number);
            ep.placeCall(number, with_video) catch |e| {
                std.debug.print("call failed: {s}\n", .{errorText(e)});
                continue;
            };
            try callLoop(allocator, ep, store, reader);
        } else if (std.mem.eql(u8, cmd, "answer")) {
            ep.answer() catch |e| std.debug.print("cannot answer: {s}\n", .{errorText(e)});
            if (ep.info().state == .active) {
                try callLoop(allocator, ep, store, reader);
            }
        } else if (std.mem.eql(u8, cmd, "decline")) {
            ep.decline(486);
        } else if (std.mem.eql(u8, cmd, "hangup")) {
            ep.hangup("answered");
        } else if (std.mem.eql(u8, cmd, "summarize")) {
            const which = words.next() orelse "last";
            _ = try cmdSummarize(allocator, cfg, store, &.{which});
        } else {
            std.debug.print("unknown command '{s}' (try 'help')\n", .{cmd});
        }
    }

    if (ep.isRegistered()) ep.unregister();
    return 0;
}

/// The WebView2 host that ships beside the backend: `VoIPDialer.exe` in the same
/// folder. Null when there is none - a plain `zig build` has only the console
/// binary - and `gui` says the window is missing instead of opening a browser.
fn windowsHost(allocator: std.mem.Allocator, exe: []const u8) !?[]u8 {
    const dir = std.fs.path.dirname(exe) orelse return null;
    const path = try std.fs.path.join(allocator, &.{ dir, "VoIPDialer.exe" });
    // A file system that ignores case - Windows - hands the console binary the
    // same path as the window when it is named `voipdialer.exe`, so it would
    // find itself here and spawn the dialer again instead of a window. The
    // packaged app names its backend `voipdialer-backend.exe`, which is a
    // different file from `VoIPDialer.exe` and is what this looks beside.
    if (std.ascii.eqlIgnoreCase(path, exe)) {
        allocator.free(path);
        return null;
    }
    if (std.fs.cwd().access(path, .{})) |_| {
        return path;
    } else |_| {
        allocator.free(path);
        return null;
    }
}

/// Start the desktop window and stay with it, the way `gui` stays with the
/// Quickshell panel: closing the window ends the command. The config this run
/// resolved travels in `VOIPDIALER_CONFIG`, so `gui --config X` opens the
/// account the command line named rather than the one next to the app.
fn runWindowsHost(allocator: std.mem.Allocator, cfg: *const Config, host: []const u8) !u8 {
    var env = try std.process.getEnvMap(allocator);
    defer env.deinit();
    try env.put("VOIPDIALER_CONFIG", cfg.path);

    var child = std.process.Child.init(&[_][]const u8{host}, allocator);
    child.env_map = &env;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    child.spawn() catch |e| {
        util.err("cannot start {s}: {s}", .{ host, @errorName(e) });
        return 1;
    };
    util.info("opening the VoIP Dialer window ({s})", .{host});
    const term = child.wait() catch |e| {
        util.err("cannot wait for {s}: {s}", .{ host, @errorName(e) });
        return 1;
    };
    return switch (term) {
        .Exited => |code| code,
        else => 0,
    };
}

// --- GUI (Quickshell panel, or the browser panel) ---------------------------

/// Start the Quickshell panel. The GUI itself is `gui/shell.qml`, a Quickshell
/// config that keeps a `voipdialer ipc` child alive, so this only has to find
/// the QML, hand quickshell the path, and tell the child which binary and
/// config to use. Quickshell runs on Wayland only: on Windows the GUI is the
/// desktop app, `VoIPDialer.exe`, and elsewhere a missing `qs` falls back to
/// the browser panel.
fn cmdGui(allocator: std.mem.Allocator, cfg: *Config) !u8 {
    // Windows has no quickshell: the panel is its own WebView2 window,
    // `VoIPDialer.exe`, which starts the backend itself. `gui` opens that
    // window and nothing else - a browser tab is not the app - so a build
    // without the window says how to get it rather than falling back.
    if (builtin.os.tag == .windows) {
        const exe = std.fs.selfExePathAlloc(allocator) catch |e| {
            util.err("cannot locate the voipdialer binary: {s}", .{@errorName(e)});
            return 1;
        };
        defer allocator.free(exe);
        const host = try windowsHost(allocator, exe);
        if (host) |path| {
            defer allocator.free(path);
            return runWindowsHost(allocator, cfg, path);
        }
        util.err("no VoIPDialer.exe beside the dialer: the Windows GUI is that window - run the installer, or build it with build-windows.ps1", .{});
        return 1;
    }

    // The dialer this panel starts - Quickshell's `ipc` child, or the browser
    // panel's - binds `server.local_port`, so a port another instance holds is
    // refused here too, before quickshell is spawned. There is no URL to print
    // yet, so the win is a reason on the terminal instead of a panel whose
    // dialer dies of AddressInUse as it appears.
    if (panel.warnIfPortInUse(cfg)) return 1;

    const exe = std.fs.selfExePathAlloc(allocator) catch |e| {
        util.err("cannot locate the voipdialer binary: {s}", .{@errorName(e)});
        return 1;
    };
    defer allocator.free(exe);

    const gui_dir = panel.findGuiDir(allocator, exe, "shell.qml") catch |e| switch (e) {
        error.GuiNotFound => {
            util.err("GUI not found: run ./install.sh, or set VOIPDIALER_GUI to the gui directory", .{});
            return 1;
        },
        else => return e,
    };
    defer allocator.free(gui_dir);

    var env = try std.process.getEnvMap(allocator);
    defer env.deinit();
    try env.put("VOIPDIALER_BIN", exe);
    try env.put("VOIPDIALER_CONFIG", cfg.path);
    // The panel exits when this pid is gone: SIGKILL cannot be forwarded, so a
    // launcher killed that way would otherwise leave it orphaned with nothing
    // left to close it. POSIX only - there is no quickshell on Windows.
    if (builtin.os.tag != .windows) {
        var pid_buf: [24]u8 = undefined;
        try env.put("VOIPDIALER_LAUNCHER_PID", try std.fmt.bufPrint(&pid_buf, "{d}", .{std.os.linux.getpid()}));
    }

    var child = std.process.Child.init(&[_][]const u8{ "qs", "-p", gui_dir }, allocator);
    child.env_map = &env;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    // Quickshell is this process's child: when `voipdialer gui` is killed, the
    // panel would be reparented to init and outlive its launcher, keeping the
    // dialer (and its respawns) alive. Catch the catchable termination signals
    // and pass them on so closing the launcher closes the panel.
    // POSIX only: std.posix.Sigaction is `void` on Windows. The condition is
    // comptime-known, so this block is not analysed for a Windows target.
    if (builtin.os.tag != .windows) {
        const act = std.posix.Sigaction{
            .handler = .{ .handler = forwardToPanel },
            .mask = std.posix.empty_sigset,
            .flags = 0,
        };
        for ([_]u6{ std.posix.SIG.TERM, std.posix.SIG.INT, std.posix.SIG.HUP }) |sig| {
            std.posix.sigaction(sig, &act, null);
        }
    }

    // `spawn` does not report a missing executable on every platform - the
    // exec failure arrives from `wait` - so look for `qs` first: without it
    // there is nothing to start and the browser panel is the fallback.
    if (!util.commandExists(allocator, "qs")) {
        util.info("quickshell (qs) is not installed - opening the browser panel instead", .{});
        return panel.run(allocator, cfg);
    }

    util.info("opening the panel from {s}", .{gui_dir});
    child.spawn() catch |e| switch (e) {
        error.FileNotFound => {
            util.info("quickshell (qs) is not installed - opening the browser panel instead", .{});
            return panel.run(allocator, cfg);
        },
        else => {
            util.err("cannot start quickshell: {s}", .{@errorName(e)});
            return 1;
        },
    };
    // `Child.id` is a pid on POSIX and a process HANDLE on Windows; either fits
    // in the usize the atomic holds.
    panel_pid.store(if (builtin.os.tag == .windows) @intFromPtr(child.id) else @intCast(child.id), .release);

    const term = child.wait() catch |e| {
        panel_pid.store(0, .release);
        util.err("cannot wait for quickshell: {s}", .{@errorName(e)});
        return 1;
    };
    panel_pid.store(0, .release);

    const forwarded = panel_signal.load(.acquire);
    if (forwarded != 0) return 128 + forwarded;

    return switch (term) {
        .Exited => |code| code,
        else => 0,
    };
}

/// Quickshell's pid while it runs, and the signal this process was asked to
/// die with, for `forwardToPanel`. Written from a signal handler, so both are
/// plain atomics and the handler only calls async-signal-safe code.
var panel_pid = std.atomic.Value(usize).init(0);
var panel_signal = std.atomic.Value(u8).init(0);

fn forwardToPanel(sig: i32) callconv(.c) void {
    panel_signal.store(@intCast(sig), .release);
    const pid = panel_pid.load(.acquire);
    if (pid > 0) std.posix.kill(@intCast(pid), @intCast(sig)) catch {};
}

// --- IPC (GUI frontend) -----------------------------------------------------

/// Machine-readable control loop for the Quickshell frontend: one JSON object
/// per line on stdout, one command per line on stdin. Human-readable logging
/// still goes to stderr through `util`.
/// Runs on the input thread. The command loop is parked inside `placeCall()`
/// while an INVITE is out, so this is the only place a hang-up can reach the
/// endpoint in time to CANCEL a call that is still ringing.
fn ipcInputHook(ctx: ?*anyopaque, line: []const u8) void {
    const ep: *Endpoint = @ptrCast(@alignCast(ctx orelse return));
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const cmd = words.next() orelse return;
    if (std.mem.eql(u8, cmd, "hangup") or std.mem.eql(u8, cmd, "cancel") or
        std.mem.eql(u8, cmd, "end")) ep.requestCancel();
}

fn cmdIpc(allocator: std.mem.Allocator, cfg: *Config, store: *Store) !u8 {
    // Strings applied from the panel's Setup tab live here, so `cfg` never owns
    // memory it would have to free one field at a time.
    var edit_arena = std.heap.ArenaAllocator.init(allocator);
    defer edit_arena.deinit();

    var ep = (try initEndpoint(allocator, cfg, store)) orelse return 1;
    // Saving settings rebuilds the endpoint in place, so the deferred cleanup
    // has to know whether `ep` currently points at a live one.
    var ep_live = true;
    defer if (ep_live) ep.deinit();

    const reader = try LineReader.start(allocator);
    defer reader.stop();
    // Saving settings rebuilds the endpoint, so this pointer is refreshed at
    // the top of every pass rather than captured once here.
    reader.hook = ipcInputHook;
    reader.hook_ctx = ep;

    const out = std.io.getStdOut().writer();
    try ipcEvent2(out, "ready", "account", cfg.localNumber(), "domain", cfg.sipDomain());

    // The panel has no terminal, so a video setup this machine cannot run is
    // said on the page instead of only in the log the host hides.
    if (cfg.video.enabled) {
        if (video_mod.missingTool(allocator, cfg.video.display)) |tool| {
            const text = try std.fmt.allocPrint(
                allocator,
                "video is enabled but {s} was not found - install it, or copy it beside the dialer; calls still connect without video",
                .{tool},
            );
            defer allocator.free(text);
            try out.writeAll("{\"type\":\"event\",\"event\":\"video_unavailable\",\"message\":");
            try writeJsonString(out, text);
            // The Windows build can fetch the tools itself, and the page turns
            // that into a `get video` button; elsewhere the sentence is all
            // there is to say.
            try out.writeAll(if (video_mod.canFetchTools()) ",\"fetch\":true}\n" else "}\n");
        }
    }

    // Registering waits on the server, and the wait used to come before `ready`:
    // a server that never answered kept the panel blank for the whole 8 s
    // timeout, with the messages and calls already in the store unreadable
    // behind it. The attempt now runs on the first pass that finds nothing
    // queued, so the panel paints and its opening commands are answered first.
    var register_pending = cfg.server.register;

    // Only state changes are written, so the GUI repaints instead of polling.
    var last_state: []u8 = try allocator.dupe(u8, "");
    defer allocator.free(last_state);
    var force_state = false;
    var job: ?*Job = null;
    // The last download progress the page was told, so only a whole percent is
    // written and a fast download does not crowd real events out of the buffer.
    var reported_got: u64 = 0;
    var reported_percent: u64 = 0;

    while (true) {
        reader.hook_ctx = ep;
        ep.pump();

        // Queued messages finish inside pump(); tell the panel each verdict.
        while (ep.nextOutboxReport()) |report_in| {
            var report = report_in;
            defer report.deinit(allocator);
            switch (report) {
                .sent => |s| {
                    saveMessage(store, "out", s.peer, s.body, true);
                    // A 202 is not a delivery receipt, so the panel is told
                    // which verdict the server gave instead of assuming one.
                    try out.writeAll("{\"type\":\"event\",\"event\":\"message_sent\",\"peer\":");
                    try writeJsonString(out, s.peer);
                    try out.writeAll(",\"text\":");
                    try writeJsonString(out, s.body);
                    try out.writeAll(if (s.delivered) ",\"delivered\":true}\n" else ",\"delivered\":false}\n");
                    try ipcThreads(allocator, store, out, "");
                },
                .failed => |f| {
                    try out.writeAll("{\"type\":\"event\",\"event\":\"message_failed\",\"peer\":");
                    try writeJsonString(out, f.peer);
                    try out.writeAll(",\"message\":");
                    try writeJsonString(out, f.message);
                    try out.writeAll(",\"text\":");
                    try writeJsonString(out, f.body);
                    try out.writeAll("}\n");
                },
            }
        }

        if (job) |j| {
            if (j.done.load(.acquire)) {
                try emitJobResult(out, j);
                j.destroy();
                job = null;
                reported_got = 0;
                reported_percent = 0;
            } else if (j.kind == .video_tools) {
                const got = j.download_got.load(.acquire);
                const total = j.download_total.load(.acquire);
                if (got > reported_got) {
                    const percent: u64 = if (total > 0) @min(100, got * 100 / total) else 0;
                    if ((total > 0 and percent != reported_percent) or got >= reported_got + (4 << 20)) {
                        try out.print("{{\"type\":\"video_tools\",\"state\":\"progress\",\"bytes\":{d},\"total\":{d}}}\n", .{ got, total });
                        reported_got = got;
                        reported_percent = percent;
                    }
                }
            }
        }

        while (ep.waitEvent(0)) |event| {
            switch (event) {
                .incoming_call => |call| {
                    const ev = event;
                    // The endpoint already answered a third caller with 486, so
                    // this one was accepted: a new call, or call waiting while
                    // a call is up (answering parks the current one).
                    try ipcEvent2(out, "incoming_call", "from", call.from_user, "display", call.display);
                    if (cfg.dial.auto_answer) ep.answer() catch |e| {
                        util.err("cannot auto-answer: {s}", .{errorText(e)});
                    };
                    ep.destroyEvent(ev);
                },
                .incoming_message => |msg| {
                    const ev = event;
                    saveMessage(store, "in", msg.from_user, msg.body, false);
                    try ipcEvent2(out, "message", "from", msg.from_user, "text", msg.body);
                    ep.destroyEvent(ev);
                },
                .remote_bye, .remote_cancel => {
                    ep.destroyEvent(event);
                    if (ep.info().state != .idle) {
                        ep.remoteHangup();
                        try ipcEvent(out, "remote_hangup");
                    }
                },
                .remote_bye_parked => {
                    ep.destroyEvent(event);
                    ep.remoteParkedHangup();
                    try ipcEvent(out, "waiting_ended");
                },
                .dtmf => |digit| {
                    ep.destroyEvent(event);
                    var buf: [1]u8 = .{if (digit < 10) '0' + digit else if (digit == 10) '*' else '#'};
                    try ipcEventField(out, "dtmf", "digit", &buf);
                },
                .socket_error => |message| {
                    defer ep.destroyEvent(event);
                    try ipcEventField(out, "error", "message", message);
                },
            }
        }

        const state = try ipcState(allocator, ep, store);
        defer allocator.free(state);
        if (force_state or !std.mem.eql(u8, state, last_state)) {
            force_state = false;
            allocator.free(last_state);
            last_state = try allocator.dupe(u8, state);
            try out.writeAll(state);
            try out.writeByte('\n');
        }

        const queued = reader.next(50);
        if (queued == null) {
            // EOF ends the loop only once the queue is empty: a piped script
            // is already at EOF when the first command runs, and checking
            // `isClosed` at the top of the loop threw the rest away.
            if (reader.isClosed()) break;
            if (register_pending) {
                register_pending = false;
                // A refused registration is the more urgent thing the page can
                // say, so its sentence is written as soon as the attempt ends.
                if (!(ep.register() catch false)) {
                    try ipcEventField(out, "register_failed", "message", ep.registerFailure());
                }
            }
            continue;
        }
        const line = queued.?;
        defer allocator.free(line);

        var words = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = words.next() orelse continue;

        if (std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "exit")) break;
        if (std.mem.eql(u8, cmd, "call") or std.mem.eql(u8, cmd, "dial")) {
            const target = words.next() orelse {
                try ipcEventField(out, "error", "message", "usage: call <number|sip:user@domain>");
                continue;
            };
            const number = try resolveTarget(allocator, cfg, target);
            defer allocator.free(number);
            // `placeCall()` waits for the final response inside this thread, so
            // the state it sets is only written once the call is up or dead:
            // the panel got nothing at all for the whole ring, which made the
            // Call button look like it had done nothing. Say a call is going
            // out before that wait starts, then force the real state out
            // afterwards so a failed attempt clears it again.
            const dialing = try ipcStateLine(allocator, ep, store, "dialing", number);
            defer allocator.free(dialing);
            try out.print("{s}\n", .{dialing});
            force_state = true;
            ep.placeCall(number, false) catch |e| {
                // A hang-up while the call was still going out is not a
                // failure to report: the panel asked for it.
                if (e != error.Cancelled) try ipcEventField(out, "error", "message", errorText(e));
                continue;
            };
        } else if (std.mem.eql(u8, cmd, "answer")) {
            ep.answer() catch |e| try ipcEventField(out, "error", "message", errorText(e));
        } else if (std.mem.eql(u8, cmd, "decline")) {
            ep.decline(486);
        } else if (std.mem.eql(u8, cmd, "hangup")) {
            ep.hangup("answered");
        } else if (std.mem.eql(u8, cmd, "mute")) {
            _ = ep.mute();
        } else if (std.mem.eql(u8, cmd, "mic") or std.mem.eql(u8, cmd, "speaker")) {
            // The panel's sliders: percent, clamped, no round trip needed.
            const percent = std.fmt.parseInt(u8, words.next() orelse "", 10) catch {
                try ipcEventField(out, "error", "message", "usage: mic|speaker <0-100>");
                continue;
            };
            if (percent > 100) {
                try ipcEventField(out, "error", "message", "volume is 0-100");
                continue;
            }
            const device = if (std.mem.eql(u8, cmd, "mic")) "mic" else "speaker";
            if (std.mem.eql(u8, cmd, "mic")) ep.setMicVolume(percent) else ep.setSpeakerVolume(percent);
            var value_buf: [8]u8 = undefined;
            const value = try std.fmt.bufPrint(&value_buf, "{d}", .{percent});
            try ipcEvent2(out, "volume", "device", device, "value", value);
        } else if (std.mem.eql(u8, cmd, "contact")) {
            // `contact add <number> [name]`: the name is the rest of the line,
            // so a name with spaces needs no quoting.
            const args = ipcRest(line, cmd);
            var it = std.mem.tokenizeScalar(u8, args, ' ');
            const action = it.next() orelse "";
            const number = it.next() orelse "";
            if (!std.mem.eql(u8, action, "add") or number.len == 0) {
                try ipcEventField(out, "error", "message", "usage: contact add <number> [name]");
                continue;
            }
            const after = std.mem.indexOf(u8, args, number) orelse args.len;
            const name = std.mem.trim(u8, args[after + number.len ..], " \t");

            var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            defer book.deinit();
            book.upsert(name, number) catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            book.save() catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            try ipcEvent2(out, "contact_added", "number", number, "name", if (name.len == 0) number else name);
        } else if (std.mem.eql(u8, cmd, "hold")) {
            if (ep.toggleHold()) |_| {
                force_state = true;
            } else |e| {
                try ipcEventField(out, "error", "message", errorText(e));
            }
        } else if (std.mem.eql(u8, cmd, "swap")) {
            if (ep.swap()) |_| {
                force_state = true;
            } else |e| {
                try ipcEventField(out, "error", "message", errorText(e));
            }
        } else if (std.mem.eql(u8, cmd, "transfer")) {
            const target = words.next() orelse {
                try ipcEventField(out, "error", "message", "usage: transfer <number|sip:user@domain>");
                continue;
            };
            const number = try resolveTarget(allocator, cfg, target);
            defer allocator.free(number);
            if (ep.transfer(number)) |_| {
                force_state = true;
                try ipcEventField(out, "transfer_ok", "to", target);
            } else |e| {
                try ipcEventField(out, "error", "message", errorText(e));
            }
        } else if (std.mem.eql(u8, cmd, "record")) {
            if (ep.info().state == .active) {
                _ = ep.toggleRecording();
                force_state = true;
            } else {
                try ipcEventField(out, "error", "message", "no active call");
            }
        } else if (std.mem.eql(u8, cmd, "dtmf") or
            (cmd.len > 1 and cmd[0] == 'd' and std.ascii.isDigit(cmd[1])))
        {
            const digits = if (std.mem.eql(u8, cmd, "dtmf"))
                (words.next() orelse "")
            else
                cmd[1..];
            if (digits.len > 0) ep.sendDtmf(digits);
        } else if (std.mem.eql(u8, cmd, "register")) {
            if (ep.register() catch false) {
                try ipcEvent(out, "registered");
            } else {
                try ipcEventField(out, "register_failed", "message", ep.registerFailure());
            }
        } else if (std.mem.eql(u8, cmd, "status")) {
            force_state = true;
        } else if (std.mem.eql(u8, cmd, "contacts")) {
            try ipcContacts(allocator, cfg, out, ipcRest(line, cmd));
        } else if (std.mem.eql(u8, cmd, "threads")) {
            try ipcThreads(allocator, store, out, ipcRest(line, cmd));
        } else if (std.mem.eql(u8, cmd, "thread")) {
            // The whole rest of the line, so a contact name with spaces works,
            // and resolved the way `sms` resolves it: a conversation lives under
            // the number, which is where a message sent from it is stored.
            const asked = std.mem.trim(u8, ipcRest(line, cmd), " \t");
            if (asked.len == 0) {
                try ipcEventField(out, "error", "message", "usage: thread <peer>");
                continue;
            }
            const peer = try resolveTarget(allocator, cfg, asked);
            defer allocator.free(peer);
            try ipcThread(allocator, store, out, asked, peer);
        } else if (std.mem.eql(u8, cmd, "sms")) {
            const rest = ipcRest(line, cmd);
            const split = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
            const peer = rest[0..split];
            const body = std.mem.trim(u8, rest[split..], " \t");
            if (peer.len == 0 or body.len == 0) {
                try ipcEventField(out, "error", "message", "usage: sms <peer> <text>");
                continue;
            }
            const number = try resolveTarget(allocator, cfg, peer);
            defer allocator.free(number);
            // Queued: the panel keeps working while the server answers. The
            // message is stored when `message_sent` comes back.
            ep.queueMessage(number, body) catch |e| {
                try ipcEventField(out, "error", "message", errorText(e));
                continue;
            };
            try out.writeAll("{\"type\":\"sms\",\"peer\":");
            try writeJsonString(out, peerOf(number));
            try out.writeAll("}\n");
        } else if (std.mem.eql(u8, cmd, "settings")) {
            const json = settings.toJson(allocator, cfg) catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            defer allocator.free(json);
            // The picker's device lists travel with the settings, so opening
            // the tab is one round trip and a rescan is just asking again.
            var capture = devices.detect(allocator, true);
            defer capture.deinit();
            var playback = devices.detect(allocator, false);
            defer playback.deinit();
            try out.writeAll("{\"type\":\"settings\",\"path\":");
            try writeJsonString(out, cfg.path);
            try out.writeAll(",\"settings\":");
            try out.writeAll(json);
            try out.writeAll(",\"capture_devices\":");
            try ipcDeviceList(out, capture.items);
            try out.writeAll(",\"playback_devices\":");
            try ipcDeviceList(out, playback.items);
            try out.writeAll("}\n");
        } else if (std.mem.eql(u8, cmd, "save-settings")) {
            // Apply onto a copy first: a rejected object must leave both the
            // running config and the file untouched.
            var next = cfg.*;
            settings.apply(&next, edit_arena.allocator(), ipcRest(line, cmd)) catch |e| {
                const message = if (e == error.InvalidSettings)
                    "settings rejected - check the values"
                else
                    @errorName(e);
                try ipcEventField(out, "error", "message", message);
                continue;
            };
            settings.save(&next) catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            // The message store holds the old data directory open, so moving
            // it is the one change only a new process can make.
            const moved_data = !std.mem.eql(u8, cfg.storage.dir, next.storage.dir);
            cfg.* = next;
            if (moved_data) {
                try ipcEvent(out, "settings_saved");
                break;
            }
            // The file and the running config now agree. The endpoint is torn
            // down and rebuilt from the new values, so the panel keeps its
            // connection instead of restarting the dialer child.
            ep.deinit();
            ep_live = false;
            ep = Endpoint.init(allocator, cfg, store) catch |e| {
                // Something about the new values cannot be opened (an
                // unresolvable host, say). The file is saved, so fall back to
                // the old behaviour: report it and let the panel restart us.
                try ipcEventField(out, "error", "message", errorText(e));
                try ipcEvent(out, "settings_saved");
                break;
            };
            ep_live = true;
            const re_registered = if (cfg.server.register) (ep.register() catch false) else true;
            force_state = true;
            try ipcEvent2(out, "settings_applied", "account", cfg.localNumber(), "domain", cfg.sipDomain());
            // Last, so a rejected registration stays on the notice line instead
            // of being replaced by `settings applied`.
            if (!re_registered) try ipcEventField(out, "register_failed", "message", ep.registerFailure());
        } else if (std.mem.eql(u8, cmd, "history")) {
            // `history [n] [words]`: a leading number is the limit, everything
            // after it searches the way `voipdialer calls <words>` does.
            var limit: usize = 20;
            var query = std.ArrayList([]const u8).init(allocator);
            defer query.deinit();
            if (words.next()) |first| {
                if (std.fmt.parseInt(usize, first, 10)) |n| {
                    limit = n;
                } else |_| {
                    try query.append(first);
                }
            }
            while (words.next()) |word| try query.append(word);
            try ipcHistory(store, out, limit, query.items);
        } else if (std.mem.eql(u8, cmd, "transcript")) {
            const which = words.next() orelse {
                try ipcEventField(out, "error", "message", "usage: transcript <id|last>");
                continue;
            };
            try ipcTranscript(store, out, which);
        } else if (std.mem.eql(u8, cmd, "probe")) {
            try ipcProbe(allocator, cfg, out);
        } else if (std.mem.eql(u8, cmd, "video-tools")) {
            // The page's `get video` button: the same ffmpeg download the
            // installer offers, run on the background thread so a 120 MB
            // download never stalls the control channel.
            if (job != null) {
                try ipcEventField(out, "error", "message", "a background job is already running");
                continue;
            }
            if (!video_mod.canFetchTools()) {
                try ipcEventField(out, "error", "message", "video tools are fetched on Windows only - install ffmpeg and ffplay");
                continue;
            }
            if (video_mod.missingTool(allocator, cfg.video.display) == null) {
                try ipcEventField(out, "error", "message", "ffmpeg and ffplay are already installed");
                continue;
            }
            job = startJob(cfg, .video_tools, "", "") catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            try out.writeAll("{\"type\":\"video_tools\",\"state\":\"started\"}\n");
        } else if (std.mem.eql(u8, cmd, "sync")) {
            if (job != null) {
                try ipcEventField(out, "error", "message", "a background job is already running");
                continue;
            }
            job = startJob(cfg, .contacts, "", "") catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            try out.writeAll("{\"type\":\"sync\",\"state\":\"started\"}\n");
        } else if (std.mem.eql(u8, cmd, "summary") or std.mem.eql(u8, cmd, "summarize")) {
            const peer = words.next() orelse {
                try ipcEventField(out, "error", "message", "usage: summary <peer>");
                continue;
            };
            if (job != null) {
                try ipcEventField(out, "error", "message", "a background job is already running");
                continue;
            }
            const transcript = threadTranscript(allocator, store, peer) catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            defer allocator.free(transcript);
            if (transcript.len == 0) {
                try ipcEventField(out, "error", "message", "no messages in that conversation");
                continue;
            }
            job = startJob(cfg, .summary, peer, transcript) catch |e| {
                try ipcEventField(out, "error", "message", @errorName(e));
                continue;
            };
            try out.writeAll("{\"type\":\"summary\",\"peer\":");
            try writeJsonString(out, peer);
            try out.writeAll(",\"state\":\"started\"}\n");
        } else {
            try ipcEventField(out, "error", "message", "unknown command (try call, answer, decline, hangup, mute, mic, speaker, hold, record, dtmf, register, contacts, contact add, threads, thread, sms, history, transcript, probe, video-tools, sync, summary)");
        }
    }

    if (ep.isRegistered()) ep.unregister();
    return 0;
}

/// One state line: written only when the rendering differs from the last one.
fn ipcState(allocator: std.mem.Allocator, ep: *Endpoint, store: *Store) ![]u8 {
    return ipcStateLine(allocator, ep, store, null, null);
}

/// The `state` line with `state` and `peer` replaceable. Everything else comes
/// from the live endpoint, so the overridden line is a full snapshot the
/// frontends can apply without blanking the other fields.
fn ipcStateLine(
    allocator: std.mem.Allocator,
    ep: *Endpoint,
    store: *Store,
    state: ?[]const u8,
    peer: ?[]const u8,
) ![]u8 {
    const info = ep.info();
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();
    const w = buf.writer();
    try w.print("{{\"type\":\"state\",\"state\":\"{s}\",\"registered\":{s},\"peer\":", .{
        state orelse @tagName(info.state),
        if (info.registered) "true" else "false",
    });
    try writeJsonString(w, peer orelse info.peer);
    try w.print(",\"duration\":{d},\"muted\":{s},\"held\":{s},\"recording\":{s},\"unread\":{d},\"waiting\":{s},\"parked\":", .{
        info.duration_s,
        if (info.muted) "true" else "false",
        if (info.held) "true" else "false",
        if (info.recording.len > 0) "true" else "false",
        store.unreadCount(),
        if (info.waiting) "true" else "false",
    });
    try writeJsonString(w, info.parked);
    try w.writeByte('}');
    return buf.toOwnedSlice();
}

fn ipcDeviceList(w: anytype, items: []const devices.Device) !void {
    try w.writeByte('[');
    for (items, 0..) |device, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, device.name);
        try w.writeAll(",\"description\":");
        try writeJsonString(w, device.description);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn ipcEvent(w: anytype, name: []const u8) !void {
    try w.print("{{\"type\":\"event\",\"event\":\"{s}\"}}\n", .{name});
}

fn ipcEventField(w: anytype, name: []const u8, field: []const u8, value: []const u8) !void {
    try w.print("{{\"type\":\"event\",\"event\":\"{s}\",\"{s}\":", .{ name, field });
    try writeJsonString(w, value);
    try w.writeAll("}\n");
}

fn ipcEvent2(w: anytype, name: []const u8, k1: []const u8, v1: []const u8, k2: []const u8, v2: []const u8) !void {
    try w.print("{{\"type\":\"event\",\"event\":\"{s}\",\"{s}\":", .{ name, k1 });
    try writeJsonString(w, v1);
    try w.print(",\"{s}\":", .{k2});
    try writeJsonString(w, v2);
    try w.writeAll("}\n");
}

/// Everything after the command word, trimmed: `sms 1001 see you` -> `1001 see you`.
fn ipcRest(line: []const u8, cmd: []const u8) []const u8 {
    const start = @intFromPtr(cmd.ptr) - @intFromPtr(line.ptr) + cmd.len;
    if (start >= line.len) return "";
    return std.mem.trim(u8, line[start..], " \t");
}

/// How many entries one contacts snapshot may carry. The panel filters the
/// list locally, so the cap only keeps a very large book from turning a single
/// request into megabytes of JSON; it is not the size of the book itself. The
/// directory this was measured against holds 41,010 entries, so the cap has to
/// clear 40,000: a book that size arrives whole.
const max_contacts_snapshot: usize = 40_000;

/// Snapshot of the cached phone book, optionally filtered by name or number.
/// The GUI filters locally; the query form is there for scripting.
fn ipcContacts(allocator: std.mem.Allocator, cfg: *Config, out: anytype, query: []const u8) !void {
    var book = contacts_mod.Book.init(allocator, cfg.storage.dir) catch {
        try out.writeAll("{\"type\":\"contacts\",\"items\":[]}\n");
        return;
    };
    defer book.deinit();

    try out.writeAll("{\"type\":\"contacts\",\"items\":[");
    var shown: usize = 0;
    for (book.entries.items) |entry| {
        if (query.len > 0 and !contacts_mod.nameMatches(entry.name, query) and
            std.mem.indexOf(u8, entry.number, query) == null) continue;
        if (shown > 0) try out.writeByte(',');
        try out.writeAll("{\"name\":");
        try writeJsonString(out, entry.name);
        try out.writeAll(",\"number\":");
        try writeJsonString(out, entry.number);
        try out.writeByte('}');
        shown += 1;
        // The PBX phone book is one 5.3 MB document of 41010 entries, so a cap
        // below that truncates a directory people actually have. This is a
        // guard against an unbounded cache, not a sensible working set.
        if (shown >= max_contacts_snapshot) break;
    }
    try out.writeAll("]}\n");
}

/// One row per conversation, most recent first. Words in `query` filter the
/// list by what was written: the panel's inbox find box sends them here.
fn ipcThreads(allocator: std.mem.Allocator, store: *Store, out: anytype, query: []const u8) !void {
    var words = std.ArrayList([]const u8).init(allocator);
    defer words.deinit();
    var tokens = std.mem.tokenizeAny(u8, query, " \t");
    while (tokens.next()) |w| try words.append(w);

    const threads = try store.threadSummaries(allocator, words.items);
    defer {
        for (threads) |*t| t.deinit(allocator);
        allocator.free(threads);
    }

    try out.writeAll("{\"type\":\"threads\",\"items\":[");
    for (threads, 0..) |t, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("{\"peer\":");
        try writeJsonString(out, t.peer);
        try out.print(",\"unread\":{d},\"count\":{d},\"last\":", .{ t.unread, t.count });
        try writeJsonString(out, t.last_body);
        try out.print(",\"at\":{d}}}", .{t.last_ms});
    }
    try out.writeAll("]}\n");
}

/// Full conversation with one peer, oldest first, and mark it read. `asked` is
/// what the page typed and `peer` the number it resolved to; the reply carries
/// both, so a thread opened by name settles on the number the messages live
/// under instead of staying on the name.
fn ipcThread(
    allocator: std.mem.Allocator,
    store: *Store,
    out: anytype,
    asked: []const u8,
    peer: []const u8,
) !void {
    const msgs = try store.messagesWith(peer);
    defer {
        for (msgs) |*m| m.deinit(allocator);
        allocator.free(msgs);
    }

    try out.writeAll("{\"type\":\"thread\",\"peer\":");
    try writeJsonString(out, peer);
    if (!std.mem.eql(u8, asked, peer)) {
        try out.writeAll(",\"asked\":");
        try writeJsonString(out, asked);
    }
    try out.writeAll(",\"items\":[");
    for (msgs, 0..) |m, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("{\"dir\":");
        try writeJsonString(out, m.direction);
        try out.writeAll(",\"text\":");
        try writeJsonString(out, m.body);
        try out.print(",\"at\":{d}}}", .{m.ts_ms});
    }
    try out.writeAll("]}\n");

    store.markRead(peer);
}

/// Recent calls, newest first, with the AI summary when one exists.
fn ipcHistory(store: *Store, out: anytype, limit: usize, query: []const []const u8) !void {
    try out.writeAll("{\"type\":\"history\",\"items\":[");
    var shown: usize = 0;
    var i = store.calls.items.len;
    while (i > 0 and shown < limit) {
        i -= 1;
        const rec = store.calls.items[i];
        if (!callMatches(rec, query)) continue;
        if (shown > 0) try out.writeByte(',');
        shown += 1;
        // The id is what `transcript <id>` takes, so a row can be expanded
        // without the GUI guessing which call it was looking at.
        try out.writeAll("{\"id\":");
        try writeJsonString(out, rec.id);
        try out.writeAll(",\"peer\":");
        try writeJsonString(out, rec.peer);
        try out.writeAll(",\"dir\":");
        try writeJsonString(out, rec.direction);
        try out.print(",\"at\":{d},\"duration\":{d},\"status\":", .{ rec.started_ms, rec.duration_s });
        try writeJsonString(out, rec.status);
        try out.writeAll(",\"summary\":");
        try writeJsonString(out, rec.summary);
        // Same read-back as `voipdialer calls`: the transcript owns the numbers.
        try out.writeAll(",\"talk\":");
        if (ai.transcriptTalkTime(rec.transcript)) |talk| {
            try writeJsonString(out, talk);
        } else {
            try out.writeAll("null");
        }
        // How many turns that transcript was cut into, counted back out of it
        // as `calls` prints them; null when the call kept no transcript.
        try out.writeAll(",\"turns\":");
        if (ai.transcriptTurns(rec.transcript)) |turns| {
            try out.print("{d}", .{turns});
        } else {
            try out.writeAll("null");
        }
        // The line that matched, so a filtered row can say why it is there.
        try out.writeAll(",\"match\":");
        if (callMatchLine(rec, query)) |line| {
            try writeJsonString(out, line);
        } else {
            try out.writeAll("null");
        }
        try out.writeByte('}');
    }
    try out.writeAll("]}\n");
}

/// One stored transcript for the panel's call list, in the same words
/// `calls` prints: `{type, id, peer, text}`, `text` null when the call was
/// never transcribed.
fn ipcTranscript(store: *Store, out: anytype, which: []const u8) !void {
    const call = findCall(store, which) orelse {
        try ipcEventField(out, "error", "message", "no such call");
        return;
    };
    try out.writeAll("{\"type\":\"transcript\",\"id\":");
    try writeJsonString(out, call.id);
    try out.writeAll(",\"peer\":");
    try writeJsonString(out, call.peer);
    try out.writeAll(",\"text\":");
    if (call.transcript.len > 0) {
        try writeJsonString(out, call.transcript);
    } else {
        try out.writeAll("null");
    }
    try out.writeAll("}\n");
}

/// The panel's Setup tab "test microphone" button: one second from the
/// configured device, in the same words the footer can show. The mic only
/// opens because the user pressed it.
fn ipcProbe(allocator: std.mem.Allocator, cfg: *Config, out: anytype) !void {
    const default_where = if (comptime win_audio.enabled) "the default microphone" else "the default source";
    const where = if (cfg.audio.capture_device.len == 0) default_where else cfg.audio.capture_device;

    var state: []const u8 = "failed";
    var message = std.ArrayList(u8).init(allocator);
    defer message.deinit();

    switch (probeCapture(allocator, cfg) catch |e| CaptureProbe{ .failed = e }) {
        .unavailable => {
            message.appendSlice("the capture probe needs parec - no audio is checked on this platform") catch {};
        },
        .failed => |e| {
            if (comptime win_audio.enabled) {
                try message.writer().print("cannot open {s} ({s})", .{ where, @errorName(e) });
            } else {
                try message.writer().print("cannot start parec ({s})", .{@errorName(e)});
            }
        },
        .empty => {
            state = "none";
            try message.writer().print("no audio from {s} - device busy, or the wrong name", .{where});
        },
        .level => |l| {
            if (l.rms < 30) {
                state = "silent";
                try message.writer().print("1s from {s} was silent (rms {d:.0}) - speak while it records, and check the input is unmuted", .{ where, l.rms });
            } else {
                state = "ok";
                try message.writer().print("rms {d:.0}, peak {d} over 1s from {s}", .{ l.rms, l.peak, where });
                if (l.peak >= 32760) try message.appendSlice(" - the input hits full scale, lower the microphone level");
            }
        },
    }

    try out.print("{{\"type\":\"probe\",\"state\":\"{s}\",\"message\":", .{state});
    try writeJsonString(out, message.items);
    try out.writeAll("}\n");
}

/// Join a conversation into the transcript the AI summariser expects.
fn threadTranscript(allocator: std.mem.Allocator, store: *Store, peer: []const u8) ![]u8 {
    const msgs = try store.messagesWith(peer);
    defer {
        for (msgs) |*m| m.deinit(allocator);
        allocator.free(msgs);
    }

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    for (msgs) |m| {
        const who = if (m.direction.len > 0 and m.direction[0] == 'i') "them" else "me";
        try out.writer().print("[{s}] {s}\n", .{ who, m.body });
    }
    return out.toOwnedSlice();
}

// --- background jobs for the panel ------------------------------------------

const JobKind = enum { contacts, summary, video_tools };

/// A long task (contact download, AI thread summary) on its own thread, so a
/// slow HTTP server or model never stalls the control channel. Fields are
/// published by the worker before `done` is set; the owner reads them after
/// seeing `done` and frees everything with the page allocator.
const Job = struct {
    kind: JobKind,
    peer: []u8 = "",
    transcript: []u8 = "",
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ok: bool = false,
    count: usize = 0,
    text: []u8 = "",
    /// How far a video-tools download has got: bytes written, and the total the
    /// server announced (0 when it did not say). The worker publishes them and
    /// the poll loop reads them, so both are atomic.
    download_got: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    download_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    fn destroy(self: *Job) void {
        if (self.done.load(.acquire)) {
            if (self.thread) |t| t.join();
        }
        const page = std.heap.page_allocator;
        if (self.peer.len > 0) page.free(self.peer);
        if (self.transcript.len > 0) page.free(self.transcript);
        if (self.text.len > 0) page.free(self.text);
        page.destroy(self);
    }
};

fn setJobText(job: *Job, text: []const u8) void {
    job.text = std.heap.page_allocator.dupe(u8, text) catch "";
}

fn startJob(cfg: *const Config, kind: JobKind, peer: []const u8, transcript: []const u8) !*Job {
    const page = std.heap.page_allocator;
    const job = try page.create(Job);
    job.* = .{ .kind = kind };
    if (peer.len > 0) {
        job.peer = page.dupe(u8, peer) catch |e| {
            page.destroy(job);
            return e;
        };
    }
    if (transcript.len > 0) {
        job.transcript = page.dupe(u8, transcript) catch |e| {
            if (job.peer.len > 0) page.free(job.peer);
            page.destroy(job);
            return e;
        };
    }
    job.thread = std.Thread.spawn(.{}, jobWorker, .{ job, cfg }) catch |e| {
        if (job.peer.len > 0) page.free(job.peer);
        if (job.transcript.len > 0) page.free(job.transcript);
        page.destroy(job);
        return e;
    };
    return job;
}

fn jobWorker(job: *Job, cfg: *const Config) void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    switch (job.kind) {
        .contacts => syncContactsJob(cfg, alloc, job),
        .summary => summarizeThreadJob(cfg, alloc, job),
        .video_tools => fetchToolsJob(job),
    }
    job.done.store(true, .release);
}

fn syncContactsJob(cfg: *const Config, alloc: std.mem.Allocator, job: *Job) void {
    if (cfg.contacts.url.len == 0) {
        setJobText(job, "contacts.url is not set");
        return;
    }

    var response = http.get(alloc, cfg.contacts.url, .{
        .verify_tls = cfg.contacts.tls_verify,
        .max_bytes = contacts_response_max,
    }) catch |e| {
        setJobText(job, @errorName(e));
        return;
    };
    defer response.deinit(alloc);
    if (!response.ok()) {
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "server returned HTTP {d}", .{response.status}) catch "server error";
        setJobText(job, text);
        return;
    }

    const entries = contacts_mod.parse(alloc, response.body) catch |e| {
        setJobText(job, @errorName(e));
        return;
    };
    if (entries.len == 0) {
        setJobText(job, "no contacts in the response");
        return;
    }
    defer alloc.free(entries);

    var book = contacts_mod.Book.init(alloc, cfg.storage.dir) catch |e| {
        setJobText(job, @errorName(e));
        return;
    };
    defer book.deinit();
    book.replace(entries);
    book.save() catch |e| {
        setJobText(job, @errorName(e));
        return;
    };

    job.count = book.count();
    job.ok = true;
    util.info("contacts synced: {d} entries", .{job.count});
}

fn fetchToolsJob(job: *Job) void {
    // The download is a 120 MB file and an extract; keep it off the thread that
    // answers the panel. `fetchTools` hands back a sentence it allocated, which
    // `Job.destroy` frees with the rest of the job's page-allocated fields.
    if (video_mod.fetchTools(std.heap.page_allocator, job, &noteDownloadProgress)) |message| {
        job.text = message;
        return;
    }
    job.ok = true;
    util.info("video tools downloaded", .{});
}

/// The download's own thread publishes how far it has got; the poll loop turns
/// that into the `progress` event the page draws a percentage from.
fn noteDownloadProgress(ctx: ?*anyopaque, got: u64, total: u64) void {
    const job: *Job = @ptrCast(@alignCast(ctx orelse return));
    job.download_total.store(total, .release);
    job.download_got.store(got, .release);
}

fn summarizeThreadJob(cfg: *const Config, alloc: std.mem.Allocator, job: *Job) void {
    var client = ai.Client.init(alloc, cfg);
    if (!client.available()) {
        setJobText(job, "AI is not configured");
        return;
    }
    const summary = client.summarizeConversation(job.peer, job.transcript) catch |e| {
        setJobText(job, @errorName(e));
        return;
    };
    defer alloc.free(summary);

    setJobText(job, summary);
    job.ok = true;
}

/// The one line that tells the panel a background job finished.
fn emitJobResult(out: anytype, job: *Job) !void {
    switch (job.kind) {
        .contacts => {
            try out.writeAll("{\"type\":\"sync\",\"state\":");
            try writeJsonString(out, if (job.ok) "done" else "failed");
            if (job.ok) {
                try out.print(",\"count\":{d}}}\n", .{job.count});
            } else {
                try out.writeAll(",\"message\":");
                try writeJsonString(out, job.text);
                try out.writeAll("}\n");
            }
        },
        .video_tools => {
            try out.writeAll("{\"type\":\"video_tools\",\"state\":");
            try writeJsonString(out, if (job.ok) "done" else "failed");
            if (!job.ok) {
                try out.writeAll(",\"message\":");
                try writeJsonString(out, job.text);
            }
            try out.writeAll("}\n");
        },
        .summary => {
            try out.writeAll("{\"type\":\"summary\",\"peer\":");
            try writeJsonString(out, job.peer);
            try out.writeAll(",\"state\":");
            try writeJsonString(out, if (job.ok) "done" else "failed");
            try out.writeAll(if (job.ok) ",\"text\":" else ",\"message\":");
            try writeJsonString(out, job.text);
            try out.writeAll("}\n");
        },
    }
}

fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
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

test "ipc conversation and history lines are valid json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);

    var store = try Store.init(std.testing.allocator, root);
    defer store.deinit();

    const peer = "1001";
    const peer_ref = peer;
    _ = try store.addMessage(.{
        .id = try std.testing.allocator.dupe(u8, ""),
        .direction = try std.testing.allocator.dupe(u8, "in"),
        .peer = try std.testing.allocator.dupe(u8, peer_ref),
        .body = try std.testing.allocator.dupe(u8, "hi \"there\""),
    });
    _ = try store.addCall(.{
        .id = try std.testing.allocator.dupe(u8, ""),
        .direction = try std.testing.allocator.dupe(u8, "out"),
        .peer = try std.testing.allocator.dupe(u8, peer_ref),
        .status = try std.testing.allocator.dupe(u8, "answered"),
        .duration_s = 42,
    });
    // Newest first, and the talk time comes out of the transcript rather than
    // a field of its own.
    _ = try store.addCall(.{
        .id = try std.testing.allocator.dupe(u8, ""),
        .direction = try std.testing.allocator.dupe(u8, "in"),
        .peer = try std.testing.allocator.dupe(u8, peer_ref),
        .status = try std.testing.allocator.dupe(u8, "answered"),
        .duration_s = 61,
        .transcript = try std.testing.allocator.dupe(u8, "Me: hi\n\nPeer: hello\n\nTalk time: Me 4s, Peer 2s\n"),
    });

    // The newest call is the last one added: the one with the transcript.
    const newest = store.calls.items[store.calls.items.len - 1];

    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();

    try ipcThreads(std.testing.allocator, &store, buf.writer(), "");
    try ipcThread(std.testing.allocator, &store, buf.writer(), peer_ref, peer_ref);
    try ipcHistory(&store, buf.writer(), 10, &.{});
    // A word only the newest transcript holds: the older call drops out.
    try ipcHistory(&store, buf.writer(), 10, &[_][]const u8{"HELLO"});

    var lines = std.mem.splitScalar(u8, std.mem.trimRight(u8, buf.items, "\n"), '\n');
    var seen: usize = 0;
    var history_seen: usize = 0;
    while (lines.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const kind = obj.get("type").?.string;
        const items = obj.get("items").?.array.items;
        if (std.mem.eql(u8, kind, "thread")) {
            try std.testing.expect(items.len == 1);
            try std.testing.expectEqualStrings("hi \"there\"", items[0].object.get("text").?.string);
        }
        if (std.mem.eql(u8, kind, "history")) {
            history_seen += 1;
            if (history_seen > 1) {
                try std.testing.expect(items.len == 1);
                try std.testing.expectEqualStrings(newest.id, items[0].object.get("id").?.string);
                // The word matched one line of the transcript, so the row
                // carries it: that is what a panel shows under the number.
                try std.testing.expectEqualStrings("Peer: hello", items[0].object.get("match").?.string);
                seen += 1;
                continue;
            }
            try std.testing.expect(items.len == 2);
            try std.testing.expectEqual(@as(i64, 61), items[0].object.get("duration").?.integer);
            try std.testing.expectEqualStrings("Me 4s, Peer 2s", items[0].object.get("talk").?.string);
            try std.testing.expect(items[1].object.get("talk").? == .null);
            // The stored transcript holds two turns, and a row without one
            // says null rather than zero.
            try std.testing.expectEqual(@as(i64, 2), items[0].object.get("turns").?.integer);
            try std.testing.expect(items[1].object.get("turns").? == .null);
            // No query, no excerpt to explain.
            try std.testing.expect(items[0].object.get("match").? == .null);
            try std.testing.expect(items[1].object.get("match").? == .null);
            // `transcript <id>` takes what the row carries, so it has to name
            // the call: the newest row is the one the store just made.
            try std.testing.expectEqualStrings(newest.id, items[0].object.get("id").?.string);
        }
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), seen);

    // The inbox filter runs in the dialer too: the panel's find box sends the
    // words with `threads`, and the row shows the message that matched.
    buf.clearRetainingCapacity();
    try ipcThreads(std.testing.allocator, &store, buf.writer(), "THERE");
    var filtered = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimRight(u8, buf.items, "\n"), .{});
    defer filtered.deinit();
    const rows = filtered.value.object.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings(peer_ref, rows[0].object.get("peer").?.string);
    try std.testing.expectEqualStrings("hi \"there\"", rows[0].object.get("last").?.string);

    buf.clearRetainingCapacity();
    try ipcThreads(std.testing.allocator, &store, buf.writer(), "nosuchword");
    var empty_threads = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimRight(u8, buf.items, "\n"), .{});
    defer empty_threads.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_threads.value.object.get("items").?.array.items.len);

    // The panel expands a row by sending the id back; a six-character prefix
    // is enough, as in the `calls` listing.
    buf.clearRetainingCapacity();
    try ipcTranscript(&store, buf.writer(), newest.id[0..6]);
    var read = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimRight(u8, buf.items, "\n"), .{});
    defer read.deinit();
    const obj = read.value.object;
    try std.testing.expectEqualStrings("transcript", obj.get("type").?.string);
    try std.testing.expectEqualStrings(newest.id, obj.get("id").?.string);
    try std.testing.expectEqualStrings(peer_ref, obj.get("peer").?.string);
    try std.testing.expectEqualStrings(newest.transcript, obj.get("text").?.string);

    // A call that has none answers null rather than an empty string, so the
    // panel can tell "never transcribed" from "transcribed to nothing".
    buf.clearRetainingCapacity();
    try ipcTranscript(&store, buf.writer(), store.calls.items[0].id);
    var empty = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimRight(u8, buf.items, "\n"), .{});
    defer empty.deinit();
    try std.testing.expect(empty.value.object.get("text").? == .null);
}

test "the contacts snapshot carries a 41010-entry book and stops at the cap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);

    var cfg: Config = undefined;
    cfg.storage = .{ .dir = root };

    // The directory this was measured against holds 41,010 entries, so a cap
    // below 40,000 would truncate it; the snapshot stops at the 40,000 cap.
    // The entries are appended directly because upsert() scans the book, and
    // 41,000 of those is quadratic; what this test is about is the cap, not
    // the lookup.
    var book = try contacts_mod.Book.init(std.testing.allocator, root);
    defer book.deinit();
    while (book.entries.items.len < 41010) {
        const n = book.entries.items.len;
        try book.entries.append(.{
            .name = try std.fmt.allocPrint(std.testing.allocator, "Person {d}", .{n}),
            .number = try std.fmt.allocPrint(std.testing.allocator, "10{d:0>5}", .{n}),
        });
    }
    // The snapshot reads the cache from disk, as the panel's request does.
    try book.save();

    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    try ipcContacts(std.testing.allocator, &cfg, buf.writer(), "");
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimRight(u8, buf.items, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 40_000), parsed.value.object.get("items").?.array.items.len);

    // Past the cap the reply stops, so one request cannot grow without bound.
    while (book.entries.items.len < max_contacts_snapshot + 250) {
        const n = book.entries.items.len;
        try book.entries.append(.{
            .name = try std.fmt.allocPrint(std.testing.allocator, "Person {d}", .{n}),
            .number = try std.fmt.allocPrint(std.testing.allocator, "11{d:0>5}", .{n}),
        });
    }
    try book.save();

    buf.clearRetainingCapacity();
    try ipcContacts(std.testing.allocator, &cfg, buf.writer(), "");
    var capped = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trimRight(u8, buf.items, "\n"), .{});
    defer capped.deinit();
    try std.testing.expectEqual(max_contacts_snapshot, capped.value.object.get("items").?.array.items.len);
}

test "ipc json strings are escaped" {
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    try writeJsonString(buf.writer(), "a\"b\\c\nd\x01");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001\"", buf.items);
}

fn printShellHelp() void {
    std.debug.print(
        \\
        \\Commands:
        \\  call <number|uri>   place a call (add --video for H.264 video)
        \\  video <number>      call with video
        \\  redial              call the most recent peer again
        \\  sms <number> <text> send a SIP text message
        \\  contacts [sync|find <name>]  show, refresh or search the phone book
        \\  inbox [peer] [--find words]  read messages, or search what was written
        \\  calls [words]       call history with AI summaries (words filter it)
        \\  transcript <id|last> print a call's stored transcript
        \\  summarize <id|last> summarize a recorded call
        \\  answer / decline    handle an incoming call
        \\  hangup              end the current call
        \\  status              account and call state
        \\  register            (re)register with the server
        \\  quit
        \\
    , .{});
}

fn printStatus(ep: *Endpoint, store: *Store) void {
    const info = ep.info();
    std.debug.print(
        \\account:    {s}
        \\local:      {s}:{d}
        \\registered: {s}
        \\state:      {s}
        \\
    , .{
        ep.cfg.localNumber(),
        ep.localUri(),
        ep.sip_port,
        if (info.registered) "yes" else "no",
        @tagName(info.state),
    });
    if (info.state != .idle) {
        std.debug.print("peer:       {s} ({d}s)\nmuted:      {s}\nrecording:  {s}\n", .{
            info.peer,
            info.duration_s,
            if (info.muted) "yes" else "no",
            info.recording,
        });
        if (info.waiting) std.debug.print("waiting:    yes\n", .{});
        if (info.held) std.debug.print("held:       yes\n", .{});
        if (info.parked.len > 0) std.debug.print("on hold:    {s}\n", .{info.parked});

        var rtt_buf: [24]u8 = undefined;
        const rtt = if (info.rtt_us) |us|
            std.fmt.bufPrint(&rtt_buf, "{d} ms", .{us / 1000}) catch "?"
        else
            "unknown";
        std.debug.print("media:      in {d} out {d} lost {d} jitter {d} ms rtt {s}\n", .{
            info.rtp_in,
            info.rtp_out,
            info.lost,
            info.jitter_us / 1000,
            rtt,
        });
    }
    std.debug.print("unread:     {d}\n", .{store.unreadCount()});
}

// --- in-call UI -------------------------------------------------------------

fn callLoop(allocator: std.mem.Allocator, ep: *Endpoint, store: *Store, reader: *LineReader) !void {
    std.debug.print(
        \\
        \\--- call ---  h: hang up   m: mute   d<digits>: DTMF   s: status
        \\  t <number>: transfer   a: answer waiting   x: swap calls
        \\
    , .{});

    var prompted = false;

    while (true) {
        ep.pump();

        if (ep.waitEvent(120)) |event| {
            var still_active = true;
            _ = handleCallEvent(ep, store, event, &still_active);
            if (!still_active) break;
            prompted = false;
        }

        if (!prompted) {
            std.debug.print("call> ", .{});
            prompted = true;
        }

        const line = reader.next(60) orelse continue;
        defer allocator.free(line);
        if (line.len == 0) {
            prompted = false;
            continue;
        }
        prompted = false;

        var words = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = words.next() orelse continue;

        if (std.mem.eql(u8, cmd, "h") or std.mem.eql(u8, cmd, "hangup") or std.mem.eql(u8, cmd, "q")) {
            ep.hangup("answered");
            // A call waiting behind this one took over: stay in the call.
            if (ep.info().state == .active) {
                std.debug.print("\n--- switched to the waiting call ---\n", .{});
                continue;
            }
            break;
        } else if (std.mem.eql(u8, cmd, "a") or std.mem.eql(u8, cmd, "answer")) {
            ep.answer() catch |e| std.debug.print("cannot answer: {s}\n", .{errorText(e)});
        } else if (std.mem.eql(u8, cmd, "x") or std.mem.eql(u8, cmd, "swap")) {
            ep.swap() catch |e| std.debug.print("cannot swap: {s}\n", .{errorText(e)});
        } else if (std.mem.eql(u8, cmd, "t") or std.mem.eql(u8, cmd, "transfer")) {
            const target = words.next() orelse {
                std.debug.print("usage: transfer <number|uri>\n", .{});
                continue;
            };
            const number = try resolveTarget(allocator, ep.cfg, target);
            defer allocator.free(number);
            ep.transfer(number) catch |e| {
                std.debug.print("transfer failed: {s}\n", .{errorText(e)});
                continue;
            };
            // The waiting call may have taken over; otherwise the call is over.
            if (ep.info().state == .active) continue;
            break;
        } else if (std.mem.eql(u8, cmd, "m") or std.mem.eql(u8, cmd, "mute")) {
            const muted = ep.mute();
            std.debug.print("{s}\n", .{if (muted) "muted" else "unmuted"});
        } else if (std.mem.eql(u8, cmd, "s") or std.mem.eql(u8, cmd, "status")) {
            printStatus(ep, store);
        } else if (cmd.len > 1 and (cmd[0] == 'd' or cmd[0] == '*')) {
            const digits = if (cmd[0] == 'd') cmd[1..] else line;
            ep.sendDtmf(digits);
            std.debug.print("sent DTMF {s}\n", .{digits});
        } else {
            std.debug.print("in call: h hang up, m mute, d<digits> DTMF, s status\n", .{});
        }
    }

    std.debug.print("--- call ended ---\n", .{});
}

/// Handle an event while a call is up. Returns true if it was consumed.
fn handleCallEvent(ep: *Endpoint, store: *Store, event: endpoint.Event, active: *bool) bool {
    switch (event) {
        .remote_bye, .remote_cancel => {
            ep.destroyEvent(event);
            std.debug.print("\nremote party hung up\n", .{});
            ep.remoteHangup();
            // A call waiting behind this one takes over; keep the loop up.
            active.* = ep.info().state != .idle;
            return true;
        },
        .remote_bye_parked => {
            ep.destroyEvent(event);
            std.debug.print("\nthe waiting call ended\n", .{});
            return true;
        },
        .incoming_message => |msg| {
            const ev = event;
            saveMessage(store, "in", msg.from_user, msg.body, false);
            std.debug.print("\nSMS from {s}: {s}\n", .{ msg.from_user, msg.body });
            ep.destroyEvent(ev);
            return true;
        },
        .incoming_call => |call| {
            const ev = event;
            // The endpoint refused a caller when there was no room, so this one
            // is call waiting: it rings until the user answers (the current
            // call goes on hold) or declines it.
            std.debug.print("\ncall waiting from {s} - 'answer' to switch, 'decline' to reject\n", .{call.from_user});
            ep.destroyEvent(ev);
            return true;
        },
        .dtmf => |d| {
            ep.destroyEvent(event);
            std.debug.print("\nDTMF from peer: {c}\n", .{d});
            return true;
        },
        .socket_error => |e| {
            util.err("socket: {s}", .{e});
            ep.destroyEvent(event);
            return true;
        },
    }
}

// --- stdin reader -----------------------------------------------------------

/// Reads stdin on a background thread so the UI can also watch SIP events.
pub const LineReader = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    lines: std.ArrayList([]u8),
    closed: bool = false,
    thread: ?std.Thread = null,
    /// Called on the reader thread for each line, before it is queued. The
    /// command loop is parked inside a blocking SIP transaction while a call
    /// is going out, so a hang-up only reaches the endpoint from here. Must be
    /// quick and must not block on the reader's own mutex.
    hook: ?*const fn (ctx: ?*anyopaque, line: []const u8) void = null,
    hook_ctx: ?*anyopaque = null,

    pub fn start(allocator: std.mem.Allocator) !*LineReader {
        const self = try allocator.create(LineReader);
        self.* = .{ .allocator = allocator, .lines = std.ArrayList([]u8).init(allocator) };
        self.thread = try std.Thread.spawn(.{}, LineReader.readLoop, .{self});
        return self;
    }

    fn readLoop(self: *LineReader) void {
        const stdin = std.io.getStdIn();
        var buf: [8192]u8 = undefined;
        while (true) {
            const line = stdin.reader().readUntilDelimiterOrEof(&buf, '\n') catch break;
            if (line == null) break;
            const trimmed = std.mem.trim(u8, line.?, " \t\r");
            const copy = self.allocator.dupe(u8, trimmed) catch break;
            if (self.hook) |hook| hook(self.hook_ctx, copy);
            self.mutex.lock();
            self.lines.append(copy) catch {
                self.mutex.unlock();
                self.allocator.free(copy);
                break;
            };
            self.cond.signal();
            self.mutex.unlock();
        }
        self.mutex.lock();
        self.closed = true;
        self.cond.broadcast();
        self.mutex.unlock();
    }

    /// Next line, or null after the timeout. The caller owns the string.
    pub fn next(self: *LineReader, timeout_ms: u64) ?[]u8 {
        const deadline = util.monoMs() + timeout_ms;
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.lines.items.len == 0) {
            if (self.closed) return null;
            const now = util.monoMs();
            if (now >= deadline) return null;
            self.cond.timedWait(&self.mutex, @as(u64, @min(deadline - now, 50)) * std.time.ns_per_ms) catch {};
        }
        return self.lines.orderedRemove(0);
    }

    /// True once stdin reached EOF, so a control loop can stop cleanly.
    pub fn isClosed(self: *LineReader) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.closed;
    }

    /// Stop consuming input. The reader thread may stay blocked on stdin; it
    /// exits when the process does.
    pub fn stop(self: *LineReader) void {
        self.mutex.lock();
        self.closed = true;
        self.mutex.unlock();
        self.cond.broadcast();
        if (self.thread) |t| t.detach();
        self.thread = null;
    }
};

fn readLine(allocator: std.mem.Allocator, max: usize) ![]u8 {
    const stdin = std.io.getStdIn();
    const line = try stdin.reader().readUntilDelimiterOrEofAlloc(allocator, '\n', max) orelse
        return allocator.dupe(u8, "");
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == line.len) return line;
    const out = try allocator.dupe(u8, trimmed);
    allocator.free(line);
    return out;
}

test "MicroSIP ini sections and values are read" {
    const text = "[Settings]\r\naccountId=1\r\n[Account1]\r\nserver=10.0.0.145\r\nusername=102\r\npassword=secret\r\n";
    var ini = Ini.parse(std.testing.allocator, text);
    defer ini.deinit();
    try std.testing.expectEqualStrings("1", ini.get("Settings", "accountId", ""));
    try std.testing.expectEqualStrings("10.0.0.145", ini.get("Account1", "server", ""));
    try std.testing.expectEqualStrings("secret", ini.get("Account1", "password", ""));
    try std.testing.expectEqualStrings("fallback", ini.get("Account1", "missing", "fallback"));
}

test "a MicroSIP password stored as a long hex blob is detected" {
    const encrypted = "d1d2943743b23005eb595432af2499d5839b735941dbfb43482117fe6520fb60" ++
        "9f82819dea8a229868fd520cccbd11f6e5bf12bb7883c993ba57232515b684ae";
    try std.testing.expect(looksEncryptedMicroSipPassword(encrypted));
    try std.testing.expect(!looksEncryptedMicroSipPassword("secret"));
    try std.testing.expect(!looksEncryptedMicroSipPassword("abc123"));
}

test "a MicroSIP server address keeps its port" {
    const with_port = parseHostPortSimple("pbx.example.com:5070");
    try std.testing.expectEqualStrings("pbx.example.com", with_port.host);
    try std.testing.expectEqual(@as(u16, 5070), with_port.port);
    const plain = parseHostPortSimple("10.0.0.145");
    try std.testing.expectEqualStrings("10.0.0.145", plain.host);
    try std.testing.expectEqual(@as(u16, 5060), plain.port);
}

test "MicroSIP transports map to the dialer's names" {
    try std.testing.expectEqualStrings("tcp", normalizeTransport("TCP"));
    try std.testing.expectEqualStrings("tls", normalizeTransport("2"));
    try std.testing.expectEqualStrings("udp", normalizeTransport("0"));
    try std.testing.expectEqualStrings("udp", normalizeTransport(""));
}

test "UTF-16LE MicroSIP text is decoded" {
    const raw = "\xFF\xFE" ++ "a\x00=\x00b\x00\r\x00\n\x00";
    const out = try decodeTextAlloc(std.testing.allocator, raw);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("a=b\r\n", out);
}

test "TOML strings are escaped" {
    const quoted = try tomlString(std.testing.allocator, "pa\"ss\\word");
    defer std.testing.allocator.free(quoted);
    try std.testing.expectEqualStrings("\"pa\\\"ss\\\\word\"", quoted);
}

test "gui finds the desktop host beside the dialer" {
    const dir = "zig-cache-test/gui-host";
    util.ensureDir(dir) catch {};
    defer std.fs.cwd().deleteTree(dir) catch {};

    // A plain build has only the console binary: no window to open, so `gui`
    // says the window is missing instead of opening a browser.
    try std.testing.expect((try windowsHost(std.testing.allocator, dir ++ "/voipdialer-backend.exe")) == null);

    const expected = try std.fs.path.join(std.testing.allocator, &.{ dir, "VoIPDialer.exe" });
    defer std.testing.allocator.free(expected);
    const file = try std.fs.cwd().createFile(expected, .{});
    file.close();
    // The packaged app runs its backend as `voipdialer-backend.exe`, which is a
    // different file from the window even where names ignore case.
    const found = (try windowsHost(std.testing.allocator, dir ++ "/voipdialer-backend.exe")).?;
    defer std.testing.allocator.free(found);
    try std.testing.expectEqualStrings(expected, found);
}

test "gui does not take its own binary for the desktop host" {
    const dir = "zig-cache-test/gui-self";
    util.ensureDir(dir) catch {};
    defer std.fs.cwd().deleteTree(dir) catch {};

    // `voipdialer.exe` and `VoIPDialer.exe` are one path on a file system that
    // ignores case, so a console binary named that way must not be found as the
    // window: spawning it would run the dialer again rather than open a window.
    try std.testing.expect((try windowsHost(std.testing.allocator, dir ++ "/voipdialer.exe")) == null);
}
