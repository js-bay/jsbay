package io.jsbay

import java.util.concurrent.atomic.AtomicLong
import kotlin.jvm.JvmName
import kotlin.jvm.JvmSynthetic

/** Pre-interned JS property key bound to a single [Engine] instance for fast repeated property access. */
class PropertyKey internal constructor(
    internal val engine: Engine,
    internal var handle: Long,
) : AutoCloseable {
    internal fun live(): Long {
        if (handle == 0L || engine.isClosed()) throw JsBayException(Status.STALE_VALUE)
        engine.checkTurnOwner()
        return handle
    }

    override fun close() {
        if (handle == 0L) return
        if (engine.isClosed()) {
            handle = 0L
            return
        }
        engine.checkOwner()
        val key = handle
        handle = 0L
        Native.keyRelease(key)
    }
}

/** Prepared batch execution plan bound to one [Engine] instance for low-overhead repeated runs. */
class PreparedPlan internal constructor(
    internal val engine: Engine,
    rawHandle: Long,
) : AutoCloseable {
    private val handle = AtomicLong(rawHandle)

    internal fun live(): Long {
        val current = handle.get()
        if (current == 0L || engine.isClosed()) throw JsBayException(Status.STALE_VALUE)
        engine.checkTurnOwner()
        return current
    }

    override fun close() {
        val plan = handle.getAndSet(0L)
        if (plan == 0L) return
        if (!engine.isClosed()) engine.checkOwner()
        Native.planDestroy(plan)
    }
}

/** Zero-boxing local host callback invoked inside a [TurnScope] on the engine owner thread. */
fun interface LocalCallback {
    fun invoke(
        scope: TurnScope,
        thisValue: Long,
        args: LongArray,
    ): Long
}

/** Callback invoked inside a single admitted turn via [Engine.withTurn]. */
fun interface TurnCallback<T> {
    fun run(scope: TurnScope): T
}

/** Synchronous execution turn and local handle frame valid only while [Engine.withTurn] or [LocalCallback] is running. */
class TurnScope internal constructor(
    internal val engine: Engine,
    internal val rawScope: Long,
) {
    internal var active: Boolean = true

    internal fun liveScope(): Long {
        if (!active) throw JsBayException(Status.STALE_VALUE)
        engine.checkTurnOwner()
        return rawScope
    }

    @JvmSynthetic
    @JvmName("invalidateForNative")
    internal fun invalidate() {
        active = false
    }

    fun mark(): Long = Native.scopeMark(engine, liveScope())

    fun rewind(mark: Long) {
        Native.scopeRewind(engine, liveScope(), mark)
    }

    fun importValue(value: Value): Long {
        engine.same(value)
        return Native.localImport(engine, liveScope(), value.callbackHandleForNative())
    }

    fun retain(local: Long): Value = engine.wrap(Native.localRetain(liveScope(), local))

    fun global(): Long = Native.localGlobal(engine, liveScope())

    @JvmOverloads fun evaluate(
        source: String,
        filename: String = "<eval>",
    ): Long =
        Native.localEvaluateStr(
            engine,
            liveScope(),
            source,
            filename,
        )

    fun newObject(): Long = Native.localNewObject(engine, liveScope())

    fun newArray(): Long = Native.localNewArray(engine, liveScope())

    fun string(value: String): Long = Native.localNewString(engine, liveScope(), engine.text(value))

    fun json(value: String): Long = Native.localNewJson(engine, liveScope(), engine.text(value))

    fun error(message: String): Long = Native.localNewError(engine, liveScope(), engine.text(message))

    fun arrayBuffer(data: ByteArray): Long = Native.localNewArrayBuffer(engine, liveScope(), data)

    fun type(local: Long): ValueKind = ValueKind.entries[Native.localType(engine, liveScope(), local)]

    fun booleanValue(local: Long): Boolean =
        if (isBool(local)) asBool(local) else Native.localToBool(engine, liveScope(), local)

    fun numberValue(local: Long): Double =
        if (isNumber(local)) asNumber(local) else Native.localToNumber(engine, liveScope(), local)

    fun stringValue(local: Long): String = Native.localToUtf8(engine, liveScope(), local)

    fun jsonString(local: Long): String = Native.localToJson(engine, liveScope(), local)

    fun copyBuffer(local: Long): ByteArray = Native.localCopyBuffer(engine, liveScope(), local)

    fun get(
        obj: Long,
        key: String,
    ): Long = Native.localGet(engine, liveScope(), obj, engine.text(key))

    fun set(
        obj: Long,
        key: String,
        value: Long,
    ) {
        Native.localSet(engine, liveScope(), obj, engine.text(key), value)
    }

    fun getKey(
        obj: Long,
        key: PropertyKey,
    ): Long {
        if (key.engine !== engine) throw JsBayException(Status.STALE_VALUE)
        return Native.localGetKey(engine, liveScope(), obj, key.live())
    }

    fun setKey(
        obj: Long,
        key: PropertyKey,
        value: Long,
    ) {
        if (key.engine !== engine) throw JsBayException(Status.STALE_VALUE)
        Native.localSetKey(engine, liveScope(), obj, key.live(), value)
    }

    fun hasKey(
        obj: Long,
        key: PropertyKey,
    ): Boolean {
        if (key.engine !== engine) throw JsBayException(Status.STALE_VALUE)
        return Native.localHasKey(engine, liveScope(), obj, key.live())
    }

    fun deleteKey(
        obj: Long,
        key: PropertyKey,
    ): Boolean {
        if (key.engine !== engine) throw JsBayException(Status.STALE_VALUE)
        return Native.localDeleteKey(engine, liveScope(), obj, key.live())
    }

    fun has(
        obj: Long,
        key: String,
    ): Boolean = Native.localHas(engine, liveScope(), obj, engine.text(key))

    fun delete(
        obj: Long,
        key: String,
    ): Boolean = Native.localDelete(engine, liveScope(), obj, engine.text(key))

    fun keys(obj: Long): Long = Native.localKeys(engine, liveScope(), obj)

    fun instanceOf(
        value: Long,
        constructor: Long,
    ): Boolean = Native.localInstanceOf(engine, liveScope(), value, constructor)

    fun getIndex(
        obj: Long,
        index: Int,
    ): Long {
        require(index >= 0) { "index must be non-negative" }
        return Native.localGetIndex(engine, liveScope(), obj, index)
    }

    fun setIndex(
        obj: Long,
        index: Int,
        value: Long,
    ) {
        require(index >= 0) { "index must be non-negative" }
        Native.localSetIndex(engine, liveScope(), obj, index, value)
    }

    fun call(function: Long): Long = Native.localCall0(engine, liveScope(), function, UNDEFINED)

    fun call(
        function: Long,
        thisValue: Long,
    ): Long = Native.localCall0(engine, liveScope(), function, thisValue)

    fun call(
        function: Long,
        thisValue: Long,
        arg0: Long,
    ): Long = Native.localCall1(engine, liveScope(), function, thisValue, arg0)

    fun call(
        function: Long,
        thisValue: Long,
        arg0: Long,
        arg1: Long,
    ): Long = Native.localCall2(engine, liveScope(), function, thisValue, arg0, arg1)

    fun call(
        function: Long,
        thisValue: Long = UNDEFINED,
        args: LongArray,
    ): Long {
        val activeScope = liveScope()
        return when (args.size) {
            0 -> Native.localCall0(engine, activeScope, function, thisValue)
            1 -> Native.localCall1(engine, activeScope, function, thisValue, args[0])
            2 -> Native.localCall2(engine, activeScope, function, thisValue, args[0], args[1])
            else -> Native.localCall(engine, activeScope, function, thisValue, args)
        }
    }

    /** Executes packed 9-long batch operations across one JNI transition. */
    @JvmOverloads
    fun execBatch(
        ops: LongArray,
        opCount: Int,
        outLocals: LongArray,
        outCap: Int = outLocals.size,
    ): Int = Native.localExecBatch(engine, liveScope(), ops, opCount, outLocals, outCap)

    @JvmOverloads fun callWithDefaultThis(
        function: Long,
        args: LongArray = EMPTY_ARGS,
    ): Long = Native.localCallWithDefaultThis(engine, liveScope(), function, args)

    @JvmOverloads fun recordCallNumber(
        function: Long,
        thisValue: Long = UNDEFINED,
        keys: Array<PropertyKey>,
        values: DoubleArray,
        sloppyThis: Boolean = false,
    ): Double {
        val rawKeys = LongArray(keys.size) { keys[it].live() }
        return Native.localRecordCallNumber(
            engine,
            liveScope(),
            function,
            thisValue,
            rawKeys,
            values,
            sloppyThis,
        )
    }

    @JvmOverloads fun callManyNumber(
        function: Long,
        thisValue: Long = UNDEFINED,
        args: DoubleArray,
        argcPerCall: Int,
        sloppyThis: Boolean = false,
    ): Double =
        Native.localCallManyNumber(
            engine,
            liveScope(),
            function,
            thisValue,
            args,
            argcPerCall,
            sloppyThis,
        )

    /** Encodes one 9-long batch slot using validated [PropertyKey] handles. */
    @JvmOverloads
    fun writeBatchOp(
        ops: LongArray,
        opIndex: Int,
        opcode: Int,
        key: PropertyKey? = null,
        target: Long = 0L,
        thisOrVal: Long = 0L,
        argc: Int = 0,
        regMask: Int = 0,
        flags: Int = 0,
        aux: Int = 0,
        dstReg: Int = BATCH_DISCARD_REG,
        outSlot: Int = 0,
        a0: Long = 0L,
        a1: Long = 0L,
        a2: Long = 0L,
        a3: Long = 0L,
    ) {
        val rawKey =
            if (key != null) {
                if (key.engine !== engine) throw JsBayException(Status.STALE_VALUE)
                key.live()
            } else {
                0L
            }
        val base = opIndex * BATCH_STRIDE
        ops[base] = packBatchWord0(opcode, argc, regMask, flags, aux)
        ops[base + 1] = packBatchWord1(dstReg, outSlot)
        ops[base + 2] = rawKey
        ops[base + 3] = target
        ops[base + 4] = thisOrVal
        ops[base + 5] = a0
        ops[base + 6] = a1
        ops[base + 7] = a2
        ops[base + 8] = a3
    }

    @JvmOverloads fun construct(
        function: Long,
        args: LongArray = EMPTY_ARGS,
    ): Long = Native.localConstruct(engine, liveScope(), function, args)

    @JvmOverloads fun execPlanNumber(
        plan: PreparedPlan,
        localParams: LongArray = EMPTY_ARGS,
        f64Params: DoubleArray = EMPTY_DOUBLES,
    ): Double =
        Native.localExecPlanNumber(
            engine,
            liveScope(),
            plan.live(),
            localParams,
            f64Params,
        )

    @JvmOverloads fun execPlanManyNumber(
        plan: PreparedPlan,
        localParams: LongArray = EMPTY_ARGS,
        f64Params: DoubleArray,
        runCount: Int,
        f64Stride: Int,
    ): Double =
        Native.localExecPlanManyNumber(
            engine,
            liveScope(),
            plan.live(),
            localParams,
            f64Params,
            runCount,
            f64Stride,
        )

    @JvmOverloads fun execPlanManyNumber(
        plan: PreparedPlan,
        localParams: LongArray = EMPTY_ARGS,
        f64Buffer: java.nio.ByteBuffer,
        runCount: Int,
        f64Stride: Int,
        byteOffset: Int = 0,
    ): Double =
        Native.localExecPlanManyBuffer(
            engine,
            liveScope(),
            plan.live(),
            localParams,
            f64Buffer,
            byteOffset,
            runCount,
            f64Stride,
        )

    companion object {
        const val EMPTY: Long = 0L
        const val UNDEFINED: Long = 0xFFFA0000L shl 32
        const val NULL: Long = (0xFFFA0000L shl 32) or 1L
        const val FALSE: Long = 0xFFF90000L shl 32
        const val TRUE: Long = (0xFFF90000L shl 32) or 1L
        const val BATCH_OP_NOP = 0
        const val BATCH_OP_NEW_OBJECT = 1
        const val BATCH_OP_NEW_ARRAY = 2
        const val BATCH_OP_GET_KEY = 3
        const val BATCH_OP_SET_KEY = 4
        const val BATCH_OP_GET_INDEX = 5
        const val BATCH_OP_SET_INDEX = 6
        const val BATCH_OP_CALL = 7
        const val BATCH_OP_CALL_KEY = 8
        const val BATCH_FLAG_OUT_LOCAL = 1 shl 0
        const val BATCH_REG_TARGET = 1 shl 0
        const val BATCH_REG_THIS = 1 shl 1
        const val BATCH_REG_ARG0 = 1 shl 2
        const val BATCH_REG_ARG1 = 1 shl 3
        const val BATCH_REG_ARG2 = 1 shl 4
        const val BATCH_REG_ARG3 = 1 shl 5
        const val BATCH_DISCARD_REG = 0xFFFF
        const val BATCH_STRIDE = 9

        @JvmStatic @JvmOverloads
        fun packBatchWord0(
            opcode: Int,
            argc: Int = 0,
            regMask: Int = 0,
            flags: Int = 0,
            aux: Int = 0,
        ): Long =
            (opcode.toLong() and 0xFFL) or
                ((argc.toLong() and 0xFFL) shl 8) or
                ((regMask.toLong() and 0xFFL) shl 16) or
                ((flags.toLong() and 0xFFL) shl 24) or
                ((aux.toLong() and 0xFFFFFFFFL) shl 32)

        @JvmStatic @JvmOverloads
        fun packBatchWord1(
            dstReg: Int = BATCH_DISCARD_REG,
            outSlot: Int = 0,
        ): Long =
            (dstReg.toLong() and 0xFFFFL) or
                ((outSlot.toLong() and 0xFFFFL) shl 16)

        private const val TAG_I32: Long = 0xFFF80000L shl 32
        private const val NAN_MANTISSA_HI: Long = 0x000FFFFFL shl 32
        private const val BATCH_PARAM_F64_TAG: Long = 0xFFF90001L shl 32
        private const val BATCH_PARAM_LOCAL_TAG: Long = 0xFFF90002L shl 32
        private val EMPTY_ARGS = LongArray(0)
        private val EMPTY_DOUBLES = DoubleArray(0)

        @JvmStatic fun batchParamF64(index: Int): Long {
            require(index >= 0) { "param index must be non-negative" }
            return BATCH_PARAM_F64_TAG or (index.toLong() and 0xFFFFFFFFL)
        }

        @JvmStatic fun batchParamLocal(index: Int): Long {
            require(index >= 0) { "param index must be non-negative" }
            return BATCH_PARAM_LOCAL_TAG or (index.toLong() and 0xFFFFFFFFL)
        }

        @JvmStatic fun boolean(value: Boolean): Long = if (value) TRUE else FALSE

        @JvmStatic fun int32(value: Int): Long = TAG_I32 or (value.toLong() and 0xFFFFFFFFL)

        @JvmStatic fun number(value: Double): Long {
            val bits = java.lang.Double.doubleToRawLongBits(value)
            if (bits == 0L) return TAG_I32
            val expMask = 0x7FF00000L shl 32
            val mantissaMask = NAN_MANTISSA_HI or 0xFFFFFFFFL
            if ((bits and expMask) == expMask && (bits and mantissaMask) != 0L) {
                return 0x7FF80000L shl 32
            }
            return bits
        }

        @JvmStatic fun isUndefined(v: Long): Boolean = v == UNDEFINED

        @JvmStatic fun isNull(v: Long): Boolean = v == NULL

        @JvmStatic fun isBool(v: Long): Boolean = (v ushr 48) == 0xFFF9L

        @JvmStatic fun asBool(v: Long): Boolean = (v and 1L) != 0L

        @JvmStatic fun isInt32(v: Long): Boolean = (v ushr 48) == 0xFFF8L

        @JvmStatic fun asInt32(v: Long): Int = v.toInt()

        @JvmStatic fun isDouble(v: Long): Boolean = v != 0L && (v ushr 48) < 0xFFF8L

        @JvmStatic fun isNumber(v: Long): Boolean = isInt32(v) || isDouble(v)

        @JvmStatic fun asNumber(v: Long): Double =
            if (isInt32(
                    v,
                )
            ) {
                v.toInt().toDouble()
            } else {
                java.lang.Double.longBitsToDouble(v)
            }
    }
}
