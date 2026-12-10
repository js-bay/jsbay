#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
builder=$script_dir/make-commonjs-task.sh
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || { printf 'RSI_WORK_ROOT must name an absolute writable directory\n' >&2; exit 2; }
test_root=$(mktemp -d "$RSI_WORK_ROOT/jsbay-commonjs-task-test.XXXXXXXX")
trap 'rm -rf "$test_root"' EXIT
run_dir=$test_root/generated

bash "$builder" --output "$run_dir"

[[ -s $run_dir/task/issue.md ]]
[[ -f $run_dir/task/package/src/registry.zig ]]
[[ -f $run_dir/task/package/src/tests.zig ]]
[[ -s $run_dir/source.snapshot.tar ]]
[[ -s $run_dir/oracle/pristine.log ]]
[[ -s $run_dir/oracle/faulty.log ]]
[[ -s $run_dir/oracle/fault.patch ]]
[[ -s $run_dir/oracle/commands.txt ]]
[[ $(cat "$run_dir/oracle/pristine.exit") == 0 ]]
[[ $(cat "$run_dir/oracle/faulty.exit") != 0 ]]
if rg -qi 'registry\.zig|Ops\.release|entry_ptr|pinned_module' "$run_dir/task/issue.md"; then
    printf 'Issue description exposes implementation details\n' >&2
    exit 1
fi
grep -Fq 'correct the reference lifecycle' "$run_dir/task/issue.md"
jq -e '.oracle_status == "valid" and .pristine.exit_code == 0 and .pristine.executed == 1 and .pristine.passed == 1 and .pristine.skipped == 0 and .pristine.failed == 0 and .faulty.executed == 1 and .faulty.passed == 0 and .faulty.skipped == 0 and .faulty.failed == 1 and .faulty.classification == "behavior_failure"' "$run_dir/manifest.json" >/dev/null
jq -e '.source_snapshot_sha256 | test("^[0-9a-f]{64}$")' "$run_dir/manifest.json" >/dev/null
jq -e '.task_source_sha256 | test("^[0-9a-f]{64}$")' "$run_dir/manifest.json" >/dev/null
jq -e '.fault_patch_sha256 | test("^[0-9a-f]{64}$")' "$run_dir/manifest.json" >/dev/null
grep -Fq 'expected 0, found 1' "$run_dir/oracle/faulty.log"
grep -Fq 'Ops.release(ctx, entry_ptr.exports);' "$run_dir/oracle/fault.patch"
grep -Fq '_ = entry_ptr.exports;' "$run_dir/oracle/fault.patch"
grep -Fq 'apply oracle/fault.patch with patch -p1' "$run_dir/oracle/commands.txt"

# A source symlink must be rejected before the fault is copied into its target.
fake_root=$test_root/fake-checkout
fake_scripts=$fake_root/.agents/skills/jsbay-rsi/scripts
mkdir -p "$fake_scripts/fixtures/commonjs-cache-retain" "$fake_root/libs"
cp "$builder" "$fake_scripts/make-commonjs-task.sh"
cp "$script_dir/fixtures/commonjs-cache-retain/issue.md" "$fake_scripts/fixtures/commonjs-cache-retain/issue.md"
cp -R "$(cd "$script_dir/../../../.." && pwd -P)/libs/commonjs" "$fake_root/libs/commonjs"
canary=$test_root/outside-registry.zig
cp "$fake_root/libs/commonjs/src/registry.zig" "$canary"
ln -fs "$canary" "$fake_root/libs/commonjs/src/registry.zig"
canary_before=$(shasum -a 256 "$canary" | awk '{print $1}')
if bash "$fake_scripts/make-commonjs-task.sh" --output "$test_root/symlink-output" > "$test_root/symlink.stdout" 2> "$test_root/symlink.stderr"; then
    printf 'source symlink unexpectedly accepted\n' >&2
    exit 1
fi
[[ $(shasum -a 256 "$canary" | awk '{print $1}') == "$canary_before" ]]
[[ ! -e $test_root/symlink-output/source.snapshot.tar ]]

fifo_root=$test_root/fifo-checkout
fifo_scripts=$fifo_root/.agents/skills/jsbay-rsi/scripts
mkdir -p "$fifo_scripts/fixtures/commonjs-cache-retain" "$fifo_root/libs"
cp "$builder" "$fifo_scripts/make-commonjs-task.sh"
cp "$script_dir/fixtures/commonjs-cache-retain/issue.md" "$fifo_scripts/fixtures/commonjs-cache-retain/issue.md"
cp -R "$(cd "$script_dir/../../../.." && pwd -P)/libs/commonjs" "$fifo_root/libs/commonjs"
mkfifo "$fifo_root/libs/commonjs/src/unexpected.pipe"
if bash "$fifo_scripts/make-commonjs-task.sh" --output "$test_root/fifo-output" > "$test_root/fifo.stdout" 2> "$test_root/fifo.stderr"; then
    printf 'source special file unexpectedly accepted\n' >&2
    exit 1
fi
[[ ! -e $test_root/fifo-output/source.snapshot.tar ]]

collision_root=$test_root/collision-checkout
collision_scripts=$collision_root/.agents/skills/jsbay-rsi/scripts
mkdir -p "$collision_scripts/fixtures/commonjs-cache-retain" "$collision_root/libs"
cp "$builder" "$collision_scripts/make-commonjs-task.sh"
cp "$script_dir/fixtures/commonjs-cache-retain/issue.md" "$collision_scripts/fixtures/commonjs-cache-retain/issue.md"
cp -R "$(cd "$script_dir/../../../.." && pwd -P)/libs/commonjs" "$collision_root/libs/commonjs"
printf 'preserve this task input file\n' > "$collision_root/libs/commonjs/src/registry.zig.replacement"
bash "$collision_scripts/make-commonjs-task.sh" --output "$test_root/collision-output" > "$test_root/collision.stdout" 2> "$test_root/collision.stderr"
if [[ ! -f $test_root/collision-output/task/package/src/registry.zig.replacement ]] \
    || [[ $(< "$test_root/collision-output/task/package/src/registry.zig.replacement") != 'preserve this task input file' ]]; then
    printf 'task input file with replacement temporary name was not preserved\n' >&2
    exit 1
fi

printf 'CommonJS retained-reference task fixture tests passed\n'
