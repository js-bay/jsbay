#!/usr/bin/env bash
# Codex-free checker for product invariants that official package tests do not
# already cover. It materializes a parent work package and records whether
# those cases demonstrate a failure. It does not invoke a model, does not
# apply a patch, and is not general or autonomous RSI.
set -euo pipefail

usage() {
    printf 'usage: %s --parent DIR --output DIR [--suite source-map-url|json-escape|transport-json|async-stack-json|script-end|url-regex-alt] [--timeout-seconds N]\n' "$(basename "$0")" >&2
    exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
parent=""
output=""
suite=source-map-url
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
        --suite)
            suite=${2:-}
            shift 2
            ;;
        --timeout-seconds)
            timeout_seconds=${2:-}
            shift 2
            ;;
        --help|-h)
            usage
            ;;
        *)
            usage
            ;;
    esac
done

[[ -n $parent && -d $parent && -n $output ]] || usage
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
case "$suite" in
    source-map-url|json-escape|transport-json|async-stack-json|script-end|url-regex-alt) ;;
    *)
        printf 'unsupported suite: %s\n' "$suite" >&2
        exit 2
        ;;
esac

mkdir -p "$output/package"
source_file=""
test_argv=()

if [[ $suite == source-map-url ]]; then
    if [[ -f $parent/src/inspector/source_journal.zig ]]; then
        source_file=$parent/src/inspector/source_journal.zig
    elif [[ -f $parent/source_journal.zig ]]; then
        source_file=$parent/source_journal.zig
    else
        printf 'parent has no src/inspector/source_journal.zig or source_journal.zig\n' >&2
        exit 2
    fi
    cases=$script_dir/invariants/source-map-url.zig
    [[ -f $cases ]] || {
        printf 'invariant cases missing: %s\n' "$cases" >&2
        exit 1
    }
    cp "$source_file" "$output/package/source_journal.zig"
    cp "$cases" "$output/package/source_map_url.zig"
    test_argv=(zig test source_map_url.zig)

elif [[ $suite == script-end ]]; then
    if [[ -f $parent/src/inspector/source_journal.zig ]]; then
        source_file=$parent/src/inspector/source_journal.zig
    elif [[ -f $parent/source_journal.zig ]]; then
        source_file=$parent/source_journal.zig
    else
        printf "parent has no src/inspector/source_journal.zig or source_journal.zig\n" >&2
        exit 2
    fi
    cases=$script_dir/invariants/script-end.zig
    [[ -f $cases ]] || {
        printf "invariant cases missing: %s\n" "$cases" >&2
        exit 1
    }
    cp "$source_file" "$output/package/source_journal.zig"
    cp "$cases" "$output/package/script_end.zig"
    test_argv=(zig test script_end.zig)
elif [[ $suite == json-escape ]]; then
    if [[ -f $parent/libs/inspector/src/json_writer.zig ]]; then
        source_file=$parent/libs/inspector/src/json_writer.zig
        tar -C "$parent/libs/inspector/src" -h --exclude='.zig-cache' --exclude='zig-cache' -cf - . | tar -C "$output/package" -xf -
    elif [[ -d $parent/src && -f $parent/src/json_writer.zig ]]; then
        source_file=$parent/src/json_writer.zig
        tar -C "$parent/src" -h --exclude='.zig-cache' --exclude='zig-cache' -cf - . | tar -C "$output/package" -xf -
    elif [[ -f $parent/json_writer.zig ]]; then
        source_file=$parent/json_writer.zig
        cp "$source_file" "$output/package/json_writer.zig"
    else
        printf 'parent has no libs/inspector/src/json_writer.zig or json_writer.zig\n' >&2
        exit 2
    fi
    cases=$script_dir/invariants/json-escape.zig
    [[ -f $cases ]] || {
        printf 'invariant cases missing: %s\n' "$cases" >&2
        exit 1
    }
    cp "$cases" "$output/package/json_escape.zig"
    test_argv=(zig test json_escape.zig)

elif [[ $suite == transport-json ]]; then
    if [[ -f $parent/libs/inspector_transport/src/root.zig ]]; then
        source_file=$parent/libs/inspector_transport/src/root.zig
        tar -C "$parent/libs/inspector_transport/src" -h --exclude='.zig-cache' --exclude='zig-cache' -cf - . | tar -C "$output/package" -xf -
    elif [[ -f $parent/src/root.zig && -f $parent/build.zig ]]; then
        source_file=$parent/src/root.zig
        tar -C "$parent/src" -h --exclude='.zig-cache' --exclude='zig-cache' -cf - . | tar -C "$output/package" -xf -
    elif [[ -f $parent/root.zig ]]; then
        source_file=$parent/root.zig
        cp "$source_file" "$output/package/root.zig"
    else
        printf 'parent has no libs/inspector_transport/src/root.zig or root.zig\n' >&2
        exit 2
    fi
    cases=$script_dir/invariants/transport-json.zig
    [[ -f $cases ]] || {
        printf 'invariant cases missing: %s\n' "$cases" >&2
        exit 1
    }
    cat "$cases" >> "$output/package/root.zig"
    test_argv=(zig test root.zig)
elif [[ $suite == async-stack-json ]]; then
    if [[ -f $parent/src/inspector/async_stack.zig && -f $parent/build.zig ]]; then
        source_file=$parent/src/inspector/async_stack.zig
        tar -C "$parent" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' --exclude='zig-out' -cf - . | tar -C "$output/package" -xf -
    else
        printf 'parent has no build.zig and src/inspector/async_stack.zig\n' >&2
        exit 2
    fi
    cases=$script_dir/invariants/async-stack-json.zig
    [[ -f $cases ]] || {
        printf 'invariant cases missing: %s\n' "$cases" >&2
        exit 1
    }
    cat "$cases" >> "$output/package/src/inspector/async_stack.zig"
    test_argv=(zig build test-engine -Dtest-filter=async-stack-json --summary all)
elif [[ $suite == url-regex-alt ]]; then
    if [[ -f $parent/src/inspector/debugger_gate.zig && -f $parent/build.zig ]]; then
        source_file=$parent/src/inspector/debugger_gate.zig
        tar -C "$parent" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' --exclude='zig-out' -cf - . | tar -C "$output/package" -xf -
    else
        printf 'parent has no build.zig and src/inspector/debugger_gate.zig\n' >&2
        exit 2
    fi
    cases=$script_dir/invariants/url-regex-alt.zig
    [[ -f $cases ]] || {
        printf 'invariant cases missing: %s\n' "$cases" >&2
        exit 1
    }
    cat "$cases" >> "$output/package/src/inspector/debugger_gate.zig"
    test_argv=(zig build test-engine -Dtest-filter=url-regex-alt --summary all)
fi

set +e
[[ ${#test_argv[@]} -gt 0 ]] || {
    printf 'no test command for suite: %s\n' "$suite" >&2
    exit 2
}

bash "$script_dir/discover-failure.sh" \
    --parent "$output/package" \
    --output "$output/discovery" \
    --timeout-seconds "$timeout_seconds" \
    -- "${test_argv[@]}"
discover_ex=$?
set -e
if [[ $discover_ex -ne 0 ]]; then
    printf 'discover-failure.sh exited %s\n' "$discover_ex" >&2
    exit "$discover_ex"
fi

[[ -f $output/discovery/report.json ]] || {
    printf 'discovery report missing\n' >&2
    exit 1
}

jq --arg suite "$suite" --arg source "$source_file" \
    '. + {suite: $suite, source: $source, notes: "Codex-free untested-invariant checker. A demonstrated failure is not a promotion and is not general or autonomous RSI."}' \
    "$output/discovery/report.json" | tee "$output/report.json"
