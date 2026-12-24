const std = @import("std");
const zui = @import("zui");
const App = @import("app.zig").App;

const usage =
    \\Usage: magellan [url]
    \\
    \\An API client for your terminal.
    \\
    \\  -h, --help    Show this help
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var app: App = .init(init.gpa, init.io);
    defer app.deinit();

    if (args.len > 1) {
        const arg = args[1];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))
            return std.Io.File.stdout().writeStreamingAll(init.io, usage);
        if (args.len > 2 or std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("{s}", .{usage});
            std.process.exit(2);
        }
        try app.open(.{ .url = arg });
    }

    zui.run(App, &app, .{ .allocator = init.gpa, .io = init.io }) catch |err| switch (err) {
        error.NotATerminal => {
            std.debug.print("magellan: needs an interactive terminal\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
}

test {
    _ = @import("http.zig");
    _ = @import("display.zig");
    _ = @import("app.zig");
    _ = @import("entry.zig");
}
