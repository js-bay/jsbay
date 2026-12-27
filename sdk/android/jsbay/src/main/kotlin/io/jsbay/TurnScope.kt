package io.jsbay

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
        val rawKeys =
            LongArray(keys.size) {
                if (keys[it].engine !== engine) throw JsBayException(Status.STALE_VALUE)
                keys[it].live()
            }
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

    @JvmOverloads fun recordCallManyNumber(
        function: Long,
        thisValue: Long = UNDEFINED,
        keys: Array<PropertyKey>,
        values: DoubleArray,
        runCount: Int,
        f64Stride: Int = keys.size,
        sloppyThis: Boolean = false,
    ): Double {
        val rawKeys =
            LongArray(keys.size) {
                if (keys[it].engine !== engine) throw JsBayException(Status.STALE_VALUE)
                keys[it].live()
            }
        return Native.localRecordCallManyNumber(
            engine,
            liveScope(),
            function,
            thisValue,
            rawKeys,
            values,
            runCount,
            f64Stride,
            sloppyThis,
        )
    }

    @JvmOverloads fun recordCallManyNumber(
        function: Long,
        thisValue: Long = UNDEFINED,
        keys: Array<PropertyKey>,
        valuesBuffer: java.nio.ByteBuffer,
        runCount: Int,
        f64Stride: Int = keys.size,
        byteOffset: Int = 0,
        sloppyThis: Boolean = false,
    ): Double {
        val rawKeys =
            LongArray(keys.size) {
                if (keys[it].engine !== engine) throw JsBayException(Status.STALE_VALUE)
                keys[it].live()
            }
        return Native.localRecordCallManyBuffer(
            engine,
            liveScope(),
            function,
            thisValue,
            rawKeys,
            valuesBuffer,
            byteOffset,
            runCount,
            f64Stride,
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

    @JvmOverloads fun construct(
        function: Long,
        args: LongArray = EMPTY_ARGS,
    ): Long = Native.localConstruct(engine, liveScope(), function, args)

    companion object {
        const val EMPTY: Long = 0L
        const val UNDEFINED: Long = 0xFFFA0000L shl 32
        const val NULL: Long = (0xFFFA0000L shl 32) or 1L
        const val FALSE: Long = 0xFFF90000L shl 32
        const val TRUE: Long = (0xFFF90000L shl 32) or 1L

        private const val TAG_I32: Long = 0xFFF80000L shl 32
        private const val NAN_MANTISSA_HI: Long = 0x000FFFFFL shl 32
        private val EMPTY_ARGS = LongArray(0)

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

        @JvmStatic fun isBool(v: Long): Boolean = (v and 1L.inv()) == FALSE

        @JvmStatic fun asBool(v: Long): Boolean = (v and 1L) != 0L

        @JvmStatic fun isInt32(v: Long): Boolean = (v ushr 32) == 0xFFF80000L

        @JvmStatic fun asInt32(v: Long): Int = v.toInt()

        @JvmStatic fun isDouble(v: Long): Boolean {
            if (v == 0L || (v ushr 48) >= 0xFFF8L) return false
            val expMask = 0x7FF00000L shl 32
            val mantissaMask = NAN_MANTISSA_HI or 0xFFFFFFFFL
            val canonicalNaN = 0x7FF80000L shl 32
            return !((v and expMask) == expMask && (v and mantissaMask) != 0L && v != canonicalNaN)
        }

        @JvmStatic fun isNumber(v: Long): Boolean = isInt32(v) || isDouble(v)

        @JvmStatic fun asNumber(v: Long): Double =
            if (isInt32(v)) {
                v.toInt().toDouble()
            } else {
                val expMask = 0x7FF00000L shl 32
                val mantissaMask = NAN_MANTISSA_HI or 0xFFFFFFFFL
                val bits =
                    if ((v and expMask) == expMask && (v and mantissaMask) != 0L) {
                        0x7FF80000L shl 32
                    } else {
                        v
                    }
                java.lang.Double.longBitsToDouble(bits)
            }
    }
}
