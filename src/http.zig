//! One HTTP exchange: validate what the user typed, send it, collect the
//! response. Knows nothing about the UI.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Client = std.http.Client;

pub const Method = std.http.Method;

/// Bodies are held in memory, so a server that never stops is cut off here.
/// This is only the default, see `Request.limit`.
pub const max_body = 256 * 1024 * 1024;

/// An HTTP request as typed, unvalidated.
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
    /// A 301 or 302 repeats a POST, instead of continuing as a GET.
    keeps_post: bool = false,
    /// The response body is cut off after this many bytes.
    limit: usize = max_body,
};

pub const Response = struct {
    status: u16,
    reason: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    /// The body was longer than the limit of the request.
    truncated: bool,
    elapsed_ms: i64,
    /// The status is a gRPC code instead of an HTTP one.
    grpc: bool = false,
    /// The answer is an error that the status does not show.
    failed: bool = false,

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
    if (draft.body.len > 0 and draft.method == .HEAD) return error.BodyNotAllowed;

    var standard: Client.Request.Headers = .{ .user_agent = .{ .override = "magellan" } };
    var extra: std.ArrayList(std.http.Header) = .empty;

    var lines: HeaderLines = .init(draft.headers);
    while (try lines.next()) |h| {
        const name = h.name;
        const value = try arena.dupe(u8, h.value);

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

/// Reads the headers the user typed, one `Name: value` per line.
pub const HeaderLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn init(text: []const u8) HeaderLines {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn next(self: *HeaderLines) error{InvalidHeader}!?std.http.Header {
        while (self.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
            const name = std.mem.trimEnd(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (!isToken(name)) return error.InvalidHeader;
            for (value) |c| {
                if ((c < 0x20 and c != '\t') or c == 0x7f) return error.InvalidHeader;
            }
            return .{ .name = name, .value = value };
        }
        return null;
    }
};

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
pub fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and
            std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return true;
}

/// Accepts a URL without a scheme: loopback hosts get http, the rest https.
pub fn parseUrl(arena: Allocator, typed: []const u8) DraftError!std.Uri {
    const trimmed = std.mem.trim(u8, typed, " \t\r\n");
    if (trimmed.len == 0) return error.MissingUrl;

    var full: std.ArrayList(u8) = .empty;
    if (std.mem.indexOf(u8, trimmed, "://") == null or
        std.mem.indexOfAny(u8, trimmed, "/?#").? < std.mem.indexOf(u8, trimmed, "://").?)
    {
        try full.appendSlice(arena, if (isLoopback(trimmed)) "http://" else "https://");
    }
    try appendEncoded(arena, &full, trimmed);

    const uri = std.Uri.parse(full.items) catch return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.UnsupportedScheme;
    const host = uri.host orelse return error.InvalidUrl;
    if (host.isEmpty()) return error.InvalidUrl;
    return uri;
}

/// Spaces and non-ASCII are typed as-is and go on the wire encoded.
fn appendEncoded(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) DraftError!void {
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) return error.InvalidUrl;
        if (c == ' ' or c >= 0x80) {
            try out.print(arena, "%{X:0>2}", .{c});
        } else {
            try out.append(arena, c);
        }
    }
}

pub fn isRedirect(response: Response) bool {
    return switch (response.status) {
        301, 302, 303, 307, 308 => !response.grpc and response.header("location") != null,
        else => false,
    };
}

/// The request a redirect asks for. Everything returned lives in `arena`,
/// apart from the request and response passed in.
pub fn follow(arena: Allocator, request: Request, response: Response) (DraftError || error{NotARedirect})!Request {
    if (!isRedirect(response)) return error.NotARedirect;
    const location = response.header("location").?;
    const uri = try resolve(arena, request.uri, location);

    // As browsers do: 303 always asks for a GET, and so in practice do 301
    // and 302 after a POST. 307 and 308 repeat the request.
    const to_get = switch (response.status) {
        303 => request.method != .HEAD,
        301, 302 => request.method == .POST and !request.keeps_post,
        else => false,
    };
    // Any header can hold a key, so another server only gets the harmless
    // ones. An AWS signature is only valid for the URL it was made for.
    const trusted = sameOrigin(request.uri, uri) and !isAwsSigned(request);

    var standard: Client.Request.Headers = if (trusted) request.standard else .{
        .user_agent = request.standard.user_agent,
        .accept_encoding = request.standard.accept_encoding,
        .content_type = request.standard.content_type,
    };
    if (to_get) standard.content_type = .default;
    inline for (std.meta.fields(Client.Request.Headers)) |field| switch (@field(standard, field.name)) {
        .override => |value| @field(standard, field.name) = .{ .override = try arena.dupe(u8, value) },
        else => {},
    };

    var extra: std.ArrayList(std.http.Header) = .empty;
    for (request.extra) |h| {
        const about_body = std.ascii.startsWithIgnoreCase(h.name, "content-");
        const harmless = about_body or std.ascii.eqlIgnoreCase(h.name, "accept") or
            std.ascii.eqlIgnoreCase(h.name, "accept-language");
        if ((to_get and about_body) or (!trusted and !harmless)) continue;
        try extra.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
    }
    return .{
        .method = if (to_get) .GET else request.method,
        .uri = uri,
        .standard = standard,
        .extra = extra.items,
        .body = if (to_get) "" else try arena.dupe(u8, request.body),
        .keeps_post = request.keeps_post,
        .limit = request.limit,
    };
}

/// Where a `Location` leads, which can be relative to the request.
fn resolve(arena: Allocator, base: std.Uri, location: []const u8) DraftError!std.Uri {
    for ([_][]const u8{ "http://", "https://" }) |scheme|
        if (std.ascii.startsWithIgnoreCase(location, scheme)) return parseUrl(arena, location);
    var text: std.ArrayList(u8) = .empty;
    try appendEncoded(arena, &text, location);
    const base_path = switch (base.path) {
        .raw, .percent_encoded => |path| path.len,
    };
    const buffer = try arena.alloc(u8, text.items.len + base_path + text.items.len + 1);
    @memcpy(buffer[0..text.items.len], text.items);
    var rest = buffer;
    const uri = std.Uri.resolveInPlace(base, text.items.len, &rest) catch return error.InvalidUrl;
    return parseUrl(arena, try formatUrl(arena, uri));
}

pub fn formatUrl(arena: Allocator, uri: std.Uri) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{f}", .{uri.fmt(.{
        .scheme = true,
        .authentication = true,
        .authority = true,
        .path = true,
        .query = true,
        .port = true,
    })});
}

fn sameOrigin(a: std.Uri, b: std.Uri) bool {
    return std.ascii.eqlIgnoreCase(a.scheme, b.scheme) and portOf(a) == portOf(b) and
        std.ascii.eqlIgnoreCase(a.host.?.percent_encoded, b.host.?.percent_encoded); // parseUrl
}

fn portOf(uri: std.Uri) u16 {
    return uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
}

pub fn isAwsSigned(request: Request) bool {
    return switch (request.standard.authorization) {
        .override => |value| std.mem.startsWith(u8, value, "AWS4-"),
        else => false,
    };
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
/// followed, so the user sees what the server said. See `follow`.
pub fn send(gpa: Allocator, arena: Allocator, io: Io, request: Request) !Response {
    return sendWith(gpa, arena, io, request, {});
}

/// Like `send`, but what lasts goes to a session, if there is one, together
/// with the response so far. It finishes the response. If the server agrees to
/// switch protocols, `session.run` gets the connection. If it answers with
/// server-sent events, `session.stream` gets the body.
pub fn sendWith(gpa: Allocator, arena: Allocator, io: Io, request: Request, session: anytype) !Response {
    const started: Io.Timestamp = .now(io, .awake);

    var client: Client = .{ .allocator = gpa, .io = io, .read_buffer_size = 64 * 1024 };
    defer client.deinit();

    // The client refuses to send a body with methods that rarely have one. For
    // those, the length is an ordinary header and the body goes after the head.
    const unusual_body = request.body.len > 0 and !request.method.requestHasBody();
    var length_buffer: [20]u8 = undefined;
    const extra = if (!unusual_body) request.extra else try std.mem.concat(arena, std.http.Header, &.{
        request.extra,
        &.{.{ .name = "content-length", .value = std.fmt.bufPrint(&length_buffer, "{d}", .{request.body.len}) catch unreachable }},
    });

    var req = try client.request(request.method, request.uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = request.standard,
        .extra_headers = extra,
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
        try req.sendBodilessUnflushed();
        try req.connection.?.writer().writeAll(request.body);
        try req.connection.?.flush();
    }

    var response = try receiveHead(arena, &req);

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
    const head: Response = .{
        .status = @intFromEnum(status),
        .reason = reason,
        .headers = headers.items,
        .body = "",
        .truncated = false,
        .elapsed_ms = 0,
    };
    if (comptime hasMethod(@TypeOf(session), "run")) if (status == .switching_protocols) {
        var switched = try session.run(req.connection.?, head);
        switched.elapsed_ms = started.untilNow(io, .awake).toMilliseconds();
        return switched;
    };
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
        if (comptime hasMethod(@TypeOf(session), "stream")) if (status.class() == .success and isEventStream(head)) {
            var streamed = session.stream(reader, head) catch |err|
                return if (err == error.ReadFailed) response.bodyErr() orelse err else err;
            streamed.elapsed_ms = started.untilNow(io, .awake).toMilliseconds();
            return streamed;
        };
        // Read one byte past the limit to tell "exactly full" from "too long".
        while (out.written().len <= request.limit) {
            const room = request.limit + 1 - out.written().len;
            _ = reader.stream(&out.writer, .limited(room)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
                error.WriteFailed => return error.OutOfMemory,
            };
        }
        truncated = out.written().len > request.limit;

        // The reader treats an early close as the end of the body.
        if (!truncated and expected != null and out.written().len < expected.?)
            return error.ResponseIncomplete;
    }

    return .{
        .status = @intFromEnum(status),
        .reason = reason,
        .headers = headers.items,
        .body = out.written()[0..@min(out.written().len, request.limit)],
        .truncated = truncated,
        .elapsed_ms = started.untilNow(io, .awake).toMilliseconds(),
    };
}

/// Does what `req.receiveHead` does here, but gets along with a
/// `Content-Encoding: none`. That is no real encoding, but some servers say it
/// for a body that is not compressed, and `std` refuses the whole response.
fn receiveHead(arena: Allocator, req: *Client.Request) !Client.Response {
    while (true) {
        const bytes = try req.reader.receiveHead();
        // Only the copy is changed, so the header is still shown.
        const copy = try arena.dupe(u8, bytes);
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, copy, at, "\r\n")) |end| : (at = end + 2) {
            const line = copy[at..end];
            const name = "content-encoding";
            if (!std.ascii.startsWithIgnoreCase(line, name ++ ":")) continue;
            const value = std.mem.trim(u8, line[name.len + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(value, "none")) line[0] = '-';
        }
        var head = Client.Response.Head.parse(copy) catch return error.HttpHeadersInvalid;
        head.bytes = bytes;
        if (head.status == .@"continue" and req.handle_continue) continue;

        const bodiless = req.method == .HEAD or head.status.class() == .informational or
            head.status == .no_content or head.status == .not_modified;
        if (!bodiless and !req.accept_encoding[@intFromEnum(head.content_encoding)])
            return error.HttpContentEncodingUnsupported;
        req.response_transfer_encoding = head.transfer_encoding;
        req.response_content_length = head.content_length;
        return .{ .request = req, .head = head };
    }
}

fn hasMethod(comptime Session: type, comptime name: []const u8) bool {
    return Session != void and @hasDecl(Session, name);
}

fn isEventStream(response: Response) bool {
    return std.ascii.startsWithIgnoreCase(response.header("content-type") orelse "", "text/event-stream");
}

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
    try testing.expectError(error.BodyNotAllowed, testPrepare(&arena, .{ .method = .HEAD, .url = url, .body = "x" }));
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
    /// Answers a second client, if set after `start` and before the first one.
    second: []const u8 = "",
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

    /// Waits for the exchanges to finish and returns the last raw request.
    pub fn request(self: *TestServer) []const u8 {
        self.future.await(testing.io);
        return self.received[0..self.received_len];
    }

    pub fn url(self: *const TestServer, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "127.0.0.1:{d}/x", .{self.server.socket.address.getPort()}) catch unreachable;
    }

    fn serve(self: *TestServer) void {
        self.exchange(self.reply) catch {};
        if (self.second.len > 0) self.exchange(self.second) catch {};
    }

    fn exchange(self: *TestServer, reply: []const u8) !void {
        const io = testing.io;
        self.received_len = 0;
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
        if (reply.len == 0) return io.sleep(.fromMilliseconds(60_000), .awake);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(reply);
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

test "GET, DELETE and OPTIONS can send a body" {
    for ([_]Method{ .GET, .DELETE, .OPTIONS }) |method| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var server: TestServer = undefined;
        try server.start("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        defer server.stop();
        const r = try exchange(&arena, &server, .{ .method = method, .url = "", .headers = "X-Key: k", .body = "{\"ids\":[1]}" });
        try testing.expectEqualStrings("ok", r.body);
        const got = server.request();
        try testing.expect(std.mem.startsWith(u8, got, @tagName(method)));
        try testing.expectEqual(1, std.mem.count(u8, got, "content-length: 11\r\n"));
        try testing.expect(std.mem.indexOf(u8, got, "content-type: application/json\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n{\"ids\":[1]}"));
    }
}

fn redirect(arena: *std.heap.ArenaAllocator, status: u16, location: []const u8) Response {
    const headers = arena.allocator().create([1]std.http.Header) catch @panic("OOM");
    headers[0] = .{ .name = "Location", .value = location };
    return .{ .status = status, .reason = "", .headers = headers, .body = "", .truncated = false, .elapsed_ms = 0 };
}

test "a redirect can be relative and only keeps the method when it should" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { Method, u16, []const u8, Method, []const u8 }{
        .{ .GET, 302, "/new?q=1", .GET, "https://a.test:8443/new?q=1" },
        .{ .GET, 301, "sibling", .GET, "https://a.test:8443/v1/sibling" },
        .{ .POST, 302, "../up me", .GET, "https://a.test:8443/up%20me" },
        .{ .PUT, 303, "//b.test/x", .GET, "https://b.test/x" },
        .{ .HEAD, 303, "/h", .HEAD, "https://a.test:8443/h" },
        .{ .POST, 307, "http://b.test", .POST, "http://b.test/" },
        .{ .DELETE, 308, "?p=2", .DELETE, "https://a.test:8443/v1/old?p=2" },
    };
    for (cases) |case| {
        const has_body = case[0] != .HEAD and case[0] != .GET;
        const sent = try testPrepare(&arena, .{ .method = case[0], .url = "https://a.test:8443/v1/old", .body = if (has_body) "{}" else "" });
        const response = redirect(&arena, case[1], case[2]);
        const next = try follow(arena.allocator(), sent, response);
        try testing.expectEqual(case[3], next.method);
        try testing.expectEqualStrings(case[4], try formatUrl(arena.allocator(), next.uri));
        const keeps_body = has_body and case[3] == case[0];
        try testing.expectEqualStrings(if (keeps_body) "{}" else "", next.body);
        try testing.expectEqual(keeps_body, next.standard.content_type == .override);
    }
}

test "a redirect to another server leaves the credentials behind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const typed = "Authorization: Bearer t\nHost: h.test\nCookie: c\nX-Api-Key: k\nAccept: text/plain";
    const sent = try testPrepare(&arena, .{ .url = "https://a.test/x", .headers = typed });
    for ([_][]const u8{ "https://b.test/x", "http://a.test/x", "https://a.test:444/x" }) |location| {
        const response = redirect(&arena, 302, location);
        const next = try follow(arena.allocator(), sent, response);
        try testing.expect(next.standard.authorization == .default and next.standard.host == .default);
        try testing.expectEqual(1, next.extra.len);
        try testing.expectEqualStrings("Accept", next.extra[0].name);
    }
    const response = redirect(&arena, 302, "https://A.test:443/y");
    const same = try follow(arena.allocator(), sent, response);
    try testing.expectEqualStrings("Bearer t", same.standard.authorization.override);
    try testing.expectEqual(3, same.extra.len);

    const signed = try testPrepare(&arena, .{ .url = "https://a.test/x", .headers = "Authorization: AWS4-HMAC-SHA256 x\nx-amz-date: 1" });
    const unsigned = try follow(arena.allocator(), signed, response);
    try testing.expect(unsigned.standard.authorization == .default);
    try testing.expectEqual(0, unsigned.extra.len);
}

test "what is not a usable redirect is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sent = try testPrepare(&arena, .{ .url = "https://a.test/x" });
    for ([_]struct { u16, []const u8, anyerror }{
        .{ 200, "/x", error.NotARedirect },
        .{ 304, "/x", error.NotARedirect },
        .{ 302, "ftp://a.test/x", error.UnsupportedScheme },
        .{ 302, "/a\x01b", error.InvalidUrl },
        .{ 302, "https://", error.InvalidUrl },
    }) |case| {
        const response = redirect(&arena, case[0], case[1]);
        try testing.expectError(case[2], follow(arena.allocator(), sent, response));
    }
    var bare = redirect(&arena, 302, "");
    bare.headers = bare.headers[0..0];
    try testing.expectError(error.NotARedirect, follow(arena.allocator(), sent, bare));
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
    const limit = 100_000;
    const reply = try testing.allocator.alloc(u8, head.len + limit + 1000);
    defer testing.allocator.free(reply);
    @memset(reply, 'a');
    @memcpy(reply[0..head.len], head);
    var server: TestServer = undefined;
    try server.start(reply);
    defer server.stop();
    var url_buffer: [64]u8 = undefined;
    var request = try testPrepare(&arena, .{ .url = server.url(&url_buffer) });
    request.limit = limit;
    const r = try send(testing.allocator, arena.allocator(), testing.io, request);
    try testing.expectEqual(limit, r.body.len);
    try testing.expect(r.truncated);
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

test "an encoding of none is none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Encoding: none\r\nContent-Length: 2\r\n\r\nok");
    defer server.stop();
    const r = try exchange(&arena, &server, .{ .url = "" });
    try testing.expectEqualStrings("ok", r.body);
    try testing.expectEqualStrings("none", r.header("content-encoding").?);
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
        } else |_| {}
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
