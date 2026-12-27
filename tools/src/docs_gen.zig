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

const checked_markdown_paths = [_][]const u8{
    "README.md",
    "AGENTS.md",
    "CONTRIBUTING.md",
    "sdk/QUALITY.md",
    "sdk/android/README.md",
    "sdk/apple/README.md",
    "sdk/dotnet/README.md",
    "sdk/harmony/README.md",
    "sdk/node/README.md",
    "tests/README.md",
};

const EnumEntry = struct {
    name: []const u8,
    value: i64,
    expr: ?[]const u8 = null,
    comment: []const u8 = "",
};

const NamedEnum = struct {
    header_path: []const u8,
    name: []const u8,
    entries: []const EnumEntry,
};

const HandleDecl = struct {
    header_path: []const u8,
    name: []const u8,
    underlying: []const u8,
};

const StructDecl = struct {
    header_path: []const u8,
    name: []const u8,
    fields: []const u8,
};

const FuncDecl = struct {
    name: []const u8,
    signature: []const u8,
};

const CallbackDecl = struct {
    header_path: []const u8,
    name: []const u8,
    signature: []const u8,
};

const MacroDecl = struct {
    header_path: []const u8,
    name: []const u8,
    value: []const u8,
};

const InlineHelperDecl = struct {
    header_path: []const u8,
    name: []const u8,
    signature: []const u8,
};

const HeaderCatalog = struct {
    path: []const u8,
    functions: []const FuncDecl,
};

const ParsedHeaders = struct {
    enums: []const NamedEnum,
    capabilities: []const EnumEntry,
    call_flags: []const EnumEntry,
    handles: []const HandleDecl,
    structs: []const StructDecl,
    callbacks: []const CallbackDecl,
    macros: []const MacroDecl,
    inline_helpers: []const InlineHelperDecl,
    catalogs: []const HeaderCatalog,
    identifiers: std.StringHashMap(void),
};

const allowed_non_abi_idents = [_][]const u8{
    // Build and runtime environment variables documented in guides and SDK READMEs.
    "JSBAY_APPLE_BACKEND",
    "JSBAY_APPLE_SMOKE",
    "JSBAY_DOTNET_ARTIFACTS",
    "JSBAY_FORCE_IOS_ZIG_CONSUMER",
    "JSBAY_HARMONY_NODE",
    "JSBAY_HERMESC",
    "JSBAY_ICU_LIB_DIR",
    "JSBAY_IOS_BUNDLE_ID",
    "JSBAY_IOS_DEVICE_ID",
    "JSBAY_IOS_ENTITLEMENTS",
    "JSBAY_IOS_PROVISIONING_PROFILE",
    "JSBAY_IOS_SIGNING_IDENTITY",
    "JSBAY_IOS_SIM_UDID",
    "JSBAY_JNI_LIBS",
    "JSBAY_LIBRARY",
    "JSBAY_LIBSTDCXX",
    "JSBAY_NODE_ADDON",
    "JSBAY_NODE_EMBEDDED",
    "JSBAY_NODE_RELEASE_ADDON",
    "JSBAY_NODE_TESTING",
    "JSBAY_QUALITY_CACHE",
    "JSBAY_SKIP_IOS_ZIG_CONSUMER",
    "JSBAY_SOURCE_ROOT",
    "JSBAY_V8_ICU_DATA_PATH",
    "JSBAY_V8_INSTALL",
    "JSBAY_WITH_JSVM",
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
    for (checked_markdown_paths) |path| {
        if (try checkMarkdownFile(allocator, io, path, &parsed.identifiers)) failed = true;
    }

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

fn isMigrationDoc(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "docs/migration-") and std.mem.endsWith(u8, path, ".md");
}

fn nextTablePipe(line: []const u8, start: usize) ?usize {
    var i = start;
    while (i < line.len) : (i += 1) {
        if (line[i] == '|') return i;
        if (line[i] == '\\') i += 1;
    }
    return null;
}

fn leadingIndentCols(raw_line: []const u8) usize {
    var cols: usize = 0;
    for (raw_line) |ch| switch (ch) {
        ' ' => cols += 1,
        '\t' => cols += 4 - (cols % 4),
        else => break,
    };
    return cols;
}

fn isTableDelimiterCell(raw_cell: []const u8) bool {
    var cell = std.mem.trim(u8, raw_cell, " \t");
    if (cell.len == 0) return false;
    if (cell[0] == ':') cell = cell[1..];
    if (cell.len > 0 and cell[cell.len - 1] == ':') cell = cell[0 .. cell.len - 1];
    if (cell.len == 0) return false;
    for (cell) |ch| {
        if (ch != '-') return false;
    }
    return true;
}

fn isTableSeparatorRow(line: []const u8) bool {
    if (line.len == 0 or line[0] != '|') return false;
    var pos: usize = 1;
    var cells: usize = 0;
    while (pos <= line.len) {
        const next = nextTablePipe(line, pos);
        const end = next orelse line.len;
        const cell = line[pos..end];
        if (next == null and std.mem.trim(u8, cell, " \t").len == 0) break;
        if (!isTableDelimiterCell(cell)) return false;
        cells += 1;
        if (next == null) break;
        pos = end + 1;
    }
    return cells >= 2;
}

fn isLegacyHeaderRow(line: []const u8) bool {
    if (line.len == 0 or line[0] != '|') return false;
    const boundary = nextTablePipe(line, 1) orelse return false;
    const end = nextTablePipe(line, boundary + 1) orelse line.len;
    const first = std.mem.trim(u8, line[1..boundary], " \t");
    const second = std.mem.trim(u8, line[boundary + 1 .. end], " \t");
    return std.mem.eql(u8, first, "0.1.5") and std.mem.eql(u8, second, "0.2.0");
}

// Exempt old API names only in the first column of the migration table.
fn maskMigrationLegacyColumn(allocator: std.mem.Allocator, content: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    var fence: []const u8 = "";
    var pending_table_header = false;
    var in_legacy_table = false;
    while (lines.next()) |raw_line| {
        const no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        const indent = leadingIndentCols(no_cr);
        const line = std.mem.trim(u8, no_cr, " \t");
        if (fence.len != 0) {
            if (indent < 4 and std.mem.startsWith(u8, line, fence) and std.mem.trim(u8, line, fence[0..1]).len == 0) fence = "";
            continue;
        }
        if (indent >= 4) {
            pending_table_header = false;
            in_legacy_table = false;
            continue;
        }
        if (line.len == 0 or line[0] != '|') {
            pending_table_header = false;
            in_legacy_table = false;
            if (line.len >= 3 and (line[0] == '`' or line[0] == '~')) {
                const rest = std.mem.trimStart(u8, line, line[0..1]);
                const marker = line[0 .. line.len - rest.len];
                if (marker.len >= 3) fence = marker;
            }
            continue;
        }
        if (pending_table_header) {
            pending_table_header = false;
            if (isTableSeparatorRow(line)) {
                in_legacy_table = true;
                continue;
            }
        }
        if (!in_legacy_table) {
            pending_table_header = isLegacyHeaderRow(line);
            continue;
        }
        const boundary = nextTablePipe(line, 1) orelse continue;
        const offset = @intFromPtr(line.ptr) - @intFromPtr(content.ptr);
        @memset(out[offset + 1 .. offset + boundary], ' ');
    }
    return out;
}

fn checkMarkdownContent(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    raw_content: []const u8,
    header_idents: *const std.StringHashMap(void),
) !bool {
    const content = if (isMigrationDoc(path)) try maskMigrationLegacyColumn(allocator, raw_content) else raw_content;
    var failed = false;
    if (std.mem.indexOf(u8, raw_content, "-Dbackends=") != null) {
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

    var enums: std.ArrayList(NamedEnum) = .empty;
    var handles: std.ArrayList(HandleDecl) = .empty;
    var structs: std.ArrayList(StructDecl) = .empty;
    var callbacks: std.ArrayList(CallbackDecl) = .empty;
    var macros: std.ArrayList(MacroDecl) = .empty;
    var inline_helpers: std.ArrayList(InlineHelperDecl) = .empty;
    var catalogs: std.ArrayList(HeaderCatalog) = .empty;
    var main_header: []const u8 = "";

    for (header_paths) |path| {
        const content = try Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
        if (std.mem.eql(u8, path, "include/jsbay.h")) main_header = content;
        try collectHeaderIdentifiers(allocator, content, &identifiers);
        try parseAllTypedefEnums(allocator, path, content, &enums);
        try parseHandleTypedefs(allocator, path, content, &handles);
        try parseTypedefStructs(allocator, path, content, &structs);
        try parseCallbackTypedefs(allocator, path, content, &callbacks);
        try parseConstantMacros(allocator, path, content, &macros);
        try parseInlineHelpers(allocator, path, content, &inline_helpers);
        const funcs = try parseHeaderFunctions(allocator, content);
        try catalogs.append(allocator, .{ .path = path, .functions = funcs });
    }

    const capabilities = try parseFlagEnum(allocator, main_header, "JSBAY_CAP_");
    const call_flags = try parseFlagEnum(allocator, main_header, "JSBAY_CALL_FLAG_");

    return .{
        .enums = try enums.toOwnedSlice(allocator),
        .capabilities = capabilities,
        .call_flags = call_flags,
        .handles = try handles.toOwnedSlice(allocator),
        .structs = try structs.toOwnedSlice(allocator),
        .callbacks = try callbacks.toOwnedSlice(allocator),
        .macros = try macros.toOwnedSlice(allocator),
        .inline_helpers = try inline_helpers.toOwnedSlice(allocator),
        .catalogs = try catalogs.toOwnedSlice(allocator),
        .identifiers = identifiers,
    };
}

fn isIgnoredHeaderIdentifier(token: []const u8) bool {
    if (std.mem.startsWith(u8, token, "jsbay_static_assert_")) return true;
    return std.mem.eql(u8, token, "JSBAY_H") or
        std.mem.eql(u8, token, "JSBAY_SYNC_H") or
        std.mem.eql(u8, token, "JSBAY_ASYNC_H") or
        std.mem.eql(u8, token, "JSBAY_BYTECODE_H");
}

fn collectHeaderIdentifiers(allocator: std.mem.Allocator, content: []const u8, out: *std.StringHashMap(void)) !void {
    const stripped = try stripComments(allocator, content);
    var i: usize = 0;
    while (i < stripped.len) : (i += 1) {
        if (!isIdentStart(stripped[i])) continue;
        if (i > 0 and isIdentChar(stripped[i - 1])) continue;
        const start = i;
        while (i < stripped.len and isIdentChar(stripped[i])) : (i += 1) {}
        const token = stripped[start..i];
        if ((std.mem.startsWith(u8, token, "jsbay_") or std.mem.startsWith(u8, token, "JSBAY_")) and
            !isIgnoredHeaderIdentifier(token))
        {
            try out.put(token, {});
        }
    }
}

fn parseCallbackTypedefs(
    allocator: std.mem.Allocator,
    header_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(CallbackDecl),
) !void {
    const stripped = try stripComments(allocator, content);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, stripped, pos, "typedef ")) |start| {
        const semi = std.mem.indexOfScalarPos(u8, stripped, start, ';') orelse break;
        const stmt = std.mem.trim(u8, stripped[start..semi], " \t\r\n");
        pos = semi + 1;
        if (std.mem.indexOf(u8, stmt, "(*jsbay_")) |ptr_idx| {
            const name_start = ptr_idx + 2;
            var name_end = name_start;
            while (name_end < stmt.len and isIdentChar(stmt[name_end])) : (name_end += 1) {}
            const name = stmt[name_start..name_end];
            const sig = try normalizeWhitespace(allocator, stmt);
            try out.append(allocator, .{
                .header_path = header_path,
                .name = name,
                .signature = sig,
            });
        }
    }
}

fn parseConstantMacros(
    allocator: std.mem.Allocator,
    header_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(MacroDecl),
) !void {
    const stripped = try stripComments(allocator, content);
    var lines = std.mem.splitScalar(u8, stripped, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "#define ")) continue;
        const rest = std.mem.trimStart(u8, line["#define ".len..], " \t");
        if (!std.mem.startsWith(u8, rest, "JSBAY_")) continue;
        var name_end: usize = 0;
        while (name_end < rest.len and isIdentChar(rest[name_end])) : (name_end += 1) {}
        const name = rest[0..name_end];
        if (isIgnoredHeaderIdentifier(name)) continue;
        const val = std.mem.trim(u8, rest[name_end..], " \t");
        if (val.len == 0) continue;
        try out.append(allocator, .{
            .header_path = header_path,
            .name = name,
            .value = val,
        });
    }
}

fn parseInlineHelpers(
    allocator: std.mem.Allocator,
    header_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(InlineHelperDecl),
) !void {
    const stripped = try stripComments(allocator, content);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, stripped, pos, "static inline ")) |start| {
        const brace = std.mem.indexOfScalarPos(u8, stripped, start, '{') orelse break;
        const sig_raw = std.mem.trim(u8, stripped[start..brace], " \t\r\n");
        pos = brace + 1;
        const paren = std.mem.indexOfScalar(u8, sig_raw, '(') orelse continue;
        const before_paren = std.mem.trimEnd(u8, sig_raw[0..paren], " \t");
        var name_start = before_paren.len;
        while (name_start > 0 and isIdentChar(before_paren[name_start - 1])) : (name_start -= 1) {}
        const name = before_paren[name_start..];
        if (!std.mem.startsWith(u8, name, "JSBAY_") and !std.mem.startsWith(u8, name, "jsbay_")) continue;
        const sig = try normalizeWhitespace(allocator, sig_raw);
        try out.append(allocator, .{
            .header_path = header_path,
            .name = name,
            .signature = sig,
        });
    }
}

fn parseAllTypedefEnums(
    allocator: std.mem.Allocator,
    header_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(NamedEnum),
) !void {
    const stripped = try stripComments(allocator, content);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, stripped, pos, "typedef enum {")) |start| {
        const body_start = start + "typedef enum {".len;
        const close_brace = std.mem.indexOfScalarPos(u8, stripped, body_start, '}') orelse return error.HeaderParseFailed;
        const semi = std.mem.indexOfScalarPos(u8, stripped, close_brace, ';') orelse return error.HeaderParseFailed;
        const name = std.mem.trim(u8, stripped[close_brace + 1 .. semi], " \t\r\n");
        const body = stripped[body_start..close_brace];
        const entries = try parseEnumBody(allocator, body);
        try out.append(allocator, .{
            .header_path = header_path,
            .name = name,
            .entries = entries,
        });
        pos = semi + 1;
    }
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

fn parseFlagEnum(allocator: std.mem.Allocator, content: []const u8, prefix: []const u8) ![]const EnumEntry {
    const anchor = std.mem.indexOf(u8, content, prefix) orelse return error.HeaderParseFailed;
    const start_pos = std.mem.lastIndexOf(u8, content[0..anchor], "enum {") orelse return error.HeaderParseFailed;
    const end_pos = std.mem.indexOfPos(u8, content, anchor, "};") orelse return error.HeaderParseFailed;
    const body = content[start_pos + "enum {".len .. end_pos];

    var entries: std.ArrayList(EnumEntry) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, prefix)) continue;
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

fn parseHandleTypedefs(
    allocator: std.mem.Allocator,
    header_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(HandleDecl),
) !void {
    const stripped = try stripComments(allocator, content);
    var lines = std.mem.splitScalar(u8, stripped, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "typedef uint64_t jsbay_")) continue;
        const semi = std.mem.indexOfScalar(u8, line, ';') orelse continue;
        const name = std.mem.trim(u8, line["typedef uint64_t ".len..semi], " \t");
        try out.append(allocator, .{
            .header_path = header_path,
            .name = name,
            .underlying = "uint64_t",
        });
    }
}

fn parseTypedefStructs(
    allocator: std.mem.Allocator,
    header_path: []const u8,
    content: []const u8,
    out: *std.ArrayList(StructDecl),
) !void {
    const stripped = try stripComments(allocator, content);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, stripped, pos, "typedef struct {")) |start| {
        const body_start = start + "typedef struct {".len;
        const close_brace = std.mem.indexOfScalarPos(u8, stripped, body_start, '}') orelse return error.HeaderParseFailed;
        const semi = std.mem.indexOfScalarPos(u8, stripped, close_brace, ';') orelse return error.HeaderParseFailed;
        const name = std.mem.trim(u8, stripped[close_brace + 1 .. semi], " \t\r\n");
        const fields = try normalizeWhitespace(allocator, stripped[body_start..close_brace]);
        try out.append(allocator, .{
            .header_path = header_path,
            .name = name,
            .fields = fields,
        });
        pos = semi + 1;
    }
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
    return std.mem.trimEnd(u8, try out.toOwnedSlice(allocator), " ");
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
    try out.appendSlice(allocator, "This file is generated directly from `include/jsbay.h`, `include/jsbay_sync.h`, `include/jsbay_async.h`, and `include/jsbay_bytecode.h` by `zig build tool -- generate-docs` and verified by `zig build tool -- check-docs`. Do not edit it by hand.\n");

    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Opaque handle types ({d})\n\n", .{parsed.handles.len}));
    try out.appendSlice(allocator, "| Type | Underlying | Header |\n| --- | --- | --- |\n");
    for (parsed.handles) |h| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | `{s}` |\n", .{ h.name, h.underlying, h.header_path }));
    }

    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Public enumerations ({d})\n", .{parsed.enums.len}));
    for (parsed.enums) |named| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n### `{s}` (`{s}`)\n\n", .{ named.name, named.header_path }));
        try out.appendSlice(allocator, "| Symbol | Value |\n| --- | ---: |\n");
        for (named.entries) |entry| {
            try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{d}` |\n", .{ entry.name, entry.value }));
        }
    }

    try out.appendSlice(allocator, "\n## Capability flags\n\n");
    try out.appendSlice(allocator, "| Flag | Bit expression | Header description |\n| --- | --- | --- |\n");
    for (parsed.capabilities) |entry| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | {s} |\n", .{ entry.name, entry.expr orelse "", entry.comment }));
    }

    try out.appendSlice(allocator, "\n## Call flags\n\n");
    try out.appendSlice(allocator, "| Flag | Bit expression |\n| --- | --- |\n");
    for (parsed.call_flags) |entry| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` |\n", .{ entry.name, entry.expr orelse "" }));
    }

    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Public structs ({d})\n\n", .{parsed.structs.len}));
    try out.appendSlice(allocator, "| Type | Header | Fields |\n| --- | --- | --- |\n");
    for (parsed.structs) |st| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | `{s}` |\n", .{ st.name, st.header_path, st.fields }));
    }

    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Callback types ({d})\n\n", .{parsed.callbacks.len}));
    try out.appendSlice(allocator, "| Type | Header | Signature |\n| --- | --- | --- |\n");
    for (parsed.callbacks) |cb| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | `{s}` |\n", .{ cb.name, cb.header_path, cb.signature }));
    }

    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Constants and sentinel macros ({d})\n\n", .{parsed.macros.len}));
    try out.appendSlice(allocator, "| Macro | Header | Value |\n| --- | --- | --- |\n");
    for (parsed.macros) |mc| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | `{s}` |\n", .{ mc.name, mc.header_path, mc.value }));
    }

    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n## Inline local-value helpers ({d})\n\n", .{parsed.inline_helpers.len}));
    try out.appendSlice(allocator, "| Helper | Header | Signature |\n| --- | --- | --- |\n");
    for (parsed.inline_helpers) |ih| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| `{s}` | `{s}` | `{s}` |\n", .{ ih.name, ih.header_path, ih.signature }));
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

test "docs_gen: parses enums, flags, handles, structs, and multi-line function declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const sample =
        \\typedef uint64_t jsbay_engine_t;
        \\typedef enum {
        \\    JSBAY_OK = 0, JSBAY_EXCEPTION,
        \\} jsbay_status_t;
        \\enum {
        \\    JSBAY_CAP_HEAP_STACK_LIMIT = 1u << 0, /* heap limit */
        \\};
        \\enum {
        \\    JSBAY_CALL_FLAG_SLOPPY_THIS = 1u << 0,
        \\};
        \\typedef struct {
        \\    uint32_t struct_size;
        \\    uint64_t max_heap_size;
        \\} jsbay_engine_options_t;
        \\typedef void (*jsbay_log_handler_t)(int x);
        \\static inline int jsbay_helper(int x) { return x; }
        \\jsbay_status_t jsbay_engine_create(
        \\    const void *options,
        \\    void *out_engine
        \\);
    ;

    var enums: std.ArrayList(NamedEnum) = .empty;
    try parseAllTypedefEnums(allocator, "include/jsbay.h", sample, &enums);
    try std.testing.expectEqual(@as(usize, 1), enums.items.len);
    try std.testing.expectEqualStrings("jsbay_status_t", enums.items[0].name);
    try std.testing.expectEqual(@as(usize, 2), enums.items[0].entries.len);
    try std.testing.expectEqualStrings("JSBAY_OK", enums.items[0].entries[0].name);
    try std.testing.expectEqual(@as(i64, 0), enums.items[0].entries[0].value);
    try std.testing.expectEqualStrings("JSBAY_EXCEPTION", enums.items[0].entries[1].name);
    try std.testing.expectEqual(@as(i64, 1), enums.items[0].entries[1].value);

    const caps = try parseFlagEnum(allocator, sample, "JSBAY_CAP_");
    try std.testing.expectEqual(@as(usize, 1), caps.len);
    try std.testing.expectEqualStrings("JSBAY_CAP_HEAP_STACK_LIMIT", caps[0].name);
    try std.testing.expectEqualStrings("1u << 0", caps[0].expr.?);
    try std.testing.expectEqualStrings("heap limit", caps[0].comment);

    const call_flags = try parseFlagEnum(allocator, sample, "JSBAY_CALL_FLAG_");
    try std.testing.expectEqual(@as(usize, 1), call_flags.len);
    try std.testing.expectEqualStrings("JSBAY_CALL_FLAG_SLOPPY_THIS", call_flags[0].name);

    var handles: std.ArrayList(HandleDecl) = .empty;
    try parseHandleTypedefs(allocator, "include/jsbay.h", sample, &handles);
    try std.testing.expectEqual(@as(usize, 1), handles.items.len);
    try std.testing.expectEqualStrings("jsbay_engine_t", handles.items[0].name);

    var structs: std.ArrayList(StructDecl) = .empty;
    try parseTypedefStructs(allocator, "include/jsbay.h", sample, &structs);
    try std.testing.expectEqual(@as(usize, 1), structs.items.len);
    try std.testing.expectEqualStrings("jsbay_engine_options_t", structs.items[0].name);
    try std.testing.expectEqualStrings("uint32_t struct_size; uint64_t max_heap_size;", structs.items[0].fields);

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

    // Verify comments, include guards, and static asserts do not whitelist stale identifiers.
    var header_idents = std.StringHashMap(void).init(allocator);
    try collectHeaderIdentifiers(allocator, "#define JSBAY_H\n/* jsbay_value_new_string */\ntypedef char jsbay_static_assert_f64_size_[1];\njsbay_status_t jsbay_engine_create(void);\n", &header_idents);
    try std.testing.expect(!header_idents.contains("jsbay_value_new_string"));
    try std.testing.expect(!header_idents.contains("JSBAY_H"));
    try std.testing.expect(!header_idents.contains("jsbay_static_assert_f64_size_"));
    try std.testing.expect(header_idents.contains("jsbay_engine_create"));

    try std.testing.expect(try checkMarkdownContent(allocator, std.testing.io, "docs/migration-0-2.md", "Call `jsbay_value_get` directly.\n", &idents));
}

test "docs_gen: migration exemptions apply only to legacy API cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var idents = std.StringHashMap(void).init(allocator);
    try idents.put("jsbay_engine_create", {});

    const header = "| 0.1.5 | 0.2.0 |\n| --- | --- |\n";
    const legacy = "| `jsbay_engine_create_with_options` | `jsbay_engine_create` |\n";
    const cases = [_]struct { markdown: []const u8, stale: bool }{
        .{ .markdown = header ++ legacy, .stale = false },
        .{ .markdown = "| 0.1.5 | 0.2.0 |\n| jsbay_old | jsbay_engine_create |\n", .stale = true },
        .{ .markdown = "| 0.1.5 | 0.2.0 |\n| :---: | ---: |\n" ++ legacy, .stale = false },
        .{ .markdown = "    | 0.1.5 | 0.2.0 |\n    | --- | --- |\n    | jsbay_old | jsbay_engine_create |\n", .stale = true },
        .{ .markdown = "\t| 0.1.5 | 0.2.0 |\n\t| --- | --- |\n\t| jsbay_old | jsbay_engine_create |\n", .stale = true },
        .{ .markdown = "- item\n\n  ```md\n  | 0.1.5 | 0.2.0 |\n  | --- | --- |\n  | jsbay_old | jsbay_engine_create |\n  ```\n", .stale = true },
        .{ .markdown = "- item\n\n    ```md\n    | 0.1.5 | 0.2.0 |\n    | --- | --- |\n    | jsbay_old | jsbay_engine_create |\n    ```\n", .stale = true },
        .{ .markdown = header ++ "| jsbay_old | jsbay_value_get |\n", .stale = true },
        .{ .markdown = header ++ "| old \\| jsbay_old | jsbay_engine_create |\n", .stale = false },
        .{ .markdown = header ++ "| -Dbackends=quickjs_ng | -Dbackend=quickjs_ng |\n", .stale = true },
        .{ .markdown = header ++ legacy ++ "\n| Extension | Header |\n| --- | --- |\n" ++ legacy, .stale = true },
        .{ .markdown = "```md\n" ++ header ++ legacy ++ "```\n", .stale = true },
        .{ .markdown = "~~~\n" ++ header ++ legacy ++ "~~~\n", .stale = true },
        .{ .markdown = "````\n```\n" ++ header ++ legacy ++ "````\n", .stale = true },
        .{ .markdown = "~~~\nexample\n~~~\n" ++ header ++ legacy, .stale = false },
    };
    for (cases) |case| {
        const stale = try checkMarkdownContent(allocator, std.testing.io, "docs/migration-0-2.md", case.markdown, &idents);
        try std.testing.expectEqual(case.stale, stale);
    }
}
