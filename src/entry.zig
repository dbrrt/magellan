//! One row of the requests table: what to send and what came back.

const std = @import("std");
const request = @import("request.zig");
const http = @import("http.zig");
const display = @import("display.zig");
const history = @import("history.zig");
const Auth = @import("auth.zig").Auth;
const Collection = @import("collection.zig").Collection;
const Allocator = std.mem.Allocator;

/// What came back from sending a request once.
pub const Answer = struct {
    /// Owns the response, or the details of a failure.
    job: ?*request.Job = null,
    sent_at: ?std.Io.Timestamp = null,
    /// The same by the clock on the wall, in milliseconds since 1970.
    sent_ms: i64 = 0,
    reason: []const u8 = "",
    /// Where the response came from, if a redirect was followed.
    location: []const u8 = "",

    /// Which part of a long body is shown.
    part: usize = 0,
    /// Holds the display text below, once it is made.
    text: ?std.heap.ArenaAllocator = null,
    body: []const u8 = "",
    headers: []const u8 = "",

    fn free(self: *Answer) void {
        self.clearText();
        if (self.job) |job| job.destroy();
        self.job = null;
    }

    fn clearText(self: *Answer) void {
        if (self.text) |text| text.deinit();
        self.text = null;
        self.body = "";
        self.headers = "";
    }

    /// Null if the request is not finished, or failed.
    pub fn response(self: *const Answer) ?request.Response {
        const job = self.job orelse return null;
        return if (job.isDone()) job.outcome catch null else null;
    }

    /// Makes the display text. Only done once it is looked at, because there
    /// can be many responses.
    pub fn format(self: *Answer) !void {
        if (self.text != null) return;
        const received = self.response() orelse return;
        self.text = .init(self.job.?.gpa);
        errdefer self.clearText();
        const arena = self.text.?.allocator();
        self.body = try display.body(arena, received, self.part);
        self.headers = try display.headers(arena, received);
    }

    /// Shows another part of the body, once it is formatted again.
    pub fn turnTo(self: *Answer, part: usize) void {
        self.clearText();
        self.part = part;
    }
};

pub const Entry = struct {
    method: request.Method = .GET,
    // Owned by the allocator passed to `set` and `destroy`.
    url: []const u8 = "",
    headers: []const u8 = "",
    body: []const u8 = "",
    variables: []const u8 = "",
    operation: []const u8 = "",
    proto: []const u8 = "",
    name: []const u8 = "",
    auth: Auth = .{},
    /// Null for a request that is not saved anywhere.
    collection: ?*Collection = null,

    /// About the last send, as is `message`.
    status: Status = .new,
    /// Why the last send failed.
    message: []const u8 = "",
    last: Answer = .{},
    /// Earlier responses, the newest first.
    past: std.ArrayList(Answer) = .empty,
    /// Which one is looked at: 0 is `last`, and `past` follows.
    shown: usize = 0,

    pub const Status = enum { new, sending, done, failed, cancelled };

    pub fn create(gpa: Allocator, new: request.Draft) !*Entry {
        const entry = try gpa.create(Entry);
        entry.* = .{};
        errdefer entry.destroy(gpa);
        try entry.set(gpa, new);
        return entry;
    }

    pub fn destroy(self: *Entry, gpa: Allocator) void {
        self.last.free();
        for (self.past.items) |*answer| answer.free();
        self.past.deinit(gpa);
        self.freeDraft(gpa);
        gpa.destroy(self);
    }

    fn freeDraft(self: *Entry, gpa: Allocator) void {
        inline for (request.Draft.texts) |field| gpa.free(@field(self, field));
        self.auth.free(gpa);
    }

    /// Replaces the request. The last response is kept until the next send.
    pub fn set(self: *Entry, gpa: Allocator, new: request.Draft) !void {
        var copy: request.Draft = .{ .url = "" };
        errdefer inline for (request.Draft.texts) |field| gpa.free(@field(copy, field));
        inline for (request.Draft.texts) |field| {
            // Earlier versions let ctrl-space type a NUL, which cannot be seen
            // and which servers refuse.
            @field(copy, field) = try std.mem.replaceOwned(u8, gpa, @field(new, field), "\x00", "");
        }
        const auth = try new.auth.dupe(gpa);
        self.freeDraft(gpa);
        inline for (request.Draft.texts) |field| @field(self, field) = @field(copy, field);
        self.method = new.method;
        self.auth = auth;
    }

    pub fn draft(self: *const Entry) request.Draft {
        var result: request.Draft = .{ .method = self.method, .url = self.url, .auth = self.auth };
        inline for (request.Draft.texts) |field| @field(result, field) = @field(self, field);
        return result;
    }

    pub fn isBlank(self: *const Entry) bool {
        inline for (request.Draft.texts) |field| if (@field(self, field).len > 0) return false;
        return self.auth.type == .none;
    }

    /// Drops the last answer, cancelling the request if it is running.
    fn discard(self: *Entry) void {
        self.last.free();
        self.last = .{ .sent_at = self.last.sent_at, .sent_ms = self.last.sent_ms };
        self.message = "";
        self.shown = 0;
    }

    /// Makes room for another answer. A response goes to the earlier ones,
    /// unless it is too large to keep.
    fn retire(self: *Entry, gpa: Allocator) void {
        const received = self.response() orelse return self.discard();
        if (received.body.len > history.max_body) return self.discard();
        self.past.insert(gpa, 0, self.last) catch return self.discard();
        self.past.items[0].turnTo(0);
        self.last = .{};
        self.message = "";
        self.shown = 0;
        var room: usize = max_past;
        for (self.past.items, 0..) |*answer, i| {
            const size = answer.response().?.body.len;
            if (i + 1 < history.per_request and size <= room) {
                room -= size;
                continue;
            }
            for (self.past.items[i..]) |*old| old.free();
            return self.past.shrinkRetainingCapacity(i);
        }
    }

    pub fn send(self: *Entry, gpa: Allocator, io: std.Io, context: request.Context) !void {
        self.retire(gpa);
        self.stamp(io);
        self.last.job = request.Job.start(gpa, io, self.draft(), context) catch |err| {
            self.fail(err);
            return err;
        };
        self.status = .sending;
    }

    /// Sends what the redirect in the last response asks for. Nothing changes
    /// unless that works, and the request itself stays as it was typed.
    pub fn follow(self: *Entry, gpa: Allocator, io: std.Io) !void {
        if (self.status != .done) return error.NotARedirect;
        const next = try self.last.job.?.follow();
        self.retire(gpa);
        self.last.job = next;
        self.last.location = next.location;
        self.stamp(io);
        self.status = .sending;
    }

    fn stamp(self: *Entry, io: std.Io) void {
        self.last.sent_at = .now(io, .awake);
        self.last.sent_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    }

    /// Takes over a response from an earlier session. The newest comes first.
    pub fn restore(self: *Entry, gpa: Allocator, io: std.Io, received: request.Response, location: []const u8, sent_ms: i64) !void {
        if (self.status != .new) try self.past.ensureUnusedCapacity(gpa, 1);
        const job: *request.Job = try .restore(gpa, io, received, location);
        errdefer job.destroy();
        const age_ms = std.Io.Timestamp.now(io, .real).toMilliseconds() -| sent_ms;
        const answer: Answer = .{
            .job = job,
            .reason = try display.sanitize(job.arena.allocator(), received.reason),
            .location = job.location,
            .sent_at = std.Io.Timestamp.now(io, .awake).subDuration(.fromMilliseconds(@max(age_ms, 0))),
            .sent_ms = sent_ms,
        };
        if (self.status != .new) return self.past.appendAssumeCapacity(answer);
        self.last = answer;
        self.status = .done;
    }

    /// How much a subscription that is still running has received.
    pub fn events(self: *const Entry) usize {
        if (self.status != .sending) return 0;
        return (self.last.job orelse return 0).progress.events.load(.acquire);
    }

    pub fn cancel(self: *Entry) void {
        self.discard();
        self.status = .cancelled;
    }

    fn fail(self: *Entry, err: anyerror) void {
        self.status = .failed;
        if (self.last.job) |job| if (job.isDone() and job.detail.len > 0) {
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
        const job = self.last.job orelse return false;
        if (!job.isDone()) return false;
        self.finish(job) catch |err| self.fail(err);
        return true;
    }

    fn finish(self: *Entry, job: *request.Job) !void {
        const received = try job.outcome;
        self.last.reason = try display.sanitize(job.arena.allocator(), received.reason);
        self.status = .done;
        try self.last.format();
    }

    /// The last response, unless something else happened since.
    pub fn response(self: *const Entry) ?request.Response {
        return if (self.status == .done) self.last.response() else null;
    }

    /// The answer that is looked at.
    pub fn viewed(self: *Entry) *Answer {
        return if (self.shown == 0) &self.last else &self.past.items[self.shown - 1];
    }

    /// What there is to say about the answer that is looked at.
    pub fn viewedStatus(self: *const Entry) Status {
        return if (self.shown == 0) self.status else .done;
    }

    pub fn statusText(self: *const Entry, buf: []u8) []const u8 {
        return textOf(self.status, self.response(), buf);
    }

    pub fn viewedStatusText(self: *Entry, buf: []u8) []const u8 {
        return textOf(self.viewedStatus(), self.viewed().response(), buf);
    }

    fn textOf(status: Status, received: ?request.Response, buf: []u8) []const u8 {
        return switch (status) {
            .new => "-",
            .sending => "Sending",
            .failed => "Error",
            .cancelled => "Cancelled",
            .done => {
                const r = received orelse return "?";
                if (r.grpc and r.status == 0) return "OK";
                return std.fmt.bufPrint(buf, "{s}{d}", .{ if (r.grpc) "Code " else "", r.status }) catch "?";
            },
        };
    }
};

/// How many bytes the bodies of the earlier responses of a request can take.
const max_past = 32 * 1024 * 1024;

const testing = std.testing;

fn createEditAndFree(gpa: Allocator) !void {
    const entry = try Entry.create(gpa, .{ .url = "a", .headers = "b: c", .body = "d", .variables = "e", .auth = .{ .type = .basic, .name = "u", .secret = "p" } });
    defer entry.destroy(gpa);
    entry.set(gpa, .{ .method = .PUT, .url = "new", .headers = "x: y", .body = "z", .variables = "v", .auth = .{ .type = .bearer, .secret = "t" } }) catch |err| {
        // A failed edit leaves the old request whole.
        try testing.expectEqualStrings("a", entry.url);
        try testing.expectEqualStrings("b: c", entry.headers);
        try testing.expectEqualStrings("d", entry.body);
        try testing.expectEqualStrings("e", entry.variables);
        try testing.expectEqualStrings("p", entry.auth.secret);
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

test "a NUL is taken out of a request" {
    const entry = try Entry.create(testing.allocator, .{ .url = "a\x00", .body = "{\n  health \x00\n}" });
    defer entry.destroy(testing.allocator);
    try testing.expectEqualStrings("a", entry.url);
    try testing.expectEqualStrings("{\n  health \n}", entry.body);
}

test "status follows the request through failure, cancel and success" {
    const io = testing.io;
    var buf: [16]u8 = undefined;
    const entry = try Entry.create(testing.allocator, .{ .url = "" });
    defer entry.destroy(testing.allocator);
    try testing.expect(entry.isBlank());
    try testing.expectEqualStrings("-", entry.statusText(&buf));

    try testing.expectError(error.MissingUrl, entry.send(testing.allocator, io, .{}));
    try testing.expectEqualStrings("Error", entry.statusText(&buf));

    var server: http.TestServer = undefined;
    var url: [64]u8 = undefined;
    {
        try server.start("");
        defer server.stop();
        try entry.set(testing.allocator, .{ .url = server.url(&url) });
        try entry.send(testing.allocator, io, .{});
        try testing.expectEqualStrings("Sending", entry.statusText(&buf));
        entry.cancel();
        try testing.expectEqualStrings("Cancelled", entry.statusText(&buf));
        try testing.expect(!entry.collect());
    }
    try server.start("HTTP/1.1 418 Teapot\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    try entry.set(testing.allocator, .{ .url = server.url(&url) });
    try entry.send(testing.allocator, io, .{});
    for (0..500) |_| {
        if (entry.collect()) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqualStrings("418", entry.statusText(&buf));
    try testing.expectEqualStrings("Teapot", entry.last.reason);
    try testing.expectEqualStrings("(empty body)", entry.last.body);
}

test "a request keeps its last responses, but not without end" {
    const io = testing.io;
    const gpa = testing.allocator;
    const entry = try Entry.create(gpa, .{ .url = "" });
    defer entry.destroy(gpa);
    var received: request.Response = .{ .status = 200, .reason = "", .headers = &.{}, .body = "x", .truncated = false, .elapsed_ms = 1 };
    for (0..history.per_request + 3) |i| {
        received.status = @intCast(200 + i);
        entry.status = .new;
        try entry.restore(gpa, io, received, "", 0);
        entry.retire(gpa);
    }
    try testing.expectEqual(history.per_request - 1, entry.past.items.len);
    try testing.expectEqual(200 + history.per_request + 2, entry.past.items[0].response().?.status);

    // A failure does not push anything out.
    try testing.expectError(error.MissingUrl, entry.send(gpa, io, .{}));
    entry.retire(gpa);
    try testing.expectEqual(history.per_request - 1, entry.past.items.len);

    // Large ones leave less room, and too large ones are dropped.
    const large = try gpa.alloc(u8, history.max_body + 1);
    defer gpa.free(large);
    @memset(large, 'x');
    for ([_]struct { usize, usize }{ .{ history.max_body, history.per_request - 1 }, .{ history.max_body, history.per_request - 1 }, .{ history.max_body, history.per_request - 1 }, .{ history.max_body, 4 }, .{ history.max_body + 1, 4 } }) |step| {
        received.body = large[0..step[0]];
        entry.status = .new;
        try entry.restore(gpa, io, received, "", 0);
        entry.retire(gpa);
        try testing.expectEqual(step[1], entry.past.items.len);
    }
}
