import Dispatch
import Foundation
import JsBaySDK

private func measureNs(_ iters: Int, _ body: () throws -> Double) throws -> (UInt64, Double) {
  var best = UInt64.max
  var sum = 0.0
  for _ in 0..<5 {
    let t0 = DispatchTime.now().uptimeNanoseconds
    var acc = 0.0
    for _ in 0..<iters {
      acc += try body()
    }
    let dt = DispatchTime.now().uptimeNanoseconds - t0
    if dt < best { best = dt }
    sum += acc
  }
  return (best, sum)
}

private func runBench(backend: String) throws {
  let engine = try Engine(limits: nil, allowMainRunLoopAttach: true, synchronous: true)
  defer { try? engine.close() }
  let kx = try engine.createKey("x")
  let ky = try engine.createKey("y")
  defer {
    try? kx.close()
    try? ky.close()
  }
  let keys = [kx, ky]
  let maxRows = 1024
  var fullRows = [Double](repeating: 0.0, count: maxRows * 2)
  for i in 0..<fullRows.count {
    fullRows[i] = Double((i % 97) + 1) * 0.25
  }
  let sizes = [1, 16, 64, 65, 256, 1024]
  var checksum = 0.0

  try engine.withTurn { turn in
    _ = try turn.evaluate(
      "globalThis.f2 = function(a, b) { return a + b; }; globalThis.r2 = function(o) { return o.x + o.y; }; true;",
      filename: "batch.js")
    let g = try turn.global()
    let f2 = try turn.get(g, key: "f2")
    let r2 = try turn.get(g, key: "r2")

    for n in sizes {
      let iters = n <= 16 ? 4000 : (n <= 65 ? 1500 : (n <= 256 ? 600 : 250))
      let warmup = iters / 5
      let slice = Array(fullRows[0..<(n * 2)])

      for _ in 0..<warmup {
        for i in 0..<n {
          let m = try turn.mark()
          let obj = try turn.newObject()
          try turn.set(obj, key: kx, to: TurnScope.number(slice[i * 2]))
          try turn.set(obj, key: ky, to: TurnScope.number(slice[i * 2 + 1]))
          let out = try turn.call(r2, this: g, obj)
          checksum += try TurnScope.asNumber(out) ?? turn.toNumber(out)
          try turn.rewind(m)
        }
      }
      let (turnNs, turnAcc) = try measureNs(iters) {
        var acc = 0.0
        for i in 0..<n {
          let m = try turn.mark()
          let obj = try turn.newObject()
          try turn.set(obj, key: kx, to: TurnScope.number(slice[i * 2]))
          try turn.set(obj, key: ky, to: TurnScope.number(slice[i * 2 + 1]))
          let out = try turn.call(r2, this: g, obj)
          acc += try TurnScope.asNumber(out) ?? turn.toNumber(out)
          try turn.rewind(m)
        }
        return acc
      }
      checksum += turnAcc
      print(
        String(
          format:
            "{\"runner\":\"swift\",\"backend\":\"%@\",\"mode\":\"turn_loop\",\"n\":%d,\"iters\":%d,\"ns_per_row\":%.3f}",
          backend, n, iters, Double(turnNs) / Double(iters * n)))

      var rowPair = [0.0, 0.0]
      for _ in 0..<warmup {
        for i in 0..<n {
          rowPair[0] = slice[i * 2]
          rowPair[1] = slice[i * 2 + 1]
          checksum += try turn.recordCall(r2, this: g, keys: keys, values: rowPair, sloppyThis: true)
        }
      }
      let (recNs, recAcc) = try measureNs(iters) {
        var acc = 0.0
        for i in 0..<n {
          rowPair[0] = slice[i * 2]
          rowPair[1] = slice[i * 2 + 1]
          acc += try turn.recordCall(r2, this: g, keys: keys, values: rowPair, sloppyThis: true)
        }
        return acc
      }
      checksum += recAcc
      print(
        String(
          format:
            "{\"runner\":\"swift\",\"backend\":\"%@\",\"mode\":\"record_call_loop\",\"n\":%d,\"iters\":%d,\"ns_per_row\":%.3f}",
          backend, n, iters, Double(recNs) / Double(iters * n)))

      for _ in 0..<warmup {
        checksum += try turn.recordCallMany(
          r2, this: g, keys: keys, values: slice, runCount: n, f64Stride: 2, sloppyThis: true)
      }
      let (recManyNs, recManyAcc) = try measureNs(iters) {
        try turn.recordCallMany(
          r2, this: g, keys: keys, values: slice, runCount: n, f64Stride: 2, sloppyThis: true)
      }
      checksum += recManyAcc
      print(
        String(
          format:
            "{\"runner\":\"swift\",\"backend\":\"%@\",\"mode\":\"record_call_many\",\"n\":%d,\"iters\":%d,\"ns_per_row\":%.3f}",
          backend, n, iters, Double(recManyNs) / Double(iters * n)))

      for _ in 0..<warmup {
        checksum += try turn.callMany(f2, this: g, args: slice, argcPerCall: 2, sloppyThis: true)
      }
      let (callManyNs, callManyAcc) = try measureNs(iters) {
        try turn.callMany(f2, this: g, args: slice, argcPerCall: 2, sloppyThis: true)
      }
      checksum += callManyAcc
      print(
        String(
          format:
            "{\"runner\":\"swift\",\"backend\":\"%@\",\"mode\":\"call_many\",\"n\":%d,\"iters\":%d,\"ns_per_row\":%.3f}",
          backend, n, iters, Double(callManyNs) / Double(iters * n)))
    }
  }
  fputs(String(format: "swift checksum=%.3f\n", checksum), stderr)
}

@main
struct SwiftBatchMain {
  static func main() throws {
    let backend = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "quickjs_ng"
    try runBench(backend: backend)
  }
}
