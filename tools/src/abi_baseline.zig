//! Public C ABI / Zig export baseline (v0.1.4) and internal c_allocator ratchet checks.
const std = @import("std");

const Dir = std.Io.Dir;

/// Public C ABI symbols shipped in v0.1.4 headers. Removing or renaming any entry is a breaking change.
pub const baseline_c_symbols = [_][]const u8{
    "jsbay_async_cancel",
    "jsbay_async_complete",
    "jsbay_available_backends",
    "jsbay_engine_attach_loop",
    "jsbay_engine_begin_shutdown",
    "jsbay_engine_bind",
    "jsbay_engine_bind_sync",
    "jsbay_engine_cancel",
    "jsbay_engine_capabilities",
    "jsbay_engine_clear_interrupt",
    "jsbay_engine_compile_bytecode",
    "jsbay_engine_create",
    "jsbay_engine_create_with_limits",
    "jsbay_engine_create_with_options",
    "jsbay_engine_destroy",
    "jsbay_engine_destroy_generation",
    "jsbay_engine_detach_loop",
    "jsbay_engine_evaluate",
    "jsbay_engine_get_admission_class",
    "jsbay_engine_get_memory_usage",
    "jsbay_engine_get_resource_usage",
    "jsbay_engine_global",
    "jsbay_engine_inspector_start",
    "jsbay_engine_inspector_stop",
    "jsbay_engine_is_destroyed",
    "jsbay_engine_is_suspended",
    "jsbay_engine_list",
    "jsbay_engine_loop_status",
    "jsbay_engine_post_fence",
    "jsbay_engine_post_gc",
    "jsbay_engine_post_script",
    "jsbay_engine_request_interrupt",
    "jsbay_engine_request_interrupt_for_generation",
    "jsbay_engine_resume",
    "jsbay_engine_run_bytecode",
    "jsbay_engine_run_gc",
    "jsbay_engine_run_loop",
    "jsbay_engine_set_admission_class",
    "jsbay_engine_set_error_observer",
    "jsbay_engine_set_event_handler",
    "jsbay_engine_set_execution_budget",
    "jsbay_engine_set_execution_time_limit",
    "jsbay_engine_set_memory_limit",
    "jsbay_engine_set_resource_limits",
    "jsbay_engine_shutdown_status",
    "jsbay_engine_snapshot",
    "jsbay_engine_stop_loop",
    "jsbay_engine_suspend",
    "jsbay_engine_version",
    "jsbay_engine_with_generation_scope",
    "jsbay_engine_with_value_scope",
    "jsbay_free_bytes",
    "jsbay_free_utf16",
    "jsbay_library_backend",
    "jsbay_library_capabilities",
    "jsbay_promise_create",
    "jsbay_promise_settle",
    "jsbay_resource_global_usage",
    "jsbay_sync_complete",
    "jsbay_value_call",
    "jsbay_value_call_0",
    "jsbay_value_call_1",
    "jsbay_value_call_2",
    "jsbay_value_call_3",
    "jsbay_value_call_4",
    "jsbay_value_construct",
    "jsbay_value_copy_buffer",
    "jsbay_value_delete",
    "jsbay_value_get",
    "jsbay_value_has",
    "jsbay_value_instance_of",
    "jsbay_value_keys",
    "jsbay_value_new_array",
    "jsbay_value_new_array_buffer",
    "jsbay_value_new_array_buffer_no_copy",
    "jsbay_value_new_bool",
    "jsbay_value_new_error",
    "jsbay_value_new_json",
    "jsbay_value_new_number",
    "jsbay_value_new_object",
    "jsbay_value_new_sso_string",
    "jsbay_value_new_string",
    "jsbay_value_new_string_utf16",
    "jsbay_value_null",
    "jsbay_value_release",
    "jsbay_value_retain",
    "jsbay_value_set",
    "jsbay_value_to_bool",
    "jsbay_value_to_json",
    "jsbay_value_to_number",
    "jsbay_value_to_sso_utf8",
    "jsbay_value_to_utf16",
    "jsbay_value_to_utf8",
    "jsbay_value_type",
    "jsbay_value_undefined",
};

/// Top-level public Zig exports shipped in v0.1.4 `src/root.zig`.
pub const baseline_root_exports = [_][]const u8{
    "multi_pack",
    "types",
    "value",
    "backend",
    "dispatch",
    "host",
    "listeners",
    "reference",
    "promise",
    "external",
    "atoms",
    "errors",
    "bytecode",
    "tsfn",
    "runtime_control",
    "buffers",
    "cjs",
    "weakcb",
    "symbol",
    "host_object",
    "quickjs_host",
    "qjs",
    "native_handle",
    "inspector",
    "jsc_remote_inspector",
    "async_bridge",
    "bit_matrix",
    "cmph",
    "simd_utf",
    "c_api",
};

const baseline_c_api_types = [_][]const u8{
    "Utf8",                 "Utf16",           "Utf16Buffer",       "Bytes",
    "EvalOptions",          "VersionInfo",     "BackendC",          "CapabilityFlags",
    "EngineCapabilitiesC",  "MemoryUsageC",    "Callback",          "Finalize",
    "NativeSyncStart",      "LoopTask",        "LoopSchedule",      "LoopCancel",
    "LogHandler",           "bridge_atoms",    "ResourceLimitsC",   "ResourceUsageC",
    "ResourceGlobalUsageC", "AdmissionClassC", "InstanceSnapshotC", "SyncPayloadKindC",
    "EngineCreateOptionsC", "NativeTask",      "postTask",          "TsfnHandle",
    "acquire",              "call",            "release",
};

const AllocatorLimit = struct {
    path: []const u8,
    max: usize,
};

/// Per-file non-comment `c_allocator` occurrence caps for internal production Zig files (excludes `src/c_api.zig` and tests). Counts may shrink; never increase or introduce new files.
const baseline_c_allocator_limits = [_]AllocatorLimit{
    .{ .path = "libs/bytecode_cache/src/root.zig", .max = 2 },
    .{ .path = "libs/inspector/src/await_promise_qjs.zig", .max = 9 },
    .{ .path = "libs/inspector/src/core.zig", .max = 1 },
    .{ .path = "libs/inspector/src/debugger_cdp.zig", .max = 15 },
    .{ .path = "libs/inspector/src/exceptions.zig", .max = 2 },
    .{ .path = "libs/inspector/src/heap.zig", .max = 21 },
    .{ .path = "libs/inspector/src/native_cdp.zig", .max = 5 },
    .{ .path = "libs/inspector/src/profiler.zig", .max = 28 },
    .{ .path = "libs/inspector/src/remote_object.zig", .max = 9 },
    .{ .path = "libs/inspector/src/runtime_eval.zig", .max = 4 },
    .{ .path = "libs/inspector/src/runtime_objects.zig", .max = 10 },
    .{ .path = "libs/inspector/src/state.zig", .max = 2 },
    .{ .path = "libs/js_event_loop/src/host_wake.zig", .max = 2 },
    .{ .path = "libs/js_event_loop/src/native_sync.zig", .max = 8 },
    .{ .path = "src/abi/api_async.zig", .max = 15 },
    .{ .path = "src/abi/api_bind.zig", .max = 8 },
    .{ .path = "src/abi/host_value.zig", .max = 1 },
    .{ .path = "src/abi/packed_api_value.zig", .max = 1 },
    .{ .path = "src/abi/spike_host_abi.zig", .max = 18 },
    .{ .path = "src/abi/value_operation.zig", .max = 4 },
    .{ .path = "src/backend/console_timers.zig", .max = 10 },
    .{ .path = "src/backend/escargot.zig", .max = 3 },
    .{ .path = "src/backend/escargot/c_api.zig", .max = 2 },
    .{ .path = "src/backend/escargot/console.zig", .max = 7 },
    .{ .path = "src/backend/escargot/host_object.zig", .max = 10 },
    .{ .path = "src/backend/escargot/lifecycle.zig", .max = 2 },
    .{ .path = "src/backend/escargot/module.zig", .max = 3 },
    .{ .path = "src/backend/escargot/native_handle.zig", .max = 5 },
    .{ .path = "src/backend/escargot/timers.zig", .max = 3 },
    .{ .path = "src/backend/escargot/value.zig", .max = 4 },
    .{ .path = "src/backend/hermes.zig", .max = 3 },
    .{ .path = "src/backend/hermes/bytecode.zig", .max = 3 },
    .{ .path = "src/backend/hermes/c_api.zig", .max = 2 },
    .{ .path = "src/backend/hermes/console.zig", .max = 7 },
    .{ .path = "src/backend/hermes/host_object.zig", .max = 10 },
    .{ .path = "src/backend/hermes/lifecycle.zig", .max = 4 },
    .{ .path = "src/backend/hermes/module.zig", .max = 3 },
    .{ .path = "src/backend/hermes/native_handle.zig", .max = 5 },
    .{ .path = "src/backend/hermes/timers.zig", .max = 4 },
    .{ .path = "src/backend/hermes/value.zig", .max = 4 },
    .{ .path = "src/backend/jsc/async_hooks.zig", .max = 6 },
    .{ .path = "src/backend/jsc/backtrace.zig", .max = 12 },
    .{ .path = "src/backend/jsc/buffers.zig", .max = 2 },
    .{ .path = "src/backend/jsc/cjs.zig", .max = 2 },
    .{ .path = "src/backend/jsc/common.zig", .max = 7 },
    .{ .path = "src/backend/jsc/console.zig", .max = 6 },
    .{ .path = "src/backend/jsc/datatypes.zig", .max = 3 },
    .{ .path = "src/backend/jsc/error_handling.zig", .max = 3 },
    .{ .path = "src/backend/jsc/external.zig", .max = 2 },
    .{ .path = "src/backend/jsc/host_abi.zig", .max = 18 },
    .{ .path = "src/backend/jsc/host_object.zig", .max = 11 },
    .{ .path = "src/backend/jsc/lifecycle.zig", .max = 2 },
    .{ .path = "src/backend/jsc/module.zig", .max = 6 },
    .{ .path = "src/backend/jsc/native_handle.zig", .max = 4 },
    .{ .path = "src/backend/jsc/object_intrinsics.zig", .max = 1 },
    .{ .path = "src/backend/jsc/remote_inspector.zig", .max = 2 },
    .{ .path = "src/backend/jsc/timers.zig", .max = 1 },
    .{ .path = "src/backend/jsc/value.zig", .max = 2 },
    .{ .path = "src/backend/jsc/weak.zig", .max = 4 },
    .{ .path = "src/backend/quickjs/console.zig", .max = 23 },
    .{ .path = "src/backend/quickjs/host.zig", .max = 1 },
    .{ .path = "src/backend/quickjs_common/buffers.zig", .max = 3 },
    .{ .path = "src/backend/quickjs_common/bytecode.zig", .max = 7 },
    .{ .path = "src/backend/quickjs_common/cjs.zig", .max = 7 },
    .{ .path = "src/backend/quickjs_common/collections.zig", .max = 4 },
    .{ .path = "src/backend/quickjs_common/exception.zig", .max = 13 },
    .{ .path = "src/backend/quickjs_common/exception_format.zig", .max = 10 },
    .{ .path = "src/backend/quickjs_common/exec_state.zig", .max = 6 },
    .{ .path = "src/backend/quickjs_common/host_abi.zig", .max = 17 },
    .{ .path = "src/backend/quickjs_common/host_object.zig", .max = 2 },
    .{ .path = "src/backend/quickjs_common/jobs.zig", .max = 6 },
    .{ .path = "src/backend/quickjs_common/lifecycle.zig", .max = 4 },
    .{ .path = "src/backend/quickjs_common/module.zig", .max = 16 },
    .{ .path = "src/backend/quickjs_common/symbol.zig", .max = 2 },
    .{ .path = "src/backend/quickjs_common/value.zig", .max = 3 },
    .{ .path = "src/backend/quickjs_common/weakcb.zig", .max = 4 },
    .{ .path = "src/backend/quickjs_ng/console.zig", .max = 22 },
    .{ .path = "src/backend_dispatch.zig", .max = 11 },
    .{ .path = "src/engine.zig", .max = 10 },
    .{ .path = "src/inspector/async_stack.zig", .max = 24 },
    .{ .path = "src/inspector/console_tap.zig", .max = 1 },
    .{ .path = "src/inspector/debugger.zig", .max = 58 },
    .{ .path = "src/inspector/root.zig", .max = 1 },
    .{ .path = "src/multi_pack.zig", .max = 2 },
    .{ .path = "src/runtime/async_bridge.zig", .max = 2 },
    .{ .path = "src/runtime/dispatch.zig", .max = 5 },
    .{ .path = "src/runtime/engine_thread.zig", .max = 28 },
    .{ .path = "src/runtime/engine_thread_result.zig", .max = 6 },
    .{ .path = "src/runtime/engine_thread_value.zig", .max = 6 },
    .{ .path = "src/runtime/execution_cpu.zig", .max = 3 },
    .{ .path = "src/runtime/host.zig", .max = 4 },
    .{ .path = "src/runtime/instance_map.zig", .max = 1 },
    .{ .path = "src/runtime/resource_limits.zig", .max = 1 },
    .{ .path = "src/runtime/runtime_control_registry.zig", .max = 3 },
    .{ .path = "src/runtime/runtime_observation.zig", .max = 1 },
    .{ .path = "src/runtime/submission.zig", .max = 8 },
    .{ .path = "src/runtime/timers.zig", .max = 2 },
    .{ .path = "src/runtime/tsfn.zig", .max = 16 },
    .{ .path = "src/script/bytecode.zig", .max = 2 },
    .{ .path = "src/script/cache.zig", .max = 7 },
    .{ .path = "src/script/cjs/adapter.zig", .max = 23 },
    .{ .path = "src/script/typed_bytecode.zig", .max = 9 },
    .{ .path = "src/script/typed_eval.zig", .max = 12 },
    .{ .path = "src/value/buffers.zig", .max = 9 },
    .{ .path = "src/value/native_args.zig", .max = 1 },
    .{ .path = "src/value/registry.zig", .max = 37 },
    .{ .path = "src/value/weakcb.zig", .max = 5 },
};

pub fn checkBaselineHeaders(symbols: *const std.StringHashMap(void)) !void {
    var failed = false;
    for (baseline_c_symbols) |sym| {
        if (!symbols.contains(sym)) {
            failed = true;
            std.debug.print("missing v0.1.4 baseline C symbol: {s}\n", .{sym});
        }
    }
    if (failed) return error.PolicyFailure;
}

fn collectPubDecls(allocator: std.mem.Allocator, source: []const u8, top_level_only: bool) !std.StringHashMap(void) {
    var present = std.StringHashMap(void).init(allocator);
    errdefer present.deinit();
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = if (top_level_only)
            std.mem.trimEnd(u8, raw_line, "\r")
        else
            std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "pub ")) continue;
        var rest = line["pub ".len..];
        if (std.mem.startsWith(u8, rest, "inline ")) rest = rest["inline ".len..];
        rest = if (std.mem.startsWith(u8, rest, "const "))
            rest["const ".len..]
        else if (std.mem.startsWith(u8, rest, "fn "))
            rest["fn ".len..]
        else if (std.mem.startsWith(u8, rest, "var "))
            rest["var ".len..]
        else
            continue;
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
        if (end > 0) try present.put(rest[0..end], {});
    }
    return present;
}

pub fn checkRootExportsSource(allocator: std.mem.Allocator, source: []const u8) !void {
    var present = try collectPubDecls(allocator, source, true);
    defer present.deinit();
    var failed = false;
    for (baseline_root_exports) |name| {
        if (!present.contains(name)) {
            failed = true;
            std.debug.print("missing v0.1.4 baseline Zig root export: {s}\n", .{name});
        }
    }
    if (failed) return error.PolicyFailure;
}

fn isHeaderOnlyBaselineSymbol(sym: []const u8) bool {
    for ([_][]const u8{
        "jsbay_async_cancel",
        "jsbay_async_complete",
        "jsbay_engine_cancel",
        "jsbay_engine_with_value_scope",
        "jsbay_promise_create",
        "jsbay_promise_settle",
        "jsbay_value_call_0",
        "jsbay_value_call_1",
        "jsbay_value_call_2",
        "jsbay_value_call_3",
        "jsbay_value_call_4",
        "jsbay_value_new_sso_string",
        "jsbay_value_to_sso_utf8",
    }) |excluded| if (std.mem.eql(u8, sym, excluded)) return true;
    return false;
}

pub fn checkNestedExportsSource(allocator: std.mem.Allocator, root_source: []const u8, bridge_source: []const u8) !void {
    var root_decls = try collectPubDecls(allocator, root_source, false);
    defer root_decls.deinit();
    var bridge_decls = try collectPubDecls(allocator, bridge_source, false);
    defer bridge_decls.deinit();
    var failed = false;
    for (baseline_c_symbols) |sym| if (!isHeaderOnlyBaselineSymbol(sym) and !root_decls.contains(sym)) {
        failed = true;
        std.debug.print("missing v0.1.4 nested c_api export: {s}\n", .{sym});
    };
    for (baseline_c_api_types) |sym| if (!root_decls.contains(sym)) {
        failed = true;
        std.debug.print("missing v0.1.4 nested c_api type: {s}\n", .{sym});
    };
    for ([_][]const u8{ "BridgeAtom", "BRIDGE_ATOM_NAMES", "BridgeAtomMatcher", "matchBridgeAtom" }) |sym| {
        if (!bridge_decls.contains(sym)) {
            failed = true;
            std.debug.print("missing v0.1.4 bridge_atoms export: {s}\n", .{sym});
        }
    }
    if (failed) return error.PolicyFailure;
}

pub fn checkRootExports(allocator: std.mem.Allocator, io: std.Io) !void {
    const source = try Dir.cwd().readFileAlloc(io, "src/root.zig", allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(source);
    try checkRootExportsSource(allocator, source);
    const bridge = try Dir.cwd().readFileAlloc(io, "src/abi/bridge_atoms.zig", allocator, .limited(1024 * 1024));
    defer allocator.free(bridge);
    try checkNestedExportsSource(allocator, source, bridge);
}

fn codeSliceBeforeComment(line: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return line;
    var i: usize = 0;
    var in_string = false;
    while (i < line.len) : (i += 1) {
        if (in_string) {
            if (line[i] == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (line[i] == '"') {
                in_string = false;
            }
            continue;
        }
        if (line[i] == '"') {
            in_string = true;
        } else if (line[i] == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return line[0..i];
        }
    }
    return line;
}

pub fn countNonCommentCAllocator(source: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = codeSliceBeforeComment(line);
        for ([_][]const u8{ "c_allocator", "raw_c_allocator" }) |needle| {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, code, pos, needle)) |at| {
                const before_ok = at == 0 or !(std.ascii.isAlphanumeric(code[at - 1]) or code[at - 1] == '_');
                const after_idx = at + needle.len;
                const after_ok = after_idx == code.len or !(std.ascii.isAlphanumeric(code[after_idx]) or code[after_idx] == '_');
                if (before_ok and after_ok) count += 1;
                pos = after_idx;
            }
        }
    }
    return count;
}

fn isTestSourceFileName(name: []const u8) bool {
    return std.mem.eql(u8, name, "tests.zig") or
        std.mem.eql(u8, name, "test.zig") or
        std.mem.endsWith(u8, name, "_test.zig") or
        std.mem.endsWith(u8, name, "_tests.zig");
}

pub fn checkAllocatorFileCount(rel_path: []const u8, count: usize) !void {
    if (count == 0) return;
    for (baseline_c_allocator_limits) |entry| {
        if (std.mem.eql(u8, entry.path, rel_path)) {
            if (count > entry.max) {
                std.debug.print("c_allocator count regressed in {s}: {d} > {d}\n", .{ rel_path, count, entry.max });
                return error.PolicyFailure;
            }
            return;
        }
    }
    std.debug.print("c_allocator introduced in unlisted internal file: {s} ({d})\n", .{ rel_path, count });
    return error.PolicyFailure;
}

fn scanAllocatorDir(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) !void {
    var dir = try Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
        defer allocator.free(child);
        switch (entry.kind) {
            .directory => {
                if (std.mem.eql(u8, entry.name, "vendor") or
                    std.mem.eql(u8, entry.name, ".zig-cache") or
                    std.mem.eql(u8, entry.name, "zig-out") or
                    std.mem.eql(u8, entry.name, "zig-pkg") or
                    std.mem.eql(u8, child, "src/tests")) continue;
                try scanAllocatorDir(allocator, io, child);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                if (isTestSourceFileName(entry.name)) continue;
                if (std.mem.eql(u8, child, "src/c_api.zig")) continue;
                const source = try Dir.cwd().readFileAlloc(io, child, allocator, .limited(8 * 1024 * 1024));
                defer allocator.free(source);
                try checkAllocatorFileCount(child, countNonCommentCAllocator(source));
            },
            else => {},
        }
    }
}

pub fn checkAllocatorRatchet(allocator: std.mem.Allocator, io: std.Io) !void {
    try scanAllocatorDir(allocator, io, "src");
    try scanAllocatorDir(allocator, io, "libs");
}

test "v0.1.4 root exports and c_allocator baseline hold on repository" {
    const testing = std.testing;
    try checkRootExports(testing.allocator, testing.io);
    try checkAllocatorRatchet(testing.allocator, testing.io);
}

test "v0.1.4 baseline checks reject dropped symbol, dropped root export, and new c_allocator" {
    const testing = std.testing;
    var symbols = std.StringHashMap(void).init(testing.allocator);
    defer symbols.deinit();
    for (baseline_c_symbols) |sym| {
        if (!std.mem.eql(u8, sym, "jsbay_value_undefined")) try symbols.put(sym, {});
    }
    try testing.expectError(error.PolicyFailure, checkBaselineHeaders(&symbols));

    try testing.expectError(error.PolicyFailure, checkRootExportsSource(testing.allocator, "pub const types = @import(\"types.zig\");\n"));
    try testing.expectError(error.PolicyFailure, checkNestedExportsSource(testing.allocator, "pub const c_api = struct {};\n", "pub const BridgeAtom = enum(u4) {};\n"));
    try testing.expectError(error.PolicyFailure, checkAllocatorFileCount("src/runtime/new_module.zig", 1));
    try testing.expectError(error.PolicyFailure, checkAllocatorFileCount("src/engine.zig", 999));
    try testing.expectEqual(@as(usize, 2), countNonCommentCAllocator("const url = \"https://x\"; _ = std.heap.c_allocator; _ = std.heap.raw_c_allocator; // c_allocator\n"));
    try testing.expect(!isTestSourceFileName("attestation.zig"));
    try testing.expect(isTestSourceFileName("foo_tests.zig"));
}
