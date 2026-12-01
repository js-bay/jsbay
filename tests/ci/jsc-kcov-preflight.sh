#!/usr/bin/env bash
set -euo pipefail

runner_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "$runner_temp/jsbay-jsc-kcov-preflight.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
export ZIG_GLOBAL_CACHE_DIR="$work/zig-global-cache"

if [ "$(kcov --version)" != 'kcov 43' ]; then
    echo 'kcov 43 is required for the JSC coverage preflight' >&2
    exit 1
fi

cat > "$work/probe.zig" <<'ZIG'
const std = @import("std");

test "kcov records Zig test coverage" {
    try std.testing.expectEqual(@as(u8, 2), 1 + 1);
}
ZIG

echo 'JSC kcov preflight: compiling probe' >&2
if ! zig test --test-no-exec "$work/probe.zig" --cache-dir "$work/zig-cache" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR" -femit-bin="$work/probe" > "$work/compile.log" 2>&1; then
    cat "$work/compile.log" >&2
    exit 1
fi
echo 'JSC kcov preflight: compilation complete' >&2

mkdir -p "$work/kcov"
echo 'JSC kcov preflight: starting kcov' >&2
if ! kcov --include-path="$work/" "$work/kcov" "$work/probe" 2>&1 | tee "$work/tests.log"; then
    echo 'JSC kcov preflight collection failed' >&2
    exit 1
fi

if ! node scripts/quality/zig-coverage-summary.mjs --no-skips < "$work/tests.log" > "$work/tests.json"; then
    echo 'JSC kcov preflight did not produce one passing test summary' >&2
    exit 1
fi
reports=("$work/kcov"/probe.*/cobertura.xml)
if [ "${#reports[@]}" -ne 1 ] || [ ! -s "${reports[0]}" ] || ! grep -Eq '<line[^>]*hits="[1-9][0-9]*"' "${reports[0]}"; then
    echo 'JSC kcov preflight did not record a covered Zig line' >&2
    exit 1
fi

echo 'JSC kcov preflight: test summary' >&2
echo 'JSC kcov preflight passed:' >&2
cat "$work/tests.json" >&2
printf 'Cobertura probe report bytes: %s\n' "$(wc -c < "${reports[0]}" | tr -d ' ')" >&2
