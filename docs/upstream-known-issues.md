# Upstream known issues

Record QuickJS and QuickJS-NG defects here and link the upstream issue when available. Leave `vendor/` unchanged.

## QuickJS-NG retains an extra atom after an out-of-memory sweep

The [host API sweep](../src/tests/oom_sweep_tests.zig) warms up the engine, runs garbage collection, and records a baseline. It then exercises host APIs with progressively tighter heap limits, lifts each limit, and checks that the engine still works. After the final collection, QuickJS-NG can report one extra allocation and one extra atom (`malloc_count` and `atom_count` each increase by one). The live object count stays at baseline. Classic QuickJS returns to the baseline allocation count even when its atom count rises.

Run the same sweep on both backends.

```sh
zig build test-engine -Dbackend=quickjs_ng -Dtest-filter='oom sweep: host APIs'
zig build test-engine -Dbackend=quickjs -Dtest-filter='oom sweep: host APIs'
```

Compare the `settled` and `after` memory snapshots in the test to see the counts. The test requires an exact `obj_count` match. If `malloc_count` changes, the increase must equal the growth in `atom_count`. The observed one-atom difference passes this check.
