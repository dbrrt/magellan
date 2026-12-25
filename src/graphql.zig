//! GraphQL over HTTP, and over WebSocket for subscriptions. Without a query,
//! asks the server for its schema.

const std = @import("std");
const http = @import("http.zig");
const websocket = @import("websocket.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Request = struct {
    http: http.Request,
    /// The user left the query empty, so the answer is the schema.
    explore: bool,
    /// What to subscribe to. `http` then only opens the connection.
    subscription: ?[]const u8 = null,

    /// The request a redirect asks for. The query is sent again, unless the
    /// server says to GET the answer elsewhere. Everything returned lives in
    /// `arena`.
    pub fn follow(self: Request, arena: Allocator, response: http.Response) !Request {
        const next = try http.follow(arena, self.http, response);
        return .{
            .http = next,
            .explore = self.explore and next.method == .POST,
            .subscription = if (self.subscription) |payload| try arena.dupe(u8, payload) else null,
        };
    }
};

/// What a running subscription and the UI tell each other.
pub const Progress = struct {
    events: std.atomic.Value(usize) = .init(0),
    /// Set before cancelling a subscription, to get the events so far.
    keep: std.atomic.Value(bool) = .init(false),
};

pub const Error = http.DraftError || error{ InvalidVariables, OperationNeeded, UnknownOperation };

/// `operation` is the name of the one to send, if the query has several.
/// Everything returned lives in `arena`.
pub fn prepare(arena: Allocator, url: []const u8, headers: []const u8, query: []const u8, variables: []const u8, operation: []const u8) Error!Request {
    const explore = std.mem.trim(u8, query, " \t\r\n").len == 0;
    const name = if (explore) "" else std.mem.trim(u8, operation, " \t");
    const kind = if (explore) .query else try pickOperation(query, name);
    var body: Io.Writer.Allocating = .init(arena);
    writeBody(&body.writer, if (explore) introspection else query, if (explore) "" else try checkVariables(arena, variables), name) catch
        return error.OutOfMemory;
    if (kind == .subscription) return .{
        .explore = false,
        .http = try http.prepare(arena, .{ .url = url, .headers = headers }),
        .subscription = body.written(),
    };

    var accept = true;
    var lines: http.HeaderLines = .init(headers);
    while (try lines.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "accept")) {
        accept = false;
    };
    var request: Request = .{ .explore = explore, .http = try http.prepare(arena, .{
        .method = .POST,
        .url = url,
        .headers = if (accept)
            try std.mem.concat(arena, u8, &.{ headers, "\nAccept: application/graphql-response+json, application/json;q=0.9" })
        else
            headers,
        .body = body.written(),
    }) };
    // As a GET, the query would be lost.
    request.http.keeps_post = true;
    return request;
}

const OperationKind = enum { query, mutation, subscription };

fn pickOperation(query: []const u8, name: []const u8) error{ OperationNeeded, UnknownOperation }!OperationKind {
    var it: Operations = .{ .text = query };
    var first: ?OperationKind = null;
    while (it.next()) |operation| {
        if (name.len > 0) {
            if (std.mem.eql(u8, operation.name, name)) return operation.kind;
        } else if (first != null) return error.OperationNeeded;
        first = first orelse operation.kind;
    }
    if (name.len > 0) return error.UnknownOperation;
    // Whatever this is, the server knows best how to complain about it.
    return first orelse .query;
}

/// Finds the operations in a query, without checking the rest of it.
const Operations = struct {
    text: []const u8,
    at: usize = 0,

    const Operation = struct { kind: OperationKind, name: []const u8 };

    fn next(self: *Operations) ?Operation {
        while (self.token()) |first| {
            if (first[0] == '{') {
                self.skipSelection(first);
                return .{ .kind = .query, .name = "" };
            }
            const kind = std.meta.stringToEnum(OperationKind, first) orelse {
                // A fragment, or something that does not belong here.
                if (isNameStart(first[0])) self.skipSelection(null);
                continue;
            };
            const second = self.token();
            const named = if (second) |t| isNameStart(t[0]) else false;
            self.skipSelection(if (named) null else second);
            return .{ .kind = kind, .name = if (named) second.? else "" };
        }
        return null;
    }

    /// Moves past the outermost `{ }`. Those in arguments are inside `( )`.
    fn skipSelection(self: *Operations, first: ?[]const u8) void {
        var depth: usize = 0;
        var in_selection = false;
        var token_or_end = first orelse self.token();
        while (token_or_end) |t| : (token_or_end = self.token()) switch (t[0]) {
            '{', '(', '[' => {
                if (depth == 0) in_selection = t[0] == '{';
                depth += 1;
            },
            '}', ')', ']' => {
                depth -|= 1;
                if (depth == 0 and in_selection) return;
            },
            else => {},
        };
    }

    /// The next name, string or single character.
    fn token(self: *Operations) ?[]const u8 {
        const text = self.text;
        while (self.at < text.len) {
            const start = self.at;
            switch (text[start]) {
                ' ', '\t', '\r', '\n', ',' => self.at += 1,
                '#' => self.at = std.mem.indexOfAnyPos(u8, text, start, "\r\n") orelse text.len,
                '"' => {
                    self.at = endOfString(text, start);
                    return text[start..self.at];
                },
                else => |c| {
                    self.at += 1;
                    if (isNameStart(c)) while (self.at < text.len and (isNameStart(text[self.at]) or std.ascii.isDigit(text[self.at]))) {
                        self.at += 1;
                    };
                    return text[start..self.at];
                },
            }
        }
        return null;
    }

    fn endOfString(text: []const u8, start: usize) usize {
        const block = std.mem.startsWith(u8, text[start..], "\"\"\"");
        var i = start + @as(usize, if (block) 3 else 1);
        while (i < text.len) {
            if (block) {
                if (std.mem.startsWith(u8, text[i..], "\\\"\"\"")) {
                    i += 4;
                    continue;
                }
                if (std.mem.startsWith(u8, text[i..], "\"\"\"")) return i + 3;
            } else switch (text[i]) {
                '\\' => i += 1,
                '"' => return i + 1,
                '\n' => return i, // never closed
                else => {},
            }
            i += 1;
        }
        return text.len;
    }

    fn isNameStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }
};

fn writeBody(out: *Io.Writer, query: []const u8, variables: []const u8, operation: []const u8) Io.Writer.Error!void {
    try out.writeAll("{\"query\":");
    try std.json.Stringify.encodeJsonString(query, .{}, out);
    // As typed, so numbers stay exact.
    if (variables.len > 0) try out.print(",\"variables\":{s}", .{variables});
    if (operation.len > 0) {
        try out.writeAll(",\"operationName\":");
        try std.json.Stringify.encodeJsonString(operation, .{}, out);
    }
    try out.writeAll("}");
}

fn checkVariables(arena: Allocator, text: []const u8) error{ InvalidVariables, OutOfMemory }![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] != '{' or !try std.json.validate(arena, trimmed)) return error.InvalidVariables;
    return trimmed;
}

/// `detail` may be set to a sentence that explains a failure.
pub fn send(gpa: Allocator, arena: Allocator, io: Io, request: Request, progress: *Progress, detail: *[]const u8) !http.Response {
    var response = if (request.subscription) |payload|
        try subscribe(gpa, arena, io, request.http, payload, progress, detail)
    else
        try http.send(gpa, arena, io, request.http);
    // What a subscription received is already in its final form.
    if (response.status == 101) return response;
    try finish(arena, &response, request.explore);
    return response;
}

/// GraphQL errors usually come with status 200, so they are looked for here.
fn finish(arena: Allocator, response: *http.Response, explore: bool) !void {
    if (response.truncated) return;
    const value = std.json.parseFromSliceLeaky(Value, arena, response.body, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return,
    };
    if (list(value, "errors").len > 0) {
        response.failed = true;
        if (response.status < 300) response.reason = "with errors";
        return;
    }
    if (!explore) return;
    const schema = get(get(value, "data"), "__schema");
    if (schema != .object) return;
    var out: Io.Writer.Allocating = .init(arena);
    describe(&out.writer, schema) catch return error.OutOfMemory;
    response.body = out.written();
}

// --- subscriptions --------------------------------------------------------

/// https://github.com/enisdenjo/graphql-ws/blob/master/PROTOCOL.md
const protocol_name = "graphql-transport-ws";

/// Collects events until the server ends the subscription, the user stops it
/// or the limit is reached. A server that refuses gives an ordinary response.
fn subscribe(gpa: Allocator, arena: Allocator, io: Io, request: http.Request, payload: []const u8, progress: *Progress, detail: *[]const u8) !http.Response {
    const key = websocket.makeKey(io);
    var upgrade = request;
    upgrade.standard.connection = .{ .override = "Upgrade" };
    upgrade.extra = try std.mem.concat(arena, std.http.Header, &.{ request.extra, &.{
        .{ .name = "Upgrade", .value = "websocket" },
        .{ .name = "Sec-WebSocket-Version", .value = "13" },
        .{ .name = "Sec-WebSocket-Key", .value = &key },
        .{ .name = "Sec-WebSocket-Protocol", .value = protocol_name },
    } });
    return http.sendWith(gpa, arena, io, upgrade, Subscription{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .request = request,
        .payload = payload,
        .key = &key,
        .progress = progress,
        .detail = detail,
    });
}

const Subscription = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    request: http.Request,
    payload: []const u8,
    key: []const u8,
    progress: *Progress,
    detail: *[]const u8,

    pub fn run(self: Subscription, connection: *std.http.Client.Connection, handshake: http.Response) !http.Response {
        if (!websocket.isAccepted(self.key, handshake.header("sec-websocket-accept") orelse "") or
            !std.mem.eql(u8, handshake.header("sec-websocket-protocol") orelse "", protocol_name))
            return self.fail("The server does not offer subscriptions over " ++ protocol_name ++ ".", .{});

        var response = handshake;
        var socket: websocket.Socket = .{ .io = self.io, .connection = connection };
        var events: Io.Writer.Allocating = .init(self.arena);
        self.listen(&socket, &events, &response) catch |err| {
            if (err == error.OutOfMemory or self.progress.events.load(.monotonic) == 0) return err;
            // What arrived before the connection was lost is still worth showing.
            if (!self.progress.keep.load(.acquire)) {
                response.failed = true;
                response.reason = if (self.detail.*.len > 0) self.detail.* else "connection lost";
            }
        };
        events.writer.writeAll(if (events.written().len == 0) "[]" else "]") catch return error.OutOfMemory;
        response.body = events.written();
        return response;
    }

    fn fail(self: Subscription, comptime fmt: []const u8, args: anytype) error{ CallFailed, OutOfMemory } {
        self.detail.* = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.CallFailed;
    }

    fn listen(self: Subscription, socket: *websocket.Socket, events: *Io.Writer.Allocating, response: *http.Response) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        try socket.send(try self.greeting(scratch.allocator()));
        var subscribed = false;
        while (true) {
            _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
            const arena = scratch.allocator();
            const text = socket.receive(arena, self.request.limit -| events.written().len) catch |err| switch (err) {
                error.StreamTooLong => {
                    response.truncated = true;
                    return;
                },
                error.EndOfStream => return error.HttpConnectionClosing,
                else => |e| return e,
            } orelse return self.fail("The server closed the subscription: {d} {s}", .{ socket.close_code orelse 1005, socket.close_reason });
            const message = std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return self.fail("The server sent a message that is not valid JSON.", .{}),
            };
            const payload = get(message, "payload");
            switch (std.meta.stringToEnum(enum { connection_ack, ping, next, @"error", complete }, string(message, "type")) orelse continue) {
                .connection_ack => if (!subscribed) {
                    subscribed = true;
                    try socket.send(try std.fmt.allocPrint(arena, "{{\"id\":\"1\",\"type\":\"subscribe\",\"payload\":{s}}}", .{self.payload}));
                },
                .ping => try socket.send("{\"type\":\"pong\"}"),
                .next => {
                    if (list(payload, "errors").len > 0) response.failed = true;
                    try self.add(events, "{f}", payload);
                },
                .@"error" => {
                    response.failed = true;
                    try self.add(events, "{{\"errors\":{f}}}", payload);
                    break;
                },
                .complete => break,
            }
        }
        if (response.failed) response.reason = "with errors";
        socket.close() catch {};
    }

    fn add(self: Subscription, events: *Io.Writer.Allocating, comptime fmt: []const u8, payload: Value) !void {
        const out = &events.writer;
        out.writeAll(if (events.written().len == 0) "[" else ",") catch return error.OutOfMemory;
        out.print(fmt, .{std.json.fmt(payload, .{})}) catch return error.OutOfMemory;
        _ = self.progress.events.fetchAdd(1, .release);
    }

    /// Browsers cannot set headers here, so many servers look for credentials
    /// in the first message instead. As GraphiQL does, it repeats the headers.
    fn greeting(self: Subscription, arena: Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        self.writeGreeting(&json) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeGreeting(self: Subscription, json: *std.json.Stringify) !void {
        try json.beginObject();
        try json.objectField("type");
        try json.write("connection_init");
        try json.objectField("payload");
        try json.beginObject();
        switch (self.request.standard.authorization) {
            .override => |value| {
                try json.objectField("Authorization");
                try json.write(value);
            },
            else => {},
        }
        for (self.request.extra) |h| {
            try json.objectField(h.name);
            try json.write(h.value);
        }
        try json.endObject();
        try json.endObject();
    }
};

// --- schema ---------------------------------------------------------------

/// Leaves out what older servers do not know.
const introspection =
    \\query IntrospectionQuery {
    \\  __schema {
    \\    queryType { name } mutationType { name } subscriptionType { name }
    \\    types {
    \\      kind name description
    \\      fields(includeDeprecated: true) {
    \\        name description isDeprecated deprecationReason
    \\        args { ...Input }
    \\        type { ...Type }
    \\      }
    \\      inputFields { ...Input }
    \\      interfaces { name }
    \\      enumValues(includeDeprecated: true) { name description isDeprecated deprecationReason }
    \\      possibleTypes { name }
    \\    }
    \\  }
    \\}
    \\fragment Input on __InputValue { name description type { ...Type } defaultValue }
    \\fragment Type on __Type {
    \\  kind name ofType { kind name ofType { kind name ofType { kind name ofType {
    \\    kind name ofType { kind name ofType { kind name ofType { kind name }
    \\  } } } } } }
    \\}
;

/// Missing or misshapen parts read as null, "" or an empty list.
fn get(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn string(value: Value, name: []const u8) []const u8 {
    const found = get(value, name);
    return if (found == .string) found.string else "";
}

fn list(value: Value, name: []const u8) []const Value {
    const found = get(value, name);
    return if (found == .array) found.array.items else &.{};
}

/// Writes the schema in GraphQL's own language, entry points first.
fn describe(out: *Io.Writer, schema: Value) Io.Writer.Error!void {
    const roots = [_][]const u8{
        string(get(schema, "queryType"), "name"),
        string(get(schema, "mutationType"), "name"),
        string(get(schema, "subscriptionType"), "name"),
    };
    const types = list(schema, "types");
    for (roots) |root| for (types) |t| {
        if (root.len > 0 and std.mem.eql(u8, string(t, "name"), root)) try describeType(out, t);
    };
    for (types) |t| {
        const name = string(t, "name");
        for (roots) |root| {
            if (std.mem.eql(u8, name, root)) break;
        } else if (!std.mem.startsWith(u8, name, "__")) try describeType(out, t);
    }
}

const Kind = enum { SCALAR, OBJECT, INTERFACE, UNION, ENUM, INPUT_OBJECT };

fn describeType(out: *Io.Writer, t: Value) Io.Writer.Error!void {
    const name = string(t, "name");
    const kind = std.meta.stringToEnum(Kind, string(t, "kind")) orelse return;
    if (kind == .SCALAR) for ([_][]const u8{ "String", "Int", "Float", "Boolean", "ID" }) |builtin| {
        if (std.mem.eql(u8, name, builtin)) return;
    };
    try describeText(out, t, "");
    try out.print("{s} {s}", .{ switch (kind) {
        .SCALAR => "scalar",
        .OBJECT => "type",
        .INTERFACE => "interface",
        .UNION => "union",
        .ENUM => "enum",
        .INPUT_OBJECT => "input",
    }, name });
    for (list(t, "interfaces"), 0..) |i, n|
        try out.print("{s}{s}", .{ if (n == 0) " implements " else " & ", string(i, "name") });
    switch (kind) {
        .SCALAR => return out.writeAll("\n\n"),
        .UNION => {
            for (list(t, "possibleTypes"), 0..) |p, n|
                try out.print("{s}{s}", .{ if (n == 0) " = " else " | ", string(p, "name") });
            return out.writeAll("\n\n");
        },
        else => {},
    }
    try out.writeAll(" {\n");
    for ([_][]const u8{ "fields", "inputFields", "enumValues" }) |member| for (list(t, member)) |m| {
        try describeText(out, m, "  ");
        try out.print("  {s}", .{string(m, "name")});
        const args = list(m, "args");
        for (args, 0..) |arg, n| {
            try out.print("{s}{s}: ", .{ if (n == 0) "(" else ", ", string(arg, "name") });
            try describeInput(out, arg);
        }
        if (args.len > 0) try out.writeAll(")");
        if (get(m, "type") != .null) {
            try out.writeAll(": ");
            try describeInput(out, m);
        }
        if (get(m, "isDeprecated") == .bool and get(m, "isDeprecated").bool) {
            try out.writeAll(" @deprecated");
            const reason = string(m, "deprecationReason");
            if (reason.len > 0) {
                try out.writeAll("(reason: ");
                try std.json.Stringify.encodeJsonString(reason, .{}, out);
                try out.writeAll(")");
            }
        }
        try out.writeAll("\n");
    };
    try out.writeAll("}\n\n");
}

fn describeText(out: *Io.Writer, item: Value, indent: []const u8) Io.Writer.Error!void {
    var lines = std.mem.tokenizeScalar(u8, string(item, "description"), '\n');
    while (lines.next()) |line| try out.print("{s}# {s}\n", .{ indent, line });
}

fn describeInput(out: *Io.Writer, item: Value) Io.Writer.Error!void {
    try describeTypeRef(out, get(item, "type"), 0);
    const default = string(item, "defaultValue");
    if (default.len > 0) try out.print(" = {s}", .{default});
}

fn describeTypeRef(out: *Io.Writer, t: Value, depth: usize) Io.Writer.Error!void {
    // The query does not ask for more than this.
    if (depth > 10) return;
    const kind = string(t, "kind");
    if (std.mem.eql(u8, kind, "NON_NULL")) {
        try describeTypeRef(out, get(t, "ofType"), depth + 1);
        try out.writeAll("!");
    } else if (std.mem.eql(u8, kind, "LIST")) {
        try out.writeAll("[");
        try describeTypeRef(out, get(t, "ofType"), depth + 1);
        try out.writeAll("]");
    } else try out.writeAll(string(t, "name"));
}

const testing = std.testing;

test "the query and variables go into one JSON body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try prepare(arena.allocator(), "http://x", "A: 1", "{ a(b: \"c\") }\n", " {\"n\": 12345678901234567890}\n", "");
    try testing.expectEqualStrings(
        \\{"query":"{ a(b: \"c\") }\n","variables":{"n": 12345678901234567890}}
    , r.http.body);
    try testing.expect(!r.explore);
    try testing.expectEqual(.POST, r.http.method);
    try testing.expectEqualStrings("application/json", r.http.standard.content_type.override);
    try testing.expectEqual(2, r.http.extra.len);

    // The user's own Accept wins.
    const own = try prepare(arena.allocator(), "http://x", "accept: a/b", "", "ignored", "ignored");
    try testing.expectEqual(1, own.http.extra.len);
    try testing.expect(own.explore);
}

test "variables must be a JSON object" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "[1]", "{a: 1}", "{}{}", "x" }) |variables|
        try testing.expectError(error.InvalidVariables, prepare(arena.allocator(), "http://x", "", "{a}", variables, ""));
}

test "one of several operations is sent, by name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const several =
        \\# query Not { a }
        \\fragment query on T { mutation }
        \\query One($i: I = {a: "}", b: [{c: 1}]}) @x(y: {z: 1}) { subscription(i: $i) { ...query } }
        \\mutation Two { a(s: """} \""" query No { a } """, t: "\" query No {") }
        \\subscription Three { a }
    ;
    const one = try prepare(a, "http://x", "", several, "", " One ");
    try testing.expect(std.mem.endsWith(u8, one.http.body, ",\"operationName\":\"One\"}"));
    try testing.expectEqual(null, one.subscription);
    try testing.expectEqual(null, (try prepare(a, "http://x", "", several, "", "Two")).subscription);
    const three = try prepare(a, "http://x", "", several, "", "Three");
    try testing.expectEqual(.GET, three.http.method);
    try testing.expectEqualStrings("", three.http.body);
    try testing.expect(std.mem.endsWith(u8, three.subscription.?, ",\"operationName\":\"Three\"}"));
    try testing.expectError(error.OperationNeeded, prepare(a, "http://x", "", several, "", ""));
    for ([_][]const u8{ "No", "Not", "query", "T" }) |name|
        try testing.expectError(error.UnknownOperation, prepare(a, "http://x", "", several, "", name));

    // A single one needs no name, and nonsense is left to the server.
    try testing.expect((try prepare(a, "http://x", "", "subscription { a }", "", "")).subscription != null);
    for ([_][]const u8{ "{ a }", "query", "}}{{", "\"", "\"\"\"", "{ a", "fragment", "query A { a } fragment B on C { d }", "({[" }) |query|
        try testing.expectEqual(null, (try prepare(a, "http://x", "", query, "", "")).subscription);
}

test "a redirect sends the query again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sent = try prepare(a, "http://a.test/x", "Authorization: t", "", "", "");
    const Case = struct { u16, []const u8, http.Method, bool };
    for ([_]Case{
        .{ 301, "/y", .POST, true },
        .{ 302, "http://b.test/", .POST, false },
        .{ 307, "/y", .POST, true },
        .{ 308, "/y", .POST, true },
        .{ 303, "/y", .GET, true },
    }) |case| {
        const next = try sent.follow(a, .{ .status = case[0], .reason = "", .headers = &.{.{ .name = "Location", .value = case[1] }}, .body = "", .truncated = false, .elapsed_ms = 0 });
        const repeats = case[2] == .POST;
        try testing.expectEqual(case[2], next.http.method);
        try testing.expectEqualStrings(if (repeats) sent.http.body else "", next.http.body);
        try testing.expectEqual(repeats, next.explore);
        try testing.expectEqual(case[3], next.http.standard.authorization == .override);
    }
}

/// Speaks the protocol with the server side of `std.http`, for one client.
pub const TestSocketServer = struct {
    server: Io.net.Server,
    future: Io.Future(void) = undefined,
    protocol: []const u8 = protocol_name,
    /// Sent once the client has subscribed.
    messages: []const []const u8,
    /// Whether to wait for the client after that, or hang up.
    stay: bool = false,
    received: [2][512]u8 = undefined,
    received_len: [2]usize = .{ 0, 0 },

    pub fn start(self: *TestSocketServer, messages: []const []const u8) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .server = try address.listen(testing.io, .{}), .messages = messages };
        self.future = try testing.io.concurrent(serve, .{self});
    }

    pub fn stop(self: *TestSocketServer) void {
        self.future.cancel(testing.io);
        self.server.deinit(testing.io);
    }

    pub fn url(self: *const TestSocketServer, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "127.0.0.1:{d}/x", .{self.server.socket.address.getPort()}) catch unreachable;
    }

    fn serve(self: *TestSocketServer) void {
        self.exchange() catch {};
    }

    fn exchange(self: *TestSocketServer) !void {
        const io = testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var socket = try request.respondWebSocket(.{
            .key = request.upgradeRequested().websocket.?,
            .extra_headers = &.{.{ .name = "Sec-WebSocket-Protocol", .value = self.protocol }},
        });
        try socket.flush();
        try self.remember(0, (try socket.readSmallMessage()).data);
        try socket.writeMessage("are you there", .ping);
        try socket.writeMessage("{\"type\":\"connection_ack\"}", .text);
        while (true) {
            const message = try socket.readSmallMessage();
            if (message.opcode != .text) continue;
            try self.remember(1, message.data);
            break;
        }
        for (self.messages) |message| {
            // A close frame starts with its code, and never looks like JSON.
            try socket.writeMessage(message, if (message[0] == '{') .text else .connection_close);
        }
        if (self.stay) try io.sleep(.fromMilliseconds(60_000), .awake);
        // Closing with something unread would reset the connection, and the
        // client could lose what was sent last.
        try stream.shutdown(io, .send);
        _ = try reader.interface.discardRemaining();
    }

    fn remember(self: *TestSocketServer, which: usize, text: []const u8) !void {
        @memcpy(self.received[which][0..text.len], text);
        self.received_len[which] = text.len;
    }
};

fn testSubscribe(arena: Allocator, server: *TestSocketServer, limit: usize, detail: *[]const u8) !http.Response {
    var url_buffer: [64]u8 = undefined;
    var request = try prepare(arena, server.url(&url_buffer), "Authorization: Bearer t\nX-Id: 7", "subscription { n }", "{\"a\":1}", "");
    request.http.limit = limit;
    var progress: Progress = .{};
    return send(testing.allocator, arena, testing.io, request, &progress, detail);
}

test "a subscription collects events until the server is done" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestSocketServer = undefined;
    const long = "{\"id\":\"1\",\"type\":\"next\",\"payload\":{\"data\":\"" ++ "x" ** 70_000 ++ "\"}}";
    try server.start(&.{
        "{\"type\":\"ping\"}",
        "{\"id\":\"1\",\"type\":\"next\",\"payload\":{\"data\":{\"n\":12345678901234567890}}}",
        long,
        "{\"id\":\"1\",\"type\":\"complete\"}",
    });
    defer server.stop();
    var detail: []const u8 = "";
    const r = try testSubscribe(arena.allocator(), &server, http.max_body, &detail);
    try testing.expectEqual(101, r.status);
    try testing.expect(!r.failed and !r.truncated);
    try testing.expectEqualStrings("[{\"data\":{\"n\":12345678901234567890}},{\"data\":\"" ++ "x" ** 70_000 ++ "\"}]", r.body);
    try testing.expectEqualStrings(
        \\{"type":"connection_init","payload":{"Authorization":"Bearer t","X-Id":"7"}}
    , server.received[0][0..server.received_len[0]]);
    try testing.expectEqualStrings(
        \\{"id":"1","type":"subscribe","payload":{"query":"subscription { n }","variables":{"a":1}}}
    , server.received[1][0..server.received_len[1]]);
}

test "a subscription that ends badly keeps its events and says why" {
    const event = "{\"type\":\"next\",\"payload\":{\"data\":1}}";
    const Case = struct { []const []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ &.{ event, "{\"type\":\"error\",\"payload\":[{\"message\":\"no\"}]}" }, "[{\"data\":1},{\"errors\":[{\"message\":\"no\"}]}]", "with errors" },
        .{ &.{event}, "[{\"data\":1}]", "connection lost" },
        .{ &.{ event, "\x11\x33Forbidden" }, "[{\"data\":1}]", "The server closed the subscription: 4403 Forbidden" },
        .{ &.{ event, "{oops" }, "[{\"data\":1}]", "The server sent a message that is not valid JSON." },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var server: TestSocketServer = undefined;
        try server.start(case[0]);
        defer server.stop();
        var detail: []const u8 = "";
        const r = try testSubscribe(arena.allocator(), &server, http.max_body, &detail);
        try testing.expect(r.failed);
        try testing.expectEqualStrings(case[1], r.body);
        try testing.expectEqualStrings(case[2], r.reason);
    }
    // Without events there is nothing to show but the reason.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestSocketServer = undefined;
    try server.start(&.{"\x11\x31Unauthorized"});
    defer server.stop();
    var detail: []const u8 = "";
    try testing.expectError(error.CallFailed, testSubscribe(arena.allocator(), &server, http.max_body, &detail));
    try testing.expectEqualStrings("The server closed the subscription: 4401 Unauthorized", detail);
}

test "a subscription stops at the limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestSocketServer = undefined;
    const event = "{\"type\":\"next\",\"payload\":{\"data\":1}}";
    try server.start(&([_][]const u8{event} ** 20));
    server.stay = true;
    defer server.stop();
    var detail: []const u8 = "";
    const r = try testSubscribe(arena.allocator(), &server, 100, &detail);
    try testing.expect(r.truncated and !r.failed);
    try testing.expect(r.body.len <= 120 and try std.json.validate(arena.allocator(), r.body));
}

test "a server that refuses a subscription is shown as it answered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 400 Bad Request\r\nContent-Length: 4\r\n\r\nnope");
    defer server.stop();
    var url_buffer: [64]u8 = undefined;
    const request = try prepare(arena.allocator(), server.url(&url_buffer), "", "subscription { n }", "", "");
    var progress: Progress = .{};
    var detail: []const u8 = "";
    const r = try send(testing.allocator, arena.allocator(), testing.io, request, &progress, &detail);
    try testing.expectEqual(400, r.status);
    try testing.expectEqualStrings("nope", r.body);
    const got = try std.ascii.allocLowerString(arena.allocator(), server.request());
    try testing.expectEqual(1, std.mem.count(u8, got, "\r\nconnection: upgrade\r\n"));
}

fn finished(arena: Allocator, body: []const u8, explore: bool) !http.Response {
    var r: http.Response = .{ .status = 200, .reason = "OK", .headers = &.{}, .body = body, .truncated = false, .elapsed_ms = 0 };
    try finish(arena, &r, explore);
    return r;
}

test "errors in a successful response are noticed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try finished(a, "{\"errors\":[{}]}", false)).failed);
    try testing.expect((try finished(a, "{\"errors\":[{}],\"data\":null}", true)).failed);
    for ([_][]const u8{ "{\"data\":{}}", "{\"errors\":[]}", "<html>", "", "[]" }) |body| for ([_]bool{ true, false }) |explore| {
        const r = try finished(a, body, explore);
        try testing.expect(!r.failed);
        try testing.expectEqualStrings(body, r.body);
    };
}

test "a schema is shown in GraphQL's own language" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try finished(arena.allocator(),
        \\{"data":{"__schema":{"queryType":{"name":"Q"},"mutationType":null,"types":[
        \\ {"kind":"SCALAR","name":"Int"},{"kind":"SCALAR","name":"Date"},{"kind":"OBJECT","name":"__Type","fields":[]},
        \\ {"kind":"UNION","name":"U","possibleTypes":[{"name":"A"},{"name":"B"}]},
        \\ {"kind":"ENUM","name":"E","enumValues":[{"name":"X"},{"name":"Y","isDeprecated":true,"deprecationReason":"old"}]},
        \\ {"kind":"INPUT_OBJECT","name":"I","inputFields":[{"name":"n","type":{"kind":"SCALAR","name":"Int"},"defaultValue":"3"}]},
        \\ {"kind":"OBJECT","name":"Q","description":"Start\nhere","interfaces":[{"name":"N"},{"name":"M"}],"fields":[
        \\  {"name":"u","description":"One","args":[{"name":"i","type":{"kind":"INPUT_OBJECT","name":"I"}},{"name":"k","type":{"kind":"SCALAR","name":"Int"},"defaultValue":"1"}],
        \\   "type":{"kind":"NON_NULL","ofType":{"kind":"LIST","ofType":{"kind":"NON_NULL","ofType":{"kind":"UNION","name":"U"}}}}}]}
        \\]}}}
    , true);
    try testing.expectEqualStrings(
        \\# Start
        \\# here
        \\type Q implements N & M {
        \\  # One
        \\  u(i: I, k: Int = 1): [U!]!
        \\}
        \\
        \\scalar Date
        \\
        \\union U = A | B
        \\
        \\enum E {
        \\  X
        \\  Y @deprecated(reason: "old")
        \\}
        \\
        \\input I {
        \\  n: Int = 3
        \\}
        \\
        \\
    , r.body);
}
