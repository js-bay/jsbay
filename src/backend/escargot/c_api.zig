//! FFI declarations for the native Escargot C bridge (not JavaScriptCore).
const std = @import("std");

pub const Runtime = opaque {};
pub const Context = opaque {};
pub const Value = ?*anyopaque;

pub const EvalStatus = enum(c_int) {
    success = 0,
    javascript_error = 1,
    out_of_memory = 2,
    native_error = 3,
};

pub const EvalResultC = extern struct {
    status: EvalStatus,
    result: ?[*]u8,
    result_len: usize,
    err: ?[*]u8,
    err_len: usize,
};

pub extern fn escargot_globals_ensure() void;
pub extern fn escargot_thread_enter() void;
pub extern fn escargot_thread_leave() void;
pub extern fn escargot_supports_threading() bool;
pub extern fn escargot_runtime_new() ?*Runtime;
pub extern fn escargot_runtime_free(rt: ?*Runtime) void;
pub extern fn escargot_runtime_gc(rt: ?*Runtime) void;
pub extern fn escargot_runtime_heap_size(rt: ?*Runtime) usize;
pub extern fn escargot_runtime_total_size(rt: ?*Runtime) usize;
pub extern fn escargot_context_new(rt: ?*Runtime) ?*Context;
pub extern fn escargot_context_free(ctx: ?*Context) void;
pub extern fn escargot_context_set_opaque(ctx: ?*Context, opaque_ptr: ?*anyopaque) void;
pub extern fn escargot_context_get_opaque(ctx: ?*Context) ?*anyopaque;
pub const DebugSourceFn = *const fn (ctx: ?*Context, filename: [*:0]const u8, source: [*]const u8, source_len: usize, user: ?*anyopaque) callconv(.c) u64;
pub const DebugBreakLocationsFn = *const fn (ctx: ?*Context, filename: [*:0]const u8, line: c_int, column: c_int, script_tag: u64, complete: c_int, truncated: c_int, user: ?*anyopaque) callconv(.c) void;
pub const DebugLocationFn = *const fn (ctx: ?*Context, filename: [*:0]const u8, line: c_int, column: c_int, depth: c_int, script_tag: u64, user: ?*anyopaque) callconv(.c) void;
pub const DebuggerStatementFn = *const fn (ctx: ?*Context, user: ?*anyopaque) callconv(.c) bool;
pub const DebugFrame = extern struct {
    name: [256]u8,
    filename: [512]u8,
    line: c_int,
    column: c_int,
    script_tag: u64,
};
pub extern fn escargot_debugger_attach(ctx: ?*Context, source_cb: ?DebugSourceFn, break_locations_cb: ?DebugBreakLocationsFn, location_cb: ?DebugLocationFn, debugger_cb: ?DebuggerStatementFn, user: ?*anyopaque) bool;
pub extern fn escargot_debugger_set_execution(ctx: ?*Context, enabled: bool) void;
pub extern fn escargot_debugger_detach(ctx: ?*Context) void;
pub extern fn escargot_debugger_copy_stack(ctx: ?*Context, out: [*]DebugFrame, max: c_int) c_int;
pub extern fn escargot_debugger_depth(ctx: ?*Context) c_int;
pub extern fn escargot_debugger_frame_token(ctx: ?*Context) u64;
pub extern fn escargot_debugger_location_is_repeat(ctx: ?*Context) bool;
pub extern fn escargot_debugger_location_is_breakpoint_target(ctx: ?*Context) bool;
pub extern fn escargot_debugger_scope(ctx: ?*Context, frame: c_int, scope_index: c_int) Value;
pub extern fn escargot_debugger_this(ctx: ?*Context, frame: c_int) Value;
pub extern fn escargot_debugger_eval_frame(ctx: ?*Context, frame: c_int, expr: [*]const u8, expr_len: usize, out_exception: *Value) Value;
pub extern fn escargot_eval(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) EvalResultC;
pub extern fn escargot_eval_discarding_result(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) EvalResultC;
pub extern fn escargot_eval_result_free(r: EvalResultC) void;
pub extern fn escargot_undefined() Value;
pub extern fn escargot_null() Value;
pub extern fn escargot_new_bool(v: bool) Value;
pub extern fn escargot_new_int32(v: i32) Value;
pub extern fn escargot_new_float64(v: f64) Value;
pub extern fn escargot_new_string(ctx: ?*Context, utf8: [*]const u8, len: usize) Value;
pub extern fn escargot_new_string_utf16(ctx: ?*Context, utf16: [*]const u16, len: usize) Value;
pub extern fn escargot_new_object(ctx: ?*Context) Value;
pub extern fn escargot_new_array(ctx: ?*Context, len: u32) Value;
pub extern fn escargot_dup(ctx: ?*Context, v: Value) Value;
pub extern fn escargot_free_value(ctx: ?*Context, v: Value) void;
pub extern fn escargot_is_undefined(v: Value) bool;
pub extern fn escargot_is_null(v: Value) bool;
pub extern fn escargot_is_bool(v: Value) bool;
pub extern fn escargot_is_number(v: Value) bool;
pub extern fn escargot_is_string(v: Value) bool;
pub extern fn escargot_is_symbol(v: Value) bool;
pub extern fn escargot_is_object(v: Value) bool;
pub extern fn escargot_is_array(ctx: ?*Context, v: Value) bool;
pub extern fn escargot_is_function(ctx: ?*Context, v: Value) bool;
pub extern fn escargot_is_constructor(ctx: ?*Context, v: Value) bool;
pub extern fn escargot_to_bool(ctx: ?*Context, v: Value) bool;
pub extern fn escargot_to_int32(ctx: ?*Context, v: Value, out: *i32) bool;
pub extern fn escargot_to_float64(ctx: ?*Context, v: Value, out: *f64) bool;
pub extern fn escargot_value_to_utf8(ctx: ?*Context, v: Value) ?[*:0]u8;
pub extern fn escargot_value_to_utf8_n(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u8;
pub extern fn escargot_value_to_utf16_n(ctx: ?*Context, v: Value, out_len: *usize) ?[*]u16;
pub extern fn escargot_json_stringify(ctx: ?*Context, v: Value) ?[*:0]u8;
pub extern fn escargot_json_parse(ctx: ?*Context, utf8: [*]const u8, len: usize) Value;
pub extern fn escargot_get_global(ctx: ?*Context) Value;
pub extern fn escargot_get_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) Value;
pub extern fn escargot_set_property(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value) bool;
pub extern fn escargot_has_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) bool;
pub extern fn escargot_call(ctx: ?*Context, fn_val: Value, this_val: Value, args: ?[*]const Value, argc: usize, out_err: *?[*:0]u8) Value;
pub extern fn escargot_process_pending_jobs(ctx: ?*Context) void;

pub const RejectionTrackerFn = *const fn (instance_id: i32, handled: bool, reason: [*]const u8, reason_len: usize, userdata: ?*anyopaque) callconv(.c) void;
/// Typed asynchronous-error observer trampoline target. `kind` matches types.ErrorKind. Handles are borrowed Escargot values owned by the bridge for the callback duration.
pub const ErrorObserverBridgeFn = *const fn (instance_id: i32, kind: i32, promise: Value, value: Value, userdata: ?*anyopaque) callconv(.c) void;
pub extern fn escargot_set_error_observer(ctx: ?*Context, instance_id: i32, fn_ptr: ?ErrorObserverBridgeFn, userdata: ?*anyopaque) bool;
pub extern fn escargot_report_async_uncaught(ctx: ?*Context, value: Value) void;

pub extern fn escargot_set_rejection_tracker(ctx: ?*Context, instance_id: i32, fn_ptr: ?RejectionTrackerFn, userdata: ?*anyopaque) void;

pub const ValueResultC = extern struct {
    value: Value,
    err: ?[*:0]u8,
};

pub const NativeFn = *const fn (ctx: ?*Context, this_val: Value, args: ?[*]const Value, argc: usize, user_data: ?*anyopaque) callconv(.c) Value;
pub const MapForEachCFn = *const fn (ctx: ?*Context, cb_ctx: ?*anyopaque, key: Value, val: Value) callconv(.c) bool;
pub const SetForEachCFn = *const fn (ctx: ?*Context, cb_ctx: ?*anyopaque, val: Value) callconv(.c) bool;
pub const BufferDeleter = *const fn (user_data: ?*anyopaque) callconv(.c) void;

pub extern fn escargot_eval_value(ctx: ?*Context, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) ValueResultC;
pub extern fn escargot_value_result_free_err(r: ValueResultC) void;
pub extern fn escargot_get_index(ctx: ?*Context, obj: Value, index: u32) Value;
pub extern fn escargot_set_index(ctx: ?*Context, obj: Value, index: u32, val: Value) bool;
pub extern fn escargot_set_length(ctx: ?*Context, obj: Value, length: u32) bool;
pub extern fn escargot_define_data_property(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value, writable: bool) bool;
pub extern fn escargot_new_symbol(ctx: ?*Context, desc: ?[*]const u8, desc_len: usize) Value;
pub extern fn escargot_symbol_for(ctx: ?*Context, key: ?[*]const u8, key_len: usize) Value;
pub extern fn escargot_strict_equal(ctx: ?*Context, a: Value, b: Value) bool;

pub extern fn escargot_get_length(ctx: ?*Context, obj: Value) u32;
pub extern fn escargot_is_date(ctx: ?*Context, v: Value) bool;
pub extern fn escargot_date_to_ms(ctx: ?*Context, v: Value, out: *i64) bool;
pub extern fn escargot_new_date(ctx: ?*Context, ms: i64) Value;
pub extern fn escargot_is_bigint(v: Value) bool;
pub extern fn escargot_new_bigint_i64(v: i64) Value;
pub extern fn escargot_new_bigint_u64(v: u64) Value;
pub extern fn escargot_bigint_to_i64(v: Value, out: *i64) bool;
pub extern fn escargot_bigint_to_u64(v: Value, out: *u64) bool;
pub extern fn escargot_is_map(v: Value) bool;
pub extern fn escargot_is_set(v: Value) bool;
pub extern fn escargot_new_map(ctx: ?*Context) Value;
pub extern fn escargot_new_set(ctx: ?*Context) Value;
pub extern fn escargot_map_set(ctx: ?*Context, map: Value, key: Value, val: Value) bool;
pub extern fn escargot_set_add(ctx: ?*Context, set: Value, val: Value) bool;
pub extern fn escargot_map_size(ctx: ?*Context, map: Value) usize;
pub extern fn escargot_set_size(ctx: ?*Context, set: Value) usize;
pub extern fn escargot_map_to_json(ctx: ?*Context, map: Value) ?[*:0]u8;
pub extern fn escargot_set_to_json(ctx: ?*Context, set: Value) ?[*:0]u8;
pub extern fn escargot_new_map_from_json(ctx: ?*Context, json: [*]const u8, len: usize) Value;
pub extern fn escargot_new_set_from_json(ctx: ?*Context, json: [*]const u8, len: usize) Value;
pub extern fn escargot_map_foreach(ctx: ?*Context, map: Value, cb_ctx: ?*anyopaque, cb: MapForEachCFn) bool;
pub extern fn escargot_set_foreach(ctx: ?*Context, set: Value, cb_ctx: ?*anyopaque, cb: SetForEachCFn) bool;
pub extern fn escargot_is_array_buffer(v: Value) bool;
pub extern fn escargot_is_typed_array(v: Value) bool;
pub extern fn escargot_is_data_view(v: Value) bool;
pub extern fn escargot_new_array_buffer_copy(ctx: ?*Context, bytes: [*]const u8, len: usize) Value;
pub extern fn escargot_new_array_buffer_no_copy(ctx: ?*Context, bytes: [*]u8, len: usize, deleter: ?BufferDeleter, user_data: ?*anyopaque) Value;
pub extern fn escargot_array_buffer_data(ctx: ?*Context, ab: Value, out_len: *usize) ?[*]u8;
pub extern fn escargot_new_typed_array(ctx: ?*Context, ab: Value, kind: c_int, byte_offset: usize, length: usize) Value;
pub extern fn escargot_typed_array_data(ctx: ?*Context, ta: Value, byte_offset: *usize, byte_length: *usize, kind: *c_int) ?[*]u8;
pub extern fn escargot_new_data_view(ctx: ?*Context, ab: Value, byte_offset: usize, byte_length: usize) Value;
pub extern fn escargot_data_view_data(ctx: ?*Context, dv: Value, byte_offset: *usize, byte_length: *usize, buffer_byte_length: *usize) ?[*]u8;
pub const NativeDataFree = *const fn (ctx: ?*Context, user_data: ?*anyopaque) callconv(.c) void;
pub extern fn escargot_make_function(ctx: ?*Context, name: [*:0]const u8, fn_ptr: NativeFn, user_data: ?*anyopaque) Value;
pub extern fn escargot_make_function_ex(ctx: ?*Context, name: [*:0]const u8, fn_ptr: NativeFn, user_data: ?*anyopaque, free_ud: ?NativeDataFree) Value;
pub extern fn escargot_throw(ctx: ?*Context, message: [*:0]const u8) void;
pub extern fn escargot_atom_new(ctx: ?*Context, utf8: [*]const u8, len: usize) ?*anyopaque;
pub extern fn escargot_atom_free(atom: ?*anyopaque) void;
pub extern fn escargot_atom_to_utf8(ctx: ?*Context, atom: ?*anyopaque) ?[*:0]u8;
pub extern fn escargot_atom_to_utf8_n(ctx: ?*Context, atom: ?*anyopaque, out_len: *usize) ?[*]u8;
pub extern fn escargot_get_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque) Value;
pub extern fn escargot_set_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque, val: Value) bool;
pub extern fn escargot_has_property_atom(ctx: ?*Context, obj: Value, atom: ?*anyopaque) bool;
pub extern fn escargot_is_error(v: Value) bool;
pub extern fn escargot_new_error(ctx: ?*Context, kind: c_int, message: [*]const u8, message_len: usize) Value;

pub const OpResult = extern struct {
    value: Value,
    exception: Value,
};
pub const BoolOpResult = extern struct {
    value: bool,
    exception: Value,
};

pub const ExternalFinalizer = *const fn (?*anyopaque) callconv(.c) void;
pub const WeakFinalizer = *const fn (?*anyopaque) callconv(.c) void;

pub extern fn escargot_call_result(ctx: ?*Context, fn_val: Value, this_val: Value, args: ?[*]const Value, argc: usize) OpResult;
pub extern fn escargot_throw_value(ctx: ?*Context, exception: Value) void;
pub extern fn escargot_get_property_result(ctx: ?*Context, obj: Value, key: [*:0]const u8) OpResult;
pub extern fn escargot_json_parse_result(ctx: ?*Context, utf8: [*]const u8, len: usize) OpResult;
pub extern fn escargot_json_stringify_result(ctx: ?*Context, v: Value) OpResult;
pub extern fn escargot_value_to_string_result(ctx: ?*Context, v: Value) OpResult;
pub extern fn escargot_set_property_result(ctx: ?*Context, obj: Value, key: [*:0]const u8, val: Value) OpResult;
pub extern fn escargot_get_property_n_result(ctx: ?*Context, obj: Value, key: ?[*]const u8, len: usize) OpResult;
pub extern fn escargot_set_property_n_result(ctx: ?*Context, obj: Value, key: ?[*]const u8, len: usize, val: Value) OpResult;
pub extern fn escargot_has_n_result(ctx: ?*Context, obj: Value, key: ?[*]const u8, len: usize) BoolOpResult;
pub extern fn escargot_delete_property_n_result(ctx: ?*Context, obj: Value, key: ?[*]const u8, len: usize) BoolOpResult;
pub extern fn escargot_get_index_result(ctx: ?*Context, obj: Value, index: u32) OpResult;
pub extern fn escargot_set_index_result(ctx: ?*Context, obj: Value, index: u32, val: Value) OpResult;
pub extern fn escargot_construct(ctx: ?*Context, ctor: Value, args: ?[*]const Value, argc: usize) OpResult;
pub extern fn escargot_has_in(ctx: ?*Context, obj: Value, key: [*:0]const u8) BoolOpResult;
pub extern fn escargot_delete_property(ctx: ?*Context, obj: Value, key: [*:0]const u8) BoolOpResult;
pub extern fn escargot_own_keys(ctx: ?*Context, obj: Value) OpResult;
pub extern fn escargot_instance_of(ctx: ?*Context, value: Value, ctor: Value) BoolOpResult;

pub extern fn escargot_promise_create(ctx: ?*Context, out_promise: *Value, out_resolve: *Value, out_reject: *Value) bool;
pub extern fn escargot_is_promise(ctx: ?*Context, v: Value) bool;
pub extern fn escargot_promise_state(ctx: ?*Context, v: Value) c_int;
pub extern fn escargot_promise_result(ctx: ?*Context, v: Value) Value;

pub extern fn escargot_new_external(ctx: ?*Context, ptr: ?*anyopaque, fin: ?ExternalFinalizer) Value;
pub extern fn escargot_get_external(ctx: ?*Context, v: Value) ?*anyopaque;
pub extern fn escargot_is_external(ctx: ?*Context, v: Value) bool;

pub const NhFinalize = *const fn (?*anyopaque) callconv(.c) void;
pub extern fn escargot_native_handle_create(ctx: ?*Context, handle_data: ?*anyopaque, call_fn: ?NativeFn, finalize: ?NhFinalize) Value;
pub extern fn escargot_native_handle_get(ctx: ?*Context, v: Value) ?*anyopaque;
pub extern fn escargot_native_handle_is(ctx: ?*Context, v: Value) bool;

pub extern fn escargot_weak_attach_finalizer(ctx: ?*Context, target: Value, user_data: ?*anyopaque, cb: WeakFinalizer) bool;

pub fn cStringToOwned(ptr: ?[*:0]u8) ?[]u8 {
    const p = ptr orelse return null;
    const slice = std.mem.span(p);
    const out = std.heap.c_allocator.dupe(u8, slice) catch {
        std.heap.c_allocator.free(slice);
        // pointer from malloc in bridge — free via c free
        _ = std.c.free(p);
        return null;
    };
    _ = std.c.free(p);
    return out;
}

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

pub extern fn escargot_host_object_create(
    ctx: ?*Context,
    instance_id: i32,
    user_data: ?*anyopaque,
    get_fn: ?HostGetFn,
    set_fn: ?HostSetFn,
    names_fn: ?HostNamesFn,
    finalize_fn: ?HostFinalizeFn,
) Value;
