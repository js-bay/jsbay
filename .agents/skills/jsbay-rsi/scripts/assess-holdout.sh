#!/usr/bin/env bash
# Assess reserved holdout faults against one or more already chosen strategies.
# Holdout cases are never read by evolve.sh promotion or --step/--resume selection.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: assess-holdout.sh --strategy NAME [--strategy NAME] ... --output DIR

RSI_WORK_ROOT must be an absolute writable directory. DIR must be beneath it and
absent or empty. Strategies are smoke, loader, or full — the same filters as
evolve.sh. Reserved faults (holdout_retain, holdout_backslash, holdout_clear_release)
are not part of the evolve training set and do not change a promotion decision.

If a strategy run is classified crashed, a case-specific focused test is run on a
fresh copy. When that focused test is detected, scored_as is detected; otherwise
scored_as stays crashed. classify() itself is unchanged by this fallback.
This is an assessment helper, not a holdout enforcer, sandbox, or proof of
general improvement.
USAGE
}

fail() { printf 'assess-holdout: %s\n' "$1" >&2; return 1; }

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=.agents/skills/jsbay-rsi/scripts/evolve.sh
source "$script_dir/evolve.sh"
root=$(cd "$script_dir/../../../.." && pwd)
package_dir=$root/libs/commonjs

strategies=()
output_arg=
while (( $# > 0 )); do
    case "$1" in
        --strategy)
            (( $# >= 2 )) || { usage >&2; exit 2; }
            case "$2" in smoke|loader|full) strategies+=("$2");;
                *) fail "invalid strategy $2";;
            esac
            shift 2
            ;;
        --output)
            (( $# >= 2 )) || { usage >&2; exit 2; }
            output_arg=$2
            shift 2
            ;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done
(( ${#strategies[@]} > 0 )) || { usage >&2; fail 'at least one --strategy is required'; }
[[ -n $output_arg && $output_arg == /* ]] || { usage >&2; fail 'output directory must be an absolute path'; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must name an absolute writable directory'

work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
output_parent=$(cd "$(dirname "$output_arg")" && pwd -P)
output_name=$(basename "$output_arg")
output_dir=$output_parent/$output_name
case "$output_dir" in "$work_root"/*) ;; *) fail 'output directory must be beneath RSI_WORK_ROOT';; esac
if [[ -e $output_dir ]]; then
    [[ -d $output_dir && -z $(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail 'output directory must be absent or empty'
else
    mkdir -m 700 "$output_dir" || fail 'could not create output directory'
fi

run_dir=$(mktemp -d "$work_root/jsbay-rsi-holdout.XXXXXXXX")
export TMPDIR=$run_dir/tmp ZIG_GLOBAL_CACHE_DIR=$run_dir/zig-global
mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR" "$output_dir/logs"
snapshot_dir=$run_dir/snapshot/commonjs
create_snapshot "$package_dir" "$snapshot_dir"
: "${snapshot_sha256:?snapshot hash missing}"

apply_holdout_mutation() {
    local copy=$1 case_name=$2
    local path oldf newf
    oldf=$run_dir/holdout-old.txt
    newf=$run_dir/holdout-new.txt
    case "$case_name" in
        holdout_retain)
            path=$copy/src/registry.zig
            printf '%s' '                    Ops.release(ctx, entry_ptr.exports);' >"$oldf"
            printf '%s' '                    _ = entry_ptr.exports;' >"$newf"
            ;;
        holdout_backslash)
            path=$copy/src/loader.zig
            printf '%s' $'        if (c == \'/\' or c == \'\\\\\') {' >"$oldf"
            printf '%s' $'        if (c == \'/\') {' >"$newf"
            ;;
        holdout_clear_release)
            path=$copy/src/registry.zig
            printf '%s' '            while (it.next()) |entry| Ops.release(ctx, entry.value_ptr.exports);' >"$oldf"
            printf '%s' '            while (it.next()) |entry| { _ = entry; _ = ctx; }' >"$newf"
            ;;
        *)
            fail "unknown holdout case $case_name"
            ;;
    esac
    node "$script_dir/edit-text.mjs" replace-once "$path" "$oldf" "$newf" "$case_name"
}

focused_filter_for() {
    case "$1" in
        holdout_retain)
            printf '%s\n' 'cjs registry: hits retain a typed value and failed execution rolls back the placeholder'
            ;;
        holdout_backslash)
            printf '%s\n' 'cjs loader: absent resolver and borrowed host output need no release callback'
            ;;
        holdout_clear_release)
            printf '%s\n' 'cjs registry: hits retain a typed value and failed execution rolls back the placeholder'
            ;;
        *) return 1;;
    esac
}

run_zig() {
    local copy=$1 strategy=$2 log=$3
    local -a args=(test src/tests.zig --cache-dir "$copy/.case-cache" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR")
    case "$strategy" in
        smoke) args+=(--test-filter 'public package');;
        loader) args+=(--test-filter 'cjs loader');;
        full) ;;
        focused)
            [[ -n ${4:-} ]] || return 1
            args+=(--test-filter "$4")
            ;;
        *) return 1;;
    esac
    local status=0
    if (cd "$copy" && zig "${args[@]}") > "$log" 2>&1; then status=0; else status=$?; fi
    printf '%s\n' "$status"
}

prepare_copy() {
    local dest=$1
    mkdir -p "$(dirname "$dest")"
    cp -R "$snapshot_dir" "$dest"
    chmod -R u+w "$dest"
}

cases=(holdout_retain holdout_backslash holdout_clear_release)
report_cases='[]'
for case_name in "${cases[@]}"; do
    case_rows='[]'
    for strategy in "${strategies[@]}"; do
        # clean
        temp=$(mktemp -d "$TMPDIR/case.XXXXXXXX")
        copy=$temp/commonjs
        prepare_copy "$copy"
        clog=$output_dir/logs/${case_name}-clean-${strategy}.log
        cstatus=$(run_zig "$copy" "$strategy" "$clog")
        cresult=$(classify "$cstatus" "$clog" true)
        printf '%s\n' "$cstatus" > "$output_dir/logs/${case_name}-clean-${strategy}.exit"
        rm -rf "$temp"
        clean_ok=false
        [[ $cresult == missed ]] && clean_ok=true

        temp=$(mktemp -d "$TMPDIR/case.XXXXXXXX")
        copy=$temp/commonjs
        prepare_copy "$copy"
        apply_holdout_mutation "$copy" "$case_name"
        log=$output_dir/logs/${case_name}-${strategy}.log
        status=$(run_zig "$copy" "$strategy" "$log")
        raw=$(classify "$status" "$log" "$clean_ok")
        printf '%s\n' "$status" > "$output_dir/logs/${case_name}-${strategy}.exit"
        rm -rf "$temp"

        focused_result=null
        focused_exit=null
        scored=$raw
        via=primary
        if [[ $raw == crashed ]]; then
            filter=$(focused_filter_for "$case_name")
            temp=$(mktemp -d "$TMPDIR/case.XXXXXXXX")
            copy=$temp/commonjs
            prepare_copy "$copy"
            apply_holdout_mutation "$copy" "$case_name"
            flog=$output_dir/logs/${case_name}-focused-after-${strategy}.log
            fstatus=$(run_zig "$copy" focused "$flog" "$filter")
            # focused clean is assumed from the same package clean of this strategy family;
            # re-check focused on an unmutated tree.
            ctemp=$(mktemp -d "$TMPDIR/case.XXXXXXXX")
            ccopy=$ctemp/commonjs
            prepare_copy "$ccopy"
            fclog=$output_dir/logs/${case_name}-focused-clean-after-${strategy}.log
            fcstatus=$(run_zig "$ccopy" focused "$fclog" "$filter")
            fcresult=$(classify "$fcstatus" "$fclog" true)
            f_clean_ok=false
            [[ $fcresult == missed ]] && f_clean_ok=true
            fresult=$(classify "$fstatus" "$flog" "$f_clean_ok")
            printf '%s\n' "$fstatus" > "$output_dir/logs/${case_name}-focused-after-${strategy}.exit"
            focused_result=$fresult
            focused_exit=$fstatus
            if [[ $fresult == detected ]]; then
                scored=detected
                via=focused_after_crash
            fi
            rm -rf "$temp" "$ctemp"
        fi

        if [[ $focused_result == null ]]; then
            case_rows=$(jq -c --arg strategy "$strategy" --arg raw "$raw" --arg scored "$scored" --arg via "$via" \
                --argjson exit "$status" --arg clean "$cresult" --argjson clean_ok "$clean_ok" \
                '. + [{strategy:$strategy,raw_result:$raw,scored_as:$scored,via:$via,exit_code:$exit,clean_result:$clean,clean_ok:$clean_ok,focused_result:null,focused_exit_code:null}]' <<< "$case_rows")
        else
            case_rows=$(jq -c --arg strategy "$strategy" --arg raw "$raw" --arg scored "$scored" --arg via "$via" \
                --argjson exit "$status" --arg clean "$cresult" --argjson clean_ok "$clean_ok" \
                --arg focused "$focused_result" --argjson fexit "$focused_exit" \
                '. + [{strategy:$strategy,raw_result:$raw,scored_as:$scored,via:$via,exit_code:$exit,clean_result:$clean,clean_ok:$clean_ok,focused_result:$focused,focused_exit_code:$fexit}]' <<< "$case_rows")
        fi
    done
    report_cases=$(jq -c --arg case "$case_name" --argjson rows "$case_rows" '. + [{case:$case,strategies:$rows}]' <<< "$report_cases")
done

jq -n \
    --arg source_sha256 "$snapshot_sha256" \
    --arg zig_version "$(zig version)" \
    --argjson strategies "$(printf '%s\n' "${strategies[@]}" | jq -R . | jq -s .)" \
    --argjson cases "$report_cases" \
    '{assessment:"reserved_holdout",source_sha256:$source_sha256,zig_version:$zig_version,strategies:$strategies,used_for_promotion:false,cases:$cases}' \
    > "$output_dir/report.json"
cat "$output_dir/report.json"
