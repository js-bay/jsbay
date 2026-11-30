import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';
import { runGh } from './harmony-ohpm-record.mjs';

const labels = [
  { name: 'harmony-ohpm-install-verified', color: '0e8a16', description: 'OHPM package installed and consumer built' },
  { name: 'harmony-ohpm-manual-review', color: 'fbca04', description: 'OHPM issue reopened and requires manual review' },
];

export function prepareLabels(repository, run = runGh) {
  if (!/^[^/]+\/[^/]+$/.test(repository ?? '')) throw new Error('Invalid GitHub repository');
  for (const label of labels) {
    try {
      run(['label', 'create', label.name, '--repo', repository, '--color', label.color, '--description', label.description]);
    } catch {
      run(['api', `repos/${repository}/labels/${label.name}`]);
    }
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    prepareLabels(process.env.GITHUB_REPOSITORY);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
