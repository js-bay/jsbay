//! Evaluate without converting the result or the thrown value to a string. The caller holds an engine EvalLease until it has published or freed the returned backend-owned value. Cache decoding never executes user code.

const std = @import("std");
const backend = @import("../backend.zig");
const cache = @import("cache.zig");
const instance_map = @import("../runtime/instance_map.zig");
const ActiveEngine = backend.ActiveEngine;

pub const Result = struct {
    value: ?ActiveEngine.Value = null,
    exception: ?ActiveEngine.Value = null,
    out_of_memory: bool = false,
    cache_hit: bool = false,
};

const source_url_cache_envelope = backend.active_traits.uses_quickjs_c_api and @import("build_options").inspector;
const identity_cache = @import("../inspector/source_identity_cache.zig");
const bytecode_envelope = @import("bytecode_envelope.zig");
const CacheArtifact = identity_cache.Artifact;

pub fn evaluate(ctx: ActiveEngine.Context, source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8) Result {
    return evaluateImpl(ctx, null, source, filename, cache_dir, version, true);
}

pub fn evaluateForInstance(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8) Result {
    return evaluateImpl(ctx, inst, source, filename, cache_dir, version, true);
}

pub fn evaluateForInstanceNoDrain(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8) Result {
    return evaluateImpl(ctx, inst, source, filename, cache_dir, version, false);
}

fn evaluateImpl(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8, drain_jobs: bool) Result {
    const result = switch (backend.active_backend) {
        .quickjs, .quickjs_ng => evaluateQuickJs(ctx, inst, source, filename, cache_dir, version, drain_jobs),
        .v8 => evaluateV8(ctx, inst, source, filename, cache_dir, version, drain_jobs),
        .jsc => evaluateJsc(ctx, inst, source, filename, drain_jobs),
        .escargot, .hermes, .jsvm => evaluateSpike(ctx, inst, source, filename, drain_jobs),
    };
    if (result.exception) |exception| @import("../inspector/root.zig").exceptions.reportValue(if (inst) |p| p.instance_id else ActiveEngine.instanceIdFromCtx(ctx), ctx, exception, filename);
    return result;
}

inline fn isTeardownPendingKnown(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance) bool {
    return if (inst) |p| p.isTeardownPendingAtomic() else instance_map.isTeardownPending(ActiveEngine.instanceIdFromCtx(ctx));
}

fn evaluateQuickJs(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8, drain_jobs: bool) Result {
    const module = backend.ActiveEngineModule;
    const c = module.c_api;
    const qjs = module.qjs;
    if (!module.lifecycle.enterJs(ctx)) return .{ .out_of_memory = true };
    defer module.lifecycle.leaveJs(ctx);
    // Drain pending jobs after evaluation and surface microtask-drain interrupts as errors.

    const gpa = std.heap.c_allocator;
    const path = cacheFile(source, filename, cache_dir, version);
    defer if (path) |owned| gpa.free(owned);
    // Raw bytecode remains opaque. Cache entries carry the compiler-selected identity in an outer envelope because runtime script tags are deliberately not serialized.
    var filename_stack: [256]u8 = undefined;
    const filename_z: [:0]const u8 = if (filename.len < filename_stack.len) blk: {
        @memcpy(filename_stack[0..filename.len], filename);
        filename_stack[filename.len] = 0;
        break :blk filename_stack[0..filename.len :0];
    } else gpa.dupeSentinel(u8, filename, 0) catch return .{ .out_of_memory = true };
    defer if (filename.len >= filename_stack.len) gpa.free(filename_z);
    if (path) |file| {
        if (cache.readBytes(file)) |bytes| {
            defer gpa.free(bytes);
            const artifact: ?CacheArtifact = if (comptime source_url_cache_envelope) identity_cache.decode(bytes) else .{ .bytecode = bytes, .effective_url = filename };
            if (artifact) |entry| {
                if (bytecode_envelope.unwrap(entry.bytecode)) |payload| {
                    const compiled = qjs.JS_ReadObject(ctx, payload.ptr, payload.len, 1);
                    if (!c.jsIsException(compiled)) {
                        if (comptime backend.supportsSourceJournal(backend.active_backend) and @import("build_options").inspector) {
                            if (comptime source_url_cache_envelope) {
                                const effective_url_z = gpa.dupeSentinel(u8, entry.effective_url, 0) catch {
                                    c.jsbay_qjs_JS_FreeValue(ctx, compiled);
                                    return .{ .out_of_memory = true };
                                };
                                defer gpa.free(effective_url_z);
                                _ = qjs.JS_RebindScriptTag(ctx, compiled, effective_url_z.ptr, source.ptr, source.len);
                            } else {
                                _ = qjs.JS_RebindScriptTag(ctx, compiled, filename_z.ptr, source.ptr, source.len);
                            }
                        }
                        // JS_EvalFunction consumes compiled even when the script throws. A runtime exception is never a reason to execute source again.
                        return finishQuickJsEval(ctx, inst, quickJsResult(ctx, qjs.JS_EvalFunction(ctx, compiled), true), drain_jobs);
                    }
                    c.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
                    cache.deleteFile(file);
                } else {
                    cache.deleteFile(file);
                }
            } else {
                cache.deleteFile(file);
            }
        }
    }

    var source_stack: [4096]u8 = undefined;
    const source_z: [:0]const u8 = if (source.len < source_stack.len) blk: {
        @memcpy(source_stack[0..source.len], source);
        source_stack[source.len] = 0;
        break :blk source_stack[0..source.len :0];
    } else gpa.dupeSentinel(u8, source, 0) catch return .{ .out_of_memory = true };
    defer if (source.len >= source_stack.len) gpa.free(source_z);
    if (path) |file| {
        if (comptime source_url_cache_envelope) qjs.jsbay_qjs_set_capture_compiled_source_url(ctx, 1);
        defer if (comptime source_url_cache_envelope) qjs.jsbay_qjs_set_capture_compiled_source_url(ctx, 0);
        const compiled = qjs.JS_Eval(ctx, source_z.ptr, source_z.len, filename_z.ptr, qjs.JS_EVAL_TYPE_GLOBAL | module.QJS_EVAL_FLAG_COMPILE_ONLY);
        const source_url: [*c]u8 = if (comptime source_url_cache_envelope) qjs.jsbay_qjs_take_compiled_source_url(ctx) else null;
        defer if (comptime source_url_cache_envelope) {
            if (source_url != null) qjs.js_free(ctx, source_url);
        };
        if (c.jsIsException(compiled)) return finishQuickJsEval(ctx, inst, quickJsResult(ctx, compiled, false), drain_jobs);
        var size: usize = 0;
        const bytes = qjs.JS_WriteObject(ctx, &size, compiled, 1);
        if (bytes != null) {
            if (bytecode_envelope.wrap(gpa, bytes[0..size])) |wrapped| {
                defer gpa.free(wrapped);
                if (comptime source_url_cache_envelope) {
                    if (source_url != null) writeCacheArtifact(file, std.mem.span(source_url), wrapped);
                } else {
                    cache.writeBytes(file, wrapped);
                }
            } else |_| {}
            qjs.js_free(ctx, bytes);
        } else {
            // Serialization failure affects persistence only. The already compiled program is still executed exactly once.
            c.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
        }
        return finishQuickJsEval(ctx, inst, quickJsResult(ctx, qjs.JS_EvalFunction(ctx, compiled), false), drain_jobs);
    }

    return finishQuickJsEval(ctx, inst, quickJsResult(ctx, qjs.JS_Eval(ctx, source_z.ptr, source_z.len, filename_z.ptr, qjs.JS_EVAL_TYPE_GLOBAL), false), drain_jobs);
}

fn finishQuickJsEval(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, result: Result, drain_jobs: bool) Result {
    if (drain_jobs and !isTeardownPendingKnown(ctx, inst)) {
        ActiveEngine.processPendingJobs(ctx);
        if (backend.takePendingJobDrainInterrupted(ctx) and result.exception == null and !result.out_of_memory) {
            if (result.value) |v| ActiveEngine.freeValue(ctx, v);
            return .{ .exception = backend.newInterruptedError(ctx), .cache_hit = result.cache_hit };
        }
    }
    return result;
}

fn writeCacheArtifact(path: []const u8, effective_url: []const u8, bytecode: []const u8) void {
    const artifact = identity_cache.encode(std.heap.c_allocator, effective_url, bytecode) orelse return;
    defer std.heap.c_allocator.free(artifact);
    cache.writeBytes(path, artifact);
}

fn quickJsResult(ctx: ActiveEngine.Context, value: ActiveEngine.Value, hit: bool) Result {
    const module = backend.ActiveEngineModule;
    if (module.c_api.jsIsException(value)) return .{ .exception = module.qjs.JS_GetException(ctx), .cache_hit = hit };
    return .{ .value = value, .cache_hit = hit };
}

fn cacheFile(source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8) ?[]u8 {
    if (!@import("build_options").bytecode_cache) return null;
    if (cache_dir.len == 0 or !cache.isSafeVersion(version)) return null;
    const gpa = std.heap.c_allocator;
    const kind = if (comptime source_url_cache_envelope) "script-surl" else "script";
    const source_hash = cache.sha256TaggedHex(kind, source);
    if (source_hash.len == 0) return null;
    defer gpa.free(source_hash);
    const name_hash = cache.sha256Hex(filename);
    if (name_hash.len == 0) return null;
    defer gpa.free(name_hash);
    return cache.cachePath(gpa, cache_dir, version, source_hash, name_hash);
}

fn evaluateV8(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, cache_dir: []const u8, version: []const u8, drain_jobs: bool) Result {
    defer {
        if (drain_jobs and !isTeardownPendingKnown(ctx, inst)) ActiveEngine.processPendingJobs(ctx);
    }
    const v8_bytecode = @import("../backend/v8/bytecode.zig");
    const v8_c = @import("../backend/v8/c_api.zig");
    const v8_value = @import("../backend/v8/value.zig");
    const alloc = v8_c.c_mem;
    const path = cacheFile(source, filename, cache_dir, version);
    defer if (path) |owned| alloc.free(owned);
    if (path) |file| {
        if (cache.readBytes(file)) |bytes| {
            defer alloc.free(bytes);
            const cached_res = v8_bytecode.v8RunBytecodeValue(ctx, bytes);
            if (!cached_res.decode_failed) {
                return v8Outcome(alloc, ctx, cached_res.value, cached_res.exception, cached_res.err_text, cached_res.out_of_memory, true);
            }
            if (cached_res.exception) |exc| v8_value.freeValue(ctx, exc);
            if (cached_res.err_text) |e| alloc.free(e);
            cache.deleteFile(file);
        }
    }
    if (path) |file| {
        const compiled = v8_bytecode.v8CompileBytecode(ctx, source, filename);
        if (compiled.bytes) |bytes| {
            defer std.c.free(bytes.ptr);
            cache.writeBytes(file, bytes);
            const res = v8_bytecode.v8RunBytecodeValue(ctx, bytes);
            if (!res.decode_failed) {
                return v8Outcome(alloc, ctx, res.value, res.exception, res.err_text, res.out_of_memory, false);
            }
            if (res.exception) |exc| v8_value.freeValue(ctx, exc);
            if (res.err_text) |e| alloc.free(e);
        } else if (compiled.err) |e| {
            if (compiled.err_is_heap) alloc.free(@constCast(e));
        }
    }
    const er = v8_value.evalValue(ctx, source, filename);
    return v8Outcome(alloc, ctx, er.value, er.exception, er.err_text, false, false);
}

fn v8Outcome(alloc: std.mem.Allocator, ctx: ActiveEngine.Context, value: ActiveEngine.Value, exception: ActiveEngine.Value, err_text: ?[]u8, oom: bool, hit: bool) Result {
    const v8_value = @import("../backend/v8/value.zig");
    if (oom) {
        if (value != null) v8_value.freeValue(ctx, value);
        if (exception != null) v8_value.freeValue(ctx, exception);
        if (err_text) |e| alloc.free(e);
        return .{ .out_of_memory = true, .cache_hit = hit };
    }
    if (exception != null) {
        if (err_text) |e| alloc.free(e);
        return .{ .exception = exception, .cache_hit = hit };
    }
    if (err_text) |e| {
        defer alloc.free(e);
        const synthesized = v8_value.newStringVal(ctx, e) orelse return .{ .out_of_memory = true, .cache_hit = hit };
        return .{ .exception = synthesized, .cache_hit = hit };
    }
    return .{ .value = value, .cache_hit = hit };
}

fn evaluateSpike(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, drain_jobs: bool) Result {
    defer {
        if (drain_jobs and !isTeardownPendingKnown(ctx, inst)) ActiveEngine.processPendingJobs(ctx);
    }
    // Prefer value-returning eval when the active backend exposes it (Escargot / Hermes).
    if (comptime @hasDecl(ActiveEngine, "evalValue")) {
        const er = ActiveEngine.evalValue(ctx, source, filename);
        // Bridge may report err_text without a retained exception value (non-JSError paths). Synthesize a string exception so public evaluate is not misclassified as OOM.
        if (er.exception != null) {
            if (er.err_text) |e| std.heap.c_allocator.free(e);
            return .{ .exception = er.exception };
        }
        if (er.err_text) |e| {
            defer std.heap.c_allocator.free(e);
            const synthesized = ActiveEngine.newStringVal(ctx, e) orelse return .{ .out_of_memory = true };
            return .{ .exception = synthesized };
        }
        return .{ .value = er.value };
    }
    // String eval fallback: keep live exceptions by allocating the message before freeing the heap err.
    const er = ActiveEngine.eval(ctx, source, filename);
    if (er.result) |r| std.heap.c_allocator.free(@constCast(r));
    if (er.err) |e| {
        const synthesized = ActiveEngine.newStringVal(ctx, e) orelse {
            if (er.err_is_heap) std.heap.c_allocator.free(@constCast(e));
            return .{ .out_of_memory = true };
        };
        if (er.err_is_heap) std.heap.c_allocator.free(@constCast(e));
        return .{ .exception = synthesized };
    }
    return .{};
}

fn evaluateJsc(ctx: ActiveEngine.Context, inst: ?*const instance_map.EngineInstance, source: []const u8, filename: []const u8, drain_jobs: bool) Result {
    const module = @import("../backend/jsc.zig");
    const jsc = module.jsc;
    const ctx_ref: jsc.JSContextRef = @ptrCast(ctx);
    const source_string = jscString(source) orelse return .{ .out_of_memory = true };
    defer jsc.JSStringRelease(source_string);
    const filename_string = jscString(filename) orelse return .{ .out_of_memory = true };
    defer jsc.JSStringRelease(filename_string);
    defer {
        if (drain_jobs and !isTeardownPendingKnown(ctx, inst)) ActiveEngine.processPendingJobs(ctx);
    }
    var exception: jsc.JSValueRef = null;
    const result = jsc.JSEvaluateScript(ctx_ref, source_string, null, filename_string, 1, &exception);
    if (exception != null) {
        jsc.JSValueProtect(ctx_ref, exception);
        return .{ .exception = exception };
    }
    if (result == null) return .{ .out_of_memory = true };
    jsc.JSValueProtect(ctx_ref, result);
    return .{ .value = result };
}

fn jscString(input: []const u8) @import("../backend/jsc.zig").jsc.JSStringRef {
    const jsc = @import("../backend/jsc.zig").jsc;
    if (input.len == 0) {
        const empty = [_]u16{0};
        return jsc.JSStringCreateWithCharacters(&empty, 0);
    }
    // Any valid UTF-8 sequence of N bytes requires at most N UTF-16 code units, so small scripts stay stack-buffered without c_allocator churn.
    var stack_u16: [4096]u16 = undefined;
    if (input.len <= stack_u16.len) {
        var ascii_or: u8 = 0;
        for (input) |b| ascii_or |= b;
        if (ascii_or < 0x80) {
            for (input, 0..) |b, i| stack_u16[i] = b;
            return jsc.JSStringCreateWithCharacters(&stack_u16, input.len);
        }
        if (std.unicode.utf8ToUtf16Le(&stack_u16, input)) |n| {
            return jsc.JSStringCreateWithCharacters(&stack_u16, n);
        } else |_| {}
    }
    const chars = std.unicode.utf8ToUtf16LeAlloc(std.heap.c_allocator, input) catch return null;
    defer std.heap.c_allocator.free(chars);
    return jsc.JSStringCreateWithCharacters(chars.ptr, chars.len);
}

test "typed eval: keeps live functions and raw exceptions" {
    // Spike backends use evaluateSpike (value-returning eval via native bridge).
    const engine = @import("../engine.zig");
    const id = @import("../tests/test_helpers.zig").nextInstanceId();
    try std.testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const lease = @import("../runtime/owner_admission.zig").beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try std.testing.expect(lease.allowed);
    const ctx = engine.getContext(id).?;
    const object = evaluate(ctx, "({run:()=>42})", "typed.js", "", "");
    try std.testing.expect(!object.out_of_memory and object.exception == null);
    const value = object.value orelse return error.ExpectedObject;
    defer ActiveEngine.freeValue(ctx, value);
    const function = ActiveEngine.getPropertyVal(ctx, value, "run") orelse return error.ExpectedFunction;
    defer ActiveEngine.freeValue(ctx, function);
    try std.testing.expect(ActiveEngine.isFunction(ctx, function));
    const thrown = evaluate(ctx, "throw 7", "throw.js", "", "");
    try std.testing.expect(thrown.value == null);
    const exception = thrown.exception orelse return error.ExpectedException;
    defer ActiveEngine.freeValue(ctx, exception);
    try std.testing.expectEqual(@as(f64, 7), ActiveEngine.toFloat64(ctx, exception).?);
}

test "typed eval: cache preserves live exports and never repeats side effects" {
    // Spike backends use evaluateSpike (value-returning eval via native bridge).
    const testing = std.testing;
    const engine = @import("../engine.zig");
    const id = @import("../tests/test_helpers.zig").nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const lease = @import("../runtime/owner_admission.zig").beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);
    const ctx = engine.getContext(id).?;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDirPath(testing.io, "cache");
    const directory = try temp.dir.realPathFileAlloc(testing.io, "cache", testing.allocator);
    defer testing.allocator.free(directory);
    const source = "globalThis.typedCount=(globalThis.typedCount||0)+1; ({n:typedCount,run(){return 42}})";
    const persistent_cache = @import("build_options").bytecode_cache;

    for (0..2) |index| {
        const result = evaluate(ctx, source, "exports.js", directory, "v1");
        try testing.expect(result.exception == null and !result.out_of_memory);
        try testing.expectEqual(persistent_cache and backend.active_traits.supports_persistent_bytecode_cache and index == 1, result.cache_hit);
        const value = result.value orelse return error.ExpectedExports;
        defer ActiveEngine.freeValue(ctx, value);
        const number = ActiveEngine.getPropertyVal(ctx, value, "n") orelse return error.ExpectedCount;
        defer ActiveEngine.freeValue(ctx, number);
        try testing.expectEqual(@as(f64, @floatFromInt(index + 1)), ActiveEngine.toFloat64(ctx, number).?);
        const function = ActiveEngine.getPropertyVal(ctx, value, "run") orelse return error.ExpectedFunction;
        defer ActiveEngine.freeValue(ctx, function);
        try testing.expect(ActiveEngine.isFunction(ctx, function));
    }

    if (!persistent_cache) {
        var cache_dir = try std.Io.Dir.cwd().openDir(testing.io, directory, .{ .iterate = true });
        defer cache_dir.close(testing.io);
        var entries = cache_dir.iterate();
        try testing.expect((try entries.next(testing.io)) == null);
        return;
    }

    const path = cacheFile(source, "exports.js", directory, "v1") orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(path);
    cache.writeBytes(path, "corrupt-bytecode");
    const recovered = evaluate(ctx, source, "exports.js", directory, "v1");
    try testing.expect(!recovered.cache_hit and recovered.exception == null);
    const value = recovered.value orelse return error.ExpectedRecovery;
    defer ActiveEngine.freeValue(ctx, value);
    const number = ActiveEngine.getPropertyVal(ctx, value, "n") orelse return error.ExpectedCount;
    defer ActiveEngine.freeValue(ctx, number);
    try testing.expectEqual(@as(f64, 3), ActiveEngine.toFloat64(ctx, number).?);

    const throwing = "globalThis.throwCount=(globalThis.throwCount||0)+1;throw throwCount";
    for (0..2) |index| {
        const result = evaluate(ctx, throwing, "throw-once.js", directory, "v1");
        try testing.expect(result.value == null and !result.out_of_memory);
        try testing.expectEqual(backend.active_traits.supports_persistent_bytecode_cache and index == 1, result.cache_hit);
        const exception = result.exception orelse return error.ExpectedException;
        defer ActiveEngine.freeValue(ctx, exception);
        try testing.expectEqual(@as(f64, @floatFromInt(index + 1)), ActiveEngine.toFloat64(ctx, exception).?);
    }
}

test "typed eval: exact dot and dotdot versions do not publish a cache artifact" {
    // cachePath hyphen-joins version into a filename, so ".." would become <dir>/..-<fingerprint>-....bc rather than <dir>/../....; isSafeVersion rejects exact "." and ".." on the typed_eval path.
    const testing = std.testing;
    const engine = @import("../engine.zig");
    if (!backend.active_traits.supports_persistent_bytecode_cache)
        return error.SkipZigTest;

    const id = @import("../tests/test_helpers.zig").nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const lease = @import("../runtime/owner_admission.zig").beginEval(id);
    defer engine.finishEvalEntry(id, lease);
    try testing.expect(lease.allowed);
    const ctx = engine.getContext(id).?;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDirPath(testing.io, "cache");
    const directory = try temp.dir.realPathFileAlloc(testing.io, "cache", testing.allocator);
    defer testing.allocator.free(directory);

    const source = "globalThis.__typedot__ = 1; __typedot__";
    for ([_][]const u8{ ".", ".." }) |ver| {
        const result = evaluate(ctx, source, "t.js", directory, ver);
        try testing.expect(result.exception == null and !result.out_of_memory);
        try testing.expect(!result.cache_hit);
        if (result.value) |value| ActiveEngine.freeValue(ctx, value);
        try testing.expect(cacheFile(source, "t.js", directory, ver) == null);
        var cache_dir = try std.Io.Dir.cwd().openDir(testing.io, directory, .{ .iterate = true });
        defer cache_dir.close(testing.io);
        var entries = cache_dir.iterate();
        try testing.expect((try entries.next(testing.io)) == null);
    }
}
