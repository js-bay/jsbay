#!/usr/bin/env bash
# Stage authoritative CrashIsolation ArkTS sources into the HAP tree for fresh clones or DevEco Studio.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HAP_ROOT="${1:-$ROOT/tests/harmony-sdk/hap-crash-isolation}"

mkdir -p "$HAP_ROOT/entry/src/main/ets/pages" "$HAP_ROOT/entry/src/main/ets/workers"
cp "$ROOT/tests/harmony-sdk/CrashIsolation.ets" "$HAP_ROOT/entry/src/main/ets/pages/CrashIsolation.ets"
cp "$ROOT/tests/harmony-sdk/CrashIsolationWorker.ets" "$HAP_ROOT/entry/src/main/ets/workers/CrashIsolationWorker.ets"
