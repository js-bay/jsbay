//! Complete microbenchmark workload matrix with strict setup, timed loop, and post-loop verification boundaries.

const std = @import("std");
const c_abi = @import("c_abi.zig");
const harness = @import("harness.zig");
const native_backend = @import("native_backend.zig");
const build_options = @import("build_options");

const abi = c_abi.raw;

pub const WorkloadSpec = struct {
    name: []const u8,
    category: []const u8,
    payload_bytes: usize = 0,
    min_batch: usize = 1,
    max_batch: ?usize = null,
    supports_native: bool,
    run: *const fn (
        allocator: std.mem.Allocator,
        cfg: harness.BenchConfig,
        next_instance_id: *i32,
        scratch_dir: []const u8,
    ) anyerror!WorkloadOutcome,
};

pub const WorkloadOutcome = struct {
    jsbay: ?harness.PathResult = null,
    native: ?harness.PathResult = null,
};

const SMALL_STR: [:0]const u8 = "jsbay-bench-16b!";
const JSON_SMALL: [:0]const u8 =
    "{\"name\":\"jsbay\",\"id\":42,\"active\":true,\"tags\":[\"alpha\",\"beta\",\"gamma\"],\"nested\":{\"x\":1.5,\"y\":2.5,\"ok\":true}}";

const BYTECODE_SCRIPT: [:0]const u8 =
    \\(function() {
    \\  function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
    \\  let acc = 0;
    \\  for (let i = 0; i < 12; i++) acc += fib(i);
    \\  return acc;
    \\})();
;

const EVAL_COMPUTE_SCRIPT: [:0]const u8 =
    \\(function() {
    \\  let s = 0;
    \\  for (let i = 0; i < 64; i++) s += (i * 3) ^ (i >> 1);
    \\  return s | 0;
    \\})();
;

var g_jsbay_host_hits: usize = 0;
var g_nocopy_buf: [65536]u8 = @splat(0x5a);
var g_nocopy_deallocs: usize = 0;

fn jsbayNoopDealloc(_: ?*anyopaque, _: ?*anyopaque, _: usize) callconv(.c) void {
    g_nocopy_deallocs += 1;
}

fn jsbayCheckOk(status: abi.jsbay_status_t, exc: abi.jsbay_value_t) !void {
    if (exc != 0) _ = abi.jsbay_value_release(exc);
    if (status != abi.JSBAY_OK) return error.JsBayCallFailed;
}

fn jsbayLocalCheckOk(status: abi.jsbay_status_t) !void {
    if (status != abi.JSBAY_OK) return error.JsBayCallFailed;
}

fn runInTurn(id: i32, comptime Ctx: type, ctx: *Ctx) !void {
    ctx.err = null;
    try jsbayCheckOk(abi.jsbay_engine_with_turn(id, Ctx.turnBody, ctx), 0);
    if (ctx.err) |e| return e;
}

fn jsbayEvalOk(id: i32, src: []const u8, name: []const u8) !abi.jsbay_value_t {
    var val: abi.jsbay_value_t = 0;
    var exc: abi.jsbay_value_t = 0;
    const status = abi.jsbay_engine_evaluate(id, c_abi.utf8(src), c_abi.utf8(name), null, &val, &exc);
    if (status != abi.JSBAY_OK) {
        if (val != 0) _ = abi.jsbay_value_release(val);
        if (exc != 0) _ = abi.jsbay_value_release(exc);
        return error.JsException;
    }
    return val;
}

fn jsbayEvalToNumber(id: i32, src: []const u8, name: []const u8) !f64 {
    const Ctx = struct {
        src: []const u8,
        name: []const u8,
        out: f64 = 0,
        err: ?anyerror = null,
        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_evaluate(scope, c_abi.utf8(self.src), c_abi.utf8(self.name), null, &v, &exc) != abi.JSBAY_OK) {
                self.err = error.JsException;
                return abi.JSBAY_OK;
            }
            if (abi.jsbay_local_to_number(scope, v, &self.out) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
            }
            return abi.JSBAY_OK;
        }
    };
    var ctx: Ctx = .{ .src = src, .name = name };
    try runInTurn(id, Ctx, &ctx);
    return ctx.out;
}

fn jsbayCreateRetainedEmptyObj(id: i32) !abi.jsbay_value_t {
    const Ctx = struct {
        out: abi.jsbay_value_t = 0,
        err: ?anyerror = null,
        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var obj: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_object(scope, &obj) != abi.JSBAY_OK or
                abi.jsbay_local_retain(scope, obj, &self.out) != abi.JSBAY_OK)
            {
                self.err = error.JsBayCallFailed;
            }
            return abi.JSBAY_OK;
        }
    };
    var ctx: Ctx = .{};
    try runInTurn(id, Ctx, &ctx);
    return ctx.out;
}

fn jsbayCreateRetainedJson(id: i32, text: []const u8) !abi.jsbay_value_t {
    const Ctx = struct {
        text: []const u8,
        out: abi.jsbay_value_t = 0,
        err: ?anyerror = null,
        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_json(scope, c_abi.utf8(self.text), &v, &exc) != abi.JSBAY_OK or
                abi.jsbay_local_retain(scope, v, &self.out) != abi.JSBAY_OK)
            {
                self.err = error.JsBayCallFailed;
            }
            return abi.JSBAY_OK;
        }
    };
    var ctx: Ctx = .{ .text = text };
    try runInTurn(id, Ctx, &ctx);
    return ctx.out;
}

fn jsbayHostNoop(
    _: abi.jsbay_scope_t,
    _: ?*anyopaque,
    _: abi.jsbay_local_t,
    _: usize,
    _: [*c]const abi.jsbay_local_t,
    out_value: [*c]abi.jsbay_local_t,
    out_exception: [*c]abi.jsbay_local_t,
) callconv(.c) abi.jsbay_status_t {
    g_jsbay_host_hits += 1;
    out_exception.* = abi.JSBAY_LOCAL_EMPTY;
    out_value.* = abi.JSBAY_LOCAL_UNDEFINED;
    return abi.JSBAY_OK;
}

fn jsbayHostAdd(
    scope: abi.jsbay_scope_t,
    _: ?*anyopaque,
    _: abi.jsbay_local_t,
    argc: usize,
    args: [*c]const abi.jsbay_local_t,
    out_value: [*c]abi.jsbay_local_t,
    out_exception: [*c]abi.jsbay_local_t,
) callconv(.c) abi.jsbay_status_t {
    g_jsbay_host_hits += 1;
    out_exception.* = abi.JSBAY_LOCAL_EMPTY;
    if (argc < 2) {
        out_value.* = abi.JSBAY_LOCAL_I32(0);
        return abi.JSBAY_OK;
    }
    var a: f64 = 0;
    var b: f64 = 0;
    _ = abi.jsbay_local_to_number(scope, args[0], &a);
    _ = abi.jsbay_local_to_number(scope, args[1], &b);
    out_value.* = abi.JSBAY_LOCAL_F64(a + b);
    return abi.JSBAY_OK;
}

fn jsbayHostVarargs(
    scope: abi.jsbay_scope_t,
    _: ?*anyopaque,
    _: abi.jsbay_local_t,
    argc: usize,
    args: [*c]const abi.jsbay_local_t,
    out_value: [*c]abi.jsbay_local_t,
    out_exception: [*c]abi.jsbay_local_t,
) callconv(.c) abi.jsbay_status_t {
    g_jsbay_host_hits += 1;
    out_exception.* = abi.JSBAY_LOCAL_EMPTY;
    if (argc < 8) {
        out_value.* = abi.JSBAY_LOCAL_I32(-1);
        return abi.JSBAY_OK;
    }
    var sum: f64 = 0;
    const num_indices = [_]usize{ 0, 3, 4, 7 };
    for (num_indices) |idx| {
        var v: f64 = 0;
        _ = abi.jsbay_local_to_number(scope, args[idx], &v);
        sum += v;
    }
    const str_indices = [_]usize{ 1, 5 };
    var str_buf: [256]u8 = undefined;
    for (str_indices) |idx| {
        var out_len: usize = 0;
        var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_to_utf8_into(scope, args[idx], &str_buf, str_buf.len, &out_len, &exc) == abi.JSBAY_OK) {
            sum += @floatFromInt(out_len);
        }
    }
    const bool_indices = [_]usize{ 2, 6 };
    for (bool_indices) |idx| {
        var b = false;
        if (abi.jsbay_local_to_bool(scope, args[idx], &b) == abi.JSBAY_OK and b) sum += 1;
    }
    out_value.* = abi.JSBAY_LOCAL_F64(sum);
    return abi.JSBAY_OK;
}

fn jsbayHostJson(
    scope: abi.jsbay_scope_t,
    _: ?*anyopaque,
    _: abi.jsbay_local_t,
    argc: usize,
    args: [*c]const abi.jsbay_local_t,
    out_value: [*c]abi.jsbay_local_t,
    out_exception: [*c]abi.jsbay_local_t,
) callconv(.c) abi.jsbay_status_t {
    g_jsbay_host_hits += 1;
    out_exception.* = abi.JSBAY_LOCAL_EMPTY;
    if (argc < 1) {
        out_value.* = abi.JSBAY_LOCAL_I32(-1);
        return abi.JSBAY_OK;
    }
    var buf: [512]u8 = undefined;
    var out_len: usize = 0;
    const st = abi.jsbay_local_to_json_into(scope, args[0], &buf, buf.len, &out_len, out_exception);
    if (st != abi.JSBAY_OK) return st;
    return abi.jsbay_local_new_json(scope, c_abi.utf8(buf[0..out_len]), out_value, out_exception);
}

fn getCapabilities() abi.jsbay_engine_capabilities_t {
    var caps: abi.jsbay_engine_capabilities_t = std.mem.zeroes(abi.jsbay_engine_capabilities_t);
    caps.struct_size = @sizeOf(abi.jsbay_engine_capabilities_t);
    _ = abi.jsbay_library_capabilities(&caps);
    return caps;
}

fn hasCapability(flag: u32) bool {
    const caps = getCapabilities();
    return (caps.flags & flag) != 0;
}

fn allocPayload(allocator: std.mem.Allocator, len: usize, fill: u8) ![:0]u8 {
    const buf = try allocator.allocSentinel(u8, len, 0);
    @memset(buf[0..len], fill);
    return buf;
}

fn dupeSentinelZ(allocator: std.mem.Allocator, slice: []const u8) ![:0]u8 {
    const buf = try allocator.allocSentinel(u8, slice.len, 0);
    @memcpy(buf[0..slice.len], slice);
    return buf;
}

fn buildLargeScript(allocator: std.mem.Allocator, repeat_lines: usize) ![:0]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll("(function(){ let acc = 0;\n");
    for (0..repeat_lines) |i| {
        try aw.writer.print("acc += ({d} * 3 + 7) & 255;\n", .{i});
    }
    try aw.writer.writeAll("return acc; })();");
    return try aw.toOwnedSliceSentinel(0);
}

fn allocId(next_id: *i32) i32 {
    const id = next_id.*;
    next_id.* += 1;
    return id;
}

fn unsupportedOutcome(cfg: harness.BenchConfig, reason: []const u8, has_native_path: bool) WorkloadOutcome {
    return .{
        .jsbay = if (cfg.mode == .native) null else .{
            .path = .jsbay,
            .supported = false,
            .unsupported_reason = reason,
        },
        .native = if (has_native_path and (cfg.mode == .all or cfg.mode == .compare or cfg.mode == .native)) .{
            .path = .native,
            .supported = false,
            .unsupported_reason = reason,
        } else null,
    };
}

fn runPairedOrSingle(
    allocator: std.mem.Allocator,
    cfg: harness.BenchConfig,
    min_batch: usize,
    max_batch: ?usize,
    payload_bytes: usize,
    jsbay_runner: ?harness.RunnerVTable,
    native_runner: ?harness.RunnerVTable,
    native_reason: []const u8,
) !WorkloadOutcome {
    const want_jsbay = cfg.mode != .native;
    const want_native = cfg.mode == .all or cfg.mode == .compare or cfg.mode == .native;

    if (want_jsbay and want_native and jsbay_runner != null and native_runner != null) {
        const paired = try harness.measurePaired(
            allocator,
            native_runner.?,
            jsbay_runner.?,
            cfg,
            min_batch,
            max_batch,
            payload_bytes,
        );
        return .{ .jsbay = paired.jsbay, .native = paired.native };
    }

    var out: WorkloadOutcome = .{};
    if (want_jsbay) {
        if (jsbay_runner) |jr| {
            out.jsbay = try harness.measureSingle(allocator, jr, cfg, min_batch, max_batch, payload_bytes);
        }
    }
    if (want_native) {
        if (native_runner) |nr| {
            var res = try harness.measureSingle(allocator, nr, cfg, min_batch, max_batch, payload_bytes);
            res.path = .native;
            out.native = res;
        } else if (cfg.mode == .compare or cfg.mode == .native) {
            out.native = .{
                .path = .native,
                .supported = false,
                .unsupported_reason = native_reason,
            };
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// 1. Calls & Cross-Boundary Dispatch
// ---------------------------------------------------------------------------

const CallJsCtx = struct {
    id: i32,
    fn_val: abi.jsbay_value_t,
    args: [4]abi.jsbay_local_t,
    arity: u8,
    use_generic: bool,
    sloppy_this: bool = false,
    skip_rewind: bool = false,
    executed_ops: u64 = 0,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *CallJsCtx = @ptrCast(@alignCast(raw.?));
        var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.fn_val, &fn_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var mark: abi.jsbay_scope_mark_t = 0;
        if (!self.skip_rewind and abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var out: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            const st = if (self.sloppy_this)
                abi.jsbay_local_call_with_flags(
                    scope,
                    fn_local,
                    abi.JSBAY_LOCAL_UNDEFINED,
                    if (self.arity == 0) null else &self.args,
                    self.arity,
                    abi.JSBAY_CALL_FLAG_SLOPPY_THIS,
                    &out,
                    &exc,
                )
            else if (self.use_generic)
                abi.jsbay_local_call(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, &self.args, self.arity, &out, &exc)
            else switch (self.arity) {
                0 => abi.jsbay_local_call_0(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, &out, &exc),
                1 => abi.jsbay_local_call_1(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, self.args[0], &out, &exc),
                4 => abi.jsbay_local_call_4(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, self.args[0], self.args[1], self.args[2], self.args[3], &out, &exc),
                else => unreachable,
            };
            if (st != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= out;
            if (!self.skip_rewind) _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *CallJsCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, CallJsCtx, self);
        self.executed_ops += target_ops;
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeCallJsCtx = struct {
    eng: *native_backend.NativeContext,
    fn_val: native_backend.NativeVal,
    args: [4]native_backend.NativeVal,
    arity: u8,
    executed_ops: u64 = 0,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeCallJsCtx = @ptrCast(@alignCast(raw_ctx));
        const checksum = try self.eng.callBatchNative(self.fn_val, self.args[0..self.arity], target_ops);
        self.executed_ops += target_ops;
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchCallJsOpts(
    allocator: std.mem.Allocator,
    cfg: harness.BenchConfig,
    next_id: *i32,
    arity: u8,
    use_generic: bool,
    sloppy_this: bool,
    skip_rewind: bool,
) !WorkloadOutcome {
    const setup_src: [:0]const u8 = switch (arity) {
        0 => "globalThis.__c = 0; globalThis.__f = function(){ __c++; return 1; }; 0",
        1 => "globalThis.__c = 0; globalThis.__f = function(a){ __c++; return a + 1; }; 0",
        4 => "globalThis.__c = 0; globalThis.__f = function(a,b,c,d){ __c++; return a+b+c+d; }; 0",
        else => unreachable,
    };

    const id = allocId(next_id);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var fn_v: abi.jsbay_value_t = 0;
    {
        const SetupCtx = struct {
            setup_src: [:0]const u8,
            fn_val: abi.jsbay_value_t = 0,
            err: ?anyerror = null,
            fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                var eval_v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var glob: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_evaluate(scope, c_abi.utf8(self.setup_src), c_abi.utf8("<setup>"), null, &eval_v, &exc) != abi.JSBAY_OK or
                    abi.jsbay_local_global(scope, &glob) != abi.JSBAY_OK or
                    abi.jsbay_local_get(scope, glob, c_abi.utf8("__f"), &fn_local, &exc) != abi.JSBAY_OK or
                    abi.jsbay_local_retain(scope, fn_local, &self.fn_val) != abi.JSBAY_OK)
                {
                    self.err = error.JsBayCallFailed;
                }
                return abi.JSBAY_OK;
            }
        };
        var s_ctx: SetupCtx = .{ .setup_src = setup_src };
        try runInTurn(id, SetupCtx, &s_ctx);
        fn_v = s_ctx.fn_val;
    }
    defer _ = abi.jsbay_value_release(fn_v);

    var j_ctx: CallJsCtx = .{
        .id = id,
        .fn_val = fn_v,
        .args = .{
            abi.JSBAY_LOCAL_I32(1),
            abi.JSBAY_LOCAL_I32(2),
            abi.JSBAY_LOCAL_I32(3),
            abi.JSBAY_LOCAL_I32(4),
        },
        .arity = arity,
        .use_generic = use_generic,
        .sloppy_this = sloppy_this,
        .skip_rewind = skip_rewind,
    };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeCallJsCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_fn_v: native_backend.NativeVal = undefined;
    var have_nat_fn = false;
    defer if (have_nat_fn and nat_eng != null) nat_eng.?.releaseProtectedVal(nat_fn_v);

    if (!use_generic and native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(allocator);
        const e = &nat_eng.?;
        e.freeVal(try e.eval(setup_src, "<setup>"));
        nat_fn_v = e.protectVal(try e.getGlobalProperty("__f"));
        have_nat_fn = true;
        n_ctx = .{
            .eng = e,
            .fn_val = nat_fn_v,
            .args = undefined,
            .arity = arity,
        };
        for (0..arity) |i| {
            n_ctx.args[i] = e.protectVal(e.newInt32(@intCast(i + 1)));
        }
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeCallJsCtx.runBatch };
    }
    defer if (nat_eng) |*e| {
        if (have_nat_fn) {
            for (0..arity) |i| e.releaseProtectedVal(n_ctx.args[i]);
        }
    };

    const res = try runPairedOrSingle(
        allocator,
        cfg,
        64,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = CallJsCtx.runBatch },
        nat_runner,
        "native baseline unsupported for backend",
    );

    if (res.jsbay) |jr| {
        if (jr.supported) {
            const cnt = try jsbayEvalToNumber(id, "__c", "<verify>");
            if (@as(u64, @intFromFloat(cnt)) != j_ctx.executed_ops) return error.VerificationFailed;
        }
    }
    if (res.native) |nr| {
        if (nr.supported and nat_eng != null) {
            const cnt_v = try nat_eng.?.eval("__c", "<verify>");
            defer nat_eng.?.freeVal(cnt_v);
            const cnt = try nat_eng.?.toNumber(cnt_v);
            if (@as(u64, @intFromFloat(cnt)) != n_ctx.executed_ops) return error.VerificationFailed;
        }
    }
    return res;
}

fn benchCallJs0(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 0, false, false, false);
}
fn benchCallJs1(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 1, false, false, false);
}
fn benchCallJs4(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 4, false, false, false);
}
fn benchCallJsGeneric1(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 1, true, false, false);
}
fn benchCallJs0NoRewind(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 0, false, false, true);
}
fn benchCallJs0Sloppy(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 0, false, true, false);
}
fn benchCallJs1Sloppy(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 1, false, true, false);
}
fn benchCallJs4Sloppy(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchCallJsOpts(a, cfg, nid, 4, false, true, false);
}

const ScopedCallCtx = struct {
    fn_val: abi.jsbay_value_t,
    arg: abi.jsbay_local_t,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn scopeBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *ScopedCallCtx = @ptrCast(@alignCast(raw.?));
        var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.fn_val, &fn_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var out: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            const st = abi.jsbay_local_call_1(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, self.arg, &out, &exc);
            if (st != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= out;
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const Runner = struct {
            id: i32,
            body: *ScopedCallCtx,
        };
        const r: *Runner = @ptrCast(@alignCast(raw_ctx));
        r.body.target_ops = target_ops;
        r.body.err = null;
        try jsbayCheckOk(abi.jsbay_engine_with_local_scope(r.id, ScopedCallCtx.scopeBody, r.body), 0);
        if (r.body.err) |e| return e;
        return .{ .ops_completed = target_ops, .checksum = r.body.checksum };
    }
};

fn benchCallJs1Scoped(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay local scope API" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const fn_v = try jsbayEvalOk(id, "globalThis.__c = 0; globalThis.__f = function(x){ __c++; return x + 1; }; globalThis.__f", "<setup>");
    defer _ = abi.jsbay_value_release(fn_v);

    var body: ScopedCallCtx = .{ .fn_val = fn_v, .arg = abi.JSBAY_LOCAL_I32(1) };
    var wrap = struct { id: i32, body: *ScopedCallCtx }{ .id = id, .body = &body };
    return try runPairedOrSingle(
        a,
        cfg,
        64,
        null,
        0,
        .{ .ctx = &wrap, .run_batch = ScopedCallCtx.runBatch },
        null,
        "jsbay value scope API",
    );
}

const JsbayCallbackDriverCtx = struct {
    id: i32,
    driver_fn: abi.jsbay_value_t,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayCallbackDriverCtx = @ptrCast(@alignCast(raw.?));
        var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.driver_fn, &fn_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        g_jsbay_host_hits = 0;
        var out: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_call_1(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, abi.JSBAY_LOCAL_F64(@floatFromInt(self.target_ops)), &out, &exc) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var num: f64 = 0;
        if (abi.jsbay_local_to_number(scope, out, &num) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        if (g_jsbay_host_hits != self.target_ops) {
            self.err = error.CallbackCountMismatch;
            return abi.JSBAY_OK;
        }
        self.checksum = @intFromFloat(num);
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayCallbackDriverCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayCallbackDriverCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeCallbackDriverCtx = struct {
    eng: *native_backend.NativeContext,
    driver_fn: native_backend.NativeVal,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeCallbackDriverCtx = @ptrCast(@alignCast(raw_ctx));
        const n_val = self.eng.newNumber(@floatFromInt(target_ops));
        defer self.eng.freeVal(n_val);

        native_backend.resetNativeHostHits();
        const out = try self.eng.call(self.driver_fn, &.{n_val});
        defer self.eng.freeVal(out);
        const num = try self.eng.toNumber(out);
        if (native_backend.getNativeHostHits() != target_ops) return error.CallbackCountMismatch;
        return .{ .ops_completed = target_ops, .checksum = @intFromFloat(num) };
    }
};

fn jsbayHostAddInline(
    scope: abi.jsbay_scope_t,
    _: ?*anyopaque,
    _: abi.jsbay_local_t,
    argc: usize,
    args: [*c]const abi.jsbay_local_t,
    out_value: [*c]abi.jsbay_local_t,
    out_exception: [*c]abi.jsbay_local_t,
) callconv(.c) abi.jsbay_status_t {
    g_jsbay_host_hits += 1;
    out_exception.* = abi.JSBAY_LOCAL_EMPTY;
    if (argc < 2) {
        out_value.* = abi.JSBAY_LOCAL_I32(0);
        return abi.JSBAY_OK;
    }
    var a: f64 = 0;
    var b: f64 = 0;
    if (abi.JSBAY_LOCAL_IS_NUMBER(args[0])) a = abi.JSBAY_LOCAL_AS_F64(args[0]) else _ = abi.jsbay_local_to_number(scope, args[0], &a);
    if (abi.JSBAY_LOCAL_IS_NUMBER(args[1])) b = abi.JSBAY_LOCAL_AS_F64(args[1]) else _ = abi.jsbay_local_to_number(scope, args[1], &b);
    out_value.* = abi.JSBAY_LOCAL_F64(a + b);
    return abi.JSBAY_OK;
}

fn jsbayHostAddF64(_: ?*anyopaque, argc: usize, args: [*c]const f64, out_value: [*c]f64) callconv(.c) abi.jsbay_status_t {
    g_jsbay_host_hits += 1;
    if (argc < 2) {
        out_value.* = 0;
        return abi.JSBAY_OK;
    }
    out_value.* = args[0] + args[1];
    return abi.JSBAY_OK;
}

const HostCallbackKind = enum { noop, add, add_inline, add_f64, varargs, json };

fn benchHostCallback(
    allocator: std.mem.Allocator,
    cfg: harness.BenchConfig,
    next_id: *i32,
    kind: HostCallbackKind,
) !WorkloadOutcome {
    const driver_src: [:0]const u8 = switch (kind) {
        .noop => "globalThis.__drive = function(n){ for(let i=0;i<n;i++) hostNoop(); return n; }; 0",
        .add, .add_inline, .add_f64 => "globalThis.__drive = function(n){ let s=0; for(let i=0;i<n;i++) s += hostAdd(i, 1); return s; }; 0",
        .varargs => "globalThis.__drive = function(n){ let s=0; for(let i=0;i<n;i++) s += hostVarargs(i, 'alpha', true, 1.5, 2, 'beta-tag', false, 42); return s; }; 0",
        .json => "globalThis.__jobj = {name:'jsbay',id:42,active:true,tags:['a','b','c']}; globalThis.__drive = function(n){ let s=0; for(let i=0;i<n;i++){ const r = hostJson(__jobj); s += r.id; } return s; }; 0",
    };

    const id = allocId(next_id);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var fn_noop: abi.jsbay_value_t = 0;
    var exc: abi.jsbay_value_t = 0;
    try jsbayCheckOk(abi.jsbay_engine_bind_local(id, c_abi.utf8("hostNoop"), jsbayHostNoop, null, null, &fn_noop, &exc), exc);
    defer _ = abi.jsbay_value_release(fn_noop);

    var fn_add: abi.jsbay_value_t = 0;
    switch (kind) {
        .add_inline => try jsbayCheckOk(abi.jsbay_engine_bind_local(id, c_abi.utf8("hostAdd"), jsbayHostAddInline, null, null, &fn_add, &exc), exc),
        .add_f64 => try jsbayCheckOk(abi.jsbay_engine_bind_local_f64(id, c_abi.utf8("hostAdd"), jsbayHostAddF64, null, null, &fn_add, &exc), exc),
        else => try jsbayCheckOk(abi.jsbay_engine_bind_local(id, c_abi.utf8("hostAdd"), jsbayHostAdd, null, null, &fn_add, &exc), exc),
    }
    defer _ = abi.jsbay_value_release(fn_add);

    var fn_varargs: abi.jsbay_value_t = 0;
    try jsbayCheckOk(abi.jsbay_engine_bind_local(id, c_abi.utf8("hostVarargs"), jsbayHostVarargs, null, null, &fn_varargs, &exc), exc);
    defer _ = abi.jsbay_value_release(fn_varargs);

    var fn_json: abi.jsbay_value_t = 0;
    try jsbayCheckOk(abi.jsbay_engine_bind_local(id, c_abi.utf8("hostJson"), jsbayHostJson, null, null, &fn_json, &exc), exc);
    defer _ = abi.jsbay_value_release(fn_json);

    var driver_v: abi.jsbay_value_t = 0;
    {
        const SetupCtx = struct {
            driver_src: [:0]const u8,
            driver_val: abi.jsbay_value_t = 0,
            err: ?anyerror = null,
            fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                var eval_v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var l_exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var glob: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var drv: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_evaluate(scope, c_abi.utf8(self.driver_src), c_abi.utf8("<driver>"), null, &eval_v, &l_exc) != abi.JSBAY_OK or
                    abi.jsbay_local_global(scope, &glob) != abi.JSBAY_OK or
                    abi.jsbay_local_get(scope, glob, c_abi.utf8("__drive"), &drv, &l_exc) != abi.JSBAY_OK or
                    abi.jsbay_local_retain(scope, drv, &self.driver_val) != abi.JSBAY_OK)
                {
                    self.err = error.JsBayCallFailed;
                }
                return abi.JSBAY_OK;
            }
        };
        var s_ctx: SetupCtx = .{ .driver_src = driver_src };
        try runInTurn(id, SetupCtx, &s_ctx);
        driver_v = s_ctx.driver_val;
    }
    defer _ = abi.jsbay_value_release(driver_v);

    var j_ctx: JsbayCallbackDriverCtx = .{ .id = id, .driver_fn = driver_v };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeCallbackDriverCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_driver: native_backend.NativeVal = undefined;
    var have_nat_driver = false;
    defer if (have_nat_driver and nat_eng != null) nat_eng.?.releaseProtectedVal(nat_driver);

    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(allocator);
        const e = &nat_eng.?;
        try e.bindNoopAndAdd();
        e.freeVal(try e.eval(driver_src, "<driver>"));
        nat_driver = e.protectVal(try e.getGlobalProperty("__drive"));
        have_nat_driver = true;
        n_ctx = .{ .eng = e, .driver_fn = nat_driver };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeCallbackDriverCtx.runBatch };
    }

    return try runPairedOrSingle(
        allocator,
        cfg,
        128,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayCallbackDriverCtx.runBatch },
        nat_runner,
        "native baseline unsupported for backend",
    );
}

fn benchHostNoop(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHostCallback(a, cfg, nid, .noop);
}
fn benchHostAdd(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHostCallback(a, cfg, nid, .add);
}
fn benchHostAddInline(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHostCallback(a, cfg, nid, .add_inline);
}
fn benchHostAddF64(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHostCallback(a, cfg, nid, .add_f64);
}
fn benchHostVarargs(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHostCallback(a, cfg, nid, .varargs);
}
fn benchHostJson(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHostCallback(a, cfg, nid, .json);
}

fn benchCallManyF64(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay call_many_f64 ABI" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const fn_v = try jsbayEvalOk(id, "globalThis.__draw4 = function(x,y,w,h){ return x + y + w + h; }; globalThis.__draw4", "<draw>");
    defer _ = abi.jsbay_value_release(fn_v);

    var args_buf: [64 * 4]f64 = undefined;
    for (0..64) |i| {
        const base: f64 = @floatFromInt(i);
        args_buf[i * 4 + 0] = base;
        args_buf[i * 4 + 1] = base + 1.0;
        args_buf[i * 4 + 2] = 10.0;
        args_buf[i * 4 + 3] = 20.0;
    }

    const CallManyCtx = struct {
        id: i32,
        fn_val: abi.jsbay_value_t,
        args: *const [64 * 4]f64,
        target_ops: usize = 0,
        checksum: u64 = 0,
        err: ?anyerror = null,

        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_import(scope, self.fn_val, &fn_local) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            var remaining = self.target_ops;
            var checksum: u64 = 0;
            while (remaining > 0) {
                const chunk = @min(remaining, 64);
                var last: f64 = 0;
                var completed: usize = 0;
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_call_many_f64(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, self.args, chunk, 4, abi.JSBAY_CALL_FLAG_SLOPPY_THIS, &last, &completed, &exc) != abi.JSBAY_OK or completed != chunk) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= @intFromFloat(last);
                remaining -= chunk;
            }
            self.checksum = checksum;
            return abi.JSBAY_OK;
        }

        fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.target_ops = target_ops;
            try runInTurn(self.id, @This(), self);
            return .{ .ops_completed = target_ops, .checksum = self.checksum };
        }
    };

    var j_ctx: CallManyCtx = .{ .id = id, .fn_val = fn_v, .args = &args_buf };
    return try runPairedOrSingle(a, cfg, 64, null, 0, .{ .ctx = &j_ctx, .run_batch = CallManyCtx.runBatch }, null, "jsbay call_many_f64");
}

// ---------------------------------------------------------------------------
// 2. Objects & Properties
// ---------------------------------------------------------------------------

const JsbayObjCreateCtx = struct {
    id: i32,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayObjCreateCtx = @ptrCast(@alignCast(raw.?));
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var obj: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_object(scope, &obj) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= obj;
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayObjCreateCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayObjCreateCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeObjCreateCtx = struct {
    eng: *native_backend.NativeContext,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeObjCreateCtx = @ptrCast(@alignCast(raw_ctx));
        const checksum = try self.eng.objCreateBatchNative(target_ops);
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchObjectCreate(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);
    var j_ctx: JsbayObjCreateCtx = .{ .id = id };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeObjCreateCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.? };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeObjCreateCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        64,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayObjCreateCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

const JsbayPropCtx = struct {
    id: i32,
    obj: abi.jsbay_value_t,
    key: [:0]const u8,
    is_set: bool,
    skip_rewind: bool = false,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayPropCtx = @ptrCast(@alignCast(raw.?));
        var obj_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.obj, &obj_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var mark: abi.jsbay_scope_mark_t = 0;
        if (!self.skip_rewind and abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        const k = c_abi.utf8(self.key);
        const write_val = abi.JSBAY_LOCAL_I32(99);
        var checksum: u64 = 0;
        if (self.is_set) {
            for (0..self.target_ops) |_| {
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_set(scope, obj_local, k, write_val, &exc) != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= 1;
                if (!self.skip_rewind) _ = abi.jsbay_scope_rewind(scope, mark);
            }
        } else {
            for (0..self.target_ops) |_| {
                var out: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_get(scope, obj_local, k, &out, &exc) != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= out;
                if (!self.skip_rewind) _ = abi.jsbay_scope_rewind(scope, mark);
            }
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayPropCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayPropCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativePropCtx = struct {
    eng: *native_backend.NativeContext,
    obj: native_backend.NativeVal,
    key: [:0]const u8,
    write_val: native_backend.NativeVal,
    is_set: bool,
    cached: bool = false,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativePropCtx = @ptrCast(@alignCast(raw_ctx));
        const checksum = if (self.is_set)
            try self.eng.propSetBatchNative(self.obj, self.key, self.write_val, self.cached, target_ops)
        else
            try self.eng.propGetBatchNative(self.obj, self.key, self.cached, target_ops);
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchPropertyAccess(
    a: std.mem.Allocator,
    cfg: harness.BenchConfig,
    nid: *i32,
    key: [:0]const u8,
    is_set: bool,
    skip_rewind: bool,
) !WorkloadOutcome {
    const setup_src: [:0]const u8 = "({k0:0,k1:1,k2:2,k3:3,k4:42,k5:5,k6:6,k7:7})";
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const obj = try jsbayEvalOk(id, setup_src, "<prop>");
    defer _ = abi.jsbay_value_release(obj);

    var j_ctx: JsbayPropCtx = .{ .id = id, .obj = obj, .key = key, .is_set = is_set, .skip_rewind = skip_rewind };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativePropCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_obj: native_backend.NativeVal = undefined;
    var nat_write: native_backend.NativeVal = undefined;
    var have_nat = false;
    defer if (have_nat and nat_eng != null) {
        nat_eng.?.releaseProtectedVal(nat_obj);
        nat_eng.?.releaseProtectedVal(nat_write);
    };

    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        const e = &nat_eng.?;
        nat_obj = e.protectVal(try e.eval(setup_src, "<prop>"));
        nat_write = e.protectVal(e.newInt32(99));
        have_nat = true;
        n_ctx = .{ .eng = e, .obj = nat_obj, .key = key, .write_val = nat_write, .is_set = is_set };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativePropCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        64,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayPropCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

fn benchPropGetHit(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchPropertyAccess(a, cfg, nid, "k4", false, false);
}

fn benchPropGetHitNoRewind(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchPropertyAccess(a, cfg, nid, "k4", false, true);
}

const ScopedPropCtx = struct {
    id: i32,
    obj: abi.jsbay_value_t,
    key: abi.jsbay_key_t,
    is_set: bool = false,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *ScopedPropCtx = @ptrCast(@alignCast(raw.?));
        var obj_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.obj, &obj_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        if (self.is_set) {
            const write_val = abi.JSBAY_LOCAL_I32(99);
            for (0..self.target_ops) |_| {
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_set_key(scope, obj_local, self.key, write_val, &exc) != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= 1;
            }
        } else {
            for (0..self.target_ops) |_| {
                var out: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                const st = abi.jsbay_local_get_key(scope, obj_local, self.key, &out, &exc);
                if (st != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= out;
            }
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *ScopedPropCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, ScopedPropCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

fn benchPropGetHitScoped(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay keyed local scope API" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const obj = try jsbayEvalOk(id, "({k0:0,k1:1,k2:2,k3:3,k4:42,k5:5,k6:6,k7:7})", "<prop>");
    defer _ = abi.jsbay_value_release(obj);
    var key: abi.jsbay_key_t = 0;
    try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8("k4"), &key));
    defer _ = abi.jsbay_key_release(key);

    var body: ScopedPropCtx = .{ .id = id, .obj = obj, .key = key };
    return try runPairedOrSingle(
        a,
        cfg,
        64,
        null,
        0,
        .{ .ctx = &body, .run_batch = ScopedPropCtx.runBatch },
        null,
        "jsbay keyed local scope API",
    );
}
fn benchPropKeyPaired(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, is_set: bool) !WorkloadOutcome {
    const setup_src: [:0]const u8 = "({k0:0,k1:1,k2:2,k3:3,k4:42,k5:5,k6:6,k7:7})";
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const obj = try jsbayEvalOk(id, setup_src, "<prop>");
    defer _ = abi.jsbay_value_release(obj);
    var key: abi.jsbay_key_t = 0;
    try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8("k4"), &key));
    defer _ = abi.jsbay_key_release(key);

    var body: ScopedPropCtx = .{ .id = id, .obj = obj, .key = key, .is_set = is_set };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativePropCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_obj: native_backend.NativeVal = undefined;
    var nat_write: native_backend.NativeVal = undefined;
    var have_nat = false;
    defer if (have_nat and nat_eng != null) {
        nat_eng.?.releaseProtectedVal(nat_obj);
        nat_eng.?.releaseProtectedVal(nat_write);
    };

    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        const e = &nat_eng.?;
        nat_obj = e.protectVal(try e.eval(setup_src, "<prop>"));
        nat_write = e.protectVal(e.newInt32(99));
        have_nat = true;
        n_ctx = .{ .eng = e, .obj = nat_obj, .key = "k4", .write_val = nat_write, .is_set = is_set, .cached = true };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativePropCtx.runBatch };
    }

    return try runPairedOrSingle(a, cfg, 64, null, 0, .{ .ctx = &body, .run_batch = ScopedPropCtx.runBatch }, nat_runner, "native baseline unsupported");
}
fn benchPropGetHitKeyPaired(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchPropKeyPaired(a, cfg, nid, false);
}
fn benchPropSetOverwriteKeyPaired(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchPropKeyPaired(a, cfg, nid, true);
}
fn benchPropGetMiss(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchPropertyAccess(a, cfg, nid, "missing_key", false, false);
}
fn benchPropSetOverwrite(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchPropertyAccess(a, cfg, nid, "k4", true, false);
}

fn benchRecordCallF64(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay record_call_f64 ABI" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const fn_v = try jsbayEvalOk(id, "globalThis.__touch = function(e){ return e.x + e.y + e.w + e.h; }; globalThis.__touch", "<touch>");
    defer _ = abi.jsbay_value_release(fn_v);

    var keys: [4]abi.jsbay_key_t = .{ 0, 0, 0, 0 };
    const names = [_][:0]const u8{ "x", "y", "w", "h" };
    for (names, 0..) |name, idx| try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8(name), &keys[idx]));
    defer for (keys) |k| {
        _ = abi.jsbay_key_release(k);
    };

    const Ctx = struct {
        id: i32,
        fn_val: abi.jsbay_value_t,
        keys: *const [4]abi.jsbay_key_t,
        target_ops: usize = 0,
        checksum: u64 = 0,
        err: ?anyerror = null,

        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_import(scope, self.fn_val, &fn_local) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            const vals = [_]f64{ 12.5, 24.5, 100.0, 200.0 };
            var checksum: u64 = 0;
            for (0..self.target_ops) |_| {
                var out: f64 = 0;
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_record_call_f64(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, self.keys, &vals, 4, abi.JSBAY_CALL_FLAG_SLOPPY_THIS, &out, &exc) != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= @intFromFloat(out);
            }
            self.checksum = checksum;
            return abi.JSBAY_OK;
        }
        fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.target_ops = target_ops;
            try runInTurn(self.id, @This(), self);
            return .{ .ops_completed = target_ops, .checksum = self.checksum };
        }
    };
    var j_ctx: Ctx = .{ .id = id, .fn_val = fn_v, .keys = &keys };
    return try runPairedOrSingle(a, cfg, 32, null, 0, .{ .ctx = &j_ctx, .run_batch = Ctx.runBatch }, null, "jsbay record_call_f64");
}

fn benchRecordPlanCommon(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, use_plan: bool) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay batch/plan ABI" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const fn_v = try jsbayEvalOk(id, "globalThis.__touch = function(e){ return e.x + e.y + e.w + e.h; }; globalThis.__touch", "<plan>");
    defer _ = abi.jsbay_value_release(fn_v);

    var keys: [4]abi.jsbay_key_t = .{ 0, 0, 0, 0 };
    const names = [_][:0]const u8{ "x", "y", "w", "h" };
    for (names, 0..) |name, idx| try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8(name), &keys[idx]));
    defer for (keys) |k| {
        _ = abi.jsbay_key_release(k);
    };

    var ops: [6]abi.jsbay_batch_op_t = std.mem.zeroes([6]abi.jsbay_batch_op_t);
    ops[0].opcode = abi.JSBAY_BATCH_OP_NEW_OBJECT;
    ops[0].dst_reg = 0;
    for (0..4) |i| {
        ops[1 + i].opcode = abi.JSBAY_BATCH_OP_SET_KEY;
        ops[1 + i].dst_reg = abi.JSBAY_BATCH_DISCARD_REG;
        ops[1 + i].reg_mask = abi.JSBAY_BATCH_REG_TARGET;
        ops[1 + i].key = keys[i];
        ops[1 + i].target = 0;
        ops[1 + i].this_or_val = if (use_plan) abi.JSBAY_BATCH_PARAM_F64(i) else abi.JSBAY_LOCAL_F64(@floatFromInt(i + 1));
    }
    ops[5].opcode = abi.JSBAY_BATCH_OP_CALL;
    ops[5].argc = 1;
    ops[5].reg_mask = abi.JSBAY_BATCH_REG_ARG0;
    ops[5].flags = abi.JSBAY_BATCH_FLAG_SLOPPY_THIS;
    ops[5].dst_reg = 1;
    ops[5].target = if (use_plan) abi.JSBAY_BATCH_PARAM_LOCAL(0) else 0;
    ops[5].this_or_val = abi.JSBAY_LOCAL_UNDEFINED;
    ops[5].args[0] = 0;

    var plan: abi.jsbay_plan_t = null;
    if (use_plan) try jsbayLocalCheckOk(abi.jsbay_plan_prepare(id, &ops, ops.len, 0, &plan));
    defer if (plan != null) abi.jsbay_plan_destroy(plan);

    const Ctx = struct {
        id: i32,
        fn_val: abi.jsbay_value_t,
        use_plan: bool,
        plan: abi.jsbay_plan_t,
        ops: *[6]abi.jsbay_batch_op_t,
        target_ops: usize = 0,
        checksum: u64 = 0,
        err: ?anyerror = null,

        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_import(scope, self.fn_val, &fn_local) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            if (!self.use_plan) self.ops[5].target = fn_local;
            const l_params = [_]abi.jsbay_local_t{fn_local};
            const f_params = [_]f64{ 1.0, 2.0, 3.0, 4.0 };
            var checksum: u64 = 0;
            if (self.use_plan) {
                for (0..self.target_ops) |_| {
                    var out: f64 = 0;
                    var completed: usize = 0;
                    var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    if (abi.jsbay_local_exec_plan_f64(scope, self.plan, &l_params, 1, &f_params, 4, &out, &completed, &exc) != abi.JSBAY_OK or completed != 6) {
                        self.err = error.JsBayCallFailed;
                        return abi.JSBAY_OK;
                    }
                    checksum +%= @intFromFloat(out);
                }
            } else {
                var mark: abi.jsbay_scope_mark_t = 0;
                _ = abi.jsbay_scope_mark(scope, &mark);
                for (0..self.target_ops) |_| {
                    self.ops[5].reg_mask = abi.JSBAY_BATCH_REG_ARG0;
                    var completed: usize = 0;
                    var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    if (abi.jsbay_local_exec_batch(scope, self.ops, self.ops.len, null, 0, &completed, &exc) != abi.JSBAY_OK or completed != 6) {
                        self.err = error.JsBayCallFailed;
                        return abi.JSBAY_OK;
                    }
                    checksum +%= completed;
                    _ = abi.jsbay_scope_rewind(scope, mark);
                }
            }
            self.checksum = checksum;
            return abi.JSBAY_OK;
        }
        fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.target_ops = target_ops;
            try runInTurn(self.id, @This(), self);
            return .{ .ops_completed = target_ops, .checksum = self.checksum };
        }
    };
    var j_ctx: Ctx = .{ .id = id, .fn_val = fn_v, .use_plan = use_plan, .plan = plan, .ops = &ops };
    return try runPairedOrSingle(a, cfg, 32, null, 0, .{ .ctx = &j_ctx, .run_batch = Ctx.runBatch }, null, "jsbay batch/plan ABI");
}
fn benchExecBatchRecord(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchRecordPlanCommon(a, cfg, nid, false);
}
fn benchExecPlanRecordF64(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchRecordPlanCommon(a, cfg, nid, true);
}

fn benchExecPlanManyF64(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay columnar plan ABI" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const fn_v = try jsbayEvalOk(id, "(function(o){ return o.x + o.y + o.phase + o.alpha; })", "<plan_many>");
    defer _ = abi.jsbay_value_release(fn_v);

    var kx: abi.jsbay_key_t = 0;
    var ky: abi.jsbay_key_t = 0;
    var kp: abi.jsbay_key_t = 0;
    var ka: abi.jsbay_key_t = 0;
    try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8("x"), &kx));
    defer _ = abi.jsbay_key_release(kx);
    try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8("y"), &ky));
    defer _ = abi.jsbay_key_release(ky);
    try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8("phase"), &kp));
    defer _ = abi.jsbay_key_release(kp);
    try jsbayLocalCheckOk(abi.jsbay_key_create(id, c_abi.utf8("alpha"), &ka));
    defer _ = abi.jsbay_key_release(ka);

    var ops: [6]abi.jsbay_batch_op_t = .{
        .{ .opcode = abi.JSBAY_BATCH_OP_NEW_OBJECT, .argc = 0, .reg_mask = 0, .flags = 0, .aux = 0, .dst_reg = 0, .out_slot = 0, ._pad = 0, .key = 0, .target = 0, .this_or_val = 0, .args = .{ 0, 0, 0, 0 } },
        .{ .opcode = abi.JSBAY_BATCH_OP_SET_KEY, .argc = 0, .reg_mask = abi.JSBAY_BATCH_REG_TARGET, .flags = 0, .aux = 0, .dst_reg = abi.JSBAY_BATCH_DISCARD_REG, .out_slot = 0, ._pad = 0, .key = kx, .target = 0, .this_or_val = abi.JSBAY_BATCH_PARAM_F64(0), .args = .{ 0, 0, 0, 0 } },
        .{ .opcode = abi.JSBAY_BATCH_OP_SET_KEY, .argc = 0, .reg_mask = abi.JSBAY_BATCH_REG_TARGET, .flags = 0, .aux = 0, .dst_reg = abi.JSBAY_BATCH_DISCARD_REG, .out_slot = 0, ._pad = 0, .key = ky, .target = 0, .this_or_val = abi.JSBAY_BATCH_PARAM_F64(1), .args = .{ 0, 0, 0, 0 } },
        .{ .opcode = abi.JSBAY_BATCH_OP_SET_KEY, .argc = 0, .reg_mask = abi.JSBAY_BATCH_REG_TARGET, .flags = 0, .aux = 0, .dst_reg = abi.JSBAY_BATCH_DISCARD_REG, .out_slot = 0, ._pad = 0, .key = kp, .target = 0, .this_or_val = abi.JSBAY_BATCH_PARAM_F64(2), .args = .{ 0, 0, 0, 0 } },
        .{ .opcode = abi.JSBAY_BATCH_OP_SET_KEY, .argc = 0, .reg_mask = abi.JSBAY_BATCH_REG_TARGET, .flags = 0, .aux = 0, .dst_reg = abi.JSBAY_BATCH_DISCARD_REG, .out_slot = 0, ._pad = 0, .key = ka, .target = 0, .this_or_val = abi.JSBAY_BATCH_PARAM_F64(3), .args = .{ 0, 0, 0, 0 } },
        .{ .opcode = abi.JSBAY_BATCH_OP_CALL, .argc = 1, .reg_mask = abi.JSBAY_BATCH_REG_ARG0, .flags = abi.JSBAY_BATCH_FLAG_SLOPPY_THIS, .aux = 0, .dst_reg = abi.JSBAY_BATCH_DISCARD_REG, .out_slot = 0, ._pad = 0, .key = 0, .target = abi.JSBAY_BATCH_PARAM_LOCAL(0), .this_or_val = abi.JSBAY_LOCAL_UNDEFINED, .args = .{ 0, 0, 0, 0 } },
    };
    var plan: abi.jsbay_plan_t = null;
    try jsbayLocalCheckOk(abi.jsbay_plan_prepare(id, &ops, ops.len, 0, &plan));
    defer abi.jsbay_plan_destroy(plan);

    const Ctx = struct {
        id: i32,
        fn_val: abi.jsbay_value_t,
        plan: abi.jsbay_plan_t,
        target_ops: usize = 0,
        checksum: u64 = 0,
        err: ?anyerror = null,
        rows: [64 * 4]f64 = @splat(1.0),

        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_import(scope, self.fn_val, &fn_local) != abi.JSBAY_OK) return abi.JSBAY_INVALID_ARGUMENT;
            const l_params = [_]abi.jsbay_local_t{fn_local};
            var remaining = self.target_ops;
            var checksum: u64 = 0;
            while (remaining > 0) {
                const chunk = @min(remaining, 64);
                var out: f64 = 0;
                var completed: usize = 0;
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_exec_plan_many_f64(scope, self.plan, &l_params, 1, &self.rows, chunk, 4, &out, &completed, &exc) != abi.JSBAY_OK or completed != chunk) {
                    return abi.JSBAY_INVALID_ARGUMENT;
                }
                checksum +%= @intFromFloat(out);
                remaining -= chunk;
            }
            self.checksum = checksum;
            return abi.JSBAY_OK;
        }
        fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.target_ops = target_ops;
            try runInTurn(self.id, @This(), self);
            return .{ .ops_completed = target_ops, .checksum = self.checksum };
        }
    };
    var j_ctx: Ctx = .{ .id = id, .fn_val = fn_v, .plan = plan };
    return try runPairedOrSingle(a, cfg, 32, null, 0, .{ .ctx = &j_ctx, .run_batch = Ctx.runBatch }, null, "jsbay columnar plan ABI");
}

fn benchPropSetNew(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay-only fresh-object isolation" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const batch: usize = 512;
    const MeasureCtx = struct {
        count: usize,
        elapsed_ns: u64 = 0,
        err: ?anyerror = null,
        fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var objs: [batch]abi.jsbay_local_t = undefined;
            for (0..self.count) |i| {
                if (abi.jsbay_local_new_object(scope, &objs[i]) != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
            }
            const k = c_abi.utf8("fresh");
            const v = abi.JSBAY_LOCAL_I32(77);
            var checksum: u64 = 0;
            const t0 = harness.nowNs();
            for (0..self.count) |i| {
                var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                if (abi.jsbay_local_set(scope, objs[i], k, v, &exc) != abi.JSBAY_OK) {
                    self.err = error.JsBayCallFailed;
                    return abi.JSBAY_OK;
                }
                checksum +%= 1;
            }
            const t1 = harness.nowNs();
            std.mem.doNotOptimizeAway(checksum);
            self.elapsed_ns = if (t1 > t0) t1 - t0 else 1;
            return abi.JSBAY_OK;
        }
    };

    var warm: MeasureCtx = .{ .count = 128 };
    for (0..2) |_| try runInTurn(id, MeasureCtx, &warm);

    const records = try a.alloc(harness.SampleRecord, cfg.samples);
    errdefer a.free(records);
    for (0..cfg.samples) |s| {
        var ctx: MeasureCtx = .{ .count = batch };
        try runInTurn(id, MeasureCtx, &ctx);
        records[s] = .{
            .elapsed_ns = ctx.elapsed_ns,
            .ops = batch,
            .ns_per_op = @as(f64, @floatFromInt(ctx.elapsed_ns)) / @as(f64, @floatFromInt(batch)),
        };
    }

    const stats = try harness.computeStats(a, records, 0);
    return .{
        .jsbay = .{ .path = .jsbay, .supported = true, .stats = stats, .samples = records },
        .native = null,
    };
}

// ---------------------------------------------------------------------------
// 3. Values, Handles, Strings, Buffers, JSON
// ---------------------------------------------------------------------------

const JsbayRetainCtx = struct {
    val: abi.jsbay_value_t,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayRetainCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            var dup: abi.jsbay_value_t = 0;
            try jsbayCheckOk(abi.jsbay_value_retain(self.val, &dup), 0);
            checksum +%= dup;
            _ = abi.jsbay_value_release(dup);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

const NativeRetainCtx = struct {
    eng: *native_backend.NativeContext,
    val: native_backend.NativeVal,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeRetainCtx = @ptrCast(@alignCast(raw_ctx));
        const checksum = try self.eng.retainReleaseBatchNative(self.val, target_ops);
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchHandleRetainReleaseWithId(a: std.mem.Allocator, cfg: harness.BenchConfig, id: i32) !WorkloadOutcome {
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const obj = try jsbayCreateRetainedEmptyObj(id);
    defer _ = abi.jsbay_value_release(obj);
    var j_ctx: JsbayRetainCtx = .{ .val = obj };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeRetainCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_obj: native_backend.NativeVal = undefined;
    var have_nat = false;
    defer if (have_nat and nat_eng != null) nat_eng.?.releaseProtectedVal(nat_obj);

    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        nat_obj = nat_eng.?.protectVal(try nat_eng.?.newObject());
        have_nat = true;
        n_ctx = .{ .eng = &nat_eng.?, .val = nat_obj };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeRetainCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        128,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayRetainCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

fn benchHandleRetainRelease(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchHandleRetainReleaseWithId(a, cfg, allocId(nid));
}
fn benchHandleRetainRelease8191(a: std.mem.Allocator, cfg: harness.BenchConfig, _: *i32, _: []const u8) !WorkloadOutcome {
    return benchHandleRetainReleaseWithId(a, cfg, 8191);
}
fn benchHandleRetainRelease8192(a: std.mem.Allocator, cfg: harness.BenchConfig, _: *i32, _: []const u8) !WorkloadOutcome {
    return benchHandleRetainReleaseWithId(a, cfg, 8192);
}
fn benchHandleRetainReleaseHighId(a: std.mem.Allocator, cfg: harness.BenchConfig, _: *i32, _: []const u8) !WorkloadOutcome {
    return benchHandleRetainReleaseWithId(a, cfg, 200_000);
}

const JsbayStrCtx = struct {
    id: i32,
    input: [:0]const u8,
    scratch: []u8,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayStrCtx = @ptrCast(@alignCast(raw.?));
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var sv: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_string(scope, c_abi.utf8(self.input), &sv) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            var out_len: usize = 0;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_to_utf8_into(scope, sv, self.scratch.ptr, self.scratch.len, &out_len, &exc) != abi.JSBAY_OK or
                out_len != self.input.len)
            {
                self.err = error.LengthMismatch;
                return abi.JSBAY_OK;
            }
            checksum +%= out_len +% self.scratch[0];
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayStrCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayStrCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeStrCtx = struct {
    eng: *native_backend.NativeContext,
    input: [:0]const u8,
    scratch: []u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeStrCtx = @ptrCast(@alignCast(raw_ctx));
        const checksum = try self.eng.strRoundtripBatchNative(self.input, self.scratch, target_ops);
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchStringRoundtrip(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, payload_len: usize) !WorkloadOutcome {
    const input = if (payload_len <= SMALL_STR.len)
        try dupeSentinelZ(a, SMALL_STR)
    else
        try allocPayload(a, payload_len, 'x');
    defer a.free(input);

    const scratch = try a.alloc(u8, input.len + 64);
    defer a.free(scratch);

    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var j_ctx: JsbayStrCtx = .{ .id = id, .input = input, .scratch = scratch };
    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeStrCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.?, .input = input, .scratch = scratch };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeStrCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        32,
        null,
        input.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayStrCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

fn benchStr16B(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchStringRoundtrip(a, cfg, nid, 16);
}
fn benchStr16K(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchStringRoundtrip(a, cfg, nid, 16384);
}

const JsbaySsoCtx = struct {
    id: i32,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbaySsoCtx = @ptrCast(@alignCast(raw.?));
        var checksum: u64 = 0;
        const s = "jsbay!";
        var out_buf: [6]u8 = undefined;
        for (0..self.target_ops) |_| {
            var v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_string(scope, c_abi.utf8(s), &v) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            var out_len: usize = 0;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_to_utf8_into(scope, v, &out_buf, out_buf.len, &out_len, &exc) != abi.JSBAY_OK or
                out_len != s.len)
            {
                self.err = error.LengthMismatch;
                return abi.JSBAY_OK;
            }
            checksum +%= out_len +% out_buf[0];
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbaySsoCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbaySsoCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

fn benchStringSso6B(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay-specific register SSO API" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);
    var ctx: JsbaySsoCtx = .{ .id = id };
    return try runPairedOrSingle(
        a,
        cfg,
        256,
        null,
        6,
        .{ .ctx = &ctx, .run_batch = JsbaySsoCtx.runBatch },
        null,
        "jsbay-specific register SSO API",
    );
}

const JsbayBufCopyCtx = struct {
    id: i32,
    input: []const u8,
    scratch: []u8,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayBufCopyCtx = @ptrCast(@alignCast(raw.?));
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var ab: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_array_buffer(scope, self.input.ptr, self.input.len, &ab) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            var out_len: usize = 0;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_copy_buffer_into(scope, ab, self.scratch.ptr, self.scratch.len, &out_len, &exc) != abi.JSBAY_OK or
                out_len != self.input.len)
            {
                self.err = error.LengthMismatch;
                return abi.JSBAY_OK;
            }
            checksum +%= out_len +% self.scratch[0];
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayBufCopyCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayBufCopyCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeBufCopyCtx = struct {
    eng: *native_backend.NativeContext,
    input: []const u8,
    scratch: []u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeBufCopyCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            checksum +%= try self.eng.arrayBufferCopyRoundtrip(self.input, self.scratch);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchArrayBufferCopy(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, payload_len: usize) !WorkloadOutcome {
    const input = try a.alloc(u8, payload_len);
    defer a.free(input);
    @memset(input, 0x3c);
    const scratch = try a.alloc(u8, payload_len);
    defer a.free(scratch);

    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var j_ctx: JsbayBufCopyCtx = .{ .id = id, .input = input, .scratch = scratch };
    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeBufCopyCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.?, .input = input, .scratch = scratch };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeBufCopyCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        16,
        null,
        payload_len,
        .{ .ctx = &j_ctx, .run_batch = JsbayBufCopyCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

fn benchBufCopy4K(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchArrayBufferCopy(a, cfg, nid, 4096);
}
fn benchBufCopy64K(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchArrayBufferCopy(a, cfg, nid, 65536);
}

const JsbayBufNoCopyCtx = struct {
    id: i32,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayBufNoCopyCtx = @ptrCast(@alignCast(raw.?));
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var ab: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_array_buffer_no_copy(scope, &g_nocopy_buf, g_nocopy_buf.len, jsbayNoopDealloc, null, &ab) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= ab;
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayBufNoCopyCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayBufNoCopyCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeBufNoCopyCtx = struct {
    eng: *native_backend.NativeContext,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeBufNoCopyCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            checksum +%= try self.eng.arrayBufferNoCopy(&g_nocopy_buf);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchBufNoCopy64K(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var j_ctx: JsbayBufNoCopyCtx = .{ .id = id };
    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeBufNoCopyCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.? };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeBufNoCopyCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        32,
        null,
        65536,
        .{ .ctx = &j_ctx, .run_batch = JsbayBufNoCopyCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

const JsbayJsonParseCtx = struct {
    id: i32,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayJsonParseCtx = @ptrCast(@alignCast(raw.?));
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_new_json(scope, c_abi.utf8(JSON_SMALL), &v, &exc) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= v;
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayJsonParseCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayJsonParseCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeJsonParseCtx = struct {
    eng: *native_backend.NativeContext,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeJsonParseCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            checksum +%= try self.eng.jsonParse(JSON_SMALL);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchJsonParseSmall(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var j_ctx: JsbayJsonParseCtx = .{ .id = id };
    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeJsonParseCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.? };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeJsonParseCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        32,
        null,
        JSON_SMALL.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayJsonParseCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

const JsbayJsonStringifyCtx = struct {
    id: i32,
    obj: abi.jsbay_value_t,
    scratch: []u8,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayJsonStringifyCtx = @ptrCast(@alignCast(raw.?));
        var obj_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.obj, &obj_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var checksum: u64 = 0;
        for (0..self.target_ops) |_| {
            var out_len: usize = 0;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            if (abi.jsbay_local_to_json_into(scope, obj_local, self.scratch.ptr, self.scratch.len, &out_len, &exc) != abi.JSBAY_OK) {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= out_len;
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayJsonStringifyCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayJsonStringifyCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeJsonStringifyCtx = struct {
    eng: *native_backend.NativeContext,
    obj: native_backend.NativeVal,
    scratch: []u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeJsonStringifyCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            checksum +%= try self.eng.jsonStringify(self.obj, self.scratch);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchJsonStringifySmall(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const obj = try jsbayCreateRetainedJson(id, JSON_SMALL);
    defer _ = abi.jsbay_value_release(obj);

    var scratch: [512]u8 = undefined;
    var j_ctx: JsbayJsonStringifyCtx = .{ .id = id, .obj = obj, .scratch = &scratch };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeJsonStringifyCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_obj: native_backend.NativeVal = undefined;
    var have_nat = false;
    defer if (have_nat and nat_eng != null) nat_eng.?.releaseProtectedVal(nat_obj);

    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        const e = &nat_eng.?;
        const eval_obj_src: [:0]const u8 = "(" ++ JSON_SMALL ++ ")";
        nat_obj = e.protectVal(try e.eval(eval_obj_src, "<json>"));
        have_nat = true;
        n_ctx = .{ .eng = e, .obj = nat_obj, .scratch = &scratch };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeJsonStringifyCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        32,
        null,
        JSON_SMALL.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayJsonStringifyCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

// ---------------------------------------------------------------------------
// 4. Eval, Bytecode & Persistent Cache
// ---------------------------------------------------------------------------

const JsbayEvalCtx = struct {
    id: i32,
    src: [:0]const u8,
    expected_num: f64,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayEvalCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        var last_v: abi.jsbay_value_t = 0;
        for (0..target_ops) |i| {
            const v = try jsbayEvalOk(self.id, self.src, "<eval>");
            checksum +%= v;
            if (i + 1 == target_ops) {
                last_v = v;
            } else {
                _ = abi.jsbay_value_release(v);
            }
        }
        if (last_v != 0) {
            defer _ = abi.jsbay_value_release(last_v);
            const Ctx = struct {
                v: abi.jsbay_value_t,
                num: f64 = 0,
                err: ?anyerror = null,
                fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
                    const s: *@This() = @ptrCast(@alignCast(raw.?));
                    var lv: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    if (abi.jsbay_local_import(scope, s.v, &lv) != abi.JSBAY_OK or
                        abi.jsbay_local_to_number(scope, lv, &s.num) != abi.JSBAY_OK)
                    {
                        s.err = error.JsBayCallFailed;
                    }
                    return abi.JSBAY_OK;
                }
            };
            var ctx: Ctx = .{ .v = last_v };
            try runInTurn(self.id, Ctx, &ctx);
            if (ctx.num != self.expected_num) return error.EvalResultMismatch;
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

const NativeEvalCtx = struct {
    eng: *native_backend.NativeContext,
    src: [:0]const u8,
    expected_num: f64,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeEvalCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |i| {
            const v = try self.eng.eval(self.src, "<eval>");
            checksum +%= self.eng.foldVal(v);
            if (i + 1 == target_ops) {
                defer self.eng.freeVal(v);
                const num = try self.eng.toNumber(v);
                if (num != self.expected_num) return error.EvalResultMismatch;
            } else {
                self.eng.freeVal(v);
            }
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchEvalScript(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, src: [:0]const u8, expected_num: f64) !WorkloadOutcome {
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var j_ctx: JsbayEvalCtx = .{ .id = id, .src = src, .expected_num = expected_num };
    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeEvalCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.?, .src = src, .expected_num = expected_num };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeEvalCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        16,
        null,
        src.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayEvalCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

fn benchEvalColdExpr(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchEvalScript(a, cfg, nid, "1+1", 2);
}
fn benchEvalComputeLoop(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    return benchEvalScript(a, cfg, nid, EVAL_COMPUTE_SCRIPT, 6048);
}

const JsbayBytecodeCompileCtx = struct {
    id: i32,
    src: [:0]const u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayBytecodeCompileCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            var bc: abi.jsbay_bytes_t = .{ .data = null, .len = 0 };
            var exc: abi.jsbay_value_t = 0;
            try jsbayCheckOk(abi.jsbay_engine_compile_bytecode(self.id, c_abi.utf8(self.src), c_abi.utf8("<bc>"), &bc, &exc), exc);
            checksum +%= bc.len;
            abi.jsbay_free_bytes(bc);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

const NativeBytecodeCompileCtx = struct {
    eng: *native_backend.NativeContext,
    src: [:0]const u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeBytecodeCompileCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            const bc = try self.eng.compileBytecode(self.src, "<bc>");
            checksum +%= bc.len;
            self.eng.allocator.free(bc);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchBytecodeCompile(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (!hasCapability(abi.JSBAY_CAP_EXPLICIT_BYTECODE)) {
        return unsupportedOutcome(cfg, "backend lacks JSBAY_CAP_EXPLICIT_BYTECODE", true);
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var j_ctx: JsbayBytecodeCompileCtx = .{ .id = id, .src = BYTECODE_SCRIPT };
    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeBytecodeCompileCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.is_qjs_family and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        n_ctx = .{ .eng = &nat_eng.?, .src = BYTECODE_SCRIPT };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeBytecodeCompileCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        8,
        null,
        BYTECODE_SCRIPT.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayBytecodeCompileCtx.runBatch },
        nat_runner,
        "native bytecode compile unsupported",
    );
}

const JsbayBytecodeRunCtx = struct {
    id: i32,
    bc: []const u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayBytecodeRunCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        var last_v: abi.jsbay_value_t = 0;
        for (0..target_ops) |i| {
            var val: abi.jsbay_value_t = 0;
            var exc: abi.jsbay_value_t = 0;
            try jsbayCheckOk(abi.jsbay_engine_run_bytecode(self.id, self.bc.ptr, self.bc.len, &val, &exc), exc);
            checksum +%= val;
            if (i + 1 == target_ops) {
                last_v = val;
            } else {
                _ = abi.jsbay_value_release(val);
            }
        }
        if (last_v != 0) {
            defer _ = abi.jsbay_value_release(last_v);
            const Ctx = struct {
                v: abi.jsbay_value_t,
                num: f64 = 0,
                err: ?anyerror = null,
                fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
                    const s: *@This() = @ptrCast(@alignCast(raw.?));
                    var lv: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    if (abi.jsbay_local_import(scope, s.v, &lv) != abi.JSBAY_OK or
                        abi.jsbay_local_to_number(scope, lv, &s.num) != abi.JSBAY_OK)
                    {
                        s.err = error.JsBayCallFailed;
                    }
                    return abi.JSBAY_OK;
                }
            };
            var ctx: Ctx = .{ .v = last_v };
            try runInTurn(self.id, Ctx, &ctx);
            if (ctx.num != 232) return error.BytecodeResultMismatch;
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

const NativeBytecodeRunCtx = struct {
    eng: *native_backend.NativeContext,
    bc: []const u8,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeBytecodeRunCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            checksum +%= try self.eng.runBytecode(self.bc);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchBytecodeRun(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (!hasCapability(abi.JSBAY_CAP_EXPLICIT_BYTECODE)) {
        return unsupportedOutcome(cfg, "backend lacks JSBAY_CAP_EXPLICIT_BYTECODE", true);
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var bc: abi.jsbay_bytes_t = .{ .data = null, .len = 0 };
    var exc: abi.jsbay_value_t = 0;
    try jsbayCheckOk(abi.jsbay_engine_compile_bytecode(id, c_abi.utf8(BYTECODE_SCRIPT), c_abi.utf8("<bc>"), &bc, &exc), exc);
    defer abi.jsbay_free_bytes(bc);

    var j_ctx: JsbayBytecodeRunCtx = .{ .id = id, .bc = c_abi.bytesToSlice(bc) };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var nat_bc: ?[]u8 = null;
    defer if (nat_bc) |b| a.free(b);
    var n_ctx: NativeBytecodeRunCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    if (native_backend.is_qjs_family and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        nat_bc = try nat_eng.?.compileBytecode(BYTECODE_SCRIPT, "<bc>");
        n_ctx = .{ .eng = &nat_eng.?, .bc = nat_bc.? };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeBytecodeRunCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        8,
        null,
        bc.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayBytecodeRunCtx.runBatch },
        nat_runner,
        "native bytecode run unsupported",
    );
}

const CacheEvalCtx = struct {
    allocator: std.mem.Allocator,
    next_id: *i32,
    script: [:0]const u8,
    base_dir: []const u8,
    expect_hit: bool,
    miss_seq: usize = 0,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *CacheEvalCtx = @ptrCast(@alignCast(raw_ctx));
        const bench_io = std.Io.Threaded.global_single_threaded.io();
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            const sub_dir = if (self.expect_hit)
                try std.fmt.allocPrint(self.allocator, "{s}/hit", .{self.base_dir})
            else blk: {
                self.miss_seq += 1;
                const d = try std.fmt.allocPrint(self.allocator, "{s}/miss-{d}", .{ self.base_dir, self.miss_seq });
                try std.Io.Dir.cwd().createDirPath(bench_io, d);
                break :blk d;
            };
            defer self.allocator.free(sub_dir);
            defer if (!self.expect_hit) {
                std.Io.Dir.cwd().deleteTree(bench_io, sub_dir) catch {};
            };

            const id = allocId(self.next_id);
            if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
            defer abi.jsbay_engine_destroy(id);

            var hit = false;
            var opts: abi.jsbay_engine_evaluate_options_t = .{
                .struct_size = @sizeOf(abi.jsbay_engine_evaluate_options_t),
                .cache_dir = c_abi.utf8(sub_dir),
                .cache_version = c_abi.utf8("bench-v1"),
                .out_cache_hit = &hit,
            };
            var val: abi.jsbay_value_t = 0;
            var exc: abi.jsbay_value_t = 0;
            try jsbayCheckOk(abi.jsbay_engine_evaluate(id, c_abi.utf8(self.script), c_abi.utf8("cached.js"), &opts, &val, &exc), exc);
            defer _ = abi.jsbay_value_release(val);
            if (hit != self.expect_hit) return error.CacheHitMismatch;
            checksum +%= val;
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchEvalCache(
    a: std.mem.Allocator,
    cfg: harness.BenchConfig,
    nid: *i32,
    scratch_dir: []const u8,
    expect_hit: bool,
) !WorkloadOutcome {
    if (!hasCapability(abi.JSBAY_CAP_PERSISTENT_BYTECODE_CACHE)) {
        return unsupportedOutcome(cfg, "backend lacks JSBAY_CAP_PERSISTENT_BYTECODE_CACHE", false);
    }
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay persistent cache API" } };
    }

    const script = try buildLargeScript(a, 500);
    defer a.free(script);
    const bench_io = std.Io.Threaded.global_single_threaded.io();
    const hit_dir = try std.fmt.allocPrint(a, "{s}/hit", .{scratch_dir});
    defer a.free(hit_dir);
    try std.Io.Dir.cwd().createDirPath(bench_io, hit_dir);

    if (expect_hit) {
        const warm_id = allocId(nid);
        if (!abi.jsbay_engine_create(warm_id, null, null)) return error.EngineCreateFailed;
        defer abi.jsbay_engine_destroy(warm_id);
        var hit = false;
        var opts: abi.jsbay_engine_evaluate_options_t = .{
            .struct_size = @sizeOf(abi.jsbay_engine_evaluate_options_t),
            .cache_dir = c_abi.utf8(hit_dir),
            .cache_version = c_abi.utf8("bench-v1"),
            .out_cache_hit = &hit,
        };
        var val: abi.jsbay_value_t = 0;
        var exc: abi.jsbay_value_t = 0;
        try jsbayCheckOk(abi.jsbay_engine_evaluate(warm_id, c_abi.utf8(script), c_abi.utf8("cached.js"), &opts, &val, &exc), exc);
        _ = abi.jsbay_value_release(val);
    }

    var ctx: CacheEvalCtx = .{
        .allocator = a,
        .next_id = nid,
        .script = script,
        .base_dir = scratch_dir,
        .expect_hit = expect_hit,
    };
    const fast_cfg: harness.BenchConfig = .{
        .mode = cfg.mode,
        .quick = cfg.quick,
        .samples = if (cfg.quick) @min(cfg.samples, 5) else @min(cfg.samples, 9),
        .warmup_ns = 1_000_000,
        .target_sample_ns = 5_000_000,
        .min_warmup_iters = 1,
        .max_batch_ops = 8,
    };

    return try runPairedOrSingle(
        a,
        fast_cfg,
        1,
        8,
        script.len,
        .{ .ctx = &ctx, .run_batch = CacheEvalCtx.runBatch },
        null,
        "jsbay persistent cache API",
    );
}

fn benchEvalCacheMiss(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, dir: []const u8) !WorkloadOutcome {
    return benchEvalCache(a, cfg, nid, dir, false);
}
fn benchEvalCacheHit(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, dir: []const u8) !WorkloadOutcome {
    return benchEvalCache(a, cfg, nid, dir, true);
}

// ---------------------------------------------------------------------------
// 5. Async & Microtasks
// ---------------------------------------------------------------------------

const JsbayPromiseCreateSettleCtx = struct {
    id: i32,
    val: abi.jsbay_value_t,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayPromiseCreateSettleCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            var req_id: u64 = 0;
            var p: abi.jsbay_value_t = 0;
            var exc: abi.jsbay_value_t = 0;
            try jsbayCheckOk(abi.jsbay_promise_create(self.id, &req_id, &p, &exc), exc);
            defer _ = abi.jsbay_value_release(p);
            try jsbayCheckOk(abi.jsbay_promise_settle(req_id, abi.JSBAY_OK, self.val), 0);
            checksum +%= req_id;
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchPromiseCreateSettle(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay async request API" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const v = try jsbayEvalOk(id, "1", "<one>");
    defer _ = abi.jsbay_value_release(v);

    var j_ctx: JsbayPromiseCreateSettleCtx = .{ .id = id, .val = v };
    return try runPairedOrSingle(
        a,
        cfg,
        32,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayPromiseCreateSettleCtx.runBatch },
        null,
        "jsbay async request API",
    );
}

const JsbayPromiseThenDrainCtx = struct {
    id: i32,
    attach_fn: abi.jsbay_value_t,
    val_one: abi.jsbay_value_t,
    executed_ops: u64 = 0,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayPromiseThenDrainCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            var req_id: u64 = 0;
            var p: abi.jsbay_value_t = 0;
            var exc: abi.jsbay_value_t = 0;
            try jsbayCheckOk(abi.jsbay_promise_create(self.id, &req_id, &p, &exc), exc);
            defer _ = abi.jsbay_value_release(p);

            const AttachCtx = struct {
                attach_fn: abi.jsbay_value_t,
                p: abi.jsbay_value_t,
                err: ?anyerror = null,
                fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
                    const s: *@This() = @ptrCast(@alignCast(raw.?));
                    var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    var p_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    var ret: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    var l_exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
                    if (abi.jsbay_local_import(scope, s.attach_fn, &fn_local) != abi.JSBAY_OK or
                        abi.jsbay_local_import(scope, s.p, &p_local) != abi.JSBAY_OK or
                        abi.jsbay_local_call_1(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, p_local, &ret, &l_exc) != abi.JSBAY_OK)
                    {
                        s.err = error.JsBayCallFailed;
                    }
                    return abi.JSBAY_OK;
                }
            };
            var a_ctx: AttachCtx = .{ .attach_fn = self.attach_fn, .p = p };
            try runInTurn(self.id, AttachCtx, &a_ctx);

            try jsbayCheckOk(abi.jsbay_promise_settle(req_id, abi.JSBAY_OK, self.val_one), 0);
            checksum +%= req_id;
        }
        self.executed_ops += target_ops;
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchPromiseThenDrain(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay async settle drain API" } };
    }
    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    const attach_fn = try jsbayEvalOk(
        id,
        "globalThis.__then_cnt = 0; globalThis.__attach = function(p){ return p.then(function(v){ __then_cnt += v; }); }; globalThis.__attach",
        "<promise_setup>",
    );
    defer _ = abi.jsbay_value_release(attach_fn);
    const val_one = try jsbayEvalOk(id, "1", "<one>");
    defer _ = abi.jsbay_value_release(val_one);

    var j_ctx: JsbayPromiseThenDrainCtx = .{
        .id = id,
        .attach_fn = attach_fn,
        .val_one = val_one,
    };
    const out = try runPairedOrSingle(
        a,
        cfg,
        16,
        null,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayPromiseThenDrainCtx.runBatch },
        null,
        "jsbay async settle drain API",
    );

    if (out.jsbay) |jr| {
        if (jr.supported) {
            const cnt = try jsbayEvalToNumber(id, "__then_cnt", "<verify>");
            if (@as(u64, @intFromFloat(cnt)) != j_ctx.executed_ops) return error.MicrotaskDrainMismatch;
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// 6. Lifecycle & Memory / GC
// ---------------------------------------------------------------------------

const JsbayLifecycleCtx = struct {
    next_id: *i32,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayLifecycleCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            const id = allocId(self.next_id);
            if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
            defer abi.jsbay_engine_destroy(id);
            const v = try jsbayEvalOk(id, "1", "<life>");
            checksum +%= v;
            _ = abi.jsbay_value_release(v);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

const NativeLifecycleCtx = struct {
    allocator: std.mem.Allocator,
    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeLifecycleCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            var eng = try native_backend.NativeContext.init(self.allocator);
            defer eng.deinit();
            const v = try eng.eval("1", "<life>");
            checksum +%= eng.foldVal(v);
            eng.freeVal(v);
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchEngineLifecycle(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    var j_ctx: JsbayLifecycleCtx = .{ .next_id = nid };
    var n_ctx: NativeLifecycleCtx = .{ .allocator = a };
    const nat_runner: ?harness.RunnerVTable = if (native_backend.native_supported and cfg.mode != .jsbay)
        .{ .ctx = &n_ctx, .run_batch = NativeLifecycleCtx.runBatch }
    else
        null;

    const life_cfg: harness.BenchConfig = .{
        .mode = cfg.mode,
        .quick = cfg.quick,
        .samples = if (cfg.quick) @min(cfg.samples, 5) else cfg.samples,
        .warmup_ns = 3_000_000,
        .target_sample_ns = 8_000_000,
        .min_warmup_iters = 4,
        .max_batch_ops = 64,
    };

    return try runPairedOrSingle(
        a,
        life_cfg,
        4,
        64,
        0,
        .{ .ctx = &j_ctx, .run_batch = JsbayLifecycleCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

const JsbayGcCtx = struct {
    id: i32,
    bytes_per_live_obj: f64,

    fn readExtra(raw_ctx: *anyopaque) ?f64 {
        const self: *JsbayGcCtx = @ptrCast(@alignCast(raw_ctx));
        return self.bytes_per_live_obj;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayGcCtx = @ptrCast(@alignCast(raw_ctx));
        var checksum: u64 = 0;
        for (0..target_ops) |_| {
            if (!abi.jsbay_engine_run_gc(self.id)) return error.GcFailed;
            checksum +%= 1;
        }
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchMemoryGc(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    if (!hasCapability(abi.JSBAY_CAP_HEAP_USAGE_SNAPSHOT)) {
        return unsupportedOutcome(cfg, "backend lacks JSBAY_CAP_HEAP_USAGE_SNAPSHOT", false);
    }
    if (cfg.mode == .native) {
        return .{ .native = .{ .path = .native, .supported = false, .unsupported_reason = "jsbay memory snapshot API" } };
    }

    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    _ = abi.jsbay_engine_run_gc(id);
    var before: abi.jsbay_memory_usage_t = std.mem.zeroes(abi.jsbay_memory_usage_t);
    before.struct_size = @sizeOf(abi.jsbay_memory_usage_t);
    if (!abi.jsbay_engine_get_memory_usage(id, &before)) return error.MemoryUsageFailed;

    const live_count: usize = 2000;
    _ = abi.jsbay_value_release(try jsbayEvalOk(
        id,
        "globalThis.__pool = []; for(let i=0;i<2000;i++) __pool.push({id:i,tag:'v'+i}); 0",
        "<mem_alloc>",
    ));
    var live: abi.jsbay_memory_usage_t = std.mem.zeroes(abi.jsbay_memory_usage_t);
    live.struct_size = @sizeOf(abi.jsbay_memory_usage_t);
    if (!abi.jsbay_engine_get_memory_usage(id, &live)) return error.MemoryUsageFailed;

    const live_delta: f64 = if (live.memory_used_size > before.memory_used_size)
        @floatFromInt(live.memory_used_size - before.memory_used_size)
    else
        0;
    const per_obj = live_delta / @as(f64, @floatFromInt(live_count));

    _ = abi.jsbay_value_release(try jsbayEvalOk(id, "globalThis.__pool = null; 0", "<mem_drop>"));

    var ctx: JsbayGcCtx = .{ .id = id, .bytes_per_live_obj = per_obj };
    return try runPairedOrSingle(
        a,
        cfg,
        4,
        64,
        0,
        .{
            .ctx = &ctx,
            .run_batch = JsbayGcCtx.runBatch,
            .extra_metric_name = "bytes_per_live_obj",
            .read_extra_metric = JsbayGcCtx.readExtra,
        },
        null,
        "jsbay memory snapshot API",
    );
}

const JsbayMixedChurnCtx = struct {
    id: i32,
    cb_fn: abi.jsbay_value_t,
    payload: [:0]const u8,
    scratch: []u8,
    target_ops: usize = 0,
    checksum: u64 = 0,
    err: ?anyerror = null,

    fn turnBody(scope: abi.jsbay_scope_t, raw: ?*anyopaque) callconv(.c) abi.jsbay_status_t {
        const self: *JsbayMixedChurnCtx = @ptrCast(@alignCast(raw.?));
        var fn_local: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
        if (abi.jsbay_local_import(scope, self.cb_fn, &fn_local) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        var mark: abi.jsbay_scope_mark_t = 0;
        if (abi.jsbay_scope_mark(scope, &mark) != abi.JSBAY_OK) {
            self.err = error.JsBayCallFailed;
            return abi.JSBAY_OK;
        }
        const k_id = c_abi.utf8("id");
        const k_tag = c_abi.utf8("tag");
        const one_v = abi.JSBAY_LOCAL_I32(1);
        var checksum: u64 = 0;
        for (0..self.target_ops) |i| {
            var obj: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var str_v: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var got_str: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var call_ret: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            var exc: abi.jsbay_local_t = abi.JSBAY_LOCAL_EMPTY;
            const num_v = abi.JSBAY_LOCAL_I32(@intCast(i % 1_000_000));
            var out_len: usize = 0;
            if (abi.jsbay_local_new_object(scope, &obj) != abi.JSBAY_OK or
                abi.jsbay_local_new_string(scope, c_abi.utf8(self.payload), &str_v) != abi.JSBAY_OK or
                abi.jsbay_local_set(scope, obj, k_id, num_v, &exc) != abi.JSBAY_OK or
                abi.jsbay_local_set(scope, obj, k_tag, str_v, &exc) != abi.JSBAY_OK or
                abi.jsbay_local_get(scope, obj, k_tag, &got_str, &exc) != abi.JSBAY_OK or
                abi.jsbay_local_to_utf8_into(scope, got_str, self.scratch.ptr, self.scratch.len, &out_len, &exc) != abi.JSBAY_OK or
                abi.jsbay_local_call_2(scope, fn_local, abi.JSBAY_LOCAL_UNDEFINED, num_v, one_v, &call_ret, &exc) != abi.JSBAY_OK)
            {
                self.err = error.JsBayCallFailed;
                return abi.JSBAY_OK;
            }
            checksum +%= out_len +% call_ret;
            _ = abi.jsbay_scope_rewind(scope, mark);
        }
        self.checksum = checksum;
        return abi.JSBAY_OK;
    }

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *JsbayMixedChurnCtx = @ptrCast(@alignCast(raw_ctx));
        self.target_ops = target_ops;
        try runInTurn(self.id, JsbayMixedChurnCtx, self);
        return .{ .ops_completed = target_ops, .checksum = self.checksum };
    }
};

const NativeMixedChurnCtx = struct {
    eng: *native_backend.NativeContext,
    cb_fn: native_backend.NativeVal,
    payload: [:0]const u8,
    scratch: []u8,

    fn runBatch(raw_ctx: *anyopaque, target_ops: usize) !harness.BatchOutcome {
        const self: *NativeMixedChurnCtx = @ptrCast(@alignCast(raw_ctx));
        const checksum = try self.eng.mixedChurnBatchNative(self.cb_fn, self.payload, self.scratch, target_ops);
        return .{ .ops_completed = target_ops, .checksum = checksum };
    }
};

fn benchMixedBridgeChurn(a: std.mem.Allocator, cfg: harness.BenchConfig, nid: *i32, _: []const u8) !WorkloadOutcome {
    const payload = try allocPayload(a, 256, 'm');
    defer a.free(payload);
    var scratch: [512]u8 = undefined;

    const id = allocId(nid);
    if (!abi.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
    defer abi.jsbay_engine_destroy(id);

    var fn_add: abi.jsbay_value_t = 0;
    var exc: abi.jsbay_value_t = 0;
    try jsbayCheckOk(abi.jsbay_engine_bind_local(id, c_abi.utf8("hostAdd"), jsbayHostAdd, null, null, &fn_add, &exc), exc);
    defer _ = abi.jsbay_value_release(fn_add);

    var j_ctx: JsbayMixedChurnCtx = .{ .id = id, .cb_fn = fn_add, .payload = payload, .scratch = &scratch };

    var nat_eng: ?native_backend.NativeContext = null;
    defer if (nat_eng) |*e| e.deinit();
    var n_ctx: NativeMixedChurnCtx = undefined;
    var nat_runner: ?harness.RunnerVTable = null;
    var nat_cb: native_backend.NativeVal = undefined;
    var have_nat_cb = false;
    defer if (have_nat_cb and nat_eng != null) nat_eng.?.releaseProtectedVal(nat_cb);

    if (native_backend.native_supported and cfg.mode != .jsbay) {
        nat_eng = try native_backend.NativeContext.init(a);
        const e = &nat_eng.?;
        try e.bindNoopAndAdd();
        nat_cb = e.protectVal(try e.getGlobalProperty("hostAdd"));
        have_nat_cb = true;
        n_ctx = .{ .eng = e, .cb_fn = nat_cb, .payload = payload, .scratch = &scratch };
        nat_runner = .{ .ctx = &n_ctx, .run_batch = NativeMixedChurnCtx.runBatch };
    }

    return try runPairedOrSingle(
        a,
        cfg,
        8,
        null,
        payload.len,
        .{ .ctx = &j_ctx, .run_batch = JsbayMixedChurnCtx.runBatch },
        nat_runner,
        "native baseline unsupported",
    );
}

// ---------------------------------------------------------------------------
// Registry
// ---------------------------------------------------------------------------

pub const registry = [_]WorkloadSpec{
    // Calls & Cross-Boundary Dispatch
    .{ .name = "call_js_0", .category = "calls", .supports_native = true, .run = benchCallJs0 },
    .{ .name = "call_js_0_norewind", .category = "calls", .supports_native = true, .run = benchCallJs0NoRewind },
    .{ .name = "call_js_0_sloppy", .category = "calls", .supports_native = true, .run = benchCallJs0Sloppy },
    .{ .name = "call_js_1", .category = "calls", .supports_native = true, .run = benchCallJs1 },
    .{ .name = "call_js_1_sloppy", .category = "calls", .supports_native = true, .run = benchCallJs1Sloppy },
    .{ .name = "call_js_4", .category = "calls", .supports_native = true, .run = benchCallJs4 },
    .{ .name = "call_js_4_sloppy", .category = "calls", .supports_native = true, .run = benchCallJs4Sloppy },
    .{ .name = "call_js_generic_1", .category = "calls", .supports_native = false, .run = benchCallJsGeneric1 },
    .{ .name = "call_js_1_scoped", .category = "calls", .supports_native = false, .run = benchCallJs1Scoped },
    .{ .name = "call_many_f64", .category = "calls", .supports_native = false, .run = benchCallManyF64 },
    .{ .name = "callback_host_noop", .category = "calls", .supports_native = true, .run = benchHostNoop },
    .{ .name = "callback_host_add", .category = "calls", .supports_native = true, .run = benchHostAdd },
    .{ .name = "callback_host_add_inline", .category = "calls", .supports_native = true, .run = benchHostAddInline },
    .{ .name = "callback_host_add_f64", .category = "calls", .supports_native = true, .run = benchHostAddF64 },
    .{ .name = "callback_host_varargs", .category = "calls", .supports_native = true, .run = benchHostVarargs },
    .{ .name = "callback_host_json", .category = "calls", .supports_native = true, .run = benchHostJson },

    // Objects & Properties
    .{ .name = "object_create_release", .category = "objects", .supports_native = true, .run = benchObjectCreate },
    .{ .name = "property_get_hit", .category = "objects", .supports_native = true, .run = benchPropGetHit },
    .{ .name = "property_get_hit_norewind", .category = "objects", .supports_native = true, .run = benchPropGetHitNoRewind },
    .{ .name = "property_get_hit_scoped", .category = "objects", .supports_native = false, .run = benchPropGetHitScoped },
    .{ .name = "property_get_hit_key_paired", .category = "objects", .supports_native = true, .run = benchPropGetHitKeyPaired },
    .{ .name = "property_get_miss", .category = "objects", .supports_native = true, .run = benchPropGetMiss },
    .{ .name = "property_set_overwrite", .category = "objects", .supports_native = true, .run = benchPropSetOverwrite },
    .{ .name = "property_set_overwrite_key_paired", .category = "objects", .supports_native = true, .run = benchPropSetOverwriteKeyPaired },
    .{ .name = "property_set_new", .category = "objects", .supports_native = false, .run = benchPropSetNew },
    .{ .name = "record_call_f64", .category = "objects", .supports_native = false, .run = benchRecordCallF64 },
    .{ .name = "exec_batch_record", .category = "objects", .supports_native = false, .run = benchExecBatchRecord },
    .{ .name = "exec_plan_record_f64", .category = "objects", .supports_native = false, .run = benchExecPlanRecordF64 },
    .{ .name = "exec_plan_many_f64", .category = "objects", .supports_native = false, .run = benchExecPlanManyF64 },

    // Values, Handles, Strings & Buffers
    .{ .name = "handle_retain_release", .category = "values", .supports_native = true, .run = benchHandleRetainRelease },
    .{ .name = "handle_retain_release_8191", .category = "values", .supports_native = true, .run = benchHandleRetainRelease8191 },
    .{ .name = "handle_retain_release_8192", .category = "values", .supports_native = true, .run = benchHandleRetainRelease8192 },
    .{ .name = "handle_retain_release_high_id", .category = "values", .supports_native = true, .run = benchHandleRetainReleaseHighId },
    .{ .name = "string_roundtrip_16b", .category = "values", .payload_bytes = 16, .supports_native = true, .run = benchStr16B },
    .{ .name = "string_roundtrip_16k", .category = "values", .payload_bytes = 16384, .supports_native = true, .run = benchStr16K },
    .{ .name = "string_sso_6b", .category = "values", .payload_bytes = 6, .supports_native = false, .run = benchStringSso6B },
    .{ .name = "arraybuffer_copy_4k", .category = "values", .payload_bytes = 4096, .supports_native = true, .run = benchBufCopy4K },
    .{ .name = "arraybuffer_copy_64k", .category = "values", .payload_bytes = 65536, .supports_native = true, .run = benchBufCopy64K },
    .{ .name = "arraybuffer_nocopy_64k", .category = "values", .payload_bytes = 65536, .supports_native = true, .run = benchBufNoCopy64K },
    .{ .name = "json_parse_small", .category = "values", .payload_bytes = JSON_SMALL.len, .supports_native = true, .run = benchJsonParseSmall },
    .{ .name = "json_stringify_small", .category = "values", .payload_bytes = JSON_SMALL.len, .supports_native = true, .run = benchJsonStringifySmall },

    // Eval, Bytecode & Persistent Cache
    .{ .name = "eval_cold_expr", .category = "eval", .payload_bytes = 3, .supports_native = true, .run = benchEvalColdExpr },
    .{ .name = "eval_compute_loop", .category = "eval", .payload_bytes = EVAL_COMPUTE_SCRIPT.len, .supports_native = true, .run = benchEvalComputeLoop },
    .{ .name = "bytecode_compile", .category = "eval", .payload_bytes = BYTECODE_SCRIPT.len, .supports_native = build_options.backend != .jsc, .run = benchBytecodeCompile },
    .{ .name = "bytecode_run", .category = "eval", .payload_bytes = BYTECODE_SCRIPT.len, .supports_native = build_options.backend != .jsc, .run = benchBytecodeRun },
    .{ .name = "eval_cache_miss", .category = "eval", .supports_native = false, .run = benchEvalCacheMiss },
    .{ .name = "eval_cache_hit", .category = "eval", .supports_native = false, .run = benchEvalCacheHit },

    // Async & Microtasks
    .{ .name = "promise_create_settle", .category = "async", .supports_native = false, .run = benchPromiseCreateSettle },
    .{ .name = "promise_then_drain", .category = "async", .supports_native = false, .run = benchPromiseThenDrain },

    // Lifecycle & Memory / GC
    .{ .name = "engine_lifecycle", .category = "lifecycle", .supports_native = true, .run = benchEngineLifecycle },
    .{ .name = "memory_footprint_gc", .category = "lifecycle", .supports_native = false, .run = benchMemoryGc },
    .{ .name = "mixed_bridge_churn", .category = "lifecycle", .payload_bytes = 256, .supports_native = true, .run = benchMixedBridgeChurn },
};
