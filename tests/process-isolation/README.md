# Process isolation harness

The harness runs `libjsbay` in a child process, triggers a native fault, and checks that the parent survives. A host running the engine in its own process shares the crash. See [host isolation](../../docs/host-isolation.md).

## Host (Linux / macOS)

```sh
bash tests/process-isolation/run.sh
```

## Android device (Zig abort ≠ parent death)

The script builds a test-only ARM64 `libjsbay.so` in a separate output directory, links `harness.c`, and runs the parent and child on the device under `/data/local/tmp`. Keep the fault-injection library out of `build-android/jniLibs`.

```sh
ADB=/path/to/adb ADB_SERVER_PORT=5037 ANDROID_HOME=/path/to/sdk \
  ANDROID_SERIAL=<device-serial> \
  bash tests/android-sdk/run-process-isolation-device.sh
```

Set `SKIP_FAULT_BUILD=1` to reuse a fault-injection library under `JSBAY_ANDROID_FAULT_OUT` when one exists. The default directory is `/tmp/jsbay-android-fault-injection/jniLibs`.

## iOS Simulator

```sh
JSBAY_IOS_SIM_UDID=<booted-simulator-udid> \
  bash tests/apple-sdk/run-process-isolation-sim.sh
```

The script targets an ARM64 iOS Simulator. It omits `-Dapple-package`, which is incompatible with fault injection.

## Harmony device

```sh
HDC=/path/to/hdc HDC_SERIAL=<device-serial> OHOS_SDK_NATIVE=/path/to/ohos-sdk/native \
  bash tests/harmony-sdk/run-process-isolation-device.sh
```

The script builds and pushes an OpenHarmony ARM64 executable. SELinux may block execution from the shell. A `SKIP` result leaves process isolation unverified.

## Rules

Build only the child’s test archive or shared library with `-Dfault-injection=true`. Fault injection defaults to off. Never enable it in `build-android.sh`, `build-apple.sh`, or any published package. The build rejects its use with `-Dapple-package`.

## Extreme modes (test-only fault-injection)

```bash
# Host: baseline + 20 harness loops + abort×32/segfault×32 + parallel abort×24
bash tests/process-isolation/run-extreme-host.sh

# Harness CLI (linked against -Dfault-injection=true):
./process_isolation_harness                  # abort + segfault + healthy
./process_isolation_harness --storm 32       # sequential storms
./process_isolation_harness --storm-parallel 24
```

Device extreme runners are `tests/android-sdk/run-extreme-device.sh`, `tests/apple-sdk/run-extreme-sim.sh`, and `tests/harmony-sdk/run-extreme-hap.sh`.
