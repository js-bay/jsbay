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
    module.linkSystemLibrary("m", .{});
}

pub fn addQuickJsPatches(build: *std.Build, run: *std.Build.Step.Run) void {
    run.addFileArg(build.path("vendor/quickjs-module-rejection.patch"));
    run.addFileArg(build.path("vendor/quickjs-utf16.patch"));
}

pub fn hashQuickJsPatches(hash: *std.crypto.hash.sha2.Sha256) void {
    hash.update(@embedFile("vendor/quickjs-module-rejection.patch"));
    hash.update(@embedFile("vendor/quickjs-utf16.patch"));
}

pub fn configureToolTestOptions(b: *std.Build, options: *std.Build.Step.Options, executable: std.Build.LazyPath) void {
    const ToolTestScope = enum { all, darwin };
    const scope = b.option(ToolTestScope, "tool-tests", "Repository-tool test scope (all or darwin; default all)") orelse .all;
    options.addOptionPath("executable", executable);
    options.addOption([]const u8, "zig_executable", b.graph.zig_exe);
    options.addOption(bool, "darwin_only", scope == .darwin);
}
