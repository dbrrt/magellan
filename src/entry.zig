//! One row of the requests table: what to send and what came back.

const std = @import("std");
const http = @import("http.zig");
const display = @import("display.zig");
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    method: http.Method = .GET,
    // Owned by the allocator passed to `set` and `destroy`.
    url: []const u8 = "",
    headers: []const u8 = "",
    body: []const u8 = "",

    status: Status = .new,
    /// Owns the response. Null before sending and after a failure.
    job: ?*http.Job = null,
    /// Why the last send failed.
    message: []const u8 = "",
    sent_at: ?std.Io.Timestamp = null,
    // Display text, in the job's arena.
    response_body: []const u8 = "",
    response_headers: []const u8 = "",
    reason: []const u8 = "",

    pub const Status = enum { new, sending, done, failed, cancelled };

    pub fn create(gpa: Allocator, new: http.Draft) !*Entry {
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
    }

    /// Replaces the request. The last response is kept until the next send.
    pub fn set(self: *Entry, gpa: Allocator, new: http.Draft) !void {
        const url = try gpa.dupe(u8, new.url);
        errdefer gpa.free(url);
        const headers = try gpa.dupe(u8, new.headers);
        errdefer gpa.free(headers);
        const body = try gpa.dupe(u8, new.body);
        self.freeDraft(gpa);
        self.method = new.method;
        self.url = url;
        self.headers = headers;
        self.body = body;
    }

    pub fn draft(self: *const Entry) http.Draft {
        return .{ .method = self.method, .url = self.url, .headers = self.headers, .body = self.body };
    }

    pub fn isBlank(self: *const Entry) bool {
        return self.status == .new and self.url.len == 0 and self.headers.len == 0 and self.body.len == 0;
    }

    /// Drops the response, cancelling the request if it is running.
    pub fn discard(self: *Entry) void {
        if (self.job) |job| job.destroy();
        self.job = null;
        self.response_body = "";
        self.response_headers = "";
        self.reason = "";
    }

    pub fn send(self: *Entry, gpa: Allocator, io: std.Io) !void {
        self.discard();
        self.sent_at = .now(io, .awake);
        self.job = http.Job.start(gpa, io, self.draft()) catch |err| {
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
        self.discard();
        self.message = http.describe(err);
        self.status = .failed;
    }

    /// Picks up a finished request. Returns whether anything changed.
    pub fn collect(self: *Entry) bool {
        if (self.status != .sending) return false;
        const job = self.job orelse return false;
        if (!job.isDone()) return false;
        self.finish(job) catch |err| self.fail(err);
        return true;
    }

    fn finish(self: *Entry, job: *http.Job) !void {
        const received = try job.outcome;
        // The task is finished, so its arena is ours to use now.
        const arena = job.arena.allocator();
        self.response_body = try display.body(arena, received);
        self.response_headers = try display.headers(arena, received);
        self.reason = try display.sanitize(arena, received.reason);
        self.status = .done;
    }

    pub fn response(self: *const Entry) ?http.Response {
        if (self.status != .done) return null;
        return (self.job orelse return null).outcome catch null;
    }

    pub fn statusText(self: *const Entry, buf: []u8) []const u8 {
        return switch (self.status) {
            .new => "-",
            .sending => "Sending",
            .failed => "Error",
            .cancelled => "Cancelled",
            .done => if (self.response()) |r|
                std.fmt.bufPrint(buf, "{d}", .{r.status}) catch "?"
            else
                "?",
        };
    }
};
