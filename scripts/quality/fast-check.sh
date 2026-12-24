#!/usr/bin/env bash
# Path-routed local fast verification gate for developer and AI agent loops.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

base_ref=""
full_mode=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --base)
            if [ "$#" -lt 2 ]; then
                echo "Usage: fast-check.sh [--base <git-ref>] [--full]" >&2
                exit 2
            fi
            base_ref="$2"
            shift 2
            ;;
        --full)
            full_mode=1
            shift
            ;;
        -h|--help)
            echo "Usage: fast-check.sh [--base <git-ref>] [--full]"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ -z "$base_ref" ]; then
    if git rev-parse --verify --quiet origin/main >/dev/null; then
        base_ref="origin/main"
    elif git rev-parse --verify --quiet main >/dev/null; then
        base_ref="main"
    else
        base_ref="HEAD"
    fi
fi

changed_files="$({
    git diff --name-only "$base_ref" 2>/dev/null || true
    git ls-files --others --exclude-standard 2>/dev/null || true
} | awk 'NF && !seen[$0]++')"

if [ -z "$changed_files" ] && git rev-parse --verify --quiet HEAD~1 >/dev/null; then
    changed_files="$(git diff --name-only HEAD~1..HEAD 2>/dev/null || true)"
fi

echo "[fast] base=$base_ref full=$full_mode"
echo "[fast] zig build test-fmt"
zig build test-fmt --summary none

echo "[fast] zig build tool -- privacy"
zig build tool -- privacy

need_docs=0
need_tooling=0
need_core=0
need_apple_sdk=0
need_android_sdk=0
need_dotnet_sdk=0
need_harmony_sdk=0
need_native_format=0

while IFS= read -r path; do
    [ -z "$path" ] && continue
    case "$path" in
        src/backend/escargot/*|src/backend/escargot.zig|src/backend/hermes/*|src/backend/hermes.zig|scripts/rebuild-*|tests/hermes*|docs/capability.md|docs/production-gaps.md)
            if [[ "$path" == docs/* ]]; then need_docs=1; fi
            ;;
        docs/*)
            need_docs=1
            ;;
        scripts/*|tools/*|.github/*|Makefile)
            need_tooling=1
            ;;
        src/*|include/*|libs/*|build.zig|build_support.zig|build.zig.zon|tests/*|vendor/quickjs*)
            need_core=1
            ;;
        sdk/apple/*)
            need_apple_sdk=1
            need_native_format=1
            ;;
        sdk/android/*)
            need_android_sdk=1
            need_native_format=1
            ;;
        sdk/dotnet/*)
            need_dotnet_sdk=1
            ;;
        sdk/harmony/*)
            need_harmony_sdk=1
            ;;
        sdk/node/*|sdk/*)
            need_native_format=1
            ;;
        *)
            ;;
    esac
done <<< "$changed_files"

if [ "$full_mode" -eq 1 ]; then
    need_docs=1
    need_tooling=1
    need_core=1
fi

if [ "$need_docs" -eq 1 ]; then
    echo "[fast] zig build tool -- check-docs"
    zig build tool -- check-docs
fi

if [ "$need_tooling" -eq 1 ]; then
    echo "[fast] zig build tool -- check-tooling"
    zig build tool -- check-tooling
    echo "[fast] zig build test-tools"
    zig build test-tools --summary none
fi

if [ "$need_core" -eq 1 ]; then
    echo "[fast] zig build tool -- check-c-abi"
    zig build tool -- check-c-abi
    echo "[fast] zig build tool -- check-c-allocator"
    zig build tool -- check-c-allocator

    echo "[fast] zig build test-engine -Dbackend=quickjs_ng"
    zig build test-engine -Dbackend=quickjs_ng --summary none

    echo "[fast] quickjs_ng GC stress probes (5 contracts)"
    for test_filter in \
        'Global and Weak are empty after engine.destroy' \
        'Rooted: GC stress keeps object live until final unroot' \
        'finalizer contract: deferred finalizer runs off the finalizer stack and can eval' \
        'rejection: timer callback rejection is reported before teardown and tracker is clean after ID reuse' \
        'timers: clearInterval from its own callback'; do
        output="$(zig build test-engine -Dbackend=quickjs_ng -Dquickjs-gc-stress=true -Dtest-filter="$test_filter" --summary all 2>&1)"
        if ! printf '%s\n' "$output" | grep -Eq '[1-9][0-9]*/[1-9][0-9]* tests passed|\+- run test cached'; then
            printf '%s\n' "$output" >&2
            echo "GC stress filter ran zero tests: $test_filter" >&2
            exit 1
        fi
    done

    if [ "$full_mode" -eq 1 ]; then
        echo "[fast] zig build test-engine -Dbackend=quickjs (default backend)"
        zig build test-engine -Dbackend=quickjs --summary none
    fi

    if [ "$(uname -s)" = "Darwin" ]; then
        echo "[fast] jsc ReleaseSafe Rooted GC probe"
        zig build test-engine -Dbackend=jsc -Doptimize=ReleaseSafe -Dtest-filter="Rooted:" --summary none
        echo "[fast] multi-pack filters (quickjs_ng,jsc)"
        for test_filter in "packed" "create_with_options" "async boundary:"; do
            output="$(zig build test-engine -Dbackends=quickjs_ng,jsc -Dtest-filter="$test_filter" --summary all 2>&1)"
            if ! printf '%s\n' "$output" | grep -Eq '[1-9][0-9]*/[1-9][0-9]* tests passed|\+- run test cached'; then
                printf '%s\n' "$output" >&2
                echo "Multi-pack filter ran zero tests: $test_filter" >&2
                exit 1
            fi
        done
    fi
fi

if command -v pawl >/dev/null 2>&1; then
    checks=""
    [ "$need_native_format" -eq 1 ] && checks="${checks:+$checks,}native-format"
    [ "$need_android_sdk" -eq 1 ] && checks="${checks:+$checks,}android-style"
    [ "$need_dotnet_sdk" -eq 1 ] && checks="${checks:+$checks,}dotnet-style,dotnet-lint"
    [ "$need_harmony_sdk" -eq 1 ] && checks="${checks:+$checks,}harmony-style"
    if [ "$need_apple_sdk" -eq 1 ] && [ "$(uname -s)" = "Darwin" ]; then
        checks="${checks:+$checks,}apple-style,apple-lint"
    fi
    if [ -n "$checks" ]; then
        echo "[fast] pawl measure --only $checks"
        pawl measure --only "$checks"
    fi
fi

echo "[fast] PASS"
