#!/usr/bin/env bash
set -euo pipefail

runner_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "$runner_temp/jsbay-jsc-kcov-preflight.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
export ZIG_GLOBAL_CACHE_DIR="$work/zig-global-cache"

echo 'JSC kcov preflight: runner groups' >&2
if id -Gn; then
    :
else
    check_status=$?
    echo "id -Gn check failed (status $check_status)" >&2
fi

echo 'JSC kcov preflight: DevToolsSecurity status' >&2
if /usr/sbin/DevToolsSecurity -status; then
    :
else
    check_status=$?
    echo "DevToolsSecurity status check failed (status $check_status)" >&2
fi

echo 'JSC kcov preflight: _developer membership' >&2
if current_user="$(id -un 2>/dev/null)" && command -v dseditgroup >/dev/null 2>&1; then
    if dseditgroup -o checkmember -m "$current_user" _developer > "$work/developer-membership.log" 2>&1; then
        membership="$(awk 'NR == 1 { print $1 }' "$work/developer-membership.log")"
        case "$membership" in
            yes) echo 'Current user is a member of _developer' >&2 ;;
            no) echo 'Current user is not a member of _developer' >&2 ;;
            *) echo 'dseditgroup returned an unrecognized membership result' >&2 ;;
        esac
    else
        check_status=$?
        echo "dseditgroup membership check failed (status $check_status)" >&2
    fi
else
    echo 'dseditgroup or current-user lookup unavailable' >&2
fi

kcov_path="$(command -v kcov || true)"
echo 'JSC kcov preflight: kcov signature entitlements' >&2
if [ -n "$kcov_path" ] && command -v codesign >/dev/null 2>&1; then
    if codesign -d --entitlements :- "$kcov_path" > "$work/kcov-entitlements.log" 2>&1; then
        cat "$work/kcov-entitlements.log" >&2
    else
        check_status=$?
        echo "kcov signature entitlement check failed (status $check_status)" >&2
        cat "$work/kcov-entitlements.log" >&2
    fi
else
    echo 'kcov or codesign unavailable for entitlement check' >&2
fi

if [ -n "$kcov_path" ]; then
    kcov_version="$("$kcov_path" --version 2>/dev/null || true)"
else
    kcov_version=''
fi
if [ "$kcov_version" != 'kcov 43' ]; then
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
