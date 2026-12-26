//! JSC typed text conversion must fail before a failed UTF-16 allocation can turn a requested key into the empty string.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");

const api_ok: c_int = 0;
const api_out_of_memory: c_int = 6;

test "JSC typed text conversion OOM does not read or write the empty key" {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return error.SkipZigTest;
    const helpers = @import("test_helpers.zig");
    const common = @import("../backend/jsc/common.zig");
    const eng = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(eng);
    const id = helpers.internalId(eng);
    {
        const ctx = engine.getContext(id) orelse return error.MissingContext;
        common.failNextTypedStringForTesting();
        try testing.expect(backend.ActiveEngine.newStringVal(ctx, "x") == null);

        const TurnBody = struct {
            err: ?anyerror = null,
            fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                const s: *@This() = @ptrCast(@alignCast(raw.?));
                var object: u64 = 0;
                const marker: u64 = 0xFFF8000000000007;
                var value: u64 = 0;
                var exception: u64 = 0;
                if (c_api.jsbay_local_new_object(scope, &object) != api_ok or
                    c_api.jsbay_local_set(scope, object, .{ .data = "", .len = 0 }, marker, &exception) != api_ok)
                {
                    s.err = error.TestUnexpectedResult;
                    return api_ok;
                }

                common.failNextTypedStringForTesting();
                if (common.jsStringFromSlice("x") != null) {
                    s.err = error.TestUnexpectedResult;
                    return api_ok;
                }

                common.failNextTypedStringForTesting();
                testing.expectEqual(api_out_of_memory, c_api.jsbay_local_get(scope, object, .{ .data = "x", .len = 1 }, &value, &exception)) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), value) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), exception) catch |e| {
                    s.err = e;
                    return api_ok;
                };

                {
                    testing.expectEqual(api_ok, c_api.jsbay_local_get(scope, object, .{ .data = "", .len = 0 }, &value, &exception)) catch |e| {
                        s.err = e;
                        return api_ok;
                    };
                    var number: f64 = 0;
                    testing.expectEqual(api_ok, c_api.jsbay_local_to_number(scope, value, &number)) catch |e| {
                        s.err = e;
                        return api_ok;
                    };
                    testing.expectEqual(@as(f64, 7), number) catch |e| {
                        s.err = e;
                        return api_ok;
                    };
                }
                value = 0;

                common.failNextTypedStringForTesting();
                testing.expectEqual(api_out_of_memory, c_api.jsbay_local_set(scope, object, .{ .data = "x", .len = 1 }, marker, &exception)) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), exception) catch |e| {
                    s.err = e;
                    return api_ok;
                };

                {
                    testing.expectEqual(api_ok, c_api.jsbay_local_get(scope, object, .{ .data = "", .len = 0 }, &value, &exception)) catch |e| {
                        s.err = e;
                        return api_ok;
                    };
                    var number: f64 = 0;
                    testing.expectEqual(api_ok, c_api.jsbay_local_to_number(scope, value, &number)) catch |e| {
                        s.err = e;
                        return api_ok;
                    };
                    testing.expectEqual(@as(f64, 7), number) catch |e| {
                        s.err = e;
                        return api_ok;
                    };
                }
                value = 0;

                common.failNextTypedStringForTesting();
                testing.expectEqual(api_out_of_memory, c_api.jsbay_local_new_json(scope, .{ .data = "{}", .len = 2 }, &value, &exception)) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), value) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), exception) catch |e| {
                    s.err = e;
                    return api_ok;
                };

                common.failNextTypedStringForTesting();
                testing.expectEqual(api_out_of_memory, c_api.jsbay_local_new_error(scope, .{ .data = "x", .len = 1 }, &value)) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), value) catch |e| {
                    s.err = e;
                    return api_ok;
                };

                common.failNextTypedStringForTesting();
                testing.expectEqual(api_out_of_memory, c_api.jsbay_local_new_string(scope, .{ .data = "xxxxxxx", .len = 7 }, &value)) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expectEqual(@as(u64, 0), value) catch |e| {
                    s.err = e;
                    return api_ok;
                };

                testing.expectEqual(api_ok, c_api.jsbay_local_new_string(scope, .{ .data = "", .len = 0 }, &value)) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                testing.expect(value != 0) catch |e| {
                    s.err = e;
                    return api_ok;
                };
                return api_ok;
            }
        };
        var body = TurnBody{};
        try testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(eng, TurnBody.run, &body));
        if (body.err) |e| return e;

        const empty = common.jsStringFromSlice("") orelse return error.MissingEmptyString;
        defer common.jsc.JSStringRelease(empty);
    }
}
