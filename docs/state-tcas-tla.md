# TLA+ specification lock and ITF trace replay

The `state_tcas.tla` integration checks that generated scheduler declarations match the checked-in model, replays positive execution traces against the Scheduler harness, and rejects invalid counterexample traces.

## Overview

The scheduler harness uses [`state_tcas` v0.3.1](../build.zig.zon) for two checks.
1. **Specification lock (`state_tcas.tla.lock`)**: Checks that action names, state names, and configuration limits generated from Zig types match the checked-in TLA+ model (`src/tests/tla/scheduler_model.tla`).
2. **Trace replay (`state_tcas.tla.replayJsonTrace` / `replayJsonTraceWithOptions`)**: Replays traces written in Apalache's Informal Trace Format (ITF) against the `js_event_loop.Scheduler` harness (`SchedulerTlaContext`). Replay reports whether an action is allowed (`error.ActionNotEnabled`) and whether the resulting values match the trace (`error.TraceDiverged`).

## Formal Specifications and Traces

| Artifact | Type | Description | Harness |
| --- | --- | --- | --- |
| [scheduler_model.tla](../src/tests/tla/scheduler_model.tla) | TLA+ Module | Locked declarations for JS event loop Scheduler vocabulary and bounds | `src/tests/state_tcas_tla_harness.zig` |
| [scheduler_spec.tla](../src/tests/tla/scheduler_spec.tla) | TLA+ Specification | State machine specification extending `scheduler_model` with safety invariants | `src/tests/state_tcas_tla_harness.zig` |
| [scheduler.cfg](../src/tests/tla/scheduler.cfg) | TLC Configuration | Model checker configuration asserting TypeOK and consistency invariants | Manual TLC only (not run in CI) |
| [scheduler_task_checkpoint_trace.json](../src/tests/tla/scheduler_task_checkpoint_trace.json) | Positive ITF Trace | Replay of canonical task execution followed by microtask checkpoint drain | `src/tests/state_tcas_tla_harness.zig` |
| [scheduler_sync_wait_lifecycle_trace.json](../src/tests/tla/scheduler_sync_wait_lifecycle_trace.json) | Positive ITF Trace | Replay of synchronous native wait entry and exit lifecycle | `src/tests/state_tcas_tla_harness.zig` |
| [scheduler_sync_wait_rejection_trace.json](../src/tests/tla/scheduler_sync_wait_rejection_trace.json) | Negative ITF Trace | Counterexample verifying queued task execution rejection during synchronous wait | `src/tests/state_tcas_tla_harness.zig` |
| [scheduler_checkpoint_sync_wait_rejection_trace.json](../src/tests/tla/scheduler_checkpoint_sync_wait_rejection_trace.json) | Negative ITF Trace | Counterexample verifying microtask drain rejection during sync wait within checkpoint | `src/tests/state_tcas_tla_harness.zig` |

## Regenerating Golden Specifications

If vocabulary or configuration constants intentionally change, update the locked specification from the repository root.

```sh
touch .state_tcas-update-tla
zig build test-state-tcas -Dtest-filter="lock"
rm -f .state_tcas-update-tla
```

## Running Verification

Run the standalone harnesses for the TLA+ lock, trace replay, and explore checks. Run the engine harnesses separately for host dispatch and JavaScript queues.

```sh
zig build test-state-tcas
zig build test-state-tcas-engine
```

To run exclusively the TLA+ harness:

```sh
zig build test-state-tcas -Dtest-filter="state_tcas tla:"
```

## CI Scope and Known Gaps

Linux CI runs `check-state-tcas-explore-gates`, `test-state-tcas`, and `test-state-tcas-engine` when `docs_only` is false. macOS runs all three on `main` pushes and `full-ci` pull requests. **TLC and Apalache are not run in CI.** The `state_tcas` suite validates `scheduler_model.tla` declaration locks, `scheduler_spec.tla` syntax/extends checks, static ITF trace replay, and bounded DFS state-space exploration in Zig (including the opaque-handle generation/admission/teardown lifecycle model in `src/tests/state_tcas_handle_lifecycle_harness.zig`).

Run TLC or Apalache manually to check the model.

- Scheduler configuration bounds in `scheduler_model.tla` (`max_microtasks`, `max_queued_tasks`, `max_sync_depth`) are harness-local constants rather than imported from production scheduler limits.
- No formal models yet exist for `Ref`/`WeakRef`/`Rooted` ownership, async/sync native-call cancellation, or Inspector attach/pause/drain transitions.
