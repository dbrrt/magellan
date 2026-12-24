//! One row of the requests table: what to send and what came back.

const std = @import("std");
const request = @import("request.zig");
const http = @import("http.zig");
const display = @import("display.zig");
const Collection = @import("collection.zig").Collection;
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    method: request.Method = .GET,
    // Owned by the allocator passed to `set` and `destroy`.
    url: []const u8 = "",
    headers: []const u8 = "",
    body: []const u8 = "",
    variables: []const u8 = "",
    /// Null for a request that is not saved anywhere.
    collection: ?*Collection = null,

    status: Status = .new,
    /// Owns the response, or the details of a failure.
    job: ?*request.Job = null,
    /// Why the last send failed.
    message: []const u8 = "",
    sent_at: ?std.Io.Timestamp = null,
    // Display text, in the job's arena.
    response_body: []const u8 = "",
    response_headers: []const u8 = "",
    reason: []const u8 = "",

    pub const Status = enum { new, sending, done, failed, cancelled };

    pub fn create(gpa: Allocator, new: request.Draft) !*Entry {
        const entry = try gpa.create(Entry);
        entry.* = .{};
        errdefer entry.destroy(gpa);
        try entry.set(gpa, new);
        return entry;
    }

    pub fn destroy(self: *Entry, gpa: Allocator) void {
        self.discard();
        self.freeDraft(gpa);
        gpa.destroy(self);
    }

    fn freeDraft(self: *Entry, gpa: Allocator) void {
        gpa.free(self.url);
        gpa.free(self.headers);
        gpa.free(self.body);
        gpa.free(self.variables);
    }

    /// Replaces the request. The last response is kept until the next send.
    pub fn set(self: *Entry, gpa: Allocator, new: request.Draft) !void {
        const url = try gpa.dupe(u8, new.url);
        errdefer gpa.free(url);
        const headers = try gpa.dupe(u8, new.headers);
        errdefer gpa.free(headers);
        const body = try gpa.dupe(u8, new.body);
        errdefer gpa.free(body);
        const variables = try gpa.dupe(u8, new.variables);
        self.freeDraft(gpa);
        self.method = new.method;
        self.url = url;
        self.headers = headers;
        self.body = body;
        self.variables = variables;
    }

    pub fn draft(self: *const Entry) request.Draft {
        return .{
            .method = self.method,
            .url = self.url,
            .headers = self.headers,
            .body = self.body,
            .variables = self.variables,
        };
    }

    pub fn isBlank(self: *const Entry) bool {
        return self.url.len == 0 and self.headers.len == 0 and self.body.len == 0 and self.variables.len == 0;
    }

    /// Drops the response, cancelling the request if it is running.
    pub fn discard(self: *Entry) void {
        if (self.job) |job| job.destroy();
        self.job = null;
        self.response_body = "";
        self.response_headers = "";
        self.reason = "";
        self.message = "";
    }

    pub fn send(self: *Entry, gpa: Allocator, io: std.Io) !void {
        self.discard();
        self.sent_at = .now(io, .awake);
        self.job = request.Job.start(gpa, io, self.draft()) catch |err| {
            self.fail(err);
            return err;
        };
        self.status = .sending;
    }

    pub fn cancel(self: *Entry) void {
        self.discard();
        self.status = .cancelled;
    }

    fn fail(self: *Entry, err: anyerror) void {
        self.status = .failed;
        if (self.job) |job| if (job.isDone() and job.detail.len > 0) {
            if (display.sanitize(job.arena.allocator(), job.detail)) |detail| {
                self.message = detail;
                return;
            } else |_| {}
        };
        self.discard();
        self.message = request.describe(err);
    }

    /// Picks up a finished request. Returns whether anything changed.
    pub fn collect(self: *Entry) bool {
        if (self.status != .sending) return false;
        const job = self.job orelse return false;
        if (!job.isDone()) return false;
        self.finish(job) catch |err| self.fail(err);
        return true;
    }

    fn finish(self: *Entry, job: *request.Job) !void {
        const received = try job.outcome;
        // The task is finished, so its arena is ours to use now.
        const arena = job.arena.allocator();
        self.response_body = try display.body(arena, received);
        self.response_headers = try display.headers(arena, received);
        self.reason = try display.sanitize(arena, received.reason);
        self.status = .done;
    }

    pub fn response(self: *const Entry) ?request.Response {
        if (self.status != .done) return null;
        return (self.job orelse return null).outcome catch null;
    }

    pub fn statusText(self: *const Entry, buf: []u8) []const u8 {
        return switch (self.status) {
            .new => "-",
            .sending => "Sending",
            .failed => "Error",
            .cancelled => "Cancelled",
            .done => {
                const r = self.response() orelse return "?";
                if (r.grpc and r.status == 0) return "OK";
                return std.fmt.bufPrint(buf, "{s}{d}", .{ if (r.grpc) "Code " else "", r.status }) catch "?";
            },
        };
    }
};

const testing = std.testing;

fn createEditAndFree(gpa: Allocator) !void {
    const entry = try Entry.create(gpa, .{ .url = "a", .headers = "b: c", .body = "d", .variables = "e" });
    defer entry.destroy(gpa);
    entry.set(gpa, .{ .method = .PUT, .url = "new", .headers = "x: y", .body = "z", .variables = "v" }) catch |err| {
        // A failed edit leaves the old request whole.
        try testing.expectEqualStrings("a", entry.url);
        try testing.expectEqualStrings("b: c", entry.headers);
        try testing.expectEqualStrings("d", entry.body);
        try testing.expectEqualStrings("e", entry.variables);
        return err;
    };
    try testing.expectEqual(.PUT, entry.method);
}

test "create and set survive running out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, createEditAndFree, .{});
}

test "a request can be set from its own draft" {
    const entry = try Entry.create(testing.allocator, .{ .url = "one.test", .body = "b" });
    defer entry.destroy(testing.allocator);
    try entry.set(testing.allocator, entry.draft());
    try testing.expectEqualStrings("one.test", entry.url);
    try testing.expectEqualStrings("b", entry.body);
}

test "status follows the request through failure, cancel and success" {
    const io = testing.io;
    var buf: [16]u8 = undefined;
    const entry = try Entry.create(testing.allocator, .{ .url = "" });
    defer entry.destroy(testing.allocator);
    try testing.expect(entry.isBlank());
    try testing.expectEqualStrings("-", entry.statusText(&buf));

    try testing.expectError(error.MissingUrl, entry.send(testing.allocator, io));
    try testing.expectEqualStrings("Error", entry.statusText(&buf));

    var server: http.TestServer = undefined;
    var url: [64]u8 = undefined;
    {
        try server.start("");
        defer server.stop();
        try entry.set(testing.allocator, .{ .url = server.url(&url) });
        try entry.send(testing.allocator, io);
        try testing.expectEqualStrings("Sending", entry.statusText(&buf));
        entry.cancel();
        try testing.expectEqualStrings("Cancelled", entry.statusText(&buf));
        try testing.expect(!entry.collect());
    }
    try server.start("HTTP/1.1 418 Teapot\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    try entry.set(testing.allocator, .{ .url = server.url(&url) });
    try entry.send(testing.allocator, io);
    for (0..500) |_| {
        if (entry.collect()) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqualStrings("418", entry.statusText(&buf));
    try testing.expectEqualStrings("Teapot", entry.reason);
    try testing.expectEqualStrings("(empty body)", entry.response_body);
}
