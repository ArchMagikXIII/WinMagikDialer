//! Small shared helpers: logging, time formatting, filesystem paths.

const std = @import("std");
const builtin = @import("builtin");

pub const Level = enum(u8) { debug = 0, info = 1, warn = 2, err = 3 };

var log_mutex: std.Thread.Mutex = .{};

/// Lowest level that is printed: `--log-level` sets it, `-v` sets `.debug`,
/// and a long-running install can leave it at `.warn` to keep the journal
/// readable.
pub var min_level: Level = .info;
pub var use_color: bool = true;

pub fn levelEnabled(level: Level) bool {
    return @intFromEnum(level) >= @intFromEnum(min_level);
}

/// `debug`, `info`, `warn`/`warning` and `error`/`err`, any case.
pub fn parseLevel(name: []const u8) ?Level {
    if (std.ascii.eqlIgnoreCase(name, "debug")) return .debug;
    if (std.ascii.eqlIgnoreCase(name, "info")) return .info;
    if (std.ascii.eqlIgnoreCase(name, "warn") or std.ascii.eqlIgnoreCase(name, "warning")) return .warn;
    if (std.ascii.eqlIgnoreCase(name, "error") or std.ascii.eqlIgnoreCase(name, "err")) return .err;
    return null;
}

fn levelTag(level: Level) []const u8 {
    return switch (level) {
        .debug => "DBG",
        .info => "INF",
        .warn => "WRN",
        .err => "ERR",
    };
}

fn levelColor(level: Level) []const u8 {
    return switch (level) {
        .debug => "\x1b[90m",
        .info => "\x1b[36m",
        .warn => "\x1b[33m",
        .err => "\x1b[31m",
    };
}

/// Thread-safe timestamped log line on stderr.
pub fn log(level: Level, comptime fmt: []const u8, args: anytype) void {
    if (!levelEnabled(level)) return;
    log_mutex.lock();
    defer log_mutex.unlock();

    var buf: [16]u8 = undefined;
    const now = std.time.timestamp();
    const secs_of_day: u64 = @intCast(@mod(now, 86400));
    const stamp = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
        secs_of_day / 3600,
        (secs_of_day % 3600) / 60,
        secs_of_day % 60,
    }) catch "??:??:??";

    const stderr = std.io.getStdErr().writer();
    if (use_color) {
        stderr.print("{s}{s}\x1b[0m {s} ", .{ levelColor(level), stamp, levelTag(level) }) catch return;
    } else {
        stderr.print("{s} {s} ", .{ stamp, levelTag(level) }) catch return;
    }
    stderr.print(fmt, args) catch return;
    stderr.writeAll("\n") catch return;
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    log(.info, fmt, args);
}
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    log(.warn, fmt, args);
}
pub fn err(comptime fmt: []const u8, args: anytype) void {
    log(.err, fmt, args);
}
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    log(.debug, fmt, args);
}

/// The one explanation for a taken `server.local_port`: the frontends print it
/// before they spawn a dialer, and the bind that really fails prints it too, so
/// both say the same thing.
pub fn errPortInUse(port: u16, config_path: []const u8) void {
    err("SIP port {d} is already in use - another voipdialer is probably running;" ++
        " stop it, or set server.local_port = 0 in {s}", .{ port, config_path });
}

pub fn nowMs() i64 {
    return std.time.milliTimestamp();
}

/// Monotonic milliseconds, for timers and durations.
/// Milliseconds on a monotonic clock, based at the wall clock's value when it is
/// first read.
///
/// `std.time.nanoTimestamp` reads the system clock on Windows, which an NTP
/// correction (or a VM resuming) can move forwards or backwards; a deadline
/// computed from it then arrives early or late. Timeouts here are deadlines, so
/// they follow the monotonic clock instead, keeping the wall clock's starting
/// value as the base so the numbers stay positive and roughly epoch-like.
var mono_once = std.once(initMono);
var mono_ok = false;
var mono_origin: std.time.Instant = undefined;
var mono_base_ms: i64 = 0;

fn initMono() void {
    mono_origin = std.time.Instant.now() catch return;
    mono_ok = true;
    mono_base_ms = std.time.milliTimestamp();
}

pub fn monoMs() u64 {
    mono_once.call();
    if (!mono_ok) return @intCast(@max(0, std.time.milliTimestamp()));
    const now = std.time.Instant.now() catch return @intCast(@max(0, mono_base_ms));
    const elapsed_ms: i64 = @intCast(now.since(mono_origin) / std.time.ns_per_ms);
    return @intCast(mono_base_ms + elapsed_ms);
}

fn setSocketTimeout(sock: std.posix.socket_t, option: u32, ms: u32) !void {
    if (comptime builtin.os.tag == .windows) {
        // Winsock reads a DWORD of milliseconds here. A POSIX timeval starts
        // with zero seconds, which Winsock would take as "wait forever".
        const timeout: u32 = ms;
        return std.posix.setsockopt(sock, std.posix.SOL.SOCKET, option, std.mem.asBytes(&timeout));
    }
    const tv = std.posix.timeval{
        .sec = @intCast(ms / 1000),
        .usec = @intCast((ms % 1000) * 1000),
    };
    return std.posix.setsockopt(sock, std.posix.SOL.SOCKET, option, std.mem.asBytes(&tv));
}

pub fn setRecvTimeout(sock: std.posix.socket_t, ms: u32) !void {
    return setSocketTimeout(sock, std.posix.SO.RCVTIMEO, ms);
}

pub fn setSendTimeout(sock: std.posix.socket_t, ms: u32) !void {
    return setSocketTimeout(sock, std.posix.SO.SNDTIMEO, ms);
}

/// Wait until `sock` has something to read, for at most `ms` milliseconds.
///
/// Winsock serialises the blocking calls of one socket: while a thread sits in
/// `recvfrom`, another thread's `sendto` on that same socket never returns. A
/// call has both a reader and senders on one socket, so the readers poll with
/// `select` and only call `recvfrom` once a datagram is waiting, which leaves
/// `sendto` free to run. Other platforms keep the blocking read.
pub fn waitSocketReadable(sock: std.posix.socket_t, ms: u32) bool {
    if (comptime builtin.os.tag == .windows) {
        var set = std.mem.zeroes(std.os.windows.ws2_32.fd_set);
        set.fd_count = 1;
        set.fd_array[0] = sock;
        var tv = std.os.windows.ws2_32.timeval{
            .sec = @intCast(ms / 1000),
            .usec = @intCast((ms % 1000) * 1000),
        };
        return std.os.windows.ws2_32.select(0, &set, null, null, &tv) > 0;
    }
    return true;
}

/// A tool installed next to the dialer itself, if there is one: `<exe dir>/
/// ffmpeg.exe` on Windows, `<exe dir>/ffmpeg` elsewhere. Video runs this copy
/// before it falls back to `PATH`, so a copy that ships with the app is the one
/// that runs, and `doctor` reports the same file instead of calling ffmpeg
/// missing. Zig looks a bare command name up on Windows in `PATH` only, never
/// beside the executable.
pub fn toolBesideExe(allocator: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const exe = std.fs.selfExePathAlloc(allocator) catch return null;
    defer allocator.free(exe);
    const dir = std.fs.path.dirname(exe) orelse return null;
    const file = if (builtin.os.tag == .windows)
        std.fmt.allocPrint(allocator, "{s}.exe", .{name}) catch return null
    else
        allocator.dupe(u8, name) catch return null;
    defer allocator.free(file);
    const path = std.fs.path.join(allocator, &.{ dir, file }) catch return null;
    std.fs.accessAbsolute(path, .{}) catch {
        allocator.free(path);
        return null;
    };
    return path;
}

/// Whether `name` can be run: a copy beside the dialer first, then `PATH`.
/// `doctor` reports the tools with it, and the dialer uses it to explain a
/// video setup it cannot run before a call fails to start one.
pub fn commandExists(allocator: std.mem.Allocator, name: []const u8) bool {
    if (toolBesideExe(allocator, name)) |path| {
        defer allocator.free(path);
        return true;
    }
    const path_env = envVar(allocator, "PATH") orelse return false;
    // The executable is named with the extension on Windows, so a bare name
    // never matches there.
    const file = if (builtin.os.tag == .windows)
        std.fmt.allocPrint(allocator, "{s}.exe", .{name}) catch return false
    else
        allocator.dupe(u8, name) catch return false;
    defer allocator.free(file);
    // ':' on POSIX, ';' on Windows.
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |dir| {
        const candidate = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, file }) catch continue;
        defer allocator.free(candidate);
        std.fs.cwd().access(candidate, .{}) catch continue;
        return true;
    }
    return false;
}

pub fn randomHex(allocator: std.mem.Allocator, byte_count: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, byte_count);
    defer allocator.free(bytes);
    std.crypto.random.bytes(bytes);
    const out = try allocator.alloc(u8, byte_count * 2);
    _ = std.fmt.bufPrint(out, "{s}", .{std.fmt.fmtSliceHexLower(bytes)}) catch unreachable;
    return out;
}

pub fn randomU32() u32 {
    var b: [4]u8 = undefined;
    std.crypto.random.bytes(&b);
    return std.mem.readInt(u32, &b, .big);
}

/// Format a duration in seconds as `1h 02m 03s` / `2m 05s` / `9s`.
pub fn writeDuration(w: anytype, total_seconds: u64) !void {
    const h = total_seconds / 3600;
    const m = (total_seconds % 3600) / 60;
    const s = total_seconds % 60;
    if (h > 0) {
        try w.print("{d}h {d:0>2}m {d:0>2}s", .{ h, m, s });
    } else if (m > 0) {
        try w.print("{d}m {d:0>2}s", .{ m, s });
    } else {
        try w.print("{d}s", .{s});
    }
}

/// Local-time ISO-8601 string (no timezone offset) for the given epoch ms.
pub fn isoTime(allocator: std.mem.Allocator, epoch_ms: i64) ![]u8 {
    const secs: u64 = if (epoch_ms < 0) 0 else @intCast(@divTrunc(epoch_ms, 1000));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();

    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        year_day.year,
        @intFromEnum(month_day.month),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    });
}

/// Environment lookup that works on every target: `std.posix.getenv` is a
/// compile error on Windows (environment strings are WTF-16 there), so that
/// target goes through `std.process.getEnvVarOwned` and allocates. On POSIX the
/// process environment is returned in place, so nothing is allocated.
pub fn envVar(allocator: std.mem.Allocator, key: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        return std.process.getEnvVarOwned(allocator, key) catch null;
    }
    return std.posix.getenv(key);
}

/// A directory for files that belong to no one: `$TMPDIR`, `%TEMP%`/`%TMP%`,
/// or `/tmp`. The caller owns the string, since `envVar` only allocates on
/// Windows and a borrowed one could not be freed safely.
pub fn tempDir(allocator: std.mem.Allocator) ![]u8 {
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |key| {
        const dir = envVar(allocator, key) orelse continue;
        defer if (builtin.os.tag == .windows) allocator.free(dir);
        if (dir.len > 0) return allocator.dupe(u8, dir);
    }
    return allocator.dupe(u8, "/tmp");
}

/// The user's home directory: `$HOME`, or `%USERPROFILE%` on Windows.
pub fn homeDir(allocator: std.mem.Allocator) ?[]const u8 {
    if (envVar(allocator, "HOME")) |home| return home;
    if (builtin.os.tag == .windows) return envVar(allocator, "USERPROFILE");
    return null;
}

/// Default per-user config: `~/.config/voipdialer/dialer.toml`, or
/// `%APPDATA%/voipdialer/dialer.toml` on Windows.
pub fn defaultConfigPath(allocator: std.mem.Allocator) ![]u8 {
    if (builtin.os.tag == .windows) {
        const base = envVar(allocator, "APPDATA") orelse return error.ConfigNotFound;
        return std.fmt.allocPrint(allocator, "{s}/voipdialer/dialer.toml", .{base});
    }
    const home = envVar(allocator, "HOME") orelse return error.ConfigNotFound;
    return std.fmt.allocPrint(allocator, "{s}/.config/voipdialer/dialer.toml", .{home});
}

pub fn expandHome(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0 or path[0] != '~') return allocator.dupe(u8, path);
    const home = homeDir(allocator) orelse return allocator.dupe(u8, path);
    if (path.len == 1) return allocator.dupe(u8, home);
    if (path[1] == '/') return std.fmt.allocPrint(allocator, "{s}{s}", .{ home, path[1..] });
    return allocator.dupe(u8, path);
}

pub fn ensureDir(dir_path: []const u8) !void {
    std.fs.cwd().makePath(dir_path) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
}

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    return try file.readToEndAlloc(allocator, max_bytes);
}

/// Write a file by renaming a temporary sibling into place.
pub fn writeFileAtomic(path: []const u8, data: []const u8) !void {
    const tmp_path = try std.fmt.allocPrint(std.heap.page_allocator, "{s}.tmp", .{path});
    defer std.heap.page_allocator.free(tmp_path);

    const file = try std.fs.cwd().createFile(tmp_path, .{});
    defer file.close();
    try file.writeAll(data);
    try file.sync();
    try std.fs.cwd().rename(tmp_path, path);
}

/// Strip characters commonly pasted with phone numbers and leading `tel:`.
pub fn normalizeNumber(input: []const u8) []const u8 {
    var s = std.mem.trim(u8, input, " \t\r\n");
    if (std.mem.startsWith(u8, s, "tel:")) s = s[4..];
    return s;
}

test "duration formatting" {
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    try writeDuration(buf.writer(), 9);
    try std.testing.expectEqualStrings("9s", buf.items);
    buf.clearRetainingCapacity();
    try writeDuration(buf.writer(), 125);
    try std.testing.expectEqualStrings("2m 05s", buf.items);
    buf.clearRetainingCapacity();
    try writeDuration(buf.writer(), 3723);
    try std.testing.expectEqualStrings("1h 02m 03s", buf.items);
}

test "iso time" {
    const s = try isoTime(std.testing.allocator, 1700000000000);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqual(@as(usize, 19), s.len);
    try std.testing.expectEqualStrings("2023-11-14", s[0..10]);
}

test "normalize number" {
    try std.testing.expectEqualStrings("+15551234567", normalizeNumber(" tel:+15551234567 "));
}

test "log level parsing and filtering" {
    try std.testing.expectEqual(Level.debug, parseLevel("debug").?);
    try std.testing.expectEqual(Level.info, parseLevel("INFO").?);
    try std.testing.expectEqual(Level.warn, parseLevel("warning").?);
    try std.testing.expectEqual(Level.warn, parseLevel("warn").?);
    try std.testing.expectEqual(Level.err, parseLevel("error").?);
    try std.testing.expectEqual(Level.err, parseLevel("err").?);
    try std.testing.expect(parseLevel("loud") == null);

    // The level is process-wide, so the test puts it back.
    const saved = min_level;
    defer min_level = saved;

    min_level = .warn;
    try std.testing.expect(!levelEnabled(.debug));
    try std.testing.expect(!levelEnabled(.info));
    try std.testing.expect(levelEnabled(.warn));
    try std.testing.expect(levelEnabled(.err));

    min_level = .debug;
    try std.testing.expect(levelEnabled(.debug));

    min_level = .err;
    try std.testing.expect(!levelEnabled(.warn));
}

test "environment lookup finds a variable the process has" {
    // An arena absorbs the allocation the Windows path makes.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(envVar(arena.allocator(), "PATH") != null);
    try std.testing.expect(envVar(arena.allocator(), "VOIPDIALER_TEST_UNSET_VAR") == null);
}

test "there is always a temp directory, and the caller owns it" {
    // With every variable unset it still answers, which is what a doctor run
    // on a stripped-down machine needs.
    const dir = try tempDir(std.testing.allocator);
    defer std.testing.allocator.free(dir);
    try std.testing.expect(dir.len > 0);
    const name = try std.fs.path.join(std.testing.allocator, &.{ dir, "file.wav" });
    defer std.testing.allocator.free(name);
    try std.testing.expect(std.mem.endsWith(u8, name, "file.wav"));
}
