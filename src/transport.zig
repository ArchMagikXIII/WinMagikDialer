//! SIP signalling transports: UDP (handled directly in endpoint.zig), plus a
//! stream transport for TCP and TLS with RFC 3261 message framing.

const std = @import("std");
const posix = std.posix;
const net = std.net;
const util = @import("util.zig");

pub const Kind = enum {
    udp,
    tcp,
    tls,

    pub fn fromName(value: []const u8) ?Kind {
        if (std.ascii.eqlIgnoreCase(value, "udp")) return .udp;
        if (std.ascii.eqlIgnoreCase(value, "tcp")) return .tcp;
        if (std.ascii.eqlIgnoreCase(value, "tls")) return .tls;
        return null;
    }

    /// Token used in Via headers and SIP URIs.
    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .udp => "UDP",
            .tcp => "TCP",
            .tls => "TLS",
        };
    }

    pub fn uriParam(self: Kind) []const u8 {
        return switch (self) {
            .udp => "udp",
            .tcp => "tcp",
            .tls => "tls",
        };
    }

    pub fn defaultPort(self: Kind) u16 {
        return switch (self) {
            .udp, .tcp => 5060,
            .tls => 5061,
        };
    }
};

/// Length of the complete SIP message at the start of `buf`, or null when
/// more bytes are needed. Content-Length delimits the body (RFC 3261 18.3).
pub fn frameLength(buf: []const u8) ?usize {
    const idx = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    const header_end = idx + 4;

    var body: usize = 0;
    var lines = std.mem.splitSequence(u8, buf[0..header_end], "\r\n");
    while (lines.next()) |line| {
        if (line.len > 14 and std.ascii.eqlIgnoreCase(line[0..14], "content-length")) {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            body = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
        }
    }
    const total = header_end + body;
    if (buf.len < total) return null;
    return total;
}

/// A connected TCP or TLS socket carrying SIP messages.
pub const Stream = struct {
    allocator: std.mem.Allocator,
    kind: Kind,
    stream: net.Stream,
    tls: ?std.crypto.tls.Client = null,
    bundle: ?std.crypto.Certificate.Bundle = null,
    inbox: std.ArrayList(u8),
    message: std.ArrayList(u8),
    write_mutex: std.Thread.Mutex = .{},

    pub fn connect(
        allocator: std.mem.Allocator,
        kind: Kind,
        host: []const u8,
        address: net.Address,
        verify: bool,
    ) !*Stream {
        const conn = try net.tcpConnectToAddress(address);
        errdefer conn.close();

        // Bound the handshake, then clear it: reads use poll() for timeouts.
        util.setRecvTimeout(conn.handle, 10_000) catch {};
        util.setSendTimeout(conn.handle, 10_000) catch {};

        const self = try allocator.create(Stream);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .kind = kind,
            .stream = conn,
            .inbox = std.ArrayList(u8).init(allocator),
            .message = std.ArrayList(u8).init(allocator),
        };
        errdefer {
            self.inbox.deinit();
            self.message.deinit();
        }

        if (kind == .tls) {
            var bundle: std.crypto.Certificate.Bundle = .{};
            try bundle.rescan(allocator);
            errdefer bundle.deinit(allocator);
            self.bundle = bundle;

            const options: std.crypto.tls.Client.Options = if (verify)
                .{ .host = .{ .explicit = host }, .ca = .{ .bundle = bundle } }
            else
                .{ .host = .no_verification, .ca = .no_verification };

            self.tls = std.crypto.tls.Client.init(self.stream, options) catch |e| {
                util.err("TLS handshake with {s} failed: {s}", .{ host, @errorName(e) });
                return e;
            };
        }

        // Back to blocking reads; receive() polls before touching the socket.
        util.setRecvTimeout(conn.handle, 0) catch {};
        util.setSendTimeout(conn.handle, 0) catch {};
        return self;
    }

    pub fn deinit(self: *Stream) void {
        if (self.tls) |*t| _ = t;
        self.stream.close();
        self.inbox.deinit();
        self.message.deinit();
        if (self.bundle) |*b| b.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn localPort(self: *Stream) u16 {
        var addr = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);
        var len: posix.socklen_t = addr.getOsSockLen();
        posix.getsockname(self.stream.handle, &addr.any, &len) catch return 0;
        return addr.getPort();
    }

    pub fn send(self: *Stream, data: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        if (self.tls) |*t| {
            try t.writeAll(self.stream, data);
        } else {
            try self.stream.writeAll(data);
        }
    }

    /// Return the next complete SIP message, or null if none arrived before
    /// `timeout_ms`. The slice is valid until the next call.
    pub fn receive(self: *Stream, timeout_ms: u32) !?[]const u8 {
        const deadline = util.monoMs() + timeout_ms;
        while (true) {
            if (try self.extract()) |msg| return msg;

            const now = util.monoMs();
            if (now >= deadline) return null;
            const remaining: i32 = @intCast(@min(deadline - now, 200));
            if (!try waitReadable(self.stream.handle, remaining)) continue;

            var buf: [8192]u8 = undefined;
            const n = if (self.tls) |*t|
                try t.read(self.stream, &buf)
            else
                try self.stream.read(&buf);
            if (n == 0) return error.ConnectionClosed;
            try self.inbox.appendSlice(buf[0..n]);
            if (self.inbox.items.len > 1 << 20) return error.MessageTooLarge;
        }
    }

    fn extract(self: *Stream) !?[]const u8 {
        const total = frameLength(self.inbox.items) orelse return null;
        if (total == 0) return null;

        self.message.clearRetainingCapacity();
        try self.message.appendSlice(self.inbox.items[0..total]);

        const remaining = self.inbox.items.len - total;
        std.mem.copyForwards(u8, self.inbox.items[0..remaining], self.inbox.items[total..]);
        self.inbox.shrinkRetainingCapacity(remaining);
        return self.message.items;
    }
};

fn waitReadable(fd: posix.socket_t, timeout_ms: i32) !bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = try posix.poll(&fds, timeout_ms);
    return n > 0;
}

test "frame a complete sip message" {
    const msg = "OPTIONS sip:x SIP/2.0\r\nContent-Length: 5\r\n\r\nhello";
    try std.testing.expectEqual(@as(?usize, msg.len), frameLength(msg));
}

test "frame waits for the body" {
    const partial = "OPTIONS sip:x SIP/2.0\r\nContent-Length: 5\r\n\r\nhel";
    try std.testing.expectEqual(@as(?usize, null), frameLength(partial));
}

test "frame without content-length ends at the headers" {
    const msg = "SIP/2.0 200 OK\r\nVia: SIP/2.0/UDP 1.2.3.4\r\n\r\n";
    try std.testing.expectEqual(@as(?usize, msg.len), frameLength(msg));
}

test "frame ignores content-length in other headers" {
    const msg = "OPTIONS sip:x SIP/2.0\r\nX-Note: content-length 99\r\nContent-Length: 0\r\n\r\n";
    try std.testing.expectEqual(@as(?usize, msg.len), frameLength(msg));
}

test "transport kind helpers" {
    try std.testing.expectEqual(Kind.tls, Kind.fromName("TLS").?);
    try std.testing.expectEqual(@as(u16, 5061), Kind.tls.defaultPort());
    try std.testing.expectEqualStrings("tls", Kind.tls.uriParam());
}
