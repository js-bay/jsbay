//! Local-scope and turn-scoped C ABI exports (jsbay_scope_*, jsbay_local_*).
const std = @import("std");
const process_allocator = @import("runtime/process_allocator.zig");
const c_api = @import("c_api.zig");
const local_scope = @import("abi/local_scope.zig");
const engine_handle = @import("abi/engine_handle.zig");
const property_keys = c_api.property_keys;
const fused_calls = c_api.fused_calls;
const API_STALE_VALUE = c_api.API_STALE_VALUE;
const beginCleanupApiOpForGeneration = c_api.beginCleanupApiOpForGeneration;
const beginReleaseApiOpForGeneration = c_api.beginReleaseApiOpForGeneration;
const BytesDeallocatorFn = c_api.BytesDeallocatorFn;
const API_INSTANCE_NOT_FOUND = c_api.API_INSTANCE_NOT_FOUND;
const API_OUT_OF_MEMORY = c_api.API_OUT_OF_MEMORY;
const API_UNSUPPORTED = c_api.API_UNSUPPORTED;

const API_OK = c_api.API_OK;
const API_INVALID_ARGUMENT = c_api.API_INVALID_ARGUMENT;
const Utf8 = c_api.Utf8;
const Utf16 = c_api.Utf16;
const Utf16Buffer = c_api.Utf16Buffer;
const EvalOptions = c_api.EvalOptions;
const checkedUtf8 = c_api.checkedUtf8;
const mapScopeError = c_api.mapScopeError;

pub export fn jsbay_scope_escape(scope: u64, value: u64, out_escaped: *u64) c_int {
    local_scope.scopeEscape(scope, value, out_escaped) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_import(scope: u64, value: u64, out_local: *u64) c_int {
    local_scope.localImport(scope, value, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_retain(scope: u64, value: u64, out_value: *u64) c_int {
    local_scope.localRetain(scope, value, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_global(scope: u64, out_global: *u64) c_int {
    local_scope.localGlobal(scope, out_global) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_evaluate(scope: u64, source_arg: Utf8, filename_arg: Utf8, options: ?*const EvalOptions, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const source = checkedUtf8(source_arg) orelse return API_INVALID_ARGUMENT;
    const filename = checkedUtf8(filename_arg) orelse return API_INVALID_ARGUMENT;
    var cache_dir: []const u8 = "";
    var cache_version: []const u8 = "";
    var out_cache_hit: ?*bool = null;
    if (options) |opts| {
        if (opts.struct_size < @sizeOf(EvalOptions)) return API_INVALID_ARGUMENT;
        if (opts.out_cache_hit) |hit| hit.* = false;
        out_cache_hit = opts.out_cache_hit;
        cache_dir = checkedUtf8(opts.cache_dir) orelse return API_INVALID_ARGUMENT;
        cache_version = checkedUtf8(opts.cache_version) orelse return API_INVALID_ARGUMENT;
    }
    local_scope.localEvaluate(scope, source, filename, cache_dir, cache_version, out_cache_hit, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_object(scope: u64, out_object: *u64) c_int {
    local_scope.localNewObject(scope, out_object) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_array(scope: u64, out_array: *u64) c_int {
    local_scope.localNewArray(scope, out_array) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_string(scope: u64, input_arg: Utf8, out_local: *u64) c_int {
    out_local.* = 0;
    const bytes = checkedUtf8(input_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localNewString(scope, bytes, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_string_utf16(scope: u64, input: Utf16, out_local: *u64) c_int {
    local_scope.localNewStringUtf16(scope, input.data, input.len, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_error(scope: u64, message_arg: Utf8, out_local: *u64) c_int {
    out_local.* = 0;
    const msg = checkedUtf8(message_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localNewError(scope, msg, out_local) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_type(scope: u64, value: u64, out_kind: *c_int) c_int {
    local_scope.localType(scope, value, out_kind) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_bool(scope: u64, value: u64, out_value: *bool) c_int {
    local_scope.localToBool(scope, value, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_number(scope: u64, value: u64, out_value: *f64) c_int {
    local_scope.localToNumber(scope, value, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_utf8_into(scope: u64, value: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    local_scope.localToUtf8Into(scope, value, dst, capacity, out_len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_utf16(scope: u64, value: u64, out_text: *Utf16Buffer, out_exception: *u64) c_int {
    local_scope.localToUtf16(process_allocator.allocator, scope, value, &out_text.data, &out_text.len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_key_create(engine_raw: u64, name_arg: Utf8, out_key: *u64) c_int {
    out_key.* = 0;
    const name = checkedUtf8(name_arg) orelse return API_INVALID_ARGUMENT;
    if (!std.unicode.utf8ValidateSlice(name)) return API_INVALID_ARGUMENT;
    const decoded = engine_handle.resolve(engine_raw) orelse return API_INSTANCE_NOT_FOUND;
    const id = decoded.id;
    var op = switch (beginCleanupApiOpForGeneration(id, decoded.generation)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const inst = op.inst orelse return API_INSTANCE_NOT_FOUND;
    _ = property_keys.ensureInitialized(process_allocator.allocator);
    const table = property_keys.ensureTableForInstance(inst) orelse return API_OUT_OF_MEMORY;
    out_key.* = property_keys.createKey(table, op.ctx, name) catch |err| switch (err) {
        error.Unsupported => return API_UNSUPPORTED,
        error.OutOfMemory => return API_OUT_OF_MEMORY,
    };
    return API_OK;
}

pub export fn jsbay_key_release(key: u64) c_int {
    const meta = property_keys.resolveMetadata(key) orelse return API_STALE_VALUE;
    var op = switch (beginReleaseApiOpForGeneration(meta.instance_id, meta.engine_generation)) {
        .status => |status| return status,
        .ok => |ok| ok,
    };
    defer op.deinit();
    const inst = op.inst orelse return API_INSTANCE_NOT_FOUND;
    if (inst.generation != meta.engine_generation) return API_STALE_VALUE;
    const table = property_keys.tableForInst(inst) orelse return API_STALE_VALUE;
    return if (property_keys.releaseInTable(table, op.ctx, key)) API_OK else API_STALE_VALUE;
}

pub export fn jsbay_local_get_key(scope: u64, object: u64, key: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localGetKey(scope, object, key, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_set_key(scope: u64, object: u64, key: u64, value: u64, out_exception: *u64) c_int {
    local_scope.localSetKey(scope, object, key, value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_has_key(scope: u64, object: u64, key: u64, out_has: *bool, out_exception: *u64) c_int {
    local_scope.localHasKey(scope, object, key, out_has, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_delete_key(scope: u64, object: u64, key: u64, out_deleted: *bool, out_exception: *u64) c_int {
    local_scope.localDeleteKey(scope, object, key, out_deleted, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_get(scope: u64, object: u64, key_arg: Utf8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localGet(scope, object, key, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_set(scope: u64, object: u64, key_arg: Utf8, value: u64, out_exception: *u64) c_int {
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localSet(scope, object, key, value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_has(scope: u64, object: u64, key_arg: Utf8, out_has: *bool, out_exception: *u64) c_int {
    out_has.* = false;
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localHas(scope, object, key, out_has, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_delete(scope: u64, object: u64, key_arg: Utf8, out_deleted: *bool, out_exception: *u64) c_int {
    out_deleted.* = false;
    out_exception.* = 0;
    const key = checkedUtf8(key_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localDelete(scope, object, key, out_deleted, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_keys(scope: u64, object: u64, out_array: *u64, out_exception: *u64) c_int {
    local_scope.localKeys(scope, object, out_array, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_instance_of(scope: u64, value: u64, constructor: u64, out_result: *bool, out_exception: *u64) c_int {
    local_scope.localInstanceOf(scope, value, constructor, out_result, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_get_index(scope: u64, object: u64, index: u32, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localGetIndex(scope, object, index, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_set_index(scope: u64, object: u64, index: u32, value: u64, out_exception: *u64) c_int {
    local_scope.localSetIndex(scope, object, index, value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call(scope: u64, function: u64, this_value: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCall(scope, function, this_value, args, argc, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_with_flags(scope: u64, function: u64, this_value: u64, args: ?[*]const u64, argc: usize, call_flags: u32, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallWithBehaviorFlags(scope, function, this_value, args, argc, call_flags, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_0(scope: u64, function: u64, this_value: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(0, scope, function, this_value, .{}, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_1(scope: u64, function: u64, this_value: u64, a0: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(1, scope, function, this_value, .{a0}, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_2(scope: u64, function: u64, this_value: u64, a0: u64, a1: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(2, scope, function, this_value, .{ a0, a1 }, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_3(scope: u64, function: u64, this_value: u64, a0: u64, a1: u64, a2: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(3, scope, function, this_value, .{ a0, a1, a2 }, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_4(scope: u64, function: u64, this_value: u64, a0: u64, a1: u64, a2: u64, a3: u64, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localCallFixed(4, scope, function, this_value, .{ a0, a1, a2, a3 }, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_construct(scope: u64, function: u64, args: ?[*]const u64, argc: usize, out_value: *u64, out_exception: *u64) c_int {
    local_scope.localConstruct(scope, function, args, argc, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_json(scope: u64, input_arg: Utf8, out_value: *u64, out_exception: *u64) c_int {
    out_value.* = 0;
    out_exception.* = 0;
    const input = checkedUtf8(input_arg) orelse return API_INVALID_ARGUMENT;
    local_scope.localNewJson(scope, input, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_to_json_into(scope: u64, value: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    local_scope.localToJsonInto(scope, value, dst, capacity, out_len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_array_buffer(scope: u64, data: ?[*]const u8, len: usize, out_value: *u64) c_int {
    local_scope.localNewArrayBuffer(scope, data, len, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_new_array_buffer_no_copy(
    scope: u64,
    bytes: ?*anyopaque,
    len: usize,
    deallocator: BytesDeallocatorFn,
    user_data: ?*anyopaque,
    out_value: *u64,
) c_int {
    local_scope.localNewArrayBufferNoCopy(scope, bytes, len, deallocator, user_data, out_value) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_copy_buffer_into(scope: u64, value: u64, dst: ?[*]u8, capacity: usize, out_len: *usize, out_exception: *u64) c_int {
    local_scope.localCopyBufferInto(scope, value, dst, capacity, out_len, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_record_call_f64(
    scope: u64,
    function: u64,
    this_value: u64,
    keys: ?[*]const u64,
    values: ?[*]const f64,
    field_count: usize,
    call_flags: u32,
    out_value: *f64,
    out_exception: *u64,
) c_int {
    fused_calls.localRecordCallF64(scope, function, this_value, keys, values, field_count, call_flags, out_value, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_record_call_many_f64(
    scope: u64,
    function: u64,
    this_value: u64,
    keys: ?[*]const u64,
    field_count: usize,
    values: ?[*]const f64,
    run_count: usize,
    f64_stride: usize,
    call_flags: u32,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    fused_calls.localRecordCallManyF64(scope, function, this_value, keys, field_count, values, run_count, f64_stride, call_flags, out_last, out_completed, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_call_many_f64(
    scope: u64,
    function: u64,
    this_value: u64,
    args: ?[*]const f64,
    call_count: usize,
    argc_per_call: usize,
    call_flags: u32,
    out_last: ?*f64,
    out_completed: ?*usize,
    out_exception: *u64,
) c_int {
    fused_calls.localCallManyF64(scope, function, this_value, args, call_count, argc_per_call, call_flags, out_last, out_completed, out_exception) catch |err| return mapScopeError(err);
    return API_OK;
}

pub export fn jsbay_local_with_buffer_bytes(scope: u64, value: u64, callback: local_scope.LocalBufferBorrowFn, user_data: ?*anyopaque, out_exception: *u64) c_int {
    return local_scope.localWithBufferBytes(scope, value, callback, user_data, out_exception) catch |err| return mapScopeError(err);
}
