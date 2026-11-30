import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { stateFromIssue } from './harmony-ohpm-state.mjs';
import { validHarmonyVersion } from './validate-harmony-version.mjs';

export function trackingSlot(now = Date.now()) {
  return Math.floor(now / 21600000);
}

export function selectTrackingIssues(issues, slot = trackingSlot(), limit = 256) {
  const candidates = new Map();
  for (const issue of issues) {
    if (!Number.isSafeInteger(issue.number) || issue.number <= 0) continue;
    let state;
    try { state = stateFromIssue(issue); } catch { continue; }
    if (!['submitting', 'submitted', 'submit-unknown'].includes(state.status)) continue;
    const key = `${state.version}:${state.backend}`;
    if (candidates.has(key)) candidates.set(key, null);
    else candidates.set(key, { issue: issue.number, version: state.version, backend: state.backend });
  }
  return rotateCandidates([...candidates.values()].filter(Boolean), limit, slot);
}

function rotateCandidates(candidates, limit, slot) {
  const count = Math.min(candidates.length, limit);
  if (count === candidates.length) return candidates;
  const start = (slot * count) % candidates.length;
  return Array.from({ length: count }, (_, i) => candidates[(start + i) % candidates.length]);
}

export function selectRecordCandidates(pending, recovery, slot = trackingSlot()) {
  const pendingBase = pending.length > 0 && recovery.length > 0 ? 128 : pending.length > 0 ? 256 : 0;
  const recoveryBase = pending.length > 0 && recovery.length > 0 ? 128 : recovery.length > 0 ? 256 : 0;
  let pendingCount = Math.min(pending.length, pendingBase);
  let recoveryCount = Math.min(recovery.length, recoveryBase);
  let remaining = 256 - pendingCount - recoveryCount;
  const pendingExtra = Math.min(pending.length - pendingCount, remaining);
  pendingCount += pendingExtra;
  remaining -= pendingExtra;
  recoveryCount += Math.min(recovery.length - recoveryCount, remaining);
  return [
    ...rotateCandidates(pending, pendingCount, slot).map((item) => ({ ...item, mode: 'verify' })),
    ...rotateCandidates(recovery, recoveryCount, slot).map((item) => ({ ...item, mode: 'recover' })),
  ];
}

export function selectRecordMatrix(records, artifacts) {
  const available = new Set(artifacts);
  return records.filter((item) => ['recover', 'manual-review'].includes(item.mode) || available.has(`harmony-proof-${item.issue}`));
}

export function selectVerifiedIssues(issues) {
  const verified = [];
  for (const issue of issues) {
    if (!Number.isSafeInteger(issue.number) || issue.number <= 0) continue;
    try {
      const state = stateFromIssue(issue);
      const manualReview = Array.isArray(issue.labels) && issue.labels.some((label) => label.name === 'harmony-ohpm-manual-review');
      if (state.status === 'install-verified' && !manualReview) verified.push({ issue: issue.number, version: state.version, backend: state.backend });
    } catch { /* Invalid issue records are never candidates for automatic closure. */ }
  }
  return verified;
}

export function untrackedReleasePackages(releases, issues, now = Date.now()) {
  const tracked = new Set();
  for (const issue of issues) {
    try {
      const state = stateFromIssue(issue);
      tracked.add(`${state.release_id}:${state.version}:${state.backend}`);
    } catch { /* Other issues are not publication records. */ }
  }
  const missing = [];
  for (const release of releases) {
    const version = typeof release.tag_name === 'string' && release.tag_name.startsWith('v') ? release.tag_name.slice(1) : '';
    const published = Date.parse(release.published_at);
    if (release.draft || !validHarmonyVersion(version) || !Number.isFinite(published) || now - published < 86400000 || !Array.isArray(release.assets)) continue;
    const backends = ['quickjs', 'quickjs_ng'];
    if (!backends.some(backend => release.assets.some(asset => asset.name === `jsbay-${version}-harmony-${backend}-arm64-v8a.har`))) continue;
    for (const backend of backends) {
      if (!tracked.has(`${release.id}:${version}:${backend}`)) missing.push(`${version} ${backend}`);
    }
  }
  return missing;
}

export function registryIntegrity(status, body, version) {
  if (!validHarmonyVersion(version)) throw new Error('Invalid package version');
  if (status === 404) return null;
  if (status !== 200) throw new Error(`OHPM returned HTTP ${status}`);
  let registry;
  try { registry = JSON.parse(body); } catch { throw new Error('Invalid OHPM JSON'); }
  if (!registry || typeof registry !== 'object' || Array.isArray(registry) || (registry.versions != null && (typeof registry.versions !== 'object' || Array.isArray(registry.versions)))) throw new Error('Invalid OHPM metadata');
  const entry = registry.versions?.[version];
  if (entry == null) return null;
  const integrity = entry?.dist?.integrity;
  if (typeof integrity !== 'string' || !integrity.startsWith('sha512-')) throw new Error('Invalid OHPM integrity');
  return integrity;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv[2] === 'filter-records') {
    const records = JSON.parse(process.env.RECORD_CANDIDATES ?? 'null');
    const artifacts = JSON.parse(readFileSync(0, 'utf8'));
    process.stdout.write(JSON.stringify(selectRecordMatrix(records, artifacts)));
  } else if (process.argv[2] === 'probe') {
    const result = registryIntegrity(Number(process.argv[3]), readFileSync(process.argv[5], 'utf8'), process.argv[4]);
    process.stdout.write(result ?? 'not-public');
  } else if (process.argv[2] === 'reconcile') {
    const input = JSON.parse(readFileSync(0, 'utf8'));
    const missing = untrackedReleasePackages(input.releases, input.issues);
    for (const item of missing) console.error(`::error::No OHPM submission record for ${item}`);
    if (missing.length) process.exitCode = 1;
  } else {
    const input = JSON.parse(readFileSync(0, 'utf8'));
    process.stdout.write(JSON.stringify({ include: selectTrackingIssues(input) }));
  }
}
