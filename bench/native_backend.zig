//! Direct native engine C API adapter for baseline comparison against the jsbay C ABI.

const std = @import("std");
const build_options = @import("build_options");
const jsc = @import("native_jsc.zig");

pub const backend_tag = build_options.backend;
pub const is_qjs_family = backend_tag == .quickjs or backend_tag == .quickjs_ng;
pub const is_jsc = backend_tag == .jsc;
pub const native_supported = is_qjs_family or (is_jsc and @import("builtin").os.tag == .macos);

const qjs = if (is_qjs_family) @import("qjs") else struct {};

pub const Error = error{
    NativeUnsupported,
    EngineInitFailed,
    JsException,
    InvalidState,
    OutOfMemory,
};

pub const NativeVal = if (is_qjs_family)
    qjs.JSValue
else if (is_jsc)
    jsc.JSValueRef
else
    u64;

pub const HostCallbackResult = enum(c_int) { ok = 0 };

// Direct native QuickJS helpers compiled in bench/native_qjs_ops.c with quickjs.h inlines enabled.
extern fn bench_qjs_reset_host_hits() void;
extern fn bench_qjs_get_host_hits() usize;
extern fn bench_qjs_dup_value(ctx: ?*qjs.JSContext, val: qjs.JSValue) qjs.JSValue;
extern fn bench_qjs_free_value(ctx: ?*qjs.JSContext, val: qjs.JSValue) void;
extern fn bench_qjs_new_int32(ctx: ?*qjs.JSContext, val: i32) qjs.JSValue;
extern fn bench_qjs_new_float64(ctx: ?*qjs.JSContext, val: f64) qjs.JSValue;
extern fn bench_qjs_new_string(ctx: ?*qjs.JSContext, str: [*:0]const u8) qjs.JSValue;
extern fn bench_qjs_free_cstring(ctx: ?*qjs.JSContext, ptr: ?[*:0]const u8) void;
extern fn bench_qjs_new_array_buffer_nocopy(ctx: ?*qjs.JSContext, buf: [*c]u8, len: usize) qjs.JSValue;
extern fn bench_qjs_install_host_fns(ctx: ?*qjs.JSContext) c_int;
extern fn bench_qjs_value_to_utf8_sum(ctx: ?*qjs.JSContext, val: qjs.JSValue, scratch: [*]u8, scratch_len: usize, out_sum: *u64) c_int;
extern fn bench_qjs_call_batch(ctx: ?*qjs.JSContext, fn_val: qjs.JSValue, argc: usize, args: ?[*]qjs.JSValue, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_obj_create_batch(ctx: ?*qjs.JSContext, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_prop_get_batch(ctx: ?*qjs.JSContext, obj: qjs.JSValue, key: [*:0]const u8, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_prop_get_atom_batch(ctx: ?*qjs.JSContext, obj: qjs.JSValue, key: [*:0]const u8, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_prop_set_batch(ctx: ?*qjs.JSContext, obj: qjs.JSValue, key: [*:0]const u8, write_val: qjs.JSValue, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_prop_set_atom_batch(ctx: ?*qjs.JSContext, obj: qjs.JSValue, key: [*:0]const u8, write_val: qjs.JSValue, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_retain_release_batch(ctx: ?*qjs.JSContext, obj: qjs.JSValue, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_str_roundtrip_batch(ctx: ?*qjs.JSContext, input: [*]const u8, len: usize, scratch: [*]u8, scratch_len: usize, count: usize, out_checksum: *u64) c_int;
extern fn bench_qjs_mixed_churn_batch(ctx: ?*qjs.JSContext, cb_fn: qjs.JSValue, payload: [*]const u8, payload_len: usize, scratch: [*]u8, scratch_len: usize, count: usize, out_checksum: *u64) c_int;

fn qjsMkVal(tag: i64) qjs.JSValue {
    return .{ .u = std.mem.zeroes(qjs.JSValueUnion), .tag = tag };
}

fn qjsUndefined() qjs.JSValue {
    return qjsMkVal(qjs.JS_TAG_UNDEFINED);
}

fn qjsIsException(v: qjs.JSValue) bool {
    return v.tag == qjs.JS_TAG_EXCEPTION;
}

fn qjsValueFold(v: qjs.JSValue) u64 {
    const payload: u64 = if (@hasField(qjs.JSValueUnion, "int32"))
        @as(u64, @intCast(@as(u32, @bitCast(v.u.int32))))
    else
        @intFromPtr(v.u.ptr);
    return @as(u64, @bitCast(v.tag)) ^ payload;
}

fn jscNoopDealloc(_: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {}

fn jscFreeDealloc(bytes: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    if (bytes) |p| std.c.free(p);
}

fn jscStringSliceAlloc(allocator: std.mem.Allocator, js_str: jsc.JSStringRef) ![]u8 {
    const max_len = jsc.JSStringGetMaximumUTF8CStringSize(js_str);
    const buf = try allocator.alloc(u8, max_len);
    errdefer allocator.free(buf);
    const written = jsc.JSStringGetUTF8CString(js_str, buf.ptr, max_len);
    if (written == 0) return buf[0..0];
    return buf[0 .. written - 1];
}

pub const NativeContext = struct {
    allocator: std.mem.Allocator,
    rt: if (is_qjs_family) ?*qjs.JSRuntime else void = if (is_qjs_family) null else {},
    ctx: if (is_qjs_family) ?*qjs.JSContext else if (is_jsc) jsc.JSGlobalContextRef else void = if (is_qjs_family or is_jsc) null else {},
    group: if (is_jsc) jsc.JSContextGroupRef else void = if (is_jsc) null else {},
    undef: NativeVal = undefined,
    host_callback_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Error!NativeContext {
        if (!native_supported) return error.NativeUnsupported;
        if (comptime is_qjs_family) {
            const rt = qjs.JS_NewRuntime() orelse return error.EngineInitFailed;
            errdefer qjs.JS_FreeRuntime(rt);
            const ctx = qjs.JS_NewContext(rt) orelse return error.EngineInitFailed;
            return .{
                .allocator = allocator,
                .rt = rt,
                .ctx = ctx,
                .undef = qjsUndefined(),
            };
        } else if (comptime is_jsc) {
            const group = jsc.JSContextGroupCreate() orelse return error.EngineInitFailed;
            errdefer jsc.JSContextGroupRelease(group);
            const ctx = jsc.JSGlobalContextCreateInGroup(group, null) orelse return error.EngineInitFailed;
            const undef = jsc.JSValueMakeUndefined(ctx);
            return .{
                .allocator = allocator,
                .ctx = ctx,
                .group = group,
                .undef = undef,
            };
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn deinit(self: *NativeContext) void {
        if (comptime is_qjs_family) {
            if (self.ctx) |c| qjs.JS_FreeContext(c);
            if (self.rt) |r| qjs.JS_FreeRuntime(r);
            self.ctx = null;
            self.rt = null;
        } else if (comptime is_jsc) {
            if (self.ctx) |c| jsc.JSGlobalContextRelease(c);
            if (self.group) |g| jsc.JSContextGroupRelease(g);
            self.ctx = null;
            self.group = null;
        }
    }

    pub fn eval(self: *NativeContext, source: [:0]const u8, filename: [:0]const u8) Error!NativeVal {
        if (comptime is_qjs_family) {
            const v = qjs.JS_Eval(self.ctx, source.ptr, source.len, filename.ptr, qjs.JS_EVAL_TYPE_GLOBAL);
            if (qjsIsException(v)) {
                const exc = qjs.JS_GetException(self.ctx);
                bench_qjs_free_value(self.ctx, exc);
                return error.JsException;
            }
            return v;
        } else if (comptime is_jsc) {
            const js_src = jsc.JSStringCreateWithUTF8CString(source.ptr);
            defer jsc.JSStringRelease(js_src);
            const js_url = jsc.JSStringCreateWithUTF8CString(filename.ptr);
            defer jsc.JSStringRelease(js_url);
            var exc: jsc.JSValueRef = null;
            const v = jsc.JSEvaluateScript(self.ctx, js_src, null, js_url, 1, &exc);
            if (exc != null or v == null) return error.JsException;
            return v;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn freeVal(self: *NativeContext, v: NativeVal) void {
        if (comptime is_qjs_family) {
            bench_qjs_free_value(self.ctx, v);
        }
    }

    pub fn dupVal(self: *NativeContext, v: NativeVal) NativeVal {
        if (comptime is_qjs_family) {
            return bench_qjs_dup_value(self.ctx, v);
        } else if (comptime is_jsc) {
            jsc.JSValueProtect(self.ctx, v);
            return v;
        } else {
            return v;
        }
    }

    pub fn releaseProtectedVal(self: *NativeContext, v: NativeVal) void {
        if (comptime is_qjs_family) {
            bench_qjs_free_value(self.ctx, v);
        } else if (comptime is_jsc) {
            jsc.JSValueUnprotect(self.ctx, v);
        }
    }

    pub fn protectVal(self: *NativeContext, v: NativeVal) NativeVal {
        if (comptime is_jsc) {
            jsc.JSValueProtect(self.ctx, v);
        }
        return v;
    }

    pub fn getGlobalObject(self: *NativeContext) NativeVal {
        if (comptime is_qjs_family) {
            return qjs.JS_GetGlobalObject(self.ctx);
        } else if (comptime is_jsc) {
            return @ptrCast(jsc.JSContextGetGlobalObject(self.ctx));
        } else {
            return 0;
        }
    }

    pub fn getGlobalProperty(self: *NativeContext, name: [:0]const u8) Error!NativeVal {
        const g = self.getGlobalObject();
        defer if (comptime is_qjs_family) bench_qjs_free_value(self.ctx, g);
        return self.getProperty(g, name);
    }

    pub fn getProperty(self: *NativeContext, obj: NativeVal, key: [:0]const u8) Error!NativeVal {
        if (comptime is_qjs_family) {
            const v = qjs.JS_GetPropertyStr(self.ctx, obj, key.ptr);
            if (qjsIsException(v)) {
                const exc = qjs.JS_GetException(self.ctx);
                bench_qjs_free_value(self.ctx, exc);
                return error.JsException;
            }
            return v;
        } else if (comptime is_jsc) {
            const k = jsc.JSStringCreateWithUTF8CString(key.ptr);
            defer jsc.JSStringRelease(k);
            var exc: jsc.JSValueRef = null;
            const v = jsc.JSObjectGetProperty(self.ctx, @ptrCast(@constCast(obj)), k, &exc);
            if (exc != null or v == null) return error.JsException;
            return v;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn setProperty(self: *NativeContext, obj: NativeVal, key: [:0]const u8, val: NativeVal) Error!void {
        if (comptime is_qjs_family) {
            const dup = bench_qjs_dup_value(self.ctx, val);
            const rc = qjs.JS_SetPropertyStr(self.ctx, obj, key.ptr, dup);
            if (rc < 0) return error.JsException;
        } else if (comptime is_jsc) {
            const k = jsc.JSStringCreateWithUTF8CString(key.ptr);
            defer jsc.JSStringRelease(k);
            var exc: jsc.JSValueRef = null;
            jsc.JSObjectSetProperty(self.ctx, @ptrCast(@constCast(obj)), k, val, 0, &exc);
            if (exc != null) return error.JsException;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn newObject(self: *NativeContext) Error!NativeVal {
        if (comptime is_qjs_family) {
            const obj = qjs.JS_NewObject(self.ctx);
            if (qjsIsException(obj)) return error.JsException;
            return obj;
        } else if (comptime is_jsc) {
            const obj = jsc.JSObjectMake(self.ctx, null, null) orelse return error.JsException;
            return @ptrCast(obj);
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn newNumber(self: *NativeContext, n: f64) NativeVal {
        if (comptime is_qjs_family) {
            return bench_qjs_new_float64(self.ctx, n);
        } else if (comptime is_jsc) {
            return jsc.JSValueMakeNumber(self.ctx, n);
        } else {
            return 0;
        }
    }

    pub fn newInt32(self: *NativeContext, n: i32) NativeVal {
        if (comptime is_qjs_family) {
            return bench_qjs_new_int32(self.ctx, n);
        } else if (comptime is_jsc) {
            return jsc.JSValueMakeNumber(self.ctx, @floatFromInt(n));
        } else {
            return 0;
        }
    }

    pub fn toNumber(self: *NativeContext, v: NativeVal) Error!f64 {
        if (comptime is_qjs_family) {
            var out: f64 = 0;
            if (qjs.JS_ToFloat64(self.ctx, &out, v) != 0) return error.JsException;
            return out;
        } else if (comptime is_jsc) {
            var exc: jsc.JSValueRef = null;
            const out = jsc.JSValueToNumber(self.ctx, v, &exc);
            if (exc != null) return error.JsException;
            return out;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn call(self: *NativeContext, fn_val: NativeVal, args: []const NativeVal) Error!NativeVal {
        if (comptime is_qjs_family) {
            const argv: [*c]qjs.JSValue = if (args.len == 0) null else @constCast(args.ptr);
            const res = qjs.JS_Call(self.ctx, fn_val, self.undef, @intCast(args.len), argv);
            if (qjsIsException(res)) {
                const exc = qjs.JS_GetException(self.ctx);
                bench_qjs_free_value(self.ctx, exc);
                return error.JsException;
            }
            return res;
        } else if (comptime is_jsc) {
            const argv: [*c]const jsc.JSValueRef = if (args.len == 0) null else args.ptr;
            var exc: jsc.JSValueRef = null;
            const res = jsc.JSObjectCallAsFunction(self.ctx, @ptrCast(@constCast(fn_val)), null, args.len, argv, &exc);
            if (exc != null or res == null) return error.JsException;
            return res;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn stringRoundtrip(self: *NativeContext, input: [:0]const u8, scratch: []u8) Error!u64 {
        if (comptime is_qjs_family) {
            const s = qjs.JS_NewStringLen(self.ctx, input.ptr, input.len);
            if (qjsIsException(s)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, s);
            var sum: u64 = 0;
            if (bench_qjs_value_to_utf8_sum(self.ctx, s, scratch.ptr, scratch.len, &sum) != 0) return error.JsException;
            return sum;
        } else if (comptime is_jsc) {
            const js_s = jsc.JSStringCreateWithUTF8CString(input.ptr);
            const v = jsc.JSValueMakeString(self.ctx, js_s);
            jsc.JSStringRelease(js_s);
            var exc: jsc.JSValueRef = null;
            const copy_s = jsc.JSValueToStringCopy(self.ctx, v, &exc);
            if (exc != null or copy_s == null) return error.JsException;
            defer jsc.JSStringRelease(copy_s);
            const written = jsc.JSStringGetUTF8CString(copy_s, scratch.ptr, scratch.len);
            if (written == 0) return error.JsException;
            return @as(u64, written - 1) +% scratch[0];
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn arrayBufferCopyRoundtrip(self: *NativeContext, input: []const u8, scratch: []u8) Error!u64 {
        if (comptime is_qjs_family) {
            const ab = qjs.JS_NewArrayBufferCopy(self.ctx, input.ptr, input.len);
            if (qjsIsException(ab)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, ab);
            var out_len: usize = 0;
            const ptr = qjs.JS_GetArrayBuffer(self.ctx, &out_len, ab);
            if (ptr == null or out_len != input.len) return error.JsException;
            @memcpy(scratch[0..out_len], ptr[0..out_len]);
            return @as(u64, out_len) +% scratch[0];
        } else if (comptime is_jsc) {
            const mem = std.c.malloc(input.len) orelse return error.OutOfMemory;
            const dst: [*]u8 = @ptrCast(mem);
            @memcpy(dst[0..input.len], input);
            var exc: jsc.JSValueRef = null;
            // JavaScriptCore invokes `bytesDeallocator` on both collection and constructor error, so never free `mem` manually after passing ownership.
            const ab = jsc.JSObjectMakeArrayBufferWithBytesNoCopy(self.ctx, mem, input.len, jscFreeDealloc, null, &exc);
            if (exc != null or ab == null) {
                return error.JsException;
            }
            const len = jsc.JSObjectGetArrayBufferByteLength(self.ctx, ab, &exc);
            if (exc != null or len != input.len) return error.JsException;
            const ptr = jsc.JSObjectGetArrayBufferBytesPtr(self.ctx, ab, &exc);
            if (exc != null or ptr == null) return error.JsException;
            const src: [*]const u8 = @ptrCast(ptr);
            @memcpy(scratch[0..len], src[0..len]);
            return @as(u64, len) +% scratch[0];
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn arrayBufferNoCopy(self: *NativeContext, buf: []u8) Error!u64 {
        if (comptime is_qjs_family) {
            const ab = bench_qjs_new_array_buffer_nocopy(self.ctx, buf.ptr, buf.len);
            if (qjsIsException(ab)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, ab);
            return qjsValueFold(ab);
        } else if (comptime is_jsc) {
            var exc: jsc.JSValueRef = null;
            const ab = jsc.JSObjectMakeArrayBufferWithBytesNoCopy(self.ctx, buf.ptr, buf.len, jscNoopDealloc, null, &exc);
            if (exc != null or ab == null) return error.JsException;
            return @intFromPtr(ab);
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn jsonParse(self: *NativeContext, json_text: [:0]const u8) Error!u64 {
        if (comptime is_qjs_family) {
            const v = qjs.JS_ParseJSON(self.ctx, json_text.ptr, json_text.len, "<json>");
            if (qjsIsException(v)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, v);
            return qjsValueFold(v);
        } else if (comptime is_jsc) {
            const js_s = jsc.JSStringCreateWithUTF8CString(json_text.ptr);
            defer jsc.JSStringRelease(js_s);
            const v = jsc.JSValueMakeFromJSONString(self.ctx, js_s);
            if (v == null) return error.JsException;
            return @intFromPtr(v);
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn jsonStringify(self: *NativeContext, obj: NativeVal, scratch: []u8) Error!u64 {
        if (comptime is_qjs_family) {
            const s = qjs.JS_JSONStringify(self.ctx, obj, self.undef, self.undef);
            if (qjsIsException(s)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, s);
            var sum: u64 = 0;
            if (bench_qjs_value_to_utf8_sum(self.ctx, s, scratch.ptr, scratch.len, &sum) != 0) return error.JsException;
            return sum;
        } else if (comptime is_jsc) {
            var exc: jsc.JSValueRef = null;
            const js_s = jsc.JSValueCreateJSONString(self.ctx, obj, 0, &exc);
            if (exc != null or js_s == null) return error.JsException;
            defer jsc.JSStringRelease(js_s);
            const written = jsc.JSStringGetUTF8CString(js_s, scratch.ptr, scratch.len);
            if (written == 0) return error.JsException;
            return @as(u64, written - 1) +% scratch[0];
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn bindNoopAndAdd(self: *NativeContext) Error!void {
        if (comptime is_qjs_family) {
            if (bench_qjs_install_host_fns(self.ctx) != 0) return error.JsException;
        } else if (comptime is_jsc) {
            const g = jsc.JSContextGetGlobalObject(self.ctx);
            const n1 = jsc.JSStringCreateWithUTF8CString("hostNoop");
            defer jsc.JSStringRelease(n1);
            const f1 = jsc.JSObjectMakeFunctionWithCallback(self.ctx, n1, jscNativeNoop);
            var exc: jsc.JSValueRef = null;
            jsc.JSObjectSetProperty(self.ctx, g, n1, @ptrCast(f1), 0, &exc);
            if (exc != null) return error.JsException;

            const n2 = jsc.JSStringCreateWithUTF8CString("hostAdd");
            defer jsc.JSStringRelease(n2);
            const f2 = jsc.JSObjectMakeFunctionWithCallback(self.ctx, n2, jscNativeAdd);
            jsc.JSObjectSetProperty(self.ctx, g, n2, @ptrCast(f2), 0, &exc);
            if (exc != null) return error.JsException;

            const n3 = jsc.JSStringCreateWithUTF8CString("hostVarargs");
            defer jsc.JSStringRelease(n3);
            const f3 = jsc.JSObjectMakeFunctionWithCallback(self.ctx, n3, jscNativeVarargs);
            jsc.JSObjectSetProperty(self.ctx, g, n3, @ptrCast(f3), 0, &exc);
            if (exc != null) return error.JsException;

            const n4 = jsc.JSStringCreateWithUTF8CString("hostJson");
            defer jsc.JSStringRelease(n4);
            const f4 = jsc.JSObjectMakeFunctionWithCallback(self.ctx, n4, jscNativeJson);
            jsc.JSObjectSetProperty(self.ctx, g, n4, @ptrCast(f4), 0, &exc);
            if (exc != null) return error.JsException;
        }
    }

    pub fn newStringLen(self: *NativeContext, input: [:0]const u8) Error!NativeVal {
        if (comptime is_qjs_family) {
            const s = qjs.JS_NewStringLen(self.ctx, input.ptr, input.len);
            if (qjsIsException(s)) return error.JsException;
            return s;
        } else if (comptime is_jsc) {
            const js_s = jsc.JSStringCreateWithUTF8CString(input.ptr);
            defer jsc.JSStringRelease(js_s);
            return jsc.JSValueMakeString(self.ctx, js_s);
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn compileBytecode(self: *NativeContext, source: [:0]const u8, filename: [:0]const u8) Error![]u8 {
        if (comptime is_qjs_family) {
            const flags = qjs.JS_EVAL_TYPE_GLOBAL | qjs.JS_EVAL_FLAG_COMPILE_ONLY;
            const func = qjs.JS_Eval(self.ctx, source.ptr, source.len, filename.ptr, flags);
            if (qjsIsException(func)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, func);
            var len: usize = 0;
            const ptr = qjs.JS_WriteObject(self.ctx, &len, func, qjs.JS_WRITE_OBJ_BYTECODE);
            if (ptr == null) return error.JsException;
            defer qjs.js_free(self.ctx, ptr);
            return try self.allocator.dupe(u8, ptr[0..len]);
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn runBytecode(self: *NativeContext, bytes: []const u8) Error!u64 {
        if (comptime is_qjs_family) {
            const obj = qjs.JS_ReadObject(self.ctx, bytes.ptr, bytes.len, qjs.JS_READ_OBJ_BYTECODE);
            if (qjsIsException(obj)) return error.JsException;
            const res = qjs.JS_EvalFunction(self.ctx, obj);
            if (qjsIsException(res)) return error.JsException;
            defer bench_qjs_free_value(self.ctx, res);
            return qjsValueFold(res);
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn valueToUtf8Sum(self: *NativeContext, v: NativeVal, scratch: []u8) Error!u64 {
        if (comptime is_qjs_family) {
            var sum: u64 = 0;
            if (bench_qjs_value_to_utf8_sum(self.ctx, v, scratch.ptr, scratch.len, &sum) != 0) return error.JsException;
            return sum;
        } else if (comptime is_jsc) {
            var exc: jsc.JSValueRef = null;
            const copy_s = jsc.JSValueToStringCopy(self.ctx, v, &exc);
            if (exc != null or copy_s == null) return error.JsException;
            defer jsc.JSStringRelease(copy_s);
            const written = jsc.JSStringGetUTF8CString(copy_s, scratch.ptr, scratch.len);
            if (written == 0) return error.JsException;
            return @as(u64, written - 1) +% scratch[0];
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn callBatchNative(self: *NativeContext, fn_val: NativeVal, args: []const NativeVal, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            const argv: ?[*]qjs.JSValue = if (args.len == 0) null else @constCast(args.ptr);
            if (bench_qjs_call_batch(self.ctx, fn_val, args.len, argv, target_ops, &checksum) != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            for (0..target_ops) |_| {
                const out = try self.call(fn_val, args);
                checksum +%= self.foldVal(out);
            }
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn objCreateBatchNative(self: *NativeContext, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            if (bench_qjs_obj_create_batch(self.ctx, target_ops, &checksum) != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            for (0..target_ops) |_| {
                const obj = try self.newObject();
                checksum +%= self.foldVal(obj);
            }
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn propGetBatchNative(self: *NativeContext, obj: NativeVal, key: [:0]const u8, cached: bool, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            const rc = if (cached)
                bench_qjs_prop_get_atom_batch(self.ctx, obj, key.ptr, target_ops, &checksum)
            else
                bench_qjs_prop_get_batch(self.ctx, obj, key.ptr, target_ops, &checksum);
            if (rc != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            if (cached) {
                const k = jsc.JSStringCreateWithUTF8CString(key.ptr);
                defer jsc.JSStringRelease(k);
                const obj_ref: jsc.JSObjectRef = @ptrCast(@constCast(obj));
                for (0..target_ops) |_| {
                    var exc: jsc.JSValueRef = null;
                    const v = jsc.JSObjectGetProperty(self.ctx, obj_ref, k, &exc);
                    if (exc != null or v == null) return error.JsException;
                    checksum +%= self.foldVal(v);
                }
            } else {
                for (0..target_ops) |_| {
                    const out = try self.getProperty(obj, key);
                    checksum +%= self.foldVal(out);
                }
            }
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn propSetBatchNative(self: *NativeContext, obj: NativeVal, key: [:0]const u8, write_val: NativeVal, cached: bool, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            const rc = if (cached)
                bench_qjs_prop_set_atom_batch(self.ctx, obj, key.ptr, write_val, target_ops, &checksum)
            else
                bench_qjs_prop_set_batch(self.ctx, obj, key.ptr, write_val, target_ops, &checksum);
            if (rc != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            if (cached) {
                const k = jsc.JSStringCreateWithUTF8CString(key.ptr);
                defer jsc.JSStringRelease(k);
                const obj_ref: jsc.JSObjectRef = @ptrCast(@constCast(obj));
                for (0..target_ops) |_| {
                    var exc: jsc.JSValueRef = null;
                    jsc.JSObjectSetProperty(self.ctx, obj_ref, k, write_val, 0, &exc);
                    if (exc != null) return error.JsException;
                    checksum +%= 1;
                }
            } else {
                for (0..target_ops) |_| {
                    try self.setProperty(obj, key, write_val);
                    checksum +%= 1;
                }
            }
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn retainReleaseBatchNative(self: *NativeContext, val: NativeVal, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            if (bench_qjs_retain_release_batch(self.ctx, val, target_ops, &checksum) != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            for (0..target_ops) |_| {
                const dup = self.dupVal(val);
                checksum +%= self.foldVal(dup);
                self.releaseProtectedVal(dup);
            }
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn strRoundtripBatchNative(self: *NativeContext, input: [:0]const u8, scratch: []u8, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            if (bench_qjs_str_roundtrip_batch(self.ctx, input.ptr, input.len, scratch.ptr, scratch.len, target_ops, &checksum) != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            for (0..target_ops) |_| checksum +%= try self.stringRoundtrip(input, scratch);
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn mixedChurnBatchNative(self: *NativeContext, cb_fn: NativeVal, payload: [:0]const u8, scratch: []u8, target_ops: usize) Error!u64 {
        if (comptime is_qjs_family) {
            var checksum: u64 = 0;
            if (bench_qjs_mixed_churn_batch(self.ctx, cb_fn, payload.ptr, payload.len, scratch.ptr, scratch.len, target_ops, &checksum) != 0) return error.JsException;
            return checksum;
        } else if (comptime is_jsc) {
            var checksum: u64 = 0;
            const k_id = jsc.JSStringCreateWithUTF8CString("id");
            defer jsc.JSStringRelease(k_id);
            const k_tag = jsc.JSStringCreateWithUTF8CString("tag");
            defer jsc.JSStringRelease(k_tag);
            const one_v = self.newInt32(1);
            for (0..target_ops) |i| {
                const obj = try self.newObject();
                const obj_ref: jsc.JSObjectRef = @ptrCast(@constCast(obj));
                const num_v = self.newInt32(@intCast(i % 1_000_000));
                const str_v = try self.newStringLen(payload);
                var exc: jsc.JSValueRef = null;
                jsc.JSObjectSetProperty(self.ctx, obj_ref, k_id, num_v, 0, &exc);
                if (exc != null) return error.JsException;
                jsc.JSObjectSetProperty(self.ctx, obj_ref, k_tag, str_v, 0, &exc);
                if (exc != null) return error.JsException;
                const got_str = jsc.JSObjectGetProperty(self.ctx, obj_ref, k_tag, &exc) orelse return error.JsException;
                if (exc != null) return error.JsException;
                const str_sum = try self.valueToUtf8Sum(got_str, scratch);
                const call_ret = try self.call(cb_fn, &.{ num_v, one_v });
                checksum +%= str_sum +% self.foldVal(call_ret);
            }
            return checksum;
        } else {
            return error.NativeUnsupported;
        }
    }

    pub fn foldVal(self: *NativeContext, v: NativeVal) u64 {
        _ = self;
        if (comptime is_qjs_family) {
            return qjsValueFold(v);
        } else if (comptime is_jsc) {
            return @intFromPtr(v);
        } else {
            return 0;
        }
    }
};

var g_native_host_hits: usize = 0;

pub fn resetNativeHostHits() void {
    if (comptime is_qjs_family) bench_qjs_reset_host_hits();
    g_native_host_hits = 0;
}

pub fn getNativeHostHits() usize {
    if (comptime is_qjs_family) return bench_qjs_get_host_hits();
    return g_native_host_hits;
}

fn jscNativeNoop(
    ctx: jsc.JSContextRef,
    _: jsc.JSObjectRef,
    _: jsc.JSObjectRef,
    _: usize,
    _: [*c]const jsc.JSValueRef,
    _: [*c]jsc.JSValueRef,
) callconv(.c) jsc.JSValueRef {
    g_native_host_hits += 1;
    return jsc.JSValueMakeUndefined(ctx);
}

fn jscNativeAdd(
    ctx: jsc.JSContextRef,
    _: jsc.JSObjectRef,
    _: jsc.JSObjectRef,
    argc: usize,
    argv: [*c]const jsc.JSValueRef,
    exc: [*c]jsc.JSValueRef,
) callconv(.c) jsc.JSValueRef {
    g_native_host_hits += 1;
    if (argc < 2) return jsc.JSValueMakeNumber(ctx, 0);
    const a = jsc.JSValueToNumber(ctx, argv[0], exc);
    const b = jsc.JSValueToNumber(ctx, argv[1], exc);
    return jsc.JSValueMakeNumber(ctx, a + b);
}

fn jscNativeVarargs(
    ctx: jsc.JSContextRef,
    _: jsc.JSObjectRef,
    _: jsc.JSObjectRef,
    argc: usize,
    argv: [*c]const jsc.JSValueRef,
    exc: [*c]jsc.JSValueRef,
) callconv(.c) jsc.JSValueRef {
    g_native_host_hits += 1;
    if (argc < 8) return jsc.JSValueMakeNumber(ctx, -1);
    var sum: f64 = 0;
    const num_indices = [_]usize{ 0, 3, 4, 7 };
    for (num_indices) |idx| {
        sum += jsc.JSValueToNumber(ctx, argv[idx], exc);
    }
    var buf: [256]u8 = undefined;
    const str_indices = [_]usize{ 1, 5 };
    for (str_indices) |idx| {
        const js_s = jsc.JSValueToStringCopy(ctx, argv[idx], exc);
        if (js_s != null) {
            const written = jsc.JSStringGetUTF8CString(js_s, &buf, buf.len);
            jsc.JSStringRelease(js_s);
            if (written > 0) sum += @floatFromInt(written - 1);
        }
    }
    const bool_indices = [_]usize{ 2, 6 };
    for (bool_indices) |idx| {
        if (jsc.JSValueToBoolean(ctx, argv[idx])) sum += 1;
    }
    return jsc.JSValueMakeNumber(ctx, sum);
}

fn jscNativeJson(
    ctx: jsc.JSContextRef,
    _: jsc.JSObjectRef,
    _: jsc.JSObjectRef,
    argc: usize,
    argv: [*c]const jsc.JSValueRef,
    exc: [*c]jsc.JSValueRef,
) callconv(.c) jsc.JSValueRef {
    g_native_host_hits += 1;
    if (argc < 1) return jsc.JSValueMakeNumber(ctx, -1);
    const js_s = jsc.JSValueCreateJSONString(ctx, argv[0], 0, exc);
    if (js_s == null) return jsc.JSValueMakeNumber(ctx, -1);
    defer jsc.JSStringRelease(js_s);
    var buf: [1024]u8 = undefined;
    const written = jsc.JSStringGetUTF8CString(js_s, &buf, buf.len);
    if (written == 0) return jsc.JSValueMakeNumber(ctx, -1);
    const round_s = jsc.JSStringCreateWithUTF8CString(&buf);
    defer jsc.JSStringRelease(round_s);
    return jsc.JSValueMakeFromJSONString(ctx, round_s);
}
