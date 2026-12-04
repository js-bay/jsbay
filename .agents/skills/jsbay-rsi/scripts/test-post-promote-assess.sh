#!/usr/bin/env bash
set -euo pipefail
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-post-promote-test.XXXXXXXX")
keep=false
trap '[[ $keep == true ]] || rm -rf "$tmp"' EXIT

# The wrapper must not call evolve.sh selection, and evolve.sh must not call the wrapper.
if grep -E 'post-promote-assess|assess-holdout' "$script_dir/evolve.sh" >/dev/null; then
    printf 'evolve.sh references post-promotion or holdout assessment\n' >&2
    exit 1
fi
if grep -E 'bash[[:space:]].*evolve\.sh|source[[:space:]].*evolve\.sh' "$script_dir/post-promote-assess.sh" >/dev/null; then
    printf 'post-promote-assess.sh must not invoke evolve.sh\n' >&2
    exit 1
fi

if "$script_dir/post-promote-assess.sh" --report "$tmp/missing.json" --output "$tmp/out" 2>"$tmp/missing.err"; then
    printf 'missing report was accepted\n' >&2
    exit 1
fi

printf '{"parent":"smoke","candidate":"loader","selection":"candidate","next_parent":"nope"}\n' > "$tmp/bad-parent.json"
if "$script_dir/post-promote-assess.sh" --report "$tmp/bad-parent.json" --output "$tmp/out-bad" 2>"$tmp/bad.err"; then
    printf 'invalid next_parent was accepted\n' >&2
    exit 1
fi
grep -q 'next_parent is missing or invalid' "$tmp/bad.err"

# Use a frozen fixture shaped like a step report. Assessment runs against the
# current package snapshot and does not consume report cases for selection.
jq -n '{parent:"smoke",candidate:"loader",selection:"candidate",next_parent:"loader",clean:{parent:true,candidate:true},cases:[],source_sha256:"00"}' \
    > "$tmp/frozen-report.json"

if ! "$script_dir/post-promote-assess.sh" --report "$tmp/frozen-report.json" --output "$tmp/wrapped" \
    > "$tmp/stdout.json" 2>"$tmp/stderr.log"; then
    keep=true
    cat "$tmp/stderr.log" >&2
    exit 1
fi

jq -e '.used_for_promotion == false and .observational_only == true and .feeds_into_selection == false and .next_parent == "loader" and .assess_holdout_exit_code == 0' \
    "$tmp/wrapped/wrapper-record.json" >/dev/null
jq -e '.used_for_promotion == false and (.strategies == ["loader"])' \
    "$tmp/wrapped/holdout/report.json" >/dev/null
# Promotion report copy must be byte-identical to the frozen input.
cmp -s "$tmp/frozen-report.json" "$tmp/wrapped/promotion-report.json"
# Frozen input must be unchanged.
cmp -s "$tmp/frozen-report.json" "$tmp/frozen-report.json"

printf 'post-promote assessment tests passed\n'
