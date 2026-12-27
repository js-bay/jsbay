//! Repository-level package-boundary contracts. Package unit tests cover their behavior; these tests prevent the root engine from leaking back into them.
const std = @import("std");
const sdk = @import("sdk.zig");

const testing = std.testing;
const Dir = std.Io.Dir;

fn root(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    return std.process.currentPathAlloc(io, allocator);
}

fn makeTemp(allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]u8 {
    var random: [12]u8 = undefined;
    io.random(&random);
    const base = testing.environ.getAlloc(allocator, "TMPDIR") catch |err| switch (err) {
        error.EnvironmentVariableMissing => try allocator.dupe(u8, "/tmp"),
        else => return err,
    };
    defer allocator.free(base);
    const trimmed = std.mem.trimEnd(u8, base, "/");
    const directory = try std.fmt.allocPrint(allocator, "{s}/{s}-{s}", .{ if (trimmed.len == 0) "/tmp" else trimmed, prefix, std.fmt.bytesToHex(random, .lower) });
    try Dir.cwd().createDir(io, directory, .default_dir);
    return directory;
}

fn path(allocator: std.mem.Allocator, base: []const u8, parts: []const []const u8) ![]u8 {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(allocator);
    try all.append(allocator, base);
    try all.appendSlice(allocator, parts);
    return std.fs.path.join(allocator, all.items);
}

fn read(allocator: std.mem.Allocator, io: std.Io, base: []const u8, parts: []const []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(io, try path(allocator, base, parts), allocator, .limited(16 * 1024 * 1024));
}

fn exists(io: std.Io, allocator: std.mem.Allocator, base: []const u8, parts: []const []const u8) !bool {
    Dir.cwd().access(io, try path(allocator, base, parts), .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn sources(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, directory: []const u8) ![]u8 {
    var output = try sdk.run(allocator, io, &.{ "rg", "--files", directory, "-g", "*.zig" }, cwd);
    defer output.deinit();
    try testing.expect(output.succeeded());
    return allocator.dupe(u8, output.result.stdout);
}

fn expectContains(text: []const u8, needle: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, text, needle) != null);
}

fn expectNotContains(text: []const u8, needle: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, text, needle) == null);
}

fn testTitlesAreNotTransport(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, root_path: []const u8) !void {
    const listing = try sources(allocator, io, cwd, try path(allocator, root_path, &.{ "src", "tests" }));
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        const text = try Dir.cwd().readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
        var rest = text;
        while (std.mem.indexOf(u8, rest, "test \"")) |start| {
            rest = rest[start + "test \"".len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
            try testing.expect(!std.mem.startsWith(u8, rest[0..end], "transport:"));
            rest = rest[end + 1 ..];
        }
    }
}

test "Inspector packages keep generic and transport code outside the engine suite" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const inspector = try path(allocator, cwd, &.{ "libs", "inspector" });

    const listing = try sources(allocator, io, cwd, try path(allocator, inspector, &.{"src"}));
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        const text = try Dir.cwd().readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
        if (std.mem.indexOf(u8, text, "pub fn Module(comptime Host: type) type") != null) try expectNotContains(text, "test \"");
        try expectNotContains(text, "@import(\"inspector_transport\")");
        try expectNotContains(text, "std.posix.socket");
        try expectNotContains(text, "std.c.send(");
    }
    try testTitlesAreNotTransport(allocator, io, cwd, cwd);
    try testing.expect(try exists(io, allocator, cwd, &.{ "libs", "inspector", "src", "protocol_tests.zig" }));
    try testing.expect(!try exists(io, allocator, cwd, &.{ "src", "tests", "inspector_protocol_tests.zig" }));

    for ([_][]const u8{ "inspector", "inspector_transport" }) |name| {
        for ([_][]const u8{ "build.zig", "build.zig.zon", "LICENSE", "readme.md", "src/root.zig" }) |required| {
            try testing.expect(try exists(io, allocator, cwd, &.{ "libs", name, required }));
        }
        const build = try read(allocator, io, cwd, &.{ "libs", name, "build.zig" });
        try expectContains(build, "b.step(\"test\"");
    }
    const manifest = try read(allocator, io, cwd, &.{ "libs", "inspector", "build.zig.zon" });
    try expectNotContains(manifest, "inspector_transport");
}

test "js_event_loop owns native helpers without importing the engine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const package = try path(allocator, cwd, &.{ "libs", "js_event_loop" });
    const listing = try sources(allocator, io, cwd, try path(allocator, package, &.{"src"}));
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        const source = try Dir.cwd().readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
        var remaining = source;
        while (std.mem.indexOf(u8, remaining, "@import(\"")) |start| {
            remaining = remaining[start + "@import(\"".len ..];
            const end = std.mem.indexOfScalar(u8, remaining, '"') orelse break;
            const imported = remaining[0..end];
            if (!std.mem.eql(u8, imported, "std") and !std.mem.eql(u8, imported, "builtin") and !std.mem.eql(u8, imported, "zev") and !std.mem.eql(u8, imported, "js_event_loop")) {
                if (std.mem.indexOfScalar(u8, imported, '/') != null or std.mem.endsWith(u8, imported, ".zig")) {
                    const local = try std.fs.path.resolve(allocator, &.{ std.fs.path.dirname(name) orelse return error.InvalidPath, imported });
                    try testing.expect(std.mem.startsWith(u8, local, package));
                }
            }
            remaining = remaining[end + 1 ..];
        }
    }
}

test "zev delegates to the published wake_loop package without importing the engine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const package = try path(allocator, cwd, &.{ "libs", "zev" });
    const manifest = try read(allocator, io, cwd, &.{ "libs", "zev", "build.zig.zon" });
    try expectContains(manifest, "\"readme.md\"");
    const build = try read(allocator, io, cwd, &.{ "libs", "zev", "build.zig" });
    const support = try read(allocator, io, cwd, &.{ "libs", "zev", "build_support.zig" });
    const root_source = try read(allocator, io, cwd, &.{ "libs", "zev", "src", "root.zig" });
    for ([_][]const u8{ "loop.zig", "native.zig", "sync.zig" }) |removed| {
        try testing.expect(!try exists(io, allocator, cwd, &.{ "libs", "zev", "src", removed }));
    }
    try expectContains(build, ".@\"ohos-sysroot\" = if (ohos) ohos_sysroot else null");
    try expectContains(manifest, ".wake_loop = .{");
    try expectContains(manifest, ".url = \"git+https://github.com/js-bay/wake_loop.git#");
    try expectContains(manifest, ".hash = \"wake_loop-");
    try expectContains(support, "addTranslateC");
    try expectContains(support, "configureOhosMutex");
    try expectContains(root_source, "pub const Loop");
    try expectContains(root_source, "pub const Timer");
    try expectNotContains(root_source, "pub const TimerQueue");
    try testing.expect(!try exists(io, allocator, cwd, &.{ "libs", "zev", "src", "timer_queue.zig" }));
    try testing.expect(!try exists(io, allocator, cwd, &.{ "libs", "zev", "src", "ohos_mutex.c" }));

    var c_sources = try sdk.run(allocator, io, &.{ "rg", "--files", try path(allocator, package, &.{"src"}), "-g", "*.c" }, cwd);
    defer c_sources.deinit();
    try testing.expect(c_sources.succeeded());
    const expected_c = try std.fmt.allocPrint(allocator, "{s}\n", .{try path(allocator, package, &.{ "src", "ohos_stress_statx.c" })});
    try testing.expectEqualStrings(expected_c, c_sources.result.stdout);
    const header = try read(allocator, io, cwd, &.{ "libs", "zev", "src", "ohos_pthread.h" });
    const stress_compat = try read(allocator, io, cwd, &.{ "libs", "zev", "src", "ohos_stress_statx.c" });
    try expectContains(header, "#include <pthread.h>");
    try expectContains(header, "PTHREAD_MUTEX_INITIALIZER");
    try expectContains(stress_compat, "statx");
    try expectNotContains(stress_compat, "pthread");
    try testing.expect(!try exists(io, allocator, cwd, &.{ "libs", "zev", "src", "event_loop.c" }));
    try testing.expect(!try exists(io, allocator, cwd, &.{ "libs", "zev", "src", "event_loop.h" }));
    try testing.expect(!try exists(io, allocator, cwd, &.{ "src", "event_loop.c" }));
    try testing.expect(!try exists(io, allocator, cwd, &.{ "src", "event_loop.h" }));

    const zig_sources = try sources(allocator, io, cwd, try path(allocator, package, &.{"src"}));
    var source_lines = std.mem.splitScalar(u8, zig_sources, '\n');
    while (source_lines.next()) |name| {
        if (name.len == 0) continue;
        const text = try Dir.cwd().readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
        for ([_][]const u8{ "std.Io.Mutex", "std.Io.Condition", "std.Io.Clock", "@import(\"build_options\")" }) |forbidden| try expectNotContains(text, forbidden);
    }

    var package_files = try sdk.run(allocator, io, &.{ "rg", "--files", package }, cwd);
    defer package_files.deinit();
    try testing.expect(package_files.succeeded());
    var files = std.mem.splitScalar(u8, package_files.result.stdout, '\n');
    while (files.next()) |name| {
        if (name.len == 0) continue;
        const text = Dir.cwd().readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024)) catch continue;
        const lowered = try std.ascii.allocLowerString(allocator, text);
        const independent = if (std.mem.eql(u8, std.fs.path.basename(name), "build.zig.zon")) try std.mem.replaceOwned(u8, allocator, lowered, "https://github.com/js-bay/wake_loop.git#", "") else lowered;
        for ([_][]const u8{ "jsbay", "js-bay", "jsbay" }) |engine_name| try expectNotContains(independent, engine_name);
    }
}

fn extractBuildPaths(allocator: std.mem.Allocator, source: [:0]const u8, package: []const u8, roots: *std.ArrayList([]const u8)) !void {
    var tokenizer = std.zig.Tokenizer.init(source);
    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(allocator);
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        try tokens.append(allocator, tok);
    }
    var i: usize = 0;
    while (i + 7 < tokens.items.len) : (i += 1) {
        const t = tokens.items;
        if (t[i].tag == .period and
            t[i + 1].tag == .identifier and std.mem.eql(u8, source[t[i + 1].loc.start..t[i + 1].loc.end], "root_source_file") and
            t[i + 2].tag == .equal and
            t[i + 3].tag == .identifier and std.mem.eql(u8, source[t[i + 3].loc.start..t[i + 3].loc.end], "b") and
            t[i + 4].tag == .period and
            t[i + 5].tag == .identifier and std.mem.eql(u8, source[t[i + 5].loc.start..t[i + 5].loc.end], "path") and
            t[i + 6].tag == .l_paren and
            t[i + 7].tag == .string_literal)
        {
            const literal = source[t[i + 7].loc.start..t[i + 7].loc.end];
            const candidate = try std.zig.string_literal.parseAlloc(allocator, literal);
            if (std.mem.startsWith(u8, candidate, "src/") and std.mem.endsWith(u8, candidate, ".zig")) {
                try roots.append(allocator, try path(allocator, package, &.{candidate}));
            }
        }
    }
}

fn extractRelativeImports(allocator: std.mem.Allocator, source: [:0]const u8, file: []const u8, queue: *std.ArrayList([]const u8)) !void {
    var tokenizer = std.zig.Tokenizer.init(source);
    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(allocator);
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        try tokens.append(allocator, tok);
    }
    const base_dir = std.fs.path.dirname(file) orelse return error.InvalidPath;
    var i: usize = 0;
    while (i + 2 < tokens.items.len) : (i += 1) {
        const t = tokens.items;
        if (t[i].tag == .builtin and std.mem.eql(u8, source[t[i].loc.start..t[i].loc.end], "@import") and
            t[i + 1].tag == .l_paren and
            t[i + 2].tag == .string_literal)
        {
            const literal = source[t[i + 2].loc.start..t[i + 2].loc.end];
            const imported = try std.zig.string_literal.parseAlloc(allocator, literal);
            if (std.mem.endsWith(u8, imported, ".zig")) {
                try queue.append(allocator, try std.fs.path.resolve(allocator, &.{ base_dir, imported }));
            }
        }
    }
}

fn dupeZ(allocator: std.mem.Allocator, bytes: []const u8) ![:0]u8 {
    const out = try allocator.allocSentinel(u8, bytes.len, 0);
    @memcpy(out, bytes);
    return out;
}

fn collectRoots(allocator: std.mem.Allocator, io: std.Io, package: []const u8, roots: *std.ArrayList([]const u8)) !void {
    const raw = try Dir.cwd().readFileAlloc(io, try path(allocator, package, &.{"build.zig"}), allocator, .limited(1024 * 1024));
    const source = try dupeZ(allocator, raw);
    try extractBuildPaths(allocator, source, package, roots);
}

test "reachability scanner ignores trailing comments and string literals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const build_src: [:0]const u8 =
        \\const m = .{ .root_source_file = b.path("src/root.zig") }; // .root_source_file = b.path("src/commented.zig")
        \\const fmt_only = b.path("src/non_root.zig");
        \\const s = ".root_source_file = b.path(\"src/in_string.zig\")";
    ;
    var roots: std.ArrayList([]const u8) = .empty;
    try extractBuildPaths(allocator, build_src, "libs/demo", &roots);
    try testing.expectEqual(@as(usize, 1), roots.items.len);
    try testing.expectEqualStrings("libs/demo/src/root.zig", roots.items[0]);

    const file_src: [:0]const u8 =
        \\const ok = @import("real.zig"); // @import("trailing_comment.zig")
        \\const esc = @import("escaped\x2ezig");
        \\const txt = "@import(\"in_string.zig\")";
        \\// @import("line_comment.zig")
    ;
    var queue: std.ArrayList([]const u8) = .empty;
    try extractRelativeImports(allocator, file_src, "libs/demo/src/root.zig", &queue);
    try testing.expectEqual(@as(usize, 2), queue.items.len);
    try testing.expectEqualStrings("libs/demo/src/real.zig", queue.items[0]);
    try testing.expectEqualStrings("libs/demo/src/escaped.zig", queue.items[1]);
}

test "every package source file is reachable from a build root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);

    for ([_][]const u8{
        "bytecode_cache",
        "commonjs",
        "debug_gate",
        "inspector",
        "inspector_transport",
        "js_event_loop",
        "paged_slab",
        "simd_utf",
        "zev",
    }) |name| {
        const package = try path(allocator, cwd, &.{ "libs", name });
        var queue: std.ArrayList([]const u8) = .empty;
        try collectRoots(allocator, io, package, &queue);
        try testing.expect(queue.items.len != 0);

        var reached: std.StringHashMapUnmanaged(void) = .empty;
        while (queue.pop()) |file| {
            if ((try reached.getOrPut(allocator, file)).found_existing) continue;
            const raw = Dir.cwd().readFileAlloc(io, file, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const source = try dupeZ(allocator, raw);
            try extractRelativeImports(allocator, source, file, &queue);
        }

        const listing = try sources(allocator, io, cwd, try path(allocator, package, &.{"src"}));
        var lines = std.mem.splitScalar(u8, listing, '\n');
        while (lines.next()) |file| {
            if (file.len == 0) continue;
            if (!reached.contains(file)) {
                std.debug.print("unreachable package source: {s}\n", .{file});
                return error.UnreachablePackageSource;
            }
        }
    }
}

test "root accepts an OpenHarmony sysroot without a device" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const sysroot = try makeTemp(allocator, io, "jsbay-ohos-sysroot");
    defer Dir.cwd().deleteTree(io, sysroot) catch {};
    var output = try sdk.run(allocator, io, &.{ "zig", "build", "--help", "-Dtarget=aarch64-linux-ohos", try std.fmt.allocPrint(allocator, "-Dohos-sysroot={s}", .{sysroot}) }, cwd);
    defer output.deinit();
    try testing.expect(output.succeeded());
}

fn copyTree(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, source: []const u8, destination: []const u8) !void {
    var output = try sdk.run(allocator, io, &.{ "cp", "-R", source, destination }, cwd);
    defer output.deinit();
    if (!output.succeeded()) return error.CopyFailed;
}

fn fingerprint(allocator: std.mem.Allocator, io: std.Io, fixture: []const u8, shadow: []const u8, wrapper: []const u8, contents: []const u8) ![]u8 {
    try writeFile(io, wrapper, contents);
    // Drop local caches so @embedFile inputs under vendor/ (e.g. quickjs-opcode.h) are rehashed.
    Dir.cwd().deleteTree(io, try path(allocator, shadow, &.{".zig-cache"})) catch {};
    Dir.cwd().deleteTree(io, try path(allocator, fixture, &.{".zig-cache"})) catch {};
    const installed = try path(allocator, shadow, &.{"installed"});
    var output = try sdk.run(allocator, io, &.{ "zig", "build", "--prefix", installed }, fixture);
    defer output.deinit();
    if (!output.succeeded()) {
        std.debug.print("cache identity build failed:\n{s}\n{s}", .{ output.result.stdout, output.result.stderr });
        return error.BuildFailed;
    }
    const options = try Dir.cwd().readFileAlloc(io, try path(allocator, installed, &.{"options.zig"}), allocator, .limited(1024 * 1024));
    const marker = std.mem.indexOf(u8, options, "bytecode_fingerprint") orelse return error.MissingFingerprint;
    const first_quote = marker + (std.mem.indexOfScalar(u8, options[marker..], '"') orelse return error.MissingFingerprint) + 1;
    const end_quote = first_quote + (std.mem.indexOfScalar(u8, options[first_quote..], '"') orelse return error.MissingFingerprint);
    const value = options[first_quote..end_quote];
    if (value.len != 64) return error.InvalidFingerprint;
    for (value) |byte| if (!std.ascii.isHex(byte)) return error.InvalidFingerprint;
    return allocator.dupe(u8, value);
}

fn writeFile(io: std.Io, target: []const u8, contents: []const u8) !void {
    try Dir.cwd().writeFile(io, .{ .sub_path = target, .data = contents });
}

test "published package includes every engine patch build input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const temp = try makeTemp(allocator, io, "jsbay-package-fetch");
    defer Dir.cwd().deleteTree(io, temp) catch {};
    const global_cache = try path(allocator, temp, &.{"global-cache"});
    var env = try testing.environ.createMap(allocator);
    defer env.deinit();
    try env.put("ZIG_GLOBAL_CACHE_DIR", global_cache);
    var fetched = sdk.Output{ .result = try std.process.run(allocator, io, .{
        .argv = &.{ "zig", "fetch", cwd },
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024 * 1024),
    }), .allocator = allocator };
    defer fetched.deinit();
    if (!fetched.succeeded()) std.debug.print("package fetch failed:\n{s}\n{s}", .{ fetched.result.stdout, fetched.result.stderr });
    try testing.expect(fetched.succeeded());
    const hash = std.mem.trim(u8, fetched.result.stdout, " \t\r\n");
    const archive = try path(allocator, global_cache, &.{ "p", try std.fmt.allocPrint(allocator, "{s}.tar.gz", .{hash}) });
    try Dir.cwd().access(io, archive, .{});
    const extracted = try path(allocator, temp, &.{"extracted"});
    try Dir.cwd().createDir(io, extracted, .default_dir);
    var unpacked = try sdk.run(allocator, io, &.{ "tar", "-xzf", archive, "-C", extracted }, cwd);
    defer unpacked.deinit();
    try testing.expect(unpacked.succeeded());
    const artifact = try path(allocator, extracted, &.{hash});
    try testing.expect(try exists(io, allocator, artifact, &.{"build.zig"}));
    const root_build = try read(allocator, io, cwd, &.{"build.zig"});
    const root_manifest = try read(allocator, io, cwd, &.{"build.zig.zon"});
    try expectContains(root_build, "@import(\"build_support.zig\")");
    try expectContains(root_manifest, "\"build_support.zig\"");
    var imports = root_build;
    while (std.mem.indexOf(u8, imports, "@import(\"")) |start| {
        imports = imports[start + "@import(\"".len ..];
        const end = std.mem.indexOfScalar(u8, imports, '"') orelse break;
        const imported = imports[0..end];
        if (std.mem.endsWith(u8, imported, ".zig")) {
            try testing.expect(try exists(io, allocator, artifact, &.{imported}));
        }
        imports = imports[end + 1 ..];
    }
    // The sixth local package must survive Zig's public package inventory, not merely work in a developer's checkout.
    for ([_][]const u8{ "LICENSE", "readme.md", "build.zig", "build.zig.zon", "src/root.zig", "src/registry.zig", "src/loader.zig", "src/tests.zig" }) |input| {
        try testing.expect(try exists(io, allocator, artifact, &.{ "libs", "commonjs", input }));
    }

    const build = try read(allocator, io, cwd, &.{"build.zig"});
    var lines = std.mem.splitScalar(u8, build, '\n');
    var patch_inputs: usize = 0;
    while (lines.next()) |line| {
        const marker = "run.addFileArg(b.path(\"";
        const start = std.mem.indexOf(u8, line, marker) orelse continue;
        const rest = line[start + marker.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
        const input = rest[0..end];
        if (std.mem.startsWith(u8, input, "vendor/") and std.mem.endsWith(u8, input, ".patch")) {
            patch_inputs += 1;
            if (!try exists(io, allocator, artifact, &.{input})) {
                std.debug.print("missing fetched patch input: {s}\n", .{input});
                return error.MissingFetchedPatchInput;
            }
        }
    }
    try testing.expect(patch_inputs != 0);
}

test "cache fingerprint changes for the wrapper and pinned QuickJS-NG input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const temp = try makeTemp(allocator, io, "jsbay-cache-identity");
    defer Dir.cwd().deleteTree(io, temp) catch {};
    const shadow = try path(allocator, temp, &.{"core"});
    try Dir.cwd().createDir(io, shadow, .default_dir);

    var root_dir = try Dir.cwd().openDir(io, cwd, .{ .iterate = true });
    defer root_dir.close(io);
    var iterator = root_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, ".zig-cache") or std.mem.eql(u8, entry.name, "zig-out") or std.mem.eql(u8, entry.name, "src") or std.mem.eql(u8, entry.name, "tests") or std.mem.eql(u8, entry.name, "vendor")) continue;
        try Dir.cwd().symLink(io, try path(allocator, cwd, &.{entry.name}), try path(allocator, shadow, &.{entry.name}), .{});
    }
    try Dir.cwd().createDir(io, try path(allocator, shadow, &.{"vendor"}), .default_dir);
    try copyTree(allocator, io, cwd, try path(allocator, cwd, &.{ "vendor", "quickjs-ng" }), try path(allocator, shadow, &.{ "vendor", "quickjs-ng" }));
    var vendor = try Dir.cwd().openDir(io, try path(allocator, cwd, &.{"vendor"}), .{ .iterate = true });
    defer vendor.close(io);
    var vendor_iterator = vendor.iterate();
    while (try vendor_iterator.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "quickjs-ng")) continue;
        try Dir.cwd().symLink(io, try path(allocator, cwd, &.{ "vendor", entry.name }), try path(allocator, shadow, &.{ "vendor", entry.name }), .{});
    }
    try copyTree(allocator, io, cwd, try path(allocator, cwd, &.{"src"}), try path(allocator, shadow, &.{"src"}));
    const fixture = try path(allocator, shadow, &.{ "tests", "cache-identity" });
    try Dir.cwd().createDirPath(io, try path(allocator, shadow, &.{"tests"}));
    try copyTree(allocator, io, cwd, try path(allocator, cwd, &.{ "tests", "cache-identity" }), fixture);

    const source_path = try path(allocator, cwd, &.{ "src", "script", "cjs_wrapper.zig" });
    const wrapper = try path(allocator, shadow, &.{ "src", "script", "cjs_wrapper.zig" });
    const source = try Dir.cwd().readFileAlloc(io, source_path, allocator, .limited(1024 * 1024));
    const source_before = try allocator.dupe(u8, source);
    try testing.expect(std.mem.startsWith(u8, wrapper, shadow));
    const original = try fingerprint(allocator, io, fixture, shadow, wrapper, source);
    const pivot = std.mem.indexOf(u8, source, "(function (") orelse return error.WrapperShapeChanged;
    const changed = try std.fmt.allocPrint(allocator, "{s}(function /* changed wrapper */ ({s}", .{ source[0..pivot], source[pivot + "(function (".len ..] });
    const changed_fingerprint = try fingerprint(allocator, io, fixture, shadow, wrapper, changed);
    try testing.expect(!std.mem.eql(u8, original, changed_fingerprint));
    try testing.expectEqualStrings(source_before, try Dir.cwd().readFileAlloc(io, source_path, allocator, .limited(1024 * 1024)));
    try testing.expectEqualStrings(original, try fingerprint(allocator, io, fixture, shadow, wrapper, source));

    const opcode = try path(allocator, shadow, &.{ "vendor", "quickjs-ng", "quickjs-opcode.h" });
    const opcode_before = try Dir.cwd().readFileAlloc(io, opcode, allocator, .limited(8 * 1024 * 1024));
    try writeFile(io, opcode, try std.fmt.allocPrint(allocator, "{s}\n/* cache identity fixture */\n", .{opcode_before}));
    try testing.expect(!std.mem.eql(u8, original, try fingerprint(allocator, io, fixture, shadow, wrapper, source)));
    try writeFile(io, opcode, opcode_before);
    try testing.expectEqualStrings(original, try fingerprint(allocator, io, fixture, shadow, wrapper, source));
    try testing.expectEqualStrings(source_before, try Dir.cwd().readFileAlloc(io, source_path, allocator, .limited(1024 * 1024)));
}

test "commonjs package owns loading and cache behavior without engine imports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = testing.io;
    const cwd = try root(allocator, io);
    const package = try path(allocator, cwd, &.{ "libs", "commonjs" });
    for ([_][]const u8{ "build.zig", "build.zig.zon", "LICENSE", "readme.md", "src/root.zig", "src/registry.zig", "src/loader.zig", "src/tests.zig" }) |required| {
        try testing.expect(try exists(io, allocator, package, &.{required}));
    }
    const manifest = try read(allocator, io, package, &.{"build.zig.zon"});
    try expectContains(manifest, ".minimum_zig_version = \"0.17.0\"");
    try expectContains(manifest, ".dependencies = .{}");
    try expectNotContains(manifest, "../");
    const listing = try sources(allocator, io, cwd, try path(allocator, package, &.{"src"}));
    var names = std.mem.splitScalar(u8, listing, '\n');
    while (names.next()) |name| {
        if (name.len == 0) continue;
        const text = try Dir.cwd().readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
        for ([_][]const u8{ "@cImport", "@cInclude", "@embedFile", "instance_map", "Host.engine", "ActiveEngine" }) |forbidden| try expectNotContains(text, forbidden);
        var imports = text;
        while (std.mem.indexOf(u8, imports, "@import(\"")) |start| {
            imports = imports[start + "@import(\"".len ..];
            const end = std.mem.indexOfScalar(u8, imports, '"') orelse return error.InvalidImport;
            const imported = imports[0..end];
            if (!std.mem.eql(u8, imported, "std") and !std.mem.eql(u8, imported, "builtin")) {
                const resolved = try std.fs.path.resolve(allocator, &.{ std.fs.path.dirname(name).?, imported });
                try testing.expect(std.mem.startsWith(u8, resolved, package) and resolved.len > package.len and resolved[package.len] == '/');
            }
            imports = imports[end + 1 ..];
        }
    }
    const adapter = try read(allocator, io, cwd, &.{ "src", "script", "cjs", "adapter.zig" });
    try expectContains(adapter, "@import(\"commonjs\")");
    try expectContains(adapter, "commonjs.Registry(ValueOps)");
    try testing.expect(!try exists(io, allocator, cwd, &.{ "src", "script", "cjs", "module_registry.zig" }));

    // Copy only the package's distributable inputs, never caches, siblings, parent sources or symlinks. A fresh global cache prevents cache masking.
    const isolated = try makeTemp(allocator, io, "commonjs-isolated");
    defer Dir.cwd().deleteTree(io, isolated) catch {};
    var package_dir = try Dir.cwd().openDir(io, package, .{ .iterate = true });
    defer package_dir.close(io);
    var walker = try package_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.path, ".zig-cache")) continue;
        try testing.expect(entry.kind == .directory or entry.kind == .file);
    }
    for ([_][]const u8{ "build.zig", "build.zig.zon", "LICENSE", "readme.md", "src" }) |input| {
        try copyTree(allocator, io, cwd, try path(allocator, package, &.{input}), try path(allocator, isolated, &.{input}));
    }
    var env = try testing.environ.createMap(allocator);
    defer env.deinit();
    try env.put("ZIG_GLOBAL_CACHE_DIR", try path(allocator, isolated, &.{"global-cache"}));
    var output = sdk.Output{ .result = try std.process.run(allocator, io, .{
        .argv = &.{ "zig", "build", "test", "-Dtarget=native", "--summary", "all" },
        .cwd = .{ .path = isolated },
        .environ_map = &env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024 * 1024),
    }), .allocator = allocator };
    defer output.deinit();
    if (!output.succeeded()) std.debug.print("isolated commonjs tests failed:\n{s}\n{s}", .{ output.result.stdout, output.result.stderr });
    try testing.expect(output.succeeded());
    try expectContains(output.result.stderr, "tests passed");
}
