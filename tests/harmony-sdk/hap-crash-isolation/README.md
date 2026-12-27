# JS Bay CrashIsolation HAP

This HAP runs `tests/harmony-sdk/CrashIsolation.ets` and its Worker against the Harmony SDK HAR on a physical device.

## Prerequisites

Set the DevEco and OpenHarmony toolchain paths in your environment.

```bash
export PATH="$DEVECO_NODE_BIN:$PATH"   # DevEco tools/node/bin
export NODE_HOME=...                  # DevEco tools/node
export DEVECO_SDK_HOME=...            # DevEco Contents/sdk
export NODE_PATH=...                  # optional ohpm global modules
export OHOS_SYSROOT=...               # ohos-sdk native sysroot
export HVIGORW=...                    # hvigorw
export OHPM=...                       # ohpm
```

Copy `local.properties.example` to `local.properties` and set `sdk.dir` to the DevEco SDK. Configure signing in DevEco under Project Structure → Signing Configs. Keep certificate paths, keystore paths, and passwords out of `build-profile.json5`.

The authoritative `CrashIsolation.ets` and `CrashIsolationWorker.ets` files live under `tests/harmony-sdk/`. Running `build-crash-isolation-hap.sh` (or `bash tests/harmony-sdk/stage-crash-isolation-sources.sh` standalone) creates the target directories and copies them into `entry/src/main/ets/{pages,workers}/` before opening this HAP in DevEco Studio.

## Build / run

```bash
bash tests/harmony-sdk/build-crash-isolation-hap.sh
HDC=/path/to/hdc HDC_SERIAL=<device-serial> bash tests/harmony-sdk/run-extreme-hap.sh
```

Hilog markers: `JSBAY_CRASHISO_PASS`, `PASS: harmony crash-isolation harness complete`.

The Worker cases exercise engine cleanup in the same process. A native abort would terminate that process, so these cases cannot prove process isolation. The product HAP must exclude `jsbay_test_trigger_native_fault`. The separate `ProbeAbility` logs `JSBAY_PROBE_SKIP` and exits without injecting a fault. To test whether a parent survives a child abort, use the [process isolation harness](../../process-isolation/README.md)absent.
