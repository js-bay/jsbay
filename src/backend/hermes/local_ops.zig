//! Hermes implementations of the bridge-style LocalScope operations. Operands arrive as backend Values that the caller resolved from locals; results use the shared bridge result encoding (kind 0 owned handle, 1 undefined, 2 null, 3 bool, 4 double, 5 int32).
const std = @import("std");
const c = @import("c_api.zig");
const value_mod = @import("value.zig");

pub const LocalValueC = extern struct {
    payload: u64 = 0,
    status: u8 = 0,
    kind: u8 = 0,
    type_kind: u8 = 0,
    reserved: u8 = 0,
    reserved2: u32 = 0,
};

pub const TurnCallbackFn = *const fn (user_data: ?*anyopaque) callconv(.c) c_int;

const Context = c.Context;
const Value = c.Value;

fn handleOf(bv: LocalValueC) Value {
    return @ptrFromInt(@as(usize, @truncate(bv.payload)));
}

const Materialized = struct {
    val: Value,
    owned: bool,
};

/// Convert a bridge operand into a Hermes Value. Inline primitives are materialized into owned temporaries that the caller releases with `release`.
fn materialize(ctx: ?*Context, bv: LocalValueC) ?Materialized {
    return switch (bv.kind) {
        0 => .{ .val = handleOf(bv), .owned = false },
        1 => .{ .val = null, .owned = false },
        2 => .{ .val = c.hermes_null(), .owned = false },
        3 => blk: {
            const v = c.hermes_new_bool(ctx, bv.payload != 0) orelse return null;
            break :blk .{ .val = v, .owned = true };
        },
        4 => blk: {
            const v = c.hermes_new_float64(ctx, @bitCast(bv.payload)) orelse return null;
            break :blk .{ .val = v, .owned = true };
        },
        5 => blk: {
            const v = c.hermes_new_int32(ctx, @bitCast(@as(u32, @truncate(bv.payload)))) orelse return null;
            break :blk .{ .val = v, .owned = true };
        },
        else => .{ .val = null, .owned = false },
    };
}

fn release(ctx: ?*Context, m: Materialized) void {
    if (m.owned) value_mod.freeValue(ctx, m.val);
}

fn encodeOwned(ctx: ?*Context, v: Value, status: u8) LocalValueC {
    var out = LocalValueC{ .status = status };
    if (value_mod.isUndefined(ctx, v)) {
        value_mod.freeValue(ctx, v);
        out.kind = 1;
        return out;
    }
    if (value_mod.isNull(ctx, v)) {
        value_mod.freeValue(ctx, v);
        out.kind = 2;
        return out;
    }
    if (value_mod.isBool(ctx, v)) {
        out.kind = 3;
        out.payload = @intFromBool(value_mod.toBool(ctx, v) orelse false);
        value_mod.freeValue(ctx, v);
        return out;
    }
    if (value_mod.isNumber(ctx, v)) {
        const f = value_mod.toFloat64(ctx, v) orelse 0;
        value_mod.freeValue(ctx, v);
        const i: i32 = @intFromFloat(if (std.math.isFinite(f) and f >= -2147483648.0 and f <= 2147483647.0) f else 0);
        if (std.math.isFinite(f) and @as(f64, @floatFromInt(i)) == f and !(f == 0 and std.math.isNegativeZero(f))) {
            out.kind = 5;
            out.payload = @as(u32, @bitCast(i));
        } else {
            out.kind = 4;
            out.payload = @bitCast(f);
        }
        return out;
    }
    out.kind = 0;
    out.payload = @intFromPtr(v);
    out.type_kind = if (value_mod.isString(ctx, v)) 1 else if (value_mod.isObjectVal(ctx, v)) 2 else 0;
    return out;
}

fn fromOp(ctx: ?*Context, r: c.OpResult) LocalValueC {
    if (r.exception != null) return encodeOwned(ctx, r.exception, 1);
    if (r.value == null) return failed();
    return encodeOwned(ctx, r.value, 0);
}

fn failed() LocalValueC {
    return .{ .status = 2 };
}

pub fn turnRun(ctx: ?*Context, cb: TurnCallbackFn, user_data: ?*anyopaque) c_int {
    _ = ctx;
    return cb(user_data);
}

pub fn stringCopyUtf8Into(ctx: ?*Context, v: Value, dst: ?[*]u8, capacity: usize, out_len: *usize) c_int {
    return c.hermes_string_copy_utf8_into(ctx, v, dst, capacity, out_len);
}

pub fn getKeyLocal(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque) LocalValueC {
    const o = materialize(ctx, obj) orelse return failed();
    defer release(ctx, o);
    return fromOp(ctx, c.hermes_get_atom_result(ctx, o.val, key));
}

pub fn setKeyLocal(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque, val: LocalValueC) LocalValueC {
    const o = materialize(ctx, obj) orelse return failed();
    defer release(ctx, o);
    const v = materialize(ctx, val) orelse return failed();
    defer release(ctx, v);
    const r = c.hermes_set_atom_result(ctx, o.val, key, v.val);
    if (r.exception != null) return encodeOwned(ctx, r.exception, 1);
    if (r.value == null) return failed();
    value_mod.freeValue(ctx, r.value);
    return .{ .status = 0, .kind = 1 };
}

pub fn hasKeyLocal(ctx: ?*Context, obj: LocalValueC, key: ?*anyopaque) c.BoolOpResult {
    // Non-object primitives always throw TypeError for `in`; passing null triggers hermesIsNullish without allocating.
    return c.hermes_has_atom_result(ctx, if (obj.kind == 0) handleOf(obj) else null, key);
}

pub fn getIndexLocal(ctx: ?*Context, obj: LocalValueC, index: u32) LocalValueC {
    const o = materialize(ctx, obj) orelse return failed();
    defer release(ctx, o);
    return fromOp(ctx, c.hermes_get_index_result(ctx, o.val, index));
}

pub fn setIndexLocal(ctx: ?*Context, obj: LocalValueC, index: u32, val: LocalValueC) LocalValueC {
    const o = materialize(ctx, obj) orelse return failed();
    defer release(ctx, o);
    const v = materialize(ctx, val) orelse return failed();
    defer release(ctx, v);
    const r = c.hermes_set_index_result(ctx, o.val, index, v.val);
    if (r.exception != null) return encodeOwned(ctx, r.exception, 1);
    if (r.value == null) return failed();
    value_mod.freeValue(ctx, r.value);
    return .{ .status = 0, .kind = 1 };
}

pub fn callLocal(ctx: ?*Context, fn_val: Value, this_val: LocalValueC, args: ?[*]const LocalValueC, argc: usize) LocalValueC {
    if (argc > 0 and args == null) return failed();
    const t = materialize(ctx, this_val) orelse return failed();
    defer release(ctx, t);
    var stack: [8]Materialized = undefined;
    var heap: ?[]Materialized = null;
    defer if (heap) |h| std.heap.smp_allocator.free(h);
    const mats: []Materialized = if (argc <= stack.len) stack[0..argc] else blk: {
        heap = std.heap.smp_allocator.alloc(Materialized, argc) catch return failed();
        break :blk heap.?;
    };
    var vals_stack: [8]Value = undefined;
    var vals_heap: ?[]Value = null;
    defer if (vals_heap) |h| std.heap.smp_allocator.free(h);
    const vals: []Value = if (argc <= vals_stack.len) vals_stack[0..argc] else blk: {
        vals_heap = std.heap.smp_allocator.alloc(Value, argc) catch return failed();
        break :blk vals_heap.?;
    };
    var materialized_count: usize = 0;
    defer for (mats[0..materialized_count]) |m| release(ctx, m);
    for (0..argc) |i| {
        mats[i] = materialize(ctx, args.?[i]) orelse return failed();
        vals[i] = mats[i].val;
        materialized_count = i + 1;
    }
    return fromOp(ctx, c.hermes_call_result(ctx, fn_val, t.val, if (argc == 0) null else vals.ptr, argc));
}

pub fn constructLocal(ctx: ?*Context, ctor: Value, args: ?[*]const LocalValueC, argc: usize) LocalValueC {
    if (argc > 0 and args == null) return failed();
    var stack: [8]Materialized = undefined;
    var heap: ?[]Materialized = null;
    defer if (heap) |h| std.heap.smp_allocator.free(h);
    const mats: []Materialized = if (argc <= stack.len) stack[0..argc] else blk: {
        heap = std.heap.smp_allocator.alloc(Materialized, argc) catch return failed();
        break :blk heap.?;
    };
    var vals_stack: [8]Value = undefined;
    var vals_heap: ?[]Value = null;
    defer if (vals_heap) |h| std.heap.smp_allocator.free(h);
    const vals: []Value = if (argc <= vals_stack.len) vals_stack[0..argc] else blk: {
        vals_heap = std.heap.smp_allocator.alloc(Value, argc) catch return failed();
        break :blk vals_heap.?;
    };
    var materialized_count: usize = 0;
    defer for (mats[0..materialized_count]) |m| release(ctx, m);
    for (0..argc) |i| {
        mats[i] = materialize(ctx, args.?[i]) orelse return failed();
        vals[i] = mats[i].val;
        materialized_count = i + 1;
    }
    return fromOp(ctx, c.hermes_construct(ctx, ctor, if (argc == 0) null else vals.ptr, argc));
}
