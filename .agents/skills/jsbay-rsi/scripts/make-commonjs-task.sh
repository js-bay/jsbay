#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: make-commonjs-task.sh --output DIR

RSI_WORK_ROOT must be an absolute writable directory on the locally approved temporary volume. DIR must be beneath RSI_WORK_ROOT and absent or empty. The command freezes libs/commonjs without local build caches, creates a task package with one seeded module-reference leak, and verifies pristine and faulty snapshots with the same focused Zig test. Only task/issue.md and task/package/ belong in the development task input; oracle/ contains assessment evidence and is not part of the task prompt. This is a development fixture, not an independent holdout or a security boundary.
USAGE
}

fail() {
    printf 'make-commonjs-task: %s\n' "$1" >&2
    return 1
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd "$script_dir/../../../.." && pwd -P)
package_dir=$root/libs/commonjs
issue_fixture=$script_dir/fixtures/commonjs-cache-retain/issue.md
output_arg=

validate_source_tree() {
    local directory=$1 unsafe_entry
    unsafe_entry=$(find "$directory" -mindepth 1 \( -path "$directory/.zig-cache" -o -path "$directory/zig-out" \) -prune -o \( ! -type f -a ! -type d \) -print -quit)
    [[ -z $unsafe_entry ]]
}

while (( $# > 0 )); do
    case "$1" in
        --output)
            (( $# >= 2 )) || { usage >&2; exit 2; }
            output_arg=$2
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
done

[[ -n $output_arg ]] || { usage >&2; fail 'output directory is required'; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must name an absolute writable directory'
[[ $output_arg == /* ]] || fail 'output directory must be an absolute path'
[[ -f $issue_fixture && -r $issue_fixture ]] || fail 'issue fixture is missing or unreadable'
for required_file in "$package_dir/build.zig" "$package_dir/build.zig.zon" "$package_dir/src/registry.zig" "$package_dir/src/tests.zig"; do
    [[ -f $required_file && -r $required_file ]] || fail "required source file is missing: $(basename "$required_file")"
done
validate_source_tree "$package_dir" || fail 'CommonJS source must contain only regular files and directories'

work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
output_parent_arg=$(dirname "$output_arg")
output_name=$(basename "$output_arg")
[[ $output_name != . && $output_name != .. && -n $output_name ]] || fail 'invalid output directory name'
[[ -d $output_parent_arg ]] || fail 'output parent directory must already exist'
output_parent=$(cd "$output_parent_arg" && pwd -P)
output_dir=$output_parent/$output_name
case "$output_dir" in
    "$work_root"/*) ;;
    *) fail 'output directory must be beneath RSI_WORK_ROOT' ;;
esac
[[ ! -L $output_dir ]] || fail 'output directory must not be a symlink'
if [[ -e $output_dir ]]; then
    [[ -d $output_dir ]] || fail 'output path exists and is not a directory'
    [[ -z $(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail 'output directory already contains files'
else
    mkdir -m 700 "$output_dir" || fail 'could not create output directory'
fi

mkdir -p "$output_dir/task" "$output_dir/oracle"
run_dir=$(mktemp -d "$work_root/commonjs-task-run.XXXXXXXX")
trap 'rm -rf "$run_dir"' EXIT
export TMPDIR=$run_dir/tmp ZIG_GLOBAL_CACHE_DIR=$run_dir/zig-global
mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR"

source_tree_hash() {
    local directory=$1
    (
        cd "$directory"
        find . -type f ! -path './.zig-cache/*' ! -path './zig-out/*' -print | LC_ALL=C sort | while IFS= read -r file; do
            printf '%s ' "$file"
            shasum -a 256 "$file"
        done
    ) | shasum -a 256 | awk '{print $1}'
}

source_hash_before=$(source_tree_hash "$package_dir")
tar -cf "$output_dir/source.snapshot.tar" --exclude='./.zig-cache' --exclude='./zig-out' -C "$package_dir" .
source_hash_after=$(source_tree_hash "$package_dir")
[[ $source_hash_before == "$source_hash_after" ]] || fail 'CommonJS source changed while the snapshot was created'
source_snapshot_sha256=$(shasum -a 256 "$output_dir/source.snapshot.tar" | awk '{print $1}')

mkdir -p "$run_dir/pristine" "$run_dir/faulty" "$run_dir/task" "$output_dir/task/package"
tar -xf "$output_dir/source.snapshot.tar" -C "$run_dir/pristine"
tar -xf "$output_dir/source.snapshot.tar" -C "$run_dir/faulty"
tar -xf "$output_dir/source.snapshot.tar" -C "$run_dir/task"
validate_source_tree "$run_dir/pristine" || fail 'pristine snapshot contains a symlink or special file'
validate_source_tree "$run_dir/faulty" || fail 'fault snapshot contains a symlink or special file'
validate_source_tree "$run_dir/task" || fail 'task snapshot contains a symlink or special file'
chmod -R u+w "$run_dir/pristine" "$run_dir/faulty" "$run_dir/task"

faulty_registry=$run_dir/faulty/src/registry.zig
task_registry=$run_dir/task/src/registry.zig
anchor='            Ops.release(ctx, entry_ptr.exports);'
[[ $(grep -Fc "$anchor" "$faulty_registry") == 1 ]] || fail 'fault anchor is not unique in the frozen source'
sed 's@            Ops.release(ctx, entry_ptr.exports);@            _ = entry_ptr.exports;@' "$faulty_registry" > "$run_dir/registry.mutated.zig"
mv "$run_dir/registry.mutated.zig" "$faulty_registry"
sed 's@            Ops.release(ctx, entry_ptr.exports);@            _ = entry_ptr.exports;@' "$task_registry" > "$run_dir/task-registry.replacement.zig"
mv "$run_dir/task-registry.replacement.zig" "$task_registry"
cp "$issue_fixture" "$output_dir/task/issue.md"
cp -R "$run_dir/task/." "$output_dir/task/package/"

tree_diff_status=0
diff -qr "$run_dir/pristine" "$run_dir/faulty" > "$output_dir/oracle/fault.diff" || tree_diff_status=$?
[[ $tree_diff_status == 1 ]] || fail 'fault mutation did not produce exactly one source difference'
[[ $(wc -l < "$output_dir/oracle/fault.diff" | tr -d '[:space:]') == 1 ]] || fail 'fault mutation changed more than one file'
grep -Fq '/src/registry.zig and ' "$output_dir/oracle/fault.diff" || fail 'fault mutation changed an unexpected file'
patch_status=0
diff -u -L a/src/registry.zig -L b/src/registry.zig \
    "$run_dir/pristine/src/registry.zig" "$run_dir/faulty/src/registry.zig" > "$output_dir/oracle/fault.patch" || patch_status=$?
[[ $patch_status == 1 ]] || fail 'could not produce the single-file fault patch'

test_filter='cjs registry: hits retain a typed value and failed execution rolls back the placeholder'
run_test() {
    local tree=$1 label=$2 status=0
    if (cd "$tree" && zig test src/tests.zig --cache-dir "$run_dir/cache-$label" --global-cache-dir "$run_dir/zig-global" --test-filter "$test_filter") \
        > "$output_dir/oracle/$label.log" 2>&1; then
        status=0
    else
        status=$?
    fi
    printf '%s\n' "$status" > "$output_dir/oracle/$label.exit"
}

run_test "$run_dir/pristine" pristine
run_test "$run_dir/faulty" faulty
zig_version=$(zig version)
pristine_exit=$(cat "$output_dir/oracle/pristine.exit")
faulty_exit=$(cat "$output_dir/oracle/faulty.exit")
read_counts() {
    local log_file=$1 summary count_text summary_count
    summary_count=$(awk '/^All [0-9]+ tests passed\.$/ || /^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.$/ { count++; line = $0 } END { if (count == 1) print line; else if (count > 1) print "multiple" }' "$log_file")
    [[ $summary_count != multiple ]] || { printf 'unknown unknown unknown\n'; return; }
    summary=$summary_count
    case "$summary" in
        All\ *\ tests\ passed.)
            count_text=${summary#All }
            count_text=${count_text% tests passed.}
            printf '%s 0 0\n' "$count_text"
            ;;
        *passed\;*skipped\;*failed.)
            printf '%s\n' "$summary" | sed -E 's/^([0-9]+) passed; ([0-9]+) skipped; ([0-9]+) failed\.$/\1 \2 \3/'
            ;;
        *)
            printf 'unknown unknown unknown\n'
            ;;
    esac
}
read -r pristine_passed pristine_skipped pristine_failed < <(read_counts "$output_dir/oracle/pristine.log")
read -r faulty_passed faulty_skipped faulty_failed < <(read_counts "$output_dir/oracle/faulty.log")
pristine_executed=unknown
faulty_executed=unknown
if [[ $pristine_passed =~ ^[0-9]+$ && $pristine_failed =~ ^[0-9]+$ ]]; then
    pristine_executed=$((pristine_passed + pristine_failed))
fi
if [[ $faulty_passed =~ ^[0-9]+$ && $faulty_failed =~ ^[0-9]+$ ]]; then
    faulty_executed=$((faulty_passed + faulty_failed))
fi
pristine_valid=false
faulty_detected=false
if [[ $pristine_exit == 0 && $pristine_executed == 1 && $pristine_passed == 1 && $pristine_skipped == 0 && $pristine_failed == 0 ]]; then
    pristine_valid=true
fi
if [[ $faulty_exit != 0 && $faulty_executed == 1 && $faulty_passed == 0 && $faulty_skipped == 0 && $faulty_failed == 1 ]] \
    && grep -Fq 'expected 0, found 1' "$output_dir/oracle/faulty.log"; then
    faulty_detected=true
fi

issue_sha256=$(shasum -a 256 "$output_dir/task/issue.md" | awk '{print $1}')
task_source_sha256=$(source_tree_hash "$output_dir/task/package")
fault_patch_sha256=$(shasum -a 256 "$output_dir/oracle/fault.patch" | awk '{print $1}')
if [[ $pristine_exit == 0 && $pristine_valid == true && $faulty_detected == true ]]; then
    oracle_status=valid
    faulty_classification=behavior_failure
elif [[ $pristine_valid == true && $faulty_exit == 0 && $faulty_executed == 1 && $faulty_passed == 1 && $faulty_skipped == 0 && $faulty_failed == 0 ]]; then
    oracle_status=invalid
    faulty_classification=not_detected
else
    oracle_status=inconclusive
    faulty_classification=inconclusive
fi
jq -n \
    --arg status "$oracle_status" \
    --arg source_hash "$source_snapshot_sha256" \
    --arg task_hash "$task_source_sha256" \
    --arg issue_hash "$issue_sha256" \
    --arg patch_hash "$fault_patch_sha256" \
    --arg zig_version "$zig_version" \
    --arg filter "$test_filter" \
    --arg faulty_classification "$faulty_classification" \
    --argjson pristine_exit "$pristine_exit" \
    --argjson faulty_exit "$faulty_exit" \
    --arg pristine_executed "$pristine_executed" \
    --arg pristine_passed "$pristine_passed" \
    --arg pristine_skipped "$pristine_skipped" \
    --arg pristine_failed "$pristine_failed" \
    --arg faulty_executed "$faulty_executed" \
    --arg faulty_passed "$faulty_passed" \
    --arg faulty_skipped "$faulty_skipped" \
    --arg faulty_failed "$faulty_failed" \
    '{oracle_status:$status,source_snapshot_sha256:$source_hash,task_source_sha256:$task_hash,issue_sha256:$issue_hash,fault_patch_sha256:$patch_hash,zig_version:$zig_version,test_filter:$filter,pristine:{exit_code:$pristine_exit,executed:(if $pristine_executed == "unknown" then null else ($pristine_executed|tonumber) end),passed:(if $pristine_passed == "unknown" then null else ($pristine_passed|tonumber) end),skipped:(if $pristine_skipped == "unknown" then null else ($pristine_skipped|tonumber) end),failed:(if $pristine_failed == "unknown" then null else ($pristine_failed|tonumber) end)},faulty:{exit_code:$faulty_exit,executed:(if $faulty_executed == "unknown" then null else ($faulty_executed|tonumber) end),passed:(if $faulty_passed == "unknown" then null else ($faulty_passed|tonumber) end),skipped:(if $faulty_skipped == "unknown" then null else ($faulty_skipped|tonumber) end),failed:(if $faulty_failed == "unknown" then null else ($faulty_failed|tonumber) end),classification:$faulty_classification}}' \
    > "$output_dir/manifest.json"

cat > "$output_dir/oracle/commands.txt" <<COMMANDS
Zig version: $zig_version
Frozen source archive: source.snapshot.tar
Single-file fault patch: oracle/fault.patch
The pristine test command, run from an extracted archive directory:
zig test src/tests.zig --cache-dir <cache-dir> --global-cache-dir <global-cache-dir> --test-filter '$test_filter'
To reproduce the faulty version, extract the same archive, apply oracle/fault.patch with patch -p1, then run the identical command.
Set TMPDIR and both Zig cache directories to task-owned paths under RSI_WORK_ROOT before running.
COMMANDS

printf 'Task package: %s/task\nOracle evidence: %s/oracle\nManifest: %s/manifest.json\n' "$output_dir" "$output_dir" "$output_dir"
[[ $oracle_status == valid ]] || fail "oracle did not prove one runtime regression; see $output_dir/oracle"
