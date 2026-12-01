import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createSubmissionState, renderIssueState, renderIssueTitle, transitionIssueState, parseIssueState } from '../../scripts/harmony-ohpm-state.mjs';
import { selectVerifiedIssues } from '../../scripts/harmony-ohpm-monitor.mjs';
import { discoverCandidates } from '../../scripts/harmony-ohpm-discover.mjs';

const monitorWorkflow = readFileSync(resolve('.github/workflows/harmony-ohpm-monitor.yml'), 'utf8');
const recordJob = monitorWorkflow.split('  record:\n')[1];
const downloadStep = recordJob.split('      - name: Record verified installation')[0];
assert.match(downloadStep, /pattern: harmony-proof-\$\{\{ matrix\.issue \}\}/);
assert.doesNotMatch(downloadStep, /continue-on-error:/);
assert.match(recordJob, /if: matrix\.mode == 'recover' \|\| matrix\.mode == 'manual-review' \|\| contains\(fromJSON\(needs\.proof-artifacts\.outputs\.artifacts\)/);
assert.match(recordJob, /name: Skip unverified issue/);
assert.doesNotMatch(recordJob, /gh label create harmony-ohpm-/);
assert.match(recordJob, /needs: \[discover, verify, proof-artifacts, prepare-labels\]/);
assert.match(recordJob, /needs\.prepare-labels\.result == 'success'/);
const labelJob = monitorWorkflow.split('  prepare-labels:\n')[1].split('  record:\n')[0];
assert.match(labelJob, /needs\.proof-artifacts\.outputs\.records_count != '0'/);
assert.match(labelJob, /permissions:\n\s+contents: read\n\s+issues: write/);
assert.equal((labelJob.match(/node scripts\/harmony-ohpm-prepare-labels\.mjs/g) ?? []).length, 1);
assert.match(labelJob, /uses: actions\/checkout@v7\n\s+with:\n\s+persist-credentials: false/);
const labelScript = readFileSync(resolve('scripts/harmony-ohpm-prepare-labels.mjs'), 'utf8');
assert.match(labelScript, /harmony-ohpm-install-verified/);
assert.match(labelScript, /harmony-ohpm-manual-review/);
assert.match(labelScript, /run\(\['api', `repos\/\$\{repository\}\/labels\/\$\{label\.name\}`\]\)/);
assert.doesNotMatch(labelJob, /strategy:\n\s+matrix:/);
assert.doesNotMatch(labelJob, /continue-on-error:/);
assert.match(recordJob, /needs: \[discover, verify, proof-artifacts, prepare-labels\]/);
assert.match(recordJob, /needs\.prepare-labels\.result == 'success'/);

const mockGh = `#!/usr/bin/env node
import { readFileSync, writeFileSync } from 'node:fs';
const args = process.argv.slice(2);
const file = process.env.MOCK_GH_ISSUE;
const issue = JSON.parse(readFileSync(file, 'utf8'));
const fail = process.env.MOCK_GH_FAIL_STEP;
function failOnce(step) {
  if (process.env.MOCK_GH_TRANSIENT_FAIL_STEP !== step) return false;
  const failuresPath = process.env.MOCK_GH_FAILURES;
  const failures = JSON.parse(readFileSync(failuresPath, 'utf8'));
  if (failures[step]) return false;
  failures[step] = 1;
  writeFileSync(failuresPath, JSON.stringify(failures));
  process.stderr.write('HTTP 503 Service Unavailable\\n');
  process.exit(1);
}
if (args[0] === 'label' && args[1] === 'create') {
  const name = args[2];
  const callsPath = process.env.MOCK_GH_LABEL_CALLS;
  const calls = JSON.parse(readFileSync(callsPath, 'utf8'));
  calls[name] = (calls[name] ?? 0) + 1;
  writeFileSync(callsPath, JSON.stringify(calls));
  if (process.env.MOCK_GH_FAIL_LABEL_CREATE === 'true') {
    process.stderr.write('HTTP 403 Forbidden\\n');
    process.exit(1);
  }
  failOnce('label-' + name);
  const statePath = process.env.MOCK_GH_LABEL_STATE;
  const state = JSON.parse(readFileSync(statePath, 'utf8'));
  if (!state.labels.includes(name)) state.labels.push(name);
  writeFileSync(statePath, JSON.stringify(state));
} else if (args[0] === 'api' && args.at(-1).includes('/labels/')) {
  const name = args.at(-1).split('/').at(-1);
  const state = JSON.parse(readFileSync(process.env.MOCK_GH_LABEL_STATE, 'utf8'));
  if (!state.labels.includes(name)) {
    process.stderr.write('HTTP 404 Not Found\\n');
    process.exit(1);
  }
  process.stdout.write(JSON.stringify({ name }));
} else if (args[0] === 'api') {
  if (args.some((argument) => argument.endsWith('/events?per_page=100'))) {
    if (process.env.MOCK_GH_FAIL_EVENTS === 'true') process.exit(42);
    if (process.env.MOCK_GH_FAIL_EVENTS_ONCE === 'true') {
      const failuresPath = process.env.MOCK_GH_EVENT_FAILURES;
      const failures = JSON.parse(readFileSync(failuresPath, 'utf8'));
      failures.calls += 1;
      writeFileSync(failuresPath, JSON.stringify(failures));
      if (failures.calls === 1) process.exit(42);
    }
    process.stdout.write(readFileSync(process.env.MOCK_GH_EVENTS, 'utf8'));
  } else {
    process.stdout.write(JSON.stringify(issue));
  }
} else if (args[0] === 'issue' && args[1] === 'edit' && args.includes('--body-file')) {
  if (fail === 'body') process.exit(42);
  if (fail === 'body-403' || fail === 'body-429') {
    const callsPath = process.env.MOCK_GH_CALLS;
    const calls = JSON.parse(readFileSync(callsPath, 'utf8'));
    calls.body = (calls.body ?? 0) + 1;
    writeFileSync(callsPath, JSON.stringify(calls));
    process.stderr.write(fail === 'body-403' ? 'HTTP 403 Forbidden\\n' : 'HTTP 429 Too Many Requests\\n');
    process.exit(1);
  }
  failOnce('body');
  issue.body = readFileSync(args[args.indexOf('--body-file') + 1], 'utf8');
  writeFileSync(file, JSON.stringify(issue));
} else if (args[0] === 'issue' && args[1] === 'edit' && args.includes('--add-label')) {
  const name = args[args.indexOf('--add-label') + 1];
  if (fail === 'label' || fail === 'label-' + name) process.exit(42);
  if (!issue.labels.some((label) => label.name === name)) issue.labels.push({ name });
  writeFileSync(file, JSON.stringify(issue));
} else if (args[0] === 'issue' && args[1] === 'close') {
  if (fail === 'close') process.exit(42);
  issue.state = 'closed';
  writeFileSync(file, JSON.stringify(issue));
} else {
  process.exit(2);
}
`;

function makeSubmittedIssue() {
  const state = createSubmissionState({
    version: '1.2.3',
    backend: 'quickjs_ng',
    releaseTag: 'v1.2.3',
    releaseId: '123456',
    sourceSha: 'a'.repeat(40),
    assetName: 'jsbay-1.2.3-harmony-quickjs_ng-arm64-v8a.har',
    sha256: 'b'.repeat(64),
    sha512: 'c'.repeat(128),
  }, { runId: '77', runAttempt: '1', time: '2026-11-20T12:00:00.000Z' });
  const submitted = transitionIssueState({ title: renderIssueTitle(state), body: renderIssueState(state) }, 'submitted', {
    runId: '77', runAttempt: '1', time: '2026-11-20T12:01:00.000Z', result: 'OHPM accepted the submission request.',
  });
  return {
    issue: { number: 42, state: 'open', updated_at: '2026-11-20T12:01:00.000Z', title: renderIssueTitle(submitted), body: renderIssueState(submitted), labels: [] },
    proof: { issue: '42', identity: submitted },
  };
}

function runRecord(issueNumber, proofPath, environment) {
  const args = [resolve('scripts/harmony-ohpm-record.mjs'), String(issueNumber)];
  if (proofPath) args.push(proofPath);
  return spawnSync(process.execPath, args, { encoding: 'utf8', env: environment });
}

function runPrepareLabels(environment) {
  return spawnSync(process.execPath, [resolve('scripts/harmony-ohpm-prepare-labels.mjs')], { encoding: 'utf8', env: environment });
}

const root = mkdtempSync(join(tmpdir(), 'jsbay-ohpm-record-workflow-'));
try {
  const bin = join(root, 'bin');
  const issuePath = join(root, 'issue.json');
  const proofPath = join(root, 'proof.json');
  const eventsPath = join(root, 'events.json');
  const ghPath = join(bin, 'gh');
  const { issue, proof } = makeSubmittedIssue();
  const serializedIdentity = proof.identity;
  assert.equal(typeof serializedIdentity.release_id, 'string');
  assert.equal(typeof serializedIdentity.source_sha, 'string');
  mkdirSync(bin);
  writeFileSync(ghPath, mockGh);
  chmodSync(ghPath, 0o755);
  writeFileSync(proofPath, JSON.stringify(proof));
  writeFileSync(eventsPath, JSON.stringify([[]]));

  for (const failStep of ['body', 'label', 'close']) {
    const initial = { ...issue, labels: [] };
    writeFileSync(issuePath, JSON.stringify(initial));
    const environment = {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      GITHUB_REPOSITORY: 'example/jsbay',
      GITHUB_RUN_ID: '88',
      GITHUB_RUN_ATTEMPT: '1',
      MOCK_GH_ISSUE: issuePath,
      MOCK_GH_EVENTS: eventsPath,
      MOCK_GH_FAIL_STEP: failStep,
    };
    const firstRun = runRecord(issue.number, proofPath, environment);
    assert.notEqual(firstRun.status, 0, `${failStep} failure should fail the record command`);
    const afterFailure = JSON.parse(readFileSync(issuePath, 'utf8'));
    if (failStep === 'body') {
      assert.equal(parseIssueState(afterFailure.body).status, 'submitted');
      assert.equal(afterFailure.labels.length, 0);
    } else {
      assert.equal(parseIssueState(afterFailure.body).status, 'install-verified');
      assert.equal(afterFailure.state, 'open');
      assert.equal(selectVerifiedIssues([afterFailure]).length, 1);
      if (failStep === 'label') assert.equal(afterFailure.labels.length, 0);
      else assert.equal(afterFailure.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
    }

    delete environment.MOCK_GH_FAIL_STEP;
    const retry = failStep === 'body'
      ? runRecord(issue.number, proofPath, environment)
      : runRecord(issue.number, undefined, environment);
    assert.equal(retry.status, 0, `${failStep} interruption should recover on retry: ${retry.stderr}`);
    const completed = JSON.parse(readFileSync(issuePath, 'utf8'));
    assert.equal(completed.state, 'closed');
    assert.equal(parseIssueState(completed.body).status, 'install-verified');
    assert.equal(completed.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  }

  const labelStatePath = join(root, 'label-state.json');
  const labelCallsPath = join(root, 'label-calls.json');
  const labelFailuresPath = join(root, 'label-failures.json');
  writeFileSync(labelStatePath, JSON.stringify({ labels: [] }));
  writeFileSync(labelCallsPath, JSON.stringify({}));
  writeFileSync(labelFailuresPath, JSON.stringify({}));
  const labelEnvironment = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    GITHUB_REPOSITORY: 'example/jsbay',
    MOCK_GH_ISSUE: issuePath,
    MOCK_GH_LABEL_STATE: labelStatePath,
    MOCK_GH_LABEL_CALLS: labelCallsPath,
    MOCK_GH_TRANSIENT_FAIL_STEP: 'label-harmony-ohpm-install-verified',
    MOCK_GH_FAILURES: labelFailuresPath,
  };
  const transientLabelPreparation = runPrepareLabels(labelEnvironment);
  assert.equal(transientLabelPreparation.status, 0, transientLabelPreparation.stderr);
  assert.deepEqual(JSON.parse(readFileSync(labelStatePath, 'utf8')).labels, ['harmony-ohpm-install-verified', 'harmony-ohpm-manual-review']);
  assert.deepEqual(JSON.parse(readFileSync(labelCallsPath, 'utf8')), { 'harmony-ohpm-install-verified': 2, 'harmony-ohpm-manual-review': 1 });

  writeFileSync(labelStatePath, JSON.stringify({ labels: [] }));
  writeFileSync(labelCallsPath, JSON.stringify({}));
  labelEnvironment.MOCK_GH_TRANSIENT_FAIL_STEP = '';
  labelEnvironment.MOCK_GH_FAIL_LABEL_CREATE = 'true';
  const permanentLabelFailure = runPrepareLabels(labelEnvironment);
  assert.notEqual(permanentLabelFailure.status, 0);
  assert.deepEqual(JSON.parse(readFileSync(labelCallsPath, 'utf8')), { 'harmony-ohpm-install-verified': 1 });
  assert.deepEqual(JSON.parse(readFileSync(labelStatePath, 'utf8')).labels, []);

  const oldLabel = { ...issue, labels: [{ name: 'harmony-ohpm-install-verified' }] };
  writeFileSync(issuePath, JSON.stringify(oldLabel));
  const environment = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    GITHUB_REPOSITORY: 'example/jsbay',
    GITHUB_RUN_ID: '88',
    MOCK_GH_ISSUE: issuePath,
    MOCK_GH_EVENTS: eventsPath,
  };
  assert.notEqual(runRecord(issue.number, undefined, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(issuePath, 'utf8')).state, 'open');
  const missingProof = join(root, 'missing-proof.json');
  assert.notEqual(runRecord(issue.number, missingProof, environment).status, 0, 'listed proof missing after download must fail');
  assert.deepEqual(JSON.parse(readFileSync(issuePath, 'utf8')), oldLabel);
  assert.equal(runRecord(issue.number, proofPath, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(issuePath, 'utf8')).state, 'closed');

  const verifiedState = transitionIssueState(issue, 'public-verified', {
    runId: '77', runAttempt: '1', time: '2026-11-20T12:02:00.000Z', result: 'Public package matched the release asset.',
  });
  const installState = transitionIssueState({ ...issue, body: renderIssueState(verifiedState) }, 'install-verified', {
    runId: '77', runAttempt: '1', time: '2026-11-20T12:03:00.000Z', result: 'Public package install and consumer build passed.',
  });
  const reopenedIssue = { ...issue, body: renderIssueState(installState), labels: [{ name: 'harmony-ohpm-install-verified' }] };
  writeFileSync(issuePath, JSON.stringify(reopenedIssue));
  writeFileSync(eventsPath, JSON.stringify([[{ event: 'assigned' }], [{ event: 'reopened', created_at: '2026-11-20T12:04:00.000Z' }]]));
  assert.equal(selectVerifiedIssues([reopenedIssue]).length, 1);
  const reopenedRecovery = runRecord(issue.number, undefined, environment);
  assert.equal(reopenedRecovery.status, 0);
  const manuallyReviewedRecovery = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(manuallyReviewedRecovery.state, 'open');
  assert.equal(manuallyReviewedRecovery.labels.some((label) => label.name === 'harmony-ohpm-manual-review'), true);
  assert.equal(selectVerifiedIssues([manuallyReviewedRecovery]).length, 0);

  const missingVerifiedLabelRecovery = { ...reopenedIssue, labels: [] };
  writeFileSync(issuePath, JSON.stringify(missingVerifiedLabelRecovery));
  const restoredLabels = runRecord(issue.number, undefined, environment);
  assert.equal(restoredLabels.status, 0, restoredLabels.stderr);
  const restoredIssue = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(restoredIssue.state, 'open');
  assert.equal(restoredIssue.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  assert.equal(restoredIssue.labels.some((label) => label.name === 'harmony-ohpm-manual-review'), true);

  const interruptedManualLabel = { ...reopenedIssue, labels: [] };
  writeFileSync(issuePath, JSON.stringify(interruptedManualLabel));
  environment.MOCK_GH_FAIL_STEP = 'label-harmony-ohpm-manual-review';
  assert.notEqual(runRecord(issue.number, undefined, environment).status, 0);
  const stateAfterManualLabelFailure = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(stateAfterManualLabelFailure.state, 'open');
  assert.equal(stateAfterManualLabelFailure.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  assert.equal(stateAfterManualLabelFailure.labels.some((label) => label.name === 'harmony-ohpm-manual-review'), false);
  delete environment.MOCK_GH_FAIL_STEP;
  assert.equal(runRecord(issue.number, undefined, environment).status, 0);
  const stateAfterManualLabelRetry = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(stateAfterManualLabelRetry.state, 'open');
  assert.equal(stateAfterManualLabelRetry.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  assert.equal(stateAfterManualLabelRetry.labels.some((label) => label.name === 'harmony-ohpm-manual-review'), true);
  const manuallyUnmarked = { ...manuallyReviewedRecovery, labels: manuallyReviewedRecovery.labels.filter((label) => label.name !== 'harmony-ohpm-manual-review') };
  writeFileSync(issuePath, JSON.stringify(manuallyUnmarked));
  const unmarkedRecovery = discoverCandidates([manuallyUnmarked], () => [{ event: 'reopened' }], 0);
  assert.equal(unmarkedRecovery.records[0].mode, 'manual-review');
  assert.equal(runRecord(issue.number, undefined, environment).status, 0);
  const remarkAfterHistoryCheck = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(remarkAfterHistoryCheck.state, 'open');
  assert.equal(remarkAfterHistoryCheck.labels.some((label) => label.name === 'harmony-ohpm-manual-review'), true);

  const reopenedDuringVerification = { ...issue, labels: [] };
  writeFileSync(issuePath, JSON.stringify(reopenedDuringVerification));
  writeFileSync(eventsPath, JSON.stringify([[{ event: 'reopened', created_at: '2026-11-20T12:02:00.000Z' }]]));
  const reopenedVerification = runRecord(issue.number, proofPath, environment);
  assert.equal(reopenedVerification.status, 0);
  assert.match(reopenedVerification.stderr, /reopened/i);
  const verifiedReopenedIssue = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(verifiedReopenedIssue.state, 'open');
  assert.equal(parseIssueState(verifiedReopenedIssue.body).status, 'install-verified');
  assert.equal(verifiedReopenedIssue.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  const nextReopenedDiscovery = discoverCandidates([verifiedReopenedIssue], () => [{ event: 'reopened' }], 0);
  assert.deepEqual(nextReopenedDiscovery.include, []);
  assert.deepEqual(nextReopenedDiscovery.recovery, []);

  const oldReopen = { ...issue, labels: [] };
  writeFileSync(issuePath, JSON.stringify(oldReopen));
  writeFileSync(eventsPath, JSON.stringify([[{ event: 'reopened', created_at: '2026-11-20T12:00:30.000Z' }]]));
  assert.equal(runRecord(issue.number, proofPath, environment).status, 0);
  const verifiedOldReopen = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(verifiedOldReopen.state, 'open');
  assert.equal(parseIssueState(verifiedOldReopen.body).status, 'install-verified');
  assert.equal(verifiedOldReopen.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);

  writeFileSync(issuePath, JSON.stringify(issue));
  writeFileSync(eventsPath, JSON.stringify([[{ event: 'reopened', created_at: '2026-11-20T12:04:00.000Z' }]]));
  environment.MOCK_GH_FAIL_EVENTS = 'true';
  assert.notEqual(runRecord(issue.number, proofPath, environment).status, 0);
  const proofSavedBeforeEventsFailure = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(proofSavedBeforeEventsFailure.state, 'open');
  assert.equal(parseIssueState(proofSavedBeforeEventsFailure.body).status, 'install-verified');
  assert.equal(proofSavedBeforeEventsFailure.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);

  writeFileSync(issuePath, JSON.stringify(issue));
  writeFileSync(eventsPath, JSON.stringify([[]]));
  const failuresPath = join(root, 'transient-failures.json');
  writeFileSync(failuresPath, JSON.stringify({}));
  environment.MOCK_GH_FAIL_EVENTS = 'false';
  environment.MOCK_GH_TRANSIENT_FAIL_STEP = 'body';
  environment.MOCK_GH_FAILURES = failuresPath;
  assert.equal(runRecord(issue.number, proofPath, environment).status, 0);
  const completedAfterTransientFailure = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(completedAfterTransientFailure.state, 'closed');
  assert.equal(JSON.parse(readFileSync(failuresPath, 'utf8')).body, 1);

  const proofBeforeEventFailure = { ...issue, labels: [] };
  writeFileSync(issuePath, JSON.stringify(proofBeforeEventFailure));
  writeFileSync(eventsPath, JSON.stringify([[]]));
  const eventFailuresPath = join(root, 'event-failures.json');
  writeFileSync(eventFailuresPath, JSON.stringify({ calls: 0 }));
  environment.MOCK_GH_EVENT_FAILURES = eventFailuresPath;
  environment.MOCK_GH_FAIL_EVENTS_ONCE = 'true';
  const proofWithTransientEventFailure = runRecord(issue.number, proofPath, environment);
  assert.notEqual(proofWithTransientEventFailure.status, 0);
  const persistedProof = JSON.parse(readFileSync(issuePath, 'utf8'));
  assert.equal(persistedProof.state, 'open');
  assert.equal(parseIssueState(persistedProof.body).status, 'install-verified');
  assert.equal(persistedProof.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  delete environment.MOCK_GH_FAIL_EVENTS_ONCE;
  assert.equal(runRecord(issue.number, undefined, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(issuePath, 'utf8')).state, 'closed');

  const recoveryEventFailureIssue = { ...persistedProof, labels: [{ name: 'harmony-ohpm-install-verified' }] };
  writeFileSync(issuePath, JSON.stringify(recoveryEventFailureIssue));
  environment.MOCK_GH_FAIL_EVENTS = 'true';
  assert.notEqual(runRecord(issue.number, undefined, environment).status, 0);
  assert.deepEqual(JSON.parse(readFileSync(issuePath, 'utf8')), recoveryEventFailureIssue);
  environment.MOCK_GH_FAIL_EVENTS = 'false';

  const issue1500 = { ...issue, number: 1500, labels: [] };
  const proof1500Path = join(root, 'proof-1500.json');
  writeFileSync(issuePath, JSON.stringify(issue1500));
  writeFileSync(proof1500Path, JSON.stringify({ ...proof, issue: '1500' }));
  writeFileSync(eventsPath, JSON.stringify([[]]));
  const callsPath = join(root, 'gh-calls.json');
  writeFileSync(callsPath, JSON.stringify({}));
  environment.MOCK_GH_CALLS = callsPath;
  environment.MOCK_GH_TRANSIENT_FAIL_STEP = '';
  environment.MOCK_GH_FAIL_STEP = 'body-403';
  assert.notEqual(runRecord(1500, proof1500Path, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(callsPath, 'utf8')).body, 1, '403 is permanent and issue number 1500 is not a retry signal');
  writeFileSync(callsPath, JSON.stringify({}));
  environment.MOCK_GH_FAIL_STEP = 'body-429';
  assert.notEqual(runRecord(1500, proof1500Path, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(callsPath, 'utf8')).body, 1, 'rate limits wait for the next scheduled run');
} finally {
  rmSync(root, { recursive: true, force: true });
}

console.log('Harmony OHPM record workflow tests passed.');
