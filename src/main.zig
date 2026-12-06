const std = @import("std");
const cli = @import("cli.zig");
const util = @import("util.zig");

pub fn main() void {
    // The process is short-lived and owns everything until exit; an arena keeps
    // shutdown paths simple even with the stdin reader thread still running.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var shared: std.heap.ThreadSafeAllocator = undefined;
    const allocator = lockedArena(&arena, &shared);

    const code = cli.run(allocator) catch |e| {
        util.err("fatal: {s}", .{@errorName(e)});
        std.process.exit(1);
    };
    std.process.exit(code);
}

/// The heap every thread allocates from: one arena that never frees until exit,
/// behind a lock.
///
/// Every thread allocates through it - the socket reader, the caller, the audio
/// and video threads - and ArenaAllocator keeps its bump pointer without a
/// lock, so with the bare arena two threads allocating at the same moment are
/// handed the same bytes. That surfaced as an "overlapping copy" abort in the
/// panel suite, where the dialer child died mid-call. `shared` is a parameter
/// because `allocator()` points into it, so it has to outlive the call.
fn lockedArena(arena: *std.heap.ArenaAllocator, shared: *std.heap.ThreadSafeAllocator) std.mem.Allocator {
    shared.* = .{ .child_allocator = arena.allocator() };
    return shared.allocator();
}

test "the process heap serialises allocations behind its lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var shared: std.heap.ThreadSafeAllocator = undefined;
    const allocator = lockedArena(&arena, &shared);

    // The crash needs two threads to reach the arena at the same instant, which
    // a test cannot stage on demand; the stress suite only catches it most of
    // the time. The lock can be staged: hold it, and an allocation from
    // another thread has to wait for it, where a heap wired to the bare arena
    // returns at once.
    shared.mutex.lock();
    var started = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(a: std.mem.Allocator, s: *std.atomic.Value(bool), d: *std.atomic.Value(bool)) void {
            s.store(true, .release);
            _ = a.alloc(u8, 64) catch return;
            d.store(true, .release);
        }
    }.run, .{ allocator, &started, &done });
    while (!started.load(.acquire)) std.atomic.spinLoopHint();
    std.Thread.sleep(100 * std.time.ns_per_ms);
    try std.testing.expect(!done.load(.acquire));
    shared.mutex.unlock();
    worker.join();
    try std.testing.expect(done.load(.acquire));
}

test {
    _ = @import("g711.zig");
    _ = @import("rtp.zig");
    _ = @import("rtcp.zig");
    _ = @import("sdp.zig");
    _ = @import("util.zig");
    _ = @import("toml.zig");
    _ = @import("sip.zig");
    _ = @import("config.zig");
    _ = @import("store.zig");
    _ = @import("http.zig");
    _ = @import("contacts.zig");
    _ = @import("ai.zig");
    _ = @import("audio.zig");
    _ = @import("g722.zig");
    _ = @import("opus.zig");
    _ = @import("codec.zig");
    _ = @import("transport.zig");
    _ = @import("video.zig");
    _ = @import("endpoint.zig");
    _ = @import("cli.zig");
    _ = @import("settings.zig");
    _ = @import("devices.zig");
    _ = @import("panel.zig");
}
