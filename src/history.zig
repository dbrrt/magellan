//! The last responses of a collection, kept in one file until the next start.
//! They are not in the collection file, because that one gets shared.
//!
//! The first line of a file is JSON and describes the responses. Their bodies
//! follow in the same order, as they were received.

const std = @import("std");
const request = @import("request.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const extension = ".responses";
/// How many responses a request keeps, with the last one.
pub const per_request = 10;
/// Bodies over this are not kept, nor is what goes over the total.
pub const max_body = 8 * 1024 * 1024;
const max_total = 64 * 1024 * 1024;
const max_file = 2 * max_total;

pub const Item = struct {
    /// Where in the collection the request is, and what it was.
    index: usize,
    key: u64,
    /// In milliseconds since 1970.
    sent: i64,
    location: []const u8,
    response: request.Response,
};

/// What is written about an item.
const Record = struct {
    index: usize,
    key: u64,
    sent: i64,
    location: []const u8,
    status: u16,
    reason: []const u8,
    headers: []const std.http.Header,
    size: usize,
    truncated: bool,
    elapsed_ms: i64,
    grpc: bool,
    failed: bool,
};

/// Tells whether a request is still the one a response belongs to. Its name
/// does not matter for that.
pub fn keyOf(arena: Allocator, draft: request.Draft) !u64 {
    var unnamed = draft;
    unnamed.name = "";
    return std.hash.Wyhash.hash(0, try std.json.Stringify.valueAlloc(arena, unnamed, .{}));
}

/// Changes whenever the items do. Zero if there are none.
pub fn fingerprint(items: []const Item) u64 {
    if (items.len == 0) return 0;
    var hash: std.hash.Wyhash = .init(0);
    for (items) |item| {
        hash.update(std.mem.asBytes(&item.index));
        hash.update(std.mem.asBytes(&item.key));
        hash.update(std.mem.asBytes(&item.sent));
        // Following a redirect quickly could happen in the same millisecond.
        hash.update(item.location);
    }
    return hash.final();
}

/// Replaces what is kept for a collection. A request can have several items.
/// Those that come first are the last to be left out.
pub fn write(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8, items: []const Item) !void {
    var records: std.ArrayList(Record) = .empty;
    var bodies: std.ArrayList([]const u8) = .empty;
    var total: usize = 0;
    for (items) |item| {
        const r = item.response;
        if (r.body.len > max_body or total + r.body.len > max_total) continue;
        total += r.body.len;
        try bodies.append(arena, r.body);
        try records.append(arena, .{
            .index = item.index,
            .key = item.key,
            .sent = item.sent,
            .location = item.location,
            .status = r.status,
            .reason = r.reason,
            .headers = r.headers,
            .size = r.body.len,
            .truncated = r.truncated,
            .elapsed_ms = r.elapsed_ms,
            .grpc = r.grpc,
            .failed = r.failed,
        });
    }
    if (records.items.len == 0) return delete(arena, io, dir, name);

    // Responses can hold tokens, so only the owner may read them.
    var file = try dir.createFileAtomic(io, try fileName(arena, name), .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(arena, records.items, .{}));
    try file.file.writeStreamingAll(io, "\n");
    for (bodies.items) |body| try file.file.writeStreamingAll(io, body);
    try file.replace(io);
}

/// Reads what was kept for a collection. Everything lives in `arena`.
pub fn read(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]const Item {
    const bytes = dir.readFileAlloc(io, try fileName(arena, name), arena, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.InvalidFile;
    const records = try std.json.parseFromSliceLeaky([]const Record, arena, bytes[0..end], .{});
    var rest = bytes[end + 1 ..];
    const items = try arena.alloc(Item, records.len);
    for (items, records) |*item, r| {
        if (r.size > rest.len) return error.InvalidFile;
        item.* = .{
            .index = r.index,
            .key = r.key,
            .sent = r.sent,
            .location = r.location,
            .response = .{
                .status = r.status,
                .reason = r.reason,
                .headers = r.headers,
                .body = rest[0..r.size],
                .truncated = r.truncated,
                .elapsed_ms = r.elapsed_ms,
                .grpc = r.grpc,
                .failed = r.failed,
            },
        };
        rest = rest[r.size..];
    }
    return items;
}

pub fn delete(arena: Allocator, io: Io, dir: Io.Dir, name: []const u8) !void {
    dir.deleteFile(io, try fileName(arena, name)) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn rename(arena: Allocator, io: Io, dir: Io.Dir, from: []const u8, to: []const u8) !void {
    dir.rename(try fileName(arena, from), dir, try fileName(arena, to), io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Deletes what is left of collections that were removed outside Magellan.
pub fn prune(arena: Allocator, io: Io, dir: Io.Dir, names: []const []const u8) !void {
    var stale: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        if (file.kind == .directory or !std.mem.endsWith(u8, file.name, extension)) continue;
        const name = file.name[0 .. file.name.len - extension.len];
        for (names) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try stale.append(arena, try arena.dupe(u8, name));
    }
    for (stale.items) |name| try delete(arena, io, dir, name);
}

fn fileName(arena: Allocator, name: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ name, extension });
}

const testing = std.testing;

fn sample(index: usize, body: []const u8) Item {
    return .{ .index = index, .key = std.math.maxInt(u64) - index, .sent = 5, .location = "http://a.test/", .response = .{
        .status = 200,
        .reason = "\xff\n",
        .headers = &.{.{ .name = "A", .value = "\xfe" }},
        .body = body,
        .truncated = false,
        .elapsed_ms = 3,
        .failed = true,
    } };
}

test "responses come back exactly, whatever is in them" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const items = [_]Item{ sample(0, "{}\n"), sample(3, ""), sample(4, "\x00\xff\n\n") };
    try write(a, io, tmp.dir, "my api", &items);
    try testing.expectEqualDeep(@as([]const Item, &items), try read(a, io, tmp.dir, "my api"));
    const stat = try tmp.dir.statFile(io, "my api.responses", .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);

    try rename(a, io, tmp.dir, "my api", "b");
    try testing.expectEqual(3, (try read(a, io, tmp.dir, "b")).len);
    try testing.expectEqual(0, (try read(a, io, tmp.dir, "my api")).len);
    try prune(a, io, tmp.dir, &.{ "a", "b" });
    try testing.expectEqual(3, (try read(a, io, tmp.dir, "b")).len);
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "" });
    try prune(a, io, tmp.dir, &.{"a"});
    try testing.expectEqual(0, (try read(a, io, tmp.dir, "b")).len);
    try tmp.dir.access(io, "notes.txt", .{});

    // Too large to keep, so nothing is left to write.
    try write(a, io, tmp.dir, "c", items[0..1]);
    const large = try a.alloc(u8, max_body + 1);
    @memset(large, 'x');
    try write(a, io, tmp.dir, "c", &.{sample(0, large)});
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "c.responses", .{}));
}

test "a damaged file is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try write(a, testing.io, tmp.dir, "x", &.{sample(0, "body")});
    var buf: [1024]u8 = undefined;
    const whole = try tmp.dir.readFile(testing.io, "x.responses", &buf);
    for ([_][]const u8{ "", "{oops\n", "{}\n", whole[0 .. whole.len - 1], whole[0..20] }) |bytes| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "y.responses", .data = bytes });
        if (read(a, testing.io, tmp.dir, "y")) |_| return error.TestUnexpectedResult else |_| {}
    }
}
