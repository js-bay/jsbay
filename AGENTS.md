# Agent and contributor rules

## Privacy

This source tree is intended for public release. Never put these in tracked files, file names, identifiers, comments, docs, CI config, tests, examples, or commit/PR text:

- private downstream product names, internal codenames, or partner project labels;
- host-platform private namespaces: proprietary global objects, partner SDK entry points, or host-app runtime APIs that identify a specific product;
- attribution comments that name comparison or inspiration projects or their private test suites;
- private network addresses and hostnames (VPN/mesh, LAN, `*.local`);
- personal data: real names, emails, local paths such as `/Users/<name>/…`;
- device serials, UDIDs, signing profiles, tokens, keys.

Describe host integration with neutral, jsbay-owned names only. Use `jsbay_*` for C symbols, `com.example.*` for package ids, and generic placeholders in docs and samples. Do not copy a host product's global object names, bridge APIs, or private package prefixes into this tree.

Run `zig build tool -- privacy` (add `--commits origin/main..HEAD` for commit messages) before every commit; CI runs it too. Fix a failure by removing the content, never by weakening the script. Do not write a forbidden word in plain text anywhere, including in "removed X" notes; describe it by category. Personal names, private product labels, lab device ids, and private network markers go in `.git/info/privacy-denylist` (not committed), or in a path named by `PRIVACY_EXTRA_FILE`. The committed scanner keeps only public-tree hygiene (local path prefixes, private IPv4 ranges) and comparison-engine product names.

Renaming a public symbol is a breaking change: say so in the PR. Rewriting git history needs owner approval.

## Comments and prose

- Apply these rules to all first-party source, SDKs, tests, build files, scripts, and comments added by vendor patches. Preserve upstream license notices, generated files, and tool directives; update generated comments at their source.
- Write all first-party prose in English: comments, docs, commit and PR text, CI messages, and user-facing strings. Do not leave non-English natural-language text in tracked first-party files. Unicode bytes in tests or fixtures are allowed when they exercise encoding; prefer non-CJK samples for those cases.
- Keep samples, tests, and docs on the public jsbay C ABI and SDK surfaces. Do not copy host-app global namespaces, host-bridge style APIs, or private product binding shapes into first-party code.
- Describe current behavior, ownership, constraints, and reasons. Do not record implementation history, review rounds, development phases, removed approaches, or machine-specific observations. Git records change history.
- Do not put dates, timestamps, personal information, local machine paths, device identifiers, or private network details in comments. Use neutral placeholders in examples. Keep version numbers only when they define a current compatibility requirement.
- Write each prose paragraph on one physical line. Do not wrap comments, Markdown, commit messages, PR/issue text, or work logs at a fixed column width. Let the editor or rendering platform wrap them visually.
- Separate independent paragraphs with a blank comment line. Preserve meaningful line breaks in lists, tables, code examples, command output, license notices, and formatter/linter directives. Keep each list item's prose together; preserve indentation in nested structures.
- Runtime log messages should describe the event and useful context. Do not embed manual line wrapping in a message; preserve line breaks only for structured or inherently multiline content such as stack traces. Do not change required log fields or protocol formats to apply this prose rule.
- Review comment edits separately from code edits. Verify that executable tokens and tool directives are unchanged, then run the privacy check and the format checks for affected languages.

## Architecture and Zig Zen tenets

Follow the Zen of Zig (`zig zen`) across all first-party Zig code, internal modules, and C ABI boundaries:

- Communicate intent precisely. Avoid hidden control flow, implicit state conversions, or ambiguous types. Use strong types rather than raw primitive integers where IDs represent specific handles or resources (e.g. `InstanceId`).
- Edge cases matter. Treat boundary conditions, cancellation, re-entrancy, and allocation failures as first-class control paths rather than exceptional afterthoughts.
- Favor reading code over writing code. Be explicit and transparent; optimize for clarity and local comprehension over brevity or syntactic tricks.
- Only one obvious way to do things. Maintain uniform patterns across backend bindings, lifecycle handlers, and data structures.
- Runtime crashes are better than bugs. Panic or abort immediately on corrupt state rather than continuing in an invalid or compromised runtime state.
- Compile errors are better than runtime crashes. Push validation into the type system and comptime checks so defects are caught at build time.
- Incremental improvements. Refactor subsystems step-by-step with continuous test verification, avoiding risky flag-day rewrites.
- Avoid local maximums. Do not choose short-term convenience when it compromises the long-term architecture or memory safety contract.
- Reduce the amount one must remember. Rely on consistent naming, transparent ownership transfer, and uniform lifecycle conventions.
- Focus on code rather than style. Let formatters and linters govern formatting; focus human energy on architecture, invariants, and algorithms.
- Resource allocation may fail; resource deallocation must succeed. All heap allocation must handle failure explicitly. Do not hide heap allocations behind implicit constructors. Deallocation paths (`deinit`, `reset`, `destroy`) must never allocate heap memory and must not fail.
- Memory is a resource. Explicit allocator discipline: do not hardcode `std.heap.c_allocator` inside internal modules. Internal structs, queues, registries, and tasks must accept an explicit `std.mem.Allocator` parameter (such as an instance-owned general-purpose allocator) so lifecycles are caller-governed and fully verifiable by `std.testing.allocator` in test suites. Restrict process-level ABI allocation to the public C export boundary (`src/c_api.zig`) where buffers are transferred to the foreign host.

Key architectural rules derived from these tenets:

- Explicit error sets and error unions. Functions that can fail must return typed Zig error sets (`Error!T`) rather than erasing failure reasons into `bool` or untyped integer codes. Map typed Zig error sets to public C status codes (`jsbay_status_t`) at the outermost export boundary using exhaustive `switch` statements without default `else` branches, ensuring newly added internal error cases cause compile-time errors if unhandled.
- Strict assertion semantics. `std.debug.assert` introduces an invariant based on `unreachable`. Use assertions solely for impossible internal invariants that must indicate a programming defect when tripped. Never use `assert` for external input validation, foreign parameters, host callbacks, or conditions that can fail at runtime due to memory pressure or user scripts; handle those cases with explicit conditional checks and error returns. Never disable runtime safety checks to mask unverified assertions.
- Comptime and inlining discipline. Keep `comptime` focused on backend dispatch, type safety, and C trampoline generation. Avoid deeply nested macro-style metaprogramming that inflates binary size or degrades compilation speed. Do not mark functions `inline fn` unless required for performance-critical primitives with profiled verification.
- Ownership transparency in manual and GC lifecycles. Distinguish owned values from borrowed references in type signatures. Functions that take ownership of a reference must require an owned handle type so transfers are visible at call sites. Balance retained JS references with explicit `errdefer` / `defer` scopes, and ensure container destruction preemptively unlinks and resets live handles before the underlying VM context is freed.

## Workflow and verification

- Single-agent default and bounded scope. One task targets one independently verifiable deliverable in a single active agent session without spawning subagent swarms or cross-tool handoff chains. Split any change that approaches context compaction into smaller sequential PRs instead of chaining summaries.
- Experimental backend isolation. Keep `escargot` and `hermes` sources and build hooks intact in-tree, but treat them as isolated experimental backends that do not block mainline feature work, C ABI evolution, or PR CI.
- Local fast verification loop. Run `make fast` before committing to execute path-routed zero-token gates (`test-fmt`, `privacy`, `check-c-abi`, `check-c-allocator`, targeted `quickjs_ng` engine and GC-stress checks, plus Darwin `jsc` and `quickjs_ng,jsc` multi-pack checks when `src/` or `include/` changes).
- Risk-tiered review. Routine fixes, build tweaks, and CI edits need zero cross-model debate rounds. Reserve external read-only diff review for changes to `include/`, `src/c_api.zig`, GC/reference lifetimes, or concurrency state machines, and cap it at one round checking three binary questions on `git diff`: whether tests or assertions were skipped or weakened, whether teardown or lifetime cleanup was missed, and whether public C ABI or multi-pack contracts broke.
