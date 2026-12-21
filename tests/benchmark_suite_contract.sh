#!/usr/bin/env bash
# Contract test for the engine/C-ABI microbenchmark suite and regression comparator.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/jsbay-bench-suite-contract.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT

cd "$root"

zig build test-bench --summary none
zig build bench -Dbackend=quickjs_ng -Doptimize=ReleaseFast -- --quick --json >"$tmp_dir/qjs_ng.jsonl"

jq -s -e '
  length >= 35 and
  all(.[]; .schema_version == 2 and .suite == "jsbay-engine-bench" and .backend == "quickjs_ng" and .optimize == "fast") and
  ([.[] | .category] | unique | sort == ["async", "calls", "eval", "lifecycle", "objects", "values"]) and
  any(.[]; .workload == "call_js_0" and .path == "jsbay" and .status == "ok" and .p50_ns > 0 and .p95_ns >= .p50_ns and .iqr_ns >= 0 and (.raw_samples_ns | length == 7)) and
  any(.[]; .workload == "call_js_0" and .path == "native" and .status == "ok" and .p50_ns > 0) and
  any(.[]; .workload == "call_js_1_scoped" and .path == "jsbay" and .status == "ok" and .p50_ns > 0) and
  any(.[]; .workload == "callback_host_noop" and .path == "jsbay" and .status == "ok") and
  any(.[]; .workload == "callback_host_varargs" and .path == "jsbay" and .status == "ok" and .p50_ns > 0) and
  any(.[]; .workload == "callback_host_json" and .path == "jsbay" and .status == "ok" and .p50_ns > 0) and
  any(.[]; .workload == "property_get_hit_scoped" and .path == "jsbay" and .status == "ok" and .p50_ns > 0) and
  any(.[]; .workload == "eval_cache_hit" and .path == "jsbay" and .status == "ok") and
  any(.[]; .workload == "promise_then_drain" and .path == "jsbay" and .status == "ok") and
  any(.[]; .workload == "memory_footprint_gc" and .path == "jsbay" and .status == "ok" and (.extra_metric.bytes_per_live_obj > 0)) and
  any(.[]; .workload == "mixed_bridge_churn" and .path == "jsbay" and .status == "ok" and .p50_ns > 0)
' "$tmp_dir/qjs_ng.jsonl" >/dev/null

node "$root/bench/compare.mjs" --report "$tmp_dir/qjs_ng.jsonl" --markdown "$tmp_dir/report.md" >/dev/null
grep -q "^# JS Bay Engine Benchmark Report" "$tmp_dir/report.md"

node "$root/bench/compare.mjs" --baseline "$tmp_dir/qjs_ng.jsonl" --candidate "$tmp_dir/qjs_ng.jsonl" --threshold-pct=15 >/dev/null

jq -c 'if (.workload == "call_js_0" and .path == "jsbay") then (.p50_ns = .p50_ns * 3 + 1000) else . end' "$tmp_dir/qjs_ng.jsonl" >"$tmp_dir/regressed.jsonl"
if node "$root/bench/compare.mjs" --baseline "$tmp_dir/qjs_ng.jsonl" --candidate "$tmp_dir/regressed.jsonl" --threshold-pct=15 >"$tmp_dir/regressed.md"; then
  echo "comparator failed to flag injected regression" >&2
  exit 1
fi
grep -q "REGRESSION" "$tmp_dir/regressed.md"

head -n 1 "$tmp_dir/qjs_ng.jsonl" >"$tmp_dir/short.jsonl"
if node "$root/bench/compare.mjs" --baseline "$tmp_dir/qjs_ng.jsonl" --candidate "$tmp_dir/short.jsonl" >"$tmp_dir/mismatch.md"; then
  echo "comparator failed to reject missing candidate records" >&2
  exit 1
fi
grep -q "MISMATCH" "$tmp_dir/mismatch.md"

: > "$tmp_dir/empty.jsonl"
if node "$root/bench/compare.mjs" --baseline "$tmp_dir/qjs_ng.jsonl" --candidate "$tmp_dir/empty.jsonl" 2>/dev/null; then
  echo "comparator accepted empty candidate file" >&2
  exit 1
fi

mkdir -p "$tmp_dir/conflict" "$tmp_dir/symlink-out" "$tmp_dir/hardlink-out"
cp "$tmp_dir/qjs_ng.jsonl" "$tmp_dir/conflict/results.jsonl"
base_hash=$(shasum -a 256 "$tmp_dir/conflict/results.jsonl" | awk '{print $1}')

if bash "$root/bench/run.sh" --quick --backends=quickjs_ng --out-dir="$tmp_dir/conflict" --baseline="$tmp_dir/conflict/results.jsonl" 2>/dev/null; then
  echo "run.sh failed to reject overwriting baseline path" >&2
  exit 1
fi
[ "$(shasum -a 256 "$tmp_dir/conflict/results.jsonl" | awk '{print $1}')" = "$base_hash" ]

ln -s "$tmp_dir/conflict/results.jsonl" "$tmp_dir/symlink-out/results.jsonl"
if bash "$root/bench/run.sh" --quick --backends=quickjs_ng --out-dir="$tmp_dir/symlink-out" --baseline="$tmp_dir/conflict/results.jsonl" 2>/dev/null; then
  echo "run.sh failed to reject symlinked baseline target" >&2
  exit 1
fi
[ "$(shasum -a 256 "$tmp_dir/conflict/results.jsonl" | awk '{print $1}')" = "$base_hash" ]

ln "$tmp_dir/conflict/results.jsonl" "$tmp_dir/hardlink-out/results.jsonl"
if bash "$root/bench/run.sh" --quick --backends=quickjs_ng --out-dir="$tmp_dir/hardlink-out" --baseline="$tmp_dir/conflict/results.jsonl" 2>/dev/null; then
  echo "run.sh failed to reject hardlinked baseline target" >&2
  exit 1
fi
[ "$(shasum -a 256 "$tmp_dir/conflict/results.jsonl" | awk '{print $1}')" = "$base_hash" ]

mkdir -p "$tmp_dir/conflict-md" "$tmp_dir/conflict-diff"
ln -s "$tmp_dir/conflict/results.jsonl" "$tmp_dir/conflict-md/report.md"
if bash "$root/bench/run.sh" --quick --backends=quickjs_ng --baseline="$tmp_dir/conflict/results.jsonl" --out-dir="$tmp_dir/conflict-md" >/dev/null 2>&1; then
  echo "run.sh failed to reject symlinked report.md baseline target" >&2
  exit 1
fi
[ "$(shasum -a 256 "$tmp_dir/conflict/results.jsonl" | awk '{print $1}')" = "$base_hash" ]

ln "$tmp_dir/conflict/results.jsonl" "$tmp_dir/conflict-diff/regression.md"
if bash "$root/bench/run.sh" --quick --backends=quickjs_ng --baseline="$tmp_dir/conflict/results.jsonl" --out-dir="$tmp_dir/conflict-diff" >/dev/null 2>&1; then
  echo "run.sh failed to reject hardlinked regression.md baseline target" >&2
  exit 1
fi
[ "$(shasum -a 256 "$tmp_dir/conflict/results.jsonl" | awk '{print $1}')" = "$base_hash" ]

if [ "$(uname -s)" = "Darwin" ]; then
  zig build bench -Dbackend=jsc -Doptimize=ReleaseFast -- --quick --filter=bytecode --json >"$tmp_dir/jsc_bc.jsonl"
  jq -s -e '
    length >= 2 and
    all(.[]; .backend == "jsc" and .status == "unsupported" and (.reason | length > 0))
  ' "$tmp_dir/jsc_bc.jsonl" >/dev/null
fi

node --test "$root/tests/bench_diff_contract.mjs"
