#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

for script in \
    scripts/rebuild-hermes-install.sh \
    scripts/rebuild-hermes-android-install.sh \
    scripts/check-hermes-promise-tracker-generation.sh; do
    if grep -En '(^|[;&|[:space:]])sh[[:space:]]+"\$[^\"]*gen-promise-internal-bc\.sh"' "$ROOT/$script"; then
        echo "${script} must invoke the Hermes bytecode generator with Bash" >&2
        exit 1
    fi
done

grep -Eq 'bash "\$SRC/utils/gen-promise-internal-bc\.sh"' "$ROOT/scripts/rebuild-hermes-install.sh"
grep -Eq 'bash "\$SRC/utils/gen-promise-internal-bc\.sh"' "$ROOT/scripts/rebuild-hermes-android-install.sh"
grep -Eq 'bash "\$WORK/utils/gen-promise-internal-bc\.sh"' "$ROOT/scripts/check-hermes-promise-tracker-generation.sh"
echo 'PASS Hermes generator uses Bash at every entry point'
