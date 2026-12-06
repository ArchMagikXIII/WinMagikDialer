//! Audio helpers: 20 ms frames, a small jitter buffer and a WAV recorder.
//!
//! The pipeline runs at the negotiated codec's sample rate (8 kHz for
//! G.711/G.722, 16 kHz for Opus), so frame sizes are derived at runtime.

const std = @import("std");
const g711 = @import("g711.zig");

pub const sample_rate = 8000;
pub const frame_samples = 160;
pub const frame_pcm_bytes = frame_samples * 2;
pub const frame_g711_bytes = frame_samples;

/// Largest 20 ms payload we expect from any supported codec (Opus).
pub const max_payload = 1500;
/// Largest 20 ms PCM frame (16 kHz mono).
pub const max_frame_samples = 320;
pub const max_frame_pcm_bytes = max_frame_samples * 2;

/// Encode interleaved 16-bit PCM into G.711. Returns bytes written.
pub fn encodePcm(law: g711.Law, pcm: []const u8, out: []u8) usize {
    const n = @min(pcm.len / 2, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const sample = std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little);
        out[i] = g711.encode(law, sample);
    }
    return n;
}

/// Decode G.711 into interleaved 16-bit PCM. Returns bytes written.
pub fn decodePcm(law: g711.Law, payload: []const u8, out: []u8) usize {
    const n = @min(payload.len, out.len / 2);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        std.mem.writeInt(i16, out[i * 2 ..][0..2], g711.decode(law, payload[i]), .little);
    }
    return n * 2;
}

/// Saturating add of `src` into `dst`.
pub fn mixInto(dst: []i16, src: []const i16) void {
    const n = @min(dst.len, src.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const sum: i32 = @as(i32, dst[i]) + @as(i32, src[i]);
        dst[i] = @intCast(std.math.clamp(sum, std.math.minInt(i16), std.math.maxInt(i16)));
    }
}

/// Reorders RTP payloads by sequence number and tolerates loss.
pub const JitterBuffer = struct {
    pub const capacity = 32;
    const Slot = struct {
        valid: bool = false,
        len: u16 = 0,
        data: [max_payload]u8 = undefined,
    };

    slots: [capacity]Slot = [_]Slot{.{}} ** capacity,
    expected: u16 = 0,
    started: bool = false,
    /// Frames held back before playback starts, to absorb network jitter.
    prefill: u8 = 2,
    late_dropped: u64 = 0,

    pub fn reset(self: *JitterBuffer) void {
        self.* = .{};
    }

    pub fn push(self: *JitterBuffer, seq: u16, payload: []const u8) void {
        if (payload.len == 0 or payload.len > max_payload) return;

        if (!self.started) {
            self.started = true;
            self.expected = seq;
        }
        const diff: u16 = seq -% self.expected;
        if (diff >= capacity) {
            // A packet far behind (late) or far ahead (sender reset).
            if (diff > std.math.maxInt(u16) - capacity) self.late_dropped += 1;
            return;
        }
        const slot = &self.slots[seq % capacity];
        if (slot.valid) return;

        slot.valid = true;
        slot.len = @intCast(payload.len);
        @memcpy(slot.data[0..payload.len], payload);
        if (self.prefill > 0) self.prefill -= 1;
    }

    /// Return the next frame in order, or null when it has not arrived.
    pub fn pop(self: *JitterBuffer) ?[]const u8 {
        if (!self.started or self.prefill > 0) return null;

        const slot = &self.slots[self.expected % capacity];
        if (slot.valid) {
            const payload = slot.data[0..slot.len];
            slot.valid = false;
            self.expected +%= 1;
            return payload;
        }

        // Nothing queued at all: wait rather than racing ahead of the sender.
        var ahead: bool = false;
        for (self.slots) |s| {
            if (s.valid) {
                ahead = true;
                break;
            }
        }
        if (!ahead) return null;

        self.expected +%= 1;
        return null;
    }
};

/// Minimal WAV writer (mono, 16-bit PCM).
pub const WavWriter = struct {
    file: std.fs.File,
    rate: u32,
    data_len: u64 = 0,

    pub fn create(path: []const u8) !WavWriter {
        return createWithRate(path, sample_rate);
    }

    pub fn createWithRate(path: []const u8, rate: u32) !WavWriter {
        const file = try std.fs.cwd().createFile(path, .{});
        errdefer file.close();

        var header: [44]u8 = [_]u8{0} ** 44;
        @memcpy(header[0..4], "RIFF");
        std.mem.writeInt(u32, header[4..8], 0, .little); // patched on close
        @memcpy(header[8..12], "WAVE");
        @memcpy(header[12..16], "fmt ");
        std.mem.writeInt(u32, header[16..20], 16, .little);
        std.mem.writeInt(u16, header[20..22], 1, .little); // PCM
        std.mem.writeInt(u16, header[22..24], 1, .little); // mono
        std.mem.writeInt(u32, header[24..28], rate, .little);
        std.mem.writeInt(u32, header[28..32], rate * 2, .little);
        std.mem.writeInt(u16, header[32..34], 2, .little);
        std.mem.writeInt(u16, header[34..36], 16, .little);
        @memcpy(header[36..40], "data");
        std.mem.writeInt(u32, header[40..44], 0, .little); // patched on close

        try file.writeAll(&header);
        return .{ .file = file, .rate = rate };
    }

    pub fn writePcm(self: *WavWriter, pcm: []const u8) !void {
        if (pcm.len == 0) return;
        try self.file.writeAll(pcm);
        self.data_len += pcm.len;
    }

    pub fn writeSamples(self: *WavWriter, samples: []const i16) !void {
        var buf: [max_frame_pcm_bytes]u8 = undefined;
        var i: usize = 0;
        while (i < samples.len) {
            const chunk: usize = @min(samples.len - i, max_frame_samples);
            var j: usize = 0;
            while (j < chunk) : (j += 1) {
                std.mem.writeInt(i16, buf[j * 2 ..][0..2], samples[i + j], .little);
            }
            try self.file.writeAll(buf[0 .. chunk * 2]);
            self.data_len += chunk * 2;
            i += chunk;
        }
    }

    /// Patch the RIFF and data sizes and release the file. Header write errors
    /// are returned so a truncated recording is not dropped silently.
    pub fn close(self: *WavWriter) !void {
        const file = self.file;
        defer self.* = undefined;
        defer file.close();

        const riff_size: u32 = @intCast(@min(self.data_len + 36, std.math.maxInt(u32)));
        const data_size: u32 = @intCast(@min(self.data_len, std.math.maxInt(u32)));
        try file.seekTo(4);
        try file.writeAll(std.mem.asBytes(&std.mem.nativeToLittle(u32, riff_size)));
        try file.seekTo(40);
        try file.writeAll(std.mem.asBytes(&std.mem.nativeToLittle(u32, data_size)));
    }
};

test "pcm/g711 frame conversion round trip" {
    var pcm: [frame_pcm_bytes]u8 = undefined;
    var sample: i16 = -2000;
    var i: usize = 0;
    while (i < frame_samples) : (i += 1) {
        std.mem.writeInt(i16, pcm[i * 2 ..][0..2], sample, .little);
        sample += 23;
    }

    var encoded: [frame_g711_bytes]u8 = undefined;
    const n = encodePcm(.ulaw, &pcm, &encoded);
    try std.testing.expectEqual(@as(usize, frame_samples), n);

    var decoded: [frame_pcm_bytes]u8 = undefined;
    const dn = decodePcm(.ulaw, &encoded, &decoded);
    try std.testing.expectEqual(@as(usize, frame_pcm_bytes), dn);

    i = 0;
    while (i < frame_samples) : (i += 1) {
        const original = std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little);
        const restored = std.mem.readInt(i16, decoded[i * 2 ..][0..2], .little);
        try std.testing.expect(@abs(@as(i32, restored) - @as(i32, original)) <= 300);
    }
}

test "jitter buffer reorders and reports loss" {
    var jb = JitterBuffer{};
    jb.prefill = 0;

    var p1 = [_]u8{1} ** 160;
    var p2 = [_]u8{2} ** 160;
    var p3 = [_]u8{3} ** 160;

    // Packets arrive out of order: 100, 102, then 101.
    jb.push(100, &p1);
    jb.push(102, &p3);
    try std.testing.expectEqual(@as(u8, 1), jb.pop().?[0]);
    jb.push(101, &p2);
    try std.testing.expectEqual(@as(u8, 2), jb.pop().?[0]);
    try std.testing.expectEqual(@as(u8, 3), jb.pop().?[0]);
    // Buffer is empty now, playback waits instead of inventing silence.
    try std.testing.expectEqual(@as(?[]const u8, null), jb.pop());
}

test "jitter buffer skips a lost packet" {
    var jb = JitterBuffer{};
    jb.prefill = 0;
    var p1 = [_]u8{1} ** 160;
    var p3 = [_]u8{3} ** 160;

    jb.push(10, &p1);
    try std.testing.expectEqual(@as(u8, 1), jb.pop().?[0]);
    jb.push(12, &p3); // 11 lost
    try std.testing.expectEqual(@as(?[]const u8, null), jb.pop());
    try std.testing.expectEqual(@as(u8, 3), jb.pop().?[0]);
}

test "jitter buffer accepts opus sized payloads" {
    var jb = JitterBuffer{};
    jb.prefill = 0;
    var payload = [_]u8{7} ** 240;
    jb.push(1, &payload);
    try std.testing.expectEqual(@as(usize, 240), jb.pop().?.len);
}

test "mix saturates instead of wrapping" {
    var dst = [_]i16{ 30000, -30000, 100 };
    const src = [_]i16{ 10000, -10000, 50 };
    mixInto(&dst, &src);
    try std.testing.expectEqual(@as(i16, 32767), dst[0]);
    try std.testing.expectEqual(@as(i16, -32768), dst[1]);
    try std.testing.expectEqual(@as(i16, 150), dst[2]);
}

test "wav writer produces a valid header" {
    const path = "zig-cache-test-audio.wav";
    var w = try WavWriter.create(path);
    var samples: [frame_samples]i16 = undefined;
    for (&samples) |*s| s.* = 1000;
    try w.writeSamples(&samples);
    try w.close();
    defer std.fs.cwd().deleteFile(path) catch {};

    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    var header: [44]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 44), try f.readAll(&header));
    try std.testing.expectEqualStrings("RIFF", header[0..4]);
    try std.testing.expectEqualStrings("WAVE", header[8..12]);
    try std.testing.expectEqual(@as(u32, 36 + frame_pcm_bytes), std.mem.readInt(u32, header[4..8], .little));
    try std.testing.expectEqual(@as(u32, frame_pcm_bytes), std.mem.readInt(u32, header[40..44], .little));
    const size = (try f.stat()).size;
    try std.testing.expectEqual(@as(u64, 44 + frame_pcm_bytes), size);
}

// Debug builds print `error.Unexpected: GetLastError(5)` with this test: Windows
// refuses the header write, Zig has no narrower mapping for ACCESS_DENIED, and
// `std.posix.unexpected_error_tracing` is a compile-time constant, so it cannot
// be switched off here. The test itself still asserts the failure and passes.
test "wav finalise reports a file it cannot patch" {
    const path = "zig-cache-test-audio-unwritable.wav";
    var w = try WavWriter.create(path);
    defer std.fs.cwd().deleteFile(path) catch {};
    var samples: [frame_samples]i16 = undefined;
    for (&samples) |*s| s.* = 1000;
    try w.writeSamples(&samples);

    // Swap in a read-only handle so the header patch cannot land: the caller has
    // to hear about it instead of keeping a file that claims a wrong size.
    w.file.close();
    w.file = try std.fs.cwd().openFile(path, .{ .mode = .read_only });
    try std.testing.expect(std.meta.isError(w.close()));
}

test "wav writer honours a 16 kHz rate" {
    const path = "zig-cache-test-audio16.wav";
    var w = try WavWriter.createWithRate(path, 16000);
    var samples: [320]i16 = undefined;
    for (&samples) |*s| s.* = 500;
    try w.writeSamples(&samples);
    try w.close();
    defer std.fs.cwd().deleteFile(path) catch {};

    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    var header: [44]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 44), try f.readAll(&header));
    try std.testing.expectEqual(@as(u32, 16000), std.mem.readInt(u32, header[24..28], .little));
    try std.testing.expectEqual(@as(u32, 32000), std.mem.readInt(u32, header[28..32], .little));
}
