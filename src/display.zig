//! Turns response bytes into lines that are safe to draw.

const std = @import("std");
const zui = @import("zui");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;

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
    try out.appendNTimes(arena, ' ', @min(depth, 40) * 2);
}

pub fn body(arena: Allocator, response: http.Response) ![]const u8 {
    if (response.body.len == 0) return "(empty body)";
    const shown = try sanitize(arena, try prettyJson(arena, response.body));
    if (!response.truncated) return shown;
    return std.fmt.allocPrint(arena, "{s}\n\n[cut off after {d} MiB]", .{ shown, http.max_body / (1024 * 1024) });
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

    pub fn deinit(self: *Viewer, gpa: Allocator) void {
        self.lines.deinit(gpa);
    }

    /// `text` must outlive the viewer or the next call.
    pub fn setText(self: *Viewer, text: []const u8) void {
        self.text = text;
        self.lines.clearRetainingCapacity();
        self.width = 0;
        self.top = 0;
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

    pub fn render(self: *const Viewer, area: zui.Rect, buf: *zui.Buffer) void {
        var y: u16 = 0;
        while (y < area.height and self.top + y < self.lines.items.len) : (y += 1) {
            _ = buf.setString(area.x, area.y + y, self.lines.items[self.top + y], area.width, .{});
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
