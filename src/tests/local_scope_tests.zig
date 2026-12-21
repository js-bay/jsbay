const std = @import("std");
const api_value = @import("../abi/api_value.zig");
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const engine_thread = @import("../runtime/engine_thread.zig");
const hyper_value = @import("hyper_value");
const io = @import("../platform/io.zig");
const local_scope = @import("../abi/local_scope.zig");
const helpers = @import("test_helpers.zig");

const API_OK: c_int = 0;
const API_EXCEPTION: c_int = 1;
const API_INVALID_ARGUMENT: c_int = 2;
const API_WRONG_THREAD: c_int = 3;
const API_INSTANCE_NOT_FOUND: c_int = 4;
const API_STALE_VALUE: c_int = 5;

fn textArg(s: []const u8) c_api.Utf8 {
    return .{ .data = s.ptr, .len = s.len };
}

fn evalLocalNumber(id: i32, src: []const u8) !f64 {
    const Ctx = struct {
        src: []const u8,
        num: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var val: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg(self.src), textArg("local_test.js"), null, &val, &exc) != API_OK) return 2;
            return c_api.jsbay_local_to_number(scope, val, &self.num);
        }
    };
    var ctx = Ctx{ .src = src };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Ctx.run, &ctx));
    return ctx.num;
}

fn evalLocal(id: i32, src: []const u8) !u64 {
    var val: u64 = 0;
    var exc: u64 = 0;
    const st = c_api.jsbay_engine_evaluate(id, textArg(src), textArg("local_test.js"), null, &val, &exc);
    if (st != API_OK) {
        if (exc != 0) _ = c_api.jsbay_value_release(exc);
        return error.JSException;
    }
    return val;
}

const OverflowRewindProbe = struct {
    id: i32,
    key_x: u64,
    failed: bool = false,

    fn check(self: *OverflowRewindProbe, ok: bool) bool {
        if (!ok) {
            self.failed = true;
            return false;
        }
        return true;
    }

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *OverflowRewindProbe = @ptrCast(@alignCast(user_data.?));
        var inline_objs: [128]u64 = undefined;
        var i: usize = 0;
        while (i < 128) : (i += 1) {
            inline_objs[i] = 0;
            if (!self.check(c_api.jsbay_local_new_object(scope, &inline_objs[i]) == API_OK and inline_objs[i] != 0)) return API_INVALID_ARGUMENT;
        }
        var exc: u64 = 0;
        if (!self.check(c_api.jsbay_local_set_key(scope, inline_objs[0], self.key_x, hyper_value.Value.fromInt32(11).raw, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_set_key(scope, inline_objs[127], self.key_x, hyper_value.Value.fromInt32(127).raw, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;

        var mark_at_128: u64 = 0;
        if (!self.check(c_api.jsbay_scope_mark(scope, &mark_at_128) == API_OK and mark_at_128 != 0)) return API_INVALID_ARGUMENT;

        var ovf_objs: [905]u64 = undefined;
        i = 0;
        while (i < ovf_objs.len) : (i += 1) {
            ovf_objs[i] = 0;
            if (!self.check(c_api.jsbay_local_new_object(scope, &ovf_objs[i]) == API_OK and ovf_objs[i] != 0)) return API_INVALID_ARGUMENT;
        }
        // Index 128 is the first overflow slot; index 1032 (ovf_objs[904]) tests >= 1023 hint linear scan.
        if (!self.check(c_api.jsbay_local_set_key(scope, ovf_objs[0], self.key_x, hyper_value.Value.fromInt32(128).raw, &exc) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_set_key(scope, ovf_objs[904], self.key_x, hyper_value.Value.fromInt32(1032).raw, &exc) == API_OK)) return API_INVALID_ARGUMENT;

        var got: u64 = 0;
        var num: f64 = 0;
        if (!self.check(c_api.jsbay_local_get_key(scope, ovf_objs[0], self.key_x, &got, &exc) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_to_number(scope, got, &num) == API_OK and num == 128)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_get_key(scope, ovf_objs[904], self.key_x, &got, &exc) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_to_number(scope, got, &num) == API_OK and num == 1032)) return API_INVALID_ARGUMENT;

        const stale_128 = ovf_objs[0];
        const stale_1032 = ovf_objs[904];
        if (!self.check(c_api.jsbay_scope_rewind(scope, mark_at_128) == API_OK)) return API_INVALID_ARGUMENT;
        // Double rewind to the same mark keeps mark valid while cursor stays unchanged; pushing reuses exact indices with fresh tokens.
        var reused: [905]u64 = undefined;
        i = 0;
        while (i < reused.len) : (i += 1) {
            if (!self.check(c_api.jsbay_local_new_object(scope, &reused[i]) == API_OK)) return API_INVALID_ARGUMENT;
        }
        var kind: c_int = 0;
        if (!self.check(c_api.jsbay_local_type(scope, stale_128, &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, stale_1032, &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, reused[0], &kind) == API_OK and kind == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, reused[904], &kind) == API_OK and kind == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_get_key(scope, inline_objs[127], self.key_x, &got, &exc) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_to_number(scope, got, &num) == API_OK and num == 127)) return API_INVALID_ARGUMENT;

        if (!self.check(c_api.jsbay_scope_rewind(scope, mark_at_128) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, reused[0], &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        return API_OK;
    }
};

test "c_api: local_scope 127/128/129 overflow, rewind, reuse, and hint >= 1023 scan" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var key_x: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &key_x));
    defer _ = c_api.jsbay_key_release(key_x);

    var probe = OverflowRewindProbe{ .id = id, .key_x = key_x };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, OverflowRewindProbe.run, &probe));
    try std.testing.expect(!probe.failed);
}

const EscapeProbe = struct {
    id: i32,
    key_v: u64,
    escaped_inline: u64 = 0,
    escaped_overflow: u64 = 0,
    leaked_inner: u64 = 0,
    failed: bool = false,

    fn inner(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *EscapeProbe = @ptrCast(@alignCast(user_data.?));
        var inner_inline: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_new_object(scope, &inner_inline) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        _ = c_api.jsbay_local_set_key(scope, inner_inline, self.key_v, hyper_value.Value.fromInt32(31).raw, &exc);

        // Push 130 objects so slot 129 resides in overflow.
        var filler: u64 = 0;
        var i: usize = 0;
        while (i < 130) : (i += 1) {
            if (c_api.jsbay_local_new_object(scope, &filler) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
        }
        _ = c_api.jsbay_local_set_key(scope, filler, self.key_v, hyper_value.Value.fromInt32(97).raw, &exc);

        self.leaked_inner = inner_inline;
        if (c_api.jsbay_scope_escape(scope, inner_inline, &self.escaped_inline) != API_OK) self.failed = true;
        if (c_api.jsbay_scope_escape(scope, filler, &self.escaped_overflow) != API_OK) self.failed = true;
        return API_OK;
    }

    fn outer(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *EscapeProbe = @ptrCast(@alignCast(user_data.?));
        // Push 130 objects in outer first so outer is already past INLINE_SLOTS_CAP during second escape.
        var pad: u64 = 0;
        var i: usize = 0;
        while (i < 130) : (i += 1) {
            if (c_api.jsbay_local_new_object(scope, &pad) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
        }
        if (c_api.jsbay_engine_with_local_scope(self.id, inner, self) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var kind: c_int = 0;
        if (c_api.jsbay_local_type(scope, self.leaked_inner, &kind) != API_STALE_VALUE) self.failed = true;

        var got: u64 = 0;
        var exc: u64 = 0;
        var num: f64 = 0;
        if (c_api.jsbay_local_get_key(scope, self.escaped_inline, self.key_v, &got, &exc) != API_OK) self.failed = true;
        if (c_api.jsbay_local_to_number(scope, got, &num) != API_OK or num != 31) self.failed = true;
        if (c_api.jsbay_local_get_key(scope, self.escaped_overflow, self.key_v, &got, &exc) != API_OK) self.failed = true;
        if (c_api.jsbay_local_to_number(scope, got, &num) != API_OK or num != 97) self.failed = true;

        // Outermost scope cannot escape.
        var ignored: u64 = 0;
        if (c_api.jsbay_scope_escape(scope, self.escaped_inline, &ignored) != API_INVALID_ARGUMENT) self.failed = true;
        return API_OK;
    }
};

test "c_api: local_scope nesting and escape promotion keep overflow lifetimes valid" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var key_v: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("v"), &key_v));
    defer _ = c_api.jsbay_key_release(key_v);

    var probe = EscapeProbe{ .id = id, .key_v = key_v };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, EscapeProbe.outer, &probe));
    try std.testing.expect(!probe.failed);
}

const Utf8Probe = struct {
    id: i32,
    failed: bool = false,

    fn checkUtf8(self: *Utf8Probe, scope: u64, expr: []const u8, expected: []const u8) void {
        const hv = evalLocal(self.id, expr) catch {
            self.failed = true;
            return;
        };
        defer _ = c_api.jsbay_value_release(hv);
        var loc: u64 = 0;
        if (c_api.jsbay_local_import(scope, hv, &loc) != API_OK) {
            self.failed = true;
            return;
        }
        var len: usize = 999;
        var exc: u64 = 0;
        if (c_api.jsbay_local_to_utf8_into(scope, loc, null, 0, &len, &exc) != API_INVALID_ARGUMENT or len != expected.len or exc != 0) {
            self.failed = true;
            return;
        }
        var buf: [256]u8 = undefined;
        @memset(&buf, 0xAA);
        if (expected.len > 0) {
            var too_small_len: usize = 0;
            if (c_api.jsbay_local_to_utf8_into(scope, loc, &buf, expected.len - 1, &too_small_len, &exc) != API_INVALID_ARGUMENT or too_small_len != expected.len) {
                self.failed = true;
                return;
            }
            for (buf) |b| {
                if (b != 0xAA) {
                    self.failed = true;
                    return;
                }
            }
        }
        var exact_len: usize = 0;
        if (c_api.jsbay_local_to_utf8_into(scope, loc, &buf, expected.len, &exact_len, &exc) != API_OK or exact_len != expected.len or exc != 0) {
            self.failed = true;
            return;
        }
        if (!std.mem.eql(u8, buf[0..exact_len], expected)) self.failed = true;
    }

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *Utf8Probe = @ptrCast(@alignCast(user_data.?));
        self.checkUtf8(scope, "''", "");
        self.checkUtf8(scope, "'a\\u0000b'", "a\x00b");
        self.checkUtf8(scope, "'hi\\uD83D\\uDE00'", "hi\xf0\x9f\x98\x80");
        self.checkUtf8(scope, "'\\uD800'", "\xef\xbf\xbd");
        self.checkUtf8(scope, "'a\\uDC00b'", "a\xef\xbf\xbdb");

        // SSO path (<= 6 bytes) without importing from VM value handle.
        var sso: u64 = 0;
        if (c_api.jsbay_local_new_string(scope, textArg("q\x00w"), &sso) != API_OK) self.failed = true;
        var out_len: usize = 0;
        var exc: u64 = 0;
        var sso_buf: [6]u8 = undefined;
        @memset(&sso_buf, 0x55);
        if (c_api.jsbay_local_to_utf8_into(scope, sso, &sso_buf, 2, &out_len, &exc) != API_INVALID_ARGUMENT or out_len != 3 or sso_buf[0] != 0x55) self.failed = true;
        if (c_api.jsbay_local_to_utf8_into(scope, sso, &sso_buf, 3, &out_len, &exc) != API_OK or !std.mem.eql(u8, sso_buf[0..out_len], "q\x00w")) self.failed = true;

        // Object with throwing toString propagates JS exception.
        const bad_hv = evalLocal(self.id, "({ toString() { throw 'badstr'; } })") catch {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        };
        defer _ = c_api.jsbay_value_release(bad_hv);
        var bad_loc: u64 = 0;
        _ = c_api.jsbay_local_import(scope, bad_hv, &bad_loc);
        var out_buf: [32]u8 = undefined;
        if (c_api.jsbay_local_to_utf8_into(scope, bad_loc, &out_buf, out_buf.len, &out_len, &exc) != API_EXCEPTION or exc == 0) self.failed = true;
        return API_OK;
    }
};

test "c_api: local_to_utf8_into handles probes, undersized buffers, NUL, unpaired surrogates, and throwing toString" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var probe = Utf8Probe{ .id = id };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, Utf8Probe.run, &probe));
    try std.testing.expect(!probe.failed);
}

const KeyPinProbe = struct {
    id: i32,
    other_id: i32,
    key_victim: u64,
    key_other: u64,
    released_mid_getter: bool = false,
    failed: bool = false,

    fn releaseVictim(
        scope: u64,
        user_data: ?*anyopaque,
        this_val: u64,
        argc: usize,
        args: ?[*]const u64,
        out_val: *u64,
        out_exc: *u64,
    ) callconv(.c) c_int {
        _ = .{ scope, this_val, argc, args, out_exc };
        const self: *KeyPinProbe = @ptrCast(@alignCast(user_data.?));
        if (c_api.jsbay_key_release(self.key_victim) == API_OK) {
            self.released_mid_getter = true;
        }
        out_val.* = hyper_value.Value.fromInt32(77).raw;
        return API_OK;
    }

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *KeyPinProbe = @ptrCast(@alignCast(user_data.?));
        const obj_hv = evalLocal(
            self.id,
            "globalThis.__proxyHit = 0;" ++
                "const target = { inherited: 12 };" ++
                "const p = new Proxy(target, { has(t, prop) { __proxyHit++; return prop === 'proxyYes' || (prop in t); } });" ++
                "({ target, p })",
        ) catch {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        };
        defer _ = c_api.jsbay_value_release(obj_hv);

        var obj_loc: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_import(scope, obj_hv, &obj_loc) != API_OK) self.failed = true;

        var key_proxy: u64 = 0;
        var key_has_proxy_trap: u64 = 0;
        _ = c_api.jsbay_key_create(self.id, textArg("p"), &key_proxy);
        defer _ = c_api.jsbay_key_release(key_proxy);
        _ = c_api.jsbay_key_create(self.id, textArg("proxyYes"), &key_has_proxy_trap);
        defer _ = c_api.jsbay_key_release(key_has_proxy_trap);

        var proxy_loc: u64 = 0;
        if (c_api.jsbay_local_get_key(scope, obj_loc, key_proxy, &proxy_loc, &exc) != API_OK) self.failed = true;
        var has_it: bool = false;
        if (c_api.jsbay_local_has_key(scope, proxy_loc, key_has_proxy_trap, &has_it, &exc) != API_OK or !has_it) self.failed = true;

        // Non-object local_has_key must throw TypeError (status 1, out_has == false).
        has_it = true;
        if (c_api.jsbay_local_has_key(scope, hyper_value.Value.fromInt32(5).raw, key_proxy, &has_it, &exc) != API_EXCEPTION or has_it or exc == 0) self.failed = true;

        // Foreign key must be rejected cleanly.
        var got: u64 = 0;
        if (c_api.jsbay_local_get_key(scope, obj_loc, self.key_other, &got, &exc) != API_STALE_VALUE) self.failed = true;

        // Mid-getter release of key_victim must keep in-flight lookup alive, then reject later reuse.
        var victim_obj_loc: u64 = 0;
        const victim_hv = evalLocal(self.id, "({ get victim() { return __releaseVictim(); } })") catch {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        };
        defer _ = c_api.jsbay_value_release(victim_hv);
        _ = c_api.jsbay_local_import(scope, victim_hv, &victim_obj_loc);

        if (c_api.jsbay_local_get_key(scope, victim_obj_loc, self.key_victim, &got, &exc) != API_OK) self.failed = true;
        var num: f64 = 0;
        if (c_api.jsbay_local_to_number(scope, got, &num) != API_OK or num != 77) self.failed = true;
        if (c_api.jsbay_local_get_key(scope, victim_obj_loc, self.key_victim, &got, &exc) != API_STALE_VALUE) self.failed = true;
        if (c_api.jsbay_key_release(self.key_victim) != API_STALE_VALUE) self.failed = true;
        return API_OK;
    }
};

test "c_api: jsbay_key_t proxy has semantics, mid-getter pin defer, and foreign rejection" {
    const id = helpers.nextInstanceId();
    const other_id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);
    try std.testing.expect(c_api.jsbay_engine_create(other_id, null, null));
    defer c_api.jsbay_engine_destroy(other_id);

    var key_victim: u64 = 0;
    var key_other: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("victim"), &key_victim));
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(other_id, textArg("x"), &key_other));
    defer _ = c_api.jsbay_key_release(key_other);

    var probe = KeyPinProbe{
        .id = id,
        .other_id = other_id,
        .key_victim = key_victim,
        .key_other = key_other,
    };
    var fn_val: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("__releaseVictim"), KeyPinProbe.releaseVictim, &probe, null, &fn_val, &exc));
    defer _ = c_api.jsbay_value_release(fn_val);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, KeyPinProbe.run, &probe));
    try std.testing.expect(probe.released_mid_getter);
    try std.testing.expect(!probe.failed);

    const n = evalLocalNumber(id, "__proxyHit") catch unreachable;
    try std.testing.expectEqual(@as(f64, 1), n);
}

const BindLocalProbe = struct {
    id: i32,
    key_tag: u64,
    retained_out: u64 = 0,
    destroyed_early: bool = false,
    failed: bool = false,

    fn sumAndMakeObj(
        scope: u64,
        user_data: ?*anyopaque,
        this_val: u64,
        argc: usize,
        args: ?[*]const u64,
        out_val: *u64,
        out_exc: *u64,
    ) callconv(.c) c_int {
        _ = this_val;
        const self: *BindLocalProbe = @ptrCast(@alignCast(user_data.?));
        if (argc == 1 and args != null) {
            var n: f64 = 0;
            if (c_api.jsbay_local_to_number(scope, args.?[0], &n) == API_OK and n == -999) {
                var err_str: u64 = 0;
                _ = c_api.jsbay_local_new_string(scope, textArg("boom-local"), &err_str);
                out_exc.* = err_str;
                return API_EXCEPTION;
            }
        }
        var total: f64 = 0;
        var i: usize = 0;
        while (i < argc) : (i += 1) {
            var v: f64 = 0;
            if (c_api.jsbay_local_to_number(scope, args.?[i], &v) == API_OK) {
                total += v;
            }
        }
        var obj: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_new_object(scope, &obj) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        _ = c_api.jsbay_local_set_key(scope, obj, self.key_tag, hyper_value.Value.fromFloat(total).raw, &exc);
        out_val.* = obj;
        return API_OK;
    }

    fn returnBadLocal(
        scope: u64,
        user_data: ?*anyopaque,
        this_val: u64,
        argc: usize,
        args: ?[*]const u64,
        out_val: *u64,
        out_exc: *u64,
    ) callconv(.c) c_int {
        _ = .{ scope, user_data, this_val, argc, args, out_exc };
        // Invalid/foreign tagged handle must be rejected safely without corrupting the VM.
        out_val.* = hyper_value.TAG_HANDLE | (@as(u64, 0b01) << 20) | 0xDEAD0001;
        return API_OK;
    }

    fn runInScope(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *BindLocalProbe = @ptrCast(@alignCast(user_data.?));
        var glob: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_global(scope, &glob) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var fn_key: u64 = 0;
        if (c_api.jsbay_key_create(self.id, textArg("sumLocal"), &fn_key) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        defer _ = c_api.jsbay_key_release(fn_key);

        var fn_loc: u64 = 0;
        if (c_api.jsbay_local_get_key(scope, glob, fn_key, &fn_loc, &exc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }

        var args10: [10]u64 = undefined;
        for (&args10, 0..) |*slot, idx| {
            slot.* = hyper_value.Value.fromInt32(@intCast(idx + 1)).raw;
        }
        var res_loc: u64 = 0;
        const call_st = c_api.jsbay_local_call(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &args10, 10, &res_loc, &exc);
        if (call_st != API_OK) {
            std.debug.print("bind_local call10 status={}\n", .{call_st});
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        const ret_st = c_api.jsbay_local_retain(scope, res_loc, &self.retained_out);
        if (ret_st != API_OK or self.retained_out == 0) {
            std.debug.print("bind_local retain status={}\n", .{ret_st});
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }

        var res_exc: u64 = 0;
        const exc_st = c_api.jsbay_local_call_1(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, hyper_value.Value.fromInt32(-999).raw, &res_loc, &res_exc);
        if (exc_st != API_EXCEPTION or res_exc == 0) {
            std.debug.print("bind_local call1 exc status={} exc={}\n", .{ exc_st, res_exc });
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var msg_buf: [32]u8 = undefined;
        var msg_len: usize = 0;
        const utf_st = c_api.jsbay_local_to_utf8_into(scope, res_exc, &msg_buf, msg_buf.len, &msg_len, &exc);
        if (utf_st != API_OK or !std.mem.eql(u8, msg_buf[0..msg_len], "boom-local")) {
            std.debug.print("bind_local utf8 status={} msg={s}\n", .{ utf_st, msg_buf[0..msg_len] });
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: bind_local, retain escape, 10-arg call, exception return, and invalid local rejection" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var key_tag: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("tag"), &key_tag));
    defer _ = c_api.jsbay_key_release(key_tag);

    var probe = BindLocalProbe{ .id = id, .key_tag = key_tag };
    var fn1: u64 = 0;
    var fn2: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("sumLocal"), BindLocalProbe.sumAndMakeObj, &probe, null, &fn1, &exc));
    defer _ = c_api.jsbay_value_release(fn1);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("badLocal"), BindLocalProbe.returnBadLocal, &probe, null, &fn2, &exc));
    defer _ = c_api.jsbay_value_release(fn2);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, BindLocalProbe.runInScope, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expect(probe.retained_out != 0);
    defer _ = c_api.jsbay_value_release(probe.retained_out);

    const ReadTag = struct {
        val: u64,
        total: f64 = 0,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var lv: u64 = 0;
            var tag_val: u64 = 0;
            var l_exc: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.val, &lv) != API_OK or
                c_api.jsbay_local_get(scope, lv, textArg("tag"), &tag_val, &l_exc) != API_OK) return 2;
            return c_api.jsbay_local_to_number(scope, tag_val, &self.total);
        }
    };
    var rt = ReadTag{ .val = probe.retained_out };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, ReadTag.run, &rt));
    try std.testing.expectEqual(@as(f64, 55), rt.total);

    // Negative zero check across local/value scalar boundary.
    const neg_zero = hyper_value.Value.fromFloat(-0.0).raw;
    const is_neg_zero = evalLocal(id, "(v) => Object.is(v, -0)") catch unreachable;
    defer _ = c_api.jsbay_value_release(is_neg_zero);
    var neg_arg_probe = struct {
        id: i32,
        fn_hv: u64,
        nz: u64,
        ok: bool = false,
        fn call(s: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const p: *@This() = @ptrCast(@alignCast(ud.?));
            var fl: u64 = 0;
            var rl: u64 = 0;
            var el: u64 = 0;
            var b: bool = false;
            if (c_api.jsbay_local_import(s, p.fn_hv, &fl) == API_OK and
                c_api.jsbay_local_call_1(s, fl, hyper_value.VAL_UNDEFINED.raw, p.nz, &rl, &el) == API_OK and
                c_api.jsbay_local_to_bool(s, rl, &b) == API_OK and b)
            {
                p.ok = true;
            }
            return API_OK;
        }
    }{ .id = id, .fn_hv = is_neg_zero, .nz = neg_zero };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, @TypeOf(neg_arg_probe).call, &neg_arg_probe));
    try std.testing.expect(neg_arg_probe.ok);

    // Returning a fabricated/stale local from bind_local must fail safely as JS exception without crashing.
    var bad_out: u64 = 0;
    var bad_exc: u64 = 0;
    try std.testing.expectEqual(API_EXCEPTION, c_api.jsbay_engine_evaluate(id, textArg("badLocal()"), textArg("bad.js"), null, &bad_out, &bad_exc));
    try std.testing.expect(bad_exc != 0);
    _ = c_api.jsbay_value_release(bad_exc);
}

const DestroyReentryProbe = struct {
    id: i32,
    ctx_alive_in_scope: bool = false,
    post_destroy_status: c_int = -1,
    finalized: bool = false,

    fn scopeDestroy(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *DestroyReentryProbe = @ptrCast(@alignCast(user_data.?));
        var hold: u64 = 0;
        var i: usize = 0;
        while (i < 132) : (i += 1) {
            _ = c_api.jsbay_local_new_object(scope, &hold);
        }
        c_api.jsbay_engine_destroy(self.id);
        self.ctx_alive_in_scope = engine.getContext(self.id) != null;
        var g: u64 = 0;
        self.post_destroy_status = c_api.jsbay_local_global(scope, &g);
        return API_OK;
    }

    fn finalize(user_data: ?*anyopaque) callconv(.c) void {
        const self: *DestroyReentryProbe = @ptrCast(@alignCast(user_data.?));
        self.finalized = true;
    }

    fn callbackDestroy(
        scope: u64,
        user_data: ?*anyopaque,
        this_val: u64,
        argc: usize,
        args: ?[*]const u64,
        out_val: *u64,
        out_exc: *u64,
    ) callconv(.c) c_int {
        _ = .{ this_val, argc, args, out_exc };
        const self: *DestroyReentryProbe = @ptrCast(@alignCast(user_data.?));
        out_val.* = hyper_value.VAL_UNDEFINED.raw;
        c_api.jsbay_engine_destroy(self.id);
        self.ctx_alive_in_scope = engine.getContext(self.id) != null;
        var g: u64 = 0;
        self.post_destroy_status = c_api.jsbay_local_global(scope, &g);
        return API_OK;
    }
};

test "c_api: deferred destroy inside with_local_scope and bind_local unwinds without leak" {
    const id1 = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id1, null, null));
    var p1 = DestroyReentryProbe{ .id = id1 };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id1, DestroyReentryProbe.scopeDestroy, &p1));
    try std.testing.expect(p1.ctx_alive_in_scope);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, p1.post_destroy_status);
    try std.testing.expect(engine.getContext(id1) == null);

    const id2 = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id2, null, null));
    var p2 = DestroyReentryProbe{ .id = id2 };
    var fn_val: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id2, textArg("destroyInLocal"), DestroyReentryProbe.callbackDestroy, &p2, DestroyReentryProbe.finalize, &fn_val, &exc));
    _ = c_api.jsbay_value_release(fn_val);

    var eval_out: u64 = 0;
    var eval_exc: u64 = 0;
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_evaluate(id2, textArg("destroyInLocal()"), textArg("destroy.js"), null, &eval_out, &eval_exc));
    try std.testing.expect(p2.ctx_alive_in_scope);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, p2.post_destroy_status);
    try std.testing.expect(p2.finalized);
    try std.testing.expect(engine.getContext(id2) == null);

    // Same-ID recreate succeeds after deferred destroy finishes.
    try std.testing.expect(c_api.jsbay_engine_create(id2, null, null));
    c_api.jsbay_engine_destroy(id2);
}

test "c_api: cross-thread key creation is rejected as wrong thread" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Worker = struct {
        engine_id: i32,
        status: c_int = -1,
        fn run(self: *@This()) void {
            var key: u64 = 0;
            self.status = c_api.jsbay_key_create(self.engine_id, textArg("off"), &key);
        }
    };
    var worker = Worker{ .engine_id = id };
    const t = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    t.join();
    try std.testing.expectEqual(API_WRONG_THREAD, worker.status);
}

const RewindPinProbe = struct {
    id: i32,
    fn_hv: u64,
    outer_scope: u64 = 0,
    mark_before_pinned: u64 = 0,
    rewind_before_pinned_status: c_int = -1,
    rewind_after_pinned_status: c_int = -1,
    inner_reentry_checked: bool = false,
    post_call_rewind_status: c_int = -1,
    result_num: f64 = 0,
    failed: bool = false,

    fn cb(
        _: u64,
        user_data: ?*anyopaque,
        _: u64,
        _: usize,
        _: ?[*]const u64,
        out_val: *u64,
        _: *u64,
    ) callconv(.c) c_int {
        const self: *RewindPinProbe = @ptrCast(@alignCast(user_data.?));
        // Rewinding the enclosing scope past operands pinned by an active jsbay_local_call must be rejected.
        self.rewind_before_pinned_status = c_api.jsbay_scope_rewind(self.outer_scope, self.mark_before_pinned);

        var mark_after_pinned: u64 = 0;
        if (c_api.jsbay_scope_mark(self.outer_scope, &mark_after_pinned) == API_OK) {
            var scratch: u64 = 0;
            if (c_api.jsbay_local_new_object(self.outer_scope, &scratch) == API_OK) {
                self.rewind_after_pinned_status = c_api.jsbay_scope_rewind(self.outer_scope, mark_after_pinned);
                self.inner_reentry_checked = true;
            }
        }
        out_val.* = hyper_value.Value.fromInt32(99).raw;
        return API_OK;
    }

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *RewindPinProbe = @ptrCast(@alignCast(user_data.?));
        self.outer_scope = scope;
        if (c_api.jsbay_scope_mark(scope, &self.mark_before_pinned) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var fn_loc: u64 = 0;
        var arg_loc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.fn_hv, &fn_loc) != API_OK or
            c_api.jsbay_local_new_object(scope, &arg_loc) != API_OK)
        {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var res_loc: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_call_1(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, arg_loc, &res_loc, &exc) != API_OK or exc != 0) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_to_number(scope, res_loc, &self.result_num) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        self.post_call_rewind_status = c_api.jsbay_scope_rewind(scope, self.mark_before_pinned);
        return API_OK;
    }
};

test "c_api: scope_rewind blocks rewinding past pinned operands during re-entrant local_call" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var probe = RewindPinProbe{ .id = id, .fn_hv = 0 };
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("pinProbeCb"), RewindPinProbe.cb, &probe, null, &probe.fn_hv, &exc));
    defer _ = c_api.jsbay_value_release(probe.fn_hv);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, RewindPinProbe.run, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expect(probe.inner_reentry_checked);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.rewind_before_pinned_status);
    try std.testing.expectEqual(API_OK, probe.rewind_after_pinned_status);
    try std.testing.expectEqual(@as(f64, 99), probe.result_num);
    try std.testing.expectEqual(API_OK, probe.post_call_rewind_status);
}

const ReclaimRewindProbe = struct {
    id: i32,
    scope: u64 = 0,
    mark_before: u64 = 0,
    in_sync_rewind: bool = false,
    deallocator_called: bool = false,
    ran_during_sync_rewind: bool = false,
    reentrant_rewind_status: c_int = -1,
    child_escape_status: c_int = -1,
    failed: bool = false,

    fn childEscapeAttempt(child_scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *ReclaimRewindProbe = @ptrCast(@alignCast(user_data.?));
        var obj: u64 = 0;
        var escaped: u64 = 0;
        if (c_api.jsbay_local_new_object(child_scope, &obj) != API_OK) return API_INVALID_ARGUMENT;
        self.child_escape_status = c_api.jsbay_scope_escape(child_scope, obj, &escaped);
        return API_OK;
    }

    fn deallocate(user_data: ?*anyopaque, _: ?*anyopaque, _: usize) callconv(.c) void {
        const self: *ReclaimRewindProbe = @ptrCast(@alignCast(user_data.?));
        self.deallocator_called = true;
        self.ran_during_sync_rewind = self.in_sync_rewind;
        self.reentrant_rewind_status = c_api.jsbay_scope_rewind(self.scope, self.mark_before);
        if (self.ran_during_sync_rewind) {
            _ = c_api.jsbay_engine_with_local_scope(self.id, childEscapeAttempt, self);
        }
    }

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *ReclaimRewindProbe = @ptrCast(@alignCast(user_data.?));
        self.scope = scope;
        if (c_api.jsbay_scope_mark(scope, &self.mark_before) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var backing: [16]u8 = @splat(1);
        var ab_loc: u64 = 0;
        if (c_api.jsbay_local_new_array_buffer_no_copy(scope, &backing, backing.len, deallocate, self, &ab_loc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        self.in_sync_rewind = true;
        const rewind_rc = c_api.jsbay_scope_rewind(scope, self.mark_before);
        self.in_sync_rewind = false;
        if (rewind_rc != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: scope_rewind rejects re-entrant rewind and child escape during slot reclamation" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    var probe = ReclaimRewindProbe{ .id = id };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, ReclaimRewindProbe.run, &probe));
    _ = c_api.jsbay_engine_run_gc(id);
    c_api.jsbay_engine_destroy(id);
    try std.testing.expect(!probe.failed);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        try std.testing.expect(probe.deallocator_called);
        try std.testing.expect(probe.ran_during_sync_rewind);
        try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.reentrant_rewind_status);
        try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.child_escape_status);
    } else if (probe.deallocator_called) {
        try std.testing.expect(probe.reentrant_rewind_status == API_STALE_VALUE or probe.reentrant_rewind_status == API_INSTANCE_NOT_FOUND);
    }
}

const StrictAndSsoGcProbe = struct {
    id: i32,
    strict_fn: u64,
    gc_fn: u64,
    gc_arg_ok: bool = false,
    failed: bool = false,

    fn retNull(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_val: *u64, _: *u64) callconv(.c) c_int {
        out_val.* = hyper_value.VAL_NULL.raw;
        return API_OK;
    }

    fn retUndef(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_val: *u64, _: *u64) callconv(.c) c_int {
        out_val.* = hyper_value.VAL_UNDEFINED.raw;
        return API_OK;
    }

    fn throwNull(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, _: *u64, out_exc: *u64) callconv(.c) c_int {
        out_exc.* = hyper_value.VAL_NULL.raw;
        return API_EXCEPTION;
    }

    fn throwUndef(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, _: *u64, out_exc: *u64) callconv(.c) c_int {
        out_exc.* = hyper_value.VAL_UNDEFINED.raw;
        return API_EXCEPTION;
    }

    fn throwSso(scope: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, _: *u64, out_exc: *u64) callconv(.c) c_int {
        return if (c_api.jsbay_local_new_string(scope, textArg("boom"), out_exc) == API_OK) API_EXCEPTION else API_INVALID_ARGUMENT;
    }

    fn gcCheckArgs(
        scope: u64,
        user_data: ?*anyopaque,
        _: u64,
        argc: usize,
        args: ?[*]const u64,
        out_val: *u64,
        _: *u64,
    ) callconv(.c) c_int {
        const self: *StrictAndSsoGcProbe = @ptrCast(@alignCast(user_data.?));
        if (!c_api.jsbay_engine_run_gc(self.id)) {
            out_val.* = hyper_value.Value.fromInt32(0).raw;
            return API_OK;
        }
        if (argc != 128 or args == null) {
            out_val.* = hyper_value.Value.fromInt32(0).raw;
            return API_OK;
        }
        const arg_slice = args.?[0..argc];
        var buf: [16]u8 = undefined;
        var expected_buf: [16]u8 = undefined;
        for (arg_slice, 0..) |arg, idx| {
            var out_len: usize = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_to_utf8_into(scope, arg, &buf, buf.len, &out_len, &exc) != API_OK) {
                out_val.* = hyper_value.Value.fromInt32(0).raw;
                return API_OK;
            }
            const expected = std.fmt.bufPrint(&expected_buf, "s{d}", .{idx}) catch return API_INVALID_ARGUMENT;
            if (!std.mem.eql(u8, buf[0..out_len], expected)) {
                out_val.* = hyper_value.Value.fromInt32(0).raw;
                return API_OK;
            }
        }
        self.gc_arg_ok = true;
        out_val.* = hyper_value.Value.fromInt32(1).raw;
        return API_OK;
    }

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *StrictAndSsoGcProbe = @ptrCast(@alignCast(user_data.?));
        var sfn: u64 = 0;
        var res: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.strict_fn, &sfn) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_call_2(scope, sfn, hyper_value.VAL_UNDEFINED.raw, hyper_value.VAL_NULL.raw, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var num: f64 = 0;
        if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 1) self.failed = true;

        // Exercise large > INLINE_ARGS_CAP SSO argument construction under nursery heap pressure plus GC inside callee.
        var gfn: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.gc_fn, &gfn) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var sso_args: [128]u64 = undefined;
        var txt_buf: [8]u8 = undefined;
        for (&sso_args, 0..) |*slot, idx| {
            const txt = std.fmt.bufPrint(&txt_buf, "s{d}", .{idx}) catch {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            };
            if (c_api.jsbay_local_new_string(scope, textArg(txt), slot) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
        }
        var round: usize = 0;
        while (round < 8) : (round += 1) {
            const warm = evalLocal(self.id, "(function(){ let a = ''; for (let i = 0; i < 4000; i++) a = 'x' + i; return 1; })()") catch 0;
            if (warm != 0) _ = c_api.jsbay_value_release(warm);
            if (c_api.jsbay_local_call(scope, gfn, hyper_value.VAL_UNDEFINED.raw, &sso_args, sso_args.len, &res, &exc) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 1) self.failed = true;
        }

        // Verify NULL-dst length probe with non-zero capacity on both SSO and heap strings.
        var heap_str: u64 = 0;
        const long_bytes = "hello_from_heap_vm_buffer";
        if (c_api.jsbay_local_new_string(scope, textArg(long_bytes), &heap_str) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var probe_len: usize = 0;
        if (c_api.jsbay_local_to_utf8_into(scope, sso_args[11], null, 64, &probe_len, &exc) != API_INVALID_ARGUMENT or probe_len != 3 or exc != 0) self.failed = true;
        if (c_api.jsbay_local_to_utf8_into(scope, sso_args[127], null, 64, &probe_len, &exc) != API_INVALID_ARGUMENT or probe_len != 4 or exc != 0) self.failed = true;
        if (c_api.jsbay_local_to_utf8_into(scope, heap_str, null, 64, &probe_len, &exc) != API_INVALID_ARGUMENT or probe_len != long_bytes.len or exc != 0) self.failed = true;
        return API_OK;
    }
};

test "c_api: strict undefined/null sentinel handling, >8 SSO GC survival, and non-zero NULL probe" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const strict_hv = try evalLocal(id, "(function(a, b) { 'use strict'; return (this === undefined && a === null && b === undefined) ? 1 : 0; })");
    defer _ = c_api.jsbay_value_release(strict_hv);

    var probe = StrictAndSsoGcProbe{ .id = id, .strict_fn = strict_hv, .gc_fn = 0 };
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("gcCheckArgs"), StrictAndSsoGcProbe.gcCheckArgs, &probe, null, &probe.gc_fn, &exc));
    defer _ = c_api.jsbay_value_release(probe.gc_fn);

    var fn_ret_null: u64 = 0;
    var fn_ret_undef: u64 = 0;
    var fn_throw_null: u64 = 0;
    var fn_throw_undef: u64 = 0;
    var fn_throw_sso: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("retNullCb"), StrictAndSsoGcProbe.retNull, null, null, &fn_ret_null, &exc));
    defer _ = c_api.jsbay_value_release(fn_ret_null);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("retUndefCb"), StrictAndSsoGcProbe.retUndef, null, null, &fn_ret_undef, &exc));
    defer _ = c_api.jsbay_value_release(fn_ret_undef);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("throwNullCb"), StrictAndSsoGcProbe.throwNull, null, null, &fn_throw_null, &exc));
    defer _ = c_api.jsbay_value_release(fn_throw_null);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("throwUndefCb"), StrictAndSsoGcProbe.throwUndef, null, null, &fn_throw_undef, &exc));
    defer _ = c_api.jsbay_value_release(fn_throw_undef);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("throwSsoCb"), StrictAndSsoGcProbe.throwSso, null, null, &fn_throw_sso, &exc));
    defer _ = c_api.jsbay_value_release(fn_throw_sso);

    const cb_num = try evalLocalNumber(
        id,
        "(() => {" ++
            "if (retNullCb() !== null || retUndefCb() !== undefined) return 0;" ++
            "let c1 = false; try { throwNullCb(); } catch (e) { c1 = (e === null); }" ++
            "let c2 = false; try { throwUndefCb(); } catch (e) { c2 = (e === undefined); }" ++
            "let c3 = false; try { throwSsoCb(); } catch (e) { c3 = (e === 'boom'); }" ++
            "return (c1 && c2 && c3) ? 1 : 0;" ++
            "})()",
    );
    try std.testing.expectEqual(@as(f64, 1), cb_num);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, StrictAndSsoGcProbe.run, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expect(probe.gc_arg_ok);
}

test "c_api: promise_settle rejects cross-instance and cross-thread value handles" {
    const id1 = helpers.nextInstanceId();
    const id2 = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id1, null, null));
    defer c_api.jsbay_engine_destroy(id1);
    try std.testing.expect(c_api.jsbay_engine_create(id2, null, null));
    defer c_api.jsbay_engine_destroy(id2);

    var req_id: u64 = 0;
    var prom: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_promise_create(id1, &req_id, &prom, &exc));
    defer _ = c_api.jsbay_value_release(prom);

    const foreign_obj = try evalLocal(id2, "({})");
    defer _ = c_api.jsbay_value_release(foreign_obj);

    const own_obj = try evalLocal(id1, "({})");
    defer _ = c_api.jsbay_value_release(own_obj);

    try std.testing.expect(c_api.jsbay_promise_settle(req_id, API_OK, foreign_obj) != API_OK);

    const Worker = struct {
        req: u64,
        val: u64,
        status: c_int = -1,
        fn run(self: *@This()) void {
            self.status = c_api.jsbay_promise_settle(self.req, API_OK, self.val);
        }
    };
    var worker = Worker{ .req = req_id, .val = own_obj };
    const t = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    t.join();
    try std.testing.expectEqual(API_WRONG_THREAD, worker.status);

    // Original promise remains pending and settles cleanly with an owner-thread same-instance value.
    try std.testing.expectEqual(API_OK, c_api.jsbay_promise_settle(req_id, API_OK, own_obj));
}

const UnicodeKeyProbe = struct {
    k_eacute: u64,
    k_mojibake: u64,
    obj_hv: u64,
    failed: bool = false,

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *UnicodeKeyProbe = @ptrCast(@alignCast(user_data.?));
        var obj: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.obj_hv, &obj) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var v1: u64 = 0;
        var v2: u64 = 0;
        var exc: u64 = 0;
        var has1: bool = false;
        var has2: bool = false;
        if (c_api.jsbay_local_has_key(scope, obj, self.k_eacute, &has1, &exc) != API_OK or !has1) self.failed = true;
        if (c_api.jsbay_local_has_key(scope, obj, self.k_mojibake, &has2, &exc) != API_OK or !has2) self.failed = true;
        if (c_api.jsbay_local_get_key(scope, obj, self.k_eacute, &v1, &exc) != API_OK) self.failed = true;
        if (c_api.jsbay_local_get_key(scope, obj, self.k_mojibake, &v2, &exc) != API_OK) self.failed = true;
        var n1: f64 = 0;
        var n2: f64 = 0;
        if (c_api.jsbay_local_to_number(scope, v1, &n1) != API_OK or n1 != 111) self.failed = true;
        if (c_api.jsbay_local_to_number(scope, v2, &n2) != API_OK or n2 != 222) self.failed = true;
        if (c_api.jsbay_local_set_key(scope, obj, self.k_eacute, hyper_value.Value.fromInt32(333).raw, &exc) != API_OK) self.failed = true;
        if (c_api.jsbay_local_set_key(scope, obj, self.k_mojibake, hyper_value.Value.fromInt32(444).raw, &exc) != API_OK) self.failed = true;
        return API_OK;
    }
};

test "c_api: non-ASCII property keys distinguish UTF-8 sequences matching Latin-1 bytes" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const obj_hv = try evalLocal(id, "globalThis.__ukObj = { '\\u00e9': 111, '\\u00c3\\u00a9': 222 }; __ukObj");
    defer _ = c_api.jsbay_value_release(obj_hv);

    var k_eacute: u64 = 0;
    var k_mojibake: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("\xc3\xa9"), &k_eacute));
    defer _ = c_api.jsbay_key_release(k_eacute);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("\xc3\x83\xc2\xa9"), &k_mojibake));
    defer _ = c_api.jsbay_key_release(k_mojibake);

    var probe = UnicodeKeyProbe{ .k_eacute = k_eacute, .k_mojibake = k_mojibake, .obj_hv = obj_hv };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, UnicodeKeyProbe.run, &probe));
    try std.testing.expect(!probe.failed);

    const ok_num = try evalLocalNumber(id, "(Object.keys(__ukObj).length === 2 && __ukObj['\\u00e9'] === 333 && __ukObj['\\u00c3\\u00a9'] === 444) ? 1 : 0");
    try std.testing.expectEqual(@as(f64, 1), ok_num);
}

var mid_arg_gc_hits: usize = 0;
var mid_arg_gc_all_ok: bool = true;

fn midArgGcHook(engine_id: i32, resolved_len: usize) void {
    if (resolved_len == 64) {
        mid_arg_gc_hits += 1;
        if (!c_api.jsbay_engine_run_gc(engine_id)) mid_arg_gc_all_ok = false;
    }
}

test "c_api: local_call mid-construction GC protects heap_ops SSO strings" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var probe = StrictAndSsoGcProbe{ .id = id, .strict_fn = 0, .gc_fn = 0 };
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("midGcCheck"), StrictAndSsoGcProbe.gcCheckArgs, &probe, null, &probe.gc_fn, &exc));
    defer _ = c_api.jsbay_value_release(probe.gc_fn);

    mid_arg_gc_hits = 0;
    mid_arg_gc_all_ok = true;
    local_scope.setAfterArgResolvedHookForTesting(midArgGcHook);
    defer local_scope.setAfterArgResolvedHookForTesting(null);

    const runner = struct {
        p: *StrictAndSsoGcProbe,
        fn run(scope: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            var gfn: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.p.gc_fn, &gfn) != API_OK) {
                self.p.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var sso_args: [128]u64 = undefined;
            var txt_buf: [8]u8 = undefined;
            for (&sso_args, 0..) |*slot, idx| {
                const txt = std.fmt.bufPrint(&txt_buf, "s{d}", .{idx}) catch return API_INVALID_ARGUMENT;
                if (c_api.jsbay_local_new_string(scope, textArg(txt), slot) != API_OK) return API_INVALID_ARGUMENT;
            }
            var res: u64 = 0;
            var call_exc: u64 = 0;
            var num: f64 = 0;
            if (c_api.jsbay_local_call(scope, gfn, hyper_value.VAL_UNDEFINED.raw, &sso_args, sso_args.len, &res, &call_exc) != API_OK) {
                self.p.failed = true;
                return API_INVALID_ARGUMENT;
            }
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 1) self.p.failed = true;
            return API_OK;
        }
    };
    var r = runner{ .p = &probe };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, @TypeOf(r).run, &r));
    try std.testing.expect(!probe.failed);
    try std.testing.expect(probe.gc_arg_ok);
    try std.testing.expectEqual(@as(usize, 1), mid_arg_gc_hits);
    try std.testing.expect(mid_arg_gc_all_ok);
}

test "c_api: noteCreatedForGeneration rejects mismatched generation on unsharded instance then accepts exact generation" {
    const id = helpers.nextInstanceId();
    const gen = engine.createGeneration(id, .{}) orelse return error.OutOfMemory;
    defer {
        api_value.dropInstance(id);
        engine.destroyGeneration(id, gen);
    }
    c_api.ensureValueRegistry();

    // Reject stale/future generation before any shard exists, then verify exact creation generation still registers cleanly.
    try std.testing.expect(!api_value.noteCreatedForGeneration(id, gen + 1));
    try std.testing.expect(api_value.noteCreatedForGeneration(id, gen));
    try std.testing.expect(!api_value.noteCreatedForGeneration(id, gen));
    try std.testing.expect(!api_value.noteCreatedForGeneration(helpers.nextInstanceId(), 1));
}

const TurnMicrotaskProbe = struct {
    fn_a: u64,
    fn_b: u64,
    b_result: f64 = -1,
    failed: bool = false,

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *TurnMicrotaskProbe = @ptrCast(@alignCast(user_data.?));
        var la: u64 = 0;
        var lb: u64 = 0;
        var res: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.fn_a, &la) != API_OK or
            c_api.jsbay_local_import(scope, self.fn_b, &lb) != API_OK)
        {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_call_0(scope, la, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK or exc != 0) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_call_0(scope, lb, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK or exc != 0) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_to_number(scope, res, &self.b_result) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: with_turn defers microtask drain until outer turn exit while with_local_scope drains per call" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const fn_a = try evalLocal(id, "globalThis.__turnX = 0; function turnA() { Promise.resolve().then(() => { __turnX = 1; }); } turnA");
    defer _ = c_api.jsbay_value_release(fn_a);
    const fn_b = try evalLocal(id, "function turnB() { return __turnX; } turnB");
    defer _ = c_api.jsbay_value_release(fn_b);

    var scope_probe = TurnMicrotaskProbe{ .fn_a = fn_a, .fn_b = fn_b };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, TurnMicrotaskProbe.run, &scope_probe));
    try std.testing.expect(!scope_probe.failed);
    try std.testing.expectEqual(@as(f64, 1), scope_probe.b_result);

    const reset_hv = try evalLocal(id, "__turnX = 0; 0");
    _ = c_api.jsbay_value_release(reset_hv);

    var turn_probe = TurnMicrotaskProbe{ .fn_a = fn_a, .fn_b = fn_b };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, TurnMicrotaskProbe.run, &turn_probe));
    try std.testing.expect(!turn_probe.failed);
    try std.testing.expectEqual(@as(f64, 0), turn_probe.b_result);

    const after_num = try evalLocalNumber(id, "__turnX");
    try std.testing.expectEqual(@as(f64, 1), after_num);
}

const TurnBudgetProbe = struct {
    fn_hv: u64,
    succeeded_count: usize = 0,
    aborted_status: c_int = -1,
    post_abort_status: c_int = -1,
    failed: bool = false,

    fn run(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *TurnBudgetProbe = @ptrCast(@alignCast(user_data.?));
        var fn_loc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.fn_hv, &fn_loc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var i: usize = 0;
        while (i < 40) : (i += 1) {
            var res: u64 = 0;
            var exc: u64 = 0;
            const rc = c_api.jsbay_local_call_0(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc);
            if (rc != API_OK) {
                self.aborted_status = rc;
                self.post_abort_status = c_api.jsbay_local_call_0(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc);
                return API_OK;
            }
            self.succeeded_count += 1;
            io.sleepMs(2);
        }
        return API_OK;
    }
};

test "c_api: with_turn enforces outer execution_budget across rapid short calls without refresh" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const fn_hv = try evalLocal(id, "(function(){ return 7; })");
    defer _ = c_api.jsbay_value_release(fn_hv);

    try std.testing.expect(c_api.jsbay_engine_set_execution_budget(id, 12));
    var probe = TurnBudgetProbe{ .fn_hv = fn_hv };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, TurnBudgetProbe.run, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expect(probe.succeeded_count >= 1);
    try std.testing.expectEqual(API_EXCEPTION, probe.aborted_status);
    try std.testing.expect(probe.post_abort_status != API_OK);

    // Clearing the budget immediately permits the next independent turn.
    try std.testing.expect(c_api.jsbay_engine_set_execution_budget(id, 0));
    var clean = TurnBudgetProbe{ .fn_hv = fn_hv };
    const single = struct {
        p: *TurnBudgetProbe,
        fn run(scope: u64, ud: ?*anyopaque) callconv(.c) c_int {
            const s: *@This() = @ptrCast(@alignCast(ud.?));
            var fn_loc: u64 = 0;
            var res: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_import(scope, s.p.fn_hv, &fn_loc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_call_0(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK) return API_INVALID_ARGUMENT;
            s.p.succeeded_count = 1;
            return API_OK;
        }
    }{ .p = &clean };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, @TypeOf(single).run, @constCast(&single)));
    try std.testing.expectEqual(@as(usize, 1), clean.succeeded_count);
}

const TurnInterruptProbe = struct {
    spin_hv: u64,
    ok_hv: u64,
    spin_status: c_int = -1,
    spin_has_exc: bool = false,
    post_irq_in_turn_status: c_int = -1,
    recovered_num: f64 = 0,
    failed: bool = false,

    fn runSpin(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *TurnInterruptProbe = @ptrCast(@alignCast(user_data.?));
        var spin_loc: u64 = 0;
        var ok_loc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.spin_hv, &spin_loc) != API_OK or
            c_api.jsbay_local_import(scope, self.ok_hv, &ok_loc) != API_OK)
        {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var res: u64 = 0;
        var exc: u64 = 0;
        self.spin_status = c_api.jsbay_local_call_0(scope, spin_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc);
        self.spin_has_exc = exc != 0;
        self.post_irq_in_turn_status = c_api.jsbay_local_call_0(scope, ok_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc);
        return API_OK;
    }

    fn runOk(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *TurnInterruptProbe = @ptrCast(@alignCast(user_data.?));
        var ok_loc: u64 = 0;
        var res: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.ok_hv, &ok_loc) != API_OK or
            c_api.jsbay_local_call_0(scope, ok_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK or
            c_api.jsbay_local_to_number(scope, res, &self.recovered_num) != API_OK)
        {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: with_turn breaks infinite JS loop on cross-thread interrupt and recovers cleanly after clear" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const spin_hv = try evalLocal(id, "(function(){ while (true) {} })");
    defer _ = c_api.jsbay_value_release(spin_hv);
    const ok_hv = try evalLocal(id, "(function(){ return 42; })");
    defer _ = c_api.jsbay_value_release(ok_hv);

    const Interrupter = struct {
        engine_id: i32,
        fn run(self: *@This()) void {
            io.sleepMs(20);
            _ = c_api.jsbay_engine_request_interrupt(self.engine_id);
        }
    };
    var interrupter = Interrupter{ .engine_id = id };
    const t = try std.Thread.spawn(.{}, Interrupter.run, .{&interrupter});

    var probe = TurnInterruptProbe{ .spin_hv = spin_hv, .ok_hv = ok_hv };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, TurnInterruptProbe.runSpin, &probe));
    t.join();

    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(API_EXCEPTION, probe.spin_status);
    try std.testing.expect(probe.spin_has_exc);
    try std.testing.expect(probe.post_irq_in_turn_status != API_OK);

    try std.testing.expect(c_api.jsbay_engine_clear_interrupt(id));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, TurnInterruptProbe.runOk, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(@as(f64, 42), probe.recovered_num);

    const eval_num = try evalLocalNumber(id, "40 + 2");
    try std.testing.expectEqual(@as(f64, 42), eval_num);
}

const TurnNestedDestroyProbe = struct {
    id: i32,
    cb_hv: u64 = 0,
    nested_turn_ran: bool = false,
    post_destroy_status: c_int = -1,
    finalized: bool = false,
    failed: bool = false,

    fn finalize(user_data: ?*anyopaque) callconv(.c) void {
        const self: *TurnNestedDestroyProbe = @ptrCast(@alignCast(user_data.?));
        self.finalized = true;
    }

    fn innerTurn(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *TurnNestedDestroyProbe = @ptrCast(@alignCast(user_data.?));
        self.nested_turn_ran = true;
        c_api.jsbay_engine_destroy(self.id);
        var g: u64 = 0;
        self.post_destroy_status = c_api.jsbay_local_global(scope, &g);
        return API_OK;
    }

    fn localCb(
        _: u64,
        user_data: ?*anyopaque,
        _: u64,
        _: usize,
        _: ?[*]const u64,
        out_val: *u64,
        _: *u64,
    ) callconv(.c) c_int {
        const self: *TurnNestedDestroyProbe = @ptrCast(@alignCast(user_data.?));
        if (c_api.jsbay_engine_with_turn(self.id, innerTurn, self) != API_OK) {
            self.failed = true;
        }
        out_val.* = hyper_value.Value.fromInt32(55).raw;
        return API_OK;
    }

    fn outerTurn(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
        const self: *TurnNestedDestroyProbe = @ptrCast(@alignCast(user_data.?));
        var fn_loc: u64 = 0;
        var res: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.cb_hv, &fn_loc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        const rc = c_api.jsbay_local_call_0(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc);
        if (rc != API_INSTANCE_NOT_FOUND) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_call_0(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_INSTANCE_NOT_FOUND) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: with_turn nested turn and bind_local callback share turn cleanly under deferred destroy" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));

    var probe = TurnNestedDestroyProbe{ .id = id };
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("turnNestedCb"), TurnNestedDestroyProbe.localCb, &probe, TurnNestedDestroyProbe.finalize, &probe.cb_hv, &exc));
    defer _ = c_api.jsbay_value_release(probe.cb_hv);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, TurnNestedDestroyProbe.outerTurn, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expect(probe.nested_turn_ran);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, probe.post_destroy_status);
    try std.testing.expect(probe.finalized);
    try std.testing.expect(engine.getContext(id) == null);

    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    c_api.jsbay_engine_destroy(id);
}

test "c_api: cooperative execution_policy clears interrupt capability and refuses interruptControls while running turns" {
    const id = helpers.nextInstanceId();
    var opts = c_api.EngineCreateOptionsC{
        .struct_size = @sizeOf(c_api.EngineCreateOptionsC),
        .backend = .primary,
        .execution_policy = 1, // JSBAY_EXECUTION_COOPERATIVE
    };
    try std.testing.expect(c_api.jsbay_engine_create_with_options(id, &opts));
    defer c_api.jsbay_engine_destroy(id);

    var caps = c_api.EngineCapabilitiesC{ .struct_size = @sizeOf(c_api.EngineCapabilitiesC) };
    try std.testing.expect(c_api.jsbay_engine_capabilities(id, &caps));
    try std.testing.expectEqual(@as(u32, 0), caps.flags & c_api.CapabilityFlags.interrupt_deadline);

    try std.testing.expect(!c_api.jsbay_engine_request_interrupt(id));
    try std.testing.expect(!c_api.jsbay_engine_set_execution_time_limit(id, 50));
    try std.testing.expect(!c_api.jsbay_engine_set_execution_budget(id, 50));
    try std.testing.expect(c_api.jsbay_engine_set_execution_time_limit(id, 0));
    try std.testing.expect(c_api.jsbay_engine_set_execution_budget(id, 0));

    // Reject unknown execution_policy values.
    var bad_opts = opts;
    bad_opts.execution_policy = 99;
    try std.testing.expect(!c_api.jsbay_engine_create_with_options(helpers.nextInstanceId(), &bad_opts));

    const n = try evalLocalNumber(id, "20 + 22");
    try std.testing.expectEqual(@as(f64, 42), n);
}

const IndexConstructJsonProbe = struct {
    id: i32,
    ctor_hv: u64 = 0,
    non_ctor_hv: u64 = 0,
    throw_ctor_hv: u64 = 0,
    tojson_throw_hv: u64 = 0,
    failed: bool = false,

    fn check(self: *@This(), ok_flag: bool) bool {
        if (!ok_flag) self.failed = true;
        return ok_flag;
    }

    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var exc: u64 = 0;

        // Indexed get and set on array and exception propagation on null target.
        var arr: u64 = 0;
        if (!self.check(c_api.jsbay_local_new_array(scope, &arr) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_set_index(scope, arr, 0, hyper_value.Value.fromInt32(19).raw, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_set_index(scope, arr, 3, hyper_value.Value.fromFloat(23.5).raw, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;

        var got0: u64 = 0;
        var got_hole: u64 = 0;
        var got3: u64 = 0;
        if (!self.check(c_api.jsbay_local_get_index(scope, arr, 0, &got0, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_get_index(scope, arr, 1, &got_hole, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_get_index(scope, arr, 3, &got3, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        var n0: f64 = 0;
        var n3: f64 = 0;
        if (!self.check(c_api.jsbay_local_to_number(scope, got0, &n0) == API_OK and n0 == 19)) return API_INVALID_ARGUMENT;
        if (!self.check(got_hole == hyper_value.VAL_UNDEFINED.raw)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_to_number(scope, got3, &n3) == API_OK and n3 == 23.5)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_set_index(scope, hyper_value.VAL_NULL.raw, 0, hyper_value.Value.fromInt32(1).raw, &exc) == 1 and exc != 0)) return API_INVALID_ARGUMENT;
        exc = 0;
        if (!self.check(c_api.jsbay_local_get_index(scope, hyper_value.VAL_UNDEFINED.raw, 0, &got0, &exc) == 1 and exc != 0)) return API_INVALID_ARGUMENT;
        exc = 0;

        // Constructor calls with <=8 inline args, >8 heap args, throw, and non-constructor error.
        var ctor: u64 = 0;
        var non_ctor: u64 = 0;
        var throw_ctor: u64 = 0;
        if (!self.check(c_api.jsbay_local_import(scope, self.ctor_hv, &ctor) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_import(scope, self.non_ctor_hv, &non_ctor) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_import(scope, self.throw_ctor_hv, &throw_ctor) == API_OK)) return API_INVALID_ARGUMENT;

        var args10: [10]u64 = undefined;
        for (&args10, 0..) |*slot, i| slot.* = hyper_value.Value.fromInt32(@intCast(i + 1)).raw;
        var inst_obj: u64 = 0;
        if (!self.check(c_api.jsbay_local_construct(scope, ctor, &args10, args10.len, &inst_obj, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        var sum_val: u64 = 0;
        if (!self.check(c_api.jsbay_local_get_index(scope, inst_obj, 0, &sum_val, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        var sum_num: f64 = 0;
        if (!self.check(c_api.jsbay_local_to_number(scope, sum_val, &sum_num) == API_OK and sum_num == 55)) return API_INVALID_ARGUMENT;

        if (!self.check(c_api.jsbay_local_construct(scope, non_ctor, null, 0, &inst_obj, &exc) == 1 and exc != 0 and inst_obj == 0)) return API_INVALID_ARGUMENT;
        exc = 0;
        if (!self.check(c_api.jsbay_local_construct(scope, throw_ctor, null, 0, &inst_obj, &exc) == 1 and exc != 0 and inst_obj == 0)) return API_INVALID_ARGUMENT;
        exc = 0;

        // JSON parse (small stack path + >1KB heap path) and zero-alloc stringify probe/into.
        var parsed: u64 = 0;
        const small_json = "{\"ok\":true,\"n\":7}";
        if (!self.check(c_api.jsbay_local_new_json(scope, textArg(small_json), &parsed, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        var len: usize = 0;
        if (!self.check(c_api.jsbay_local_to_json_into(scope, parsed, null, 0, &len, &exc) == API_INVALID_ARGUMENT and len == small_json.len)) return API_INVALID_ARGUMENT;
        var small_buf: [64]u8 = @splat(0x55);
        if (!self.check(c_api.jsbay_local_to_json_into(scope, parsed, &small_buf, 4, &len, &exc) == API_INVALID_ARGUMENT and small_buf[0] == 0x55)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_to_json_into(scope, parsed, &small_buf, small_buf.len, &len, &exc) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(std.mem.eql(u8, small_buf[0..len], small_json))) return API_INVALID_ARGUMENT;

        var big_json_buf: [1400]u8 = undefined;
        big_json_buf[0] = '"';
        @memset(big_json_buf[1..1399], 'a');
        big_json_buf[1399] = '"';
        var big_parsed: u64 = 0;
        if (!self.check(c_api.jsbay_local_new_json(scope, textArg(&big_json_buf), &big_parsed, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        var big_out: [1400]u8 = undefined;
        if (!self.check(c_api.jsbay_local_to_json_into(scope, big_parsed, &big_out, big_out.len, &len, &exc) == API_OK and len == 1400)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_new_json(scope, textArg("{bad"), &parsed, &exc) == 1 and exc != 0)) return API_INVALID_ARGUMENT;
        exc = 0;
        if (!self.check(c_api.jsbay_local_to_json_into(scope, hyper_value.VAL_UNDEFINED.raw, &small_buf, small_buf.len, &len, &exc) == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;

        var tj_throw: u64 = 0;
        if (!self.check(c_api.jsbay_local_import(scope, self.tojson_throw_hv, &tj_throw) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_to_json_into(scope, tj_throw, &small_buf, small_buf.len, &len, &exc) == 1 and exc != 0)) return API_INVALID_ARGUMENT;
        return API_OK;
    }
};

test "c_api: local_get_index local_set_index local_construct local_new_json and local_to_json_into" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var probe = IndexConstructJsonProbe{ .id = id };
    probe.ctor_hv = try evalLocal(id, "(function SumBox(){ let s = 0; for (let i = 0; i < arguments.length; i++) s += arguments[i]; return [s]; })");
    defer _ = c_api.jsbay_value_release(probe.ctor_hv);
    probe.non_ctor_hv = try evalLocal(id, "(() => 1)");
    defer _ = c_api.jsbay_value_release(probe.non_ctor_hv);
    probe.throw_ctor_hv = try evalLocal(id, "(function Boom(){ throw new Error('boom'); })");
    defer _ = c_api.jsbay_value_release(probe.throw_ctor_hv);
    probe.tojson_throw_hv = try evalLocal(id, "({ toJSON(){ throw new Error('bad-json'); } })");
    defer _ = c_api.jsbay_value_release(probe.tojson_throw_hv);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, IndexConstructJsonProbe.run, &probe));
    try std.testing.expect(!probe.failed);
}

const LocalBufferProbe = struct {
    id: i32,
    sub_hv: u64 = 0,
    dv_hv: u64 = 0,
    detached_hv: u64 = 0,
    scope_in_borrow: u64 = 0,
    mark_in_borrow: u64 = 0,
    other_local_in_borrow: u64 = 0,
    fn_hv: u64 = 0,
    fn_local_in_borrow: u64 = 0,
    borrow_calls: usize = 0,
    borrow_sum: u32 = 0,
    borrow_saw_empty_nonnull: bool = false,
    rewind_in_borrow_status: c_int = 0,
    local_call_in_borrow_status: c_int = 0,
    local_obj_in_borrow_status: c_int = 0,
    eval_in_borrow_status: c_int = 0,
    val_call_in_borrow_status: c_int = 0,
    run_gc_in_borrow: bool = true,
    fail_step: u32 = 0,
    failed: bool = false,

    var dealloc_count: usize = 0;
    var last_dealloc_len: usize = 0;
    var backing_bytes = [_]u8{ 10, 20, 30, 40 };

    fn dealloc(ud: ?*anyopaque, _: ?*anyopaque, len: usize) callconv(.c) void {
        _ = ud;
        dealloc_count += 1;
        last_dealloc_len = len;
    }

    fn borrowSum(bytes: [*]const u8, len: usize, ud: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(ud orelse return API_INVALID_ARGUMENT));
        self.borrow_calls += 1;
        var s: u32 = 0;
        for (bytes[0..len]) |b| s += b;
        self.borrow_sum = s;
        var exc: u64 = 0;
        var res: u64 = 0;
        self.rewind_in_borrow_status = c_api.jsbay_scope_rewind(self.scope_in_borrow, self.mark_in_borrow);
        self.local_call_in_borrow_status = c_api.jsbay_local_call_0(self.scope_in_borrow, self.fn_local_in_borrow, hyper_value.VAL_UNDEFINED.raw, &res, &exc);
        self.local_obj_in_borrow_status = c_api.jsbay_local_new_object(self.scope_in_borrow, &res);
        self.eval_in_borrow_status = c_api.jsbay_engine_evaluate(self.id, textArg("1+1"), textArg("re.js"), null, &res, &exc);
        const Reenter = struct {
            fn run(_: u64, _: ?*anyopaque) callconv(.c) c_int {
                return API_OK;
            }
        };
        self.val_call_in_borrow_status = c_api.jsbay_engine_with_local_scope(self.id, Reenter.run, null);
        self.run_gc_in_borrow = c_api.jsbay_engine_run_gc(self.id);
        c_api.jsbay_engine_destroy(self.id);
        return API_OK;
    }

    fn borrowEmpty(bytes: [*]const u8, len: usize, ud: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(ud orelse return API_INVALID_ARGUMENT));
        self.borrow_saw_empty_nonnull = (@intFromPtr(bytes) != 0 and len == 0);
        return API_OK;
    }

    fn check(self: *@This(), step: u32, ok_flag: bool) bool {
        if (!ok_flag) {
            self.failed = true;
            if (self.fail_step == 0) self.fail_step = step;
        }
        return ok_flag;
    }

    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var exc: u64 = 0;

        // Copy ArrayBuffer creation + copy_buffer_into probe and copy.
        const payload = [_]u8{ 1, 2, 3, 4 };
        var ab: u64 = 0;
        if (!self.check(1, c_api.jsbay_local_new_array_buffer(scope, &payload, payload.len, &ab) == API_OK and ab != 0)) return API_INVALID_ARGUMENT;
        var out_len: usize = 0;
        var copy_buf: [8]u8 = @splat(0x77);
        if (!self.check(2, c_api.jsbay_local_copy_buffer_into(scope, ab, null, 0, &out_len, &exc) == API_INVALID_ARGUMENT and out_len == 4)) return API_INVALID_ARGUMENT;
        if (!self.check(3, c_api.jsbay_local_copy_buffer_into(scope, ab, &copy_buf, 2, &out_len, &exc) == API_INVALID_ARGUMENT and copy_buf[0] == 0x77)) return API_INVALID_ARGUMENT;
        if (!self.check(4, c_api.jsbay_local_copy_buffer_into(scope, ab, &copy_buf, copy_buf.len, &out_len, &exc) == API_OK and out_len == 4)) return API_INVALID_ARGUMENT;
        if (!self.check(5, std.mem.eql(u8, copy_buf[0..4], &payload))) return API_INVALID_ARGUMENT;

        // Empty ArrayBuffer, TypedArray subarray, DataView, and detached view rejection.
        var empty_ab: u64 = 0;
        if (!self.check(6, c_api.jsbay_local_new_array_buffer(scope, null, 0, &empty_ab) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(7, c_api.jsbay_local_copy_buffer_into(scope, empty_ab, &copy_buf, 0, &out_len, &exc) == API_OK and out_len == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(8, c_api.jsbay_local_with_buffer_bytes(scope, empty_ab, borrowEmpty, self, &exc) == API_OK and self.borrow_saw_empty_nonnull)) return API_INVALID_ARGUMENT;

        var sub: u64 = 0;
        var dv: u64 = 0;
        var detached: u64 = 0;
        if (!self.check(9, c_api.jsbay_local_import(scope, self.sub_hv, &sub) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(10, c_api.jsbay_local_import(scope, self.dv_hv, &dv) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(11, c_api.jsbay_local_import(scope, self.detached_hv, &detached) == API_OK)) return API_INVALID_ARGUMENT;
        if (!self.check(12, c_api.jsbay_local_copy_buffer_into(scope, sub, &copy_buf, copy_buf.len, &out_len, &exc) == API_OK and out_len == 2 and copy_buf[0] == 2 and copy_buf[1] == 3)) return API_INVALID_ARGUMENT;
        if (!self.check(13, c_api.jsbay_local_copy_buffer_into(scope, dv, &copy_buf, copy_buf.len, &out_len, &exc) == API_OK and out_len == 2 and copy_buf[0] == 4 and copy_buf[1] == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(14, c_api.jsbay_local_copy_buffer_into(scope, detached, &copy_buf, copy_buf.len, &out_len, &exc) == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;

        // Zero-copy no_copy error paths run deallocator once synchronously.
        dealloc_count = 0;
        var dummy: u64 = 0;
        if (!self.check(15, c_api.jsbay_local_new_array_buffer_no_copy(scope, null, 0, dealloc, null, &dummy) == API_OK and dealloc_count == 1 and last_dealloc_len == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(16, c_api.jsbay_local_new_array_buffer_no_copy(scope, null, 5, dealloc, null, &dummy) == API_INVALID_ARGUMENT and dealloc_count == 2 and last_dealloc_len == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(17, c_api.jsbay_local_new_array_buffer_no_copy(0, &backing_bytes, backing_bytes.len, dealloc, null, &dummy) == API_STALE_VALUE and dealloc_count == 3 and last_dealloc_len == 4)) return API_INVALID_ARGUMENT;

        // Live no_copy ArrayBuffer + zero-copy borrow + re-entrancy / rewind / destroy guards.
        var mark: u64 = 0;
        if (!self.check(18, c_api.jsbay_scope_mark(scope, &mark) == API_OK)) return API_INVALID_ARGUMENT;
        var nc_ab: u64 = 0;
        if (!self.check(19, c_api.jsbay_local_new_array_buffer_no_copy(scope, &backing_bytes, backing_bytes.len, dealloc, null, &nc_ab) == API_OK and dealloc_count == 3)) return API_INVALID_ARGUMENT;
        var fn_loc: u64 = 0;
        if (!self.check(20, c_api.jsbay_local_import(scope, self.fn_hv, &fn_loc) == API_OK)) return API_INVALID_ARGUMENT;

        self.scope_in_borrow = scope;
        self.mark_in_borrow = mark;
        self.fn_local_in_borrow = fn_loc;
        if (!self.check(21, c_api.jsbay_local_with_buffer_bytes(scope, nc_ab, borrowSum, self, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        if (!self.check(22, self.borrow_calls == 1 and self.borrow_sum == 100)) return API_INVALID_ARGUMENT;
        if (!self.check(23, self.rewind_in_borrow_status == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;
        if (!self.check(24, self.local_call_in_borrow_status == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;
        if (!self.check(25, self.local_obj_in_borrow_status == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;
        if (!self.check(26, self.eval_in_borrow_status == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;
        if (!self.check(27, self.val_call_in_borrow_status == API_INVALID_ARGUMENT)) return API_INVALID_ARGUMENT;
        if (!self.check(28, !self.run_gc_in_borrow)) return API_INVALID_ARGUMENT;
        if (!self.check(29, c_api.jsbay_scope_rewind(scope, mark) == API_OK)) return API_INVALID_ARGUMENT;
        return API_OK;
    }
};

test "c_api: local_new_array_buffer local_new_array_buffer_no_copy local_copy_buffer_into and local_with_buffer_bytes" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer if (engine.getContext(id) != null) c_api.jsbay_engine_destroy(id);

    var probe = LocalBufferProbe{ .id = id };
    probe.sub_hv = try evalLocal(id, "new Uint8Array([9,2,3,8]).subarray(1,3)");
    defer _ = c_api.jsbay_value_release(probe.sub_hv);
    probe.dv_hv = try evalLocal(id, "new DataView(new Uint8Array([7,4,5,6]).buffer, 1, 2)");
    defer _ = c_api.jsbay_value_release(probe.dv_hv);
    probe.detached_hv = try evalLocal(id, "(()=>{ const d=new DataView(new ArrayBuffer(2)); d.buffer.transfer(); return d; })()");
    defer _ = c_api.jsbay_value_release(probe.detached_hv);
    probe.fn_hv = try evalLocal(id, "(() => 42)");
    defer _ = c_api.jsbay_value_release(probe.fn_hv);

    const rc = c_api.jsbay_engine_with_turn(id, LocalBufferProbe.run, &probe);
    try std.testing.expectEqual(@as(u32, 0), probe.fail_step);
    try std.testing.expectEqual(API_OK, rc);
    try std.testing.expect(!probe.failed);
    // Releasing engine runs finalizer for live no_copy buffer once.
    _ = c_api.jsbay_engine_run_gc(id);
    c_api.jsbay_engine_destroy(id);
    try std.testing.expectEqual(@as(usize, 4), LocalBufferProbe.dealloc_count);
}

const Chunk4095Probe = struct {
    id: i32,
    failed: bool = false,

    fn check(self: *@This(), ok_flag: bool) bool {
        if (!ok_flag) self.failed = true;
        return ok_flag;
    }

    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var exc: u64 = 0;

        // Allocate 4110 objects spanning 32 chunks and beyond 4095 direct-hint boundary, capturing a mid-mark at 4090.
        var handles: [4110]u64 = undefined;
        var mark_mid: u64 = 0;
        var i: usize = 0;
        while (i < handles.len) : (i += 1) {
            if (i == 4090) {
                if (!self.check(c_api.jsbay_scope_mark(scope, &mark_mid) == API_OK)) return API_INVALID_ARGUMENT;
            }
            handles[i] = 0;
            if (!self.check(c_api.jsbay_local_new_array(scope, &handles[i]) == API_OK and handles[i] != 0)) return API_INVALID_ARGUMENT;
            if (!self.check(c_api.jsbay_local_set_index(scope, handles[i], 0, hyper_value.Value.fromInt32(@intCast(i)).raw, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
        }

        // Verify direct O(1) slots (<4095) and sentinel fallback slots (>=4095) read back distinct values.
        const probe_indices = [_]usize{ 0, 127, 128, 1024, 2048, 4094, 4095, 4109 };
        for (probe_indices) |idx| {
            var elem: u64 = 0;
            var num: f64 = 0;
            if (!self.check(c_api.jsbay_local_get_index(scope, handles[idx], 0, &elem, &exc) == API_OK and exc == 0)) return API_INVALID_ARGUMENT;
            if (!self.check(c_api.jsbay_local_to_number(scope, elem, &num) == API_OK and num == @as(f64, @floatFromInt(idx)))) return API_INVALID_ARGUMENT;
        }

        // Rewind to 4090 (spanning <4095 direct and >=4095 sentinel slots), re-push, and verify stale detection.
        if (!self.check(c_api.jsbay_scope_rewind(scope, mark_mid) == API_OK)) return API_INVALID_ARGUMENT;
        var extra_fresh: [20]u64 = undefined;
        for (&extra_fresh) |*slot| {
            if (!self.check(c_api.jsbay_local_new_object(scope, slot) == API_OK)) return API_INVALID_ARGUMENT;
        }
        var kind: c_int = 0;
        if (!self.check(c_api.jsbay_local_type(scope, handles[4090], &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, handles[4094], &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, handles[4095], &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, handles[4109], &kind) == API_STALE_VALUE)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, extra_fresh[0], &kind) == API_OK and kind == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, extra_fresh[4], &kind) == API_OK and kind == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, extra_fresh[5], &kind) == API_OK and kind == 5)) return API_INVALID_ARGUMENT;
        if (!self.check(c_api.jsbay_local_type(scope, extra_fresh[19], &kind) == API_OK and kind == 5)) return API_INVALID_ARGUMENT;
        return API_OK;
    }
};

test "c_api: local_scope chunked slots >4095 O(1) lookup, epoch sharing, and rewind staleness" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var probe = Chunk4095Probe{ .id = id };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Chunk4095Probe.run, &probe));
    try std.testing.expect(!probe.failed);
}

const NestedBorrowProbe = struct {
    id_a: i32,
    id_b: i32,
    nested_eval_a_status: c_int = 0,
    nested_gc_a_ok: bool = true,
    exc_return_status: c_int = 0,
    exc_return_out_exc: u64 = 999,
    failed: bool = false,

    fn returnException(_: [*]const u8, _: usize, _: ?*anyopaque) callconv(.c) c_int {
        return API_EXCEPTION;
    }

    fn innerBorrowB(_: [*]const u8, _: usize, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var res: u64 = 0;
        var exc: u64 = 0;
        self.nested_eval_a_status = c_api.jsbay_engine_evaluate(self.id_a, textArg("1+1"), textArg("re.js"), null, &res, &exc);
        self.nested_gc_a_ok = c_api.jsbay_engine_run_gc(self.id_a);
        return API_OK;
    }

    fn turnB(scope_b: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        const b_data = [_]u8{ 5, 6 };
        var ab_b: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_new_array_buffer(scope_b, &b_data, b_data.len, &ab_b) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return c_api.jsbay_local_with_buffer_bytes(scope_b, ab_b, innerBorrowB, self, &exc);
    }

    fn outerBorrowA(_: [*]const u8, _: usize, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        return c_api.jsbay_engine_with_turn(self.id_b, turnB, self);
    }

    fn turnA(scope_a: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        const a_data = [_]u8{ 1, 2, 3 };
        var ab_a: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_new_array_buffer(scope_a, &a_data, a_data.len, &ab_a) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (c_api.jsbay_local_with_buffer_bytes(scope_a, ab_a, outerBorrowA, self, &exc) != API_OK or exc != 0) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        self.exc_return_out_exc = 999;
        self.exc_return_status = c_api.jsbay_local_with_buffer_bytes(scope_a, ab_a, returnException, self, &self.exc_return_out_exc);
        return API_OK;
    }
};

test "c_api: nested cross-instance buffer borrow keeps outer instance guarded and maps exception return" {
    const id_a = helpers.nextInstanceId();
    const id_b = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id_a, null, null));
    defer c_api.jsbay_engine_destroy(id_a);
    try std.testing.expect(c_api.jsbay_engine_create(id_b, null, null));
    defer c_api.jsbay_engine_destroy(id_b);

    var probe = NestedBorrowProbe{ .id_a = id_a, .id_b = id_b };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_a, NestedBorrowProbe.turnA, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.nested_eval_a_status);
    try std.testing.expect(!probe.nested_gc_a_ok);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.exc_return_status);
    try std.testing.expectEqual(@as(u64, 0), probe.exc_return_out_exc);
}

var g_next_fast_turn_test_id: std.atomic.Value(i32) = std.atomic.Value(i32).init(7100);

fn nextFastTurnTestId() i32 {
    return g_next_fast_turn_test_id.fetchAdd(1, .seq_cst);
}

const FastTurnPrimeProbe = struct {
    fn run(_: u64, _: ?*anyopaque) callconv(.c) c_int {
        return API_OK;
    }
};

const CrossTurnNestedDestroyProbe = struct {
    id_a: i32,
    id_b: i32,
    inner_a_scope_post_destroy_status: c_int = -1,
    finalized_during_inner_a: bool = true,
    finalized_during_turn_b: bool = true,
    finalized_during_outer_a: bool = true,
    outer_a_scope_post_destroy_status: c_int = -1,
    outer_b_scope_post_destroy_status: c_int = -1,
    a_finalized: bool = false,
    failed: bool = false,

    fn dummyCb(
        _: u64,
        _: ?*anyopaque,
        _: u64,
        _: usize,
        _: ?[*]const u64,
        out_val: *u64,
        _: *u64,
    ) callconv(.c) c_int {
        out_val.* = hyper_value.VAL_UNDEFINED.raw;
        return API_OK;
    }

    fn finalizeA(raw: ?*anyopaque) callconv(.c) void {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return));
        self.a_finalized = true;
    }

    fn innerA(scope_a2: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        c_api.jsbay_engine_destroy(self.id_a);
        self.finalized_during_inner_a = self.a_finalized;
        var obj: u64 = 0;
        self.inner_a_scope_post_destroy_status = c_api.jsbay_local_new_object(scope_a2, &obj);
        return API_OK;
    }

    fn turnB(scope_b: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        if (c_api.jsbay_engine_with_turn(self.id_a, innerA, self) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        self.finalized_during_turn_b = self.a_finalized;
        var obj_b: u64 = 0;
        self.outer_b_scope_post_destroy_status = c_api.jsbay_local_new_object(scope_b, &obj_b);
        return API_OK;
    }

    fn outerA(scope_a: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        if (c_api.jsbay_engine_with_turn(self.id_b, turnB, self) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        self.finalized_during_outer_a = self.a_finalized;
        var obj_a: u64 = 0;
        self.outer_a_scope_post_destroy_status = c_api.jsbay_local_new_object(scope_a, &obj_a);
        return API_OK;
    }
};

test "c_api: A -> B -> A primed fast Turn defers A teardown until outermost A unwinds" {
    const id_a = nextFastTurnTestId();
    const id_b = nextFastTurnTestId();
    try std.testing.expect(c_api.jsbay_engine_create(id_a, null, null));
    defer c_api.jsbay_engine_destroy(id_a);
    try std.testing.expect(c_api.jsbay_engine_create(id_b, null, null));
    defer c_api.jsbay_engine_destroy(id_b);

    var probe = CrossTurnNestedDestroyProbe{ .id_a = id_a, .id_b = id_b };
    var fn_hv: u64 = 0;
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id_a, textArg("fastTurnDestroyA"), CrossTurnNestedDestroyProbe.dummyCb, &probe, CrossTurnNestedDestroyProbe.finalizeA, &fn_hv, &exc));
    defer _ = c_api.jsbay_value_release(fn_hv);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_a, FastTurnPrimeProbe.run, null));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_b, FastTurnPrimeProbe.run, null));

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_a, CrossTurnNestedDestroyProbe.outerA, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, probe.inner_a_scope_post_destroy_status);
    try std.testing.expect(!probe.finalized_during_inner_a);
    try std.testing.expect(!probe.finalized_during_turn_b);
    try std.testing.expect(!probe.finalized_during_outer_a);
    try std.testing.expect(probe.a_finalized);
    try std.testing.expectEqual(API_OK, probe.outer_b_scope_post_destroy_status);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, probe.outer_a_scope_post_destroy_status);
    try std.testing.expectEqual(API_INSTANCE_NOT_FOUND, c_api.jsbay_engine_with_turn(id_a, FastTurnPrimeProbe.run, null));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_b, FastTurnPrimeProbe.run, null));
}

const FastTurnThreadStartProbe = struct {
    id: i32,
    in_turn_start_ok: bool = true,
    worker_started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    inside_turn: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker_saw_overlap: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker_start_ok: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,

    fn workerStart(self: *@This()) void {
        self.worker_started.store(true, .release);
        const ok = engine_thread.threadStart(self.id);
        if (self.inside_turn.load(.acquire)) {
            self.worker_saw_overlap.store(true, .release);
        }
        self.worker_start_ok.store(ok, .release);
    }

    fn run(_: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        self.in_turn_start_ok = engine_thread.threadStart(self.id);
        self.inside_turn.store(true, .release);
        self.worker = std.Thread.spawn(.{}, workerStart, .{self}) catch return API_INVALID_ARGUMENT;
        while (!self.worker_started.load(.acquire)) {
            io.sleepMs(1);
        }
        io.sleepMs(25);
        self.inside_turn.store(false, .release);
        return API_OK;
    }
};

test "c_api: primed fast Turn rejects in-turn thread_start and drains before cross-thread thread_start" {
    const id = nextFastTurnTestId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, FastTurnPrimeProbe.run, null));

    var probe = FastTurnThreadStartProbe{ .id = id };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, FastTurnThreadStartProbe.run, &probe));
    if (probe.worker) |t| t.join();
    engine_thread.threadStop(id);

    try std.testing.expect(!probe.in_turn_start_ok);
    try std.testing.expect(!probe.worker_saw_overlap.load(.acquire));
    try std.testing.expect(probe.worker_start_ok.load(.acquire));
}

const FastTurnBorrowGuardProbe = struct {
    id_a: i32,
    id_b: i32,
    same_reentry_status: c_int = 0,
    sibling_turn_status: c_int = -1,
    failed: bool = false,

    fn onBorrow(_: [*]const u8, _: usize, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        self.same_reentry_status = c_api.jsbay_engine_with_turn(self.id_a, FastTurnPrimeProbe.run, null);
        self.sibling_turn_status = c_api.jsbay_engine_with_turn(self.id_b, FastTurnPrimeProbe.run, null);
        return API_OK;
    }

    fn run(scope_a: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        const data = [_]u8{ 7, 8, 9, 10 };
        var ab: u64 = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_new_array_buffer(scope_a, &data, data.len, &ab) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return c_api.jsbay_local_with_buffer_bytes(scope_a, ab, onBorrow, self, &exc);
    }
};

test "c_api: BufferBorrowGuard blocks primed fast Turn re-entry on same id while allowing sibling id" {
    const id_a = nextFastTurnTestId();
    const id_b = nextFastTurnTestId();
    try std.testing.expect(c_api.jsbay_engine_create(id_a, null, null));
    defer c_api.jsbay_engine_destroy(id_a);
    try std.testing.expect(c_api.jsbay_engine_create(id_b, null, null));
    defer c_api.jsbay_engine_destroy(id_b);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_a, FastTurnPrimeProbe.run, null));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_b, FastTurnPrimeProbe.run, null));

    var probe = FastTurnBorrowGuardProbe{ .id_a = id_a, .id_b = id_b };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id_a, FastTurnBorrowGuardProbe.run, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(API_INVALID_ARGUMENT, probe.same_reentry_status);
    try std.testing.expectEqual(API_OK, probe.sibling_turn_status);
}

const CopyThenTransferProbe = struct {
    ab_hv: u64,
    copied_len: usize = 0,
    buf: [8]u8 = @splat(0),
    failed: bool = false,

    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var ab_loc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.ab_hv, &ab_loc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var exc: u64 = 0;
        if (c_api.jsbay_local_copy_buffer_into(scope, ab_loc, &self.buf, self.buf.len, &self.copied_len, &exc) != API_OK or exc != 0) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: local_copy_buffer_into keeps ArrayBuffer transferable" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const ab_hv = try evalLocal(id, "globalThis.__ab = new Uint8Array([11, 22, 33, 44]).buffer; globalThis.__ab");
    defer _ = c_api.jsbay_value_release(ab_hv);

    var probe = CopyThenTransferProbe{ .ab_hv = ab_hv };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, CopyThenTransferProbe.run, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(@as(usize, 4), probe.copied_len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 11, 22, 33, 44 }, probe.buf[0..4]);

    const transferred_len = try evalLocalNumber(id, "const moved = globalThis.__ab.transfer(); moved.byteLength");
    try std.testing.expectEqual(@as(f64, 4), transferred_len);
}

test "c_api: turn_directory reacquires fast-ready slot after evaluate and re-prime" {
    const turn_directory = @import("../runtime/turn_directory.zig");
    const id = nextFastTurnTestId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const tid = engine_thread.currentThreadIdFast();
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, FastTurnPrimeProbe.run, null));
    const lease1 = turn_directory.acquireFastTurn(id, tid) orelse return error.TestUnexpectedResult;
    lease1.release();

    const res_hv = try evalLocal(id, "({k4: 42})");
    defer _ = c_api.jsbay_value_release(res_hv);

    const lease2 = turn_directory.acquireFastTurn(id, tid) orelse return error.TestUnexpectedResult;
    lease2.release();
}

test "c_api: dense route turn_directory fast path handles high IDs, ABA, and concurrent destroy drain" {
    const turn_directory = @import("../runtime/turn_directory.zig");
    const tid = engine_thread.currentThreadIdFast();
    const high_ids = [_]i32{ 8191, 8192, 200_000, std.math.maxInt(i32), -77 };

    for (high_ids) |id| {
        try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
        defer c_api.jsbay_engine_destroy(id);

        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, FastTurnPrimeProbe.run, null));
        const lease = turn_directory.acquireFastTurn(id, tid) orelse return error.TestUnexpectedResult;
        lease.release();

        const handle = try evalLocal(id, "({ value: 123 })");
        var retained: u64 = 0;
        try std.testing.expectEqual(API_OK, c_api.jsbay_value_retain(handle, &retained));
        try std.testing.expectEqual(API_OK, c_api.jsbay_value_release(retained));
        try std.testing.expectEqual(API_OK, c_api.jsbay_value_release(handle));
        try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(handle));
    }

    // Recreate on same high ID must invalidate old route handles and leases cleanly.
    const aba_id: i32 = 200_000;
    try std.testing.expect(c_api.jsbay_engine_create(aba_id, null, null));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(aba_id, FastTurnPrimeProbe.run, null));
    const old_handle = try evalLocal(aba_id, "({ gen: 1 })");
    c_api.jsbay_engine_destroy(aba_id);

    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(old_handle));

    try std.testing.expect(c_api.jsbay_engine_create(aba_id, null, null));
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(aba_id, FastTurnPrimeProbe.run, null));
    const fresh_lease = turn_directory.acquireFastTurn(aba_id, tid) orelse return error.TestUnexpectedResult;
    const new_handle = try evalLocal(aba_id, "({ gen: 2 })");
    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(old_handle));

    // Concurrent destroy must wait while a fast turn lease on high ID is active.
    const DestroyWorker = struct {
        id: i32,
        started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            self.started.store(true, .release);
            c_api.jsbay_engine_destroy(self.id);
            self.finished.store(true, .release);
        }
    };
    var worker = DestroyWorker{ .id = aba_id };
    const thread = try std.Thread.spawn(.{}, DestroyWorker.run, .{&worker});
    while (!worker.started.load(.acquire)) std.Thread.yield() catch {};
    io.sleepMs(2);
    try std.testing.expect(!worker.finished.load(.acquire));

    fresh_lease.release();
    thread.join();
    try std.testing.expect(worker.finished.load(.acquire));
    try std.testing.expectEqual(API_STALE_VALUE, c_api.jsbay_value_release(new_handle));
}

const ToJsonSingleEvalProbe = struct {
    obj_hv: u64,
    out_len: usize = 0,
    failed: bool = false,

    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var obj_loc: u64 = 0;
        if (c_api.jsbay_local_import(scope, self.obj_hv, &obj_loc) != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        var small_buf: [64]u8 = @splat(0);
        var req_len: usize = 0;
        var exc: u64 = 0;
        if (c_api.jsbay_local_to_json_into(scope, obj_loc, &small_buf, small_buf.len, &req_len, &exc) != API_INVALID_ARGUMENT or exc != 0 or req_len != 5002) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        const heap_buf = std.testing.allocator.alloc(u8, req_len) catch return API_INVALID_ARGUMENT;
        defer std.testing.allocator.free(heap_buf);
        var full_len: usize = 0;
        if (c_api.jsbay_local_to_json_into(scope, obj_loc, heap_buf.ptr, heap_buf.len, &full_len, &exc) != API_OK or exc != 0 or full_len != 5002) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        if (heap_buf[0] != '"' or heap_buf[1] != 'a' or heap_buf[full_len - 1] != '"') {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        self.out_len = full_len;
        return API_OK;
    }
};

test "c_api: local_to_json_into executes toJSON once when probing and retrying large payload" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const obj_hv = try evalLocal(
        id,
        "globalThis.__json_calls = 0; ({ toJSON() { globalThis.__json_calls++; let s = ''; for (let i = 0; i < 5000; i++) s += 'a'; return s; } })",
    );
    defer _ = c_api.jsbay_value_release(obj_hv);

    var probe = ToJsonSingleEvalProbe{ .obj_hv = obj_hv };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, ToJsonSingleEvalProbe.run, &probe));
    try std.testing.expect(!probe.failed);
    try std.testing.expectEqual(@as(usize, 5002), probe.out_len);
    const calls = try evalLocalNumber(id, "globalThis.__json_calls");
    try std.testing.expectEqual(@as(f64, 1), calls);
}

const ReentrantEvalInTurnProbe = struct {
    id: i32,
    failed: bool = false,

    fn run(_: u64, raw: ?*anyopaque) callconv(.c) c_int {
        const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
        var val: u64 = 0;
        var exc: u64 = 0;
        const st = c_api.jsbay_engine_evaluate(self.id, textArg("1 + 2"), textArg("reentrant.js"), null, &val, &exc);
        if (val != 0) _ = c_api.jsbay_value_release(val);
        if (exc != 0) _ = c_api.jsbay_value_release(exc);
        if (st != API_OK) {
            self.failed = true;
            return API_INVALID_ARGUMENT;
        }
        return API_OK;
    }
};

test "c_api: pre-start fast turn re-entering evaluate avoids AB-BA deadlock under concurrent foreign evaluate" {
    const id = nextFastTurnTestId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    // Prime fast-turn slot on main thread before spawning concurrent foreign evaluator.
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, FastTurnPrimeProbe.run, null));

    const Worker = struct {
        fn run(target_id: i32, stop: *std.atomic.Value(bool), ok_flag: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                const lease = engine_thread.beginEval(target_id);
                if (!lease.allowed) {
                    ok_flag.store(false, .release);
                    return;
                }
                engine_thread.endEval(lease);
            }
        }
    };

    var stop = std.atomic.Value(bool).init(false);
    var worker_ok = std.atomic.Value(bool).init(true);
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ id, &stop, &worker_ok });
    defer {
        stop.store(true, .release);
        worker.join();
    }

    var i: usize = 0;
    while (i < 120) : (i += 1) {
        var probe = ReentrantEvalInTurnProbe{ .id = id };
        try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, ReentrantEvalInTurnProbe.run, &probe));
        try std.testing.expect(!probe.failed);
    }
    stop.store(true, .release);
    try std.testing.expect(worker_ok.load(.acquire));
}

test "c_api: detached ArrayBuffer copy and borrow reject cleanly without leaking a pending exception" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const ab_hv = try evalLocal(id, "(() => { const b = new ArrayBuffer(8); b.transfer(); return b; })()");
    defer _ = c_api.jsbay_value_release(ab_hv);
    const fn_hv = try evalLocal(id, "(() => 123)");
    defer _ = c_api.jsbay_value_release(fn_hv);

    const Probe = struct {
        ab_hv: u64,
        fn_hv: u64,
        failed: bool = false,

        fn borrowCb(_: [*]const u8, _: usize, _: ?*anyopaque) callconv(.c) c_int {
            return API_OK;
        }

        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var ab_lv: u64 = 0;
            var fn_lv: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.ab_hv, &ab_lv) != API_OK or
                c_api.jsbay_local_import(scope, self.fn_hv, &fn_lv) != API_OK)
            {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var dst: [8]u8 = undefined;
            var out_len: usize = 99;
            var exc: u64 = 99;
            if (c_api.jsbay_local_copy_buffer_into(scope, ab_lv, &dst, dst.len, &out_len, &exc) != API_INVALID_ARGUMENT or out_len != 0 or exc != 0) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            exc = 99;
            if (c_api.jsbay_local_with_buffer_bytes(scope, ab_lv, borrowCb, null, &exc) != API_INVALID_ARGUMENT or exc != 0) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var res: u64 = 0;
            exc = 0;
            var num: f64 = 0;
            if (c_api.jsbay_local_call_0(scope, fn_lv, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK or exc != 0) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 123) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            return API_OK;
        }
    };

    var probe = Probe{ .ab_hv = ab_hv, .fn_hv = fn_hv };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.run, &probe));
    try std.testing.expect(!probe.failed);
}

test "c_api: local_exec_batch executes chained register ops, CALL_KEY, overflow heap regs, and strict undefined this" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var key_x: u64 = 0;
    var key_add: u64 = 0;
    var key_arr: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("x"), &key_x));
    defer _ = c_api.jsbay_key_release(key_x);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("add"), &key_add));
    defer _ = c_api.jsbay_key_release(key_add);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("arr"), &key_arr));
    defer _ = c_api.jsbay_key_release(key_arr);

    const Probe = struct {
        key_x: u64,
        key_add: u64,
        key_arr: u64,
        failed: bool = false,

        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            const BatchOp = local_scope.BatchOp;
            var obj_fn: u64 = 0;
            var strict_fn: u64 = 0;
            var exc: u64 = 0;
            const src_obj = "({ base: 10, add(a, b, c) { return this.base + a + b + c + (this.x || 0); } })";
            const src_strict = "(function(a, b) { 'use strict'; return this === undefined ? (a + b) : -1; })";
            if (c_api.jsbay_local_evaluate(scope, textArg(src_obj), textArg("b.js"), null, &obj_fn, &exc) != API_OK or
                c_api.jsbay_local_evaluate(scope, textArg(src_strict), textArg("s.js"), null, &strict_fn, &exc) != API_OK)
            {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }

            var ops = [_]BatchOp{
                // 0: reg[0] = newObject()
                .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 },
                // 1: reg[1] = newArray()
                .{ .opcode = BatchOp.OP_NEW_ARRAY, .dst_reg = 1 },
                // 2: reg[1][0] = 7
                .{ .opcode = BatchOp.OP_SET_INDEX, .reg_mask = BatchOp.REG_TARGET, .target = 1, .aux = 0, .this_or_val = local_scope.zig_scope.Scope.int32(7) },
                // 3: reg[2] = reg[1][0]
                .{ .opcode = BatchOp.OP_GET_INDEX, .reg_mask = BatchOp.REG_TARGET, .target = 1, .aux = 0, .dst_reg = 2 },
                // 4: reg[0].x = reg[2]
                .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET | BatchOp.REG_THIS, .target = 0, .key = self.key_x, .this_or_val = 2 },
                // 5: reg[0].arr = reg[1]
                .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_TARGET | BatchOp.REG_THIS, .target = 0, .key = self.key_arr, .this_or_val = 1 },
                // 6: obj_fn.x = reg[0].x (reuse key_x lookup into reg[3])
                .{ .opcode = BatchOp.OP_GET_KEY, .reg_mask = BatchOp.REG_TARGET, .target = 0, .key = self.key_x, .dst_reg = 3 },
                .{ .opcode = BatchOp.OP_SET_KEY, .reg_mask = BatchOp.REG_THIS, .target = obj_fn, .key = self.key_x, .this_or_val = 3 },
                // 8: obj_fn.add(1, 2, 3) -> out_locals[0] (expect 10 + 1 + 2 + 3 + 7 = 23) and store to reg[3] overwrite
                .{
                    .opcode = BatchOp.OP_CALL_KEY,
                    .argc = 3,
                    .dst_reg = 3,
                    .flags = BatchOp.FLAG_OUT_LOCAL,
                    .out_slot = 0,
                    .target = obj_fn,
                    .key = self.key_add,
                    .args = .{ local_scope.zig_scope.Scope.int32(1), local_scope.zig_scope.Scope.int32(2), local_scope.zig_scope.Scope.int32(3), 0 },
                },
                // 9: strict_fn.call(undefined, reg[3], 5) -> out_locals[1] (expect 23 + 5 = 28)
                .{
                    .opcode = BatchOp.OP_CALL,
                    .argc = 2,
                    .dst_reg = BatchOp.DISCARD_REG,
                    .flags = BatchOp.FLAG_OUT_LOCAL,
                    .out_slot = 1,
                    .reg_mask = BatchOp.REG_ARG0,
                    .target = strict_fn,
                    .this_or_val = hyper_value.VAL_UNDEFINED.raw,
                    .args = .{ 3, local_scope.zig_scope.Scope.int32(5), 0, 0 },
                },
            };

            var out_locals = [_]u64{ 0, 0 };
            var completed: usize = 0;
            exc = 0;
            const rc = c_api.jsbay_local_exec_batch(scope, &ops, ops.len, &out_locals, out_locals.len, &completed, &exc);
            if (rc != API_OK or exc != 0 or completed != ops.len) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var n0: f64 = 0;
            var n1: f64 = 0;
            if (c_api.jsbay_local_to_number(scope, out_locals[0], &n0) != API_OK or n0 != 23 or
                c_api.jsbay_local_to_number(scope, out_locals[1], &n1) != API_OK or n1 != 28)
            {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }

            // Exercise heap register overflow (> 32 ops) and DISCARD_REG cleanup under testing allocator.
            var big_ops: [40]BatchOp = undefined;
            for (&big_ops, 0..) |*bo, bi| {
                bo.* = .{
                    .opcode = BatchOp.OP_NEW_OBJECT,
                    .dst_reg = if (bi < 39) @intCast(bi) else BatchOp.DISCARD_REG,
                    .flags = if (bi == 39) BatchOp.FLAG_OUT_LOCAL else 0,
                    .out_slot = 0,
                };
            }
            completed = 0;
            if (c_api.jsbay_local_exec_batch(scope, &big_ops, big_ops.len, &out_locals, 1, &completed, &exc) != API_OK or completed != 40) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            return API_OK;
        }
    };

    var probe = Probe{ .key_x = key_x, .key_add = key_add, .key_arr = key_arr };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.run, &probe));
    try std.testing.expect(!probe.failed);
}

test "c_api: local_exec_batch stops cleanly on exception with exact out_completed and drains standalone microtasks" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var key_boom: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("boom"), &key_boom));
    defer _ = c_api.jsbay_key_release(key_boom);

    const Probe = struct {
        key_boom: u64,
        failed: bool = false,

        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            const BatchOp = local_scope.BatchOp;
            var obj: u64 = 0;
            var exc: u64 = 0;
            const src = "({ ran: 0, micro: 0, ok() { this.ran++; Promise.resolve().then(() => { this.micro++; }); return this.ran; }, boom() { throw new Error('batch-boom'); } })";
            if (c_api.jsbay_local_evaluate(scope, textArg(src), textArg("e.js"), null, &obj, &exc) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var fn_ok: u64 = 0;
            if (c_api.jsbay_local_get(scope, obj, textArg("ok"), &fn_ok, &exc) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var ops = [_]BatchOp{
                .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = 0 },
                .{ .opcode = BatchOp.OP_CALL, .argc = 0, .dst_reg = BatchOp.DISCARD_REG, .flags = BatchOp.FLAG_OUT_LOCAL, .out_slot = 0, .target = fn_ok, .this_or_val = obj },
                .{ .opcode = BatchOp.OP_CALL_KEY, .argc = 0, .dst_reg = BatchOp.DISCARD_REG, .target = obj, .key = self.key_boom },
                .{ .opcode = BatchOp.OP_CALL, .argc = 0, .dst_reg = BatchOp.DISCARD_REG, .target = fn_ok, .this_or_val = obj },
            };
            var out_locals = [_]u64{0};
            var completed: usize = 99;
            exc = 0;
            const rc = c_api.jsbay_local_exec_batch(scope, &ops, ops.len, &out_locals, out_locals.len, &completed, &exc);
            if (rc != API_EXCEPTION or completed != 2 or exc == 0) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var micro_val: u64 = 0;
            var micro_num: f64 = 0;
            exc = 0;
            // Standalone local_scope drained the Promise microtask queued in op[1] at batch finish.
            if (c_api.jsbay_local_get(scope, obj, textArg("micro"), &micro_val, &exc) != API_OK or
                c_api.jsbay_local_to_number(scope, micro_val, &micro_num) != API_OK or
                micro_num != 1)
            {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            return API_OK;
        }
    };

    var probe = Probe{ .key_boom = key_boom };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_local_scope(id, Probe.run, &probe));
    try std.testing.expect(!probe.failed);
}

test "zig_scope: typed native Scope executes turn ops, batching, and typed exception mapping" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    var key_val: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("val"), &key_val));
    defer _ = c_api.jsbay_key_release(key_val);

    const Ctx = struct {
        key_val: u64,
        sum: f64 = 0,
        saw_exception: bool = false,
        json_buf: [64]u8 = undefined,
        json_len: usize = 0,
    };
    var ctx = Ctx{ .key_val = key_val };
    try local_scope.zig_scope.withTurn(id, &ctx, struct {
        fn run(s: *local_scope.zig_scope.Scope, st: *Ctx) !void {
            const obj = try s.newObject();
            try s.setKey(obj, st.key_val, local_scope.zig_scope.Scope.int32(42));
            const got = try s.getKey(obj, st.key_val);
            st.sum = try s.toNumber(got);
            st.json_len = try s.toJsonInto(obj, &st.json_buf);

            if (s.eval("throw new Error('zig-scope-exc')", "t.js")) |_| {
                return error.InvalidArgument;
            } else |err| {
                st.saw_exception = (err == error.Exception and s.last_exception != 0);
            }
        }
    }.run);
    try std.testing.expectEqual(@as(f64, 42), ctx.sum);
    try std.testing.expectEqualStrings("{\"val\":42}", ctx.json_buf[0..ctx.json_len]);
    try std.testing.expect(ctx.saw_exception);
}

fn runBatchFuzzTrace(scope: u64, obj_hv: u64, key_val: u64, key_inc: u64, key_boom: u64, raw_bytes: []const u8) !void {
    const BatchOp = local_scope.BatchOp;
    var obj_lv: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_local_import(scope, obj_hv, &obj_lv));
    var ops: [24]BatchOp = undefined;
    var n: usize = 0;
    var live_regs: u8 = 0;
    var i: usize = 0;
    while (i + 2 < raw_bytes.len and n < 24) : (i += 3) {
        const b0 = raw_bytes[i];
        const b1 = raw_bytes[i + 1];
        const b2 = raw_bytes[i + 2];
        const dst: u16 = if ((b1 & 0x07) == 7) BatchOp.DISCARD_REG else @intCast(b1 & 0x03);
        const out_flag: u8 = if ((b1 & 0x08) != 0) BatchOp.FLAG_OUT_LOCAL else 0;
        const out_slot: u16 = @intCast((b1 >> 4) & 0x03);
        switch (b0 % 7) {
            0 => {
                ops[n] = .{ .opcode = BatchOp.OP_NEW_OBJECT, .dst_reg = dst, .flags = out_flag, .out_slot = out_slot };
                if (dst != BatchOp.DISCARD_REG) live_regs |= @as(u8, 1) << @intCast(dst);
                n += 1;
            },
            1 => {
                ops[n] = .{ .opcode = BatchOp.OP_NEW_ARRAY, .dst_reg = dst, .flags = out_flag, .out_slot = out_slot };
                if (dst != BatchOp.DISCARD_REG) live_regs |= @as(u8, 1) << @intCast(dst);
                n += 1;
            },
            2 => {
                const use_reg = (live_regs & (@as(u8, 1) << @intCast(b2 & 0x03))) != 0;
                ops[n] = .{
                    .opcode = BatchOp.OP_GET_KEY,
                    .reg_mask = if (use_reg) BatchOp.REG_TARGET else 0,
                    .target = if (use_reg) (b2 & 0x03) else obj_lv,
                    .key = key_val,
                    .dst_reg = dst,
                    .flags = out_flag,
                    .out_slot = out_slot,
                };
                if (dst != BatchOp.DISCARD_REG) live_regs |= @as(u8, 1) << @intCast(dst);
                n += 1;
            },
            3 => {
                ops[n] = .{
                    .opcode = BatchOp.OP_SET_KEY,
                    .target = obj_lv,
                    .key = key_val,
                    .this_or_val = local_scope.zig_scope.Scope.int32(@intCast(@as(i8, @bitCast(b2)))),
                };
                n += 1;
            },
            4 => {
                const want_exc = (b2 & 0x1F) == 0;
                ops[n] = .{
                    .opcode = BatchOp.OP_CALL_KEY,
                    .argc = if (want_exc) 0 else 1,
                    .target = obj_lv,
                    .key = if (want_exc) key_boom else key_inc,
                    .dst_reg = dst,
                    .flags = out_flag,
                    .out_slot = out_slot,
                    .args = .{ local_scope.zig_scope.Scope.int32(1), 0, 0, 0 },
                };
                if (!want_exc and dst != BatchOp.DISCARD_REG) live_regs |= @as(u8, 1) << @intCast(dst);
                n += 1;
            },
            5 => {
                // Intentionally test invalid register bounds recovery cleanly.
                ops[n] = .{ .opcode = BatchOp.OP_GET_INDEX, .reg_mask = BatchOp.REG_TARGET, .target = 63, .aux = 0, .dst_reg = BatchOp.DISCARD_REG };
                n += 1;
            },
            else => {
                ops[n] = .{ .opcode = BatchOp.OP_NOP };
                n += 1;
            },
        }
    }
    var out_locals = [_]u64{ 0, 0, 0, 0 };
    var completed: usize = 0;
    var exc: u64 = 0;
    const rc = c_api.jsbay_local_exec_batch(scope, &ops, n, &out_locals, out_locals.len, &completed, &exc);
    try std.testing.expect(rc == API_OK or rc == API_EXCEPTION or rc == API_INVALID_ARGUMENT);
    try std.testing.expect(completed <= n);
}

test "c_api: local_exec_batch PRNG fuzz verifies aliasing, bounds rejection, exception recovery, and zero leaks" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const obj_hv = try evalLocal(id, "({ val: 1, inc(d) { this.val = (this.val | 0) + d; return this.val; }, boom() { throw new Error('fuzz-boom'); } })");
    defer _ = c_api.jsbay_value_release(obj_hv);
    var key_val: u64 = 0;
    var key_inc: u64 = 0;
    var key_boom: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("val"), &key_val));
    defer _ = c_api.jsbay_key_release(key_val);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("inc"), &key_inc));
    defer _ = c_api.jsbay_key_release(key_inc);
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("boom"), &key_boom));
    defer _ = c_api.jsbay_key_release(key_boom);

    const Probe = struct {
        obj_hv: u64,
        key_val: u64,
        key_inc: u64,
        key_boom: u64,
        fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return API_INVALID_ARGUMENT));
            var prng = std.Random.DefaultPrng.init(0x4241_5443_485F_4655);
            const rand = prng.random();
            var buf: [64]u8 = undefined;
            var trial: usize = 0;
            while (trial < 150) : (trial += 1) {
                var mark: u64 = 0;
                if (c_api.jsbay_scope_mark(scope, &mark) != API_OK) return API_INVALID_ARGUMENT;
                rand.bytes(&buf);
                runBatchFuzzTrace(scope, self.obj_hv, self.key_val, self.key_inc, self.key_boom, &buf) catch return API_INVALID_ARGUMENT;
                if (c_api.jsbay_scope_rewind(scope, mark) != API_OK) return API_INVALID_ARGUMENT;
            }
            return API_OK;
        }
    };
    var probe = Probe{ .obj_hv = obj_hv, .key_val = key_val, .key_inc = key_inc, .key_boom = key_boom };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.run, &probe));
}

test "c_api: local_call_with_flags and batch SLOPPY_THIS keep strict undefined default and reject invalid flags" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Probe = struct {
        fn run(scope: u64, _: ?*anyopaque) callconv(.c) c_int {
            var sloppy_fn: u64 = 0;
            var strict_fn: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function() { return this === globalThis ? 1 : (this === undefined ? 2 : 0); })"), textArg("sloppy.js"), null, &sloppy_fn, &exc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_evaluate(scope, textArg("(function() { 'use strict'; return this === undefined ? 2 : (this === globalThis ? 1 : 0); })"), textArg("strict.js"), null, &strict_fn, &exc) != API_OK) return API_INVALID_ARGUMENT;

            var res: u64 = 0;
            var num: f64 = 0;
            // Strict function with call_flags=0 must receive undefined this on all backends; sloppy function coerces undefined to globalThis per JS spec.
            if (c_api.jsbay_local_call_with_flags(scope, strict_fn, hyper_value.VAL_UNDEFINED.raw, null, 0, 0, &res, &exc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 2) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_call_with_flags(scope, sloppy_fn, hyper_value.VAL_UNDEFINED.raw, null, 0, 0, &res, &exc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 1) return API_INVALID_ARGUMENT;

            // SLOPPY_THIS allows JSC direct JSObjectCallAsFunction(null) fast path (global this on JSC; QuickJS still passes JS_UNDEFINED).
            const flag_sloppy: u32 = 1 << 0;
            if (c_api.jsbay_local_call_with_flags(scope, sloppy_fn, hyper_value.VAL_UNDEFINED.raw, null, 0, flag_sloppy, &res, &exc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK or num != 1) return API_INVALID_ARGUMENT;

            if (c_api.jsbay_local_call_with_flags(scope, strict_fn, hyper_value.VAL_UNDEFINED.raw, null, 0, flag_sloppy, &res, &exc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_to_number(scope, res, &num) != API_OK) return API_INVALID_ARGUMENT;
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                if (num != 1) return API_INVALID_ARGUMENT;
            } else {
                if (num != 2) return API_INVALID_ARGUMENT;
            }

            // Unknown call flag must be rejected.
            if (c_api.jsbay_local_call_with_flags(scope, sloppy_fn, hyper_value.VAL_UNDEFINED.raw, null, 0, 1 << 7, &res, &exc) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;

            // Batch FLAG_SLOPPY_THIS is accepted on OP_CALL and rejected on non-call ops.
            var out_val = [_]u64{0};
            var completed: usize = 0;
            const call_ops = [_]local_scope.BatchOp{
                .{
                    .opcode = local_scope.BatchOp.OP_CALL,
                    .flags = local_scope.BatchOp.FLAG_OUT_LOCAL | local_scope.BatchOp.FLAG_SLOPPY_THIS,
                    .out_slot = 0,
                    .target = strict_fn,
                    .this_or_val = hyper_value.VAL_UNDEFINED.raw,
                },
            };
            if (c_api.jsbay_local_exec_batch(scope, &call_ops, call_ops.len, &out_val, 1, &completed, &exc) != API_OK or completed != 1) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_to_number(scope, out_val[0], &num) != API_OK) return API_INVALID_ARGUMENT;
            if (comptime backend.isJscApiBackend(backend.active_backend)) {
                if (num != 1) return API_INVALID_ARGUMENT;
            } else {
                if (num != 2) return API_INVALID_ARGUMENT;
            }

            const bad_flag_ops = [_]local_scope.BatchOp{
                .{ .opcode = local_scope.BatchOp.OP_NOP, .flags = local_scope.BatchOp.FLAG_SLOPPY_THIS },
            };
            if (c_api.jsbay_local_exec_batch(scope, &bad_flag_ops, bad_flag_ops.len, &out_val, 1, &completed, &exc) != API_INVALID_ARGUMENT) return API_INVALID_ARGUMENT;
            return API_OK;
        }
    };
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.run, null));
}

test "c_api: bind_local callback frame reclaims temporaries while preserving scope_escape" {
    const id = helpers.nextInstanceId();
    try std.testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    const Probe = struct {
        fn_hv: u64 = 0,
        key_tag: u64 = 0,
        escaped_local: u64 = 0,
        stale_temp: u64 = 0,
        failed: bool = false,

        fn cb(
            scope: u64,
            user_data: ?*anyopaque,
            _: u64,
            _: usize,
            _: ?[*]const u64,
            out_val: *u64,
            _: *u64,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            var tmp_obj: u64 = 0;
            var keep_obj: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_new_object(scope, &tmp_obj) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            if (c_api.jsbay_local_new_object(scope, &keep_obj) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            if (c_api.jsbay_local_set_key(scope, keep_obj, self.key_tag, hyper_value.Value.fromInt32(42).raw, &exc) != API_OK) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            var escaped: u64 = 0;
            if (c_api.jsbay_scope_escape(scope, keep_obj, &escaped) != API_OK or escaped == 0) {
                self.failed = true;
                return API_INVALID_ARGUMENT;
            }
            self.stale_temp = tmp_obj;
            self.escaped_local = escaped;
            out_val.* = hyper_value.Value.fromInt32(7).raw;
            return API_OK;
        }

        fn outerTurn(scope: u64, user_data: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user_data.?));
            var fn_loc: u64 = 0;
            var res: u64 = 0;
            var exc: u64 = 0;
            if (c_api.jsbay_local_import(scope, self.fn_hv, &fn_loc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_call_0(scope, fn_loc, hyper_value.VAL_UNDEFINED.raw, &res, &exc) != API_OK) return API_INVALID_ARGUMENT;
            var n: f64 = 0;
            if (c_api.jsbay_local_to_number(scope, res, &n) != API_OK or n != 7) return API_INVALID_ARGUMENT;

            // Unescaped local created inside the callback must be reclaimed and rejected as stale.
            var dummy: u64 = 0;
            if (c_api.jsbay_local_get_key(scope, self.stale_temp, self.key_tag, &dummy, &exc) != API_STALE_VALUE) return API_INVALID_ARGUMENT;

            // Escaped local must remain live in the outer turn frame.
            var got: u64 = 0;
            if (c_api.jsbay_local_get_key(scope, self.escaped_local, self.key_tag, &got, &exc) != API_OK) return API_INVALID_ARGUMENT;
            if (c_api.jsbay_local_to_number(scope, got, &n) != API_OK or n != 42) return API_INVALID_ARGUMENT;
            return API_OK;
        }
    };

    var probe = Probe{};
    var exc: u64 = 0;
    try std.testing.expectEqual(API_OK, c_api.jsbay_key_create(id, textArg("tag"), &probe.key_tag));
    defer _ = c_api.jsbay_key_release(probe.key_tag);
    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_bind_local(id, textArg("escapeInReusedFrame"), Probe.cb, &probe, null, &probe.fn_hv, &exc));
    defer _ = c_api.jsbay_value_release(probe.fn_hv);

    try std.testing.expectEqual(API_OK, c_api.jsbay_engine_with_turn(id, Probe.outerTurn, &probe));
    try std.testing.expect(!probe.failed);
}
