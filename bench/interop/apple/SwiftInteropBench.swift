import Dispatch
import Foundation
import JsBaySDK

private let warmup = 100
private let iterations = 1000
private let payloadSize = 4096

private func elapsed(_ count: Int = iterations, _ operation: () throws -> Void) throws -> UInt64 {
  for _ in 0..<warmup { try operation() }
  let start = DispatchTime.now().uptimeNanoseconds
  for _ in 0..<count { try operation() }
  return DispatchTime.now().uptimeNanoseconds - start
}

private func evalNumber(_ turn: TurnScope, _ source: String) throws {
  let mark = try turn.mark()
  defer { try? turn.rewind(mark) }
  let value = try turn.evaluate(source, filename: "interop.js")
  let number = try TurnScope.asNumber(value) ?? turn.toNumber(value)
  guard number == 42 else { throw JsBayError.status(JsBayStatus.invalidArgument) }
}

private func lifecycle() throws -> UInt64 {
  for index in 0..<warmup {
    let engine = try Engine(id: Int32(1_500_000 + index), allowMainRunLoopAttach: true)
    defer { try? engine.close() }
    try engine.withTurn { turn in try evalNumber(turn, "42") }
  }
  let start = DispatchTime.now().uptimeNanoseconds
  for index in 0..<100 {
    let engine = try Engine(id: Int32(1_500_100 + index), allowMainRunLoopAttach: true)
    defer { try? engine.close() }
    try engine.withTurn { turn in try evalNumber(turn, "42") }
  }
  return DispatchTime.now().uptimeNanoseconds - start
}

do {
  let engine = try Engine(id: 1_400_001, allowMainRunLoopAttach: true)
  defer { try? engine.close() }
  let callback = try engine.bindLocal("benchCallback") { _, _, _ in TurnScope.int32(42) }
  defer { try? callback.close() }
  let eval = try engine.withTurn { turn in
    try elapsed { try evalNumber(turn, "var n=0; for(var i=0;i<64;i++)n+=i; 42") }
  }
  let callbackTime = try engine.withTurn { turn in
    try elapsed { try evalNumber(turn, "benchCallback()") }
  }
  let textJSON = try engine.withTurn { turn in
    try elapsed {
      let mark = try turn.mark()
      defer { try? turn.rewind(mark) }
      let value = try turn.evaluate("({text:'public interop',count:42})", filename: "text-json.js")
      guard try turn.toJson(value) == "{\"text\":\"public interop\",\"count\":42}" else {
        throw JsBayError.status(JsBayStatus.invalidArgument)
      }
    }
  }
  let input = Data(repeating: 7, count: payloadSize)
  let buffer = try engine.withTurn { turn in
    try elapsed {
      let mark = try turn.mark()
      defer { try? turn.rewind(mark) }
      let value = try turn.newArrayBuffer(input)
      guard try turn.copyBuffer(value) == input else {
        throw JsBayError.status(JsBayStatus.invalidArgument)
      }
    }
  }
  let life = try lifecycle()
  print("\(eval) \(callbackTime) \(textJSON) \(buffer) \(life)")
} catch {
  fputs("Swift interop benchmark failed: \(error)\n", stderr)
  exit(2)
}
