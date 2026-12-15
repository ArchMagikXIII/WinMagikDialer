//! SIP endpoint: registration, calls, messaging and media sessions.
//!
//! One socket thread owns signalling: it answers in-dialog requests, queues
//! responses for the calling thread and pushes user-facing events (incoming
//! calls, texts, hang-ups) onto an event queue. Calls run their audio and
//! video on separate RTP sockets with their own threads.

const std = @import("std");
const builtin = @import("builtin");
const net = std.net;
const posix = std.posix;

const sip = @import("sip.zig");
const sdp = @import("sdp.zig");
const rtp = @import("rtp.zig");
const rtcp = @import("rtcp.zig");
const codec = @import("codec.zig");
const srtp = @import("srtp.zig");
const transport = @import("transport.zig");
const audio = @import("audio.zig");
const video = @import("video.zig");
const config = @import("config.zig");
const store_mod = @import("store.zig");
const ai = @import("ai.zig");
const util = @import("util.zig");
const win_audio = @import("win_audio.zig");

pub const State = enum { idle, dialing, ringing_out, ringing_in, active };

const user_agent = "voipdialer/0.1";
const allow_methods = "INVITE, ACK, CANCEL, BYE, OPTIONS, MESSAGE, INFO";
/// RFC 4028 session timer offered with every INVITE. A server that does not
/// know the header simply ignores it; a server that answers with its own
/// `Session-Expires` overrides this value.
const session_expires_s: u32 = 1800;
/// The smallest interval we accept for a refresh (RFC 4028 `Min-SE`).
const min_se_s: u32 = 90;

pub const IncomingMessage = struct {
    from_uri: []u8,
    from_user: []u8,
    body: []u8,

    pub fn deinit(self: *IncomingMessage, allocator: std.mem.Allocator) void {
        allocator.free(self.from_uri);
        allocator.free(self.from_user);
        allocator.free(self.body);
    }
};

pub const IncomingCall = struct {
    raw_invite: []u8,
    from_uri: []u8,
    from_user: []u8,
    display: []u8,
    remote_ip: []u8,
    remote_port: u16,
    audio_kind: codec.Kind,

    pub fn deinit(self: *IncomingCall, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_invite);
        allocator.free(self.from_uri);
        allocator.free(self.from_user);
        allocator.free(self.display);
        allocator.free(self.remote_ip);
    }
};

pub const Event = union(enum) {
    incoming_call: IncomingCall,
    incoming_message: IncomingMessage,
    remote_bye: void,
    /// The parked call (the one on hold behind the active call) was ended by
    /// the far end. The active call is unaffected.
    remote_bye_parked: void,
    remote_cancel: void,
    dtmf: u8,
    socket_error: []u8,
};

pub const Dialog = struct {
    call_id: []u8,
    local_tag: []u8,
    remote_tag: []u8,
    remote_uri: []u8,
    target_uri: []u8,
    local_cseq: u32 = 1,
    outbound: bool,
    peer: []u8,
    started_ms: i64,

    pub fn deinit(self: *Dialog, allocator: std.mem.Allocator) void {
        allocator.free(self.call_id);
        allocator.free(self.local_tag);
        allocator.free(self.remote_tag);
        allocator.free(self.remote_uri);
        allocator.free(self.target_uri);
        allocator.free(self.peer);
    }
};

/// A second call, answered once and now on hold behind the active one. Two
/// parties is the whole point of call waiting, so there is at most one of
/// these and the two slots together are the whole capacity.
const ParkedCall = struct {
    dialog: Dialog,
    session: *Session,
    peer: []u8,
    record_id: []u8,
    started_ms: i64,

    fn deinit(self: *ParkedCall, allocator: std.mem.Allocator) void {
        self.dialog.deinit(allocator);
        self.session.stop();
        self.session.destroy();
        allocator.free(self.peer);
        allocator.free(self.record_id);
    }
};

/// A MESSAGE waiting for its final response. The control channel queues one
/// and `pump()` advances it, so a slow server never blocks the caller.
const OutgoingMessage = struct {
    target: []u8,
    peer: []u8,
    body: []u8,
    cseq: u32 = 0,
    auth: ?[]u8 = null,
    challenge: ?[]u8 = null,
    proxy_challenge: bool = false,
    raw: []u8,
    attempts: u8 = 0,
    auth_tries: u8 = 0,
    started_ms: u64 = 0,
    resend_ms: u64 = 0,

    fn deinit(self: *OutgoingMessage, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
        allocator.free(self.peer);
        allocator.free(self.body);
        allocator.free(self.raw);
        if (self.auth) |a| allocator.free(a);
        if (self.challenge) |c| allocator.free(c);
    }
};

/// How a queued message ended, drained by the control channel.
pub const OutboxReport = union(enum) {
    sent: struct {
        peer: []u8,
        body: []u8,
        /// False when the server answered `202 Accepted` - it took the text but
        /// did not say it reached anyone (RFC 3261 21.3).
        delivered: bool,
    },
    failed: struct { peer: []u8, body: []u8, message: []u8 },

    pub fn deinit(self: *OutboxReport, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .sent => |s| {
                allocator.free(s.peer);
                allocator.free(s.body);
            },
            .failed => |f| {
                allocator.free(f.peer);
                allocator.free(f.body);
                allocator.free(f.message);
            },
        }
    }
};

// --- Media session ----------------------------------------------------------

pub const Session = struct {
    allocator: std.mem.Allocator,
    ep: *Endpoint,
    kind: codec.Kind,
    payload_type: u8,
    codec_obj: ?codec.Codec = null,
    frame_samples: usize,
    frame_pcm_bytes: usize,
    audio_sock: posix.socket_t,
    audio_port: u16,
    remote_audio: ?net.Address = null,
    video_sock: ?posix.socket_t = null,
    video_port: ?u16 = null,
    remote_video: ?net.Address = null,
    dtmf_pt: u8 = 101,
    video_pt: ?u8 = null,

    /// Our SDES key (offered to the peer) and the two SRTP directions:
    /// inbound traffic is decrypted with our key, outbound encrypted with
    /// the peer's.
    srtp_local: ?srtp.KeyMaterial = null,
    srtp_tx: ?srtp.Context = null,
    srtp_rx: ?srtp.Context = null,
    /// SRTCP, keyed the same way but with its own session keys and index,
    /// so the reports exist on an encrypted call too.
    srtcp_tx: ?srtp.Control = null,
    srtcp_rx: ?srtp.Control = null,

    ssrc: u32,
    seq: u16,
    ts: u32,
    vssrc: u32,
    vseq: u16,

    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    stopped: bool = false,
    muted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by an in-dialog re-INVITE: sends a=sendonly and plays nothing.
    held: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    jitter: audio.JitterBuffer = .{},

    /// RTCP sits on the RTP port + 1 and carries the loss, jitter and round
    /// trip figures in `s status`. `rtcp_rx` is shared between the media
    /// threads and the status reader, hence the mutex; `rtcp_tx` is only
    /// touched by the report thread, which also owns the socket.
    rtcp_sock: ?posix.socket_t = null,
    rtcp_port: ?u16 = null,
    rtcp_thread: ?std.Thread = null,
    rtcp_rx: rtcp.Receiver = .{},
    rtcp_tx: rtcp.Sender = .{ .ssrc = 0 },
    rtcp_mutex: std.Thread.Mutex = .{},

    capture_child: ?std.process.Child = null,
    playback_child: ?std.process.Child = null,
    /// Windows has no parec/pacat to spawn, so the same two streams are opened
    /// through WASAPI instead. Only one of the pairs is ever set.
    capture_wasapi: ?win_audio.Capture = null,
    playback_wasapi: ?win_audio.Render = null,
    encoder: ?video.Encoder = null,
    decoder: ?video.Decoder = null,
    depacketizer: ?video.Depacketizer = null,

    capture_thread: ?std.Thread = null,
    playback_thread: ?std.Thread = null,
    recv_thread: ?std.Thread = null,
    video_rx_thread: ?std.Thread = null,
    video_tx_thread: ?std.Thread = null,

    recorder: ?audio.WavWriter = null,
    playback_dead: bool = false,
    rec_path: []u8,
    rec_mutex: std.Thread.Mutex = .{},
    last_local: [audio.max_frame_samples]i16 = [_]i16{0} ** audio.max_frame_samples,
    has_local: bool = false,
    rtp_in_count: u64 = 0,
    rtp_out_count: u64 = 0,
    /// One audio packet waiting for the receive loop to send it (Windows).
    tx_mutex: std.Thread.Mutex = .{},
    tx_frame: [rtp.header_len + audio.max_payload]u8 = undefined,
    tx_len: usize = 0,
    tx_remote: ?net.Address = null,
    tx_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// One video packet waiting for the receive loop to send it (Windows).
    video_tx_mutex: std.Thread.Mutex = .{},
    video_tx_frame: [rtp.header_len + 1400]u8 = undefined,
    video_tx_len: usize = 0,
    video_tx_remote: ?net.Address = null,
    video_tx_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    video_in_count: u64 = 0,

    pub fn create(
        allocator: std.mem.Allocator,
        ep: *Endpoint,
        kind: codec.Kind,
        with_video: bool,
        recording_dir: []const u8,
    ) !*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);

        var audio_sock: posix.socket_t = undefined;
        var audio_port: u16 = 0;
        try bindRtpSocket(&audio_sock, &audio_port);
        errdefer posix.close(audio_sock);

        // RTCP goes on the audio port + 1, so it is bound before the video
        // socket: an ephemeral video port can land on that number, and then
        // reports would be disabled for the whole call.
        var rtcp_sock: ?posix.socket_t = null;
        var rtcp_port: ?u16 = null;
        if (audio_port < std.math.maxInt(u16)) {
            if (bindRtcpSocket(audio_port + rtcp.port_offset)) |sock| {
                rtcp_sock = sock;
                rtcp_port = audio_port + rtcp.port_offset;
            } else |e| {
                util.warn("RTCP disabled, cannot bind port {d}: {s}", .{ audio_port + rtcp.port_offset, @errorName(e) });
            }
        }
        errdefer if (rtcp_sock) |s| posix.close(s);

        var video_sock: ?posix.socket_t = null;
        var video_port: ?u16 = null;
        if (with_video) {
            var vs: posix.socket_t = undefined;
            var vp: u16 = 0;
            if (bindRtpSocket(&vs, &vp)) {
                video_sock = vs;
                video_port = vp;
            } else |e| {
                util.warn("video disabled, could not bind RTP socket: {s}", .{@errorName(e)});
            }
        }

        const ssrc = util.randomU32();
        self.* = .{
            .allocator = allocator,
            .ep = ep,
            .kind = kind,
            .payload_type = kind.payloadType(),
            .frame_samples = kind.samplesPerFrame(),
            .frame_pcm_bytes = kind.samplesPerFrame() * 2,
            .audio_sock = audio_sock,
            .audio_port = audio_port,
            .video_sock = video_sock,
            .video_port = video_port,
            .rtcp_sock = rtcp_sock,
            .rtcp_port = rtcp_port,
            .rtcp_tx = .{ .ssrc = ssrc },
            .ssrc = ssrc,
            .seq = @truncate(util.randomU32()),
            .ts = util.randomU32(),
            .vssrc = util.randomU32(),
            .vseq = @truncate(util.randomU32()),
            .rec_path = try allocator.dupe(u8, ""),
        };
        errdefer allocator.free(self.rec_path);

        if (video_sock != null) self.depacketizer = video.Depacketizer.init(allocator);

        // The recorder is opened in start(), once the negotiated codec (and
        // therefore the WAV sample rate) is known.
        _ = recording_dir;
        return self;
    }

    fn openRecorder(self: *Session, base_dir: []const u8) !void {
        const stamp = try util.isoTime(self.allocator, util.nowMs());
        defer self.allocator.free(stamp);

        const safe = try self.allocator.alloc(u8, stamp.len);
        defer self.allocator.free(safe);
        for (stamp, 0..) |c, i| {
            safe[i] = if (c == ' ' or c == ':') '-' else c;
        }

        const dir = try std.fmt.allocPrint(self.allocator, "{s}/recordings", .{base_dir});
        defer self.allocator.free(dir);
        try util.ensureDir(dir);

        const rand = try util.randomHex(self.allocator, 3);
        defer self.allocator.free(rand);

        const path = try std.fmt.allocPrint(self.allocator, "{s}/{s}-{s}.wav", .{ dir, safe, rand });
        errdefer self.allocator.free(path);

        // Stereo: the local side on the left, the peer on the right. Keeping
        // them apart is what lets a transcript say who spoke.
        self.recorder = try audio.WavWriter.createWithChannels(path, self.kind.sampleRate(), 2);
        self.allocator.free(self.rec_path);
        self.rec_path = path;
    }

    pub fn sdpOffer(self: *Session, allocator: std.mem.Allocator) ![]u8 {
        return self.sdpOfferDirection(allocator, .sendrecv);
    }

    /// An offer with an explicit media direction, used by hold and resume.
    pub fn sdpOfferDirection(self: *Session, allocator: std.mem.Allocator, direction: sdp.Direction) ![]u8 {
        var inline_key: ?[srtp.inline_base64_len]u8 = null;
        if (self.ep.cfg.audio.srtp) {
            if (self.srtp_local == null) self.srtp_local = srtp.KeyMaterial.generate();
            inline_key = self.srtp_local.?.toInline();
        }

        return sdp.buildOffer(allocator, .{
            .session_id = @intCast(util.nowMs()),
            .local_ip = self.ep.local_ip,
            .audio_port = self.audio_port,
            .audio_codecs = &[_]codec.Kind{ self.kind, .pcmu, .pcma },
            .telephone_event_pt = self.dtmf_pt,
            .video_port = self.video_port,
            .video_pt = self.video_pt orelse 96,
            .direction = direction,
            .srtp_key = if (inline_key) |*b| b else null,
        });
    }

    pub fn sdpAnswer(self: *Session, allocator: std.mem.Allocator, offer: sdp.Session) !?sdp.Answer {
        var inline_key: ?[srtp.inline_base64_len]u8 = null;
        if (self.ep.cfg.audio.srtp) {
            if (offer.audio) |a| {
                if (a.proto == .savp and a.crypto != null and a.crypto.?.supported()) {
                    if (self.srtp_local == null) self.srtp_local = srtp.KeyMaterial.generate();
                    inline_key = self.srtp_local.?.toInline();
                }
            }
        }

        const answer = try sdp.buildAnswer(allocator, offer, .{
            .local_ip = self.ep.local_ip,
            .audio_port = self.audio_port,
            .telephone_event_pt = self.dtmf_pt,
            .audio_codecs = &[_]codec.Kind{ self.kind, .pcmu, .pcma },
            .video_port = self.video_port,
            .srtp_key = if (inline_key) |*b| b else null,
        });
        if (answer) |a| {
            self.kind = a.audio_kind;
            self.payload_type = a.audio_payload_type;
            self.frame_samples = self.kind.samplesPerFrame();
            self.frame_pcm_bytes = self.frame_samples * 2;
            if (a.telephone_event_pt) |pt| self.dtmf_pt = pt;
            self.video_pt = a.video_pt;
            if (a.srtp) {
                if (a.remote_crypto_inline) |key| self.enableSrtp(key);
            }
        }
        return answer;
    }

    /// Turn on SRTP once both sides have exchanged SDES keys: our key decrypts
    /// what we receive, the peer's encrypts what we send.
    pub fn enableSrtp(self: *Session, remote_inline: []const u8) void {
        const local = self.srtp_local orelse return;
        const remote = srtp.KeyMaterial.fromInline(remote_inline) orelse {
            util.warn("peer SRTP key is not usable; media stays unencrypted", .{});
            return;
        };
        self.srtp_rx = srtp.Context.init(local);
        self.srtp_tx = srtp.Context.init(remote);
        self.srtcp_rx = srtp.Control.init(local);
        self.srtcp_tx = srtp.Control.init(remote);
        util.info("SRTP enabled (AES_CM_128_HMAC_SHA1_80)", .{});
    }

    /// Move the media target without restarting the call: a re-INVITE can
    /// change the peer's address or port, but the sockets, codec and threads
    /// stay as they are.
    pub fn retarget(self: *Session, remote_ip: []const u8, remote_audio_port: u16, remote_video_port: ?u16) void {
        self.remote_audio = resolveAddress(self.allocator, remote_ip, remote_audio_port) catch self.remote_audio;
        if (self.video_sock != null) {
            if (remote_video_port) |vp| {
                self.remote_video = resolveAddress(self.allocator, remote_ip, vp) catch self.remote_video;
            }
        }
    }

    /// Begin streaming. `remote_ip` is the peer's media address from SDP.
    pub fn start(self: *Session, remote_ip: []const u8, remote_audio_port: u16, remote_video_port: ?u16) !void {
        self.remote_audio = resolveAddress(self.allocator, remote_ip, remote_audio_port) catch {
            util.err("invalid remote media address '{s}'", .{remote_ip});
            return error.InvalidAddress;
        };
        if (remote_video_port) |vp| {
            if (self.video_sock != null) {
                self.remote_video = resolveAddress(self.allocator, remote_ip, vp) catch null;
            }
        }

        self.running.store(true, .release);

        if (self.codec_obj == null) {
            self.codec_obj = codec.Codec.init(self.kind, self.payload_type) catch |e| {
                util.err("codec {s} is not available: {s}", .{ self.kind.label(), @errorName(e) });
                return error.CodecUnavailable;
            };
        }
        // The codec is settled by now (an answer may have changed it), and
        // the reports express jitter in its clock.
        self.rtcp_rx.clock = self.kind.rtpClock();
        if (self.ep.cfg.audio.record) {
            self.openRecorder(self.ep.store.dir) catch |e| {
                util.warn("call recording disabled: {s}", .{@errorName(e)});
            };
        }

        if (comptime win_audio.enabled) {
            // WASAPI picks a device by its Windows friendly name, which is what
            // the config carries there; an empty name is the system default.
            if (self.ep.cfg.audio.playback) {
                self.playback_wasapi = win_audio.Render.open(self.kind.sampleRate(), self.ep.cfg.audio.playback_device) catch |e| blk: {
                    util.warn("no audio output ({s}); audio will still be recorded", .{@errorName(e)});
                    break :blk null;
                };
            }
            if (self.ep.cfg.audio.capture) {
                self.capture_wasapi = win_audio.Capture.open(self.kind.sampleRate(), self.ep.cfg.audio.capture_device) catch |e| blk: {
                    util.warn("no microphone ({s}); sending silence", .{@errorName(e)});
                    break :blk null;
                };
            }
        } else {
            if (self.ep.cfg.audio.playback) {
                self.playback_child = spawnPacat(self.allocator, self.ep.cfg.audio.playback_device, self.kind.sampleRate()) catch |e| blk: {
                    util.warn("no audio output ({s}); audio will still be recorded", .{@errorName(e)});
                    break :blk null;
                };
            }
            if (self.ep.cfg.audio.capture) {
                self.capture_child = spawnParec(self.allocator, self.ep.cfg.audio.capture_device, self.kind.sampleRate()) catch |e| blk: {
                    util.warn("no microphone ({s}); sending silence", .{@errorName(e)});
                    break :blk null;
                };
            }
        }

        self.recv_thread = try std.Thread.spawn(.{}, Session.recvLoop, .{self});
        self.playback_thread = try std.Thread.spawn(.{}, Session.playbackLoop, .{self});
        if (self.capture_child != null or self.capture_wasapi != null) {
            self.capture_thread = try std.Thread.spawn(.{}, Session.captureLoop, .{self});
        }

        if (self.rtcp_sock != null) {
            self.rtcp_thread = std.Thread.spawn(.{}, Session.rtcpLoop, .{self}) catch |e| blk: {
                util.warn("RTCP disabled: {s}", .{@errorName(e)});
                break :blk @as(?std.Thread, null);
            };
        }

        if (self.ep.cfg.video.enabled and self.video_sock != null and self.remote_video != null) {
            self.startVideo();
        }
    }

    fn startVideo(self: *Session) void {
        if (self.ep.cfg.video.display) {
            self.decoder = video.Decoder.spawn(self.allocator, "call") catch null;
        }
        self.encoder = video.Encoder.spawn(self.allocator, .{
            .source = self.ep.cfg.video.source,
            .device = self.ep.cfg.video.device,
            .width = self.ep.cfg.video.width,
            .height = self.ep.cfg.video.height,
            .fps = self.ep.cfg.video.fps,
        }) catch |e| blk: {
            if (e == error.FileNotFound) {
                util.warn("video send disabled: ffmpeg was not found - install it, or copy it beside the dialer; the call goes on without video", .{});
            } else {
                util.warn("video send disabled: {s}", .{@errorName(e)});
            }
            break :blk null;
        };
        if (self.encoder) |*enc| {
            enc.running.store(true, .release);
            self.video_tx_thread = std.Thread.spawn(.{}, Session.videoTxLoop, .{ self, enc }) catch null;
        }
        // Windows sends the encoder's packets from this loop too, so it has to
        // run even when the call is not displaying video (see sendVideoPacket).
        if (self.decoder != null or comptime win_audio.enabled) {
            self.video_rx_thread = std.Thread.spawn(.{}, Session.videoRxLoop, .{self}) catch null;
        }
    }

    pub fn isMuted(self: *Session) bool {
        return self.muted.load(.acquire);
    }

    pub fn toggleMute(self: *Session) bool {
        const now = !self.muted.load(.acquire);
        self.muted.store(now, .release);
        return now;
    }

    pub fn recordingPath(self: *Session) []const u8 {
        return self.rec_path;
    }

    pub fn isRecording(self: *Session) bool {
        self.rec_mutex.lock();
        defer self.rec_mutex.unlock();
        return self.recorder != null;
    }

    /// Start recording mid-call. False when the file cannot be created.
    pub fn startRecording(self: *Session, base_dir: []const u8) bool {
        self.rec_mutex.lock();
        defer self.rec_mutex.unlock();
        if (self.recorder != null) return true;
        self.openRecorder(base_dir) catch |e| {
            util.warn("cannot start recording: {s}", .{@errorName(e)});
            return false;
        };
        return true;
    }

    /// Close the recording; the file keeps everything written so far.
    pub fn stopRecording(self: *Session) void {
        self.rec_mutex.lock();
        defer self.rec_mutex.unlock();
        if (self.recorder) |*r| {
            r.close() catch |e| util.warn("cannot finalise recording: {s}", .{@errorName(e)});
            self.recorder = null;
        }
    }

    pub fn isHeld(self: *Session) bool {
        return self.held.load(.acquire);
    }

    pub fn setHeld(self: *Session, value: bool) void {
        self.held.store(value, .release);
    }

    fn captureLoop(self: *Session) void {
        var pcm: [audio.max_frame_pcm_bytes]u8 = undefined;
        var samples: [audio.max_frame_samples]i16 = undefined;
        var payload: [audio.max_payload]u8 = undefined;

        if (comptime win_audio.enabled) {
            const capture = &(self.capture_wasapi orelse return);
            while (self.running.load(.acquire)) {
                capture.read(pcm[0..self.frame_pcm_bytes]) catch break;
                self.capturedFrame(pcm[0..self.frame_pcm_bytes], &samples, &payload);
            }
            return;
        }

        const stdout = (self.capture_child orelse return).stdout orelse return;
        while (self.running.load(.acquire)) {
            readExact(stdout, pcm[0..self.frame_pcm_bytes]) catch break;
            self.capturedFrame(pcm[0..self.frame_pcm_bytes], &samples, &payload);
        }
    }

    /// One captured 20 ms frame: record it for the call log, then encode and
    /// send it unless the call is muted or held.
    fn capturedFrame(
        self: *Session,
        pcm: []const u8,
        samples: *[audio.max_frame_samples]i16,
        payload: *[audio.max_payload]u8,
    ) void {
        var i: usize = 0;
        while (i < self.frame_samples) : (i += 1) {
            samples[i] = std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little);
        }
        // The slider scales what the far end hears (and the recording with it),
        // so a quiet microphone can be lifted without touching the mixer.
        applyGain(samples[0..self.frame_samples], self.ep.mic_gain.load(.acquire));
        self.recordLocal(samples[0..self.frame_samples]);

        if (!self.muted.load(.acquire) and !self.held.load(.acquire)) {
            const enc = self.codec_obj.?.encode(samples[0..self.frame_samples], payload) catch return;
            self.sendAudio(enc);
        }
    }

    fn playbackLoop(self: *Session) void {
        var pcm: [audio.max_frame_pcm_bytes]u8 = undefined;
        var samples: [audio.max_frame_samples]i16 = undefined;
        const silence = [_]u8{0} ** audio.max_frame_pcm_bytes;
        var next = util.monoMs();

        while (self.running.load(.acquire)) {
            next += 20;

            if (self.jitter.pop()) |payload| {
                self.rtp_in_count += 1;
                if (self.held.load(.acquire)) {
                    // On hold: keep the buffer moving, play nothing.
                    self.writeOutput(silence[0..self.frame_pcm_bytes]);
                    self.recordRemote(silence[0..self.frame_pcm_bytes]);
                } else if (self.codec_obj.?.decode(payload, &samples)) |decoded| {
                    for (decoded, 0..) |sample, i| {
                        std.mem.writeInt(i16, pcm[i * 2 ..][0..2], sample, .little);
                    }
                    // The speaker slider scales only what is played: the
                    // recording keeps the peer's own level.
                    var out: [audio.max_frame_pcm_bytes]u8 = undefined;
                    @memcpy(out[0 .. decoded.len * 2], pcm[0 .. decoded.len * 2]);
                    applyGainPcm(out[0 .. decoded.len * 2], self.ep.speaker_gain.load(.acquire));
                    self.writeOutput(out[0 .. decoded.len * 2]);
                    self.recordRemote(pcm[0 .. decoded.len * 2]);
                } else |_| {
                    self.writeOutput(silence[0..self.frame_pcm_bytes]);
                    self.recordRemote(silence[0..self.frame_pcm_bytes]);
                }
            } else {
                self.writeOutput(silence[0..self.frame_pcm_bytes]);
                self.recordRemote(silence[0..self.frame_pcm_bytes]);
            }

            const now = util.monoMs();
            if (next > now) {
                std.Thread.sleep((next - now) * std.time.ns_per_ms);
            } else if (now - next > 500) {
                next = now; // recover from a long stall
            }
        }
    }

    fn writeOutput(self: *Session, pcm: []const u8) void {
        if (self.playback_dead) return;
        if (comptime win_audio.enabled) {
            if (self.playback_wasapi) |*render| {
                render.write(pcm) catch {
                    self.playback_dead = true;
                };
            }
            return;
        }
        const stdin = (self.playback_child orelse return).stdin orelse return;
        stdin.writeAll(pcm) catch {
            self.playback_dead = true;
        };
    }

    fn recvLoop(self: *Session) void {
        var buf: [2048]u8 = undefined;
        while (self.running.load(.acquire)) {
            // Windows sends the queued audio frame from here too: this thread
            // owns the socket, and a second sender made every `sendto` wait on
            // this loop's `select` (20 to 45 ms a frame - see `sendAudio`). The
            // short wait keeps a frame moving when the peer is quiet; Windows
            // rounds it up to its timer tick, so it is a few tens of a second.
            const wait_ms: u32 = if (comptime win_audio.enabled) 5 else 200;
            if (!util.waitSocketReadable(self.audio_sock, wait_ms)) {
                if (comptime win_audio.enabled) self.flushAudio();
                continue;
            }
            var src: net.Address = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
            var src_len: posix.socklen_t = src.getOsSockLen();
            const n = posix.recvfrom(self.audio_sock, &buf, 0, &src.any, &src_len) catch |e| switch (e) {
                error.WouldBlock => continue,
                else => break,
            };
            if (comptime win_audio.enabled) self.flushAudio();
            var len = n;
            if (self.srtp_rx) |*ctx| {
                len = ctx.unprotect(buf[0..n], n) catch continue;
            }
            if (len < rtp.header_len) continue;

            const packet = rtp.parse(buf[0..len]) orelse continue;
            const pt = packet.header.payload_type;

            if (@as(u8, pt) == self.dtmf_pt) {
                if (packet.payload.len >= 1) {
                    self.ep.pushEvent(.{ .dtmf = packet.payload[0] });
                }
                continue;
            }

            // Symmetric RTP: follow the source address if the peer sends from
            // a different port than SDP advertised.
            if (self.remote_audio) |remote| {
                if (!remote.eql(src)) self.remote_audio = src;
            }
            {
                self.rtcp_mutex.lock();
                defer self.rtcp_mutex.unlock();
                self.rtcp_rx.observe(
                    packet.header.ssrc,
                    packet.header.sequence,
                    packet.header.timestamp,
                    util.monoMs(),
                );
            }
            self.jitter.push(packet.header.sequence, packet.payload);
        }
    }

    fn videoTxLoop(self: *Session, enc: *video.Encoder) void {
        enc.run(self.allocator, .{ .ctx = self, .send = Session.sendVideoPacket }) catch |e| {
            util.warn("video send stopped: {s}", .{@errorName(e)});
        };
    }

    fn sendVideoPacket(ctx: *anyopaque, payload: []const u8, marker: bool, timestamp: u32) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const remote = self.remote_video orelse return;
        const pt: u7 = @intCast(self.video_pt orelse 96);

        var buf: [rtp.header_len + 1400]u8 = undefined;
        if (payload.len + rtp.header_len > buf.len) return;
        const h = rtp.Header{
            .marker = marker,
            .payload_type = pt,
            .sequence = self.vseq,
            .timestamp = timestamp,
            .ssrc = self.vssrc,
        };
        const n = rtp.write(&buf, h, payload) orelse return;
        if (comptime win_audio.enabled) {
            // The video receive loop owns this socket on Windows, and a send
            // from here waits on its `select`: the encoder thread hands the
            // packet over instead, as call audio does. One slot is enough - a
            // newer frame replaces an older one rather than queueing behind it.
            self.video_tx_mutex.lock();
            defer self.video_tx_mutex.unlock();
            @memcpy(self.video_tx_frame[0..n], buf[0..n]);
            self.video_tx_len = n;
            self.video_tx_remote = remote;
            self.video_tx_pending.store(true, .release);
        } else {
            const sock = self.video_sock orelse return;
            _ = posix.sendto(sock, buf[0..n], 0, &remote.any, remote.getOsSockLen()) catch return;
        }
        self.vseq +%= 1;
    }

    /// Send the frame the encoder thread left, if there is one. Only the video
    /// receive loop calls this: it owns the socket, so the two never contend.
    fn flushVideo(self: *Session) void {
        if (!self.video_tx_pending.swap(false, .acquire)) return;
        self.video_tx_mutex.lock();
        defer self.video_tx_mutex.unlock();
        const sock = self.video_sock orelse return;
        const remote = self.video_tx_remote orelse return;
        if (self.video_tx_len == 0) return;
        _ = posix.sendto(sock, self.video_tx_frame[0..self.video_tx_len], 0, &remote.any, remote.getOsSockLen()) catch return;
    }

    fn videoRxLoop(self: *Session) void {
        const sock = self.video_sock orelse return;
        var buf: [4096]u8 = undefined;
        const decoder: ?*video.Decoder = if (self.decoder) |*d| d else null;
        const depack: ?*video.Depacketizer = if (self.depacketizer) |*d| d else null;

        while (self.running.load(.acquire)) {
            // Windows sends the encoder's frame from here, so the wait is short
            // enough to keep 30 fps moving while the peer is quiet.
            const wait_ms: u32 = if (comptime win_audio.enabled) 5 else 200;
            if (!util.waitSocketReadable(sock, wait_ms)) {
                if (comptime win_audio.enabled) self.flushVideo();
                continue;
            }
            if (comptime win_audio.enabled) self.flushVideo();
            var src: net.Address = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
            var src_len: posix.socklen_t = src.getOsSockLen();
            const n = posix.recvfrom(sock, &buf, 0, &src.any, &src_len) catch |e| switch (e) {
                error.WouldBlock => continue,
                else => break,
            };
            const d = decoder orelse continue;
            const p = depack orelse continue;
            const packet = rtp.parse(buf[0..n]) orelse continue;
            if (self.video_pt) |pt| {
                if (packet.header.payload_type != pt) continue;
            }
            if (p.push(packet.payload) catch null) |nal| {
                d.write(nal);
                self.video_in_count += 1;
            }
        }
    }

    fn sendAudio(self: *Session, payload: []const u8) void {
        const remote = self.remote_audio orelse return;
        var buf: [rtp.header_len + audio.max_payload]u8 = undefined;
        const h = rtp.Header{
            .payload_type = @intCast(self.payload_type),
            .sequence = self.seq,
            .timestamp = self.ts,
            .ssrc = self.ssrc,
        };
        var n = rtp.write(&buf, h, payload) orelse return;
        if (self.srtp_tx) |*ctx| n = ctx.protect(&buf, n) catch return;
        if (comptime win_audio.enabled) {
            // The receive loop owns this socket on Windows, and sending from
            // here waits on its `select`: 20 to 45 ms per 20 ms frame, measured
            // on a call, which put the audio out at half speed. The packet is
            // handed to that loop instead. One slot is enough - a newer frame
            // replaces an older one rather than queueing behind it.
            self.tx_mutex.lock();
            defer self.tx_mutex.unlock();
            @memcpy(self.tx_frame[0..n], buf[0..n]);
            self.tx_len = n;
            self.tx_remote = remote;
            self.tx_pending.store(true, .release);
        } else {
            _ = posix.sendto(self.audio_sock, buf[0..n], 0, &remote.any, remote.getOsSockLen()) catch return;
        }
        self.rtcp_tx.note(payload.len, h.timestamp);
        self.seq +%= 1;
        self.ts +%= self.kind.rtpClock() / 50;
        self.rtp_out_count += 1;
    }

    /// Send the frame the capture thread left, if there is one. Only the receive
    /// loop calls this: it owns the socket, so the two never contend for it.
    fn flushAudio(self: *Session) void {
        if (!self.tx_pending.swap(false, .acquire)) return;
        self.tx_mutex.lock();
        defer self.tx_mutex.unlock();
        const remote = self.tx_remote orelse return;
        if (self.tx_len == 0) return;
        _ = posix.sendto(self.audio_sock, self.tx_frame[0..self.tx_len], 0, &remote.any, remote.getOsSockLen()) catch return;
    }

    /// RTCP: collect the peer's reports and send one every few seconds.
    fn rtcpLoop(self: *Session) void {
        const sock = self.rtcp_sock orelse return;
        var buf: [rtcp.max_packet]u8 = undefined;
        var next = util.monoMs() + rtcp.first_report_ms;

        while (self.running.load(.acquire)) {
            if (!util.waitSocketReadable(sock, 200)) {
                const now = util.monoMs();
                if (now >= next) {
                    self.sendReport(sock);
                    next = now + rtcp.interval_ms;
                }
                continue;
            }
            var src: net.Address = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
            var src_len: posix.socklen_t = src.getOsSockLen();
            const n = posix.recvfrom(sock, &buf, 0, &src.any, &src_len) catch |e| switch (e) {
                error.WouldBlock => 0,
                else => break,
            };
            if (n > 0) {
                var len = n;
                if (self.srtcp_rx) |*ctx| len = ctx.unprotect(buf[0..n], n) catch 0;
                if (len > 0) self.handleReport(buf[0..len]);
            }

            const now = util.monoMs();
            if (now >= next) {
                self.sendReport(sock);
                next = now + rtcp.interval_ms;
            }
        }
    }

    fn handleReport(self: *Session, pkt: []const u8) void {
        const arrival = util.monoMs();
        const sr = rtcp.parseSenderReport(pkt);
        const block = rtcp.findBlock(pkt, self.ssrc);

        self.rtcp_mutex.lock();
        defer self.rtcp_mutex.unlock();

        if (sr) |info| self.rtcp_rx.noteSenderReport(info, arrival);
        if (block) |b| {
            // Only a block that echoes our last SR says anything about the
            // round trip: a stale one would measure the wrong interval.
            if (self.rtcp_tx.last_sr_mid != 0 and b.lsr == self.rtcp_tx.last_sr_mid) {
                self.rtcp_rx.rtt_us = rtcp.roundTrip(b.lsr, b.dlsr, util.nowMs());
            }
        }
    }

    fn sendReport(self: *Session, sock: posix.socket_t) void {
        const base = self.remote_audio orelse return;
        if (base.getPort() == 0 or base.getPort() > std.math.maxInt(u16) - rtcp.port_offset) return;
        var remote = base;
        remote.setPort(base.getPort() + rtcp.port_offset);

        var block: ?rtcp.ReportBlock = null;
        self.rtcp_mutex.lock();
        if (self.rtcp_rx.started) block = self.rtcp_rx.reportBlock(util.monoMs());
        self.rtcp_mutex.unlock();

        var buf: [rtcp.max_packet]u8 = undefined;
        var n: usize = 0;
        if (self.rtcp_tx.sent_since_report) {
            const sr = rtcp.SenderInfo{
                .ssrc = self.rtcp_tx.ssrc,
                .ntp = rtcp.ntpStamp(util.nowMs()),
                .rtp_ts = self.rtcp_tx.rtp_ts,
                .packets = self.rtcp_tx.packets,
                .octets = self.rtcp_tx.octets,
            };
            n = rtcp.writeSenderReport(&buf, sr, block) orelse return;
            self.rtcp_tx.last_sr_mid = @truncate(sr.ntp >> 16);
            self.rtcp_tx.sent_since_report = false;
        } else {
            n = rtcp.writeReceiverReport(&buf, self.rtcp_tx.ssrc, block) orelse return;
        }

        var cname_buf: [48]u8 = undefined;
        const cname = std.fmt.bufPrint(&cname_buf, "voipdialer-{x}", .{self.rtcp_tx.ssrc}) catch "voipdialer";
        const sdes = rtcp.writeSdes(buf[n..], self.rtcp_tx.ssrc, cname) orelse return;
        n += sdes;

        if (self.srtcp_tx) |*ctx| n = ctx.protect(&buf, n) catch return;
        _ = posix.sendto(sock, buf[0..n], 0, &remote.any, remote.getOsSockLen()) catch return;
    }

    /// Media statistics for `s status`.
    pub fn mediaStats(self: *Session) rtcp.Stats {
        self.rtcp_mutex.lock();
        defer self.rtcp_mutex.unlock();
        return self.rtcp_rx.stats();
    }

    /// Send a DTMF digit as RFC 4733 telephone-events.
    pub fn sendDtmf(self: *Session, digit: u8) void {
        const event = digitToEvent(digit) orelse return;
        const remote = self.remote_audio orelse return;

        var payload = [_]u8{ event, 10, 0, 0 };
        const durations = [_]u16{ 160, 320, 480 };
        for (durations, 0..) |d, i| {
            std.mem.writeInt(u16, payload[2..4], d, .big);
            var buf: [rtp.header_len + 4]u8 = undefined;
            const h = rtp.Header{
                .marker = i == 0,
                .payload_type = @intCast(self.dtmf_pt),
                .sequence = self.seq,
                .timestamp = self.ts,
                .ssrc = self.ssrc,
            };
            var n = rtp.write(&buf, h, &payload) orelse return;
            if (self.srtp_tx) |*ctx| n = ctx.protect(&buf, n) catch return;
            _ = posix.sendto(self.audio_sock, buf[0..n], 0, &remote.any, remote.getOsSockLen()) catch return;
            self.seq +%= 1;
        }
        self.ts +%= (self.kind.rtpClock() / 50) * 3;
    }

    fn recordLocal(self: *Session, samples: []const i16) void {
        self.rec_mutex.lock();
        defer self.rec_mutex.unlock();
        const n = @min(samples.len, self.frame_samples);
        @memcpy(self.last_local[0..n], samples[0..n]);
        self.has_local = true;
    }

    fn recordRemote(self: *Session, pcm: []const u8) void {
        self.rec_mutex.lock();
        defer self.rec_mutex.unlock();
        var rec = &(self.recorder orelse return);

        const have_remote = pcm.len >= self.frame_pcm_bytes;
        var frame: [audio.max_frame_pcm_bytes * 2]u8 = undefined;
        var i: usize = 0;
        while (i < self.frame_samples) : (i += 1) {
            const remote: i16 = if (have_remote) std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little) else 0;
            const local: i16 = if (self.has_local) self.last_local[i] else 0;
            std.mem.writeInt(i16, frame[i * 4 ..][0..2], local, .little);
            std.mem.writeInt(i16, frame[i * 4 + 2 ..][0..2], remote, .little);
        }
        rec.writePcm(frame[0 .. self.frame_samples * 4]) catch {};
    }

    pub fn stop(self: *Session) void {
        if (self.stopped) return;
        self.stopped = true;
        self.running.store(false, .release);

        if (self.capture_child) |*c| _ = c.kill() catch {};
        if (self.playback_child) |*c| _ = c.kill() catch {};
        if (self.encoder) |*e| e.stop();
        if (self.decoder) |*d| d.stop();

        if (self.capture_thread) |t| t.join();
        if (self.playback_thread) |t| t.join();
        if (self.recv_thread) |t| t.join();
        if (self.video_rx_thread) |t| t.join();
        if (self.video_tx_thread) |t| t.join();
        if (self.rtcp_thread) |t| t.join();
        self.rtcp_thread = null;
        self.capture_thread = null;
        self.playback_thread = null;
        self.recv_thread = null;
        self.video_rx_thread = null;
        self.video_tx_thread = null;

        if (self.video_in_count > 0) {
            util.info("video received ({d} NAL units)", .{self.video_in_count});
        }

        // The WASAPI streams are closed only after the threads above have left
        // them, so no thread can be inside a COM call when the refs go.
        if (comptime win_audio.enabled) {
            if (self.capture_wasapi) |*c| c.close();
            if (self.playback_wasapi) |*r| r.close();
            self.capture_wasapi = null;
            self.playback_wasapi = null;
        }

        if (self.capture_child) |*c| {
            _ = c.wait() catch {};
            self.capture_child = null;
        }
        if (self.playback_child) |*c| {
            _ = c.wait() catch {};
            self.playback_child = null;
        }

        if (self.recorder) |*r| {
            r.close() catch |e| util.warn("cannot finalise recording: {s}", .{@errorName(e)});
            self.recorder = null;
        }
        if (self.codec_obj) |*c| c.deinit();
        self.codec_obj = null;
        posix.close(self.audio_sock);
        if (self.video_sock) |s| posix.close(s);
        self.video_sock = null;
        if (self.rtcp_sock) |s| posix.close(s);
        self.rtcp_sock = null;
    }

    pub fn destroy(self: *Session) void {
        self.stop();
        if (self.depacketizer) |*d| d.deinit();
        self.allocator.free(self.rec_path);
        self.allocator.destroy(self);
    }
};

/// Scale 16-bit samples in place by a percentage (0-100). Volume lives in the
/// PCM domain on both platforms, so one multiply per sample covers WASAPI and
/// the pipe backends alike.
fn applyGain(samples: []i16, percent: i32) void {
    if (percent == 100) return;
    for (samples) |*sample| sample.* = scaleSample(sample.*, percent);
}

fn applyGainPcm(pcm: []u8, percent: i32) void {
    if (percent == 100) return;
    var i: usize = 0;
    while (i + 1 < pcm.len) : (i += 2) {
        const sample = std.mem.readInt(i16, pcm[i..][0..2], .little);
        std.mem.writeInt(i16, pcm[i..][0..2], scaleSample(sample, percent), .little);
    }
}

fn scaleSample(sample: i16, percent: i32) i16 {
    const scaled = @divTrunc(@as(i32, sample) * percent, 100);
    return @intCast(std.math.clamp(scaled, -32768, 32767));
}

fn bindRtpSocket(sock_out: *posix.socket_t, port_out: *u16) !void {
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    errdefer posix.close(sock);

    var bind_addr = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
    try posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen());

    var bound = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
    var len: posix.socklen_t = bound.getOsSockLen();
    try posix.getsockname(sock, &bound.any, &len);

    try util.setRecvTimeout(sock, 100);
    sock_out.* = sock;
    port_out.* = bound.getPort();
}

/// Bind RTCP on a fixed port: it has to be the RTP port + 1, because that is
/// where the peer sends its reports unless the SDP says otherwise.
fn bindRtcpSocket(port: u16) !posix.socket_t {
    if (port == 0) return error.InvalidPort;
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    errdefer posix.close(sock);

    var bind_addr = net.Address.initIp4(.{ 0, 0, 0, 0 }, port);
    try posix.bind(sock, &bind_addr.any, bind_addr.getOsSockLen());

    try util.setRecvTimeout(sock, 100);
    return sock;
}

fn readExact(file: std.fs.File, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try file.read(buf[off..]);
        if (n == 0) return error.EndOfStream;
        off += n;
    }
}

/// Local ringback: 8 kHz mono, 20 ms frames, so it needs no codec and can
/// start before any media session exists.
const ringback_rate: u32 = 8000;
const ringback_frame_samples: usize = ringback_rate / 50;
/// Incoming ring: 1 s on, 2 s off, shorter than the ringback cadence.
const ringtone_on_ms: u64 = 1000;
const ringtone_off_ms: u64 = 2000;

fn spawnParec(allocator: std.mem.Allocator, device: []const u8, rate: u32) !std.process.Child {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var argv = std.ArrayList([]const u8).init(a);
    const rate_arg = try std.fmt.allocPrint(a, "--rate={d}", .{rate});
    try argv.appendSlice(&.{ "parec", "--format=s16le", rate_arg, "--channels=1", "--latency-msec=20" });
    if (device.len > 0) try argv.append(try std.fmt.allocPrint(a, "--device={s}", .{device}));

    var child = std.process.Child.init(argv.items, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    if (child.stdout == null) {
        _ = child.kill() catch {};
        return error.SpawnFailed;
    }
    return child;
}

fn spawnPacat(allocator: std.mem.Allocator, device: []const u8, rate: u32) !std.process.Child {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var argv = std.ArrayList([]const u8).init(a);
    const rate_arg = try std.fmt.allocPrint(a, "--rate={d}", .{rate});
    try argv.appendSlice(&.{ "pacat", "--format=s16le", rate_arg, "--channels=1", "--latency-msec=20" });
    if (device.len > 0) try argv.append(try std.fmt.allocPrint(a, "--device={s}", .{device}));

    var child = std.process.Child.init(argv.items, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    if (child.stdin == null) {
        _ = child.kill() catch {};
        return error.SpawnFailed;
    }
    return child;
}

/// The codec if it is usable on this machine, else null.
fn checkKind(k: codec.Kind) ?codec.Kind {
    return if (k.available()) k else null;
}

fn digitToEvent(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        '*' => 10,
        '#' => 11,
        'A'...'D' => c - 'A' + 12,
        else => null,
    };
}

// --- Endpoint ---------------------------------------------------------------

pub const Info = struct {
    state: State = .idle,
    peer: []const u8 = "",
    duration_s: u32 = 0,
    muted: bool = false,
    held: bool = false,
    /// Path of the recording being written, or empty when not recording.
    recording: []const u8 = "",
    registered: bool = false,
    /// A second call is ringing while the active one is up (call waiting).
    waiting: bool = false,
    /// Peer of the answered call on hold behind the active one, or empty.
    parked: []const u8 = "",
    /// Media statistics from RTCP: packets received and sent, the cumulative
    /// loss, the interarrival jitter and the round trip time (null until the
    /// peer echoes one of our sender reports).
    rtp_in: u32 = 0,
    rtp_out: u64 = 0,
    lost: i32 = 0,
    jitter_us: u32 = 0,
    rtt_us: ?u32 = null,
};

/// One call's transcription (and its summary when a chat key is set) on its
/// own thread. A local model takes seconds to minutes and the call loop has to
/// keep answering in the meantime, so this owns copies of everything it needs
/// and reaches the config and the store, never the endpoint. `Endpoint.deinit`
/// waits for the count to drop before the process goes away.
const AiJob = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    store: *store_mod.Store,
    pending: *std.atomic.Value(u32),
    recording: []u8,
    record_id: []u8,
    peer: []u8,
    duration_s: u32,

    fn create(
        cfg: *const config.Config,
        st: *store_mod.Store,
        pending: *std.atomic.Value(u32),
        recording: []const u8,
        record_id: []const u8,
        peer: []const u8,
        duration_s: u32,
    ) !*AiJob {
        const allocator = std.heap.page_allocator;
        const job = try allocator.create(AiJob);
        errdefer allocator.destroy(job);

        const recording_copy = try allocator.dupe(u8, recording);
        errdefer allocator.free(recording_copy);
        const id_copy = try allocator.dupe(u8, record_id);
        errdefer allocator.free(id_copy);
        const peer_copy = try allocator.dupe(u8, peer);

        job.* = .{
            .allocator = allocator,
            .cfg = cfg,
            .store = st,
            .pending = pending,
            .recording = recording_copy,
            .record_id = id_copy,
            .peer = peer_copy,
            .duration_s = duration_s,
        };
        return job;
    }

    fn destroy(self: *AiJob) void {
        self.allocator.free(self.recording);
        self.allocator.free(self.record_id);
        self.allocator.free(self.peer);
        self.allocator.destroy(self);
    }

    fn run(self: *AiJob) void {
        defer {
            _ = self.pending.fetchSub(1, .release);
            self.destroy();
        }

        var client = ai.Client.init(self.allocator, self.cfg);

        util.info("transcribing call audio...", .{});
        const transcript = client.transcribeWav(self.recording) catch |e| {
            util.warn("transcription failed: {s}", .{@errorName(e)});
            return;
        };
        defer self.allocator.free(transcript);
        _ = self.store.updateCall(self.record_id, .{ .transcript = transcript });

        if (transcript.len == 0) {
            util.info("call ended (no speech detected)", .{});
            return;
        }

        // Local transcription needs no key: the stored transcript is the whole
        // result unless a summary endpoint is configured too.
        if (!client.available()) {
            util.info("call transcript saved (no ai.api_key, so no summary)", .{});
            return;
        }

        util.info("summarizing call...", .{});
        const summary = client.summarizeTranscript(transcript, self.peer, self.duration_s) catch |e| {
            util.warn("summary failed: {s}", .{@errorName(e)});
            return;
        };
        defer self.allocator.free(summary);
        _ = self.store.updateCall(self.record_id, .{ .summary = summary });
        util.info("call summary:\n{s}", .{summary});
    }
};

pub const Endpoint = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    store: *store_mod.Store,
    ai_client: ai.Client,
    /// Call transcriptions still running on their own threads; `deinit` waits
    /// for it to reach zero. Counted before the thread starts, so a job that
    /// finishes immediately is still seen.
    ai_pending: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    sip_sock: ?posix.socket_t = null,
    stream: ?*transport.Stream = null,
    /// Guards swaps of `stream` against sends from other threads.
    stream_mutex: std.Thread.Mutex = .{},
    /// Windows: datagrams for the receive loop, the only thread that touches
    /// the UDP socket while it polls. A second thread's `sendto` waits for that
    /// loop's `select` to release the socket - a stall measured in seconds - so
    /// `transact` deadlines were missed and a hangup could take half a minute.
    /// Queued buffers are owned by the endpoint until they are flushed.
    sip_tx_queue: std.ArrayList([]u8),
    sip_tx_mutex: std.Thread.Mutex = .{},
    sip_tx_waiting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    rx_thread_id: std.Thread.Id = 0,
    /// Last time anything arrived on the signalling connection (keepalive
    /// timeout detection for TCP/TLS).
    last_rx_ms: u64 = 0,
    transport_kind: transport.Kind = .udp,
    server: net.Address,
    local_ip: []u8,
    sip_port: u16 = 0,
    domain: []u8,

    rx_thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    responses: std.ArrayList([]u8),
    events: std.ArrayList(Event),

    reg_cseq: u32 = 1,
    reg_call_id: []u8,
    reg_tag: []u8,
    registered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_register_at: u64 = 0,
    /// Set by the RX thread when a TCP/TLS connection is replaced with a call
    /// still up; pump() then re-anchors the dialog on the new connection.
    reanchor: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// An in-dialog INVITE of ours is waiting for its final response. A
    /// re-INVITE that arrives meanwhile is glare (RFC 3261 14.1) and is
    /// answered 491 instead of crossing the two offers.
    reinvite_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set from the input thread while a call is still being placed. The INVITE
    /// transaction waits for the far end inside the caller's thread, so a
    /// hang-up has to reach it through this flag rather than the command loop
    /// that is blocked behind it.
    cancel_dialing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_keepalive_at: u64 = 0,

    /// The panel's Mic and Speaker sliders, in percent. Held on the endpoint
    /// rather than a session so the next call starts at the level on screen.
    mic_gain: std.atomic.Value(i32) = std.atomic.Value(i32).init(100),
    speaker_gain: std.atomic.Value(i32) = std.atomic.Value(i32).init(100),

    /// Why the last registration attempt failed, in words a frontend can show;
    /// empty after a success. The app has no visible log, so a bare
    /// `registration failed` would leave the user with nothing to act on.
    register_failure: [192]u8 = undefined,
    register_failure_len: usize = 0,

    state: State = .idle,
    dialog: ?Dialog = null,
    session: ?*Session = null,
    /// Local ringback for an outgoing call. The media session, and with it the
    /// playback pipe, only opens on connect, so one plays on its own from the
    /// moment the INVITE goes out until `placeCall` returns.
    ring_thread: ?std.Thread = null,
    ring_child: ?std.process.Child = null,
    ring_wasapi: ?win_audio.Render = null,
    ring_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ring_on_ms: u64 = 0,
    ring_off_ms: u64 = 0,
    /// Answer and a CANCEL can arrive on different threads; without this two
    /// stoppers could kill or join the same child twice.
    ring_mutex: std.Thread.Mutex = .{},
    pending_invite: ?[]u8 = null,
    pending_call_id: ?[]u8 = null,
    last_invite_raw: ?[]u8 = null,
    /// The answered call put on hold while a waiting call took the audio.
    parked: ?ParkedCall = null,

    /// RFC 4028 session timer for the active call; `timer_active` is false
    /// when the far end did not offer or echo `Session-Expires`.
    timer_active: bool = false,
    timer_we_refresh: bool = false,
    timer_interval_s: u32 = 0,
    timer_refresh_at: u64 = 0,
    timer_expire_at: u64 = 0,
    /// CSeq counter for PRACK (RFC 3262), independent of any dialog's.
    prack_cseq: u32 = 0,

    call_record_id: []u8,
    call_started_ms: i64 = 0,
    call_peer: []u8,

    /// MESSAGEs queued by the control channel, oldest first. Only the loop that
    /// calls `pump()` touches these, so no lock is needed.
    outbox: std.ArrayList(OutgoingMessage),
    outbox_reports: std.ArrayList(OutboxReport),

    pub fn init(allocator: std.mem.Allocator, cfg: *const config.Config, st: *store_mod.Store) !*Endpoint {
        const kind = transport.Kind.fromName(cfg.server.transport) orelse .udp;
        // With an outbound proxy every request is sent to the proxy; the SIP
        // domain used in URIs still comes from cfg.sipDomain().
        const target = cfg.signallingTarget();
        const server = try resolveAddress(allocator, target.host, target.port);
        const local_ip = if (cfg.server.local_ip.len > 0)
            try allocator.dupe(u8, cfg.server.local_ip)
        else
            try detectLocalIp(allocator, server);
        errdefer allocator.free(local_ip);

        const domain = try allocator.dupe(u8, cfg.sipDomain());
        errdefer allocator.free(domain);

        var sock: ?posix.socket_t = null;
        var stream: ?*transport.Stream = null;
        var sip_port: u16 = 0;

        if (kind == .udp) {
            const s = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
            errdefer posix.close(s);

            var bind_addr = net.Address.initIp4(.{ 0, 0, 0, 0 }, cfg.server.local_port);
            posix.bind(s, &bind_addr.any, bind_addr.getOsSockLen()) catch |e| {
                // The same sentence the frontends print before they spawn a
                // dialer: here it is the authority, since the bind is what
                // failed, and it covers every command that binds the port.
                if (e == error.AddressInUse) {
                    util.errPortInUse(cfg.server.local_port, cfg.path);
                } else {
                    util.err("cannot bind SIP port {d}: {s}", .{ cfg.server.local_port, @errorName(e) });
                }
                return e;
            };
            try util.setRecvTimeout(s, 200);

            var bound = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
            var bound_len: posix.socklen_t = bound.getOsSockLen();
            try posix.getsockname(s, &bound.any, &bound_len);
            sip_port = bound.getPort();
            sock = s;
        } else {
            stream = try transport.Stream.connect(allocator, kind, target.host, server, cfg.server.tls_verify);
            errdefer if (stream) |x| x.deinit();
            sip_port = stream.?.localPort();
        }

        const reg_call_id = try sip.newCallId(allocator, local_ip);
        errdefer allocator.free(reg_call_id);
        const reg_tag = try sip.newTag(allocator);
        errdefer allocator.free(reg_tag);

        const ep = try allocator.create(Endpoint);
        errdefer allocator.destroy(ep);

        ep.* = .{
            .allocator = allocator,
            .cfg = cfg,
            .store = st,
            .ai_client = ai.Client.init(allocator, cfg),
            .sip_sock = sock,
            .stream = stream,
            .last_rx_ms = util.monoMs(),
            .transport_kind = kind,
            .server = server,
            .local_ip = local_ip,
            .sip_port = sip_port,
            .domain = domain,
            .responses = std.ArrayList([]u8).init(allocator),
            .sip_tx_queue = std.ArrayList([]u8).init(allocator),
            .events = std.ArrayList(Event).init(allocator),
            .outbox = std.ArrayList(OutgoingMessage).init(allocator),
            .outbox_reports = std.ArrayList(OutboxReport).init(allocator),
            .reg_call_id = reg_call_id,
            .reg_tag = reg_tag,
            .call_record_id = try allocator.dupe(u8, ""),
            .call_peer = try allocator.dupe(u8, ""),
        };
        errdefer allocator.free(ep.call_record_id);
        errdefer allocator.free(ep.call_peer);

        ep.rx_thread = try std.Thread.spawn(.{}, Endpoint.rxLoop, .{ep});
        return ep;
    }

    pub fn deinit(self: *Endpoint) void {
        // A transcription job writes to the store and reads the config, both of
        // which outlive the endpoint, so it has to finish before the process
        // does. It is bounded by `ai.transcribe_timeout_secs`.
        if (self.ai_pending.load(.acquire) > 0) {
            util.info("waiting for call transcription to finish...", .{});
            while (self.ai_pending.load(.acquire) > 0) std.Thread.sleep(20 * std.time.ns_per_ms);
        }

        self.stopTone();
        self.running.store(false, .release);
        if (self.rx_thread) |t| t.join();
        self.rx_thread = null;

        for (self.sip_tx_queue.items) |raw| self.allocator.free(raw);
        self.sip_tx_queue.deinit();

        if (self.session) |s| {
            s.stop();
            s.destroy();
            self.session = null;
        }
        if (self.dialog) |*d| d.deinit(self.allocator);
        self.dialog = null;
        if (self.parked) |*p| p.deinit(self.allocator);
        self.parked = null;
        if (self.pending_invite) |p| self.allocator.free(p);
        if (self.pending_call_id) |p| self.allocator.free(p);
        if (self.last_invite_raw) |p| self.allocator.free(p);

        for (self.outbox.items) |*m| m.deinit(self.allocator);
        self.outbox.deinit();
        for (self.outbox_reports.items) |*r| r.deinit(self.allocator);
        self.outbox_reports.deinit();

        self.mutex.lock();
        for (self.responses.items) |r| self.allocator.free(r);
        self.responses.deinit();
        for (self.events.items) |e| self.destroyEvent(e);
        self.events.deinit();
        self.mutex.unlock();

        if (self.sip_sock) |s| posix.close(s);
        if (self.stream) |s| s.deinit();
        self.sip_sock = null;
        self.stream = null;
        self.allocator.free(self.local_ip);
        self.allocator.free(self.domain);
        self.allocator.free(self.reg_call_id);
        self.allocator.free(self.reg_tag);
        self.allocator.free(self.call_record_id);
        self.allocator.free(self.call_peer);
        self.allocator.destroy(self);
    }

    // --- public state -------------------------------------------------------

    /// The last failure in words a frontend can show, or "" when the last
    /// attempt succeeded.
    pub fn registerFailure(self: *const Endpoint) []const u8 {
        return self.register_failure[0..self.register_failure_len];
    }

    fn setRegisterFailure(self: *Endpoint, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.register_failure, fmt, args) catch self.register_failure[0..0];
        self.register_failure_len = text.len;
    }

    pub fn isRegistered(self: *Endpoint) bool {
        return self.registered.load(.acquire);
    }

    pub fn info(self: *Endpoint) Info {
        var out = Info{
            .state = self.state,
            .registered = self.isRegistered(),
        };
        if (self.dialog) |d| {
            out.peer = d.peer;
            out.duration_s = @intCast(@max(0, @divTrunc(util.nowMs() - d.started_ms, 1000)));
        }
        if (self.parked) |*p| out.parked = p.peer;
        self.mutex.lock();
        out.waiting = self.pending_invite != null and self.state == .active;
        self.mutex.unlock();
        if (self.session) |s| {
            out.muted = s.isMuted();
            out.held = s.isHeld();
            out.recording = if (s.isRecording()) s.recordingPath() else "";

            const stats = s.mediaStats();
            out.rtp_in = stats.received;
            out.rtp_out = s.rtp_out_count;
            out.lost = stats.lost;
            out.jitter_us = stats.jitter_us;
            out.rtt_us = stats.rtt_us;
        }
        return out;
    }

    pub fn localUri(self: *Endpoint) []const u8 {
        return self.local_ip;
    }

    // --- registration -------------------------------------------------------

    pub fn register(self: *Endpoint) !bool {
        var auth: ?[]u8 = null;
        defer if (auth) |a| self.allocator.free(a);

        var attempt: u8 = 0;
        while (attempt < 3) : (attempt += 1) {
            self.reg_cseq +%= 1;
            const cseq = self.reg_cseq;
            const raw = try self.buildRegister(cseq, auth);
            var resp = self.transact(raw, .register, cseq, 8000) catch |e| {
                util.err("registration request failed: {s}", .{@errorName(e)});
                self.setRegisterFailure("no answer from the server ({s})", .{@errorName(e)});
                return false;
            };
            defer resp.deinit();

            if (resp.status == 200) {
                self.registered.store(true, .release);
                self.register_failure_len = 0;
                const expiry = self.cfg.server.expiry;
                self.next_register_at = util.monoMs() + @as(u64, expiry) * 500;
                self.next_keepalive_at = util.monoMs() + @as(u64, self.cfg.server.keepalive_secs) * 1000;
                util.info("registered as {s} @ {s}", .{ self.cfg.localNumber(), self.domain });
                return true;
            }
            if (resp.status == 401 or resp.status == 407) {
                const proxy = resp.status == 407;
                const header = resp.get(sip.challengeHeaderName(proxy));
                if (auth) |a| {
                    self.allocator.free(a);
                    auth = null;
                }
                const chal = sip.parseChallenge(header orelse "", proxy) orelse {
                    util.err("server sent an incomplete authentication challenge", .{});
                    self.setRegisterFailure("the server sent an incomplete authentication challenge", .{});
                    return false;
                };
                const reg_uri = try std.fmt.allocPrint(self.allocator, "sip:{s}", .{self.domain});
                defer self.allocator.free(reg_uri);
                auth = sip.buildAuthorization(
                    self.allocator,
                    chal,
                    .{ .username = self.cfg.authUser(), .password = self.cfg.account.password },
                    .register,
                    reg_uri,
                    cseq,
                ) catch return false;
                continue;
            }
            util.err("registration rejected: {d} {s}", .{ resp.status, resp.reason });
            const reason = std.mem.trim(u8, resp.reason, " \t");
            if (reason.len == 0) {
                self.setRegisterFailure("the server rejected it ({d})", .{resp.status});
            } else {
                self.setRegisterFailure("the server rejected it ({d} {s})", .{ resp.status, reason });
            }
            return false;
        }
        // Three challenges and no 200: the server keeps asking for credentials
        // it does not accept.
        util.err("registration failed: the server kept asking for authentication - check account.username and account.password", .{});
        self.setRegisterFailure("the server kept asking for authentication - check account.username and account.password", .{});
        return false;
    }

    pub fn unregister(self: *Endpoint) void {
        self.reg_cseq +%= 1;
        const raw = self.buildRegisterWithExpiry(self.reg_cseq, null, 0) catch return;
        var resp = self.transact(raw, .register, self.reg_cseq, 3000) catch return;
        resp.deinit();
        self.registered.store(false, .release);
    }

    /// Volume from the panel, 0-100. Capture is scaled before encoding and
    /// playback before it reaches the speaker, so both the WASAPI path and the
    /// pipe backends follow the sliders.
    pub fn setMicVolume(self: *Endpoint, percent: u8) void {
        self.mic_gain.store(@min(@as(i32, percent), 100), .release);
    }

    pub fn setSpeakerVolume(self: *Endpoint, percent: u8) void {
        self.speaker_gain.store(@min(@as(i32, percent), 100), .release);
    }

    /// Periodic work: re-register before expiry and keep NAT mappings alive.
    pub fn pump(self: *Endpoint) void {
        self.pumpOutbox();
        const now = util.monoMs();
        if (self.timer_active and self.state == .active) {
            if (self.timer_we_refresh) {
                if (now >= self.timer_refresh_at) self.refreshSession();
            } else if (now >= self.timer_expire_at) {
                // RFC 4028 10: the far end was the refresher and stayed
                // silent, so the session is over.
                util.warn("session timer expired - ending the call", .{});
                self.hangup("answered");
            }
        }
        if (self.cfg.server.register and self.next_register_at != 0 and now >= self.next_register_at) {
            self.next_register_at = now + 30_000;
            _ = self.register() catch false;
        }
        if (self.next_keepalive_at != 0 and now >= self.next_keepalive_at) {
            self.next_keepalive_at = now + @as(u64, self.cfg.server.keepalive_secs) * 1000;
            self.sendKeepalive();
        }
        // After the re-registration above, tell the far end where the call is
        // reachable now. Best effort: a server that ended the dialog at its
        // side rejects this, and the call is left for the user to hang up.
        if (self.reanchor.swap(false, .acq_rel)) self.reanchorCall();
    }

    fn reanchorCall(self: *Endpoint) void {
        if (self.state != .active) return;
        const session = self.session orelse return;
        const dlg = if (self.dialog) |*d| d else return;
        self.reinvite(dlg, session, session.isHeld()) catch |e| {
            util.warn("call not re-established after reconnect: {s}", .{@errorName(e)});
            return;
        };
        util.info("call re-established on the new signalling connection", .{});
    }

    fn sendKeepalive(self: *Endpoint) void {
        if (self.state != .idle) return;
        const uri = std.fmt.allocPrint(self.allocator, "sip:{s}", .{self.domain}) catch return;
        defer self.allocator.free(uri);
        const branch = sip.newBranch(self.allocator) catch return;
        defer self.allocator.free(branch);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        b.startRequest(.options, uri) catch return;
        b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch }) catch return;
        b.header("Max-Forwards", "70") catch return;
        b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.cfg.localNumber(), self.domain, self.reg_tag }) catch return;
        b.headerFmt("To", "<sip:{s}@{s}>", .{ self.cfg.localNumber(), self.domain }) catch return;
        b.header("Call-ID", self.reg_call_id) catch return;
        b.headerFmt("CSeq", "{d} OPTIONS", .{self.reg_cseq}) catch return;
        b.header("User-Agent", user_agent) catch return;
        const raw = b.finish() catch return;
        defer self.allocator.free(raw);
        self.sendRaw(raw) catch {};
    }

    // --- messaging ----------------------------------------------------------

    /// A 200 means the server handled the MESSAGE; a 202 only means it took it
    /// (RFC 3261 21.3, "accepted for processing"). A PBX that cannot route a
    /// text - one with no SMS gateway for a PSTN number, or no `message_context`
    /// for an extension - can still answer 202 and drop it, so the two are not
    /// the same thing and this must not claim the text arrived.
    fn logMessageVerdict(status: u16, peer: []const u8) void {
        if (status == 202) {
            util.info("message to {s} accepted by the server (202, not a delivery receipt)", .{peer});
            if (!told_why_accepted) {
                told_why_accepted = true;
                util.info("a 202 means the server will not route this text: give the endpoint a message context (FreePBX: Advanced -> Message Context)", .{});
            }
        } else {
            util.info("message delivered to {s}", .{peer});
        }
    }

    /// Said once per run: it is about the server, not about this text, so
    /// repeating it under every send would be noise.
    var told_why_accepted: bool = false;

    pub fn sendMessage(self: *Endpoint, target_input: []const u8, body: []const u8) !void {
        const target = try self.resolveTarget(target_input);
        defer self.allocator.free(target);

        var auth: ?[]u8 = null;
        defer if (auth) |a| self.allocator.free(a);

        var attempt: u8 = 0;
        var cseq: u32 = util.randomU32() % 100000 + 1;
        while (attempt < 3) : (attempt += 1) {
            cseq += 1;
            const raw = try self.buildMessage(target, body, cseq, auth);
            var resp = try self.transact(raw, .message, cseq, 8000);
            defer resp.deinit();

            if (resp.status == 200 or resp.status == 202 or resp.status == 204) {
                logMessageVerdict(resp.status, target_input);
                return;
            }
            if (resp.status == 401 or resp.status == 407) {
                const proxy = resp.status == 407;
                const chal = sip.parseChallenge(resp.get(sip.challengeHeaderName(proxy)) orelse "", proxy) orelse
                    return error.AuthFailed;
                if (auth) |a| self.allocator.free(a);
                auth = try sip.buildAuthorization(
                    self.allocator,
                    chal,
                    .{ .username = self.cfg.authUser(), .password = self.cfg.account.password },
                    .message,
                    target,
                    cseq,
                );
                continue;
            }
            util.err("message rejected: {d} {s}", .{ resp.status, resp.reason });
            return error.MessageRejected;
        }
        return error.AuthFailed;
    }

    // --- queued messages -----------------------------------------------------

    /// Queue a MESSAGE and return at once; `pump()` drives the transaction and
    /// `nextOutboxReport()` reports how it ended. This keeps the control
    /// channel usable while a server is slow to answer.
    pub fn queueMessage(self: *Endpoint, target_input: []const u8, body: []const u8) !void {
        const target = try self.resolveTarget(target_input);
        errdefer self.allocator.free(target);
        const parsed = sip.parseUri(target) catch return error.InvalidTarget;
        const peer_name = if (parsed.user) |u| u else parsed.host;

        const peer = try self.allocator.dupe(u8, peer_name);
        errdefer self.allocator.free(peer);
        const text = try self.allocator.dupe(u8, body);
        errdefer self.allocator.free(text);
        const raw = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(raw);

        try self.outbox.append(.{ .target = target, .peer = peer, .body = text, .raw = raw });
    }

    /// Oldest finished message, or null while nothing has completed.
    pub fn nextOutboxReport(self: *Endpoint) ?OutboxReport {
        if (self.outbox_reports.items.len == 0) return null;
        return self.outbox_reports.orderedRemove(0);
    }

    fn finishOutbox(self: *Endpoint, failure: ?[]const u8, delivered: bool) void {
        if (self.outbox.items.len == 0) return;
        var m = self.outbox.orderedRemove(0);
        defer m.deinit(self.allocator);

        if (failure) |reason| {
            util.err("message to {s} failed: {s}", .{ m.peer, reason });
            const peer = self.allocator.dupe(u8, m.peer) catch return;
            const body = self.allocator.dupe(u8, m.body) catch {
                self.allocator.free(peer);
                return;
            };
            const text = self.allocator.dupe(u8, reason) catch {
                self.allocator.free(peer);
                self.allocator.free(body);
                return;
            };
            self.outbox_reports.append(.{ .failed = .{ .peer = peer, .body = body, .message = text } }) catch {
                self.allocator.free(peer);
                self.allocator.free(body);
                self.allocator.free(text);
            };
            return;
        }

        const peer = self.allocator.dupe(u8, m.peer) catch return;
        const text = self.allocator.dupe(u8, m.body) catch {
            self.allocator.free(peer);
            return;
        };
        self.outbox_reports.append(.{ .sent = .{ .peer = peer, .body = text, .delivered = delivered } }) catch {
            self.allocator.free(peer);
            self.allocator.free(text);
        };
    }

    /// Advance the oldest queued MESSAGE: first transmission, retransmission
    /// (RFC 3261 timer A/E over UDP), digest retry, or the final verdict.
    fn pumpOutbox(self: *Endpoint) void {
        if (self.outbox.items.len == 0) return;
        const m = &self.outbox.items[0];
        const now = util.monoMs();

        if (m.raw.len == 0) {
            m.cseq = if (m.cseq == 0) (util.randomU32() % 100000 + 1) else m.cseq +% 1;
            if (m.challenge) |chal_text| {
                const chal = sip.parseChallenge(chal_text, m.proxy_challenge) orelse {
                    self.finishOutbox("incomplete authentication challenge", false);
                    return;
                };
                if (m.auth) |a| {
                    self.allocator.free(a);
                    m.auth = null;
                }
                m.auth = sip.buildAuthorization(
                    self.allocator,
                    chal,
                    .{ .username = self.cfg.authUser(), .password = self.cfg.account.password },
                    .message,
                    m.target,
                    m.cseq,
                ) catch {
                    self.finishOutbox("authentication failed", false);
                    return;
                };
            }
            const raw = self.buildMessage(m.target, m.body, m.cseq, m.auth) catch {
                self.finishOutbox("cannot build the message", false);
                return;
            };
            self.sendRaw(raw) catch {
                self.allocator.free(raw);
                self.finishOutbox("send failed", false);
                return;
            };
            self.allocator.free(m.raw);
            m.raw = raw;
            m.started_ms = now;
            m.attempts = 1;
            m.resend_ms = now + 500;
            return;
        }

        if (self.waitResponse(.message, m.cseq, 0)) |resp_in| {
            var resp = resp_in;
            defer resp.deinit();
            if (resp.status < 200) return;

            if (resp.status == 200 or resp.status == 202 or resp.status == 204) {
                logMessageVerdict(resp.status, m.peer);
                self.finishOutbox(null, resp.status != 202);
                return;
            }
            if ((resp.status == 401 or resp.status == 407) and m.auth_tries < 2) {
                const proxy = resp.status == 407;
                const value = resp.get(sip.challengeHeaderName(proxy)) orelse {
                    self.finishOutbox("authentication failed", false);
                    return;
                };
                if (m.challenge) |old| self.allocator.free(old);
                m.challenge = self.allocator.dupe(u8, value) catch null;
                m.proxy_challenge = proxy;
                m.auth_tries += 1;
                self.allocator.free(m.raw);
                m.raw = self.allocator.dupe(u8, "") catch return;
                return;
            }

            var buf: [96]u8 = undefined;
            const reason = std.fmt.bufPrint(&buf, "rejected: {d} {s}", .{ resp.status, resp.reason }) catch "rejected";
            util.err("message rejected: {d} {s}", .{ resp.status, resp.reason });
            self.finishOutbox(reason, false);
            return;
        }

        if (m.attempts < 6 and now >= m.resend_ms) {
            self.sendRaw(m.raw) catch {};
            m.attempts += 1;
            m.resend_ms = now + @as(u64, 500) * m.attempts;
            return;
        }
        if (now - m.started_ms > 8000) self.finishOutbox("no response from the server", false);
    }

    // --- calls --------------------------------------------------------------

    pub fn placeCall(self: *Endpoint, target_input: []const u8, with_video: bool) !void {
        if (self.state != .idle or self.session != null) return error.Busy;

        const target = try self.resolveTarget(target_input);
        defer self.allocator.free(target);
        const parsed = sip.parseUri(target) catch return error.InvalidTarget;
        const peer = if (parsed.user) |u| u else parsed.host;
        const video_enabled = with_video and self.cfg.video.enabled;

        const session = try Session.create(
            self.allocator,
            self,
            config.codecKind(self.cfg),
            video_enabled,
            self.store.dir,
        );
        var session_attached = false;
        errdefer if (!session_attached) session.destroy();

        const offer = try session.sdpOffer(self.allocator);
        defer self.allocator.free(offer);

        const call_id = try sip.newCallId(self.allocator, self.local_ip);
        errdefer self.allocator.free(call_id);
        const local_tag = try sip.newTag(self.allocator);
        errdefer self.allocator.free(local_tag);

        // The far end's 180 Ringing is a SIP message, not audio, and this PBX
        // sends no early media, so without a local tone a call is silent until
        // it is answered. Start one before the INVITE transaction waits.
        self.startRingback();
        defer self.stopTone();

        self.state = .dialing;
        // A hang-up queued before this call belongs to whatever was happening
        // then; only one that arrives while this INVITE is out cancels it.
        self.cancel_dialing.store(false, .release);
        var auth: ?[]u8 = null;
        defer if (auth) |a| self.allocator.free(a);

        var cseq: u32 = util.randomU32() % 100000 + 1;
        var attempt: u8 = 0;
        var accepted: ?sip.Message = null;
        // Raised if the server rejects our session interval (RFC 4028 7.3).
        var offered_expires: u32 = session_expires_s;

        while (attempt < 3) : (attempt += 1) {
            cseq += 1;
            const raw = try self.buildInvite(target, call_id, local_tag, cseq, offer, auth, offered_expires);
            if (self.last_invite_raw) |old| self.allocator.free(old);
            self.last_invite_raw = try self.allocator.dupe(u8, raw);

            var resp = self.transact(raw, .invite, cseq, @as(u64, self.cfg.dial.ring_timeout_secs) * 1000) catch |e| {
                // A timeout and a user's cancel both leave a CANCEL owed; the
                // transaction sends it for the cancel, but only once.
                if (e == error.Timeout) self.sendCancel("call cancelled (no answer)");
                self.state = .idle;
                return e;
            };

            if (resp.status == 422) {
                // RFC 4028 7.3: the interval we offered is below the
                // server's Min-SE, so offer its value instead.
                const min_se = sessionMinSe(&resp) orelse 0;
                resp.deinit();
                if (min_se == 0 or min_se <= offered_expires) {
                    self.state = .idle;
                    return error.CallRejected;
                }
                offered_expires = min_se;
                continue;
            }

            if (resp.status == 401 or resp.status == 407) {
                const proxy = resp.status == 407;
                const chal = sip.parseChallenge(resp.get(sip.challengeHeaderName(proxy)) orelse "", proxy) orelse {
                    resp.deinit();
                    self.state = .idle;
                    return error.AuthFailed;
                };
                if (auth) |a| self.allocator.free(a);
                auth = sip.buildAuthorization(
                    self.allocator,
                    chal,
                    .{ .username = self.cfg.authUser(), .password = self.cfg.account.password },
                    .invite,
                    target,
                    cseq,
                ) catch {
                    resp.deinit();
                    self.state = .idle;
                    return error.AuthFailed;
                };
                resp.deinit();
                continue;
            }

            if (resp.status >= 300) {
                util.err("call rejected: {d} {s}", .{ resp.status, resp.reason });
                resp.deinit();
                self.state = .idle;
                return error.CallRejected;
            }
            if (resp.status != 200) {
                resp.deinit();
                self.state = .idle;
                return error.CallFailed;
            }
            accepted = resp;
            break;
        }

        var ok = accepted orelse {
            self.state = .idle;
            return error.CallFailed;
        };

        // A server that answers with `Session-Expires` wants a session timer;
        // one that leaves it out does not support timers at all.
        if (sessionTimerInfo(&ok)) |timer| {
            self.armSessionTimer(timer.secs, timer.we_refresh);
        } else {
            self.clearSessionTimer();
        }

        // Parse the answer SDP, acknowledge and start media.
        var remote_ip: []const u8 = "";
        var remote_port: u16 = 0;
        var remote_video_port: ?u16 = null;
        var dtmf_pt: u8 = 101;
        var video_pt: ?u8 = null;

        if (ok.body.len > 0) {
            var remote_sdp = sdp.parse(self.allocator, ok.body) catch {
                ok.deinit();
                self.state = .idle;
                return error.BadSdp;
            };
            defer sdp.deinitSession(self.allocator, &remote_sdp);
            if (remote_sdp.audio) |a| {
                if (a.proto == .savp) {
                    if (a.crypto) |c| session.enableSrtp(c.inline_key);
                }
                if (a.port == 0) {
                    ok.deinit();
                    self.state = .idle;
                    return error.MediaRejected;
                }
                remote_port = a.port;
                var negotiated = false;
                for (a.payloads[0..a.payload_count]) |p| {
                    if (p.kind()) |k| {
                        if (!k.available()) continue;
                        session.kind = k;
                        session.payload_type = p.payload_type;
                        session.frame_samples = k.samplesPerFrame();
                        session.frame_pcm_bytes = session.frame_samples * 2;
                        negotiated = true;
                        break;
                    }
                }
                if (!negotiated) {
                    ok.deinit();
                    self.state = .idle;
                    return error.UnsupportedCodec;
                }
            }
            for (remote_sdp.all) |s| switch (s.codec) {
                .telephone_event => |pt| dtmf_pt = pt,
                else => {},
            };
            if (remote_sdp.video) |v| {
                if (v.codec == .h264) {
                    remote_video_port = v.port;
                    video_pt = v.payloadType();
                }
            }
            remote_ip = remote_sdp.connection_ip orelse "";
        }

        if (remote_port == 0 or remote_ip.len == 0) {
            ok.deinit();
            self.state = .idle;
            return error.BadSdp;
        }

        const remote_tag = sip.headerParam(ok.get("to") orelse "", "tag") orelse "";
        const contact = sip.Message.addressUri(&ok, "contact") orelse target;

        const ack = try self.buildAck(call_id, local_tag, remote_tag, remote_uriOf(&ok) orelse target, contact, cseq, true);
        defer self.allocator.free(ack);
        self.sendRaw(ack) catch {};

        const dlg_peer = try self.allocator.dupe(u8, peer);
        const call_id_copy = try self.allocator.dupe(u8, call_id);
        const local_tag_copy = try self.allocator.dupe(u8, local_tag);
        const remote_tag_copy = try self.allocator.dupe(u8, remote_tag);
        const remote_uri_copy = try self.allocator.dupe(u8, remote_uriOf(&ok) orelse target);
        const target_uri_copy = try self.allocator.dupe(u8, contact);

        self.dialog = Dialog{
            .call_id = call_id_copy,
            .local_tag = local_tag_copy,
            .remote_tag = remote_tag_copy,
            .remote_uri = remote_uri_copy,
            .target_uri = target_uri_copy,
            .local_cseq = cseq + 1,
            .outbound = true,
            .peer = dlg_peer,
            .started_ms = util.nowMs(),
        };
        self.call_started_ms = util.nowMs();

        session.dtmf_pt = dtmf_pt;
        session.video_pt = video_pt;
        // Hand the audio output over to the call before the media session
        // opens its own playback pipe, so the two never overlap.
        self.stopTone();
        session.start(remote_ip, remote_port, remote_video_port) catch |e| {
            ok.deinit();
            util.err("could not start media: {s}", .{@errorName(e)});
            self.state = .idle;
            return e;
        };
        ok.deinit();
        self.session = session;
        session_attached = true;
        self.state = .active;

        self.setCallPeer(peer);
        self.startCallRecord("out", peer);

        util.info("call connected to {s}", .{peer});
    }

    /// Local tones are a plain 8 kHz sine pair rather than the call's codec:
    /// they play before there is a codec or a media session at all. 440 + 480
    /// Hz is what a North-American line sounds like.
    fn startRingback(self: *Endpoint) void {
        if (!self.cfg.dial.ringback) return;
        self.startTone(
            @as(u64, self.cfg.dial.ringback_on_secs) * std.time.ms_per_s,
            @as(u64, self.cfg.dial.ringback_off_secs) * std.time.ms_per_s,
        );
    }

    /// Incoming calls use a shorter cadence than the ringback, so the phone's
    /// own ring is distinguishable from a call it is placing.
    fn startRingtone(self: *Endpoint) void {
        if (!self.cfg.dial.ringtone) return;
        self.startTone(ringtone_on_ms, ringtone_off_ms);
    }

    fn startTone(self: *Endpoint, on_ms: u64, off_ms: u64) void {
        self.ring_mutex.lock();
        defer self.ring_mutex.unlock();
        if (!self.cfg.audio.playback or self.ring_thread != null) return;
        if (on_ms == 0 and off_ms == 0) return;
        self.ring_on_ms = on_ms;
        self.ring_off_ms = off_ms;
        self.ring_stop.store(false, .release);
        if (comptime win_audio.enabled) {
            self.ring_wasapi = win_audio.Render.open(ringback_rate, self.cfg.audio.playback_device) catch |e| {
                util.warn("local tone disabled: no audio output ({s})", .{@errorName(e)});
                return;
            };
        } else {
            self.ring_child = spawnPacat(self.allocator, self.cfg.audio.playback_device, ringback_rate) catch |e| {
                util.warn("local tone disabled: cannot start pacat ({s})", .{@errorName(e)});
                return;
            };
        }
        self.ring_thread = std.Thread.spawn(.{}, Endpoint.toneLoop, .{self}) catch |e| blk: {
            util.warn("local tone disabled: {s}", .{@errorName(e)});
            break :blk null;
        };
        if (self.ring_thread != null) return;
        // The thread could not start, so close what was opened for it. Calling
        // stopTone() here would deadlock on the mutex this function holds.
        if (comptime win_audio.enabled) {
            if (self.ring_wasapi) |*r| r.close();
            self.ring_wasapi = null;
        } else if (self.ring_child) |*c| {
            _ = c.kill() catch {};
            _ = c.wait() catch {};
            self.ring_child = null;
        }
    }

    fn stopTone(self: *Endpoint) void {
        self.ring_mutex.lock();
        defer self.ring_mutex.unlock();
        self.ring_stop.store(true, .release);
        if (comptime win_audio.enabled) {
            if (self.ring_thread) |t| t.join();
            self.ring_thread = null;
            if (self.ring_wasapi) |*r| r.close();
            self.ring_wasapi = null;
            return;
        }
        // Killing pacat unblocks a thread parked in writeAll; SIGPIPE is
        // ignored by the Zig runtime, so that shows up as a write error.
        if (self.ring_child) |*c| _ = c.kill() catch {};
        if (self.ring_thread) |t| t.join();
        self.ring_thread = null;
        if (self.ring_child) |*c| {
            _ = c.wait() catch {};
            self.ring_child = null;
        }
    }

    fn toneLoop(self: *Endpoint) void {
        var frame: [ringback_frame_samples * 2]u8 = undefined;
        const period_ms = self.ring_on_ms + self.ring_off_ms;
        var elapsed_ms: u64 = 0;
        var next = util.monoMs();

        while (!self.ring_stop.load(.acquire)) {
            const in_tone = elapsed_ms % period_ms < self.ring_on_ms;
            for (0..ringback_frame_samples) |i| {
                var sample: i16 = 0;
                if (in_tone) {
                    const t = @as(f64, @floatFromInt(elapsed_ms * 8 + i)) / @as(f64, ringback_rate);
                    const mixed = 0.5 * @sin(2 * std.math.pi * 440.0 * t) +
                        0.5 * @sin(2 * std.math.pi * 480.0 * t);
                    sample = @intFromFloat(mixed * 4000.0);
                }
                std.mem.writeInt(i16, frame[i * 2 ..][0..2], sample, .little);
            }
            self.writeTone(&frame);

            elapsed_ms += 20;
            next += 20;
            const now = util.monoMs();
            if (next > now) {
                std.Thread.sleep((next - now) * std.time.ns_per_ms);
            } else {
                next = now;
            }
        }
    }

    fn writeTone(self: *Endpoint, pcm: []const u8) void {
        if (comptime win_audio.enabled) {
            if (self.ring_wasapi) |*render| render.write(pcm) catch {
                self.ring_stop.store(true, .release);
            };
            return;
        }
        const stdin = (self.ring_child orelse return).stdin orelse return;
        stdin.writeAll(pcm) catch self.ring_stop.store(true, .release);
    }

    pub fn answer(self: *Endpoint) !void {
        const raw = self.pendingInviteCopy() orelse return error.NoIncomingCall;
        defer self.allocator.free(raw);
        var req = try sip.parse(self.allocator, raw);
        defer req.deinit();

        var offer = sdp.parse(self.allocator, req.body) catch return error.BadSdp;
        defer sdp.deinitSession(self.allocator, &offer);

        const wants_video = self.cfg.video.enabled and offer.video != null and offer.video.?.codec == .h264;
        const session = try Session.create(self.allocator, self, config.codecKind(self.cfg), wants_video, self.store.dir);
        var session_attached = false;
        errdefer if (!session_attached) session.destroy();

        const answer_sdp = (try session.sdpAnswer(self.allocator, offer)) orelse return error.UnsupportedCodec;
        defer self.allocator.free(answer_sdp.sdp);

        // A second call while one is up: the active call goes on hold and
        // waits behind this one (call waiting).
        if (self.state == .active) try self.parkActive();

        // RFC 4028: echo the caller's interval, but take over refreshing so
        // the call survives a caller that does not.
        const timer = if (sessionTimerInfo(&req)) |t| t.secs else null;

        const local_tag = try sip.newTag(self.allocator);
        const resp = try self.buildResponse(raw, 200, "OK", "application/sdp", answer_sdp.sdp, local_tag, timer);
        defer self.allocator.free(resp);
        self.sendRaw(resp) catch {};
        if (timer) |secs| self.armSessionTimer(secs, true) else self.clearSessionTimer();

        const from_uri = sip.Message.addressUri(&req, "from") orelse "";
        const from_user = sip.Message.addressUser(&req, "from") orelse from_uri;
        const from_tag = sip.headerParam(req.get("from") orelse "", "tag") orelse "";
        const contact = sip.Message.addressUri(&req, "contact") orelse from_uri;
        const call_id = req.get("call-id") orelse "";

        const remote_ip = offer.connection_ip orelse return error.BadSdp;
        const remote_audio_port = if (offer.audio) |a| a.port else 0;
        const remote_video_port: ?u16 = if (wants_video) offer.video.?.port else null;

        var dtmf: u8 = 101;
        for (offer.all) |s| switch (s.codec) {
            .telephone_event => |pt| dtmf = pt,
            else => {},
        };

        self.dialog = .{
            .call_id = try self.allocator.dupe(u8, call_id),
            .local_tag = local_tag,
            .remote_tag = try self.allocator.dupe(u8, from_tag),
            .remote_uri = try self.allocator.dupe(u8, from_uri),
            .target_uri = try self.allocator.dupe(u8, contact),
            .local_cseq = 1,
            .outbound = false,
            .peer = try self.allocator.dupe(u8, from_user),
            .started_ms = util.nowMs(),
        };
        // Ownership of the tag moved into the dialog.
        _ = &local_tag;
        self.call_started_ms = util.nowMs();
        session.dtmf_pt = dtmf;
        session.video_pt = if (wants_video) offer.video.?.payloadType() else null;

        // The ring tone holds the output until now; hand it to the call.
        self.stopTone();
        session.start(remote_ip, remote_audio_port, remote_video_port) catch |e| {
            util.err("could not start media: {s}", .{@errorName(e)});
            if (self.dialog) |*d| d.deinit(self.allocator);
            self.dialog = null;
            self.state = .idle;
            // The call this one was replacing is still on hold: bring it back
            // rather than leaving the line silent.
            self.resumeWaiting();
            return e;
        };
        self.session = session;
        session_attached = true;
        self.state = .active;

        self.setCallPeer(from_user);
        self.startCallRecord("in", from_user);

        self.clearPendingInvite();
        util.info("call answered: {s}", .{from_user});
    }

    pub fn decline(self: *Endpoint, code: u16) void {
        const raw = self.pendingInviteCopy() orelse return;
        defer self.allocator.free(raw);
        const reason = if (code == 486) "Busy Here" else "Decline";
        const tag = sip.newTag(self.allocator) catch null;
        defer if (tag) |t| self.allocator.free(t);
        const resp = self.buildResponse(raw, code, reason, null, null, tag, null) catch {
            self.clearPendingInvite();
            return;
        };
        defer self.allocator.free(resp);
        self.sendRaw(resp) catch {};
        self.clearPendingInvite();
        // Declining a waiting call must not end the call that is up.
        if (self.dialog == null) self.state = .idle;
        util.info("call declined", .{});
    }

    /// Send OPTIONS and report whether the server answered at all.
    pub fn ping(self: *Endpoint) bool {
        const uri = std.fmt.allocPrint(self.allocator, "sip:{s}", .{self.domain}) catch return false;
        defer self.allocator.free(uri);
        const branch = sip.newBranch(self.allocator) catch return false;
        defer self.allocator.free(branch);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        b.startRequest(.options, uri) catch return false;
        b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch }) catch return false;
        b.header("Max-Forwards", "70") catch return false;
        b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.cfg.localNumber(), self.domain, self.reg_tag }) catch return false;
        b.headerFmt("To", "<sip:{s}@{s}>", .{ self.cfg.localNumber(), self.domain }) catch return false;
        b.header("Call-ID", self.reg_call_id) catch return false;
        self.reg_cseq +%= 1;
        b.headerFmt("CSeq", "{d} OPTIONS", .{self.reg_cseq}) catch return false;
        b.header("User-Agent", user_agent) catch return false;
        const raw = b.finish() catch return false;

        var resp = self.transact(raw, .options, self.reg_cseq, 3000) catch return false;
        defer resp.deinit();
        return resp.status < 500;
    }

    /// Hang up, persist the record and (optionally) run the AI summary.
    pub fn hangup(self: *Endpoint, status: []const u8) void {
        self.endCall(status, true);
        self.resumeWaiting();
    }

    /// The far end hung up (BYE received): tear down without sending BYE back.
    pub fn remoteHangup(self: *Endpoint) void {
        self.endCall("answered", false);
        self.resumeWaiting();
    }

    fn endCall(self: *Endpoint, status: []const u8, send_bye: bool) void {
        if (send_bye and self.state == .active) self.sendBye();
        self.clearPendingInvite();

        const duration: u32 = if (self.call_started_ms > 0)
            @intCast(@max(0, @divTrunc(util.nowMs() - self.call_started_ms, 1000)))
        else
            0;

        // Copy the path: the session owns it and is destroyed below.
        var recording: []const u8 = "";
        if (self.session) |s| {
            s.stop();
            recording = self.allocator.dupe(u8, s.recordingPath()) catch "";
        }
        defer if (recording.len > 0) self.allocator.free(recording);

        if (self.call_record_id.len > 0 and self.call_record_id[0] != 0) {
            _ = self.store.updateCall(self.call_record_id, .{
                .duration_s = duration,
                .status = status,
                .recording = recording,
            });
        }

        if (self.session) |s| {
            s.destroy();
            self.session = null;
        }
        if (self.dialog) |*d| d.deinit(self.allocator);
        self.dialog = null;
        self.state = .idle;
        self.call_started_ms = 0;
        self.clearSessionTimer();

        if (recording.len > 0) util.info("recording saved: {s}", .{recording});
        self.summarizeCall(duration, recording);
    }

    // --- call waiting --------------------------------------------------------

    /// Put the active call on hold and keep it behind the next one.
    fn parkActive(self: *Endpoint) !void {
        if (self.parked != null) return error.Busy;
        const session = self.session orelse return error.NoActiveCall;
        const dlg = if (self.dialog) |*d| d else return error.NoActiveCall;

        try self.reinvite(dlg, session, true);

        const peer = try self.allocator.dupe(u8, self.call_peer);
        errdefer self.allocator.free(peer);
        const record_id = try self.allocator.dupe(u8, self.call_record_id);
        errdefer self.allocator.free(record_id);
        const empty = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(empty);

        self.parked = .{
            .dialog = self.dialog.?,
            .session = session,
            .peer = peer,
            .record_id = record_id,
            .started_ms = self.call_started_ms,
        };
        self.dialog = null;
        self.session = null;

        // The active slots are free again for the call being answered.
        self.allocator.free(self.call_record_id);
        self.call_record_id = empty;
        self.setCallPeer("");
        self.call_started_ms = 0;
        self.clearSessionTimer();
        util.info("call on hold behind the waiting call ({s})", .{peer});
    }

    /// Bring the parked call back: it becomes the active one.
    fn resumeParked(self: *Endpoint) !void {
        const call = if (self.parked) |*p| p else return error.NoWaitingCall;
        try self.reinvite(&call.dialog, call.session, false);

        const dialog = call.dialog;
        const session = call.session;
        const peer = call.peer;
        const record_id = call.record_id;
        const started = call.started_ms;
        self.allocator.destroy(call);
        self.parked = null;

        // `peer` and `record_id` now belong to the endpoint.
        self.allocator.free(self.call_peer);
        self.call_peer = peer;
        self.allocator.free(self.call_record_id);
        self.call_record_id = record_id;
        self.dialog = dialog;
        self.session = session;
        self.call_started_ms = started;
        self.state = .active;
        util.info("call resumed ({s})", .{peer});
    }

    /// After a call ended, a call waiting behind it takes over.
    fn resumeWaiting(self: *Endpoint) void {
        if (self.parked == null or self.state != .idle) return;
        self.resumeParked() catch |e| {
            util.err("could not resume the waiting call: {s}", .{@errorName(e)});
            self.dropParked();
        };
    }

    /// The parked call ended, or cannot be resumed: close it without a BYE.
    fn dropParked(self: *Endpoint) void {
        if (self.parked) |*p| p.deinit(self.allocator);
        self.parked = null;
    }

    /// The far end ended the parked call; the active one is untouched.
    pub fn remoteParkedHangup(self: *Endpoint) void {
        const peer = if (self.parked) |*p| p.peer else return;
        util.info("waiting call ended by {s}", .{peer});
        self.dropParked();
    }

    /// Swap the active call with the parked one: the active call goes on
    /// hold and the waiting one takes the audio.
    pub fn swap(self: *Endpoint) !void {
        if (self.parked == null) return error.NoWaitingCall;
        const session = self.session orelse return error.NoActiveCall;
        const dlg = if (self.dialog) |*d| d else return error.NoActiveCall;

        try self.reinvite(dlg, session, true);
        // A refusal here leaves the active call on hold with the waiting one
        // still parked; the user can resume either one from the panel.
        try self.resumeParked();
    }

    // --- call transfer -------------------------------------------------------

    /// Blind transfer: REFER the far end to `target_input` and end the call
    /// once the server accepts (RFC 3515). `Refer-Sub: false` asks for no
    /// progress subscription (RFC 4488), which is what business PBXs and
    /// trunks support; a 2xx is then the whole verdict.
    pub fn transfer(self: *Endpoint, target_input: []const u8) !void {
        if (self.state != .active or self.session == null) return error.NoActiveCall;
        const dlg = if (self.dialog) |*d| d else return error.NoActiveCall;

        const target = try self.resolveTarget(target_input);
        defer self.allocator.free(target);

        var auth: ?[]u8 = null;
        defer if (auth) |a| self.allocator.free(a);

        var attempt: u8 = 0;
        while (attempt < 2) : (attempt += 1) {
            dlg.local_cseq +%= 1;
            const cseq = dlg.local_cseq;
            const raw = try self.buildRefer(dlg, cseq, target, auth);

            var resp = try self.transact(raw, .refer, cseq, 8000);
            defer resp.deinit();

            if (resp.status == 401 or resp.status == 407) {
                const proxy = resp.status == 407;
                const chal = sip.parseChallenge(resp.get(sip.challengeHeaderName(proxy)) orelse "", proxy) orelse
                    return error.AuthFailed;
                if (auth) |a| self.allocator.free(a);
                auth = try sip.buildAuthorization(
                    self.allocator,
                    chal,
                    .{ .username = self.cfg.authUser(), .password = self.cfg.account.password },
                    .refer,
                    dlg.target_uri,
                    cseq,
                );
                continue;
            }
            if (resp.status >= 300) {
                util.err("transfer rejected: {d} {s}", .{ resp.status, resp.reason });
                return error.TransferRejected;
            }
            break;
        }

        util.info("call transferred to {s}", .{target_input});
        self.endCall("transferred", true);
        self.resumeWaiting();
    }

    /// Transcribe (and then summarise) the call that just ended, on its own
    /// thread: the dialer goes back to answering while a local model works.
    fn summarizeCall(self: *Endpoint, duration: u32, recording: []const u8) void {
        if (!self.cfg.ai.auto_summarize or !self.ai_client.canTranscribe()) return;
        if (recording.len == 0 or self.call_record_id.len == 0) return;

        const peer = if (self.call_peer.len > 0) self.call_peer else "unknown";
        const job = AiJob.create(self.cfg, self.store, &self.ai_pending, recording, self.call_record_id, peer, duration) catch |e| {
            util.warn("cannot queue transcription: {s}", .{@errorName(e)});
            return;
        };
        _ = self.ai_pending.fetchAdd(1, .monotonic);
        const thread = std.Thread.spawn(.{}, AiJob.run, .{job}) catch |e| {
            _ = self.ai_pending.fetchSub(1, .monotonic);
            job.destroy();
            util.warn("cannot start transcription: {s}", .{@errorName(e)});
            return;
        };
        thread.detach();
    }

    pub fn mute(self: *Endpoint) bool {
        if (self.session) |s| return s.toggleMute();
        return false;
    }

    /// Hold or resume with an in-dialog re-INVITE (`a=sendonly` to hold,
    /// `a=sendrecv` to resume). Returns the new state; a rejected re-INVITE
    /// leaves the call as it was.
    pub fn toggleHold(self: *Endpoint) !bool {
        const session = self.session orelse return error.NoActiveCall;
        if (self.state != .active) return error.NoActiveCall;
        const dlg = if (self.dialog) |*d| d else return error.NoActiveCall;

        const want = !session.isHeld();
        self.reinvite(dlg, session, want) catch return error.CallRejected;
        util.info("{s}", .{if (want) "call on hold" else "call resumed"});
        return want;
    }

    /// In-dialog re-INVITE: `sendonly` to hold, `sendrecv` to resume. Every
    /// re-INVITE carries the RFC 4028 session timer when one is running, so
    /// the 200 OK re-arms it.
    fn reinvite(self: *Endpoint, dlg: *Dialog, session: *Session, held: bool) !void {
        var resp = try self.reinviteTry(dlg, session, held);
        if (resp.status == 491) {
            // Glare: the far end had its own re-INVITE in flight. RFC 3261
            // 14.1 says to wait a random 2.1-4 s and try again with a fresh
            // CSeq. Runs on the caller's thread, never on the RX thread.
            resp.deinit();
            const wait_ms = 2100 + util.randomU32() % 1900;
            util.info("re-INVITE glare: retrying in {d} ms", .{wait_ms});
            std.Thread.sleep(@as(u64, wait_ms) * std.time.ns_per_ms);
            resp = try self.reinviteTry(dlg, session, held);
        }
        defer resp.deinit();
        if (resp.status != 200) {
            // Name the outcome: a call that is gone (481), was cancelled
            // (487) or timed out (408) needs a different answer from the
            // user than a plain refusal, and a retry that stays 491 means
            // the far end never gave way.
            switch (resp.status) {
                408 => util.err("re-INVITE timed out ({d} {s}): call left as it was", .{ resp.status, resp.reason }),
                481 => util.err("re-INVITE refused: that dialog is gone ({d} {s})", .{ resp.status, resp.reason }),
                487 => util.err("re-INVITE cancelled by the far end ({d} {s}): call left as it was", .{ resp.status, resp.reason }),
                491 => util.err("re-INVITE still colliding after the retry ({d} {s})", .{ resp.status, resp.reason }),
                else => util.err("re-INVITE rejected: {d} {s}", .{ resp.status, resp.reason }),
            }
            return error.CallRejected;
        }
        const contact = sip.Message.addressUri(&resp, "contact") orelse dlg.target_uri;
        const ack = try self.buildAck(dlg.call_id, dlg.local_tag, dlg.remote_tag, dlg.remote_uri, contact, dlg.local_cseq, dlg.outbound);
        defer self.allocator.free(ack);
        self.sendRaw(ack) catch {};

        session.setHeld(held);
        if (sessionTimerInfo(&resp)) |timer| self.armSessionTimer(timer.secs, timer.we_refresh);
    }

    /// One in-dialog re-INVITE transaction, reporting a transaction timeout
    /// (as opposed to a response) itself so the caller can leave the call as
    /// it was with a message that says so.
    fn reinviteTry(self: *Endpoint, dlg: *Dialog, session: *Session, held: bool) !sip.Message {
        return self.reinviteOnce(dlg, session, held) catch |e| {
            if (e == error.Timeout)
                util.err("re-INVITE timed out: no answer, call left as it was", .{});
            return e;
        };
    }

    /// One in-dialog re-INVITE transaction. The pending flag makes an
    /// overlapping inbound re-INVITE answer 491 rather than collide with it.
    fn reinviteOnce(self: *Endpoint, dlg: *Dialog, session: *Session, held: bool) !sip.Message {
        const offer_sdp = try session.sdpOfferDirection(self.allocator, if (held) .sendonly else .sendrecv);
        defer self.allocator.free(offer_sdp);

        dlg.local_cseq +%= 1;
        const cseq = dlg.local_cseq;
        const raw = try self.buildReinvite(dlg, cseq, offer_sdp);

        self.reinvite_pending.store(true, .release);
        defer self.reinvite_pending.store(false, .release);
        return self.transact(raw, .invite, cseq, 8000);
    }

    /// Refresh the session (RFC 4028): the same re-INVITE, sent exactly when
    /// the negotiated timer says the half interval has passed.
    fn refreshSession(self: *Endpoint) void {
        const session = self.session orelse return;
        const dlg = if (self.dialog) |*d| d else return;
        self.reinvite(dlg, session, session.isHeld()) catch |e| {
            util.warn("session refresh failed: {s}; retrying in a minute", .{@errorName(e)});
            // A server that dropped one refresh may take the next: keep the
            // call up rather than hanging up on a single lost packet.
            self.timer_refresh_at = util.monoMs() + 60_000;
        };
        util.debug("session refreshed", .{});
    }

    fn armSessionTimer(self: *Endpoint, secs: u32, we_refresh: bool) void {
        if (secs == 0) return;
        self.timer_active = true;
        self.timer_interval_s = secs;
        self.timer_we_refresh = we_refresh;
        if (we_refresh) {
            self.timer_refresh_at = util.monoMs() + @as(u64, secs) * 500;
            self.timer_expire_at = 0;
        } else {
            self.timer_refresh_at = 0;
            self.timer_expire_at = util.monoMs() + @as(u64, secs) * 1000;
        }
    }

    fn clearSessionTimer(self: *Endpoint) void {
        self.timer_active = false;
        self.timer_we_refresh = false;
        self.timer_interval_s = 0;
        self.timer_refresh_at = 0;
        self.timer_expire_at = 0;
    }

    /// Toggle the recording of the current call; returns the new state.
    pub fn toggleRecording(self: *Endpoint) bool {
        const session = self.session orelse return false;
        if (session.isRecording()) {
            session.stopRecording();
            util.info("recording stopped: {s}", .{session.recordingPath()});
            return false;
        }
        if (!session.startRecording(self.store.dir)) return false;
        util.info("recording to {s}", .{session.recordingPath()});
        return true;
    }

    pub fn sendDtmf(self: *Endpoint, digits: []const u8) void {
        const s = self.session orelse return;
        for (digits) |d| s.sendDtmf(d);
    }

    fn startCallRecord(self: *Endpoint, direction: []const u8, peer: []const u8) void {
        const id = self.allocator.dupe(u8, "") catch return;
        const dir = self.allocator.dupe(u8, direction) catch {
            self.allocator.free(id);
            return;
        };
        const peer_copy = self.allocator.dupe(u8, peer) catch {
            self.allocator.free(id);
            self.allocator.free(dir);
            return;
        };
        const status = self.allocator.dupe(u8, "answered") catch {
            self.allocator.free(id);
            self.allocator.free(dir);
            self.allocator.free(peer_copy);
            return;
        };
        _ = self.store.addCall(.{
            .id = id,
            .direction = dir,
            .peer = peer_copy,
            .started_ms = util.nowMs(),
            .status = status,
        }) catch |e| {
            util.warn("could not save call record: {s}", .{@errorName(e)});
            return;
        };
        self.adoptLastCallId();
    }

    fn setCallPeer(self: *Endpoint, peer: []const u8) void {
        const copy = self.allocator.dupe(u8, peer) catch return;
        self.allocator.free(self.call_peer);
        self.call_peer = copy;
    }

    fn adoptLastCallId(self: *Endpoint) void {
        if (self.store.lastCall()) |rec| {
            const copy = self.allocator.dupe(u8, rec.id) catch return;
            self.allocator.free(self.call_record_id);
            self.call_record_id = copy;
        }
    }

    fn pendingInviteCopy(self: *Endpoint) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const raw = self.pending_invite orelse return null;
        return self.allocator.dupe(u8, raw) catch null;
    }

    fn clearPendingInvite(self: *Endpoint) void {
        // Answer, decline, CANCEL and a BYE all end the ring; a tone thread
        // outliving them would keep playing into the next call.
        self.stopTone();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.pending_invite) |p| self.allocator.free(p);
        self.pending_invite = null;
        if (self.pending_call_id) |p| self.allocator.free(p);
        self.pending_call_id = null;
        if (self.state == .ringing_in) self.state = .idle;
    }

    fn sendBye(self: *Endpoint) void {
        var dlg = &(self.dialog orelse return);
        dlg.local_cseq +%= 1;
        const raw = self.buildBye(dlg) catch return;
        var resp = self.transact(raw, .bye, dlg.local_cseq, 3000) catch return;
        resp.deinit();
    }

    fn sendCancel(self: *Endpoint, reason: []const u8) void {
        const invite_raw = self.last_invite_raw orelse return;
        var req = sip.parse(self.allocator, invite_raw) catch return;
        defer req.deinit();

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        b.startRequest(.cancel, req.uri) catch return;
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "via") or
                std.ascii.eqlIgnoreCase(h.name, "from") or
                std.ascii.eqlIgnoreCase(h.name, "to") or
                std.ascii.eqlIgnoreCase(h.name, "call-id") or
                std.ascii.eqlIgnoreCase(h.name, "cseq"))
            {
                b.header(h.name, h.value) catch return;
            }
        }
        b.header("Max-Forwards", "70") catch return;
        b.header("User-Agent", user_agent) catch return;
        const raw = b.finish() catch return;
        defer self.allocator.free(raw);
        self.sendRaw(raw) catch {};
        util.info("{s}", .{reason});
    }

    /// Ask a call that is still being placed to give up. Safe to call from
    /// another thread: it only raises a flag the INVITE transaction polls.
    pub fn requestCancel(self: *Endpoint) void {
        self.cancel_dialing.store(true, .release);
    }

    // --- events -------------------------------------------------------------

    pub fn waitEvent(self: *Endpoint, timeout_ms: u64) ?Event {
        const deadline = util.monoMs() + timeout_ms;
        self.mutex.lock();
        defer self.mutex.unlock();

        while (true) {
            if (self.events.items.len > 0) {
                return self.events.orderedRemove(0);
            }
            const now = util.monoMs();
            if (now >= deadline) return null;
            const wait_ms = @min(deadline - now, 200);
            self.cond.timedWait(&self.mutex, @as(u64, wait_ms) * std.time.ns_per_ms) catch {};
        }
    }

    pub fn destroyEvent(self: *Endpoint, event: Event) void {
        switch (event) {
            .incoming_call => |call| {
                var c = call;
                c.deinit(self.allocator);
            },
            .incoming_message => |msg| {
                var m = msg;
                m.deinit(self.allocator);
            },
            .socket_error => |e| self.allocator.free(e),
            else => {},
        }
    }

    fn pushEvent(self: *Endpoint, event: Event) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.events.append(event) catch return;
        self.cond.signal();
    }

    // --- signalling internals ----------------------------------------------

    /// The user part of our From URI inside a dialog. A dialog we placed
    /// presents `callerId()`; one we answered addresses the registered
    /// account, so it keeps `localNumber()`.
    fn dialogFromUser(self: *Endpoint, dlg: *const Dialog) []const u8 {
        return if (dlg.outbound) self.cfg.callerId() else self.cfg.localNumber();
    }

    fn displayName(self: *Endpoint) []const u8 {
        if (self.cfg.account.display_name.len > 0) return self.cfg.account.display_name;
        return self.cfg.callerId();
    }

    fn contactUri(self: *Endpoint, allocator: std.mem.Allocator) ![]u8 {
        if (self.transport_kind == .udp) {
            return std.fmt.allocPrint(allocator, "sip:{s}@{s}:{d}", .{ self.cfg.localNumber(), self.local_ip, self.sip_port });
        }
        return std.fmt.allocPrint(allocator, "sip:{s}@{s}:{d};transport={s}", .{
            self.cfg.localNumber(), self.local_ip, self.sip_port, self.transport_kind.uriParam(),
        });
    }

    fn resolveTarget(self: *Endpoint, input: []const u8) ![]u8 {
        var trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidTarget;

        const looks_like_uri = std.mem.indexOfScalar(u8, trimmed, '@') != null or
            std.mem.startsWith(u8, trimmed, "sip:") or
            std.mem.startsWith(u8, trimmed, "sips:") or
            std.mem.startsWith(u8, trimmed, "tel:");

        if (looks_like_uri) {
            if (std.mem.startsWith(u8, trimmed, "sip:") or std.mem.startsWith(u8, trimmed, "sips:") or std.mem.startsWith(u8, trimmed, "tel:")) {
                return self.allocator.dupe(u8, trimmed);
            }
            trimmed = std.mem.trim(u8, trimmed, "<>");
            return std.fmt.allocPrint(self.allocator, "sip:{s}", .{trimmed});
        }

        const number = try self.cfg.formatDialTarget(self.allocator, trimmed);
        defer self.allocator.free(number);
        return std.fmt.allocPrint(self.allocator, "sip:{s}@{s}", .{ number, self.domain });
    }

    fn buildRegister(self: *Endpoint, cseq: u32, auth: ?[]const u8) ![]u8 {
        return self.buildRegisterWithExpiry(cseq, auth, self.cfg.server.expiry);
    }

    fn buildRegisterWithExpiry(self: *Endpoint, cseq: u32, auth: ?[]const u8, expiry: u32) ![]u8 {
        const uri = try std.fmt.allocPrint(self.allocator, "sip:{s}", .{self.domain});
        defer self.allocator.free(uri);
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);
        const contact = try self.contactUri(self.allocator);
        defer self.allocator.free(contact);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.register, uri);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.cfg.localNumber(), self.domain, self.reg_tag });
        try b.headerFmt("To", "<sip:{s}@{s}>", .{ self.cfg.localNumber(), self.domain });
        try b.header("Call-ID", self.reg_call_id);
        try b.headerFmt("CSeq", "{d} REGISTER", .{cseq});
        try b.headerFmt("Contact", "<{s}>;expires={d}", .{ contact, expiry });
        try b.headerFmt("Expires", "{d}", .{expiry});
        try b.header("Allow", allow_methods);
        try b.header("User-Agent", user_agent);
        if (auth) |a| try b.header("Authorization", a);
        return b.finish();
    }

    fn buildInvite(
        self: *Endpoint,
        target: []const u8,
        call_id: []const u8,
        local_tag: []const u8,
        cseq: u32,
        sdp_body: []const u8,
        auth: ?[]const u8,
        session_expires: u32,
    ) ![]u8 {
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);
        const contact = try self.contactUri(self.allocator);
        defer self.allocator.free(contact);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.invite, target);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.cfg.callerId(), self.domain, local_tag });
        // The From user is what a PBX turns into the caller ID; P-Asserted-
        // Identity says the same thing for a trunk that reads that instead.
        if (self.cfg.account.caller_id.len > 0) {
            try b.headerFmt("P-Asserted-Identity", "\"{s}\" <sip:{s}@{s}>", .{ self.displayName(), self.cfg.callerId(), self.domain });
        }
        try b.headerFmt("To", "<{s}>", .{target});
        try b.header("Call-ID", call_id);
        try b.headerFmt("CSeq", "{d} INVITE", .{cseq});
        try b.headerFmt("Contact", "<{s}>", .{contact});
        try b.header("Allow", allow_methods);
        // 100rel: reliable provisional responses (PRACK); timer: RFC 4028.
        try b.header("Supported", "100rel, replaces, timer");
        try b.headerFmt("Session-Expires", "{d};refresher=uac", .{session_expires});
        try b.headerFmt("Min-SE", "{d}", .{min_se_s});
        try b.header("User-Agent", user_agent);
        if (auth) |a| try b.header("Authorization", a);
        try b.body("application/sdp", sdp_body);
        return b.finish();
    }

    fn buildReinvite(self: *Endpoint, dlg: *Dialog, cseq: u32, sdp_body: []const u8) ![]u8 {
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);
        const contact = try self.contactUri(self.allocator);
        defer self.allocator.free(contact);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.invite, dlg.target_uri);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.dialogFromUser(dlg), self.domain, dlg.local_tag });
        try b.headerFmt("To", "<{s}>;tag={s}", .{ dlg.remote_uri, dlg.remote_tag });
        try b.header("Call-ID", dlg.call_id);
        try b.headerFmt("CSeq", "{d} INVITE", .{cseq});
        try b.headerFmt("Contact", "<{s}>", .{contact});
        try b.header("Allow", allow_methods);
        try b.header("Supported", "100rel, replaces, timer");
        // A refresh carries the timer too, so the server re-arms it.
        if (self.timer_active) try b.headerFmt("Session-Expires", "{d};refresher=uac", .{self.timer_interval_s});
        try b.header("User-Agent", user_agent);
        try b.body("application/sdp", sdp_body);
        return b.finish();
    }

    fn buildRefer(self: *Endpoint, dlg: *Dialog, cseq: u32, target: []const u8, auth: ?[]const u8) ![]u8 {
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);
        const contact = try self.contactUri(self.allocator);
        defer self.allocator.free(contact);
        const refer_to = try std.fmt.allocPrint(self.allocator, "<{s}>", .{target});
        defer self.allocator.free(refer_to);
        const referred_by = try std.fmt.allocPrint(self.allocator, "<sip:{s}@{s}>", .{ self.cfg.callerId(), self.domain });
        defer self.allocator.free(referred_by);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.refer, dlg.target_uri);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.dialogFromUser(dlg), self.domain, dlg.local_tag });
        try b.headerFmt("To", "<{s}>;tag={s}", .{ dlg.remote_uri, dlg.remote_tag });
        try b.header("Call-ID", dlg.call_id);
        try b.headerFmt("CSeq", "{d} REFER", .{cseq});
        try b.headerFmt("Contact", "<{s}>", .{contact});
        try b.header("Refer-To", refer_to);
        try b.header("Referred-By", referred_by);
        try b.header("Refer-Sub", "false");
        try b.header("Allow", allow_methods);
        try b.header("User-Agent", user_agent);
        if (auth) |a| try b.header("Authorization", a);
        return b.finish();
    }

    /// PRACK for a reliable provisional response (RFC 3262): `RAck` names the
    /// response's RSeq and the INVITE's CSeq.
    fn buildPrack(self: *Endpoint, invite_raw: []const u8, rseq: []const u8, resp: *const sip.Message) ![]u8 {
        var req = try sip.parse(self.allocator, invite_raw);
        defer req.deinit();
        const cs = req.getCSeq() orelse return error.InvalidMessage;

        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.prack, req.uri);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.header("From", req.get("from") orelse "");
        try b.header("To", resp.get("to") orelse "");
        try b.header("Call-ID", req.get("call-id") orelse "");
        self.prack_cseq +%= 1;
        try b.headerFmt("CSeq", "{d} PRACK", .{self.prack_cseq});
        try b.headerFmt("RAck", "{s} {d} INVITE", .{ rseq, cs.number });
        try b.header("User-Agent", user_agent);
        return b.finish();
    }

    fn sendPrack(self: *Endpoint, resp: *const sip.Message) void {
        const rseq = resp.get("rseq") orelse return;
        const invite_raw = self.last_invite_raw orelse return;
        const raw = self.buildPrack(invite_raw, rseq, resp) catch return;
        defer self.allocator.free(raw);
        self.sendRaw(raw) catch {};
    }

    fn buildAck(
        self: *Endpoint,
        call_id: []const u8,
        local_tag: []const u8,
        remote_tag: []const u8,
        remote_uri: []const u8,
        target: []const u8,
        cseq: u32,
        outbound: bool,
    ) ![]u8 {
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.ack, target);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        const from_user = if (outbound) self.cfg.callerId() else self.cfg.localNumber();
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), from_user, self.domain, local_tag });
        try b.headerFmt("To", "<{s}>;tag={s}", .{ remote_uri, remote_tag });
        try b.header("Call-ID", call_id);
        try b.headerFmt("CSeq", "{d} ACK", .{cseq});
        try b.header("User-Agent", user_agent);
        return b.finish();
    }

    fn buildBye(self: *Endpoint, dlg: *Dialog) ![]u8 {
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.bye, dlg.target_uri);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.dialogFromUser(dlg), self.domain, dlg.local_tag });
        try b.headerFmt("To", "<{s}>;tag={s}", .{ dlg.remote_uri, dlg.remote_tag });
        try b.header("Call-ID", dlg.call_id);
        try b.headerFmt("CSeq", "{d} BYE", .{dlg.local_cseq});
        try b.header("User-Agent", user_agent);
        return b.finish();
    }

    fn buildMessage(self: *Endpoint, target: []const u8, body: []const u8, cseq: u32, auth: ?[]const u8) ![]u8 {
        const branch = try sip.newBranch(self.allocator);
        defer self.allocator.free(branch);
        const call_id = try sip.newCallId(self.allocator, self.local_ip);
        defer self.allocator.free(call_id);
        const tag = try sip.newTag(self.allocator);
        defer self.allocator.free(tag);
        const contact = try self.contactUri(self.allocator);
        defer self.allocator.free(contact);

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startRequest(.message, target);
        try b.headerFmt("Via", "SIP/2.0/{s} {s}:{d};branch={s};rport", .{ self.transportName(), self.local_ip, self.sip_port, branch });
        try b.header("Max-Forwards", "70");
        try b.headerFmt("From", "\"{s}\" <sip:{s}@{s}>;tag={s}", .{ self.displayName(), self.cfg.callerId(), self.domain, tag });
        // Same identity a call presents, so a text and a call come from one
        // number even when the account registers as an extension.
        if (self.cfg.account.caller_id.len > 0) {
            try b.headerFmt("P-Asserted-Identity", "\"{s}\" <sip:{s}@{s}>", .{ self.displayName(), self.cfg.callerId(), self.domain });
        }
        try b.headerFmt("To", "<{s}>", .{target});
        try b.header("Call-ID", call_id);
        try b.headerFmt("CSeq", "{d} MESSAGE", .{cseq});
        try b.headerFmt("Contact", "<{s}>", .{contact});
        try b.header("User-Agent", user_agent);
        if (auth) |a| try b.header("Authorization", a);
        try b.body("text/plain;charset=utf-8", body);
        return b.finish();
    }

    fn buildResponse(
        self: *Endpoint,
        req_raw: []const u8,
        status: u16,
        reason: []const u8,
        content_type: ?[]const u8,
        body: ?[]const u8,
        to_tag: ?[]const u8,
        session_expires: ?u32,
    ) ![]u8 {
        var req = try sip.parse(self.allocator, req_raw);
        defer req.deinit();

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        try b.startResponse(status, reason);
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "via")) try b.header("Via", h.value);
        }
        try b.header("From", req.get("from") orelse "");
        var to_value: []const u8 = req.get("to") orelse "";
        var owned_to: ?[]u8 = null;
        defer if (owned_to) |v| self.allocator.free(v);
        if (to_tag) |tag| {
            if (sip.headerParam(to_value, "tag") == null) {
                owned_to = try std.fmt.allocPrint(self.allocator, "{s};tag={s}", .{ to_value, tag });
                to_value = owned_to.?;
            }
        }
        try b.header("To", to_value);
        try b.header("Call-ID", req.get("call-id") orelse "");
        try b.header("CSeq", req.get("cseq") orelse "");
        try b.header("User-Agent", user_agent);
        if (status == 200 and req.method == .invite) {
            const contact = try self.contactUri(self.allocator);
            defer self.allocator.free(contact);
            try b.headerFmt("Contact", "<{s}>", .{contact});
            try b.header("Allow", allow_methods);
            try b.header("Supported", "100rel, replaces, timer");
        }
        if (session_expires) |secs| {
            // RFC 4028 7.4: the answer takes over refreshing.
            try b.headerFmt("Session-Expires", "{d};refresher=uas", .{secs});
        }
        if (body) |data| {
            try b.body(content_type orelse "application/sdp", data);
            return b.finish();
        }
        return b.finish();
    }

    fn sendRaw(self: *Endpoint, raw: []const u8) !void {
        self.stream_mutex.lock();
        defer self.stream_mutex.unlock();

        if (self.stream) |s| {
            // The same Winsock contention as below: a send from another thread
            // waits while the receive loop is inside select on this socket.
            if (comptime builtin.os.tag == .windows) {
                const rx_id = self.rx_thread_id;
                if (rx_id == 0 or std.Thread.getCurrentId() != rx_id) return self.queueSignalling(raw);
            }
            s.send(raw) catch |e| {
                util.err("send failed: {s}", .{@errorName(e)});
                return e;
            };
            return;
        }
        const sock = self.sip_sock orelse return error.NotConnected;
        // On Windows a `sendto` from another thread waits while the receive
        // loop's `select` holds the socket; measured at 8 to 36 seconds under
        // load, long enough to miss every transaction deadline. The loop owns
        // the socket, so it sends what the others hand it. Requests answered
        // on that same thread are sent here, as the socket is free at that
        // point.
        if (comptime builtin.os.tag == .windows) {
            const rx_id = self.rx_thread_id;
            if (rx_id == 0 or std.Thread.getCurrentId() != rx_id) return self.queueSignalling(raw);
        }
        _ = posix.sendto(sock, raw, 0, &self.server.any, self.server.getOsSockLen()) catch |e| {
            util.err("send failed: {s}", .{@errorName(e)});
            return e;
        };
    }

    /// Hand one datagram to the receive loop. The copy is owned until the loop
    /// sends it; only Windows needs this.
    fn queueSignalling(self: *Endpoint, raw: []const u8) !void {
        const copy = try self.allocator.dupe(u8, raw);
        errdefer self.allocator.free(copy);
        self.sip_tx_mutex.lock();
        defer self.sip_tx_mutex.unlock();
        try self.sip_tx_queue.append(copy);
        self.sip_tx_waiting.store(true, .release);
    }

    /// Send what the other threads queued. Only the receive loop calls this:
    /// it is the socket's owner, so no other call can hold it.
    fn flushSignalling(self: *Endpoint) void {
        if (comptime builtin.os.tag != .windows) return;
        while (true) {
            self.sip_tx_mutex.lock();
            if (self.sip_tx_queue.items.len == 0) {
                self.sip_tx_waiting.store(false, .release);
                self.sip_tx_mutex.unlock();
                return;
            }
            const raw = self.sip_tx_queue.orderedRemove(0);
            self.sip_tx_mutex.unlock();
            defer self.allocator.free(raw);
            // Only the receive loop reaches here, so reading `stream` without
            // its mutex is safe: reconnect() runs on that same thread.
            if (self.stream) |s| {
                s.send(raw) catch {};
            } else if (self.sip_sock) |sock| {
                _ = posix.sendto(sock, raw, 0, &self.server.any, self.server.getOsSockLen()) catch {};
            }
        }
    }

    /// Send a request and wait for the final response, retransmitting like a
    /// UDP client transaction (RFC 3261 timer A/E).
    fn transact(self: *Endpoint, raw: []u8, method: sip.Method, cseq: u32, timeout_ms: u64) !sip.Message {
        defer self.allocator.free(raw);
        try self.sendRaw(raw);

        const deadline = util.monoMs() + timeout_ms;
        var resend_at = util.monoMs() + 500;
        var attempts: u8 = 1;

        while (util.monoMs() < deadline) {
            // Only the INVITE that places a call is cancelable. A re-INVITE is
            // sent while a call is up, when state is `.active`, so a hang-up
            // for the call itself cannot reach in and cancel a session
            // refresh or a hold.
            if (method == .invite and self.state == .dialing and self.cancel_dialing.swap(false, .acq_rel)) {
                self.sendCancel("call cancelled");
                return error.Cancelled;
            }
            if (self.waitResponse(method, cseq, 200)) |resp_in| {
                var resp = resp_in;
                if (resp.status < 200) {
                    util.debug("provisional {d} {s}", .{ resp.status, resp.reason });
                    // RFC 3262: a reliable 18x carries RSeq and must be
                    // acknowledged, or the peer keeps sending it again.
                    if (method == .invite and resp.get("rseq") != null) self.sendPrack(&resp);
                    resp.deinit();
                    continue;
                }
                // RFC 3261 17.1.1.3: a non-2xx final response to an INVITE
                // ends the transaction only once it has been ACKed, so the
                // ACK is sent here rather than by each caller.
                if (method == .invite and resp.status >= 300) self.ackRefused(raw, &resp);
                return resp;
            }
            if (self.stream == null and util.monoMs() >= resend_at and attempts < 6) {
                self.sendRaw(raw) catch {};
                attempts += 1;
                resend_at = util.monoMs() + @as(u64, 500) * attempts;
            }
        }
        return error.Timeout;
    }

    /// ACK a refused INVITE. Unlike the ACK after a 2xx, this one belongs to
    /// the INVITE transaction: it reuses the INVITE's Via branch and CSeq
    /// number, and takes only the To tag from the response (RFC 3261
    /// 17.1.1.3). A far end that does not get it retransmits the refusal
    /// until its timer F fires.
    fn ackRefused(self: *Endpoint, invite_raw: []const u8, resp: *const sip.Message) void {
        var invite = sip.parse(self.allocator, invite_raw) catch return;
        defer invite.deinit();
        if (!invite.is_request) return;

        var b = sip.Builder.init(self.allocator);
        defer b.deinit();
        b.startRequest(.ack, invite.uri) catch return;
        for (invite.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "To")) {
                b.header("To", resp.get("to") orelse h.value) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "CSeq")) {
                const cs = invite.getCSeq() orelse return;
                b.headerFmt("CSeq", "{d} ACK", .{cs.number}) catch return;
            } else if (std.ascii.eqlIgnoreCase(h.name, "Content-Type") or
                std.ascii.eqlIgnoreCase(h.name, "Content-Length"))
            {
                continue;
            } else {
                b.header(h.name, h.value) catch return;
            }
        }
        b.header("Content-Length", "0") catch return;
        const ack = b.finish() catch return;
        defer self.allocator.free(ack);
        self.sendRaw(ack) catch {};
    }

    fn waitResponse(self: *Endpoint, method: sip.Method, cseq: u32, timeout_ms: u64) ?sip.Message {
        const deadline = util.monoMs() + timeout_ms;
        while (true) {
            self.mutex.lock();
            var found: ?usize = null;
            var matched: ?sip.Message = null;
            for (self.responses.items, 0..) |raw, i| {
                var msg = sip.parse(self.allocator, raw) catch continue;
                if (msg.isResponseTo(method, cseq)) {
                    found = i;
                    matched = msg;
                    break;
                }
                msg.deinit();
            }
            if (found) |i| {
                const raw = self.responses.orderedRemove(i);
                self.mutex.unlock();
                self.allocator.free(raw);
                return matched;
            }
            const now = util.monoMs();
            if (now >= deadline) {
                self.mutex.unlock();
                return null;
            }
            self.cond.timedWait(&self.mutex, @as(u64, @min(deadline - now, 200)) * std.time.ns_per_ms) catch {};
            self.mutex.unlock();
        }
    }

    // --- socket thread ------------------------------------------------------

    fn rxLoop(self: *Endpoint) void {
        if (self.stream != null) {
            self.rxLoopStream();
            return;
        }
        const sock = self.sip_sock orelse return;
        var buf: [65535]u8 = undefined;
        self.rx_thread_id = std.Thread.getCurrentId();
        defer self.rx_thread_id = 0;
        while (self.running.load(.acquire)) {
            self.flushSignalling();
            const wait_ms: u32 = if (comptime builtin.os.tag == .windows)
                (if (self.sip_tx_waiting.load(.acquire)) 5 else 200)
            else
                200;
            if (!util.waitSocketReadable(sock, wait_ms)) continue;
            var src: net.Address = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
            var src_len: posix.socklen_t = src.getOsSockLen();

            const n = posix.recvfrom(sock, &buf, 0, &src.any, &src_len) catch |e| switch (e) {
                error.WouldBlock => continue,
                error.ConnectionResetByPeer, error.ConnectionRefused => continue,
                else => {
                    if (self.running.load(.acquire)) {
                        util.err("socket error: {s}", .{@errorName(e)});
                    }
                    break;
                },
            };
            if (n == 0) continue;
            self.handleDatagram(buf[0..n], src);
            self.flushSignalling();
        }
        // Threads queue their last datagram and return - an ACK for a refused
        // INVITE, or a final BYE - and the process may exit at once. The queue
        // is drained before the loop goes, or `deinit` frees what was never
        // sent. The socket is still open: `deinit` closes it after the join.
        self.flushSignalling();
    }

    fn rxLoopStream(self: *Endpoint) void {
        self.rx_thread_id = std.Thread.getCurrentId();
        defer self.rx_thread_id = 0;
        // Every way out of this loop - a lost connection, a failed reconnect,
        // or `deinit` clearing `running` - drains what other threads queued
        // instead of writing it, while the stream is still open. The UDP loop
        // has done this since the ACK for a refused INVITE could be freed
        // unsent; this one was missing it, so the same ACK was dropped over
        // TCP/TLS when the caller exited first, which is what the runner's
        // `refused` check caught while it passed here.
        defer self.flushSignalling();
        while (self.running.load(.acquire)) {
            // Signalling from other threads is queued rather than written
            // there: a concurrent select on this socket stalls a send for
            // seconds on Windows.
            self.flushSignalling();
            if (self.streamIdle()) {
                self.connectionLost("no reply to keepalives");
                if (!self.reconnect()) return;
                continue;
            }

            const data = self.stream.?.receive(200) catch |e| {
                if (!self.running.load(.acquire)) return;
                self.connectionLost(@errorName(e));
                if (!self.reconnect()) return;
                continue;
            };
            if (data) |d| {
                self.last_rx_ms = util.monoMs();
                self.handleDatagram(d, self.server);
            }
        }
    }

    /// A TCP/TLS connection can look open while the peer is long gone; treat
    /// a few missed keepalive intervals as a dead connection.
    fn streamIdle(self: *Endpoint) bool {
        if (self.cfg.server.keepalive_secs == 0) return false;
        const limit = @max(@as(u64, self.cfg.server.keepalive_secs) * 3000, 30_000);
        return util.monoMs() - self.last_rx_ms > limit;
    }

    fn connectionLost(self: *Endpoint, reason: []const u8) void {
        util.warn("signalling connection lost ({s}); reconnecting", .{reason});
        self.registered.store(false, .release);
        const message = std.fmt.allocPrint(self.allocator, "signalling connection lost ({s})", .{reason}) catch return;
        self.pushEvent(.{ .socket_error = message });
    }

    /// Re-establish a dropped TCP/TLS signalling connection. Runs on the RX
    /// thread; re-registration is left to pump() on the calling thread, which
    /// avoids waiting for responses this thread has to deliver.
    fn reconnect(self: *Endpoint) bool {
        if (self.transport_kind == .udp) return false;

        var delay_ms: u64 = 500;
        while (self.running.load(.acquire)) {
            if (!self.sleepWhileRunning(delay_ms)) return false;

            const fresh = transport.Stream.connect(
                self.allocator,
                self.transport_kind,
                self.cfg.signallingTarget().host,
                self.server,
                self.cfg.server.tls_verify,
            ) catch |e| {
                util.warn("reconnect failed: {s}; retrying", .{@errorName(e)});
                delay_ms = @min(delay_ms * 2, 30_000);
                continue;
            };

            self.stream_mutex.lock();
            const old = self.stream;
            self.stream = fresh;
            self.sip_port = fresh.localPort();
            if (old) |o| o.deinit();
            self.stream_mutex.unlock();

            self.last_rx_ms = util.monoMs();
            self.registered.store(false, .release);
            // The call, if any, kept its RTP socket and session through the
            // drop; pump() re-registers and then re-anchors the dialog.
            self.reanchor.store(true, .release);
            self.next_register_at = if (self.cfg.server.register) util.monoMs() else 0;
            self.next_keepalive_at = util.monoMs() + @as(u64, self.cfg.server.keepalive_secs) * 1000;
            util.info("signalling reconnected ({s} {s}:{d})", .{ self.transport_kind.name(), self.local_ip, self.sip_port });
            return true;
        }
        return false;
    }

    fn sleepWhileRunning(self: *Endpoint, ms: u64) bool {
        var left = ms;
        while (left > 0) {
            if (!self.running.load(.acquire)) return false;
            const step: u64 = @min(left, 100);
            std.Thread.sleep(step * std.time.ns_per_ms);
            left -= step;
        }
        return self.running.load(.acquire);
    }

    fn transportName(self: *Endpoint) []const u8 {
        return self.transport_kind.name();
    }

    fn handleDatagram(self: *Endpoint, data: []const u8, src: net.Address) void {
        if (!looksLikeSip(data)) return;

        var msg = sip.parse(self.allocator, data) catch return;
        defer msg.deinit();

        if (!msg.is_request) {
            const copy = self.allocator.dupe(u8, data) catch return;
            self.mutex.lock();
            // A response nobody waits for (the 200 to a PRACK, say) would
            // stay here for the rest of the call; keep the queue bounded.
            while (self.responses.items.len >= 64) {
                const old = self.responses.orderedRemove(0);
                self.allocator.free(old);
            }
            self.responses.append(copy) catch {
                self.mutex.unlock();
                self.allocator.free(copy);
                return;
            };
            self.cond.signal();
            self.mutex.unlock();
            return;
        }

        switch (msg.method) {
            .invite => self.handleInvite(data, src, &msg),
            .ack => {},
            .bye => {
                self.respondSimple(&msg, 200, "OK");
                const call_id = msg.get("call-id") orelse "";
                // Two dialogs can be up at once: end the one the BYE belongs
                // to and leave the other alone.
                if (self.dialog != null and std.mem.eql(u8, self.dialog.?.call_id, call_id)) {
                    self.pushEvent(.remote_bye);
                } else if (self.parked != null and std.mem.eql(u8, self.parked.?.dialog.call_id, call_id)) {
                    self.pushEvent(.remote_bye_parked);
                } else {
                    util.debug("BYE for an unknown dialog", .{});
                }
            },
            .cancel => self.handleCancel(&msg),
            .options => self.respondSimple(&msg, 200, "OK"),
            .message => {
                self.respondSimple(&msg, 200, "OK");
                const from_uri = self.allocator.dupe(u8, sip.Message.addressUri(&msg, "from") orelse "") catch return;
                errdefer self.allocator.free(from_uri);
                const from_user = self.allocator.dupe(u8, sip.Message.addressUser(&msg, "from") orelse "") catch return;
                errdefer self.allocator.free(from_user);
                const body_copy = self.allocator.dupe(u8, msg.body) catch return;
                self.pushEvent(.{ .incoming_message = .{
                    .from_uri = from_uri,
                    .from_user = from_user,
                    .body = body_copy,
                } });
            },
            .info => self.respondSimple(&msg, 200, "OK"),
            else => self.respondSimple(&msg, 501, "Not Implemented"),
        }
    }

    /// The live dialog an in-dialog INVITE belongs to: same Call-ID and a To
    /// tag equal to ours. Either the active call or the one parked behind it
    /// can be addressed; anything else is a new call.
    const ReinviteTarget = struct { dialog: *Dialog, session: *Session };

    fn reinviteTarget(self: *Endpoint, msg: *sip.Message) ?ReinviteTarget {
        const call_id = msg.get("call-id") orelse return null;
        const to_tag = sip.headerParam(msg.get("to") orelse "", "tag") orelse return null;
        if (self.dialog) |*d| {
            if (self.session) |s| {
                if (dialogClaimed(d, call_id, to_tag)) return .{ .dialog = d, .session = s };
            }
        }
        if (self.parked) |*p| {
            if (dialogClaimed(&p.dialog, call_id, to_tag)) return .{ .dialog = &p.dialog, .session = p.session };
        }
        return null;
    }

    /// Answer a re-INVITE inside a call that is already up. The far end may
    /// hold or resume us, or move its media address; the call's codec is
    /// settled, so an offer that drops it is refused rather than tearing the
    /// media threads down and rebuilding them mid-call.
    fn handleReinvite(self: *Endpoint, raw: []const u8, msg: *sip.Message, target: ReinviteTarget) void {
        const dlg = target.dialog;
        const session = target.session;

        // Our own re-INVITE is still in flight: the two offers would cross, so
        // hold the peer off with 491 and let it retry (RFC 3261 14.1).
        if (self.reinvite_pending.load(.acquire)) {
            self.respondSimple(msg, 491, "Request Pending");
            util.info("re-INVITE refused as glare (ours is pending)", .{});
            return;
        }

        var offer = sdp.parse(self.allocator, msg.body) catch {
            self.respondSimple(msg, 488, "Not Acceptable Here");
            return;
        };
        defer sdp.deinitSession(self.allocator, &offer);

        if (!offerKeepsCodec(offer, session.kind)) {
            self.respondSimple(msg, 488, "Not Acceptable Here");
            util.info("re-INVITE refused: offer drops the call's codec", .{});
            return;
        }
        const theirs = offer.audio.?;

        const negotiated = (session.sdpAnswer(self.allocator, offer) catch null) orelse {
            self.respondSimple(msg, 488, "Not Acceptable Here");
            return;
        };
        defer self.allocator.free(negotiated.sdp);

        // Echo a running session timer and take over refreshing, the same way
        // answering a call does.
        const timer: ?u32 = if (sessionTimerInfo(msg)) |t| t.secs else null;
        const resp = self.buildResponse(raw, 200, "OK", "application/sdp", negotiated.sdp, null, timer) catch return;
        defer self.allocator.free(resp);
        self.sendRaw(resp) catch {};
        if (timer) |secs| self.armSessionTimer(secs, true);

        if (offer.connection_ip) |ip|
            session.retarget(ip, theirs.port, if (offer.video) |v| v.port else null);

        // A peer that offers sendonly/inactive has stopped hearing us; a
        // sendrecv offer resumes the call.
        const held = theirs.direction != .sendrecv;
        session.setHeld(held);

        // RFC 3261 12.2.1.2: the Contact header is the new remote target.
        if (sip.Message.addressUri(msg, "contact")) |contact| {
            if (!std.mem.eql(u8, contact, dlg.target_uri)) {
                const copy = self.allocator.dupe(u8, contact) catch return;
                self.allocator.free(dlg.target_uri);
                dlg.target_uri = copy;
            }
        }

        util.info("re-INVITE accepted: {s}", .{if (held) "call on hold" else "call resumed"});
    }

    fn handleInvite(self: *Endpoint, raw: []const u8, src: net.Address, msg: *sip.Message) void {
        if (self.reinviteTarget(msg)) |target| {
            self.handleReinvite(raw, msg, target);
            return;
        }
        const call_id = msg.get("call-id") orelse "";

        self.mutex.lock();
        const is_retransmission = self.pending_invite != null and
            self.pending_call_id != null and
            std.mem.eql(u8, self.pending_call_id.?, call_id);
        // One call up may have exactly one more ringing behind it (call
        // waiting); with both slots taken a third caller gets 486.
        const busy = !is_retransmission and switch (self.state) {
            .idle => false,
            .active => self.parked != null or self.pending_invite != null,
            else => true,
        };
        self.mutex.unlock();

        if (is_retransmission) {
            // The caller retransmitted the same INVITE: repeat 180, don't reject.
            self.respondSimple(msg, 180, "Ringing");
            return;
        }
        if (busy) {
            // A re-INVITE inside an existing dialog (e.g. hold) is a media
            // change we don't support; a new INVITE means we're simply busy.
            const in_dialog = sip.headerParam(msg.get("to") orelse "", "tag") != null;
            if (in_dialog) {
                self.respondSimple(msg, 488, "Not Acceptable Here");
            } else {
                self.respondSimple(msg, 486, "Busy Here");
            }
            return;
        }

        var offer = sdp.parse(self.allocator, msg.body) catch {
            self.respondSimple(msg, 488, "Not Acceptable Here");
            return;
        };
        defer sdp.deinitSession(self.allocator, &offer);

        const audio_kind: codec.Kind = blk: {
            if (offer.audio) |a| {
                for ([_]codec.Kind{ config.codecKind(self.cfg), .pcmu, .pcma }) |want| {
                    if (checkKind(want)) |k| {
                        if (a.hasKind(k)) break :blk k;
                    }
                }
            }
            self.respondSimple(msg, 488, "Not Acceptable Here");
            return;
        };

        // 100 Trying + 180 Ringing are sent before the user decides.
        self.respondSimple(msg, 100, "Trying");
        self.respondSimple(msg, 180, "Ringing");

        const from_uri = sip.Message.addressUri(msg, "from") orelse "";
        const from_user = sip.Message.addressUser(msg, "from") orelse from_uri;
        const display = displayPart(msg.get("from") orelse "");

        const remote_ip = if (offer.connection_ip) |ip|
            self.allocator.dupe(u8, ip) catch return
        else
            ipv4String(self.allocator, src) catch return;
        const remote_port: u16 = if (offer.audio) |a| a.port else 0;

        self.mutex.lock();
        // A second caller rings while the active call keeps the line: the
        // state only changes for a first call.
        const waiting = self.state == .active;
        if (self.pending_invite) |old| self.allocator.free(old);
        if (self.pending_call_id) |old| self.allocator.free(old);
        self.pending_invite = self.allocator.dupe(u8, raw) catch null;
        self.pending_call_id = self.allocator.dupe(u8, call_id) catch null;
        const stored = self.pending_invite != null;
        self.mutex.unlock();
        if (!stored) {
            self.respondSimple(msg, 500, "Server Internal Error");
            return;
        }

        if (!waiting) {
            self.state = .ringing_in;
            self.startRingtone();
        }
        self.pushEvent(.{ .incoming_call = .{
            .raw_invite = self.allocator.dupe(u8, raw) catch return,
            .from_uri = self.allocator.dupe(u8, from_uri) catch return,
            .from_user = self.allocator.dupe(u8, from_user) catch return,
            .display = self.allocator.dupe(u8, display) catch return,
            .remote_ip = remote_ip,
            .remote_port = remote_port,
            .audio_kind = audio_kind,
        } });
    }

    fn handleCancel(self: *Endpoint, msg: *sip.Message) void {
        self.respondSimple(msg, 200, "OK");
        const call_id = msg.get("call-id") orelse "";

        self.mutex.lock();
        var copy: ?[]u8 = null;
        if (self.pending_invite != null and self.pending_call_id != null and
            std.mem.eql(u8, self.pending_call_id.?, call_id))
        {
            copy = self.allocator.dupe(u8, self.pending_invite.?) catch null;
        }
        self.mutex.unlock();

        if (copy) |raw| {
            const resp = self.buildResponse(raw, 487, "Request Terminated", null, null, null, null) catch null;
            if (resp) |r| {
                defer self.allocator.free(r);
                self.sendRaw(r) catch {};
            }
            self.allocator.free(raw);
            self.clearPendingInvite();
            util.info("incoming call cancelled by caller", .{});
            // A cancelled waiting call leaves the active call alone; only a
            // cancelled first call ends the line.
            if (self.dialog == null) {
                self.state = .idle;
                self.pushEvent(.remote_cancel);
            }
        }
    }

    fn respondSimple(self: *Endpoint, msg: *sip.Message, status: u16, reason: []const u8) void {
        // Rebuild from the original datagram; sip.Message keeps it in `raw`.
        const resp = self.buildResponse(msg.raw, status, reason, null, null, null, null) catch return;
        defer self.allocator.free(resp);
        self.sendRaw(resp) catch {};
    }
};

// --- helpers ----------------------------------------------------------------

/// Whether an in-dialog request addresses DLG: the Call-ID matches and its To
/// tag is the one we put on the dialog.
fn dialogClaimed(dlg: *const Dialog, call_id: []const u8, to_tag: []const u8) bool {
    return std.mem.eql(u8, dlg.call_id, call_id) and std.mem.eql(u8, dlg.local_tag, to_tag);
}

/// A re-offer can move the media address or change direction, but the call's
/// codec is already built into its media threads: an offer without it is
/// refused instead of being renegotiated mid-call.
fn offerKeepsCodec(offer: sdp.Session, kind: codec.Kind) bool {
    const stream = offer.audio orelse return false;
    return stream.hasKind(kind);
}

/// RFC 4028 `Session-Expires` (the compact form is `x`) on a request or
/// response. `we_refresh` reads the `refresher` parameter as seen from the
/// original INVITE: `uac` means the caller, which is us after `placeCall`.
const TimerInfo = struct { secs: u32, we_refresh: bool };

fn sessionTimerInfo(msg: *const sip.Message) ?TimerInfo {
    const value = msg.get("session-expires") orelse msg.get("x") orelse return null;
    var it = std.mem.splitScalar(u8, value, ';');
    const first = std.mem.trim(u8, it.next() orelse return null, " \t");
    const secs = std.fmt.parseInt(u32, first, 10) catch return null;
    if (secs == 0) return null;

    // RFC 4028 4: without the parameter the caller refreshes.
    var we_refresh = true;
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "refresher")) continue;
        const who = std.mem.trim(u8, trimmed[eq + 1 ..], " \t\"");
        we_refresh = std.ascii.eqlIgnoreCase(who, "uac");
    }
    return .{ .secs = secs, .we_refresh = we_refresh };
}

/// RFC 4028 `Min-SE` from a 422 Session Interval Too Small.
fn sessionMinSe(msg: *const sip.Message) ?u32 {
    const value = msg.get("min-se") orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t");
    const secs = std.fmt.parseInt(u32, trimmed, 10) catch return null;
    if (secs == 0) return null;
    return secs;
}

fn looksLikeSip(data: []const u8) bool {
    if (std.mem.startsWith(u8, data, "SIP/2.0")) return true;
    const methods = [_][]const u8{
        "INVITE ", "ACK ", "BYE ", "CANCEL ", "REGISTER ", "OPTIONS ", "MESSAGE ", "INFO ", "NOTIFY ", "PRACK ", "UPDATE ", "REFER ",
    };
    for (methods) |m| {
        if (std.mem.startsWith(u8, data, m)) return true;
    }
    return false;
}

fn displayPart(from_value: []const u8) []const u8 {
    const quote_open = std.mem.indexOfScalar(u8, from_value, '"') orelse return "";
    const rest = from_value[quote_open + 1 ..];
    const quote_close = std.mem.indexOfScalar(u8, rest, '"') orelse return "";
    return rest[0..quote_close];
}

fn remote_uriOf(msg: *sip.Message) ?[]const u8 {
    return sip.Message.addressUri(msg, "to");
}

fn ipv4String(allocator: std.mem.Allocator, addr: net.Address) ![]u8 {
    const bytes = std.mem.asBytes(&addr.in.sa.addr);
    return std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] });
}

pub fn resolveAddress(allocator: std.mem.Allocator, host: []const u8, port: u16) !net.Address {
    if (net.Address.parseIp(host, port)) |addr| return addr else |_| {}

    var list = try net.getAddressList(allocator, host, port);
    defer list.deinit();

    for (list.addrs) |addr| {
        if (addr.any.family == posix.AF.INET) return addr;
    }
    if (list.addrs.len > 0) return list.addrs[0];
    return error.UnknownHost;
}

fn detectLocalIp(allocator: std.mem.Allocator, server: net.Address) ![]u8 {
    const sock = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
    defer posix.close(sock);

    posix.connect(sock, &server.any, server.getOsSockLen()) catch return error.NetworkUnreachable;

    var bound = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
    var len: posix.socklen_t = bound.getOsSockLen();
    try posix.getsockname(sock, &bound.any, &len);
    return ipv4String(allocator, bound);
}

test "sip detection heuristic" {
    try std.testing.expect(looksLikeSip("SIP/2.0 200 OK\r\n"));
    try std.testing.expect(looksLikeSip("INVITE sip:a@b SIP/2.0\r\n"));
    try std.testing.expect(!looksLikeSip("\x80\x00\x01\x02"));
    try std.testing.expect(!looksLikeSip("hello"));
}

test "display name extraction" {
    try std.testing.expectEqualStrings("Alice", displayPart("\"Alice\" <sip:alice@example.com>;tag=1"));
    try std.testing.expectEqualStrings("", displayPart("<sip:alice@example.com>"));
}

test "session timer headers" {
    const raw =
        "SIP/2.0 200 OK\r\n" ++
        "Session-Expires: 600;refresher=uac\r\n" ++
        "Content-Length: 0\r\n\r\n";
    var msg = try sip.parse(std.testing.allocator, raw);
    defer msg.deinit();
    const timer = sessionTimerInfo(&msg).?;
    try std.testing.expectEqual(@as(u32, 600), timer.secs);
    try std.testing.expect(timer.we_refresh);

    const uas =
        "SIP/2.0 200 OK\r\n" ++
        "Session-Expires: 900;refresher=uas\r\n" ++
        "Min-SE: 1800\r\n" ++
        "Content-Length: 0\r\n\r\n";
    var msg2 = try sip.parse(std.testing.allocator, uas);
    defer msg2.deinit();
    const timer2 = sessionTimerInfo(&msg2).?;
    try std.testing.expectEqual(@as(u32, 900), timer2.secs);
    try std.testing.expect(!timer2.we_refresh);
    try std.testing.expectEqual(@as(?u32, 1800), sessionMinSe(&msg2));

    // No header at all: the server does not know session timers.
    const plain = "SIP/2.0 200 OK\r\nContent-Length: 0\r\n\r\n";
    var msg3 = try sip.parse(std.testing.allocator, plain);
    defer msg3.deinit();
    try std.testing.expect(sessionTimerInfo(&msg3) == null);
    try std.testing.expect(sessionMinSe(&msg3) == null);
}

test "an in-dialog INVITE is claimed by call-id and our To tag" {
    var dlg: Dialog = undefined;
    dlg.call_id = @constCast("abc123");
    dlg.local_tag = @constCast("ourtag");

    try std.testing.expect(dialogClaimed(&dlg, "abc123", "ourtag"));
    // A new INVITE (no To tag, different Call-ID) is not this dialog.
    try std.testing.expect(!dialogClaimed(&dlg, "other", "ourtag"));
    try std.testing.expect(!dialogClaimed(&dlg, "abc123", "theirtag"));
}

test "a re-offer must keep the call's codec" {
    const allocator = std.testing.allocator;
    const sdp_text =
        "v=0\r\n" ++
        "o=- 1 1 IN IP4 127.0.0.1\r\n" ++
        "s=test\r\n" ++
        "c=IN IP4 127.0.0.1\r\n" ++
        "t=0 0\r\n" ++
        "m=audio 4000 RTP/AVP 0\r\n" ++
        "a=rtpmap:0 PCMU/8000\r\n" ++
        "a=sendonly\r\n";
    var offer = try sdp.parse(allocator, sdp_text);
    defer sdp.deinitSession(allocator, &offer);

    try std.testing.expect(offerKeepsCodec(offer, .pcmu));
    try std.testing.expect(!offerKeepsCodec(offer, .opus));

    var no_audio = try sdp.parse(allocator, "v=0\r\n" ++
        "o=- 1 1 IN IP4 127.0.0.1\r\n" ++
        "s=test\r\n" ++
        "t=0 0\r\n");
    defer sdp.deinitSession(allocator, &no_audio);
    try std.testing.expect(!offerKeepsCodec(no_audio, .pcmu));
}

test "address helpers" {
    const addr = try resolveAddress(std.testing.allocator, "127.0.0.1", 5060);
    const s = try ipv4String(std.testing.allocator, addr);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("127.0.0.1", s);
    try std.testing.expectEqual(@as(u16, 5060), addr.getPort());
}
