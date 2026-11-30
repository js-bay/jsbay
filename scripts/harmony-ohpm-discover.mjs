import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { selectRecordCandidates, selectTrackingIssues, selectVerifiedIssues, trackingSlot } from './harmony-ohpm-monitor.mjs';

export function parseIssueEventPages(pages, issueNumber) {
  if (!Array.isArray(pages) || pages.some((page) => !Array.isArray(page))) throw new Error(`Invalid event history for issue ${issueNumber}`);
  return pages.flat();
}

export function readIssueEvents(issueNumber, repository, execute = execFileSync) {
  const output = execute('gh', [
    'api', '--paginate', '--slurp',
    `repos/${repository}/issues/${issueNumber}/events?per_page=100`,
  ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  return parseIssueEventPages(JSON.parse(output), issueNumber);
}

export function discoverCandidates(issues, readEvents, slot = trackingSlot()) {
  const pending = selectTrackingIssues(issues, slot, Number.MAX_SAFE_INTEGER);
  const recovery = selectVerifiedIssues(issues);
  const reopened = [];
  const eventFailures = [];
  const records = [];
  for (const candidate of selectRecordCandidates(pending, recovery, slot)) {
    if (candidate.mode === 'verify') {
      records.push(candidate);
      continue;
    }
    try {
      const events = readEvents(candidate.issue);
      if (!Array.isArray(events)) throw new Error('Invalid issue event history');
      if (events.some((event) => event?.event === 'reopened')) {
        reopened.push(candidate.issue);
        records.push({ ...candidate, mode: 'manual-review' });
      } else {
        records.push(candidate);
      }
    } catch {
      eventFailures.push(candidate.issue);
    }
  }
  return {
    include: records.filter((item) => item.mode === 'verify').map(({ mode, ...item }) => item),
    recovery: records.filter((item) => ['recover', 'manual-review'].includes(item.mode)).map(({ mode, ...item }) => item),
    records,
    reopened,
    eventFailures,
  };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const repository = process.env.GITHUB_REPOSITORY;
    if (!/^[^/]+\/[^/]+$/.test(repository ?? '')) throw new Error('Invalid GitHub repository');
    const issues = JSON.parse(readFileSync(0, 'utf8'));
    const result = discoverCandidates(issues, (number) => readIssueEvents(number, repository));
    for (const number of result.reopened) console.error(`::notice::Skipping recovery for manually reopened OHPM issue #${number}`);
    for (const number of result.eventFailures) console.error(`::warning::Could not inspect reopen history for OHPM issue #${number}; recovery was deferred.`);
    process.stdout.write(JSON.stringify(result));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
