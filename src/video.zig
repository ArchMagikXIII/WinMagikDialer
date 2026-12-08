//! H.264 video over RTP (RFC 6184), encoded/decoded with ffmpeg.
//!
//! The dialer never links a codec library: it pipes frames through ffmpeg, so
//! video works wherever ffmpeg does. Video is experimental and off by default.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");

pub const clock_rate: u32 = 90000;
/// Keep RTP packets comfortably below typical 1500-byte MTUs.
pub const max_packet_payload: usize = 1200;

pub const Config = struct {
    source: []const u8 = "testsrc",
    device: []const u8 = "",
    width: u32 = 640,
    height: u32 = 480,
    fps: u32 = 15,
};

/// Sends one RTP payload to the peer.
pub const PacketSink = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, payload: []const u8, marker: bool, timestamp: u32) void,
};

/// Splits an Annex-B H.264 byte stream into NAL units.
pub const NalSplitter = struct {
    buf: std.ArrayList(u8),
    scanned: usize = 0,

    pub fn init(allocator: std.mem.Allocator) NalSplitter {
        return .{ .buf = std.ArrayList(u8).init(allocator) };
    }

    pub fn deinit(self: *NalSplitter) void {
        self.buf.deinit();
    }

    pub fn feed(self: *NalSplitter, data: []const u8) !void {
        try self.buf.appendSlice(data);
    }

    /// Pop the next complete NAL unit (without start code), if available.
    pub fn next(self: *NalSplitter) ?[]const u8 {
        const start = findStartCode(self.buf.items, 0) orelse {
            self.trimPrefix();
            return null;
        };
        const nal_start = start.code_len + start.index;
        const next_code = findStartCode(self.buf.items, nal_start);
        if (next_code) |nc| {
            const nal = self.buf.items[nal_start..nc.index];
            if (nal.len == 0) {
                self.discard(nc.index);
                return self.next();
            }
            return nal;
        }
        // Keep at most one incomplete NAL; guard against an endless stream.
        if (self.buf.items.len - nal_start > 8 * 1024 * 1024) {
            self.buf.clearRetainingCapacity();
        }
        return null;
    }

    /// Remove already-consumed bytes once the caller is done with the slice.
    pub fn consume(self: *NalSplitter, nal: []const u8) void {
        const end = @intFromPtr(nal.ptr) - @intFromPtr(self.buf.items.ptr) + nal.len;
        self.discard(end);
    }

    /// Pop the trailing NAL once the stream has ended, treating the end of the
    /// buffer as its terminator. Do not use while the stream is still live.
    pub fn nextAtEof(self: *NalSplitter) ?[]const u8 {
        const start = findStartCode(self.buf.items, 0) orelse {
            self.buf.clearRetainingCapacity();
            return null;
        };
        const nal_start = start.code_len + start.index;
        if (nal_start >= self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            return null;
        }
        return self.buf.items[nal_start..];
    }

    fn trimPrefix(self: *NalSplitter) void {
        if (self.buf.items.len > 4 * 1024 * 1024) self.buf.clearRetainingCapacity();
    }

    fn discard(self: *NalSplitter, upto: usize) void {
        if (upto == 0 or upto > self.buf.items.len) return;
        std.mem.copyForwards(u8, self.buf.items[0 .. self.buf.items.len - upto], self.buf.items[upto..]);
        self.buf.items.len -= upto;
    }
};

const StartCode = struct { index: usize, code_len: usize };

fn findStartCode(data: []const u8, from: usize) ?StartCode {
    var i = from;
    while (i + 3 <= data.len) : (i += 1) {
        if (data[i] == 0 and data[i + 1] == 0) {
            if (data[i + 2] == 1) return .{ .index = i, .code_len = 3 };
            if (i + 4 <= data.len and data[i + 2] == 0 and data[i + 3] == 1) {
                return .{ .index = i, .code_len = 4 };
            }
        }
    }
    return null;
}

pub fn nalType(nal: []const u8) u8 {
    if (nal.len == 0) return 0;
    return nal[0] & 0x1F;
}

pub fn isVcl(nal: []const u8) bool {
    const t = nalType(nal);
    return t == 1 or t == 5;
}

/// Packetize one NAL unit. `marker` is set on the final packet.
pub fn packetize(nal: []const u8, sink: PacketSink, timestamp: u32, marker: bool) !void {
    if (nal.len == 0) return;

    if (nal.len <= max_packet_payload) {
        sink.send(sink.ctx, nal, marker, timestamp);
        return;
    }

    // FU-A fragmentation.
    const indicator: u8 = (nal[0] & 0xE0) | 28; // F|NRI kept, type = FU-A
    const nal_type = nalType(nal);
    var offset: usize = 1;
    while (offset < nal.len) {
        const chunk = @min(max_packet_payload - 2, nal.len - offset);
        const is_start = offset == 1;
        const is_end = offset + chunk >= nal.len;

        var header: [2]u8 = .{ indicator, nal_type };
        if (is_start) header[1] |= 0x80;
        if (is_end) header[1] |= 0x40;

        var packet: [max_packet_payload]u8 = undefined;
        @memcpy(packet[0..2], &header);
        @memcpy(packet[2 .. chunk + 2], nal[offset .. offset + chunk]);
        sink.send(sink.ctx, packet[0 .. chunk + 2], marker and is_end, timestamp);
        offset += chunk;
    }
}

/// Reassembles H.264 NAL units from RTP payloads.
pub const Depacketizer = struct {
    buffer: std.ArrayList(u8),
    fu_active: bool = false,
    nal_header: u8 = 0,

    pub fn init(allocator: std.mem.Allocator) Depacketizer {
        return .{ .buffer = std.ArrayList(u8).init(allocator) };
    }

    pub fn deinit(self: *Depacketizer) void {
        self.buffer.deinit();
    }

    /// Returns a complete Annex-B framed NAL unit, or null if more fragments
    /// are needed.
    pub fn push(self: *Depacketizer, payload: []const u8) !?[]const u8 {
        if (payload.len == 0) return null;
        const t = payload[0] & 0x1F;

        if (t == 28) { // FU-A
            if (payload.len < 3) return null;
            const fu = payload[1];
            const is_start = (fu & 0x80) != 0;
            const is_end = (fu & 0x40) != 0;
            if (is_start) {
                self.buffer.clearRetainingCapacity();
                self.nal_header = (payload[0] & 0xE0) | (fu & 0x1F);
                self.fu_active = true;
                try self.buffer.append(0);
                try self.buffer.append(0);
                try self.buffer.append(0);
                try self.buffer.append(1);
                try self.buffer.append(self.nal_header);
            } else if (!self.fu_active) {
                return null;
            }
            try self.buffer.appendSlice(payload[2..]);
            if (is_end) {
                self.fu_active = false;
                return self.buffer.items;
            }
            return null;
        }

        if (t == 24) { // STAP-A
            self.buffer.clearRetainingCapacity();
            try self.buffer.appendSlice(&[_]u8{ 0, 0, 0, 1 });
            var i: usize = 1;
            while (i + 2 <= payload.len) {
                const size = std.mem.readInt(u16, payload[i..][0..2], .big);
                i += 2;
                if (i + size > payload.len) break;
                try self.buffer.appendSlice(payload[i .. i + size]);
                i += size;
            }
            return self.buffer.items;
        }

        if (t >= 1 and t <= 23) { // single NAL unit
            self.buffer.clearRetainingCapacity();
            try self.buffer.appendSlice(&[_]u8{ 0, 0, 0, 1 });
            try self.buffer.appendSlice(payload);
            return self.buffer.items;
        }
        return null;
    }
};

/// The command to run for `name`: a copy beside the dialer wins over `PATH`, so
/// the Windows app folder can ship ffmpeg.exe and video works on a machine
/// where ffmpeg was never installed.
fn toolArg(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (util.toolBesideExe(allocator, name)) |path| return path;
    return allocator.dupe(u8, name);
}

/// The video tool that cannot be run, or null when video can work: ffmpeg
/// always, ffplay only when received video is displayed.
pub fn missingTool(allocator: std.mem.Allocator, display: bool) ?[]const u8 {
    if (!util.commandExists(allocator, "ffmpeg")) return "ffmpeg";
    if (display and !util.commandExists(allocator, "ffplay")) return "ffplay";
    return null;
}

/// Where a missing video tool comes from: the same build the Windows installer
/// downloads, so the app's own download and the installer's are one file.
pub const tools_url = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip";

/// Whether this build can fetch the tools itself. The download is a Windows
/// build of ffmpeg and runs through the PowerShell every Windows has; other
/// platforms get ffmpeg from their package manager.
pub fn canFetchTools() bool {
    return builtin.os.tag == .windows;
}

/// A download's progress: the bytes written so far and the total the server
/// announced (0 when it did not say). Called on the downloading thread, once
/// per chunk.
pub const ProgressFn = *const fn (ctx: ?*anyopaque, got: u64, total: u64) void;

/// Downloads ffmpeg and ffplay beside the dialer, where `toolBesideExe` looks
/// first, so the next call has video. Null means both landed; otherwise the
/// slice is a sentence for the panel's notice line, allocated with `allocator`
/// and owned by the caller. `progress` hears about every chunk as it lands, so
/// the page can draw a percentage instead of only a clock.
pub fn fetchTools(allocator: std.mem.Allocator, ctx: ?*anyopaque, progress: ?ProgressFn) ?[]u8 {
    if (fetchTools_inner(allocator, ctx, progress)) |result| {
        return result;
    } else |e| {
        return std.fmt.allocPrint(allocator, "the video tools could not be fetched ({s})", .{@errorName(e)}) catch null;
    }
}

fn fetchTools_inner(allocator: std.mem.Allocator, ctx: ?*anyopaque, progress: ?ProgressFn) !?[]u8 {
    if (comptime builtin.os.tag != .windows) {
        return try allocator.dupe(u8, "video tools are fetched on Windows only - install ffmpeg and ffplay");
    }

    const exe = std.fs.selfExePathAlloc(allocator) catch
        return try allocator.dupe(u8, "cannot find the dialer's own folder");
    defer allocator.free(exe);
    const dir = std.fs.path.dirname(exe) orelse
        return try allocator.dupe(u8, "cannot find the dialer's own folder");

    // PowerShell reads its script from the command line, where a path with a
    // quote in it has to be escaped the PowerShell way: doubled.
    var quoted_dir = std.ArrayList(u8).init(allocator);
    defer quoted_dir.deinit();
    for (dir) |c| {
        if (c == '\'') try quoted_dir.append('\'');
        try quoted_dir.append(c);
    }

    var script = std.ArrayList(u8).init(allocator);
    defer script.deinit();
    const w = script.writer();
    // The download is .NET's, not PowerShell's own cmdlet: this runs on the
    // Windows PowerShell 5.1 that ships with the OS, where the archive has to
    // be opened as a zip and only the two tools taken out of it (the real
    // build is 120 MB, ~220 MB unpacked).
    try w.writeAll(
        \\$ErrorActionPreference = 'Stop'
        \\[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        \\$url = if ($env:VOIPDIALER_FFMPEG_URL) { $env:VOIPDIALER_FFMPEG_URL } else {
    );
    try w.print("  '{s}'\n", .{tools_url});
    try w.writeAll(
        \\}
        \\$zip = Join-Path $env:TEMP ('voipdialer-tools-' + [guid]::NewGuid().ToString('N') + '.zip')
        \\Add-Type -AssemblyName System.IO.Compression.FileSystem
        \\try {
        \\  # A chunk at a time rather than DownloadFile: the bytes printed here
        \\  # are the panel's percentage, so they have to leave as they arrive.
        \\  $request = [Net.WebRequest]::Create($url)
        \\  $request.Timeout = 120000
        \\  $response = $request.GetResponse()
        \\  $total = [Math]::Max(0, $response.ContentLength)
        \\  $source = $response.GetResponseStream()
        \\  $file = [IO.File]::Create($zip)
        \\  try {
        \\    $buffer = New-Object byte[] 262144
        \\    $got = 0
        \\    while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
        \\      $file.Write($buffer, 0, $read)
        \\      $got += $read
        \\      [Console]::Out.WriteLine('progress ' + $got + ' ' + $total)
        \\      [Console]::Out.Flush()
        \\    }
        \\  } finally {
        \\    $file.Dispose()
        \\    $source.Dispose()
        \\    $response.Dispose()
        \\  }
        \\  $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        \\  try {
        \\    foreach ($name in @('ffmpeg.exe', 'ffplay.exe')) {
        \\      $entry = $archive.Entries | Where-Object {
        \\        $_.FullName -match ('(^|[\\/])' + [regex]::Escape($name) + '$')
        \\      } | Select-Object -First 1
        \\      if (-not $entry) { throw ('the download did not contain ' + $name) }
    );
    try w.print("      $target = Join-Path '{s}' $name\n", .{quoted_dir.items});
    try w.writeAll(
        \\      [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
        \\      if ((Get-Item -LiteralPath $target).Length -lt 512KB) {
        \\        Remove-Item -LiteralPath $target -Force
        \\        throw ('the downloaded ' + $name + ' is not the real tool')
        \\      }
        \\    }
        \\  } finally { $archive.Dispose() }
        \\  'ok'
        \\} catch {
        \\  'failed ' + $_.Exception.Message
        \\} finally {
        \\  Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
        \\}
    );

    // Absolute, because the download has to work in a process whose PATH may
    // hold nothing PowerShell-like (a shrunken PATH is how the suite makes
    // video unavailable).
    const system_root = util.envVar(allocator, "SystemRoot");
    defer if (system_root) |root| allocator.free(root);
    const powershell = if (system_root) |root|
        try std.fmt.allocPrint(allocator, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{root})
    else
        try allocator.dupe(u8, "powershell.exe");
    defer allocator.free(powershell);

    const argv = [_][]const u8{
        powershell, "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", script.items,
    };
    var child = std.process.Child.init(&argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    child.spawn() catch |e| return try std.fmt.allocPrint(
        allocator,
        "the download could not start ({s}) - install ffmpeg and ffplay instead",
        .{@errorName(e)},
    );

    // Read stdout as it comes: one `progress <got> <total>` line per chunk, and
    // the last line is the verdict. Reading to EOF before waiting keeps a long
    // error from filling the pipe and stalling a process this side waits for.
    var verdict = std.ArrayList(u8).init(allocator);
    defer verdict.deinit();
    var stdout = std.io.bufferedReader(child.stdout.?.reader());
    var line_buf: [4096]u8 = undefined;
    while (true) {
        const line = stdout.reader().readUntilDelimiterOrEof(&line_buf, '\n') catch |e| {
            // A longer line is drained a buffer at a time rather than left in
            // the pipe to block the child on its next write.
            if (e == error.StreamTooLong) continue;
            break;
        } orelse break;
        const text = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, text, "progress ")) {
            var fields = std.mem.tokenizeScalar(u8, text["progress ".len..], ' ');
            const got = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch continue;
            const total = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
            if (progress) |note| note(ctx, got, total);
            continue;
        }
        verdict.clearRetainingCapacity();
        verdict.appendSlice(text) catch break;
    }
    _ = child.wait() catch {};

    const answer = std.mem.trim(u8, verdict.items, " \t\r\n");
    if (std.mem.eql(u8, answer, "ok")) return null;
    if (std.mem.startsWith(u8, answer, "failed ")) {
        return try std.fmt.allocPrint(
            allocator,
            "{s} - video stays off until ffmpeg is installed",
            .{answer["failed ".len..]},
        );
    }
    return try std.fmt.allocPrint(allocator, "the download ended without an answer - install ffmpeg and ffplay", .{});
}

/// Runs ffmpeg to produce an H.264 Annex-B stream from the configured source.
pub const Encoder = struct {
    child: std.process.Child,
    stdout: std.fs.File,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fps: u32,

    pub fn spawn(allocator: std.mem.Allocator, cfg: Config) !Encoder {
        var argv = std.ArrayList([]const u8).init(allocator);
        defer argv.deinit();

        const size = try std.fmt.allocPrint(allocator, "{d}x{d}", .{ cfg.width, cfg.height });
        defer allocator.free(size);
        const rate = try std.fmt.allocPrint(allocator, "{d}", .{cfg.fps});
        defer allocator.free(rate);
        const gop = try std.fmt.allocPrint(allocator, "{d}", .{cfg.fps * 2});
        defer allocator.free(gop);
        const params = try std.fmt.allocPrint(allocator, "repeat-headers=1:keyint={d}", .{cfg.fps * 2});
        defer allocator.free(params);
        const tool = try toolArg(allocator, "ffmpeg");
        defer allocator.free(tool);

        try argv.appendSlice(&.{ tool, "-hide_banner", "-loglevel", "error", "-nostdin" });

        // Must outlive spawn(): freeing this in the branch below would leave
        // argv pointing at freed memory.
        var filter_input: ?[]u8 = null;
        defer if (filter_input) |f| allocator.free(f);

        if (std.mem.eql(u8, cfg.source, "testsrc")) {
            filter_input = try std.fmt.allocPrint(allocator, "testsrc=size={s}:rate={s}", .{ size, rate });
            // -re paces the synthetic source to wall clock; without it ffmpeg
            // renders frames as fast as the CPU allows and floods the network.
            try argv.appendSlice(&.{ "-re", "-f", "lavfi", "-i", filter_input.? });
        } else if (std.mem.eql(u8, cfg.source, "v4l2")) {
            const dev = if (cfg.device.len > 0) cfg.device else "/dev/video0";
            try argv.appendSlice(&.{ "-f", "v4l2", "-framerate", rate, "-video_size", size, "-i", dev });
        } else if (std.mem.eql(u8, cfg.source, "x11grab")) {
            const disp = if (cfg.device.len > 0) cfg.device else ":0.0";
            try argv.appendSlice(&.{ "-f", "x11grab", "-framerate", rate, "-video_size", size, "-i", disp });
        } else if (std.mem.eql(u8, cfg.source, "pipewire")) {
            const node = if (cfg.device.len > 0) cfg.device else "0";
            try argv.appendSlice(&.{ "-f", "pipewire", "-framerate", rate, "-i", node });
        } else {
            util.err("unknown video.source '{s}' (use testsrc, v4l2, x11grab or pipewire)", .{cfg.source});
            return error.InvalidSource;
        }

        try argv.appendSlice(&.{
            "-c:v",         "libx264",
            "-preset",      "ultrafast",
            "-tune",        "zerolatency",
            "-profile:v",   "baseline",
            "-pix_fmt",     "yuv420p",
            "-g",           gop,
            "-x264-params", params,
            "-f",           "h264",
            "pipe:1",
        });

        var child = std.process.Child.init(argv.items, allocator);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Inherit;
        try child.spawn();

        const stdout = child.stdout orelse {
            _ = child.kill() catch {};
            return error.SpawnFailed;
        };
        return .{ .child = child, .stdout = stdout, .fps = cfg.fps };
    }

    /// Read the video stream and hand packetized NALs to `sink`. Blocks.
    pub fn run(self: *Encoder, allocator: std.mem.Allocator, sink: PacketSink) !void {
        var splitter = NalSplitter.init(allocator);
        defer splitter.deinit();

        var timestamp: u32 = 0;
        const step = clock_rate / @max(self.fps, 1);

        var chunk: [64 * 1024]u8 = undefined;
        while (self.running.load(.acquire)) {
            const n = self.stdout.read(&chunk) catch break;
            if (n == 0) break;
            try splitter.feed(chunk[0..n]);

            while (splitter.next()) |nal| {
                sendNal(nal, sink, &timestamp, step);
                splitter.consume(nal);
            }
        }

        // Emit whatever ffmpeg left buffered before it exited.
        while (splitter.nextAtEof()) |nal| {
            sendNal(nal, sink, &timestamp, step);
            splitter.consume(nal);
        }
    }

    fn sendNal(nal: []const u8, sink: PacketSink, timestamp: *u32, step: u32) void {
        if (isVcl(nal)) {
            packetize(nal, sink, timestamp.*, true) catch {};
            timestamp.* +%= step;
        } else if (nalType(nal) == 7 or nalType(nal) == 8 or nalType(nal) == 6) {
            packetize(nal, sink, timestamp.*, false) catch {};
        }
    }

    pub fn stop(self: *Encoder) void {
        self.running.store(false, .release);
        _ = self.child.kill() catch {};
        _ = self.child.wait() catch {};
    }
};

/// Runs ffplay to display a received H.264 stream on stdin.
pub const Decoder = struct {
    child: std.process.Child,
    stdin: std.fs.File,

    pub fn spawn(allocator: std.mem.Allocator, title: []const u8) !Decoder {
        const window_title = try std.fmt.allocPrint(allocator, "voipdialer video - {s}", .{title});
        defer allocator.free(window_title);
        const tool = try toolArg(allocator, "ffplay");
        defer allocator.free(tool);

        const argv = [_][]const u8{
            tool,            "-hide_banner", "-loglevel",        "error",
            "-fflags",       "nobuffer",     "-flags",           "low_delay",
            "-probesize",    "32",           "-analyzeduration", "0",
            "-f",            "h264",         "-i",               "pipe:0",
            "-window_title", window_title,   "-autoexit",
        };
        var child = std.process.Child.init(&argv, allocator);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        try child.spawn();
        const stdin = child.stdin orelse {
            _ = child.kill() catch {};
            return error.SpawnFailed;
        };
        return .{ .child = child, .stdin = stdin };
    }

    pub fn write(self: *Decoder, bytes: []const u8) void {
        self.stdin.writeAll(bytes) catch {};
    }

    pub fn stop(self: *Decoder) void {
        self.stdin.close();
        // The child holds a copy of that pipe. Closing it again from
        // `cleanupStreams` is an invalid handle on Windows, which panics.
        self.child.stdin = null;
        _ = self.child.kill() catch {};
        _ = self.child.wait() catch {};
    }
};

test "nal splitter handles 3 and 4 byte start codes" {
    var s = NalSplitter.init(std.testing.allocator);
    defer s.deinit();

    try s.feed(&[_]u8{ 0, 0, 0, 1, 0x67, 0xAA, 0xBB, 0, 0, 1, 0x68, 0xCC, 0, 0, 0, 1, 0x65, 0xDD });
    const nal1 = s.next() orelse return error.TestExpectedNal;
    try std.testing.expectEqual(@as(u8, 0x67), nal1[0]);
    try std.testing.expectEqual(@as(usize, 3), nal1.len);
    s.consume(nal1);

    const nal2 = s.next() orelse return error.TestExpectedNal;
    try std.testing.expectEqual(@as(u8, 0x68), nal2[0]);
    try std.testing.expectEqual(@as(usize, 2), nal2.len);
    s.consume(nal2);

    // The trailing NAL has no terminating start code yet.
    try std.testing.expectEqual(@as(?[]const u8, null), s.next());
    const nal3 = s.nextAtEof() orelse return error.TestExpectedNal;
    try std.testing.expectEqual(@as(u8, 0x65), nal3[0]);
    s.consume(nal3);
    try std.testing.expectEqual(@as(?[]const u8, null), s.next());
}

const TestSink = struct {
    packets: usize = 0,
    last_marker: bool = false,
    last_ts: u32 = 0,

    fn send(ctx: *anyopaque, payload: []const u8, marker: bool, ts: u32) void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        _ = payload;
        self.packets += 1;
        self.last_marker = marker;
        self.last_ts = ts;
    }
};

test "small nal becomes a single packet" {
    var sink = TestSink{};
    const nal = [_]u8{ 0x65, 0x01, 0x02 };
    try packetize(&nal, .{ .ctx = &sink, .send = TestSink.send }, 9000, true);
    try std.testing.expectEqual(@as(usize, 1), sink.packets);
    try std.testing.expect(sink.last_marker);
    try std.testing.expectEqual(@as(u32, 9000), sink.last_ts);
}

test "large nal is fragmented with fu-a" {
    var sink = TestSink{};
    var nal: [3000]u8 = undefined;
    nal[0] = 0x65;
    for (nal[1..]) |*b| b.* = 0x42;

    try packetize(&nal, .{ .ctx = &sink, .send = TestSink.send }, 0, true);
    try std.testing.expect(sink.packets >= 3);
    try std.testing.expect(sink.last_marker);
}

/// Point SDL at its dummy video driver: ffplay still decodes, but it renders
/// nowhere, so the test does not open a window.
fn headlessFfplay() void {
    if (builtin.os.tag != .windows) return;
    _ = std.os.windows.kernel32.SetEnvironmentVariableW(
        std.unicode.utf8ToUtf16LeStringLiteral("SDL_VIDEODRIVER"),
        std.unicode.utf8ToUtf16LeStringLiteral("dummy"),
    );
}

/// Kill the child if it has not finished after 20 s, so a decoder that never
/// returns fails the test instead of hanging the suite.
const KillAfter = struct {
    child: *std.process.Child,
    done: *std.atomic.Value(bool),

    fn run(self: *KillAfter) void {
        var waited_ms: u32 = 0;
        while (waited_ms < 20_000) : (waited_ms += 100) {
            if (self.done.load(.acquire)) return;
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }
        _ = self.child.kill() catch {};
    }
};

// The receive path ends in an ffplay window fed over stdin, which the suite
// otherwise never starts. This hands ffplay a real H.264 stream and expects it
// to decode it and exit cleanly; the Windows app bundles both tools, and CI
// installs them, so without either there is nothing to decode with.
test "ffplay decodes what the video receive path writes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    headlessFfplay();

    const allocator = std.testing.allocator;

    // Eight frames of the same synthetic source the encoder uses, baseline
    // profile and Annex-B, which is what ffplay is handed during a call.
    var encode = std.process.Child.init(&.{
        "ffmpeg",                      "-hide_banner", "-loglevel", "error",
        "-nostdin",                    "-f",           "lavfi",     "-i",
        "testsrc=size=160x120:rate=5", "-frames:v",    "8",         "-c:v",
        "libx264",                     "-preset",      "ultrafast", "-tune",
        "zerolatency",                 "-pix_fmt",     "yuv420p",   "-f",
        "h264",                        "pipe:1",
    }, allocator);
    encode.stdin_behavior = .Ignore;
    encode.stdout_behavior = .Pipe;
    encode.stderr_behavior = .Ignore;
    encode.spawn() catch return error.SkipZigTest; // no ffmpeg here
    const stream = encode.stdout.?.readToEndAlloc(allocator, 4 * 1024 * 1024) catch
        return error.SkipZigTest;
    defer allocator.free(stream);
    _ = encode.wait() catch return error.SkipZigTest;
    if (stream.len == 0) return error.SkipZigTest; // no libx264 here

    var decoder = Decoder.spawn(allocator, "test") catch return error.SkipZigTest; // no ffplay here

    var done = std.atomic.Value(bool).init(false);
    var timeout = KillAfter{ .child = &decoder.child, .done = &done };
    const watchdog = try std.Thread.spawn(.{}, KillAfter.run, .{&timeout});

    decoder.write(stream);
    decoder.stdin.close();
    // `wait` closes the pipes it owns, and this one is closed above already.
    decoder.child.stdin = null;
    const term = decoder.child.wait() catch |e| {
        done.store(true, .release);
        watchdog.join();
        return e;
    };
    done.store(true, .release);
    watchdog.join();

    const code: ?u8 = switch (term) {
        .Exited => |c| c,
        else => null,
    };
    try std.testing.expectEqual(@as(?u8, 0), code);
}

test "depacketizer reassembles fu-a" {
    var d = Depacketizer.init(std.testing.allocator);
    defer d.deinit();

    const start = [_]u8{ 0x7C, 0x85, 0x11, 0x22 };
    const middle = [_]u8{ 0x7C, 0x05, 0x33 };
    const end = [_]u8{ 0x7C, 0x45, 0x44 };

    try std.testing.expectEqual(@as(?[]const u8, null), try d.push(&start));
    try std.testing.expectEqual(@as(?[]const u8, null), try d.push(&middle));
    const nal = (try d.push(&end)).?;

    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 1, 0x65, 0x11, 0x22, 0x33, 0x44 }, nal);
}
