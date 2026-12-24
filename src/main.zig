const std = @import("std");
const zui = @import("zui");
const App = @import("app.zig").App;
const collection = @import("collection.zig");

const usage =
    \\Usage: magellan [url]
    \\
    \\An API client for your terminal.
    \\
    \\  -h, --help    Show this help
    \\
    \\Collections are saved in $XDG_DATA_HOME/magellan/collections, or in
    \\~/.local/share/magellan/collections when that is not set.
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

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

    // Requests still work without a place to save them.
    if (dataPath(init)) |path| {
        if (collection.Storage.open(init.gpa, init.io, path)) |storage|
            try app.load(storage)
        else |err|
            std.debug.print("magellan: cannot open {s}: {t}\n", .{ path, err });
    }
    if (url) |arg| try app.open(.{ .url = arg });

    zui.run(App, &app, .{ .allocator = init.gpa, .io = init.io }) catch |err| switch (err) {
        error.NotATerminal => {
            std.debug.print("magellan: needs an interactive terminal\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
}

fn dataPath(init: std.process.Init) ?[]const u8 {
    const arena = init.arena.allocator();
    const base, const rest = blk: {
        if (init.environ_map.get("XDG_DATA_HOME")) |path| {
            if (std.fs.path.isAbsolute(path)) break :blk .{ path, "" };
        }
        const home = init.environ_map.get("HOME") orelse return null;
        break :blk .{ home, ".local/share" };
    };
    return std.fs.path.join(arena, &.{ base, rest, "magellan", "collections" }) catch null;
}

test {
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
