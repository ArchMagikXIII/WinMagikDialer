//! Windows audio: capture and playback through WASAPI in shared mode.
//!
//! The rest of the program drives audio through child processes
//! (`parec`/`pacat`). Windows has no such tools, so this module gives a call
//! session the same two operations - read 20 ms of 16-bit mono PCM, write
//! 20 ms of it - straight from the sound card. The audio engine converts and
//! resamples to the device's mix format (AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM),
//! so the negotiated codec rate (8 or 16 kHz) is accepted as-is and no format
//! negotiation is needed.
//!
//! Everything Windows-specific sits behind `enabled`. Callers guard on it at
//! comptime, so none of the COM declarations below are analysed on Linux.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");

pub const enabled = builtin.os.tag == .windows;

pub const Capture = if (enabled) CaptureSource else NoCapture;
pub const Render = if (enabled) WinRender else NoRender;

const NoCapture = struct {
    pub fn open(_: u32, _: []const u8) !NoCapture {
        return error.Unsupported;
    }
    pub fn read(_: *NoCapture, _: []u8) !void {
        return error.Unsupported;
    }
    pub fn close(_: *NoCapture) void {}
};

const NoRender = struct {
    pub fn open(_: u32, _: []const u8) !NoRender {
        return error.Unsupported;
    }
    pub fn write(_: *NoRender, _: []const u8) !void {
        return error.Unsupported;
    }
    pub fn close(_: *NoRender) void {}
};

// --- COM plumbing -----------------------------------------------------------

const HRESULT = i32;

const GUID = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

/// The 18-byte prefix of WAVEFORMATEXTENSIBLE that WASAPI reads.
const WAVEFORMATEX = extern struct {
    format_tag: u16,
    channels: u16,
    samples_per_sec: u32,
    avg_bytes_per_sec: u32,
    block_align: u16,
    bits_per_sample: u16,
    extra_size: u16,
};

/// The friendly name arrives in a property variant. The union is 16 bytes - a
/// DECIMAL fills it - so the whole thing is 24 bytes on x64, and Windows writes
/// all of it.
const PROPVARIANT = extern struct {
    vt: u16,
    reserved1: u16,
    reserved2: u16,
    reserved3: u16,
    data: extern union {
        pointer: ?*anyopaque,
        value: u64,
        bytes: [16]u8,
    },
};

const PROPERTYKEY = extern struct {
    fmtid: GUID,
    pid: u32,
};

const wformat_pcm: u16 = 1;
const clsctx_all: u32 = 0x17;
const coinit_multithreaded: u32 = 0x0;
const share_shared: i32 = 0;
const data_flow_render: u32 = 0;
const data_flow_capture: u32 = 1;
/// AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY:
/// lets a shared-mode stream take our format and convert it to the mix format.
const stream_flags: u32 = 0x80000000 | 0x08000000;
/// REFERENCE_TIME is in 100 ns units.
const buffer_200ms: i64 = 2_000_000;
const buffer_flags_silent: u32 = 0x2;
/// How long a capture stream may deliver nothing before it is called stalled.
const empty_budget: u32 = 400; // 400 * 5 ms = 2 s
/// How long playback waits for room in the device buffer before dropping a frame.
const room_budget: u32 = 200; // 200 * 5 ms = 1 s

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, co_init: u32) callconv(.winapi) HRESULT;
extern "ole32" fn CoCreateInstance(
    clsid: *const GUID,
    outer: ?*anyopaque,
    cls_context: u32,
    iid: *const GUID,
    out: *?*anyopaque,
) callconv(.winapi) HRESULT;

/// Frees the string a property bag handed back (CoTaskMemFree inside).
extern "ole32" fn PropVariantClear(pvar: *PROPVARIANT) callconv(.winapi) HRESULT;

const IUnknownVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
};

const IMMDeviceEnumeratorVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    enum_audio_endpoints: *const fn (*anyopaque, u32, u32, ?*?*anyopaque) callconv(.winapi) HRESULT,
    get_default_audio_endpoint: *const fn (*anyopaque, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT,
    get_device: *const fn (*anyopaque, [*:0]const u16, *?*anyopaque) callconv(.winapi) HRESULT,
    register_endpoint_notification: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    unregister_endpoint_notification: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
};

const IMMDeviceVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    activate: *const fn (*anyopaque, *const GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    open_property_store: *const fn (*anyopaque, u32, ?*?*anyopaque) callconv(.winapi) HRESULT,
    get_id: *const fn (*anyopaque, ?*?[*:0]u16) callconv(.winapi) HRESULT,
    get_state: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
};

const IAudioClientVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    initialize: *const fn (*anyopaque, i32, u32, i64, i64, *const WAVEFORMATEX, ?*const GUID) callconv(.winapi) HRESULT,
    get_buffer_size: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    get_stream_latency: *const fn (*anyopaque, *i64) callconv(.winapi) HRESULT,
    get_current_padding: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    is_format_supported: *const fn (*anyopaque, i32, *const WAVEFORMATEX, ?*?*WAVEFORMATEX) callconv(.winapi) HRESULT,
    get_mix_format: *const fn (*anyopaque, *?*WAVEFORMATEX) callconv(.winapi) HRESULT,
    get_device_period: *const fn (*anyopaque, ?*i64, ?*i64) callconv(.winapi) HRESULT,
    start: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    stop: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    reset: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    set_event_handle: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    get_service: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
};

const IAudioCaptureClientVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    get_buffer: *const fn (*anyopaque, *?[*]u8, *u32, *u32, ?*u64, ?*u64) callconv(.winapi) HRESULT,
    release_buffer: *const fn (*anyopaque, u32) callconv(.winapi) HRESULT,
    get_next_packet_size: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
};

const IMMDeviceCollectionVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    get_count: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    item: *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT,
};

/// The endpoint's property bag, where its friendly name lives.
const IPropertyStoreVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    get_count: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT,
    get_at: *const fn (*anyopaque, u32, *PROPERTYKEY) callconv(.winapi) HRESULT,
    get_value: *const fn (*anyopaque, *const PROPERTYKEY, *PROPVARIANT) callconv(.winapi) HRESULT,
    set_value: *const fn (*anyopaque, *const PROPERTYKEY, *const PROPVARIANT) callconv(.winapi) HRESULT,
    commit: *const fn (*anyopaque) callconv(.winapi) HRESULT,
};

const IAudioRenderClientVtbl = extern struct {
    query_interface: *const fn (*anyopaque, *const GUID, ?*?*anyopaque) callconv(.winapi) HRESULT,
    add_ref: *const fn (*anyopaque) callconv(.winapi) u32,
    release: *const fn (*anyopaque) callconv(.winapi) u32,
    get_buffer: *const fn (*anyopaque, u32, *?[*]u8) callconv(.winapi) HRESULT,
    release_buffer: *const fn (*anyopaque, u32, u32) callconv(.winapi) HRESULT,
};

/// CLSID_MMDeviceEnumerator
const clsid_mmdevice_enumerator = parseGuid("BCDE0395-E52F-467C-8E3D-C4579291692E");
/// IID_IMMDeviceEnumerator
const iid_mmdevice_enumerator = parseGuid("A95664D2-9614-4F35-A746-DE8DB63617E6");
/// IID_IAudioClient
const iid_audio_client = parseGuid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
/// IID_IAudioCaptureClient
const iid_audio_capture_client = parseGuid("C8ADBD64-E71E-48A0-A4DE-185C395CD317");
/// IID_IAudioRenderClient
const iid_audio_render_client = parseGuid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
/// PKEY_Device_FriendlyName - the name Windows shows in its sound settings.
const pkey_device_friendly_name = PROPERTYKEY{
    .fmtid = parseGuid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
    .pid = 14,
};
const vt_lpwstr: u16 = 31;
const stgm_read: u32 = 0;
const device_state_active: u32 = 0x1;

fn hexDigit(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

/// Parse the canonical "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" form into the
/// little-endian-for-the-first-three-fields layout Windows expects.
fn parseGuid(text: []const u8) GUID {
    var digits: [32]u8 = [_]u8{0} ** 32;
    var n: usize = 0;
    for (text) |c| {
        if (c == '-') continue;
        if (n == digits.len) break;
        digits[n] = hexDigit(c);
        n += 1;
    }

    var g = GUID{ .data1 = 0, .data2 = 0, .data3 = 0, .data4 = [_]u8{0} ** 8 };
    for (digits[0..8]) |d| g.data1 = (g.data1 << 4) | d;
    for (digits[8..12]) |d| g.data2 = (g.data2 << 4) | d;
    for (digits[12..16]) |d| g.data3 = (g.data3 << 4) | d;
    for (digits[16..32], 0..) |d, i| {
        g.data4[i / 2] = (g.data4[i / 2] << 4) | d;
    }
    return g;
}

fn vtable(comptime T: type, this: *anyopaque) *const T {
    const table: *const *const T = @ptrCast(@alignCast(this));
    return table.*;
}

fn release(this: *anyopaque) void {
    _ = vtable(IUnknownVtbl, this).release(this);
}

/// Every COM thread needs its own apartment; multithreaded lets the streams be
/// created on the session thread and used on the capture/playback threads.
fn initCom() void {
    _ = CoInitializeEx(null, coinit_multithreaded);
}

fn check(hr: HRESULT) !void {
    if (hr >= 0) return;
    util.err("WASAPI call failed (hr=0x{x:0>8})", .{@as(u32, @bitCast(hr))});
    return error.AudioFailed;
}

fn pcmFormat(rate: u32) WAVEFORMATEX {
    return .{
        .format_tag = wformat_pcm,
        .channels = 1,
        .samples_per_sec = rate,
        .avg_bytes_per_sec = rate * 2,
        .block_align = 2,
        .bits_per_sample = 16,
        .extra_size = 0,
    };
}

fn createEnumerator() !*anyopaque {
    initCom();
    var enumerator: ?*anyopaque = null;
    try check(CoCreateInstance(
        &clsid_mmdevice_enumerator,
        null,
        clsctx_all,
        &iid_mmdevice_enumerator,
        &enumerator,
    ));
    return enumerator orelse error.AudioFailed;
}

fn defaultDevice(enumerator: *anyopaque, data_flow: u32) !*anyopaque {
    var device: ?*anyopaque = null;
    try check(vtable(IMMDeviceEnumeratorVtbl, enumerator)
        .get_default_audio_endpoint(enumerator, data_flow, 0, &device));
    return device orelse error.AudioFailed;
}

fn activateClient(device: *anyopaque) !*anyopaque {
    var client: ?*anyopaque = null;
    try check(vtable(IMMDeviceVtbl, device).activate(device, &iid_audio_client, clsctx_all, null, &client));
    return client orelse error.AudioFailed;
}

fn endpoints(enumerator: *anyopaque, data_flow: u32) !*anyopaque {
    var collection: ?*anyopaque = null;
    try check(vtable(IMMDeviceEnumeratorVtbl, enumerator)
        .enum_audio_endpoints(enumerator, data_flow, device_state_active, &collection));
    return collection orelse error.AudioFailed;
}

/// One endpoint's friendly name, as UTF-8.
fn deviceName(allocator: std.mem.Allocator, device: *anyopaque) ![]u8 {
    var store: ?*anyopaque = null;
    try check(vtable(IMMDeviceVtbl, device).open_property_store(device, stgm_read, &store));
    const props = store orelse return error.AudioFailed;
    defer release(props);

    var value = std.mem.zeroes(PROPVARIANT);
    defer _ = PropVariantClear(&value);
    try check(vtable(IPropertyStoreVtbl, props).get_value(props, &pkey_device_friendly_name, &value));
    if (value.vt != vt_lpwstr) return error.AudioFailed;
    const wide: [*:0]const u16 = @ptrCast(@alignCast(value.data.pointer orelse return error.AudioFailed));
    return std.unicode.utf16LeToUtf8Alloc(allocator, std.mem.span(wide));
}

/// The active endpoint whose friendly name matches `wanted`, or null. Names
/// are compared case-insensitively, the way Windows displays them.
fn findDevice(enumerator: *anyopaque, data_flow: u32, wanted: []const u8) ?*anyopaque {
    const collection = endpoints(enumerator, data_flow) catch return null;
    defer release(collection);

    var count: u32 = 0;
    check(vtable(IMMDeviceCollectionVtbl, collection).get_count(collection, &count)) catch return null;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var device: ?*anyopaque = null;
        check(vtable(IMMDeviceCollectionVtbl, collection).item(collection, i, &device)) catch continue;
        const d = device orelse continue;
        var buf: [512]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&buf);
        const name = deviceName(scratch.allocator(), d) catch {
            release(d);
            continue;
        };
        if (std.ascii.eqlIgnoreCase(name, wanted)) return d;
        release(d);
    }
    return null;
}

/// An empty name is the default endpoint. A configured one is matched against
/// what Windows lists, and a typo falls back to the default with a warning
/// rather than leaving a call without audio.
fn pickDevice(enumerator: *anyopaque, data_flow: u32, wanted: []const u8) !*anyopaque {
    if (wanted.len == 0) return defaultDevice(enumerator, data_flow);
    if (findDevice(enumerator, data_flow, wanted)) |device| return device;
    util.warn("no Windows {s} named '{s}' - using the default", .{
        if (data_flow == data_flow_capture) "microphone" else "speaker",
        wanted,
    });
    return defaultDevice(enumerator, data_flow);
}

/// The active endpoints of one direction, by friendly name.
pub const DeviceList = struct {
    arena: std.heap.ArenaAllocator,
    names: [][]const u8 = &.{},

    pub fn deinit(self: *DeviceList) void {
        self.arena.deinit();
    }
};

/// The friendly names Windows lists for `capture` or playback, in its order.
/// Empty when COM cannot be reached, which `doctor` treats as "nothing to
/// check against" rather than as a failure.
pub fn devices(allocator: std.mem.Allocator, capture: bool) DeviceList {
    var out = DeviceList{ .arena = std.heap.ArenaAllocator.init(allocator) };
    const enumerator = createEnumerator() catch return out;
    defer release(enumerator);
    const collection = endpoints(enumerator, if (capture) data_flow_capture else data_flow_render) catch return out;
    defer release(collection);

    const a = out.arena.allocator();
    var list = std.ArrayList([]const u8).init(a);
    var count: u32 = 0;
    check(vtable(IMMDeviceCollectionVtbl, collection).get_count(collection, &count)) catch return out;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var device: ?*anyopaque = null;
        check(vtable(IMMDeviceCollectionVtbl, collection).item(collection, i, &device)) catch continue;
        const d = device orelse continue;
        defer release(d);
        const name = deviceName(a, d) catch continue;
        if (name.len == 0) continue;
        list.append(name) catch return out;
    }
    out.names = list.toOwnedSlice() catch return out;
    return out;
}

// --- capture ----------------------------------------------------------------

/// Scratch space for one WASAPI packet: 8192 bytes is ~250 ms at 16 kHz mono.
const stash_size = 8192;

const WinCapture = struct {
    client: *anyopaque,
    capture: *anyopaque,
    block_align: usize = 2,
    com_ready: bool = false,
    empty_waits: u32 = 0,
    stash: [stash_size]u8 = undefined,
    stash_len: usize = 0,
    stash_off: usize = 0,

    /// Open the microphone named `wanted` - a friendly name, empty for the
    /// default - and stream `rate` Hz mono 16-bit PCM.
    pub fn open(rate: u32, wanted: []const u8) !WinCapture {
        const enumerator = try createEnumerator();
        defer release(enumerator);
        const device = try pickDevice(enumerator, data_flow_capture, wanted);
        defer release(device);
        const client = try activateClient(device);
        errdefer release(client);

        const fmt = pcmFormat(rate);
        const vt = vtable(IAudioClientVtbl, client);
        try check(vt.initialize(client, share_shared, stream_flags, buffer_200ms, 0, &fmt, null));

        var capture: ?*anyopaque = null;
        try check(vt.get_service(client, &iid_audio_capture_client, &capture));
        const iface = capture orelse return error.AudioFailed;
        errdefer release(iface);
        try check(vt.start(client));

        return .{ .client = client, .capture = iface };
    }

    /// Fill `buf` with the next samples, sleeping briefly while the device has
    /// nothing to give. Frames come in whole packets, so a packet that straddles
    /// the request is kept in the stash for the next call.
    pub fn read(self: *WinCapture, buf: []u8) !void {
        if (!self.com_ready) {
            initCom();
            self.com_ready = true;
        }

        var off: usize = 0;
        while (off < buf.len) {
            if (self.stash_off >= self.stash_len) {
                self.stash_off = 0;
                self.stash_len = 0;
                try self.fill();
            }
            const n = @min(self.stash_len - self.stash_off, buf.len - off);
            @memcpy(buf[off..][0..n], self.stash[self.stash_off..][0..n]);
            self.stash_off += n;
            off += n;
        }
    }

    fn fill(self: *WinCapture) !void {
        const vt = vtable(IAudioCaptureClientVtbl, self.capture);

        while (self.stash_len == 0) {
            var frames: u32 = 0;
            try check(vt.get_next_packet_size(self.capture, &frames));
            if (frames == 0) {
                if (self.empty_waits >= empty_budget) {
                    util.err("microphone stopped delivering audio", .{});
                    return error.DeviceStalled;
                }
                self.empty_waits += 1;
                std.Thread.sleep(5 * std.time.ns_per_ms);
                continue;
            }

            var data: ?[*]u8 = null;
            var got: u32 = 0;
            var flags: u32 = 0;
            try check(vt.get_buffer(self.capture, &data, &got, &flags, null, null));
            const bytes = @as(usize, got) * self.block_align;
            const n = @min(bytes, self.stash.len);
            if (flags & buffer_flags_silent != 0 or data == null) {
                @memset(self.stash[0..n], 0);
            } else {
                @memcpy(self.stash[0..n], data.?[0..n]);
            }
            self.stash_len = n;
            try check(vt.release_buffer(self.capture, got));
            self.empty_waits = 0;
        }
    }

    pub fn close(self: *WinCapture) void {
        const vt = vtable(IAudioClientVtbl, self.client);
        _ = vt.stop(self.client);
        release(self.capture);
        release(self.client);
        self.* = undefined;
    }
};

// --- a WAV file as the microphone --------------------------------------------

/// Names a WAV file to read in place of the microphone. A Windows runner has no
/// audio endpoint, so this is how the suite records a real left channel and
/// checks turn splitting (`ai.split_turns`) and the `turns: N` count in `calls`:
/// the file is 16-bit mono PCM at the call's own rate, handed over at the call's
/// pace, with silence after its end.
pub const capture_wav_var = "VOIPDIALER_CAPTURE_WAV";

const FileCapture = struct {
    file: std.fs.File,
    data_offset: u64,
    data_len: u64,
    rate: u32,
    pos: u64 = 0,
    /// When the file was opened, so each frame can be taken from the point in
    /// the file the call has reached.
    started_ms: u64,
    /// When the next frame is due, in monotonic milliseconds.
    next_ms: u64,

    fn open(path: []const u8, rate: u32) !FileCapture {
        const file = try std.fs.cwd().openFile(path, .{});
        errdefer file.close();
        const size = (try file.stat()).size;
        var head: [4096]u8 = undefined;
        const got = try file.read(&head);
        const info = try parsePcmWav(head[0..got], size, rate);
        try file.seekTo(info.data_offset);
        return .{
            .file = file,
            .data_offset = info.data_offset,
            .data_len = info.data_len,
            .rate = rate,
            .started_ms = util.monoMs(),
            .next_ms = util.monoMs(),
        };
    }

    /// Fill `buf` with the audio the call should hear now, taken from the place
    /// in the file the call's own clock has reached. That keeps the timeline
    /// right however fast or slow the consumer runs - a busy one repeats a few
    /// milliseconds, a slow one skips - where a fixed count of reads would play
    /// the file at whatever speed the loop happened to run at. Waiting for the
    /// next frame keeps the loop from spinning; Windows rounds the sleep up to
    /// its timer tick, which at worst repeats a frame.
    fn read(self: *FileCapture, buf: []u8) !void {
        self.next_ms += frameMs(buf.len, self.rate);
        const now = util.monoMs();
        if (now < self.next_ms) {
            std.Thread.sleep((self.next_ms - now) * std.time.ns_per_ms);
        } else {
            // Fell behind: restart the schedule instead of bursting the frames
            // that are late.
            self.next_ms = now;
        }

        const bytes_per_ms: u64 = @as(u64, self.rate) * 2 / 1000;
        const due = @min((util.monoMs() - self.started_ms) * bytes_per_ms, self.data_len);
        if (due != self.pos) {
            self.pos = due;
            try self.file.seekTo(self.data_offset + due);
        }

        var off: usize = 0;
        while (off < buf.len) {
            if (self.pos >= self.data_len) {
                @memset(buf[off..], 0);
                return;
            }
            const want: usize = @intCast(@min(self.data_len - self.pos, @as(u64, buf.len - off)));
            const n = try self.file.read(buf[off..][0..want]);
            if (n == 0) {
                // A short or truncated file: silence rather than a stall.
                @memset(buf[off..], 0);
                return;
            }
            off += n;
            self.pos += n;
        }
    }

    fn close(self: *FileCapture) void {
        self.file.close();
        self.* = undefined;
    }
};

/// How long 16-bit mono samples take, in milliseconds, rounded up: one 20 ms
/// frame at 8 kHz is 320 bytes.
fn frameMs(bytes: usize, rate: u32) u64 {
    const samples: u64 = bytes / 2;
    const hz: u64 = rate;
    return @max(1, (samples * 1000 + hz - 1) / hz);
}

const PcmWav = struct {
    data_offset: u64,
    data_len: u64,
};

/// The `fmt ` and `data` chunks of a canonical PCM WAV: 16-bit mono at `rate`,
/// which is what the capture loop sends. The announced data length is trusted
/// only as far as the file goes - a streamed WAV claims 0 or 0xffffffff - and
/// is rounded down to whole samples.
fn parsePcmWav(bytes: []const u8, file_size: u64, rate: u32) !PcmWav {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE"))
        return error.NotAWavFile;

    var fmt_ok = false;
    var at: usize = 12;
    while (at + 8 <= bytes.len) {
        const id = bytes[at..][0..4];
        const size: usize = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        const body = at + 8;
        if (std.mem.eql(u8, id, "fmt ")) {
            if (size < 16 or body + 16 > bytes.len) return error.NotAWavFile;
            const tag = std.mem.readInt(u16, bytes[body..][0..2], .little);
            const channels = std.mem.readInt(u16, bytes[body + 2 ..][0..2], .little);
            const samples_per_sec = std.mem.readInt(u32, bytes[body + 4 ..][0..4], .little);
            const bits = std.mem.readInt(u16, bytes[body + 14 ..][0..2], .little);
            if (tag != 1 or channels != 1 or bits != 16) return error.UnsupportedFormat;
            if (samples_per_sec != rate) return error.SampleRateMismatch;
            fmt_ok = true;
        } else if (std.mem.eql(u8, id, "data")) {
            if (!fmt_ok) return error.NotAWavFile;
            const rest = if (file_size > body) file_size - body else 0;
            const announced: u64 = size;
            const len = if (announced == 0 or size == std.math.maxInt(u32))
                rest
            else
                @min(announced, rest);
            return .{ .data_offset = body, .data_len = len - (len & 1) };
        }
        at = body + size + (size & 1);
    }
    return error.NotAWavFile;
}

/// The capture side of a call: the microphone, or a WAV file standing in for it
/// when `VOIPDIALER_CAPTURE_WAV` names one.
const CaptureSource = union(enum) {
    device: WinCapture,
    file: FileCapture,

    pub fn open(rate: u32, wanted: []const u8) !CaptureSource {
        if (util.envVar(std.heap.page_allocator, capture_wav_var)) |path| {
            defer if (builtin.os.tag == .windows) std.heap.page_allocator.free(path);
            const file = FileCapture.open(path, rate) catch |e| {
                util.err("capture WAV {s}: {s}", .{ path, @errorName(e) });
                return e;
            };
            util.info("microphone: reading {s} instead of a device", .{path});
            return .{ .file = file };
        }
        return .{ .device = try WinCapture.open(rate, wanted) };
    }

    pub fn read(self: *CaptureSource, buf: []u8) !void {
        switch (self.*) {
            .device => try self.device.read(buf),
            .file => try self.file.read(buf),
        }
    }

    pub fn close(self: *CaptureSource) void {
        switch (self.*) {
            .device => self.device.close(),
            .file => self.file.close(),
        }
    }
};

test "a capture WAV must be 16-bit mono PCM at the call's rate" {
    var wav = std.ArrayList(u8).init(std.testing.allocator);
    defer wav.deinit();
    try wav.appendSlice("RIFF");
    try wav.writer().writeInt(u32, 36, .little);
    try wav.appendSlice("WAVEfmt ");
    try wav.writer().writeInt(u32, 16, .little);
    try wav.writer().writeInt(u16, 1, .little); // PCM
    try wav.writer().writeInt(u16, 1, .little); // mono
    try wav.writer().writeInt(u32, 8000, .little);
    try wav.writer().writeInt(u32, 16000, .little);
    try wav.writer().writeInt(u16, 2, .little);
    try wav.writer().writeInt(u16, 16, .little);
    try wav.appendSlice("data");
    try wav.writer().writeInt(u32, 4, .little);
    try wav.appendSlice("\x01\x00\x02\x00");

    const info = try parsePcmWav(wav.items, wav.items.len, 8000);
    try std.testing.expectEqual(@as(u64, wav.items.len - 4), info.data_offset);
    try std.testing.expectEqual(@as(u64, 4), info.data_len);

    // A streamed WAV claims 0xffffffff and is cut at the end of the file.
    std.mem.writeInt(u32, wav.items[wav.items.len - 8 ..][0..4], std.math.maxInt(u32), .little);
    const streamed = try parsePcmWav(wav.items, wav.items.len, 8000);
    try std.testing.expectEqual(@as(u64, 4), streamed.data_len);

    try std.testing.expectError(error.SampleRateMismatch, parsePcmWav(wav.items, wav.items.len, 16000));
    try std.testing.expectError(error.NotAWavFile, parsePcmWav("not a wav file at all", 20, 8000));
}

// --- playback ---------------------------------------------------------------

const WinRender = struct {
    client: *anyopaque,
    render: *anyopaque,
    block_align: usize = 2,
    buffer_frames: u32 = 0,
    com_ready: bool = false,

    /// Open the default speaker and accept `rate` Hz mono 16-bit PCM.
    pub fn open(rate: u32, wanted: []const u8) !WinRender {
        const enumerator = try createEnumerator();
        defer release(enumerator);
        const device = try pickDevice(enumerator, data_flow_render, wanted);
        defer release(device);
        const client = try activateClient(device);
        errdefer release(client);

        const fmt = pcmFormat(rate);
        const vt = vtable(IAudioClientVtbl, client);
        try check(vt.initialize(client, share_shared, stream_flags, buffer_200ms, 0, &fmt, null));

        var buffer_frames: u32 = 0;
        try check(vt.get_buffer_size(client, &buffer_frames));

        var render: ?*anyopaque = null;
        try check(vt.get_service(client, &iid_audio_render_client, &render));
        const iface = render orelse return error.AudioFailed;
        errdefer release(iface);

        try check(vt.start(client));

        return .{ .client = client, .render = iface, .buffer_frames = buffer_frames };
    }

    /// Queue one 20 ms frame. When the device buffer stays full for a second the
    /// frame is dropped instead of stalling the call: a lost frame is better
    /// than a stalled playback thread.
    pub fn write(self: *WinRender, pcm: []const u8) !void {
        if (!self.com_ready) {
            initCom();
            self.com_ready = true;
        }

        const frames: u32 = @intCast(pcm.len / self.block_align);
        if (frames == 0) return;

        const client_vt = vtable(IAudioClientVtbl, self.client);
        const render_vt = vtable(IAudioRenderClientVtbl, self.render);

        var waited: u32 = 0;
        while (true) {
            var padding: u32 = 0;
            try check(client_vt.get_current_padding(self.client, &padding));
            const room = self.buffer_frames -| padding;

            if (room >= frames) {
                var data: ?[*]u8 = null;
                try check(render_vt.get_buffer(self.render, frames, &data));
                const bytes = @as(usize, frames) * self.block_align;
                if (data) |p| @memcpy(p[0..bytes], pcm[0..bytes]);
                try check(render_vt.release_buffer(self.render, frames, 0));
                return;
            }

            if (waited >= room_budget) return;
            waited += 1;
            std.Thread.sleep(5 * std.time.ns_per_ms);
        }
    }

    pub fn close(self: *WinRender) void {
        const vt = vtable(IAudioClientVtbl, self.client);
        _ = vt.stop(self.client);
        release(self.render);
        release(self.client);
        self.* = undefined;
    }
};
