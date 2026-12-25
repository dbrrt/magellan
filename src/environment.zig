//! Named sets of variables, one JSON file each. A request says `{{host}}`,
//! and the environment in use says which host that is.

const std = @import("std");
const collection = @import("collection.zig");
const vars = @import("variables.zig");
const Storage = collection.Storage;
const Variable = vars.Variable;
const Allocator = std.mem.Allocator;

/// Remembers the environment in use. Not a `.json` file, so it is not listed.
const active_file = "active";

pub const Environment = struct {
    /// Environments are files with a name, just as collections are.
    file: *collection.Collection,
    /// Owns the variables.
    arena: std.heap.ArenaAllocator,
    variables: []const Variable = &.{},

    pub fn create(gpa: Allocator, name: []const u8) !*Environment {
        const self = try gpa.create(Environment);
        errdefer gpa.destroy(self);
        self.* = .{ .file = try .create(gpa, name), .arena = .init(gpa) };
        return self;
    }

    pub fn destroy(self: *Environment, gpa: Allocator) void {
        self.file.destroy(gpa);
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn lessThan(_: void, a: *Environment, b: *Environment) bool {
        return collection.Collection.lessThan({}, a.file, b.file);
    }

    /// Replaces the variables, also when they then cannot be saved.
    pub fn set(self: *Environment, gpa: Allocator, variables: []const Variable) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const copy = try arena.allocator().alloc(Variable, variables.len);
        for (copy, variables) |*to, from| to.* = .{
            .name = try arena.allocator().dupe(u8, from.name),
            .value = try arena.allocator().dupe(u8, from.value),
        };
        self.arena.deinit();
        self.arena = arena;
        self.variables = copy;
    }

    pub fn load(self: *Environment, gpa: Allocator, storage: Storage) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = try storage.loadAs(File, a, self.file);
        var found: std.ArrayList(Variable) = .empty;
        var it = file.variables.map.iterator();
        while (it.next()) |item| {
            const variable: Variable = .{ .name = item.key_ptr.*, .value = item.value_ptr.* };
            try vars.check(variable);
            try found.append(a, variable);
        }
        try self.set(gpa, found.items);
    }

    pub fn save(self: *Environment, gpa: Allocator, storage: Storage) !void {
        var file: File = .{};
        defer file.variables.deinit(gpa);
        for (self.variables) |v| try file.variables.map.put(gpa, v.name, v.value);
        try storage.saveAs(self.file, file);
    }
};

const File = struct { variables: std.json.ArrayHashMap([]const u8) = .{} };

/// The name of the environment that was last in use. Lives in `arena`.
pub fn readActive(arena: Allocator, storage: Storage) []const u8 {
    return storage.dir.readFileAlloc(storage.io, active_file, arena, .limited(1024)) catch "";
}

pub fn writeActive(storage: Storage, name: []const u8) !void {
    try storage.dir.writeFile(storage.io, .{ .sub_path = active_file, .data = name });
}

const testing = std.testing;

test "an environment loads back in the same order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try collection.testStorage(tmp);
    defer storage.close();
    const saved = try Environment.create(testing.allocator, "dev");
    defer saved.destroy(testing.allocator);
    const variables = [_]Variable{ .{ .name = "z", .value = "1" }, .{ .name = "a", .value = "é \"" }, .{ .name = "empty", .value = "" } };
    try saved.set(testing.allocator, &variables);
    try saved.save(testing.allocator, storage);
    const loaded = try Environment.create(testing.allocator, "dev");
    defer loaded.destroy(testing.allocator);
    try loaded.load(testing.allocator, storage);
    try testing.expectEqualDeep(@as([]const Variable, &variables), loaded.variables);
    const stat = try tmp.dir.statFile(testing.io, "dev.json", .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
}

test "a value that could add a header is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try collection.testStorage(tmp);
    defer storage.close();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dev.json", .data = "{\"variables\": {\"a\": \"1\\nX: 2\"}}" });
    const env = try Environment.create(testing.allocator, "dev");
    defer env.destroy(testing.allocator);
    try testing.expectError(error.InvalidVariable, env.load(testing.allocator, storage));
}
