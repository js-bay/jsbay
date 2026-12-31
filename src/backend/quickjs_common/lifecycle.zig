//! Shared QuickJS backend struct — lifecycle (Runtime/Context create/free), evaluation, console + timer registration, and cross-backend Value/Context type aliases.

const std = @import("std");

pub fn create(
    comptime c: type,
    comptime exec: type,
    comptime value_mixin: type,
    comptime exception: type,
    comptime console_cb: type,
    comptime timers_cb: type,
    comptime jobs_cb: type,
    comptime stack_budget: type,
    comptime types: type,
    comptime install_queue_microtask: bool,
) type {
    const qjs = c.qjs;

    return struct {
        pub const Backend = struct {
            pub const Runtime = ?*qjs.JSRuntime;
            pub const Context = ?*qjs.JSContext;
            pub const Value = qjs.JSValue;

            pub const undefinedValue = value_mixin.undefinedValue;
            pub const nullValue = value_mixin.nullValue;
            pub const dupValue = value_mixin.dupValue;
            pub const freeValue = value_mixin.freeValue;
            pub const tryFreeNonFinal = value_mixin.tryFreeNonFinal;
            pub const isFunction = value_mixin.isFunction;
            pub const isUndefined = value_mixin.isUndefined;
            pub const isNull = value_mixin.isNull;
            pub const isBool = value_mixin.isBool;
            pub const isNumber = value_mixin.isNumber;
            pub const isString = value_mixin.isString;
            pub const isSymbol = value_mixin.isSymbol;
            pub const isObjectVal = value_mixin.isObjectVal;
            pub const isArray = value_mixin.isArray;
            pub const sameValue = value_mixin.sameValue;
            pub const toBool = value_mixin.toBool;
            pub const toInt32 = value_mixin.toInt32;
            pub const toFloat64 = value_mixin.toFloat64;
            pub const newBoolVal = value_mixin.newBoolVal;
            pub const newInt32Val = value_mixin.newInt32Val;
            pub const newFloat64Val = value_mixin.newFloat64Val;
            pub const newStringVal = value_mixin.newStringVal;
            pub const newArray = value_mixin.newArray;
            pub const newNullVal = value_mixin.newNullVal;
            pub const newUndefinedVal = value_mixin.newUndefinedVal;
            pub const getPropertyVal = value_mixin.getPropertyVal;
            pub const hasProperty = value_mixin.hasProperty;
            pub const getIndex = value_mixin.getIndex;
            pub const getLength = value_mixin.getLength;
            pub const callFunction = value_mixin.callFunction;
            pub const jsonParseVal = value_mixin.jsonParseVal;
            pub const jsonStringifyVal = value_mixin.jsonStringifyVal;
            pub const valueToStringAlloc = value_mixin.valueToStringAlloc;
            pub const valueToStringVal = value_mixin.valueToStringVal;
            pub const isArrayBufferVal = value_mixin.isArrayBufferVal;
            pub const isTypedArrayVal = value_mixin.isTypedArrayVal;
            pub const getArrayBufferSliceVal = value_mixin.getArrayBufferSliceVal;
            pub const getTypedArrayBytesVal = value_mixin.getTypedArrayBytesVal;
            pub const newArrayBufferCopyVal = value_mixin.newArrayBufferCopyVal;
            pub const newArrayBufferNoCopyVal = value_mixin.newArrayBufferNoCopyVal;
            pub const newTypedArrayFromBufferVal = value_mixin.newTypedArrayFromBufferVal;
            pub const jsIsException = value_mixin.jsIsException;
            pub const jsIsUndefined = value_mixin.jsIsUndefined;
            pub const jsIsNull = value_mixin.jsIsNull;
            pub const jsIsObject = value_mixin.jsIsObject;
            pub const getAndFormatException = value_mixin.getAndFormatException;
            pub const jsonStringify = value_mixin.jsonStringify;
            pub const valueToString = value_mixin.valueToString;
            pub const isDate = value_mixin.isDate;
            pub const toDateMs = value_mixin.toDateMs;
            pub const newDate = value_mixin.newDate;
            pub const isBigInt = value_mixin.isBigInt;
            pub const toBigIntI64 = value_mixin.toBigIntI64;
            pub const toBigIntU64 = value_mixin.toBigIntU64;
            pub const newBigIntI64 = value_mixin.newBigIntI64;
            pub const newBigIntU64 = value_mixin.newBigIntU64;
            pub const isMap = value_mixin.isMap;
            pub const isSet = value_mixin.isSet;
            pub const mapSetToJson = value_mixin.mapSetToJson;
            pub const newMapFromJson = value_mixin.newMapFromJson;
            pub const newSetFromJson = value_mixin.newSetFromJson;
            pub const mapSize = value_mixin.mapSize;
            pub const setSize = value_mixin.setSize;
            pub const newMap = value_mixin.newMap;
            pub const newSet = value_mixin.newSet;
            pub const mapSet = value_mixin.mapSet;
            pub const setAdd = value_mixin.setAdd;
            pub const isDataView = value_mixin.isDataView;
            pub const BackendDataViewInfo = value_mixin.BackendDataViewInfo;
            pub const dataViewInfo = value_mixin.dataViewInfo;
            pub const newDataViewFromBuffer = value_mixin.newDataViewFromBuffer;
            pub const MapForEachFn = value_mixin.MapForEachFn;
            pub const SetForEachFn = value_mixin.SetForEachFn;
            pub const mapForEach = value_mixin.mapForEach;
            pub const setForEach = value_mixin.setForEach;

            // ---- Lifecycle ----

            pub fn newRuntime() ?Runtime {
                const rt = qjs.JS_NewRuntime() orelse return null;
                jobs_cb.install(rt);
                if (exec.execState(rt) == null) {
                    qjs.JS_FreeRuntime(rt);
                    return null;
                }
                return rt;
            }

            pub fn setMaxStackSize(rt: Runtime, size: usize) void {
                const st = exec.execState(rt) orelse {
                    // Keep the native guard enabled with the conservative fallback if bookkeeping state cannot be allocated.
                    qjs.JS_SetMaxStackSize(rt, stack_budget.conservative_limit);
                    return;
                };
                st.configured_stack_size = size;
                exec.updateStackBudget(rt, st, exec.anchorFrame());
            }

            pub fn newContext(rt: Runtime) ?Context {
                const ctx = qjs.JS_NewContext(rt);
                return if (ctx != null) ctx else null;
            }

            pub fn freeContext(ctx: Context) void {
                // Drop dup'd rejection records while the context can still free them.
                exception.dropRejectionState(ctx);
                qjs.JS_FreeContext(ctx);
            }

            pub fn freeRuntime(rt: Runtime) void {
                exception.forgetRejectionRuntime(rt);
                // The ExecState is freed by the runtime finalizer registered in execState.
                qjs.JS_FreeRuntime(rt);
            }

            pub fn runGc(rt: Runtime) void {
                qjs.JS_RunGC(rt);
            }

            // ---- Context opaque ----

            pub fn setContextOpaque(ctx: Context, data: ?*anyopaque) void {
                qjs.JS_SetContextOpaque(ctx, data);
            }

            pub fn getContextOpaque(ctx: Context) ?*anyopaque {
                return qjs.JS_GetContextOpaque(ctx);
            }

            pub fn instanceIdFromCtx(ctx: Context) i32 {
                const ptr = getContextOpaque(ctx);
                return @bitCast(@as(u32, @truncate(@intFromPtr(ptr))));
            }

            // ---- Evaluation ----

            pub fn eval(ctx: Context, script: []const u8, filename: []const u8) types.EvalResult {
                return evalWithResultMode(ctx, script, filename, true);
            }

            pub fn evalDiscardingResult(ctx: Context, script: []const u8, filename: []const u8) types.EvalResult {
                return evalWithResultMode(ctx, script, filename, false);
            }

            fn evalWithResultMode(ctx: Context, script: []const u8, filename: []const u8, stringify_result: bool) types.EvalResult {
                if (!exec.enterJs(ctx)) return .{ .result = null, .err = exec.cross_thread_reentry_msg, .err_is_heap = false };
                defer exec.leaveJs(ctx);
                const fname = std.heap.c_allocator.dupeSentinel(u8, filename, 0) catch return .{ .result = null, .err = "Failed to allocate filename", .err_is_heap = false };
                defer std.heap.c_allocator.free(fname);
                // Defensively copy into a NUL-terminated buffer because JS_Eval may read one byte past input_len during lexing.
                const src = std.heap.c_allocator.dupeSentinel(u8, script, 0) catch return .{ .result = null, .err = "Failed to allocate script", .err_is_heap = false };
                defer std.heap.c_allocator.free(src);
                exec.syncStackTopForJs(ctx);
                const result = qjs.JS_Eval(ctx, src.ptr, src.len, fname.ptr, qjs.JS_EVAL_TYPE_GLOBAL);

                if (c.jsIsException(result)) {
                    // JavaScript jobs belong to this eval turn even when evaluation throws.
                    defer _ = exec.takePendingJobDrainInterrupted(ctx);
                    defer processPendingJobs(ctx);
                    const msg = exception.getAndFormatException(ctx);
                    return .{ .result = null, .err = msg orelse "JavaScript error", .err_is_heap = msg != null };
                }

                processPendingJobs(ctx);
                if (exec.takePendingJobDrainInterrupted(ctx)) {
                    c.jsbay_qjs_JS_FreeValue(ctx, result);
                    return .{ .result = null, .err = "InternalError: interrupted", .err_is_heap = false };
                }

                if (!stringify_result) {
                    c.jsbay_qjs_JS_FreeValue(ctx, result);
                    return .{};
                }
                const ret = if (c.jsIsUndefined(result) or c.jsIsNull(result)) null else if (c.jsIsObject(result)) exception.jsonStringify(ctx, result) else exception.valueToString(ctx, result);

                c.jsbay_qjs_JS_FreeValue(ctx, result);
                return .{ .result = ret, .err = null };
            }

            // ---- Pending jobs ----

            pub fn hasPendingCheckpointWork(ctx: Context) bool {
                if (ctx == null) return false;
                const rt = qjs.JS_GetRuntime(ctx);
                const job_pending = qjs.JS_IsJobPending(rt);
                if (if (@TypeOf(job_pending) == bool) job_pending else job_pending != 0) return true;
                if (exception.hasAnyQueuedRejections()) return true;
                if (@import("../../runtime/owner_admission.zig").hasPendingDeferredDrain()) return true;
                const pending = qjs.JS_HasException(ctx);
                return if (@TypeOf(pending) == bool) pending else pending != 0;
            }

            pub fn processPendingJobs(ctx: Context) void {
                exec.processPendingJobsImpl(ctx);
                // Deferred finalizers were only enqueued from the GC callback. Run them on this turn, after pending jobs, off the finalizer stack.
                if (ctx == null) return;
                @import("../../runtime/owner_admission.zig").runDeferredDrain(instanceIdFromCtx(ctx));
            }

            // ---- API registration ----

            const LazyConsole = struct {
                const sync = @import("wake_loop");
                var class_mu: sync.Mutex = .{};
                var class_id: qjs.JSClassID = 0;

                const MaterializeStatus = enum { detached, kept_lazy, exception };

                fn materializeOnto(ctx: ?*qjs.JSContext, target: qjs.JSValue) MaterializeStatus {
                    const ext = qjs.JS_IsExtensible(ctx, target);
                    if (ext < 0) return .exception;
                    if (ext == 0) return .kept_lazy;
                    for (console_cb.console_bindings) |binding| {
                        const atom = qjs.JS_NewAtom(ctx, binding.js_name);
                        if (atom == 0) return .exception;
                        defer qjs.JS_FreeAtom(ctx, atom);
                        const own = qjs.JS_GetOwnProperty(ctx, null, target, atom);
                        if (own < 0) return .exception;
                        if (own > 0) continue; // Preserve host/application-replaced methods.
                        const func = c.jsbay_qjs_JS_NewCFunctionMagic(
                            ctx,
                            &console_cb.jsConsoleLog,
                            binding.js_name,
                            1,
                            qjs.JS_CFUNC_generic_magic,
                            binding.magic,
                        );
                        if (c.jsIsException(func)) return .exception;
                        const def = qjs.JS_DefinePropertyValue(ctx, target, atom, func, qjs.JS_PROP_C_W_E);
                        if (def < 0) return .exception;
                    }
                    const obj_proto = qjs.JS_GetClassProto(ctx, 1); // JS_CLASS_OBJECT
                    if (c.jsIsException(obj_proto)) return .exception;
                    defer c.jsbay_qjs_JS_FreeValue(ctx, obj_proto);
                    const set_rc = qjs.JS_SetPrototype(ctx, target, obj_proto);
                    if (set_rc < 0) return .exception;
                    return if (set_rc > 0) .detached else .kept_lazy;
                }

                fn lazyGet(
                    ctx: ?*qjs.JSContext,
                    proto: qjs.JSValue,
                    atom: qjs.JSAtom,
                    receiver: qjs.JSValue,
                ) callconv(.c) qjs.JSValue {
                    // Check if receiver has proto as its direct prototype; if so, materialize all console methods onto receiver once and detach proto.
                    if (c.jsIsObject(receiver)) {
                        const r_proto = qjs.JS_GetPrototype(ctx, receiver);
                        const is_same = !c.jsIsException(r_proto) and value_mixin.sameValue(ctx, r_proto, proto);
                        if (!c.jsIsException(r_proto)) c.jsbay_qjs_JS_FreeValue(ctx, r_proto);
                        if (is_same) {
                            switch (materializeOnto(ctx, receiver)) {
                                .detached => return qjs.JS_GetProperty(ctx, receiver, atom),
                                .exception => return c.JS_EXCEPTION,
                                .kept_lazy => {}, // Non-extensible receiver: fall through without recursing.
                            }
                        }
                    }
                    const name_c = qjs.JS_AtomToCString(ctx, atom);
                    if (name_c != null) {
                        defer qjs.JS_FreeCString(ctx, name_c);
                        const name = std.mem.span(name_c);
                        for (console_cb.console_bindings) |binding| {
                            if (std.mem.eql(u8, name, std.mem.span(binding.js_name))) {
                                return c.jsbay_qjs_JS_NewCFunctionMagic(
                                    ctx,
                                    &console_cb.jsConsoleLog,
                                    binding.js_name,
                                    1,
                                    qjs.JS_CFUNC_generic_magic,
                                    binding.magic,
                                );
                            }
                        }
                    }
                    const obj_proto = qjs.JS_GetClassProto(ctx, 1);
                    if (c.jsIsException(obj_proto)) return c.JS_UNDEFINED;
                    defer c.jsbay_qjs_JS_FreeValue(ctx, obj_proto);
                    return qjs.JS_GetProperty(ctx, obj_proto, atom);
                }

                fn lazyHas(
                    ctx: ?*qjs.JSContext,
                    _: qjs.JSValue,
                    atom: qjs.JSAtom,
                ) callconv(.c) c_int {
                    const name_c = qjs.JS_AtomToCString(ctx, atom);
                    if (name_c != null) {
                        defer qjs.JS_FreeCString(ctx, name_c);
                        const name = std.mem.span(name_c);
                        for (console_cb.console_bindings) |binding| {
                            if (std.mem.eql(u8, name, std.mem.span(binding.js_name))) return 1;
                        }
                    }
                    const obj_proto = qjs.JS_GetClassProto(ctx, 1);
                    if (c.jsIsException(obj_proto)) return -1;
                    defer c.jsbay_qjs_JS_FreeValue(ctx, obj_proto);
                    return qjs.JS_HasProperty(ctx, obj_proto, atom);
                }

                var exotic = qjs.JSClassExoticMethods{
                    .get_own_property = null,
                    .get_own_property_names = null,
                    .delete_property = null,
                    .define_own_property = null,
                    .has_property = lazyHas,
                    .get_property = lazyGet,
                    .set_property = null,
                };

                fn ensureClass(rt: ?*qjs.JSRuntime) qjs.JSClassID {
                    var cid = @atomicLoad(qjs.JSClassID, &class_id, .acquire);
                    if (cid == 0) {
                        class_mu.lock();
                        defer class_mu.unlock();
                        cid = @atomicLoad(qjs.JSClassID, &class_id, .monotonic);
                        if (cid == 0) {
                            var allocated: qjs.JSClassID = 0;
                            _ = c.JS_NewClassID(rt, &allocated);
                            @atomicStore(qjs.JSClassID, &class_id, allocated, .release);
                            cid = allocated;
                        }
                    }
                    const def = qjs.JSClassDef{
                        .class_name = "JsBayLazyConsoleProto",
                        .finalizer = null,
                        .gc_mark = null,
                        .call = null,
                        .exotic = &exotic,
                    };
                    _ = qjs.JS_NewClass(rt, cid, &def);
                    return cid;
                }
            };

            pub fn registerConsole(ctx: Context) void {
                const rt = qjs.JS_GetRuntime(ctx);
                const cid = LazyConsole.ensureClass(rt);
                const global = qjs.JS_GetGlobalObject(ctx);
                const proto = qjs.JS_NewObjectClass(ctx, @intCast(cid));
                const console = qjs.JS_NewObjectProto(ctx, proto);
                c.jsbay_qjs_JS_FreeValue(ctx, proto);
                _ = qjs.JS_SetPropertyStr(ctx, global, "console", console);
                c.jsbay_qjs_JS_FreeValue(ctx, global);
            }

            pub fn registerTimers(ctx: Context) void {
                const global = qjs.JS_GetGlobalObject(ctx);
                _ = qjs.JS_SetPropertyStr(ctx, global, "setTimeout", c.jsbay_qjs_JS_NewCFunction(ctx, &timers_cb.jsSetTimeout, "setTimeout", 2));
                _ = qjs.JS_SetPropertyStr(ctx, global, "setInterval", c.jsbay_qjs_JS_NewCFunction(ctx, &timers_cb.jsSetInterval, "setInterval", 2));
                const clear = c.jsbay_qjs_JS_NewCFunction(ctx, &timers_cb.jsClearTimer, "clearTimeout", 1);
                _ = qjs.JS_SetPropertyStr(ctx, global, "clearTimeout", c.jsbay_qjs_JS_DupValue(ctx, clear));
                _ = qjs.JS_SetPropertyStr(ctx, global, "clearInterval", clear);
                c.jsbay_qjs_JS_FreeValue(ctx, global);
                if (install_queue_microtask) _ = c.jsbay_qjs_JS_InstallQueueMicrotask(ctx);
            }

            pub fn callFunctionNoArgs(ctx: Context, func: Value) ?[]const u8 {
                if (!exec.enterJs(ctx)) return null;
                defer exec.leaveJs(ctx);
                const global = qjs.JS_GetGlobalObject(ctx);
                exec.syncStackTopForJs(ctx);
                const result = qjs.JS_Call(ctx, func, global, 0, null);
                c.jsbay_qjs_JS_FreeValue(ctx, global);
                if (c.jsIsException(result)) {
                    const err_msg = exception.getAndFormatException(ctx);
                    c.jsbay_qjs_JS_FreeValue(ctx, result);
                    return err_msg;
                }
                c.jsbay_qjs_JS_FreeValue(ctx, result);
                return null;
            }

            /// Invoke an asynchronous callback and expose its original exception to the typed observer before formatting it for existing diagnostics.
            pub fn callFunctionNoArgsObserved(ctx: Context, func: Value, instance_id: i32) ?[]const u8 {
                if (!exec.enterJs(ctx)) return null;
                defer exec.leaveJs(ctx);
                const global = qjs.JS_GetGlobalObject(ctx);
                exec.syncStackTopForJs(ctx);
                const result = qjs.JS_Call(ctx, func, global, 0, null);
                c.jsbay_qjs_JS_FreeValue(ctx, global);
                if (c.jsIsException(result)) {
                    const exc = qjs.JS_GetException(ctx);
                    exception.reportAsyncUncaught(ctx, instance_id, exc);
                    const err_msg = exception.formatExceptionValue(ctx, exc);
                    c.jsbay_qjs_JS_FreeValue(ctx, exc);
                    c.jsbay_qjs_JS_FreeValue(ctx, result);
                    return err_msg;
                }
                c.jsbay_qjs_JS_FreeValue(ctx, result);
                return null;
            }

            // ---- Public helpers for consumers (bridge, etc.) ----

            pub fn getGlobalObject(ctx: Context) Value {
                return qjs.JS_GetGlobalObject(ctx);
            }

            pub fn newObject(ctx: Context) Value {
                return qjs.JS_NewObject(ctx);
            }

            /// Set a property keyed by a NUL-terminated name string. Consumes `val`.
            pub fn setPropertyStr(ctx: Context, obj: Value, name: [*:0]const u8, val: Value) void {
                _ = qjs.JS_SetPropertyStr(ctx, obj, name, val);
            }

            pub fn newCFunction(ctx: Context, func: ?*const fn (?*qjs.JSContext, qjs.JSValue, c_int, [*c]qjs.JSValue) callconv(.c) qjs.JSValue, name: [*:0]const u8, length: c_int) Value {
                return c.jsbay_qjs_JS_NewCFunction(ctx, func, name, length);
            }
        };
    };
}
