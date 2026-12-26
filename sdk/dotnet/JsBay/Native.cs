using System.Runtime.InteropServices;

namespace JsBay;

internal static class Native
{
    // Consumers package the platform-specific jsbay library beside their app.
    internal const string Library = "jsbay";

    [StructLayout(LayoutKind.Sequential)]
    internal readonly struct Utf8
    {
        internal readonly IntPtr Data;
        internal readonly nuint Length;
        internal Utf8(IntPtr data, nuint length)
        {
            Data = data;
            Length = length;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Bytes
    {
        internal IntPtr Data; internal nuint Length;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct EvaluateOptions
    {
        internal uint StructSize;
        internal Utf8 CacheDirectory;
        internal Utf8 CacheVersion;
        internal IntPtr CacheHit;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate int LocalCallback(ulong scope, IntPtr userData, ulong thisValue,
        nuint argc, IntPtr args, out ulong value, out ulong exception);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate Status LocalScopeCallback(ulong scope, IntPtr userData);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void HostFinalize(IntPtr userData);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void LoopTask(IntPtr taskData);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.I1)]
    internal delegate bool LoopSchedule(IntPtr userData, ulong delayMilliseconds, LoopTask task, IntPtr taskData);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void LoopCancel(IntPtr userData);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void SyncStart(ulong engine, IntPtr userData, ulong requestId,
        ulong thisValue, nuint argc, IntPtr args);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void SubmissionCallback(ulong engine, int status,
        IntPtr errorData, nuint errorLength, IntPtr userData);

    [StructLayout(LayoutKind.Sequential)]
    internal struct ShutdownStatusNative
    {
        internal int Phase;
        internal ulong RemainingMilliseconds;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ResourceLimitsNative
    {
        internal uint StructSize;
        internal nuint MaxTimers;
        internal nuint MaxTsfnHandles;
        internal nuint MaxPendingCalls;
        internal nuint MaxPendingBytes;
        internal nuint MaxPendingTasks;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ResourceUsageNative
    {
        internal uint StructSize;
        internal nuint Timers;
        internal nuint TsfnHandles;
        internal nuint PendingCalls;
        internal nuint NativeTasks;
        internal nuint ScriptTasks;
        internal nuint PendingBytes;
        internal nuint MaxTimers;
        internal nuint MaxTsfnHandles;
        internal nuint MaxPendingCalls;
        internal nuint MaxPendingBytes;
        internal nuint MaxPendingTasks;
    }


    [StructLayout(LayoutKind.Sequential)]
    internal struct EngineOptionsNative
    {
        internal uint StructSize;
        internal IntPtr LogHandler;
        internal IntPtr LogUserData;
        internal IntPtr Limits;
        internal ulong MaxHeapSize;
        internal int ExecutionPolicy;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct InstanceSnapshotNative
    {
        internal uint StructSize;
        internal ulong Engine;
        internal ulong OwnerThreadId;
        internal byte LoopMode;
        internal byte Flags;
        internal int AdmissionClass;
        internal nuint TimersReserved;
        internal nuint TimersRegistered;
        internal nuint ScriptTasksQueued;
        internal nuint NativeTasksQueued;
        internal nuint PendingBytes;
        internal nuint MaxTimers;
        internal nuint MaxPendingTasks;
        internal nuint MaxPendingBytes;
    }
    [StructLayout(LayoutKind.Sequential)]
    internal struct ResourceGlobalUsageNative
    {
        internal uint StructSize;
        internal nuint Timers;
        internal nuint TsfnHandles;
        internal nuint PendingCalls;
        internal nuint NativeTasks;
        internal nuint ScriptTasks;
        internal nuint PendingBytes;
        internal nuint MaxTimers;
        internal nuint MaxTsfnHandles;
        internal nuint MaxPendingCalls;
        internal nuint MaxNativeTasks;
        internal nuint MaxScriptTasks;
        internal nuint MaxPendingBytes;
        internal nuint FgHeadroomTimers;
        internal nuint FgHeadroomTsfnHandles;
        internal nuint FgHeadroomPendingCalls;
        internal nuint FgHeadroomNativeTasks;
        internal nuint FgHeadroomScriptTasks;
        internal nuint FgHeadroomPendingBytes;
        internal nuint BgEffectiveMaxTimers;
        internal nuint BgEffectiveMaxTsfnHandles;
        internal nuint BgEffectiveMaxPendingCalls;
        internal nuint BgEffectiveMaxNativeTasks;
        internal nuint BgEffectiveMaxScriptTasks;
        internal nuint BgEffectiveMaxPendingBytes;
    }

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_create")]
    internal static extern Status Create(IntPtr options, out ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_set_resource_limits")]
    internal static extern Status SetResourceLimits(ulong engine, in ResourceLimitsNative limits);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_get_resource_usage")]
    internal static extern Status GetResourceUsage(ulong engine, ref ResourceUsageNative usage);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_resource_global_usage")]
    internal static extern Status GlobalResourceUsage(ref ResourceGlobalUsageNative usage);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_destroy")]
    internal static extern Status Destroy(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_request_interrupt")]
    internal static extern Status RequestInterrupt(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_clear_interrupt")]
    internal static extern Status ClearInterrupt(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_set_execution_time_limit")]
    internal static extern Status SetExecutionTimeLimit(ulong engine, ulong millis);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_set_execution_budget")]
    internal static extern Status SetExecutionBudget(ulong engine, ulong millis);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_set_memory_limit")]
    internal static extern Status SetMemoryLimit(ulong engine, ulong bytes);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_cancel")]
    internal static extern Status Cancel(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_post_script")]
    internal static extern Status PostScript(ulong engine, Utf8 source, Utf8 filename, SubmissionCallback? callback, IntPtr userData);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_post_fence")]
    internal static extern Status PostFence(ulong engine, [MarshalAs(UnmanagedType.I1)] bool sealShutdown, SubmissionCallback? callback, IntPtr userData);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_begin_shutdown")]
    internal static extern Status BeginShutdown(ulong engine, ulong milliseconds);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_shutdown_status")]
    internal static extern Status GetShutdownStatus(ulong engine, out ShutdownStatusNative status);


    [StructLayout(LayoutKind.Sequential)]
    internal struct MemoryUsage
    {
        internal uint StructSize;
        internal ulong MallocCount;
        internal ulong MallocSize;
        internal ulong MallocLimit;
        internal ulong MemoryUsedCount;
        internal ulong MemoryUsedSize;
        internal ulong AtomCount;
        internal ulong AtomSize;
        internal ulong ObjCount;
        internal ulong ObjSize;
        internal ulong ShapeCount;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void EngineEventHandler(IntPtr eventPtr, IntPtr userData);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_get_memory_usage")]
    internal static extern Status GetMemoryUsage(ulong engine, ref MemoryUsage usage);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_run_gc")]
    internal static extern Status RunGc(ulong engine);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_set_event_handler")]
    internal static extern Status SetEventHandler(ulong engine, EngineEventHandler? handler, IntPtr userData);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_evaluate")]
    internal static extern Status Evaluate(ulong engine, Utf8 source, Utf8 filename, IntPtr options, out ulong value, out ulong exception);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_value_retain")]
    internal static extern Status Retain(ulong value, out ulong copy);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_value_release")]
    internal static extern Status Release(ulong value);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_free_bytes")]
    internal static extern void FreeBytes(Bytes bytes);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_with_turn")]
    internal static extern Status WithTurn(ulong engine, LocalScopeCallback callback, IntPtr userData);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_scope_mark")]
    internal static extern Status ScopeMark(ulong scope, out ulong outMark);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_scope_rewind")]
    internal static extern Status ScopeRewind(ulong scope, ulong mark);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_scope_escape")]
    internal static extern Status ScopeEscape(ulong scope, ulong value, out ulong outEscaped);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_import")]
    internal static extern Status LocalImport(ulong scope, ulong value, out ulong outLocal);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_retain")]
    internal static extern Status LocalRetain(ulong scope, ulong value, out ulong outValue);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_global")]
    internal static extern Status LocalGlobal(ulong scope, out ulong outGlobal);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_evaluate")]
    internal static extern Status LocalEvaluate(ulong scope, Utf8 source, Utf8 filename, IntPtr options, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_new_object")]
    internal static extern Status LocalNewObject(ulong scope, out ulong outObject);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_new_array")]
    internal static extern Status LocalNewArray(ulong scope, out ulong outArray);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_new_string")]
    internal static extern Status LocalNewString(ulong scope, Utf8 input, out ulong outLocal);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_new_error")]
    internal static extern Status LocalNewError(ulong scope, Utf8 message, out ulong outLocal);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_new_json")]
    internal static extern Status LocalNewJson(ulong scope, Utf8 input, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_new_array_buffer")]
    internal static extern Status LocalNewArrayBuffer(ulong scope, IntPtr data, nuint len, out ulong outValue);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_type")]
    internal static extern Status LocalType(ulong scope, ulong value, out ValueKind outKind);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_to_bool")]
    internal static extern Status LocalToBool(ulong scope, ulong value, [MarshalAs(UnmanagedType.I1)] out bool outValue);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_to_number")]
    internal static extern Status LocalToNumber(ulong scope, ulong value, out double outValue);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_to_utf8_into")]
    internal static extern Status LocalToUtf8Into(ulong scope, ulong value, IntPtr dst, nuint capacity, out nuint outLen, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_to_json_into")]
    internal static extern Status LocalToJsonInto(ulong scope, ulong value, IntPtr dst, nuint capacity, out nuint outLen, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_copy_buffer_into")]
    internal static extern Status LocalCopyBufferInto(ulong scope, ulong value, IntPtr dst, nuint capacity, out nuint outLen, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_key_create")]
    internal static extern Status KeyCreate(ulong engine, Utf8 name, out ulong outKey);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_key_release")]
    internal static extern Status KeyRelease(ulong key);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_get_key")]
    internal static extern Status LocalGetKey(ulong scope, ulong obj, ulong key, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_set_key")]
    internal static extern Status LocalSetKey(ulong scope, ulong obj, ulong key, ulong value, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_has_key")]
    internal static extern Status LocalHasKey(ulong scope, ulong obj, ulong key, [MarshalAs(UnmanagedType.I1)] out bool outHas, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_delete_key")]
    internal static extern Status LocalDeleteKey(ulong scope, ulong obj, ulong key, [MarshalAs(UnmanagedType.I1)] out bool outDeleted, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_get")]
    internal static extern Status LocalGet(ulong scope, ulong obj, Utf8 key, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_set")]
    internal static extern Status LocalSet(ulong scope, ulong obj, Utf8 key, ulong value, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_has")]
    internal static extern Status LocalHas(ulong scope, ulong obj, Utf8 key, [MarshalAs(UnmanagedType.I1)] out bool outHas, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_delete")]
    internal static extern Status LocalDelete(ulong scope, ulong obj, Utf8 key, [MarshalAs(UnmanagedType.I1)] out bool outDeleted, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_get_index")]
    internal static extern Status LocalGetIndex(ulong scope, ulong obj, uint index, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_set_index")]
    internal static extern Status LocalSetIndex(ulong scope, ulong obj, uint index, ulong value, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_keys")]
    internal static extern Status LocalKeys(ulong scope, ulong obj, out ulong outArray, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_instance_of")]
    internal static extern Status LocalInstanceOf(ulong scope, ulong value, ulong constructor, [MarshalAs(UnmanagedType.I1)] out bool outResult, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_call")]
    internal static extern Status LocalCall(ulong scope, ulong function, ulong thisValue, IntPtr args, nuint argc, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_call_0")]
    internal static extern Status LocalCall0(ulong scope, ulong function, ulong thisValue, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_call_1")]
    internal static extern Status LocalCall1(ulong scope, ulong function, ulong thisValue, ulong a0, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_call_2")]
    internal static extern Status LocalCall2(ulong scope, ulong function, ulong thisValue, ulong a0, ulong a1, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_call_with_flags")]
    internal static extern Status LocalCallWithFlags(ulong scope, ulong function, ulong thisValue, IntPtr args, nuint argc, uint callFlags, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_record_call_f64")]
    internal static extern Status LocalRecordCallF64(ulong scope, ulong function, ulong thisValue, IntPtr keys, IntPtr values, nuint fieldCount, uint callFlags, out double outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_record_call_many_f64")]
    internal static extern Status LocalRecordCallManyF64(ulong scope, ulong function, ulong thisValue, IntPtr keys, nuint fieldCount, IntPtr values, nuint runCount, nuint f64Stride, uint callFlags, out double outLast, out nuint outCompleted, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_call_many_f64")]
    internal static extern Status LocalCallManyF64(ulong scope, ulong function, ulong thisValue, IntPtr args, nuint callCount, nuint argcPerCall, uint callFlags, out double outLast, out nuint outCompleted, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_local_construct")]
    internal static extern Status LocalConstruct(ulong scope, ulong function, IntPtr args, nuint argc, out ulong outValue, out ulong outException);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_bind_local")]
    internal static extern Status BindLocal(ulong engine, Utf8 name, LocalCallback callback, IntPtr userData, HostFinalize finalize, out ulong function, out ulong exception);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_bind_sync")]
    internal static extern Status BindSync(ulong engine, Utf8 name, SyncStart start, IntPtr userData,
        HostFinalize finalize, ulong timeoutMilliseconds, out ulong function, out ulong exception);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_sync_complete")]
    internal static extern Status SyncComplete(ulong requestId, Status outcome, int kind, Utf8 data);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_attach_loop")]
    internal static extern Status AttachLoop(ulong engine, LoopSchedule schedule, LoopCancel cancel, IntPtr userData);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_detach_loop")]
    internal static extern Status DetachLoop(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_loop_status")]
    internal static extern Status LoopStatus(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_run_loop")]
    internal static extern Status RunLoop(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_stop_loop")]
    internal static extern Status StopLoop(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_suspend")]
    internal static extern Status SuspendLoop(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_resume")]
    internal static extern Status ResumeLoop(ulong engine);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_is_suspended")]
    internal static extern Status IsSuspended(ulong engine, [MarshalAs(UnmanagedType.I1)] out bool suspended);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_set_admission_class")]
    internal static extern Status SetAdmissionClass(ulong engine, int cls);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_get_admission_class")]
    internal static extern Status GetAdmissionClass(ulong engine, out int cls);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_list")]
    internal static extern Status ListEngines(IntPtr outEngines, nuint cap, out nuint outCount);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_snapshot")]
    internal static extern Status SnapshotEngine(ulong engine, ref InstanceSnapshotNative snap);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_inspector_start")]
    internal static extern Status StartInspector(ulong engine, ushort port, out ushort actualPort);
    [DllImport(Library, CallingConvention = CallingConvention.Cdecl, EntryPoint = "jsbay_engine_inspector_stop")]
    internal static extern Status StopInspector(ulong engine);
}
