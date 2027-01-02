const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ohos_sysroot = b.option([]const u8, "ohos-sysroot", "OpenHarmony native sysroot (the native/sysroot directory from the SDK)");
    const ohos = target.result.abi == .ohos or target.result.abi == .ohoseabi;
    const wake_loop_dep = b.dependency("wake_loop", .{
        .target = target,
        .optimize = optimize,
        // Match the transport dependency options so Zig shares one wake_loop module.
        .tsan = false,
        .@"ohos-sysroot" = if (ohos) ohos_sysroot else null,
    });
    const wake_loop = if (target.result.os.tag == .freestanding) blk: {
        const wake_native = b.createModule(.{
            .root_source_file = b.path("src/freestanding_wake_native.zig"),
            .target = target,
            .optimize = optimize,
        });
        break :blk b.createModule(.{
            .root_source_file = wake_loop_dep.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wake_native", .module = wake_native }},
        });
    } else wake_loop_dep.module("wake_loop");
    const js_event_loop = b.addModule("js_event_loop", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
    });
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .link_libc = true,
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "js_event_loop", .module = js_event_loop },
            .{ .name = "wake_loop", .module = wake_loop },
        },
    }) });
    b.step("test", "Run JS event-loop package tests").dependOn(&b.addRunArtifact(tests).step);

    const fmt_step = b.step("fmt", "Run zig fmt on js_event_loop package source files");
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("src"),
            b.path("build.zig"),
            b.path("build.zig.zon"),
        },
        .check = false,
    });
    fmt_step.dependOn(&fmt.step);

    const test_fmt_step = b.step("test-fmt", "Check formatting of js_event_loop package source files");
    const test_fmt = b.addFmt(.{
        .paths = &.{
            b.path("src"),
            b.path("build.zig"),
            b.path("build.zig.zon"),
        },
        .check = true,
    });
    test_fmt_step.dependOn(&test_fmt.step);

    const check_fmt_step = b.step("check-fmt", "Alias for test-fmt");
    check_fmt_step.dependOn(&test_fmt.step);
}
