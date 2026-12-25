//! Named groups of requests, one JSON file each.

const std = @import("std");
const request = @import("request.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const extension = ".json";
const max_name = 64;
const max_file = 64 * 1024 * 1024;

pub const Collection = struct {
    /// Also the file name, without the extension.
    name: []const u8,
    /// Hash of the file as last read or written. Null before the first save.
    seen: ?u64 = null,
    /// The last save failed, so the file is behind.
    unsaved: bool = false,
    /// Fingerprint of the responses as last read or written, see history.zig.
    responses: u64 = 0,

    pub fn create(gpa: Allocator, name: []const u8) !*Collection {
        const self = try gpa.create(Collection);
        errdefer gpa.destroy(self);
        self.* = .{ .name = try gpa.dupe(u8, name) };
        return self;
    }

    pub fn destroy(self: *Collection, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.destroy(self);
    }

    pub fn lessThan(_: void, a: *Collection, b: *Collection) bool {
        return nameLessThan({}, a.name, b.name);
    }
};

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

/// Names become file names, so they are kept portable.
pub fn checkName(name: []const u8) error{BadName}!void {
    if (name.len == 0 or name.len > max_name or name[0] == '.') return error.BadName;
    if (!std.unicode.utf8ValidateSlice(name)) return error.BadName;
    // `all` is the row that shows every request.
    if (std.ascii.eqlIgnoreCase(name, "all")) return error.BadName;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "/\\:", c) != null) return error.BadName;
    }
}

const File = struct { requests: []const request.Draft };

/// A directory of collection files, or of environments.
pub const Storage = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,

    pub fn open(gpa: Allocator, io: Io, path: []const u8) !Storage {
        return .{ .gpa = gpa, .io = io, .dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{
            .permissions = .fromMode(0o700),
            .open_options = .{ .iterate = true },
        }) };
    }

    pub fn close(self: *Storage) void {
        self.dir.close(self.io);
    }

    /// Names of the files that look like collections, sorted. Lives in `arena`.
    pub fn list(self: Storage, arena: Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        var it = self.dir.iterate();
        while (try it.next(self.io)) |file| {
            if (file.kind == .directory or !std.mem.endsWith(u8, file.name, extension)) continue;
            const name = file.name[0 .. file.name.len - extension.len];
            checkName(name) catch continue;
            try names.append(arena, try arena.dupe(u8, name));
        }
        std.mem.sort([]const u8, names.items, {}, nameLessThan);
        return names.items;
    }

    /// Reads a collection's requests into `arena`. Anything unexpected in the
    /// file is an error, because saving would drop it.
    pub fn load(self: Storage, arena: Allocator, collection: *Collection) ![]const request.Draft {
        return (try self.loadAs(File, arena, collection)).requests;
    }

    pub fn loadAs(self: Storage, comptime T: type, arena: Allocator, collection: *Collection) !T {
        var buf: [max_name + extension.len]u8 = undefined;
        const bytes = try self.dir.readFileAlloc(self.io, fileName(&buf, collection.name), arena, .limited(max_file));
        const file = try std.json.parseFromSliceLeaky(T, arena, bytes, .{});
        collection.seen = hash(bytes);
        return file;
    }

    pub fn save(self: Storage, collection: *Collection, drafts: []const request.Draft) !void {
        try self.saveAs(collection, File{ .requests = drafts });
    }

    pub fn saveAs(self: Storage, collection: *Collection, contents: anytype) !void {
        errdefer collection.unsaved = true;
        const json = try std.json.Stringify.valueAlloc(self.gpa, contents, .{ .whitespace = .indent_2 });
        defer self.gpa.free(json);
        if (collection.seen == hash(json) and !collection.unsaved) return;

        try self.checkUnchanged(collection);
        var buf: [max_name + extension.len]u8 = undefined;
        // Requests often carry tokens, so only the owner may read them.
        var file = try self.dir.createFileAtomic(self.io, fileName(&buf, collection.name), .{
            .permissions = .fromMode(0o600),
            .replace = true,
        });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, json);
        try file.file.sync(self.io);
        try file.replace(self.io);
        collection.seen = hash(json);
        collection.unsaved = false;
    }

    /// `name` must stay valid until the caller stores it in the collection.
    pub fn rename(self: Storage, collection: *Collection, name: []const u8) !void {
        try self.checkUnchanged(collection);
        var old: [max_name + extension.len]u8 = undefined;
        var new: [max_name + extension.len]u8 = undefined;
        const to = fileName(&new, name);
        // Changing only the case finds the same file on macOS.
        if (!std.ascii.eqlIgnoreCase(collection.name, name)) {
            if (self.dir.access(self.io, to, .{})) |_| return error.NameTaken else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
        try self.dir.rename(fileName(&old, collection.name), self.dir, to, self.io);
    }

    pub fn delete(self: Storage, collection: *Collection) !void {
        try self.checkUnchanged(collection);
        var buf: [max_name + extension.len]u8 = undefined;
        self.dir.deleteFile(self.io, fileName(&buf, collection.name)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    /// Fails if the file is not the one last read or written, for example
    /// after a `git pull` or an edit in another Magellan.
    fn checkUnchanged(self: Storage, collection: *const Collection) !void {
        var buf: [max_name + extension.len]u8 = undefined;
        const bytes = self.dir.readFileAlloc(self.io, fileName(&buf, collection.name), self.gpa, .limited(max_file)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.gpa.free(bytes);
        const seen = collection.seen orelse return error.NameTaken;
        if (seen != hash(bytes)) return error.ChangedOnDisk;
    }
};

fn fileName(buf: *[max_name + extension.len]u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}" ++ extension, .{name}) catch unreachable; // checkName
}

fn hash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

/// A sentence for the user, covering this file's errors and request's.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.BadName => "Pick a name of up to 64 bytes, without / \\ or :, that is not \"all\" and does not start with a dot.",
        error.NameTaken => "That name already exists.",
        error.ChangedOnDisk => "The file was changed outside Magellan. Restart to load it.",
        error.NoStorage => "Nothing can be saved, because the data directory is not available.",
        error.AccessDenied, error.PermissionDenied => "Permission denied.",
        error.NoSpaceLeft => "The disk is full.",
        else => request.describe(err),
    };
}

const testing = std.testing;

pub fn testStorage(tmp: std.testing.TmpDir) !Storage {
    return .{
        .gpa = testing.allocator,
        .io = testing.io,
        .dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true }),
    };
}

test "a saved collection loads back exactly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var storage = try testStorage(tmp);
    defer storage.close();
    const saved = try Collection.create(testing.allocator, "my api é");
    defer saved.destroy(testing.allocator);
    const drafts = [_]request.Draft{
        .{ .method = .POST, .url = "a.test/é", .headers = "A: 1\nbroken", .body = "{\n\t\"q\": \"\\\"\"\n}\n### x\n" },
        .{ .url = "" },
    };
    try storage.save(saved, &drafts);

    const names = try storage.list(arena.allocator());
    try testing.expectEqual(1, names.len);
    try testing.expectEqualStrings("my api é", names[0]);
    const loaded = try Collection.create(testing.allocator, names[0]);
    defer loaded.destroy(testing.allocator);
    try testing.expectEqualDeep(@as([]const request.Draft, &drafts), try storage.load(arena.allocator(), loaded));
    try testing.expectEqual(saved.seen, loaded.seen);

    const stat = try tmp.dir.statFile(testing.io, "my api é.json", .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
}

test "collections are listed by name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var storage = try testStorage(tmp);
    defer storage.close();
    for ([_][]const u8{ "c.json", "a.json", "B.json", "notes.txt", ".json" }) |name|
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    const names = try storage.list(arena.allocator());
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "B", "c" }), names);
}

test "files Magellan does not understand are refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var storage = try testStorage(tmp);
    defer storage.close();
    const c = try Collection.create(testing.allocator, "x");
    defer c.destroy(testing.allocator);
    for ([_][]const u8{
        "",
        "{\"requests\": [",
        "[]",
        "{\"requests\": [], \"extra\": 1}",
        "{\"requests\": [{\"method\": \"FETCH\", \"url\": \"a\"}]}",
        "{\"requests\": [{\"method\": \"TRACE\", \"url\": \"a\"}]}",
    }) |bytes| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "x.json", .data = bytes });
        if (storage.load(arena.allocator(), c)) |_| return error.TestUnexpectedResult else |_| {}
        // It was never read, so it must not be overwritten either.
        try testing.expectError(error.NameTaken, storage.save(c, &.{}));
        try testing.expectError(error.NameTaken, storage.delete(c));
    }
}

test "a file changed elsewhere is left alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(tmp);
    defer storage.close();
    const c = try Collection.create(testing.allocator, "x");
    defer c.destroy(testing.allocator);
    try storage.save(c, &.{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x.json", .data = "{\"requests\": [] }" });
    try testing.expectError(error.ChangedOnDisk, storage.save(c, &.{.{ .url = "a" }}));
    try testing.expect(c.unsaved);
    try testing.expectError(error.ChangedOnDisk, storage.rename(c, "y"));
    try testing.expectError(error.ChangedOnDisk, storage.delete(c));
}

test "rename does not replace another collection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = try testStorage(tmp);
    defer storage.close();
    const c = try Collection.create(testing.allocator, "one");
    defer c.destroy(testing.allocator);
    try storage.save(c, &.{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "two.json", .data = "keep" });
    try testing.expectError(error.NameTaken, storage.rename(c, "two"));
    try storage.rename(c, "three");
    try tmp.dir.access(testing.io, "three.json", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "one.json", .{}));
}

test "names that cannot be files are refused" {
    for ([_][]const u8{ "", ".hidden", "..", "a/b", "a\\b", "a:b", "a\nb", "ALL", "\xff", "x" ** 65 }) |name|
        try testing.expectError(error.BadName, checkName(name));
    for ([_][]const u8{ "a", "my api", "v1.2", "日本", "x" ** 64 }) |name| try checkName(name);
}
