import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createSubmissionState, renderIssueState, renderIssueTitle, transitionIssueState, parseIssueState } from '../../scripts/harmony-ohpm-state.mjs';
import { selectVerifiedIssues } from '../../scripts/harmony-ohpm-monitor.mjs';

const mockGh = `#!/usr/bin/env node
import { readFileSync, writeFileSync } from 'node:fs';
const args = process.argv.slice(2);
const file = process.env.MOCK_GH_ISSUE;
const issue = JSON.parse(readFileSync(file, 'utf8'));
const fail = process.env.MOCK_GH_FAIL_STEP;
if (args[0] === 'api') {
  process.stdout.write(JSON.stringify(issue));
} else if (args[0] === 'issue' && args[1] === 'edit' && args.includes('--body-file')) {
  if (fail === 'body') process.exit(42);
  issue.body = readFileSync(args[args.indexOf('--body-file') + 1], 'utf8');
  writeFileSync(file, JSON.stringify(issue));
} else if (args[0] === 'issue' && args[1] === 'edit' && args.includes('--add-label')) {
  if (fail === 'label') process.exit(42);
  issue.labels.push({ name: args[args.indexOf('--add-label') + 1] });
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
    issue: { number: 42, state: 'open', title: renderIssueTitle(submitted), body: renderIssueState(submitted), labels: [] },
    proof: { issue: '42', identity: submitted },
  };
}

function runRecord(issueNumber, proofPath, environment) {
  const args = [resolve('scripts/harmony-ohpm-record.mjs'), String(issueNumber)];
  if (proofPath) args.push(proofPath);
  return spawnSync(process.execPath, args, { encoding: 'utf8', env: environment });
}

const root = mkdtempSync(join(tmpdir(), 'jsbay-ohpm-record-workflow-'));
try {
  const bin = join(root, 'bin');
  const issuePath = join(root, 'issue.json');
  const proofPath = join(root, 'proof.json');
  const ghPath = join(bin, 'gh');
  const { issue, proof } = makeSubmittedIssue();
  const serializedIdentity = proof.identity;
  assert.equal(typeof serializedIdentity.release_id, 'string');
  assert.equal(typeof serializedIdentity.source_sha, 'string');
  mkdirSync(bin);
  writeFileSync(ghPath, mockGh);
  chmodSync(ghPath, 0o755);
  writeFileSync(proofPath, JSON.stringify(proof));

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
    assert.equal(retry.status, 0, `${failStep} interruption should recover on retry`);
    const completed = JSON.parse(readFileSync(issuePath, 'utf8'));
    assert.equal(completed.state, 'closed');
    assert.equal(parseIssueState(completed.body).status, 'install-verified');
    assert.equal(completed.labels.some((label) => label.name === 'harmony-ohpm-install-verified'), true);
  }

  const oldLabel = { ...issue, labels: [{ name: 'harmony-ohpm-install-verified' }] };
  writeFileSync(issuePath, JSON.stringify(oldLabel));
  const environment = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    GITHUB_REPOSITORY: 'example/jsbay',
    GITHUB_RUN_ID: '88',
    MOCK_GH_ISSUE: issuePath,
  };
  assert.notEqual(runRecord(issue.number, undefined, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(issuePath, 'utf8')).state, 'open');
  assert.equal(runRecord(issue.number, proofPath, environment).status, 0);
  assert.equal(JSON.parse(readFileSync(issuePath, 'utf8')).state, 'closed');
} finally {
  rmSync(root, { recursive: true, force: true });
}

console.log('Harmony OHPM record workflow tests passed.');
