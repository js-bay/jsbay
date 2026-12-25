//! JSVM Proxy-backed host object matching the shared arbitrary get / set / enumerate contract.

const std = @import("std");
const host_value = @import("../../abi/host_value.zig");
const instance_map = @import("../../runtime/instance_map.zig");
const c_api = @import("c_api.zig");
const value_mod = @import("value.zig");

pub const GetFn = *const fn (instance_id: i32, user_data: ?*anyopaque, name: []const u8, out: *host_value.HostValue) ?[*:0]const u8;
pub const SetFn = *const fn (instance_id: i32, user_data: ?*anyopaque, name: []const u8, value: host_value.HostValue) ?[*:0]const u8;
pub const NamesFn = *const fn (instance_id: i32, user_data: ?*anyopaque, out_names: *[]const []const u8) void;
pub const FinalizeFn = *const fn (user_data: ?*anyopaque) void;

const proxy_factory_source =
    \\(function(getFn, setFn, keysFn, hasSet) {
    \\  function parseIndex(s) {
    \\    if (s.length === 0 || s.length > 10) return -1;
    \\    if (s === '0') return 0;
    \\    if (s.charCodeAt(0) < 49 || s.charCodeAt(0) > 57) return -1;
    \\    var n = 0;
    \\    for (var i = 0; i < s.length; i++) {
    \\      var c = s.charCodeAt(i);
    \\      if (c < 48 || c > 57) return -1;
    \\      n = n * 10 + (c - 48);
    \\    }
    \\    return n < 4294967295 ? n : -1;
    \\  }
    \\  return {
    \\    get: function(t, prop) {
    \\      if (typeof prop === 'symbol') return undefined;
    \\      return getFn(prop);
    \\    },
    \\    set: function(t, prop, val) {
    \\      if (typeof prop === 'symbol') return false;
    \\      if (!hasSet) throw new Error('TypeError: cannot set property');
    \\      return setFn(prop, val);
    \\    },
    \\    has: function() { return true; },
    \\    getOwnPropertyDescriptor: function() {
    \\      return { configurable: true, enumerable: true, writable: hasSet, value: undefined };
    \\    },
    \\    ownKeys: function() {
    \\      var raw = keysFn();
    \\      if (!raw || raw.length === 0) return [];
    \\      var idxs = [];
    \\      var rest = [];
    \\      for (var i = 0; i < raw.length; i++) {
    \\        var k = raw[i];
    \\        var n = parseIndex(k);
    \\        if (n >= 0) idxs.push({ n: n, k: k });
    \\        else rest.push(k);
    \\      }
    \\      idxs.sort(function(a, b) { return a.n - b.n; });
    \\      var out = [];
    \\      for (var j = 0; j < idxs.length; j++) out.push(idxs[j].k);
    \\      for (var j = 0; j < rest.length; j++) out.push(rest[j]);
    \\      return out;
    \\    }
    \\  };
    \\})
;

const Box = struct {
    allocator: std.mem.Allocator,
    instance_id: i32,
    user_data: ?*anyopaque,
    get_fn: ?GetFn,
    set_fn: ?SetFn,
    names_fn: ?NamesFn,
    finalize_fn: ?FinalizeFn,
    refs: std.atomic.Value(u32),
};

fn releaseBoxRef(box: *Box) void {
    if (box.refs.fetchSub(1, .acq_rel) == 1) {
        if (box.finalize_fn) |fin| fin(box.user_data);
        const allocator = box.allocator;
        allocator.destroy(box);
    }
}

fn onTargetFinalize(ud: ?*anyopaque) callconv(.c) void {
    const box: *Box = @ptrCast(@alignCast(ud orelse return));
    releaseBoxRef(box);
}

fn onFnFinalize(_: ?*c_api.Context, ud: ?*anyopaque) callconv(.c) void {
    const box: *Box = @ptrCast(@alignCast(ud orelse return));
    releaseBoxRef(box);
}

fn hostToJs(ctx: value_mod.Context, hv: host_value.HostValue) value_mod.Value {
    return switch (hv.tag) {
        host_value.tag_number => c_api.jsvm_new_float64(ctx, hv.number),
        host_value.tag_string => blk: {
            const ptr = hv.ptr orelse break :blk c_api.jsvm_undefined();
            const slice: []const u8 = if (hv.len == 0) "" else ptr[0..hv.len];
            break :blk value_mod.newStringVal(ctx, slice);
        },
        else => c_api.jsvm_undefined(),
    };
}

fn nativeGet(ctx: ?*c_api.Context, _: value_mod.Value, args: ?[*]const value_mod.Value, argc: usize, ud: ?*anyopaque) callconv(.c) value_mod.Value {
    const c = ctx orelse return null;
    const box: *Box = @ptrCast(@alignCast(ud orelse return value_mod.undefinedValue()));
    const get_fn = box.get_fn orelse return value_mod.undefinedValue();
    if (argc < 1 or args == null) return value_mod.undefinedValue();

    var klen: usize = 0;
    const kptr = c_api.jsvm_value_to_utf8_n(c, args.?[0], &klen) orelse return value_mod.undefinedValue();
    defer c_api.jsvm_free_bytes(@ptrCast(kptr));

    var hv: host_value.HostValue = undefined;
    host_value.clear(&hv);
    if (get_fn(box.instance_id, box.user_data, kptr[0..klen], &hv)) |err| {
        c_api.jsvm_throw(c, err);
        return null;
    }
    return hostToJs(c, hv);
}

fn nativeSet(ctx: ?*c_api.Context, _: value_mod.Value, args: ?[*]const value_mod.Value, argc: usize, ud: ?*anyopaque) callconv(.c) value_mod.Value {
    const c = ctx orelse return null;
    const box: *Box = @ptrCast(@alignCast(ud orelse return c_api.jsvm_new_bool(c, false)));
    const set_fn = box.set_fn orelse {
        c_api.jsvm_throw(c, "TypeError: cannot set property");
        return null;
    };
    if (argc < 2 or args == null) return c_api.jsvm_new_bool(c, false);

    var klen: usize = 0;
    const kptr = c_api.jsvm_value_to_utf8_n(c, args.?[0], &klen) orelse return c_api.jsvm_new_bool(c, false);
    defer c_api.jsvm_free_bytes(@ptrCast(kptr));

    var hv: host_value.HostValue = undefined;
    host_value.clear(&hv);
    var val_str_ptr: ?[*]u8 = null;
    defer if (val_str_ptr) |p| c_api.jsvm_free_bytes(@ptrCast(p));

    const v = args.?[1];
    if (v != null and !c_api.jsvm_is_undefined(c, v) and !c_api.jsvm_is_null(c, v)) {
        if (c_api.jsvm_is_number(c, v)) {
            var num: f64 = 0;
            if (!c_api.jsvm_to_float64(c, v, &num)) return c_api.jsvm_new_bool(c, false);
            hv.tag = host_value.tag_number;
            hv.number = num;
        } else if (c_api.jsvm_is_string(c, v)) {
            var slen: usize = 0;
            const sptr = c_api.jsvm_value_to_utf8_n(c, v, &slen) orelse return c_api.jsvm_new_bool(c, false);
            val_str_ptr = sptr;
            hv.tag = host_value.tag_string;
            hv.ptr = if (slen > 0) sptr else @as([*]const u8, @ptrCast(""));
            hv.len = slen;
        }
    }

    if (set_fn(box.instance_id, box.user_data, kptr[0..klen], hv)) |err| {
        c_api.jsvm_throw(c, err);
        return null;
    }
    return c_api.jsvm_new_bool(c, true);
}

fn nativeKeys(ctx: ?*c_api.Context, _: value_mod.Value, _: ?[*]const value_mod.Value, _: usize, ud: ?*anyopaque) callconv(.c) value_mod.Value {
    const c = ctx orelse return null;
    const box: *Box = @ptrCast(@alignCast(ud orelse return value_mod.newArray(c, 0) orelse value_mod.undefinedValue()));
    var list: []const []const u8 = &.{};
    if (box.names_fn) |f| f(box.instance_id, box.user_data, &list);

    const arr_len = std.math.cast(u32, list.len) orelse return null;
    const arr = value_mod.newArray(c, arr_len) orelse return null;
    for (list, 0..) |name, i| {
        const s = value_mod.newStringVal(c, name) orelse {
            value_mod.freeValue(c, arr);
            return null;
        };
        const ok = value_mod.setIndex(c, arr, @intCast(i), s);
        value_mod.freeValue(c, s);
        if (!ok) {
            value_mod.freeValue(c, arr);
            return null;
        }
    }
    return arr;
}

pub fn create(
    ctx: value_mod.Context,
    instance_id: i32,
    user_data: ?*anyopaque,
    get_fn: ?GetFn,
    set_fn: ?SetFn,
    names_fn: ?NamesFn,
    finalize_fn: ?FinalizeFn,
) value_mod.Value {
    if (ctx == null) return null;
    const allocator = if (instance_map.getInstance(instance_id)) |inst| inst.allocator else c_api.c_mem;
    const box = allocator.create(Box) catch return null;
    box.* = .{
        .allocator = allocator,
        .instance_id = instance_id,
        .user_data = user_data,
        .get_fn = get_fn,
        .set_fn = set_fn,
        .names_fn = names_fn,
        .finalize_fn = finalize_fn,
        .refs = std.atomic.Value(u32).init(1),
    };

    const target = value_mod.newObject(ctx) orelse {
        allocator.destroy(box);
        return null;
    };
    defer value_mod.freeValue(ctx, target);

    if (!c_api.jsvm_weak_attach_finalizer(ctx, target, box, &onTargetFinalize)) {
        allocator.destroy(box);
        return null;
    }

    _ = box.refs.fetchAdd(1, .acq_rel);
    const get_js = c_api.jsvm_make_function_ex(ctx, "hostGet", &nativeGet, box, &onFnFinalize);
    if (get_js == null) {
        releaseBoxRef(box);
        return null;
    }
    defer value_mod.freeValue(ctx, get_js);

    _ = box.refs.fetchAdd(1, .acq_rel);
    const set_js = c_api.jsvm_make_function_ex(ctx, "hostSet", &nativeSet, box, &onFnFinalize);
    if (set_js == null) {
        releaseBoxRef(box);
        return null;
    }
    defer value_mod.freeValue(ctx, set_js);

    _ = box.refs.fetchAdd(1, .acq_rel);
    const keys_js = c_api.jsvm_make_function_ex(ctx, "hostKeys", &nativeKeys, box, &onFnFinalize);
    if (keys_js == null) {
        releaseBoxRef(box);
        return null;
    }
    defer value_mod.freeValue(ctx, keys_js);

    const has_set = c_api.jsvm_new_bool(ctx, set_fn != null);
    if (has_set == null) return null;
    defer value_mod.freeValue(ctx, has_set);

    const ev = value_mod.evalValue(ctx, proxy_factory_source, "<host-object>");
    defer if (ev.err_text) |t| if (t.len > 0) c_api.jsvm_free_bytes(@ptrCast(t.ptr));
    defer if (ev.exception != null) value_mod.freeValue(ctx, ev.exception);
    defer if (ev.value != null) value_mod.freeValue(ctx, ev.value);
    if (ev.value == null or !value_mod.isFunction(ctx, ev.value)) return null;

    const global = value_mod.getGlobalObject(ctx) orelse return null;
    defer value_mod.freeValue(ctx, global);

    var args = [_]value_mod.Value{ get_js, set_js, keys_js, has_set };
    const handler = value_mod.callFunction(ctx, ev.value, global, &args) orelse return null;
    defer value_mod.freeValue(ctx, handler);
    return c_api.jsvm_new_proxy(ctx, target, handler);
}
