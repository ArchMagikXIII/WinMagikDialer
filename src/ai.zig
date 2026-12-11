//! AI call summaries and transcription.
//!
//! Works with any OpenAI-compatible endpoint: `/audio/transcriptions` for
//! speech-to-text and `/chat/completions` for the summary.

const std = @import("std");
const builtin = @import("builtin");
const audio = @import("audio.zig");
const config = @import("config.zig");
const http = @import("http.zig");
const util = @import("util.zig");

pub const Error = error{
    Disabled,
    MissingApiKey,
    ApiError,
    UnexpectedResponse,
    TranscribeFailed,
    OutOfMemory,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    cfg: *const config.Config,

    pub fn init(allocator: std.mem.Allocator, cfg: *const config.Config) Client {
        return .{ .allocator = allocator, .cfg = cfg };
    }

    /// True when the chat side (summaries) is configured. A local transcriber
    /// needs no key, so this is not the same question as `canTranscribe`.
    pub fn available(self: *const Client) bool {
        return self.cfg.ai.enabled and self.cfg.ai.api_key.len > 0;
    }

    /// True when call audio can be turned into text: either a local command is
    /// set, or there is an API key for `/audio/transcriptions`.
    pub fn canTranscribe(self: *const Client) bool {
        if (!self.cfg.ai.enabled) return false;
        return self.cfg.ai.transcribe_cmd.len > 0 or self.cfg.ai.api_key.len > 0;
    }

    fn endpoint(self: *const Client, suffix: []const u8) ![]u8 {
        const base = std.mem.trimRight(u8, self.cfg.ai.base_url, "/");
        return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ base, suffix });
    }

    /// Transcribe a call recording. Calls are recorded as stereo, the local
    /// side on the left and the peer on the right, so each side is transcribed
    /// on its own and the text can say who spoke. A side that never rose above
    /// the silence floor is skipped, and a call with one voice in it is not
    /// labelled at all; a mono file (an older recording) goes through in one
    /// piece. With `ai.split_turns` each side is cut at its own silences instead,
    /// so the labels alternate by turn rather than printing one block per side.
    pub fn transcribeWav(self: *Client, wav_path: []const u8) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (!self.canTranscribe()) return Error.MissingApiKey;

        if (try self.transcribeStereo(wav_path)) |text| return text;
        return self.transcribeFile(wav_path);
    }

    /// Below this peak a side of the call counts as silence, in 16-bit units
    /// (about -42 dBFS): a telephone line hums well under it, speech is far
    /// above.
    const silence_floor: i32 = 256;

    /// With `ai.split_turns`, a turn ends after this much silence on its side
    /// and one shorter than `turn_min_ms` is a click rather than a word.
    const turn_gap_ms: u32 = 350;
    const turn_min_ms: u32 = 250;

    /// Transcribe each side of a stereo recording separately, labelled as `Me`
    /// and `Peer` when both sides spoke. Null when the file is not stereo.
    fn transcribeStereo(self: *Client, wav_path: []const u8) !?[]u8 {
        const allocator = self.allocator;
        const me_path = try std.fmt.allocPrint(allocator, "{s}.me.wav", .{wav_path});
        defer allocator.free(me_path);
        const peer_path = try std.fmt.allocPrint(allocator, "{s}.peer.wav", .{wav_path});
        defer allocator.free(peer_path);

        const peaks = audio.splitStereo(allocator, wav_path, me_path, peer_path) catch |e| {
            if (e != error.FileNotFound) {
                util.warn("cannot split {s} into its two sides: {s}", .{ wav_path, @errorName(e) });
            }
            return null;
        } orelse return null;
        defer {
            // The copies are scratch, and so is anything a transcriber left
            // beside them: `whisper-cli -oj` writes `<input>.json`.
            for ([_][]const u8{ me_path, peer_path }) |path| {
                std.fs.cwd().deleteFile(path) catch {};
                if (std.fmt.allocPrint(allocator, "{s}.json", .{path})) |json_path| {
                    std.fs.cwd().deleteFile(json_path) catch {};
                    allocator.free(json_path);
                } else |_| {}
            }
        }

        const heard_me = peaks.left > silence_floor;
        const heard_peer = peaks.right > silence_floor;
        if (!heard_me and !heard_peer) return try allocator.dupe(u8, "");

        // Both sides holding the same audio means the labels would lie about
        // who said what, which is worth a line even though the call goes on.
        if (peaks.mirror and heard_me and heard_peer) {
            util.warn("both sides of {s} carry the same audio: check audio.capture_device, " ++
                "and use headphones if the speaker is open - 'Me' and 'Peer' may be the same voice", .{wav_path});
        }

        const labelled = heard_me and heard_peer;
        var out = std.ArrayList(u8).init(allocator);
        errdefer out.deinit();
        // Opt-in: one block per side cannot show the back and forth, so with
        // `ai.split_turns` each utterance is cut out and transcribed on its
        // own, in the order it was spoken. Each turn is a model run, which is
        // why this is off unless asked for.
        if (labelled and self.cfg.ai.split_turns) {
            if (try self.transcribeTurns(wav_path)) |text| {
                defer self.allocator.free(text);
                if (text.len > 0) {
                    try out.appendSlice(text);
                    try appendTalkTime(&out, peaks);
                    return try out.toOwnedSlice();
                }
            }
        }
        // A call that opens with the far end ("hello?") should read that way;
        // a margin keeps room noise from deciding who started it.
        if (labelled and peerSpokeFirst(peaks)) {
            try self.appendSide(&out, "Peer", peer_path);
            try self.appendSide(&out, "Me", me_path);
        } else {
            if (heard_me) try self.appendSide(&out, if (labelled) "Me" else null, me_path);
            if (heard_peer) try self.appendSide(&out, if (labelled) "Peer" else null, peer_path);
        }
        if (labelled) try appendTalkTime(&out, peaks);
        return try out.toOwnedSlice();
    }

    /// Cut the recording into turns and transcribe each one, so the lines
    /// alternate the way the call did. Null when the file cannot be cut into a
    /// sensible number of turns (not stereo, no speech, or more than
    /// `audio.max_turns`); the caller then prints one block per side.
    fn transcribeTurns(self: *Client, wav_path: []const u8) !?[]u8 {
        const prefix = try std.fmt.allocPrint(self.allocator, "{s}.turn", .{wav_path});
        defer self.allocator.free(prefix);

        const turns = audio.splitTurns(self.allocator, wav_path, prefix, turn_gap_ms, turn_min_ms) catch |e| {
            util.warn("cannot cut {s} into turns: {s}", .{ wav_path, @errorName(e) });
            return null;
        } orelse return null;
        defer {
            // The turn files are scratch, and deinit deletes each one.
            for (turns) |t| t.deinit(self.allocator);
            self.allocator.free(turns);
        }

        var out = std.ArrayList(u8).init(self.allocator);
        errdefer out.deinit();
        for (turns) |t| {
            try self.appendSide(&out, if (t.side == .me) "Me" else "Peer", t.path);
        }
        return try out.toOwnedSlice();
    }

    fn appendSide(self: *Client, out: *std.ArrayList(u8), label: ?[]const u8, path: []const u8) !void {
        const text = try self.transcribeFile(path);
        defer self.allocator.free(text);
        if (text.len == 0) return;
        if (out.items.len > 0) try out.appendSlice("\n\n");
        if (label) |l| try out.writer().print("{s}: ", .{l});
        try out.appendSlice(text);
    }

    /// One file through the configured transcriber: the local command, or the
    /// API's speech-to-text model.
    fn transcribeFile(self: *Client, wav_path: []const u8) ![]u8 {
        if (self.cfg.ai.transcribe_cmd.len > 0) return self.transcribeLocal(wav_path);
        if (self.cfg.ai.api_key.len == 0) return Error.MissingApiKey;

        const wav = util.readFileAlloc(self.allocator, wav_path, 64 << 20) catch |e| {
            util.err("cannot read recording {s}: {s}", .{ wav_path, @errorName(e) });
            return e;
        };
        defer self.allocator.free(wav);

        const boundary = try std.fmt.allocPrint(self.allocator, "----voipdialer{s}", .{try randHex(self.allocator, 8)});
        defer self.allocator.free(boundary);

        const parts = [_]http.Part{
            .{ .name = "model", .value = self.cfg.ai.transcribe_model },
            .{ .name = "language", .value = self.cfg.ai.language },
            .{ .name = "response_format", .value = "json" },
        };
        const body = try http.buildMultipart(self.allocator, boundary, &parts, "file", "call.wav", "audio/wav", wav);
        defer self.allocator.free(body);

        const url = try self.endpoint("/audio/transcriptions");
        defer self.allocator.free(url);

        var resp = try http.postMultipart(self.allocator, url, self.cfg.ai.api_key, boundary, body);
        defer resp.deinit(self.allocator);

        if (!resp.ok()) return apiFailure(self.allocator, "transcription", resp);

        const text = try extractTextField(self.allocator, resp.body, "text");
        return text;
    }

    /// Run `ai.transcribe_cmd` and take its stdout as the transcript. Keeping
    /// the model behind a process is what lets a build with no C libraries and
    /// no network still transcribe a call.
    fn transcribeLocal(self: *Client, wav_path: []const u8) ![]u8 {
        var args = try commandArgs(self.allocator, self.cfg.ai.transcribe_cmd, wav_path, self.cfg.ai.language);
        defer freeArgs(self.allocator, &args);
        if (args.items.len == 0) return Error.TranscribeFailed;

        const limit_s = self.cfg.ai.transcribe_timeout_secs;
        const result = runCommand(self.allocator, args.items, limit_s) catch |e| {
            util.err("cannot run '{s}': {s}", .{ args.items[0], @errorName(e) });
            return Error.TranscribeFailed;
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);

        if (result.timed_out) {
            util.err("transcriber '{s}' was stopped after {d}s (ai.transcribe_timeout_secs)", .{ args.items[0], limit_s });
            return Error.TranscribeFailed;
        }

        const ok = switch (result.term) {
            .Exited => |code| code == 0,
            else => false,
        };
        if (!ok) {
            const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
            util.err("transcriber '{s}' failed{s}{s}", .{
                args.items[0],
                if (stderr.len > 0) ": " else "",
                stderr[0..@min(stderr.len, 300)],
            });
            return Error.TranscribeFailed;
        }

        return self.allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
    }

    /// Summarise a call transcript.
    pub fn summarizeTranscript(self: *Client, transcript: []const u8, peer: []const u8, duration_s: u32) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (self.cfg.ai.api_key.len == 0) return Error.MissingApiKey;

        const user_prompt = try std.fmt.allocPrint(self.allocator,
            \\Call with: {s}
            \\Duration: {d} seconds
            \\
            \\Transcript:
            \\{s}
        , .{ peer, duration_s, transcript });
        defer self.allocator.free(user_prompt);

        return self.chat(
            "You are a concise call assistant. Summarise the call in 3-6 short bullet points: " ++
                "what was discussed, any decisions, and any follow-up actions. " ++
                "If the transcript is mostly noise or too short, say so plainly. " ++
                "Use plain text, no markdown headers.",
            user_prompt,
        );
    }

    /// Summarise an SMS conversation with one peer.
    pub fn summarizeConversation(self: *Client, peer: []const u8, transcript: []const u8) ![]u8 {
        if (!self.cfg.ai.enabled) return Error.Disabled;
        if (self.cfg.ai.api_key.len == 0) return Error.MissingApiKey;

        const user_prompt = try std.fmt.allocPrint(self.allocator,
            \\Conversation with: {s}
            \\
            \\{s}
        , .{ peer, transcript });
        defer self.allocator.free(user_prompt);

        return self.chat(
            "You summarise text message threads. Give a short recap of what the other person " ++
                "wants, any open questions, and suggested next steps. Plain text, no markdown.",
            user_prompt,
        );
    }

    fn chat(self: *Client, system_prompt: []const u8, user_prompt: []const u8) ![]u8 {
        const Message = struct { role: []const u8, content: []const u8 };
        const Request = struct {
            model: []const u8,
            messages: []const Message,
            temperature: f32,
            max_tokens: u32,
        };

        const messages = [_]Message{
            .{ .role = "system", .content = system_prompt },
            .{ .role = "user", .content = user_prompt },
        };
        const request = Request{
            .model = self.cfg.ai.model,
            .messages = &messages,
            .temperature = 0.2,
            .max_tokens = self.cfg.ai.max_tokens,
        };

        var body = std.ArrayList(u8).init(self.allocator);
        defer body.deinit();
        try std.json.stringify(request, .{}, body.writer());

        const url = try self.endpoint("/chat/completions");
        defer self.allocator.free(url);

        var resp = try http.postJson(self.allocator, url, self.cfg.ai.api_key, body.items);
        defer resp.deinit(self.allocator);

        if (!resp.ok()) return apiFailure(self.allocator, "summary", resp);
        return extractChatContent(self.allocator, resp.body);
    }
};

fn randHex(allocator: std.mem.Allocator, bytes: usize) ![]u8 {
    return util.randomHex(allocator, bytes);
}

/// How much earlier the far end has to start speaking before it reads as the
/// side that opened the call. Speech is measured in 20 ms blocks, so this is a
/// couple of them plus room for noise.
const first_speaker_margin_ms: u32 = 300;

/// True when the peer clearly spoke first, which is what an answered call
/// sounds like. A side that never spoke answers false.
fn peerSpokeFirst(peaks: audio.ChannelPeaks) bool {
    const me = peaks.left_speech.first_ms orelse return false;
    const peer = peaks.right_speech.first_ms orelse return false;
    if (peer >= me) return false;
    return me - peer >= first_speaker_margin_ms;
}

/// Close a labelled transcript with how long each side spoke, so a summary can
/// weigh who dominated the call without counting words.
fn appendTalkTime(out: *std.ArrayList(u8), peaks: audio.ChannelPeaks) !void {
    var me_buf: [16]u8 = undefined;
    var peer_buf: [16]u8 = undefined;
    try out.writer().print("\n\nTalk time: Me {s}, Peer {s}", .{
        formatDuration(&me_buf, peaks.left_speech.voiced_ms),
        formatDuration(&peer_buf, peaks.right_speech.voiced_ms),
    });
}

/// The numbers `appendTalkTime` wrote, without the label: `Me 12s, Peer 9s`.
/// Null when the stored transcript has no such line, which is what a remote
/// transcriber or a mono recording leaves behind. `calls` prints it rather than
/// widening the call record for two numbers it already has.
pub fn transcriptTalkTime(transcript: []const u8) ?[]const u8 {
    const prefix = "Talk time: ";
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, transcript, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, prefix)) found = trimmed[prefix.len..];
    }
    return found;
}

/// How many turns a labelled transcript holds, counted from its `Me:`/`Peer:`
/// blocks: a block-per-side transcript has two, and `ai.split_turns` one per
/// utterance, which is also the number of times the transcriber ran. Null when
/// the transcript carries no labels at all (mono audio, or plain text from a
/// remote transcriber).
pub fn transcriptTurns(transcript: []const u8) ?usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, transcript, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "Me: ") or std.mem.startsWith(u8, trimmed, "Peer: ")) count += 1;
    }
    return if (count == 0) null else count;
}

/// `12s`, or `2m 05s` once a call is long: rounded to the nearest second, which
/// is as honest as 20 ms blocks allow.
fn formatDuration(buf: []u8, ms: u32) []const u8 {
    const total_s = (ms + 500) / 1000;
    if (total_s < 60) return std.fmt.bufPrint(buf, "{d}s", .{total_s}) catch "?";
    return std.fmt.bufPrint(buf, "{d}m {d:0>2}s", .{ total_s / 60, total_s % 60 }) catch "?";
}

/// Split a transcriber command line into arguments. Whitespace separates
/// arguments and double quotes group one that contains spaces; `{wav}` becomes
/// the recording path and `{lang}` the configured language. A command without
/// `{wav}` gets the path appended, so `whisper-cli -m model.bin` works without
/// knowing about the placeholder.
fn commandArgs(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    wav_path: []const u8,
    language: []const u8,
) !std.ArrayList([]u8) {
    var args = std.ArrayList([]u8).init(allocator);
    errdefer freeArgs(allocator, &args);

    var i: usize = 0;
    var saw_wav = false;
    while (i < cmd.len) {
        while (i < cmd.len and std.ascii.isWhitespace(cmd[i])) i += 1;
        if (i >= cmd.len) break;

        var arg = std.ArrayList(u8).init(allocator);
        errdefer arg.deinit();

        var quoted = false;
        while (i < cmd.len) {
            const c = cmd[i];
            if (c == '"') {
                quoted = !quoted;
                i += 1;
                continue;
            }
            if (!quoted and std.ascii.isWhitespace(c)) break;
            if (c == '{') {
                const rest = cmd[i..];
                if (std.mem.startsWith(u8, rest, "{wav}")) {
                    try arg.appendSlice(wav_path);
                    saw_wav = true;
                    i += "{wav}".len;
                    continue;
                }
                if (std.mem.startsWith(u8, rest, "{lang}")) {
                    try arg.appendSlice(language);
                    i += "{lang}".len;
                    continue;
                }
            }
            try arg.append(c);
            i += 1;
        }

        const owned = try arg.toOwnedSlice();
        errdefer allocator.free(owned);
        try args.append(owned);
    }

    if (!saw_wav and args.items.len > 0) {
        const owned = try allocator.dupe(u8, wav_path);
        errdefer allocator.free(owned);
        try args.append(owned);
    }
    return args;
}

fn freeArgs(allocator: std.mem.Allocator, args: *std.ArrayList([]u8)) void {
    for (args.items) |arg| allocator.free(arg);
    args.deinit();
}

/// The most a transcriber may print on stdout or on stderr: enough for an
/// hour of speech, not enough to exhaust memory on a runaway loop.
const max_output_bytes = 16 << 20;

/// How long a transcriber that ignores SIGTERM gets before SIGKILL. It is for
/// a wrapper that swallows the first signal, not for a model doing real work.
const kill_grace_ns = 1 * std.time.ns_per_s;

const Run = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
    /// The deadline passed and the process was signalled; `term` still says
    /// how it ended.
    timed_out: bool = false,
};

/// Run `argv` and collect its output, stopping it once it has run for
/// `limit_s` seconds (0 waits forever). `Child.run` has no deadline, so the
/// wait is done here: this thread reads the pipes while a watchdog thread
/// sends SIGTERM (SIGKILL after `kill_grace_ns`) when the deadline comes first.
/// The watchdog never reaps, and the child is only reaped after the watchdog
/// has been joined, so a signal can never land on a reused pid.
fn runCommand(allocator: std.mem.Allocator, argv: []const []const u8, limit_s: u32) !Run {
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    errdefer _ = child.kill() catch {};

    var guard = Guard{ .child = &child, .timeout_ns = @as(u64, limit_s) * std.time.ns_per_s };
    if (limit_s > 0) guard.start();
    // Runs before `child.kill` above and before `child.wait` below: the pid
    // stays ours until the watchdog has stopped.
    defer guard.stop();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var errors: std.ArrayListUnmanaged(u8) = .empty;
    errdefer errors.deinit(allocator);

    // The pipes reach EOF when the child is gone, whether it exited or was
    // killed, and the timeout is what guarantees it does not run forever.
    try child.collectOutput(allocator, &out, &errors, max_output_bytes);
    guard.stop();

    return .{
        .term = try child.wait(),
        .stdout = try out.toOwnedSlice(allocator),
        .stderr = try errors.toOwnedSlice(allocator),
        .timed_out = guard.timed_out,
    };
}

/// The deadline half of `runCommand`: one thread of `Guard.stop`, one of the
/// watchdog, which signals the child while the other thread reads its pipes.
const Guard = struct {
    child: *std.process.Child,
    timeout_ns: u64,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    /// Set by the owner once the output is complete; the watchdog must not
    /// signal after that.
    finished: bool = false,
    timed_out: bool = false,
    thread: ?std.Thread = null,

    fn start(self: *Guard) void {
        self.thread = std.Thread.spawn(.{}, Guard.watch, .{self}) catch null;
    }

    /// Called by the owner: the child's output is complete (or the run is
    /// being abandoned), so the deadline no longer matters. Joins the watchdog.
    fn stop(self: *Guard) void {
        self.mutex.lock();
        self.finished = true;
        self.cond.broadcast();
        self.mutex.unlock();
        if (self.thread) |t| {
            self.thread = null;
            t.join();
        }
    }

    fn watch(self: *Guard) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.finished) self.cond.timedWait(&self.mutex, self.timeout_ns) catch {};
        if (self.finished) return;

        self.timed_out = true;
        signalChild(self.child.id, false);
        // A moment to exit on SIGTERM, then the signal nothing can ignore.
        self.cond.timedWait(&self.mutex, kill_grace_ns) catch {};
        if (!self.finished) signalChild(self.child.id, true);
    }
};

/// Stop a child from the watchdog thread. Only signals: reaping belongs to the
/// thread that spawned it.
fn signalChild(id: std.process.Child.Id, force: bool) void {
    if (comptime builtin.os.tag == .windows) {
        std.os.windows.TerminateProcess(id, 1) catch {};
    } else {
        std.posix.kill(id, if (force) std.posix.SIG.KILL else std.posix.SIG.TERM) catch {};
    }
}

fn apiFailure(allocator: std.mem.Allocator, what: []const u8, resp: http.Response) Error {
    var message: []const u8 = "";
    if (std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("error")) |err_val| {
                if (err_val == .object) {
                    if (err_val.object.get("message")) |m| {
                        if (m == .string) message = m.string;
                    }
                } else if (err_val == .string) message = err_val.string;
            }
        }
        util.err("AI {s} failed with HTTP {d}: {s}", .{ what, resp.status, message });
    } else |_| {
        util.err("AI {s} failed with HTTP {d}", .{ what, resp.status });
        if (resp.body.len > 0) util.err("response: {s}", .{resp.body[0..@min(resp.body.len, 400)]});
    }
    return Error.ApiError;
}

/// Pull `choices[0].message.content` out of a chat completion.
pub fn extractChatContent(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return Error.UnexpectedResponse;
    defer parsed.deinit();

    if (parsed.value != .object) return Error.UnexpectedResponse;
    const choices = parsed.value.object.get("choices") orelse return Error.UnexpectedResponse;
    if (choices != .array or choices.array.items.len == 0) return Error.UnexpectedResponse;
    const first = choices.array.items[0];
    if (first != .object) return Error.UnexpectedResponse;
    const message = first.object.get("message") orelse return Error.UnexpectedResponse;
    if (message != .object) return Error.UnexpectedResponse;
    const content = message.object.get("content") orelse return Error.UnexpectedResponse;
    if (content != .string) return Error.UnexpectedResponse;

    return allocator.dupe(u8, std.mem.trim(u8, content.string, " \t\r\n"));
}

/// Pull a top-level string field such as Whisper's `text`.
pub fn extractTextField(allocator: std.mem.Allocator, body: []const u8, field: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return Error.UnexpectedResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return Error.UnexpectedResponse;
    const value = parsed.value.object.get(field) orelse return Error.UnexpectedResponse;
    if (value != .string) return Error.UnexpectedResponse;
    return allocator.dupe(u8, std.mem.trim(u8, value.string, " \t\r\n"));
}

/// Format messages for a summary prompt.
pub fn formatTranscript(
    allocator: std.mem.Allocator,
    entries: []const struct { direction: []const u8, body: []const u8, ts_ms: i64 },
) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    for (entries) |e| {
        try out.writer().print("[{s}] {s}\n", .{ if (e.direction[0] == 'i') "them" else "me", e.body });
    }
    return out.toOwnedSlice();
}

test "extract chat content" {
    const body =
        \\{"choices":[{"index":0,"message":{"role":"assistant","content":"- point one\n- point two"}}]}
    ;
    const content = try extractChatContent(std.testing.allocator, body);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("- point one\n- point two", content);
}

test "extract transcription text" {
    const body = "{\"text\":\"  hello there  \"}";
    const text = try extractTextField(std.testing.allocator, body, "text");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("hello there", text);
}

test "a transcriber command is split, quoted and substituted" {
    const allocator = std.testing.allocator;
    var args = try commandArgs(allocator, "  whisper-cli -m \"/opt/my models/ggml-base.bin\" -f {wav} -l {lang} -nt ", "/tmp/call.wav", "en");
    defer freeArgs(allocator, &args);
    const want = [_][]const u8{ "whisper-cli", "-m", "/opt/my models/ggml-base.bin", "-f", "/tmp/call.wav", "-l", "en", "-nt" };
    try std.testing.expectEqual(want.len, args.items.len);
    for (want, args.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "a transcriber command without {wav} gets the recording appended" {
    const allocator = std.testing.allocator;
    var args = try commandArgs(allocator, "vosk-transcriber -i", "/tmp/call.wav", "en");
    defer freeArgs(allocator, &args);
    try std.testing.expectEqual(@as(usize, 3), args.items.len);
    try std.testing.expectEqualStrings("vosk-transcriber", args.items[0]);
    try std.testing.expectEqualStrings("-i", args.items[1]);
    try std.testing.expectEqualStrings("/tmp/call.wav", args.items[2]);
}

test "local transcription takes the command's stdout" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    var owned_cmd: ?[]u8 = null;
    defer if (owned_cmd) |cmd| allocator.free(cmd);
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "t.bat", .data = "@echo off\r\necho   hello there  \r\n" });
        owned_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/t.bat\"", .{dir_path});
        cfg.ai.transcribe_cmd = owned_cmd.?;
    } else {
        cfg.ai.transcribe_cmd = "sh -c \"printf '  hello there  '\"";
    }

    var client = Client.init(allocator, &cfg);
    try std.testing.expect(client.canTranscribe());
    try std.testing.expect(!client.available());
    const text = try client.transcribeWav("/tmp/call.wav");
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello there", text);
}

/// A stereo recording of one steady tone per side, in the shape calls are
/// written in.
fn writeTestStereo(path: []const u8, left: i16, right: i16, frames: usize) !void {
    var w = try audio.WavWriter.createWithChannels(path, 8000, 2);
    var buf: [4]u8 = undefined;
    var i: usize = 0;
    while (i < frames) : (i += 1) {
        std.mem.writeInt(i16, buf[0..2], left, .little);
        std.mem.writeInt(i16, buf[2..4], right, .little);
        try w.writePcm(&buf);
    }
    try w.close();
}

test "a stereo call is transcribed side by side and labelled" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const wav_path = try std.fmt.allocPrint(allocator, "{s}/call.wav", .{dir_path});
    defer allocator.free(wav_path);
    try writeTestStereo(wav_path, 3000, 4000, 8000);

    // The path is appended to the command, so it arrives as the script's first
    // argument; the script answers according to which side it was handed.
    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "t.bat", .data = "@echo off\r\n" ++
            "echo %~1 | findstr /C:\".me.wav\" >nul\r\n" ++
            "if errorlevel 1 (echo hello from peer) else (echo hello from me)\r\n" });
        cfg.ai.transcribe_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/t.bat\"", .{dir_path});
    } else {
        try tmp.dir.writeFile(.{ .sub_path = "t.sh", .data = 
            \\case "$1" in
            \\  *.me.wav) printf 'hello from me' ;;
            \\  *) printf 'hello from peer' ;;
            \\esac
            \\
        });
        cfg.ai.transcribe_cmd = try std.fmt.allocPrint(allocator, "sh {s}/t.sh", .{dir_path});
    }
    defer allocator.free(cfg.ai.transcribe_cmd);

    var client = Client.init(allocator, &cfg);
    const text = try client.transcribeWav(wav_path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        "Me: hello from me\n\nPeer: hello from peer\n\nTalk time: Me 1s, Peer 1s",
        text,
    );

    // The channel copies are scratch files, not a second recording.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("call.wav.me.wav", .{}));
}

test "turns are labelled in the order they were spoken" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const wav_path = try std.fmt.allocPrint(allocator, "{s}/call.wav", .{dir_path});
    defer allocator.free(wav_path);

    // Me, peer, me again: the block-per-side transcript cannot show that, and
    // this is what `ai.split_turns` is for.
    var w = try audio.WavWriter.createWithChannels(wav_path, 8000, 2);
    var frame: [4]u8 = undefined;
    var i: usize = 0;
    while (i < 24000) : (i += 1) {
        const ms = i * 1000 / 8000;
        const me: i16 = if (ms < 600 or (ms >= 2400 and ms < 3000)) 3000 else 0;
        const peer: i16 = if (ms >= 1200 and ms < 1800) 4000 else 0;
        std.mem.writeInt(i16, frame[0..2], me, .little);
        std.mem.writeInt(i16, frame[2..4], peer, .little);
        try w.writePcm(&frame);
    }
    try w.close();

    // The path is appended to the command, so it arrives as an argument, and
    // the turn number is in the name. Windows gets a batch stand-in: `sh` is
    // not there, and cmd.exe reads the turn from the scratch file's name.
    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    cfg.ai.split_turns = true;
    var owned_cmd: ?[]const u8 = null;
    defer if (owned_cmd) |cmd| allocator.free(cmd);
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "turn.bat", .data = "@echo off\r\n" ++
            "echo %~1 | findstr /C:\".turn.0.wav\" >nul\r\n" ++
            "if not errorlevel 1 goto first\r\n" ++
            "echo %~1 | findstr /C:\".turn.1.wav\" >nul\r\n" ++
            "if not errorlevel 1 goto second\r\n" ++
            "echo %~1 | findstr /C:\".turn.2.wav\" >nul\r\n" ++
            "if not errorlevel 1 goto third\r\n" ++
            "echo whole side\r\n" ++
            "exit /b 0\r\n" ++
            ":first\r\n" ++
            "echo first words\r\n" ++
            "exit /b 0\r\n" ++
            ":second\r\n" ++
            "echo second words\r\n" ++
            "exit /b 0\r\n" ++
            ":third\r\n" ++
            "echo third words\r\n" ++
            "exit /b 0\r\n" });
        owned_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/turn.bat\"", .{dir_path});
        cfg.ai.transcribe_cmd = owned_cmd.?;
    } else {
        try tmp.dir.writeFile(.{ .sub_path = "turn.sh", .data = 
            \\case "$1" in
            \\  *.turn.0.wav) printf 'first words' ;;
            \\  *.turn.1.wav) printf 'second words' ;;
            \\  *.turn.2.wav) printf 'third words' ;;
            \\  *) printf 'whole side' ;;
            \\esac
            \\
        });
        cfg.ai.transcribe_cmd = try std.fmt.allocPrint(allocator, "sh {s}/turn.sh", .{dir_path});
        owned_cmd = cfg.ai.transcribe_cmd;
    }

    var client = Client.init(allocator, &cfg);
    const text = try client.transcribeWav(wav_path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        "Me: first words\n\nPeer: second words\n\nMe: third words\n\nTalk time: Me 1s, Peer 1s",
        text,
    );

    // The turn WAVs are scratch: nothing is left beside the recording.
    for ([_][]const u8{ "call.wav.turn.0.wav", "call.wav.turn.1.wav", "call.wav.turn.2.wav" }) |name| {
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(name, .{}));
    }
}

test "a one-sided call is transcribed without labels" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const wav_path = try std.fmt.allocPrint(allocator, "{s}/call.wav", .{dir_path});
    defer allocator.free(wav_path);
    // Nobody at this end said anything: only the peer's side has audio.
    try writeTestStereo(wav_path, 0, 4000, 160);

    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    var owned_cmd: ?[]u8 = null;
    defer if (owned_cmd) |cmd| allocator.free(cmd);
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "t.bat", .data = "@echo off\r\necho a recorded call\r\n" });
        owned_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/t.bat\"", .{dir_path});
        cfg.ai.transcribe_cmd = owned_cmd.?;
    } else {
        cfg.ai.transcribe_cmd = "sh -c \"printf 'a recorded call'\"";
    }

    var client = Client.init(allocator, &cfg);
    const text = try client.transcribeWav(wav_path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("a recorded call", text);
}

test "a recording with no voice on either side runs no transcriber" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const wav_path = try std.fmt.allocPrint(allocator, "{s}/call.wav", .{dir_path});
    defer allocator.free(wav_path);
    try writeTestStereo(wav_path, 0, 0, 160);

    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    cfg.ai.transcribe_cmd = if (comptime builtin.os.tag == .windows) "cmd.exe /C exit 7" else "sh -c \"exit 7\"";

    var client = Client.init(allocator, &cfg);
    const text = try client.transcribeWav(wav_path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("", text);
}

/// A long-running child for the timeout tests. On Windows the sleeper has to
/// be the process itself: killing a wrapper leaves its child holding the pipes,
/// so the read only ends when the child would have exited on its own.
fn slowCommand() []const []const u8 {
    if (comptime builtin.os.tag == .windows) return &.{ "ping.exe", "-n", "30", "127.0.0.1" };
    // `exec` so the shell becomes the process holding the pipes, for the same
    // reason: a shell that forks would leave the pipe open and hide the timeout.
    return &.{ "sh", "-c", "exec sleep 30" };
}

test "a transcriber that outlives the deadline is stopped" {
    const allocator = std.testing.allocator;
    const started = util.monoMs();
    const result = try runCommand(allocator, slowCommand(), 1);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.timed_out);
    try std.testing.expect(util.monoMs() - started < 5 * std.time.ms_per_s);
}

test "a transcriber that ignores SIGTERM is killed" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest; // TerminateProcess cannot be caught
    const allocator = std.testing.allocator;
    const started = util.monoMs();
    const result = try runCommand(allocator, &.{ "sh", "-c", "trap '' TERM; exec sleep 30" }, 1);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.timed_out);
    try std.testing.expect(util.monoMs() - started < 10 * std.time.ms_per_s);
}

test "a failing transcriber is an error, not an empty transcript" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;

    var client = Client.init(allocator, &cfg);
    var owned_cmd: ?[]u8 = null;
    defer if (owned_cmd) |cmd| allocator.free(cmd);
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "fail.bat", .data = "@echo off\r\necho boom 1>&2\r\nexit /b 3\r\n" });
        owned_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/fail.bat\"", .{dir_path});
        cfg.ai.transcribe_cmd = owned_cmd.?;
    } else {
        cfg.ai.transcribe_cmd = "sh -c \"echo boom >&2; exit 3\"";
    }
    try std.testing.expectError(Error.TranscribeFailed, client.transcribeWav("/tmp/call.wav"));

    cfg.ai.transcribe_cmd = "/nonexistent/voipdialer-transcriber {wav}";
    try std.testing.expectError(Error.TranscribeFailed, client.transcribeWav("/tmp/call.wav"));
}

test "malformed responses are rejected" {
    try std.testing.expectError(Error.UnexpectedResponse, extractChatContent(std.testing.allocator, "{\"choices\":[]}"));
    try std.testing.expectError(Error.UnexpectedResponse, extractChatContent(std.testing.allocator, "not json"));
}

test "a sidecar JSON a transcriber writes is scratch like the copy" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const wav_path = try std.fmt.allocPrint(allocator, "{s}/call.wav", .{dir_path});
    defer allocator.free(wav_path);
    try writeTestStereo(wav_path, 3000, 4000, 8000);

    // `whisper-cli -oj` writes `<input>.json` next to the file it transcribed.
    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "t.bat", .data = "@echo off\r\n" ++
            "echo a thing was said\r\n" ++
            "echo {} > \"%~1.json\"\r\n" });
        cfg.ai.transcribe_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/t.bat\"", .{dir_path});
    } else {
        try tmp.dir.writeFile(.{ .sub_path = "t.sh", .data = 
            \\printf 'a thing was said'
            \\printf '{}' > "$1.json"
            \\
        });
        cfg.ai.transcribe_cmd = try std.fmt.allocPrint(allocator, "sh {s}/t.sh", .{dir_path});
    }
    defer allocator.free(cfg.ai.transcribe_cmd);

    var client = Client.init(allocator, &cfg);
    const text = try client.transcribeWav(wav_path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        "Me: a thing was said\n\nPeer: a thing was said\n\nTalk time: Me 1s, Peer 1s",
        text,
    );

    // Neither the copy nor the JSON it came with outlives the run.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("call.wav.me.wav", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("call.wav.me.wav.json", .{}));
}

/// A stereo recording where each side starts talking after its own delay, for
/// the "who opened the call" case.
fn writeDelayedStereo(path: []const u8, me_delay: usize, peer_delay: usize, amp: i16, frames: usize) !void {
    var w = try audio.WavWriter.createWithChannels(path, 8000, 2);
    var frame: [4]u8 = undefined;
    var i: usize = 0;
    while (i < frames) : (i += 1) {
        std.mem.writeInt(i16, frame[0..2], if (i < me_delay) 0 else amp, .little);
        std.mem.writeInt(i16, frame[2..4], if (i < peer_delay) 0 else amp, .little);
        try w.writePcm(&frame);
    }
    try w.close();
}

test "the side that spoke first is printed first, with how long each spoke" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const wav_path = try std.fmt.allocPrint(allocator, "{s}/call.wav", .{dir_path});
    defer allocator.free(wav_path);
    // An answered call: the far end says hello, the local side answers 1.5 s in.
    try writeDelayedStereo(wav_path, 12000, 0, 4000, 16000);

    var cfg = config.Config{
        .allocator = allocator,
        .table = @import("toml.zig").Table.init(allocator),
        .path = try allocator.dupe(u8, "test"),
    };
    defer cfg.deinit();
    cfg.ai.enabled = true;
    var owned_cmd: ?[]const u8 = null;
    defer if (owned_cmd) |cmd| allocator.free(cmd);
    if (comptime builtin.os.tag == .windows) {
        try tmp.dir.writeFile(.{ .sub_path = "t.bat", .data = "@echo off\r\necho both sides say\r\n" });
        owned_cmd = try std.fmt.allocPrint(allocator, "cmd.exe /C \"{s}/t.bat\"", .{dir_path});
        cfg.ai.transcribe_cmd = owned_cmd.?;
    } else {
        cfg.ai.transcribe_cmd = "sh -c \"printf 'both sides say'\"";
    }
    var client = Client.init(allocator, &cfg);

    const text = try client.transcribeWav(wav_path);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        "Peer: both sides say\n\nMe: both sides say\n\nTalk time: Me 1s, Peer 2s",
        text,
    );
}

test "durations read as seconds and as minutes plus seconds" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0s", formatDuration(&buf, 120));
    try std.testing.expectEqualStrings("59s", formatDuration(&buf, 59_400));
    try std.testing.expectEqualStrings("1m 00s", formatDuration(&buf, 59_700));
    try std.testing.expectEqualStrings("2m 05s", formatDuration(&buf, 125_000));
}

test "a transcript reports how many turns it was cut into" {
    // One block per side is two turns, and each one was a transcriber run.
    try std.testing.expectEqual(
        @as(usize, 2),
        transcriptTurns("Me: hi there\n\nPeer: hello\n\nTalk time: Me 12s, Peer 9s").?,
    );
    // Split turns: the labels alternate, so the count is the runs there were.
    try std.testing.expectEqual(
        @as(usize, 3),
        transcriptTurns("Me: one\n\nPeer: two\n\nMe: three\n\nTalk time: Me 2s, Peer 1s").?,
    );
    // A line that merely mentions a label, and text with no labels at all.
    try std.testing.expectEqual(@as(usize, 1), transcriptTurns("Peer: the Me: was wrong").?);
    try std.testing.expect(transcriptTurns("hello there") == null);
    try std.testing.expect(transcriptTurns("") == null);
}

test "the talk time is read back out of a stored transcript" {
    try std.testing.expectEqualStrings(
        "Me 12s, Peer 9s",
        transcriptTalkTime("Me: hi there\n\nPeer: hello\n\nTalk time: Me 12s, Peer 9s").?,
    );
    // A one-line transcript, and trailing whitespace from a JSON round trip.
    try std.testing.expectEqualStrings(
        "Me 2m 05s, Peer 1s",
        transcriptTalkTime("Talk time: Me 2m 05s, Peer 1s\r\n").?,
    );
    // Nothing to find: a remote transcriber writes its text as it comes.
    try std.testing.expect(transcriptTalkTime("hello there") == null);
    try std.testing.expect(transcriptTalkTime("") == null);
    // Only the line that starts with the label counts, not a mention of it.
    try std.testing.expect(transcriptTalkTime("Peer: the Talk time: was wrong") == null);
}
