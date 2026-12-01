#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/jsbay-jsc-coverage-progress.XXXXXX")"
trap 'rm -rf -- "$temporary"' EXIT
fake_bin="$temporary/bin"
mkdir -p "$fake_bin"

cat > "$fake_bin/zig" <<'FAKE_ZIG'
#!/usr/bin/env bash
set -euo pipefail
cache=''
while (($#)); do
    if [ "$1" = '--cache-dir' ]; then
        cache="$2"
        shift 2
    else
        shift
    fi
done
mkdir -p "$cache/o/0123456789abcdef0123456789abcdef"
printf '#!/usr/bin/env sh\nexit 0\n' > "$cache/o/0123456789abcdef0123456789abcdef/test"
chmod +x "$cache/o/0123456789abcdef0123456789abcdef/test"
printf 'FAKE_ZIG_COMPILE_OUTPUT\n'
FAKE_ZIG

cat > "$fake_bin/kcov" <<'FAKE_KCOV'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = '--version' ]; then
    printf 'kcov 43\n'
    exit 0
fi
skip_solibs=0
for argument in "$@"; do
    if [ "$argument" = '--skip-solibs' ]; then
        skip_solibs=1
    fi
done
if [ "$skip_solibs" -ne 1 ]; then
    echo 'JSC coverage must skip shared libraries outside the source report scope' >&2
    exit 64
fi
previous=''
current=''
for argument in "$@"; do
    previous="$current"
    current="$argument"
done
coverage_directory="$previous"
mkdir -p "$coverage_directory/test.fake"
cat > "$coverage_directory/test.fake/cobertura.xml" <<'XML'
<coverage lines-valid="1" lines-covered="1"><class filename="src/root.zig"><lines><line number="1" hits="1"/></lines></class></coverage>
XML
printf 'FAKE_KCOV_LIVE_OUTPUT\nAll 3 tests passed.\n'
exit "${FAKE_KCOV_EXIT:-0}"
FAKE_KCOV
chmod +x "$fake_bin/zig" "$fake_bin/kcov"

success_output="$temporary/success"
success_log="$temporary/success.log"
if ! PATH="$fake_bin:$PATH" TMPDIR="$temporary" bash "$root/scripts/quality/zig-jsc-coverage.sh" "$success_output" > "$success_log" 2>&1; then
    cat "$success_log" >&2
    exit 1
fi
for expected in 'Compiling JSC engine test binary' 'Running JSC tests under kcov' 'FAKE_KCOV_LIVE_OUTPUT'; do
    if ! grep -Fq "$expected" "$success_log"; then
        echo "Missing progress output: $expected" >&2
        exit 1
    fi
done
if [ "$(cat "$success_output/jsc-tests.json")" != '{"passed":3,"skipped":0,"failed":0}' ]; then
    echo 'Successful kcov output was not summarized' >&2
    exit 1
fi
test -s "$success_output/jsc-coverage.cobertura.xml"

failure_output="$temporary/kcov-failure"
failure_log="$temporary/kcov-failure.log"
if PATH="$fake_bin:$PATH" TMPDIR="$temporary" FAKE_KCOV_EXIT=17 bash "$root/scripts/quality/zig-jsc-coverage.sh" "$failure_output" > "$failure_log" 2>&1; then
    echo 'Expected kcov failure to fail the coverage script' >&2
    exit 1
else
    status=$?
fi
if [ "$status" -ne 2 ]; then
    echo "Expected the coverage script to report kcov failure with exit 2, got $status" >&2
    cat "$failure_log" >&2
    exit 1
fi
if [ "$(grep -Fc 'FAKE_KCOV_LIVE_OUTPUT' "$failure_log")" -ne 1 ]; then
    echo 'Failed kcov output was not streamed exactly once' >&2
    cat "$failure_log" >&2
    exit 1
fi

real_tee="$(command -v tee)"
tee_bin="$temporary/tee-bin"
mkdir -p "$tee_bin"
cat > "$tee_bin/tee" <<'FAKE_TEE'
#!/usr/bin/env bash
set -euo pipefail
"$REAL_TEE" "$@"
exit "$FAKE_TEE_EXIT"
FAKE_TEE
chmod +x "$tee_bin/tee"
tee_output="$temporary/tee-failure"
tee_log="$temporary/tee-failure.log"
if PATH="$tee_bin:$fake_bin:$PATH" TMPDIR="$temporary" REAL_TEE="$real_tee" FAKE_TEE_EXIT=23 bash "$root/scripts/quality/zig-jsc-coverage.sh" "$tee_output" > "$tee_log" 2>&1; then
    echo 'Expected tee failure to fail the coverage script' >&2
    exit 1
else
    status=$?
fi
if [ "$status" -ne 2 ]; then
    echo "Expected the coverage script to report tee failure with exit 2, got $status" >&2
    cat "$tee_log" >&2
    exit 1
fi

echo 'JSC coverage progress and pipeline failure checks passed.'
