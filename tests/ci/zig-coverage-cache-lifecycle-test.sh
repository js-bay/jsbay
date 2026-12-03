#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/jsbay-coverage-lifecycle-test.XXXXXX")"
trap 'rm -rf -- "$temporary"' EXIT
fake_bin="$temporary/bin"
state="$temporary/state"
real_df="$(command -v df)"
mkdir -p "$fake_bin" "$state"

cat > "$fake_bin/zig" <<'FAKE_ZIG'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = 'run' ]; then
    exit 0
fi
backend=''
cache=''
while (($#)); do
    case "$1" in
        -Dbackend=*) backend="${1#-Dbackend=}" ;;
        --cache-dir) cache="$2"; shift ;;
    esac
    shift
done
if [ "$backend" = quickjs_ng ]; then
    previous_cache="$(cat "$TEST_STATE_DIR/quickjs-cache")"
    if [ -d "$previous_cache" ]; then
        echo 'PREVIOUS_BACKEND_CACHE_STILL_EXISTS' >&2
        exit 71
    fi
fi
mkdir -p "$cache/o/0123456789abcdef0123456789abcdef"
printf '#!/usr/bin/env sh\nexit 0\n' > "$cache/o/0123456789abcdef0123456789abcdef/test"
chmod +x "$cache/o/0123456789abcdef0123456789abcdef/test"
printf '%s\n' "$cache" > "$TEST_STATE_DIR/$backend-cache"
FAKE_ZIG
cat > "$fake_bin/kcov" <<'FAKE_KCOV'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = '--version' ]; then
    printf 'kcov 43\n'
    exit 0
fi
if [ "${1:-}" = '--merge' ]; then
    merged="$2"
    quickjs_dir="$3"
    quickjs_ng_dir="$4"
    quickjs_xml="$quickjs_dir/cobertura.xml"
    quickjs_ng_xml="$quickjs_ng_dir/cobertura.xml"
    test -s "$quickjs_xml"
    test -s "$quickjs_ng_xml"
    quickjs_cache="$(cat "$TEST_STATE_DIR/quickjs-cache")"
    quickjs_ng_cache="$(cat "$TEST_STATE_DIR/quickjs_ng-cache")"
    if [ -d "$quickjs_cache" ] || [ -d "$quickjs_ng_cache" ]; then
        echo 'COMPILE_CACHE_REMAINS_DURING_MERGE' >&2
        exit 72
    fi
    mkdir -p "$merged/kcov-merged"
    cp "$quickjs_xml" "$merged/kcov-merged/cobertura.xml"
    printf '%s\n' "$quickjs_xml" "$quickjs_ng_xml" > "$TEST_STATE_DIR/merge-inputs"
    printf 'FAKE_KCOV_MERGE_INPUTS_OK\n'
    exit 0
fi

binary="${@: -1}"
case "$binary" in
    */quickjs-cache/*) backend=quickjs ;;
    */quickjs_ng-cache/*) backend=quickjs_ng ;;
    *) echo "Unexpected kcov binary: $binary" >&2; exit 73 ;;
esac
test -x "$binary"
cache="$(cat "$TEST_STATE_DIR/$backend-cache")"
test -d "$cache"
if [ "${FAKE_KCOV_FAIL_BACKEND:-}" = "$backend" ]; then
    printf '%s\n' "$cache" > "$TEST_STATE_DIR/failure-cache"
    printf 'FAKE_KCOV_FAILURE_OUTPUT\n'
    exit 31
fi
coverage_directory=''
for argument in "$@"; do
    case "$argument" in
        */quickjs-kcov|*/quickjs_ng-kcov) coverage_directory="$argument" ;;
    esac
done
test -n "$coverage_directory"
mkdir -p "$coverage_directory/test.fake"
cat > "$coverage_directory/test.fake/cobertura.xml" <<'XML'
<coverage lines-valid="1" lines-covered="1"><class filename="root.zig" lines-valid="1" lines-covered="1"><lines><line number="1" hits="1"/></lines></class></coverage>
XML
printf 'All 3 tests passed.\n'
FAKE_KCOV
cat > "$fake_bin/pawl" <<'FAKE_PAWL'
#!/usr/bin/env bash
set -euo pipefail
test "$1" = measure
test -s "$3"
FAKE_PAWL
cat > "$fake_bin/df" <<'FAKE_DF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${FAKE_DF_FAIL:-0}" = 1 ]; then
    exit 74
fi
"$REAL_DF" "$@"
FAKE_DF
chmod +x "$fake_bin/zig" "$fake_bin/kcov" "$fake_bin/pawl" "$fake_bin/df"

success_output="$temporary/success"
success_log="$temporary/success.log"
if ! PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" bash "$root/scripts/quality/zig-coverage.sh" "$success_output" > "$success_log" 2>&1; then
    cat "$success_log" >&2
    exit 1
fi
for expected in 'Disk usage after quickjs compile cache removal' 'Disk usage before kcov merge'; do
    if ! grep -Fq "$expected" "$success_log"; then
        echo "Missing lifecycle or disk-space evidence: $expected" >&2
        cat "$success_log" >&2
        exit 1
    fi
done
test -s "$state/merge-inputs"
test "$(wc -l < "$state/merge-inputs")" -eq 2
test -s "$success_output/quickjs-coverage.cobertura.xml"
test -s "$success_output/quickjs-ng-coverage.cobertura.xml"
test -s "$success_output/quickjs-tests.json"
test -s "$success_output/quickjs-ng-tests.json"
test -s "$success_output/quickjs-engines-coverage.cobertura.xml"
test -s "$success_output/quickjs-engines-coverage.json"

diagnostic_output="$temporary/diagnostic-failure"
diagnostic_log="$temporary/diagnostic-failure.log"
if ! PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" FAKE_DF_FAIL=1 bash "$root/scripts/quality/zig-coverage.sh" "$diagnostic_output" > "$diagnostic_log" 2>&1; then
    cat "$diagnostic_log" >&2
    exit 1
fi
grep -Fq 'Disk usage before quickjs compile: unavailable' "$diagnostic_log"
test -s "$diagnostic_output/quickjs-engines-coverage.cobertura.xml"

failure_output="$temporary/failure"
failure_log="$temporary/failure.log"
if PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" FAKE_KCOV_FAIL_BACKEND=quickjs bash "$root/scripts/quality/zig-coverage.sh" "$failure_output" > "$failure_log" 2>&1; then
    echo 'Expected the first backend kcov failure to fail coverage' >&2
    exit 1
else
    status=$?
fi
if [ "$status" -ne 2 ]; then
    echo "Expected coverage failure exit 2, got $status" >&2
    cat "$failure_log" >&2
    exit 1
fi
if [ -d "$(cat "$state/failure-cache")" ]; then
    echo 'Coverage failure retained its temporary compile cache' >&2
    exit 1
fi
if find "$temporary" -maxdepth 1 -type d -name 'jsbay-coverage.*' -print -quit | grep -q .; then
    echo 'Coverage failure left its temporary workspace behind' >&2
    exit 1
fi
if grep -Fq 'FAKE_KCOV_MERGE_INPUTS_OK' "$failure_log"; then
    echo 'Coverage merge ran after a backend failure' >&2
    exit 1
fi

shard_quickjs="$temporary/shard-quickjs"
shard_ng="$temporary/shard-ng"
shard_merged="$temporary/shard-merged"
shard_log="$temporary/shard.log"
if ! PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" bash "$root/scripts/quality/zig-coverage.sh" --collect quickjs "$shard_quickjs" > "$shard_log" 2>&1; then
    cat "$shard_log" >&2
    exit 1
fi
if ! PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" bash "$root/scripts/quality/zig-coverage.sh" --collect quickjs_ng "$shard_ng" >> "$shard_log" 2>&1; then
    cat "$shard_log" >&2
    exit 1
fi
if ! PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" bash "$root/scripts/quality/zig-coverage.sh" --merge "$shard_quickjs" "$shard_ng" "$shard_merged" >> "$shard_log" 2>&1; then
    cat "$shard_log" >&2
    exit 1
fi
test -s "$shard_merged/quickjs-coverage.cobertura.xml"
test -s "$shard_merged/quickjs-ng-coverage.cobertura.xml"
test -s "$shard_merged/quickjs-tests.json"
test -s "$shard_merged/quickjs-ng-tests.json"
test -s "$shard_merged/quickjs-engines-coverage.cobertura.xml"
test -s "$shard_merged/quickjs-engines-coverage.json"

dirty_shard="$temporary/dirty-shard"
mkdir -p "$dirty_shard/quickjs-kcov"
printf '%s\n' 'keep' > "$dirty_shard/quickjs-kcov/marker.txt"
if PATH="$fake_bin:$PATH" TMPDIR="$temporary" ZIG="$fake_bin/zig" TEST_STATE_DIR="$state" PAWL="$fake_bin/pawl" REAL_DF="$real_df" bash "$root/scripts/quality/zig-coverage.sh" --collect quickjs "$dirty_shard" > "$temporary/dirty.log" 2>&1; then
    echo 'Expected --collect to refuse overwriting an existing shard directory' >&2
    exit 1
fi
test "$(cat "$dirty_shard/quickjs-kcov/marker.txt")" = 'keep'

echo 'Zig coverage cache lifecycle checks passed.'
