//! HPACK (RFC 7541), the header compression of HTTP/2. Encoding never
//! compresses, which every server must accept. Decoding handles everything.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Header = std.http.Header;

pub const Error = error{ InvalidHeaderBlock, OutOfMemory };

/// Header names must already be lowercase.
pub fn encode(gpa: Allocator, out: *std.ArrayList(u8), headers: []const Header) Allocator.Error!void {
    for (headers) |h| {
        // "Never indexed", so proxies do not keep tokens in their tables.
        try out.append(gpa, 0x10);
        try encodeString(gpa, out, h.name);
        try encodeString(gpa, out, h.value);
    }
}

fn encodeString(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    if (text.len < 0x7f) {
        try out.append(gpa, @intCast(text.len));
    } else {
        try out.append(gpa, 0x7f);
        var rest = text.len - 0x7f;
        while (rest >= 0x80) : (rest >>= 7) try out.append(gpa, @intCast(rest & 0x7f | 0x80));
        try out.append(gpa, @intCast(rest));
    }
    try out.appendSlice(gpa, text);
}

/// Keeps the table that later header blocks on the same connection refer to.
pub const Decoder = struct {
    gpa: Allocator,
    /// Oldest first, although HPACK counts from the newest.
    dynamic: std.ArrayList(Header) = .empty,
    size: usize = 0,
    max_size: usize = default_size,

    const default_size = 4096;

    pub fn deinit(self: *Decoder) void {
        self.evict(0);
        self.dynamic.deinit(self.gpa);
    }

    /// The headers live in `arena`.
    pub fn decode(self: *Decoder, arena: Allocator, block: []const u8) Error![]Header {
        var headers: std.ArrayList(Header) = .empty;
        var in: Input = .{ .bytes = block };
        while (in.at < in.bytes.len) {
            const first = in.bytes[in.at];
            if (first & 0x80 != 0) {
                const found = try self.lookup(try in.int(7));
                try headers.append(arena, .{
                    .name = try arena.dupe(u8, found.name),
                    .value = try arena.dupe(u8, found.value),
                });
            } else if (first & 0xe0 == 0x20) {
                const size = try in.int(5);
                if (size > default_size) return error.InvalidHeaderBlock;
                self.max_size = size;
                self.evict(size);
            } else {
                const store = first & 0x40 != 0;
                const index = try in.int(if (store) 6 else 4);
                const h: Header = .{
                    .name = if (index == 0) try in.string(arena) else try arena.dupe(u8, (try self.lookup(index)).name),
                    .value = try in.string(arena),
                };
                try headers.append(arena, h);
                if (store) try self.insert(h);
            }
        }
        return headers.items;
    }

    fn lookup(self: *const Decoder, index: usize) Error!Header {
        if (index == 0) return error.InvalidHeaderBlock;
        if (index <= static_table.len) return static_table[index - 1];
        const back = index - static_table.len;
        if (back > self.dynamic.items.len) return error.InvalidHeaderBlock;
        return self.dynamic.items[self.dynamic.items.len - back];
    }

    fn insert(self: *Decoder, h: Header) Error!void {
        const size = entrySize(h);
        self.evict(self.max_size -| size);
        // An entry larger than the table only empties it.
        if (size > self.max_size) return;
        const name = try self.gpa.dupe(u8, h.name);
        errdefer self.gpa.free(name);
        const value = try self.gpa.dupe(u8, h.value);
        errdefer self.gpa.free(value);
        try self.dynamic.append(self.gpa, .{ .name = name, .value = value });
        self.size += size;
    }

    fn evict(self: *Decoder, target: usize) void {
        while (self.size > target) {
            const oldest = self.dynamic.orderedRemove(0);
            self.size -= entrySize(oldest);
            self.gpa.free(oldest.name);
            self.gpa.free(oldest.value);
        }
    }

    fn entrySize(h: Header) usize {
        return h.name.len + h.value.len + 32;
    }
};

const Input = struct {
    bytes: []const u8,
    at: usize = 0,

    fn byte(self: *Input) Error!u8 {
        if (self.at == self.bytes.len) return error.InvalidHeaderBlock;
        defer self.at += 1;
        return self.bytes[self.at];
    }

    /// An integer that starts in the low `bits` bits of the next byte.
    fn int(self: *Input, bits: u3) Error!usize {
        const mask = (@as(u8, 1) << bits) - 1;
        const first = try self.byte() & mask;
        if (first < mask) return first;
        var value: u32 = mask;
        var shift: u5 = 0;
        while (true) : (shift += 7) {
            // Four more bytes hold far more than any header block needs.
            if (shift > 21) return error.InvalidHeaderBlock;
            const b = try self.byte();
            value += @as(u32, b & 0x7f) << shift;
            if (b & 0x80 == 0) return value;
        }
    }

    fn string(self: *Input, arena: Allocator) Error![]const u8 {
        if (self.at == self.bytes.len) return error.InvalidHeaderBlock;
        const compressed = self.bytes[self.at] & 0x80 != 0;
        const len = try self.int(7);
        if (len > self.bytes.len - self.at) return error.InvalidHeaderBlock;
        defer self.at += len;
        const raw = self.bytes[self.at..][0..len];
        return if (compressed) huffman(arena, raw) else arena.dupe(u8, raw);
    }
};

fn huffman(arena: Allocator, bytes: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var code: u32 = 0;
    var len: usize = 0;
    for (bytes) |b| {
        var bit: u8 = 0x80;
        while (bit != 0) : (bit >>= 1) {
            code = code << 1 | @intFromBool(b & bit != 0);
            len += 1;
            if (len > 30) return error.InvalidHeaderBlock;
            const group = huffman_code.groups[len];
            if (code >= group.first and code - group.first < group.count) {
                try out.append(arena, huffman_code.symbols[group.start + code - group.first]);
                code = 0;
                len = 0;
            }
        }
    }
    // The last byte is padded with ones.
    if (len > 7 or code != (@as(u32, 1) << @intCast(len)) - 1) return error.InvalidHeaderBlock;
    return out.items;
}

/// The code is canonical, so the lengths are enough to rebuild it: codes of
/// one length are consecutive, in symbol order.
const HuffmanGroup = struct { first: u32, count: u32, start: u32 };

const huffman_code: struct { symbols: [256]u8, groups: [31]HuffmanGroup } = blk: {
    @setEvalBranchQuota(20_000);
    var symbols: [256]u8 = undefined;
    var groups: [31]HuffmanGroup = undefined;
    var code: u32 = 0;
    var n: u32 = 0;
    for (&groups, 0..) |*group, len| {
        code <<= 1;
        group.* = .{ .first = code, .count = 0, .start = n };
        for (huffman_lengths, 0..) |l, symbol| {
            if (l != len) continue;
            symbols[n] = symbol;
            n += 1;
            code += 1;
            group.count += 1;
        }
    }
    break :blk .{ .symbols = symbols, .groups = groups };
};

// zig fmt: off
const huffman_lengths = [256]u8{
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28,
    28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28,
    6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6,
    5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10,
    13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
    15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5,
    6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28,
    20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
    24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23,
    21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
    26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25,
    19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27,
    20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
};
// zig fmt: on

const static_table = [_]Header{
    .{ .name = ":authority", .value = "" },
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":path", .value = "/" },
    .{ .name = ":path", .value = "/index.html" },
    .{ .name = ":scheme", .value = "http" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":status", .value = "200" },
    .{ .name = ":status", .value = "204" },
    .{ .name = ":status", .value = "206" },
    .{ .name = ":status", .value = "304" },
    .{ .name = ":status", .value = "400" },
    .{ .name = ":status", .value = "404" },
    .{ .name = ":status", .value = "500" },
    .{ .name = "accept-charset", .value = "" },
    .{ .name = "accept-encoding", .value = "gzip, deflate" },
    .{ .name = "accept-language", .value = "" },
    .{ .name = "accept-ranges", .value = "" },
    .{ .name = "accept", .value = "" },
    .{ .name = "access-control-allow-origin", .value = "" },
    .{ .name = "age", .value = "" },
    .{ .name = "allow", .value = "" },
    .{ .name = "authorization", .value = "" },
    .{ .name = "cache-control", .value = "" },
    .{ .name = "content-disposition", .value = "" },
    .{ .name = "content-encoding", .value = "" },
    .{ .name = "content-language", .value = "" },
    .{ .name = "content-length", .value = "" },
    .{ .name = "content-location", .value = "" },
    .{ .name = "content-range", .value = "" },
    .{ .name = "content-type", .value = "" },
    .{ .name = "cookie", .value = "" },
    .{ .name = "date", .value = "" },
    .{ .name = "etag", .value = "" },
    .{ .name = "expect", .value = "" },
    .{ .name = "expires", .value = "" },
    .{ .name = "from", .value = "" },
    .{ .name = "host", .value = "" },
    .{ .name = "if-match", .value = "" },
    .{ .name = "if-modified-since", .value = "" },
    .{ .name = "if-none-match", .value = "" },
    .{ .name = "if-range", .value = "" },
    .{ .name = "if-unmodified-since", .value = "" },
    .{ .name = "last-modified", .value = "" },
    .{ .name = "link", .value = "" },
    .{ .name = "location", .value = "" },
    .{ .name = "max-forwards", .value = "" },
    .{ .name = "proxy-authenticate", .value = "" },
    .{ .name = "proxy-authorization", .value = "" },
    .{ .name = "range", .value = "" },
    .{ .name = "referer", .value = "" },
    .{ .name = "refresh", .value = "" },
    .{ .name = "retry-after", .value = "" },
    .{ .name = "server", .value = "" },
    .{ .name = "set-cookie", .value = "" },
    .{ .name = "strict-transport-security", .value = "" },
    .{ .name = "transfer-encoding", .value = "" },
    .{ .name = "user-agent", .value = "" },
    .{ .name = "vary", .value = "" },
    .{ .name = "via", .value = "" },
    .{ .name = "www-authenticate", .value = "" },
};

const testing = std.testing;

fn expectBlock(decoder: *Decoder, hex: []const u8, expected: []const Header) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const block = try arena.allocator().alloc(u8, hex.len / 2);
    _ = try std.fmt.hexToBytes(block, hex);
    try testing.expectEqualDeep(expected, @as([]const Header, try decoder.decode(arena.allocator(), block)));
}

test "RFC 7541 C.6: compressed responses that share a small table" {
    var decoder: Decoder = .{ .gpa = testing.allocator, .max_size = 256 };
    defer decoder.deinit();
    try expectBlock(&decoder, "488264025885aec3771a4b6196d07abe941054d444a8200595040b8166e082a62d1bff" ++
        "6e919d29ad171863c78f0b97c8e9ae82ae43d3", &.{
        .{ .name = ":status", .value = "302" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
    });
    try testing.expectEqual(222, decoder.size);
    // Adding this status pushes the first one out.
    try expectBlock(&decoder, "4883640effc1c0bf", &.{
        .{ .name = ":status", .value = "307" },
        .{ .name = "cache-control", .value = "private" },
        .{ .name = "date", .value = "Mon, 21 Oct 2013 20:13:21 GMT" },
        .{ .name = "location", .value = "https://www.example.com" },
    });
    try testing.expectEqual(222, decoder.size);
}

test "encoded headers decode to themselves" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const headers = [_]Header{
        .{ .name = ":path", .value = "/" },
        .{ .name = "x-long", .value = "v" ** 5000 },
        .{ .name = "x-edge", .value = "v" ** 127 },
        .{ .name = "x-empty", .value = "" },
    };
    var block: std.ArrayList(u8) = .empty;
    try encode(arena.allocator(), &block, &headers);
    var decoder: Decoder = .{ .gpa = testing.allocator };
    defer decoder.deinit();
    try testing.expectEqualDeep(@as([]const Header, &headers), @as([]const Header, try decoder.decode(arena.allocator(), block.items)));
    try testing.expectEqual(0, decoder.dynamic.items.len);
}

test "broken header blocks are errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var decoder: Decoder = .{ .gpa = testing.allocator };
    defer decoder.deinit();
    for ([_][]const u8{
        "\x80", // index 0
        "\xff\x00", // past the end of the table
        "\xff\xff\xff\xff\xff\xff\x01", // an integer that never ends
        "\x00\x05ab", // a string longer than the block
        "\x00\x81\x00\x00", // padding that is not ones
        "\x3f\xff\x7f", // a table larger than allowed
        "\x40",
    }) |block| try testing.expectError(error.InvalidHeaderBlock, decoder.decode(arena.allocator(), block));
}

test "random header blocks do not crash" {
    var prng: std.Random.DefaultPrng = .init(1);
    for (0..2000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var decoder: Decoder = .{ .gpa = testing.allocator };
        defer decoder.deinit();
        var block: [64]u8 = undefined;
        prng.random().bytes(&block);
        _ = decoder.decode(arena.allocator(), &block) catch {};
    }
}
