//! The cross-platform panel: a loopback HTTP server for `gui/panel.html` that
//! drives `voipdialer ipc`.
//!
//! The QML panel needs Quickshell, which is Wayland-only, so it does not exist
//! on Windows or macOS. This frontend is the same page everywhere: the binary
//! serves it on 127.0.0.1, opens the browser (everywhere but Windows), and the
//! page talks to the same JSON-lines control channel the QML panel uses. On
//! Windows the page is only ever shown by the desktop app, `VoIPDialer.exe`,
//! which runs this command for the server and puts the page in its own window.
//!
//! The server is deliberately plain: HTTP/1.1 with `Connection: close`, one
//! thread per request (a browser preconnect socket must not stall a poll), and
//! `GET /api/poll?since=N` handing back the state snapshot plus every protocol
//! line the page has not seen yet.
//!
//! The port alone is not the boundary. Found by anything on the machine, it
//! would let another local process place calls, so the page is served under an
//! unguessable path (`/<token>/`, printed in the URL and nowhere else) and a
//! request is only answered when its `Host`, `Origin` and `Sec-Fetch-Site` say
//! it came from the page we opened. A hostile web page cannot learn the token,
//! and one that reaches this port through a rebinding domain fails the `Host`
//! check, so neither can dial.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const util = @import("util.zig");

const Config = config.Config;

/// Largest request head plus body. The page posts command lines; a
/// `save-settings` object is a few kilobytes.
const max_request = 64 * 1024;
/// Protocol lines kept for a page that falls behind. The page polls every
/// ~350 ms, so this covers minutes of events.
const max_events = 512;
/// Largest protocol line accepted from the dialer. The phone book is one
/// `contacts` line - 40000 entries is about 2 MB, 4 MB once names are long,
/// and the PBX directory this is sized against holds 41010 of them. A cap
/// below the line truncates it mid-JSON, and the page silently loses whatever
/// fell past the cut (a 1 MiB cap dropped 15000 of 40000 contacts).
const max_ipc_line = 16 * 1024 * 1024;
/// Requests in flight at once. Browsers open connections ahead of time and an
/// idle one simply holds its thread, so this only bounds a runaway client.
const max_connections = 32;

/// Start the panel and serve it until the dialer exits or the process is
/// stopped. The browser is opened unless `VOIPDIALER_NO_BROWSER` is set (tests
/// and headless boxes) or this is Windows, where the desktop app shows the page.
pub fn run(allocator: std.mem.Allocator, cfg: *const Config) !u8 {
    if (warnIfPortInUse(cfg)) return 1;

    const exe = std.fs.selfExePathAlloc(allocator) catch |e| {
        util.err("cannot locate the voipdialer binary: {s}", .{@errorName(e)});
        return 1;
    };
    defer allocator.free(exe);

    const gui_dir = findGuiDir(allocator, exe, "panel.html") catch |e| switch (e) {
        error.GuiNotFound => {
            util.err("panel not found: run ./install.sh, or set VOIPDIALER_GUI to the gui directory", .{});
            return 1;
        },
        else => return e,
    };
    defer allocator.free(gui_dir);

    const html_path = try std.fs.path.join(allocator, &.{ gui_dir, "panel.html" });
    defer allocator.free(html_path);

    // The page and the bridge live for as long as the process does, and the
    // request threads read them without joining, so they are taken from a
    // heap that is never freed behind their backs.
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    const heap = gpa_state.allocator();

    const html = std.fs.cwd().readFileAlloc(heap, html_path, 8 * 1024 * 1024) catch |e| {
        util.err("cannot read {s}: {s}", .{ html_path, @errorName(e) });
        return 1;
    };

    const bridge = try heap.create(Bridge);
    bridge.* = Bridge.init(heap);

    var env = try std.process.getEnvMap(allocator);
    defer env.deinit();
    try env.put("VOIPDIALER_CONFIG", cfg.path);

    var child = std.process.Child.init(&[_][]const u8{ exe, "ipc" }, allocator);
    child.env_map = &env;
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    child.spawn() catch |e| {
        util.err("cannot start the dialer: {s}", .{@errorName(e)});
        return 1;
    };
    bridge.stdin = child.stdin;

    // The dialer is this process's child, so killing the panel must not leave
    // it behind holding the SIP registration. POSIX only: the condition is
    // comptime-known, and Windows shares the console, so Ctrl+C reaches the
    // child there anyway.
    if (builtin.os.tag != .windows) {
        child_pid.store(@intCast(child.id), .release);
        const act = std.posix.Sigaction{
            .handler = .{ .handler = forwardSignal },
            .mask = std.posix.empty_sigset,
            .flags = 0,
        };
        for ([_]u6{ std.posix.SIG.TERM, std.posix.SIG.INT, std.posix.SIG.HUP }) |sig| {
            std.posix.sigaction(sig, &act, null);
        }
    }

    // One reader: stdout carries a JSON object per line, already serialised,
    // so the bridge stores them verbatim and the page parses them.
    if (child.stdout) |stdout| {
        const reader = std.Thread.spawn(.{}, readLoop, .{ bridge, stdout }) catch |e| {
            util.err("cannot start the dialer reader: {s}", .{@errorName(e)});
            _ = child.kill() catch {};
            return 1;
        };
        reader.detach();
    }

    var address = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = address.listen(.{ .reuse_address = true }) catch |e| {
        util.err("cannot listen on 127.0.0.1: {s}", .{@errorName(e)});
        _ = child.kill() catch {};
        return 1;
    };
    defer server.deinit();

    // The page lives under an unguessable path, so finding the port is not
    // enough to drive the dialer. The token is printed in the URL and nowhere
    // else; treat the URL as a capability.
    const token = try util.randomHex(heap, 16);
    const host = try std.fmt.allocPrint(heap, "127.0.0.1:{d}", .{server.listen_address.getPort()});
    const origin = try std.fmt.allocPrint(heap, "http://{s}", .{host});
    const url = try std.fmt.allocPrint(heap, "{s}/{s}/", .{ origin, token });

    const view = try heap.create(Server);
    view.* = .{ .bridge = bridge, .html = html, .token = token, .host = host, .origin = origin };

    util.info("panel: {s}  (Ctrl+C or closing this process closes the dialer)", .{url});
    // Windows has no browser frontend: the desktop app is the window, and it
    // starts this command for the server alone. Serving is all that is left.
    if (!noBrowser(allocator)) {
        if (builtin.os.tag == .windows) {
            util.info("panel: serving for the VoIP Dialer window - run VoIPDialer.exe to see it", .{});
        } else {
            openBrowser(allocator, url);
        }
    }

    while (!bridge.gone.load(.acquire)) {
        if (!connectionReady(server.stream.handle, 500)) continue;
        const accepted = server.accept() catch |e| {
            util.err("panel: accept failed: {s}", .{@errorName(e)});
            continue;
        };
        if (bridge.live.fetchAdd(1, .acquire) >= max_connections) {
            _ = bridge.live.fetchSub(1, .release);
            respondStatus(accepted.stream, "503 Service Unavailable", "too many connections");
            accepted.stream.close();
            continue;
        }
        const worker = std.Thread.spawn(.{}, serve, .{ view, accepted.stream }) catch {
            _ = bridge.live.fetchSub(1, .release);
            accepted.stream.close();
            continue;
        };
        worker.detach();
    }

    child_pid.store(0, .release);
    _ = child.kill() catch {};
    util.info("panel: closed", .{});
    return 0;
}

/// Name the pinned `server.local_port` when something already holds it, and
/// return true. Every frontend starts a dialer that binds that port - the
/// `daemon` from the systemd unit, another panel, or a stale instance holds it
/// - and the dialer dies of AddressInUse just after the frontend came up, so
/// the browser tab or the QML panel sits there unable to answer anything. Call
/// this before spawning. The probe is a hint, not the authority: it gives the
/// port up again at once and the child binds it for real a moment later.
pub fn warnIfPortInUse(cfg: *const Config) bool {
    if (cfg.server.local_port == 0 or !portInUse(cfg.server.local_port)) return false;
    util.errPortInUse(cfg.server.local_port, cfg.path);
    return true;
}

/// Whether something already holds `port` on this machine, which is what makes
/// the dialer's own bind fail. A dialer binds the wildcard address, so binding
/// it here collides with a dialer that holds 127.0.0.1 too; the socket is
/// closed before the caller returns.
fn portInUse(port: u16) bool {
    const sock = std.posix.socket(
        std.posix.AF.INET,
        std.posix.SOCK.DGRAM | std.posix.SOCK.CLOEXEC,
        std.posix.IPPROTO.UDP,
    ) catch return false;
    defer std.posix.close(sock);
    const addr = std.net.Address.initIp4(.{ 0, 0, 0, 0 }, port);
    std.posix.bind(sock, &addr.any, addr.getOsSockLen()) catch |e| {
        return e == error.AddressInUse;
    };
    return false;
}

/// The dialer's pid while it runs. Written from a signal handler, so it is a
/// plain atomic and the handler only calls async-signal-safe code.
var child_pid = std.atomic.Value(usize).init(0);

fn forwardSignal(sig: i32) callconv(.c) void {
    const pid = child_pid.load(.acquire);
    if (pid > 0) std.posix.kill(@intCast(pid), @intCast(sig)) catch {};
    std.process.exit(0);
}

/// The page reads, and everything it sends is a command line.
fn serve(view: *const Server, conn: std.net.Stream) void {
    defer {
        _ = view.bridge.live.fetchSub(1, .release);
        conn.close();
    }

    var buf: [max_request]u8 = undefined;
    var len: usize = 0;
    var request: ?Request = null;
    while (true) {
        if (parseRequest(buf[0..len])) |parsed| {
            request = parsed;
            if (parsed.complete) break;
        }
        if (len == buf.len) return;
        const n = conn.read(buf[len..]) catch return;
        if (n == 0) return;
        len += n;
    }

    handle(view, conn, request orelse return);
}

/// Only the page we opened may drive the dialer. The token already keeps the
/// port unguessable; these headers keep a page reached through a hostile domain
/// (DNS rebinding) and a `fetch` from another origin out even if it learned the
/// URL. A script that sends neither header (curl, the tests) is still answered,
/// because it can only run if it already found the token.
fn trusted(view: *const Server, request: Request) bool {
    const host = request.host orelse return false;
    if (!std.ascii.eqlIgnoreCase(host, view.host)) return false;
    if (request.origin) |origin| {
        if (!std.mem.eql(u8, origin, view.origin)) return false;
    }
    if (request.fetch_site) |site| {
        if (!std.mem.eql(u8, site, "same-origin") and !std.mem.eql(u8, site, "none")) return false;
    }
    return true;
}

/// The route after `/<token>`; null when the path does not carry the token.
fn tokenRoute(token: []const u8, path: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, path, "/")) path[1..] else path;
    if (!std.mem.startsWith(u8, rest, token)) return null;
    const route = rest[token.len..];
    if (route.len > 0 and route[0] != '/') return null;
    return route;
}

fn handle(view: *const Server, conn: std.net.Stream, request: Request) void {
    if (!trusted(view, request)) {
        respondStatus(conn, "403 Forbidden", "this panel only answers its own page");
        return;
    }

    const route = tokenRoute(view.token, stripQuery(request.target)) orelse {
        respondStatus(conn, "404 Not Found", "not found");
        return;
    };
    if (route.len == 0) {
        // Opened without the trailing slash: relative fetches would lose the
        // token, so send the browser to the canonical path.
        var location: [96]u8 = undefined;
        const target = std.fmt.bufPrint(&location, "/{s}/", .{view.token}) catch {
            respondStatus(conn, "404 Not Found", "not found");
            return;
        };
        redirect(conn, target);
        return;
    }
    const path = route;
    const bridge = view.bridge;
    const html = view.html;

    if (std.mem.eql(u8, request.method, "GET")) {
        if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
            respond(conn, "200 OK", "text/html; charset=utf-8", html);
            return;
        }
        if (std.mem.eql(u8, path, "/api/poll")) {
            const body = bridge.pollBody(sinceValue(request.target)) catch {
                respondStatus(conn, "500 Internal Server Error", "out of memory");
                return;
            };
            defer bridge.alloc.free(body);
            respond(conn, "200 OK", "application/json", body);
            return;
        }
        if (std.mem.eql(u8, path, "/favicon.ico")) {
            respondStatus(conn, "204 No Content", "");
            return;
        }
        respondStatus(conn, "404 Not Found", "not found");
        return;
    }

    if (std.mem.eql(u8, request.method, "POST") and std.mem.eql(u8, path, "/api/command")) {
        const line = std.mem.trim(u8, request.body, " \t\r");
        if (line.len == 0 or std.mem.indexOfScalar(u8, line, '\n') != null) {
            respondStatus(conn, "400 Bad Request", "one command per request");
            return;
        }
        if (bridge.command(line)) {
            respond(conn, "200 OK", "application/json", "{\"ok\":true}");
        } else {
            respondStatus(conn, "500 Internal Server Error", "the dialer is not running");
        }
        return;
    }

    respondStatus(conn, "405 Method Not Allowed", "");
}

fn readLoop(bridge: *Bridge, file: std.fs.File) void {
    var buffered = std.io.bufferedReader(file.reader());
    var reader = buffered.reader();
    var line = std.ArrayList(u8).init(bridge.alloc);
    defer line.deinit();

    var byte: [1]u8 = undefined;
    while (true) {
        const n = reader.read(&byte) catch break;
        if (n == 0) break;
        if (byte[0] == '\n') {
            bridge.push(line.items);
            line.clearRetainingCapacity();
        } else if (line.items.len < max_ipc_line) {
            line.append(byte[0]) catch break;
        }
    }
    bridge.gone.store(true, .release);
}

/// The protocol lines the page has not seen, plus the current state object.
/// `state` is written only when it changes, so it travels on every poll and
/// the page can render from it after a reload; `lines` are the events and
/// snapshots (`contacts`, `threads`, ...) in the order the dialer wrote them.
const Bridge = struct {
    alloc: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    entries: std.ArrayList(Entry),
    state: ?[]u8 = null,
    next_seq: u64 = 1,
    limit: usize = max_events,
    gone: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    live: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    stdin: ?std.fs.File = null,
    stdin_mutex: std.Thread.Mutex = .{},

    const Entry = struct { seq: u64, line: []u8 };

    fn init(alloc: std.mem.Allocator) Bridge {
        return .{ .alloc = alloc, .entries = std.ArrayList(Entry).init(alloc) };
    }

    fn deinit(self: *Bridge) void {
        for (self.entries.items) |entry| self.alloc.free(entry.line);
        self.entries.deinit();
        if (self.state) |state| self.alloc.free(state);
    }

    fn push(self: *Bridge, raw: []const u8) void {
        const text = std.mem.trim(u8, raw, " \t\r");
        if (text.len == 0) return;

        const copy = self.alloc.dupe(u8, text) catch return;
        self.mutex.lock();
        defer self.mutex.unlock();

        if (std.mem.startsWith(u8, copy, "{\"type\":\"state\"")) {
            if (self.state) |old| self.alloc.free(old);
            self.state = copy;
            return;
        }

        self.entries.append(.{ .seq = self.next_seq, .line = copy }) catch {
            self.alloc.free(copy);
            return;
        };
        self.next_seq += 1;
        while (self.entries.items.len > self.limit) {
            const dropped = self.entries.orderedRemove(0);
            self.alloc.free(dropped.line);
        }
    }

    /// `since` is the last sequence number the page already has; null means it
    /// has nothing yet. A page that fell behind the buffer is told to reload
    /// its snapshots instead of silently missing events.
    fn pollBody(self: *Bridge, since: ?u64) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var out = std.ArrayList(u8).init(self.alloc);
        errdefer out.deinit();
        const w = out.writer();

        const latest = self.next_seq - 1;
        const first = if (self.entries.items.len > 0) self.entries.items[0].seq else self.next_seq;

        var reset = false;
        var from: u64 = 0;
        if (since) |s| {
            if (s + 1 < first) {
                reset = true;
            } else {
                from = s;
            }
        } else if (first > 1) {
            // The page has no history and events before the buffer are gone.
            reset = true;
        }

        try w.print("{{\"seq\":{d},\"reset\":{s},\"state\":", .{ latest, if (reset) "true" else "false" });
        try w.writeAll(self.state orelse "null");
        try w.writeAll(",\"lines\":[");
        var first_line = true;
        for (self.entries.items) |entry| {
            if (entry.seq <= from) continue;
            if (!first_line) try w.writeByte(',');
            first_line = false;
            try w.writeAll(entry.line);
        }
        try w.writeAll("]}");
        return out.toOwnedSlice();
    }

    fn command(self: *Bridge, line: []const u8) bool {
        self.stdin_mutex.lock();
        defer self.stdin_mutex.unlock();
        const file = self.stdin orelse return false;
        file.writeAll(line) catch return false;
        file.writeAll("\n") catch return false;
        return true;
    }
};

/// The panel as the request threads see it.
const Server = struct {
    bridge: *Bridge,
    html: []const u8,
    /// Unguessable path the page is served under, and the only one answered.
    token: []const u8,
    /// `http://127.0.0.1:<port>`: the origin a browser posts from.
    origin: []const u8,
    /// `127.0.0.1:<port>`: the only `Host` we answer (DNS rebinding).
    host: []const u8,
};

const Request = struct {
    method: []const u8,
    target: []const u8,
    body: []const u8,
    /// False while a declared body is still arriving.
    complete: bool,
    /// `Host` the browser asked for; absent in a hand-written request.
    host: ?[]const u8 = null,
    /// `Origin` and `Sec-Fetch-Site`, which a browser sends but curl does not.
    origin: ?[]const u8 = null,
    fetch_site: ?[]const u8 = null,
};

/// Parse a request head; null until the blank line that ends it has arrived.
fn parseRequest(bytes: []const u8) ?Request {
    const head_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null;
    const head = bytes[0..head_end];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const first = lines.next() orelse return null;
    var parts = std.mem.tokenizeScalar(u8, first, ' ');
    const method = parts.next() orelse return null;
    const target = parts.next() orelse return null;

    var content_length: usize = 0;
    var host: ?[]const u8 = null;
    var origin: ?[]const u8 = null;
    var fetch_site: ?[]const u8 = null;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            host = value;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            origin = value;
        } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site")) {
            fetch_site = value;
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, value, 10) catch 0;
        }
    }

    const body = bytes[head_end + 4 ..];
    if (body.len < content_length or content_length > max_request) {
        return .{
            .method = method,
            .target = target,
            .body = "",
            .complete = false,
            .host = host,
            .origin = origin,
            .fetch_site = fetch_site,
        };
    }
    return .{
        .method = method,
        .target = target,
        .body = body[0..content_length],
        .complete = true,
        .host = host,
        .origin = origin,
        .fetch_site = fetch_site,
    };
}

fn stripQuery(target: []const u8) []const u8 {
    const mark = std.mem.indexOfScalar(u8, target, '?') orelse return target;
    return target[0..mark];
}

fn sinceValue(target: []const u8) ?u64 {
    const mark = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var params = std.mem.splitScalar(u8, target[mark + 1 ..], '&');
    while (params.next()) |param| {
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
        if (!std.mem.eql(u8, param[0..eq], "since")) continue;
        return std.fmt.parseInt(u64, param[eq + 1 ..], 10) catch null;
    }
    return null;
}

fn respond(conn: std.net.Stream, status: []const u8, content_type: []const u8, body: []const u8) void {
    var head: [512]u8 = undefined;
    const text = std.fmt.bufPrint(
        &head,
        "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n",
        .{ status, content_type, body.len },
    ) catch return;
    conn.writeAll(text) catch return;
    conn.writeAll(body) catch return;
}

fn respondStatus(conn: std.net.Stream, status: []const u8, text: []const u8) void {
    respond(conn, status, "text/plain; charset=utf-8", text);
}

fn redirect(conn: std.net.Stream, location: []const u8) void {
    var head: [512]u8 = undefined;
    const text = std.fmt.bufPrint(
        &head,
        "HTTP/1.1 301 Moved Permanently\r\nLocation: {s}\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        .{location},
    ) catch return;
    conn.writeAll(text) catch return;
}

/// Wait for a connection, with a timeout so the loop can also notice the
/// dialer exiting. Windows needs WSAPoll; the POSIX branch is not compiled
/// there and vice versa, which is why both are written out.
fn connectionReady(listener: std.posix.socket_t, timeout_ms: i32) bool {
    if (builtin.os.tag == .windows) {
        const ws2 = std.os.windows.ws2_32;
        var fds = [_]ws2.pollfd{.{ .fd = listener, .events = ws2.POLL.IN, .revents = 0 }};
        return ws2.WSAPoll(&fds, 1, timeout_ms) > 0;
    }
    var fds = [_]std.posix.pollfd{.{ .fd = listener, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&fds, timeout_ms) catch 0) > 0;
}

fn noBrowser(allocator: std.mem.Allocator) bool {
    const value = util.envVar(allocator, "VOIPDIALER_NO_BROWSER") orelse return false;
    defer allocator.free(value);
    return value.len > 0 and !std.mem.eql(u8, value, "0");
}

/// The page is served from loopback, so the browser is the only thing that
/// still has to be started. `start` on Windows takes the title argument first.
fn openBrowser(allocator: std.mem.Allocator, url: []const u8) void {
    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd", "/c", "start", "", url }
    else if (builtin.os.tag == .macos)
        &.{ "open", url }
    else
        &.{ "xdg-open", url };

    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    child.spawn() catch |e| {
        util.err("panel: cannot open a browser ({s}) - open the address above", .{@errorName(e)});
        return;
    };
    _ = child.wait() catch {};
}

/// Directories to look for a GUI file in: $VOIPDIALER_GUI, the installed share
/// directory beside the binary (`<prefix>/bin` -> `<prefix>/share`), the
/// checkout (`zig-out/bin` -> `../../gui`), then a `gui/` next to the binary.
pub fn findGuiDir(allocator: std.mem.Allocator, exe: []const u8, file: []const u8) ![]u8 {
    if (util.envVar(allocator, "VOIPDIALER_GUI")) |dir| {
        const expanded = try util.expandHome(allocator, dir);
        if (hasFile(expanded, file)) return expanded;
        allocator.free(expanded);
    }

    const exe_dir = std.fs.path.dirname(exe) orelse ".";
    const suffixes = [_][]const u8{
        "../share/voipdialer/gui", // <prefix>/bin -> <prefix>/share
        "../../gui", // zig-out/bin -> <checkout>/gui
        "gui",
    };
    for (suffixes) |suffix| {
        const dir = try std.fs.path.join(allocator, &.{ exe_dir, suffix });
        if (hasFile(dir, file)) return dir;
        allocator.free(dir);
    }
    return error.GuiNotFound;
}

fn hasFile(dir: []const u8, file: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, file }) catch return false;
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

test "http requests are parsed once the body arrives" {
    const raw = "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 9\r\n\r\ncall 1002";
    const parsed = parseRequest(raw).?;
    try std.testing.expect(parsed.complete);
    try std.testing.expectEqualStrings("POST", parsed.method);
    try std.testing.expectEqualStrings("/api/command", parsed.target);
    try std.testing.expectEqualStrings("call 1002", parsed.body);

    // Head only: the body is still in flight.
    const partial = "POST /api/command HTTP/1.1\r\nContent-Length: 9\r\n\r\ncall";
    const waiting = parseRequest(partial).?;
    try std.testing.expect(!waiting.complete);

    // No blank line yet: nothing to parse.
    try std.testing.expect(parseRequest("POST /api/command HTTP/1.1\r\n") == null);
    try std.testing.expect(parseRequest("") == null);

    const get = parseRequest("GET /api/poll?since=7 HTTP/1.1\r\n\r\n").?;
    try std.testing.expectEqualStrings("/api/poll?since=7", get.target);
    try std.testing.expectEqualStrings("", get.body);
    try std.testing.expectEqualStrings("/api/poll", stripQuery(get.target));
    try std.testing.expectEqual(@as(?u64, 7), sinceValue(get.target));
    try std.testing.expect(sinceValue("/api/poll") == null);
}

test "the panel only answers its own page" {
    const view = Server{
        .bridge = undefined,
        .html = "<!doctype html>",
        .token = "0123456789abcdef0123456789abcdef",
        .origin = "http://127.0.0.1:4321",
        .host = "127.0.0.1:4321",
    };

    // curl and the tests: the host matches and no browser headers are sent.
    const script = parseRequest(
        "POST /0123456789abcdef0123456789abcdef/api/command HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:4321\r\nContent-Length: 4\r\n\r\ncall",
    ).?;
    try std.testing.expect(script.origin == null);
    try std.testing.expect(script.fetch_site == null);
    try std.testing.expect(trusted(&view, script));

    // The page itself: same origin, same host, a same-origin fetch.
    const page = parseRequest(
        "GET /0123456789abcdef0123456789abcdef/api/poll HTTP/1.1\r\nHost: 127.0.0.1:4321\r\n" ++
            "Origin: http://127.0.0.1:4321\r\nSec-Fetch-Site: same-origin\r\n\r\n",
    ).?;
    try std.testing.expect(trusted(&view, page));

    // Another web page posts to the port from its own origin.
    const cross = parseRequest(
        "POST /0123456789abcdef0123456789abcdef/api/command HTTP/1.1\r\nHost: 127.0.0.1:4321\r\n" ++
            "Origin: https://evil.example\r\nSec-Fetch-Site: cross-site\r\nContent-Length: 4\r\n\r\ncall",
    ).?;
    try std.testing.expect(!trusted(&view, cross));

    // DNS rebinding: the request arrives with the attacker's own `Host`.
    const rebound = parseRequest(
        "POST /0123456789abcdef0123456789abcdef/api/command HTTP/1.1\r\n" ++
            "Host: evil.example:4321\r\nContent-Length: 4\r\n\r\ncall",
    ).?;
    try std.testing.expect(!trusted(&view, rebound));

    // No `Host` at all is not the browser we opened.
    const nameless = parseRequest("GET /0123456789abcdef0123456789abcdef/ HTTP/1.1\r\n\r\n").?;
    try std.testing.expect(!trusted(&view, nameless));

    // A `fetch` from another origin without an `Origin` header cannot happen
    // in a browser, but a mismatch is refused anyway.
    const empty_origin = parseRequest(
        "POST /0123456789abcdef0123456789abcdef/api/command HTTP/1.1\r\nHost: 127.0.0.1:4321\r\n" ++
            "Origin: null\r\nContent-Length: 4\r\n\r\ncall",
    ).?;
    try std.testing.expect(!trusted(&view, empty_origin));
}

test "every route needs the token" {
    const token = "0123456789abcdef0123456789abcdef";
    try std.testing.expectEqualStrings("/", tokenRoute(token, "/0123456789abcdef0123456789abcdef/").?);
    try std.testing.expectEqualStrings("", tokenRoute(token, "/0123456789abcdef0123456789abcdef").?);
    try std.testing.expectEqualStrings("/api/poll", tokenRoute(token, "/0123456789abcdef0123456789abcdef/api/poll").?);

    // The bare routes, a short prefix and a longer one are all refused.
    try std.testing.expect(tokenRoute(token, "/") == null);
    try std.testing.expect(tokenRoute(token, "/api/poll") == null);
    try std.testing.expect(tokenRoute(token, "/0123/api/poll") == null);
    try std.testing.expect(tokenRoute(token, "/0123456789abcdef0123456789abcdef0") == null);
}

test "poll hands back the state and only the lines a page has not seen" {
    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();

    bridge.push("{\"type\":\"state\",\"state\":\"idle\",\"registered\":true}");
    bridge.push("{\"type\":\"threads\",\"items\":[]}");
    bridge.push("{\"type\":\"history\",\"items\":[]}");

    const all = try bridge.pollBody(null);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"seq\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"state\":{\"type\":\"state\",\"state\":\"idle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "threads") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "history") != null);

    const caught_up = try bridge.pollBody(2);
    defer std.testing.allocator.free(caught_up);
    try std.testing.expect(std.mem.indexOf(u8, caught_up, "\"lines\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, caught_up, "\"reset\":false") != null);

    const one_behind = try bridge.pollBody(1);
    defer std.testing.allocator.free(one_behind);
    try std.testing.expect(std.mem.indexOf(u8, one_behind, "history") != null);
    try std.testing.expect(std.mem.indexOf(u8, one_behind, "threads") == null);

    // A state line replaces the previous one instead of queueing up.
    bridge.push("{\"type\":\"state\",\"state\":\"active\"}");
    const next = try bridge.pollBody(2);
    defer std.testing.allocator.free(next);
    try std.testing.expect(std.mem.indexOf(u8, next, "\"state\":\"active\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, next, "\"seq\":2") != null);
}

test "a phone book line larger than a megabyte reaches the page whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The same shape the panel test uses: 40000 entries in one protocol line.
    var line = std.ArrayList(u8).init(std.testing.allocator);
    defer line.deinit();
    const w = line.writer();
    try w.writeAll("{\"type\":\"contacts\",\"items\":[");
    var i: usize = 0;
    while (i < 40000) : (i += 1) {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"name\":\"Contact {d}\",\"number\":\"9{d:0>5}\"}}", .{ i, i });
    }
    try w.writeAll("]}\n");
    // Beyond the 1 MiB cap this reader used to stop appending at.
    try std.testing.expect(line.items.len > 1024 * 1024);

    try tmp.dir.writeFile(.{ .sub_path = "ipc.log", .data = line.items });
    var file = try tmp.dir.openFile("ipc.log", .{});
    defer file.close();

    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();
    readLoop(&bridge, file);

    const body = try bridge.pollBody(null);
    defer std.testing.allocator.free(body);
    // The last entry is what a truncated line loses, so it is the assertion.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"number\":\"939999\"") != null);
}

test "a page that fell behind the buffer is told to reload" {
    var bridge = Bridge.init(std.testing.allocator);
    defer bridge.deinit();
    bridge.limit = 2;

    bridge.push("{\"type\":\"thread\",\"peer\":\"a\",\"items\":[]}");
    bridge.push("{\"type\":\"thread\",\"peer\":\"b\",\"items\":[]}");
    bridge.push("{\"type\":\"thread\",\"peer\":\"c\",\"items\":[]}");

    const body = try bridge.pollBody(0);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reset\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"peer\":\"a\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"peer\":\"b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"peer\":\"c\"") != null);
}

test "gui files are found in the checkout and next to an installed binary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("gui");
    try tmp.dir.writeFile(.{ .sub_path = "gui/panel.html", .data = "<!doctype html>" });
    try tmp.dir.makePath("zig-out/bin");
    try tmp.dir.makePath("prefix/bin");
    try tmp.dir.makePath("prefix/share/voipdialer/gui");
    try tmp.dir.writeFile(.{ .sub_path = "prefix/share/voipdialer/gui/panel.html", .data = "<!doctype html>" });

    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);

    const checkout_exe = try std.fs.path.join(std.testing.allocator, &.{ root, "zig-out", "bin", "voipdialer" });
    defer std.testing.allocator.free(checkout_exe);
    const checkout = try findGuiDir(std.testing.allocator, checkout_exe, "panel.html");
    defer std.testing.allocator.free(checkout);
    try std.testing.expect(std.mem.endsWith(u8, checkout, "/gui"));
    try std.testing.expect(!std.mem.endsWith(u8, checkout, "zig-out/gui"));

    const installed_exe = try std.fs.path.join(std.testing.allocator, &.{ root, "prefix", "bin", "voipdialer" });
    defer std.testing.allocator.free(installed_exe);
    const installed = try findGuiDir(std.testing.allocator, installed_exe, "panel.html");
    defer std.testing.allocator.free(installed);
    try std.testing.expect(std.mem.endsWith(u8, installed, "share/voipdialer/gui"));

    try std.testing.expectError(error.GuiNotFound, findGuiDir(std.testing.allocator, installed_exe, "shell.qml"));
}
