#include "hermes_bridge.h"

#include <hermes/hermes.h>
#include <jsi/instrumentation.h>
#include <jsi/jsi.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cmath>
#include <cstring>
#include <deque>
#include <list>
#include <memory>
#include <optional>
#include <limits>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include <functional>
#include <fstream>
#include <sstream>
#include <errno.h>
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <io.h>
#else
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#endif

namespace jsi = facebook::jsi;
using FbHermesRuntime = facebook::hermes::HermesRuntime;

struct JsbayHermesRuntimeOpaque {
    std::unique_ptr<FbHermesRuntime> rt;
};

typedef void (*HermesErrorObserverFn)(int32_t instance_id, int32_t kind, HermesValue promise, HermesValue value, void *ud);
static void hermes_notify_error_observer(JsbayHermesContextOpaque *ctx, int32_t kind, const jsi::Value &promise, const jsi::Value &value);

struct HermesPendingTrackerRejection {
    uint64_t id;
    jsi::Value reason;
    jsi::Value promise;
};

struct JsbayHermesContextOpaque {
    JsbayHermesRuntimeOpaque *owner = nullptr;
    FbHermesRuntime *rt = nullptr;
    void *opaque = nullptr;
    JsbayHermesInspector *inspector = nullptr;
    std::mutex protect_mu;
    std::unordered_map<jsi::Value *, std::pair<int, std::unique_ptr<jsi::Value>>> protect;
    std::string pending_throw;
    // True when hermes_throw recorded a pending string error (message may be empty).
    bool pending_throw_set = false;
    // A null HermesValue can represent an intentional JavaScript undefined exception.
    bool pending_throw_undefined = false;
    const char *pending_throw_literal = nullptr;
    // Owned exception value for host trampoline (takes precedence over pending_throw string).
    std::unique_ptr<jsi::Value> pending_throw_value;
    struct PendingFinal {
        void (*fire)(void *);
        void *data;
        bool fired;
    };
    std::mutex finals_mu;
    std::vector<PendingFinal *> pending_finals;
    // Promise state side-table for Deferreds we create (JS object identity, not Value* wrapper).
    std::mutex promise_mu;
    std::unordered_map<uint64_t, std::pair<int, jsi::Value *>> promise_state; // state, result retained ptr
    // Captured at context_new before user code can replace page Object.keys / Object.defineProperty / DataView.
    std::unique_ptr<jsi::Function> pristine_object_keys;
    std::unique_ptr<jsi::Function> pristine_object_create;
    std::unique_ptr<jsi::Function> pristine_object_define_property;
    // Pristine Object constructor for ToObject boxing of primitive receivers (ignore page-replaced globalThis.Object).
    std::unique_ptr<jsi::Function> pristine_object;
    // Pristine Reflect.deleteProperty for jsbay_value_delete (ignore page-replaced Reflect).
    std::unique_ptr<jsi::Function> pristine_reflect_delete_property;
    // Pristine Reflect.get so primitive property reads keep the primitive as the getter receiver.
    std::unique_ptr<jsi::Function> pristine_reflect_get;
    // Pristine Reflect.set so primitive property writes invoke inherited setters with the primitive receiver.
    std::unique_ptr<jsi::Function> pristine_reflect_set;
    // Pristine TypeError constructor so host-generated TypeErrors keep their name when the page replaces globalThis.TypeError.
    std::unique_ptr<jsi::Function> pristine_type_error;
    std::unique_ptr<jsi::Object> pristine_dataview_proto;
    // Pristine DataView.prototype getters (captured once; ignore mutated prototype accessors).
    std::unique_ptr<jsi::Function> pristine_dv_buffer_get;
    std::unique_ptr<jsi::Function> pristine_dv_byte_offset_get;
    std::unique_ptr<jsi::Function> pristine_dv_byte_length_get;
    // Pristine %TypedArray%.prototype getters (ignore instance exotic own getters).
    std::unique_ptr<jsi::Function> pristine_ta_buffer_get;
    std::unique_ptr<jsi::Function> pristine_ta_byte_offset_get;
    std::unique_ptr<jsi::Function> pristine_ta_byte_length_get;
    // Pristine %TypedArray%.prototype[Symbol.toStringTag] getter (ignores instance own tags).
    std::unique_ptr<jsi::Function> pristine_ta_to_string_tag_get;
    // %TypedArray% intrinsic (Uint8Array.__proto__) — instanceof brand check without global Uint8Array.
    std::unique_ptr<jsi::Function> pristine_typed_array_ctor;
    // Pristine Map.prototype / Set.prototype `size` getters (ignore own-property shadows / NaN).
    std::unique_ptr<jsi::Function> pristine_map_size_get;
    std::unique_ptr<jsi::Function> pristine_set_size_get;
    // Pristine Date.prototype.getTime (Date brand without Object.prototype.toString / toStringTag).
    std::unique_ptr<jsi::Function> pristine_date_gettime;
    // Pristine JSON.parse / JSON.stringify (C ABI must ignore script-replaced globalThis.JSON).
    std::unique_ptr<jsi::Function> pristine_json_parse;
    std::unique_ptr<jsi::Function> pristine_json_stringify;
    // Unary ToNumber helper `(function(x){return +x;})` — call with the value; never stash args in a mutable global slot.
    std::unique_ptr<jsi::Function> pristine_to_number;
    // Pristine `instanceof` checker `(v, c) => v instanceof c` captured before scripts can replace globalThis.Function.
    std::unique_ptr<jsi::Function> pristine_instanceof_checker;
    // Host WeakMap for stable JS object identity across distinct retained Value wrappers.
    std::unique_ptr<jsi::Object> identity_wm;
    // Pristine WeakMap.prototype has/get/set — ignore script replacements of the mutable prototype.
    std::unique_ptr<jsi::Function> pristine_wm_has;
    std::unique_ptr<jsi::Function> pristine_wm_get;
    std::unique_ptr<jsi::Function> pristine_wm_set;
    uint64_t next_identity_id = 1;
    // Rejection candidates survive checkpoints until they are handled or reported.
    HermesRejectionTrackerFn rejection_fn = nullptr;
    void *rejection_ud = nullptr;
    int32_t rejection_instance_id = 0;
    std::vector<std::pair<bool, std::string>> pending_rejections;
    std::deque<HermesPendingTrackerRejection> tracker_pending_unhandled;
    std::unordered_set<uint64_t> tracker_pending_unhandled_ids;
    std::vector<std::pair<uint64_t, std::string>> tracker_pending_handled;
    static constexpr uint64_t kTrackerFormattingIdle = UINT64_MAX;
    uint64_t tracker_formatting_id = kTrackerFormattingIdle;
    bool tracker_formatting_handled = false;
    uint64_t rejection_registration_generation = 0;
    uint64_t error_observer_registration_generation = 0;
    bool rejection_flush_in_progress = false;
    bool rejection_hook_installed = false;
    // Typed asynchronous-error observer. Receives borrowed promise/value handles built by the Zig trampoline.
    HermesErrorObserverFn error_observer_fn = nullptr;
    void *error_observer_ud = nullptr;
    int32_t error_observer_instance_id = 0;
    static constexpr size_t kMaxPendingRejections = 1024;
    static constexpr size_t kMaxObserverReportedRejections = 1024;
    struct ObserverReportedEntry {
        jsi::Value promise;
        jsi::Value reason;
        std::list<uint64_t>::iterator order_it;
        // Legacy tracker registration that received the unhandled event. 0 means it did not.
        uint64_t legacy_generation = 0;
    };
    std::list<uint64_t> observer_reported_order;
    std::unordered_map<uint64_t, ObserverReportedEntry> observer_reported;
    // Promises evicted from the bounded strong cache stay weakly reachable so a later handled event can still name the original promise and reason.
    struct ObserverWeakEntry {
        std::unique_ptr<jsi::WeakObject> promise;
        std::unique_ptr<jsi::WeakObject> reason_weak;
        std::unique_ptr<jsi::Value> reason_strong;
        uint64_t legacy_generation = 0;
        size_t sweep_index = 0;
    };
    std::unordered_map<uint64_t, ObserverWeakEntry> observer_reported_weak;
    // Legacy tracker generation that received each reported unhandled rejection. Kept when the typed observer cache is replaced.
    struct LegacyDeliveryEntry {
        uint64_t generation = 0;
        std::unique_ptr<jsi::WeakObject> promise;
    };
    std::unordered_map<uint64_t, LegacyDeliveryEntry> legacy_rejection_delivery;
    std::vector<uint64_t> legacy_rejection_delivery_sweep;
    size_t legacy_rejection_delivery_sweep_at = 0;
    std::vector<uint64_t> observer_reported_weak_sweep;
    size_t observer_reported_weak_sweep_at = 0;
    int32_t rejection_timer_next = 1;
    std::unordered_map<int32_t, std::shared_ptr<bool>> rejection_timer_cancelled;
    // Host macrotask pump for sync TLA waits (registered from Zig).
    HermesHostProgressFn host_progress_fn = nullptr;
    void *host_progress_ud = nullptr;
    // Owned HostFnState cleanups run before protect-map teardown so MethodBox free cannot UAF.
    std::mutex host_fn_mu;
    std::vector<std::function<void()>> host_fn_invalidate;
};

static constexpr const char *kPendingThrowStorageFailure = "out of memory while recording native exception";

static void setPendingThrowMessage(JsbayHermesContextOpaque *c, const char *message) noexcept {
    if (!c) return;
    c->pending_throw_value.reset();
    c->pending_throw_undefined = false;
    c->pending_throw_literal = nullptr;
    c->pending_throw.clear();
    try {
        c->pending_throw = message ? message : "Error";
        c->pending_throw_set = true;
    } catch (...) {
        c->pending_throw_set = false;
        c->pending_throw_literal = kPendingThrowStorageFailure;
    }
}

static void hermes_flush_pending_rejections(JsbayHermesContext *c);

static jsi::Value *asVal(HermesValue v) { return static_cast<jsi::Value *>(v); }

static HermesValue retainOwned(JsbayHermesContextOpaque *c, std::unique_ptr<jsi::Value> heap) {
    jsi::Value *ptr = heap.get();
    std::lock_guard<std::mutex> lock(c->protect_mu);
    c->protect.emplace(ptr, std::make_pair(1, std::move(heap)));
    return ptr;
}

static HermesValue retainMove(JsbayHermesContextOpaque *c, jsi::Value &&v) {
    return retainOwned(c, std::make_unique<jsi::Value>(std::move(v)));
}

static void release(JsbayHermesContextOpaque *c, jsi::Value *v) {
    if (!c || !v) return;
    bool gone = false;
    {
        std::lock_guard<std::mutex> lock(c->protect_mu);
        auto it = c->protect.find(v);
        if (it == c->protect.end()) return;
        if (--it->second.first <= 0) {
            c->protect.erase(it);
            gone = true;
        }
    }
    if (!gone) return;
    // Settlement records are keyed by JS object identity (see hermes_object_identity), not by this wrapper address — cleanup is via hermes_promise_forget / context_free.
}

static char *dupCString(const std::string &s) {
    char *out = static_cast<char *>(std::malloc(s.size() + 1));
    if (!out) return nullptr;
    std::memcpy(out, s.data(), s.size());
    out[s.size()] = 0;
    return out;
}

static void hermesEvalSetResult(HermesEvalResult &out, const std::string &s) {
    out.result = dupCString(s);
    out.result_len = out.result ? s.size() : 0;
}

static void hermesEvalSetErr(HermesEvalResult &out, const std::string &s) {
    out.err = dupCString(s);
    out.err_len = out.err ? s.size() : 0;
}

// Prefer JSI ToString for numbers so 0.1 → "0.1" (not "%.17g" → "0.10000000000000001"), including NaN / ±Infinity. Shared by display + UTF-8 export paths.
static std::string numberToJsString(FbHermesRuntime &rt, const jsi::Value &result) {
    try {
        return result.toString(rt).utf8(rt);
    } catch (...) {
        return "NaN";
    }
}

static std::string valueToDisplayString(FbHermesRuntime &rt, const jsi::Value &result) {
    if (result.isUndefined()) return "undefined";
    if (result.isNull()) return "null";
    if (result.isBool()) return result.getBool() ? "true" : "false";
    if (result.isNumber()) return numberToJsString(rt, result);
    if (result.isString()) return result.getString(rt).utf8(rt);
    // Eval display: prefer JSON for objects/arrays (match Escargot eval path).
    try {
        auto JSON = rt.global().getPropertyAsObject(rt, "JSON");
        auto stringify = JSON.getPropertyAsFunction(rt, "stringify");
        jsi::Value jsoned = stringify.call(rt, result);
        if (jsoned.isString()) return jsoned.getString(rt).utf8(rt);
    } catch (...) {
    }
    try {
        return result.toString(rt).utf8(rt);
    } catch (...) {
        return "[object Object]";
    }
}

static std::string valueToJsString(FbHermesRuntime &rt, const jsi::Value &result) {
    if (result.isUndefined()) return "undefined";
    if (result.isNull()) return "null";
    if (result.isBool()) return result.getBool() ? "true" : "false";
    if (result.isNumber()) return numberToJsString(rt, result);
    if (result.isString()) return result.getString(rt).utf8(rt);
    // Propagate toString/valueOf failures so hermes_value_to_utf8_n / NativeArgs.toString return null like QuickJS/JSC.
    return result.toString(rt).utf8(rt);
}

extern "C" void hermes_globals_ensure(void) {}

// max_heap_bytes==0 → Hermes default MaxHeapSize (3GiB). Non-zero sets GCConfig at Runtime create time only; there is no runtime setMemoryLimit on Hermes.
extern "C" JsbayHermesRuntime *hermes_runtime_new(uint64_t max_heap_bytes) {
    auto *rt = new JsbayHermesRuntimeOpaque();
    auto gc_builder = ::hermes::vm::GCConfig::Builder();
    if (max_heap_bytes != 0) {
        const auto cap = static_cast<::hermes::vm::gcheapsize_t>(
            std::min<uint64_t>(
                max_heap_bytes,
                static_cast<uint64_t>(std::numeric_limits<::hermes::vm::gcheapsize_t>::max())));
        // Hermes raises MaxHeapSize to InitHeapSize when Max < Init; keep Init <= cap.
        const auto default_init = static_cast<::hermes::vm::gcheapsize_t>(32u << 20);
        const auto init = std::min(cap, default_init);
        gc_builder.withInitHeapSize(init).withMaxHeapSize(cap);
    }
    auto conf = ::hermes::vm::RuntimeConfig::Builder()
        .withMicrotaskQueue(true)
        .withES6Class(true)
        .withEnableHermesInternal(true)
        .withEnableHermesInternalTestMethods(true) // detachArrayBuffer for transfer polyfill
        .withAsyncBreakCheckInEval(true) // requestInterrupt → asyncTriggerTimeout
        .withGCConfig(gc_builder.build())
        .build();
    rt->rt = facebook::hermes::makeHermesRuntime(conf);
    return rt;
}
extern "C" void hermes_runtime_free(JsbayHermesRuntime *rt) { delete rt; }
extern "C" void hermes_runtime_gc(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return;
    try {
        rt->rt->instrumentation().collectGarbage("jsbay");
    } catch (...) {
    }
}
extern "C" uint64_t hermes_runtime_allocated_bytes(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return 0;
    try {
        auto info = rt->rt->instrumentation().getHeapInfo(false);
        auto it = info.find("hermes_allocatedBytes");
        if (it != info.end()) return static_cast<uint64_t>(it->second > 0 ? it->second : 0);
        it = info.find("hermes_heapSize");
        if (it != info.end()) return static_cast<uint64_t>(it->second > 0 ? it->second : 0);
    } catch (...) {
    }
    return 0;
}
extern "C" uint64_t hermes_runtime_heap_size(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return 0;
    try {
        auto info = rt->rt->instrumentation().getHeapInfo(false);
        auto it = info.find("hermes_heapSize");
        if (it != info.end()) return static_cast<uint64_t>(it->second > 0 ? it->second : 0);
    } catch (...) {
    }
    return 0;
}

// IHermes async break — callable from any thread. Requires AsyncBreakCheckInEval.
extern "C" void hermes_runtime_async_trigger_timeout(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return;
    try {
        rt->rt->asyncTriggerTimeout();
    } catch (...) {
    }
}
extern "C" void hermes_runtime_watch_time_limit(JsbayHermesRuntime *rt, uint32_t timeout_ms) {
    if (!rt || !rt->rt) return;
    try {
        rt->rt->watchTimeLimit(timeout_ms);
    } catch (...) {
    }
}
extern "C" void hermes_runtime_unwatch_time_limit(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return;
    try {
        rt->rt->unwatchTimeLimit();
    } catch (...) {
    }
}

// asyncTriggerTimeout sets a sticky Timeout AsyncBreak bit that survives unwatchTimeLimit. A no-op eval with AsyncBreakCheckInEval clears it (throws once). Call after idle stop/destroy.
extern "C" void hermes_runtime_drain_async_timeout(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return;
    try {
        rt->rt->unwatchTimeLimit();
    } catch (...) {
    }
    try {
        (void)rt->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>(""), "<jsbay-drain-timeout>");
    } catch (...) {
        // Expected: "Javascript execution has timed out." — bit cleared.
    }
}

extern "C" JsbayHermesContext *hermes_context_new(JsbayHermesRuntime *rt) {
    if (!rt || !rt->rt) return nullptr;
    auto *c = new JsbayHermesContextOpaque();
    c->owner = rt;
    c->rt = rt->rt.get();
    // Hermes Promise scheduling expects global setImmediate; map it to the JSI microtask queue.
    try {
        auto setImmediate = jsi::Function::createFromHostFunction(
            *c->rt, jsi::PropNameID::forAscii(*c->rt, "setImmediate"), 1,
            [](jsi::Runtime &runtime, const jsi::Value &, const jsi::Value *args, size_t count) -> jsi::Value {
                if (count > 0 && args[0].isObject() && args[0].getObject(runtime).isFunction(runtime)) {
                    runtime.queueMicrotask(args[0].getObject(runtime).getFunction(runtime));
                }
                return jsi::Value::undefined();
            });
        c->rt->global().setProperty(*c->rt, "setImmediate", setImmediate);
    } catch (...) {
    }
    // ArrayBuffer.prototype.transfer — Hermes pin has no native transfer; polyfill via copy + HermesInternal.detachArrayBuffer (test-methods). Escargot has native transfer.
    try {
        static const char kTransferPoly[] = R"JS(
(function () {
  if (typeof ArrayBuffer === 'undefined') return;
  var HI = typeof HermesInternal !== 'undefined' ? HermesInternal : null;
  if (!HI || typeof HI.detachArrayBuffer !== 'function') return;
  var detachedSet = typeof WeakSet === 'function' ? new WeakSet() : null;
  if (typeof ArrayBuffer.prototype.transfer !== 'function') {
    var abByteLengthGet = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'byteLength').get;
    ArrayBuffer.prototype.transfer = function (newByteLength) {
      var src = this;
      if (!(src instanceof ArrayBuffer))
        throw new TypeError('Method ArrayBuffer.prototype.transfer called on incompatible receiver');
      if (detachedSet && detachedSet.has(src))
        throw new TypeError('Cannot perform ArrayBuffer.prototype.transfer on a detached ArrayBuffer');
      var len = abByteLengthGet.call(src);
      // Spec: undefined keeps source length; otherwise ToNumber (unary +; BigInt throws TypeError) then ToIndex (null/NaN/+0/-0 -> 0).
      var n;
      if (newByteLength === undefined) {
        n = len;
      } else {
        n = +newByteLength;
        if (n !== n || n === 0) {
          n = 0;
        } else {
          if (!Number.isFinite(n)) throw new RangeError('Invalid array buffer length');
          n = Math.trunc(n);
          if (n < 0 || n > Number.MAX_SAFE_INTEGER)
            throw new RangeError('Invalid array buffer length');
        }
      }
      var dst = new ArrayBuffer(n);
      var copy = Math.min(len, n);
      if (copy > 0) new Uint8Array(dst, 0, copy).set(new Uint8Array(src, 0, copy));
      HI.detachArrayBuffer(src);
      if (detachedSet) detachedSet.add(src);
      return dst;
    };
  }
  if (Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'detached') == null) {
    Object.defineProperty(ArrayBuffer.prototype, 'detached', {
      configurable: true,
      enumerable: false,
      get: function () {
        return !!(detachedSet && detachedSet.has(this));
      }
    });
  }
})();
)JS";
        c->rt->evaluateJavaScript(std::make_shared<jsi::StringBuffer>(kTransferPoly), "<jsbay-ab-transfer>");
    } catch (...) {
    }
    try {
        auto Object = c->rt->global().getPropertyAsFunction(*c->rt, "Object");
        auto keys = Object.getPropertyAsFunction(*c->rt, "keys");
        c->pristine_object_keys = std::make_unique<jsi::Function>(std::move(keys));
        auto create = Object.getPropertyAsFunction(*c->rt, "create");
        c->pristine_object_create = std::make_unique<jsi::Function>(std::move(create));
        auto defineProp = Object.getPropertyAsFunction(*c->rt, "defineProperty");
        c->pristine_object_define_property = std::make_unique<jsi::Function>(std::move(defineProp));
        // Move last: Function is move-only; keep the pristine ctor for ToObject boxing of primitives.
        c->pristine_object = std::make_unique<jsi::Function>(std::move(Object));
    } catch (...) {
        c->pristine_object.reset();
        c->pristine_object_keys.reset();
        c->pristine_object_create.reset();
        c->pristine_object_define_property.reset();
    }
    try {
        auto TE = c->rt->global().getPropertyAsFunction(*c->rt, "TypeError");
        c->pristine_type_error = std::make_unique<jsi::Function>(std::move(TE));
    } catch (...) {
        c->pristine_type_error.reset();
    }
    try {
        auto Reflect = c->rt->global().getPropertyAsObject(*c->rt, "Reflect");
        auto del = Reflect.getPropertyAsFunction(*c->rt, "deleteProperty");
        c->pristine_reflect_delete_property = std::make_unique<jsi::Function>(std::move(del));
        auto get = Reflect.getPropertyAsFunction(*c->rt, "get");
        c->pristine_reflect_get = std::make_unique<jsi::Function>(std::move(get));
        auto set = Reflect.getPropertyAsFunction(*c->rt, "set");
        c->pristine_reflect_set = std::make_unique<jsi::Function>(std::move(set));
    } catch (...) {
        c->pristine_reflect_delete_property.reset();
        c->pristine_reflect_get.reset();
        c->pristine_reflect_set.reset();
    }
    try {
        auto proto = c->rt->global()
            .getPropertyAsFunction(*c->rt, "DataView")
            .getProperty(*c->rt, "prototype")
            .asObject(*c->rt);
        c->pristine_dataview_proto = std::make_unique<jsi::Object>(std::move(proto));
    } catch (...) {
        c->pristine_dataview_proto.reset();
    }
    try {
        const char *kGrabDv = R"JS(
            (function () {
              var P = DataView.prototype;
              return [
                Object.getOwnPropertyDescriptor(P, 'buffer').get,
                Object.getOwnPropertyDescriptor(P, 'byteOffset').get,
                Object.getOwnPropertyDescriptor(P, 'byteLength').get
              ];
            })()
        )JS";
        auto arrVal = c->rt->evaluateJavaScript(std::make_shared<jsi::StringBuffer>(kGrabDv), "<jsbay-dv-getters>");
        auto arr = arrVal.asObject(*c->rt).asArray(*c->rt);
        c->pristine_dv_buffer_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 0).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_dv_byte_offset_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 1).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_dv_byte_length_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 2).asObject(*c->rt).asFunction(*c->rt));
    } catch (...) {
        c->pristine_dv_buffer_get.reset();
        c->pristine_dv_byte_offset_get.reset();
        c->pristine_dv_byte_length_get.reset();
    }
    try {
        auto WM = c->rt->global().getPropertyAsFunction(*c->rt, "WeakMap");
        c->identity_wm = std::make_unique<jsi::Object>(WM.callAsConstructor(*c->rt).asObject(*c->rt));
        // Capture pristine WeakMap.prototype methods before user code can replace them.
        const char *kGrabWm = R"JS(
            (function () {
              var P = WeakMap.prototype;
              return [P.has, P.get, P.set];
            })()
        )JS";
        auto arrVal = c->rt->evaluateJavaScript(std::make_shared<jsi::StringBuffer>(kGrabWm), "<jsbay-wm-methods>");
        auto arr = arrVal.asObject(*c->rt).asArray(*c->rt);
        c->pristine_wm_has = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 0).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_wm_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 1).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_wm_set = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 2).asObject(*c->rt).asFunction(*c->rt));
    } catch (...) {
        c->identity_wm.reset();
        c->pristine_wm_has.reset();
        c->pristine_wm_get.reset();
        c->pristine_wm_set.reset();
    }
    try {
        // Evaluate once so we grab real accessor .get functions off %TypedArray%.prototype.
        const char *kGrab = R"JS(
            (function () {
              var TAP = Object.getPrototypeOf(Uint8Array.prototype);
              return [
                Object.getOwnPropertyDescriptor(TAP, 'buffer').get,
                Object.getOwnPropertyDescriptor(TAP, 'byteOffset').get,
                Object.getOwnPropertyDescriptor(TAP, 'byteLength').get,
                Object.getOwnPropertyDescriptor(TAP, Symbol.toStringTag).get,
                Uint8Array.__proto__
              ];
            })()
        )JS";
        auto arrVal = c->rt->evaluateJavaScript(std::make_shared<jsi::StringBuffer>(kGrab), "<jsbay-ta-getters>");
        auto arr = arrVal.asObject(*c->rt).asArray(*c->rt);
        c->pristine_ta_buffer_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 0).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_ta_byte_offset_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 1).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_ta_byte_length_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 2).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_ta_to_string_tag_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 3).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_typed_array_ctor = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 4).asObject(*c->rt).asFunction(*c->rt));
    } catch (const std::exception &e) {
        c->pristine_ta_buffer_get.reset();
        c->pristine_ta_byte_offset_get.reset();
        c->pristine_ta_byte_length_get.reset();
        c->pristine_ta_to_string_tag_get.reset();
        c->pristine_typed_array_ctor.reset();
    } catch (...) {
        c->pristine_ta_buffer_get.reset();
        c->pristine_ta_byte_offset_get.reset();
        c->pristine_ta_byte_length_get.reset();
        c->pristine_ta_to_string_tag_get.reset();
        c->pristine_typed_array_ctor.reset();
    }
    try {
        const char *kGrabSize = R"JS(
            (function () {
              return [
                Object.getOwnPropertyDescriptor(Map.prototype, 'size').get,
                Object.getOwnPropertyDescriptor(Set.prototype, 'size').get
              ];
            })()
        )JS";
        auto arrVal = c->rt->evaluateJavaScript(std::make_shared<jsi::StringBuffer>(kGrabSize), "<jsbay-collection-size-getters>");
        auto arr = arrVal.asObject(*c->rt).asArray(*c->rt);
        c->pristine_map_size_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 0).asObject(*c->rt).asFunction(*c->rt));
        c->pristine_set_size_get = std::make_unique<jsi::Function>(
            arr.getValueAtIndex(*c->rt, 1).asObject(*c->rt).asFunction(*c->rt));
    } catch (...) {
        c->pristine_map_size_get.reset();
        c->pristine_set_size_get.reset();
    }
    try {
        const char *kGrabDateGetTime = R"JS(
            (function () {
              return Date.prototype.getTime;
            })()
        )JS";
        auto gtVal = c->rt->evaluateJavaScript(std::make_shared<jsi::StringBuffer>(kGrabDateGetTime),
                                               "<jsbay-date-gettime>");
        c->pristine_date_gettime = std::make_unique<jsi::Function>(
            gtVal.asObject(*c->rt).asFunction(*c->rt));
    } catch (...) {
        c->pristine_date_gettime.reset();
    }
    try {
        auto JSON = c->rt->global().getPropertyAsObject(*c->rt, "JSON");
        c->pristine_json_parse = std::make_unique<jsi::Function>(
            JSON.getPropertyAsFunction(*c->rt, "parse"));
        c->pristine_json_stringify = std::make_unique<jsi::Function>(
            JSON.getPropertyAsFunction(*c->rt, "stringify"));
    } catch (...) {
        c->pristine_json_parse.reset();
        c->pristine_json_stringify.reset();
    }
    try {
        jsi::Value to_number_fn = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>("(function(x){return +x;})"), "<jsbay-tonumber-fn>");
        c->pristine_to_number = std::make_unique<jsi::Function>(
            to_number_fn.getObject(*c->rt).getFunction(*c->rt));
    } catch (...) {
        c->pristine_to_number.reset();
    }
    try {
        auto checker = c->rt->global()
            .getPropertyAsFunction(*c->rt, "Function")
            .callAsConstructor(*c->rt, "v", "c", "return v instanceof c;")
            .asObject(*c->rt)
            .asFunction(*c->rt);
        c->pristine_instanceof_checker = std::make_unique<jsi::Function>(std::move(checker));
    } catch (...) {
        c->pristine_instanceof_checker.reset();
    }
    return c;
}
extern "C" void hermes_uninstall_module_loader(JsbayHermesContext *ctx);

extern "C" void hermes_context_free(JsbayHermesContext *ctx) {
    if (!ctx) return;
    ctx->rejection_fn = nullptr;
    ctx->rejection_ud = nullptr;
    ctx->error_observer_fn = nullptr;
    ctx->error_observer_ud = nullptr;
    ctx->observer_reported.clear();
    ctx->observer_reported_order.clear();
    ctx->observer_reported_weak.clear();
    ctx->observer_reported_weak_sweep.clear();
    ctx->observer_reported_weak_sweep_at = 0;
    ctx->legacy_rejection_delivery.clear();
    ctx->legacy_rejection_delivery_sweep.clear();
    ctx->legacy_rejection_delivery_sweep_at = 0;
    ++ctx->rejection_registration_generation;
    ++ctx->error_observer_registration_generation;
    ctx->pending_rejections.clear();
    ctx->tracker_pending_unhandled.clear();
    ctx->tracker_pending_unhandled_ids.clear();
    ctx->tracker_pending_handled.clear();
    ctx->tracker_formatting_id = JsbayHermesContextOpaque::kTrackerFormattingIdle;
    ctx->tracker_formatting_handled = false;
    ctx->pending_throw.clear();
    ctx->pending_throw_set = false;
    ctx->pending_throw_undefined = false;
    ctx->pending_throw_literal = nullptr;
    ctx->pending_throw_value.reset();
    // Drop ESM cache (jsi::Object) before tearing down the Runtime / protect table.
    hermes_uninstall_module_loader(ctx);
    // Release owned HostFnState user_data (e.g. MethodBox → hermes_free_value) while protect map lives.
    {
        std::vector<std::function<void()>> invalidate;
        {
            std::lock_guard<std::mutex> lock(ctx->host_fn_mu);
            invalidate.swap(ctx->host_fn_invalidate);
        }
        for (auto &fn : invalidate) {
            if (fn) fn();
        }
    }
    {
        std::lock_guard<std::mutex> lock(ctx->protect_mu);
        ctx->protect.clear();
    }
    std::vector<JsbayHermesContextOpaque::PendingFinal *> leftover;
    {
        std::lock_guard<std::mutex> lock(ctx->finals_mu);
        leftover.swap(ctx->pending_finals);
    }
    for (auto *pf : leftover) {
        if (!pf) continue;
        if (!pf->fired) {
            pf->fired = true;
            if (pf->fire) pf->fire(pf->data);
        }
        delete pf;
    }
    {
        std::lock_guard<std::mutex> lock(ctx->promise_mu);
        for (auto &kv : ctx->promise_state) {
            if (kv.second.second) release(ctx, kv.second.second);
        }
        ctx->promise_state.clear();
    }
    delete ctx;
}
extern "C" void hermes_context_set_opaque(JsbayHermesContext *ctx, void *opaque) {
    if (ctx) ctx->opaque = opaque;
}
extern "C" void *hermes_context_get_opaque(JsbayHermesContext *ctx) {
    return ctx ? ctx->opaque : nullptr;
}

extern "C" void hermes_context_set_inspector(JsbayHermesContext *ctx, JsbayHermesInspector *inspector) {
    if (ctx) ctx->inspector = inspector;
}

extern "C" JsbayHermesInspector *hermes_context_get_inspector(JsbayHermesContext *ctx) {
    return ctx ? ctx->inspector : nullptr;
}
// Kept private to the CDP bridge translation unit; callers must use the Inspector handle.
extern "C" FbHermesRuntime *hermes_context_runtime_for_inspector(JsbayHermesContext *ctx) {
    return ctx ? ctx->rt : nullptr;
}


static std::string formatJSError(const jsi::JSError &e) {
    // Message alone omits sourceURL; stack is "Error: msg\n    at ... (file:line:col)".
    const std::string &stack = e.getStack();
    if (!stack.empty()) return stack;
    return e.getMessage();
}

static HermesEvalResult hermes_eval_impl(JsbayHermesContext *c, const char *src, size_t src_len,
                                         const char *filename, size_t filename_len,
                                         bool stringify_result) {
    HermesEvalResult out{};
    if (!c || !c->rt) {
        hermesEvalSetErr(out, "no context");
        return out;
    }
    try {
        std::string code(src ? src : "", src_len);
        std::string url(filename ? filename : "", filename_len);
        if (url.empty()) url = "<eval>";
        hermes_inspector_source_begin(c, code.data(), code.size());
        jsi::Value result = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>(std::move(code)), url);
        hermes_inspector_source_end(c);
        if (!stringify_result || result.isUndefined() || result.isNull()) {
            // Match Escargot/jsbay: nullish completion yields null result, no err.
            return out;
        }
        hermesEvalSetResult(out, valueToDisplayString(*c->rt, result));
    } catch (const jsi::JSError &e) {
        hermes_inspector_source_end(c);
        hermesEvalSetErr(out, formatJSError(e));
    } catch (const std::exception &e) {
        hermes_inspector_source_end(c);
        hermesEvalSetErr(out, e.what());
    } catch (...) {
        hermes_inspector_source_end(c);
        hermesEvalSetErr(out, "unknown JS error");
    }
    return out;
}
extern "C" HermesEvalResult hermes_eval(JsbayHermesContext *c, const char *src, size_t src_len,
                                        const char *filename, size_t filename_len) {
    return hermes_eval_impl(c, src, src_len, filename, filename_len, true);
}
extern "C" HermesEvalResult hermes_eval_discarding_result(JsbayHermesContext *c, const char *src,
                                                          size_t src_len, const char *filename,
                                                          size_t filename_len) {
    return hermes_eval_impl(c, src, src_len, filename, filename_len, false);
}
extern "C" void hermes_eval_result_free(HermesEvalResult r) {
    std::free(r.result);
    std::free(r.err);
}

extern "C" HermesValue hermes_undefined(void) { return nullptr; }
extern "C" HermesValue hermes_null(void) {
    static jsi::Value kNull = jsi::Value::null();
    return &kNull;
}
extern "C" HermesValue hermes_new_bool(JsbayHermesContext *c, bool v) {
    if (!c) return nullptr;
    // Allocation failure must return null across the C boundary so Zig maps it to out-of-memory.
    try { return retainMove(c, jsi::Value(v)); } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_int32(JsbayHermesContext *c, int32_t v) {
    if (!c) return nullptr;
    try { return retainMove(c, jsi::Value((double)v)); } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_float64(JsbayHermesContext *c, double v) {
    if (!c) return nullptr;
    try { return retainMove(c, jsi::Value(v)); } catch (...) { return nullptr; }
}

extern "C" HermesValue hermes_new_string(JsbayHermesContext *c, const char *utf8, size_t len) {
    if (!c || !c->rt) return nullptr;
    try {
        return retainMove(c, jsi::Value(jsi::String::createFromUtf8(
            *c->rt, reinterpret_cast<const uint8_t *>(utf8 ? utf8 : ""), len)));
    } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_string_utf16(JsbayHermesContext *c, const uint16_t *utf16, size_t len) {
    if (!c || !c->rt || (len != 0 && !utf16)) return nullptr;
    try {
        std::u16string text;
        text.resize(len);
        for (size_t i = 0; i < len; ++i) text[i] = static_cast<char16_t>(utf16[i]);
        return retainMove(c, jsi::Value(jsi::String::createFromUtf16(*c->rt, text.data(), text.size())));
    } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_object(JsbayHermesContext *c) {
    if (!c || !c->rt) return nullptr;
    try { return retainMove(c, jsi::Value(jsi::Object(*c->rt))); }
    catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_array(JsbayHermesContext *c, uint32_t len) {
    if (!c || !c->rt) return nullptr;
    try {
        // jsi::Array preallocates `len` elements, which fails for lengths above Hermes' storage capacity. Create an empty array and set length so large sparse lengths (up to 2^32-1) still work.
        if (len > 0x7fffffffu) {
            auto arr = jsi::Array(*c->rt, 0);
            arr.setProperty(*c->rt, "length", (double)len);
            return retainMove(c, jsi::Value(std::move(arr)));
        }
        return retainMove(c, jsi::Value(jsi::Array(*c->rt, len)));
    }
    catch (...) { return nullptr; }
}

extern "C" HermesValue hermes_dup(JsbayHermesContext *c, HermesValue v) {
    if (!v) return nullptr;
    if (!c) return v;
    std::lock_guard<std::mutex> lock(c->protect_mu);
    auto it = c->protect.find(asVal(v));
    if (it != c->protect.end()) {
        it->second.first += 1;
        return v;
    }
    return v;
}
extern "C" void hermes_free_value(JsbayHermesContext *c, HermesValue v) { release(c, asVal(v)); }

struct HermesRootIdentity {
    enum class Kind { Weak, Strong };
    Kind kind;
    std::unique_ptr<jsi::WeakObject> weak;
    std::unique_ptr<jsi::Value> strong;
};

extern "C" HermesRootIdentity *hermes_root_identity_create(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v) return nullptr;
    try {
        auto *id = new HermesRootIdentity();
        jsi::Value &src = *asVal(v);
        if (src.isObject()) {
            id->kind = HermesRootIdentity::Kind::Weak;
            id->weak = std::make_unique<jsi::WeakObject>(*c->rt, src.getObject(*c->rt));
        } else {
            // Primitives are not GC targets for Rooted; keep a durable copy outside the protect map.
            id->kind = HermesRootIdentity::Kind::Strong;
            id->strong = std::make_unique<jsi::Value>(*c->rt, src);
        }
        return id;
    } catch (...) {
        return nullptr;
    }
}

extern "C" HermesValue hermes_root_protect(JsbayHermesContext *c, HermesRootIdentity *id) {
    if (!c || !c->rt || !id) return nullptr;
    try {
        if (id->kind == HermesRootIdentity::Kind::Weak) {
            if (!id->weak) return nullptr;
            jsi::Value locked = id->weak->lock(*c->rt);
            // WeakObject::lock returns undefined when the target has been collected.
            if (locked.isUndefined()) return nullptr;
            return retainMove(c, std::move(locked));
        }
        if (!id->strong) return nullptr;
        return retainMove(c, jsi::Value(*c->rt, *id->strong));
    } catch (...) {
        return nullptr;
    }
}

extern "C" void hermes_root_identity_free(JsbayHermesContext *c, HermesRootIdentity *id) {
    (void)c;
    delete id;
}


extern "C" bool hermes_is_undefined(HermesValue v) { return !v || asVal(v)->isUndefined(); }
extern "C" bool hermes_is_null(HermesValue v) { return v && asVal(v)->isNull(); }
extern "C" bool hermes_is_bool(HermesValue v) { return v && asVal(v)->isBool(); }
extern "C" bool hermes_is_number(HermesValue v) { return v && asVal(v)->isNumber(); }
extern "C" bool hermes_is_string(HermesValue v) { return v && asVal(v)->isString(); }
extern "C" bool hermes_is_symbol(HermesValue v) { return v && asVal(v)->isSymbol(); }
extern "C" bool hermes_is_object(HermesValue v) { return v && asVal(v)->isObject(); }
extern "C" bool hermes_is_array(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try { return asVal(v)->getObject(*c->rt).isArray(*c->rt); }
    catch (...) { return false; }
}
extern "C" bool hermes_is_function(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try { return asVal(v)->getObject(*c->rt).isFunction(*c->rt); }
    catch (...) { return false; }
}

// ES IsConstructor without reading candidate.prototype (Hermes Construct / GetPrototypeFromConstructor always does; Proxy get traps must not run).
static bool hermesIsConstructor(jsi::Runtime &rt, const jsi::Value &v) {
    if (!v.isObject() || !v.getObject(rt).isFunction(rt)) return false;
    auto fn = v.getObject(rt);
    try {
        // Reflect.construct(dummy, [], newTarget) checks IsConstructor(newTarget) then reads newTarget.prototype; wrap the candidate and satisfy prototype via getOwnPropertyDescriptor (skips Proxy get traps; keeps class non-configurable prototype invariants).
        static const char *kHelper =
            "(function(f){try{Reflect.construct(function(){},[],new Proxy(f,{get:function(t,p,r){"
            "if(p!=='prototype')return Reflect.get(t,p,r);"
            "var d=Object.getOwnPropertyDescriptor(t,'prototype');"
            "return d&&'value'in d?d.value:null;}}));return true;}"
            "catch(e){return false;}})";
        auto helper = rt.global()
                          .getPropertyAsFunction(rt, "eval")
                          .call(rt, kHelper)
                          .asObject(rt)
                          .asFunction(rt);
        auto out = helper.call(rt, fn);
        return out.isBool() && out.getBool();
    } catch (...) {
        return false;
    }
}

extern "C" bool hermes_is_constructor(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        return hermesIsConstructor(*c->rt, *asVal(v));
    } catch (...) {
        return false;
    }
}

// ECMAScript ToBoolean. Objects/symbols are always true; 0/NaN/-0, "", 0n, null, undefined are false.
extern "C" bool hermes_to_bool(JsbayHermesContext *c, HermesValue v) {
    if (!v) return false;
    jsi::Value &val = *asVal(v);
    if (val.isUndefined() || val.isNull()) return false;
    if (val.isBool()) return val.getBool();
    if (val.isNumber()) {
        double d = val.getNumber();
        return d != 0.0 && !std::isnan(d);
    }
    if (val.isSymbol() || val.isObject()) return true;
    // String / BigInt need the runtime.
    if (!c || !c->rt) return false;
    try {
        if (val.isString()) return !val.getString(*c->rt).utf8(*c->rt).empty();
        if (val.isBigInt()) {
            auto zero = jsi::BigInt::fromInt64(*c->rt, 0);
            auto bi = val.getBigInt(*c->rt);
            return !jsi::BigInt::strictEquals(*c->rt, bi, zero);
        }
        return true;
    } catch (...) {
        return false;
    }
}
// ECMAScript ToInt32 without float→int32 UB for out-of-range finite numbers.
static int32_t hermesToInt32Number(double d) {
    if (std::isnan(d) || std::isinf(d) || d == 0.0) return 0;
    double truncated = std::trunc(d);
    constexpr double kTwo32 = 4294967296.0;
    double mod = std::fmod(truncated, kTwo32);
    if (mod < 0.0) mod += kTwo32;
    if (mod >= 2147483648.0) return static_cast<int32_t>(mod - kTwo32);
    return static_cast<int32_t>(mod);
}

// ECMAScript ToNumber into *out. On failure sets pending throw and returns false. Do not call the Number constructor: Hermes Number(bigint) may coerce instead of throwing, and objects whose ToPrimitive is a BigInt must also TypeError like QuickJS/JSC.
static bool hermesToNumber(JsbayHermesContext *c, HermesValue v, double *out) {
    if (!out) return false;
    if (!v) {
        *out = std::numeric_limits<double>::quiet_NaN(); // ToNumber(undefined)
        return true;
    }
    jsi::Value &val = *asVal(v);
    if (val.isNumber()) {
        *out = val.getNumber();
        return true;
    }
    if (val.isBool()) {
        *out = val.getBool() ? 1.0 : 0.0;
        return true;
    }
    if (val.isNull()) {
        *out = 0.0;
        return true;
    }
    if (val.isUndefined()) {
        *out = std::numeric_limits<double>::quiet_NaN();
        return true;
    }
    if (!c || !c->rt) return false;
    // Remaining types (string / bigint / symbol / object): unary `+` is ToNumber, so BigInt and ToPrimitive→BigInt throw TypeError like QuickJS/JSC (unlike Hermes Number(bigint)). Pass the value as an argument to a captured converter — do not communicate through a script-visible global slot that can be shadowed, non-writable, or an accessor.
    if (!c->pristine_to_number) {
        try {
            jsi::Value to_number_fn = c->rt->evaluateJavaScript(
                std::make_shared<jsi::StringBuffer>("(function(x){return +x;})"), "<jsbay-tonumber-fn>");
            c->pristine_to_number = std::make_unique<jsi::Function>(
                to_number_fn.getObject(*c->rt).getFunction(*c->rt));
        } catch (...) {
            return false;
        }
    }
    try {
        jsi::Value n = c->pristine_to_number->call(*c->rt, val);
        if (!n.isNumber()) return false;
        *out = n.getNumber();
        return true;
    } catch (const jsi::JSError &e) {
        c->pending_throw.clear();
        c->pending_throw_set = false;
        c->pending_throw_undefined = false;
        c->pending_throw_literal = nullptr;
        try {
            c->pending_throw_value = std::make_unique<jsi::Value>(*c->rt, e.value());
        } catch (...) {
            c->pending_throw_value.reset();
            setPendingThrowMessage(c, e.getMessage().c_str());
        }
        return false;
    } catch (const std::exception &e) {
        setPendingThrowMessage(c, e.what());
        return false;
    } catch (...) {
        setPendingThrowMessage(c, "TypeError");
        return false;
    }
}

extern "C" bool hermes_to_int32(JsbayHermesContext *c, HermesValue v, int32_t *out) {
    if (!out) return false;
    double d = 0;
    if (!hermesToNumber(c, v, &d)) return false;
    *out = hermesToInt32Number(d);
    return true;
}
extern "C" bool hermes_to_float64(JsbayHermesContext *c, HermesValue v, double *out) {
    return hermesToNumber(c, v, out);
}

extern "C" char *hermes_value_to_utf8(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v) return dupCString("undefined");
    try { return dupCString(valueToJsString(*c->rt, *asVal(v))); }
    catch (...) { return nullptr; }
}
/* Length-aware UTF-8 (preserves embedded NUL). Caller frees; *out_len excludes terminator. */
extern "C" char *hermes_value_to_utf8_n(JsbayHermesContext *c, HermesValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || !v) return nullptr;
    try {
        std::string s;
        if (asVal(v)->isString()) {
            s = asVal(v)->getString(*c->rt).utf8(*c->rt);
        } else {
            s = valueToJsString(*c->rt, *asVal(v));
        }
        char *out = static_cast<char *>(std::malloc(s.size() + 1));
        if (!out) return nullptr;
        if (!s.empty()) std::memcpy(out, s.data(), s.size());
        out[s.size()] = 0;
        if (out_len) *out_len = s.size();
        return out;
    } catch (...) { return nullptr; }
}
extern "C" uint16_t *hermes_value_to_utf16_n(JsbayHermesContext *c, HermesValue v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || !v || !asVal(v)->isString()) return nullptr;
    try {
        const std::u16string text = asVal(v)->getString(*c->rt).utf16(*c->rt);
        if (text.size() > SIZE_MAX / sizeof(uint16_t)) return nullptr;
        const size_t bytes = text.size() * sizeof(uint16_t);
        auto *out = static_cast<uint16_t *>(std::malloc(bytes == 0 ? sizeof(uint16_t) : bytes));
        if (!out) return nullptr;
        if (bytes != 0) std::memcpy(out, text.data(), bytes);
        if (out_len) *out_len = text.size();
        return out;
    } catch (...) { return nullptr; }
}
extern "C" char *hermes_json_stringify(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !c->pristine_json_stringify) return nullptr;
    try {
        jsi::Value jsoned = c->pristine_json_stringify->call(*c->rt, *asVal(v));
        if (!jsoned.isString()) return nullptr;
        return dupCString(jsoned.getString(*c->rt).utf8(*c->rt));
    } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_json_parse(JsbayHermesContext *c, const char *utf8, size_t len) {
    if (!c || !c->rt || !c->pristine_json_parse) return nullptr;
    try {
        auto s = jsi::String::createFromUtf8(
            *c->rt, reinterpret_cast<const uint8_t *>(utf8 ? utf8 : ""), len);
        return retainMove(c, c->pristine_json_parse->call(*c->rt, s));
    } catch (...) { return nullptr; }
}

extern "C" HermesValue hermes_get_global(JsbayHermesContext *c) {
    if (!c || !c->rt) return nullptr;
    try { return retainMove(c, jsi::Value(c->rt->global())); }
    catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_get_property(JsbayHermesContext *c, HermesValue obj, const char *key) {
    // GetV: null/undefined fail; other primitives ToObject then get. Non-result path cannot surface TypeError.
    if (!c || !c->rt || !obj || !key) return nullptr;
    try {
        if (asVal(obj)->isNull() || asVal(obj)->isUndefined()) return nullptr;
        jsi::Object target = asVal(obj)->isObject()
            ? asVal(obj)->getObject(*c->rt)
            : (c->pristine_object
                   ? c->pristine_object->call(*c->rt, *asVal(obj)).asObject(*c->rt)
                   : c->rt->global().getPropertyAsFunction(*c->rt, "Object").call(*c->rt, *asVal(obj)).asObject(*c->rt));
        return retainMove(c, target.getProperty(*c->rt, key));
    } catch (...) { return nullptr; }
}
extern "C" bool hermes_set_property(JsbayHermesContext *c, HermesValue obj, const char *key, HermesValue val) {
    if (!c || !c->rt || !obj || !asVal(obj)->isObject()) return false;
    try {
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        asVal(obj)->getObject(*c->rt).setProperty(*c->rt, key, v);
        return true;
    } catch (...) { return false; }
}
extern "C" bool hermes_has_property(JsbayHermesContext *c, HermesValue obj, const char *key) {
    if (!c || !c->rt || !obj || !asVal(obj)->isObject()) return false;
    try {
        return asVal(obj)->getObject(*c->rt).hasProperty(*c->rt, key);
    } catch (...) { return false; }
}

extern "C" HermesValue hermes_call(JsbayHermesContext *c, HermesValue fn, HermesValue this_val,
                                   const HermesValue *args, size_t argc, char **out_err) {
    if (out_err) *out_err = nullptr;
    if (!c || !c->rt || !fn) {
        if (out_err) *out_err = dupCString("bad call");
        return nullptr;
    }
    try {
        if (!asVal(fn)->isObject() || !asVal(fn)->getObject(*c->rt).isFunction(*c->rt)) {
            if (out_err) *out_err = dupCString("not a function");
            return nullptr;
        }
        auto f = asVal(fn)->getObject(*c->rt).asFunction(*c->rt);
        std::vector<jsi::Value> argv;
        argv.reserve(argc);
        for (size_t i = 0; i < argc; ++i) {
            if (args && args[i]) argv.emplace_back(jsi::Value(*c->rt, *asVal(args[i])));
            else argv.emplace_back(jsi::Value::undefined());
        }
        // Preserve null/undefined/primitive this (strict-mode semantics via Runtime::call).
        jsi::Value thisArg = (this_val && asVal(this_val))
            ? jsi::Value(*c->rt, *asVal(this_val))
            : jsi::Value::undefined();
        jsi::Value result = c->rt->call(f, thisArg, (const jsi::Value *)argv.data(), argc);
        return retainMove(c, std::move(result));
    } catch (const jsi::JSError &e) {
        if (out_err) *out_err = dupCString(e.getMessage());
        return nullptr;
    } catch (const std::exception &e) {
        if (out_err) *out_err = dupCString(e.what());
        return nullptr;
    } catch (...) {
        if (out_err) *out_err = dupCString("call failed");
        return nullptr;
    }
}

// Function pointer (registered from Zig) so Hermes microtask drains honor stop/interrupt/budget between batches. The bridge is a shared library, so a Zig `export` would be an unresolved .so symbol at rebuild time.
static HermesShouldStopPendingJobDrainFn g_should_stop_pending_job_drain = nullptr;

extern "C" void hermes_set_should_stop_pending_job_drain(HermesShouldStopPendingJobDrainFn fn) {
    g_should_stop_pending_job_drain = fn;
}

static int32_t hermesInstanceIdFromOpaque(JsbayHermesContext *c) {
    if (!c || !c->opaque) return 0;
    return static_cast<int32_t>(reinterpret_cast<uintptr_t>(c->opaque) & 0xffffffffu);
}

static bool shouldStopPendingJobDrain(JsbayHermesContext *c) {
    if (!g_should_stop_pending_job_drain) return false;
    const int32_t id = hermesInstanceIdFromOpaque(c);
    if (id == 0) return false;
    return g_should_stop_pending_job_drain(id);
}

// Drain microtasks in bounded batches with a stop/deadline check between them so self-replenishing Promise chains cannot pin the engine thread past the effective execution limit.
static bool drainMicrotasksChecked(JsbayHermesContext *c) {
    if (!c || !c->rt) return false;
    // Batch size 1 mirrors Escargot's per-job stop check; Hermes drainMicrotasks honors maxMicrotasksHint.
    constexpr int kBatch = 1;
    try {
        while (true) {
            if (shouldStopPendingJobDrain(c)) return false;
            if (c->rt->drainMicrotasks(kBatch)) return true;
        }
    } catch (...) {
        return false;
    }
}

extern "C" void hermes_process_pending_jobs(JsbayHermesContext *c) {
    if (!c || !c->rt) return;
    if (drainMicrotasksChecked(c)) hermes_flush_pending_rejections(c);
}

// ---- Extended capability APIs (native Hermes/JSI; not a JSC shim) ----

struct VectorBuffer : public jsi::MutableBuffer {
    std::vector<uint8_t> data_;
    explicit VectorBuffer(std::vector<uint8_t> &&d) : data_(std::move(d)) {}
    VectorBuffer(const uint8_t *p, size_t n) : data_(n) {
        if (p && n) std::memcpy(data_.data(), p, n);
    }
    size_t size() const override { return data_.size(); }
    uint8_t *data() override { return data_.data(); }
};

struct ExternalBuffer : public jsi::MutableBuffer {
    uint8_t *ptr_;
    size_t len_;
    HermesBufferDeleter deleter_;
    void *user_data_;
    ExternalBuffer(uint8_t *p, size_t n, HermesBufferDeleter d, void *u)
        : ptr_(p), len_(n), deleter_(d), user_data_(u) {}
    ~ExternalBuffer() override {
        if (deleter_) deleter_(user_data_);
    }
    size_t size() const override { return len_; }
    uint8_t *data() override { return ptr_; }
};

struct HostFnState : jsi::NativeState {
    JsbayHermesContextOpaque *ctx = nullptr;
    HermesNativeFn fn = nullptr;
    void *user_data = nullptr;
    HermesNativeDataFree user_data_free = nullptr;
    HostFnState(JsbayHermesContextOpaque *c, HermesNativeFn f, void *ud, HermesNativeDataFree free_ud)
        : ctx(c), fn(f), user_data(ud), user_data_free(free_ud) {}
    // Call while the Hermes context is still alive; later destructor becomes a no-op.
    void releaseOwned() {
        HermesNativeDataFree free_ud = user_data_free;
        void *ud = user_data;
        JsbayHermesContextOpaque *c = ctx;
        user_data_free = nullptr;
        user_data = nullptr;
        ctx = nullptr;
        fn = nullptr;
        if (free_ud && ud) free_ud(c, ud);
    }
    ~HostFnState() override { releaseOwned(); }
};

static bool instanceOfGlobal(FbHermesRuntime &rt, const jsi::Value &v, const char *ctorName) {
    if (!v.isObject()) return false;
    try {
        auto Object = rt.global().getPropertyAsObject(rt, "Object");
        auto proto = Object.getPropertyAsObject(rt, "prototype");
        auto toString = proto.getPropertyAsFunction(rt, "toString");
        auto s = toString.callWithThis(rt, v.getObject(rt));
        if (!s.isString()) return false;
        std::string tag = s.getString(rt).utf8(rt);
        std::string expect = std::string("[object ") + ctorName + "]";
        return tag == expect;
    } catch (...) {
        return false;
    }
}

extern "C" HermesValueResult hermes_eval_value(JsbayHermesContext *c, const char *src, size_t src_len,
                                               const char *filename, size_t filename_len) {
    HermesValueResult out{nullptr, nullptr};
    if (!c || !c->rt) {
        out.err = dupCString("no context");
        return out;
    }
    try {
        std::string code(src ? src : "", src_len);
        std::string url(filename ? filename : "", filename_len);
        if (url.empty()) url = "<eval>";
        hermes_inspector_source_begin(c, code.data(), code.size());
        jsi::Value result = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>(std::move(code)), url);
        hermes_inspector_source_end(c);
        out.value = retainMove(c, std::move(result));
    } catch (const jsi::JSError &e) {
        hermes_inspector_source_end(c);
        try {
            out.value = retainMove(c, jsi::Value(*c->rt, e.value()));
        } catch (...) {
            out.value = nullptr;
        }
        out.err = dupCString(formatJSError(e));
    } catch (const std::exception &e) {
        hermes_inspector_source_end(c);
        out.err = dupCString(e.what());
    } catch (...) {
        hermes_inspector_source_end(c);
        out.err = dupCString("unknown JS error");
    }
    return out;
}
extern "C" void hermes_value_result_free_err(HermesValueResult r) {
    std::free(r.err);
}

extern "C" HermesValue hermes_get_index(JsbayHermesContext *c, HermesValue obj, uint32_t index) {
    if (!c || !c->rt || !obj || !asVal(obj)->isObject()) return nullptr;
    try {
        auto o = asVal(obj)->getObject(*c->rt);
        if (o.isArray(*c->rt)) {
            auto arr = o.getArray(*c->rt);
            // In-range (including holes): array exotic [[Get]] via getValueAtIndex. Out-of-range is not proof of absence — inherited numeric props and own "4294967295" need ordinary indexed lookup.
            if (index < arr.size(*c->rt)) {
                return retainMove(c, arr.getValueAtIndex(*c->rt, index));
            }
        }
        return retainMove(c, o.getProperty(*c->rt, std::to_string(index).c_str()));
    } catch (...) {
        // Throwing getter / failed indexed read → C null (failure), not JS undefined (hole).
        return nullptr;
    }
}
extern "C" uint32_t hermes_get_length(JsbayHermesContext *c, HermesValue obj) {
    if (!c || !c->rt || !obj) return 0;
    try {
        if (asVal(obj)->isString()) {
            return (uint32_t)asVal(obj)->getString(*c->rt).length(*c->rt);
        }
        if (!asVal(obj)->isObject()) return 0;
        auto len = asVal(obj)->getObject(*c->rt).getProperty(*c->rt, "length");
        if (!len.isNumber()) return 0;
        double d = len.getNumber();
        if (!std::isfinite(d) || d < 0) d = 0;
        if (d > 0xffffffffu) d = 0xffffffffu;
        return (uint32_t)d;
    } catch (...) { return 0; }
}

extern "C" bool hermes_set_index(JsbayHermesContext *c, HermesValue obj, uint32_t index, HermesValue val) {
    if (!c || !c->rt || !obj || !asVal(obj)->isObject()) return false;
    try {
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        auto o = asVal(obj)->getObject(*c->rt);
        if (o.isArray(*c->rt)) {
            o.getArray(*c->rt).setValueAtIndex(*c->rt, index, v);
            return true;
        }
        o.setProperty(*c->rt, std::to_string(index).c_str(), v);
        return true;
    } catch (...) { return false; }
}

extern "C" bool hermes_set_length(JsbayHermesContext *c, HermesValue obj, uint32_t length) {
    if (!c || !c->rt || !obj || !asVal(obj)->isObject()) return false;
    try {
        asVal(obj)->getObject(*c->rt).setProperty(*c->rt, "length", (double)length);
        return true;
    } catch (...) { return false; }
}


// Build a data-property descriptor with a null prototype so Object.prototype accessors cannot intercept field writes or later reads by defineProperty.
static jsi::Object makeNullProtoDataDesc(jsi::Runtime &rt, jsi::Function &object_create, jsi::Value value, bool writable, bool enumerable, bool configurable) {
    jsi::Object desc = object_create.call(rt, jsi::Value::null()).asObject(rt);
    desc.setProperty(rt, "value", std::move(value));
    desc.setProperty(rt, "writable", writable);
    desc.setProperty(rt, "enumerable", enumerable);
    desc.setProperty(rt, "configurable", configurable);
    return desc;
}

extern "C" bool hermes_define_data_property(JsbayHermesContext *c, HermesValue obj, const char *key,
                                           HermesValue val, bool writable) {
    if (!c || !c->rt || !obj || !key || !asVal(obj)->isObject()) return false;
    try {
        auto &rt = *c->rt;
        if (!c->pristine_object_define_property || !c->pristine_object_create) return false;
        jsi::Object desc = makeNullProtoDataDesc(rt, *c->pristine_object_create, val ? jsi::Value(rt, *asVal(val)) : jsi::Value::undefined(), writable, true, true);
        c->pristine_object_define_property->call(rt, *asVal(obj), key, desc);
        return true;
    } catch (...) { return false; }
}

extern "C" bool hermes_strict_equal(JsbayHermesContext *c, HermesValue a, HermesValue b) {
    if (!c || !c->rt) return a == b;
    try {
        jsi::Value left = a ? jsi::Value(*c->rt, *asVal(a)) : jsi::Value::undefined();
        jsi::Value right = b ? jsi::Value(*c->rt, *asVal(b)) : jsi::Value::undefined();
        return jsi::Value::strictEquals(*c->rt, left, right);
    } catch (...) { return false; }
}

extern "C" HermesValue hermes_new_symbol(JsbayHermesContext *c, const char *desc, size_t desc_len) {
    if (!c || !c->rt) return nullptr;
    try {
        auto &rt = *c->rt;
        auto Sym = rt.global().getPropertyAsFunction(rt, "Symbol");
        // newSymbol always creates Symbol(desc), including Symbol("") when desc_len is 0; never omit the argument (Symbol() would leave .description undefined).
        auto s = jsi::String::createFromUtf8(rt, reinterpret_cast<const uint8_t *>(desc ? desc : ""), desc ? desc_len : 0);
        return retainMove(c, Sym.call(rt, s));
    } catch (...) { return nullptr; }
}

extern "C" HermesValue hermes_symbol_for(JsbayHermesContext *c, const char *key, size_t key_len) {
    if (!c || !c->rt) return nullptr;
    try {
        auto &rt = *c->rt;
        auto Sym = rt.global().getPropertyAsObject(rt, "Symbol");
        auto forFn = Sym.getPropertyAsFunction(rt, "for");
        auto s = jsi::String::createFromUtf8(rt, reinterpret_cast<const uint8_t *>(key ? key : ""), key_len);
        return retainMove(c, forFn.call(rt, s));
    } catch (...) { return nullptr; }
}

// Pristine Date.prototype.getTime validates [[DateValue]] without Object.prototype.toString / toStringTag.
static bool hermesBrandIsDate(JsbayHermesContext *c, const jsi::Object &o) {
    if (!c || !c->rt || !c->pristine_date_gettime) return false;
    try {
        auto r = c->pristine_date_gettime->callWithThis(*c->rt, o);
        return r.isNumber();
    } catch (...) {
        return false;
    }
}

extern "C" bool hermes_is_date(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        return hermesBrandIsDate(c, asVal(v)->getObject(*c->rt));
    } catch (...) {
        return false;
    }
}
extern "C" bool hermes_date_to_ms(JsbayHermesContext *c, HermesValue v, int64_t *out) {
    if (!c || !c->rt || !v || !out || !asVal(v)->isObject() || !c->pristine_date_gettime) return false;
    try {
        auto o = asVal(v)->getObject(*c->rt);
        // Use the captured pristine getTime so own getTime / toStringTag cannot spoof or block conversion.
        auto r = c->pristine_date_gettime->callWithThis(*c->rt, o);
        if (!r.isNumber()) return false;
        double d = r.getNumber();
        if (!std::isfinite(d)) return false;
        // Reject values outside signed 64-bit before converting (float-cast-overflow UB).
        constexpr double kInt64MinAsDouble = -9223372036854775808.0; // -2^63 exact
        constexpr double kInt64MaxExclusive = 9223372036854775808.0; // 2^63 exact
        if (!(d >= kInt64MinAsDouble && d < kInt64MaxExclusive)) return false;
        *out = static_cast<int64_t>(d);
        return true;
    } catch (...) { return false; }
}
extern "C" HermesValue hermes_new_date(JsbayHermesContext *c, int64_t ms) {
    if (!c || !c->rt) return nullptr;
    try {
        auto Date = c->rt->global().getPropertyAsFunction(*c->rt, "Date");
        return retainMove(c, Date.callAsConstructor(*c->rt, (double)ms));
    } catch (...) { return nullptr; }
}

extern "C" bool hermes_is_bigint(HermesValue v) {
    return v && asVal(v)->isBigInt();
}
extern "C" HermesValue hermes_new_bigint_i64(JsbayHermesContext *c, int64_t v) {
    if (!c || !c->rt) return nullptr;
    try { return retainMove(c, jsi::Value(jsi::BigInt::fromInt64(*c->rt, v))); }
    catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_bigint_u64(JsbayHermesContext *c, uint64_t v) {
    if (!c || !c->rt) return nullptr;
    try { return retainMove(c, jsi::Value(jsi::BigInt::fromUint64(*c->rt, v))); }
    catch (...) { return nullptr; }
}
extern "C" bool hermes_bigint_to_i64(HermesValue v, int64_t *out) {
    if (!v || !asVal(v)->isBigInt() || !out) return false;
    // Need runtime — not available. Use truncate via a thread-local? Fail without ctx. Stored BigInt PointerValue can be truncated only with Runtime. Return false.
    (void)v; (void)out;
    return false;
}
extern "C" bool hermes_bigint_to_u64(HermesValue v, uint64_t *out) {
    (void)v; (void)out;
    return false;
}

// BigInt conversion needs runtime — provide ctx-aware helpers used from Zig via thin wrappers
extern "C" bool hermes_bigint_to_i64_ctx(JsbayHermesContext *c, HermesValue v, int64_t *out) {
    if (!c || !c->rt || !v || !asVal(v)->isBigInt() || !out) return false;
    try {
        auto bi = asVal(v)->getBigInt(*c->rt);
        *out = (int64_t)c->rt->truncate(bi);
        return true;
    } catch (...) { return false; }
}
extern "C" bool hermes_bigint_to_u64_ctx(JsbayHermesContext *c, HermesValue v, uint64_t *out) {
    if (!c || !c->rt || !v || !asVal(v)->isBigInt() || !out) return false;
    try {
        auto bi = asVal(v)->getBigInt(*c->rt);
        *out = c->rt->truncate(bi);
        return true;
    } catch (...) { return false; }
}

// Pristine Map.prototype.size / Set.prototype.size validate [[MapData]] / [[SetData]] without Object.prototype.toString / toStringTag.
static bool hermesBrandIsMap(JsbayHermesContext *c, const jsi::Object &o) {
    if (!c || !c->rt || !c->pristine_map_size_get) return false;
    try {
        auto s = c->pristine_map_size_get->callWithThis(*c->rt, o);
        return s.isNumber();
    } catch (...) {
        return false;
    }
}
static bool hermesBrandIsSet(JsbayHermesContext *c, const jsi::Object &o) {
    if (!c || !c->rt || !c->pristine_set_size_get) return false;
    try {
        auto s = c->pristine_set_size_get->callWithThis(*c->rt, o);
        return s.isNumber();
    } catch (...) {
        return false;
    }
}

extern "C" bool hermes_is_map(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        return hermesBrandIsMap(c, asVal(v)->getObject(*c->rt));
    } catch (...) {
        return false;
    }
}
extern "C" bool hermes_is_set(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        return hermesBrandIsSet(c, asVal(v)->getObject(*c->rt));
    } catch (...) {
        return false;
    }
}
extern "C" HermesValue hermes_new_map(JsbayHermesContext *c) {
    if (!c || !c->rt) return nullptr;
    try {
        auto Map = c->rt->global().getPropertyAsFunction(*c->rt, "Map");
        return retainMove(c, Map.callAsConstructor(*c->rt));
    } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_set(JsbayHermesContext *c) {
    if (!c || !c->rt) return nullptr;
    try {
        auto Set = c->rt->global().getPropertyAsFunction(*c->rt, "Set");
        return retainMove(c, Set.callAsConstructor(*c->rt));
    } catch (...) { return nullptr; }
}
extern "C" bool hermes_map_set(JsbayHermesContext *c, HermesValue map, HermesValue key, HermesValue val) {
    if (!c || !c->rt || !map || !asVal(map)->isObject()) return false;
    try {
        auto o = asVal(map)->getObject(*c->rt);
        auto set = o.getPropertyAsFunction(*c->rt, "set");
        jsi::Value k = key ? jsi::Value(*c->rt, *asVal(key)) : jsi::Value::undefined();
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        set.callWithThis(*c->rt, o, k, v);
        return true;
    } catch (...) { return false; }
}
extern "C" bool hermes_set_add(JsbayHermesContext *c, HermesValue set, HermesValue val) {
    if (!c || !c->rt || !set || !asVal(set)->isObject()) return false;
    try {
        auto o = asVal(set)->getObject(*c->rt);
        auto add = o.getPropertyAsFunction(*c->rt, "add");
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        add.callWithThis(*c->rt, o, v);
        return true;
    } catch (...) { return false; }
}
static size_t hermesSizeFromNumber(double d) {
    if (!std::isfinite(d) || d < 0.0) return 0;
    const double max_sz = static_cast<double>(std::numeric_limits<size_t>::max());
    if (d > max_sz) return 0;
    return static_cast<size_t>(d);
}

// Read Map/Set [[Size]] via the pristine prototype accessor captured at context creation.
static size_t hermesIntrinsicCollectionSize(JsbayHermesContext *c, HermesValue coll, jsi::Function *size_get) {
    if (!c || !c->rt || !coll || !asVal(coll)->isObject() || !size_get) return 0;
    try {
        auto s = size_get->callWithThis(*c->rt, asVal(coll)->getObject(*c->rt));
        if (!s.isNumber()) return 0;
        return hermesSizeFromNumber(s.getNumber());
    } catch (...) {
        return 0;
    }
}

extern "C" size_t hermes_map_size(JsbayHermesContext *c, HermesValue map) {
    return hermesIntrinsicCollectionSize(c, map, c ? c->pristine_map_size_get.get() : nullptr);
}
extern "C" size_t hermes_set_size(JsbayHermesContext *c, HermesValue set) {
    return hermesIntrinsicCollectionSize(c, set, c ? c->pristine_set_size_get.get() : nullptr);
}

static char *stashAndEvalJson(JsbayHermesContext *c, HermesValue v, const char *slot, const char *expr) {
    if (!c || !c->rt || !v) return nullptr;
    try {
        c->rt->global().setProperty(*c->rt, slot, *asVal(v));
        jsi::Value result = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>(expr), "<bridge>");
        c->rt->global().setProperty(*c->rt, slot, jsi::Value::undefined());
        if (!result.isString()) return nullptr;
        return dupCString(result.getString(*c->rt).utf8(*c->rt));
    } catch (...) {
        try { c->rt->global().setProperty(*c->rt, slot, jsi::Value::undefined()); } catch (...) {}
        return nullptr;
    }
}

extern "C" char *hermes_map_to_json(JsbayHermesContext *c, HermesValue map) {
    return stashAndEvalJson(c, map, "__jsbay_tmp_map",
                            "JSON.stringify(Array.from(__jsbay_tmp_map.entries()))");
}
extern "C" char *hermes_set_to_json(JsbayHermesContext *c, HermesValue set) {
    return stashAndEvalJson(c, set, "__jsbay_tmp_set",
                            "JSON.stringify(Array.from(__jsbay_tmp_set.values()))");
}
extern "C" HermesValue hermes_new_map_from_json(JsbayHermesContext *c, const char *json, size_t len) {
    if (!c || !c->rt || !json) return nullptr;
    try {
        auto parsed = hermes_json_parse(c, json, len);
        if (!parsed) return nullptr;
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_arr", *asVal(parsed));
        hermes_free_value(c, parsed);
        jsi::Value result = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>("new Map(__jsbay_tmp_arr)"), "<bridge>");
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_arr", jsi::Value::undefined());
        return retainMove(c, std::move(result));
    } catch (...) {
        try { c->rt->global().setProperty(*c->rt, "__jsbay_tmp_arr", jsi::Value::undefined()); } catch (...) {}
        return nullptr;
    }
}
extern "C" HermesValue hermes_new_set_from_json(JsbayHermesContext *c, const char *json, size_t len) {
    if (!c || !c->rt || !json) return nullptr;
    try {
        auto parsed = hermes_json_parse(c, json, len);
        if (!parsed) return nullptr;
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_arr", *asVal(parsed));
        hermes_free_value(c, parsed);
        jsi::Value result = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>("new Set(__jsbay_tmp_arr)"), "<bridge>");
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_arr", jsi::Value::undefined());
        return retainMove(c, std::move(result));
    } catch (...) {
        try { c->rt->global().setProperty(*c->rt, "__jsbay_tmp_arr", jsi::Value::undefined()); } catch (...) {}
        return nullptr;
    }
}

extern "C" bool hermes_map_foreach(JsbayHermesContext *c, HermesValue map, void *cb_ctx, HermesMapForEachFn cb) {
    if (!c || !c->rt || !map || !cb) return false;
    if (!hermes_is_map(c, map)) return false;
    try {
        // Snapshot entries without installing a HostFunction (overridden forEach can retain the callback past this frame).
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_map", *asVal(map));
        jsi::Value arr_v = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>("Array.from(__jsbay_tmp_map.entries())"), "<bridge>");
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_map", jsi::Value::undefined());
        if (!arr_v.isObject() || !arr_v.getObject(*c->rt).isArray(*c->rt)) return false;
        HermesValue arr = retainMove(c, std::move(arr_v));
        uint32_t n = hermes_get_length(c, arr);
        for (uint32_t i = 0; i < n; i++) {
            auto pair = hermes_get_index(c, arr, i);
            if (!pair) {
                hermes_free_value(c, arr);
                return false;
            }
            auto key = hermes_get_index(c, pair, 0);
            auto val = hermes_get_index(c, pair, 1);
            hermes_free_value(c, pair);
            bool cont = cb(c, cb_ctx, key, val);
            if (key) hermes_free_value(c, key);
            if (val) hermes_free_value(c, val);
            if (!cont) {
                hermes_free_value(c, arr);
                return true; // early stop
            }
        }
        hermes_free_value(c, arr);
        return true;
    } catch (...) {
        try { c->rt->global().setProperty(*c->rt, "__jsbay_tmp_map", jsi::Value::undefined()); } catch (...) {}
        return false;
    }
}
extern "C" bool hermes_set_foreach(JsbayHermesContext *c, HermesValue set, void *cb_ctx, HermesSetForEachFn cb) {
    if (!c || !c->rt || !set || !cb) return false;
    if (!hermes_is_set(c, set)) return false;
    try {
        // Same as map: iterate a snapshot so no HostFunction is exposed to user-overridable forEach.
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_set", *asVal(set));
        jsi::Value arr_v = c->rt->evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>("Array.from(__jsbay_tmp_set.values())"), "<bridge>");
        c->rt->global().setProperty(*c->rt, "__jsbay_tmp_set", jsi::Value::undefined());
        if (!arr_v.isObject() || !arr_v.getObject(*c->rt).isArray(*c->rt)) return false;
        HermesValue arr = retainMove(c, std::move(arr_v));
        uint32_t n = hermes_get_length(c, arr);
        for (uint32_t i = 0; i < n; i++) {
            auto val = hermes_get_index(c, arr, i);
            bool cont = cb(c, cb_ctx, val);
            if (val) hermes_free_value(c, val);
            if (!cont) {
                hermes_free_value(c, arr);
                return true; // early stop
            }
        }
        hermes_free_value(c, arr);
        return true;
    } catch (...) {
        try { c->rt->global().setProperty(*c->rt, "__jsbay_tmp_set", jsi::Value::undefined()); } catch (...) {}
        return false;
    }
}

extern "C" bool hermes_is_array_buffer(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try { return asVal(v)->getObject(*c->rt).isArrayBuffer(*c->rt); }
    catch (...) { return false; }
}
static bool hermesBrandIsDataView(JsbayHermesContext *c, const jsi::Object &o) {
    // Pristine DataView.prototype.buffer validates [[ViewedArrayBuffer]] without Object.prototype.toString / toStringTag.
    if (!c || !c->rt || !c->pristine_dv_buffer_get) return false;
    try {
        c->pristine_dv_buffer_get->callWithThis(*c->rt, o);
        return true;
    } catch (...) {
        return false;
    }
}

static bool hermesBrandIsTypedArray(JsbayHermesContext *c, const jsi::Object &o) {
    // Pristine %TypedArray%.prototype.buffer validates [[ViewedArrayBuffer]] without prototype-chain instanceof (Object.setPrototypeOf(typedArray, null) must still brand-check).
    if (!c || !c->rt || !c->pristine_ta_buffer_get) return false;
    try {
        c->pristine_ta_buffer_get->callWithThis(*c->rt, o);
        return true;
    } catch (...) {
        return false;
    }
}

extern "C" bool hermes_is_typed_array(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        auto o = asVal(v)->getObject(*c->rt);
        // Do not use JSI isTypedArray — it reads globalThis.Uint8Array (test replaces it).
        return hermesBrandIsTypedArray(c, o);
    } catch (...) { return false; }
}
static jsi::Value hermesDataViewProtoGet(JsbayHermesContext *c, jsi::Object &o, const char *prop) {
    auto &rt = *c->rt;
    jsi::Function *getter = nullptr;
    if (std::strcmp(prop, "buffer") == 0) getter = c->pristine_dv_buffer_get.get();
    else if (std::strcmp(prop, "byteOffset") == 0) getter = c->pristine_dv_byte_offset_get.get();
    else if (std::strcmp(prop, "byteLength") == 0) getter = c->pristine_dv_byte_length_get.get();
    if (!getter) return jsi::Value::undefined();
    return getter->callWithThis(rt, o);
}

// Call cached pristine %TypedArray%.prototype getters (ignore instance exotic own getters).
static jsi::Value hermesTypedArrayProtoGet(JsbayHermesContext *c, jsi::Object &o, const char *prop) {
    auto &rt = *c->rt;
    jsi::Function *getter = nullptr;
    if (std::strcmp(prop, "buffer") == 0) getter = c->pristine_ta_buffer_get.get();
    else if (std::strcmp(prop, "byteOffset") == 0) getter = c->pristine_ta_byte_offset_get.get();
    else if (std::strcmp(prop, "byteLength") == 0) getter = c->pristine_ta_byte_length_get.get();
    if (!getter) return jsi::Value::undefined();
    return getter->callWithThis(rt, o);
}

extern "C" bool hermes_is_data_view(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        auto o = asVal(v)->getObject(*c->rt);
        return hermesBrandIsDataView(c, o);
    } catch (...) {
        return false;
    }
}
extern "C" HermesValue hermes_new_array_buffer_copy(JsbayHermesContext *c, const uint8_t *bytes, size_t len) {
    if (!c || !c->rt) return nullptr;
    try {
        // Allocate through a trusted MutableBuffer — never the replaceable global ArrayBuffer ctor (JS can shrink the returned buffer and OOB our memcpy).
        auto buf = std::make_shared<VectorBuffer>(bytes, len);
        if (buf->size() != len) return nullptr;
        return retainMove(c, jsi::Value(jsi::ArrayBuffer(*c->rt, std::move(buf))));
    } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_array_buffer_no_copy(JsbayHermesContext *c, uint8_t *bytes, size_t len,
                                                      HermesBufferDeleter deleter, void *user_data) {
    // Own the deleter until ExternalBuffer construction succeeds. If make_shared/ArrayBuffer throws before ownership transfers, fire once here so Zig's finalizer pack cannot leak.
    struct DeleterGuard {
        HermesBufferDeleter d;
        void *u;
        bool armed;
        DeleterGuard(HermesBufferDeleter d_, void *u_) : d(d_), u(u_), armed(true) {}
        ~DeleterGuard() {
            if (armed && d) d(u);
        }
        void release() { armed = false; }
    } guard(deleter, user_data);
    if (!c || !c->rt) return nullptr;
    try {
        auto buf = std::make_shared<ExternalBuffer>(bytes, len, deleter, user_data);
        guard.release(); // ExternalBuffer destructor owns the exactly-once call from here.
        return retainMove(c, jsi::Value(jsi::ArrayBuffer(*c->rt, std::move(buf))));
    } catch (...) { return nullptr; }
}
extern "C" uint8_t *hermes_array_buffer_data(JsbayHermesContext *c, HermesValue ab, size_t *out_len) {
    if (!c || !c->rt || !ab || !asVal(ab)->isObject()) return nullptr;
    try {
        auto o = asVal(ab)->getObject(*c->rt);
        if (!o.isArrayBuffer(*c->rt)) return nullptr;
        auto buf = o.getArrayBuffer(*c->rt);
        if (out_len) *out_len = buf.size(*c->rt);
        // Hermes may return nullptr data pointer for empty buffers; treat as valid empty.
        uint8_t *data = buf.data(*c->rt);
        if (!data && out_len && *out_len == 0) {
            static uint8_t empty_byte = 0;
            return &empty_byte;
        }
        return data;
    } catch (...) { return nullptr; }
}

static const char *typedArrayCtorName(int kind) {
    switch (kind) {
        case 0: return "Int8Array";
        case 1: return "Uint8Array";
        case 2: return "Uint8ClampedArray";
        case 3: return "Int16Array";
        case 4: return "Uint16Array";
        case 5: return "Int32Array";
        case 6: return "Uint32Array";
        case 7: return "Float32Array";
        case 8: return "Float64Array";
        case 9: return "BigInt64Array";
        case 10: return "BigUint64Array";
        default: return "Uint8Array";
    }
}
static int typedArrayKindFromName(const std::string &name) {
    if (name == "Int8Array") return 0;
    if (name == "Uint8Array") return 1;
    if (name == "Uint8ClampedArray") return 2;
    if (name == "Int16Array") return 3;
    if (name == "Uint16Array") return 4;
    if (name == "Int32Array") return 5;
    if (name == "Uint32Array") return 6;
    if (name == "Float32Array") return 7;
    if (name == "Float64Array") return 8;
    if (name == "BigInt64Array") return 9;
    if (name == "BigUint64Array") return 10;
    return 1;
}

extern "C" HermesValue hermes_new_typed_array(JsbayHermesContext *c, HermesValue ab, int kind,
                                              size_t byte_offset, size_t length) {
    if (!c || !c->rt || !ab) return nullptr;
    try {
        auto Ctor = c->rt->global().getPropertyAsFunction(*c->rt, typedArrayCtorName(kind));
        // new Ctor(ab, byteOffset, length)
        return retainMove(c, Ctor.callAsConstructor(*c->rt, *asVal(ab), (double)byte_offset, (double)length));
    } catch (...) { return nullptr; }
}
extern "C" uint8_t *hermes_typed_array_data(JsbayHermesContext *c, HermesValue ta, size_t *byte_offset,
                                            size_t *byte_length, int *kind) {
    if (!c || !c->rt || !ta || !asVal(ta)->isObject()) return nullptr;
    try {
        auto o = asVal(ta)->getObject(*c->rt);
        if (!hermesBrandIsTypedArray(c, o)) return nullptr;
        // JSI TypedArray::buffer/byteOffset/byteLength default to getProperty and fire exotic own getters. Use pristine %TypedArray%.prototype getters instead.
        auto bufVal = hermesTypedArrayProtoGet(c, o, "buffer");
        auto offVal = hermesTypedArrayProtoGet(c, o, "byteOffset");
        auto lenVal = hermesTypedArrayProtoGet(c, o, "byteLength");
        if (!bufVal.isObject() || !bufVal.getObject(*c->rt).isArrayBuffer(*c->rt)) return nullptr;
        auto buf = bufVal.getObject(*c->rt).getArrayBuffer(*c->rt);
        size_t off = offVal.isNumber() ? (size_t)offVal.getNumber() : 0;
        size_t blen = lenVal.isNumber() ? (size_t)lenVal.getNumber() : 0;
        if (byte_offset) *byte_offset = off;
        if (byte_length) *byte_length = blen;
        if (kind) {
            // Use the captured pristine %TypedArray%.prototype[Symbol.toStringTag] getter so an instance own Symbol.toStringTag (or a replaced Object.prototype.toString) cannot spoof the element kind.
            std::string name;
            try {
                if (c->pristine_ta_to_string_tag_get) {
                    auto tag = c->pristine_ta_to_string_tag_get->callWithThis(*c->rt, o);
                    if (tag.isString()) name = tag.getString(*c->rt).utf8(*c->rt);
                }
            } catch (...) {
            }
            *kind = typedArrayKindFromName(name);
        }
        uint8_t *data = buf.data(*c->rt);
        if (!data) {
            if (blen == 0) {
                static uint8_t empty_ta_sentinel;
                return &empty_ta_sentinel;
            }
            return nullptr;
        }
        return data + off;
    } catch (...) { return nullptr; }
}
extern "C" HermesValue hermes_new_data_view(JsbayHermesContext *c, HermesValue ab, size_t byte_offset, size_t byte_length) {
    if (!c || !c->rt || !ab) return nullptr;
    try {
        auto DV = c->rt->global().getPropertyAsFunction(*c->rt, "DataView");
        return retainMove(c, DV.callAsConstructor(*c->rt, *asVal(ab), (double)byte_offset, (double)byte_length));
    } catch (...) { return nullptr; }
}
extern "C" uint8_t *hermes_data_view_data(JsbayHermesContext *c, HermesValue dv, size_t *byte_offset, size_t *byte_length,
                                            size_t *buffer_byte_length) {
    if (!c || !c->rt || !dv || !asVal(dv)->isObject()) return nullptr;
    try {
        auto o = asVal(dv)->getObject(*c->rt);
        if (!hermesBrandIsDataView(c, o)) return nullptr;
        // Use pristine DataView.prototype getters so own-property shadows are ignored.
        auto bufVal = hermesDataViewProtoGet(c, o, "buffer");
        auto offVal = hermesDataViewProtoGet(c, o, "byteOffset");
        auto lenVal = hermesDataViewProtoGet(c, o, "byteLength");
        if (!bufVal.isObject() || !bufVal.getObject(*c->rt).isArrayBuffer(*c->rt)) return nullptr;
        auto buf = bufVal.getObject(*c->rt).getArrayBuffer(*c->rt);
        size_t off = offVal.isNumber() ? (size_t)offVal.getNumber() : 0;
        size_t len = lenVal.isNumber() ? (size_t)lenVal.getNumber() : 0;
        size_t cap = buf.size(*c->rt);
        // Reject attacker-controlled lengths that exceed the backing ArrayBuffer.
        if (off > cap || len > cap - off) return nullptr;
        if (byte_offset) *byte_offset = off;
        if (byte_length) *byte_length = len;
        if (buffer_byte_length) *buffer_byte_length = cap;
        uint8_t *data = buf.data(*c->rt);
        if (!data) {
            // Empty ArrayBuffer: return a stable non-null sentinel for the zero-length full buffer.
            if (cap == 0) {
                static uint8_t empty_dv_sentinel;
                return &empty_dv_sentinel;
            }
            return nullptr;
        }
        // Full ArrayBuffer backing range; Zig dataViewInfo applies byte_offset/byte_length (JSC/QJS contract).
        return data;
    } catch (...) { return nullptr; }
}

static HermesValue hermesMakeFunctionOwned(JsbayHermesContext *c, const char *name, HermesNativeFn fn,
                                            void *user_data, HermesNativeDataFree free_ud) {
    if (!c || !c->rt || !fn) return nullptr;
    std::shared_ptr<HostFnState> state;
    try {
        state = std::make_shared<HostFnState>(c, fn, user_data, free_ud);
        {
            std::weak_ptr<HostFnState> weak = state;
            std::lock_guard<std::mutex> lock(c->host_fn_mu);
            c->host_fn_invalidate.push_back([weak]() {
                if (auto s = weak.lock()) s->releaseOwned();
            });
        }
        std::string n = name ? name : "native";
        auto host = jsi::Function::createFromHostFunction(
            *c->rt, jsi::PropNameID::forUtf8(*c->rt, n), 0,
            [state](jsi::Runtime &rt, const jsi::Value &thisVal, const jsi::Value *args, size_t count) -> jsi::Value {
                JsbayHermesContextOpaque *ctx = state->ctx;
                if (!ctx || !state->fn) return jsi::Value::undefined();
                std::vector<HermesValue> argv;
                argv.reserve(count);
                for (size_t i = 0; i < count; ++i) {
                    argv.push_back(retainMove(ctx, jsi::Value(rt, args[i])));
                }
                HermesValue this_h = retainMove(ctx, jsi::Value(rt, thisVal));
                ctx->pending_throw.clear();
                ctx->pending_throw_set = false;
                ctx->pending_throw_undefined = false;
                ctx->pending_throw_literal = nullptr;
                ctx->pending_throw_value.reset();
                HermesValue out = state->fn(ctx, this_h, argv.data(), count, state->user_data);
                hermes_free_value(ctx, this_h);
                for (auto a : argv) hermes_free_value(ctx, a);
                if (ctx->pending_throw_value) {
                    jsi::Value exc = std::move(*ctx->pending_throw_value);
                    ctx->pending_throw_value.reset();
                    ctx->pending_throw.clear();
                    ctx->pending_throw_set = false;
                    ctx->pending_throw_undefined = false;
                    ctx->pending_throw_literal = nullptr;
                    if (out) hermes_free_value(ctx, out);
                    throw jsi::JSError(rt, std::move(exc));
                }
                if (ctx->pending_throw_undefined) {
                    ctx->pending_throw_undefined = false;
                    ctx->pending_throw.clear();
                    ctx->pending_throw_set = false;
                    ctx->pending_throw_literal = nullptr;
                    if (out) hermes_free_value(ctx, out);
                    throw jsi::JSError(rt, jsi::Value::undefined());
                }
                if (ctx->pending_throw_literal) {
                    const char *message = ctx->pending_throw_literal;
                    ctx->pending_throw_literal = nullptr;
                    ctx->pending_throw_set = false;
                    if (out) hermes_free_value(ctx, out);
                    throw jsi::JSError(rt, message);
                }
                if (ctx->pending_throw_set) {
                    std::string msg = std::move(ctx->pending_throw);
                    ctx->pending_throw.clear();
                    ctx->pending_throw_set = false;
                    ctx->pending_throw_undefined = false;
                    ctx->pending_throw_literal = nullptr;
                    if (out) hermes_free_value(ctx, out);
                    // Must share one libstdc++ with hermesvm/jsi (see addHermesSources: shared .so, not a second static libstdc++.a) or JSError RTTI/unwind ABRTs.
                    throw jsi::JSError(rt, msg);
                }
                if (!out) return jsi::Value::undefined();
                jsi::Value result(rt, *asVal(out));
                hermes_free_value(ctx, out);
                return result;
            });
        // Keep HostFnState alive with the JS function so user_data cleanup runs on GC / runtime teardown.
        host.setNativeState(*c->rt, state);
        return retainMove(c, jsi::Value(std::move(host)));
    } catch (...) {
        // If HostFnState was constructed, its destructor already ran free_ud.
        if (!state && free_ud && user_data) free_ud(c, user_data);
        return nullptr;
    }
}

extern "C" HermesValue hermes_make_function(JsbayHermesContext *c, const char *name, HermesNativeFn fn, void *user_data) {
    return hermesMakeFunctionOwned(c, name, fn, user_data, nullptr);
}

extern "C" HermesValue hermes_make_function_ex(JsbayHermesContext *c, const char *name, HermesNativeFn fn,
                                               void *user_data, HermesNativeDataFree free_ud) {
    return hermesMakeFunctionOwned(c, name, fn, user_data, free_ud);
}


extern "C" bool hermes_take_throw_value(JsbayHermesContext *c, HermesValue exception) {
    if (!c || !c->rt) return false;
    if (!exception) {
        c->pending_throw_value.reset();
        c->pending_throw.clear();
        c->pending_throw_set = false;
        c->pending_throw_literal = nullptr;
        c->pending_throw_undefined = true;
        return true;
    }
    if (exception == hermes_null() || asVal(exception) == asVal(hermes_null())) {
        try {
            c->pending_throw_value = std::make_unique<jsi::Value>(jsi::Value::null());
        } catch (...) {
            return false;
        }
        c->pending_throw.clear();
        c->pending_throw_set = false;
        c->pending_throw_undefined = false;
        c->pending_throw_literal = nullptr;
        return true;
    }

    std::unique_ptr<jsi::Value> owned;
    try {
        std::lock_guard<std::mutex> lock(c->protect_mu);
        auto it = c->protect.find(asVal(exception));
        if (it == c->protect.end() || it->second.first < 1 || !it->second.second) return false;
        if (it->second.first == 1) {
            owned = std::move(it->second.second);
            c->protect.erase(it);
        } else {
            owned = std::make_unique<jsi::Value>(*c->rt, *(it->second.second));
            it->second.first--;
        }
    } catch (...) {
        return false;
    }

    c->pending_throw_value = std::move(owned);
    c->pending_throw.clear();
    c->pending_throw_set = false;
    c->pending_throw_undefined = false;
    c->pending_throw_literal = nullptr;
    return true;
}

extern "C" void hermes_throw_static(JsbayHermesContext *c, const char *message) {
    if (!c) return;
    c->pending_throw_value.reset();
    c->pending_throw.clear();
    c->pending_throw_set = false;
    c->pending_throw_undefined = false;
    c->pending_throw_literal = message ? message : "Error";
}

extern "C" void hermes_throw(JsbayHermesContext *c, const char *message) {
    setPendingThrowMessage(c, message);
}

extern "C" HermesAtom hermes_atom_new(JsbayHermesContext *, const char *utf8, size_t len) {
    try {
        return new std::string(utf8 ? utf8 : "", len);
    } catch (...) {
        return nullptr;
    }
}
extern "C" void hermes_atom_free(HermesAtom atom) {
    delete static_cast<std::string *>(atom);
}
extern "C" char *hermes_atom_to_utf8(JsbayHermesContext *, HermesAtom atom) {
    if (!atom) return nullptr;
    return dupCString(*static_cast<std::string *>(atom));
}
/* Length-aware atom decode (preserves embedded NUL). Caller frees; *out_len excludes terminator. */
extern "C" char *hermes_atom_to_utf8_n(JsbayHermesContext *, HermesAtom atom, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!atom) return nullptr;
    const std::string &s = *static_cast<std::string *>(atom);
    char *out = static_cast<char *>(std::malloc(s.size() + 1));
    if (!out) return nullptr;
    if (!s.empty()) std::memcpy(out, s.data(), s.size());
    out[s.size()] = 0;
    if (out_len) *out_len = s.size();
    return out;
}
extern "C" HermesValue hermes_get_property_atom(JsbayHermesContext *c, HermesValue obj, HermesAtom atom) {
    if (!c || !c->rt || !obj || !atom || !asVal(obj)->isObject()) return nullptr;
    try {
        auto &s = *static_cast<std::string *>(atom);
        auto pid = jsi::PropNameID::forUtf8(*c->rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
        return retainMove(c, asVal(obj)->getObject(*c->rt).getProperty(*c->rt, pid));
    } catch (...) { return nullptr; }
}
extern "C" bool hermes_set_property_atom(JsbayHermesContext *c, HermesValue obj, HermesAtom atom, HermesValue val) {
    if (!c || !c->rt || !obj || !atom || !asVal(obj)->isObject()) return false;
    try {
        auto &s = *static_cast<std::string *>(atom);
        auto pid = jsi::PropNameID::forUtf8(*c->rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        asVal(obj)->getObject(*c->rt).setProperty(*c->rt, pid, v);
        return true;
    } catch (...) { return false; }
}
extern "C" bool hermes_has_property_atom(JsbayHermesContext *c, HermesValue obj, HermesAtom atom) {
    if (!c || !c->rt || !obj || !atom || !asVal(obj)->isObject()) return false;
    try {
        auto &s = *static_cast<std::string *>(atom);
        auto pid = jsi::PropNameID::forUtf8(*c->rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
        return asVal(obj)->getObject(*c->rt).hasProperty(*c->rt, pid);
    } catch (...) { return false; }
}


extern "C" bool hermes_is_error(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v) return false;
    return instanceOfGlobal(*c->rt, *asVal(v), "Error");
}
extern "C" HermesValue hermes_new_error(JsbayHermesContext *c, int kind, const char *message, size_t message_len) {
    if (!c || !c->rt) return nullptr;
    const char *ctor = "Error";
    switch (kind) {
    case 1: ctor = "TypeError"; break;
    case 2: ctor = "RangeError"; break;
    case 3: ctor = "ReferenceError"; break;
    case 4: ctor = "SyntaxError"; break;
    case 5: ctor = "URIError"; break;
    case 6: ctor = "EvalError"; break;
    case 8: ctor = "AggregateError"; break;
    default: break;
    }
    try {
        // Length-aware: preserve embedded NUL in the message bytes (C-string ctor would truncate).
        auto msg = jsi::String::createFromUtf8(
            *c->rt, reinterpret_cast<const uint8_t *>(message ? message : ""), message_len);
        if (kind == 1 && c->pristine_type_error) {
            return retainMove(c, c->pristine_type_error->callAsConstructor(*c->rt, msg));
        }
        auto Ctor = c->rt->global().getPropertyAsFunction(*c->rt, ctor);
        if (kind == 8) {
            // AggregateError(errors, message)
            auto arr = c->rt->global().getPropertyAsFunction(*c->rt, "Array").callAsConstructor(*c->rt);
            return retainMove(c, Ctor.callAsConstructor(*c->rt, arr, msg));
        }
        return retainMove(c, Ctor.callAsConstructor(*c->rt, msg));
    } catch (...) { return nullptr; }
}

// ---- construct / has / delete / keys / instanceof / promise / external / weak ----

static jsi::Value makeContextTypeError(JsbayHermesContextOpaque *c, const char *msg);
static std::optional<jsi::Object> hermesToObjectTarget(JsbayHermesContextOpaque *c, HermesValue obj);


static HermesOpResult hopFail(JsbayHermesContextOpaque *c, jsi::Value &&exc) {
    HermesOpResult out{nullptr, nullptr};
    try {
        out.exception = retainMove(c, std::move(exc));
    } catch (...) {
        out.exception = nullptr;
    }
    return out;
}
static HermesOpResult hopOk(JsbayHermesContextOpaque *c, jsi::Value &&v) {
    HermesOpResult out{nullptr, nullptr};
    try {
        out.value = retainMove(c, std::move(v));
    } catch (...) {
        out.value = nullptr;
    }
    return out;
}

extern "C" HermesOpResult hermes_value_to_string_result(JsbayHermesContext *c, HermesValue v) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    try {
        // Null handle is the undefined sentinel (hermes_undefined); ToString → "undefined".
        jsi::Value local = v ? jsi::Value(*c->rt, *asVal(v)) : jsi::Value::undefined();
        if (local.isString()) {
            return hopOk(c, std::move(local));
        }
        // Ordinary ToString: preserve throws from valueOf/toString instead of substituting.
        jsi::String s = local.toString(*c->rt);
        return hopOk(c, jsi::Value(std::move(s)));
    } catch (const jsi::JSError &e) {
        return hopFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return out;
    }
}
static HermesBoolOpResult hboolOom() { return HermesBoolOpResult{false, nullptr, true}; }
static HermesBoolOpResult hboolFail(JsbayHermesContextOpaque *c, jsi::Value &&exc) {
    try {
        HermesBoolOpResult out{false, nullptr, false};
        out.exception = retainMove(c, std::move(exc));
        return out;
    } catch (...) {
        return hboolOom();
    }
}
static HermesBoolOpResult hboolOk(bool v) { return HermesBoolOpResult{v, nullptr, false}; }

extern "C" HermesOpResult hermes_get_property_result(JsbayHermesContext *c, HermesValue obj, const char *key) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt || !key) return out;
    try {
        // hermes_undefined() is nullptr; null is a retained Null value. Both must TypeError (GetV / ToObject).
        if (!obj || asVal(obj)->isUndefined() || asVal(obj)->isNull()) {
            return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        }
        if (!asVal(obj)->isObject() && !c->pristine_object) {
            return hopFail(c, makeContextTypeError(c, "Object unavailable"));
        }
        jsi::Object target = asVal(obj)->isObject()
            ? asVal(obj)->getObject(*c->rt)
            : c->pristine_object->call(*c->rt, *asVal(obj)).asObject(*c->rt);
        return hopOk(c, target.getProperty(*c->rt, key));
    } catch (const jsi::JSError &e) {
        try {
            return hopFail(c, jsi::Value(*c->rt, e.value()));
        } catch (...) {
            return out;
        }
    } catch (...) {
        return out;
    }
}

extern "C" HermesOpResult hermes_json_parse_result(JsbayHermesContext *c, const char *utf8, size_t len) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt || !c->pristine_json_parse) return out;
    try {
        auto s = jsi::String::createFromUtf8(
            *c->rt, reinterpret_cast<const uint8_t *>(utf8 ? utf8 : ""), len);
        return hopOk(c, c->pristine_json_parse->call(*c->rt, s));
    } catch (const jsi::JSError &e) {
        return hopFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return out;
    }
}

extern "C" HermesOpResult hermes_json_stringify_result(JsbayHermesContext *c, HermesValue v) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt || !c->pristine_json_stringify) return out;
    try {
        return hopOk(c, c->pristine_json_stringify->call(*c->rt, v ? jsi::Value(*c->rt, *asVal(v)) : jsi::Value::undefined()));
    } catch (const jsi::JSError &e) {
        return hopFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return out;
    }
}

extern "C" uint64_t hermes_object_identity(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject() || !c->identity_wm
        || !c->pristine_wm_has || !c->pristine_wm_get || !c->pristine_wm_set) return 0;
    try {
        auto &rt = *c->rt;
        auto o = asVal(v)->getObject(rt);
        auto &wm = *c->identity_wm;
        // Use pristine WeakMap.prototype methods captured at context creation; Function::call does not bind receiver.
        if (c->pristine_wm_has->callWithThis(rt, wm, o).getBool()) {
            auto idVal = c->pristine_wm_get->callWithThis(rt, wm, o);
            return idVal.isNumber() ? (uint64_t)idVal.getNumber() : 0;
        }
        uint64_t id = c->next_identity_id++;
        if (id == 0) id = c->next_identity_id++;
        c->pristine_wm_set->callWithThis(rt, wm, o, (double)id);
        return id;
    } catch (...) {
        return 0;
    }
}

static uint64_t hermesPromiseKey(JsbayHermesContext *c, HermesValue promise) {
    if (!c || !promise) return 0;
    return hermes_object_identity(c, promise);
}

extern "C" void hermes_promise_forget(JsbayHermesContext *c, HermesValue promise) {
    if (!c || !promise) return;
    uint64_t key = hermesPromiseKey(c, promise);
    if (key == 0) return;
    jsi::Value *result = nullptr;
    {
        std::lock_guard<std::mutex> lock(c->promise_mu);
        auto it = c->promise_state.find(key);
        if (it == c->promise_state.end()) return;
        result = it->second.second;
        c->promise_state.erase(it);
    }
    if (result) release(c, result);
}

// Thrown when the intrinsic TypeError cannot be constructed; bridge boundaries report it as an allocation failure.
struct HermesTypeErrorUnavailable {};

static jsi::Value makeContextTypeError(JsbayHermesContextOpaque *c, const char *msg);
// Build a TypeError from the constructor captured at context creation, so a script that replaces globalThis.TypeError or Error cannot run guest code or change the error object. When that constructor is unavailable, throw instead of consulting replaceable globals.
static jsi::Value makeContextTypeError(JsbayHermesContextOpaque *c, const char *msg) {
    if (c->pristine_type_error) {
        try {
            auto text = jsi::String::createFromUtf8(*c->rt, msg ? msg : "TypeError");
            return c->pristine_type_error->callAsConstructor(*c->rt, text);
        } catch (...) {
        }
    }
    throw HermesTypeErrorUnavailable{};
}

extern "C" HermesOpResult hermes_call_result(JsbayHermesContext *c, HermesValue fn, HermesValue this_val,
                                             const HermesValue *args, size_t argc) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    try {
        // hermes_undefined() is nullptr; TypeError (not OOM) for the undefined/null non-callable sentinel.
        if (!fn || asVal(fn)->isUndefined() || asVal(fn)->isNull()) {
            return hopFail(c, makeContextTypeError(c, "not a function"));
        }
        if (!asVal(fn)->isObject() || !asVal(fn)->getObject(*c->rt).isFunction(*c->rt)) {
            return hopFail(c, makeContextTypeError(c, "not a function"));
        }
        auto f = asVal(fn)->getObject(*c->rt).asFunction(*c->rt);
        std::vector<jsi::Value> argv;
        argv.reserve(argc);
        for (size_t i = 0; i < argc; ++i) {
            if (args && args[i]) argv.emplace_back(jsi::Value(*c->rt, *asVal(args[i])));
            else argv.emplace_back(jsi::Value::undefined());
        }
        jsi::Value thisArg = (this_val && asVal(this_val))
            ? jsi::Value(*c->rt, *asVal(this_val))
            : jsi::Value::undefined();
        jsi::Value result = c->rt->call(f, thisArg, (const jsi::Value *)argv.data(), argc);
        return hopOk(c, std::move(result));
    } catch (const jsi::JSError &e) {
        try {
            return hopFail(c, jsi::Value(*c->rt, e.value()));
        } catch (...) {
            return out;
        }
    } catch (const std::exception &e) {
        try {
            return hopFail(c, makeContextTypeError(c, e.what()));
        } catch (...) {
            return out;
        }
    } catch (...) {
        try {
            return hopFail(c, makeContextTypeError(c, "call failed"));
        } catch (...) {
            return out;
        }
    }
}

extern "C" HermesOpResult hermes_set_property_result(JsbayHermesContext *c, HermesValue obj, const char *key, HermesValue val) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt || !key) return out;
    // hermes_undefined() is nullptr; null is a retained Null value. Both must TypeError (SetV / ToObject), not empty OpResult/OOM.
    if (!obj || asVal(obj)->isUndefined() || asVal(obj)->isNull()) {
        try {
            return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        } catch (...) {
            return out;
        }
    }
    try {
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        if (!asVal(obj)->isObject()) {
            auto target_opt = hermesToObjectTarget(c, obj);
            if (!target_opt || !c->pristine_reflect_set) {
                return hopFail(c, makeContextTypeError(c, "cannot set property of non-object"));
            }
            jsi::Object &target = *target_opt;
            jsi::Value ok = c->pristine_reflect_set->call(*c->rt, target, jsi::String::createFromUtf8(*c->rt, reinterpret_cast<const uint8_t *>(key), std::strlen(key)), v, *asVal(obj));
            if (ok.isBool() && ok.getBool()) return hopOk(c, jsi::Value::undefined());
            return hopFail(c, makeContextTypeError(c, "cannot set property of non-object"));
        }
        asVal(obj)->getObject(*c->rt).setProperty(*c->rt, key, v);
        return hopOk(c, jsi::Value::undefined());
    } catch (const jsi::JSError &e) {
        return hopFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return out;
    }
}

extern "C" HermesOpResult hermes_construct(JsbayHermesContext *c, HermesValue ctor,
                                           const HermesValue *args, size_t argc) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    // hermes_undefined() is nullptr; TypeError (not OOM) for the undefined/null non-constructor sentinel.
    if (!ctor || asVal(ctor)->isUndefined() || asVal(ctor)->isNull()) {
        try {
            return hopFail(c, makeContextTypeError(c, "value is not a constructor"));
        } catch (...) {
            return out;
        }
    }
    try {
        if (!hermesIsConstructor(*c->rt, *asVal(ctor))) {
            return hopFail(c, makeContextTypeError(c, "value is not a constructor"));
        }
        auto f = asVal(ctor)->getObject(*c->rt).asFunction(*c->rt);
        std::vector<jsi::Value> argv;
        argv.reserve(argc);
        for (size_t i = 0; i < argc; i++) {
            if (args && args[i]) argv.emplace_back(jsi::Value(*c->rt, *asVal(args[i])));
            else argv.emplace_back(jsi::Value::undefined());
        }
        return hopOk(c, f.callAsConstructor(*c->rt, (const jsi::Value *)argv.data(), argc));
    } catch (const jsi::JSError &e) {
        return hopFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return out;
    }
}

extern "C" HermesBoolOpResult hermes_has_in(JsbayHermesContext *c, HermesValue obj, const char *key) {
    if (!c || !c->rt || !key) return hboolOk(false);
    // hermes_undefined() is nullptr; null is a retained Null value. Both must TypeError ('in' requires Object), not silent false.
    if (!obj || asVal(obj)->isUndefined() || asVal(obj)->isNull()) {
        try {
            return hboolFail(c, makeContextTypeError(c, "cannot use 'in' operator to search for a key in a non-object"));
        } catch (...) {
            return hboolOom();
        }
    }
    try {
        if (!asVal(obj)->isObject()) {
            return hboolFail(c, makeContextTypeError(c, "cannot use 'in' operator to search for a key in a non-object"));
        }
        bool found = asVal(obj)->getObject(*c->rt).hasProperty(*c->rt, key);
        return hboolOk(found);
    } catch (const jsi::JSError &e) {
        return hboolFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return hboolOom();
    }
}

extern "C" HermesBoolOpResult hermes_delete_property(JsbayHermesContext *c, HermesValue obj, const char *key) {
    if (!c || !c->rt || !key) return hboolOk(false);
    // hermes_undefined() is nullptr; null is a retained Null value. Both must TypeError (ToObject), not silent false.
    if (!obj || asVal(obj)->isUndefined() || asVal(obj)->isNull()) {
        try {
            return hboolFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        } catch (...) {
            return hboolOom();
        }
    }
    try {
        if (!asVal(obj)->isObject() && !c->pristine_object) {
            return hboolFail(c, makeContextTypeError(c, "Object unavailable"));
        }
        jsi::Object target = asVal(obj)->isObject()
            ? asVal(obj)->getObject(*c->rt)
            : c->pristine_object->call(*c->rt, *asVal(obj)).asObject(*c->rt);
        // Pristine Reflect.deleteProperty — non-strict boolean result; ignore page-replaced Reflect.
        if (!c->pristine_reflect_delete_property) {
            return hboolFail(c, makeContextTypeError(c, "Reflect.deleteProperty unavailable"));
        }
        jsi::Value ok = c->pristine_reflect_delete_property->call(*c->rt, target, key);
        return hboolOk(ok.isBool() && ok.getBool());
    } catch (const jsi::JSError &e) {
        return hboolFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return hboolOom();
    }
}

extern "C" HermesOpResult hermes_own_keys(JsbayHermesContext *c, HermesValue obj) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    // hermes_undefined() is nullptr; null is a retained Null value. Both must TypeError (ToObject).
    if (!obj || asVal(obj)->isUndefined() || asVal(obj)->isNull()) {
        try {
            return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        } catch (...) {
            return out;
        }
    }
    try {
        auto &rt = *c->rt;
        if (!asVal(obj)->isObject() && !c->pristine_object) {
            return hopFail(c, makeContextTypeError(c, "Object unavailable"));
        }
        jsi::Object target = asVal(obj)->isObject()
            ? asVal(obj)->getObject(rt)
            : c->pristine_object->call(rt, *asVal(obj)).asObject(rt);

        if (!c->pristine_object_keys || !c->pristine_object_define_property) {
            return hopFail(c, makeContextTypeError(c, "Object.keys/defineProperty unavailable"));
        }

        // Enumerate without mutating Array.prototype — Proxy ownKeys traps must observe unmodified global state, and trap mutations must not be overwritten by restore. Rebuild via captured pristine defineProperty so page-replaced Object.defineProperty cannot punch holes in the result.
        jsi::Value keysVal = c->pristine_object_keys->call(rt, target);
        if (!keysVal.isObject()) return hopOk(c, jsi::Value(jsi::Array(rt, 0)));
        jsi::Array names = keysVal.getObject(rt).asArray(rt);
        size_t n = names.size(rt);

        // Rebuild via CreateDataProperty so the returned array never runs Array.prototype setters. Null-prototype descriptors keep Object.prototype accessors from intercepting value/writable/enumerable/configurable.
        if (!c->pristine_object_create) {
            return hopFail(c, makeContextTypeError(c, "Object.create unavailable"));
        }
        jsi::Array result = jsi::Array(rt, 0);
        for (size_t i = 0; i < n; i++) {
            jsi::Object desc = makeNullProtoDataDesc(rt, *c->pristine_object_create, names.getValueAtIndex(rt, i), true, true, true);
            c->pristine_object_define_property->call(rt, result, (double)i, desc);
        }
        result.setProperty(rt, "length", (double)n);
        return hopOk(c, jsi::Value(std::move(result)));
    } catch (const jsi::JSError &e) {
        return hopFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return out;
    }
}

extern "C" HermesBoolOpResult hermes_instance_of(JsbayHermesContext *c, HermesValue value, HermesValue ctor) {
    // Only the context is required here: null HermesValue is the undefined sentinel and must still run instanceof (TypeError for undefined ctor; custom Symbol.hasInstance may observe an undefined left operand).
    if (!c || !c->rt) return hboolOk(false);
    if (!c->pristine_instanceof_checker) return hboolOk(false);
    try {
        jsi::Value left = value ? jsi::Value(*c->rt, *asVal(value)) : jsi::Value::undefined();
        jsi::Value right = ctor ? jsi::Value(*c->rt, *asVal(ctor)) : jsi::Value::undefined();
        jsi::Value r = c->pristine_instanceof_checker->call(*c->rt, left, right);
        return hboolOk(r.isBool() && r.getBool());
    } catch (const jsi::JSError &e) {
        return hboolFail(c, jsi::Value(*c->rt, e.value()));
    } catch (...) {
        return hboolOk(false);
    }
}

extern "C" bool hermes_promise_create(JsbayHermesContext *c, HermesValue *out_promise,
                                      HermesValue *out_resolve, HermesValue *out_reject) {
    if (!c || !c->rt || !out_promise || !out_resolve || !out_reject) return false;
    *out_promise = *out_resolve = *out_reject = nullptr;
    try {
        struct Cap {
            jsi::Value resolve;
            jsi::Value reject;
            bool got = false;
        };
        auto cap = std::make_shared<Cap>();
        auto executor = jsi::Function::createFromHostFunction(
            *c->rt, jsi::PropNameID::forAscii(*c->rt, "executor"), 2,
            [cap](jsi::Runtime &rt, const jsi::Value &, const jsi::Value *args, size_t count) -> jsi::Value {
                if (count >= 1) cap->resolve = jsi::Value(rt, args[0]);
                if (count >= 2) cap->reject = jsi::Value(rt, args[1]);
                cap->got = true;
                return jsi::Value::undefined();
            });
        auto Promise = c->rt->global().getPropertyAsFunction(*c->rt, "Promise");
        jsi::Value promise = Promise.callAsConstructor(*c->rt, executor);
        if (!cap->got || cap->resolve.isUndefined() || cap->reject.isUndefined()) return false;
        *out_promise = retainMove(c, std::move(promise));
        *out_resolve = retainMove(c, std::move(cap->resolve));
        *out_reject = retainMove(c, std::move(cap->reject));
        {
            uint64_t key = hermesPromiseKey(c, *out_promise);
            if (key == 0) {
                // Identity WeakMap unavailable — fall back cannot track across wrappers.
            } else {
                std::lock_guard<std::mutex> lock(c->promise_mu);
                c->promise_state[key] = {0, nullptr}; // pending
            }
        }
        return true;
    } catch (...) {
        if (*out_promise) hermes_free_value(c, *out_promise);
        if (*out_resolve) hermes_free_value(c, *out_resolve);
        if (*out_reject) hermes_free_value(c, *out_reject);
        *out_promise = *out_resolve = *out_reject = nullptr;
        return false;
    }
}

extern "C" void hermes_promise_note_settled(JsbayHermesContext *c, HermesValue promise, int state, HermesValue result) {
    if (!c || !c->rt || !promise) return;
    uint64_t key = hermesPromiseKey(c, promise);
    if (key == 0) return;
    jsi::Value *pvalue = asVal(promise);

    // Rejection reasons are not adopted — record immediately.
    if (state == 2) {
        jsi::Value *old_res = nullptr;
        jsi::Value *new_res = nullptr;
        if (result) {
            try {
                new_res = asVal(retainMove(c, jsi::Value(*c->rt, *asVal(result))));
            } catch (...) {
                new_res = nullptr;
            }
        }
        bool found = false;
        {
            std::lock_guard<std::mutex> lock(c->promise_mu);
            auto it = c->promise_state.find(key);
            if (it != c->promise_state.end()) {
                old_res = it->second.second;
                it->second = {2, new_res};
                found = true;
            }
        }
        if (!found && new_res) release(c, new_res);
        if (old_res) release(c, old_res);
        return;
    }

    if (state != 1) return;

    auto recordPromiseState = [c](uint64_t key, int st, jsi::Value *new_res) {
        jsi::Value *old_res = nullptr;
        bool keep = false;
        {
            std::lock_guard<std::mutex> lock(c->promise_mu);
            auto it = c->promise_state.find(key);
            if (it == c->promise_state.end() || it->second.first != 0) {
            } else {
                old_res = it->second.second;
                it->second = {st, new_res};
                keep = true;
            }
        }
        if (!keep && new_res) release(c, new_res);
        if (old_res) release(c, old_res);
    };

    // Non-object resolve values cannot be thenables — record immediately (mirrors reject). Do not probe .then on objects: resolve_fn already performed Promise Resolve's user-visible Get(then).
    if (!result || !asVal(result)->isObject()) {
        jsi::Value *new_res = nullptr;
        if (result) {
            try {
                new_res = asVal(retainMove(c, jsi::Value(*c->rt, *asVal(result))));
            } catch (...) {
                new_res = nullptr;
            }
        }
        recordPromiseState(key, 1, new_res);
        return;
    }

    // Object resolve: resolve_fn already started adoption when the value is thenable. Prefer observing an adopted Promise via instanceof (no second Get(then)) so handlers do not mark the Deferred handled and suppress application unhandled-rejection reporting. Custom thenables cannot be re-observed without another Get(then); observe the Deferred and re-queue host unhandled reporting only when the Deferred had no prior reject handlers (Hermes Promise `_h` stays 1 after our observer alone; `_h >= 2` means an application `.catch`/`.then` was already attached).
    try {
        auto &rt = *c->rt;
        jsi::Object target = pvalue->asObject(rt);
        bool requeue_host_unhandled = true;
        try {
            auto Promise = rt.global().getPropertyAsFunction(rt, "Promise");
            if (asVal(result)->getObject(rt).instanceOf(rt, Promise)) {
                target = asVal(result)->getObject(rt);
                requeue_host_unhandled = false;
            }
        } catch (...) {
        }
        // Retain the Deferred so the reject observer can re-check handling after settlement.
        auto deferred_keep = std::make_shared<jsi::Value>(rt, *pvalue);
        auto onFulfilled = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "jsbayPromiseFulfilled"), 1,
            [c, key, recordPromiseState](jsi::Runtime &rt2, const jsi::Value &, const jsi::Value *args, size_t count) -> jsi::Value {
                jsi::Value v = (count >= 1) ? jsi::Value(rt2, args[0]) : jsi::Value::undefined();
                jsi::Value *new_res = nullptr;
                try {
                    new_res = asVal(retainMove(c, std::move(v)));
                } catch (...) {
                    return jsi::Value::undefined();
                }
                recordPromiseState(key, 1, new_res);
                return jsi::Value::undefined();
            });
        auto onRejected = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "jsbayPromiseRejected"), 1,
            [c, key, recordPromiseState, requeue_host_unhandled, deferred_keep](jsi::Runtime &rt2, const jsi::Value &, const jsi::Value *args, size_t count) -> jsi::Value {
                jsi::Value v = (count >= 1) ? jsi::Value(rt2, args[0]) : jsi::Value::undefined();
                jsi::Value *new_res = nullptr;
                try {
                    new_res = asVal(retainMove(c, std::move(v)));
                } catch (...) {
                    return jsi::Value::undefined();
                }
                recordPromiseState(key, 2, new_res);
                if (requeue_host_unhandled && c->rejection_fn) {
                    // Our observer alone leaves Hermes Promise `_h == 1` (or `_x == 1`); a prior/sibling application handler yields `_h >= 2` (or `_x >= 2`) — skip the compensatory unhandled report so `.catch()` suppresses it.
                    bool app_handled = false;
                    try {
                        if (deferred_keep && deferred_keep->isObject()) {
                            auto obj = deferred_keep->getObject(rt2);
                            jsi::Value h = obj.hasProperty(rt2, "_x") ? obj.getProperty(rt2, "_x") : (obj.hasProperty(rt2, "_h") ? obj.getProperty(rt2, "_h") : jsi::Value::undefined());
                            if (h.isNumber() && h.getNumber() >= 2.0) app_handled = true;
                        }
                    } catch (...) {
                    }
                    if (!app_handled) {
                        std::string msg = "Promise rejected";
                        try {
                            if (count >= 1) {
                                if (args[0].isString()) msg = args[0].getString(rt2).utf8(rt2);
                                else if (args[0].isObject()) {
                                    auto o = args[0].getObject(rt2);
                                    if (o.hasProperty(rt2, "message")) {
                                        auto m = o.getProperty(rt2, "message");
                                        if (m.isString()) msg = m.getString(rt2).utf8(rt2);
                                    }
                                    if (msg == "Promise rejected") msg = args[0].toString(rt2).utf8(rt2);
                                } else {
                                    msg = args[0].toString(rt2).utf8(rt2);
                                }
                            }
                        } catch (...) {
                        }
                        c->pending_rejections.emplace_back(false, msg);
                    }
                }
                return jsi::Value::undefined();
            });
        auto then = target.getPropertyAsFunction(rt, "then");
        then.callWithThis(rt, target, onFulfilled, onRejected);
    } catch (...) {
    }
}

extern "C" bool hermes_is_promise(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v) return false;
    try {
        if (!asVal(v)->isObject()) return false;
        auto Promise = c->rt->global().getPropertyAsFunction(*c->rt, "Promise");
        return asVal(v)->getObject(*c->rt).instanceOf(*c->rt, Promise);
    } catch (...) {
        return false;
    }
}

extern "C" int hermes_promise_state(JsbayHermesContext *c, HermesValue v) {
    if (!c || !v) return -1;
    uint64_t key = hermesPromiseKey(c, v);
    if (key != 0) {
        std::lock_guard<std::mutex> lock(c->promise_mu);
        auto it = c->promise_state.find(key);
        if (it != c->promise_state.end()) return it->second.first;
    }
    // Not a tracked Deferred — still detect Promise objects as unknown (-1) unless pending probe.
    return hermes_is_promise(c, v) ? 0 : -1; // treat unknown JS promises as pending-ish; state/result limited
}

extern "C" HermesValue hermes_promise_result(JsbayHermesContext *c, HermesValue v) {
    if (!c || !v) return nullptr;
    uint64_t key = hermesPromiseKey(c, v);
    if (key == 0) return nullptr;
    std::lock_guard<std::mutex> lock(c->promise_mu);
    auto it = c->promise_state.find(key);
    if (it == c->promise_state.end()) return nullptr;
    if (it->second.first != 1 && it->second.first != 2) return nullptr;
    if (!it->second.second) return nullptr;
    return retainMove(c, jsi::Value(*c->rt, *it->second.second));
}

struct HermesExtState : jsi::NativeState {
    void *ptr;
    HermesExternalFinalizer fin;
    JsbayHermesContextOpaque *owner;
    JsbayHermesContextOpaque::PendingFinal *pending;
    HermesExtState(void *p, HermesExternalFinalizer f, JsbayHermesContextOpaque *o,
                   JsbayHermesContextOpaque::PendingFinal *pf)
        : ptr(p), fin(f), owner(o), pending(pf) {}
    ~HermesExtState() override {
        // Teardown fires via pending_finals; avoid double-fire with destructor.
        (void)pending;
        (void)owner;
    }
};

struct HermesExtBox {
    void *ptr;
    HermesExternalFinalizer fin;
};
static void fireHermesExtBox(void *data) {
    auto *bx = static_cast<HermesExtBox *>(data);
    if (bx->fin) bx->fin(bx->ptr);
    bx->fin = nullptr;
    delete bx;
}

extern "C" HermesValue hermes_new_external(JsbayHermesContext *c, void *ptr, HermesExternalFinalizer fin) {
    if (!c || !c->rt) return nullptr;
    HermesExtBox *box = nullptr;
    JsbayHermesContextOpaque::PendingFinal *pf = nullptr;
    try {
        box = new HermesExtBox{ptr, fin};
        pf = new JsbayHermesContextOpaque::PendingFinal{&fireHermesExtBox, box, false};
        {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            c->pending_finals.push_back(pf);
        }
        auto state = std::make_shared<HermesExtState>(ptr, fin, c, pf);
        jsi::Object o(*c->rt);
        o.setNativeState(*c->rt, state);
        return retainMove(c, jsi::Value(std::move(o)));
    } catch (...) {
        // Construction failed after pending_finals registration — drop without firing user finalizer; leave payload with the caller.
        if (pf) {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            auto &vec = c->pending_finals;
            vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
            delete pf;
            pf = nullptr;
        }
        if (box) {
            box->fin = nullptr;
            delete box;
            box = nullptr;
        }
        return nullptr;
    }
}

extern "C" void *hermes_get_external(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return nullptr;
    try {
        auto o = asVal(v)->getObject(*c->rt);
        if (!o.hasNativeState<HermesExtState>(*c->rt)) return nullptr;
        return o.getNativeState<HermesExtState>(*c->rt)->ptr;
    } catch (...) {
        return nullptr;
    }
}

extern "C" bool hermes_is_external(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return false;
    try {
        return asVal(v)->getObject(*c->rt).hasNativeState<HermesExtState>(*c->rt);
    } catch (...) {
        return false;
    }
}

struct HermesWeakState : jsi::NativeState {
    void *user_data;
    HermesWeakFinalizer cb;
    JsbayHermesContextOpaque *owner;
    JsbayHermesContextOpaque::PendingFinal *pending;
    HermesWeakState(void *u, HermesWeakFinalizer f, JsbayHermesContextOpaque *o,
                    JsbayHermesContextOpaque::PendingFinal *pf)
        : user_data(u), cb(f), owner(o), pending(pf) {}
    ~HermesWeakState() override {
        (void)pending;
        (void)owner;
    }
};

struct HermesWeakBox {
    void *user_data;
    HermesWeakFinalizer cb;
};
static void fireHermesWeakBox(void *data) {
    auto *bx = static_cast<HermesWeakBox *>(data);
    if (bx->cb) bx->cb(bx->user_data);
    bx->cb = nullptr;
    delete bx;
}

extern "C" bool hermes_weak_attach_finalizer(JsbayHermesContext *c, HermesValue target,
                                             void *user_data, HermesWeakFinalizer cb) {
    if (!c || !c->rt || !target || !cb) return false;
    if (!asVal(target)->isObject()) return false;
    HermesWeakBox *box = nullptr;
    JsbayHermesContextOpaque::PendingFinal *pf = nullptr;
    try {
        box = new HermesWeakBox{user_data, cb};
        pf = new JsbayHermesContextOpaque::PendingFinal{&fireHermesWeakBox, box, false};
        {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            c->pending_finals.push_back(pf);
        }
        auto state = std::make_shared<HermesWeakState>(user_data, cb, c, pf);
        jsi::Object holder(*c->rt);
        holder.setNativeState(*c->rt, state);
        static std::atomic<uint64_t> seq{0};
        char keybuf[64];
        std::snprintf(keybuf, sizeof(keybuf), "__$jsbay_hermes_Finalizer%llu$__",
                      (unsigned long long)seq.fetch_add(1));
        if (!c->pristine_object_define_property || !c->pristine_object_create) return false;
        jsi::Object desc = makeNullProtoDataDesc(*c->rt, *c->pristine_object_create, jsi::Value(*c->rt, holder), true, false, true);
        c->pristine_object_define_property->call(*c->rt, *asVal(target),
                     jsi::String::createFromUtf8(*c->rt, keybuf), desc);
        return true;
    } catch (...) {
        // Attachment failed after pending_finals registration — drop without firing cb.
        if (pf) {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            auto &vec = c->pending_finals;
            vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
            delete pf;
            pf = nullptr;
        }
        if (box) {
            box->cb = nullptr;
            delete box;
            box = nullptr;
        }
        return false;
    }
}



// ---- Host object via JS Proxy + non-throwing HostFunctions (avoid libjsi exception ABI) ----

struct HermesHostBox {
    int32_t instance_id = 0;
    void *user_data = nullptr;
    HermesHostGetFn get_fn = nullptr;
    HermesHostSetFn set_fn = nullptr;
    HermesHostNamesFn names_fn = nullptr;
    HermesHostFinalizeFn finalize_fn = nullptr;
    bool finalized = false;
    JsbayHermesContextOpaque *ctx = nullptr;
    JsbayHermesContextOpaque::PendingFinal *pending = nullptr;
};

static void fireHermesHostPending(void *data) {
    auto *box = static_cast<HermesHostBox *>(data);
    if (!box) return;
    box->pending = nullptr;
    if (!box->finalized) {
        box->finalized = true;
        auto fin = box->finalize_fn;
        box->finalize_fn = nullptr;
        if (fin) fin(box->user_data);
    }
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

static HermesHostBox *boxFromHostFnThis(jsi::Runtime &rt, const jsi::Value &thisVal) {
    if (!thisVal.isObject()) return nullptr;
    // We stash the box pointer as a number on the helper object's __box field is unsafe. Instead host functions close over box via std::shared_ptr captured in the lambda... For createFromHostFunction we need the box ptr; callers pass it via a holder object.
    (void)rt;
    return nullptr;
}

static jsi::Value hostValueToJsi(jsi::Runtime &rt, const HermesHostValue &hv) {
    if (hv.tag == 1) return jsi::Value(hv.number);
    if (hv.tag == 2) {
        const char *p = hv.ptr ? hv.ptr : "";
        return jsi::String::createFromUtf8(rt, reinterpret_cast<const uint8_t *>(p), hv.len);
    }
    return jsi::Value::undefined();
}

static void jsiToHostValue(jsi::Runtime &rt, const jsi::Value &value, HermesHostValue *hv, std::string *str_storage) {
    hv->tag = 0;
    hv->reserved = 0;
    hv->number = 0;
    hv->ptr = nullptr;
    hv->len = 0;
    if (value.isUndefined() || value.isNull()) return;
    if (value.isNumber()) {
        hv->tag = 1;
        hv->number = value.getNumber();
        return;
    }
    if (value.isString()) {
        *str_storage = value.getString(rt).utf8(rt);
        hv->tag = 2;
        hv->ptr = str_storage->data();
        hv->len = str_storage->size();
    }
}

// NativeState carries the box so HostFunctions can recover it without throwing.
class HermesHostNativeState : public jsi::NativeState {
public:
    HermesHostBox *box;
    explicit HermesHostNativeState(HermesHostBox *b) : box(b) {}
    // Do not delete box here — pending_finals / explicit finalize owns it.
    ~HermesHostNativeState() override = default;
};

extern "C" HermesValue hermes_host_object_create(JsbayHermesContext *c, int32_t instance_id, void *user_data,
                                                 HermesHostGetFn get_fn, HermesHostSetFn set_fn,
                                                 HermesHostNamesFn names_fn, HermesHostFinalizeFn finalize_fn) {
    if (!c || !c->rt) return nullptr;
    auto *box = new HermesHostBox{instance_id, user_data, get_fn, set_fn, names_fn, finalize_fn, false, c, nullptr};
    auto *pf = new JsbayHermesContextOpaque::PendingFinal{&fireHermesHostPending, box, false};
    box->pending = pf;
    {
        std::lock_guard<std::mutex> lock(c->finals_mu);
        c->pending_finals.push_back(pf);
    }
    // Keep a shared_ptr so catch can null box before delete (escaped holders via inherited setters).
    std::shared_ptr<HermesHostNativeState> host_ns;
    try {
        jsi::Runtime &rt = *c->rt;
        // Holder carries NativeState → box for traps.
        jsi::Object holder(rt);
        host_ns = std::make_shared<HermesHostNativeState>(box);
        holder.setNativeState(rt, host_ns);

        auto getFn = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "__ho_get"), 2,
            [](jsi::Runtime &runtime, const jsi::Value &thisVal, const jsi::Value *args, size_t count) -> jsi::Value {
                auto ns = thisVal.isObject() ? thisVal.getObject(runtime).getNativeState(runtime) : nullptr;
                auto *st = dynamic_cast<HermesHostNativeState *>(ns.get());
                jsi::Object out(runtime);
                if (!st || !st->box) {
                    out.setProperty(runtime, "err", jsi::String::createFromUtf8(runtime, "dead host object"));
                    return out;
                }
                std::string name;
                if (count >= 1) {
                    if (args[0].isString()) name = args[0].getString(runtime).utf8(runtime);
                    else if (args[0].isSymbol()) {
                        out.setProperty(runtime, "v", jsi::Value::undefined());
                        return out;
                    } else {
                        name = args[0].toString(runtime).utf8(runtime);
                    }
                }
                HermesHostValue hv{};
                hv.tag = 0;
                if (st->box->get_fn) {
                    if (const char *err = st->box->get_fn(st->box->instance_id, st->box->user_data, name.data(), name.size(), &hv)) {
                        out.setProperty(runtime, "err", jsi::String::createFromUtf8(runtime, err));
                        return out;
                    }
                }
                out.setProperty(runtime, "v", hostValueToJsi(runtime, hv));
                return out;
            });

        auto setFn = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "__ho_set"), 3,
            [](jsi::Runtime &runtime, const jsi::Value &thisVal, const jsi::Value *args, size_t count) -> jsi::Value {
                auto ns = thisVal.isObject() ? thisVal.getObject(runtime).getNativeState(runtime) : nullptr;
                auto *st = dynamic_cast<HermesHostNativeState *>(ns.get());
                if (!st || !st->box) return jsi::String::createFromUtf8(runtime, "dead host object");
                std::string name;
                if (count >= 1) {
                    if (args[0].isString()) name = args[0].getString(runtime).utf8(runtime);
                    else name = args[0].toString(runtime).utf8(runtime);
                }
                if (!st->box->set_fn) {
                    return jsi::String::createFromUtf8(runtime, "TypeError: cannot set property");
                }
                HermesHostValue hv{};
                std::string str_storage;
                jsi::Value val = count >= 2 ? jsi::Value(runtime, args[1]) : jsi::Value::undefined();
                jsiToHostValue(runtime, val, &hv, &str_storage);
                if (const char *err = st->box->set_fn(st->box->instance_id, st->box->user_data, name.data(), name.size(), &hv)) {
                    return jsi::String::createFromUtf8(runtime, err);
                }
                return jsi::Value::undefined(); // success
            });

        auto namesFn = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "__ho_names"), 0,
            [](jsi::Runtime &runtime, const jsi::Value &thisVal, const jsi::Value *, size_t) -> jsi::Value {
                auto ns = thisVal.isObject() ? thisVal.getObject(runtime).getNativeState(runtime) : nullptr;
                auto *st = dynamic_cast<HermesHostNativeState *>(ns.get());
                if (!st || !st->box || !st->box->names_fn) return jsi::Array(runtime, 0);
                const char **names = nullptr;
                const size_t *lens = nullptr;
                size_t count = 0;
                st->box->names_fn(st->box->instance_id, st->box->user_data, &names, &lens, &count);
                if (!names || count == 0) return jsi::Array(runtime, 0);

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
                jsi::Array arr(runtime, order.size());
                for (size_t i = 0; i < order.size(); i++) {
                    size_t idx = order[i];
                    size_t len = lens ? lens[idx] : std::strlen(names[idx]);
                    arr.setValueAtIndex(runtime, i, jsi::String::createFromUtf8(
                        runtime, reinterpret_cast<const uint8_t *>(names[idx] ? names[idx] : ""), len));
                }
                return arr;
            });

        holder.setProperty(rt, "__get", getFn);
        holder.setProperty(rt, "__set", setFn);
        holder.setProperty(rt, "__names", namesFn);

        rt.global().setProperty(rt, "__jsbay_ho_holder", holder);
        jsi::Value proxy = rt.evaluateJavaScript(
            std::make_shared<jsi::StringBuffer>(R"JS(
(function () {
  var h = globalThis.__jsbay_ho_holder;
  delete globalThis.__jsbay_ho_holder;
  return new Proxy({}, {
    has: function () { return true; },
    getOwnPropertyDescriptor: function () {
      return { configurable: true, enumerable: true, writable: true, value: undefined };
    },
    get: function (_t, prop) {
      if (prop === Symbol.toStringTag) return undefined;
      var r = h.__get(prop);
      if (r && typeof r.err === 'string') {
        var e = new Error(r.err);
        throw e;
      }
      return r ? r.v : undefined;
    },
    set: function (_t, prop, value) {
      var err = h.__set(prop, value);
      if (typeof err === 'string') {
        // Plain Error; message may already start with "TypeError: "
        var e = new Error(err);
        throw e;
      }
      return true;
    },
    ownKeys: function () {
      return h.__names();
    }
  });
})()
)JS"),
            "<jsbay-host-proxy>");
        return retainMove(c, std::move(proxy));
    } catch (const std::exception &e) {
        (void)e;
        try { c->rt->global().setProperty(*c->rt, "__jsbay_ho_holder", jsi::Value::undefined()); } catch (...) {}
        if (host_ns) host_ns->box = nullptr;
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        delete box;
        return nullptr;
    } catch (...) {
        try { c->rt->global().setProperty(*c->rt, "__jsbay_ho_holder", jsi::Value::undefined()); } catch (...) {}
        if (host_ns) host_ns->box = nullptr;
        std::lock_guard<std::mutex> lock(c->finals_mu);
        auto &vec = c->pending_finals;
        vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
        delete pf;
        delete box;
        return nullptr;
    }
}


// ---- Hermes .hbc bytecode ----

struct HbcBuffer : public jsi::Buffer {
    std::vector<uint8_t> data_;
    explicit HbcBuffer(std::vector<uint8_t> &&d) : data_(std::move(d)) {}
    HbcBuffer(const uint8_t *p, size_t n) : data_(p, p + n) {}
    size_t size() const override { return data_.size(); }
    const uint8_t *data() const override { return data_.data(); }
};

#ifdef _WIN32
static std::wstring hermesUtf8ToWide(const std::string &s) {
    if (s.empty()) return std::wstring();
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return std::wstring();
    std::wstring out(static_cast<size_t>(n), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.data(), static_cast<int>(s.size()), out.data(), n) <= 0) return std::wstring();
    return out;
}

static std::string hermesWideToUtf8(const std::wstring &s) {
    if (s.empty()) return std::string();
    int n = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return std::string();
    std::string out(static_cast<size_t>(n), '\0');
    if (WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), n, nullptr, nullptr) <= 0) return std::string();
    return out;
}
#endif

static std::string findHermesc() {
#ifdef _WIN32
    {
        wchar_t env[32768];
        DWORD n = GetEnvironmentVariableW(L"JSBAY_HERMESC", env, 32768);
        if (n > 0 && n < 32768) {
            std::string value = hermesWideToUtf8(env);
            if (!value.empty()) return value;
        }
    }
#else
    if (const char *env = std::getenv("JSBAY_HERMESC")) {
        if (env[0]) return std::string(env);
    }
#endif
    // Relative to repo root (cwd for `zig build test`). Override with JSBAY_HERMESC.
#ifdef _WIN32
    const char *candidates[] = {
        "vendor/hermes-install/bin/hermesc.exe",
        "vendor/hermes-install/bin/hermesc",
        nullptr,
    };
    for (int i = 0; candidates[i]; ++i) {
        DWORD attrs = GetFileAttributesW(hermesUtf8ToWide(candidates[i]).c_str());
        if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            return candidates[i];
        }
    }
    return "hermesc.exe";
#else
    const char *candidates[] = {
        "vendor/hermes-install/bin/hermesc",
        nullptr,
    };
    for (int i = 0; candidates[i]; ++i) {
        if (access(candidates[i], X_OK) == 0) return candidates[i];
    }
    return "hermesc";
#endif
}

static std::string hermesSanitizeBytecodeBasename(const char *filename, size_t filename_len) {
    std::string base = "script.js";
    if (filename && filename_len) {
        std::string f(filename, filename_len);
        auto slash = f.find_last_of("/\\");
        base = (slash == std::string::npos) ? f : f.substr(slash + 1);
        if (base.empty()) base = "script.js";
        // Sanitize for shell / filesystem: strip <>:"|?* and whitespace.
        std::string clean;
        for (char ch : base) {
            if (ch == '<' || ch == '>' || ch == ':' || ch == '"' || ch == '|' ||
                ch == '?' || ch == '*' || ch == ' ' || ch == '\t' || ch == '\n') {
                clean.push_back('_');
            } else {
                clean.push_back(ch);
            }
        }
#ifdef _WIN32
        while (!clean.empty() && (clean.back() == '.' || clean.back() == ' ')) clean.pop_back();
#endif
        base = (clean.empty() || clean == "." || clean == "..") ? "script.js" : clean;
#ifdef _WIN32
        // Avoid Windows reserved device basenames (CON, PRN, AUX, NUL, COM1-9, LPT1-9) even with extensions.
        auto dot = base.find('.');
        std::string stem = (dot == std::string::npos) ? base : base.substr(0, dot);
        std::string upper;
        upper.reserve(stem.size());
        for (unsigned char ch : stem) upper.push_back(static_cast<char>(std::toupper(ch)));
        bool reserved = (upper == "CON" || upper == "PRN" || upper == "AUX" || upper == "NUL");
        if (!reserved && upper.size() == 4 &&
            ((upper.compare(0, 3, "COM") == 0) || (upper.compare(0, 3, "LPT") == 0)) &&
            upper[3] >= '1' && upper[3] <= '9') {
            reserved = true;
        }
        if (reserved) base.insert(base.begin(), '_');
#endif
    }
    return base;
}

#ifdef _WIN32
static bool hermesMakeTempDir(std::string *out_dir, std::wstring *out_wide) {
    wchar_t temp_root[MAX_PATH];
    DWORD n = GetTempPathW(MAX_PATH, temp_root);
    if (n == 0 || n >= MAX_PATH) return false;
    for (int attempt = 0; attempt < 64; ++attempt) {
        wchar_t dir[MAX_PATH];
        UINT unique = GetTempFileNameW(temp_root, L"hbc", 0, dir);
        if (unique == 0) return false;
        // GetTempFileName creates a file; replace it with a directory.
        DeleteFileW(dir);
        if (CreateDirectoryW(dir, nullptr)) {
            try {
                *out_wide = dir;
                *out_dir = hermesWideToUtf8(dir);
            } catch (...) {
                RemoveDirectoryW(dir);
                throw;
            }
            if (out_dir->empty()) {
                RemoveDirectoryW(dir);
                return false;
            }
            return true;
        }
        if (GetLastError() != ERROR_ALREADY_EXISTS) return false;
    }
    return false;
}

static int hermesRunHermescWindows(const std::string &hermesc, const std::string &out_arg,
                                   const std::string &js_path, const std::string &err_path) {
    SECURITY_ATTRIBUTES sa{};
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;
    HANDLE err_file = CreateFileW(hermesUtf8ToWide(err_path).c_str(), GENERIC_WRITE, FILE_SHARE_READ, &sa, CREATE_ALWAYS,
                                  FILE_ATTRIBUTE_NORMAL, nullptr);
    if (err_file == INVALID_HANDLE_VALUE) return -1;
    struct ErrFileGuard {
        HANDLE h;
        ~ErrFileGuard() { if (h != INVALID_HANDLE_VALUE) CloseHandle(h); }
    } err_guard{err_file};

    HANDLE in_h = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE out_h = GetStdHandle(STD_OUTPUT_HANDLE);
    HANDLE inherit_handles[3];
    DWORD inherit_count = 0;
    auto addInheritable = [&](HANDLE h) -> HANDLE {
        if (!h || h == INVALID_HANDLE_VALUE) return nullptr;
        DWORD flags = 0;
        if (!GetHandleInformation(h, &flags) || (flags & HANDLE_FLAG_INHERIT) == 0) return nullptr;
        for (DWORD i = 0; i < inherit_count; ++i) {
            if (inherit_handles[i] == h) return h;
        }
        inherit_handles[inherit_count++] = h;
        return h;
    };
    HANDLE child_in = addInheritable(in_h);
    HANDLE child_out = addInheritable(out_h);
    HANDLE child_err = addInheritable(err_file);

    STARTUPINFOEXW siex{};
    siex.StartupInfo.cb = sizeof(siex);
    siex.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    siex.StartupInfo.hStdInput = child_in;
    siex.StartupInfo.hStdOutput = child_out;
    siex.StartupInfo.hStdError = child_err;
    PROCESS_INFORMATION pi{};

    SIZE_T attr_size = 0;
    InitializeProcThreadAttributeList(nullptr, 1, 0, &attr_size);
    std::vector<uint8_t> attr_buf(attr_size);
    LPPROC_THREAD_ATTRIBUTE_LIST attr_list = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attr_buf.data());
    if (!InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size)) {
        return -1;
    }
    struct AttrListGuard {
        LPPROC_THREAD_ATTRIBUTE_LIST list;
        ~AttrListGuard() { DeleteProcThreadAttributeList(list); }
    } attr_guard{attr_list};
    if (inherit_count > 0 &&
        !UpdateProcThreadAttribute(attr_list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                   inherit_handles, inherit_count * sizeof(HANDLE), nullptr, nullptr)) {
        return -1;
    }
    siex.lpAttributeList = attr_list;

    // Quote paths so spaces in WinLibs / user temp dirs do not break CreateProcess parsing.
    auto quote = [](const std::wstring &s) {
        std::wstring q = L"\"";
        for (wchar_t ch : s) {
            if (ch == L'"') q += L"\\\"";
            else q.push_back(ch);
        }
        q.push_back(L'"');
        return q;
    };
    std::wstring cmd = quote(hermesUtf8ToWide(hermesc)) + L" -O0 -g1 -emit-binary " + quote(hermesUtf8ToWide(out_arg)) + L" " + quote(hermesUtf8ToWide(js_path));
    std::vector<wchar_t> cmdline(cmd.begin(), cmd.end());
    cmdline.push_back(L'\0');

    BOOL ok = CreateProcessW(nullptr, cmdline.data(), nullptr, nullptr, TRUE,
                             EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr, &siex.StartupInfo, &pi);
    if (!ok) return -1;
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exit_code = 1;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return static_cast<int>(exit_code);
}
#endif

extern "C" HermesCompileResult hermes_compile_bytecode(const char *src, size_t src_len,
                                                       const char *filename, size_t filename_len) {
    HermesCompileResult out{nullptr, 0, nullptr};
    if (!src) {
        out.err = dupCString("null source");
        return out;
    }
    try {
    // Prefer a temp path whose basename matches the caller's filename so -g1 debug info / stack traces carry "my-module.js" etc.
    std::string base = hermesSanitizeBytecodeBasename(filename, filename_len);
#ifdef _WIN32
    std::string dir;
    std::wstring dir_created_w;
    if (!hermesMakeTempDir(&dir, &dir_created_w)) {
        out.err = dupCString("temp directory failed");
        return out;
    }
    std::string src_dir;
    std::wstring src_dir_w;
    struct WinEarlyDirGuard {
        std::wstring &dir;
        std::wstring &src_dir;
        bool src_created = false;
        bool active = true;
        ~WinEarlyDirGuard() {
            if (!active) return;
            if (src_created) RemoveDirectoryW(src_dir.c_str());
            RemoveDirectoryW(dir.c_str());
        }
    } win_early_guard{dir_created_w, src_dir_w};
    src_dir = dir + "\\src";
    src_dir_w = hermesUtf8ToWide(src_dir);
    if (!CreateDirectoryW(src_dir_w.c_str(), nullptr)) {
        out.err = dupCString("temp src directory failed");
        return out;
    }
    win_early_guard.src_created = true;
    std::string js_path = src_dir + "\\" + base;
    std::string hbc_path = dir + "\\out.hbc";
    std::string err_path = dir + "\\hermesc.err";
    std::wstring js_path_w = hermesUtf8ToWide(js_path);
    std::wstring hbc_path_w = hermesUtf8ToWide(hbc_path);
    std::wstring err_path_w = hermesUtf8ToWide(err_path);
    auto cleanupDir = [&]() {
        DeleteFileW(js_path_w.c_str());
        RemoveDirectoryW(src_dir_w.c_str());
        DeleteFileW(hbc_path_w.c_str());
        DeleteFileW(err_path_w.c_str());
        RemoveDirectoryW(dir_created_w.c_str());
    };
    struct WinDirGuard {
        decltype(cleanupDir) &fn;
        bool active = true;
        ~WinDirGuard() { if (active) fn(); }
    } win_guard{cleanupDir};
    win_early_guard.active = false;

    {
        std::ofstream js(hermesUtf8ToWide(js_path).c_str(), std::ios::binary | std::ios::trunc);
        if (!js) {
            cleanupDir();
            out.err = dupCString("open js temp failed");
            return out;
        }
        js.write(src, static_cast<std::streamsize>(src_len));
        if (!js) {
            cleanupDir();
            out.err = dupCString("write source failed");
            return out;
        }
    }

    std::string hermesc = findHermesc();
    // -g1 embeds location info (incl. source path basename) for stack traces. CreateProcess avoids shell metacharacter issues.
    std::string out_arg = std::string("-out=") + hbc_path;
    int rc = hermesRunHermescWindows(hermesc, out_arg, js_path, err_path);
    if (rc != 0) {
        std::string err = "hermesc failed";
        {
            std::ifstream ef(hermesUtf8ToWide(err_path).c_str());
            if (ef) {
                std::ostringstream ss;
                ss << ef.rdbuf();
                std::string body = ss.str();
                if (!body.empty()) err = body;
            }
        }
        cleanupDir();
        out.err = dupCString(err);
        return out;
    }
    std::vector<uint8_t> bytes;
    {
        std::ifstream hbc(hermesUtf8ToWide(hbc_path).c_str(), std::ios::binary);
        if (!hbc) {
            cleanupDir();
            out.err = dupCString("failed to read hermesc output");
            return out;
        }
        bytes.assign((std::istreambuf_iterator<char>(hbc)), std::istreambuf_iterator<char>());
    }
    cleanupDir();
    if (bytes.empty()) {
        out.err = dupCString("empty hermesc output");
        return out;
    }
    out.bytes = static_cast<uint8_t *>(std::malloc(bytes.size()));
    if (!out.bytes) {
        out.err = dupCString("oom");
        return out;
    }
    std::memcpy(out.bytes, bytes.data(), bytes.size());
    out.len = bytes.size();
    return out;
#else
    // Private mode-0700 directory avoids shared-temp TOCTOU on hermesc -out= (no pre-unlinked public name).
    const char *env_tmp = std::getenv("TMPDIR");
    std::string tmp_base = (env_tmp && env_tmp[0] != '\0') ? std::string(env_tmp) : std::string("/tmp");
    while (tmp_base.size() > 1 && tmp_base.back() == '/') tmp_base.pop_back();
    std::string tmpl_str = tmp_base + "/jsbay-hbc-XXXXXX";
    std::vector<char> dir_tmpl(tmpl_str.begin(), tmpl_str.end());
    dir_tmpl.push_back('\0');
    if (!mkdtemp(dir_tmpl.data())) {
        out.err = dupCString("mkdtemp failed");
        return out;
    }
    std::string dir;
    std::string src_dir;
    try {
        dir = dir_tmpl.data();
    } catch (...) {
        rmdir(dir_tmpl.data());
        throw;
    }
    struct PosixEarlyDirGuard {
        std::string &dir;
        std::string &src_dir;
        bool src_created = false;
        bool active = true;
        ~PosixEarlyDirGuard() {
            if (!active) return;
            if (src_created) rmdir(src_dir.c_str());
            rmdir(dir.c_str());
        }
    } posix_early_guard{dir, src_dir};
    src_dir = dir + "/src";
    if (mkdir(src_dir.c_str(), 0700) != 0) {
        out.err = dupCString("temp src directory failed");
        return out;
    }
    posix_early_guard.src_created = true;
    std::string js_path = src_dir + "/" + base;
    std::string hbc_path = dir + "/out.hbc";
    std::string err_path = dir + "/hermesc.err";
    auto cleanupDir = [&]() {
        unlink(js_path.c_str());
        rmdir(src_dir.c_str());
        unlink(hbc_path.c_str());
        unlink(err_path.c_str());
        rmdir(dir.c_str());
    };
    struct PosixDirGuard {
        decltype(cleanupDir) &fn;
        ~PosixDirGuard() { fn(); }
    } posix_dir_guard{cleanupDir};
    posix_early_guard.active = false;

    int js_fd = open(js_path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (js_fd < 0) {
        cleanupDir();
        out.err = dupCString("open js temp failed");
        return out;
    }
    ssize_t wrote = write(js_fd, src, src_len);
    close(js_fd);
    if (wrote < 0 || (size_t)wrote != src_len) {
        cleanupDir();
        out.err = dupCString("write source failed");
        return out;
    }

    std::string hermesc = findHermesc();
    // -g1 embeds location info (incl. source path basename) for stack traces. Use fork/exec (not system()) so filenames with shell metacharacters are safe.
    std::string out_arg = std::string("-out=") + hbc_path;
    int err_fd = open(err_path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    pid_t pid = fork();
    int rc = -1;
    if (pid == 0) {
        if (err_fd >= 0) {
            dup2(err_fd, 2);
            close(err_fd);
        }
        // execlp searches PATH when findHermesc() returns a bare "hermesc".
        execlp(hermesc.c_str(), hermesc.c_str(), "-O0", "-g1", "-emit-binary",
               out_arg.c_str(), js_path.c_str(), (char *)nullptr);
        _exit(127);
    } else if (pid > 0) {
        if (err_fd >= 0) close(err_fd);
        int status = 0;
        // Retry waitpid on EINTR so a non-SA_RESTART signal cannot leave hermesc unreaped while we treat status 0 as success and read a still-incomplete output file.
        pid_t waited;
        do {
            waited = waitpid(pid, &status, 0);
        } while (waited < 0 && errno == EINTR);
        if (waited != pid) {
            cleanupDir();
            out.err = dupCString("waitpid hermesc failed");
            return out;
        }
        rc = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    } else {
        if (err_fd >= 0) close(err_fd);
        cleanupDir();
        out.err = dupCString("fork hermesc failed");
        return out;
    }
    if (rc != 0) {
        std::string err = "hermesc failed";
        std::ifstream ef(err_path);
        if (ef) {
            std::ostringstream ss;
            ss << ef.rdbuf();
            std::string body = ss.str();
            if (!body.empty()) err = body;
        }
        cleanupDir();
        out.err = dupCString(err);
        return out;
    }
    // Prefer O_NOFOLLOW so a replaced symlink/FIFO inside the private dir cannot redirect the read.
    int hbc_fd = open(hbc_path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (hbc_fd < 0) {
        out.err = dupCString("failed to read hermesc output");
        return out;
    }
    struct FdGuard {
        int fd;
        ~FdGuard() { if (fd >= 0) close(fd); }
    } hbc_guard{hbc_fd};
    std::vector<uint8_t> bytes;
    {
        uint8_t buf[8192];
        for (;;) {
            ssize_t n = read(hbc_fd, buf, sizeof(buf));
            if (n < 0) {
                if (errno == EINTR) continue;
                out.err = dupCString("failed to read hermesc output");
                return out;
            }
            if (n == 0) break;
            bytes.insert(bytes.end(), buf, buf + n);
        }
    }
    if (bytes.empty()) {
        out.err = dupCString("empty hermesc output");
        return out;
    }
    out.bytes = static_cast<uint8_t *>(std::malloc(bytes.size()));
    if (!out.bytes) {
        out.err = dupCString("oom");
        return out;
    }
    std::memcpy(out.bytes, bytes.data(), bytes.size());
    out.len = bytes.size();
    return out;
#endif
    } catch (...) {
        out.err = dupCString("oom");
        return out;
    }
}

extern "C" void hermes_compile_result_free(HermesCompileResult r) {
    std::free(r.bytes);
    std::free(r.err);
}

extern "C" HermesEvalResult hermes_run_bytecode(JsbayHermesContext *ctx, const uint8_t *bytes, size_t len) {
    int ignore = 0;
    return hermes_run_bytecode_ex(ctx, bytes, len, &ignore);
}

extern "C" HermesEvalResult hermes_run_bytecode_ex(JsbayHermesContext *c, const uint8_t *bytes, size_t len,
                                                   int *out_decode_failed) {
    HermesEvalResult out{};
    if (out_decode_failed) *out_decode_failed = 0;
    if (!c || !c->rt) {
        hermesEvalSetErr(out, "no context");
        if (out_decode_failed) *out_decode_failed = 1;
        return out;
    }
    if (!bytes || len == 0) {
        hermesEvalSetErr(out, "bytecode buffer is empty");
        if (out_decode_failed) *out_decode_failed = 1;
        return out;
    }
    // Validate HBC header before execution. Script exceptions must never set decode_failed (cache.zig would delete+retry and re-run side effects).
    if (len < 8) {
        hermesEvalSetErr(out, "bytecode buffer too short for HBC header");
        if (out_decode_failed) *out_decode_failed = 1;
        return out;
    }
    {
        uint64_t magic = 0;
        std::memcpy(&magic, bytes, sizeof(magic));
        // facebook::hermes hbc::MAGIC / MAGIC2 (see hermes/BCGen/HBC/BytecodeFileFormat.h)
        constexpr uint64_t kHbcMagic = 0x1F1903C103BC1FC6ull;
        constexpr uint64_t kHbcMagic2 = 0x1F1903C103BC1FC7ull;
        if (magic != kHbcMagic && magic != kHbcMagic2) {
            hermesEvalSetErr(out, "invalid HBC magic");
            if (out_decode_failed) *out_decode_failed = 1;
            return out;
        }
    }
    try {
        auto buf = std::make_shared<HbcBuffer>(bytes, len);
        jsi::Value result = c->rt->evaluateJavaScript(std::move(buf), "<bytecode>");
        if (result.isUndefined() || result.isNull()) return out;
        hermesEvalSetResult(out, valueToDisplayString(*c->rt, result));
    } catch (const jsi::JSError &e) {
        // Executing (or post-validate load) script threw — not a decode failure.
        if (out_decode_failed) *out_decode_failed = 0;
        std::string msg = e.getMessage();
        try {
            std::string stack = e.getStack();
            if (!stack.empty()) { msg.push_back('\n'); msg += stack; }
        } catch (...) {}
        hermesEvalSetErr(out, msg);
    } catch (const std::exception &e) {
        // Non-JS failures during load/execute after magic check: treat as decode.
        if (out_decode_failed) *out_decode_failed = 1;
        hermesEvalSetErr(out, e.what());
    } catch (...) {
        if (out_decode_failed) *out_decode_failed = 1;
        hermesEvalSetErr(out, "unknown bytecode error");
    }
    return out;
}


// Value-returning bytecode run for the public C ABI (mirrors hermes_eval_value).
extern "C" HermesValueResult hermes_run_bytecode_value(JsbayHermesContext *c, const uint8_t *bytes, size_t len,
                                                       int *out_decode_failed) {
    HermesValueResult out{nullptr, nullptr};
    if (out_decode_failed) *out_decode_failed = 0;
    if (!c || !c->rt) {
        out.err = dupCString("no context");
        if (out_decode_failed) *out_decode_failed = 1;
        return out;
    }
    if (!bytes || len == 0) {
        out.err = dupCString("bytecode buffer is empty");
        if (out_decode_failed) *out_decode_failed = 1;
        return out;
    }
    // Validate HBC header before execution. Script exceptions must never set decode_failed.
    if (len < 8) {
        out.err = dupCString("bytecode buffer too short for HBC header");
        if (out_decode_failed) *out_decode_failed = 1;
        return out;
    }
    {
        uint64_t magic = 0;
        std::memcpy(&magic, bytes, sizeof(magic));
        constexpr uint64_t kHbcMagic = 0x1F1903C103BC1FC6ull;
        constexpr uint64_t kHbcMagic2 = 0x1F1903C103BC1FC7ull;
        if (magic != kHbcMagic && magic != kHbcMagic2) {
            out.err = dupCString("invalid HBC magic");
            if (out_decode_failed) *out_decode_failed = 1;
            return out;
        }
    }
    try {
        auto buf = std::make_shared<HbcBuffer>(bytes, len);
        jsi::Value result = c->rt->evaluateJavaScript(std::move(buf), "<bytecode>");
        out.value = retainMove(c, std::move(result));
    } catch (const jsi::JSError &e) {
        if (out_decode_failed) *out_decode_failed = 0;
        try {
            out.value = retainMove(c, jsi::Value(*c->rt, e.value()));
        } catch (...) {
            out.value = nullptr;
        }
        out.err = dupCString(formatJSError(e));
    } catch (const std::exception &e) {
        if (out_decode_failed) *out_decode_failed = 1;
        out.err = dupCString(e.what());
    } catch (...) {
        if (out_decode_failed) *out_decode_failed = 1;
        out.err = dupCString("unknown bytecode error");
    }
    return out;
}


// ---- NativeHandle (opaque + call + finalize) ----
struct HermesNhBox {
    void *handle_data = nullptr;
    HermesNativeFn call_fn = nullptr;
    HermesNhFinalize finalize = nullptr;
    JsbayHermesContextOpaque *owner = nullptr;
};
static void fireHermesNhBox(void *data) {
    auto *bx = static_cast<HermesNhBox *>(data);
    if (!bx) return;
    if (bx->finalize) {
        auto fin = bx->finalize;
        bx->finalize = nullptr;
        fin(bx->handle_data);
    }
    bx->handle_data = nullptr;
    delete bx;
}
// Shared claim: NativeState + pending_finals each hold one ref. First release fires the finalizer; last release deletes the claim shell (no UAF).
struct HermesNhClaim {
    HermesNhBox *box = nullptr;
    bool fired = false;
    int refs = 2; // NativeState + pending_finals
};
static void releaseHermesNhClaim(HermesNhClaim *cl) {
    if (!cl) return;
    if (!cl->fired) {
        cl->fired = true;
        if (cl->box) {
            fireHermesNhBox(cl->box);
            cl->box = nullptr;
        }
    }
    if (--cl->refs == 0) delete cl;
}
static void fireHermesNhClaim(void *data) {
    releaseHermesNhClaim(static_cast<HermesNhClaim *>(data));
}
struct HermesNhState : jsi::NativeState {
    HermesNhClaim *claim;
    explicit HermesNhState(HermesNhClaim *cl) : claim(cl) {}
    ~HermesNhState() override {
        auto *cl = claim;
        claim = nullptr;
        releaseHermesNhClaim(cl);
    }
};

extern "C" HermesValue hermes_native_handle_create(JsbayHermesContext *c, void *handle_data,
                                                   HermesNativeFn call_fn, HermesNhFinalize finalize) {
    if (!c || !c->rt || !handle_data) return nullptr;
    HermesNhBox *box = nullptr;
    HermesNhClaim *claim = nullptr;
    JsbayHermesContextOpaque::PendingFinal *pf = nullptr;
    std::shared_ptr<HermesNhState> state;
    try {
        box = new HermesNhBox{handle_data, call_fn, finalize, c};
        // refs=1 for pending_finals until NativeState attaches (then refs=2).
        claim = new HermesNhClaim{box, false, 1};
        // pending_finals owns the claim lifetime if NativeState never runs first.
        pf = new JsbayHermesContextOpaque::PendingFinal{&fireHermesNhClaim, claim, false};
        {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            c->pending_finals.push_back(pf);
        }
        state = std::make_shared<HermesNhState>(claim);
        claim->refs = 2;
        if (call_fn) {
            // Closure retains HermesNhState independently of the JS-mutable __jsbay_nh holder, so deleting/overwriting that property cannot free the box while h is still callable.
            auto host = jsi::Function::createFromHostFunction(
                *c->rt, jsi::PropNameID::forUtf8(*c->rt, "NativeHandle"), 0,
                [state](jsi::Runtime &rt, const jsi::Value &thisVal, const jsi::Value *args, size_t count) -> jsi::Value {
                    HermesNhBox *box = (state && state->claim) ? state->claim->box : nullptr;
                    if (!box || !box->call_fn || !box->owner) return jsi::Value::undefined();
                    JsbayHermesContextOpaque *ctx = box->owner;
                    std::vector<HermesValue> argv;
                    argv.reserve(count);
                    for (size_t i = 0; i < count; ++i) argv.push_back(retainMove(ctx, jsi::Value(rt, args[i])));
                    HermesValue this_h = retainMove(ctx, jsi::Value(rt, thisVal));
                    ctx->pending_throw.clear();
                    ctx->pending_throw_set = false;
                    ctx->pending_throw_undefined = false;
                    ctx->pending_throw_literal = nullptr;
                    ctx->pending_throw_value.reset();
                    HermesValue out = box->call_fn(ctx, this_h, argv.data(), count, box->handle_data);
                    hermes_free_value(ctx, this_h);
                    for (auto a : argv) hermes_free_value(ctx, a);
                    if (ctx->pending_throw_value) {
                        jsi::Value exc = std::move(*ctx->pending_throw_value);
                        ctx->pending_throw_value.reset();
                        ctx->pending_throw.clear();
                        ctx->pending_throw_set = false;
                        ctx->pending_throw_undefined = false;
                        ctx->pending_throw_literal = nullptr;
                        if (out) hermes_free_value(ctx, out);
                        throw jsi::JSError(rt, std::move(exc));
                    }
                    if (ctx->pending_throw_undefined) {
                        ctx->pending_throw_undefined = false;
                        ctx->pending_throw.clear();
                        ctx->pending_throw_set = false;
                        ctx->pending_throw_literal = nullptr;
                        if (out) hermes_free_value(ctx, out);
                        throw jsi::JSError(rt, jsi::Value::undefined());
                    }
                    if (ctx->pending_throw_literal) {
                        const char *message = ctx->pending_throw_literal;
                        ctx->pending_throw_literal = nullptr;
                        ctx->pending_throw_set = false;
                        if (out) hermes_free_value(ctx, out);
                        throw jsi::JSError(rt, message);
                    }
                    if (ctx->pending_throw_set) {
                        std::string msg = std::move(ctx->pending_throw);
                        ctx->pending_throw.clear();
                        ctx->pending_throw_set = false;
                        ctx->pending_throw_undefined = false;
                        ctx->pending_throw_literal = nullptr;
                        if (out) hermes_free_value(ctx, out);
                        throw jsi::JSError(rt, msg);
                    }
                    if (!out) return jsi::Value::undefined();
                    jsi::Value result(rt, *asVal(out));
                    hermes_free_value(ctx, out);
                    return result;
                });
            // Attach NativeState on a property holder? HostFunction may not support setNativeState. Store mapping: also set a hidden prop with an object carrying NativeState.
            jsi::Object holder(*c->rt);
            holder.setNativeState(*c->rt, state);
            host.setProperty(*c->rt, jsi::PropNameID::forUtf8(*c->rt, "__jsbay_nh"), holder);
            return retainMove(c, jsi::Value(std::move(host)));
        }
        jsi::Object o(*c->rt);
        o.setNativeState(*c->rt, state);
        return retainMove(c, jsi::Value(std::move(o)));
    } catch (...) {
        // Construction failed after pending_finals claim — disarm without user finalize so Zig keeps HandleData.
        if (claim && claim->box) {
            claim->box->finalize = nullptr;
            claim->box->handle_data = nullptr;
        }
        state.reset();
        if (pf) {
            std::lock_guard<std::mutex> lock(c->finals_mu);
            auto &vec = c->pending_finals;
            vec.erase(std::remove(vec.begin(), vec.end(), pf), vec.end());
            delete pf;
            pf = nullptr;
            if (claim) {
                releaseHermesNhClaim(claim);
                claim = nullptr;
            }
        } else if (claim) {
            if (claim->box) {
                delete claim->box;
                claim->box = nullptr;
            }
            delete claim;
            claim = nullptr;
        } else if (box) {
            box->finalize = nullptr;
            box->handle_data = nullptr;
            delete box;
        }
        return nullptr;
    }
}

extern "C" void *hermes_native_handle_get(JsbayHermesContext *c, HermesValue v) {
    if (!c || !c->rt || !v || !asVal(v)->isObject()) return nullptr;
    try {
        auto o = asVal(v)->getObject(*c->rt);
        if (o.hasNativeState<HermesNhState>(*c->rt)) {
            auto *st = o.getNativeState<HermesNhState>(*c->rt).get();
            if (!st || !st->claim || !st->claim->box) return nullptr;
            return st->claim->box->handle_data;
        }
        // Callable path: look at __jsbay_nh holder
        auto pid = jsi::PropNameID::forUtf8(*c->rt, "__jsbay_nh");
        if (o.hasProperty(*c->rt, pid)) {
            auto hv = o.getProperty(*c->rt, pid);
            if (hv.isObject()) {
                auto ho = hv.getObject(*c->rt);
                if (ho.hasNativeState<HermesNhState>(*c->rt)) {
                    auto *st = ho.getNativeState<HermesNhState>(*c->rt).get();
                    if (!st || !st->claim || !st->claim->box) return nullptr;
                    return st->claim->box->handle_data;
                }
            }
        }
        return nullptr;
    } catch (...) {
        return nullptr;
    }
}

extern "C" bool hermes_native_handle_is(JsbayHermesContext *c, HermesValue v) {
    return hermes_native_handle_get(c, v) != nullptr;
}

facebook::hermes::HermesRuntime *hermes_context_rt(JsbayHermesContext *c) {
    return c ? c->rt : nullptr;
}

facebook::jsi::Value hermes_context_pristine_object(JsbayHermesContext *c) {
    if (!c || !c->rt) return facebook::jsi::Value::undefined();
    if (c->pristine_object) return facebook::jsi::Value(*c->rt, *c->pristine_object);
    return c->rt->global().getProperty(*c->rt, "Object");
}
facebook::jsi::Value hermes_context_pristine_define_property(JsbayHermesContext *c) {
    if (!c || !c->rt) return facebook::jsi::Value::undefined();
    if (c->pristine_object_define_property)
        return facebook::jsi::Value(*c->rt, *c->pristine_object_define_property);
    // Fallback only when capture failed at context create; still prefer Object.defineProperty on the pristine ctor when available.
    try {
        auto obj = hermes_context_pristine_object(c);
        if (obj.isObject())
            return obj.getObject(*c->rt).getProperty(*c->rt, "defineProperty");
    } catch (...) {
    }
    return facebook::jsi::Value::undefined();
}
static std::string hermes_rejection_message(jsi::Runtime &rt, const jsi::Value &value) {
    std::string message = "Promise rejected";
    try {
        if (value.isString()) {
            message = value.getString(rt).utf8(rt);
        } else if (value.isObject()) {
            auto object = value.getObject(rt);
            if (object.hasProperty(rt, "message")) {
                auto property = object.getProperty(rt, "message");
                if (property.isString()) message = property.getString(rt).utf8(rt);
            }
            if (message == "Promise rejected") message = value.toString(rt).utf8(rt);
        } else {
            message = value.toString(rt).utf8(rt);
        }
    } catch (...) {
    }
    return message;
}
static void hermes_notify_error_observer(JsbayHermesContextOpaque *ctx, int32_t kind, const jsi::Value &promise, const jsi::Value &value) {
    if (!ctx || !ctx->error_observer_fn) return;
    HermesErrorObserverFn fn = ctx->error_observer_fn;
    void *ud = ctx->error_observer_ud;
    int32_t id = ctx->error_observer_instance_id;
    HermesValue p = nullptr;
    HermesValue v = nullptr;
    try {
        if (kind != 0) p = retainMove(ctx, jsi::Value(*ctx->rt, promise));
        v = retainMove(ctx, jsi::Value(*ctx->rt, value));
    } catch (...) {
        if (p) release(ctx, asVal(p));
        return;
    }
    try {
        fn(id, kind, p, v, ud);
    } catch (...) {
    }
    if (p) release(ctx, asVal(p));
    if (v) release(ctx, asVal(v));
}

static void hermes_remember_legacy_delivery(JsbayHermesContextOpaque *ctx, uint64_t id, uint64_t generation, const jsi::Value *promise) {
    try {
        std::unique_ptr<jsi::WeakObject> weak;
        if (promise && promise->isObject() && ctx->rt) {
            weak = std::make_unique<jsi::WeakObject>(*ctx->rt, promise->getObject(*ctx->rt));
        }
        auto found = ctx->legacy_rejection_delivery.find(id);
        if (found == ctx->legacy_rejection_delivery.end()) {
            JsbayHermesContextOpaque::LegacyDeliveryEntry entry;
            entry.generation = generation;
            entry.promise = std::move(weak);
            ctx->legacy_rejection_delivery.emplace(id, std::move(entry));
            try {
                ctx->legacy_rejection_delivery_sweep.push_back(id);
            } catch (...) {
                ctx->legacy_rejection_delivery.erase(id);
                throw;
            }
        } else {
            found->second.generation = generation;
            if (weak) found->second.promise = std::move(weak);
        }
    } catch (...) {
    }
}

static void hermes_preserve_legacy_deliveries(JsbayHermesContextOpaque *ctx) {
    for (const auto &entry : ctx->observer_reported) {
        hermes_remember_legacy_delivery(ctx, entry.first, entry.second.legacy_generation, &entry.second.promise);
    }
    for (auto &entry : ctx->observer_reported_weak) {
        try {
            if (!entry.second.promise || !ctx->rt) continue;
            jsi::Value locked = entry.second.promise->lock(*ctx->rt);
            if (!locked.isObject()) continue;
            auto weak = std::make_unique<jsi::WeakObject>(*ctx->rt, locked.getObject(*ctx->rt));
            auto found = ctx->legacy_rejection_delivery.find(entry.first);
            if (found == ctx->legacy_rejection_delivery.end()) {
                JsbayHermesContextOpaque::LegacyDeliveryEntry legacy;
                legacy.generation = entry.second.legacy_generation;
                legacy.promise = std::move(weak);
                ctx->legacy_rejection_delivery.emplace(entry.first, std::move(legacy));
                try {
                    ctx->legacy_rejection_delivery_sweep.push_back(entry.first);
                } catch (...) {
                    ctx->legacy_rejection_delivery.erase(entry.first);
                    throw;
                }
            } else {
                found->second.generation = entry.second.legacy_generation;
                found->second.promise = std::move(weak);
            }
        } catch (...) {
        }
    }
}

static void hermes_forget_legacy_delivery(JsbayHermesContextOpaque *ctx, uint64_t id) {
    auto found = ctx->legacy_rejection_delivery.find(id);
    if (found == ctx->legacy_rejection_delivery.end()) return;
    ctx->legacy_rejection_delivery.erase(found);
    auto &sweep = ctx->legacy_rejection_delivery_sweep;
    for (size_t i = 0; i < sweep.size(); ++i) {
        if (sweep[i] != id) continue;
        sweep[i] = sweep.back();
        sweep.pop_back();
        if (ctx->legacy_rejection_delivery_sweep_at > sweep.size()) ctx->legacy_rejection_delivery_sweep_at = 0;
        break;
    }
}

static void hermes_sweep_legacy_deliveries(JsbayHermesContextOpaque *ctx) {
    if (!ctx || !ctx->rt) return;
    auto &sweep = ctx->legacy_rejection_delivery_sweep;
    for (size_t swept = 0; swept < 8 && !sweep.empty(); ++swept) {
        if (ctx->legacy_rejection_delivery_sweep_at >= sweep.size()) ctx->legacy_rejection_delivery_sweep_at = 0;
        const uint64_t id = sweep[ctx->legacy_rejection_delivery_sweep_at];
        auto found = ctx->legacy_rejection_delivery.find(id);
        bool dead = found == ctx->legacy_rejection_delivery.end();
        if (!dead && found->second.promise) {
            try {
                dead = found->second.promise->lock(*ctx->rt).isUndefined();
            } catch (...) {
                dead = false;
            }
        }
        if (dead) {
            if (found != ctx->legacy_rejection_delivery.end()) ctx->legacy_rejection_delivery.erase(found);
            const size_t dead_at = ctx->legacy_rejection_delivery_sweep_at;
            sweep[dead_at] = sweep.back();
            sweep.pop_back();
        } else {
            ++ctx->legacy_rejection_delivery_sweep_at;
        }
    }
}

static void hermes_forget_weak_sweep_id(JsbayHermesContextOpaque *ctx, uint64_t id) {
    auto &sweep = ctx->observer_reported_weak_sweep;
    auto found = ctx->observer_reported_weak.find(id);
    if (found == ctx->observer_reported_weak.end()) return;
    const size_t i = found->second.sweep_index;
    if (i >= sweep.size() || sweep[i] != id) return;
    const uint64_t moved = sweep.back();
    sweep[i] = moved;
    sweep.pop_back();
    if (moved != id) {
        auto moved_entry = ctx->observer_reported_weak.find(moved);
        if (moved_entry != ctx->observer_reported_weak.end()) moved_entry->second.sweep_index = i;
    }
    if (ctx->observer_reported_weak_sweep_at > sweep.size()) ctx->observer_reported_weak_sweep_at = 0;
}

static void hermes_flush_pending_rejections(JsbayHermesContext *c) {
    if (!c) return;
    hermes_sweep_legacy_deliveries(c);
    if (!c->rejection_fn && !c->error_observer_fn) return;
    auto pending = std::move(c->pending_rejections);
    c->pending_rejections.clear();
    const uint64_t pending_generation = c->rejection_registration_generation;
    HermesRejectionTrackerFn pending_callback = c->rejection_fn;
    void *pending_userdata = c->rejection_ud;
    const int32_t pending_instance_id = c->rejection_instance_id;
    for (auto &p : pending) {
        if (pending_generation != c->rejection_registration_generation || c->rejection_fn != pending_callback) break;
        if (!pending_callback) break;
        try {
            pending_callback(pending_instance_id, p.first, p.second.c_str(), p.second.size(), pending_userdata);
        } catch (...) {
        }
    }

    if (c->rejection_flush_in_progress || (!c->rejection_fn && !c->error_observer_fn)) return;
    struct FlushGuard {
        bool &flag;
        FlushGuard(bool &f) : flag(f) { flag = true; }
        ~FlushGuard() { flag = false; }
    } guard(c->rejection_flush_in_progress);

    try {
        const uint64_t tracker_generation = c->rejection_registration_generation;
        const uint64_t observer_generation = c->error_observer_registration_generation;
        bool observer_interrupted = false;
        while (!c->tracker_pending_unhandled.empty()) {
            const bool observer_active = (observer_generation == c->error_observer_registration_generation && c->error_observer_fn != nullptr);
            const bool tracker_active = (tracker_generation == c->rejection_registration_generation && c->rejection_fn != nullptr);
            if (!observer_active && !tracker_active) break;
            if (shouldStopPendingJobDrain(c)) break;

            HermesPendingTrackerRejection item = std::move(c->tracker_pending_unhandled.front());
            c->tracker_pending_unhandled.pop_front();

            if (c->tracker_pending_unhandled_ids.erase(item.id) == 0) {
                // Handled before flush checkpoint.
                continue;
            }

            if (observer_active && !shouldStopPendingJobDrain(c)) {
                try {
                    auto existing = c->observer_reported.find(item.id);
                    if (existing != c->observer_reported.end()) {
                        existing->second.promise = jsi::Value(*c->rt, item.promise);
                        existing->second.reason = jsi::Value(*c->rt, item.reason);
                        c->observer_reported_order.splice(c->observer_reported_order.end(),
                                                          c->observer_reported_order,
                                                          existing->second.order_it);
                    } else {
                        while (c->observer_reported.size() >= JsbayHermesContextOpaque::kMaxObserverReportedRejections &&
                               !c->observer_reported_order.empty()) {
                            const uint64_t evict_id = c->observer_reported_order.front();
                            c->observer_reported_order.pop_front();
                            auto evicted = c->observer_reported.find(evict_id);
                            if (evicted != c->observer_reported.end() && evicted->second.promise.isObject()) {
                                try {
                                    // Bounded sweep: a full walk on every eviction is quadratic when evicted promises stay live.
                                    if (c->observer_reported_weak.empty()) {
                                        c->observer_reported_weak_sweep.clear();
                                        c->observer_reported_weak_sweep_at = 0;
                                    }
                                    for (size_t swept = 0; swept < 8 && !c->observer_reported_weak.empty(); ++swept) {
                                        if (c->observer_reported_weak_sweep_at >= c->observer_reported_weak_sweep.size()) c->observer_reported_weak_sweep_at = 0;
                                        if (c->observer_reported_weak_sweep.empty()) break;
                                        const uint64_t sweep_id = c->observer_reported_weak_sweep[c->observer_reported_weak_sweep_at];
                                        auto sweep = c->observer_reported_weak.find(sweep_id);
                                        const bool dead = sweep == c->observer_reported_weak.end() || !sweep->second.promise || sweep->second.promise->lock(*c->rt).isUndefined();
                                        if (dead) {
                                            const size_t dead_at = c->observer_reported_weak_sweep_at;
                                            const uint64_t moved = c->observer_reported_weak_sweep.back();
                                            c->observer_reported_weak_sweep[dead_at] = moved;
                                            c->observer_reported_weak_sweep.pop_back();
                                            if (sweep != c->observer_reported_weak.end()) c->observer_reported_weak.erase(sweep);
                                            if (moved != sweep_id && dead_at < c->observer_reported_weak_sweep.size()) {
                                                auto moved_entry = c->observer_reported_weak.find(moved);
                                                if (moved_entry != c->observer_reported_weak.end()) moved_entry->second.sweep_index = dead_at;
                                            }
                                        } else {
                                            ++c->observer_reported_weak_sweep_at;
                                        }
                                    }
                                    JsbayHermesContextOpaque::ObserverWeakEntry weak_entry;
                                    weak_entry.legacy_generation = evicted->second.legacy_generation;
                                    weak_entry.promise = std::make_unique<jsi::WeakObject>(*c->rt, evicted->second.promise.getObject(*c->rt));
                                    if (evicted->second.reason.isObject()) {
                                        weak_entry.reason_weak = std::make_unique<jsi::WeakObject>(*c->rt, evicted->second.reason.getObject(*c->rt));
                                    } else {
                                        weak_entry.reason_strong = std::make_unique<jsi::Value>(*c->rt, evicted->second.reason);
                                    }
                                    c->observer_reported_weak[evict_id] = std::move(weak_entry);
                                    try {
                                        c->observer_reported_weak_sweep.push_back(evict_id);
                                    } catch (...) {
                                        c->observer_reported_weak.erase(evict_id);
                                        throw;
                                    }
                                    c->observer_reported_weak[evict_id].sweep_index = c->observer_reported_weak_sweep.size() - 1;
                                } catch (...) {}
                            }
                            c->observer_reported.erase(evict_id);
                        }
                        if (c->observer_reported_weak.find(item.id) != c->observer_reported_weak.end()) {
                            hermes_forget_weak_sweep_id(c, item.id);
                            c->observer_reported_weak.erase(item.id);
                        }
                        auto order_it = c->observer_reported_order.insert(c->observer_reported_order.end(), item.id);
                        if (c->legacy_rejection_delivery.find(item.id) == c->legacy_rejection_delivery.end()) {
                            hermes_remember_legacy_delivery(c, item.id, 0, &item.promise);
                        }
                        try {
                            c->observer_reported.emplace(
                                item.id,
                                JsbayHermesContextOpaque::ObserverReportedEntry{
                                    jsi::Value(*c->rt, item.promise),
                                    jsi::Value(*c->rt, item.reason),
                                    order_it,
                                });
                        } catch (...) {
                            c->observer_reported_order.erase(order_it);
                            throw;
                        }
                    }
                } catch (...) {}
                hermes_notify_error_observer(c, 1, item.promise, item.reason);
                // An interrupt requested by the observer stops the batch; later candidates stay queued for the next checkpoint.
                if (shouldStopPendingJobDrain(c)) observer_interrupted = true;
            }

            if (tracker_generation != c->rejection_registration_generation) {
                if (observer_interrupted) break;
                continue;
            }

            HermesRejectionTrackerFn callback = c->rejection_fn;
            void *userdata = c->rejection_ud;
            int32_t instance_id = c->rejection_instance_id;

            // Format the reason string only when the legacy string rejection tracker is registered, so a typed-only error observer never triggers guest message/toString getters.
            if (callback) {
                c->tracker_formatting_id = item.id;
                c->tracker_formatting_handled = false;

                std::string reason;
                bool reason_formatted = false;
                try {
                    reason = hermes_rejection_message(*c->rt, item.reason);
                    reason_formatted = true;
                } catch (...) {
                }

                const bool reentrant_handled = c->tracker_formatting_handled;
                c->tracker_formatting_id = JsbayHermesContextOpaque::kTrackerFormattingIdle;
                c->tracker_formatting_handled = false;

                if (tracker_generation != c->rejection_registration_generation ||
                    c->rejection_fn != callback || c->rejection_ud != userdata) {
                    if (observer_interrupted) break;
                    continue;
                }

                constexpr char fallback_reason[] = "Promise rejected";
                std::string reason_str = reason_formatted ? std::move(reason) : std::string(fallback_reason, sizeof(fallback_reason) - 1);

                if (reentrant_handled) {
                    auto reported = c->observer_reported.find(item.id);
                    if (reported != c->observer_reported.end()) {
                        auto promise_val = std::move(reported->second.promise);
                        auto reason_val = std::move(reported->second.reason);
                        c->observer_reported_order.erase(reported->second.order_it);
                        c->observer_reported.erase(reported);
                        if (c->error_observer_fn && observer_generation == c->error_observer_registration_generation) {
                            hermes_notify_error_observer(c, 2, promise_val, reason_val);
                        }
                    } else {
                        auto weak = c->observer_reported_weak.find(item.id);
                        if (weak != c->observer_reported_weak.end()) {
                            jsi::Value promise_val = weak->second.promise ? weak->second.promise->lock(*c->rt) : jsi::Value::undefined();
                            hermes_forget_weak_sweep_id(c, item.id);
                            c->observer_reported_weak.erase(weak);
                            if (!promise_val.isUndefined() && c->error_observer_fn && observer_generation == c->error_observer_registration_generation) {
                                hermes_notify_error_observer(c, 2, promise_val, item.reason);
                            }
                        }
                    }
                    if (tracker_generation != c->rejection_registration_generation ||
                        c->rejection_fn != callback || c->rejection_ud != userdata) {
                        if (observer_interrupted) break;
                        continue;
                    }
                    c->tracker_pending_handled.push_back({item.id, reason_str});
                } else if (item.promise.isObject()) {
                    try {
                        auto obj = item.promise.getObject(*c->rt);
                        obj.setProperty(*c->rt, "_R", jsi::String::createFromUtf8(*c->rt, reason_str));
                    } catch (...) {
                    }
                }

                if (auto reported = c->observer_reported.find(item.id); reported != c->observer_reported.end()) {
                    reported->second.legacy_generation = tracker_generation;
                } else if (auto weak = c->observer_reported_weak.find(item.id); weak != c->observer_reported_weak.end()) {
                    weak->second.legacy_generation = tracker_generation;
                }
                hermes_remember_legacy_delivery(c, item.id, tracker_generation, &item.promise);
                try {
                    callback(instance_id, false, reason_str.data(), reason_str.size(), userdata);
                } catch (...) {
                }
            }
            if (observer_interrupted) break;
        }

        while (!c->tracker_pending_handled.empty()) {
            if (tracker_generation != c->rejection_registration_generation || !c->rejection_fn) break;
            if (shouldStopPendingJobDrain(c)) break;

            auto item = std::move(c->tracker_pending_handled.back());
            c->tracker_pending_handled.pop_back();

            HermesRejectionTrackerFn callback = c->rejection_fn;
            void *userdata = c->rejection_ud;
            int32_t instance_id = c->rejection_instance_id;
            const char *reason_ptr = item.second.data();
            const size_t reason_len = item.second.size();

            try {
                callback(instance_id, true, reason_ptr, reason_len, userdata);
            } catch (...) {
            }
        }
    } catch (...) {
    }
}

void hermes_context_drain_microtasks(JsbayHermesContext *c) {
    if (!c || !c->rt) return;
    if (drainMicrotasksChecked(c)) hermes_flush_pending_rejections(c);
}

extern "C" void hermes_set_host_progress(JsbayHermesContext *ctx, HermesHostProgressFn fn, void *ud) {
    if (!ctx) return;
    ctx->host_progress_fn = fn;
    ctx->host_progress_ud = ud;
}

void hermes_context_pump_host_tasks(JsbayHermesContext *c) {
    if (!c || !c->host_progress_fn) return;
    try {
        c->host_progress_fn(c->host_progress_ud);
    } catch (...) {
    }
}

extern "C" void hermes_report_unhandled_rejection(JsbayHermesContext *ctx, const char *message) {
    if (!ctx || !ctx->rejection_fn) return;
    try {
        ctx->pending_rejections.emplace_back(false, message ? message : "Promise rejected");
    } catch (...) {
    }
}

static bool hermes_rejection_id(const jsi::Value *args, size_t count, uint64_t *id) {
    if (!args || count == 0 || !id || !args[0].isNumber()) return false;
    const double value = args[0].getNumber();
    if (!std::isfinite(value) || value < 0 || value > 9007199254740991.0 || std::floor(value) != value) return false;
    *id = static_cast<uint64_t>(value);
    return true;
}
static void hermes_clear_rejection_registration(JsbayHermesContext *ctx) {
    ctx->rejection_fn = nullptr;
    ctx->rejection_ud = nullptr;
    ++ctx->rejection_registration_generation;
    ctx->pending_rejections.clear();
    ctx->tracker_pending_unhandled.clear();
    ctx->tracker_pending_unhandled_ids.clear();
    ctx->tracker_pending_handled.clear();
    ctx->tracker_formatting_id = JsbayHermesContextOpaque::kTrackerFormattingIdle;
    ctx->tracker_formatting_handled = false;
}

static bool hermes_install_rejection_hook(JsbayHermesContext *ctx);

extern "C" bool hermes_set_error_observer(JsbayHermesContext *ctx, int32_t instance_id,
                                           HermesErrorObserverFn fn, void *ud) {
    if (!ctx || !ctx->rt) return false;
    if (!fn) {
        ctx->error_observer_fn = nullptr;
        ctx->error_observer_ud = nullptr;
        hermes_preserve_legacy_deliveries(ctx);
        ctx->observer_reported.clear();
        ctx->observer_reported_order.clear();
        ctx->observer_reported_weak.clear();
        ctx->observer_reported_weak_sweep.clear();
        ctx->observer_reported_weak_sweep_at = 0;
        ++ctx->error_observer_registration_generation;
        if (!ctx->rejection_fn) {
            ctx->tracker_pending_unhandled.clear();
            ctx->tracker_pending_unhandled_ids.clear();
            ctx->tracker_pending_handled.clear();
            ctx->tracker_formatting_id = JsbayHermesContextOpaque::kTrackerFormattingIdle;
            ctx->tracker_formatting_handled = false;
        }
        return true;
    }
    if (!ctx->rejection_hook_installed && !hermes_install_rejection_hook(ctx)) return false;
    hermes_preserve_legacy_deliveries(ctx);
    ctx->observer_reported.clear();
    ctx->observer_reported_order.clear();
    ctx->observer_reported_weak.clear();
    ctx->observer_reported_weak_sweep.clear();
    ctx->observer_reported_weak_sweep_at = 0;
    ctx->error_observer_fn = fn;
    ctx->error_observer_ud = ud;
    ctx->error_observer_instance_id = instance_id;
    ++ctx->error_observer_registration_generation;
    return true;
}

extern "C" void hermes_report_async_uncaught(JsbayHermesContext *ctx, HermesValue value) {
    if (!ctx || !ctx->rt || !ctx->error_observer_fn) return;
    if (shouldStopPendingJobDrain(ctx)) return;
    try {
        jsi::Value v = value ? jsi::Value(*ctx->rt, *asVal(value)) : jsi::Value::undefined();
        hermes_notify_error_observer(ctx, 0, v, v);
    } catch (...) {
    }
}

extern "C" HermesValue hermes_call_exception(JsbayHermesContext *c, HermesValue fn_val, HermesValue this_val,
                                              const HermesValue *args, size_t argc, char **out_err) {
    if (out_err) *out_err = nullptr;
    HermesOpResult r = hermes_call_result(c, fn_val, this_val, args, argc);
    if (r.exception != nullptr) return r.exception;
    if (r.value) hermes_free_value(c, r.value);
    return nullptr;
}

extern "C" bool hermes_set_rejection_tracker(JsbayHermesContext *ctx, int32_t instance_id,
                                              HermesRejectionTrackerFn fn, void *ud) {
    if (!ctx || !ctx->rt) return false;
    ctx->rejection_fn = fn;
    ctx->rejection_ud = ud;
    ctx->rejection_instance_id = instance_id;
    ++ctx->rejection_registration_generation;
    if (!fn) {
        ctx->pending_rejections.clear();
        ctx->tracker_pending_handled.clear();
        if (!ctx->error_observer_fn) {
            ctx->tracker_pending_unhandled.clear();
            ctx->tracker_pending_unhandled_ids.clear();
        }
        ctx->tracker_formatting_id = JsbayHermesContextOpaque::kTrackerFormattingIdle;
        ctx->tracker_formatting_handled = false;
        return true;
    }
    if (ctx->rejection_hook_installed) return true;
    return hermes_install_rejection_hook(ctx);
}

static bool hermes_install_rejection_hook(JsbayHermesContext *ctx) {
    if (ctx->rejection_hook_installed) return true;

    try {
        auto &rt = *ctx->rt;
        auto hi = rt.global().getProperty(rt, "HermesInternal");
        if (!hi.isObject()) {
            hermes_clear_rejection_registration(ctx);
            return false;
        }
        auto hiObj = hi.getObject(rt);
        // Tracker callbacks enqueue rejection IDs for the existing microtask-drain checkpoint without changing global timer behavior.
        auto enable = hiObj.getProperty(rt, "enablePromiseRejectionTracker");
        if (!enable.isObject() || !enable.getObject(rt).isFunction(rt)) {
            hermes_clear_rejection_registration(ctx);
            return false;
        }
        auto hostUnhandled = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "onUnhandled"), 3,
            [ctx](jsi::Runtime &rt0, const jsi::Value &, const jsi::Value *args,
                  size_t count) -> jsi::Value {
                bool queued = false;
                bool inserted = false;
                uint64_t inserted_id = 0;
                try {
                    uint64_t id = 0;
                    if (!hermes_rejection_id(args, count, &id) || (!ctx->rejection_fn && !ctx->error_observer_fn)) return jsi::Value(false);
                    if (ctx->tracker_pending_unhandled_ids.find(id) == ctx->tracker_pending_unhandled_ids.end()) {
                        if (ctx->tracker_pending_unhandled.size() >= JsbayHermesContextOpaque::kMaxPendingRejections) {
                            const size_t pending_count = ctx->tracker_pending_unhandled.size();
                            for (size_t i = 0; i < pending_count; ++i) {
                                HermesPendingTrackerRejection pending = std::move(ctx->tracker_pending_unhandled.front());
                                ctx->tracker_pending_unhandled.pop_front();
                                if (ctx->tracker_pending_unhandled_ids.find(pending.id) != ctx->tracker_pending_unhandled_ids.end()) {
                                    ctx->tracker_pending_unhandled.push_back(std::move(pending));
                                }
                            }
                        }
                        if (ctx->tracker_pending_unhandled.size() >= JsbayHermesContextOpaque::kMaxPendingRejections) {
                            return jsi::Value(false);
                        }
                        ctx->tracker_pending_unhandled_ids.insert(id);
                        inserted = true;
                        inserted_id = id;
                        ctx->tracker_pending_unhandled.push_back({
                            id,
                            count >= 2 ? jsi::Value(rt0, args[1]) : jsi::Value::undefined(),
                            count >= 3 ? jsi::Value(rt0, args[2]) : jsi::Value::undefined()});
                    }
                    queued = true;
                } catch (...) {
                    if (inserted) {
                        ctx->tracker_pending_unhandled_ids.erase(inserted_id);
                    }
                }
                return jsi::Value(queued);
            });
        auto hostHandled = jsi::Function::createFromHostFunction(
            rt, jsi::PropNameID::forAscii(rt, "onHandled"), 3,
            [ctx](jsi::Runtime &rt0, const jsi::Value &, const jsi::Value *args,
                  size_t count) -> jsi::Value {
                try {
                    uint64_t id = 0;
                    if (!hermes_rejection_id(args, count, &id)) return jsi::Value::undefined();
                    if (ctx->tracker_formatting_id != JsbayHermesContextOpaque::kTrackerFormattingIdle && ctx->tracker_formatting_id == id) {
                        ctx->tracker_formatting_handled = true;
                    } else if (ctx->tracker_pending_unhandled_ids.erase(id) > 0) {
                        // Handled before flush; unhandled record dropped on drain in O(1).
                    } else {
                        bool observer_recorded = false;
                        uint64_t legacy_generation = 0;
                        auto legacy = ctx->legacy_rejection_delivery.find(id);
                        if (legacy != ctx->legacy_rejection_delivery.end()) {
                            observer_recorded = true;
                            legacy_generation = legacy->second.generation;
                            hermes_forget_legacy_delivery(ctx, id);
                        }
                        auto reported = ctx->observer_reported.find(id);
                        if (reported != ctx->observer_reported.end()) {
                            observer_recorded = true;
                            legacy_generation = reported->second.legacy_generation;
                            auto promise_val = std::move(reported->second.promise);
                            auto reason_val = std::move(reported->second.reason);
                            ctx->observer_reported_order.erase(reported->second.order_it);
                            ctx->observer_reported.erase(reported);
                            if (ctx->error_observer_fn) {
                                hermes_notify_error_observer(ctx, 2, promise_val, reason_val);
                            }
                        } else {
                            auto weak = ctx->observer_reported_weak.find(id);
                            if (weak != ctx->observer_reported_weak.end()) {
                                observer_recorded = true;
                                legacy_generation = weak->second.legacy_generation;
                                jsi::Value promise_val = weak->second.promise ? weak->second.promise->lock(rt0) : jsi::Value::undefined();
                                jsi::Value reason_val = jsi::Value::undefined();
                                if (weak->second.reason_weak) reason_val = weak->second.reason_weak->lock(rt0);
                                else if (weak->second.reason_strong) reason_val = jsi::Value(rt0, *weak->second.reason_strong);
                                hermes_forget_weak_sweep_id(ctx, id);
                                ctx->observer_reported_weak.erase(weak);
                                if (!promise_val.isUndefined() && ctx->error_observer_fn) {
                                    hermes_notify_error_observer(ctx, 2, promise_val, reason_val);
                                }
                            }
                        }
                        std::string reason_str;
                        if (count >= 2 && args[1].isString()) {
                            reason_str = args[1].getString(rt0).utf8(rt0);
                        } else {
                            constexpr char fallback_reason[] = "Promise rejected";
                            reason_str.assign(fallback_reason, sizeof(fallback_reason) - 1);
                        }
                        if (ctx->rejection_fn && (!observer_recorded || legacy_generation == ctx->rejection_registration_generation)) {
                            ctx->tracker_pending_handled.push_back({id, std::move(reason_str)});
                        }
                    }
                } catch (...) {
                }
                return jsi::Value::undefined();
            });
        jsi::Object opts(rt);
        opts.setProperty(rt, "allRejections", true);
        opts.setProperty(rt, "reportAfterDrain", true);
        opts.setProperty(rt, "onUnhandled", hostUnhandled);
        opts.setProperty(rt, "onHandled", hostHandled);
        enable.getObject(rt).getFunction(rt).callWithThis(rt, hiObj, opts);
        ctx->rejection_hook_installed = true;
    } catch (...) {
        hermes_clear_rejection_registration(ctx);
        return false;
    }
    return ctx->rejection_hook_installed;
}

// Length-aware property access for interned keys (jsbay_key_t). Keys may contain embedded NUL, so the C-string entry points cannot be reused.
static jsi::PropNameID hermesAtomName(jsi::Runtime &rt, HermesAtom atom) {
    auto &s = *static_cast<std::string *>(atom);
    return jsi::PropNameID::forUtf8(rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
}

static std::optional<jsi::Object> hermesToObjectTarget(JsbayHermesContextOpaque *c, HermesValue obj) {
    auto &rt = *c->rt;
    if (asVal(obj)->isObject()) return asVal(obj)->getObject(rt);
    if (!c->pristine_object) return std::nullopt;
    return c->pristine_object->call(rt, *asVal(obj)).asObject(rt);
}

static bool hermesIsNullish(HermesValue v) {
    return !v || asVal(v)->isUndefined() || asVal(v)->isNull();
}

extern "C" HermesOpResult hermes_get_atom_result(JsbayHermesContext *c, HermesValue obj, HermesAtom atom) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt || !atom) return out;
    try {
        if (hermesIsNullish(obj)) return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        auto target_opt = hermesToObjectTarget(c, obj);
        if (!target_opt) return hopFail(c, makeContextTypeError(c, "Object unavailable"));
        jsi::Object &target = *target_opt;
        // GetV uses the original primitive as the getter receiver; getProperty on the box would pass the box instead.
        if (!asVal(obj)->isObject() && c->pristine_reflect_get) {
            auto &s = *static_cast<std::string *>(atom);
            jsi::String key = jsi::String::createFromUtf8(*c->rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
            return hopOk(c, c->pristine_reflect_get->call(*c->rt, target, key, *asVal(obj)));
        }
        return hopOk(c, target.getProperty(*c->rt, hermesAtomName(*c->rt, atom)));
    } catch (const jsi::JSError &e) {
        try { return hopFail(c, jsi::Value(*c->rt, e.value())); } catch (...) { return out; }
    } catch (...) {
        return out;
    }
}

extern "C" HermesOpResult hermes_set_atom_result(JsbayHermesContext *c, HermesValue obj, HermesAtom atom, HermesValue val) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt || !atom) return out;
    try {
        if (hermesIsNullish(obj)) return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        jsi::Value v = val ? jsi::Value(*c->rt, *asVal(val)) : jsi::Value::undefined();
        if (!asVal(obj)->isObject()) {
            auto target_opt = hermesToObjectTarget(c, obj);
            if (!target_opt || !c->pristine_reflect_set) {
                return hopFail(c, makeContextTypeError(c, "cannot set property of non-object"));
            }
            jsi::Object &target = *target_opt;
            auto &s = *static_cast<std::string *>(atom);
            jsi::String key = jsi::String::createFromUtf8(*c->rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
            jsi::Value ok = c->pristine_reflect_set->call(*c->rt, target, key, v, *asVal(obj));
            if (ok.isBool() && ok.getBool()) return hopOk(c, jsi::Value::undefined());
            return hopFail(c, makeContextTypeError(c, "cannot set property of non-object"));
        }
        asVal(obj)->getObject(*c->rt).setProperty(*c->rt, hermesAtomName(*c->rt, atom), v);
        return hopOk(c, jsi::Value::undefined());
    } catch (const jsi::JSError &e) {
        try { return hopFail(c, jsi::Value(*c->rt, e.value())); } catch (...) { return out; }
    } catch (...) {
        return out;
    }
}

extern "C" HermesBoolOpResult hermes_has_atom_result(JsbayHermesContext *c, HermesValue obj, HermesAtom atom) {
    if (!c || !c->rt || !atom) return hboolOom();
    try {
        if (hermesIsNullish(obj)) return hboolFail(c, makeContextTypeError(c, "cannot use 'in' operator to search for a key in a non-object"));
        if (!asVal(obj)->isObject()) return hboolFail(c, makeContextTypeError(c, "cannot use 'in' operator to search for a key in a non-object"));
        return hboolOk(asVal(obj)->getObject(*c->rt).hasProperty(*c->rt, hermesAtomName(*c->rt, atom)));
    } catch (const jsi::JSError &e) {
        try { return hboolFail(c, jsi::Value(*c->rt, e.value())); } catch (...) { return hboolOom(); }
    } catch (...) {
        return hboolOom();
    }
}

extern "C" HermesBoolOpResult hermes_delete_atom_result(JsbayHermesContext *c, HermesValue obj, HermesAtom atom) {
    if (!c || !c->rt || !atom) return hboolOom();
    try {
        if (hermesIsNullish(obj)) return hboolFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        auto &rt = *c->rt;
        auto target_opt = hermesToObjectTarget(c, obj);
        if (!target_opt) return hboolFail(c, makeContextTypeError(c, "Object unavailable"));
        jsi::Object &target = *target_opt;
        if (!c->pristine_reflect_delete_property) return hboolFail(c, makeContextTypeError(c, "Reflect.deleteProperty unavailable"));
        auto &s = *static_cast<std::string *>(atom);
        jsi::String key = jsi::String::createFromUtf8(rt, reinterpret_cast<const uint8_t *>(s.data()), s.size());
        jsi::Value ok = c->pristine_reflect_delete_property->call(rt, target, key);
        return hboolOk(ok.isBool() && ok.getBool());
    } catch (const jsi::JSError &e) {
        try { return hboolFail(c, jsi::Value(*c->rt, e.value())); } catch (...) { return hboolOom(); }
    } catch (...) {
        return hboolOom();
    }
}

extern "C" HermesOpResult hermes_get_index_result(JsbayHermesContext *c, HermesValue obj, uint32_t index) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    try {
        if (hermesIsNullish(obj)) return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        auto &rt = *c->rt;
        auto target_opt = hermesToObjectTarget(c, obj);
        if (!target_opt) return hopFail(c, makeContextTypeError(c, "Object unavailable"));
        jsi::Object &target = *target_opt;
        if (!asVal(obj)->isObject() && c->pristine_reflect_get) {
            jsi::String key = jsi::String::createFromAscii(rt, std::to_string(index));
            return hopOk(c, c->pristine_reflect_get->call(rt, target, key, *asVal(obj)));
        }
        if (target.isArray(rt)) {
            auto arr = target.getArray(rt);
            if (index < arr.size(rt)) return hopOk(c, arr.getValueAtIndex(rt, index));
        }
        return hopOk(c, target.getProperty(rt, std::to_string(index).c_str()));
    } catch (const jsi::JSError &e) {
        try { return hopFail(c, jsi::Value(*c->rt, e.value())); } catch (...) { return out; }
    } catch (...) {
        return out;
    }
}

extern "C" HermesOpResult hermes_set_index_result(JsbayHermesContext *c, HermesValue obj, uint32_t index, HermesValue val) {
    HermesOpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    try {
        if (hermesIsNullish(obj)) return hopFail(c, makeContextTypeError(c, "Cannot convert undefined or null to object"));
        auto &rt = *c->rt;
        jsi::Value v = val ? jsi::Value(rt, *asVal(val)) : jsi::Value::undefined();
        if (!asVal(obj)->isObject()) {
            auto target_opt = hermesToObjectTarget(c, obj);
            if (!target_opt || !c->pristine_reflect_set) {
                return hopFail(c, makeContextTypeError(c, "cannot set property of non-object"));
            }
            jsi::Object &target = *target_opt;
            jsi::String key = jsi::String::createFromAscii(rt, std::to_string(index));
            jsi::Value ok = c->pristine_reflect_set->call(rt, target, key, v, *asVal(obj));
            if (ok.isBool() && ok.getBool()) return hopOk(c, jsi::Value::undefined());
            return hopFail(c, makeContextTypeError(c, "cannot set property of non-object"));
        }
        auto o = asVal(obj)->getObject(rt);
        // jsi::Array::setValueAtIndex throws when index >= length; ordinary indexed assignment grows the array.
        o.setProperty(rt, std::to_string(index).c_str(), v);
        return hopOk(c, jsi::Value::undefined());
    } catch (const jsi::JSError &e) {
        try { return hopFail(c, jsi::Value(*c->rt, e.value())); } catch (...) { return out; }
    } catch (...) {
        return out;
    }
}

// Copy the UTF-8 form of a string Value into dst. Returns 0 on success, 2 when dst is missing or too small (out_len still reports the length), 6 on allocation failure, -1 when v is not a string.
extern "C" int hermes_string_copy_utf8_into(JsbayHermesContext *c, HermesValue v, uint8_t *dst, size_t capacity, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || !v) return -1;
    try {
        if (!asVal(v)->isString()) return -1;
        std::string s = asVal(v)->getString(*c->rt).utf8(*c->rt);
        if (out_len) *out_len = s.size();
        if (!dst || capacity < s.size()) return 2;
        if (!s.empty()) std::memcpy(dst, s.data(), s.size());
        return 0;
    } catch (...) {
        return 6;
    }
}
