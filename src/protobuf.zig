//! Protocol buffers without generated code: learns message types from
//! descriptors at run time and converts between their JSON and binary forms.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Stringify = std.json.Stringify;

/// Nested messages, so hostile input cannot exhaust the stack.
const max_depth = 100;

pub const DecodeError = error{ InvalidProtobuf, OutOfMemory };

/// One field as it is on the wire.
pub const WireField = struct {
    number: u32,
    value: union(enum) { varint: u64, fixed64: u64, fixed32: u32, bytes: []const u8, group },

    pub fn bytes(self: WireField) DecodeError![]const u8 {
        return if (self.value == .bytes) self.value.bytes else error.InvalidProtobuf;
    }

    fn int(self: WireField) DecodeError!u64 {
        return if (self.value == .varint) self.value.varint else error.InvalidProtobuf;
    }
};

pub const WireReader = struct {
    buffer: []const u8,
    at: usize = 0,

    pub fn init(buffer: []const u8) WireReader {
        return .{ .buffer = buffer };
    }

    pub fn next(self: *WireReader) DecodeError!?WireField {
        if (self.at == self.buffer.len) return null;
        const tag = try self.key();
        return .{ .number = tag.number, .value = switch (tag.wire_type) {
            0 => .{ .varint = try self.varint() },
            1 => .{ .fixed64 = std.mem.readInt(u64, (try self.take(8))[0..8], .little) },
            2 => .{ .bytes = try self.take(try self.varint()) },
            3 => try self.skipGroup(),
            5 => .{ .fixed32 = std.mem.readInt(u32, (try self.take(4))[0..4], .little) },
            else => return error.InvalidProtobuf,
        } };
    }

    fn key(self: *WireReader) DecodeError!struct { number: u32, wire_type: u3 } {
        const tag = std.math.cast(u32, try self.varint()) orelse return error.InvalidProtobuf;
        if (tag >> 3 == 0) return error.InvalidProtobuf;
        return .{ .number = tag >> 3, .wire_type = @truncate(tag) };
    }

    /// Groups are a proto2 leftover. They are stepped over, not shown.
    fn skipGroup(self: *WireReader) DecodeError!@FieldType(WireField, "value") {
        var depth: usize = 1;
        while (depth > 0) switch ((try self.key()).wire_type) {
            0 => _ = try self.varint(),
            1 => _ = try self.take(8),
            2 => _ = try self.take(try self.varint()),
            3 => depth += 1,
            4 => depth -= 1,
            5 => _ = try self.take(4),
            else => return error.InvalidProtobuf,
        };
        return .group;
    }

    fn varint(self: *WireReader) DecodeError!u64 {
        var value: u64 = 0;
        for (0..10) |i| {
            const b = (try self.take(1))[0];
            value |= @as(u64, b & 0x7f) << @intCast(i * 7);
            if (b & 0x80 == 0) return value;
        }
        return error.InvalidProtobuf;
    }

    fn take(self: *WireReader, len: u64) DecodeError![]const u8 {
        if (len > self.buffer.len - self.at) return error.InvalidProtobuf;
        defer self.at += @intCast(len);
        return self.buffer[self.at..][0..@intCast(len)];
    }
};

pub const Out = std.ArrayList(u8);

fn putVarint(arena: Allocator, out: *Out, value: u64) Allocator.Error!void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) try out.append(arena, @intCast(rest & 0x7f | 0x80));
    try out.append(arena, @intCast(rest));
}

fn putTag(arena: Allocator, out: *Out, number: u32, wire_type: u3) Allocator.Error!void {
    try putVarint(arena, out, @as(u64, number) << 3 | wire_type);
}

pub fn putBytes(arena: Allocator, out: *Out, number: u32, bytes: []const u8) Allocator.Error!void {
    try putTag(arena, out, number, 2);
    try putVarint(arena, out, bytes.len);
    try out.appendSlice(arena, bytes);
}

pub fn putInt(arena: Allocator, out: *Out, number: u32, value: u64) Allocator.Error!void {
    try putTag(arena, out, number, 0);
    try putVarint(arena, out, value);
}

/// Numbered as in `FieldDescriptorProto.Type`.
pub const Type = enum(u8) {
    double = 1,
    float,
    int64,
    uint64,
    int32,
    fixed64,
    fixed32,
    bool,
    string,
    group,
    message,
    bytes,
    uint32,
    @"enum",
    sfixed32,
    sfixed64,
    sint32,
    sint64,

    fn wireType(self: Type) u3 {
        return switch (self) {
            .double, .fixed64, .sfixed64 => 1,
            .float, .fixed32, .sfixed32 => 5,
            .string, .bytes, .message => 2,
            .group => 3,
            else => 0,
        };
    }
};

pub const Field = struct {
    name: []const u8 = "",
    json_name: []const u8 = "",
    number: u32 = 0,
    type: Type = .bytes,
    /// The full name of a message or enum type.
    type_name: []const u8 = "",
    repeated: bool = false,
    optional: bool = false,
    oneof: ?usize = null,
};

/// Messages with a JSON form of their own.
const Known = enum {
    none,
    any,
    timestamp,
    duration,
    wrapper,
    @"struct",
    value,
    list_value,
    field_mask,

    const names = std.StaticStringMap(Known).initComptime(.{
        .{ "Any", .any },              .{ "Timestamp", .timestamp }, .{ "Duration", .duration },
        .{ "Struct", .@"struct" },     .{ "Value", .value },         .{ "ListValue", .list_value },
        .{ "FieldMask", .field_mask }, .{ "DoubleValue", .wrapper }, .{ "FloatValue", .wrapper },
        .{ "Int64Value", .wrapper },   .{ "UInt64Value", .wrapper }, .{ "Int32Value", .wrapper },
        .{ "UInt32Value", .wrapper },  .{ "BoolValue", .wrapper },   .{ "StringValue", .wrapper },
        .{ "BytesValue", .wrapper },
    });

    fn of(name: []const u8) Known {
        if (!std.mem.startsWith(u8, name, google)) return .none;
        return names.get(name[google.len..]) orelse .none;
    }
};

const google = "google.protobuf.";

pub const Message = struct {
    name: []const u8,
    fields: []const Field = &.{},
    oneofs: []const []const u8 = &.{},
    map_entry: bool = false,
    known: Known = .none,

    fn byNumber(self: *const Message, number: u32) ?usize {
        for (self.fields, 0..) |f, i| if (f.number == number) return i;
        return null;
    }

    fn byName(self: *const Message, name: []const u8) ?*const Field {
        for (self.fields) |*f| {
            if (std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.json_name, name)) return f;
        }
        return null;
    }
};

pub const EnumValue = struct { name: []const u8 = "", number: i32 = 0 };
pub const Enum = struct { name: []const u8, values: []const EnumValue };

pub const Method = struct {
    name: []const u8 = "",
    input: []const u8 = "",
    output: []const u8 = "",
    client_streaming: bool = false,
    server_streaming: bool = false,
};

pub const Service = struct { name: []const u8, methods: []const Method };

/// The types from a set of descriptor files, or from .proto files. Everything lives in `arena`.
pub const Schema = struct {
    arena: Allocator,
    files: std.StringHashMapUnmanaged(void) = .empty,
    imports: std.ArrayList([]const u8) = .empty,
    messages: std.StringHashMapUnmanaged(*const Message) = .empty,
    enums: std.StringHashMapUnmanaged(*const Enum) = .empty,
    services: std.StringHashMapUnmanaged(*const Service) = .empty,

    /// Adds a serialized `FileDescriptorProto`, which must stay valid.
    pub fn addFile(self: *Schema, bytes: []const u8) DecodeError!void {
        var package: []const u8 = "";
        var name: []const u8 = "";
        var it: WireReader = .init(bytes);
        while (try it.next()) |f| switch (f.number) {
            1 => name = try f.bytes(),
            2 => package = try f.bytes(),
            else => {},
        };
        if ((try self.files.getOrPut(self.arena, name)).found_existing) return;
        it = .init(bytes);
        while (try it.next()) |f| switch (f.number) {
            3 => try self.imports.append(self.arena, try f.bytes()),
            4 => try self.addMessage(package, try f.bytes(), 0),
            5 => try self.addEnum(package, try f.bytes()),
            6 => try self.addService(package, try f.bytes()),
            else => {},
        };
    }

    /// An imported file that was not added yet.
    pub fn missingImport(self: *Schema) ?[]const u8 {
        while (self.imports.pop()) |name| if (!self.files.contains(name)) return name;
        return null;
    }

    fn qualified(self: *Schema, scope: []const u8, bytes: []const u8) DecodeError![]const u8 {
        var it: WireReader = .init(bytes);
        while (try it.next()) |f| if (f.number == 1) {
            if (scope.len == 0) return f.bytes();
            return std.fmt.allocPrint(self.arena, "{s}.{s}", .{ scope, try f.bytes() });
        };
        return error.InvalidProtobuf;
    }

    fn addMessage(self: *Schema, scope: []const u8, bytes: []const u8, depth: usize) DecodeError!void {
        if (depth > max_depth) return error.InvalidProtobuf;
        const name = try self.qualified(scope, bytes);
        var fields: std.ArrayList(Field) = .empty;
        var oneofs: std.ArrayList([]const u8) = .empty;
        var message: Message = .{ .name = name };
        var it: WireReader = .init(bytes);
        while (try it.next()) |f| switch (f.number) {
            2 => try fields.append(self.arena, try self.readField(try f.bytes())),
            3 => try self.addMessage(name, try f.bytes(), depth + 1),
            4 => try self.addEnum(name, try f.bytes()),
            7 => message.map_entry = try flag(try f.bytes(), 7),
            8 => try oneofs.append(self.arena, try firstString(try f.bytes())),
            else => {},
        };
        message.fields = fields.items;
        message.oneofs = oneofs.items;
        try self.putMessage(message);
    }

    pub fn putMessage(self: *Schema, new: Message) DecodeError!void {
        const message = try self.arena.create(Message);
        message.* = new;
        message.known = .of(new.name);
        // Reading and writing these rely on the usual fields being there.
        if (message.known == .wrapper and message.byNumber(1) == null) return error.InvalidProtobuf;
        if (message.map_entry and (message.byNumber(1) == null or message.byNumber(2) == null))
            return error.InvalidProtobuf;
        try self.messages.put(self.arena, new.name, message);
    }

    fn readField(self: *Schema, bytes: []const u8) DecodeError!Field {
        var field: Field = .{};
        var it: WireReader = .init(bytes);
        while (try it.next()) |f| switch (f.number) {
            1 => field.name = try f.bytes(),
            3 => field.number = std.math.cast(u32, try f.int()) orelse return error.InvalidProtobuf,
            4 => field.repeated = try f.int() == 3,
            5 => {
                const n = std.math.cast(u8, try f.int()) orelse return error.InvalidProtobuf;
                field.type = std.enums.fromInt(Type, n) orelse return error.InvalidProtobuf;
            },
            6 => field.type_name = typeName(try f.bytes()),
            9 => field.oneof = std.math.cast(usize, try f.int()) orelse return error.InvalidProtobuf,
            10 => field.json_name = try f.bytes(),
            17 => field.optional = try f.int() != 0,
            else => {},
        };
        if (field.json_name.len == 0) field.json_name = try camel(self.arena, field.name);
        // An optional field is declared as a oneof of its own.
        if (field.optional) field.oneof = null;
        return field;
    }

    fn addEnum(self: *Schema, scope: []const u8, bytes: []const u8) DecodeError!void {
        var values: std.ArrayList(EnumValue) = .empty;
        var it: WireReader = .init(bytes);
        while (try it.next()) |f| if (f.number == 2) {
            var value: EnumValue = .{};
            var inner: WireReader = .init(try f.bytes());
            while (try inner.next()) |v| switch (v.number) {
                1 => value.name = try v.bytes(),
                2 => value.number = @bitCast(@as(u32, @truncate(try v.int()))),
                else => {},
            };
            try values.append(self.arena, value);
        };
        const result = try self.arena.create(Enum);
        result.* = .{ .name = try self.qualified(scope, bytes), .values = values.items };
        try self.enums.put(self.arena, result.name, result);
    }

    fn addService(self: *Schema, package: []const u8, bytes: []const u8) DecodeError!void {
        var methods: std.ArrayList(Method) = .empty;
        var it: WireReader = .init(bytes);
        while (try it.next()) |f| if (f.number == 2) {
            var method: Method = .{};
            var inner: WireReader = .init(try f.bytes());
            while (try inner.next()) |v| switch (v.number) {
                1 => method.name = try v.bytes(),
                2 => method.input = typeName(try v.bytes()),
                3 => method.output = typeName(try v.bytes()),
                5 => method.client_streaming = try v.int() != 0,
                6 => method.server_streaming = try v.int() != 0,
                else => {},
            };
            try methods.append(self.arena, method);
        };
        const result = try self.arena.create(Service);
        result.* = .{ .name = try self.qualified(package, bytes), .methods = methods.items };
        try self.services.put(self.arena, result.name, result);
    }

    // --- description --------------------------------------------------

    /// Writes a service the way a .proto file declares it.
    pub fn describeService(out: *std.Io.Writer, service: *const Service) std.Io.Writer.Error!void {
        try out.print("service {s} {{\n", .{service.name});
        for (service.methods) |m| try out.print("  rpc {s}({s}{s}) returns ({s}{s});\n", .{
            m.name,
            if (m.client_streaming) "stream " else "",
            m.input,
            if (m.server_streaming) "stream " else "",
            m.output,
        });
        try out.writeAll("}\n");
    }

    /// Writes every type the service's methods use, except Google's own.
    pub fn describeTypes(self: *Schema, out: *std.Io.Writer, service: *const Service) !void {
        var queue: std.ArrayList([]const u8) = .empty;
        for (service.methods) |m| try queue.appendSlice(self.arena, &.{ m.input, m.output });
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var next: usize = 0;
        while (next < queue.items.len) : (next += 1) {
            const name = queue.items[next];
            if (std.mem.startsWith(u8, name, google)) continue;
            if ((try seen.getOrPut(self.arena, name)).found_existing) continue;
            if (self.enums.get(name)) |e| {
                try out.print("\nenum {s} {{\n", .{name});
                for (e.values) |v| try out.print("  {s} = {d};\n", .{ v.name, v.number });
                try out.writeAll("}\n");
            }
            const message = self.messages.get(name) orelse continue;
            try out.print("\nmessage {s} {{\n", .{name});
            var oneof: ?usize = null;
            for (message.fields) |f| {
                if (oneof != null and f.oneof != oneof) try out.writeAll("  }\n");
                if (f.oneof != null and f.oneof != oneof)
                    try out.print("  oneof {s} {{\n", .{if (f.oneof.? < message.oneofs.len) message.oneofs[f.oneof.?] else "?"});
                oneof = f.oneof;
                try out.writeAll(if (oneof != null) "    " else "  ");
                if (self.mapEntry(&f)) |entry| {
                    const value = &entry.fields[entry.byNumber(2).?];
                    try out.print("map<{s}, {s}>", .{ @tagName(entry.fields[entry.byNumber(1).?].type), typeText(value) });
                    if (value.type_name.len > 0) try queue.append(self.arena, value.type_name);
                } else {
                    try out.writeAll(if (f.repeated) "repeated " else if (f.optional) "optional " else "");
                    try out.writeAll(typeText(&f));
                    if (f.type_name.len > 0) try queue.append(self.arena, f.type_name);
                }
                try out.print(" {s} = {d};\n", .{ f.name, f.number });
            }
            try out.writeAll(if (oneof != null) "  }\n}\n" else "}\n");
        }
    }

    fn typeText(field: *const Field) []const u8 {
        return if (field.type_name.len > 0) field.type_name else @tagName(field.type);
    }

    fn mapEntry(self: *const Schema, field: *const Field) ?*const Message {
        if (!field.repeated or field.type != .message) return null;
        const message = self.messages.get(field.type_name) orelse return null;
        return if (message.map_entry) message else null;
    }

    // --- binary to JSON -------------------------------------------------

    pub const JsonError = DecodeError || std.Io.Writer.Error;

    pub fn toJson(self: *const Schema, arena: Allocator, type_name: []const u8, bytes: []const u8, out: *Stringify) JsonError!void {
        const message = self.messages.get(type_name) orelse return error.InvalidProtobuf;
        try self.writeMessage(arena, message, bytes, out, 0);
    }

    fn writeMessage(self: *const Schema, arena: Allocator, message: *const Message, bytes: []const u8, out: *Stringify, depth: usize) JsonError!void {
        if (depth > max_depth) return error.InvalidProtobuf;
        if (message.known != .none and try self.writeKnown(arena, message, bytes, out, depth)) return;
        try out.beginObject();
        try self.writeFields(arena, message, bytes, out, depth);
        try out.endObject();
    }

    fn writeFields(self: *const Schema, arena: Allocator, message: *const Message, bytes: []const u8, out: *Stringify, depth: usize) JsonError!void {
        // A repeated field may be spread over the message, so gather first.
        const found = try arena.alloc(std.ArrayList(WireField), message.fields.len);
        @memset(found, .empty);
        var it: WireReader = .init(bytes);
        while (try it.next()) |wire| {
            const i = message.byNumber(wire.number) orelse continue;
            const field = &message.fields[i];
            if (wire.value == .group) continue;
            if (field.repeated and wire.value == .bytes and field.type.wireType() != 2) {
                try unpack(arena, field, wire.value.bytes, &found[i]);
                continue;
            }
            // The last value counts, except that pieces of a message add up.
            if (!field.repeated and field.type != .message) found[i].clearRetainingCapacity();
            try found[i].append(arena, wire);
        }
        for (message.fields, found) |*field, values| {
            if (values.items.len == 0) continue;
            try out.objectField(field.json_name);
            if (self.mapEntry(field)) |entry| {
                try self.writeMap(arena, entry, values.items, out, depth);
            } else if (field.repeated) {
                try out.beginArray();
                for (values.items) |wire| try self.writeValue(arena, field, wire, out, depth);
                try out.endArray();
            } else if (values.items.len == 1) {
                try self.writeValue(arena, field, values.items[0], out, depth);
            } else {
                var joined: Out = .empty;
                for (values.items) |piece| try joined.appendSlice(arena, try piece.bytes());
                try self.writeValue(arena, field, .{ .number = field.number, .value = .{ .bytes = joined.items } }, out, depth);
            }
        }
    }

    fn unpack(arena: Allocator, field: *const Field, bytes: []const u8, found: *std.ArrayList(WireField)) DecodeError!void {
        var it: WireReader = .init(bytes);
        while (it.at < bytes.len) try found.append(arena, .{ .number = field.number, .value = switch (field.type.wireType()) {
            1 => .{ .fixed64 = std.mem.readInt(u64, (try it.take(8))[0..8], .little) },
            5 => .{ .fixed32 = std.mem.readInt(u32, (try it.take(4))[0..4], .little) },
            else => .{ .varint = try it.varint() },
        } });
    }

    fn writeMap(self: *const Schema, arena: Allocator, entry: *const Message, items: []const WireField, out: *Stringify, depth: usize) JsonError!void {
        const key_field = &entry.fields[entry.byNumber(1).?];
        const value_field = &entry.fields[entry.byNumber(2).?];
        try out.beginObject();
        for (items) |item| {
            // Parts that are left out have their default value.
            var key: WireField = zero(key_field);
            var value: WireField = zero(value_field);
            var it: WireReader = .init(try item.bytes());
            while (try it.next()) |wire| switch (wire.number) {
                1 => key = wire,
                2 => value = wire,
                else => {},
            };
            var text: std.Io.Writer.Allocating = .init(arena);
            var plain: Stringify = .{ .writer = &text.writer };
            try self.writeValue(arena, key_field, key, &plain, depth);
            // Numbers and booleans become strings too.
            const name = text.written();
            if (name.len > 0 and name[0] == '"')
                try out.objectFieldRaw(name)
            else
                try out.objectField(name);
            try self.writeValue(arena, value_field, value, out, depth);
        }
        try out.endObject();
    }

    fn zero(field: *const Field) WireField {
        return .{ .number = field.number, .value = switch (field.type.wireType()) {
            1 => .{ .fixed64 = 0 },
            2 => .{ .bytes = "" },
            5 => .{ .fixed32 = 0 },
            else => .{ .varint = 0 },
        } };
    }

    fn writeValue(self: *const Schema, arena: Allocator, field: *const Field, wire: WireField, out: *Stringify, depth: usize) JsonError!void {
        switch (field.type) {
            .message => {
                const message = self.messages.get(field.type_name) orelse return error.InvalidProtobuf;
                try self.writeMessage(arena, message, try wire.bytes(), out, depth + 1);
            },
            .string => try writeText(arena, try wire.bytes(), out),
            .bytes => try writeBase64(arena, try wire.bytes(), out),
            .bool => try out.write(try wire.int() != 0),
            // JSON numbers lose precision past 2^53, so these are strings.
            .int64 => try out.print("\"{d}\"", .{@as(i64, @bitCast(try wire.int()))}),
            .uint64 => try out.print("\"{d}\"", .{try wire.int()}),
            .sint64 => try out.print("\"{d}\"", .{unzigzag(try wire.int())}),
            .int32 => try out.write(@as(i32, @bitCast(@as(u32, @truncate(try wire.int()))))),
            .uint32 => try out.write(@as(u32, @truncate(try wire.int()))),
            .sint32 => try out.write(@as(i32, @truncate(unzigzag(try wire.int())))),
            .@"enum" => {
                const number: i32 = @bitCast(@as(u32, @truncate(try wire.int())));
                if (std.mem.eql(u8, field.type_name, google ++ "NullValue")) return out.write(null);
                if (self.enums.get(field.type_name)) |e| for (e.values) |v| {
                    if (v.number == number) return writeText(arena, v.name, out);
                };
                try out.write(number);
            },
            .double, .fixed64, .sfixed64 => {
                if (wire.value != .fixed64) return error.InvalidProtobuf;
                const bits = wire.value.fixed64;
                switch (field.type) {
                    .double => try writeFloat(@as(f64, @bitCast(bits)), out),
                    .fixed64 => try out.print("\"{d}\"", .{bits}),
                    else => try out.print("\"{d}\"", .{@as(i64, @bitCast(bits))}),
                }
            },
            .float, .fixed32, .sfixed32 => {
                if (wire.value != .fixed32) return error.InvalidProtobuf;
                const bits = wire.value.fixed32;
                switch (field.type) {
                    .float => try writeFloat(@as(f32, @bitCast(bits)), out),
                    .fixed32 => try out.write(bits),
                    else => try out.write(@as(i32, @bitCast(bits))),
                }
            },
            .group => return error.InvalidProtobuf,
        }
    }

    /// Returns false to show the plain fields, for values with no JSON form.
    fn writeKnown(self: *const Schema, arena: Allocator, message: *const Message, bytes: []const u8, out: *Stringify, depth: usize) JsonError!bool {
        switch (message.known) {
            .none => return false,
            .timestamp, .duration => {
                const t = try readTime(bytes);
                var buf: [64]u8 = undefined;
                const text = (if (message.known == .timestamp) formatTimestamp(&buf, t) else formatDuration(&buf, t)) orelse return false;
                try out.write(text);
            },
            .wrapper => {
                const field = &message.fields[message.byNumber(1).?];
                var value = zero(field);
                var it: WireReader = .init(bytes);
                while (try it.next()) |wire| if (wire.number == 1) {
                    value = wire;
                };
                try self.writeValue(arena, field, value, out, depth);
            },
            .@"struct" => {
                // Its only field is a map, so show that instead.
                const i = message.byNumber(1) orelse return false;
                const entry = self.mapEntry(&message.fields[i]) orelse return false;
                try self.writeMap(arena, entry, try gather(arena, bytes), out, depth);
            },
            .list_value => {
                const i = message.byNumber(1) orelse return false;
                try out.beginArray();
                for (try gather(arena, bytes)) |wire| try self.writeValue(arena, &message.fields[i], wire, out, depth);
                try out.endArray();
            },
            .value => {
                var last: ?WireField = null;
                var it: WireReader = .init(bytes);
                while (try it.next()) |wire| if (message.byNumber(wire.number) != null) {
                    last = wire;
                };
                const wire = last orelse {
                    try out.write(null);
                    return true;
                };
                try self.writeValue(arena, &message.fields[message.byNumber(wire.number).?], wire, out, depth);
            },
            .field_mask => {
                var paths: std.ArrayList(u8) = .empty;
                for (try gather(arena, bytes)) |wire| {
                    if (paths.items.len > 0) try paths.append(arena, ',');
                    try paths.appendSlice(arena, try camel(arena, try wire.bytes()));
                }
                try writeText(arena, paths.items, out);
            },
            .any => {
                var url: []const u8 = "";
                var content: []const u8 = "";
                var it: WireReader = .init(bytes);
                while (try it.next()) |wire| switch (wire.number) {
                    1 => url = try wire.bytes(),
                    2 => content = try wire.bytes(),
                    else => {},
                };
                try out.beginObject();
                try out.objectField("@type");
                try writeText(arena, url, out);
                if (self.messages.get(anyType(url))) |inner| {
                    if (inner.known == .none) {
                        if (depth >= max_depth) return error.InvalidProtobuf;
                        try self.writeFields(arena, inner, content, out, depth + 1);
                    } else {
                        try out.objectField("value");
                        try self.writeMessage(arena, inner, content, out, depth + 1);
                    }
                } else {
                    try out.objectField("value");
                    try writeBase64(arena, content, out);
                }
                try out.endObject();
            },
        }
        return true;
    }

    fn gather(arena: Allocator, bytes: []const u8) DecodeError![]const WireField {
        var items: std.ArrayList(WireField) = .empty;
        var it: WireReader = .init(bytes);
        while (try it.next()) |wire| if (wire.number == 1) try items.append(arena, wire);
        return items.items;
    }
};

/// Converts JSON to the binary form. After `error.InvalidMessage`, `detail`
/// says what is wrong.
pub const Encoder = struct {
    schema: *const Schema,
    arena: Allocator,
    detail: []const u8 = "",

    pub const Error = error{ InvalidMessage, OutOfMemory };

    pub fn encode(self: *Encoder, type_name: []const u8, value: Value) Error![]const u8 {
        const message = self.schema.messages.get(type_name) orelse
            return self.fail("The server did not describe {s}.", .{type_name});
        var out: Out = .empty;
        try self.message_(message, value, &out, 0);
        return out.items;
    }

    fn fail(self: *Encoder, comptime fmt: []const u8, args: anytype) Error {
        self.detail = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.InvalidMessage;
    }

    fn message_(self: *Encoder, message: *const Message, value: Value, out: *Out, depth: usize) Error!void {
        if (depth > max_depth) return self.fail("The message is nested too deeply.", .{});
        if (message.known != .none) return self.known(message, value, out, depth);
        if (value != .object) return self.fail("{s} needs a JSON object.", .{message.name});
        try self.fields(message, value.object, out, depth);
    }

    fn fields(self: *Encoder, message: *const Message, object: std.json.ObjectMap, out: *Out, depth: usize) Error!void {
        var it = object.iterator();
        while (it.next()) |item| {
            const name = item.key_ptr.*;
            const value = item.value_ptr.*;
            const f = message.byName(name) orelse {
                if (std.mem.eql(u8, name, "@type")) continue;
                return self.fail("{s} has no field \"{s}\".", .{ message.name, name });
            };
            if (value == .null and !std.mem.eql(u8, f.type_name, google ++ "Value")) continue;
            if (self.schema.mapEntry(f)) |entry| {
                try self.map(message, f, entry, value, out, depth);
            } else if (f.repeated) {
                if (value != .array) return self.fail("{s}.{s} needs a list.", .{ message.name, f.name });
                // Readers must accept lists that are not packed.
                for (value.array.items) |v| try self.field(message, f, v, out, depth);
            } else try self.field(message, f, value, out, depth);
        }
    }

    fn map(self: *Encoder, message: *const Message, f: *const Field, entry: *const Message, value: Value, out: *Out, depth: usize) Error!void {
        if (value != .object) return self.fail("{s}.{s} needs a JSON object.", .{ message.name, f.name });
        var it = value.object.iterator();
        while (it.next()) |item| {
            const key = item.key_ptr.*;
            const key_field = &entry.fields[entry.byNumber(1).?];
            var bytes: Out = .empty;
            try self.field(message, key_field, if (key_field.type == .bool)
                if (std.mem.eql(u8, key, "true")) .{ .bool = true } else if (std.mem.eql(u8, key, "false")) .{ .bool = false } else .{ .string = key }
            else
                .{ .string = key }, &bytes, depth);
            try self.field(message, &entry.fields[entry.byNumber(2).?], item.value_ptr.*, &bytes, depth);
            try putBytes(self.arena, out, f.number, bytes.items);
        }
    }

    fn field(self: *Encoder, message: *const Message, f: *const Field, value: Value, out: *Out, depth: usize) Error!void {
        const arena = self.arena;
        switch (f.type) {
            .message => {
                const inner = self.schema.messages.get(f.type_name) orelse
                    return self.fail("The server did not describe {s}.", .{f.type_name});
                var bytes: Out = .empty;
                try self.message_(inner, value, &bytes, depth + 1);
                return putBytes(arena, out, f.number, bytes.items);
            },
            .string => {
                if (value != .string) return self.wrong(message, f, "a string");
                return putBytes(arena, out, f.number, value.string);
            },
            .bytes => {
                if (value != .string) return self.wrong(message, f, "a base64 string");
                const bytes = decodeBase64(arena, value.string) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    else => return self.wrong(message, f, "a base64 string"),
                };
                return putBytes(arena, out, f.number, bytes);
            },
            .bool => {
                if (value != .bool) return self.wrong(message, f, "true or false");
                return putInt(arena, out, f.number, @intFromBool(value.bool));
            },
            .@"enum" => {
                if (value == .string) {
                    if (self.schema.enums.get(f.type_name)) |e| for (e.values) |v| {
                        if (std.mem.eql(u8, v.name, value.string))
                            return putInt(arena, out, f.number, @bitCast(@as(i64, v.number)));
                    };
                    return self.fail("{s} has no value \"{s}\".", .{ f.type_name, value.string });
                }
                const n = whole(i32, value) orelse return self.wrong(message, f, "the name of a value");
                return putInt(arena, out, f.number, @bitCast(@as(i64, n)));
            },
            .double, .float => {
                const text = numberText(value) orelse return self.wrong(message, f, "a number");
                const n = std.fmt.parseFloat(f64, text) catch return self.wrong(message, f, "a number");
                try putTag(arena, out, f.number, f.type.wireType());
                if (f.type == .double) return putFixed(u64, arena, out, @bitCast(n));
                return putFixed(u32, arena, out, @bitCast(@as(f32, @floatCast(n))));
            },
            .group => return self.fail("{s}.{s} is a group, which is not supported.", .{ message.name, f.name }),
            .int64, .sint64, .sfixed64 => {
                const n = whole(i64, value) orelse return self.wrong(message, f, "a whole number that fits in 64 bits");
                try self.integer(f, n, out);
            },
            .uint64, .fixed64 => {
                const n = whole(u64, value) orelse return self.wrong(message, f, "a whole number from 0 that fits in 64 bits");
                try self.integer(f, @bitCast(n), out);
            },
            .int32, .sint32, .sfixed32 => {
                const n = whole(i32, value) orelse return self.wrong(message, f, "a whole number that fits in 32 bits");
                try self.integer(f, n, out);
            },
            .uint32, .fixed32 => {
                const n = whole(u32, value) orelse return self.wrong(message, f, "a whole number from 0 that fits in 32 bits");
                try self.integer(f, n, out);
            },
        }
    }

    fn integer(self: *Encoder, f: *const Field, value: i64, out: *Out) Error!void {
        const bits: u64 = @bitCast(value);
        try putTag(self.arena, out, f.number, f.type.wireType());
        switch (f.type) {
            .fixed64, .sfixed64 => try putFixed(u64, self.arena, out, bits),
            .fixed32, .sfixed32 => try putFixed(u32, self.arena, out, @truncate(bits)),
            .sint32, .sint64 => try putVarint(self.arena, out, bits << 1 ^ @as(u64, @bitCast(value >> 63))),
            else => try putVarint(self.arena, out, bits),
        }
    }

    fn wrong(self: *Encoder, message: *const Message, f: *const Field, needs: []const u8) Error {
        return self.fail("{s}.{s} needs {s}.", .{ message.name, f.name, needs });
    }

    fn known(self: *Encoder, message: *const Message, value: Value, out: *Out, depth: usize) Error!void {
        const arena = self.arena;
        switch (message.known) {
            .none => unreachable,
            .timestamp, .duration => {
                const is_timestamp = message.known == .timestamp;
                const parsed = if (value != .string) null else if (is_timestamp) parseTimestamp(value.string) else parseDuration(value.string);
                const t = parsed orelse return self.fail("{s} needs a string like \"{s}\".", .{
                    message.name, if (is_timestamp) "2026-01-31T12:00:00Z" else "1.5s",
                });
                try putInt(arena, out, 1, @bitCast(t.seconds));
                try putInt(arena, out, 2, @bitCast(@as(i64, t.nanos)));
            },
            .wrapper => try self.field(message, &message.fields[message.byNumber(1).?], value, out, depth),
            .@"struct" => {
                if (value != .object) return self.fail("{s} needs a JSON object.", .{message.name});
                var it = value.object.iterator();
                while (it.next()) |item| {
                    var bytes: Out = .empty;
                    try putBytes(arena, &bytes, 1, item.key_ptr.*);
                    try self.json(2, item.value_ptr.*, &bytes, depth);
                    try putBytes(arena, out, 1, bytes.items);
                }
            },
            .list_value => {
                if (value != .array) return self.fail("{s} needs a list.", .{message.name});
                for (value.array.items) |item| try self.json(1, item, out, depth);
            },
            .value => try self.jsonValue(value, out, depth),
            .field_mask => {
                if (value != .string) return self.fail("{s} needs a string like \"name,address.city\".", .{message.name});
                var it = std.mem.tokenizeAny(u8, value.string, ", ");
                while (it.next()) |path| try putBytes(arena, out, 1, try snake(arena, path));
            },
            .any => {
                const url = if (value == .object) value.object.get("@type") orelse .null else .null;
                if (url != .string) return self.fail("{s} needs an object with an \"@type\".", .{message.name});
                const inner = self.schema.messages.get(anyType(url.string)) orelse
                    return self.fail("The server did not describe {s}.", .{url.string});
                var bytes: Out = .empty;
                if (inner.known == .none) {
                    if (depth >= max_depth) return self.fail("The message is nested too deeply.", .{});
                    try self.fields(inner, value.object, &bytes, depth + 1);
                } else try self.message_(inner, value.object.get("value") orelse .null, &bytes, depth + 1);
                try putBytes(arena, out, 1, url.string);
                try putBytes(arena, out, 2, bytes.items);
            },
        }
    }

    /// Any JSON, as a `google.protobuf.Value` in the given field.
    fn json(self: *Encoder, field_number: u32, value: Value, out: *Out, depth: usize) Error!void {
        if (depth > max_depth) return self.fail("The message is nested too deeply.", .{});
        var bytes: Out = .empty;
        try self.jsonValue(value, &bytes, depth);
        try putBytes(self.arena, out, field_number, bytes.items);
    }

    fn jsonValue(self: *Encoder, value: Value, out: *Out, depth: usize) Error!void {
        const arena = self.arena;
        switch (value) {
            .null => try putInt(arena, out, 1, 0),
            .bool => |b| try putInt(arena, out, 4, @intFromBool(b)),
            .string => |s| try putBytes(arena, out, 3, s),
            .integer, .float, .number_string => {
                const n = std.fmt.parseFloat(f64, value.number_string) catch 0;
                try putTag(arena, out, 2, 1);
                try putFixed(u64, arena, out, @bitCast(n));
            },
            .object => |object| {
                var inner: Out = .empty;
                var it = object.iterator();
                while (it.next()) |item| {
                    var entry: Out = .empty;
                    try putBytes(arena, &entry, 1, item.key_ptr.*);
                    try self.json(2, item.value_ptr.*, &entry, depth + 2);
                    try putBytes(arena, &inner, 1, entry.items);
                }
                try putBytes(arena, out, 5, inner.items);
            },
            .array => |array| {
                var inner: Out = .empty;
                for (array.items) |item| try self.json(1, item, &inner, depth + 2);
                try putBytes(arena, out, 6, inner.items);
            },
        }
    }
};

/// Parses JSON without touching the numbers, so 64-bit ones stay exact.
pub fn parseJson(arena: Allocator, text: []const u8) error{ InvalidJson, OutOfMemory }!Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => error.InvalidJson,
    };
}

fn putFixed(comptime T: type, arena: Allocator, out: *Out, value: T) Allocator.Error!void {
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(T, value)));
}

fn numberText(value: Value) ?[]const u8 {
    return switch (value) {
        .number_string, .string => |s| s,
        else => null,
    };
}

fn whole(comptime T: type, value: Value) ?T {
    const text = numberText(value) orelse return null;
    if (std.fmt.parseInt(T, text, 10)) |n| return n else |_| {}
    // 1e3 and 1.0 are whole numbers too.
    const f = std.fmt.parseFloat(f64, text) catch return null;
    if (@trunc(f) != f or @abs(f) > 1 << 53) return null;
    return std.math.cast(T, @as(i64, @intFromFloat(f)));
}

fn unzigzag(n: u64) i64 {
    return @bitCast(n >> 1 ^ (0 -% (n & 1)));
}

fn typeName(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, ".")) name[1..] else name;
}

/// `type.googleapis.com/pkg.Type` names `pkg.Type`.
fn anyType(url: []const u8) []const u8 {
    return url[if (std.mem.lastIndexOfScalar(u8, url, '/')) |slash| slash + 1 else 0..];
}

fn firstString(bytes: []const u8) DecodeError![]const u8 {
    var it: WireReader = .init(bytes);
    while (try it.next()) |f| if (f.number == 1) return f.bytes();
    return "";
}

fn flag(bytes: []const u8, field_number: u32) DecodeError!bool {
    var it: WireReader = .init(bytes);
    while (try it.next()) |f| if (f.number == field_number) return try f.int() != 0;
    return false;
}

pub fn camel(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: Out = .empty;
    var upper = false;
    for (name) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try out.append(arena, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return out.items;
}

fn snake(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: Out = .empty;
    for (name) |c| {
        if (std.ascii.isUpper(c)) try out.append(arena, '_');
        try out.append(arena, std.ascii.toLower(c));
    }
    return out.items;
}

fn writeText(arena: Allocator, text: []const u8, out: *Stringify) Schema.JsonError!void {
    // Invalid UTF-8 would come out as a list of numbers.
    if (std.unicode.utf8ValidateSlice(text)) return out.write(text);
    try out.write(try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(text)}));
}

fn writeBase64(arena: Allocator, bytes: []const u8, out: *Stringify) Schema.JsonError!void {
    const encoder = std.base64.standard.Encoder;
    const text = try arena.alloc(u8, encoder.calcSize(bytes.len));
    try out.write(encoder.encode(text, bytes));
}

/// Accepts the standard and the URL-safe alphabet, with or without padding.
fn decodeBase64(arena: Allocator, text: []const u8) ![]const u8 {
    const plain = try arena.dupe(u8, std.mem.trimEnd(u8, text, "="));
    for (plain) |*c| c.* = switch (c.*) {
        '-' => '+',
        '_' => '/',
        else => |same| same,
    };
    const decoder = std.base64.standard_no_pad.Decoder;
    const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(plain));
    try decoder.decode(bytes, plain);
    return bytes;
}

fn writeFloat(value: anytype, out: *Stringify) std.Io.Writer.Error!void {
    if (std.math.isNan(value)) return out.write("NaN");
    if (std.math.isInf(value)) return out.write(if (value > 0) "Infinity" else "-Infinity");
    const size = @abs(value);
    if (size != 0 and (size < 1e-5 or size >= 1e16)) return out.print("{e}", .{value});
    try out.print("{d}", .{value});
}

const Time = struct { seconds: i64 = 0, nanos: i32 = 0 };

fn readTime(bytes: []const u8) DecodeError!Time {
    var t: Time = .{};
    var it: WireReader = .init(bytes);
    while (try it.next()) |wire| switch (wire.number) {
        1 => t.seconds = @bitCast(try wire.int()),
        2 => t.nanos = @bitCast(@as(u32, @truncate(try wire.int()))),
        else => {},
    };
    return t;
}

const first_second = -62_135_596_800; // 0001-01-01
const last_second = 253_402_300_799; // 9999-12-31

fn formatTimestamp(buf: []u8, t: Time) ?[]const u8 {
    if (t.seconds < first_second or t.seconds > last_second or t.nanos < 0 or t.nanos >= std.time.ns_per_s) return null;
    // Years start in March here, so that a leap day comes last.
    const days = @divFloor(t.seconds, 86_400) + 719_468;
    const second: u64 = @intCast(@mod(t.seconds, 86_400));
    const era = @divFloor(days, 146_097);
    const doe = days - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day: u64 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const month: u64 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year: u64 = @intCast(yoe + era * 400 + @intFromBool(month <= 2));
    var fraction: [12]u8 = undefined;
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{s}Z", .{
        year, month, day, second / 3600, second / 60 % 60, second % 60, formatNanos(&fraction, @intCast(t.nanos)),
    }) catch null;
}

fn formatDuration(buf: []u8, t: Time) ?[]const u8 {
    if (@abs(t.nanos) >= std.time.ns_per_s) return null;
    const negative = t.seconds < 0 or t.nanos < 0;
    if (negative and (t.seconds > 0 or t.nanos > 0)) return null;
    var fraction: [12]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}{d}{s}s", .{
        if (negative) "-" else "", @abs(t.seconds), formatNanos(&fraction, @abs(t.nanos)),
    }) catch null;
}

/// Empty, or a point and as many digits as it takes.
fn formatNanos(buf: *[12]u8, nanos: u32) []const u8 {
    if (nanos == 0) return "";
    return std.mem.trimEnd(u8, std.fmt.bufPrint(buf, ".{d:0>9}", .{nanos}) catch unreachable, "0");
}

/// RFC 3339, such as `2026-01-31T12:00:00.5+01:00`.
fn parseTimestamp(text: []const u8) ?Time {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or std.ascii.toUpper(text[10]) != 'T' or
        text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (year < 1 or month < 1 or month > 12 or day < 1 or hour > 23 or minute > 59 or second > 59) return null;
    const month_days = std.time.epoch.getDaysInMonth(@intCast(year), @enumFromInt(month));
    if (day > month_days) return null;

    var rest = text[19..];
    var nanos: i32 = 0;
    if (rest[0] == '.') {
        const end = std.mem.indexOfNonePos(u8, rest, 1, "0123456789") orelse return null;
        nanos = parseNanos(rest[1..end]) orelse return null;
        rest = rest[end..];
    }
    var offset: i64 = 0;
    if (!std.ascii.eqlIgnoreCase(rest, "Z")) {
        if (rest.len != 6 or rest[3] != ':' or (rest[0] != '+' and rest[0] != '-')) return null;
        const h = digits(rest[1..3]) orelse return null;
        const m = digits(rest[4..6]) orelse return null;
        if (h > 23 or m > 59) return null;
        offset = (h * 60 + m) * 60;
        if (rest[0] == '-') offset = -offset;
    }

    const y = year - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    const days = era * 146_097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719_468;
    const seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset;
    if (seconds < first_second or seconds > last_second) return null;
    return .{ .seconds = seconds, .nanos = nanos };
}

fn parseDuration(text: []const u8) ?Time {
    if (!std.mem.endsWith(u8, text, "s")) return null;
    const negative = std.mem.startsWith(u8, text, "-");
    const body = text[@intFromBool(negative) .. text.len - 1];
    const point = std.mem.indexOfScalar(u8, body, '.');
    const seconds = digits(body[0 .. point orelse body.len]) orelse return null;
    const nanos = if (point) |p| parseNanos(body[p + 1 ..]) orelse return null else 0;
    return if (negative) .{ .seconds = -seconds, .nanos = -nanos } else .{ .seconds = seconds, .nanos = nanos };
}

fn parseNanos(text: []const u8) ?i32 {
    if (text.len > 9) return null;
    var value = digits(text) orelse return null;
    for (text.len..9) |_| value *= 10;
    return @intCast(value);
}

fn digits(text: []const u8) ?i64 {
    if (text.len == 0 or text.len > 12) return null;
    var value: i64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

const testing = std.testing;

/// Builds descriptors by hand, as a server would send them.
pub const TestFile = struct {
    arena: Allocator,
    out: Out = .empty,

    pub fn init(arena: Allocator, name: []const u8, package: []const u8) !TestFile {
        var self: TestFile = .{ .arena = arena };
        try putBytes(arena, &self.out, 1, name);
        try putBytes(arena, &self.out, 2, package);
        return self;
    }

    pub fn message(self: *TestFile, name: []const u8, fields: []const Field, nested: []const []const u8) !void {
        try putBytes(self.arena, &self.out, 4, try messageBytes(self.arena, name, fields, nested, false));
    }

    fn messageBytes(arena: Allocator, name: []const u8, fields: []const Field, nested: []const []const u8, is_map: bool) ![]const u8 {
        var out: Out = .empty;
        try putBytes(arena, &out, 1, name);
        for (fields) |f| {
            var bytes: Out = .empty;
            try putBytes(arena, &bytes, 1, f.name);
            try putInt(arena, &bytes, 3, f.number);
            try putInt(arena, &bytes, 4, if (f.repeated) 3 else 1);
            try putInt(arena, &bytes, 5, @intFromEnum(f.type));
            if (f.type_name.len > 0) try putBytes(arena, &bytes, 6, try std.fmt.allocPrint(arena, ".{s}", .{f.type_name}));
            if (f.oneof) |i| try putInt(arena, &bytes, 9, i);
            try putBytes(arena, &out, 2, bytes.items);
        }
        for (nested) |n| try putBytes(arena, &out, 3, n);
        if (is_map) try putBytes(arena, &out, 7, "\x38\x01");
        try putBytes(arena, &out, 8, "\x0a\x06choice");
        return out.items;
    }

    pub fn service(self: *TestFile, name: []const u8, methods: []const Method) !void {
        var out: Out = .empty;
        try putBytes(self.arena, &out, 1, name);
        for (methods) |m| {
            var bytes: Out = .empty;
            try putBytes(self.arena, &bytes, 1, m.name);
            try putBytes(self.arena, &bytes, 2, m.input);
            try putBytes(self.arena, &bytes, 3, m.output);
            try putInt(self.arena, &bytes, 5, @intFromBool(m.client_streaming));
            try putInt(self.arena, &bytes, 6, @intFromBool(m.server_streaming));
            try putBytes(self.arena, &out, 2, bytes.items);
        }
        try putBytes(self.arena, &self.out, 6, out.items);
    }
};

fn testSchema(arena: Allocator) !Schema {
    var schema: Schema = .{ .arena = arena };
    var wkt: TestFile = try .init(arena, "google.proto", "google.protobuf");
    const time = [_]Field{ .{ .name = "seconds", .number = 1, .type = .int64 }, .{ .name = "nanos", .number = 2, .type = .int32 } };
    try wkt.message("Timestamp", &time, &.{});
    try wkt.message("Duration", &time, &.{});
    try wkt.message("Int64Value", &.{.{ .name = "value", .number = 1, .type = .int64 }}, &.{});
    try wkt.message("FieldMask", &.{.{ .name = "paths", .number = 1, .type = .string, .repeated = true }}, &.{});
    try wkt.message("Any", &.{ .{ .name = "type_url", .number = 1, .type = .string }, .{ .name = "value", .number = 2, .type = .bytes } }, &.{});
    try wkt.message("Struct", &.{.{ .name = "fields", .number = 1, .type = .message, .repeated = true, .type_name = "google.protobuf.Struct.FieldsEntry" }}, &.{
        try TestFile.messageBytes(arena, "FieldsEntry", &.{
            .{ .name = "key", .number = 1, .type = .string },
            .{ .name = "value", .number = 2, .type = .message, .type_name = "google.protobuf.Value" },
        }, &.{}, true),
    });
    try wkt.message("ListValue", &.{.{ .name = "values", .number = 1, .type = .message, .repeated = true, .type_name = "google.protobuf.Value" }}, &.{});
    try wkt.message("Value", &.{
        .{ .name = "null_value", .number = 1, .type = .@"enum", .type_name = "google.protobuf.NullValue" },
        .{ .name = "number_value", .number = 2, .type = .double },
        .{ .name = "string_value", .number = 3, .type = .string },
        .{ .name = "bool_value", .number = 4, .type = .bool },
        .{ .name = "struct_value", .number = 5, .type = .message, .type_name = "google.protobuf.Struct" },
        .{ .name = "list_value", .number = 6, .type = .message, .type_name = "google.protobuf.ListValue" },
    }, &.{});
    try schema.addFile(wkt.out.items);

    var file: TestFile = try .init(arena, "t.proto", "t");
    // enum Color { RED = 0; BLUE = -1; }
    try putBytes(arena, &file.out, 5, "\x0a\x05Color\x12\x07\x0a\x03RED\x10\x00\x12\x11\x0a\x04BLUE\x10\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01");
    try file.message("All", &.{
        .{ .name = "a_string", .number = 1, .type = .string },
        .{ .name = "i64", .number = 2, .type = .int64 },
        .{ .name = "u64", .number = 3, .type = .uint64 },
        .{ .name = "s64", .number = 4, .type = .sint64 },
        .{ .name = "f64", .number = 5, .type = .fixed64 },
        .{ .name = "sf64", .number = 6, .type = .sfixed64 },
        .{ .name = "i32", .number = 7, .type = .int32 },
        .{ .name = "u32", .number = 8, .type = .uint32 },
        .{ .name = "s32", .number = 9, .type = .sint32 },
        .{ .name = "f32", .number = 10, .type = .fixed32 },
        .{ .name = "sf32", .number = 11, .type = .sfixed32 },
        .{ .name = "d", .number = 12, .type = .double },
        .{ .name = "f", .number = 13, .type = .float },
        .{ .name = "b", .number = 14, .type = .bool },
        .{ .name = "raw", .number = 15, .type = .bytes },
        .{ .name = "color", .number = 16, .type = .@"enum", .type_name = "t.Color" },
        .{ .name = "child", .number = 17, .type = .message, .type_name = "t.All" },
        .{ .name = "nums", .number = 18, .type = .int32, .repeated = true },
        .{ .name = "by_id", .number = 19, .type = .message, .repeated = true, .type_name = "t.All.ByIdEntry" },
        .{ .name = "at", .number = 20, .type = .message, .type_name = "google.protobuf.Timestamp" },
        .{ .name = "took", .number = 21, .type = .message, .type_name = "google.protobuf.Duration" },
        .{ .name = "maybe", .number = 22, .type = .message, .type_name = "google.protobuf.Int64Value" },
        .{ .name = "mask", .number = 23, .type = .message, .type_name = "google.protobuf.FieldMask" },
        .{ .name = "any", .number = 24, .type = .message, .type_name = "google.protobuf.Any" },
        .{ .name = "json", .number = 25, .type = .message, .type_name = "google.protobuf.Struct" },
        .{ .name = "left", .number = 26, .type = .bool, .oneof = 0 },
        .{ .name = "right", .number = 27, .type = .bool, .oneof = 0 },
    }, &.{try TestFile.messageBytes(arena, "ByIdEntry", &.{
        .{ .name = "key", .number = 1, .type = .int32 },
        .{ .name = "value", .number = 2, .type = .string },
    }, &.{}, true)});
    try file.service("Svc", &.{.{ .name = "Do", .input = ".t.All", .output = ".t.All", .server_streaming = true }});
    try schema.addFile(file.out.items);
    return schema;
}

fn decodeTest(arena: Allocator, schema: *const Schema, bytes: []const u8) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    var out: Stringify = .{ .writer = &text.writer };
    try schema.toJson(arena, "t.All", bytes, &out);
    return text.written();
}

test "every kind of field survives the trip to binary and back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try testSchema(arena);
    for ([_][]const u8{
        "{}",
        \\{"aString":"é\n","i64":"-9223372036854775808","u64":"18446744073709551615","s64":"-9223372036854775808","f64":"7","sf64":"-7"}
        ,
        \\{"i32":-2147483648,"u32":4294967295,"s32":-3,"f32":4,"sf32":-5,"d":0.1,"f":0.1,"b":true,"raw":"+/8="}
        ,
        \\{"d":"NaN","f":"-Infinity","color":"BLUE","child":{"child":{"color":"RED"}},"nums":[1,-1,0]}
        ,
        \\{"byId":{"0":"","-7":"x"},"at":"2024-02-29T23:59:59.5Z","took":"-0.000000001s","maybe":"0","mask":"userName,a.b"}
        ,
        \\{"at":"0001-01-01T00:00:00Z","any":{"@type":"x.y/t.All","i32":1},"right":false}
        ,
        \\{"any":{"@type":"x/google.protobuf.Duration","value":"3s"},"json":{"a":[null,1,"s",true,{"b":{}},[]]}}
        ,
    }) |json| {
        var encoder: Encoder = .{ .schema = &schema, .arena = arena };
        const bytes = encoder.encode("t.All", try parseJson(arena, json)) catch |err| {
            std.debug.print("{s}\n", .{encoder.detail});
            return err;
        };
        try testing.expectEqualStrings(json, try decodeTest(arena, &schema, bytes));
    }
}

test "binary matches the protobuf documentation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try testSchema(arena);
    var encoder: Encoder = .{ .schema = &schema, .arena = arena };
    const bytes = try encoder.encode("t.All", try parseJson(arena,
        \\{"a_string":"testing","i32":150,"s32":-2,"f":1.5,"at":"1970-01-01T01:00:01+01:00"}
    ));
    try testing.expectEqualStrings("\x0a\x07testing" ++ "\x38\x96\x01" ++ "\x48\x03" ++ "\x6d\x00\x00\xc0\x3f" ++ "\xa2\x01\x04\x08\x01\x10\x00", bytes);
}

test "packed, split, repeated and unknown fields are read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try testSchema(arena);
    try testing.expectEqualStrings(
        \\{"i32":2,"child":{"i32":1,"b":true},"nums":[1,300,3]}
    , try decodeTest(arena, &schema, "\x92\x01\x03\x01\xac\x02" ++ // packed nums
        "\x8a\x01\x02\x38\x01" ++ "\x38\x01" ++ // child, i32
        "\xfa\x06\x01z" ++ "\xf3\x06\x08\x01\xf4\x06" ++ // unknown field and group
        "\x8a\x01\x02\x70\x01" ++ "\x38\x02" ++ // more of child, i32 again
        "\x90\x01\x03")); // one more number
}

test "mistakes in a message are explained" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try testSchema(arena);
    const cases = [_][2][]const u8{
        .{ "[]", "t.All needs a JSON object." },
        .{ "{\"nope\":1}", "t.All has no field \"nope\"." },
        .{ "{\"child\":{\"i32\":\"x\"}}", "t.All.i32 needs a whole number that fits in 32 bits." },
        .{ "{\"i32\":2147483648}", "t.All.i32 needs a whole number that fits in 32 bits." },
        .{ "{\"u64\":-1}", "t.All.u64 needs a whole number from 0 that fits in 64 bits." },
        .{ "{\"i32\":1.5}", "t.All.i32 needs a whole number that fits in 32 bits." },
        .{ "{\"aString\":1}", "t.All.a_string needs a string." },
        .{ "{\"raw\":\"*\"}", "t.All.raw needs a base64 string." },
        .{ "{\"color\":\"GREEN\"}", "t.Color has no value \"GREEN\"." },
        .{ "{\"nums\":1}", "t.All.nums needs a list." },
        .{ "{\"at\":\"2023-02-29T00:00:00Z\"}", "google.protobuf.Timestamp needs a string like \"2026-01-31T12:00:00Z\"." },
        .{ "{\"took\":\"1\"}", "google.protobuf.Duration needs a string like \"1.5s\"." },
        .{ "{\"child\":" ** 102 ++ "{}" ++ "}" ** 102, "The message is nested too deeply." },
    };
    for (cases) |case| {
        var encoder: Encoder = .{ .schema = &schema, .arena = arena };
        try testing.expectError(error.InvalidMessage, encoder.encode("t.All", try parseJson(arena, case[0])));
        try testing.expectEqualStrings(case[1], encoder.detail);
    }
}

test "a service is described like a .proto file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var schema = try testSchema(arena);
    var text: std.Io.Writer.Allocating = .init(arena);
    const service = schema.services.get("t.Svc").?;
    try Schema.describeService(&text.writer, service);
    try schema.describeTypes(&text.writer, service);
    const got = text.written();
    try testing.expect(std.mem.startsWith(u8, got, "service t.Svc {\n  rpc Do(t.All) returns (stream t.All);\n}\n\nmessage t.All {\n  string a_string = 1;\n"));
    try testing.expect(std.mem.indexOf(u8, got, "  map<int32, string> by_id = 19;\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  oneof choice {\n    bool left = 26;\n    bool right = 27;\n  }\n}\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\nenum t.Color {\n  RED = 0;\n  BLUE = -1;\n}\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "message google") == null);
}

test "random bytes do not crash the readers" {
    var schema_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer schema_arena.deinit();
    const schema = try testSchema(schema_arena.allocator());
    var encoder: Encoder = .{ .schema = &schema, .arena = schema_arena.allocator() };
    const good = try encoder.encode("t.All", try parseJson(schema_arena.allocator(),
        \\{"child":{"nums":[1,2]},"byId":{"1":"a"},"at":"2024-02-29T00:00:00Z","took":"1s","any":{"@type":"t.All","i32":1},"json":{"a":[1]}}
    ));
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..3000) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const bytes = try arena.allocator().dupe(u8, good);
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
        _ = decodeTest(arena.allocator(), &schema, bytes) catch {};
        var broken: Schema = .{ .arena = arena.allocator() };
        broken.addFile(bytes) catch {};
    }
}
