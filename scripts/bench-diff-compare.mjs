#!/usr/bin/env node
// Aggregates zig build bench --json samples, computes per-workload medians, compares base vs head and optional hardware-fingerprinted baselines, and exits non-zero on regression unless --warn-only is set.

import { existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export function computeMedian(values) {
  if (!Array.isArray(values) || values.length === 0) {
    throw new Error('Cannot compute median of empty sample list');
  }
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  if (sorted.length % 2 === 1) return sorted[mid];
  return (sorted[mid - 1] + sorted[mid]) / 2;
}

export function parseBenchJsonl(text, label) {
  const workloads = new Map();
  let parsedCount = 0;

  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || !line.startsWith('{')) continue;

    let record;
    try {
      record = JSON.parse(line);
    } catch (error) {
      throw new Error(`Invalid JSON line in ${label}: ${error.message}`);
    }

    if (!record || typeof record !== 'object') {
      throw new Error(`Malformed benchmark record in ${label}: expected object`);
    }

    const isV2 = record.schema_version === 2 && record.suite === 'jsbay-engine-bench';
    const name = isV2
      ? (typeof record.workload === 'string' && record.workload.length > 0 && typeof record.path === 'string' && record.path.length > 0
          ? `${record.workload}::${record.path}`
          : '')
      : (typeof record.name === 'string' ? record.name : '');

    if (!name) {
      throw new Error(`Malformed benchmark record in ${label}: missing workload name`);
    }

    parsedCount += 1;
    let entry = workloads.get(name);
    if (!entry) {
      entry = { name, samples: [], iqrSamples: [], skipped: false, reason: '', isV2 };
      workloads.set(name, entry);
    }

    if (isV2 ? record.status !== 'ok' : record.skipped === true) {
      entry.skipped = true;
      if (typeof record.reason === 'string' && record.reason.length > 0) {
        entry.reason = record.reason;
      } else if (isV2 && typeof record.status === 'string' && record.status.length > 0) {
        entry.reason = record.status;
      }
      continue;
    }

    const nsValue = isV2 ? record.p50_ns : record.ns_per_op;
    if (typeof nsValue !== 'number' || !Number.isFinite(nsValue) || nsValue <= 0) {
      throw new Error(`Malformed benchmark record in ${label} for ${name}: invalid ${isV2 ? 'p50_ns' : 'ns_per_op'}`);
    }
    entry.samples.push(nsValue);
    if (isV2 && typeof record.iqr_ns === 'number' && Number.isFinite(record.iqr_ns) && record.iqr_ns >= 0) {
      entry.iqrSamples.push(record.iqr_ns);
    }
  }

  if (parsedCount === 0) {
    throw new Error(`No benchmark JSON records found in ${label}`);
  }

  const summary = new Map();
  for (const [name, entry] of workloads.entries()) {
    if (entry.skipped || entry.samples.length === 0) {
      summary.set(name, {
        name,
        skipped: true,
        reason: entry.reason || 'skipped',
        medianNsPerOp: null,
        iqrNs: null,
        sampleCount: entry.samples.length,
      });
    } else {
      summary.set(name, {
        name,
        skipped: false,
        reason: '',
        medianNsPerOp: computeMedian(entry.samples),
        iqrNs: entry.iqrSamples.length > 0 ? computeMedian(entry.iqrSamples) : (entry.isV2 ? 0 : null),
        sampleCount: entry.samples.length,
      });
    }
  }
  return summary;
}

export function extractBaselineWorkloads(baseline) {
  const map = new Map();
  const list = Array.isArray(baseline.workloads)
    ? baseline.workloads
    : Array.isArray(baseline.records)
      ? baseline.records
      : Array.isArray(baseline.operations)
        ? baseline.operations
        : null;

  if (list) {
    for (const item of list) {
      if (!item || typeof item !== 'object') continue;
      const key =
        typeof item.name === 'string' && item.name.length > 0
          ? item.name
          : typeof item.workload === 'string' && item.workload.length > 0 && typeof item.path === 'string' && item.path.length > 0
            ? `${item.workload}::${item.path}`
            : '';
      if (!key) continue;

      if (item.skipped === true || (item.status && item.status !== 'ok')) {
        map.set(key, { skipped: true, nsPerOp: null, iqrNs: null });
        continue;
      }
      const value =
        typeof item.p50_ns === 'number'
          ? item.p50_ns
          : typeof item.median_ns_per_op === 'number'
            ? item.median_ns_per_op
            : item.ns_per_op;
      const iqrNs =
        typeof item.iqr_ns === 'number' && Number.isFinite(item.iqr_ns) && item.iqr_ns >= 0
          ? item.iqr_ns
          : null;
      if (typeof value === 'number' && Number.isFinite(value) && value > 0) {
        map.set(key, { skipped: false, nsPerOp: value, iqrNs });
      }
    }
    return map;
  }

  if (baseline.workloads && typeof baseline.workloads === 'object') {
    for (const [name, raw] of Object.entries(baseline.workloads)) {
      if (typeof raw === 'number' && Number.isFinite(raw) && raw > 0) {
        map.set(name, { skipped: false, nsPerOp: raw, iqrNs: null });
      } else if (raw && typeof raw === 'object') {
        if (raw.skipped === true || (raw.status && raw.status !== 'ok')) {
          map.set(name, { skipped: true, nsPerOp: null, iqrNs: null });
          continue;
        }
        const value =
          typeof raw.p50_ns === 'number'
            ? raw.p50_ns
            : typeof raw.median_ns_per_op === 'number'
              ? raw.median_ns_per_op
              : raw.ns_per_op;
        const iqrNs =
          typeof raw.iqr_ns === 'number' && Number.isFinite(raw.iqr_ns) && raw.iqr_ns >= 0
            ? raw.iqr_ns
            : null;
        if (typeof value === 'number' && Number.isFinite(value) && value > 0) {
          map.set(name, { skipped: false, nsPerOp: value, iqrNs });
        }
      }
    }
  }
  return map;
}

function normalizeOptimize(value) {
  return value === 'fast' ? 'ReleaseFast' : value;
}

export function fingerprintMatches(baseline, host) {
  return (
    typeof baseline?.cpu_model === 'string' &&
    typeof baseline?.backend === 'string' &&
    typeof baseline?.optimize === 'string' &&
    baseline.cpu_model === host.cpuModel &&
    baseline.backend === host.backend &&
    normalizeOptimize(baseline.optimize) === normalizeOptimize(host.optimize)
  );
}

export function compareSummaryMaps(baseMap, headMap, thresholdPct) {
  const orderedNames = [...baseMap.keys()];
  for (const name of headMap.keys()) {
    if (!baseMap.has(name)) orderedNames.push(name);
  }

  const rows = [];
  let hasRegression = false;
  let comparedCount = 0;

  for (const name of orderedNames) {
    const baseEntry = baseMap.get(name);
    const headEntry = headMap.get(name);

    if (!baseEntry || !headEntry || baseEntry.skipped || headEntry.skipped) {
      const reason = !baseEntry
        ? 'missing in base'
        : !headEntry
          ? 'missing in head'
          : baseEntry.skipped
            ? baseEntry.reason
            : headEntry.reason;
      rows.push({
        name,
        baseMedianNsPerOp: baseEntry && !baseEntry.skipped ? baseEntry.medianNsPerOp : null,
        headMedianNsPerOp: headEntry && !headEntry.skipped ? headEntry.medianNsPerOp : null,
        deltaPct: null,
        status: 'SKIPPED',
        reason,
      });
      continue;
    }

    const deltaNs = headEntry.medianNsPerOp - baseEntry.medianNsPerOp;
    const deltaPct = (deltaNs / baseEntry.medianNsPerOp) * 100;
    const hasNoiseGuard = baseEntry.iqrNs !== null || headEntry.iqrNs !== null;
    const noiseBand = hasNoiseGuard ? Math.max(5.0, (baseEntry.iqrNs ?? 0) + (headEntry.iqrNs ?? 0)) : 0;
    const isRegression = deltaPct > thresholdPct && (!hasNoiseGuard || deltaNs > noiseBand);
    if (isRegression) hasRegression = true;
    comparedCount += 1;

    rows.push({
      name,
      baseMedianNsPerOp: baseEntry.medianNsPerOp,
      headMedianNsPerOp: headEntry.medianNsPerOp,
      deltaPct,
      status: isRegression ? 'REGRESSION' : 'OK',
      reason: '',
    });
  }

  return { rows, hasRegression, comparedCount };
}

function formatNs(value) {
  return value === null ? '-' : value.toFixed(2);
}

function formatDelta(value) {
  if (value === null) return '-';
  const sign = value > 0 ? '+' : '';
  return `${sign}${value.toFixed(2)}%`;
}

export function formatTable(rows, baseColumnTitle = 'base median ns/op') {
  const headers = ['workload', baseColumnTitle, 'head median ns/op', 'delta%', 'status'];
  const stringRows = rows.map(row => [
    row.name,
    formatNs(row.baseMedianNsPerOp),
    formatNs(row.headMedianNsPerOp),
    formatDelta(row.deltaPct),
    row.status === 'SKIPPED' && row.reason ? `SKIPPED (${row.reason})` : row.status,
  ]);

  const widths = headers.map((header, column) => {
    let max = header.length;
    for (const cells of stringRows) {
      if (cells[column].length > max) max = cells[column].length;
    }
    return max;
  });

  const renderLine = cells =>
    [
      cells[0].padEnd(widths[0]),
      cells[1].padStart(widths[1]),
      cells[2].padStart(widths[2]),
      cells[3].padStart(widths[3]),
      cells[4].padEnd(widths[4]),
    ].join(' | ');

  const lines = [renderLine(headers), widths.map(w => '-'.repeat(w)).join('-|-')];
  for (const cells of stringRows) lines.push(renderLine(cells));
  return lines.join('\n');
}

function compareHeadAgainstBaseline(baselineData, baselinePath, headMap, thresholdPct) {
  const baselineEntries = extractBaselineWorkloads(baselineData);
  const baselineSummary = new Map();
  for (const name of headMap.keys()) {
    const entry = baselineEntries.get(name);
    if (!entry) continue;
    baselineSummary.set(name, {
      name,
      skipped: entry.skipped,
      reason: entry.skipped ? 'skipped in baseline' : '',
      medianNsPerOp: entry.nsPerOp,
      iqrNs: entry.iqrNs ?? null,
      sampleCount: baselineData.samples ?? 1,
    });
  }

  const comparison = compareSummaryMaps(baselineSummary, headMap, thresholdPct);
  return {
    matched: true,
    path: baselinePath,
    ...comparison,
  };
}

export function evaluateBenchDiff(options) {
  const baseMap = parseBenchJsonl(options.baseText, 'base');
  const headMap = parseBenchJsonl(options.headText, 'head');
  const ab = compareSummaryMaps(baseMap, headMap, options.thresholdPct);

  if (ab.comparedCount === 0) {
    throw new Error('Zero non-skipped workloads were common between base and head');
  }

  let baselineReport = {
    checked: false,
    matched: false,
    skippedReason: '',
    path: null,
    rows: [],
    hasRegression: false,
    comparedCount: 0,
  };

  const host = {
    cpuModel: options.cpuModel,
    backend: options.backend,
    optimize: options.optimize,
  };

  if (options.baselinePath) {
    const raw = JSON.parse(readFileSync(options.baselinePath, 'utf8'));
    baselineReport.checked = true;
    baselineReport.path = options.baselinePath;
    if (!fingerprintMatches(raw, host)) {
      baselineReport.matched = false;
      baselineReport.skippedReason = `hardware/config fingerprint mismatch for ${options.baselinePath} (baseline: cpu_model=${raw.cpu_model ?? 'unknown'}, backend=${raw.backend ?? 'unknown'}, optimize=${raw.optimize ?? 'unknown'}; host: cpu_model=${host.cpuModel}, backend=${host.backend}, optimize=${host.optimize})`;
    } else {
      const result = compareHeadAgainstBaseline(raw, options.baselinePath, headMap, options.thresholdPct);
      baselineReport = { checked: true, skippedReason: '', ...result };
    }
  } else if (!options.noAutoBaseline && options.baselinesDir && existsSync(options.baselinesDir)) {
    const files = readdirSync(options.baselinesDir)
      .filter(name => name.endsWith('.json'))
      .sort();

    if (files.length > 0) {
      baselineReport.checked = true;
      let matchedFile = null;
      let matchedJson = null;
      for (const file of files) {
        const candidatePath = join(options.baselinesDir, file);
        const candidateJson = JSON.parse(readFileSync(candidatePath, 'utf8'));
        if (fingerprintMatches(candidateJson, host)) {
          matchedFile = candidatePath;
          matchedJson = candidateJson;
          break;
        }
      }

      if (!matchedFile) {
        baselineReport.matched = false;
        baselineReport.skippedReason = `no matching baseline in ${options.baselinesDir} for cpu_model=${host.cpuModel}, backend=${host.backend}, optimize=${host.optimize}`;
      } else {
        const result = compareHeadAgainstBaseline(matchedJson, matchedFile, headMap, options.thresholdPct);
        baselineReport = { checked: true, skippedReason: '', ...result };
      }
    }
  }

  const hasRegression = ab.hasRegression || (baselineReport.matched && baselineReport.hasRegression);
  return { ab, baseline: baselineReport, hasRegression };
}

function parseArgs(argv) {
  const parsed = {
    baseSamples: '',
    headSamples: '',
    thresholdPct: 15,
    warnOnly: false,
    backend: 'quickjs_ng',
    optimize: 'ReleaseFast',
    cpuModel: 'unknown',
    os: '',
    arch: '',
    baselinePath: '',
    baselinesDir: '',
    noAutoBaseline: false,
    jsonOut: '',
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const nextValue = () => {
      if (i + 1 >= argv.length) throw new Error(`Missing value for ${arg}`);
      i += 1;
      return argv[i];
    };
    switch (arg) {
      case '--base-samples':
        parsed.baseSamples = nextValue();
        break;
      case '--head-samples':
        parsed.headSamples = nextValue();
        break;
      case '--threshold':
        parsed.thresholdPct = Number(nextValue());
        break;
      case '--warn-only':
        parsed.warnOnly = true;
        break;
      case '--backend':
        parsed.backend = nextValue();
        break;
      case '--optimize':
        parsed.optimize = nextValue();
        break;
      case '--cpu-model':
        parsed.cpuModel = nextValue();
        break;
      case '--os':
        parsed.os = nextValue();
        break;
      case '--arch':
        parsed.arch = nextValue();
        break;
      case '--baseline':
        parsed.baselinePath = nextValue();
        break;
      case '--baselines-dir':
        parsed.baselinesDir = nextValue();
        break;
      case '--no-auto-baseline':
        parsed.noAutoBaseline = true;
        break;
      case '--json-out':
        parsed.jsonOut = nextValue();
        break;
      default:
        throw new Error(`Unknown option: ${arg}`);
    }
  }

  if (!parsed.baseSamples || !parsed.headSamples) {
    throw new Error('Both --base-samples and --head-samples are required');
  }
  if (!Number.isFinite(parsed.thresholdPct) || parsed.thresholdPct < 0) {
    throw new Error(`Invalid --threshold value: ${parsed.thresholdPct}`);
  }
  return parsed;
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const baseText = readFileSync(args.baseSamples, 'utf8');
  const headText = readFileSync(args.headSamples, 'utf8');
  const report = evaluateBenchDiff({
    baseText,
    headText,
    thresholdPct: args.thresholdPct,
    backend: args.backend,
    optimize: args.optimize,
    cpuModel: args.cpuModel,
    baselinePath: args.baselinePath || null,
    baselinesDir: args.baselinesDir || null,
    noAutoBaseline: args.noAutoBaseline,
  });

  process.stdout.write(`${formatTable(report.ab.rows)}\n`);

  if (report.baseline.checked) {
    if (report.baseline.matched) {
      process.stdout.write(`\nBaseline (${report.baseline.path}):\n`);
      if (report.baseline.comparedCount > 0) {
        process.stdout.write(`${formatTable(report.baseline.rows, 'baseline ns/op')}\n`);
      } else {
        process.stdout.write('Baseline check skipped: no overlapping non-skipped workloads.\n');
      }
    } else {
      process.stdout.write(`\nBaseline check skipped: ${report.baseline.skippedReason}\n`);
    }
  }

  if (args.jsonOut) {
    const payload = {
      backend: args.backend,
      optimize: args.optimize,
      os: args.os,
      arch: args.arch,
      cpu_model: args.cpuModel,
      threshold_pct: args.thresholdPct,
      warn_only: args.warnOnly,
      has_regression: report.hasRegression,
      ab: report.ab,
      baseline: report.baseline,
    };
    writeFileSync(resolve(args.jsonOut), `${JSON.stringify(payload, null, 2)}\n`);
  }

  if (report.hasRegression) {
    if (args.warnOnly) {
      process.stderr.write(`WARN: benchmark regression exceeded ${args.thresholdPct}% (--warn-only enabled)\n`);
      process.exit(0);
    }
    process.stderr.write(`FAIL: benchmark regression exceeded ${args.thresholdPct}%\n`);
    process.exit(1);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    main();
  } catch (error) {
    process.stderr.write(`bench-diff error: ${error.message}\n`);
    process.exit(2);
  }
}
