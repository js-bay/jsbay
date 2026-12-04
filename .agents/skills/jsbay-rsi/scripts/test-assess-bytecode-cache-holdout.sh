#!/usr/bin/env bash
set -euo pipefail
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Promotion evaluator must not mention this reserved holdout or its assessor.
if grep -E 'holdout_dotdot_component|assess-bytecode-cache-holdout|isSafeComponent' "$script_dir/evolve.sh" >/dev/null; then
    printf 'evolve.sh references bytecode_cache reserved holdout\n' >&2
    exit 1
fi

tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-bc-holdout-test.XXXXXXXX")
keep=false
trap '[[ $keep == true ]] || rm -rf "$tmp"' EXIT

if "$script_dir/assess-bytecode-cache-holdout.sh" --output /tmp/not-under-root 2>"$tmp/root.err"; then
    printf 'output outside RSI_WORK_ROOT was accepted\n' >&2
    exit 1
fi
grep -q 'beneath RSI_WORK_ROOT' "$tmp/root.err"

if ! RSI_WORK_ROOT="$tmp" "$script_dir/assess-bytecode-cache-holdout.sh" --output "$tmp/report-dir" \
    >"$tmp/assess.out" 2>"$tmp/assess.err"; then
    printf 'assessor failed unexpectedly\n' >&2
    cat "$tmp/assess.out" "$tmp/assess.err" >&2
    keep=true
    exit 1
fi

report=$tmp/report-dir/report.json
jq -e '.used_for_promotion == false and .observational_only == true and .feeds_into_selection == false and .visible_to_commonjs_evolve == false and .package == "libs/bytecode_cache" and .clean_exit == 0' "$report" >/dev/null
jq -e '.cases == [{
    case: "holdout_dotdot_component",
    mutation_applied: true,
    mutated_exit: 1,
    scored_as: "detected",
    clean_log: "logs/clean.log",
    mutated_log: "logs/holdout_dotdot_component.log",
    mutation_error: null
}]' "$report" >/dev/null

printf 'reserved bytecode_cache holdout assessment tests passed\n'
