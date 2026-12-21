package io.jsbay

/** Library-owned class: libjsbay_android uses RegisterNatives, never Java_* symbols. */
internal object Native {
    init {
        System.loadLibrary("jsbay_android")
    }

    external fun create(id: Int): Boolean

    external fun createEx(
        id: Int,
        maxTimers: Long,
        maxTsfnHandles: Long,
        maxPendingCalls: Long,
        maxPendingBytes: Long,
        maxPendingTasks: Long,
        hasLimits: Boolean,
        synchronous: Boolean,
    ): Long

    external fun createWithLimits(
        id: Int,
        maxTimers: Long,
        maxTsfnHandles: Long,
        maxPendingCalls: Long,
        maxPendingBytes: Long,
        maxPendingTasks: Long,
    ): Boolean

    external fun setResourceLimits(
        id: Int,
        maxTimers: Long,
        maxTsfnHandles: Long,
        maxPendingCalls: Long,
        maxPendingBytes: Long,
        maxPendingTasks: Long,
    ): Boolean

    external fun resourceUsage(id: Int): LongArray?

    external fun globalResourceUsage(): LongArray?

    external fun createWithHandlers(
        id: Int,
        logHandler: LogHandler?,
        eventHandler: EventHandler?,
    ): Boolean

    external fun destroy(id: Int)

    external fun setEventHandler(
        id: Int,
        eventHandler: EventHandler?,
    ): Boolean

    external fun getMemoryUsage(id: Int): LongArray?

    external fun runGc(id: Int): Boolean

    external fun requestInterrupt(id: Int): Boolean

    external fun clearInterrupt(id: Int): Boolean

    external fun timeLimit(
        id: Int,
        millis: Long,
    ): Boolean

    external fun executionBudget(
        id: Int,
        millis: Long,
    ): Boolean

    external fun memoryLimit(
        id: Int,
        bytes: Long,
    ): Boolean

    external fun attachLoop(id: Int): Long

    external fun detachLoop(
        id: Int,
        binding: Long,
    ): Int

    external fun loopStatus(id: Int): Int

    external fun runLoop(id: Int): Int

    external fun stopLoop(id: Int): Boolean

    external fun suspendLoop(id: Int): Boolean

    external fun resumeLoop(id: Int): Boolean

    external fun isSuspended(id: Int): Boolean

    external fun setAdmissionClass(
        id: Int,
        cls: Int,
    ): Boolean

    external fun getAdmissionClass(id: Int): Int

    external fun listEngines(): IntArray

    external fun snapshotEngine(id: Int): LongArray?

    external fun cancel(
        id: Int,
        generation: Long,
    ): Boolean

    external fun postScript(
        id: Int,
        generation: Long,
        source: ByteArray,
        filename: String,
        callback: SubmissionCallback?,
    ): Boolean

    external fun postFence(
        id: Int,
        generation: Long,
        sealShutdown: Boolean,
        callback: SubmissionCallback?,
    ): Boolean

    external fun beginShutdown(
        id: Int,
        generation: Long,
        millis: Long,
    ): Boolean

    external fun shutdownStatus(
        id: Int,
        generation: Long,
    ): LongArray?

    external fun runLoopTask(
        binding: Long,
        generation: Long,
    )

    external fun evaluate(
        id: Int,
        source: ByteArray,
        filename: String,
        dir: String?,
        version: String?,
    ): LongArray

    external fun retain(value: Long): LongArray

    external fun release(
        engine: Engine,
        value: Long,
    )

    external fun type(
        engine: Engine,
        id: Int,
        value: Long,
    ): Int

    external fun number(
        engine: Engine,
        id: Int,
        value: Long,
    ): Double

    external fun bool(
        engine: Engine,
        id: Int,
        value: Long,
    ): Boolean

    external fun toUtf8(
        engine: Engine,
        id: Int,
        value: Long,
    ): String

    external fun toJson(
        engine: Engine,
        id: Int,
        value: Long,
    ): String

    external fun get(
        id: Int,
        value: Long,
        key: String,
    ): LongArray

    external fun set(
        engine: Engine,
        id: Int,
        objectValue: Long,
        key: String,
        value: Long,
    )

    external fun call(
        id: Int,
        function: Long,
        thisValue: Long,
        args: LongArray,
    ): LongArray

    external fun construct(
        id: Int,
        function: Long,
        args: LongArray,
    ): LongArray

    external fun has(
        id: Int,
        value: Long,
        key: String,
    ): LongArray

    external fun delete(
        id: Int,
        value: Long,
        key: String,
    ): LongArray

    external fun keys(
        id: Int,
        value: Long,
    ): LongArray

    external fun instanceOf(
        id: Int,
        value: Long,
        constructor: Long,
    ): LongArray

    external fun undefined(id: Int): LongArray

    external fun nullValue(id: Int): LongArray

    external fun global(id: Int): LongArray

    external fun bind(
        id: Int,
        name: String,
        callback: Callback,
    ): LongArray

    external fun bindSync(
        id: Int,
        name: String,
        starter: SyncStarter,
        timeoutMillis: Long,
    ): LongArray

    external fun syncComplete(
        requestId: Long,
        outcome: Int,
        kind: Int,
        data: ByteArray,
    ): Int

    external fun startInspector(
        id: Int,
        port: Short,
    ): Int

    external fun stopInspector(id: Int)

    external fun newBool(
        id: Int,
        value: Boolean,
    ): LongArray

    external fun newNumber(
        id: Int,
        value: Double,
    ): LongArray

    external fun newString(
        id: Int,
        value: String,
    ): LongArray

    external fun newJson(
        id: Int,
        value: String,
    ): LongArray

    external fun newError(
        id: Int,
        value: String,
    ): LongArray

    external fun newObject(id: Int): LongArray

    external fun newArray(id: Int): LongArray

    external fun newArrayBuffer(
        id: Int,
        value: ByteArray,
    ): LongArray

    external fun copyBuffer(
        engine: Engine,
        id: Int,
        value: Long,
    ): ByteArray

    external fun withTurn(
        id: Int,
        engine: Engine,
        callback: TurnCallback<*>,
    ): Any?

    external fun keyCreate(
        engine: Engine,
        id: Int,
        name: String,
    ): Long

    external fun keyRelease(key: Long)

    external fun bindLocal(
        id: Int,
        name: String,
        callback: LocalCallback,
    ): LongArray

    external fun scopeMark(
        engine: Engine,
        scope: Long,
    ): Long

    external fun scopeRewind(
        engine: Engine,
        scope: Long,
        mark: Long,
    )

    external fun localImport(
        engine: Engine,
        scope: Long,
        value: Long,
    ): Long

    external fun localRetain(
        scope: Long,
        value: Long,
    ): LongArray

    external fun localGlobal(
        engine: Engine,
        scope: Long,
    ): Long

    external fun localEvaluate(
        engine: Engine,
        scope: Long,
        source: ByteArray,
        filename: String,
    ): Long

    external fun localNewObject(
        engine: Engine,
        scope: Long,
    ): Long

    external fun localNewArray(
        engine: Engine,
        scope: Long,
    ): Long

    external fun localNewString(
        engine: Engine,
        scope: Long,
        value: String,
    ): Long

    external fun localNewJson(
        engine: Engine,
        scope: Long,
        value: String,
    ): Long

    external fun localNewError(
        engine: Engine,
        scope: Long,
        message: String,
    ): Long

    external fun localNewArrayBuffer(
        engine: Engine,
        scope: Long,
        data: ByteArray,
    ): Long

    external fun localType(
        engine: Engine,
        scope: Long,
        local: Long,
    ): Int

    external fun localToBool(
        engine: Engine,
        scope: Long,
        local: Long,
    ): Boolean

    external fun localToNumber(
        engine: Engine,
        scope: Long,
        local: Long,
    ): Double

    external fun localToUtf8(
        engine: Engine,
        scope: Long,
        local: Long,
    ): String

    external fun localToJson(
        engine: Engine,
        scope: Long,
        local: Long,
    ): String

    external fun localCopyBuffer(
        engine: Engine,
        scope: Long,
        local: Long,
    ): ByteArray

    external fun localGet(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: String,
    ): Long

    external fun localSet(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: String,
        value: Long,
    )

    external fun localGetKey(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: Long,
    ): Long

    external fun localSetKey(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: Long,
        value: Long,
    )

    external fun localHasKey(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: Long,
    ): Boolean

    external fun localDeleteKey(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: Long,
    ): Boolean

    external fun localHas(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: String,
    ): Boolean

    external fun localDelete(
        engine: Engine,
        scope: Long,
        obj: Long,
        key: String,
    ): Boolean

    external fun localKeys(
        engine: Engine,
        scope: Long,
        obj: Long,
    ): Long

    external fun localInstanceOf(
        engine: Engine,
        scope: Long,
        value: Long,
        constructor: Long,
    ): Boolean

    external fun localGetIndex(
        engine: Engine,
        scope: Long,
        obj: Long,
        index: Int,
    ): Long

    external fun localSetIndex(
        engine: Engine,
        scope: Long,
        obj: Long,
        index: Int,
        value: Long,
    )

    external fun localEvaluateStr(
        engine: Engine,
        scope: Long,
        source: String,
        filename: String,
    ): Long

    external fun localCall0(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
    ): Long

    external fun localCall1(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        arg0: Long,
    ): Long

    external fun localCall2(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        arg0: Long,
        arg1: Long,
    ): Long

    external fun localCall(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        args: LongArray,
    ): Long

    external fun localCallWithDefaultThis(
        engine: Engine,
        scope: Long,
        function: Long,
        args: LongArray,
    ): Long

    external fun localRecordCallNumber(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        keys: LongArray,
        values: DoubleArray,
        sloppyThis: Boolean,
    ): Double

    external fun localCallManyNumber(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        args: DoubleArray,
        argcPerCall: Int,
        sloppyThis: Boolean,
    ): Double

    external fun localExecBatch(
        engine: Engine,
        scope: Long,
        ops: LongArray,
        opCount: Int,
        outLocals: LongArray,
        outCap: Int,
    ): Int

    external fun localConstruct(
        engine: Engine,
        scope: Long,
        function: Long,
        args: LongArray,
    ): Long

    external fun planPrepare(
        engine: Engine,
        instanceId: Int,
        ops: LongArray,
        opCount: Int,
        flags: Int,
    ): Long

    external fun planDestroy(plan: Long)

    external fun localExecPlanNumber(
        engine: Engine,
        scope: Long,
        plan: Long,
        localParams: LongArray,
        f64Params: DoubleArray,
    ): Double

    external fun localExecPlanManyNumber(
        engine: Engine,
        scope: Long,
        plan: Long,
        localParams: LongArray,
        f64Params: DoubleArray,
        runCount: Int,
        f64Stride: Int,
    ): Double

    external fun localExecPlanManyBuffer(
        engine: Engine,
        scope: Long,
        plan: Long,
        localParams: LongArray,
        f64Buffer: java.nio.ByteBuffer,
        byteOffset: Int,
        runCount: Int,
        f64Stride: Int,
    ): Double
}
