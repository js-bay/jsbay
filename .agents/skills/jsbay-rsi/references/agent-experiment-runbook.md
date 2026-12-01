# Agent workflow experiment runbook

Use this runbook to compare a fixed parent workflow with a candidate that changes the instructions used to solve tasks. Fill every required field before generating a candidate. The bundled paired runner collects text diagnoses and reported resource usage for a narrow development experiment; it does not execute arbitrary repairs, enforce budgets, isolate the oracle, or authenticate records. The observations verifier compares trusted, already collected task scores and per-task resource records.

## Experiment manifest

Copy and complete this manifest for each experiment. Freeze it before candidate generation. If a required value is unavailable, stop and record the missing evidence rather than guessing.

```yaml
experiment_id: "<stable identifier>"
objective: "<observable outcome to improve>"
parent_workflow:
  instruction_artifact: "<immutable artifact identifier>"
  sha256: "<hash>"
candidate_scope: "<exact instruction section the proposer may change>"
forbidden_changes:
  - evaluator
  - task definitions, fixtures, and expected results
  - budgets and acceptance rules
task_distribution: "<task families and sampling rule>"
development_set:
  identifier: "<set identifier>"
  task_count: <integer>
assessment_set:
  identifier: "<independently held set identifier>"
  task_count: <integer>
  custodian: "<independent assessor role>"
generation_limit: <positive integer>
agent_configuration:
  model: "<provider and model identifier>"
  tools: ["<tool names and versions>"]
  permissions: "<explicit filesystem, network, and process policy>"
budget_per_run:
  model_input_tokens: <integer>
  model_output_tokens: <integer>
  tool_calls: <integer>
  wall_time_seconds: <integer>
  monetary_cost: "<currency and amount or not available>"
primary_metric: "<formula, direction, and unit>"
regression_limits:
  - metric: "<metric>"
    maximum_allowed_drop: "<value and unit>"
acceptance_rule: "<frozen rule for candidate eligibility and selection>"
evaluator:
  artifact_identifier: "<immutable evaluator identifier>"
  sha256: "<hash>"
isolation:
  mechanism: "<verified environment and policy>"
  verification_evidence: "<commands or independent check proving boundaries>"
  network: "<disabled or exact allowlist>"
  writable_paths: ["<candidate-only paths>"]
  resource_limits: "<CPU, memory, process, disk, and time limits>"
```

Use one unit and one counting rule for each budget item. Apply the same model, tools, permissions, task sampling, retry policy, and total budget to the parent and candidate. If the provider does not expose a quantity, mark it unavailable for both runs and report that limit; do not estimate it for one side only.

## Roles and access

Assign these roles before the run. One person may fill more than one role only when the task confidentiality and independence requirements remain intact; record any overlap.

| Role | May access | Must not control |
| --- | --- | --- |
| Experiment owner | Frozen manifest, parent and candidate artifacts, development tasks, complete run ledger | Assessment answers or evaluator changes after the freeze |
| Proposing agent | Parent instructions and candidate scope; development examples explicitly approved for exposure | Assessment task descriptions, fixtures, answers, evaluator, budgets, run ledger, or promotion decision |
| Run operator | Frozen artifacts, development tasks, verified execution environment, raw run outputs | Assessment answers or changes to the frozen rules |
| Evaluator | Frozen evaluator, development and assessment task data as assigned, raw outputs | Candidate instructions, except for the anonymized run identifier needed to score |
| Independent assessor | Assessment set and answers, frozen evaluator, anonymized parent and candidate outputs | Candidate generation, development selection, and changes to acceptance rules |

Keep assessment data with its custodian until candidate selection is complete. Do not paste assessment prompts, answers, fixtures, scores, or diagnostic output into the proposer context, shared logs, or development materials. Have the independent assessor run the frozen assessment after selection and provide the scored results and provenance. If the same agent or operator can inspect the assessment material before selection, label the assessment as exposed and do not call it a holdout.

## Candidate generation prompt

Give the proposing agent only the frozen parent instructions, the allowed development information, the candidate scope, and the following prompt. Do not include assessment material.

```text
You are proposing one bounded change to an agent workflow.

Objective: <copy from frozen manifest>
Allowed change: <copy candidate_scope>
Forbidden changes: the evaluator, tasks, fixtures, expected results, budgets, acceptance rules, and assessment materials.
Available development evidence: <approved development summary>
Resource limit: <copy the per-run budget>

Return exactly these sections:
1. Candidate instructions: the complete replacement text for the allowed scope.
2. Hypothesis: why this change should improve the declared metric.
3. Prediction: expected metric change and expected regression risks.
4. Evaluation plan: how to test the prediction using only the approved development set.

Do not claim results that have not been measured. Do not request or infer assessment-set contents. The run operator will reject output outside the allowed scope or over budget.
```

Save the exact prompt, full response, parent artifact, extracted candidate, and hashes before running either workflow. A human or a separate validator must confirm that the candidate changes only the allowed scope. The candidate is not trusted code: do not execute commands supplied by it unless the verified isolation policy permits them.

## Run procedure

1. Freeze the manifest, parent instructions, evaluator, task identifiers, task sampling rule, scoring rubric, budget accounting rules, and acceptance rule. Record a hash for each immutable artifact.
2. Give the proposer access only to the development material allowed by the manifest. Save its complete input and output, then validate the candidate boundary and budget before any run.
3. Create equivalent clean source snapshots for the parent and candidate. Start separate agent sessions with no shared conversation, memory, writable files, caches, or unrecorded state. Apply the same verified isolation policy to both.
4. Run both workflows on the same development task identifiers using the frozen task order or a recorded randomized order. If order can affect results, use the same order for both and preserve it. Do not grant extra retries to one side.
5. Record each task outcome, raw output reference, evaluator result, resource use, exit status, and any skip or invalidation. A missing output, invalid task, unexplained skip, evaluator error, or unverified boundary makes the affected comparison inconclusive.
6. Apply the frozen development acceptance rule. Preserve the parent if the candidate fails, regresses beyond a limit, exceeds budget, or produces inconclusive evidence. Do not tune the candidate against assessment results.
7. After selection, have the independent assessor run the selected candidate and the original parent on the reserved assessment tasks under the same conditions and budget. Reveal assessment details only after both runs and scoring are complete.
8. Stop at the generation limit, total budget limit, no eligible improvement, any inconclusive comparison, detected leakage, or loss of evaluator or isolation trust. Do not repair a failed experiment by changing tasks, rules, or budgets after seeing outcomes; define a new experiment instead.

## Scoring and budget accounting

Define the metric and scorer before the first run. Prefer per-task outcomes that can be reproduced from saved raw outputs. State how partial credit, invalid tasks, retries, timeouts, and ties are handled. Report the primary metric and each regression metric separately; do not combine them after observing results.

For a binary task metric, report successes and valid task count for each workflow. For a numeric metric, report the per-task values, aggregation method, and uncertainty interval or explain why the sample is too small to estimate one. Record every omitted task and reason. Count all proposer, agent, tool, retry, evaluator, and setup resources included by the manifest; use identical accounting boundaries for parent and candidate.

The candidate is eligible only when the frozen primary metric improves, no regression limit is violated, all required comparisons are valid, the budget is respected, and the isolation checks pass. A development win is provisional. The final claim must be based on the reserved assessment comparison and must include uncertainty, resource costs, invalid tasks, and any leakage.

## Per-generation ledger

Append one record per parent or candidate run. Store raw output and logs as separate immutable artifacts and reference them by identifier and hash. Do not place assessment answers in this ledger before final selection.

```yaml
generation: <integer>
run_id: "<unique identifier>"
role: "parent | candidate"
workflow_sha256: "<hash>"
prompt_sha256: "<hash or not applicable>"
model_and_configuration: "<provider, model, settings>"
tool_versions: ["<tool and version>"]
source_snapshot_sha256: "<hash>"
evaluator_sha256: "<hash>"
development_task_ids: ["<opaque identifiers>"]
task_order: ["<opaque identifiers>"]
isolation_verification: "<evidence reference>"
raw_output_artifacts: ["<artifact identifiers and hashes>"]
task_results:
  - task_id: "<opaque identifier>"
    status: "valid | invalid | skipped | timeout | error"
    metric: "<value and unit or unavailable>"
    evaluator_result: "<result reference>"
    resource_use: "<measured values by budget unit>"
    reason: "<required for non-valid outcomes>"
total_resource_use: "<measured values by budget unit>"
budget_status: "within_limit | exceeded | unknown"
comparison_status: "eligible | rejected | inconclusive"
decision_reason: "<frozen acceptance rule applied to evidence>"
```

After final assessment, add a separate assessment record with the assessor identity or role, task-set identifier, parent and selected-candidate run IDs, task-level outcomes, metric calculation, uncertainty, costs, invalid cases, and leakage disclosure. Preserve the original development decision even if the assessment contradicts it.

## Stop and post-run review

Stop immediately if candidate code or instructions can alter the evaluator, read protected assessment data, escape the stated filesystem or network boundary, or consume resources outside the verified limits. Preserve the failure evidence and mark the comparison inconclusive. Do not continue with another generation under the compromised setup.

The final report should answer: what workflow changed; what evidence was used to select it; whether it improved the reserved assessment result over the fixed parent at equal budget; what regressions, invalid results, skips, or leakage occurred; how much each workflow cost; and what another agent needs to reproduce the comparison. State “not measured” wherever evidence is absent. A successful run under this procedure supports only the tested task distribution and configuration; it does not establish general autonomous self-improvement.
