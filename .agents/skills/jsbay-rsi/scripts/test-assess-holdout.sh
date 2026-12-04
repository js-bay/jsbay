#!/usr/bin/env bash
set -euo pipefail
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Promotion evaluator must not mention reserved holdout case names.
if grep -E 'holdout_retain|holdout_backslash|holdout_clear_release' "$script_dir/evolve.sh" >/dev/null; then
    printf 'evolve.sh references reserved holdout case names\n' >&2
    exit 1
fi

tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-holdout-test.XXXXXXXX")
keep=false
trap '[[ $keep == true ]] || rm -rf "$tmp"' EXIT

if "$script_dir/assess-holdout.sh" --strategy nope --output "$tmp/bad" 2>"$tmp/bad.err"; then
    printf 'invalid strategy was accepted\n' >&2
    exit 1
fi
grep -q 'invalid strategy' "$tmp/bad.err"

if RSI_WORK_ROOT="$tmp" "$script_dir/assess-holdout.sh" --strategy full --output /tmp/not-under-root 2>"$tmp/root.err"; then
    printf 'output outside RSI_WORK_ROOT was accepted\n' >&2
    exit 1
fi

out=$tmp/assessment
mkdir -p "$out"
# The directory is created empty by the test... assess-holdout requires absent or empty.
# We'll pass a path that does not exist yet.
if ! RSI_WORK_ROOT="$tmp" "$script_dir/assess-holdout.sh" --strategy smoke --strategy loader --strategy full --output "$tmp/report-dir" \
    > "$tmp/stdout.json" 2>"$tmp/stderr.log"; then
    keep=true
    cat "$tmp/stderr.log" >&2
    exit 1
fi
report=$tmp/report-dir/report.json
jq -e '.used_for_promotion == false and (.strategies | sort == ["full", "loader", "smoke"]) and ([.cases[].case] | sort == ["holdout_backslash", "holdout_clear_release", "holdout_retain"])' "$report" >/dev/null

jq -e '.cases[] | select(.case == "holdout_backslash") | .strategies | map({strategy, scored_as}) | sort_by(.strategy) == [
    {"strategy":"full","scored_as":"detected"},
    {"strategy":"loader","scored_as":"detected"},
    {"strategy":"smoke","scored_as":"detected"}
]' "$report" >/dev/null

jq -e '.cases[] | select(.case == "holdout_retain") | (.strategies[] | select(.strategy == "smoke") | .scored_as == "missed") and (.strategies[] | select(.strategy == "loader") | .scored_as == "missed") and (.strategies[] | select(.strategy == "full") | .raw_result == "crashed" and .scored_as == "detected" and .via == "focused_after_crash")' "$report" >/dev/null

# clear() leak: smoke/loader should not run registry tests; full may crash then focus-detect.
jq -e '.cases[] | select(.case == "holdout_clear_release") | (.strategies[] | select(.strategy == "smoke") | .scored_as == "missed") and (.strategies[] | select(.strategy == "loader") | .scored_as == "missed") and (.strategies[] | select(.strategy == "full") | .scored_as == "detected")' "$report" >/dev/null

cp "$report" "$RSI_WORK_ROOT/holdout-assessment-last.json" 2>/dev/null || true
printf 'reserved holdout assessment tests passed\n'
