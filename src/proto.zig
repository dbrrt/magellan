//! Reads `.proto` files, for gRPC servers that do not describe themselves.
//! Checks no more than it needs to: protoc is there to find mistakes.

const std = @import("std");
const protobuf = @import("protobuf.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Schema = protobuf.Schema;
const Field = protobuf.Field;
const Method = protobuf.Method;
const eql = std.mem.eql;

const max_file = 16 * 1024 * 1024;
/// Nested messages, so a broken file cannot exhaust the stack.
const max_depth = 100;

pub const Error = error{ CallFailed, OutOfMemory };

/// Adds a file and all it imports to the schema. After `error.CallFailed`,
/// `detail` says what is wrong. Everything lives in `arena`.
pub fn load(arena: Allocator, io: Io, path: []const u8, schema: *Schema, detail: *[]const u8) (Error || Io.Cancelable)!void {
    var loader: Loader = .{ .arena = arena, .io = io, .schema = schema, .detail = detail };
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file)) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        error.FileNotFound => return loader.fail("{s} does not exist.", .{path}),
        else => return loader.fail("Cannot read {s}: {t}.", .{ path, err }),
    };
    try loader.addFile(path, text);
    while (loader.imports.pop()) |name| {
        if ((try loader.seen.getOrPut(arena, name)).found_existing) continue;
        if (try loader.find(path, name)) |found| try loader.addFile(name, found) else try loader.not_found.append(arena, name);
    }
    try loader.resolve();
}

const Loader = struct {
    arena: Allocator,
    io: Io,
    schema: *Schema,
    detail: *[]const u8,
    imports: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    not_found: std.ArrayList([]const u8) = .empty,
    refs: std.ArrayList(Ref) = .empty,

    /// The name of a type, which can be declared further on or in another file.
    const Ref = struct {
        scope: []const u8,
        name: []const u8,
        target: union(enum) { field: *Field, method: *[]const u8 },
    };

    fn fail(self: *Loader, comptime fmt: []const u8, args: anytype) Error {
        self.detail.* = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.CallFailed;
    }

    fn addFile(self: *Loader, name: []const u8, text: []const u8) Error!void {
        var parser: Parser = .{ .loader = self, .file = name, .text = text };
        try parser.advance();
        try parser.run();
    }

    /// Imports are written from the root of the project, which is some folder
    /// above the file. The closest one that fits is taken.
    fn find(self: *Loader, main: []const u8, name: []const u8) !?[]const u8 {
        for (google_files) |file| if (eql(u8, file[0], name)) return file[1];
        var dir: ?[]const u8 = std.fs.path.dirname(main) orelse ".";
        while (dir) |d| : (dir = std.fs.path.dirname(d) orelse if (std.fs.path.isAbsolute(d) or eql(u8, d, ".")) null else ".") {
            const path = try std.fs.path.join(self.arena, &.{ d, name });
            return Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(max_file)) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                error.FileNotFound, error.NotDir => continue,
                else => return self.fail("Cannot read {s}: {t}.", .{ path, err }),
            };
        }
        return null;
    }

    fn resolve(self: *Loader) Error!void {
        for (self.refs.items) |ref| {
            const found = try self.lookup(ref.scope, ref.name, ref.target == .method) orelse {
                // Files that only declare options are often missing, and then
                // nothing refers to them.
                const files = try std.mem.join(self.arena, ", ", self.not_found.items);
                return self.fail("{s} uses {s}, which is not declared.{s}{s}", .{
                    ref.scope, ref.name, if (files.len > 0) " These imports were not found: " else "", files,
                });
            };
            switch (ref.target) {
                .method => |name| name.* = found,
                .field => |field| {
                    field.type_name = found;
                    if (self.schema.enums.contains(found)) field.type = .@"enum";
                },
            }
        }
    }

    /// Looks in the scope the name was used in, then in those around it.
    fn lookup(self: *Loader, used_in: []const u8, name: []const u8, only_messages: bool) Error!?[]const u8 {
        var scope = used_in;
        const absolute = name[0] == '.';
        while (true) {
            const full = if (absolute)
                name[1..]
            else if (scope.len == 0)
                name
            else
                try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ scope, name });
            if (self.schema.messages.contains(full) or (!only_messages and self.schema.enums.contains(full))) return full;
            if (absolute or scope.len == 0) return null;
            scope = scope[0 .. std.mem.lastIndexOfScalar(u8, scope, '.') orelse 0];
        }
    }
};

const Token = struct {
    kind: enum { word, string, symbol, end },
    /// Strings are without quotes, and with their escapes.
    text: []const u8,
    line: usize,
};

const Parser = struct {
    loader: *Loader,
    file: []const u8,
    text: []const u8,
    at: usize = 0,
    line: usize = 1,
    /// The token that is up next.
    token: Token = undefined,
    package: []const u8 = "",
    /// Files without a syntax line are proto2.
    proto2: bool = true,

    fn fail(self: *Parser, needs: []const u8) Error {
        return self.loader.fail("{s}, line {d}: found {s}{s}{s} instead of {s}.", .{
            self.file,
            self.token.line,
            if (self.token.kind == .end) "" else "\"",
            if (self.token.kind == .end) "the end" else self.token.text[0..@min(self.token.text.len, 40)],
            if (self.token.kind == .end) "" else "\"",
            needs,
        });
    }

    // --- tokens -----------------------------------------------------------

    fn advance(self: *Parser) Error!void {
        try self.skipSpace();
        const start = self.at;
        self.token = .{ .kind = .end, .text = "", .line = self.line };
        if (start == self.text.len) return;
        const c = self.text[start];
        if (c == '"' or c == '\'') {
            self.at += 1;
            while (self.at < self.text.len and self.text[self.at] != c) : (self.at += 1) {
                if (self.text[self.at] == '\n') break;
                if (self.text[self.at] == '\\') self.at += 1;
            }
            if (self.at >= self.text.len or self.text[self.at] != c) return self.fail("a string that ends on its line");
            self.token.kind = .string;
            self.token.text = self.text[start + 1 .. self.at];
            self.at += 1;
            return;
        }
        // Names with their dots, and numbers.
        while (self.at < self.text.len and (std.ascii.isAlphanumeric(self.text[self.at]) or self.text[self.at] == '_' or self.text[self.at] == '.')) self.at += 1;
        self.token.kind = if (self.at > start) .word else .symbol;
        if (self.at == start) self.at += 1;
        self.token.text = self.text[start..self.at];
    }

    fn skipSpace(self: *Parser) Error!void {
        while (self.at < self.text.len) {
            const rest = self.text[self.at..];
            if (std.mem.startsWith(u8, rest, "//")) {
                self.at = std.mem.indexOfScalarPos(u8, self.text, self.at, '\n') orelse self.text.len;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                const end = std.mem.indexOfPos(u8, self.text, self.at + 2, "*/") orelse {
                    self.token = .{ .kind = .end, .text = "", .line = self.line };
                    return self.fail("the end of a comment");
                };
                self.line += std.mem.count(u8, self.text[self.at..end], "\n");
                self.at = end + 2;
            } else if (std.ascii.isWhitespace(rest[0])) {
                self.line += @intFromBool(rest[0] == '\n');
                self.at += 1;
            } else if (std.mem.startsWith(u8, rest, "\u{feff}")) {
                self.at += 3;
            } else return;
        }
    }

    fn is(self: *const Parser, text: []const u8) bool {
        return self.token.kind != .string and eql(u8, self.token.text, text);
    }

    fn take(self: *Parser, text: []const u8) Error!bool {
        if (!self.is(text)) return false;
        try self.advance();
        return true;
    }

    fn expect(self: *Parser, comptime text: []const u8) Error!void {
        if (!try self.take(text)) return self.fail("\"" ++ text ++ "\"");
    }

    fn word(self: *Parser, needs: []const u8) Error![]const u8 {
        if (self.token.kind != .word) return self.fail(needs);
        const text = self.token.text;
        try self.advance();
        return text;
    }

    fn string(self: *Parser) Error![]const u8 {
        if (self.token.kind != .string) return self.fail("a string");
        var text: []const u8 = "";
        // Strings after each other are one string.
        while (self.token.kind == .string) {
            text = if (text.len == 0) self.token.text else try std.mem.concat(self.loader.arena, u8, &.{ text, self.token.text });
            try self.advance();
        }
        return text;
    }

    fn number(self: *Parser, comptime T: type) Error!T {
        const negative = try self.take("-");
        const n = if (self.token.kind == .word) std.fmt.parseInt(i64, self.token.text, 0) catch null else null;
        const result = std.math.cast(T, if (negative) -(n orelse return self.fail("a number")) else n orelse return self.fail("a number")) orelse
            return self.fail("a number in range");
        try self.advance();
        return result;
    }

    /// Skips to the end of a statement, over any braces in it.
    fn skipStatement(self: *Parser) Error!void {
        var depth: usize = 0;
        while (depth > 0 or !self.is(";")) {
            if (self.token.kind == .end) return self.fail("\";\"");
            if (self.is("{")) depth += 1;
            if (self.is("}")) depth = std.math.sub(usize, depth, 1) catch return self.fail("\";\"");
            try self.advance();
        }
        try self.advance();
    }

    fn skipBlock(self: *Parser) Error!void {
        try self.expect("{");
        var depth: usize = 1;
        while (depth > 0) {
            if (self.token.kind == .end) return self.fail("\"}\"");
            if (self.is("{")) depth += 1;
            if (self.is("}")) depth -= 1;
            try self.advance();
        }
    }

    // --- declarations -----------------------------------------------------

    fn run(self: *Parser) Error!void {
        while (self.token.kind != .end) {
            if (try self.take(";")) continue;
            if (self.is("syntax") or self.is("edition")) {
                try self.advance();
                try self.expect("=");
                self.proto2 = eql(u8, try self.string(), "proto2");
                try self.expect(";");
            } else if (try self.take("package")) {
                self.package = try self.word("a name");
                try self.expect(";");
            } else if (try self.take("import")) {
                if (self.token.kind == .word) try self.advance(); // public, weak or option
                const name = try self.string();
                try self.loader.imports.append(self.loader.arena, name);
                try self.expect(";");
            } else if (self.is("option")) {
                try self.skipStatement();
            } else if (self.is("export") or self.is("local")) {
                try self.advance(); // who can see the next type
            } else if (try self.take("message")) {
                try self.message(self.package, try self.word("a name"), 0);
            } else if (try self.take("enum")) {
                try self.enumeration(self.package);
            } else if (try self.take("service")) {
                try self.service();
            } else if (try self.take("extend")) {
                _ = try self.word("a name");
                try self.skipBlock();
            } else return self.fail("a declaration");
        }
    }

    fn qualified(self: *Parser, scope: []const u8, name: []const u8) Error![]const u8 {
        if (scope.len == 0) return name;
        return std.fmt.allocPrint(self.loader.arena, "{s}.{s}", .{ scope, name });
    }

    fn message(self: *Parser, scope: []const u8, short_name: []const u8, depth: usize) Error!void {
        if (depth > max_depth) return self.fail("fewer nested messages");
        const arena = self.loader.arena;
        const name = try self.qualified(scope, short_name);
        var body: Body = .{ .name = name, .depth = depth };
        try self.expect("{");
        while (!try self.take("}")) {
            if (try self.take(";")) continue;
            if (self.is("option") or self.is("reserved") or self.is("extensions")) {
                try self.skipStatement();
            } else if (self.is("export") or self.is("local")) {
                try self.advance();
            } else if (try self.take("message")) {
                try self.message(name, try self.word("a name"), depth + 1);
            } else if (try self.take("enum")) {
                try self.enumeration(name);
            } else if (try self.take("extend")) {
                _ = try self.word("a name");
                try self.skipBlock();
            } else if (try self.take("oneof")) {
                try body.oneofs.append(arena, try self.word("a name"));
                try self.expect("{");
                while (!try self.take("}")) {
                    if (try self.take(";")) continue;
                    if (self.is("option")) try self.skipStatement() else try self.field(&body, body.oneofs.items.len - 1);
                }
            } else try self.field(&body, null);
        }
        const fields = try arena.alloc(Field, body.fields.items.len);
        for (fields, body.fields.items) |*to, from| {
            to.* = from.field;
            if (from.ref) |ref| try self.loader.refs.append(arena, .{ .scope = name, .name = ref, .target = .{ .field = to } });
        }
        self.loader.schema.putMessage(.{ .name = name, .fields = fields, .oneofs = body.oneofs.items }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidProtobuf => return self.loader.fail("{s} does not declare {s} the way Google does.", .{ self.file, name }),
        };
    }

    const Body = struct {
        name: []const u8,
        depth: usize,
        fields: std.ArrayList(struct { field: Field, ref: ?[]const u8 }) = .empty,
        oneofs: std.ArrayList([]const u8) = .empty,
    };

    fn field(self: *Parser, body: *Body, oneof: ?usize) Error!void {
        const arena = self.loader.arena;
        var new: Field = .{ .oneof = oneof };
        if (try self.take("repeated")) {
            new.repeated = true;
        } else if (try self.take("optional")) {
            // Servers do not mark this in proto2 files either.
            new.optional = !self.proto2;
        } else _ = try self.take("required");

        var ref: ?[]const u8 = null;
        const type_name = try self.word("a type");
        const is_group = eql(u8, type_name, "group");
        if (eql(u8, type_name, "map") and self.is("<")) {
            const key, const key_ref = blk: {
                try self.advance();
                break :blk typeOf(try self.word("a type"));
            };
            if (key_ref != null) return self.fail("a map with a plain key");
            try self.expect(",");
            const value, const value_ref = typeOf(try self.word("a type"));
            try self.expect(">");
            new.name = try self.word("a name");
            const entry = try std.fmt.allocPrint(arena, "{s}.{s}Entry", .{ body.name, try capitalized(arena, new.name) });
            const fields = try arena.dupe(Field, &.{
                .{ .name = "key", .json_name = "key", .number = 1, .type = key },
                .{ .name = "value", .json_name = "value", .number = 2, .type = value },
            });
            if (value_ref) |name| try self.loader.refs.append(arena, .{ .scope = body.name, .name = name, .target = .{ .field = &fields[1] } });
            self.loader.schema.putMessage(.{ .name = entry, .fields = fields, .map_entry = true }) catch return error.OutOfMemory;
            new.repeated = true;
            new.type = .message;
            new.type_name = entry;
        } else {
            new.type, ref = if (is_group) .{ .group, null } else typeOf(type_name);
            new.name = try self.word("a name");
        }
        try self.expect("=");
        new.number = try self.number(u32);
        new.json_name = try protobuf.camel(arena, new.name);
        if (try self.take("[")) try self.fieldOptions(&new);
        if (is_group) {
            try self.message(body.name, new.name, body.depth + 1);
            new.type_name = try self.qualified(body.name, new.name);
            new.name = try std.ascii.allocLowerString(arena, new.name);
            new.json_name = try protobuf.camel(arena, new.name);
        } else try self.expect(";");
        try body.fields.append(arena, .{ .field = new, .ref = ref });
    }

    /// Of all options, only the name in JSON makes a difference here.
    fn fieldOptions(self: *Parser, new: *Field) Error!void {
        var depth: usize = 1;
        while (depth > 0) {
            if (self.token.kind == .end) return self.fail("\"]\"");
            if (depth == 1 and try self.take("json_name")) {
                try self.expect("=");
                new.json_name = try self.string();
                continue;
            }
            if (self.is("[") or self.is("{")) depth += 1;
            if (self.is("]") or self.is("}")) depth -= 1;
            try self.advance();
        }
    }

    /// Other names are messages until they turn out to be enums.
    fn typeOf(name: []const u8) struct { protobuf.Type, ?[]const u8 } {
        if (std.meta.stringToEnum(protobuf.Type, name)) |found| switch (found) {
            .message, .@"enum", .group => {},
            else => return .{ found, null },
        };
        return .{ .message, name };
    }

    fn enumeration(self: *Parser, scope: []const u8) Error!void {
        const arena = self.loader.arena;
        const result = try arena.create(protobuf.Enum);
        const name = try self.qualified(scope, try self.word("a name"));
        var values: std.ArrayList(protobuf.EnumValue) = .empty;
        try self.expect("{");
        while (!try self.take("}")) {
            if (try self.take(";")) continue;
            if (self.is("option") or self.is("reserved")) {
                try self.skipStatement();
                continue;
            }
            const value = try self.word("a name");
            try self.expect("=");
            try values.append(arena, .{ .name = value, .number = try self.number(i32) });
            try self.skipStatement();
        }
        result.* = .{ .name = name, .values = values.items };
        try self.loader.schema.enums.put(arena, name, result);
    }

    fn service(self: *Parser) Error!void {
        const arena = self.loader.arena;
        const name = try self.qualified(self.package, try self.word("a name"));
        var methods: std.ArrayList(Method) = .empty;
        try self.expect("{");
        while (!try self.take("}")) {
            if (try self.take(";")) continue;
            if (self.is("option")) {
                try self.skipStatement();
                continue;
            }
            try self.expect("rpc");
            var method: Method = .{ .name = try self.word("a name") };
            method.client_streaming, method.input = try self.methodType();
            try self.expect("returns");
            method.server_streaming, method.output = try self.methodType();
            if (self.is("{")) try self.skipBlock() else try self.expect(";");
            try methods.append(arena, method);
        }
        for (methods.items) |*method| for ([_]*[]const u8{ &method.input, &method.output }) |used|
            try self.loader.refs.append(arena, .{ .scope = name, .name = used.*, .target = .{ .method = used } });
        const result = try arena.create(protobuf.Service);
        result.* = .{ .name = name, .methods = methods.items };
        try self.loader.schema.services.put(arena, name, result);
    }

    fn methodType(self: *Parser) Error!struct { bool, []const u8 } {
        try self.expect("(");
        var name = try self.word("a type");
        // A message can be called `stream` as well.
        const streaming = eql(u8, name, "stream") and !self.is(")");
        if (streaming) name = try self.word("a type");
        try self.expect(")");
        return .{ streaming, name };
    }
};

/// `by_id` becomes `ById`, which is how the entries of a map are called.
fn capitalized(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return protobuf.camel(arena, try std.mem.concat(arena, u8, &.{ "_", name }));
}

/// The files protoc brings along.
const google_files = [_][2][]const u8{
    .{ "google/protobuf/any.proto", google ++ "message Any { string type_url = 1; bytes value = 2; }" },
    .{ "google/protobuf/duration.proto", google ++ "message Duration { int64 seconds = 1; int32 nanos = 2; }" },
    .{ "google/protobuf/timestamp.proto", google ++ "message Timestamp { int64 seconds = 1; int32 nanos = 2; }" },
    .{ "google/protobuf/empty.proto", google ++ "message Empty {}" },
    .{ "google/protobuf/field_mask.proto", google ++ "message FieldMask { repeated string paths = 1; }" },
    .{
        "google/protobuf/struct.proto",
        google ++
            \\message Struct { map<string, Value> fields = 1; }
            \\message Value {
            \\  oneof kind {
            \\    NullValue null_value = 1; double number_value = 2; string string_value = 3;
            \\    bool bool_value = 4; Struct struct_value = 5; ListValue list_value = 6;
            \\  }
            \\}
            \\enum NullValue { NULL_VALUE = 0; }
            \\message ListValue { repeated Value values = 1; }
    },
    .{
        "google/protobuf/wrappers.proto",
        google ++
            \\message DoubleValue { double value = 1; }
            \\message FloatValue { float value = 1; }
            \\message Int64Value { int64 value = 1; }
            \\message UInt64Value { uint64 value = 1; }
            \\message Int32Value { int32 value = 1; }
            \\message UInt32Value { uint32 value = 1; }
            \\message BoolValue { bool value = 1; }
            \\message StringValue { string value = 1; }
            \\message BytesValue { bytes value = 1; }
    },
};
const google = "syntax = \"proto3\"; package google.protobuf;\n";

const testing = std.testing;

/// Loads `api/v1/main.proto` out of a set of files.
fn testLoad(arena: Allocator, files: []const [2][]const u8, schema: *Schema, detail: *[]const u8) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |dir| try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/api/v1/main.proto", .{&tmp.sub_path});
    return load(arena, testing.io, path, schema, detail);
}

test "a file and its imports are understood" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var schema: Schema = .{ .arena = arena };
    var detail: []const u8 = "";
    try testLoad(arena, &.{
        .{
            "api/v1/main.proto",
            \\// A comment with "quotes" and { braces.
            \\syntax = "proto3";
            \\package api.v1;
            \\import "api/common.proto";
            \\import public "google/protobuf/timestamp.proto";
            \\import "google/api/annotations.proto"; /* only
            \\ options */
            \\option go_package = "x;y";
            \\message Outer {
            \\  reserved 5, 7 to max;
            \\  reserved "old", 'older';
            \\  message Kind { bool inner = 1; }
            \\  Kind kind = 1 [deprecated = true, (x.y) = { a: [1, 2] }, json_name = "sort"];
            \\  Common common = 2;
            \\  optional int64 big_number = 0x3;
            \\  map<string, .api.Common.Level> by_level = 4;
            \\  oneof choice {
            \\    option (z) = true;
            \\    string left = 8;
            \\    google.protobuf.Timestamp right = 9;
            \\  }
            \\  repeated Outer children = 10;;
            \\}
            \\service Svc {
            \\  option deprecated = true;
            \\  rpc Get(Outer) returns (stream api.Common) { option (google.api.http) = { get: "/v1/{name=x}" }; }
            \\  rpc Put(stream Outer.Kind) returns (Common);
            \\}
        },
        .{ "api/common.proto", "syntax = \"proto3\";\npackage api;\nimport \"api/v1/main.proto\";\nmessage Common {\n  enum Level { option allow_alias = true; LOW = 0; HIGH = -1 [deprecated = true]; }\n  Level level = 1;\n}\n" },
    }, &schema, &detail);
    var out: Io.Writer.Allocating = .init(arena);
    const service = schema.services.get("api.v1.Svc").?;
    try Schema.describeService(&out.writer, service);
    try schema.describeTypes(&out.writer, service);
    try testing.expectEqualStrings(
        \\service api.v1.Svc {
        \\  rpc Get(api.v1.Outer) returns (stream api.Common);
        \\  rpc Put(stream api.v1.Outer.Kind) returns (api.Common);
        \\}
        \\
        \\message api.v1.Outer {
        \\  api.v1.Outer.Kind kind = 1;
        \\  api.Common common = 2;
        \\  optional int64 big_number = 3;
        \\  map<string, api.Common.Level> by_level = 4;
        \\  oneof choice {
        \\    string left = 8;
        \\    google.protobuf.Timestamp right = 9;
        \\  }
        \\  repeated api.v1.Outer children = 10;
        \\}
        \\
        \\message api.Common {
        \\  api.Common.Level level = 1;
        \\}
        \\
        \\message api.v1.Outer.Kind {
        \\  bool inner = 1;
        \\}
        \\
        \\enum api.Common.Level {
        \\  LOW = 0;
        \\  HIGH = -1;
        \\}
        \\
    , out.written());

    // Both directions of the JSON conversion work on these types.
    const json = "{\"sort\":{\"inner\":true},\"bigNumber\":\"5\",\"byLevel\":{\"a\":\"HIGH\"},\"right\":\"2024-01-01T00:00:00Z\"}";
    var encoder: protobuf.Encoder = .{ .schema = &schema, .arena = arena };
    const bytes = try encoder.encode("api.v1.Outer", try protobuf.parseJson(arena, json));
    var back: Io.Writer.Allocating = .init(arena);
    var stringify: std.json.Stringify = .{ .writer = &back.writer };
    try schema.toJson(arena, "api.v1.Outer", bytes, &stringify);
    try testing.expectEqualStrings(json, back.written());
}

test "every file from Google can be imported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var schema: Schema = .{ .arena = arena };
    var detail: []const u8 = "";
    var main: std.ArrayList(u8) = .empty;
    for (google_files) |file| try main.print(arena, "import \"{s}\";\n", .{file[0]});
    try testLoad(arena, &.{.{ "api/v1/main.proto", main.items }}, &schema, &detail);
    // 7 for JSON values with their map entry, 9 wrappers and 5 on their own.
    try testing.expectEqual(4 + 9 + 5, schema.messages.count());
}

test "a group is a message and a field in one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var schema: Schema = .{ .arena = arena };
    var detail: []const u8 = "";
    try testLoad(arena, &.{.{ "api/v1/main.proto", "message A { repeated group Item = 2 { optional int32 a = 3; } optional int32 b = 4; }" }}, &schema, &detail);
    const a = schema.messages.get("A").?;
    try testing.expectEqualDeep(Field{ .name = "item", .json_name = "item", .number = 2, .type = .group, .type_name = "A.Item", .repeated = true }, a.fields[0]);
    try testing.expectEqualStrings("b", a.fields[1].name);
    try testing.expectEqual(1, schema.messages.get("A.Item").?.fields.len);
}

test "mistakes in a file name the line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "message A {\n  int32 a = x;\n}", "line 2: found \"x\" instead of a number." },
        .{ "message A {", "line 1: found the end instead of a type." },
        .{ "message A { int32 a = 1 }", "line 1: found \"}\" instead of \";\"." },
        .{ "\n/* open", "line 2: found the end instead of the end of a comment." },
        .{ "option a = \"open;\n", "a string that ends on its line." },
        .{ "option a = \"open\\", "a string that ends on its line." },
        .{ "}", "line 1: found \"}\" instead of a declaration." },
        .{ "import \"b.proto\"; message A { B b = 1; }", "A uses B, which is not declared. These imports were not found: b.proto" },
        .{ "service S { rpc Do(.A) returns (A); }", "S uses .A, which is not declared." },
        .{ "message A {" ** 200, "fewer nested messages." },
    }) |case| {
        var schema: Schema = .{ .arena = arena };
        var detail: []const u8 = "";
        try testing.expectError(error.CallFailed, testLoad(arena, &.{.{ "api/v1/main.proto", case[0] }}, &schema, &detail));
        if (!std.mem.endsWith(u8, detail, case[1])) try testing.expectEqualStrings(case[1], detail);
    }
}
