//! Turns response bytes into lines that are safe to draw.

const std = @import("std");
const zui = @import("zui");
const http = @import("http.zig");
const theme = @import("theme.zig");
const Allocator = std.mem.Allocator;

/// How much of a body is shown at once. Laying out more would hold up the UI.
/// Less in tests, which are built without optimizations.
pub const max_shown = if (@import("builtin").is_test) 64 * 1024 else 8 * 1024 * 1024;

/// Response bytes are untrusted: a raw escape sequence would reach the
/// terminal. Control characters and invalid UTF-8 become U+FFFD, tabs
/// become spaces and CRLF becomes LF.
pub fn sanitize(arena: Allocator, bytes: []const u8) ![]const u8 {
    const replacement = "\u{fffd}";
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') {
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (len == 0 or i + len > bytes.len) {
            try out.appendSlice(arena, replacement);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
            try out.appendSlice(arena, replacement);
            i += 1;
            continue;
        };
        if (cp == '\t') {
            try out.appendSlice(arena, "    ");
        } else if (cp != '\n' and (cp < 0x20 or (cp >= 0x7f and cp < 0xa0))) {
            try out.appendSlice(arena, replacement);
        } else {
            try out.appendSlice(arena, bytes[i..][0..len]);
        }
        i += len;
    }
    return out.items;
}

/// Indents valid JSON and returns anything else unchanged. Works on the
/// text, so numbers and key order stay exactly as the server sent them.
pub fn prettyJson(arena: Allocator, text: []const u8) ![]const u8 {
    if (!try std.json.validate(arena, text)) return text;

    var out: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            ' ', '\t', '\r', '\n' => {},
            '"' => {
                const start = i;
                i += 1;
                while (text[i] != '"') : (i += 1) {
                    if (text[i] == '\\') i += 1;
                }
                try out.appendSlice(arena, text[start .. i + 1]);
            },
            '{', '[' => |open| {
                try out.append(arena, open);
                const next = std.mem.indexOfNonePos(u8, text, i + 1, " \t\r\n").?;
                if (text[next] == open + 2) { // '{'+2 == '}', '['+2 == ']'
                    try out.append(arena, text[next]);
                    i = next;
                } else {
                    depth += 1;
                    try newline(arena, &out, depth);
                }
            },
            '}', ']' => |close| {
                depth -= 1;
                try newline(arena, &out, depth);
                try out.append(arena, close);
            },
            ',' => {
                try out.append(arena, ',');
                try newline(arena, &out, depth);
            },
            ':' => try out.appendSlice(arena, ": "),
            else => |c| try out.append(arena, c),
        }
    }
    return out.items;
}

fn newline(arena: Allocator, out: *std.ArrayList(u8), depth: usize) !void {
    try out.append(arena, '\n');
    // Deep nesting would otherwise grow the output quadratically.
    // `@min` narrows to a type too small to double, hence the annotation.
    const levels: usize = @min(depth, 40);
    try out.appendNTimes(arena, ' ', levels * 2);
}

/// In how many parts a body is shown.
pub fn partCount(response: http.Response) usize {
    return @max(1, std.math.divCeil(usize, response.body.len, max_shown) catch unreachable);
}

/// The bytes of a part, counted from 0.
fn partBytes(response: http.Response, index: usize) []const u8 {
    return response.body[partStart(response.body, index)..partStart(response.body, index + 1)];
}

fn partStart(bytes: []const u8, index: usize) usize {
    const at = index *| max_shown;
    if (at == 0 or at >= bytes.len) return @min(at, bytes.len);
    if (bytes[at] == '\n' and bytes[at - 1] == '\r') return at - 1;
    // A character is not torn apart.
    for (0..4) |back| if (bytes[at - back] & 0xc0 != 0x80) return at - back;
    return at;
}

/// Whether a part has a text in it, ignoring case. Much faster than showing it.
pub fn partContains(response: http.Response, index: usize, needle: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(partBytes(response, index), needle) != null;
}

/// The display text of a part. Only a body with a single one is indented.
pub fn part(arena: Allocator, response: http.Response, index: usize) ![]const u8 {
    if (response.body.len == 0) return "(empty body)";
    const bytes = partBytes(response, index);
    return sanitize(arena, if (partCount(response) > 1) bytes else try prettyJson(arena, bytes));
}

/// The display text of a part, and what the reader has to know about it.
pub fn body(arena: Allocator, response: http.Response, index: usize) ![]const u8 {
    const shown = try part(arena, response, index);
    const count = partCount(response);
    const last = index + 1 == count;
    if (count == 1 and !response.truncated) return shown;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, shown);
    try out.appendSlice(arena, "\n");
    if (count > 1) try out.print(arena, "\n[part {d} of {d}, press {s}]", .{ index + 1, count, if (last) "shift-p for the one before" else "p for the next one" });
    if (response.truncated and last) try out.print(arena, "\n[cut off after {Bi:.1}]", .{response.body.len});
    return out.items;
}

pub fn headers(arena: Allocator, response: http.Response) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (response.headers, 0..) |h, i| {
        if (i > 0) try out.append(arena, '\n');
        try out.print(arena, "{s}: {s}", .{ h.name, h.value });
    }
    return sanitize(arena, out.items);
}

/// Text wrapped to a width, with a scroll position. Wraps once per width so
/// drawing a large body only touches the visible lines.
pub const Viewer = struct {
    text: []const u8 = "",
    lines: std.ArrayList([]const u8) = .empty,
    width: u16 = 0,
    height: u16 = 0,
    top: usize = 0,
    /// Where in the text the match that was last jumped to starts.
    match: ?usize = null,
    /// The match has to be scrolled to once the lines are known.
    reveal_match: bool = false,

    pub fn deinit(self: *Viewer, gpa: Allocator) void {
        self.lines.deinit(gpa);
    }

    /// `text` must outlive the viewer or the next call.
    pub fn setText(self: *Viewer, text: []const u8) void {
        self.text = text;
        self.lines.clearRetainingCapacity();
        self.width = 0;
        self.top = 0;
        self.match = null;
        self.reveal_match = false;
    }

    /// `first` is the first one from the top of the screen, `top` and `bottom`
    /// are the first and last of the whole text.
    pub const Direction = enum { first, next, previous, top, bottom };

    /// Jumps to a match, ignoring case and, if `around`, going on at the other
    /// end. Returns whether there is one.
    pub fn find(self: *Viewer, needle: []const u8, direction: Direction, around: bool) bool {
        if (needle.len == 0) return false;
        const visible = if (self.lines.items.len > 0) self.offsetOf(self.top) else 0;
        const found = switch (direction) {
            .first => self.findFrom(visible, needle, around),
            .next => self.findFrom(if (self.match) |at| at + 1 else visible, needle, around),
            .previous => self.findBefore(self.match orelse visible, needle, around),
            .top => self.findFrom(0, needle, false),
            .bottom => self.findBefore(self.text.len, needle, false),
        } orelse return false;
        self.match = found;
        self.reveal_match = true;
        if (self.lines.items.len > 0) self.reveal();
        return true;
    }

    fn findFrom(self: *const Viewer, from: usize, needle: []const u8, around: bool) ?usize {
        return std.ascii.indexOfIgnoreCasePos(self.text, @min(from, self.text.len), needle) orelse
            if (around) std.ascii.indexOfIgnoreCase(self.text, needle) else null;
    }

    fn findBefore(self: *const Viewer, before: usize, needle: []const u8, around: bool) ?usize {
        var last: ?usize = null;
        var last_before: ?usize = null;
        var from: usize = 0;
        while (std.ascii.indexOfIgnoreCasePos(self.text, from, needle)) |at| : (from = at + 1) {
            if (at < before) last_before = at;
            last = at;
        }
        return last_before orelse if (around) last else null;
    }

    /// Where a line starts in the text. Every line is a part of it.
    fn offsetOf(self: *const Viewer, line: usize) usize {
        return @intFromPtr(self.lines.items[line].ptr) - @intFromPtr(self.text.ptr);
    }

    /// Scrolls to the match, unless it is on screen already.
    fn reveal(self: *Viewer) void {
        self.reveal_match = false;
        const at = self.match orelse return;
        var low: usize = 0;
        var high = self.lines.items.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (self.offsetOf(middle) <= at) low = middle else high = middle;
        }
        if (low < self.top or low >= self.top + self.height) self.top = low -| self.height / 2;
        self.top = @min(self.top, self.maxTop());
    }

    pub fn layout(self: *Viewer, gpa: Allocator, width: u16, height: u16) !void {
        self.height = height;
        if (width != self.width and width > 0) {
            self.lines.clearRetainingCapacity();
            self.width = 0;
            var it = std.mem.splitScalar(u8, self.text, '\n');
            while (it.next()) |line| {
                var rest = line;
                while (true) {
                    var head = zui.text.truncate(rest, width);
                    // A wide glyph in a one-column pane still has to advance.
                    if (head.len == 0 and rest.len > 0)
                        head = rest[0..zui.text.nextBoundary(rest, 0)];
                    try self.lines.append(gpa, head);
                    rest = rest[head.len..];
                    if (rest.len == 0) break;
                }
            }
            self.width = width;
        }
        self.top = @min(self.top, self.maxTop());
        if (self.reveal_match) self.reveal();
    }

    fn maxTop(self: *const Viewer) usize {
        return self.lines.items.len -| self.height;
    }

    /// Scrolls on movement keys. Returns whether the key was used.
    pub fn handleKey(self: *Viewer, key: zui.Key) bool {
        const page = @max(self.height, 1);
        switch (key.code) {
            .up => self.top -|= 1,
            .down => self.top += 1,
            .page_up => self.top -|= page,
            .page_down => self.top += page,
            .home => self.top = 0,
            .end => self.top = self.maxTop(),
            .char => |c| switch (c) {
                'k' => self.top -|= 1,
                'j' => self.top += 1,
                'g' => self.top = 0,
                'G' => self.top = self.maxTop(),
                else => return false,
            },
            else => return false,
        }
        self.top = @min(self.top, self.maxTop());
        return true;
    }

    /// Draws the lines on screen, with every match of `needle` marked.
    pub fn render(self: *const Viewer, area: zui.Rect, buf: *zui.Buffer, needle: []const u8) void {
        var y: u16 = 0;
        while (y < area.height and self.top + y < self.lines.items.len) : (y += 1) {
            _ = buf.setString(area.x, area.y + y, self.lines.items[self.top + y], area.width, .{});
            if (needle.len > 0) self.markMatches(.init(area.x, area.y + y, area.width, 1), buf, needle, self.top + y);
        }
    }

    fn markMatches(self: *const Viewer, area: zui.Rect, buf: *zui.Buffer, needle: []const u8, index: usize) void {
        const line = self.lines.items[index];
        const start = self.offsetOf(index);
        const end = start + line.len;
        // A match can begin on an earlier line and end on a later one.
        const near = self.text[0..@min(end + needle.len - 1, self.text.len)];
        var from = start -| (needle.len - 1);
        while (std.ascii.indexOfIgnoreCasePos(near, from, needle)) |at| : (from = at + 1) {
            const left = @max(at, start) - start;
            const right = @min(at + needle.len, end) -| start;
            if (left >= right) continue;
            const x = zui.text.width(line[0..left]);
            if (x >= area.width) continue;
            _ = buf.setString(area.x + x, area.y, line[left..right], area.width - x, if (at == self.match) theme.match_current else theme.match);
        }
    }
};

const testing = std.testing;

test "sanitize removes escape sequences and bad UTF-8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try sanitize(arena.allocator(), "a\x1b[2J\tb\r\n\xffé\u{9b}\xc3");
    try testing.expectEqualStrings("a\u{fffd}[2J    b\n\u{fffd}é\u{fffd}\u{fffd}", got);
}

test "prettyJson indents without changing values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try prettyJson(arena.allocator(),
        \\{"b":1.0,"a":[12345678901234567890, "x\"{,"],"e":{ },"n":[]}
    );
    try testing.expectEqualStrings(
        \\{
        \\  "b": 1.0,
        \\  "a": [
        \\    12345678901234567890,
        \\    "x\"{,"
        \\  ],
        \\  "e": {},
        \\  "n": []
        \\}
    , got);
    try testing.expectEqualStrings("{oops", try prettyJson(arena.allocator(), "{oops"));
}

test "viewer wraps and clamps scrolling" {
    var v: Viewer = .{};
    defer v.deinit(testing.allocator);
    v.setText("abcdef\n\nxy");
    try v.layout(testing.allocator, 4, 2);
    try testing.expectEqual(4, v.lines.items.len);
    try testing.expectEqualStrings("ef", v.lines.items[1]);
    _ = v.handleKey(.{ .code = .page_down });
    _ = v.handleKey(.{ .code = .page_down });
    try testing.expectEqual(2, v.top);
    try v.layout(testing.allocator, 4, 10);
    try testing.expectEqual(0, v.top);
}

fn sample(bytes: []const u8, truncated: bool) http.Response {
    return .{
        .status = 200,
        .reason = "OK",
        .headers = &.{ .{ .name = "A", .value = "1" }, .{ .name = "B", .value = "\x07" } },
        .body = bytes,
        .truncated = truncated,
        .elapsed_ms = 1,
    };
}

test "body and headers become display text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("(empty body)", try body(a, sample("", false), 0));
    try testing.expectEqualStrings("[\n  1\n]", try body(a, sample("[1]", false), 0));
    try testing.expectEqualStrings("[1\n\n[cut off after 2B]", try body(a, sample("[1", true), 0));
    // The parts are cut between characters and make up the whole body.
    for ([_][]const u8{ "é", "\r\n", "日", "xx", "\x80\x80" }) |middle| {
        const long = try a.alloc(u8, max_shown + 2);
        @memset(long, 'x');
        @memcpy(long[max_shown - 1 ..][0..middle.len], middle);
        const long_sample = sample(long, true);
        try testing.expectEqual(2, partCount(long_sample));
        try testing.expectEqualStrings(long, try std.mem.concat(a, u8, &.{ partBytes(long_sample, 0), partBytes(long_sample, 1) }));
        // The rest only differs for this one, and takes a while.
        if (!std.mem.eql(u8, middle, "é")) continue;
        try testing.expect(std.mem.endsWith(u8, try body(a, long_sample, 0), "x\n\n[part 1 of 2, press p for the next one]"));
        try testing.expectEqualStrings("éx\n\n[part 2 of 2, press shift-p for the one before]\n[cut off after 64.0KiB]", try body(a, long_sample, 1));
    }
    try testing.expectEqualStrings("A: 1\nB: \u{fffd}", try headers(a, sample("", false)));
}

test "prettyJson handles bare values, nesting and existing whitespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "1", "null", "\"a \\\\\"", "[]", "{}" }) |text|
        try testing.expectEqualStrings(text, try prettyJson(a, text));
    try testing.expectEqualStrings("[\n  [\n    1\n  ]\n]", try prettyJson(a, " [ [\n1 ] ] "));
    // Formatting its own output changes nothing.
    const once = try prettyJson(a, "{\"a\":{\"b\":[true,{}]}}");
    try testing.expectEqualStrings(once, try prettyJson(a, once));

    // Indentation is capped, so deep nesting stays a sensible size.
    const deep = "[" ** 2000 ++ "]" ** 2000;
    try testing.expect((try prettyJson(a, deep)).len < 400_000);
}

test "searching goes around, ignores case and scrolls to the match" {
    var v: Viewer = .{};
    defer v.deinit(testing.allocator);
    v.setText("Key\n1\n2\n3\nab key\n4\n5\nKEY");
    // Before the first drawing there are no lines to scroll to yet.
    try testing.expect(v.find("key", .previous, true));
    try v.layout(testing.allocator, 5, 2);
    try testing.expectEqual(7, v.top); // "ab key" takes two lines
    const steps = [_]struct { Viewer.Direction, usize }{
        .{ .next, 0 }, .{ .next, 13 }, .{ .next, 21 }, .{ .previous, 13 }, .{ .previous, 0 }, .{ .previous, 21 }, .{ .first, 21 },
    };
    for (steps) |step| {
        try testing.expect(v.find("key", step[0], true));
        try testing.expectEqual(step[1], v.match.?);
        const text = v.offsetOf(v.top);
        const below = if (v.top + v.height < v.lines.items.len) v.offsetOf(v.top + v.height) else v.text.len;
        try testing.expect(text <= step[1] and step[1] < below);
    }
    // The last one, so without going around there is only the way back.
    try testing.expect(!v.find("key", .next, false));
    try testing.expect(v.find("key", .top, false) and v.match.? == 0);
    try testing.expect(!v.find("key", .previous, false));
    try testing.expect(v.find("key", .bottom, false) and v.match.? == 21);
    try testing.expect(!v.find("nope", .next, true));
    try testing.expect(!v.find("", .next, true));
    try testing.expectEqual(21, v.match.?);
}

test "matches are marked, also across wrapped lines" {
    var v: Viewer = .{};
    defer v.deinit(testing.allocator);
    v.setText("日abcd\nx");
    try v.layout(testing.allocator, 4, 3);
    try testing.expectEqualStrings("cd", v.lines.items[1]);
    try testing.expect(v.find("BC", .first, true));
    const area: zui.Rect = .init(0, 0, 4, 3);
    var buf = try zui.Buffer.init(testing.allocator, area);
    defer buf.deinit();
    v.render(area, &buf, "BC");
    const marked = theme.match_current;
    for ([_]struct { u16, u16, bool }{ .{ 2, 0, false }, .{ 3, 0, true }, .{ 0, 1, true }, .{ 1, 1, false }, .{ 0, 2, false } }) |cell|
        try testing.expectEqual(cell[2], std.meta.eql(marked, buf.getCell(cell[0], cell[1]).style));
}

test "viewer keeps wide glyphs whole and answers every scroll key" {
    var v: Viewer = .{};
    defer v.deinit(testing.allocator);
    v.setText("日本語");
    try v.layout(testing.allocator, 5, 9);
    try testing.expectEqualStrings("日本", v.lines.items[0]);
    try v.layout(testing.allocator, 1, 9);
    try testing.expectEqual(3, v.lines.items.len);

    v.setText("1\n2\n3\n4\n5\n6");
    try v.layout(testing.allocator, 5, 2);
    const steps = [_]struct { zui.Key.Code, usize }{
        .{ .{ .char = 'j' }, 1 }, .{ .down, 2 },            .{ .page_up, 0 },
        .{ .{ .char = 'G' }, 4 }, .{ .up, 3 },              .{ .{ .char = 'k' }, 2 },
        .{ .{ .char = 'g' }, 0 }, .{ .end, 4 },             .{ .down, 4 },
        .{ .home, 0 },            .{ .{ .char = 'k' }, 0 },
    };
    for (steps) |step| {
        try testing.expect(v.handleKey(.{ .code = step[0] }));
        try testing.expectEqual(step[1], v.top);
    }
    try testing.expect(!v.handleKey(.{ .code = .{ .char = 'z' } }));
}
