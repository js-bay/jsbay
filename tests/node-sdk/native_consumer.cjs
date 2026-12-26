'use strict'

const assert = require('node:assert/strict')
const addon = require('../../sdk/node')
const bufferVectors = require('../fixtures/napi-buffer-boundaries.json')
const { createHostVector, guestVectorProgram } = require('../fixtures/napi-buffer-vectors.cjs')

async function main() {
  const capabilities = addon.Engine.capabilities()
  assert.equal(typeof capabilities.backend, 'string')
  assert.equal(typeof capabilities.sourceDebugger, 'boolean')
  assert.equal(typeof capabilities.bytecodeCache, 'boolean')
  if (process.env.JSBAY_NODE_DISABLE_INSPECTOR_TRANSPORT === '1') {
    assert.equal(capabilities.sourceDebugger, true)
    const noTransportEngine = addon.Engine.create()
    try { assert.throws(() => noTransportEngine.inspectorStart(0), /transport may be disabled/) }
    finally { noTransportEngine.close() }
  }
  const engine = addon.Engine.create()
  for (const source of [Buffer.from('40+2'), new Uint8Array([255, 52, 48, 43, 50, 255]).subarray(1, 5), new DataView(new Uint8Array([255, 52, 48, 43, 50, 255]).buffer, 1, 4), new Uint8Array([52, 48, 43, 50]).buffer]) {
    assert.equal(engine.evaluate(source), 42)
    const value = engine.evaluateValue(source)
    try { assert.equal(value.toNumber(), 42) } finally { value.close() }
    assert.equal(await engine.evaluateAsync(source), 42)
  }
  for (const source of [new Uint8Array(0), new ArrayBuffer(0), new DataView(new ArrayBuffer(0))]) {
    assert.equal(engine.evaluate(source), undefined)
  }
  for (const source of [Buffer.from([255]), Buffer.from([0xe2, 0x82])]) {
    assert.throws(() => engine.evaluate(source))
    assert.throws(() => engine.evaluateValue(source))
    await assert.rejects(engine.evaluateAsync(source))
    await assert.rejects(engine.postScript(source))
  }
  assert.throws(() => engine.evaluate(Buffer.from('40+2\0@')))
  for (const Type of [
    Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array,
    ...(typeof Float16Array === 'function' ? [Float16Array] : []),
    Int32Array, Uint32Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array,
  ]) {
    const padded = new Uint8Array(24).fill(255)
    padded.set(Buffer.from('40+2    '), 8)
    const source = new Type(padded.buffer, 8, 8 / Type.BYTES_PER_ELEMENT)
    assert.equal(engine.evaluate(source), 42, Type.name)
  }
  const shared = new Uint8Array(new SharedArrayBuffer(6))
  shared.set([255, 52, 48, 43, 50, 255])
  for (const source of [shared.subarray(1, 5), Buffer.from(shared.buffer, 1, 4), new DataView(shared.buffer, 1, 4)]) {
    assert.equal(engine.evaluate(source), 42, 'shared view source')
    const value = engine.value(source)
    try { assert.deepEqual(new Uint8Array(value.copyBuffer()), new Uint8Array([52, 48, 43, 50])) } finally { value.close() }
  }
  const resizable = new ArrayBuffer(8, { maxByteLength: 16 })
  const outOfBounds = new Uint8Array(resizable, 4, 4)
  const outOfBoundsData = new DataView(resizable, 4, 4)
  resizable.resize(2)
  for (const source of [outOfBounds, outOfBoundsData]) {
    assert.throws(() => engine.evaluate(source))
    assert.throws(() => engine.postScript(source))
  }
  const detached = new ArrayBuffer(4)
  const detachedView = new Uint8Array(detached)
  structuredClone(detached, { transfer: [detached] })
  for (const source of [detached, detachedView, {}, null]) {
    assert.throws(() => engine.evaluate(source))
    assert.throws(() => engine.postScript(source))
  }

  try {
    engine.setExecutionTimeLimit(0)
    engine.setExecutionBudget(0)
    if (capabilities.memoryLimit) {
      engine.setMemoryLimit(0)
    } else {
      assert.throws(
        () => engine.setMemoryLimit(0),
        error => error.code === 'JSBAY_UNSUPPORTED',
        'a backend without heap-limit support reports JSBAY_UNSUPPORTED'
      )
    }
    assert.equal(typeof engine.resourceUsage().pending_bytes, 'bigint')
    assert.equal(typeof engine.memoryUsage().malloc_size, 'bigint')
    assert.equal(engine.evaluate('1 + 2', 'number.js'), 3)
    assert.deepEqual(engine.evaluate('({ name: "ok", list: [1, true, null] })', 'object.js'), { name: 'ok', list: [1, true, null] })
    assert.deepEqual(engine.evaluate('({ nested: [undefined, { value: 3 }] })', 'nested.js'), { nested: [undefined, { value: 3 }] })
    const binary = engine.evaluate('new Uint8Array([3, 4, 5])', 'binary.js')
    assert.deepEqual([...new Uint8Array(binary)], [3, 4, 5])
    engine.bind('copyView', () => new DataView(Uint8Array.from([1, 7, 9]).buffer, 1, 2))
    assert.deepEqual([...new Uint8Array(engine.evaluate('copyView()'))], [7, 9])
    // Each SDK keeps its own native invocation and ownership checks.
    let vectorJson
    engine.bind('boundaryVectorJson', () => vectorJson)
    for (const [index, vector] of bufferVectors.entries()) {
      const { bytes, view } = createHostVector(vector)
      const name = `boundaryVector${index}`
      engine.bind(name, () => view)
      // Retain the guest result before mutating the host, without copying it back yet.
      engine.evaluate(`globalThis.__boundaryHostBuffer = ${name}(); undefined`)
      assert.equal(engine.evaluate('__boundaryHostBuffer instanceof ArrayBuffer'), true, `${vector.name}: host-to-guest ArrayBuffer result contract`)
      bytes.fill(255)
      assert.deepEqual(engine.evaluate('Array.from(new Uint8Array(__boundaryHostBuffer))'), vector.expected, `${vector.name}: host-to-guest source isolation`)
      engine.evaluate('new Uint8Array(__boundaryHostBuffer).fill(17); undefined')
      assert.ok(bytes.every(byte => byte === 255), `${vector.name}: host-to-guest destination isolation`)
      vectorJson = JSON.stringify(vector)
      engine.evaluate('globalThis.__boundaryVectorJson = boundaryVectorJson(); undefined')
      const guest = engine.evaluate(guestVectorProgram)
      assert.ok(guest instanceof ArrayBuffer, `${vector.name}: guest-to-host ArrayBuffer result contract`)
      const copied = new Uint8Array(guest)
      engine.evaluate('__boundaryGuestBytes.fill(254); undefined')
      assert.deepEqual([...copied], vector.expected, `${vector.name}: guest-to-host source isolation`)
      copied.fill(253)
      assert.equal(engine.evaluate('__boundaryGuestBytes.every(byte => byte === 254)'), true, `${vector.name}: guest-to-host destination isolation`)
      engine.evaluate('delete globalThis.__boundaryHostBuffer; delete globalThis.__boundaryGuestBytes; delete globalThis.__boundaryVectorJson; undefined')
    }
    engine.bind('copyNumber', value => value)
    assert.ok(Number.isNaN(engine.evaluate('copyNumber(NaN)')))
    assert.equal(engine.evaluate('copyNumber(Infinity)'), Infinity)
    assert.ok(Object.is(engine.evaluate('copyNumber(-0)'), -0))
    engine.bind('sum', (a, b) => a + b)
    assert.equal(engine.evaluate('sum(19, 23)', 'bind.js'), 42)
    engine.bindAsync('immediate', value => ({ value, ok: true }))
    assert.deepEqual(await engine.evaluateAsync('immediate(7)', 'async-value.js'), { value: 7, ok: true })
    engine.bindAsync('later', value => new Promise(resolve => setTimeout(() => resolve(value + 1), 1)))
    assert.equal(await engine.evaluateAsync('later(41)', 'async-promise.js'), 42)
    engine.bindAsync('failed', () => Promise.reject(new Error('expected rejection')))
    await assert.rejects(engine.evaluateAsync('failed()', 'async-reject.js'), /expected rejection/)
    engine.bind('copy', value => ({ value, nested: [undefined, new Uint8Array([8, 9])] }))
    const copied = engine.evaluate('copy(5)', 'copy.js')
    assert.equal(copied.value, 5)
    assert.deepEqual(copied.nested.slice(0, 1), [undefined])
    assert.deepEqual([...new Uint8Array(copied.nested[1])], [8, 9])
    engine.bind('circular', () => { const value = {}; value.self = value; return value })
    assert.throws(() => engine.evaluate('circular()', 'circular.js'))
    engine.bind('unsupported', () => () => 1)
    assert.throws(() => engine.evaluate('unsupported()', 'unsupported.js'))
    engine.bindAsync('pending', () => new Promise(resolve => setTimeout(() => resolve(1), 20)))
    const pending = engine.evaluateAsync('pending()', 'pending-close.js')
    engine.close()
    await assert.rejects(pending, /closed/)
    await engine.closeAsync()
  } finally {
    engine.close()
  }
  assert.throws(() => engine.evaluate('1', 'closed.js'))
  const first = addon.Engine.create()
  const second = addon.Engine.create()
  try {
    assert.equal(first.evaluate('6 * 7'), 42)
    first.close()
    assert.equal(second.evaluate('20 + 22'), 42)
  } finally {
    first.close()
    second.close()
  }
  const syncEngine = addon.Engine.create({ mode: 'synchronous' })
  try {
    assert.equal(typeof syncEngine.id, 'bigint')
    assert.equal(syncEngine.evaluate('40 + 2'), 42)
    syncEngine.bind('addTwo', (a, b) => a + b)
    assert.equal(syncEngine.evaluate('addTwo(20, 22)'), 42)
    assert.throws(() => syncEngine.evaluate('throw new TypeError("sync boom")'), /sync boom/)
    assert.equal(await syncEngine.evaluateAsync('Promise.resolve(99)'), 99)
  } finally {
    await syncEngine.closeAsync()
  }
  assert.ok(!addon.Engine.listEngines().includes(syncEngine.id), 'synchronous closeAsync destroys native engine')
  assert.equal(typeof global.gc, 'function', 'native_consumer.cjs must run with --expose-gc')
  const createUnclosedSync = () => {
    const unclosed = addon.Engine.create({ mode: 'synchronous' })
    assert.equal(unclosed.evaluate('1 + 1'), 2)
    const pending = unclosed.evaluateAsync('new Promise(() => {})')
    assert.ok(addon.Engine.listEngines().includes(unclosed.id), 'synchronous engine is live before GC')
    return { id: unclosed.id, pending }
  }
  const leaked = createUnclosedSync()
  const leakedRejection = assert.rejects(leaked.pending, /JsBay engine closed/)
  for (let attempt = 0; attempt < 10 && addon.Engine.listEngines().includes(leaked.id); attempt++) {
    global.gc()
    await new Promise(resolve => setImmediate(resolve))
  }
  assert.ok(!addon.Engine.listEngines().includes(leaked.id), 'unclosed synchronous engine is destroyed on GC')
  await leakedRejection
  console.log('node SDK consumer passed')
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
