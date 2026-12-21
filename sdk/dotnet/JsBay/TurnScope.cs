using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using System.Text;

namespace JsBay;

public delegate ulong LocalCallback(TurnScope scope, ulong thisValue, ReadOnlySpan<ulong> arguments);

public sealed class PropertyKey : IDisposable
{
    private readonly Engine engine;
    private ulong rawKey;

    internal PropertyKey(Engine engine, ulong rawKey)
    {
        this.engine = engine;
        this.rawKey = rawKey;
    }

    internal ulong RequireUsableOwnerless(Engine expectedEngine)
    {
        if (rawKey == 0 || !ReferenceEquals(engine, expectedEngine) || !engine.IsOpen)
        {
            throw new JsBayException(Status.StaleValue);
        }
        return rawKey;
    }

    internal ulong RequireUsable(Engine expectedEngine)
    {
        if (rawKey == 0 || !ReferenceEquals(engine, expectedEngine) || !engine.IsOpen)
        {
            throw new JsBayException(Status.StaleValue);
        }
        return rawKey;
    }

    public void Dispose()
    {
        if (rawKey == 0)
        {
            return;
        }
        if (!engine.IsOpen)
        {
            rawKey = 0;
            return;
        }
        engine.RequireOwner();
        var previous = rawKey;
        rawKey = 0;
        Engine.RequireOk(Native.KeyRelease(previous));
    }
}

public readonly record struct BatchOp(
    byte Opcode,
    byte Argc = 0,
    byte RegMask = 0,
    byte Flags = 0,
    uint Aux = 0,
    ushort DstReg = TurnScope.BatchDiscardReg,
    ushort OutSlot = 0,
    PropertyKey? Key = null,
    ulong Target = 0,
    ulong ThisOrVal = 0,
    ulong Arg0 = 0,
    ulong Arg1 = 0,
    ulong Arg2 = 0,
    ulong Arg3 = 0);

public sealed class PreparedPlan : IDisposable
{
    private readonly Engine engine;
    private nint rawPlan;

    internal PreparedPlan(Engine engine, IntPtr rawPlan)
    {
        this.engine = engine;
        this.rawPlan = rawPlan;
    }

    internal IntPtr RequireUsable(Engine expectedEngine)
    {
        var current = Volatile.Read(ref rawPlan);
        if (current == 0 || !ReferenceEquals(engine, expectedEngine) || !engine.IsOpen)
        {
            throw new JsBayException(Status.StaleValue);
        }
        return current;
    }

    public void Dispose()
    {
        var previous = Interlocked.Exchange(ref rawPlan, 0);
        if (previous == 0)
        {
            return;
        }
        if (engine.IsOpen)
        {
            engine.RequireOwner();
        }
        Native.PlanDestroy(previous);
    }
}

public sealed class TurnScope
{
    public const ulong Undefined = 0xFFFA_0000_0000_0000UL;
    public const ulong Null = 0xFFFA_0000_0000_0001UL;
    public const ulong False = 0xFFF9_0000_0000_0000UL;
    public const ulong True = 0xFFF9_0000_0000_0001UL;
    public const ushort BatchDiscardReg = 0xFFFF;
    public const byte BatchOpNop = 0;
    public const byte BatchOpNewObject = 1;
    public const byte BatchOpNewArray = 2;
    public const byte BatchOpGetKey = 3;
    public const byte BatchOpSetKey = 4;
    public const byte BatchOpGetIndex = 5;
    public const byte BatchOpSetIndex = 6;
    public const byte BatchOpCall = 7;
    public const byte BatchOpCallKey = 8;
    public const byte BatchRegTarget = 1 << 0;
    public const byte BatchRegThis = 1 << 1;
    public const byte BatchRegArg0 = 1 << 2;
    public const byte BatchRegArg1 = 1 << 3;
    public const byte BatchRegArg2 = 1 << 4;
    public const byte BatchRegArg3 = 1 << 5;
    public const byte BatchFlagOutLocal = 1 << 0;
    public const byte BatchFlagSloppyThis = 1 << 1;
    private const ulong BatchParamF64Tag = 0xFFF9_0001_0000_0000UL;
    private const ulong BatchParamLocalTag = 0xFFF9_0002_0000_0000UL;
    private const ulong IntTag = 0xFFF8_0000_0000_0000UL;
    private const ulong TagMask = 0xFFFF_0000_0000_0000UL;
    private const ulong QuietNaN = 0x7FF8_0000_0000_0000UL;

    private readonly Engine engine;
    private ulong rawScope;

    internal TurnScope(Engine engine, ulong rawScope)
    {
        this.engine = engine;
        this.rawScope = rawScope;
    }

    internal void Invalidate() => rawScope = 0;

    public static ulong BatchParamF64(uint index) => BatchParamF64Tag | index;
    public static ulong BatchParamLocal(uint index) => BatchParamLocalTag | index;

    public static ulong Bool(bool value) => value ? True : False;
    [SuppressMessage("Naming", "CA1720", Justification = "Matches the 32-bit integer slot constructor represented by the public API.")]
    public static ulong Int32(int value) => IntTag | unchecked((uint)value);

    public static ulong Number(double value)
    {
        if (double.IsNaN(value))
        {
            return QuietNaN;
        }
        var bits = BitConverter.DoubleToUInt64Bits(value);
        if (bits == 0UL)
        {
            return IntTag;
        }
        if (value != 0.0 && value >= int.MinValue && value <= int.MaxValue && Math.Truncate(value) == value)
        {
            var intVal = (int)value;
            if (intVal == value)
            {
                return Int32(intVal);
            }
        }
        return bits;
    }

    public static bool TryAsNumber(ulong value, out double number)
    {
        if (unchecked(value - 1UL) < unchecked(IntTag - 1UL))
        {
            number = BitConverter.UInt64BitsToDouble(value);
            return true;
        }
        if ((value & TagMask) == IntTag)
        {
            number = unchecked((int)(uint)value);
            return true;
        }
        number = 0;
        return false;
    }

    private ulong RequireActive()
    {
        if (rawScope == 0)
        {
            throw new JsBayException(Status.StaleValue);
        }
        engine.RequireOpen();
        return rawScope;
    }

    public ulong Mark()
    {
        var active = RequireActive();
        Engine.RequireOk(Native.ScopeMark(active, out var mark));
        return mark;
    }

    public void Rewind(ulong mark)
    {
        var active = RequireActive();
        Engine.RequireOk(Native.ScopeRewind(active, mark));
    }

    public ulong Escape(ulong value)
    {
        var active = RequireActive();
        Engine.RequireOk(Native.ScopeEscape(active, value, out var escaped));
        return escaped;
    }

    public ulong Import(Value value)
    {
        var active = RequireActive();
        engine.RequireSame(value);
        Engine.RequireOk(Native.LocalImport(active, value.RequireUsable(), out var local));
        return local;
    }

    public Value Retain(ulong value)
    {
        var active = RequireActive();
        return engine.RetainLocal(active, value);
    }

    public ulong Global()
    {
        var active = RequireActive();
        Engine.RequireOk(Native.LocalGlobal(active, out var local));
        return local;
    }

    public ulong Evaluate(string source, string filename = "eval.js")
    {
        var active = RequireActive();
        return engine.WithUtf8(source, allowNul: false, sourceUtf8 =>
            engine.WithUtf8(filename, allowNul: false, fileUtf8 =>
            {
                var status = Native.LocalEvaluate(active, sourceUtf8, fileUtf8, IntPtr.Zero, out var value, out var exception);
                engine.CheckTurnResult(active, status, exception);
                return value;
            }));
    }

    public ulong NewObject()
    {
        var active = RequireActive();
        Engine.RequireOk(Native.LocalNewObject(active, out var value));
        return value;
    }

    public ulong NewArray()
    {
        var active = RequireActive();
        Engine.RequireOk(Native.LocalNewArray(active, out var value));
        return value;
    }

    public ulong NewString(string input)
    {
        var active = RequireActive();
        return engine.WithUtf8(input, allowNul: true, utf8 =>
        {
            Engine.RequireOk(Native.LocalNewString(active, utf8, out var value));
            return value;
        });
    }

    public ulong NewError(string message)
    {
        var active = RequireActive();
        return engine.WithUtf8(message, allowNul: true, utf8 =>
        {
            Engine.RequireOk(Native.LocalNewError(active, utf8, out var value));
            return value;
        });
    }

    public ulong NewJson(string input)
    {
        var active = RequireActive();
        return engine.WithUtf8(input, allowNul: true, utf8 =>
        {
            var status = Native.LocalNewJson(active, utf8, out var value, out var exception);
            engine.CheckTurnResult(active, status, exception);
            return value;
        });
    }

    public ulong NewArrayBuffer(ReadOnlySpan<byte> input)
    {
        var active = RequireActive();
        unsafe
        {
            fixed (byte* bytes = input)
            {
                var status = Native.LocalNewArrayBuffer(active, (IntPtr)bytes, (nuint)input.Length, out var value);
                Engine.RequireOk(status);
                return value;
            }
        }
    }

    public ValueKind Kind(ulong value)
    {
        var active = RequireActive();
        Engine.RequireOk(Native.LocalType(active, value, out var kind));
        return kind;
    }

    public bool ToBool(ulong value)
    {
        var active = RequireActive();
        Engine.RequireOk(Native.LocalToBool(active, value, out var result));
        return result;
    }

    public double ToNumber(ulong value)
    {
        if (TryAsNumber(value, out var fast))
        {
            return fast;
        }
        var active = RequireActive();
        Engine.RequireOk(Native.LocalToNumber(active, value, out var result));
        return result;
    }

    public string ToString(ulong value) => engine.LocalString(RequireActive(), value, json: false);
    public string ToJson(ulong value) => engine.LocalString(RequireActive(), value, json: true);
    public byte[] CopyBuffer(ulong value) => engine.LocalBuffer(RequireActive(), value);

    public ulong Get(ulong target, string key)
    {
        var active = RequireActive();
        return engine.WithUtf8(key, allowNul: false, utf8 =>
        {
            var status = Native.LocalGet(active, target, utf8, out var value, out var exception);
            engine.CheckTurnResult(active, status, exception);
            return value;
        });
    }

    public ulong Get(ulong target, PropertyKey key)
    {
        ArgumentNullException.ThrowIfNull(key);
        var active = RequireActive();
        var rawKey = key.RequireUsable(engine);
        var status = Native.LocalGetKey(active, target, rawKey, out var value, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return value;
    }

    public ulong Get(ulong target, uint index)
    {
        var active = RequireActive();
        var status = Native.LocalGetIndex(active, target, index, out var value, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return value;
    }

    public void Set(ulong target, string key, ulong value)
    {
        var active = RequireActive();
        engine.WithUtf8(key, allowNul: false, utf8 =>
        {
            var status = Native.LocalSet(active, target, utf8, value, out var exception);
            engine.CheckTurnResult(active, status, exception);
            return 0;
        });
    }

    public void Set(ulong target, PropertyKey key, ulong value)
    {
        ArgumentNullException.ThrowIfNull(key);
        var active = RequireActive();
        var rawKey = key.RequireUsable(engine);
        var status = Native.LocalSetKey(active, target, rawKey, value, out var exception);
        engine.CheckTurnResult(active, status, exception);
    }

    public void Set(ulong target, uint index, ulong value)
    {
        var active = RequireActive();
        var status = Native.LocalSetIndex(active, target, index, value, out var exception);
        engine.CheckTurnResult(active, status, exception);
    }

    public bool Has(ulong target, string key)
    {
        var active = RequireActive();
        return engine.WithUtf8(key, allowNul: false, utf8 =>
        {
            var status = Native.LocalHas(active, target, utf8, out var found, out var exception);
            engine.CheckTurnResult(active, status, exception);
            return found;
        });
    }

    public bool Has(ulong target, PropertyKey key)
    {
        ArgumentNullException.ThrowIfNull(key);
        var active = RequireActive();
        var rawKey = key.RequireUsable(engine);
        var status = Native.LocalHasKey(active, target, rawKey, out var found, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return found;
    }

    public bool Delete(ulong target, string key)
    {
        var active = RequireActive();
        return engine.WithUtf8(key, allowNul: false, utf8 =>
        {
            var status = Native.LocalDelete(active, target, utf8, out var deleted, out var exception);
            engine.CheckTurnResult(active, status, exception);
            return deleted;
        });
    }

    public bool Delete(ulong target, PropertyKey key)
    {
        ArgumentNullException.ThrowIfNull(key);
        var active = RequireActive();
        var rawKey = key.RequireUsable(engine);
        var status = Native.LocalDeleteKey(active, target, rawKey, out var deleted, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return deleted;
    }

    public ulong Keys(ulong target)
    {
        var active = RequireActive();
        var status = Native.LocalKeys(active, target, out var array, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return array;
    }

    public bool InstanceOf(ulong value, ulong constructor)
    {
        var active = RequireActive();
        var status = Native.LocalInstanceOf(active, value, constructor, out var result, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return result;
    }

    public ulong Call(ulong function, ulong thisValue = Undefined)
    {
        var active = RequireActive();
        var status = Native.LocalCall0(active, function, thisValue, out var result, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return result;
    }

    public ulong Call(ulong function, ulong thisValue, ulong a0)
    {
        var active = RequireActive();
        var status = Native.LocalCall1(active, function, thisValue, a0, out var result, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return result;
    }

    public ulong Call(ulong function, ulong thisValue, ulong a0, ulong a1)
    {
        var active = RequireActive();
        var status = Native.LocalCall2(active, function, thisValue, a0, a1, out var result, out var exception);
        engine.CheckTurnResult(active, status, exception);
        return result;
    }

    public ulong Call(ulong function, ulong thisValue, ReadOnlySpan<ulong> args)
    {
        var active = RequireActive();
        unsafe
        {
            fixed (ulong* ptr = args)
            {
                var status = Native.LocalCall(active, function, thisValue, (IntPtr)ptr, (nuint)args.Length, out var result, out var exception);
                engine.CheckTurnResult(active, status, exception);
                return result;
            }
        }
    }

    public double RecordCallNumber(ulong function, ulong thisValue, ReadOnlySpan<PropertyKey> keys, ReadOnlySpan<double> values, bool sloppyThis = false)
    {
        if (keys.Length != values.Length || keys.Length > 16)
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        var active = RequireActive();
        unsafe
        {
            var rawKeys = stackalloc ulong[16];
            for (var i = 0; i < keys.Length; i++)
            {
                ArgumentNullException.ThrowIfNull(keys[i]);
                rawKeys[i] = keys[i].RequireUsable(engine);
            }
            fixed (double* valPtr = values)
            {
                var flags = sloppyThis ? 1U : 0U;
                var status = Native.LocalRecordCallF64(active, function, thisValue, (IntPtr)rawKeys, (IntPtr)valPtr, (nuint)keys.Length, flags, out var result, out var exception);
                engine.CheckTurnResult(active, status, exception);
                return result;
            }
        }
    }

    public double CallManyNumber(ulong function, ulong thisValue, ReadOnlySpan<double> args, int argcPerCall, bool sloppyThis = false)
    {
        if (argcPerCall <= 0 || (args.Length % argcPerCall) != 0)
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        var active = RequireActive();
        var callCount = args.Length / argcPerCall;
        unsafe
        {
            fixed (double* argPtr = args)
            {
                var flags = sloppyThis ? 1U : 0U;
                var status = Native.LocalCallManyF64(active, function, thisValue, (IntPtr)argPtr, (nuint)callCount, (nuint)argcPerCall, flags, out var result, out _, out var exception);
                engine.CheckTurnResult(active, status, exception);
                return result;
            }
        }
    }

    public double ExecPlanNumber(PreparedPlan plan, ReadOnlySpan<ulong> localParams = default, ReadOnlySpan<double> f64Params = default)
    {
        ArgumentNullException.ThrowIfNull(plan);
        var active = RequireActive();
        var rawPlan = plan.RequireUsable(engine);
        unsafe
        {
            fixed (ulong* localPtr = localParams)
            fixed (double* f64Ptr = f64Params)
            {
                var status = Native.LocalExecPlanF64(active, rawPlan, (IntPtr)localPtr, (nuint)localParams.Length, (IntPtr)f64Ptr, (nuint)f64Params.Length, out var result, out _, out var exception);
                engine.CheckTurnResult(active, status, exception);
                return result;
            }
        }
    }

    public double ExecPlanManyNumber(PreparedPlan plan, ReadOnlySpan<ulong> localParams, ReadOnlySpan<double> f64Params, int runCount, int f64Stride)
    {
        ArgumentNullException.ThrowIfNull(plan);
        if (runCount < 0 || f64Stride < 0 || (runCount > 0 && f64Stride > 0 && (f64Params.Length / f64Stride) < runCount))
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        var active = RequireActive();
        var rawPlan = plan.RequireUsable(engine);
        unsafe
        {
            fixed (ulong* localPtr = localParams)
            fixed (double* f64Ptr = f64Params)
            {
                var status = Native.LocalExecPlanManyF64(active, rawPlan, (IntPtr)localPtr, (nuint)localParams.Length, (IntPtr)f64Ptr, (nuint)runCount, (nuint)f64Stride, out var result, out _, out var exception);
                engine.CheckTurnResult(active, status, exception);
                return result;
            }
        }
    }
}
