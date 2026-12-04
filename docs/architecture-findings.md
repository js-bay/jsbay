# Architecture findings

Multi-engine builds let one process use more than one JavaScript runtime. The first backend in `-Dbackends` is primary; later backends are secondary.

## Dual-engine architectures

Each instance owns values from its selected backend. When host observers or Inspector exceptions receive borrowed values, preserve that backend's type instead of assuming the primary backend. Test both backend orders for evaluation, rejection observation, and handle release.

## Script submission semantics

Secondary instances reject public asynchronous script submissions through `acceptsPublicSubmission`. Event-loop drivers (`jsbay_engine_run_loop` and `jsbay_engine_attach_loop`) support primary instances; secondary instances use synchronous evaluation. Teardown cancellations follow the shared completion contract.

Submission routines discard successful results without reading prototype accessors, so direct evaluation and task dispatch execute scripts the same way.

## Execution and capability boundaries

- Execution budgets: Each outer VM entry starts a budget. Nested entries and Promise reactions within that turn share its deadline; a later queued task starts a new budget. JSC requires time-limit polling support to arm a nonzero budget.
- Module evaluation: When loading a module for a secondary instance, JS Bay finds that instance's event loop and context. It loads the module with the instance's backend or returns an unsupported status.
- Capability discovery: Library capabilities describe features of the primary backend. Instance capabilities describe the backend selected for that instance, including its heap limits, bytecode formats, and Inspector support.
