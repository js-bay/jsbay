#include "escargot_bridge.h"
#include "EscargotPublic.h"

#ifndef GC_THREADS
#define GC_THREADS 1
#endif
#include <gc/gc.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <limits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <condition_variable>
#include <mutex>
#include <new>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <deque>
#include <vector>

using namespace Escargot;

// Forward decls used by BridgePlatform::onLoadModule
struct EscargotContextOpaque;
static EscargotContextOpaque *lookupCtx(ContextRef *cref);

class BridgePlatform : public PlatformRef {
public:
    void markJSJobEnqueued(ContextRef *) override {}
    void markJSJobFromAnotherThreadExists(ContextRef *) override {}
    LoadModuleResult onLoadModule(ContextRef *relatedContext, ScriptRef *whereRequestFrom,
                                  StringRef *moduleSrc, ModuleType type) override;
    void didLoadModule(ContextRef *relatedContext, OptionalRef<ScriptRef> whereRequestFrom,
                       ScriptRef *loadedModule) override;
};

static BridgePlatform g_platform;
static std::once_flag g_globals_once;

static pthread_key_t g_escargot_pthread_cleanup_key;
static pthread_t g_bootstrap_thread_id;
static bool g_bootstrap_thread_recorded = false;

// Depth of nested enter/leave on this OS thread. Threaded Escargot keeps TLS/GC state per thread; enter/leave tracks active callers while POSIX thread destructors clean up thread state on thread exit.
enum class GcThreadRegistrationState : uint8_t {
    Uninitialized,
    RegisteredByBridge,
    PreExistingRegistration,
};

static thread_local int g_escargot_thread_depth = 0;
static thread_local GcThreadRegistrationState g_gc_registration_state = GcThreadRegistrationState::Uninitialized;

struct NoCopyPack;

static std::mutex g_reclaimed_packs_mu;
static NoCopyPack *g_reclaimed_packs_head = nullptr;

static void queueReclaimedPack(NoCopyPack *pk);
static void drainReclaimedBufferDeleters();

static void onEscargotThreadExit(void *val) {
    bool registered_by_bridge = (reinterpret_cast<uintptr_t>(val) == 2);
    if (Globals::isInitialized()) {
        Globals::finalizeThread();
    }
    if (registered_by_bridge) {
        GC_unregister_my_thread();
    }
}

static void ensureGlobals() {
    std::call_once(g_globals_once, [] {
        g_bootstrap_thread_id = pthread_self();
        g_bootstrap_thread_recorded = true;
        if (!Globals::isInitialized()) {
            // Globals::initialize allocates with GC operator new; BDWGC freelists are null until GC_init.
            if (!GC_is_init_called()) {
                GC_init();
            }
            Globals::initialize(&g_platform);
        }
        GC_allow_register_threads();
        pthread_key_create(&g_escargot_pthread_cleanup_key, onEscargotThreadExit);
        pthread_setspecific(g_escargot_pthread_cleanup_key, reinterpret_cast<void*>(2));
        g_gc_registration_state = GcThreadRegistrationState::RegisteredByBridge;
    });
}

struct EscargotRuntimeOpaque {
    PersistentRefHolder<VMInstanceRef> vm;
};

struct EscargotContextOpaque;

struct NoCopyPack {
    std::mutex mu;
    EscargotBufferDeleter deleter = nullptr;
    void *user_data = nullptr;
    EscargotContextOpaque *owner = nullptr;
    bool fired = false;
    std::atomic<int> refcount{2};
    NoCopyPack *next_reclaimed = nullptr;
};

static void queueReclaimedPack(NoCopyPack *pk) {
    if (!pk) return;
    std::lock_guard<std::mutex> lock(g_reclaimed_packs_mu);
    pk->next_reclaimed = g_reclaimed_packs_head;
    g_reclaimed_packs_head = pk;
}


struct EscargotContextOpaque {
    EscargotRuntimeOpaque *rt = nullptr;
    PersistentRefHolder<ContextRef> ctx;
    void *opaque = nullptr;
    std::mutex protect_mu;
    std::unordered_map<ValueRef *, std::pair<int, PersistentRefHolder<ValueRef>>> protect;
    std::string pending_throw;
    // True when escargot_throw recorded a pending string error (message may be empty).
    bool pending_throw_set = false;
    // Owned exception Value for host trampoline (takes precedence over pending_throw string).
    EscargotValue pending_throw_value = nullptr;
    std::mutex buffers_mu;
    std::condition_variable buffers_cv;
    std::unordered_set<NoCopyPack *> pending_buffers;
    size_t in_flight_deallocators = 0;
    struct PendingFinal {
        void (*fire)(void *);
        void *data;
        bool fired;
    };
    std::mutex finals_mu;
    std::vector<PendingFinal *> pending_finals;
    // ES module loader (set via escargot_install_module_loader)
    void *mod_ud = nullptr;
    EscargotModResolveFn mod_resolve = nullptr;
    EscargotModLoadFn mod_load = nullptr;
    EscargotModFreeResolvedFn mod_free_resolved = nullptr;
    // path -> cached ScriptRef (client must cache per Escargot Platform contract)
    std::vector<std::pair<std::string, PersistentRefHolder<ScriptRef>>> module_cache;

    // Host promise-rejection tracker (VMInstanceRef::registerPromiseRejectCallback). Queue unhandled rejects; flush after microtask drain (process_pending_jobs).
    struct PendingRejection {
        ValueRef *promise = nullptr; // retained via protect map
        ValueRef *reason = nullptr;
        ValueRef *promise_weak = nullptr; // retained WeakRef, does not keep the promise alive
        ValueRef *reason_weak = nullptr;
        bool reason_is_object = false;
        uint64_t seq = 0;
    };
    struct WeakReportedRejection {
        ValueRef *promise_weak = nullptr;
        ValueRef *reason_weak = nullptr;
        ValueRef *reason_strong = nullptr; // primitives only
        bool reason_is_object = false;
    };
    std::mutex rejection_mu;
    static constexpr size_t kMaxPendingRejections = 1024;
    static constexpr size_t kMaxObserverReportedRejections = 1024;
    std::deque<PendingRejection> pending_rejections;
    uint64_t pending_rejection_seq = 0;
    using RejectionTrackerFn = void (*)(int32_t, bool, const char *, size_t, void *);
    RejectionTrackerFn rejection_fn = nullptr;
    void *rejection_userdata = nullptr;
    int32_t rejection_instance_id = 0;
    bool rejection_hook_on_vm = false;
    bool flushing_rejections = false;
    // Typed asynchronous-error observer. The Zig trampoline turns the borrowed handles into callback-local views.
    using ErrorObserverFn = void (*)(int32_t, int32_t, EscargotValue, EscargotValue, void *);
    ErrorObserverFn error_observer_fn = nullptr;
    void *error_observer_ud = nullptr;
    int32_t error_observer_instance_id = 0;
    uint64_t error_observer_registration_generation = 0;
    // Rejections already reported to the observer as unhandled, bounded FIFO so a later handler reports late handling without unbounded root retention.
    std::deque<PendingRejection> observer_reported;
    // Reported promises evicted from observer_reported, kept only through WeakRef so a later catch can still pair the handled event.
    std::deque<WeakReportedRejection> observer_reported_weak;
    // Promises dropped from pending_rejections before any unhandled notification. A same-turn catch must stay quiet.
    std::deque<ValueRef *> pending_evicted_unreported;
    size_t observer_reported_weak_sweep_at = 0;
    size_t pending_evicted_sweep_at = 0;
    // Pristine JSON.parse / JSON.stringify (C ABI must ignore script-replaced globalThis.JSON).
    PersistentRefHolder<ValueRef> pristine_json_parse;
    PersistentRefHolder<ValueRef> pristine_json_stringify;
    // Pristine Reflect.get so primitive property reads keep the primitive as the getter receiver.
    PersistentRefHolder<ValueRef> pristine_reflect_get;
    // Pristine Reflect.set so primitive property writes invoke inherited setters with the primitive receiver.
    PersistentRefHolder<ValueRef> pristine_reflect_set;
#ifdef ESCARGOT_DEBUGGER
    EscargotDebugSourceFn debug_source_cb = nullptr;
    EscargotDebugBreakLocationsFn debug_break_locations_cb = nullptr;
    EscargotDebugLocationFn debug_location_cb = nullptr;
    EscargotDebuggerStatementFn debug_statement_cb = nullptr;
    void *debug_user = nullptr;
    bool debug_execution_enabled = false;
    DebuggerOperationsRef::BreakpointOperations *debug_operations = nullptr;
    int debug_depth = 0;
    bool debug_location_repeat = false;
    bool debug_location_breakpoint_target = false;
    struct DebugCode {
        uint64_t tag;
        std::string filename;
        std::vector<std::pair<uint32_t, uint32_t>> first_breakpoints;
    };
    std::unordered_map<void *, DebugCode> debug_codes;
#endif
};

static void drainReclaimedBufferDeleters() {
    NoCopyPack *head = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_reclaimed_packs_mu);
        if (!g_reclaimed_packs_head) return;
        head = g_reclaimed_packs_head;
        g_reclaimed_packs_head = nullptr;
    }
    while (head) {
        NoCopyPack *pk = head;
        head = head->next_reclaimed;
        EscargotBufferDeleter d = nullptr;
        void *u = nullptr;
        EscargotContextOpaque *owner = nullptr;
        {
            std::lock_guard<std::mutex> lock(pk->mu);
            d = pk->deleter;
            u = pk->user_data;
            pk->deleter = nullptr;
            owner = pk->owner;
            pk->owner = nullptr;
        }
        if (d) {
            d(u);
        }
        bool dropped_by_owner = false;
        if (owner) {
            std::lock_guard<std::mutex> lock(owner->buffers_mu);
            if (owner->pending_buffers.erase(pk) > 0) {
                dropped_by_owner = true;
            }
            if (owner->in_flight_deallocators > 0) {
                --owner->in_flight_deallocators;
            }
            owner->buffers_cv.notify_all();
        }
        bool should_delete = (pk->refcount.fetch_sub(1, std::memory_order_acq_rel) == 1);
        if (!should_delete && dropped_by_owner) {
            should_delete = (pk->refcount.fetch_sub(1, std::memory_order_acq_rel) == 1);
        }
        if (should_delete) {
            delete pk;
        }
    }
}


static std::mutex g_ctx_map_mu;
static std::unordered_map<ContextRef *, EscargotContextOpaque *> g_ctx_map;

static EscargotContextOpaque *lookupCtx(ContextRef *cref) {
    if (!cref) return nullptr;
    std::lock_guard<std::mutex> lock(g_ctx_map_mu);
    auto it = g_ctx_map.find(cref);
    return it == g_ctx_map.end() ? nullptr : it->second;
}

#ifdef ESCARGOT_DEBUGGER
class BridgeDebuggerClient final : public DebuggerOperationsRef::DebuggerClient {
public:
    explicit BridgeDebuggerClient(EscargotContextOpaque *context)
        : context_(context) {}

    void parseCompleted(StringRef *source, StringRef *src_name,
                        std::vector<DebuggerOperationsRef::BreakpointLocationsInfo *> &locations) override {
        if (!context_ || !context_->debug_source_cb) return;
        const std::string filename = src_name ? src_name->toStdUTF8String() : std::string();
        const std::string text = source ? source->toStdUTF8String() : std::string();
        const uint64_t tag = context_->debug_source_cb(context_, filename.c_str(), text.data(), text.size(), context_->debug_user);
        for (auto *info : locations) {
            if (!info || !info->weakCodeRef) continue;
            auto &code = context_->debug_codes[info->weakCodeRef];
            code.tag = tag;
            code.filename = filename;
            code.first_breakpoints.clear();
            for (const auto &location : info->breakpointLocations) {
                if (code.first_breakpoints.empty() || code.first_breakpoints.back().first != location.line) {
                    code.first_breakpoints.emplace_back(location.line, location.offset);
                }
            }
            if (context_->debug_break_locations_cb) {
                for (const auto &location : info->breakpointLocations) {
                    context_->debug_break_locations_cb(context_, filename.c_str(), static_cast<int>(location.line), 0, tag, 0, 0, context_->debug_user);
                }
            }
        }
        if (context_->debug_break_locations_cb) {
            context_->debug_break_locations_cb(context_, filename.c_str(), 0, 0, tag, 1, 0, context_->debug_user);
        }
    }

    void parseError(StringRef *, StringRef *, StringRef *) override {}

    void codeReleased(DebuggerOperationsRef::WeakCodeRef *code) override {
        if (context_) context_->debug_codes.erase(code);
    }

    DebuggerOperationsRef::ResumeBreakpointOperation stopAtBreakpoint(DebuggerOperationsRef::BreakpointOperations &operations) override {
        if (!context_) return DebuggerOperationsRef::Continue;
        auto found = context_->debug_codes.find(operations.weakCodeRef());
        const uint64_t tag = found == context_->debug_codes.end() ? 0 : found->second.tag;
        const std::string filename = found == context_->debug_codes.end() ? std::string() : found->second.filename;
        int line = 0;
        int column = 0;
        int depth = 0;
#if defined(_WIN32)
        // MinGW + BDWGC: tearing down a temporary DebuggerStackTraceDataVector after getStackTrace can trip STATUS_HEAP_CORRUPTION (c0000374) during RtlFreeHeap. Reuse a thread-local vector so shared stepping still sees real frame cardinality (stepOut needs depth < paused_depth) without destroying the backing store in this callback.
        {
            thread_local DebuggerOperationsRef::DebuggerStackTraceDataVector stack;
            stack.clear();
            operations.getStackTrace(stack);
            if (!stack.empty()) {
                line = static_cast<int>(stack.front().line);
                depth = static_cast<int>(stack.size());
            }
            stack.clear();
        }
        if (line == 0 && found != context_->debug_codes.end()) {
            const auto &locations = found->second.first_breakpoints;
            for (const auto &location : locations) {
                if (location.second == operations.offset()) {
                    line = static_cast<int>(location.first);
                    break;
                }
            }
            if (line == 0) {
                for (auto it = locations.rbegin(); it != locations.rend(); ++it) {
                    if (it->second <= operations.offset()) {
                        line = static_cast<int>(it->first);
                        break;
                    }
                }
            }
        }
        if (depth == 0) depth = 1;
#else
        DebuggerOperationsRef::DebuggerStackTraceDataVector stack;
        operations.getStackTrace(stack);
        if (!stack.empty()) {
            line = static_cast<int>(stack.front().line);
            // Escargot records `depth` from the current frame outward; shared stepping counts active frames from the root, so use the stack cardinality for the current location instead.
            depth = static_cast<int>(stack.size());
        }
#endif
        struct DebugOperationsScope {
            EscargotContextOpaque *context;
            DebuggerOperationsRef::BreakpointOperations *operations;
            int depth;
            bool repeat;
            bool breakpoint_target;

            DebugOperationsScope(EscargotContextOpaque *context, DebuggerOperationsRef::BreakpointOperations *current_operations, int current_depth)
                : context(context), operations(context->debug_operations), depth(context->debug_depth), repeat(context->debug_location_repeat), breakpoint_target(context->debug_location_breakpoint_target) {
                context->debug_operations = current_operations;
                context->debug_depth = current_depth;
                context->debug_location_repeat = false;
                context->debug_location_breakpoint_target = false;
            }

            ~DebugOperationsScope() {
                context->debug_operations = operations;
                context->debug_depth = depth;
                context->debug_location_repeat = repeat;
                context->debug_location_breakpoint_target = breakpoint_target;
            }
        } debug_operations_scope(context_, &operations, depth);
        const bool debugger_statement = operations.isDebuggerStatement();
        const bool repeated_location = operations.isRepeatedLocation(static_cast<uint32_t>(line));
        bool breakpoint_target = false;
        if (found != context_->debug_codes.end()) {
            const auto &locations = found->second.first_breakpoints;
            const auto first = std::lower_bound(locations.begin(), locations.end(), static_cast<uint32_t>(line), [](const auto &location, uint32_t target_line) {
                return location.first < target_line;
            });
            breakpoint_target = first != locations.end() && first->first == static_cast<uint32_t>(line) && first->second == operations.offset();
        }
        bool debugger_paused = false;
        if (debugger_statement && context_->debug_statement_cb) {
            debugger_paused = context_->debug_statement_cb(context_, context_->debug_user);
        }
        if ((context_->debug_execution_enabled || debugger_statement) && context_->debug_location_cb) {
            context_->debug_location_repeat = repeated_location || debugger_paused;
            context_->debug_location_breakpoint_target = breakpoint_target;
            context_->debug_location_cb(context_, filename.c_str(), line, column, depth, tag, context_->debug_user);
        }
        // Step keeps Escargot's always-stop state active so the next executable location reaches the owner-thread callback.
        return (context_->debug_execution_enabled || debugger_statement) ? DebuggerOperationsRef::Step : DebuggerOperationsRef::Continue;
    }

private:
    EscargotContextOpaque *context_;
};

static EscargotValue debuggerError(EscargotContextOpaque *context, const char *message) {
    if (!context || !context->debug_operations) return nullptr;
    auto *state = context->debug_operations->executionState();
    return ErrorObjectRef::create(state, ErrorObjectRef::TypeError, StringRef::createFromASCII(message, std::strlen(message)));
}
#endif

static ValueRef *asVal(EscargotValue v) { return static_cast<ValueRef *>(v); }
// A null EscargotValue handle is the undefined sentinel used by the Zig backend (see escargot_is_undefined).
static ValueRef *asValOrUndefined(EscargotValue v) { return v ? static_cast<ValueRef *>(v) : ValueRef::createUndefined(); }

static EscargotValue retain(EscargotContextOpaque *c, ValueRef *v) {
    if (!v) return nullptr;
    if (!v->isStoredInHeap()) return v;
    std::lock_guard<std::mutex> lock(c->protect_mu);
    auto it = c->protect.find(v);
    if (it != c->protect.end()) {
        it->second.first += 1;
        return v;
    }
    c->protect.emplace(v, std::make_pair(1, PersistentRefHolder<ValueRef>(v)));
    return v;
}

static void release(EscargotContextOpaque *c, ValueRef *v) {
    if (!c || !v || !v->isStoredInHeap()) return;
    std::lock_guard<std::mutex> lock(c->protect_mu);
    auto it = c->protect.find(v);
    if (it == c->protect.end()) return;
    if (--it->second.first <= 0) c->protect.erase(it);
}

static char *dupCString(const std::string &s) {
    char *out = static_cast<char *>(std::malloc(s.size() + 1));
    if (!out) return nullptr;
    std::memcpy(out, s.data(), s.size());
    out[s.size()] = 0;
    return out;
}

static char *dupCStringNoexcept(const char *s) noexcept {
    if (!s) s = "Native evaluation failure";
    const size_t len = std::strlen(s);
    char *out = static_cast<char *>(std::malloc(len + 1));
    if (!out) return nullptr;
    std::memcpy(out, s, len);
    out[len] = '\0';
    return out;
}

static void escargotEvalSetResult(EscargotEvalResult &out, char *p, size_t len) {
    out.result = p;
    out.result_len = p ? len : 0;
    if (!p) out.status = ESCARGOT_EVAL_OUT_OF_MEMORY;
}

static void escargotEvalSetModuleResult(EscargotModuleEvalResult &out, char *p, size_t len) {
    out.result = p;
    out.result_len = p ? len : 0;
}

static void escargotEvalSetErrStr(EscargotEvalResult &out, const std::string &s) {
#ifdef JSBAY_TESTING
    extern bool escargotTestFailErrorTextAllocation();
    if (escargotTestFailErrorTextAllocation()) {
        out.status = ESCARGOT_EVAL_OUT_OF_MEMORY;
        return;
    }
#endif
    out.err = dupCString(s);
    out.err_len = out.err ? s.size() : 0;
    out.status = out.err ? ESCARGOT_EVAL_JAVASCRIPT_ERROR : ESCARGOT_EVAL_OUT_OF_MEMORY;
}

static void escargotEvalSetNativeErr(EscargotEvalResult &out, const char *message) noexcept {
#ifdef JSBAY_TESTING
    extern bool escargotTestFailNativeErrorTextAllocation();
    if (escargotTestFailNativeErrorTextAllocation()) {
        out.status = ESCARGOT_EVAL_OUT_OF_MEMORY;
        return;
    }
#endif
    out.err = dupCStringNoexcept(message);
    out.err_len = out.err ? std::strlen(out.err) : 0;
    out.status = out.err ? ESCARGOT_EVAL_NATIVE_ERROR : ESCARGOT_EVAL_OUT_OF_MEMORY;
}

static void escargotEvalSetModuleErrStr(EscargotModuleEvalResult &out, const std::string &s) {
    out.err = dupCString(s);
    out.err_len = out.err ? s.size() : 0;
}

static void clearEvalResult(EscargotEvalResult &out) noexcept {
    std::free(out.result);
    std::free(out.err);
    out.result = nullptr;
    out.result_len = 0;
    out.err = nullptr;
    out.err_len = 0;
}

static char *stringRefToUtf8(StringRef *s) {
    if (!s) return dupCString("");
    return dupCString(s->toStdUTF8String());
}

static bool shouldStopPendingJobDrain(EscargotContextOpaque *c);

static void clearPendingRejectionsLocked(EscargotContextOpaque *c) {
    for (auto &p : c->pending_rejections) {
        release(c, p.promise);
        release(c, p.reason);
        if (p.promise_weak) release(c, p.promise_weak);
        if (p.reason_weak) release(c, p.reason_weak);
    }
    c->pending_rejections.clear();
}

static void clearEscargotWeakReportedLocked(EscargotContextOpaque *c);
static void clearObserverReportedLocked(EscargotContextOpaque *c) {
    for (auto &p : c->observer_reported) {
        release(c, p.promise);
        release(c, p.reason);
        if (p.promise_weak) release(c, p.promise_weak);
        if (p.reason_weak) release(c, p.reason_weak);
    }
    c->observer_reported.clear();
    clearEscargotWeakReportedLocked(c);
}

// Deliver one typed event. Handles are retained for the callback duration only; the observer retains what it keeps.
static void notifyErrorObserver(EscargotContextOpaque *c, int32_t kind, ValueRef *promise, ValueRef *value) {
    EscargotContextOpaque::ErrorObserverFn fn = c->error_observer_fn;
    if (!fn) return;
    EscargotValue p = (kind != 0 && promise) ? retain(c, promise) : nullptr;
    // A null handle is the undefined sentinel, so an undefined reason is passed through as null.
    EscargotValue v = value ? retain(c, value) : nullptr;
    fn(c->error_observer_instance_id, kind, p, v, c->error_observer_ud);
    if (p) release(c, asVal(p));
    if (v) release(c, asVal(v));
}

static void dispatchRejection(EscargotContextOpaque *c, bool handled, ValueRef *reason) {
    if (!c) return;
    EscargotContextOpaque::RejectionTrackerFn fn = nullptr;
    int32_t id = 0;
    void *ud = nullptr;
    {
        std::lock_guard<std::mutex> lock(c->rejection_mu);
        fn = c->rejection_fn;
        id = c->rejection_instance_id;
        ud = c->rejection_userdata;
    }
    if (!fn) return;
    std::string text;
    if (reason) {
        StringRef *s = reason->toStringWithoutException(c->ctx.get());
        if (s) text = s->toStdUTF8String();
    }
    {
        std::lock_guard<std::mutex> lock(c->rejection_mu);
        if (c->rejection_fn != fn || c->rejection_userdata != ud) return;
    }
    fn(id, handled, text.data(), text.size(), ud);
}

static ValueRef *escargotMakeWeakRef(EscargotContextOpaque *c, ExecutionStateRef *state, ValueRef *target) {
    if (!c || !state || !target || !target->isObject()) return nullptr;
    try {
        auto created = WeakRefObjectRef::create(state, target);
        if (!created.hasValue()) return nullptr;
        ValueRef *weak = created.value();
        retain(c, weak);
        return weak;
    } catch (...) {
        return nullptr;
    }
}

static ValueRef *escargotWeakDeref(ValueRef *weak) {
    if (!weak || !weak->isObject()) return nullptr;
    auto deref = static_cast<WeakRefObjectRef *>(weak->asObject())->deref();
    if (!deref.hasValue()) return nullptr;
    return deref.value();
}

static void escargotReleaseWeakReported(EscargotContextOpaque *c, EscargotContextOpaque::WeakReportedRejection &item) {
    if (item.promise_weak) release(c, item.promise_weak);
    if (item.reason_weak) release(c, item.reason_weak);
    if (item.reason_strong) release(c, item.reason_strong);
    item = {};
}

static void clearEscargotWeakReportedLocked(EscargotContextOpaque *c) {
    for (auto &item : c->observer_reported_weak) escargotReleaseWeakReported(c, item);
    c->observer_reported_weak.clear();
}

static void clearEscargotPendingEvictedLocked(EscargotContextOpaque *c) {
    for (auto *weak : c->pending_evicted_unreported) {
        if (weak) release(c, weak);
    }
    c->pending_evicted_unreported.clear();
}

static void sweepEscargotDeadWeakLocked(EscargotContextOpaque *c) {
    if (!c->observer_reported_weak.empty()) {
        size_t budget = 8;
        size_t i = c->observer_reported_weak_sweep_at % c->observer_reported_weak.size();
        size_t visited = 0;
        while (visited < c->observer_reported_weak.size() && budget > 0) {
            --budget;
            ++visited;
            if (!escargotWeakDeref(c->observer_reported_weak[i].promise_weak)) {
                escargotReleaseWeakReported(c, c->observer_reported_weak[i]);
                c->observer_reported_weak.erase(c->observer_reported_weak.begin() + static_cast<std::ptrdiff_t>(i));
                if (c->observer_reported_weak.empty()) break;
                if (i >= c->observer_reported_weak.size()) i = 0;
            } else {
                i = (i + 1) % c->observer_reported_weak.size();
            }
        }
        c->observer_reported_weak_sweep_at = c->observer_reported_weak.empty() ? 0 : i;
    }
    if (!c->pending_evicted_unreported.empty()) {
        size_t budget = 8;
        size_t i = c->pending_evicted_sweep_at % c->pending_evicted_unreported.size();
        size_t visited = 0;
        while (visited < c->pending_evicted_unreported.size() && budget > 0) {
            --budget;
            ++visited;
            if (!escargotWeakDeref(c->pending_evicted_unreported[i])) {
                if (c->pending_evicted_unreported[i]) release(c, c->pending_evicted_unreported[i]);
                c->pending_evicted_unreported.erase(c->pending_evicted_unreported.begin() + static_cast<std::ptrdiff_t>(i));
                if (c->pending_evicted_unreported.empty()) break;
                if (i >= c->pending_evicted_unreported.size()) i = 0;
            } else {
                i = (i + 1) % c->pending_evicted_unreported.size();
            }
        }
        c->pending_evicted_sweep_at = c->pending_evicted_unreported.empty() ? 0 : i;
    }
}

static void onPromiseRejectCallback(ExecutionStateRef *state, PromiseObjectRef *promise, ValueRef *value,
                                    VMInstanceRef::PromiseRejectEvent event) {
    if (!state || !promise) return;
    EscargotContextOpaque *c = lookupCtx(state->context());
    if (!c) return;
    std::unique_lock<std::mutex> lock(c->rejection_mu);
    if (!c->rejection_fn && !c->error_observer_fn) return;
    if (event == VMInstanceRef::PromiseRejectWithNoHandler) {
        ValueRef *p = static_cast<ValueRef *>(promise);
        ValueRef *r = value ? value : ValueRef::createUndefined();
        while (c->pending_rejections.size() >= EscargotContextOpaque::kMaxPendingRejections) {
            auto evicted = c->pending_rejections.front();
            sweepEscargotDeadWeakLocked(c);
            if (evicted.promise_weak) {
                try {
                    c->pending_evicted_unreported.push_back(evicted.promise_weak);
                } catch (...) {
                    return;
                }
            }
            c->pending_rejections.pop_front();
            release(c, evicted.promise);
            release(c, evicted.reason);
            if (evicted.reason_weak) release(c, evicted.reason_weak);
        }
        retain(c, p);
        retain(c, r);
        EscargotContextOpaque::PendingRejection pending{p, r};
        pending.promise_weak = escargotMakeWeakRef(c, state, p);
        pending.reason_is_object = r->isObject();
        if (pending.reason_is_object) pending.reason_weak = escargotMakeWeakRef(c, state, r);
        pending.seq = ++c->pending_rejection_seq;
        try {
            c->pending_rejections.push_back(pending);
        } catch (...) {
            release(c, pending.promise);
            release(c, pending.reason);
            if (pending.promise_weak) release(c, pending.promise_weak);
            if (pending.reason_weak) release(c, pending.reason_weak);
        }
        return;
    }
    if (event == VMInstanceRef::PromiseHandlerAddedAfterReject) {
        ValueRef *p = static_cast<ValueRef *>(promise);
        for (size_t i = 0; i < c->pending_rejections.size(); ++i) {
            if (c->pending_rejections[i].promise == p) {
                release(c, c->pending_rejections[i].promise);
                release(c, c->pending_rejections[i].reason);
                if (c->pending_rejections[i].promise_weak) release(c, c->pending_rejections[i].promise_weak);
                if (c->pending_rejections[i].reason_weak) release(c, c->pending_rejections[i].reason_weak);
                c->pending_rejections.erase(c->pending_rejections.begin() + static_cast<std::ptrdiff_t>(i));
                return; // caught before flush — stay quiet
            }
        }
        for (size_t i = 0; i < c->pending_evicted_unreported.size(); ++i) {
            if (escargotWeakDeref(c->pending_evicted_unreported[i]) == p) {
                release(c, c->pending_evicted_unreported[i]);
                c->pending_evicted_unreported.erase(c->pending_evicted_unreported.begin() + static_cast<std::ptrdiff_t>(i));
                return; // dropped before any unhandled notification — stay quiet
            }
        }
        bool has_observer_item = false;
        EscargotContextOpaque::PendingRejection observer_item{nullptr, nullptr};
        for (size_t i = 0; i < c->observer_reported.size(); ++i) {
            if (c->observer_reported[i].promise == p) {
                observer_item = c->observer_reported[i];
                c->observer_reported.erase(c->observer_reported.begin() + static_cast<std::ptrdiff_t>(i));
                has_observer_item = true;
                break;
            }
        }
        EscargotContextOpaque::WeakReportedRejection weak_item{};
        bool has_weak_item = false;
        if (!has_observer_item) {
            for (size_t i = 0; i < c->observer_reported_weak.size(); ++i) {
                if (escargotWeakDeref(c->observer_reported_weak[i].promise_weak) == p) {
                    weak_item = c->observer_reported_weak[i];
                    c->observer_reported_weak.erase(c->observer_reported_weak.begin() + static_cast<std::ptrdiff_t>(i));
                    has_weak_item = true;
                    break;
                }
            }
        }
        EscargotContextOpaque::RejectionTrackerFn fn = c->rejection_fn;
        int32_t id = c->rejection_instance_id;
        void *ud = c->rejection_userdata;
        ValueRef *r = nullptr;
        if (fn) {
            r = value ? value : ValueRef::createUndefined();
            retain(c, r);
        }
        auto obs_fn = c->error_observer_fn;
        void *obs_ud = c->error_observer_ud;
        int32_t obs_id = c->error_observer_instance_id;
        const uint64_t obs_gen = c->error_observer_registration_generation;
        // Release rejection_mu before toStringWithoutException: coercing an object reason can run JS toString() and reenter onPromiseRejectCallback.
        lock.unlock();
        std::string reason_text;
        if (fn && r) {
            StringRef *s = r->toStringWithoutException(c->ctx.get());
            if (s) reason_text = s->toStdUTF8String();
            release(c, r);
        }
        if (has_observer_item) {
            bool obs_still_registered = false;
            {
                std::lock_guard<std::mutex> check_lock(c->rejection_mu);
                obs_still_registered = (obs_fn != nullptr &&
                                        c->error_observer_registration_generation == obs_gen &&
                                        c->error_observer_fn == obs_fn &&
                                        c->error_observer_ud == obs_ud &&
                                        c->error_observer_instance_id == obs_id);
            }
            if (obs_still_registered) {
                notifyErrorObserver(c, 2, observer_item.promise, observer_item.reason);
            }
            release(c, observer_item.promise);
            release(c, observer_item.reason);
            if (observer_item.promise_weak) release(c, observer_item.promise_weak);
            if (observer_item.reason_weak) release(c, observer_item.reason_weak);
        } else if (has_weak_item) {
            bool obs_still_registered = false;
            {
                std::lock_guard<std::mutex> check_lock(c->rejection_mu);
                obs_still_registered = (obs_fn != nullptr &&
                                        c->error_observer_registration_generation == obs_gen &&
                                        c->error_observer_fn == obs_fn &&
                                        c->error_observer_ud == obs_ud &&
                                        c->error_observer_instance_id == obs_id);
            }
            ValueRef *live_promise = escargotWeakDeref(weak_item.promise_weak);
            ValueRef *live_reason = weak_item.reason_is_object ? escargotWeakDeref(weak_item.reason_weak) : weak_item.reason_strong;
            if (obs_still_registered && live_promise) {
                notifyErrorObserver(c, 2, live_promise, live_reason ? live_reason : ValueRef::createUndefined());
            }
            escargotReleaseWeakReported(c, weak_item);
        }
        if (fn) {
            bool still_registered = false;
            {
                std::lock_guard<std::mutex> check_lock(c->rejection_mu);
                still_registered = (c->rejection_fn == fn && c->rejection_userdata == ud);
            }
            if (still_registered) {
                fn(id, true, reason_text.data(), reason_text.size(), ud);
            }
        }
        return;
    }
}

static void flushPendingRejections(EscargotContextOpaque *c) {
    if (!c || c->flushing_rejections) return;
    if (!c->rejection_fn && !c->error_observer_fn) return;
    // An interrupted checkpoint does not report: candidates stay queued for a later checkpoint.
    if (shouldStopPendingJobDrain(c)) return;
    struct FlushGuard {
        bool &flag;
        explicit FlushGuard(bool &f) : flag(f) { flag = true; }
        ~FlushGuard() { flag = false; }
    } flush_guard(c->flushing_rejections);
    uint64_t batch_end = 0;
    {
        std::lock_guard<std::mutex> lock(c->rejection_mu);
        batch_end = c->pending_rejection_seq;
    }
    while (true) {
        EscargotContextOpaque::PendingRejection item;
        {
            std::lock_guard<std::mutex> lock(c->rejection_mu);
            if (c->pending_rejections.empty() || c->pending_rejections.front().seq > batch_end) break;
            item = c->pending_rejections.front();
            c->pending_rejections.pop_front();
        }
        struct ItemReleaseGuard {
            EscargotContextOpaque *ctx;
            EscargotContextOpaque::PendingRejection &rec;
            ~ItemReleaseGuard() {
                release(ctx, rec.promise);
                release(ctx, rec.reason);
                if (rec.promise_weak) release(ctx, rec.promise_weak);
                if (rec.reason_weak) release(ctx, rec.reason_weak);
            }
        } item_guard{c, item};
        bool stopped = false;
        if (c->error_observer_fn) {
            {
                std::lock_guard<std::mutex> lock(c->rejection_mu);
                while (c->observer_reported.size() >= EscargotContextOpaque::kMaxObserverReportedRejections) {
                    auto evicted = c->observer_reported.front();
                    c->observer_reported.pop_front();
                    sweepEscargotDeadWeakLocked(c);
                    if (evicted.promise_weak) {
                        EscargotContextOpaque::WeakReportedRejection weak_keep{};
                        weak_keep.promise_weak = evicted.promise_weak;
                        weak_keep.reason_weak = evicted.reason_weak;
                        weak_keep.reason_is_object = evicted.reason_is_object;
                        if (!evicted.reason_is_object && evicted.reason) {
                            weak_keep.reason_strong = static_cast<ValueRef *>(retain(c, evicted.reason));
                        }
                        try {
                            c->observer_reported_weak.push_back(weak_keep);
                            evicted.promise_weak = nullptr;
                            evicted.reason_weak = nullptr;
                        } catch (...) {
                            if (weak_keep.reason_strong) release(c, weak_keep.reason_strong);
                        }
                    }
                    release(c, evicted.promise);
                    release(c, evicted.reason);
                    if (evicted.promise_weak) release(c, evicted.promise_weak);
                    if (evicted.reason_weak) release(c, evicted.reason_weak);
                }
                ValueRef *p_keep = nullptr;
                ValueRef *r_keep = nullptr;
                try {
                    p_keep = static_cast<ValueRef *>(retain(c, item.promise));
                    r_keep = static_cast<ValueRef *>(retain(c, item.reason));
                    EscargotContextOpaque::PendingRejection kept{p_keep, r_keep};
                    kept.promise_weak = item.promise_weak;
                    kept.reason_weak = item.reason_weak;
                    kept.reason_is_object = item.reason_is_object;
                    c->observer_reported.push_back(kept);
                    item.promise_weak = nullptr;
                    item.reason_weak = nullptr;
                } catch (...) {
                    if (p_keep) release(c, p_keep);
                    if (r_keep) release(c, r_keep);
                }
            }
            notifyErrorObserver(c, 1, item.promise, item.reason);
            // An interrupt requested by the observer stops the batch; later candidates stay queued.
            stopped = shouldStopPendingJobDrain(c);
        }
        dispatchRejection(c, false, item.reason);
        if (stopped || shouldStopPendingJobDrain(c)) break;
    }
}

extern "C" bool escargot_set_error_observer(EscargotContext *c, int32_t instance_id,
                                           void (*fn)(int32_t, int32_t, EscargotValue, EscargotValue, void *),
                                           void *userdata) {
    if (!c) return false;
    std::lock_guard<std::mutex> lock(c->rejection_mu);
    if (!fn) {
        c->error_observer_fn = nullptr;
        c->error_observer_ud = nullptr;
        c->error_observer_instance_id = 0;
        ++c->error_observer_registration_generation;
        clearObserverReportedLocked(c);
        if (!c->rejection_fn) clearPendingRejectionsLocked(c);
        return true;
    }
    clearObserverReportedLocked(c);
    c->error_observer_fn = fn;
    c->error_observer_ud = userdata;
    c->error_observer_instance_id = instance_id;
    ++c->error_observer_registration_generation;
    if (!c->rejection_hook_on_vm && c->rt && c->rt->vm.get()) {
        c->rt->vm.get()->registerPromiseRejectCallback(&onPromiseRejectCallback);
        c->rejection_hook_on_vm = true;
    }
    return true;
}

// Report an uncaught exception thrown by an asynchronous callback (timer, queueMicrotask) with the original value.
extern "C" void escargot_report_async_uncaught(EscargotContext *c, EscargotValue value) {
    if (!c || !c->error_observer_fn) return;
    if (shouldStopPendingJobDrain(c)) return;
    notifyErrorObserver(c, 0, nullptr, asValOrUndefined(value));
}

extern "C" void escargot_globals_ensure(void) { ensureGlobals(); }

extern "C" void escargot_thread_enter(void) {
    ensureGlobals();
    if (!Globals::supportsThreading()) return;
    if (g_gc_registration_state == GcThreadRegistrationState::Uninitialized) {
        GC_stack_base stack;
        bool is_bootstrap_thread = g_bootstrap_thread_recorded && pthread_equal(pthread_self(), g_bootstrap_thread_id);
        if (GC_get_stack_base(&stack) == GC_SUCCESS) {
            int rc = GC_register_my_thread(&stack);
            if (rc == GC_SUCCESS || (rc == GC_DUPLICATE && is_bootstrap_thread)) {
                g_gc_registration_state = GcThreadRegistrationState::RegisteredByBridge;
            } else {
                g_gc_registration_state = GcThreadRegistrationState::PreExistingRegistration;
            }
        } else {
            g_gc_registration_state = is_bootstrap_thread ? GcThreadRegistrationState::RegisteredByBridge : GcThreadRegistrationState::PreExistingRegistration;
        }
        if (!Globals::isInitialized()) {
            Globals::initializeThread();
        }
        pthread_setspecific(g_escargot_pthread_cleanup_key, reinterpret_cast<void*>(
            g_gc_registration_state == GcThreadRegistrationState::RegisteredByBridge ? 2 : 1));
    }
    ++g_escargot_thread_depth;
}

extern "C" void escargot_thread_leave(void) {
    if (!Globals::supportsThreading()) return;
    drainReclaimedBufferDeleters();
    if (g_escargot_thread_depth <= 0) return;
    --g_escargot_thread_depth;
}

extern "C" bool escargot_supports_threading(void) {
    return Globals::supportsThreading();
}

extern "C" EscargotRuntime *escargot_runtime_new(void) {
    ensureGlobals();
    escargot_thread_enter();
    auto *rt = new EscargotRuntimeOpaque();
    try {
        rt->vm = VMInstanceRef::create();
    } catch (...) {
        delete rt;
        escargot_thread_leave();
        return nullptr;
    }
    escargot_thread_leave();
    return rt;
}

extern "C" void escargot_runtime_free(EscargotRuntime *rt) {
    if (!rt) return;
    escargot_thread_enter();
    delete rt;
    escargot_thread_leave();
}
extern "C" void escargot_runtime_gc(EscargotRuntime *rt) {
    (void)rt;
    escargot_thread_enter();
    Memory::gc();
    drainReclaimedBufferDeleters();
    escargot_thread_leave();
}

extern "C" size_t escargot_runtime_heap_size(EscargotRuntime *) {
    return Memory::heapSize();
}
extern "C" size_t escargot_runtime_total_size(EscargotRuntime *) {
    return Memory::totalSize();
}

extern "C" EscargotContext *escargot_context_new(EscargotRuntime *rt) {
    if (!rt) return nullptr;
    escargot_thread_enter();
    struct AutoLeaveContext {
        ~AutoLeaveContext() { escargot_thread_leave(); }
    } auto_leave;
    auto *c = new EscargotContextOpaque();
    c->rt = rt;
    c->ctx = ContextRef::create(rt->vm.get());
    {
        std::lock_guard<std::mutex> lock(g_ctx_map_mu);
        g_ctx_map[c->ctx.get()] = c;
    }
    // Capture JSON builtins before user code can replace globalThis.JSON.
    auto grab = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, EscargotContextOpaque *opaque) -> ValueRef * {
            auto *JSON = state->context()->globalObject()->get(
                state, StringRef::createFromASCII("JSON"));
            if (!JSON || !JSON->isObject()) return ValueRef::createUndefined();
            auto *parse = JSON->asObject()->get(state, StringRef::createFromASCII("parse"));
            auto *stringify = JSON->asObject()->get(state, StringRef::createFromASCII("stringify"));
            if (parse) opaque->pristine_json_parse = PersistentRefHolder<ValueRef>(parse);
            if (stringify) opaque->pristine_json_stringify = PersistentRefHolder<ValueRef>(stringify);
            auto *Reflect = state->context()->globalObject()->get(state, StringRef::createFromASCII("Reflect"));
            if (Reflect && Reflect->isObject()) {
                auto *get = Reflect->asObject()->get(state, StringRef::createFromASCII("get"));
                if (get && get->isObject() && get->asObject()->isCallable()) {
                    opaque->pristine_reflect_get = PersistentRefHolder<ValueRef>(get);
                }
                auto *set = Reflect->asObject()->get(state, StringRef::createFromASCII("set"));
                if (set && set->isObject() && set->asObject()->isCallable()) {
                    opaque->pristine_reflect_set = PersistentRefHolder<ValueRef>(set);
                }
            }
            return ValueRef::createUndefined();
        },
        c);
    (void)grab;
    return c;
}

extern "C" void escargot_context_free(EscargotContext *ctx) {
    if (!ctx) return;
    escargot_thread_enter();
    struct AutoLeaveContext {
        ~AutoLeaveContext() { escargot_thread_leave(); }
    } auto_leave;
#ifdef ESCARGOT_DEBUGGER
    escargot_debugger_detach(ctx);
#endif
    ctx->pending_throw.clear();
    ctx->pending_throw_set = false;
    if (ctx->pending_throw_value) {
        escargot_free_value(ctx, ctx->pending_throw_value);
        ctx->pending_throw_value = nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(g_ctx_map_mu);
        g_ctx_map.erase(ctx->ctx.get());
    }
    {
        std::lock_guard<std::mutex> lock(ctx->rejection_mu);
        ctx->rejection_fn = nullptr;
        ctx->rejection_userdata = nullptr;
        clearPendingRejectionsLocked(ctx);
        ctx->error_observer_fn = nullptr;
        ++ctx->error_observer_registration_generation;
        clearObserverReportedLocked(ctx);
        clearEscargotPendingEvictedLocked(ctx);
        if (ctx->rejection_hook_on_vm && ctx->rt && ctx->rt->vm.get()) {
            ctx->rt->vm.get()->unregisterPromiseRejectCallback();
            ctx->rejection_hook_on_vm = false;
        }
    }
    {
        std::lock_guard<std::mutex> lock(ctx->protect_mu);
        ctx->protect.clear();
    }
    // Drop PersistentRefs then GC so BackingStore deleters can run.
    Memory::gc();
    Memory::gc();
    drainReclaimedBufferDeleters();
    {
        std::unique_lock<std::mutex> lock(ctx->buffers_mu);
        ctx->buffers_cv.wait(lock, [ctx] { return ctx->in_flight_deallocators == 0; });
    }
    // Force any remaining no-copy buffer finalizers (engine teardown contract).
    while (true) {
        NoCopyPack *pk = nullptr;
        {
            std::lock_guard<std::mutex> lock(ctx->buffers_mu);
            auto it = ctx->pending_buffers.begin();
            if (it == ctx->pending_buffers.end()) break;
            pk = *it;
            ctx->pending_buffers.erase(it);
        }
        if (!pk) continue;
        EscargotBufferDeleter d = nullptr;
        void *u = nullptr;
        {
            std::lock_guard<std::mutex> lock(pk->mu);
            if (!pk->fired) {
                pk->fired = true;
                pk->owner = nullptr;
                d = pk->deleter;
                u = pk->user_data;
                pk->deleter = nullptr;
            }
        }
        if (d) {
            d(u);
        }
        if (pk->refcount.fetch_sub(1, std::memory_order_acq_rel) == 1) {
            delete pk;
        }
    }
    drainReclaimedBufferDeleters();
    {
        std::unique_lock<std::mutex> lock(ctx->buffers_mu);
        ctx->buffers_cv.wait(lock, [ctx] { return ctx->in_flight_deallocators == 0; });
    }

    // Force any remaining External/weak finalizers (engine teardown contract).
    std::vector<EscargotContextOpaque::PendingFinal *> leftover_finals;
    {
        std::lock_guard<std::mutex> lock(ctx->finals_mu);
        leftover_finals.swap(ctx->pending_finals);
    }
    for (auto *pf : leftover_finals) {
        if (!pf) continue;
        if (!pf->fired) {
            pf->fired = true;
            if (pf->fire) pf->fire(pf->data);
        }
        delete pf;
    }

    delete ctx;
}

extern "C" void escargot_context_set_opaque(EscargotContext *ctx, void *opaque) {
    if (ctx) ctx->opaque = opaque;
}
extern "C" void *escargot_context_get_opaque(EscargotContext *ctx) {
    return ctx ? ctx->opaque : nullptr;
}

#ifdef ESCARGOT_DEBUGGER
extern "C" bool escargot_debugger_attach(EscargotContext *ctx, EscargotDebugSourceFn source_cb,
                                           EscargotDebugBreakLocationsFn break_locations_cb,
                                           EscargotDebugLocationFn location_cb,
                                           EscargotDebuggerStatementFn debugger_cb, void *user) {
    if (!ctx || !ctx->ctx.get() || !source_cb) return false;
    if (ctx->ctx.get()->isDebuggerRunning()) return false;
    ctx->debug_source_cb = source_cb;
    ctx->debug_break_locations_cb = break_locations_cb;
    ctx->debug_location_cb = location_cb;
    ctx->debug_statement_cb = debugger_cb;
    ctx->debug_user = user;
    ctx->debug_execution_enabled = false;
    ctx->debug_operations = nullptr;
    ctx->debug_depth = 0;
    ctx->debug_location_repeat = false;
    ctx->debug_location_breakpoint_target = false;
    return ctx->ctx.get()->initDebuggerClient(new BridgeDebuggerClient(ctx));
}

extern "C" void escargot_debugger_set_execution(EscargotContext *ctx, bool enabled) {
    if (!ctx || !ctx->ctx.get() || !ctx->ctx.get()->isDebuggerRunning()) return;
    ctx->debug_execution_enabled = enabled;
    if (enabled) ctx->ctx.get()->setAsAlwaysStopState();
}

extern "C" void escargot_debugger_detach(EscargotContext *ctx) {
    if (!ctx || !ctx->ctx.get()) return;
    ctx->debug_execution_enabled = false;
    ctx->debug_operations = nullptr;
    ctx->debug_depth = 0;
    ctx->debug_location_repeat = false;
    ctx->debug_location_breakpoint_target = false;
    if (ctx->ctx.get()->isDebuggerRunning()) (void)ctx->ctx.get()->disableDebugger();
    ctx->debug_codes.clear();
    ctx->debug_source_cb = nullptr;
    ctx->debug_break_locations_cb = nullptr;
    ctx->debug_location_cb = nullptr;
    ctx->debug_statement_cb = nullptr;
    ctx->debug_user = nullptr;
}

extern "C" int escargot_debugger_copy_stack(EscargotContext *ctx, EscargotDebugFrame *out, int max) {
    if (!ctx || !ctx->debug_operations || !out || max <= 0) return 0;
    DebuggerOperationsRef::DebuggerStackTraceDataVector stack;
    ctx->debug_operations->getStackTrace(stack);
    const int count = std::min<int>(max, static_cast<int>(stack.size()));
    for (int i = 0; i < count; ++i) {
        auto &frame = out[i];
        std::memset(&frame, 0, sizeof(frame));
        const std::string name = DebuggerOperationsRef::getFunctionName(stack[i].weakCodeRef)->toStdUTF8String();
        auto found = ctx->debug_codes.find(stack[i].weakCodeRef);
        const std::string filename = found == ctx->debug_codes.end() ? std::string() : found->second.filename;
        std::snprintf(frame.name, sizeof(frame.name), "%s", name.c_str());
        std::snprintf(frame.filename, sizeof(frame.filename), "%s", filename.c_str());
        frame.line = static_cast<int>(stack[i].line);
        frame.column = static_cast<int>(stack[i].column);
        frame.script_tag = found == ctx->debug_codes.end() ? 0 : found->second.tag;
    }
    return count;
}

extern "C" int escargot_debugger_depth(EscargotContext *ctx) {
    return ctx && ctx->debug_operations ? ctx->debug_depth : 0;
}

extern "C" uint64_t escargot_debugger_frame_token(EscargotContext *ctx) {
    if (!ctx || !ctx->debug_operations) return 0;
    return ctx->debug_operations->frameToken();
}

extern "C" bool escargot_debugger_location_is_repeat(EscargotContext *ctx) {
    return ctx && ctx->debug_operations && ctx->debug_location_repeat;
}

extern "C" bool escargot_debugger_location_is_breakpoint_target(EscargotContext *ctx) {
    return ctx && ctx->debug_operations && ctx->debug_location_breakpoint_target;
}

extern "C" EscargotValue escargot_debugger_scope(EscargotContext *ctx, int frame, int scope_index) {
    if (!ctx || !ctx->debug_operations || frame < 0 || scope_index < 0) return nullptr;
    DebuggerOperationsRef::DebuggerStackTraceDataVector stack;
    ctx->debug_operations->getStackTrace(stack);
    if (static_cast<size_t>(frame) >= stack.size() || stack[frame].depth == SIZE_MAX) return nullptr;
    const uint32_t state_index = static_cast<uint32_t>(stack[frame].depth);
    DebuggerOperationsRef::LexicalScopeChainVector kinds;
    ctx->debug_operations->getLexicalScopeChain(state_index, kinds);
    auto *state = ctx->debug_operations->executionState();
    auto *object = ObjectRef::create(state, nullptr);
    for (size_t reverse = kinds.size(); reverse > 0; --reverse) {
        const uint32_t index = static_cast<uint32_t>(reverse - 1);
        const auto kind = kinds[index];
        bool seen_function = false;
        for (uint32_t prior = 0; prior < index; ++prior) {
            if (kinds[prior] == DebuggerOperationsRef::FUNCTION_ENVIRONMENT) {
                seen_function = true;
                break;
            }
        }
        bool include = false;
        if (scope_index == 0) {
            include = kind != DebuggerOperationsRef::GLOBAL_ENVIRONMENT && !seen_function;
        } else if (scope_index == 1) {
            include = kind != DebuggerOperationsRef::GLOBAL_ENVIRONMENT && seen_function;
        } else if (scope_index == 2) {
            include = kind == DebuggerOperationsRef::GLOBAL_ENVIRONMENT;
        }
        if (include) {
            const auto properties = ctx->debug_operations->getLexicalScopeChainProperties(state_index, index);
            for (size_t property_index = 0; property_index < properties.size(); ++property_index) {
                const auto &property = properties[property_index];
                if (property.key && property.value.hasValue()) {
                    // Walk outward-to-inward so inner bindings replace outer ones.
                    object->defineDataProperty(state, property.key, const_cast<ValueRef *>(property.value.value()), true, true, true);
                }
            }
        }
    }
    return retain(ctx, object);
}

extern "C" EscargotValue escargot_debugger_this(EscargotContext *ctx, int frame) {
    if (!ctx || !ctx->debug_operations || frame < 0) return nullptr;
    DebuggerOperationsRef::DebuggerStackTraceDataVector stack;
    ctx->debug_operations->getStackTrace(stack);
    if (static_cast<size_t>(frame) >= stack.size() || stack[frame].depth == SIZE_MAX) return nullptr;
    return retain(ctx, ctx->debug_operations->frameThis(static_cast<uint32_t>(stack[frame].depth)));
}

extern "C" EscargotValue escargot_debugger_eval_frame(EscargotContext *ctx, int frame,
                                                        const char *expr, size_t expr_len,
                                                        EscargotValue *out_exception) {
    if (out_exception) *out_exception = nullptr;
    if (!ctx || !ctx->debug_operations || !expr) return nullptr;
    if (frame != 0) {
        if (out_exception) *out_exception = retain(ctx, static_cast<ValueRef *>(debuggerError(ctx, "Escargot supports evaluation only in the top paused frame")));
        return nullptr;
    }
    ValueRef *exception = nullptr;
    ValueRef *result = ctx->debug_operations->evalValue(StringRef::createFromUTF8(expr, expr_len), exception);
    if (exception) {
        if (out_exception) *out_exception = retain(ctx, exception);
        return nullptr;
    }
    return retain(ctx, result);
}
#else
extern "C" bool escargot_debugger_attach(EscargotContext *, EscargotDebugSourceFn, EscargotDebugBreakLocationsFn,
                                           EscargotDebugLocationFn, EscargotDebuggerStatementFn, void *) { return false; }
extern "C" void escargot_debugger_set_execution(EscargotContext *, bool) {}
extern "C" void escargot_debugger_detach(EscargotContext *) {}
extern "C" int escargot_debugger_copy_stack(EscargotContext *, EscargotDebugFrame *, int) { return 0; }
extern "C" int escargot_debugger_depth(EscargotContext *) { return 0; }
extern "C" uint64_t escargot_debugger_frame_token(EscargotContext *) { return 0; }
extern "C" bool escargot_debugger_location_is_repeat(EscargotContext *) { return false; }
extern "C" bool escargot_debugger_location_is_breakpoint_target(EscargotContext *) { return false; }
extern "C" EscargotValue escargot_debugger_scope(EscargotContext *, int, int) { return nullptr; }
extern "C" EscargotValue escargot_debugger_this(EscargotContext *, int) { return nullptr; }
extern "C" EscargotValue escargot_debugger_eval_frame(EscargotContext *, int, const char *, size_t, EscargotValue *out_exception) {
    if (out_exception) *out_exception = nullptr;
    return nullptr;
}
#endif

static EscargotEvalResult escargot_eval_impl(EscargotContext *c, const char *src, size_t src_len,
                                             const char *filename, size_t filename_len,
                                             bool stringify_result) {
    struct AtExitDrain {
        ~AtExitDrain() { drainReclaimedBufferDeleters(); }
    } drain_guard;
    EscargotEvalResult out{ESCARGOT_EVAL_SUCCESS, nullptr, 0, nullptr, 0};
    try {
        if (!c || !c->ctx.get() || !src) {
            escargotEvalSetNativeErr(out, "invalid context");
            return out;
        }
#ifdef JSBAY_TESTING
        extern void escargotTestInjectEvalFaultBeforeParser();
        escargotTestInjectEvalFaultBeforeParser();
#endif
        auto source = StringRef::createFromUTF8(src, src_len);
        auto fname = StringRef::createFromUTF8(filename ? filename : "", filename_len);
        auto parsed = c->ctx.get()->scriptParser()->initializeScript(source, fname, false);
        if (!parsed.isSuccessful()) {
            std::string emsg;
            if (parsed.parseErrorMessage) emsg = parsed.parseErrorMessage->toStdUTF8String();
            if (emsg.empty()) emsg = "parse error";
            escargotEvalSetErrStr(out, emsg);
            return out;
        }
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, ScriptRef *script) -> ValueRef * {
                return script->execute(state);
            },
            parsed.script.get());
        if (!er.isSuccessful()) {
            std::string msg;
            if (auto *s = er.resultOrErrorToString(c->ctx.get())) msg = s->toStdUTF8String();
            if (msg.empty()) msg = "JavaScript error";
            // resultOrErrorToString often omits sourceURL; append for host/tests.
            if (filename && filename_len) {
                std::string url(filename, filename_len);
                if (!url.empty() && msg.find(url) == std::string::npos) {
                    msg.append("\n    at ");
                    msg.append(url);
                }
            }
            escargotEvalSetErrStr(out, msg);
            return out;
        }
        if (!stringify_result) {
            return out;
        }
        ValueRef *result = er.result;
        if (!result || result->isUndefined() || result->isNull()) return out;
        if (result->isObject()) {
            if (!c->pristine_json_stringify.get()) {
                escargotEvalSetNativeErr(out, "JSON serialization is unavailable");
                return out;
            }
            auto stringify = Evaluator::execute(c->ctx.get(),
                [](ExecutionStateRef *state, ValueRef *value, ValueRef *stringify_fn) -> ValueRef * {
                    ValueRef *args[] = {value};
                    return stringify_fn->call(state, ValueRef::createUndefined(), 1, args);
                },
                result, c->pristine_json_stringify.get());
            if (!stringify.isSuccessful()) {
                std::string message;
                if (auto *error_text = stringify.resultOrErrorToString(c->ctx.get())) message = error_text->toStdUTF8String();
                if (message.empty()) message = "JavaScript error";
                escargotEvalSetErrStr(out, message);
                return out;
            }
            if (!stringify.result || stringify.result->isUndefined()) return out;
            if (!stringify.result->isString()) {
                escargotEvalSetNativeErr(out, "JSON serialization returned a non-string value");
                return out;
            }
            std::string utf8 = stringify.result->asString()->toStdUTF8String();
            char *p = dupCString(utf8);
            if (!p) {
                out.status = ESCARGOT_EVAL_OUT_OF_MEMORY;
                return out;
            }
            escargotEvalSetResult(out, p, utf8.size());
        } else {
            size_t n = 0;
            char *p = escargot_value_to_utf8_n(c, result, &n);
            if (!p) {
                out.status = ESCARGOT_EVAL_OUT_OF_MEMORY;
                return out;
            }
            escargotEvalSetResult(out, p, n);
        }
        return out;
    } catch (const std::bad_alloc &) {
        clearEvalResult(out);
        out.status = ESCARGOT_EVAL_OUT_OF_MEMORY;
        return out;
    } catch (const std::exception &e) {
        clearEvalResult(out);
        escargotEvalSetNativeErr(out, e.what());
        return out;
    } catch (...) {
        clearEvalResult(out);
        escargotEvalSetNativeErr(out, "Unknown native evaluation failure");
        return out;
    }
}

extern "C" EscargotEvalResult escargot_eval(EscargotContext *c, const char *src, size_t src_len,
                                            const char *filename, size_t filename_len) {
    return escargot_eval_impl(c, src, src_len, filename, filename_len, true);
}

extern "C" EscargotEvalResult escargot_eval_discarding_result(EscargotContext *c, const char *src,
                                                              size_t src_len, const char *filename,
                                                              size_t filename_len) {
    return escargot_eval_impl(c, src, src_len, filename, filename_len, false);
}

struct EscargotEvalFaultProbe {
    int escaped_exception;
    int status;
    int has_result;
};

#ifdef JSBAY_TESTING
namespace {
thread_local int g_escargot_eval_test_fault = 0;
thread_local bool g_escargot_utf16_test_fault = false;
}

bool escargotTestFailUtf16Extraction() {
    if (!g_escargot_utf16_test_fault) return false;
    g_escargot_utf16_test_fault = false;
    return true;
}

struct EscargotUtf16FaultProbe {
    int escaped_exception;
    int has_result;
};

extern "C" EscargotUtf16FaultProbe escargot_test_probe_utf16_fault(
    EscargotContext *c, EscargotValue v, size_t *out_len) {
    g_escargot_utf16_test_fault = true;
    try {
        uint16_t *result = escargot_value_to_utf16_n(c, v, out_len);
        std::free(result);
        return EscargotUtf16FaultProbe{0, result != nullptr};
    } catch (...) {
        return EscargotUtf16FaultProbe{1, 0};
    }
}

extern "C" void escargot_test_arm_eval_fault(int fault) {
    g_escargot_eval_test_fault = fault;
}

bool escargotTestFailErrorTextAllocation() {
    if (g_escargot_eval_test_fault != 2) return false;
    g_escargot_eval_test_fault = 0;
    return true;
}

void escargotTestInjectEvalFaultBeforeParser() {
    const int fault = g_escargot_eval_test_fault;
    if (fault != 1 && fault != 3 && fault != 4) return;
    if (fault != 4) g_escargot_eval_test_fault = 0;
    if (fault == 1) throw std::bad_alloc();
    throw std::runtime_error("injected native evaluation failure");
}

bool escargotTestFailNativeErrorTextAllocation() {
    if (g_escargot_eval_test_fault != 4) return false;
    g_escargot_eval_test_fault = 0;
    return true;
}

extern "C" EscargotEvalFaultProbe escargot_test_probe_eval_fault(
    EscargotContext *c, int discard_result, int fault, const char *src, size_t src_len,
    const char *filename, size_t filename_len) {
    escargot_test_arm_eval_fault(fault);
    try {
        EscargotEvalResult result = discard_result
            ? escargot_eval_discarding_result(c, src, src_len, filename, filename_len)
            : escargot_eval(c, src, src_len, filename, filename_len);
        EscargotEvalFaultProbe probe{0, static_cast<int>(result.status), result.result != nullptr};
        escargot_eval_result_free(result);
        return probe;
    } catch (const std::bad_alloc &) {
        return EscargotEvalFaultProbe{1, 0, 0};
    } catch (...) {
        return EscargotEvalFaultProbe{2, 0, 0};
    }
}
#else
extern "C" void escargot_test_arm_eval_fault(int) {}

extern "C" EscargotEvalFaultProbe escargot_test_probe_eval_fault(
    EscargotContext *c, int discard_result, int, const char *src, size_t src_len,
    const char *filename, size_t filename_len) {
    try {
        EscargotEvalResult result = discard_result
            ? escargot_eval_discarding_result(c, src, src_len, filename, filename_len)
            : escargot_eval(c, src, src_len, filename, filename_len);
        EscargotEvalFaultProbe probe{0, static_cast<int>(result.status), result.result != nullptr};
        escargot_eval_result_free(result);
        return probe;
    } catch (const std::bad_alloc &) {
        return EscargotEvalFaultProbe{1, 0, 0};
    } catch (...) {
        return EscargotEvalFaultProbe{2, 0, 0};
    }
}
#endif

extern "C" void escargot_eval_result_free(EscargotEvalResult r) {
    std::free(r.result);
    std::free(r.err);
}

extern "C" EscargotValue escargot_undefined(void) { return ValueRef::createUndefined(); }
extern "C" EscargotValue escargot_null(void) { return ValueRef::createNull(); }
extern "C" EscargotValue escargot_new_bool(bool v) { return ValueRef::create(v); }
extern "C" EscargotValue escargot_new_int32(int32_t v) { return ValueRef::create((int)v); }
extern "C" EscargotValue escargot_new_float64(double v) { return ValueRef::create(v); }

extern "C" EscargotValue escargot_new_string(EscargotContext *c, const char *utf8, size_t len) {
    if (!c || (len != 0 && !utf8)) return nullptr;
    try {
        return retain(c, StringRef::createFromUTF8(utf8 ? utf8 : "", len));
    } catch (...) { return nullptr; }
}
extern "C" EscargotValue escargot_new_string_utf16(EscargotContext *c, const uint16_t *utf16, size_t len) {
    if (!c || (len != 0 && !utf16)) return nullptr;
    try {
        std::u16string text;
        text.resize(len);
        for (size_t i = 0; i < len; ++i) text[i] = static_cast<char16_t>(utf16[i]);
        return retain(c, StringRef::createFromUTF16(text.data(), text.size()));
    } catch (...) { return nullptr; }
}

extern "C" EscargotValue escargot_new_object(EscargotContext *c) {
    if (!c) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state) -> ValueRef * { return ObjectRef::create(state); });
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" EscargotValue escargot_new_array(EscargotContext *c, uint32_t len) {
    if (!c) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, uint32_t n) -> ValueRef * {
            return ArrayObjectRef::create(state, (uint64_t)n);
        },
        len);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" EscargotValue escargot_dup(EscargotContext *c, EscargotValue v) {
    if (!c || !v) return v;
    return retain(c, asVal(v));
}

extern "C" void escargot_free_value(EscargotContext *c, EscargotValue v) { release(c, asVal(v)); }

extern "C" bool escargot_is_undefined(EscargotValue v) { return !v || asVal(v)->isUndefined(); }
extern "C" bool escargot_is_null(EscargotValue v) { return v && asVal(v)->isNull(); }
extern "C" bool escargot_is_bool(EscargotValue v) { return v && asVal(v)->isBoolean(); }
extern "C" bool escargot_is_number(EscargotValue v) { return v && asVal(v)->isNumber(); }
extern "C" bool escargot_is_string(EscargotValue v) { return v && asVal(v)->isString(); }
extern "C" bool escargot_is_symbol(EscargotValue v) { return v && asVal(v)->isSymbol(); }
extern "C" bool escargot_is_object(EscargotValue v) { return v && asVal(v)->isObject(); }
extern "C" bool escargot_is_array(EscargotContext *, EscargotValue v) {
    return v && asVal(v)->isArrayObject();
}
extern "C" bool escargot_is_function(EscargotContext *, EscargotValue v) {
    return v && (asVal(v)->isFunctionObject() || asVal(v)->isCallable());
}

extern "C" bool escargot_is_constructor(EscargotContext *, EscargotValue v) {
    // IsConstructor: bound functions and constructible Proxies are constructors even though neither is a plain function object.
    if (!v) return false;
    return asVal(v)->isConstructible();
}

// ECMAScript ToBoolean. Objects/symbols are always true; 0/NaN/-0, "", 0n, null, undefined are false.
extern "C" bool escargot_to_bool(EscargotContext *c, EscargotValue v) {
    if (!v) return false;
    ValueRef *val = asVal(v);
    if (val->isUndefined() || val->isNull()) return false;
    if (val->isBoolean()) return val->asBoolean();
    if (val->isNumber()) {
        double d = val->asNumber();
        return d != 0.0 && !std::isnan(d);
    }
    if (val->isString()) return val->asString()->length() != 0;
    if (val->isSymbol() || val->isObject()) return true;
    // BigInt (and any remaining): Boolean(v) — only 0n is falsy.
    if (!c) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *arg) -> ValueRef * {
            auto *Boolean = state->context()->globalObject()->get(
                state, StringRef::createFromASCII("Boolean"));
            ValueRef *args[] = {arg};
            return Boolean->call(state, ValueRef::createUndefined(), 1, args);
        },
        val);
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}
// ECMAScript ToInt32 without float→int32 UB for out-of-range finite numbers.
static int32_t escargotToInt32Number(double d) {
    if (std::isnan(d) || std::isinf(d) || d == 0.0) return 0;
    double truncated = std::trunc(d);
    constexpr double kTwo32 = 4294967296.0;
    double mod = std::fmod(truncated, kTwo32);
    if (mod < 0.0) mod += kTwo32;
    if (mod >= 2147483648.0) return static_cast<int32_t>(mod - kTwo32);
    return static_cast<int32_t>(mod);
}

// ECMAScript ToNumber into *out. On failure sets pending throw and returns false. Prefer ToNumber semantics (unary +) over Number(...): BigInt must TypeError like QuickJS/JSC.
static bool escargotToNumber(EscargotContext *c, EscargotValue v, double *out) {
    if (!out) return false;
    if (!v) {
        *out = std::numeric_limits<double>::quiet_NaN(); // ToNumber(undefined)
        return true;
    }
    ValueRef *val = asVal(v);
    if (val->isNumber()) {
        *out = val->asNumber();
        return true;
    }
    if (val->isBoolean()) {
        *out = val->asBoolean() ? 1.0 : 0.0;
        return true;
    }
    if (val->isNull()) {
        *out = 0.0;
        return true;
    }
    if (val->isUndefined()) {
        *out = std::numeric_limits<double>::quiet_NaN();
        return true;
    }
    if (!c) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *arg) -> ValueRef * {
            // ToNumber (throws TypeError for BigInt / ToPrimitive→BigInt); not Number(...).
            return ValueRef::create(arg->toNumber(state));
        },
        val);
    if (!er.isSuccessful()) {
        c->pending_throw.clear();
        c->pending_throw_set = false;
        if (c->pending_throw_value) {
            escargot_free_value(c, c->pending_throw_value);
            c->pending_throw_value = nullptr;
        }
        if (er.error) {
            c->pending_throw_value = retain(c, er.error.value());
        } else {
            c->pending_throw = "TypeError";
            c->pending_throw_set = true;
        }
        return false;
    }
    if (!er.result || !er.result->isNumber()) return false;
    *out = er.result->asNumber();
    return true;
}

extern "C" bool escargot_to_int32(EscargotContext *c, EscargotValue v, int32_t *out) {
    if (!out) return false;
    double d = 0;
    if (!escargotToNumber(c, v, &d)) return false;
    *out = escargotToInt32Number(d);
    return true;
}
extern "C" bool escargot_to_float64(EscargotContext *c, EscargotValue v, double *out) {
    return escargotToNumber(c, v, out);
}

extern "C" char *escargot_value_to_utf8(EscargotContext *c, EscargotValue v) {
    if (!c) return nullptr;
    // Null handle is the undefined sentinel; ToString → "undefined".
    ValueRef *val = v ? asVal(v) : ValueRef::createUndefined();
    return stringRefToUtf8(val->toStringWithoutException(c->ctx.get()));
}
/* Length-aware UTF-8 (preserves embedded NUL). Caller frees; *out_len is byte length excluding terminator. */
extern "C" char *escargot_value_to_utf8_n(EscargotContext *c, EscargotValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c) return nullptr;
    ValueRef *val = v ? asVal(v) : ValueRef::createUndefined();
    StringRef *s = val->toStringWithoutException(c->ctx.get());
    if (!s) return nullptr;
    std::string utf8 = s->toStdUTF8String();
    if (out_len) *out_len = utf8.size();
    return dupCString(utf8);
}
extern "C" uint16_t *escargot_value_to_utf16_n(EscargotContext *c, EscargotValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !v || !asVal(v)->isString()) return nullptr;
    try {
#ifdef JSBAY_TESTING
    if (escargotTestFailUtf16Extraction()) throw std::bad_alloc();
#endif
        StringRef::StringBufferAccessDataRef data = asVal(v)->asString()->stringBufferAccessData();
        if (data.length > SIZE_MAX / sizeof(uint16_t)) return nullptr;
        const size_t bytes = data.length * sizeof(uint16_t);
        auto *out = static_cast<uint16_t *>(std::malloc(bytes == 0 ? sizeof(uint16_t) : bytes));
        if (!out) return nullptr;
        for (size_t i = 0; i < data.length; ++i) out[i] = data.charAt(i);
        if (out_len) *out_len = data.length;
        return out;
    } catch (...) {
        if (out_len) *out_len = 0;
        return nullptr;
    }
}

extern "C" char *escargot_json_stringify(EscargotContext *c, EscargotValue v) {
    if (!c || !v || !c->pristine_json_stringify.get()) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *val, ValueRef *stringify) -> ValueRef * {
            ValueRef *args[] = {val};
            return stringify->call(state, ValueRef::createUndefined(), 1, args);
        },
        asVal(v), c->pristine_json_stringify.get());
    if (!er.isSuccessful() || !er.result || !er.result->isString()) return nullptr;
    return stringRefToUtf8(er.result->asString());
}

extern "C" EscargotValue escargot_json_parse(EscargotContext *c, const char *utf8, size_t len) {
    if (!c || !c->pristine_json_parse.get()) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, const char *u, size_t n, ValueRef *parse) -> ValueRef * {
            ValueRef *args[] = {StringRef::createFromUTF8(u ? u : "", n)};
            return parse->call(state, ValueRef::createUndefined(), 1, args);
        },
        utf8, len, c->pristine_json_parse.get());
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" EscargotValue escargot_get_global(EscargotContext *c) {
    if (!c) return nullptr;
    return retain(c, c->ctx.get()->globalObject());
}

extern "C" EscargotValue escargot_get_property(EscargotContext *c, EscargotValue obj, const char *key) {
    // GetV via toObject; non-result path collapses TypeError to nullptr.
    if (!c || !obj || !key) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k) -> ValueRef * {
            ObjectRef *target = o->toObject(state);
            return target->get(state, StringRef::createFromUTF8(k, std::strlen(k)));
        },
        asVal(obj), key);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" bool escargot_set_property(EscargotContext *c, EscargotValue obj, const char *key, EscargotValue val) {
    if (!c || !obj || !key) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k, ValueRef *v) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            bool ok = o->asObject()->set(state, StringRef::createFromUTF8(k, std::strlen(k)),
                v ? v : ValueRef::createUndefined());
            return ValueRef::create(ok);
        },
        asVal(obj), key, asVal(val));
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

extern "C" bool escargot_has_property(EscargotContext *c, EscargotValue obj, const char *key) {
    if (!c || !obj || !key) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            return ValueRef::create(o->asObject()->has(state,
                StringRef::createFromUTF8(k, std::strlen(k))));
        },
        asVal(obj), key);
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

struct CallPack {
    ValueRef *fn;
    ValueRef *this_val;
    ValueRef **argv;
    size_t argc;
};

extern "C" EscargotValue escargot_call(EscargotContext *c, EscargotValue fn, EscargotValue this_val,
                                       const EscargotValue *args, size_t argc, char **out_err) {
    if (out_err) *out_err = nullptr;
    if (!c || !fn) {
        if (out_err) *out_err = dupCString("invalid call");
        return nullptr;
    }
    std::vector<ValueRef *> argv(argc);
    for (size_t i = 0; i < argc; i++) argv[i] = args[i] ? asVal(args[i]) : ValueRef::createUndefined();
    CallPack pack{asVal(fn), this_val ? asVal(this_val) : nullptr, argv.data(), argc};
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, CallPack *p) -> ValueRef * {
            ValueRef *recv = p->this_val ? p->this_val : ValueRef::createUndefined();
            return p->fn->call(state, recv, p->argc, p->argv);
        },
        &pack);
    if (!er.isSuccessful()) {
        if (out_err) *out_err = stringRefToUtf8(er.resultOrErrorToString(c->ctx.get()));
        return nullptr;
    }
    return retain(c, er.result);
}

// Zig exports this so Escargot job drains honor stop/interrupt/budget the same way QuickJS does between jobs.
extern "C" bool jsbay_escargot_should_stop_pending_job_drain(int32_t instance_id);

static int32_t escargotInstanceIdFromOpaque(EscargotContextOpaque *c) {
    if (!c || !c->opaque) return 0;
    return static_cast<int32_t>(reinterpret_cast<uintptr_t>(c->opaque) & 0xffffffffu);
}

static bool shouldStopPendingJobDrain(EscargotContextOpaque *c) {
    const int32_t id = escargotInstanceIdFromOpaque(c);
    if (id == 0) return false;
    return jsbay_escargot_should_stop_pending_job_drain(id);
}

// Drain microtasks with a stop/deadline check between jobs so self-replenishing Promise chains cannot pin the engine thread past threadStop.
static void drainPendingJobsChecked(EscargotContextOpaque *c) {
    if (!c || !c->rt || !c->rt->vm.get()) return;
    auto *vm = c->rt->vm.get();
    while (vm->hasPendingJob()) {
        if (shouldStopPendingJobDrain(c)) break;
        (void)vm->executePendingJob();
    }
}

extern "C" void escargot_process_pending_jobs(EscargotContext *c) {
    if (!c) return;
    drainPendingJobsChecked(c);
    {
        std::lock_guard<std::mutex> lock(c->rejection_mu);
        sweepEscargotDeadWeakLocked(c);
    }
    flushPendingRejections(c);
}

extern "C" void escargot_set_rejection_tracker(EscargotContext *c, int32_t instance_id,
                                              void (*fn)(int32_t, bool, const char *, size_t, void *),
                                              void *userdata) {
    if (!c) return;
    std::lock_guard<std::mutex> lock(c->rejection_mu);
    if (!fn) {
        c->rejection_fn = nullptr;
        c->rejection_userdata = nullptr;
        c->rejection_instance_id = 0;
        if (!c->error_observer_fn) clearPendingRejectionsLocked(c);
        return;
    }
    c->rejection_fn = fn;
    c->rejection_userdata = userdata;
    c->rejection_instance_id = instance_id;
    if (!c->rejection_hook_on_vm && c->rt && c->rt->vm.get()) {
        c->rt->vm.get()->registerPromiseRejectCallback(&onPromiseRejectCallback);
        c->rejection_hook_on_vm = true;
    }
}


static EscargotContextOpaque *contextFromRef(ContextRef *cref) {
    if (!cref) return nullptr;
    std::lock_guard<std::mutex> lock(g_ctx_map_mu);
    auto it = g_ctx_map.find(cref);
    return it == g_ctx_map.end() ? nullptr : it->second;
}

extern "C" EscargotValueResult escargot_eval_value(EscargotContext *c, const char *src, size_t src_len,
                                                   const char *filename, size_t filename_len) {
    EscargotValueResult out{nullptr, nullptr};
    if (!c || !c->ctx.get() || !src) {
        out.err = dupCString("invalid context");
        return out;
    }
    auto source = StringRef::createFromUTF8(src, src_len);
    auto fname = StringRef::createFromUTF8(filename ? filename : "", filename_len);
    auto parsed = c->ctx.get()->scriptParser()->initializeScript(source, fname, false);
    if (!parsed.isSuccessful()) {
        // Keep diagnostic text in err; also retain a real Error object so hosts can inspect name/message (typed_eval synthesizes a string when value is null).
        out.err = stringRefToUtf8(parsed.parseErrorMessage);
        if (!out.err) out.err = dupCString("parse error");
        auto code = parsed.parseErrorCode;
        if (code == ErrorObjectRef::Code::None) code = ErrorObjectRef::Code::SyntaxError;
        StringRef *msg = parsed.parseErrorMessage ? parsed.parseErrorMessage : StringRef::emptyString();
        auto er_parse = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, ErrorObjectRef::Code ec, StringRef *m) -> ValueRef * {
                auto *err = ErrorObjectRef::create(state, ec, m);
                err->updateStackTraceData(state);
                return err;
            },
            code, msg);
        if (er_parse.isSuccessful() && er_parse.result) {
            out.value = retain(c, er_parse.result);
        }
        return out;
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ScriptRef *script) -> ValueRef * {
            return script->execute(state);
        },
        parsed.script.get());
    if (!er.isSuccessful()) {
        // Retain the thrown value when possible; also surface string form.
        if (er.error) {
            out.value = retain(c, er.error.value());
        }
        out.err = stringRefToUtf8(er.resultOrErrorToString(c->ctx.get()));
        if (!out.err) out.err = dupCString("JavaScript error");
        return out;
    }
    out.value = retain(c, er.result);
    return out;
}

extern "C" void escargot_value_result_free_err(EscargotValueResult r) {
    if (r.err) std::free(r.err);
}

extern "C" EscargotValue escargot_get_index(EscargotContext *c, EscargotValue obj, uint32_t index) {
    if (!c || !obj) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, uint32_t i) -> ValueRef * {
            if (!o->isObject()) return ValueRef::createUndefined();
            return o->asObject()->getIndexedProperty(state, ValueRef::create(i));
        },
        asVal(obj), index);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" bool escargot_set_index(EscargotContext *c, EscargotValue obj, uint32_t index, EscargotValue val) {
    if (!c || !obj) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, uint32_t i, ValueRef *v) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            bool ok = o->asObject()->setIndexedProperty(state, ValueRef::create(i), v ? v : ValueRef::createUndefined());
            return ValueRef::create(ok);
        },
        asVal(obj), index, asVal(val));
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

extern "C" bool escargot_set_length(EscargotContext *c, EscargotValue obj, uint32_t length) {
    if (!c || !obj) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, uint32_t len) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            bool ok = o->asObject()->set(state, StringRef::createFromASCII("length"), ValueRef::create((double)len));
            return ValueRef::create(ok);
        },
        asVal(obj), length);
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

extern "C" bool escargot_define_data_property(EscargotContext *c, EscargotValue obj, const char *key,
                                             EscargotValue val, bool writable) {
    if (!c || !obj || !key) return false;
    // Reject embedded NUL in key (C strlen contract).
    size_t key_len = strlen(key);
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k, size_t klen, ValueRef *v, bool w) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            auto name = StringRef::createFromUTF8(k, klen);
            bool ok = o->asObject()->defineDataProperty(state, name, v ? v : ValueRef::createUndefined(), w, true, true);
            return ValueRef::create(ok);
        },
        asVal(obj), key, key_len, asVal(val), writable);
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

extern "C" EscargotValue escargot_new_symbol(EscargotContext *c, const char *desc, size_t desc_len) {
    if (!c) return nullptr;
    // newSymbol always creates Symbol(desc), including Symbol("") when desc_len is 0; never omit the description (Symbol() would leave .description undefined).
    OptionalRef<StringRef> d = StringRef::createFromUTF8(desc ? desc : "", desc ? desc_len : 0);
    SymbolRef *sym = SymbolRef::create(d);
    return retain(c, sym);
}

extern "C" EscargotValue escargot_symbol_for(EscargotContext *c, const char *key, size_t key_len) {
    if (!c || !c->rt || !c->rt->vm.get()) return nullptr;
    StringRef *k = StringRef::createFromUTF8(key ? key : "", key ? (key_len ? key_len : strlen(key)) : 0);
    SymbolRef *sym = SymbolRef::fromGlobalSymbolRegistry(c->rt->vm.get(), k);
    return retain(c, sym);
}

extern "C" bool escargot_strict_equal(EscargotContext *c, EscargotValue a, EscargotValue b) {
    if (!c) return a == b;
    // undefined/null/immediates: equalsTo still needs an ExecutionState
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *lhs, ValueRef *rhs) -> ValueRef * {
            ValueRef *l = lhs ? lhs : ValueRef::createUndefined();
            ValueRef *r = rhs ? rhs : ValueRef::createUndefined();
            return ValueRef::create(l->equalsTo(state, r));
        },
        asVal(a), asVal(b));
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

extern "C" uint32_t escargot_get_length(EscargotContext *c, EscargotValue obj) {
    if (!c || !obj) return 0;
    // Primitives: String has a length (UTF-16 code units), matching QuickJS/JSC getLength.
    if (asVal(obj)->isString()) {
        return (uint32_t)asVal(obj)->asString()->length();
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(0u);
            ValueRef *len = o->asObject()->get(state, StringRef::createFromASCII("length"));
            if (!len || !len->isNumber()) return ValueRef::create(0u);
            double d = len->asNumber();
            if (!std::isfinite(d) || d < 0) d = 0;
            if (d > 0xffffffffu) d = 0xffffffffu;
            return ValueRef::create((uint32_t)d);
        },
        asVal(obj));
    if (!er.isSuccessful() || !er.result || !er.result->isNumber()) return 0;
    // Lengths above INT32_MAX are stored as doubles, and ValueRef::asUInt32 only accepts int32/uint32 values.
    return static_cast<uint32_t>(er.result->asNumber());
}

extern "C" bool escargot_is_date(EscargotContext *c, EscargotValue v) {
    (void)c;
    return v && asVal(v)->isDateObject();
}
extern "C" bool escargot_date_to_ms(EscargotContext *c, EscargotValue v, int64_t *out) {
    if (!c || !v || !out || !asVal(v)->isDateObject()) return false;
    double d = asVal(v)->asDateObject()->primitiveValue();
    if (!std::isfinite(d)) return false;
    *out = (int64_t)d;
    return true;
}
extern "C" EscargotValue escargot_new_date(EscargotContext *c, int64_t ms) {
    if (!c) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, int64_t t) -> ValueRef * {
            auto *d = DateObjectRef::create(state);
            d->setTimeValue(t);
            return d;
        },
        ms);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" bool escargot_is_bigint(EscargotValue v) {
    return v && asVal(v)->isBigInt();
}
extern "C" EscargotValue escargot_new_bigint_i64(int64_t v) {
    return BigIntRef::create(v);
}
extern "C" EscargotValue escargot_new_bigint_u64(uint64_t v) {
    return BigIntRef::create(v);
}
extern "C" bool escargot_bigint_to_i64(EscargotValue v, int64_t *out) {
    if (!v || !asVal(v)->isBigInt() || !out) return false;
    *out = asVal(v)->asBigInt()->toInt64();
    return true;
}
extern "C" bool escargot_bigint_to_u64(EscargotValue v, uint64_t *out) {
    if (!v || !asVal(v)->isBigInt() || !out) return false;
    *out = asVal(v)->asBigInt()->toUint64();
    return true;
}

extern "C" bool escargot_is_map(EscargotValue v) { return v && asVal(v)->isMapObject(); }
extern "C" bool escargot_is_set(EscargotValue v) { return v && asVal(v)->isSetObject(); }

extern "C" EscargotValue escargot_new_map(EscargotContext *c) {
    if (!c) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state) -> ValueRef * { return MapObjectRef::create(state); });
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}
extern "C" EscargotValue escargot_new_set(EscargotContext *c) {
    if (!c) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state) -> ValueRef * { return SetObjectRef::create(state); });
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}
extern "C" bool escargot_map_set(EscargotContext *c, EscargotValue map, EscargotValue key, EscargotValue val) {
    if (!c || !map || !asVal(map)->isMapObject()) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *m, ValueRef *k, ValueRef *v) -> ValueRef * {
            m->asMapObject()->set(state, k, v ? v : ValueRef::createUndefined());
            return ValueRef::create(true);
        },
        asVal(map), asVal(key), asVal(val));
    return er.isSuccessful();
}
extern "C" bool escargot_set_add(EscargotContext *c, EscargotValue set, EscargotValue val) {
    if (!c || !set || !asVal(set)->isSetObject()) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *s, ValueRef *v) -> ValueRef * {
            s->asSetObject()->add(state, v ? v : ValueRef::createUndefined());
            return ValueRef::create(true);
        },
        asVal(set), asVal(val));
    return er.isSuccessful();
}
extern "C" size_t escargot_map_size(EscargotContext *c, EscargotValue map) {
    if (!c || !map || !asVal(map)->isMapObject()) return 0;
    size_t out = 0;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *m, size_t *o) -> ValueRef * {
            *o = m->asMapObject()->size(state);
            return ValueRef::createUndefined();
        },
        asVal(map), &out);
    return er.isSuccessful() ? out : 0;
}
extern "C" size_t escargot_set_size(EscargotContext *c, EscargotValue set) {
    if (!c || !set || !asVal(set)->isSetObject()) return 0;
    size_t out = 0;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *s, size_t *o) -> ValueRef * {
            *o = s->asSetObject()->size(state);
            return ValueRef::createUndefined();
        },
        asVal(set), &out);
    return er.isSuccessful() ? out : 0;
}

// Map/Set JSON via JS helpers (keys that are not JSON-friendly).
static char *evalToUtf8(EscargotContext *c, const char *src) {
    auto r = escargot_eval(c, src, std::strlen(src), "<bridge>", 7);
    if (r.status != ESCARGOT_EVAL_SUCCESS) {
        escargot_eval_result_free(r);
        return nullptr;
    }
    char *out = r.result;
    r.result = nullptr;
    escargot_eval_result_free(r);
    return out;
}

extern "C" char *escargot_map_to_json(EscargotContext *c, EscargotValue map) {
    if (!c || !map) return nullptr;
    // Stash map on a temp global slot, stringify, clear.
    ValueRef *g = c->ctx.get()->globalObject();
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob, ValueRef *m) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_map"), m);
            return ValueRef::createUndefined();
        },
        g, asVal(map));
    char *json = evalToUtf8(c,
        "JSON.stringify(Array.from(__jsbay_tmp_map.entries()))");
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_map"),
                                  ValueRef::createUndefined());
            return ValueRef::createUndefined();
        },
        g);
    return json;
}
extern "C" char *escargot_set_to_json(EscargotContext *c, EscargotValue set) {
    if (!c || !set) return nullptr;
    ValueRef *g = c->ctx.get()->globalObject();
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob, ValueRef *s) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_set"), s);
            return ValueRef::createUndefined();
        },
        g, asVal(set));
    char *json = evalToUtf8(c, "JSON.stringify(Array.from(__jsbay_tmp_set.values()))");
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_set"),
                                  ValueRef::createUndefined());
            return ValueRef::createUndefined();
        },
        g);
    return json;
}
extern "C" EscargotValue escargot_new_map_from_json(EscargotContext *c, const char *json, size_t len) {
    if (!c || !json) return nullptr;
    // Assign JSON text then build Map
    auto parsed = escargot_json_parse(c, json, len);
    if (!parsed) return nullptr;
    ValueRef *g = c->ctx.get()->globalObject();
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob, ValueRef *arr) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_arr"), arr);
            return ValueRef::createUndefined();
        },
        g, asVal(parsed));
    release(c, asVal(parsed));
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state) -> ValueRef * {
            // new Map(__jsbay_tmp_arr)
            auto *MapCtor = state->context()->globalObject()->get(
                state, StringRef::createFromASCII("Map"));
            ValueRef *arr = state->context()->globalObject()->get(
                state, StringRef::createFromASCII("__jsbay_tmp_arr"));
            ValueRef *args[] = {arr};
            return MapCtor->construct(state, 1, args);
        });
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_arr"),
                                  ValueRef::createUndefined());
            return ValueRef::createUndefined();
        },
        g);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}
extern "C" EscargotValue escargot_new_set_from_json(EscargotContext *c, const char *json, size_t len) {
    if (!c || !json) return nullptr;
    auto parsed = escargot_json_parse(c, json, len);
    if (!parsed) return nullptr;
    ValueRef *g = c->ctx.get()->globalObject();
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob, ValueRef *arr) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_arr"), arr);
            return ValueRef::createUndefined();
        },
        g, asVal(parsed));
    release(c, asVal(parsed));
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state) -> ValueRef * {
            auto *SetCtor = state->context()->globalObject()->get(
                state, StringRef::createFromASCII("Set"));
            ValueRef *arr = state->context()->globalObject()->get(
                state, StringRef::createFromASCII("__jsbay_tmp_arr"));
            ValueRef *args[] = {arr};
            return SetCtor->construct(state, 1, args);
        });
    Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *glob) -> ValueRef * {
            glob->asObject()->set(state, StringRef::createFromASCII("__jsbay_tmp_arr"),
                                  ValueRef::createUndefined());
            return ValueRef::createUndefined();
        },
        g);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" bool escargot_map_foreach(EscargotContext *c, EscargotValue map, void *cb_ctx, EscargotMapForEachFn cb) {
    if (!c || !map || !cb || !asVal(map)->isMapObject()) return false;
    // Full-fidelity iteration: Array.from(map.entries()) keeps live values (no JSON clone).
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *m) -> ValueRef * {
            ValueRef *g = state->context()->globalObject();
            ValueRef *Array = g->asObject()->get(state, StringRef::createFromASCII("Array"));
            ValueRef *from = Array->asObject()->get(state, StringRef::createFromASCII("from"));
            ValueRef *entriesFn = m->asObject()->get(state, StringRef::createFromASCII("entries"));
            ValueRef *iter = entriesFn->call(state, m, 0, nullptr);
            ValueRef *args[] = {iter};
            return from->call(state, Array, 1, args);
        },
        asVal(map));
    if (!er.isSuccessful() || !er.result) return false;
    EscargotValue arr = retain(c, er.result);
    uint32_t n = escargot_get_length(c, arr);
    bool ok = true;
    for (uint32_t i = 0; i < n; i++) {
        auto pair = escargot_get_index(c, arr, i);
        if (!pair) { ok = false; break; }
        auto key = escargot_get_index(c, pair, 0);
        auto val = escargot_get_index(c, pair, 1);
        escargot_free_value(c, pair);
        if (!cb(c, cb_ctx, key, val)) {
            if (key) escargot_free_value(c, key);
            if (val) escargot_free_value(c, val);
            // Callback false = clean early exit; mapForEach promises true for exhaustion and early stop.
            break;
        }
        if (key) escargot_free_value(c, key);
        if (val) escargot_free_value(c, val);
    }
    escargot_free_value(c, arr);
    return ok;
}
extern "C" bool escargot_set_foreach(EscargotContext *c, EscargotValue set, void *cb_ctx, EscargotSetForEachFn cb) {
    if (!c || !set || !cb || !asVal(set)->isSetObject()) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *s) -> ValueRef * {
            ValueRef *g = state->context()->globalObject();
            ValueRef *Array = g->asObject()->get(state, StringRef::createFromASCII("Array"));
            ValueRef *from = Array->asObject()->get(state, StringRef::createFromASCII("from"));
            ValueRef *args[] = {s};
            return from->call(state, Array, 1, args);
        },
        asVal(set));
    if (!er.isSuccessful() || !er.result) return false;
    EscargotValue arr = retain(c, er.result);
    uint32_t n = escargot_get_length(c, arr);
    bool ok = true;
    for (uint32_t i = 0; i < n; i++) {
        auto val = escargot_get_index(c, arr, i);
        if (!cb(c, cb_ctx, val)) {
            if (val) escargot_free_value(c, val);
            // Callback false = clean early exit; setForEach promises true for exhaustion and early stop.
            break;
        }
        if (val) escargot_free_value(c, val);
    }
    escargot_free_value(c, arr);
    return ok;
}

extern "C" bool escargot_is_array_buffer(EscargotValue v) {
    return v && asVal(v)->isArrayBufferObject();
}
extern "C" bool escargot_is_typed_array(EscargotValue v) {
    return v && asVal(v)->isTypedArrayObject();
}
extern "C" bool escargot_is_data_view(EscargotValue v) {
    return v && asVal(v)->isDataViewObject();
}

extern "C" EscargotValue escargot_new_array_buffer_copy(EscargotContext *c, const uint8_t *bytes, size_t len) {
    if (!c) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, const uint8_t *b, size_t n) -> ValueRef * {
            auto *ab = ArrayBufferObjectRef::create(state);
            ab->allocateBuffer(state, n);
            if (b && n) std::memcpy(ab->rawBuffer(), b, n);
            return ab;
        },
        bytes, len);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

static void fireNoCopyPack(NoCopyPack *pk) {
    if (!pk) return;
    bool should_queue = false;
    {
        std::lock_guard<std::mutex> lock(pk->mu);
        if (!pk->fired) {
            pk->fired = true;
            if (pk->deleter) {
                should_queue = true;
                if (pk->owner) {
                    std::lock_guard<std::mutex> owner_lock(pk->owner->buffers_mu);
                    ++pk->owner->in_flight_deallocators;
                }
            }
        }
    }
    if (should_queue) {
        queueReclaimedPack(pk);
    } else {
        if (pk->refcount.fetch_sub(1, std::memory_order_acq_rel) == 1) {
            delete pk;
        }
    }
}

extern "C" EscargotValue escargot_new_array_buffer_no_copy(EscargotContext *c, uint8_t *bytes, size_t len,
                                                           EscargotBufferDeleter deleter, void *user_data) {
    if (!c || !bytes) return nullptr;
    auto *pack = new NoCopyPack();
    pack->deleter = deleter;
    pack->user_data = user_data;
    pack->owner = c;
    pack->fired = false;
    pack->refcount.store(2, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> lock(c->buffers_mu);
        c->pending_buffers.insert(pack);
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, uint8_t *b, size_t n, NoCopyPack *p) -> ValueRef * {
            auto *store = BackingStoreRef::createNonSharedBackingStore(
                b, n,
                [](void *data, size_t length, void *deleterData) {
                    (void)data; (void)length;
                    fireNoCopyPack(static_cast<NoCopyPack *>(deleterData));
                },
                p);
            auto *ab = ArrayBufferObjectRef::create(state);
            ab->attachBuffer(store);
            return ab;
        },
        bytes, len, pack);
    if (!er.isSuccessful()) {
        {
            std::lock_guard<std::mutex> lock(c->buffers_mu);
            c->pending_buffers.erase(pack);
        }
        if (deleter) deleter(user_data);
        delete pack;
        return nullptr;
    }
    return retain(c, er.result);
}

extern "C" uint8_t *escargot_array_buffer_data(EscargotContext *c, EscargotValue ab, size_t *out_len) {
    (void)c;
    if (!ab || !asVal(ab)->isArrayBufferObject()) return nullptr;
    auto *buf = asVal(ab)->asArrayBufferObject();
    if (out_len) *out_len = buf->byteLength();
    return buf->rawBuffer();
}

static EscargotValue makeTypedArray(EscargotContext *c, EscargotValue ab, int kind, size_t byte_offset, size_t length) {
    if (!c || !ab || !asVal(ab)->isArrayBufferObject()) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *buffer, int k, size_t off, size_t len) -> ValueRef * {
            ArrayBufferViewRef *view = nullptr;
            switch (k) {
            case 0: view = Int8ArrayObjectRef::create(state); break;
            case 1: view = Uint8ArrayObjectRef::create(state); break;
            case 2: view = Uint8ClampedArrayObjectRef::create(state); break;
            case 3: view = Int16ArrayObjectRef::create(state); break;
            case 4: view = Uint16ArrayObjectRef::create(state); break;
            case 5: view = Int32ArrayObjectRef::create(state); break;
            case 6: view = Uint32ArrayObjectRef::create(state); break;
            case 7: view = Float32ArrayObjectRef::create(state); break;
            case 8: view = Float64ArrayObjectRef::create(state); break;
            case 9: view = BigInt64ArrayObjectRef::create(state); break;
            case 10: view = BigUint64ArrayObjectRef::create(state); break;
            default: return ValueRef::createUndefined();
            }
            size_t elem = 1;
            switch (k) {
            case 3: case 4: elem = 2; break;
            case 5: case 6: case 7: elem = 4; break;
            case 8: case 9: case 10: elem = 8; break;
            default: elem = 1; break;
            }
            size_t byteLen = len * elem;
            view->setBuffer(buffer->asArrayBufferObject(), off, byteLen, len);
            return view;
        },
        asVal(ab), kind, byte_offset, length);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

extern "C" EscargotValue escargot_new_typed_array(EscargotContext *c, EscargotValue ab, int kind,
                                                   size_t byte_offset, size_t length) {
    return makeTypedArray(c, ab, kind, byte_offset, length);
}

static int typedArrayKind(ValueRef *v) {
    if (v->isInt8ArrayObject()) return 0;
    if (v->isUint8ArrayObject()) return 1;
    if (v->isUint8ClampedArrayObject()) return 2;
    if (v->isInt16ArrayObject()) return 3;
    if (v->isUint16ArrayObject()) return 4;
    if (v->isInt32ArrayObject()) return 5;
    if (v->isUint32ArrayObject()) return 6;
    if (v->isFloat32ArrayObject()) return 7;
    if (v->isFloat64ArrayObject()) return 8;
    if (v->isBigInt64ArrayObject()) return 9;
    if (v->isBigUint64ArrayObject()) return 10;
    return -1;
}

extern "C" uint8_t *escargot_typed_array_data(EscargotContext *c, EscargotValue ta, size_t *byte_offset,
                                               size_t *byte_length, int *kind) {
    (void)c;
    if (!ta || !asVal(ta)->isTypedArrayObject()) return nullptr;
    auto *view = asVal(ta)->asArrayBufferView();
    if (byte_offset) *byte_offset = view->byteOffset();
    if (byte_length) *byte_length = view->byteLength();
    if (kind) *kind = typedArrayKind(asVal(ta));
    return view->rawBuffer();
}

extern "C" EscargotValue escargot_new_data_view(EscargotContext *c, EscargotValue ab, size_t byte_offset, size_t byte_length) {
    if (!c || !ab || !asVal(ab)->isArrayBufferObject()) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *buffer, size_t off, size_t len) -> ValueRef * {
            auto *dv = DataViewObjectRef::create(state);
            dv->setBuffer(buffer->asArrayBufferObject(), off, len);
            return dv;
        },
        asVal(ab), byte_offset, byte_length);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}
extern "C" uint8_t *escargot_data_view_data(EscargotContext *c, EscargotValue dv, size_t *byte_offset, size_t *byte_length,
                                              size_t *buffer_byte_length) {
    (void)c;
    if (!dv || !asVal(dv)->isDataViewObject()) return nullptr;
    auto *view = asVal(dv)->asArrayBufferView();
    auto *buf = view->buffer();
    if (!buf) return nullptr;
    // Detached: ArrayBufferObjectRef only. Match QuickJS dataViewInfo→null.
    if (asVal((EscargotValue)buf)->isArrayBufferObject() &&
        asVal((EscargotValue)buf)->asArrayBufferObject()->isDetachedBuffer()) {
        return nullptr;
    }
    uint8_t *base = buf->rawBuffer();
    size_t ab_len = buf->byteLength();
    size_t off = view->byteOffset();
    size_t len = view->byteLength();
    uint8_t *p = view->rawBuffer(); // non-null when the view window is attached
    // Escargot OOB-after-resize zeros view offset/length and clears view rawBuffer while the backing store may still be live (m_wasResetByInvalidByteLength). That must not look like a legitimate empty DataView (which keeps a non-null view pointer into the buffer, or is the empty-on-empty-AB case). Match QuickJS → null / INVALID copy.
    if (!p) {
        if (len == 0 && off == 0 && ab_len == 0 && !base) {
            if (byte_offset) *byte_offset = 0;
            if (byte_length) *byte_length = 0;
            if (buffer_byte_length) *buffer_byte_length = 0;
            static uint8_t empty_dv_sentinel;
            return &empty_dv_sentinel;
        }
        return nullptr;
    }
    if (off > ab_len || len > ab_len - off) return nullptr;
    if (byte_offset) *byte_offset = off;
    if (byte_length) *byte_length = len;
    if (buffer_byte_length) *buffer_byte_length = ab_len;
    // Full ArrayBuffer backing range; Zig dataViewInfo applies byte_offset/byte_length (JSC/QJS contract).
    return base ? base : p;
}

struct NativeFnData {
    EscargotNativeFn fn;
    void *user_data;
    EscargotContextOpaque *ctx;
    EscargotNativeDataFree free_ud = nullptr;
    bool ud_freed = false;
    void releaseUserData() {
        if (ud_freed) return;
        ud_freed = true;
        if (free_ud && user_data) {
            free_ud(ctx, user_data);
            user_data = nullptr;
        }
    }
};
static void fireNativeFnData(void *p) {
    auto *d = static_cast<NativeFnData *>(p);
    if (!d) return;
    d->releaseUserData();
    delete d;
}

static ValueRef *nativeTrampoline(ExecutionStateRef *state, ValueRef *thisValue,
                                  size_t argc, ValueRef **argv, bool isConstructorCall) {
    (void)isConstructorCall;
    auto callee = state->resolveCallee();
    if (!callee) return ValueRef::createUndefined();
    auto *data = static_cast<NativeFnData *>(callee->extraData());
    if (!data || !data->fn || !data->ctx) return ValueRef::createUndefined();
    std::vector<EscargotValue> args(argc);
    for (size_t i = 0; i < argc; i++) args[i] = argv[i];
    data->ctx->pending_throw.clear();
    data->ctx->pending_throw_set = false;
    if (data->ctx->pending_throw_value) {
        // Drop any stale retained exception before the callback.
        escargot_free_value(data->ctx, data->ctx->pending_throw_value);
        data->ctx->pending_throw_value = nullptr;
    }
    EscargotValue result = data->fn(data->ctx, thisValue, args.data(), argc, data->user_data);
    if (data->ctx->pending_throw_value) {
        // Release bridge protect-map ownership while transferring the ValueRef* into the VM throw.
        EscargotValue pending = data->ctx->pending_throw_value;
        ValueRef *exc = asVal(pending);
        data->ctx->pending_throw_value = nullptr;
        data->ctx->pending_throw.clear();
        data->ctx->pending_throw_set = false;
        if (result) escargot_free_value(data->ctx, result);
        escargot_free_value(data->ctx, pending);
        state->throwException(exc);
        return ValueRef::createUndefined();
    }
    if (data->ctx->pending_throw_set) {
        std::string msg = data->ctx->pending_throw;
        data->ctx->pending_throw.clear();
        data->ctx->pending_throw_set = false;
        if (result) escargot_free_value(data->ctx, result);
        state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
            StringRef::createFromUTF8(msg.data(), msg.size())));
        return ValueRef::createUndefined();
    }
    // Callback transferred an owned protect-map handle; release ownership while returning the ValueRef* to the VM.
    if (!result) return ValueRef::createUndefined();
    ValueRef *ret = asVal(result);
    escargot_free_value(data->ctx, result);
    return ret;
}

static EscargotValue escargotMakeFunctionOwned(EscargotContext *c, const char *name, EscargotNativeFn fn,
                                                 void *user_data, EscargotNativeDataFree free_ud) {
    if (!c || !fn) return nullptr;
    auto *ndata = new NativeFnData{fn, user_data, c, free_ud, false};
    auto *pf = new EscargotContextOpaque::PendingFinal{&fireNativeFnData, ndata, false};
    {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        c->pending_finals.push_back(pf);
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, const char *n, NativeFnData *d) -> ValueRef * {
            AtomicStringRef *an = AtomicStringRef::create(state->context(), n ? n : "", n ? std::strlen(n) : 0);
            FunctionObjectRef::NativeFunctionInfo info(an, nativeTrampoline, 0, true, false);
            auto *f = FunctionObjectRef::create(state, info);
            f->setExtraData(d);
            return f;
        },
        name, ndata);
    if (!er.isSuccessful()) {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        ndata->releaseUserData();
        delete ndata;
        return nullptr;
    }
    return retain(c, er.result);
}

extern "C" EscargotValue escargot_make_function(EscargotContext *c, const char *name, EscargotNativeFn fn, void *user_data) {
    return escargotMakeFunctionOwned(c, name, fn, user_data, nullptr);
}

extern "C" EscargotValue escargot_make_function_ex(EscargotContext *c, const char *name, EscargotNativeFn fn,
                                                   void *user_data, EscargotNativeDataFree free_ud) {
    return escargotMakeFunctionOwned(c, name, fn, user_data, free_ud);
}

extern "C" void escargot_throw_value(EscargotContext *c, EscargotValue exception) {
    if (!c) return;
    c->pending_throw.clear();
    c->pending_throw_set = false;
    if (c->pending_throw_value) {
        escargot_free_value(c, c->pending_throw_value);
        c->pending_throw_value = nullptr;
    }
    if (exception) {
        // Caller transferred ownership of the handle.
        c->pending_throw_value = exception;
    } else {
        // Null handle is the undefined sentinel (ActiveEngine.undefinedValue); preserve JS undefined, do not invent an Error string.
        c->pending_throw_value = retain(c, ValueRef::createUndefined());
    }
}

extern "C" void escargot_throw(EscargotContext *c, const char *message) {
    // Do not throw across Evaluator here — that would be caught. Record pending for trampoline.
    if (!c) return;
    if (c->pending_throw_value) {
        escargot_free_value(c, c->pending_throw_value);
        c->pending_throw_value = nullptr;
    }
    c->pending_throw = message ? message : "Error";
    c->pending_throw_set = true;
}

extern "C" EscargotAtom escargot_atom_new(EscargotContext *c, const char *utf8, size_t len) {
    if (!c || !utf8) return nullptr;
    return AtomicStringRef::create(c->ctx.get(), utf8, len);
}
extern "C" void escargot_atom_free(EscargotAtom) {}
extern "C" char *escargot_atom_to_utf8(EscargotContext *c, EscargotAtom atom) {
    (void)c;
    if (!atom) return nullptr;
    return stringRefToUtf8(static_cast<AtomicStringRef *>(atom)->string());
}
/* Length-aware atom decode (preserves embedded NUL). Caller frees; *out_len excludes terminator. */
extern "C" char *escargot_atom_to_utf8_n(EscargotContext *c, EscargotAtom atom, size_t *out_len) {
    (void)c;
    if (out_len) *out_len = 0;
    if (!atom) return nullptr;
    StringRef *s = static_cast<AtomicStringRef *>(atom)->string();
    if (!s) return nullptr;
    std::string utf8 = s->toStdUTF8String();
    if (out_len) *out_len = utf8.size();
    return dupCString(utf8);
}
extern "C" EscargotValue escargot_get_property_atom(EscargotContext *c, EscargotValue obj, EscargotAtom atom) {
    if (!c || !obj || !atom) return nullptr;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, AtomicStringRef *a) -> ValueRef * {
            if (!o->isObject()) return ValueRef::createUndefined();
            return o->asObject()->get(state, a->string());
        },
        asVal(obj), static_cast<AtomicStringRef *>(atom));
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}
extern "C" bool escargot_set_property_atom(EscargotContext *c, EscargotValue obj, EscargotAtom atom, EscargotValue val) {
    if (!c || !obj || !atom) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, AtomicStringRef *a, ValueRef *v) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            bool ok = o->asObject()->set(state, a->string(), v ? v : ValueRef::createUndefined());
            return ValueRef::create(ok);
        },
        asVal(obj), static_cast<AtomicStringRef *>(atom), asVal(val));
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}
extern "C" bool escargot_has_property_atom(EscargotContext *c, EscargotValue obj, EscargotAtom atom) {
    if (!c || !obj || !atom) return false;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, AtomicStringRef *a) -> ValueRef * {
            if (!o->isObject()) return ValueRef::create(false);
            return ValueRef::create(o->asObject()->has(state, a->string()));
        },
        asVal(obj), static_cast<AtomicStringRef *>(atom));
    return er.isSuccessful() && er.result && er.result->isBoolean() && er.result->asBoolean();
}

extern "C" bool escargot_is_error(EscargotValue v) {
    return v && asVal(v)->isErrorObject();
}

extern "C" EscargotValue escargot_new_error(EscargotContext *c, int kind, const char *message, size_t message_len) {
    if (!c) return nullptr;
    const char *msg = message ? message : "";
    size_t len = message ? message_len : 0;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, int k, const char *m, size_t n) -> ValueRef * {
            // Length-aware: preserve embedded NUL in the message bytes (strlen would truncate).
            auto *s = StringRef::createFromUTF8(m, n);
            // Zig JsErrorKind: 0=generic 1=type 2=range 3=reference 4=syntax 5=uri 6=eval 7=internal 8=aggregate
            ErrorObjectRef::Code code = ErrorObjectRef::Code::None;
            switch (k) {
            case 1: code = ErrorObjectRef::Code::TypeError; break;
            case 2: code = ErrorObjectRef::Code::RangeError; break;
            case 3: code = ErrorObjectRef::Code::ReferenceError; break;
            case 4: code = ErrorObjectRef::Code::SyntaxError; break;
            case 5: code = ErrorObjectRef::Code::URIError; break;
            case 6: code = ErrorObjectRef::Code::EvalError; break;
            case 8: code = ErrorObjectRef::Code::AggregateError; break;
            default: code = ErrorObjectRef::Code::None; break;
            }
            auto *err = ErrorObjectRef::create(state, code, s);
            err->updateStackTraceData(state);
            return err;
        },
        kind, msg, len);
    if (!er.isSuccessful()) return nullptr;
    return retain(c, er.result);
}

// ---- construct / has / delete / keys / instanceof / promise / external / weak ----

static EscargotOpResult opFail(EscargotContextOpaque *c, ValueRef *exc) {
    EscargotOpResult out{nullptr, nullptr};
    try {
        if (exc) out.exception = retain(c, exc);
    } catch (...) {
        out.exception = nullptr;
    }
    return out;
}
static EscargotOpResult opOk(EscargotContextOpaque *c, ValueRef *v) {
    EscargotOpResult out{nullptr, nullptr};
    try {
        out.value = retain(c, v);
    } catch (...) {
        out.value = nullptr;
    }
    return out;
}
static EscargotBoolOpResult boolOom() {
    return EscargotBoolOpResult{false, nullptr, true};
}
static EscargotBoolOpResult boolFail(EscargotContextOpaque *c, ValueRef *exc) {
    try {
        EscargotBoolOpResult out{false, nullptr, false};
        if (exc) out.exception = retain(c, exc);
        return out;
    } catch (...) {
        return boolOom();
    }
}
static EscargotBoolOpResult boolOk(bool v) {
    return EscargotBoolOpResult{v, nullptr, false};
}

static ValueRef *retainedErrorOrNull(EscargotContextOpaque *c, const Evaluator::EvaluatorResult &er) {
    if (er.error) return const_cast<ValueRef *>(er.error.value());
    return nullptr;
}

extern "C" EscargotOpResult escargot_value_to_string_result(EscargotContext *c, EscargotValue v) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c) return out;
    // Null handle is the undefined sentinel (ActiveEngine.undefinedValue); ToString → "undefined".
    ValueRef *val = v ? asVal(v) : ValueRef::createUndefined();
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *x) -> ValueRef * {
            return x->toString(state);
        },
        val);
    if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
    return opOk(c, er.result);
}

extern "C" EscargotOpResult escargot_call_result(EscargotContext *c, EscargotValue fn, EscargotValue this_val,
                                                 const EscargotValue *args, size_t argc) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c) return out;
    try {
        std::vector<ValueRef *> argv(argc);
        for (size_t i = 0; i < argc; i++) argv[i] = args[i] ? asVal(args[i]) : ValueRef::createUndefined();
        CallPack pack{fn ? asVal(fn) : ValueRef::createUndefined(), this_val ? asVal(this_val) : nullptr, argv.data(), argc};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, CallPack *p) -> ValueRef * {
                ValueRef *recv = p->this_val ? p->this_val : ValueRef::createUndefined();
                return p->fn->call(state, recv, p->argc, p->argv);
            },
            &pack);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, er.result);
    } catch (...) {
        return out;
    }
}


struct EscargotKeyPack {
    ValueRef *obj;
    const char *key;
    size_t len;
    ValueRef *val;
    ValueRef *reflect_get = nullptr;
};

extern "C" EscargotOpResult escargot_get_property_result(EscargotContext *c, EscargotValue obj, const char *key) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c || !key) return out;
    try {
        EscargotKeyPack pack{obj ? asVal(obj) : ValueRef::createUndefined(), key, std::strlen(key), nullptr, c->pristine_reflect_get.get()};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, EscargotKeyPack *p) -> ValueRef * {
                // GetV: null/undefined TypeError via toObject; other primitives box then get with the primitive as receiver.
                ObjectRef *target = p->obj->toObject(state);
                StringRef *name = StringRef::createFromUTF8(p->key ? p->key : "", p->len);
                if (!p->obj->isObject() && p->reflect_get && p->reflect_get->isObject()) {
                    ValueRef *args[] = {target, name, p->obj};
                    return p->reflect_get->asObject()->call(state, ValueRef::createUndefined(), 3, args);
                }
                return target->get(state, name);
            },
            &pack);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, er.result);
    } catch (...) {
        return out;
    }
}

extern "C" EscargotOpResult escargot_json_parse_result(EscargotContext *c, const char *utf8, size_t len) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c || !c->pristine_json_parse.get()) return out;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, const char *u, size_t n, ValueRef *parse) -> ValueRef * {
            ValueRef *args[] = {StringRef::createFromUTF8(u ? u : "", n)};
            return parse->call(state, ValueRef::createUndefined(), 1, args);
        },
        utf8, len, c->pristine_json_parse.get());
    if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
    return opOk(c, er.result);
}

extern "C" EscargotOpResult escargot_json_stringify_result(EscargotContext *c, EscargotValue v) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c || !c->pristine_json_stringify.get()) return out;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *val, ValueRef *stringify) -> ValueRef * {
            ValueRef *args[] = {val};
            return stringify->call(state, ValueRef::createUndefined(), 1, args);
        },
        v ? asVal(v) : ValueRef::createUndefined(), c->pristine_json_stringify.get());
    if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
    return opOk(c, er.result);
}

// PutValue on a primitive receiver: null and undefined throw via ToObject; other primitives are boxed for lookup while an inherited setter still receives the original primitive. A write that no setter handles creates no property and throws a TypeError, matching the other backends.
static ValueRef *escargotSetOnPrimitive(ExecutionStateRef *state, EscargotContextOpaque *c, ValueRef *obj, ValueRef *key, ValueRef *val) {
    ObjectRef *target = obj->toObject(state);
    ValueRef *reflect_set = c ? c->pristine_reflect_set.get() : nullptr;
    if (reflect_set && reflect_set->isObject() && reflect_set->asObject()->isCallable()) {
        ValueRef *args[] = {target, key, val ? val : ValueRef::createUndefined(), obj};
        ValueRef *ok = reflect_set->asObject()->call(state, ValueRef::createUndefined(), 4, args);
        if (ok && ok->isBoolean() && ok->asBoolean()) return ValueRef::createUndefined();
    }
    state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
        StringRef::createFromUTF8("cannot set property of non-object", 33)));
    return ValueRef::createUndefined();
}

extern "C" EscargotOpResult escargot_set_property_result(EscargotContext *c, EscargotValue obj, const char *key, EscargotValue val) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c || !key) return out;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k, ValueRef *v, EscargotContextOpaque *ctx) -> ValueRef * {
            StringRef *name = StringRef::createFromUTF8(k, std::strlen(k));
            if (!o->isObject()) return escargotSetOnPrimitive(state, ctx, o, name, v);
            bool ok = o->asObject()->set(state, name, v ? v : ValueRef::createUndefined());
            if (!ok) {
                state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                    StringRef::createFromUTF8("cannot assign to read only property", sizeof("cannot assign to read only property") - 1)));
            }
            return ValueRef::createUndefined();
        },
        obj ? asVal(obj) : ValueRef::createUndefined(), key, val ? asVal(val) : ValueRef::createUndefined(), c);
    if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
    return opOk(c, ValueRef::createUndefined());
}

extern "C" EscargotOpResult escargot_construct(EscargotContext *c, EscargotValue ctor,
                                               const EscargotValue *args, size_t argc) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c) return out;
    try {
        std::vector<ValueRef *> argv(argc);
        for (size_t i = 0; i < argc; i++) argv[i] = args[i] ? asVal(args[i]) : ValueRef::createUndefined();
        struct Pack { ValueRef *fn; ValueRef **argv; size_t argc; } pack{asValOrUndefined(ctor), argv.data(), argc};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, Pack *p) -> ValueRef * {
                if (!p->fn->isConstructible()) {
                    state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                        StringRef::createFromUTF8("value is not a constructor", sizeof("value is not a constructor") - 1)));
                    return ValueRef::createUndefined();
                }
                return p->fn->construct(state, p->argc, p->argv);
            },
            &pack);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, er.result);
    } catch (...) {
        return out;
    }
}

extern "C" EscargotBoolOpResult escargot_has_in(EscargotContext *c, EscargotValue obj, const char *key) {
    if (!c || !key) return boolOk(false);
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k) -> ValueRef * {
            if (!o->isObject()) {
                state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                    StringRef::createFromUTF8("cannot use 'in' operator to search for a key in a non-object", sizeof("cannot use 'in' operator to search for a key in a non-object") - 1)));
                return ValueRef::createUndefined();
            }
            bool found = o->asObject()->has(state, StringRef::createFromUTF8(k, std::strlen(k)));
            return ValueRef::create(found);
        },
        asValOrUndefined(obj), key);
    if (!er.isSuccessful()) return boolFail(c, retainedErrorOrNull(c, er));
    bool v = er.result && er.result->isBoolean() && er.result->asBoolean();
    return boolOk(v);
}

extern "C" EscargotBoolOpResult escargot_delete_property(EscargotContext *c, EscargotValue obj, const char *key) {
    if (!c || !key) return boolOk(false);
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o, const char *k) -> ValueRef * {
            ObjectRef *target = o->toObject(state);
            bool ok = target->deleteOwnProperty(state, StringRef::createFromUTF8(k, std::strlen(k)));
            return ValueRef::create(ok);
        },
        asValOrUndefined(obj), key);
    if (!er.isSuccessful()) return boolFail(c, retainedErrorOrNull(c, er));
    bool v = er.result && er.result->isBoolean() && er.result->asBoolean();
    return boolOk(v);
}


extern "C" EscargotOpResult escargot_get_property_n_result(EscargotContext *c, EscargotValue obj, const char *key, size_t len) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c || (!key && len != 0)) return out;
    try {
        EscargotKeyPack pack{asValOrUndefined(obj), key, len, nullptr, c->pristine_reflect_get.get()};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, EscargotKeyPack *p) -> ValueRef * {
                // GetV: null/undefined TypeError via toObject; other primitives box then get with the primitive as receiver.
                ObjectRef *target = p->obj->toObject(state);
                StringRef *name = StringRef::createFromUTF8(p->key ? p->key : "", p->len);
                if (!p->obj->isObject() && p->reflect_get && p->reflect_get->isObject()) {
                    ValueRef *args[] = {target, name, p->obj};
                    return p->reflect_get->asObject()->call(state, ValueRef::createUndefined(), 3, args);
                }
                return target->get(state, name);
            },
            &pack);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, er.result);
    } catch (...) {
        return out;
    }
}

extern "C" EscargotOpResult escargot_set_property_n_result(EscargotContext *c, EscargotValue obj, const char *key, size_t len, EscargotValue val) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c || (!key && len != 0)) return out;
    try {
        EscargotKeyPack pack{asValOrUndefined(obj), key, len, asVal(val)};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, EscargotKeyPack *p, EscargotContextOpaque *ctx) -> ValueRef * {
                StringRef *name = StringRef::createFromUTF8(p->key ? p->key : "", p->len);
                if (!p->obj->isObject()) return escargotSetOnPrimitive(state, ctx, p->obj, name, p->val);
                bool ok = p->obj->asObject()->set(state, name, p->val ? p->val : ValueRef::createUndefined());
                if (!ok) {
                    state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                        StringRef::createFromUTF8("cannot assign to read only property", sizeof("cannot assign to read only property") - 1)));
                }
                return ValueRef::createUndefined();
            },
            &pack, c);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, ValueRef::createUndefined());
    } catch (...) {
        return out;
    }
}

extern "C" EscargotBoolOpResult escargot_has_n_result(EscargotContext *c, EscargotValue obj, const char *key, size_t len) {
    EscargotBoolOpResult out{false, nullptr};
    if (!c || (!key && len != 0)) return out;
    try {
        EscargotKeyPack pack{asValOrUndefined(obj), key, len, nullptr};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, EscargotKeyPack *p) -> ValueRef * {
                if (!p->obj->isObject()) {
                    state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                        StringRef::createFromUTF8("cannot use 'in' operator to search for a key in a non-object", sizeof("cannot use 'in' operator to search for a key in a non-object") - 1)));
                    return ValueRef::createUndefined();
                }
                bool found = p->obj->asObject()->has(state, StringRef::createFromUTF8(p->key ? p->key : "", p->len));
                return ValueRef::create(found);
            },
            &pack);
        if (!er.isSuccessful()) return boolFail(c, retainedErrorOrNull(c, er));
        bool v = er.result && er.result->isBoolean() && er.result->asBoolean();
        return boolOk(v);
    } catch (...) {
        return boolOom();
    }
}

extern "C" EscargotBoolOpResult escargot_delete_property_n_result(EscargotContext *c, EscargotValue obj, const char *key, size_t len) {
    EscargotBoolOpResult out{false, nullptr};
    if (!c || (!key && len != 0)) return out;
    try {
        EscargotKeyPack pack{asValOrUndefined(obj), key, len, nullptr};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, EscargotKeyPack *p) -> ValueRef * {
                ObjectRef *target = p->obj->toObject(state);
                bool ok = target->deleteOwnProperty(state, StringRef::createFromUTF8(p->key ? p->key : "", p->len));
                return ValueRef::create(ok);
            },
            &pack);
        if (!er.isSuccessful()) return boolFail(c, retainedErrorOrNull(c, er));
        bool v = er.result && er.result->isBoolean() && er.result->asBoolean();
        return boolOk(v);
    } catch (...) {
        return boolOom();
    }
}

extern "C" EscargotOpResult escargot_get_index_result(EscargotContext *c, EscargotValue obj, uint32_t index) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c) return out;
    try {
        EscargotKeyPack pack{asValOrUndefined(obj), nullptr, index, nullptr, c->pristine_reflect_get.get()};
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, EscargotKeyPack *p) -> ValueRef * {
                ObjectRef *target = p->obj->toObject(state);
                ValueRef *idx = ValueRef::create(static_cast<uint32_t>(p->len));
                if (!p->obj->isObject() && p->reflect_get && p->reflect_get->isObject()) {
                    ValueRef *args[] = {target, idx, p->obj};
                    return p->reflect_get->asObject()->call(state, ValueRef::createUndefined(), 3, args);
                }
                return target->getIndexedProperty(state, idx);
            },
            &pack);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, er.result);
    } catch (...) {
        return out;
    }
}

extern "C" EscargotOpResult escargot_set_index_result(EscargotContext *c, EscargotValue obj, uint32_t index, EscargotValue val) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c) return out;
    try {
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, ValueRef *o, uint32_t i, ValueRef *v, EscargotContextOpaque *ctx) -> ValueRef * {
                ValueRef *idx = ValueRef::create(i);
                if (!o->isObject()) return escargotSetOnPrimitive(state, ctx, o, idx, v);
                bool ok = o->asObject()->setIndexedProperty(state, idx, v ? v : ValueRef::createUndefined());
                if (!ok) {
                    state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                        StringRef::createFromUTF8("cannot assign to read only property", sizeof("cannot assign to read only property") - 1)));
                }
                return ValueRef::createUndefined();
            },
            asValOrUndefined(obj), index, asVal(val), c);
        if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
        return opOk(c, ValueRef::createUndefined());
    } catch (...) {
        return out;
    }
}

extern "C" EscargotOpResult escargot_own_keys(EscargotContext *c, EscargotValue obj) {
    EscargotOpResult out{nullptr, nullptr};
    if (!c) return out;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *o) -> ValueRef * {
            ObjectRef *target = o->toObject(state);
            ValueVectorRef *raw = target->ownPropertyKeys(state);
            auto *arr = ArrayObjectRef::create(state);
            uint32_t idx = 0;
            for (size_t i = 0; i < raw->size(); i++) {
                ValueRef *name = raw->at(i);
                if (!name->isString()) continue;
                ValueRef *desc = target->getOwnPropertyDescriptor(state, name);
                if (!desc || !desc->isObject()) continue;
                ValueRef *enumerable = desc->asObject()->get(state, StringRef::createFromUTF8("enumerable", 10));
                if (!enumerable || !enumerable->isBoolean() || !enumerable->asBoolean()) continue;
                // DefineDataProperty = CreateDataProperty (no Array.prototype setters).
                arr->defineDataProperty(state, ValueRef::create((double)idx), name, true, true, true);
                idx++;
            }
            return arr;
        },
        asValOrUndefined(obj));
    if (!er.isSuccessful()) return opFail(c, retainedErrorOrNull(c, er));
    return opOk(c, er.result);
}

extern "C" EscargotBoolOpResult escargot_instance_of(EscargotContext *c, EscargotValue value, EscargotValue ctor) {
    // Only the context is required: null EscargotValue is the undefined sentinel and must still run instanceof (TypeError for undefined ctor; custom Symbol.hasInstance may observe an undefined left operand).
    if (!c) return boolOk(false);
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *v, ValueRef *ctorV) -> ValueRef * {
            ValueRef *left = v ? v : ValueRef::createUndefined();
            ValueRef *right = ctorV ? ctorV : ValueRef::createUndefined();
            return ValueRef::create(left->instanceOf(state, right));
        },
        asVal(value), asVal(ctor));
    if (!er.isSuccessful()) return boolFail(c, retainedErrorOrNull(c, er));
    bool v = er.result && er.result->isBoolean() && er.result->asBoolean();
    return boolOk(v);
}

struct PromiseSettleData {
    PromiseObjectRef *promise;
    bool fulfill;
};

static ValueRef *promiseSettleTrampoline(ExecutionStateRef *state, ValueRef *thisValue,
                                         size_t argc, ValueRef **argv, bool isConstructorCall) {
    (void)thisValue;
    (void)isConstructorCall;
    auto callee = state->resolveCallee();
    if (!callee) return ValueRef::createUndefined();
    auto *data = static_cast<PromiseSettleData *>(callee->extraData());
    if (!data || !data->promise) return ValueRef::createUndefined();
    ValueRef *arg = (argc > 0 && argv[0]) ? argv[0] : ValueRef::createUndefined();
    if (data->fulfill) data->promise->fulfill(state, arg);
    else data->promise->reject(state, arg);
    return ValueRef::createUndefined();
}

extern "C" bool escargot_promise_create(EscargotContext *c, EscargotValue *out_promise,
                                        EscargotValue *out_resolve, EscargotValue *out_reject) {
    if (!c || !out_promise || !out_resolve || !out_reject) return false;
    *out_promise = nullptr;
    *out_resolve = nullptr;
    *out_reject = nullptr;
    struct Out {
        EscargotValue p, r, j;
    } out{nullptr, nullptr, nullptr};
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, Out *o, EscargotContextOpaque *ctx) -> ValueRef * {
            auto *promise = PromiseObjectRef::create(state);
            auto *resData = new PromiseSettleData{promise, true};
            auto *rejData = new PromiseSettleData{promise, false};
            AtomicStringRef *resName = AtomicStringRef::create(state->context(), "resolve", 7);
            AtomicStringRef *rejName = AtomicStringRef::create(state->context(), "reject", 6);
            FunctionObjectRef::NativeFunctionInfo resInfo(resName, promiseSettleTrampoline, 1, true, false);
            FunctionObjectRef::NativeFunctionInfo rejInfo(rejName, promiseSettleTrampoline, 1, true, false);
            auto *resFn = FunctionObjectRef::create(state, resInfo);
            auto *rejFn = FunctionObjectRef::create(state, rejInfo);
            resFn->setExtraData(resData);
            rejFn->setExtraData(rejData);
            // Free settle data when the function is collected.
            Memory::gcRegisterFinalizer(resFn,
                [](void *, void *data) { delete static_cast<PromiseSettleData *>(data); }, resData);
            Memory::gcRegisterFinalizer(rejFn,
                [](void *, void *data) { delete static_cast<PromiseSettleData *>(data); }, rejData);
            o->p = retain(ctx, promise);
            o->r = retain(ctx, resFn);
            o->j = retain(ctx, rejFn);
            return promise;
        },
        &out, c);
    if (!er.isSuccessful() || !out.p || !out.r || !out.j) {
        if (out.p) escargot_free_value(c, out.p);
        if (out.r) escargot_free_value(c, out.r);
        if (out.j) escargot_free_value(c, out.j);
        return false;
    }
    *out_promise = out.p;
    *out_resolve = out.r;
    *out_reject = out.j;
    return true;
}

extern "C" bool escargot_is_promise(EscargotContext *c, EscargotValue v) {
    (void)c;
    return v && asVal(v)->isPromiseObject();
}

extern "C" int escargot_promise_state(EscargotContext *c, EscargotValue v) {
    (void)c;
    if (!v || !asVal(v)->isPromiseObject()) return -1;
    switch (asVal(v)->asPromiseObject()->state()) {
    case PromiseObjectRef::Pending: return 0;
    case PromiseObjectRef::FulFilled: return 1;
    case PromiseObjectRef::Rejected: return 2;
    }
    return -1;
}

extern "C" EscargotValue escargot_promise_result(EscargotContext *c, EscargotValue v) {
    if (!c || !v || !asVal(v)->isPromiseObject()) return nullptr;
    auto *p = asVal(v)->asPromiseObject();
    if (p->state() == PromiseObjectRef::Pending) return nullptr;
    return retain(c, p->promiseResult());
}

static const uint32_t kExternalMagic = 0x4A534258u; // 'JSBX'

struct ExternalBox {
    uint32_t magic;
    void *ptr;
    EscargotExternalFinalizer fin;
};

static void fireExternalPending(void *data) {
    auto *bx = static_cast<ExternalBox *>(data);
    if (bx->fin) bx->fin(bx->ptr);
    bx->fin = nullptr;
    delete bx;
}

extern "C" EscargotValue escargot_new_external(EscargotContext *c, void *ptr, EscargotExternalFinalizer fin) {
    if (!c) return nullptr;
    auto *box = new ExternalBox{kExternalMagic, ptr, fin};
    auto *pf = new EscargotContextOpaque::PendingFinal{&fireExternalPending, box, false};
    {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        c->pending_finals.push_back(pf);
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ExternalBox *b) -> ValueRef * {
            auto *o = ObjectRef::create(state);
            o->setExtraData(b);
            return o;
        },
        box);
    if (!er.isSuccessful()) {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        delete box;
        return nullptr;
    }
    return retain(c, er.result);
}

extern "C" void *escargot_get_external(EscargotContext *c, EscargotValue v) {
    (void)c;
    if (!v || !asVal(v)->isObject()) return nullptr;
    auto *data = asVal(v)->asObject()->extraData();
    if (!data) return nullptr;
    auto *box = static_cast<ExternalBox *>(data);
    if (box->magic != kExternalMagic) return nullptr;
    return box->ptr;
}

extern "C" bool escargot_is_external(EscargotContext *c, EscargotValue v) {
    (void)c;
    if (!v || !asVal(v)->isObject()) return false;
    auto *data = asVal(v)->asObject()->extraData();
    if (!data) return false;
    return static_cast<ExternalBox *>(data)->magic == kExternalMagic;
}

struct WeakBox {
    void *user_data;
    EscargotWeakFinalizer cb;
};

static void fireWeakPending(void *data) {
    auto *bx = static_cast<WeakBox *>(data);
    if (bx->cb) bx->cb(bx->user_data);
    bx->cb = nullptr;
    delete bx;
}

extern "C" bool escargot_weak_attach_finalizer(EscargotContext *c, EscargotValue target,
                                               void *user_data, EscargotWeakFinalizer cb) {
    if (!c || !target || !cb) return false;
    if (!asVal(target)->isObject()) return false;
    auto *box = new WeakBox{user_data, cb};
    auto *pf = new EscargotContextOpaque::PendingFinal{&fireWeakPending, box, false};
    {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        c->pending_finals.push_back(pf);
    }
    static std::atomic<uint64_t> seq{0};
    uint64_t n = seq.fetch_add(1);
    char keybuf[64];
    std::snprintf(keybuf, sizeof(keybuf), "__$jsbay_escargot_Finalizer%llu$__", (unsigned long long)n);
    const char *key_ptr = keybuf;
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ValueRef *t, WeakBox *b, const char *key) -> ValueRef * {
            auto *holder = ObjectRef::create(state);
            holder->setExtraData(b);
            bool ok = t->asObject()->defineDataProperty(state,
                StringRef::createFromUTF8(key, std::strlen(key)),
                holder, true, false, true);
            return ValueRef::create(ok);
        },
        asVal(target), box, key_ptr);
    if (!er.isSuccessful() || !(er.result && er.result->isBoolean() && er.result->asBoolean())) {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        delete box;
        return false;
    }
    return true;
}


// ---- Host object via Proxy (get/set traps separated) ----

struct HostObjectBox {
    int32_t instance_id = 0;
    void *user_data = nullptr;
    EscargotHostGetFn get_fn = nullptr;
    EscargotHostSetFn set_fn = nullptr;
    EscargotHostNamesFn names_fn = nullptr;
    EscargotHostFinalizeFn finalize_fn = nullptr;
    bool finalized = false;
    EscargotContextOpaque *ctx = nullptr;
    EscargotContextOpaque::PendingFinal *pending = nullptr;
};

static void fireHostPending(void *data) {
    auto *box = static_cast<HostObjectBox *>(data);
    if (!box) return;
    if (!box->finalized) {
        box->finalized = true;
        auto fin = box->finalize_fn;
        box->finalize_fn = nullptr;
        if (fin) fin(box->user_data);
    }
    delete box;
}

static HostObjectBox *hostBoxFromCallee(ExecutionStateRef *state) {
    auto callee = state->resolveCallee();
    if (!callee) return nullptr;
    return static_cast<HostObjectBox *>(callee->extraData());
}

static std::string propKeyToUtf8(ExecutionStateRef *state, ValueRef *key) {
    if (!key) return {};
    if (key->isSymbol()) return {}; // ignore symbols for host traps
    StringRef *s = key->toString(state);
    if (!s) return {};
    return s->toStdUTF8String();
}

static ValueRef *hostValueToJs(ExecutionStateRef *state, const EscargotHostValue &hv) {
    (void)state;
    if (hv.tag == 1) return ValueRef::create(hv.number);
    if (hv.tag == 2) {
        const char *p = hv.ptr ? hv.ptr : "";
        return StringRef::createFromUTF8(p, hv.len);
    }
    return ValueRef::createUndefined();
}

static void jsToHostValue(ValueRef *value, EscargotHostValue *hv, std::string *str_storage) {
    hv->tag = 0;
    hv->reserved = 0;
    hv->number = 0;
    hv->ptr = nullptr;
    hv->len = 0;
    if (!value || value->isUndefined() || value->isNull()) return;
    if (value->isNumber()) {
        hv->tag = 1;
        hv->number = value->asNumber();
        return;
    }
    if (value->isString()) {
        *str_storage = value->asString()->toStdUTF8String();
        hv->tag = 2;
        hv->ptr = str_storage->data();
        hv->len = str_storage->size();
    }
}

static void hostObjectFinalizer(void *self_ptr, void *) {
    auto *self = static_cast<ObjectRef *>(self_ptr);
    auto *box = static_cast<HostObjectBox *>(self->extraData());
    if (!box) return;
    self->setExtraData(nullptr);
    // Prefer destroy-time pending list; mark it fired if GC wins the race.
    if (box->pending) box->pending->fired = true;
    if (!box->finalized) {
        box->finalized = true;
        auto fin = box->finalize_fn;
        box->finalize_fn = nullptr;
        if (fin) fin(box->user_data);
    }
    // pending->data still points here; clear so destroy does not double-delete.
    if (box->pending) box->pending->data = nullptr;
    delete box;
}

static bool isCanonicalArrayIndex(const std::string &name, uint32_t *out) {
    if (name.empty() || name.size() > 10) return false;
    if (name[0] == '0') {
        if (name.size() != 1) return false;
        *out = 0;
        return true;
    }
    uint64_t n = 0;
    for (char ch : name) {
        if (ch < '0' || ch > '9') return false;
        n = n * 10 + (uint64_t)(ch - '0');
    }
    if (n >= 0xFFFFFFFFull) return false;
    *out = (uint32_t)n;
    return true;
}

static ValueRef *hostProxyGet(ExecutionStateRef *state, ValueRef *thisValue, size_t argc, ValueRef **argv, bool) {
    (void)thisValue;
    auto *box = hostBoxFromCallee(state);
    if (!box) return ValueRef::createUndefined();
    // argv: target, prop, receiver
    ValueRef *prop = argc >= 2 ? argv[1] : ValueRef::createUndefined();
    std::string name = propKeyToUtf8(state, prop);
    if (name.empty() && prop && prop->isSymbol()) return ValueRef::createUndefined();
    EscargotHostValue hv{};
    hv.tag = 0;
    if (box->get_fn) {
        if (const char *err = box->get_fn(box->instance_id, box->user_data, name.data(), name.size(), &hv)) {
            state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
                StringRef::createFromUTF8(err, std::strlen(err))));
            return ValueRef::createUndefined();
        }
    }
    return hostValueToJs(state, hv);
}

static ValueRef *hostProxySet(ExecutionStateRef *state, ValueRef *thisValue, size_t argc, ValueRef **argv, bool) {
    (void)thisValue;
    auto *box = hostBoxFromCallee(state);
    if (!box) return ValueRef::create(false);
    // argv: target, prop, value, receiver
    ValueRef *prop = argc >= 2 ? argv[1] : ValueRef::createUndefined();
    ValueRef *value = argc >= 3 ? argv[2] : ValueRef::createUndefined();
    std::string name = propKeyToUtf8(state, prop);
    if (!box->set_fn) {
        auto *err = ErrorObjectRef::create(state, ErrorObjectRef::Code::None,
            StringRef::createFromASCII("TypeError: cannot set property"));
        state->throwException(err);
        return ValueRef::create(false);
    }
    EscargotHostValue hv{};
    std::string str_storage;
    jsToHostValue(value, &hv, &str_storage);
    if (const char *err = box->set_fn(box->instance_id, box->user_data, name.data(), name.size(), &hv)) {
        state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
            StringRef::createFromUTF8(err, std::strlen(err))));
        return ValueRef::create(false);
    }
    return ValueRef::create(true);
}

static ValueRef *hostProxyHas(ExecutionStateRef *state, ValueRef *thisValue, size_t argc, ValueRef **argv, bool) {
    (void)state; (void)thisValue; (void)argc; (void)argv;
    // Every name is "in" the host object.
    return ValueRef::create(true);
}

static ValueRef *hostProxyGetOwnPropertyDescriptor(ExecutionStateRef *state, ValueRef *thisValue, size_t argc, ValueRef **argv, bool) {
    (void)thisValue; (void)argc; (void)argv;
    // Present + configurable so hasOwnProperty is true; value left undefined (get trap supplies real reads).
    auto *desc = ObjectRef::create(state);
    desc->defineDataProperty(state, StringRef::createFromASCII("value"), ValueRef::createUndefined(), true, true, true);
    desc->defineDataProperty(state, StringRef::createFromASCII("writable"), ValueRef::create(true), true, true, true);
    desc->defineDataProperty(state, StringRef::createFromASCII("enumerable"), ValueRef::create(true), true, true, true);
    desc->defineDataProperty(state, StringRef::createFromASCII("configurable"), ValueRef::create(true), true, true, true);
    return desc;
}

static ValueRef *hostProxyOwnKeys(ExecutionStateRef *state, ValueRef *thisValue, size_t argc, ValueRef **argv, bool) {
    (void)thisValue; (void)argc; (void)argv;
    auto *box = hostBoxFromCallee(state);
    if (!box || !box->names_fn) return ArrayObjectRef::create(state);
    const char **names = nullptr;
    const size_t *lens = nullptr;
    size_t count = 0;
    box->names_fn(box->instance_id, box->user_data, &names, &lens, &count);
    if (!names || count == 0) return ArrayObjectRef::create(state);

    std::vector<size_t> order;
    order.reserve(count);
    std::vector<std::pair<uint32_t, size_t>> idxs;
    for (size_t i = 0; i < count; i++) {
        uint32_t n = 0;
        std::string s(names[i], lens ? lens[i] : std::strlen(names[i]));
        if (isCanonicalArrayIndex(s, &n)) idxs.push_back({n, i});
    }
    std::sort(idxs.begin(), idxs.end(), [](const auto &a, const auto &b) {
        if (a.first != b.first) return a.first < b.first;
        return a.second < b.second;
    });
    for (auto &p : idxs) order.push_back(p.second);
    for (size_t i = 0; i < count; i++) {
        uint32_t n = 0;
        std::string s(names[i], lens ? lens[i] : std::strlen(names[i]));
        if (!isCanonicalArrayIndex(s, &n)) order.push_back(i);
    }

    auto *arr = ArrayObjectRef::create(state, (uint64_t)order.size());
    for (size_t i = 0; i < order.size(); i++) {
        size_t idx = order[i];
        size_t len = lens ? lens[idx] : std::strlen(names[idx]);
        arr->setIndexedProperty(state, ValueRef::create((int)i), StringRef::createFromUTF8(names[idx], len));
    }
    return arr;
}

static FunctionObjectRef *makeHostTrap(ExecutionStateRef *state, HostObjectBox *box,
                                       ValueRef *(*fn)(ExecutionStateRef *, ValueRef *, size_t, ValueRef **, bool),
                                       const char *name) {
    AtomicStringRef *an = AtomicStringRef::create(state->context(), name, std::strlen(name));
    FunctionObjectRef::NativeFunctionInfo info(an, fn, 0, true, false);
    auto *f = FunctionObjectRef::create(state, info);
    f->setExtraData(box);
    return f;
}

extern "C" EscargotValue escargot_host_object_create(EscargotContext *c, int32_t instance_id, void *user_data,
                                                     EscargotHostGetFn get_fn, EscargotHostSetFn set_fn,
                                                     EscargotHostNamesFn names_fn, EscargotHostFinalizeFn finalize_fn) {
    if (!c) return nullptr;
    auto *box = new HostObjectBox{instance_id, user_data, get_fn, set_fn, names_fn, finalize_fn, false, c, nullptr};
    auto *pf = new EscargotContextOpaque::PendingFinal{&fireHostPending, box, false};
    box->pending = pf;
    {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        c->pending_finals.push_back(pf);
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, HostObjectBox *bx) -> ValueRef * {
            auto *target = ObjectRef::create(state);
            auto *handler = ObjectRef::create(state);
            handler->defineDataProperty(state, StringRef::createFromASCII("get"), makeHostTrap(state, bx, hostProxyGet, "get"), true, false, true);
            handler->defineDataProperty(state, StringRef::createFromASCII("set"), makeHostTrap(state, bx, hostProxySet, "set"), true, false, true);
            handler->defineDataProperty(state, StringRef::createFromASCII("has"), makeHostTrap(state, bx, hostProxyHas, "has"), true, false, true);
            handler->defineDataProperty(state, StringRef::createFromASCII("getOwnPropertyDescriptor"),
                makeHostTrap(state, bx, hostProxyGetOwnPropertyDescriptor, "getOwnPropertyDescriptor"), true, false, true);
            handler->defineDataProperty(state, StringRef::createFromASCII("ownKeys"),
                makeHostTrap(state, bx, hostProxyOwnKeys, "ownKeys"), true, false, true);
            auto *proxy = ProxyObjectRef::create(state, target, handler);
            // Destroy-time finalize via pending_finals (same contract as External).
            target->setExtraData(bx);
            return proxy;
        },
        box);
    if (!er.isSuccessful()) {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        delete box;
        return nullptr;
    }
    return retain(c, er.result);
}


// ---- ES module loader (PlatformRef) ----

static void cacheModule(EscargotContextOpaque *c, const std::string &path, ScriptRef *script) {
    if (!c || !script) return;
    for (auto &e : c->module_cache) {
        if (e.first == path) {
            e.second = PersistentRefHolder<ScriptRef>(script);
            return;
        }
    }
    c->module_cache.emplace_back(path, PersistentRefHolder<ScriptRef>(script));
}

static ScriptRef *findCachedModule(EscargotContextOpaque *c, const std::string &path) {
    if (!c) return nullptr;
    for (auto &e : c->module_cache) {
        if (e.first == path) return e.second.get();
    }
    return nullptr;
}

static std::string resolveModuleId(EscargotContextOpaque *c, const std::string &referrer,
                                   const std::string &specifier) {
    if (c && c->mod_resolve) {
        char *resolved = c->mod_resolve(c->mod_ud, referrer.c_str(), specifier.c_str());
        if (resolved) {
            std::string out(resolved);
            if (c->mod_free_resolved) c->mod_free_resolved(c->mod_ud, resolved);
            else std::free(resolved);
            return out;
        }
    }
    return specifier;
}

PlatformRef::LoadModuleResult BridgePlatform::onLoadModule(
    ContextRef *relatedContext, ScriptRef *whereRequestFrom, StringRef *moduleSrc, ModuleType type) {
    EscargotContextOpaque *c = lookupCtx(relatedContext);
    if (!c || !c->mod_load) {
        return LoadModuleResult(ErrorObjectRef::Code::TypeError,
            StringRef::createFromASCII("module loading unsupported (no loader)"));
    }
    std::string referrer;
    if (whereRequestFrom && whereRequestFrom->src()) {
        referrer = whereRequestFrom->src()->toStdUTF8String();
        for (auto &e : c->module_cache) {
            if (e.second.get() == whereRequestFrom) {
                referrer = e.first;
                break;
            }
        }
    }
    std::string specifier = moduleSrc ? moduleSrc->toStdUTF8String() : std::string();
    std::string absPath = resolveModuleId(c, referrer, specifier);
    if (ScriptRef *cached = findCachedModule(c, absPath)) {
        return LoadModuleResult(cached);
    }
    const char *src_ptr = nullptr;
    size_t src_len = 0;
    if (!c->mod_load(c->mod_ud, absPath.c_str(), &src_ptr, &src_len) || !src_ptr) {
        std::string msg = "could not load module '" + absPath + "'";
        return LoadModuleResult(ErrorObjectRef::Code::ReferenceError,
            StringRef::createFromUTF8(msg.data(), msg.size()));
    }
    auto source = StringRef::createFromUTF8(src_ptr, src_len);
    auto srcName = StringRef::createFromUTF8(absPath.data(), absPath.size());
    ScriptParserRef::InitializeScriptResult parsed;
    if (type == ModuleJSON) {
        parsed = relatedContext->scriptParser()->initializeJSONModule(source, srcName);
    } else {
        parsed = relatedContext->scriptParser()->initializeScript(source, srcName, true);
    }
    if (!parsed.isSuccessful()) {
        return LoadModuleResult(parsed.parseErrorCode, parsed.parseErrorMessage);
    }
    // Cache before return so circular imports find this ScriptRef while its own dependencies are still loading (didLoadModule also caches; cacheModule is idempotent).
    cacheModule(c, absPath, parsed.script.get());
    return LoadModuleResult(parsed.script.get());
}

void BridgePlatform::didLoadModule(ContextRef *relatedContext, OptionalRef<ScriptRef>,
                                   ScriptRef *loadedModule) {
    EscargotContextOpaque *c = lookupCtx(relatedContext);
    if (!c || !loadedModule) return;
    std::string path;
    if (loadedModule->src()) path = loadedModule->src()->toStdUTF8String();
    for (auto &e : c->module_cache) {
        if (e.second.get() == loadedModule) return;
    }
    cacheModule(c, path, loadedModule);
}

extern "C" void escargot_install_module_loader(EscargotContext *ctx, void *user_data,
                                               EscargotModResolveFn resolve,
                                               EscargotModLoadFn load,
                                               EscargotModFreeResolvedFn free_resolved) {
    if (!ctx) return;
    ctx->mod_ud = user_data;
    ctx->mod_resolve = resolve;
    ctx->mod_load = load;
    ctx->mod_free_resolved = free_resolved;
}

extern "C" void escargot_uninstall_module_loader(EscargotContext *ctx) {
    if (!ctx) return;
    ctx->mod_ud = nullptr;
    ctx->mod_resolve = nullptr;
    ctx->mod_load = nullptr;
    ctx->mod_free_resolved = nullptr;
    ctx->module_cache.clear();
}

static EscargotModuleEvalResult evalModuleScript(EscargotContextOpaque *c, StringRef *source,
                                                 StringRef *fname, const std::string &cache_key) {
    EscargotModuleEvalResult out{};
    auto parsed = c->ctx.get()->scriptParser()->initializeScript(source, fname, true);
    if (!parsed.isSuccessful()) {
        std::string __em;
        if (auto *__sr = parsed.parseErrorMessage) __em = __sr->toStdUTF8String();
        if (__em.empty()) __em = "module parse error";
        escargotEvalSetModuleErrStr(out, __em);
        return out;
    }
    cacheModule(c, cache_key, parsed.script.get());
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, ScriptRef *script) -> ValueRef * {
            return script->execute(state);
        },
        parsed.script.get());
    drainPendingJobsChecked(c);
    if (!er.isSuccessful()) {
        std::string __em;
        if (auto *__sr = er.resultOrErrorToString(c->ctx.get())) __em = __sr->toStdUTF8String();
        if (__em.empty()) __em = "module evaluation error";
        escargotEvalSetModuleErrStr(out, __em);
        return out;
    }
    ValueRef *result = er.result;
    if (!result || result->isUndefined() || result->isNull()) return out;
    if (result->isObject()) {
        { char *__p = escargot_json_stringify(c, result); escargotEvalSetModuleResult(out, __p, __p ? std::strlen(__p) : 0); }
    } else {
        { size_t __n = 0; char *__p = escargot_value_to_utf8_n(c, result, &__n); escargotEvalSetModuleResult(out, __p, __n); }
    }
    return out;
}

extern "C" EscargotModuleEvalResult escargot_eval_module(EscargotContext *c, const char *src, size_t src_len,
                                                         const char *filename, size_t filename_len) {
    EscargotModuleEvalResult out{};
    if (!c || !c->ctx.get() || !src) {
        escargotEvalSetModuleErrStr(out, "invalid context");
        return out;
    }
    auto source = StringRef::createFromUTF8(src, src_len);
    std::string fname_s(filename ? filename : "", filename_len);
    if (fname_s.empty()) fname_s = "<module>";
    auto fname = StringRef::createFromUTF8(fname_s.data(), fname_s.size());
    return evalModuleScript(c, source, fname, fname_s);
}

extern "C" EscargotModuleEvalResult escargot_import_module(EscargotContext *c, const char *specifier) {
    EscargotModuleEvalResult out{};
    if (!c || !c->ctx.get() || !specifier) {
        escargotEvalSetModuleErrStr(out, "invalid context");
        return out;
    }
    if (!c->mod_load) {
        escargotEvalSetModuleErrStr(out, "no module loader configured");
        return out;
    }
    std::string absPath = resolveModuleId(c, "", specifier);
    if (ScriptRef *cached = findCachedModule(c, absPath)) {
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, ScriptRef *script) -> ValueRef * {
                return script->execute(state);
            },
            cached);
        drainPendingJobsChecked(c);
        if (!er.isSuccessful()) {
            std::string __em;
            if (auto *__sr = er.resultOrErrorToString(c->ctx.get())) __em = __sr->toStdUTF8String();
            if (__em.empty()) __em = "module evaluation error";
            escargotEvalSetModuleErrStr(out, __em);
        }
        return out;
    }
    const char *src_ptr = nullptr;
    size_t src_len = 0;
    if (!c->mod_load(c->mod_ud, absPath.c_str(), &src_ptr, &src_len) || !src_ptr) {
        std::string msg = std::string("could not load module '") + absPath + "'";
        escargotEvalSetModuleErrStr(out, msg);
        return out;
    }
    auto source = StringRef::createFromUTF8(src_ptr, src_len);
    auto fname = StringRef::createFromUTF8(absPath.data(), absPath.size());
    return evalModuleScript(c, source, fname, absPath);
}


// ---- NativeHandle (opaque + call + finalize) ----
static const uint32_t kNativeHandleMagic = 0x4E484E44u; // 'NHND'

struct NativeHandleBox {
    uint32_t magic = kNativeHandleMagic;
    void *handle_data = nullptr;
    EscargotNativeFn call_fn = nullptr;
    EscargotNhFinalize finalize = nullptr;
    EscargotContextOpaque *owner = nullptr;
    EscargotContextOpaque::PendingFinal *pending = nullptr;
};

static void fireNativeHandlePending(void *data) {
    auto *bx = static_cast<NativeHandleBox *>(data);
    if (!bx) return;
    // Idempotent: GC may still run after teardown-forced fire, or vice versa.
    if (bx->magic != kNativeHandleMagic) return;
    bx->magic = 0;
    if (bx->pending) {
        bx->pending->fired = true;
        bx->pending = nullptr;
    }
    if (bx->finalize) {
        auto fin = bx->finalize;
        bx->finalize = nullptr;
        fin(bx->handle_data);
    }
    bx->handle_data = nullptr;
    delete bx;
}
// NOTE: Do not register Memory::gcRegisterFinalizer on the NH object while also using pending_finals teardown. Escargot has no unregister API, so GC finalizers cannot safely coexist with teardown-owned finalization. Teardown-forced finalize remains the contract.

static ValueRef *nativeHandleTrampoline(ExecutionStateRef *state, ValueRef *thisValue, size_t argc, ValueRef **argv,
                                          bool isConstructCall) {
    (void)isConstructCall;
    auto *self = state->resolveCallee()->asFunctionObject();
    auto *bx = static_cast<NativeHandleBox *>(self->extraData());
    if (!bx || bx->magic != kNativeHandleMagic || !bx->call_fn || !bx->owner) {
        state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::TypeError,
            StringRef::createFromASCII("NativeHandle is not callable")));
        return ValueRef::createUndefined();
    }
    EscargotContext *c = bx->owner;
    std::vector<EscargotValue> args(argc);
    for (size_t i = 0; i < argc; ++i) args[i] = argv[i];
    c->pending_throw.clear();
    c->pending_throw_set = false;
    EscargotValue out = bx->call_fn(c, thisValue, args.data(), argc, bx->handle_data);
    if (c->pending_throw_value) {
        EscargotValue pending = c->pending_throw_value;
        ValueRef *exc = asVal(pending);
        c->pending_throw_value = nullptr;
        c->pending_throw.clear();
        c->pending_throw_set = false;
        if (out) escargot_free_value(c, out);
        escargot_free_value(c, pending);
        state->throwException(exc);
        return ValueRef::createUndefined();
    }
    if (c->pending_throw_set) {
        std::string msg = c->pending_throw;
        c->pending_throw.clear();
        c->pending_throw_set = false;
        if (out) escargot_free_value(c, out);
        state->throwException(ErrorObjectRef::create(state, ErrorObjectRef::Code::None,
            StringRef::createFromUTF8(msg.data(), msg.size())));
        return ValueRef::createUndefined();
    }
    // Same ownership rule as nativeTrampoline: drop protect-map ownership before returning to JS.
    if (!out) return ValueRef::createUndefined();
    ValueRef *ret = asVal(out);
    escargot_free_value(c, out);
    return ret;
}

extern "C" EscargotValue escargot_native_handle_create(EscargotContext *c, void *handle_data,
                                                       EscargotNativeFn call_fn, EscargotNhFinalize finalize) {
    if (!c || !handle_data) return nullptr;
    auto *box = new NativeHandleBox{};
    box->handle_data = handle_data;
    box->call_fn = call_fn;
    box->finalize = finalize;
    box->owner = c;
    auto *pf = new EscargotContextOpaque::PendingFinal{&fireNativeHandlePending, box, false};
    box->pending = pf;
    {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        c->pending_finals.push_back(pf);
    }
    if (call_fn) {
        auto er = Evaluator::execute(c->ctx.get(),
            [](ExecutionStateRef *state, NativeHandleBox *b) -> ValueRef * {
                AtomicStringRef *an = AtomicStringRef::create(state->context(), "NativeHandle");
                FunctionObjectRef::NativeFunctionInfo info(an, nativeHandleTrampoline, 0, true, false);
                auto *f = FunctionObjectRef::create(state, info);
                f->setExtraData(b);
                return f;
            },
            box);
        if (!er.isSuccessful()) {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            auto &vec = c->pending_finals;
            vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
            delete pf;
            delete box;
            return nullptr;
        }
        return retain(c, er.result);
    }
    auto er = Evaluator::execute(c->ctx.get(),
        [](ExecutionStateRef *state, NativeHandleBox *b) -> ValueRef * {
            auto *o = ObjectRef::create(state);
            o->setExtraData(b);
            return o;
        },
        box);
    if (!er.isSuccessful()) {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        delete box;
        return nullptr;
    }
    return retain(c, er.result);
}

extern "C" void *escargot_native_handle_get(EscargotContext *c, EscargotValue v) {
    (void)c;
    if (!v || !asVal(v)->isObject()) return nullptr;
    auto *data = asVal(v)->asObject()->extraData();
    if (!data) return nullptr;
    auto *bx = static_cast<NativeHandleBox *>(data);
    if (bx->magic != kNativeHandleMagic) return nullptr;
    return bx->handle_data;
}

extern "C" bool escargot_native_handle_is(EscargotContext *c, EscargotValue v) {
    return escargot_native_handle_get(c, v) != nullptr;
}
