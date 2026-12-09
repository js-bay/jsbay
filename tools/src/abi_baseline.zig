//! Public C ABI / Zig export baseline (v0.1.4) and internal c_allocator ratchet checks.
const std = @import("std");
const tables = @import("abi_baseline_tables.zig");

const Dir = std.Io.Dir;
pub const baseline_c_symbols = tables.baseline_c_symbols;
const baseline_root_exports = tables.baseline_root_exports;
const baseline_c_api_types = tables.baseline_c_api_types;
const baseline_dispatch_exports = tables.baseline_dispatch_exports;
const baseline_tsfn_exports = tables.baseline_tsfn_exports;
const baseline_c_allocator_limits = tables.baseline_c_allocator_limits;

pub fn checkBaselineHeaders(symbols: *const std.StringHashMap(void)) !void {
    var failed = false;
    for (baseline_c_symbols) |sym| {
        if (!symbols.contains(sym)) {
            failed = true;
            std.debug.print("missing v0.1.4 baseline C symbol: {s}\n", .{sym});
        }
    }
    if (failed) return error.PolicyFailure;
}

fn collectPubDecls(allocator: std.mem.Allocator, source: []const u8, top_level_only: bool) !std.StringHashMap(void) {
    var present = std.StringHashMap(void).init(allocator);
    errdefer present.deinit();
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = if (top_level_only)
            std.mem.trimEnd(u8, raw_line, "\r")
        else
            std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "pub ")) continue;
        var rest = line["pub ".len..];
        for ([_][]const u8{ "inline ", "extern ", "export " }) |qual| {
            if (std.mem.startsWith(u8, rest, qual)) rest = rest[qual.len..];
        }
        rest = if (std.mem.startsWith(u8, rest, "const "))
            rest["const ".len..]
        else if (std.mem.startsWith(u8, rest, "fn "))
            rest["fn ".len..]
        else if (std.mem.startsWith(u8, rest, "var "))
            rest["var ".len..]
        else
            continue;
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) : (end += 1) {}
        if (end > 0) try present.put(rest[0..end], {});
    }
    return present;
}

fn extractStructBody(source: []const u8, name: []const u8) ?[]const u8 {
    var needle_buf: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "pub const {s} = struct", .{name}) catch return null;
    const start_decl = std.mem.indexOf(u8, source, needle) orelse return null;
    const open_brace = std.mem.indexOfScalarPos(u8, source, start_decl + needle.len, '{') orelse return null;
    var i = open_brace + 1;
    var depth: usize = 1;
    while (i < source.len) : (i += 1) {
        if (source[i] == '/' and i + 1 < source.len and source[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, source, i + 2, '\n') orelse return null;
        } else if (source[i] == '"' or source[i] == '\'') {
            const quote = source[i];
            i += 1;
            while (i < source.len) : (i += 1) {
                if (source[i] == '\\' and i + 1 < source.len) {
                    i += 1;
                } else if (source[i] == quote) break;
            }
        } else if (source[i] == '{') {
            depth += 1;
        } else if (source[i] == '}') {
            depth -= 1;
            if (depth == 0) return source[open_brace + 1 .. i];
        }
    }
    return null;
}

pub fn checkRootExportsSource(allocator: std.mem.Allocator, source: []const u8) !void {
    var present = try collectPubDecls(allocator, source, true);
    defer present.deinit();
    var failed = false;
    for (baseline_root_exports) |name| {
        if (!present.contains(name)) {
            failed = true;
            std.debug.print("missing v0.1.4 baseline Zig root export: {s}\n", .{name});
        }
    }
    if (failed) return error.PolicyFailure;
}

/// C ABI symbols exported from `src/c_api.zig` and declared in headers without aliases inside `root.c_api` in v0.1.4.
fn isExternalCAbiSymbol(sym: []const u8) bool {
    for ([_][]const u8{
        "jsbay_async_cancel",            "jsbay_async_complete", "jsbay_engine_cancel",
        "jsbay_engine_with_value_scope", "jsbay_promise_create", "jsbay_promise_settle",
        "jsbay_value_call_0",            "jsbay_value_call_1",   "jsbay_value_call_2",
        "jsbay_value_call_3",            "jsbay_value_call_4",   "jsbay_value_new_sso_string",
        "jsbay_value_to_sso_utf8",
    }) |excluded| if (std.mem.eql(u8, sym, excluded)) return true;
    return false;
}

fn checkNamespaceExports(allocator: std.mem.Allocator, source: []const u8, ns: []const u8, expected: []const []const u8) !bool {
    const body = extractStructBody(source, ns) orelse {
        std.debug.print("missing v0.1.4 namespace struct: {s}\n", .{ns});
        return true;
    };
    var decls = try collectPubDecls(allocator, body, false);
    defer decls.deinit();
    var failed = false;
    for (expected) |sym| if (!decls.contains(sym)) {
        failed = true;
        std.debug.print("missing v0.1.4 {s} export: {s}\n", .{ ns, sym });
    };
    return failed;
}

pub fn checkNestedExportsSource(allocator: std.mem.Allocator, root_source: []const u8, bridge_source: []const u8) !void {
    var failed = false;
    if (extractStructBody(root_source, "c_api")) |c_api_body| {
        var c_api_decls = try collectPubDecls(allocator, c_api_body, false);
        defer c_api_decls.deinit();
        for (baseline_c_symbols) |sym| if (!isExternalCAbiSymbol(sym) and !c_api_decls.contains(sym)) {
            failed = true;
            std.debug.print("missing v0.1.4 nested c_api export: {s}\n", .{sym});
        };
        for (baseline_c_api_types) |sym| if (!c_api_decls.contains(sym)) {
            failed = true;
            std.debug.print("missing v0.1.4 nested c_api type: {s}\n", .{sym});
        };
    } else {
        failed = true;
        std.debug.print("missing v0.1.4 namespace struct: c_api\n", .{});
    }
    if (try checkNamespaceExports(allocator, root_source, "dispatch", &baseline_dispatch_exports)) failed = true;
    if (try checkNamespaceExports(allocator, root_source, "tsfn", &baseline_tsfn_exports)) failed = true;
    var bridge_decls = try collectPubDecls(allocator, bridge_source, true);
    defer bridge_decls.deinit();
    for ([_][]const u8{ "BridgeAtom", "BRIDGE_ATOM_NAMES", "BridgeAtomMatcher", "matchBridgeAtom" }) |sym| {
        if (!bridge_decls.contains(sym)) {
            failed = true;
            std.debug.print("missing v0.1.4 bridge_atoms export: {s}\n", .{sym});
        }
    }
    if (failed) return error.PolicyFailure;
}

pub fn checkRootExports(allocator: std.mem.Allocator, io: std.Io) !void {
    const source = try Dir.cwd().readFileAlloc(io, "src/root.zig", allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(source);
    try checkRootExportsSource(allocator, source);
    const bridge = try Dir.cwd().readFileAlloc(io, "src/abi/bridge_atoms.zig", allocator, .limited(1024 * 1024));
    defer allocator.free(bridge);
    try checkNestedExportsSource(allocator, source, bridge);
}

fn codeSliceBeforeComment(line: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "\\\\")) return line;
    var i: usize = 0;
    var in_string = false;
    while (i < line.len) : (i += 1) {
        if (in_string) {
            if (line[i] == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (line[i] == '"') {
                in_string = false;
            }
            continue;
        }
        if (line[i] == '"') {
            in_string = true;
        } else if (line[i] == '\'') {
            i += 1;
            while (i < line.len) : (i += 1) {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 1;
                } else if (line[i] == '\'') break;
            }
        } else if (line[i] == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return line[0..i];
        }
    }
    return line;
}

pub fn countNonCommentCAllocator(source: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = codeSliceBeforeComment(line);
        for ([_][]const u8{ "c_allocator", "raw_c_allocator" }) |needle| {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, code, pos, needle)) |at| {
                const before_ok = at == 0 or !(std.ascii.isAlphanumeric(code[at - 1]) or code[at - 1] == '_');
                const after_idx = at + needle.len;
                const after_ok = after_idx == code.len or !(std.ascii.isAlphanumeric(code[after_idx]) or code[after_idx] == '_');
                if (before_ok and after_ok) count += 1;
                pos = after_idx;
            }
        }
    }
    return count;
}

pub fn isTestSourceFileName(name: []const u8) bool {
    return std.mem.eql(u8, name, "tests.zig") or
        std.mem.eql(u8, name, "test.zig") or
        std.mem.endsWith(u8, name, "_test.zig") or
        std.mem.endsWith(u8, name, "_tests.zig");
}

pub fn checkAllocatorFileCount(rel_path: []const u8, count: usize) !void {
    if (count == 0) return;
    for (baseline_c_allocator_limits) |entry| {
        if (std.mem.eql(u8, entry.path, rel_path)) {
            if (count > entry.max) {
                std.debug.print("c_allocator count regressed in {s}: {d} > {d}\n", .{ rel_path, count, entry.max });
                return error.PolicyFailure;
            }
            return;
        }
    }
    std.debug.print("c_allocator introduced in unlisted internal file: {s} ({d})\n", .{ rel_path, count });
    return error.PolicyFailure;
}

fn scanAllocatorDir(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) !void {
    var dir = try Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
        defer allocator.free(child);
        switch (entry.kind) {
            .directory => {
                if (std.mem.eql(u8, entry.name, "vendor") or
                    std.mem.eql(u8, entry.name, ".zig-cache") or
                    std.mem.eql(u8, entry.name, "zig-out") or
                    std.mem.eql(u8, entry.name, "zig-pkg") or
                    std.mem.eql(u8, child, "src/tests")) continue;
                try scanAllocatorDir(allocator, io, child);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                if (isTestSourceFileName(entry.name)) continue;
                if (std.mem.eql(u8, child, "src/c_api.zig")) continue;
                const source = try Dir.cwd().readFileAlloc(io, child, allocator, .limited(8 * 1024 * 1024));
                defer allocator.free(source);
                try checkAllocatorFileCount(child, countNonCommentCAllocator(source));
            },
            else => {},
        }
    }
}

pub fn checkAllocatorRatchet(allocator: std.mem.Allocator, io: std.Io) !void {
    try scanAllocatorDir(allocator, io, "src");
    try scanAllocatorDir(allocator, io, "libs");
}
