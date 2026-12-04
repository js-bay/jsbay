#!/usr/bin/env bash
# Codex-free discovery followed by an optional operator-written patch.
# A patch is applied and evaluated only after discover-failure.sh records a
# demonstrated parent failure. This script does not invoke a model and does
# not execute model-generated shell. A promotion is not general or autonomous
# RSI.
set -euo pipefail

usage() {
    printf 'usage: %s --parent DIR --output DIR [--patch FILE] [--hypothesis TEXT] [--timeout-seconds N] -- zig build test --summary all\n' "$(basename "$0")" >&2
    exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
parent=""
output=""
patch_file=""
hypothesis=""
timeout_seconds=180

while [[ $# -gt 0 ]]; do
    case "$1" in
        --parent)
            parent=${2:-}
            shift 2
            ;;
        --output)
            output=${2:-}
            shift 2
            ;;
        --patch)
            patch_file=${2:-}
            shift 2
            ;;
        --hypothesis)
            hypothesis=${2:-}
            shift 2
            ;;
        --timeout-seconds)
            timeout_seconds=${2:-}
            shift 2
            ;;
        --help|-h)
            usage
            ;;
        --)
            shift
            break
            ;;
        *)
            usage
            ;;
    esac
done

[[ -n $parent && -d $parent && -n $output && $# -gt 0 ]] || usage
[[ $parent == /* && $output == /* ]] || {
    printf 'parent and output must be absolute paths\n' >&2
    exit 2
}
if [[ -n $patch_file ]]; then
    [[ $patch_file == /* && -f $patch_file ]] || {
        printf 'patch must be an absolute file path\n' >&2
        exit 2
    }
    [[ -n $hypothesis ]] || {
        printf 'hypothesis is required when a patch is supplied\n' >&2
        exit 2
    }
fi
[[ $timeout_seconds =~ ^[0-9]+$ && $timeout_seconds -gt 0 ]] || {
    printf 'timeout-seconds must be a positive integer\n' >&2
    exit 2
}
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || {
    printf 'RSI_WORK_ROOT must be an absolute writable directory\n' >&2
    exit 2
}
case "$output" in
    "$RSI_WORK_ROOT"|"$RSI_WORK_ROOT"/*) ;;
    *)
        printf 'output must be inside RSI_WORK_ROOT\n' >&2
        exit 2
        ;;
esac
if [[ -e $output ]] && [[ -n $(ls -A "$output" 2>/dev/null) ]]; then
    printf 'output must be absent or empty\n' >&2
    exit 2
fi

for arg in "$@"; do
    if [[ $arg == *$'\n'* || $arg == *$'\r'* ]]; then
        printf 'test argv must not contain newlines\n' >&2
        exit 2
    fi
    if [[ ! $arg =~ ^[A-Za-z0-9_./+=:@,-]+$ ]]; then
        printf 'test argv contains disallowed characters: %q\n' "$arg" >&2
        exit 2
    fi
done

command -v jq >/dev/null 2>&1 || {
    printf 'jq is required\n' >&2
    exit 1
}

mkdir -p "$output"
discovery_out="$output/discovery"
set +e
bash "$script_dir/discover-failure.sh" \
    --parent "$parent" \
    --output "$discovery_out" \
    --timeout-seconds "$timeout_seconds" \
    -- "$@"
discover_ex=$?
set -e
if [[ $discover_ex -ne 0 ]]; then
    printf 'discover-failure.sh exited %s\n' "$discover_ex" >&2
    exit "$discover_ex"
fi

discovery_report="$discovery_out/report.json"
[[ -f $discovery_report ]] || {
    printf 'discovery report missing\n' >&2
    exit 1
}

demonstrated=$(jq -r '.demonstrated_failure' "$discovery_report")
discover_reason=$(jq -r '.reason' "$discovery_report")
decision=""
reason=""
experiment_report=""

if [[ $demonstrated != true ]]; then
    if [[ $discover_reason == no_parent_failure ]]; then
        decision=reject
        reason=no_parent_failure
    else
        decision=inconclusive
        reason=$discover_reason
    fi
elif [[ -z $patch_file ]]; then
    decision=awaiting_patch
    reason=failure_recorded_no_patch
else
    experiment_out="$output/experiment"
    set +e
    bash "$script_dir/patch-experiment.sh" \
        --parent "$parent" \
        --patch "$patch_file" \
        --output "$experiment_out" \
        --hypothesis "$hypothesis" \
        --timeout-seconds "$timeout_seconds" \
        -- "$@"
    experiment_ex=$?
    set -e
    if [[ $experiment_ex -ne 0 ]]; then
        printf 'patch-experiment.sh exited %s\n' "$experiment_ex" >&2
        exit "$experiment_ex"
    fi
    experiment_report="$experiment_out/report.json"
    [[ -f $experiment_report ]] || {
        printf 'experiment report missing\n' >&2
        exit 1
    }
    decision=$(jq -r '.decision' "$experiment_report")
    reason=$(jq -r '.reason' "$experiment_report")
fi

# Merge discovery (and optional experiment) into one operator-facing report.
if [[ -n $experiment_report ]]; then
    jq -n \
        --slurpfile discovery "$discovery_report" \
        --slurpfile experiment "$experiment_report" \
        --arg decision "$decision" \
        --arg reason "$reason" \
        --arg hypothesis "$hypothesis" \
        --arg patch "$patch_file" \
        '{
            decision: $decision,
            reason: $reason,
            hypothesis: $hypothesis,
            patch: $patch,
            discovery: $discovery[0],
            experiment: $experiment[0],
            notes: "Codex-free discover-then-patch. A patch is applied only after a demonstrated parent failure. A promotion is not general or autonomous RSI."
        }' | tee "$output/report.json"
else
    jq -n \
        --slurpfile discovery "$discovery_report" \
        --arg decision "$decision" \
        --arg reason "$reason" \
        --arg hypothesis "$hypothesis" \
        --arg patch "$patch_file" \
        '{
            decision: $decision,
            reason: $reason,
            hypothesis: $hypothesis,
            patch: $patch,
            discovery: $discovery[0],
            experiment: null,
            notes: "Codex-free discover-then-patch. A patch is applied only after a demonstrated parent failure. A promotion is not general or autonomous RSI."
        }' | tee "$output/report.json"
fi
