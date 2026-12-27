/** Public ArkTS surface of the Harmony HAR. */
export declare enum ValueKind {
  Undefined,
  Null,
  Bool,
  Number,
  String,
  Object,
  Array,
  Function,
  Symbol,
  BigInt,
}

export declare enum JsBayStatus {
  Ok = 0,
  Exception = 1,
  InvalidArgument = 2,
  WrongThread = 3,
  InstanceNotFound = 4,
  StaleValue = 5,
  OutOfMemory = 6,
  Unsupported = 7,
  LoopFailed = 8,
}

export declare class JsBayStatusError extends Error {
  constructor(status: JsBayStatus, code?: string);
  readonly status: JsBayStatus;
  readonly code: string;
}

export type BinarySource = ArrayBuffer | DataView | Int8Array | Uint8Array | Uint8ClampedArray | Int16Array | Uint16Array | Int32Array | Uint32Array | Float32Array | Float64Array | BigInt64Array | BigUint64Array;

export declare class Value {
  private constructor();
  close(): void;
  retain(): Value;
  type(): ValueKind;
  toBool(): boolean;
  toNumber(): number;
  toUtf8(): ArrayBuffer;
  string(): string;
  toJson(): ArrayBuffer;
  jsonString(): string;
  copyBuffer(): ArrayBuffer;
  cacheHit(): boolean;
  get(key: string): Value;
  set(key: string, value: Value): void;
  call(thisValue: Value, args?: Value[]): Value;
  construct(args?: Value[]): Value;
  has(key: string): boolean;
  delete(key: string): boolean;
  keys(): Value;
  instanceOf(constructorValue: Value): boolean;
}

export type HostCallback = (thisValue: Value, args: Value[]) => Value;
export type TurnSlot = number;
export type PropertyKey = number;
export type LocalHostCallback = (scope: TurnScope, thisSlot: TurnSlot, ...args: TurnSlot[]) => TurnSlot | boolean | void;
export type SyncStarter = (requestId: bigint, thisValue: Value, args: Value[]) => void;

export declare interface TurnScope {
  readonly undefined: TurnSlot;
  readonly null: TurnSlot;
  readonly trueValue: TurnSlot;
  readonly falseValue: TurnSlot;
  global(): TurnSlot;
  newObject(): TurnSlot;
  newArray(): TurnSlot;
  number(value: number): TurnSlot;
  int32(value: number): TurnSlot;
  bool(value: boolean): TurnSlot;
  string(value: string): TurnSlot;
  newJson(json: string): TurnSlot;
  newArrayBuffer(value: BinarySource): TurnSlot;
  get(object: TurnSlot, name: string): TurnSlot;
  set(object: TurnSlot, name: string, value: TurnSlot): void;
  getKey(object: TurnSlot, key: PropertyKey): TurnSlot;
  setKey(object: TurnSlot, key: PropertyKey, value: TurnSlot): void;
  setKeyNumber(object: TurnSlot, key: PropertyKey, value: number): void;
  setKeyBool(object: TurnSlot, key: PropertyKey, value: boolean): void;
  setKeyString(object: TurnSlot, key: PropertyKey, value: string): void;
  getIndex(object: TurnSlot, index: number): TurnSlot;
  setIndex(object: TurnSlot, index: number, value: TurnSlot): void;
  call0(fn: TurnSlot, thisSlot?: TurnSlot): TurnSlot;
  call1(fn: TurnSlot, thisSlot: TurnSlot, arg0: TurnSlot): TurnSlot;
  call2(fn: TurnSlot, thisSlot: TurnSlot, arg0: TurnSlot, arg1: TurnSlot): TurnSlot;
  call(fn: TurnSlot, thisSlot?: TurnSlot, ...args: TurnSlot[]): TurnSlot;
  callWithDefaultThis(fn: TurnSlot, ...args: TurnSlot[]): TurnSlot;
  recordCallNumber(fn: TurnSlot, thisSlot: TurnSlot, keys: PropertyKey[], values: Float64Array | number[], sloppyThis?: boolean): number;
  recordCallManyNumber(fn: TurnSlot, thisSlot: TurnSlot, keys: PropertyKey[], values: Float64Array | number[], runCount: number, f64Stride: number, sloppyThis?: boolean): number;
  callManyNumber(fn: TurnSlot, thisSlot: TurnSlot, args: Float64Array | number[], argcPerCall: number, sloppyThis?: boolean): number;
  callKey(object: TurnSlot, key: PropertyKey, ...args: TurnSlot[]): TurnSlot;
  evaluate(source: string, filename?: string): TurnSlot;
  toNumber(slot: TurnSlot): number;
  toBool(slot: TurnSlot): boolean;
  toString(slot: TurnSlot): string;
  toJson(slot: TurnSlot): string;
  copyBuffer(slot: TurnSlot): ArrayBuffer;
  mark(): number;
  rewind(mark: number): void;
  retainValue(slot: TurnSlot): Value;
  importValue(value: Value): TurnSlot;
}

export declare interface JsExceptionDetails {
  readonly message: string;
  readonly stackTraceString: string | null;
  readonly fileName: string | null;
  readonly lineNumber: number | null;
  readonly columnNumber: number | null;
}

export declare class JsException extends Error {
  constructor(value: Value);
  readonly value: Value;
  details(): JsExceptionDetails;
  detailsAndClose(): JsExceptionDetails;
  describeDetailedAndClose(): string;
  describeAndClose(): string;
}

export declare interface ResourceLimits {
  maxTimers: number;
  maxTsfnHandles: number;
  maxPendingCalls: number;
  maxPendingBytes: number;
  maxPendingTasks: number;
}

export declare interface InstanceSnapshot {
  engine: bigint;
  ownerThreadId: bigint;
  loopMode: number;
  flags: number;
  admissionClass: number;
  timersReserved: bigint;
  timersRegistered: bigint;
  scriptTasksQueued: bigint;
  nativeTasksQueued: bigint;
  pendingBytes: bigint;
  maxTimers: bigint;
  maxPendingTasks: bigint;
  maxPendingBytes: bigint;
}

export declare interface ResourceUsage {
  timers: bigint;
  tsfnHandles: bigint;
  pendingCalls: bigint;
  nativeTasks: bigint;
  scriptTasks: bigint;
  pendingBytes: bigint;
  maxTimers: bigint;
  maxTsfnHandles: bigint;
  maxPendingCalls: bigint;
  maxPendingBytes: bigint;
  maxPendingTasks: bigint;
}

export declare interface ResourceGlobalUsage {
  timers: bigint;
  tsfnHandles: bigint;
  pendingCalls: bigint;
  nativeTasks: bigint;
  scriptTasks: bigint;
  pendingBytes: bigint;
  maxTimers: bigint;
  maxTsfnHandles: bigint;
  maxPendingCalls: bigint;
  maxNativeTasks: bigint;
  maxScriptTasks: bigint;
  maxPendingBytes: bigint;
  fgHeadroomTimers: bigint;
  fgHeadroomTsfnHandles: bigint;
  fgHeadroomPendingCalls: bigint;
  fgHeadroomNativeTasks: bigint;
  fgHeadroomScriptTasks: bigint;
  fgHeadroomPendingBytes: bigint;
  bgEffectiveMaxTimers: bigint;
  bgEffectiveMaxTsfnHandles: bigint;
  bgEffectiveMaxPendingCalls: bigint;
  bgEffectiveMaxNativeTasks: bigint;
  bgEffectiveMaxScriptTasks: bigint;
  bgEffectiveMaxPendingBytes: bigint;
}

export declare interface MemoryUsage {
  mallocCount: bigint;
  mallocSize: bigint;
  mallocLimit: bigint;
  memoryUsedCount: bigint;
  memoryUsedSize: bigint;
  atomCount: bigint;
  atomSize: bigint;
  objCount: bigint;
  objSize: bigint;
  shapeCount: bigint;
}

export declare interface ValueUsage { live: bigint; peak: bigint; abandoned: bigint; }
export declare interface ShutdownStatus { phase: number; remainingMs: bigint; }
export declare interface EngineCapabilities {
  backend: string;
  flags: number;
  sourceDebugger: boolean;
  memoryLimit: boolean;
  bytecode: boolean;
  bytecodeCache: boolean;
  executionLimit: boolean;
}
export declare interface QueueOutcome { status: number; error: string; }
export type QueueCallback = (outcome: QueueOutcome) => void;

export declare class Engine {
  private constructor();
  readonly id: bigint;
  static create(limits?: ResourceLimits): Engine;
  static createSynchronous(): Engine;
  static globalResourceUsage(): ResourceGlobalUsage;
  static capabilities(): EngineCapabilities;
  evaluate(source: string | BinarySource, filename: string, cacheDir?: string, cacheVersion?: string): Value;
  postScript(source: string | BinarySource, filename: string, callback?: QueueCallback): boolean;
  postFence(callback?: QueueCallback, sealShutdown?: boolean): boolean;
  global(): Value;
  newString(value: string): Value;
  newNumber(value: number): Value;
  newBool(value: boolean): Value;
  undefined(): Value;
  null(): Value;
  newJson(value: string): Value;
  newError(message: string): Value;
  newObject(): Value;
  newArray(): Value;
  newArrayBuffer(value: BinarySource): Value;
  bind(name: string, callback: HostCallback): Value;
  withTurn<T>(callback: (scope: TurnScope) => T): T;
  createKey(name: string): PropertyKey;
  releaseKey(key: PropertyKey): void;
  bindLocal(name: string, callback: LocalHostCallback): Value;
  bindSync(name: string, timeoutMs: bigint, starter: SyncStarter): Value;
  static completeSyncString(requestId: bigint, value: string): JsBayStatus;
  static completeSyncBytes(requestId: bigint, value: BinarySource): JsBayStatus;
  static rejectSync(requestId: bigint, message: string): JsBayStatus;
  static completeSync(requestId: bigint, outcome: JsBayStatus.Ok | JsBayStatus.Exception, kind: number, data: string | BinarySource): JsBayStatus;
  runLoop(): void;
  stopLoop(): boolean;
  suspendLoop(): boolean;
  resumeLoop(): boolean;
  isSuspended(): boolean;
  setAdmissionClass(cls: number): boolean;
  getAdmissionClass(): number;
  snapshot(): InstanceSnapshot | null;
  static listEngines(): bigint[];
  static snapshot(engine: bigint): InstanceSnapshot | null;
  static cancel(engine: bigint): boolean;
  static beginShutdown(engine: bigint, graceMs: bigint): boolean;
  static shutdownStatus(engine: bigint): ShutdownStatus | null;
  requestInterrupt(): boolean;
  clearInterrupt(): boolean;
  setExecutionTimeLimit(milliseconds: number | bigint): boolean;
  setExecutionBudget(milliseconds: number | bigint): boolean;
  getValueUsage(): ValueUsage;
  setMemoryLimit(bytes: number | bigint): boolean;
  setResourceLimits(limits: ResourceLimits): boolean;
  resourceUsage(): ResourceUsage;
  getMemoryUsage(): MemoryUsage;
  runGc(): boolean;
  inspectorStart(port: number): number;
  inspectorStop(): void;
  close(): void;
}
