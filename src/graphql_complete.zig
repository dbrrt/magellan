//! Suggests what can be written at a place in a query. The text before it is
//! usually unfinished, so this follows its tokens instead of parsing it.

const std = @import("std");
const query = @import("graphql_query.zig");
const schemas = @import("graphql_schema.zig");
const Schema = schemas.Schema;
const Allocator = std.mem.Allocator;
const TypeRef = query.TypeRef;

pub const Item = struct {
    /// What is matched and shown.
    label: []const u8,
    /// What is written, if that is more than the label.
    insert: ?[]const u8 = null,
    /// How far before the end of what is written the cursor goes.
    back: usize = 0,
    /// Usually its type.
    detail: []const u8 = "",
    description: []const u8 = "",
    deprecated: bool = false,

    pub fn text(self: Item) []const u8 {
        return self.insert orelse self.label;
    }
};

pub const Completion = struct {
    /// Where the unfinished word starts. An item replaces it.
    from: usize,
    items: []const Item,
};

const Level = struct {
    kind: enum { document, declarations, selection, arguments, object, list },
    mode: Mode = .normal,
    /// The type a selection is on.
    type: ?*const schemas.Type = null,
    /// The type of the selection that a `{` would open.
    next: ?*const schemas.Type = null,
    /// Whose arguments a `(` would open.
    callee: []const schemas.Input = &.{},
    /// What can be given here, and what was already.
    inputs: []const schemas.Input = &.{},
    given: std.ArrayList([]const u8) = .empty,
    /// The type of the value after a colon, or of what is in a list.
    expected: ?*const TypeRef = null,

    const Mode = enum {
        normal,
        /// After a word that takes a name of the user's own.
        own_name,
        /// After `fragment` and its name.
        fragment_name,
        fragment_on,
        /// After a type condition's `on`.
        on,
        spread,
        directive,
        /// After the `$` of a variable that is used.
        variable,
        /// After the colon of a declaration.
        type,
        /// After the colon of an argument.
        value,
    };

    fn closer(self: Level) u8 {
        return switch (self.kind) {
            .document => 0,
            .selection, .object => '}',
            .arguments, .declarations => ')',
            .list => ']',
        };
    }
};

/// Null where nothing can be suggested. The result lives in `arena` or points
/// into the schema or the text.
pub fn complete(arena: Allocator, schema: *const Schema, text: []const u8, cursor: usize) Allocator.Error!?Completion {
    var from = cursor;
    while (from > 0 and query.isNamePart(text[from - 1])) from -= 1;
    const word = text[from..cursor];
    if (word.len > 0 and !query.isNameStart(word[0])) return null;

    var walk: Walk = .{ .arena = arena, .schema = schema };
    try walk.levels.append(arena, .{ .kind = .document });
    var lexer: query.Lexer = .{ .text = text[0..from] };
    while (lexer.next()) |token| {
        if (token.open) return null;
        if (token.kind != .comment) try walk.step(token);
    }

    var list: List = .{ .arena = arena, .schema = schema, .text = text };
    // Fields need no `query {` around them if they are all there is.
    const alone = std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), word);
    if (alone and word.len == 0) try list.rootFields();
    try list.fill(walk.top().*);
    if (alone and word.len > 0) try list.rootFields();
    return .{ .from = from, .items = try match(arena, list.items.items, word) };
}

const Walk = struct {
    arena: Allocator,
    schema: *const Schema,
    levels: std.ArrayList(Level) = .empty,

    fn top(self: *Walk) *Level {
        return &self.levels.items[self.levels.items.len - 1];
    }

    fn typeOf(self: *Walk, ref: ?*const TypeRef) ?*const schemas.Type {
        return self.schema.find((ref orelse return null).base());
    }

    fn step(self: *Walk, token: query.Token) Allocator.Error!void {
        const level = self.top();
        if (token.kind == .punctuation) switch (token.text[0]) {
            '@' => {
                level.mode = .directive;
                return;
            },
            '}', ')', ']' => |c| {
                // Skips over what was left open, so one mistake is not the end.
                var i = self.levels.items.len;
                while (i > 1) {
                    i -= 1;
                    if (self.levels.items[i].closer() == c) {
                        self.levels.shrinkRetainingCapacity(i);
                        break;
                    }
                }
                return;
            },
            else => {},
        };
        if (level.mode == .directive and token.kind == .name) {
            level.mode = .normal;
            level.callee = if (self.schema.directive(token.text)) |d| d.arguments else &.{};
            return;
        }
        switch (level.kind) {
            .document => try self.stepDocument(level, token),
            .selection => try self.stepSelection(level, token),
            .declarations => try self.stepDeclaration(level, token),
            .arguments, .object, .list => try self.stepValue(level, token),
        }
    }

    fn stepDocument(self: *Walk, level: *Level, token: query.Token) !void {
        if (token.is('(')) {
            const callee = level.callee;
            level.callee = &.{};
            return self.levels.append(self.arena, if (callee.len > 0)
                .{ .kind = .arguments, .inputs = callee }
            else
                .{ .kind = .declarations });
        }
        if (token.is('{')) {
            const on = level.next orelse if (level.mode == .normal) self.schema.query else null;
            level.* = .{ .kind = .document };
            return self.levels.append(self.arena, .{ .kind = .selection, .type = on });
        }
        if (token.kind != .name) return;
        switch (level.mode) {
            .fragment_name => level.mode = .fragment_on,
            .fragment_on => level.mode = .on,
            .on => {
                level.next = self.schema.find(token.text);
                level.mode = .own_name;
            },
            .own_name => {},
            else => {
                const kind = std.meta.stringToEnum(query.Definition.Kind, token.text) orelse return;
                level.next = self.schema.root(kind);
                level.mode = if (kind == .fragment) .fragment_name else .own_name;
            },
        }
    }

    fn stepSelection(self: *Walk, level: *Level, token: query.Token) !void {
        switch (token.kind) {
            .spread => {
                level.mode = .spread;
                level.next = level.type;
                level.callee = &.{};
            },
            .name => if (level.mode == .spread and token.isName("on")) {
                level.mode = .on;
            } else if (level.mode == .on) {
                level.next = self.schema.find(token.text);
                level.mode = .normal;
            } else if (level.mode == .spread) {
                level.next = null;
                level.mode = .normal;
            } else {
                const field = if (level.type) |t| self.schema.field(t, token.text) else null;
                level.next = if (field) |f| self.schema.find(f.type.base()) else null;
                level.callee = if (field) |f| f.arguments else &.{};
            },
            .punctuation => switch (token.text[0]) {
                '(' => try self.levels.append(self.arena, .{ .kind = .arguments, .inputs = level.callee }),
                '{' => {
                    level.mode = .normal;
                    try self.levels.append(self.arena, .{ .kind = .selection, .type = level.next });
                },
                else => {},
            },
            else => {},
        }
    }

    fn stepDeclaration(self: *Walk, level: *Level, token: query.Token) !void {
        switch (token.kind) {
            .name => if (level.mode == .type) {
                const ref = try self.arena.create(TypeRef);
                ref.* = .{ .named = token.text };
                level.expected = ref;
                level.mode = .own_name;
            } else {
                level.mode = .own_name;
            },
            .punctuation => switch (token.text[0]) {
                ':' => level.mode = .type,
                '=' => level.mode = .value,
                '$' => level.mode = .own_name,
                '[' => if (level.mode == .value) try self.open(level, .list),
                '{' => try self.open(level, .object),
                else => {},
            },
            else => level.mode = .own_name,
        }
    }

    fn stepValue(self: *Walk, level: *Level, token: query.Token) !void {
        if (token.is('$')) {
            level.mode = .variable;
        } else if (token.is(':')) {
            level.mode = .value;
        } else if (token.is('[')) {
            try self.open(level, .list);
        } else if (token.is('{')) {
            try self.open(level, .object);
        } else if (level.kind == .list or level.mode != .normal) {
            level.mode = .normal;
        } else if (token.kind == .name) {
            const input = schemas.findInput(level.inputs, token.text);
            level.expected = if (input) |i| i.type else null;
            try level.given.append(self.arena, token.text);
        }
    }

    /// Goes into a list or an object that is the value here.
    fn open(self: *Walk, level: *Level, kind: enum { list, object }) !void {
        level.mode = if (level.kind == .declarations) .own_name else .normal;
        const expected = level.expected;
        try self.levels.append(self.arena, switch (kind) {
            .list => .{ .kind = .list, .expected = if (expected) |ref|
                if (ref.nullable().* == .list) ref.nullable().list else ref
            else
                null },
            .object => .{ .kind = .object, .inputs = if (self.typeOf(expected)) |t| t.inputs else &.{} },
        });
    }
};

const List = struct {
    arena: Allocator,
    schema: *const Schema,
    text: []const u8,
    items: std.ArrayList(Item) = .empty,

    fn add(self: *List, item: Item) Allocator.Error!void {
        for (self.items.items) |other| if (std.mem.eql(u8, other.label, item.label)) return;
        try self.items.append(self.arena, item);
    }

    fn show(self: *List, value: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena, "{f}", .{value});
    }

    fn fill(self: *List, level: Level) Allocator.Error!void {
        switch (level.mode) {
            .own_name, .fragment_name => {},
            .fragment_on => try self.add(.{ .label = "on" }),
            .on => try self.conditions(level.type),
            .spread => {
                try self.add(.{ .label = "on", .detail = "a type" });
                try self.fragments();
            },
            .directive => for (self.schema.directives) |d| try self.add(.{ .label = d.name, .description = d.description }),
            .variable => try self.variables(level.expected, false),
            .type => for (self.schema.types) |*t| {
                if (!t.isComposite()) try self.addType(t);
            },
            .value => try self.values(level.expected, level.kind != .declarations),
            .normal => switch (level.kind) {
                .document => for ([_][]const u8{ "query", "mutation", "subscription", "fragment" }) |word| {
                    const kind = std.meta.stringToEnum(query.Definition.Kind, word).?;
                    if (kind == .fragment or self.schema.root(kind) != null) try self.add(.{ .label = word });
                },
                .declarations => {},
                .selection => try self.fields(level.type orelse return),
                .list => try self.values(level.expected, true),
                .arguments, .object => for (level.inputs) |input| {
                    for (level.given.items) |given| {
                        if (std.mem.eql(u8, given, input.name)) break;
                    } else try self.add(.{
                        .label = input.name,
                        .insert = try std.fmt.allocPrint(self.arena, "{s}: ", .{input.name}),
                        .detail = try self.show(input.type.*),
                        .description = input.description,
                    });
                },
            },
        }
    }

    fn fields(self: *List, on: *const schemas.Type) Allocator.Error!void {
        for (on.fields) |f| try self.add(.{
            .label = f.name,
            .detail = try self.show(f.type.*),
            .description = f.description,
            .deprecated = f.deprecated != null,
        });
        for ([_][]const u8{ "__typename", "__schema", "__type" }) |name| if (self.schema.field(on, name)) |f|
            try self.add(.{ .label = name, .detail = try self.show(f.type.*), .description = f.description });
    }

    /// The fields of a query that is not started yet, with the braces.
    fn rootFields(self: *List) Allocator.Error!void {
        const on = self.schema.query orelse return;
        for (on.fields) |f| try self.add(.{
            .label = f.name,
            .insert = try std.fmt.allocPrint(self.arena, "{{\n  {s}\n}}", .{f.name}),
            .back = "\n}".len,
            .detail = try self.show(f.type.*),
            .description = f.description,
            .deprecated = f.deprecated != null,
        });
    }

    fn addType(self: *List, t: *const schemas.Type) Allocator.Error!void {
        if (std.mem.startsWith(u8, t.name, "__")) return;
        try self.add(.{ .label = t.name, .detail = switch (t.kind) {
            .SCALAR => "scalar",
            .OBJECT => "type",
            .INTERFACE => "interface",
            .UNION => "union",
            .ENUM => "enum",
            .INPUT_OBJECT => "input",
        }, .description = t.description });
    }

    /// Types that what is selected here could have. Without a type, all.
    fn conditions(self: *List, on: ?*const schemas.Type) Allocator.Error!void {
        const parent = on orelse {
            for (self.schema.types) |*t| if (t.isComposite()) try self.addType(t);
            return;
        };
        for (parent.possible) |name| if (self.schema.find(name)) |t| try self.addType(t);
        try self.addType(parent);
        for (parent.interfaces) |name| if (self.schema.find(name)) |t| try self.addType(t);
    }

    fn values(self: *List, expected: ?*const TypeRef, with_variables: bool) Allocator.Error!void {
        const ref = expected orelse return;
        if (self.schema.find(ref.base())) |t| {
            for (t.values) |v| try self.add(.{ .label = v.name, .detail = t.name, .description = v.description, .deprecated = v.deprecated != null });
            if (std.mem.eql(u8, t.name, "Boolean")) for ([_][]const u8{ "true", "false" }) |word| try self.add(.{ .label = word, .detail = t.name });
        }
        if (with_variables) try self.variables(expected, true);
        if (ref.* != .non_null) try self.add(.{ .label = "null" });
    }

    /// The variables that are declared anywhere, those of a type that is
    /// needed first.
    fn variables(self: *List, expected: ?*const TypeRef, with_sign: bool) Allocator.Error!void {
        for ([_]bool{ true, false }) |wanted| {
            var lexer: query.Lexer = .{ .text = self.text };
            var last: [2]?query.Token = .{ null, null };
            while (lexer.next()) |token| {
                defer last = .{ last[1], token };
                // Only a declaration has a colon after the name.
                if (!token.is(':') or last[0] == null or !last[0].?.is('$') or last[1].?.kind != .name) continue;
                var rest = lexer;
                var end = token.end();
                var base: []const u8 = "";
                while (rest.next()) |t| {
                    if (t.kind == .name and base.len == 0) base = t.text else if (!t.is('[') and !t.is(']') and !t.is('!')) break;
                    end = t.end();
                }
                const fits = if (expected) |ref| std.mem.eql(u8, ref.base(), base) else true;
                if (fits != wanted) continue;
                const name = last[1].?.text;
                try self.add(.{
                    .label = if (with_sign) try std.fmt.allocPrint(self.arena, "${s}", .{name}) else name,
                    .detail = std.mem.trim(u8, self.text[token.end()..end], " \t\r\n"),
                });
            }
        }
    }

    fn fragments(self: *List) Allocator.Error!void {
        var lexer: query.Lexer = .{ .text = self.text };
        while (lexer.next()) |token| if (token.isName("fragment")) {
            const name = lexer.next() orelse return;
            const on = lexer.next() orelse return;
            if (name.kind != .name or !on.isName("on")) continue;
            const t = lexer.next() orelse return;
            try self.add(.{ .label = name.text, .detail = t.text });
        };
    }
};

/// Keeps what fits the typed word: the word itself, then what starts with it,
/// then what has it anywhere.
fn match(arena: Allocator, items: []const Item, word: []const u8) Allocator.Error![]const Item {
    if (word.len == 0) return items;
    var found: std.ArrayList(Item) = .empty;
    for (0..3) |rank| for (items) |item| {
        const name = std.mem.trimStart(u8, item.label, "$");
        const own: usize = if (std.mem.eql(u8, name, word))
            0
        else if (std.ascii.startsWithIgnoreCase(name, word))
            1
        else if (std.ascii.indexOfIgnoreCase(name, word) != null)
            2
        else
            continue;
        if (own == rank) try found.append(arena, item);
    };
    return found.items;
}

const testing = std.testing;

/// The cursor is where the `|` is. Expects the first labels.
fn expectItems(marked: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema: Schema = try .parse(a, schemas.test_body);
    const cursor = std.mem.indexOfScalar(u8, marked, '|').?;
    const text = try std.mem.concat(a, u8, &.{ marked[0..cursor], marked[cursor + 1 ..] });
    var out: std.ArrayList(u8) = .empty;
    if (try complete(a, &schema, text, cursor)) |completion| for (completion.items) |item| try out.print(a, "{s} ", .{item.label});
    errdefer std.debug.print("in {s}\n", .{marked});
    try testing.expectEqualStrings(expected, std.mem.trim(u8, out.items, " "));
}

test "suggestions depend on the place" {
    for ([_][2][]const u8{
        .{ "|", "user users search query mutation fragment" },
        .{ " \n|\n", "user users search query mutation fragment" },
        .{ "us|", "user users" },
        .{ "que|", "query" },
        .{ "query Q { search { id } } |", "query mutation fragment" },
        .{ "| query Q { search { id } }", "query mutation fragment" },
        .{ "query Q { search { id } } mu|", "mutation" },
        .{ "query |", "" },
        .{ "{ |", "user users search __typename __schema __type" },
        .{ "{ user|", "user users" },
        .{ "{ SER|", "user users" },
        .{ "mutation M { | }", "createUser __typename" },
        .{ "{ user(id: 1) { n| } }", "name nick friends __typename" },
        .{ "{ u: user(id: 1) @include(if: true) { friends { ro| } } }", "role" },
        .{ "{ user(id: 1) { id } us|", "user users" },
        .{ "{ nope { |", "" },
        // Arguments and values.
        .{ "{ user(|) }", "id" },
        .{ "{ users(first: 1, |) }", "role" },
        .{ "{ users(role: |) }", "ADMIN GUEST null" },
        .{ "query($n: Int, $r: Role) { users(role: |) }", "ADMIN GUEST $r $n null" },
        .{ "query($n: [Int!]!, $r: Role) { users(role: $|) }", "r n" },
        .{ "mutation { createUser(input: {|}) }", "name role tags" },
        .{ "mutation { createUser(input: {name: \"}\", role: |}) }", "ADMIN GUEST" },
        .{ "mutation { createUser(input: {tags: [\"a\"], |}) }", "name role" },
        .{ "{ search @|", "include" },
        .{ "{ search @include(|", "if" },
        .{ "{ search @include(if: |", "true false" },
        // Types and fragments.
        .{ "query($a: Ne|", "NewUser" },
        .{ "query($a: Role = |", "ADMIN GUEST null" },
        .{ "query($|", "" },
        .{ "{ search { ... on | } }", "User Post Result" },
        .{ "{ search { ...| } } fragment F on User { id }", "on F" },
        .{ "{ search { ... on User { na| } } }", "name __typename" },
        .{ "fragment F |", "on" },
        .{ "fragment F on Nod|", "Node" },
        .{ "fragment F on User { na|", "name __typename" },
        // Not inside strings, comments and numbers.
        .{ "{ user(id: \"|", "" },
        .{ "{ # us|", "" },
        .{ "{ # us\n us|", "user users" },
        .{ "{ user(id: 1|", "" },
        // What was left open does not matter further on.
        .{ "{ user(id: 1 } query { us|", "user users" },
    }) |case| try expectItems(case[0], case[1]);
}

test "suggestions can be asked for anywhere in any text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const schema: Schema = try .parse(arena.allocator(), schemas.test_body);
    const text = "query Q($a: [ID!] = [1]) { u: user(id: {b: $a, c: \"x\"}) @include(if: {{t}}) { ...F ... on User { id } } } )]}} fragment F on User { é }";
    for (0..text.len) |start| for (start..text.len) |cursor| {
        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        _ = try complete(scratch.allocator(), &schema, text[start..], cursor - start);
    };
}
