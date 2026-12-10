#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
verifier=$script_dir/pair-diagnosis.sh
[[ -x $verifier ]] || { printf 'missing pair-diagnosis.sh\n' >&2; exit 1; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || { printf 'RSI_WORK_ROOT must be absolute and writable\n' >&2; exit 1; }
test_root=$(mktemp -d "$RSI_WORK_ROOT/pair-diagnosis-test.XXXXXXXX")
git_work_root=$test_root/git-workspace
inside_output=$git_work_root/pair-run
mkdir -p "$git_work_root"
git -C "$git_work_root" init -q
trap 'if [[ ${TEST_KEEP:-0} != 1 ]]; then rm -rf "$test_root" "$inside_output"; else printf "Test artifacts: %s\\n" "$test_root" >&2; fi' EXIT
mkdir -p "$test_root/bin" "$test_root/out" "$test_root/tmp"
export TMPDIR=$test_root/tmp PATH=$test_root/bin:$PATH
cat > "$test_root/bin/codex" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == --version ]]; then printf 'codex stub 1\n'; exit 0; fi
result=
skip_git_check=false
while (( $# > 0 )); do
    case "$1" in
        --output-last-message) result=$2; shift 2;;
        --sandbox|--model|--output-schema) shift 2;;
        --ephemeral|--json|-) shift;;
        --skip-git-repo-check) skip_git_check=true; shift;;
        *) shift;;
    esac
done
[[ $skip_git_check == true ]] || exit 92
prompt=$(cat)
case "$result" in
    */parent/result.json) role=parent;;
    */candidate/result.json) role=candidate;;
    *) exit 90;;
esac
count_file=$STUB_COUNT_FILE
count=0
[[ ! -f $count_file ]] || count=$(cat "$count_file")
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"
[[ -n $result ]] || exit 91
case ${STUB_MODE:-success}:$role in
    parent_fail:parent) printf '{"type":"error"}\n' ; exit 23;;
    missing_usage:parent) printf '{"type":"item.completed"}\n' ;;
    over_budget:candidate) printf '{"type":"turn.completed","usage":{"input_tokens":90,"output_tokens":20}}\n' ;;
    unsafe_usage:parent) printf '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":1e200}}\n' ;;
    time_budget:parent) sleep 2; printf '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}\n' ;;
    *) printf '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}\n' ;;
esac
printf '{"diagnosis":"test","hypothesis":"test","alternatives":["test"],"discriminating_check":"test","expected_observations":"test","replacement_zig_statement":"try foo();"}\n' > "$result"
STUB
chmod +x "$test_root/bin/codex"
export STUB_COUNT_FILE=$test_root/count
printf 'task body\n' > "$test_root/task.txt"
printf 'parent workflow\n' > "$test_root/parent.txt"
printf 'candidate workflow\n' > "$test_root/candidate.txt"

run_rejected() {
    local label=$1 expected_reason=$2 max_seconds=${3:-10} status=0
    STUB_MODE=$label bash "$verifier" --task "$test_root/task.txt" --parent "$test_root/parent.txt" --candidate "$test_root/candidate.txt" --model gpt-test --max-tokens 50 --max-seconds "$max_seconds" --output "$test_root/out/$label" > "$test_root/$label.stdout" 2> "$test_root/$label.stderr" || status=$?
    [[ $status -eq 2 ]] || { printf '%s expected inconclusive exit 2, got %s\n' "$label" "$status" >&2; return 1; }
    jq -e --arg reason "$expected_reason" '.decision == "inconclusive" and .reason == $reason' "$test_root/out/$label/report.json" >/dev/null
}

# Required behavior: two isolated invocations, matched task/model/limits, saved provenance, and no model-supplied score.
if ! bash "$verifier" --task "$test_root/task.txt" --parent "$test_root/parent.txt" --candidate "$test_root/candidate.txt" --model gpt-test --max-tokens 50 --max-seconds 10 --output "$test_root/out/success" > "$test_root/success.stdout" 2> "$test_root/success.stderr"; then
    cat "$test_root/success.stderr" >&2
    exit 1
fi
[[ $(cat "$test_root/count") == 2 ]]
jq -e '.decision == "ready_for_external_scoring" and .parent.task_sha256 == .candidate.task_sha256 and .parent.instruction_sha256 != .candidate.instruction_sha256 and (.parent | has("tokens_used")) and (.candidate | has("tokens_used")) and (.parent.artifacts.prompt_sha256 | type == "string") and (.candidate.artifacts.result_sha256 | type == "string") and (.configuration.codex_options | index("--skip-git-repo-check") != null) and (has("score") | not)' "$test_root/out/success/report.json" >/dev/null
jq -e '.configuration.codex_workspace == "outside_git"' "$test_root/out/success/report.json" >/dev/null
[[ -s $test_root/out/success/parent/codex.stdout.jsonl && -s $test_root/out/success/candidate/codex.stdout.jsonl ]]
[[ -s $test_root/out/success/parent/prompt.json && -s $test_root/out/success/candidate/prompt.json ]]
jq -e -s '
    .[0] as $parent | .[1] as $candidate |
    ($parent | has("workflow_instructions")) and
    ($candidate | has("workflow_instructions")) and
    ($parent | has("role") | not) and
    ($candidate | has("role") | not) and
    (($parent | del(.workflow_instructions)) == ($candidate | del(.workflow_instructions))) and
    ($parent.workflow_instructions != $candidate.workflow_instructions)
' "$test_root/out/success/parent/prompt.json" "$test_root/out/success/candidate/prompt.json" >/dev/null
[[ $(cat "$test_root/out/success/parent/exit-code.txt") == 0 && $(cat "$test_root/out/success/candidate/exit-code.txt") == 0 ]]

if ! RSI_WORK_ROOT="$git_work_root" bash "$verifier" --task "$test_root/task.txt" --parent "$test_root/parent.txt" --candidate "$test_root/candidate.txt" --model gpt-test --max-tokens 50 --max-seconds 10 --output "$inside_output" > "$test_root/inside.stdout" 2> "$test_root/inside.stderr"; then
    cat "$test_root/inside.stderr" >&2
    exit 1
fi
jq -e '.configuration.codex_workspace == "inside_git"' "$inside_output/report.json" >/dev/null

run_rejected parent_fail parent_codex_failed_candidate_complete
run_rejected missing_usage parent_usage_missing_candidate_complete
run_rejected over_budget parent_complete_candidate_token_budget_exceeded
run_rejected unsafe_usage parent_usage_invalid_candidate_complete
run_rejected time_budget parent_wall_time_budget_exceeded_or_boundary_uncertain_candidate_complete 1

# A run that sees mismatched task artifacts must be rejected before invoking Codex.
printf 'different task\n' > "$test_root/task-other.txt"
if bash "$verifier" --task "$test_root/task.txt" --task-candidate "$test_root/task-other.txt" --parent "$test_root/parent.txt" --candidate "$test_root/candidate.txt" --model gpt-test --max-tokens 50 --max-seconds 10 --output "$test_root/out/different-task" > "$test_root/different.stdout" 2> "$test_root/different.stderr"; then
    printf 'different task unexpectedly succeeded\n' >&2
    exit 1
fi
[[ ! -e $test_root/out/different-task ]]

mkdir -p "$test_root/out/preexisting"
printf 'preserve\n' > "$test_root/out/preexisting/marker"
if bash "$verifier" --task "$test_root/task.txt" --parent "$test_root/parent.txt" --candidate "$test_root/candidate.txt" --model gpt-test --max-tokens 50 --max-seconds 10 --output "$test_root/out/preexisting" > "$test_root/preexisting.stdout" 2> "$test_root/preexisting.stderr"; then
    printf 'nonempty output directory unexpectedly accepted\n' >&2
    exit 1
fi
[[ $(cat "$test_root/out/preexisting/marker") == preserve ]]
printf 'pair diagnosis stub tests passed\n'
