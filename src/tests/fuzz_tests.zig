//! Engine-level fuzz tests covering cache envelopes, persistent bounded eval fuzzing, and stateful C ABI lifecycles.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const identity_cache = @import("../inspector/source_identity_cache.zig");
const helpers = @import("test_helpers.zig");

const BufferTracker = struct {
    allocated: usize = 0,
    freed: usize = 0,

    fn dealloc(user_data: ?*anyopaque, data: ?*anyopaque, _: usize) callconv(.c) void {
        const tracker: *BufferTracker = @ptrCast(@alignCast(user_data.?));
        tracker.freed += 1;
        if (data) |ptr| {
            const bytes: [*]u8 = @ptrCast(ptr);
            std.heap.c_allocator.free(bytes[0..32]);
        }
    }
};

const PersistentEngine = struct {
    id: ?u64 = null,
    runs: usize = 0,
    has_execution_budget: bool = false,
    tracker: BufferTracker = .{},

    fn ensure(self: *PersistentEngine) !u64 {
        if (self.id) |id| {
            self.runs += 1;
            if (self.runs >= 128) {
                self.deinit();
            } else {
                if ((self.runs & 31) == 0) _ = runtime_control.runGc(helpers.internalId(id));
                return id;
            }
        }
        var eng: u64 = 0;
        if (c_api.jsbay_engine_create(null, &eng) != 0) return error.EngineCreateFailed;
        errdefer _ = c_api.jsbay_engine_destroy(eng);
        _ = runtime_control.setMemoryLimit(helpers.internalId(eng), 4 * 1024 * 1024);
        self.has_execution_budget = runtime_control.supportsMidScriptUserInterrupt() and runtime_control.setExecutionBudget(helpers.internalId(eng), 5);
        self.id = eng;
        self.runs = 0;
        return eng;
    }

    fn deinit(self: *PersistentEngine) void {
        if (self.id) |id| {
            if (self.has_execution_budget) _ = runtime_control.setExecutionBudget(helpers.internalId(id), 0);
            _ = c_api.jsbay_engine_destroy(id);
            self.id = null;
            self.has_execution_budget = false;
        }
    }
};

fn fuzzIdentityCacheEnvelope(_: void, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    if (identity_cache.decode(input)) |entry| {
        try testing.expect(entry.effective_url.len > 0);
        try testing.expect(entry.bytecode.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, entry.effective_url, 0) == null);

        const encoded = identity_cache.encode(testing.allocator, entry.effective_url, entry.bytecode) orelse return error.OutOfMemory;
        defer testing.allocator.free(encoded);
        try testing.expectEqualSlices(u8, input, encoded);
    }

    const split = if (len == 0) 0 else input[0] % (len + 1);
    const url = input[0..split];
    const code = input[split..];
    if (identity_cache.encode(testing.allocator, url, code)) |encoded| {
        defer testing.allocator.free(encoded);
        const decoded = identity_cache.decode(encoded) orelse return error.ExpectedDecodedArtifact;
        try testing.expectEqualStrings(url, decoded.effective_url);
        try testing.expectEqualSlices(u8, code, decoded.bytecode);
    }
}

fn fuzzBoundedEval(state: *PersistentEngine, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    const id = try state.ensure();
    if (!state.has_execution_budget) return;

    const res = engine.evalScript(helpers.internalId(id), buf[0..len], "<fuzz>");
    helpers.freeEvalResult(res);
}

fn fuzzCApiLifecycle(state: *PersistentEngine, smith: *testing.Smith) !void {
    var ops: [64]u8 = undefined;
    const len = smith.slice(&ops);
    const steps = ops[0..len];
    const id = try state.ensure();

    var handles: [8]u64 = @splat(0);
    var live: [8]bool = @splat(false);

    var i: usize = 0;
    while (i + 1 < steps.len) : (i += 2) {
        const op = steps[i] % 7;
        const slot = steps[i + 1] % handles.len;
        switch (op) {
            0 => {
                if (live[slot]) {
                    _ = c_api.jsbay_value_release(handles[slot]);
                    live[slot] = false;
                }
                const scripts = [_][]const u8{ "({a:1})", "'hello!'", "new ArrayBuffer(16)", "12345" };
                const src = scripts[steps[i + 1] % scripts.len];
                var val: u64 = 0;
                var exc: u64 = 0;
                const st = c_api.jsbay_engine_evaluate(id, .{ .data = src.ptr, .len = src.len }, .{ .data = "<fuzz>", .len = 6 }, null, &val, &exc);
                if (exc != 0) _ = c_api.jsbay_value_release(exc);
                if (st == 0 and val != 0) {
                    handles[slot] = val;
                    live[slot] = true;
                }
            },
            1 => {
                const mem = std.heap.c_allocator.alloc(u8, 32) catch continue;
                @memset(mem, 0xAB);
                state.tracker.allocated += 1;
                if (live[slot]) {
                    _ = c_api.jsbay_value_release(handles[slot]);
                    live[slot] = false;
                }
                const NoCopyCtx = struct {
                    mem: []u8,
                    tracker: *BufferTracker,
                    out_val: u64 = 0,
                    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                        const ctx: *@This() = @ptrCast(@alignCast(raw orelse return 2));
                        var loc: u64 = 0;
                        const st = c_api.jsbay_local_new_array_buffer_no_copy(scope, ctx.mem.ptr, ctx.mem.len, BufferTracker.dealloc, ctx.tracker, &loc);
                        if (st != 0) return st;
                        return c_api.jsbay_scope_escape(scope, loc, &ctx.out_val);
                    }
                };
                var nctx = NoCopyCtx{ .mem = mem, .tracker = &state.tracker };
                const st = c_api.jsbay_engine_with_turn(id, NoCopyCtx.run, &nctx);
                if (st == 0 and nctx.out_val != 0) {
                    handles[slot] = nctx.out_val;
                    live[slot] = true;
                }
            },
            2 => {
                const dst = (steps[i + 1] >> 3) % handles.len;
                var retained: u64 = 0;
                const st = c_api.jsbay_value_retain(handles[slot], &retained);
                if (live[slot] and st == 0) {
                    if (live[dst]) _ = c_api.jsbay_value_release(handles[dst]);
                    handles[dst] = retained;
                    live[dst] = true;
                } else if (!live[slot] and handles[slot] != 0) {
                    try testing.expect(st != 0);
                }
            },
            3 => {
                const rel_st = c_api.jsbay_value_release(handles[slot]);
                if (live[slot]) {
                    try testing.expectEqual(@as(c_int, 0), rel_st);
                    live[slot] = false;
                }
            },
            4, 5 => {
                const TextCtx = struct {
                    handle: u64,
                    utf16: bool,
                    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                        const ctx: *@This() = @ptrCast(@alignCast(raw orelse return 2));
                        var loc: u64 = 0;
                        if (c_api.jsbay_local_import(scope, ctx.handle, &loc) != 0) return 0;
                        var lex: u64 = 0;
                        if (ctx.utf16) {
                            var u16_buf: c_api.Utf16Buffer = .{ .data = null, .len = 0 };
                            if (c_api.jsbay_local_to_utf16(scope, loc, &u16_buf, &lex) == 0) c_api.jsbay_free_utf16(u16_buf);
                        } else {
                            var u8_buf: [64]u8 = undefined;
                            var u8_len: usize = 0;
                            _ = c_api.jsbay_local_to_utf8_into(scope, loc, &u8_buf, u8_buf.len, &u8_len, &lex);
                        }
                        return 0;
                    }
                };
                var tctx = TextCtx{ .handle = handles[slot], .utf16 = (op == 5) };
                _ = c_api.jsbay_engine_with_turn(id, TextCtx.run, &tctx);
            },
            6 => _ = c_api.jsbay_engine_run_gc(id),
            else => unreachable,
        }
    }

    for (handles, live) |h, is_live| {
        if (is_live) _ = c_api.jsbay_value_release(h);
    }
    _ = c_api.jsbay_engine_run_gc(id);
    try testing.expect(state.tracker.freed <= state.tracker.allocated);
    if (comptime backend.isQuickJsApiBackend(backend.active_backend)) {
        try testing.expectEqual(state.tracker.allocated, state.tracker.freed);
    }
}

test "fuzz source_identity_cache: decode and encode roundtrip" {
    try testing.fuzz({}, fuzzIdentityCacheEnvelope, .{
        .corpus = &.{
            "",
            "JBSURL01\x03\x00\x00\x00urlbytecode",
            "JBSURL01\x00\x00\x00\x00bytecode",
            "JBSURL01\xff\xff\xff\xffurl",
            "JBSURL01\x03\x00\x00\x00a\x00bbytecode",
        },
    });
}

test "fuzz jsbay engine: evalScript handles arbitrary inputs within limits" {
    var state = PersistentEngine{};
    defer state.deinit();
    _ = try state.ensure();
    if (!state.has_execution_budget) return error.SkipZigTest;
    try testing.fuzz(&state, fuzzBoundedEval, .{
        .corpus = &.{
            "",
            "1 + 2",
            "throw new Error('x')",
            "JSON.parse('{\"a\":[1,2,3]}')",
            "while (true) {}",
            "function f(n) { return n <= 0 ? 0 : f(n - 1) + 1; } f(10000);",
            "\xff\xfe\x00",
        },
    });
}

test "fuzz jsbay c_api: stateful handle, SSO, and no-copy buffer lifecycle" {
    var state = PersistentEngine{};
    defer state.deinit();
    try testing.fuzz(&state, fuzzCApiLifecycle, .{
        .corpus = &.{
            "",
            "\x00\x00\x02\x08\x03\x00\x04\x01\x05\x01\x06\x00",
            "\x01\x00\x02\x00\x03\x00\x06\x00",
            "\x01\x02\x03\x02\x02\x02\x06\x00",
        },
    });
    state.deinit();
    try testing.expectEqual(state.tracker.allocated, state.tracker.freed);
}
