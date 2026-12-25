//! The client side of WebSocket (RFC 6455), which `std.http` only has for
//! servers. The connection is upgraded by `http.sendWith`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Connection = std.http.Client.Connection;
const Opcode = std.http.Server.WebSocket.Opcode;

/// What the server has to answer to a `Sec-WebSocket-Key`.
pub fn isAccepted(key: []const u8, answer: []const u8) bool {
    var sha1: std.crypto.hash.Sha1 = .init(.{});
    sha1.update(key);
    sha1.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var expected: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&expected, &sha1.finalResult());
    return std.mem.eql(u8, &expected, answer);
}

pub fn makeKey(io: Io) [24]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &bytes);
    return key;
}

pub const Socket = struct {
    io: Io,
    connection: *Connection,
    /// Set once the server closed the socket, if it said why.
    close_code: ?u16 = null,
    close_reason_buffer: [123]u8 = undefined,
    close_reason: []const u8 = "",

    pub fn send(self: *Socket, text: []const u8) !void {
        try self.write(.text, text);
    }

    pub fn close(self: *Socket) !void {
        try self.write(.connection_close, &.{ 0x03, 0xe8 }); // 1000, a normal end
    }

    fn write(self: *Socket, opcode: Opcode, data: []const u8) !void {
        const out = self.connection.writer();
        try out.writeByte(0x80 | @as(u8, @intFromEnum(opcode)));
        // Clients have to mask what they send.
        if (data.len < 126) {
            try out.writeByte(0x80 | @as(u8, @intCast(data.len)));
        } else if (data.len <= std.math.maxInt(u16)) {
            try out.writeByte(0x80 | 126);
            try out.writeInt(u16, @intCast(data.len), .big);
        } else {
            try out.writeByte(0x80 | 127);
            try out.writeInt(u64, data.len, .big);
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        try out.writeAll(&mask);
        for (data, 0..) |c, i| try out.writeByte(c ^ mask[i % 4]);
        try self.connection.flush();
    }

    /// The next message, or null once the server closed the socket. Answers
    /// pings on the way. Fails with `StreamTooLong` over `limit` bytes.
    pub fn receive(self: *Socket, arena: Allocator, limit: usize) !?[]const u8 {
        const in = self.connection.reader();
        var message: std.ArrayList(u8) = .empty;
        var started = false;
        while (true) {
            const head = (try in.takeArray(2)).*;
            const final = head[0] & 0x80 != 0;
            const opcode: Opcode = @enumFromInt(head[0] & 0x0f);
            // No extensions were agreed on, and servers never mask.
            if (head[0] & 0x70 != 0 or head[1] & 0x80 != 0) return error.WebSocketProtocolError;
            const len: u64 = switch (head[1]) {
                126 => try in.takeInt(u16, .big),
                127 => try in.takeInt(u64, .big),
                else => |short| short,
            };
            switch (opcode) {
                .ping, .pong, .connection_close => {
                    if (!final or len > 125) return error.WebSocketProtocolError;
                    var buffer: [125]u8 = undefined;
                    const data = buffer[0..@intCast(len)];
                    try in.readSliceAll(data);
                    if (opcode == .ping) try self.write(.pong, data);
                    if (opcode != .connection_close) continue;
                    if (data.len >= 2) {
                        self.close_code = std.mem.readInt(u16, data[0..2], .big);
                        self.close_reason = self.close_reason_buffer[0 .. data.len - 2];
                        @memcpy(self.close_reason_buffer[0 .. data.len - 2], data[2..]);
                    }
                    self.close() catch {};
                    return null;
                },
                .text, .binary => if (started) return error.WebSocketProtocolError,
                .continuation => if (!started) return error.WebSocketProtocolError,
                _ => return error.WebSocketProtocolError,
            }
            started = true;
            if (len > limit - message.items.len) return error.StreamTooLong;
            try in.readSliceAll(try message.addManyAsSlice(arena, @intCast(len)));
            if (final) return message.items;
        }
    }
};

test "the handshake answer is checked" {
    // The example of RFC 6455, section 1.3.
    try std.testing.expect(isAccepted("dGhlIHNhbXBsZSBub25jZQ==", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));
    try std.testing.expect(!isAccepted("dGhlIHNhbXBsZSBub25jZQ==", ""));
}
