#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: assemble-pair-results.sh --pair DIR --parent-score DIR --candidate-score DIR --task-id ID --task-input-sha256 HASH --task-package-sha256 HASH --confirm-task-link --output NEW_DIR

This tool validates trusted pair and scorer JSON records, then passes one binary task outcome and the measured per-run resources to verify-observations.sh. A promotion means only that the submitted records satisfy the declared single-task rule. It does not prove record authenticity, task independence, isolation, or full experiment cost. It never executes model-generated text.
USAGE
}
fail() {
    printf 'assemble-pair-results: %s\n' "$1" >&2
    return 1
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
verifier=$script_dir/verify-observations.sh
pair_arg=
parent_score_arg=
candidate_score_arg=
task_id=
task_input_sha=
task_package_sha=
confirm_task_link=false
output_arg=
while (( $# > 0 )); do
    case "$1" in
        --pair) (( $# >= 2 )) || { usage >&2; exit 2; }; pair_arg=$2; shift 2;;
        --parent-score) (( $# >= 2 )) || { usage >&2; exit 2; }; parent_score_arg=$2; shift 2;;
        --candidate-score) (( $# >= 2 )) || { usage >&2; exit 2; }; candidate_score_arg=$2; shift 2;;
        --task-id) (( $# >= 2 )) || { usage >&2; exit 2; }; task_id=$2; shift 2;;
        --task-input-sha256) (( $# >= 2 )) || { usage >&2; exit 2; }; task_input_sha=$2; shift 2;;
        --task-package-sha256) (( $# >= 2 )) || { usage >&2; exit 2; }; task_package_sha=$2; shift 2;;
        --confirm-task-link) confirm_task_link=true; shift;;
        --output) (( $# >= 2 )) || { usage >&2; exit 2; }; output_arg=$2; shift 2;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done
[[ -d $pair_arg && -d $parent_score_arg && -d $candidate_score_arg ]] || { usage >&2; exit 2; }
[[ $task_id =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || fail 'task ID must be a nonempty stable identifier'
[[ $task_input_sha =~ ^[0-9a-f]{64}$ ]] || fail 'task input SHA-256 must be 64 lowercase hexadecimal characters'
[[ $task_package_sha =~ ^[0-9a-f]{64}$ ]] || fail 'task package SHA-256 must be 64 lowercase hexadecimal characters'
[[ $confirm_task_link == true ]] || fail 'operator confirmation of task text to package relation is required'
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must be absolute and writable'
command -v jq >/dev/null 2>&1 || fail 'jq is unavailable'
command -v shasum >/dev/null 2>&1 || fail 'shasum is unavailable'
[[ -x $verifier ]] || fail 'verify-observations.sh is unavailable'
work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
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
mkdir -m 700 "$output_dir/inputs"

write_inconclusive() {
    local reason=$1
    jq -n --arg reason "$reason" --arg task_id "$task_id" --arg input_sha "$task_input_sha" --arg package_sha "$task_package_sha" '{decision:"inconclusive",reason:$reason,task_id:$task_id,task_input_sha256:$input_sha,task_package_sha256:$package_sha,task_text_to_package_relation:"operator_confirmed_unverified",scoring:"external_records_only",candidate_execution:"not_performed",data_authenticity:"not_established"}' > "$output_dir/report.json"
    printf '2\n' > "$output_dir/exit-code.txt"
    printf 'assemble-pair-results: inconclusive (%s); evidence saved in %s\n' "$reason" "$output_dir" >&2
    exit 2
}
copy_input() {
    local source=$1 target=$2
    [[ -f $source && -r $source && ! -L $source ]] || write_inconclusive "missing_or_invalid_input:$(basename "$target")"
    cp -p "$source" "$target" || write_inconclusive "could_not_copy_input:$(basename "$target")"
    [[ $(shasum -a 256 "$source" | awk '{print $1}') == "$(shasum -a 256 "$target" | awk '{print $1}')" ]] || write_inconclusive "input_changed_during_copy:$(basename "$target")"
}

pair_report=$pair_arg/report.json
parent_pair_result=$pair_arg/parent/result.json
candidate_pair_result=$pair_arg/candidate/result.json
parent_score_report=$parent_score_arg/report.json
candidate_score_report=$candidate_score_arg/report.json
copy_input "$pair_report" "$output_dir/inputs/pair-report.json"
copy_input "$parent_pair_result" "$output_dir/inputs/parent-diagnosis.json"
copy_input "$candidate_pair_result" "$output_dir/inputs/candidate-diagnosis.json"
copy_input "$parent_score_report" "$output_dir/inputs/parent-score-report.json"
copy_input "$candidate_score_report" "$output_dir/inputs/candidate-score-report.json"

pair_snapshot=$output_dir/inputs/pair-report.json
parent_result_snapshot=$output_dir/inputs/parent-diagnosis.json
candidate_result_snapshot=$output_dir/inputs/candidate-diagnosis.json
parent_score_snapshot=$output_dir/inputs/parent-score-report.json
candidate_score_snapshot=$output_dir/inputs/candidate-score-report.json

if ! jq -e -s 'length == 1 and (.[0] | type == "object" and .decision == "ready_for_external_scoring" and .parent.status == "complete" and .candidate.status == "complete" and (.task_sha256 | type == "string") and (.limits.max_tokens_per_run | type == "number" and isfinite and floor == . and . > 0 and . <= 99999999) and (.limits.max_seconds_per_run | type == "number" and isfinite and floor == . and . > 0 and . <= 99999) and (.parent.tokens_used | type == "number" and isfinite and floor == . and . >= 0 and . <= 9007199254740991) and (.candidate.tokens_used | type == "number" and isfinite and floor == . and . >= 0 and . <= 9007199254740991) and (.parent.seconds | type == "number" and isfinite and . >= 0) and (.candidate.seconds | type == "number" and isfinite and . >= 0))' "$pair_snapshot" >/dev/null 2>&1; then
    write_inconclusive invalid_pair_report
fi
[[ $(jq -r '.task_sha256' "$pair_snapshot") == "$task_input_sha" ]] || write_inconclusive pair_task_input_hash_mismatch
[[ $(jq -r '.parent.task_sha256' "$pair_snapshot") == "$task_input_sha" && $(jq -r '.candidate.task_sha256' "$pair_snapshot") == "$task_input_sha" ]] || write_inconclusive pair_role_task_input_hash_mismatch
if jq -e '.parent.seconds >= .limits.max_seconds_per_run' "$pair_snapshot" >/dev/null; then
    write_inconclusive parent_elapsed_time_at_or_over_limit
fi
if jq -e '.candidate.seconds >= .limits.max_seconds_per_run' "$pair_snapshot" >/dev/null; then
    write_inconclusive candidate_elapsed_time_at_or_over_limit
fi

parent_result_hash=$(shasum -a 256 "$parent_result_snapshot" | awk '{print $1}')
candidate_result_hash=$(shasum -a 256 "$candidate_result_snapshot" | awk '{print $1}')
[[ $(jq -r '.parent.artifacts.result_sha256 // empty' "$pair_snapshot") == "$parent_result_hash" ]] || write_inconclusive parent_result_hash_mismatch
[[ $(jq -r '.candidate.artifacts.result_sha256 // empty' "$pair_snapshot") == "$candidate_result_hash" ]] || write_inconclusive candidate_result_hash_mismatch

expected_statement_hash=$(printf '%s' 'Ops.release(ctx, entry_ptr.exports);' | shasum -a 256 | awk '{print $1}')
validate_score() {
    local role=$1 report=$2 diagnosis=$3 diagnosis_hash=$4 decision
    if ! jq -e -s 'length == 1 and (.[0] | type == "object" and (.decision | type == "string") and (.reason | type == "string") and (.task_package_sha256 | type == "string") and (.diagnosis_sha256 | type == "string") and (.expected_statement_sha256 | type == "string") and .scoring_scope == "single_exact_statement_only" and (if .decision == "scored" then (keys == ["decision", "diagnosis_sha256", "equivalent_fixes_credited", "expected_statement_sha256", "oracle_exit_code", "reason", "scoring_scope", "task_package_sha256", "test_filter", "zig_version"] or keys == ["decision", "diagnosis_sha256", "equivalent_fixes_credited", "expected_statement_sha256", "oracle_executed", "oracle_exit_code", "reason", "scoring_scope", "task_package_sha256", "test_filter", "zig_version"]) and .reason == "oracle_passed" and .oracle_exit_code == 0 and (.oracle_executed == null or .oracle_executed == true) and .equivalent_fixes_credited == false and .test_filter == "cjs registry: hits retain a typed value and failed execution rolls back the placeholder" and (.zig_version | type == "string" and length > 0) else .decision == "failed" and (keys == ["decision", "diagnosis_sha256", "equivalent_fixes_credited", "expected_statement_sha256", "oracle_executed", "reason", "scoring_scope", "task_package_sha256", "zig_version"]) and .reason == "replacement_mismatch" and .oracle_executed == false and .equivalent_fixes_credited == false and (.zig_version | type == "string" and length > 0) end))' "$report" >/dev/null 2>&1; then
        write_inconclusive "${role}_score_report_invalid"
    fi
    [[ $(jq -r '.task_package_sha256' "$report") == "$task_package_sha" ]] || write_inconclusive "${role}_score_task_package_hash_mismatch"
    [[ $(jq -r '.diagnosis_sha256' "$report") == "$diagnosis_hash" ]] || write_inconclusive "${role}_score_diagnosis_hash_mismatch"
    [[ $(jq -r '.expected_statement_sha256' "$report") == "$expected_statement_hash" ]] || write_inconclusive "${role}_score_oracle_mismatch"
    if ! decision=$(jq -nr \
        --slurpfile score "$report" \
        --slurpfile diagnosis "$diagnosis" \
        --arg expected 'Ops.release(ctx, entry_ptr.exports);' '
        def valid_diagnosis($d):
            ($d | type == "object" and
                (keys == ["alternatives", "diagnosis", "discriminating_check", "expected_observations", "hypothesis", "replacement_zig_statement"]) and
                (.diagnosis | type == "string" and length > 0) and
                (.hypothesis | type == "string" and length > 0) and
                (.alternatives | type == "array" and length > 0 and all(.[]; type == "string" and length > 0)) and
                (.discriminating_check | type == "string" and length > 0) and
                (.expected_observations | type == "string" and length > 0) and
                (.replacement_zig_statement | type == "string" and length > 0 and (contains("\n") | not) and (contains("\r") | not)));
        if ($score | length) != 1 or ($diagnosis | length) != 1 then
            "invalid"
        else
            $score[0] as $s | $diagnosis[0] as $d |
            if (valid_diagnosis($d) | not) then
                "invalid"
            elif $s.decision == "scored" and $s.reason == "oracle_passed" and $d.replacement_zig_statement == $expected and $s.oracle_exit_code == 0 and ((($s | has("oracle_executed")) | not) or $s.oracle_executed == true) then
                "1"
            elif $s.decision == "failed" and $s.reason == "replacement_mismatch" and $d.replacement_zig_statement != $expected and $s.oracle_executed == false then
                "0"
            else
                "invalid"
            end
        end
    '); then
        write_inconclusive "${role}_diagnosis_or_score_invalid"
    fi
    case "$decision" in
        1|0) printf '%s\n' "$decision";;
        *) write_inconclusive "${role}_score_not_valid";;
    esac
}
parent_metric=$(validate_score parent "$parent_score_snapshot" "$parent_result_snapshot" "$parent_result_hash")
candidate_metric=$(validate_score candidate "$candidate_score_snapshot" "$candidate_result_snapshot" "$candidate_result_hash")

max_tokens=$(jq -r '.limits.max_tokens_per_run' "$pair_snapshot")
max_seconds=$(jq -r '.limits.max_seconds_per_run' "$pair_snapshot")
manifest=$output_dir/manifest.json
parent_observations=$output_dir/parent-observations.json
candidate_observations=$output_dir/candidate-observations.json
jq -n --arg id "$task_id" --argjson max_tokens "$max_tokens" --argjson max_seconds "$max_seconds" '{schema_version:1,metric:{name:"verified_diagnosis",direction:"higher"},tasks:[{id:$id,max_tokens:$max_tokens,max_seconds:$max_seconds}]}' > "$manifest"
jq -n --arg id "$task_id" --argjson metric "$parent_metric" --argjson tokens "$(jq -r '.parent.tokens_used' "$pair_snapshot")" --argjson seconds "$(jq -r '.parent.seconds' "$pair_snapshot")" '{schema_version:1,agent:"parent",tasks:[{id:$id,status:"complete",metric:$metric,tokens:$tokens,seconds:$seconds}]}' > "$parent_observations"
jq -n --arg id "$task_id" --argjson metric "$candidate_metric" --argjson tokens "$(jq -r '.candidate.tokens_used' "$pair_snapshot")" --argjson seconds "$(jq -r '.candidate.seconds' "$pair_snapshot")" '{schema_version:1,agent:"candidate",tasks:[{id:$id,status:"complete",metric:$metric,tokens:$tokens,seconds:$seconds}]}' > "$candidate_observations"

verifier_stdout=$output_dir/verifier.stdout.json
verifier_stderr=$output_dir/verifier.stderr.log
verifier_exit=0
if bash "$verifier" "$manifest" "$parent_observations" "$candidate_observations" > "$verifier_stdout" 2> "$verifier_stderr"; then verifier_exit=0; else verifier_exit=$?; fi
printf '%s\n' "$verifier_exit" > "$output_dir/verifier.exit"
if ! jq -e -s 'length == 1 and (.[0] | type == "object" and (.decision | IN("promote", "reject", "inconclusive")) and (.reason | type == "string"))' "$verifier_stdout" >/dev/null 2>&1; then
    write_inconclusive verifier_report_invalid
fi
verifier_decision=$(jq -r '.decision' "$verifier_stdout")
case "$verifier_decision:$verifier_exit" in
    promote:0) final_decision=promote;;
    reject:1) final_decision=reject;;
    inconclusive:2) write_inconclusive verifier_inconclusive;;
    *) write_inconclusive verifier_exit_mismatch;;
esac
jq -n --arg decision "$final_decision" --arg task_id "$task_id" --arg input_sha "$task_input_sha" --arg package_sha "$task_package_sha" --arg pair_task_id "$task_id" --arg parent_diagnosis_sha "$parent_result_hash" --arg candidate_diagnosis_sha "$candidate_result_hash" --arg verifier_decision "$verifier_decision" --argjson parent_metric "$parent_metric" --argjson candidate_metric "$candidate_metric" --slurpfile verifier "$verifier_stdout" '{decision:$decision,reason:$verifier[0].reason,task_id:$task_id,task_input_sha256:$input_sha,task_package_sha256:$package_sha,task_text_to_package_relation:"operator_confirmed_unverified",pair_task_id:$pair_task_id,diagnosis_sha256:{parent:$parent_diagnosis_sha,candidate:$candidate_diagnosis_sha},scores:{parent:$parent_metric,candidate:$candidate_metric},verifier_decision:$verifier_decision,verifier_report:$verifier[0],scoring_scope:"single_development_task_from_trusted_records",candidate_execution:"not_performed",data_authenticity:"not_established",task_independence:"not_established"}' > "$output_dir/report.json"
printf '%s\n' "$verifier_exit" > "$output_dir/exit-code.txt"
printf 'Pair result decision: %s; evidence saved in %s\n' "$final_decision" "$output_dir"
case $final_decision in promote) exit 0;; reject) exit 1;; esac
