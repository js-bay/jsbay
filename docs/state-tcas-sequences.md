# state_tcas sequence diagrams

Each fixed `exhaust.play` story records `Picture` and `Observation` steps. The diagrams show these specific executions. The harness also explores other states.

## Diagrams

| Story | Golden | Harness |
| --- | --- | --- |
| Scheduler: outer task → checkpoint drain | [state-tcas-scheduler-task-checkpoint.md](state-tcas-scheduler-task-checkpoint.md) | `state_tcas_js_event_loop_harness.zig` |
| Driver: arm timer → advance/fire | [state-tcas-driver-timer-fire.md](state-tcas-driver-timer-fire.md) | `state_tcas_js_event_loop_driver_harness.zig` |
| Engine: Promise microtask before `setTimeout(0)` (phases + `trace=mt` note) | [state-tcas-engine-microtask-before-timer.md](state-tcas-engine-microtask-before-timer.md) | `state_tcas_engine_harness.zig` |

Each golden contains a `stateDiagram-v2` derived from observations and a `sequenceDiagram` showing calls between the Host and Scheduler, Driver, or Engine.

## Verify the checked-in diagrams

Run both targets from the repository root with `.state_tcas-update-pictures` absent. The tests compare generated diagrams byte for byte with the checked-in files. The first target checks the Scheduler and Driver stories. The second checks the Engine story.

```sh
zig build test-state-tcas -Dbackend=quickjs_ng -Dtest-filter="picture lock"
zig build test-state-tcas-engine -Dbackend=quickjs_ng -Dtest-filter="picture lock"
```

[CI](testing.md#ci) runs both unfiltered targets on Linux when `docs_only` is false and on macOS for `main` pushes and `full-ci` pull requests. The engine suite also includes the Engine story through `src/tests/all_tests.zig`.

## Regenerate

For an intentional change to a story, run these commands from the repository root and inspect the resulting diagram diff.

```sh
touch .state_tcas-update-pictures
zig build test-state-tcas -Dbackend=quickjs_ng --summary all
zig build test-state-tcas-engine -Dbackend=quickjs_ng --summary all
rm -f .state_tcas-update-pictures
```
