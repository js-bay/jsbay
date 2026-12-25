# Documentation

Public declarations are in [the C header](../include/jsbay.h). These guides explain behavior, ownership, and operating limits that signatures alone cannot show.

## Integrate JS Bay

- [Embedding](embedding.md): choose a backend and use Zig, C, or an SDK.
- [Public API contract](api-contract.md): ownership, turns, local scopes, status codes, callbacks, and lifecycle.
- [Public C ABI reference](c-abi-reference.md): generated catalog of opaque handle types, public enumerations, capability and call flags, structs, and exported C functions.
- [Runtime limits](runtime-limits.md): memory, execution, and admission limits.
- [Native asynchronous calls](native-async.md) and [synchronous native calls](native-sync.md).
- [Node.js SDK](../sdk/node/README.md): build, value conversion, asynchronous evaluation, and host callbacks.
- [Inspector](inspector.md): CDP setup, compatibility, and Safari inspection.
- [Host isolation](host-isolation.md): thread, process, and worker boundaries.

## Develop and maintain

- [Testing](testing.md): local checks, CI coverage, and test limitations.
- [Architecture](architecture.md): package boundaries, runtime model, and source placement.
- [Architecture findings](architecture-findings.md): design research and implementation constraints.
- [Performance](performance.md): benchmark methodology and cache policy.
- [QuickJS upgrades](quickjs-upgrade.md): update process for the supported upstreams.
- [Release](release.md): release checks and packaging.
- [State harness diagrams](state-tcas-sequences.md) and [TLA+ trace replay](state-tcas-tla.md).

## Experimental and platform status

- [Capability matrix](capability.md): Escargot, Hermes, JSVM, and V8 coverage compared with QuickJS and JSC.
- [Production gaps](production-gaps.md) and [adversarial review](adversarial-review.md): known limitations of experimental and target-specific backends.
- [Upstream known issues](upstream-known-issues.md): tracked upstream behavior.
- [Android box status](android-box-status.md): experimental backend smoke-build notes.
