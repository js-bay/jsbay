#!/usr/bin/env bash
# Runs the jsbay microbenchmark suite across configured backends, aggregates JSONL output, generates a Markdown report, and optionally compares against a baseline JSONL.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

quick=0
samples=""
mode="all"
filter=""
backends=""
out_dir=""
baseline=""
threshold_pct="15"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --quick)
      quick=1
      shift
      ;;
    --samples=*)
      samples="${1#--samples=}"
      shift
      ;;
    --mode=*)
      mode="${1#--mode=}"
      shift
      ;;
    --filter=*)
      filter="${1#--filter=}"
      shift
      ;;
    --backends=*)
      backends="${1#--backends=}"
      shift
      ;;
    --out-dir=*)
      out_dir="${1#--out-dir=}"
      shift
      ;;
    --baseline=*)
      baseline="${1#--baseline=}"
      shift
      ;;
    --threshold-pct=*)
      threshold_pct="${1#--threshold-pct=}"
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: bench/run.sh [--quick] [--samples=N] [--mode=all|compare|jsbay|native] [--filter=<substr>] [--backends=a,b] [--out-dir=<dir>] [--baseline=<file.jsonl>] [--threshold-pct=15]
EOF
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [ -z "$backends" ]; then
  if [ "$(uname -s)" = "Darwin" ]; then
    backends="quickjs_ng,quickjs,jsc"
  else
    backends="quickjs_ng,quickjs"
  fi
fi

if [ -z "$out_dir" ]; then
  out_dir=$(mktemp -d "${TMPDIR:-/tmp}/jsbay-bench-suite.XXXXXX")
else
  mkdir -p "$out_dir"
fi

results_jsonl="$out_dir/results.jsonl"
report_md="$out_dir/report.md"
diff_md="$out_dir/regression.md"

if [ -n "$baseline" ]; then
  if [ ! -f "$baseline" ]; then
    echo "baseline file not found: $baseline" >&2
    exit 2
  fi
  for out_target in "$results_jsonl" "$report_md" "$diff_md"; do
    if [ -e "$out_target" ] && [ "$baseline" -ef "$out_target" ]; then
      echo "baseline must not resolve to the output file $out_target" >&2
      exit 2
    fi
  done
  if ! node -e '
    const fs = require("node:fs");
    const path = require("node:path");
    const base = fs.realpathSync(process.argv[1]);
    const baseStat = fs.statSync(base);
    const outDir = fs.realpathSync(process.argv[2]);
    for (const name of ["results.jsonl", "report.md", "regression.md"]) {
      const target = path.join(outDir, name);
      if (!fs.existsSync(target)) continue;
      const resolvedTarget = fs.realpathSync(target);
      const targetStat = fs.statSync(resolvedTarget);
      if (base === resolvedTarget || (baseStat.dev === targetStat.dev && baseStat.ino === targetStat.ino)) {
        process.exit(1);
      }
    }
  ' "$baseline" "$out_dir"; then
    echo "baseline must not resolve to an output file inside $out_dir" >&2
    exit 2
  fi
fi

: > "$results_jsonl"

bench_args=("--json" "--mode=$mode")
if [ "$quick" -eq 1 ]; then bench_args+=("--quick"); fi
if [ -n "$samples" ]; then bench_args+=("--samples=$samples"); fi
if [ -n "$filter" ]; then bench_args+=("--filter=$filter"); fi

IFS=',' read -r -a backend_list <<< "$backends"
for b in "${backend_list[@]}"; do
  [ -n "$b" ] || continue
  echo "[bench] running backend=$b ..." >&2
  zig build bench "-Dbackend=$b" -Doptimize=ReleaseFast -- "${bench_args[@]}" >> "$results_jsonl"
done

node "$root/bench/compare.mjs" --report "$results_jsonl" --markdown "$report_md"

echo "[bench] results JSONL: $results_jsonl" >&2
echo "[bench] report Markdown: $report_md" >&2

if [ -n "$baseline" ]; then
  diff_md="$out_dir/regression.md"
  node "$root/bench/compare.mjs" \
    --baseline "$baseline" \
    --candidate "$results_jsonl" \
    --threshold-pct="$threshold_pct" \
    --markdown "$diff_md"
  echo "[bench] regression diff: $diff_md" >&2
fi
