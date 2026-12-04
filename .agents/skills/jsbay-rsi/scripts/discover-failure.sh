#!/usr/bin/env bash
# Codex-free parent-failure discovery. Runs an operator-supplied test command
# on a copy of a package tree and records whether that parent has a
# demonstrated test failure. It does not require a patch, does not invoke a
# model, and does not execute model-generated shell. This is not general or
# autonomous RSI.
set -euo pipefail

usage() {
    printf 'usage: %s --parent DIR --output DIR [--timeout-seconds N] -- zig build test --summary all\n' "$(basename "$0")" >&2
    exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
parent=""
output=""
parse_failing_tests=""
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
        --timeout-seconds)
            timeout_seconds=${2:-}
            shift 2
            ;;
        --parse-failing-tests)
            parse_failing_tests=${2:-}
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

if [[ -n ${parse_failing_tests:-} ]]; then
    [[ $parse_failing_tests == /* && -f $parse_failing_tests ]] || {
        printf 'parse-failing-tests must be an absolute file path\n' >&2
        exit 2
    }
    command -v node >/dev/null 2>&1 || {
        printf 'node is required to parse failing test names\n' >&2
        exit 1
    }
    node "$script_dir/parse-zig-test-log.mjs" failing-tests "$parse_failing_tests"
    exit $?
fi

[[ -n $parent && -d $parent && -n $output && $# -gt 0 ]] || usage
[[ $parent == /* && $output == /* ]] || {
    printf 'parent and output must be absolute paths\n' >&2
    exit 2
}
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

# Test argv is operator-supplied. Reject shell metacharacters so a model
# string cannot be smuggled in as the suite command.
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
command -v node >/dev/null 2>&1 || {
    printf 'node is required to parse failing test names\n' >&2
    exit 1
}

mkdir -p "$output"
parent_copy="$output/parent"
mkdir -p "$parent_copy"

copy_tree() {
    local from=$1 to=$2
    mkdir -p "$to"
    tar -C "$from" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' -cf - . | tar -C "$to" -xf -
}
copy_tree "$parent" "$parent_copy"

test_argv=("$@")
parent_log="$output/parent.log"

run_suite_with_argv() {
    local dir=$1
    local log=$2
    local status_file=$3
    local start end elapsed ex
    start=$(date +%s)
    set +e
    if command -v timeout >/dev/null; then
        (cd "$dir" && timeout --signal=TERM "$timeout_seconds" "${test_argv[@]}") >"$log" 2>&1
        ex=$?
    else
        (cd "$dir" && "${test_argv[@]}") >"$log" 2>&1
        ex=$?
    fi
    set -e
    end=$(date +%s)
    elapsed=$((end - start))
    printf '%s %s\n' "$ex" "$elapsed" >"$status_file"
}

run_suite_with_argv "$parent_copy" "$parent_log" "$output/parent.status"
read -r parent_exit parent_seconds <"$output/parent.status"

reason=unparsed_counts
parent_passed=0
parent_failed=0
parent_skipped=0
parent_total=0
parent_counts_ok=false
if counts=$(bash "$script_dir/patch-experiment.sh" --parse-log "$parent_log"); then
    read -r parent_passed parent_failed parent_skipped parent_total <<<"$counts"
    parent_counts_ok=true
fi

mapfile -t failing_tests < <(node "$script_dir/parse-zig-test-log.mjs" failing-tests "$parent_log")

demonstrated_failure=false
if [[ $parent_counts_ok != true ]]; then
    reason=unparsed_counts
elif [[ $parent_total -eq 0 ]]; then
    reason=zero_tests
elif [[ $parent_exit -eq 0 && $parent_failed -eq 0 ]]; then
    reason=no_parent_failure
elif [[ $parent_failed -gt 0 ]]; then
    reason=parent_failure
    demonstrated_failure=true
elif [[ $parent_exit -ne 0 ]]; then
    reason=parent_failed_without_test_failure
fi

failing_json=$(jq -n -c '$ARGS.positional' --args -- "${failing_tests[@]+"${failing_tests[@]}"}")
test_argv_json=$(jq -n -c '$ARGS.positional' --args -- "${test_argv[@]}")

# shellcheck disable=SC2016
jq -n \
    --argjson demonstrated_failure "$demonstrated_failure" \
    --arg reason "$reason" \
    --arg parent "$parent" \
    --argjson parent_exit "$parent_exit" \
    --argjson parent_seconds "$parent_seconds" \
    --argjson parent_passed "$parent_passed" \
    --argjson parent_failed "$parent_failed" \
    --argjson parent_skipped "$parent_skipped" \
    --argjson parent_total "$parent_total" \
    --argjson timeout_seconds "$timeout_seconds" \
    --argjson test_argv "$test_argv_json" \
    --argjson failing_tests "$failing_json" \
    '{
        demonstrated_failure: $demonstrated_failure,
        reason: $reason,
        parent: $parent,
        timeout_seconds: $timeout_seconds,
        test_argv: $test_argv,
        parent_result: {
            exit: $parent_exit,
            seconds: $parent_seconds,
            passed: $parent_passed,
            failed: $parent_failed,
            skipped: $parent_skipped,
            total: $parent_total
        },
        failing_tests: $failing_tests,
        notes: "Codex-free discovery only. A demonstrated failure is not a promotion and is not general or autonomous RSI. The test command is operator-supplied and must not come from a model."
    }' | tee "$output/report.json"
