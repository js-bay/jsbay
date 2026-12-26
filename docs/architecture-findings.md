# Architecture findings

Design constraints and runtime invariants observed across JS Bay's supported backends.

## Script submission semantics

Asynchronous script submissions run through the owner event loop (`jsbay_engine_run_loop` or `jsbay_engine_attach_loop`). Teardown cancellations follow the shared completion contract. Submission routines discard successful results without reading prototype accessors, so direct evaluation and task dispatch execute scripts the same way.

## Execution and capability boundaries

- Execution budgets: Each outer VM entry starts a budget. Nested entries and Promise reactions within that turn share its deadline; a later queued task starts a new budget. JSC requires time-limit polling support to arm a nonzero budget.
- Capability discovery: `jsbay_library_capabilities` describes the features of the linked backend. `jsbay_engine_capabilities` describes the effective capabilities of a live instance, including per-instance cooperative execution policy, heap limits, bytecode formats, and Inspector support.
