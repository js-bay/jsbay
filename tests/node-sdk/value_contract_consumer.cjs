'use strict'

const assert = require('node:assert/strict')
const addon = require('../../sdk/node')

function statusIs(status) {
  return error => error && error.status === status
}

function stringConversionRejectsReentrantClose() {
  const engineClose = addon.Engine.create()
  const engineCloseValue = engineClose.evaluateValue('({ toString() { closeFromToString(); return "ok" } })')
  engineClose.bind('closeFromToString', () => engineClose.close())
  assert.throws(() => engineCloseValue.toString(), statusIs(4), 'toString rejects an Engine closed by guest conversion')
  engineCloseValue.close()
  engineClose.close()

  const valueCloseEngine = addon.Engine.create()
  const valueCloseValue = valueCloseEngine.evaluateValue('({ toString() { closeValueFromToString(); return "ok" } })')
  valueCloseEngine.bind('closeValueFromToString', () => valueCloseValue.close())
  assert.throws(() => valueCloseValue.toString(), statusIs(5), 'toString rejects a Value closed by guest conversion')
  assert.equal(valueCloseEngine.evaluate('40 + 2'), 42)
  valueCloseValue.close()
  valueCloseEngine.close()
}

function jsonConversionRejectsReentrantClose() {
  const engineClose = addon.Engine.create()
  const engineCloseValue = engineClose.evaluateValue('({ toJSON() { closeFromToJson(); return { ok: true } } })')
  engineClose.bind('closeFromToJson', () => engineClose.close())
  assert.throws(() => engineCloseValue.toJson(), statusIs(4), 'toJson rejects an Engine closed by guest conversion')
  engineCloseValue.close()
  engineClose.close()

  const valueCloseEngine = addon.Engine.create()
  const valueCloseValue = valueCloseEngine.evaluateValue('({ toJSON() { closeValueFromToJson(); return { ok: true } } })')
  valueCloseEngine.bind('closeValueFromToJson', () => valueCloseValue.close())
  assert.throws(() => valueCloseValue.toJson(), statusIs(5), 'toJson rejects a Value closed by guest conversion')
  assert.equal(valueCloseEngine.evaluate('40 + 2'), 42)
  valueCloseValue.close()
  valueCloseEngine.close()
}

function nodeValueFailuresRejectReentrantClose() {
  const cases = [
    ['toString', '({ toString() { closeNodeValue(); throw new Error("toString failed") } })', value => value.toString()],
    ['toJson', '({ toJSON() { closeNodeValue(); throw new Error("toJSON failed") } })', value => value.toJson()],
    ['get', '({ get x() { closeNodeValue(); throw new Error("getter failed") } })', value => value.get('x')],
    ['set', 'new Proxy({}, { set() { closeNodeValue(); throw new Error("setter failed") } })', value => value.set('x', 1)],
    ['has', 'new Proxy({}, { has() { closeNodeValue(); throw new Error("has failed") } })', value => value.has('x')],
    ['delete', 'new Proxy({}, { deleteProperty() { closeNodeValue(); throw new Error("delete failed") } })', value => value.delete('x')],
    ['keys', 'new Proxy({}, { ownKeys() { closeNodeValue(); throw new Error("ownKeys failed") } })', value => value.keys()],
    ['call', '(function() { closeNodeValue(); throw new Error("call failed") })', value => value.call(undefined)],
    ['construct', '(class ReentrantFailure { constructor() { closeNodeValue(); throw new Error("construct failed") } })', value => value.construct()],
    ['instanceOf', '({})', (value, engine) => {
      const constructor = engine.evaluateValue('({ [Symbol.hasInstance]() { closeNodeValue(); throw new Error("instanceOf failed") } })')
      try {
        return value.instanceOf(constructor)
      } finally {
        constructor.close()
      }
    }]
  ]

  for (const [method, source, invoke] of cases) {
    const instanceOfEngine = addon.Engine.create()
    let value
    try {
      value = instanceOfEngine.evaluateValue(source)
      instanceOfEngine.bind('closeNodeValue', () => value.close())
      assert.throws(() => invoke(value, instanceOfEngine), statusIs(5), `${method} reports a closed NodeValue after a throwing guest callback`)
      assert.equal(instanceOfEngine.evaluate('40 + 2'), 42, `${method} leaves the Engine usable`)
    } finally {
      if (value) value.close()
      instanceOfEngine.close()
    }
  }
}

stringConversionRejectsReentrantClose()
jsonConversionRejectsReentrantClose()
nodeValueFailuresRejectReentrantClose()

const first = addon.Engine.create()
const second = addon.Engine.create()
const handles = []
let closingEngine
try {
  const object = first.value({ count: 4, nested: ['first', null] })
  handles.push(object)
  assert.throws(() => first.evaluate.call(object, '1'), /status|engine|instance/i, 'Engine methods reject a NodeValue receiver without unwrapping it as Engine state')
  assert.equal(object.type(), 'object')
  assert.deepEqual(object.toHost(), { count: 4, nested: ['first', null] })
  assert.equal(object.toJson(), '{"count":4,"nested":["first",null]}')
  assert.equal(object.has('count'), true)
  assert.equal(object.has('missing'), false)

  const count = object.get('count')
  handles.push(count)
  assert.equal(count.type(), 'number')
  assert.equal(count.toNumber(), 4)
  object.set('count', 9)
  const updatedCount = object.get('count')
  handles.push(updatedCount)
  assert.equal(updatedCount.toNumber(), 9)

  const nested = object.get('nested')
  handles.push(nested)
  assert.equal(nested.type(), 'array')
  nested.set('0', 'changed')
  assert.deepEqual(nested.keys().toHost(), ['0', '1'])
  assert.deepEqual(nested.toHost(), ['changed', null])
  assert.equal(nested.delete('0'), true)

  const retained = count.retain()
  handles.push(retained)
  count.close()
  count.close()
  assert.throws(() => count.type(), statusIs(5))
  assert.equal(retained.toNumber(), 4)

  const truth = first.value(true)
  const text = first.value('hello')
  handles.push(truth, text)
  assert.equal(truth.toBool(), true)
  assert.equal(text.toString(), 'hello')

  const bytes = first.value(Uint8Array.from([3, 5, 8]))
  handles.push(bytes)
  assert.deepEqual([...new Uint8Array(bytes.copyBuffer())], [3, 5, 8])
  assert.deepEqual([...new Uint8Array(bytes.toHost())], [3, 5, 8])

  const global = first.global()
  handles.push(global)
  const math = global.get('Math')
  const max = math.get('max')
  const undefinedValue = first.value(undefined)
  const nullValue = first.value(null)
  handles.push(math, max, undefinedValue, nullValue)
  assert.equal(undefinedValue.toHost(), undefined)
  assert.equal(nullValue.toHost(), null)
  const receiver = undefinedValue
  assert.equal(max.type(), 'function')
  assert.equal(max.call(receiver, 2, 7, 5).toHost(), 7)
  assert.equal(max.call(undefined, 2, 7).toHost(), 7)

  const add = first.evaluateValue('(left, right) => left + right', 'function.js')
  handles.push(add)
  assert.equal(add.type(), 'function')
  assert.equal(add.call(receiver, 19, 23).toNumber(), 42)

  closingEngine = addon.Engine.create()
  closingEngine.bind('closeDuringEvaluation', () => {
    closingEngine.close()
    return { invalidated: true }
  })
  assert.throws(() => closingEngine.evaluateValue('closeDuringEvaluation()'), statusIs(4), 'evaluation cannot return a handle after a reentrant close')
  closingEngine.close()

  const arrayConstructor = global.get('Array')
  const constructed = arrayConstructor.construct('a', 'b')
  handles.push(arrayConstructor, constructed)
  assert.deepEqual(constructed.toHost(), ['a', 'b'])
  assert.equal(constructed.instanceOf(arrayConstructor), true)

  const promiseConstructor = global.get('Promise')
  const resolve = promiseConstructor.get('resolve')
  const promise = resolve.call(promiseConstructor, 12)
  handles.push(promiseConstructor, resolve, promise)
  assert.equal(promise.type(), 'object')
  assert.throws(() => promise.toHost())

  const oversizedText = first.evaluateValue("'x'.repeat(17 * 1024 * 1024)")
  handles.push(oversizedText)
  assert.throws(() => oversizedText.toHost(), /convert|budget|large|memory/i, 'toHost reports conversion budget failures')

  const throwingProxy = first.evaluateValue("new Proxy({}, { ownKeys() { throw new Error('ownKeys conversion failure') } })")
  handles.push(throwingProxy)
  assert.throws(() => throwingProxy.toHost(), /ownKeys conversion failure/, 'toHost propagates guest conversion exceptions')

  const foreign = second.value(1)
  handles.push(foreign)
  assert.throws(() => object.set('foreign', foreign), /different Engine/)
  assert.throws(() => first.value(foreign), /different Engine/)

  const closedByEngine = first.value({ alive: true })
  handles.push(closedByEngine)
  first.close()
  assert.throws(() => closedByEngine.type(), error => error && [5, 4].includes(error.status))
  closedByEngine.close()

  // Verify 2nd-gen TurnScope, PropertyKey, u32 SMI slots, mark/rewind, and bindLocal.
  const turnEngine = addon.Engine.create()
  handles.push(turnEngine)
  const kX = turnEngine.createKey('x')
  const kY = turnEngine.createKey('y')
  const kOk = turnEngine.createKey('ok')
  const kSum = turnEngine.createKey('sum')
  const kAddTouch = turnEngine.createKey('addTouch')
  turnEngine.evaluate('globalThis.addTouch = function(e) { return e.x + e.y + (e.ok ? 1 : 0); }; void 0')
  turnEngine.bindLocal('localInc', (scope, _self, nSlot) => {
    const val = scope.toNumber(nSlot)
    return scope.number(val + 10)
  })
  let escapedScope = null
  let escapedSlot = -1
  let retainedFromTurn = null
  const turnSum = turnEngine.withTurn(scope => {
    escapedScope = scope
    const g = scope.global()
    const obj = scope.newObject()
    escapedSlot = obj
    scope.setKeyNumber(obj, kX, 12.5)
    scope.setKeyNumber(obj, kY, 7.5)
    scope.setKeyBool(obj, kOk, true)
    scope.setKeyString(obj, kSum, 'sum')
    assert.equal(scope.toString(scope.getKey(obj, kSum)), 'sum')
    const mark = scope.mark()
    const tmp = scope.newObject()
    assert.ok(tmp > 0)
    scope.rewind(mark)
    assert.throws(() => scope.getKey(tmp, kX), error => error && error.status === 5)
    const reused = scope.newObject()
    assert.notEqual(reused, tmp)
    assert.throws(() => scope.getKey(tmp, kX), error => error && error.status === 5)
    const callKeySum = scope.callKey(g, kAddTouch, obj)
    assert.equal(scope.toNumber(callKeySum), 21)
    const addTouch = scope.get(g, 'addTouch')
    const sumSlot = scope.call1(addTouch, g, obj)
    const incFn = scope.get(g, 'localInc')
    const incSlot = scope.call1(incFn, scope.undefined, sumSlot)
    retainedFromTurn = scope.retainValue(obj)
    return scope.toNumber(incSlot)
  })
  assert.equal(turnSum, 31)
  assert.equal(retainedFromTurn.get('x').toNumber(), 12.5)
  retainedFromTurn.close()
  assert.throws(() => escapedScope.global(), error => error && error.status === 5)
  turnEngine.withTurn(scope => {
    assert.throws(() => scope.getKey(escapedSlot, kX), error => error && error.status === 5)
    assert.ok(Object.is(scope.toNumber(scope.number(-0)), -0), 'scope.number preserves -0')
    const markBeforeGlobal = scope.mark()
    const g1 = scope.global()
    assert.equal(scope.global(), g1)
    scope.rewind(markBeforeGlobal)
    const g2 = scope.global()
    assert.notEqual(g2, g1)
    assert.equal(scope.toNumber(scope.callKey(g2, kAddTouch, scope.evaluate('({ x: 3, y: 4, ok: false })'))), 7)
  })
  const foreignKeyEngine = addon.Engine.create()
  try {
    const foreignKey = foreignKeyEngine.createKey('x')
    turnEngine.withTurn(scope => {
      const o = scope.newObject()
      assert.throws(() => scope.getKey(o, foreignKey), error => error && [2, 5].includes(error.status))
      assert.throws(() => scope.setKey(o, foreignKey, scope.number(1)), error => error && [2, 5].includes(error.status))
      assert.throws(() => scope.setKeyNumber(o, foreignKey, 1), error => error && [2, 5].includes(error.status))
      assert.throws(() => scope.callKey(scope.global(), foreignKey), error => error && [2, 5].includes(error.status))
    })
    turnEngine.withTurn(scopeA => {
      foreignKeyEngine.withTurn(scopeB => {
        const objA = scopeA.newObject()
        const objB = scopeB.newObject()
        scopeA.setKeyNumber(objA, kX, 11)
        scopeB.setKeyNumber(objB, foreignKey, 22)
        assert.throws(() => scopeB.toNumber(objA), error => error && error.status === 5)
        assert.throws(() => scopeB.getKey(objA, foreignKey), error => error && error.status === 5)
        assert.throws(() => scopeA.getKey(objB, kX), error => error && error.status === 5)
      })
    })
    // Exceed 4095 rewinds on the same engine to confirm TurnSlot generations never recycle.
    turnEngine.withTurn(scope => {
      const m0 = scope.mark()
      const firstObj = scope.newObject()
      scope.setKeyNumber(firstObj, kX, 77)
      scope.rewind(m0)
      for (let i = 0; i < 4200; i++) {
        const m = scope.mark()
        const tmp = scope.newObject()
        assert.ok(tmp > 0)
        scope.rewind(m)
      }
      assert.throws(() => scope.getKey(firstObj, kX), error => error && error.status === 5)
    })
    assert.throws(() => turnEngine.releaseKey(foreignKey), error => error && [2, 5].includes(error.status))
    foreignKeyEngine.withTurn(scope => {
      const fo = scope.newObject()
      scope.setKeyNumber(fo, foreignKey, 99)
      assert.equal(scope.toNumber(scope.getKey(fo, foreignKey)), 99)
    })
    foreignKeyEngine.releaseKey(foreignKey)
  } finally {
    foreignKeyEngine.close()
  }
  turnEngine.releaseKey(kX)
  turnEngine.withTurn(scope => {
    const o = scope.newObject()
    assert.throws(() => scope.getKey(o, kX), error => error && error.status === 5)
  })
  const kXRecord = turnEngine.createKey('x')
  turnEngine.withTurn(scope => {
    const g = scope.global()
    const recordFn = scope.evaluate('(function(p) { return p.x + p.y + (p.ok ? 1 : 0); })')
    assert.equal(scope.recordCallNumber(recordFn, g, [kXRecord, kY, kOk], [10, 9, 1]), 20)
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
    assert.equal(scope.recordCallNumber(recordFn, g, reentrantKeys, snapshotInput), 20)
    const rows = new Float64Array([10, 0, 0, 20, 10, 1, 30, 1, 0])
    assert.equal(scope.recordCallManyNumber(recordFn, g, [kXRecord, kY, kOk], rows, 3, 3), 31)
    assert.equal(scope.recordCallManyNumber(recordFn, g, [kXRecord, kY, kOk], [10, 0, 0, 20, 10, 1, 30, 1, 0], 3, 3), 31)
  })
  let priorTurnMark = null
  turnEngine.withTurn(scope => {
    priorTurnMark = scope.mark()
  })
  turnEngine.withTurn(scope => {
    assert.throws(() => scope.rewind(priorTurnMark), error => error && error.status === 2)
    const outerMark = scope.mark()
    const m1 = scope.mark()
    scope.rewind(outerMark)
    assert.throws(() => scope.rewind(m1), error => error && error.status === 2)
    turnEngine.withTurn(inner => {
      assert.throws(() => inner.rewind(outerMark), error => error && error.status === 2)
    })
    scope.rewind(outerMark)
  })
  const foreignMarkEngine = addon.Engine.create()
  try {
    turnEngine.withTurn(outerScope => {
      const mOther = outerScope.mark()
      foreignMarkEngine.withTurn(otherScope => {
        assert.throws(() => otherScope.rewind(mOther), error => error && error.status === 2)
      })
    })
  } finally {
    foreignMarkEngine.close()
  }
  turnEngine.releaseKey(kXRecord)
  turnEngine.close()
  assert.throws(() => escapedScope.global(), error => error && [4, 5].includes(error.status))
} finally {
  for (const handle of handles)
    handle.close()
  first.close()
  second.close()
  if (closingEngine) closingEngine.close()
}
