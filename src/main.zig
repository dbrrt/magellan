const std = @import("std");
const zui = @import("zui");
const App = @import("app.zig").App;
const collection = @import("collection.zig");
const bruno = @import("bruno.zig");
const environment = @import("environment.zig");

const usage =
    \\Usage: magellan [url]
    \\       magellan import <folder> [--env <name>] [--var <name>=<value>]...
    \\
    \\An API client for your terminal.
    \\
    \\  -h, --help    Show this help
    \\
    \\import copies a Bruno collection and its environments:
    \\  --env <name>            Fill in this environment, instead of copying them all
    \\  --var <name>=<value>    Set a variable, such as a secret Bruno keeps itself
    \\
    \\Collections are saved in $XDG_DATA_HOME/magellan/collections, or in
    \\~/.local/share/magellan/collections when that is not set. Environments are
    \\in the folder next to it.
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len > 2 and std.mem.eql(u8, args[1], "import")) return importBruno(init, args[2..]);

    var app: App = .init(init.gpa, init.io);
    defer app.deinit();

    const url: ?[]const u8 = if (args.len > 1) args[1] else null;
    if (url) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))
            return std.Io.File.stdout().writeStreamingAll(init.io, usage);
        if (args.len > 2 or std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
    }

    app.home = init.environ_map.get("HOME") orelse "";
    // Requests still work without a place to save them.
    if (openStorage(init, "environments")) |storage| try app.loadEnvironments(storage);
    if (openStorage(init, "collections")) |storage| try app.load(storage);
    if (url) |arg| try app.open(.{ .url = arg });

    zui.run(App, &app, .{ .allocator = init.gpa, .io = init.io }) catch |err| switch (err) {
        error.NotATerminal => {
            std.debug.print("magellan: needs an interactive terminal\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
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
    _ = @import("collection.zig");
    _ = @import("request.zig");
    _ = @import("http.zig");
    _ = @import("graphql.zig");
    _ = @import("grpc.zig");
    _ = @import("hpack.zig");
    _ = @import("http2.zig");
    _ = @import("protobuf.zig");
    _ = @import("display.zig");
    _ = @import("app.zig");
    _ = @import("entry.zig");
}
