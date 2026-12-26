'use strict'

const bufferVectors = require('../fixtures/napi-buffer-boundaries.json')
const { createHostVector, guestVectorProgram } = require('../fixtures/napi-buffer-vectors.cjs')

/* Executes against the same C++ N-API bridge as Harmony. Node supplies only the N-API host; it does not replace or mock any bridge or core behavior. */
const native = require(process.env.JSBAY_HARMONY_NODE)

function expect(condition, message) {
  if (!condition) throw new Error(message)
}
function expectThrow(operation, message) {
  let thrown = false
  try { operation() } catch (_) { thrown = true }
  expect(thrown, message)
}
function expectStatus(operation, status, message) {
  try { operation() } catch (error) {
    expect(error.status === status, `${message}: expected ${status}, received ${error.status}`)
    return
  }
  throw new Error(`${message}: did not throw`)
}
function release(value) { if (value) native.release(value) }

const Status = { INVALID_ARGUMENT: 2, INSTANCE_NOT_FOUND: 4, STALE_VALUE: 5 }
function text(value) { return new TextDecoder().decode(native.toUtf8(value)) }
function json(value) { return new TextDecoder().decode(native.toJson(value)) }
function expectJsError(operation, name, message) {
  try { operation() } catch (error) {
    expect(error.value, `${message}: exception must contain a Value`)
    const actual = native.get(error.value, 'name')
    try { expect(text(actual) === name, `${message}: expected ${name}, received ${text(actual)}`) }
    finally { release(actual); release(error.value) }
    return
  }
  throw new Error(`${message}: did not throw`)
}
function evaluated(engine, source, filename, body) {
  const value = native.evaluate(engine, source, filename)
  try { body(value) } finally { release(value) }
}

function checkObjectOperations(engine) {
  evaluated(engine, '(function P(x) { this.x = x })', 'construct.js', (point) => {
    const answer = native.newNumber(engine, 42)
    try {
      const built = native.construct(point, [answer])
      try {
        const x = native.get(built, 'x')
        try { expect(native.toNumber(x) === 42, 'construct passes arguments') }
        finally { release(x) }
        expect(native.instanceOf(built, point) === true, 'constructed value is instanceOf its constructor')
      } finally { release(built) }
    } finally { release(answer) }
  })
  evaluated(engine, '(function Q() { this.n = arguments.length })', 'construct-n.js', (counter) => {
    const built = native.construct(counter, [])
    try {
      const n = native.get(built, 'n')
      try { expect(native.toNumber(n) === 0, 'construct with an empty argument list') }
      finally { release(n) }
    } finally { release(built) }
  })
  evaluated(engine, "(function B() { throw new Error('ctor boom') })", 'ctor-boom.js', (boom) => {
    expectJsError(() => native.construct(boom, []), 'Error', 'construct propagates constructor throw')
  })
  evaluated(engine, '(() => 1)', 'arrow-construct.js', (arrow) => {
    expectJsError(() => native.construct(arrow, []), 'TypeError', 'construct rejects non-constructor')
  })

  evaluated(engine, '({ a: 1 })', 'has.js', (target) => {
    expect(native.has(target, 'a') === true, 'has own property')
    expect(native.has(target, 'toString') === true, 'has inherited property')
    expect(native.has(target, 'zzz') === false, 'has missing property is false')
  })
  const number = native.newNumber(engine, 42)
  try { expectJsError(() => native.has(number, 'a'), 'TypeError', 'has rejects non-object') }
  finally { release(number) }
  evaluated(engine, "new Proxy({}, { has(t, k) { throw new Error('trap') } })", 'has-trap.js', (trap) => {
    expectJsError(() => native.has(trap, 'a'), 'Error', 'has propagates Proxy trap throw')
  })

  evaluated(engine, "(() => { const o = { a: 1 }; Object.defineProperty(o, 'fixed', { value: 1, configurable: false }); return o })()", 'delete.js', (target) => {
    expect(native.deleteKey(target, 'a') === true, 'delete configurable property')
    expect(native.has(target, 'a') === false, 'deleted property is gone')
    expect(native.deleteKey(target, 'fixed') === false, 'delete non-configurable reports false')
    expect(native.has(target, 'fixed') === true, 'non-configurable property survives delete')
    expect(native.deleteKey(target, 'missing') === true, 'delete missing property is true')
  })
  const undefinedTarget = native.undefined(engine)
  try { expectJsError(() => native.deleteKey(undefinedTarget, 'a'), 'TypeError', 'delete rejects undefined') }
  finally { release(undefinedTarget) }
  const primitiveText = native.newString(engine, 'abc')
  try { expect(native.deleteKey(primitiveText, 'zz') === true, 'delete converts primitive with ToObject') }
  finally { release(primitiveText) }

  evaluated(engine, "(() => { const o = { b: 1, 2: 1, a: 1, 1: 1 }; Object.defineProperty(o, 'hidden', { value: 1, enumerable: false }); o[Symbol('s')] = 1; return o })()", 'keys.js', (target) => {
    const keys = native.keys(target)
    try { expect(json(keys) === '["1","2","b","a"]', `keys order and filtering: ${json(keys)}`) }
    finally { release(keys) }
  })
  evaluated(engine, '""', 'empty-string.js', (emptyStr) => {
    expect(native.toStringValue(emptyStr) === '', 'toStringValue on empty string');
    expect(native.toJsonStringValue(emptyStr) === '""', 'toJsonStringValue on empty string');
  });
  evaluated(engine, '({ hello: "世界", n: 42 })', 'json-string.js', (obj) => {
    expect(native.toJsonStringValue(obj) === '{"hello":"世界","n":42}', 'toJsonStringValue object');
  });
  evaluated(engine, '"hello\\u0000world"', 'nul-string.js', (nulStr) => {
    expect(native.toStringValue(nulStr) === 'hello\u0000world', 'toStringValue preserves embedded NUL');
  });
  evaluated(engine, "new Proxy({}, { ownKeys() { return ['z', 'y'] }, getOwnPropertyDescriptor() { return { value: 1, enumerable: true, configurable: true } } })", 'keys-proxy.js', (target) => {
    const keys = native.keys(target)
    try { expect(json(keys) === '["z","y"]', `keys follows Proxy ownKeys order: ${json(keys)}`) }
    finally { release(keys) }
  })
  const nullTarget = native.null(engine)
  try { expectJsError(() => native.keys(nullTarget), 'TypeError', 'keys rejects null') }
  finally { release(nullTarget) }

  evaluated(engine, '(class { static [Symbol.hasInstance](v) { return v === 7 } })', 'has-instance.js', (custom) => {
    const seven = native.newNumber(engine, 7)
    const eight = native.newNumber(engine, 8)
    try {
      expect(native.instanceOf(seven, custom) === true, 'instanceOf honors Symbol.hasInstance')
      expect(native.instanceOf(eight, custom) === false, 'instanceOf Symbol.hasInstance can decline')
    } finally { release(seven); release(eight) }
  })
  evaluated(engine, '[]', 'instance-array.js', (array) => {
    evaluated(engine, 'Array', 'instance-array-class.js', (arrayClass) => {
      expect(native.instanceOf(array, arrayClass) === true, 'instanceOf matches prototype chain')
    })
    evaluated(engine, 'Function', 'instance-function-class.js', (functionClass) => {
      expect(native.instanceOf(array, functionClass) === false, 'instanceOf rejects unrelated constructor')
    })
    evaluated(engine, '({})', 'instance-plain.js', (plain) => {
      expectJsError(() => native.instanceOf(array, plain), 'TypeError', 'instanceOf rejects non-callable constructor')
    })
  })
}

const { mkdtempSync, rmSync } = require('node:fs')
const cacheDirectory = mkdtempSync(require('node:path').join(require('node:os').tmpdir(), 'jsbay-byte-cache-'))
const engine = native.create()
let escaped
let borrowed
try {
  for (const source of [Buffer.from('40+2'), new Uint8Array([255, 52, 48, 43, 50, 255]).subarray(1, 5), new DataView(new Uint8Array([255, 52, 48, 43, 50, 255]).buffer, 1, 4)]) {
    evaluated(engine, source, 'bytes.js', value => expect(native.toNumber(value) === 42, 'UTF-8 source window'))
  }
  for (const source of [new ArrayBuffer(0), new Uint8Array(0), new DataView(new ArrayBuffer(0))]) {
    release(native.evaluate(engine, source, 'empty.js'))
  }
  for (const source of [Buffer.from([255]), Buffer.from([226, 130])]) {
    expectStatus(() => native.evaluate(engine, source, 'invalid.js'), Status.INVALID_ARGUMENT, 'invalid UTF-8 source')
    expect(!native.postScript(engine, source, 'invalid-post.js'), 'invalid UTF-8 submission rejected')
  }
  expectJsError(() => native.evaluate(engine, Buffer.from('40+2\0@'), 'nul.js'), 'SyntaxError', 'NUL must not truncate source')
  for (const Type of [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array]) {
    const padded = new Uint8Array(24).fill(255)
    padded.set(Buffer.from('40+2    '), 8)
    const source = new Type(padded.buffer, 8, 8 / Type.BYTES_PER_ELEMENT)
    evaluated(engine, source, 'typed-bytes.js', value => expect(native.toNumber(value) === 42, Type.name))
  }
  const resizable = new ArrayBuffer(8, { maxByteLength: 16 })
  const outOfBounds = new Uint8Array(resizable, 4, 4)
  const outOfBoundsData = new DataView(resizable, 4, 4)
  resizable.resize(2)
  for (const source of [outOfBounds, outOfBoundsData]) {
    expectThrow(() => native.evaluate(engine, source, 'bounds.js'), 'out-of-bounds source rejected')
    expectThrow(() => native.postScript(engine, source, 'bounds.js'), 'out-of-bounds submission rejected')
  }
  const detached = new ArrayBuffer(4)
  const view = new Uint8Array(detached)
  structuredClone(detached, { transfer: [detached] })
  for (const source of [detached, view, {}]) {
    expectThrow(() => native.evaluate(engine, source, 'detached.js'), 'invalid buffer rejected')
    expectThrow(() => native.postScript(engine, source, 'detached.js'), 'invalid submission buffer rejected')
  }
  for (const source of ['40+2', Buffer.from('40+2'), '40+2']) {
    const value = native.evaluate(engine, source, 'byte-cache.js', cacheDirectory, 'v1')
    try { expect(native.toNumber(value) === 42, 'cache source parity') } finally { release(value) }
  }
  const binding = native.bind(engine, 'scopeProbe', (_this, input) => {
    borrowed = input
    escaped = native.retain(input)
    for (let index = 0; index < 1024; index += 1) native.newObject(engine)
    if (global.gc) global.gc()
    return native.newNumber(engine, native.toNumber(input) + 1)
  })
  try {
    const callbackResult = native.evaluate(engine, 'scopeProbe(41)', 'scope.js')
    try { expect(native.toNumber(callbackResult) === 42, 'callback result') }
    finally { release(callbackResult) }
  } finally { release(binding) }
  expect(native.toNumber(escaped) === 41, 'retained borrowed value escapes callback')
  release(escaped); escaped = undefined
  expectThrow(() => native.toNumber(borrowed), 'borrowed callback value expires')

  const object = native.evaluate(engine, '({ answer: 42 })', 'property.js')
  try {
    const answer = native.get(object, 'answer')
    try { expect(native.toNumber(answer) === 42, 'property result') }
    finally { release(answer) }
  } finally { release(object) }

  const recursive = native.bind(engine, 'recurse', (_this, argument) => {
    const remaining = native.toNumber(argument)
    if (remaining === 0) return native.newNumber(engine, 1)
    const globalValue = native.global(engine)
    const functionValue = native.get(globalValue, 'recurse')
    const next = native.newNumber(engine, remaining - 1)
    try { return native.call(functionValue, globalValue, [next]) }
    finally { release(globalValue); release(functionValue); release(next) }
  })
  try {
    const recursiveResult = native.evaluate(engine, 'recurse(3)', 'recursive.js')
    try { expect(native.toNumber(recursiveResult) === 1, 'nested callback scope') }
    finally { release(recursiveResult) }
  } finally { release(recursive) }

  let arbitraryThrow = false
  try { native.evaluate(engine, 'throw { code: 7 }', 'throw.js') }
  catch (error) {
    const code = native.get(error.value, 'code')
    try { arbitraryThrow = native.toNumber(code) === 7 }
    finally { release(code); release(error.value) }
  }
  expect(arbitraryThrow, 'arbitrary JavaScript exception value')
  expectStatus(() => native.toBool({}), Status.INVALID_ARGUMENT, 'invalid Value wrapper')
  const undefinedValue = native.undefined(engine)
  try { expectStatus(() => native.toJson(undefinedValue), Status.INVALID_ARGUMENT, 'JSON undefined') }
  finally { release(undefinedValue) }

  const setter = native.evaluate(engine, '(() => { const o = {}; Object.defineProperty(o, "x", { set() { throw 7 } }); return o })()', 'setter.js')
  const seven = native.newNumber(engine, 1)
  try {
    let setterThrow = false
    try { native.set(setter, 'x', seven) } catch (error) {
      expect(error.value, 'setter exception must contain a Value')
      try { setterThrow = native.toNumber(error.value) === 7 }
      finally { release(error.value) }
    }
    expect(setterThrow, 'setter must preserve primitive throw')
  } finally { release(setter); release(seven) }
  const stringer = native.evaluate(engine, '({ toString() { throw 7 } })', 'to-string.js')
  try {
    let stringThrow = false
    try { native.toUtf8(stringer) } catch (error) {
      expect(error.value, 'toUtf8 exception must contain a Value')
      try { stringThrow = native.toNumber(error.value) === 7 }
      finally { release(error.value) }
    }
    expect(stringThrow, 'toUtf8 must preserve primitive throw')
  } finally { release(stringer) }

  const setup = native.evaluate(engine, 'globalThis.__loop=[0,0]; queueMicrotask(()=>__loop[0]=1); setTimeout(()=>{__loop[1]=1;stopNativeLoop()},10); 0', 'loop.js')
  release(setup)
  const microtask = native.evaluate(engine, '__loop[0]', 'microtask.js')
  try { expect(native.toNumber(microtask) === 1, 'microtask checkpoint') }
  finally { release(microtask) }
  const stopNativeBinding = native.bind(engine, 'stopNativeLoop', () => {
    native.stopLoop(engine)
    return native.newUndefined(engine)
  })
  native.runLoop(engine)
  release(stopNativeBinding)
  const timer = native.evaluate(engine, '__loop[1]', 'timer.js')
  try { expect(native.toNumber(timer) === 1, 'self-driven timer') }
  finally { release(timer) }

  let syncRequest = 0n
  const syncInline = native.bindSync(engine, 'syncInline', 100n, (requestId, _this, args) => {
    expect(typeof requestId === 'bigint', 'sync request ID must be bigint')
    expect(native.toNumber(args[0]) === 41, 'sync callback argument')
    expect(native.completeSync(requestId, 0, 0, '41') === 0, 'sync inline completion')
  })
  try {
    const result = native.evaluate(engine, 'Number(syncInline(41)) + 1', 'sync-inline.js')
    try { expect(native.toNumber(result) === 42, 'sync inline result') }
    finally { release(result) }
  } finally { release(syncInline) }

  const syncReject = native.bindSync(engine, 'syncReject', 100n, (requestId) => {
    expect(native.completeSync(requestId, 1, 0, 'sync rejected') === 0, 'sync rejection completion')
  })
  try {
    const result = native.evaluate(engine, 'try { syncReject() } catch (error) { error }', 'sync-reject.js')
    try { expect(new TextDecoder().decode(native.toUtf8(result)).includes('sync rejected'), 'sync rejection value') }
    finally { release(result) }
  } finally { release(syncReject) }

  const syncTimeout = native.bindSync(engine, 'syncTimeout', 10n, (requestId) => { syncRequest = requestId })
  try {
    expectThrow(() => native.evaluate(engine, 'syncTimeout()', 'sync-timeout.js'), 'sync timeout throws')
    expect(native.completeSync(syncRequest, 0, 0, '41') === Status.STALE_VALUE, 'late completion after timeout is stale')
    expect(native.completeSync((1n << 64n) - 1n, 0, 0, '41') === Status.STALE_VALUE, 'unknown bigint completion is stale')
    expect(native.completeSync(syncRequest, 7, 0, '41') === Status.INVALID_ARGUMENT, 'invalid sync outcome rejects')
  } finally { release(syncTimeout) }

  const { Worker } = require('worker_threads')
  let syncWorker
  const syncCrossWorker = native.bindSync(engine, 'syncCrossWorker', 1000n, (requestId) => {
    syncWorker = new Worker(`const { workerData } = require('worker_threads'); const native = require(workerData.addon); if (native.completeSync(BigInt(workerData.requestId), 0, 0, '41') !== 0) process.exit(2);`, { eval: true, workerData: { addon: process.env.JSBAY_HARMONY_NODE, requestId: requestId.toString() } })
  })
  try {
    const result = native.evaluate(engine, 'Number(syncCrossWorker()) + 1', 'sync-cross-worker.js')
    try { expect(native.toNumber(result) === 42, 'worker-thread completion') }
    finally { release(result) }
  } finally { release(syncCrossWorker) }
  if (syncWorker) syncWorker.unref()

  /* The Worker deliberately omits Engine.close(). Its idle loop must release the platform keepalive so environment cleanup can detach before disposing callback data. */
  const cleanupWorker = new Worker(`const { workerData } = require('worker_threads'); const native = require(workerData.addon); const engine = native.create(); native.attachLoop(engine, (delay, generation) => setTimeout(() => native.runLoopTask(engine, generation), delay));`, { eval: true, workerData: { addon: process.env.JSBAY_HARMONY_NODE } })
  cleanupWorker.on('exit', (code) => {
    if (code !== 0) process.nextTick(() => { throw new Error(`wake cleanup Worker exit ${code}`) })
  })

  const source = new Uint8Array([1, 2, 3, 4])
  const visible = new Uint8Array(source.buffer, 1, 2)
  const binary = native.newArrayBuffer(engine, visible)
  try {
    source[1] = 99
    const copied = new Uint8Array(native.copyBuffer(binary))
    expect(copied.length === 2 && copied[0] === 2 && copied[1] === 3, 'typed array visible byte copy')
  } finally { release(binary) }
  const typed = native.evaluate(engine, 'new Uint8Array([8, 7, 6]).subarray(1)', 'typed.js')
  const dataView = native.evaluate(engine, 'new DataView(new Uint8Array([5, 4, 3]).buffer, 1, 2)', 'dataview.js')
  try {
    expect(Array.from(new Uint8Array(native.copyBuffer(typed))).join(',') === '7,6', 'JavaScript TypedArray visible byte copy')
    expect(Array.from(new Uint8Array(native.copyBuffer(dataView))).join(',') === '4,3', 'JavaScript DataView visible byte copy')
  } finally { release(typed); release(dataView) }

  // The same cases run through this bridge's handle API, not Node SDK helpers.
  for (const vector of bufferVectors) {
    const { bytes, view } = createHostVector(vector)
    const value = native.newArrayBuffer(engine, view)
    try {
      const globalValue = native.global(engine)
      try { native.set(globalValue, '__boundaryHostBuffer', value) }
      finally { release(globalValue) }
      const typeCheck = native.evaluate(engine, '__boundaryHostBuffer instanceof ArrayBuffer', 'boundary-type.js')
      try { expect(native.toBool(typeCheck) === true, `${vector.name}: host-to-guest ArrayBuffer result contract`) }
      finally { release(typeCheck) }
      bytes.fill(255)
      const copied = Array.from(new Uint8Array(native.copyBuffer(value)))
      expect(JSON.stringify(copied) === JSON.stringify(vector.expected), `${vector.name}: host-to-guest source isolation`)
      const mutation = native.evaluate(engine, 'new Uint8Array(__boundaryHostBuffer).fill(17); undefined', 'boundary-mutate.js')
      release(mutation)
      expect(bytes.every(byte => byte === 255), `${vector.name}: host-to-guest destination isolation`)
    } finally {
      release(value)
      const cleanup = native.evaluate(engine, 'delete globalThis.__boundaryHostBuffer; undefined', 'boundary-cleanup.js')
      release(cleanup)
    }
    const vectorJson = native.newString(engine, JSON.stringify(vector))
    try {
      const globalValue = native.global(engine)
      try { native.set(globalValue, '__boundaryVectorJson', vectorJson) }
      finally { release(globalValue) }
    } finally { release(vectorJson) }
    const guest = native.evaluate(engine, guestVectorProgram, 'boundary-vector.js')
    try {
      const destination = native.copyBuffer(guest)
      expect(destination instanceof ArrayBuffer, `${vector.name}: guest-to-host ArrayBuffer result contract`)
      const copied = new Uint8Array(destination)
      const mutation = native.evaluate(engine, '__boundaryGuestBytes.fill(254); undefined', 'boundary-mutate.js')
      release(mutation)
      expect(JSON.stringify(Array.from(copied)) === JSON.stringify(vector.expected), `${vector.name}: guest-to-host source isolation`)
      copied.fill(253)
      const unchanged = native.copyBuffer(guest)
      expect(Array.from(new Uint8Array(unchanged)).every(byte => byte === 254), `${vector.name}: guest-to-host destination isolation`)
    } finally {
      release(guest)
      const cleanup = native.evaluate(engine, 'delete globalThis.__boundaryGuestBytes; delete globalThis.__boundaryVectorJson; undefined', 'boundary-cleanup.js')
      release(cleanup)
    }
  }

  expect(native.requestInterrupt(engine) === true, 'interrupt can be requested')
  expect(native.clearInterrupt(engine) === true, 'clearInterrupt accepts its single Engine argument')
  expect(native.setExecutionTimeLimit(engine, 0n) === true, 'uint64 limit accepts')
  expectThrow(() => native.setMemoryLimit(engine, -1n), 'negative uint64 limit rejects')

  checkObjectOperations(engine)

  const other = native.create()
  try {
    const foreign = native.newNumber(engine, 1)
    const target = native.newObject(other)
    try {
      expectStatus(() => native.set(target, 'x', foreign), Status.STALE_VALUE, 'cross-engine Value')
      const constructor = native.evaluate(other, '(function () {})', 'cross-construct.js')
      try {
        expectStatus(() => native.construct(constructor, [foreign]), Status.STALE_VALUE, 'cross-engine construct argument')
        expectStatus(() => native.instanceOf(target, foreign), Status.STALE_VALUE, 'cross-engine instanceOf constructor')
      } finally { release(constructor) }
    } finally { release(foreign); release(target) }
  } finally { native.close(other) }

  const closingEngine = native.create()
  let closeRequest = 0n
  const closeSync = native.bindSync(closingEngine, 'syncClose', 100n, (requestId) => {
    closeRequest = requestId
    native.close(closingEngine)
  })
  try {
    expectThrow(() => native.evaluate(closingEngine, 'syncClose()', 'sync-close.js'), 'close cancels active sync request')
    expect(native.completeSync(closeRequest, 0, 0, '41') === Status.STALE_VALUE, 'late completion after close is stale')
  } finally {
    try { release(closeSync) } catch (_) {}
    try { native.close(closingEngine) } catch (_) {}
  }

  const loopEngine = native.create()
  let timerCalls = 0
  let autoTimer
  native.attachLoop(loopEngine, (delay, generation) => {
    clearTimeout(autoTimer)
    autoTimer = setTimeout(() => native.runLoopTask(loopEngine, generation), delay)
  })
  const postedSource = Buffer.from('globalThis.bytePosted = 42')
  expect(native.postScript(loopEngine, postedSource, 'byte-post.js', outcome => {
    expect(outcome.status === 0, 'byte submission completes after caller mutation')
    evaluated(loopEngine, 'bytePosted', 'posted-result.js', value => expect(native.toNumber(value) === 42, 'byte submission copy'))
  }), 'byte submission accepted')
  postedSource.fill(255)
  let completeAutomatic
  const automaticDone = new Promise(resolve => { completeAutomatic = resolve })
  const automaticWatchdog = setTimeout(() => { throw new Error('automatic loop did not execute timer') }, 5000)
  const timerBinding = native.bind(loopEngine, 'recordTimer', () => {
    timerCalls += 1
    native.stopLoop(loopEngine)
    completeAutomatic()
    return native.newUndefined(loopEngine)
  })
  release(timerBinding)
  release(native.evaluate(loopEngine, 'setTimeout(recordTimer, 1)', 'automatic-loop.js'))
  automaticDone.then(() => {
    expect(timerCalls === 1, 'attached loop executes timer without manual driving')
    clearTimeout(automaticWatchdog)
    clearTimeout(autoTimer)
    native.close(loopEngine)
    console.log('harmony automatic loop consumer: PASS')
  })

  const blockingEngine = native.create()
  let blockingCalls = 0
  const stopBinding = native.bind(blockingEngine, 'stopLoop', () => {
    blockingCalls += 1
    expect(native.stopLoop(blockingEngine), 'native stop loop')
    return native.newUndefined(blockingEngine)
  })
  release(stopBinding)
  release(native.evaluate(blockingEngine, 'setTimeout(stopLoop, 1)', 'blocking-loop.js'))
  native.runLoop(blockingEngine)
  expect(blockingCalls === 1, 'blocking loop automatically executes its timer')
  native.close(blockingEngine)

  const turnEngine = native.create()
  const kX = native.createKey(turnEngine, 'x')
  const kY = native.createKey(turnEngine, 'y')
  const kOk = native.createKey(turnEngine, 'ok')
  const kAddTouch = native.createKey(turnEngine, 'addTouch')
  release(native.evaluate(turnEngine, 'globalThis.addTouch = function(e) { return e.x + e.y + (e.ok ? 1 : 0); };', 'turn.js'))
  release(native.bindLocal(turnEngine, 'localInc', (scope, _self, nSlot) => scope.number(scope.toNumber(nSlot) + 10)))
  let escapedScope = null
  let escapedSlot = -1
  let retained = null
  const turnTotal = native.withTurn(turnEngine, scope => {
    escapedScope = scope
    const g = scope.global()
    const obj = scope.newObject()
    escapedSlot = obj
    scope.setKeyNumber(obj, kX, 12.5)
    scope.setKeyNumber(obj, kY, 7.5)
    scope.setKeyBool(obj, kOk, true)
    const callKeyRes = scope.callKey(g, kAddTouch, obj)
    expect(scope.toNumber(callKeyRes) === 21, 'callKey computes touch sum')
    const mark = scope.mark()
    const tmp = scope.newObject()
    expect(tmp > 0, 'temp slot allocated')
    scope.rewind(mark)
    expectStatus(() => scope.getKey(tmp, kX), Status.STALE_VALUE, 'rewind invalidates temp slot')
    const reused = scope.newObject()
    expect(reused !== tmp, 'slot epoch advances after rewind before slot reuse')
    expectStatus(() => scope.getKey(tmp, kX), Status.STALE_VALUE, 'reused slot still rejects pre-rewind handle')
    const incFn = scope.get(g, 'localInc')
    const incSlot = scope.call1(incFn, scope.undefined, callKeyRes)
    retained = scope.retainValue(obj)
    return scope.toNumber(incSlot)
  })
  expect(turnTotal === 31, 'withTurn + bindLocal + PropertyKey returned 31')
  expect(native.toNumber(native.get(retained, 'x')) === 12.5, 'retainValue survives turn exit')
  release(retained)
  expectStatus(() => escapedScope.global(), Status.STALE_VALUE, 'escaped TurnScope rejected outside turn')
  native.withTurn(turnEngine, scope => {
    expectStatus(() => scope.getKey(escapedSlot, kX), Status.STALE_VALUE, 'slot from prior turn rejected as stale')
    expect(Object.is(scope.toNumber(scope.number(-0)), -0), 'scope.number preserves -0')
    const markBeforeGlobal = scope.mark()
    const g1 = scope.global()
    expect(scope.global() === g1, 'cached global slot reused within mark')
    scope.rewind(markBeforeGlobal)
    const g2 = scope.global()
    expect(g2 !== g1, 'rewind past cached global slot invalidates active_global_slot')
    expect(scope.toNumber(scope.callKey(g2, kAddTouch, scope.evaluate('({ x: 3, y: 4, ok: false })'))) === 7, 'global slot after rewind works')
  })
  const foreignKeyEngine = native.create()
  try {
    const foreignKey = native.createKey(foreignKeyEngine, 'x')
    native.withTurn(turnEngine, scope => {
      const o = scope.newObject()
      expectStatus(() => scope.getKey(o, foreignKey), Status.INVALID_ARGUMENT, 'getKey rejects key from another engine')
      expectStatus(() => scope.setKey(o, foreignKey, scope.number(1)), Status.INVALID_ARGUMENT, 'setKey rejects key from another engine')
      expectStatus(() => scope.setKeyNumber(o, foreignKey, 1), Status.INVALID_ARGUMENT, 'setKeyNumber rejects key from another engine')
      expectStatus(() => scope.callKey(scope.global(), foreignKey), Status.INVALID_ARGUMENT, 'callKey rejects key from another engine')
    })
    native.withTurn(turnEngine, scopeA => {
      native.withTurn(foreignKeyEngine, scopeB => {
        const objA = scopeA.newObject()
        const objB = scopeB.newObject()
        scopeA.setKeyNumber(objA, kX, 11)
        scopeB.setKeyNumber(objB, foreignKey, 22)
        expectStatus(() => scopeB.toNumber(objA), Status.STALE_VALUE, 'toNumber rejects TurnSlot from another engine')
        expectStatus(() => scopeB.getKey(objA, foreignKey), Status.STALE_VALUE, 'getKey rejects TurnSlot from another engine')
        expectStatus(() => scopeA.getKey(objB, kX), Status.STALE_VALUE, 'foreign scope getKey rejects TurnSlot from another engine')
      })
    })
    // Exceed 4095 rewinds on the same engine to confirm TurnSlot generations never recycle.
    native.withTurn(turnEngine, scope => {
      const m0 = scope.mark()
      const firstObj = scope.newObject()
      scope.setKeyNumber(firstObj, kX, 77)
      scope.rewind(m0)
      for (let i = 0; i < 4200; i++) {
        const m = scope.mark()
        const tmp = scope.newObject()
        expect(tmp > 0, 'temp slot allocated during non-recycling loop')
        scope.rewind(m)
      }
      expectStatus(() => scope.getKey(firstObj, kX), Status.STALE_VALUE, 'TurnSlot never recycles past 4095 rewinds')
    })
    expectStatus(() => native.releaseKey(turnEngine, foreignKey), Status.INVALID_ARGUMENT, 'releaseKey rejects key from another engine')
    native.withTurn(foreignKeyEngine, scope => {
      const fo = scope.newObject()
      scope.setKeyNumber(fo, foreignKey, 99)
      expect(scope.toNumber(scope.getKey(fo, foreignKey)) === 99, 'foreignKey still usable on owning engine')
    })
    native.releaseKey(foreignKeyEngine, foreignKey)
  } finally {
    native.close(foreignKeyEngine)
  }
  native.releaseKey(turnEngine, kX)
  native.withTurn(turnEngine, scope => {
    const o = scope.newObject()
    expectStatus(() => scope.getKey(o, kX), Status.STALE_VALUE, 'released PropertyKey rejected as stale')
  })
  const kXRecord = native.createKey(turnEngine, 'x')
  native.withTurn(turnEngine, scope => {
    const g = scope.global()
    const recordFn = scope.evaluate('(function(p) { return p.x + p.y + (p.ok ? 1 : 0); })')
    expect(scope.recordCallNumber(recordFn, g, [kXRecord, kY, kOk], [10, 9, 1]) === 20, 'recordCallNumber returns 20')
    const snapshotInput = new Float64Array([10, 9, 1])
    const reentrantKeys = [kXRecord]
    Object.defineProperty(reentrantKeys, 1, {
      enumerable: true,
      get() {
        snapshotInput.fill(999)
        return kY
      },
    })
    Object.defineProperty(reentrantKeys, 2, { enumerable: true, value: kOk })
    expect(scope.recordCallNumber(recordFn, g, reentrantKeys, snapshotInput) === 20, 'recordCallNumber snapshots Float64Array before reading keys')
    const rows = new Float64Array([10, 0, 0, 20, 10, 1, 30, 1, 0])
    expect(scope.recordCallManyNumber(recordFn, g, [kXRecord, kY, kOk], rows, 3, 3) === 31, 'recordCallManyNumber Float64Array returns 31')
    expect(scope.recordCallManyNumber(recordFn, g, [kXRecord, kY, kOk], [10, 0, 0, 20, 10, 1, 30, 1, 0], 3, 3) === 31, 'recordCallManyNumber array returns 31')
  })
  let priorTurnMark = null
  native.withTurn(turnEngine, scope => {
    priorTurnMark = scope.mark()
  })
  native.withTurn(turnEngine, scope => {
    expectStatus(() => scope.rewind(priorTurnMark), Status.INVALID_ARGUMENT, 'rewind rejects mark from previous turn')
    const outerMark = scope.mark()
    const m1 = scope.mark()
    scope.rewind(outerMark)
    expectStatus(() => scope.rewind(m1), Status.INVALID_ARGUMENT, 'rewind rejects superseded mark')
    native.withTurn(turnEngine, inner => {
      expectStatus(() => inner.rewind(outerMark), Status.INVALID_ARGUMENT, 'inner turn rewind rejects outer turn mark')
    })
    scope.rewind(outerMark)
  })
  const foreignMarkEngine = native.create()
  try {
    native.withTurn(turnEngine, outerScope => {
      const mOther = outerScope.mark()
      native.withTurn(foreignMarkEngine, otherScope => {
        expectStatus(() => otherScope.rewind(mOther), Status.INVALID_ARGUMENT, 'rewind rejects mark from another engine')
      })
    })
  } finally {
    native.close(foreignMarkEngine)
  }
  native.releaseKey(turnEngine, kXRecord)
  native.close(turnEngine)
  expectStatus(() => escapedScope.global(), Status.INSTANCE_NOT_FOUND, 'escaped TurnScope after close reports InstanceNotFound')

  const syncEngine = native.createSynchronous()
  try {
    const syncId = native.engineId(syncEngine)
    const snap = native.snapshotEngine(syncId)
    expect(snap !== null && snap.loopMode === 0, 'synchronous engine starts with idle loopMode')
    evaluated(syncEngine, '40 + 2', 'sync.js', value => expect(native.toNumber(value) === 42, 'synchronous evaluate'))
  } finally {
    native.close(syncEngine)
  }

  const stale = native.newNumber(engine, 9)
  native.close(engine)
  expectStatus(() => native.toNumber(stale), Status.STALE_VALUE, 'destroy invalidates existing Value')
  console.log('harmony Node N-API consumer: PASS')
} finally {
  if (escaped) { try { release(escaped) } catch (_) {} }
  try { native.close(engine)
  rmSync(cacheDirectory, { recursive: true, force: true }) } catch (_) {}
}
