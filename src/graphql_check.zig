//! Checks a query against the schema before it is sent. The server has the
//! last word, so what is uncertain is not reported.

const std = @import("std");
const query = @import("graphql_query.zig");
const Schema = @import("graphql_schema.zig").Schema;
const schemas = @import("graphql_schema.zig");
const Allocator = std.mem.Allocator;
const Definition = query.Definition;
const Problem = query.Problem;
const TypeRef = query.TypeRef;

const max_problems = 100;

/// Problems in the order they are in the text. Without a schema only the
/// syntax is checked. `variables` is the JSON that is sent with the query, and
/// `operation` the name of the one to send. The result lives in `arena`.
pub fn check(arena: Allocator, schema: ?*const Schema, text: []const u8, variables: []const u8, operation: []const u8) Allocator.Error![]const Problem {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return &.{};
    const doc = try query.parse(arena, text);
    if (doc.problem) |problem| return arena.dupe(Problem, &.{problem});
    var checker: Checker = .{ .arena = arena, .schema = schema orelse return &.{}, .doc = doc };
    try checker.document(variables, std.mem.trim(u8, operation, " \t"));
    std.mem.sort(Problem, checker.problems.items, {}, before);
    return checker.problems.items;
}

fn before(_: void, a: Problem, b: Problem) bool {
    return a.at < b.at;
}

/// Where a variable is used, and as what.
const Usage = struct {
    name: []const u8,
    at: usize,
    /// Null inside a value of which the server alone knows the type.
    type: ?*const TypeRef,
    has_default: bool,
};

/// What a definition uses, to look at once every definition is known.
const Uses = struct {
    variables: std.ArrayList(Usage) = .empty,
    fragments: std.ArrayList([]const u8) = .empty,
};

const Checker = struct {
    arena: Allocator,
    schema: *const Schema,
    doc: query.Document,
    problems: std.ArrayList(Problem) = .empty,
    uses: *Uses = undefined,

    fn report(self: *Checker, at: usize, len: usize, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        if (self.problems.items.len == max_problems) return;
        // A fragment is reached by several operations.
        for (self.problems.items) |p| if (p.at == at and p.len == len) return;
        try self.problems.append(self.arena, .{ .at = at, .len = len, .message = try std.fmt.allocPrint(self.arena, fmt, args) });
    }

    fn reportName(self: *Checker, name: query.Name, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        return self.report(name.at, name.text.len, fmt, args);
    }

    fn document(self: *Checker, variables: []const u8, operation: []const u8) Allocator.Error!void {
        const definitions = self.doc.definitions;
        const uses = try self.arena.alloc(Uses, definitions.len);
        @memset(uses, .{});
        var operations: usize = 0;
        for (definitions, uses, 0..) |d, *use, i| {
            self.uses = use;
            operations += @intFromBool(d.kind != .fragment);
            try self.definition(d);
            if (d.name) |name| for (definitions[0..i]) |other| {
                if ((other.kind == .fragment) == (d.kind == .fragment) and other.name != null and std.mem.eql(u8, other.name.?.text, name.text))
                    try self.reportName(name, "There is another {s} named {s}.", .{ if (d.kind == .fragment) "fragment" else "operation", name.text });
            };
        }

        const reached = try self.arena.alloc(bool, definitions.len);
        const used = try self.arena.alloc(bool, definitions.len);
        @memset(used, false);
        for (definitions, 0..) |d, i| if (d.kind != .fragment) {
            if (operations > 1 and d.name == null)
                try self.report(d.at, 1, "Give every operation a name, because there are several.", .{});
            @memset(reached, false);
            self.reach(uses, i, reached);
            for (reached, used) |r, *u| u.* = u.* or r;
            const sent = operations == 1 or (d.name != null and std.mem.eql(u8, d.name.?.text, operation));
            try self.checkVariables(d, uses, reached, if (sent) variables else null);
        };
        for (definitions, used) |d, was_used| if (!was_used)
            try self.reportName(d.name.?, "The fragment {s} is not used.", .{d.name.?.text});
    }

    fn reach(self: *Checker, uses: []const Uses, index: usize, reached: []bool) void {
        if (reached[index]) return;
        reached[index] = true;
        for (uses[index].fragments.items) |name| for (self.doc.definitions, 0..) |d, i| {
            if (d.kind == .fragment and std.mem.eql(u8, d.name.?.text, name)) self.reach(uses, i, reached);
        };
    }

    /// `json` is null for an operation that is not going to be sent.
    fn checkVariables(self: *Checker, d: Definition, uses: []const Uses, reached: []const bool, json: ?[]const u8) Allocator.Error!void {
        const values = if (json) |text| try self.readValues(text) else null;
        for (d.variables) |v| {
            const needed = v.type.* == .non_null and v.default == null;
            if (needed) if (values) |object| if (object.get(v.name.text) == null)
                try self.reportName(v.name, "Give {s} a value in the variables.", .{v.name.text});
            if (!isUsed(uses, reached, v.name.text)) try self.reportName(v.name, "The variable {s} is not used.", .{v.name.text});
        }
        for (uses, reached) |use, r| if (r) for (use.variables.items) |usage| {
            const v = for (d.variables) |v| {
                if (std.mem.eql(u8, v.name.text, usage.name)) break v;
            } else {
                try self.report(usage.at, usage.name.len + 1, "The operation does not declare the variable {s}.", .{usage.name});
                continue;
            };
            const wanted = usage.type orelse continue;
            if (self.schema.find(v.type.base()) == null) continue;
            if (!fits(v.type, wanted, usage.has_default or v.default != null))
                try self.report(usage.at, usage.name.len + 1, "This needs {f}, but {s} is {f}.", .{ wanted.*, usage.name, v.type.* });
        };
    }

    fn isUsed(uses: []const Uses, reached: []const bool, name: []const u8) bool {
        for (uses, reached) |use, r| if (r) for (use.variables.items) |usage| {
            if (std.mem.eql(u8, usage.name, name)) return true;
        };
        return false;
    }

    /// Null if the variables are not an object yet.
    fn readValues(self: *Checker, text: []const u8) Allocator.Error!?std.json.ObjectMap {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return .empty;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.arena, trimmed, .{}) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        return if (parsed == .object) parsed.object else null;
    }

    fn definition(self: *Checker, d: Definition) Allocator.Error!void {
        for (d.variables) |v| {
            if (self.schema.find(v.type.base())) |t| {
                if (t.isComposite()) try self.report(v.type_at, v.type.base().len, "{s} cannot be sent, only read.", .{t.name}) else if (v.default) |default| try self.value(default, v.type, false);
            } else try self.report(v.type_at, v.type.base().len, "The schema has no type {s}.", .{v.type.base()});
        }
        try self.directives(d.directives);
        const on = if (d.kind == .fragment)
            try self.fragmentType(d.on)
        else
            self.schema.root(d.kind) orelse
                return self.report(d.at, @tagName(d.kind).len, "The server has no {s}s.", .{@tagName(d.kind)});
        try self.selections(d.set, on);
    }

    fn fragmentType(self: *Checker, name: query.Name) Allocator.Error!?*const schemas.Type {
        const t = self.schema.find(name.text) orelse {
            try self.reportName(name, "The schema has no type {s}.", .{name.text});
            return null;
        };
        if (t.isComposite()) return t;
        try self.reportName(name, "{s} has no fields.", .{name.text});
        return null;
    }

    /// `on` is null after a mistake that leaves the type open.
    fn selections(self: *Checker, set: query.Set, on: ?*const schemas.Type) Allocator.Error!void {
        for (set.items) |s| {
            try self.directives(s.directives);
            switch (s.kind) {
                .spread => {
                    if (self.doc.fragment(s.name.text) == null)
                        try self.reportName(s.name, "There is no fragment {s}.", .{s.name.text});
                    try self.uses.fragments.append(self.arena, s.name.text);
                },
                .inline_fragment => try self.selections(s.set.?, if (s.name.text.len == 0) on else try self.fragmentType(s.name)),
                .field => try self.field(s, on),
            }
        }
    }

    fn field(self: *Checker, s: query.Selection, on: ?*const schemas.Type) Allocator.Error!void {
        const parent = on orelse return self.unknownField(s);
        const f = self.schema.field(parent, s.name.text) orelse {
            try self.reportName(s.name, "{s} has no field {s}.", .{ parent.name, s.name.text });
            return self.unknownField(s);
        };
        try self.arguments(s.name, s.name.text.len, s.arguments, f.arguments);
        const t = self.schema.find(f.type.base());
        if (s.set) |set| {
            if (t != null and !t.?.isComposite())
                return self.report(set.open, 1, "{s} is {f}, which has no fields.", .{ f.name, f.type.* });
            try self.selections(set, t);
        } else if (t != null and t.?.isComposite())
            try self.reportName(s.name, "Say which fields of {s} you want, in {{ }}.", .{t.?.name});
    }

    /// Only notes what is used, so nothing else seems unused.
    fn unknownField(self: *Checker, s: query.Selection) Allocator.Error!void {
        for (s.arguments) |argument| try self.value(argument.value, null, false);
        if (s.set) |set| try self.selections(set, null);
    }

    fn directives(self: *Checker, used: []const query.Directive) Allocator.Error!void {
        for (used) |d| {
            if (self.schema.directive(d.name.text)) |known| {
                try self.arguments(d.name, d.name.text.len, d.arguments, known.arguments);
                continue;
            }
            // Some servers leave out even the ones every server has.
            if (self.schema.directives.len > 0) try self.reportName(d.name, "There is no directive {s}.", .{d.name.text});
            for (d.arguments) |argument| try self.value(argument.value, null, false);
        }
    }

    /// Also checks the fields of an input object. `owner` is what has them, and
    /// `len` how much of it is marked if something is missing.
    fn arguments(self: *Checker, owner: query.Name, len: usize, given: []const query.Argument, known: []const schemas.Input) Allocator.Error!void {
        for (given, 0..) |argument, i| {
            for (given[0..i]) |other| if (std.mem.eql(u8, other.name.text, argument.name.text))
                try self.reportName(argument.name, "{s} is given twice.", .{argument.name.text});
            const input = schemas.findInput(known, argument.name.text) orelse {
                try self.reportName(argument.name, "{s} does not take {s}.", .{ owner.text, argument.name.text });
                try self.value(argument.value, null, false);
                continue;
            };
            try self.value(argument.value, input.type, input.default != null);
        }
        for (known) |input| if (input.required()) {
            for (given) |argument| {
                if (std.mem.eql(u8, argument.name.text, input.name)) break;
            } else try self.report(owner.at, len, "{s} needs {s}: {f}.", .{ owner.text, input.name, input.type.* });
        };
    }

    fn value(self: *Checker, v: query.Value, wanted: ?*const TypeRef, has_default: bool) Allocator.Error!void {
        switch (v.data) {
            .template => return,
            .variable => |name| return self.uses.variables.append(self.arena, .{ .name = name, .at = v.at, .type = wanted, .has_default = has_default }),
            else => {},
        }
        const full = wanted orelse return self.unknownValue(v);
        if (v.data == .null) return if (full.* == .non_null) self.wrong(v, full);
        const ref = full.nullable();
        if (ref.* == .list) {
            // One value also stands for a list with only that.
            if (v.data != .list) return self.value(v, ref.list, false);
            for (v.data.list) |item| try self.value(item, ref.list, false);
            return;
        }
        const t = self.schema.find(ref.named) orelse return self.unknownValue(v);
        const fine = switch (t.kind) {
            .SCALAR => if (std.mem.eql(u8, t.name, "Int"))
                v.data == .int
            else if (std.mem.eql(u8, t.name, "Float"))
                v.data == .int or v.data == .float
            else if (std.mem.eql(u8, t.name, "String"))
                v.data == .string
            else if (std.mem.eql(u8, t.name, "Boolean"))
                v.data == .boolean
            else if (std.mem.eql(u8, t.name, "ID"))
                v.data == .string or v.data == .int
            else
                return self.unknownValue(v),
            .ENUM => blk: {
                if (v.data != .@"enum") break :blk false;
                for (t.values) |known| if (std.mem.eql(u8, known.name, v.data.@"enum")) return;
                return self.report(v.at, v.len, "{s} has no value {s}.", .{ t.name, v.data.@"enum" });
            },
            .INPUT_OBJECT => {
                if (v.data != .object) return self.wrong(v, full);
                return self.arguments(.{ .text = t.name, .at = v.at }, 1, v.data.object, t.inputs);
            },
            else => true,
        };
        if (!fine) try self.wrong(v, full);
    }

    fn wrong(self: *Checker, v: query.Value, wanted: *const TypeRef) Allocator.Error!void {
        return self.report(v.at, v.len, "This has to be {f}.", .{wanted.*});
    }

    fn unknownValue(self: *Checker, v: query.Value) Allocator.Error!void {
        switch (v.data) {
            .list => |items| for (items) |item| try self.value(item, null, false),
            .object => |fields| for (fields) |f| try self.value(f.value, null, false),
            else => {},
        }
    }
};

/// Whether a variable can be used where `wanted` is needed.
pub fn fits(variable: *const TypeRef, wanted: *const TypeRef, has_default: bool) bool {
    if (wanted.* == .non_null) {
        if (variable.* == .non_null) return fits(variable.non_null, wanted.non_null, false);
        return has_default and fits(variable, wanted.non_null, false);
    }
    const inner = variable.nullable();
    if (wanted.* == .list) return inner.* == .list and fits(inner.list, wanted.list, false);
    return inner.* == .named and std.mem.eql(u8, inner.named, wanted.named);
}

const testing = std.testing;

fn expectProblems(text: []const u8, variables: []const u8, expected: []const [2][]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const schema: Schema = try .parse(arena.allocator(), schemas.test_body);
    const problems = try check(arena.allocator(), &schema, text, variables, "");
    errdefer for (problems) |p| std.debug.print("{s}: {s}\n", .{ text[p.at..][0..p.len], p.message });
    try testing.expectEqual(expected.len, problems.len);
    for (expected, problems) |e, p| {
        try testing.expectEqualStrings(e[0], text[p.at..][0..p.len]);
        try testing.expectEqualStrings(e[1], p.message);
    }
}

test "a correct query has no problems" {
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "{ user(id: 1) { id name __typename } __schema { types { name } } __type(name: \"User\") { name } }", "" },
        .{ "query($id: ID!, $n: Int) { user(id: $id) { ...F } users(first: $n, role: GUEST) { id } } fragment F on User { friends(first: 2) { id } }", "{\"id\": 1}" },
        .{ "query($s: Boolean = true) { search @include(if: $s) { ... on Node { id } ... on User @include(if: false) { name } } }", "" },
        .{ "mutation { createUser(input: {name: \"a\", role: ADMIN, tags: \"one\"}) { id } }", "" },
        .{ "mutation($i: NewUser!) { createUser(input: $i) { id } }", "{\"i\": {{user}} }" },
        .{ "{ user(id: {{id}}) { id } }", "" },
        .{ "query A { search { __typename } } query B($id: ID!) { user(id: $id) { id } }", "" },
    }) |case| try expectProblems(case[0], case[1], &.{});
}

test "mistakes are found where they are" {
    try expectProblems("{ user { id nme } users(frist: 1) { id } search name { a(b: $c) } }", "", &.{
        .{ "user", "user needs id: ID!." },
        .{ "nme", "User has no field nme." },
        .{ "frist", "users does not take frist." },
        .{ "search", "Say which fields of Result you want, in { }." },
        .{ "name", "Query has no field name." },
        .{ "$c", "The operation does not declare the variable c." },
    });
    try expectProblems("{ user(id: true) { id { x } } users(first: \"1\", role: BOSS) { ...G ... on Nope { a } } }", "", &.{
        .{ "true", "This has to be ID!." },
        .{ "{", "id is ID!, which has no fields." },
        .{ "\"1\"", "This has to be Int." },
        .{ "BOSS", "Role has no value BOSS." },
        .{ "G", "There is no fragment G." },
        .{ "Nope", "The schema has no type Nope." },
    });
    try expectProblems("query($a: Int, $b: ID!, $c: Nope, $d: User) { user(id: $a) { id } } fragment F on User { ...F }", "", &.{
        .{ "b", "Give b a value in the variables." },
        .{ "c", "The variable c is not used." },
        .{ "Nope", "The schema has no type Nope." },
        .{ "d", "The variable d is not used." },
        .{ "User", "User cannot be sent, only read." },
        .{ "$a", "This needs ID!, but a is Int." },
        .{ "F", "The fragment F is not used." },
    });
    try expectProblems("mutation { createUser(input: {role: null, role: ADMIN, x: 1}) { id } } { search { __typename } } subscription S { a }", "", &.{
        .{ "m", "Give every operation a name, because there are several." },
        .{ "{", "NewUser needs name: String!." },
        .{ "null", "This has to be Role!." },
        .{ "role", "role is given twice." },
        .{ "x", "NewUser does not take x." },
        .{ "{", "Give every operation a name, because there are several." },
        .{ "subscription", "The server has no subscriptions." },
    });
    try expectProblems("{ search @nope { id } }", "", &.{
        .{ "nope", "There is no directive nope." },
        .{ "id", "Result has no field id." },
    });
}

test "without a schema only the syntax is checked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try check(arena.allocator(), null, "{ whatever }", "", "")).len);
    try testing.expectEqual(1, (try check(arena.allocator(), null, "{ whatever", "", "")).len);
}
