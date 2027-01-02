//! Public contract tests for batched numeric game loops, zero-copy Float32Array backing stores, and hot-reload parity.

const std = @import("std");
const c_api = @import("../c_api.zig");
const helpers = @import("test_helpers.zig");

const API_OK: c_int = c_api.API_OK;
const API_INVALID_ARGUMENT: c_int = c_api.API_INVALID_ARGUMENT;
const API_UNSUPPORTED: c_int = c_api.API_UNSUPPORTED;
const UNDEFINED_LOCAL: u64 = 0xFFFA_0000_0000_0000;

fn textArg(s: []const u8) c_api.Utf8 {
    return .{ .data = s.ptr, .len = s.len };
}

const GAME_LOOP_SCRIPT =
    \\function stepPos(x, y, vx, vy, dt) {
    \\  return (x + vx * dt) + (y + vy * dt);
    \\}
    \\function stepRec(rec) {
    \\  return (rec.x + rec.vx * rec.dt) + (rec.y + rec.vy * rec.dt);
    \\}
    \\function stepNative(n) {
    \\  let acc = 0;
    \\  for (let i = 0; i < n; i++) acc += hostScore(i, 2.5);
    \\  return acc;
    \\}
    \\var gView = null;
    \\function attachBuf(ab) { gView = new Float32Array(ab); }
    \\function stepZeroCopy(n, dt) {
    \\  let sum = 0;
    \\  for (let i = 0; i < n; i++) {
    \\    const b = i * 4;
    \\    gView[b] = gView[b] + gView[b + 2] * dt;
    \\    gView[b + 1] = gView[b + 1] + gView[b + 3] * dt;
    \\    sum += gView[b] + gView[b + 1];
    \\  }
    \\  return sum;
    \\}
;

test "c_api: game loop batched call_many_f64, record_call_many_f64, bind_local_f64, and zero-copy Float32Array deallocator contract" {
    const alloc = std.testing.allocator;
    const entity_count: usize = 64;
    const backing = try alloc.alignedAlloc(f32, .@"8", entity_count * 4);
    var backing_owned_by_vm = false;
    defer if (!backing_owned_by_vm) alloc.free(backing);

    for (0..entity_count) |i| {
        backing[i * 4 + 0] = @as(f32, @floatFromInt(i));
        backing[i * 4 + 1] = @as(f32, @floatFromInt(i)) * 2.0;
        backing[i * 4 + 2] = 1.0;
        backing[i * 4 + 3] = 0.5;
    }

    const DeallocState = struct {
        alloc: std.mem.Allocator,
        slice: []align(8) f32,
        calls: usize = 0,
        fn freeBuf(raw_ud: ?*anyopaque, _: ?*anyopaque, _: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ud orelse return));
            self.calls += 1;
            self.alloc.free(self.slice);
        }
    };
    var dealloc_state = DeallocState{ .alloc = alloc, .slice = backing };

    const NativeState = struct {
        calls: usize = 0,
        fn score(raw_ud: ?*anyopaque, argc: usize, args: ?[*]const f64, out_val: *f64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw_ud orelse return API_INVALID_ARGUMENT));
            self.calls += 1;
            if (argc < 2 or args == null) return API_INVALID_ARGUMENT;
            out_val.* = args.?[0] + args.?[1];
            return API_OK;
        }
    };
    var native_state = NativeState{};

    {
        const id = try helpers.createHandle();
        defer _ = c_api.jsbay_engine_destroy(id);

        var fn_val: u64 = 0;
        var exc: u64 = 0;
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local_f64(id, textArg("hostScore"), NativeState.score, &native_state, null, &fn_val, &exc));
        defer _ = c_api.jsbay_value_release(fn_val);

        var eval_val: u64 = 0;
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(id, textArg(GAME_LOOP_SCRIPT), textArg("game_loop.js"), null, &eval_val, &exc));
        defer _ = c_api.jsbay_value_release(eval_val);

        var keys: [5]u64 = .{ 0, 0, 0, 0, 0 };
        const key_names = [_][]const u8{ "x", "y", "vx", "vy", "dt" };
        for (key_names, 0..) |name, ki| {
            try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg(name), &keys[ki]));
        }
        defer for (keys) |k| {
            _ = c_api.jsbay_key_release(k);
        };

        const Runner = struct {
            keys: [5]u64,
            backing: []align(8) f32,
            dealloc_state: *DeallocState,
            backing_owned: *bool,
            ok: bool = false,

            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
                var global: u64 = 0;
                var fn_pos: u64 = 0;
                var fn_rec: u64 = 0;
                var fn_nat: u64 = 0;
                var fn_attach: u64 = 0;
                var fn_zc: u64 = 0;
                var lex: u64 = 0;

                if (c_api.jsbay_local_global(scope, &global) != API_OK) return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_get(scope, global, textArg("stepPos"), &fn_pos, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_get(scope, global, textArg("stepRec"), &fn_rec, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_get(scope, global, textArg("stepNative"), &fn_nat, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_get(scope, global, textArg("attachBuf"), &fn_attach, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_get(scope, global, textArg("stepZeroCopy"), &fn_zc, &lex) != API_OK) return API_INVALID_ARGUMENT;

                // Attach zero-copy backing store.
                var ab: u64 = 0;
                var attach_res: u64 = 0;
                if (c_api.jsbay_local_new_array_buffer_no_copy(
                    scope,
                    self.backing.ptr,
                    self.backing.len * @sizeOf(f32),
                    DeallocState.freeBuf,
                    self.dealloc_state,
                    &ab,
                ) != API_OK) return API_INVALID_ARGUMENT;
                self.backing_owned.* = true;
                if (c_api.jsbay_local_call_1(scope, fn_attach, UNDEFINED_LOCAL, ab, &attach_res, &lex) != API_OK) return API_INVALID_ARGUMENT;

                // Batched positional and record calls with identical columnar data.
                var rows: [entity_count * 5]f64 = undefined;
                for (0..entity_count) |i| {
                    rows[i * 5 + 0] = @floatFromInt(i);
                    rows[i * 5 + 1] = @as(f64, @floatFromInt(i)) * 2.0;
                    rows[i * 5 + 2] = 1.0;
                    rows[i * 5 + 3] = 0.5;
                    rows[i * 5 + 4] = 2.0;
                }
                var pos_last: f64 = 0;
                var pos_done: usize = 0;
                if (c_api.jsbay_local_call_many_f64(scope, fn_pos, UNDEFINED_LOCAL, &rows, entity_count, 5, 0, &pos_last, &pos_done, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (pos_done != entity_count) return API_INVALID_ARGUMENT;

                var rec_last: f64 = 0;
                var rec_done: usize = 0;
                if (c_api.jsbay_local_record_call_many_f64(scope, fn_rec, UNDEFINED_LOCAL, &self.keys, 5, &rows, entity_count, 5, 0, &rec_last, &rec_done, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (rec_done != entity_count or @abs(pos_last - rec_last) > 1e-9) return API_INVALID_ARGUMENT;

                // JS -> native f64 callback batch.
                const nat_arg = [_]f64{16.0};
                var nat_out: f64 = 0;
                if (c_api.jsbay_local_call_many_f64(scope, fn_nat, UNDEFINED_LOCAL, &nat_arg, 1, 1, 0, &nat_out, null, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (@abs(nat_out - 160.0) > 1e-9) return API_INVALID_ARGUMENT;

                // Zero-copy Float32Array in-place mutation visible on host.
                const zc_args = [_]f64{ @floatFromInt(entity_count), 2.0 };
                var zc_out: f64 = 0;
                if (c_api.jsbay_local_call_many_f64(scope, fn_zc, UNDEFINED_LOCAL, &zc_args, 1, 2, 0, &zc_out, null, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (@abs(self.backing[0] - 2.0) > 1e-5 or @abs(self.backing[1] - 1.0) > 1e-5) return API_INVALID_ARGUMENT;

                self.ok = true;
                return API_OK;
            }
        };

        var runner = Runner{
            .keys = keys,
            .backing = backing,
            .dealloc_state = &dealloc_state,
            .backing_owned = &backing_owned_by_vm,
        };
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Runner.run, &runner));
        try std.testing.expect(runner.ok);
        try std.testing.expectEqual(@as(usize, 16), native_state.calls);
    }

    try std.testing.expectEqual(@as(usize, 1), dealloc_state.calls);
}

test "c_api: 30-cycle hot-reload and bytecode reload parity contract" {
    const script =
        \\function tickEntity(x, y, vx, vy, dt) {
        \\  return hostMix(x + vx * dt, y + vy * dt);
        \\}
    ;

    const Host = struct {
        fn mix(_: ?*anyopaque, argc: usize, args: ?[*]const f64, out_val: *f64) callconv(.c) c_int {
            if (argc < 2 or args == null) return API_INVALID_ARGUMENT;
            out_val.* = args.?[0] * 2.0 + args.?[1];
            return API_OK;
        }
    };

    var bytecode: c_api.Bytes = .{ .data = null, .len = 0 };
    var has_bytecode = false;
    {
        const compiler_id = try helpers.createHandle();
        defer _ = c_api.jsbay_engine_destroy(compiler_id);
        var exc: u64 = 0;
        const bc_status = c_api.jsbay_engine_compile_bytecode(compiler_id, textArg(script), textArg("tick.js"), &bytecode, &exc);
        if (bc_status == API_OK) {
            has_bytecode = true;
        } else {
            try std.testing.expectEqual(API_UNSUPPORTED, bc_status);
        }
    }
    defer if (has_bytecode) c_api.jsbay_free_bytes(bytecode.toArg());

    var expected_result: ?f64 = null;
    for (0..30) |cycle| {
        const id = try helpers.createHandle();
        defer _ = c_api.jsbay_engine_destroy(id);

        var fn_val: u64 = 0;
        var exc: u64 = 0;
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local_f64(id, textArg("hostMix"), Host.mix, null, null, &fn_val, &exc));
        defer _ = c_api.jsbay_value_release(fn_val);

        var load_val: u64 = 0;
        if (has_bytecode and (cycle % 2 == 1)) {
            try std.testing.expectEqual(API_OK, c_api.jsbay_engine_run_bytecode(id, bytecode.data, bytecode.len, &load_val, &exc));
        } else {
            try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(id, textArg(script), textArg("tick.js"), null, &load_val, &exc));
        }
        defer _ = c_api.jsbay_value_release(load_val);

        const TickRunner = struct {
            out: f64 = 0,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
                var global: u64 = 0;
                var fn_tick: u64 = 0;
                var lex: u64 = 0;
                if (c_api.jsbay_local_global(scope, &global) != API_OK) return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_get(scope, global, textArg("tickEntity"), &fn_tick, &lex) != API_OK) return API_INVALID_ARGUMENT;
                const args = [_]f64{
                    1.0, 2.0, 0.5, 0.25, 4.0,
                    3.0, 4.0, 1.5, 0.5,  2.0,
                };
                var done: usize = 0;
                if (c_api.jsbay_local_call_many_f64(scope, fn_tick, UNDEFINED_LOCAL, &args, 2, 5, 0, &self.out, &done, &lex) != API_OK) return API_INVALID_ARGUMENT;
                if (done != 2) return API_INVALID_ARGUMENT;
                return API_OK;
            }
        };
        var tr = TickRunner{};
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, TickRunner.run, &tr));
        if (expected_result) |exp| {
            try std.testing.expectApproxEqAbs(exp, tr.out, 1e-9);
        } else {
            expected_result = tr.out;
            // (3 + 1.5*2)*2 + (4 + 0.5*2) = 12 + 5 = 17
            try std.testing.expectApproxEqAbs(17.0, tr.out, 1e-9);
        }
    }
}

test "game runtime contract: jsbay_engine_reset_context isolates globals and invalidates retained handles" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const rc0 = c_api.jsbay_engine_reset_context(id);
    if (rc0 == c_api.API_UNSUPPORTED) return;
    try std.testing.expectEqual(API_OK, rc0);

    var v1: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        textArg("globalThis.secret = 42; ({ token: 99 });"),
        textArg("req1.js"),
        null,
        &v1,
        &exc,
    ));
    try std.testing.expect(v1 != 0);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_context(id));

    // Old retained handle must now be stale after context reset.
    var v1_dup: u64 = 0;
    try std.testing.expectEqual(c_api.API_STALE_VALUE, c_api.jsbay_value_retain(v1, &v1_dup));
    _ = c_api.jsbay_value_release(v1);

    // Globals from request 1 must be completely gone, and console/timers must still work.
    const CheckRunner = struct {
        ok: bool = false,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var out: u64 = 0;
            var lex: u64 = 0;
            const st = c_api.jsbay_local_evaluate(
                scope,
                textArg("typeof globalThis.secret === 'undefined' && typeof console.log === 'function' && typeof setTimeout === 'function'"),
                textArg("req2.js"),
                null,
                &out,
                &lex,
            );
            if (st != API_OK) return st;
            var buf: [16]u8 = undefined;
            var n: usize = 0;
            if (c_api.jsbay_local_to_utf8_into(scope, out, &buf, buf.len, &n, &lex) != API_OK) return API_INVALID_ARGUMENT;
            self.ok = std.mem.eql(u8, buf[0..n], "true");
            return API_OK;
        }
    };
    var check = CheckRunner{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, CheckRunner.run, &check));
    try std.testing.expect(check.ok);
}

test "game runtime contract: jsbay_engine_snapshot_globals and jsbay_engine_reset_globals isolate per-request globals" {
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var eo: u64 = 0;
    var ee: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        textArg("globalThis.handler = function(x) { globalThis.leaked = x; return x * 2; };"),
        textArg("init.js"),
        null,
        &eo,
        &ee,
    ));
    if (eo != 0) _ = c_api.jsbay_value_release(eo);

    const snap_rc = c_api.jsbay_engine_snapshot_globals(id);
    if (snap_rc == c_api.API_UNSUPPORTED) return;
    try std.testing.expectEqual(API_OK, snap_rc);

    var v1: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        textArg("globalThis.extra = { a: 1 }; handler(21);"),
        textArg("req1.js"),
        null,
        &v1,
        &ee,
    ));
    if (v1 != 0) _ = c_api.jsbay_value_release(v1);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_globals(id));

    const Verify = struct {
        ok: bool = false,
        fn run(scope: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            var g: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_global(scope, &g) != API_OK) return -1;
            var leaked: u64 = 0;
            var extra: u64 = 0;
            var handler: u64 = 0;
            if (c_api.jsbay_local_get(scope, g, textArg("leaked"), &leaked, &exc) != API_OK) return -2;
            if (c_api.jsbay_local_get(scope, g, textArg("extra"), &extra, &exc) != API_OK) return -3;
            if (c_api.jsbay_local_get(scope, g, textArg("handler"), &handler, &exc) != API_OK) return -4;
            var tk_leaked: c_int = 0;
            var tk_extra: c_int = 0;
            var tk_handler: c_int = 0;
            _ = c_api.jsbay_local_type(scope, leaked, &tk_leaked);
            _ = c_api.jsbay_local_type(scope, extra, &tk_extra);
            _ = c_api.jsbay_local_type(scope, handler, &tk_handler);
            self.ok = (tk_leaked == 0) and (tk_extra == 0) and (tk_handler == 7);
            return API_OK;
        }
    };
    var v = Verify{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Verify.run, &v));
    try std.testing.expect(v.ok);

    // A non-configurable global (such as a top-level var) cannot be deleted, so reset_globals must report failure.
    var v2: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        textArg("var stickyGlobal = 99;"),
        textArg("req2.js"),
        null,
        &v2,
        &ee,
    ));
    if (v2 != 0) _ = c_api.jsbay_value_release(v2);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, c_api.jsbay_engine_reset_globals(id));
}

test "c_api: reset_context retires CommonJS state so it can be cleanly reinstalled" {
    const cjs = @import("../script/cjs.zig");
    const types = @import("../types.zig");
    const loader = types.ModuleLoader{
        .vtable = &.{
            .resolve = null,
            .load = struct {
                fn load(_: ?*anyopaque, _: [*:0]const u8, _: *types.ModuleLoadResult) callconv(.c) bool {
                    return false;
                }
            }.load,
            .free_resolved = null,
        },
        .user_data = null,
    };
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const internal_id = helpers.internalId(id);

    if (!cjs.install(internal_id, &loader)) return error.SkipZigTest;
    try helpers.expectEvalEquals(internal_id, "typeof require", "function");
    const rc = c_api.jsbay_engine_reset_context(id);
    if (rc == c_api.API_UNSUPPORTED) return error.SkipZigTest;
    try std.testing.expectEqual(API_OK, rc);

    // CommonJS state was retired before replacing the context, so require is absent until reinstalled.
    try helpers.expectEvalEquals(internal_id, "typeof require", "undefined");
    try std.testing.expect(cjs.install(internal_id, &loader));
    try helpers.expectEvalEquals(internal_id, "typeof require", "function");
}

test "c_api: reset_globals refreshes surviving native binding shard after retained handle allocation" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Host = struct {
        calls: usize = 0,
        last_argc: usize = 0,
        fn cb(_: u64, ud: ?*anyopaque, _: u64, argc: usize, argv: ?[*]const u64, out_val: *u64, out_exc: *u64) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.calls += 1;
            self.last_argc = argc;
            out_exc.* = 0;
            out_val.* = if (argc > 0 and argv != null) argv.?[0] else 0;
            return API_OK;
        }
    };
    var host = Host{};
    var fn_h: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("survivingHost"), Host.cb, &host, null, &fn_h, &exc));
    defer if (fn_h != 0) {
        _ = c_api.jsbay_value_release(fn_h);
    };

    const snap_rc = c_api.jsbay_engine_snapshot_globals(id);
    if (snap_rc == c_api.API_UNSUPPORTED) return error.SkipZigTest;
    try std.testing.expectEqual(API_OK, snap_rc);

    // Allocate a retained object handle so the value shard has allocated pages and reset_globals retires it.
    var retained_obj: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(id, textArg("globalThis.tmpObj = { a: 1 }; tmpObj"), textArg("alloc.js"), null, &retained_obj, &exc));
    try std.testing.expect(retained_obj != 0);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_globals(id));

    // Invoking the surviving binding must use the refreshed shard cleanly without UAF.
    var res: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(id, textArg("survivingHost({ k: 1 }, { k: 2 }).k"), textArg("call.js"), null, &res, &exc));
    defer if (res != 0) {
        _ = c_api.jsbay_value_release(res);
    };
    try std.testing.expectEqual(@as(usize, 1), host.calls);
    try std.testing.expectEqual(@as(usize, 2), host.last_argc);
}

test "c_api: reset_context discards pending microtask jobs from interrupted checkpoint" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    // Queue a microtask and interrupt before it drains so the runtime retains a pending job.
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_set_execution_time_limit(id, 5));
    var out: u64 = 0;
    var exc: u64 = 0;
    const rc_eval = c_api.jsbay_engine_evaluate(
        id,
        textArg("Promise.resolve().then(() => { globalThis.__leaked_job = 1; }); while (true) {}"),
        textArg("pending_job.js"),
        null,
        &out,
        &exc,
    );
    if (out != 0) _ = c_api.jsbay_value_release(out);
    if (exc != 0) _ = c_api.jsbay_value_release(exc);
    try std.testing.expect(rc_eval != API_OK);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_set_execution_time_limit(id, 0));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_clear_interrupt(id));

    const rc_reset = c_api.jsbay_engine_reset_context(id);
    if (rc_reset == c_api.API_UNSUPPORTED) return error.SkipZigTest;
    try std.testing.expectEqual(API_OK, rc_reset);

    // Run a fresh evaluation (which performs a microtask checkpoint) and verify no stale job ran.
    try helpers.expectEvalEquals(helpers.internalId(id), "1 + 1", "2");
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof globalThis.__leaked_job", "undefined");
}

test "c_api: reset_context and reset_globals reject calls inside jsbay_engine_with_access" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Probe = struct {
        eng: u64,
        reset_ctx_status: c_int = API_OK,
        reset_globals_status: c_int = API_OK,
        snapshot_status: c_int = API_OK,
        eval_after_status: c_int = API_INVALID_ARGUMENT,

        fn run(ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.reset_ctx_status = c_api.jsbay_engine_reset_context(self.eng);
            self.reset_globals_status = c_api.jsbay_engine_reset_globals(self.eng);
            self.snapshot_status = c_api.jsbay_engine_snapshot_globals(self.eng);
            var out: u64 = 0;
            var exc: u64 = 0;
            self.eval_after_status = c_api.jsbay_engine_evaluate(self.eng, textArg("2 + 2"), textArg("probe.js"), null, &out, &exc);
            if (out != 0) _ = c_api.jsbay_value_release(out);
            if (exc != 0) _ = c_api.jsbay_value_release(exc);
        }
    };
    var probe = Probe{ .eng = id };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_access(id, Probe.run, &probe));
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.reset_ctx_status);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.reset_globals_status);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.snapshot_status);
    try std.testing.expectEqual(API_OK, probe.eval_after_status);
}

test "c_api: reset_context releases tsfn handles before replacing context" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const tsfn = @import("../runtime/tsfn.zig");
    const engine = @import("../engine.zig");
    const ActiveEngine = @import("../backend.zig").ActiveEngine;

    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const internal_id = helpers.internalId(id);

    var out: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(
        id,
        textArg("globalThis.__tsfn_cb = (msg) => { globalThis.__tsfn_leaked = msg; }; 1"),
        textArg("tsfn.js"),
        null,
        &out,
        &exc,
    ));
    if (out != 0) _ = c_api.jsbay_value_release(out);
    if (exc != 0) _ = c_api.jsbay_value_release(exc);

    const ctx = engine.getContext(internal_id) orelse return error.NoContext;
    const global = ActiveEngine.getGlobalObject(ctx);
    defer ActiveEngine.freeValue(ctx, global);
    const fn_val = ActiveEngine.getPropertyVal(ctx, global, "__tsfn_cb") orelse return error.MissingCallback;
    defer ActiveEngine.freeValue(ctx, fn_val);

    const handle = tsfn.acquire(internal_id, fn_val) orelse return error.AcquireFailed;
    try std.testing.expect(tsfn.call(handle, "before-reset"));

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_context(id));

    // Handle from the previous context must be invalidated and must not run after reset.
    try std.testing.expect(!tsfn.call(handle, "after-reset"));
    try std.testing.expect(!tsfn.runOne(internal_id));
    try helpers.expectEvalEquals(internal_id, "typeof globalThis.__tsfn_leaked", "undefined");
}

test "c_api: reset_context rejects reentrant reset and destroy from binding finalizer" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const State = struct {
        eng: u64,
        finalized: bool = false,
        nested_reset_ctx: c_int = API_OK,
        nested_reset_globals: c_int = API_OK,
        nested_snapshot: c_int = API_OK,
        nested_destroy: c_int = API_OK,
        nested_eval: c_int = API_OK,

        fn cb(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_val: *u64, out_exc: *u64) callconv(.c) c_int {
            out_val.* = 0;
            out_exc.* = 0;
            return API_OK;
        }

        fn finalize(ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.finalized = true;
            self.nested_reset_ctx = c_api.jsbay_engine_reset_context(self.eng);
            self.nested_reset_globals = c_api.jsbay_engine_reset_globals(self.eng);
            self.nested_snapshot = c_api.jsbay_engine_snapshot_globals(self.eng);
            self.nested_destroy = c_api.jsbay_engine_destroy(self.eng);
            var out: u64 = 0;
            var exc: u64 = 0;
            self.nested_eval = c_api.jsbay_engine_evaluate(
                self.eng,
                textArg("setTimeout(() => { globalThis.__leaked_timer = 1; }, 0); 1"),
                textArg("fin_timer.js"),
                null,
                &out,
                &exc,
            );
            if (out != 0) _ = c_api.jsbay_value_release(out);
            if (exc != 0) _ = c_api.jsbay_value_release(exc);
        }
    };
    var st = State{ .eng = id };
    var fn_h: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("reentrantFinalizer"), State.cb, &st, State.finalize, &fn_h, &exc));
    if (fn_h != 0) _ = c_api.jsbay_value_release(fn_h);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_context(id));
    try std.testing.expect(st.finalized);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, st.nested_reset_ctx);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, st.nested_reset_globals);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, st.nested_snapshot);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, st.nested_destroy);
    try std.testing.expect(st.nested_eval != API_OK);
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof globalThis.__leaked_timer", "undefined");
    try helpers.expectEvalEquals(helpers.internalId(id), "10 + 5", "15");
}

test "c_api: reset_context OOM invalidates fast-turn directory so subsequent scopes fail safely" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    const Probe = struct {
        ran: usize = 0,
        fn scopeCb(_: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.ran += 1;
            return API_OK;
        }
        fn accessCb(ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.ran += 1;
        }
    };

    // Warm up the fast-turn directory so BIT_FAST_READY is published with old_ctx.
    var warmup = Probe{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.scopeCb, &warmup));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, Probe.scopeCb, &warmup));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_access(id, Probe.accessCb, &warmup));
    try std.testing.expectEqual(@as(usize, 3), warmup.ran);

    // Force newContext() inside jsbay_engine_reset_context to fail with OOM.
    @import("../c_api_lifecycle.zig").failNextResetContextAllocForTesting();
    const reset_rc = c_api.jsbay_engine_reset_context(id);
    try std.testing.expectEqual(c_api.API_OUT_OF_MEMORY, reset_rc);

    // Every subsequent fast-path and slow-path entry must reject the context-less engine safely without UAF.
    var post = Probe{};
    try std.testing.expectEqual(c_api.API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_with_local_scope(id, Probe.scopeCb, &post));
    try std.testing.expectEqual(c_api.API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_with_turn(id, Probe.scopeCb, &post));
    try std.testing.expectEqual(c_api.API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_with_access(id, Probe.accessCb, &post));
    try std.testing.expectEqual(@as(usize, 0), post.ran);

    var out: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(c_api.API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_evaluate(id, textArg("1+1"), textArg("oom.js"), null, &out, &exc));
    try std.testing.expectEqual(@as(u64, 0), out);
    try std.testing.expectEqual(@as(u64, 0), exc);
}

test "c_api: local_call_fixed clears out_value on QuickJS fast-path OOM" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var fn_h: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(id, textArg("(s) => s"), textArg("id.js"), null, &fn_h, &exc));
    defer if (fn_h != 0) {
        _ = c_api.jsbay_value_release(fn_h);
    };

    const Scope = struct {
        eng: u64,
        fn_h: u64,
        hit_oom: bool = false,
        err: ?anyerror = null,

        fn run(scope: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            var local_fn: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.fn_h, &local_fn) != API_OK) {
                self.err = error.ImportFailed;
                return API_OK;
            }
            var sso_str: u64 = 0;
            if (c_api.jsbay_local_new_string(scope, textArg("hello"), &sso_str) != API_OK) {
                self.err = error.StringCreateFailed;
                return API_OK;
            }
            if (c_api.jsbay_engine_set_memory_limit(self.eng, 1) != API_OK) return API_OK;
            defer _ = c_api.jsbay_engine_set_memory_limit(self.eng, 0);

            var out_val: u64 = 0xdead_beef;
            var out_exc: u64 = 0xfeed_face;
            const status = c_api.jsbay_local_call_1(scope, local_fn, 0, sso_str, &out_val, &out_exc);
            if (status != API_OK) {
                if (out_val != 0 or out_exc != 0) {
                    self.err = error.OutParamNotCleared;
                    return API_OK;
                }
                self.hit_oom = true;
            }
            return API_OK;
        }
    };
    var scope_ctx = Scope{ .eng = id, .fn_h = fn_h };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, Scope.run, &scope_ctx));
    if (scope_ctx.err) |e| return e;
    try std.testing.expect(scope_ctx.hit_oom);
}

test "c_api: reset_context and reset_globals cancel queued post_script submissions" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return;
    const SubmissionStatus = @import("../runtime/submission.zig").Status;

    const StopCtx = struct {
        handle: u64,
        ran: bool = false,

        fn onComplete(_: u64, _: SubmissionStatus, _: ?[*]const u8, _: usize, ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.ran = true;
            _ = c_api.jsbay_engine_stop_loop(self.handle);
        }
    };
    const PriorCtx = struct {
        called: bool = false,
        status: c_int = API_OK,

        fn onComplete(_: u64, status: SubmissionStatus, _: ?[*]const u8, _: usize, ud: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.called = true;
            self.status = @backingInt(status);
        }
    };

    var handle: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_create(null, &handle));
    defer _ = c_api.jsbay_engine_destroy(handle);

    const script = "globalThis.__leaked_from_prior_request = 999;";
    const assert_clean = "if (typeof globalThis.__leaked_from_prior_request !== 'undefined') throw new Error('leaked');";

    var prior1 = PriorCtx{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_post_script(handle, textArg(script), textArg("<prior>"), PriorCtx.onComplete, &prior1));

    // Resetting the context must cancel the queued prior-request submission so it never runs on the new context.
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_context(handle));
    try std.testing.expect(prior1.called);
    try std.testing.expect(prior1.status != API_OK);

    var stop1 = StopCtx{ .handle = handle };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_post_script(handle, textArg("1"), textArg("<stop1>"), StopCtx.onComplete, &stop1));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_run_loop(handle));
    try std.testing.expect(stop1.ran);

    var check_val: u64 = 0;
    var check_exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(handle, textArg(assert_clean), textArg("<check>"), null, &check_val, &check_exc));
    if (check_val != 0) _ = c_api.jsbay_value_release(check_val);

    // Same guarantee for jsbay_engine_reset_globals.
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_snapshot_globals(handle));
    var prior2 = PriorCtx{};
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_post_script(handle, textArg(script), textArg("<prior2>"), PriorCtx.onComplete, &prior2));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_reset_globals(handle));
    try std.testing.expect(prior2.called);
    try std.testing.expect(prior2.status != API_OK);

    var stop2 = StopCtx{ .handle = handle };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_post_script(handle, textArg("1"), textArg("<stop2>"), StopCtx.onComplete, &stop2));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_run_loop(handle));
    try std.testing.expect(stop2.ran);

    var check2_val: u64 = 0;
    var check2_exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(handle, textArg(assert_clean), textArg("<check2>"), null, &check2_val, &check2_exc));
    if (check2_val != 0) _ = c_api.jsbay_value_release(check2_val);
}

test "c_api: failed reset_context OOM rejects later eval and posted scripts without crashing" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const engine = @import("../engine.zig");
    const dispatch = @import("../runtime/dispatch.zig");

    const id = try helpers.createHandle();
    const internal = helpers.internalId(id);

    @import("../c_api_lifecycle.zig").failNextResetContextAllocForTesting();
    try std.testing.expectEqual(c_api.API_OUT_OF_MEMORY, c_api.jsbay_engine_reset_context(id));

    const posted = c_api.jsbay_engine_post_script(id, textArg("globalThis.__after_failed_reset = 1;"), textArg("after-oom.js"), null, null);
    try std.testing.expect(posted != API_OK);
    // Drain whatever the loop would run. A context-less instance must not evaluate.
    engine.runEventLoopOnce(internal);
    _ = dispatch.tickInstance(internal);

    const script_result = engine.evalScript(internal, "1 + 1", "after-oom-script.js");
    defer script_result.deinit(std.heap.c_allocator);
    try std.testing.expect(script_result.result == null);
    try std.testing.expect(script_result.err != null);

    const module_result = engine.evalModule(internal, "export const x = 1;", "after-oom-module.js");
    defer module_result.deinit(std.heap.c_allocator);
    try std.testing.expect(module_result.result == null);
    try std.testing.expect(module_result.err != null);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_destroy(id));
}

test "c_api: fast SSO argument OOM releases the consumed QuickJS exception" {
    if (comptime !@import("../backend.zig").active_traits.uses_quickjs_c_api) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);

    var fn_h: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(id, textArg("(s) => s"), textArg("id.js"), null, &fn_h, &exc));
    defer if (fn_h != 0) {
        _ = c_api.jsbay_value_release(fn_h);
    };

    const Scope = struct {
        eng: u64,
        fn_h: u64,
        hit_oom: bool = false,
        follow_up_ok: bool = false,

        fn run(scope: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            var local_fn: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.fn_h, &local_fn) != API_OK) return API_OK;
            var sso_str: u64 = 0;
            if (c_api.jsbay_local_new_string(scope, textArg("hello"), &sso_str) != API_OK) return API_OK;
            if (c_api.jsbay_engine_set_memory_limit(self.eng, 1) != API_OK) return API_OK;
            var out_val: u64 = 0;
            var out_exc: u64 = 0;
            const status = c_api.jsbay_local_call_1(scope, local_fn, 0, sso_str, &out_val, &out_exc);
            _ = c_api.jsbay_engine_set_memory_limit(self.eng, 0);
            self.hit_oom = status != API_OK;
            var next: u64 = 0;
            var next_exc: u64 = 0;
            const follow = c_api.jsbay_local_evaluate(scope, textArg("1 + 1"), textArg("after-oom.js"), null, &next, &next_exc);
            self.follow_up_ok = follow == API_OK and next_exc == 0;
            return API_OK;
        }
    };
    var scope_ctx = Scope{ .eng = id, .fn_h = fn_h };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, Scope.run, &scope_ctx));
    try std.testing.expect(scope_ctx.hit_oom);
    try std.testing.expect(scope_ctx.follow_up_ok);
}

test "runtime_control: fast deadline rearm keeps abort summaries consistent" {
    const runtime_control = @import("../runtime/runtime_control.zig");
    const instance_map = @import("../runtime/instance_map.zig");
    const registry = @import("../runtime/runtime_control_registry.zig");
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const internal = helpers.internalId(id);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_set_execution_time_limit(id, 60_000));
    const inst = instance_map.getInstance(internal) orelse return error.MissingInstance;
    const armed = runtime_control.trySetExecutionTimeLimitFast(inst, 60_000);
    try std.testing.expect(armed != null);
    const state = inst.control_state orelse return error.MissingControlState;
    const bits = @atomicLoad(u32, &state.fast_abort_bits, .acquire);
    try std.testing.expect((bits & registry.FAST_ABORT_DEADLINE) != 0);
    try std.testing.expect((inst.op_flags.load(.acquire) & instance_map.EngineInstance.OP_FLAG_ABORT) != 0);

    try std.testing.expect(runtime_control.setExecutionTimeLimit(internal, 0));
    try std.testing.expect(runtime_control.trySetExecutionTimeLimitFast(inst, 60_000) == null);
    const cleared = @atomicLoad(u32, &state.fast_abort_bits, .acquire);
    try std.testing.expect((cleared & registry.FAST_ABORT_DEADLINE) == 0);
}

test "async_stack: dropping queued jobs clears debugger metadata" {
    if (comptime !@import("build_options").inspector) return error.SkipZigTest;
    const async_stack = @import("../inspector/async_stack.zig");
    const instance_id: i32 = 91001;
    async_stack.setDepth(instance_id, 1);
    defer async_stack.deinitInstance(instance_id);
    _ = async_stack.onJob(instance_id, 0, "Promise");
    try std.testing.expect(async_stack.hasJobQueueForTesting(instance_id));
    async_stack.dropQueuedJobs(instance_id);
    try std.testing.expect(!async_stack.hasJobQueueForTesting(instance_id));
}

test "jsc: calls with more than 16 arguments and a null sentinel use the instance allocator" {
    if (comptime @import("../backend.zig").active_backend != .jsc) return error.SkipZigTest;
    const engine = @import("../engine.zig");
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    const internal = helpers.internalId(id);
    const result = engine.evalScript(internal, "function f(){ return arguments.length; } f(null,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16)", "jsc-args.js");
    defer result.deinit(std.heap.c_allocator);
    try std.testing.expect(result.err == null);
    try std.testing.expectEqualStrings("17", result.result.?);
}

test "evaluation admission and context snapshots remain safe during concurrent engine destruction" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const admission = @import("../runtime/owner_admission.zig");
    const engine = @import("../engine.zig");
    const instance_map = @import("../runtime/instance_map.zig");

    const Worker = struct {
        internal: i32,
        iterations: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const lease = admission.beginEval(self.internal);
                // Foreign threads must not enter an engine owned by the destroying thread.
                _ = engine.finishEvalEntry(self.internal, lease);
                _ = engine.getContext(self.internal);
                _ = instance_map.snapshotAllocator(self.internal);
                _ = self.iterations.fetchAdd(1, .release);
            }
        }
    };

    for (0..16) |cycle| {
        const handle = try helpers.createHandle();
        const internal = helpers.internalId(handle);

        const expected_allocator = instance_map.getInstance(internal).?.allocator;
        const copied_allocator = instance_map.snapshotAllocator(internal).?;
        if (copied_allocator.ptr != expected_allocator.ptr or copied_allocator.vtable != expected_allocator.vtable) {
            _ = c_api.jsbay_engine_destroy(handle);
            return error.TestUnexpectedResult;
        }

        if (comptime @import("../backend.zig").active_traits.uses_quickjs_c_api) {
            if (cycle % 2 == 1) {
                @import("../c_api_lifecycle.zig").failNextResetContextAllocForTesting();
                const rc = c_api.jsbay_engine_reset_context(handle);
                if (rc != c_api.API_OUT_OF_MEMORY) {
                    _ = c_api.jsbay_engine_destroy(handle);
                    return error.TestUnexpectedResult;
                }
                const lease = admission.beginEval(internal);
                const allowed = lease.allowed;
                _ = engine.finishEvalEntry(internal, lease);
                if (allowed or engine.getContext(internal) != null) {
                    _ = c_api.jsbay_engine_destroy(handle);
                    return error.TestUnexpectedResult;
                }
            }
        }

        var worker = Worker{ .internal = internal };
        const thread = std.Thread.spawn(.{}, Worker.run, .{&worker}) catch |err| {
            _ = c_api.jsbay_engine_destroy(handle);
            return err;
        };
        while (worker.iterations.load(.acquire) == 0) std.atomic.spinLoopHint();
        const destroyed = c_api.jsbay_engine_destroy(handle);
        worker.stop.store(true, .release);
        thread.join();

        try std.testing.expectEqual(API_OK, destroyed);
        const after = admission.beginEval(internal);
        try std.testing.expect(!after.allowed);
        _ = engine.finishEvalEntry(internal, after);
        try std.testing.expect(engine.getContext(internal) == null);
        try std.testing.expect(instance_map.snapshotAllocator(internal) == null);
        try std.testing.expect(instance_map.snapshotContext(internal) == null);
    }
}
