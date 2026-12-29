import CoreFoundation
import Darwin
import Foundation
import JsBay

/// Public numeric status values matching `jsbay_status_t`.
public enum JsBayStatus {
  public static let ok = Int32(JSBAY_OK.rawValue)
  public static let exception = Int32(JSBAY_EXCEPTION.rawValue)
  public static let invalidArgument = Int32(JSBAY_INVALID_ARGUMENT.rawValue)
  public static let wrongThread = Int32(JSBAY_WRONG_THREAD.rawValue)
  public static let instanceNotFound = Int32(JSBAY_INSTANCE_NOT_FOUND.rawValue)
  public static let staleValue = Int32(JSBAY_STALE_VALUE.rawValue)
  public static let outOfMemory = Int32(JSBAY_OUT_OF_MEMORY.rawValue)
  public static let unsupported = Int32(JSBAY_UNSUPPORTED.rawValue)
  public static let loopFailed = Int32(JSBAY_LOOP_FAILED.rawValue)
}

public enum JsBayError: Error, Equatable, CustomStringConvertible {
  case status(Int32)
  case engineClosed
  case wrongThread
  case invalidValue

  public var description: String {
    switch self {
    case .status(let raw): return "JsBay status \(raw)"
    case .engineClosed: return "JsBay engine is closed"
    case .wrongThread: return "JsBay must be called on its owner thread"
    case .invalidValue: return "JsBay value is closed or borrowed"
    }
  }

  /// Stable `jsbay_status_t` equivalent for both C failures and SDK precondition failures. Callers must not infer a
  /// status from enum order.
  public var statusCode: Int32 {
    switch self {
    case .status(let raw): return raw
    case .engineClosed: return JsBayStatus.instanceNotFound
    case .wrongThread: return JsBayStatus.wrongThread
    case .invalidValue: return JsBayStatus.staleValue
    }
  }
}

public final class JsException: Error {
  public let value: Value
  fileprivate init(_ value: Value) { self.value = value }

  public func details() throws -> JsExceptionDetails {
    let message = try Self.stringField(value, "message") ?? Self.description(value)
    return JsExceptionDetails(
      message: message,
      stackTraceString: try Self.stringField(value, "stack"),
      fileName: try Self.stringField(value, "fileName") ?? Self.stringField(value, "sourceURL"),
      lineNumber: try Self.integerField(value, "lineNumber") ?? Self.integerField(value, "line"),
      columnNumber: try Self.integerField(value, "columnNumber")
        ?? Self.integerField(value, "column"))
  }

  public func detailsAndClose() throws -> JsExceptionDetails {
    try value.requireOwnedForConsume()
    let snapshot: JsExceptionDetails
    do {
      snapshot = try details()
    } catch {
      try value.close()
      throw error
    }
    try value.close()
    return snapshot
  }

  public func describeDetailedAndClose() throws -> String {
    let details = try detailsAndClose()
    guard let stack = details.stackTraceString, !stack.isEmpty else { return details.message }
    guard !details.message.isEmpty else { return stack }
    let firstLine =
      stack.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(
        String.init) ?? stack
    return firstLine.contains(details.message) ? stack : "\(details.message)\n\(stack)"
  }

  private static func stringField(_ value: Value, _ name: String) throws -> String? {
    let field: Value
    do {
      field = try value.get(name)
    } catch let secondary as JsException {
      try secondary.value.close()
      return nil
    }
    let result: String?
    do {
      switch try field.kind() {
      case .undefined, .null: result = nil
      default: result = try field.string()
      }
    } catch let secondary as JsException {
      try field.close()
      try secondary.value.close()
      return nil
    } catch {
      try field.close()
      throw error
    }
    try field.close()
    return result
  }

  private static func integerField(_ value: Value, _ name: String) throws -> Int? {
    let field: Value
    do {
      field = try value.get(name)
    } catch let secondary as JsException {
      try secondary.value.close()
      return nil
    }
    let result: Int?
    do {
      guard try field.kind() == .number else {
        result = nil
        try field.close()
        return result
      }
      let number = try field.number()
      result =
        number.isFinite && number >= 0 && number <= Double(Int32.max)
          && number.rounded(.towardZero) == number ? Int(number) : nil
    } catch let secondary as JsException {
      try field.close()
      try secondary.value.close()
      return nil
    } catch {
      try field.close()
      throw error
    }
    try field.close()
    return result
  }

  private static func description(_ value: Value) throws -> String {
    do {
      return try value.string()
    } catch let secondary as JsException {
      try secondary.value.close()
      return "JavaScript exception"
    }
  }

  /// Returns the thrown value's text and closes it. A second JavaScript throw closes both values and returns a fixed
  /// fallback.
  public func describeAndClose() throws -> String {
    try value.requireOwnedForConsume()
    do {
      let description = try value.string()
      try value.close()
      return description
    } catch let secondary as JsException {
      defer { try? value.close() }
      try secondary.value.close()
      return "JavaScript exception"
    }
  }
}

public struct JsExceptionDetails: Equatable, Sendable {
  public let message: String
  public let stackTraceString: String?
  public let fileName: String?
  public let lineNumber: Int?
  public let columnNumber: Int?
}

/// A thread-safe, data-only completion for `Engine.bindSync`. It may run on a background queue and never calls Engine
/// or Value APIs. Prefer calling `jsbay_sync_complete` from native code on the hot path.
public final class SyncCompletion: @unchecked Sendable {
  private let requestID: UInt64
  private let lock = NSLock()
  private var terminal = false
  fileprivate init(_ requestID: UInt64) { self.requestID = requestID }
  @discardableResult public func tryResolveString(_ value: String) -> Int32 {
    complete(JSBAY_OK, JSBAY_SYNC_PAYLOAD_UTF8_STRING, Array(value.utf8))
  }
  @discardableResult public func tryResolveBytes(_ bytes: [UInt8]) -> Int32 {
    complete(JSBAY_OK, JSBAY_SYNC_PAYLOAD_BYTES, bytes)
  }
  @discardableResult public func tryReject(_ message: String) -> Int32 {
    complete(JSBAY_EXCEPTION, JSBAY_SYNC_PAYLOAD_UTF8_STRING, Array(message.utf8))
  }
  public func resolveString(_ value: String) throws {
    let status = tryResolveString(value)
    if status != JsBayStatus.ok { throw JsBayError.status(status) }
  }
  public func resolveBytes(_ bytes: [UInt8]) throws {
    let status = tryResolveBytes(bytes)
    if status != JsBayStatus.ok { throw JsBayError.status(status) }
  }
  public func reject(_ message: String) throws {
    let status = tryReject(message)
    if status != JsBayStatus.ok { throw JsBayError.status(status) }
  }
  private func complete(
    _ outcome: jsbay_status_t, _ kind: jsbay_sync_payload_kind_t, _ bytes: [UInt8]
  ) -> Int32 {
    lock.lock()
    defer { lock.unlock() }
    if terminal { return JsBayStatus.staleValue }
    let status: jsbay_status_t = bytes.withUnsafeBufferPointer {
      jsbay_sync_complete(
        requestID, outcome, kind, jsbay_utf8_t(data: $0.baseAddress, len: $0.count))
    }
    let raw = Int32(status.rawValue)
    if raw == JsBayStatus.ok || raw == JsBayStatus.staleValue { terminal = true }
    return raw
  }
}

public enum ValueKind: Equatable {
  case undefined, null, bool, number, string, object, array, function, symbol, bigInt
}

public enum SubmissionStatus: Int32, Equatable, Sendable {
  case completed = 0
  case exception = 1
  case cancelled = 2
}

public enum ShutdownPhase: Int32, Equatable, Sendable {
  case open = 0
  case closing = 1
  case sealed = 2
  case drained = 3
  case cancelled = 4
}

public struct SubmissionResult: Equatable, Sendable {
  public let status: SubmissionStatus
  public let errorData: [UInt8]
  public var error: String { String(decoding: errorData, as: UTF8.self) }
}

public struct ShutdownStatus: Equatable, Sendable {
  public let phase: ShutdownPhase
  public let remainingMilliseconds: UInt64
}

public final class Value {
  fileprivate enum Ownership { case owned, borrowed, expiredBorrowed, closed }
  fileprivate weak var engine: Engine?
  fileprivate var handle: UInt64
  fileprivate var ownership: Ownership

  fileprivate init(engine: Engine, handle: UInt64, ownership: Ownership = .owned) {
    self.engine = engine
    self.handle = handle
    self.ownership = ownership
  }

  deinit {
    // ARC may release on a non-owner thread. Explicit close() is required.
  }

  public func close() throws {
    switch ownership {
    case .closed:
      return
    case .borrowed:
      // Borrowed callback parameters do not own a C reference. Keep the wrapper valid until scope exit, where it
      // becomes stale.
      throw JsBayError.status(JsBayStatus.invalidArgument)
    case .expiredBorrowed:
      throw JsBayError.status(JsBayStatus.staleValue)
    case .owned:
      break
    }
    guard let engine, engine.isOpen else {
      ownership = .closed
      handle = 0
      return
    }
    try engine.requireOwner()
    let status = jsbay_value_release(handle)
    try engine.requireOK(status)
    ownership = .closed
    handle = 0
  }

  public func retain() throws -> Value {
    let engine = try usableEngine()
    var duplicate: UInt64 = 0
    try engine.requireOK(jsbay_value_retain(handle, &duplicate))
    return Value(engine: engine, handle: duplicate)
  }

  public func kind() throws -> ValueKind {
    let engine = try usableEngine()
    let raw = try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      var kind = JSBAY_VALUE_UNDEFINED
      try engine.requireOK(jsbay_local_type(scope, local, &kind))
      return kind
    }
    return try Value.mapKind(raw)
  }

  fileprivate static func mapKind(_ raw: jsbay_value_kind_t) throws -> ValueKind {
    switch raw.rawValue {
    case JSBAY_VALUE_UNDEFINED.rawValue: return .undefined
    case JSBAY_VALUE_NULL.rawValue: return .null
    case JSBAY_VALUE_BOOL.rawValue: return .bool
    case JSBAY_VALUE_NUMBER.rawValue: return .number
    case JSBAY_VALUE_STRING.rawValue: return .string
    case JSBAY_VALUE_OBJECT.rawValue: return .object
    case JSBAY_VALUE_ARRAY.rawValue: return .array
    case JSBAY_VALUE_FUNCTION.rawValue: return .function
    case JSBAY_VALUE_SYMBOL.rawValue: return .symbol
    case JSBAY_VALUE_BIGINT.rawValue: return .bigInt
    default: throw JsBayError.status(-1)
    }
  }

  /// The JavaScript type classification. `kind()` remains as a readable alias.
  public func type() throws -> ValueKind { try kind() }

  public func bool() throws -> Bool {
    let engine = try usableEngine()
    return try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      var output = false
      try engine.requireOK(jsbay_local_to_bool(scope, local, &output))
      return output
    }
  }

  public func number() throws -> Double {
    let engine = try usableEngine()
    return try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      var output = 0.0
      try engine.requireOK(jsbay_local_to_number(scope, local, &output))
      return output
    }
  }

  public func string() throws -> String {
    let engine = try usableEngine()
    return try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      return try engine.localString(scope, local, json: false)
    }
  }

  public func json() throws -> String {
    let engine = try usableEngine()
    return try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      return try engine.localString(scope, local, json: true)
    }
  }

  public func bytes() throws -> Data {
    let engine = try usableEngine()
    return try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      return try engine.localBuffer(scope, local)
    }
  }

  public func get(_ key: String) throws -> Value {
    let engine = try usableEngine()
    return try engine.withUTF8(key) { keyUTF8 in
      try engine.runTurn { scope in
        let local = try engine.importLocal(scope, handle)
        var value: UInt64 = 0
        var exception: UInt64 = 0
        let status = jsbay_local_get(scope, local, keyUTF8, &value, &exception)
        return try engine.retainLocalResult(scope, status, value, exception)
      }
    }
  }

  public func set(_ key: String, to value: Value) throws {
    let engine = try usableEngine()
    try engine.requireSame(value)
    try engine.withUTF8(key) { keyUTF8 in
      try engine.runTurn { scope in
        let localTarget = try engine.importLocal(scope, handle)
        let localValue = try engine.importLocal(scope, value.handle)
        var exception: UInt64 = 0
        let status = jsbay_local_set(scope, localTarget, keyUTF8, localValue, &exception)
        try engine.checkTurnResult(scope, status, exception)
      }
    }
  }

  public func call(this thisValue: Value? = nil, arguments: [Value] = []) throws -> Value {
    let engine = try usableEngine()
    if let thisValue { try engine.requireSame(thisValue) }
    for argument in arguments { try engine.requireSame(argument) }
    return try engine.runTurn { scope in
      let fnLocal = try engine.importLocal(scope, handle)
      let thisLocal =
        if let thisValue {
          try engine.importLocal(scope, thisValue.handle)
        } else {
          TurnScope.undefined
        }
      var localArgs: [UInt64] = []
      localArgs.reserveCapacity(arguments.count)
      for argument in arguments {
        try localArgs.append(engine.importLocal(scope, argument.handle))
      }
      var result: UInt64 = 0
      var exception: UInt64 = 0
      let status = localArgs.withUnsafeBufferPointer {
        jsbay_local_call(scope, fnLocal, thisLocal, $0.baseAddress, $0.count, &result, &exception)
      }
      return try engine.retainLocalResult(scope, status, result, exception)
    }
  }

  public func construct(arguments: [Value] = []) throws -> Value {
    let engine = try usableEngine()
    for argument in arguments { try engine.requireSame(argument) }
    return try engine.runTurn { scope in
      let fnLocal = try engine.importLocal(scope, handle)
      var localArgs: [UInt64] = []
      localArgs.reserveCapacity(arguments.count)
      for argument in arguments {
        try localArgs.append(engine.importLocal(scope, argument.handle))
      }
      var result: UInt64 = 0
      var exception: UInt64 = 0
      let status = localArgs.withUnsafeBufferPointer {
        jsbay_local_construct(scope, fnLocal, $0.baseAddress, $0.count, &result, &exception)
      }
      return try engine.retainLocalResult(scope, status, result, exception)
    }
  }

  public func has(_ key: String) throws -> Bool {
    let engine = try usableEngine()
    return try engine.withUTF8(key) { keyUTF8 in
      try engine.runTurn { scope in
        let local = try engine.importLocal(scope, handle)
        var found = false
        var exception: UInt64 = 0
        let status = jsbay_local_has(scope, local, keyUTF8, &found, &exception)
        try engine.checkTurnResult(scope, status, exception)
        return found
      }
    }
  }

  public func delete(_ key: String) throws -> Bool {
    let engine = try usableEngine()
    return try engine.withUTF8(key) { keyUTF8 in
      try engine.runTurn { scope in
        let local = try engine.importLocal(scope, handle)
        var deleted = false
        var exception: UInt64 = 0
        let status = jsbay_local_delete(scope, local, keyUTF8, &deleted, &exception)
        try engine.checkTurnResult(scope, status, exception)
        return deleted
      }
    }
  }

  public func keys() throws -> Value {
    let engine = try usableEngine()
    return try engine.runTurn { scope in
      let local = try engine.importLocal(scope, handle)
      var array: UInt64 = 0
      var exception: UInt64 = 0
      let status = jsbay_local_keys(scope, local, &array, &exception)
      return try engine.retainLocalResult(scope, status, array, exception)
    }
  }

  public func instanceOf(_ constructor: Value) throws -> Bool {
    let engine = try usableEngine()
    try engine.requireSame(constructor)
    return try engine.runTurn { scope in
      let targetLocal = try engine.importLocal(scope, handle)
      let ctorLocal = try engine.importLocal(scope, constructor.handle)
      var result = false
      var exception: UInt64 = 0
      let status = jsbay_local_instance_of(scope, targetLocal, ctorLocal, &result, &exception)
      try engine.checkTurnResult(scope, status, exception)
      return result
    }
  }

  fileprivate func callbackHandle(for callbackEngine: Engine) throws -> UInt64 {
    try callbackEngine.requireSame(self)
    var duplicate: UInt64 = 0
    try callbackEngine.requireOK(jsbay_value_retain(handle, &duplicate))
    return duplicate
  }

  fileprivate func closeFromCallbackScope() {
    guard ownership == .owned else { return }
    guard let engine, engine.isOpen else {
      ownership = .closed
      handle = 0
      return
    }
    // Callback scopes run on the engine owner thread. A close request made in the callback marks the engine closed;
    // then C must not be touched.
    _ = jsbay_value_release(handle)
    ownership = .closed
    handle = 0
  }

  fileprivate func invalidateBorrowed() {
    guard ownership == .borrowed else { return }
    ownership = .expiredBorrowed
    handle = 0
  }

  fileprivate func usableEngine() throws -> Engine {
    switch ownership {
    case .owned, .borrowed:
      break
    case .expiredBorrowed:
      throw JsBayError.status(JsBayStatus.staleValue)
    case .closed:
      throw JsBayError.invalidValue
    }
    guard handle != 0 else { throw JsBayError.invalidValue }
    guard let engine, engine.isOpen else { throw JsBayError.invalidValue }
    try engine.requireOwner()
    return engine
  }

  fileprivate func requireOwnedForConsume() throws {
    switch ownership {
    case .owned:
      break
    case .borrowed:
      throw JsBayError.status(JsBayStatus.invalidArgument)
    case .expiredBorrowed, .closed:
      throw JsBayError.status(JsBayStatus.staleValue)
    }
    guard handle != 0, let engine else { throw JsBayError.status(JsBayStatus.staleValue) }
    try engine.requireOpen()
  }
}

public struct ResourceLimits: Equatable, Sendable {
  public var maxTimers: Int
  public var maxTsfnHandles: Int
  public var maxPendingCalls: Int
  public var maxPendingBytes: Int
  public var maxPendingTasks: Int

  public init(
    maxTimers: Int = 4096,
    maxTsfnHandles: Int = 256,
    maxPendingCalls: Int = 4096,
    maxPendingBytes: Int = 8 * 1024 * 1024,
    maxPendingTasks: Int = 4096
  ) {
    self.maxTimers = maxTimers
    self.maxTsfnHandles = maxTsfnHandles
    self.maxPendingCalls = maxPendingCalls
    self.maxPendingBytes = maxPendingBytes
    self.maxPendingTasks = maxPendingTasks
  }

  fileprivate func withCLimits<R>(_ body: (UnsafePointer<jsbay_resource_limits_t>) throws -> R)
    throws -> R
  {
    guard maxTimers >= 0, maxTsfnHandles >= 0, maxPendingCalls >= 0, maxPendingBytes >= 0,
      maxPendingTasks >= 0
    else {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    var limits = jsbay_resource_limits_t(
      struct_size: UInt32(MemoryLayout<jsbay_resource_limits_t>.size),
      max_timers: maxTimers,
      max_tsfn_handles: maxTsfnHandles,
      max_pending_calls: maxPendingCalls,
      max_pending_bytes: maxPendingBytes,
      max_pending_tasks: maxPendingTasks
    )
    return try withUnsafePointer(to: &limits, body)
  }
}

public struct ResourceUsage: Equatable, Sendable {
  public var timers: Int
  public var tsfnHandles: Int
  public var pendingCalls: Int
  public var nativeTasks: Int
  public var scriptTasks: Int
  public var pendingBytes: Int
  public var limits: ResourceLimits
}

public struct InstanceSnapshot: Equatable, Sendable {
  public var engine: UInt64
  public var ownerThreadId: UInt64
  public var loopMode: UInt8
  public var flags: UInt8
  public var admissionClassRaw: Int
  public var timersReserved: Int
  public var timersRegistered: Int
  public var scriptTasksQueued: Int
  public var nativeTasksQueued: Int
  public var pendingBytes: Int
  public var maxTimers: Int
  public var maxPendingTasks: Int
  public var maxPendingBytes: Int
}

public struct ResourceGlobalUsage: Equatable, Sendable {
  public var timers: Int
  public var tsfnHandles: Int
  public var pendingCalls: Int
  public var nativeTasks: Int
  public var scriptTasks: Int
  public var pendingBytes: Int
  public var maxTimers: Int
  public var maxTsfnHandles: Int
  public var maxPendingCalls: Int
  public var maxNativeTasks: Int
  public var maxScriptTasks: Int
  public var maxPendingBytes: Int
  public var fgHeadroomTimers: Int
  public var fgHeadroomTsfnHandles: Int
  public var fgHeadroomPendingCalls: Int
  public var fgHeadroomNativeTasks: Int
  public var fgHeadroomScriptTasks: Int
  public var fgHeadroomPendingBytes: Int
  public var bgEffectiveMaxTimers: Int
  public var bgEffectiveMaxTsfnHandles: Int
  public var bgEffectiveMaxPendingCalls: Int
  public var bgEffectiveMaxNativeTasks: Int
  public var bgEffectiveMaxScriptTasks: Int
  public var bgEffectiveMaxPendingBytes: Int
}

public final class Engine {
  public enum Primitive {
    case undefined, null
    case bool(Bool)
    case number(Double)
    case string(String)
  }
  public final class CacheOptions {
    public let directory: String
    public let version: String
    public fileprivate(set) var didHit = false
    public init(directory: String, version: String) {
      self.directory = directory
      self.version = version
    }
  }

  public typealias NativeCallback = (Value, [Value]) throws -> Value
  public typealias LocalCallback = (
    _ scope: TurnScope, _ thisValue: UInt64, _ arguments: UnsafeBufferPointer<UInt64>
  ) throws -> UInt64
  public typealias SyncStarter = (Value, [Value], SyncCompletion) -> Void
  fileprivate final class Binding {
    weak var engine: Engine?
    let callback: NativeCallback
    init(_ engine: Engine, _ callback: @escaping NativeCallback) {
      self.engine = engine
      self.callback = callback
    }
  }
  fileprivate final class LocalBinding {
    weak var engine: Engine?
    let callback: LocalCallback
    init(_ engine: Engine, _ callback: @escaping LocalCallback) {
      self.engine = engine
      self.callback = callback
    }
  }
  fileprivate final class NumberBinding {
    let callback: (UnsafeBufferPointer<Double>) throws -> Double
    init(_ callback: @escaping (UnsafeBufferPointer<Double>) throws -> Double) {
      self.callback = callback
    }
  }
  fileprivate final class SyncBinding {
    let starter: SyncStarter
    init(_ starter: @escaping SyncStarter) { self.starter = starter }
  }
  fileprivate final class SubmissionBinding {
    let completion: (SubmissionResult) -> Void
    init(_ completion: @escaping (SubmissionResult) -> Void) { self.completion = completion }
  }
  fileprivate final class LoopBinding {
    private struct TaskInvocation {
      let task: @convention(c) (UnsafeMutableRawPointer?) -> Void
      let data: UnsafeMutableRawPointer?
    }

    private let lock = NSLock()
    private let runLoop: CFRunLoop
    private var attached = true
    private var generation: UInt64 = 0
    private var timer: CFRunLoopTimer?
    private let id: jsbay_engine_t

    init(_ runLoop: CFRunLoop, id: jsbay_engine_t) {
      self.runLoop = runLoop
      self.id = id
    }

    func schedule(
      _ delay: UInt64, _ task: @escaping @convention(c) (UnsafeMutableRawPointer?) -> Void,
      _ data: UnsafeMutableRawPointer?
    ) -> Bool {
      lock.lock()
      guard attached else {
        lock.unlock()
        return false
      }
      generation &+= 1
      let ticket = generation
      lock.unlock()
      CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [self] in
        lock.lock()
        guard attached, generation == ticket else {
          lock.unlock()
          return
        }
        if let timer { CFRunLoopTimerInvalidate(timer) }
        let fireAt = CFAbsoluteTimeGetCurrent() + Double(delay) / 1_000
        timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireAt, 0, 0, 0) {
          [weak self] _ in
          guard let self else { return }
          self.lock.lock()
          let run = self.attached && self.generation == ticket
          self.timer = nil
          self.lock.unlock()
          if run {
            var invocation = TaskInvocation(task: task, data: data)
            guard
              jsbay_engine_with_access(
                self.id,
                { userData in
                  guard let userData else { return }
                  let invocation = userData.assumingMemoryBound(to: TaskInvocation.self).pointee
                  invocation.task(invocation.data)
                },
                &invocation
              ) == JSBAY_OK
            else { return }
            _ = jsbay_engine_loop_status(self.id)
          }
        }
        CFRunLoopAddTimer(runLoop, timer!, .commonModes)
        lock.unlock()
      }
      CFRunLoopWakeUp(runLoop)
      return true
    }

    /// Soft cancel: drop the pending timer only. Binding stays reusable for suspend/resume.
    func cancel() {
      lock.lock()
      generation &+= 1
      if let timer { CFRunLoopTimerInvalidate(timer) }
      timer = nil
      lock.unlock()
    }

    /// Hard teardown used only when releasing the binding after detach/destroy.
    func shutdown() {
      lock.lock()
      attached = false
      generation &+= 1
      if let timer { CFRunLoopTimerInvalidate(timer) }
      timer = nil
      lock.unlock()
    }
  }

  public let id: jsbay_engine_t
  fileprivate let owner: pthread_t
  private let allowMainRunLoopAttach: Bool
  private let synchronous: Bool
  private var callbackScopes: [CallbackScope] = []
  private var loopBinding: UnsafeMutableRawPointer?
  fileprivate var loopRestoreFailure: Int32?
  fileprivate private(set) var isOpen = true
  private var teardownPending = false

  public convenience init() throws {
    try self.init(limits: nil, allowMainRunLoopAttach: false, synchronous: false)
  }

  /// Creates an engine on the calling thread and attaches the automatic CFRunLoop driver.
  ///
  /// Attaching to the process main run loop schedules JavaScript on the UI/main thread. Multi-instance hosts should
  /// create one engine per dedicated owner thread instead. Pass `allowMainRunLoopAttach: true` only when intentionally
  /// attaching there.
  public convenience init(allowMainRunLoopAttach: Bool) throws {
    try self.init(
      limits: nil, allowMainRunLoopAttach: allowMainRunLoopAttach, synchronous: false)
  }

  public convenience init(synchronous: Bool) throws {
    try self.init(limits: nil, allowMainRunLoopAttach: false, synchronous: synchronous)
  }

  public init(
    limits: ResourceLimits?, allowMainRunLoopAttach: Bool = false,
    synchronous: Bool = false
  ) throws {
    self.owner = pthread_self()
    self.allowMainRunLoopAttach = allowMainRunLoopAttach
    self.synchronous = synchronous
    if !synchronous && Engine.isCurrentMainRunLoop() && !allowMainRunLoopAttach {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    var createdHandle: jsbay_engine_t = 0
    let createdStatus: jsbay_status_t
    if let limits {
      createdStatus = try limits.withCLimits { limitsPtr in
        var opts = jsbay_engine_options_t()
        opts.struct_size = UInt32(MemoryLayout<jsbay_engine_options_t>.size)
        opts.limits = limitsPtr
        return jsbay_engine_create(&opts, &createdHandle)
      }
    } else {
      createdStatus = jsbay_engine_create(nil, &createdHandle)
    }
    guard createdStatus.rawValue == JSBAY_OK.rawValue else {
      throw JsBayError.status(Int32(createdStatus.rawValue))
    }
    self.id = createdHandle
    if !synchronous {
      let binding = LoopBinding(CFRunLoopGetCurrent(), id: createdHandle)
      let pointer = Unmanaged.passRetained(binding).toOpaque()
      let status = jsbay_engine_attach_loop(
        createdHandle, jsbaySwiftLoopSchedule, jsbaySwiftLoopCancel, pointer)
      guard status.rawValue == JSBAY_OK.rawValue else {
        Unmanaged<LoopBinding>.fromOpaque(pointer).release()
        _ = jsbay_engine_destroy(createdHandle)
        throw JsBayError.status(Int32(status.rawValue))
      }
      loopBinding = pointer
    }
    Engine.liveLock.lock()
    Engine.live[createdHandle] = WeakBox(self)
    Engine.liveLock.unlock()
  }

  deinit {
    // Explicit close() is required; no C calls from deinit.
  }

  public func close() throws {
    try requireOwner()
    Engine.liveLock.lock()
    if !isOpen {
      let retry = self.teardownPending
      let pending = self.loopBinding
      Engine.liveLock.unlock()
      if !retry {
        if pending != nil {
          var destroyed = false
          _ = jsbay_engine_is_destroyed(id, &destroyed)
          if destroyed {
            Engine.liveLock.lock()
            let still = self.loopBinding
            self.loopBinding = nil
            Engine.liveLock.unlock()
            if let still {
              Unmanaged<LoopBinding>.fromOpaque(still).takeUnretainedValue().shutdown()
              Unmanaged<LoopBinding>.fromOpaque(still).release()
            }
          }
        }
        return
      }
      return try finishClose(
        binding: pending, detachStatus: JSBAY_OK, detached: true, retryDetach: pending != nil)
    }
    isOpen = false
    Engine.live.removeValue(forKey: id)
    let binding = self.loopBinding
    self.loopBinding = nil
    Engine.liveLock.unlock()

    var detachStatus = JSBAY_OK
    if binding != nil {
      detachStatus = jsbay_engine_detach_loop(id)
    }
    let detached = binding == nil || detachStatus.rawValue == JSBAY_OK.rawValue
    try finishClose(
      binding: binding, detachStatus: detachStatus, detached: detached, retryDetach: false)
  }

  private func finishClose(
    binding: UnsafeMutableRawPointer?, detachStatus: jsbay_status_t, detached: Bool,
    retryDetach: Bool
  ) throws {
    var detachStatus = detachStatus
    var detached = detached
    if retryDetach, binding != nil {
      detachStatus = jsbay_engine_detach_loop(id)
      detached = detachStatus.rawValue == JSBAY_OK.rawValue
    }
    let destroyStatus = jsbay_engine_destroy(id)
    var destroyed = false
    _ = jsbay_engine_is_destroyed(id, &destroyed)
    let destroyAccepted = destroyStatus.rawValue == JSBAY_OK.rawValue || destroyed
    // Release once detach succeeded or teardown has removed the engine. Otherwise keep the retain for a later close.
    if let binding, detached || destroyed {
      Unmanaged<LoopBinding>.fromOpaque(binding).takeUnretainedValue().shutdown()
      Unmanaged<LoopBinding>.fromOpaque(binding).release()
      Engine.liveLock.lock()
      self.loopBinding = nil
      Engine.liveLock.unlock()
    } else if let binding {
      Engine.liveLock.lock()
      self.loopBinding = binding
      Engine.liveLock.unlock()
    }
    Engine.liveLock.lock()
    self.teardownPending = !destroyAccepted
    Engine.liveLock.unlock()
    if !destroyAccepted {
      try requireOK(destroyStatus)
    }
    if !detached {
      try requireOK(detachStatus)
    }
  }

  public func evaluate(_ source: String, filename: String = "<eval>", cache: CacheOptions? = nil)
    throws -> Value
  {
    try requireOpen()
    return try withUTF8(source) { try evaluateSource($0, filename: filename, cache: cache) }
  }

  public func evaluate(_ source: Data, filename: String = "<eval>", cache: CacheOptions? = nil)
    throws -> Value
  {
    try requireOpen()
    return try source.withUnsafeBytes { bytes in
      try evaluateSource(
        jsbay_utf8_t(
          data: bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), len: bytes.count),
        filename: filename, cache: cache)
    }
  }

  private func evaluateSource(_ source: jsbay_utf8_t, filename: String, cache: CacheOptions?) throws
    -> Value
  {
    return try withUTF8(filename) { filename in
      var value: UInt64 = 0
      var exception: UInt64 = 0
      if let cache {
        return try withUTF8(cache.directory) { dir in
          try withUTF8(cache.version) { version in
            cache.didHit = false
            return try withUnsafeMutablePointer(to: &cache.didHit) { hit in
              var options = jsbay_engine_evaluate_options_t(
                struct_size: UInt32(MemoryLayout<jsbay_engine_evaluate_options_t>.size),
                cache_dir: dir, cache_version: version, out_cache_hit: hit)
              let status = jsbay_engine_evaluate(
                id, source, filename, &options, &value, &exception)
              return try valueResult(status, value, exception)
            }
          }
        }
      }
      let status = jsbay_engine_evaluate(id, source, filename, nil, &value, &exception)
      return try valueResult(status, value, exception)
    }
  }

  public func global() throws -> Value {
    try runTurn { scope in
      var local: UInt64 = 0
      try requireOK(jsbay_local_global(scope, &local))
      return try retainLocal(scope, local)
    }
  }
  public func undefined() throws -> Value {
    try runTurn { scope in try retainLocal(scope, TurnScope.undefined) }
  }
  public func null() throws -> Value {
    try runTurn { scope in try retainLocal(scope, TurnScope.null) }
  }
  public func bool(_ input: Bool) throws -> Value {
    try runTurn { scope in try retainLocal(scope, TurnScope.bool(input)) }
  }
  public func number(_ input: Double) throws -> Value {
    try runTurn { scope in try retainLocal(scope, TurnScope.number(input)) }
  }
  public func string(_ input: String) throws -> Value {
    try withUTF8(input) { text in
      try runTurn { scope in
        var local: UInt64 = 0
        try requireOK(jsbay_local_new_string(scope, text, &local))
        return try retainLocal(scope, local)
      }
    }
  }
  public func arrayBuffer(_ input: Data) throws -> Value {
    try runTurn { scope in
      var local: UInt64 = 0
      let status = input.withUnsafeBytes { bytes in
        jsbay_local_new_array_buffer(
          scope, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &local)
      }
      try requireOK(status)
      return try retainLocal(scope, local)
    }
  }
  public func arrayBufferNoCopy(_ input: Data) throws -> Value {
    try requireOpen()
    guard !input.isEmpty else { return try arrayBuffer(input) }
    return try runTurn { scope in
      let count = input.count
      guard let fixed = malloc(count) else { throw JsBayError.status(JsBayStatus.outOfMemory) }
      input.copyBytes(to: fixed.assumingMemoryBound(to: UInt8.self), count: count)
      var local: UInt64 = 0
      let status = jsbay_local_new_array_buffer_no_copy(
        scope,
        fixed,
        count,
        { _, bytes, _ in
          if let bytes { free(bytes) }
        },
        nil,
        &local
      )
      try requireOK(status)
      return try retainLocal(scope, local)
    }
  }

  public func arrayBufferNoCopy(
    bytes: UnsafeMutableRawPointer,
    count: Int,
    deallocator: (@Sendable (UnsafeMutableRawPointer, Int) -> Void)? = nil
  ) throws -> Value {
    do {
      try requireOpen()
    } catch {
      deallocator?(bytes, count)
      throw error
    }
    guard count >= 0 else {
      deallocator?(bytes, count)
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    guard count > 0 else {
      deallocator?(bytes, 0)
      return try arrayBuffer(Data())
    }
    final class DeallocBox: @unchecked Sendable {
      let dealloc: (@Sendable (UnsafeMutableRawPointer, Int) -> Void)?
      init(_ d: (@Sendable (UnsafeMutableRawPointer, Int) -> Void)?) { self.dealloc = d }
    }
    var handedToNative = false
    do {
      return try runTurn { scope in
        let user: UnsafeMutableRawPointer? =
          if let deallocator {
            Unmanaged.passRetained(DeallocBox(deallocator)).toOpaque()
          } else {
            nil
          }
        var local: UInt64 = 0
        handedToNative = true
        let status = jsbay_local_new_array_buffer_no_copy(
          scope,
          bytes,
          count,
          { userData, b, len in
            guard let userData else { return }
            let box = Unmanaged<DeallocBox>.fromOpaque(userData).takeRetainedValue()
            if let b {
              box.dealloc?(b, len)
            }
          },
          user,
          &local
        )
        try requireOK(status)
        return try retainLocal(scope, local)
      }
    } catch {
      if !handedToNative {
        deallocator?(bytes, count)
      }
      throw error
    }
  }
  public func object() throws -> Value {
    try runTurn { scope in
      var local: UInt64 = 0
      try requireOK(jsbay_local_new_object(scope, &local))
      return try retainLocal(scope, local)
    }
  }
  public func array() throws -> Value {
    try runTurn { scope in
      var local: UInt64 = 0
      try requireOK(jsbay_local_new_array(scope, &local))
      return try retainLocal(scope, local)
    }
  }
  public func error(_ message: String) throws -> Value {
    try withUTF8(message) { text in
      try runTurn { scope in
        var local: UInt64 = 0
        try requireOK(jsbay_local_new_error(scope, text, &local))
        return try retainLocal(scope, local)
      }
    }
  }

  /// Creates a JavaScript primitive with one stable entry point for wrappers.
  public func newPrimitive(_ primitive: Primitive) throws -> Value {
    switch primitive {
    case .undefined: return try undefined()
    case .null: return try null()
    case .bool(let input): return try bool(input)
    case .number(let input): return try number(input)
    case .string(let input): return try string(input)
    }
  }

  public func json(_ text: String) throws -> Value {
    try requireOpen()
    return try withUTF8(text) { text in
      try runTurn { scope in
        var local: UInt64 = 0
        var exception: UInt64 = 0
        let status = jsbay_local_new_json(scope, text, &local, &exception)
        return try retainLocalResult(scope, status, local, exception)
      }
    }
  }

  public func createKey(_ name: String) throws -> PropertyKey {
    try requireOpen()
    var raw: UInt64 = 0
    try withUTF8(name) { utf8 in
      try requireOK(jsbay_key_create(id, utf8, &raw))
    }
    return PropertyKey(engine: self, rawKey: raw)
  }

  fileprivate func borrowTurnScope(_ rawScope: UInt64) -> TurnScope {
    TurnScope(engine: self, scope: rawScope)
  }

  fileprivate func returnTurnScope(_ turnScope: TurnScope) {
    turnScope.invalidate()
  }

  public func withTurn<T>(_ body: (TurnScope) throws -> T) throws -> T {
    try runTurn { rawScope in
      let turn = borrowTurnScope(rawScope)
      defer { returnTurnScope(turn) }
      return try body(turn)
    }
  }

  public func bind(_ name: String, _ callback: @escaping NativeCallback) throws -> Value {
    try requireOpen()
    let pointer = Unmanaged.passRetained(Binding(self, callback)).toOpaque()
    var function: UInt64 = 0
    var exception: UInt64 = 0
    do {
      let value = try withUTF8(name) { name -> Value in
        let status = jsbay_engine_bind_local(
          id, name, jsbaySwiftCallback, pointer, jsbaySwiftFinalize, &function, &exception)
        return try valueResult(status, function, exception)
      }
      return value
    } catch {
      Unmanaged<Binding>.fromOpaque(pointer).release()
      throw error
    }
  }

  public func bindLocal(_ name: String, _ callback: @escaping LocalCallback) throws -> Value {
    try requireOpen()
    let pointer = Unmanaged.passRetained(LocalBinding(self, callback)).toOpaque()
    var function: UInt64 = 0
    var exception: UInt64 = 0
    do {
      let value = try withUTF8(name) { name -> Value in
        let status = jsbay_engine_bind_local(
          id, name, jsbaySwiftLocalCallback, pointer, jsbaySwiftLocalFinalize, &function, &exception
        )
        return try valueResult(status, function, exception)
      }
      return value
    } catch {
      Unmanaged<LocalBinding>.fromOpaque(pointer).release()
      throw error
    }
  }

  public func bindNumber(
    _ name: String, _ callback: @escaping (UnsafeBufferPointer<Double>) throws -> Double
  ) throws -> Value {
    try requireOpen()
    let pointer = Unmanaged.passRetained(NumberBinding(callback)).toOpaque()
    var function: UInt64 = 0
    var exception: UInt64 = 0
    do {
      return try withUTF8(name) { name -> Value in
        let status = jsbay_engine_bind_local_f64(
          id, name, jsbaySwiftNumberCallback, pointer, jsbaySwiftNumberFinalize, &function,
          &exception)
        return try valueResult(status, function, exception)
      }
    } catch {
      Unmanaged<NumberBinding>.fromOpaque(pointer).release()
      throw error
    }
  }

  public func bindSync(
    _ name: String, timeoutMilliseconds: UInt64, _ starter: @escaping SyncStarter
  ) throws -> Value {
    try requireOpen()
    guard timeoutMilliseconds > 0 else { throw JsBayError.status(JsBayStatus.invalidArgument) }
    let pointer = Unmanaged.passRetained(SyncBinding(starter)).toOpaque()
    var function: UInt64 = 0
    var exception: UInt64 = 0
    do {
      return try withUTF8(name) { name in
        try valueResult(
          jsbay_engine_bind_sync(
            id, name, jsbaySwiftSyncStart, pointer, jsbaySwiftSyncFinalize, timeoutMilliseconds,
            &function, &exception), function, exception)
      }
    } catch {
      Unmanaged<SyncBinding>.fromOpaque(pointer).release()
      throw error
    }
  }

  /// Builds an exception that preserves the exact JavaScript value to throw.
  public func exception(_ value: Value) throws -> JsException {
    try requireSame(value)
    return JsException(value)
  }

  /// Blocks the owner thread on the core loop. Refuses the process main thread unless this engine was created with
  /// `allowMainRunLoopAttach: true`.
  public func runLoop() throws {
    try requireOpen()
    if Engine.isMainThread() && !allowMainRunLoopAttach {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    try requireOK(jsbay_engine_detach_loop(id))
    let runStatus = jsbay_engine_run_loop(id)
    guard runStatus.rawValue == JSBAY_OK.rawValue else {
      // A synchronous engine has no platform loop driver, so it stays detached after runLoop returns or fails.
      if !synchronous {
        let restoreStatus = restoreAutomaticLoop()
        if restoreStatus.rawValue != JSBAY_OK.rawValue, isOpen {
          loopRestoreFailure = Int32(restoreStatus.rawValue)
        }
      }
      throw JsBayError.status(Int32(runStatus.rawValue))
    }
    guard isOpen else { return }
    guard !synchronous else { return }
    let restoreStatus = restoreAutomaticLoop()
    guard restoreStatus.rawValue == JSBAY_OK.rawValue else {
      loopRestoreFailure = Int32(restoreStatus.rawValue)
      throw JsBayError.status(Int32(restoreStatus.rawValue))
    }
  }

  private func restoreAutomaticLoop() -> jsbay_status_t {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return JSBAY_INSTANCE_NOT_FOUND }
    let binding = LoopBinding(CFRunLoopGetCurrent(), id: id)
    let pointer = Unmanaged.passRetained(binding).toOpaque()
    let status = jsbay_engine_attach_loop(
      id, jsbaySwiftLoopSchedule, jsbaySwiftLoopCancel, pointer)
    guard status.rawValue == JSBAY_OK.rawValue else {
      Unmanaged<LoopBinding>.fromOpaque(pointer).release()
      return status
    }
    if let previous = loopBinding {
      Unmanaged<LoopBinding>.fromOpaque(previous).takeUnretainedValue().shutdown()
      Unmanaged<LoopBinding>.fromOpaque(previous).release()
    }
    loopBinding = pointer
    loopRestoreFailure = nil
    return status
  }
  public func stopLoop() -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return false }
    return jsbay_engine_stop_loop(id) == JSBAY_OK
  }
  /// Keep-alive pause for multi-runtime Hide. Cancels pending platform schedules without detaching or clearing
  /// timers/VM state.
  public func suspendLoop() -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return false }
    return jsbay_engine_suspend(id) == JSBAY_OK
  }
  /// Resume after `suspendLoop`. Does not recreate the engine.
  public func resumeLoop() -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return false }
    return jsbay_engine_resume(id) == JSBAY_OK
  }
  public enum AdmissionClass: Int {
    case foreground = 0
    case background = 1
  }

  /// Future admissions only. Pair Hide→background and Show→foreground with suspend/resume.

  public static func listEngines() -> [jsbay_engine_t] {
    var total: Int = 0
    let countStatus = jsbay_engine_list(nil, 0, &total)
    guard countStatus == JSBAY_OK, total > 0 else { return [] }
    for attempt in 0..<2 {
      var engines = [jsbay_engine_t](repeating: 0, count: total)
      var written: Int = 0
      let status = engines.withUnsafeMutableBufferPointer { buf in
        jsbay_engine_list(buf.baseAddress, buf.count, &written)
      }
      guard status == JSBAY_OK else { return [] }
      if written > total && attempt == 0 {
        total = written
        continue
      }
      return written < total ? Array(engines.prefix(written)) : engines
    }
    return []
  }

  public static func snapshot(identifier: jsbay_engine_t) -> InstanceSnapshot? {
    var snap = jsbay_instance_snapshot_t()
    snap.struct_size = UInt32(MemoryLayout<jsbay_instance_snapshot_t>.size)
    guard jsbay_engine_snapshot(identifier, &snap) == JSBAY_OK else { return nil }
    return InstanceSnapshot(
      engine: snap.engine,
      ownerThreadId: snap.owner_thread_id,
      loopMode: snap.loop_mode,
      flags: snap.flags,
      admissionClassRaw: Int(snap.admission_class.rawValue),
      timersReserved: Int(snap.timers_reserved),
      timersRegistered: Int(snap.timers_registered),
      scriptTasksQueued: Int(snap.script_tasks_queued),
      nativeTasksQueued: Int(snap.native_tasks_queued),
      pendingBytes: Int(snap.pending_bytes),
      maxTimers: Int(snap.max_timers),
      maxPendingTasks: Int(snap.max_pending_tasks),
      maxPendingBytes: Int(snap.max_pending_bytes))
  }

  public func snapshot() -> InstanceSnapshot? {
    return Engine.snapshot(identifier: id)
  }

  @discardableResult public func setAdmissionClass(_ cls: AdmissionClass) -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return false }
    let native =
      cls == .background
      ? JSBAY_ADMISSION_BACKGROUND : JSBAY_ADMISSION_FOREGROUND
    return jsbay_engine_set_admission_class(id, native) == JSBAY_OK
  }

  public func admissionClass() -> AdmissionClass {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return .foreground }
    var out = JSBAY_ADMISSION_FOREGROUND
    guard jsbay_engine_get_admission_class(id, &out) == JSBAY_OK else { return .foreground }
    return out == JSBAY_ADMISSION_BACKGROUND ? .background : .foreground
  }

  public func isSuspended() -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return false }
    var susp = false
    return jsbay_engine_is_suspended(id, &susp) == JSBAY_OK && susp
  }
  /// Requests asynchronous interruption of JavaScript execution. Thread-safe. Latches a persistent user-interrupt flag that must be cleared via clearInterrupt before executing subsequent scripts.
  public func requestInterrupt() -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, Engine.live[id]?.value === self else { return false }
    return jsbay_engine_request_interrupt(id) == JSBAY_OK
  }
  /// Clears a previously requested user interrupt before executing more JavaScript.
  public func clearInterrupt() throws -> Bool {
    try requireOpen()
    return jsbay_engine_clear_interrupt(id) == JSBAY_OK
  }
  /// Arms a relative execution limit in milliseconds without blocking. Zero disables the limit. Deadlines expire automatically and do not latch a persistent interrupt flag.
  public func setExecutionTimeLimit(milliseconds: UInt64) throws -> Bool {
    try requireOpen()
    return jsbay_engine_set_execution_time_limit(id, milliseconds) == JSBAY_OK
  }
  public func setExecutionBudget(milliseconds: UInt64) throws -> Bool {
    try requireOpen()
    return jsbay_engine_set_execution_budget(id, milliseconds) == JSBAY_OK
  }
  public func setMemoryLimit(bytes: UInt64) throws -> Bool {
    try requireOpen()
    return jsbay_engine_set_memory_limit(id, bytes) == JSBAY_OK
  }

  /// Submits source to the core FIFO. A successful submission invokes completion once after its checkpoint.
  @discardableResult public func postScript(
    _ source: String, filename: String = "<submission>",
    completion: ((SubmissionResult) -> Void)? = nil
  ) throws -> Bool {
    try requireOpenCrossThread()
    return try withUTF8(source) {
      try postScriptSource($0, filename: filename, completion: completion)
    }
  }

  @discardableResult public func postScript(
    _ source: Data, filename: String = "<submission>",
    completion: ((SubmissionResult) -> Void)? = nil
  ) throws -> Bool {
    try requireOpenCrossThread()
    return try source.withUnsafeBytes { bytes in
      try postScriptSource(
        jsbay_utf8_t(
          data: bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), len: bytes.count),
        filename: filename, completion: completion)
    }
  }

  private func postScriptSource(
    _ source: jsbay_utf8_t, filename: String, completion: ((SubmissionResult) -> Void)?
  ) throws -> Bool {
    return try withUTF8(filename) { filenameText in
      try postSubmission(completion) { callback, userData in
        jsbay_engine_post_script(id, source, filenameText, callback, userData) == JSBAY_OK
      }
    }
  }

  /// Posts an ordered core fence. Sealing rejects later submissions after admission.
  @discardableResult public func postFence(
    sealShutdown: Bool = false, completion: ((SubmissionResult) -> Void)? = nil
  ) throws -> Bool {
    try requireOpenCrossThread()
    return try postSubmission(completion) { callback, userData in
      jsbay_engine_post_fence(id, sealShutdown, callback, userData) == JSBAY_OK
    }
  }

  /// Asynchronously posts a garbage collection task to the engine event loop.
  @discardableResult public func postGc() throws -> Bool {
    try requireOpenCrossThread()
    return jsbay_engine_post_gc(id) == JSBAY_OK
  }

  @discardableResult public func beginShutdown(graceMilliseconds: UInt64) throws -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen, graceMilliseconds > 0 else { return false }
    return jsbay_engine_begin_shutdown(id, graceMilliseconds) == JSBAY_OK
  }

  public func shutdownStatus() -> ShutdownStatus? {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    guard isOpen else { return nil }
    var status = jsbay_shutdown_status_t()
    guard jsbay_engine_shutdown_status(id, &status) == JSBAY_OK,
      let phase = ShutdownPhase(rawValue: Int32(status.phase.rawValue))
    else { return nil }
    return ShutdownStatus(phase: phase, remainingMilliseconds: status.remaining_ms)
  }

  /// Cancels only this engine's immutable core generation.
  @discardableResult public func cancel() -> Bool {
    Engine.liveLock.lock()
    defer { Engine.liveLock.unlock() }
    return isOpen && jsbay_engine_cancel(id) == JSBAY_OK
  }

  private func postSubmission(
    _ completion: ((SubmissionResult) -> Void)?,
    _ submit: (
      (
        @convention(c) (
          jsbay_engine_t, jsbay_submission_status_t, UnsafePointer<UInt8>?, Int,
          UnsafeMutableRawPointer?
        ) -> Void
      )?, UnsafeMutableRawPointer?
    ) -> Bool
  ) throws -> Bool {
    if let completion {
      let userData = Unmanaged.passRetained(SubmissionBinding(completion)).toOpaque()
      if submit(jsbaySwiftSubmissionComplete, userData) { return true }
      Unmanaged<SubmissionBinding>.fromOpaque(userData).release()
      return false
    }
    return submit(nil, nil)
  }

  public func setResourceLimits(_ limits: ResourceLimits) throws -> Bool {
    try requireOpen()
    return try limits.withCLimits { jsbay_engine_set_resource_limits(id, $0) == JSBAY_OK }
  }

  public func resourceUsage() throws -> ResourceUsage {
    try requireOpen()
    var usage = jsbay_resource_usage_t(
      struct_size: UInt32(MemoryLayout<jsbay_resource_usage_t>.size),
      timers: 0, tsfn_handles: 0, pending_calls: 0, native_tasks: 0, script_tasks: 0,
      pending_bytes: 0,
      max_timers: 0, max_tsfn_handles: 0, max_pending_calls: 0, max_pending_bytes: 0,
      max_pending_tasks: 0)
    guard jsbay_engine_get_resource_usage(id, &usage) == JSBAY_OK else {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    return ResourceUsage(
      timers: usage.timers,
      tsfnHandles: usage.tsfn_handles,
      pendingCalls: usage.pending_calls,
      nativeTasks: usage.native_tasks,
      scriptTasks: usage.script_tasks,
      pendingBytes: usage.pending_bytes,
      limits: ResourceLimits(
        maxTimers: usage.max_timers,
        maxTsfnHandles: usage.max_tsfn_handles,
        maxPendingCalls: usage.max_pending_calls,
        maxPendingBytes: usage.max_pending_bytes,
        maxPendingTasks: usage.max_pending_tasks))
  }

  public static func globalResourceUsage() throws -> ResourceGlobalUsage {
    var usage = jsbay_resource_global_usage_t(
      struct_size: UInt32(MemoryLayout<jsbay_resource_global_usage_t>.size),
      timers: 0, tsfn_handles: 0, pending_calls: 0, native_tasks: 0, script_tasks: 0,
      pending_bytes: 0,
      max_timers: 0, max_tsfn_handles: 0, max_pending_calls: 0, max_native_tasks: 0,
      max_script_tasks: 0,
      max_pending_bytes: 0,
      fg_headroom_timers: 0, fg_headroom_tsfn_handles: 0, fg_headroom_pending_calls: 0,
      fg_headroom_native_tasks: 0, fg_headroom_script_tasks: 0, fg_headroom_pending_bytes: 0,
      bg_effective_max_timers: 0, bg_effective_max_tsfn_handles: 0,
      bg_effective_max_pending_calls: 0,
      bg_effective_max_native_tasks: 0, bg_effective_max_script_tasks: 0,
      bg_effective_max_pending_bytes: 0)
    guard jsbay_resource_global_usage(&usage) == JSBAY_OK else {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    return ResourceGlobalUsage(
      timers: usage.timers,
      tsfnHandles: usage.tsfn_handles,
      pendingCalls: usage.pending_calls,
      nativeTasks: usage.native_tasks,
      scriptTasks: usage.script_tasks,
      pendingBytes: usage.pending_bytes,
      maxTimers: usage.max_timers,
      maxTsfnHandles: usage.max_tsfn_handles,
      maxPendingCalls: usage.max_pending_calls,
      maxNativeTasks: usage.max_native_tasks,
      maxScriptTasks: usage.max_script_tasks,
      maxPendingBytes: usage.max_pending_bytes,
      fgHeadroomTimers: usage.fg_headroom_timers,
      fgHeadroomTsfnHandles: usage.fg_headroom_tsfn_handles,
      fgHeadroomPendingCalls: usage.fg_headroom_pending_calls,
      fgHeadroomNativeTasks: usage.fg_headroom_native_tasks,
      fgHeadroomScriptTasks: usage.fg_headroom_script_tasks,
      fgHeadroomPendingBytes: usage.fg_headroom_pending_bytes,
      bgEffectiveMaxTimers: usage.bg_effective_max_timers,
      bgEffectiveMaxTsfnHandles: usage.bg_effective_max_tsfn_handles,
      bgEffectiveMaxPendingCalls: usage.bg_effective_max_pending_calls,
      bgEffectiveMaxNativeTasks: usage.bg_effective_max_native_tasks,
      bgEffectiveMaxScriptTasks: usage.bg_effective_max_script_tasks,
      bgEffectiveMaxPendingBytes: usage.bg_effective_max_pending_bytes)
  }
  public struct MemoryUsage: Equatable {
    public var mallocCount: UInt64 = 0
    public var mallocSize: UInt64 = 0
    public var mallocLimit: UInt64 = 0
    public var memoryUsedCount: UInt64 = 0
    public var memoryUsedSize: UInt64 = 0
    public var atomCount: UInt64 = 0
    public var atomSize: UInt64 = 0
    public var objCount: UInt64 = 0
    public var objSize: UInt64 = 0
    public var shapeCount: UInt64 = 0
  }

  public func getMemoryUsage() throws -> MemoryUsage {
    try requireOpen()
    var raw = jsbay_memory_usage_t()
    raw.struct_size = UInt32(MemoryLayout<jsbay_memory_usage_t>.size)
    guard jsbay_engine_get_memory_usage(id, &raw) == JSBAY_OK else {
      throw JsBayError.status(JsBayStatus.instanceNotFound)
    }
    return MemoryUsage(
      mallocCount: raw.malloc_count, mallocSize: raw.malloc_size, mallocLimit: raw.malloc_limit,
      memoryUsedCount: raw.memory_used_count, memoryUsedSize: raw.memory_used_size,
      atomCount: raw.atom_count, atomSize: raw.atom_size,
      objCount: raw.obj_count, objSize: raw.obj_size, shapeCount: raw.shape_count)
  }

  @discardableResult public func runGc() throws -> Bool {
    try requireOpen()
    return jsbay_engine_run_gc(id) == JSBAY_OK
  }

  public typealias EventHandler =
    @convention(c) (
      UnsafePointer<jsbay_engine_event_t>?, UnsafeMutableRawPointer?
    ) -> Void

  @discardableResult public func setEventHandler(
    _ handler: EventHandler?, userData: UnsafeMutableRawPointer? = nil
  ) throws -> Bool {
    try requireOpen()
    return jsbay_engine_set_event_handler(id, handler, userData) == JSBAY_OK
  }

  /// Creates an `Engine` on a dedicated thread that runs its own `CFRunLoop`.
  /// The `ready` closure runs on that owner thread; keep all Engine/Value use there.
  public static func createOnBackground(ready: @escaping (Engine) -> Void) -> Thread {
    let thread = Thread {
      do {
        let engine = try Engine()
        ready(engine)
        CFRunLoopRun()
      } catch {
        // Host observes via ready not being called with a live engine; prefer setEventHandler for telemetry.
      }
    }
    thread.name = "jsbay-owner"
    thread.start()
    return thread
  }
  public func startInspector(port: UInt16 = 0) throws -> UInt16? {
    try requireOpen()
    var actual: UInt16 = 0
    return jsbay_engine_inspector_start(id, port, &actual) == JSBAY_OK ? actual : nil
  }
  public func stopInspector() throws {
    try requireOpen()
    _ = jsbay_engine_inspector_stop(id)
  }

  fileprivate func requireOwner() throws {
    guard pthread_equal(owner, pthread_self()) != 0 else { throw JsBayError.wrongThread }
  }
  fileprivate func requireOpenCrossThread() throws {
    Engine.liveLock.lock()
    let open = isOpen
    Engine.liveLock.unlock()
    guard open else { throw JsBayError.engineClosed }
  }
  fileprivate func requireOpen() throws {
    guard isOpen else { throw JsBayError.engineClosed }
    try requireOwner()
    if let loopRestoreFailure { throw JsBayError.status(loopRestoreFailure) }
    try requireOK(jsbay_engine_loop_status(id))
  }
  fileprivate func requireTurnOpen() throws {
    guard isOpen else { throw JsBayError.engineClosed }
    try requireOwner()
    if let loopRestoreFailure { throw JsBayError.status(loopRestoreFailure) }
  }
  fileprivate func requireOK(_ status: jsbay_status_t) throws {
    if status.rawValue != JSBAY_OK.rawValue { throw JsBayError.status(Int32(status.rawValue)) }
  }
  fileprivate func requireSame(_ value: Value) throws {
    guard value.engine === self else { throw JsBayError.invalidValue }
    _ = try value.usableEngine()
  }
  fileprivate func importLocal(_ scope: UInt64, _ persistent: UInt64) throws -> UInt64 {
    var local: UInt64 = 0
    try requireOK(jsbay_local_import(scope, persistent, &local))
    return local
  }
  fileprivate func retainLocal(_ scope: UInt64, _ local: UInt64) throws -> Value {
    var persistent: UInt64 = 0
    try requireOK(jsbay_local_retain(scope, local, &persistent))
    guard persistent != 0 else { throw JsBayError.status(-1) }
    return ownedValue(persistent)
  }
  fileprivate func checkTurnResult(_ scope: UInt64, _ status: jsbay_status_t, _ exception: UInt64)
    throws
  {
    if status.rawValue == JSBAY_OK.rawValue && exception == 0 { return }
    if status.rawValue == JSBAY_EXCEPTION.rawValue && exception != 0 {
      var persistent: UInt64 = 0
      try requireOK(jsbay_local_retain(scope, exception, &persistent))
      throw JsException(ownedValue(persistent))
    }
    throw JsBayError.status(Int32(status.rawValue))
  }
  fileprivate func retainLocalResult(
    _ scope: UInt64, _ status: jsbay_status_t, _ localValue: UInt64, _ exception: UInt64
  ) throws -> Value {
    try checkTurnResult(scope, status, exception)
    return try retainLocal(scope, localValue)
  }
  fileprivate func localString(_ scope: UInt64, _ local: UInt64, json: Bool) throws -> String {
    let fn:
      (
        UInt64, UInt64, UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>?,
        UnsafeMutablePointer<UInt64>?
      ) -> jsbay_status_t =
        json ? jsbay_local_to_json_into : jsbay_local_to_utf8_into
    return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { stack in
      var needed = 0
      var exception: UInt64 = 0
      let status = fn(scope, local, stack.baseAddress, stack.count, &needed, &exception)
      if status.rawValue == JSBAY_OK.rawValue && exception == 0 {
        return needed == 0
          ? ""
          : String(
            decoding: UnsafeBufferPointer(start: stack.baseAddress, count: needed), as: UTF8.self)
      }
      if status.rawValue == JSBAY_INVALID_ARGUMENT.rawValue && exception == 0
        && needed > stack.count
      {
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: needed) { heap in
          var exact = 0
          let retry = fn(scope, local, heap.baseAddress, heap.count, &exact, &exception)
          try checkTurnResult(scope, retry, exception)
          return exact == 0
            ? ""
            : String(
              decoding: UnsafeBufferPointer(start: heap.baseAddress, count: exact), as: UTF8.self)
        }
      }
      try checkTurnResult(scope, status, exception)
      return ""
    }
  }
  fileprivate func localBuffer(_ scope: UInt64, _ local: UInt64) throws -> Data {
    return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { stack in
      var needed = 0
      var exception: UInt64 = 0
      let probe = jsbay_local_copy_buffer_into(
        scope, local, stack.baseAddress, stack.count, &needed, &exception)
      if probe.rawValue == JSBAY_OK.rawValue && exception == 0 {
        return Data(bytes: stack.baseAddress!, count: needed)
      }
      if probe.rawValue == JSBAY_INVALID_ARGUMENT.rawValue && exception == 0 && needed > stack.count
      {
        guard let raw = malloc(needed) else {
          throw JsBayError.status(JsBayStatus.outOfMemory)
        }
        var exact = 0
        let fill = jsbay_local_copy_buffer_into(
          scope, local, raw.assumingMemoryBound(to: UInt8.self), needed, &exact, &exception)
        do {
          try checkTurnResult(scope, fill, exception)
        } catch {
          free(raw)
          throw error
        }
        return Data(bytesNoCopy: raw, count: exact, deallocator: .free)
      }
      try checkTurnResult(scope, probe, exception)
      return Data()
    }
  }
  fileprivate func extractLocalBytes(
    _ scope: UInt64,
    _ fn: (
      UInt64, UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>?,
      UnsafeMutablePointer<UInt64>?
    ) -> jsbay_status_t
  ) throws -> [UInt8] {
    return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { stack in
      var needed = 0
      var exception: UInt64 = 0
      var status = fn(scope, stack.baseAddress, stack.count, &needed, &exception)
      if status.rawValue == JSBAY_OK.rawValue && exception == 0 {
        return needed == 0
          ? [] : Array(UnsafeBufferPointer(start: stack.baseAddress, count: needed))
      }
      if status.rawValue == JSBAY_INVALID_ARGUMENT.rawValue && exception == 0
        && needed > stack.count
      {
        var heap = [UInt8](repeating: 0, count: needed)
        var exact = 0
        status = heap.withUnsafeMutableBufferPointer { buf in
          fn(scope, buf.baseAddress, buf.count, &exact, &exception)
        }
        try checkTurnResult(scope, status, exception)
        return exact == heap.count ? heap : Array(heap[..<exact])
      }
      try checkTurnResult(scope, status, exception)
      return []
    }
  }
  private struct TurnStateBox {
    let body: (UInt64) -> Void
  }
  fileprivate func runTurn<T>(_ body: (UInt64) throws -> T) throws -> T {
    try requireOpen()
    var result: Result<T, Error>?
    return try withoutActuallyEscaping(body) { escapingBody in
      let runner: (UInt64) -> Void = { scope in
        do {
          result = .success(try escapingBody(scope))
        } catch {
          result = .failure(error)
        }
      }
      return try withoutActuallyEscaping(runner) { escapingRunner in
        var box = TurnStateBox(body: escapingRunner)
        let rawStatus = withUnsafeMutablePointer(to: &box) { ptr in
          jsbay_engine_with_turn(
            id,
            { scope, userData in
              guard let userData else { return JSBAY_INVALID_ARGUMENT }
              userData.assumingMemoryBound(to: TurnStateBox.self).pointee.body(scope)
              return JSBAY_OK
            },
            ptr
          )
        }
        if let result {
          let value = try result.get()
          try requireOK(rawStatus)
          return value
        }
        try requireOK(rawStatus)
        throw JsBayError.status(-1)
      }
    }
  }
  fileprivate func ownedValue(_ handle: UInt64) -> Value {
    let value = Value(engine: self, handle: handle)
    callbackScopes.last?.trackOwned(value)
    return value
  }
  fileprivate func valueResult(_ status: jsbay_status_t, _ value: UInt64, _ exception: UInt64)
    throws -> Value
  {
    if status.rawValue == JSBAY_OK.rawValue, value != 0, exception == 0 {
      return ownedValue(value)
    }
    if status.rawValue == JSBAY_EXCEPTION.rawValue, value == 0, exception != 0 {
      throw JsException(ownedValue(exception))
    }
    throw JsBayError.status(Int32(status.rawValue))
  }
  fileprivate func withUTF8<T>(_ string: String, _ body: (jsbay_utf8_t) throws -> T) rethrows -> T {
    var copy = string
    return try copy.withUTF8 { bytes in
      try body(jsbay_utf8_t(data: bytes.baseAddress, len: bytes.count))
    }
  }
  fileprivate func beginCallbackScope() -> CallbackScope {
    let scope = CallbackScope()
    callbackScopes.append(scope)
    return scope
  }
  fileprivate func endCallbackScope(_ scope: CallbackScope) {
    precondition(callbackScopes.last === scope, "JsBay callback scopes must unwind in order")
    _ = callbackScopes.popLast()
    scope.close()
  }

  fileprivate final class CallbackScope {
    private var owned: [Value] = []
    private var borrowed: [Value] = []
    private var borrowedHandles: [UInt64] = []
    func trackOwned(_ value: Value) { owned.append(value) }
    func trackBorrowed(_ value: Value) { borrowed.append(value) }
    func trackBorrowedHandle(_ handle: UInt64) { borrowedHandles.append(handle) }
    func close() {
      for value in borrowed { value.invalidateBorrowed() }
      for handle in borrowedHandles { _ = jsbay_value_release(handle) }
      for value in owned { value.closeFromCallbackScope() }
      borrowedHandles.removeAll()
      borrowed.removeAll()
      owned.removeAll()
    }
  }
}

public final class PropertyKey {
  fileprivate weak var engine: Engine?
  fileprivate let engineID: jsbay_engine_t
  fileprivate var rawKey: UInt64

  public var rawHandle: UInt64 { rawKey }

  fileprivate init(engine: Engine, rawKey: UInt64) {
    self.engine = engine
    self.engineID = engine.id
    self.rawKey = rawKey
  }

  public func close() throws {
    if rawKey == 0 { return }
    guard let engine, engine.isOpen else {
      rawKey = 0
      return
    }
    try engine.requireOwner()
    try engine.requireOK(jsbay_key_release(rawKey))
    rawKey = 0
  }
}

public final class TurnScope {
  public static let undefined: UInt64 = 0xFFFA_0000_0000_0000
  public static let null: UInt64 = 0xFFFA_0000_0000_0001
  public static let falseValue: UInt64 = 0xFFF9_0000_0000_0000
  public static let trueValue: UInt64 = 0xFFF9_0000_0000_0001
  private static let intTag: UInt64 = 0xFFF8_0000_0000_0000
  private static let quietNaN: UInt64 = 0x7FF8_0000_0000_0000

  public static func bool(_ value: Bool) -> UInt64 { value ? trueValue : falseValue }
  public static func int32(_ value: Int32) -> UInt64 {
    intTag | UInt64(UInt32(bitPattern: value))
  }
  public static func number(_ value: Double) -> UInt64 {
    if value.isNaN { return quietNaN }
    if value.bitPattern == 0 { return intTag }
    if value != 0, let exact = Int32(exactly: value), Double(exact) == value { return int32(exact) }
    return value.bitPattern
  }
  public static func asNumber(_ value: UInt64) -> Double? {
    if (value &- 1) < (intTag &- 1) {
      let expMask: UInt64 = 0x7FF0_0000_0000_0000
      let mantMask: UInt64 = 0x000F_FFFF_FFFF_FFFF
      if (value & expMask) == expMask && (value & mantMask) != 0 && value != quietNaN { return nil }
      return Double(bitPattern: value)
    }
    if (value & 0xFFFF_FFFF_0000_0000) == intTag {
      return Double(Int32(bitPattern: UInt32(truncatingIfNeeded: value)))
    }
    return nil
  }

  public unowned let engine: Engine
  private unowned(unsafe) var activeEngine: Engine?
  private let engineID: jsbay_engine_t
  private let owner: pthread_t
  private var scope: UInt64

  fileprivate init(engine: Engine, scope: UInt64) {
    self.engine = engine
    self.activeEngine = engine
    self.engineID = engine.id
    self.owner = engine.owner
    self.scope = scope
  }

  fileprivate func invalidate() {
    scope = 0
    activeEngine = nil
  }

  @inline(__always)
  private func requireActiveScope() throws -> UInt64 {
    guard scope != 0, let eng = activeEngine else {
      throw JsBayError.status(JsBayStatus.staleValue)
    }
    guard eng.isOpen else { throw JsBayError.engineClosed }
    guard pthread_equal(owner, pthread_self()) != 0 else { throw JsBayError.wrongThread }
    if let loopRestoreFailure = eng.loopRestoreFailure {
      throw JsBayError.status(loopRestoreFailure)
    }
    return scope
  }

  @inline(__always)
  private func requireOK(_ status: jsbay_status_t) throws {
    if status.rawValue != JSBAY_OK.rawValue {
      throw JsBayError.status(Int32(status.rawValue))
    }
  }

  @inline(never)
  private func checkResultSlow(_ active: UInt64, _ status: jsbay_status_t, _ exception: UInt64)
    throws
  {
    guard let eng = activeEngine else {
      throw JsBayError.status(Int32(status.rawValue))
    }
    try eng.checkTurnResult(active, status, exception)
  }

  @inline(__always)
  private func checkResult(_ active: UInt64, _ status: jsbay_status_t, _ exception: UInt64) throws {
    if status.rawValue == JSBAY_OK.rawValue && exception == 0 { return }
    try checkResultSlow(active, status, exception)
  }

  private func requireActive() throws -> UInt64 {
    return try requireActiveScope()
  }

  public func mark() throws -> UInt64 {
    let active = try requireActiveScope()
    var out: UInt64 = 0
    try requireOK(jsbay_scope_mark(active, &out))
    return out
  }

  public func rewind(_ mark: UInt64) throws {
    let active = try requireActiveScope()
    try requireOK(jsbay_scope_rewind(active, mark))
  }

  public func escape(_ value: UInt64) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    try engine.requireOK(jsbay_scope_escape(active, value, &out))
    return out
  }

  public func importValue(_ value: Value) throws -> UInt64 {
    let active = try requireActive()
    try engine.requireSame(value)
    return try engine.importLocal(active, value.handle)
  }

  public func retain(_ value: UInt64) throws -> Value {
    let active = try requireActive()
    return try engine.retainLocal(active, value)
  }

  public func global() throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    try engine.requireOK(jsbay_local_global(active, &out))
    return out
  }

  public func evaluate(_ source: String, filename: String = "eval.js") throws -> UInt64 {
    let active = try requireActive()
    return try engine.withUTF8(source) { src in
      try engine.withUTF8(filename) { file in
        var out: UInt64 = 0
        var exception: UInt64 = 0
        let status = jsbay_local_evaluate(active, src, file, nil, &out, &exception)
        try engine.checkTurnResult(active, status, exception)
        return out
      }
    }
  }

  public func newObject() throws -> UInt64 {
    let active = try requireActiveScope()
    var out: UInt64 = 0
    try requireOK(jsbay_local_new_object(active, &out))
    return out
  }

  public func newArray() throws -> UInt64 {
    let active = try requireActiveScope()
    var out: UInt64 = 0
    try requireOK(jsbay_local_new_array(active, &out))
    return out
  }

  public func newString(_ text: String) throws -> UInt64 {
    let active = try requireActive()
    return try engine.withUTF8(text) { utf8 in
      var out: UInt64 = 0
      try engine.requireOK(jsbay_local_new_string(active, utf8, &out))
      return out
    }
  }

  public func newError(_ message: String) throws -> UInt64 {
    let active = try requireActive()
    return try engine.withUTF8(message) { utf8 in
      var out: UInt64 = 0
      try engine.requireOK(jsbay_local_new_error(active, utf8, &out))
      return out
    }
  }

  public func newJson(_ text: String) throws -> UInt64 {
    let active = try requireActive()
    return try engine.withUTF8(text) { utf8 in
      var out: UInt64 = 0
      var exception: UInt64 = 0
      let status = jsbay_local_new_json(active, utf8, &out, &exception)
      try engine.checkTurnResult(active, status, exception)
      return out
    }
  }

  public func newArrayBuffer(_ data: Data) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    let status = data.withUnsafeBytes { bytes in
      jsbay_local_new_array_buffer(
        active, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &out)
    }
    try engine.requireOK(status)
    return out
  }

  public func kind(_ value: UInt64) throws -> ValueKind {
    let active = try requireActive()
    var raw = JSBAY_VALUE_UNDEFINED
    try engine.requireOK(jsbay_local_type(active, value, &raw))
    return try Value.mapKind(raw)
  }

  public func toBool(_ value: UInt64) throws -> Bool {
    let active = try requireActive()
    var out = false
    try engine.requireOK(jsbay_local_to_bool(active, value, &out))
    return out
  }

  public func toNumber(_ value: UInt64) throws -> Double {
    let active = try requireActiveScope()
    var out = 0.0
    try requireOK(jsbay_local_to_number(active, value, &out))
    return out
  }

  public func toString(_ value: UInt64) throws -> String {
    let active = try requireActive()
    return try engine.localString(active, value, json: false)
  }

  public func toJson(_ value: UInt64) throws -> String {
    let active = try requireActive()
    return try engine.localString(active, value, json: true)
  }

  public func copyBuffer(_ value: UInt64) throws -> Data {
    let active = try requireActive()
    return try engine.localBuffer(active, value)
  }

  private final class BufferBorrowBox {
    let body: (UnsafeBufferPointer<UInt8>) throws -> Void
    var error: Error?
    init(_ body: @escaping (UnsafeBufferPointer<UInt8>) throws -> Void) { self.body = body }
  }

  public func withBufferBytes(
    _ value: UInt64, _ body: (UnsafeBufferPointer<UInt8>) throws -> Void
  ) throws {
    let active = try requireActive()
    try withoutActuallyEscaping(body) { escapingBody in
      let box = BufferBorrowBox(escapingBody)
      var exception: UInt64 = 0
      let status = withExtendedLifetime(box) {
        let ptr = Unmanaged.passUnretained(box).toOpaque()
        return jsbay_local_with_buffer_bytes(
          active, value,
          { bytes, len, userData in
            guard let userData else { return JSBAY_INVALID_ARGUMENT }
            let box = Unmanaged<BufferBorrowBox>.fromOpaque(userData).takeUnretainedValue()
            do {
              try box.body(UnsafeBufferPointer(start: bytes, count: len))
              return JSBAY_OK
            } catch {
              box.error = error
              return JSBAY_INVALID_ARGUMENT
            }
          },
          ptr, &exception)
      }
      if let err = box.error { throw err }
      try engine.checkTurnResult(active, status, exception)
    }
  }

  public func get(_ object: UInt64, key: String) throws -> UInt64 {
    let active = try requireActive()
    return try engine.withUTF8(key) { utf8 in
      var out: UInt64 = 0
      var exception: UInt64 = 0
      let status = jsbay_local_get(active, object, utf8, &out, &exception)
      try engine.checkTurnResult(active, status, exception)
      return out
    }
  }

  public func get(_ object: UInt64, key: PropertyKey) throws -> UInt64 {
    let active = try requireActiveScope()
    guard key.rawKey != 0, key.engineID == engineID else {
      throw JsBayError.status(JsBayStatus.staleValue)
    }
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_get_key(active, object, key.rawKey, &out, &exception)
    try checkResult(active, status, exception)
    return out
  }

  public func get(_ object: UInt64, index: UInt32) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_get_index(active, object, index, &out, &exception)
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func set(_ object: UInt64, key: String, to value: UInt64) throws {
    let active = try requireActive()
    try engine.withUTF8(key) { utf8 in
      var exception: UInt64 = 0
      let status = jsbay_local_set(active, object, utf8, value, &exception)
      try engine.checkTurnResult(active, status, exception)
    }
  }

  public func set(_ object: UInt64, key: PropertyKey, to value: UInt64) throws {
    let active = try requireActiveScope()
    guard key.rawKey != 0, key.engineID == engineID else {
      throw JsBayError.status(JsBayStatus.staleValue)
    }
    var exception: UInt64 = 0
    let status = jsbay_local_set_key(active, object, key.rawKey, value, &exception)
    try checkResult(active, status, exception)
  }

  public func set(_ object: UInt64, index: UInt32, to value: UInt64) throws {
    let active = try requireActive()
    var exception: UInt64 = 0
    let status = jsbay_local_set_index(active, object, index, value, &exception)
    try engine.checkTurnResult(active, status, exception)
  }

  public func has(_ object: UInt64, key: String) throws -> Bool {
    let active = try requireActive()
    return try engine.withUTF8(key) { utf8 in
      var found = false
      var exception: UInt64 = 0
      let status = jsbay_local_has(active, object, utf8, &found, &exception)
      try engine.checkTurnResult(active, status, exception)
      return found
    }
  }

  public func has(_ object: UInt64, key: PropertyKey) throws -> Bool {
    let active = try requireActiveScope()
    guard key.rawKey != 0, key.engineID == engineID else {
      throw JsBayError.status(JsBayStatus.staleValue)
    }
    var found = false
    var exception: UInt64 = 0
    let status = jsbay_local_has_key(active, object, key.rawKey, &found, &exception)
    try checkResult(active, status, exception)
    return found
  }

  public func delete(_ object: UInt64, key: String) throws -> Bool {
    let active = try requireActive()
    return try engine.withUTF8(key) { utf8 in
      var deleted = false
      var exception: UInt64 = 0
      let status = jsbay_local_delete(active, object, utf8, &deleted, &exception)
      try engine.checkTurnResult(active, status, exception)
      return deleted
    }
  }

  public func delete(_ object: UInt64, key: PropertyKey) throws -> Bool {
    let active = try requireActiveScope()
    guard key.rawKey != 0, key.engineID == engineID else {
      throw JsBayError.status(JsBayStatus.staleValue)
    }
    var deleted = false
    var exception: UInt64 = 0
    let status = jsbay_local_delete_key(active, object, key.rawKey, &deleted, &exception)
    try checkResult(active, status, exception)
    return deleted
  }

  public func keys(_ object: UInt64) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_keys(active, object, &out, &exception)
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func instanceOf(_ value: UInt64, constructor: UInt64) throws -> Bool {
    let active = try requireActive()
    var matched = false
    var exception: UInt64 = 0
    let status = jsbay_local_instance_of(active, value, constructor, &matched, &exception)
    try engine.checkTurnResult(active, status, exception)
    return matched
  }

  public func call(_ function: UInt64, this thisValue: UInt64 = TurnScope.undefined) throws
    -> UInt64
  {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_call_0(active, function, thisValue, &out, &exception)
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func call(
    _ function: UInt64, this thisValue: UInt64 = TurnScope.undefined, _ a0: UInt64
  ) throws -> UInt64 {
    let active = try requireActiveScope()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_call_1(active, function, thisValue, a0, &out, &exception)
    try checkResult(active, status, exception)
    return out
  }

  public func call(
    _ function: UInt64, this thisValue: UInt64 = TurnScope.undefined, _ a0: UInt64, _ a1: UInt64
  ) throws -> UInt64 {
    let active = try requireActiveScope()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_call_2(active, function, thisValue, a0, a1, &out, &exception)
    try checkResult(active, status, exception)
    return out
  }

  public func call(
    _ function: UInt64, this thisValue: UInt64 = TurnScope.undefined, arguments: [UInt64]
  ) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = arguments.withUnsafeBufferPointer {
      jsbay_local_call(active, function, thisValue, $0.baseAddress, $0.count, &out, &exception)
    }
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func callWithDefaultThis(_ function: UInt64) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = jsbay_local_call_with_flags(
      active, function, TurnScope.undefined, nil, 0, UInt32(JSBAY_CALL_FLAG_SLOPPY_THIS), &out,
      &exception)
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func callWithDefaultThis(_ function: UInt64, _ a0: UInt64) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    var args = (a0)
    let status = withUnsafePointer(to: &args) { ptr in
      jsbay_local_call_with_flags(
        active, function, TurnScope.undefined, ptr, 1, UInt32(JSBAY_CALL_FLAG_SLOPPY_THIS), &out,
        &exception)
    }
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func callWithDefaultThis(_ function: UInt64, arguments: [UInt64]) throws -> UInt64 {
    let active = try requireActive()
    var out: UInt64 = 0
    var exception: UInt64 = 0
    let status = arguments.withUnsafeBufferPointer {
      jsbay_local_call_with_flags(
        active, function, TurnScope.undefined, $0.baseAddress, $0.count,
        UInt32(JSBAY_CALL_FLAG_SLOPPY_THIS), &out, &exception)
    }
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  @inline(__always)
  private func withRawKeys<T>(
    _ keys: [PropertyKey], _ body: (UnsafePointer<UInt64>?) throws -> T
  ) throws -> T {
    let count = keys.count
    let expectedEngineID = engineID
    if count == 0 {
      return try body(nil)
    }
    if count <= 16 {
      var stack:
        (
          UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
          UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
        ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
      return try withUnsafeMutablePointer(to: &stack) { tuplePtr in
        let rawKeys = UnsafeMutableRawPointer(tuplePtr).assumingMemoryBound(to: UInt64.self)
        try keys.withUnsafeBufferPointer { kp in
          if let base = kp.baseAddress {
            for i in 0..<count {
              let key = base[i]
              guard key.engineID == expectedEngineID, key.rawKey != 0 else {
                throw JsBayError.status(JsBayStatus.staleValue)
              }
              rawKeys[i] = key.rawKey
            }
          } else {
            for i in 0..<count {
              let key = keys[i]
              guard key.engineID == expectedEngineID, key.rawKey != 0 else {
                throw JsBayError.status(JsBayStatus.staleValue)
              }
              rawKeys[i] = key.rawKey
            }
          }
        }
        return try body(rawKeys)
      }
    }
    return try withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count) { rawKeys in
      try keys.withUnsafeBufferPointer { kp in
        if let base = kp.baseAddress {
          for i in 0..<count {
            let key = base[i]
            guard key.engineID == expectedEngineID, key.rawKey != 0 else {
              throw JsBayError.status(JsBayStatus.staleValue)
            }
            rawKeys[i] = key.rawKey
          }
        } else {
          for i in 0..<count {
            let key = keys[i]
            guard key.engineID == expectedEngineID, key.rawKey != 0 else {
              throw JsBayError.status(JsBayStatus.staleValue)
            }
            rawKeys[i] = key.rawKey
          }
        }
      }
      return try body(rawKeys.baseAddress)
    }
  }

  public func recordCall(
    _ function: UInt64, this thisValue: UInt64 = TurnScope.undefined, keys: [PropertyKey],
    values: [Double], sloppyThis: Bool = false
  ) throws -> Double {
    guard keys.count == values.count else {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    let active = try requireActiveScope()
    return try withRawKeys(keys) { rawKeys in
      var out = 0.0
      var exception: UInt64 = 0
      let flags = sloppyThis ? UInt32(JSBAY_CALL_FLAG_SLOPPY_THIS) : 0
      let status = values.withUnsafeBufferPointer { vp in
        jsbay_local_record_call_f64(
          active, function, thisValue, rawKeys, vp.baseAddress, keys.count, flags,
          &out, &exception)
      }
      try checkResult(active, status, exception)
      return out
    }
  }

  public func callMany(
    _ function: UInt64, this thisValue: UInt64 = TurnScope.undefined, args: [Double],
    argcPerCall: Int, sloppyThis: Bool = false
  ) throws -> Double {
    guard argcPerCall >= 0 else {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    let callCount = argcPerCall == 0 ? 0 : args.count / argcPerCall
    let active = try requireActive()
    var out = 0.0
    var exception: UInt64 = 0
    let flags = sloppyThis ? UInt32(JSBAY_CALL_FLAG_SLOPPY_THIS) : 0
    let status = args.withUnsafeBufferPointer { ap in
      jsbay_local_call_many_f64(
        active, function, thisValue, ap.baseAddress, callCount, argcPerCall, flags, &out, nil,
        &exception)
    }
    try engine.checkTurnResult(active, status, exception)
    return out
  }

  public func recordCallMany(
    _ function: UInt64, this thisValue: UInt64 = TurnScope.undefined, keys: [PropertyKey],
    values: [Double], runCount: Int, f64Stride: Int, sloppyThis: Bool = false
  ) throws -> Double {
    guard runCount >= 0, f64Stride >= keys.count else {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    if runCount > 0, f64Stride > 0, values.count / f64Stride < runCount {
      throw JsBayError.status(JsBayStatus.invalidArgument)
    }
    let active = try requireActiveScope()
    return try withRawKeys(keys) { rawKeys in
      var out = 0.0
      var exception: UInt64 = 0
      let flags = sloppyThis ? UInt32(JSBAY_CALL_FLAG_SLOPPY_THIS) : 0
      let status = values.withUnsafeBufferPointer { vp in
        jsbay_local_record_call_many_f64(
          active, function, thisValue, rawKeys, keys.count, vp.baseAddress, runCount,
          f64Stride, flags, &out, nil, &exception)
      }
      try checkResult(active, status, exception)
      return out
    }
  }
}

private func jsbaySwiftCallback(
  _ scopeRaw: UInt64, _ userData: UnsafeMutableRawPointer?, _ thisLocal: UInt64, _ argc: Int,
  _ args: UnsafePointer<UInt64>?, _ outValue: UnsafeMutablePointer<UInt64>?,
  _ outException: UnsafeMutablePointer<UInt64>?
) -> jsbay_status_t {
  guard let userData, let outValue, let outException else { return JSBAY_INVALID_ARGUMENT }
  let retained = Unmanaged<Engine.Binding>.fromOpaque(userData).retain()
  defer { retained.release() }
  let binding = retained.takeUnretainedValue()
  outValue.pointee = 0
  outException.pointee = 0
  guard let engine = binding.engine, engine.isOpen else {
    return JSBAY_INSTANCE_NOT_FOUND
  }
  let callbackScope = engine.beginCallbackScope()
  defer { engine.endCallbackScope(callbackScope) }
  var thisHandle: UInt64 = 0
  let thisStatus = jsbay_local_retain(scopeRaw, thisLocal, &thisHandle)
  guard thisStatus.rawValue == JSBAY_OK.rawValue else { return thisStatus }
  callbackScope.trackBorrowedHandle(thisHandle)
  let thisValue = Value(engine: engine, handle: thisHandle, ownership: .borrowed)
  callbackScope.trackBorrowed(thisValue)
  var values: [Value] = []
  values.reserveCapacity(argc)
  if let args {
    for index in 0..<argc {
      var argHandle: UInt64 = 0
      let argStatus = jsbay_local_retain(scopeRaw, args[index], &argHandle)
      guard argStatus.rawValue == JSBAY_OK.rawValue else { return argStatus }
      callbackScope.trackBorrowedHandle(argHandle)
      let value = Value(engine: engine, handle: argHandle, ownership: .borrowed)
      callbackScope.trackBorrowed(value)
      values.append(value)
    }
  }
  do {
    let result = try binding.callback(thisValue, values)
    try engine.requireSame(result)
    let importStatus = jsbay_local_import(scopeRaw, result.handle, outValue)
    return importStatus
  } catch let error as JsException {
    do {
      try engine.requireSame(error.value)
      let importStatus = jsbay_local_import(scopeRaw, error.value.handle, outException)
      return importStatus.rawValue == JSBAY_OK.rawValue ? JSBAY_EXCEPTION : importStatus
    } catch { return JSBAY_STALE_VALUE }
  } catch {
    let desc = String(describing: error)
    let status = engine.withUTF8(desc) { utf8 in
      jsbay_local_new_error(scopeRaw, utf8, outException)
    }
    return status.rawValue == JSBAY_OK.rawValue ? JSBAY_EXCEPTION : JSBAY_OUT_OF_MEMORY
  }
}

private func jsbaySwiftFinalize(_ userData: UnsafeMutableRawPointer?) {
  guard let userData else { return }
  Unmanaged<Engine.Binding>.fromOpaque(userData).release()
}

private func jsbaySwiftLocalCallback(
  _ scopeRaw: UInt64, _ userData: UnsafeMutableRawPointer?, _ thisLocal: UInt64, _ argc: Int,
  _ args: UnsafePointer<UInt64>?, _ outValue: UnsafeMutablePointer<UInt64>?,
  _ outException: UnsafeMutablePointer<UInt64>?
) -> jsbay_status_t {
  guard let userData, let outValue, let outException else { return JSBAY_INVALID_ARGUMENT }
  let retained = Unmanaged<Engine.LocalBinding>.fromOpaque(userData).retain()
  defer { retained.release() }
  let binding = retained.takeUnretainedValue()
  outValue.pointee = 0
  outException.pointee = 0
  guard let engine = binding.engine, engine.isOpen else {
    return JSBAY_INSTANCE_NOT_FOUND
  }
  let turn = engine.borrowTurnScope(scopeRaw)
  defer { engine.returnTurnScope(turn) }
  do {
    let argBuffer = UnsafeBufferPointer(start: args, count: argc)
    outValue.pointee = try binding.callback(turn, thisLocal, argBuffer)
    return JSBAY_OK
  } catch let error as JsException {
    do {
      try engine.requireSame(error.value)
      let importStatus = jsbay_local_import(scopeRaw, error.value.handle, outException)
      return importStatus.rawValue == JSBAY_OK.rawValue ? JSBAY_EXCEPTION : importStatus
    } catch { return JSBAY_STALE_VALUE }
  } catch {
    let desc = String(describing: error)
    let status = engine.withUTF8(desc) { utf8 in
      jsbay_local_new_error(scopeRaw, utf8, outException)
    }
    return status.rawValue == JSBAY_OK.rawValue ? JSBAY_EXCEPTION : JSBAY_OUT_OF_MEMORY
  }
}

private func jsbaySwiftLocalFinalize(_ userData: UnsafeMutableRawPointer?) {
  guard let userData else { return }
  Unmanaged<Engine.LocalBinding>.fromOpaque(userData).release()
}

private func jsbaySwiftNumberCallback(
  _ userData: UnsafeMutableRawPointer?, _ argc: Int, _ args: UnsafePointer<Double>?,
  _ outValue: UnsafeMutablePointer<Double>?
) -> jsbay_status_t {
  guard let userData, let outValue else { return JSBAY_INVALID_ARGUMENT }
  let binding = Unmanaged<Engine.NumberBinding>.fromOpaque(userData).takeUnretainedValue()
  do {
    outValue.pointee = try binding.callback(UnsafeBufferPointer(start: args, count: argc))
    return JSBAY_OK
  } catch {
    return JSBAY_INVALID_ARGUMENT
  }
}

private func jsbaySwiftNumberFinalize(_ userData: UnsafeMutableRawPointer?) {
  guard let userData else { return }
  Unmanaged<Engine.NumberBinding>.fromOpaque(userData).release()
}

private func jsbaySwiftSyncStart(
  _ engineHandle: jsbay_engine_t, _ userData: UnsafeMutableRawPointer?, _ requestID: UInt64,
  _ thisHandle: UInt64, _ argc: Int, _ args: UnsafePointer<UInt64>?
) {
  guard let userData else { return }
  let retained = Unmanaged<Engine.SyncBinding>.fromOpaque(userData).retain()
  defer { retained.release() }
  guard let engine = Engine.lookup(engineHandle), engine.isOpen else { return }
  let scope = engine.beginCallbackScope()
  defer { engine.endCallbackScope(scope) }
  let thisValue = Value(engine: engine, handle: thisHandle, ownership: .borrowed)
  scope.trackBorrowed(thisValue)
  let values: [Value] =
    args.map { pointer in
      (0..<argc).map { index in
        let value = Value(engine: engine, handle: pointer[index], ownership: .borrowed)
        scope.trackBorrowed(value)
        return value
      }
    } ?? []
  retained.takeUnretainedValue().starter(thisValue, values, SyncCompletion(requestID))
}

private func jsbaySwiftSyncFinalize(_ userData: UnsafeMutableRawPointer?) {
  guard let userData else { return }
  Unmanaged<Engine.SyncBinding>.fromOpaque(userData).release()
}

private func jsbaySwiftSubmissionComplete(
  _ engineHandle: jsbay_engine_t, _ status: jsbay_submission_status_t,
  _ errorData: UnsafePointer<UInt8>?, _ errorLength: Int, _ userData: UnsafeMutableRawPointer?
) {
  _ = engineHandle
  guard let userData else { return }
  let binding = Unmanaged<Engine.SubmissionBinding>.fromOpaque(userData).takeRetainedValue()
  guard let outcome = SubmissionStatus(rawValue: Int32(status.rawValue)) else { return }
  let bytes = errorData.map { Array(UnsafeBufferPointer(start: $0, count: errorLength)) } ?? []
  binding.completion(SubmissionResult(status: outcome, errorData: bytes))
}

private func jsbaySwiftLoopSchedule(
  _ userData: UnsafeMutableRawPointer?, _ delay: UInt64,
  _ task: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _ taskData: UnsafeMutableRawPointer?
) -> Bool {
  guard let userData, let task else { return false }
  return Unmanaged<Engine.LoopBinding>.fromOpaque(userData).takeUnretainedValue().schedule(
    delay, task, taskData)
}

private func jsbaySwiftLoopCancel(_ userData: UnsafeMutableRawPointer?) {
  guard let userData else { return }
  Unmanaged<Engine.LoopBinding>.fromOpaque(userData).takeUnretainedValue().cancel()
}

extension Engine {
  fileprivate static var live: [jsbay_engine_t: WeakBox] = [:]
  fileprivate static let liveLock = NSLock()
  fileprivate final class WeakBox {
    weak var value: Engine?
    init(_ value: Engine) { self.value = value }
  }
  fileprivate static func lookup(_ id: jsbay_engine_t) -> Engine? {
    liveLock.lock()
    defer { liveLock.unlock() }
    return live[id]?.value
  }
  fileprivate static func isCurrentMainRunLoop() -> Bool {
    CFEqual(CFRunLoopGetCurrent(), CFRunLoopGetMain())
  }
  fileprivate static func isMainThread() -> Bool {
    pthread_main_np() != 0
  }
}
