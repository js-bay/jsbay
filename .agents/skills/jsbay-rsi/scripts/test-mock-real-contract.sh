#!/usr/bin/env bash
# Contract: the documented strategy model, the mock zig in test-evolve.sh, and real
# zig+classify() agree on the three train mutations. This does not run evolve.sh promotion.
set -euo pipefail

[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=.agents/skills/jsbay-rsi/scripts/strategy-model.sh
source "$script_dir/strategy-model.sh"
# shellcheck source=.agents/skills/jsbay-rsi/scripts/evolve.sh
source "$script_dir/evolve.sh"

root=$(cd "$script_dir/../../../.." && pwd)
package_dir=$root/libs/commonjs
work=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-contract.XXXXXXXX")
keep=false
trap '[[ $keep == true ]] || rm -rf "$work"' EXIT
export TMPDIR=$work/tmp ZIG_GLOBAL_CACHE_DIR=$work/zig-global
mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR" "$work/logs" "$work/snapshot"
create_snapshot "$package_dir" "$work/snapshot/commonjs"
: "${snapshot_sha256:?snapshot hash missing}"

# The mock zig stub in test-evolve.sh must implement the documented model,
# including the cycle-3 explicit change that smoke detects train_root.
# shellcheck disable=SC2016
if ! grep -Fq 'if (( root_error || registry_error || bare_error )); then detected=1; fi' "$script_dir/test-evolve.sh"; then
    printf 'test-evolve.sh mock full no longer matches the documented strategy model\n' >&2
    keep=true
    exit 1
fi
if grep -Fq 'if (( registry_error || bare_error )); then detected=1; fi' "$script_dir/test-evolve.sh"; then
    printf 'test-evolve.sh still contains the old mock full that misses train_root\n' >&2
    keep=true
    exit 1
fi
# shellcheck disable=SC2016
if grep -Fq 'if [[ $strategy == smoke ]]; then printf' "$script_dir/test-evolve.sh"; then
    printf 'test-evolve.sh mock still short-circuits smoke as always-missed\n' >&2
    keep=true
    exit 1
fi
# shellcheck disable=SC2016
if ! grep -Fq 'if [[ $strategy == smoke ]]; then' "$script_dir/test-evolve.sh" || ! grep -Fq 'if (( root_error )); then detected=1; fi' "$script_dir/test-evolve.sh"; then
    printf 'test-evolve.sh mock smoke does not detect the root-separator mutation\n' >&2
    keep=true
    exit 1
fi

apply_train_mutation() {
    local copy=$1 case_name=$2 file expression anchor
    case "$case_name" in
        train_root)
            file=$copy/src/loader.zig
            anchor='if (i == 1) return path[0..1];'
            expression='s@if (i == 1) return path\[0\.\.1\];@if (i == 1) return ".";@'
            ;;
        train_bare)
            file=$copy/src/loader.zig
            anchor='    return ".";'
            expression='s@    return "\.";@    return "";@'
            ;;
        train_registry)
            file=$copy/src/registry.zig
            anchor='error.Compile => error.CompileFailed,'
            expression='s@error\.Compile => error.CompileFailed,@error.Compile => error.CallFailed,@'
            ;;
        *) return 1;;
    esac
    [[ $(grep -Fc "$anchor" "$file") == 1 ]] || { printf 'anchor not unique for %s\n' "$case_name" >&2; return 1; }
    sed "$expression" "$file" > "$TMPDIR/mutated.zig"
    mv "$TMPDIR/mutated.zig" "$file"
}

run_real() {
    local copy=$1 strategy=$2 log=$3
    local -a args=(test src/tests.zig --cache-dir "$copy/.case-cache" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR")
    case "$strategy" in
        smoke) args+=(--test-filter 'public package');;
        loader) args+=(--test-filter 'cjs loader');;
        full) ;;
        *) return 1;;
    esac
    local status=0
    if (cd "$copy" && zig "${args[@]}") > "$log" 2>&1; then status=0; else status=$?; fi
    printf '%s\n' "$status"
}

rows='[]'
disagreements=0
for case_name in train_root train_registry train_bare; do
    for strategy in smoke loader full; do
        model=$(strategy_model_result "$case_name" "$strategy")
        temp=$(mktemp -d "$TMPDIR/case.XXXXXXXX")
        copy=$temp/commonjs
        cp -R "$work/snapshot/commonjs" "$copy"
        chmod -R u+w "$copy"
        # clean must pass
        clog=$work/logs/clean-${case_name}-${strategy}.log
        cstatus=$(run_real "$copy" "$strategy" "$clog")
        cresult=$(classify "$cstatus" "$clog" true)
        if [[ $cresult != missed ]]; then
            printf 'clean %s %s was %s, expected missed\n' "$case_name" "$strategy" "$cresult" >&2
            keep=true
            exit 1
        fi
        apply_train_mutation "$copy" "$case_name"
        log=$work/logs/${case_name}-${strategy}.log
        status=$(run_real "$copy" "$strategy" "$log")
        real=$(classify "$status" "$log" true)
        printf '%s\n' "$status" > "$work/logs/${case_name}-${strategy}.exit"
        agree=false
        [[ $real == "$model" ]] && agree=true
        if [[ $agree != true ]]; then
            disagreements=$((disagreements + 1))
            printf 'DISAGREE %s %s model=%s real=%s\n' "$case_name" "$strategy" "$model" "$real" >&2
        fi
        rows=$(jq -c --arg case "$case_name" --arg strategy "$strategy" --arg model "$model" --arg real "$real" --argjson exit "$status" --argjson agree "$agree" \
            '. + [{case:$case,strategy:$strategy,model:$model,real:$real,exit_code:$exit,agree:$agree}]' <<< "$rows")
        rm -rf "$temp"
    done
done

jq -n --argjson rows "$rows" --arg snapshot "$snapshot_sha256" --arg zig "$(zig version)" --argjson disagreements "$disagreements" \
    '{experiment:"mock_real_strategy_contract",source_sha256:$snapshot,zig_version:$zig,disagreements:$disagreements,rows:$rows}' \
    > "$work/report.json"
# Also copy to a stable location if the caller set one? The test just checks disagreements==0.
if (( disagreements != 0 )); then
    keep=true
    cat "$work/report.json" >&2
    printf 'strategy model and real classify() disagreed on %s cells\n' "$disagreements" >&2
    exit 1
fi
# Publish a copy under RSI_WORK_ROOT for operators (the work dir is removed on success).
mkdir -p "$RSI_WORK_ROOT/contract-last"
cp "$work/report.json" "$RSI_WORK_ROOT/contract-last/report.json"
printf 'strategy model and real classify() agreed on all 9 train cells\n'
