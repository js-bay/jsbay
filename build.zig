const std = @import("std");
const build_support = @import("build_support.zig");

const quickjs_root = "vendor/quickjs";
const quickjs_ng_root = "vendor/quickjs-ng";

pub const Backend = enum {
    quickjs,
    quickjs_ng,
    jsc,
    escargot,
    hermes,
    v8,
    jsvm,
};

pub const linkConsumer = build_support.linkConsumer;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Repository-maintenance commands always run on the build host.  They must never inherit `-Dtarget`, because Apple/Android artifacts are not executable by the machine orchestrating their build.
    const abi_header = b.addTranslateC(.{
        .root_source_file = b.path("include/jsbay.h"),
        .target = b.graph.host,
        .optimize = .Debug,
        .link_libc = true,
    });
    const public_abi = abi_header.createModule();
    const tool = b.addExecutable(.{
        .name = "jsbay-tool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/src/main.zig"),
            .link_libc = true,
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    tool.root_module.addImport("public_abi", public_abi);
    const install_tool = b.addInstallArtifact(tool, .{});
    b.getInstallStep().dependOn(&install_tool.step);
    b.step("install-tool", "Install the host-native repository tool").dependOn(&install_tool.step);
    const tool_run = b.addRunArtifact(tool);
    tool_run.addPassthruArgs();
    b.step("tool", "Run a host-native repository tool").dependOn(&tool_run.step);
    const tool_test_options = b.addOptions();
    build_support.configureToolTestOptions(b, tool_test_options, tool.getEmittedBin());
    const tool_test_module = b.createModule(.{
        .root_source_file = b.path("tools/src/main.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    tool_test_module.link_libc = true;
    tool_test_module.addImport("public_abi", public_abi);
    tool_test_module.addOptions("tool_options", tool_test_options);
    const tool_tests = b.addTest(.{ .root_module = tool_test_module });
    const run_tool_tests = b.addRunArtifact(tool_tests);
    run_tool_tests.step.dependOn(&install_tool.step);
    b.step("test-tools", "Run repository-tool tests").dependOn(&run_tool_tests.step);

    const os = target.result.os.tag;
    const ohos = target.result.abi == .ohos or target.result.abi == .ohoseabi;
    const backend = b.option(Backend, "backend", "JS engine backend (quickjs_ng, quickjs, jsc, escargot, hermes, jsvm, or v8)") orelse .quickjs;
    if (backend == .jsc and os != .macos and os != .ios) {
        std.process.fatal("-Dbackend=jsc requires an Apple target (macOS/iOS) to link JavaScriptCore.framework", .{});
    }
    if (backend == .jsvm and !ohos) {
        std.process.fatal("-Dbackend=jsvm requires an OpenHarmony target (e.g. -Dtarget=aarch64-linux-ohos)", .{});
    }
    const quickjs_gc_stress = b.option(bool, "quickjs-gc-stress", "Force a QuickJS GC before every allocation (QuickJS-NG or QuickJS only)") orelse false;
    const shared = b.option(bool, "shared", "Build shared library instead of static") orelse false;
    const apple_sysroot = b.option([]const u8, "apple-sysroot", "Apple SDK sysroot path for cross-compilation");
    const library_only = b.option(bool, "library-only", "Build/install the library without host-only benchmark or demo executables") orelse false;
    const enable_state_tcas = b.option(bool, "state-tcas", "Include state_tcas model-exploration harnesses and explore gates") orelse (!library_only and b.isRoot());
    const inspector_enabled = b.option(bool, "inspector", "Include the CDP inspector and source-debugger hooks") orelse true;
    const requested_inspector_transport = b.option(bool, "inspector-transport", "Include the optional HTTP/WebSocket inspector transport") orelse true;
    const inspector_transport_enabled = inspector_enabled and requested_inspector_transport;
    const requested_heap_snapshot = b.option(bool, "heap-snapshot", "Include QuickJS heap-reference snapshots") orelse true;
    const heap_snapshot = inspector_enabled and requested_heap_snapshot;
    const bytecode_cache_enabled = b.option(bool, "bytecode-cache", "Include persistent bytecode-cache reads and writes") orelse true;
    const stress_tests = b.option(bool, "stress-tests", "Run tests whose names include stress, including high-load event-loop and timer tests") orelse false;
    const escargot_eval_fault_tests = b.option(bool, "escargot-eval-fault-tests", "Run Escargot eval boundary tests against a test-instrumented bridge object") orelse false;
    // Test-only: exports jsbay_test_trigger_native_fault. NEVER enable for publish / library-only ReleaseFast product builds.
    const fault_injection = b.option(bool, "fault-injection", "Export test-only native fault probe (jsbay_test_trigger_native_fault); default OFF") orelse false;
    const asan = b.option(bool, "asan", "Compile QuickJS/NG C sources with -fsanitize=address for harsh ASan consumers") orelse false;
    const tsan = b.option(bool, "tsan", "Build the engine and package tests, including their C sources, with ThreadSanitizer") orelse false;
    const sanitize_thread: ?bool = if (tsan) true else null;
    const apple_package = b.option(bool, "apple-package", "Build a stripped Apple XCFramework library without Zig error tracing") orelse false;
    const test_filter = b.option([]const u8, "test-filter", "Run tests whose names contain this text");
    const android_sysroot = b.option([]const u8, "android-sysroot", "NDK sysroot whose usr/include provides Bionic headers");
    const android_lib_dir = b.option([]const u8, "android-lib-dir", "Directory of static stubs Zig can resolve while linking a static archive. The NDK clang step links the real Bionic libraries.");
    const ohos_sysroot = b.option([]const u8, "ohos-sysroot", "OpenHarmony native sysroot (the native/sysroot directory from the SDK)");
    const libc_file = b.option([]const u8, "libc-file", "Custom Zig libc paths file for freestanding/embedded cross-compilation");
    const freestanding_include = b.option([]const u8, "freestanding-include", "System C include directory for freestanding/embedded targets (e.g. newlib include)");

    const escargot_install_opt = b.option([]const u8, "escargot-install", "Escargot install prefix (default vendor/escargot-install)");
    const hermes_install_opt = b.option([]const u8, "hermes-install", "Hermes install prefix (default vendor/hermes-install)");
    const v8_install_opt = b.option([]const u8, "v8-install", "V8 install prefix (else JSBAY_V8_INSTALL or /opt/homebrew/opt/v8)");
    const v8_compress_opt = b.option(bool, "v8-compress-pointers", "Override -DV8_COMPRESS_POINTERS when v8-gn.h is absent (default: 64-bit targets)");
    const v8_cppgc_opt = b.option(bool, "v8-cppgc-microtask-queue", "Override -DV8_CPPGC_MICROTASK_QUEUE when v8-gn.h is absent (default: true)");
    const v8_icu_opt = b.option([]const u8, "v8-icu-data", "Override path to V8 icudtl.dat (else JSBAY_V8_ICU_DATA_PATH or <v8-install>/libexec/icudtl.dat)");
    const libstdcxx_opt = b.option([]const u8, "libstdcxx", "Absolute path to libstdc++.a (else JSBAY_LIBSTDCXX); required for -Dbackend=escargot|hermes on Linux and Windows");
    const icu_lib_dir_opt = b.option([]const u8, "icu-lib-dir", "Directory with libicuuc/icui18n/icudata (else JSBAY_ICU_LIB_DIR); required for -Dbackend=hermes");
    const hermes_max_heap = b.option(u64, "hermes-max-heap", "Hermes create-time MaxHeapSize bytes (0=Hermes default 3GiB); EngineConfig.max_heap_size overrides") orelse 0;

    if (quickjs_gc_stress and backend != .quickjs_ng and backend != .quickjs) {
        std.process.fatal("-Dquickjs-gc-stress=true requires -Dbackend=quickjs_ng or -Dbackend=quickjs", .{});
    }
    if (fault_injection and apple_package) {
        std.process.fatal("-Dfault-injection=true must not be combined with -Dapple-package (product packaging)", .{});
    }

    if (backend == .jsvm and ohos_sysroot == null) {
        std.process.fatal("jsvm backend requires -Dohos-sysroot=/path/to/openharmony/native/sysroot", .{});
    }

    const spike_libstdcxx: ?[]const u8 = libstdcxx_opt orelse b.graph.environ_map.get("JSBAY_LIBSTDCXX");
    const spike_icu_lib_dir: ?[]const u8 = icu_lib_dir_opt orelse b.graph.environ_map.get("JSBAY_ICU_LIB_DIR");
    const spike_escargot_install: []const u8 = escargot_install_opt orelse "vendor/escargot-install";
    const spike_hermes_install: []const u8 = hermes_install_opt orelse "vendor/hermes-install";
    const v8_install: []const u8 = v8_install_opt orelse b.graph.environ_map.get("JSBAY_V8_INSTALL") orelse "/opt/homebrew/opt/v8";
    const v8_cfg = resolveV8Config(b, v8_install, v8_compress_opt, v8_cppgc_opt, v8_icu_opt, target, spike_libstdcxx);
    const apple_host = os == .macos or os == .ios;
    if ((backend == .escargot or backend == .hermes) and spike_libstdcxx == null and !apple_host) {
        std.process.fatal("-Dbackend={s} needs -Dlibstdcxx=/path/to/libstdc++.a or JSBAY_LIBSTDCXX on Linux/Windows (Zig must not use libc++)", .{@tagName(backend)});
    }
    if (backend == .hermes and spike_icu_lib_dir == null) {
        std.process.fatal("-Dbackend=hermes needs -Dicu-lib-dir=/path/to/icu/lib or JSBAY_ICU_LIB_DIR", .{});
    }
    if (backend == .escargot or backend == .hermes) {
        const prefix = if (backend == .escargot) spike_escargot_install else spike_hermes_install;
        const stamp_script = b.root.joinString(b.allocator, "scripts/native-prefix-stamp.sh") catch @panic("OOM");
        const install_path = if (std.fs.path.isAbsolute(prefix)) prefix else b.root.joinString(b.allocator, prefix) catch @panic("OOM");
        _ = b.run(&.{ "bash", stamp_script, @tagName(backend), "check", install_path });
    }

    const js_event_loop_dep = b.dependency("js_event_loop", .{
        .target = target,
        .optimize = optimize,
        .@"ohos-sysroot" = if (ohos) ohos_sysroot else null,
    });
    const js_event_loop = js_event_loop_dep.module("js_event_loop");
    const wake_loop = js_event_loop.import_table.get("wake_loop") orelse @panic("js_event_loop must import wake_loop");
    const inspector_dep = b.dependency("inspector", .{ .target = target, .optimize = optimize });
    const inspector = inspector_dep.module("inspector");
    const cdp_transport_dep = if (os == .freestanding) null else b.dependency("cdp_transport", .{
        .target = target,
        .optimize = optimize,
        .@"ohos-sysroot" = if (ohos) ohos_sysroot else null,
    });
    const cdp_transport = if (cdp_transport_dep) |dep| blk: {
        const mod = dep.module("cdp_transport");
        if ((mod.import_table.get("wake_loop") orelse @panic("cdp_transport must import wake_loop")) != wake_loop) {
            @panic("cdp_transport and js_event_loop must share the same wake_loop module instance");
        }
        break :blk mod;
    } else b.createModule(.{
        .root_source_file = b.path("src/platform/freestanding_cdp_transport_stub.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
    });
    const commonjs_dep = b.dependency("commonjs", .{ .target = target, .optimize = optimize });
    const commonjs = commonjs_dep.module("commonjs");
    const hyper_value_dep = b.dependency("hyper_value", .{ .target = target, .optimize = optimize });
    const hyper_value = hyper_value_dep.module("hyper_value");
    _ = b.addModule("js_value", .{
        .root_source_file = b.path("src/abi/js_value.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "hyper_value", .module = hyper_value }},
    });
    const simd_utf_dep = b.dependency("simd_utf", .{ .target = target, .optimize = optimize });
    const simd_utf = simd_utf_dep.module("simd_utf");
    const paged_slab = if (os == .freestanding) b.createModule(.{
        .root_source_file = b.path("libs/paged_slab/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wake_loop", .module = wake_loop }},
    }) else blk: {
        const paged_slab_dep = b.dependency("paged_slab", .{
            .target = target,
            .optimize = optimize,
            .@"ohos-sysroot" = if (ohos) ohos_sysroot else null,
        });
        const mod = paged_slab_dep.module("paged_slab");
        if ((mod.import_table.get("wake_loop") orelse @panic("paged_slab must import wake_loop")) != wake_loop) {
            @panic("paged_slab and js_event_loop must share the same wake_loop module instance");
        }
        break :blk mod;
    };
    const bridge_step = b.step("webkit-to-cdp", "Install the WebKit Inspector Relay bridge");
    if (b.option(bool, "webkit-to-cdp", "Enable the WebKit Inspector Relay bridge") orelse false) {
        if (b.lazyDependency("webkit_to_cdp", .{ .target = target, .optimize = optimize })) |dep| {
            const install = b.addInstallArtifact(dep.artifact("webkit-to-cdp"), .{});
            bridge_step.dependOn(&install.step);
        }
    } else {
        bridge_step.dependOn(&b.addFail("Pass -Dwebkit-to-cdp=true to build the bridge").step);
    }

    const state_tcas_dep = if (enable_state_tcas) b.lazyDependency("state_tcas", .{ .target = target, .optimize = optimize }) else null;
    const state_tcas = if (state_tcas_dep) |dep| dep.module("state_tcas") else null;

    // The checked-in gitlinks are copied into the build cache before patching, leaving both the submodule checkout and an imported source snapshot intact. Prepare QuickJS tree if any packed engine needs it (first QJS-family wins for translate-c).
    const qjs_family: ?Backend = if (backend == .quickjs_ng or backend == .quickjs) backend else null;
    const qjs_root: ?std.Build.LazyPath = if (qjs_family) |fam| switch (fam) {
        .quickjs_ng => preparePatchedQuickJsNg(b, tool),
        .quickjs => preparePatchedQuickJs(b, tool),
        .jsc, .escargot, .hermes, .jsvm, .v8 => null,
    } else null;

    // Build options module passed to source code
    const fingerprint = bytecodeFingerprint(b, target.result, backend, optimize, quickjs_gc_stress, inspector_enabled, heap_snapshot);
    const git_commit = b.option([]const u8, "git-commit", "Git commit recorded by jsbay_engine_version (empty when unknown)") orelse resolveGitCommit(b);
    const build_options = createBuildOptions(b, backend, state_tcas != null, stress_tests, escargot_eval_fault_tests, inspector_enabled, inspector_transport_enabled, heap_snapshot, bytecode_cache_enabled, fault_injection, hermes_max_heap, fingerprint, git_commit, false);

    // Translate quickjs.h once and import it as "qjs".
    const qjs_mod = if (qjs_root) |root| blk: {
        const android = target.result.abi.isAndroid();
        const header = if (qjs_family == .quickjs_ng)
            root.path(b, "quickjs.h")
        else
            b.path("src/backend/quickjs/quickjs_shim.h");
        const translate_c = b.addTranslateC(.{
            .root_source_file = header,
            .target = target,
            .optimize = optimize,
            // -lc on a Darwin host appends the macOS SDK, causing Bionic limits.h to include_next into that SDK and fail translation.
            .link_libc = !android and !ohos and os != .freestanding,
        });
        translate_c.defineCMacro("JSBAY_INSPECTOR", if (inspector_enabled) "1" else "0");
        translate_c.defineCMacro("JSBAY_HEAP_SNAPSHOT", if (heap_snapshot) "1" else "0");
        translate_c.addIncludePath(root);
        if (android) {
            if (android_sysroot) |sysroot| {
                const triple = androidLibTriple(target.result.cpu.arch);
                translate_c.addSystemIncludePath(.{
                    .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }),
                });
                translate_c.addSystemIncludePath(.{
                    .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}),
                });
                // The host SDK can still sit later on the search path. This header ends the limits.h include_next chain before it.
                const limits_stub = b.addWriteFiles();
                _ = limits_stub.add("limits.h",
                    \\#ifndef JSBAY_ANDROID_LIMITS_STUB_H
                    \\#define JSBAY_ANDROID_LIMITS_STUB_H
                    \\#endif
                    \\
                );
                translate_c.addSystemIncludePath(limits_stub.getDirectory());
            }
        }
        if (ohos) {
            if (ohos_sysroot) |sysroot| {
                const triple = ohosLibTriple(target.result.cpu.arch);
                translate_c.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }) });
                translate_c.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
            }
        }
        if (os == .freestanding) {
            translate_c.defineCMacro("wint_t", "unsigned int");
            if (freestanding_include) |inc| {
                translate_c.addSystemIncludePath(.{ .cwd_relative = inc });
            }
        }
        break :blk translate_c.createModule();
    } else null;

    // --- Library (static or shared) ---
    const lib_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = if (os == .freestanding) false else true,
        .strip = if (apple_package) true else null,
        .error_tracing = if (apple_package) false else null,
    });
    wireImports(lib_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
    if (target.result.abi.isAndroid()) {
        if (android_sysroot) |sysroot| {
            const api = target.result.os.version_range.linux.android;
            const triple = androidLibTriple(target.result.cpu.arch);
            // Use the NDK sysroot so native bridges and QuickJS see errno.h and libm from the same API level the .so is linked against.
            lib_module.addSystemIncludePath(.{
                .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }),
            });
            lib_module.addSystemIncludePath(.{
                .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}),
            });
            // A real NDK libm.so in this path gets archived into the static library and corrupts the shared object. Callers pass a directory that contains a static stub instead.
            if (android_lib_dir) |lib_dir| {
                lib_module.addLibraryPath(.{ .cwd_relative = lib_dir });
            } else {
                lib_module.addLibraryPath(.{
                    .cwd_relative = b.fmt("{s}/usr/lib/{s}/{d}", .{ sysroot, triple, api }),
                });
            }
        }
    }

    if (ohos) {
        if (ohos_sysroot) |sysroot| {
            const triple = ohosLibTriple(target.result.cpu.arch);
            lib_module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }) });
            lib_module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
            lib_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib/{s}", .{ sysroot, triple }) });
        }
    }

    // Apple sysroot for cross-compilation (iOS, iOS Simulator, cross-macOS)
    build_support.applyAppleSysroot(b, lib_module, apple_sysroot);

    addPlatformCompatSources(b, lib_module);
    addBackendSources(b, lib_module, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, heap_snapshot, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, false);

    build_support.linkMathLibrary(lib_module, os);
    if (os == .freestanding) {
        lib_module.addCMacro("__INT64", "\"ll\"");
        lib_module.addCMacro("PRId64", "\"lld\"");
        lib_module.addCMacro("PRIu64", "\"llu\"");
        lib_module.addCMacro("PRIx64", "\"llx\"");
        lib_module.addCMacro("PRIX64", "\"llX\"");
        lib_module.addCMacro("PRIi64", "\"lli\"");
        if (freestanding_include) |inc| {
            lib_module.addSystemIncludePath(.{ .cwd_relative = inc });
        }
    }
    const lib = b.addLibrary(.{
        .name = "jsbay",
        .root_module = lib_module,
        .linkage = if (shared) .dynamic else .static,
        .zig_lib_dir = if (os == .ios) prepareIosStdlib(b, tool) else null,
    });
    if (libc_file) |lf| {
        lib.setLibCFile(.{ .cwd_relative = lf });
    }
    if (!shared and (os.isDarwin() or (os == .linux and !target.result.abi.isAndroid() and !ohos) or os == .windows))
        lib.bundle_compiler_rt = true;
    b.installArtifact(lib);

    // Install C header
    b.installFile("include/jsbay.h", "include/jsbay.h");
    for ([_][]const u8{ "jsbay_bytecode.h", "jsbay_sync.h", "jsbay_async.h", "module.modulemap" }) |header| {
        b.installFile(b.fmt("include/{s}", .{header}), b.fmt("include/{s}", .{header}));
    }

    // --- Zig module for consumers ---
    const mod = b.addModule("jsbay", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    wireImports(mod, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
    if (qjs_root) |root| mod.addIncludePath(root);

    // Demos and benchmarks use this repository-private implementation module. It stays out of the public `jsbay` module so product consumers use the typed C ABI or the documented Zig expert modules instead.
    const internal_tools_module = b.createModule(.{
        .root_source_file = b.path("src/internal_tools.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wireImports(internal_tools_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
    if (qjs_root) |root| internal_tools_module.addIncludePath(root);

    // Out-of-tree whitebox suites import this module directly with backend C sources attached so they share a single instance of global runtime state instead of linking `libjsbay` twice.
    const test_api_module = b.addModule("jsbay_test_api", .{
        .root_source_file = b.path("src/test_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wireImports(test_api_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
    if (qjs_root) |root| test_api_module.addIncludePath(root);
    if (ohos) {
        if (ohos_sysroot) |sysroot| {
            const triple = ohosLibTriple(target.result.cpu.arch);
            test_api_module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }) });
            test_api_module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
            test_api_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib/{s}", .{ sysroot, triple }) });
        }
    }
    build_support.applyAppleSysroot(b, test_api_module, apple_sysroot);
    addPlatformCompatSources(b, test_api_module);
    addBackendSources(b, test_api_module, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, heap_snapshot, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, false);
    build_support.linkMathLibrary(test_api_module, os);

    const test_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    wireImports(test_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
    // Engine inspector suites drive loopback sockets through the portable layer used by cdp_transport.
    if (cdp_transport_dep) |dep| test_module.addImport("portable_socket", dep.module("portable_socket"));
    if (state_tcas) |state_tcas_mod| test_module.addImport("state_tcas", state_tcas_mod);

    if (ohos) {
        if (ohos_sysroot) |sysroot| {
            const triple = ohosLibTriple(target.result.cpu.arch);
            test_module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ sysroot, triple }) });
            test_module.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sysroot}) });
            test_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib/{s}", .{ sysroot, triple }) });
        }
    }
    build_support.applyAppleSysroot(b, test_module, apple_sysroot);
    addPlatformCompatSources(b, test_module);
    addBackendSources(b, test_module, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, heap_snapshot, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, escargot_eval_fault_tests);

    const unit_tests = b.addTest(.{
        .root_module = test_module,
        .use_llvm = b.option(bool, "test-llvm", "Use LLVM for engine tests"),
        .filters = if (stress_tests) &.{"stress"} else if (test_filter) |filter| &.{filter} else &.{},
        .zig_lib_dir = if (os == .ios) prepareIosStdlib(b, tool) else null,
    });

    const hermes_windows_dll_dir: ?[]const u8 = if (backend == .hermes and os == .windows)
        b.pathJoin(&.{
            if (std.fs.path.isAbsolute(spike_hermes_install)) spike_hermes_install else b.root.joinString(b.allocator, spike_hermes_install) catch @panic("OOM"),
            "lib",
        })
    else
        null;

    const run_unit_tests = b.addRunArtifact(unit_tests);
    if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(run_unit_tests, dll_dir);
    const test_step = b.step("test", "Run js-bay unit tests");
    test_step.dependOn(&run_unit_tests.step);
    b.step("test-engine", "Run engine tests without independent package suites").dependOn(&run_unit_tests.step);
    b.step("test-compile", "Compile engine tests without running them").dependOn(&unit_tests.step);
    if (backend == .jsc and os == .ios) {
        const install_ios_jsc_tests = b.addInstallArtifact(unit_tests, .{ .dest_sub_path = "jsbay-jsc-tests" });
        b.step("jsc-ios-test-build", "Build the JSC unit-test executable for an iOS Simulator").dependOn(&install_ios_jsc_tests.step);
    }

    // state_tcas + ActiveEngine / host dispatch / real JS queues (filters unit test binary).
    const test_state_tcas_engine_step = b.step("test-state-tcas-engine", "Run state_tcas harnesses over ActiveEngine + host dispatch / JS queues");
    if (state_tcas != null) {
        const state_tcas_engine_tests = b.addTest(.{
            .root_module = test_module,
            .filters = if (test_filter) |filter| &.{filter} else &.{"state_tcas engine"},
        });
        const run_state_tcas_engine = b.addRunArtifact(state_tcas_engine_tests);
        if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(run_state_tcas_engine, dll_dir);
        run_state_tcas_engine.setCwd(b.path("."));
        test_state_tcas_engine_step.dependOn(&run_state_tcas_engine.step);
    } else {
        test_state_tcas_engine_step.dependOn(&b.addFail("state_tcas is disabled; pass -Dstate-tcas=true (with -Dlibrary-only=false)").step);
    }

    if (!stress_tests) {
        const package_test_step = b.step("test-packages", "Run local package suites and cdp_transport tests");
        const js_event_loop_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = js_event_loop_dep.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "js_event_loop", .module = js_event_loop },
                .{ .name = "wake_loop", .module = wake_loop },
            },
        }), .filters = if (test_filter) |filter| &.{filter} else &.{} });
        const run_js_event_loop_package = b.addRunArtifact(js_event_loop_tests);
        test_step.dependOn(&run_js_event_loop_package.step);
        package_test_step.dependOn(&run_js_event_loop_package.step);
        const inspector_tests = build_support.addSimplePackageTest(b, test_step, package_test_step, inspector_dep, "inspector", inspector, target, optimize, true, test_filter, sanitize_thread);
        const transport_tests: ?*std.Build.Step.Compile = if (cdp_transport_dep) |dep| blk: {
            const t = b.addTest(.{
                .root_module = b.createModule(.{
                    .root_source_file = dep.path("src/tests.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .sanitize_thread = sanitize_thread,
                    .imports = &.{
                        .{ .name = "cdp_transport", .module = cdp_transport },
                        .{ .name = "test_client", .module = dep.module("portable_test_client") },
                        .{ .name = "portable_socket", .module = dep.module("portable_socket") },
                        .{ .name = "wake_loop", .module = wake_loop },
                    },
                }),
                .filters = if (test_filter) |filter| &.{filter} else &.{},
            });
            const run_transport_package = b.addRunArtifact(t);
            test_step.dependOn(&run_transport_package.step);
            package_test_step.dependOn(&run_transport_package.step);
            break :blk t;
        } else null;
        const commonjs_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = commonjs_dep.path("src/tests.zig"), .target = target, .optimize = optimize, .sanitize_thread = sanitize_thread }), .filters = if (test_filter) |filter| &.{filter} else &.{} });
        const run_commonjs_package = b.addRunArtifact(commonjs_tests);
        test_step.dependOn(&run_commonjs_package.step);
        package_test_step.dependOn(&run_commonjs_package.step);
        const simd_utf_tests = build_support.addSimplePackageTest(b, test_step, package_test_step, simd_utf_dep, "simd_utf", simd_utf, target, optimize, false, test_filter, sanitize_thread);
        const paged_slab_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("libs/paged_slab/src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "paged_slab", .module = paged_slab },
                .{ .name = "wake_loop", .module = wake_loop },
            },
        }), .filters = if (test_filter) |filter| &.{filter} else &.{} });
        const run_paged_slab_package = b.addRunArtifact(paged_slab_tests);
        test_step.dependOn(&run_paged_slab_package.step);
        package_test_step.dependOn(&run_paged_slab_package.step);
        const fuzz_engine_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        wireImports(fuzz_engine_mod, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
        // Engine inspector suites drive loopback sockets through the portable layer used by cdp_transport.
        if (cdp_transport_dep) |dep| fuzz_engine_mod.addImport("portable_socket", dep.module("portable_socket"));
        if (state_tcas) |state_tcas_mod| fuzz_engine_mod.addImport("state_tcas", state_tcas_mod);
        build_support.applyAppleSysroot(b, fuzz_engine_mod, apple_sysroot);
        fuzz_engine_mod.addCMacro("JSBAY_INSPECTOR", if (inspector_enabled) "1" else "0");
        fuzz_engine_mod.addCMacro("JSBAY_HEAP_SNAPSHOT", if (heap_snapshot) "1" else "0");

        var has_fuzz_c_objs = target.result.abi.isAndroid() or target.result.abi == .ohos or target.result.abi == .ohoseabi;
        switch (backend) {
            .quickjs, .quickjs_ng => has_fuzz_c_objs = true,
            .jsc => if (os == .macos or os == .ios) {
                has_fuzz_c_objs = true;
            },
            else => {},
        }
        const fuzz_c_mod: ?*std.Build.Module = if (has_fuzz_c_objs) blk: {
            const m = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .fuzz = false });
            build_support.applyAppleSysroot(b, m, apple_sysroot);
            addPlatformCompatSources(b, m);
            m.addCMacro("JSBAY_INSPECTOR", if (inspector_enabled) "1" else "0");
            m.addCMacro("JSBAY_HEAP_SNAPSHOT", if (heap_snapshot) "1" else "0");
            break :blk m;
        } else null;
        switch (backend) {
            .quickjs, .quickjs_ng => addOneBackendSources(b, fuzz_c_mod.?, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, escargot_eval_fault_tests),
            .jsc => {
                if (os == .macos or os == .ios) {
                    addOneBackendSources(b, fuzz_c_mod.?, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, escargot_eval_fault_tests);
                    fuzz_engine_mod.linkFramework("JavaScriptCore", .{});
                    fuzz_engine_mod.linkFramework("Foundation", .{});
                } else {
                    fuzz_engine_mod.linkSystemLibrary("JavaScriptCore", .{});
                }
            },
            else => addOneBackendSources(b, fuzz_engine_mod, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, escargot_eval_fault_tests),
        }
        if (fuzz_c_mod) |m| fuzz_engine_mod.linkLibrary(b.addLibrary(.{ .name = "jsbay_fuzz_c", .root_module = m, .linkage = .static }));
        if (transport_tests) |tt| {
            build_support.addFuzzSteps(b, fuzz_engine_mod, unit_tests.use_llvm, unit_tests.zig_lib_dir, test_filter, &.{ js_event_loop_tests, simd_utf_tests, commonjs_tests, inspector_tests, tt });
        } else {
            build_support.addFuzzSteps(b, fuzz_engine_mod, unit_tests.use_llvm, unit_tests.zig_lib_dir, test_filter, &.{ js_event_loop_tests, simd_utf_tests, commonjs_tests, inspector_tests });
        }

        // state_tcas: calendar / toy ducks / real Scheduler+Driver (Timer/Notifier) / Safety-Liveness. Independent of ActiveEngine vendors so it can green without QuickJS checkout. Driver.testing pulls wake_loop.Loop; import wake_loop like js_event_loop package tests.
        const test_state_tcas_step = b.step("test-state-tcas", "Run state_tcas harnesses: calendar / toy+Scheduler+Driver / Safety-Liveness (no ActiveEngine)");
        const check_explore_gates_step = b.step("check-state-tcas-explore-gates", "Ban L2 Ungated / loop.dispatchEvents* in state_tcas explore harnesses");
        if (state_tcas) |state_tcas_mod| {
            const state_tcas_harness = b.addTest(.{
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/tests/state_tcas_harness.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .sanitize_thread = sanitize_thread,
                    .imports = &.{
                        .{ .name = "state_tcas", .module = state_tcas_mod },
                        .{ .name = "js_event_loop", .module = js_event_loop },
                        .{ .name = "wake_loop", .module = wake_loop },
                        .{ .name = "hyper_value", .module = hyper_value },
                        .{ .name = "paged_slab", .module = paged_slab },
                        .{ .name = "engine_handle_codec", .module = b.createModule(.{
                            .root_source_file = b.path("src/abi/engine_handle_codec.zig"),
                            .target = target,
                            .optimize = optimize,
                        }) },
                    },
                }),
                .filters = if (test_filter) |filter| &.{filter} else &.{},
            });
            const run_state_tcas_harness = b.addRunArtifact(state_tcas_harness);
            // Picture lock goldens live under docs/; tests must run from package root.
            run_state_tcas_harness.setCwd(b.path("."));
            test_step.dependOn(&run_state_tcas_harness.step);
            test_state_tcas_step.dependOn(&run_state_tcas_harness.step);

            // CI/process: ban L2 Ungated / loop.dispatchEvents* in explore harness files.
            const gate_check_exe = state_tcas_dep.?.artifact("explore_gate_check");
            const check_explore_gates = b.addRunArtifact(gate_check_exe);
            check_explore_gates.setCwd(b.path("."));
            build_support.addStateTcasExploreGateArgs(check_explore_gates);
            check_explore_gates_step.dependOn(&check_explore_gates.step);
            test_state_tcas_step.dependOn(&check_explore_gates.step);
            // Local `zig build test` must not skip explore gates.
            test_step.dependOn(&check_explore_gates.step);
        } else {
            const fail_step = b.addFail("state_tcas is disabled; pass -Dstate-tcas=true (with -Dlibrary-only=false)");
            test_state_tcas_step.dependOn(&fail_step.step);
            check_explore_gates_step.dependOn(&fail_step.step);
        }
    }

    const dispatch_contract_step = b.step("test-ng-dispatch", "Run QuickJS-NG location-dispatch contract");
    if (backend == .quickjs_ng) {
        const run_dispatch_contract = b.addSystemCommand(&.{"sh"});
        run_dispatch_contract.addFileArg(b.path("tests/quickjs_ng_dispatch_contract.sh"));
        run_dispatch_contract.addDirectoryArg(qjs_root.?);
        dispatch_contract_step.dependOn(&run_dispatch_contract.step);
    } else {
        const unsupported = b.addSystemCommand(&.{ "sh", "-c", "printf '%s\\n' 'test-ng-dispatch requires -Dbackend=quickjs_ng' >&2; exit 1" });
        dispatch_contract_step.dependOn(&unsupported.step);
    }

    const debug_eval_contract_step = b.step("test-ng-debug-eval", "Run QuickJS-NG debugger expression cache contract");
    if (backend == .quickjs_ng and inspector_enabled and inspector_transport_enabled) {
        const contract_build_options = createBuildOptions(b, backend, state_tcas != null, stress_tests, escargot_eval_fault_tests, inspector_enabled, inspector_transport_enabled, heap_snapshot, bytecode_cache_enabled, fault_injection, hermes_max_heap, fingerprint, git_commit, true);
        const contract_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
            .pic = true,
        });
        wireImports(contract_module, contract_build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
        addPlatformCompatSources(b, contract_module);
        addBackendSources(b, contract_module, backend, false, os, qjs_root, true, heap_snapshot, false, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, false);
        contract_module.linkSystemLibrary("m", .{});
        const contract_library = b.addLibrary(.{ .name = "jsbay_debug_eval_contract", .root_module = contract_module, .linkage = .static });
        const consumer_module = b.createModule(.{ .target = target, .optimize = .debug, .link_libc = true });
        consumer_module.addIncludePath(b.path("include"));
        consumer_module.linkSystemLibrary("pthread", .{});
        consumer_module.addCSourceFile(.{ .file = b.path("tests/quickjs_ng_debug_eval_consumer.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        consumer_module.linkLibrary(contract_library);
        const consumer = b.addExecutable(.{ .name = "debug-eval-consumer", .root_module = consumer_module });
        const run_debug_eval_contract = b.addSystemCommand(&.{"node"});
        run_debug_eval_contract.addFileArg(b.path("tests/quickjs_ng_debug_eval_driver.mjs"));
        run_debug_eval_contract.addArg("--bin");
        run_debug_eval_contract.addArtifactArg(consumer);
        debug_eval_contract_step.dependOn(&run_debug_eval_contract.step);
    } else {
        const unsupported = b.addSystemCommand(&.{ "sh", "-c", "printf '%s\\n' 'test-ng-debug-eval requires a single QuickJS-NG backend with inspector transport enabled' >&2; exit 1" });
        debug_eval_contract_step.dependOn(&unsupported.step);
    }

    // An instrumented test-only archive keeps rejection observation out of the distributed ABI while evaluating cases through the normal C API.
    const conformance_module = b.createModule(.{
        .root_source_file = b.path("src/test262_host.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wireImports(conformance_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);
    addPlatformCompatSources(b, conformance_module);
    addBackendSources(b, conformance_module, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, heap_snapshot, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, false);
    const conformance_library = b.addLibrary(.{
        .name = "jsbay_test262",
        .root_module = conformance_module,
        .linkage = .static,
    });
    conformance_library.bundle_compiler_rt = true;
    const install_conformance = b.addInstallArtifact(conformance_library, .{});
    b.step("test262-host", "Build the isolated Test262 C-ABI host archive").dependOn(&install_conformance.step);

    // --- Formatting steps ---
    // Follows the official Zig repository conventions:
    // - `zig build fmt`: in-place formatting of project source files.
    // - `zig build test-fmt` / `check-fmt`: verification mode for CI and pre-commit checks.
    const fmt_paths: []const std.Build.LazyPath = &.{
        b.path("src"),
        b.path("tests"),
        b.path("bench"),
        b.path("examples"),
        b.path("libs"),
        b.path("tools"),
        b.path("build.zig"),
        b.path("build.zig.zon"),
    };

    const fmt_step = b.step("fmt", "Run zig fmt on project source files");
    const fmt = b.addFmt(.{
        .paths = fmt_paths,
        .check = false,
    });
    fmt_step.dependOn(&fmt.step);

    const test_fmt_step = b.step("test-fmt", "Check formatting of project source files");
    const test_fmt = b.addFmt(.{
        .paths = fmt_paths,
        .check = true,
    });
    test_fmt_step.dependOn(&test_fmt.step);

    const check_fmt_step = b.step("check-fmt", "Alias for test-fmt");
    check_fmt_step.dependOn(&test_fmt.step);

    // Cross-platform packaging consumes only the library. Benchmark/demo executables target the developer host and must not be linked as iOS or Android binaries as part of an XCFramework/JNI build.
    if (library_only) return;

    // --- Benchmark executable ---
    // Links the shipped jsbay library via the public C ABI and imports direct native engine bindings for paired overhead baselines.
    const bench_c_headers = b.addWriteFiles();
    const bench_umbrella_h = bench_c_headers.add("jsbay_bench_abi.h",
        \\#include "jsbay.h"
        \\#include "jsbay_async.h"
        \\#include "jsbay_bytecode.h"
        \\
    );
    const bench_abi_tc = b.addTranslateC(.{
        .root_source_file = bench_umbrella_h,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_abi_tc.addIncludePath(b.path("include"));
    const bench_abi_mod = bench_abi_tc.createModule();

    const bench_module = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_module.addImport("jsbay_c_abi", bench_abi_mod);
    bench_module.addIncludePath(b.path("include"));
    bench_module.linkLibrary(lib);
    bench_module.addOptions("build_options", build_options);
    if (qjs_mod) |qjs| {
        bench_module.addImport("qjs", qjs);
        if (backend == .quickjs or backend == .quickjs_ng) {
            if (qjs_root) |root| {
                const c_opt: []const u8 = switch (optimize) {
                    .debug => "-O0",
                    .safe => "-O2",
                    .fast, .small => "-O3",
                };
                bench_module.addIncludePath(root);
                if (backend == .quickjs) bench_module.addIncludePath(b.path("src/backend/quickjs"));
                bench_module.addCSourceFile(.{
                    .file = b.path("bench/native_qjs_ops.c"),
                    .flags = &.{
                        if (backend == .quickjs_ng) "-DJSBAY_QJS_NG=1" else "-DJSBAY_QJS_NG=0",
                        if (inspector_enabled) "-DJSBAY_INSPECTOR=1" else "-DJSBAY_INSPECTOR=0",
                        if (heap_snapshot) "-DJSBAY_HEAP_SNAPSHOT=1" else "-DJSBAY_HEAP_SNAPSHOT=0",
                        "-fwrapv",
                        "-w",
                        c_opt,
                    },
                });
            }
        }
    }
    if (backend == .escargot) {
        addEscargotSources(b, bench_module, spike_escargot_install, spike_libstdcxx, false, os);
    }
    for (lib.root_module.include_dirs.items) |include| switch (include) {
        .framework_path => |p| bench_module.addFrameworkPath(p),
        .framework_path_system => |p| bench_module.addSystemFrameworkPath(p),
        else => {},
    };
    if (backend == .jsc and (os == .macos or os == .ios)) {
        bench_module.linkFramework("JavaScriptCore", .{});
        bench_module.linkFramework("Foundation", .{});
    }
    if (backend == .v8) {
        linkV8Libraries(b, bench_module, v8_cfg, os);
    }

    const bench_exe = b.addExecutable(.{
        .name = b.fmt("bench-{s}", .{@tagName(backend)}),
        .root_module = bench_module,
    });
    if (lib.zig_lib_dir) |compiler_lib| {
        bench_exe.zig_lib_dir = compiler_lib;
        compiler_lib.addStepDependencies(&bench_exe.step);
    }

    const run_bench = b.addRunArtifact(bench_exe);
    if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(run_bench, dll_dir);
    forwardRunArgs(b, run_bench);
    const bench_step = b.step("bench", "Run js-bay benchmarks");
    bench_step.dependOn(&run_bench.step);

    const bench_test_module = b.createModule(.{
        .root_source_file = b.path("bench/harness.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bench_unit_tests = b.addTest(.{
        .root_module = bench_test_module,
    });
    const run_bench_unit_tests = b.addRunArtifact(bench_unit_tests);
    const test_bench_step = b.step("test-bench", "Run benchmark harness unit tests");
    test_bench_step.dependOn(&run_bench_unit_tests.step);
    test_step.dependOn(&run_bench_unit_tests.step);

    const ms_simd_utf = b.dependency("simd_utf", .{ .target = target, .optimize = .ReleaseFast }).module("simd_utf");
    const bit_matrix_mod = b.createModule(.{
        .root_source_file = b.path("src/runtime/bit_matrix.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const ms_bench_module = b.createModule(.{
        .root_source_file = b.path("bench/mechanical_sympathy.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    ms_bench_module.addImport("simd_utf", ms_simd_utf);
    ms_bench_module.addImport("bit_matrix", bit_matrix_mod);
    const ms_bench_exe = b.addExecutable(.{
        .name = "bench-roi",
        .root_module = ms_bench_module,
    });
    const run_ms_bench = b.addRunArtifact(ms_bench_exe);
    if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(run_ms_bench, dll_dir);
    forwardRunArgs(b, run_ms_bench);
    const ms_bench_step = b.step("bench-roi", "Run mechanical sympathy architecture benchmarks");
    ms_bench_step.dependOn(&run_ms_bench.step);

    const bench_compile_step = b.step("bench-compile", "Compile benchmark executables without installing them");
    bench_compile_step.dependOn(&bench_exe.step);
    bench_compile_step.dependOn(&ms_bench_exe.step);

    // --- Inspector demo ---
    // Standalone runnable that starts an engine + CDP inspector and drives the event loop. Used for manual Chrome DevTools testing and as the target of `tests/inspector/e2e.cjs`.
    const demo_module = b.createModule(.{
        .root_source_file = b.path("examples/inspector_demo.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    demo_module.addImport("jsbay_tools", internal_tools_module);
    wireImports(demo_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, qjs_mod);

    addPlatformCompatSources(b, demo_module);
    addBackendSources(b, demo_module, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, heap_snapshot, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, false);

    const demo_exe = b.addExecutable(.{
        .name = b.fmt("inspector-demo-{s}", .{@tagName(backend)}),
        .root_module = demo_module,
    });

    b.installArtifact(demo_exe);

    const run_demo = b.addRunArtifact(demo_exe);
    if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(run_demo, dll_dir);
    forwardRunArgs(b, run_demo);
    const demo_step = b.step("inspector-demo", "Run CDP inspector demo harness");
    demo_step.dependOn(&run_demo.step);

    if (backend != .jsc and inspector_enabled and inspector_transport_enabled) {
        const cdp_test = b.addSystemCommand(&.{"node"});
        cdp_test.addFileArg(b.path("tests/inspector/debugger_driver.cjs"));
        cdp_test.addArtifactArg(demo_exe);
        const cdp_test_step = b.step("test-cdp", "Run CDP breakpoint, paused-frame evaluation, stepping and reconnect tests");
        cdp_test_step.dependOn(&cdp_test.step);
        if (backend == .hermes or backend == .v8) {
            cdp_test.addArg("--typed-console");
            cdp_test.addArg("--native-debugger");
        }
        if (backend == .v8) cdp_test.addArg("--v8-debugger");
        if (backend == .escargot) cdp_test.addArg("--line-breakpoints");
        cdp_test.addFileInput(b.path("tests/inspector/e2e.cjs"));
    }

    // --- Pauseable DevTools owner-thread C embed sample ---
    // Dedicated owner pthread: create → inspector_start → run_loop → destroy. Main/client only calls stop_loop. Prefer -Dbackend=quickjs_ng for Debugger. `--self-test` is the automated smoke; interactive mode waits for stdin.
    if (inspector_enabled and inspector_transport_enabled) {
        const embed_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        embed_module.addCSourceFile(.{
            .file = b.path("examples/debug_owner_embed.c"),
            .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
        });
        embed_module.addIncludePath(b.path("include"));
        embed_module.linkLibrary(lib);
        if (backend == .escargot) {
            // The C-only consumer resolves the static bridge and its native dependencies.
            addEscargotSources(b, embed_module, spike_escargot_install, spike_libstdcxx, false, os);
        } else if (backend == .v8) {
            linkV8Libraries(b, embed_module, v8_cfg, os);
        }
        for (lib.root_module.include_dirs.items) |include| switch (include) {
            .framework_path => |p| embed_module.addFrameworkPath(p),
            .framework_path_system => |p| embed_module.addSystemFrameworkPath(p),
            else => {},
        };
        if (backend == .jsc and (os == .macos or os == .ios)) {
            embed_module.linkFramework("JavaScriptCore", .{});
            embed_module.linkFramework("Foundation", .{});
        }
        const embed_exe = b.addExecutable(.{
            .name = b.fmt("debug-owner-embed-{s}", .{@tagName(backend)}),
            .root_module = embed_module,
        });
        if (lib.zig_lib_dir) |compiler_lib| {
            embed_exe.zig_lib_dir = compiler_lib;
            compiler_lib.addStepDependencies(&embed_exe.step);
        }
        b.installArtifact(embed_exe);

        const run_embed = b.addRunArtifact(embed_exe);
        if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(run_embed, dll_dir);
        forwardRunArgs(b, run_embed);
        const embed_step = b.step("debug-owner-embed", "Run pauseable owner-thread C inspector embed sample");
        embed_step.dependOn(&run_embed.step);

        const embed_self_test = b.addRunArtifact(embed_exe);
        if (hermes_windows_dll_dir) |dll_dir| prependWindowsDllSearchPath(embed_self_test, dll_dir);
        embed_self_test.addArg("--port");
        embed_self_test.addArg("0");
        embed_self_test.addArg("--self-test");
        embed_self_test.expectExitCode(0);
        const embed_test_step = b.step("debug-owner-embed-test", "Smoke-test owner-thread C embed (--self-test)");
        embed_test_step.dependOn(&embed_self_test.step);
    }

    // --- JSC Safari-attachable inspector demo ---
    // Uses JavaScriptCore's built-in WebKit Inspector. The executable requires JSC and Darwin; other configurations do not build this Apple-framework demo.
    if (backend == .jsc and (os == .macos or os == .ios)) {
        const safari_module = b.createModule(.{
            .root_source_file = b.path("examples/jsc_safari_demo.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        build_support.applyAppleSysroot(b, safari_module, apple_sysroot);
        safari_module.addImport("jsbay_tools", internal_tools_module);
        wireImports(safari_module, build_options, wake_loop, js_event_loop, inspector, cdp_transport, commonjs, hyper_value, simd_utf, paged_slab, null);
        addBackendSources(b, safari_module, backend, quickjs_gc_stress, os, qjs_root, inspector_enabled, heap_snapshot, asan, spike_escargot_install, spike_hermes_install, v8_cfg, spike_libstdcxx, spike_icu_lib_dir, false);
        safari_module.linkFramework("JavaScriptCore", .{});
        safari_module.linkFramework("Foundation", .{});
        safari_module.linkFramework("CoreFoundation", .{});
        safari_module.addCSourceFile(.{
            .file = b.path("examples/apple_run_loop.c"),
            .flags = if (apple_sysroot) |sysroot| &.{ "-isysroot", sysroot } else &.{},
        });
        addPlatformCompatSources(b, safari_module);

        const safari_demo = b.addExecutable(.{
            .name = "jsc-safari-demo",
            .root_module = safari_module,
            .zig_lib_dir = if (os == .ios) prepareIosStdlib(b, tool) else null,
        });
        const install_safari_demo = b.addInstallArtifact(safari_demo, .{});
        b.getInstallStep().dependOn(&install_safari_demo.step);
        const safari_build_step = b.step("safari-demo-build", "Build the JSC Safari inspector demo");
        safari_build_step.dependOn(&install_safari_demo.step);
        const run_safari = b.addRunArtifact(safari_demo);
        forwardRunArgs(b, run_safari);
        const safari_step = b.step("safari-demo", "Run JSC Safari-attachable inspector demo (macOS/iOS only)");
        safari_step.dependOn(&run_safari.step);

        if (os == .macos) {
            const safari_loop_test_module = b.createModule(.{
                .root_source_file = b.path("examples/apple_run_loop_tests.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            safari_loop_test_module.linkFramework("CoreFoundation", .{});
            safari_loop_test_module.addCSourceFile(.{
                .file = b.path("examples/apple_run_loop.c"),
                .flags = &.{"-DJSBAY_APPLE_RUN_LOOP_TEST=1"},
            });
            const safari_loop_tests = b.addTest(.{ .root_module = safari_loop_test_module });
            const run_safari_loop_tests = b.addRunArtifact(safari_loop_tests);
            b.step("test-safari-demo-loop", "Test the JSC Safari demo Apple run-loop host").dependOn(&run_safari_loop_tests.step);
            test_step.dependOn(&run_safari_loop_tests.step);
        }
    }
}

fn forwardRunArgs(_: *std.Build, run: *std.Build.Step.Run) void {
    run.addPassthruArgs();
}

fn prepareIosStdlib(b: *std.Build, tool: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addArg("prepare-ios-stdlib");
    run.addFileArg(std.Build.LazyPath.zig_lib.path(b, "std/process.zig"));
    run.addFileInput(std.Build.LazyPath.zig_lib.path(b, "std/std.zig"));
    run.addFileInput(std.Build.LazyPath.zig_lib.path(b, "std/Io/Threaded.zig"));
    return run.addOutputDirectoryArg("zig-ios-lib");
}

/// Copy the pinned QuickJS-NG submodule into the build cache and apply patches.
fn preparePatchedQuickJsNg(b: *std.Build, tool: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addArg("patch-quickjs-ng");
    run.addDirectoryArg(b.path(quickjs_ng_root));
    const out = run.addOutputDirectoryArg("patched-quickjs-ng");
    run.addFileArg(b.path("vendor/quickjs-ng-heap-walk.patch"));
    run.addFileArg(b.path("vendor/quickjs-ng-dataview-native.patch"));
    run.addFileArg(b.path("vendor/quickjs-ng-error-stack-header.patch"));
    run.addFileArg(b.path("vendor/quickjs-ng-debugger.patch"));
    run.addFileArg(b.path("vendor/quickjs-ng-clear-pending-jobs.patch"));
    return out;
}

/// Copy the pinned QuickJS submodule into the build cache and apply patches.
fn preparePatchedQuickJs(b: *std.Build, tool: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addArg("patch-quickjs");
    run.addDirectoryArg(b.path(quickjs_root));
    const out = run.addOutputDirectoryArg("patched-quickjs");
    run.addFileArg(b.path("vendor/quickjs-compat.patch"));
    run.addFileArg(b.path("vendor/quickjs-heap-walk.patch"));
    run.addFileArg(b.path("vendor/quickjs-dataview-native.patch"));
    run.addFileArg(b.path("vendor/quickjs-error-stack-header.patch"));
    run.addFileArg(b.path("vendor/quickjs-debugger.patch"));
    run.addFileArg(b.path("vendor/quickjs-clear-pending-jobs.patch"));
    return out;
}

const V8Config = struct {
    install_prefix: []const u8,
    has_gn_header: bool,
    has_monolith: bool,
    compress_pointers: bool,
    cppgc_microtask_queue: bool,
    icu_data_path: []const u8,
    /// True when the V8 library uses the libc++ ABI (std::__1, Apple/libc++ builds); false for GCC libstdc++ builds (typical on Linux).
    uses_libcxx: bool,
    /// libstdc++ to link for libstdc++ V8 on Linux (-Dlibstdcxx / JSBAY_LIBSTDCXX, else the system libstdc++.so found by the C++ driver).
    libstdcxx: ?[]const u8,
};

fn v8PathExists(b: *std.Build, install_prefix: []const u8, rel: []const u8) bool {
    const joined = std.fs.path.join(b.allocator, &.{ install_prefix, rel }) catch @panic("OOM");
    const resolved = if (std.fs.path.isAbsolute(joined)) joined else b.root.joinString(b.allocator, joined) catch @panic("OOM");
    std.Io.Dir.cwd().access(b.graph.io, resolved, .{}) catch return false;
    return true;
}

/// Detects the C++ standard library ABI of the installed V8 from its exported symbols.
///
/// libc++ mangles std names under std::__1 (St3__1); libstdc++ does not.
fn v8UsesLibcxx(b: *std.Build, install_prefix: []const u8, os: std.Target.Os.Tag) bool {
    if (os == .macos or os == .ios) return true;
    const candidates = [_][]const u8{
        "lib/libv8.so",
        "libexec/libv8.so",
        "lib/libv8_monolith.a",
        "libexec/libv8_monolith.a",
        "lib/libv8.dylib",
        "lib/v8.dll",
        "bin/v8.dll",
    };
    for (candidates) |rel| {
        const joined = std.fs.path.join(b.allocator, &.{ install_prefix, rel }) catch @panic("OOM");
        const resolved = if (std.fs.path.isAbsolute(joined)) joined else b.root.joinString(b.allocator, joined) catch @panic("OOM");
        const data = std.Io.Dir.cwd().readFileAlloc(b.graph.io, resolved, b.allocator, .limited(1 << 31)) catch continue;
        if (std.mem.indexOf(u8, data, "St3__1") != null) return true;
        if (std.mem.indexOf(u8, data, "__cxx11") != null or std.mem.indexOf(u8, data, "St15__exception_ptr") != null) return false;
        // No C++ standard library symbols found: fall back to the platform default below.
        break;
    }
    return os != .linux;
}

fn findSystemLibstdcxx(b: *std.Build) ?[]const u8 {
    var exit_code: u8 = 0;
    for ([_][]const u8{ "g++", "c++", "clang++" }) |driver| {
        const out = b.runAllowFail(&.{ driver, "-print-file-name=libstdc++.so" }, &exit_code, .ignore) catch continue;
        const path = std.mem.trim(u8, out, " \r\n\t");
        if (path.len == 0 or !std.fs.path.isAbsolute(path)) continue;
        std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch continue;
        return b.dupe(path);
    }
    return null;
}

fn resolveV8Config(
    b: *std.Build,
    install_prefix: []const u8,
    compress_opt: ?bool,
    cppgc_opt: ?bool,
    icu_opt: ?[]const u8,
    target: std.Build.ResolvedTarget,
    libstdcxx_opt: ?[]const u8,
) V8Config {
    const has_monolith = v8PathExists(b, install_prefix, "lib/libv8_monolith.a") or
        v8PathExists(b, install_prefix, "libexec/libv8_monolith.a");
    const icu_data_path: []const u8 = icu_opt orelse
        b.graph.environ_map.get("JSBAY_V8_ICU_DATA_PATH") orelse blk: {
        if (v8PathExists(b, install_prefix, "libexec/icudtl.dat")) {
            break :blk b.fmt("{s}/libexec/icudtl.dat", .{install_prefix});
        }
        if (v8PathExists(b, install_prefix, "share/v8/icudtl.dat")) {
            break :blk b.fmt("{s}/share/v8/icudtl.dat", .{install_prefix});
        }
        break :blk "";
    };
    const uses_libcxx = v8UsesLibcxx(b, install_prefix, target.result.os.tag);
    const libstdcxx: ?[]const u8 = if (uses_libcxx) null else (libstdcxx_opt orelse findSystemLibstdcxx(b));
    return .{
        .install_prefix = install_prefix,
        .has_gn_header = v8PathExists(b, install_prefix, "include/v8-gn.h"),
        .has_monolith = has_monolith,
        .compress_pointers = compress_opt orelse (target.result.ptrBitWidth() == 64),
        .cppgc_microtask_queue = cppgc_opt orelse true,
        .icu_data_path = icu_data_path,
        .uses_libcxx = uses_libcxx,
        .libstdcxx = libstdcxx,
    };
}

/// Adds the selected backend's sources.
fn addBackendSources(
    b: *std.Build,
    m: *std.Build.Module,
    tag: Backend,
    quickjs_gc_stress: bool,
    os: std.Target.Os.Tag,
    qjs_root: ?std.Build.LazyPath,
    inspector_enabled: bool,
    heap_snapshot: bool,
    asan: bool,
    escargot_install: []const u8,
    hermes_install: []const u8,
    v8_cfg: V8Config,
    libstdcxx: ?[]const u8,
    icu_lib_dir: ?[]const u8,
    escargot_eval_fault_tests: bool,
) void {
    m.addCMacro("JSBAY_INSPECTOR", if (inspector_enabled) "1" else "0");
    m.addCMacro("JSBAY_HEAP_SNAPSHOT", if (heap_snapshot) "1" else "0");
    addOneBackendSources(b, m, tag, quickjs_gc_stress, os, qjs_root, inspector_enabled, asan, escargot_install, hermes_install, v8_cfg, libstdcxx, icu_lib_dir, escargot_eval_fault_tests);
}

fn addOneBackendSources(
    b: *std.Build,
    m: *std.Build.Module,
    tag: Backend,
    quickjs_gc_stress: bool,
    os: std.Target.Os.Tag,
    qjs_root: ?std.Build.LazyPath,
    inspector_enabled: bool,
    asan: bool,
    escargot_install: []const u8,
    hermes_install: []const u8,
    v8_cfg: V8Config,
    libstdcxx: ?[]const u8,
    icu_lib_dir: ?[]const u8,
    escargot_eval_fault_tests: bool,
) void {
    switch (tag) {
        .quickjs_ng => addQuickJsNgSources(b, m, quickjs_gc_stress, qjs_root.?, asan),
        .quickjs => addQuickJsSources(b, m, quickjs_gc_stress, qjs_root.?, asan),
        .jsc => {
            if (os == .macos or os == .ios) {
                m.linkFramework("JavaScriptCore", .{});
                m.linkFramework("Foundation", .{});
                m.addCSourceFile(.{
                    .file = b.path("src/backend/jsc/module_loader.m"),
                    .flags = &.{
                        "-fobjc-arc",
                        "-Wno-unused-function",
                    },
                });
            } else {
                m.linkSystemLibrary("JavaScriptCore", .{});
            }
        },
        .escargot => addEscargotSources(b, m, escargot_install, libstdcxx, escargot_eval_fault_tests, os),
        .hermes => addHermesSources(b, m, hermes_install, libstdcxx, icu_lib_dir.?, os),
        .jsvm => addJsvmSources(b, m),
        .v8 => addV8Sources(b, m, v8_cfg, inspector_enabled, os),
    }
}

fn addJsvmSources(b: *std.Build, m: *std.Build.Module) void {
    m.addIncludePath(b.path("src/backend/jsvm"));
    m.addCSourceFile(.{
        .file = b.path("src/backend/jsvm/jsvm_bridge.c"),
        .flags = &.{
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Werror",
        },
    });
    m.linkSystemLibrary("jsvm", .{});
}

fn addEscargotSources(b: *std.Build, m: *std.Build.Module, install_prefix: []const u8, libstdcxx: ?[]const u8, eval_fault_tests: bool, os: std.Target.Os.Tag) void {
    // EscargotPublic C bridge + libescargot. Linux: g++/local-exec TLS — Zig's linkSystemLibrary("stdc++") is special-cased to libc++, so link libstdc++.a by path. Darwin: clang++/libc++ with plain TLS (no gcc_s/dl/rt). Windows MinGW links libstdc++.a, libgcc_s.a for emulated TLS, and ws2_32.
    const install: std.Build.LazyPath = if (std.fs.path.isAbsolute(install_prefix)) .{ .cwd_relative = install_prefix } else b.path(install_prefix);
    m.addIncludePath(install.path(b, "include"));
    m.addIncludePath(b.path("src/backend/escargot"));
    const bridge_rel = if (eval_fault_tests) "lib/escargot_bridge_testing.o" else "lib/escargot_bridge.o";
    m.addObjectFile(install.path(b, bridge_rel));
    const libs = [_][]const u8{
        "lib/libescargot.a",
        "lib/libgc-lib.a",
        "lib/liblibbf.a",
        "lib/liblibsimdutf.a",
        "lib/libruntime-icu-binder-static.a",
    };
    for (libs) |rel| {
        m.addObjectFile(install.path(b, rel));
    }
    m.linkSystemLibrary("pthread", .{});
    m.linkSystemLibrary("m", .{});
    if (os == .macos or os == .ios) {
        m.link_libcpp = true;
    } else {
        m.link_libcpp = false;
        m.addObjectFile(.{ .cwd_relative = libstdcxx.? });
        m.linkSystemLibrary("gcc_s", .{});
        // Linux needs dl/rt; Windows MinGW/winpthreads does not provide those system libs.
        if (os == .linux) {
            m.linkSystemLibrary("dl", .{});
            m.linkSystemLibrary("rt", .{});
        } else if (os == .windows) {
            // MinGW thread_local uses emulated TLS from libgcc_s; Zig's default -lgcc_s search path does not provide __emutls_get_address.
            if (mingwLibgccSBesideLibstdcxx(b, libstdcxx.?)) |libgcc_s| {
                m.addObjectFile(.{ .cwd_relative = libgcc_s });
            } else {
                std.process.fatal("-Dbackend=escargot on Windows needs libgcc_s.a beside -Dlibstdcxx (MinGW emulated TLS)", .{});
            }
            // Escargot debugger TCP uses Winsock (WSAPoll / send / recv).
            m.linkSystemLibrary("ws2_32", .{});
        }
    }
}

fn mingwLibgccSBesideLibstdcxx(b: *std.Build, libstdcxx: []const u8) ?[]const u8 {
    const lib_dir = std.fs.path.dirname(libstdcxx) orelse return null;
    const candidate = std.fs.path.join(b.allocator, &.{ lib_dir, "libgcc_s.a" }) catch return null;
    std.Io.Dir.cwd().access(b.graph.io, candidate, .{}) catch return null;
    return candidate;
}

fn prependWindowsDllSearchPath(run: *std.Build.Step.Run, directory: []const u8) void {
    const environ_map = run.getEnvMap();
    const previous = environ_map.get("PATH") orelse "";
    const combined = run.step.owner.fmt("{s};{s}", .{ directory, previous });
    environ_map.put("PATH", combined) catch @panic("OOM");
}

fn linkV8Libraries(b: *std.Build, m: *std.Build.Module, v8_cfg: V8Config, os: std.Target.Os.Tag) void {
    const install: std.Build.LazyPath = if (std.fs.path.isAbsolute(v8_cfg.install_prefix)) .{ .cwd_relative = v8_cfg.install_prefix } else b.path(v8_cfg.install_prefix);
    m.addLibraryPath(install.path(b, "lib"));
    m.addLibraryPath(install.path(b, "libexec"));
    if (os != .windows) {
        m.addRPath(install.path(b, "lib"));
        m.addRPath(install.path(b, "libexec"));
    }
    if (v8_cfg.has_monolith) {
        m.linkSystemLibrary("v8_monolith", .{});
    } else {
        m.linkSystemLibrary("v8", .{});
        m.linkSystemLibrary("v8_libplatform", .{});
        m.linkSystemLibrary("v8_libbase", .{});
    }
    if (v8_cfg.uses_libcxx) {
        m.link_libcpp = true;
    } else {
        // Zig compiles C++ against libc++ and maps -lstdc++ to libc++, so link libstdc++ by path (same approach as Escargot).
        m.link_libcpp = false;
        const libstdcxx = v8_cfg.libstdcxx orelse std.process.fatal("-Dbackend=v8 with a libstdc++ V8 needs libstdc++: pass -Dlibstdcxx=/path/to/libstdc++ or set JSBAY_LIBSTDCXX", .{});
        m.addObjectFile(.{ .cwd_relative = libstdcxx });
        if (os == .linux) m.linkSystemLibrary("gcc_s", .{});
    }
}

/// Compiles one V8 bridge source with the system GCC driver so the object uses the libstdc++ ABI of a libstdc++-built V8.
fn compileV8SourceWithLibstdcxx(b: *std.Build, m: *std.Build.Module, v8_cfg: V8Config, src: []const u8, flags: []const []const u8, inspector_enabled: bool) void {
    const install: std.Build.LazyPath = if (std.fs.path.isAbsolute(v8_cfg.install_prefix)) .{ .cwd_relative = v8_cfg.install_prefix } else b.path(v8_cfg.install_prefix);
    const cmd = b.addSystemCommand(&.{ "g++", "-c", "-fPIC" });
    cmd.addArgs(flags);
    cmd.addArg(if (inspector_enabled) "-DJSBAY_INSPECTOR=1" else "-DJSBAY_INSPECTOR=0");
    cmd.addPrefixedDirectoryArg("-I", b.path("src/backend/v8"));
    cmd.addPrefixedDirectoryArg("-I", install.path(b, "include"));
    cmd.addFileArg(b.path(src));
    // Track bridge headers so edits to them rebuild the g++ object.
    for ([_][]const u8{ "src/backend/v8/v8_bridge.h", "src/backend/v8/v8_compat.h" }) |hdr| cmd.addFileInput(b.path(hdr));
    cmd.addArg("-o");
    const obj = cmd.addOutputFileArg(b.fmt("{s}.o", .{std.fs.path.stem(src)}));
    m.addObjectFile(obj);
}

fn addV8Sources(b: *std.Build, m: *std.Build.Module, v8_cfg: V8Config, inspector_enabled: bool, os: std.Target.Os.Tag) void {
    const install: std.Build.LazyPath = if (std.fs.path.isAbsolute(v8_cfg.install_prefix)) .{ .cwd_relative = v8_cfg.install_prefix } else b.path(v8_cfg.install_prefix);
    m.addIncludePath(b.path("src/backend/v8"));
    m.addIncludePath(install.path(b, "include"));
    var cxx_flags_list: std.ArrayList([]const u8) = .empty;
    cxx_flags_list.appendSlice(b.allocator, &.{ "-std=c++20", "-O2" }) catch @panic("OOM");
    if (v8_cfg.has_gn_header) {
        cxx_flags_list.append(b.allocator, "-DV8_GN_HEADER") catch @panic("OOM");
    } else {
        if (v8_cfg.cppgc_microtask_queue) {
            cxx_flags_list.append(b.allocator, "-DV8_CPPGC_MICROTASK_QUEUE") catch @panic("OOM");
        }
        if (v8_cfg.compress_pointers) {
            cxx_flags_list.append(b.allocator, "-DV8_COMPRESS_POINTERS") catch @panic("OOM");
            cxx_flags_list.append(b.allocator, "-DV8_31BIT_SMIS_ON_64BIT_ARCH") catch @panic("OOM");
        }
    }
    if (v8_cfg.icu_data_path.len > 0) {
        cxx_flags_list.append(b.allocator, b.fmt("-DJSBAY_V8_ICU_DATA_PATH=\"{s}\"", .{v8_cfg.icu_data_path})) catch @panic("OOM");
    }
    if (os == .linux and !v8_cfg.uses_libcxx) {
        // Zig's bundled Clang always compiles C++ against libc++ (std::__1), which cannot link a GCC libstdc++ V8.
        compileV8SourceWithLibstdcxx(b, m, v8_cfg, "src/backend/v8/v8_bridge.cpp", cxx_flags_list.items, inspector_enabled);
        if (inspector_enabled) {
            compileV8SourceWithLibstdcxx(b, m, v8_cfg, "src/backend/v8/v8_inspector.cpp", cxx_flags_list.items, inspector_enabled);
        }
    } else {
        m.addCSourceFile(.{ .file = b.path("src/backend/v8/v8_bridge.cpp"), .flags = cxx_flags_list.items });
        if (inspector_enabled) {
            m.addCSourceFile(.{ .file = b.path("src/backend/v8/v8_inspector.cpp"), .flags = cxx_flags_list.items });
        }
    }
    linkV8Libraries(b, m, v8_cfg, os);
}

fn addHermesSources(b: *std.Build, m: *std.Build.Module, install_prefix: []const u8, libstdcxx: ?[]const u8, icu_lib_dir: []const u8, os: std.Target.Os.Tag) void {
    // Hermes/JSI C bridge as a shared library, not a .o into the Zig binary. Linux: HostFunction throw paths must unwind with GCC libstdc++/libgcc_s that hermesvm.so uses. Darwin: match hermesvm.dylib with libc++. Windows MinGW uses the DLL and libgcc_s.a for emulated TLS.
    const install: std.Build.LazyPath = if (std.fs.path.isAbsolute(install_prefix)) .{ .cwd_relative = install_prefix } else b.path(install_prefix);
    m.addIncludePath(b.path("src/backend/hermes"));
    m.addIncludePath(install.path(b, "include"));
    m.addLibraryPath(install.path(b, "lib"));
    m.addLibraryPath(.{ .cwd_relative = icu_lib_dir });
    if (os != .windows) {
        m.addRPath(install.path(b, "lib"));
        m.addRPath(.{ .cwd_relative = icu_lib_dir });
    }
    m.linkSystemLibrary("hermes_bridge", .{});
    m.linkSystemLibrary("hermesvm", .{});
    m.linkSystemLibrary("jsi", .{});
    m.linkSystemLibrary("icuuc", .{});
    m.linkSystemLibrary("icui18n", .{});
    m.linkSystemLibrary("icudata", .{});
    m.linkSystemLibrary("pthread", .{});
    m.linkSystemLibrary("m", .{});
    if (os == .macos or os == .ios) {
        m.link_libcpp = true;
        m.linkFramework("CoreFoundation", .{});
    } else {
        m.link_libcpp = false;
        m.linkSystemLibrary("gcc_s", .{});
        if (os == .linux) {
            m.linkSystemLibrary("dl", .{});
        } else if (os == .windows) {
            // MinGW emulated TLS lives in libgcc_s.a beside -Dlibstdcxx; Zig's default -lgcc_s search path does not provide __emutls_get_address.
            if (mingwLibgccSBesideLibstdcxx(b, libstdcxx.?)) |libgcc_s| {
                m.addObjectFile(.{ .cwd_relative = libgcc_s });
            } else {
                std.process.fatal("-Dbackend=hermes on Windows needs libgcc_s.a beside -Dlibstdcxx (MinGW emulated TLS)", .{});
            }
        }
    }
}

fn addQuickJsNgSources(b: *std.Build, m: *std.Build.Module, gc_stress: bool, qjs_root: std.Build.LazyPath, asan: bool) void {
    const sources = [_][]const u8{
        "quickjs.c",
        "libregexp.c",
        "libunicode.c",
        "dtoa.c",
        "src/backend/quickjs_common/qjs_wrapper.c",
        "src/backend/quickjs_ng/qjs_wrapper_ng.c",
    };
    addQuickJsCSources(b, m, qjs_root, &sources, "2024-02-14", gc_stress, asan);
}

fn addQuickJsSources(b: *std.Build, m: *std.Build.Module, gc_stress: bool, qjs_root: std.Build.LazyPath, asan: bool) void {
    const sources = [_][]const u8{
        "quickjs.c",
        "libregexp.c",
        "libunicode.c",
        "dtoa.c",
        "cutils.c",
        "src/backend/quickjs_common/qjs_wrapper.c",
        "src/backend/quickjs/qjs_wrapper_quickjs.c",
    };
    addQuickJsCSources(b, m, qjs_root, &sources, "2026-06-04", gc_stress, asan);
    m.addIncludePath(b.path("src/backend/quickjs"));
}

fn addQuickJsCSources(
    b: *std.Build,
    m: *std.Build.Module,
    qjs_root: std.Build.LazyPath,
    sources: []const []const u8,
    version: []const u8,
    gc_stress: bool,
    asan: bool,
) void {
    // Engine source lists and patch scripts stay separate. Only build flags and the narrow, identical C ABI normalization wrapper are shared.
    const c_opt: []const u8 = switch (m.optimize orelse .debug) {
        .debug => "-O0",
        .safe => "-O2",
        .fast, .small => "-O3",
    };
    // ASan instruments QuickJS C and wrappers; the final consumer must link -fsanitize=address.
    const c_flags: []const []const u8 = blk: {
        if (asan and gc_stress)
            break :blk &.{ b.fmt("-DCONFIG_VERSION=\"{s}\"", .{version}), "-DFORCE_GC_AT_MALLOC=1", "-fwrapv", "-w", c_opt, "-fsanitize=address", "-fno-omit-frame-pointer" };
        if (asan)
            break :blk &.{ b.fmt("-DCONFIG_VERSION=\"{s}\"", .{version}), "-fwrapv", "-w", c_opt, "-fsanitize=address", "-fno-omit-frame-pointer" };
        if (gc_stress)
            break :blk &.{ b.fmt("-DCONFIG_VERSION=\"{s}\"", .{version}), "-DFORCE_GC_AT_MALLOC=1", "-fwrapv", "-w", c_opt };
        break :blk &.{ b.fmt("-DCONFIG_VERSION=\"{s}\"", .{version}), "-fwrapv", "-w", c_opt };
    };
    for (sources) |src| {
        m.addCSourceFile(.{
            .file = if (std.mem.startsWith(u8, src, "src/")) b.path(src) else qjs_root.path(b, src),
            .flags = c_flags,
        });
    }
    m.addIncludePath(qjs_root);
    m.addIncludePath(b.path("src/backend/quickjs_common"));
}

fn addPlatformCompatSources(b: *std.Build, m: *std.Build.Module) void {
    if (m.resolved_target.?.result.abi.isAndroid()) {
        m.addCSourceFile(.{ .file = b.path("src/platform/android_compat.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror", "-O2" } });
    }
    const abi = m.resolved_target.?.result.abi;
    if (abi == .ohos or abi == .ohoseabi) {
        m.addCSourceFile(.{ .file = b.path("src/platform/ohos_compat.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror", "-O2" } });
    }
}

/// Cache identity follows the pinned engine, patches, target and compiler options.
fn packageVersionFromZon() []const u8 {
    const zon = @embedFile("build.zig.zon");
    const key = ".version = \"";
    const start = std.mem.indexOf(u8, zon, key) orelse std.process.fatal("build.zig.zon missing .version", .{});
    const value_start = start + key.len;
    const end = std.mem.indexOfScalar(u8, zon[value_start..], '"') orelse std.process.fatal("build.zig.zon .version missing closing quote", .{});
    return zon[value_start..][0..end];
}

fn resolveGitCommit(b: *std.Build) []const u8 {
    const root = b.root.root_dir.path orelse ".";
    switch (b.runFallible(&.{ "git", "-C", root, "rev-parse", "HEAD" }, .{
        .stderr_behavior = .ignore,
        .stdout_limit = .limited(128),
    })) {
        .success => |stdout| {
            const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
            if (trimmed.len == 0) return "";
            for (trimmed) |c| {
                const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
                if (!ok) return "";
            }
            return trimmed;
        },
        else => return "",
    }
}

fn bytecodeFingerprint(b: *std.Build, target: std.Target, backend: Backend, optimize: std.builtin.OptimizeMode, gc_stress: bool, inspector_enabled: bool, heap_snapshot: bool) []const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("js-bay-bytecode-cache-v1\x00");
    hash.update(@embedFile("build.zig.zon"));
    hash.update(@embedFile("build.zig"));
    hash.update(@embedFile("tools/src/repository.zig"));
    hash.update(@embedFile("src/backend/quickjs_common/qjs_wrapper.c"));
    hash.update(@embedFile("src/backend/quickjs_common/jsbay_qjs_heap.inc"));
    hash.update(@embedFile("src/backend/quickjs_common/jsbay_qjs_debug.inc"));
    hash.update(@embedFile("src/script/cjs_wrapper.zig"));
    hash.update(@embedFile("src/script/typed_eval.zig"));
    switch (backend) {
        .quickjs => {
            hashQuickJsSources(&hash, "vendor/quickjs", false);
            hash.update(@embedFile("vendor/quickjs-compat.patch"));
            hash.update(@embedFile("vendor/quickjs-heap-walk.patch"));
            hash.update(@embedFile("vendor/quickjs-dataview-native.patch"));
            hash.update(@embedFile("vendor/quickjs-error-stack-header.patch"));
            hash.update(@embedFile("vendor/quickjs-debugger.patch"));
            hash.update(@embedFile("vendor/quickjs-clear-pending-jobs.patch"));
            hash.update(@embedFile("src/backend/quickjs/quickjs_shim.h"));
            hash.update(@embedFile("src/backend/quickjs/qjs_wrapper_quickjs.c"));
            hash.update(@embedFile("src/backend/quickjs/bytecode.zig"));
            hash.update(@embedFile("src/backend/quickjs_common/bytecode.zig"));
        },
        .quickjs_ng => {
            hashQuickJsSources(&hash, "vendor/quickjs-ng", true);
            hash.update(@embedFile("vendor/quickjs-ng-heap-walk.patch"));
            hash.update(@embedFile("vendor/quickjs-ng-dataview-native.patch"));
            hash.update(@embedFile("vendor/quickjs-ng-error-stack-header.patch"));
            hash.update(@embedFile("vendor/quickjs-ng-debugger.patch"));
            hash.update(@embedFile("vendor/quickjs-ng-clear-pending-jobs.patch"));
            hash.update(@embedFile("src/backend/quickjs_ng/qjs_wrapper_ng.c"));
            hash.update(@embedFile("src/backend/quickjs_ng/bytecode.zig"));
            hash.update(@embedFile("src/backend/quickjs_common/bytecode.zig"));
        },
        .jsc => {},
        .escargot, .hermes, .jsvm, .v8 => {},
    }
    const triple = target.zigTriple(b.allocator) catch @panic("out of memory");
    hash.update(b.fmt("\x00{s}\x00{s}\x00{s}\x00{s}\x00{}\x00{}\x00{}", .{
        @tagName(backend), triple, target.cpu.model.name, @tagName(optimize), gc_stress, inspector_enabled, heap_snapshot,
    }));
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const encoded = std.fmt.bytesToHex(digest, .lower);
    return b.allocator.dupe(u8, &encoded) catch @panic("out of memory");
}

fn hashQuickJsSources(hash: *std.crypto.hash.sha2.Sha256, comptime root: []const u8, comptime ng: bool) void {
    inline for (.{ "quickjs.h", "quickjs.c", "quickjs-opcode.h", "quickjs-atom.h", "libregexp.c", "libregexp.h", "libregexp-opcode.h", "libunicode.c", "libunicode.h", "libunicode-table.h", "dtoa.c", "dtoa.h", "cutils.h", "list.h" }) |file| {
        hash.update(@embedFile(root ++ "/" ++ file));
    }
    if (ng) {
        inline for (.{ "quickjs-c-atomics.h", "builtin-array-fromasync.h", "builtin-iterator-zip.h", "builtin-iterator-zip-keyed.h" }) |file| {
            hash.update(@embedFile(root ++ "/" ++ file));
        }
    } else {
        hash.update(@embedFile(root ++ "/cutils.c"));
    }
}

fn androidLibTriple(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        .arm => "arm-linux-androideabi",
        .x86 => "i686-linux-android",
        else => @panic("unsupported Android architecture"),
    };
}

fn ohosLibTriple(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "aarch64-linux-ohos",
        .x86_64 => "x86_64-linux-ohos",
        .arm => "arm-linux-ohos",
        else => @panic("unsupported OpenHarmony architecture"),
    };
}

/// Only identical module imports belong here. Sources, target/link setup, test dependencies and private tooling imports remain explicit at their call sites.
fn wireImports(module: *std.Build.Module, options: *std.Build.Step.Options, wake_loop: *std.Build.Module, event_loop: *std.Build.Module, inspector: *std.Build.Module, transport: *std.Build.Module, commonjs: *std.Build.Module, hyper_value: *std.Build.Module, simd_utf: *std.Build.Module, paged_slab: *std.Build.Module, qjs: ?*std.Build.Module) void {
    module.addOptions("build_options", options);
    module.addImport("wake_loop", wake_loop);
    module.addImport("js_event_loop", event_loop);
    module.addImport("inspector", inspector);
    module.addImport("cdp_transport", transport);
    module.addImport("commonjs", commonjs);
    module.addImport("hyper_value", hyper_value);
    module.addImport("simd_utf", simd_utf);
    module.addImport("paged_slab", paged_slab);
    if (qjs) |mod| module.addImport("qjs", mod);
}

fn createBuildOptions(
    b: *std.Build,
    backend: Backend,
    state_tcas_enabled: bool,
    stress_tests: bool,
    escargot_eval_fault_tests: bool,
    inspector_enabled: bool,
    inspector_transport_enabled: bool,
    heap_snapshot: bool,
    bytecode_cache_enabled: bool,
    fault_injection: bool,
    hermes_max_heap: u64,
    fingerprint: []const u8,
    git_commit: []const u8,
    debug_eval_contract_probe: bool,
) *std.Build.Step.Options {
    const opts = b.addOptions();
    opts.addOption(Backend, "backend", backend);
    opts.addOption(bool, "state_tcas", state_tcas_enabled);
    opts.addOption(bool, "stress_tests", stress_tests);
    opts.addOption(bool, "escargot_eval_fault_tests", escargot_eval_fault_tests);
    opts.addOption(bool, "inspector", inspector_enabled);
    opts.addOption(bool, "inspector_transport", inspector_transport_enabled);
    opts.addOption(bool, "heap_snapshot", heap_snapshot);
    opts.addOption(bool, "bytecode_cache", bytecode_cache_enabled);
    opts.addOption(bool, "fault_injection", fault_injection);
    opts.addOption(u64, "hermes_max_heap", hermes_max_heap);
    opts.addOption([]const u8, "bytecode_fingerprint", fingerprint);
    opts.addOption([]const u8, "package_version", packageVersionFromZon());
    opts.addOption([]const u8, "git_commit", git_commit);
    opts.addOption([]const u8, "backend_name", @tagName(backend));
    opts.addOption(bool, "debug_eval_contract_probe", debug_eval_contract_probe);
    return opts;
}
