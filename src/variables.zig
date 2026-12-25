//! Values for the `{{name}}` parts of a request.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Variable = struct { name: []const u8, value: []const u8 };

/// Values can refer to other variables, also in circles.
const max_nesting = 8;

/// The value of a variable. An empty one is still waiting to be filled in, so
/// it counts as missing.
fn find(variables: []const Variable, name: []const u8) ?[]const u8 {
    for (variables) |v| if (std.mem.eql(u8, v.name, name)) return if (v.value.len > 0) v.value else null;
    return null;
}

/// Walks over the `{{name}}` parts of a text.
pub const Parts = struct {
    rest: []const u8,

    /// `before` is the text since the last part, `whole` includes the braces.
    pub const Part = struct { before: []const u8, whole: []const u8, name: []const u8 };

    pub fn next(self: *Parts) ?Part {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, self.rest, from, "{{")) |start| {
            const end = std.mem.indexOfPos(u8, self.rest, start + 2, "}}") orelse return null;
            const name = std.mem.trim(u8, self.rest[start + 2 .. end], " ");
            if (!isName(name)) {
                // JSON and GraphQL can open two objects at once.
                from = start + 1;
                continue;
            }
            const part: Part = .{ .before = self.rest[0..start], .whole = self.rest[start .. end + 2], .name = name };
            self.rest = self.rest[end + 2 ..];
            return part;
        }
        return null;
    }
};

pub fn isName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (c < 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "{}\",=", c) != null) return false;
    return true;
}

/// Replaces every variable that has a value. The result lives in `arena`.
pub fn fill(arena: Allocator, variables: []const Variable, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try fillNested(arena, &out, variables, text, 0);
    return out.items;
}

fn fillNested(arena: Allocator, out: *std.ArrayList(u8), variables: []const Variable, text: []const u8, nesting: usize) Allocator.Error!void {
    var parts: Parts = .{ .rest = text };
    while (parts.next()) |part| {
        try out.appendSlice(arena, part.before);
        const value = if (nesting < max_nesting) find(variables, part.name) else null;
        if (value) |v| try fillNested(arena, out, variables, v, nesting + 1) else try out.appendSlice(arena, part.whole);
    }
    try out.appendSlice(arena, parts.rest);
}

/// The first variable in a text that has no value.
pub fn missing(variables: []const Variable, text: []const u8) ?[]const u8 {
    return missingNested(variables, text, 0);
}

fn missingNested(variables: []const Variable, text: []const u8, nesting: usize) ?[]const u8 {
    var parts: Parts = .{ .rest = text };
    while (parts.next()) |part| {
        const value = (if (nesting < max_nesting) find(variables, part.name) else null) orelse return part.name;
        if (missingNested(variables, value, nesting + 1)) |name| return name;
    }
    return null;
}

/// Reads one `name = value` per line. The result points into `text`.
pub fn parse(arena: Allocator, text: []const u8) error{ InvalidVariable, DuplicateVariable, OutOfMemory }![]const Variable {
    var found: std.ArrayList(Variable) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const at = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidVariable;
        const variable: Variable = .{
            .name = std.mem.trim(u8, line[0..at], " \t"),
            .value = std.mem.trim(u8, line[at + 1 ..], " \t"),
        };
        try check(variable);
        for (found.items) |other| if (std.mem.eql(u8, other.name, variable.name)) return error.DuplicateVariable;
        try found.append(arena, variable);
    }
    return found.items;
}

/// A value stays on one line, or it could add a header to a request.
pub fn check(variable: Variable) error{InvalidVariable}!void {
    if (!isName(variable.name)) return error.InvalidVariable;
    for (variable.value) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return error.InvalidVariable;
}

/// The opposite of `parse`.
pub fn format(arena: Allocator, variables: []const Variable) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (variables) |v| try out.print(arena, "{s} = {s}\n", .{ v.name, v.value });
    return out.items;
}

const testing = std.testing;

test "variables are filled in, also inside each other" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const variables = [_]Variable{
        .{ .name = "host", .value = "a.test" },
        .{ .name = "base", .value = "https://{{host}}/v1" },
        .{ .name = "loop", .value = "x{{loop}}" },
        .{ .name = "vault:key", .value = "k" },
        .{ .name = "empty", .value = "" },
    };
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "", "", null },
        .{ "{{base}}/users/{{ host }}", "https://a.test/v1/users/a.test", null },
        .{ "{{vault:key}}{{nope}}", "k{{nope}}", "nope" },
        .{ "{{empty}}", "{{empty}}", "empty" },
        .{ "{{unclosed", "{{unclosed", null },
        .{ "{\"a\":{\"b\":1}}", "{\"a\":{\"b\":1}}", null },
        .{ "{{\"a\": \"{{host}}\"}}", "{{\"a\": \"a.test\"}}", null },
        .{ "{{{host}}}", "{a.test}", null },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], try fill(arena.allocator(), &variables, case[0]));
        try testing.expectEqualDeep(case[2], missing(&variables, case[0]));
    }
    try testing.expectEqualStrings("loop", missing(&variables, "{{loop}}").?);
    try testing.expect(std.mem.startsWith(u8, try fill(arena.allocator(), &variables, "{{loop}}"), "xxx"));
}

test "variables are typed one per line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const typed = "a = 1\n\n  vault:b=x=y \r\nc =";
    const parsed = try parse(a, typed);
    try testing.expectEqualDeep(@as([]const Variable, &.{
        .{ .name = "a", .value = "1" }, .{ .name = "vault:b", .value = "x=y" }, .{ .name = "c", .value = "" },
    }), parsed);
    try testing.expectEqualDeep(parsed, try parse(a, try format(a, parsed)));
    for ([_][]const u8{ "a", "= 1", "a{ = 1", "a = \x01" }) |text| try testing.expectError(error.InvalidVariable, parse(a, text));
    try testing.expectError(error.DuplicateVariable, parse(a, "a = 1\na = 2"));
}
