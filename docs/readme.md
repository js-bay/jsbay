# Documentation

Public declarations are in [the C header](../include/jsbay.h). These guides explain behavior, ownership, and operating limits that signatures alone cannot show.

## Integrate JS Bay

- [Migration to 0.2.0](migration-0-2.md)
- [Embedding](embedding.md): choose a backend and use Zig, C, or an SDK.
- [Public API contract](api-contract.md): ownership, turns, local scopes, status codes, callbacks, and lifecycle.
- [Public C ABI reference](c-abi-reference.md): generated catalog of opaque handle types, public enumerations, capability and call flags, structs, and exported C functions.
- [Runtime limits](runtime-limits.md): memory, execution, and admission limits.
- [Native asynchronous calls](native-async.md) and [synchronous native calls](native-sync.md).
- SDK guides for [Android](../sdk/android/README.md), [Apple](../sdk/apple/README.md), [.NET](../sdk/dotnet/README.md), [Harmony](../sdk/harmony/README.md) and [Node.js](../sdk/node/README.md).
- [SDK quality requirements](../sdk/QUALITY.md)
- [Inspector](inspector.md): CDP setup, compatibility, and Safari inspection.
- [Host isolation](host-isolation.md): thread, process, and worker boundaries.

## Develop and maintain

- [Testing](testing.md): local checks, CI coverage, and test limitations.
- [Architecture](architecture.md): package boundaries, runtime model, and source placement.
- [Performance](performance.md): benchmark methodology and cache policy.
- [QuickJS upgrades](quickjs-upgrade.md): update process for the supported upstreams.
- [Release](release.md): release checks and packaging.
- [State harness diagrams](state-tcas-sequences.md) and [TLA+ trace replay](state-tcas-tla.md).

## Experimental and platform status

- [Capability matrix](capability.md) for all seven backends.
- [Production gaps](production-gaps.md) for Escargot and Hermes.
- [Upstream known issues](upstream-known-issues.md): tracked upstream behavior.
- [Android x86_64 builds](android-box-status.md) for experimental backends.
