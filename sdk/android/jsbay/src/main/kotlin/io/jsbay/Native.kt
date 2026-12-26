package io.jsbay

/** Library-owned class: libjsbay_android uses RegisterNatives, never Java_* symbols. */
internal object Native {
    init {
        System.loadLibrary("jsbay_android")
    }

    external fun create(): Long

    external fun createEx(
        maxTimers: Long,
        maxTsfnHandles: Long,
        maxPendingCalls: Long,
        maxPendingBytes: Long,
        maxPendingTasks: Long,
        hasLimits: Boolean,
        synchronous: Boolean,
    ): Long

    external fun setResourceLimits(
        id: Long,
        maxTimers: Long,
        maxTsfnHandles: Long,
        maxPendingCalls: Long,
        maxPendingBytes: Long,
        maxPendingTasks: Long,
    ): Boolean

    external fun resourceUsage(id: Long): LongArray?

    external fun globalResourceUsage(): LongArray?

    external fun createWithHandlers(
        logHandler: LogHandler?,
        eventHandler: EventHandler?,
    ): Long

    external fun destroy(id: Long)

    external fun setEventHandler(
        id: Long,
        eventHandler: EventHandler?,
    ): Boolean

    external fun getMemoryUsage(id: Long): LongArray?

    external fun runGc(id: Long): Boolean

    external fun requestInterrupt(id: Long): Boolean

    external fun clearInterrupt(id: Long): Boolean

    external fun timeLimit(
        id: Long,
        millis: Long,
    ): Boolean

    external fun executionBudget(
        id: Long,
        millis: Long,
    ): Boolean

    external fun memoryLimit(
        id: Long,
        bytes: Long,
    ): Boolean

    external fun attachLoop(id: Long): Long

    external fun detachLoop(
        id: Long,
        binding: Long,
    ): Int

    external fun loopStatus(id: Long): Int

    external fun runLoop(id: Long): Int

    external fun stopLoop(id: Long): Boolean

    external fun suspendLoop(id: Long): Boolean

    external fun resumeLoop(id: Long): Boolean

    external fun isSuspended(id: Long): Boolean

    external fun setAdmissionClass(
        id: Long,
        cls: Int,
    ): Boolean

    external fun getAdmissionClass(id: Long): Int

    external fun listEngines(): LongArray

    external fun snapshotEngine(id: Long): LongArray?

    external fun cancel(id: Long): Boolean

    external fun postScript(
        id: Long,
        source: ByteArray,
        filename: String,
        callback: SubmissionCallback?,
    ): Boolean

    external fun postFence(
        id: Long,
        sealShutdown: Boolean,
        callback: SubmissionCallback?,
    ): Boolean

    external fun beginShutdown(
        id: Long,
        millis: Long,
    ): Boolean

    external fun shutdownStatus(id: Long): LongArray?

    external fun runLoopTask(
        binding: Long,
        generation: Long,
    )

    external fun evaluate(
        id: Long,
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
        id: Long,
        value: Long,
    ): Int

    external fun number(
        engine: Engine,
        id: Long,
        value: Long,
    ): Double

    external fun bool(
        engine: Engine,
        id: Long,
        value: Long,
    ): Boolean

    external fun toUtf8(
        engine: Engine,
        id: Long,
        value: Long,
    ): String

    external fun toJson(
        engine: Engine,
        id: Long,
        value: Long,
    ): String

    external fun get(
        id: Long,
        value: Long,
        key: String,
    ): LongArray

    external fun set(
        engine: Engine,
        id: Long,
        objectValue: Long,
        key: String,
        value: Long,
    )

    external fun call(
        id: Long,
        function: Long,
        thisValue: Long,
        args: LongArray,
    ): LongArray

    external fun construct(
        id: Long,
        function: Long,
        args: LongArray,
    ): LongArray

    external fun has(
        id: Long,
        value: Long,
        key: String,
    ): LongArray

    external fun delete(
        id: Long,
        value: Long,
        key: String,
    ): LongArray

    external fun keys(
        id: Long,
        value: Long,
    ): LongArray

    external fun instanceOf(
        id: Long,
        value: Long,
        constructor: Long,
    ): LongArray

    external fun undefined(id: Long): LongArray

    external fun nullValue(id: Long): LongArray

    external fun global(id: Long): LongArray

    external fun bind(
        id: Long,
        name: String,
        callback: Callback,
    ): LongArray

    external fun bindSync(
        id: Long,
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
        id: Long,
        port: Short,
    ): Int

    external fun stopInspector(id: Long)

    external fun newBool(
        id: Long,
        value: Boolean,
    ): LongArray

    external fun newNumber(
        id: Long,
        value: Double,
    ): LongArray

    external fun newString(
        id: Long,
        value: String,
    ): LongArray

    external fun newJson(
        id: Long,
        value: String,
    ): LongArray

    external fun newError(
        id: Long,
        value: String,
    ): LongArray

    external fun newObject(id: Long): LongArray

    external fun newArray(id: Long): LongArray

    external fun newArrayBuffer(
        id: Long,
        value: ByteArray,
    ): LongArray

    external fun copyBuffer(
        engine: Engine,
        id: Long,
        value: Long,
    ): ByteArray

    external fun withTurn(
        id: Long,
        engine: Engine,
        callback: TurnCallback<*>,
    ): Any?

    external fun keyCreate(
        engine: Engine,
        id: Long,
        name: String,
    ): Long

    external fun keyRelease(key: Long)

    external fun bindLocal(
        id: Long,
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

    external fun localRecordCallManyNumber(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        keys: LongArray,
        values: DoubleArray,
        runCount: Int,
        f64Stride: Int,
        sloppyThis: Boolean,
    ): Double

    external fun localRecordCallManyBuffer(
        engine: Engine,
        scope: Long,
        function: Long,
        thisValue: Long,
        keys: LongArray,
        f64Buffer: java.nio.ByteBuffer,
        byteOffset: Int,
        runCount: Int,
        f64Stride: Int,
        sloppyThis: Boolean,
    ): Double

    external fun localConstruct(
        engine: Engine,
        scope: Long,
        function: Long,
        args: LongArray,
    ): Long
}
