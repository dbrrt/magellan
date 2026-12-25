//! GraphQL over HTTP. Subscriptions use a WebSocket or server-sent events.
//! Without a query, asks the server for its schema.

const std = @import("std");
const http = @import("http.zig");
const websocket = @import("websocket.zig");
const query_text = @import("graphql_query.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Request = struct {
    http: http.Request,
    /// The user left the query empty, so the answer is the schema.
    explore: bool,
    /// What to subscribe to. `http` then only opens the connection, unless
    /// `streams` is set.
    subscription: ?[]const u8 = null,
    /// The user asked for server-sent events, so no WebSocket is tried.
    streams: bool = false,

    /// The request a redirect asks for. The query is sent again, unless the
    /// server says to GET the answer elsewhere. Everything returned lives in
    /// `arena`.
    pub fn follow(self: Request, arena: Allocator, response: http.Response) !Request {
        const next = try http.follow(arena, self.http, response);
        return .{
            .http = next,
            .explore = self.explore and next.method == .POST,
            .subscription = if (self.subscription) |payload| try arena.dupe(u8, payload) else null,
            .streams = self.streams,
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
    var accept: ?[]const u8 = null;
    var lines: http.HeaderLines = .init(headers);
    while (try lines.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "accept")) {
        accept = h.value;
    };
    if (kind == .subscription) {
        const opening = try http.prepare(arena, .{ .url = url, .headers = headers });
        const streams = std.ascii.indexOfIgnoreCase(accept orelse "", "text/event-stream") != null;
        return .{
            .explore = false,
            .http = if (streams) try overHttp(arena, opening, body.written()) else opening,
            .subscription = body.written(),
            .streams = streams,
        };
    }

    var request: Request = .{ .explore = explore, .http = try http.prepare(arena, .{
        .method = .POST,
        .url = url,
        .headers = if (accept == null)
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
                if (query_text.isNameStart(first[0])) self.skipSelection(null);
                continue;
            };
            const second = self.token();
            const named = if (second) |t| query_text.isNameStart(t[0]) else false;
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
                    self.at = query_text.endOfString(text, start).end;
                    return text[start..self.at];
                },
                else => |c| {
                    self.at += 1;
                    if (query_text.isNameStart(c)) while (self.at < text.len and (query_text.isNameStart(text[self.at]) or std.ascii.isDigit(text[self.at]))) {
                        self.at += 1;
                    };
                    return text[start..self.at];
                },
            }
        }
        return null;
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
    if (request.subscription) |payload|
        return subscribe(gpa, arena, io, request, payload, progress, detail);
    var response = try http.send(gpa, arena, io, request.http);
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

/// How to subscribe over a WebSocket. The server picks one.
const Protocol = enum {
    /// https://github.com/enisdenjo/graphql-ws/blob/master/PROTOCOL.md
    @"graphql-transport-ws",
    /// The older one, that `subscriptions-transport-ws` gave this name.
    /// https://github.com/apollographql/subscriptions-transport-ws/blob/master/PROTOCOL.md
    @"graphql-ws",

    /// What is offered first, and what if the server picked the wrong one.
    const offers = [_][]const u8{ "graphql-transport-ws, graphql-ws", "graphql-ws" };

    /// What the message that starts a subscription is called.
    fn start(self: Protocol) []const u8 {
        return switch (self) {
            .@"graphql-transport-ws" => "subscribe",
            .@"graphql-ws" => "start",
        };
    }
};

/// Collects events until the server ends the subscription, the user stops it
/// or the limit is reached. A server that has no WebSocket is asked again for
/// server-sent events. One that refuses both gives an ordinary response.
fn subscribe(gpa: Allocator, arena: Allocator, io: Io, request: Request, payload: []const u8, progress: *Progress, detail: *[]const u8) !http.Response {
    const events: Events = .{ .arena = arena, .out = .init(arena), .progress = progress, .detail = detail };
    if (!request.streams) {
        const session: Subscription = .{ .gpa = gpa, .io = io, .request = request.http, .payload = payload, .events = events };
        var response = session.open(arena, Protocol.offers[0]) catch |err| switch (err) {
            error.WrongProtocol => try session.open(arena, Protocol.offers[1]),
            else => |e| return e,
        };
        const final = switch (response.status) {
            101 => return response,
            // These are about more than the WebSocket.
            300...399, 401, 403, 429, 502...504 => true,
            // The signature does not cover another request.
            else => http.isAwsSigned(request.http),
        };
        if (final) {
            try finish(arena, &response, false);
            return response;
        }
    }
    const post = if (request.streams) request.http else try overHttp(arena, request.http, payload);
    var response = try http.sendWith(gpa, arena, io, post, EventStream{ .gpa = gpa, .limit = post.limit, .events = events });
    // The body is a list by now, unless the server did not send events.
    if (progress.events.load(.monotonic) == 0) try finish(arena, &response, false);
    return response;
}

/// A subscription as an ordinary request, answered with server-sent events.
/// https://github.com/enisdenjo/graphql-sse/blob/master/PROTOCOL.md
fn overHttp(arena: Allocator, request: http.Request, payload: []const u8) Allocator.Error!http.Request {
    var post = request;
    post.method = .POST;
    post.body = payload;
    // As a GET, the query would be lost.
    post.keeps_post = true;
    if (post.standard.content_type == .default) post.standard.content_type = .{ .override = "application/json" };
    // Compression can hold events back.
    if (post.standard.accept_encoding == .default) post.standard.accept_encoding = .{ .override = "identity" };
    var extra: std.ArrayList(std.http.Header) = .empty;
    for (request.extra) |h| if (!std.ascii.eqlIgnoreCase(h.name, "accept")) try extra.append(arena, h);
    // Some servers compare this as a whole, so there are no alternatives.
    try extra.append(arena, .{ .name = "Accept", .value = "text/event-stream" });
    post.extra = extra.items;
    return post;
}

/// What a subscription received, as a JSON list.
const Events = struct {
    arena: Allocator,
    out: Io.Writer.Allocating,
    progress: *Progress,
    detail: *[]const u8,

    fn fail(self: *const Events, comptime fmt: []const u8, args: anytype) error{ CallFailed, OutOfMemory } {
        self.detail.* = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.CallFailed;
    }

    fn parse(self: *const Events, scratch: Allocator, text: []const u8) !Value {
        return std.json.parseFromSliceLeaky(Value, scratch, text, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => |e| e,
            else => self.fail("The server sent a message that is not valid JSON.", .{}),
        };
    }

    fn add(self: *Events, response: *http.Response, payload: Value) !void {
        if (list(payload, "errors").len > 0) response.failed = true;
        try self.print("{f}", payload);
    }

    /// The error of a subscription as a whole, or a list of them.
    fn addError(self: *Events, response: *http.Response, payload: Value) !void {
        response.failed = true;
        if (payload == .array) try self.print("{{\"errors\":{f}}}", payload) else try self.print("{{\"errors\":[{f}]}}", payload);
    }

    fn print(self: *Events, comptime fmt: []const u8, payload: Value) !void {
        const out = &self.out.writer;
        out.writeAll(if (self.out.written().len == 0) "[" else ",") catch return error.OutOfMemory;
        out.print(fmt, .{std.json.fmt(payload, .{})}) catch return error.OutOfMemory;
        _ = self.progress.events.fetchAdd(1, .release);
    }

    /// Puts the events in the response. `result` is how listening ended.
    fn conclude(self: *Events, response: *http.Response, result: anyerror!void) !void {
        if (result) {
            if (response.failed) response.reason = "with errors";
        } else |err| {
            if (err == error.OutOfMemory or self.progress.events.load(.monotonic) == 0) return err;
            // What arrived before the connection was lost is still worth showing.
            if (!self.progress.keep.load(.acquire)) {
                response.failed = true;
                response.reason = if (self.detail.*.len > 0) self.detail.* else "connection lost";
            }
        }
        self.out.writer.writeAll(if (self.out.written().len == 0) "[]" else "]") catch return error.OutOfMemory;
        response.body = self.out.written();
    }
};

/// Listens to server-sent events.
/// https://html.spec.whatwg.org/multipage/server-sent-events.html
const EventStream = struct {
    gpa: Allocator,
    limit: usize,
    events: Events,

    pub fn stream(self: EventStream, in: *Io.Reader, head: http.Response) !http.Response {
        var events = self.events;
        var response = head;
        try events.conclude(&response, self.listen(in, &events, &response));
        return response;
    }

    fn listen(self: EventStream, in: *Io.Reader, events: *Events, response: *http.Response) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        while (true) {
            _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
            const arena = scratch.allocator();
            var name: []const u8 = "";
            var data: std.ArrayList(u8) = .empty;
            while (true) {
                const room = self.limit -| events.out.written().len -| data.items.len;
                var text: Io.Writer.Allocating = .init(arena);
                _ = in.streamDelimiterLimit(&text.writer, '\n', .limited(room + 1)) catch |err| switch (err) {
                    error.StreamTooLong => {
                        response.truncated = true;
                        return;
                    },
                    error.WriteFailed => return error.OutOfMemory,
                    error.ReadFailed => |e| return e,
                };
                // Without a line break this was the end. An event that was not
                // finished does not count.
                if (in.bufferedLen() == 0) return;
                in.toss(1);
                const line = std.mem.trimEnd(u8, text.written(), "\r");
                if (line.len == 0) break;
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse line.len;
                var value = line[@min(colon + 1, line.len)..];
                if (std.mem.startsWith(u8, value, " ")) value = value[1..];
                if (std.mem.eql(u8, line[0..colon], "event")) {
                    name = value;
                } else if (std.mem.eql(u8, line[0..colon], "data")) {
                    if (data.items.len > 0) try data.append(arena, '\n');
                    try data.appendSlice(arena, value);
                }
            }
            // Servers that do not name their events send only results.
            const kind = if (name.len == 0) .message else std.meta.stringToEnum(enum { message, next, @"error", complete }, name) orelse continue;
            if (kind == .complete) return;
            if (data.items.len == 0) continue;
            const payload = try events.parse(arena, data.items);
            if (kind == .@"error") try events.addError(response, payload) else try events.add(response, payload);
        }
    }
};

/// Listens to a WebSocket.
const Subscription = struct {
    gpa: Allocator,
    io: Io,
    request: http.Request,
    payload: []const u8,
    key: [24]u8 = undefined,
    events: Events,

    fn open(self: Subscription, arena: Allocator, protocols: []const u8) !http.Response {
        var session = self;
        session.key = websocket.makeKey(self.io);
        var upgrade = self.request;
        upgrade.standard.connection = .{ .override = "Upgrade" };
        upgrade.extra = try std.mem.concat(arena, std.http.Header, &.{ self.request.extra, &.{
            .{ .name = "Upgrade", .value = "websocket" },
            .{ .name = "Sec-WebSocket-Version", .value = "13" },
            .{ .name = "Sec-WebSocket-Key", .value = &session.key },
            .{ .name = "Sec-WebSocket-Protocol", .value = protocols },
        } });
        return http.sendWith(self.gpa, arena, self.io, upgrade, session);
    }

    pub fn run(self: Subscription, connection: *std.http.Client.Connection, handshake: http.Response) !http.Response {
        const picked = std.meta.stringToEnum(Protocol, handshake.header("sec-websocket-protocol") orelse "");
        if (picked == null or !websocket.isAccepted(&self.key, handshake.header("sec-websocket-accept") orelse ""))
            return self.events.fail("The server does not offer subscriptions over graphql-transport-ws or graphql-ws.", .{});

        var events = self.events;
        var response = handshake;
        var socket: websocket.Socket = .{ .io = self.io, .connection = connection };
        try events.conclude(&response, self.listen(&socket, picked.?, &events, &response));
        return response;
    }

    fn listen(self: Subscription, socket: *websocket.Socket, protocol: Protocol, events: *Events, response: *http.Response) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        try socket.send(try self.greeting(scratch.allocator()));
        var subscribed = false;
        while (true) {
            _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
            const arena = scratch.allocator();
            const text = socket.receive(arena, self.request.limit -| events.out.written().len) catch |err| switch (err) {
                error.StreamTooLong => {
                    response.truncated = true;
                    return;
                },
                error.EndOfStream => return error.HttpConnectionClosing,
                else => |e| return e,
            } orelse {
                const code = socket.close_code orelse 1005;
                // Many servers agree to the first protocol that is offered,
                // and only then find out that they speak the other one.
                if (!subscribed and protocol == .@"graphql-transport-ws" and (code == 1002 or code == 4406)) return error.WrongProtocol;
                return events.fail("The server closed the subscription: {d} {s}", .{ code, socket.close_reason });
            };
            const message = try events.parse(arena, text);
            const payload = get(message, "payload");
            // `next` and `data` are the same in the two protocols. The older
            // one also sends `ka` to keep the connection, which is ignored.
            switch (std.meta.stringToEnum(enum { connection_ack, connection_error, ping, next, data, @"error", complete }, string(message, "type")) orelse continue) {
                .connection_ack => if (!subscribed) {
                    subscribed = true;
                    try socket.send(try std.fmt.allocPrint(arena, "{{\"id\":\"1\",\"type\":\"{s}\",\"payload\":{s}}}", .{ protocol.start(), self.payload }));
                },
                .connection_error => return events.fail("The server refused the subscription: {f}", .{std.json.fmt(payload, .{})}),
                .ping => try socket.send("{\"type\":\"pong\"}"),
                .next, .data => try events.add(response, payload),
                .@"error" => {
                    try events.addError(response, payload);
                    break;
                },
                .complete => break,
            }
        }
        socket.close() catch {};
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
    \\    directives { name description args { ...Input } }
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
    protocol: []const u8 = "graphql-transport-ws",
    /// Sent once the client has subscribed.
    messages: []const []const u8,
    /// Agrees to the wrong protocol at first, as older servers do.
    confused: bool = false,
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
        if (!self.confused) return;
        self.confused = false;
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
            .extra_headers = &.{.{ .name = "Sec-WebSocket-Protocol", .value = if (self.confused) "graphql-transport-ws" else self.protocol }},
        });
        try socket.flush();
        try self.remember(0, (try socket.readSmallMessage()).data);
        if (self.confused) {
            try socket.writeMessage("\x03\xea", .connection_close); // 1002
            try stream.shutdown(io, .send);
            _ = try reader.interface.discardRemaining();
            return;
        }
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
    try server.start("HTTP/1.1 403 Forbidden\r\nContent-Length: 4\r\n\r\nnope");
    defer server.stop();
    var url_buffer: [64]u8 = undefined;
    const request = try prepare(arena.allocator(), server.url(&url_buffer), "", "subscription { n }", "", "");
    var progress: Progress = .{};
    var detail: []const u8 = "";
    const r = try send(testing.allocator, arena.allocator(), testing.io, request, &progress, &detail);
    try testing.expectEqual(403, r.status);
    try testing.expectEqualStrings("nope", r.body);
    const got = try std.ascii.allocLowerString(arena.allocator(), server.request());
    try testing.expectEqual(1, std.mem.count(u8, got, "\r\nconnection: upgrade\r\n"));
}

test "the older protocol has other names for the same" {
    const Case = struct { []const []const u8, []const u8, []const u8 };
    const event = "{\"type\":\"data\",\"id\":\"1\",\"payload\":{\"data\":1}}";
    for ([_]Case{
        .{ &.{ "{\"type\":\"ka\"}", event, "{\"type\":\"complete\",\"id\":\"1\"}" }, "[{\"data\":1}]", "Switching Protocols" },
        .{ &.{ event, "{\"type\":\"error\",\"id\":\"1\",\"payload\":{\"message\":\"no\"}}" }, "[{\"data\":1},{\"errors\":[{\"message\":\"no\"}]}]", "with errors" },
        .{ &.{ event, "{\"type\":\"connection_error\",\"payload\":{\"message\":\"no\"}}" }, "[{\"data\":1}]", "The server refused the subscription: {\"message\":\"no\"}" },
    }) |case| for ([_]bool{ false, true }) |confused| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var server: TestSocketServer = undefined;
        try server.start(case[0]);
        server.protocol = "graphql-ws";
        server.confused = confused;
        defer server.stop();
        var detail: []const u8 = "";
        const r = try testSubscribe(arena.allocator(), &server, http.max_body, &detail);
        try testing.expectEqualStrings(case[1], r.body);
        try testing.expectEqualStrings(case[2], r.reason);
        try testing.expect(std.mem.startsWith(u8, server.received[1][0..server.received_len[1]], "{\"id\":\"1\",\"type\":\"start\","));
    };
}

/// Subscribes to a server that answers the WebSocket with `refusal`, if it is
/// not empty, and then sends `events`.
fn testStream(arena: Allocator, server: *http.TestServer, refusal: []const u8, events: []const u8, limit: usize) !http.Response {
    const reply = try std.fmt.allocPrint(arena, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nContent-Length: {d}\r\n\r\n{s}", .{ events.len, events });
    try server.start(if (refusal.len > 0) refusal else reply);
    defer server.stop();
    if (refusal.len > 0) server.second = reply;
    var url_buffer: [64]u8 = undefined;
    var request = try prepare(arena, server.url(&url_buffer), if (refusal.len > 0) "X-Id: 7\nAccept: a/b" else "accept: text/event-stream", "subscription { n }", "", "");
    request.http.limit = limit;
    var progress: Progress = .{};
    var detail: []const u8 = "";
    const r = try send(testing.allocator, arena, testing.io, request, &progress, &detail);
    const got = try std.ascii.allocLowerString(arena, server.request());
    try testing.expect(std.mem.startsWith(u8, got, "post /x "));
    try testing.expectEqual(1, std.mem.count(u8, got, "\r\naccept: "));
    try testing.expect(std.mem.indexOf(u8, got, "\r\naccept: text/event-stream\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, got, "\r\n\r\n{\"query\":\"subscription { n }\"}"));
    return r;
}

test "a server without a WebSocket is asked for server-sent events" {
    const refusal = "HTTP/1.1 400 Bad Request\r\nContent-Length: 4\r\n\r\nnope";
    const long = "event: next\ndata: \"" ++ "x" ** 70_000 ++ "\"\n\n";
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ ": hi\n\nevent: next\ndata: {\"data\":1}\n\nevent:next\r\nid: 4\r\ndata:{\"data\":\r\ndata:2}\r\n\r\nevent: complete\n\nevent: next\ndata: 3\n\n", "[{\"data\":1},{\"data\":2}]", false },
        // Without names, an end or a last line break.
        .{ "data: {\"data\":1}\n\nevent: other\ndata: ?\n\ndata: {\"data\":2}\n", "[{\"data\":1}]", false },
        .{ "event: next\ndata: {\"errors\":[{}]}\n\n", "[{\"errors\":[{}]}]", true },
        .{ "event: error\ndata: {\"message\":\"no\"}\n\n", "[{\"errors\":[{\"message\":\"no\"}]}]", true },
        .{ "data: 1\n\ndata: {oops\n\n", "[1]", true },
        .{ "event: complete\n\n", "[]", false },
        .{ long, "[\"" ++ "x" ** 70_000 ++ "\"]", false },
    }) |case| for ([_][]const u8{ refusal, "" }) |first| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var server: http.TestServer = undefined;
        const r = try testStream(arena.allocator(), &server, first, case[0], http.max_body);
        try testing.expectEqual(200, r.status);
        try testing.expectEqualStrings(case[1], r.body);
        try testing.expectEqual(case[2], r.failed);
        try testing.expect(!r.truncated);
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: http.TestServer = undefined;
    const r = try testStream(arena.allocator(), &server, refusal, "data: 1\n\n" ** 50, 40);
    try testing.expect(r.truncated and !r.failed);
    try testing.expect(r.body.len <= 45 and try std.json.validate(arena.allocator(), r.body));
}

test "a server without any subscriptions is shown as it answered the query" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    server.second = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 15\r\n\r\n{\"errors\":[{}]}";
    var url_buffer: [64]u8 = undefined;
    const request = try prepare(arena.allocator(), server.url(&url_buffer), "", "subscription { n }", "", "");
    var progress: Progress = .{};
    var detail: []const u8 = "";
    const r = try send(testing.allocator, arena.allocator(), testing.io, request, &progress, &detail);
    try testing.expect(r.failed);
    try testing.expectEqualStrings("{\"errors\":[{}]}", r.body);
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
