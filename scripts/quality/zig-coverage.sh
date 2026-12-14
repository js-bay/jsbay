#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
Usage:
  zig-coverage.sh <output-directory>
  zig-coverage.sh --collect <quickjs|quickjs_ng> <shard-directory>
  zig-coverage.sh --merge <quickjs-shard-dir> <quickjs-ng-shard-dir> <output-directory>
EOF
    exit 2
}

root="$(git rev-parse --show-toplevel)"

require_kcov() {
    case "$(kcov --version)" in
        'kcov 43'|'kcov 44') ;;
        *)
            echo 'kcov 43 or 44 is required for comparable coverage reports' >&2
            exit 2
            ;;
    esac
}

disk_usage() {
    local work_dir="$1"
    local phase="$2"
    local usage
    if usage="$(df -h "$work_dir" 2>/dev/null | awk 'NR == 2 {printf "total=%s used=%s available=%s", $2, $3, $4}')" && [ -n "$usage" ]; then
        echo "Disk usage $phase: $usage" >&2
    else
        echo "Disk usage $phase: unavailable" >&2
    fi
}

check_output_clean() {
    local output="$1"
    local file
    for file in coverage.cobertura.xml coverage-invalid.cobertura.xml coverage-tests.json quickjs-tests.json quickjs-ng-tests.json pawl.coverage.yaml quickjs-coverage.cobertura.xml quickjs-ng-coverage.cobertura.xml quickjs-engines-coverage.cobertura.xml pawl.quickjs-engines-coverage.yaml quickjs-engines-coverage.json; do
        if [ -e "$output/$file" ]; then
            echo "Coverage output already exists: $output/$file" >&2
            exit 2
        fi
    done
}

check_shard_clean() {
    local shard_dir="$1"
    local backend="$2"
    local entry
    for entry in "$backend-coverage.cobertura.xml" "$backend-tests.json" "$backend-kcov" coverage-invalid.cobertura.xml debug-lines-sample.txt; do
        if [ -e "$shard_dir/$entry" ]; then
            echo "Coverage shard output already exists: $shard_dir/$entry" >&2
            exit 2
        fi
    done
}

collect_backend_coverage() {
    local backend="$1"
    local shard_dir="$2"
    local work_dir="$3"
    local failure_dir="$4"
    case "$backend" in
        quickjs|quickjs_ng) ;;
        *) echo "Unsupported coverage backend: $backend" >&2; exit 2 ;;
    esac
    mkdir -p "$shard_dir" "$failure_dir"

    local cache="$work_dir/$backend-cache"
    local log="$work_dir/$backend-build.log"
    disk_usage "$work_dir" "before $backend compile"
    if ! zig build test-compile "-Dbackend=$backend" -Dtest-llvm=true --cache-dir "$cache" > "$log" 2>&1; then
        cat "$log" >&2
        exit 2
    fi
    disk_usage "$work_dir" "after $backend compile"
    local binaries=("$cache"/o/*/test)
    if [ "${#binaries[@]}" -ne 1 ] || [ ! -x "${binaries[0]}" ]; then
        echo "Expected exactly one compiled $backend engine test binary" >&2
        exit 2
    fi

    local coverage_directory="$work_dir/$backend-kcov"
    mkdir -p "$coverage_directory"
    local test_log="$work_dir/$backend-tests.log"
    if ! kcov --include-path="$root/src/" --exclude-path="$root/src/tests/" "$coverage_directory" "${binaries[0]}" > "$test_log" 2>&1; then
        cat "$test_log" >&2
        exit 2
    fi
    disk_usage "$work_dir" "after $backend kcov"

    local summary="$work_dir/$backend-tests.json"
    if ! node "$root/scripts/quality/zig-coverage-summary.mjs" < "$test_log" > "$summary"; then
        cat "$test_log" >&2
        exit 2
    fi

    local reports=("$coverage_directory"/test.*/cobertura.xml)
    if [ "${#reports[@]}" -ne 1 ] || [ ! -s "${reports[0]}" ]; then
        echo "Expected one non-empty $backend Cobertura report" >&2
        exit 2
    fi
    if ! node "$root/scripts/quality/zig-coverage-report.mjs" < "${reports[0]}"; then
        cp "${reports[0]}" "$failure_dir/coverage-invalid.cobertura.xml"
        if command -v readelf >/dev/null 2>&1; then
            readelf --debug-dump=rawline "${binaries[0]}" > "$work_dir/$backend-debug-lines.txt" 2>&1 || true
            awk 'NR <= 80 || (/\.zig/ && count++ < 40)' "$work_dir/$backend-debug-lines.txt" > "$failure_dir/debug-lines-sample.txt"
        fi
        cat "$test_log" >&2
        exit 2
    fi
    disk_usage "$work_dir" "after $backend summary and report validation"

    cp "$summary" "$shard_dir/$backend-tests.json"
    cp "${reports[0]}" "$shard_dir/$backend-coverage.cobertura.xml"
    cp -R "$(dirname "${reports[0]}")" "$shard_dir/$backend-kcov"
    cat "$summary" >&2
    disk_usage "$work_dir" "before $backend compile cache removal"
    rm -rf -- "$cache"
    disk_usage "$work_dir" "after $backend compile cache removal"
}

merge_backend_coverages() {
    local quickjs_shard="$1"
    local ng_shard="$2"
    local output="$3"
    local work_dir="$4"

    local quickjs_xml="$quickjs_shard/quickjs-coverage.cobertura.xml"
    local ng_xml="$ng_shard/quickjs_ng-coverage.cobertura.xml"
    local quickjs_kcov="$quickjs_shard/quickjs-kcov"
    local ng_kcov="$ng_shard/quickjs_ng-kcov"
    local quickjs_tests="$quickjs_shard/quickjs-tests.json"
    local ng_tests="$ng_shard/quickjs_ng-tests.json"

    for required in "$quickjs_xml" "$ng_xml" "$quickjs_tests" "$ng_tests"; do
        [ -s "$required" ] || { echo "Missing required shard output: $required" >&2; exit 2; }
    done
    [ -d "$quickjs_kcov" ] || { echo "Missing required shard kcov directory: $quickjs_kcov" >&2; exit 2; }
    [ -d "$ng_kcov" ] || { echo "Missing required shard kcov directory: $ng_kcov" >&2; exit 2; }

    cp "$ng_xml" "$output/coverage.cobertura.xml"
    cp "$ng_tests" "$output/coverage-tests.json"
    cp "$ng_tests" "$output/quickjs-ng-tests.json"
    cp "$quickjs_tests" "$output/quickjs-tests.json"
    cp "$quickjs_xml" "$output/quickjs-coverage.cobertura.xml"
    cp "$ng_xml" "$output/quickjs-ng-coverage.cobertura.xml"

    disk_usage "$work_dir" 'before kcov merge'
    if ! kcov --merge "$work_dir/merged" "$quickjs_kcov" "$ng_kcov" > "$work_dir/merge.log" 2>&1; then
        cat "$work_dir/merge.log" >&2
        exit 2
    fi
    disk_usage "$work_dir" 'after kcov merge'

    local merged_report="$work_dir/merged/kcov-merged/cobertura.xml"
    test -s "$merged_report"
    if ! node "$root/scripts/quality/zig-coverage-report.mjs" < "$merged_report"; then
        echo 'Merged backend coverage report is invalid' >&2
        cat "$work_dir/merge.log" >&2
        exit 2
    fi
    if ! node "$root/scripts/quality/zig-coverage-merge.mjs" "$quickjs_xml" "$ng_xml" "$merged_report" "$output/quickjs-engines-coverage.cobertura.xml" > "$output/quickjs-engines-coverage.json"; then
        cat "$work_dir/merge.log" >&2
        exit 2
    fi

    cp "$root/pawl.coverage.yaml" "$output/pawl.coverage.yaml"
    cat > "$output/pawl.quickjs-engines-coverage.yaml" <<'EOF'
dimensions:
  - id: quickjs-engines-compiled-zig-line-coverage
    title: QuickJS and QuickJS-NG compiled Zig source line coverage
    direction: higher-is-better
    builtin: coverage
    options:
      file: quickjs-engines-coverage.cobertura.xml
      format: cobertura
      metric: lines
EOF
    "${PAWL:-pawl}" measure -c "$output/pawl.coverage.yaml"
    "${PAWL:-pawl}" measure -c "$output/pawl.quickjs-engines-coverage.yaml"
}

cd "$root"
if [ "$#" -eq 1 ]; then
    output="$1"
    mkdir -p "$output"
    output="$(cd "$output" && pwd -P)"
    check_output_clean "$output"
    require_kcov
    work="$(mktemp -d "${TMPDIR:-/tmp}/jsbay-coverage.XXXXXX")"
    trap 'rm -rf -- "$work"' EXIT
    collect_backend_coverage quickjs "$work/shards/quickjs" "$work" "$output"
    collect_backend_coverage quickjs_ng "$work/shards/quickjs_ng" "$work" "$output"
    merge_backend_coverages "$work/shards/quickjs" "$work/shards/quickjs_ng" "$output" "$work"
elif [ "$#" -eq 3 ] && [ "$1" = "--collect" ]; then
    backend="$2"
    shard_dir="$3"
    case "$backend" in
        quickjs|quickjs_ng) ;;
        *) echo "Unsupported coverage backend: $backend" >&2; exit 2 ;;
    esac
    mkdir -p "$shard_dir"
    shard_dir="$(cd "$shard_dir" && pwd -P)"
    check_shard_clean "$shard_dir" "$backend"
    require_kcov
    work="$(mktemp -d "${TMPDIR:-/tmp}/jsbay-coverage.XXXXXX")"
    trap 'rm -rf -- "$work"' EXIT
    collect_backend_coverage "$backend" "$shard_dir" "$work" "$shard_dir"
elif [ "$#" -eq 4 ] && [ "$1" = "--merge" ]; then
    quickjs_shard="$2"
    ng_shard="$3"
    output="$4"
    mkdir -p "$output"
    output="$(cd "$output" && pwd -P)"
    check_output_clean "$output"
    require_kcov
    work="$(mktemp -d "${TMPDIR:-/tmp}/jsbay-coverage.XXXXXX")"
    trap 'rm -rf -- "$work"' EXIT
    merge_backend_coverages "$quickjs_shard" "$ng_shard" "$output" "$work"
else
    usage
fi
