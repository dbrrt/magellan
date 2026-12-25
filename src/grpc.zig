//! gRPC calls, with JSON messages. The types come from a .proto file or from
//! the server itself, through its reflection service. A URL without a method
//! shows them.

const std = @import("std");
const http = @import("http.zig");
const http2 = @import("http2.zig");
const protobuf = @import("protobuf.zig");
const proto = @import("proto.zig");
const snappy = @import("snappy.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const WireReader = protobuf.WireReader;
const flate = std.compress.flate;
const zstd = std.compress.zstd;

pub const Request = struct {
    uri: std.Uri,
    authority: []const u8,
    metadata: []const Header,
    /// Without these, the answer is a list of what there is.
    service: []const u8,
    method: []const u8,
    message: std.json.Value,
    /// The path of a .proto file, or empty to ask the server.
    proto: []const u8,
    /// How to compress the messages that are sent.
    encoding: Encoding = .identity,
    /// The answer is cut off after this many bytes, packed or not.
    limit: usize = http.max_body,
};

/// How messages can be compressed, by the names gRPC gives it.
const Encoding = enum {
    identity,
    gzip,
    deflate,
    snappy,
    /// Only in answers, because `std` cannot compress it.
    zstd,

    /// What the server is told it may use.
    const accepted = "gzip, deflate, zstd, snappy";

    /// gRPC means the zlib format by "deflate", as HTTP does.
    fn container(self: Encoding) flate.Container {
        return switch (self) {
            .identity, .snappy, .zstd => unreachable,
            .gzip => .gzip,
            .deflate => .zlib,
        };
    }

    fn compress(self: Encoding, arena: Allocator, message: []const u8) Allocator.Error![]const u8 {
        if (self == .snappy) return snappy.compress(arena, message);
        // This is what the compressor needs at least.
        var out: Io.Writer.Allocating = try .initCapacity(arena, 64);
        const window = try arena.alloc(u8, flate.max_window_len);
        const compressor = try arena.create(flate.Compress);
        self.compressTo(compressor, &out.writer, window, message) catch return error.OutOfMemory;
        return out.written();
    }

    fn compressTo(self: Encoding, compressor: *flate.Compress, out: *Io.Writer, window: []u8, message: []const u8) Io.Writer.Error!void {
        compressor.* = try .init(out, window, self.container(), .default);
        try compressor.writer.writeAll(message);
        try compressor.finish();
    }

    /// Fails with `StreamTooLong` over `limit` bytes.
    fn decompress(self: Encoding, arena: Allocator, message: []const u8, limit: usize) ![]const u8 {
        if (self == .snappy) return snappy.decompress(arena, message, limit);
        var in: Io.Reader = .fixed(message);
        if (self == .zstd) {
            // Too much to leave in the arena for every message of a stream.
            const window = try std.heap.page_allocator.alloc(u8, zstd.default_window_len + zstd.block_size_max);
            defer std.heap.page_allocator.free(window);
            var decompressor: zstd.Decompress = .init(&in, window, .{});
            return readAll(arena, &decompressor.reader, limit);
        }
        const window = try arena.alloc(u8, flate.max_window_len);
        var decompressor: flate.Decompress = .init(&in, self.container(), window);
        return readAll(arena, &decompressor.reader, limit);
    }

    fn readAll(arena: Allocator, reader: *Io.Reader, limit: usize) ![]const u8 {
        // A result as long as this limit already counts as too long.
        return reader.allocRemaining(arena, .limited(limit + 1)) catch |err| switch (err) {
            error.ReadFailed => error.InvalidCompression,
            else => |e| e,
        };
    }
};

pub const Error = http.DraftError || error{ InvalidMethodPath, ManagedMetadata, InvalidJson, UnsupportedEncoding };

/// Everything returned lives in `arena`.
pub fn prepare(arena: Allocator, url: []const u8, headers: []const u8, body: []const u8, proto_path: []const u8) Error!Request {
    const uri = try http.parseUrl(arena, url);
    if (uri.query != null or uri.fragment != null) return error.InvalidMethodPath;
    const path = uri.path.percent_encoded;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "/._", c) == null)
        return error.InvalidMethodPath;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    const service = parts.next() orelse "";
    const method = parts.next() orelse "";
    if (parts.next() != null) return error.InvalidMethodPath;

    var metadata: std.ArrayList(Header) = .empty;
    var has_agent = false;
    var encoding: Encoding = .identity;
    var lines: http.HeaderLines = .init(headers);
    while (try lines.next()) |h| {
        const name = try std.ascii.allocLowerString(arena, h.name);
        for ([_][]const u8{ "content-type", "content-length", "transfer-encoding", "te", "host", "connection" }) |managed| {
            if (std.mem.eql(u8, name, managed)) return error.ManagedMetadata;
        }
        if (std.mem.eql(u8, name, "grpc-encoding")) {
            encoding = std.meta.stringToEnum(Encoding, h.value) orelse return error.UnsupportedEncoding;
            if (encoding == .zstd) return error.UnsupportedEncoding;
        }
        has_agent = has_agent or std.mem.eql(u8, name, "user-agent");
        try metadata.append(arena, .{ .name = name, .value = try arena.dupe(u8, h.value) });
    }
    if (!has_agent) try metadata.append(arena, .{ .name = "user-agent", .value = "magellan" });

    const text = std.mem.trim(u8, body, " \t\r\n");
    const host = uri.host.?.percent_encoded;
    return .{
        .uri = uri,
        .authority = if (uri.port) |port| try std.fmt.allocPrint(arena, "{s}:{d}", .{ host, port }) else host,
        .metadata = metadata.items,
        .service = service,
        .method = method,
        .message = try protobuf.parseJson(arena, if (text.len == 0) "{}" else try arena.dupe(u8, text)),
        .proto = proto_path,
        .encoding = encoding,
    };
}

/// Runs the request and reads everything into `arena`. `detail` may be set to
/// a sentence that explains a failure.
pub fn send(gpa: Allocator, arena: Allocator, io: Io, request: Request, detail: *[]const u8) !http.Response {
    var connection: http2.Connection = undefined;
    var client: Client(*http2.Connection) = .{
        .connection = &connection,
        .arena = arena,
        .io = io,
        .request = request,
        .detail = detail,
        .schema = .{ .arena = arena },
    };
    if (request.proto.len > 0) {
        try proto.load(arena, io, request.proto, &client.schema, detail);
        // The file has the answer, so the server is left alone.
        if (request.method.len == 0) return client.run();
    }
    try connection.open(gpa, io, request.uri);
    defer connection.close();
    return client.run();
}

const Status = enum(u16) {
    OK,
    CANCELLED,
    UNKNOWN,
    INVALID_ARGUMENT,
    DEADLINE_EXCEEDED,
    NOT_FOUND,
    ALREADY_EXISTS,
    PERMISSION_DENIED,
    RESOURCE_EXHAUSTED,
    FAILED_PRECONDITION,
    ABORTED,
    OUT_OF_RANGE,
    UNIMPLEMENTED,
    INTERNAL,
    UNAVAILABLE,
    DATA_LOSS,
    UNAUTHENTICATED,
    _,
};

const Result = struct {
    status: Status,
    message: []const u8,
    headers: []const Header,
    messages: []const []const u8,
    truncated: bool,
    elapsed_ms: i64,
};

const reflection_services = [_][]const u8{
    "grpc.reflection.v1.ServerReflection",
    "grpc.reflection.v1alpha.ServerReflection",
};

/// Fields of `ServerReflectionRequest`.
const Ask = enum(u32) { file_by_filename = 3, file_containing_symbol = 4, list_services = 7 };

/// `Connection` is a parameter so that tests can do without a network.
fn Client(comptime Connection: type) type {
    return struct {
        connection: Connection,
        arena: Allocator,
        io: Io,
        request: Request,
        detail: *[]const u8,
        schema: protobuf.Schema,
        /// Which of `reflection_services` the server has.
        reflection: usize = 0,

        const Self = @This();

        fn run(self: *Self) !http.Response {
            const started: Io.Timestamp = .now(self.io, .awake);
            if (self.request.method.len == 0) {
                const text = if (self.request.service.len == 0) try self.describeServer() else try self.describeService();
                return .{
                    .status = 0,
                    .reason = "",
                    .headers = &.{},
                    .body = text,
                    .truncated = false,
                    .elapsed_ms = started.untilNow(self.io, .awake).toMilliseconds(),
                    .grpc = true,
                };
            }

            const service = try self.loadService(self.request.service);
            const method = for (service.methods) |m| {
                if (std.mem.eql(u8, m.name, self.request.method)) break m;
            } else return self.fail("{s} has no method {s}.", .{ service.name, self.request.method });

            const result = try self.call(service.name, method.name, try self.encodeMessages(method), true);
            var body: Io.Writer.Allocating = .init(self.arena);
            var out: std.json.Stringify = .{ .writer = &body.writer };
            if (method.server_streaming and result.messages.len > 0) try out.beginArray();
            for (result.messages) |message| {
                try self.schema.toJson(self.arena, method.output, message, &out);
                if (!method.server_streaming) break;
            }
            if (method.server_streaming and result.messages.len > 0) try out.endArray();
            const failed = result.status != .OK;
            return .{
                .status = @intFromEnum(result.status),
                .reason = if (failed) try self.statusName(result.status) else "",
                .headers = result.headers,
                .body = if (failed and body.written().len == 0) result.message else body.written(),
                .truncated = result.truncated,
                .elapsed_ms = result.elapsed_ms,
                .grpc = true,
                .failed = failed,
            };
        }

        fn fail(self: *Self, comptime fmt: []const u8, args: anytype) error{ CallFailed, OutOfMemory } {
            self.detail.* = try std.fmt.allocPrint(self.arena, fmt, args);
            return error.CallFailed;
        }

        fn statusName(self: *Self, status: Status) ![]const u8 {
            return std.enums.tagName(Status, status) orelse
                std.fmt.allocPrint(self.arena, "code {d}", .{@intFromEnum(status)});
        }

        /// The body of the call: every message with its length in front.
        fn encodeMessages(self: *Self, method: protobuf.Method) ![]const u8 {
            var one = [_]std.json.Value{self.request.message};
            const messages = if (method.client_streaming and one[0] == .array) one[0].array.items else &one;
            var out: protobuf.Out = .empty;
            for (messages) |message| {
                var encoder: protobuf.Encoder = .{ .schema = &self.schema, .arena = self.arena };
                const bytes = encoder.encode(method.input, message) catch |err| {
                    self.detail.* = encoder.detail;
                    return err;
                };
                try self.frame(&out, bytes, self.request.encoding);
            }
            return out.items;
        }

        fn frame(self: *Self, out: *protobuf.Out, message: []const u8, encoding: Encoding) !void {
            const sent = if (encoding == .identity) message else try encoding.compress(self.arena, message);
            const len = std.math.cast(u32, sent.len) orelse return error.OutOfMemory;
            try out.append(self.arena, @intFromBool(encoding != .identity));
            try out.appendSlice(self.arena, &std.mem.toBytes(std.mem.nativeToBig(u32, len)));
            try out.appendSlice(self.arena, sent);
        }

        /// `own` also passes on the metadata that is meant for the call itself
        /// and not for reading the schema.
        fn call(self: *Self, service: []const u8, method: []const u8, body: []const u8, own: bool) !Result {
            var headers: std.ArrayList(Header) = .empty;
            try headers.appendSlice(self.arena, &.{
                .{ .name = ":method", .value = "POST" },
                .{ .name = ":scheme", .value = if (std.ascii.eqlIgnoreCase(self.request.uri.scheme, "https")) "https" else "http" },
                .{ .name = ":path", .value = try std.fmt.allocPrint(self.arena, "/{s}/{s}", .{ service, method }) },
                .{ .name = ":authority", .value = self.request.authority },
                .{ .name = "te", .value = "trailers" },
                .{ .name = "content-type", .value = "application/grpc" },
            });
            for (self.request.metadata) |h| {
                const about_call = std.mem.eql(u8, h.name, "grpc-timeout") or std.mem.eql(u8, h.name, "grpc-encoding");
                if (own or !about_call) try headers.append(self.arena, h);
            }
            if (http2.find(self.request.metadata, "grpc-accept-encoding") == null)
                try headers.append(self.arena, .{ .name = "grpc-accept-encoding", .value = Encoding.accepted });

            const started: Io.Timestamp = .now(self.io, .awake);
            const reply = try self.connection.exchange(self.arena, headers.items, body, self.request.limit);
            const elapsed = started.untilNow(self.io, .awake).toMilliseconds();

            const all = try std.mem.concat(self.arena, Header, &.{ reply.headers, reply.trailers });
            var status: Status = .OK;
            var message: []const u8 = "";
            var received = reply.body;
            // An error without messages puts everything in the first headers.
            if (http2.find(all, "grpc-status")) |code| {
                status = @enumFromInt(std.fmt.parseInt(u16, code, 10) catch @intFromEnum(Status.UNKNOWN));
                message = try percentDecode(self.arena, http2.find(all, "grpc-message") orelse "");
            } else if (reply.reset) |code| {
                status = self.resetStatus(code, own);
                message = try std.fmt.allocPrint(self.arena, "The server cut the call off (HTTP/2 error {d}).", .{code});
            } else if (std.mem.eql(u8, http2.find(all, ":status") orelse "", "404")) {
                // How gateways say that a service does not exist.
                status = .UNIMPLEMENTED;
                message = "The server answered with HTTP status 404.";
                received = ""; // a web page
            } else if (!reply.truncated) {
                return self.fail("The server answered with HTTP status {s}, but not as gRPC.", .{http2.find(all, ":status") orelse "?"});
            }
            var truncated = reply.truncated;
            const encoding = std.meta.stringToEnum(Encoding, http2.find(reply.headers, "grpc-encoding") orelse "identity");
            return .{
                .status = status,
                .message = message,
                .headers = all,
                .messages = try self.splitMessages(received, reply.reset != null, encoding, &truncated),
                .truncated = truncated,
                .elapsed_ms = elapsed,
            };
        }

        /// What a cut off call means, after the gRPC specification.
        fn resetStatus(self: *Self, code: u32, own: bool) Status {
            return switch (code) {
                7 => .UNAVAILABLE, // REFUSED_STREAM
                // Servers also do this when the time is up.
                8 => if (own and http2.find(self.request.metadata, "grpc-timeout") != null) .DEADLINE_EXCEEDED else .CANCELLED,
                11 => .RESOURCE_EXHAUSTED, // ENHANCE_YOUR_CALM
                12 => .PERMISSION_DENIED, // INADEQUATE_SECURITY
                else => .INTERNAL,
            };
        }

        /// `partial` allows the last message to be cut off, and drops it. So
        /// does `truncated`, which is set if the messages are too large once
        /// unpacked. `encoding` is null if it is not known.
        fn splitMessages(self: *Self, body: []const u8, partial: bool, encoding: ?Encoding, truncated: *bool) ![]const []const u8 {
            var messages: std.ArrayList([]const u8) = .empty;
            var room: usize = self.request.limit;
            var rest = body;
            while (rest.len > 0) {
                const whole = rest.len >= 5 and rest.len - 5 >= std.mem.readInt(u32, rest[1..5], .big);
                if (!whole) {
                    if (!partial and !truncated.*) return error.ResponseIncomplete;
                    break;
                }
                const len = std.mem.readInt(u32, rest[1..5], .big);
                const message = rest[5..][0..len];
                const unpacked = if (rest[0] == 0) message else blk: {
                    const how = encoding orelse return error.HttpContentEncodingUnsupported;
                    // The specification calls this an error of the server.
                    if (how == .identity) return error.InvalidCompression;
                    break :blk how.decompress(self.arena, message, room) catch |err| switch (err) {
                        error.StreamTooLong => {
                            truncated.* = true;
                            break;
                        },
                        else => |e| return e,
                    };
                };
                room -|= unpacked.len;
                try messages.append(self.arena, unpacked);
                rest = rest[5 + len ..];
            }
            if (truncated.* and messages.items.len == 0)
                return self.fail("The response is larger than {d} MiB.", .{self.request.limit / (1024 * 1024)});
            return messages.items;
        }

        // --- reflection ---------------------------------------------------

        /// Asks the server about its schema. Returns the wanted part of the
        /// `ServerReflectionResponse`, or null if there is no such thing.
        fn ask(self: *Self, what: Ask, name: []const u8) !?[]const u8 {
            var message: protobuf.Out = .empty;
            try protobuf.putBytes(self.arena, &message, @intFromEnum(what), name);
            var body: protobuf.Out = .empty;
            try self.frame(&body, message.items, .identity);

            var result = try self.call(reflection_services[self.reflection], "ServerReflectionInfo", body.items, false);
            if (result.status == .UNIMPLEMENTED and self.reflection == 0) {
                self.reflection = 1;
                result = try self.call(reflection_services[self.reflection], "ServerReflectionInfo", body.items, false);
            }
            if (result.status == .UNIMPLEMENTED)
                return self.fail("The server does not offer reflection, so Magellan cannot learn its message types. Set a .proto file.", .{});
            if (result.status != .OK)
                return self.fail("Reading the schema failed with {s}: {s}", .{ try self.statusName(result.status), result.message });
            if (result.messages.len == 0) return error.InvalidProtobuf;

            var it: WireReader = .init(result.messages[0]);
            while (try it.next()) |f| switch (f.number) {
                4, 6 => return try f.bytes(), // files, services
                7 => return null, // an error, most likely "not found"
                else => {},
            };
            return error.InvalidProtobuf;
        }

        /// Reads the files that declare a service, and all they import.
        fn loadService(self: *Self, name: []const u8) !*const protobuf.Service {
            if (self.request.proto.len > 0) return self.schema.services.get(name) orelse
                self.fail("{s} has no service {s}.", .{ self.request.proto, name });
            const files = try self.ask(.file_containing_symbol, name) orelse
                return self.fail("The server has no service {s}.", .{name});
            try self.addFiles(files);
            while (self.schema.missingImport()) |import| {
                // Messages that need a missing file say so when they are used.
                if (try self.ask(.file_by_filename, import)) |more| try self.addFiles(more);
            }
            return self.schema.services.get(name) orelse self.fail("{s} is not a service.", .{name});
        }

        fn addFiles(self: *Self, response: []const u8) !void {
            var it: WireReader = .init(response);
            while (try it.next()) |f| if (f.number == 1) try self.schema.addFile(try f.bytes());
        }

        fn describeFile(self: *Self) ![]const u8 {
            const names = try self.arena.alloc([]const u8, self.schema.services.count());
            if (names.len == 0) return self.fail("{s} declares no services.", .{self.request.proto});
            var it = self.schema.services.keyIterator();
            for (names) |*name| name.* = it.next().?.*;
            std.mem.sort([]const u8, names, {}, struct {
                fn before(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.before);
            var out: Io.Writer.Allocating = .init(self.arena);
            for (names, 0..) |name, i| {
                if (i > 0) try out.writer.writeAll("\n");
                try protobuf.Schema.describeService(&out.writer, self.schema.services.get(name).?);
            }
            return out.written();
        }

        fn describeServer(self: *Self) ![]const u8 {
            if (self.request.proto.len > 0) return self.describeFile();
            // The value means nothing, but some servers ignore an empty one.
            const services = try self.ask(.list_services, "*") orelse return error.InvalidProtobuf;
            var out: Io.Writer.Allocating = .init(self.arena);
            var it: WireReader = .init(services);
            while (try it.next()) |f| if (f.number == 1) {
                var inner: WireReader = .init(try f.bytes());
                const name = while (try inner.next()) |n| {
                    if (n.number == 1) break try n.bytes();
                } else continue;
                if (std.mem.startsWith(u8, name, "grpc.reflection.")) continue;
                if (out.written().len > 0) try out.writer.writeAll("\n");
                // Some servers list services they cannot describe, or not correctly.
                const files = try self.ask(.file_containing_symbol, name);
                if (files) |found| self.addFiles(found) catch |err| switch (err) {
                    error.InvalidProtobuf => {},
                    else => |e| return e,
                };
                if (self.schema.services.get(name)) |service|
                    try protobuf.Schema.describeService(&out.writer, service)
                else
                    try out.writer.print("service {s}\n", .{name});
            };
            if (out.written().len == 0) return "The server lists no services.";
            return out.written();
        }

        fn describeService(self: *Self) ![]const u8 {
            const service = try self.loadService(self.request.service);
            var out: Io.Writer.Allocating = .init(self.arena);
            try protobuf.Schema.describeService(&out.writer, service);
            try self.schema.describeTypes(&out.writer, service);
            return out.written();
        }
    };
}

/// `grpc-message` is percent-encoded. Broken escapes stay as they are.
fn percentDecode(arena: Allocator, text: []const u8) ![]const u8 {
    return std.Uri.percentDecodeInPlace(try arena.dupe(u8, text));
}

const testing = std.testing;

test "the address names the method" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try prepare(a, "localhost:50051/pkg.v1.Greeter/SayHello", "X-Key: K\nuser-agent: me", "{\"a\": 1}", "");
    try testing.expectEqualStrings("http", r.uri.scheme);
    try testing.expectEqualStrings("localhost:50051", r.authority);
    try testing.expectEqualStrings("pkg.v1.Greeter", r.service);
    try testing.expectEqualStrings("SayHello", r.method);
    try testing.expectEqualDeep(@as([]const Header, &.{
        .{ .name = "x-key", .value = "K" },
        .{ .name = "user-agent", .value = "me" },
    }), r.metadata);

    const bare = try prepare(a, "api.example.com/", "", "", "");
    try testing.expectEqualStrings("https", bare.uri.scheme);
    try testing.expectEqualStrings("api.example.com", bare.authority);
    try testing.expectEqualStrings("", bare.service);
}

test "bad gRPC drafts are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "x/a/b/c", "x/a/b?c=d", "x/a b/c", "x/a#b" }) |url|
        try testing.expectError(error.InvalidMethodPath, prepare(a, url, "", "", ""));
    try testing.expectError(error.ManagedMetadata, prepare(a, "x", "Content-Type: a/b", "", ""));
    try testing.expectError(error.InvalidHeader, prepare(a, "x", "nope", "", ""));
    try testing.expectError(error.UnsupportedEncoding, prepare(a, "x", "grpc-encoding: br", "", ""));
    try testing.expectError(error.UnsupportedEncoding, prepare(a, "x", "grpc-encoding: zstd", "", ""));
    try testing.expectError(error.InvalidJson, prepare(a, "x", "", "{a}", ""));
    try testing.expectError(error.MissingUrl, prepare(a, "", "", "", ""));
}

/// Answers exchanges in order and remembers what was sent.
const Script = struct {
    replies: []const http2.Reply,
    next: usize = 0,
    paths: [8][]const u8 = undefined,
    bodies: [8][]const u8 = undefined,
    headers: [8][]const Header = undefined,

    fn exchange(self: *Script, _: Allocator, headers: []const Header, body: []const u8, _: usize) !http2.Reply {
        self.paths[self.next] = http2.find(headers, ":path").?;
        self.bodies[self.next] = body;
        self.headers[self.next] = headers;
        defer self.next += 1;
        return self.replies[self.next];
    }
};

const ok_trailers = [_]Header{.{ .name = "grpc-status", .value = "0" }};

fn testReply(arena: Allocator, messages: []const []const u8, trailers: []const Header) !http2.Reply {
    var body: std.ArrayList(u8) = .empty;
    for (messages) |m| {
        try body.appendSlice(arena, &.{ 0, 0, 0, @intCast(m.len >> 8), @intCast(m.len & 0xff) });
        try body.appendSlice(arena, m);
    }
    return .{ .body = body.items, .trailers = trailers };
}

/// The reflection answer for a service `t.S` with a unary and a streaming method.
fn testSchemaReply(arena: Allocator) !http2.Reply {
    var file: protobuf.TestFile = try .init(arena, "t.proto", "t");
    try file.message("M", &.{.{ .name = "n", .number = 1, .type = .int32 }}, &.{});
    try file.service("S", &.{
        .{ .name = "One", .input = ".t.M", .output = ".t.M" },
        .{ .name = "Many", .input = ".t.M", .output = ".t.M", .client_streaming = true, .server_streaming = true },
    });
    var files: protobuf.Out = .empty;
    try protobuf.putBytes(arena, &files, 1, file.out.items);
    var response: protobuf.Out = .empty;
    try protobuf.putBytes(arena, &response, 4, files.items);
    return testReply(arena, &.{response.items}, &ok_trailers);
}

fn runScript(arena: Allocator, script: *Script, url: []const u8, body: []const u8, detail: *[]const u8) !http.Response {
    return runScriptWith(arena, script, url, "", body, detail);
}

fn runScriptWith(arena: Allocator, script: *Script, url: []const u8, metadata: []const u8, body: []const u8, detail: *[]const u8) !http.Response {
    var client: Client(*Script) = .{
        .connection = script,
        .arena = arena,
        .io = testing.io,
        .request = try prepare(arena, url, metadata, body, ""),
        .detail = detail,
        .schema = .{ .arena = arena },
    };
    return client.run();
}

test "a call learns the schema, then sends and shows JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var detail: []const u8 = "";
    var script: Script = .{
        .replies = &.{
            // Only the older reflection is there.
            .{ .headers = &.{.{ .name = "grpc-status", .value = "12" }} },
            try testSchemaReply(arena),
            try testReply(arena, &.{"\x08\x07"}, &ok_trailers),
        },
    };
    const r = try runScript(arena, &script, "x/t.S/One", "{\"n\": 5}", &detail);
    try testing.expectEqualStrings("{\"n\":7}", r.body);
    try testing.expect(r.grpc and !r.failed);
    try testing.expectEqualStrings("/grpc.reflection.v1.ServerReflection/ServerReflectionInfo", script.paths[0]);
    try testing.expectEqualStrings("/grpc.reflection.v1alpha.ServerReflection/ServerReflectionInfo", script.paths[1]);
    try testing.expectEqualStrings("/t.S/One", script.paths[2]);
    try testing.expectEqualStrings("\x00\x00\x00\x00\x02\x08\x05", script.bodies[2]);
}

test "streams send and show lists, and keep what came before an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var detail: []const u8 = "";
    var script: Script = .{ .replies = &.{
        try testSchemaReply(arena),
        try testReply(arena, &.{ "\x08\x01", "" }, &.{ .{ .name = "grpc-status", .value = "4" }, .{ .name = "grpc-message", .value = "too%20slow" } }),
    } };
    const r = try runScript(arena, &script, "x/t.S/Many", "[{\"n\": 1}, {}]", &detail);
    try testing.expectEqualStrings("[{\"n\":1},{}]", r.body);
    try testing.expectEqualStrings("DEADLINE_EXCEEDED", r.reason);
    try testing.expect(r.failed);
    try testing.expectEqualStrings("\x00\x00\x00\x00\x02\x08\x01\x00\x00\x00\x00\x00", script.bodies[1]);
}

test "messages are compressed on request, and unpacked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Made by Python's gzip and zlib and by Go's snappy, from the message 08 07.
    const packed_messages = [_]struct { []const u8, []const u8 }{
        .{ "gzip", "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\xe3\x60\x07\x00\x54\x0d\x64\x17\x02\x00\x00\x00" },
        .{ "deflate", "\x78\x9c\xe3\x60\x07\x00\x00\x19\x00\x10" },
        .{ "snappy", "\xff\x06\x00\x00\x73\x4e\x61\x50\x70\x59\x01\x06\x00\x00\x57\x5c\x86\x43\x08\x07" },
    };
    for (packed_messages) |case| {
        const reply = try std.mem.concat(arena, u8, &.{ &.{ 1, 0, 0, 0, @intCast(case[1].len) }, case[1], "\x00\x00\x00\x00\x02\x08\x01" });
        var detail: []const u8 = "";
        var script: Script = .{ .replies = &.{
            try testSchemaReply(arena),
            .{ .headers = &.{.{ .name = "grpc-encoding", .value = case[0] }}, .body = reply, .trailers = &ok_trailers },
        } };
        const metadata = try std.fmt.allocPrint(arena, "grpc-encoding: {s}", .{case[0]});
        const r = try runScriptWith(arena, &script, "x/t.S/Many", metadata, "{\"n\": 5}", &detail);
        // Messages in one response can differ in this.
        try testing.expectEqualStrings("[{\"n\":7},{\"n\":1}]", r.body);

        // The schema is asked for without compression.
        try testing.expectEqual(null, http2.find(script.headers[0], "grpc-encoding"));
        try testing.expectEqual(0, script.bodies[0][0]);
        try testing.expectEqualStrings(Encoding.accepted, http2.find(script.headers[1], "grpc-accept-encoding").?);
        try testing.expectEqualStrings(case[0], http2.find(script.headers[1], "grpc-encoding").?);
        const sent = script.bodies[1];
        try testing.expectEqual(1, sent[0]);
        try testing.expectEqual(sent.len - 5, std.mem.readInt(u32, sent[1..5], .big));
        const encoding = std.meta.stringToEnum(Encoding, case[0]).?;
        try testing.expectEqualStrings("\x08\x05", try encoding.decompress(arena, sent[5..], 100));
        try testing.expectError(error.StreamTooLong, encoding.decompress(arena, sent[5..], 1));
        try testing.expectError(error.InvalidCompression, encoding.decompress(arena, "nope", 200));

        const text = "compress me " ** 10_000;
        const small = try encoding.compress(arena, text);
        try testing.expect(small.len < text.len / 20);
        try testing.expectEqualStrings(text, try encoding.decompress(arena, small, text.len));
    }
}

test "compression that was not announced is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, anyerror }{ .{ "identity", error.InvalidCompression }, .{ "br", error.HttpContentEncodingUnsupported } }) |case| {
        var detail: []const u8 = "";
        var script: Script = .{ .replies = &.{
            try testSchemaReply(arena),
            .{ .headers = &.{.{ .name = "grpc-encoding", .value = case[0] }}, .body = "\x01\x00\x00\x00\x00", .trailers = &ok_trailers },
        } };
        try testing.expectError(case[1], runScript(arena, &script, "x/t.S/One", "", &detail));
    }
}

test "a call that is cut off keeps its messages" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var detail: []const u8 = "";
    var script: Script = .{ .replies = &.{
        try testSchemaReply(arena),
        .{ .body = "\x00\x00\x00\x00\x02\x08\x01\x00\x00", .reset = 8 },
    } };
    const r = try runScript(arena, &script, "x/t.S/Many", "", &detail);
    try testing.expectEqualStrings("[{\"n\":1}]", r.body);
    try testing.expectEqualStrings("CANCELLED", r.reason);
}

test "a service that cannot be described is still listed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var detail: []const u8 = "";
    var script: Script = .{
        .replies = &.{
            try testReply(arena, &.{"\x32\x0c\x0a\x03\x0a\x01a\x0a\x05\x0a\x03t.S"}, &ok_trailers),
            try testReply(arena, &.{"\x22\x03\x0a\x01\xff"}, &ok_trailers), // not a file
            try testSchemaReply(arena),
        },
    };
    const r = try runScript(arena, &script, "x", "", &detail);
    try testing.expectEqualStrings("service a\n\nservice t.S {\n  rpc One(t.M) returns (t.M);\n  rpc Many(stream t.M) returns (stream t.M);\n}\n", r.body);
}

test "failures say what went wrong" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try testSchemaReply(arena);
    const not_found: http2.Reply = .{ .headers = &.{.{ .name = ":status", .value = "404" }}, .body = "<html>" };
    const unimplemented: http2.Reply = .{ .headers = &.{.{ .name = "grpc-status", .value = "12" }} };
    const Case = struct { []const u8, []const u8, []const http2.Reply, []const u8 };
    for ([_]Case{
        .{ "x/t.S/One", "{\"m\":1}", &.{schema}, "t.M has no field \"m\"." },
        .{ "x/t.S/Two", "", &.{schema}, "t.S has no method Two." },
        .{ "x/t.S/One", "", &.{ unimplemented, unimplemented }, "The server does not offer reflection, so Magellan cannot learn its message types. Set a .proto file." },
        .{ "x", "", &.{ not_found, not_found }, "The server does not offer reflection, so Magellan cannot learn its message types. Set a .proto file." },
        .{ "x/t.S/One", "", &.{try testReply(arena, &.{"\x3a\x02\x08\x05"}, &ok_trailers)}, "The server has no service t.S." },
        .{ "x", "", &.{.{ .headers = &.{.{ .name = ":status", .value = "405" }} }}, "The server answered with HTTP status 405, but not as gRPC." },
        .{ "x", "", &.{.{ .reset = 11 }}, "Reading the schema failed with RESOURCE_EXHAUSTED: The server cut the call off (HTTP/2 error 11)." },
        .{ "x", "", &.{.{ .headers = &.{ .{ .name = "grpc-status", .value = "16" }, .{ .name = "grpc-message", .value = "no token" } } }}, "Reading the schema failed with UNAUTHENTICATED: no token" },
    }) |case| {
        var detail: []const u8 = "";
        var script: Script = .{ .replies = case[2] };
        if (runScript(arena, &script, case[0], case[1], &detail)) |_| return error.TestUnexpectedResult else |_| {}
        try testing.expectEqualStrings(case[3], detail);
    }
}

test "a call that fails shows the server's message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var detail: []const u8 = "";
    var script: Script = .{ .replies = &.{
        try testSchemaReply(arena),
        .{ .headers = &.{ .{ .name = "grpc-status", .value = "5" }, .{ .name = "grpc-message", .value = "no such thing" } } },
    } };
    const r = try runScript(arena, &script, "x/t.S/One", "", &detail);
    try testing.expectEqual(5, r.status);
    try testing.expectEqualStrings("NOT_FOUND", r.reason);
    try testing.expectEqualStrings("no such thing", r.body);
}

test "a .proto file takes the place of reflection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x.proto", .data = "package t; message M { optional int32 n = 1; } service S { rpc One(M) returns (M); } service A {}" });
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/x.proto", .{&tmp.sub_path});
    var detail: []const u8 = "";
    // Nothing listens there, and nothing is asked.
    const listed = try send(testing.allocator, arena, testing.io, try prepare(arena, "localhost:1", "", "", path), &detail);
    try testing.expectEqualStrings("service t.A {\n}\n\nservice t.S {\n  rpc One(t.M) returns (t.M);\n}\n", listed.body);
    try testing.expectError(error.CallFailed, send(testing.allocator, arena, testing.io, try prepare(arena, "localhost:1/t.X", "", "", path), &detail));
    try testing.expect(std.mem.endsWith(u8, detail, "x.proto has no service t.X."));

    var script: Script = .{ .replies = &.{try testReply(arena, &.{"\x08\x07"}, &ok_trailers)} };
    var client: Client(*Script) = .{
        .connection = &script,
        .arena = arena,
        .io = testing.io,
        .request = try prepare(arena, "x/t.S/One", "", "{\"n\": 5}", path),
        .detail = &detail,
        .schema = .{ .arena = arena },
    };
    try proto.load(arena, testing.io, path, &client.schema, &detail);
    try testing.expectEqualStrings("{\"n\":7}", (try client.run()).body);
    try testing.expectEqualStrings("/t.S/One", script.paths[0]);
}

test "zstd is unpacked, but not offered for sending" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Made by the zstd tool, from the message 08 07.
    const message = "\x28\xb5\x2f\xfd\x04\x58\x11\x00\x00\x08\x07\x12\xec\x06\x4e";
    try testing.expectEqualStrings("\x08\x07", try Encoding.zstd.decompress(a, message, 100));
    try testing.expectError(error.StreamTooLong, Encoding.zstd.decompress(a, message, 1));
    try testing.expectError(error.InvalidCompression, Encoding.zstd.decompress(a, "nope", 100));
    try testing.expectError(error.InvalidCompression, Encoding.zstd.decompress(a, message[0..10], 100));
}
