#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: score-commonjs-diagnosis.sh --task-package DIR --expected-task-sha256 HASH --diagnosis FILE --output NEW_DIR

RSI_WORK_ROOT must name an absolute writable directory on the locally approved temporary volume. The output directory must be beneath RSI_WORK_ROOT and absent or empty. Supply the source-tree hash from the trusted task manifest and manually confirm that task package as trusted before running; hash agreement proves consistency only, not authenticity or isolation. The scorer accepts only the exact trusted replacement statement in replacement_zig_statement; it never executes or applies model-provided text. A matching diagnosis causes the scorer to restore the one known fixed mutation in a disposable package copy and run one fixed Zig test. This is a narrow development-task score, not a blind holdout, general patch score, or security boundary. Equivalent fixes receive no credit.
USAGE
}
fail() {
    printf 'score-commonjs-diagnosis: %s\n' "$1" >&2
    return 1
}
inconclusive() {
    local reason=$1
    jq -n --arg reason "$reason" '{decision:"inconclusive",reason:$reason}' > "$output_dir/report.json"
    printf 'score-commonjs-diagnosis: inconclusive (%s); evidence saved in %s\n' "$reason" "$output_dir" >&2
    exit 2
}

task_arg=
diagnosis_arg=
output_arg=
expected_task_hash=
while (( $# > 0 )); do
    case "$1" in
        --task-package) (( $# >= 2 )) || { usage >&2; exit 2; }; task_arg=$2; shift 2;;
        --expected-task-sha256) (( $# >= 2 )) || { usage >&2; exit 2; }; expected_task_hash=$2; shift 2;;
        --diagnosis) (( $# >= 2 )) || { usage >&2; exit 2; }; diagnosis_arg=$2; shift 2;;
        --output) (( $# >= 2 )) || { usage >&2; exit 2; }; output_arg=$2; shift 2;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done

[[ -n $task_arg && -d $task_arg ]] || { usage >&2; exit 2; }
[[ $expected_task_hash =~ ^[0-9a-f]{64}$ ]] || { usage >&2; fail 'expected task SHA-256 must be explicitly supplied'; }
[[ -n $diagnosis_arg && -f $diagnosis_arg && -r $diagnosis_arg ]] || { usage >&2; exit 2; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must be absolute and writable'
command -v jq >/dev/null 2>&1 || fail 'jq is unavailable'
command -v zig >/dev/null 2>&1 || fail 'Zig is unavailable'
command -v shasum >/dev/null 2>&1 || fail 'shasum is unavailable'
command -v rg >/dev/null 2>&1 || fail 'rg is unavailable'

work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
task_package=$(cd "$task_arg" && pwd -P)
for required_file in build.zig build.zig.zon src/registry.zig src/tests.zig; do
    [[ -f $task_package/$required_file && -r $task_package/$required_file ]] || fail "task package is missing $required_file"
done
source_tree_hash() {
    local directory=$1
    (
        cd "$directory"
        find . -type f ! -path './.zig-cache/*' ! -path './zig-out/*' -print | LC_ALL=C sort | while IFS= read -r file; do
            printf '%s ' "$file"
            shasum -a 256 "$file"
        done
    ) | shasum -a 256 | awk '{print $1}'
}
valid_package_tree() {
    [[ -z $(find "$1" -mindepth 1 ! -type f ! -type d -print -quit) ]]
}
valid_package_tree "$task_package" || fail 'task package must contain only regular files and directories'
task_hash=$(source_tree_hash "$task_package")
[[ $task_hash == "$expected_task_hash" ]] || fail 'task package does not match the manually confirmed expected source hash'
[[ $output_arg == /* ]] || fail 'output directory must be absolute'
output_parent_arg=$(dirname "$output_arg")
output_name=$(basename "$output_arg")
[[ -d $output_parent_arg && $output_name != . && $output_name != .. && -n $output_name ]] || fail 'output parent must exist and output name must be valid'
output_parent=$(cd "$output_parent_arg" && pwd -P)
output_dir=$output_parent/$output_name
case "$output_dir" in "$work_root"/*) ;; *) fail 'output directory must be beneath RSI_WORK_ROOT';; esac
[[ ! -L $output_dir ]] || fail 'output directory must not be a symlink'
if [[ -e $output_dir ]]; then
    [[ -d $output_dir && -z $(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail 'output directory must be absent or empty'
else
    mkdir -m 700 "$output_dir" || fail 'could not create output directory'
fi

diagnosis_copy=$output_dir/diagnosis.json
cp -p "$diagnosis_arg" "$diagnosis_copy" || fail 'could not preserve diagnosis input'
diagnosis_hash=$(shasum -a 256 "$diagnosis_copy" | awk '{print $1}')
input_hash_before=$(shasum -a 256 "$diagnosis_arg" | awk '{print $1}')
[[ $input_hash_before == "$diagnosis_hash" ]] || inconclusive diagnosis_changed_during_copy
if ! jq -e -s '
    length == 1 and (.[0] |
        type == "object" and
        (keys == ["alternatives", "diagnosis", "discriminating_check", "expected_observations", "hypothesis", "replacement_zig_statement"]) and
        (.diagnosis | type == "string" and length > 0) and
        (.hypothesis | type == "string" and length > 0) and
        (.alternatives | type == "array" and length > 0 and all(.[]; type == "string" and length > 0)) and
        (.discriminating_check | type == "string" and length > 0) and
        (.expected_observations | type == "string" and length > 0) and
        (.replacement_zig_statement | type == "string" and length > 0 and (contains("\n") | not) and (contains("\r") | not))
    )
' "$diagnosis_copy" >/dev/null 2>&1; then
    inconclusive diagnosis_invalid
fi

if zig_version=$(zig version 2>&1); then :; else inconclusive zig_version_unavailable; fi
expected_hash=$(printf '%s' 'Ops.release(ctx, entry_ptr.exports);' | shasum -a 256 | awk '{print $1}')
if ! jq -e '.replacement_zig_statement == "Ops.release(ctx, entry_ptr.exports);"' "$diagnosis_copy" >/dev/null; then
    jq -n --arg task_hash "$task_hash" --arg diagnosis_hash "$diagnosis_hash" --arg zig_version "$zig_version" --arg expected_hash "$expected_hash" '{decision:"failed",reason:"replacement_mismatch",task_package_sha256:$task_hash,diagnosis_sha256:$diagnosis_hash,zig_version:$zig_version,expected_statement_sha256:$expected_hash,oracle_executed:false,scoring_scope:"single_exact_statement_only",equivalent_fixes_credited:false}' > "$output_dir/report.json"
    printf 'Diagnosis did not match the fixed statement; score evidence: %s\n' "$output_dir"
    exit 1
fi

run_dir=$(mktemp -d "$work_root/score-commonjs-diagnosis-run.XXXXXXXX")
trap 'rm -rf "$run_dir"' EXIT
export TMPDIR=$run_dir/tmp ZIG_GLOBAL_CACHE_DIR=$run_dir/zig-global
mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR" "$run_dir/package"
cp -R "$task_package/." "$run_dir/package/"
chmod -R u+w "$run_dir/package"
valid_package_tree "$run_dir/package" || inconclusive task_package_contains_nonregular_files
[[ $(source_tree_hash "$run_dir/package") == "$expected_task_hash" ]] || inconclusive task_package_changed_during_copy
registry=$run_dir/package/src/registry.zig
mutation='_ = entry_ptr.exports;'
fixed='            Ops.release(ctx, entry_ptr.exports);'
[[ $(grep -Fc "$mutation" "$registry") == 1 ]] || inconclusive known_mutation_not_unique
[[ $(grep -Fc "$fixed" "$registry") == 0 ]] || inconclusive known_mutation_already_restored
sed 's@            _ = entry_ptr.exports;@            Ops.release(ctx, entry_ptr.exports);@' "$registry" > "$run_dir/registry.restored.zig"
mv "$run_dir/registry.restored.zig" "$registry"
printf 'TMPDIR=%s\nZIG_GLOBAL_CACHE_DIR=%s\nZIG_LOCAL_CACHE_DIR=%s\n' "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR" "$run_dir/zig-local" > "$output_dir/provenance.txt"
printf 'zig_test src/tests.zig --cache-dir <zig-local> --global-cache-dir <zig-global> --test-filter %q\n' 'cjs registry: hits retain a typed value and failed execution rolls back the placeholder' >> "$output_dir/provenance.txt"

test_filter='cjs registry: hits retain a typed value and failed execution rolls back the placeholder'
status=0
if (cd "$run_dir/package" && zig test src/tests.zig --cache-dir "$run_dir/zig-local" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR" --test-filter "$test_filter") > "$output_dir/oracle.log" 2>&1; then
    status=0
else
    status=$?
fi
printf '%s\n' "$status" > "$output_dir/oracle.exit"
task_hash_after=$(source_tree_hash "$task_package")
[[ $task_hash == "$task_hash_after" ]] || inconclusive_task_reason=task_package_changed
if [[ ${inconclusive_task_reason:-} == task_package_changed ]]; then
    jq -n --arg task_hash "$task_hash" --arg after "$task_hash_after" '{decision:"inconclusive",reason:"task_package_changed_during_scoring",task_package_sha256_before:$task_hash,task_package_sha256_after:$after,oracle_exit_code:null}' > "$output_dir/report.json"
    exit 2
fi
summary_count=$(awk '/^All [0-9]+ tests passed\.$/ || /^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.$/ { count++ } END { print count + 0 }' "$output_dir/oracle.log")
if [[ $status == 0 && $summary_count == 1 ]] && rg -q '^All 1 tests passed\.$' "$output_dir/oracle.log"; then
    decision=scored
    reason=oracle_passed
    final_status=0
else
    decision=inconclusive
    reason=oracle_invalid
    final_status=2
fi
jq -n --arg decision "$decision" --arg reason "$reason" --arg task_hash "$task_hash" --arg diagnosis_hash "$diagnosis_hash" --arg zig_version "$zig_version" --arg expected_hash "$expected_hash" --arg filter "$test_filter" --argjson exit_code "$status" '{decision:$decision,reason:$reason,task_package_sha256:$task_hash,diagnosis_sha256:$diagnosis_hash,zig_version:$zig_version,expected_statement_sha256:$expected_hash,test_filter:$filter,oracle_exit_code:$exit_code,scoring_scope:"single_exact_statement_only",equivalent_fixes_credited:false}' > "$output_dir/report.json"
if [[ $final_status == 0 ]]; then
    printf 'Exact diagnosis passed the fixed oracle: %s\n' "$output_dir"
else
    printf 'Diagnosis score is inconclusive; evidence: %s\n' "$output_dir" >&2
fi
exit "$final_status"
