//! C ABI declarations for the OpenHarmony JSVM bridge implemented in jsvm_bridge.c.

const std = @import("std");

pub const Runtime = opaque {};
pub const Context = opaque {};
pub const ValSlot = opaque {};
pub const RootIdentity = opaque {};
pub const Value = ?*ValSlot;

pub const EvalResultC = extern struct {
    result: ?[*]u8,
    result_len: usize,
    err: ?[*]u8,
    err_len: usize,
};

pub const ValueResultC = extern struct {
    value: Value,
    exception: Value,
    err: ?[*]u8,
    err_len: usize,
};

pub const OpResultC = extern struct {
    value: Value,
    exception: Value,
};

pub const BoolOpResultC = extern struct {
    value: bool,
    exception: Value,
};

pub const NativeFn = *const fn (ctx: ?*Context, this_val: Value, args: ?[*]const Value, argc: usize, user_data: ?*anyopaque) callconv(.c) Value;
pub const F64HostFn = *const fn (user_data: ?*anyopaque, argc: usize, args: ?[*]const f64, out_value: *f64) callconv(.c) c_int;
pub const AbortMsgFn = *const fn (abort_ctx: ?*anyopaque) callconv(.c) ?[*:0]const u8;
pub const AbortBoolFn = *const fn (abort_ctx: ?*anyopaque) callconv(.c) bool;
pub const TurnCallbackFn = *const fn (user_data: ?*anyopaque) callconv(.c) c_int;
pub const NativeDataFree = *const fn (ctx: ?*Context, user_data: ?*anyopaque) callconv(.c) void;

pub const F64CallResultC = extern struct {
    status: c_int,
    value: f64,
    exception: Value,
};

pub const LocalValueC = extern struct {
    payload: u64 = 0,
    status: u8 = 0,
    kind: u8 = 0,
    type_kind: u8 = 0,
    reserved: u8 = 0,
    reserved2: u32 = 0,
};

pub const LocalHostFn = *const fn (ctx: ?*Context, this_val: *const LocalValueC, args: ?[*]const LocalValueC, argc: usize, user_data: ?*anyopaque) callconv(.c) LocalValueC;
pub const BufferDeleter = *const fn (user_data: ?*anyopaque) callconv(.c) void;
pub const FinalizeFn = *const fn (user_data: ?*anyopaque) callconv(.c) void;
pub const MapForEachFn = *const fn (ctx: ?*Context, cb_ctx: ?*anyopaque, key: Value, val: Value) callconv(.c) bool;
pub const SetForEachFn = *const fn (ctx: ?*Context, cb_ctx: ?*anyopaque, val: Value) callconv(.c) bool;
pub const RejectionTrackerFn = *const fn (instance_id: i32, handled: bool, reason: [*]const u8, len: usize, user_data: ?*anyopaque) callconv(.c) void;

pub extern fn jsvm_runtime_new(max_heap_bytes: u64, out_init_failed: ?*c_int) ?*Runtime;
pub extern fn jsvm_runtime_free(rt: ?*Runtime) void;
pub extern fn jsvm_runtime_gc(rt: ?*Runtime) void;
pub extern fn jsvm_runtime_heap_stats(rt: ?*Runtime, out_used: *u64, out_total: *u64) void;

pub extern fn jsvm_context_new(rt: ?*Runtime, out_oom: ?*c_int) ?*Context;
pub extern fn jsvm_context_free(ctx: ?*Context) void;
pub extern fn jsvm_context_set_opaque(ctx: ?*Context, opaque_ptr: ?*anyopaque) void;
pub extern fn jsvm_context_get_opaque(ctx: ?*Context) ?*anyopaque;
pub extern fn jsvm_context_suspend_owner(ctx: ?*Context) void;
pub extern fn jsvm_context_resume_owner(ctx: ?*Context) void;
pub extern fn jsvm_context_in_active_scope(ctx: ?*Context) bool;

pub extern fn jsvm_free_bytes(ptr: ?*anyopaque) void;

pub extern fn jsvm_eval(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize, stringify_result: bool) EvalResultC;
pub extern fn jsvm_eval_result_free(r: EvalResultC) void;
pub extern fn jsvm_eval_value(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) ValueResultC;
pub extern fn jsvm_value_result_free_err(r: ValueResultC) void;

pub extern fn jsvm_process_pending_jobs(ctx: ?*Context) void;

pub extern fn jsvm_undefined() Value;
pub extern fn jsvm_null() Value;
pub extern fn jsvm_new_bool(ctx: ?*Context, v: bool) Value;
pub extern fn jsvm_new_int32(ctx: ?*Context, v: i32) Value;
pub extern fn jsvm_new_float64(ctx: ?*Context, v: f64) Value;
pub extern fn jsvm_new_string(ctx: ?*Context, utf8: [*]const u8, len: usize) Value;
pub extern fn jsvm_new_string_utf16(ctx: ?*Context, utf16: [*]const u16, len: usize) Value;
pub extern fn jsvm_new_object(ctx: ?*Context) Value;
pub extern fn jsvm_new_array(ctx: ?*Context, len: u32) Value;
pub extern fn jsvm_dup(ctx: ?*Context, v: Value) Value;
pub extern fn jsvm_free_value(ctx: ?*Context, v: Value) void;

pub extern fn jsvm_is_undefined(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_null(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_bool(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_number(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_string(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_symbol(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_object(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_array(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_function(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_constructor(ctx: ?*Context, v: Value) bool;

pub extern fn jsvm_to_bool(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_to_int32(ctx: ?*Context, v: Value, out: *i32) bool;
pub extern fn jsvm_to_float64(ctx: ?*Context, v: Value, out: *f64) bool;
pub extern fn jsvm_to_float64_or_throw(ctx: ?*Context, v: Value, out: *f64) bool;
pub extern fn jsvm_value_to_utf8_n(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u8;
pub extern fn jsvm_value_to_utf16_n(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u16;
pub extern fn jsvm_json_stringify(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u8;
pub extern fn jsvm_json_parse(ctx: ?*Context, utf8: [*]const u8, len: usize) Value;

pub extern fn jsvm_get_global(ctx: ?*Context) Value;
pub extern fn jsvm_get_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) Value;
pub extern fn jsvm_set_property(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value) bool;
pub extern fn jsvm_has_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) bool;

pub extern fn jsvm_get_index(ctx: ?*Context, obj: Value, index: u32) Value;
pub extern fn jsvm_set_index(ctx: ?*Context, obj: Value, index: u32, val: Value) bool;
pub extern fn jsvm_get_length(ctx: ?*Context, obj: Value, out_len: *u32) bool;
pub extern fn jsvm_set_length(ctx: ?*Context, obj: Value, length: u32) bool;
pub extern fn jsvm_define_data_property(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value, writable: bool) bool;
pub extern fn jsvm_strict_equal(ctx: ?*Context, a: Value, b: Value) bool;
pub extern fn jsvm_same_value(ctx: ?*Context, a: Value, b: Value) bool;
pub extern fn jsvm_new_symbol(ctx: ?*Context, desc: [*]const u8, desc_len: usize) Value;
pub extern fn jsvm_symbol_for(ctx: ?*Context, key: ?[*]const u8, key_len: usize) Value;

pub extern fn jsvm_call(ctx: ?*Context, fn_val: Value, this_val: Value, args: ?[*]const Value, argc: usize, out_err: *?[*:0]u8, out_err_len: *usize) Value;

pub extern fn jsvm_is_date(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_date_to_ms(ctx: ?*Context, v: Value, out: *i64) bool;
pub extern fn jsvm_new_date(ctx: ?*Context, ms: i64) Value;

pub extern fn jsvm_is_bigint(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_new_bigint_i64(ctx: ?*Context, v: i64) Value;
pub extern fn jsvm_new_bigint_u64(ctx: ?*Context, v: u64) Value;
pub extern fn jsvm_bigint_to_i64(ctx: ?*Context, v: Value, out: *i64) bool;
pub extern fn jsvm_bigint_to_u64(ctx: ?*Context, v: Value, out: *u64) bool;

pub extern fn jsvm_is_map(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_set(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_new_map(ctx: ?*Context) Value;
pub extern fn jsvm_new_set(ctx: ?*Context) Value;
pub extern fn jsvm_map_set(ctx: ?*Context, map: Value, key: Value, val: Value) bool;
pub extern fn jsvm_set_add(ctx: ?*Context, set: Value, val: Value) bool;
pub extern fn jsvm_map_size(ctx: ?*Context, map: Value) usize;
pub extern fn jsvm_set_size(ctx: ?*Context, set: Value) usize;
pub extern fn jsvm_map_to_json(ctx: ?*Context, map: Value, out_len: *usize) ?[*]u8;
pub extern fn jsvm_set_to_json(ctx: ?*Context, set: Value, out_len: *usize) ?[*]u8;
pub extern fn jsvm_new_map_from_json(ctx: ?*Context, json: [*]const u8, len: usize) Value;
pub extern fn jsvm_new_set_from_json(ctx: ?*Context, json: [*]const u8, len: usize) Value;
pub extern fn jsvm_map_foreach(ctx: ?*Context, map: Value, cb_ctx: ?*anyopaque, cb: MapForEachFn) bool;
pub extern fn jsvm_set_foreach(ctx: ?*Context, set: Value, cb_ctx: ?*anyopaque, cb: SetForEachFn) bool;

pub extern fn jsvm_is_array_buffer(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_typed_array(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_is_data_view(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_new_array_buffer_copy(ctx: ?*Context, bytes: [*]const u8, len: usize) Value;
pub extern fn jsvm_new_array_buffer_no_copy(ctx: ?*Context, bytes: [*]u8, len: usize, deleter: ?BufferDeleter, user_data: ?*anyopaque) Value;
pub extern fn jsvm_array_buffer_data(ctx: ?*Context, ab: Value, out_len: *usize) ?[*]u8;
pub extern fn jsvm_new_typed_array(ctx: ?*Context, ab: Value, kind: c_int, byte_offset: usize, length: usize) Value;
pub extern fn jsvm_typed_array_data(ctx: ?*Context, ta: Value, byte_offset: *usize, byte_length: *usize, kind: *c_int) ?[*]u8;
pub extern fn jsvm_new_data_view(ctx: ?*Context, ab: Value, byte_offset: usize, byte_length: usize) Value;
pub extern fn jsvm_data_view_data(ctx: ?*Context, dv: Value, byte_offset: *usize, byte_length: *usize, buffer_byte_length: *usize) ?[*]u8;
pub extern fn jsvm_object_identity(ctx: ?*Context, v: Value) u64;

pub extern fn jsvm_make_function_ex(ctx: ?*Context, name: [*:0]const u8, fn_ptr: NativeFn, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn jsvm_make_f64_function_ex(ctx: ?*Context, name: [*:0]const u8, f64_fn: F64HostFn, abort_fn: ?AbortMsgFn, abort_ctx: ?*anyopaque, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn jsvm_make_local_function_ex(ctx: ?*Context, name: [*:0]const u8, local_fn: LocalHostFn, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn jsvm_throw(ctx: ?*Context, message: [*:0]const u8) void;
pub extern fn jsvm_take_throw_value(ctx: ?*Context, exception: Value) bool;
pub extern fn jsvm_throw_static(ctx: ?*Context, message: [*:0]const u8) void;

pub extern fn jsvm_turn_run(ctx: ?*Context, cb: TurnCallbackFn, user_data: ?*anyopaque) c_int;
pub extern fn jsvm_new_ascii_string(ctx: ?*Context, ascii: [*]const u8, len: usize) Value;
pub extern fn jsvm_string_copy_utf8_into(ctx: ?*Context, v: Value, dst: ?[*]u8, capacity: usize, out_len: *usize) c_int;

pub extern fn jsvm_key_create(ctx: ?*Context, utf8: [*]const u8, len: usize) ?*anyopaque;
pub extern fn jsvm_key_free(ctx: ?*Context, key: ?*anyopaque) void;
pub extern fn jsvm_get_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque) OpResultC;
pub extern fn jsvm_set_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque, val: Value) OpResultC;
pub extern fn jsvm_has_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque) BoolOpResultC;
pub extern fn jsvm_delete_key_result(ctx: ?*Context, obj: Value, key: ?*anyopaque) BoolOpResultC;
pub extern fn jsvm_get_index_result(ctx: ?*Context, obj: Value, index: u32) OpResultC;
pub extern fn jsvm_set_index_result(ctx: ?*Context, obj: Value, index: u32, val: Value) OpResultC;
pub extern fn jsvm_get_key_local(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque) LocalValueC;
pub extern fn jsvm_set_key_local(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque, val: LocalValueC) LocalValueC;
pub extern fn jsvm_has_key_local(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque) BoolOpResultC;
pub extern fn jsvm_get_index_local(ctx: ?*Context, obj: LocalValueC, index: u32) LocalValueC;
pub extern fn jsvm_set_index_local(ctx: ?*Context, obj: LocalValueC, index: u32, val: LocalValueC) LocalValueC;
pub extern fn jsvm_call_local(ctx: ?*Context, fn_val: Value, this_val: LocalValueC, args: ?[*]const LocalValueC, argc: usize) LocalValueC;
pub extern fn jsvm_construct_local(ctx: ?*Context, ctor: Value, args: ?[*]const LocalValueC, argc: usize) LocalValueC;
pub extern fn jsvm_call_f64_result(ctx: ?*Context, fn_val: Value, this_val: Value, args_f64: ?[*]const f64, argc: usize, extract_result: bool) F64CallResultC;
pub extern fn jsvm_record_call_f64_result(ctx: ?*Context, fn_val: Value, this_val: Value, keys: ?[*]const ?*anyopaque, values_f64: ?[*]const f64, field_count: usize, abort_fn: ?AbortBoolFn, abort_ctx: ?*anyopaque, extract_result: bool) F64CallResultC;

pub extern fn jsvm_atom_new(ctx: ?*Context, utf8: [*]const u8, len: usize) ?*anyopaque;
pub extern fn jsvm_atom_free(atom: ?*anyopaque) void;
pub extern fn jsvm_atom_to_utf8_n(ctx: ?*Context, atom: ?*anyopaque, out_len: *usize) ?[*]u8;
pub extern fn jsvm_get_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque) Value;
pub extern fn jsvm_set_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque, val: Value) bool;
pub extern fn jsvm_has_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque) bool;

pub extern fn jsvm_call_result(ctx: ?*Context, fn_val: Value, this_val: Value, args: ?[*]const Value, argc: usize) OpResultC;
pub extern fn jsvm_get_property_result(ctx: ?*Context, obj: Value, key: [*:0]const u8) OpResultC;
pub extern fn jsvm_json_parse_result(ctx: ?*Context, utf8: [*]const u8, len: usize) OpResultC;
pub extern fn jsvm_json_stringify_result(ctx: ?*Context, v: Value) OpResultC;
pub extern fn jsvm_value_to_string_result(ctx: ?*Context, v: Value) OpResultC;
pub extern fn jsvm_value_to_utf16_result(ctx: ?*Context, v: Value, out_units: *?[*]u16, out_len: *usize) OpResultC;
pub extern fn jsvm_set_property_result(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value) OpResultC;
pub extern fn jsvm_construct(ctx: ?*Context, ctor: Value, args: ?[*]const Value, argc: usize) OpResultC;
pub extern fn jsvm_has_in(ctx: ?*Context, obj: Value, key: [*:0]const u8) BoolOpResultC;
pub extern fn jsvm_delete_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) BoolOpResultC;
pub extern fn jsvm_own_keys(ctx: ?*Context, obj: Value) OpResultC;
pub extern fn jsvm_instance_of(ctx: ?*Context, value: Value, ctor: Value) BoolOpResultC;

pub extern fn jsvm_new_error(ctx: ?*Context, kind: c_int, msg: [*]const u8, msg_len: usize) Value;
pub extern fn jsvm_is_error(ctx: ?*Context, v: Value) bool;

pub extern fn jsvm_promise_create(ctx: ?*Context, out_promise: *Value, out_resolve: *Value, out_reject: *Value) bool;
pub extern fn jsvm_is_promise(ctx: ?*Context, v: Value) bool;
pub extern fn jsvm_promise_state(ctx: ?*Context, v: Value) c_int;
pub extern fn jsvm_promise_result(ctx: ?*Context, v: Value) Value;
pub extern fn jsvm_promise_note_settled(ctx: ?*Context, promise: Value, state: c_int, result: Value) void;
pub extern fn jsvm_promise_forget(ctx: ?*Context, promise: Value) void;
pub extern fn jsvm_set_rejection_tracker(ctx: ?*Context, instance_id: i32, tracker: ?RejectionTrackerFn, user_data: ?*anyopaque) bool;

pub extern fn jsvm_new_external(ctx: ?*Context, ptr: ?*anyopaque, fin: ?FinalizeFn) Value;
pub extern fn jsvm_get_external(ctx: ?*Context, v: Value) ?*anyopaque;
pub extern fn jsvm_is_external(ctx: ?*Context, v: Value) bool;

pub extern fn jsvm_weak_attach_finalizer(ctx: ?*Context, target: Value, user_data: ?*anyopaque, fin: ?FinalizeFn) bool;
pub extern fn jsvm_new_proxy(ctx: ?*Context, target: Value, handler: Value) Value;
pub extern fn jsvm_weak_ref_create(ctx: ?*Context, target: Value, watcher_data: ?*anyopaque, on_finalize: ?FinalizeFn) ?*anyopaque;
pub extern fn jsvm_weak_ref_get_live(ctx: ?*Context, weak_ref: ?*anyopaque) Value;
pub extern fn jsvm_weak_ref_release(ctx: ?*Context, weak_ref: ?*anyopaque) void;
pub extern fn jsvm_get_pristine_bind(ctx: ?*Context) Value;

pub extern fn jsvm_root_identity_create(ctx: ?*Context, v: Value) ?*RootIdentity;
pub extern fn jsvm_root_protect(ctx: ?*Context, id: ?*RootIdentity) Value;
pub extern fn jsvm_root_identity_free(ctx: ?*Context, id: ?*RootIdentity) void;

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;

fn libcAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() > @alignOf(std.c.max_align_t)) return null;
    const actual_len = @max(len, @alignOf(std.c.max_align_t));
    const ptr = malloc(actual_len) orelse return null;
    return @ptrCast(ptr);
}

fn libcResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    return new_len <= memory.len;
}

fn libcRemap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() > @alignOf(std.c.max_align_t)) return null;
    const actual_len = @max(new_len, @alignOf(std.c.max_align_t));
    const ptr = realloc(memory.ptr, actual_len) orelse return null;
    return @ptrCast(ptr);
}

fn libcFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    free(memory.ptr);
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

pub extern fn jsvm_native_handle_create(ctx: ?*Context, handle_data: ?*anyopaque, call_fn: ?NativeFn, fin: ?FinalizeFn) Value;
pub extern fn jsvm_native_handle_get(ctx: ?*Context, v: Value) ?*anyopaque;
pub extern fn jsvm_native_handle_is(ctx: ?*Context, v: Value) bool;
