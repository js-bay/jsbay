//! Persistent value, evaluation, and scoped host-access C ABI exports.
const std = @import("std");
const c_api = @import("c_api.zig");
const jsbay_engine_create = c_api.jsbay_engine_create;
const jsbay_engine_destroy = c_api.jsbay_engine_destroy;
const jsbay_engine_inspector_start = c_api.jsbay_engine_inspector_start;
const jsbay_engine_inspector_stop = c_api.jsbay_engine_inspector_stop;
const jsbay_local_import = c_api.jsbay_local_import;
const jsbay_local_to_number = c_api.jsbay_local_to_number;
const jsbay_engine_with_turn = c_api.jsbay_engine_with_turn;
const builtin = c_api.builtin;
const engine = c_api.engine;
const value_mod = c_api.value_mod;
const backend = c_api.backend;
const engine_thread = c_api.engine_thread;
const api_value = c_api.api_value;
const typed_eval = c_api.typed_eval;
const api_backend = c_api.api_backend;
const host_wake = c_api.host_wake;
const generation_scope = c_api.generation_scope;
const engine_handle = c_api.engine_handle;
const ActiveEngine = c_api.ActiveEngine;
const maybeFireInterrupted = c_api.maybeFireInterrupted;
const maybeFireMemoryLimit = c_api.maybeFireMemoryLimit;
const Utf8 = c_api.Utf8;
const Utf16Buffer = c_api.Utf16Buffer;
const Bytes = c_api.Bytes;
const EvalOptions = c_api.EvalOptions;
const checkedUtf8 = c_api.checkedUtf8;
const API_OK = c_api.API_OK;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const API_WRONG_THREAD = c_api.API_WRONG_THREAD;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_STALE_VALUE = c_api.API_STALE_VALUE;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;
const value_operation = c_api.value_operation;
const beginApiOp = c_api.beginApiOp;
const beginCleanupApiOp = c_api.beginCleanupApiOp;
const beginReleaseApiOp = c_api.beginReleaseApiOp;
const apiStore = c_api.apiStore;
const drainApiJobs = c_api.drainApiJobs;
const discardBackendResult = c_api.discardBackendResult;

pub export fn jsbay_value_retain(value: u64, out_value: *u64) c_int {
    out_value.* = 0;
    const val = value_mod.HyperValue{ .raw = value };
    if (val.isEmpty()) return API_STALE_VALUE;
    if (val.isPrimitive()) {
        out_value.* = value;
        return API_OK;
    }
    const h = api_value.decodeHandleRef(value) orelse return API_STALE_VALUE;
    const route = api_value.fastRouteForRef(h.ref) orelse return API_STALE_VALUE;
    if (!value_operation.hasAdmissionTestHooks()) {
        if (value_operation.tryRunFastValueRetainRef(route.instance_id, route.turn_route_id, h, out_value)) |status| return status;
    }
    var op = switch (beginCleanupApiOp(route.instance_id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    if (op.shard) |shard| {
        return switch (api_value.retainRefInShardResult(shard, op.ctx, h.ref)) {
            .ok => |retained| blk: {
                out_value.* = retained;
                break :blk API_OK;
            },
            .stale => API_STALE_VALUE,
            .out_of_memory => API_OUT_OF_MEMORY,
        };
    }
    return switch (api_value.retainResult(value)) {
        .ok => |retained| blk: {
            out_value.* = retained;
            break :blk API_OK;
        },
        .stale => API_STALE_VALUE,
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}

pub export fn jsbay_value_release(value: u64) c_int {
    const val = value_mod.HyperValue{ .raw = value };
    if (val.isEmpty()) return API_STALE_VALUE;
    if (val.isPrimitive()) return API_OK;
    if (!val.isHandle()) return API_STALE_VALUE;
    const h = api_value.decodeHandleRef(value) orelse return API_STALE_VALUE;
    const route = api_value.fastRouteForRef(h.ref) orelse return API_STALE_VALUE;
    if (!value_operation.hasAdmissionTestHooks()) {
        if (value_operation.tryRunFastValueReleaseRef(route.instance_id, route.turn_route_id, h)) |status| return status;
    }
    var op = switch (beginReleaseApiOp(route.instance_id)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    if (op.shard) |shard| {
        return if (api_value.releaseRefInShard(shard, op.ctx, h.ref)) API_OK else API_STALE_VALUE;
    }
    return if (api_value.release(value)) API_OK else API_STALE_VALUE;
}

pub const BytesDeallocatorFn = ?*const fn (user_data: ?*anyopaque, bytes: ?*anyopaque, len: usize) callconv(.c) void;

// Shared validation and output-storage helpers for C value operations.
pub fn noEmbeddedNul(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null;
}

pub const EngineAccessCallback = ?*const fn (?*anyopaque) callconv(.c) void;

pub export fn jsbay_engine_with_access(
    engine_raw: u64,
    callback: EngineAccessCallback,
    user_data: ?*anyopaque,
) c_int {
    return generation_scope.run(value_operation, API_INVALID_ARGUMENT, API_INSTANCE_NOT_FOUND, API_OK, engine_raw, callback, user_data);
}

threadlocal var evaluate_lookup_test_hook: ?*const fn (u64) void = null;

test "c_api: evaluate rejects an instance destroyed before admission" {
    var eng: u64 = 0;
    try std.testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    const Probe = struct {
        var destroyed = false;
        fn destroyOnWorker(handle: u64) void {
            destroyed = jsbay_engine_destroy(handle) == API_OK;
        }
        fn replace(handle: u64) void {
            const worker = std.Thread.spawn(.{}, destroyOnWorker, .{handle}) catch unreachable;
            worker.join();
        }
    };
    Probe.destroyed = false;
    evaluate_lookup_test_hook = Probe.replace;
    defer evaluate_lookup_test_hook = null;
    var value: u64 = 0;
    var exception: u64 = 0;
    const status = jsbay_engine_evaluate(eng, .{ .data = "1", .len = 1 }, .{ .data = "test", .len = 4 }, null, &value, &exception);
    if (status == API_OK) _ = jsbay_value_release(value);
    try std.testing.expect(Probe.destroyed);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, status);
}

pub export fn jsbay_engine_evaluate(engine_raw: u64, source_arg: Utf8, filename_arg: Utf8, options: ?*const EvalOptions, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const source = checkedUtf8(source_arg) orelse return API_INVALID_ARGUMENT;
    const filename = checkedUtf8(filename_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(source) or !std.unicode.utf8ValidateSlice(filename) or !noEmbeddedNul(filename)) return API_INVALID_ARGUMENT;
    var cache_dir: []const u8 = "";
    var cache_version: []const u8 = "";
    if (options) |opts| {
        if (opts.struct_size < @sizeOf(EvalOptions)) return API_INVALID_ARGUMENT;
        if (opts.out_cache_hit) |hit| hit.* = false;
        cache_dir = checkedUtf8(opts.cache_dir) orelse return API_INVALID_ARGUMENT;
        cache_version = checkedUtf8(opts.cache_version) orelse return API_INVALID_ARGUMENT;
        if (!std.unicode.utf8ValidateSlice(cache_dir) or !std.unicode.utf8ValidateSlice(cache_version)) return API_INVALID_ARGUMENT;
        if (!noEmbeddedNul(cache_dir) or !noEmbeddedNul(cache_version)) return API_INVALID_ARGUMENT;
        if ((cache_dir.len == 0) != (cache_version.len == 0)) return API_INVALID_ARGUMENT;
    }
    const decoded = engine_handle.decode(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    const generation = decoded.generation;
    const instance_map = @import("runtime/instance_map.zig");
    if (host_wake.isNotifying() or engine_thread.isBufferBorrowActive(id)) return API_INVALID_ARGUMENT;
    if (instance_map.captureGeneration(id) != generation) return API_INSTANCE_NOT_FOUND;
    if (builtin.is_test) if (evaluate_lookup_test_hook) |hook| hook(engine_raw);
    if (!api_value.isOwner(id)) {
        return if (instance_map.captureGeneration(id) == generation) API_WRONG_THREAD else API_INSTANCE_NOT_FOUND;
    }
    const lease = engine_thread.beginEvalForGeneration(id, generation);
    if (!lease.allowed) {
        if (instance_map.captureGeneration(id) != generation) return API_INSTANCE_NOT_FOUND;
        return switch (lease.failure) {
            .none => API_WRONG_THREAD,
            .out_of_memory => API_OUT_OF_MEMORY,
        };
    }
    const inst = instance_map.getInstance(id) orelse {
        engine.finishEvalEntry(id, lease);
        return API_INSTANCE_NOT_FOUND;
    };
    var op = switch (value_operation.beginAdmittedApiOp(inst, lease, true)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    @import("inspector/debugger.zig").clearExceptionHold(id);
    const result = typed_eval.evaluateForInstanceNoDrain(op.ctx, inst, source, filename, cache_dir, cache_version);
    _ = backend.takePendingJobDrainInterrupted(op.ctx);
    const drained = drainApiJobs(&op);
    const drain_interrupted = backend.takePendingJobDrainInterrupted(op.ctx);
    if (!drained) {
        if (result.value) |value| ActiveEngine.freeValue(op.ctx, value);
        if (result.exception) |exception| ActiveEngine.freeValue(op.ctx, exception);
        return API_INSTANCE_NOT_FOUND;
    }
    if (options) |opts| {
        if (opts.out_cache_hit) |hit| hit.* = result.cache_hit;
    }
    if (result.out_of_memory) {
        maybeFireMemoryLimit(id, API_OUT_OF_MEMORY);
        return API_OUT_OF_MEMORY;
    }
    if (result.exception) |exception| {
        // Time-limit / requestInterrupt both surface as JS exceptions; memory-limit OOM may also.
        maybeFireInterrupted(id);
        const stored = apiStore(id, exception, out_exception);
        return if (stored == API_OK) 1 else stored;
    }
    if (drain_interrupted) {
        if (result.value) |value| ActiveEngine.freeValue(op.ctx, value);
        maybeFireInterrupted(id);
        const exc = backend.newInterruptedError(op.ctx);
        const stored = apiStore(id, exc, out_exception);
        return if (stored == API_OK) 1 else stored;
    }
    if (result.value) |value| return apiStore(id, value, out_value);
    maybeFireMemoryLimit(id, API_OUT_OF_MEMORY);
    return API_OUT_OF_MEMORY;
}
test "c_api: inspector startup preserves backend source collection policy" {
    const testing = std.testing;
    const debugger = @import("inspector/debugger.zig");
    var eng: u64 = 0;
    try testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    defer _ = jsbay_engine_destroy(eng);
    const id = engine_handle.decode(eng).?.id;
    if (comptime !@import("build_options").inspector or !backend.supportsSourceJournal(backend.active_backend)) return error.SkipZigTest;
    var port: u16 = 0;
    if (comptime !@import("build_options").inspector_transport) {
        try testing.expect(jsbay_engine_inspector_start(eng, 0, &port) != API_OK);
        try testing.expectEqual(@as(u16, 0), port);
        const result = engine.evalScript(id, "42", "inspector-without-http.js");
        defer @import("tests/test_helpers.zig").freeEvalResult(result);
        try testing.expect(result.err == null);
        try testing.expectEqualStrings("42", result.result.?);
        try testing.expectEqual(@as(u64, 0), debugger.scriptIdForUrl(id, "inspector-without-http.js"));
        return;
    }
    try testing.expectEqual(API_OK, jsbay_engine_inspector_start(eng, 0, &port));
    defer _ = jsbay_engine_inspector_stop(eng);
    try testing.expect(port != 0);
    const source = "globalThis.inspectorStartSource = 1;";
    const filename = "inspector-start-source.js";
    var value: u64 = 0;
    var exception: u64 = 0;
    try testing.expectEqual(API_OK, jsbay_engine_evaluate(eng, .{ .data = source.ptr, .len = source.len }, .{ .data = filename.ptr, .len = filename.len }, null, &value, &exception));
    defer _ = jsbay_value_release(value);
    try testing.expectEqual(@as(u64, 0), exception);
    const script_id = debugger.scriptIdForUrl(id, filename);
    if (comptime backend.supportsDebugger(backend.active_backend)) {
        try testing.expect(script_id != 0);
        try testing.expectEqual(@as(u64, 0), debugger.handlerInstallThreadId(id));
    }
    try testing.expect(script_id != 0);
    const script = debugger.scriptById(id, script_id) orelse return error.MissingDebuggerSource;
    defer debugger.freeScriptInfo(script);
    try testing.expectEqualStrings(source, script.source);
}

test "c_api: evaluation and cache preserve inspector source contract" {
    const testing = std.testing;
    const debugger = @import("inspector/debugger.zig");
    const instance_map = @import("runtime/instance_map.zig");
    var eng: u64 = 0;
    try testing.expectEqual(API_OK, jsbay_engine_create(null, &eng));
    defer _ = jsbay_engine_destroy(eng);
    const id = engine_handle.decode(eng).?.id;
    const instance = instance_map.getInstance(id) orelse return error.MissingEngine;
    const inspector_enabled = @import("build_options").inspector;
    var attached = false;
    if (comptime inspector_enabled) {
        if (comptime !backend.supportsSourceJournal(backend.active_backend)) return error.SkipZigTest;
        if (comptime backend.active_backend != .quickjs) {
            try testing.expect(debugger.attach(id, @ptrCast(@constCast(instance.monoRuntime().?))));
            attached = true;
        }
    } else {
        try testing.expect(!debugger.attach(id, @ptrCast(@constCast(instance.monoRuntime().?))));
    }
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const directory = try temp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const requested_filename = "c-api-inspector-source.js";
    const source_url = "c-api-cache-source-url.js";
    const source = "globalThis.apiDebugRuns=(globalThis.apiDebugRuns||0)+1;apiDebugRuns\n//# sourceURL=c-api-cache-source-url.js\n<!-- ignored\n--> ignored\n";
    const effective_filename = source_url;
    var hit = false;
    var options = EvalOptions{
        .struct_size = @sizeOf(EvalOptions),
        .cache_dir = .{ .data = directory.ptr, .len = directory.len },
        .cache_version = .{ .data = "v1", .len = 2 },
        .out_cache_hit = &hit,
    };
    try testing.expectEqual(@as(u32, 0), debugger.scriptIdForUrl(id, effective_filename));
    try testing.expectEqual(@as(u32, 0), debugger.scriptIdForUrl(id, requested_filename));
    for (0..3) |index| {
        if (comptime inspector_enabled and backend.active_backend == .quickjs) {
            if (index == 1) {
                try testing.expect(debugger.attach(id, @ptrCast(@constCast(instance.monoRuntime().?))));
                attached = true;
            }
        }
        var value: u64 = 0;
        var exception: u64 = 0;
        hit = false;
        try testing.expectEqual(API_OK, jsbay_engine_evaluate(eng, .{ .data = source.ptr, .len = source.len }, .{ .data = requested_filename.ptr, .len = requested_filename.len }, if (index < 2) &options else null, &value, &exception));
        defer _ = jsbay_value_release(value);
        try testing.expectEqual(@as(u64, 0), exception);
        try testing.expectEqual(@import("build_options").bytecode_cache and backend.active_traits.uses_quickjs_c_api and index == 1, hit);
        const script_id = debugger.scriptIdForUrl(id, effective_filename);
        if (comptime inspector_enabled) {
            if (!attached) {
                try testing.expectEqual(@as(u32, 0), script_id);
                continue;
            }
            try testing.expect(script_id != 0);
            const script = debugger.scriptById(id, script_id) orelse return error.MissingDebuggerSource;
            defer debugger.freeScriptInfo(script);
            try testing.expectEqualStrings(source, script.source);
            try testing.expectEqualStrings(effective_filename, script.url);
            try testing.expectEqual(@as(u32, 0), debugger.scriptIdForUrl(id, requested_filename));
        } else {
            try testing.expectEqual(@as(u32, 0), script_id);
        }
        var runs: f64 = 0;
        const ReadNum = struct {
            handle: u64,
            out: *f64,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const s: *@This() = @ptrCast(@alignCast(raw.?));
                var lv: u64 = 0;
                const imp_st = jsbay_local_import(scope, s.handle, &lv);
                if (imp_st != API_OK) return imp_st;
                return jsbay_local_to_number(scope, lv, s.out);
            }
        };
        var rn = ReadNum{ .handle = value, .out = &runs };
        try testing.expectEqual(API_OK, jsbay_engine_with_turn(eng, ReadNum.run, &rn));
        try testing.expectEqual(@as(f64, @floatFromInt(index + 1)), runs);
    }
}

pub fn valueNewJsonInternal(instance_id_raw: c_int, input_arg: Utf8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const input = checkedUtf8(input_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(input)) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    const result = api_backend.parseJson(op.allocator, op.ctx, input);
    if (!drainApiJobs(&op)) {
        discardBackendResult(op.ctx, result);
        return API_INSTANCE_NOT_FOUND;
    }
    return switch (result) {
        .ok => |val| apiStore(id, val, out_value),
        .exception => |exception| {
            const stored = apiStore(id, exception, out_exception);
            return if (stored == API_OK) 1 else stored;
        },
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}
pub fn valueNewErrorInternal(instance_id_raw: c_int, message_arg: Utf8, out_value: *u64) c_int {
    out_value.* = 0;
    const message = checkedUtf8(message_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(message)) return API_INVALID_ARGUMENT;
    const id: i32 = @intCast(instance_id_raw);
    var op = switch (beginApiOp(id)) {
        .status => |status| return status,
        .ok => |value| value,
    };
    defer op.deinit();
    const result = api_backend.newError(op.ctx, message);
    return switch (result) {
        .ok => |val| apiStore(id, val, out_value),
        .exception => |exception| {
            // Constructors report an internal failure as a non-exception status; no out_exception exists on this API surface.
            ActiveEngine.freeValue(op.ctx, exception);
            return API_OUT_OF_MEMORY;
        },
        .out_of_memory => API_OUT_OF_MEMORY,
    };
}
pub export fn jsbay_free_utf16(text: Utf16Buffer) void {
    if (text.data) |data| c_api.abi_allocator.free(data[0..text.len]);
}
pub export fn jsbay_free_bytes(bytes: Bytes) void {
    if (bytes.data) |data| c_api.abi_allocator.free(data[0..bytes.len]);
}
