import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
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

test('supports jsbay-engine-bench schema v2 records and noise-guarded baseline matching', () => {
  const v2Row = (workload, path, p50Ns, iqrNs = 1.0, backend = 'quickjs_ng', status = 'ok') =>
    JSON.stringify({
      schema_version: 2,
      suite: 'jsbay-engine-bench',
      backend,
      optimize: 'fast',
      workload,
      category: 'calls',
      path,
      status,
      p50_ns: p50Ns,
      iqr_ns: iqrNs,
      reason: status === 'ok' ? '' : 'unsupported on backend',
    });

  withTempDir(dir => {
    const baselinesDir = join(dir, 'baselines');
    mkdirSync(baselinesDir, { recursive: true });
    writeFileSync(
      join(baselinesDir, 'apple-m4.json'),
      JSON.stringify({
        schema_version: 2,
        suite: 'jsbay-engine-bench',
        backend: 'quickjs_ng',
        optimize: 'fast',
        cpu_model: 'Apple M4',
        workloads: [
          { workload: 'local_i32', path: 'jsbay', status: 'ok', p50_ns: 2.0, iqr_ns: 0.5 },
          { workload: 'call_js_0', path: 'jsbay', status: 'ok', p50_ns: 100.0, iqr_ns: 2.0 },
          { workload: 'bytecode_only', path: 'jsbay', status: 'unsupported', reason: 'unsupported' },
        ],
      }),
    );

    const withinNoise = evaluateBenchDiff({
      baseText: [
        v2Row('local_i32', 'jsbay', 2.0, 0.5),
        v2Row('call_js_0', 'jsbay', 100.0, 2.0),
        v2Row('bytecode_only', 'jsbay', 1.0, 0.0, 'quickjs_ng', 'unsupported'),
      ].join('\n'),
      headText: [
        // +50% on a 2ns op is +1ns, well below the 5ns noise floor.
        v2Row('local_i32', 'jsbay', 3.0, 0.5),
        v2Row('call_js_0', 'jsbay', 105.0, 2.0),
        v2Row('bytecode_only', 'jsbay', 1.0, 0.0, 'quickjs_ng', 'unsupported'),
      ].join('\n'),
      thresholdPct: 15,
      backend: 'quickjs_ng',
      optimize: 'ReleaseFast',
      cpuModel: 'Apple M4',
      baselinesDir,
    });
    assert.equal(withinNoise.baseline.matched, true);
    assert.equal(withinNoise.hasRegression, false);

    const regressed = evaluateBenchDiff({
      baseText: [v2Row('call_js_0', 'jsbay', 100.0, 2.0)].join('\n'),
      headText: [v2Row('call_js_0', 'jsbay', 140.0, 2.0)].join('\n'),
      thresholdPct: 15,
      backend: 'quickjs_ng',
      optimize: 'ReleaseFast',
      cpuModel: 'Apple M4',
      baselinesDir,
    });
    assert.equal(regressed.baseline.matched, true);
    assert.equal(regressed.ab.hasRegression, true);
    assert.equal(regressed.baseline.hasRegression, true);
    assert.equal(regressed.hasRegression, true);
  });
});

test('bench-diff.sh rejects invalid arguments and supports --help', () => {
  const helpRun = spawnSync('bash', [benchDiffScript, '--help'], { encoding: 'utf8' });
  assert.equal(helpRun.status, 0);
  assert.match(helpRun.stdout, /Usage: scripts\/bench-diff\.sh/);

  const badSamples = spawnSync('bash', [benchDiffScript, '--samples', '0'], { encoding: 'utf8' });
  assert.equal(badSamples.status, 64);

  for (const unsupported of ['escargot', 'hermes']) {
    const unsupportedRun = spawnSync('bash', [benchDiffScript, '--backend', unsupported], { encoding: 'utf8' });
    assert.equal(unsupportedRun.status, 64);
    assert.match(unsupportedRun.stderr, /unsupported backend/);
  }

  const badCompare = spawnSync(process.execPath, [compareScript], { encoding: 'utf8' });
  assert.equal(badCompare.status, 2);
});

test('bench-diff.sh populates base worktree from committed submodule tree even with dirty local edits', () => {
  withTempDir(dir => {
    const subOrigin = join(dir, 'quickjs-origin');
    const mainRepo = join(dir, 'main-repo');
    const fakeBin = join(dir, 'bin');
    const captureFile = join(dir, 'captured.txt');

    mkdirSync(subOrigin, { recursive: true });
    mkdirSync(join(mainRepo, 'scripts'), { recursive: true });
    mkdirSync(join(mainRepo, 'bench', 'baselines'), { recursive: true });
    mkdirSync(fakeBin, { recursive: true });

    const runGit = (cwd, args) => {
      const res = spawnSync('git', ['-C', cwd, ...args], {
        encoding: 'utf8',
        env: {
          ...process.env,
          GIT_AUTHOR_NAME: 'Bench Test',
          GIT_AUTHOR_EMAIL: 'bench@example.invalid',
          GIT_COMMITTER_NAME: 'Bench Test',
          GIT_COMMITTER_EMAIL: 'bench@example.invalid',
        },
      });
      assert.equal(res.status, 0, `git ${args.join(' ')} failed: ${res.stderr}`);
      return res.stdout.trim();
    };

    runGit(subOrigin, ['init', '-b', 'main']);
    writeFileSync(join(subOrigin, 'engine.txt'), 'committed-base\n');
    runGit(subOrigin, ['add', 'engine.txt']);
    runGit(subOrigin, ['commit', '-m', 'init submodule']);

    runGit(mainRepo, ['init', '-b', 'main']);
    writeFileSync(join(mainRepo, 'scripts', 'bench-diff.sh'), readFileSync(benchDiffScript, 'utf8'));
    writeFileSync(join(mainRepo, 'scripts', 'bench-diff-compare.mjs'), readFileSync(compareScript, 'utf8'));
    runGit(mainRepo, ['add', 'scripts/bench-diff.sh', 'scripts/bench-diff-compare.mjs']);
    runGit(mainRepo, ['commit', '-m', 'add bench-diff scripts']);

    const addSub = spawnSync('git', ['-C', mainRepo, '-c', 'protocol.file.allow=always', 'submodule', 'add', subOrigin, 'vendor/quickjs'], {
      encoding: 'utf8',
      env: {
        ...process.env,
        GIT_AUTHOR_NAME: 'Bench Test',
        GIT_AUTHOR_EMAIL: 'bench@example.invalid',
        GIT_COMMITTER_NAME: 'Bench Test',
        GIT_COMMITTER_EMAIL: 'bench@example.invalid',
      },
    });
    assert.equal(addSub.status, 0, addSub.stderr);
    runGit(mainRepo, ['commit', '-m', 'pin quickjs submodule']);

    // Dirty the submodule working tree at the same pinned commit; base worktree must stay clean.
    writeFileSync(join(mainRepo, 'vendor', 'quickjs', 'engine.txt'), 'dirty-head\n');
    writeFileSync(join(mainRepo, 'vendor', 'quickjs', 'untracked.txt'), 'local-only\n');

    const fakeZig = join(fakeBin, 'zig');
    writeFileSync(
      fakeZig,
      `#!/usr/bin/env bash
set -euo pipefail
for arg in "$@"; do
  if [ "$arg" = "--help" ]; then
    exit 0
  fi
done
state=$(cat vendor/quickjs/engine.txt)
untracked=no
if [ -e vendor/quickjs/untracked.txt ]; then untracked=yes; fi
printf '%s|%s|%s\\n' "$(pwd -P)" "$state" "$untracked" >> ${JSON.stringify(captureFile)}
if [ "$state" = "dirty-head" ]; then
  printf '{"name":"eval_throughput","backend":"quickjs_ng","iters":1000,"elapsed_ns":100000,"ops_per_sec":10000000,"ns_per_op":100}\\n'
else
  printf '{"name":"eval_throughput","backend":"quickjs_ng","iters":1000,"elapsed_ns":100000,"ops_per_sec":10000000,"ns_per_op":100}\\n'
fi
`,
    );
    chmodSync(fakeZig, 0o755);

    const run = spawnSync(
      'bash',
      [join(mainRepo, 'scripts', 'bench-diff.sh'), '--base', 'main', '--samples', '1', '--no-auto-baseline'],
      {
        encoding: 'utf8',
        env: { ...process.env, ZIG: fakeZig, TMPDIR: dir },
      },
    );
    assert.equal(run.status, 0, `stderr:\n${run.stderr}\nstdout:\n${run.stdout}`);

    const lines = readFileSync(captureFile, 'utf8').trim().split('\n');
    assert.equal(lines.length, 2);
    assert.match(lines[0], /\|committed-base\|no$/);
    assert.match(lines[1], /\|dirty-head\|yes$/);
  });
});
