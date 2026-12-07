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

/// Minimal WAV writer (16-bit PCM, mono or stereo).
pub const WavWriter = struct {
    file: std.fs.File,
    rate: u32,
    channels: u16 = 1,
    data_len: u64 = 0,

    pub fn create(path: []const u8) !WavWriter {
        return createWithRate(path, sample_rate);
    }

    pub fn createWithRate(path: []const u8, rate: u32) !WavWriter {
        return createWithChannels(path, rate, 1);
    }

    pub fn createWithChannels(path: []const u8, rate: u32, channels: u16) !WavWriter {
        const file = try std.fs.cwd().createFile(path, .{});
        errdefer file.close();

        const frame_bytes: u32 = 2 * @as(u32, channels);

        var header: [44]u8 = [_]u8{0} ** 44;
        @memcpy(header[0..4], "RIFF");
        std.mem.writeInt(u32, header[4..8], 0, .little); // patched on close
        @memcpy(header[8..12], "WAVE");
        @memcpy(header[12..16], "fmt ");
        std.mem.writeInt(u32, header[16..20], 16, .little);
        std.mem.writeInt(u16, header[20..22], 1, .little); // PCM
        std.mem.writeInt(u16, header[22..24], channels, .little);
        std.mem.writeInt(u32, header[24..28], rate, .little);
        std.mem.writeInt(u32, header[28..32], rate * frame_bytes, .little);
        std.mem.writeInt(u16, header[32..34], @intCast(frame_bytes), .little);
        std.mem.writeInt(u16, header[34..36], 16, .little);
        @memcpy(header[36..40], "data");
        std.mem.writeInt(u32, header[40..44], 0, .little); // patched on close

        try file.writeAll(&header);
        return .{ .file = file, .rate = rate, .channels = channels };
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

pub const WavError = error{ NotAWavFile, UnsupportedFormat };

/// What `readWavInfo` found in a WAV header.
pub const WavInfo = struct {
    channels: u16,
    rate: u32,
    data_offset: u64,
    data_len: u64,

    pub fn isStereo(self: WavInfo) bool {
        return self.channels == 2;
    }
};

/// Read the header of a 16-bit PCM WAV file. Chunks before `data` are skipped,
/// so a file another tool wrote (with a `LIST` chunk, say) still works.
pub fn readWavInfo(path: []const u8) !WavInfo {
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();
    return readWavInfoFile(file);
}

pub fn readWavInfoFile(file: std.fs.File) !WavInfo {
    const size = (try file.stat()).size;
    var head: [12]u8 = undefined;
    try file.seekTo(0);
    if (try file.readAll(&head) != head.len) return WavError.NotAWavFile;
    if (!std.mem.eql(u8, head[0..4], "RIFF") or !std.mem.eql(u8, head[8..12], "WAVE")) {
        return WavError.NotAWavFile;
    }

    var channels: u16 = 0;
    var rate: u32 = 0;
    var pos: u64 = 12;
    while (pos + 8 <= size) {
        var chunk: [8]u8 = undefined;
        try file.seekTo(pos);
        if (try file.readAll(&chunk) != chunk.len) return WavError.NotAWavFile;
        const len: u64 = std.mem.readInt(u32, chunk[4..8], .little);
        const body = pos + 8;

        if (std.mem.eql(u8, chunk[0..4], "fmt ")) {
            if (len < 16) return WavError.UnsupportedFormat;
            var fmt: [16]u8 = undefined;
            if (try file.readAll(&fmt) != fmt.len) return WavError.UnsupportedFormat;
            const tag = std.mem.readInt(u16, fmt[0..2], .little);
            channels = std.mem.readInt(u16, fmt[2..4], .little);
            rate = std.mem.readInt(u32, fmt[4..8], .little);
            const bits = std.mem.readInt(u16, fmt[14..16], .little);
            if (tag != 1 or bits != 16 or channels == 0) return WavError.UnsupportedFormat;
        } else if (std.mem.eql(u8, chunk[0..4], "data")) {
            if (channels == 0) return WavError.UnsupportedFormat;
            const avail = if (body < size) size - body else 0;
            return .{
                .channels = channels,
                .rate = rate,
                .data_offset = body,
                .data_len = @min(len, avail),
            };
        }
        pos = body + len + (len & 1); // chunks are padded to an even length
    }
    return WavError.NotAWavFile;
}

/// What one side of a recording did, in the units a transcript cares about:
/// how long it held speech, and when it started.
pub const SpeechStats = struct {
    /// Milliseconds spent above `speech_rms_floor`.
    voiced_ms: u32 = 0,
    /// Offset of the first of those milliseconds, from the start of the file.
    first_ms: ?u32 = null,
};

/// Peak sample of each side of a stereo recording. A side that never rises
/// above the floor held no speech, so there is nothing to transcribe there.
pub const ChannelPeaks = struct {
    left: i32,
    right: i32,
    left_speech: SpeechStats = .{},
    right_speech: SpeechStats = .{},
    /// The two sides hold the same audio, sample for sample up to a gain: the
    /// capture device is recording what is played (a loopback or monitor
    /// source), or the speaker is open and the microphone hears the far end.
    /// Labels made from such a file would name the wrong side, so the caller
    /// can say so rather than pretend.
    mirror: bool = false,
};

/// Copy the left and right channel of a stereo WAV into two mono WAVs, so each
/// side can be transcribed on its own. Returns null when the file is not
/// stereo 16-bit PCM (or not a WAV at all); the caller then uses it as it is.
/// The copies are made in chunks, so a long call is never held in memory.
pub fn splitStereo(
    allocator: std.mem.Allocator,
    src_path: []const u8,
    left_path: []const u8,
    right_path: []const u8,
) !?ChannelPeaks {
    const src = try std.fs.cwd().openFile(src_path, .{});
    defer src.close();

    const info = readWavInfoFile(src) catch |e| switch (e) {
        WavError.NotAWavFile, WavError.UnsupportedFormat => return null,
        else => return e,
    };
    if (!info.isStereo()) return null;

    const scratch = try allocator.alloc(u8, chunk_bytes);
    defer allocator.free(scratch);
    const left_pcm = try allocator.alloc(u8, chunk_bytes / 2);
    defer allocator.free(left_pcm);
    const right_pcm = try allocator.alloc(u8, chunk_bytes / 2);
    defer allocator.free(right_pcm);

    var left_w = try WavWriter.createWithRate(left_path, info.rate);
    var right_w = WavWriter.createWithRate(right_path, info.rate) catch |e| {
        left_w.close() catch {};
        return e;
    };
    const peaks = copyChannels(src, info, scratch, left_pcm, right_pcm, &left_w, &right_w) catch |e| {
        left_w.close() catch {};
        right_w.close() catch {};
        return e;
    };
    try left_w.close();
    try right_w.close();
    return peaks;
}

const chunk_bytes = 64 * 1024;

/// Highest absolute sample seen so far.
fn peakOf(peak: i32, sample: i16) i32 {
    const magnitude: i32 = if (sample < 0) -@as(i32, sample) else sample;
    return @max(peak, magnitude);
}

/// Above this Pearson coefficient the two channels are the same waveform. A
/// scaled copy still scores 1.0, which is right: it is the same voice twice.
const mirror_threshold: f64 = 0.99;

/// One 20 ms block counts as speech when its RMS is above this, in 16-bit
/// units: quieter than an idle telephone line, well under a voice.
const speech_rms_floor: f64 = 200;

/// Whether one block of samples held speech. `sum_sq` is the sum of the squared
/// samples in it, `frames` how many there were.
fn blockIsVoiced(sum_sq: f64, frames: usize) bool {
    if (frames == 0) return false;
    return @sqrt(sum_sq / @as(f64, @floatFromInt(frames))) > speech_rms_floor;
}

fn recordBlock(stats: *SpeechStats, sum_sq: f64, frames: usize, at_ms: u32, block_ms: u32) void {
    if (!blockIsVoiced(sum_sq, frames)) return;
    stats.voiced_ms +|= block_ms;
    if (stats.first_ms == null) stats.first_ms = at_ms;
}

/// One decimated frame in every `correlation_stride` goes into the sums, so a
/// long call is judged from a few hundred thousand samples instead of all of
/// them. Eight milliseconds at 8 kHz is plenty to tell two voices apart.
const correlation_stride = 64;

/// Running sums for the correlation of the two channels. Cheap enough to keep
/// while copying, and it answers one question: did both sides record the same
/// thing?
const Correlation = struct {
    n: f64 = 0,
    sx: f64 = 0,
    sy: f64 = 0,
    sxx: f64 = 0,
    syy: f64 = 0,
    sxy: f64 = 0,

    fn add(self: *Correlation, x: i16, y: i16) void {
        const fx: f64 = @floatFromInt(x);
        const fy: f64 = @floatFromInt(y);
        self.n += 1;
        self.sx += fx;
        self.sy += fy;
        self.sxx += fx * fx;
        self.syy += fy * fy;
        self.sxy += fx * fy;
    }

    /// 1.0 when one channel is a copy of the other. A side with no signal has
    /// no correlation to report, so silence answers 0.
    fn coefficient(self: Correlation) f64 {
        const vx = self.n * self.sxx - self.sx * self.sx;
        const vy = self.n * self.syy - self.sy * self.sy;
        if (vx <= 0 or vy <= 0) return 0;
        const r = (self.n * self.sxy - self.sx * self.sy) / @sqrt(vx * vy);
        return @max(-1, @min(1, r));
    }
};

fn copyChannels(
    src: std.fs.File,
    info: WavInfo,
    scratch: []u8,
    left_pcm: []u8,
    right_pcm: []u8,
    left_w: *WavWriter,
    right_w: *WavWriter,
) !ChannelPeaks {
    try src.seekTo(info.data_offset);

    var peaks = ChannelPeaks{ .left = 0, .right = 0 };
    var correlation = Correlation{};
    var frames_seen: usize = 0;

    // Voices are measured in 20 ms blocks, so a click or a single loud sample
    // does not count as a second of speech.
    const block_frames = @max(1, info.rate / 50);
    const block_ms: u32 = @intCast(@max(1, block_frames * 1000 / info.rate));
    var run_frames: usize = 0;
    var sum_left: f64 = 0;
    var sum_right: f64 = 0;
    var block_index: u64 = 0;

    var remaining = info.data_len;
    while (remaining >= 4) {
        const want: usize = @intCast(@min(remaining, @as(u64, scratch.len)));
        // Whole stereo frames only: 4 bytes each. `readAll` stops at EOF.
        const usable = want - (want % 4);
        const n = try src.readAll(scratch[0..usable]);
        if (n == 0) break;
        remaining -= n;

        const frames = n / 4;
        var i: usize = 0;
        while (i < frames) : (i += 1) {
            const left = std.mem.readInt(i16, scratch[i * 4 ..][0..2], .little);
            const right = std.mem.readInt(i16, scratch[i * 4 + 2 ..][0..2], .little);
            std.mem.writeInt(i16, left_pcm[i * 2 ..][0..2], left, .little);
            std.mem.writeInt(i16, right_pcm[i * 2 ..][0..2], right, .little);
            peaks.left = peakOf(peaks.left, left);
            peaks.right = peakOf(peaks.right, right);
            if (frames_seen % correlation_stride == 0) correlation.add(left, right);
            frames_seen += 1;

            const left_f: f64 = @floatFromInt(left);
            const right_f: f64 = @floatFromInt(right);
            sum_left += left_f * left_f;
            sum_right += right_f * right_f;
            run_frames += 1;
            if (run_frames == block_frames) {
                const at_ms: u32 = @intCast(@min(block_index * block_ms, std.math.maxInt(u32)));
                recordBlock(&peaks.left_speech, sum_left, run_frames, at_ms, block_ms);
                recordBlock(&peaks.right_speech, sum_right, run_frames, at_ms, block_ms);
                block_index += 1;
                run_frames = 0;
                sum_left = 0;
                sum_right = 0;
            }
        }
        try left_w.writePcm(left_pcm[0 .. frames * 2]);
        try right_w.writePcm(right_pcm[0 .. frames * 2]);
    }
    peaks.mirror = correlation.coefficient() >= mirror_threshold;
    return peaks;
}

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

test "a stereo recording splits back into its two sides" {
    const path = "zig-cache-test-audio-stereo.wav";
    var w = try WavWriter.createWithChannels(path, 16000, 2);
    var frames: [8]u8 = undefined;
    std.mem.writeInt(i16, frames[0..2], 1000, .little);
    std.mem.writeInt(i16, frames[2..4], -5, .little);
    std.mem.writeInt(i16, frames[4..6], 2000, .little);
    std.mem.writeInt(i16, frames[6..8], 0, .little);
    try w.writePcm(&frames);
    try w.close();
    defer std.fs.cwd().deleteFile(path) catch {};

    const info = try readWavInfo(path);
    try std.testing.expect(info.isStereo());
    try std.testing.expectEqual(@as(u32, 16000), info.rate);
    try std.testing.expectEqual(@as(u64, 8), info.data_len);

    const left_path = "zig-cache-test-audio-left.wav";
    const right_path = "zig-cache-test-audio-right.wav";
    defer std.fs.cwd().deleteFile(left_path) catch {};
    defer std.fs.cwd().deleteFile(right_path) catch {};

    const peaks = (try splitStereo(std.testing.allocator, path, left_path, right_path)).?;
    try std.testing.expectEqual(@as(i32, 2000), peaks.left);
    try std.testing.expectEqual(@as(i32, 5), peaks.right);

    const left = try readWavInfo(left_path);
    try std.testing.expectEqual(@as(u16, 1), left.channels);
    try std.testing.expectEqual(@as(u64, 4), left.data_len);

    const f = try std.fs.cwd().openFile(left_path, .{});
    defer f.close();
    try f.seekTo(left.data_offset);
    var sample_bytes: [4]u8 = undefined;
    if (try f.readAll(&sample_bytes) != sample_bytes.len) return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i16, 1000), std.mem.readInt(i16, sample_bytes[0..2], .little));
    try std.testing.expectEqual(@as(i16, 2000), std.mem.readInt(i16, sample_bytes[2..4], .little));
}

test "a mono recording is not split" {
    const path = "zig-cache-test-audio-mono.wav";
    var w = try WavWriter.createWithRate(path, 8000);
    try w.writeSamples(&[_]i16{ 10, 20, 30 });
    try w.close();
    defer std.fs.cwd().deleteFile(path) catch {};

    const left_path = "zig-cache-test-audio-mono-left.wav";
    const right_path = "zig-cache-test-audio-mono-right.wav";
    defer std.fs.cwd().deleteFile(left_path) catch {};
    defer std.fs.cwd().deleteFile(right_path) catch {};

    try std.testing.expect((try splitStereo(std.testing.allocator, path, left_path, right_path)) == null);
}

/// One sample of a sine, for the stereo tests: a steady tone is enough to tell
/// "the same audio" from "two different sounds".
fn toneSample(index: usize, hz: f64, rate: f64) i16 {
    const angle = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(index)) / rate;
    return @intFromFloat(8000.0 * @sin(angle));
}

fn writeStereoPair(path: []const u8, left_hz: f64, right_hz: f64, frames: usize) !void {
    var w = try WavWriter.createWithChannels(path, 8000, 2);
    var frame: [4]u8 = undefined;
    var i: usize = 0;
    while (i < frames) : (i += 1) {
        std.mem.writeInt(i16, frame[0..2], toneSample(i, left_hz, 8000), .little);
        std.mem.writeInt(i16, frame[2..4], toneSample(i, right_hz, 8000), .little);
        try w.writePcm(&frame);
    }
    try w.close();
}

test "two sides carrying the same audio are flagged as a mirror" {
    const path = "zig-cache-test-audio-mirror.wav";
    try writeStereoPair(path, 440, 440, 4000);
    defer std.fs.cwd().deleteFile(path) catch {};
    const left_path = "zig-cache-test-audio-mirror-left.wav";
    const right_path = "zig-cache-test-audio-mirror-right.wav";
    defer std.fs.cwd().deleteFile(left_path) catch {};
    defer std.fs.cwd().deleteFile(right_path) catch {};

    const peaks = (try splitStereo(std.testing.allocator, path, left_path, right_path)).?;
    try std.testing.expect(peaks.mirror);
}

test "two voices are not a mirror, and silence is not either" {
    const path = "zig-cache-test-audio-voices.wav";
    try writeStereoPair(path, 440, 660, 4000);
    defer std.fs.cwd().deleteFile(path) catch {};
    const left_path = "zig-cache-test-audio-voices-left.wav";
    const right_path = "zig-cache-test-audio-voices-right.wav";
    defer std.fs.cwd().deleteFile(left_path) catch {};
    defer std.fs.cwd().deleteFile(right_path) catch {};

    const peaks = (try splitStereo(std.testing.allocator, path, left_path, right_path)).?;
    try std.testing.expect(!peaks.mirror);

    const silent_path = "zig-cache-test-audio-silent.wav";
    try writeStereoPair(silent_path, 0, 0, 400);
    defer std.fs.cwd().deleteFile(silent_path) catch {};
    const quiet = (try splitStereo(std.testing.allocator, silent_path, left_path, right_path)).?;
    try std.testing.expect(!quiet.mirror);
}

test "speech time and the first word are measured per side" {
    const path = "zig-cache-test-audio-voiced.wav";
    var w = try WavWriter.createWithChannels(path, 8000, 2);
    var frame: [4]u8 = undefined;
    var i: usize = 0;
    while (i < 8000) : (i += 1) {
        // The peer talks from the start, the local side half a second later.
        const left: i16 = if (i < 4000) 0 else 3000;
        std.mem.writeInt(i16, frame[0..2], left, .little);
        std.mem.writeInt(i16, frame[2..4], 4000, .little);
        try w.writePcm(&frame);
    }
    try w.close();
    defer std.fs.cwd().deleteFile(path) catch {};

    const left_path = "zig-cache-test-audio-voiced-left.wav";
    const right_path = "zig-cache-test-audio-voiced-right.wav";
    defer std.fs.cwd().deleteFile(left_path) catch {};
    defer std.fs.cwd().deleteFile(right_path) catch {};

    const peaks = (try splitStereo(std.testing.allocator, path, left_path, right_path)).?;
    try std.testing.expectEqual(@as(u32, 0), peaks.right_speech.first_ms.?);
    try std.testing.expectEqual(@as(u32, 500), peaks.left_speech.first_ms.?);
    // A block is 20 ms, so each measurement lands within one block of the truth.
    try std.testing.expectApproxEqAbs(@as(f64, 500), @as(f64, @floatFromInt(peaks.left_speech.voiced_ms)), 20);
    try std.testing.expectApproxEqAbs(@as(f64, 1000), @as(f64, @floatFromInt(peaks.right_speech.voiced_ms)), 20);

    // Silence is not speech, so a side that never speaks keeps no first word.
    const silent_path = "zig-cache-test-audio-voiced-silent.wav";
    try writeStereoPair(silent_path, 0, 0, 800);
    defer std.fs.cwd().deleteFile(silent_path) catch {};
    const quiet = (try splitStereo(std.testing.allocator, silent_path, left_path, right_path)).?;
    try std.testing.expectEqual(@as(?u32, null), quiet.left_speech.first_ms);
    try std.testing.expectEqual(@as(u32, 0), quiet.left_speech.voiced_ms);
}
