# JS Bay .NET SDK

`JsBay.Engine` is a thin .NET binding for the C API in `include/jsbay.h`. It uses the core submission queue and the host's owner-thread dispatcher. Create it on the thread that will run JavaScript, then call `Dispose` on that same thread.

Build `JsBay.Net` and load the platform-specific `jsbay` shared library from the same source revision. The [release workflow](../../docs/release.md) has no NuGet publication step. Deploy the managed assembly and matching native binary together, using the normal .NET native library search path.

```csharp
using JsBay;

using var engine = new Engine();
using var value = engine.Evaluate("6 * 7", "main.js");
Console.WriteLine(value.Number());
```

`Value` owns one native reference and implements `IDisposable`. Values passed to a `Bind` callback are borrowed: they cannot be disposed or kept after the callback returns. Use `Retain()` inside the callback when a value must escape. A JavaScript throw becomes `JsException`; its `Value` is the original thrown value and must also be disposed.

When only display text is needed, `JsException.DescribeAndClose()` reads and consumes that original value. It keeps embedded NUL and Unicode, and returns `"JavaScript exception"` after a second JavaScript throw from coercion while closing both values. `TryDescribe()` remains non-consuming for callers that retain the original value. Wrong-thread, borrowed, and stale-value failures are still reported as `JsBayException`.

```csharp
try
{
    using var result = engine.Evaluate("throw new Error('example')");
}
catch (JsException error)
{
    Console.Error.WriteLine(error.DescribeAndClose());
}
```

Values created inside a `Bind` callback are released automatically when the callback ends. Return one directly; do not dispose it before returning.

For batched turn execution and zero-boxing host callbacks, use `engine.WithTurn(scope => ...)` (`Action<TurnScope>` or `Func<TurnScope, T>`), `engine.CreateKey(name)` (`PropertyKey`, `IDisposable`), and `engine.BindLocal(name, (scope, thisValue, args) => ...)`. Inside `TurnScope`, `ulong` local values represent inline primitives (`TurnScope.Undefined`, `Null`, `False`, `True`, `Bool`, `Int32`, `Number`, `TryAsNumber`) or frame-scoped values valid until `Rewind(mark)` or scope exit. Use `Mark()` / `Rewind(mark)` inside loops, `Escape(value)` to promote a local to a parent scope, `Import(Value)` to import an owned or borrowed `Value`, `Retain(ulong)` to promote a local to a persistent `Value`, and `PropertyKey` overloads of `Get`, `Set`, `Has`, and `Delete` for repeated property access. `TurnScope` also exposes `Global()`, `Evaluate`, `NewObject`, `NewArray`, `NewString`, `NewError`, `NewJson`, `NewArrayBuffer`, `Kind`, `ToBool`, `ToNumber`, `ToString`, `ToJson`, `CopyBuffer`, `Get`/`Set` by `uint` index, `Keys`, `InstanceOf`, and `Call`.

`BindSync` is for a system request that must look synchronous to JavaScript while its work completes on another thread. Its starter receives borrowed `SyncCall` values and a thread-safe `SyncCompletion`; schedule the native work, return immediately, then call `ResolveString`, `ResolveBytes`, or `Reject` once. The completion token accepts only copied bytes and has no `Value`, so it is safe to pass to a thread-pool task. It is intentionally unsuitable for work that needs the owner thread's event loop to make progress.

`PostScript` and `PostFence` submit directly to the core FIFO and report completed, exception, or cancelled after their checkpoint. `BeginShutdown` followed by `PostFence(true, ...)` drains accepted work, and `GetShutdownStatus` reports the core phase. `Cancel` is scoped to the engine handle captured at construction, so a stale handle cannot cancel a later engine. `SetExecutionBudget` bounds one entry; `SetExecutionTimeLimit` and `SetMemoryLimit` retain their instance-wide meanings.

Owner-thread observability: `GetMemoryUsage()`, `RunGc()`, and `SetEventHandler`. `CreateOnBackground` is a thin `Task.Run` helper — prefer a dedicated owner thread with a real `SynchronizationContext` for production timers. Same-process native faults still kill the host; see `docs/host-isolation.md`.

`Engine.RequestInterrupt()`, `Engine.StopLoop()`, `Engine.BeginShutdown()`, `Engine.GetShutdownStatus()`, and `Engine.Cancel()` are safe from a non-owner thread. `Dispose`, evaluation, conversion, binding, values, and inspector calls are owner-thread operations. Construction attaches the event loop only to a custom current `SynchronizationContext` whose `Post` implementation always dispatches asynchronously to the creating thread and remains available until `Dispose`; a rejected dispatch or a callback on another thread puts the loop into `LoopFailed`, which the creating thread observes on its next engine operation. A context that only inherits the base `SynchronizationContext.Post` implementation has no fixed owner thread, so use `RunLoop()` on the creating thread instead. The SDK does not declare finalizers because finalizer threads cannot satisfy that rule; use `using` or call `Dispose` explicitly.

Choose the backend when building the native library.

The repository consumer test is `tests/dotnet-sdk/run.sh quickjs_ng` or `tests/dotnet-sdk/run.sh jsc`. Set `DOTNET` when the SDK executable is outside `PATH`, and `JSBAY_DOTNET_ARTIFACTS` to choose the build-artifact directory. It builds the selected shared library and uses the platform native-library search path for that one process.

The managed quality checks use .NET SDK 8.0.426, pinned by the root `global.json`. Run `scripts/quality/dotnet-style.sh check` and `scripts/quality/dotnet-lint.sh check` from any directory; replace `check` with `fix` to apply available Roslyn fixes. Both commands cover the SDK and external consumer, including test-hook code. `self-test` checks each gate against a deliberately invalid temporary source and verifies that fixing twice leaves it unchanged. The lint gate also builds with recommended .NET 8 analyzers and treats warnings as errors, including rules without an automatic fix. Set `DOTNET` when the executable is outside `PATH`.

## UTF-8 script sources

`Evaluate` and `PostScript` accept `string` or `ReadOnlySpan<byte>`. Only the selected span is used; the span is pinned for the native call. Bytes are passed directly without decoding to a host string. Empty sources are valid; malformed or truncated UTF-8 is rejected. Embedded NUL does not terminate the source. `PostScript` copies source bytes before returning, so the caller may reuse the buffer immediately. String and byte sources with identical UTF-8 contents share cache entries when caching is supported.

```csharp
ReadOnlySpan<byte> source = new byte[] { 52, 48, 43, 50 };
using var value = engine.Evaluate(source);
bool accepted = engine.PostScript(source);
```
