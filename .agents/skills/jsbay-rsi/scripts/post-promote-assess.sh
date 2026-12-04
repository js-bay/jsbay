#!/usr/bin/env bash
# After a promotion (or rejection) report is frozen, assess reserved holdout
# faults with the report's next_parent strategy. Holdout results are observational
# only: this command never edits the report, never runs select_cases, and never
# feeds scores back into evolve.sh promotion.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: post-promote-assess.sh --report REPORT.json --output DIR

RSI_WORK_ROOT must be an absolute writable directory. DIR must be beneath it
and absent or empty. REPORT.json must be a readable evolve step/resume report
with next_parent equal to smoke, loader, or full. The command records the
report hash and next_parent, then runs assess-holdout.sh --strategy <next_parent>
into DIR/holdout/. It does not change the report or the promotion decision.
USAGE
}

fail() { printf 'post-promote-assess: %s\n' "$1" >&2; return 1; }

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
report_arg=
output_arg=
while (( $# > 0 )); do
    case "$1" in
        --report) (( $# >= 2 )) || { usage >&2; exit 2; }; report_arg=$2; shift 2;;
        --output) (( $# >= 2 )) || { usage >&2; exit 2; }; output_arg=$2; shift 2;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done

[[ -n $report_arg && -f $report_arg && -r $report_arg && -s $report_arg ]] || { usage >&2; fail 'report is missing or unreadable'; }
[[ -n $output_arg && $output_arg == /* ]] || { usage >&2; fail 'output directory must be an absolute path'; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must name an absolute writable directory'

work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
output_parent=$(cd "$(dirname "$output_arg")" && pwd -P)
output_dir=$output_parent/$(basename "$output_arg")
case "$output_dir" in "$work_root"/*) ;; *) fail 'output directory must be beneath RSI_WORK_ROOT';; esac
if [[ -e $output_dir ]]; then
    [[ -d $output_dir && -z $(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail 'output directory must be absent or empty'
else
    mkdir -m 700 "$output_dir" || fail 'could not create output directory'
fi

cp -- "$report_arg" "$output_dir/promotion-report.json"
report_sha=$(shasum -a 256 "$output_dir/promotion-report.json" | awk '{print $1}')
next_parent=$(jq -r 'if type == "object" then (.next_parent // empty) else empty end' "$output_dir/promotion-report.json")
case "$next_parent" in
    smoke|loader|full) ;;
    *) fail "report next_parent is missing or invalid: ${next_parent:-<empty>}";;
esac
selection=$(jq -r '.selection // empty' "$output_dir/promotion-report.json")

holdout_dir=$output_dir/holdout
set +e
"$script_dir/assess-holdout.sh" --strategy "$next_parent" --output "$holdout_dir" \
    > "$output_dir/assess-holdout.stdout" 2> "$output_dir/assess-holdout.stderr"
assess_exit=$?
set -e

jq -n \
    --arg report_sha "$report_sha" \
    --arg next_parent "$next_parent" \
    --arg selection "$selection" \
    --argjson assess_exit "$assess_exit" \
    --arg holdout "$holdout_dir/report.json" \
    '{wrapper:"post-promote-assess",used_for_promotion:false,observational_only:true,feeds_into_selection:false,promotion_report_sha256:$report_sha,next_parent:$next_parent,promotion_selection:(if $selection == "" then null else $selection end),assess_holdout_exit_code:$assess_exit,holdout_report:$holdout,note:"Holdout results are observational and must not be used to change the frozen promotion decision."}' \
    > "$output_dir/wrapper-record.json"
cat "$output_dir/wrapper-record.json"
if (( assess_exit != 0 )); then
    printf 'post-promote-assess: assess-holdout.sh exited %s; evidence saved in %s\n' "$assess_exit" "$output_dir" >&2
    exit "$assess_exit"
fi
