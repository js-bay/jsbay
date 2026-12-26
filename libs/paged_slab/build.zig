const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ohos_sysroot = b.option([]const u8, "ohos-sysroot", "OpenHarmony native sysroot (the native/sysroot directory from the SDK)");
    const ohos = target.result.abi == .ohos or target.result.abi == .ohoseabi;

    const zev = b.dependency("zev", .{
        .target = target,
        .optimize = optimize,
        .@"ohos-sysroot" = if (ohos) ohos_sysroot else null,
    }).module("zev");

    const paged_slab = b.addModule("paged_slab", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zev", .module = zev },
        },
    });

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "paged_slab", .module = paged_slab },
                .{ .name = "zev", .module = zev },
            },
        }),
    });
    b.step("test", "Run paged_slab package tests").dependOn(&b.addRunArtifact(tests).step);

    const bench_exe = b.addExecutable(.{
        .name = "paged_slab_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{
                .{ .name = "paged_slab", .module = paged_slab },
            },
        }),
    });
    b.step("bench", "Run paged_slab package benchmarks").dependOn(&b.addRunArtifact(bench_exe).step);

    const test_fmt = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("build.zig"), b.path("build.zig.zon") },
        .check = true,
    });
    b.step("test-fmt", "Check formatting of paged_slab files").dependOn(&test_fmt.step);
}
