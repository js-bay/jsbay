#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: %s MANIFEST PARENT_OBSERVATIONS CANDIDATE_OBSERVATIONS\n' "$0" >&2
}
inconclusive() {
    local reason=$1
    jq -n --arg reason "$reason" '{decision:"inconclusive",reason:$reason}'
    return 2
}
main() {
    if (( $# != 3 )); then usage; return 2; fi
    local manifest_file=$1 parent_file=$2 candidate_file=$3 report decision
    [[ -f $manifest_file && -f $parent_file && -f $candidate_file ]] || { usage; return 2; }

    if report=$(jq -n \
        --slurpfile manifest "$manifest_file" \
        --slurpfile parent "$parent_file" \
        --slurpfile candidate "$candidate_file" '
        def valid_manifest($m):
            ($m | type == "object" and (keys == ["metric", "schema_version", "tasks"]) and
            .schema_version == 1 and
            (.metric | type == "object" and (keys == ["direction", "name"]) and (.name | type == "string" and test("\\S")) and (.direction | IN("higher", "lower"))) and
            (.tasks | type == "array" and length > 0 and all(.[];
                type == "object" and (keys == ["id", "max_seconds", "max_tokens"]) and
                (.id | type == "string" and test("\\S")) and
                (.max_tokens | type == "number" and isfinite and floor == . and . > 0) and
                (.max_seconds | type == "number" and isfinite and . > 0)
            )) and
            ([.tasks[].id] | length == (unique | length)));
        def valid_observation($observation; $role; $m):
            ($observation | type == "object" and (keys == ["agent", "schema_version", "tasks"]) and
            .schema_version == 1 and .agent == $role and
            (.tasks | type == "array" and all(.[];
                type == "object" and (keys == ["id", "metric", "seconds", "status", "tokens"]) and
                (.id | type == "string" and test("\\S")) and
                .status == "complete" and
                (.metric | type == "number" and isfinite) and
                (.tokens | type == "number" and isfinite and floor == . and . >= 0) and
                (.seconds | type == "number" and isfinite and . >= 0)
            )) and
            ([$m.tasks[].id] | sort) == ([.tasks[].id] | sort) and
            ([.tasks[].id] | length == (unique | length)));
        if ($manifest | length) != 1 then
            {decision:"inconclusive",reason:"invalid_manifest"}
        elif ($parent | length) != 1 then
            {decision:"inconclusive",reason:"invalid_parent_observations"}
        elif ($candidate | length) != 1 then
            {decision:"inconclusive",reason:"invalid_candidate_observations"}
        else
            $manifest[0] as $m | $parent[0] as $p | $candidate[0] as $c |
            if (valid_manifest($m) | not) then
                {decision:"inconclusive",reason:"invalid_manifest"}
            elif (valid_observation($p; "parent"; $m) | not) then
                {decision:"inconclusive",reason:"invalid_parent_observations"}
            elif (valid_observation($c; "candidate"; $m) | not) then
                {decision:"inconclusive",reason:"invalid_candidate_observations"}
            else
                $m.metric.direction as $direction |
                [$m.tasks[] as $limit |
                    ($p.tasks[] | select(.id == $limit.id)) as $parent_task |
                    ($c.tasks[] | select(.id == $limit.id)) as $candidate_task |
                    {
                        id: $limit.id,
                        parent_metric: $parent_task.metric,
                        candidate_metric: $candidate_task.metric,
                        parent_tokens: $parent_task.tokens,
                        candidate_tokens: $candidate_task.tokens,
                        parent_seconds: $parent_task.seconds,
                        candidate_seconds: $candidate_task.seconds,
                        max_tokens: $limit.max_tokens,
                        max_seconds: $limit.max_seconds,
                        regressed: (if $direction == "higher" then $candidate_task.metric < $parent_task.metric else $candidate_task.metric > $parent_task.metric end),
                        improved: (if $direction == "higher" then $candidate_task.metric > $parent_task.metric else $candidate_task.metric < $parent_task.metric end)
                    }
                ] as $rows |
                ([$rows[] | select(.improved)] | length) as $improved_tasks |
                (any($rows[]; .parent_tokens > .max_tokens or .candidate_tokens > .max_tokens or .parent_seconds > .max_seconds or .candidate_seconds > .max_seconds)) as $over_budget |
                (any($rows[]; .regressed)) as $regression |
                {
                    decision: (if $over_budget then "inconclusive" elif $regression then "reject" elif $improved_tasks > 0 then "promote" else "reject" end),
                    reason: (if $over_budget then "resource_budget_exceeded" elif $regression then "task_regression" elif $improved_tasks > 0 then "all_checks_passed" else "metric_not_improved" end),
                    metric: {name:$m.metric.name,direction:$direction,task_count:($rows | length),improved_tasks:$improved_tasks},
                    execution_scope: "candidate_execution_not_performed",
                    resource_scope: "per_task_execution_only",
                    input_scope: "trusted_collected_json_only",
                    resource_limits: $m.tasks,
                    tasks: $rows
                }
            end
        end
    ' 2> >(cat >&2)); then
        :
    else
        inconclusive invalid_or_unreadable_json
        return 2
    fi

    printf '%s\n' "$report"
    decision=$(jq -r '.decision' <<< "$report")
    case $decision in
        promote) return 0;;
        reject) return 1;;
        inconclusive) return 2;;
    esac
}
main "$@"
