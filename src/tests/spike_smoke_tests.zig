//! Capability-gated smoke for Escargot/Hermes native backends.
const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const helpers = @import("test_helpers.zig");
const engine = @import("../engine.zig");
const engine_thread = @import("../runtime/owner_admission.zig");
const c_api = @import("../c_api.zig");
const runtime_control = @import("../runtime/runtime_control.zig");
const host_value = @import("../abi/host_value.zig");

const HostArguments = struct {
    expected: []const []const u8 = &.{},
    calls: usize = 0,

    fn check(_: i32, data: ?*anyopaque, argc: u32, argv: ?[*]const host_value.HostValue, _: *host_value.HostValue) callconv(.c) c_int {
        const self: *HostArguments = @ptrCast(@alignCast(data.?));
        self.calls += 1;
        if (argc != self.expected.len) return 1;
        const args = argv orelse return 1;
        for (self.expected, 0..) |expected, i| {
            const arg = args[i];
            if (arg.tag != host_value.tag_string or arg.len != expected.len) return 1;
            if (arg.len == 0) continue;
            const bytes = arg.ptr orelse return 1;
            if (!std.mem.eql(u8, expected, bytes[0..arg.len])) return 1;
        }
        return 0;
    }
};

test "spike host arguments preserve string bytes across the inline limit" {
    var allocator = testing.FailingAllocator.init(testing.allocator, .{});
    var host: HostArguments = .{};
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = allocator.allocator() }));
    defer engine.destroy(id);
    try testing.expect(engine_thread.hostInstall(id, "checkArgs", HostArguments.check, &host));

    const expected = [_][]const u8{ "a\x00b", "", "c", "d", "e", "f", "g", "h", "i" };
    host.expected = expected[0..1];
    try helpers.evalOk(id, "checkArgs('a\\x00b')");
    host.expected = expected[0..8];
    try helpers.evalOk(id, "checkArgs('a\\x00b', '', 'c', 'd', 'e', 'f', 'g', 'h')");
    host.expected = &expected;
    try helpers.evalOk(id, "checkArgs('a\\x00b', '', 'c', 'd', 'e', 'f', 'g', 'h', 'i')");
    try testing.expectEqual(@as(usize, 3), host.calls);
}

test "spike host arguments release partial conversions and skip the callback on OOM" {
    var allocator = testing.FailingAllocator.init(testing.allocator, .{});
    var host: HostArguments = .{};
    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .allocator = allocator.allocator() }));
    defer engine.destroy(id);
    try testing.expect(engine_thread.hostInstall(id, "checkArgs", HostArguments.check, &host));

    // Use the backend directly to isolate argument allocations from debugger and exception reporting.
    const ctx = engine.getContext(id) orelse return error.NoContext;
    const cases = [_]struct { script: []const u8, array_allocations: usize }{
        .{ .script = "checkArgs('first', 'second')", .array_allocations = 0 },
        .{ .script = "checkArgs('first', 'second', 3, 4, 5, 6, 7, 8, 9)", .array_allocations = 2 },
    };
    for (cases) |case| {
        const live_bytes = allocator.allocated_bytes - allocator.freed_bytes;
        allocator.has_induced_failure = false;
        allocator.fail_index = allocator.alloc_index + case.array_allocations + 1;
        const result = backend.ActiveEngine.eval(ctx, case.script, "<test>");
        defer helpers.freeEvalResult(result);
        allocator.fail_index = std.math.maxInt(usize);
        try testing.expect(allocator.has_induced_failure);
        try testing.expectEqual(@as(usize, 0), host.calls);
        try testing.expectEqual(live_bytes, allocator.allocated_bytes - allocator.freed_bytes);
        try testing.expect(std.mem.indexOf(u8, result.err orelse return error.ExpectedException, "out of memory") != null);
    }
}

test "spike smoke: Global survives unrelated eval" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            try helpers.expectEvalEquals(id, "1+1", "2");
            try helpers.expectEvalEquals(id, "'hi'", "hi");
            try helpers.expectEvalEquals(id, "typeof globalThis", "object");
            try helpers.expectEvalEquals(id, "var __spike = 7; __spike", "7");
            try helpers.expectEvalEquals(id, "__spike + 1", "8");
        }
    }.run);
}

test "spike smoke: create/destroy engine cycle" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    try helpers.withEngine(id, .{}, struct {
        fn run(inst: i32) !void {
            try helpers.expectEvalEquals(inst, "({a:1}).a", "1");
            try helpers.expectEvalEquals(inst, "[1,2,3].length", "3");
            try helpers.expectEvalEquals(inst, "JSON.stringify({x:true})", "{\"x\":true}");
        }
    }.run);
}

test "spike smoke: foreign destroy joins after creator thread exits" {
    const Create = struct {
        fn run(out_handle: *u64, ok: *bool) void {
            ok.* = c_api.jsbay_engine_create(null, out_handle) == 0;
        }
    };
    var handle: u64 = 0;
    var created = false;
    const creator = try std.Thread.spawn(.{}, Create.run, .{ &handle, &created });
    creator.join();
    try testing.expect(created and handle != 0);
    const internal = helpers.internalId(handle);
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_destroy(handle));
    try testing.expect(engine.getContext(internal) == null);
}

test "spike smoke: repeated engine lifetimes on one worker" {
    const Cycles = struct {
        fn run(completed: *usize) void {
            for (0..30) |_| {
                var handle: u64 = 0;
                if (c_api.jsbay_engine_create(null, &handle) != 0) return;
                if (c_api.jsbay_engine_destroy(handle) != 0) return;
                var destroyed = false;
                if (c_api.jsbay_engine_is_destroyed(handle, &destroyed) != 0 or !destroyed) return;
                completed.* += 1;
            }
        }
    };
    var completed: usize = 0;
    const worker = try std.Thread.spawn(.{}, Cycles.run, .{&completed});
    worker.join();
    try testing.expectEqual(@as(usize, 30), completed);
}

test "spike smoke: syntax error surfaces" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            try helpers.evalErr(id, "@@@");
        }
    }.run);
}

test "spike smoke: two instances are isolated" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    const a = helpers.nextInstanceId();
    const b = helpers.nextInstanceId();
    try helpers.withEngine(a, .{}, struct {
        fn run(inst: i32) !void {
            try helpers.expectEvalEquals(inst, "globalThis.__iso = 'A'; __iso", "A");
        }
    }.run);
    try helpers.withEngine(b, .{}, struct {
        fn run(inst: i32) !void {
            try helpers.expectEvalEquals(inst, "typeof globalThis.__iso", "undefined");
            try helpers.expectEvalEquals(inst, "globalThis.__iso = 'B'; __iso", "B");
        }
    }.run);
}

var g_bind_fin_count: u32 = 0;
fn bindFin(ptr: ?*anyopaque) callconv(.c) void {
    _ = ptr;
    g_bind_fin_count += 1;
}

fn bindReturn42(_: u64, _: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
    out_exception.* = 0;
    out_value.* = 0xFFF8000000000000 | @as(u64, 42);
    return 0;
}

fn bindIncCounter(_: u64, data: ?*anyopaque, _: u64, _: usize, _: ?[*]const u64, out_value: *u64, out_exception: *u64) callconv(.c) c_int {
    out_exception.* = 0;
    const counter: *i32 = @ptrCast(@alignCast(data orelse {
        out_value.* = 0;
        return 2;
    }));
    counter.* += 1;
    out_value.* = 0xFFF8000000000000 | @as(u64, @as(u32, @bitCast(counter.*)));
    return 0;
}

test "spike smoke: public bind finalize on teardown" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    g_bind_fin_count = 0;
    const id = try helpers.createHandle();
    var function: u64 = 0;
    var exception: u64 = 0;
    const name = "spikeBindFin";
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_local(
        id,
        .{ .data = name.ptr, .len = name.len },
        bindReturn42,
        null,
        bindFin,
        &function,
        &exception,
    ));
    if (function != 0) _ = c_api.jsbay_value_release(function);
    if (exception != 0) _ = c_api.jsbay_value_release(exception);
    _ = c_api.jsbay_engine_destroy(id);
    try testing.expect(g_bind_fin_count >= 1);
}

test "spike smoke: public bind callable returns 42" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var function: u64 = 0;
    var exception: u64 = 0;
    const name = "nh";
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_local(
        id,
        .{ .data = name.ptr, .len = name.len },
        bindReturn42,
        null,
        null,
        &function,
        &exception,
    ));
    defer if (function != 0) {
        _ = c_api.jsbay_value_release(function);
    };
    defer if (exception != 0) {
        _ = c_api.jsbay_value_release(exception);
    };
    try helpers.expectEvalEquals(helpers.internalId(id), "nh()", "42");
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof nh", "function");
}

test "spike smoke: public bind mutates userdata counter" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    const id = try helpers.createHandle();
    defer _ = c_api.jsbay_engine_destroy(id);
    var counter: i32 = 0;
    var function: u64 = 0;
    var exception: u64 = 0;
    const name = "inc";
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_bind_local(
        id,
        .{ .data = name.ptr, .len = name.len },
        bindIncCounter,
        @ptrCast(&counter),
        null,
        &function,
        &exception,
    ));
    defer if (function != 0) {
        _ = c_api.jsbay_value_release(function);
    };
    defer if (exception != 0) {
        _ = c_api.jsbay_value_release(exception);
    };
    try helpers.expectEvalEquals(helpers.internalId(id), "typeof inc", "function");
    try helpers.expectEvalEquals(helpers.internalId(id), "inc()", "1");
    try helpers.expectEvalEquals(helpers.internalId(id), "inc()", "2");
    try testing.expectEqual(@as(i32, 2), counter);
}

test "spike smoke: getMemoryUsage soft stats; setMemoryLimit rejected" {
    if (comptime !backend.isSpikeBackend(backend.active_backend)) return error.SkipZigTest;
    try helpers.withDefaultEngine(struct {
        fn run(id: i32) !void {
            try helpers.expectEvalEquals(id,
                \\const xs = [];
                \\for (let i = 0; i < 200; i++) xs.push({i, s: 'x' + i});
                \\xs.length;
            , "200");
            const usage = runtime_control.getMemoryUsage(id) orelse return error.NoUsage;
            // Soft GC stats — at least one size field non-zero after allocation.
            try testing.expect(usage.malloc_size > 0 or usage.memory_used_size > 0);
            // No runtime heap cap on either spike backend.
            try testing.expect(!runtime_control.setMemoryLimit(id, 1));
            try testing.expect(runtime_control.runGc(id));
        }
    }.run);
}

test "spike smoke: Hermes/V8 create-time MaxHeapSize; setMemoryLimit still false" {
    if (comptime !(backend.isHermesBackend(backend.active_backend) or backend.isV8Backend(backend.active_backend))) return error.SkipZigTest;
    const id = helpers.nextInstanceId();
    // 64 MiB create-time cap via EngineConfig (not runtime setMemoryLimit).
    try helpers.withEngine(id, .{ .max_heap_size = 64 * 1024 * 1024 }, struct {
        fn run(instance_id: i32) !void {
            try helpers.expectEvalEquals(instance_id, "1+1", "2");
            const usage = runtime_control.getMemoryUsage(instance_id) orelse return error.NoUsage;
            try testing.expect(usage.malloc_size > 0 or usage.memory_used_size > 0);
            // Runtime setMemoryLimit remains unsupported on Hermes and V8.
            try testing.expect(!runtime_control.setMemoryLimit(instance_id, 1));
            try testing.expect(!runtime_control.setMemoryLimit(instance_id, 64 * 1024 * 1024));
        }
    }.run);
}

test "spike smoke: C ABI create options MaxHeapSize; set_memory_limit rejected; interrupt follows backend" {
    if (comptime !(backend.isHermesBackend(backend.active_backend) or backend.isV8Backend(backend.active_backend))) return error.SkipZigTest;
    var opts = c_api.EngineOptionsC{
        .struct_size = @sizeOf(c_api.EngineOptionsC),
        .log_handler = null,
        .log_user_data = null,
        .max_heap_size = 64 * 1024 * 1024,
    };
    var id: u64 = 0;
    try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_create(&opts, &id));
    defer _ = c_api.jsbay_engine_destroy(id);
    try helpers.expectEvalEquals(helpers.internalId(id), "2+2", "4");
    try testing.expect(c_api.jsbay_engine_set_memory_limit(id, 1) != 0);
    try testing.expectEqual(backend.isV8Backend(backend.active_backend), c_api.jsbay_engine_request_interrupt(id) == 0);
    try testing.expectEqual(backend.isV8Backend(backend.active_backend), runtime_control.supportsMidScriptUserInterrupt());
    if (backend.isV8Backend(backend.active_backend)) {
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_clear_interrupt(id));
    }
}
