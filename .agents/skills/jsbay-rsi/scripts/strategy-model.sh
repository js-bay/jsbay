#!/usr/bin/env bash
# Documented detection model for the CommonJS strategy prototype.
# smoke: public-package tests only; loader: cjs loader tests; full: the entire package suite.
# Cycle 3 explicit model change: the public-package test includes dirnameOf("\\a.js"),
# so smoke detects the train_root (root-separator) mutation. This is intentional and
# must stay consistent with the mock zig in test-evolve.sh and with real zig.
# This file is not used by evolve.sh promotion. It is the contract for mock and real agreement.
set -euo pipefail

strategy_model_result() {
    local case_name=$1 strategy=$2
    local root=0 registry=0 bare=0
    case "$case_name" in
        train_root) root=1;;
        train_registry) registry=1;;
        train_bare) bare=1;;
        *) printf 'unknown case %s\n' "$case_name" >&2; return 1;;
    esac
    case "$strategy" in
        smoke)
            # Public-package tests include dirnameOf("\\a.js"), which exercises i==1.
            if (( root )); then printf 'detected\n'; else printf 'missed\n'; fi
            ;;
        loader)
            if (( root || bare )); then printf 'detected\n'; else printf 'missed\n'; fi
            ;;
        full)
            if (( root || registry || bare )); then printf 'detected\n'; else printf 'missed\n'; fi
            ;;
        *)
            printf 'unknown strategy %s\n' "$strategy" >&2
            return 1
            ;;
    esac
}
