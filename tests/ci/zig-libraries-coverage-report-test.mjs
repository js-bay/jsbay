import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { resolve } from 'node:path'
import { test } from 'node:test'
import { filterCoberturaInlineTests } from '../../scripts/quality/zig-inline-test-coverage.mjs'

const script = resolve('scripts/quality/zig-libraries-coverage-report.mjs')
const packages = ['bytecode_cache', 'cmph', 'commonjs', 'debug_gate', 'hyper_box', 'inspector', 'inspector_transport', 'js_event_loop', 'simd_utf', 'zev']
const report = paths => '<coverage lines-valid="9" lines-covered="9">' + paths.map(path => '<class filename="' + path + '"><lines><line number="1" hits="1"/></lines></class>').join('') + '</coverage>'
const validate = input => spawnSync(process.execPath, [script], { input, encoding: 'utf8' })
const packageFiles = packages.map(name => name + '/src/root.zig')

test('accepts a merged report with implementation files from all ten package targets', () => {
  const result = validate(report(packageFiles))
  assert.equal(result.status, 0, result.stderr)
})

test('rejects a report missing a package target', () => {
  const result = validate(report(packageFiles.slice(1)))
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /missing package coverage/)
})

test('rejects test drivers and helper files in the coverage denominator', () => {
  for (const path of ['commonjs/src/tests.zig', 'inspector/src/protocol_tests.zig', 'zev/src/tests/helpers.zig', 'inspector_transport/src/test_client.zig']) {
    const paths = packageFiles.slice()
    paths[2] = path
    const result = validate(report(paths))
    assert.notEqual(result.status, 0, path)
    assert.match(result.stderr, /test source/)
  }
})

test('rejects non-Zig code from the library coverage report', () => {
  const paths = packageFiles.slice()
  paths[0] = 'bytecode_cache/src/cache.c'
  const result = validate(report(paths))
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /unsafe source path/)
})

test('rejects source paths outside the package set', () => {
  const paths = packageFiles.slice()
  paths[0] = 'src/runtime.zig'
  const result = validate(report(paths))
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /outside the package set/)
})

test('filters tracked test support modules before validating production coverage', () => {
  const testSources = [
    'inspector_transport/src/writer_test_support.zig',
    'zev/src/platform_test_main.zig',
    'zev/src/platform_test_support.zig',
    'zev/src/platform_test.zig',
  ]
  const rawReport = report([...packageFiles, ...testSources])
  const rawResult = validate(rawReport)
  assert.notEqual(rawResult.status, 0)
  assert.match(rawResult.stderr, /test source/)

  const astLines = new Map(packageFiles.map(path => [path, new Set()]))
  const filteredReport = filterCoberturaInlineTests(rawReport, astLines)
  for (const path of testSources) assert.doesNotMatch(filteredReport, new RegExp(path.replaceAll('/', '\\/')))
  assert.match(filteredReport, /<coverage[^>]*lines-valid="10"[^>]*lines-covered="10"/)
  assert.match(filteredReport, /<class filename="debug_gate\/src\/root\.zig"/)
  const result = validate(filteredReport)
  assert.equal(result.status, 0, result.stderr)
})

test('keeps filtered classes inside their original Cobertura package', () => {
  const classBlock = filename => `<class filename="${filename}" lines-covered="1" lines-valid="1"><lines><line number="1" hits="1"/></lines></class>`
  const packageBlock = (name, classes) => `<package name="${name}" lines-covered="${classes.length}" lines-valid="${classes.length}"><classes>${classes.join('')}</classes></package>`
  const packageBlocks = packageFiles.map(path => {
    const name = path.split('/')[0]
    const classes = [classBlock(path)]
    if (name === 'inspector_transport') classes.push(classBlock('inspector_transport/src/writer_test_support.zig'))
    return packageBlock(name, classes)
  })
  const rawReport = `<coverage lines-covered="11" lines-valid="11"><packages>${packageBlocks.join('')}</packages></coverage>`
  const astLines = new Map(packageFiles.map(path => [path, new Set()]))

  const filteredReport = filterCoberturaInlineTests(rawReport, astLines)
  const transportPackage = filteredReport.match(/<package name="inspector_transport"[^>]*>([\s\S]*?)<\/package>/)?.[1] ?? ''
  const zevPackage = filteredReport.match(/<package name="zev"[^>]*>([\s\S]*?)<\/package>/)?.[1] ?? ''

  assert.match(transportPackage, /filename="inspector_transport\/src\/root\.zig"/)
  assert.doesNotMatch(transportPackage, /filename="zev\/src\/root\.zig"/)
  assert.match(transportPackage, /lines-valid="1"/)
  assert.match(zevPackage, /filename="zev\/src\/root\.zig"/)
  assert.match(zevPackage, /lines-valid="1"/)
})
