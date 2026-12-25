//! Writes a field that was picked from the schema into a query.

const std = @import("std");
const query = @import("graphql_query.zig");
const schemas = @import("graphql_schema.zig");
const Schema = schemas.Schema;
const Allocator = std.mem.Allocator;

/// So many fields are selected at most, for a start.
const max_fields = 10;
/// Input objects can need each other in circles.
const max_nesting = 5;

/// What is typed at a place in the query, as far as the schema knows it.
pub const Place = struct { on: *const schemas.Type, field: *const schemas.Field };

/// Finds the field at a place in the text.
pub fn fieldAt(arena: Allocator, schema: *const Schema, text: []const u8, cursor: usize) Allocator.Error!?Place {
    const doc = try query.parse(arena, text);
    var sets: std.ArrayList(TypedSet) = .empty;
    for (doc.definitions) |d| try collect(arena, schema, &sets, d.set, startOf(schema, d));
    for (sets.items) |s| for (s.set.items) |item| {
        if (item.kind != .field or cursor < item.name.at or cursor > item.name.at + item.name.text.len) continue;
        return .{ .on = s.on, .field = schema.field(s.on, item.name.text) orelse return null };
    };
    return null;
}

pub const Edit = struct { text: []const u8, cursor: usize };

/// Adds a field of `on` to a selection of that type: the innermost one around
/// the cursor, or else the first one. The fields of an entry point also get an
/// operation of their own if there is none. The result lives in `arena`.
pub fn insert(
    arena: Allocator,
    schema: *const Schema,
    text: []const u8,
    cursor: usize,
    on: *const schemas.Type,
    field: *const schemas.Field,
) error{ OutOfMemory, BrokenQuery, NoPlace, AlreadyThere }!Edit {
    const doc = try query.parse(arena, text);
    if (doc.problem != null) return error.BrokenQuery;
    var sets: std.ArrayList(TypedSet) = .empty;
    for (doc.definitions) |d| try collect(arena, schema, &sets, d.set, startOf(schema, d));

    var place: ?query.Set = null;
    var around = false;
    for (sets.items) |s| if (s.on == on) {
        const is_around = cursor > s.set.open and cursor <= s.set.close;
        // Later ones around the cursor are further in.
        if (place != null and !is_around) continue;
        place = s.set;
        around = is_around;
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const set = place orelse {
        const kind: query.Definition.Kind = if (on == schema.query)
            .query
        else if (on == schema.mutation)
            .mutation
        else if (on == schema.subscription)
            .subscription
        else
            return error.NoPlace;
        const before = std.mem.trimEnd(u8, text, " \t\r\n");
        w.print("{s}{s}{s} ", .{ before, if (before.len > 0) "\n\n" else "", @tagName(kind) }) catch return error.OutOfMemory;
        // Several operations need names.
        if (doc.definitions.len > 0) w.print("{c}{s} ", .{ std.ascii.toUpper(field.name[0]), field.name[1..] }) catch return error.OutOfMemory;
        w.writeAll("{\n  ") catch return error.OutOfMemory;
        writeField(w, schema, field, 2) catch return error.OutOfMemory;
        const end = out.written().len;
        w.writeAll("\n}\n") catch return error.OutOfMemory;
        return .{ .text = out.written(), .cursor = end };
    };
    for (set.items) |item| {
        if (item.kind == .field and item.alias == null and std.mem.eql(u8, item.name.text, field.name)) return error.AlreadyThere;
    }

    const line = if (std.mem.lastIndexOfScalar(u8, text[0..set.open], '\n')) |i| i + 1 else 0;
    var outer: usize = 0;
    while (text[line + outer] == ' ') outer += 1;
    // A comment at the end of the last line stays there.
    const before = std.mem.trimEnd(u8, text[0..set.close], " \t\r\n");
    w.print("{s}\n", .{before}) catch return error.OutOfMemory;
    w.splatByteAll(' ', outer + 2) catch return error.OutOfMemory;
    writeField(w, schema, field, outer + 2) catch return error.OutOfMemory;
    const end = out.written().len;
    w.writeAll("\n") catch return error.OutOfMemory;
    w.splatByteAll(' ', outer) catch return error.OutOfMemory;
    w.writeAll(text[set.close..]) catch return error.OutOfMemory;
    return .{ .text = out.written(), .cursor = end };
}

const TypedSet = struct { set: query.Set, on: *const schemas.Type };

fn startOf(schema: *const Schema, d: query.Definition) ?*const schemas.Type {
    return if (d.kind == .fragment) schema.find(d.on.text) else schema.root(d.kind);
}

fn collect(arena: Allocator, schema: *const Schema, sets: *std.ArrayList(TypedSet), set: query.Set, on: ?*const schemas.Type) Allocator.Error!void {
    const t = on orelse return;
    try sets.append(arena, .{ .set = set, .on = t });
    for (set.items) |item| if (item.set) |inner| try collect(arena, schema, sets, inner, switch (item.kind) {
        .field => if (schema.field(t, item.name.text)) |f| schema.find(f.type.base()) else null,
        .inline_fragment => if (item.name.text.len == 0) t else schema.find(item.name.text),
        .spread => null,
    });
}

const Error = std.Io.Writer.Error;

/// With the arguments it needs, and a few of the fields it has.
fn writeField(w: *std.Io.Writer, schema: *const Schema, field: *const schemas.Field, indent: usize) Error!void {
    try w.writeAll(field.name);
    var first = true;
    for (field.arguments) |argument| if (argument.required()) {
        try w.print("{s}{s}: ", .{ if (first) "(" else ", ", argument.name });
        try writeValue(w, schema, argument.type, 0);
        first = false;
    };
    if (!first) try w.writeAll(")");

    const t = schema.find(field.type.base()) orelse return;
    if (!t.isComposite()) return;
    try w.writeAll(" {\n");
    var count: usize = 0;
    for (t.fields) |*f| {
        const inner = schema.find(f.type.base()) orelse continue;
        if (count == max_fields or inner.isComposite() or !f.takesNothing() or f.deprecated != null) continue;
        try w.splatByteAll(' ', indent + 2);
        try w.print("{s}\n", .{f.name});
        count += 1;
    }
    if (count == 0) {
        try w.splatByteAll(' ', indent + 2);
        try w.writeAll("__typename\n");
    }
    try w.splatByteAll(' ', indent);
    try w.writeAll("}");
}

/// Something of the right type, for the user to change.
fn writeValue(w: *std.Io.Writer, schema: *const Schema, ref: *const query.TypeRef, nesting: usize) Error!void {
    const inner = ref.nullable();
    if (inner.* == .list) return w.writeAll("[]");
    const t = schema.find(inner.named) orelse return w.writeAll("\"\"");
    switch (t.kind) {
        .ENUM => try w.writeAll(if (t.values.len > 0) t.values[0].name else "null"),
        .INPUT_OBJECT => {
            try w.writeAll("{");
            var first = true;
            if (nesting < max_nesting) for (t.inputs) |input| if (input.required()) {
                try w.print("{s}{s}: ", .{ if (first) "" else ", ", input.name });
                try writeValue(w, schema, input.type, nesting + 1);
                first = false;
            };
            try w.writeAll("}");
        },
        else => try w.writeAll(if (std.mem.eql(u8, t.name, "Int") or std.mem.eql(u8, t.name, "Float"))
            "0"
        else if (std.mem.eql(u8, t.name, "Boolean"))
            "false"
        else
            "\"\""),
    }
}

const testing = std.testing;

/// The cursor is where the `|` is, before and after.
fn expectInsert(schema: *const Schema, path: [2][]const u8, marked: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cursor = std.mem.indexOfScalar(u8, marked, '|').?;
    const text = try std.mem.concat(a, u8, &.{ marked[0..cursor], marked[cursor + 1 ..] });
    const on = schema.find(path[0]).?;
    const edit = try insert(a, schema, text, cursor, on, schema.field(on, path[1]).?);
    try testing.expectEqualStrings(expected, try std.mem.concat(a, u8, &.{ edit.text[0..edit.cursor], "|", edit.text[edit.cursor..] }));
    // What is written is correct, apart from operations without a name.
    for (try @import("graphql_check.zig").check(a, schema, edit.text, "", "")) |p|
        try testing.expect(std.mem.startsWith(u8, p.message, "Give every operation"));
}

test "a field goes where its type is selected" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const schema: Schema = try .parse(arena.allocator(), schemas.test_body);
    try expectInsert(&schema, .{ "Query", "user" }, "|", "query {\n  user(id: \"\") {\n    id\n    name\n    role\n  }|\n}\n");
    try expectInsert(&schema, .{ "Mutation", "createUser" }, "{ search { __typename } }|\n",
        \\{ search { __typename } }
        \\
        \\mutation CreateUser {
        \\  createUser(input: {name: "", role: ADMIN}) {
        \\    id
        \\    name
        \\    role
        \\  }|
        \\}
        \\
    );
    try expectInsert(&schema, .{ "Query", "search" }, "|{ user(id: 1) { id } }", "{ user(id: 1) { id }\n  search {\n    __typename\n  }|\n}");
    // The selection around the cursor wins over an earlier one.
    const nested = "{{\n  user(id: 1) {{\n    id{s}\n    friends {{\n      id{s}\n    }}\n  }}\n}}\n";
    try expectInsert(&schema, .{ "User", "name" }, std.fmt.comptimePrint(nested, .{ "", " # me|" }), std.fmt.comptimePrint(nested, .{ "", " # me\n      name|" }));
    try expectInsert(&schema, .{ "User", "name" }, "|" ++ std.fmt.comptimePrint(nested, .{ "", "" }),
        \\{
        \\  user(id: 1) {
        \\    id
        \\    friends {
        \\      id
        \\    }
        \\    name|
        \\  }
        \\}
        \\
    );

    const a = arena.allocator();
    const post = schema.find("Post").?;
    try testing.expectError(error.NoPlace, insert(a, &schema, "{ user(id: 1) { id } }", 0, post, &post.fields[0]));
    try testing.expectError(error.BrokenQuery, insert(a, &schema, "{ user(", 0, post, &post.fields[0]));
    try testing.expectError(error.AlreadyThere, insert(a, &schema, "{ search { ... on Post { id } } }", 0, post, &post.fields[0]));
}

test "the field under the cursor is found" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const schema: Schema = try .parse(arena.allocator(), schemas.test_body);
    const text = "{ u: user(id: 1) { name } nope }";
    const name = (try fieldAt(arena.allocator(), &schema, text, std.mem.indexOf(u8, text, "ame").?)).?;
    try testing.expectEqualStrings("User", name.on.name);
    try testing.expectEqualStrings("name", name.field.name);
    for ([_]usize{ 0, 3, text.len - 3, text.len }) |cursor| try testing.expectEqual(null, try fieldAt(arena.allocator(), &schema, text, cursor));
}
