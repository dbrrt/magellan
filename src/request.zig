//! A request in any protocol: what the user typed, and sending it.

const std = @import("std");
const http = @import("http.zig");
const graphql = @import("graphql.zig");
const grpc = @import("grpc.zig");
const aws = @import("aws.zig");
const vars = @import("variables.zig");
const Auth = @import("auth.zig").Auth;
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
    /// What the user calls it. Not sent.
    name: []const u8 = "",
    method: Method = .GET,
    /// For gRPC, the path is `package.Service/Method`.
    url: []const u8,
    /// One `Name: value` per line. Blank lines are ignored.
    headers: []const u8 = "",
    /// A GraphQL query, or a gRPC message as JSON.
    body: []const u8 = "",
    /// Only used by GraphQL.
    variables: []const u8 = "",
    /// Which operation of a GraphQL query to send, if it has several.
    operation: []const u8 = "",
    /// The .proto file with the service, only used by gRPC. Without one, the
    /// server is asked.
    proto: []const u8 = "",
    auth: Auth = .{},

    /// Every text field, for code that treats them all the same.
    pub const texts = .{ "name", "url", "headers", "body", "variables", "operation", "proto" };

    /// Leaves out what is empty and not in every request, so other requests
    /// are saved as they were before those fields were added.
    pub fn jsonStringify(self: Draft, out: anytype) !void {
        try out.beginObject();
        if (self.name.len > 0) {
            try out.objectField("name");
            try out.write(self.name);
        }
        inline for (.{ "method", "url", "headers", "body" }) |name| {
            try out.objectField(name);
            try out.write(@field(self, name));
        }
        inline for (.{ "variables", "operation", "proto" }) |name| if (@field(self, name).len > 0) {
            try out.objectField(name);
            try out.write(@field(self, name));
        };
        if (self.auth.type != .none) {
            try out.objectField("auth");
            try out.write(self.auth);
        }
        try out.endObject();
    }

    /// The first variable without a value, where one is needed. The bodies are
    /// left out, because they can hold templates of their own.
    pub fn missing(self: *const Draft, variables: []const vars.Variable) ?[]const u8 {
        for ([_][]const u8{ self.url, self.headers, if (self.method == .GRPC) self.proto else "" }) |text|
            if (vars.missing(variables, text)) |name| return name;
        if (self.auth.type != .none) inline for (Auth.texts) |field|
            if (vars.missing(variables, @field(self.auth, field))) |name| return name;
        return null;
    }

    /// Fills in the variables. The result lives in `arena`.
    fn fill(self: Draft, arena: Allocator, variables: []const vars.Variable) !Draft {
        if (self.missing(variables) != null) return error.UnfilledVariable;
        var filled = self;
        inline for (texts) |field| @field(filled, field) = try vars.fill(arena, variables, @field(self, field));
        inline for (Auth.texts) |field| @field(filled.auth, field) = try vars.fill(arena, variables, @field(self.auth, field));
        return filled;
    }
};

/// What a request needs to know about its surroundings.
pub const Context = struct {
    variables: []const vars.Variable = &.{},
    /// Where `~` leads in a file name.
    home: []const u8 = "",
    /// The answer to a GraphQL request without a query is left as it came,
    /// for `graphql_schema.zig` to read.
    raw_schema: bool = false,
    /// Where a response body is cut off.
    max_body: usize = http.max_body,
};

const Prepared = union(enum) {
    http: http.Request,
    graphql: graphql.Request,
    grpc: grpc.Request,

    /// Validates a draft. Everything returned lives in `arena`.
    /// `now` is in seconds since 1970.
    fn init(arena: Allocator, typed: Draft, context: Context, now: u64) !Prepared {
        var draft = try typed.fill(arena, context.variables);
        if (draft.method == .GRPC) switch (draft.auth.type) {
            .query => return error.QueryKeyInGrpc,
            .aws => return error.AwsInGrpc,
            else => {},
        };
        draft.url = try draft.auth.addToUrl(arena, draft.url);
        draft.headers = try draft.auth.addToHeaders(arena, draft.headers);
        var prepared: Prepared = switch (draft.method) {
            .GRAPHQL => .{ .graphql = try graphql.prepare(arena, draft.url, draft.headers, draft.body, draft.variables, draft.operation) },
            .GRPC => .{ .grpc = try grpc.prepare(arena, draft.url, draft.headers, draft.body, try expandHome(arena, draft.proto, context.home)) },
            else => |method| .{ .http = try http.prepare(arena, .{
                .method = method.toHttp(),
                .url = draft.url,
                .headers = draft.headers,
                .body = draft.body,
            }) },
        };
        if (prepared == .graphql and context.raw_schema) prepared.graphql.explore = false;
        switch (prepared) {
            .http => |*request| request.limit = context.max_body,
            .graphql => |*request| request.http.limit = context.max_body,
            .grpc => |*request| request.limit = context.max_body,
        }
        if (draft.auth.type == .aws) try aws.sign(arena, switch (prepared) {
            .http => |*request| request,
            .graphql => |*request| &request.http,
            .grpc => unreachable,
        }, draft.auth, now);
        return prepared;
    }
};

/// A file name as typed, where `~/` stands for the home directory.
pub fn expandHome(arena: Allocator, typed: []const u8, home: []const u8) ![]const u8 {
    const path = std.mem.trim(u8, typed, " \t");
    if (home.len == 0 or !std.mem.startsWith(u8, path, "~/")) return path;
    return std.fs.path.join(arena, &.{ home, path[2..] });
}

/// A sentence for the user. Unlisted errors fall back to their name.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingUrl => "Enter a URL first.",
        error.InvalidUrl => "That URL is not valid.",
        error.UnsupportedScheme => "Only http and https URLs are supported.",
        error.InvalidHeader => "Each header needs its own line, as Name: value.",
        error.ManagedHeader => "Content-Length and Transfer-Encoding are set for you. Remove them.",
        error.BodyNotAllowed => "HEAD is sent without a body. Clear the body or pick another method.",
        error.NotARedirect => "Only an HTTP redirect that names a location can be followed.",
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
        error.EarlierResponse => "This response is from an earlier session. Send the request again to follow it.",
        error.WebSocketProtocolError => "The server broke the WebSocket rules.",
        error.OperationNeeded => "The query has several operations. Enter the name of the one to send.",
        error.NoFieldPicked => "Select a field to insert.",
        error.BrokenQuery => "The query has a mistake. Correct it first, so the field can go in the right place.",
        error.NoPlace => "Nothing in the query has this type yet. First insert a field that leads to it.",
        error.AlreadyThere => "The query has this field already.",
        error.UnknownOperation => "The query has no operation with that name.",
        error.UnsupportedEncoding => "Messages can be sent with gzip, deflate, snappy or identity as grpc-encoding.",
        error.InvalidCompression => "The server sent a message that cannot be decompressed.",
        error.InvalidVariables => "The variables must be a JSON object.",
        error.InvalidJson => "The message is not valid JSON.",
        error.InvalidMethodPath => "Write the address as host:port/package.Service/Method.",
        error.ManagedMetadata => "gRPC sets Content-Type, Content-Length, TE, Host and Connection itself. Remove them.",
        error.NotHttp2 => "The server does not speak HTTP/2, which gRPC needs.",
        error.Http2ProtocolError, error.InvalidHeaderBlock => "The server broke the HTTP/2 rules.",
        error.Http2GoAway => "The server is shutting the connection down. Try again.",
        error.InvalidProtobuf => "The server sent a message that does not match its schema.",
        error.UnfilledVariable => "A {{variable}} has no value. Pick an environment that sets it, with :environments.",
        error.MissingToken => "Enter a token, or set the type to None.",
        error.MissingUser => "Enter a user name, or set the type to None.",
        error.InvalidUser => "The user name cannot contain a colon.",
        error.InvalidKeyName => "Enter the name of the key, as the API calls it.",
        error.InvalidSecret => "The credentials cannot contain line breaks or control characters.",
        error.DuplicateAuth => "The headers already contain what the authentication sets. Remove one of them.",
        error.MissingAwsKey => "Enter the access key and the secret key.",
        error.InvalidAwsScope => "Enter the region and the service, such as eu-de and s3.",
        error.AwsInGrpc => "gRPC calls cannot have an AWS signature.",
        error.InvalidVariable => "Each variable needs its own line, as name = value.",
        error.DuplicateVariable => "Two variables have the same name. Remove one of them.",
        error.QueryKeyInGrpc => "gRPC has no query parameters. Send the API key in a header.",
        error.OutOfMemory => "Out of memory.",
        else => @errorName(err),
    };
}

/// A request running on another thread. Poll `done`, then read `outcome`.
pub const Job = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    /// Null if the response is from an earlier session.
    request: ?Prepared = null,
    future: Io.Future(void) = .{ .any_future = null, .result = {} },
    done: std.atomic.Value(bool) = .init(false),
    outcome: anyerror!Response = error.Pending,
    /// Says more about a failure than its error can. Lives in `arena`.
    detail: []const u8 = "",
    /// Where a redirect led, if this follows one. Lives in `arena`.
    location: []const u8 = "",
    progress: graphql.Progress = .{},

    pub fn start(gpa: Allocator, io: Io, draft: Draft, context: Context) !*Job {
        const job = try create(gpa, io);
        errdefer job.free();
        const now = Io.Timestamp.now(io, .real).toSeconds();
        job.request = try .init(job.arena.allocator(), draft, context, @intCast(@max(now, 0)));
        job.future = try io.concurrent(run, .{job});
        return job;
    }

    /// Sends the request that the redirect in this finished job asks for. The
    /// new job does not need this one.
    pub fn follow(job: *const Job) !*Job {
        const response = try job.outcome;
        const sent = job.request orelse return if (http.isRedirect(response)) error.EarlierResponse else error.NotARedirect;
        const next = try create(job.gpa, job.io);
        errdefer next.free();
        const arena = next.arena.allocator();
        const uri = switch (sent) {
            .http => |request| blk: {
                next.request = .{ .http = try http.follow(arena, request, response) };
                break :blk next.request.?.http.uri;
            },
            .graphql => |request| blk: {
                next.request = .{ .graphql = try request.follow(arena, response) };
                break :blk next.request.?.graphql.http.uri;
            },
            .grpc => return error.NotARedirect,
        };
        next.location = try http.formatUrl(arena, uri);
        next.future = try job.io.concurrent(run, .{next});
        return next;
    }

    /// A finished job with a response from an earlier session, which is copied.
    pub fn restore(gpa: Allocator, io: Io, response: Response, location: []const u8) !*Job {
        const job = try create(gpa, io);
        errdefer job.free();
        const arena = job.arena.allocator();
        var copy = response;
        copy.reason = try arena.dupe(u8, response.reason);
        copy.body = try arena.dupe(u8, response.body);
        const headers = try arena.alloc(std.http.Header, response.headers.len);
        for (headers, response.headers) |*to, from| to.* = .{
            .name = try arena.dupe(u8, from.name),
            .value = try arena.dupe(u8, from.value),
        };
        copy.headers = headers;
        job.location = try arena.dupe(u8, location);
        job.outcome = copy;
        job.done = .init(true);
        return job;
    }

    /// Ends a subscription, which then finishes with the events so far.
    pub fn stop(job: *Job) void {
        job.progress.keep.store(true, .release);
        job.future.cancel(job.io);
    }

    /// A job that is not running yet.
    fn create(gpa: Allocator, io: Io) !*Job {
        const job = try gpa.create(Job);
        job.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
        };
        return job;
    }

    fn free(job: *Job) void {
        job.arena.deinit();
        job.gpa.destroy(job);
    }

    /// Waits until the request is finished.
    pub fn wait(job: *Job) void {
        job.future.await(job.io);
    }

    fn run(job: *Job) void {
        const arena = job.arena.allocator();
        job.outcome = switch (job.request.?) {
            .http => |request| http.send(job.gpa, arena, job.io, request),
            .graphql => |request| graphql.send(job.gpa, arena, job.io, request, &job.progress, &job.detail),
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
        job.free();
    }
};

const testing = std.testing;

test "destroying a job cancels a server that never answers" {
    var server: http.TestServer = undefined;
    try server.start("");
    defer server.stop();
    var url_buffer: [64]u8 = undefined;
    const job = try Job.start(testing.allocator, testing.io, .{ .url = server.url(&url_buffer) }, .{});
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(!job.isDone());
    job.destroy();
}

test "variables and auth are only saved when they are used" {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, [_]Draft{
        .{ .url = "a" },
        .{ .method = .GRAPHQL, .url = "b", .variables = "{}" },
        .{ .url = "c", .auth = .{ .type = .bearer, .secret = "t" } },
    }, .{});
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\[{"method":"GET","url":"a","headers":"","body":""},{"method":"GRAPHQL","url":"b","headers":"","body":"","variables":"{}"},{"method":"GET","url":"c","headers":"","body":"","auth":{"type":"bearer","name":"","secret":"t"}}]
    , json);
}

test "auth reaches the request in every protocol" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bearer: Auth = .{ .type = .bearer, .secret = "t" };
    const rest: Prepared = try .init(arena.allocator(), .{ .url = "a.test", .auth = bearer }, .{}, 0);
    try testing.expectEqualStrings("Bearer t", rest.http.standard.authorization.override);
    const gql: Prepared = try .init(arena.allocator(), .{ .method = .GRAPHQL, .url = "a.test", .auth = bearer }, .{}, 0);
    try testing.expectEqualStrings("Bearer t", gql.graphql.http.standard.authorization.override);
    const rpc: Prepared = try .init(arena.allocator(), .{ .method = .GRPC, .url = "a.test", .auth = bearer }, .{}, 0);
    try testing.expectEqualStrings("authorization", rpc.grpc.metadata[0].name);
    try testing.expectEqualStrings("Bearer t", rpc.grpc.metadata[0].value);

    const key: Auth = .{ .type = .query, .name = "key", .secret = "k" };
    const query: Prepared = try .init(arena.allocator(), .{ .url = "a.test/x", .auth = key }, .{}, 0);
    try testing.expectEqualStrings("key=k", query.http.uri.query.?.percent_encoded);
    try testing.expectError(error.UnfilledVariable, Prepared.init(arena.allocator(), .{ .url = "{{host}}/x" }, .{}, 0));
    try testing.expectError(error.QueryKeyInGrpc, Prepared.init(arena.allocator(), .{ .method = .GRPC, .url = "a.test", .auth = key }, .{}, 0));
}

test "an AWS signature covers the filled in request" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const auth: Auth = .{ .type = .aws, .name = "{{id}}", .secret = "{{key}}", .region = "eu-de", .service = "s3" };
    const context: Context = .{ .variables = &.{ .{ .name = "id", .value = "ID" }, .{ .name = "key", .value = "K" } } };
    for ([_]Method{ .GET, .GRAPHQL }) |method| {
        const prepared: Prepared = try .init(arena.allocator(), .{ .method = method, .url = "a.test", .auth = auth }, context, 0);
        const sent = switch (prepared) {
            .http => |r| r,
            .graphql => |r| r.http,
            .grpc => unreachable,
        };
        try testing.expect(std.mem.startsWith(u8, sent.standard.authorization.override, "AWS4-HMAC-SHA256 Credential=ID/19700101/eu-de/s3/"));
    }
    try testing.expectError(error.AwsInGrpc, Prepared.init(arena.allocator(), .{ .method = .GRPC, .url = "a.test", .auth = auth }, context, 0));
}

test "variables are filled in everywhere, and needed outside the body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .variables = &.{.{ .name = "v", .value = "1" }}, .home = "/home/me" };
    const post: Prepared = try .init(arena.allocator(), .{ .method = .POST, .url = "a.test/{{v}}", .headers = "X-{{v}}: {{v}}", .body = "{{v}} {{w}}" }, context, 0);
    try testing.expectEqualStrings("/1", post.http.uri.path.percent_encoded);
    try testing.expectEqualDeep(std.http.Header{ .name = "X-1", .value = "1" }, post.http.extra[0]);
    try testing.expectEqualStrings("1 {{w}}", post.http.body);
    const rpc: Prepared = try .init(arena.allocator(), .{ .method = .GRPC, .url = "a.test", .proto = "~/{{v}}.proto" }, context, 0);
    try testing.expectEqualStrings("/home/me/1.proto", rpc.grpc.proto);
    for ([_]Draft{
        .{ .url = "{{w}}" },
        .{ .url = "a.test", .headers = "X: {{w}}" },
        .{ .url = "a.test", .auth = .{ .type = .bearer, .secret = "{{w}}" } },
        .{ .url = "a.test", .method = .GRPC, .proto = "{{w}}" },
    }) |draft| {
        try testing.expectEqualStrings("w", draft.missing(context.variables).?);
        try testing.expectError(error.UnfilledVariable, Prepared.init(arena.allocator(), draft, context, 0));
    }
}

test "the limit of a body reaches every protocol" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Method{ .GET, .GRAPHQL, .GRPC }) |method| {
        const prepared: Prepared = try .init(arena.allocator(), .{ .method = method, .url = "a.test" }, .{ .max_body = 7 }, 0);
        try testing.expectEqual(7, switch (prepared) {
            .http => |r| r.limit,
            .graphql => |r| r.http.limit,
            .grpc => |r| r.limit,
        });
    }
}
