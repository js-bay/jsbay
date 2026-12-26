//! Tests for C API resource limits, admission classes, no-copy ArrayBuffers, GC posting, and nanbox values.
const std = @import("std");
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const api_value = @import("../abi/api_value.zig");
const value_mod = @import("../value/root.zig");
const helpers = @import("test_helpers.zig");

const API_OK: c_int = 0;
const API_EXCEPTION: c_int = 1;
const API_INVALID_ARGUMENT: c_int = 2;
const API_WRONG_THREAD: c_int = 3;
const API_INSTANCE_NOT_FOUND: c_int = 4;
const API_STALE_VALUE: c_int = 5;
const API_OUT_OF_MEMORY: c_int = 6;
const API_UNSUPPORTED: c_int = 7;
const API_LOOP_FAILED: c_int = 8;

test "c_api: create_with_limits rejects excess timers and reports usage" {
    var limits = c_api.ResourceLimitsC{
        .struct_size = @sizeOf(c_api.ResourceLimitsC),
        .max_timers = 1,
        .max_tsfn_handles = 256,
        .max_pending_calls = 4096,
        .max_pending_bytes = 8 * 1024 * 1024,
        .max_pending_tasks = 4096,
    };
    var opts = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC), .limits = &limits };
    const id = try helpers.createHandleWithOptions(&opts);
    defer _ = c_api.jsbay_engine_destroy(id);

    try helpers.evalOk(helpers.internalId(id), "setTimeout(()=>{},2147483647)");
    try helpers.evalErr(helpers.internalId(id), "setTimeout(()=>{},2147483647)");

    var usage = c_api.ResourceUsageC{ .struct_size = @sizeOf(c_api.ResourceUsageC), .timers = 0, .tsfn_handles = 0, .pending_calls = 0, .native_tasks = 0, .script_tasks = 0, .pending_bytes = 0, .max_timers = 0, .max_tsfn_handles = 0, .max_pending_calls = 0, .max_pending_bytes = 0, .max_pending_tasks = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(id, &usage));
    try std.testing.expectEqual(@as(usize, 1), usage.timers);
    try std.testing.expectEqual(@as(usize, 1), usage.max_timers);

    var global = c_api.ResourceGlobalUsageC{ .struct_size = @sizeOf(c_api.ResourceGlobalUsageC), .timers = 0, .tsfn_handles = 0, .pending_calls = 0, .native_tasks = 0, .script_tasks = 0, .pending_bytes = 0, .max_timers = 0, .max_tsfn_handles = 0, .max_pending_calls = 0, .max_native_tasks = 0, .max_script_tasks = 0, .max_pending_bytes = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_resource_global_usage(&global));
    try std.testing.expect(global.timers >= 1);
    try std.testing.expectEqual(@as(usize, 65536), global.max_timers);
}

test "c_api: independent instance budgets coexist under the process cap" {
    var limits_a = c_api.ResourceLimitsC{
        .struct_size = @sizeOf(c_api.ResourceLimitsC),
        .max_timers = 1,
        .max_tsfn_handles = 256,
        .max_pending_calls = 4096,
        .max_pending_bytes = 8 * 1024 * 1024,
        .max_pending_tasks = 4096,
    };
    var limits_b = limits_a;
    limits_b.max_timers = 2;
    var opts_a = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC), .limits = &limits_a };
    const a = try helpers.createHandleWithOptions(&opts_a);
    defer _ = c_api.jsbay_engine_destroy(a);
    var opts_b = c_api.EngineOptionsC{ .struct_size = @sizeOf(c_api.EngineOptionsC), .limits = &limits_b };
    const b = try helpers.createHandleWithOptions(&opts_b);
    defer _ = c_api.jsbay_engine_destroy(b);

    try helpers.evalOk(helpers.internalId(a), "setTimeout(()=>{},2147483647)");
    try helpers.evalErr(helpers.internalId(a), "setTimeout(()=>{},2147483647)");
    try helpers.evalOk(helpers.internalId(b), "setTimeout(()=>{},2147483647)");
    try helpers.evalOk(helpers.internalId(b), "setTimeout(()=>{},2147483647)");
    try helpers.evalErr(helpers.internalId(b), "setTimeout(()=>{},2147483647)");

    var usage_a = c_api.ResourceUsageC{ .struct_size = @sizeOf(c_api.ResourceUsageC), .timers = 0, .tsfn_handles = 0, .pending_calls = 0, .native_tasks = 0, .script_tasks = 0, .pending_bytes = 0, .max_timers = 0, .max_tsfn_handles = 0, .max_pending_calls = 0, .max_pending_bytes = 0, .max_pending_tasks = 0 };
    var usage_b = usage_a;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(a, &usage_a));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(b, &usage_b));
    try std.testing.expectEqual(@as(usize, 1), usage_a.timers);
    try std.testing.expectEqual(@as(usize, 2), usage_b.timers);

    limits_b.max_timers = 1;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_resource_limits(b, &limits_b));
    try helpers.evalErr(helpers.internalId(b), "setTimeout(()=>{},2147483647)");
}

test "c_api: admission class defaults to FOREGROUND and mid-flight set keeps usage" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var cls: c_api.AdmissionClassC = .background;
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_admission_class(id, &cls));
    try std.testing.expectEqual(c_api.AdmissionClassC.foreground, cls);

    try helpers.evalOk(helpers.internalId(id), "setTimeout(()=>{},2147483647)");
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_set_admission_class(id, @backingInt(c_api.AdmissionClassC.background)));
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_admission_class(id, &cls));
    try std.testing.expectEqual(c_api.AdmissionClassC.background, cls);

    var usage = c_api.ResourceUsageC{ .struct_size = @sizeOf(c_api.ResourceUsageC), .timers = 0, .tsfn_handles = 0, .pending_calls = 0, .native_tasks = 0, .script_tasks = 0, .pending_bytes = 0, .max_timers = 0, .max_tsfn_handles = 0, .max_pending_calls = 0, .max_pending_bytes = 0, .max_pending_tasks = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_get_resource_usage(id, &usage));
    try std.testing.expectEqual(@as(usize, 1), usage.timers);

    try std.testing.expect(c_api.jsbay_engine_set_admission_class(id, 99) != 0);
    try std.testing.expect(c_api.jsbay_engine_get_admission_class(id, null) != 0);
    try std.testing.expect(c_api.jsbay_engine_set_admission_class(0xdead_beef, 0) != 0);

    var global = std.mem.zeroes(c_api.ResourceGlobalUsageC);
    global.struct_size = @sizeOf(c_api.ResourceGlobalUsageC);
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_resource_global_usage(&global));
    try std.testing.expectEqual(@as(usize, 16384), global.fg_headroom_timers);
    try std.testing.expectEqual(@as(usize, 49152), global.bg_effective_max_timers);
    try std.testing.expectEqual(@as(usize, 1024), global.fg_headroom_tsfn_handles);

    var legacy = std.mem.zeroes(c_api.ResourceGlobalUsageC);
    legacy.struct_size = @intCast(c_api.resource_global_usage_legacy_size);
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_resource_global_usage(&legacy));
    try std.testing.expectEqual(@as(u32, @intCast(c_api.resource_global_usage_legacy_size)), legacy.struct_size);
}

const NoCopyTestState = struct {
    dealloc_calls: usize = 0,
    last_user_data: ?*anyopaque = null,
    last_bytes: ?*anyopaque = null,
    last_len: usize = 0,

    fn dealloc(ud: ?*anyopaque, b: ?*anyopaque, l: usize) callconv(.c) void {
        const state: *NoCopyTestState = @ptrCast(@alignCast(ud orelse return));
        state.dealloc_calls += 1;
        state.last_user_data = ud;
        state.last_bytes = b;
        state.last_len = l;
    }
};

test "c_api: jsbay_local_new_array_buffer_no_copy lifecycle and failure guarantees" {
    const id = try helpers.createHandle();

    // 1. Normal buffer (JSVM requires 8-byte aligned external backing pointers)
    var state = NoCopyTestState{};
    var payload: [4]u8 align(8) = .{ 11, 22, 33, 44 };
    const CreateCtx = struct {
        payload: []u8,
        state: *NoCopyTestState,
        out_val: u64 = 0,
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            const st = c_api.jsbay_local_new_array_buffer_no_copy(scope, self.payload.ptr, self.payload.len, NoCopyTestState.dealloc, self.state, &lv);
            if (st != API_OK or lv == 0) {
                self.err = error.TestUnexpectedResult;
                return 0;
            }
            var buf: [16]u8 = undefined;
            var out_len: usize = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_copy_buffer_into(scope, lv, &buf, buf.len, &out_len, &exc) != API_OK) {
                self.err = error.TestUnexpectedResult;
                return 0;
            }
            std.testing.expectEqualSlices(u8, self.payload, buf[0..out_len]) catch |e| {
                self.err = e;
                return 0;
            };
            if (c_api.jsbay_local_retain(scope, lv, &self.out_val) != API_OK) {
                self.err = error.TestUnexpectedResult;
            }
            return 0;
        }
    };
    var create_ctx = CreateCtx{ .payload = &payload, .state = &state };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, CreateCtx.run, &create_ctx));
    if (create_ctx.err) |e| return e;

    // Release retained value and destroy engine to ensure collection across all backends
    try std.testing.expectEqual(API_OK, c_api.jsbay_value_release(create_ctx.out_val));
    _ = c_api.jsbay_engine_run_gc(id);
    _ = c_api.jsbay_engine_destroy(id);
    try std.testing.expectEqual(@as(usize, 1), state.dealloc_calls);
    try std.testing.expectEqual(payload.len, state.last_len);

    const id2 = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id2);

    var state_zero = NoCopyTestState{};
    var state_bad = NoCopyTestState{};
    var state_missing = NoCopyTestState{};
    const EdgeCtx = struct {
        zero: *NoCopyTestState,
        bad: *NoCopyTestState,
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var out_zero: u64 = 0;
            if (c_api.jsbay_local_new_array_buffer_no_copy(scope, null, 0, NoCopyTestState.dealloc, self.zero, &out_zero) != API_OK or
                out_zero == 0 or self.zero.dealloc_calls != 1)
            {
                self.err = error.TestUnexpectedResult;
                return 0;
            }
            var out_bad: u64 = 99;
            if (c_api.jsbay_local_new_array_buffer_no_copy(scope, null, 10, NoCopyTestState.dealloc, self.bad, &out_bad) != API_INVALID_ARGUMENT or
                out_bad != 0 or self.bad.dealloc_calls != 1)
            {
                self.err = error.TestUnexpectedResult;
            }
            return 0;
        }
    };
    var edge_ctx = EdgeCtx{ .zero = &state_zero, .bad = &state_bad };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id2, EdgeCtx.run, &edge_ctx));
    if (edge_ctx.err) |e| return e;

    var out_missing: u64 = 99;
    const status_missing = c_api.jsbay_local_new_array_buffer_no_copy(0, &payload, payload.len, NoCopyTestState.dealloc, &state_missing, &out_missing);
    try std.testing.expectEqual(API_STALE_VALUE, status_missing);
    try std.testing.expectEqual(@as(u64, 0), out_missing);
    try std.testing.expectEqual(@as(usize, 1), state_missing.dealloc_calls);

    if (comptime backend.isJsvmBackend(backend.active_backend)) {
        var unaligned_storage: [8]u8 align(8) = @splat(0x5A);
        var state_unaligned = NoCopyTestState{};
        const UnalignedCtx = struct {
            bytes: []u8,
            state: *NoCopyTestState,
            err: ?anyerror = null,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                var lv: u64 = 99;
                if (c_api.jsbay_local_new_array_buffer_no_copy(scope, self.bytes.ptr, self.bytes.len, NoCopyTestState.dealloc, self.state, &lv) == API_OK or lv != 0 or self.state.dealloc_calls != 1) {
                    self.err = error.TestUnexpectedResult;
                }
                return 0;
            }
        };
        var uctx = UnalignedCtx{ .bytes = unaligned_storage[1..5], .state = &state_unaligned };
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id2, UnalignedCtx.run, &uctx));
        if (uctx.err) |e| return e;
        try std.testing.expectEqual(@as(usize, 1), state_unaligned.dealloc_calls);
    }
}

test "c_api: jsbay_engine_post_gc accepts and coalesces" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_post_gc(id));
    // Concurrent/repeated calls coalesce and return true
    try std.testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_post_gc(id));

    // Stale generation or missing instance rejects
    try std.testing.expect(c_api.jsbay_engine_post_gc(id ^ (@as(u64, 1) << 32)) != 0);
    try std.testing.expect(c_api.jsbay_engine_post_gc(0xdead_beef) != 0);
}

test "c_api: nanbox hyper_value local primitive fast paths bypass heap handles" {
    const HV = value_mod.HyperValue;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const FastCtx = struct {
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const float_val = HV.fromFloat(123.456).raw;
            var out_num: f64 = 0;
            testing.expectEqual(API_OK, c_api.jsbay_local_to_number(scope, float_val, &out_num)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(f64, 123.456), out_num) catch |e| {
                self.err = e;
                return 0;
            };

            var kind: c_int = -1;
            testing.expectEqual(API_OK, c_api.jsbay_local_type(scope, float_val, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(c_int, 3), kind) catch |e| {
                self.err = e;
                return 0;
            };

            var out_bool: bool = true;
            testing.expectEqual(API_INVALID_ARGUMENT, c_api.jsbay_local_to_bool(scope, float_val, &out_bool)) catch |e| {
                self.err = e;
                return 0;
            };

            const bool_val = HV.fromBool(true).raw;
            testing.expectEqual(API_OK, c_api.jsbay_local_to_bool(scope, bool_val, &out_bool)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expect(out_bool) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_OK, c_api.jsbay_local_type(scope, bool_val, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(c_int, 2), kind) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_INVALID_ARGUMENT, c_api.jsbay_local_to_number(scope, bool_val, &out_num)) catch |e| {
                self.err = e;
                return 0;
            };

            testing.expectEqual(API_OK, c_api.jsbay_local_type(scope, HV.undefinedValue().raw, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(c_int, 0), kind) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_OK, c_api.jsbay_local_type(scope, HV.nullValue().raw, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(c_int, 1), kind) catch |e| {
                self.err = e;
                return 0;
            };

            var sso_val: u64 = 0;
            testing.expectEqual(API_OK, c_api.jsbay_local_new_string(scope, .{ .data = "hello", .len = 5 }, &sso_val)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_OK, c_api.jsbay_local_type(scope, sso_val, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(@as(c_int, 4), kind) catch |e| {
                self.err = e;
                return 0;
            };

            var utf8_buf: [16]u8 = undefined;
            var out_len: usize = 0;
            var out_exc: u64 = 0;
            testing.expectEqual(API_OK, c_api.jsbay_local_to_utf8_into(scope, sso_val, &utf8_buf, utf8_buf.len, &out_len, &out_exc)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualStrings("hello", utf8_buf[0..out_len]) catch |e| {
                self.err = e;
                return 0;
            };

            testing.expectEqual(API_OK, c_api.jsbay_local_to_utf8_into(scope, float_val, &utf8_buf, utf8_buf.len, &out_len, &out_exc)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualStrings("123.456", utf8_buf[0..out_len]) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_OK, c_api.jsbay_local_to_utf8_into(scope, bool_val, &utf8_buf, utf8_buf.len, &out_len, &out_exc)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqualStrings("true", utf8_buf[0..out_len]) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_STALE_VALUE, c_api.jsbay_local_type(scope, HV.empty().raw, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            const corrupt_sso: u64 = 0xFFFE_0700_0000_0000;
            testing.expectEqual(API_STALE_VALUE, c_api.jsbay_local_to_utf8_into(scope, corrupt_sso, &utf8_buf, utf8_buf.len, &out_len, &out_exc)) catch |e| {
                self.err = e;
                return 0;
            };
            testing.expectEqual(API_STALE_VALUE, c_api.jsbay_local_type(scope, corrupt_sso, &kind)) catch |e| {
                self.err = e;
                return 0;
            };
            return 0;
        }
        const testing = std.testing;
    };
    var fast_ctx = FastCtx{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, FastCtx.run, &fast_ctx));
    if (fast_ctx.err) |e| return e;

    const float_val = HV.fromFloat(123.456).raw;
    var retained_float: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_value_retain(float_val, &retained_float));
    try std.testing.expectEqual(float_val, retained_float);
    try std.testing.expectEqual(API_OK, c_api.jsbay_value_release(float_val));

    const corrupt_sso: u64 = 0xFFFE_0700_0000_0000;
    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_retain(HV.empty().raw, &retained_float));
    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(HV.empty().raw));
    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_retain(corrupt_sso, &retained_float));
    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(corrupt_sso));
}

test "api_value: native callback returning unboxed double synthesizes float without error" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    // IEEE-754 double
    const dbl_val = value_mod.HyperValue.fromFloat(3.1415926535);
    const dbl_entry = api_value.takeOwnedOrSynthesize(helpers.internalId(id), dbl_val.raw);
    try std.testing.expect(dbl_entry != null);
    try std.testing.expectEqual(helpers.internalId(id), dbl_entry.?.instance_id);
    api_value.freeTaken(dbl_entry.?);

    // Negative zero double
    const neg_zero = value_mod.HyperValue.fromFloat(-0.0);
    const neg_entry = api_value.takeOwnedOrSynthesize(helpers.internalId(id), neg_zero.raw);
    try std.testing.expect(neg_entry != null);
    api_value.freeTaken(neg_entry.?);

    // Int32
    const int_val = value_mod.HyperValue.fromInt32(42);
    const int_entry = api_value.takeOwnedOrSynthesize(helpers.internalId(id), int_val.raw);
    try std.testing.expect(int_entry != null);
    api_value.freeTaken(int_entry.?);

    // Boolean
    const bool_val = value_mod.HyperValue.fromBool(true);
    const bool_entry = api_value.takeOwnedOrSynthesize(helpers.internalId(id), bool_val.raw);
    try std.testing.expect(bool_entry != null);
    api_value.freeTaken(bool_entry.?);

    // Empty value returns null
    try std.testing.expect(api_value.takeOwnedOrSynthesize(helpers.internalId(id), 0) == null);
}
