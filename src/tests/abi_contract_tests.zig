//! Public contract tests for centralized ABI status mapping, warm context/global reset, typed Zig scopes, and console edge cases.

const std = @import("std");
const testing = std.testing;
const c_api = @import("../c_api.zig");
const abi_status = @import("../abi/status.zig");
const backend = @import("../backend.zig");
const zig_scope = @import("../zig_scope.zig");

const API_OK = abi_status.API_OK;
const API_INSTANCE_NOT_FOUND = abi_status.API_INSTANCE_NOT_FOUND;
const API_STALE_VALUE = abi_status.API_STALE_VALUE;
const API_UNSUPPORTED = abi_status.API_UNSUPPORTED;

fn utf8(s: []const u8) c_api.Utf8 {
    return .{ .data = s.ptr, .len = s.len };
}

fn evalBool(eng: u64, src: []const u8) !bool {
    const Ctx = struct { src: []const u8, out: bool = false };
    var ctx = Ctx{ .src = src };
    try zig_scope.withTurn(eng, &ctx, struct {
        fn run(s: *zig_scope.Scope, st: *Ctx) anyerror!void {
            const val = try s.eval(st.src, "<contract>");
            st.out = try s.toBool(val);
        }
    }.run);
    return ctx.out;
}

test "abi contract: status module exports match public c_api constants" {
    try testing.expectEqual(c_api.API_OK, abi_status.API_OK);
    try testing.expectEqual(c_api.API_EXCEPTION, abi_status.API_EXCEPTION);
    try testing.expectEqual(c_api.API_INVALID_ARGUMENT, abi_status.API_INVALID_ARGUMENT);
    try testing.expectEqual(c_api.API_WRONG_THREAD, abi_status.API_WRONG_THREAD);
    try testing.expectEqual(c_api.API_INSTANCE_NOT_FOUND, abi_status.API_INSTANCE_NOT_FOUND);
    try testing.expectEqual(c_api.API_STALE_VALUE, abi_status.API_STALE_VALUE);
    try testing.expectEqual(c_api.API_OUT_OF_MEMORY, abi_status.API_OUT_OF_MEMORY);
    try testing.expectEqual(c_api.API_UNSUPPORTED, abi_status.API_UNSUPPORTED);
    try testing.expectEqual(c_api.API_LOOP_FAILED, abi_status.API_LOOP_FAILED);
    try testing.expectEqual(API_STALE_VALUE, c_api.mapScopeError(error.StaleValue));
    try abi_status.statusToScopeError(API_OK);
}

test "abi contract: warm context reset and global snapshot/reset boundary checks" {
    var eng: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    if (comptime !backend.active_traits.uses_quickjs_c_api) {
        try testing.expectEqual(API_UNSUPPORTED, c_api.jsbay_engine_reset_context(eng));
        try testing.expectEqual(API_UNSUPPORTED, c_api.jsbay_engine_snapshot_globals(eng));
        try testing.expectEqual(API_UNSUPPORTED, c_api.jsbay_engine_reset_globals(eng));
        return;
    }

    // Invalid handles are rejected cleanly.
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_reset_context(0));
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_snapshot_globals(0));
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_reset_globals(0));

    // Define a baseline global, snapshot, mutate, then reset_globals.
    try testing.expect(try evalBool(eng, "globalThis.__kept = 100; true"));
    try testing.expectEqual(API_OK, c_api.jsbay_engine_snapshot_globals(eng));

    try testing.expect(try evalBool(eng, "globalThis.__ephemeral = 42; (globalThis.__kept + globalThis.__ephemeral) === 142"));
    try testing.expectEqual(API_OK, c_api.jsbay_engine_reset_globals(eng));

    // __kept remains defined; __ephemeral is gone.
    try testing.expect(try evalBool(eng, "typeof globalThis.__kept === 'number' && typeof globalThis.__ephemeral === 'undefined'"));

    // Full warm context reset clears even baseline globals and invalidates pre-reset retained handles.
    var pre_reset_obj: u64 = 0;
    var out_exc: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(eng, utf8("({ a: 1 })"), utf8("<contract>"), null, &pre_reset_obj, &out_exc));
    try testing.expectEqual(API_OK, c_api.jsbay_engine_reset_context(eng));
    try testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(pre_reset_obj));
    try testing.expect(try evalBool(eng, "typeof globalThis.__kept === 'undefined'"));
}

test "abi contract: zig_scope propagates user errors and JS exceptions" {
    var eng: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    const CustomErr = error{Boom};
    const res = zig_scope.withLocalScope(eng, {}, struct {
        fn run(_: *zig_scope.Scope, _: void) anyerror!void {
            return CustomErr.Boom;
        }
    }.run);
    try testing.expectError(CustomErr.Boom, res);

    var got_exception = false;
    try zig_scope.withTurn(eng, &got_exception, struct {
        fn run(s: *zig_scope.Scope, flag: *bool) anyerror!void {
            _ = s.eval("throw new Error('boom')", "<contract>") catch |err| {
                try testing.expectEqual(zig_scope.ScopeError.Exception, err);
                try testing.expect(s.last_exception != 0);
                flag.* = true;
                return;
            };
            return error.ExpectedException;
        }
    }.run);
    try testing.expect(got_exception);
}

test "abi contract: console timers, assert, and circular object fallback do not throw" {
    // console.time/timeEnd/assert are provided by the shared QuickJS console; other backends expose host-defined consoles.
    if (comptime !backend.active_traits.uses_quickjs_c_api) return error.SkipZigTest;

    var eng: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    const script = "console.time('t1'); console.timeEnd('t1'); console.timeEnd('missing_timer'); console.assert(true, 'ignored'); console.assert(false); console.assert(false, 'detail', 123); const cyc = {}; cyc.self = cyc; console.log('circular:', cyc); true";
    try testing.expect(try evalBool(eng, script));
}

test "abi contract: shared C boundary helpers validate strings and limit structs" {
    const common = @import("../c_api_common.zig");
    try testing.expectEqualStrings("", common.checkedUtf8(.{ .data = null, .len = 0 }).?);
    try testing.expect(common.checkedUtf8(.{ .data = null, .len = 3 }) == null);
    try testing.expectEqualStrings("abc", common.checkedUtf8(utf8("abc")).?);
    try testing.expect(common.noEmbeddedNul("plain"));
    try testing.expect(!common.noEmbeddedNul("a\x00b"));

    // A null limits pointer means defaults; a truncated struct is rejected instead of read past its end.
    try testing.expect(common.limitsFromC(null) != null);
    var short = std.mem.zeroes(common.ResourceLimitsC);
    short.struct_size = @sizeOf(common.ResourceLimitsC) - 1;
    try testing.expect(common.limitsFromC(&short) == null);
    var full = std.mem.zeroes(common.ResourceLimitsC);
    full.struct_size = @sizeOf(common.ResourceLimitsC);
    full.max_timers = 7;
    try testing.expectEqual(@as(@TypeOf(full.max_timers), 7), common.limitsFromC(&full).?.max_timers);
}

test "abi contract: double release reports stale and destroyed engines reject evaluation" {
    var eng: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_create(null, &eng));
    var obj: u64 = 0;
    var exc: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_evaluate(eng, utf8("({ v: 1 })"), utf8("<contract>"), null, &obj, &exc));
    try testing.expectEqual(API_OK, c_api.jsbay_value_release(obj));
    try testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(obj));
    try testing.expectEqual(API_OK, c_api.jsbay_engine_destroy(eng));
    var after: u64 = 0;
    try testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_evaluate(eng, utf8("1"), utf8("<contract>"), null, &after, &exc));
    try testing.expectEqual(@as(u64, 0), after);
}
