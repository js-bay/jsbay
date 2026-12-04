#!/usr/bin/env bash
# Record a prewritten text diagnosis and optionally score it with the trusted CommonJS scorer.
# This path does not call Codex, does not execute diagnosis text as code, and does not
# hide the oracle. It is a recording and scoring helper, not an agent run.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: record-diagnosis.sh --task FILE --instructions FILE --diagnosis FILE --output DIR
       [--task-package DIR --expected-task-sha256 HASH] [--role parent|candidate]

RSI_WORK_ROOT must be an absolute writable directory. DIR must be beneath it and
absent or empty. The diagnosis must already exist as a file and must match
pair-diagnosis.schema.json. This command never invokes a model and never applies
the diagnosis as a patch. If --task-package and --expected-task-sha256 are
supplied, it calls score-commonjs-diagnosis.sh, which uses only the built-in
repair. A scored exact statement is a pipeline check, not evidence of independent
discovery, unless the operator separately attests how the diagnosis was produced.
USAGE
}

fail() { printf 'record-diagnosis: %s\n' "$1" >&2; return 1; }

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
schema=$script_dir/pair-diagnosis.schema.json
task_file=
instructions_file=
diagnosis_file=
output_arg=
task_package=
expected_hash=
role=recorded
while (( $# > 0 )); do
    case "$1" in
        --task) (( $# >= 2 )) || { usage >&2; exit 2; }; task_file=$2; shift 2;;
        --instructions) (( $# >= 2 )) || { usage >&2; exit 2; }; instructions_file=$2; shift 2;;
        --diagnosis) (( $# >= 2 )) || { usage >&2; exit 2; }; diagnosis_file=$2; shift 2;;
        --output) (( $# >= 2 )) || { usage >&2; exit 2; }; output_arg=$2; shift 2;;
        --task-package) (( $# >= 2 )) || { usage >&2; exit 2; }; task_package=$2; shift 2;;
        --expected-task-sha256) (( $# >= 2 )) || { usage >&2; exit 2; }; expected_hash=$2; shift 2;;
        --role) (( $# >= 2 )) || { usage >&2; exit 2; }; role=$2; shift 2;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done

[[ -n $task_file && -f $task_file && -s $task_file ]] || { usage >&2; fail 'task file is missing or empty'; }
[[ -n $instructions_file && -f $instructions_file && -s $instructions_file ]] || { usage >&2; fail 'instructions file is missing or empty'; }
[[ -n $diagnosis_file && -f $diagnosis_file && -s $diagnosis_file ]] || { usage >&2; fail 'diagnosis file is missing or empty'; }
[[ $role == parent || $role == candidate || $role == recorded ]] || fail 'role must be parent, candidate, or recorded'
[[ -n $output_arg && $output_arg == /* ]] || fail 'output directory must be absolute'
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must name an absolute writable directory'
[[ -r $schema ]] || fail 'pair-diagnosis schema is missing'
if [[ -n $task_package || -n $expected_hash ]]; then
    [[ -n $task_package && -n $expected_hash && -d $task_package ]] || fail 'task package and expected hash must be supplied together'
fi

work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
output_parent=$(cd "$(dirname "$output_arg")" && pwd -P)
output_dir=$output_parent/$(basename "$output_arg")
case "$output_dir" in "$work_root"/*) ;; *) fail 'output directory must be beneath RSI_WORK_ROOT';; esac
if [[ -e $output_dir ]]; then
    [[ -d $output_dir && -z $(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail 'output directory must be absent or empty'
else
    mkdir -m 700 "$output_dir" || fail 'could not create output directory'
fi

cp -- "$task_file" "$output_dir/task.txt"
cp -- "$instructions_file" "$output_dir/instructions.txt"
cp -- "$diagnosis_file" "$output_dir/diagnosis.json"
task_sha=$(shasum -a 256 "$output_dir/task.txt" | awk '{print $1}')
instructions_sha=$(shasum -a 256 "$output_dir/instructions.txt" | awk '{print $1}')
diagnosis_sha=$(shasum -a 256 "$output_dir/diagnosis.json" | awk '{print $1}')

# Structural check: required keys, no extra keys, replacement is a single line.
if ! jq -e '
    type == "object" and
    (keys | sort == ["alternatives","diagnosis","discriminating_check","expected_observations","hypothesis","replacement_zig_statement"]) and
    (.diagnosis | type == "string" and length > 0) and
    (.hypothesis | type == "string" and length > 0) and
    (.alternatives | type == "array" and length >= 1 and all(.[]; type == "string" and length > 0)) and
    (.discriminating_check | type == "string" and length > 0) and
    (.expected_observations | type == "string" and length > 0) and
    (.replacement_zig_statement | type == "string" and length > 0 and (contains("\n") | not) and (contains("\r") | not))
' "$output_dir/diagnosis.json" >/dev/null; then
    jq -n --arg reason 'diagnosis_schema_invalid' '{ok:false,reason:$reason}' > "$output_dir/record.json"
    printf 'record-diagnosis: diagnosis does not match the pair-diagnosis schema; evidence saved in %s\n' "$output_dir" >&2
    exit 2
fi

score_dir=
score_decision=
score_reason=
score_exit=
if [[ -n $task_package ]]; then
    score_dir=$output_dir/score
    mkdir "$score_dir"
    # scorer requires the directory to be absent or empty; use a sibling then move? It creates the dir.
    rmdir "$score_dir"
    set +e
    "$script_dir/score-commonjs-diagnosis.sh" \
        --task-package "$task_package" \
        --expected-task-sha256 "$expected_hash" \
        --diagnosis "$output_dir/diagnosis.json" \
        --output "$output_dir/score" \
        > "$output_dir/score.stdout" 2> "$output_dir/score.stderr"
    score_exit=$?
    set -e
    if [[ -f $output_dir/score/report.json ]]; then
        score_decision=$(jq -r '.decision // empty' "$output_dir/score/report.json")
        score_reason=$(jq -r '.reason // empty' "$output_dir/score/report.json")
    fi
fi

jq -n \
    --arg role "$role" \
    --arg task_sha "$task_sha" \
    --arg instructions_sha "$instructions_sha" \
    --arg diagnosis_sha "$diagnosis_sha" \
    --arg model "none:recorded-file" \
    --argjson scored "$( [[ -n $task_package ]] && echo true || echo false )" \
    --arg score_decision "${score_decision:-}" \
    --arg score_reason "${score_reason:-}" \
    --argjson score_exit "${score_exit:-null}" \
    '{ok:true,role:$role,model:$model,task_sha256:$task_sha,instructions_sha256:$instructions_sha,diagnosis_sha256:$diagnosis_sha,scored:$scored,score_decision:(if $score_decision == "" then null else $score_decision end),score_reason:(if $score_reason == "" then null else $score_reason end),score_exit_code:$score_exit,note:"Recorded file path only. Not a Codex run. A scored exact statement is not independent discovery."}' \
    > "$output_dir/record.json"
cat "$output_dir/record.json"
# Propagate scorer exit if scoring was requested.
if [[ -n $task_package ]]; then
    exit "$score_exit"
fi
