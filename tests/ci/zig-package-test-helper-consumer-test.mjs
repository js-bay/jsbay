import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { test } from 'node:test'

const root = resolve('.')

test('the fetched source package contains and can load the package-test build helper', t => {
  const temporary = mkdtempSync(join(tmpdir(), 'jsbay-package-test-consumer-'))
  t.after(() => rmSync(temporary, { recursive: true, force: true }))
  const localCache = join(temporary, 'local-cache')
  const extractRoot = join(temporary, 'extract')
  mkdirSync(extractRoot)

  const packageId = execFileSync('zig', ['fetch', '--cache-dir', localCache, '.'], { cwd: root, encoding: 'utf8' }).trim()
  const environmentOutput = execFileSync('zig', ['env'], { encoding: 'utf8' })
  const globalCache = process.env.ZIG_GLOBAL_CACHE_DIR ?? environmentOutput.match(/\.global_cache_dir = "([^"]+)"/)?.[1]
  assert.ok(globalCache, 'zig env must provide a global cache directory')
  const archive = join(globalCache, 'p', packageId + '.tar.gz')
  assert.ok(existsSync(archive), 'zig fetch must create a package archive')

  const extracted = spawnSync('tar', ['-xzf', archive, '-C', extractRoot], { encoding: 'utf8' })
  assert.equal(extracted.status, 0, extracted.stderr)
  const consumerRoot = join(extractRoot, packageId)
  assert.ok(existsSync(join(consumerRoot, 'tools/build/package_test_suites.zig')))

  const consumerBuild = spawnSync('zig', ['build', '--help'], { cwd: consumerRoot, encoding: 'utf8' })
  assert.equal(consumerBuild.status, 0, consumerBuild.stderr)
  assert.match(consumerBuild.stdout, /test-packages\s+Run independent package suites/)
  assert.match(consumerBuild.stdout, /-Dpackage-test-llvm=\[bool\]/)
})
