//! AWS Signature Version 4, which S3-compatible storage such as OBS also
//! accepts. It covers the request exactly as it is sent, so it comes last.

const std = @import("std");
const http = @import("http.zig");
const Auth = @import("auth.zig").Auth;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const eqlIgnoreCase = std.ascii.eqlIgnoreCase;

const algorithm = "AWS4-HMAC-SHA256";

/// Adds the signature. `now` is in seconds since 1970. Everything added
/// lives in `arena`.
pub fn sign(arena: Allocator, request: *http.Request, auth: Auth, now: u64) !void {
    if (request.standard.authorization != .default) return error.DuplicateAuth;
    const s3 = eqlIgnoreCase(auth.service, "s3");
    var time_buf: [16]u8 = undefined;
    const time = try arena.dupe(u8, formatTime(&time_buf, now));
    var payload: []const u8 = try arena.dupe(u8, &hexHash(request.body));

    var extra: std.ArrayList(Header) = .empty;
    try extra.appendSlice(arena, request.extra);
    var has_payload = false;
    for (request.extra) |h| {
        if (eqlIgnoreCase(h.name, "x-amz-date") or
            (auth.token.len > 0 and eqlIgnoreCase(h.name, "x-amz-security-token"))) return error.DuplicateAuth;
        // Typed by hand to leave the body out, as UNSIGNED-PAYLOAD.
        if (eqlIgnoreCase(h.name, "x-amz-content-sha256")) {
            payload = h.value;
            has_payload = true;
        }
    }
    try extra.append(arena, .{ .name = "x-amz-date", .value = time });
    if (s3 and !has_payload) try extra.append(arena, .{ .name = "x-amz-content-sha256", .value = payload });
    if (auth.token.len > 0) try extra.append(arena, .{ .name = "x-amz-security-token", .value = try arena.dupe(u8, auth.token) });

    const host = switch (request.standard.host) {
        .override => |typed| typed,
        else => try hostOf(arena, request.uri),
    };
    request.standard.host = .{ .override = host };

    var signed: std.ArrayList(Header) = .empty;
    try signed.append(arena, .{ .name = "host", .value = host });
    if (request.standard.content_type == .override)
        try signed.append(arena, .{ .name = "content-type", .value = request.standard.content_type.override });
    for (extra.items) |h| if (std.ascii.startsWithIgnoreCase(h.name, "x-amz-"))
        try signed.append(arena, .{ .name = try std.ascii.allocLowerString(arena, h.name), .value = h.value });
    // Stable, so that repeated headers stay in the order they are sent in.
    std.mem.sort(Header, signed.items, {}, lessThan);

    var canonical: std.Io.Writer.Allocating = .init(arena);
    var names: std.Io.Writer.Allocating = .init(arena);
    writeCanonical(arena, &canonical.writer, &names.writer, request, signed.items, payload, s3) catch return error.OutOfMemory;

    const scope = try std.fmt.allocPrint(arena, "{s}/{s}/{s}/aws4_request", .{ time[0..8], auth.region, auth.service });
    const text = try std.fmt.allocPrint(arena, algorithm ++ "\n{s}\n{s}\n{s}", .{ time, scope, &hexHash(canonical.written()) });
    var key = hmac(try std.mem.concat(arena, u8, &.{ "AWS4", auth.secret }), time[0..8]);
    for ([_][]const u8{ auth.region, auth.service, "aws4_request" }) |part| key = hmac(&key, part);
    const signature = std.fmt.bytesToHex(hmac(&key, text), .lower);

    request.standard.authorization = .{ .override = try std.fmt.allocPrint(
        arena,
        algorithm ++ " Credential={s}/{s}, SignedHeaders={s}, Signature={s}",
        .{ auth.name, scope, names.written(), &signature },
    ) };
    request.extra = extra.items;
}

fn hmac(key: []const u8, text: []const u8) [Hmac.mac_length]u8 {
    var out: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&out, text, key);
    return out;
}

fn hexHash(bytes: []const u8) [Sha256.digest_length * 2]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn formatTime(buf: *[16]u8, now: u64) []const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = now };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year.year,             month.month.numeric(),    @as(u8, month.day_index) + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
    }) catch unreachable; // until the year 10000
}

fn hostOf(arena: Allocator, uri: std.Uri) ![]const u8 {
    const host = uri.host.?.percent_encoded; // parseUrl
    return if (uri.port) |port| std.fmt.allocPrint(arena, "{s}:{d}", .{ host, port }) else host;
}

fn lessThan(_: void, a: Header, b: Header) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

const Error = std.Io.Writer.Error || Allocator.Error;

/// Writes the text that is signed, and the names of the headers in it.
fn writeCanonical(arena: Allocator, w: *std.Io.Writer, names: *std.Io.Writer, request: *const http.Request, headers: []const Header, payload: []const u8, s3: bool) Error!void {
    try w.print("{s}\n", .{@tagName(request.method)});
    try writePath(arena, w, request.uri.path.percent_encoded, s3);
    try w.writeByte('\n');
    if (request.uri.query) |query| try writeQuery(arena, w, query.percent_encoded);
    for (headers, 0..) |h, i| {
        if (i > 0 and std.mem.eql(u8, headers[i - 1].name, h.name)) {
            try w.writeByte(',');
        } else {
            try w.print("\n{s}:", .{h.name});
            if (i > 0) try names.writeByte(';');
            try names.writeAll(h.name);
        }
        var words = std.mem.tokenizeScalar(u8, h.value, ' ');
        var first = true;
        while (words.next()) |word| : (first = false) {
            if (!first) try w.writeByte(' ');
            try w.writeAll(word);
        }
    }
    try w.print("\n\n{s}\n{s}", .{ names.buffered(), payload });
}

/// S3 takes the path as it is. Every other service wants it tidied up, and
/// encoded once more than on the wire.
fn writePath(arena: Allocator, w: *std.Io.Writer, path: []const u8, s3: bool) Error!void {
    if (s3) {
        if (path.len == 0) return w.writeByte('/');
        return encode(w, try decode(arena, path), true);
    }
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) _ = parts.pop() else try parts.append(arena, part);
    }
    for (parts.items) |part| {
        try w.writeByte('/');
        try encode(w, part, false);
    }
    if (parts.items.len == 0 or path[path.len - 1] == '/') try w.writeByte('/');
}

fn writeQuery(arena: Allocator, w: *std.Io.Writer, query: []const u8) Error!void {
    var params: std.ArrayList(Header) = .empty;
    var it = std.mem.tokenizeScalar(u8, query, '&');
    while (it.next()) |param| {
        const at = std.mem.indexOfScalar(u8, param, '=') orelse param.len;
        try params.append(arena, .{
            .name = try recode(arena, param[0..at]),
            .value = try recode(arena, param[@min(at + 1, param.len)..]),
        });
    }
    std.mem.sort(Header, params.items, {}, struct {
        fn before(_: void, a: Header, b: Header) bool {
            return switch (std.mem.order(u8, a.name, b.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.value, b.value),
            };
        }
    }.before);
    for (params.items, 0..) |param, i| {
        if (i > 0) try w.writeByte('&');
        try w.print("{s}={s}", .{ param.name, param.value });
    }
}

fn recode(arena: Allocator, text: []const u8) Error![]const u8 {
    const spaced = try arena.dupe(u8, text);
    std.mem.replaceScalar(u8, spaced, '+', ' ');
    var out: std.Io.Writer.Allocating = .init(arena);
    try encode(&out.writer, try decode(arena, spaced), false);
    return out.written();
}

fn decode(arena: Allocator, text: []const u8) ![]const u8 {
    return std.Uri.percentDecodeInPlace(try arena.dupe(u8, text));
}

fn encode(w: *std.Io.Writer, text: []const u8, keep_slashes: bool) std.Io.Writer.Error!void {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null or (keep_slashes and c == '/'))
            try w.writeByte(c)
        else
            try w.print("%{X:0>2}", .{c});
    }
}

const testing = std.testing;

fn testSign(arena: Allocator, draft: http.Draft, auth: Auth, now: u64) ![]const u8 {
    var request = try http.prepare(arena, draft);
    try sign(arena, &request, auth, now);
    return request.standard.authorization.override;
}

fn expectSignature(arena: Allocator, expected: []const u8, draft: http.Draft, auth: Auth, now: u64) !void {
    const got = try testSign(arena, draft, auth, now);
    try testing.expectEqualStrings(expected, got[got.len - 64 ..]);
}

const s3_auth: Auth = .{
    .type = .aws,
    .name = "AKIAIOSFODNN7EXAMPLE",
    .secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    .region = "us-east-1",
    .service = "s3",
};
const iam_auth: Auth = .{
    .type = .aws,
    .name = "AKIDEXAMPLE",
    .secret = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    .region = "us-east-1",
    .service = "iam",
};

test "signatures match the examples AWS publishes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bucket = "https://examplebucket.s3.amazonaws.com";
    try expectSignature(a, "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543", .{ .url = bucket ++ "?lifecycle" }, s3_auth, 1369353600);
    try expectSignature(a, "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7", .{ .url = bucket ++ "/?prefix=J&max-keys=2" }, s3_auth, 1369353600);
    try testing.expectEqualStrings(
        "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam/aws4_request, " ++
            "SignedHeaders=content-type;host;x-amz-date, Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7",
        try testSign(a, .{
            .url = "https://iam.amazonaws.com/?Action=ListUsers&Version=2010-05-08",
            .headers = "Content-Type: application/x-www-form-urlencoded; charset=utf-8",
        }, iam_auth, 1440938160),
    );
}

test "paths and queries are written the way the service checks them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const paths = [_]struct { bool, []const u8, []const u8 }{
        .{ true, "", "/" },
        .{ true, "/a//b/../c%20d+e", "/a//b/../c%20d%2Be" },
        .{ false, "", "/" },
        .{ false, "/a//b/../c%20d/", "/a/c%2520d/" },
        .{ false, "/../", "/" },
    };
    for (paths) |case| {
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try writePath(arena.allocator(), &out.writer, case[1], case[0]);
        try testing.expectEqualStrings(case[2], out.written());
    }
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try writeQuery(arena.allocator(), &out.writer, "b=2&a=x/y&b=1&acl&c=1+2%2b");
    try testing.expectEqualStrings("a=x%2Fy&acl=&b=1&b=2&c=1%202%2B", out.written());
}

test "a session token is signed, and clashes are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var auth = s3_auth;
    auth.token = "session";
    const got = try testSign(a, .{ .url = "b.test", .headers = "X-Amz-Acl: private" }, auth, 0);
    try testing.expect(std.mem.indexOf(u8, got, "SignedHeaders=host;x-amz-acl;x-amz-content-sha256;x-amz-date;x-amz-security-token,") != null);
    for ([_][]const u8{ "Authorization: x", "X-Amz-Date: x", "x-amz-security-token: x" }) |headers|
        try testing.expectError(error.DuplicateAuth, testSign(a, .{ .url = "b.test", .headers = headers }, auth, 0));

    var request = try http.prepare(a, .{ .url = "b.test:8443", .headers = "x-amz-content-sha256: UNSIGNED-PAYLOAD" });
    try sign(a, &request, s3_auth, 0);
    try testing.expectEqual(2, request.extra.len);
    try testing.expectEqualStrings("b.test:8443", request.standard.host.override);
}
