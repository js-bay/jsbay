//! Shared exception formatting and promise rejection tracking for QuickJS API backends.
//!
//! QuickJS fires JSHostPromiseRejectionTracker synchronously, including for `Promise.reject(x).catch(fn)` before the current job queue drains. We queue unhandled rejections and flush only after the outermost microtask drain. A `.catch` before flush cancels notification; a `.catch` after flush notifies once with `handled = true`.

const std = @import("std");
const sync = @import("wake_loop");
const exception_format = @import("exception_format.zig");

pub fn create(
    comptime c: type,
    comptime backend_mod: type,
    comptime runtime_control: type,
    comptime types: type,
    comptime inspector_exceptions: type,
    comptime is_handled_bool: bool,
    comptime check_uncatchable_error: bool,
) type {
    const qjs = c.qjs;
    const fmt = exception_format.create(c);

    return struct {
        pub const getAndFormatException = fmt.getAndFormatException;
        pub const formatExceptionValue = fmt.formatExceptionValue;
        pub const jsonStringify = fmt.jsonStringify;
        pub const valueToStringAlloc = fmt.valueToStringAlloc;
        pub const valueToString = fmt.valueToString;

        /// Host callback. `reason_ptr` / `reason_len` are valid only for the call.
        pub const RejectionTracker = *const fn (
            instance_id: i32,
            handled: bool,
            reason_ptr: [*]const u8,
            reason_len: usize,
            userdata: ?*anyopaque,
        ) callconv(.c) void;

        const Host = struct {
            func: RejectionTracker,
            userdata: ?*anyopaque,
        };

        /// The runtime receives borrowed values for the duration of dispatch. Uncaught exceptions have no promise.
        pub const ErrorObserver = struct {
            dispatch: *const fn (ErrorObserver, i32, types.ErrorKind, ?qjs.JSValue, qjs.JSValue) void,
            observer: types.ErrorObserver,
            userdata: ?*anyopaque,
        };

        const ObserverRegistration = enum { applied, out_of_memory };

        const Pending = struct {
            promise: qjs.JSValue,
            reason: qjs.JSValue,
        };

        var rejection_lock: sync.Mutex = .{};
        var hosts: ?std.AutoHashMap(i32, Host) = null;
        var error_observers: ?std.AutoHashMap(i32, ErrorObserver) = null;
        var installed_rts: ?std.AutoHashMap(*qjs.JSRuntime, u8) = null;
        var pending_by_instance: ?std.AutoHashMap(i32, std.ArrayList(Pending)) = null;
        var queued_rejection_count = std.atomic.Value(usize).init(0);

        pub fn hasAnyQueuedRejections() bool {
            return queued_rejection_count.load(.acquire) != 0;
        }

        /// Tracks flushing contexts on this thread. Frames live on active flush stacks, so nesting has no fixed limit.
        const FlushFrame = struct {
            ctx: ?*qjs.JSContext,
            previous: ?*const FlushFrame,
        };
        threadlocal var flush_head: ?*const FlushFrame = null;

        fn isFlushing(ctx: ?*qjs.JSContext) bool {
            var frame = flush_head;
            while (frame) |active| : (frame = active.previous) if (active.ctx == ctx) return true;
            return false;
        }

        /// Set while converting a rejection reason to text so nested `toString` / `Error` re-entry cannot recurse without bound.
        threadlocal var in_reason_text: bool = false;

        fn hostMap() *std.AutoHashMap(i32, Host) {
            if (hosts == null) hosts = std.AutoHashMap(i32, Host).init(std.heap.c_allocator);
            return &hosts.?;
        }

        fn errorObserverMap() *std.AutoHashMap(i32, ErrorObserver) {
            if (error_observers == null) error_observers = std.AutoHashMap(i32, ErrorObserver).init(std.heap.c_allocator);
            return &error_observers.?;
        }

        fn registerObserver(map: *std.AutoHashMap(i32, ErrorObserver), instance_id: i32, observer: ErrorObserver) ObserverRegistration {
            map.put(instance_id, observer) catch return .out_of_memory;
            return .applied;
        }

        fn runtimeMap() *std.AutoHashMap(*qjs.JSRuntime, u8) {
            if (installed_rts == null) installed_rts = std.AutoHashMap(*qjs.JSRuntime, u8).init(std.heap.c_allocator);
            return &installed_rts.?;
        }

        fn pendingMap() *std.AutoHashMap(i32, std.ArrayList(Pending)) {
            if (pending_by_instance == null) {
                pending_by_instance = std.AutoHashMap(i32, std.ArrayList(Pending)).init(std.heap.c_allocator);
            }
            return &pending_by_instance.?;
        }

        fn instanceIdFromCtx(ctx: ?*qjs.JSContext) i32 {
            const ptr = qjs.JS_GetContextOpaque(ctx);
            return @bitCast(@as(u32, @truncate(@intFromPtr(ptr))));
        }

        fn samePromise(a: qjs.JSValue, b: qjs.JSValue) bool {
            return c.jsIsObject(a) and c.jsIsObject(b) and c.jsValuePtr(a) == c.jsValuePtr(b);
        }

        fn copyHost(instance_id: i32) ?Host {
            rejection_lock.lock();
            defer rejection_lock.unlock();
            return hostMap().get(instance_id);
        }

        fn copyErrorObserver(instance_id: i32) ?ErrorObserver {
            rejection_lock.lock();
            defer rejection_lock.unlock();
            return errorObserverMap().get(instance_id);
        }

        fn dispatchError(instance_id: i32, kind: types.ErrorKind, promise: ?qjs.JSValue, value: qjs.JSValue) bool {
            // The runtime observer accepts primary-backend values. The C API rejects registration for packed instances.
            if (comptime !backend_mod.isQuickJsApiBackend(backend_mod.active_backend)) return true;
            if (runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) return false;
            if (runtime_control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| if (remaining == 0) return false;
            const target = copyErrorObserver(instance_id) orelse return true;
            target.dispatch(target, instance_id, kind, promise, value);
            return true;
        }

        /// Notify only the typed observer for an asynchronous uncaught exception. The caller retains ownership of `value`.
        pub fn reportAsyncUncaught(_: ?*qjs.JSContext, instance_id: i32, value: qjs.JSValue) void {
            if (runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) return;
            if (runtime_control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| if (remaining == 0) return;
            if (check_uncatchable_error and qjs.JS_IsUncatchableError(value)) return;
            _ = dispatchError(instance_id, .async_uncaught, null, value);
        }

        fn pushPending(ctx: ?*qjs.JSContext, instance_id: i32, promise: qjs.JSValue, reason: qjs.JSValue) void {
            rejection_lock.lock();
            const entry = pendingMap().getOrPut(instance_id) catch {
                rejection_lock.unlock();
                c.jsbay_qjs_JS_FreeValue(ctx, promise);
                c.jsbay_qjs_JS_FreeValue(ctx, reason);
                return;
            };
            const created = !entry.found_existing;
            if (created) entry.value_ptr.* = .empty;
            entry.value_ptr.append(std.heap.c_allocator, .{ .promise = promise, .reason = reason }) catch {
                if (created) {
                    var removed = pendingMap().fetchRemove(instance_id).?;
                    removed.value.deinit(std.heap.c_allocator);
                }
                rejection_lock.unlock();
                c.jsbay_qjs_JS_FreeValue(ctx, promise);
                c.jsbay_qjs_JS_FreeValue(ctx, reason);
                return;
            };
            _ = queued_rejection_count.fetchAdd(1, .release);
            rejection_lock.unlock();
        }

        fn takeMatch(instance_id: i32, promise: qjs.JSValue) ?Pending {
            rejection_lock.lock();
            defer rejection_lock.unlock();
            const queue = pendingMap().getPtr(instance_id) orelse return null;
            var i: usize = 0;
            while (i < queue.items.len) : (i += 1) {
                if (samePromise(queue.items[i].promise, promise)) {
                    const item = queue.swapRemove(i);
                    _ = queued_rejection_count.fetchSub(1, .release);
                    if (queue.items.len == 0) {
                        var removed = pendingMap().fetchRemove(instance_id).?;
                        removed.value.deinit(std.heap.c_allocator);
                    }
                    return item;
                }
            }
            return null;
        }

        fn takeInstanceQueue(instance_id: i32) ?std.ArrayList(Pending) {
            rejection_lock.lock();
            defer rejection_lock.unlock();
            const entry = pendingMap().fetchRemove(instance_id) orelse return null;
            _ = queued_rejection_count.fetchSub(entry.value.items.len, .release);
            return entry.value;
        }

        fn freePending(ctx: ?*qjs.JSContext, item: Pending) void {
            c.jsbay_qjs_JS_FreeValue(ctx, item.promise);
            c.jsbay_qjs_JS_FreeValue(ctx, item.reason);
        }

        fn freeQueue(ctx: ?*qjs.JSContext, queue: *std.ArrayList(Pending)) void {
            for (queue.items) |item| freePending(ctx, item);
            queue.deinit(std.heap.c_allocator);
            queue.* = .empty;
        }

        fn shouldDeferPendingRejections(instance_id: i32) bool {
            if (runtime_control.isInterruptRequested(instance_id) or runtime_control.isStopRequested(instance_id)) return true;
            return if (runtime_control.remainingEffectiveExecutionLimitMillis(instance_id)) |remaining| remaining == 0 else false;
        }

        fn restorePendingTail(ctx: ?*qjs.JSContext, instance_id: i32, queue: *std.ArrayList(Pending), start: usize) void {
            const tail_len = queue.items.len - start;
            std.mem.copyForwards(Pending, queue.items[0..tail_len], queue.items[start..]);
            queue.items.len = tail_len;
            while (takeInstanceQueue(instance_id)) |reentrant_value| {
                var reentrant = reentrant_value;
                freeQueue(ctx, &reentrant);
            }
            rejection_lock.lock();
            pendingMap().put(instance_id, queue.*) catch {
                rejection_lock.unlock();
                std.log.warn("dropping deferred promise rejections after allocation failure", .{});
                freeQueue(ctx, queue);
                return;
            };
            _ = queued_rejection_count.fetchAdd(tail_len, .release);
            queue.* = .empty;
            rejection_lock.unlock();
        }

        /// Drop a pending exception left by a microtask or by user code that threw while the reason was turned into text. `JS_GetException` yields `JS_UNINITIALIZED` when empty; that value must not be freed.
        pub fn clearPendingException(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            const exc = qjs.JS_GetException(ctx);
            if (c.jsValueTag(exc) != qjs.JS_TAG_UNINITIALIZED and !c.jsIsNull(exc)) {
                c.jsbay_qjs_JS_FreeValue(ctx, exc);
            }
        }

        const ReasonText = struct {
            bytes: []const u8,
            owned: bool,
        };

        fn reasonText(ctx: ?*qjs.JSContext, reason: qjs.JSValue) ReasonText {
            if (in_reason_text) return .{ .bytes = "", .owned = false };
            in_reason_text = true;
            defer in_reason_text = false;
            // Runs before the flag is cleared, so a finalizer that re-enters stays on the empty-text path.
            defer clearPendingException(ctx);

            var len: usize = 0;
            const ptr = qjs.JS_ToCStringLen(ctx, &len, reason) orelse {
                return .{ .bytes = "", .owned = false };
            };
            defer qjs.JS_FreeCString(ctx, ptr);
            const owned = std.heap.c_allocator.dupe(u8, ptr[0..len]) catch {
                return .{ .bytes = "", .owned = false };
            };
            return .{ .bytes = owned, .owned = true };
        }

        fn dispatch(ctx: ?*qjs.JSContext, instance_id: i32, handled: bool, promise: qjs.JSValue, reason: qjs.JSValue) void {
            const host = copyHost(instance_id);
            const observed = inspector_exceptions.isEnabled(instance_id);
            if (host == null and !observed) return;
            // The inspector rejection API accepts primary-backend values. Packed instances use the host text callback when registered.
            if (observed and comptime backend_mod.isQuickJsApiBackend(backend_mod.active_backend)) {
                inspector_exceptions.reportRejection(instance_id, promise, handled, reason);
            }
            if (host) |target| {
                const text = reasonText(ctx, reason);
                defer if (text.owned) std.heap.c_allocator.free(@constCast(text.bytes));
                const empty = [_]u8{0};
                const ptr: [*]const u8 = if (text.bytes.len == 0) &empty else text.bytes.ptr;
                target.func(instance_id, handled, ptr, text.bytes.len, target.userdata);
            }
        }

        const IsHandledArg = if (is_handled_bool) bool else c_int;

        fn onRejection(
            ctx: ?*qjs.JSContext,
            promise: qjs.JSValue,
            reason: qjs.JSValue,
            is_handled: IsHandledArg,
            _: ?*anyopaque,
        ) callconv(.c) void {
            const handled = if (is_handled_bool) is_handled else is_handled != 0;
            const id = instanceIdFromCtx(ctx);
            if (handled) {
                if (takeMatch(id, promise)) |item| {
                    // Caught before this turn's microtasks finished. Stay quiet.
                    freePending(ctx, item);
                    return;
                }
                dispatch(ctx, id, true, promise, reason);
                _ = dispatchError(id, .rejection_handled, promise, reason);
                return;
            }
            const kept_promise = c.jsbay_qjs_JS_DupValue(ctx, promise);
            const kept_reason = c.jsbay_qjs_JS_DupValue(ctx, reason);
            pushPending(ctx, id, kept_promise, kept_reason);
        }

        /// Install or clear the per-instance host callback. The QuickJS runtime hook is registered on first use. `tracker == null` drops the callback and any not-yet-reported rejections without notifying.
        pub fn setRejectionTracker(
            ctx: ?*qjs.JSContext,
            instance_id: i32,
            tracker: ?RejectionTracker,
            userdata: ?*anyopaque,
        ) void {
            ensureRejectionTracker(ctx);
            rejection_lock.lock();
            if (tracker) |func| {
                hostMap().put(instance_id, .{ .func = func, .userdata = userdata }) catch {};
                rejection_lock.unlock();
                return;
            }
            _ = hostMap().remove(instance_id);
            rejection_lock.unlock();
            if (inspector_exceptions.isEnabled(instance_id) or copyErrorObserver(instance_id) != null) return;
            while (takeInstanceQueue(instance_id)) |queue_value| {
                var queue = queue_value;
                freeQueue(ctx, &queue);
            }
        }

        pub fn setErrorObserver(ctx: ?*qjs.JSContext, instance_id: i32, observer: ?ErrorObserver) bool {
            if (observer != null and !ensureRejectionTrackerFallible(ctx)) return false;
            rejection_lock.lock();
            if (observer) |target| {
                if (registerObserver(errorObserverMap(), instance_id, target) == .out_of_memory) {
                    rejection_lock.unlock();
                    return false;
                }
            } else {
                _ = errorObserverMap().remove(instance_id);
            }
            rejection_lock.unlock();
            return true;
        }

        /// Install the runtime observer without replacing a host's per-instance tracker.
        pub fn ensureRejectionTracker(ctx: ?*qjs.JSContext) void {
            _ = ensureRejectionTrackerFallible(ctx);
        }

        fn ensureRejectionTrackerFallible(ctx: ?*qjs.JSContext) bool {
            const rt = qjs.JS_GetRuntime(ctx) orelse return false;
            rejection_lock.lock();
            defer rejection_lock.unlock();
            if (runtimeMap().contains(rt)) return true;
            runtimeMap().put(rt, 1) catch return false;
            qjs.JS_SetHostPromiseRejectionTracker(rt, &onRejection, null);
            return true;
        }

        /// Tell the host about rejections that survived this microtask drain.
        pub fn flushPendingRejections(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            if (!hasAnyQueuedRejections()) return;
            const id = instanceIdFromCtx(ctx);
            if (shouldDeferPendingRejections(id)) return;
            if (isFlushing(ctx)) return;
            var frame = FlushFrame{ .ctx = ctx, .previous = flush_head };
            flush_head = &frame;
            defer flush_head = frame.previous;

            clearPendingException(ctx);
            if (takeInstanceQueue(id)) |queued_value| {
                var queued = queued_value;
                defer queued.deinit(std.heap.c_allocator);
                var index: usize = 0;
                while (index < queued.items.len) : (index += 1) {
                    if (shouldDeferPendingRejections(id)) {
                        restorePendingTail(ctx, id, &queued, index);
                        return;
                    }
                    const item = queued.items[index];
                    if (!dispatchError(id, .unhandled_rejection, item.promise, item.reason)) {
                        restorePendingTail(ctx, id, &queued, index);
                        return;
                    }
                    dispatch(ctx, id, false, item.promise, item.reason);
                    freePending(ctx, item);
                    clearPendingException(ctx);
                }
            }
            while (takeInstanceQueue(id)) |reentrant_value| {
                var reentrant = reentrant_value;
                freeQueue(ctx, &reentrant);
            }
            clearPendingException(ctx);
        }

        /// Free queued rejection values for this instance without removing tracker or observer registrations.
        pub fn dropQueuedRejections(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            const id = instanceIdFromCtx(ctx);
            while (takeInstanceQueue(id)) |queue_value| {
                var queue = queue_value;
                freeQueue(ctx, &queue);
            }
        }

        pub const SavedRejectionRegistrations = struct {
            host: ?Host = null,
            observer: ?ErrorObserver = null,
        };

        pub fn saveRejectionRegistrations(instance_id: i32) SavedRejectionRegistrations {
            rejection_lock.lock();
            defer rejection_lock.unlock();
            return .{
                .host = if (hosts) |*map| map.get(instance_id) else null,
                .observer = if (error_observers) |*map| map.get(instance_id) else null,
            };
        }

        pub fn restoreRejectionRegistrations(instance_id: i32, saved: SavedRejectionRegistrations) void {
            rejection_lock.lock();
            defer rejection_lock.unlock();
            if (saved.host) |host| hostMap().put(instance_id, host) catch {};
            if (saved.observer) |observer| _ = registerObserver(errorObserverMap(), instance_id, observer);
        }

        /// Free still-queued rejection values. Called while `ctx` is alive.
        pub fn dropRejectionState(ctx: ?*qjs.JSContext) void {
            if (ctx == null) return;
            const id = instanceIdFromCtx(ctx);
            while (takeInstanceQueue(id)) |queue_value| {
                var queue = queue_value;
                freeQueue(ctx, &queue);
            }
            rejection_lock.lock();
            defer rejection_lock.unlock();
            if (hosts) |*map| _ = map.remove(id);
            if (error_observers) |*map| _ = map.remove(id);
        }

        /// Forget that `rt` had the C tracker installed. The runtime is about to be freed.
        pub fn forgetRejectionRuntime(rt: ?*qjs.JSRuntime) void {
            const runtime = rt orelse return;
            rejection_lock.lock();
            defer rejection_lock.unlock();
            if (installed_rts) |*map| _ = map.remove(runtime);
        }

        test "deferred rejection restore OOM leaves caller cleanup safe" {
            if (comptime !backend_mod.isQuickJsApiBackend(backend_mod.active_backend)) return error.SkipZigTest;
            const testing = std.testing;
            const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
            defer qjs.JS_FreeRuntime(runtime);
            const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
            defer qjs.JS_FreeContext(ctx);
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
            var queued: std.ArrayList(Pending) = .empty;
            try queued.append(std.heap.c_allocator, .{ .promise = c.JS_UNDEFINED, .reason = c.JS_UNDEFINED });
            defer queued.deinit(std.heap.c_allocator);

            rejection_lock.lock();
            const original = pending_by_instance;
            pending_by_instance = std.AutoHashMap(i32, std.ArrayList(Pending)).init(failing.allocator());
            rejection_lock.unlock();
            defer {
                rejection_lock.lock();
                var injected = pending_by_instance.?;
                pending_by_instance = original;
                rejection_lock.unlock();
                injected.deinit();
            }

            restorePendingTail(ctx, -1, &queued, 0);
            try testing.expect(failing.has_induced_failure);
            try testing.expectEqual(@as(usize, 0), queued.items.len);
            try testing.expectEqual(@as(usize, 0), queued.capacity);
        }

        test "error observer registry OOM preserves existing observer" {
            const testing = std.testing;
            const Dummy = struct {
                fn dispatch(_: ErrorObserver, _: i32, _: types.ErrorKind, _: ?qjs.JSValue, _: qjs.JSValue) void {}
                fn callback(_: *const types.ErrorEvent, _: ?*anyopaque) callconv(.c) void {}
            };
            var failing = testing.FailingAllocator.init(testing.allocator, .{});
            var map = std.AutoHashMap(i32, ErrorObserver).init(failing.allocator());
            defer map.deinit();
            const old = ErrorObserver{ .dispatch = Dummy.dispatch, .observer = Dummy.callback, .userdata = null };
            try testing.expectEqual(ObserverRegistration.applied, registerObserver(&map, 1, old));
            failing.fail_index = failing.alloc_index;
            var id: i32 = 2;
            while (registerObserver(&map, id, old) == .applied) : (id += 1) try testing.expect(id < 1024);
            try testing.expectEqual(old, map.get(1).?);
        }
    };
}
