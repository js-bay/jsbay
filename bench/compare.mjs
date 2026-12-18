#!/usr/bin/env node
// Aggregates cross-backend JSONL benchmark records into Markdown reports and performs noise-aware regression comparisons.

import fs from 'node:fs';
import os from 'node:os';

function parseArgs(argv) {
  const opts = {
    report: null,
    baseline: null,
    candidate: null,
    markdown: null,
    thresholdPct: 15.0,
    noFail: false,
    allowMismatch: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--report' && i + 1 < argv.length) {
      opts.report = argv[++i];
    } else if (arg.startsWith('--report=')) {
      opts.report = arg.slice('--report='.length);
    } else if (arg === '--baseline' && i + 1 < argv.length) {
      opts.baseline = argv[++i];
    } else if (arg.startsWith('--baseline=')) {
      opts.baseline = arg.slice('--baseline='.length);
    } else if (arg === '--candidate' && i + 1 < argv.length) {
      opts.candidate = argv[++i];
    } else if (arg.startsWith('--candidate=')) {
      opts.candidate = arg.slice('--candidate='.length);
    } else if (arg === '--markdown' && i + 1 < argv.length) {
      opts.markdown = argv[++i];
    } else if (arg.startsWith('--markdown=')) {
      opts.markdown = arg.slice('--markdown='.length);
    } else if (arg.startsWith('--threshold-pct=')) {
      opts.thresholdPct = Number.parseFloat(arg.slice('--threshold-pct='.length));
    } else if (arg === '--no-fail') {
      opts.noFail = true;
    } else if (arg === '--allow-mismatch') {
      opts.allowMismatch = true;
    } else if (arg === '--help' || arg === '-h') {
      console.log('Usage: compare.mjs (--report <results.jsonl> | --baseline <base.jsonl> --candidate <cand.jsonl>) [--threshold-pct=15] [--markdown <out.md>] [--no-fail] [--allow-mismatch]');
      process.exit(0);
    } else {
      console.error(`unknown argument: ${arg}`);
      process.exit(2);
    }
  }
  return opts;
}

function readJsonl(filePath) {
  const raw = fs.readFileSync(filePath, 'utf8');
  const records = [];
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const obj = JSON.parse(trimmed);
    if (obj.schema_version !== 2 || obj.suite !== 'jsbay-engine-bench') {
      throw new Error(`unexpected benchmark record schema in ${filePath}`);
    }
    records.push(obj);
  }
  if (records.length === 0) {
    throw new Error(`no benchmark records found in ${filePath}`);
  }
  return records;
}

function fmtNs(val) {
  if (val === null || val === undefined || Number.isNaN(val)) return '-';
  if (val >= 1_000_000) return `${(val / 1_000_000).toFixed(2)}ms`;
  if (val >= 10_000) return `${(val / 1_000).toFixed(1)}us`;
  return `${val.toFixed(1)}ns`;
}

function fmtInt(val) {
  if (val === null || val === undefined || Number.isNaN(val)) return '-';
  return Math.round(val).toLocaleString('en-US');
}

function generateReport(records) {
  const backends = [];
  const workloads = [];
  const map = new Map();

  for (const rec of records) {
    if (!backends.includes(rec.backend)) backends.push(rec.backend);
    if (!workloads.some((w) => w.name === rec.workload)) {
      workloads.push({ name: rec.workload, category: rec.category });
    }
    map.set(`${rec.backend}::${rec.workload}::${rec.path}`, rec);
  }

  const lines = [];
  const optimize = records[0]?.optimize ?? 'unknown';
  lines.push('# JS Bay Engine Benchmark Report');
  lines.push('');
  lines.push(`- Host: \`${os.platform()} ${os.arch()}\` (${os.cpus()[0]?.model ?? 'unknown CPU'})`);
  lines.push(`- Optimize mode: \`${optimize}\``);
  lines.push(`- Backends: ${backends.map((b) => `\`${b}\``).join(', ')}`);
  lines.push('');

  for (const backend of backends) {
    lines.push(`## Backend: \`${backend}\``);
    lines.push('');
    lines.push('| Workload | Category | jsbay P50 | Native P50 | Overhead | P95 | IQR | Ops/sec | Extra |');
    lines.push('|---|---|---:|---:|---:|---:|---:|---:|---|');
    for (const wl of workloads) {
      const jr = map.get(`${backend}::${wl.name}::jsbay`);
      const nr = map.get(`${backend}::${wl.name}::native`);
      if (!jr) continue;
      if (jr.status !== 'ok') {
        lines.push(`| \`${wl.name}\` | ${wl.category} | unsupported | - | - | - | - | - | ${jr.reason ?? ''} |`);
        continue;
      }
      const nativeStr = nr && nr.status === 'ok' ? fmtNs(nr.p50_ns) : '-';
      let overheadStr = '-';
      if (nr && nr.status === 'ok' && nr.p50_ns > 0) {
        const diff = jr.p50_ns - nr.p50_ns;
        const sign = diff >= 0 ? '+' : '';
        const ratio = jr.p50_ns / nr.p50_ns;
        overheadStr = `${sign}${fmtNs(diff)} (${ratio.toFixed(2)}x)`;
      }
      const extras = [];
      if (jr.mib_per_sec !== undefined) extras.push(`${jr.mib_per_sec.toFixed(1)} MiB/s`);
      if (jr.extra_metric) {
        for (const [k, v] of Object.entries(jr.extra_metric)) {
          extras.push(`${k}=${v}`);
        }
      }
      lines.push(
        `| \`${wl.name}\` | ${wl.category} | ${fmtNs(jr.p50_ns)} | ${nativeStr} | ${overheadStr} | ${fmtNs(jr.p95_ns)} | ${fmtNs(jr.iqr_ns)} | ${fmtInt(jr.ops_per_sec)} | ${extras.join(', ') || '-'} |`,
      );
    }
    lines.push('');
  }

  if (backends.length > 1) {
    lines.push('## Cross-Backend jsbay P50 Comparison');
    lines.push('');
    lines.push(`| Workload | ${backends.map((b) => `\`${b}\``).join(' | ')} |`);
    lines.push(`|---|${backends.map(() => '---:').join('|')}|`);
    for (const wl of workloads) {
      const cols = backends.map((b) => {
        const rec = map.get(`${b}::${wl.name}::jsbay`);
        if (!rec) return '-';
        if (rec.status !== 'ok') return 'unsupported';
        return fmtNs(rec.p50_ns);
      });
      lines.push(`| \`${wl.name}\` | ${cols.join(' | ')} |`);
    }
    lines.push('');
  }

  return `${lines.join('\n')}\n`;
}

function compareRuns(baseRecords, candRecords, thresholdPct) {
  const baseMap = new Map();
  const candMap = new Map();
  for (const r of baseRecords) baseMap.set(`${r.backend}::${r.workload}::${r.path}`, r);
  for (const r of candRecords) candMap.set(`${r.backend}::${r.workload}::${r.path}`, r);

  const keys = Array.from(new Set([...baseMap.keys(), ...candMap.keys()])).sort();
  let regressions = 0;
  let improvements = 0;
  let mismatches = 0;

  const rows = [];
  for (const key of keys) {
    const b = baseMap.get(key);
    const c = candMap.get(key);
    if (!b || !c) {
      mismatches += 1;
      rows.push({
        key,
        backend: (c ?? b).backend,
        workload: (c ?? b).workload,
        path: (c ?? b).path,
        baseP50: b?.status === 'ok' ? fmtNs(b.p50_ns) : (b ? 'unsupported' : 'missing'),
        candP50: c?.status === 'ok' ? fmtNs(c.p50_ns) : (c ? 'unsupported' : 'missing'),
        deltaStr: '-',
        overheadDelta: '-',
        verdict: 'MISMATCH',
      });
      continue;
    }

    if (b.status !== 'ok' && c.status !== 'ok') continue;
    if (b.status !== 'ok' || c.status !== 'ok') {
      mismatches += 1;
      rows.push({
        key,
        backend: b.backend,
        workload: b.workload,
        path: b.path,
        baseP50: b.status === 'ok' ? fmtNs(b.p50_ns) : 'unsupported',
        candP50: c.status === 'ok' ? fmtNs(c.p50_ns) : 'unsupported',
        deltaStr: '-',
        overheadDelta: '-',
        verdict: 'STATUS_CHANGED',
      });
      continue;
    }

    const deltaNs = c.p50_ns - b.p50_ns;
    const deltaPct = b.p50_ns > 0 ? (deltaNs / b.p50_ns) * 100.0 : 0;
    const noiseBand = Math.max(5.0, (b.iqr_ns ?? 0) + (c.iqr_ns ?? 0));

    let verdict = 'PASS';
    if (deltaPct > thresholdPct && deltaNs > noiseBand) {
      verdict = 'REGRESSION';
      regressions += 1;
    } else if (deltaPct < -thresholdPct && -deltaNs > noiseBand) {
      verdict = 'IMPROVED';
      improvements += 1;
    }

    let overheadDelta = '-';
    if (b.path === 'jsbay') {
      const bn = baseMap.get(`${b.backend}::${b.workload}::native`);
      const cn = candMap.get(`${c.backend}::${c.workload}::native`);
      if (bn?.status === 'ok' && cn?.status === 'ok') {
        const baseOv = b.p50_ns - bn.p50_ns;
        const candOv = c.p50_ns - cn.p50_ns;
        const ovDiff = candOv - baseOv;
        const sign = ovDiff >= 0 ? '+' : '';
        overheadDelta = `${sign}${fmtNs(ovDiff)}`;
      }
    }

    const pctSign = deltaPct >= 0 ? '+' : '';
    rows.push({
      key,
      backend: b.backend,
      workload: b.workload,
      path: b.path,
      baseP50: fmtNs(b.p50_ns),
      candP50: fmtNs(c.p50_ns),
      deltaStr: `${pctSign}${deltaPct.toFixed(1)}% (${deltaNs >= 0 ? '+' : ''}${fmtNs(deltaNs)})`,
      overheadDelta,
      verdict,
    });
  }

  const lines = [];
  lines.push('# JS Bay Benchmark Regression Comparison');
  lines.push('');
  lines.push(`- Threshold: \`${thresholdPct.toFixed(1)}%\` (paired with IQR noise guard)`);
  lines.push(`- Summary: \`${regressions}\` regressions, \`${improvements}\` improvements, \`${mismatches}\` mismatches`);
  lines.push('');
  lines.push('| Backend | Workload | Path | Baseline P50 | Candidate P50 | Delta | ABI-Native Delta | Verdict |');
  lines.push('|---|---|---|---:|---:|---:|---:|---|');
  for (const r of rows) {
    lines.push(`| ${r.backend} | \`${r.workload}\` | ${r.path} | ${r.baseP50} | ${r.candP50} | ${r.deltaStr} | ${r.overheadDelta} | **${r.verdict}** |`);
  }
  lines.push('');
  return { markdown: `${lines.join('\n')}\n`, regressions, improvements, mismatches };
}

const opts = parseArgs(process.argv.slice(2));
if (opts.markdown && opts.baseline) {
  const baseReal = fs.realpathSync(opts.baseline);
  const baseStat = fs.statSync(baseReal);
  if (fs.existsSync(opts.markdown)) {
    const mdReal = fs.realpathSync(opts.markdown);
    const mdStat = fs.statSync(mdReal);
    if (mdReal === baseReal || (mdStat.dev === baseStat.dev && mdStat.ino === baseStat.ino)) {
      console.error(`refusing to overwrite baseline via --markdown: ${opts.markdown}`);
      process.exit(2);
    }
  }
}
if (opts.report) {
  const records = readJsonl(opts.report);
  const md = generateReport(records);
  if (opts.markdown) fs.writeFileSync(opts.markdown, md, 'utf8');
  process.stdout.write(md);
} else if (opts.baseline && opts.candidate) {
  const baseRecords = readJsonl(opts.baseline);
  const candRecords = readJsonl(opts.candidate);
  const res = compareRuns(baseRecords, candRecords, opts.thresholdPct);
  if (opts.markdown) fs.writeFileSync(opts.markdown, res.markdown, 'utf8');
  process.stdout.write(res.markdown);
  if ((res.regressions > 0 || (res.mismatches > 0 && !opts.allowMismatch)) && !opts.noFail) {
    process.exit(1);
  }
} else {
  console.error('specify --report <file> or both --baseline <file> and --candidate <file>');
  process.exit(2);
}
