const std = @import("std");

pub fn add(b: *std.Build, test_step: *std.Build.Step, target: anytype, optimize: anytype, test_filter: ?[]const u8, dependencies: anytype, modules: anytype) void {
    const package_test_step = b.step("test-packages", "Run independent package suites");
    const use_llvm = b.option(bool, "package-test-llvm", "Use LLVM for independent package test executables");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};

    const zev_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.zev.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zev", .module = modules.zev }},
    }), .filters = filters });
    const run_zev_package = b.addRunArtifact(zev_tests);
    test_step.dependOn(&run_zev_package.step);
    package_test_step.dependOn(&run_zev_package.step);

    const js_event_loop_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.js_event_loop.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "js_event_loop", .module = modules.js_event_loop },
            .{ .name = "zev", .module = modules.zev },
        },
    }), .filters = filters });
    const run_js_event_loop_package = b.addRunArtifact(js_event_loop_tests);
    test_step.dependOn(&run_js_event_loop_package.step);
    package_test_step.dependOn(&run_js_event_loop_package.step);

    const inspector_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.inspector.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "inspector", .module = modules.inspector }},
    }), .filters = filters });
    const run_inspector_package = b.addRunArtifact(inspector_tests);
    test_step.dependOn(&run_inspector_package.step);
    package_test_step.dependOn(&run_inspector_package.step);

    const transport_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.inspector_transport.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "inspector_transport", .module = modules.inspector_transport },
            .{ .name = "test_client", .module = dependencies.inspector_transport.module("portable_test_client") },
            .{ .name = "portable_socket", .module = dependencies.inspector_transport.module("portable_socket") },
            .{ .name = "zev", .module = modules.zev },
        },
    }), .filters = filters });
    const run_transport_package = b.addRunArtifact(transport_tests);
    test_step.dependOn(&run_transport_package.step);
    package_test_step.dependOn(&run_transport_package.step);

    const bytecode_cache_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.bytecode_cache.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "bytecode_cache", .module = modules.bytecode_cache }},
    }), .filters = filters });
    const run_bytecode_cache_package = b.addRunArtifact(bytecode_cache_tests);
    test_step.dependOn(&run_bytecode_cache_package.step);
    package_test_step.dependOn(&run_bytecode_cache_package.step);

    const commonjs_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.commonjs.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    }), .filters = filters });
    const run_commonjs_package = b.addRunArtifact(commonjs_tests);
    test_step.dependOn(&run_commonjs_package.step);
    package_test_step.dependOn(&run_commonjs_package.step);

    const hyper_box_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.hyper_box.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "hyper_box", .module = modules.hyper_box }},
    }), .filters = filters });
    const run_hyper_box_package = b.addRunArtifact(hyper_box_tests);
    test_step.dependOn(&run_hyper_box_package.step);
    package_test_step.dependOn(&run_hyper_box_package.step);

    const cmph_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.cmph.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "cmph", .module = modules.cmph }},
    }), .filters = filters });
    const run_cmph_package = b.addRunArtifact(cmph_tests);
    test_step.dependOn(&run_cmph_package.step);
    package_test_step.dependOn(&run_cmph_package.step);

    const simd_utf_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.simd_utf.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "simd_utf", .module = modules.simd_utf }},
    }), .filters = filters });
    const run_simd_utf_package = b.addRunArtifact(simd_utf_tests);
    test_step.dependOn(&run_simd_utf_package.step);
    package_test_step.dependOn(&run_simd_utf_package.step);

    const debug_gate_tests = b.addTest(.{ .use_llvm = use_llvm, .root_module = b.createModule(.{
        .root_source_file = dependencies.debug_gate.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "debug_gate", .module = modules.debug_gate }},
    }), .filters = filters });
    const run_debug_gate_package = b.addRunArtifact(debug_gate_tests);
    test_step.dependOn(&run_debug_gate_package.step);
    package_test_step.dependOn(&run_debug_gate_package.step);
}
