//! Tests for engine_create_ex, bind_local_f64, local_record_call_f64, local_record_call_many_f64, and local_call_many_f64.

const std = @import("std");
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const local_scope = @import("../abi/local_scope.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const helpers = @import("test_helpers.zig");

const API_OK: c_int = 0;
const API_EXCEPTION: c_int = 1;
const API_INVALID_ARGUMENT: c_int = 2;
const API_STALE_VALUE: c_int = 5;

fn textArg(s: []const u8) c_api.Utf8 {
    return .{ .data = s.ptr, .len = s.len };
}

test "c_api: engine_create_ex returns generation and rejects invalid flags" {
    const id = helpers.nextInstanceId();
    var res = c_api.EngineCreateResultC{ .struct_size = @sizeOf(c_api.EngineCreateResultC), .flags = 0, .generation = 0 };
    try std.testing.expectEqual(API_INVALID_ARGUMENT, c_api.jsbay_engine_create_ex(id, null, null, 1 << 4, &res));

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_create_ex(id, null, null, 1, &res));
    defer c_api.jsbay_engine_destroy_generation(id, res.generation);
    try std.testing.expect(res.generation != 0);
    try std.testing.expectEqual(@as(u32, 1), res.flags);

    var snap = c_api.InstanceSnapshotC{
        .struct_size = @sizeOf(c_api.InstanceSnapshotC),
        .instance_id = 0,
        .generation = 0,
        .owner_thread_id = 0,
        .loop_mode = 0,
        .flags = 0,
        .admission_class = .foreground,
        .timers_reserved = 0,
        .timers_registered = 0,
        .script_tasks_queued = 0,
        .native_tasks_queued = 0,
        .pending_bytes = 0,
        .max_timers = 0,
        .max_pending_tasks = 0,
        .max_pending_bytes = 0,
    };
    try std.testing.expect(c_api.jsbay_engine_snapshot(id, &snap));
    try std.testing.expectEqual(res.generation, snap.generation);
}

test "c_api: bind_local_f64 executes numeric callbacks without local frame boxing" {
    const id = helpers.nextInstanceId();
    var res = c_api.EngineCreateResultC{ .struct_size = @sizeOf(c_api.EngineCreateResultC), .flags = 0, .generation = 0 };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_create_ex(id, null, null, 1, &res));
    defer c_api.jsbay_engine_destroy(id);

    const State = struct {
        bias: f64 = 10.5,
        finalized: bool = false,
        fn call(raw_ud: ?*anyopaque, argc: usize, args: ?[*]const f64, out_val: *f64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw_ud orelse return API_INVALID_ARGUMENT));
            if (argc == 0) {
                out_val.* = self.bias;
                return API_OK;
            }
            if (argc == 3 and args != null) {
                if (args.?[2] < 0) return API_INVALID_ARGUMENT;
                out_val.* = self.bias + args.?[0] + args.?[1] * args.?[2];
                return API_OK;
            }
            return API_INVALID_ARGUMENT;
        }
        fn finalize(raw_ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ud orelse return));
            self.finalized = true;
        }
    };
    var st = State{};
    var fn_val: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local_f64(id, textArg("calcFast"), State.call, &st, State.finalize, &fn_val, &exc));
    defer _ = c_api.jsbay_value_release(fn_val);

    const Runner = struct {
        ok: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var out: u64 = 0;
            var lex: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("calcFast() + calcFast(2, 3, 4)"), textArg("f64.js"), null, &out, &lex) != API_OK) return API_INVALID_ARGUMENT;
            var num: f64 = 0;
            if (c_api.jsbay_local_to_number(scope, out, &num) != API_OK or num != 35.0) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("calcFast(1, 2, -1)"), textArg("err.js"), null, &out, &lex) != API_EXCEPTION) return API_INVALID_ARGUMENT;
            self.ok = true;
            return API_OK;
        }
    };
    var runner = Runner{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Runner.run, &runner));
    try std.testing.expect(runner.ok);
}

test "c_api: local_record_call_f64, local_record_call_many_f64, and call_many_f64 support columnar batches, stride, and errors" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var kx: u64 = 0;
    var ky: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &kx));
    defer _ = c_api.jsbay_key_release(kx);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("y"), &ky));
    defer _ = c_api.jsbay_key_release(ky);

    const Runner = struct {
        id: i32,
        kx: u64,
        ky: u64,
        ok: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var rec_fn: u64 = 0;
            var rec_accum_fn: u64 = 0;
            var rect_fn: u64 = 0;
            var zero_field_fn: u64 = 0;
            var scale_fn: u64 = 0;
            var lex: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("var __sum=0; (function(o){ 'use strict'; return this === undefined ? o.x * 2 + o.y : -1; })"), textArg("r.js"), null, &rec_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("var __rsum=0; (function(o){ if (o.x === 999) throw new Error('rec-boom'); __rsum += o.x * 2 + o.y; return __rsum; })"), textArg("rm.js"), null, &rec_accum_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(a,b,c,d){ __sum += a+b+c+d; if (a === 999) throw new Error('boom'); return __sum; })"), textArg("m.js"), null, &rect_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(o){ return Object.keys(o).length + 7; })"), textArg("zf.js"), null, &zero_field_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(o){ return Number(this) * 10 + o.x; })"), textArg("sc.js"), null, &scale_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;

            const keys = [_]u64{ self.kx, self.ky };
            const vals = [_]f64{ 10.5, 4.0 };
            var out_rec: f64 = 0;
            if (c_api.jsbay_local_record_call_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, &vals, 2, 0, &out_rec, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (out_rec != 25.0) return API_INVALID_ARGUMENT;

            // Strict undefined vs explicit receiver vs SLOPPY_THIS on record_call_many_f64.
            var last_v: f64 = 0;
            var done: usize = 0;
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 2, &vals, 1, 2, 0, &last_v, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (last_v != 25.0 or done != 1) return API_INVALID_ARGUMENT;

            if (c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 2, &vals, 1, 2, local_scope.CALL_FLAG_SLOPPY_THIS, &last_v, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                if (last_v != -1.0) return API_INVALID_ARGUMENT;
            } else {
                if (last_v != 25.0) return API_INVALID_ARGUMENT;
            }

            // Strided multi-row record batch (f64_stride=3 > field_count=2) and accumulation across rows.
            const strided_rows = [_]f64{
                1, 2, 99,
                3, 4, 99,
                5, 6, 99,
            };
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_accum_fn, 0xFFFA_0000_0000_0000, &keys, 2, &strided_rows, 3, 3, local_scope.CALL_FLAG_SLOPPY_THIS, &last_v, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (last_v != 30.0 or done != 3) return API_INVALID_ARGUMENT;

            // Primitive receiver passed explicitly.
            const single_x = [_]f64{ 4, 5 };
            if (c_api.jsbay_local_record_call_many_f64(scope, scale_fn, local_scope.zig_scope.Scope.int32(3), &keys, 1, &single_x, 2, 1, 0, &last_v, &done, &lex) != API_OK or last_v != 35.0 or done != 2) return API_INVALID_ARGUMENT;

            // Zero runs is a no-op; zero fields constructs empty objects cleanly without values pointer.
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_accum_fn, 0xFFFA_0000_0000_0000, &keys, 2, null, 0, 2, 0, &last_v, &done, &lex) != API_OK or done != 0) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_record_call_many_f64(scope, zero_field_fn, 0xFFFA_0000_0000_0000, null, 0, null, 3, 0, 0, &last_v, &done, &lex) != API_OK or last_v != 7.0 or done != 3) return API_INVALID_ARGUMENT;

            // Mid-batch exception sets exact out_completed.
            const boom_rows = [_]f64{ 1, 1, 999, 1 };
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_accum_fn, 0xFFFA_0000_0000_0000, &keys, 2, &boom_rows, 2, 2, 0, &last_v, &done, &lex) != API_EXCEPTION) return API_INVALID_ARGUMENT;
            if (done != 1 or lex == 0) return API_INVALID_ARGUMENT;

            // Argument validation: stride < field_count, missing values, bad flags, excessive fields.
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 2, &vals, 1, 1, 0, &last_v, &done, &lex) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 2, null, 2, 2, 0, &last_v, &done, &lex) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 2, &vals, 1, 2, 1 << 7, &last_v, &done, &lex) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 17, &vals, 1, 17, 0, &last_v, &done, &lex) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;

            const args = [_]f64{
                1, 2, 3, 4,
                5, 6, 7, 8,
            };
            if (c_api.jsbay_local_call_many_f64(scope, rect_fn, 0xFFFA_0000_0000_0000, &args, 2, 4, local_scope.CALL_FLAG_SLOPPY_THIS, &last_v, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (last_v != 36.0 or done != 2) return API_INVALID_ARGUMENT;

            const boom_args = [_]f64{ 1, 0, 0, 0, 999, 0, 0, 0 };
            if (c_api.jsbay_local_call_many_f64(scope, rect_fn, 0xFFFA_0000_0000_0000, &boom_args, 2, 4, 0, &last_v, &done, &lex) != API_EXCEPTION) return API_INVALID_ARGUMENT;
            if (done != 1) return API_INVALID_ARGUMENT;

            self.ok = true;
            return API_OK;
        }
    };
    var runner = Runner{ .id = id, .kx = kx, .ky = ky };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Runner.run, &runner));
    try std.testing.expect(runner.ok);

    // Released key must reject stale on record_call_many_f64.
    var kz: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("z"), &kz));
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_release(kz));
    const StaleRun = struct {
        kz: u64,
        saw_stale: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var fn_l: u64 = 0;
            var lex: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(o){ return 1; })"), textArg("z.js"), null, &fn_l, &lex) != API_OK) return API_INVALID_ARGUMENT;
            const k = [_]u64{self.kz};
            const v = [_]f64{1.0};
            var last_v: f64 = 0;
            if (c_api.jsbay_local_record_call_many_f64(scope, fn_l, 0xFFFA_0000_0000_0000, &k, 1, &v, 1, 1, 0, &last_v, null, &lex) == API_STALE_VALUE) {
                self.saw_stale = true;
            }
            return API_OK;
        }
    };
    var sr = StaleRun{ .kz = kz };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, StaleRun.run, &sr));
    try std.testing.expect(sr.saw_stale);
}

test "c_api: local_record_call_many_f64 aborts between field setters on interrupt" {
    if (!runtime_control.supportsMidScriptUserInterrupt()) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var kx: u64 = 0;
    var ky: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &kx));
    defer _ = c_api.jsbay_key_release(kx);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("y"), &ky));
    defer _ = c_api.jsbay_key_release(ky);

    const State = struct {
        id: i32,
        kx: u64,
        ky: u64,
        y_setter_calls: usize = 0,
        target_calls: usize = 0,
        abort_status: c_int = 0,
        completed: usize = 99,
        fn trip(scope: u64, raw: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_val: *u64, out_exc: *u64) callconv(.c) c_int {
            _ = scope;
            out_exc.* = 0;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = c_api.jsbay_engine_request_interrupt(self.id);
            out_val.* = 0xFFFA_0000_0000_0000;
            return API_OK;
        }
        fn noteY(scope: u64, raw: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_val: *u64, out_exc: *u64) callconv(.c) c_int {
            _ = scope;
            out_exc.* = 0;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.y_setter_calls += 1;
            out_val.* = 0xFFFA_0000_0000_0000;
            return API_OK;
        }
        fn noteTarget(scope: u64, raw: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_val: *u64, out_exc: *u64) callconv(.c) c_int {
            _ = scope;
            out_exc.* = 0;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.target_calls += 1;
            out_val.* = 0xFFFA_0000_0000_0000;
            return API_OK;
        }
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var eval_out: u64 = 0;
            var rec_fn: u64 = 0;
            var lex: u64 = 0;
            const setup =
                "Object.defineProperty(Object.prototype, 'x', { configurable: true, set() { tripInterrupt(); } });" ++
                "Object.defineProperty(Object.prototype, 'y', { configurable: true, set() { noteYSetter(); } });" ++
                "true;";
            if (c_api.jsbay_local_evaluate(scope, textArg(setup), textArg("set.js"), null, &eval_out, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(o){ noteTargetCall(); return 1; })"), textArg("t.js"), null, &rec_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;
            const keys = [_]u64{ self.kx, self.ky };
            const vals = [_]f64{ 1.0, 2.0 };
            var last_v: f64 = 0;
            self.abort_status = c_api.jsbay_local_record_call_many_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, 2, &vals, 1, 2, 0, &last_v, &self.completed, &lex);
            return API_OK;
        }
    };

    var st = State{ .id = id, .kx = kx, .ky = ky };
    var exc: u64 = 0;
    var hv1: u64 = 0;
    var hv2: u64 = 0;
    var hv3: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("tripInterrupt"), State.trip, &st, null, &hv1, &exc));
    defer _ = c_api.jsbay_value_release(hv1);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("noteYSetter"), State.noteY, &st, null, &hv2, &exc));
    defer _ = c_api.jsbay_value_release(hv2);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("noteTargetCall"), State.noteTarget, &st, null, &hv3, &exc));
    defer _ = c_api.jsbay_value_release(hv3);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, State.run, &st));
    try std.testing.expect(st.abort_status != API_OK);
    try std.testing.expectEqual(@as(usize, 0), st.completed);
    try std.testing.expectEqual(@as(usize, 0), st.y_setter_calls);
    try std.testing.expectEqual(@as(usize, 0), st.target_calls);
}
