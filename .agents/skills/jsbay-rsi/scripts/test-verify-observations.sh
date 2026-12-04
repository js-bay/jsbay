#!/usr/bin/env bash
set -euo pipefail

[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
verifier=$script_dir/verify-observations.sh
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-observation-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/manifest.json" <<'EOF'
{"schema_version":1,"metric":{"name":"quality","direction":"higher"},"tasks":[{"id":"alpha","max_tokens":100,"max_seconds":20},{"id":"beta","max_tokens":200,"max_seconds":30}]}
EOF
cat > "$tmp/parent.json" <<'EOF'
{"schema_version":1,"agent":"parent","tasks":[{"id":"alpha","status":"complete","metric":4,"tokens":50,"seconds":8},{"id":"beta","status":"complete","metric":6,"tokens":100,"seconds":12}]}
EOF
cat > "$tmp/candidate.json" <<'EOF'
{"schema_version":1,"agent":"candidate","tasks":[{"id":"alpha","status":"complete","metric":5,"tokens":60,"seconds":9},{"id":"beta","status":"complete","metric":7,"tokens":120,"seconds":15}]}
EOF
cp "$tmp/manifest.json" "$tmp/manifest-good.json"
cp "$tmp/parent.json" "$tmp/parent-good.json"
cp "$tmp/candidate.json" "$tmp/candidate-good.json"

run_case() {
    local name=$1 expected_decision=$2 expected_status=$3 expected_reason=${4:-} status
    if "$verifier" "$tmp/manifest.json" "$tmp/parent.json" "$tmp/candidate.json" > "$tmp/$name.json" 2> "$tmp/$name.stderr"; then status=0; else status=$?; fi
    if [[ $status != "$expected_status" ]] || ! jq -e --arg decision "$expected_decision" --arg reason "$expected_reason" '.decision == $decision and ($reason == "" or .reason == $reason)' "$tmp/$name.json" > /dev/null; then
        printf 'case %s expected decision=%s status=%s, got status=%s\n' "$name" "$expected_decision" "$expected_status" "$status" >&2
        cat "$tmp/$name.json" >&2 2>/dev/null || true
        cat "$tmp/$name.stderr" >&2 2>/dev/null || true
        exit 1
    fi
}

run_case improvement promote 0
if ! jq -e '.metric.task_count == 2 and .metric.improved_tasks == 2 and .execution_scope == "candidate_execution_not_performed" and .resource_scope == "per_task_execution_only" and .input_scope == "trusted_collected_json_only" and (.tasks | length == 2)' "$tmp/improvement.json" > /dev/null; then exit 1; fi

jq '.tasks |= reverse' "$tmp/candidate-good.json" > "$tmp/candidate.json"
run_case reordered_tasks promote 0

jq '.tasks[0].metric = 3 | .tasks[1].metric = 8' "$tmp/candidate-good.json" > "$tmp/candidate-regression.json"
cp "$tmp/candidate-regression.json" "$tmp/candidate.json"
run_case regression reject 1
if ! jq -e '.reason == "task_regression" and .metric.improved_tasks == 1' "$tmp/regression.json" > /dev/null; then exit 1; fi

jq '.tasks += [{"id":"gamma","max_tokens":100,"max_seconds":20}]' "$tmp/manifest-good.json" > "$tmp/manifest-large.json"
cp "$tmp/manifest-large.json" "$tmp/manifest.json"
jq '.tasks |= map(.metric = 1.7976931348623155e308)' "$tmp/parent-good.json" | jq '.tasks += [{"id":"gamma","status":"complete","metric":1.7976931348623155e308,"tokens":50,"seconds":8}]' > "$tmp/parent-large.json"
cp "$tmp/parent-large.json" "$tmp/parent.json"
jq '.tasks |= map(.metric = 1.7976931348623155e308) | .tasks[0].metric = 1.7976931348623157e308' "$tmp/candidate-good.json" | jq '.tasks += [{"id":"gamma","status":"complete","metric":1.7976931348623155e308,"tokens":50,"seconds":8}]' > "$tmp/candidate-large-improvement.json"
cp "$tmp/candidate-large-improvement.json" "$tmp/candidate.json"
run_case large_strict_improvement promote 0
if ! jq -e '.metric.improved_tasks == 1 and .metric.task_count == 3 and (.metric | has("parent_mean") | not) and (.metric | has("candidate_mean") | not)' "$tmp/large_strict_improvement.json" > /dev/null; then exit 1; fi

jq '.tasks[0].metric = 4 | .tasks[1].metric = 6' "$tmp/candidate-good.json" > "$tmp/candidate-no-gain.json"
cp "$tmp/candidate-no-gain.json" "$tmp/candidate.json"
cp "$tmp/parent-good.json" "$tmp/parent.json"
cp "$tmp/manifest-good.json" "$tmp/manifest.json"
run_case no_gain reject 1

jq 'del(.tasks[1])' "$tmp/candidate-good.json" > "$tmp/candidate-incomplete.json"
cp "$tmp/candidate-incomplete.json" "$tmp/candidate.json"
run_case missing_task inconclusive 2

jq '.tasks[1].id = "unknown"' "$tmp/candidate-good.json" > "$tmp/candidate-unmatched.json"
cp "$tmp/candidate-unmatched.json" "$tmp/candidate.json"
run_case unmatched_task inconclusive 2

jq '.tasks[1].id = "alpha"' "$tmp/candidate-good.json" > "$tmp/candidate-duplicate.json"
cp "$tmp/candidate-duplicate.json" "$tmp/candidate.json"
run_case duplicate_task inconclusive 2

jq '.tasks[0].status = "incomplete"' "$tmp/candidate-good.json" > "$tmp/candidate-incomplete-status.json"
cp "$tmp/candidate-incomplete-status.json" "$tmp/candidate.json"
run_case incomplete_status inconclusive 2

jq '.tasks[1].tokens = 201' "$tmp/candidate-no-gain.json" > "$tmp/candidate-over-budget.json"
cp "$tmp/candidate-over-budget.json" "$tmp/candidate.json"
run_case over_budget inconclusive 2

jq '.tasks[0].seconds = 21' "$tmp/candidate-good.json" > "$tmp/candidate-over-time.json"
cp "$tmp/candidate-over-time.json" "$tmp/candidate.json"
run_case over_time inconclusive 2

jq 'del(.tasks[0].seconds)' "$tmp/candidate-good.json" > "$tmp/candidate-missing-resource.json"
cp "$tmp/candidate-missing-resource.json" "$tmp/candidate.json"
run_case missing_resource inconclusive 2

jq '.tasks[0].tokens = "60"' "$tmp/candidate-good.json" > "$tmp/candidate-string-resource.json"
cp "$tmp/candidate-string-resource.json" "$tmp/candidate.json"
run_case string_resource inconclusive 2

jq '.tasks[0].tokens = -1' "$tmp/candidate-good.json" > "$tmp/candidate-negative-resource.json"
cp "$tmp/candidate-negative-resource.json" "$tmp/candidate.json"
run_case negative_resource inconclusive 2

jq '(.tasks[0].tokens = 1e999)' "$tmp/candidate-good.json" > "$tmp/candidate-overflow-resource.json"
cp "$tmp/candidate-overflow-resource.json" "$tmp/candidate.json"
run_case overflow_resource inconclusive 2

jq '.tasks[0].metric = "5"' "$tmp/candidate-good.json" > "$tmp/candidate-string-metric.json"
cp "$tmp/candidate-string-metric.json" "$tmp/candidate.json"
run_case invalid_metric inconclusive 2

jq '.tasks[0].metric = 2 | .unexpected = true' "$tmp/candidate-good.json" > "$tmp/candidate-extra-field.json"
cp "$tmp/candidate-extra-field.json" "$tmp/candidate.json"
run_case extra_field inconclusive 2

jq 'del(.tasks)' "$tmp/candidate-good.json" > "$tmp/candidate-summary-only.json"
cp "$tmp/candidate-summary-only.json" "$tmp/candidate.json"
run_case summary_only inconclusive 2

jq '.agent = "parent"' "$tmp/candidate-good.json" > "$tmp/candidate-wrong-agent.json"
cp "$tmp/candidate-wrong-agent.json" "$tmp/candidate.json"
run_case wrong_agent inconclusive 2

jq '.agent = "candidate"' "$tmp/parent-good.json" > "$tmp/parent-wrong-agent.json"
cp "$tmp/parent-wrong-agent.json" "$tmp/parent.json"
cp "$tmp/candidate-good.json" "$tmp/candidate.json"
run_case wrong_parent_agent inconclusive 2
cp "$tmp/parent-good.json" "$tmp/parent.json"

printf '{}\n' > "$tmp/manifest.json"
cat "$tmp/manifest-good.json" >> "$tmp/manifest.json"
cp "$tmp/parent-good.json" "$tmp/parent.json"
cp "$tmp/candidate-good.json" "$tmp/candidate.json"
run_case multiple_manifest_values inconclusive 2 invalid_manifest

cp "$tmp/manifest-good.json" "$tmp/manifest.json"
printf '{}\n' > "$tmp/parent.json"
cat "$tmp/parent-good.json" >> "$tmp/parent.json"
run_case multiple_parent_values inconclusive 2 invalid_parent_observations

cp "$tmp/parent-good.json" "$tmp/parent.json"
printf '{}\n' > "$tmp/candidate.json"
cat "$tmp/candidate-good.json" >> "$tmp/candidate.json"
run_case multiple_candidate_values inconclusive 2 invalid_candidate_observations

jq '.tasks[1].seconds = "12"' "$tmp/candidate-good.json" > "$tmp/candidate-string-seconds.json"
cp "$tmp/candidate-string-seconds.json" "$tmp/candidate.json"
run_case string_seconds inconclusive 2

jq '(.tasks[0].metric = 1e999)' "$tmp/candidate-good.json" > "$tmp/candidate-overflow-metric.json"
cp "$tmp/candidate-overflow-metric.json" "$tmp/candidate.json"
run_case overflow_metric inconclusive 2

jq '.unknown = true' "$tmp/manifest-good.json" > "$tmp/manifest-extra-field.json"
cp "$tmp/manifest-extra-field.json" "$tmp/manifest.json"
cp "$tmp/candidate-good.json" "$tmp/candidate.json"
run_case extra_manifest_field inconclusive 2

jq '.tasks[1].id = .tasks[0].id' "$tmp/manifest-good.json" > "$tmp/manifest-duplicate-task.json"
cp "$tmp/manifest-duplicate-task.json" "$tmp/manifest.json"
run_case duplicate_manifest_task inconclusive 2

jq '.tasks = []' "$tmp/manifest-good.json" > "$tmp/manifest-empty.json"
cp "$tmp/manifest-empty.json" "$tmp/manifest.json"
run_case empty_manifest inconclusive 2

jq '.metric.direction = "lower"' "$tmp/manifest-good.json" > "$tmp/manifest-lower.json"
cp "$tmp/manifest-lower.json" "$tmp/manifest.json"
jq '.tasks[0].metric = 3 | .tasks[1].metric = 5' "$tmp/parent-good.json" > "$tmp/parent-lower.json"
cp "$tmp/parent-lower.json" "$tmp/parent.json"
jq '.tasks[0].metric = 2 | .tasks[1].metric = 4' "$tmp/candidate-good.json" > "$tmp/candidate-lower.json"
cp "$tmp/candidate-lower.json" "$tmp/candidate.json"
run_case lower_metric promote 0

cp "$tmp/manifest-good.json" "$tmp/manifest.json"
jq '.tasks[].metric = 1e308' "$tmp/parent-good.json" > "$tmp/parent-large-metric.json"
cp "$tmp/parent-large-metric.json" "$tmp/parent.json"
jq '.tasks[].metric = 1e308' "$tmp/candidate-good.json" > "$tmp/candidate-large-metric.json"
cp "$tmp/candidate-large-metric.json" "$tmp/candidate.json"
run_case large_finite_metric reject 1
if ! jq -e '.metric.task_count == 2 and .metric.improved_tasks == 0 and ([.tasks[].parent_metric, .tasks[].candidate_metric] | all(isfinite))' "$tmp/large_finite_metric.json" > /dev/null; then exit 1; fi

jq '.tasks |= map(.metric = 1.7976931348623157e308)' "$tmp/parent-good.json" | jq '.tasks += [{"id":"gamma","status":"complete","metric":1.7976931348623157e308,"tokens":50,"seconds":8}]' > "$tmp/parent-overflow-mean.json"
cp "$tmp/parent-overflow-mean.json" "$tmp/parent.json"
jq '.tasks |= map(.metric = 1.7976931348623157e308)' "$tmp/candidate-good.json" | jq '.tasks += [{"id":"gamma","status":"complete","metric":1.7976931348623157e308,"tokens":50,"seconds":8}]' > "$tmp/candidate-overflow-mean.json"
cp "$tmp/candidate-overflow-mean.json" "$tmp/candidate.json"
cp "$tmp/manifest-large.json" "$tmp/manifest.json"
run_case finite_values_overflow_mean reject 1
if ! jq -e '.metric.task_count == 3 and .metric.improved_tasks == 0 and (.metric | has("parent_mean") | not) and ([.tasks[].parent_metric] | all(isfinite))' "$tmp/finite_values_overflow_mean.json" > /dev/null; then exit 1; fi

# Replace the candidate file after the old validator has read it. Scoring must use the same loaded snapshot.
mkdir -p "$tmp/race-bin"
jq_real=$(command -v jq)
cat > "$tmp/race-bin/jq" <<'JQ_WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
count_file=${RSI_JQ_COUNT_FILE:?}
count=0
[[ ! -f $count_file ]] || count=$(cat "$count_file")
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"
if "$RSI_REAL_JQ" "$@"; then status=0; else status=$?; fi
if [[ $count == 3 && -f ${RSI_CANDIDATE_REPLACEMENT:-} ]]; then
    mv "$RSI_CANDIDATE_REPLACEMENT" "$RSI_CANDIDATE_FILE"
fi
exit "$status"
JQ_WRAPPER
chmod +x "$tmp/race-bin/jq"
cat > "$tmp/candidate-race.json" <<'EOF'
{"schema_version":1,"agent":"candidate","tasks":[{"id":"alpha","status":"complete","metric":5,"tokens":60,"seconds":9},{"id":"beta","status":"complete","metric":5,"tokens":120,"seconds":15}]}
EOF
cat > "$tmp/candidate-without-regression.json" <<'EOF'
{"schema_version":1,"agent":"candidate","tasks":[{"id":"alpha","status":"complete","metric":5,"tokens":60,"seconds":9}]}
EOF
cp "$tmp/manifest-good.json" "$tmp/manifest.json"
cp "$tmp/parent-good.json" "$tmp/parent.json"
cp "$tmp/candidate-race.json" "$tmp/candidate.json"
if PATH="$tmp/race-bin:$PATH" RSI_REAL_JQ="$jq_real" RSI_JQ_COUNT_FILE="$tmp/jq-count" RSI_CANDIDATE_FILE="$tmp/candidate.json" RSI_CANDIDATE_REPLACEMENT="$tmp/candidate-without-regression.json" \
    "$verifier" "$tmp/manifest.json" "$tmp/parent.json" "$tmp/candidate.json" > "$tmp/file_swap.json" 2> "$tmp/file_swap.stderr"; then
    race_status=0
else
    race_status=$?
fi
if [[ $race_status != 1 ]] || ! jq -e '.decision == "reject" and .reason == "task_regression" and .metric.task_count == 2' "$tmp/file_swap.json" > /dev/null; then
    printf 'candidate replacement after validation must not hide a regression\n' >&2
    cat "$tmp/file_swap.json" >&2 2>/dev/null || true
    exit 1
fi

printf 'observation verifier tests passed\n'
