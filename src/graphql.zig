//! GraphQL over HTTP. Without a query, asks the server for its schema.

const std = @import("std");
const http = @import("http.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Request = struct {
    http: http.Request,
    /// The user left the query empty, so the answer is the schema.
    explore: bool,
};

pub const Error = http.DraftError || error{InvalidVariables};

/// Everything returned lives in `arena`.
pub fn prepare(arena: Allocator, url: []const u8, headers: []const u8, query: []const u8, variables: []const u8) Error!Request {
    const explore = std.mem.trim(u8, query, " \t\r\n").len == 0;
    var body: Io.Writer.Allocating = .init(arena);
    writeBody(&body.writer, if (explore) introspection else query, if (explore) "" else try checkVariables(arena, variables)) catch
        return error.OutOfMemory;

    var accept = true;
    var lines: http.HeaderLines = .init(headers);
    while (try lines.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "accept")) {
        accept = false;
    };
    return .{ .explore = explore, .http = try http.prepare(arena, .{
        .method = .POST,
        .url = url,
        .headers = if (accept)
            try std.mem.concat(arena, u8, &.{ headers, "\nAccept: application/graphql-response+json, application/json;q=0.9" })
        else
            headers,
        .body = body.written(),
    }) };
}

fn writeBody(out: *Io.Writer, query: []const u8, variables: []const u8) Io.Writer.Error!void {
    try out.writeAll("{\"query\":");
    try std.json.Stringify.encodeJsonString(query, .{}, out);
    // As typed, so numbers stay exact.
    if (variables.len > 0) try out.print(",\"variables\":{s}", .{variables});
    try out.writeAll("}");
}

fn checkVariables(arena: Allocator, text: []const u8) error{ InvalidVariables, OutOfMemory }![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] != '{' or !try std.json.validate(arena, trimmed)) return error.InvalidVariables;
    return trimmed;
}

pub fn send(gpa: Allocator, arena: Allocator, io: Io, request: Request) !http.Response {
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
    const r = try prepare(arena.allocator(), "http://x", "A: 1", "{ a(b: \"c\") }\n", " {\"n\": 12345678901234567890}\n");
    try testing.expectEqualStrings(
        \\{"query":"{ a(b: \"c\") }\n","variables":{"n": 12345678901234567890}}
    , r.http.body);
    try testing.expect(!r.explore);
    try testing.expectEqual(.POST, r.http.method);
    try testing.expectEqualStrings("application/json", r.http.standard.content_type.override);
    try testing.expectEqual(2, r.http.extra.len);

    // The user's own Accept wins.
    const own = try prepare(arena.allocator(), "http://x", "accept: a/b", "", "ignored");
    try testing.expectEqual(1, own.http.extra.len);
    try testing.expect(own.explore);
}

test "variables must be a JSON object" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "[1]", "{a: 1}", "{}{}", "x" }) |variables|
        try testing.expectError(error.InvalidVariables, prepare(arena.allocator(), "http://x", "", "{a}", variables));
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
