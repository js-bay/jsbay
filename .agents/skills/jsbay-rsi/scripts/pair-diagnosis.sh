#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: pair-diagnosis.sh --task FILE [--task-candidate FILE] --parent FILE --candidate FILE --model MODEL --max-tokens N --max-seconds N --output NEW_DIR

RSI_WORK_ROOT must be an absolute writable directory under the locally approved temporary-volume rules. The output directory must be beneath RSI_WORK_ROOT and absent or empty. Both workflows receive the same task snapshot and run in separate ephemeral Codex read-only sessions. Token and elapsed-time ceilings are checked after each run; this tool cannot enforce provider token use or stop a hung CLI. Read-only mode is not a security boundary. The tool saves diagnostic text only and never applies or executes the returned Zig statement. A complete run is ready for external scoring; it does not decide which workflow is better or prove equal total experiment cost, isolation, or independent assessment.
USAGE
}
fail() {
    printf 'pair-diagnosis: %s\n' "$1" >&2
    return 1
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
schema_file=$script_dir/pair-diagnosis.schema.json
task_file=
task_candidate_file=
parent_file=
candidate_file=
model=
max_tokens=
max_seconds=
output_arg=
while (( $# > 0 )); do
    case "$1" in
        --task) (( $# >= 2 )) || { usage >&2; exit 2; }; task_file=$2; shift 2;;
        --task-candidate) (( $# >= 2 )) || { usage >&2; exit 2; }; task_candidate_file=$2; shift 2;;
        --parent) (( $# >= 2 )) || { usage >&2; exit 2; }; parent_file=$2; shift 2;;
        --candidate) (( $# >= 2 )) || { usage >&2; exit 2; }; candidate_file=$2; shift 2;;
        --model) (( $# >= 2 )) || { usage >&2; exit 2; }; model=$2; shift 2;;
        --max-tokens) (( $# >= 2 )) || { usage >&2; exit 2; }; max_tokens=$2; shift 2;;
        --max-seconds) (( $# >= 2 )) || { usage >&2; exit 2; }; max_seconds=$2; shift 2;;
        --output) (( $# >= 2 )) || { usage >&2; exit 2; }; output_arg=$2; shift 2;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done
[[ -n $task_file && -f $task_file && -r $task_file && -s $task_file ]] || { usage >&2; fail 'task file is missing, empty, or unreadable'; }
[[ -n $parent_file && -f $parent_file && -r $parent_file && -s $parent_file ]] || { usage >&2; fail 'parent instruction file is missing, empty, or unreadable'; }
[[ -n $candidate_file && -f $candidate_file && -r $candidate_file && -s $candidate_file ]] || { usage >&2; fail 'candidate instruction file is missing, empty, or unreadable'; }
[[ -n $model ]] || fail 'model must be explicit'
[[ $max_tokens =~ ^[1-9][0-9]{0,7}$ && $max_seconds =~ ^[1-9][0-9]{0,4}$ ]] || fail 'token and time ceilings must be positive bounded integers'
[[ -r $schema_file ]] || fail 'diagnosis schema is missing'
command -v codex >/dev/null 2>&1 || fail 'Codex CLI is unavailable'
command -v jq >/dev/null 2>&1 || fail 'jq is unavailable'
command -v shasum >/dev/null 2>&1 || fail 'shasum is unavailable'
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must be an absolute writable directory'
work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)

if [[ -n $task_candidate_file ]]; then
    [[ -f $task_candidate_file && -r $task_candidate_file && -s $task_candidate_file ]] || fail 'candidate task file is missing, empty, or unreadable'
    task_hash=$(shasum -a 256 "$task_file" | awk '{print $1}')
    candidate_task_hash=$(shasum -a 256 "$task_candidate_file" | awk '{print $1}')
    [[ $task_hash == "$candidate_task_hash" ]] || fail 'parent and candidate task inputs differ'
else
    task_candidate_file=$task_file
fi

total_bytes=0
for input_file in "$task_file" "$parent_file" "$candidate_file"; do
    input_size=$(wc -c < "$input_file" | tr -d '[:space:]')
    (( total_bytes += input_size ))
done
(( total_bytes <= 524288 )) || fail 'combined task and instruction inputs exceed 524288 bytes'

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
mkdir -m 700 "$output_dir/tmp"
trap 'rm -rf "$output_dir/tmp"' EXIT

snapshot_dir=$output_dir/inputs
mkdir -m 700 "$snapshot_dir"
cp -p "$task_file" "$snapshot_dir/task.txt"
cp -p "$parent_file" "$snapshot_dir/parent-instructions.txt"
cp -p "$candidate_file" "$snapshot_dir/candidate-instructions.txt"
task_hash=$(shasum -a 256 "$snapshot_dir/task.txt" | awk '{print $1}')
parent_hash=$(shasum -a 256 "$snapshot_dir/parent-instructions.txt" | awk '{print $1}')
candidate_hash=$(shasum -a 256 "$snapshot_dir/candidate-instructions.txt" | awk '{print $1}')
[[ $(shasum -a 256 "$task_file" | awk '{print $1}') == "$task_hash" ]] || fail 'task changed while copying'
[[ $(shasum -a 256 "$parent_file" | awk '{print $1}') == "$parent_hash" ]] || fail 'parent instructions changed while copying'
[[ $(shasum -a 256 "$candidate_file" | awk '{print $1}') == "$candidate_hash" ]] || fail 'candidate instructions changed while copying'
[[ $parent_hash != "$candidate_hash" ]] || fail 'parent and candidate instructions are identical'

codex_version=$(codex --version 2>&1) || fail 'unable to read Codex CLI version'
if git -C "$output_dir" rev-parse --show-toplevel >/dev/null 2>&1; then codex_workspace=inside_git; else codex_workspace=outside_git; fi
schema_hash=$(shasum -a 256 "$schema_file" | awk '{print $1}')
config_file=$output_dir/config.json
jq -n --arg model "$model" --arg version "$codex_version" --arg workspace "$codex_workspace" --arg schema_hash "$schema_hash" --arg task_hash "$task_hash" --arg parent_hash "$parent_hash" --arg candidate_hash "$candidate_hash" --argjson max_tokens "$max_tokens" --argjson max_seconds "$max_seconds" '{model:$model,codex_version:$version,schema_sha256:$schema_hash,task_sha256:$task_hash,parent_instruction_sha256:$parent_hash,candidate_instruction_sha256:$candidate_hash,max_tokens_per_run:$max_tokens,max_seconds_per_run:$max_seconds,token_limit_enforcement:"post_run_only",wall_time_limit_enforcement:"post_run_only_seconds_resolution_coarse",codex_workspace:$workspace,codex_options:["--ephemeral","--json","--sandbox read-only","--skip-git-repo-check","--output-schema"],scoring:"external_only",candidate_execution:"not_performed",isolation:"not_proven"}' > "$config_file"

run_role() {
    local role=$1 instruction_file=$2
    local role_dir=$output_dir/$role prompt_file result_file stdout_file stderr_file elapsed_file exit_file tokens_file start end status=0 usage_json prompt_hash result_hash stdout_hash stderr_hash
    mkdir -m 700 "$role_dir"
    prompt_file=$role_dir/prompt.json
    result_file=$role_dir/result.json
    stdout_file=$role_dir/codex.stdout.jsonl
    stderr_file=$role_dir/codex.stderr.log
    elapsed_file=$role_dir/elapsed-seconds.txt
    exit_file=$role_dir/exit-code.txt
    tokens_file=$role_dir/tokens-used.txt
    jq -n --argjson schema "$(cat "$schema_file")" --rawfile task "$snapshot_dir/task.txt" --rawfile instructions "$instruction_file" '{task:$task,workflow_instructions:$instructions,request:"Return a structured text diagnosis only. Do not edit files, execute commands, apply patches, or claim test results. Provide the required fields in the schema." ,response_schema:$schema}' > "$prompt_file"
    prompt_hash=$(shasum -a 256 "$prompt_file" | awk '{print $1}')
    start=$(date +%s)
    if (
        cd "$role_dir"
        export TMPDIR=$output_dir/tmp/$role TMP=$output_dir/tmp/$role TEMP=$output_dir/tmp/$role
        mkdir -p "$TMPDIR"
        codex exec --ephemeral --json --sandbox read-only --skip-git-repo-check --model "$model" --output-schema "$schema_file" --output-last-message "$result_file" - < "$prompt_file" > "$stdout_file" 2> "$stderr_file"
    ); then status=0; else status=$?; fi
    end=$(date +%s)
    printf '%s\n' "$status" > "$exit_file"
    printf '%s\n' "$((end - start))" > "$elapsed_file"
    usage_json=$(jq -s '[.[] | select(.type == "turn.completed") | .usage] | if length > 0 and all(.[]; type == "object" and (.input_tokens | type == "number" and isfinite and floor == . and . >= 0) and (.output_tokens | type == "number" and isfinite and floor == . and . >= 0)) then (map(.input_tokens + .output_tokens) | add) as $total | if $total <= 9007199254740991 then $total else "unsafe_integer" end else null end' "$stdout_file" 2>/dev/null || printf 'null')
    printf '%s\n' "$usage_json" > "$tokens_file"
    result_hash=null; stdout_hash=null; stderr_hash=null
    [[ ! -s $result_file ]] || result_hash=$(shasum -a 256 "$result_file" | awk '{print $1}')
    [[ ! -s $stdout_file ]] || stdout_hash=$(shasum -a 256 "$stdout_file" | awk '{print $1}')
    [[ ! -s $stderr_file ]] || stderr_hash=$(shasum -a 256 "$stderr_file" | awk '{print $1}')
    jq -n --arg prompt "$prompt_hash" --arg result "$result_hash" --arg events "$stdout_hash" --arg stderr "$stderr_hash" '{prompt_sha256:$prompt,result_sha256:(if $result == "null" then null else $result end),events_sha256:(if $events == "null" then null else $events end),stderr_sha256:(if $stderr == "null" then null else $stderr end)}' > "$role_dir/artifact-hashes.json"
}

run_role parent "$snapshot_dir/parent-instructions.txt"
run_role candidate "$snapshot_dir/candidate-instructions.txt"

classify_role() {
    local role=$1 exit_code elapsed tokens
    exit_code=$(cat "$output_dir/$role/exit-code.txt")
    elapsed=$(cat "$output_dir/$role/elapsed-seconds.txt")
    tokens=$(cat "$output_dir/$role/tokens-used.txt")
    if [[ $exit_code != 0 ]]; then printf 'codex_failed\n'; return; fi
    if ! jq -e -s 'length == 1 and (.[0] | type == "object" and (keys == ["alternatives", "diagnosis", "discriminating_check", "expected_observations", "hypothesis", "replacement_zig_statement"]) and (.diagnosis | type == "string" and length > 0) and (.hypothesis | type == "string" and length > 0) and (.alternatives | type == "array" and length > 0 and all(.[]; type == "string" and length > 0)) and (.discriminating_check | type == "string" and length > 0) and (.expected_observations | type == "string" and length > 0) and (.replacement_zig_statement | type == "string" and length > 0 and (contains("\n")|not)))' "$output_dir/$role/result.json" >/dev/null 2>&1; then printf 'invalid_result\n'; return; fi
    if [[ $tokens == null ]]; then printf 'usage_missing\n'; return; fi
    if [[ ! $tokens =~ ^(0|[1-9][0-9]{0,15})$ ]]; then printf 'usage_invalid\n'; return; fi
    if [[ ! $tokens =~ ^(0|[1-9][0-9]{0,15})$ ]]; then printf 'usage_invalid\n'; return; fi
    if (( tokens > max_tokens )); then printf 'token_budget_exceeded\n'; return; fi
    if (( elapsed >= max_seconds )); then printf 'wall_time_budget_exceeded_or_boundary_uncertain\n'; return; fi
    printf 'complete\n'
}

parent_status=$(classify_role parent)
candidate_status=$(classify_role candidate)
decision=ready_for_external_scoring
reason=both_runs_complete
if [[ $parent_status != complete || $candidate_status != complete ]]; then
    decision=inconclusive
    reason="parent_${parent_status}_candidate_${candidate_status}"
fi
jq -n --arg model "$model" --arg decision "$decision" --arg reason "$reason" --arg parent_status "$parent_status" --arg candidate_status "$candidate_status" --arg task_hash "$task_hash" --arg parent_hash "$parent_hash" --arg candidate_hash "$candidate_hash" --argjson max_tokens "$max_tokens" --argjson max_seconds "$max_seconds" --argjson parent_tokens "$(cat "$output_dir/parent/tokens-used.txt")" --argjson candidate_tokens "$(cat "$output_dir/candidate/tokens-used.txt")" --argjson parent_seconds "$(cat "$output_dir/parent/elapsed-seconds.txt")" --argjson candidate_seconds "$(cat "$output_dir/candidate/elapsed-seconds.txt")" --slurpfile parent_artifacts "$output_dir/parent/artifact-hashes.json" --slurpfile candidate_artifacts "$output_dir/candidate/artifact-hashes.json" --slurpfile config "$config_file" '{decision:$decision,reason:$reason,task_sha256:$task_hash,instruction_sha256:{parent:$parent_hash,candidate:$candidate_hash},model:$model,limits:{max_tokens_per_run:$max_tokens,max_seconds_per_run:$max_seconds},parent:{status:$parent_status,task_sha256:$task_hash,instruction_sha256:$parent_hash,tokens_used:$parent_tokens,seconds:$parent_seconds,artifacts:$parent_artifacts[0]},candidate:{status:$candidate_status,task_sha256:$task_hash,instruction_sha256:$candidate_hash,tokens_used:$candidate_tokens,seconds:$candidate_seconds,artifacts:$candidate_artifacts[0]},configuration:$config[0],scoring:"external_only",candidate_execution:"not_performed",task_independence:"not_established",total_experiment_budget:"not_measured"}' > "$output_dir/report.json"
case $decision in
    ready_for_external_scoring) printf 'Pair evidence ready for external scoring: %s\n' "$output_dir"; exit 0;;
    inconclusive) printf 'Pair evidence inconclusive: %s\n' "$output_dir" >&2; exit 2;;
esac
