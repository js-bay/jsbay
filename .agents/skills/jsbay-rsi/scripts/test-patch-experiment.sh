#!/usr/bin/env bash
# Tests for patch-experiment.sh, including a retrospective dry-run of the
# cycle-11 name-key truncation fix. This is a bounded harness check, not
# general or autonomous RSI.
set -euo pipefail

[[ ${RSI_WORK_ROOT:-} == /* && -d ${RSI_WORK_ROOT:-} && -w ${RSI_WORK_ROOT:-} ]]
script_dir=$(cd "$(dirname "$0")" && pwd)
harness="$script_dir/patch-experiment.sh"
repo=$(cd "$script_dir/../../../.." && pwd)
tmp=$(mktemp -d "$RSI_WORK_ROOT/jsbay-rsi-patch-exp.XXXXXX")
keep_tmp=false
trap '[[ $keep_tmp == true ]] || rm -rf "$tmp"' EXIT

copy_tree() {
    mkdir -p "$2"
    tar -C "$1" -h --exclude='.zig-cache' --exclude='zig-cache' --exclude='.git' -cf - . | tar -C "$2" -xf -
}


# --- parser unit tests (canned logs, no zig) ---
printf '%s\n' 'Build Summary: 1/3 steps succeeded (1 failed); 5/6 tests passed (1 failed)' > "$tmp/before.log"
[[ $(bash "$harness" --parse-log "$tmp/before.log") == "5 1 0 6" ]]
printf '%s\n' 'Build Summary: 3/3 steps succeeded; 6/6 tests passed' > "$tmp/after.log"
[[ $(bash "$harness" --parse-log "$tmp/after.log") == "6 0 0 6" ]]
printf '%s\n' 'Build Summary: 30/32 steps succeeded (1 failed); 1530/1575 tests passed (39 skipped, 6 failed)' > "$tmp/mixed.log"
[[ $(bash "$harness" --parse-log "$tmp/mixed.log") == "1530 6 39 1575" ]]
printf '%s\n' '1530 passed; 45 skipped; 0 failed.' > "$tmp/footer.log"
[[ $(bash "$harness" --parse-log "$tmp/footer.log") == "1530 0 45 1575" ]]
printf '%s\n' 'All 12 tests passed.' > "$tmp/all-passed.log"
[[ $(bash "$harness" --parse-log "$tmp/all-passed.log") == "12 0 0 12" ]]
printf '%s\n' 'All 1 test passed.' > "$tmp/all-passed-one.log"
[[ $(bash "$harness" --parse-log "$tmp/all-passed-one.log") == "1 0 0 1" ]]
printf 'no counts here\n' > "$tmp/empty.log"
if bash "$harness" --parse-log "$tmp/empty.log"; then
    printf 'empty log was parsed\n' >&2
    exit 1
fi

# --- retrospective fixtures: parent is cycle-11 before (truncated name key, new tests kept) ---
src_pkg="$repo/libs/bytecode_cache"
[[ -d $src_pkg/src && -f $src_pkg/build.zig ]]
parent_pkg="$tmp/parent-pkg"
copy_tree "$src_pkg" "$parent_pkg"

edit="$script_dir/edit-text.mjs"
spans=$tmp/spans
mkdir -p "$spans"

cat >"$spans/parent-old-1.txt" <<'EOF'
/// Hex character length of a SHA-256 source or filename identity.
/// This used to be 32 (the raw digest size), which truncated `name_key` in `artifactPath`.
pub const name_key_bytes = 64;
EOF
printf '%s\n' 'pub const name_key_bytes = 32;' >"$spans/parent-new-1.txt"
node "$edit" replace-first "$parent_pkg/src/root.zig" "$spans/parent-old-1.txt" "$spans/parent-new-1.txt"

cat >"$spans/parent-old-2.txt" <<'EOF'
    // Use the validated hex length of each key. `name_key_bytes` used to be 32 (raw digest size),
    // so two 64-char name keys that shared a 32-hex prefix produced the same path.
    const total = directory.len + 1 + version.len + 1 + fingerprint.len + 1 + source_key.len + 1 + name_key.len + 3;
EOF
printf '%s\n' '    const total = directory.len + 1 + version.len + 1 + fingerprint.len + 1 + source_key.len + 1 + name_key_bytes + 3;' >"$spans/parent-new-2.txt"
node "$edit" replace-first "$parent_pkg/src/root.zig" "$spans/parent-old-2.txt" "$spans/parent-new-2.txt"

cat >"$spans/parent-old-3.txt" <<'EOF'
    @memcpy(path[index .. index + name_key.len], name_key);
    index += name_key.len;
EOF
cat >"$spans/parent-new-3.txt" <<'EOF'
    @memcpy(path[index .. index + name_key_bytes], name_key[0..name_key_bytes]);
    index += name_key_bytes;
EOF
node "$edit" replace-first "$parent_pkg/src/root.zig" "$spans/parent-old-3.txt" "$spans/parent-new-3.txt"

if ! grep -Fq 'name_key_bytes = 32' "$parent_pkg/src/root.zig" || ! grep -Fq 'name_key[0..name_key_bytes]' "$parent_pkg/src/root.zig"; then
    printf 'failed to reconstruct truncated parent\n' >&2
    exit 1
fi
if ! grep -Fq 'uses the full name key so distinct names do not collide' "$parent_pkg/src/tests.zig"; then
    printf 'characterizing test missing from parent fixture\n' >&2
    exit 1
fi

# Good, no-op, delete-test, and regressing candidate trees derived from the parent fixture.
good="$tmp/good"
noop="$tmp/noop"
drop="$tmp/drop-test"
regress="$tmp/regress"
copy_tree "$parent_pkg" "$good"
copy_tree "$parent_pkg" "$noop"
copy_tree "$parent_pkg" "$drop"
copy_tree "$parent_pkg" "$regress"

# Good patch: the cycle-11 product fix only.
cat >"$spans/good-old-1.txt" <<'EOF'
pub const name_key_bytes = 32;
EOF
cat >"$spans/good-new-1.txt" <<'EOF'
/// Hex character length of a SHA-256 source or filename identity.
/// This used to be 32 (the raw digest size), which truncated `name_key` in `artifactPath`.
pub const name_key_bytes = 64;
EOF
node "$edit" replace-first "$good/src/root.zig" "$spans/good-old-1.txt" "$spans/good-new-1.txt"

cat >"$spans/good-old-2.txt" <<'EOF'
    const total = directory.len + 1 + version.len + 1 + fingerprint.len + 1 + source_key.len + 1 + name_key_bytes + 3;
EOF
cat >"$spans/good-new-2.txt" <<'EOF'
    // Use the validated hex length of each key. `name_key_bytes` used to be 32 (raw digest size),
    // so two 64-char name keys that shared a 32-hex prefix produced the same path.
    const total = directory.len + 1 + version.len + 1 + fingerprint.len + 1 + source_key.len + 1 + name_key.len + 3;
EOF
node "$edit" replace-first "$good/src/root.zig" "$spans/good-old-2.txt" "$spans/good-new-2.txt"

cat >"$spans/good-old-3.txt" <<'EOF'
    @memcpy(path[index .. index + name_key_bytes], name_key[0..name_key_bytes]);
    index += name_key_bytes;
EOF
cat >"$spans/good-new-3.txt" <<'EOF'
    @memcpy(path[index .. index + name_key.len], name_key);
    index += name_key.len;
EOF
node "$edit" replace-first "$good/src/root.zig" "$spans/good-old-3.txt" "$spans/good-new-3.txt"

if ! grep -Fq 'name_key.len' "$good/src/root.zig" || ! grep -Fq 'name_key_bytes = 64' "$good/src/root.zig"; then
    printf 'good fixture was not fixed\n' >&2
    exit 1
fi

# No-op: comment only, still truncated.
printf '\n// no-op patch for harness rejection check\n' >> "$noop/src/root.zig"

# Delete the characterizing test so a "pass" would be a dropped test count.
printf '%s' 'test "artifact path uses the full name key so distinct names do not collide" {' >"$spans/drop-start.txt"
printf '%s' $'\ntest "' >"$spans/drop-until.txt"
node "$edit" delete-from-until "$drop/src/tests.zig" "$spans/drop-start.txt" "$spans/drop-until.txt" "characterizing test"

# Regress: apply the good fix, then make isSafeComponent always true.
cp "$good/src/root.zig" "$regress/src/root.zig"
cat >"$spans/regress-old.txt" <<'EOF'
pub fn isSafeComponent(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    for (value) |byte| {
        const allowed = (byte >= 'a' and byte <= 'z') or
            (byte >= 'A' and byte <= 'Z') or
            (byte >= '0' and byte <= '9') or
            byte == '-' or byte == '_' or byte == '.';
        if (!allowed) return false;
    }
    return true;
}
EOF
cat >"$spans/regress-new.txt" <<'EOF'
pub fn isSafeComponent(value: []const u8) bool {
    _ = value;
    return true;
}
EOF
node "$edit" replace-once "$regress/src/root.zig" "$spans/regress-old.txt" "$spans/regress-new.txt" isSafeComponent

mkdir -p "$tmp/patches"
diff -u --label src/root.zig --label src/root.zig "$parent_pkg/src/root.zig" "$good/src/root.zig" > "$tmp/patches/good.patch" || [[ $? -eq 1 ]]
diff -u --label src/root.zig --label src/root.zig "$parent_pkg/src/root.zig" "$noop/src/root.zig" > "$tmp/patches/noop.patch" || [[ $? -eq 1 ]]
diff -u --label src/tests.zig --label src/tests.zig "$parent_pkg/src/tests.zig" "$drop/src/tests.zig" > "$tmp/patches/drop-test.patch" || [[ $? -eq 1 ]]
diff -u --label src/root.zig --label src/root.zig "$parent_pkg/src/root.zig" "$regress/src/root.zig" > "$tmp/patches/regress.patch" || [[ $? -eq 1 ]]
# diff -u exits 1 when files differ; the files must actually differ.
[[ -s $tmp/patches/good.patch && -s $tmp/patches/noop.patch && -s $tmp/patches/drop-test.patch && -s $tmp/patches/regress.patch ]]

run_case() {
    local name=$1
    local patch=$2
    local out="$tmp/out-$name"
    mkdir -p "$out"
    bash "$harness" \
        --parent "$parent_pkg" \
        --patch "$patch" \
        --output "$out" \
        --hypothesis "retrospective $name" \
        --timeout-seconds 180 \
        -- zig build test --summary all
}

good_json=$(run_case good "$tmp/patches/good.patch")
noop_json=$(run_case noop "$tmp/patches/noop.patch")
drop_json=$(run_case drop-test "$tmp/patches/drop-test.patch")
regress_json=$(run_case regress "$tmp/patches/regress.patch")

expect_decision() {
    local json=$1
    local want_decision=$2
    local want_reason=$3
    local got_decision got_reason
    got_decision=$(printf '%s\n' "$json" | jq -r .decision)
    got_reason=$(printf '%s\n' "$json" | jq -r .reason)
    if [[ $got_decision != "$want_decision" || $got_reason != "$want_reason" ]]; then
        printf 'expected %s/%s, got %s/%s\n%s\n' "$want_decision" "$want_reason" "$got_decision" "$got_reason" "$json" >&2
        keep_tmp=true
        exit 1
    fi
}

expect_decision "$good_json" promote parent_failure_fixed_without_regression
expect_decision "$noop_json" reject candidate_failed
expect_decision "$drop_json" reject test_count_dropped
expect_decision "$regress_json" reject candidate_failed

# Parent already fixed: no demonstrated failure → reject.
fixed_out="$tmp/out-already-fixed"
mkdir -p "$fixed_out"
# A comment-only patch against the already-fixed package (current tree copy).
already="$tmp/already-fixed"
copy_tree "$src_pkg" "$already"
printf '\n// comment on an already-fixed parent\n' >> "$tmp/already-commented.zig"
# Build a patch against the already-fixed tree.
cp "$already/src/root.zig" "$tmp/already-root-orig.zig"
printf '\n// comment on an already-fixed parent\n' >> "$already/src/root.zig"
diff -u --label src/root.zig --label src/root.zig "$tmp/already-root-orig.zig" "$already/src/root.zig" > "$tmp/patches/already-fixed-comment.patch" || [[ $? -eq 1 ]]
# Restore already-fixed parent (unpatched) for --parent; the comment is only in the patch.
cp "$tmp/already-root-orig.zig" "$already/src/root.zig"
already_json=$(bash "$harness" \
    --parent "$already" \
    --patch "$tmp/patches/already-fixed-comment.patch" \
    --output "$fixed_out" \
    --hypothesis "already fixed parent" \
    --timeout-seconds 180 \
    -- zig build test --summary all)
expect_decision "$already_json" reject no_parent_failure

if [[ -n ${RSI_EVIDENCE_DIR:-} ]]; then
    mkdir -p "$RSI_EVIDENCE_DIR"
    for name in good noop drop-test regress already-fixed; do
        if [[ -f $tmp/out-$name/report.json ]]; then
            cp "$tmp/out-$name/report.json" "$RSI_EVIDENCE_DIR/$name.report.json"
        fi
    done
    # already-fixed output dir is fixed_out
    if [[ -f $fixed_out/report.json ]]; then
        cp "$fixed_out/report.json" "$RSI_EVIDENCE_DIR/already-fixed.report.json"
    fi
fi
printf 'patch-experiment harness checks passed\n'
