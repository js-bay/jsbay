'use strict'

const addonPath = process.argv[2]
const backend = process.argv[3] || 'quickjs_ng'
const native = require(addonPath)

function measureNs(iters, fn) {
  let best = Number.MAX_SAFE_INTEGER
  let sum = 0
  for (let sample = 0; sample < 5; sample++) {
    const t0 = process.hrtime.bigint()
    let acc = 0
    for (let i = 0; i < iters; i++) {
      acc += fn()
    }
    const dt = Number(process.hrtime.bigint() - t0)
    if (dt < best) best = dt
    sum += acc
  }
  return [best, sum]
}

const engine = native.create(1)
const kx = native.createKey(engine, 'x')
const ky = native.createKey(engine, 'y')
const keys = [kx, ky]
const fullTa = new Float64Array(1024 * 2)
for (let i = 0; i < fullTa.length; i++) {
  fullTa[i] = ((i % 97) + 1) * 0.25
}
const sizes = [1, 16, 64, 65, 256, 1024]
let checksum = 0

try {
  native.withTurn(engine, scope => {
    scope.evaluate('globalThis.f2 = function(a, b) { return a + b; }; globalThis.r2 = function(o) { return o.x + o.y; }; true;', 'batch.js')
    const g = scope.global()
    const f2 = scope.get(g, 'f2')
    const r2 = scope.get(g, 'r2')
    const pair = new Float64Array(2)

    for (const n of sizes) {
      const iters = n <= 16 ? 4000 : (n <= 65 ? 1500 : (n <= 256 ? 600 : 250))
      const warmup = Math.floor(iters / 5)
      const sliceTa = fullTa.subarray(0, n * 2)
      const sliceArr = Array.from(sliceTa)

      for (let w = 0; w < warmup; w++) {
        for (let i = 0; i < n; i++) {
          const m = scope.mark()
          const obj = scope.newObject()
          scope.setKeyNumber(obj, kx, sliceTa[i * 2])
          scope.setKeyNumber(obj, ky, sliceTa[i * 2 + 1])
          checksum += scope.toNumber(scope.call1(r2, g, obj))
          scope.rewind(m)
        }
      }
      const [turnNs, turnAcc] = measureNs(iters, () => {
        let acc = 0
        for (let i = 0; i < n; i++) {
          const m = scope.mark()
          const obj = scope.newObject()
          scope.setKeyNumber(obj, kx, sliceTa[i * 2])
          scope.setKeyNumber(obj, ky, sliceTa[i * 2 + 1])
          acc += scope.toNumber(scope.call1(r2, g, obj))
          scope.rewind(m)
        }
        return acc
      })
      checksum += turnAcc
      console.log(JSON.stringify({ runner: 'harmony_napi', backend, mode: 'turn_loop', n, iters, ns_per_row: Number((turnNs / (iters * n)).toFixed(3)) }))

      for (let w = 0; w < warmup; w++) {
        for (let i = 0; i < n; i++) {
          pair[0] = sliceTa[i * 2]
          pair[1] = sliceTa[i * 2 + 1]
          checksum += scope.recordCallNumber(r2, g, keys, pair, true)
        }
      }
      const [recNs, recAcc] = measureNs(iters, () => {
        let acc = 0
        for (let i = 0; i < n; i++) {
          pair[0] = sliceTa[i * 2]
          pair[1] = sliceTa[i * 2 + 1]
          acc += scope.recordCallNumber(r2, g, keys, pair, true)
        }
        return acc
      })
      checksum += recAcc
      console.log(JSON.stringify({ runner: 'harmony_napi', backend, mode: 'record_call_loop', n, iters, ns_per_row: Number((recNs / (iters * n)).toFixed(3)) }))

      for (let w = 0; w < warmup; w++) {
        checksum += scope.recordCallManyNumber(r2, g, keys, sliceTa, n, 2, true)
      }
      const [recTaNs, recTaAcc] = measureNs(iters, () => scope.recordCallManyNumber(r2, g, keys, sliceTa, n, 2, true))
      checksum += recTaAcc
      console.log(JSON.stringify({ runner: 'harmony_napi', backend, mode: 'record_call_many_ta', n, iters, ns_per_row: Number((recTaNs / (iters * n)).toFixed(3)) }))

      for (let w = 0; w < warmup; w++) {
        checksum += scope.recordCallManyNumber(r2, g, keys, sliceArr, n, 2, true)
      }
      const [recArrNs, recArrAcc] = measureNs(iters, () => scope.recordCallManyNumber(r2, g, keys, sliceArr, n, 2, true))
      checksum += recArrAcc
      console.log(JSON.stringify({ runner: 'harmony_napi', backend, mode: 'record_call_many_arr', n, iters, ns_per_row: Number((recArrNs / (iters * n)).toFixed(3)) }))

      for (let w = 0; w < warmup; w++) {
        checksum += scope.callManyNumber(f2, g, sliceTa, 2, true)
      }
      const [callTaNs, callTaAcc] = measureNs(iters, () => scope.callManyNumber(f2, g, sliceTa, 2, true))
      checksum += callTaAcc
      console.log(JSON.stringify({ runner: 'harmony_napi', backend, mode: 'call_many_ta', n, iters, ns_per_row: Number((callTaNs / (iters * n)).toFixed(3)) }))

      for (let w = 0; w < warmup; w++) {
        checksum += scope.callManyNumber(f2, g, sliceArr, 2, true)
      }
      const [callArrNs, callArrAcc] = measureNs(iters, () => scope.callManyNumber(f2, g, sliceArr, 2, true))
      checksum += callArrAcc
      console.log(JSON.stringify({ runner: 'harmony_napi', backend, mode: 'call_many_arr', n, iters, ns_per_row: Number((callArrNs / (iters * n)).toFixed(3)) }))
    }
  })
} finally {
  native.releaseKey(engine, kx)
  native.releaseKey(engine, ky)
  native.close(engine)
}
console.error(`harmony_napi checksum=${checksum.toFixed(3)}`)
