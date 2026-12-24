//! One HTTP exchange: validate what the user typed, send it, collect the
//! response. Knows nothing about the UI.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Client = std.http.Client;

pub const Method = std.http.Method;

/// Bodies are held in memory to be displayed, so they are cut off here.
pub const max_body = 8 * 1024 * 1024;

/// What the user typed, unvalidated.
pub const Draft = struct {
    method: Method = .GET,
    url: []const u8,
    /// One `Name: value` per line. Blank lines are ignored.
    headers: []const u8 = "",
    body: []const u8 = "",
};

/// A request that is safe to hand to `std.http.Client`, which asserts on
/// malformed input rather than returning an error.
pub const Request = struct {
    method: Method,
    uri: std.Uri,
    standard: Client.Request.Headers,
    extra: []const std.http.Header,
    body: []const u8,
};

pub const Response = struct {
    status: u16,
    reason: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    /// The body was longer than `max_body`.
    truncated: bool,
    elapsed_ms: i64,

    pub fn header(self: Response, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const DraftError = error{
    MissingUrl,
    InvalidUrl,
    UnsupportedScheme,
    InvalidHeader,
    ManagedHeader,
    BodyNotAllowed,
    OutOfMemory,
};

/// Validates a draft. Everything returned lives in `arena`.
pub fn prepare(arena: Allocator, draft: Draft) DraftError!Request {
    const uri = try parseUrl(arena, draft.url);
    if (draft.body.len > 0 and !draft.method.requestHasBody()) return error.BodyNotAllowed;

    var standard: Client.Request.Headers = .{ .user_agent = .{ .override = "magellan" } };
    var extra: std.ArrayList(std.http.Header) = .empty;

    var lines = std.mem.splitScalar(u8, draft.headers, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
        const name = std.mem.trimEnd(u8, line[0..colon], " \t");
        const value = try arena.dupe(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"));
        if (!isToken(name)) return error.InvalidHeader;
        for (value) |c| {
            if ((c < 0x20 and c != '\t') or c == 0x7f) return error.InvalidHeader;
        }

        // The client writes these itself; a second copy would corrupt framing.
        if (std.ascii.eqlIgnoreCase(name, "content-length") or
            std.ascii.eqlIgnoreCase(name, "transfer-encoding")) return error.ManagedHeader;

        // Headers with a client default must replace it, not duplicate it.
        if (standardField(&standard, name)) |field| {
            field.* = .{ .override = value };
        } else {
            try extra.append(arena, .{ .name = try arena.dupe(u8, name), .value = value });
        }
    }

    if (draft.body.len > 0 and standard.content_type == .default and
        try std.json.validate(arena, draft.body))
    {
        standard.content_type = .{ .override = "application/json" };
    }

    return .{
        .method = draft.method,
        .uri = uri,
        .standard = standard,
        .extra = extra.items,
        .body = try arena.dupe(u8, draft.body),
    };
}

fn standardField(h: *Client.Request.Headers, name: []const u8) ?*Client.Request.Headers.Value {
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(name, "host")) return &h.host;
    if (eql(name, "authorization")) return &h.authorization;
    if (eql(name, "user-agent")) return &h.user_agent;
    if (eql(name, "connection")) return &h.connection;
    if (eql(name, "accept-encoding")) return &h.accept_encoding;
    if (eql(name, "content-type")) return &h.content_type;
    return null;
}

/// RFC 9110 `token`, the grammar for a header name.
fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and
            std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return true;
}

/// Accepts a URL without a scheme: loopback hosts get http, the rest https.
fn parseUrl(arena: Allocator, typed: []const u8) DraftError!std.Uri {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    if (trimmed.len == 0) return error.MissingUrl;

    var full: std.ArrayList(u8) = .empty;
    if (std.mem.indexOf(u8, trimmed, "://") == null or
        std.mem.indexOfAny(u8, trimmed, "/?#").? < std.mem.indexOf(u8, trimmed, "://").?)
    {
        try full.appendSlice(arena, if (isLoopback(trimmed)) "http://" else "https://");
    }
    for (trimmed) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidUrl;
        // Spaces and non-ASCII are typed as-is and go on the wire encoded.
        if (c == ' ' or c >= 0x80) {
            try full.print(arena, "%{X:0>2}", .{c});
        } else {
            try full.append(arena, c);
        }
    }

    const uri = std.Uri.parse(full.items) catch return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.UnsupportedScheme;
    const host = uri.host orelse return error.InvalidUrl;
    if (host.isEmpty()) return error.InvalidUrl;
    return uri;
}

fn isLoopback(url: []const u8) bool {
    if (std.mem.startsWith(u8, url, "[::1]")) return true;
    const end = std.mem.indexOfAny(u8, url, ":/?#") orelse url.len;
    const host = url[0..end];
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    const ip = Io.net.Ip4Address.parse(host, 0) catch return false;
    return ip.bytes[0] == 127;
}

/// Sends the request and reads the whole response into `arena`. `gpa` backs
/// the connection and must be thread-safe. Redirects are returned, not
/// followed, so the user sees what the server said.
pub fn send(gpa: Allocator, arena: Allocator, io: Io, request: Request) !Response {
    const started: Io.Timestamp = .now(io, .awake);

    var client: Client = .{ .allocator = gpa, .io = io, .read_buffer_size = 64 * 1024 };
    defer client.deinit();

    var req = try client.request(request.method, request.uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = request.standard,
        .extra_headers = request.extra,
    });
    defer {
        // Otherwise `deinit` drains the rest of a truncated body.
        if (req.connection) |c| c.closing = true;
        req.deinit();
    }

    if (request.method.requestHasBody()) {
        req.transfer_encoding = .{ .content_length = request.body.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(request.body);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var response = try req.receiveHead(&.{});

    // The head points into the connection buffer, which the body overwrites.
    const reason = try arena.dupe(u8, response.head.reason);
    var headers: std.ArrayList(std.http.Header) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        try headers.append(arena, .{
            .name = try arena.dupe(u8, h.name),
            .value = try arena.dupe(u8, h.value),
        });
    }

    const status = response.head.status;
    const has_body = request.method.responseHasBody() and
        status != .no_content and status != .not_modified;

    // Content-Length counts compressed bytes, and chunked bodies ignore it.
    const expected = if (response.head.transfer_encoding == .none and
        response.head.content_encoding == .identity) response.head.content_length else null;

    var out: Io.Writer.Allocating = .init(arena);
    var truncated = false;
    if (has_body) {
        const window: usize = switch (response.head.content_encoding) {
            .identity => 0,
            .deflate, .gzip => std.compress.flate.max_window_len,
            .zstd => std.compress.zstd.default_window_len,
            .compress => return error.HttpContentEncodingUnsupported,
        };
        const window_buffer = try gpa.alloc(u8, window);
        defer gpa.free(window_buffer);

        var transfer_buffer: [4096]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, window_buffer);
        // Read one byte past the limit to tell "exactly full" from "too long".
        while (out.written().len <= max_body) {
            const room = max_body + 1 - out.written().len;
            _ = reader.stream(&out.writer, .limited(room)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
                error.WriteFailed => return error.OutOfMemory,
            };
        }
        truncated = out.written().len > max_body;

        // The reader treats an early close as the end of the body.
        if (!truncated and expected != null and out.written().len < expected.?)
            return error.ResponseIncomplete;
    }

    return .{
        .status = @intFromEnum(status),
        .reason = reason,
        .headers = headers.items,
        .body = out.written()[0..@min(out.written().len, max_body)],
        .truncated = truncated,
        .elapsed_ms = started.untilNow(io, .awake).toMilliseconds(),
    };
}

/// A sentence for the user. Unlisted errors fall back to their name.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingUrl => "Enter a URL first.",
        error.InvalidUrl => "That URL is not valid.",
        error.UnsupportedScheme => "Only http and https URLs are supported.",
        error.InvalidHeader => "Each header needs its own line, as Name: value.",
        error.ManagedHeader => "Content-Length and Transfer-Encoding are set for you. Remove them.",
        error.BodyNotAllowed => "This method is sent without a body. Clear the body or pick POST, PUT or PATCH.",
        error.ConnectionRefused => "Connection refused. Is the server running?",
        error.UnknownHostName, error.NoAddressReturned => "Host not found.",
        error.NetworkUnreachable, error.HostUnreachable => "Host unreachable.",
        error.ConnectionResetByPeer => "The server reset the connection.",
        error.HttpConnectionClosing => "The server closed the connection without answering.",
        error.TlsInitializationFailed => "TLS handshake failed. The certificate may not be trusted.",
        error.CertificateBundleLoadFailure => "Could not load the system certificates.",
        error.HttpHeadersInvalid => "The server did not answer with valid HTTP/1.1.",
        error.HttpContentEncodingUnsupported => "The response uses an unsupported compression.",
        error.ResponseIncomplete, error.HttpChunkTruncated => "The connection closed before the whole response arrived.",
        error.OutOfMemory => "Out of memory.",
        else => @errorName(err),
    };
}

/// A request running on another thread. Poll `done`, then read `outcome`.
pub const Job = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    request: Request,
    future: Io.Future(void),
    done: std.atomic.Value(bool) = .init(false),
    outcome: anyerror!Response = error.Pending,

    pub fn start(gpa: Allocator, io: Io, draft: Draft) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .request = undefined,
            .future = undefined,
        };
        errdefer job.arena.deinit();
        job.request = try prepare(job.arena.allocator(), draft);
        job.future = try io.concurrent(run, .{job});
        return job;
    }

    fn run(job: *Job) void {
        job.outcome = send(job.gpa, job.arena.allocator(), job.io, job.request);
        job.done.store(true, .release);
    }

    pub fn isDone(job: *const Job) bool {
        return job.done.load(.acquire);
    }

    /// Cancels the request if it is still running, then frees everything,
    /// including the response.
    pub fn destroy(job: *Job) void {
        job.future.cancel(job.io);
        job.arena.deinit();
        job.gpa.destroy(job);
    }
};

const testing = std.testing;

fn testPrepare(arena: *std.heap.ArenaAllocator, draft: Draft) DraftError!Request {
    return prepare(arena.allocator(), draft);
}

test "a URL without a scheme gets one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_][3][]const u8{
        .{ "example.com/a", "https", "example.com" },
        .{ "localhost:8080", "http", "localhost" },
        .{ "127.0.0.1/x", "http", "127.0.0.1" },
        .{ "127.example.com", "https", "127.example.com" },
        .{ "localhost.evil.com", "https", "localhost.evil.com" },
        .{ "http://example.com", "http", "example.com" },
        .{ "example.com/?next=http://other.com", "https", "example.com" },
    };
    for (cases) |case| {
        const r = try testPrepare(&arena, .{ .url = case[0] });
        try testing.expectEqualStrings(case[1], r.uri.scheme);
        try testing.expectEqualStrings(case[2], r.uri.host.?.percent_encoded);
    }
}

test "spaces and non-ASCII in a URL are encoded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try testPrepare(&arena, .{ .url = "example.com/a b/é" });
    try testing.expectEqualStrings("/a%20b/%C3%A9", r.uri.path.percent_encoded);
}

test "bad drafts are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const url = "http://x";
    try testing.expectError(error.MissingUrl, testPrepare(&arena, .{ .url = "  " }));
    try testing.expectError(error.InvalidUrl, testPrepare(&arena, .{ .url = "http://" }));
    try testing.expectError(error.InvalidUrl, testPrepare(&arena, .{ .url = "http://x/\x01" }));
    try testing.expectError(error.UnsupportedScheme, testPrepare(&arena, .{ .url = "ftp://x" }));
    try testing.expectError(error.InvalidHeader, testPrepare(&arena, .{ .url = url, .headers = "nope" }));
    try testing.expectError(error.InvalidHeader, testPrepare(&arena, .{ .url = url, .headers = ": v" }));
    try testing.expectError(error.InvalidHeader, testPrepare(&arena, .{ .url = url, .headers = "a b: v" }));
    try testing.expectError(error.InvalidHeader, testPrepare(&arena, .{ .url = url, .headers = "a: v\rx: y" }));
    try testing.expectError(error.ManagedHeader, testPrepare(&arena, .{ .url = url, .headers = "content-length: 3" }));
    try testing.expectError(error.BodyNotAllowed, testPrepare(&arena, .{ .url = url, .body = "x" }));
}

test "default headers are replaced and JSON gets a content type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const json = try testPrepare(&arena, .{
        .method = .POST,
        .url = "http://x",
        .headers = "Authorization: Bearer a:b\n\nX-Id: 1",
        .body = "{\"a\":1}",
    });
    try testing.expectEqualStrings("Bearer a:b", json.standard.authorization.override);
    try testing.expectEqualStrings("application/json", json.standard.content_type.override);
    try testing.expectEqual(1, json.extra.len);
    try testing.expectEqualStrings("X-Id", json.extra[0].name);

    const plain = try testPrepare(&arena, .{ .method = .POST, .url = "http://x", .body = "hi there" });
    try testing.expect(plain.standard.content_type == .default);
}

/// A server that answers one connection with canned bytes.
pub const TestServer = struct {
    server: Io.net.Server,
    future: Io.Future(void) = undefined,
    reply: []const u8,
    received: [4096]u8 = undefined,
    received_len: usize = 0,

    pub fn start(self: *TestServer, reply: []const u8) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .server = try address.listen(testing.io, .{}), .reply = reply };
        self.future = try testing.io.concurrent(serve, .{self});
    }

    pub fn stop(self: *TestServer) void {
        self.future.cancel(testing.io);
        self.server.deinit(testing.io);
    }

    /// Waits for the exchange to finish and returns the raw request.
    pub fn request(self: *TestServer) []const u8 {
        self.future.await(testing.io);
        return self.received[0..self.received_len];
    }

    pub fn url(self: *const TestServer, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "127.0.0.1:{d}/x", .{self.server.socket.address.getPort()}) catch unreachable;
    }

    fn serve(self: *TestServer) void {
        self.exchange() catch {};
    }

    fn exchange(self: *TestServer) !void {
        const io = testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var need: usize = 0;
        while (true) {
            const seen = self.received[0..self.received_len];
            if (std.mem.indexOf(u8, seen, "\r\n\r\n")) |end| {
                if (std.mem.indexOf(u8, seen, "content-length: ")) |at| {
                    const rest = seen[at + "content-length: ".len ..];
                    need = try std.fmt.parseInt(usize, rest[0..std.mem.indexOf(u8, rest, "\r\n").?], 10);
                }
                if (seen.len >= end + 4 + need) break;
            }
            self.received[self.received_len] = try reader.interface.takeByte();
            self.received_len += 1;
        }
        // An empty reply stands for a server that never answers.
        if (self.reply.len == 0) return io.sleep(.fromMilliseconds(60_000), .awake);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(self.reply);
        try writer.interface.flush();
    }
};

fn exchange(arena: *std.heap.ArenaAllocator, server: *TestServer, draft: Draft) !Response {
    var url_buffer: [64]u8 = undefined;
    var d = draft;
    d.url = server.url(&url_buffer);
    return send(testing.allocator, arena.allocator(), testing.io, try prepare(arena.allocator(), d));
}

test "a POST reaches the server and the response comes back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 201 Created\r\nX-Id: 7\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n");
    defer server.stop();

    const r = try exchange(&arena, &server, .{ .method = .POST, .url = "", .headers = "X-Key: k", .body = "[1]" });
    try testing.expectEqual(201, r.status);
    try testing.expectEqualStrings("Created", r.reason);
    try testing.expectEqualStrings("abcde", r.body);
    try testing.expectEqualStrings("7", r.header("x-id").?);
    try testing.expect(!r.truncated);

    const got = server.request();
    try testing.expect(std.mem.startsWith(u8, got, "POST /x HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, got, "X-Key: k\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "content-type: application/json\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n[1]"));
}

test "redirects are shown, not followed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    const r = try exchange(&arena, &server, .{ .url = "" });
    try testing.expectEqual(302, r.status);
    try testing.expectEqualStrings("http://127.0.0.1:1/", r.header("location").?);
}

test "HEAD does not wait for a body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n");
    defer server.stop();
    const r = try exchange(&arena, &server, .{ .method = .HEAD, .url = "" });
    try testing.expectEqual(200, r.status);
    try testing.expectEqual(0, r.body.len);
}

test "a body over the limit is cut off" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const head = "HTTP/1.1 200 OK\r\n\r\n";
    const reply = try testing.allocator.alloc(u8, head.len + max_body + 1000);
    defer testing.allocator.free(reply);
    @memset(reply, 'a');
    @memcpy(reply[0..head.len], head);
    var server: TestServer = undefined;
    try server.start(reply);
    defer server.stop();
    const r = try exchange(&arena, &server, .{ .url = "" });
    try testing.expectEqual(max_body, r.body.len);
    try testing.expect(r.truncated);
}

test "destroying a job cancels a server that never answers" {
    var server: TestServer = undefined;
    try server.start("");
    defer server.stop();
    var url_buffer: [64]u8 = undefined;
    const job = try Job.start(testing.allocator, testing.io, .{ .url = server.url(&url_buffer) });
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(!job.isDone());
    job.destroy();
}

test "a gzip body is unpacked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 32\r\n\r\n" ++
        "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\xab\x56\xaa\xca\x2c\x50" ++
        "\xb2\x2a\x29\x2a\x4d\xad\x05\x00\x03\x7c\xa5\x19\x0c\x00\x00\x00");
    defer server.stop();
    const r = try exchange(&arena, &server, .{ .url = "" });
    try testing.expectEqualStrings("{\"zip\":true}", r.body);
}

test "broken responses are errors, not crashes" {
    const replies = [_][]const u8{
        "not http at all\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: nope\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
        "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\n\r\nnope",
        "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\nContent-Length: 1\r\n\r\nx",
        "HTTP/1.1 200",
    };
    for (replies) |reply| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var server: TestServer = undefined;
        try server.start(reply);
        defer server.stop();
        if (exchange(&arena, &server, .{ .url = "" })) |r| {
            std.debug.print("accepted {s} as {d}\n", .{ reply, r.status });
            return error.TestUnexpectedResult;
        } else |err| try testing.expect(describe(err).len > 0);
    }
}

test "204 has no body and repeated headers are all kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 204 No Content\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n\r\n");
    defer server.stop();
    const r = try exchange(&arena, &server, .{ .method = .DELETE, .url = "" });
    try testing.expectEqual(204, r.status);
    try testing.expectEqual(0, r.body.len);
    try testing.expectEqual(2, r.headers.len);
    try testing.expectEqualStrings("b=2", r.headers[1].value);
    try testing.expect(std.mem.startsWith(u8, server.request(), "DELETE /x "));
}

test "a header the user sets is sent once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    _ = try exchange(&arena, &server, .{
        .method = .POST,
        .url = "",
        .headers = "User-Agent: mine\nHost: other.test\nContent-Type: text/plain",
        .body = "{}",
    });
    const got = try std.ascii.allocLowerString(arena.allocator(), server.request());
    inline for (.{ "user-agent: mine", "host: other.test", "content-type: text/plain" }) |line| {
        const name = line[0..comptime std.mem.indexOfScalar(u8, line, ':').?];
        try testing.expectEqual(1, std.mem.count(u8, got, "\r\n" ++ name ++ ":"));
        try testing.expect(std.mem.indexOf(u8, got, "\r\n" ++ line ++ "\r\n") != null);
    }
}

test "every method that takes a body can send an empty one" {
    for ([_]Method{ .POST, .PUT, .PATCH }) |method| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var server: TestServer = undefined;
        try server.start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        defer server.stop();
        const r = try exchange(&arena, &server, .{ .method = method, .url = "" });
        try testing.expectEqual(200, r.status);
        try testing.expect(std.mem.indexOf(u8, server.request(), "content-length: 0\r\n") != null);
    }
}

fn prepareAndFree(gpa: Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try prepare(arena.allocator(), .{
        .method = .POST,
        .url = "example.com/a b",
        .headers = "A: 1\nB: 2",
        .body = "{\"a\":[1]}",
    });
}

test "prepare survives running out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, prepareAndFree, .{});
}
