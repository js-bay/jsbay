const std = @import("std");

/// Link the public module and core with the compiler configuration they require.
pub fn linkConsumer(consumer: *std.Build.Step.Compile, dependency: *std.Build.Dependency) void {
    const core = dependency.artifact("jsbay");
    consumer.root_module.addImport("jsbay", dependency.module("jsbay"));
    consumer.root_module.linkLibrary(core);
    for (core.root_module.include_dirs.items) |include| switch (include) {
        .framework_path => |path| consumer.root_module.addFrameworkPath(path),
        .framework_path_system => |path| consumer.root_module.addSystemFrameworkPath(path),
        else => {},
    };
    for (core.root_module.lib_paths.items) |path| consumer.root_module.addLibraryPath(path);
    if (core.zig_lib_dir) |compiler_lib| {
        consumer.zig_lib_dir = compiler_lib;
        compiler_lib.addStepDependencies(&consumer.step);
    }
}

pub fn linkMathLibrary(module: *std.Build.Module, os: std.Target.Os.Tag) void {
    if (os == .windows) return;
    if (os == .freestanding) return;
    module.linkSystemLibrary("m", .{});
}

pub fn configureToolTestOptions(b: *std.Build, options: *std.Build.Step.Options, executable: std.Build.LazyPath) void {
    const ToolTestScope = enum { all, darwin };
    const scope = b.option(ToolTestScope, "tool-tests", "Repository-tool test scope (all or darwin; default all)") orelse .all;
    options.addOptionPath("executable", executable);
    options.addOption([]const u8, "zig_executable", b.graph.zig_exe);
    options.addOption(bool, "darwin_only", scope == .darwin);
}

pub fn addStateTcasExploreGateArgs(check_explore_gates: *std.Build.Step.Run) void {
    const explore_harnesses = [_][]const u8{
        "src/tests/state_tcas_calendar_harness.zig",             "src/tests/state_tcas_engine_harness.zig",
        "src/tests/state_tcas_event_loop_harness.zig",           "src/tests/state_tcas_harness.zig",
        "src/tests/state_tcas_js_event_loop_driver_harness.zig", "src/tests/state_tcas_js_event_loop_harness.zig",
        "src/tests/state_tcas_scheduler_run_turn_harness.zig",   "src/tests/state_tcas_engine_timer_cancel_harness.zig",
        "src/tests/state_tcas_monitor_harness.zig",              "src/tests/state_tcas_tla_harness.zig",
    };
    for (explore_harnesses) |harness_path| {
        check_explore_gates.addArgs(&.{
            "--path",            harness_path,
            "--forbid",          "Ungated",
            "--forbid",          "dispatchEventsUngated",
            "--forbid",          "dispatchEventsLimited",
            "--forbid",          ".loop.dispatchEvents",
            "--forbid",          ".loop.dispatch",
            "--ignore-comments", "--rule-end",
        });
    }
    check_explore_gates.addArgs(&.{
        "--path", "src/tests/state_tcas_engine_harness.zig",               "--forbid", "explore.bfs(", "--ignore-comments", "--rule-end",
        "--path", "src/tests/state_tcas_engine_timer_cancel_harness.zig",  "--forbid", "explore.bfs(", "--ignore-comments", "--rule-end",
        "--path", "src/tests/state_tcas_js_event_loop_driver_harness.zig", "--forbid", "explore.bfs(", "--ignore-comments", "--rule-end",
    });
}

pub fn applyAppleSysroot(b: *std.Build, mod: *std.Build.Module, apple_sysroot: ?[]const u8) void {
    const sysroot = apple_sysroot orelse return;
    mod.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
    mod.addFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sysroot}) });
    mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sysroot}) });
}

pub fn addSimplePackageTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    package_test_step: *std.Build.Step,
    dep: *std.Build.Dependency,
    mod_name: []const u8,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    link_libc: bool,
    test_filter: ?[]const u8,
    sanitize_thread: ?bool,
) *std.Build.Step.Compile {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = dep.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = if (link_libc) true else null,
            .sanitize_thread = sanitize_thread,
            .imports = &.{.{ .name = mod_name, .module = mod }},
        }),
        .filters = if (test_filter) |filter| &.{filter} else &.{},
    });
    const run = b.addRunArtifact(tests);
    test_step.dependOn(&run.step);
    package_test_step.dependOn(&run.step);
    return tests;
}

pub fn addFuzzSteps(
    b: *std.Build,
    test_module: *std.Build.Module,
    use_llvm: ?bool,
    zig_lib_dir: ?std.Build.LazyPath,
    test_filter: ?[]const u8,
    package_fuzz_targets: []const *std.Build.Step.Compile,
) void {
    const fuzz_filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{"fuzz "};
    const engine_fuzz = b.addTest(.{
        .root_module = test_module,
        .use_llvm = use_llvm,
        .filters = fuzz_filters,
        .zig_lib_dir = zig_lib_dir,
    });
    const run_engine_fuzz = b.addRunArtifact(engine_fuzz);
    b.step("fuzz", "Run engine fuzz tests (pass --fuzz=N for coverage-guided fuzzing)").dependOn(&run_engine_fuzz.step);

    const fuzz_packages = b.step("fuzz-packages", "Run pure-Zig package fuzz tests (pass --fuzz=N for coverage-guided fuzzing)");
    for (package_fuzz_targets) |pkg_test| {
        const fuzz_bin = b.addTest(.{
            .root_module = pkg_test.root_module,
            .filters = fuzz_filters,
        });
        fuzz_packages.dependOn(&b.addRunArtifact(fuzz_bin).step);
    }
}
