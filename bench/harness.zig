//! Statistical benchmark harness with monotonic timing, calibration, multi-sample percentiles, and paired overhead reporting.

const std = @import("std");
const comma_format = @import("comma_format.zig");

pub const Error = error{
    EmptySamples,
    InvalidConfig,
    WorkloadFailed,
    OutOfMemory,
};

pub const RunMode = enum {
    all,
    compare,
    jsbay,
    native,

    pub fn asStr(self: RunMode) []const u8 {
        return switch (self) {
            .all => "all",
            .compare => "compare",
            .jsbay => "jsbay",
            .native => "native",
        };
    }
};

pub const PathKind = enum {
    jsbay,
    native,

    pub fn asStr(self: PathKind) []const u8 {
        return switch (self) {
            .jsbay => "jsbay",
            .native => "native",
        };
    }
};

pub const BenchConfig = struct {
    mode: RunMode = .all,
    quick: bool = false,
    samples: usize = 15,
    warmup_ns: u64 = 15_000_000,
    target_sample_ns: u64 = 12_000_000,
    min_warmup_iters: usize = 256,
    max_batch_ops: usize = 1_000_000,

    pub fn forQuick() BenchConfig {
        return .{
            .quick = true,
            .samples = 7,
            .warmup_ns = 3_000_000,
            .target_sample_ns = 3_000_000,
            .min_warmup_iters = 64,
            .max_batch_ops = 250_000,
        };
    }
};

pub const Stats = struct {
    sample_count: usize,
    batch_ops: usize,
    total_ops: u64,
    total_ns: u64,
    min_ns: f64,
    p50_ns: f64,
    p95_ns: f64,
    p99_ns: ?f64,
    mean_ns: f64,
    max_ns: f64,
    mad_ns: f64,
    iqr_ns: f64,
    ops_per_sec: f64,
    mib_per_sec: ?f64,
};

pub const SampleRecord = struct {
    elapsed_ns: u64,
    ops: usize,
    ns_per_op: f64,
};

pub const PathResult = struct {
    path: PathKind,
    supported: bool,
    unsupported_reason: []const u8 = "",
    stats: ?Stats = null,
    samples: []SampleRecord = &.{},
    extra_metric_name: []const u8 = "",
    extra_metric_value: ?f64 = null,
};

pub const BatchOutcome = struct {
    ops_completed: usize,
    checksum: u64,
};

pub const RunnerVTable = struct {
    ctx: *anyopaque,
    run_batch: *const fn (ctx: *anyopaque, target_ops: usize) anyerror!BatchOutcome,
    extra_metric_name: []const u8 = "",
    read_extra_metric: ?*const fn (ctx: *anyopaque) ?f64 = null,
};

pub fn nowNs() u64 {
    const bench_io = std.Io.Threaded.global_single_threaded.io();
    const ts = std.Io.Clock.Timestamp.now(bench_io, .awake);
    return @intCast(ts.raw.nanoseconds);
}

pub fn computeStats(allocator: std.mem.Allocator, records: []const SampleRecord, payload_bytes: usize) Error!Stats {
    if (records.len == 0) return error.EmptySamples;

    const sorted = try allocator.alloc(f64, records.len);
    defer allocator.free(sorted);
    const dev = try allocator.alloc(f64, records.len);
    defer allocator.free(dev);

    var total_ops: u64 = 0;
    var total_ns: u64 = 0;
    var sum_ns_per_op: f64 = 0;
    var batch_ops: usize = records[0].ops;
    for (records, 0..) |rec, idx| {
        sorted[idx] = rec.ns_per_op;
        total_ops += rec.ops;
        total_ns += rec.elapsed_ns;
        sum_ns_per_op += rec.ns_per_op;
        if (rec.ops > batch_ops) batch_ops = rec.ops;
    }

    std.mem.sort(f64, sorted, {}, struct {
        fn less(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.less);

    const p50 = quantileSorted(sorted, 0.50);
    const p25 = quantileSorted(sorted, 0.25);
    const p75 = quantileSorted(sorted, 0.75);
    const p95 = quantileSorted(sorted, 0.95);
    const p99: ?f64 = if (sorted.len >= 20) quantileSorted(sorted, 0.99) else null;

    for (sorted, 0..) |val, idx| {
        dev[idx] = @abs(val - p50);
    }
    std.mem.sort(f64, dev, {}, struct {
        fn less(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.less);
    const mad = quantileSorted(dev, 0.50);

    const ops_per_sec = if (p50 > 0) 1_000_000_000.0 / p50 else 0;
    const mib_per_sec: ?f64 = if (payload_bytes > 0 and p50 > 0)
        (@as(f64, @floatFromInt(payload_bytes)) * 1_000_000_000.0) / (p50 * 1024.0 * 1024.0)
    else
        null;

    return .{
        .sample_count = records.len,
        .batch_ops = batch_ops,
        .total_ops = total_ops,
        .total_ns = total_ns,
        .min_ns = sorted[0],
        .p50_ns = p50,
        .p95_ns = p95,
        .p99_ns = p99,
        .mean_ns = sum_ns_per_op / @as(f64, @floatFromInt(records.len)),
        .max_ns = sorted[sorted.len - 1],
        .mad_ns = mad,
        .iqr_ns = p75 - p25,
        .ops_per_sec = ops_per_sec,
        .mib_per_sec = mib_per_sec,
    };
}

pub fn quantileSorted(sorted: []const f64, q: f64) f64 {
    if (sorted.len == 0) return 0;
    if (sorted.len == 1) return sorted[0];
    const clamped = if (q < 0) 0 else if (q > 1) 1 else q;
    const pos = clamped * @as(f64, @floatFromInt(sorted.len - 1));
    const lo: usize = @intFromFloat(@floor(pos));
    const hi: usize = @intFromFloat(@ceil(pos));
    if (lo == hi) return sorted[lo];
    const frac = pos - @as(f64, @floatFromInt(lo));
    return sorted[lo] + (sorted[hi] - sorted[lo]) * frac;
}

/// Calibrates batch operation count so each sample runs near `cfg.target_sample_ns` after sufficient warmup.
pub fn warmupAndCalibrate(
    runner: RunnerVTable,
    cfg: BenchConfig,
    min_batch: usize,
    max_batch_override: ?usize,
) !usize {
    const cap = if (max_batch_override) |m| @min(m, cfg.max_batch_ops) else cfg.max_batch_ops;
    const floor_batch = @max(@as(usize, 1), @min(min_batch, cap));

    var warmup_ops: usize = 0;
    const warm_start = nowNs();
    var step: usize = @max(@as(usize, 1), @min(cfg.min_warmup_iters, cap));
    while (true) {
        const out = try runner.run_batch(runner.ctx, step);
        std.mem.doNotOptimizeAway(out.checksum);
        warmup_ops += out.ops_completed;
        const elapsed = nowNs() - warm_start;
        if (warmup_ops >= cfg.min_warmup_iters and elapsed >= cfg.warmup_ns) break;
        if (warmup_ops >= cap and elapsed >= cfg.warmup_ns / 2) break;
        if (step < cap and elapsed < cfg.warmup_ns / 4) {
            step = @min(cap, step * 2);
        }
    }

    var probe: usize = floor_batch;
    while (true) {
        const t0 = nowNs();
        const out = try runner.run_batch(runner.ctx, probe);
        const t1 = nowNs();
        std.mem.doNotOptimizeAway(out.checksum);
        const dt = if (t1 > t0) t1 - t0 else 1;
        const actual = @max(@as(usize, 1), out.ops_completed);

        if (dt >= cfg.target_sample_ns / 3 or probe >= cap) {
            const ns_per_op = @as(f64, @floatFromInt(dt)) / @as(f64, @floatFromInt(actual));
            const est: usize = if (ns_per_op > 0)
                @intFromFloat(@as(f64, @floatFromInt(cfg.target_sample_ns)) / ns_per_op)
            else
                cap;
            return @max(floor_batch, @min(cap, est));
        }

        const next_probe = probe * 4;
        if (next_probe <= probe or next_probe > cap) {
            probe = cap;
        } else {
            probe = next_probe;
        }
    }
}

pub fn measureSingle(
    allocator: std.mem.Allocator,
    runner: RunnerVTable,
    cfg: BenchConfig,
    min_batch: usize,
    max_batch_override: ?usize,
    payload_bytes: usize,
) !PathResult {
    if (cfg.samples == 0) return error.InvalidConfig;
    const batch_ops = try warmupAndCalibrate(runner, cfg, min_batch, max_batch_override);
    const records = try allocator.alloc(SampleRecord, cfg.samples);
    errdefer allocator.free(records);

    for (0..cfg.samples) |idx| {
        const t0 = nowNs();
        const out = try runner.run_batch(runner.ctx, batch_ops);
        const t1 = nowNs();
        std.mem.doNotOptimizeAway(out.checksum);
        const elapsed = if (t1 > t0) t1 - t0 else 1;
        const completed = @max(@as(usize, 1), out.ops_completed);
        records[idx] = .{
            .elapsed_ns = elapsed,
            .ops = completed,
            .ns_per_op = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(completed)),
        };
    }

    const stats = try computeStats(allocator, records, payload_bytes);
    const extra_val = if (runner.read_extra_metric) |read_fn| read_fn(runner.ctx) else null;
    return .{
        .path = .jsbay,
        .supported = true,
        .stats = stats,
        .samples = records,
        .extra_metric_name = runner.extra_metric_name,
        .extra_metric_value = extra_val,
    };
}

/// Runs native and jsbay paths in alternating order per sample round to cancel thermal and frequency drift.
pub fn measurePaired(
    allocator: std.mem.Allocator,
    native_runner: RunnerVTable,
    jsbay_runner: RunnerVTable,
    cfg: BenchConfig,
    min_batch: usize,
    max_batch_override: ?usize,
    payload_bytes: usize,
) !struct { native: PathResult, jsbay: PathResult } {
    if (cfg.samples == 0) return error.InvalidConfig;

    const native_batch = try warmupAndCalibrate(native_runner, cfg, min_batch, max_batch_override);
    const jsbay_batch = try warmupAndCalibrate(jsbay_runner, cfg, min_batch, max_batch_override);
    const shared_batch = @min(native_batch, jsbay_batch);

    const native_records = try allocator.alloc(SampleRecord, cfg.samples);
    errdefer allocator.free(native_records);
    const jsbay_records = try allocator.alloc(SampleRecord, cfg.samples);
    errdefer allocator.free(jsbay_records);

    for (0..cfg.samples) |idx| {
        if (idx % 2 == 0) {
            native_records[idx] = try sampleOne(native_runner, shared_batch);
            jsbay_records[idx] = try sampleOne(jsbay_runner, shared_batch);
        } else {
            jsbay_records[idx] = try sampleOne(jsbay_runner, shared_batch);
            native_records[idx] = try sampleOne(native_runner, shared_batch);
        }
    }

    const native_stats = try computeStats(allocator, native_records, payload_bytes);
    const jsbay_stats = try computeStats(allocator, jsbay_records, payload_bytes);

    return .{
        .native = .{
            .path = .native,
            .supported = true,
            .stats = native_stats,
            .samples = native_records,
            .extra_metric_name = native_runner.extra_metric_name,
            .extra_metric_value = if (native_runner.read_extra_metric) |f| f(native_runner.ctx) else null,
        },
        .jsbay = .{
            .path = .jsbay,
            .supported = true,
            .stats = jsbay_stats,
            .samples = jsbay_records,
            .extra_metric_name = jsbay_runner.extra_metric_name,
            .extra_metric_value = if (jsbay_runner.read_extra_metric) |f| f(jsbay_runner.ctx) else null,
        },
    };
}

fn sampleOne(runner: RunnerVTable, batch_ops: usize) !SampleRecord {
    const t0 = nowNs();
    const out = try runner.run_batch(runner.ctx, batch_ops);
    const t1 = nowNs();
    std.mem.doNotOptimizeAway(out.checksum);
    const elapsed = if (t1 > t0) t1 - t0 else 1;
    const completed = @max(@as(usize, 1), out.ops_completed);
    return .{
        .elapsed_ns = elapsed,
        .ops = completed,
        .ns_per_op = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(completed)),
    };
}

pub fn formatHumanTableHeader(backend_name: []const u8, optimize_mode: []const u8, mode: RunMode, samples: usize) void {
    std.debug.print(
        "\njsbay benchmark suite — backend={s}, optimize={s}, mode={s}, samples={d}\n",
        .{ backend_name, optimize_mode, mode.asStr(), samples },
    );
    std.debug.print(
        "{s:<28}  {s:<12}  {s:>11}  {s:>11}  {s:>10}  {s:>14}  {s:>16}\n",
        .{ "Workload", "Category", "jsbay P50", "Native P50", "IQR (ns)", "Ops/sec (P50)", "Overhead" },
    );
    std.debug.print(
        "{s:<28}  {s:<12}  {s:>11}  {s:>11}  {s:>10}  {s:>14}  {s:>16}\n",
        .{
            "----------------------------",
            "------------",
            "-----------",
            "-----------",
            "----------",
            "--------------",
            "----------------",
        },
    );
}

pub fn printHumanRow(
    name: []const u8,
    category: []const u8,
    jsbay_res: ?PathResult,
    native_res: ?PathResult,
) void {
    if (jsbay_res) |jr| {
        if (!jr.supported) {
            std.debug.print(
                "{s:<28}  {s:<12}  {s:>11}  {s:>11}  {s:>10}  {s:>14}  ({s})\n",
                .{ name, category, "UNSUPPORTED", "-", "-", "-", jr.unsupported_reason },
            );
            return;
        }
        const js = jr.stats.?;
        var ops_buf: [32]u8 = undefined;
        const ops_str = comma_format.formatCommas(&ops_buf, @intFromFloat(js.ops_per_sec)) catch "?";

        if (native_res) |nr| {
            if (nr.supported and nr.stats != null) {
                const ns = nr.stats.?;
                const diff = js.p50_ns - ns.p50_ns;
                const sign = if (diff >= 0) "+" else "";
                const ratio = if (ns.p50_ns > 0) js.p50_ns / ns.p50_ns else 0;
                if (js.mib_per_sec) |mib| {
                    std.debug.print(
                        "{s:<28}  {s:<12}  {d:>9.1}ns  {d:>9.1}ns  {d:>10.1}  {s:>14}  {s}{d:.1}ns ({d:.2}x) [{d:.1} MiB/s]\n",
                        .{ name, category, js.p50_ns, ns.p50_ns, js.iqr_ns, ops_str, sign, diff, ratio, mib },
                    );
                } else {
                    std.debug.print(
                        "{s:<28}  {s:<12}  {d:>9.1}ns  {d:>9.1}ns  {d:>10.1}  {s:>14}  {s}{d:.1}ns ({d:.2}x)\n",
                        .{ name, category, js.p50_ns, ns.p50_ns, js.iqr_ns, ops_str, sign, diff, ratio },
                    );
                }
                return;
            }
        }

        if (js.mib_per_sec) |mib| {
            std.debug.print(
                "{s:<28}  {s:<12}  {d:>9.1}ns  {s:>11}  {d:>10.1}  {s:>14}  [{d:.1} MiB/s]\n",
                .{ name, category, js.p50_ns, "-", js.iqr_ns, ops_str, mib },
            );
        } else if (jr.extra_metric_value) |ev| {
            std.debug.print(
                "{s:<28}  {s:<12}  {d:>9.1}ns  {s:>11}  {d:>10.1}  {s:>14}  [{s}={d:.1}]\n",
                .{ name, category, js.p50_ns, "-", js.iqr_ns, ops_str, jr.extra_metric_name, ev },
            );
        } else {
            std.debug.print(
                "{s:<28}  {s:<12}  {d:>9.1}ns  {s:>11}  {d:>10.1}  {s:>14}  -\n",
                .{ name, category, js.p50_ns, "-", js.iqr_ns, ops_str },
            );
        }
        return;
    }

    if (native_res) |nr| {
        if (!nr.supported) {
            std.debug.print(
                "{s:<28}  {s:<12}  {s:>11}  {s:>11}  {s:>10}  {s:>14}  ({s})\n",
                .{ name, category, "-", "UNSUPPORTED", "-", "-", nr.unsupported_reason },
            );
            return;
        }
        const ns = nr.stats.?;
        var ops_buf: [32]u8 = undefined;
        const ops_str = comma_format.formatCommas(&ops_buf, @intFromFloat(ns.ops_per_sec)) catch "?";
        std.debug.print(
            "{s:<28}  {s:<12}  {s:>11}  {d:>9.1}ns  {d:>10.1}  {s:>14}  native-only\n",
            .{ name, category, "-", ns.p50_ns, ns.iqr_ns, ops_str },
        );
    }
}

pub fn printJsonWorkload(
    writer: anytype,
    backend_name: []const u8,
    optimize_mode: []const u8,
    workload_name: []const u8,
    category: []const u8,
    payload_bytes: usize,
    res: PathResult,
) !void {
    try writer.print(
        "{{\"schema_version\":2,\"suite\":\"jsbay-engine-bench\",\"backend\":\"{s}\",\"optimize\":\"{s}\",\"workload\":\"{s}\",\"category\":\"{s}\",\"path\":\"{s}\",\"payload_bytes\":{d},\"status\":\"{s}\"",
        .{
            backend_name,
            optimize_mode,
            workload_name,
            category,
            res.path.asStr(),
            payload_bytes,
            if (res.supported) "ok" else "unsupported",
        },
    );
    if (!res.supported) {
        try writer.print(",\"reason\":\"{s}\"}}\n", .{res.unsupported_reason});
        return;
    }
    const st = res.stats.?;
    try writer.print(
        ",\"samples\":{d},\"batch_ops\":{d},\"total_ops\":{d},\"total_ns\":{d},\"min_ns\":{d:.3},\"p50_ns\":{d:.3},\"p95_ns\":{d:.3}",
        .{ st.sample_count, st.batch_ops, st.total_ops, st.total_ns, st.min_ns, st.p50_ns, st.p95_ns },
    );
    if (st.p99_ns) |p99| {
        try writer.print(",\"p99_ns\":{d:.3}", .{p99});
    } else {
        try writer.writeAll(",\"p99_ns\":null");
    }
    try writer.print(
        ",\"mean_ns\":{d:.3},\"max_ns\":{d:.3},\"mad_ns\":{d:.3},\"iqr_ns\":{d:.3},\"ops_per_sec\":{d:.2}",
        .{ st.mean_ns, st.max_ns, st.mad_ns, st.iqr_ns, st.ops_per_sec },
    );
    if (st.mib_per_sec) |mib| {
        try writer.print(",\"mib_per_sec\":{d:.2}", .{mib});
    }
    if (res.extra_metric_value) |ev| {
        try writer.print(",\"extra_metric\":{{\"{s}\":{d:.2}}}", .{ res.extra_metric_name, ev });
    }
    try writer.writeAll(",\"raw_samples_ns\":[");
    for (res.samples, 0..) |s, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.print("{{\"elapsed_ns\":{d},\"ops\":{d},\"ns_per_op\":{d:.3}}}", .{ s.elapsed_ns, s.ops, s.ns_per_op });
    }
    try writer.writeAll("]}\n");
}

test "computeStats calculates quantiles, mad, iqr and throughput" {
    const alloc = std.testing.allocator;
    const samples = [_]SampleRecord{
        .{ .elapsed_ns = 1000, .ops = 100, .ns_per_op = 10.0 },
        .{ .elapsed_ns = 2000, .ops = 100, .ns_per_op = 20.0 },
        .{ .elapsed_ns = 3000, .ops = 100, .ns_per_op = 30.0 },
        .{ .elapsed_ns = 4000, .ops = 100, .ns_per_op = 40.0 },
        .{ .elapsed_ns = 5000, .ops = 100, .ns_per_op = 50.0 },
    };
    const st = try computeStats(alloc, &samples, 1024);
    try std.testing.expectEqual(@as(usize, 5), st.sample_count);
    try std.testing.expectApproxEqAbs(@as(f64, 30.0), st.p50_ns, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 20.0), st.iqr_ns, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 10.0), st.mad_ns, 0.001);
    try std.testing.expect(st.p99_ns == null);
    try std.testing.expect(st.mib_per_sec != null);
}
