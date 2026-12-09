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

test "test_pack_desktop_lib_stages_notices_and_requires_github_output" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const cwd = try support.root(a, io);
    const fixture = try support.temp(a, io, "jsbay-pack-desktop");
    defer Dir.cwd().deleteTree(io, fixture) catch {};

    const work = try support.join(a, fixture, &.{"repo"});
    const runner_temp = try support.join(a, fixture, &.{"runner-temp"});
    const gh_output = try support.join(a, fixture, &.{"github-output.txt"});
    var prep = try support.mustRun(a, io, cwd, &.{ "mkdir", "-p", try support.join(a, work, &.{ "zig-out", "lib" }), try support.join(a, work, &.{"include"}), try support.join(a, work, &.{ "tests", "ci" }), runner_temp });
    defer prep.deinit();
    try support.write(io, try support.join(a, work, &.{ "zig-out", "lib", "libjsbay.a" }), "archive");
    for ([_][]const u8{ "jsbay.h", "jsbay_bytecode.h", "jsbay_sync.h", "jsbay_async.h", "module.modulemap" }) |hdr| {
        try support.write(io, try support.join(a, work, &.{ "include", hdr }), "// hdr\n");
    }
    try support.write(io, try support.join(a, work, &.{"LICENSE"}), "MIT\n");
    try support.write(io, try support.join(a, work, &.{"THIRD_PARTY_NOTICES.md"}), "Notices\n");
    try support.write(io, try support.join(a, work, &.{ "tests", "ci", "pack-desktop-lib.sh" }), try support.read(a, io, cwd, &.{ "tests", "ci", "pack-desktop-lib.sh" }));
    try support.write(io, gh_output, "");

    var missing_temp = try sdk.run(a, io, &.{ "env", "-u", "RUNNER_TEMP", try std.fmt.allocPrint(a, "GITHUB_OUTPUT={s}", .{gh_output}), "bash", "tests/ci/pack-desktop-lib.sh", "0.1.4", "linux-x86_64", "quickjs_ng", "deadbeef" }, work);
    defer missing_temp.deinit();
    try testing.expect(!missing_temp.succeeded());
    try testing.expectEqualStrings("", try support.read(a, io, fixture, &.{"github-output.txt"}));
    try testing.expectError(error.FileNotFound, Dir.cwd().access(io, try support.join(a, work, &.{"jsbay-0.1.4-linux-x86_64-quickjs_ng.tar.gz"}), .{}));

    var missing_out = try sdk.run(a, io, &.{ "env", "-u", "GITHUB_OUTPUT", try std.fmt.allocPrint(a, "RUNNER_TEMP={s}", .{runner_temp}), "bash", "tests/ci/pack-desktop-lib.sh", "0.1.4", "linux-x86_64", "quickjs_ng", "deadbeef" }, work);
    defer missing_out.deinit();
    try testing.expect(!missing_out.succeeded());
    try testing.expectError(error.FileNotFound, Dir.cwd().access(io, try support.join(a, work, &.{"jsbay-0.1.4-linux-x86_64-quickjs_ng.tar.gz"}), .{}));

    var ok = try support.mustRun(a, io, work, &.{ "env", try std.fmt.allocPrint(a, "RUNNER_TEMP={s}", .{runner_temp}), try std.fmt.allocPrint(a, "GITHUB_OUTPUT={s}", .{gh_output}), "bash", "tests/ci/pack-desktop-lib.sh", "0.1.4", "linux-x86_64", "quickjs_ng", "deadbeef" });
    defer ok.deinit();
    var members = try support.mustRun(a, io, work, &.{ "tar", "-tzf", "jsbay-0.1.4-linux-x86_64-quickjs_ng.tar.gz" });
    defer members.deinit();
    for ([_][]const u8{ "jsbay-0.1.4-linux-x86_64-quickjs_ng/LICENSE", "jsbay-0.1.4-linux-x86_64-quickjs_ng/THIRD_PARTY_NOTICES.md", "jsbay-0.1.4-linux-x86_64-quickjs_ng/VERSION", "jsbay-0.1.4-linux-x86_64-quickjs_ng/lib/libjsbay.a", "jsbay-0.1.4-linux-x86_64-quickjs_ng/include/jsbay.h" }) |entry| {
        try support.contains(members.result.stdout, entry);
    }
    try support.contains(try support.read(a, io, fixture, &.{"github-output.txt"}), "name=jsbay-0.1.4-linux-x86_64-quickjs_ng");
}

test "test_crash_isolation_stage_script_creates_missing_workers_dir" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const cwd = try support.root(a, io);
    const fixture = try support.temp(a, io, "jsbay-harmony-stage");
    defer Dir.cwd().deleteTree(io, fixture) catch {};

    var prep = try support.mustRun(a, io, cwd, &.{ "mkdir", "-p", try support.join(a, fixture, &.{ "tests", "harmony-sdk", "hap-crash-isolation", "entry", "src", "main", "ets", "pages" }) });
    defer prep.deinit();
    try support.write(io, try support.join(a, fixture, &.{ "tests", "harmony-sdk", "CrashIsolation.ets" }), "// page\n");
    try support.write(io, try support.join(a, fixture, &.{ "tests", "harmony-sdk", "CrashIsolationWorker.ets" }), "// worker\n");
    try support.write(io, try support.join(a, fixture, &.{ "tests", "harmony-sdk", "stage-crash-isolation-sources.sh" }), try support.read(a, io, cwd, &.{ "tests", "harmony-sdk", "stage-crash-isolation-sources.sh" }));

    var staged = try support.mustRun(a, io, fixture, &.{ "bash", "tests/harmony-sdk/stage-crash-isolation-sources.sh" });
    defer staged.deinit();
    try testing.expectEqualStrings("// page\n", try support.read(a, io, fixture, &.{ "tests", "harmony-sdk", "hap-crash-isolation", "entry", "src", "main", "ets", "pages", "CrashIsolation.ets" }));
    try testing.expectEqualStrings("// worker\n", try support.read(a, io, fixture, &.{ "tests", "harmony-sdk", "hap-crash-isolation", "entry", "src", "main", "ets", "workers", "CrashIsolationWorker.ets" }));
}
