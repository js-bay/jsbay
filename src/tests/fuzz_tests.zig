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
    id: ?i32 = null,
    runs: usize = 0,
    has_execution_budget: bool = false,
    tracker: BufferTracker = .{},

    fn ensure(self: *PersistentEngine) !i32 {
        if (self.id) |id| {
            self.runs += 1;
            if (self.runs >= 128) {
                self.deinit();
            } else {
                if ((self.runs & 31) == 0) _ = runtime_control.runGc(id);
                return id;
            }
        }
        const id = helpers.nextInstanceId();
        if (!c_api.jsbay_engine_create(id, null, null)) return error.EngineCreateFailed;
        errdefer c_api.jsbay_engine_destroy(id);
        _ = runtime_control.setMemoryLimit(id, 4 * 1024 * 1024);
        self.has_execution_budget = runtime_control.supportsMidScriptUserInterrupt() and runtime_control.setExecutionBudget(id, 5);
        self.id = id;
        self.runs = 0;
        return id;
    }

    fn deinit(self: *PersistentEngine) void {
        if (self.id) |id| {
            if (self.has_execution_budget) _ = runtime_control.setExecutionBudget(id, 0);
            c_api.jsbay_engine_destroy(id);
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

    const res = engine.evalScript(id, buf[0..len], "<fuzz>");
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
                var val: u64 = 0;
                const st = c_api.jsbay_value_new_array_buffer_no_copy(id, mem.ptr, mem.len, BufferTracker.dealloc, &state.tracker, &val);
                if (st == 0 and val != 0) {
                    handles[slot] = val;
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
                    var kind: c_int = 0;
                    _ = c_api.jsbay_value_type(handles[slot], &kind);
                }
            },
            3 => {
                const rel_st = c_api.jsbay_value_release(handles[slot]);
                if (live[slot]) {
                    try testing.expectEqual(@as(c_int, 0), rel_st);
                    live[slot] = false;
                }
            },
            4 => {
                var bytes: c_api.Bytes = .{ .data = null, .len = 0 };
                var exc: u64 = 0;
                const st = c_api.jsbay_value_to_utf8(handles[slot], &bytes, &exc);
                if (st == 0) c_api.jsbay_free_bytes(bytes);
                if (exc != 0) _ = c_api.jsbay_value_release(exc);
            },
            5 => {
                var u16_buf: c_api.Utf16Buffer = .{ .data = null, .len = 0 };
                var exc: u64 = 0;
                const st = c_api.jsbay_value_to_utf16(handles[slot], &u16_buf, &exc);
                if (st == 0) c_api.jsbay_free_utf16(u16_buf);
                if (exc != 0) _ = c_api.jsbay_value_release(exc);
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
