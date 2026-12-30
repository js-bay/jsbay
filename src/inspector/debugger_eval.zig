//! Paused-frame receiver, scope, and expression evaluation helpers for native debuggers.

const std = @import("std");
const backend = @import("../backend.zig");
const engine = @import("../engine.zig");
const debugger = @import("debugger.zig");

extern "c" fn puts([*:0]const u8) c_int;
extern "c" fn fflush(?*anyopaque) c_int;

pub const FrameEval = struct {
    ok: bool,
    text: []u8,
};

pub const FrameValue = struct {
    value: ?backend.ActiveEngine.Value = null,
    exception: ?backend.ActiveEngine.Value = null,
};

/// Releases cached debugger evaluation helper factories using their recorded context.
pub fn freeEvalFactories(binding: *debugger.Binding, ctx: backend.ActiveEngine.Context) void {
    if (comptime !@import("build_options").inspector or !backend.isQuickJsApiBackend(backend.active_backend)) return;
    inline for (.{ &binding.eval_sloppy_factory, &binding.eval_strict_factory, &binding.eval_tdz_factory }) |slot| {
        if (slot.*) |val| {
            backend.ActiveEngine.freeValue(ctx, val);
            slot.* = null;
        }
    }
    binding.eval_factory_ctx = null;
}

/// Releases cached debugger evaluation helper factories if any were compiled for `binding`.
pub fn freeEvalFactoriesIfCached(binding: *debugger.Binding) void {
    if (comptime !@import("build_options").inspector or !backend.isQuickJsApiBackend(backend.active_backend)) return;
    const ctx = binding.eval_factory_ctx orelse return;
    freeEvalFactories(binding, ctx);
}

/// The receiver of a paused frame, when it is an object. Caller frees it. Engine thread only, while paused.
pub fn copyDebugThis(instance_id: i32, frame_index: i32) ?backend.ActiveEngine.Value {
    if (comptime !@import("build_options").inspector) return null;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const ctx = engine.getContext(instance_id) orelse return null;
        return backend.ActiveEngineModule.c_api.escargot_debugger_this(ctx, frame_index);
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return null;
    const ctx = engine.getContext(instance_id) orelse return null;
    const c_api = backend.ActiveEngineModule.c_api;
    const qjs = c_api.qjs;
    const local = qjs.JS_CopyDebugScope(ctx, frame_index, 0);
    if (local.tag == backend.ActiveEngineModule.qjs.JS_TAG_EXCEPTION) {
        c_api.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
        return null;
    }
    defer backend.ActiveEngine.freeValue(ctx, local);
    const this_val = qjs.JS_GetPropertyStr(ctx, local, "this");
    if (c_api.jsIsException(this_val)) {
        c_api.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
        return null;
    }
    if (c_api.jsIsUndefined(this_val) or c_api.jsbay_qjs_JS_IsObject(this_val) == 0) {
        backend.ActiveEngine.freeValue(ctx, this_val);
        return null;
    }
    return this_val;
}

/// Copies a frame scope (`0` local, `1` closure, `2` global). Caller frees the returned value.
pub fn copyDebugScope(instance_id: i32, frame_index: i32, scope: u8) ?backend.ActiveEngine.Value {
    if (comptime !@import("build_options").inspector) return null;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        const ctx = engine.getContext(instance_id) orelse return null;
        return backend.ActiveEngineModule.c_api.escargot_debugger_scope(ctx, frame_index, scope);
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return null;
    const ctx = engine.getContext(instance_id) orelse return null;
    const c_api = backend.ActiveEngineModule.c_api;
    const qjs = c_api.qjs;
    const value = qjs.JS_CopyDebugScope(ctx, frame_index, scope);
    if (value.tag == backend.ActiveEngineModule.qjs.JS_TAG_EXCEPTION) {
        c_api.jsbay_qjs_JS_FreeValue(ctx, qjs.JS_GetException(ctx));
        return null;
    }
    return value;
}

/// Preserves primitive types and retained object identity for a paused-frame expression. The caller releases either returned engine value on the owner thread.
pub fn evalDebugFrameValue(instance_id: i32, frame_index: i32, expr: []const u8) FrameValue {
    if (comptime !@import("build_options").inspector or !backend.supportsDebugger(backend.active_backend)) return .{};
    const ctx = engine.getContext(instance_id) orelse return .{};
    const c_api = backend.ActiveEngineModule.c_api;
    if (comptime backend.isEscargotBackend(backend.active_backend)) {
        var exception: c_api.Value = null;
        const result = c_api.escargot_debugger_eval_frame(ctx, frame_index, expr.ptr, expr.len, &exception);
        if (exception) |thrown| return .{ .exception = thrown };
        if (result) |value| return .{ .value = value };
        return .{};
    }
    if (comptime !backend.isQuickJsApiBackend(backend.active_backend)) return .{};
    const qjs = c_api.qjs;
    const strict_flag = qjs.JS_GetDebugFrameStrict(ctx, frame_index);
    const has_frame = strict_flag >= 0;
    const is_strict = strict_flag > 0;
    const local = if (has_frame)
        qjs.JS_CopyDebugScope(ctx, frame_index, 0)
    else
        qjs.JS_NewObjectProto(ctx, c_api.JS_NULL);
    if (c_api.jsIsException(local)) return .{ .exception = qjs.JS_GetException(ctx) };
    defer c_api.jsbay_qjs_JS_FreeValue(ctx, local);
    if (has_frame) {
        const closure = qjs.JS_CopyDebugScope(ctx, frame_index, 1);
        if (c_api.jsIsException(closure)) return .{ .exception = qjs.JS_GetException(ctx) };
        if (qjs.JS_SetPrototype(ctx, local, closure) < 0) {
            c_api.jsbay_qjs_JS_FreeValue(ctx, closure);
            return .{ .exception = qjs.JS_GetException(ctx) };
        }
        c_api.jsbay_qjs_JS_FreeValue(ctx, closure);
    }
    const this_atom = qjs.JS_NewAtom(ctx, "this");
    if (this_atom == qjs.JS_ATOM_NULL) return .{ .exception = qjs.JS_GetException(ctx) };
    defer qjs.JS_FreeAtom(ctx, this_atom);
    const has_this = qjs.JS_HasProperty(ctx, local, this_atom);
    if (has_this < 0) return .{ .exception = qjs.JS_GetException(ctx) };
    var has_raw_this = false;
    var raw_this: qjs.JSValue = c_api.JS_UNDEFINED;
    if (has_this > 0) {
        raw_this = qjs.JS_GetProperty(ctx, local, this_atom);
        if (c_api.jsIsException(raw_this)) return .{ .exception = qjs.JS_GetException(ctx) };
        has_raw_this = true;
    }
    defer if (has_raw_this) c_api.jsbay_qjs_JS_FreeValue(ctx, raw_this);
    const this_tdz = has_raw_this and raw_this.tag == qjs.JS_TAG_UNINITIALIZED;
    const sloppy_factory_source = "(function(){with(arguments[0]){return function(){return eval(arguments[0]);};}})";
    const strict_factory_source = "(function(){with(arguments[0]){return function(){'use strict';return eval(arguments[0]);};}})";
    const tdz_factory_source = "(function(){with(arguments[0]){return class extends null{constructor(){return {value:eval(arguments[0])};}}}})";
    const factory_kind: enum { sloppy, strict, tdz } = if (this_tdz) .tdz else if (is_strict) .strict else .sloppy;
    const factory_source = switch (factory_kind) {
        .sloppy => sloppy_factory_source,
        .strict => strict_factory_source,
        .tdz => tdz_factory_source,
    };
    const helper = blk: {
        var suppressed = false;
        if (debugger.lockBinding(instance_id)) |binding| {
            defer binding.mutex.unlock();
            if (binding.eval_factory_ctx) |cached_ctx| {
                if (cached_ctx != ctx) freeEvalFactories(binding, cached_ctx);
            }
            const slot: *?qjs.JSValue = switch (factory_kind) {
                .sloppy => &binding.eval_sloppy_factory,
                .strict => &binding.eval_strict_factory,
                .tdz => &binding.eval_tdz_factory,
            };
            if (slot.*) |cached| break :blk c_api.jsbay_qjs_JS_DupValue(ctx, cached);
            _ = binding.condition_source_suppression.fetchAdd(1, .seq_cst);
            suppressed = true;
        }
        defer if (suppressed) {
            if (debugger.lockBinding(instance_id)) |binding| {
                defer binding.mutex.unlock();
                _ = binding.condition_source_suppression.fetchSub(1, .seq_cst);
            }
        };
        if (comptime @import("build_options").debug_eval_contract_probe) {
            _ = puts("JSBAY_DEBUG_EVAL_HELPER_COMPILED");
            _ = fflush(null);
        }
        const compiled = qjs.JS_Eval(ctx, factory_source.ptr, factory_source.len, "<debugger>", qjs.JS_EVAL_TYPE_GLOBAL);
        if (c_api.jsIsException(compiled)) return .{ .exception = qjs.JS_GetException(ctx) };
        qjs.JS_MarkDebugEvalHelper(compiled);
        if (debugger.lockBinding(instance_id)) |binding| {
            defer binding.mutex.unlock();
            if (binding.eval_factory_ctx) |cached_ctx| {
                if (cached_ctx != ctx) freeEvalFactories(binding, cached_ctx);
            }
            const slot: *?qjs.JSValue = switch (factory_kind) {
                .sloppy => &binding.eval_sloppy_factory,
                .strict => &binding.eval_strict_factory,
                .tdz => &binding.eval_tdz_factory,
            };
            if (slot.*) |prev| c_api.jsbay_qjs_JS_FreeValue(ctx, prev);
            slot.* = compiled;
            binding.eval_factory_ctx = ctx;
            break :blk c_api.jsbay_qjs_JS_DupValue(ctx, compiled);
        }
        break :blk compiled;
    };
    defer c_api.jsbay_qjs_JS_FreeValue(ctx, helper);
    const expression = qjs.JS_NewStringLen(ctx, expr.ptr, expr.len);
    if (c_api.jsIsException(expression)) return .{ .exception = qjs.JS_GetException(ctx) };
    defer c_api.jsbay_qjs_JS_FreeValue(ctx, expression);
    var local_arg = local;
    const runner = qjs.JS_Call(ctx, helper, c_api.JS_UNDEFINED, 1, &local_arg);
    if (c_api.jsIsException(runner)) return .{ .exception = qjs.JS_GetException(ctx) };
    defer c_api.jsbay_qjs_JS_FreeValue(ctx, runner);
    var expr_arg = expression;
    if (this_tdz) {
        const boxed = qjs.JS_CallConstructor(ctx, runner, 1, &expr_arg);
        if (c_api.jsIsException(boxed)) return .{ .exception = qjs.JS_GetException(ctx) };
        defer c_api.jsbay_qjs_JS_FreeValue(ctx, boxed);
        const value = qjs.JS_GetPropertyStr(ctx, boxed, "value");
        if (c_api.jsIsException(value)) return .{ .exception = qjs.JS_GetException(ctx) };
        return .{ .value = value };
    }
    var free_target_this = false;
    const target_this = if (has_raw_this)
        raw_this
    else if (!is_strict) blk: {
        free_target_this = true;
        break :blk qjs.JS_GetGlobalObject(ctx);
    } else c_api.JS_UNDEFINED;
    defer if (free_target_this) c_api.jsbay_qjs_JS_FreeValue(ctx, target_this);
    const value = qjs.JS_Call(ctx, runner, target_this, 1, &expr_arg);
    if (c_api.jsIsException(value)) return .{ .exception = qjs.JS_GetException(ctx) };
    return .{ .value = value };
}

/// Evaluate `expr` in a paused frame. Caller frees `text`. Engine thread only.
pub fn evalDebugFrame(instance_id: i32, frame_index: i32, expr: []const u8) FrameEval {
    if (comptime !@import("build_options").inspector) return .{ .ok = false, .text = &.{} };
    const ctx = engine.getContext(instance_id) orelse return .{ .ok = false, .text = &.{} };
    const ActiveEngine = backend.ActiveEngine;
    const result = evalDebugFrameValue(instance_id, frame_index, expr);
    if (result.exception) |thrown| {
        const text = ActiveEngine.valueToString(ctx, thrown) orelse
            std.heap.c_allocator.dupe(u8, "exception") catch &.{};
        ActiveEngine.freeValue(ctx, thrown);
        return .{ .ok = false, .text = @constCast(text) };
    }
    const value = result.value orelse return .{ .ok = false, .text = &.{} };
    const text = ActiveEngine.valueToString(ctx, value) orelse
        std.heap.c_allocator.dupe(u8, "") catch &.{};
    ActiveEngine.freeValue(ctx, value);
    return .{ .ok = true, .text = @constCast(text) };
}

test "debugger: negative frame index is rejected and cached factories track their context" {
    if (comptime !@import("build_options").inspector or !backend.isQuickJsApiBackend(backend.active_backend)) return;
    const rt = backend.ActiveEngine.newRuntime() orelse return error.OutOfMemory;
    defer backend.ActiveEngine.freeRuntime(rt);
    const ctx = backend.ActiveEngine.newContext(rt) orelse return error.OutOfMemory;
    defer backend.ActiveEngine.freeContext(ctx);
    const c_api = backend.ActiveEngineModule.c_api;
    const qjs = c_api.qjs;

    const Probe = struct {
        var strict_neg: c_int = 99;
        var has_local_secret: bool = true;
        var scope_is_global: bool = true;
        fn call(call_ctx: ?*qjs.JSContext, _: qjs.JSValue, _: c_int, _: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
            strict_neg = qjs.JS_GetDebugFrameStrict(call_ctx, -1);
            const scope = qjs.JS_CopyDebugScope(call_ctx, -1, 0);
            if (!c_api.jsIsException(scope)) {
                defer c_api.jsbay_qjs_JS_FreeValue(call_ctx, scope);
                const call_global = qjs.JS_GetGlobalObject(call_ctx);
                defer c_api.jsbay_qjs_JS_FreeValue(call_ctx, call_global);
                scope_is_global = qjs.JS_IsSameValue(call_ctx, scope, call_global);
                const atom = qjs.JS_NewAtom(call_ctx, "frame_secret");
                if (atom != qjs.JS_ATOM_NULL) {
                    has_local_secret = qjs.JS_HasProperty(call_ctx, scope, atom) > 0;
                    qjs.JS_FreeAtom(call_ctx, atom);
                }
            }
            return c_api.JS_UNDEFINED;
        }
    };
    const global = qjs.JS_GetGlobalObject(ctx);
    defer c_api.jsbay_qjs_JS_FreeValue(ctx, global);
    _ = qjs.JS_SetPropertyStr(ctx, global, "__probe_neg__", c_api.jsbay_qjs_JS_NewCFunction(ctx, &Probe.call, "__probe_neg__", 0));
    const script = "(function() { var frame_secret = 42; __probe_neg__(); })()";
    const val = qjs.JS_Eval(ctx, script.ptr, script.len, "neg-frame.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!c_api.jsIsException(val));
    c_api.jsbay_qjs_JS_FreeValue(ctx, val);
    try std.testing.expectEqual(@as(c_int, -1), Probe.strict_neg);
    try std.testing.expect(!Probe.has_local_secret);
    try std.testing.expect(!Probe.scope_is_global);

    // Unrequested COMPILE_ONLY evals must not retain compiled source URL metadata.
    const compile_src = "1 + 1\n//# sourceURL=unrequested.js";
    const compiled_unreq = qjs.JS_Eval(ctx, compile_src.ptr, compile_src.len, "unreq.js", qjs.JS_EVAL_TYPE_GLOBAL | backend.ActiveEngineModule.QJS_EVAL_FLAG_COMPILE_ONLY);
    try std.testing.expect(!c_api.jsIsException(compiled_unreq));
    c_api.jsbay_qjs_JS_FreeValue(ctx, compiled_unreq);
    const taken_unreq = qjs.jsbay_qjs_take_compiled_source_url(ctx);
    if (taken_unreq != null) qjs.js_free(ctx, taken_unreq);
    try std.testing.expect(taken_unreq == null);

    // Requested COMPILE_ONLY eval captures and transfers the source URL, then clears the flag.
    qjs.jsbay_qjs_set_capture_compiled_source_url(ctx, 1);
    defer qjs.jsbay_qjs_set_capture_compiled_source_url(ctx, 0);
    const req_src = "1 + 1\n//# sourceURL=requested.js";
    const compiled_req = qjs.JS_Eval(ctx, req_src.ptr, req_src.len, "req.js", qjs.JS_EVAL_TYPE_GLOBAL | backend.ActiveEngineModule.QJS_EVAL_FLAG_COMPILE_ONLY);
    try std.testing.expect(!c_api.jsIsException(compiled_req));
    c_api.jsbay_qjs_JS_FreeValue(ctx, compiled_req);
    const taken_req = qjs.jsbay_qjs_take_compiled_source_url(ctx);
    try std.testing.expect(taken_req != null);
    defer qjs.js_free(ctx, taken_req);
    try std.testing.expectEqualStrings("requested.js", std.mem.span(taken_req));

    // Cached eval factories must release through their recorded context even when getContext() no longer resolves.
    const binding = try std.heap.c_allocator.create(debugger.Binding);
    binding.* = .{ .instance_id = -42, .runtime = rt };
    defer debugger.destroyBinding(binding);
    const compiled = qjs.JS_Eval(ctx, "(() => 1)", 9, "<factory-test>", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!c_api.jsIsException(compiled));
    binding.eval_sloppy_factory = compiled;
    binding.eval_factory_ctx = ctx;
    binding.execution_armed.store(true, .seq_cst);
    debugger.disarmExecution(binding);
    try std.testing.expect(binding.eval_sloppy_factory == null);
    try std.testing.expect(binding.eval_factory_ctx == null);
}
