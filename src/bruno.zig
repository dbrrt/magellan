//! Reads a Bruno collection: a folder of `.bru` files, one per request.
//! What a request inherits from its folders is written into it, because
//! Magellan's collections are flat.

const std = @import("std");
const request = @import("request.zig");
const auth = @import("auth.zig");
const vars = @import("variables.zig");
const Auth = auth.Auth;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const max_file = 16 * 1024 * 1024;
/// Variables can refer to each other, also in circles.
const max_nesting = 8;

pub const Pair = struct {
    name: []const u8,
    value: []const u8,
    enabled: bool = true,
};

pub const Options = struct {
    /// The environment to take variables from. Without one, variables that
    /// differ between environments stay in the requests as `{{name}}`.
    environment: ?[]const u8 = null,
    /// These win over every variable in the collection.
    variables: []const Pair = &.{},
};

pub const Import = struct {
    name: []const u8,
    requests: []const request.Draft,
    /// What could not be carried over, one sentence each.
    notes: []const []const u8,
    /// Variables without a value. They are left in the text as `{{name}}`.
    missing: []const []const u8,
    /// For the variables that stayed. Empty if one environment was filled in.
    environments: []const Environment,
};

pub const Environment = struct { name: []const u8, variables: []const vars.Variable };

/// Everything returned lives in `arena`.
pub fn read(arena: Allocator, io: Io, path: []const u8, options: Options) !Import {
    var root = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer root.close(io);
    return readDir(arena, io, root, options);
}

fn readDir(arena: Allocator, io: Io, root: Io.Dir, options: Options) !Import {
    const Config = struct { name: []const u8 };
    const json = root.readFileAlloc(io, "bruno.json", arena, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => {
            root.access(io, "opencollection.yml", .{}) catch return error.NotBruno;
            return error.BrunoYaml;
        },
        else => return err,
    };
    const config = std.json.parseFromSliceLeaky(Config, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.NotBruno,
    };

    var reader: Reader = .{ .arena = arena, .io = io, .overrides = options.variables };
    const collection_level = try reader.level(root, "collection.bru", null);
    var environments: std.ArrayList(Environment) = .empty;
    if (root.openDir(io, "environments", .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        if (options.environment) |name| {
            reader.environment = reader.readEnvironment(dir, name) catch |err| switch (err) {
                error.FileNotFound => return error.NoSuchEnvironment,
                else => return err,
            };
        } else {
            const names = try reader.names(dir);
            const found = try arena.alloc([]const Pair, names.len);
            for (names, found) |name, *list| list.* = try reader.readEnvironment(dir, name);
            for (found) |list| for (list) |pair| {
                if (vars.isName(pair.name)) try reader.kept.put(arena, pair.name, {});
            };
            for (names, found) |name, list| try environments.append(arena, .{
                .name = try cleanName(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ config.name, name })),
                .variables = try reader.environmentVariables(&collection_level, name, list),
            });
        }
    } else |err| switch (err) {
        error.FileNotFound => if (options.environment != null) return error.NoSuchEnvironment,
        else => return err,
    }

    try reader.walk(root, "", &collection_level);
    return .{
        .name = try cleanName(arena, config.name),
        .requests = reader.requests.items,
        .notes = reader.notes.items,
        .missing = reader.missing.keys(),
        .environments = environments.items,
    };
}

/// Collection names are file names, which allow less than Bruno does.
fn cleanName(arena: Allocator, name: []const u8) ![]const u8 {
    const clean = try arena.dupe(u8, std.mem.trim(u8, name, " ."));
    for (clean) |*c| {
        if (c.* < 0x20 or c.* == 0x7f or std.mem.indexOfScalar(u8, "/\\:", c.*) != null) c.* = '-';
    }
    return clean;
}

/// What a folder, or the whole collection, hands down to its requests.
const Level = struct {
    parent: ?*const Level,
    blocks: []const Block,
    headers: []const Pair,
    variables: []const Pair,
    seq: f64,
};

const Reader = struct {
    arena: Allocator,
    io: Io,
    overrides: []const Pair,
    environment: []const Pair = &.{},
    /// Variables that an environment sets, and that so stay in the requests.
    kept: std.StringArrayHashMapUnmanaged(void) = .empty,
    requests: std.ArrayList(request.Draft) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    missing: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn note(self: *Reader, comptime fmt: []const u8, args: anytype) !void {
        try self.notes.append(self.arena, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    /// Bruno writes the names of secrets to the file, but not their values.
    fn readEnvironment(self: *Reader, dir: Io.Dir, name: []const u8) ![]const Pair {
        const file = try dir.readFileAlloc(self.io, try std.mem.concat(self.arena, u8, &.{ name, ".bru" }), self.arena, .limited(max_file));
        const blocks = try parse(self.arena, file);
        var found: std.ArrayList(Pair) = .empty;
        for (try self.dictionary(blocks, "vars")) |pair| if (pair.enabled) try found.append(self.arena, pair);
        var secrets = std.mem.tokenizeAny(u8, find(blocks, "vars:secret") orelse "", ", \t\n");
        while (secrets.next()) |secret| {
            if (secret[0] != '~' and lookup(found.items, secret) == null) try found.append(self.arena, .{ .name = secret, .value = "" });
        }
        return found.items;
    }

    /// An environment that does without the rest of the collection.
    fn environmentVariables(self: *Reader, collection_level: *const Level, environment: []const u8, own: []const Pair) ![]const vars.Variable {
        var found: std.ArrayList(vars.Variable) = .empty;
        for (self.kept.keys()) |name| {
            const value = nonEmpty(own, name) orelse nonEmpty(collection_level.variables, name) orelse "";
            const copy: vars.Variable = .{ .name = name, .value = try self.fill(collection_level, value) };
            if (vars.check(copy)) |_| try found.append(self.arena, copy) else |_| {
                try found.append(self.arena, .{ .name = name, .value = "" });
                try self.note("{s} in the environment {s} was left empty, because its value has several lines.", .{ name, environment });
            }
        }
        return found.items;
    }

    /// The `.bru` files in a folder, sorted, without the extension.
    fn names(self: *Reader, dir: Io.Dir) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |file| {
            if (file.kind == .directory or !std.mem.endsWith(u8, file.name, ".bru")) continue;
            try found.append(self.arena, try self.arena.dupe(u8, file.name[0 .. file.name.len - ".bru".len]));
        }
        std.mem.sort([]const u8, found.items, {}, lessThan);
        return found.items;
    }

    fn level(self: *Reader, dir: Io.Dir, file: []const u8, parent: ?*const Level) !Level {
        const bytes = dir.readFileAlloc(self.io, file, self.arena, .limited(max_file)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        const blocks = try parse(self.arena, bytes);
        return .{
            .parent = parent,
            .blocks = blocks,
            .headers = try self.dictionary(blocks, "headers"),
            .variables = try self.dictionary(blocks, "vars:pre-request"),
            .seq = sequence(try self.dictionary(blocks, "meta")),
        };
    }

    fn dictionary(self: *Reader, blocks: []const Block, name: []const u8) ![]const Pair {
        return pairs(self.arena, find(blocks, name) orelse return &.{});
    }

    /// Folders come before requests, as Bruno shows them.
    fn walk(self: *Reader, dir: Io.Dir, path: []const u8, parent: *const Level) !void {
        const Item = struct {
            name: []const u8,
            level: Level,

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                if (a.level.seq != b.level.seq) return a.level.seq < b.level.seq;
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        };
        var folders: std.ArrayList(Item) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |found| {
            if (found.kind != .directory or found.name[0] == '.' or eql(u8, found.name, "node_modules")) continue;
            if (path.len == 0 and eql(u8, found.name, "environments")) continue;
            const name = try self.arena.dupe(u8, found.name);
            var sub = try dir.openDir(self.io, name, .{});
            defer sub.close(self.io);
            try folders.append(self.arena, .{ .name = name, .level = self.level(sub, "folder.bru", parent) catch |err| switch (err) {
                error.InvalidBruno => {
                    try self.note("{s}{s} was skipped, because its folder.bru could not be read.", .{ path, name });
                    continue;
                },
                else => return err,
            } });
        }
        std.mem.sort(Item, folders.items, {}, Item.lessThan);
        for (folders.items) |*folder| {
            var sub = try dir.openDir(self.io, folder.name, .{ .iterate = true });
            defer sub.close(self.io);
            try self.walk(sub, try std.mem.concat(self.arena, u8, &.{ path, folder.name, "/" }), &folder.level);
        }

        var files: std.ArrayList(Item) = .empty;
        for (try self.names(dir)) |name| {
            if (eql(u8, name, "folder") or (path.len == 0 and eql(u8, name, "collection"))) continue;
            const file = try std.mem.concat(self.arena, u8, &.{ name, ".bru" });
            try files.append(self.arena, .{ .name = name, .level = self.level(dir, file, parent) catch |err| switch (err) {
                error.InvalidBruno => {
                    try self.note("{s}{s} was skipped, because it could not be read.", .{ path, name });
                    continue;
                },
                else => return err,
            } });
        }
        std.mem.sort(Item, files.items, {}, Item.lessThan);
        for (files.items) |*file| self.convert(&file.level, path, file.name) catch |err| switch (err) {
            error.InvalidBruno => try self.note("{s}{s} was skipped, because it could not be read.", .{ path, file.name }),
            else => return err,
        };
    }

    fn convert(self: *Reader, own: *const Level, path: []const u8, name: []const u8) !void {
        const block = for (own.blocks) |b| {
            if (std.meta.stringToEnum(Verb, b.name) != null) break b;
        } else return error.InvalidBruno;
        const details = try pairs(self.arena, block.text);
        var draft: request.Draft = .{ .url = "" };
        const meta = try self.dictionary(own.blocks, "meta");
        // Collections are flat here, so the folder becomes part of the name.
        draft.name = try std.mem.concat(self.arena, u8, &.{ path, nonEmpty(meta, "name") orelse name });
        const mode = get(details, "body");

        const verb = std.meta.stringToEnum(Verb, block.name).?;
        const typed = if (verb == .http) get(details, "method") else block.name;
        if (verb == .grpc) {
            draft.method = .GRPC;
        } else if (eql(u8, get(meta, "type"), "graphql") or eql(u8, mode, "graphql")) {
            draft.method = .GRAPHQL;
        } else draft.method = for (std.enums.values(request.Method)) |method| {
            if (method != .GRPC and method != .GRAPHQL and std.ascii.eqlIgnoreCase(@tagName(method), typed)) break method;
        } else return self.note("{s}{s} was skipped, because Magellan cannot send {s}.", .{ path, name, typed });

        draft.url = try self.url(own, details, draft.method);
        draft.auth = try self.credentials(own, get(details, "auth"), path, name);

        var headers: std.ArrayList(Pair) = .empty;
        try self.addHeaders(&headers, own);
        if (draft.method == .GRPC) for (try self.dictionary(own.blocks, "metadata")) |h| try self.addHeader(&headers, own, h);
        var content_type: []const u8 = "";
        switch (draft.method) {
            .GRPC => for (own.blocks) |b| {
                if (!eql(u8, b.name, "body:grpc")) continue;
                if (draft.body.len > 0) {
                    try self.note("{s}{s} has several messages. Only the first was imported.", .{ path, name });
                    break;
                }
                draft.body = try self.fill(own, get(try pairs(self.arena, b.text), "content"));
            },
            .GRAPHQL => {
                draft.body = try self.text(own, "body:graphql");
                draft.variables = try self.text(own, "body:graphql:vars");
            },
            else => if (eql(u8, mode, "json")) {
                draft.body = try self.text(own, if (find(own.blocks, "body:json") != null) "body:json" else "body");
                content_type = "application/json";
            } else if (eql(u8, mode, "xml")) {
                draft.body = try self.text(own, "body:xml");
                content_type = "application/xml";
            } else if (eql(u8, mode, "text")) {
                draft.body = try self.text(own, "body:text");
                content_type = "text/plain";
            } else if (eql(u8, mode, "sparql")) {
                draft.body = try self.text(own, "body:sparql");
                content_type = "application/sparql-query";
            } else if (std.ascii.eqlIgnoreCase(mode, "form-urlencoded") or eql(u8, mode, "formUrlEncoded")) {
                draft.body = try self.form(own);
                content_type = "application/x-www-form-urlencoded";
            } else if (mode.len > 0 and !eql(u8, mode, "none")) {
                try self.note("{s}{s} was imported without its body, because Magellan cannot send {s}.", .{ path, name, mode });
            },
        }
        if (draft.body.len > 0 and content_type.len > 0 and indexOfHeader(headers.items, "content-type") == null)
            try headers.append(self.arena, .{ .name = "Content-Type", .value = content_type });

        // Like in Bruno, the credentials win over a header with their name.
        const sets = switch (draft.auth.type) {
            .bearer, .basic, .aws => "authorization",
            .header => draft.auth.name,
            .none, .query => "",
        };
        if (indexOfHeader(headers.items, sets)) |at| _ = headers.orderedRemove(at);

        var lines: Io.Writer.Allocating = .init(self.arena);
        for (headers.items, 0..) |h, i| {
            if (i > 0) lines.writer.writeByte('\n') catch return error.OutOfMemory;
            lines.writer.print("{s}: {s}", .{ h.name, h.value }) catch return error.OutOfMemory;
        }
        draft.headers = lines.written();

        for (own.blocks) |b| {
            if (!std.mem.startsWith(u8, b.name, "script:") and !eql(u8, b.name, "tests") and
                !eql(u8, b.name, "assert") and !eql(u8, b.name, "vars:post-response")) continue;
            try self.note("{s}{s} was imported without its scripts and tests.", .{ path, name });
            break;
        }
        try self.requests.append(self.arena, draft);
    }

    /// Bruno keeps the query in the URL too, so only `:name` parts are filled.
    fn url(self: *Reader, own: *const Level, details: []const Pair, method: request.Method) ![]const u8 {
        const typed = get(details, "url");
        const params = try self.dictionary(own.blocks, "params:path");
        const end = std.mem.indexOfAny(u8, typed, "?#") orelse typed.len;
        var out: std.ArrayList(u8) = .empty;
        var segments = std.mem.splitScalar(u8, typed[0..end], '/');
        var first = true;
        while (segments.next()) |segment| : (first = false) {
            if (!first) try out.append(self.arena, '/');
            const value = if (segment.len > 1 and segment[0] == ':') lookup(params, segment[1..]) else null;
            try out.appendSlice(self.arena, value orelse segment);
        }
        try out.appendSlice(self.arena, typed[end..]);
        const filled = try self.fill(own, out.items);
        if (method != .GRPC) return filled;

        const scheme: []const u8, const rest = if (std.mem.startsWith(u8, filled, "grpc://"))
            .{ "http://", filled["grpc://".len..] }
        else if (std.mem.startsWith(u8, filled, "grpcs://"))
            .{ "https://", filled["grpcs://".len..] }
        else
            .{ "", filled };
        const call = std.mem.trim(u8, try self.fill(own, get(details, "method")), "/");
        return std.mem.concat(self.arena, u8, &.{ scheme, std.mem.trimEnd(u8, rest, "/"), "/", call });
    }

    fn credentials(self: *Reader, own: *const Level, typed: []const u8, path: []const u8, name: []const u8) !Auth {
        var from = own;
        var mode = typed;
        while (eql(u8, mode, "inherit")) {
            from = from.parent orelse return .{};
            const own_mode = get(try self.dictionary(from.blocks, "auth"), "mode");
            mode = if (own_mode.len == 0) "inherit" else own_mode;
        }
        if (mode.len == 0 or eql(u8, mode, "none")) return .{};
        const values = try self.dictionary(from.blocks, try std.mem.concat(self.arena, u8, &.{ "auth:", mode }));
        if (eql(u8, mode, "bearer"))
            return .{ .type = .bearer, .secret = try self.fill(own, get(values, "token")) };
        if (eql(u8, mode, "basic")) return .{
            .type = .basic,
            .name = try self.fill(own, get(values, "username")),
            .secret = try self.fill(own, get(values, "password")),
        };
        if (eql(u8, mode, "apikey")) return .{
            .type = if (eql(u8, get(values, "placement"), "queryparams")) .query else .header,
            .name = try self.fill(own, get(values, "key")),
            .secret = try self.fill(own, get(values, "value")),
        };
        if (eql(u8, mode, "awsv4")) {
            if (get(values, "accessKeyId").len == 0 and get(values, "profileName").len > 0)
                try self.note("{s}{s} takes its keys from an AWS profile, which Magellan does not read. Enter them yourself.", .{ path, name });
            return .{
                .type = .aws,
                .name = try self.fill(own, get(values, "accessKeyId")),
                .secret = try self.fill(own, get(values, "secretAccessKey")),
                .token = try self.fill(own, get(values, "sessionToken")),
                .region = try self.fill(own, get(values, "region")),
                .service = try self.fill(own, get(values, "service")),
            };
        }
        try self.note("{s}{s} was imported without its authentication, because Magellan does not support {s}.", .{ path, name, mode });
        return .{};
    }

    fn addHeaders(self: *Reader, headers: *std.ArrayList(Pair), from: *const Level) !void {
        // Outermost first, so that inner ones replace them.
        var depth: usize = 0;
        var it: ?*const Level = from;
        while (it) |l| : (it = l.parent) depth += 1;
        while (depth > 0) : (depth -= 1) {
            var l = from;
            for (1..depth) |_| l = l.parent.?;
            for (l.headers) |h| try self.addHeader(headers, from, h);
        }
    }

    fn addHeader(self: *Reader, headers: *std.ArrayList(Pair), own: *const Level, h: Pair) !void {
        if (!h.enabled or h.name.len == 0) return;
        const value = try self.arena.dupe(u8, try self.fill(own, h.value));
        // Headers are kept one per line.
        std.mem.replaceScalar(u8, value, '\n', ' ');
        const new: Pair = .{ .name = try self.fill(own, h.name), .value = value };
        if (indexOfHeader(headers.items, new.name)) |at| headers.items[at] = new else try headers.append(self.arena, new);
    }

    fn text(self: *Reader, own: *const Level, name: []const u8) ![]const u8 {
        const raw = find(own.blocks, name) orelse return "";
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |line| {
            if (out.items.len > 0) try out.append(self.arena, '\n');
            try out.appendSlice(self.arena, if (std.mem.startsWith(u8, line, "  ")) line[2..] else line);
        }
        return self.fill(own, out.items);
    }

    fn form(self: *Reader, own: *const Level) ![]const u8 {
        var out: Io.Writer.Allocating = .init(self.arena);
        for (try self.dictionary(own.blocks, "body:form-urlencoded")) |field| {
            if (!field.enabled) continue;
            const name = try self.fill(own, field.name);
            const value = try self.fill(own, field.value);
            writeField(&out.writer, out.written().len > 0, name, value) catch return error.OutOfMemory;
        }
        return out.written();
    }

    fn writeField(w: *Io.Writer, more: bool, name: []const u8, value: []const u8) Io.Writer.Error!void {
        if (more) try w.writeByte('&');
        try auth.percentEncode(w, name);
        try w.writeByte('=');
        try auth.percentEncode(w, value);
    }

    /// Replaces every `{{name}}` that has a value.
    fn fill(self: *Reader, own: *const Level, typed: []const u8) Allocator.Error![]const u8 {
        return self.fillNested(own, typed, 0);
    }

    fn fillNested(self: *Reader, own: *const Level, typed: []const u8, nesting: usize) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var rest = typed;
        while (std.mem.indexOf(u8, rest, "{{")) |start| {
            const len = std.mem.indexOf(u8, rest[start..], "}}") orelse break;
            const whole = rest[start..][0 .. len + 2];
            const name = std.mem.trim(u8, whole[2..len], " ");
            try out.appendSlice(self.arena, rest[0..start]);
            rest = rest[start + whole.len ..];
            if (nesting < max_nesting) if (self.variable(own, name)) |value| {
                try out.appendSlice(self.arena, try self.fillNested(own, value, nesting + 1));
                continue;
            };
            // JSON can close two objects at once, which is no variable.
            if (vars.isName(name) and !self.kept.contains(name)) try self.missing.put(self.arena, name, {});
            try out.appendSlice(self.arena, whole);
        }
        try out.appendSlice(self.arena, rest);
        return out.items;
    }

    /// In Bruno's order: the request, its folders, the environment, then the
    /// collection. Bruno leaves a variable empty for the user to fill in, so
    /// that counts as no value unless the user asked for it.
    fn variable(self: *const Reader, own: *const Level, name: []const u8) ?[]const u8 {
        if (lookup(self.overrides, name)) |value| return value;
        var it = own;
        while (it.parent) |parent| : (it = parent) {
            if (nonEmpty(it.variables, name)) |value| return value;
        }
        if (self.kept.contains(name)) return null;
        return nonEmpty(self.environment, name) orelse nonEmpty(it.variables, name);
    }
};

/// The blocks that hold a URL.
const Verb = enum { get, post, put, delete, patch, options, head, connect, trace, http, grpc, ws };

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

fn sequence(meta: []const Pair) f64 {
    const seq = std.fmt.parseFloat(f64, get(meta, "seq")) catch return std.math.inf(f64);
    return if (std.math.isNan(seq)) std.math.inf(f64) else seq;
}

fn indexOfHeader(headers: []const Pair, name: []const u8) ?usize {
    for (headers, 0..) |h, i| if (std.ascii.eqlIgnoreCase(h.name, name)) return i;
    return null;
}

fn lookup(list: []const Pair, name: []const u8) ?[]const u8 {
    for (list) |pair| if (pair.enabled and eql(u8, pair.name, name)) return pair.value;
    return null;
}

fn nonEmpty(list: []const Pair, name: []const u8) ?[]const u8 {
    const value = lookup(list, name) orelse return null;
    return if (value.len > 0) value else null;
}

fn get(list: []const Pair, name: []const u8) []const u8 {
    return lookup(list, name) orelse "";
}

const Block = struct { name: []const u8, text: []const u8 };

fn find(blocks: []const Block, name: []const u8) ?[]const u8 {
    for (blocks) |block| if (eql(u8, block.name, name)) return block.text;
    return null;
}

/// Splits a file into its blocks. A block ends with a brace at the very start
/// of a line, so its content can hold any other brace.
fn parse(arena: Allocator, bytes: []const u8) ![]const Block {
    const file = try std.mem.replaceOwned(u8, arena, bytes, "\r\n", "\n");
    var blocks: std.ArrayList(Block) = .empty;
    var lines = std.mem.splitScalar(u8, file, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        // Single settings in environment files.
        if (std.mem.startsWith(u8, line, "color:") or std.mem.startsWith(u8, line, "extends:")) continue;
        const close: u8 = switch (line[line.len - 1]) {
            '{' => '}',
            '[' => ']',
            else => return error.InvalidBruno,
        };
        const start = lines.index orelse return error.InvalidBruno;
        const end = while (lines.next()) |inside| {
            if (inside.len > 0 and inside[0] == close) break inside.ptr - file.ptr;
        } else return error.InvalidBruno;
        try blocks.append(arena, .{
            .name = std.mem.trim(u8, line[0 .. line.len - 1], " \t"),
            .text = file[start..@max(start, end -| 1)],
        });
    }
    return blocks.items;
}

/// Reads a block of `name: value` lines.
fn pairs(arena: Allocator, block: []const u8) ![]const Pair {
    var found: std.ArrayList(Pair) = .empty;
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (isAnnotation(line)) {
            // Its text can go on over several lines.
            if (std.mem.count(u8, line, "'''") == 1) while (lines.next()) |more| {
                if (std.mem.indexOf(u8, more, "'''") != null) break;
            };
            continue;
        }
        const enabled = line[0] != '~';
        if (!enabled) line = line[1..];

        var name: std.ArrayList(u8) = .empty;
        if (line.len > 0 and line[0] == '"') {
            var i: usize = 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                if (line[i] == '\\' and i + 1 < line.len and line[i + 1] == '"') i += 1;
                try name.append(arena, line[i]);
            }
            line = std.mem.trimStart(u8, line[@min(i + 1, line.len)..], " \t");
            if (line.len == 0 or line[0] != ':') return error.InvalidBruno;
            line = line[1..];
        } else {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidBruno;
            try name.appendSlice(arena, std.mem.trimEnd(u8, line[0..colon], " \t"));
            line = line[colon + 1 ..];
        }

        var value = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, value, "'''")) {
            value = value[3..];
            if (std.mem.indexOf(u8, value, "'''")) |end| {
                value = value[0..end];
            } else {
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(arena, value);
                while (lines.next()) |more| {
                    const end = std.mem.indexOf(u8, more, "'''") orelse more.len;
                    var indent: usize = 0;
                    while (indent < @min(4, end) and more[indent] == ' ') indent += 1;
                    if (text.items.len > 0) try text.append(arena, '\n');
                    try text.appendSlice(arena, more[indent..end]);
                    if (end < more.len) break;
                } else return error.InvalidBruno;
                value = std.mem.trim(u8, text.items, " \t\n");
            }
        } else if (eql(u8, value, "[")) {
            // Only tags are lists, and Magellan has none.
            while (lines.next()) |more| if (eql(u8, std.mem.trim(u8, more, " \t"), "]")) break;
            value = "";
        }
        try found.append(arena, .{ .name = name.items, .value = value, .enabled = enabled });
    }
    return found.items;
}

/// `@description('...')` belongs to the next line, but `@name: value` is a
/// local variable.
fn isAnnotation(line: []const u8) bool {
    if (line[0] != '@') return false;
    const end = std.mem.indexOfAny(u8, line, "(: ") orelse return true;
    return line[end] == '(';
}

/// A sentence for the user, or null for errors that are not about Bruno.
pub fn describe(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NotBruno => "This folder is not a Bruno collection. It needs a bruno.json with a name.",
        error.BrunoYaml => "Bruno's YAML collections are not supported yet, only .bru files.",
        error.NoSuchEnvironment => "The collection has no environment with that name.",
        error.InvalidBruno => "The collection's settings or environment could not be read.",
        error.FileNotFound => "The folder does not exist.",
        error.NotDir => "Give the collection's folder, not a file in it.",
        else => null,
    };
}

const testing = std.testing;

fn testImport(arena: Allocator, tmp: std.testing.TmpDir, files: []const [2][]const u8, options: Options) !Import {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bruno.json", .data = "{\"version\": \"1\", \"name\": \"My/API\", \"type\": \"collection\"}" });
    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |dir| try tmp.dir.createDirPath(testing.io, dir);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    return readDir(arena, testing.io, tmp.dir, options);
}

test "a request takes variables, headers and auth from around it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_][2][]const u8{
        .{
            "collection.bru",
            \\headers {
            \\  X-Team: ops
            \\  X-Level: collection
            \\}
            \\
            \\auth {
            \\  mode: bearer
            \\}
            \\
            \\auth:bearer {
            \\  token: {{token}}
            \\}
            \\
            \\vars:pre-request {
            \\  host: collection.test
            \\  version: v1
            \\}
        },
        .{ "environments/dev.bru", "vars {\n  host: dev.test\n  base: https://{{host}}/{{version}}\n  ~token: off\n}\nvars:secret [\n  token\n]\n" },
        .{ "users/folder.bru", "meta {\n  name: users\n}\n\nheaders {\n  x-level: folder\n}\n" },
        .{ "users/two.bru", "meta {\n  name: two\n  type: http\n  seq: 2\n}\n\ndelete {\n  url: {{base}}/users/:id\n  body: none\n  auth: none\n}\n\nparams:path {\n  id: 7\n}\n" },
        .{
            "users/one.bru",
            \\meta {
            \\  name: one
            \\  type: http
            \\  seq: 1
            \\  tags: [
            \\    smoke
            \\  ]
            \\}
            \\
            \\post {
            \\  url: {{base}}/users/:id/x?q=:id
            \\  body: json
            \\  auth: inherit
            \\}
            \\
            \\params:path {
            \\  @description('''
            \\    Which: user
            \\  ''')
            \\  id: 42
            \\}
            \\
            \\params:query {
            \\  q: :id
            \\}
            \\
            \\headers {
            \\  ~X-Off: 1
            \\  "X-Quoted": {{unknown}}
            \\}
            \\
            \\body:json {
            \\  {
            \\    "a": {"b": {"v": "{{version}}"}}
            \\  }
            \\}
            \\
            \\tests {
            \\  test("x", () => {});
            \\}
        },
        .{ "last.bru", "get {\r\n  url: https://last.test\r\n}\r\n" },
    };
    const got = try testImport(arena.allocator(), tmp, &files, .{ .environment = "dev", .variables = &.{.{ .name = "token", .value = "t" }} });
    try testing.expectEqualStrings("My-API", got.name);
    try testing.expectEqual(3, got.requests.len);
    const one = got.requests[0];
    try testing.expectEqual(.POST, one.method);
    try testing.expectEqualStrings("https://dev.test/v1/users/42/x?q=:id", one.url);
    try testing.expectEqualStrings("X-Team: ops\nx-level: folder\nX-Quoted: {{unknown}}\nContent-Type: application/json", one.headers);
    try testing.expectEqualStrings("{\n  \"a\": {\"b\": {\"v\": \"v1\"}}\n}", one.body);
    try testing.expectEqualDeep(Auth{ .type = .bearer, .secret = "t" }, one.auth);
    try testing.expectEqual(.DELETE, got.requests[1].method);
    try testing.expectEqualStrings("https://dev.test/v1/users/7", got.requests[1].url);
    try testing.expectEqual(.none, got.requests[1].auth.type);
    try testing.expectEqualStrings("https://last.test", got.requests[2].url);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"unknown"}), got.missing);
    try testing.expectEqual(0, got.environments.len);
    try testing.expectEqualStrings("users/one", one.name);
    try testing.expectEqualStrings("last", got.requests[2].name);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"users/one was imported without its scripts and tests."}), got.notes);
}

test "GraphQL, gRPC and forms keep their shape" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try testImport(arena.allocator(), tmp, &.{
        .{ "a.bru", "meta {\n  type: graphql\n}\npost {\n  url: a.test\n  body: graphql\n  auth: apikey\n}\nauth:apikey {\n  key: k\n  value: v\n  placement: queryparams\n}\nbody:graphql {\n  { a }\n}\nbody:graphql:vars {\n  {\"n\": 1}\n}\n" },
        .{ "b.bru", "grpc {\n  url: grpc://b.test:50051\n  method: /pkg.Svc/Do\n  auth: none\n}\nmetadata {\n  k: v\n}\nbody:grpc {\n  name: m\n  content: '''\n    {\n      \"a\": 1\n    }\n  '''\n}\n" },
        .{ "c.bru", "post {\n  url: c.test\n  body: form-urlencoded\n  auth: basic\n}\nauth:basic {\n  username: ann\n  password: p:w\n}\nheaders {\n  Authorization: old\n}\nbody:form-urlencoded {\n  a b: 1&2\n  ~off: 1\n  c: d\n}\n" },
    }, .{});
    try testing.expectEqual(3, got.requests.len);
    try testing.expectEqualDeep(request.Draft{ .name = "a", .method = .GRAPHQL, .url = "a.test", .body = "{ a }", .variables = "{\"n\": 1}", .auth = .{ .type = .query, .name = "k", .secret = "v" } }, got.requests[0]);
    try testing.expectEqualDeep(request.Draft{ .name = "b", .method = .GRPC, .url = "http://b.test:50051/pkg.Svc/Do", .headers = "k: v", .body = "{\n  \"a\": 1\n}" }, got.requests[1]);
    try testing.expectEqualDeep(request.Draft{ .name = "c", .method = .POST, .url = "c.test", .headers = "Content-Type: application/x-www-form-urlencoded", .body = "a%20b=1%262&c=d", .auth = .{ .type = .basic, .name = "ann", .secret = "p:w" } }, got.requests[2]);
}

test "what cannot be imported is named" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try testImport(arena.allocator(), tmp, &.{
        .{ "a.bru", "get {\n  url: a.test\n  auth: oauth2\n}\n" },
        .{ "b.bru", "post {\n  url: b.test\n  body: multipart-form\n}\n" },
        .{ "c.bru", "ws {\n  url: c.test\n}\n" },
        .{ "d.bru", "get {\n  url: never closed\n" },
        .{ "e.bru", "get {\n  no colon\n}\n" },
        .{ "f.bru", "get {\n  url: {{loop}}\n}\nvars:pre-request {\n  loop: {{loop}}\n}\n" },
    }, .{});
    try testing.expectEqual(3, got.requests.len);
    try testing.expectEqualStrings("{{loop}}", got.requests[2].url);
    try testing.expectEqual(5, got.notes.len);
    try testing.expectError(error.NoSuchEnvironment, testImport(arena.allocator(), tmp, &.{}, .{ .environment = "x" }));
}

test "environments are copied, with what they need from the collection" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try testImport(arena.allocator(), tmp, &.{
        .{ "collection.bru", "vars:pre-request {\n  host: default.test\n  version: v1\n}\nauth {\n  mode: awsv4\n}\nauth:awsv4 {\n  accessKeyId: {{id}}\n  secretAccessKey: {{key}}\n  sessionToken: \n  service: s3\n  region: eu-de\n  profileName: \n}\n" },
        .{ "environments/dev.bru", "vars {\n  host: dev.test\n  base: https://{{host}}/{{version}}\n  id: ID\n  ~off: 1\n}\nvars:secret [\n  key,\n  ~old\n]\n" },
        .{ "environments/prod.bru", "vars {\n  base: https://{{host}}\n  lines: '''\n    a\n    b\n  '''\n}\n" },
        .{ "x.bru", "get {\n  url: {{base}}/{{version}}/{{mine}}/{{nope}}\n  auth: inherit\n}\nvars:pre-request {\n  mine: m\n}\n" },
    }, .{});
    const x = got.requests[0];
    try testing.expectEqualStrings("{{base}}/v1/m/{{nope}}", x.url);
    try testing.expectEqualDeep(Auth{ .type = .aws, .name = "{{id}}", .secret = "{{key}}", .region = "eu-de", .service = "s3" }, x.auth);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"nope"}), got.missing);
    try testing.expectEqualDeep(@as([]const Environment, &.{
        .{ .name = "My-API dev", .variables = &.{
            .{ .name = "host", .value = "dev.test" }, .{ .name = "base", .value = "https://{{host}}/v1" },
            .{ .name = "id", .value = "ID" },         .{ .name = "key", .value = "" },
            .{ .name = "lines", .value = "" },
        } },
        .{ .name = "My-API prod", .variables = &.{
            .{ .name = "host", .value = "default.test" }, .{ .name = "base", .value = "https://{{host}}" },
            .{ .name = "id", .value = "" },               .{ .name = "key", .value = "" },
            .{ .name = "lines", .value = "" },
        } },
    }), got.environments);
    try testing.expectEqual(1, got.notes.len);
}

test "an empty variable counts as missing unless it was asked for" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_][2][]const u8{
        .{ "collection.bru", "vars:pre-request {\n  a:\n  b:\n}\n" },
        .{ "x.bru", "get {\n  url: x.test/{{a}}{{b}}{{vault:c}}\n}\n" },
    };
    const got = try testImport(arena.allocator(), tmp, &files, .{ .variables = &.{.{ .name = "a", .value = "" }} });
    try testing.expectEqualStrings("x.test/{{b}}{{vault:c}}", got.requests[0].url);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "b", "vault:c" }), got.missing);
}

test "other folders are refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.NotBruno, readDir(arena.allocator(), testing.io, tmp.dir, .{}));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "opencollection.yml", .data = "" });
    try testing.expectError(error.BrunoYaml, readDir(arena.allocator(), testing.io, tmp.dir, .{}));
}
