#!/usr/bin/env bash
set -euo pipefail
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-record-test.XXXXXXXX")
keep=false
trap '[[ $keep == true ]] || rm -rf "$tmp"' EXIT

printf 'issue and source\n' > "$tmp/task.txt"
printf 'Diagnose the task. Return only the structured diagnosis.\n' > "$tmp/instructions.txt"
printf '{"diagnosis":"incomplete"}\n' > "$tmp/bad.json"

if "$script_dir/record-diagnosis.sh" --task "$tmp/task.txt" --instructions "$tmp/instructions.txt" --diagnosis "$tmp/bad.json" --output "$tmp/bad-out" 2>"$tmp/bad.err"; then
    printf 'invalid diagnosis was accepted\n' >&2
    exit 1
fi
grep -q 'does not match the pair-diagnosis schema' "$tmp/bad.err"

make_diag() {
    local statement=$1 dest=$2
    jq -n --arg stmt "$statement" '{
        diagnosis:"The cache retains a completed wrapper after a failed compile retry.",
        hypothesis:"clear plus a compile failure should drop every typed reference.",
        alternatives:["The leak is in dirnameOf","The leak is in the loader release callback"],
        discriminating_check:"After a successful require, clear, and a compile failure, every test cell has zero refs.",
        expected_observations:"expected 0, found 1",
        replacement_zig_statement:$stmt
    }' > "$dest"
}

make_diag 'WRONG_STATEMENT();' "$tmp/mismatch.json"
"$script_dir/record-diagnosis.sh" --task "$tmp/task.txt" --instructions "$tmp/instructions.txt" --diagnosis "$tmp/mismatch.json" --output "$tmp/recorded" --role parent
jq -e '.ok == true and .model == "none:recorded-file" and .scored == false and .role == "parent"' "$tmp/recorded/record.json" >/dev/null

# Score against a freshly generated development task. The exact statement is the
# scorer's trusted fix, so a pass is a pipeline check, not independent discovery.
if ! "$script_dir/make-commonjs-task.sh" --output "$tmp/taskpkg" > "$tmp/make.stdout" 2>"$tmp/make.stderr"; then
    keep=true
    cat "$tmp/make.stderr" >&2
    exit 1
fi
task_hash=$(jq -r '.task_source_sha256' "$tmp/taskpkg/manifest.json")

set +e
"$script_dir/record-diagnosis.sh" \
    --task "$tmp/task.txt" --instructions "$tmp/instructions.txt" --diagnosis "$tmp/mismatch.json" \
    --task-package "$tmp/taskpkg/task/package" --expected-task-sha256 "$task_hash" \
    --output "$tmp/scored-mismatch" --role parent
mismatch_exit=$?
set -e
[[ $mismatch_exit == 1 ]]
jq -e '.ok == true and .scored == true and .score_decision == "failed" and .score_reason == "replacement_mismatch"' "$tmp/scored-mismatch/record.json" >/dev/null

make_diag 'Ops.release(ctx, entry_ptr.exports);' "$tmp/exact.json"
set +e
"$script_dir/record-diagnosis.sh" \
    --task "$tmp/task.txt" --instructions "$tmp/instructions.txt" --diagnosis "$tmp/exact.json" \
    --task-package "$tmp/taskpkg/task/package" --expected-task-sha256 "$task_hash" \
    --output "$tmp/scored-exact" --role candidate
exact_exit=$?
set -e
[[ $exact_exit == 0 ]]
jq -e '.ok == true and .scored == true and .score_decision == "scored" and .score_reason == "oracle_passed" and .model == "none:recorded-file"' "$tmp/scored-exact/record.json" >/dev/null

printf 'recorded diagnosis tests passed\n'
