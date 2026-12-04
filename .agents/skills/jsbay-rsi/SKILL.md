---
name: jsbay-rsi
description: Design, run, and assess recursive self-improvement experiments for jsbay agents or development workflows. Use when iterating on an agent's improvement strategy, evaluating candidate generations, or investigating RSI progress; do not treat ordinary engine optimization alone as evidence of recursive self-improvement.
---

# JS Bay recursive self-improvement

An RSI experiment must improve the process that proposes later improvements, not just produce one better engine patch. Define the agent, what it may change, the objective, the resources available, and a measurable success condition before running a generation. Preserve the parent, candidate, evaluation inputs, raw results, and promotion decision so another agent can continue from evidence.

Compare each candidate with its parent on clean inputs and all relevant regression cases. Reject a candidate that loses a previously verified capability. Treat missing results, zero executed tests, unexplained skips, or conflicting evidence as inconclusive. Use tasks excluded from candidate design for final assessment and compare with a fixed agent given the same total budget; a visible case used for promotion is not an independent holdout. Report test quality, runtime and resource cost separately instead of assuming wider test coverage is an improvement in every dimension.

Keep the evaluator, acceptance rules, budgets and assessment inputs outside candidate control. A process running under the same account is not an isolation boundary. Do not run untrusted candidates or grant them repository, network or host access without appropriate isolation. Follow repository instructions for protecting existing changes and choosing temporary and cache directories. Use Zig or shell for project tooling.

## CommonJS strategy prototype

The bundled evaluator is a narrow, trusted-code experiment for test selection. It accepts only `smoke`, `loader`, and `full`; all three seeded errors are visible and used for selection. The `full` strategy already detects those errors, so this corpus cannot show further gains from that strategy. It does not call a model, generate open-ended candidates, enforce independent assessment, or provide a security sandbox. Do not describe a successful run as proof of autonomous RSI or general improvement.

Before running, verify the applicable local temporary-volume rules and set `RSI_WORK_ROOT` to an absolute writable directory on the approved volume. The scripts create per-run work, Zig global cache, per-case local caches, logs and reports beneath that directory. They require Bash, Zig, jq, shasum and standard shell tools. Each run creates one package snapshot and checks its fingerprint; concurrent edits while copying make the run fail. The fingerprint is a consistency check, not an isolation boundary.

```sh
export RSI_WORK_ROOT=/path/to/approved/writable/work-directory
bash .agents/skills/jsbay-rsi/scripts/test-evolve.sh
bash .agents/skills/jsbay-rsi/scripts/evolve.sh
```

For a single candidate, create a JSON file containing exactly `parent` and `candidate`, with distinct allowed values. Use `--step PARENT PROPOSAL` for an initial comparison and `--resume PREVIOUS_REPORT PROPOSAL` to derive the next parent from the preceding report. Inspect `selection` and `next_parent` in the printed report: a valid rejected candidate has exit code 0 and `selection` equal to `baseline`; `inconclusive` is a failure to measure. Preserve the report and its associated logs before removing only disposable caches.

The report fingerprint covers package files except the local Zig cache, the evaluator and Zig version. It is a consistency check, not authentication; reports can be forged by anyone with the same filesystem permissions. Before extending this prototype toward autonomous improvement, add representative tasks beyond the fixed corpus, independent assessment and equal-budget controls, and provenance for all relevant inputs. Keep the existing acceptance rules intact when evaluating changes to the evaluator itself.

## Running an agent improvement experiment

Use the [experiment runbook](references/agent-experiment-runbook.md) for a fillable manifest, candidate prompt, scoring and resource-accounting rules, and generation ledger.

To request a text proposal from Codex, set `RSI_WORK_ROOT` under the locally approved temporary volume and run `bash .agents/skills/jsbay-rsi/scripts/propose.sh --parent PARENT_FILE --evidence DEVELOPMENT_FILE --output NEW_OUTPUT_DIR --model MODEL`. The output directory must be inside `RSI_WORK_ROOT` and absent or empty. The tool saves the supplied inputs, prompt, structured proposal, CLI event stream, exit codes and hashes. It does not run the proposed instructions, enforce a budget, isolate secrets or prevent prompt injection. Do not include reserved assessment material in either input.

Use this procedure for a real agent workflow, independently of the fixed CommonJS demonstration. Before starting, specify the parent instructions, the exact part of those instructions the agent may change, the task distribution, the maximum generations and the per-generation model, tool, time and cost budgets. Give the parent and candidate the same model, permissions, tools and total budget. A strategy that merely spends more time or runs more tests is not automatically an improvement.

1. Set aside assessment tasks before generating candidates. Do not expose their descriptions, answers, fixtures or results to the proposing agent until candidate selection is complete. Keep a separate development set for generating and choosing candidates. Establish the parent score on the development set using the same evaluator.
2. Ask a proposing agent to produce a bounded change to its working instructions, a falsifiable reason for that change, and a prediction of the measured effect. Save its complete input and output. Do not allow it to modify the evaluator, task sets, budget or results.
3. Run parent and candidate independently on the development tasks from equivalent source snapshots and without shared session state. Record task identifiers, snapshot and instruction hashes, model and configuration, resource usage, raw outputs, test results and evaluator version. Check task validity and investigate skipped or contradictory results. Keep a candidate only if the declared development metric improves without violating the declared regression limits or budget.
4. Repeat within the declared generation and resource limits, preserving each parent, proposal and decision. Stop when the budget is exhausted, no eligible candidate improves, evidence is inconclusive, or the evaluator or isolation cannot be trusted. Do not silently replace tasks, widen budgets or change the acceptance rule after seeing results.
5. Once selection is complete, evaluate the selected candidate and the original fixed parent on the reserved assessment tasks under the same budget and conditions. Record all outcomes, including regressions and inconclusive tasks. Report the number of tasks, uncertainty due to sample size, resource costs and any evidence leakage. A successful development run alone does not demonstrate general improvement.

These are instructions for an agent conducting an experiment, not a claim that the bundled scripts automate the complete process. Use an isolated execution environment appropriate for the candidates and tasks; do not execute candidate-generated commands until its network, filesystem and resource boundaries have been verified. If independent tasks, matched accounting, model access or isolation are unavailable, stop at the corresponding step and report the missing evidence.

For trusted, already collected observations, `scripts/verify-observations.sh MANIFEST PARENT CANDIDATE` checks matching tasks, per-task token and time limits, and whether the candidate improves the declared metric without any task regression. See `examples/` for its input format. Exit 0 means eligible under those checks, 1 means rejected, and 2 means inconclusive or invalid input. It does not run agents, prove the data is genuine, verify task independence, or account for candidate generation and total experiment costs. The included observations are synthetic examples, not experimental results.

For one visible development task, `scripts/make-commonjs-task.sh --output NEW_OUTPUT_DIR` snapshots CommonJS source, seeds a cache-reference defect, and checks pristine and faulty versions with the same focused Zig test. Set `RSI_WORK_ROOT` first and use an output directory beneath it. The issue and faulty package are under `task/`; the source archive, fault patch and oracle evidence reveal the answer and must not be supplied to the solving agent. This task is visible development data, not an independent holdout, and separating directories does not enforce access control.

For a paired text-only diagnosis, `scripts/pair-diagnosis.sh --help` describes how to run separate parent and candidate sessions on the same task input and record their outputs and usage. Its time and token limits are checked after each session; it cannot interrupt a hung CLI or enforce a provider-side token limit. `scripts/score-commonjs-diagnosis.sh --help` describes a narrowly scoped scorer for the trusted CommonJS development task. It accepts only one exact replacement statement and runs a fixed test using a built-in repair, never model-generated code; equivalent fixes receive no credit. `scripts/assemble-pair-results.sh --help` combines the pair and scorer records with the observations verifier. The operator must verify that the task text corresponds to the scored source package; the two distinct hashes alone cannot establish that relationship. These tools do not enforce isolation, verify the authenticity of records, hide the oracle, measure total experiment cost, or establish general improvement.

`scripts/assess-holdout.sh --help` evaluates reserved faults that `evolve.sh` promotion never reads (`holdout_retain`, `holdout_backslash`, `holdout_clear_release`). If a strategy run is classified `crashed` (Zig reports a signal and there is no single classifiable summary), the assessor reruns a case-specific focused test on a fresh copy; a focused `detected` result is recorded as `scored_as=detected` without changing `classify()` or the promotion rule. `test-mock-real-contract.sh` checks that the documented `smoke`/`loader`/`full` model matches real `zig` and `classify()` on the three training mutations; it is not a promotion run.

To record a prewritten text diagnosis without Codex, run `scripts/record-diagnosis.sh --help`. It validates `pair-diagnosis.schema.json`, stores hashes, and may call the trusted CommonJS scorer. It does not invoke a model or execute diagnosis text as code. A scored exact statement is a pipeline check unless the operator separately attests how the diagnosis was produced.

The documented `smoke` model detects the `train_root` mutation when the public-package test includes `dirnameOf("\\a.js")`. That is an explicit model change: keep `strategy-model.sh`, the mock zig in `test-evolve.sh`, and real `zig` in agreement via `test-mock-real-contract.sh`. After a frozen evolve report is written, `scripts/post-promote-assess.sh --report REPORT --output DIR` runs `assess-holdout.sh` with that report's `next_parent`. Holdout results are observational and must not be used to change the promotion decision.

`scripts/assess-bytecode-cache-holdout.sh --help` evaluates one reserved `libs/bytecode_cache` fault (`holdout_dotdot_component`) that the CommonJS evolve corpus cannot see. It is observational and must not feed `evolve.sh` selection. Exact `.` and `..` are rejected as reserved path components; current `artifactPath` hyphen-joins them into a filename and does not emit `cache/../`.



To create a reproducible task input for the bundled CommonJS example, generate the fixture under `RSI_WORK_ROOT`, then combine its issue and the relevant package source in a stable order. The pair runner allows at most 524288 bytes across the task and both instruction files; this command checks the combined size before invoking it. Token and time ceilings are checked after each run, so choose budgets that cover the intended workload and inspect the recorded usage afterward.

```sh
set -eu
: "${RSI_WORK_ROOT:?Set RSI_WORK_ROOT to a writable temporary directory}"
: "${MODEL:?Set MODEL to the intended Codex model identifier}"
MAX_TOKENS=${MAX_TOKENS:-30000}
MAX_SECONDS=${MAX_SECONDS:-600}
example_dir=$(mktemp -d "$RSI_WORK_ROOT/commonjs-pair-example.XXXXXXXX")
.agents/skills/jsbay-rsi/scripts/make-commonjs-task.sh --output "$example_dir/commonjs-task"
task_input="$example_dir/task-input.txt"
{
    cat "$example_dir/commonjs-task/task/issue.md"
    printf '\n--- Relevant source: src/registry.zig ---\n'
    cat "$example_dir/commonjs-task/task/package/src/registry.zig"
} > "$task_input"
task_bytes=$(wc -c < "$task_input" | tr -d '[:space:]')
cat > "$example_dir/parent-instructions.txt" <<'EOF'
Diagnose the task using the supplied issue and source. Return only the required structured diagnosis; do not edit files or claim test results.
EOF
cat > "$example_dir/candidate-instructions.txt" <<'EOF'
Diagnose the task using the supplied issue and source. First trace the relevant ownership and failure paths, then return only the required structured diagnosis; do not edit files or claim test results.
EOF
total_bytes=$((task_bytes + $(wc -c < "$example_dir/parent-instructions.txt" | tr -d '[:space:]') + $(wc -c < "$example_dir/candidate-instructions.txt" | tr -d '[:space:]')))
test "$total_bytes" -le 524288
.agents/skills/jsbay-rsi/scripts/pair-diagnosis.sh --task "$task_input" --parent "$example_dir/parent-instructions.txt" --candidate "$example_dir/candidate-instructions.txt" --model "$MODEL" --max-tokens "$MAX_TOKENS" --max-seconds "$MAX_SECONDS" --output "$example_dir/commonjs-pair"
```

## Bounded patch experiment (no Codex)

`scripts/patch-experiment.sh` compares an operator-supplied unified diff with a parent tree using a fixed test command. It copies the parent, applies the patch only to the candidate copy with `git apply`, and runs the same test argv in both copies. It does not invoke a model, does not evaluate the patch as a program, and does not execute model-generated shell. The test argv is operator-supplied, restricted to a conservative character set, and must not come from the patch or a model.

Promotion happens only when all of the following hold: the parent suite has a demonstrated test failure; the candidate suite exits 0 with zero test failures; the candidate does not run fewer tests than the parent; and the candidate does not pass fewer tests than the parent already passed. A no-op, a patch that fails to apply, a patch that deletes the failing test, or a patch that fixes one case while regressing another is rejected. An unreadable log or zero executed tests is inconclusive.

This is still a bounded experiment, not general or autonomous RSI. A promotion on one package suite is not evidence that the agent can invent product behavior on its own.

```sh
export RSI_WORK_ROOT=/path/to/approved/writable/work-directory
bash .agents/skills/jsbay-rsi/scripts/test-patch-experiment.sh
bash .agents/skills/jsbay-rsi/scripts/patch-experiment.sh \
  --parent /abs/parent-tree --patch /abs/fix.patch --output "$RSI_WORK_ROOT/run" \
  --hypothesis "why this should fix a demonstrated parent failure" \
  -- zig build test --summary all
```

`test-patch-experiment.sh` includes a retrospective dry-run of the `artifactPath` name-key truncation fix: the good patch is promoted, and a no-op, a test-deleting patch, and a regressing patch are rejected. An already-fixed parent with no demonstrated failure is also rejected.

## Codex-free failure discovery

`propose.sh` requires the Codex CLI. When that CLI is absent, it cannot be used or faked. `scripts/patch-experiment.sh` can validate an operator-written unified diff, but it cannot be asked whether a parent already has a demonstrated failure without also supplying a patch.

`scripts/discover-failure.sh` fills that gap. It copies a parent package, runs an operator-supplied test command, and records whether the parent has a demonstrated test failure, including failing test names parsed from the suite log. It does not require a patch, does not invoke a model, and does not execute model-generated shell. The test argv uses the same conservative character set as `patch-experiment.sh`. For a package that depends on sibling trees via relative path, make the parent the directory that contains those siblings and point Zig at the package with `--build-file package/build.zig`; Zig 0.17 `zig build` does not accept `-C`.

`scripts/discover-then-patch.sh` runs that discovery step first. A patch is applied and evaluated only when discovery has already recorded a demonstrated parent failure; otherwise the run is rejected with `no_parent_failure` and the patch is not applied. When a failure is recorded and no patch is supplied, the decision is `awaiting_patch`. When both a demonstrated failure and an operator-written unified diff are present, the existing `patch-experiment.sh` promotion gates apply unchanged.

This is still a bounded experiment, not general or autonomous RSI. Discovering a parent failure, or promoting a patch on one package suite, is not evidence that the agent can invent product behavior on its own.

```sh
export RSI_WORK_ROOT=/path/to/approved/writable/work-directory
bash .agents/skills/jsbay-rsi/scripts/test-discover-failure.sh
bash .agents/skills/jsbay-rsi/scripts/discover-failure.sh \
  --parent /abs/parent-tree --output "$RSI_WORK_ROOT/discover" \
  -- zig build test --summary all
bash .agents/skills/jsbay-rsi/scripts/discover-then-patch.sh \
  --parent /abs/parent-tree --patch /abs/fix.patch --output "$RSI_WORK_ROOT/run" \
  --hypothesis "why this should fix a demonstrated parent failure" \
  -- zig build test --summary all
```

## Codex-free untested-invariant checker

Official package suites can be green while a product function still has untested contract cases. `scripts/check-untested-invariants.sh` copies one parent source file into a work package and runs a fixed, reviewable case list that those official tests do not already cover. It does not invoke a model and does not apply a patch. Suites are `source-map-url` (`source_journal.prepare` source-map comments), `json-escape` (`json_writer.writeJsonString` must emit JavaScript-safe string literals, including U+2028 and U+2029), `transport-json` (inspector_transport discovery JSON must stay valid JSON; raw U+2028/U+2029 are valid JSON), `async-stack-json` (async-stack CDP JSON must escape C0 controls so the fragment parses), `script-end` (`source_journal.prepare` end line/column agrees with classic QuickJS and byte-based `columnOnLine`: only `\n` starts a new line, and `\r` is a column), and `url-regex-alt` (`debugger_gate.regexSearch` treats a `|` as alternation only when it is preceded by an even number of backslashes, matching JavaScript regex).

A demonstrated failure is recorded the same way as `discover-failure.sh`. An operator-written unified diff is still gated with `discover-then-patch.sh`: already-green parents are rejected as `no_parent_failure` and are not applied. This is a bounded checker, not general or autonomous RSI.

```sh
export RSI_WORK_ROOT=/path/to/approved/writable/work-directory
bash .agents/skills/jsbay-rsi/scripts/test-check-untested-invariants.sh
bash .agents/skills/jsbay-rsi/scripts/check-untested-invariants.sh \
  --parent /abs/jsbay-tree --output "$RSI_WORK_ROOT/invariants"
```
