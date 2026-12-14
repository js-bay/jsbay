//! Regression tests for boundary clamping, SSO validation, and teardown pin cleanup.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const value_mod = @import("../value/root.zig");
const buffers = @import("../value/buffers.zig");
const api_value = @import("../abi/api_value.zig");
const packed_value_bytes = @import("../abi/packed_value_bytes.zig");
const sso_api = @import("../abi/sso_api.zig");
const helpers = @import("test_helpers.zig");

const ActiveEngine = backend.ActiveEngine;

fn hMapOrSetSize(_: i32, args: value_mod.NativeArgs) value_mod.NativeResult {
    return if (args.mapOrSetSize(0)) |sz| .{ .number = @floatFromInt(sz) } else .null_val;
}

fn hToInt32(_: i32, args: value_mod.NativeArgs) value_mod.NativeResult {
    return if (args.toInt32(0)) |n| .{ .number = @floatFromInt(n) } else .null_val;
}

test "regression: out-of-range float properties return null instead of trapping on @intFromFloat" {
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            value_mod.registerFunction(id, null, "mapOrSetSize", hMapOrSetSize);
            value_mod.registerFunction(id, null, "toInt32Arg", hToInt32);
            try expectEvalStr(id, "String(mapOrSetSize({ size: 1e20 }))", "null");
            try expectEvalStr(id, "String(mapOrSetSize({ size: -1 }))", "null");
            try expectEvalStr(id, "String(toInt32Arg(1e12))", "-727379968");

            const ctx = engine.getContext(id) orelse return error.MissingContext;
            try helpers.evalOk(id, "globalThis.l = { length: 1e20 };");
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const len_obj = ActiveEngine.getPropertyVal(ctx, global, "l") orelse return error.MissingProp;
            defer ActiveEngine.freeValue(ctx, len_obj);
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                try testing.expectEqual(@as(?u32, null), ActiveEngine.getLength(ctx, len_obj));
            } else {
                _ = ActiveEngine.getLength(ctx, len_obj);
            }

            // Spike backends read native C++ slot sizes/timestamps directly instead of user-shadowed properties.
            if (comptime !backend.isSpikeBackend(backend.active_backend)) {
                try helpers.evalOk(id, "globalThis.m = new Map(); Object.defineProperty(globalThis.m, 'size', { value: 1e30 });");
                try helpers.evalOk(id, "globalThis.s = new Set(); Object.defineProperty(globalThis.s, 'size', { value: 1e30 });");
                try helpers.evalOk(id, "globalThis.d = new Date(0); globalThis.d.getTime = () => 1e30;");

                const m = ActiveEngine.getPropertyVal(ctx, global, "m") orelse return error.MissingProp;
                defer ActiveEngine.freeValue(ctx, m);
                try testing.expectEqual(@as(?usize, null), ActiveEngine.mapSize(ctx, m));

                const s = ActiveEngine.getPropertyVal(ctx, global, "s") orelse return error.MissingProp;
                defer ActiveEngine.freeValue(ctx, s);
                try testing.expectEqual(@as(?usize, null), ActiveEngine.setSize(ctx, s));

                const d = ActiveEngine.getPropertyVal(ctx, global, "d") orelse return error.MissingProp;
                defer ActiveEngine.freeValue(ctx, d);
                try testing.expectEqual(@as(?i64, null), ActiveEngine.toDateMs(ctx, d));
            }
        }
    }.run);
}

fn expectEvalStr(id: i32, script: []const u8, expected: []const u8) !void {
    const res = engine.evalScript(id, script, "<reg>");
    defer helpers.freeEvalResult(res);
    if (res.err != null) return error.JSException;
    const s = res.result orelse return error.NoResult;
    try testing.expectEqualStrings(expected, s);
}

test "regression: forged invalid UTF-8 SSO tag is rejected as stale across C ABI" {
    const forged_sso: u64 = 0xFFFF_FFFF_FFFF_FFFF;

    var out_bytes: c_api.Bytes = .{ .data = null, .len = 0 };
    var out_exc: u64 = 0;
    try testing.expectEqual(@as(c_int, 5), c_api.jsbay_value_to_utf8(forged_sso, &out_bytes, &out_exc));
    try testing.expect(out_bytes.data == null);

    var out_u16: c_api.Utf16Buffer = .{ .data = null, .len = 0 };
    try testing.expectEqual(@as(c_int, 5), c_api.jsbay_value_to_utf16(forged_sso, &out_u16, &out_exc));
    try testing.expect(out_u16.data == null);

    const Sso = sso_api.Operations(.{ .ok = 0, .invalid_argument = 2, .stale_value = 5 });
    var buf: [6]u8 = undefined;
    var out_len: usize = 99;
    try testing.expectEqual(@as(c_int, 5), Sso.toUtf8(forged_sso, &buf, &out_len));
    try testing.expectEqual(@as(usize, 0), out_len);

    var dup_buf: [16]u8 = undefined;
    try testing.expectEqual(packed_value_bytes.PackedDupResult.stale, packed_value_bytes.packedDupBytes(forged_sso, 1, backend.active_backend, &dup_buf));
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    try testing.expect(api_value.takeOwnedOrSynthesize(id, forged_sso) == null);
    var obj: u64 = 0;
    var exc: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(id, .{ .data = "({})", .len = 4 }, .{ .data = "<reg>", .len = 5 }, null, &obj, &exc));
    defer _ = c_api.jsbay_value_release(obj);
    try testing.expectEqual(@as(c_int, 5), c_api.jsbay_value_set(obj, .{ .data = "k", .len = 1 }, forged_sso, &exc));
}

test "regression: buffers.dropInstance clears pin_counts on engine teardown" {
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{}));
    const ctx = engine.getContext(id) orelse return error.MissingContext;
    try helpers.evalOk(id, "globalThis.ab = new ArrayBuffer(16);");
    const global = ActiveEngine.getGlobalObject(ctx);
    const ab = ActiveEngine.getPropertyVal(ctx, global, "ab") orelse return error.MissingProp;
    try testing.expect(buffers.pin(id, ab));
    try testing.expect(buffers.isPinned(id, ab));
    ActiveEngine.freeValue(ctx, ab);
    ActiveEngine.freeValue(ctx, global);
    engine.destroy(id);

    // After teardown, reusing the same instance id must start with zero stale pins.
    try testing.expect(engine.create(id, .{}));
    defer engine.destroy(id);
    const ctx2 = engine.getContext(id) orelse return error.MissingContext;
    try helpers.evalOk(id, "globalThis.ab2 = new ArrayBuffer(16);");
    const global2 = ActiveEngine.getGlobalObject(ctx2);
    defer ActiveEngine.freeValue(ctx2, global2);
    const ab2 = ActiveEngine.getPropertyVal(ctx2, global2, "ab2") orelse return error.MissingProp;
    defer ActiveEngine.freeValue(ctx2, ab2);
    try testing.expect(!buffers.isPinned(id, ab2));
}
