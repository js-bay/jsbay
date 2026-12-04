#!/usr/bin/env bash
# Tests for Codex-free discover-failure.sh and discover-then-patch.sh.
# Fixtures are constructed in the work root; this is a harness check, not a
# product holdout and not general or autonomous RSI.
set -euo pipefail

[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || {
    printf 'RSI_WORK_ROOT must be an absolute writable directory\n' >&2
    exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
discover=$script_dir/discover-failure.sh
wrapper=$script_dir/discover-then-patch.sh
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-discover.XXXXXX")
keep_tmp=false
trap '[[ $keep_tmp == true ]] || rm -rf "$tmp"' EXIT

fail() {
    printf '%s\n' "$1" >&2
    keep_tmp=true
    exit 1
}

# --- parser unit tests (canned logs, no zig) ---
cat > "$tmp/build-listener.log" <<'LOG'
test
+- run test 1 pass, 1 fail (2 total)
error: 'tests.test.add works' failed:
       expected 2, found 1
Build Summary: 1/3 steps succeeded (1 failed); 1/2 tests passed (1 failed)
LOG
[[ $(bash "$discover" --parse-failing-tests "$tmp/build-listener.log") == "tests.test.add works" ]] || fail 'listener failing-test parse'

cat > "$tmp/same-line.log" <<'LOG'
1133/1578 tests.cdp_reference_tests.test.CDP Runtime.evaluate can stop...FAIL (TestUnexpectedResult)
1134/1578 tests.other...OK
1530/1575 tests passed (39 skipped, 6 failed)
LOG
[[ $(bash "$discover" --parse-failing-tests "$tmp/same-line.log") == "tests.cdp_reference_tests.test.CDP Runtime.evaluate can stop" ]] || fail 'same-line failing-test parse'

cat > "$tmp/next-line.log" <<'LOG'
1/2 tests.test.add works...expected 2, found 1
FAIL (TestExpectedEqual)
2/2 tests.test.add identity...OK
1 passed; 0 skipped; 1 failed.
LOG
[[ $(bash "$discover" --parse-failing-tests "$tmp/next-line.log") == "tests.test.add works" ]] || fail 'next-line failing-test parse'

cat > "$tmp/green.log" <<'LOG'
Build Summary: 3/3 steps succeeded; 6/6 tests passed
LOG
cat > "$tmp/string-diff.log" <<'LOG'
6/12 source_map_url.test.source-map url: block comment...
====== expected this output: =========
test.map

======== instead found this: =========
test.map */

FAIL (TestExpectedEqual)
7/12 source_map_url.test.source-map url: no marker...OK
8 passed; 0 skipped; 1 failed.
LOG
[[ $(bash "$discover" --parse-failing-tests "$tmp/string-diff.log") == "source_map_url.test.source-map url: block comment" ]] || fail 'string-diff failing-test parse'

[[ -z $(bash "$discover" --parse-failing-tests "$tmp/green.log") ]] || fail 'green log should have no failing tests'

# usage
set +e
bash "$discover" --parent "$tmp" --output "$tmp/out-usage" >/dev/null 2>"$tmp/usage.err"
usage_ex=$?
set -e
[[ $usage_ex -eq 2 ]] || fail "expected usage exit 2, got $usage_ex"

# --- tiny package fixtures (harness only) ---
make_pkg() {
    local dir=$1
    mkdir -p "$dir/src"
    cat > "$dir/build.zig" <<'BUILD'
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run tests").dependOn(&run_tests.step);
}
BUILD
    # The fingerprint belongs to a throwaway local fixture, not a published package.
    cat > "$dir/build.zig.zon" <<'ZON'
.{
    .name = .jsbay_rsi_discover_fixture,
    .version = "0.0.0",
    .fingerprint = 0xe9ce827dabb3a5c2,
    .minimum_zig_version = "0.17.0",
    .dependencies = .{},
    .paths = .{ "build.zig", "build.zig.zon", "src" },
}
ZON
}

write_tests() {
    local dir=$1
    local body=$2
    cat > "$dir/src/tests.zig" <<TEST
const std = @import("std");
fn add(a: i32, b: i32) i32 {
${body}
}
test "add works" {
    try std.testing.expectEqual(@as(i32, 2), add(1, 1));
}
test "add identity" {
    try std.testing.expectEqual(@as(i32, 1), add(1, 0));
}
TEST
}

broken=$tmp/broken
fixed=$tmp/fixed
make_pkg "$broken"
make_pkg "$fixed"
write_tests "$broken" $'    _ = b;\n    return a;'
write_tests "$fixed" '    return a + b;'

# Broken parent: demonstrated failure, named test, counts 1 failed / 1 passed.
broken_out=$tmp/out-broken
bash "$discover" --parent "$broken" --output "$broken_out" --timeout-seconds 120 -- zig build test --summary all >"$tmp/broken.stdout"
broken_json=$broken_out/report.json
[[ $(jq -r '.demonstrated_failure,.reason' "$broken_json") == $'true\nparent_failure' ]] || fail "broken parent should be a demonstrated failure: $(cat "$broken_json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total,.parent_result.exit' "$broken_json") == $'1\n1\n2\n1' ]] || fail "broken parent counts: $(jq '.parent_result' "$broken_json")"
[[ $(jq -r '.failing_tests | join("\n")' "$broken_json") == "tests.test.add works" ]] || fail "broken parent failing test name: $(jq '.failing_tests' "$broken_json")"

# Fixed parent: no demonstrated failure, no failing names.
fixed_out=$tmp/out-fixed
bash "$discover" --parent "$fixed" --output "$fixed_out" --timeout-seconds 120 -- zig build test --summary all >"$tmp/fixed.stdout"
fixed_json=$fixed_out/report.json
[[ $(jq -r '.demonstrated_failure,.reason' "$fixed_json") == $'false\nno_parent_failure' ]] || fail "fixed parent should have no failure: $(cat "$fixed_json")"
[[ $(jq -r '.parent_result.passed,.parent_result.failed,.parent_result.total,.parent_result.exit' "$fixed_json") == $'2\n0\n2\n0' ]] || fail "fixed parent counts: $(jq '.parent_result' "$fixed_json")"
[[ $(jq -r '.failing_tests | length' "$fixed_json") == 0 ]] || fail "fixed parent should list no failing tests"

# Patches against the broken parent.
mkdir -p "$tmp/patches"
diff -u --label src/tests.zig --label src/tests.zig "$broken/src/tests.zig" "$fixed/src/tests.zig" >"$tmp/patches/good.patch" || [[ $? -eq 1 ]]
[[ -s $tmp/patches/good.patch ]] || fail 'good patch missing'
printf '\n// no-op comment\n' >"$tmp/noop-tests.zig"
cat "$broken/src/tests.zig" "$tmp/noop-tests.zig" >"$tmp/noop-combined.zig"
# Build a comment-only no-op by appending to a copy for the diff.
cp "$broken/src/tests.zig" "$tmp/noop-src.zig"
printf '\n// no-op comment\n' >>"$tmp/noop-src.zig"
diff -u --label src/tests.zig --label src/tests.zig "$broken/src/tests.zig" "$tmp/noop-src.zig" >"$tmp/patches/noop.patch" || [[ $? -eq 1 ]]
[[ -s $tmp/patches/noop.patch ]] || fail 'noop patch missing'

# Discovery-only: failure recorded, no patch applied.
await_out=$tmp/out-await
bash "$wrapper" --parent "$broken" --output "$await_out" --timeout-seconds 120 -- zig build test --summary all >"$tmp/await.stdout"
[[ $(jq -r '.decision,.reason,.experiment' "$await_out/report.json") == $'awaiting_patch\nfailure_recorded_no_patch\nnull' ]] || fail "awaiting_patch: $(cat "$await_out/report.json")"
[[ $(jq -r '.discovery.demonstrated_failure' "$await_out/report.json") == true ]] || fail 'awaiting_patch should preserve discovery'
[[ ! -e $await_out/experiment ]] || fail 'discovery-only run must not create an experiment tree'

# Good patch is promoted only after discovery records a failure.
good_out=$tmp/out-good
bash "$wrapper" \
    --parent "$broken" \
    --patch "$tmp/patches/good.patch" \
    --hypothesis "restore addition so add(1,1) equals 2" \
    --output "$good_out" \
    --timeout-seconds 120 \
    -- zig build test --summary all >"$tmp/good.stdout"
[[ $(jq -r '.decision,.reason' "$good_out/report.json") == $'promote\nparent_failure_fixed_without_regression' ]] || fail "good patch should promote: $(cat "$good_out/report.json")"
[[ $(jq -r '.discovery.demonstrated_failure,.experiment.candidate_result.failed,.experiment.candidate_result.passed' "$good_out/report.json") == $'true\n0\n2' ]] || fail "good patch candidate counts: $(jq '.experiment.candidate_result' "$good_out/report.json")"

# No-op patch: discovery finds the failure, candidate still fails, reject.
noop_out=$tmp/out-noop
bash "$wrapper" \
    --parent "$broken" \
    --patch "$tmp/patches/noop.patch" \
    --hypothesis "comment only, should not fix addition" \
    --output "$noop_out" \
    --timeout-seconds 120 \
    -- zig build test --summary all >"$tmp/noop.stdout"
[[ $(jq -r '.decision,.reason' "$noop_out/report.json") == $'reject\ncandidate_failed' ]] || fail "noop should be rejected: $(cat "$noop_out/report.json")"

# Already-fixed parent: reject without applying the patch.
# Use the good patch even though it will not apply cleanly to the fixed tree;
# the wrapper must short-circuit before git apply.
green_out=$tmp/out-green
bash "$wrapper" \
    --parent "$fixed" \
    --patch "$tmp/patches/good.patch" \
    --hypothesis "should not be applied because the parent already passes" \
    --output "$green_out" \
    --timeout-seconds 120 \
    -- zig build test --summary all >"$tmp/green.stdout"
[[ $(jq -r '.decision,.reason,.experiment' "$green_out/report.json") == $'reject\nno_parent_failure\nnull' ]] || fail "fixed parent should short-circuit: $(cat "$green_out/report.json")"
[[ ! -e $green_out/experiment ]] || fail 'green parent must not apply a patch or create an experiment tree'

printf 'test-discover-failure: ok\n'
