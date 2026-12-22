//! V8 native ES module loader via V8 C++ bridge.
const std = @import("std");
const types = @import("../../types.zig");
const c_api = @import("c_api.zig");

const Context = ?*anyopaque;

const V8EvalResult = extern struct {
    result: ?[*]u8,
    result_len: usize,
    err: ?[*]u8,
    err_len: usize,
};

extern fn v8_install_module_loader(
    ctx: ?*anyopaque,
    user_data: ?*anyopaque,
    resolve: ?*const fn (?*anyopaque, [*:0]const u8, [*:0]const u8) callconv(.c) ?[*:0]u8,
    load: ?*const fn (?*anyopaque, [*:0]const u8, *[*]const u8, *usize) callconv(.c) bool,
    free_resolved: ?*const fn (?*anyopaque, ?[*:0]u8) callconv(.c) void,
) void;

extern fn v8_uninstall_module_loader(ctx: ?*anyopaque) void;
extern fn v8_eval_module(ctx: ?*anyopaque, src: [*]const u8, src_len: usize, filename: [*]const u8, filename_len: usize) V8EvalResult;
extern fn v8_import_module(ctx: ?*anyopaque, specifier: [*:0]const u8) V8EvalResult;

fn bridgeResolve(ud: ?*anyopaque, referrer: [*:0]const u8, specifier: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const loader: *const types.ModuleLoader = @ptrCast(@alignCast(ud orelse return null));
    const resolve = loader.vtable.resolve orelse return null;
    return resolve(loader.user_data, referrer, specifier);
}

fn bridgeLoad(ud: ?*anyopaque, canonical_id: [*:0]const u8, out_src: *[*]const u8, out_len: *usize) callconv(.c) bool {
    const loader: *const types.ModuleLoader = @ptrCast(@alignCast(ud orelse return false));
    var result: types.ModuleLoadResult = .{ .source = undefined, .source_len = 0 };
    if (!loader.vtable.load(loader.user_data, canonical_id, &result)) return false;
    out_src.* = result.source;
    out_len.* = result.source_len;
    return true;
}

fn bridgeFreeResolved(ud: ?*anyopaque, ptr: ?[*:0]u8) callconv(.c) void {
    const p = ptr orelse return;
    const loader: *const types.ModuleLoader = @ptrCast(@alignCast(ud orelse return));
    if (loader.vtable.free_resolved) |fr| fr(loader.user_data, p);
}

pub fn installModuleLoader(ctx: Context, loader: *const types.ModuleLoader) void {
    v8_install_module_loader(ctx, @ptrCast(@constCast(loader)), bridgeResolve, bridgeLoad, bridgeFreeResolved);
}

pub fn uninstallModuleLoader(ctx: Context) void {
    v8_uninstall_module_loader(ctx);
}

const err_oom_sentinel = std.math.maxInt(usize);

fn toEvalResult(r: V8EvalResult, fallback_err: []const u8) types.EvalResult {
    if (r.err != null) {
        if (r.err_len == err_oom_sentinel) {
            if (r.result) |p| std.c.free(p);
            return .{ .result = null, .err = "Out of memory", .err_is_heap = false };
        }
        const err = c_api.takeMallocSlice(r.err, r.err_len) orelse fallback_err;
        if (r.result) |p| std.c.free(p);
        return .{ .result = null, .err = err, .err_is_heap = err.len > 0 };
    }
    return .{ .result = c_api.takeMallocSlice(r.result, r.result_len), .err = null };
}

pub fn v8EvalModule(ctx: Context, source: []const u8, filename: []const u8) types.EvalResult {
    const r = v8_eval_module(ctx, source.ptr, source.len, filename.ptr, filename.len);
    return toEvalResult(r, "module evaluation failed");
}

pub fn v8ImportModule(ctx: Context, specifier: []const u8) types.EvalResult {
    const spec_z = c_api.c_mem.dupeSentinel(u8, specifier, 0) catch {
        return .{ .result = null, .err = "Failed to allocate specifier", .err_is_heap = false };
    };
    defer c_api.c_mem.free(spec_z);
    const r = v8_import_module(ctx, spec_z.ptr);
    return toEvalResult(r, "module import failed");
}
