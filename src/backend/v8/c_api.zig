//! FFI declarations and C-heap helpers for the V8 C++ bridge.
const std = @import("std");

pub const Runtime = opaque {};
pub const Context = opaque {};
pub const Inspector = opaque {};
pub const Value = ?*anyopaque;

pub const EvalResultC = extern struct {
    result: ?[*]u8,
    result_len: usize,
    err: ?[*]u8,
    err_len: usize,
};

pub const ValueResultC = extern struct {
    value: Value,
    err: ?[*:0]u8,
};

pub const OpResult = extern struct {
    value: Value,
    exception: Value,
};

pub const BoolOpResult = extern struct {
    value: bool,
    exception: Value,
};

pub const InspectorEmitFn = *const fn (session_id: u64, json: [*]const u8, len: usize, delivery_token: u64, user_data: ?*anyopaque) callconv(.c) bool;
pub const InspectorCloseFn = *const fn (session_id: u64, user_data: ?*anyopaque) callconv(.c) void;
pub const InspectorEnqueueFn = *const fn (run: *const fn (?*anyopaque) callconv(.c) void, cancel: *const fn (?*anyopaque) callconv(.c) void, task_data: ?*anyopaque, user_data: ?*anyopaque) callconv(.c) bool;
pub const InspectorMessageInfo = extern struct {
    id: i64,
    flags: u32,
    method: ?[*]const u8,
    method_len: usize,
    script_id: ?[*]const u8,
    script_id_len: usize,
    expression: ?[*]const u8,
    expression_len: usize,
};
pub const InspectorInfoSink = *const fn (?*anyopaque, *const InspectorMessageInfo) callconv(.c) void;
pub const InspectorParseFn = *const fn ([*]const u8, usize, InspectorInfoSink, ?*anyopaque) callconv(.c) bool;

pub const NativeFn = *const fn (ctx: ?*Context, this_val: Value, args: ?[*]const Value, argc: usize, user_data: ?*anyopaque) callconv(.c) Value;
pub const F64HostFn = *const fn (user_data: ?*anyopaque, argc: usize, args: ?[*]const f64, out_value: *f64) callconv(.c) c_int;
pub const AbortMsgFn = *const fn (abort_ctx: ?*anyopaque) callconv(.c) ?[*:0]const u8;
pub const AbortBoolFn = *const fn (abort_ctx: ?*anyopaque) callconv(.c) bool;
pub const TurnCallbackFn = *const fn (user_data: ?*anyopaque) callconv(.c) c_int;
pub const NativeDataFree = *const fn (ctx: ?*Context, user_data: ?*anyopaque) callconv(.c) void;

pub const LocalValueC = extern struct {
    payload: u64 = 0,
    status: u8 = 0,
    kind: u8 = 0,
    type_kind: u8 = 0,
    reserved: u8 = 0,
    reserved2: u32 = 0,
};

pub const LocalHostFn = *const fn (ctx: ?*Context, this_val: *const LocalValueC, args: ?[*]const LocalValueC, argc: usize, user_data: ?*anyopaque) callconv(.c) LocalValueC;

pub const F64CallResultC = extern struct {
    status: c_int,
    value: f64,
    exception: Value,
};
pub const MapForEachCFn = *const fn (ctx: ?*Context, cb_ctx: ?*anyopaque, key: Value, val: Value) callconv(.c) bool;
pub const SetForEachCFn = *const fn (ctx: ?*Context, cb_ctx: ?*anyopaque, val: Value) callconv(.c) bool;
pub const BufferDeleter = *const fn (user_data: ?*anyopaque) callconv(.c) void;
pub const ExternalFinalizer = *const fn (?*anyopaque) callconv(.c) void;
pub const WeakFinalizer = *const fn (?*anyopaque) callconv(.c) void;
pub const NhFinalize = *const fn (?*anyopaque) callconv(.c) void;

pub const HostValueC = extern struct {
    tag: u32,
    reserved: u32,
    number: f64,
    ptr: ?[*]const u8,
    len: usize,
};

pub const HostGetFn = *const fn (instance_id: i32, user_data: ?*anyopaque, name: [*]const u8, name_len: usize, out: *HostValueC) callconv(.c) ?[*:0]const u8;
pub const HostSetFn = *const fn (instance_id: i32, user_data: ?*anyopaque, name: [*]const u8, name_len: usize, value: *const HostValueC) callconv(.c) ?[*:0]const u8;
pub const HostNamesFn = *const fn (instance_id: i32, user_data: ?*anyopaque, out_names: *?[*]const [*]const u8, out_lens: *?[*]const usize, out_count: *usize) callconv(.c) void;
pub const HostFinalizeFn = *const fn (user_data: ?*anyopaque) callconv(.c) void;
pub const RejectionTrackerFn = *const fn (instance_id: i32, handled: bool, reason: [*]const u8, reason_len: usize, userdata: ?*anyopaque) callconv(.c) void;
pub const SampleCb = *const fn (instance_id: i32) callconv(.c) void;

pub extern fn v8_runtime_new(max_heap_bytes: u64) ?*Runtime;
pub extern fn v8_runtime_init_config_failed() c_int;
pub extern fn v8_runtime_free(rt: ?*Runtime) void;
pub extern fn v8_runtime_gc(rt: ?*Runtime) void;
pub extern fn v8_runtime_terminate(rt: ?*Runtime) void;
pub extern fn v8_runtime_cancel_terminate(rt: ?*Runtime) void;
pub extern fn v8_runtime_watch_deadline(rt: ?*Runtime, timeout_ms: u64) bool;
pub extern fn v8_runtime_set_sample_watch(rt: ?*Runtime, active: bool, instance_id: i32, cb: ?SampleCb) void;
pub extern fn v8_runtime_allocated_bytes(rt: ?*Runtime) u64;
pub extern fn v8_runtime_heap_size(rt: ?*Runtime) u64;
pub extern fn v8_runtime_memory_usage(rt: ?*Runtime, out_allocated_bytes: ?*u64, out_heap_size: ?*u64, out_malloc_bytes: ?*u64) void;
pub extern fn v8_cached_data_version_tag() u32;

pub extern fn v8_context_new(rt: ?*Runtime) ?*Context;
pub extern fn v8_context_free(ctx: ?*Context) void;
pub extern fn v8_context_suspend_owner(ctx: ?*Context) void;
pub extern fn v8_context_resume_owner(ctx: ?*Context) void;
pub extern fn v8_context_set_opaque(ctx: ?*Context, opaque_ptr: ?*anyopaque) void;
pub extern fn v8_context_get_opaque(ctx: ?*Context) ?*anyopaque;

pub extern fn v8_inspector_start(ctx: ?*Context, instance_id: i32, emit: ?InspectorEmitFn, close: ?InspectorCloseFn, enqueue: ?InspectorEnqueueFn, user_data: ?*anyopaque, parse: ?InspectorParseFn, max_message_bytes: usize, max_backlog_bytes: usize) ?*Inspector;
pub extern fn v8_inspector_session_open(inspector: ?*Inspector, session_id: u64) bool;
pub extern fn v8_inspector_message(inspector: ?*Inspector, session_id: u64, json: [*]const u8, len: usize) bool;
pub extern fn v8_inspector_session_close(inspector: ?*Inspector, session_id: u64) void;
pub extern fn v8_inspector_delivery_complete(inspector: ?*Inspector, session_id: u64, delivery_token: u64) void;
pub extern fn v8_inspector_set_delivery_observer(inspector: ?*Inspector, observed: bool) void;
pub extern fn v8_inspector_close_sessions(inspector: ?*Inspector) void;
pub extern fn v8_inspector_stop(inspector: ?*Inspector) void;
pub extern fn v8_inspector_console(ctx: ?*Context, args: ?[*]const Value, argc: usize, level: c_int) void;

pub extern fn v8_eval(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) EvalResultC;
pub extern fn v8_eval_discarding_result(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) EvalResultC;
pub extern fn v8_eval_result_free(r: EvalResultC) void;
pub extern fn v8_eval_value(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) ValueResultC;
pub extern fn v8_value_result_free_err(r: ValueResultC) void;

pub extern fn v8_undefined() Value;
pub extern fn v8_null() Value;
pub extern fn v8_new_bool(ctx: ?*Context, v: bool) Value;
pub extern fn v8_new_int32(ctx: ?*Context, v: i32) Value;
pub extern fn v8_new_float64(ctx: ?*Context, v: f64) Value;
pub extern fn v8_new_string(ctx: ?*Context, utf8: [*]const u8, len: usize) Value;
pub extern fn v8_new_string_utf16(ctx: ?*Context, utf16: [*]const u16, len: usize) Value;
pub extern fn v8_new_object(ctx: ?*Context) Value;
pub extern fn v8_new_array(ctx: ?*Context, len: u32) Value;
pub extern fn v8_dup(ctx: ?*Context, v: Value) Value;
pub extern fn v8_free_value(ctx: ?*Context, v: Value) void;

pub extern fn v8_is_undefined(v: Value) bool;
pub extern fn v8_is_null(v: Value) bool;
pub extern fn v8_is_bool(v: Value) bool;
pub extern fn v8_is_number(v: Value) bool;
pub extern fn v8_is_string(v: Value) bool;
pub extern fn v8_is_symbol(v: Value) bool;
pub extern fn v8_is_object(v: Value) bool;
pub extern fn v8_is_array(ctx: ?*Context, v: Value) bool;
pub extern fn v8_is_function(ctx: ?*Context, v: Value) bool;
pub extern fn v8_is_constructor(ctx: ?*Context, v: Value) bool;

pub extern fn v8_to_bool(ctx: ?*Context, v: Value) bool;
pub extern fn v8_to_int32(ctx: ?*Context, v: Value, out: *i32) bool;
pub extern fn v8_to_float64(ctx: ?*Context, v: Value, out: *f64) bool;
pub extern fn v8_value_to_utf8(ctx: ?*Context, v: Value) ?[*:0]u8;
pub extern fn v8_value_to_utf8_n(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u8;
pub extern fn v8_value_to_utf16_n(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u16;
pub extern fn v8_json_stringify(ctx: ?*Context, v: Value) ?[*:0]u8;
pub extern fn v8_json_parse(ctx: ?*Context, utf8: [*]const u8, len: usize) Value;

pub extern fn v8_get_global(ctx: ?*Context) Value;
pub extern fn v8_get_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) Value;
pub extern fn v8_set_property(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value) bool;
pub extern fn v8_has_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) bool;
pub extern fn v8_call(ctx: ?*Context, fn_val: Value, this_val: Value, args: ?[*]const Value, argc: usize, out_err: *?[*:0]u8) Value;
pub extern fn v8_process_pending_jobs(ctx: ?*Context) void;

pub extern fn v8_get_index(ctx: ?*Context, obj: Value, index: u32) Value;
pub extern fn v8_get_length(ctx: ?*Context, obj: Value, out_len: *u32) bool;
pub extern fn v8_set_index(ctx: ?*Context, obj: Value, index: u32, val: Value) bool;
pub extern fn v8_set_length(ctx: ?*Context, obj: Value, length: u32) bool;
pub extern fn v8_define_data_property(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value, writable: bool) bool;
pub extern fn v8_strict_equal(ctx: ?*Context, a: Value, b: Value) bool;
pub extern fn v8_same_value(ctx: ?*Context, a: Value, b: Value) bool;
pub extern fn v8_new_symbol(ctx: ?*Context, desc: ?[*]const u8, desc_len: usize) Value;
pub extern fn v8_symbol_for(ctx: ?*Context, key: ?[*]const u8, key_len: usize) Value;

pub extern fn v8_is_date(ctx: ?*Context, v: Value) bool;
pub extern fn v8_date_to_ms(ctx: ?*Context, v: Value, out: *i64) bool;
pub extern fn v8_new_date(ctx: ?*Context, ms: i64) Value;
pub extern fn v8_is_bigint(v: Value) bool;
pub extern fn v8_new_bigint_i64(ctx: ?*Context, v: i64) Value;
pub extern fn v8_new_bigint_u64(ctx: ?*Context, v: u64) Value;
pub extern fn v8_bigint_to_i64_ctx(ctx: ?*Context, v: Value, out: *i64) bool;
pub extern fn v8_bigint_to_u64_ctx(ctx: ?*Context, v: Value, out: *u64) bool;

pub extern fn v8_is_map(ctx: ?*Context, v: Value) bool;
pub extern fn v8_is_set(ctx: ?*Context, v: Value) bool;
pub extern fn v8_new_map(ctx: ?*Context) Value;
pub extern fn v8_new_set(ctx: ?*Context) Value;
pub extern fn v8_map_set(ctx: ?*Context, map: Value, key: Value, val: Value) bool;
pub extern fn v8_set_add(ctx: ?*Context, set: Value, val: Value) bool;
pub extern fn v8_map_size(ctx: ?*Context, map: Value) usize;
pub extern fn v8_set_size(ctx: ?*Context, set: Value) usize;
pub extern fn v8_map_to_json(ctx: ?*Context, map: Value) ?[*:0]u8;
pub extern fn v8_set_to_json(ctx: ?*Context, set: Value) ?[*:0]u8;
pub extern fn v8_new_map_from_json(ctx: ?*Context, json: [*]const u8, len: usize) Value;
pub extern fn v8_new_set_from_json(ctx: ?*Context, json: [*]const u8, len: usize) Value;
pub extern fn v8_map_foreach(ctx: ?*Context, map: Value, cb_ctx: ?*anyopaque, cb: MapForEachCFn) bool;
pub extern fn v8_set_foreach(ctx: ?*Context, set: Value, cb_ctx: ?*anyopaque, cb: SetForEachCFn) bool;

pub extern fn v8_is_array_buffer(ctx: ?*Context, v: Value) bool;
pub extern fn v8_is_typed_array(ctx: ?*Context, v: Value) bool;
pub extern fn v8_is_data_view(ctx: ?*Context, v: Value) bool;
pub extern fn v8_new_array_buffer_copy(ctx: ?*Context, bytes: [*]const u8, len: usize) Value;
pub extern fn v8_new_array_buffer_no_copy(ctx: ?*Context, bytes: [*]u8, len: usize, deleter: ?BufferDeleter, user_data: ?*anyopaque) Value;
pub extern fn v8_array_buffer_data(ctx: ?*Context, ab: Value, out_len: *usize) ?[*]u8;
pub extern fn v8_new_typed_array(ctx: ?*Context, ab: Value, kind: c_int, byte_offset: usize, length: usize) Value;
pub extern fn v8_typed_array_data(ctx: ?*Context, ta: Value, byte_offset: *usize, byte_length: *usize, kind: *c_int) ?[*]u8;
pub extern fn v8_new_data_view(ctx: ?*Context, ab: Value, byte_offset: usize, byte_length: usize) Value;
pub extern fn v8_data_view_data(ctx: ?*Context, dv: Value, byte_offset: *usize, byte_length: *usize, buffer_byte_length: *usize) ?[*]u8;

pub extern fn v8_make_function(ctx: ?*Context, name: [*:0]const u8, fn_ptr: NativeFn, user_data: ?*anyopaque) Value;
pub extern fn v8_make_function_ex(ctx: ?*Context, name: [*:0]const u8, fn_ptr: NativeFn, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn v8_make_f64_function_ex(ctx: ?*Context, name: [*:0]const u8, f64_fn: F64HostFn, abort_fn: ?AbortMsgFn, abort_ctx: ?*anyopaque, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn v8_make_local_function_ex(ctx: ?*Context, name: [*:0]const u8, local_fn: LocalHostFn, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn v8_throw(ctx: ?*Context, message: [*:0]const u8) void;
pub extern fn v8_take_throw_value(ctx: ?*Context, exception: Value) bool;
pub extern fn v8_throw_static(ctx: ?*Context, message: [*:0]const u8) void;

pub extern fn v8_turn_run(ctx: ?*Context, cb: TurnCallbackFn, user_data: ?*anyopaque) c_int;
pub extern fn v8_new_ascii_string(ctx: ?*Context, ascii: [*]const u8, len: usize) Value;
pub extern fn v8_string_copy_utf8_into(ctx: ?*Context, v: Value, dst: ?[*]u8, capacity: usize, out_len: *usize) c_int;

pub extern fn v8_key_create(ctx: ?*Context, utf8: [*]const u8, len: usize) ?*anyopaque;
pub extern fn v8_key_free(ctx: ?*Context, key: ?*anyopaque) void;
pub extern fn v8_get_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque) OpResult;
pub extern fn v8_set_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque, val: Value) OpResult;
pub extern fn v8_has_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque) BoolOpResult;
pub extern fn v8_delete_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque) BoolOpResult;
pub extern fn v8_get_index_result(ctx: ?*Context, obj: Value, index: u32) OpResult;
pub extern fn v8_set_index_result(ctx: ?*Context, obj: Value, index: u32, val: Value) OpResult;
pub extern fn v8_get_key_local(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque) LocalValueC;
pub extern fn v8_set_key_local(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque, val: LocalValueC) LocalValueC;
pub extern fn v8_has_key_local(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque) BoolOpResult;
pub extern fn v8_get_index_local(ctx: ?*Context, obj: LocalValueC, index: u32) LocalValueC;
pub extern fn v8_set_index_local(ctx: ?*Context, obj: LocalValueC, index: u32, val: LocalValueC) LocalValueC;
pub extern fn v8_call_local(ctx: ?*Context, fn_val: Value, this_val: LocalValueC, args: ?[*]const LocalValueC, argc: usize) LocalValueC;
pub extern fn v8_construct_local(ctx: ?*Context, ctor: Value, args: ?[*]const LocalValueC, argc: usize) LocalValueC;
pub extern fn v8_call_f64_result(ctx: ?*Context, fn_val: Value, this_val: Value, args_f64: ?[*]const f64, argc: usize, extract_result: bool) F64CallResultC;
pub extern fn v8_record_call_f64_result(ctx: ?*Context, fn_val: Value, this_val: Value, keys: ?[*]const ?*anyopaque, values_f64: ?[*]const f64, field_count: usize, abort_fn: ?AbortBoolFn, abort_ctx: ?*anyopaque, extract_result: bool) F64CallResultC;

pub extern fn v8_atom_new(ctx: ?*Context, utf8: [*]const u8, len: usize) ?*anyopaque;
pub extern fn v8_atom_free(atom: ?*anyopaque) void;
pub extern fn v8_atom_to_utf8_n(ctx: ?*Context, atom: ?*anyopaque, out_len: *usize) ?[*]u8;
pub extern fn v8_get_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque) Value;
pub extern fn v8_set_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque, val: Value) bool;
pub extern fn v8_has_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque) bool;

pub extern fn v8_is_error(ctx: ?*Context, v: Value) bool;
pub extern fn v8_new_error(ctx: ?*Context, kind: c_int, message: [*]const u8, message_len: usize) Value;
pub extern fn v8_get_property_result(ctx: ?*Context, obj: Value, key: [*:0]const u8) OpResult;
pub extern fn v8_json_parse_result(ctx: ?*Context, utf8: [*]const u8, len: usize) OpResult;
pub extern fn v8_json_stringify_result(ctx: ?*Context, v: Value) OpResult;
pub extern fn v8_value_to_string_result(ctx: ?*Context, v: Value) OpResult;
pub extern fn v8_set_property_result(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value) OpResult;
pub extern fn v8_call_result(ctx: ?*Context, fn_val: Value, this_val: Value, args: ?[*]const Value, argc: usize) OpResult;
pub extern fn v8_construct(ctx: ?*Context, ctor: Value, args: ?[*]const Value, argc: usize) OpResult;
pub extern fn v8_has_in(ctx: ?*Context, obj: Value, key: [*:0]const u8) BoolOpResult;
pub extern fn v8_delete_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) BoolOpResult;
pub extern fn v8_own_keys(ctx: ?*Context, obj: Value) OpResult;
pub extern fn v8_instance_of(ctx: ?*Context, value: Value, ctor: Value) BoolOpResult;

pub extern fn v8_promise_create(ctx: ?*Context, out_promise: *Value, out_resolve: *Value, out_reject: *Value) bool;
pub extern fn v8_is_promise(ctx: ?*Context, v: Value) bool;
pub extern fn v8_promise_state(ctx: ?*Context, v: Value) c_int;
pub extern fn v8_promise_result(ctx: ?*Context, v: Value) Value;
pub extern fn v8_object_identity(ctx: ?*Context, v: Value) u64;
pub extern fn v8_set_rejection_tracker(ctx: ?*Context, instance_id: i32, fn_ptr: ?RejectionTrackerFn, userdata: ?*anyopaque) bool;

pub extern fn v8_new_external(ctx: ?*Context, ptr: ?*anyopaque, fin: ?ExternalFinalizer) Value;
pub extern fn v8_get_external(ctx: ?*Context, v: Value) ?*anyopaque;
pub extern fn v8_is_external(ctx: ?*Context, v: Value) bool;
pub extern fn v8_weak_attach_finalizer(ctx: ?*Context, target: Value, user_data: ?*anyopaque, cb: WeakFinalizer) bool;
pub extern fn v8_weak_ref_create(ctx: ?*Context, target: Value) ?*anyopaque;
pub extern fn v8_weak_ref_is_collected(weak_ref: ?*const anyopaque) bool;
pub extern fn v8_weak_ref_get_live(ctx: ?*Context, weak_ref: ?*anyopaque) Value;
pub extern fn v8_weak_ref_release(ctx: ?*Context, weak_ref: ?*anyopaque) void;
pub extern fn v8_get_pristine_bind(ctx: ?*Context) Value;

pub const RootIdentity = opaque {};
pub extern fn v8_root_identity_create(ctx: ?*Context, v: Value) ?*RootIdentity;
pub extern fn v8_root_protect(ctx: ?*Context, id: ?*RootIdentity) Value;
pub extern fn v8_root_identity_free(ctx: ?*Context, id: ?*RootIdentity) void;

pub extern fn v8_host_object_create(ctx: ?*Context, instance_id: i32, user_data: ?*anyopaque, get_fn: ?HostGetFn, set_fn: ?HostSetFn, names_fn: ?HostNamesFn, finalize_fn: ?HostFinalizeFn) Value;
pub extern fn v8_native_handle_create(ctx: ?*Context, handle_data: ?*anyopaque, call_fn: ?NativeFn, finalize: ?NhFinalize) Value;
pub extern fn v8_native_handle_get(ctx: ?*Context, v: Value) ?*anyopaque;
pub extern fn v8_native_handle_is(ctx: ?*Context, v: Value) bool;

const c_malloc = std.c.malloc;
const c_realloc = std.c.realloc;
const c_free = std.c.free;

fn libcAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() > @alignOf(std.c.max_align_t)) return null;
    const actual_len = @max(len, @alignOf(std.c.max_align_t));
    const ptr = c_malloc(actual_len) orelse return null;
    return @ptrCast(ptr);
}

fn libcResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    return new_len <= memory.len;
}

fn libcRemap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() > @alignOf(std.c.max_align_t)) return null;
    const actual_len = @max(new_len, @alignOf(std.c.max_align_t));
    const ptr = c_realloc(memory.ptr, actual_len) orelse return null;
    return @ptrCast(ptr);
}

fn libcFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    c_free(memory.ptr);
}

const libc_vtable = std.mem.Allocator.VTable{
    .alloc = libcAlloc,
    .resize = libcResize,
    .remap = libcRemap,
    .free = libcFree,
};

pub const c_mem: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &libc_vtable,
};

pub fn cStringToOwned(ptr: ?[*:0]u8) ?[]u8 {
    const p = ptr orelse return null;
    const slice = std.mem.span(p);
    if (slice.len == 0) {
        c_free(p);
        return @constCast(&[_]u8{});
    }
    return slice;
}

pub fn takeMallocSlice(ptr: ?[*]u8, len: usize) ?[]u8 {
    const p = ptr orelse return null;
    if (len == 0) {
        c_free(p);
        return @constCast(&[_]u8{});
    }
    return p[0..len];
}

pub const err_oom_sentinel = std.math.maxInt(usize);

/// Decode an error slice returned alongside `V8EvalResult`, treating `err_oom_sentinel` as static non-heap storage.
pub fn decodeEvalError(err_ptr: ?[*]u8, err_len: usize, fallback: []const u8) struct { slice: []const u8, is_heap: bool } {
    if (err_ptr != null and err_len == err_oom_sentinel) {
        return .{ .slice = "Out of memory", .is_heap = false };
    }
    const err = takeMallocSlice(err_ptr, err_len) orelse fallback;
    return .{ .slice = err, .is_heap = err.len > 0 };
}

pub fn contextInstanceId(ctx: ?*Context) i32 {
    const c = ctx orelse return 0;
    if (v8_context_get_opaque(c)) |p| {
        return @bitCast(@as(u32, @truncate(@intFromPtr(p))));
    }
    return @import("../../runtime/instance_map.zig").findByContextAddr(@intFromPtr(c)) orelse 0;
}

pub fn contextAllocator(ctx: ?*Context) std.mem.Allocator {
    const c = ctx orelse return c_mem;
    const instance_id = contextInstanceId(c);
    if (@import("../../runtime/instance_map.zig").getInstance(instance_id)) |inst| return inst.allocator;
    return c_mem;
}
