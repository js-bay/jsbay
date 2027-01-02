//! Engine-level fuzz tests covering cache envelopes, persistent bounded eval fuzzing, and stateful C ABI lifecycles.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const js_value = @import("../abi/js_value.zig");
const c_api = @import("../c_api.zig");
const engine = @import("../engine.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const identity_cache = @import("../inspector/source_identity_cache.zig");
const helpers = @import("test_helpers.zig");

/// `Smith.slice` takes a little-endian u32 length before the bytes, so every corpus entry has to carry that header or its first four bytes are swallowed as the length.
fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

/// Branch counters for deterministic corpus replay tests.
const LifecycleHits = struct {
    evaluated: usize = 0,
    sso_evaluated: usize = 0,
    no_copy_buffers: usize = 0,
    retained: usize = 0,
    stale_retains: usize = 0,
    released: usize = 0,
    utf8_reads: usize = 0,
    utf16_reads: usize = 0,
    gc_runs: usize = 0,
    bounded_evals: usize = 0,
};

const IdentityHits = struct {
    decoded: usize = 0,
    encoded: usize = 0,
};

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
    hits: LifecycleHits = .{},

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

fn runIdentityCacheInput(hits: *IdentityHits, input: []const u8) !void {
    if (identity_cache.decode(input)) |entry| {
        hits.decoded += 1;
        try testing.expect(entry.effective_url.len > 0);
        try testing.expect(entry.bytecode.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, entry.effective_url, 0) == null);

        const encoded = identity_cache.encode(testing.allocator, entry.effective_url, entry.bytecode) orelse return error.OutOfMemory;
        defer testing.allocator.free(encoded);
        try testing.expectEqualSlices(u8, input, encoded);
    }

    const split = if (input.len == 0) 0 else input[0] % (input.len + 1);
    const url = input[0..split];
    const code = input[split..];
    if (identity_cache.encode(testing.allocator, url, code)) |encoded| {
        hits.encoded += 1;
        defer testing.allocator.free(encoded);
        const decoded = identity_cache.decode(encoded) orelse return error.ExpectedDecodedArtifact;
        try testing.expectEqualStrings(url, decoded.effective_url);
        try testing.expectEqualSlices(u8, code, decoded.bytecode);
    }
}

fn fuzzIdentityCacheEnvelope(hits: *IdentityHits, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    try runIdentityCacheInput(hits, buf[0..len]);
}

fn runBoundedEvalInput(state: *PersistentEngine, input: []const u8) !void {
    const id = try state.ensure();
    if (!state.has_execution_budget) return;

    const res = engine.evalScript(helpers.internalId(id), input, "<fuzz>");
    helpers.freeEvalResult(res);
    state.hits.bounded_evals += 1;
}

fn fuzzBoundedEval(state: *PersistentEngine, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    try runBoundedEvalInput(state, buf[0..len]);
}

fn runLifecycleSteps(state: *PersistentEngine, steps: []const u8) !void {
    const id = try state.ensure();

    var handles: [8]u64 = @splat(0);
    var live: [8]bool = @splat(false);

    var i: usize = 0;
    while (i + 1 < steps.len) : (i += 2) {
        const op = steps[i] % 8;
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
                    state.hits.evaluated += 1;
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
                    entered: bool = false,
                    out_val: u64 = 0,
                    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                        const ctx: *@This() = @ptrCast(@alignCast(raw orelse return 2));
                        ctx.entered = true;
                        var loc: u64 = 0;
                        const st = c_api.jsbay_local_new_array_buffer_no_copy(scope, ctx.mem.ptr, ctx.mem.len, BufferTracker.dealloc, ctx.tracker, &loc);
                        if (st != 0) return st;
                        // A turn has no parent scope to escape into; retaining yields the owned public handle the later operations use.
                        return c_api.jsbay_local_retain(scope, loc, &ctx.out_val);
                    }
                };
                var nctx = NoCopyCtx{ .mem = mem, .tracker = &state.tracker };
                const st = c_api.jsbay_engine_with_turn(id, NoCopyCtx.run, &nctx);
                if (!nctx.entered) {
                    std.heap.c_allocator.free(mem);
                    state.tracker.allocated -= 1;
                } else if (st == 0 and nctx.out_val != 0) {
                    handles[slot] = nctx.out_val;
                    live[slot] = true;
                    state.hits.no_copy_buffers += 1;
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
                    state.hits.retained += 1;
                } else if (!live[slot] and handles[slot] != 0) {
                    try testing.expect(st != 0);
                    state.hits.stale_retains += 1;
                }
            },
            3 => {
                const rel_st = c_api.jsbay_value_release(handles[slot]);
                if (live[slot]) {
                    try testing.expectEqual(@as(c_int, 0), rel_st);
                    live[slot] = false;
                    state.hits.released += 1;
                }
            },
            4, 5 => {
                const TextCtx = struct {
                    handle: u64,
                    utf16: bool,
                    succeeded: bool = false,
                    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                        const ctx: *@This() = @ptrCast(@alignCast(raw orelse return 2));
                        var loc: u64 = 0;
                        if (c_api.jsbay_local_import(scope, ctx.handle, &loc) != 0) return 0;
                        var lex: u64 = 0;
                        if (ctx.utf16) {
                            var u16_buf: c_api.Utf16Buffer = .{ .data = null, .len = 0 };
                            if (c_api.jsbay_local_to_utf16(scope, loc, &u16_buf, &lex) == 0) {
                                ctx.succeeded = true;
                                c_api.jsbay_free_utf16(u16_buf.toArg());
                            }
                        } else {
                            var u8_buf: [64]u8 = undefined;
                            var u8_len: usize = 0;
                            if (c_api.jsbay_local_to_utf8_into(scope, loc, &u8_buf, u8_buf.len, &u8_len, &lex) == 0) {
                                ctx.succeeded = true;
                            }
                        }
                        return 0;
                    }
                };
                var tctx = TextCtx{ .handle = handles[slot], .utf16 = (op == 5) };
                if (c_api.jsbay_engine_with_turn(id, TextCtx.run, &tctx) == 0 and tctx.succeeded) {
                    if (op == 5) state.hits.utf16_reads += 1 else state.hits.utf8_reads += 1;
                }
            },
            6 => {
                if (c_api.jsbay_engine_run_gc(id) == 0) state.hits.gc_runs += 1;
            },
            7 => {
                const SsoCtx = struct {
                    is_sso: bool = false,
                    utf8_ok: bool = false,
                    utf16_ok: bool = false,
                    retain_ok: bool = false,
                    fn run(scope: u64, raw: ?*anyopaque) callconv(.c) c_int {
                        const ctx: *@This() = @ptrCast(@alignCast(raw orelse return 2));
                        var loc: u64 = 0;
                        const text = "hello!";
                        if (c_api.jsbay_local_new_string(scope, .{ .data = text.ptr, .len = text.len }, &loc) != 0) return 0;
                        ctx.is_sso = (js_value.Value{ .raw = loc }).isSso();
                        var lex: u64 = 0;
                        var u8_buf: [16]u8 = undefined;
                        var u8_len: usize = 0;
                        if (c_api.jsbay_local_to_utf8_into(scope, loc, &u8_buf, u8_buf.len, &u8_len, &lex) == 0 and std.mem.eql(u8, u8_buf[0..u8_len], text)) {
                            ctx.utf8_ok = true;
                        }
                        var u16_buf: c_api.Utf16Buffer = .{ .data = null, .len = 0 };
                        if (c_api.jsbay_local_to_utf16(scope, loc, &u16_buf, &lex) == 0) {
                            ctx.utf16_ok = (u16_buf.len == text.len);
                            c_api.jsbay_free_utf16(u16_buf.toArg());
                        }
                        var retained: u64 = 0;
                        if (c_api.jsbay_local_retain(scope, loc, &retained) == 0 and retained != 0 and !(js_value.Value{ .raw = retained }).isSso()) {
                            ctx.retain_ok = (c_api.jsbay_value_release(retained) == 0);
                        }
                        return 0;
                    }
                };
                var sctx = SsoCtx{};
                if (c_api.jsbay_engine_with_turn(id, SsoCtx.run, &sctx) == 0 and sctx.is_sso and sctx.utf8_ok and sctx.utf16_ok and sctx.retain_ok) {
                    state.hits.sso_evaluated += 1;
                }
            },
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

fn fuzzCApiLifecycle(state: *PersistentEngine, smith: *testing.Smith) !void {
    var ops: [64]u8 = undefined;
    const len = smith.slice(&ops);
    try runLifecycleSteps(state, ops[0..len]);
}

const identity_corpus_raw = [_][]const u8{
    "",
    "JBSURL01\x03\x00\x00\x00urlbytecode",
    "JBSURL01\x00\x00\x00\x00bytecode",
    "JBSURL01\xff\xff\xff\xffurl",
    "JBSURL01\x03\x00\x00\x00a\x00bbytecode",
};

const bounded_eval_corpus_raw = [_][]const u8{
    "",
    "1 + 2",
    "throw new Error('x')",
    "JSON.parse('{\"a\":[1,2,3]}')",
    "while (true) {}",
    "function f(n) { return n <= 0 ? 0 : f(n - 1) + 1; } f(10000);",
    "\xff\xfe\x00",
};

const lifecycle_corpus_raw = [_][]const u8{
    "",
    // Each pair is (operation, slot): evaluate, no-copy buffer, retain into another slot, UTF-8 and UTF-16 reads, GC, release both.
    "\x00\x00\x01\x01\x02\x08\x04\x00\x05\x00\x06\x00\x03\x01\x03\x00",
    // Exercise real 6-byte SSO creation, UTF-8/UTF-16 reads, and retain inside a turn.
    "\x07\x00",
    "\x01\x00\x01\x00\x06\x00",
    "\x00\x02\x04\x02\x05\x02\x03\x02\x03\x02",
    // Retaining a released handle must be refused.
    "\x00\x00\x03\x00\x02\x00",
};

test "fuzz source_identity_cache: decode and encode roundtrip" {
    var hits = IdentityHits{};
    try testing.fuzz(&hits, fuzzIdentityCacheEnvelope, .{
        .corpus = &.{
            seed(identity_corpus_raw[0]),
            seed(identity_corpus_raw[1]),
            seed(identity_corpus_raw[2]),
            seed(identity_corpus_raw[3]),
            seed(identity_corpus_raw[4]),
        },
    });
}

test "corpus coverage: source_identity_cache hits decode and encode" {
    var hits = IdentityHits{};
    for (identity_corpus_raw) |raw| try runIdentityCacheInput(&hits, raw);
    try testing.expect(hits.decoded > 0);
    try testing.expect(hits.encoded > 0);
}

test "fuzz jsbay engine: evalScript handles arbitrary inputs within limits" {
    var state = PersistentEngine{};
    defer state.deinit();
    _ = try state.ensure();
    if (!state.has_execution_budget) return error.SkipZigTest;
    try testing.fuzz(&state, fuzzBoundedEval, .{
        .corpus = &.{
            seed(bounded_eval_corpus_raw[0]),
            seed(bounded_eval_corpus_raw[1]),
            seed(bounded_eval_corpus_raw[2]),
            seed(bounded_eval_corpus_raw[3]),
            seed(bounded_eval_corpus_raw[4]),
            seed(bounded_eval_corpus_raw[5]),
            seed(bounded_eval_corpus_raw[6]),
        },
    });
}

test "corpus coverage: jsbay engine bounded eval hits all seeds" {
    var state = PersistentEngine{};
    defer state.deinit();
    _ = try state.ensure();
    if (!state.has_execution_budget) return error.SkipZigTest;
    for (bounded_eval_corpus_raw) |raw| try runBoundedEvalInput(&state, raw);
    try testing.expect(state.hits.bounded_evals >= bounded_eval_corpus_raw.len);
}

test "fuzz jsbay c_api: stateful handle, SSO, and no-copy buffer lifecycle" {
    var state = PersistentEngine{};
    defer state.deinit();
    try testing.fuzz(&state, fuzzCApiLifecycle, .{
        .corpus = &.{
            seed(lifecycle_corpus_raw[0]),
            seed(lifecycle_corpus_raw[1]),
            seed(lifecycle_corpus_raw[2]),
            seed(lifecycle_corpus_raw[3]),
            seed(lifecycle_corpus_raw[4]),
            seed(lifecycle_corpus_raw[5]),
        },
    });
    state.deinit();
    try testing.expectEqual(state.tracker.allocated, state.tracker.freed);
}

test "corpus coverage: jsbay c_api lifecycle hits SSO, text reads, GC, and stale retain" {
    var state = PersistentEngine{};
    defer state.deinit();
    for (lifecycle_corpus_raw) |raw| try runLifecycleSteps(&state, raw);
    state.deinit();
    try testing.expectEqual(state.tracker.allocated, state.tracker.freed);
    try testing.expect(state.hits.evaluated > 0);
    try testing.expect(state.hits.sso_evaluated > 0);
    try testing.expect(state.hits.no_copy_buffers > 0);
    try testing.expect(state.hits.retained > 0);
    try testing.expect(state.hits.stale_retains > 0);
    try testing.expect(state.hits.released > 0);
    try testing.expect(state.hits.utf8_reads > 0);
    try testing.expect(state.hits.utf16_reads > 0);
    try testing.expect(state.hits.gc_runs > 0);
}

fn fuzzBytecodeComponentAndPath(_: void, smith: *std.testing.Smith) !void {
    const cache = @import("../script/bytecode_storage.zig");
    var buf: [256]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    const safe = cache.isSafeComponent(input);
    if (safe) {
        try testing.expect(input.len > 0 and input.len <= 64);
        try testing.expect(!std.mem.eql(u8, input, "."));
        try testing.expect(!std.mem.eql(u8, input, ".."));
        try testing.expect(std.mem.indexOfScalar(u8, input, '/') == null);
        try testing.expect(std.mem.indexOfScalar(u8, input, '\\') == null);
        try testing.expect(std.mem.indexOfScalar(u8, input, 0) == null);
    }

    const is_hex = cache.isSha256Hex(input);
    if (is_hex) {
        try testing.expectEqual(@as(usize, 64), input.len);
        for (input) |ch| {
            try testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
        }
    }

    const src_key = cache.sha256Hex(testing.allocator, input) orelse return error.OutOfMemory;
    defer testing.allocator.free(src_key);
    try testing.expect(cache.isSha256Hex(src_key));

    if (cache.artifactPath(testing.allocator, "cache", input, "fp", src_key, src_key)) |path| {
        defer testing.allocator.free(path);
        try testing.expect(safe);
        try testing.expect(std.mem.startsWith(u8, path, "cache/"));
        try testing.expect(std.mem.endsWith(u8, path, ".bc"));
        try testing.expect(std.mem.indexOf(u8, path, "/../") == null);
    }
}

test "fuzz bytecode_cache: path component validation and artifactPath invariants" {
    try std.testing.fuzz({}, fuzzBytecodeComponentAndPath, .{
        .corpus = &.{
            seed(""),
            seed("."),
            seed(".."),
            seed("../etc/passwd"),
            seed("v1.2.3-rc1_0"),
            seed("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
        },
    });
}
