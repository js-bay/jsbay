const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ohos_sysroot = b.option([]const u8, "ohos-sysroot", "OpenHarmony native sysroot (the native/sysroot directory from the SDK)");
    const ohos = target.result.abi == .ohos or target.result.abi == .ohoseabi;
    const wake_loop = b.dependency("wake_loop", .{
        .target = target,
        .optimize = optimize,
        .@"ohos-sysroot" = if (ohos) ohos_sysroot else null,
    }).module("wake_loop");
    const inspector = b.dependency("inspector", .{
        .target = target,
        .optimize = optimize,
    }).module("inspector");
    const portable_socket = b.addModule("portable_socket", .{
        .root_source_file = b.path("src/portable_socket.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (target.result.os.tag == .windows) {
        portable_socket.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    }
    const test_client = b.addModule("portable_test_client", .{
        .root_source_file = b.path("src/test_client.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "portable_socket", .module = portable_socket }},
    });
    const transport = b.addModule("inspector_transport", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wake_loop", .module = wake_loop },
            .{ .name = "inspector", .module = inspector },
            .{ .name = "portable_socket", .module = portable_socket },
        },
    });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "wake_loop", .module = wake_loop },
                .{ .name = "inspector_transport", .module = transport },
                .{ .name = "test_client", .module = test_client },
                .{ .name = "portable_socket", .module = portable_socket },
            },
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run inspector HTTP/WebSocket transport tests").dependOn(&run_tests.step);
    b.step("test-build", "Compile inspector HTTP/WebSocket transport tests without running them").dependOn(&tests.step);

    const fmt_step = b.step("fmt", "Run zig fmt on inspector_transport package source files");
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("src"),
            b.path("build.zig"),
            b.path("build.zig.zon"),
        },
        .check = false,
    });
    fmt_step.dependOn(&fmt.step);

    const test_fmt_step = b.step("test-fmt", "Check formatting of inspector_transport package source files");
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
