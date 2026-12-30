//! V8 code cache compile and run wrapper.
const std = @import("std");
const types = @import("../../types.zig");
const c_api = @import("c_api.zig");

const Context = ?*anyopaque;

const V8CompileResult = extern struct {
    bytes: ?[*]u8,
    len: usize,
    err: ?[*:0]u8,
};
const V8EvalResult = extern struct {
    result: ?[*]u8,
    result_len: usize,
    err: ?[*]u8,
    err_len: usize,
};
const V8ValueResultC = extern struct {
    value: ?*anyopaque,
    err: ?[*:0]u8,
};

extern fn v8_compile_bytecode(ctx: ?*anyopaque, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) V8CompileResult;
extern fn v8_run_bytecode_ex(ctx: ?*anyopaque, bytes: [*]const u8, len: usize, out_decode_failed: *c_int) V8EvalResult;
extern fn v8_run_bytecode_value(ctx: ?*anyopaque, bytes: [*]const u8, len: usize, out_decode_failed: *c_int) V8ValueResultC;
extern fn v8_value_result_free_err(r: V8ValueResultC) void;

pub const CompileOut = struct {
    bytes: ?[]u8 = null,
    err: ?[]const u8 = null,
    err_is_heap: bool = false,
};

pub fn v8CompileBytecode(ctx: Context, source: []const u8, filename: []const u8) CompileOut {
    const src_ptr: [*]const u8 = if (source.len > 0) source.ptr else @as([*]const u8, @ptrCast(""));
    const file_ptr: [*]const u8 = if (filename.len > 0) filename.ptr else @as([*]const u8, @ptrCast("<eval>"));
    const r = v8_compile_bytecode(ctx, src_ptr, source.len, file_ptr, if (filename.len > 0) filename.len else 6);
    if (r.err != null) {
        const owned = c_api.cStringToOwned(r.err);
        if (r.bytes) |b| std.c.free(b);
        return .{ .bytes = null, .err = owned orelse "v8 compile failed", .err_is_heap = owned != null };
    }
    const ptr = r.bytes orelse return .{ .err = "no bytes", .err_is_heap = false };
    return .{ .bytes = ptr[0..r.len] };
}

pub fn v8RunBytecode(ctx: Context, bytes: []const u8) types.EvalResult {
    var decode_failed: c_int = 0;
    const r = v8_run_bytecode_ex(ctx, if (bytes.len > 0) bytes.ptr else @as([*]const u8, @ptrFromInt(1)), bytes.len, &decode_failed);
    if (r.err != null) {
        if (r.result) |p| std.c.free(p);
        const decoded = c_api.decodeEvalError(r.err, r.err_len, "bytecode run failed");
        return .{ .result = null, .err = decoded.slice, .err_is_heap = decoded.is_heap, .decode_failed = decode_failed != 0 };
    }
    return .{ .result = c_api.takeMallocSlice(r.result, r.result_len), .err = null, .decode_failed = false };
}

pub const ValueRunOut = struct {
    value: ?*anyopaque = null,
    exception: ?*anyopaque = null,
    err_text: ?[]u8 = null,
    decode_failed: bool = false,
    out_of_memory: bool = false,
};

pub fn v8RunBytecodeValue(ctx: Context, bytes: []const u8) ValueRunOut {
    var decode_failed: c_int = 0;
    const ptr: [*]const u8 = if (bytes.len > 0) bytes.ptr else @as([*]const u8, @ptrFromInt(1));
    const r = v8_run_bytecode_value(ctx, ptr, bytes.len, &decode_failed);
    if (r.err) |e| {
        const span = std.mem.span(e);
        const err_text = if (span.len == 0) blk: {
            v8_value_result_free_err(r);
            break :blk c_api.c_mem.dupe(u8, "Error") catch return .{ .out_of_memory = true, .decode_failed = decode_failed != 0 };
        } else @as([*]u8, @ptrCast(e))[0..span.len];
        return .{ .value = null, .exception = r.value, .err_text = err_text, .decode_failed = decode_failed != 0 };
    }
    if (r.value == null) return .{ .out_of_memory = true, .decode_failed = decode_failed != 0 };
    return .{ .value = r.value, .exception = null, .err_text = null, .decode_failed = false };
}
