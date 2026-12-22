const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const helpers = @import("test_helpers.zig");

const ok: c_int = 0;
const invalid: c_int = 2;

fn evaluate(id: i32, source: []const u8, out: *u64) !void {
    var exception: u64 = 0;
    try testing.expectEqual(ok, c_api.jsbay_engine_evaluate(id, .{ .data = source.ptr, .len = source.len }, .{ .data = "copy.js", .len = 7 }, null, out, &exception));
    try testing.expectEqual(@as(u64, 0), exception);
}

fn expectInvalid(id: i32, value: u64) !void {
    const Ctx = struct {
        value: u64,
        status: c_int = -1,
        out_len: usize = 99,
        exception: u64 = 99,
        canary: [4]u8 = .{ 0xaa, 0xbb, 0xcc, 0xdd },
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.value, &lv) != ok) return 2;
            self.status = c_api.jsbay_local_copy_buffer_into(scope, lv, &self.canary, self.canary.len, &self.out_len, &self.exception);
            return ok;
        }
    };
    var ctx = Ctx{ .value = value };
    try testing.expectEqual(ok, c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    try testing.expectEqual(invalid, ctx.status);
    try testing.expect(ctx.out_len == 0 and ctx.exception == 0);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb, 0xcc, 0xdd }, &ctx.canary);
}

fn expectBytes(id: i32, value: u64, expected: []const u8) !void {
    const Ctx = struct {
        value: u64,
        expected: []const u8,
        err: ?anyerror = null,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.value, &lv) != ok) {
                self.err = error.TestUnexpectedResult;
                return ok;
            }
            var buf: [64]u8 = undefined;
            var out_len: usize = 0;
            var exception: u64 = 99;
            const st = c_api.jsbay_local_copy_buffer_into(scope, lv, &buf, buf.len, &out_len, &exception);
            if (st != ok or exception != 0) {
                self.err = error.TestUnexpectedResult;
                return ok;
            }
            testing.expectEqualSlices(u8, self.expected, buf[0..out_len]) catch |e| {
                self.err = e;
            };
            return ok;
        }
    };
    var ctx = Ctx{ .value = value, .expected = expected };
    try testing.expectEqual(ok, c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    if (ctx.err) |e| return e;
}

test "JSC copy buffer rejects genuinely detached buffers without mutable hooks" {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return;
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    var ab: u64 = 0;
    var ta: u64 = 0;
    var dv: u64 = 0;
    var zero_ab: u64 = 0;
    var zero_ta: u64 = 0;
    var sub: u64 = 0;
    defer {
        for ([_]*u64{ &ab, &ta, &dv, &zero_ab, &zero_ta, &sub }) |value| {
            if (value.* != 0) _ = c_api.jsbay_value_release(value.*);
        }
    }

    const setup =
        "globalThis.ab=new ArrayBuffer(4);globalThis.ta=new Uint8Array(ab);globalThis.dv=new DataView(ab);ta.set([1,2,3,4]);" ++
        "globalThis.live=new ArrayBuffer(4);new Uint8Array(live).set([5,6,7,8]);globalThis.sub=new Uint8Array(live,1,2);" ++
        "globalThis.zero_ab=new ArrayBuffer(0);globalThis.zero_ta=new Uint8Array(0);ab.transfer();" ++
        "TypeError.prototype.name='spoofed';globalThis.TypeError=function(){throw new Error('spoofed')};globalThis.ab";
    try evaluate(id, setup, &ab);
    try evaluate(id, "ta", &ta);
    try evaluate(id, "dv", &dv);
    try evaluate(id, "zero_ab", &zero_ab);
    try evaluate(id, "zero_ta", &zero_ta);
    try evaluate(id, "sub", &sub);

    try expectInvalid(id, ab);
    try expectInvalid(id, ta);
    try expectInvalid(id, dv);
    try expectBytes(id, zero_ab, "");
    try expectBytes(id, zero_ta, "");
    try expectBytes(id, sub, &.{ 6, 7 });
}

test "JSC C-created empty ArrayBuffer is attached and copyable" {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return;
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const TurnSetup = struct {
        err: ?anyerror = null,
        number: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var zero: u64 = 0;
            var global: u64 = 0;
            var exception: u64 = 0;
            var buf: [8]u8 = undefined;
            var out_len: usize = 99;
            if (c_api.jsbay_local_new_array_buffer(scope, null, 0, &zero) != ok or
                zero == 0 or
                c_api.jsbay_local_copy_buffer_into(scope, zero, &buf, buf.len, &out_len, &exception) != ok or
                out_len != 0 or exception != 0 or
                c_api.jsbay_local_global(scope, &global) != ok or
                c_api.jsbay_local_set(scope, global, .{ .data = "c_zero".ptr, .len = 6 }, zero, &exception) != ok or
                exception != 0)
            {
                self.err = error.TestUnexpectedResult;
                return ok;
            }
            var observed: u64 = 0;
            const check_expr = "c_zero.detached===false&&c_zero.byteLength===0?1:0";
            if (c_api.jsbay_local_evaluate(scope, .{ .data = check_expr.ptr, .len = check_expr.len }, .{ .data = "copy.js".ptr, .len = 7 }, null, &observed, &exception) != ok or
                exception != 0 or
                c_api.jsbay_local_to_number(scope, observed, &self.number) != ok)
            {
                self.err = error.TestUnexpectedResult;
            }
            return ok;
        }
    };
    var ts = TurnSetup{};
    try testing.expectEqual(ok, c_api.jsbay_engine_with_turn(id, TurnSetup.run, &ts));
    if (ts.err) |e| return e;
    try testing.expectEqual(@as(f64, 1), ts.number);
}

test "JSC copy buffer uses native DataView state without property access" {
    if (comptime !backend.isJscApiBackend(backend.active_backend)) return;
    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var shadowed: u64 = 0;
    var zero: u64 = 0;
    var detached: u64 = 0;
    var out_of_bounds: u64 = 0;
    defer {
        for ([_]*u64{ &shadowed, &zero, &detached, &out_of_bounds }) |value| {
            if (value.* != 0) _ = c_api.jsbay_value_release(value.*);
        }
    }
    const setup =
        "globalThis.getterCalls=0;globalThis.backing=new Uint8Array([10,20,30,40]).buffer;" ++
        "globalThis.shadowed=new DataView(backing,1,2);globalThis.zero=new DataView(new ArrayBuffer(0));" ++
        "globalThis.detached=new DataView(new ArrayBuffer(2));detached.buffer.transfer();" ++
        "globalThis.rab=new ArrayBuffer(4,{maxByteLength:8});globalThis.outOfBounds=new DataView(rab,2,2);rab.resize(1);" ++
        "Object.defineProperties(shadowed,{buffer:{get(){getterCalls++;return new ArrayBuffer(2)}}," ++
        "byteOffset:{get(){getterCalls++;return 0}},byteLength:{get(){getterCalls++;return 2}}});" ++
        "globalThis.DataView=function(){throw new Error('replaced')};shadowed";
    try evaluate(id, setup, &shadowed);
    try evaluate(id, "zero", &zero);
    try evaluate(id, "detached", &detached);
    try evaluate(id, "outOfBounds", &out_of_bounds);

    try expectBytes(id, shadowed, &.{ 20, 30 });
    try expectBytes(id, zero, "");
    try expectInvalid(id, detached);
    try expectInvalid(id, out_of_bounds);

    const Check = struct {
        calls: f64 = -1,
        num: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var v1: u64 = 0;
            var v2: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, .{ .data = "getterCalls".ptr, .len = 11 }, .{ .data = "copy.js".ptr, .len = 7 }, null, &v1, &exc) != ok or
                c_api.jsbay_local_to_number(scope, v1, &self.calls) != ok or
                c_api.jsbay_local_evaluate(scope, .{ .data = "40+2".ptr, .len = 4 }, .{ .data = "copy.js".ptr, .len = 7 }, null, &v2, &exc) != ok or
                c_api.jsbay_local_to_number(scope, v2, &self.num) != ok)
            {
                return 2;
            }
            return ok;
        }
    };
    var chk = Check{};
    try testing.expectEqual(ok, c_api.jsbay_engine_with_turn(id, Check.run, &chk));
    try testing.expectEqual(@as(f64, 0), chk.calls);
    try testing.expectEqual(@as(f64, 42), chk.num);
}
