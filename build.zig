const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zui_dep = b.dependency("zui", .{
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "magellan",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zui", .module = zui_dep.module("zui") },
            },
        }),
    });

    // The logo is drawn while building, so ziglet runs on the host and
    // neither it nor its fonts end up in the binary.
    const ziglet_dep = b.dependency("ziglet", .{ .target = b.graph.host });
    const draw_logo = b.addRunArtifact(ziglet_dep.artifact("ziglet"));
    draw_logo.addArgs(&.{ "-f", "small", "-w", "80", "Magellan" });
    exe.root_module.addAnonymousImport("logo", .{
        .root_source_file = draw_logo.captureStdOut(.{}),
    });
    exe.root_module.addAnonymousImport("tls_h2", .{ .root_source_file = tlsWithAlpn(b) });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run Magellan");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// gRPC servers require the client to ask for HTTP/2 during the TLS handshake,
/// which `std.crypto.tls.Client` cannot do. This is that file with the one
/// extension added, so everything else follows the installed Zig.
fn tlsWithAlpn(b: *std.Build) std.Build.LazyPath {
    const path = b.graph.zig_lib_directory.join(b.allocator, &.{ "std", "crypto", "tls", "Client.zig" }) catch @panic("OOM");
    const source = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(1 << 20)) catch |err|
        std.process.fatal("cannot read {s}: {t}", .{ path, err });
    const with_std = replaceOnce(b, source, "@import(\"../../std.zig\")", "@import(\"std\")");
    const patched = replaceOnce(b, with_std, "tls.extension(.psk_key_exchange_modes,", "tls.extension(.application_layer_protocol_negotiation, array(u16, u8, \"\\x02h2\".*)) ++ " ++
        "tls.extension(.psk_key_exchange_modes,");
    return b.addWriteFiles().add("tls_h2.zig", patched);
}

fn replaceOnce(b: *std.Build, text: []const u8, old: []const u8, new: []const u8) []const u8 {
    if (std.mem.count(u8, text, old) != 1)
        std.process.fatal("this Zig's std.crypto.tls.Client changed, so tlsWithAlpn in build.zig needs an update", .{});
    return std.mem.replaceOwned(u8, b.allocator, text, old, new) catch @panic("OOM");
}
