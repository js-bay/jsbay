//! CommonJS bytecode-cache tests for scripts smaller than 4 KiB and for rejected "." / ".." cache versions.
//!
//! These cases stay on the public cached-evaluation surfaces: `__jsbay_cjsCache` for CommonJS modules, and `jsbay_engine_evaluate` with cache options for version rejection.

const std = @import("std");
const testing = std.testing;

const helpers = @import("test_helpers.zig");
const engine = @import("../engine.zig");
const types = @import("../types.zig");
const cjs = @import("../script/cjs.zig");
const backend = @import("../backend.zig");
const c_api = @import("../c_api.zig");
const cjs_tests = @import("cjs_tests.zig");

test "cjs: sub-4KiB module hits on the second evaluate" {
    // `__jsbay_cjsCache` supports QuickJS-family and V8 backends for bytecode-cached CommonJS.
    if (backend.isJscApiBackend(backend.active_backend) or backend.isEscargotBackend(backend.active_backend) or backend.isHermesBackend(backend.active_backend))
        return error.SkipZigTest;

    var ctx = cjs_tests.CjsLoaderCtx.init(testing.allocator);
    defer ctx.deinit();
    const loader = types.ModuleLoader{ .vtable = &cjs_tests.cjs_vtable, .user_data = &ctx };

    const cdir = try cjs_tests.makeCjsCacheDir(testing.allocator);
    defer cjs_tests.cleanCjsCacheDir(testing.allocator, cdir);

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .module_loader = &loader }));
    defer engine.destroy(id);
    try testing.expect(cjs.install(id, &loader));
    defer cjs.uninstall(id);

    const src = "module.exports = { n: 1 };";
    try evalPublicCjsCache(id, src, "small-entry.js", cdir, "__small1__");
    try testing.expectEqual(@as(i64, 1), try helpers.evalInt(id, "globalThis.__small1__.n"));
    const persistent = @import("build_options").bytecode_cache;
    try testing.expectEqual(@as(usize, if (persistent) 1 else 0), cjs_tests.cjsCacheFileCount(cdir));

    try evalPublicCjsCache(id, src, "small-entry.js", cdir, "__small2__");
    try testing.expectEqual(@as(i64, 1), try helpers.evalInt(id, "globalThis.__small2__.n"));
    // A warm evaluate reuses the same artifact rather than publishing a second file.
    try testing.expectEqual(@as(usize, if (persistent) 1 else 0), cjs_tests.cjsCacheFileCount(cdir));
}

test "cjs: exact dot and dotdot versions fall back to plain eval, no artifact" {
    // Public C ABI evaluate rejects reserved cache_version values the same way the CommonJS cache path does.
    if (backend.isJscApiBackend(backend.active_backend)) return error.SkipZigTest;

    var path_buf: [96]u8 = undefined;
    const cache_dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/cjs-ver-{d}", .{helpers.nextInstanceId()});
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(testing.io, cache_dir) catch {};
    try cwd.createDirPath(testing.io, cache_dir);
    defer cwd.deleteTree(testing.io, cache_dir) catch {};

    const id = helpers.nextInstanceId();
    try testing.expect(c_api.jsbay_engine_create(id, null, null));
    defer c_api.jsbay_engine_destroy(id);

    // Large enough that a safe version would publish; reserved versions must still leave the dir empty.
    var src_buf: [5 * 1024]u8 = undefined;
    @memset(&src_buf, ' ');
    const prefix = "globalThis.__dotver__ = 1;";
    @memcpy(src_buf[0..prefix.len], prefix);

    for ([_][]const u8{ ".", ".." }) |ver| {
        var cache_hit = true;
        const options = c_api.EvalOptions{
            .struct_size = @sizeOf(c_api.EvalOptions),
            .cache_dir = .{ .data = cache_dir.ptr, .len = cache_dir.len },
            .cache_version = .{ .data = ver.ptr, .len = ver.len },
            .out_cache_hit = &cache_hit,
        };
        var value: u64 = 0;
        var exception: u64 = 0;
        try testing.expectEqual(@as(c_int, 0), c_api.jsbay_engine_evaluate(
            id,
            .{ .data = &src_buf, .len = src_buf.len },
            .{ .data = "entry.js", .len = "entry.js".len },
            &options,
            &value,
            &exception,
        ));
        defer _ = c_api.jsbay_value_release(value);
        try testing.expectEqual(@as(u64, 0), exception);
        try testing.expect(!cache_hit);
        try testing.expectEqual(@as(usize, 0), cjs_tests.cjsCacheFileCount(cache_dir));
    }
}

fn evalPublicCjsCache(id: i32, src: []const u8, filename: []const u8, cache_dir: []const u8, slot: []const u8) !void {
    var driver = std.ArrayList(u8).empty;
    defer driver.deinit(testing.allocator);
    try driver.appendSlice(testing.allocator,
        \\var noopRequire = () => { throw new Error("no modules here"); };
        \\var src = "
    );
    try appendJsStringLiteral(&driver, src);
    try driver.appendSlice(testing.allocator, "\";\nglobalThis.");
    try driver.appendSlice(testing.allocator, slot);
    try driver.appendSlice(testing.allocator, " = __jsbay_cjsCache(src, noopRequire, \"");
    try appendJsStringLiteral(&driver, filename);
    try driver.appendSlice(testing.allocator, "\", \"");
    try appendJsStringLiteral(&driver, cache_dir);
    try driver.appendSlice(testing.allocator, "\");\n");

    const owned = try driver.toOwnedSlice(testing.allocator);
    defer testing.allocator.free(owned);
    try helpers.evalOk(id, owned);
}

fn appendJsStringLiteral(out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |byte| {
        switch (byte) {
            '\\' => try out.appendSlice(testing.allocator, "\\\\"),
            '"' => try out.appendSlice(testing.allocator, "\\\""),
            '\n' => try out.appendSlice(testing.allocator, "\\n"),
            '\r' => try out.appendSlice(testing.allocator, "\\r"),
            '\t' => try out.appendSlice(testing.allocator, "\\t"),
            else => try out.append(testing.allocator, byte),
        }
    }
}
