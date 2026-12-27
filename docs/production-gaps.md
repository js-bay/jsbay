# Escargot and Hermes production gaps

Escargot and Hermes are experimental. The [capability matrix](capability.md) describes available operations. These limits affect hosts that depend on cancellation, thread handoff, prompt resource release or portable builds.

## Runtime limits

| Area | Escargot | Hermes |
| --- | --- | --- |
| Running scripts | No public mid-script interrupt hook. A stop request can take effect at a job or host boundary. | Stop and destroy can interrupt execution through `asyncTriggerTimeout`. A user interrupt cannot. |
| Heap limits | No creation option or runtime setter. | Set `GCConfig.MaxHeapSize` at creation through `max_heap_size` or `-Dhermes-max-heap`. |
| Memory reporting | Total and heap sizes are estimates. | Allocated bytes and heap size are estimates. |
| Finalizers | Finalizes remaining external values, weak references and native handles at teardown. | Finalizes remaining external values, weak references and native handles at teardown. |

For both backends, Zig `setMemoryLimit` returns the Boolean `false`. C `jsbay_engine_set_memory_limit` returns the `jsbay_status_t` value `JSBAY_UNSUPPORTED`. Neither backend advertises `JSBAY_CAP_INTERRUPT_DEADLINE`.

With a typed error observer registered, Zig `requestInterrupt` returns `true` and C `jsbay_engine_request_interrupt` returns `JSBAY_OK` to stop pending job drains and asynchronous error delivery. Hermes also requires non-cooperative execution. Otherwise the results are `false` and `JSBAY_UNSUPPORTED` for a live instance.

Hermes can retain a timeout after a lifecycle interrupt. The runtime drains that timeout or rearms the watchdog when a stop is pending. Host callback exit paths must preserve this handling so a later evaluation does not inherit the timeout.

## Host integration

- Keep Escargot context access and host installation on the creating thread. Moving the context to another thread can crash during string handling or garbage collection. Destroying an instance from a host callback during direct evaluation can abort in the garbage collector. Defer destruction until evaluation returns.
- Both backends support native handle methods. Hosts that need prompt cleanup should release resources explicitly. Garbage collection does not guarantee prompt external, weak or native handle finalization.
- The local binding path uses `spikeInstallEx` in `src/abi/api_bind.zig`. When a host callback throws a message through `escargot_throw` or `hermes_throw`, the bridge receives the message without a separate error kind. On Linux, Hermes host exceptions cross `libhermes_bridge.so` and require compatible `libstdc++` and `libgcc_s` runtimes in the bridge and Hermes VM.
- Hermes implements `ArrayBuffer.transfer` by copying and detaching the source. Its reported `byteLength` can remain nonzero after detachment. `ArrayBuffer.resize` is unavailable.
- Hermes transforms ES modules into CommonJS. Its async wrapper handles top-level `await`, but some import attributes are unsupported. Bytecode error stacks can omit the source filename. Both backends load CommonJS from source.

## Build and distribution

Initialize the pinned submodules recursively. A fresh checkout needs generated install prefixes. Rebuild the affected prefix after changing the source revision, bridge, debugger patches or build configuration. The rebuild scripts can patch the source trees in place.

```sh
git submodule update --init --recursive vendor/escargot vendor/hermes
./scripts/rebuild-icu-prefix.sh
./scripts/rebuild-escargot-install.sh
./scripts/rebuild-hermes-install.sh
```

Escargot needs threading enabled. The Linux rebuild uses pthread-key TLS and the GNU2 TLS dialect. The Zig link includes `escargot_bridge.o` from the Escargot prefix. Hermes needs ICU and a shared bridge. On Linux, set `JSBAY_LIBSTDCXX` to the compatible static archive and `JSBAY_ICU_LIB_DIR` to the ICU library directory.

```sh
zig build test-engine -Dbackend=escargot -Dlibstdcxx="$JSBAY_LIBSTDCXX"
zig build test-engine -Dbackend=hermes -Dlibstdcxx="$JSBAY_LIBSTDCXX" -Dicu-lib-dir="$JSBAY_ICU_LIB_DIR"
```

Mainline CI omits these backend builds. Check the target configuration separately, including callback teardown and buffer transfer. Experimental backend pass counts exclude skipped tests, so inspect each skip and its reason before treating the counts as full ABI coverage. Examples include Escargot destroy cases and Hermes buffer resize cases. See [Android x86_64 builds](android-box-status.md) for NDK linking and [Inspector](inspector.md) for debugging. JSVM offers limited CDP inspection without execution debugging.

Before distributing linked artifacts, verify the LGPL terms for the pinned Escargot revision and check the Hermes and ICU licenses. Include the required license texts and notices and account for the chosen link mode.
