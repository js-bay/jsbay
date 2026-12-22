using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using System.Text;

namespace JsBay;

internal enum ValueOwnership
{
    Owned, Borrowed, ExpiredBorrowed, Closed
}

/// <summary>An engine-owned JavaScript value. Call <see cref="Dispose"/> explicitly.</summary>
public sealed class Value : IDisposable
{
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);
    internal Engine Engine
    {
        get;
    }
    private ulong handle;
    private ValueOwnership ownership;

    internal Value(Engine engine, ulong handle, ValueOwnership ownership)
    {
        Engine = engine;
        this.handle = handle;
        this.ownership = ownership;
    }

    public void Dispose()
    {
        if (ownership == ValueOwnership.Closed)
        {
            return;
        }

        if (ownership == ValueOwnership.Borrowed)
        {
            throw new JsBayException(Status.InvalidArgument);
        }

        if (ownership == ValueOwnership.ExpiredBorrowed)
        {
            throw new JsBayException(Status.StaleValue);
        }

        if (!Engine.IsOpen)
        {
            ownership = ValueOwnership.Closed;
            handle = 0;
            return;
        }
        Engine.RequireOwner();
        var previous = handle;
        handle = 0;
        ownership = ValueOwnership.Closed;
        Engine.RequireOk(Native.Release(previous));
    }

    public Value Retain()
    {
        var source = RequireUsable();
        Engine.RequireOk(Native.Retain(source, out var copy));
        // A retain inside a callback is the explicit escape operation.
        return Engine.Owned(copy, track: false);
    }

    public ValueKind Kind()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var local = Engine.ImportLocal(scope, current);
            Engine.RequireOk(Native.LocalType(scope, local, out var kind));
            return kind;
        });
    }
    public bool Bool()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var local = Engine.ImportLocal(scope, current);
            Engine.RequireOk(Native.LocalToBool(scope, local, out var value));
            return value;
        });
    }
    public double Number()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var local = Engine.ImportLocal(scope, current);
            Engine.RequireOk(Native.LocalToNumber(scope, local, out var value));
            return value;
        });
    }
    [SuppressMessage("Naming", "CA1720", Justification = "Matches the JavaScript type converted by the public API.")]
    public string String()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope => Engine.LocalString(scope, Engine.ImportLocal(scope, current), json: false));
    }
    public string Json()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope => Engine.LocalString(scope, Engine.ImportLocal(scope, current), json: true));
    }

    public byte[] Bytes()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope => Engine.LocalBuffer(scope, Engine.ImportLocal(scope, current)));
    }

    public Value Get(string key) => Engine.WithUtf8(key, allowNul: false, text =>
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var local = Engine.ImportLocal(scope, current);
            var status = Native.LocalGet(scope, local, text, out var value, out var exception);
            return Engine.RetainLocalResult(scope, status, value, exception);
        });
    });

    public void Set(string key, Value value)
    {
        Engine.RequireSame(value);
        var current = RequireUsable();
        var valHandle = value.RequireUsable();
        Engine.WithUtf8(key, allowNul: false, text =>
        {
            Engine.RunTurn(scope =>
            {
                var targetLocal = Engine.ImportLocal(scope, current);
                var valueLocal = Engine.ImportLocal(scope, valHandle);
                var status = Native.LocalSet(scope, targetLocal, text, valueLocal, out var exception);
                Engine.CheckTurnResult(scope, status, exception);
                return 0;
            });
            return 0;
        });
    }

    public Value Call(Value? thisValue = null, IReadOnlyList<Value>? args = null)
    {
        var current = RequireUsable();
        if (thisValue is not null)
        {
            Engine.RequireSame(thisValue);
        }
        args ??= Array.Empty<Value>();
        var handles = new ulong[args.Count];
        for (var index = 0; index < handles.Length; index++)
        {
            Engine.RequireSame(args[index]);
            handles[index] = args[index].RequireUsable();
        }
        return Engine.RunTurn(scope =>
        {
            var fnLocal = Engine.ImportLocal(scope, current);
            var recvLocal = thisValue is not null ? Engine.ImportLocal(scope, thisValue.RequireUsable()) : TurnScope.Undefined;
            var localArgs = new ulong[handles.Length];
            for (var i = 0; i < handles.Length; i++)
            {
                localArgs[i] = Engine.ImportLocal(scope, handles[i]);
            }
            unsafe
            {
                fixed (ulong* pointer = localArgs)
                {
                    var status = Native.LocalCall(scope, fnLocal, recvLocal, (IntPtr)pointer, (nuint)localArgs.Length, out var value, out var exception);
                    return Engine.RetainLocalResult(scope, status, value, exception);
                }
            }
        });
    }

    public Value Construct(IReadOnlyList<Value>? args = null)
    {
        var current = RequireUsable();
        args ??= Array.Empty<Value>();
        var handles = new ulong[args.Count];
        for (var index = 0; index < handles.Length; index++)
        {
            Engine.RequireSame(args[index]);
            handles[index] = args[index].RequireUsable();
        }
        return Engine.RunTurn(scope =>
        {
            var fnLocal = Engine.ImportLocal(scope, current);
            var localArgs = new ulong[handles.Length];
            for (var i = 0; i < handles.Length; i++)
            {
                localArgs[i] = Engine.ImportLocal(scope, handles[i]);
            }
            unsafe
            {
                fixed (ulong* pointer = localArgs)
                {
                    var status = Native.LocalConstruct(scope, fnLocal, (IntPtr)pointer, (nuint)localArgs.Length, out var value, out var exception);
                    return Engine.RetainLocalResult(scope, status, value, exception);
                }
            }
        });
    }

    public bool Has(string key) => Engine.WithUtf8(key, allowNul: false, text =>
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var targetLocal = Engine.ImportLocal(scope, current);
            var status = Native.LocalHas(scope, targetLocal, text, out var found, out var exception);
            Engine.CheckTurnResult(scope, status, exception);
            return found;
        });
    });

    public bool Delete(string key) => Engine.WithUtf8(key, allowNul: false, text =>
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var targetLocal = Engine.ImportLocal(scope, current);
            var status = Native.LocalDelete(scope, targetLocal, text, out var deleted, out var exception);
            Engine.CheckTurnResult(scope, status, exception);
            return deleted;
        });
    });

    public Value Keys()
    {
        var current = RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var targetLocal = Engine.ImportLocal(scope, current);
            var status = Native.LocalKeys(scope, targetLocal, out var value, out var exception);
            return Engine.RetainLocalResult(scope, status, value, exception);
        });
    }

    public bool InstanceOf(Value constructor)
    {
        Engine.RequireSame(constructor);
        var current = RequireUsable();
        var ctorHandle = constructor.RequireUsable();
        return Engine.RunTurn(scope =>
        {
            var targetLocal = Engine.ImportLocal(scope, current);
            var ctorLocal = Engine.ImportLocal(scope, ctorHandle);
            var status = Native.LocalInstanceOf(scope, targetLocal, ctorLocal, out var result, out var exception);
            Engine.CheckTurnResult(scope, status, exception);
            return result;
        });
    }

    internal ulong RequireUsable()
    {
        if (ownership == ValueOwnership.ExpiredBorrowed)
        {
            throw new JsBayException(Status.StaleValue);
        }

        if (ownership == ValueOwnership.Closed || handle == 0)
        {
            throw new JsBayException(Status.StaleValue);
        }

        if (!Engine.IsOpen)
        {
            throw new JsBayException(Status.StaleValue);
        }

        Engine.RequireOpen();
        return handle;
    }
    internal void RequireOwnedForConsume()
    {
        if (ownership == ValueOwnership.Borrowed)
        {
            throw new JsBayException(Status.InvalidArgument);
        }

        if (ownership == ValueOwnership.ExpiredBorrowed || ownership == ValueOwnership.Closed || handle == 0)
        {
            throw new JsBayException(Status.StaleValue);
        }

        if (!Engine.IsOpen)
        {
            throw new JsBayException(Status.StaleValue);
        }

        Engine.RequireOpen();
    }
    internal ulong CopyForCallback()
    {
        var current = RequireUsable();
        Engine.RequireOk(Native.Retain(current, out var copy));
        return copy;
    }
    internal void InvalidateBorrowed()
    {
        if (ownership == ValueOwnership.Borrowed)
        {
            ownership = ValueOwnership.ExpiredBorrowed;
            handle = 0;
        }
    }
    internal void CloseFromScope()
    {
        if (ownership != ValueOwnership.Owned)
        {
            return;
        }

        if (Engine.IsOpen)
        {
            _ = Native.Release(handle);
        }
        handle = 0;
        ownership = ValueOwnership.Closed;
    }
}
