#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=.agents/skills/jsbay-rsi/scripts/evolve.sh
source "$(dirname "$0")/evolve.sh"
[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-test.XXXXXX")
keep_tmp=false
trap '[[ $keep_tmp == true ]] || rm -rf "$tmp"' EXIT
printf 'All 14 tests passed.\n' > "$tmp/pass"
printf '13 passed; 0 skipped; 1 failed.\n' > "$tmp/fail"
printf 'compile error\n' > "$tmp/error"
printf '0 passed; 0 skipped; 0 failed.\n' > "$tmp/empty"
printf 'All 0 tests passed.\nAll 14 tests passed.\n' > "$tmp/zero-and-pass"
printf 'All 14 tests passed.\n13 passed; 0 skipped; 1 failed.\n' > "$tmp/conflict-pass-fail"
printf 'All 14 tests passed.\nAll 13 tests passed.\n' > "$tmp/conflict-pass-pass"
[[ $(classify 0 "$tmp/pass" true) == missed ]]
[[ $(classify 1 "$tmp/fail" true) == detected ]]
[[ $(classify 0 "$tmp/conflict-pass-fail" true) == invalid ]]
[[ $(classify 1 "$tmp/conflict-pass-fail" true) == invalid ]]
[[ $(classify 0 "$tmp/conflict-pass-pass" true) == invalid ]]
if [[ $(classify 125 "$tmp/fail" true) != invalid ]]; then
    printf 'snapshot-change exit status was classified as a detected test failure\n' >&2
    exit 1
fi
[[ $(classify 1 "$tmp/error" true) == invalid ]]
[[ $(classify 0 "$tmp/empty" true) == invalid ]]
[[ $(classify 0 "$tmp/zero-and-pass" true) == invalid ]]
[[ $(classify 1 "$tmp/fail" false) == invalid ]]
printf '%s\n' '1/14 registry.test.example...expected 0, found 1' 'FAIL (TestExpectedEqual)' 'error: the following test command terminated with signal ABRT:' > "$tmp/abrt"
[[ $(classify 1 "$tmp/abrt" true) == crashed ]]
[[ $(classify 1 "$tmp/abrt" false) == invalid ]]
# A classifiable failure summary still wins over a later crash line.
printf '%s\n' '13 passed; 0 skipped; 1 failed.' 'error: the following test command terminated with signal ABRT:' > "$tmp/fail-then-abrt"
[[ $(classify 1 "$tmp/fail-then-abrt" true) == detected ]]
[[ $(choose true missed true crashed) == inconclusive ]]
[[ $(choose true crashed true detected) == inconclusive ]]
[[ $(select_cases missed crashed) == inconclusive ]]
[[ $(select_cases crashed missed) == inconclusive ]]
[[ $(choose true missed true detected) == candidate ]]
[[ $(choose true missed false invalid) == baseline ]]
[[ $(choose true invalid true detected) == inconclusive ]]
[[ $(next_strategy smoke) == loader ]]
[[ $(next_strategy loader) == full ]]
[[ $(next_strategy full) == full ]]
valid_proposal '{"parent":"smoke","candidate":"loader"}' smoke
if valid_proposal '{"parent":"full","candidate":"loader"}' smoke; then exit 1; fi
if valid_proposal '{"parent":"smoke","candidate":"loader;exit"}' smoke; then exit 1; fi
if valid_proposal '{"parent":"smoke","candidate":"loader","command":"rm"}' smoke; then exit 1; fi
[[ $(select_cases missed detected detected missed) == baseline ]]
[[ $(select_cases missed detected detected detected) == candidate ]]
[[ $(select_cases invalid detected detected detected) == inconclusive ]]
[[ $(select_cases detected missed invalid detected) == inconclusive ]]
hash=$(printf '%064d' 0)
jq -n --arg hash "$hash" '{parent:"loader",candidate:"full",clean:{parent:true,candidate:true},cases:[{case:"train_root",parent:"detected",candidate:"detected"},{case:"train_registry",parent:"missed",candidate:"detected"},{case:"train_bare",parent:"detected",candidate:"detected"}],source_sha256:$hash,selection:"candidate",next_parent:"full"}' > "$tmp/previous.json"
valid_previous "$(cat "$tmp/previous.json")" "$hash"
if valid_previous '{"selection":"candidate","candidate":"full","parent":"loader","next_parent":"full","source_sha256":"abc"}' abc; then printf 'minimal resume report was accepted\n' >&2; exit 1; fi
if valid_previous "$(jq -c '.cases |= map(select(.case != "train_bare"))' "$tmp/previous.json")" "$hash"; then printf 'incomplete resume report was accepted\n' >&2; exit 1; fi
if valid_previous "$(jq -c '.selection = "baseline" | .next_parent = "loader"' "$tmp/previous.json")" "$hash"; then printf 'inconsistent resume decision was accepted\n' >&2; exit 1; fi
if valid_previous "$(cat "$tmp/previous.json")$(cat "$tmp/previous.json")" "$hash"; then printf 'multi-value resume report was accepted\n' >&2; exit 1; fi
if valid_previous "$(cat "$tmp/previous.json")" "$(printf '%064d' 1)"; then printf 'stale resume report was accepted\n' >&2; exit 1; fi

mkdir -p "$tmp/other" "$tmp/work"
cp "$(dirname "$0")/evolve.sh" "$tmp/other/evolve.sh"
hash_from_current=$(source_hash "$tmp/work")
hash_from_copy=$(bash -c 'source "$1"; source_hash "$2"' _ "$tmp/other/evolve.sh" "$tmp/work")
[[ $hash_from_current == "$hash_from_copy" ]]

mkdir -p "$tmp/symlink-package"
printf 'external target\n' > "$tmp/symlink-target"
ln -s "$tmp/symlink-target" "$tmp/symlink-package/linked.zig"
if source_hash "$tmp/symlink-package" > /dev/null 2>&1; then
    printf 'source hash accepted a symlink to an external target\n' >&2
    exit 1
fi
printf 'changed external target\n' > "$tmp/symlink-target"
if source_hash "$tmp/symlink-package" > /dev/null 2>&1; then
    printf 'source hash accepted a changed symlink target\n' >&2
    exit 1
fi
rm "$tmp/symlink-package/linked.zig"
mkfifo "$tmp/symlink-package/pipe.zig"
if source_hash "$tmp/symlink-package" > /dev/null 2>&1; then
    printf 'source hash accepted a special file\n' >&2
    exit 1
fi

mkdir -p "$tmp/bin"
cat > "$tmp/bin/zig" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
strategy=full
for ((index=1; index < $#; index++)); do
    if [[ ${!index} == --test-filter ]]; then
        next=$((index + 1))
        case ${!next} in
            'public package') strategy=smoke;;
            'cjs loader') strategy=loader;;
        esac
    fi
done
if [[ $1 != test ]]; then printf '0.15.1\n'; exit 0; fi
root_error=0
registry_error=0
bare_error=0
grep -Fq 'if (i == 1) return path[0..1];' src/loader.zig || root_error=1
grep -Fq 'return "";' src/loader.zig && bare_error=1
grep -Fq 'error.Compile => error.CallFailed,' src/registry.zig && registry_error=1
detected=0
if [[ $strategy == smoke ]]; then
    # Explicit model: public-package dirnameOf("\\a.js") detects the root-separator mutation.
    if (( root_error )); then detected=1; fi
elif [[ $strategy == loader ]]; then
    if (( root_error || bare_error )); then detected=1; fi
else
    # full runs the entire package suite, including loader tests.
    if (( root_error || registry_error || bare_error )); then detected=1; fi
fi
if (( detected )); then printf '13 passed; 0 skipped; 1 failed.\n'; exit 1; else printf 'All 14 tests passed.\n'; fi
EOF
chmod +x "$tmp/bin/zig"
if ! PATH="$tmp/bin:$PATH" RSI_WORK_ROOT="$tmp/work" bash "$(dirname "$0")/evolve.sh" > "$tmp/lineage.json"; then
    keep_tmp=true
    cat "$tmp/work"/jsbay-rsi-run.*/evidence/lineage.json >&2
    exit 1
fi
sed -n '/^\[/,$p' "$tmp/lineage.json" > "$tmp/lineage-array.json"
jq -e 'length == 2 and (.[0].cases | map(.case) == ["train_root", "train_registry", "train_bare"]) and (.[1].cases | map(.case) == ["train_root", "train_registry", "train_bare"]) and (map(.source_sha256) | unique | length == 1) and .[0].promoted == true and .[1].promoted == true and .[1].parent == "loader" and .[1].candidate == "full"' "$tmp/lineage-array.json" > /dev/null
printf '{"parent":"loader","candidate":"full"}\n' > "$tmp/proposal.json"
if ! PATH="$tmp/bin:$PATH" RSI_WORK_ROOT="$tmp/work" bash "$(dirname "$0")/evolve.sh" --step loader "$tmp/proposal.json" > "$tmp/step.log"; then
    keep_tmp=true
    cat "$tmp/step.log" >&2
    exit 1
fi
step_report=$(rg -l '"source_sha256"' "$tmp/work"/jsbay-rsi-step.*/evidence/report.json)
jq -e '.selection == "candidate" and .next_parent == "full" and (.cases | length == 3)' "$step_report" > /dev/null
printf '{"parent":"full","candidate":"smoke"}\n' > "$tmp/resume-proposal.json"
if ! PATH="$tmp/bin:$PATH" RSI_WORK_ROOT="$tmp/work" bash "$(dirname "$0")/evolve.sh" --resume "$step_report" "$tmp/resume-proposal.json" > "$tmp/resume.log"; then
    keep_tmp=true
    cat "$tmp/resume.log" >&2
    exit 1
fi
rg -q '"selection": "baseline"' "$tmp/resume.log"

race_root=$tmp/race-root
race_scripts=$race_root/.agents/skills/jsbay-rsi/scripts
race_package=$race_root/libs/commonjs
mkdir -p "$race_scripts" "$race_package/src" "$tmp/race-work"
cp "$(dirname "$0")/evolve.sh" "$race_scripts/evolve.sh"
printf 'build\n' > "$race_package/build.zig"
printf 'build metadata\n' > "$race_package/build.zig.zon"
printf 'if (i == 1) return path[0..1];\n    return ".";\n' > "$race_package/src/loader.zig"
printf 'error.Compile => error.CompileFailed,\n' > "$race_package/src/registry.zig"
printf 'test root\n' > "$race_package/src/tests.zig"
printf '{"parent":"loader","candidate":"full"}\n' > "$tmp/race-proposal.json"
printf '{"parent":"full","candidate":"loader"}\n' > "$tmp/race-resume-proposal.json"
PATH="$tmp/bin:$PATH" RACE_MODE=true RSI_WORK_ROOT="$tmp/race-work" bash "$race_scripts/evolve.sh" --step loader "$tmp/race-proposal.json" > "$tmp/race-step.log"
race_previous=$(rg -l '"selection": "candidate"' "$tmp/race-work"/jsbay-rsi-step.*/evidence/report.json || true)
if [[ -z $race_previous ]]; then
    keep_tmp=true
    cat "$tmp"/race-work/jsbay-rsi-step.*/evidence/report.json >&2
    exit 1
fi
old_race_hash=$(jq -r '.source_sha256' "$race_previous")
printf 'mutate\n' > "$tmp/race-marker"
touch "$tmp/test.log" "$tmp/race-version-count"
mkdir -p "$tmp/race-bin"
cat > "$tmp/race-bin/zig" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == version ]]; then
    count=$(($(cat "$RACE_VERSION_COUNT") + 1))
    printf '%s\n' "$count" > "$RACE_VERSION_COUNT"
    if [[ $count == 2 && -f ${RACE_MARKER:-} ]]; then
        sed 's/error.Compile => error.CompileFailed,/error.Compile => error.CompileAborted,/' "$RACE_REGISTRY" > "$RACE_REGISTRY.next"
        mv "$RACE_REGISTRY.next" "$RACE_REGISTRY"
        rm "$RACE_MARKER"
    fi
fi
if [[ $1 == test ]]; then printf 'test\n' >> "$RACE_TEST_LOG"; fi
exec "$RACE_BASE_ZIG" "$@"
EOF
chmod +x "$tmp/race-bin/zig"
test_count_before=$(wc -l < "$tmp/test.log" | tr -d '[:space:]')
if PATH="$tmp/race-bin:$tmp/bin:$PATH" RACE_MARKER="$tmp/race-marker" RACE_VERSION_COUNT="$tmp/race-version-count" RACE_REGISTRY="$race_package/src/registry.zig" RACE_TEST_LOG="$tmp/test.log" RACE_BASE_ZIG="$tmp/bin/zig" RSI_WORK_ROOT="$tmp/race-work" bash "$race_scripts/evolve.sh" --resume "$race_previous" "$tmp/race-resume-proposal.json" > "$tmp/race-resume.log" 2>&1; then
    printf 'resume accepted a source change between its initial check and snapshot creation\n' >&2
    exit 1
fi
race_report=
for report in "$tmp"/race-work/jsbay-rsi-step.*/evidence/report.json; do
    if [[ $(jq -r '.selection' "$report") == inconclusive ]]; then race_report=$report; fi
done
if [[ -z $race_report ]]; then
    keep_tmp=true
    cat "$tmp/race-resume.log" >&2
    cat "$tmp/race-version-count" >&2
    exit 1
fi
jq -e --arg old_hash "$old_race_hash" '.selection == "inconclusive" and .source_sha256 != $old_hash and (.clean | keys == ["candidate", "parent"] and .parent == false and .candidate == false)' "$race_report" > /dev/null
[[ $(wc -l < "$tmp/test.log" | tr -d '[:space:]') == "$test_count_before" ]]
printf 'evaluator tests passed\n'
