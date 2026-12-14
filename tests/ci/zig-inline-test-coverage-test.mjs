import assert from 'node:assert/strict'
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import { test } from 'node:test'
import { analyzeZigSources, filterCoberturaInlineTests, filterMultipleCoberturaInlineTests } from '../../scripts/quality/zig-inline-test-coverage.mjs'

const xml = `<coverage line-rate="1" lines-covered="5" lines-valid="5"><packages><package name="bytecode_cache" line-rate="1" lines-covered="5" lines-valid="5"><classes><class filename="bytecode_cache/src/root.zig" line-rate="1" lines-covered="5" lines-valid="5"><lines><line number="1" hits="1"/><line number="2" hits="1"/><line number="3" hits="0"/><line number="4" hits="1"/><line number="5" hits="0"/></lines></class></classes></package></packages></coverage>`

test('removes AST test lines and recalculates class, package, and root line totals', () => {
  const result = filterCoberturaInlineTests(xml, new Map([
    ['bytecode_cache/src/root.zig', new Set([3, 4])],
  ]))
  assert.match(result, /<coverage line-rate="0\.667" lines-covered="2" lines-valid="3">/)
  assert.match(result, /<package name="bytecode_cache" line-rate="0\.667" lines-covered="2" lines-valid="3">/)
  assert.match(result, /<class filename="bytecode_cache\/src\/root.zig" line-rate="0\.667" lines-covered="2" lines-valid="3">/)
  assert.doesNotMatch(result, /<line number="3"|<line number="4"/)
})

test('fails closed when Cobertura contains method-level totals that cannot be reconciled by line filtering', () => {
  const withMethod = xml.replace('<lines><line number="1"', '<methods><method name="f"/></methods><lines><line number="1"')
  assert.throws(() => filterCoberturaInlineTests(withMethod, new Map([
    ['bytecode_cache/src/root.zig', new Set([3])],
  ])), /method-level data cannot be filtered/)
})

test('removes kcov placeholder branch attributes without presenting them as branch coverage', () => {
  const placeholdersV43 = xml
    .replace('<coverage ', '<coverage branch-rate="1.0" branches-covered="1.0" branches-rate="1.0" ')
    .replace('<package ', '<package branch-rate="1.0" ')
    .replace('<class ', '<class branch-rate="1.0" ')
  const resultV43 = filterCoberturaInlineTests(placeholdersV43, new Map([
    ['bytecode_cache/src/root.zig', new Set([3])],
  ]))
  assert.doesNotMatch(resultV43, /branch-rate|branches-covered|branches-rate|branches-valid/)

  const placeholdersV44 = xml
    .replace('<coverage ', '<coverage branch-rate="1.0" branches-covered="0" branches-valid="0" ')
    .replace('<package ', '<package branch-rate="1.0" ')
    .replace('<class ', '<class branch-rate="1.0" ')
  const resultV44 = filterCoberturaInlineTests(placeholdersV44, new Map([
    ['bytecode_cache/src/root.zig', new Set([3])],
  ]))
  assert.doesNotMatch(resultV44, /branch-rate|branches-covered|branches-rate|branches-valid/)
})

test('fails closed when Cobertura reports real branch data', () => {
  const realBranches = xml.replace('<coverage ', '<coverage branch-rate="0.5" branches-valid="4" branches-covered="2" ')
  assert.throws(() => filterCoberturaInlineTests(realBranches, new Map([
    ['bytecode_cache/src/root.zig', new Set([3])],
  ])), /branch data that cannot be filtered/)
  const conditions = xml.replace('<line number="3" hits="0"/>', '<line number="3" hits="0" branch="true" condition-coverage="50%"><conditions><condition number="0" type="jump" coverage="50%"/></conditions></line>')
  assert.throws(() => filterCoberturaInlineTests(conditions, new Map([
    ['bytecode_cache/src/root.zig', new Set([3])],
  ])), /branch condition data that cannot be filtered/)
})

test('fails closed when an AST result omits a Cobertura source class', () => {
  assert.throws(() => filterCoberturaInlineTests(xml, new Map()), /AST result is missing source file bytecode_cache\/src\/root.zig/)
})

test('Zig AST ignores test words in comments and strings, and locates multiline and nested declarations', () => {
  const analyzed = analyzeZigSources([{
    filename: 'fixture.zig',
    source: `// test "comment" { }\nconst text = "test \\\"string\\\" { }";\nconst Nested = struct {\n    test "nested" {\n        _ = text;\n    }\n};\ntest\n"outer" {\n    const nested_text = "test";\n}\n`,
  }])
  assert.deepEqual([...analyzed.get('fixture.zig').lines].sort((a, b) => a - b), [4, 5, 6, 8, 9, 10, 11])
  assert.deepEqual([...analyzed.get('fixture.zig').mixed], [])
})

test('Zig AST reports same-line production tokens as an unsafe mixed line', () => {
  const analyzed = analyzeZigSources([{
    filename: 'mixed.zig',
    source: `const production = 1; test "inline" {\n    _ = production;\n}\n`,
  }])
  assert.deepEqual([...analyzed.get('mixed.zig').mixed], [1])
  assert.deepEqual([...analyzed.get('mixed.zig').lines], [1, 2, 3])
})

test('keeps in-memory AST probes outside the repository during concurrent package fetches', t => {
  const temporary = mkdtempSync(join(tmpdir(), 'jsbay-inline-probe-path-'))
  t.after(() => rmSync(temporary, { recursive: true, force: true }))
  const capturedSource = join(temporary, 'probe-path.txt')
  const fakeZig = join(temporary, 'zig')
  writeFileSync(fakeZig, `#!/usr/bin/env node\nconst fs = require('node:fs')\nfs.writeFileSync(${JSON.stringify(capturedSource)}, process.argv[3])\nprocess.stdout.write('ASTLINE 0 1\\n')\n`)
  chmodSync(fakeZig, 0o755)

  const analyzed = analyzeZigSources([{ filename: 'fixture.zig', source: 'test "fixture" {}\n' }], fakeZig)
  const probePath = readFileSync(capturedSource, 'utf8').trim()

  assert.ok(relative(resolve('.'), probePath).startsWith('..'), `AST probe must stay outside the package root: ${probePath}`)
  assert.deepEqual([...analyzed.get('fixture.zig').lines], [1])
})

test('validates test-class paths before filtering them through either report entry point', () => {
  const unsafeTestClass = '<coverage lines-valid="1" lines-covered="1"><class filename="../tests/escape.zig" lines-valid="1" lines-covered="1"><lines><line number="1" hits="1"/></lines></class></coverage>'

  assert.throws(() => filterCoberturaInlineTests(unsafeTestClass, new Map()), /Unsafe Cobertura source path: \.\.\/tests\/escape\.zig/)
  assert.throws(() => filterMultipleCoberturaInlineTests([unsafeTestClass], resolve('libs')), /Unsafe Cobertura source path: \.\.\/tests\/escape\.zig/)

  const ordinarySupport = '<coverage lines-valid="1" lines-covered="1"><class filename="zev/src/platform_support.zig" lines-valid="1" lines-covered="1"><lines><line number="1" hits="1"/></lines></class></coverage>'
  const preserved = filterCoberturaInlineTests(ordinarySupport, new Map([['zev/src/platform_support.zig', new Set()]]))
  assert.match(preserved, /filename="zev\/src\/platform_support\.zig"/)
})
