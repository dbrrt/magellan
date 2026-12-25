//! Snappy, which `std.compress` does not have. Messages are written in the
//! framing format, as the gRPC libraries that offer snappy do, and read in
//! that or as a single bare block.
//! https://github.com/google/snappy/blob/main/framing_format.txt

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidCompression, StreamTooLong, OutOfMemory };

const stream_start = "\xff\x06\x00\x00sNaPpY";
/// How much of the message one chunk can hold.
const max_chunk = 65536;

/// Fails with `StreamTooLong` over `limit` bytes.
pub fn decompress(arena: Allocator, message: []const u8, limit: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!std.mem.startsWith(u8, message, stream_start)) {
        try readBlock(arena, &out, message, limit);
        return out.items;
    }
    var rest = message;
    while (rest.len > 0) {
        if (rest.len < 4) return error.InvalidCompression;
        const len = std.mem.readInt(u24, rest[1..4], .little);
        if (rest.len - 4 < len) return error.InvalidCompression;
        const kind = rest[0];
        const chunk = rest[4..][0..len];
        rest = rest[4 + len ..];
        switch (kind) {
            0x00, 0x01 => {
                if (len < 4) return error.InvalidCompression;
                const start = out.items.len;
                const room = limit - start;
                if (kind == 0) {
                    try readBlock(arena, &out, chunk[4..], room);
                } else {
                    if (len - 4 > room) return error.StreamTooLong;
                    try out.appendSlice(arena, chunk[4..]);
                }
                if (std.mem.readInt(u32, chunk[0..4], .little) != checksum(out.items[start..])) return error.InvalidCompression;
            },
            0x02...0x7f => return error.InvalidCompression,
            // Padding, a repeated start and whatever may be skipped.
            else => {},
        }
    }
    return out.items;
}

/// Appends an unpacked block, of at most `limit` bytes.
fn readBlock(arena: Allocator, out: *std.ArrayList(u8), block: []const u8, limit: usize) Error!void {
    var at: usize = 0;
    var size: u64 = 0;
    for (0..5) |i| {
        if (at == block.len) return error.InvalidCompression;
        const byte = block[at];
        at += 1;
        size |= @as(u64, byte & 0x7f) << @intCast(7 * i);
        if (byte & 0x80 == 0) break;
    } else return error.InvalidCompression;
    if (size > std.math.maxInt(u32)) return error.InvalidCompression;
    if (size > limit) return error.StreamTooLong;

    // The size is only a claim, so memory is taken as the data comes.
    const start = out.items.len;
    while (at < block.len) {
        const tag = block[at];
        at += 1;
        const left = size - (out.items.len - start);
        if (tag & 3 == 0) {
            var len: usize = tag >> 2;
            if (len >= 60) len = try readNumber(block, &at, len - 59);
            len += 1;
            if (len > left or len > block.len - at) return error.InvalidCompression;
            try out.appendSlice(arena, block[at..][0..len]);
            at += len;
            continue;
        }
        var len: usize = @as(usize, tag >> 2) + 1;
        const offset = switch (@as(u2, @truncate(tag))) {
            0 => unreachable,
            1 => blk: {
                len = @as(usize, (tag >> 2) & 7) + 4;
                break :blk @as(usize, tag >> 5) << 8 | try readNumber(block, &at, 1);
            },
            2 => try readNumber(block, &at, 2),
            3 => try readNumber(block, &at, 4),
        };
        if (len > left or offset == 0 or offset > out.items.len - start) return error.InvalidCompression;
        try out.ensureUnusedCapacity(arena, len);
        // It can overlap what it writes, which repeats a pattern.
        for (0..len) |_| out.appendAssumeCapacity(out.items[out.items.len - offset]);
    }
    if (out.items.len - start != size) return error.InvalidCompression;
}

fn readNumber(block: []const u8, at: *usize, bytes: usize) Error!usize {
    if (block.len - at.* < bytes) return error.InvalidCompression;
    defer at.* += bytes;
    return std.mem.readVarInt(u32, block[at.*..][0..bytes], .little);
}

pub fn compress(arena: Allocator, message: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, stream_start);
    var rest = message;
    while (rest.len > 0) {
        const chunk = rest[0..@min(rest.len, max_chunk)];
        rest = rest[chunk.len..];
        const head = out.items.len;
        try out.appendNTimes(arena, 0, 8);
        try writeBlock(arena, &out, chunk);
        if (out.items.len - head - 8 >= chunk.len) {
            // It does not get smaller, so it goes as it is.
            out.shrinkRetainingCapacity(head + 8);
            out.items[head] = 1;
            try out.appendSlice(arena, chunk);
        }
        std.mem.writeInt(u24, out.items[head + 1 ..][0..3], @intCast(out.items.len - head - 4), .little);
        std.mem.writeInt(u32, out.items[head + 4 ..][0..4], checksum(chunk), .little);
    }
    return out.items;
}

/// Appends at most `max_chunk` bytes as a block.
fn writeBlock(arena: Allocator, out: *std.ArrayList(u8), chunk: []const u8) Allocator.Error!void {
    var size = chunk.len;
    while (size >= 0x80) : (size >>= 7) try out.append(arena, @as(u8, @truncate(size)) | 0x80);
    try out.append(arena, @intCast(size));

    // Where each group of four bytes was last seen.
    var seen: [1 << 12]u16 = @splat(0);
    var written: usize = 0;
    var at: usize = 1;
    while (at + 4 <= chunk.len) {
        const four = std.mem.readInt(u32, chunk[at..][0..4], .little);
        const slot = &seen[(four *% 0x1e35a7bd) >> 20];
        const from: usize = slot.*;
        slot.* = @intCast(at);
        if (from >= at or std.mem.readInt(u32, chunk[from..][0..4], .little) != four) {
            at += 1;
            continue;
        }
        try writeLiteral(arena, out, chunk[written..at]);
        var len: usize = 4;
        while (at + len < chunk.len and chunk[from + len] == chunk[at + len]) len += 1;
        const offset: u16 = @intCast(at - from);
        at += len;
        written = at;
        while (len > 0) {
            const part = @min(len, 64);
            try out.appendSlice(arena, &.{ @as(u8, @intCast(part - 1)) << 2 | 2, @truncate(offset), @intCast(offset >> 8) });
            len -= part;
        }
    }
    try writeLiteral(arena, out, chunk[written..]);
}

fn writeLiteral(arena: Allocator, out: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
    if (bytes.len == 0) return;
    const len: u16 = @intCast(bytes.len - 1);
    if (len < 60) {
        try out.append(arena, @as(u8, @intCast(len)) << 2);
    } else {
        try out.appendSlice(arena, &.{ 61 << 2, @truncate(len), @intCast(len >> 8) });
    }
    try out.appendSlice(arena, bytes);
}

fn checksum(bytes: []const u8) u32 {
    return std.math.rotr(u32, std.hash.crc.Crc32Iscsi.hash(bytes), 15) +% 0xa282ead8;
}

const testing = std.testing;

test "what is compressed comes back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var random: std.Random.DefaultPrng = .init(1);
    const noise = try a.alloc(u8, 3 * max_chunk + 17);
    random.random().bytes(noise);
    const mixed = try a.dupe(u8, noise);
    for (mixed) |*c| c.* &= 3;
    for ([_][]const u8{ "", "a", "abcd", "aaaaaaaaaaaaaaaa", "compress me " ** 10_000, noise, mixed }) |text| {
        const small = try compress(a, text);
        try testing.expectEqualStrings(text, try decompress(a, small, text.len));
        try testing.expect(small.len <= text.len + 10 + 8 * 4);
        if (text.len > 0) try testing.expectError(error.StreamTooLong, decompress(a, small, text.len - 1));
    }
    try testing.expect((try compress(a, "compress me " ** 10_000)).len < 12_000);
}

test "blocks of other writers are read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A literal, then a copy with each size of offset.
    try testing.expectEqualStrings("abcdabcdabcd", try decompress(a, "\x0c\x0cabcd\x01\x04\x06\x04\x00\x07\x04\x00\x00\x00", 100));
    try testing.expectEqualStrings("", try decompress(a, "\x00", 100));
    // Made by github.com/golang/snappy, as a stream and as a block.
    for ([_][]const u8{ "\xff\x06\x00\x00\x73\x4e\x61\x50\x70\x59\x00\x12\x00\x00\xa4\x48\xab\xd8\x1c\x18\x73\x6e\x61\x70\x70\x79\x20\x4e\x07\x00\x00\x21", "\x1c\x18\x73\x6e\x61\x70\x70\x79\x20\x4e\x07\x00\x00\x21" }) |bytes|
        try testing.expectEqualStrings("snappy snappy snappy snappy!", try decompress(a, bytes, 100));
}

test "damaged data is an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",
        "\xff\xff\xff\xff\xff\x01",
        "\x04\x0cabc", // cut off
        "\x05\x0cabcd", // shorter than it says
        "\x03\x0cabcd", // longer
        "\x08\x0cabcd\x01\x05", // a copy from before the start
        "\x08\x0cabcd\x01\x00",
        "\x08\x0cabcd\x01",
        "\x01\xfc\xff\xff\xff\xffa",
        stream_start ++ "\x01\x05\x00\x00\x00\x00\x00\x00a", // wrong checksum
        stream_start ++ "\x02\x00\x00\x00",
        stream_start ++ "\x01\x09",
        stream_start ++ "\x00\x01\x00\x00a",
    }) |bytes| try testing.expectError(error.InvalidCompression, decompress(a, bytes, 100));
    try testing.expectEqualStrings("", try decompress(a, stream_start ++ "\xfe\x01\x00\x00\x00" ++ stream_start, 100));
    // Whatever comes in, it does not crash.
    var random: std.Random.DefaultPrng = .init(2);
    const good = try a.dupe(u8, try compress(a, "snappy snappy snappy" ** 20));
    for (0..2000) |i| {
        const bytes = try a.dupe(u8, if (i % 2 == 0) good else good[18..]);
        for (0..3) |_| bytes[random.random().uintLessThan(usize, bytes.len)] = random.random().int(u8);
        _ = decompress(a, bytes, 1000) catch {};
    }
}
