#!/usr/bin/env bash
# Bounded parent-vs-candidate patch experiment. The operator supplies a
# unified diff and a test argv; this script does not invoke a model, does
# not eval the patch as a program, and does not treat a promotion as general
# or autonomous RSI.
set -euo pipefail

usage() {
    printf 'usage: %s --parent DIR --patch FILE --output DIR --hypothesis TEXT -- zig build test --summary all\n' "$(basename "$0")" >&2
    exit 2
}

parent=""
patch_file=""
output=""
hypothesis=""
parse_log=""
timeout_seconds=180

parse_zig_counts() {
    local log=$1
    local clause passed total skipped failed
    passed=""
    total=""
    skipped=0
    failed=0
    if clause=$(grep -Eo '[0-9]+/[0-9]+ tests passed( \([^)]*\))?' "$log" | tail -n 1); then
        passed=${clause%%/*}
        total=${clause#*/}
        total=${total%% tests*}
        if [[ $clause =~ ([0-9]+)\ skipped ]]; then
            skipped=${BASH_REMATCH[1]}
        fi
        if [[ $clause =~ ([0-9]+)\ failed ]]; then
            failed=${BASH_REMATCH[1]}
        fi
        printf '%s %s %s %s\n' "$passed" "$failed" "$skipped" "$total"
        return 0
    fi
    if clause=$(grep -Eo '[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed' "$log" | tail -n 1); then
        passed=${clause%% passed*}
        skipped=${clause#*; }
        skipped=${skipped%% skipped*}
        failed=${clause##*; }
        failed=${failed%% failed*}
        total=$((passed + skipped + failed))
        printf '%s %s %s %s\n' "$passed" "$failed" "$skipped" "$total"
        return 0
    fi
    if clause=$(grep -Eo 'All [0-9]+ tests? passed' "$log" | tail -n 1); then
        passed=${clause#All }
        passed=${passed%% test*}
        printf '%s 0 0 %s\n' "$passed" "$passed"
        return 0
    fi
    return 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --parent)
            parent=${2:-}
            shift 2
            ;;
        --patch)
            patch_file=${2:-}
            shift 2
            ;;
        --output)
            output=${2:-}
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
        --parse-log)
            parse_log=${2:-}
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

if [[ -n ${parse_log:-} ]]; then
    [[ $parse_log == /* && -f $parse_log ]] || { printf 'parse-log must be an absolute file path\n' >&2; exit 2; }
    parse_zig_counts "$parse_log"
    exit $?
fi

[[ -n $parent && -d $parent && -n $patch_file && -f $patch_file && -n $output && $# -gt 0 ]] || usage
[[ $parent == /* && $patch_file == /* && $output == /* ]] || {
    printf 'parent, patch, and output must be absolute paths\n' >&2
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

# Test argv is operator-supplied. Reject shell metacharacters so a patch or
# model string cannot be smuggled in as the suite command.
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

mkdir -p "$output"
parent_copy="$output/parent"
candidate_copy="$output/candidate"
mkdir -p "$parent_copy" "$candidate_copy"

# Copy files and directories; drop caches. Dereference symlinks (tar -h).
copy_tree() {
    local from=$1 to=$2
    mkdir -p "$to"
    tar -C "$from" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' -cf - . | tar -C "$to" -xf -
}
copy_tree "$parent" "$parent_copy"
copy_tree "$parent" "$candidate_copy"

apply_status=failed
apply_log="$output/apply.log"
apply_in() {
    # Default git apply strips a leading a/ or b/. Try that first, then -p0
    # for diffs whose labels are already repository-relative (src/root.zig).
    local dir=$1
    (
        cd "$dir"
        if git apply --check "$patch_file"; then
            git apply "$patch_file"
        elif git apply --check -p0 "$patch_file"; then
            git apply -p0 "$patch_file"
        else
            exit 1
        fi
    )
}
if apply_in "$candidate_copy" >"$apply_log" 2>&1; then
    apply_status=ok
fi

test_argv=("$@")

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


parent_log="$output/parent.log"
candidate_log="$output/candidate.log"
run_suite_with_argv "$parent_copy" "$parent_log" "$output/parent.status"
if [[ $apply_status == ok ]]; then
    run_suite_with_argv "$candidate_copy" "$candidate_log" "$output/candidate.status"
else
    printf '2 0\n' >"$output/candidate.status"
    printf 'patch did not apply\n' >"$candidate_log"
fi

read -r parent_exit parent_seconds <"$output/parent.status"
read -r candidate_exit candidate_seconds <"$output/candidate.status"

decision=inconclusive
reason=unparsed_counts
parent_passed=0
parent_failed=0
parent_skipped=0
parent_total=0
candidate_passed=0
candidate_failed=0
candidate_skipped=0
candidate_total=0
parent_counts_ok=false
candidate_counts_ok=false

if counts=$(parse_zig_counts "$parent_log"); then
    read -r parent_passed parent_failed parent_skipped parent_total <<<"$counts"
    parent_counts_ok=true
fi
if [[ $apply_status == ok ]] && counts=$(parse_zig_counts "$candidate_log"); then
    read -r candidate_passed candidate_failed candidate_skipped candidate_total <<<"$counts"
    candidate_counts_ok=true
fi

if [[ $apply_status != ok ]]; then
    decision=reject
    reason=patch_did_not_apply
elif [[ $parent_counts_ok != true || $candidate_counts_ok != true ]]; then
    decision=inconclusive
    reason=unparsed_counts
elif [[ $parent_total -eq 0 || $candidate_total -eq 0 ]]; then
    decision=inconclusive
    reason=zero_tests
elif [[ $parent_exit -eq 0 && $parent_failed -eq 0 ]]; then
    decision=reject
    reason=no_parent_failure
elif [[ $parent_failed -eq 0 && $parent_exit -ne 0 ]]; then
    decision=inconclusive
    reason=parent_failed_without_test_failure
elif [[ $candidate_exit -ne 0 || $candidate_failed -ne 0 ]]; then
    decision=reject
    reason=candidate_failed
elif [[ $candidate_total -lt $parent_total ]]; then
    decision=reject
    reason=test_count_dropped
elif [[ $candidate_passed -lt $parent_passed ]]; then
    decision=reject
    reason=regression
else
    decision=promote
    reason=parent_failure_fixed_without_regression
fi

test_argv_json=$(jq -n -c '$ARGS.positional' --args -- "${test_argv[@]}")

# shellcheck disable=SC2016
jq -n \
    --argjson test_argv "$test_argv_json" \
    --arg decision "$decision" \
    --arg reason "$reason" \
    --arg hypothesis "$hypothesis" \
    --arg parent "$parent" \
    --arg patch "$patch_file" \
    --arg apply_status "$apply_status" \
    --argjson parent_exit "$parent_exit" \
    --argjson candidate_exit "$candidate_exit" \
    --argjson parent_seconds "$parent_seconds" \
    --argjson candidate_seconds "$candidate_seconds" \
    --argjson parent_passed "$parent_passed" \
    --argjson parent_failed "$parent_failed" \
    --argjson parent_skipped "$parent_skipped" \
    --argjson parent_total "$parent_total" \
    --argjson candidate_passed "$candidate_passed" \
    --argjson candidate_failed "$candidate_failed" \
    --argjson candidate_skipped "$candidate_skipped" \
    --argjson candidate_total "$candidate_total" \
    --argjson timeout_seconds "$timeout_seconds" \
    '{
        decision: $decision,
        reason: $reason,
        hypothesis: $hypothesis,
        parent: $parent,
        patch: $patch,
        apply_status: $apply_status,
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
        candidate_result: {
            exit: $candidate_exit,
            seconds: $candidate_seconds,
            passed: $candidate_passed,
            failed: $candidate_failed,
            skipped: $candidate_skipped,
            total: $candidate_total
        },
        notes: "Bounded experiment: a promotion is not general or autonomous RSI. The test command is operator-supplied and must not come from the patch or a model."
    }' | tee "$output/report.json"
