//! CommonJS bytecode-cache tests for scripts smaller than 4 KiB and for rejected "." / ".." cache versions.

const std = @import("std");
const testing = std.testing;

const helpers = @import("test_helpers.zig");
const engine = @import("../engine.zig");
const types = @import("../types.zig");
const cjs = @import("../script/cjs.zig");
const backend = @import("../backend.zig");
const cjs_tests = @import("cjs_tests.zig");

test "cjs: sub-4KiB module hits on the second evaluate" {
    if (backend.isJscApiBackend(backend.active_backend) or backend.isSpikeBackend(backend.active_backend))
        return error.SkipZigTest;

    var ctx = cjs_tests.CjsLoaderCtx.init(testing.allocator);
    defer ctx.deinit();
    const loader = types.ModuleLoader{ .vtable = &cjs_tests.cjs_vtable, .user_data = &ctx };

    const gpa = std.heap.c_allocator;
    const cdir = try cjs_tests.makeCjsCacheDir(gpa);
    defer cjs_tests.cleanCjsCacheDir(gpa, cdir);

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .module_loader = &loader }));
    defer engine.destroy(id);
    try testing.expect(cjs.install(id, &loader));
    defer cjs.uninstall(id);

    const src = "module.exports = { n: 1 };";
    const r1 = cjs.evalCachedCjs(id, src, "small-entry.js", cdir, cjs_tests.kCjsVersion);
    defer cjs_tests.freeCjsCacheResult(r1);
    try testing.expect(r1.err == null);
    try testing.expect(!r1.cache_hit);

    const r2 = cjs.evalCachedCjs(id, src, "small-entry.js", cdir, cjs_tests.kCjsVersion);
    defer cjs_tests.freeCjsCacheResult(r2);
    try testing.expect(r2.err == null);
    try testing.expectEqual(@import("build_options").bytecode_cache, r2.cache_hit);
}

test "cjs: exact dot and dotdot versions fall back to plain eval, no artifact" {
    // isSafeVersion rejects version "..", so no hyphen-joined filename such as ..-*.bc is published in the cache dir.
    if (backend.isJscApiBackend(backend.active_backend) or backend.isSpikeBackend(backend.active_backend))
        return error.SkipZigTest;

    var ctx = cjs_tests.CjsLoaderCtx.init(testing.allocator);
    defer ctx.deinit();
    const loader = types.ModuleLoader{ .vtable = &cjs_tests.cjs_vtable, .user_data = &ctx };

    const gpa = std.heap.c_allocator;
    const cdir = try cjs_tests.makeCjsCacheDir(gpa);
    defer cjs_tests.cleanCjsCacheDir(gpa, cdir);

    const id = helpers.nextInstanceId();
    try testing.expect(engine.create(id, .{ .module_loader = &loader }));
    defer engine.destroy(id);
    try testing.expect(cjs.install(id, &loader));
    defer cjs.uninstall(id);

    var src_buf = std.ArrayList(u8).empty;
    defer src_buf.deinit(testing.allocator);
    try src_buf.appendSlice(testing.allocator, "module.exports = { n: 1");
    var i: usize = 0;
    while (i < 1024) : (i += 1) {
        try src_buf.appendSlice(testing.allocator, ", a: 1");
    }
    try src_buf.appendSlice(testing.allocator, " };");
    const src = try src_buf.toOwnedSlice(testing.allocator);
    defer testing.allocator.free(src);

    for ([_][]const u8{ ".", ".." }) |ver| {
        const r = cjs.evalCachedCjs(id, src, "entry.js", cdir, ver);
        defer cjs_tests.freeCjsCacheResult(r);
        try testing.expect(r.err == null);
        try testing.expect(!r.cache_hit);
        try testing.expectEqual(@as(usize, 0), cjs_tests.cjsCacheFileCount(cdir));
    }
}
