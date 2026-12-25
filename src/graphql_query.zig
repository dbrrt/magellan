//! Reads GraphQL queries, for everything that helps with writing them. What
//! is sent is always the text as it was typed.

const std = @import("std");
const vars = @import("variables.zig");
const Allocator = std.mem.Allocator;

/// Something to tell the user about a part of the query.
pub const Problem = struct { at: usize, len: usize, message: []const u8 };

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    at: usize,
    /// The text ended before this string or comment did.
    open: bool = false,

    /// `template` is a `{{name}}` that Magellan fills in before sending.
    pub const Kind = enum { name, number, string, punctuation, spread, template, comment };

    pub fn end(self: Token) usize {
        return self.at + self.text.len;
    }

    pub fn is(self: Token, char: u8) bool {
        return self.kind == .punctuation and self.text[0] == char;
    }

    pub fn isName(self: Token, name: []const u8) bool {
        return self.kind == .name and std.mem.eql(u8, self.text, name);
    }
};

pub const Lexer = struct {
    text: []const u8,
    at: usize = 0,

    /// The next token. Comments are among them.
    pub fn next(self: *Lexer) ?Token {
        const text = self.text;
        while (self.at < text.len) switch (text[self.at]) {
            ' ', '\t', '\r', '\n', ',' => self.at += 1,
            else => break,
        };
        const start = self.at;
        if (start == text.len) return null;
        var kind: Token.Kind = .punctuation;
        var open = false;
        self.at = switch (text[start]) {
            '#' => blk: {
                kind = .comment;
                const line_end = std.mem.indexOfAnyPos(u8, text, start, "\r\n");
                open = line_end == null;
                break :blk line_end orelse text.len;
            },
            '"' => blk: {
                kind = .string;
                const string = endOfString(text, start);
                open = !string.closed;
                break :blk string.end;
            },
            '-', '0'...'9' => blk: {
                kind = .number;
                var i = start + 1;
                while (i < text.len) : (i += 1) switch (text[i]) {
                    '0'...'9', '.', 'e', 'E' => {},
                    '+', '-' => if (text[i - 1] != 'e' and text[i - 1] != 'E') break,
                    else => break,
                };
                break :blk i;
            },
            '.' => blk: {
                if (!std.mem.startsWith(u8, text[start..], "...")) break :blk start + 1;
                kind = .spread;
                break :blk start + 3;
            },
            '{' => blk: {
                if (std.mem.startsWith(u8, text[start..], "{{")) if (std.mem.indexOfPos(u8, text, start, "}}")) |close| {
                    if (vars.isName(std.mem.trim(u8, text[start + 2 .. close], " "))) {
                        kind = .template;
                        break :blk close + 2;
                    }
                };
                break :blk start + 1;
            },
            else => |c| blk: {
                if (!isNameStart(c)) break :blk start + (std.unicode.utf8ByteSequenceLength(c) catch 1);
                kind = .name;
                var i = start + 1;
                while (i < text.len and isNamePart(text[i])) i += 1;
                break :blk i;
            },
        };
        self.at = @min(self.at, text.len);
        return .{ .kind = kind, .text = text[start..self.at], .at = start, .open = open };
    }
};

pub fn endOfString(text: []const u8, start: usize) struct { end: usize, closed: bool } {
    const block = std.mem.startsWith(u8, text[start..], "\"\"\"");
    var i = start + @as(usize, if (block) 3 else 1);
    while (i < text.len) {
        if (block) {
            if (std.mem.startsWith(u8, text[i..], "\\\"\"\"")) {
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "\"\"\"")) return .{ .end = i + 3, .closed = true };
        } else switch (text[i]) {
            '\\' => i += 1,
            '"' => return .{ .end = i + 1, .closed = true },
            '\n' => return .{ .end = i, .closed = false },
            else => {},
        }
        i += 1;
    }
    return .{ .end = text.len, .closed = false };
}

pub fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

pub fn isNamePart(c: u8) bool {
    return isNameStart(c) or std.ascii.isDigit(c);
}

pub fn isName(text: []const u8) bool {
    if (text.len == 0 or !isNameStart(text[0])) return false;
    for (text) |c| if (!isNamePart(c)) return false;
    return true;
}

pub const Name = struct { text: []const u8 = "", at: usize = 0 };

/// A type as it is written for a field, an argument or a variable.
pub const TypeRef = union(enum) {
    named: []const u8,
    list: *const TypeRef,
    non_null: *const TypeRef,

    /// The type that is left without lists and exclamation marks.
    pub fn base(self: *const TypeRef) []const u8 {
        return switch (self.*) {
            .named => |name| name,
            .list, .non_null => |inner| inner.base(),
        };
    }

    pub fn nullable(self: *const TypeRef) *const TypeRef {
        return if (self.* == .non_null) self.non_null else self;
    }

    pub fn format(self: TypeRef, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .named => |name| try w.writeAll(name),
            .list => |inner| try w.print("[{f}]", .{inner.*}),
            .non_null => |inner| try w.print("{f}!", .{inner.*}),
        }
    }
};

pub const Value = struct {
    at: usize,
    len: usize,
    data: Data,

    pub const Data = union(enum) {
        variable: []const u8,
        int,
        float,
        string,
        boolean,
        null,
        @"enum": []const u8,
        list: []const Value,
        object: []const Argument,
        /// Not known before it is sent.
        template,
    };
};

pub const Argument = struct { name: Name, value: Value };
pub const Directive = struct { name: Name, arguments: []const Argument };

pub const Selection = struct {
    kind: enum { field, spread, inline_fragment },
    alias: ?Name = null,
    /// Of the field or fragment. For an inline fragment its type, which can be
    /// left out.
    name: Name = .{},
    arguments: []const Argument = &.{},
    directives: []const Directive = &.{},
    set: ?Set = null,
};

/// What is between `{` and `}`, and where those are.
pub const Set = struct { open: usize, close: usize, items: []const Selection };

pub const Variable = struct {
    name: Name,
    type: *const TypeRef,
    type_at: usize,
    default: ?Value = null,
};

pub const Definition = struct {
    kind: Kind,
    at: usize,
    name: ?Name = null,
    /// The type a fragment is for.
    on: Name = .{},
    variables: []const Variable = &.{},
    directives: []const Directive = &.{},
    set: Set,

    pub const Kind = enum { query, mutation, subscription, fragment };
};

pub const Document = struct {
    /// Those before the problem, if there is one.
    definitions: []const Definition,
    problem: ?Problem = null,

    pub fn fragment(self: Document, name: []const u8) ?*const Definition {
        for (self.definitions) |*d| if (d.kind == .fragment and std.mem.eql(u8, d.name.?.text, name)) return d;
        return null;
    }
};

/// Everything returned lives in `arena` or points into `text`.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Document {
    var parser: Parser = .{ .arena = arena, .lexer = .{ .text = text } };
    parser.advance();
    var definitions: std.ArrayList(Definition) = .empty;
    while (parser.token != null) {
        const definition = parser.definition() catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Syntax => return .{ .definitions = definitions.items, .problem = parser.problem },
        };
        try definitions.append(arena, definition);
    }
    return .{ .definitions = definitions.items };
}

/// Deeper nesting is refused, so the stack cannot run out.
const max_depth = 100;

const Parser = struct {
    arena: Allocator,
    lexer: Lexer,
    token: ?Token = null,
    /// Where the last token that was used ends.
    last_end: usize = 0,
    depth: usize = 0,
    problem: ?Problem = null,

    const Error = error{ Syntax, OutOfMemory };

    fn advance(self: *Parser) void {
        if (self.token) |t| self.last_end = t.end();
        while (true) {
            self.token = self.lexer.next();
            if (self.token == null or self.token.?.kind != .comment) return;
        }
    }

    fn at(self: *const Parser) usize {
        return if (self.token) |t| t.at else self.last_end;
    }

    fn expected(self: *Parser, what: []const u8) Error {
        const t = self.token orelse {
            // Points at the last thing there is, because the end has no width.
            self.problem = .{
                .at = self.last_end -| 1,
                .len = @min(self.last_end, 1),
                .message = try std.fmt.allocPrint(self.arena, "The query ends where {s} should follow.", .{what}),
            };
            return error.Syntax;
        };
        self.problem = .{ .at = t.at, .len = t.text.len, .message = if (t.kind == .string and t.open)
            "This string is never closed."
        else
            try std.fmt.allocPrint(self.arena, "Expected {s} here.", .{what}) };
        return error.Syntax;
    }

    fn peek(self: *const Parser, char: u8) bool {
        return if (self.token) |t| t.is(char) else false;
    }

    fn take(self: *Parser, char: u8) bool {
        if (!self.peek(char)) return false;
        self.advance();
        return true;
    }

    fn need(self: *Parser, char: u8) Error!void {
        if (!self.take(char)) return self.expected(&.{ '"', char, '"' });
    }

    fn name(self: *Parser, what: []const u8) Error!Name {
        const t = self.token orelse return self.expected(what);
        if (t.kind != .name) return self.expected(what);
        self.advance();
        return .{ .text = t.text, .at = t.at };
    }

    fn enter(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth <= max_depth) return;
        self.problem = .{ .at = self.at(), .len = 1, .message = "This is nested too deeply to check." };
        return error.Syntax;
    }

    fn definition(self: *Parser) Error!Definition {
        const start = self.at();
        if (self.peek('{')) return .{ .kind = .query, .at = start, .set = try self.selections() };
        const word = self.token.?;
        const kind = if (word.kind == .name) std.meta.stringToEnum(Definition.Kind, word.text) else null;
        if (kind == null) return self.expected("query, mutation, subscription or fragment");
        self.advance();
        if (kind == .fragment) {
            const fragment_name = try self.name("the name of the fragment");
            if (self.token == null or !self.token.?.isName("on")) return self.expected("\"on\" and a type");
            self.advance();
            const on = try self.name("a type");
            return .{
                .kind = .fragment,
                .at = start,
                .name = fragment_name,
                .on = on,
                .directives = try self.directives(),
                .set = try self.selections(),
            };
        }
        const own_name = if (self.token != null and self.token.?.kind == .name) try self.name("") else null;
        return .{
            .kind = kind.?,
            .at = start,
            .name = own_name,
            .variables = try self.variables(),
            .directives = try self.directives(),
            .set = try self.selections(),
        };
    }

    fn variables(self: *Parser) Error![]const Variable {
        var found: std.ArrayList(Variable) = .empty;
        if (!self.take('(')) return &.{};
        while (!self.take(')')) {
            try self.need('$');
            const variable_name = try self.name("the name of a variable");
            try self.need(':');
            const type_at = self.at();
            const variable_type = try self.typeRef();
            try found.append(self.arena, .{
                .name = variable_name,
                .type = variable_type,
                .type_at = type_at,
                .default = if (self.take('=')) try self.value() else null,
            });
            _ = try self.directives();
        }
        return found.items;
    }

    fn typeRef(self: *Parser) Error!*const TypeRef {
        try self.enter();
        defer self.depth -= 1;
        const inner = try self.arena.create(TypeRef);
        if (self.take('[')) {
            inner.* = .{ .list = try self.typeRef() };
            try self.need(']');
        } else inner.* = .{ .named = (try self.name("a type")).text };
        if (!self.take('!')) return inner;
        const outer = try self.arena.create(TypeRef);
        outer.* = .{ .non_null = inner };
        return outer;
    }

    fn directives(self: *Parser) Error![]const Directive {
        var found: std.ArrayList(Directive) = .empty;
        while (self.take('@')) try found.append(self.arena, .{
            .name = try self.name("the name of a directive"),
            .arguments = try self.arguments('(', ')'),
        });
        return found.items;
    }

    /// Also reads the fields of an input object, which look the same.
    fn arguments(self: *Parser, open: u8, close: u8) Error![]const Argument {
        var found: std.ArrayList(Argument) = .empty;
        if (!self.take(open)) return &.{};
        while (!self.take(close)) {
            const argument_name = try self.name(if (close == ')') "an argument or \")\"" else "a field or \"}\"");
            try self.need(':');
            try found.append(self.arena, .{ .name = argument_name, .value = try self.value() });
        }
        return found.items;
    }

    fn value(self: *Parser) Error!Value {
        try self.enter();
        defer self.depth -= 1;
        const t = self.token orelse return self.expected("a value");
        const data: Value.Data = switch (t.kind) {
            .template => .template,
            .string => if (t.open) return self.expected("a value") else .string,
            .number => if (std.mem.indexOfAny(u8, t.text, ".eE") != null) .float else .int,
            .name => if (t.isName("true") or t.isName("false"))
                .boolean
            else if (t.isName("null"))
                .null
            else
                .{ .@"enum" = t.text },
            .punctuation => switch (t.text[0]) {
                '$' => blk: {
                    self.advance();
                    break :blk .{ .variable = (try self.name("the name of a variable")).text };
                },
                '[' => blk: {
                    self.advance();
                    var items: std.ArrayList(Value) = .empty;
                    while (!self.take(']')) try items.append(self.arena, try self.value());
                    break :blk .{ .list = items.items };
                },
                '{' => .{ .object = try self.arguments('{', '}') },
                else => return self.expected("a value"),
            },
            .spread, .comment => return self.expected("a value"),
        };
        switch (data) {
            .variable, .list, .object => {},
            else => self.advance(),
        }
        return .{ .at = t.at, .len = self.last_end - t.at, .data = data };
    }

    fn selections(self: *Parser) Error!Set {
        try self.enter();
        defer self.depth -= 1;
        const open = self.at();
        try self.need('{');
        var items: std.ArrayList(Selection) = .empty;
        while (!self.peek('}')) try items.append(self.arena, try self.selection());
        const close = self.at();
        if (items.items.len == 0) return self.expected("a field");
        self.advance();
        return .{ .open = open, .close = close, .items = items.items };
    }

    fn selection(self: *Parser) Error!Selection {
        const t = self.token orelse return self.expected("a field or \"}\"");
        if (t.kind == .spread) {
            self.advance();
            const next = self.token orelse return self.expected("a fragment");
            if (next.kind == .name and !next.isName("on"))
                return .{ .kind = .spread, .name = try self.name(""), .directives = try self.directives() };
            var on: Name = .{ .at = t.at };
            if (next.kind == .name) {
                self.advance();
                on = try self.name("a type");
            }
            return .{ .kind = .inline_fragment, .name = on, .directives = try self.directives(), .set = try self.selections() };
        }
        var field = try self.name("a field or \"}\"");
        var alias: ?Name = null;
        if (self.take(':')) {
            alias = field;
            field = try self.name("a field");
        }
        return .{
            .kind = .field,
            .alias = alias,
            .name = field,
            .arguments = try self.arguments('(', ')'),
            .directives = try self.directives(),
            .set = if (self.peek('{')) try self.selections() else null,
        };
    }
};

const testing = std.testing;

test "a query is read with the places of its parts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text =
        \\# { no }
        \\query Q($a: [Int!]! = [1, -2.5e3], $b: B) @d(x: "}") {
        \\  one: user(id: $a, in: {e: RED, n: null, t: {{base}}}) @skip(if: true) { ...F ... on T { x } ... @a { y } }
        \\}
        \\fragment F on T { z(s: """a "b" \""" {""") }
    ;
    const doc = try parse(arena.allocator(), text);
    try testing.expectEqual(null, doc.problem);
    try testing.expectEqual(2, doc.definitions.len);
    const q = doc.definitions[0];
    try testing.expectEqualStrings("Q", q.name.?.text);
    try testing.expectFmt("[Int!]!", "{f}", .{q.variables[0].type.*});
    try testing.expectEqual(2, q.variables[0].default.?.data.list.len);
    const user = q.set.items[0];
    try testing.expectEqualStrings("one", user.alias.?.text);
    try testing.expectEqualStrings("user", text[user.name.at..][0..user.name.text.len]);
    try testing.expectEqualStrings("$a", text[user.arguments[0].value.at..][0..user.arguments[0].value.len]);
    try testing.expectEqual(.template, std.meta.activeTag(user.arguments[1].value.data.object[2].value.data));
    try testing.expectEqualStrings("{ ...F ... on T { x } ... @a { y } }", text[user.set.?.open .. user.set.?.close + 1]);
    try testing.expectEqual(3, user.set.?.items.len);
    try testing.expectEqualStrings("T", doc.fragment("F").?.on.text);
}

test "the first mistake is explained" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][3][]const u8{
        .{ "{ a", "a", "The query ends where a field or \"}\" should follow." },
        .{ "{ a(b) }", ")", "Expected \":\" here." },
        .{ "{ a } b", "b", "Expected query, mutation, subscription or fragment here." },
        .{ "{ }", "}", "Expected a field here." },
        .{ "{ a(b: \"x) }", "\"x) }", "This string is never closed." },
        .{ "{ a(b: é) }", "é", "Expected a value here." },
        .{ "{{x}}", "{{x}}", "Expected query, mutation, subscription or fragment here." },
        .{ "query ($a) { b }", ")", "Expected \":\" here." },
        .{ "fragment F { a }", "{", "Expected \"on\" and a type here." },
    }) |case| {
        const problem = (try parse(arena.allocator(), case[0])).problem.?;
        try testing.expectEqualStrings(case[1], case[0][problem.at..][0..problem.len]);
        try testing.expectEqualStrings(case[2], problem.message);
    }
    try testing.expectEqual(0, (try parse(arena.allocator(), " # only this")).definitions.len);
    for ([_][]const u8{ "{a" ** 300, "{a(b:" ++ "[" ** 300, "query($a:" ++ "[" ** 300 }) |deep|
        try testing.expectEqualStrings("This is nested too deeply to check.", (try parse(arena.allocator(), deep)).problem.?.message);
}

test "nothing that can be typed breaks the parser" {
    const text = "query Q($a: [I!] = {b: 1}) { x: a(b: \"\\\"\", c: {{d}}) @e { ...F ... on T { é } } } #\xff";
    for (0..text.len) |i| for (0..text.len - i) |j| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const part = text[i .. i + j];
        if ((try parse(arena.allocator(), part)).problem) |p| try testing.expect(p.at + p.len <= part.len);
    };
}
