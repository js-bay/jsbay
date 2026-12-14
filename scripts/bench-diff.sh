#!/usr/bin/env bash
# Compares ReleaseFast benchmark medians between a BASE git revision and the current working tree on the same host, with optional hardware-fingerprinted baseline checks.
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$script_dir/.." rev-parse --show-toplevel 2>/dev/null || (cd "$script_dir/.." && pwd))

base_ref=${BASE:-main}
backend=${BACKEND:-quickjs_ng}
samples=${SAMPLES:-3}
filter=${FILTER:-}
threshold=${THRESHOLD:-15}
baseline_file=${BASELINE:-}
warn_only=false
case "${WARN_ONLY:-}" in
  1|true|yes|TRUE|YES) warn_only=true ;;
  ''|0|false|no|FALSE|NO) ;;
  *) echo "invalid WARN_ONLY value: ${WARN_ONLY}" >&2; exit 64 ;;
esac

base_samples_input=''
head_samples_input=''
no_auto_baseline=false
json_out=''
cpu_override=''
os_override=''
arch_override=''

usage() {
  cat <<'EOF'
Usage: scripts/bench-diff.sh [options]
  --base <ref>             Base git revision to compare against (default: main)
  --backend <name>         Engine backend (default: quickjs_ng)
  --samples <count>        Number of benchmark runs per side (default: 3)
  --filter <substring>     Optional workload filter passed to zig build bench
  --threshold <percent>    Allowed slowdown percentage before REGRESSION (default: 15)
  --baseline <file>        Optional baseline JSON file for hardware-fingerprinted check
  --no-auto-baseline       Skip automatic lookup under bench/baselines/*.json
  --warn-only              Print REGRESSION status but exit 0
  --json-out <file>        Write structured comparison JSON to <file>
  --base-samples <file>    Compare pre-recorded base JSONL samples without building
  --head-samples <file>    Compare pre-recorded head JSONL samples without building
  --cpu-model <name>       Override detected host cpu_model
  --os <name>              Override detected host os
  --arch <name>            Override detected host arch
  -h, --help               Show this help
EOF
}

require_arg() {
  if [ "$#" -lt 2 ]; then
    echo "missing value for $1" >&2
    exit 64
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --base) require_arg "$@"; base_ref=$2; shift 2 ;;
    --backend) require_arg "$@"; backend=$2; shift 2 ;;
    --samples) require_arg "$@"; samples=$2; shift 2 ;;
    --filter) require_arg "$@"; filter=$2; shift 2 ;;
    --threshold) require_arg "$@"; threshold=$2; shift 2 ;;
    --baseline) require_arg "$@"; baseline_file=$2; shift 2 ;;
    --no-auto-baseline) no_auto_baseline=true; shift ;;
    --warn-only) warn_only=true; shift ;;
    --json-out) require_arg "$@"; json_out=$2; shift 2 ;;
    --base-samples) require_arg "$@"; base_samples_input=$2; shift 2 ;;
    --head-samples) require_arg "$@"; head_samples_input=$2; shift 2 ;;
    --cpu-model) require_arg "$@"; cpu_override=$2; shift 2 ;;
    --os) require_arg "$@"; os_override=$2; shift 2 ;;
    --arch) require_arg "$@"; arch_override=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 64 ;;
  esac
done

case "$backend" in
  quickjs_ng|quickjs|jsc) ;;
  escargot|hermes)
    echo "unsupported backend for bench-diff (requires a revision-matched native install prefix): $backend" >&2
    exit 64
    ;;
  *) echo "unsupported backend: $backend" >&2; exit 64 ;;
esac

case "$samples" in
  ''|*[!0-9]*) echo "SAMPLES must be a positive integer: $samples" >&2; exit 64 ;;
esac
if [ "$samples" -lt 1 ]; then
  echo "SAMPLES must be at least 1: $samples" >&2
  exit 64
fi

if ! node -e 'const n = Number(process.argv[1]); if (!Number.isFinite(n) || n < 0) process.exit(1);' "$threshold"; then
  echo "THRESHOLD must be a non-negative number: $threshold" >&2
  exit 64
fi

if [ -n "$base_samples_input" ] || [ -n "$head_samples_input" ]; then
  if [ -z "$base_samples_input" ] || [ -z "$head_samples_input" ]; then
    echo "--base-samples and --head-samples must be provided together" >&2
    exit 64
  fi
fi

if [ -n "$baseline_file" ] && [ ! -f "$baseline_file" ]; then
  echo "baseline file not found: $baseline_file" >&2
  exit 64
fi

detect_cpu_model() {
  local os_name=$1
  if [ "$os_name" = "Darwin" ]; then
    sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -p
    return
  fi
  if [ -r /proc/cpuinfo ]; then
    local model
    model=$(awk -F: '/^model name[[:space:]]*:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo || true)
    if [ -n "$model" ]; then
      printf '%s\n' "$model"
      return
    fi
  fi
  uname -p
}

host_os=${os_override:-$(uname -s)}
host_arch=${arch_override:-$(uname -m)}
host_cpu=${cpu_override:-$(detect_cpu_model "$host_os")}

work_tmp=$(mktemp -d "${TMPDIR:-/tmp}/jsbay-bench-diff.XXXXXX")
base_dir=''
cleanup() {
  if [ -n "$base_dir" ] && [ -d "$base_dir" ]; then
    git -C "$root" worktree remove --force "$base_dir" >/dev/null 2>&1 || true
    rm -rf "$base_dir"
    git -C "$root" worktree prune >/dev/null 2>&1 || true
  fi
  rm -rf "$work_tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

init_submodule_dir() {
  local target_tree=$1
  local sub=$2
  local expected_rev
  expected_rev=$(git -C "$target_tree" ls-tree HEAD -- "$sub" | awk '$1 == "160000" { print $3 }')
  [ -n "$expected_rev" ] || return 0

  local source_dir="$root/$sub"
  if [ -d "$source_dir" ] && git -C "$source_dir" cat-file -e "${expected_rev}^{commit}" 2>/dev/null; then
    mkdir -p "$target_tree/$sub"
    git -C "$source_dir" archive --format=tar "$expected_rev" | tar -C "$target_tree/$sub" -xf -
    return 0
  fi

  git -C "$target_tree" -c protocol.file.allow=always submodule update --init --depth 1 -- "$sub" >&2
}

run_bench_samples() {
  local tree=$1
  local label=$2
  local out_file=$3
  local zig_bin=${ZIG:-zig}
  local bench_args=(--json)
  if [ -n "$filter" ]; then
    bench_args+=("--filter=$filter")
  fi

  local build_log="$work_tmp/${label}-build.log"
  if ! (cd "$tree" && "$zig_bin" build bench "-Dbackend=$backend" -Doptimize=ReleaseFast -- --help >"$build_log" 2>&1); then
    cat "$build_log" >&2
    return 1
  fi

  : >"$out_file"
  local sample=1
  while [ "$sample" -le "$samples" ]; do
    local sample_log="$work_tmp/${label}-sample-${sample}.log"
    if ! (cd "$tree" && "$zig_bin" build bench "-Dbackend=$backend" -Doptimize=ReleaseFast -- "${bench_args[@]}" >"$sample_log" 2>&1); then
      cat "$sample_log" >&2
      return 1
    fi
    cat "$sample_log" >>"$out_file"
    sample=$((sample + 1))
  done
}

base_samples_file=$base_samples_input
head_samples_file=$head_samples_input

if [ -z "$base_samples_file" ]; then
  if ! git -C "$root" rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null; then
    echo "base revision does not exist: $base_ref" >&2
    exit 64
  fi

  base_dir="$work_tmp/base"
  git -C "$root" worktree add --detach "$base_dir" "$base_ref" >&2
  init_submodule_dir "$base_dir" vendor/quickjs
  init_submodule_dir "$base_dir" vendor/quickjs-ng

  base_samples_file="$work_tmp/base.jsonl"
  head_samples_file="$work_tmp/head.jsonl"

  echo "[bench-diff] running $samples sample(s) on BASE=$base_ref (backend=$backend, optimize=ReleaseFast)" >&2
  run_bench_samples "$base_dir" base "$base_samples_file"

  echo "[bench-diff] running $samples sample(s) on HEAD (backend=$backend, optimize=ReleaseFast)" >&2
  run_bench_samples "$root" head "$head_samples_file"
fi

compare_args=(
  --base-samples "$base_samples_file"
  --head-samples "$head_samples_file"
  --threshold "$threshold"
  --backend "$backend"
  --optimize ReleaseFast
  --cpu-model "$host_cpu"
  --os "$host_os"
  --arch "$host_arch"
  --baselines-dir "$root/bench/baselines"
)
if [ "$warn_only" = true ]; then
  compare_args+=(--warn-only)
fi
if [ -n "$baseline_file" ]; then
  compare_args+=(--baseline "$baseline_file")
fi
if [ "$no_auto_baseline" = true ]; then
  compare_args+=(--no-auto-baseline)
fi
if [ -n "$json_out" ]; then
  compare_args+=(--json-out "$json_out")
fi

node "$root/scripts/bench-diff-compare.mjs" "${compare_args[@]}"
