//! Sends the requests of a collection without the UI, for scripts and CI.

const std = @import("std");
const request = @import("request.zig");
const display = @import("display.zig");
const http = @import("http.zig");
const vars = @import("variables.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Sends every request, one after the other, and writes a line about each.
/// Returns how many failed.
pub fn all(gpa: Allocator, io: Io, out: *Io.Writer, drafts: []const request.Draft, context: request.Context) !usize {
    var failed: usize = 0;
    for (drafts) |draft| {
        const job = try send(gpa, io, out, draft, context) orelse {
            failed += 1;
            continue;
        };
        defer job.destroy();
        failed += @intFromBool(!try report(out, draft, job));
    }
    try out.print("\n{d} of {d} succeeded.\n", .{ drafts.len - failed, drafts.len });
    try out.flush();
    return failed;
}

/// Sends one request. Its body goes to `out` and the line about it to `log`,
/// so that the body can be piped. Returns whether it succeeded.
/// `readable` formats the body for a terminal, instead of passing it on as is.
pub fn one(gpa: Allocator, io: Io, out: *Io.Writer, log: *Io.Writer, draft: request.Draft, context: request.Context, readable: bool) !bool {
    const job = try send(gpa, io, log, draft, context) orelse return false;
    defer job.destroy();
    const succeeded = try report(log, draft, job);
    const response = job.outcome catch return false;
    if (readable) {
        for (0..display.partCount(response)) |i| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            try out.writeAll(try display.part(arena.allocator(), response, i));
        }
        try out.writeAll("\n");
    } else try out.writeAll(response.body);
    if (response.truncated) try log.print("      The body was cut off after {Bi:.1}. Raise that with --max-body.\n", .{response.body.len});
    try out.flush();
    try log.flush();
    // Half a body must not pass for a whole one in a script.
    return succeeded and (readable or !response.truncated);
}

/// Finds a request by its name, or else by its URL as typed.
pub fn find(drafts: []const request.Draft, wanted: []const u8) error{ NoSuchRequest, AmbiguousRequest }!request.Draft {
    inline for (.{ "name", "url" }) |field| {
        var found: ?request.Draft = null;
        for (drafts) |draft| if (std.ascii.eqlIgnoreCase(@field(draft, field), wanted)) {
            if (found != null) return error.AmbiguousRequest;
            found = draft;
        };
        if (found) |draft| return draft;
    }
    return error.NoSuchRequest;
}

/// Returns the finished job, or null if the request could not be sent.
fn send(gpa: Allocator, io: Io, log: *Io.Writer, draft: request.Draft, context: request.Context) !?*request.Job {
    const job = request.Job.start(gpa, io, draft, context) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try line(arena.allocator(), log, draft, false, "-", null);
        if (err == error.UnfilledVariable)
            try log.print("      {{{{{s}}}}} has no value. Set it with --env or --var.\n", .{
                try display.sanitize(arena.allocator(), draft.missing(context.variables).?),
            })
        else
            try log.print("      {s}\n", .{request.describe(err)});
        try log.flush();
        return null;
    };
    job.wait();
    return job;
}

fn report(log: *Io.Writer, draft: request.Draft, job: *request.Job) !bool {
    const arena = job.arena.allocator();
    const response = job.outcome catch |err| {
        try line(arena, log, draft, false, "-", null);
        const reason = if (job.detail.len > 0) try display.sanitize(arena, job.detail) else request.describe(err);
        try log.print("      {s}\n", .{reason});
        try log.flush();
        return false;
    };
    const succeeded = !response.failed and (response.grpc or response.status < 400);
    var buf: [16]u8 = undefined;
    const status = if (response.grpc and response.status == 0) "OK" else std.fmt.bufPrint(&buf, "{d}", .{response.status}) catch unreachable;
    try line(arena, log, draft, succeeded, status, response.elapsed_ms);
    try log.flush();
    return succeeded;
}

/// The URL is written as typed, because a filled in one can hold secrets.
fn line(arena: Allocator, log: *Io.Writer, draft: request.Draft, succeeded: bool, status: []const u8, elapsed_ms: ?i64) !void {
    const name = try display.sanitize(arena, if (draft.name.len > 0) draft.name else draft.url);
    var buf: [24]u8 = undefined;
    const time = if (elapsed_ms) |ms| std.fmt.bufPrint(&buf, "{d}ms", .{ms}) catch unreachable else "-";
    try log.print("{s}  {s: <3}  {s: >7}  {s: <7}  {s}\n", .{ if (succeeded) "ok  " else "FAIL", status, time, @tagName(draft.method), name });
}

const testing = std.testing;

test "a run reports every request and counts the failures" {
    var good: http.TestServer = undefined;
    try good.start("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    defer good.stop();
    var bad: http.TestServer = undefined;
    try bad.start("HTTP/1.1 500 Oops\r\nContent-Length: 0\r\n\r\n");
    defer bad.stop();
    var errors: http.TestServer = undefined;
    try errors.start("HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n{\"errors\":[{}]}");
    defer errors.stop();
    var urls: [3][64]u8 = undefined;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const failed = try all(testing.allocator, testing.io, &out.writer, &.{
        .{ .name = "Good \x1b[2J", .url = "{{host}}" },
        .{ .method = .DELETE, .url = bad.url(&urls[1]) },
        .{ .method = .GRAPHQL, .name = "Query", .url = errors.url(&urls[2]), .body = "{a}" },
        .{ .name = "Unfilled", .url = "a.test/{{id}}" },
        .{ .name = "Broken", .url = "ftp://a.test" },
    }, .{ .variables = &.{.{ .name = "host", .value = good.url(&urls[0]) }} });
    try testing.expectEqual(4, failed);
    const text = out.written();
    for ([_][]const u8{
        "ok    200",
        "GET      Good \u{fffd}[2J\n",
        "FAIL  500",
        "DELETE   127.0.0.1:",
        "GRAPHQL  Query\n",
        "FAIL  -          -  GET      Unfilled\n      {{id}} has no value. Set it with --env or --var.\n",
        "      Only http and https URLs are supported.\n",
        "\n1 of 5 succeeded.\n",
    }) |part| if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    };
}

test "the body of one request is passed on as it is, or made readable" {
    for ([_]bool{ false, true }) |readable| {
        var server: http.TestServer = undefined;
        try server.start("HTTP/1.1 404 Not Found\r\nContent-Length: 7\r\n\r\n{\"a\":1}");
        defer server.stop();
        var url: [64]u8 = undefined;
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        try testing.expect(!try one(testing.allocator, testing.io, &out.writer, &log.writer, .{ .url = server.url(&url) }, .{}, readable));
        try testing.expectEqualStrings(if (readable) "{\n  \"a\": 1\n}\n" else "{\"a\":1}", out.written());
        try testing.expect(std.mem.startsWith(u8, log.written(), "FAIL  404"));
    }
}

test "requests are found by name before URL, and only when it is clear which" {
    const drafts = [_]request.Draft{
        .{ .name = "List", .url = "a.test" },
        .{ .name = "a.test", .url = "b.test" },
        .{ .name = "Twice", .url = "c.test" },
        .{ .name = "twice", .url = "d.test" },
    };
    try testing.expectEqualStrings("a.test", (try find(&drafts, "list")).url);
    try testing.expectEqualStrings("b.test", (try find(&drafts, "a.test")).url);
    try testing.expectEqualStrings("Twice", (try find(&drafts, "c.test")).name);
    try testing.expectError(error.AmbiguousRequest, find(&drafts, "Twice"));
    try testing.expectError(error.NoSuchRequest, find(&drafts, "nope"));
}
