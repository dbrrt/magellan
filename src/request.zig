//! A request in any protocol: what the user typed, and sending it.

const std = @import("std");
const http = @import("http.zig");
const graphql = @import("graphql.zig");
const grpc = @import("grpc.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Response = http.Response;

/// The HTTP methods Magellan sends, and the protocols that have only one way
/// to send. Saved by name in collection files.
pub const Method = enum {
    GET,
    POST,
    PUT,
    PATCH,
    DELETE,
    HEAD,
    OPTIONS,
    GRAPHQL,
    GRPC,

    fn toHttp(self: Method) std.http.Method {
        return switch (self) {
            .GRAPHQL, .GRPC => unreachable,
            inline else => |m| @field(std.http.Method, @tagName(m)),
        };
    }
};

/// What the user typed, unvalidated.
pub const Draft = struct {
    method: Method = .GET,
    /// For gRPC, the path is `package.Service/Method`.
    url: []const u8,
    /// One `Name: value` per line. Blank lines are ignored.
    headers: []const u8 = "",
    /// A GraphQL query, or a gRPC message as JSON.
    body: []const u8 = "",
    /// Only used by GraphQL.
    variables: []const u8 = "",

    /// Leaves out empty variables, so other requests are saved as they were
    /// before GraphQL was added.
    pub fn jsonStringify(self: Draft, out: anytype) !void {
        try out.beginObject();
        inline for (.{ "method", "url", "headers", "body" }) |name| {
            try out.objectField(name);
            try out.write(@field(self, name));
        }
        if (self.variables.len > 0) {
            try out.objectField("variables");
            try out.write(self.variables);
        }
        try out.endObject();
    }
};

const Prepared = union(enum) {
    http: http.Request,
    graphql: graphql.Request,
    grpc: grpc.Request,

    /// Validates a draft. Everything returned lives in `arena`.
    fn init(arena: Allocator, draft: Draft) !Prepared {
        return switch (draft.method) {
            .GRAPHQL => .{ .graphql = try graphql.prepare(arena, draft.url, draft.headers, draft.body, draft.variables) },
            .GRPC => .{ .grpc = try grpc.prepare(arena, draft.url, draft.headers, draft.body) },
            else => |method| .{ .http = try http.prepare(arena, .{
                .method = method.toHttp(),
                .url = draft.url,
                .headers = draft.headers,
                .body = draft.body,
            }) },
        };
    }
};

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
        error.InvalidVariables => "The variables must be a JSON object.",
        error.InvalidJson => "The message is not valid JSON.",
        error.InvalidMethodPath => "Write the address as host:port/package.Service/Method.",
        error.ManagedMetadata => "gRPC sets Content-Type, Content-Length, TE, Host and Connection itself. Remove them.",
        error.NotHttp2 => "The server does not speak HTTP/2, which gRPC needs.",
        error.Http2ProtocolError, error.InvalidHeaderBlock => "The server broke the HTTP/2 rules.",
        error.Http2GoAway => "The server is shutting the connection down. Try again.",
        error.InvalidProtobuf => "The server sent a message that does not match its schema.",
        error.OutOfMemory => "Out of memory.",
        else => @errorName(err),
    };
}

/// A request running on another thread. Poll `done`, then read `outcome`.
pub const Job = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    request: Prepared,
    future: Io.Future(void),
    done: std.atomic.Value(bool) = .init(false),
    outcome: anyerror!Response = error.Pending,
    /// Says more about a failure than its error can. Lives in `arena`.
    detail: []const u8 = "",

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
        job.request = try .init(job.arena.allocator(), draft);
        job.future = try io.concurrent(run, .{job});
        return job;
    }

    fn run(job: *Job) void {
        const arena = job.arena.allocator();
        job.outcome = switch (job.request) {
            .http => |request| http.send(job.gpa, arena, job.io, request),
            .graphql => |request| graphql.send(job.gpa, arena, job.io, request),
            .grpc => |request| grpc.send(job.gpa, arena, job.io, request, &job.detail),
        };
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

test "destroying a job cancels a server that never answers" {
    var server: http.TestServer = undefined;
    try server.start("");
    defer server.stop();
    var url_buffer: [64]u8 = undefined;
    const job = try Job.start(testing.allocator, testing.io, .{ .url = server.url(&url_buffer) });
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(!job.isDone());
    job.destroy();
}

test "only GraphQL requests are saved with variables" {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, [_]Draft{
        .{ .url = "a" },
        .{ .method = .GRAPHQL, .url = "b", .variables = "{}" },
    }, .{});
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\[{"method":"GET","url":"a","headers":"","body":""},{"method":"GRAPHQL","url":"b","headers":"","body":"","variables":"{}"}]
    , json);
}
