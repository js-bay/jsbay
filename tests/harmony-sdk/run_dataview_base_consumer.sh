#!/usr/bin/env bash
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
export HARMONY_BRIDGE_SOURCE="$repo_root/tests/harmony-sdk/dataview_base_consumer.cpp"
exec bash "$repo_root/tests/harmony-sdk/run_native_consumer.sh"
