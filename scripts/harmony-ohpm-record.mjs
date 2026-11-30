import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { completeVerifiedIssue } from './harmony-ohpm-state.mjs';

function runGh(args) {
  return execFileSync('gh', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] });
}

export function recordVerifiedIssue(issueNumber, proofPath, environment = process.env) {
  if (!/^[1-9]\d*$/.test(String(issueNumber))) throw new Error('Invalid OHPM issue number');
  if (!/^[^/]+\/[^/]+$/.test(environment.GITHUB_REPOSITORY ?? '')) throw new Error('Invalid GitHub repository');
  const issue = JSON.parse(runGh(['api', `repos/${environment.GITHUB_REPOSITORY}/issues/${issueNumber}`]));
  const proof = proofPath ? JSON.parse(readFileSync(proofPath, 'utf8')) : null;
  const completion = completeVerifiedIssue(issue, {
    identity: proof?.identity,
    runId: environment.GITHUB_RUN_ID,
    runAttempt: environment.GITHUB_RUN_ATTEMPT ?? '1',
    time: new Date().toISOString(),
  });
  if (issue.state === 'closed' && !completion.close) return;

  const temp = mkdtempSync(join(tmpdir(), 'jsbay-ohpm-record-'));
  try {
    const bodyPath = join(temp, 'issue.md');
    writeFileSync(bodyPath, completion.body);
    runGh(['issue', 'edit', String(issueNumber), '--repo', environment.GITHUB_REPOSITORY, '--body-file', bodyPath]);
    runGh(['issue', 'edit', String(issueNumber), '--repo', environment.GITHUB_REPOSITORY, '--add-label', 'harmony-ohpm-install-verified']);
    if (completion.close) runGh(['issue', 'close', String(issueNumber), '--repo', environment.GITHUB_REPOSITORY]);
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    if (process.argv.length < 3 || process.argv.length > 4) throw new Error('Usage: harmony-ohpm-record.mjs <issue-number> [proof.json]');
    recordVerifiedIssue(process.argv[2], process.argv[3]);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
