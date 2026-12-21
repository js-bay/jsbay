using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace JsBay;

/// <summary>
/// A synchronous js-bay engine. The creating thread owns every operation except
/// <see cref="RequestInterrupt"/>; this class deliberately does not create a thread.
/// </summary>
public sealed class Engine : IDisposable
{
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);
    private static readonly UTF8Encoding ReplacementUtf8 = new(false, false);
    private const string UndecodableSubmissionDiagnostic = "Submission diagnostic could not be decoded.";
    private readonly int ownerThreadId = Environment.CurrentManagedThreadId;
    private readonly object lifetime = new();
    private readonly ulong generation;
    private readonly List<CallbackScope> callbackScopes = [];
    private bool open = true;
    private IntPtr loopBinding;
    private static readonly Native.LoopSchedule LoopScheduleEntry = ScheduleLoopTask;
    private static readonly Native.LoopCancel LoopCancelEntry = CancelLoopTask;
    private static readonly Native.SubmissionCallback SubmissionEntry = CompleteSubmission;

#if JSBAY_TEST_HOOKS
    internal static int TestCallbackSetupFailureStep
    {
        get; set;
    }

    [SuppressMessage("Usage", "CA2201", Justification = "Test-only fault injection verifies out-of-memory containment at the C ABI boundary.")]
    private static void TestCallbackSetupStep(ref int step)
    {
        if (TestCallbackSetupFailureStep == ++step)
        {
            throw new OutOfMemoryException("Injected callback setup failure.");
        }
    }

    internal static Action<bool>? TestLoopStatusBeforeNativeQuery
    {
        get; set;
    }
#endif

    public int Id
    {
        get;
    }

    public Engine(int id) : this(id, null)
    {
    }

    public Engine(int id, ResourceLimits? limits)
    {
        Id = id;
        bool created;
        if (limits is null)
        {
            created = Native.Create(id, IntPtr.Zero, IntPtr.Zero);
        }
        else
        {
            var nativeLimits = ToNative(limits);
            created = Native.CreateWithLimits(id, IntPtr.Zero, IntPtr.Zero, in nativeLimits);
        }
        if (!created)
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        var snapshot = TrySnapshot(id);
        if (snapshot is null)
        {
            Native.Destroy(id);
            throw new JsBayException(Status.InstanceNotFound);
        }
        generation = snapshot.Generation;

        var context = SynchronizationContext.Current;
        if (SupportsOwnerDispatch(context))
        {
            var binding = new LoopBinding(Id, context!, ownerThreadId);
            loopBinding = GCHandle.ToIntPtr(GCHandle.Alloc(binding));
            var status = Native.AttachLoop(Id, LoopScheduleEntry, LoopCancelEntry, loopBinding);
            if (status != Status.Ok)
            {
                GCHandle.FromIntPtr(loopBinding).Free();
                loopBinding = IntPtr.Zero;
                Native.Destroy(Id);
                throw new JsBayException(status);
            }
        }
    }

    public void Dispose() => Close();

    public void Close()
    {
        RequireOwner();
        if (!IsOpen)
        {
            return;
        }

        DetachLoop();
        lock (lifetime)
        {
            if (!open)
            {
                return;
            }

            open = false;
            Native.Destroy(Id);
        }
    }

    public Value Evaluate(string source, string filename = "<eval>", CacheOptions? cache = null)
    {
        RequireOpen();
        return WithUtf8(source, allowNul: true, sourceText => WithUtf8(filename, allowNul: false, filenameText =>
        {
            ulong value = 0, exception = 0;
            if (cache is null)
            {
                return ValueResult(Native.Evaluate(Id, sourceText, filenameText, IntPtr.Zero, out value, out exception), value, exception);
            }

            cache.DidHit = false;
            return WithUtf8(cache.Directory, allowNul: false, directory => WithUtf8(cache.Version, allowNul: false, version =>
            {
                unsafe
                {
                    var cacheHit = false;
                    var options = new Native.EvaluateOptions
                    {
                        StructSize = (uint)Marshal.SizeOf<Native.EvaluateOptions>(),
                        CacheDirectory = directory,
                        CacheVersion = version,
                    };
                    options.CacheHit = (IntPtr)(&cacheHit);
                    var status = Native.Evaluate(Id, sourceText, filenameText, (IntPtr)(&options), out value, out exception);
                    cache.DidHit = cacheHit;
                    return ValueResult(status, value, exception);
                }
            }));
        }));
    }

    public Value Global() => RunTurn(scope =>
    {
        RequireOk(Native.LocalGlobal(scope, out var local));
        return RetainLocal(scope, local);
    });
    public Value Undefined() => RunTurn(scope => RetainLocal(scope, TurnScope.Undefined));
    public Value Null() => RunTurn(scope => RetainLocal(scope, TurnScope.Null));
    public Value Bool(bool input) => RunTurn(scope => RetainLocal(scope, TurnScope.Bool(input)));
    public Value Number(double input) => RunTurn(scope => RetainLocal(scope, TurnScope.Number(input)));
    [SuppressMessage("Naming", "CA1720", Justification = "Matches the JavaScript type represented by the public API.")]
    public Value Object() => RunTurn(scope =>
    {
        RequireOk(Native.LocalNewObject(scope, out var local));
        return RetainLocal(scope, local);
    });
    public Value Array() => RunTurn(scope =>
    {
        RequireOk(Native.LocalNewArray(scope, out var local));
        return RetainLocal(scope, local);
    });
    [SuppressMessage("Naming", "CA1720", Justification = "Matches the JavaScript type represented by the public API.")]
    public Value String(string input) => WithUtf8(input, allowNul: true, text => RunTurn(scope =>
    {
        RequireOk(Native.LocalNewString(scope, text, out var local));
        return RetainLocal(scope, local);
    }));
    public Value Error(string message) => WithUtf8(message, allowNul: true, text => RunTurn(scope =>
    {
        RequireOk(Native.LocalNewError(scope, text, out var local));
        return RetainLocal(scope, local);
    }));

    public Value Json(string input)
    {
        RequireOpen();
        return WithUtf8(input, allowNul: true, text => RunTurn(scope =>
        {
            var status = Native.LocalNewJson(scope, text, out var value, out var exception);
            return RetainLocalResult(scope, status, value, exception);
        }));
    }

    public Value ArrayBuffer(ReadOnlySpan<byte> input)
    {
        RequireOpen();
        unsafe
        {
            fixed (byte* bytes = input)
            {
                var ptr = (IntPtr)bytes;
                var len = (nuint)input.Length;
                return RunTurn(scope =>
                {
                    var status = Native.LocalNewArrayBuffer(scope, ptr, len, out var value);
                    RequireOk(status);
                    return RetainLocal(scope, value);
                });
            }
        }
    }

    public PropertyKey CreateKey(string name)
    {
        RequireOpen();
        return WithUtf8(name, allowNul: false, text =>
        {
            RequireOk(Native.KeyCreate(Id, text, out var rawKey));
            return new PropertyKey(this, rawKey);
        });
    }

    public PreparedPlan PreparePlan(ReadOnlySpan<BatchOp> ops, uint flags = 0)
    {
        RequireOpen();
        if (ops.IsEmpty || ops.Length > 4096)
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        unsafe
        {
            Native.BatchOp* ptr;
            Native.BatchOp* heapPtr = null;
            var stackBuf = stackalloc Native.BatchOp[32];
            if (ops.Length <= 32)
            {
                ptr = stackBuf;
            }
            else
            {
                heapPtr = (Native.BatchOp*)NativeMemory.Alloc((nuint)ops.Length, (nuint)sizeof(Native.BatchOp));
                ptr = heapPtr;
            }
            try
            {
                for (var i = 0; i < ops.Length; i++)
                {
                    var op = ops[i];
                    var keyHandle = op.Key is null ? 0UL : op.Key.RequireUsableOwnerless(this);
                    ptr[i] = new Native.BatchOp
                    {
                        Opcode = op.Opcode,
                        Argc = op.Argc,
                        RegMask = op.RegMask,
                        Flags = op.Flags,
                        Aux = op.Aux,
                        DstReg = op.DstReg,
                        OutSlot = op.OutSlot,
                        Pad = 0,
                        Key = keyHandle,
                        Target = op.Target,
                        ThisOrVal = op.ThisOrVal,
                        Arg0 = op.Arg0,
                        Arg1 = op.Arg1,
                        Arg2 = op.Arg2,
                        Arg3 = op.Arg3,
                    };
                }
                RequireOk(Native.PlanPrepare(Id, (IntPtr)ptr, (nuint)ops.Length, flags, out var rawPlan));
                return new PreparedPlan(this, rawPlan);
            }
            finally
            {
                if (heapPtr != null)
                {
                    NativeMemory.Free(heapPtr);
                }
            }
        }
    }

    public T WithTurn<T>(Func<TurnScope, T> action)
    {
        ArgumentNullException.ThrowIfNull(action);
        return RunTurn(scope =>
        {
            var turn = new TurnScope(this, scope);
            try
            {
                return action(turn);
            }
            finally
            {
                turn.Invalidate();
            }
        });
    }

    public void WithTurn(Action<TurnScope> action)
    {
        ArgumentNullException.ThrowIfNull(action);
        WithTurn(turn =>
        {
            action(turn);
            return 0;
        });
    }

    public Value BindLocal(string name, LocalCallback callback)
    {
        ArgumentNullException.ThrowIfNull(callback);
        RequireOpen();
        return WithUtf8(name, allowNul: false, text =>
        {
            var binding = new LocalBinding(this, callback);
            var userData = GCHandle.ToIntPtr(GCHandle.Alloc(binding));
            try
            {
                var status = Native.BindLocal(Id, text, LocalBinding.CallbackEntry, userData, LocalBinding.FinalizeEntry, out var function, out var exception);
                return ValueResult(status, function, exception);
            }
            catch
            {
                GCHandle.FromIntPtr(userData).Free();
                throw;
            }
        });
    }

    public Value Bind(string name, NativeCallback callback)
    {
        ArgumentNullException.ThrowIfNull(callback);
        RequireOpen();
        return WithUtf8(name, allowNul: false, text =>
        {
            var binding = new Binding(this, callback);
            var userData = GCHandle.ToIntPtr(GCHandle.Alloc(binding));
            try
            {
                var status = Native.BindLocal(Id, text, Binding.CallbackEntry, userData, Binding.FinalizeEntry, out var function, out var exception);
                return ValueResult(status, function, exception);
            }
            catch
            {
                GCHandle.FromIntPtr(userData).Free();
                throw;
            }
        });
    }

    /// <summary>
    /// Publishes a function whose host operation completes on another thread, while JavaScript waits for a typed payload
    /// (<see cref="SyncPayloadKind.Utf8String"/>, <see cref="SyncPayloadKind.Bytes"/>, or explicit <see cref="SyncPayloadKind.Json"/>).
    /// Complete with <see cref="SyncCompletion.ResolveString"/>, <see cref="SyncCompletion.ResolveBytes"/>, or <see cref="SyncCompletion.Reject"/>.
    /// The starter must return promptly and must not keep its <see cref="SyncCall"/> values.
    /// </summary>
    public Value BindSync(string name, TimeSpan timeout, SyncStarter starter)
    {
        ArgumentNullException.ThrowIfNull(starter);
        RequireOpen();
        var timeoutMilliseconds = timeout.Ticks / TimeSpan.TicksPerMillisecond;
        if (timeoutMilliseconds <= 0)
        {
            throw new JsBayException(Status.InvalidArgument);
        }

        return WithUtf8(name, allowNul: false, text =>
        {
            var binding = new SyncBinding(this, starter);
            var userData = GCHandle.ToIntPtr(GCHandle.Alloc(binding));
            try
            {
                var status = Native.BindSync(Id, text, SyncBinding.StartEntry, userData, SyncBinding.FinalizeEntry,
                    checked((ulong)timeoutMilliseconds), out var function, out var exception);
                return ValueResult(status, function, exception);
            }
            catch
            {
                GCHandle.FromIntPtr(userData).Free();
                throw;
            }
        });
    }

    /// <summary>Runs the loop on its creating thread until <see cref="StopLoop"/> is called. Use this when construction did not have a SynchronizationContext.</summary>
    public void RunLoop()
    {
        RequireOpen();
        if (loopBinding != IntPtr.Zero)
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        var status = Native.RunLoop(Id);
        if (status != Status.Ok)
        {
            throw new JsBayException(status);
        }
    }

    /// <summary>May be called from any thread, including a native callback. While a SynchronizationContext drives the loop, this stops that automatic driving until the engine is closed.</summary>
    public bool StopLoop()
    {
        lock (lifetime)
        {
            return open && Native.StopLoop(Id);
        }
    }

    /// <summary>Keep-alive pause for multi-runtime Hide. Cancels pending schedules without detaching or clearing timers/VM state. May be called from any thread.</summary>
    public bool SuspendLoop()
    {
        lock (lifetime)
        {
            return open && Native.SuspendLoop(Id);
        }
    }

    /// <summary>Resume after <see cref="SuspendLoop"/>. Does not recreate the engine. May be called from any thread.</summary>
    public bool ResumeLoop()
    {
        lock (lifetime)
        {
            return open && Native.ResumeLoop(Id);
        }
    }

    public enum AdmissionClass
    {
        Foreground = 0,
        Background = 1,
    }

    /// <summary>Future admissions only. Pair Hide→Background and Show→Foreground with Suspend/Resume.</summary>
    public bool SetAdmissionClass(AdmissionClass cls)
    {
        RequireOpen();
        return Native.SetAdmissionClass(Id, (int)cls);
    }

    public AdmissionClass GetAdmissionClass()
    {
        RequireOpen();
        return Native.GetAdmissionClass(Id, out var cls) ? (AdmissionClass)cls : AdmissionClass.Foreground;
    }

    public bool IsSuspended()
    {
        lock (lifetime)
        {
            return open && Native.IsSuspended(Id);
        }
    }

    private static bool SupportsOwnerDispatch(SynchronizationContext? context) =>
        context is not null && context.GetType().GetMethod(nameof(SynchronizationContext.Post), [typeof(SendOrPostCallback), typeof(object)])?.DeclaringType != typeof(SynchronizationContext);

    private void DetachLoop()
    {
        if (loopBinding == IntPtr.Zero)
        {
            return;
        }
        var status = Native.DetachLoop(Id);
        if (status != Status.Ok)
        {
            throw new JsBayException(status);
        }
        var binding = GCHandle.FromIntPtr(loopBinding);
        ((LoopBinding)binding.Target!).Dispose();
        binding.Free();
        loopBinding = IntPtr.Zero;
    }

    private static bool ScheduleLoopTask(IntPtr userData, ulong delayMilliseconds, Native.LoopTask task, IntPtr taskData)
    {
        try
        {
            return ((LoopBinding)GCHandle.FromIntPtr(userData).Target!).Schedule(delayMilliseconds, task, taskData);
        }
        catch
        {
            return false;
        }
    }

    private static void CancelLoopTask(IntPtr userData)
    {
        try
        {
            ((LoopBinding)GCHandle.FromIntPtr(userData).Target!).Cancel();
        }
        catch { }
    }

    private sealed class LoopBinding : IDisposable
    {
        private readonly SynchronizationContext context;
        private readonly int ownerThreadId;
        private readonly object gate = new();
        private Timer? timer;
        private ulong generation;
        private bool active = true;
        private Status? failure;

        private readonly int id;

        internal LoopBinding(int id, SynchronizationContext context, int ownerThreadId)
        {
            this.id = id;
            this.context = context;
            this.ownerThreadId = ownerThreadId;
        }

        internal bool Schedule(ulong delayMilliseconds, Native.LoopTask task, IntPtr taskData)
        {
            lock (gate)
            {
                if (!active || failure is not null || delayMilliseconds > int.MaxValue)
                {
                    return false;
                }
                timer?.Dispose();
                var call = new LoopCall(this, ++generation, task, taskData);
                timer = new Timer(static state => ((LoopCall)state!).Post(), call, checked((int)delayMilliseconds), Timeout.Infinite);
                return true;
            }
        }

        /// <summary>Soft cancel: drop the pending timer only. Binding stays reusable for suspend/resume.</summary>
        internal void Cancel()
        {
            lock (gate)
            {
                ++generation;
                timer?.Dispose();
                timer = null;
            }
        }

        /// <summary>Hard teardown after detach/destroy.</summary>
        public void Dispose()
        {
            lock (gate)
            {
                active = false;
                ++generation;
                timer?.Dispose();
                timer = null;
            }
        }

        internal Status LoopStatus()
        {
            Status? savedFailure;
            lock (gate)
            {
                savedFailure = failure;
            }
            if (savedFailure is not null)
            {
                return savedFailure.Value;
            }
#if JSBAY_TEST_HOOKS
            TestLoopStatusBeforeNativeQuery?.Invoke(Monitor.IsEntered(gate));
#endif
            return Native.LoopStatus(id);
        }

        private void Fail(ulong expectedGeneration)
        {
            lock (gate)
            {
                if (active && generation == expectedGeneration)
                {
                    failure = Status.LoopFailed;
                    ++generation;
                    timer?.Dispose();
                    timer = null;
                }
            }
        }

        private sealed class LoopCall(LoopBinding binding, ulong generation, Native.LoopTask task, IntPtr taskData)
        {
            internal void Post()
            {
                lock (binding.gate)
                {
                    if (!binding.active || binding.failure is not null || binding.generation != generation)
                    {
                        return;
                    }
                }
                try
                {
                    binding.context.Post(static state => ((LoopCall)state!).Run(), this);
                }
                catch
                {
                    binding.Fail(generation);
                }
            }

            internal void Run()
            {
                lock (binding.gate)
                {
                    if (!binding.active || binding.failure is not null || binding.generation != generation)
                    {
                        return;
                    }
                }
                if (Environment.CurrentManagedThreadId != binding.ownerThreadId)
                {
                    binding.Fail(generation);
                    return;
                }
                var status = Native.LoopStatus(binding.id);
                if (status != Status.Ok)
                {
                    binding.Fail(generation);
                    return;
                }
                task(taskData);
                lock (binding.gate)
                {
                    if (!binding.active)
                    {
                        return;
                    }
                }
                status = Native.LoopStatus(binding.id);
                if (status != Status.Ok)
                {
                    binding.Fail(generation);
                }
            }
        }
    }

    /// <summary>May be called from a thread other than the owner thread.</summary>
    public bool RequestInterrupt()
    {
        lock (lifetime)
        {
            return open && Native.RequestInterrupt(Id);
        }
    }

    public bool ClearInterrupt()
    {
        RequireOpen();
        return Native.ClearInterrupt(Id);
    }
    public bool SetExecutionTimeLimit(ulong milliseconds)
    {
        RequireOpen();
        return Native.SetExecutionTimeLimit(Id, milliseconds);
    }
    public bool SetExecutionBudget(ulong milliseconds)
    {
        RequireOpen();
        return Native.SetExecutionBudget(Id, milliseconds);
    }
    public bool SetMemoryLimit(ulong bytes)
    {
        RequireOpen();
        return Native.SetMemoryLimit(Id, bytes);
    }

    /// <summary>Submits source to the core FIFO. An accepted callback runs once after its checkpoint.</summary>
    public bool PostScript(string source, string filename = "<submission>", Action<SubmissionResult>? completion = null)
    {
        RequireOpen();
        return WithUtf8(source, allowNul: true, sourceText => WithUtf8(filename, allowNul: false, filenameText =>
            PostSubmission((callback, userData) => Native.PostScript(Id, generation, sourceText, filenameText, callback, userData), completion)));
    }

    /// <summary>Posts an ordered core fence. Sealing rejects later submissions after this fence is admitted.</summary>
    public bool PostFence(bool sealShutdown = false, Action<SubmissionResult>? completion = null)
    {
        RequireOpen();
        return PostSubmission((callback, userData) => Native.PostFence(Id, generation, sealShutdown, callback, userData), completion);
    }

    public bool BeginShutdown(ulong graceMilliseconds)
    {
        lock (lifetime)
        {
            return open && graceMilliseconds > 0 && Native.BeginShutdown(Id, generation, graceMilliseconds);
        }
    }

    public ShutdownStatus? GetShutdownStatus()
    {
        lock (lifetime)
        {
            if (!open || !Native.GetShutdownStatus(Id, generation, out var status))
            {
                return null;
            }

            return new ShutdownStatus((ShutdownPhase)status.Phase, status.RemainingMilliseconds);
        }
    }

    /// <summary>Generation-scoped cancellation that cannot affect a replacement engine using this ID.</summary>
    public bool Cancel()
    {
        lock (lifetime)
        {
            return open && Native.Cancel(Id, generation);
        }
    }

    private static bool PostSubmission(Func<Native.SubmissionCallback?, IntPtr, bool> submit, Action<SubmissionResult>? completion)
    {
        if (completion is null)
        {
            return submit(null, IntPtr.Zero);
        }

        var state = new SubmissionState(completion);
        var handle = GCHandle.Alloc(state);
        try
        {
            if (submit(SubmissionEntry, GCHandle.ToIntPtr(handle)))
            {
                return true;
            }

            handle.Free();
            return false;
        }
        catch
        {
            handle.Free();
            throw;
        }
    }

    private static void CompleteSubmission(int _, ulong __, int status, IntPtr errorData, nuint errorLength, IntPtr userData)
    {
        var handle = GCHandle.FromIntPtr(userData);
        try
        {
            var state = (SubmissionState)handle.Target!;
            if (Interlocked.Exchange(ref state.Completed, 1) != 0)
            {
                return;
            }

            string error;
            try
            {
                error = errorLength == 0 ? string.Empty : CopySubmissionError(errorData, errorLength);
            }
            catch
            {
                error = UndecodableSubmissionDiagnostic;
            }

            try
            {
                state.Completion(new SubmissionResult((SubmissionStatus)status, error));
            }
            catch { }
        }
        finally { handle.Free(); }
    }

    private static string CopySubmissionError(IntPtr data, nuint length)
    {
        var bytes = new byte[checked((int)length)];
        Marshal.Copy(data, bytes, 0, bytes.Length);
        return ReplacementUtf8.GetString(bytes);
    }

    private sealed class SubmissionState(Action<SubmissionResult> completion)
    {
        internal readonly Action<SubmissionResult> Completion = completion;
        internal int Completed;
    }

    public bool SetResourceLimits(ResourceLimits limits)
    {
        ArgumentNullException.ThrowIfNull(limits);
        RequireOpen();
        var nativeLimits = ToNative(limits);
        return Native.SetResourceLimits(Id, in nativeLimits);
    }

    public ResourceUsage GetResourceUsage()
    {
        RequireOpen();
        var usage = new Native.ResourceUsageNative { StructSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf<Native.ResourceUsageNative>() };
        if (!Native.GetResourceUsage(Id, ref usage))
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        return new ResourceUsage
        {
            Timers = usage.Timers,
            TsfnHandles = usage.TsfnHandles,
            PendingCalls = usage.PendingCalls,
            NativeTasks = usage.NativeTasks,
            ScriptTasks = usage.ScriptTasks,
            PendingBytes = usage.PendingBytes,
            Limits = new ResourceLimits
            {
                MaxTimers = usage.MaxTimers,
                MaxTsfnHandles = usage.MaxTsfnHandles,
                MaxPendingCalls = usage.MaxPendingCalls,
                MaxPendingBytes = usage.MaxPendingBytes,
                MaxPendingTasks = usage.MaxPendingTasks,
            },
        };
    }

    public static ResourceGlobalUsage GetGlobalResourceUsage()
    {
        var usage = new Native.ResourceGlobalUsageNative { StructSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf<Native.ResourceGlobalUsageNative>() };
        if (!Native.GlobalResourceUsage(ref usage))
        {
            throw new JsBayException(Status.InvalidArgument);
        }
        return new ResourceGlobalUsage
        {
            Timers = usage.Timers,
            TsfnHandles = usage.TsfnHandles,
            PendingCalls = usage.PendingCalls,
            NativeTasks = usage.NativeTasks,
            ScriptTasks = usage.ScriptTasks,
            PendingBytes = usage.PendingBytes,
            MaxTimers = usage.MaxTimers,
            MaxTsfnHandles = usage.MaxTsfnHandles,
            MaxPendingCalls = usage.MaxPendingCalls,
            MaxNativeTasks = usage.MaxNativeTasks,
            MaxScriptTasks = usage.MaxScriptTasks,
            MaxPendingBytes = usage.MaxPendingBytes,
            FgHeadroomTimers = usage.FgHeadroomTimers,
            FgHeadroomTsfnHandles = usage.FgHeadroomTsfnHandles,
            FgHeadroomPendingCalls = usage.FgHeadroomPendingCalls,
            FgHeadroomNativeTasks = usage.FgHeadroomNativeTasks,
            FgHeadroomScriptTasks = usage.FgHeadroomScriptTasks,
            FgHeadroomPendingBytes = usage.FgHeadroomPendingBytes,
            BgEffectiveMaxTimers = usage.BgEffectiveMaxTimers,
            BgEffectiveMaxTsfnHandles = usage.BgEffectiveMaxTsfnHandles,
            BgEffectiveMaxPendingCalls = usage.BgEffectiveMaxPendingCalls,
            BgEffectiveMaxNativeTasks = usage.BgEffectiveMaxNativeTasks,
            BgEffectiveMaxScriptTasks = usage.BgEffectiveMaxScriptTasks,
            BgEffectiveMaxPendingBytes = usage.BgEffectiveMaxPendingBytes,
        };
    }

    /// <summary>Live non-teardown-pending instance ids (arbitrary order). Any thread.</summary>
    public static int[] ListEngines()
    {
        var need = Native.ListEngines(IntPtr.Zero, 0);
        if (need == 0)
        {
            return System.Array.Empty<int>();
        }
        var ids = new int[checked((int)need)];
        unsafe
        {
            fixed (int* p = ids)
            {
                var n = Native.ListEngines((IntPtr)p, (nuint)ids.Length);
                if (n < need)
                {
                    System.Array.Resize(ref ids, checked((int)n));
                }
                else if (n > need)
                {
                    // grew; one retry
                    ids = new int[checked((int)n)];
                    fixed (int* p2 = ids)
                    {
                        n = Native.ListEngines((IntPtr)p2, (nuint)ids.Length);
                        if (n < (nuint)ids.Length)
                        {
                            System.Array.Resize(ref ids, checked((int)n));
                        }
                    }
                }
            }
        }
        return ids;
    }

    /// <summary>Any-thread snapshot by id; null if missing or teardown-pending.</summary>
    public static InstanceSnapshot? TrySnapshot(int instanceId)
    {
        var snap = new Native.InstanceSnapshotNative { StructSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf<Native.InstanceSnapshotNative>() };
        if (!Native.SnapshotEngine(instanceId, ref snap))
        {
            return null;
        }
        return new InstanceSnapshot
        {
            InstanceId = snap.InstanceId,
            Generation = snap.Generation,
            OwnerThreadId = snap.OwnerThreadId,
            LoopMode = snap.LoopMode,
            Flags = snap.Flags,
            AdmissionClass = (AdmissionClass)snap.AdmissionClass,
            TimersReserved = snap.TimersReserved,
            TimersRegistered = snap.TimersRegistered,
            ScriptTasksQueued = snap.ScriptTasksQueued,
            NativeTasksQueued = snap.NativeTasksQueued,
            PendingBytes = snap.PendingBytes,
            MaxTimers = snap.MaxTimers,
            MaxPendingTasks = snap.MaxPendingTasks,
            MaxPendingBytes = snap.MaxPendingBytes,
        };
    }

    /// <summary>Any-thread snapshot of this engine; null if closed/tearing down.</summary>
    public InstanceSnapshot? TrySnapshot()
    {
        if (!open)
        {
            return null;
        }

        return TrySnapshot(Id);
    }


    private static Native.ResourceLimitsNative ToNative(ResourceLimits limits) => new()
    {
        StructSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf<Native.ResourceLimitsNative>(),
        MaxTimers = limits.MaxTimers,
        MaxTsfnHandles = limits.MaxTsfnHandles,
        MaxPendingCalls = limits.MaxPendingCalls,
        MaxPendingBytes = limits.MaxPendingBytes,
        MaxPendingTasks = limits.MaxPendingTasks,
    };
    public readonly record struct MemoryUsage(
        ulong MallocCount, ulong MallocSize, ulong MallocLimit,
        ulong MemoryUsedCount, ulong MemoryUsedSize,
        ulong AtomCount, ulong AtomSize,
        ulong ObjCount, ulong ObjSize, ulong ShapeCount);

    public MemoryUsage GetMemoryUsage()
    {
        RequireOpen();
        var raw = new Native.MemoryUsage { StructSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf<Native.MemoryUsage>() };
        if (!Native.GetMemoryUsage(Id, ref raw))
        {
            throw new JsBayException(Status.InstanceNotFound);
        }
        return new MemoryUsage(
            raw.MallocCount, raw.MallocSize, raw.MallocLimit,
            raw.MemoryUsedCount, raw.MemoryUsedSize,
            raw.AtomCount, raw.AtomSize,
            raw.ObjCount, raw.ObjSize, raw.ShapeCount);
    }

    public bool RunGc()
    {
        RequireOpen();
        return Native.RunGc(Id);
    }

    public delegate void EngineEventCallback(IntPtr eventPtr, IntPtr userData);

    private EngineEventCallback? eventHandlerKeepAlive;
    private Native.EngineEventHandler? eventHandlerNative;

    /// <summary>Owner-thread telemetry registration. Pass null to clear. Handler must not call Engine/Value APIs.</summary>
    public bool SetEventHandler(EngineEventCallback? handler, IntPtr userData = default)
    {
        RequireOpen();
        eventHandlerKeepAlive = handler;
        eventHandlerNative = handler == null ? null : new Native.EngineEventHandler(handler);
        return Native.SetEventHandler(Id, eventHandlerNative, userData);
    }

    /// <summary>
    /// Creates the engine on a thread-pool thread. The caller must install a
    /// <see cref="SynchronizationContext"/> (or use <see cref="RunLoop"/>) on that thread
    /// before relying on automatic timer scheduling. Prefer a dedicated owner thread for production.
    /// </summary>
    public static void CreateOnBackground(int id, Action<Engine> ready)
    {
        _ = Task.Run(() =>
        {
            using var engine = new Engine(id);
            ready(engine);
        });
    }

    public ushort? StartInspector(ushort port = 0)
    {
        RequireOpen();
        return Native.StartInspector(Id, port, out var actual) ? actual : null;
    }
    public void StopInspector()
    {
        RequireOpen();
        Native.StopInspector(Id);
    }

    /// <summary>Creates an exception which preserves the original JavaScript value.</summary>
    public JsException Exception(Value value)
    {
        RequireSame(value);
        return new JsException(value);
    }

    public delegate Value NativeCallback(Value thisValue, IReadOnlyList<Value> args);
    public delegate void SyncStarter(SyncCall call);
    private delegate Status SimpleNative(int id, out ulong value);

    public sealed class CacheOptions
    {
        public string Directory
        {
            get;
        }
        public string Version
        {
            get;
        }
        public bool DidHit
        {
            get; internal set;
        }
        public CacheOptions(string directory, string version)
        {
            Directory = directory ?? throw new ArgumentNullException(nameof(directory));
            Version = version ?? throw new ArgumentNullException(nameof(version));
        }
    }

    internal bool IsOpen
    {
        get
        {
            lock (lifetime)
            {
                return open;
            }
        }
    }
    private void ThrowIfDisposed()
    {
        ObjectDisposedException.ThrowIf(!IsOpen, this);
    }

    internal void RequireOwner()
    {
        if (Environment.CurrentManagedThreadId != ownerThreadId)
        {
            throw new JsBayException(Status.WrongThread);
        }
    }
    internal void RequireOpen()
    {
        RequireOwner();
        if (!IsOpen)
        {
            throw new JsBayException(Status.InstanceNotFound);
        }
        var loopStatus = loopBinding == IntPtr.Zero ? Native.LoopStatus(Id) : ((LoopBinding)GCHandle.FromIntPtr(loopBinding).Target!).LoopStatus();
        if (loopStatus != Status.Ok)
        {
            throw new JsBayException(loopStatus);
        }
    }
    internal void RequireSame(Value value)
    {
        ArgumentNullException.ThrowIfNull(value);
        if (!ReferenceEquals(value.Engine, this))
        {
            throw new JsBayException(Status.StaleValue);
        }

        value.RequireUsable();
    }
    internal static void RequireOk(Status status)
    {
        if (status != Status.Ok)
        {
            throw new JsBayException(status);
        }
    }
    internal Value Owned(ulong handle, bool track = true)
    {
        if (handle == 0)
        {
            throw new JsBayException(Status.InvalidArgument, "js-bay returned an invalid value handle.");
        }

        var value = new Value(this, handle, ValueOwnership.Owned);
        if (track && callbackScopes.Count != 0)
        {
            callbackScopes[^1].Owned.Add(value);
        }

        return value;
    }
    internal Value ValueResult(Status status, ulong value, ulong exception)
    {
        if (status == Status.Ok && value != 0 && exception == 0)
        {
            return Owned(value);
        }

        if (status == Status.Exception && value == 0 && exception != 0)
        {
            throw new JsException(Owned(exception));
        }

        throw new JsBayException(status);
    }
    internal void VoidResult(Status status, ulong exception)
    {
        if (status == Status.Ok && exception == 0)
        {
            return;
        }

        if (status == Status.Exception && exception != 0)
        {
            throw new JsException(Owned(exception));
        }

        throw new JsBayException(status);
    }

    internal static ulong ImportLocal(ulong scope, ulong persistent)
    {
        RequireOk(Native.LocalImport(scope, persistent, out var local));
        return local;
    }

    internal Value RetainLocal(ulong scope, ulong local)
    {
        RequireOk(Native.LocalRetain(scope, local, out var persistent));
        return Owned(persistent);
    }

    internal void CheckTurnResult(ulong scope, Status status, ulong exception)
    {
        if (status == Status.Ok && exception == 0)
        {
            return;
        }
        if (status == Status.Exception && exception != 0)
        {
            RequireOk(Native.LocalRetain(scope, exception, out var persistent));
            throw new JsException(Owned(persistent));
        }
        throw new JsBayException(status);
    }

    internal Value RetainLocalResult(ulong scope, Status status, ulong localValue, ulong exception)
    {
        CheckTurnResult(scope, status, exception);
        return RetainLocal(scope, localValue);
    }

    internal delegate Status LocalBytesInto(ulong scope, ulong value, IntPtr dst, nuint capacity, out nuint outLen, out ulong outException);

    internal byte[] ExtractLocalBytes(ulong scope, ulong value, LocalBytesInto intoFn)
    {
        unsafe
        {
            byte* stack = stackalloc byte[4096];
            var status = intoFn(scope, value, (IntPtr)stack, 4096, out var needed, out var exception);
            if (status == Status.Ok && exception == 0)
            {
                return new ReadOnlySpan<byte>(stack, checked((int)needed)).ToArray();
            }
            if (status == Status.InvalidArgument && exception == 0 && needed > 4096)
            {
                var heap = new byte[checked((int)needed)];
                fixed (byte* heapPtr = heap)
                {
                    status = intoFn(scope, value, (IntPtr)heapPtr, (nuint)heap.Length, out var exact, out exception);
                    CheckTurnResult(scope, status, exception);
                    return (int)exact == heap.Length ? heap : heap.AsSpan(0, checked((int)exact)).ToArray();
                }
            }
            CheckTurnResult(scope, status, exception);
            return System.Array.Empty<byte>();
        }
    }

    internal string LocalString(ulong scope, ulong value, bool json)
    {
        var bytes = ExtractLocalBytes(scope, value, json ? Native.LocalToJsonInto : Native.LocalToUtf8Into);
        try
        {
            return StrictUtf8.GetString(bytes);
        }
        catch (DecoderFallbackException)
        {
            throw new JsBayException(Status.InvalidArgument, "js-bay returned invalid UTF-8.");
        }
    }

    internal byte[] LocalBuffer(ulong scope, ulong value) => ExtractLocalBytes(scope, value, Native.LocalCopyBufferInto);

    private sealed class TurnBox
    {
        internal Action<ulong> Execute
        {
            get;
        }
        internal Exception? Failure;
        internal TurnBox(Action<ulong> execute) => Execute = execute;
    }

    private static readonly Native.LocalScopeCallback TurnTrampoline = RunTurnTrampoline;

    private static Status RunTurnTrampoline(ulong scope, IntPtr userData)
    {
        var box = (TurnBox)GCHandle.FromIntPtr(userData).Target!;
        try
        {
            box.Execute(scope);
        }
        catch (Exception ex)
        {
            box.Failure = ex;
        }
        return Status.Ok;
    }

    internal T RunTurn<T>(Func<ulong, T> action)
    {
        RequireOpen();
        T result = default!;
        var box = new TurnBox(scope => result = action(scope));
        var handle = GCHandle.Alloc(box);
        try
        {
            var status = Native.WithTurn(Id, TurnTrampoline, GCHandle.ToIntPtr(handle));
            if (box.Failure is not null)
            {
                throw box.Failure;
            }
            RequireOk(status);
            return result;
        }
        finally
        {
            handle.Free();
        }
    }

    internal T WithUtf8<T>(string text, bool allowNul, Func<Native.Utf8, T> action)
    {
        ArgumentNullException.ThrowIfNull(text);
        if (!allowNul && text.Contains('\0'))
        {
            throw new JsBayException(Status.InvalidArgument);
        }

        byte[] bytes;
        try
        {
            bytes = StrictUtf8.GetBytes(text);
        }
        catch (EncoderFallbackException) { throw new JsBayException(Status.InvalidArgument); }
        unsafe
        {
            fixed (byte* data = bytes)
            {
                return action(new Native.Utf8((IntPtr)data, (nuint)bytes.Length));
            }
        }
    }

    private static string SafeMessage(Exception error)
    {
        try
        {
            return error.Message;
        }
        catch { return "Native callback failed"; }
    }

    private sealed class CallbackScope
    {
        internal List<Value> Owned { get; } = [];
        internal List<Value> Borrowed { get; } = [];
        internal List<ulong> BorrowedHandles { get; } = [];
        internal void Close()
        {
            foreach (var value in Borrowed)
            {
                value.InvalidateBorrowed();
            }

            foreach (var handle in BorrowedHandles)
            {
                _ = Native.Release(handle);
            }

            for (var index = Owned.Count - 1; index >= 0; index--)
            {
                Owned[index].CloseFromScope();
            }
        }
    }

    private sealed class Binding
    {
        private readonly Engine engine;
        private readonly NativeCallback callback;
        internal Binding(Engine engine, NativeCallback callback)
        {
            this.engine = engine;
            this.callback = callback;
        }
        internal static readonly Native.LocalCallback CallbackEntry = Invoke;
        internal static readonly Native.HostFinalize FinalizeEntry = Finalize;

        private static int Invoke(ulong scopeRaw, IntPtr userData, ulong thisLocal, nuint argc, IntPtr args, out ulong result, out ulong exception)
        {
            result = 0;
            exception = 0;
            try
            {
                var binding = (Binding)GCHandle.FromIntPtr(userData).Target!;
                if (!binding.engine.IsOpen)
                {
                    return (int)Status.InstanceNotFound;
                }
#if JSBAY_TEST_HOOKS
                var setupStep = 0;
                TestCallbackSetupStep(ref setupStep);
#endif
                var scope = new CallbackScope();
                var pushed = false;
                try
                {
#if JSBAY_TEST_HOOKS
                    TestCallbackSetupStep(ref setupStep);
#endif
                    binding.engine.callbackScopes.Add(scope);
                    pushed = true;
                    RequireOk(Native.LocalRetain(scopeRaw, thisLocal, out var thisHandle));
                    scope.BorrowedHandles.Add(thisHandle);
                    var thisValue = new Value(binding.engine, thisHandle, ValueOwnership.Borrowed);
                    scope.Borrowed.Add(thisValue);
#if JSBAY_TEST_HOOKS
                    TestCallbackSetupStep(ref setupStep);
#endif
                    var values = new Value[checked((int)argc)];
                    unsafe
                    {
                        var locals = (ulong*)args;
                        for (var index = 0; index < values.Length; index++)
                        {
                            RequireOk(Native.LocalRetain(scopeRaw, locals[index], out var argHandle));
                            scope.BorrowedHandles.Add(argHandle);
                            values[index] = new Value(binding.engine, argHandle, ValueOwnership.Borrowed);
                            scope.Borrowed.Add(values[index]);
                        }
                    }
                    var returned = binding.callback(thisValue, values);
                    binding.engine.RequireSame(returned);
                    RequireOk(Native.LocalImport(scopeRaw, returned.RequireUsable(), out result));
                    return (int)Status.Ok;
                }
                catch (JsException error)
                {
                    try
                    {
                        binding.engine.RequireSame(error.Value);
                        RequireOk(Native.LocalImport(scopeRaw, error.Value.RequireUsable(), out exception));
                        return (int)Status.Exception;
                    }
                    catch (JsBayException status) { return (int)status.Status; }
                }
                catch (Exception error)
                {
                    try
                    {
                        var msg = SafeMessage(error);
                        ulong errOut = 0;
                        binding.engine.WithUtf8(msg, allowNul: true, text =>
                        {
                            RequireOk(Native.LocalNewError(scopeRaw, text, out errOut));
                            return 0;
                        });
                        exception = errOut;
                        return (int)Status.Exception;
                    }
                    catch (JsBayException status) { return (int)status.Status; }
                }
                finally
                {
                    if (pushed)
                    {
                        binding.engine.callbackScopes.RemoveAt(binding.engine.callbackScopes.Count - 1);
                    }

                    scope.Close();
                }
            }
            catch (OutOfMemoryException) { result = 0; exception = 0; return (int)Status.OutOfMemory; }
            catch { result = 0; exception = 0; return (int)Status.InvalidArgument; }
        }

        private static void Finalize(IntPtr userData)
        {
            if (userData != IntPtr.Zero)
            {
                GCHandle.FromIntPtr(userData).Free();
            }
        }
    }

    private sealed class LocalBinding
    {
        private readonly Engine engine;
        private readonly LocalCallback callback;
        internal LocalBinding(Engine engine, LocalCallback callback)
        {
            this.engine = engine;
            this.callback = callback;
        }
        internal static readonly Native.LocalCallback CallbackEntry = Invoke;
        internal static readonly Native.HostFinalize FinalizeEntry = Finalize;

        private static int Invoke(ulong scopeRaw, IntPtr userData, ulong thisLocal, nuint argc, IntPtr args, out ulong result, out ulong exception)
        {
            result = 0;
            exception = 0;
            try
            {
                var binding = (LocalBinding)GCHandle.FromIntPtr(userData).Target!;
                if (!binding.engine.IsOpen)
                {
                    return (int)Status.InstanceNotFound;
                }
                var turn = new TurnScope(binding.engine, scopeRaw);
                try
                {
                    unsafe
                    {
                        var span = new ReadOnlySpan<ulong>((void*)args, checked((int)argc));
                        result = binding.callback(turn, thisLocal, span);
                    }
                    return (int)Status.Ok;
                }
                catch (JsException error)
                {
                    try
                    {
                        binding.engine.RequireSame(error.Value);
                        RequireOk(Native.LocalImport(scopeRaw, error.Value.RequireUsable(), out exception));
                        return (int)Status.Exception;
                    }
                    catch (JsBayException status) { return (int)status.Status; }
                }
                catch (Exception error)
                {
                    try
                    {
                        var errText = SafeMessage(error);
                        ulong errOut = 0;
                        binding.engine.WithUtf8(errText, allowNul: true, text =>
                        {
                            RequireOk(Native.LocalNewError(scopeRaw, text, out errOut));
                            return 0;
                        });
                        exception = errOut;
                        return (int)Status.Exception;
                    }
                    catch (JsBayException status) { return (int)status.Status; }
                }
                finally
                {
                    turn.Invalidate();
                }
            }
            catch (OutOfMemoryException) { result = 0; exception = 0; return (int)Status.OutOfMemory; }
            catch { result = 0; exception = 0; return (int)Status.InvalidArgument; }
        }

        private static void Finalize(IntPtr userData)
        {
            if (userData != IntPtr.Zero)
            {
                GCHandle.FromIntPtr(userData).Free();
            }
        }
    }

    private sealed class SyncBinding
    {
        private readonly Engine engine;
        private readonly SyncStarter starter;
        internal SyncBinding(Engine engine, SyncStarter starter)
        {
            this.engine = engine;
            this.starter = starter;
        }
        internal static readonly Native.SyncStart StartEntry = Start;
        internal static readonly Native.HostFinalize FinalizeEntry = Finalize;

        private static void Start(int instanceId, IntPtr userData, ulong requestId, ulong thisHandle, nuint argc, IntPtr args)
        {
            try
            {
                var binding = (SyncBinding)GCHandle.FromIntPtr(userData).Target!;
                if (binding.engine.Id != instanceId || !binding.engine.IsOpen)
                {
                    return;
                }

                var completion = new SyncCompletion(requestId);
#if JSBAY_TEST_HOOKS
                var setupStep = 0;
                TestCallbackSetupStep(ref setupStep);
#endif
                var scope = new CallbackScope();
                var pushed = false;
                try
                {
#if JSBAY_TEST_HOOKS
                    TestCallbackSetupStep(ref setupStep);
#endif
                    binding.engine.callbackScopes.Add(scope);
                    pushed = true;
                    var thisValue = new Value(binding.engine, thisHandle, ValueOwnership.Borrowed);
                    scope.Borrowed.Add(thisValue);
#if JSBAY_TEST_HOOKS
                    TestCallbackSetupStep(ref setupStep);
#endif
                    var values = new Value[checked((int)argc)];
                    unsafe
                    {
                        var handles = (ulong*)args;
                        for (var index = 0; index < values.Length; index++)
                        {
                            values[index] = new Value(binding.engine, handles[index], ValueOwnership.Borrowed);
                            scope.Borrowed.Add(values[index]);
                        }
                    }
                    binding.starter(new SyncCall(thisValue, values, completion));
                }
                catch (Exception error) { completion.Reject(SafeMessage(error)); }
                finally
                {
                    if (pushed)
                    {
                        binding.engine.callbackScopes.RemoveAt(binding.engine.callbackScopes.Count - 1);
                    }

                    scope.Close();
                }
            }
            catch { try { _ = Native.RequestInterrupt(instanceId); } catch { } }
        }

        private static void Finalize(IntPtr userData)
        {
            if (userData != IntPtr.Zero)
            {
                GCHandle.FromIntPtr(userData).Free();
            }
        }
    }
}
