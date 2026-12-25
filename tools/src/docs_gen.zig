//! Public C ABI documentation generator and drift checker.
//!
//! Parses the four public C headers under `include/` to generate `docs/c-abi-reference.md` and verifies that checked-in documentation stays synchronized with the public C ABI surface.
const std = @import("std");
const Dir = std.Io.Dir;

pub const reference_path = "docs/c-abi-reference.md";

pub const header_paths = [_][]const u8{
    "include/jsbay.h",
    "include/jsbay_sync.h",
    "include/jsbay_async.h",
    "include/jsbay_bytecode.h",
};

const EnumEntry = struct {
    name: []const u8,
    value: i64,
    expr: ?[]const u8 = null,
    comment: []const u8 = "",
};

const FuncDecl = struct {
    name: []const u8,
    signature: []const u8,
};

const HeaderCatalog = struct {
    path: []const u8,
    functions: []const FuncDecl,
};

const ParsedHeaders = struct {
    statuses: []const EnumEntry,
    value_kinds: []const EnumEntry,
    backends: []const EnumEntry,
    capabilities: []const EnumEntry,
    catalogs: []const HeaderCatalog,
    identifiers: std.StringHashMap(void),
};

const allowed_non_abi_idents = [_][]const u8{
    // Build and runtime environment variables documented in guides.
    "JSBAY_APPLE_SMOKE",
    "JSBAY_HERMESC",
    "JSBAY_ICU_LIB_DIR",
    "JSBAY_IOS_BUNDLE_ID",
    "JSBAY_IOS_DEVICE_ID",
    "JSBAY_IOS_ENTITLEMENTS",
    "JSBAY_IOS_PROVISIONING_PROFILE",
    "JSBAY_IOS_SIGNING_IDENTITY",
    "JSBAY_IOS_SIM_UDID",
    "JSBAY_LIBRARY",
    "JSBAY_LIBSTDCXX",
    "JSBAY_NODE_TESTING",
    "JSBAY_V8_ICU_DATA_PATH",
    "JSBAY_V8_INSTALL",
    // Test-only native fault hook exported by src/c_api.zig for host-isolation tests.
    "jsbay_test_trigger_native_fault",
    // Build/emulator labels in release and Android status docs.
    "jsbay_api34",
    "jsbay_build",
};

const allowed_non_abi_prefixes = [_][]const u8{
    "jsbay_qjs",
    "jsbay_jsc",
    "jsbay_apple_",
    "jsbay_harmony",
    "jsbay_dotnet",
    "jsbay_node",
    "jsbay_android",
    "jsbay_v8",
    "jsbay_escargot",
    "jsbay_hermes",
    "jsbay_jsvm",
};

pub fn generateReference(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var parsed = try parseAllHeaders(allocator, io);
    defer parsed.identifiers.deinit();
    return renderReferenceMarkdown(allocator, &parsed);
}

pub fn writeReference(allocator: std.mem.Allocator, io: std.Io) !void {
    const content = try generateReference(allocator, io);
    try Dir.cwd().writeFile(io, .{ .sub_path = reference_path, .data = content });
}

pub fn checkDrift(allocator: std.mem.Allocator, io: std.Io) !void {
    var parsed = try parseAllHeaders(allocator, io);
    defer parsed.identifiers.deinit();

    const expected = try renderReferenceMarkdown(allocator, &parsed);
    const actual = Dir.cwd().readFileAlloc(io, reference_path, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.File.stderr().writeStreamingAll(io, "missing generated documentation: docs/c-abi-reference.md (run: zig build tool -- generate-docs)\n");
            return error.DocumentationDrift;
        },
        else => return err,
    };
    if (!std.mem.eql(u8, actual, expected)) {
        try std.Io.File.stderr().writeStreamingAll(io, "generated documentation is out of date: docs/c-abi-reference.md (run: zig build tool -- generate-docs)\n");
        return error.DocumentationDrift;
    }

    var failed = false;
    if (try checkMarkdownFile(allocator, io, "README.md", &parsed.identifiers)) failed = true;

    var dir = try Dir.cwd().openDir(io, "docs", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        const path = try std.fmt.allocPrint(allocator, "docs/{s}", .{entry.name});
        if (try checkMarkdownFile(allocator, io, path, &parsed.identifiers)) failed = true;
    }

    if (failed) return error.DocumentationDrift;
}

fn checkMarkdownFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, header_idents: *const std.StringHashMap(void)) !bool {
    const content = try Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
    return checkMarkdownContent(allocator, io, path, content, header_idents);
}

fn checkMarkdownContent(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    content: []const u8,
    header_idents: *const std.StringHashMap(void),
) !bool {
    var failed = false;
    if (std.mem.indexOf(u8, content, "-Dbackends=") != null) {
        failed = true;
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(allocator, "stale multi-pack flag -Dbackends= in {s}\n", .{path}));
    }

    var reported = std.StringHashMap(void).init(allocator);
    defer reported.deinit();

    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        if (!isIdentStart(content[i])) continue;
        if (i > 0 and isIdentChar(content[i - 1])) continue;
        const start = i;
        while (i < content.len and isIdentChar(content[i])) : (i += 1) {}
        const token = content[start..i];
        if (!std.mem.startsWith(u8, token, "jsbay_") and !std.mem.startsWith(u8, token, "JSBAY_")) continue;

        // Ignore header filenames such as jsbay_async.h, jsbay_sync.h, jsbay_bytecode.h.
        if (i + 1 < content.len and content[i] == '.' and content[i + 1] == 'h') continue;
        // Ignore family prefixes such as jsbay_local_* or JSBAY_LOCAL_*.
        if (token[token.len - 1] == '_') continue;
        if (isAllowedNonAbiIdent(token)) continue;
        if (header_idents.contains(token)) continue;
        if (reported.contains(token)) continue;
        try reported.put(token, {});
        failed = true;
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(allocator, "stale C ABI identifier in {s}: {s}\n", .{ path, token }));
    }
    return failed;
}

fn isAllowedNonAbiIdent(token: []const u8) bool {
    for (allowed_non_abi_idents) |allowed| {
        if (std.mem.eql(u8, token, allowed)) return true;
    }
    for (allowed_non_abi_prefixes) |prefix| {
        if (std.mem.startsWith(u8, token, prefix)) return true;
    }
    return false;
}

fn parseAllHeaders(allocator: std.mem.Allocator, io: std.Io) !ParsedHeaders {
    var identifiers = std.StringHashMap(void).init(allocator);
    errdefer identifiers.deinit();

    var catalogs: std.ArrayList(HeaderCatalog) = .empty;
    var main_header: []const u8 = "";

    for (header_paths) |path| {
        const content = try Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
        if (std.mem.eql(u8, path, "include/jsbay.h")) main_header = content;
        try collectHeaderIdentifiers(content, &identifiers);
        const funcs = try parseHeaderFunctions(allocator, content);
        try catalogs.append(allocator, .{ .path = path, .functions = funcs });
    }

    const statuses = try parseTypedefEnum(allocator, main_header, "jsbay_status_t");
    const value_kinds = try parseTypedefEnum(allocator, main_header, "jsbay_value_kind_t");
    const backends = try parseTypedefEnum(allocator, main_header, "jsbay_backend_t");
    const capabilities = try parseCapabilityEnum(allocator, main_header);

    return .{
        .statuses = statuses,
        .value_kinds = value_kinds,
        .backends = backends,
        .capabilities = capabilities,
        .catalogs = try catalogs.toOwnedSlice(allocator),
        .identifiers = identifiers,
    };
}

fn collectHeaderIdentifiers(content: []const u8, out: *std.StringHashMap(void)) !void {
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        if (!isIdentStart(content[i])) continue;
        if (i > 0 and isIdentChar(content[i - 1])) continue;
        const start = i;
        while (i < content.len and isIdentChar(content[i])) : (i += 1) {}
        const token = content[start..i];
        if (std.mem.startsWith(u8, token, "jsbay_") or std.mem.startsWith(u8, token, "JSBAY_")) {
            try out.put(token, {});
        }
    }
}

fn parseTypedefEnum(allocator: std.mem.Allocator, content: []const u8, enum_name: []const u8) ![]const EnumEntry {
    const suffix = try std.fmt.allocPrint(allocator, "}} {s};", .{enum_name});
    const end_pos = std.mem.indexOf(u8, content, suffix) orelse return error.HeaderParseFailed;
    const prefix = content[0..end_pos];
    const start_pos = std.mem.lastIndexOf(u8, prefix, "typedef enum {") orelse return error.HeaderParseFailed;
    const body = prefix[start_pos + "typedef enum {".len ..];
    const stripped = try stripComments(allocator, body);
    return parseEnumBody(allocator, stripped);
}

fn parseEnumBody(allocator: std.mem.Allocator, body: []const u8) ![]const EnumEntry {
    var entries: std.ArrayList(EnumEntry) = .empty;
    var next_value: i64 = 0;
    var parts = std.mem.splitScalar(u8, body, ',');
    while (parts.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t\r\n");
        if (part.len == 0) continue;
        if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
            const name = std.mem.trim(u8, part[0..eq], " \t\r\n");
            const rhs = std.mem.trim(u8, part[eq + 1 ..], " \t\r\n");
            const val = std.fmt.parseInt(i64, rhs, 0) catch return error.HeaderParseFailed;
            try entries.append(allocator, .{ .name = name, .value = val });
            next_value = val + 1;
        } else {
            try entries.append(allocator, .{ .name = part, .value = next_value });
            next_value += 1;
        }
    }
    return try entries.toOwnedSlice(allocator);
}

fn parseCapabilityEnum(allocator: std.mem.Allocator, content: []const u8) ![]const EnumEntry {
    const anchor = std.mem.indexOf(u8, content, "JSBAY_CAP_HEAP_STACK_LIMIT") orelse return error.HeaderParseFailed;
    const start_pos = std.mem.lastIndexOf(u8, content[0..anchor], "enum {") orelse return error.HeaderParseFailed;
    const end_pos = std.mem.indexOfPos(u8, content, anchor, "};") orelse return error.HeaderParseFailed;
    const body = content[start_pos + "enum {".len .. end_pos];

    var entries: std.ArrayList(EnumEntry) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "JSBAY_CAP_")) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const comma = std.mem.indexOfScalarPos(u8, line, eq, ',') orelse continue;
        const name = std.mem.trim(u8, line[0..eq], " \t");
        const expr = std.mem.trim(u8, line[eq + 1 .. comma], " \t");
        var comment: []const u8 = "";
        if (std.mem.indexOfPos(u8, line, comma, "/*")) |c_start| {
            if (std.mem.indexOfPos(u8, line, c_start + 2, "*/")) |c_end| {
                comment = std.mem.trim(u8, line[c_start + 2 .. c_end], " \t");
            }
        }
        try entries.append(allocator, .{ .name = name, .value = 0, .expr = expr, .comment = comment });
    }
    return try entries.toOwnedSlice(allocator);
}

fn parseHeaderFunctions(allocator: std.mem.Allocator, content: []const u8) ![]const FuncDecl {
    const stripped = try stripComments(allocator, content);
    var cleaned: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, stripped, '\n');
    while (lines.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (std.mem.startsWith(u8, trimmed, "extern \"C\"")) continue;
        try cleaned.appendSlice(allocator, trimmed);
        try cleaned.append(allocator, ' ');
    }

    var funcs: std.ArrayList(FuncDecl) = .empty;
    const text = cleaned.items;
    var i: usize = 0;
    var brace_depth: usize = 0;
    var stmt_start: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '{') {
            brace_depth += 1;
            continue;
        }
        if (ch == '}') {
            if (brace_depth > 0) brace_depth -= 1;
            if (brace_depth == 0) stmt_start = i + 1;
            continue;
        }
        if (ch == ';' and brace_depth == 0) {
            const raw_stmt = std.mem.trim(u8, text[stmt_start..i], " \t\r\n");
            stmt_start = i + 1;
            if (try extractFunctionDecl(allocator, raw_stmt)) |decl| {
                try funcs.append(allocator, decl);
            }
        }
    }
    return try funcs.toOwnedSlice(allocator);
}

fn extractFunctionDecl(allocator: std.mem.Allocator, raw_stmt: []const u8) !?FuncDecl {
    if (raw_stmt.len == 0) return null;
    if (std.mem.startsWith(u8, raw_stmt, "typedef ")) return null;
    if (std.mem.startsWith(u8, raw_stmt, "static ")) return null;
    if (std.mem.startsWith(u8, raw_stmt, "enum ")) return null;
    if (std.mem.startsWith(u8, raw_stmt, "struct ")) return null;

    const paren = std.mem.indexOfScalar(u8, raw_stmt, '(') orelse return null;
    if (raw_stmt[raw_stmt.len - 1] != ')') return null;

    const before_paren = std.mem.trimEnd(u8, raw_stmt[0..paren], " \t");
    var name_start = before_paren.len;
    while (name_start > 0 and isIdentChar(before_paren[name_start - 1])) : (name_start -= 1) {}
    const name = before_paren[name_start..];
    if (!std.mem.startsWith(u8, name, "jsbay_")) return null;
    // Skip function pointer declarations.
    if (name_start > 0 and before_paren[name_start - 1] == '*') return null;

    const normalized = try normalizeWhitespace(allocator, raw_stmt);
    return .{ .name = name, .signature = normalized };
}

fn normalizeWhitespace(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_space = false;
    for (input) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (!in_space and out.items.len > 0) {
                try out.append(allocator, ' ');
                in_space = true;
            }
        } else {
            try out.append(allocator, ch);
            in_space = false;
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn stripComments(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (i + 1 < input.len and input[i] == '/' and input[i + 1] == '*') {
            i += 2;
            while (i + 1 < input.len and !(input[i] == '*' and input[i + 1] == '/')) : (i += 1) {
                if (input[i] == '\n') try out.append(allocator, '\n');
            }
            if (i + 1 < input.len) i += 2;
        } else if (i + 1 < input.len and input[i] == '/' and input[i + 1] == '/') {
            i += 2;
            while (i < input.len and input[i] != '\n') : (i += 1) {}
        } else {
            try out.append(allocator, input[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn renderReferenceMarkdown(allocator: std.mem.Allocator, parsed: *const ParsedHeaders) ![]u8 {
    var out: std.ArrayList(u8) = .empty;

    try out.appendSlice(allocator, "# Public C ABI reference\n\n");
    try out.appendSlice(allocator, "This file is generated directly from `include/jsbay.h`, `include/jsbay_sync.h`, `include/jsbay_async.h`, and `include/jsbay_bytecode.h` by `zig build tool -- generate-docs` and verified by `zig build tool -- check-docs`. Do not edit it by hand.\n\n");

    try out.appendSlice(allocator, "## Status codes (`jsbay_status_t`)\n\n");
    try out.appendSlice(allocator, "| Symbol | Value |\n| --- | ---: |\n");
    for (parsed.statuses) |entry| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{d}` |\n", .{ entry.name, entry.value }));
    }

    try out.appendSlice(allocator, "\n## Value kinds (`jsbay_value_kind_t`)\n\n");
    try out.appendSlice(allocator, "| Symbol | Value |\n| --- | ---: |\n");
    for (parsed.value_kinds) |entry| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{d}` |\n", .{ entry.name, entry.value }));
    }

    try out.appendSlice(allocator, "\n## Backends (`jsbay_backend_t`)\n\n");
    try out.appendSlice(allocator, "| Symbol | Value |\n| --- | ---: |\n");
    for (parsed.backends) |entry| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{d}` |\n", .{ entry.name, entry.value }));
    }

    try out.appendSlice(allocator, "\n## Capability flags\n\n");
    try out.appendSlice(allocator, "| Flag | Bit expression | Header description |\n| --- | --- | --- |\n");
    for (parsed.capabilities) |entry| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | {s} |\n", .{ entry.name, entry.expr orelse "", entry.comment }));
    }

    var total_funcs: usize = 0;
    for (parsed.catalogs) |cat| total_funcs += cat.functions.len;
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Exported functions ({d} total)\n", .{total_funcs}));

    for (parsed.catalogs) |cat| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n### `{s}` ({d})\n\n", .{ cat.path, cat.functions.len }));
        try out.appendSlice(allocator, "| Function | Signature |\n| --- | --- |\n");
        for (cat.functions) |func| {
            try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` |\n", .{ func.name, func.signature }));
        }
    }

    return try out.toOwnedSlice(allocator);
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

test "docs_gen: parses enums, capabilities, and multi-line function declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const sample =
        \\typedef enum {
        \\    JSBAY_OK = 0, JSBAY_EXCEPTION,
        \\} jsbay_status_t;
        \\enum {
        \\    JSBAY_CAP_HEAP_STACK_LIMIT = 1u << 0, /* heap limit */
        \\};
        \\typedef void (*jsbay_log_handler_t)(int x);
        \\static inline int jsbay_helper(int x) { return x; }
        \\jsbay_status_t jsbay_engine_create(
        \\    const void *options,
        \\    void *out_engine
        \\);
    ;

    const statuses = try parseTypedefEnum(allocator, sample, "jsbay_status_t");
    try std.testing.expectEqual(@as(usize, 2), statuses.len);
    try std.testing.expectEqualStrings("JSBAY_OK", statuses[0].name);
    try std.testing.expectEqual(@as(i64, 0), statuses[0].value);
    try std.testing.expectEqualStrings("JSBAY_EXCEPTION", statuses[1].name);
    try std.testing.expectEqual(@as(i64, 1), statuses[1].value);

    const caps = try parseCapabilityEnum(allocator, sample);
    try std.testing.expectEqual(@as(usize, 1), caps.len);
    try std.testing.expectEqualStrings("JSBAY_CAP_HEAP_STACK_LIMIT", caps[0].name);
    try std.testing.expectEqualStrings("1u << 0", caps[0].expr.?);
    try std.testing.expectEqualStrings("heap limit", caps[0].comment);

    const funcs = try parseHeaderFunctions(allocator, sample);
    try std.testing.expectEqual(@as(usize, 1), funcs.len);
    try std.testing.expectEqualStrings("jsbay_engine_create", funcs[0].name);
    try std.testing.expectEqualStrings("jsbay_status_t jsbay_engine_create( const void *options, void *out_engine )", funcs[0].signature);
}

test "docs_gen: flags stale identifiers and removed -Dbackends= flag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var idents = std.StringHashMap(void).init(allocator);
    try idents.put("jsbay_engine_create", {});
    try idents.put("JSBAY_OK", {});

    try std.testing.expect(!(try checkMarkdownContent(allocator, std.testing.io, "ok.md", "Call `jsbay_engine_create` and check `JSBAY_OK`, see `jsbay_async.h` and `JSBAY_V8_INSTALL`.", &idents)));
    try std.testing.expect(try checkMarkdownContent(allocator, std.testing.io, "stale_fn.md", "Call `jsbay_engine_create_with_options`.", &idents));
    try std.testing.expect(try checkMarkdownContent(allocator, std.testing.io, "stale_flag.md", "Build with `-Dbackends=quickjs_ng,jsc`.", &idents));
}
