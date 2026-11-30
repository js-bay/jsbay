//! QuickJS UTF-16 conversion must read concatenated string values correctly.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const helpers = @import("test_helpers.zig");

const ActiveEngine = backend.ActiveEngine;

test "QuickJS UTF-16 rope conversion returns concatenated code units" {
    if (!backend.isQuickJsApiBackend(backend.active_backend) or backend.active_backend != .quickjs) return error.SkipZigTest;

    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            const ctx = @import("../engine.zig").getContext(id) orelse return error.NoContext;
            try helpers.evalOk(id, "globalThis.__utf16_rope = 'x'.repeat(9000) + '\\u{1f642}' + 'z';");
            const global = ActiveEngine.getGlobalObject(ctx);
            defer ActiveEngine.freeValue(ctx, global);
            const value = ActiveEngine.getPropertyVal(ctx, global, "__utf16_rope") orelse return error.MissingValue;
            defer ActiveEngine.freeValue(ctx, value);

            const actual = backend.ActiveEngineModule.value.valueToUtf16Alloc(testing.allocator, ctx, value) orelse return error.NoUtf16;
            defer testing.allocator.free(actual);
            var expected: [9003]u16 = undefined;
            @memset(expected[0..9000], 'x');
            expected[9000] = 0xd83d;
            expected[9001] = 0xde42;
            expected[9002] = 'z';
            try testing.expectEqualSlices(u16, &expected, actual);
        }
    }.run);
}
