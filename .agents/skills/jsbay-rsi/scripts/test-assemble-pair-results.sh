#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
assembler=$script_dir/assemble-pair-results.sh
[[ -x $assembler ]] || { printf 'missing assemble-pair-results.sh\n' >&2; exit 1; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || { printf 'RSI_WORK_ROOT must be absolute and writable\n' >&2; exit 1; }
test_root=$(mktemp -d "$RSI_WORK_ROOT/assemble-pair-test.XXXXXXXX")
trap 'if [[ ${TEST_KEEP:-0} != 1 ]]; then rm -rf "$test_root"; else printf "Test artifacts: %s\\n" "$test_root" >&2; fi' EXIT
mkdir -p "$test_root/pair/parent" "$test_root/pair/candidate" "$test_root/parent-score" "$test_root/candidate-score" "$test_root/out"

task_id=commonjs-cache-retain
expected_task_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
expected_task_input_sha=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
printf '{"diagnosis":"parent","hypothesis":"same","alternatives":["x"],"discriminating_check":"check","expected_observations":"expected","replacement_zig_statement":"return error.CallFailed;"}\n' > "$test_root/pair/parent/result.json"
printf '{"diagnosis":"candidate","hypothesis":"same","alternatives":["x"],"discriminating_check":"check","expected_observations":"expected","replacement_zig_statement":"Ops.release(ctx, entry_ptr.exports);"}\n' > "$test_root/pair/candidate/result.json"
parent_result_sha=$(shasum -a 256 "$test_root/pair/parent/result.json" | awk '{print $1}')
candidate_result_sha=$(shasum -a 256 "$test_root/pair/candidate/result.json" | awk '{print $1}')
parent_instruction_sha=$(printf parent | shasum -a 256 | awk '{print $1}')
candidate_instruction_sha=$(printf candidate | shasum -a 256 | awk '{print $1}')
cat > "$test_root/pair/report.json" <<PAIR
{"decision":"ready_for_external_scoring","reason":"both_runs_complete","task_sha256":"$expected_task_input_sha","instruction_sha256":{"parent":"$parent_instruction_sha","candidate":"$candidate_instruction_sha"},"model":"gpt-test","limits":{"max_tokens_per_run":100,"max_seconds_per_run":20},"parent":{"status":"complete","task_sha256":"$expected_task_input_sha","instruction_sha256":"$parent_instruction_sha","tokens_used":20,"seconds":3,"artifacts":{"result_sha256":"$parent_result_sha"}},"candidate":{"status":"complete","task_sha256":"$expected_task_input_sha","instruction_sha256":"$candidate_instruction_sha","tokens_used":30,"seconds":4,"artifacts":{"result_sha256":"$candidate_result_sha"}}}
PAIR

parent_diagnosis_sha=$parent_result_sha
candidate_diagnosis_sha=$candidate_result_sha
expected_statement_sha=$(printf 'Ops.release(ctx, entry_ptr.exports);' | shasum -a 256 | awk '{print $1}')
cat > "$test_root/parent-score/report.json" <<SCORE
{"decision":"failed","reason":"replacement_mismatch","task_package_sha256":"$expected_task_sha","diagnosis_sha256":"$parent_diagnosis_sha","zig_version":"0.17.0","expected_statement_sha256":"$expected_statement_sha","oracle_executed":false,"scoring_scope":"single_exact_statement_only","equivalent_fixes_credited":false}
SCORE
cat > "$test_root/candidate-score/report.json" <<SCORE
{"decision":"scored","reason":"oracle_passed","task_package_sha256":"$expected_task_sha","diagnosis_sha256":"$candidate_diagnosis_sha","zig_version":"0.17.0","expected_statement_sha256":"$expected_statement_sha","test_filter":"cjs registry: hits retain a typed value and failed execution rolls back the placeholder","oracle_executed":true,"oracle_exit_code":0,"scoring_scope":"single_exact_statement_only","equivalent_fixes_credited":false}
SCORE

run_case() {
    local label=$1 pair_dir=$2 parent_score_dir=$3 candidate_score_dir=$4 input_sha=$5 package_sha=$6 expected_status=$7 expected_decision=$8 expected_reason=$9 status=0
    if bash "$assembler" --pair "$pair_dir" --parent-score "$parent_score_dir" --candidate-score "$candidate_score_dir" --task-id "$task_id" --task-input-sha256 "$input_sha" --task-package-sha256 "$package_sha" --confirm-task-link --output "$test_root/out/$label" > "$test_root/$label.stdout" 2> "$test_root/$label.stderr"; then status=0; else status=$?; fi
    [[ $status -eq $expected_status ]] || { printf '%s expected exit %s, got %s\n' "$label" "$expected_status" "$status" >&2; return 1; }
    jq -e --arg decision "$expected_decision" --arg reason "$expected_reason" '.decision == $decision and .reason == $reason' "$test_root/out/$label/report.json" >/dev/null
}

run_case promote "$test_root/pair" "$test_root/parent-score" "$test_root/candidate-score" "$expected_task_input_sha" "$expected_task_sha" 0 promote all_checks_passed
jq -e '.tasks | length == 1 and .[0].id == "commonjs-cache-retain"' "$test_root/out/promote/manifest.json" >/dev/null
jq -e '.verifier_report.tasks[0].parent_metric == 0 and .verifier_report.tasks[0].candidate_metric == 1 and .decision == "promote"' "$test_root/out/promote/report.json" >/dev/null
jq -e --arg input "$expected_task_input_sha" --arg package "$expected_task_sha" '.task_input_sha256 == $input and .task_package_sha256 == $package and .task_input_sha256 != .task_package_sha256 and .task_text_to_package_relation == "operator_confirmed_unverified"' "$test_root/out/promote/report.json" >/dev/null
[[ -s $test_root/out/promote/inputs/pair-report.json && -s $test_root/out/promote/inputs/parent-diagnosis.json && -s $test_root/out/promote/inputs/candidate-diagnosis.json ]]
[[ $(cat "$test_root/out/promote/verifier.exit") == 0 && $(cat "$test_root/out/promote/exit-code.txt") == 0 ]]

mkdir -p "$test_root/candidate-score-wrong-filter"
jq '.test_filter = "unrelated test"' "$test_root/candidate-score/report.json" > "$test_root/candidate-score-wrong-filter/report.json"
run_case candidate_wrong_test_filter "$test_root/pair" "$test_root/parent-score" "$test_root/candidate-score-wrong-filter" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_score_report_invalid

mkdir -p "$test_root/pair-at-limit"
cp -R "$test_root/pair/." "$test_root/pair-at-limit/"
jq '.candidate.seconds = .limits.max_seconds_per_run' "$test_root/pair/report.json" > "$test_root/pair-at-limit/report.json"
run_case candidate_at_time_limit "$test_root/pair-at-limit" "$test_root/parent-score" "$test_root/candidate-score" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_elapsed_time_at_or_over_limit

mkdir -p "$test_root/candidate-score-not-run"
jq '.oracle_executed = false' "$test_root/candidate-score/report.json" > "$test_root/candidate-score-not-run/report.json"
run_case candidate_claims_success_without_running_oracle "$test_root/pair" "$test_root/parent-score" "$test_root/candidate-score-not-run" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_score_report_invalid

mkdir -p "$test_root/pair-nul" "$test_root/candidate-score-nul"
cp -R "$test_root/pair/." "$test_root/pair-nul/"
jq '.replacement_zig_statement += "\u0000"' "$test_root/pair-nul/candidate/result.json" > "$test_root/pair-nul/candidate/result.new.json"
mv "$test_root/pair-nul/candidate/result.new.json" "$test_root/pair-nul/candidate/result.json"
candidate_nul_sha=$(shasum -a 256 "$test_root/pair-nul/candidate/result.json" | awk '{print $1}')
jq --arg hash "$candidate_nul_sha" '.candidate.artifacts.result_sha256 = $hash' "$test_root/pair-nul/report.json" > "$test_root/pair-nul/report.new.json"
mv "$test_root/pair-nul/report.new.json" "$test_root/pair-nul/report.json"
cp -R "$test_root/candidate-score/." "$test_root/candidate-score-nul/"
jq --arg hash "$candidate_nul_sha" '.diagnosis_sha256 = $hash' "$test_root/candidate-score-nul/report.json" > "$test_root/candidate-score-nul/report.new.json"
mv "$test_root/candidate-score-nul/report.new.json" "$test_root/candidate-score-nul/report.json"
run_case candidate_statement_with_nul "$test_root/pair-nul" "$test_root/parent-score" "$test_root/candidate-score-nul" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_score_not_valid

mkdir -p "$test_root/parent-score-bad"
jq '. + {task_package_sha256:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}' "$test_root/parent-score/report.json" > "$test_root/parent-score-bad/report.json"
run_case bad_score_task "$test_root/pair" "$test_root/parent-score-bad" "$test_root/candidate-score" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive parent_score_task_package_hash_mismatch

mkdir -p "$test_root/pair-bad"
cp -R "$test_root/pair/." "$test_root/pair-bad/"
jq '.candidate.artifacts.result_sha256 = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"' "$test_root/pair/report.json" > "$test_root/pair-bad/report.json"
run_case bad_pair_hash "$test_root/pair-bad" "$test_root/parent-score" "$test_root/candidate-score" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_result_hash_mismatch

mkdir -p "$test_root/candidate-score-bad"
jq '.diagnosis_sha256 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"' "$test_root/candidate-score/report.json" > "$test_root/candidate-score-bad/report.json"
run_case bad_diagnosis_hash "$test_root/pair" "$test_root/parent-score" "$test_root/candidate-score-bad" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_score_diagnosis_hash_mismatch

mkdir -p "$test_root/candidate-score-invalid"
jq '.decision = "inconclusive" | .reason = "oracle_invalid"' "$test_root/candidate-score/report.json" > "$test_root/candidate-score-invalid/report.json"
run_case invalid_score "$test_root/pair" "$test_root/parent-score" "$test_root/candidate-score-invalid" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive candidate_score_report_invalid

mkdir -p "$test_root/pair-incomplete"
cp -R "$test_root/pair/." "$test_root/pair-incomplete/"
jq '.candidate.status = "inconclusive"' "$test_root/pair/report.json" > "$test_root/pair-incomplete/report.json"
run_case incomplete_pair "$test_root/pair-incomplete" "$test_root/parent-score" "$test_root/candidate-score" "$expected_task_input_sha" "$expected_task_sha" 2 inconclusive invalid_pair_report

mkdir -p "$test_root/out/preexisting"
printf 'preserve\n' > "$test_root/out/preexisting/marker"
if bash "$assembler" --pair "$test_root/pair" --parent-score "$test_root/parent-score" --candidate-score "$test_root/candidate-score" --task-id "$task_id" --task-input-sha256 "$expected_task_input_sha" --task-package-sha256 "$expected_task_sha" --confirm-task-link --output "$test_root/out/preexisting" > /dev/null 2>&1; then
    printf 'nonempty output directory unexpectedly accepted\n' >&2
    exit 1
fi
[[ $(cat "$test_root/out/preexisting/marker") == preserve ]]
printf 'assemble pair results tests passed\n'
