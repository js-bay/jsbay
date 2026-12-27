# zev

`libs/zev` is the local JS Bay adapter over [wake_loop v0.1.0](https://github.com/js-bay/wake_loop/tree/v0.1.0). The dependency provides waiting, wakeups, timers and callback dispatch. The [JavaScript scheduler](../js_event_loop/readme.md) decides which JavaScript task runs next.

## Integration

Use Zig 0.17.0 and add the local package to `build.zig.zon`.

```zig
.dependencies = .{
    .zev = .{ .path = "libs/zev" },
},
```

In `build.zig`, import the module into the consumer.

```zig
const dep = b.dependency("zev", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zev", dep.module("zev"));
```

The adapter links libc on non-Windows targets. It forwards the target, optimization mode, ThreadSanitizer setting and OpenHarmony sysroot to `wake_loop`.

## Public API

| Export | Purpose |
| --- | --- |
| `Loop` | Run callbacks, wait for work and query the next wakeup. |
| `Notifier` | Request a callback from another thread. |
| `Timer` | Schedule a callback against the loop clock. |
| `Waiter`, `Generation` | Wait for a signal and track wakeups. |
| `Mutex`, `Condition` | Synchronize shared state. |
| `monotonicMilliseconds()` | Read `wake_loop.monotonicMs()`. |
| `sleepMilliseconds(ms)` | Call `wake_loop.sleepMs(ms)`. |
| `realtimeMilliseconds()` | Read wall-clock milliseconds since the Unix epoch. |
| `ios_stdlib_overlay` | Prepare a Zig standard-library overlay for iOS builds. |

The loop and synchronization types are direct aliases. See the pinned dependency for their full contracts. Use `loop.nowMs()` for deadlines so timers follow the loop's clock.

## Notifications and timers

Create the loop with a caller-provided allocator. Keep handles and callback context alive until the handles close. Stop producers before releasing their handles.

```zig
const zev = @import("zev");

fn onNotify(_: ?*anyopaque, _: *zev.Notifier) void {}

fn notifyOnce(allocator: @import("std").mem.Allocator) !void {
    const loop = try zev.Loop.create(allocator);
    defer loop.destroy();

    var notification: zev.Notifier = .{};
    notification.open(loop, null, onNotify);
    defer notification.close();

    if (notification.notify()) loop.dispatch(.{});
}
```

Pending notifications can coalesce into one callback. For a timer, call `timer.open(loop, context, callback)`, arm it with `try timer.startAt(deadline_ms)` and close it before destroying the loop.

## Driving from a host

Use `try loop.run(.{})` for a blocking run. An external blocking driver can claim the loop and dispatch ready work with a callback and time budget.

```zig
if (!loop.enterDrive()) return error.AlreadyRunning;
defer loop.leaveDrive();

loop.dispatch(.{ .max_callbacks = 64, .max_ms = 2 });
```

After dispatch, inspect `loop.nextWake()` to decide when to drive again.

- `.ready` means work is ready now.
- `.at` carries an absolute deadline in loop milliseconds.
- `.idle` means there is no scheduled deadline.

## Package checks

Run these commands from `libs/zev` on a native target.

```sh
zig build test
zig build stress
zig build test -Dtsan=true
zig build stress -Dtsan=true
```

`-Dtsan=true` enables ThreadSanitizer for the tests and stress executable and forwards the option to `wake_loop`. For cross-target stress builds, supply `-Dandroid-ndk-clang` on Android or `-Dohos-clang` and `-Dohos-sysroot` on OpenHarmony. See the [platform test guide](platform-test/readme.md) for device runs.
