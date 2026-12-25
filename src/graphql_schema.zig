//! What a GraphQL server offers, from the answer to an introspection query.

const std = @import("std");
const display = @import("display.zig");
const query = @import("graphql_query.zig");
const Allocator = std.mem.Allocator;
const Json = std.json.Value;
const TypeRef = query.TypeRef;

pub const Kind = enum { SCALAR, OBJECT, INTERFACE, UNION, ENUM, INPUT_OBJECT };

/// An argument, or a field of an input object.
pub const Input = struct {
    name: []const u8,
    description: []const u8 = "",
    type: *const TypeRef,
    /// As it is written in a query.
    default: ?[]const u8 = null,

    pub fn required(self: Input) bool {
        return self.type.* == .non_null and self.default == null;
    }

    pub fn format(self: Input, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}: {f}", .{ self.name, self.type.* });
        if (self.default) |default| try w.print(" = {s}", .{default});
    }
};

pub const Field = struct {
    name: []const u8,
    description: []const u8 = "",
    arguments: []const Input = &.{},
    type: *const TypeRef,
    /// Why it should not be used any more. The reason can be empty.
    deprecated: ?[]const u8 = null,

    pub fn format(self: Field, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(self.name);
        for (self.arguments, 0..) |argument, i| try w.print("{s}{f}", .{ if (i == 0) "(" else ", ", argument });
        try w.print("{s}: {f}", .{ if (self.arguments.len > 0) ")" else "", self.type.* });
    }

    pub fn takesNothing(self: Field) bool {
        for (self.arguments) |argument| if (argument.required()) return false;
        return true;
    }
};

pub const EnumValue = struct { name: []const u8, description: []const u8 = "", deprecated: ?[]const u8 = null };

pub const Type = struct {
    kind: Kind,
    name: []const u8,
    description: []const u8 = "",
    fields: []const Field = &.{},
    inputs: []const Input = &.{},
    values: []const EnumValue = &.{},
    interfaces: []const []const u8 = &.{},
    /// The types an interface or union stands for.
    possible: []const []const u8 = &.{},

    /// Whether a query has to say which of its fields it wants.
    pub fn isComposite(self: *const Type) bool {
        return switch (self.kind) {
            .OBJECT, .INTERFACE, .UNION => true,
            .SCALAR, .ENUM, .INPUT_OBJECT => false,
        };
    }
};

pub const Directive = struct { name: []const u8, description: []const u8 = "", arguments: []const Input = &.{} };

const string_type: TypeRef = .{ .named = "String" };
const needed_string: TypeRef = .{ .non_null = &string_type };
/// These exist on every server, but are not in its schema.
const typename_field: Field = .{ .name = "__typename", .description = "The name of this object's type.", .type = &needed_string };
const schema_field: Field = .{ .name = "__schema", .type = &.{ .non_null = &.{ .named = "__Schema" } } };
const type_field: Field = .{ .name = "__type", .type = &.{ .named = "__Type" }, .arguments = &.{.{ .name = "name", .type = &needed_string }} };

pub const Schema = struct {
    types: []const Type,
    by_name: std.StringHashMapUnmanaged(*const Type),
    directives: []const Directive,
    query: ?*const Type,
    mutation: ?*const Type,
    subscription: ?*const Type,

    /// Everything returned lives in `arena`, nothing points into `body`.
    pub fn parse(arena: Allocator, body: []const u8) error{ NoSchema, OutOfMemory }!Schema {
        var temporary: std.heap.ArenaAllocator = .init(arena);
        defer temporary.deinit();
        const value = std.json.parseFromSliceLeaky(Json, temporary.allocator(), body, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.NoSchema,
        };
        const from = get(get(value, "data"), "__schema");
        if (from != .object) return error.NoSchema;

        var types: std.ArrayList(Type) = .empty;
        for (list(from, "types")) |t| {
            const name = try nameOf(arena, t) orelse continue;
            try types.append(arena, .{
                .kind = std.meta.stringToEnum(Kind, string(t, "kind")) orelse continue,
                .name = name,
                .description = try text(arena, t, "description"),
                .fields = try readFields(arena, list(t, "fields")),
                .inputs = try readInputs(arena, list(t, "inputFields")),
                .values = try readValues(arena, list(t, "enumValues")),
                .interfaces = try readNames(arena, list(t, "interfaces")),
                .possible = try readNames(arena, list(t, "possibleTypes")),
            });
        }
        var directives: std.ArrayList(Directive) = .empty;
        for (list(from, "directives")) |d| try directives.append(arena, .{
            .name = try nameOf(arena, d) orelse continue,
            .description = try text(arena, d, "description"),
            .arguments = try readInputs(arena, list(d, "args")),
        });

        var schema: Schema = .{
            .types = types.items,
            .by_name = .empty,
            .directives = directives.items,
            .query = null,
            .mutation = null,
            .subscription = null,
        };
        for (types.items) |*t| try schema.by_name.put(arena, t.name, t);
        schema.query = schema.find(string(get(from, "queryType"), "name"));
        schema.mutation = schema.find(string(get(from, "mutationType"), "name"));
        schema.subscription = schema.find(string(get(from, "subscriptionType"), "name"));
        if (schema.query == null) return error.NoSchema;
        return schema;
    }

    pub fn find(self: *const Schema, name: []const u8) ?*const Type {
        return self.by_name.get(name);
    }

    pub fn root(self: *const Schema, kind: query.Definition.Kind) ?*const Type {
        return switch (kind) {
            .query => self.query,
            .mutation => self.mutation,
            .subscription => self.subscription,
            .fragment => null,
        };
    }

    pub fn field(self: *const Schema, on: *const Type, name: []const u8) ?*const Field {
        for (on.fields) |*f| if (std.mem.eql(u8, f.name, name)) return f;
        if (!on.isComposite()) return null;
        if (std.mem.eql(u8, name, typename_field.name)) return &typename_field;
        if (on != self.query) return null;
        for ([_]*const Field{ &schema_field, &type_field }) |f| if (std.mem.eql(u8, name, f.name)) return f;
        return null;
    }

    pub fn directive(self: *const Schema, name: []const u8) ?*const Directive {
        for (self.directives) |*d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }
};

pub fn findInput(inputs: []const Input, name: []const u8) ?*const Input {
    for (inputs) |*input| if (std.mem.eql(u8, input.name, name)) return input;
    return null;
}

// Missing or misshapen parts read as null, "" or an empty list.

fn get(value: Json, name: []const u8) Json {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn string(value: Json, name: []const u8) []const u8 {
    const found = get(value, name);
    return if (found == .string) found.string else "";
}

fn list(value: Json, name: []const u8) []const Json {
    const found = get(value, name);
    return if (found == .array) found.array.items else &.{};
}

/// Servers are not trusted to keep control characters out of their texts.
fn text(arena: Allocator, value: Json, name: []const u8) ![]const u8 {
    return std.mem.trim(u8, try display.sanitize(arena, string(value, name)), " \n");
}

/// Null for what could not be used in a query anyway.
fn nameOf(arena: Allocator, value: Json) !?[]const u8 {
    const name = string(value, "name");
    return if (query.isName(name)) try arena.dupe(u8, name) else null;
}

fn readNames(arena: Allocator, values: []const Json) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (values) |v| try names.append(arena, try nameOf(arena, v) orelse continue);
    return names.items;
}

fn readFields(arena: Allocator, values: []const Json) ![]const Field {
    var fields: std.ArrayList(Field) = .empty;
    for (values) |v| try fields.append(arena, .{
        .name = try nameOf(arena, v) orelse continue,
        .description = try text(arena, v, "description"),
        .arguments = try readInputs(arena, list(v, "args")),
        .type = try readType(arena, get(v, "type"), 0) orelse continue,
        .deprecated = try readDeprecated(arena, v),
    });
    return fields.items;
}

fn readInputs(arena: Allocator, values: []const Json) ![]const Input {
    var inputs: std.ArrayList(Input) = .empty;
    for (values) |v| try inputs.append(arena, .{
        .name = try nameOf(arena, v) orelse continue,
        .description = try text(arena, v, "description"),
        .type = try readType(arena, get(v, "type"), 0) orelse continue,
        .default = if (get(v, "defaultValue") == .string) try text(arena, v, "defaultValue") else null,
    });
    return inputs.items;
}

fn readValues(arena: Allocator, values: []const Json) ![]const EnumValue {
    var found: std.ArrayList(EnumValue) = .empty;
    for (values) |v| try found.append(arena, .{
        .name = try nameOf(arena, v) orelse continue,
        .description = try text(arena, v, "description"),
        .deprecated = try readDeprecated(arena, v),
    });
    return found.items;
}

fn readDeprecated(arena: Allocator, value: Json) !?[]const u8 {
    const deprecated = get(value, "isDeprecated");
    return if (deprecated == .bool and deprecated.bool) try text(arena, value, "deprecationReason") else null;
}

fn readType(arena: Allocator, value: Json, depth: usize) Allocator.Error!?*const TypeRef {
    // The introspection query does not ask for more than this.
    if (depth > 10) return null;
    const kind = string(value, "kind");
    const ref = try arena.create(TypeRef);
    const non_null = std.mem.eql(u8, kind, "NON_NULL");
    if (non_null or std.mem.eql(u8, kind, "LIST")) {
        const inner = try readType(arena, get(value, "ofType"), depth + 1) orelse return null;
        ref.* = if (non_null) .{ .non_null = inner } else .{ .list = inner };
    } else ref.* = .{ .named = try nameOf(arena, value) orelse return null };
    return ref;
}

const testing = std.testing;

/// The schema the tests of everything around it use.
pub const test_body =
    \\{"data":{"__schema":{"queryType":{"name":"Query"},"mutationType":{"name":"Mutation"},"subscriptionType":null,
    \\"directives":[{"name":"include","args":[{"name":"if","type":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"Boolean"}}}]}],
    \\"types":[
    \\{"kind":"SCALAR","name":"Int"},{"kind":"SCALAR","name":"ID"},{"kind":"SCALAR","name":"String"},{"kind":"SCALAR","name":"Boolean"},{"kind":"SCALAR","name":"Float"},{"kind":"SCALAR","name":"Date"},
    \\{"kind":"OBJECT","name":"Query","fields":[
    \\ {"name":"user","description":"One user,\nby ID.","args":[{"name":"id","type":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"ID"}}}],"type":{"kind":"OBJECT","name":"User"}},
    \\ {"name":"users","args":[{"name":"first","type":{"kind":"SCALAR","name":"Int"},"defaultValue":"10"},{"name":"role","type":{"kind":"ENUM","name":"Role"}}],
    \\  "type":{"kind":"NON_NULL","ofType":{"kind":"LIST","ofType":{"kind":"NON_NULL","ofType":{"kind":"OBJECT","name":"User"}}}}},
    \\ {"name":"search","args":[],"type":{"kind":"LIST","ofType":{"kind":"UNION","name":"Result"}}}]},
    \\{"kind":"OBJECT","name":"Mutation","fields":[
    \\ {"name":"createUser","args":[{"name":"input","type":{"kind":"NON_NULL","ofType":{"kind":"INPUT_OBJECT","name":"NewUser"}}}],"type":{"kind":"OBJECT","name":"User"}}]},
    \\{"kind":"OBJECT","name":"User","description":"Somebody \u001b[2J","interfaces":[{"name":"Node"}],"fields":[
    \\ {"name":"id","type":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"ID"}}},
    \\ {"name":"name","type":{"kind":"SCALAR","name":"String"}},
    \\ {"name":"nick","isDeprecated":true,"deprecationReason":"Use name.","type":{"kind":"SCALAR","name":"String"}},
    \\ {"name":"role","type":{"kind":"ENUM","name":"Role"}},
    \\ {"name":"friends","args":[{"name":"first","type":{"kind":"SCALAR","name":"Int"}}],"type":{"kind":"LIST","ofType":{"kind":"OBJECT","name":"User"}}}]},
    \\{"kind":"OBJECT","name":"Post","interfaces":[{"name":"Node"}],"fields":[{"name":"id","type":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"ID"}}},{"name":"author","type":{"kind":"OBJECT","name":"User"}}]},
    \\{"kind":"INTERFACE","name":"Node","fields":[{"name":"id","type":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"ID"}}}],"possibleTypes":[{"name":"User"},{"name":"Post"}]},
    \\{"kind":"UNION","name":"Result","possibleTypes":[{"name":"User"},{"name":"Post"}]},
    \\{"kind":"ENUM","name":"Role","enumValues":[{"name":"ADMIN"},{"name":"GUEST","description":"Just looking"}]},
    \\{"kind":"INPUT_OBJECT","name":"NewUser","inputFields":[
    \\ {"name":"name","type":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"String"}}},
    \\ {"name":"role","type":{"kind":"NON_NULL","ofType":{"kind":"ENUM","name":"Role"}}},
    \\ {"name":"tags","type":{"kind":"LIST","ofType":{"kind":"NON_NULL","ofType":{"kind":"SCALAR","name":"String"}}}}]},
    \\{"kind":"OBJECT","name":"no name","fields":[]},{"kind":"NEW","name":"New"},7
    \\]}}}
;

test "a schema is read, without what cannot be used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const schema: Schema = try .parse(arena.allocator(), test_body);
    try testing.expectEqual(14, schema.types.len);
    const user = schema.find("User").?;
    try testing.expectEqualStrings("Somebody \u{fffd}[2J", user.description);
    try testing.expectEqualStrings("Use name.", schema.field(user, "nick").?.deprecated.?);
    try testing.expectFmt("users(first: Int = 10, role: Role): [User!]!", "{f}", .{schema.field(schema.query.?, "users").?.*});
    try testing.expect(schema.field(schema.query.?, "__type") != null);
    try testing.expect(schema.field(user, "__type") == null);
    try testing.expect(schema.field(schema.find("Result").?, "__typename") != null);
    try testing.expect(!schema.field(schema.query.?, "user").?.takesNothing());

    for ([_][]const u8{ "", "[]", "{\"data\":null}", "{\"data\":{\"__schema\":{}}}", "<html>" }) |body|
        try testing.expectError(error.NoSchema, Schema.parse(arena.allocator(), body));
}

fn parseAndFree(gpa: Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try Schema.parse(arena.allocator(), test_body);
}

test "reading a schema survives running out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, parseAndFree, .{});
}
