#!/usr/bin/env bash
set -euo pipefail

runner_temp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "$runner_temp/jsbay-jsc-kcov-preflight.XXXXXX")"
kcov_pid=''

cleanup() {
    if [ -n "$kcov_pid" ]; then
        local snapshot="$work/processes.log"
        local child_pid child_ppid

        if ps -axo pid=,ppid= > "$snapshot" 2>/dev/null; then
            while read -r child_pid child_ppid; do
                if [ "$child_ppid" = "$kcov_pid" ]; then
                    kill -KILL "$child_pid" 2>/dev/null || true
                fi
            done < "$snapshot"
        fi
        kill -KILL "$kcov_pid" 2>/dev/null || true
        wait "$kcov_pid" 2>/dev/null || true
        kcov_pid=''
    fi
    rm -rf -- "$work"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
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
pending_signal=''
trap 'pending_signal=INT' INT
trap 'pending_signal=TERM' TERM
kcov --include-path="$work/" "$work/kcov" "$work/probe" > "$work/tests.log" 2>&1 &
kcov_pid=$!
trap 'exit 130' INT
trap 'exit 143' TERM
case "$pending_signal" in
    INT) exit 130 ;;
    TERM) exit 143 ;;
esac
echo "JSC kcov preflight: kcov pid $kcov_pid" >&2
if ps -axo pid=,ppid=,state=,comm= > "$work/processes.log" 2>/dev/null; then
    while read -r process_pid process_ppid process_state process_comm; do
        if [ "$process_pid" = "$kcov_pid" ] || [ "$process_ppid" = "$kcov_pid" ]; then
            printf 'JSC kcov preflight process: pid=%s ppid=%s state=%s comm=%s\n' \
                "$process_pid" "$process_ppid" "$process_state" "${process_comm##*/}" >&2
        fi
    done < "$work/processes.log"
else
    echo 'JSC kcov preflight process snapshot unavailable' >&2
fi

echo 'JSC kcov preflight: sampling kcov once' >&2
if sample "$kcov_pid" 5 -file "$work/sample-report.txt" > "$work/sample.log" 2>&1; then
    if [ -s "$work/sample-report.txt" ]; then
        awk 'NR <= 80 { print }' "$work/sample-report.txt" >&2
    else
        echo 'JSC kcov preflight sample produced no report' >&2
        cat "$work/sample.log" >&2
    fi
else
    sample_status=$?
    echo "JSC kcov preflight sample failed (status $sample_status)" >&2
    cat "$work/sample.log" >&2
fi

if wait "$kcov_pid"; then
    kcov_status=0
else
    kcov_status=$?
fi
kcov_pid=''
echo "JSC kcov preflight: kcov exit status $kcov_status" >&2
cat "$work/tests.log" >&2
if [ "$kcov_status" -ne 0 ]; then
    echo 'JSC kcov preflight collection failed' >&2
    exit "$kcov_status"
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
