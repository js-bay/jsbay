#!/usr/bin/env bash
# Assess a reserved bytecode_cache holdout that evolve.sh never reads.
# Case holdout_dotdot_component strips rejection of exact "." / ".." from
# isSafeComponent. This package is not in the commonjs evolve corpus.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: assess-bytecode-cache-holdout.sh --output DIR

RSI_WORK_ROOT must be an absolute writable directory. DIR must be beneath it and
absent or empty. The reserved fault holdout_dotdot_component is not part of the
evolve.sh training set and does not change a promotion decision.

This is an assessment helper, not a holdout enforcer, sandbox, or proof of
general or autonomous improvement. It never feeds results into evolve.sh.
USAGE
}

fail() { printf 'assess-bytecode-cache-holdout: %s\n' "$1" >&2; return 1; }

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$script_dir/../../../.." && pwd)
package_dir=$root/libs/bytecode_cache

output_arg=
while (( $# > 0 )); do
    case "$1" in
        --output)
            (( $# >= 2 )) || { usage >&2; exit 2; }
            output_arg=$2
            shift 2
            ;;
        --help|-h) usage; exit 0;;
        *) usage >&2; exit 2;;
    esac
done

[[ -n $output_arg && $output_arg == /* ]] || { usage >&2; fail 'output directory must be an absolute path'; }
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || fail 'RSI_WORK_ROOT must name an absolute writable directory'

work_root=$(cd "$RSI_WORK_ROOT" && pwd -P)
output_parent=$(cd "$(dirname "$output_arg")" && pwd -P)
output_name=$(basename "$output_arg")
output_dir=$output_parent/$output_name
case "$output_dir" in "$work_root"/*) ;; *) fail 'output directory must be beneath RSI_WORK_ROOT';; esac
if [[ -e $output_dir ]]; then
    [[ -d $output_dir && -z $(find "$output_dir" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail 'output directory must be absent or empty'
else
    mkdir -m 700 "$output_dir" || fail 'could not create output directory'
fi

command -v zig >/dev/null || fail 'zig is required'
zig_version=$(zig version)

run_dir=$(mktemp -d "$work_root/jsbay-rsi-bc-holdout.XXXXXXXX")
export TMPDIR=$run_dir/tmp ZIG_GLOBAL_CACHE_DIR=$run_dir/zig-global
mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR" "$output_dir/logs"

copy_package() {
    local dest=$1
    mkdir -p "$dest/src"
    cp -a "$package_dir/build.zig" "$package_dir/build.zig.zon" "$dest/"
    [[ -f $package_dir/LICENSE ]] && cp -a "$package_dir/LICENSE" "$dest/"
    [[ -f $package_dir/readme.md ]] && cp -a "$package_dir/readme.md" "$dest/"
    cp -a "$package_dir/src/root.zig" "$package_dir/src/tests.zig" "$dest/src/"
}

apply_dotdot_mutation() {
    local dest=$1
    local needlef=$run_dir/holdout-needle.txt
    cat >"$needlef" <<'NEEDLE'
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
NEEDLE
    node "$script_dir/edit-text.mjs" remove-first "$dest/src/root.zig" "$needlef" holdout_dotdot_component
}

source_sha256=$( (cd "$package_dir" && find . -type f ! -path './.zig-cache/*' ! -path './zig-cache/*' | sort | xargs sha256sum) | sha256sum | awk '{print $1}' )

clean_dir=$run_dir/clean
copy_package "$clean_dir"
clean_log=$output_dir/logs/clean.log
set +e
(cd "$clean_dir" && zig build test --cache-dir "$run_dir/clean-cache" --summary all) >"$clean_log" 2>&1
clean_exit=$?
set -e

mut_dir=$run_dir/mutated
copy_package "$mut_dir"
mutation_applied=true
mutation_error=
if ! apply_dotdot_mutation "$mut_dir" 2>"$output_dir/logs/mutation.err"; then
    mutation_applied=false
    mutation_error=$(tr '\n' ' ' < "$output_dir/logs/mutation.err")
fi
mut_log=$output_dir/logs/holdout_dotdot_component.log
mut_exit=0
if [[ $mutation_applied == true ]]; then
    set +e
    (cd "$mut_dir" && zig build test --cache-dir "$run_dir/mut-cache" --summary all) >"$mut_log" 2>&1
    mut_exit=$?
    set -e
fi

scored_as=inconclusive
if [[ $mutation_applied != true ]]; then
    scored_as=inconclusive
elif [[ $mut_exit -eq 0 ]]; then
    scored_as=missed
elif grep -E 'unsafe artifact components have no path|isSafeComponent' "$mut_log" >/dev/null; then
    scored_as=detected
else
    scored_as=inconclusive
fi

export SOURCE_SHA256="$source_sha256"
export ZIG_VERSION="$zig_version"
export CLEAN_EXIT="$clean_exit"
export MUTATION_APPLIED="$mutation_applied"
export MUT_EXIT="$mut_exit"
export SCORED_AS="$scored_as"
export MUTATION_ERROR="$mutation_error"
export REPORT_PATH="$output_dir/report.json"
node <<'JS'
const fs = require('fs');
const mutationApplied = process.env.MUTATION_APPLIED === 'true';
const mutExit = mutationApplied ? Number(process.env.MUT_EXIT) : null;
const mutationError = process.env.MUTATION_ERROR || null;
const report = {
    assessment: 'reserved_bytecode_cache_holdout',
    package: 'libs/bytecode_cache',
    source_sha256: process.env.SOURCE_SHA256,
    zig_version: process.env.ZIG_VERSION,
    used_for_promotion: false,
    observational_only: true,
    feeds_into_selection: false,
    visible_to_commonjs_evolve: false,
    note: 'Holdout results are observational and must not be used to change an evolve.sh promotion decision. Exact "." / ".." are reserved path components; current artifactPath hyphen-joins them into a filename and does not emit cache/../.',
    clean_exit: Number(process.env.CLEAN_EXIT),
    cases: [
        {
            case: 'holdout_dotdot_component',
            mutation_applied: mutationApplied,
            mutated_exit: mutExit,
            scored_as: process.env.SCORED_AS,
            clean_log: 'logs/clean.log',
            mutated_log: 'logs/holdout_dotdot_component.log',
            mutation_error: mutationError,
        },
    ],
};
fs.writeFileSync(process.env.REPORT_PATH, JSON.stringify(report, null, 2) + '\n');
JS

printf 'assess-bytecode-cache-holdout: clean_exit=%s case=holdout_dotdot_component scored_as=%s mutation_applied=%s mutated_exit=%s output=%s\n' \
    "$clean_exit" "$scored_as" "$mutation_applied" "$mut_exit" "$output_dir"

if [[ $clean_exit -ne 0 ]]; then
    fail "clean package tests failed; see $clean_log"
fi
if [[ $scored_as == inconclusive ]]; then
    fail "holdout scoring was inconclusive; see $output_dir"
fi
# observational: exit 0 even when the reserved fault is detected
exit 0
