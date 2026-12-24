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
