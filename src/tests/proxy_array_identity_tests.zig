//! Public value_type classifies only native arrays. Proxies remain objects so classification cannot resolve a revoked Proxy or observe its target.

const testing = @import("std").testing;
const c_api = @import("../c_api.zig");

const api_ok: c_int = 0;
const kind_object: c_int = 5;
const kind_array: c_int = 6;

fn evalKind(id: i32, source: []const u8) !c_int {
    const Ctx = struct {
        source: []const u8,
        kind: c_int = -1,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var val: u64 = 0;
            var exc: u64 = 0;
            const st = c_api.jsbay_local_evaluate(scope, .{ .data = self.source.ptr, .len = self.source.len }, .{ .data = "proxy-array.js", .len = 14 }, null, &val, &exc);
            if (st != api_ok or exc != 0) return 2;
            return c_api.jsbay_local_type(scope, val, &self.kind);
        }
    };
    var ctx = Ctx{ .source = source };
    try testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    return ctx.kind;
}

fn expectKind(id: i32, source: []const u8, expected: c_int) !void {
    try testing.expectEqual(expected, try evalKind(id, source));
}

test "value_type keeps array proxies and revoked proxies as objects" {
    const id = @import("test_helpers.zig").nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    try expectKind(id, "[]", kind_array);
    try expectKind(id, "new Proxy([], {})", kind_object);
    try expectKind(id, "(()=>{const pair=Proxy.revocable([], {});pair.revoke();return pair.proxy})()", kind_object);

    const Check = struct {
        result: bool = false,
        number: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var v1: u64 = 0;
            var v2: u64 = 0;
            var exc: u64 = 0;
            const s1 = "Array.isArray(new Proxy([], {}))";
            const s2 = "40 + 2";
            if (c_api.jsbay_local_evaluate(scope, .{ .data = s1.ptr, .len = s1.len }, .{ .data = "proxy-array.js", .len = 14 }, null, &v1, &exc) != api_ok or exc != 0) return 2;
            if (c_api.jsbay_local_to_bool(scope, v1, &self.result) != api_ok) return 2;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = s2.ptr, .len = s2.len }, .{ .data = "proxy-array.js", .len = 14 }, null, &v2, &exc) != api_ok or exc != 0) return 2;
            return c_api.jsbay_local_to_number(scope, v2, &self.number);
        }
    };
    var check = Check{};
    try testing.expectEqual(api_ok, c_api.jsbay_engine_with_turn(id, Check.run, &check));
    try testing.expect(check.result);
    try testing.expectEqual(@as(f64, 42), check.number);
}
