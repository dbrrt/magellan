const std = @import("std");
const zui = @import("zui");
const App = @import("app.zig").App;
const collection = @import("collection.zig");
const bruno = @import("bruno.zig");
const environment = @import("environment.zig");
const http = @import("http.zig");
const request = @import("request.zig");
const run = @import("run.zig");
const vars = @import("variables.zig");

const usage =
    \\Usage: magellan [url] [--max-body <MiB>]
    \\       magellan run <collection> [<request>] [--env <name>] [--var <name>=<value>]...
    \\                    [--max-body <MiB>]
    \\       magellan import <folder> [--env <name>] [--var <name>=<value>]...
    \\
    \\An API client for your terminal.
    \\
    \\  -h, --help          Show this help
    \\  --max-body <MiB>    Cut responses off after this much, instead of 256 MiB.
    \\                      They are held in memory
    \\
    \\run sends every request of a collection in order, without the UI. It exits
    \\with 1 if one fails or its status is 400 or higher. Name a request, or give
    \\its URL, to send only that one and write its body to standard output:
    \\  --env <name>            Use this environment. Without it, none is used
    \\  --var <name>=<value>    Set a variable, also over one in the environment
    \\
    \\import copies a Bruno collection and its environments:
    \\  --env <name>            Fill in this environment, instead of copying them all
    \\  --var <name>=<value>    Set a variable, such as a secret Bruno keeps itself
    \\
    \\Collections are saved in $XDG_DATA_HOME/magellan/collections, or in
    \\~/.local/share/magellan/collections when that is not set. Environments and
    \\the last responses are in the folders next to it.
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len > 2 and std.mem.eql(u8, args[1], "import")) return importBruno(init, args[2..]);
    if (args.len > 2 and std.mem.eql(u8, args[1], "run")) return runCollection(init, args[2..]);

    var app: App = .init(init.gpa, init.io);
    defer app.deinit();

    var url: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))
            return std.Io.File.stdout().writeStreamingAll(init.io, usage);
        if (std.mem.eql(u8, arg, "--max-body")) {
            i += 1;
            app.max_body = bodyLimit(if (i < args.len) args[i] else "");
        } else if (url == null and !std.mem.startsWith(u8, arg, "-")) {
            url = arg;
        } else {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
    }

    app.home = init.environ_map.get("HOME") orelse "";
    // Requests still work without a place to save them.
    if (openStorage(init, "environments")) |storage| try app.loadEnvironments(storage);
    if (openStorage(init, "collections")) |storage| try app.load(storage);
    if (openStorage(init, "responses")) |storage| try app.loadResponses(storage);
    if (url) |arg| try app.open(.{ .url = arg });

    zui.run(App, &app, .{ .allocator = init.gpa, .io = init.io, .mouse = true }) catch |err| switch (err) {
        error.NotATerminal => {
            std.debug.print("magellan: needs an interactive terminal\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
}

fn runCollection(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    var names: [2]?[]const u8 = .{ null, null };
    var environment_name: ?[]const u8 = null;
    var max_body: usize = http.max_body;
    var variables: std.ArrayList(vars.Variable) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--env") or std.mem.eql(u8, arg, "--var")) {
            i += 1;
            if (i == args.len) fail("{s} needs a value", .{arg});
            if (std.mem.eql(u8, arg, "--env")) {
                environment_name = args[i];
                continue;
            }
            const at = std.mem.indexOfScalar(u8, args[i], '=') orelse fail("--var needs <name>=<value>", .{});
            const variable: vars.Variable = .{ .name = args[i][0..at], .value = args[i][at + 1 ..] };
            vars.check(variable) catch fail("--var {s} has a name or value that cannot be used", .{variable.name});
            try variables.append(arena, variable);
        } else if (std.mem.eql(u8, arg, "--max-body")) {
            i += 1;
            max_body = bodyLimit(if (i < args.len) args[i] else "");
        } else if (names[1] == null and !std.mem.startsWith(u8, arg, "-")) {
            names[if (names[0] == null) 0 else 1] = arg;
        } else {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
    }

    const wanted = names[0] orelse fail("name the collection to run", .{});
    var storage = openStorage(init, "collections") orelse std.process.exit(1);
    defer storage.close();
    const from = try findFile(init, storage, wanted) orelse fail("there is no collection named {s}", .{wanted});
    const drafts = storage.load(arena, from) catch |err| fail("cannot read the collection {s}: {t}", .{ from.name, err });
    if (drafts.len == 0) fail("the collection {s} has no requests", .{from.name});

    // The first variable with a name counts, so these go after --var.
    if (environment_name) |name| {
        var environments = openStorage(init, "environments") orelse std.process.exit(1);
        defer environments.close();
        const file = try findFile(init, environments, name) orelse fail("there is no environment named {s}", .{name});
        const env = try environment.Environment.create(arena, file.name);
        env.load(arena, environments) catch |err| fail("cannot read the environment {s}: {t}", .{ file.name, err });
        try variables.appendSlice(arena, env.variables);
    }
    const context: request.Context = .{ .variables = variables.items, .home = init.environ_map.get("HOME") orelse "", .max_body = max_body };

    var out_buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const succeeded = if (names[1]) |name| blk: {
        const draft = run.find(drafts, name) catch |err| switch (err) {
            error.NoSuchRequest => fail("{s} has no request with the name or URL {s}", .{ from.name, name }),
            error.AmbiguousRequest => fail("{s} has several requests with the name or URL {s}", .{ from.name, name }),
        };
        var log_buffer: [1024]u8 = undefined;
        var log = std.Io.File.stderr().writerStreaming(init.io, &log_buffer);
        const readable = try std.Io.File.stdout().isTty(init.io);
        break :blk try run.one(init.gpa, init.io, &out.interface, &log.interface, draft, context, readable);
    } else try run.all(init.gpa, init.io, &out.interface, drafts, context) == 0;
    if (!succeeded) std.process.exit(1);
}

/// A saved collection or environment, whatever the case of its name.
fn findFile(init: std.process.Init, storage: collection.Storage, name: []const u8) !?*collection.Collection {
    const arena = init.arena.allocator();
    for (try storage.list(arena)) |found|
        if (std.ascii.eqlIgnoreCase(found, name)) return try collection.Collection.create(arena, found);
    return null;
}

fn importBruno(init: std.process.Init, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    var folder: ?[]const u8 = null;
    var options: bruno.Options = .{};
    var variables: std.ArrayList(bruno.Pair) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--env") or std.mem.eql(u8, arg, "--var")) {
            i += 1;
            if (i == args.len) fail("{s} needs a value", .{arg});
            if (std.mem.eql(u8, arg, "--env")) {
                options.environment = args[i];
                continue;
            }
            const at = std.mem.indexOfScalar(u8, args[i], '=') orelse fail("--var needs <name>=<value>", .{});
            try variables.append(arena, .{ .name = args[i][0..at], .value = args[i][at + 1 ..] });
        } else if (folder == null and !std.mem.startsWith(u8, arg, "-")) {
            folder = arg;
        } else {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
    }
    options.variables = variables.items;
    const path = folder orelse fail("name the folder of the Bruno collection", .{});

    const found = bruno.read(arena, init.io, path, options) catch |err|
        fail("{s}", .{bruno.describe(err) orelse collection.describe(err)});
    if (found.requests.len == 0) fail("the collection has no requests to import", .{});
    collection.checkName(found.name) catch |err| fail("{s}", .{collection.describe(err)});
    const data = dataPath(init, "collections") orelse fail("{s}", .{collection.describe(error.NoStorage)});
    var storage = collection.Storage.open(init.gpa, init.io, data) catch |err|
        fail("cannot open {s}: {t}", .{ data, err });
    defer storage.close();
    const target = try collection.Collection.create(init.gpa, found.name);
    defer target.destroy(init.gpa);
    storage.save(target, found.requests) catch |err| fail("{s}: {s}", .{ found.name, collection.describe(err) });

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("Imported {d} request{s} into {s}.\n", .{ found.requests.len, if (found.requests.len == 1) "" else "s", found.name });
    for (found.notes) |note| try w.print("- {s}\n", .{note});
    if (found.environments.len > 0) try copyEnvironments(init, w, found.environments);
    if (found.missing.len > 0) {
        try w.writeAll("\nThese variables have no value, so they were left as {{name}}:\n");
        for (found.missing) |name| try w.print("  {s}\n", .{name});
        try w.writeAll("Set them in an environment, or delete the collection and import it again with --var.\n");
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
}

/// The requests are safe by now, so a problem here is only reported.
fn copyEnvironments(init: std.process.Init, w: *std.Io.Writer, environments: []const bruno.Environment) !void {
    const path = dataPath(init, "environments") orelse return;
    var storage = collection.Storage.open(init.gpa, init.io, path) catch |err|
        return w.print("\nThe environments were not copied, because {s} cannot be opened: {t}\n", .{ path, err });
    defer storage.close();
    try w.writeAll("\nEnvironments, to pick from with v:\n");
    for (environments) |from| {
        const env = try environment.Environment.create(init.gpa, from.name);
        defer env.destroy(init.gpa);
        try env.set(init.gpa, from.variables);
        const result = if (collection.checkName(from.name)) env.save(init.gpa, storage) else |err| err;
        if (result) {
            var empty: usize = 0;
            for (from.variables) |v| empty += @intFromBool(v.value.len == 0);
            try w.print("  {s} ({d} variable{s}", .{ from.name, from.variables.len, if (from.variables.len == 1) "" else "s" });
            if (empty > 0) try w.print(", {d} without a value", .{empty});
            try w.writeAll(")\n");
        } else |err| if (err == error.NameTaken)
            try w.print("  {s} was already there, so it was left as it is\n", .{from.name})
        else
            try w.print("  {s} was not copied. {s}\n", .{ from.name, collection.describe(err) });
    }
}

fn openStorage(init: std.process.Init, folder: []const u8) ?collection.Storage {
    const path = dataPath(init, folder) orelse return null;
    return collection.Storage.open(init.gpa, init.io, path) catch |err| {
        std.debug.print("magellan: cannot open {s}: {t}\n", .{ path, err });
        return null;
    };
}

fn bodyLimit(typed: []const u8) usize {
    const mib = std.fmt.parseInt(u32, typed, 10) catch 0;
    if (mib == 0) fail("--max-body needs a number of MiB, such as 1024", .{});
    return std.math.mul(usize, mib, 1024 * 1024) catch fail("--max-body {s} is too much", .{typed});
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("magellan: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn dataPath(init: std.process.Init, folder: []const u8) ?[]const u8 {
    const arena = init.arena.allocator();
    const base, const rest = blk: {
        if (init.environ_map.get("XDG_DATA_HOME")) |path| {
            if (std.fs.path.isAbsolute(path)) break :blk .{ path, "" };
        }
        const home = init.environ_map.get("HOME") orelse return null;
        break :blk .{ home, ".local/share" };
    };
    return std.fs.path.join(arena, &.{ base, rest, "magellan", folder }) catch null;
}

test {
    _ = @import("auth.zig");
    _ = @import("aws.zig");
    _ = @import("environment.zig");
    _ = @import("proto.zig");
    _ = @import("variables.zig");
    _ = @import("bruno.zig");
    _ = @import("run.zig");
    _ = @import("collection.zig");
    _ = @import("request.zig");
    _ = @import("http.zig");
    _ = @import("graphql.zig");
    _ = @import("graphql_query.zig");
    _ = @import("graphql_schema.zig");
    _ = @import("graphql_check.zig");
    _ = @import("graphql_complete.zig");
    _ = @import("graphql_insert.zig");
    _ = @import("grpc.zig");
    _ = @import("history.zig");
    _ = @import("hpack.zig");
    _ = @import("http2.zig");
    _ = @import("protobuf.zig");
    _ = @import("snappy.zig");
    _ = @import("display.zig");
    _ = @import("app.zig");
    _ = @import("entry.zig");
    _ = @import("websocket.zig");
}
