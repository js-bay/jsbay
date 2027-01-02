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

test "abi contract: reset_globals succeeds under 1-byte memory limit and deletes request globals" {
    if (comptime !backend.active_traits.uses_quickjs_c_api) return error.SkipZigTest;

    var eng: u64 = 0;
    try testing.expectEqual(API_OK, c_api.jsbay_engine_create(null, &eng));
    defer _ = c_api.jsbay_engine_destroy(eng);

    try testing.expect(try evalBool(eng, "globalThis.__baseline = 100; globalThis.__baseSyms = Object.getOwnPropertySymbols(globalThis).length; true"));
    try testing.expectEqual(API_OK, c_api.jsbay_engine_snapshot_globals(eng));

    try testing.expect(try evalBool(eng,
        \\(function () {
        \\    for (var i = 0; i < 40; i++) globalThis['__req_' + i] = { n: i, arr: [i, i + 1] };
        \\    globalThis.__captured = 99;
        \\    globalThis.__reader = function () { return __captured; };
        \\    globalThis.__sym = Symbol('req');
        \\    globalThis[globalThis.__sym] = 'secret';
        \\    return globalThis.__reader() === 99;
        \\})()
    ));

    // Force OOM on every new JS heap allocation before calling reset_globals.
    try testing.expectEqual(API_OK, c_api.jsbay_engine_set_memory_limit(eng, 1));
    const reset_rc = c_api.jsbay_engine_reset_globals(eng);
    try testing.expectEqual(API_OK, c_api.jsbay_engine_set_memory_limit(eng, 0));
    try testing.expectEqual(API_OK, reset_rc);

    try testing.expect(try evalBool(eng,
        \\globalThis.__baseline === 100 &&
        \\typeof globalThis.__req_0 === 'undefined' &&
        \\typeof globalThis.__req_39 === 'undefined' &&
        \\typeof globalThis.__captured === 'undefined' &&
        \\typeof globalThis.__reader === 'undefined' &&
        \\typeof globalThis.__sym === 'undefined' &&
        \\Object.getOwnPropertySymbols(globalThis).length === globalThis.__baseSyms
    ));

    // Non-configurable request globals still return API_INVALID_ARGUMENT without allocating, while configurable globals are deleted.
    try testing.expect(try evalBool(eng,
        \\Object.defineProperty(globalThis, '__pinned', { value: 7, configurable: false });
        \\globalThis.__ephemeral = 8;
        \\true
    ));
    try testing.expectEqual(API_OK, c_api.jsbay_engine_set_memory_limit(eng, 1));
    const pinned_rc = c_api.jsbay_engine_reset_globals(eng);
    try testing.expectEqual(API_OK, c_api.jsbay_engine_set_memory_limit(eng, 0));
    try testing.expectEqual(abi_status.API_INVALID_ARGUMENT, pinned_rc);
    try testing.expect(try evalBool(eng, "globalThis.__pinned === 7 && typeof globalThis.__ephemeral === 'undefined'"));
}

const ResetGlobalsZeroAllocTests = if (backend.isQuickJsApiBackend(backend.active_backend)) struct {
    const m = backend.ActiveEngineModule;
    const qjs = m.qjs;
    const c = m.c_api;

    fn unwrap(comptime T: type) type {
        return switch (@typeInfo(T)) {
            .optional => |info| unwrap(info.child),
            .pointer => |info| unwrap(info.child),
            else => T,
        };
    }
    fn Param(comptime field: []const u8, comptime index: usize) type {
        const info = @typeInfo(unwrap(@FieldType(qjs.JSMallocFunctions, field))).@"fn";
        if (@hasField(@TypeOf(info), "param_types")) return info.param_types[index].?;
        return info.params[index].type.?;
    }

    const CountingAllocator = struct {
        fail_all: bool = false,
        alloc_calls: usize = 0,
        live: usize = 0,
        live_bytes: usize = 0,

        const header = 16;

        fn from(owner: anytype) *CountingAllocator {
            if (comptime backend.active_backend == .quickjs) {
                const ms: *qjs.JSMallocState = @ptrCast(@alignCast(owner));
                return @ptrCast(@alignCast(ms.@"opaque".?));
            }
            return @ptrCast(@alignCast(owner.?));
        }

        fn prefix(ptr: anytype) *usize {
            const bytes: [*]u8 = @ptrCast(@constCast(ptr));
            return @ptrCast(@alignCast(bytes - header));
        }

        fn account(owner: anytype, old_size: usize, new_size: usize, added: bool, removed: bool) void {
            if (comptime backend.active_backend == .quickjs) {
                const s: *qjs.JSMallocState = @ptrCast(@alignCast(owner));
                s.malloc_size = s.malloc_size - old_size + new_size;
                if (added) s.malloc_count += 1;
                if (removed) s.malloc_count -= 1;
            }
        }

        fn allocate(owner: anytype, size: usize) ?*anyopaque {
            const self = from(owner);
            self.alloc_calls += 1;
            if (self.fail_all) return null;
            const raw = std.c.malloc(size + header) orelse return null;
            const bytes: [*]u8 = @ptrCast(raw);
            const ptr: *anyopaque = @ptrCast(bytes + header);
            prefix(ptr).* = size;
            self.live += 1;
            self.live_bytes += size;
            account(owner, 0, size, true, false);
            return ptr;
        }

        fn release(owner: anytype, ptr: ?*anyopaque) void {
            const p = ptr orelse return;
            const self = from(owner);
            const base: [*]u8 = @ptrCast(prefix(p));
            account(owner, prefix(p).*, 0, false, true);
            self.live -= 1;
            self.live_bytes -= prefix(p).*;
            std.c.free(base);
        }

        fn malloc(owner: Param("js_malloc", 0), size: usize) callconv(.c) ?*anyopaque {
            return allocate(owner, size);
        }
        fn calloc(owner: ?*anyopaque, count: usize, size: usize) callconv(.c) ?*anyopaque {
            const total = std.math.mul(usize, count, size) catch return null;
            const ptr = allocate(owner, total) orelse return null;
            const bytes: [*]u8 = @ptrCast(ptr);
            @memset(bytes[0..total], 0);
            return ptr;
        }
        fn free(owner: Param("js_free", 0), ptr: Param("js_free", 1)) callconv(.c) void {
            release(owner, ptr);
        }
        fn realloc(owner: Param("js_realloc", 0), ptr: Param("js_realloc", 1), size: usize) callconv(.c) ?*anyopaque {
            const p = ptr orelse return if (size == 0) null else allocate(owner, size);
            if (size == 0 and backend.active_backend == .quickjs) {
                release(owner, p);
                return null;
            }
            const self = from(owner);
            self.alloc_calls += 1;
            if (self.fail_all) return null;
            const base: [*]u8 = @ptrCast(prefix(p));
            const old_size = prefix(p).*;
            const raw = std.c.realloc(base, size + header) orelse return null;
            const bytes: [*]u8 = @ptrCast(raw);
            const result: *anyopaque = @ptrCast(bytes + header);
            prefix(result).* = size;
            const self_bytes = from(owner);
            self_bytes.live_bytes = self_bytes.live_bytes - old_size + size;
            account(owner, old_size, size, false, false);
            return result;
        }
        fn usable(ptr: Param("js_malloc_usable_size", 0)) callconv(.c) usize {
            const p = ptr orelse return 0;
            return prefix(p).*;
        }

        const functions: qjs.JSMallocFunctions = blk: {
            var f: qjs.JSMallocFunctions = std.mem.zeroes(qjs.JSMallocFunctions);
            f.js_malloc = malloc;
            f.js_free = free;
            f.js_realloc = realloc;
            f.js_malloc_usable_size = usable;
            if (@hasField(qjs.JSMallocFunctions, "js_calloc")) f.js_calloc = calloc;
            break :blk f;
        };
    };

    fn evalOkRaw(ctx: ?*qjs.JSContext, source: [:0]const u8) !void {
        const res = qjs.JS_Eval(ctx, source.ptr, source.len, "<reset-oom>", qjs.JS_EVAL_TYPE_GLOBAL);
        defer c.jsbay_qjs_JS_FreeValue(ctx, res);
        if (c.jsIsException(res)) return error.JSException;
    }

    test "abi contract: jsbay_qjs_reset_globals performs zero heap allocations and leaks nothing" {
        var alloc: CountingAllocator = .{};
        {
            const rt = qjs.JS_NewRuntime2(&CountingAllocator.functions, &alloc) orelse return error.NoRuntime;
            defer qjs.JS_FreeRuntime(rt);
            const ctx = qjs.JS_NewContext(rt) orelse return error.NoContext;
            defer qjs.JS_FreeContext(ctx);

            try evalOkRaw(ctx, "globalThis.__keep = 777; globalThis.__baseSyms = Object.getOwnPropertySymbols(globalThis).length;");
            var snap_atoms: ?[*]u32 = null;
            var snap_len: usize = 0;
            try testing.expectEqual(@as(c_int, 0), c.jsbay_qjs_snapshot_globals(ctx, &snap_atoms, &snap_len));
            defer c.jsbay_qjs_free_global_snapshot(ctx, snap_atoms, snap_len);

            // Repeat multiple cycles with enough globals to exceed QuickJS's compaction threshold and exercise captured global vars.
            for (0..3) |_| {
                try evalOkRaw(ctx,
                    \\(function () {
                    \\    for (var i = 0; i < 50; i++) globalThis['__g_' + i] = { idx: i, text: 'payload-' + i };
                    \\    globalThis.__v0 = 1; globalThis.__v1 = 2; globalThis.__v2 = 3;
                    \\    globalThis.__v3 = 4; globalThis.__v4 = 5; globalThis.__v5 = 6;
                    \\    globalThis.__closures = [
                    \\        function () { return __v0 + __v1; },
                    \\        function () { return __v2 + __v3; },
                    \\        function () { return __v4 + __v5; },
                    \\    ];
                    \\    globalThis[Symbol('req')] = 42;
                    \\})();
                );

                alloc.alloc_calls = 0;
                alloc.fail_all = true;
                const rc = c.jsbay_qjs_reset_globals(ctx, snap_atoms, snap_len);
                alloc.fail_all = false;
                try testing.expectEqual(@as(c_int, 0), rc);
                try testing.expectEqual(@as(usize, 0), alloc.alloc_calls);

                const pending = qjs.JS_HasException(ctx);
                const has_exc = if (@TypeOf(pending) == bool) pending else pending != 0;
                try testing.expect(!has_exc);

                try evalOkRaw(ctx,
                    \\if (globalThis.__keep !== 777) throw new Error('lost baseline');
                    \\if ('__g_0' in globalThis || '__g_49' in globalThis) throw new Error('request global leaked');
                    \\if ('__v0' in globalThis || '__closures' in globalThis) throw new Error('captured var leaked');
                    \\if (Object.getOwnPropertySymbols(globalThis).length !== globalThis.__baseSyms) throw new Error('symbol global leaked');
                );
            }
        }
        try testing.expectEqual(@as(usize, 0), alloc.live);
    }

    test "abi contract: repeated reset_globals keeps global shape memory bounded" {
        var alloc: CountingAllocator = .{};
        {
            const rt = qjs.JS_NewRuntime2(&CountingAllocator.functions, &alloc) orelse return error.NoRuntime;
            defer qjs.JS_FreeRuntime(rt);
            const ctx = qjs.JS_NewContext(rt) orelse return error.NoContext;
            defer qjs.JS_FreeContext(ctx);

            try evalOkRaw(ctx, "globalThis.__keep = 777; globalThis.__keepObj = { a: 1, b: 2 };");
            var snap_atoms: ?[*]u32 = null;
            var snap_len: usize = 0;
            try testing.expectEqual(@as(c_int, 0), c.jsbay_qjs_snapshot_globals(ctx, &snap_atoms, &snap_len));
            defer c.jsbay_qjs_free_global_snapshot(ctx, snap_atoms, snap_len);

            var baseline_bytes: usize = 0;
            var cycle: usize = 0;
            while (cycle < 2000) : (cycle += 1) {
                var buf: [161]u8 = undefined;
                const source = try std.fmt.bufPrint(&buf,
                    \\(function () {{
                    \\  globalThis['__cycle_{d}_a'] = {d};
                    \\  globalThis['__cycle_{d}_b'] = {{ n: {d} }};
                    \\  globalThis['__cycle_{d}_c'] = 'x';
                    \\}})();
                , .{ cycle, cycle, cycle, cycle, cycle });
                buf[source.len] = 0;
                try evalOkRaw(ctx, buf[0..source.len :0]);
                try testing.expectEqual(@as(c_int, 0), c.jsbay_qjs_reset_globals(ctx, snap_atoms, snap_len));
                try evalOkRaw(ctx, "if (globalThis.__keep !== 777 || globalThis.__keepObj.a !== 1 || globalThis.__keepObj.b !== 2) throw new Error('snapshot global lost');");
                if (cycle == 20) {
                    qjs.JS_RunGC(rt);
                    baseline_bytes = alloc.live_bytes;
                    // Keep the remaining cycles under a tight cap so unbounded shape growth fails instead of merely growing slowly.
                    qjs.JS_SetMemoryLimit(rt, baseline_bytes + 64 * 1024);
                }
                if (cycle == 1999) {
                    qjs.JS_RunGC(rt);
                    // Distinct names are interned, so atom storage can grow. The global shape and property array must not grow with the number of cycles.
                    try testing.expect(alloc.live_bytes < baseline_bytes + 64 * 1024);
                }
            }
            qjs.JS_SetMemoryLimit(rt, 0);
            try evalOkRaw(ctx, "if (globalThis.__keep !== 777 || Object.keys(globalThis).indexOf('__cycle_1999_a') >= 0) throw new Error('reset left request globals');");
        }
        try testing.expectEqual(@as(usize, 0), alloc.live);
    }
} else struct {};

comptime {
    _ = ResetGlobalsZeroAllocTests;
}
