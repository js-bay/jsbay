# js_event_loop

JavaScript scheduling on `zev`. Depends on `zev` and the Zig stdlib; no JS engine or host API bindings here.

## Driver ↔ zev

`Driver` owns the native `zev.Loop`, which supplies the clock, waits, timers, notifications, and native callback dispatch.

- dispatch: `dispatchEventsLimited`; optional `dispatch_budget` / `dispatch_time_budget_ms` (`null` = unlimited)
- `Driver.now` → `Loop.nowMs`
- test helpers (`Driver.testing`; there is no separate `test_now` clock):
  - `runOnce` runs one normal scheduler turn, including its checks. Use it in `state_tcas` exploration when an action must dispatch queued native callbacks.
  - `advance` moves the virtual clock forward to the supplied time, then runs one normal scheduler turn. If the supplied time is older than the current time, the clock stays where it is.
  - `setNow` sets or advances the virtual clock without running a turn. It accepts the first value, the current value, or a later value, but returns `error.ClockRewind` for an earlier value.
  - `clampNow` changes only the clock, setting it to the later of its current value and the supplied time. Use it for clock-only actions that may receive stale timestamps.
  - `dispatchEventsUngated` moves the virtual clock to the later of its current value and the supplied time, then calls `Loop.dispatchEventsLimited` without checking whether scheduling is suspended, a `SyncWait` or earlier failure is active, `before_turn` declines the turn, the stop hook requests a stop, or another turn/task/checkpoint is still running. An older timestamp leaves the clock unchanged and does not return `ClockRewind`. Reserve this helper for tests that need to bypass these checks; do not use it as a `state_tcas` exploration action. `dispatchEvents` is a compile-time error; use `runOnce` or `advance` for normal turns, or choose `dispatchEventsUngated` only when intentionally bypassing those checks.
- Pending `Notifier` notifications are coalesced by `zev`, so several notifications can produce one callback. When `Notifier.notify()` accepts a notification, it also asks an attached host to schedule a drive callback. Starting a timer does the same. A successful `Timer.cancel()` calls `wake()`, which wakes a blocking driver and schedules an attached host callback unless scheduling is suspended.
- `run` and `runFor` call `beginRun` / `endRun` so notifications made by the driving thread do not wake that same thread unnecessarily, matching `Loop.run`.
- With a virtual clock, `run` and `runFor` wait for an external wake instead of sleeping for a virtual timer or timeout delay. After advancing the virtual clock, call `wake` so the driver checks timers and the `runFor` deadline again.

`run` / `runFor` drive on a dedicated thread. `attach` drives on a platform-owned thread. Callers do not pump turns, sample clocks, or compute deadlines.

## Attach / suspend

The platform supplies coalescing async `Host.schedule` and reusable `Host.cancel`. Both may run on any thread. The platform invokes the drive callback on the owner thread (`runAttached` under the engine lease). Driver schedules its next callback after each turn, wakes early on timer/notify, idle otherwise. `detach` on the owner thread before releasing the runtime; it waits for in-flight Host schedule/cancel so the Host may free `context` only after that cancel returns. Blocking `run` and attached driving are mutually exclusive.

`suspendScheduling` / `resumeScheduling` pause turns and Host schedules without detaching or clearing timers/tasks (Hide/Show). Soft `Host.cancel` must stay reusable; hard teardown belongs to detach/destroy.

`requestStop` ends the active blocking run; when none is active it applies to the next run and is consumed by the run that ends. `attach` discards a prior idle stop. While attached it freezes platform driving until `detach` + later `attach`.

## Handles

`Timer` / `Notifier` are Driver wrappers. Init with a Driver; schedule absolute or relative times; notify from another thread. Do not touch `zev.Loop` directly.

## Scheduler

The Scheduler chooses queued JavaScript work and controls when microtasks run. It does not start queued work during a synchronous native wait or while another task or microtask checkpoint is active. A host, native-dispatch, TSFN, or timer callback returns before its microtask checkpoint begins; microtasks created by that checkpoint drain before the next queued task.

## SyncWait / native_sync

A synchronous native call holds `SyncWait` from the host start callback until it receives a result or exception. Other threads may enqueue work and complete the call, but the waiting owner thread does not run JavaScript or microtasks. `native_sync` delivers bytes to that thread through `zev.Condition`; the result does not need a JavaScript task.

Use one owner thread for `start`, reading the request, `wait`, and `finish`. Read the bytes before calling `finish`, which must be called once. If the deadline is shortened after completion but before `wait` returns, the call can still time out; deadline changes after `wait` returns do not replace the delivered result. Completion, cancellation, and instance-wide deadline changes may run on other threads.

## host_wake

`host_wake` lets engine components notify a Driver when host work is ready. Application code should use `Driver.run`, `runFor`, or `attach` instead of installing wake callbacks or manually driving dispatch. `set` installs or replaces the callback; `drop` removes it. Both wait for any callback already running for that instance to return, so concurrent changes take effect in the order their callers reacquire the registry lock. Do not call `set` or `drop` from a wake callback.

## Ownership / turns

The host supplies callbacks to call JavaScript, report exceptions, and drain engine jobs. Finish those callbacks while the runtime is still alive. The owner thread accesses Scheduler state; native completion and notification registries synchronize their own cross-thread access. The root engine controls when work may enter or destroy the runtime and owns values kept by timer and dispatch adapters. `zev` owns the native timer heap.

Each turn collects ready native callbacks, runs at most one JavaScript task, then drains its microtasks. Task selection rotates among host scripts, native dispatch, TSFN callbacks, and due timers to keep a continuously ready source from starving the others. FIFO order is preserved within each source; order between sources is unspecified. A host `nextTick` must enqueue a later task, not a Promise microtask or Node `process.nextTick`. This package does not implement the full HTML or Node.js event loop.

JSC runs Promise reactions inside the VM; QuickJS-family exposes an explicit job drain. The engine adapter enforces controllable task/checkpoint boundaries and tests the contract on all three backends.

## Test

```sh
zig build test
```

This package tests scheduling, native waits, and notifications without a JavaScript engine. The root suite tests ordering and lifecycle with real engines. Root `zig build test` also runs this package's tests and forwards `-Dtest-filter`.

The root `state_tcas` harness explores live `Driver` and `ActiveEngine` instances by recording actions and running `dfs` or `dfsKeyed`; it does not use a cloned model or breadth-first search. Exploration actions use `runOnce`, `advance`, `setNow`, or `clampNow`, so native callbacks still pass through normal scheduler checks. `dispatchEventsUngated` is reserved for tests of cases those checks prevent. See the `state_tcas` package's `docs/harness.md` and `scripts/check-state-tcas-explore-gates.sh`.
