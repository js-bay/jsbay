//! Regression tests for boundary clamping, SSO validation, and teardown pin cleanup.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const value_mod = @import("../value/root.zig");
const buffers = @import("../value/buffers.zig");
const api_value = @import("../abi/api_value.zig");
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
                if (comptime backend.isJsvmBackend(backend.active_backend)) {
                    // JSVM reads internal [[DateValue]] directly rather than calling the overridden getTime method.
                    try testing.expectEqual(@as(?i64, 0), ActiveEngine.toDateMs(ctx, d));
                } else {
                    try testing.expectEqual(@as(?i64, null), ActiveEngine.toDateMs(ctx, d));
                }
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
