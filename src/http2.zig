//! Just enough HTTP/2 (RFC 9113) for gRPC: one exchange at a time, with
//! trailers and flow control. `std.http` only speaks HTTP/1.1.

const std = @import("std");
const hpack = @import("hpack.zig");
const TlsClient = @import("tls_h2");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

/// The largest frame either side sends unless told otherwise.
const max_frame = 16 * 1024;
const max_header_block = 256 * 1024;
const default_window = 65_535;

const Kind = enum(u8) {
    data = 0,
    headers = 1,
    priority = 2,
    rst_stream = 3,
    settings = 4,
    push_promise = 5,
    ping = 6,
    goaway = 7,
    window_update = 8,
    continuation = 9,
    _,
};

const flag_ack = 0x1;
const flag_end_stream = 0x1;
const flag_end_headers = 0x4;
const flag_padded = 0x8;
const flag_priority = 0x20;

const code_cancel = 0x8;

const Frame = struct { kind: Kind, flags: u8, stream: u31, payload: []const u8 };

pub const Reply = struct {
    /// Includes `:status`.
    headers: []const Header = &.{},
    trailers: []const Header = &.{},
    body: []const u8 = "",
    /// The body went over the limit, and the rest was refused.
    truncated: bool = false,
    /// The server gave up on the exchange, with this error code.
    reset: ?u32 = null,
};

pub const Error = error{
    NotHttp2,
    Http2ProtocolError,
    Http2GoAway,
    HttpConnectionClosing,
    ReadFailed,
    WriteFailed,
} || hpack.Error;

pub const Session = struct {
    gpa: Allocator,
    in: *Io.Reader,
    out: *Io.Writer,
    /// Where `out` leads when it is a TLS stream, which has its own buffer.
    socket: ?*Io.Writer = null,
    decoder: hpack.Decoder,
    next_stream: u31 = 1,
    greeted: bool = false,
    /// How much the server lets us send, in total and on a new stream.
    window: i64 = default_window,
    initial_window: i64 = default_window,
    stream_window: i64 = 0,
    payload: [max_frame]u8 = undefined,

    pub fn init(gpa: Allocator, in: *Io.Reader, out: *Io.Writer, socket: ?*Io.Writer) Session {
        return .{ .gpa = gpa, .in = in, .out = out, .socket = socket, .decoder = .{ .gpa = gpa } };
    }

    pub fn deinit(self: *Session) void {
        self.decoder.deinit();
    }

    /// Sends one request and reads its whole reply into `arena`. `headers`
    /// starts with the pseudo-headers. The body is cut off after `limit`.
    pub fn exchange(self: *Session, arena: Allocator, headers: []const Header, body: []const u8, limit: usize) Error!Reply {
        const id = self.next_stream;
        if (id == 1) {
            try self.out.writeAll("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
            // ENABLE_PUSH = 0
            try self.write(.settings, 0, 0, &.{ 0, 2, 0, 0, 0, 0 });
        }
        self.next_stream += 2;
        self.stream_window = self.initial_window;
        try self.writeHeaders(id, headers);

        var reply: Reply = .{};
        var received: std.ArrayList(u8) = .empty;
        var got_headers = false;
        var sent: usize = 0;
        var sent_all = false;
        while (true) {
            while (!sent_all) {
                const left = body.len - sent;
                const room = @min(max_frame, self.window, self.stream_window);
                if (left > 0 and room <= 0) break; // until a WINDOW_UPDATE
                const len: usize = @min(left, @as(usize, @intCast(@max(room, 0))));
                sent_all = len == left;
                try self.write(.data, if (sent_all) flag_end_stream else 0, id, body[sent..][0..len]);
                sent += len;
                self.window -= @intCast(len);
                self.stream_window -= @intCast(len);
            }
            try self.flush();

            const frame = try self.read();
            const ours = frame.stream == id;
            var finished = false;
            switch (frame.kind) {
                .headers => {
                    // Other streams still have to go through the decoder.
                    const decoded = try self.readHeaders(arena, frame);
                    if (ours) {
                        finished = frame.flags & flag_end_stream != 0;
                        if (got_headers) {
                            reply.trailers = decoded;
                        } else if (!isInterim(decoded)) {
                            reply.headers = decoded;
                            got_headers = true;
                        }
                    }
                },
                .data => {
                    if (frame.stream == 0) return error.Http2ProtocolError;
                    if (frame.payload.len > 0) try self.grant(0, frame.payload.len);
                    if (ours) {
                        if (!got_headers) return error.Http2ProtocolError;
                        const data = try unpad(frame);
                        const kept = data[0..@min(data.len, limit - received.items.len)];
                        try received.appendSlice(arena, kept);
                        finished = frame.flags & flag_end_stream != 0;
                        if (kept.len < data.len) {
                            reply.truncated = true;
                            finished = true;
                            sent_all = false;
                        } else if (!finished and frame.payload.len > 0) {
                            try self.grant(id, frame.payload.len);
                        }
                    }
                },
                .rst_stream => if (ours) {
                    if (frame.payload.len != 4) return error.Http2ProtocolError;
                    reply.reset = std.mem.readInt(u32, frame.payload[0..4], .big);
                    reply.body = received.items;
                    return reply;
                },
                .goaway => {
                    if (frame.payload.len < 8) return error.Http2ProtocolError;
                    // Exchanges up to this one are still answered.
                    if (std.mem.readInt(u32, frame.payload[0..4], .big) & 0x7fff_ffff < id) return error.Http2GoAway;
                },
                .settings => try self.applySettings(frame),
                .window_update => {
                    if (frame.payload.len != 4) return error.Http2ProtocolError;
                    const more = std.mem.readInt(u32, frame.payload[0..4], .big) & 0x7fff_ffff;
                    if (frame.stream == 0) self.window += more;
                    if (ours) self.stream_window += more;
                },
                .ping => if (frame.flags & flag_ack == 0) {
                    if (frame.payload.len != 8) return error.Http2ProtocolError;
                    try self.write(.ping, flag_ack, 0, frame.payload);
                },
                .push_promise, .continuation => return error.Http2ProtocolError,
                .priority, _ => {},
            }
            if (finished) {
                if (!got_headers) return error.Http2ProtocolError;
                if (!sent_all) {
                    try self.write(.rst_stream, 0, id, &std.mem.toBytes(std.mem.nativeToBig(u32, code_cancel)));
                    try self.flush();
                }
                reply.body = received.items;
                return reply;
            }
        }
    }

    fn write(self: *Session, kind: Kind, flags: u8, stream: u31, payload: []const u8) Error!void {
        try self.out.writeInt(u24, @intCast(payload.len), .big);
        try self.out.writeInt(u8, @intFromEnum(kind), .big);
        try self.out.writeInt(u8, flags, .big);
        try self.out.writeInt(u32, stream, .big);
        try self.out.writeAll(payload);
    }

    fn writeHeaders(self: *Session, stream: u31, headers: []const Header) Error!void {
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(self.gpa);
        try hpack.encode(self.gpa, &block, headers);
        var kind: Kind = .headers;
        var rest: []const u8 = block.items;
        while (true) {
            const part = rest[0..@min(rest.len, max_frame)];
            rest = rest[part.len..];
            try self.write(kind, if (rest.len == 0) flag_end_headers else 0, stream, part);
            if (rest.len == 0) return;
            kind = .continuation;
        }
    }

    /// Lets the server send as much again as it just did.
    fn grant(self: *Session, stream: u31, len: usize) Error!void {
        try self.write(.window_update, 0, stream, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(len))));
    }

    fn flush(self: *Session) Error!void {
        try self.out.flush();
        if (self.socket) |socket| try socket.flush();
    }

    /// The payload is valid until the next read.
    fn read(self: *Session) Error!Frame {
        const head = self.in.takeArray(9) catch |err| return closed(err);
        const len = std.mem.readInt(u24, head[0..3], .big);
        const frame: Frame = .{
            .kind = @enumFromInt(head[3]),
            .flags = head[4],
            .stream = @truncate(std.mem.readInt(u32, head[5..9], .big)),
            .payload = self.payload[0..@min(len, max_frame)],
        };
        // Whatever is on the other end, HTTP/2 starts with its settings.
        if (!self.greeted and (frame.kind != .settings or len > max_frame)) return error.NotHttp2;
        self.greeted = true;
        if (len > max_frame) return error.Http2ProtocolError;
        self.in.readSliceAll(self.payload[0..len]) catch |err| return closed(err);
        return frame;
    }

    fn closed(err: Io.Reader.Error) Error {
        return switch (err) {
            error.EndOfStream => error.HttpConnectionClosing,
            error.ReadFailed => error.ReadFailed,
        };
    }

    fn readHeaders(self: *Session, arena: Allocator, first: Frame) Error![]const Header {
        var fragment = try unpad(first);
        if (first.flags & flag_priority != 0) {
            if (fragment.len < 5) return error.Http2ProtocolError;
            fragment = fragment[5..];
        }
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(self.gpa);
        try block.appendSlice(self.gpa, fragment);
        var done = first.flags & flag_end_headers != 0;
        while (!done) {
            const next = try self.read();
            if (next.kind != .continuation or next.stream != first.stream) return error.Http2ProtocolError;
            if (block.items.len + next.payload.len > max_header_block) return error.Http2ProtocolError;
            try block.appendSlice(self.gpa, next.payload);
            done = next.flags & flag_end_headers != 0;
        }
        return self.decoder.decode(arena, block.items);
    }

    fn applySettings(self: *Session, frame: Frame) Error!void {
        if (frame.flags & flag_ack != 0) return;
        if (frame.payload.len % 6 != 0) return error.Http2ProtocolError;
        var i: usize = 0;
        while (i < frame.payload.len) : (i += 6) {
            const value = std.mem.readInt(u32, frame.payload[i + 2 ..][0..4], .big);
            switch (std.mem.readInt(u16, frame.payload[i..][0..2], .big)) {
                // INITIAL_WINDOW_SIZE also changes the stream that is open.
                4 => {
                    if (value > std.math.maxInt(u31)) return error.Http2ProtocolError;
                    self.stream_window += @as(i64, value) - self.initial_window;
                    self.initial_window = value;
                },
                // The rest only allows things this client does not do.
                else => {},
            }
        }
        try self.write(.settings, flag_ack, 0, "");
    }
};

fn unpad(frame: Frame) Error![]const u8 {
    if (frame.flags & flag_padded == 0) return frame.payload;
    if (frame.payload.len == 0 or frame.payload[0] >= frame.payload.len) return error.Http2ProtocolError;
    return frame.payload[1 .. frame.payload.len - frame.payload[0]];
}

pub fn find(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
    return null;
}

/// 1xx replies come before the real one.
fn isInterim(headers: []const Header) bool {
    const status = find(headers, ":status") orelse return false;
    return status.len == 3 and status[0] == '1';
}

/// A connection to a server, over TLS for https. Must not be moved.
pub const Connection = struct {
    gpa: Allocator,
    io: Io,
    http: std.http.Client,
    tcp: *std.http.Client.Connection,
    tls: ?TlsClient,
    bundle: std.crypto.Certificate.Bundle,
    lock: Io.RwLock,
    buffer: []u8,
    session: Session,

    pub fn open(self: *Connection, gpa: Allocator, io: Io, uri: std.Uri) !void {
        self.* = .{
            .gpa = gpa,
            .io = io,
            .http = .{
                .allocator = gpa,
                .io = io,
                .read_buffer_size = 2 * TlsClient.min_buffer_len,
                .write_buffer_size = 2 * TlsClient.min_buffer_len,
            },
            .tcp = undefined,
            .tls = null,
            .bundle = .empty,
            .lock = .init,
            .buffer = &.{},
            .session = undefined,
        };
        errdefer self.http.deinit();
        errdefer self.bundle.deinit(gpa);
        const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        const now = Io.Clock.real.now(io);
        if (secure) self.bundle.rescan(gpa, io, now) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return error.CertificateBundleLoadFailure,
        };

        var host_buffer: [Io.net.HostName.max_len]u8 = undefined;
        const host = try uri.getHost(&host_buffer);
        self.tcp = try self.http.connectTcp(host, uri.port orelse if (secure) 443 else 80, .plain);
        self.tcp.closing = true;
        errdefer self.http.connection_pool.release(self.tcp, io);
        const in = &self.tcp.stream_reader.interface;
        const out = &self.tcp.stream_writer.interface;
        if (!secure) {
            self.session = .init(gpa, in, out, null);
            return;
        }

        self.buffer = try gpa.alloc(u8, 2 * TlsClient.min_buffer_len);
        errdefer gpa.free(self.buffer);
        var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        self.tls = TlsClient.init(in, out, .{
            .host = .{ .explicit = host.bytes },
            .ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &self.lock, .bundle = &self.bundle } },
            .read_buffer = self.buffer[0..TlsClient.min_buffer_len],
            .write_buffer = self.buffer[TlsClient.min_buffer_len..],
            .entropy = &entropy,
            .realtime_now = now,
        }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.ReadFailed => return self.tcp.stream_reader.err orelse err,
            error.WriteFailed => return self.tcp.stream_writer.err orelse err,
            else => return error.TlsInitializationFailed,
        };
        self.session = .init(gpa, &self.tls.?.reader, &self.tls.?.writer, out);
    }

    pub fn close(self: *Connection) void {
        self.session.deinit();
        self.http.connection_pool.release(self.tcp, self.io);
        self.http.deinit();
        self.bundle.deinit(self.gpa);
        self.gpa.free(self.buffer);
    }

    pub fn exchange(self: *Connection, arena: Allocator, headers: []const Header, body: []const u8, limit: usize) !Reply {
        return self.session.exchange(arena, headers, body, limit) catch |err| switch (err) {
            // The streams keep the reason to themselves.
            error.ReadFailed => {
                if (self.tcp.stream_reader.err) |reason| return reason;
                if (self.tls) |tls| if (tls.read_err) |reason| return reason;
                return err;
            },
            error.WriteFailed => return self.tcp.stream_writer.err orelse err,
            else => |e| return e,
        };
    }
};

const testing = std.testing;

/// Runs one exchange against what a server would have sent.
fn replay(arena: Allocator, frames: []const u8, body: []const u8, limit: usize, sent: *Io.Writer.Allocating) !Reply {
    var in: Io.Reader = .fixed(frames);
    var session: Session = .init(testing.allocator, &in, &sent.writer, null);
    defer session.deinit();
    return session.exchange(arena, &.{.{ .name = ":method", .value = "POST" }}, body, limit);
}

const settings = "\x00\x00\x00\x04\x00\x00\x00\x00\x00";
/// `:status: 200`, not the end.
const ok = "\x00\x00\x01\x01\x04\x00\x00\x00\x01\x88";
/// `a: b`, the end.
const trailers = "\x00\x00\x05\x01\x05\x00\x00\x00\x01\x00\x01a\x01b";

test "headers, padded data and trailers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sent: Io.Writer.Allocating = .init(testing.allocator);
    defer sent.deinit();
    const reply = try replay(arena.allocator(), settings ++
        "\x00\x00\x08\x06\x00\x00\x00\x00\x0012345678" ++ // PING
        "\x00\x00\x05\x01\x04\x00\x00\x00\x01\x08\x03100" ++ // an interim reply
        "\x00\x00\x01\x01\x00\x00\x00\x00\x01\x88" ++ "\x00\x00\x04\x09\x04\x00\x00\x00\x01\x00\x01c\x00" ++
        "\x00\x00\x06\x00\x08\x00\x00\x00\x01\x02abc\x00\x00" ++
        "\x00\x00\x02\x00\x00\x00\x00\x00\x01de" ++
        trailers, "hi", 100, &sent);
    try testing.expectEqualStrings("200", find(reply.headers, ":status").?);
    try testing.expectEqualStrings("", find(reply.headers, "c").?);
    try testing.expectEqualStrings("abcde", reply.body);
    try testing.expectEqualStrings("b", find(reply.trailers, "a").?);
    try testing.expect(!reply.truncated);

    const got = sent.written();
    try testing.expect(std.mem.startsWith(u8, got, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"));
    try testing.expect(std.mem.indexOf(u8, got, "\x00\x00\x02\x00\x01\x00\x00\x00\x01hi") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\x00\x00\x08\x06\x01\x00\x00\x00\x0012345678") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\x00\x00\x00\x04\x01\x00\x00\x00\x00") != null);
}

test "a large body waits for the server to make room" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sent: Io.Writer.Allocating = .init(testing.allocator);
    defer sent.deinit();
    const body = "x" ** (default_window + 10);
    // The server allows more on the stream, then on the connection.
    const update = "\x00\x00\x04\x08\x00\x00\x00\x00";
    _ = try replay(arena.allocator(), settings ++ update ++ "\x01\x00\x00\x00\x40" ++
        update ++ "\x00\x00\x00\x00\x40" ++ ok ++ trailers, body, 100, &sent);
    try testing.expectEqual(body.len, std.mem.count(u8, sent.written(), "x"));
    // Exactly the ten bytes that did not fit, in a frame that ends the stream.
    try testing.expect(std.mem.endsWith(u8, sent.written(), "\x00\x00\x0a\x00\x01\x00\x00\x00\x01" ++ "x" ** 10));
}

test "a body over the limit is cut off and refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sent: Io.Writer.Allocating = .init(testing.allocator);
    defer sent.deinit();
    const reply = try replay(arena.allocator(), settings ++ ok ++ "\x00\x00\x05\x00\x00\x00\x00\x00\x01abcde", "", 3, &sent);
    try testing.expectEqualStrings("abc", reply.body);
    try testing.expect(reply.truncated);
    try testing.expect(std.mem.endsWith(u8, sent.written(), "\x00\x00\x04\x03\x00\x00\x00\x00\x01\x00\x00\x00\x08"));
}

test "broken and hostile servers are errors" {
    const cases = [_]struct { Error, []const u8 }{
        .{ error.HttpConnectionClosing, "" },
        .{ error.HttpConnectionClosing, settings ++ ok },
        .{ error.NotHttp2, "HTTP/1.1 400 Bad Request\r\n\r\n" },
        .{ error.NotHttp2, ok },
        .{ error.Http2ProtocolError, settings ++ "\xff\xff\xff\x00\x00\x00\x00\x00\x01" },
        .{ error.Http2ProtocolError, settings ++ "\x00\x00\x01\x00\x01\x00\x00\x00\x01a" },
        .{ error.Http2ProtocolError, settings ++ ok ++ "\x00\x00\x01\x00\x08\x00\x00\x00\x01\x05" },
        .{ error.Http2ProtocolError, settings ++ "\x00\x00\x00\x01\x00\x00\x00\x00\x01" ++ settings },
        .{ error.InvalidHeaderBlock, settings ++ "\x00\x00\x01\x01\x04\x00\x00\x00\x01\x80" },
        .{ error.Http2GoAway, settings ++ "\x00\x00\x08\x07\x00\x00\x00\x00\x00" ++ "\x00" ** 8 },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var sent: Io.Writer.Allocating = .init(testing.allocator);
        defer sent.deinit();
        try testing.expectError(case[0], replay(arena.allocator(), case[1], "", 100, &sent));
    }
}

test "a reset is reported with its code" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var sent: Io.Writer.Allocating = .init(testing.allocator);
    defer sent.deinit();
    const reply = try replay(arena.allocator(), settings ++ "\x00\x00\x04\x03\x00\x00\x00\x00\x01\x00\x00\x00\x07", "", 100, &sent);
    try testing.expectEqual(7, reply.reset);
}

test "a failed TLS handshake cleans up after itself" {
    var server: @import("http.zig").TestServer = undefined;
    try server.start("HTTP/1.1 400 Bad Request\r\n\r\n");
    defer server.stop();
    // The canned server waits for the end of a head that TLS never sends.
    var buf: [64]u8 = undefined;
    const uri = try std.Uri.parse(try std.fmt.bufPrint(&buf, "https://127.0.0.1:{d}", .{server.server.socket.address.getPort()}));
    var connection: Connection = undefined;
    var opening = try testing.io.concurrent(Connection.open, .{ &connection, testing.allocator, testing.io, uri });
    try testing.io.sleep(.fromMilliseconds(300), .awake);
    try testing.expectError(error.Canceled, opening.cancel(testing.io));
}
