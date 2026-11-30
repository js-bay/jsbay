//! Regression benchmarks for debugger execution performance.
//! Ensures hot loops do not collapse under unthrown exceptions, unmatched breakpoints,
//! or quadratic line-table decodes.

const std = @import("std");
const testing = std.testing;
const engine = @import("../engine.zig");
const debugger_mod = @import("../inspector/debugger.zig");
const io = @import("../platform/io.zig");
const backend = @import("../backend.zig");
const helpers = @import("test_helpers.zig");

const build_options = @import("build_options");

test "debugger: hot loop performance does not regress with uncaught exception pause enabled" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (comptime !build_options.inspector) return;
    const id = helpers.nextInstanceId();
    try helpers.withEngine(id, .{}, struct {
        fn run(instance_id: i32) !void {
            try attachDebugger(instance_id);
            debugger_mod.setExceptionPause(instance_id, .uncaught);

            const source =
                \\(() => {
                \\  let x = 1;
                \\  for (let round = 0; round < 32; round++) {
                \\    x = (x + 1) ^ (1 + (x >> 2));
                \\    x = (x + 2) ^ (2 + (x >> 2));
                \\    x = (x + 3) ^ (3 + (x >> 2));
                \\    x = (x + 4) ^ (4 + (x >> 2));
                \\    x = (x + 5) ^ (5 + (x >> 2));
                \\    x = (x + 6) ^ (6 + (x >> 2));
                \\    x = (x + 7) ^ (7 + (x >> 2));
                \\    x = (x + 8) ^ (8 + (x >> 2));
                \\  }
                \\  return x;
                \\})()
            ;
            const timer_start = io.milliTimestamp();
            const evaluated = engine.evalScript(instance_id, source, "hot-loop-uncaught.js");
            const elapsed_ms = io.milliTimestamp() - timer_start;
            defer helpers.freeEvalResult(evaluated);
            try testing.expect(evaluated.err == null);
            try testing.expect(elapsed_ms < 100);
        }
    }.run);
}

test "debugger: pending breakpoint on unmatched url does not regress execution time of clean script" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (comptime !build_options.inspector) return;
    const id = helpers.nextInstanceId();
    try helpers.withEngine(id, .{}, struct {
        fn run(instance_id: i32) !void {
            try attachDebugger(instance_id);
            _ = debugger_mod.setBreakpoint(instance_id, "unmatched-target.js", 10);

            var source_buf = std.ArrayList(u8).empty;
            defer source_buf.deinit(testing.allocator);
            try source_buf.appendSlice(testing.allocator, "(() => {\n  let x = 1;\n  for (let round = 0; round < 10; round++) {\n");
            var i: usize = 1;
            while (i <= 600) : (i += 1) {
                var line_buf: [64]u8 = undefined;
                const line = std.fmt.bufPrint(&line_buf, "    x = (x + {d}) ^ ({d} + (x >> 2));\n", .{ i, i }) catch unreachable;
                try source_buf.appendSlice(testing.allocator, line);
            }
            try source_buf.appendSlice(testing.allocator, "  }\n  return x;\n})()\n");

            const timer_start = io.milliTimestamp();
            const evaluated = engine.evalScript(instance_id, source_buf.items, "clean-script.js");
            const elapsed_ms = io.milliTimestamp() - timer_start;
            defer helpers.freeEvalResult(evaluated);
            try testing.expect(evaluated.err == null);
            std.debug.print("\n[BENCHMARK] 600 statements * 10 rounds with unmatched breakpoint: {d}ms\n", .{elapsed_ms});
            try testing.expect(elapsed_ms < 50);
        }
    }.run);
}

test "debugger: hot loop in script with breakpoint does not suffer quadratic decode penalty" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    if (comptime !build_options.inspector) return;
    const id = helpers.nextInstanceId();
    try helpers.withEngine(id, .{}, struct {
        fn run(instance_id: i32) !void {
            try attachDebugger(instance_id);

            var source_buf = std.ArrayList(u8).empty;
            defer source_buf.deinit(testing.allocator);
            try source_buf.appendSlice(testing.allocator, "(() => {\n  let x = 1;\n  for (let round = 0; round < 10; round++) {\n");
            var i: usize = 1;
            while (i <= 600) : (i += 1) {
                var line_buf: [64]u8 = undefined;
                const line = std.fmt.bufPrint(&line_buf, "    x = (x + {d}) ^ ({d} + (x >> 2));\n", .{ i, i }) catch unreachable;
                try source_buf.appendSlice(testing.allocator, line);
            }
            try source_buf.appendSlice(testing.allocator, "  }\n  if (false) {\n    x = 999;\n  }\n  return x;\n})()\n");

            // Register a breakpoint with condition "false".
            // This activates location work and line resolution for the target script,
            // while bypassing pause sleep to benchmark line decode overhead directly.
            _ = debugger_mod.setBreakpointEx(instance_id, "script-with-bp.js", 605, 0, false, "false");

            const timer_start = io.milliTimestamp();
            const evaluated = engine.evalScript(instance_id, source_buf.items, "script-with-bp.js");
            const elapsed_ms = io.milliTimestamp() - timer_start;
            defer helpers.freeEvalResult(evaluated);
            std.debug.print("\n[BENCHMARK] 600 statements * 10 rounds WITH RESOLVED BREAKPOINT in script: {d}ms\n", .{elapsed_ms});
            // Without single-frame cursor optimization, 600 statements * 10 rounds forces
            // quadratic table decoding from pc 0, taking 1,500ms ~ 1,800ms+ in debug mode.
            // With cursor checkpoints, decoding is amortized to O(1), dropping to ~180ms.
            try testing.expect(elapsed_ms < 500);
        }
    }.run);
}

const instance_map = @import("../runtime/instance_map.zig");

fn attachDebugger(id: i32) !void {
    const instance = instance_map.getInstance(id) orelse return error.MissingEngine;
    _ = debugger_mod.attach(id, @ptrCast(@constCast(instance.monoRuntime().?)));
    debugger_mod.setBreakpointsActive(id, true);
}
