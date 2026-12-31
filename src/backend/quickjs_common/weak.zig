//! Shared true-weak support for `reference.Weak(T)`.
//!
//! Approach: attach a per-runtime "WeakWatcher" JS class to the target object as a hidden property. The target strongly references the watcher, not the other way around, so the watcher is GC'd exactly when the target is. The watcher's finalizer flips a flag on a refcounted `WatcherData` struct owned by reference.zig.

const sync = @import("wake_loop");

pub fn create(
    comptime c: type,
    comptime reference_mod: type,
    comptime strict_eq_returns_bool: bool,
) type {
    const qjs = c.qjs;

    return struct {
        /// QuickJS class id for `WeakWatcher`. Allocated lazily on the first `jsbay_qjsWeakAttach` call and shared by all weak watchers within this backend specialization.
        var qjs_weak_watcher_class_id: qjs.JSClassID = 0;
        var qjs_weak_watcher_class_mutex: sync.Mutex = .{};

        fn qjsWeakWatcherFinalizer(rt: ?*qjs.JSRuntime, val: qjs.JSValue) callconv(.c) void {
            _ = rt;
            const p = qjs.JS_GetOpaque(val, qjs_weak_watcher_class_id) orelse return;
            reference_mod.weakFinalizerCallback(p);
        }

        const qjs_weak_watcher_class_def = qjs.JSClassDef{
            .class_name = "JsBayQjsWeakWatcher",
            .finalizer = qjsWeakWatcherFinalizer,
            .gc_mark = null,
            .call = null,
            .exotic = null,
        };

        fn qjsEnsureWeakWatcherClass(rt: ?*qjs.JSRuntime) void {
            qjs_weak_watcher_class_mutex.lock();
            defer qjs_weak_watcher_class_mutex.unlock();
            // JS_NewClassID only allocates a fresh id the first time it sees a zero-initialised cell; subsequent calls are idempotent. JS_NewClass tolerates re-registration when the id is the same, so we unconditionally register to cover per-runtime registration across tests that recycle JSRuntime pointers.
            _ = c.JS_NewClassID(rt, &qjs_weak_watcher_class_id);
            _ = qjs.JS_NewClass(rt, qjs_weak_watcher_class_id, &qjs_weak_watcher_class_def);
        }

        /// Hidden-property name used to park the watcher on the target. A plain string key is simpler than a Symbol and sufficient in practice — user code should not be iterating `__$jsbay_qjs_Weak$__` keys on arbitrary objects.
        const qjs_weak_hidden_prop: [*:0]const u8 = "__$jsbay_qjs_Weak$__";

        fn hasPendingException(ctx: ?*qjs.JSContext) bool {
            const pending = qjs.JS_HasException(ctx);
            return if (@TypeOf(pending) == bool) pending else pending != 0;
        }

        fn drainPendingException(ctx: ?*qjs.JSContext) void {
            if (!hasPendingException(ctx)) return;
            const pending = qjs.JS_GetException(ctx);
            if (!c.jsIsNull(pending)) c.jsbay_qjs_JS_FreeValue(ctx, pending);
        }

        /// Attach a native JS `WeakRef` wrapper for targets that cannot accept a hidden property (frozen/non-extensible objects, Proxies, or targets with a conflicting own property). The cell retains only the `WeakRef` wrapper, never a strong reference to `target`.
        fn attachJsWeakRef(ctx: ?*qjs.JSContext, cell: *reference_mod.WeakCell, target: qjs.JSValue) bool {
            const global = qjs.JS_GetGlobalObject(ctx);
            defer c.jsbay_qjs_JS_FreeValue(ctx, global);
            const ctor = qjs.JS_GetPropertyStr(ctx, global, "WeakRef");
            if (c.jsIsException(ctor)) {
                drainPendingException(ctx);
                return false;
            }
            defer c.jsbay_qjs_JS_FreeValue(ctx, ctor);
            const is_ctor = qjs.JS_IsConstructor(ctx, ctor);
            if (if (@TypeOf(is_ctor) == bool) !is_ctor else is_ctor == 0) return false;

            var argv = [1]qjs.JSValue{target};
            const wr = qjs.JS_CallConstructor(ctx, ctor, 1, &argv);
            if (c.jsIsException(wr)) {
                drainPendingException(ctx);
                return false;
            }
            cell.val = wr;
            cell.uses_js_weakref = true;
            return true;
        }

        /// Install a weak watcher on `target`. For Proxies and targets that refuse the hidden property (e.g. frozen/non-extensible objects), attaches a native JS `WeakRef` instead so the target remains truly weakly tracked across root/unroot cycles without strong retention.
        pub fn jsbay_qjsWeakAttach(ctx: ?*qjs.JSContext, cell: *reference_mod.WeakCell, target: qjs.JSValue) bool {
            if (!c.jsIsObject(target)) return false;
            if (c.JS_IsProxy(ctx, target)) return attachJsWeakRef(ctx, cell, target);

            const rt = qjs.JS_GetRuntime(ctx);
            qjsEnsureWeakWatcherClass(rt);

            // Check own property only so objects inheriting from a watched prototype never alias the prototype's watcher.
            const atom = qjs.JS_NewAtom(ctx, qjs_weak_hidden_prop);
            if (atom == qjs.JS_ATOM_NULL) {
                drainPendingException(ctx);
                return attachJsWeakRef(ctx, cell, target);
            }
            defer qjs.JS_FreeAtom(ctx, atom);

            var desc: qjs.JSPropertyDescriptor = .{};
            const has_own = qjs.JS_GetOwnProperty(ctx, &desc, target, atom);
            if (has_own < 0) {
                drainPendingException(ctx);
                return attachJsWeakRef(ctx, cell, target);
            }
            if (has_own == 1) {
                defer {
                    c.jsbay_qjs_JS_FreeValue(ctx, desc.value);
                    c.jsbay_qjs_JS_FreeValue(ctx, desc.getter);
                    c.jsbay_qjs_JS_FreeValue(ctx, desc.setter);
                }
                if ((desc.flags & qjs.JS_PROP_GETSET) != 0) return attachJsWeakRef(ctx, cell, target);
                const op = qjs.JS_GetOpaque(desc.value, qjs_weak_watcher_class_id);
                if (op != null) {
                    const wd: *reference_mod.WatcherData = @ptrCast(@alignCast(op.?));
                    wd.retain();
                    cell.watcher = wd;
                    return true;
                }
                // The own hidden property exists but isn't our class — use native JS WeakRef.
                return attachJsWeakRef(ctx, cell, target);
            }

            const wd = reference_mod.WatcherData.create(cell.allocator) orelse return attachJsWeakRef(ctx, cell, target);
            // wd.ref_count = 1 (ours). We'll +1 before handing to the watcher.

            // Create the watcher object with our class.
            const watcher = qjs.JS_NewObjectClass(ctx, @intCast(qjs_weak_watcher_class_id));
            if (c.jsIsException(watcher)) {
                drainPendingException(ctx);
                wd.release();
                return attachJsWeakRef(ctx, cell, target);
            }
            // Transfer ownership of one refcount to the watcher object. Its finalizer calls reference.weakFinalizerCallback, which releases.
            wd.retain();
            _ = qjs.JS_SetOpaque(watcher, @ptrCast(wd));

            // Stash the watcher on the target as a hidden property. If the target refuses the property (frozen / non-extensible), back out and use native JS WeakRef. JS_DefinePropertyValueStr with flags=0 means non-enumerable, non-configurable, non-writable which is what we want for a parking slot.
            const ok = qjs.JS_DefinePropertyValueStr(ctx, target, qjs_weak_hidden_prop, watcher, 0);
            if (ok != 1) {
                // JS_DefinePropertyValueStr consumes `watcher` even on failure, which will eventually invoke our finalizer and release wd's second refcount. We still need to drop our own. Drop pending exception on error to avoid poisoning the caller.
                if (ok < 0) drainPendingException(ctx);
                wd.release();
                return attachJsWeakRef(ctx, cell, target);
            }
            // Ownership of `watcher` now belongs to the target's property slot.

            cell.watcher = wd;
            return true;
        }

        /// Return a non-retained JSValue for the target if it is still live; null if it has been collected or the cell has no watcher.
        pub fn jsbay_qjsWeakGetLive(ctx: ?*qjs.JSContext, cell: *reference_mod.WeakCell) ?qjs.JSValue {
            if (cell.uses_js_weakref) {
                const atom = qjs.JS_NewAtom(ctx, "deref");
                if (atom == qjs.JS_ATOM_NULL) {
                    drainPendingException(ctx);
                    return null;
                }
                defer qjs.JS_FreeAtom(ctx, atom);
                const derefed = qjs.JS_Invoke(ctx, cell.val, atom, 0, null);
                if (c.jsIsException(derefed)) {
                    drainPendingException(ctx);
                    return null;
                }
                if (c.jsIsUndefined(derefed)) return null;
                // js_weakref_deref returns a dup'd reference to an already-live target (refcount >= 2).
                // Drop that temporary dup to return a borrowed Local matching Weak.get()'s contract.
                c.jsbay_qjs_JS_FreeValue(ctx, derefed);
                return derefed;
            }
            const wd = cell.watcher orelse return null;
            if (wd.isCollected()) return null;
            return cell.val;
        }

        /// Called from `WeakCell.releaseValue` when the owning Weak is being reset. Releases either the native JS WeakRef wrapper or our refcount on the WatcherData.
        pub fn jsbay_qjsWeakRelease(ctx: ?*qjs.JSContext, cell: *reference_mod.WeakCell) void {
            if (cell.uses_js_weakref) {
                cell.uses_js_weakref = false;
                if (ctx) |c_ctx| c.jsbay_qjs_JS_FreeValue(c_ctx, cell.val);
                return;
            }
            const wd = cell.watcher orelse return;
            cell.watcher = null;
            wd.release();
        }

        /// Single retain used by `reference.Rooted` on the 0->1 edge. Not refcounted here — the caller pairs one protect with one unprotect.
        pub fn jsbay_qjsRootProtect(ctx: ?*qjs.JSContext, val: qjs.JSValue) qjs.JSValue {
            return c.jsbay_qjs_JS_DupValue(ctx, val);
        }

        /// Drop the retain taken by `jsbay_qjsRootProtect`.
        pub fn jsbay_qjsRootUnprotect(ctx: ?*qjs.JSContext, val: qjs.JSValue) void {
            c.jsbay_qjs_JS_FreeValue(ctx, val);
        }

        /// Host strict equality: JavaScript `===` (`NaN` is not equal to `NaN`, `+0` equals `-0`).
        pub fn jsbay_qjsStrictEqual(ctx: ?*qjs.JSContext, a: qjs.JSValue, b: qjs.JSValue) bool {
            if (strict_eq_returns_bool) {
                return qjs.JS_IsStrictEqual(ctx, a, b);
            }
            return qjs.JS_StrictEq(ctx, a, b) != 0;
        }
    };
}
