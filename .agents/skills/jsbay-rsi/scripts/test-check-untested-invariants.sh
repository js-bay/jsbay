#!/usr/bin/env bash
# Tests for check-untested-invariants.sh. Fixtures are harness copies of the
# source-map URL scan, not evolve.sh seeds and not general or autonomous RSI.
set -euo pipefail

[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || {
    printf 'RSI_WORK_ROOT must be an absolute writable directory\n' >&2
    exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd "$script_dir/../../../.." && pwd -P)
checker=$script_dir/check-untested-invariants.sh
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-invariants.XXXXXX")
keep_tmp=false
trap '[[ $keep_tmp == true ]] || rm -rf "$tmp"' EXIT

fail() {
    printf '%s\n' "$1" >&2
    keep_tmp=true
    exit 1
}

buggy=$tmp/buggy
fixed=$tmp/fixed
mkdir -p "$buggy" "$fixed"
cp "$script_dir/fixtures/source-map-url/buggy-source_journal.zig" "$buggy/source_journal.zig"

# Fixed fixture is the buggy scan plus comment-aware prefix and block-comment clipping.
cat > "$fixed/source_journal.zig" <<'FIX'
const std = @import("std");

pub fn prepare(url: []const u8, source: []const u8) struct {
    url: []const u8,
    source: []const u8,
    source_map_url: []const u8,
    end: struct { line: i32, column: i32 },
} {
    return .{
        .url = url,
        .source = source,
        .source_map_url = sourceMapUrl(source),
        .end = .{ .line = 0, .column = 0 },
    };
}

fn sourceMapUrl(source: []const u8) []const u8 {
    const marker = "sourceMappingURL=";
    var search = source;
    while (std.mem.lastIndexOf(u8, search, marker)) |at| {
        if (commentKind(source, at)) |kind| {
            var rest = source[at + marker.len ..];
            if (std.mem.indexOfScalar(u8, rest, '\n')) |end| rest = rest[0..end];
            if (std.mem.indexOfScalar(u8, rest, '\r')) |end| rest = rest[0..end];
            if (kind == .block) {
                if (std.mem.indexOf(u8, rest, "*/")) |end| rest = rest[0..end];
            }
            return std.mem.trim(u8, rest, " \t");
        }
        if (at == 0) break;
        search = source[0..at];
    }
    return "";
}

const CommentKind = enum { line, block };

fn commentKind(source: []const u8, marker_at: usize) ?CommentKind {
    var i = marker_at;
    while (i > 0) {
        const c = source[i - 1];
        if (c == ' ' or c == '\t') {
            i -= 1;
            continue;
        }
        break;
    }
    if (i < 3) return null;
    const intro = source[i - 3 .. i];
    if (intro[0] != '/' or (intro[2] != '#' and intro[2] != '@')) return null;
    if (intro[1] == '/') return .line;
    if (intro[1] == '*') return .block;
    return null;
}
FIX

buggy_out=$tmp/out-buggy
bash "$checker" --parent "$buggy" --output "$buggy_out" --timeout-seconds 120 >"$tmp/buggy.stdout"
[[ $(jq -r '.demonstrated_failure,.reason,.suite' "$buggy_out/report.json") == $'true\nparent_failure\nsource-map-url' ]] || fail "buggy parent should fail: $(cat "$buggy_out/report.json")"
[[ $(jq -r '.parent_result.failed' "$buggy_out/report.json") == 4 ]] || fail "expected 4 failing cases: $(jq '.parent_result,.failing_tests' "$buggy_out/report.json")"
jq -e '.failing_tests | index("source_map_url.test.source-map url: /*# block comment does not keep closer") != null' "$buggy_out/report.json" >/dev/null || fail "missing block-comment failure: $(jq '.failing_tests' "$buggy_out/report.json")"
jq -e '.failing_tests | index("source_map_url.test.source-map url: substring in a string literal is not a comment") != null' "$buggy_out/report.json" >/dev/null || fail "missing string-literal failure: $(jq '.failing_tests' "$buggy_out/report.json")"

fixed_out=$tmp/out-fixed
bash "$checker" --parent "$fixed" --output "$fixed_out" --timeout-seconds 120 >"$tmp/fixed.stdout"
[[ $(jq -r '.demonstrated_failure,.reason' "$fixed_out/report.json") == $'false\nno_parent_failure' ]] || fail "fixed parent should be green: $(cat "$fixed_out/report.json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total' "$fixed_out/report.json") == $'12\n0\n12' ]] || fail "fixed counts: $(jq '.parent_result' "$fixed_out/report.json")"


# --- json-escape suite (harness fixtures) ---
json_buggy=$tmp/json-buggy
json_fixed=$tmp/json-fixed
mkdir -p "$json_buggy" "$json_fixed"
cp "$script_dir/fixtures/json-escape/buggy-json_writer.zig" "$json_buggy/json_writer.zig"
cp "$script_dir/fixtures/json-escape/fixed-json_writer.zig" "$json_fixed/json_writer.zig"

json_buggy_out=$tmp/out-json-buggy
bash "$checker" --parent "$json_buggy" --output "$json_buggy_out" --suite json-escape --timeout-seconds 120 >"$tmp/json-buggy.stdout"
[[ $(jq -r '.demonstrated_failure,.reason,.suite' "$json_buggy_out/report.json") == $'true\nparent_failure\njson-escape' ]] || fail "json-escape buggy parent should fail: $(cat "$json_buggy_out/report.json")"
[[ $(jq -r '.parent_result.failed' "$json_buggy_out/report.json") == 3 ]] || fail "expected 3 failing json-escape cases: $(jq '.parent_result,.failing_tests' "$json_buggy_out/report.json")"
jq -e '.failing_tests | index("json_escape.test.json-escape: U+2028 is written as a unicode escape, not a raw line separator") != null' "$json_buggy_out/report.json" >/dev/null || fail "missing U+2028 failure: $(jq '.failing_tests' "$json_buggy_out/report.json")"

json_fixed_out=$tmp/out-json-fixed
bash "$checker" --parent "$json_fixed" --output "$json_fixed_out" --suite json-escape --timeout-seconds 120 >"$tmp/json-fixed.stdout"
[[ $(jq -r '.demonstrated_failure,.reason' "$json_fixed_out/report.json") == $'false\nno_parent_failure' ]] || fail "json-escape fixed parent should be green: $(cat "$json_fixed_out/report.json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total' "$json_fixed_out/report.json") == $'7\n0\n7' ]] || fail "json-escape fixed counts: $(jq '.parent_result' "$json_fixed_out/report.json")"


# --- transport-json suite: discovery JSON allows raw U+2028/U+2029 ---
transport_out=$tmp/out-transport
bash "$checker" --parent "$repo_root" --suite transport-json --output "$transport_out" --timeout-seconds 120 >"$tmp/transport.stdout"
[[ $(jq -r '.demonstrated_failure,.reason,.suite' "$transport_out/report.json") == $'false\nno_parent_failure\ntransport-json' ]] || fail "transport-json should be green: $(cat "$transport_out/report.json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total' "$transport_out/report.json") == $'5\n0\n5' ]] || fail "transport-json counts: $(jq '.parent_result' "$transport_out/report.json")"

# --- async-stack-json suite ---
async_buggy=$tmp/async-buggy
async_fixed=$tmp/async-fixed
mkdir -p "$async_buggy" "$async_fixed"
tar -C "$repo_root" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' --exclude='zig-out' -cf - . | tar -C "$async_buggy" -xf -
tar -C "$repo_root" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' --exclude='zig-out' -cf - . | tar -C "$async_fixed" -xf -
cp "$script_dir/fixtures/async-stack-json/buggy-async_stack.zig" "$async_buggy/src/inspector/async_stack.zig"
cp "$script_dir/fixtures/async-stack-json/fixed-async_stack.zig" "$async_fixed/src/inspector/async_stack.zig"

async_buggy_out=$tmp/out-async-buggy
bash "$checker" --parent "$async_buggy" --suite async-stack-json --output "$async_buggy_out" --timeout-seconds 300 >"$tmp/async-buggy.stdout"
[[ $(jq -r '.demonstrated_failure,.reason,.suite' "$async_buggy_out/report.json") == $'true\nparent_failure\nasync-stack-json' ]] || fail "async-stack-json buggy parent should fail: $(cat "$async_buggy_out/report.json")"
[[ $(jq -r '.parent_result.failed' "$async_buggy_out/report.json") == 1 ]] || fail "expected 1 failing async-stack-json case: $(jq '.parent_result,.failing_tests' "$async_buggy_out/report.json")"
jq -e '.failing_tests | index("inspector.async_stack.test.async-stack-json: other C0 controls are escaped so the fragment is valid JSON") != null' "$async_buggy_out/report.json" >/dev/null || fail "missing C0 failure: $(jq '.failing_tests' "$async_buggy_out/report.json")"

async_fixed_out=$tmp/out-async-fixed
bash "$checker" --parent "$async_fixed" --suite async-stack-json --output "$async_fixed_out" --timeout-seconds 300 >"$tmp/async-fixed.stdout"
[[ $(jq -r '.demonstrated_failure,.reason' "$async_fixed_out/report.json") == $'false\nno_parent_failure' ]] || fail "async-stack-json fixed parent should be green: $(cat "$async_fixed_out/report.json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total' "$async_fixed_out/report.json") == $'5\n0\n5' ]] || fail "async-stack-json fixed counts: $(jq '.parent_result' "$async_fixed_out/report.json")"

# --- url-regex-alt suite ---
regex_buggy=$tmp/url-regex-buggy
regex_fixed=$tmp/url-regex-fixed
mkdir -p "$regex_buggy" "$regex_fixed"
tar -C "$repo_root" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' --exclude='zig-out' -cf - . | tar -C "$regex_buggy" -xf -
tar -C "$repo_root" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' --exclude='zig-out' -cf - . | tar -C "$regex_fixed" -xf -
cp "$script_dir/fixtures/url-regex-alt/buggy-debugger_gate.zig" "$regex_buggy/src/inspector/debugger_gate.zig"
cp "$script_dir/fixtures/url-regex-alt/fixed-debugger_gate.zig" "$regex_fixed/src/inspector/debugger_gate.zig"

regex_buggy_out=$tmp/out-url-regex-buggy
bash "$checker" --parent "$regex_buggy" --suite url-regex-alt --output "$regex_buggy_out" --timeout-seconds 300 >"$tmp/url-regex-buggy.stdout"
[[ $(jq -r '.demonstrated_failure,.reason,.suite' "$regex_buggy_out/report.json") == $'true\nparent_failure\nurl-regex-alt' ]] || fail "url-regex-alt buggy parent should fail: $(cat "$regex_buggy_out/report.json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total' "$regex_buggy_out/report.json") == $'2\n2\n4' ]] || fail "url-regex-alt buggy counts: $(jq '.parent_result' "$regex_buggy_out/report.json")"

regex_fixed_out=$tmp/out-url-regex-fixed
bash "$checker" --parent "$regex_fixed" --suite url-regex-alt --output "$regex_fixed_out" --timeout-seconds 300 >"$tmp/url-regex-fixed.stdout"
[[ $(jq -r '.demonstrated_failure,.reason,.suite' "$regex_fixed_out/report.json") == $'false\nno_parent_failure\nurl-regex-alt' ]] || fail "url-regex-alt fixed parent should be green: $(cat "$regex_fixed_out/report.json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total' "$regex_fixed_out/report.json") == $'4\n0\n4' ]] || fail "url-regex-alt fixed counts: $(jq '.parent_result' "$regex_fixed_out/report.json")"

printf 'test-check-untested-invariants: ok\n'
