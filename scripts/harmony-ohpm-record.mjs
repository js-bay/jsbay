import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { completeVerifiedIssue } from './harmony-ohpm-state.mjs';

export function runGh(args) {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      return execFileSync('gh', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    } catch (error) {
      const detail = error.stderr?.toString() ?? '';
      const retryable = /(?:^|[^0-9])(?:HTTP\s+)?(?:500|502|503|504)(?:\b|$)|ECONNRESET|ETIMEDOUT|connection reset|TLS handshake timeout|socket hang up|EAI_AGAIN/i.test(detail);
      if (!retryable || attempt === 2) {
        if (error.stderr) process.stderr.write(error.stderr);
        throw error;
      }
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 250 * (2 ** attempt));
    }
  }
  throw new Error('GitHub CLI retry loop ended unexpectedly');
}

function wasReopened(issue, repository) {
  const pages = JSON.parse(runGh([
    'api', '--paginate', '--slurp',
    `repos/${repository}/issues/${issue.number}/events?per_page=100`,
  ]));
  if (!Array.isArray(pages) || pages.some((page) => !Array.isArray(page))) {
    throw new Error('Invalid GitHub issue event history');
  }
  return pages.flat().some((event) => event?.event === 'reopened');
}

export function recordVerifiedIssue(issueNumber, proofPath, environment = process.env) {
  if (!/^[1-9]\d*$/.test(String(issueNumber))) throw new Error('Invalid OHPM issue number');
  if (!/^[^/]+\/[^/]+$/.test(environment.GITHUB_REPOSITORY ?? '')) throw new Error('Invalid GitHub repository');
  const repository = environment.GITHUB_REPOSITORY;
  const issue = JSON.parse(runGh(['api', `repos/${repository}/issues/${issueNumber}`]));
  if (issue.state === 'closed') return;
  const proof = proofPath ? JSON.parse(readFileSync(proofPath, 'utf8')) : null;
  if (proof && String(proof.issue) !== String(issueNumber)) throw new Error('OHPM proof issue does not match the requested issue');

  const completion = completeVerifiedIssue(issue, {
    identity: proof?.identity,
    runId: environment.GITHUB_RUN_ID,
    runAttempt: environment.GITHUB_RUN_ATTEMPT ?? '1',
    time: new Date().toISOString(),
  });
  let reopened = false;
  if (!proof) {
    reopened = wasReopened(issue, repository);
    if (reopened) {
      runGh(['issue', 'edit', String(issueNumber), '--repo', repository, '--add-label', 'harmony-ohpm-install-verified']);
      runGh(['issue', 'edit', String(issueNumber), '--repo', repository, '--add-label', 'harmony-ohpm-manual-review']);
      console.error(`::notice::OHPM issue #${issueNumber} was reopened and is now marked for manual review.`);
      return;
    }
  }
  const temp = mkdtempSync(join(tmpdir(), 'jsbay-ohpm-record-'));
  try {
    const bodyPath = join(temp, 'issue.md');
    writeFileSync(bodyPath, completion.body);
    runGh(['issue', 'edit', String(issueNumber), '--repo', repository, '--body-file', bodyPath]);
    runGh(['issue', 'edit', String(issueNumber), '--repo', repository, '--add-label', 'harmony-ohpm-install-verified']);
    if (completion.close) {
      if (proof) {
        try {
          reopened = wasReopened(issue, repository);
        } catch (error) {
          console.error(`::warning::OHPM verification was recorded for issue #${issueNumber}, but reopening history could not be checked; the issue remains open for recovery.`);
          throw error;
        }
      }
      if (reopened) {
        runGh(['issue', 'edit', String(issueNumber), '--repo', repository, '--add-label', 'harmony-ohpm-manual-review']);
        console.error(`::notice::OHPM verification was recorded for reopened issue #${issueNumber}; it remains open for manual review.`);
      } else {
        runGh(['issue', 'close', String(issueNumber), '--repo', repository]);
      }
    }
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
