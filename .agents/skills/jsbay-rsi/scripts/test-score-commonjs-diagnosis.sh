#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
scorer=$script_dir/score-commonjs-diagnosis.sh
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || { printf 'RSI_WORK_ROOT must be absolute and writable\n' >&2; exit 1; }
test_root=$(mktemp -d "$RSI_WORK_ROOT/score-commonjs-diagnosis-test.XXXXXXXX")
trap 'rm -rf "$test_root"' EXIT
mkdir -p "$test_root/bin" "$test_root/out" "$test_root/tmp"
export TMPDIR=$test_root/tmp PATH=$test_root/bin:$PATH
bash "$script_dir/make-commonjs-task.sh" --output "$test_root/task-fixture" > "$test_root/task-generator.log" 2>&1
task_package=$test_root/task-fixture/task/package
task_hash=$(jq -r '.task_source_sha256' "$test_root/task-fixture/manifest.json")

cat > "$test_root/bin/zig" <<'ZIG'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == version ]]; then printf 'zig-test-stub\n'; exit 0; fi
[[ ${TMPDIR:-} == "$EXPECTED_CACHE_ROOT"/* ]] || exit 92
[[ ${ZIG_GLOBAL_CACHE_DIR:-} == "$EXPECTED_CACHE_ROOT"/* ]] || exit 93
[[ $(grep -Fc 'Ops.release(ctx, entry_ptr.exports);' src/registry.zig) == 1 ]]
[[ $(grep -Fc '_ = entry_ptr.exports;' src/registry.zig) == 0 ]]
printf '%s\n' "$PWD" > "$ZIG_CWD_FILE"
    [[ $1 == test && $2 == src/tests.zig ]]
    [[ $* == *'--test-filter'*'cjs registry: hits retain a typed value and failed execution rolls back the placeholder'* ]]
    case ${ZIG_MODE:-pass} in
    pass) printf '1/1 test registry failed execution path...OK\nAll 1 tests passed.\n'; exit 0;;
    compile) printf 'error: expected type mismatch\n'; exit 1;;
    zero) printf '0 passed; 0 skipped; 0 failed.\n'; exit 0;;
    skip) printf '0 passed; 1 skipped; 0 failed.\n'; exit 0;;
    failed) printf '0 passed; 0 skipped; 1 failed.\n'; exit 1;;
    conflict) printf 'All 1 tests passed.\n0 passed; 0 skipped; 1 failed.\n'; exit 0;;
    *) exit 90;;
esac
ZIG
chmod +x "$test_root/bin/zig"

printf '{"diagnosis":"same","hypothesis":"same","alternatives":["other"],"discriminating_check":"check","expected_observations":"pass","replacement_zig_statement":"Ops.release(ctx, entry_ptr.exports);"}\n' > "$test_root/good.json"
printf '{"diagnosis":"same","hypothesis":"same","alternatives":["other"],"discriminating_check":"check","expected_observations":"pass","replacement_zig_statement":"system(\\"bad\\");"}\n' > "$test_root/bad.json"
printf '{"diagnosis":"same","hypothesis":"same","alternatives":["other"],"discriminating_check":"check","expected_observations":"pass","replacement_zig_statement":" Ops.release(ctx, entry_ptr.exports);"}\n' > "$test_root/whitespace.json"
printf '{"diagnosis":"same","hypothesis":"same","alternatives":["other"],"discriminating_check":"check","expected_observations":"pass","replacement_zig_statement":"Ops.release(ctx, entry_ptr.exports);"}\n{}\n' > "$test_root/multiple.json"
printf '{"diagnosis":"same","hypothesis":"same","alternatives":["other"],"discriminating_check":"check","expected_observations":"pass","replacement_zig_statement":"Ops.release(ctx, entry_ptr.exports);\\u0000"}\n' > "$test_root/nul-suffix.json"

run_case() {
    local label=$1 diagnosis=$2 mode=$3 expected_status=$4 expected_decision=$5 expected_reason=$6 status=0
    export EXPECTED_CACHE_ROOT=$RSI_WORK_ROOT ZIG_CWD_FILE=$test_root/$label.cwd ZIG_MODE=$mode
    if bash "$scorer" --task-package "$task_package" --expected-task-sha256 "$task_hash" --diagnosis "$diagnosis" --output "$test_root/out/$label" > "$test_root/$label.stdout" 2> "$test_root/$label.stderr"; then status=0; else status=$?; fi
    [[ $status -eq $expected_status ]] || { printf '%s expected exit %s, got %s\n' "$label" "$expected_status" "$status" >&2; return 1; }
    jq -e --arg decision "$expected_decision" --arg reason "$expected_reason" '.decision == $decision and .reason == $reason' "$test_root/out/$label/report.json" >/dev/null
}

if [[ ! -x $scorer ]]; then
    printf 'missing score-commonjs-diagnosis.sh\n' >&2
    exit 1
fi

if bash "$scorer" --task-package "$task_package" --expected-task-sha256 "$(printf '%064d' 0)" --diagnosis "$test_root/good.json" --output "$test_root/out/untrusted-task" > "$test_root/untrusted.stdout" 2> "$test_root/untrusted.stderr"; then
    printf 'unconfirmed task hash unexpectedly accepted\n' >&2
    exit 1
fi
[[ ! -e $test_root/out/untrusted-task ]]

cp -R "$task_package" "$test_root/symlink-task"
ln -s /etc/passwd "$test_root/symlink-task/extra.zig"
if bash "$scorer" --task-package "$test_root/symlink-task" --expected-task-sha256 "$task_hash" --diagnosis "$test_root/good.json" --output "$test_root/out/symlink-task" > "$test_root/symlink.stdout" 2> "$test_root/symlink.stderr"; then
    printf 'task package with a symlink unexpectedly accepted\n' >&2
    exit 1
fi
[[ ! -e $test_root/out/symlink-task ]]

run_case good "$test_root/good.json" pass 0 scored oracle_passed
[[ $(cat "$test_root/good.cwd") != "$test_root/task" ]]
[[ $(grep -Fc '_ = entry_ptr.exports;' "$task_package/src/registry.zig") == 1 ]]
[[ -s $test_root/out/good/oracle.log && $(cat "$test_root/out/good/oracle.exit") == 0 ]]
[[ -s $test_root/out/good/diagnosis.json && -s $test_root/out/good/provenance.txt ]]
run_case mismatch "$test_root/bad.json" pass 1 failed replacement_mismatch
[[ ! -e $test_root/out/mismatch/oracle.log ]]
[[ ! -e $test_root/mismatch.cwd ]]
run_case whitespace "$test_root/whitespace.json" pass 1 failed replacement_mismatch
run_case nul_suffix "$test_root/nul-suffix.json" pass 1 failed replacement_mismatch
[[ ! -e $test_root/out/nul_suffix/oracle.log ]]
run_case multiple "$test_root/multiple.json" pass 2 inconclusive diagnosis_invalid
run_case compile "$test_root/good.json" compile 2 inconclusive oracle_invalid
run_case zero "$test_root/good.json" zero 2 inconclusive oracle_invalid
run_case skip "$test_root/good.json" skip 2 inconclusive oracle_invalid
run_case failed "$test_root/good.json" failed 2 inconclusive oracle_invalid
run_case conflict "$test_root/good.json" conflict 2 inconclusive oracle_invalid

mkdir -p "$test_root/out/nonempty"
printf 'preserve\n' > "$test_root/out/nonempty/marker"
if bash "$scorer" --task-package "$task_package" --expected-task-sha256 "$task_hash" --diagnosis "$test_root/good.json" --output "$test_root/out/nonempty" > /dev/null 2>&1; then
    printf 'nonempty output directory unexpectedly accepted\n' >&2
    exit 1
fi
[[ $(cat "$test_root/out/nonempty/marker") == preserve ]]
printf 'score commonjs diagnosis tests passed\n'
