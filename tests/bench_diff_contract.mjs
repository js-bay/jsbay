import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  compareSummaryMaps,
  computeMedian,
  evaluateBenchDiff,
  parseBenchJsonl,
} from '../scripts/bench-diff-compare.mjs';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const benchDiffScript = join(repoRoot, 'scripts', 'bench-diff.sh');
const compareScript = join(repoRoot, 'scripts', 'bench-diff-compare.mjs');

function withTempDir(body) {
  const dir = mkdtempSync(join(tmpdir(), 'jsbay-bench-diff-contract-'));
  try {
    body(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function rowJson(name, nsPerOp, backend = 'quickjs_ng') {
  return JSON.stringify({
    name,
    backend,
    iters: 1000,
    elapsed_ns: Math.round(nsPerOp * 1000),
    ops_per_sec: Number((1e9 / nsPerOp).toFixed(2)),
    ns_per_op: nsPerOp,
  });
}

function skippedJson(name, reason = 'unsupported', backend = 'quickjs_ng') {
  return JSON.stringify({ name, backend, skipped: true, reason });
}

test('computeMedian handles odd and even sample counts regardless of order', () => {
  assert.equal(computeMedian([30, 10, 20]), 20);
  assert.equal(computeMedian([40, 10, 30, 20]), 25);
  assert.equal(computeMedian([42.5]), 42.5);
});

test('parseBenchJsonl ignores non-JSON compiler output and computes per-workload medians', () => {
  const sampleText = [
    'info: compiling bench',
    rowJson('eval_throughput', 120),
    rowJson('native_fn_call', 30),
    rowJson('eval_throughput', 100),
    rowJson('native_fn_call', 20),
    rowJson('eval_throughput', 140),
    rowJson('native_fn_call', 40),
  ].join('\n');

  const summary = parseBenchJsonl(sampleText, 'test');
  assert.equal(summary.get('eval_throughput').medianNsPerOp, 120);
  assert.equal(summary.get('native_fn_call').medianNsPerOp, 30);
});

test('compareSummaryMaps flags REGRESSION only when slowdown exceeds threshold', () => {
  const base = parseBenchJsonl([rowJson('a', 100), rowJson('b', 100), skippedJson('c', 'no_support')].join('\n'), 'base');
  const headOk = parseBenchJsonl([rowJson('a', 115), rowJson('b', 90), skippedJson('c', 'no_support')].join('\n'), 'head');
  const okResult = compareSummaryMaps(base, headOk, 15);
  assert.equal(okResult.hasRegression, false);
  assert.equal(okResult.rows.find(r => r.name === 'a').status, 'OK');
  assert.equal(okResult.rows.find(r => r.name === 'b').status, 'OK');
  assert.equal(okResult.rows.find(r => r.name === 'c').status, 'SKIPPED');

  const headRegressed = parseBenchJsonl([rowJson('a', 116), rowJson('b', 95), rowJson('c', 999)].join('\n'), 'head');
  const regResult = compareSummaryMaps(base, headRegressed, 15);
  assert.equal(regResult.hasRegression, true);
  assert.equal(regResult.rows.find(r => r.name === 'a').status, 'REGRESSION');
  assert.equal(regResult.rows.find(r => r.name === 'c').status, 'SKIPPED');
});

test('bench-diff.sh exits non-zero on regression, exits 0 when within threshold, and honors --warn-only', () => {
  withTempDir(dir => {
    const baseFile = join(dir, 'base.jsonl');
    const okHeadFile = join(dir, 'head-ok.jsonl');
    const regHeadFile = join(dir, 'head-reg.jsonl');

    writeFileSync(
      baseFile,
      [
        rowJson('eval_throughput', 100),
        rowJson('eval_throughput', 110),
        rowJson('eval_throughput', 90),
        rowJson('native_fn_call', 20),
        rowJson('native_fn_call', 22),
        rowJson('native_fn_call', 18),
      ].join('\n') + '\n',
    );
    writeFileSync(
      okHeadFile,
      [
        rowJson('eval_throughput', 110),
        rowJson('eval_throughput', 112),
        rowJson('eval_throughput', 108),
        rowJson('native_fn_call', 19),
        rowJson('native_fn_call', 21),
        rowJson('native_fn_call', 20),
      ].join('\n') + '\n',
    );
    writeFileSync(
      regHeadFile,
      [
        rowJson('eval_throughput', 130),
        rowJson('eval_throughput', 125),
        rowJson('eval_throughput', 135),
        rowJson('native_fn_call', 20),
        rowJson('native_fn_call', 20),
        rowJson('native_fn_call', 20),
      ].join('\n') + '\n',
    );

    const passRun = spawnSync(
      'bash',
      [
        benchDiffScript,
        '--base-samples', baseFile,
        '--head-samples', okHeadFile,
        '--threshold', '15',
        '--no-auto-baseline',
      ],
      { encoding: 'utf8' },
    );
    assert.equal(passRun.status, 0, passRun.stderr);
    assert.match(passRun.stdout, /workload\s+\|\s+base median ns\/op\s+\|\s+head median ns\/op\s+\|\s+delta%\s+\|\s+status/);
    assert.match(passRun.stdout, /eval_throughput.*OK/);

    const failRun = spawnSync(
      'bash',
      [
        benchDiffScript,
        '--base-samples', baseFile,
        '--head-samples', regHeadFile,
        '--threshold', '15',
        '--no-auto-baseline',
      ],
      { encoding: 'utf8' },
    );
    assert.equal(failRun.status, 1);
    assert.match(failRun.stdout, /eval_throughput.*REGRESSION/);

    const warnRun = spawnSync(
      'bash',
      [
        benchDiffScript,
        '--base-samples', baseFile,
        '--head-samples', regHeadFile,
        '--threshold', '15',
        '--no-auto-baseline',
        '--warn-only',
      ],
      { encoding: 'utf8' },
    );
    assert.equal(warnRun.status, 0, warnRun.stderr);
    assert.match(warnRun.stdout, /eval_throughput.*REGRESSION/);
    assert.match(warnRun.stderr, /WARN: benchmark regression exceeded 15%/);
  });
});

test('baseline comparison skips numeric assertion on fingerprint mismatch and enforces on match', () => {
  withTempDir(dir => {
    const baseFile = join(dir, 'base.jsonl');
    const headFile = join(dir, 'head.jsonl');
    const mismatchBaseline = join(dir, 'mismatch.json');
    const matchBaseline = join(dir, 'match.json');

    writeFileSync(baseFile, `${rowJson('eval_throughput', 100)}\n`);
    writeFileSync(headFile, `${rowJson('eval_throughput', 100)}\n`);

    // A mismatched baseline with an extreme 1 ns/op target must be skipped rather than failing as a regression.
    writeFileSync(
      mismatchBaseline,
      JSON.stringify({
        schema_version: 1,
        backend: 'quickjs_ng',
        optimize: 'ReleaseFast',
        cpu_model: 'Different Reference CPU',
        workloads: [{ name: 'eval_throughput', ns_per_op: 1 }],
      }),
    );

    const skippedRun = spawnSync(
      'bash',
      [
        benchDiffScript,
        '--base-samples', baseFile,
        '--head-samples', headFile,
        '--backend', 'quickjs_ng',
        '--cpu-model', 'Host Reference CPU',
        '--baseline', mismatchBaseline,
      ],
      { encoding: 'utf8' },
    );
    assert.equal(skippedRun.status, 0, skippedRun.stderr);
    assert.match(skippedRun.stdout, /Baseline check skipped: hardware\/config fingerprint mismatch/);

    writeFileSync(
      matchBaseline,
      JSON.stringify({
        schema_version: 1,
        backend: 'quickjs_ng',
        optimize: 'ReleaseFast',
        cpu_model: 'Host Reference CPU',
        workloads: [{ name: 'eval_throughput', ns_per_op: 50 }],
      }),
    );

    const matchedFailRun = spawnSync(
      'bash',
      [
        benchDiffScript,
        '--base-samples', baseFile,
        '--head-samples', headFile,
        '--backend', 'quickjs_ng',
        '--cpu-model', 'Host Reference CPU',
        '--baseline', matchBaseline,
        '--threshold', '15',
      ],
      { encoding: 'utf8' },
    );
    assert.equal(matchedFailRun.status, 1);
    assert.match(matchedFailRun.stdout, /Baseline \(.*match\.json\):/);
    assert.match(matchedFailRun.stdout, /eval_throughput.*REGRESSION/);
  });
});

test('auto-discovers matching baseline in baselines-dir and skips when none match', () => {
  withTempDir(dir => {
    const baselinesDir = join(dir, 'baselines');
    mkdirSync(baselinesDir, { recursive: true });
    writeFileSync(
      join(baselinesDir, 'host.json'),
      JSON.stringify({
        schema_version: 1,
        backend: 'quickjs_ng',
        optimize: 'ReleaseFast',
        cpu_model: 'Apple M4',
        workloads: { eval_throughput: { ns_per_op: 100 } },
      }),
    );

    const unmatched = evaluateBenchDiff({
      baseText: `${rowJson('eval_throughput', 100)}\n`,
      headText: `${rowJson('eval_throughput', 100)}\n`,
      thresholdPct: 15,
      backend: 'jsc',
      optimize: 'ReleaseFast',
      cpuModel: 'Apple M4',
      baselinesDir,
    });
    assert.equal(unmatched.baseline.checked, true);
    assert.equal(unmatched.baseline.matched, false);
    assert.equal(unmatched.hasRegression, false);

    const matched = evaluateBenchDiff({
      baseText: `${rowJson('eval_throughput', 100)}\n`,
      headText: `${rowJson('eval_throughput', 120)}\n`,
      thresholdPct: 15,
      backend: 'quickjs_ng',
      optimize: 'ReleaseFast',
      cpuModel: 'Apple M4',
      baselinesDir,
    });
    assert.equal(matched.baseline.checked, true);
    assert.equal(matched.baseline.matched, true);
    assert.equal(matched.baseline.hasRegression, true);
    assert.equal(matched.hasRegression, true);
  });
});

test('bench-diff.sh rejects invalid arguments and supports --help', () => {
  const helpRun = spawnSync('bash', [benchDiffScript, '--help'], { encoding: 'utf8' });
  assert.equal(helpRun.status, 0);
  assert.match(helpRun.stdout, /Usage: scripts\/bench-diff\.sh/);

  const badSamples = spawnSync('bash', [benchDiffScript, '--samples', '0'], { encoding: 'utf8' });
  assert.equal(badSamples.status, 64);

  const badCompare = spawnSync(process.execPath, [compareScript], { encoding: 'utf8' });
  assert.equal(badCompare.status, 2);
});
