//! Regression tests for target-specific release build arguments.
const std = @import("std");
const sdk = @import("sdk.zig");
const support = @import("distribution_test_support.zig");

const testing = std.testing;
const Dir = std.Io.Dir;

test "test_library_build_accepts_empty_and_explicit_targets_with_runner_bash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const cwd = try support.root(a, io);
    const fixture = try support.temp(a, io, "jsbay-release-runner");
    defer Dir.cwd().deleteTree(io, fixture) catch {};
    const cases = [_]struct { job: []const u8, arch: []const u8, backend: []const u8, target: []const u8, apple: bool }{
        .{ .job = "build-libs-linux", .arch = "linux-x86_64", .backend = "quickjs_ng", .target = "x86_64-linux-gnu", .apple = false },
        .{ .job = "build-libs-linux", .arch = "linux-aarch64", .backend = "quickjs", .target = "aarch64-linux-gnu", .apple = false },
        .{ .job = "build-libs-macos", .arch = "macos-aarch64", .backend = "quickjs_ng", .target = "aarch64-macos.11.0", .apple = true },
        .{ .job = "build-libs-macos", .arch = "macos-x86_64", .backend = "quickjs", .target = "x86_64-macos.11.0", .apple = true },
        .{ .job = "build-libs-macos", .arch = "macos-x86_64", .backend = "jsc", .target = "x86_64-macos.11.0", .apple = true },
    };
    const zig = try support.join(a, fixture, &.{"zig"});
    const xcrun = try support.join(a, fixture, &.{"xcrun"});
    const args = try support.join(a, fixture, &.{"args.txt"});
    try support.executable(a, io, fixture, zig, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$ZIG_ARGS_FILE\"\n");
    try support.executable(a, io, fixture, xcrun, "#!/bin/sh\nprintf '%s\\n' \"$FAKE_APPLE_SDK\"\n");
    const env_path = try support.pathEnv(a, fixture);
    const zig_args_env = try std.fmt.allocPrint(a, "ZIG_ARGS_FILE={s}", .{args});
    const apple_sdk_env = try std.fmt.allocPrint(a, "FAKE_APPLE_SDK={s}", .{fixture});
    const apple_sysroot_arg = try std.fmt.allocPrint(a, "-Dapple-sysroot={s}", .{fixture});
    for (cases) |case| {
        const script_extract = try std.fmt.allocPrint(
            a,
            "require 'yaml'; job = YAML.load_file(ARGV.fetch(0)).fetch('jobs').fetch('{s}'); row = job.fetch('strategy').fetch('matrix').fetch('include').find {{ |r| r['arch'] == '{s}' && r['target'] == '{s}' }}; raise 'missing matrix leg' unless row; step = job.fetch('steps').find {{ |s| s['name'] == 'Build library {s} (${{{{ matrix.arch }}}})' }}; raise 'missing step' unless step; puts step.fetch('run').gsub('${{{{ matrix.arch }}}}', row.fetch('arch')).gsub('${{{{ matrix.target }}}}', row.fetch('target'))",
            .{ case.job, case.arch, case.target, case.backend },
        );
        var extracted = try support.mustRun(a, io, cwd, &.{ "ruby", "-e", script_extract, ".github/workflows/release.yml" });
        defer extracted.deinit();
        var out = try sdk.run(a, io, &.{ "env", env_path, zig_args_env, apple_sdk_env, "bash", "-euo", "pipefail", "-c", extracted.result.stdout }, cwd);
        defer out.deinit();
        try testing.expect(out.succeeded());
        const recorded = try support.read(a, io, fixture, &.{"args.txt"});
        try support.contains(recorded, try std.fmt.allocPrint(a, "-Dtarget={s}", .{case.target}));
        if (case.apple) try support.contains(recorded, apple_sysroot_arg) else try support.notContains(recorded, "-Dapple-sysroot=");
        try support.contains(recorded, try std.fmt.allocPrint(a, "-Dbackend={s}", .{case.backend}));
    }
}
