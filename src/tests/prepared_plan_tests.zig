//! Tests for P1 C ABI extensions: create_ex, typed f64 callbacks, prepared plans, fused record calls, and call_many_f64.

const std = @import("std");
const c_api = @import("../c_api.zig");
const local_scope = @import("../abi/local_scope.zig");
const prepared_plan = @import("../abi/prepared_plan.zig");
const helpers = @import("test_helpers.zig");

const API_OK: c_int = 0;
const API_EXCEPTION: c_int = 1;
const API_INVALID_ARGUMENT: c_int = 2;
const API_STALE_VALUE: c_int = 5;

fn textArg(s: []const u8) c_api.Utf8 {
    return .{ .data = s.ptr, .len = s.len };
}

fn paramF64(idx: u32) u64 {
    return prepared_plan.PARAM_F64_TAG | idx;
}

fn paramLocal(idx: u32) u64 {
    return prepared_plan.PARAM_LOCAL_TAG | idx;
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
    var r = Runner{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Runner.run, &r));
    try std.testing.expect(r.ok);
    c_api.jsbay_engine_destroy(id);
    try std.testing.expect(st.finalized);
}

test "c_api: prepared_plan supports fused record_call_f64, key release independence, and post-destroy teardown" {
    const id = helpers.nextInstanceId();
    var res = c_api.EngineCreateResultC{ .struct_size = @sizeOf(c_api.EngineCreateResultC), .flags = 0, .generation = 0 };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_create_ex(id, null, null, 1, &res));
    defer c_api.jsbay_engine_destroy(id);

    var kx: u64 = 0;
    var ky: u64 = 0;
    var kp: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &kx));
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("y"), &ky));
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("phase"), &kp));

    const BatchOp = local_scope.BatchOp;
    const ops = [_]BatchOp{
        .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = kx, .target = 0, .this_or_val = paramF64(0) },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = ky, .target = 0, .this_or_val = paramF64(1) },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = kp, .target = 0, .this_or_val = paramF64(2) },
        .{ .opcode = BatchOp.OP_CALL, .argc = 1, .reg_mask = BatchOp.REG_ARG0, .flags = BatchOp.FLAG_SLOPPY_THIS, .target = paramLocal(0), .this_or_val = 0xFFFA_0000_0000_0000, .args = .{ 0, 0, 0, 0 } },
    };
    var plan: ?*prepared_plan.Plan = null;
    try std.testing.expectEqual(API_OK, c_api.jsbay_plan_prepare(id, &ops, ops.len, 0, &plan));
    try std.testing.expect(plan != null);
    try std.testing.expect(plan.?.fused_record_call);

    // Releasing outer keys does not break an already-prepared plan because backend atoms/strings were retained.
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_release(kx));
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_release(ky));
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_release(kp));

    // Reject freezing a transient LocalSlot inside prepare.
    const Probe = struct {
        plan: *prepared_plan.Plan,
        id: i32,
        ok: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var fn_l: u64 = 0;
            var lex: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(e){ return e.x + e.y + e.phase; })"), textArg("p.js"), null, &fn_l, &lex) != API_OK) return API_INVALID_ARGUMENT;

            var bad_op = [_]BatchOp{.{ .opcode = BatchOp.OP_CALL, .target = fn_l, .this_or_val = 0xFFFA_0000_0000_0000 }};
            var bad_plan: ?*prepared_plan.Plan = null;
            if (c_api.jsbay_plan_prepare(self.id, &bad_op, 1, 0, &bad_plan) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;

            const lparams = [_]u64{fn_l};
            const fparams = [_]f64{ 123.5, 456.5, 2.0 };
            var out_v: f64 = 0;
            var completed: usize = 0;
            if (c_api.jsbay_local_exec_plan_f64(scope, self.plan, &lparams, 1, &fparams, 3, &out_v, &completed, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (out_v != 582.0 or completed != 5) return API_INVALID_ARGUMENT;
            self.ok = true;
            return API_OK;
        }
    };
    var p = Probe{ .plan = plan.?, .id = id };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.run, &p));
    try std.testing.expect(p.ok);

    // Destroy engine BEFORE destroying plan: must release atoms safely with zero UAF.
    c_api.jsbay_engine_destroy(id);
    c_api.jsbay_plan_destroy(plan);

    // Recreate same ID: executing old plan (if preserved) would fail stale; verify new generation differs.
    var res2 = c_api.EngineCreateResultC{ .struct_size = @sizeOf(c_api.EngineCreateResultC), .flags = 0, .generation = 0 };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_create_ex(id, null, null, 1, &res2));
    try std.testing.expect(res2.generation != res.generation);
}

test "c_api: local_record_call_f64, call_many_f64, and differential batch vs prepared_plan fuzz" {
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
            var rect_fn: u64 = 0;
            var lex: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("var __sum=0; (function(o){ 'use strict'; return this === undefined ? o.x * 2 + o.y : -1; })"), textArg("r.js"), null, &rec_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(a,b,c,d){ __sum += a+b+c+d; if (a === 999) throw new Error('boom'); return __sum; })"), textArg("m.js"), null, &rect_fn, &lex) != API_OK) return API_INVALID_ARGUMENT;

            const keys = [_]u64{ self.kx, self.ky };
            const vals = [_]f64{ 10.5, 4.0 };
            var out_rec: f64 = 0;
            if (c_api.jsbay_local_record_call_f64(scope, rec_fn, 0xFFFA_0000_0000_0000, &keys, &vals, 2, 0, &out_rec, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (out_rec != 25.0) return API_INVALID_ARGUMENT;

            const args = [_]f64{
                1, 2, 3, 4,
                5, 6, 7, 8,
            };
            var last_v: f64 = 0;
            var done: usize = 0;
            if (c_api.jsbay_local_call_many_f64(scope, rect_fn, 0xFFFA_0000_0000_0000, &args, 2, 4, local_scope.CALL_FLAG_SLOPPY_THIS, &last_v, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (last_v != 36.0 or done != 2) return API_INVALID_ARGUMENT;

            const boom_args = [_]f64{ 1, 0, 0, 0, 999, 0, 0, 0 };
            if (c_api.jsbay_local_call_many_f64(scope, rect_fn, 0xFFFA_0000_0000_0000, &boom_args, 2, 4, 0, &last_v, &done, &lex) != API_EXCEPTION) return API_INVALID_ARGUMENT;
            if (done != 1) return API_INVALID_ARGUMENT;

            // Differential fuzz: random sequence through exec_batch vs prepared_plan.
            var prng = std.Random.DefaultPrng.init(0x5eed1234);
            const rand = prng.random();
            const BatchOp = local_scope.BatchOp;
            var g: u64 = 0;
            if (c_api.jsbay_local_global(scope, &g) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("globalThis.__calc = function(a, b){ if (b === 7) throw new Error('fuzz'); return a * 3 + b; }; 1"), textArg("f.js"), null, &lex, &lex) != API_OK) return API_INVALID_ARGUMENT;
            var calc_key: u64 = 0;
            if (c_api.jsbay_key_create(self.id, textArg("__calc"), &calc_key) != API_OK) return API_INVALID_ARGUMENT;
            defer _ = c_api.jsbay_key_release(calc_key);

            var ops_batch: [12]BatchOp = undefined;
            var ops_plan: [12]BatchOp = undefined;
            var round: usize = 0;
            while (round < 24) : (round += 1) {
                var n_ops: usize = 0;
                ops_batch[0] = .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 };
                ops_plan[0] = ops_batch[0];
                n_ops += 1;
                const a: i32 = rand.intRangeAtMost(i32, -20, 20);
                const b: i32 = if (round % 7 == 0) 7 else rand.intRangeAtMost(i32, 0, 6);
                ops_batch[n_ops] = .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = self.kx, .target = 0, .this_or_val = local_scope.zig_scope.Scope.int32(a) };
                ops_plan[n_ops] = ops_batch[n_ops];
                n_ops += 1;
                ops_batch[n_ops] = .{ .opcode = BatchOp.OP_GET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = self.kx, .target = 0, .dst_reg = 1 };
                ops_plan[n_ops] = ops_batch[n_ops];
                n_ops += 1;
                ops_batch[n_ops] = .{
                    .opcode = BatchOp.OP_CALL_KEY,
                    .argc = 2,
                    .reg_mask = BatchOp.REG_ARG0,
                    .flags = BatchOp.FLAG_OUT_LOCAL,
                    .out_slot = 0,
                    .key = calc_key,
                    .target = g,
                    .args = .{ 1, local_scope.zig_scope.Scope.int32(b), 0, 0 },
                };
                ops_plan[n_ops] = ops_batch[n_ops];
                ops_plan[n_ops].target = paramLocal(0);
                n_ops += 1;

                var plan: ?*prepared_plan.Plan = null;
                if (c_api.jsbay_plan_prepare(self.id, &ops_plan, n_ops, 0, &plan) != API_OK) return API_INVALID_ARGUMENT;
                defer c_api.jsbay_plan_destroy(plan);

                var out_b: [1]u64 = .{0};
                var out_p: [1]u64 = .{0};
                var done_b: usize = 0;
                var done_p: usize = 0;
                var ex_b: u64 = 0;
                var ex_p: u64 = 0;
                const rc_b = c_api.jsbay_local_exec_batch(scope, &ops_batch, n_ops, &out_b, 1, &done_b, &ex_b);
                const lp = [_]u64{g};
                const rc_p = c_api.jsbay_local_exec_plan(scope, plan, &lp, 1, null, 0, &out_p, 1, &done_p, &ex_p);
                if (rc_b != rc_p or done_b != done_p) return API_INVALID_ARGUMENT;
                if (rc_b == API_OK) {
                    var vb: f64 = 0;
                    var vp: f64 = 0;
                    if (c_api.jsbay_local_to_number(scope, out_b[0], &vb) != API_OK or c_api.jsbay_local_to_number(scope, out_p[0], &vp) != API_OK or vb != vp) {
                        return API_INVALID_ARGUMENT;
                    }
                }
            }
            self.ok = true;
            return API_OK;
        }
    };
    var r = Runner{ .id = id, .kx = kx, .ky = ky };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Runner.run, &r));
    try std.testing.expect(r.ok);
}

test "c_api: prepared_plan cleans up retained keys and compiled buffers on validation and OOM failure" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var kx: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &kx));
    defer _ = c_api.jsbay_key_release(kx);

    const BatchOp = local_scope.BatchOp;
    const bad_ops = [_]BatchOp{
        .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = kx, .target = 0, .this_or_val = paramF64(0) },
        .{ .opcode = BatchOp.OP_CALL, .target = 0, .this_or_val = 0xFFFA_0000_0000_0000 },
    };
    try std.testing.expectError(error.InvalidArgument, prepared_plan.prepareWithAllocator(std.testing.allocator, id, &bad_ops, 0));

    const ok_ops = [_]BatchOp{
        .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = kx, .target = 0, .this_or_val = paramF64(0) },
    };
    var fail_idx: usize = 0;
    while (fail_idx < 4) : (fail_idx += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        try std.testing.expectError(error.OutOfMemory, prepared_plan.prepareWithAllocator(failing.allocator(), id, &ok_ops, 0));
    }

    // Also exercise maxInt(u16) out_slot widening without u16 overflow.
    const max_slot = std.math.maxInt(u16);
    const wide_ops = [_]BatchOp{
        .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0, .flags = BatchOp.FLAG_OUT_LOCAL, .out_slot = max_slot },
    };
    var wide_plan: ?*prepared_plan.Plan = null;
    try std.testing.expectEqual(API_OK, c_api.jsbay_plan_prepare(id, &wide_ops, wide_ops.len, 0, &wide_plan));
    defer c_api.jsbay_plan_destroy(wide_plan);
    try std.testing.expectEqual(@as(u32, @as(u32, max_slot) + 1), wide_plan.?.out_locals_needed);

    const WideProbe = struct {
        plan: *prepared_plan.Plan,
        ok: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            const out_buf = std.testing.allocator.alloc(u64, @as(usize, std.math.maxInt(u16)) + 1) catch return 6;
            defer std.testing.allocator.free(out_buf);
            @memset(out_buf, 0);
            var done: usize = 0;
            var lex: u64 = 0;
            if (c_api.jsbay_local_exec_plan(scope, self.plan, null, 0, null, 0, out_buf.ptr, std.math.maxInt(u16), &done, &lex) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_exec_plan(scope, self.plan, null, 0, null, 0, out_buf.ptr, out_buf.len, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (done != 1 or out_buf[std.math.maxInt(u16)] == 0) return API_INVALID_ARGUMENT;
            self.ok = true;
            return API_OK;
        }
    };
    var wp = WideProbe{ .plan = wide_plan.? };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, WideProbe.run, &wp));
    try std.testing.expect(wp.ok);
}

test "c_api: fused record plan pins fn and receiver across reentrant setter rewind" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var kx: u64 = 0;
    var ky: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &kx));
    defer _ = c_api.jsbay_key_release(kx);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("y"), &ky));
    defer _ = c_api.jsbay_key_release(ky);

    const RewindState = struct {
        caller_scope: u64 = 0,
        caller_mark: u64 = 0,
        called: bool = false,
        rewind_rc: c_int = -1,
        fn onSetter(
            _: u64,
            raw: ?*anyopaque,
            _: u64,
            _: usize,
            _: ?[*]const u64,
            out_val: *u64,
            _: *u64,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            self.called = true;
            self.rewind_rc = c_api.jsbay_scope_rewind(self.caller_scope, self.caller_mark);
            out_val.* = 0xFFFA_0000_0000_0000;
            return API_OK;
        }
    };
    var state = RewindState{};
    var setter_fn: u64 = 0;
    var bind_exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("__fusedSetterRewind"), RewindState.onSetter, &state, null, &setter_fn, &bind_exc));
    defer _ = c_api.jsbay_value_release(setter_fn);

    const BatchOp = local_scope.BatchOp;
    const ops = [_]BatchOp{
        .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = kx, .target = 0, .this_or_val = paramF64(0) },
        .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET, .key = ky, .target = 0, .this_or_val = paramF64(1) },
        .{ .opcode = BatchOp.OP_CALL, .argc = 1, .reg_mask = BatchOp.REG_ARG0, .target = paramLocal(0), .this_or_val = paramLocal(1), .args = .{ 0, 0, 0, 0 } },
    };
    var plan: ?*prepared_plan.Plan = null;
    try std.testing.expectEqual(API_OK, c_api.jsbay_plan_prepare(id, &ops, ops.len, 0, &plan));
    defer c_api.jsbay_plan_destroy(plan);
    try std.testing.expect(plan.?.fused_record_call);

    const Runner = struct {
        plan: *prepared_plan.Plan,
        state: *RewindState,
        ok: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var lex: u64 = 0;
            var ignored: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("Object.defineProperty(Object.prototype, 'x', { configurable: true, set(v) { __fusedSetterRewind(); } }); 1"), textArg("proto.js"), null, &ignored, &lex) != API_OK) return API_INVALID_ARGUMENT;

            var mark: u64 = 0;
            if (c_api.jsbay_scope_mark(scope, &mark) != API_OK) return API_INVALID_ARGUMENT;
            var fn_l: u64 = 0;
            var recv_l: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function(o) { return this.bias + o.y; })"), textArg("callee.js"), null, &fn_l, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("({ bias: 100 })"), textArg("recv.js"), null, &recv_l, &lex) != API_OK) return API_INVALID_ARGUMENT;

            self.state.caller_scope = scope;
            self.state.caller_mark = mark;
            const lparams = [_]u64{ fn_l, recv_l };
            const fparams = [_]f64{ 1.0, 23.0 };
            var out_v: f64 = 0;
            var completed: usize = 0;
            if (c_api.jsbay_local_exec_plan_f64(scope, self.plan, &lparams, 2, &fparams, 2, &out_v, &completed, &lex) != API_OK) return API_INVALID_ARGUMENT;
            if (!self.state.called or self.state.rewind_rc != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;
            if (out_v != 123.0 or completed != 4) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_scope_rewind(scope, mark) != API_OK) return API_INVALID_ARGUMENT;
            self.ok = true;
            return API_OK;
        }
    };
    var r = Runner{ .plan = plan.?, .state = &state };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Runner.run, &r));
    try std.testing.expect(r.ok);
}
