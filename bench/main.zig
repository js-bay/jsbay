//! Entry point for the jsbay benchmark suite supporting jsbay C ABI, direct native baseline comparison, and statistical JSONL reporting.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const harness = @import("harness.zig");
const workloads = @import("workloads.zig");

fn resolveScratchParent() []const u8 {
    if (std.c.getenv("TMPDIR")) |p| return std.mem.span(p);
    if (std.c.getenv("TEMP")) |p| return std.mem.span(p);
    return "/tmp";
}

fn createScratchDir(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const parent = resolveScratchParent();
    const path = try std.fmt.allocPrint(allocator, "{s}/jsbay-bench-{s}", .{ parent, std.fmt.bytesToHex(rnd, .lower) });
    try std.Io.Dir.cwd().createDirPath(io, path);
    return path;
}

fn runBench(proc_init: std.process.Init) !u8 {
    const allocator = proc_init.arena.allocator();
    const io = proc_init.io;

    var json_mode = false;
    var list_only = false;
    var filter: ?[]const u8 = null;
    var cfg: harness.BenchConfig = .{};
    var next_instance_id: i32 = 1;

    var args = try proc_init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next();

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "--quick")) {
            const saved_mode = cfg.mode;
            cfg = harness.BenchConfig.forQuick();
            cfg.mode = saved_mode;
        } else if (std.mem.eql(u8, arg, "--list")) {
            list_only = true;
        } else if (std.mem.startsWith(u8, arg, "--filter=")) {
            filter = arg["--filter=".len..];
        } else if (std.mem.startsWith(u8, arg, "--id-base=")) {
            const raw = arg["--id-base=".len..];
            next_instance_id = std.fmt.parseInt(i32, raw, 10) catch {
                try std.Io.File.stderr().writeStreamingAll(io, "invalid --id-base value\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--samples=")) {
            const raw = arg["--samples=".len..];
            cfg.samples = std.fmt.parseInt(usize, raw, 10) catch {
                try std.Io.File.stderr().writeStreamingAll(io, "invalid --samples value\n");
                return 2;
            };
            if (cfg.samples == 0 or cfg.samples > 101) {
                try std.Io.File.stderr().writeStreamingAll(io, "--samples must be between 1 and 101\n");
                return 2;
            }
        } else if (std.mem.startsWith(u8, arg, "--mode=")) {
            const m = arg["--mode=".len..];
            if (std.mem.eql(u8, m, "all")) {
                cfg.mode = .all;
            } else if (std.mem.eql(u8, m, "compare")) {
                cfg.mode = .compare;
            } else if (std.mem.eql(u8, m, "jsbay")) {
                cfg.mode = .jsbay;
            } else if (std.mem.eql(u8, m, "native")) {
                cfg.mode = .native;
            } else {
                try std.Io.File.stderr().writeStreamingAll(io, "invalid --mode (expected all|compare|jsbay|native)\n");
                return 2;
            }
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try std.Io.File.stdout().writeStreamingAll(
                io,
                "Usage: bench [--json] [--quick] [--samples=N] [--mode=all|compare|jsbay|native] [--filter=<substr>] [--list]\n",
            );
            return 0;
        } else {
            try std.Io.File.stderr().writeStreamingAll(io, "unknown option (use --help)\n");
            return 2;
        }
    }

    if (list_only) {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        for (workloads.registry) |wl| {
            try aw.writer.print("{s}\t{s}\tnative={}\n", .{ wl.name, wl.category, wl.supports_native });
        }
        try std.Io.File.stdout().writeStreamingAll(io, aw.written());
        return 0;
    }

    const backend_name = @tagName(build_options.backend);
    const optimize_mode = @tagName(builtin.mode);

    const scratch_dir = try createScratchDir(allocator, io);
    defer std.Io.Dir.cwd().deleteTree(io, scratch_dir) catch {};

    if (!json_mode) {
        harness.formatHumanTableHeader(backend_name, optimize_mode, cfg.mode, cfg.samples);
    }

    var had_error = false;
    var matched_count: usize = 0;

    for (workloads.registry) |wl| {
        if (filter) |f| {
            if (std.mem.indexOf(u8, wl.name, f) == null and std.mem.indexOf(u8, wl.category, f) == null) continue;
        }
        if (cfg.mode == .compare and !wl.supports_native) continue;
        matched_count += 1;

        const wl_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ scratch_dir, wl.name });
        try std.Io.Dir.cwd().createDirPath(io, wl_dir);
        defer std.Io.Dir.cwd().deleteTree(io, wl_dir) catch {};

        const outcome = wl.run(allocator, cfg, &next_instance_id, wl_dir) catch |err| {
            std.debug.print("[!] workload {s} failed: {s}\n", .{ wl.name, @errorName(err) });
            had_error = true;
            continue;
        };

        if (json_mode) {
            var aw: std.Io.Writer.Allocating = .init(allocator);
            defer aw.deinit();
            if (outcome.jsbay) |jr| {
                try harness.printJsonWorkload(&aw.writer, backend_name, optimize_mode, wl.name, wl.category, wl.payload_bytes, jr);
            }
            if (outcome.native) |nr| {
                try harness.printJsonWorkload(&aw.writer, backend_name, optimize_mode, wl.name, wl.category, wl.payload_bytes, nr);
            }
            try std.Io.File.stdout().writeStreamingAll(io, aw.written());
        } else {
            harness.printHumanRow(wl.name, wl.category, outcome.jsbay, outcome.native);
        }

        if (outcome.jsbay) |jr| if (jr.samples.len > 0) allocator.free(jr.samples);
        if (outcome.native) |nr| if (nr.samples.len > 0) allocator.free(nr.samples);
    }

    if (matched_count == 0) {
        try std.Io.File.stderr().writeStreamingAll(io, "no benchmark workloads matched\n");
        return 2;
    }

    return if (had_error) 1 else 0;
}

pub fn main(proc_init: std.process.Init) !void {
    const code = try runBench(proc_init);
    if (code != 0) std.process.exit(code);
}

test {
    _ = @import("comma_format.zig");
    _ = @import("harness.zig");
}
