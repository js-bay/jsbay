#!/usr/bin/env bash
set -euo pipefail

log_has_crash() {
    # Zig reports ABRT/kills this way even when the process exit code is 1.
    grep -Eq 'the following test command terminated with signal' "$1"
}
classify() {
    local code=$1 log=$2 clean=$3 summary_count pass_count fail_count
    if [[ $clean != true ]]; then printf 'invalid\n'; return; fi
    read -r summary_count pass_count fail_count < <(awk '
        /^All [0-9]+ tests passed\.$/ { summaries++; if ($2 > 0) passed++ }
        /^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.$/ {
            summaries++
            if ($0 ~ /^[0-9]+ passed; 0 skipped; [1-9][0-9]* failed\.$/) failed++
        }
        END { printf "%d %d %d\n", summaries, passed, failed }
    ' "$log")
    if [[ $summary_count == 1 && $code == 0 && $pass_count == 1 && $fail_count == 0 ]]; then printf 'missed\n'
    elif [[ $summary_count == 1 && $code == 1 && $pass_count == 0 && $fail_count == 1 ]]; then printf 'detected\n'
    elif log_has_crash "$log"; then printf 'crashed\n'
    else printf 'invalid\n'; fi
}
next_strategy() {
    case "$1" in smoke) printf 'loader\n';; loader|full) printf 'full\n';; *) return 1;; esac
}
choose() {
    local baseline_clean=$1 baseline=$2 candidate_clean=$3 candidate=$4
    if [[ $baseline_clean != true || $baseline == invalid || $baseline == crashed ]]; then printf 'inconclusive\n'; return; fi
    if [[ $candidate_clean != true ]]; then printf 'baseline\n'; return; fi
    if [[ $candidate == invalid || $candidate == crashed ]]; then printf 'inconclusive\n'; return; fi
    if [[ $baseline == missed && $candidate == detected ]]; then printf 'candidate\n'; else printf 'baseline\n'; fi
}
valid_proposal() {
    local proposal=$1 parent=$2
    jq -e --arg parent "$parent" 'type == "object" and (keys == ["candidate", "parent"]) and (.parent == $parent) and (.candidate | IN("smoke", "loader", "full")) and (.candidate != .parent)' <<< "$proposal" > /dev/null 2>&1
}
valid_previous() {
    local report=$1 source_sha256=$2
    jq -e -s --arg hash "$source_sha256" '
        def valid_result: IN("missed", "detected");
        length == 1 and (.[0] as $report |
            ($report | type == "object" and (keys == ["candidate", "cases", "clean", "next_parent", "parent", "selection", "source_sha256"])) and
            ($report.parent | IN("smoke", "loader", "full")) and
            ($report.candidate | IN("smoke", "loader", "full")) and
            ($report.parent != $report.candidate) and
            ($report.source_sha256 == $hash and ($report.source_sha256 | test("^[0-9a-f]{64}$"))) and
            ($report.clean | type == "object" and (keys == ["candidate", "parent"]) and .parent == true and .candidate == true) and
            ($report.cases | type == "array" and length == 3 and all(.[ ];
                type == "object" and (keys == ["candidate", "case", "parent"]) and
                (.case | type == "string" and IN("train_root", "train_registry", "train_bare")) and
                (.parent | valid_result) and (.candidate | valid_result)
            )) and
            ([$report.cases[].case] | sort == ["train_bare", "train_registry", "train_root"]) and
            ($report.selection | IN("baseline", "candidate")) and
            (($report.cases | any(.[]; .parent == "detected" and .candidate == "missed")) as $regression |
                ($report.cases | any(.[]; .parent == "missed" and .candidate == "detected")) as $improvement |
                (if $regression then "baseline" elif $improvement then "candidate" else "baseline" end) as $selection |
                $report.selection == $selection and
                $report.next_parent == (if $selection == "candidate" then $report.candidate else $report.parent end)
            )
        )
    ' <<< "$report" > /dev/null 2>&1
}
validate_source_tree() {
    local directory=$1 unsafe_entry
    [[ -d $directory && ! -L $directory ]] || { printf 'Source tree root must be a real directory\n' >&2; return 1; }
    unsafe_entry=$(find "$directory" -mindepth 1 \( -path "$directory/.zig-cache" \) -prune -o \( ! -type f -a ! -type d \) -print -quit) || return 1
    [[ -z $unsafe_entry ]] || { printf 'Source tree contains a symlink or special file\n' >&2; return 1; }
}
source_hash() {
    local package=$1 script_dir evaluator_hash zig_version
    validate_source_tree "$package" || return 1
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    evaluator_hash=$(shasum -a 256 "$script_dir/evolve.sh" | awk '{print $1}')
    zig_version=$(zig version)
    {
        (cd "$package" && find . -type f ! -path './.zig-cache/*' -print | LC_ALL=C sort | while IFS= read -r file; do printf '%s ' "$file"; shasum -a 256 "$file" | awk '{print $1}'; done)
        printf 'evaluator_sha256 %s\n' "$evaluator_hash"
        printf 'zig_version %s\n' "$zig_version"
    } | shasum -a 256 | awk '{print $1}'
}
create_snapshot() {
    local source=$1 destination=$2 before captured after
    before=$(source_hash "$source")
    mkdir -p "$(dirname "$destination")"
    cp -R "$source" "$destination"
    rm -rf "$destination/.zig-cache"
    captured=$(source_hash "$destination")
    after=$(source_hash "$source")
    if [[ $before != "$captured" ]] || [[ $before != "$after" ]]; then
        printf 'Source changed while creating the evaluation snapshot\n' >&2
        return 1
    fi
    snapshot_sha256=$captured
}
select_cases() {
    local old new improved=false regression=false invalid=false
    while (( $# > 0 )); do
        old=$1; new=$2; shift 2
        [[ $old != invalid && $new != invalid && $old != crashed && $new != crashed ]] || invalid=true
        [[ $old != detected || $new != missed ]] || regression=true
        [[ $old == missed && $new == detected ]] && improved=true
    done
    if [[ $invalid == true ]]; then printf 'inconclusive\n'
    elif [[ $regression == true ]]; then printf 'baseline\n'
    elif [[ $improved == true ]]; then printf 'candidate\n'
    else printf 'baseline\n'; fi
}

run_case() {
    local case_name=$1 strategy=$2 label=$3 temp_dir copy_dir log_file status file anchor expression
    temp_dir=$(mktemp -d "$TMPDIR/case.XXXXXXXX")
    copy_dir=$temp_dir/commonjs
    cp -R "$snapshot_dir" "$copy_dir"
    chmod -R u+w "$copy_dir"
    validate_source_tree "$copy_dir" || return 1
    if [[ $case_name != clean ]]; then
        file=$copy_dir/src/loader.zig
        case "$case_name" in
            train_root) anchor='if (i == 1) return path[0..1];'; expression='s@if (i == 1) return path\[0\.\.1\];@if (i == 1) return ".";@' ;;
            train_bare) anchor='    return ".";'; expression='s@    return "\.";@    return "";@' ;;
            train_registry) file=$copy_dir/src/registry.zig; anchor='error.Compile => error.CompileFailed,'; expression='s@error\.Compile => error\.CompileFailed,@error.Compile => error.CallFailed,@' ;;
            *) return 1 ;;
        esac
        [[ $(grep -Fc "$anchor" "$file") == 1 ]] || { printf 'Mutation anchor is not unique\n' >&2; return 1; }
        sed "$expression" "$file" > "$temp_dir/mutated.zig"
        mv "$temp_dir/mutated.zig" "$file"
    fi
    log_file=$run_dir/$label-$case_name-$strategy.log
    local -a args=(test src/tests.zig --cache-dir "$temp_dir/zig-cache")
    case "$strategy" in
        smoke) args+=(--test-filter 'public package');;
        loader) args+=(--test-filter 'cjs loader');;
        full) ;;
        *) return 1;;
    esac
    local snapshot_before snapshot_after
    snapshot_before=$(source_hash "$snapshot_dir")
    if (cd "$copy_dir" && zig "${args[@]}") > "$log_file" 2>&1; then status=0; else status=$?; fi
    snapshot_after=$(source_hash "$snapshot_dir")
    if [[ $snapshot_before != "$snapshot_sha256" || $snapshot_after != "$snapshot_sha256" ]]; then
        printf 'Evaluation snapshot changed during a case\n' >> "$log_file"
        status=125
    fi
    printf '%s\n' "$status" > "$run_dir/$label-$case_name-$strategy.exit"
    rm -rf "$temp_dir"
}
result_for() {
    local label=$1 case_name=$2 strategy=$3 clean=$4
    classify "$(cat "$run_dir/$label-$case_name-$strategy.exit")" "$run_dir/$label-$case_name-$strategy.log" "$clean"
}
main() {
    local script_dir root package_dir snapshot_dir run_dir task_dir baseline candidate generation case_name eval_case label strategy clean_baseline clean_candidate old new selection passed case_results
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    root=$(cd "$script_dir/../../../.." && pwd)
    package_dir=$root/libs/commonjs
    [[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || { printf 'RSI_WORK_ROOT must name an absolute writable directory\n' >&2; return 1; }
    task_dir=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-run.XXXXXXXX")
    export TMPDIR=$task_dir/tmp ZIG_GLOBAL_CACHE_DIR=$task_dir/zig-global
    mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR"
    run_dir=$task_dir/evidence
    mkdir -p "$run_dir"
    snapshot_dir=$task_dir/snapshot/commonjs
    create_snapshot "$package_dir" "$snapshot_dir"
    printf 'Evidence: %s\nTMPDIR: %s\nZIG_GLOBAL_CACHE_DIR: %s\n' "$run_dir" "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR"
    printf '[]\n' > "$run_dir/lineage.json"
    baseline=smoke
    for generation in 1 2; do
        label=gen$generation
        candidate=$(next_strategy "$baseline")
        case_name=train_root
        [[ $generation == 2 ]] && case_name=train_registry
        for strategy in "$baseline" "$candidate"; do run_case clean "$strategy" "$label"; done
        clean_baseline=false; clean_candidate=false
        [[ $(result_for "$label" clean "$baseline" true) == missed ]] && clean_baseline=true
        [[ $(result_for "$label" clean "$candidate" true) == missed ]] && clean_candidate=true
        case_results='[]'
        local -a result_pairs=()
        for eval_case in train_root train_registry train_bare; do
            for strategy in "$baseline" "$candidate"; do run_case "$eval_case" "$strategy" "$label"; done
            old=$(result_for "$label" "$eval_case" "$baseline" "$clean_baseline")
            new=$(result_for "$label" "$eval_case" "$candidate" "$clean_candidate")
            result_pairs+=("$old" "$new")
            case_results=$(jq -c --arg case "$eval_case" --arg parent "$old" --arg candidate "$new" '. + [{case:$case,parent:$parent,candidate:$candidate}]' <<< "$case_results")
        done
        selection=$(select_cases "${result_pairs[@]}")
        if [[ $clean_baseline != true || $clean_candidate != true ]]; then selection=inconclusive; fi
        old=$(result_for "$label" "$case_name" "$baseline" "$clean_baseline")
        new=$(result_for "$label" "$case_name" "$candidate" "$clean_candidate")
        passed=false
        [[ $selection == candidate ]] && passed=true
        jq --argjson generation "$generation" --arg parent "$baseline" --arg candidate "$candidate" --arg case "$case_name" --arg old "$old" --arg new "$new" --arg selection "$selection" --argjson promoted "$passed" --argjson cases "$case_results" --arg source_sha256 "$snapshot_sha256" '. + [{generation:$generation,parent:$parent,candidate:$candidate,training_case:$case,training:{parent:$old,candidate:$new},cases:$cases,source_sha256:$source_sha256,selection:$selection,promoted:$promoted}]' "$run_dir/lineage.json" > "$run_dir/lineage.next"
        mv "$run_dir/lineage.next" "$run_dir/lineage.json"
        if [[ $selection == inconclusive ]]; then cat "$run_dir/lineage.json"; return 1; fi
        [[ $passed == true ]] && baseline=$candidate
    done
    cat "$run_dir/lineage.json"
}
step_main() {
    local parent=${1:-} proposal_file=${2:-} expected_source_sha256=${3:-} proposal candidate script_dir root package_dir snapshot_dir task_dir run_dir strategy clean_parent clean_candidate case_name old new selection comparison result_pairs
    case "$parent" in smoke|loader|full) ;; *) printf 'Invalid parent\n' >&2; return 2;; esac
    [[ -f $proposal_file && $(wc -c < "$proposal_file") -le 4096 ]] || { printf 'Invalid proposal file\n' >&2; return 2; }
    proposal=$(cat "$proposal_file")
    valid_proposal "$proposal" "$parent" || { printf 'Invalid proposal\n' >&2; return 2; }
    candidate=$(jq -r '.candidate' <<< "$proposal")
    [[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]] || { printf 'RSI_WORK_ROOT must name an absolute writable directory\n' >&2; return 1; }
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    root=$(cd "$script_dir/../../../.." && pwd)
    package_dir=$root/libs/commonjs
    task_dir=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-step.XXXXXXXX")
    export TMPDIR=$task_dir/tmp ZIG_GLOBAL_CACHE_DIR=$task_dir/zig-global
    mkdir -p "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR" "$task_dir/evidence"
    run_dir=$task_dir/evidence
    printf '%s\n' "$proposal" > "$run_dir/proposal.json"
    snapshot_dir=$task_dir/snapshot/commonjs
    mkdir -p "$(dirname "$snapshot_dir")"
    create_snapshot "$package_dir" "$snapshot_dir"
    printf 'Evidence: %s\nTMPDIR: %s\nZIG_GLOBAL_CACHE_DIR: %s\n' "$run_dir" "$TMPDIR" "$ZIG_GLOBAL_CACHE_DIR"
    if [[ -n $expected_source_sha256 && $snapshot_sha256 != "$expected_source_sha256" ]]; then
        jq -n --arg parent "$parent" --arg candidate "$candidate" --arg source_sha256 "$snapshot_sha256" '{parent:$parent,candidate:$candidate,clean:{parent:false,candidate:false},cases:[{case:"train_root",parent:"invalid",candidate:"invalid"},{case:"train_registry",parent:"invalid",candidate:"invalid"},{case:"train_bare",parent:"invalid",candidate:"invalid"}],source_sha256:$source_sha256,selection:"inconclusive",next_parent:$parent}' > "$run_dir/report.json"
        cat "$run_dir/report.json"
        printf 'Resume snapshot does not match the previous report\n' >&2
        return 1
    fi
    for strategy in "$parent" "$candidate"; do run_case clean "$strategy" step; done
    clean_parent=false; clean_candidate=false
    [[ $(result_for step clean "$parent" true) == missed ]] && clean_parent=true
    [[ $(result_for step clean "$candidate" true) == missed ]] && clean_candidate=true
    result_pairs=()
    comparison='[]'
    for case_name in train_root train_registry train_bare; do
        for strategy in "$parent" "$candidate"; do run_case "$case_name" "$strategy" step; done
        old=$(result_for step "$case_name" "$parent" "$clean_parent")
        new=$(result_for step "$case_name" "$candidate" "$clean_candidate")
        result_pairs+=("$old" "$new")
        comparison=$(jq -c --arg case "$case_name" --arg parent "$old" --arg candidate "$new" '. + [{case:$case,parent:$parent,candidate:$candidate}]' <<< "$comparison")
    done
    selection=$(select_cases "${result_pairs[@]}")
    jq -n --arg parent "$parent" --arg candidate "$candidate" --arg selection "$selection" --argjson cases "$comparison" --argjson clean_parent "$clean_parent" --argjson clean_candidate "$clean_candidate" --arg source_sha256 "$snapshot_sha256" '{parent:$parent,candidate:$candidate,selection:$selection,next_parent:(if $selection == "candidate" then $candidate else $parent end),clean:{parent:$clean_parent,candidate:$clean_candidate},cases:$cases,source_sha256:$source_sha256}' > "$run_dir/report.json"
    cat "$run_dir/report.json"
    [[ $selection != inconclusive ]]
}
resume_main() {
    local previous_file=${1:-} proposal_file=${2:-} previous script_dir root hash parent source_sha256
    [[ -f $previous_file && $(wc -c < "$previous_file") -le 65536 ]] || { printf 'Invalid previous report\n' >&2; return 2; }
    previous=$(cat "$previous_file")
    script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    root=$(cd "$script_dir/../../../.." && pwd)
    hash=$(source_hash "$root/libs/commonjs")
    source_sha256=$(jq -r 'if type == "object" then .source_sha256 // empty else empty end' <<< "$previous")
    valid_previous "$previous" "$hash" || { printf 'Stale or invalid previous report\n' >&2; return 2; }
    parent=$(jq -r '.next_parent' <<< "$previous")
    step_main "$parent" "$proposal_file" "$source_sha256"
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1:-} in
        --step) shift; step_main "$@";;
        --resume) shift; resume_main "$@";;
        *) main "$@";;
    esac
fi
