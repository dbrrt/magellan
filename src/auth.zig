//! Credentials for a request, kept apart from its headers so they can be
//! hidden on screen. They become a header, a query parameter or a signature
//! when it is sent.

const std = @import("std");
const http = @import("http.zig");
const Parts = @import("variables.zig").Parts;
const Allocator = std.mem.Allocator;

/// Saved by name in collection files.
pub const Type = enum {
    none,
    bearer,
    basic,
    header,
    query,
    aws,

    pub fn label(self: Type) []const u8 {
        return switch (self) {
            .none => "None",
            .bearer => "Bearer token",
            .basic => "Basic",
            .header => "API key in a header",
            .query => "API key in the URL",
            .aws => "AWS signature",
        };
    }
};

pub const Auth = struct {
    type: Type = .none,
    /// The user name for basic, the access key for AWS, or what the header or
    /// parameter is called.
    name: []const u8 = "",
    /// The token, password or key.
    secret: []const u8 = "",
    // Only used by AWS. The token is for temporary keys.
    token: []const u8 = "",
    region: []const u8 = "",
    service: []const u8 = "",

    pub const Error = error{ MissingToken, MissingUser, InvalidUser, InvalidKeyName, InvalidSecret, MissingAwsKey, InvalidAwsScope };

    /// Every text field, for code that treats them all the same.
    pub const texts = .{ "name", "secret", "token", "region", "service" };

    pub fn dupe(self: Auth, gpa: Allocator) !Auth {
        var copy: Auth = .{ .type = self.type };
        errdefer copy.free(gpa);
        inline for (texts) |field| @field(copy, field) = try gpa.dupe(u8, @field(self, field));
        return copy;
    }

    pub fn free(self: Auth, gpa: Allocator) void {
        inline for (texts) |field| gpa.free(@field(self, field));
    }

    /// Leaves out what only AWS uses, unless it is set.
    pub fn jsonStringify(self: Auth, out: anytype) !void {
        try out.beginObject();
        try out.objectField("type");
        try out.write(self.type);
        inline for (texts, 0..) |field, i| if (i < 2 or @field(self, field).len > 0) {
            try out.objectField(field);
            try out.write(@field(self, field));
        };
        try out.endObject();
    }

    /// Whether a text has a `{{variable}}`, so that its value is not known yet.
    fn open(text: []const u8) bool {
        var parts: Parts = .{ .rest = text };
        return parts.next() != null;
    }

    /// Finds what would make the request wrong. A line break in a collection
    /// file, for example, would add a header.
    pub fn check(self: Auth) Error!void {
        inline for (texts) |field| for (@field(self, field)) |c| {
            if (c < 0x20 or c == 0x7f) return error.InvalidSecret;
        };
        switch (self.type) {
            .none => {},
            .bearer => if (self.bearer().len == 0) return error.MissingToken,
            .basic => {
                if (self.name.len == 0) return error.MissingUser;
                if (!open(self.name) and std.mem.indexOfScalar(u8, self.name, ':') != null) return error.InvalidUser;
            },
            .header => if (!open(self.name) and !http.isToken(self.name)) return error.InvalidKeyName,
            .query => if (self.name.len == 0) return error.InvalidKeyName,
            .aws => {
                if (self.name.len == 0 or self.secret.len == 0) return error.MissingAwsKey;
                for ([_][]const u8{ self.region, self.service }) |text|
                    if (text.len == 0 or (!open(text) and std.mem.indexOfAny(u8, text, "/, ") != null)) return error.InvalidAwsScope;
            },
        }
    }

    /// The bearer token. Tokens are often copied with the word in front.
    fn bearer(self: Auth) []const u8 {
        const text = std.mem.trimStart(u8, self.secret, " ");
        const prefix = "bearer ";
        return std.mem.trim(u8, if (std.ascii.startsWithIgnoreCase(text, prefix)) text[prefix.len..] else text, " ");
    }

    /// Adds the credentials to headers as typed. An AWS signature is made later,
    /// from the finished request. The result lives in `arena`.
    pub fn addToHeaders(self: Auth, arena: Allocator, headers: []const u8) ![]const u8 {
        try self.check();
        const name, const value = switch (self.type) {
            .none, .query, .aws => return headers,
            .bearer => .{ "Authorization", try std.mem.concat(arena, u8, &.{ "Bearer ", self.bearer() }) },
            .basic => blk: {
                const pair = try std.mem.concat(arena, u8, &.{ self.name, ":", self.secret });
                const encoder = std.base64.standard.Encoder;
                const encoded = try arena.alloc(u8, encoder.calcSize(pair.len));
                break :blk .{ "Authorization", try std.mem.concat(arena, u8, &.{ "Basic ", encoder.encode(encoded, pair) }) };
            },
            .header => .{ self.name, self.secret },
        };
        var lines: http.HeaderLines = .init(headers);
        while (try lines.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return error.DuplicateAuth;
        return std.mem.concat(arena, u8, &.{ headers, "\n", name, ": ", value });
    }

    /// Adds the credentials to a URL as typed. The result lives in `arena`.
    pub fn addToUrl(self: Auth, arena: Allocator, typed: []const u8) ![]const u8 {
        try self.check();
        const url = std.mem.trim(u8, typed, " \t\r\n");
        // Without a URL, that is the mistake to report.
        if (self.type != .query or url.len == 0) return typed;
        const end = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        writeUrl(w, url[0..end], self) catch return error.OutOfMemory;
        w.writeAll(url[end..]) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeUrl(w: *std.Io.Writer, url: []const u8, self: Auth) std.Io.Writer.Error!void {
        try w.writeAll(url);
        const separator = if (std.mem.indexOfScalar(u8, url, '?') == null) "?" else if (url[url.len - 1] == '?' or url[url.len - 1] == '&') "" else "&";
        try w.writeAll(separator);
        try percentEncode(w, self.name);
        try w.writeByte('=');
        try percentEncode(w, self.secret);
    }
};

/// Writes text so that it stays one name or value in a query or a form.
pub fn percentEncode(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null)
            try w.writeByte(c)
        else
            try w.print("%{X:0>2}", .{c});
    }
}

const testing = std.testing;

test "credentials become a header" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { Auth, []const u8 }{
        .{ .{}, "A: 1" },
        .{ .{ .type = .bearer, .secret = "t.k" }, "A: 1\nAuthorization: Bearer t.k" },
        .{ .{ .type = .bearer, .secret = " bearer t.k " }, "A: 1\nAuthorization: Bearer t.k" },
        // The example from RFC 7617.
        .{ .{ .type = .basic, .name = "Aladdin", .secret = "open sesame" }, "A: 1\nAuthorization: Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==" },
        .{ .{ .type = .header, .name = "X-Key", .secret = "k" }, "A: 1\nX-Key: k" },
        .{ .{ .type = .query, .name = "key", .secret = "k" }, "A: 1" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try case[0].addToHeaders(arena.allocator(), "A: 1"));
}

test "a key is added to the URL, before the fragment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const auth: Auth = .{ .type = .query, .name = "api key", .secret = "a&b=é" };
    const cases = [_][2][]const u8{
        .{ "", "" },
        .{ "a.test", "a.test?api%20key=a%26b%3D%C3%A9" },
        .{ "a.test/x?", "a.test/x?api%20key=a%26b%3D%C3%A9" },
        .{ "a.test/x?q=1#top", "a.test/x?q=1&api%20key=a%26b%3D%C3%A9#top" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try auth.addToUrl(arena.allocator(), case[0]));
}

test "credentials that cannot be sent are refused" {
    const cases = [_]struct { anyerror, Auth }{
        .{ error.MissingToken, .{ .type = .bearer, .secret = "Bearer " } },
        .{ error.MissingUser, .{ .type = .basic, .secret = "p" } },
        .{ error.InvalidUser, .{ .type = .basic, .name = "a:b" } },
        .{ error.InvalidKeyName, .{ .type = .header, .name = "a b", .secret = "k" } },
        .{ error.InvalidKeyName, .{ .type = .query, .secret = "k" } },
        .{ error.InvalidSecret, .{ .type = .bearer, .secret = "a\nX-Evil: 1" } },
        .{ error.MissingAwsKey, .{ .type = .aws, .name = "id", .region = "r", .service = "s3" } },
        .{ error.InvalidAwsScope, .{ .type = .aws, .name = "id", .secret = "k", .service = "s3" } },
        .{ error.InvalidAwsScope, .{ .type = .aws, .name = "id", .secret = "k", .region = "a/b", .service = "s3" } },
    };
    for (cases) |case| try testing.expectError(case[0], case[1].check());

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const auth: Auth = .{ .type = .bearer, .secret = "t" };
    try testing.expectError(error.DuplicateAuth, auth.addToHeaders(arena.allocator(), "authorization: Basic x"));
}
