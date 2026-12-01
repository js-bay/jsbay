import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { test } from 'node:test'

const script = resolve('scripts/quality/dotnet-style.sh')

function run(t, mode) {
  const dir = mkdtempSync(join(tmpdir(), 'jsbay-dotnet-probe-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const dotnet = join(dir, 'dotnet')
  const calls = join(dir, 'calls')
  writeFileSync(dotnet, `#!/bin/bash
if [ "$1" = --version ]; then echo 8.0.426; exit 0; fi
echo call >> "$CALLS"
count=$(wc -l < "$CALLS")
if [ "$FAKE_MODE" = persistent ] || { [ "$FAKE_MODE" = transient ] && [ "$count" -eq 1 ]; }; then
  echo 'Unable to locate dotnet CLI. Ensure that it is on the PATH.' >&2
  exit 4
fi
if [ "$FAKE_MODE" = formatting ]; then echo 'WHITESPACE violation' >&2; exit 2; fi
`, { mode: 0o755 })
  const result = spawnSync('bash', [script, 'check'], { encoding: 'utf8', env: { ...process.env, DOTNET: dotnet, CALLS: calls, FAKE_MODE: mode, TMPDIR: dir } })
  return { ...result, calls: readFileSync(calls, 'utf8').trim().split('\n').length }
}

test('a transient CLI probe failure is retried and the full style check completes', (t) => {
  const result = run(t, 'transient')
  assert.equal(result.status, 0, result.stderr)
  assert.equal(result.calls, 5)
})

test('a persistent CLI probe failure remains a failure', (t) => {
  const result = run(t, 'persistent')
  assert.equal(result.status, 4)
  assert.equal(result.calls, 2)
})

test('formatting violations fail without retry', (t) => {
  const result = run(t, 'formatting')
  assert.equal(result.status, 2)
  assert.equal(result.calls, 1)
  assert.match(result.stderr, /WHITESPACE violation/)
})
