#include "v8_bridge.h"
#include "v8_compat.h"

#include <libplatform/libplatform.h>
#include <v8.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <string>
#include <thread>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace {

std::once_flag g_v8_init_once;
v8::Platform *g_v8_platform = nullptr;
bool g_v8_init_ok = false;
bool g_v8_init_config_failed = false;

bool ensureV8Initialized() {
    std::call_once(g_v8_init_once, []() {
#ifdef JSBAY_V8_ICU_DATA_PATH
        const char *compiled_path = JSBAY_V8_ICU_DATA_PATH;
#else
        const char *compiled_path = nullptr;
#endif
        if (!v8compat::initializeICU(compiled_path)) {
            g_v8_init_ok = false;
            g_v8_init_config_failed = true;
            return;
        }
        g_v8_platform = v8::platform::NewDefaultPlatform().release();
        if (!g_v8_platform) {
            g_v8_init_ok = false;
            return;
        }
        v8::V8::InitializePlatform(g_v8_platform);
        v8::V8::Initialize();
        g_v8_init_ok = true;
    });
    return g_v8_init_ok;
}

enum : uint32_t {
    kFlagUndefined = 1u << 0,
    kFlagBool = 1u << 1,
    kFlagNumber = 1u << 2,
    kFlagString = 1u << 3,
    kFlagSymbol = 1u << 4,
    kFlagObject = 1u << 5,
    kFlagBigInt = 1u << 6,
    kFlagLazyPrimitive = 1u << 7,
    kFlagBorrowedLocal = 1u << 8,
    kFlagStackBorrowed = 1u << 9,
    kFlagWeakBorrowed = 1u << 10,
};

int kNullSentinelStorage = 0;
int kUndefinedSentinelStorage = 0;
int kFalseSentinelStorage = 0;
int kTrueSentinelStorage = 0;
constexpr V8Value kNullSentinel = &kNullSentinelStorage;
constexpr V8Value kUndefinedSentinel = &kUndefinedSentinelStorage;
constexpr V8Value kFalseSentinel = &kFalseSentinelStorage;
constexpr V8Value kTrueSentinel = &kTrueSentinelStorage;

template <typename T, size_t StackCap = 8>
struct ArgStorage {
    T stack[StackCap];
    std::unique_ptr<T[]> heap;
    T *data = stack;

    bool reserve(size_t count) noexcept {
        if (count <= StackCap) return true;
        if (count > static_cast<size_t>(std::numeric_limits<int>::max())) return false;
        heap.reset(new (std::nothrow) T[count]);
        if (!heap) return false;
        data = heap.get();
        return true;
    }
};

inline bool isPrimitiveSentinel(V8Value v) {
    return v == nullptr || v == kNullSentinel || v == kUndefinedSentinel || v == kFalseSentinel || v == kTrueSentinel;
}

inline bool isUndefinedLike(V8Value v) {
    return v == nullptr || v == kUndefinedSentinel;
}

inline int32_t jsDoubleToInt32(double d) {
    if (d >= -2147483648.0 && d < 2147483648.0) return static_cast<int32_t>(d);
    if (!std::isfinite(d) || d == 0.0) return 0;
    constexpr double kTwo32 = 4294967296.0;
    double rem = std::fmod(std::trunc(d), kTwo32);
    if (rem < 0.0) rem += kTwo32;
    return static_cast<int32_t>(static_cast<uint32_t>(rem));
}

struct WeakNode;

struct V8ValBox {
    v8::Isolate *isolate = nullptr;
    v8::Global<v8::Value> global;
    v8::Local<v8::Value> borrowed_local;
    double num_val = 0.0;
    std::atomic<uint32_t> refcount{1};
    uint32_t flags = 0;
    JsbayV8Context *owner_ctx = nullptr;
    V8ValBox *prev = nullptr;
    V8ValBox *next = nullptr;
    bool unlinked = false;
    WeakNode *borrowed_weak = nullptr;
};

struct TlsBoxPool {
    V8ValBox *head = nullptr;
    size_t count = 0;
    static constexpr size_t kMaxCached = 64;

    ~TlsBoxPool() {
        while (V8ValBox *b = head) {
            head = b->next;
            delete b;
        }
    }
};

inline thread_local TlsBoxPool tls_box_pool;
inline thread_local JsbayV8Context *tls_entered_ctx = nullptr;
inline thread_local v8::Isolate *tls_entered_isolate = nullptr;

inline V8ValBox *allocBox() {
    if (V8ValBox *b = tls_box_pool.head) {
        tls_box_pool.head = b->next;
        tls_box_pool.count -= 1;
        b->isolate = nullptr;
        b->borrowed_local.Clear();
        b->num_val = 0.0;
        b->refcount.store(1, std::memory_order_relaxed);
        b->flags = 0;
        b->owner_ctx = nullptr;
        b->prev = nullptr;
        b->next = nullptr;
        b->unlinked = false;
        b->borrowed_weak = nullptr;
        return b;
    }
    return new (std::nothrow) V8ValBox();
}

inline void freeBoxToPool(V8ValBox *b) {
    if (!b) return;
    if (tls_box_pool.count < TlsBoxPool::kMaxCached) {
        b->owner_ctx = nullptr;
        b->isolate = nullptr;
        b->borrowed_local.Clear();
        b->prev = nullptr;
        b->next = tls_box_pool.head;
        tls_box_pool.head = b;
        tls_box_pool.count += 1;
        return;
    }
    delete b;
}

struct WeakNode {
    v8::Global<v8::Value> weak;
    JsbayV8Context *ctx = nullptr;
    void *user_data = nullptr;
    void (*fn)(void *) = nullptr;
    bool fired = false;
    WeakNode *prev = nullptr;
    WeakNode *next = nullptr;
    V8ValBox *borrowed = nullptr;

    ~WeakNode() { delete borrowed; }
};

struct ExternalBox {
    void *ptr = nullptr;
    V8ExternalFinalizer fin = nullptr;
    JsbayV8Context *ctx = nullptr;
    v8::Global<v8::Object> holder;
    bool fired = false;
    ExternalBox *prev = nullptr;
    ExternalBox *next = nullptr;
};

struct NativeFnBox {
    JsbayV8Context *ctx = nullptr;
    V8NativeFn fn = nullptr;
    V8F64HostFn f64_fn = nullptr;
    V8LocalHostFn local_fn = nullptr;
    V8AbortMsgFn abort_fn = nullptr;
    void *abort_ctx = nullptr;
    void *user_data = nullptr;
    V8NativeDataFree free_ud = nullptr;
    v8::Global<v8::Function> fn_ref;
    bool fired = false;
    NativeFnBox *prev = nullptr;
    NativeFnBox *next = nullptr;
};

struct V8KeyBox {
    JsbayV8Context *ctx = nullptr;
    v8::Global<v8::String> key;
    V8KeyBox *prev = nullptr;
    V8KeyBox *next = nullptr;
};

struct HostObjBox {
    JsbayV8Context *ctx = nullptr;
    int32_t instance_id = 0;
    void *user_data = nullptr;
    V8HostGetFn get_fn = nullptr;
    V8HostSetFn set_fn = nullptr;
    V8HostNamesFn names_fn = nullptr;
    V8HostFinalizeFn finalize_fn = nullptr;
    v8::Global<v8::Object> obj_ref;
    bool fired = false;
    HostObjBox *prev = nullptr;
    HostObjBox *next = nullptr;
};

struct NativeHandleBox {
    JsbayV8Context *ctx = nullptr;
    void *handle_data = nullptr;
    V8NativeFn call_fn = nullptr;
    V8NhFinalize finalize_fn = nullptr;
    v8::Global<v8::Object> obj_ref;
    bool fired = false;
    NativeHandleBox *prev = nullptr;
    NativeHandleBox *next = nullptr;
};

struct ResolverHold {
    JsbayV8Context *ctx = nullptr;
    v8::Global<v8::Object> holder;
    v8::Global<v8::Promise::Resolver> res;
    ResolverHold *prev = nullptr;
    ResolverHold *next = nullptr;
};

struct DynamicImportHold {
    JsbayV8Context *ctx = nullptr;
    v8::Global<v8::Promise::Resolver> resolver;
    v8::Global<v8::Module> mod;
    v8::Global<v8::External> token;
    bool settled = false;
    DynamicImportHold *prev = nullptr;
    DynamicImportHold *next = nullptr;
};

struct IdentityNode {
    JsbayV8Context *ctx = nullptr;
    int hash = 0;
    uint64_t id = 0;
    v8::Global<v8::Object> ref;
};

struct ReportedRejectionNode {
    JsbayV8Context *ctx = nullptr;
    v8::Global<v8::Promise> promise;
};

struct LoadedModule {
    std::string canonical_id;
    v8::Global<v8::Module> mod;
};

struct FailedModule {
    std::string message;
    v8::Global<v8::Value> exception;
};

char *dupCStrLen(const char *s, size_t len) {
    char *out = static_cast<char *>(std::malloc(len + 1));
    if (!out) return nullptr;
    if (len > 0 && s) std::memcpy(out, s, len);
    out[len] = '\0';
    return out;
}

char *dupCppString(const std::string &s) {
    return dupCStrLen(s.data(), s.size());
}

char *dupV8StringUtf8(v8::Isolate *isolate, v8::Local<v8::String> str, size_t *out_len = nullptr) {
    if (out_len) *out_len = 0;
    if (str.IsEmpty()) return nullptr;
    const size_t utf8_len = v8compat::stringUtf8Length(isolate, str);
    char *buf = static_cast<char *>(std::malloc(utf8_len + 1));
    if (!buf) return nullptr;
    if (utf8_len > 0) {
        v8compat::stringWriteUtf8(isolate, str, buf, utf8_len, true);
    }
    buf[utf8_len] = '\0';
    if (out_len) *out_len = utf8_len;
    return buf;
}

bool tryNewV8String(v8::Isolate *isolate, const char *utf8, size_t len, v8::Local<v8::String> *out) {
    if (!out) return false;
    if (len == 0) {
        *out = v8::String::Empty(isolate);
        return true;
    }
    if (!utf8 || len > static_cast<size_t>(v8::String::kMaxLength)) return false;
    return v8::String::NewFromUtf8(isolate, utf8, v8::NewStringType::kNormal, static_cast<int>(len)).ToLocal(out);
}

v8::Local<v8::String> newV8String(v8::Isolate *isolate, const char *utf8, size_t len) {
    v8::Local<v8::String> out;
    if (tryNewV8String(isolate, utf8, len, &out)) {
        return out;
    }
    return v8::String::Empty(isolate);
}

std::string v8ToStdString(v8::Isolate *isolate, v8::Local<v8::Value> val) {
    if (val.IsEmpty()) return "";
    v8::HandleScope hs(isolate);
    if (val->IsString()) {
        v8::Local<v8::String> str = val.As<v8::String>();
        const size_t utf8_len = v8compat::stringUtf8Length(isolate, str);
        std::string out(utf8_len, '\0');
        if (utf8_len > 0) {
            v8compat::stringWriteUtf8(isolate, str, out.data(), utf8_len, true);
        }
        return out;
    }
    v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
    v8::TryCatch tc(isolate);
    if (val->IsSymbol()) {
        v8::Local<v8::String> desc;
        if (!val.As<v8::Symbol>()->ToDetailString(ctx).ToLocal(&desc)) return "Symbol()";
        return v8ToStdString(isolate, desc);
    }
    v8::Local<v8::String> s;
    if (!val->ToString(ctx).ToLocal(&s)) {
        return "";
    }
    return v8ToStdString(isolate, s);
}

}  // namespace

struct V8RootIdentity {
    v8::Global<v8::Value> ref;
    JsbayV8Context *ctx = nullptr;
    V8RootIdentity *prev = nullptr;
    V8RootIdentity *next = nullptr;
};

struct JsbayV8Runtime {
    v8::ArrayBuffer::Allocator *allocator = nullptr;
    v8::Isolate *isolate = nullptr;
    v8::Global<v8::Private> external_tag;
    v8::Global<v8::Private> native_handle_tag;
    v8::Global<v8::Private> host_obj_tag;
    std::atomic<uint64_t> last_allocated_bytes{0};
    std::atomic<uint64_t> last_heap_size{0};
    std::atomic<bool> terminate_requested{false};
    std::mutex terminate_mu;
    std::mutex active_inspector_mu;
    JsbayV8Inspector *active_inspector = nullptr;
    std::mutex watchdog_mu;
    std::condition_variable watchdog_cv;
    std::thread watchdog_thread;
    bool watchdog_started = false;
    bool watchdog_stop = false;
    bool deadline_armed = false;
    uint64_t deadline_seq = 0;
    uint64_t cancelled_seq = 0;
    std::chrono::steady_clock::time_point deadline_tp{};
    bool sample_active = false;
    int32_t sample_instance_id = -1;
    V8SampleCb sample_cb = nullptr;
};

struct JsbayV8Context {
    JsbayV8Runtime *rt = nullptr;
    v8::Global<v8::Context> context;
    v8::Global<v8::Function> pristine_stringify;
    v8::Global<v8::Function> pristine_parse;
    v8::Global<v8::Function> pristine_object_keys;
    // Pristine Reflect.set captured at context creation: strict [[Set]] that keeps a primitive receiver as the setter's this (ignore page-replaced Reflect).
    v8::Global<v8::Function> pristine_reflect_set;
    v8::Global<v8::Object> pristine_v8_console;
    v8::Global<v8::Function> pristine_ta_includes;
    v8::Global<v8::Function> pristine_dv_byte_length;
    v8::Global<v8::Function> pristine_function_bind;
    v8::Global<v8::ObjectTemplate> tmpl_internal1;
    v8::Global<v8::ObjectTemplate> tmpl_host_obj;
    void *opaque = nullptr;
    JsbayV8Inspector *inspector = nullptr;
    void (*console_forward)(JsbayV8Inspector *, JsbayV8Context *, const V8Value *, size_t, int) = nullptr;

    std::mutex box_mu;
    V8ValBox *boxes_head = nullptr;
    V8KeyBox *keys_head = nullptr;
    WeakNode *weak_head = nullptr;
    WeakNode *weak_ref_head = nullptr;
    V8RootIdentity *root_id_head = nullptr;
    ExternalBox *ext_head = nullptr;
    NativeFnBox *fn_head = nullptr;
    HostObjBox *host_head = nullptr;
    NativeHandleBox *nh_head = nullptr;
    ResolverHold *resolver_head = nullptr;
    DynamicImportHold *dyn_import_head = nullptr;

    struct PendingRejection {
        v8::Global<v8::Promise> promise;
        std::string reason;
        bool handled = false;
    };
    std::mutex rejection_mu;
    V8RejectionTrackerFn rejection_fn = nullptr;
    int32_t rejection_instance_id = 0;
    void *rejection_ud = nullptr;
    uint64_t rejection_generation = 0;
    std::vector<PendingRejection> pending_rejections;
    std::vector<ReportedRejectionNode *> reported_rejections;

    std::unordered_map<int, std::vector<IdentityNode *>> identity_buckets;
    uint64_t next_identity = 1;

    bool suspend_exited_isolate = false;
    std::optional<v8::Unlocker> suspend_unlocker;
    JsbayV8Context *suspend_saved_ctx = nullptr;
    v8::Isolate *suspend_saved_isolate = nullptr;

    int native_call_depth = 0;
    bool has_pending_throw = false;
    v8::Global<v8::Value> pending_throw_value;
    std::string pending_throw_msg;
    const char *pending_throw_static_msg = nullptr;

    void *mod_user_data = nullptr;
    V8ModResolveFn mod_resolve = nullptr;
    V8ModLoadFn mod_load = nullptr;
    V8ModFreeResolvedFn mod_free_resolved = nullptr;
    std::vector<LoadedModule> loaded_modules;
    std::unordered_map<std::string, FailedModule> failed_modules;
};

namespace {

template <typename Node>
void linkNode(Node *&head, Node *node) {
    node->prev = nullptr;
    node->next = head;
    if (head) head->prev = node;
    head = node;
}

template <typename Node>
void unlinkNode(Node *&head, Node *node) {
    if (node->prev) node->prev->next = node->next;
    else head = node->next;
    if (node->next) node->next->prev = node->prev;
    node->prev = nullptr;
    node->next = nullptr;
}

struct TlsGuard {
    JsbayV8Context *prev_ctx;
    v8::Isolate *prev_isolate;
    TlsGuard(JsbayV8Context *next_ctx, v8::Isolate *next_isolate)
        : prev_ctx(tls_entered_ctx), prev_isolate(tls_entered_isolate) {
        tls_entered_ctx = next_ctx;
        tls_entered_isolate = next_isolate;
    }
    ~TlsGuard() {
        tls_entered_ctx = prev_ctx;
        tls_entered_isolate = prev_isolate;
    }
};

struct ScopeGuard {
    v8::Isolate *isolate;
    TlsGuard tls;
    std::optional<v8::Locker> locker;
    std::optional<v8::Isolate::Scope> isolate_scope;
    std::optional<v8::HandleScope> handle_scope;
    std::optional<v8::Context::Scope> context_scope;

    explicit ScopeGuard(JsbayV8Context *c)
        : isolate(c->rt->isolate),
          tls(c, c->rt->isolate) {
        const bool same_isolate = (tls.prev_isolate == isolate);
        const bool same_ctx = (tls.prev_ctx == c);
        if (!same_isolate) {
            locker.emplace(isolate);
            isolate_scope.emplace(isolate);
        }
        handle_scope.emplace(isolate);
        if (!same_ctx) {
            context_scope.emplace(c->context.Get(isolate));
        }
    }
};

inline uint32_t valueTypeFlags(v8::Local<v8::Value> val) {
    uint32_t flags = 0;
    if (val->IsUndefined()) flags |= kFlagUndefined;
    else if (val->IsBoolean()) flags |= kFlagBool;
    else if (val->IsNumber()) flags |= kFlagNumber;
    else if (val->IsString()) flags |= kFlagString;
    else if (val->IsSymbol()) flags |= kFlagSymbol;
    else if (val->IsObject()) flags |= kFlagObject;
    else if (val->IsBigInt()) flags |= kFlagBigInt;
    return flags;
}

inline V8Value makeLazyNumberBox(JsbayV8Context *c, double num) {
    V8ValBox *box = allocBox();
    if (!box) return nullptr;
    box->isolate = c->rt->isolate;
    box->num_val = num;
    box->flags = kFlagNumber | kFlagLazyPrimitive;
    box->owner_ctx = c;
    box->unlinked = true;
    return box;
}

V8Value retainLocal(JsbayV8Context *c, v8::Local<v8::Value> val) {
    if (!c || val.IsEmpty()) return nullptr;
    if (val->IsUndefined()) return kUndefinedSentinel;
    if (val->IsNull()) return kNullSentinel;
    if (val->IsBoolean()) return val->IsTrue() ? kTrueSentinel : kFalseSentinel;
    if (val->IsNumber()) return makeLazyNumberBox(c, val.As<v8::Number>()->Value());

    V8ValBox *box = allocBox();
    if (!box) return nullptr;
    box->isolate = c->rt->isolate;
    box->global.Reset(c->rt->isolate, val);
    box->flags = valueTypeFlags(val);
    box->owner_ctx = c;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->boxes_head, box);
    }
    return box;
}

inline V8Value borrowLocal(JsbayV8Context *c, v8::Local<v8::Value> val) {
    if (!c || val.IsEmpty()) return nullptr;
    if (val->IsUndefined()) return kUndefinedSentinel;
    if (val->IsNull()) return kNullSentinel;
    if (val->IsBoolean()) return val->IsTrue() ? kTrueSentinel : kFalseSentinel;
    if (val->IsNumber()) return makeLazyNumberBox(c, val.As<v8::Number>()->Value());

    V8ValBox *box = allocBox();
    if (!box) return nullptr;
    box->isolate = c->rt->isolate;
    box->borrowed_local = val;
    box->flags = valueTypeFlags(val) | kFlagBorrowedLocal;
    box->owner_ctx = c;
    box->unlinked = true;
    return box;
}

inline void releaseBorrowedValue(JsbayV8Context *c, V8Value v) {
    if (isPrimitiveSentinel(v)) return;
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagBorrowedLocal) != 0 && box->refcount.load(std::memory_order_relaxed) == 1) {
        freeBoxToPool(box);
        return;
    }
    v8_free_value(c, v);
}

v8::Local<v8::Value> toLocal(JsbayV8Context *c, V8Value v) {
    v8::Isolate *isolate = c->rt->isolate;
    if (isUndefinedLike(v)) return v8::Undefined(isolate);
    if (v == kNullSentinel) return v8::Null(isolate);
    if (v == kFalseSentinel) return v8::False(isolate);
    if (v == kTrueSentinel) return v8::True(isolate);
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagWeakBorrowed) != 0) {
        WeakNode *node = box->borrowed_weak;
        if (!node || !node->ctx || node->fired || node->weak.IsEmpty()) return v8::Undefined(isolate);
        return node->weak.Get(isolate);
    }
    if ((box->flags & kFlagBorrowedLocal) != 0) return box->borrowed_local;
    if ((box->flags & kFlagLazyPrimitive) != 0) return v8::Number::New(isolate, box->num_val);
    if (box->unlinked || box->global.IsEmpty()) return v8::Undefined(isolate);
    return box->global.Get(isolate);
}

inline v8::Local<v8::Value> bridgeValToV8Local(v8::Isolate *isolate, JsbayV8Context *c, const V8LocalValueC &bv) {
    switch (bv.kind) {
        case 0: return toLocal(c, reinterpret_cast<V8Value>(static_cast<uintptr_t>(bv.payload)));
        case 1: return v8::Undefined(isolate);
        case 2: return v8::Null(isolate);
        case 3: return bv.payload ? v8::True(isolate) : v8::False(isolate);
        case 4: {
            double d = 0.0;
            std::memcpy(&d, &bv.payload, sizeof(d));
            return v8::Number::New(isolate, d);
        }
        case 5: return v8::Integer::New(isolate, static_cast<int32_t>(static_cast<uint32_t>(bv.payload)));
        default: return v8::Undefined(isolate);
    }
}

inline V8LocalValueC v8LocalToBridgeResult(JsbayV8Context *c, v8::Local<v8::Value> lv, uint8_t status) {
    V8LocalValueC out{};
    out.status = status;
    if (lv.IsEmpty() || lv->IsUndefined()) {
        out.kind = 1;
        return out;
    }
    if (lv->IsNull()) {
        out.kind = 2;
        return out;
    }
    if (lv->IsBoolean()) {
        out.kind = 3;
        out.payload = lv->IsTrue() ? 1u : 0u;
        return out;
    }
    if (lv->IsNumber()) {
        double d = lv.As<v8::Number>()->Value();
        uint64_t bits = 0;
        std::memcpy(&bits, &d, sizeof(bits));
        out.kind = 4;
        out.payload = bits;
        return out;
    }
    V8Value h = retainLocal(c, lv);
    if (!h) {
        out.status = 2;
        return out;
    }
    out.kind = 0;
    out.payload = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(h));
    out.type_kind = lv->IsString() ? 1 : (lv->IsObject() ? 2 : 0);
    return out;
}

inline V8LocalValueC initStackBridgeVal(JsbayV8Context *c, v8::Isolate *isolate, v8::Local<v8::Value> lv, V8ValBox *stack_box) {
    V8LocalValueC out{};
    if (lv.IsEmpty() || lv->IsUndefined()) {
        out.kind = 1;
        return out;
    }
    if (lv->IsNull()) {
        out.kind = 2;
        return out;
    }
    if (lv->IsBoolean()) {
        out.kind = 3;
        out.payload = lv->IsTrue() ? 1u : 0u;
        return out;
    }
    if (lv->IsNumber()) {
        double d = lv.As<v8::Number>()->Value();
        uint64_t bits = 0;
        std::memcpy(&bits, &d, sizeof(bits));
        out.kind = 4;
        out.payload = bits;
        return out;
    }
    stack_box->isolate = isolate;
    stack_box->borrowed_local = lv;
    stack_box->flags = valueTypeFlags(lv) | kFlagBorrowedLocal | kFlagStackBorrowed;
    stack_box->owner_ctx = c;
    stack_box->unlinked = true;
    out.kind = 0;
    out.payload = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(stack_box));
    out.type_kind = lv->IsString() ? 1 : (lv->IsObject() ? 2 : 0);
    return out;
}

v8::Local<v8::ObjectTemplate> getInternal1Template(JsbayV8Context *c) {
    v8::Isolate *isolate = c->rt->isolate;
    if (!c->tmpl_internal1.IsEmpty()) return c->tmpl_internal1.Get(isolate);
    v8::Local<v8::ObjectTemplate> tmpl = v8::ObjectTemplate::New(isolate);
    tmpl->SetInternalFieldCount(1);
    c->tmpl_internal1.Reset(isolate, tmpl);
    return tmpl;
}

void queryHeapStats(JsbayV8Runtime *rt, uint64_t *out_allocated, uint64_t *out_heap, uint64_t *out_malloc) {
    if (!rt || !rt->isolate) {
        if (out_allocated) *out_allocated = 0;
        if (out_heap) *out_heap = 0;
        if (out_malloc) *out_malloc = 0;
        return;
    }
    std::optional<v8::Locker> locker;
    std::optional<v8::Isolate::Scope> iscope;
    if (tls_entered_isolate != rt->isolate) {
        locker.emplace(rt->isolate);
        iscope.emplace(rt->isolate);
    }
    v8::HeapStatistics stats;
    rt->isolate->GetHeapStatistics(&stats);
    const uint64_t used = static_cast<uint64_t>(stats.used_heap_size());
    const uint64_t total = static_cast<uint64_t>(stats.total_heap_size());
    const uint64_t ext = static_cast<uint64_t>(stats.external_memory() + stats.malloced_memory());
    rt->last_allocated_bytes.store(used, std::memory_order_relaxed);
    rt->last_heap_size.store(total, std::memory_order_relaxed);
    if (out_allocated) *out_allocated = used;
    if (out_heap) *out_heap = total;
    if (out_malloc) *out_malloc = ext;
}

std::string formatTryCatch(JsbayV8Context *c, v8::TryCatch &tc, const char *fallback_file) {
    v8::Isolate *isolate = c->rt->isolate;
    if (tc.HasTerminated()) {
        return "Script execution terminated";
    }
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    std::string exc_str;
    if (!tc.Exception().IsEmpty()) {
        exc_str = v8ToStdString(isolate, tc.Exception());
    }
    if (exc_str.empty()) exc_str = "Error";
    v8::Local<v8::Value> stack;
    if (tc.StackTrace(ctx).ToLocal(&stack) && stack->IsString()) {
        std::string st = v8ToStdString(isolate, stack);
        if (!st.empty()) {
            return st;
        }
    }
    v8::Local<v8::Message> msg = tc.Message();
    if (!msg.IsEmpty()) {
        std::string res_name = v8ToStdString(isolate, msg->GetScriptOrigin().ResourceName());
        int line = 0;
        if (msg->GetLineNumber(ctx).To(&line) && !res_name.empty()) {
            return exc_str + " (" + res_name + ":" + std::to_string(line) + ")";
        }
        if (!res_name.empty()) {
            return exc_str + " (" + res_name + ")";
        }
    }
    if (fallback_file && fallback_file[0] != '\0' && exc_str.find(fallback_file) == std::string::npos) {
        return exc_str + "\n" + fallback_file;
    }
    return exc_str;
}

void promiseRejectCallback(v8::PromiseRejectMessage message) {
    v8::Isolate *isolate = v8::Isolate::GetCurrent();
    if (!isolate) return;
    v8::HandleScope hs(isolate);
    v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
    if (ctx.IsEmpty()) return;
    auto *c = v8compat::getEmbedderPointer<JsbayV8Context>(ctx, isolate, 1);
    if (!c) return;
    {
        std::lock_guard<std::mutex> lock(c->rejection_mu);
        if (!c->rejection_fn) return;
    }
    v8::Local<v8::Promise> prom = message.GetPromise();
    if (prom.IsEmpty()) return;
    const v8::PromiseRejectEvent ev = message.GetEvent();
    if (ev == v8::kPromiseRejectWithNoHandler) {
        for (const auto &entry : c->pending_rejections) {
            if (!entry.handled && !entry.promise.IsEmpty() && entry.promise.Get(isolate) == prom) {
                return;
            }
        }
        // Register the pending entry before coercing the reason so a reentrant `.catch()` during `toString()` finds and cancels it instead of losing the handle event.
        try {
            JsbayV8Context::PendingRejection rec;
            rec.promise.Reset(isolate, prom);
            rec.handled = false;
            c->pending_rejections.push_back(std::move(rec));
            const std::string reason = v8ToStdString(isolate, message.GetValue());
            for (auto &entry : c->pending_rejections) {
                if (!entry.handled && !entry.promise.IsEmpty() && entry.promise.Get(isolate) == prom) {
                    entry.reason = reason;
                    break;
                }
            }
        } catch (...) {
        }
    } else if (ev == v8::kPromiseHandlerAddedAfterReject) {
        try {
            for (auto it = c->pending_rejections.begin(); it != c->pending_rejections.end(); ++it) {
                if (!it->handled && !it->promise.IsEmpty() && it->promise.Get(isolate) == prom) {
                    it->promise.Reset();
                    c->pending_rejections.erase(it);
                    return;
                }
            }
            std::lock_guard<std::mutex> lock(c->rejection_mu);
            for (auto it = c->reported_rejections.begin(); it != c->reported_rejections.end(); ++it) {
                ReportedRejectionNode *rn = *it;
                if (rn && !rn->promise.IsEmpty() && rn->promise.Get(isolate) == prom) {
                    rn->ctx = nullptr;
                    rn->promise.Reset();
                    delete rn;
                    c->reported_rejections.erase(it);
                    JsbayV8Context::PendingRejection rec;
                    rec.handled = true;
                    c->pending_rejections.push_back(std::move(rec));
                    return;
                }
            }
        } catch (...) {
        }
    }
}

void reportedRejectionWeakCallback(const v8::WeakCallbackInfo<ReportedRejectionNode> &data) {
    ReportedRejectionNode *rn = data.GetParameter();
    rn->promise.Reset();
    if (rn->ctx) {
        std::lock_guard<std::mutex> lock(rn->ctx->rejection_mu);
        auto &vec = rn->ctx->reported_rejections;
        vec.erase(std::remove(vec.begin(), vec.end(), rn), vec.end());
        rn->ctx = nullptr;
    }
    delete rn;
}

void flushPendingRejections(JsbayV8Context *c) {
    if (!c || !c->rt || !c->rt->isolate) return;
    v8::Isolate *isolate = c->rt->isolate;
    if (c->pending_rejections.empty()) return;
    uint64_t reg_gen = 0;
    {
        std::lock_guard<std::mutex> lock(c->rejection_mu);
        if (!c->rejection_fn) {
            for (auto &e : c->pending_rejections) e.promise.Reset();
            c->pending_rejections.clear();
            return;
        }
        reg_gen = c->rejection_generation;
    }
    // Pop one item at a time so remaining pending entries stay searchable if an earlier callback re-enters JS and handles a sibling promise.
    while (!c->pending_rejections.empty()) {
        JsbayV8Context::PendingRejection item = std::move(c->pending_rejections.front());
        c->pending_rejections.erase(c->pending_rejections.begin());
        V8RejectionTrackerFn fn = nullptr;
        int32_t instance_id = 0;
        void *ud = nullptr;
        bool active = false;
        {
            std::lock_guard<std::mutex> lock(c->rejection_mu);
            if (c->rejection_generation == reg_gen && c->rejection_fn) {
                fn = c->rejection_fn;
                instance_id = c->rejection_instance_id;
                ud = c->rejection_ud;
                active = true;
                if (!item.handled && !item.promise.IsEmpty()) {
                    auto *rn = new (std::nothrow) ReportedRejectionNode();
                    if (rn) {
                        rn->ctx = c;
                        rn->promise.Reset(isolate, item.promise.Get(isolate));
                        rn->promise.SetWeak(rn, reportedRejectionWeakCallback, v8::WeakCallbackType::kParameter);
                        try {
                            c->reported_rejections.push_back(rn);
                        } catch (...) {
                            rn->ctx = nullptr;
                            rn->promise.Reset();
                            delete rn;
                        }
                    }
                }
            }
        }
        item.promise.Reset();
        if (!active) {
            for (auto &leftover : c->pending_rejections) leftover.promise.Reset();
            c->pending_rejections.clear();
            break;
        }
        fn(instance_id, item.handled, item.reason.data(), item.reason.size(), ud);
    }
}

void releaseExternalNode(ExternalBox *box) {
    if (!box || box->fired) return;
    box->fired = true;
    box->holder.Reset();
    V8ExternalFinalizer fin = box->fin;
    void *ptr = box->ptr;
    box->fin = nullptr;
    box->ptr = nullptr;
    if (fin) fin(ptr);
}

void externalWeakPass2(const v8::WeakCallbackInfo<ExternalBox> &data) {
    ExternalBox *box = data.GetParameter();
    if (box->ctx) {
        std::lock_guard<std::mutex> lock(box->ctx->box_mu);
        unlinkNode(box->ctx->ext_head, box);
        box->ctx = nullptr;
    }
    releaseExternalNode(box);
    delete box;
}

void externalWeakCallback(const v8::WeakCallbackInfo<ExternalBox> &data) {
    ExternalBox *box = data.GetParameter();
    box->holder.Reset();
    data.SetSecondPassCallback(externalWeakPass2);
}

void releaseWeakNode(WeakNode *node) {
    if (!node || node->fired) return;
    node->fired = true;
    node->weak.Reset();
    auto fn = node->fn;
    void *ud = node->user_data;
    node->fn = nullptr;
    node->user_data = nullptr;
    if (fn) fn(ud);
}

void weakNodePass2(const v8::WeakCallbackInfo<WeakNode> &data) {
    WeakNode *node = data.GetParameter();
    if (node->ctx) {
        std::lock_guard<std::mutex> lock(node->ctx->box_mu);
        unlinkNode(node->ctx->weak_head, node);
        node->ctx = nullptr;
    }
    releaseWeakNode(node);
    delete node;
}

void weakNodeCallback(const v8::WeakCallbackInfo<WeakNode> &data) {
    WeakNode *node = data.GetParameter();
    node->weak.Reset();
    data.SetSecondPassCallback(weakNodePass2);
}

void rootIdentityWeakCallback(const v8::WeakCallbackInfo<V8RootIdentity> &data) {
    V8RootIdentity *id = data.GetParameter();
    id->ref.Reset();
}

void releaseNativeFnNode(NativeFnBox *box) {
    if (!box || box->fired) return;
    box->fired = true;
    box->fn_ref.Reset();
    V8NativeDataFree free_ud = box->free_ud;
    void *ud = box->user_data;
    JsbayV8Context *ctx = box->ctx;
    box->free_ud = nullptr;
    box->user_data = nullptr;
    if (free_ud && ud) free_ud(ctx, ud);
}

void nativeFnWeakPass2(const v8::WeakCallbackInfo<NativeFnBox> &data) {
    NativeFnBox *box = data.GetParameter();
    if (box->ctx) {
        std::lock_guard<std::mutex> lock(box->ctx->box_mu);
        unlinkNode(box->ctx->fn_head, box);
    }
    releaseNativeFnNode(box);
    box->ctx = nullptr;
    delete box;
}

void nativeFnWeakCallback(const v8::WeakCallbackInfo<NativeFnBox> &data) {
    NativeFnBox *box = data.GetParameter();
    box->fn_ref.Reset();
    data.SetSecondPassCallback(nativeFnWeakPass2);
}

void releaseHostObjNode(HostObjBox *box) {
    if (!box || box->fired) return;
    box->fired = true;
    box->obj_ref.Reset();
    V8HostFinalizeFn fin = box->finalize_fn;
    void *ud = box->user_data;
    box->finalize_fn = nullptr;
    box->user_data = nullptr;
    if (fin) fin(ud);
}

void hostObjWeakPass2(const v8::WeakCallbackInfo<HostObjBox> &data) {
    HostObjBox *box = data.GetParameter();
    if (box->ctx) {
        std::lock_guard<std::mutex> lock(box->ctx->box_mu);
        unlinkNode(box->ctx->host_head, box);
        box->ctx = nullptr;
    }
    releaseHostObjNode(box);
    delete box;
}

void hostObjWeakCallback(const v8::WeakCallbackInfo<HostObjBox> &data) {
    HostObjBox *box = data.GetParameter();
    box->obj_ref.Reset();
    data.SetSecondPassCallback(hostObjWeakPass2);
}

void releaseNativeHandleNode(NativeHandleBox *box) {
    if (!box || box->fired) return;
    box->fired = true;
    box->obj_ref.Reset();
    V8NhFinalize fin = box->finalize_fn;
    void *ud = box->handle_data;
    box->finalize_fn = nullptr;
    box->handle_data = nullptr;
    if (fin) fin(ud);
}

void nativeHandleWeakPass2(const v8::WeakCallbackInfo<NativeHandleBox> &data) {
    NativeHandleBox *box = data.GetParameter();
    if (box->ctx) {
        std::lock_guard<std::mutex> lock(box->ctx->box_mu);
        unlinkNode(box->ctx->nh_head, box);
        box->ctx = nullptr;
    }
    releaseNativeHandleNode(box);
    delete box;
}

void nativeHandleWeakCallback(const v8::WeakCallbackInfo<NativeHandleBox> &data) {
    NativeHandleBox *box = data.GetParameter();
    box->obj_ref.Reset();
    data.SetSecondPassCallback(nativeHandleWeakPass2);
}

void resolverWeakPass2(const v8::WeakCallbackInfo<ResolverHold> &data) {
    ResolverHold *hold = data.GetParameter();
    if (hold->ctx) {
        std::lock_guard<std::mutex> lock(hold->ctx->box_mu);
        unlinkNode(hold->ctx->resolver_head, hold);
        hold->ctx = nullptr;
    }
    hold->res.Reset();
    delete hold;
}

void resolverWeakPass1(const v8::WeakCallbackInfo<ResolverHold> &data) {
    ResolverHold *hold = data.GetParameter();
    hold->holder.Reset();
    data.SetSecondPassCallback(resolverWeakPass2);
}

void identityWeakCallback(const v8::WeakCallbackInfo<IdentityNode> &data) {
    IdentityNode *node = data.GetParameter();
    node->ref.Reset();
    if (node->ctx) {
        auto it = node->ctx->identity_buckets.find(node->hash);
        if (it != node->ctx->identity_buckets.end()) {
            auto &vec = it->second;
            vec.erase(std::remove(vec.begin(), vec.end(), node), vec.end());
            if (vec.empty()) node->ctx->identity_buckets.erase(it);
        }
        node->ctx = nullptr;
    }
    delete node;
}

void dynImportWeakPass2(const v8::WeakCallbackInfo<DynamicImportHold> &data) {
    DynamicImportHold *hold = data.GetParameter();
    if (hold->ctx) {
        std::lock_guard<std::mutex> lock(hold->ctx->box_mu);
        unlinkNode(hold->ctx->dyn_import_head, hold);
        hold->ctx = nullptr;
    }
    hold->resolver.Reset();
    hold->mod.Reset();
    delete hold;
}

void dynImportWeakPass1(const v8::WeakCallbackInfo<DynamicImportHold> &data) {
    DynamicImportHold *hold = data.GetParameter();
    hold->token.Reset();
    data.SetSecondPassCallback(dynImportWeakPass2);
}

void dynImportResolveCb(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
    v8::Local<v8::Value> data_val = v8compat::callbackData(info);
    if (!data_val->IsExternal()) return;
    auto *hold = static_cast<DynamicImportHold *>(v8compat::externalValue(data_val.As<v8::External>()));
    if (!hold || hold->settled) return;
    hold->settled = true;
    if (!hold->resolver.IsEmpty() && !hold->mod.IsEmpty()) {
        (void)hold->resolver.Get(isolate)->Resolve(ctx, hold->mod.Get(isolate)->GetModuleNamespace());
    }
    hold->resolver.Reset();
    hold->mod.Reset();
}

void dynImportRejectCb(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
    v8::Local<v8::Value> data_val = v8compat::callbackData(info);
    if (!data_val->IsExternal()) return;
    auto *hold = static_cast<DynamicImportHold *>(v8compat::externalValue(data_val.As<v8::External>()));
    if (!hold || hold->settled) return;
    hold->settled = true;
    if (!hold->resolver.IsEmpty()) {
        v8::Local<v8::Value> reason = info.Length() > 0 ? info[0] : v8::Undefined(isolate).As<v8::Value>();
        (void)hold->resolver.Get(isolate)->Reject(ctx, reason);
    }
    hold->resolver.Reset();
    hold->mod.Reset();
}

void invokeNativeCallback(
    const v8::FunctionCallbackInfo<v8::Value> &info,
    JsbayV8Context *c,
    V8NativeFn fn,
    void *user_data) {
    v8::Isolate *isolate = info.GetIsolate();
    TlsGuard tls(c, isolate);

    const int argc = info.Length();
    if (argc < 0) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }
    ArgStorage<V8Value> args_buf;
    if (!args_buf.reserve(static_cast<size_t>(argc))) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }
    V8Value *args_ptr = args_buf.data;
    for (int i = 0; i < argc; ++i) {
        args_ptr[i] = borrowLocal(c, info[i]);
        if (!args_ptr[i]) {
            for (int j = 0; j < i; ++j) releaseBorrowedValue(c, args_ptr[j]);
            isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
            return;
        }
    }
    V8Value this_wrapped = borrowLocal(c, info.This());
    if (!this_wrapped) {
        for (int i = 0; i < argc; ++i) releaseBorrowedValue(c, args_ptr[i]);
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }

    const bool outer_has_throw = c->has_pending_throw;
    v8::Global<v8::Value> outer_throw_val;
    if (!c->pending_throw_value.IsEmpty()) {
        outer_throw_val.Reset(isolate, c->pending_throw_value.Get(isolate));
    }
    std::string outer_throw_msg = std::move(c->pending_throw_msg);
    const char *outer_throw_static = c->pending_throw_static_msg;

    c->has_pending_throw = false;
    c->pending_throw_value.Reset();
    c->pending_throw_msg.clear();
    c->pending_throw_static_msg = nullptr;
    c->native_call_depth += 1;

    V8Value ret = fn(c, this_wrapped, argc > 0 ? args_ptr : nullptr, static_cast<size_t>(argc), user_data);

    c->native_call_depth -= 1;

    for (int i = 0; i < argc; ++i) releaseBorrowedValue(c, args_ptr[i]);
    releaseBorrowedValue(c, this_wrapped);

    const bool threw = c->has_pending_throw;
    if (threw) {
        c->has_pending_throw = false;
        if (!c->pending_throw_value.IsEmpty()) {
            v8::Local<v8::Value> exc = c->pending_throw_value.Get(isolate);
            c->pending_throw_value.Reset();
            isolate->ThrowException(exc);
        } else if (c->pending_throw_static_msg) {
            isolate->ThrowException(v8::Exception::Error(newV8String(isolate, c->pending_throw_static_msg, std::strlen(c->pending_throw_static_msg))));
        } else {
            isolate->ThrowException(v8::Exception::Error(newV8String(isolate, c->pending_throw_msg.data(), c->pending_throw_msg.size())));
        }
        c->pending_throw_msg.clear();
        c->pending_throw_static_msg = nullptr;
        v8_free_value(c, ret);
    }

    if (outer_has_throw) {
        c->has_pending_throw = true;
        if (!outer_throw_val.IsEmpty()) c->pending_throw_value.Reset(isolate, outer_throw_val.Get(isolate));
        c->pending_throw_msg = std::move(outer_throw_msg);
        c->pending_throw_static_msg = outer_throw_static;
    }
    if (threw) return;

    if (ret == nullptr || ret == kUndefinedSentinel) {
        info.GetReturnValue().SetUndefined();
    } else if (ret == kNullSentinel) {
        info.GetReturnValue().SetNull();
    } else if (ret == kFalseSentinel) {
        info.GetReturnValue().Set(false);
    } else if (ret == kTrueSentinel) {
        info.GetReturnValue().Set(true);
    } else {
        auto *rbox = static_cast<V8ValBox *>(ret);
        if ((rbox->flags & (kFlagLazyPrimitive | kFlagNumber)) == (kFlagLazyPrimitive | kFlagNumber) &&
            rbox->refcount.load(std::memory_order_relaxed) == 1) {
            info.GetReturnValue().Set(rbox->num_val);
            freeBoxToPool(rbox);
        } else {
            info.GetReturnValue().Set(toLocal(c, ret));
            v8_free_value(c, ret);
        }
    }
}

void nativeFunctionTrampoline(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::HandleScope hs(isolate);
    v8::Local<v8::Value> ext_val = v8compat::callbackData(info);
    if (!ext_val->IsExternal()) return;
    auto *box = static_cast<NativeFnBox *>(v8compat::externalValue(ext_val.As<v8::External>()));
    if (!box || box->fired || !box->ctx || !box->fn) return;
    invokeNativeCallback(info, box->ctx, box->fn, box->user_data);
}

void nativeLocalTrampoline(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::HandleScope hs(isolate);
    v8::Local<v8::Value> ext_val = v8compat::callbackData(info);
    if (!ext_val->IsExternal()) return;
    auto *box = static_cast<NativeFnBox *>(v8compat::externalValue(ext_val.As<v8::External>()));
    if (!box || box->fired || !box->ctx || !box->local_fn) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "native binding is gone", 22)));
        return;
    }
    JsbayV8Context *c = box->ctx;
    TlsGuard tls(c, isolate);
    const int argc = info.Length();
    if (argc < 0) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }
    const size_t count = static_cast<size_t>(argc);
    ArgStorage<V8LocalValueC, 8> args_buf;
    ArgStorage<V8ValBox, 9> boxes_buf;
    if (!args_buf.reserve(count) || !boxes_buf.reserve(1 + count)) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }
    V8LocalValueC this_bv = initStackBridgeVal(c, isolate, info.This(), &boxes_buf.data[0]);
    for (int i = 0; i < argc; ++i) {
        args_buf.data[i] = initStackBridgeVal(c, isolate, info[i], &boxes_buf.data[1 + i]);
    }
    c->native_call_depth += 1;
    V8LocalValueC res = box->local_fn(c, &this_bv, count > 0 ? args_buf.data : nullptr, count, box->user_data);
    c->native_call_depth -= 1;

    if (res.status == 0) {
        if (res.kind == 1) {
            info.GetReturnValue().SetUndefined();
        } else if (res.kind == 2) {
            info.GetReturnValue().SetNull();
        } else if (res.kind == 3) {
            info.GetReturnValue().Set(res.payload != 0);
        } else if (res.kind == 4) {
            double d = 0.0;
            std::memcpy(&d, &res.payload, sizeof(d));
            info.GetReturnValue().Set(d);
        } else if (res.kind == 5) {
            info.GetReturnValue().Set(static_cast<int32_t>(static_cast<uint32_t>(res.payload)));
        } else {
            V8Value h = reinterpret_cast<V8Value>(static_cast<uintptr_t>(res.payload));
            info.GetReturnValue().Set(toLocal(c, h));
            v8_free_value(c, h);
        }
        return;
    }
    if (res.status == 1) {
        v8::Local<v8::Value> exc_lv = bridgeValToV8Local(isolate, c, res);
        if (res.kind == 0) {
            v8_free_value(c, reinterpret_cast<V8Value>(static_cast<uintptr_t>(res.payload)));
        }
        isolate->ThrowException(exc_lv);
        return;
    }
    if (res.status == 2) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "out of memory", 13)));
        return;
    }
    isolate->ThrowException(v8::Exception::TypeError(newV8String(isolate, "native callback returned invalid status", 38)));
}

void nativeF64Trampoline(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::HandleScope hs(isolate);
    v8::Local<v8::Value> ext_val = v8compat::callbackData(info);
    if (!ext_val->IsExternal()) return;
    auto *box = static_cast<NativeFnBox *>(v8compat::externalValue(ext_val.As<v8::External>()));
    if (!box || box->fired || !box->ctx || !box->f64_fn) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "native binding is gone", 22)));
        return;
    }
    if (box->abort_fn) {
        if (const char *msg = box->abort_fn(box->abort_ctx)) {
            isolate->ThrowException(v8::Exception::Error(newV8String(isolate, msg, std::strlen(msg))));
            return;
        }
    }
    const int argc = info.Length();
    if (argc < 0) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }
    const size_t count = static_cast<size_t>(argc);
    ArgStorage<double> args_buf;
    if (!args_buf.reserve(count)) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return;
    }
    v8::Local<v8::Context> ctx = box->ctx->context.Get(isolate);
    bool coerced = false;
    for (int i = 0; i < argc; ++i) {
        v8::Local<v8::Value> arg = info[i];
        if (arg->IsNumber()) {
            args_buf.data[i] = arg.As<v8::Number>()->Value();
            continue;
        }
        coerced = true;
        v8::TryCatch tc(isolate);
        double d = 0.0;
        if (!arg->NumberValue(ctx).To(&d)) {
            if (tc.HasCaught()) tc.ReThrow();
            return;
        }
        args_buf.data[i] = d;
    }
    if (coerced && box->abort_fn) {
        if (const char *msg = box->abort_fn(box->abort_ctx)) {
            isolate->ThrowException(v8::Exception::Error(newV8String(isolate, msg, std::strlen(msg))));
            return;
        }
    }
    double out_val = 0.0;
    const int rc = box->f64_fn(box->user_data, count, count > 0 ? args_buf.data : nullptr, &out_val);
    if (rc == 0) {
        info.GetReturnValue().Set(out_val);
        return;
    }
    isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "native f64 callback failed", 25)));
}

v8::Local<v8::Value> hostValueToV8(v8::Isolate *isolate, const V8HostValue &hv) {
    if (hv.tag == 1) return v8::Number::New(isolate, hv.number);
    if (hv.tag == 2) return newV8String(isolate, hv.ptr, hv.len);
    return v8::Undefined(isolate);
}

void v8ToHostValue(v8::Isolate *isolate, v8::Local<v8::Value> val, V8HostValue *out, std::string *str_storage) {
    out->tag = 0;
    out->reserved = 0;
    out->number = 0.0;
    out->ptr = nullptr;
    out->len = 0;
    if (val.IsEmpty() || val->IsUndefined() || val->IsNull()) return;
    if (val->IsNumber()) {
        out->tag = 1;
        out->number = val.As<v8::Number>()->Value();
        return;
    }
    if (val->IsBoolean()) {
        out->tag = 1;
        out->number = val->BooleanValue(isolate) ? 1.0 : 0.0;
        return;
    }
    if (val->IsString()) {
        *str_storage = v8ToStdString(isolate, val);
        out->tag = 2;
        out->ptr = str_storage->data();
        out->len = str_storage->size();
    }
}

bool hostObjGetByKey(v8::Isolate *isolate, v8::Local<v8::Object> holder, const char *key, size_t key_len, const v8::PropertyCallbackInfo<v8::Value> &info) {
    auto *box = v8compat::getInternalPointer<HostObjBox>(holder, isolate, 0);
    if (!box || box->fired || !box->get_fn) return false;
    V8HostValue hv{};
    const char *err = box->get_fn(box->instance_id, box->user_data, key, key_len, &hv);
    if (err) {
        isolate->ThrowException(v8::Exception::TypeError(newV8String(isolate, err, std::strlen(err))));
        return true;
    }
    info.GetReturnValue().Set(hostValueToV8(isolate, hv));
    return true;
}

template <typename Info>
bool hostObjSetByKey(v8::Isolate *isolate, v8::Local<v8::Object> holder, const char *key, size_t key_len, v8::Local<v8::Value> value, const Info &info) {
    auto *box = v8compat::getInternalPointer<HostObjBox>(holder, isolate, 0);
    if (!box || box->fired) return false;
    if (!box->set_fn) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "TypeError: cannot set property", 30)));
        info.GetReturnValue().Set(false);
        return true;
    }
    V8HostValue hv{};
    std::string str_storage;
    v8ToHostValue(isolate, value, &hv, &str_storage);
    const char *err = box->set_fn(box->instance_id, box->user_data, key, key_len, &hv);
    if (err) {
        isolate->ThrowException(v8::Exception::TypeError(newV8String(isolate, err, std::strlen(err))));
        info.GetReturnValue().Set(false);
        return true;
    }
    info.GetReturnValue().Set(true);
    return true;
}

bool hostObjQueryHolder(v8::Isolate *isolate, v8::Local<v8::Object> holder, const v8::PropertyCallbackInfo<v8::Integer> &info) {
    auto *box = v8compat::getInternalPointer<HostObjBox>(holder, isolate, 0);
    if (!box || box->fired) return false;
    info.GetReturnValue().Set(v8::None);
    return true;
}

v8compat::PropGetterRet hostObjGet(v8::Local<v8::Name> property, const v8::PropertyCallbackInfo<v8::Value> &info) {
    if (property->IsSymbol()) return v8compat::propNo<v8compat::PropGetterRet>();
    v8::Isolate *isolate = info.GetIsolate();
    try {
        const std::string name = v8ToStdString(isolate, property);
        if (!hostObjGetByKey(isolate, v8compat::propertyHolder(info), name.data(), name.size(), info)) {
            return v8compat::propNo<v8compat::PropGetterRet>();
        }
        return v8compat::propYes<v8compat::PropGetterRet>();
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return v8compat::propYes<v8compat::PropGetterRet>();
    }
}

v8compat::PropSetterRet hostObjSet(v8::Local<v8::Name> property, v8::Local<v8::Value> value, const v8compat::PropSetterInfo &info) {
    if (property->IsSymbol()) return v8compat::propNo<v8compat::PropSetterRet>();
    v8::Isolate *isolate = info.GetIsolate();
    try {
        const std::string name = v8ToStdString(isolate, property);
        if (!hostObjSetByKey(isolate, v8compat::propertyHolder(info), name.data(), name.size(), value, info)) {
            return v8compat::propNo<v8compat::PropSetterRet>();
        }
        return v8compat::propYes<v8compat::PropSetterRet>();
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        info.GetReturnValue().Set(false);
        return v8compat::propYes<v8compat::PropSetterRet>();
    }
}

v8compat::PropGetterRet hostObjQuery(v8::Local<v8::Name> property, const v8::PropertyCallbackInfo<v8::Integer> &info) {
    if (property->IsSymbol()) return v8compat::propNo<v8compat::PropGetterRet>();
    v8::Isolate *isolate = info.GetIsolate();
    try {
        if (!hostObjQueryHolder(isolate, v8compat::propertyHolder(info), info)) {
            return v8compat::propNo<v8compat::PropGetterRet>();
        }
        return v8compat::propYes<v8compat::PropGetterRet>();
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return v8compat::propYes<v8compat::PropGetterRet>();
    }
}

v8compat::IndexedGetterRet hostObjIndexedGet(uint32_t index, const v8::PropertyCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    try {
        char buf[16];
        const int n = std::snprintf(buf, sizeof(buf), "%u", index);
        if (n <= 0 || !hostObjGetByKey(isolate, v8compat::propertyHolder(info), buf, static_cast<size_t>(n), info)) {
            return v8compat::propNo<v8compat::IndexedGetterRet>();
        }
        return v8compat::propYes<v8compat::IndexedGetterRet>();
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return v8compat::propYes<v8compat::IndexedGetterRet>();
    }
}

v8compat::IndexedSetterRet hostObjIndexedSet(uint32_t index, v8::Local<v8::Value> value, const v8compat::IndexedSetterInfo &info) {
    v8::Isolate *isolate = info.GetIsolate();
    try {
        char buf[16];
        const int n = std::snprintf(buf, sizeof(buf), "%u", index);
        if (n <= 0 || !hostObjSetByKey(isolate, v8compat::propertyHolder(info), buf, static_cast<size_t>(n), value, info)) {
            return v8compat::propNo<v8compat::IndexedSetterRet>();
        }
        return v8compat::propYes<v8compat::IndexedSetterRet>();
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        info.GetReturnValue().Set(false);
        return v8compat::propYes<v8compat::IndexedSetterRet>();
    }
}

v8compat::IndexedGetterRet hostObjIndexedQuery(uint32_t, const v8::PropertyCallbackInfo<v8::Integer> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    try {
        if (!hostObjQueryHolder(isolate, v8compat::propertyHolder(info), info)) {
            return v8compat::propNo<v8compat::IndexedGetterRet>();
        }
        return v8compat::propYes<v8compat::IndexedGetterRet>();
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return v8compat::propYes<v8compat::IndexedGetterRet>();
    }
}

bool parseCanonicalArrayIndex(const char *s, size_t len, uint32_t *out_idx) {
    if (!s || len == 0 || len > 10) return false;
    if (len == 1 && s[0] == '0') {
        *out_idx = 0;
        return true;
    }
    if (s[0] < '1' || s[0] > '9') return false;
    uint64_t val = 0;
    for (size_t i = 0; i < len; ++i) {
        if (s[i] < '0' || s[i] > '9') return false;
        val = val * 10 + static_cast<uint64_t>(s[i] - '0');
    }
    if (val >= 4294967295ULL) return false;
    *out_idx = static_cast<uint32_t>(val);
    return true;
}

void hostObjEnum(const v8::PropertyCallbackInfo<v8::Array> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    try {
        v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
        auto *box = v8compat::getInternalPointer<HostObjBox>(v8compat::propertyHolder(info), isolate, 0);
        if (!box || box->fired || !box->names_fn) {
            info.GetReturnValue().Set(v8::Array::New(isolate, 0));
            return;
        }
        const char **names = nullptr;
        const size_t *lens = nullptr;
        size_t count = 0;
        box->names_fn(box->instance_id, box->user_data, &names, &lens, &count);
        std::vector<size_t> named;
        named.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            const size_t len = lens ? lens[i] : std::strlen(names[i]);
            uint32_t idx = 0;
            if (!parseCanonicalArrayIndex(names[i], len, &idx)) {
                named.push_back(i);
            }
        }
        v8::Local<v8::Array> arr = v8::Array::New(isolate, static_cast<int>(named.size()));
        uint32_t out_i = 0;
        for (size_t pos : named) {
            const size_t len = lens ? lens[pos] : std::strlen(names[pos]);
            bool ok = false;
            if (!arr->CreateDataProperty(ctx, out_i++, newV8String(isolate, names[pos], len)).To(&ok) || !ok) {
                return;
            }
        }
        info.GetReturnValue().Set(arr);
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        info.GetReturnValue().Set(v8::Array::New(isolate, 0));
    }
}

void hostObjIndexedEnum(const v8::PropertyCallbackInfo<v8::Array> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    try {
        v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
        auto *box = v8compat::getInternalPointer<HostObjBox>(v8compat::propertyHolder(info), isolate, 0);
        if (!box || box->fired || !box->names_fn) {
            info.GetReturnValue().Set(v8::Array::New(isolate, 0));
            return;
        }
        const char **names = nullptr;
        const size_t *lens = nullptr;
        size_t count = 0;
        box->names_fn(box->instance_id, box->user_data, &names, &lens, &count);
        std::vector<uint32_t> indexed;
        indexed.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            const size_t len = lens ? lens[i] : std::strlen(names[i]);
            uint32_t idx = 0;
            if (parseCanonicalArrayIndex(names[i], len, &idx)) {
                indexed.push_back(idx);
            }
        }
        std::sort(indexed.begin(), indexed.end());
        v8::Local<v8::Array> arr = v8::Array::New(isolate, static_cast<int>(indexed.size()));
        uint32_t out_i = 0;
        for (uint32_t idx : indexed) {
            bool ok = false;
            if (!arr->CreateDataProperty(ctx, out_i++, v8::Integer::NewFromUnsigned(isolate, idx)).To(&ok) || !ok) {
                return;
            }
        }
        info.GetReturnValue().Set(arr);
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        info.GetReturnValue().Set(v8::Array::New(isolate, 0));
    }
}

void nativeHandleCallTrampoline(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::HandleScope hs(isolate);
    v8::Local<v8::Value> ext_val = v8compat::callbackData(info);
    if (!ext_val->IsExternal()) return;
    auto *box = static_cast<NativeHandleBox *>(v8compat::externalValue(ext_val.As<v8::External>()));
    if (!box || box->fired || !box->ctx || !box->call_fn) return;
    invokeNativeCallback(info, box->ctx, box->call_fn, box->handle_data);
}

void resolverResolveCallback(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
    v8::Local<v8::Value> promise_val = v8compat::callbackData(info);
    if (!promise_val->IsObject()) return;
    v8::Local<v8::Object> box_obj = promise_val.As<v8::Object>();
    auto *holder = v8compat::getInternalPointer<v8::Global<v8::Promise::Resolver>>(box_obj, isolate, 0);
    if (!holder) return;
    v8::Local<v8::Value> arg = info.Length() > 0 ? info[0] : v8::Undefined(isolate).As<v8::Value>();
    (void)holder->Get(isolate)->Resolve(ctx, arg);
}

void resolverRejectCallback(const v8::FunctionCallbackInfo<v8::Value> &info) {
    v8::Isolate *isolate = info.GetIsolate();
    v8::Local<v8::Context> ctx = isolate->GetCurrentContext();
    v8::Local<v8::Value> promise_val = v8compat::callbackData(info);
    if (!promise_val->IsObject()) return;
    v8::Local<v8::Object> box_obj = promise_val.As<v8::Object>();
    auto *holder = v8compat::getInternalPointer<v8::Global<v8::Promise::Resolver>>(box_obj, isolate, 0);
    if (!holder) return;
    v8::Local<v8::Value> arg = info.Length() > 0 ? info[0] : v8::Undefined(isolate).As<v8::Value>();
    (void)holder->Get(isolate)->Reject(ctx, arg);
}

v8::MaybeLocal<v8::Module> moduleResolveCallback(
    v8::Local<v8::Context> context,
    v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray>,
    v8::Local<v8::Module> referrer) {
    v8::Isolate *isolate = v8compat::contextIsolate(context);
    try {
    auto *c = v8compat::getEmbedderPointer<JsbayV8Context>(context, isolate, 1);
    if (!c || !c->mod_resolve || !c->mod_load) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Module loader is not installed", 30)));
        return {};
    }
    std::string referrer_id = "<eval>";
    for (const auto &entry : c->loaded_modules) {
        if (!entry.mod.IsEmpty() && entry.mod.Get(isolate) == referrer) {
            referrer_id = entry.canonical_id;
            break;
        }
    }
    const std::string spec_str = v8ToStdString(isolate, specifier);
    std::string canonical_id = spec_str;
    if (c->mod_resolve) {
        if (char *resolved = c->mod_resolve(c->mod_user_data, referrer_id.c_str(), spec_str.c_str())) {
            canonical_id.assign(resolved);
            if (c->mod_free_resolved) c->mod_free_resolved(c->mod_user_data, resolved);
        }
    }

    auto fail_it = c->failed_modules.find(canonical_id);
    if (fail_it != c->failed_modules.end()) {
        v8::Local<v8::Value> exc = !fail_it->second.exception.IsEmpty()
            ? fail_it->second.exception.Get(isolate)
            : v8::Exception::Error(newV8String(isolate, fail_it->second.message.data(), fail_it->second.message.size())).As<v8::Value>();
        isolate->ThrowException(exc);
        return {};
    }
    for (const auto &entry : c->loaded_modules) {
        if (entry.canonical_id == canonical_id) {
            return entry.mod.Get(isolate);
        }
    }

    const char *src_ptr = nullptr;
    size_t src_len = 0;
    if (!c->mod_load(c->mod_user_data, canonical_id.c_str(), &src_ptr, &src_len)) {
        std::string msg = "Failed to load module: " + canonical_id;
        v8::Local<v8::Value> exc = v8::Exception::Error(newV8String(isolate, msg.data(), msg.size()));
        FailedModule fm;
        fm.message = msg;
        fm.exception.Reset(isolate, exc);
        c->failed_modules.emplace(canonical_id, std::move(fm));
        isolate->ThrowException(exc);
        return {};
    }
    v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, canonical_id.data(), canonical_id.size()), true);
    v8::ScriptCompiler::Source source(newV8String(isolate, src_ptr, src_len), origin);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Module> mod;
    if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(&mod)) {
        FailedModule fm;
        fm.message = formatTryCatch(c, tc, canonical_id.c_str());
        if (tc.HasCaught()) fm.exception.Reset(isolate, tc.Exception());
        c->failed_modules.emplace(canonical_id, std::move(fm));
        tc.ReThrow();
        return {};
    }
    LoadedModule lm;
    lm.canonical_id = canonical_id;
    lm.mod.Reset(isolate, mod);
    c->loaded_modules.push_back(std::move(lm));
    return mod;
    } catch (...) {
        isolate->ThrowException(v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
        return {};
    }
}

V8EvalResult makeEvalErrResult(const char *msg, size_t len) noexcept {
    if (char *dup = static_cast<char *>(std::malloc(len + 1))) {
        if (len > 0) std::memcpy(dup, msg, len);
        dup[len] = '\0';
        return {nullptr, 0, dup, len};
    }
    static constexpr char kOom[] = "Out of memory";
    return {nullptr, 0, const_cast<char *>(kOom), std::numeric_limits<size_t>::max()};
}

V8EvalResult makeEvalOomResult() noexcept {
    return makeEvalErrResult("Out of memory", 13);
}

V8EvalResult evalSourceImpl(JsbayV8Context *c, const char *src, size_t src_len, const char *filename, size_t filename_len, bool keep_result) {
    if (!c || !c->rt || !c->rt->isolate) {
        return makeEvalErrResult("no context", 10);
    }
    try {
        ScopeGuard guard(c);
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);
        std::string fname(filename ? filename : "", filename_len);
        if (fname.empty()) fname = "<eval>";

        v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, fname.data(), fname.size()));
        v8::Local<v8::String> code = newV8String(isolate, src ? src : "", src_len);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Script> script;
        if (!v8::Script::Compile(ctx, code, &origin).ToLocal(&script)) {
            std::string msg = formatTryCatch(c, tc, fname.c_str());
            return makeEvalErrResult(msg.data(), msg.size());
        }
        if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
            return makeEvalErrResult("Script execution terminated", 27);
        }
        v8::Local<v8::Value> result;
        if (!script->Run(ctx).ToLocal(&result)) {
            std::string msg = (tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire))
                ? std::string("Script execution terminated")
                : formatTryCatch(c, tc, fname.c_str());
            return makeEvalErrResult(msg.data(), msg.size());
        }
        if (!keep_result || result->IsUndefined() || result->IsNull()) {
            return {nullptr, 0, nullptr, 0};
        }
        if (result->IsObject()) {
            v8::Local<v8::Value> json_args[1] = {result};
            v8::Local<v8::Value> jsoned;
            if (!c->pristine_stringify.IsEmpty() && c->pristine_stringify.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, json_args).ToLocal(&jsoned) && jsoned->IsString()) {
                std::string s = v8ToStdString(isolate, jsoned);
                char *buf = dupCppString(s);
                if (!buf) return makeEvalOomResult();
                return {buf, s.size(), nullptr, 0};
            }
        }
        std::string s = v8ToStdString(isolate, result);
        char *buf = dupCppString(s);
        if (!buf) return makeEvalOomResult();
        return {buf, s.size(), nullptr, 0};
    } catch (...) {
        return makeEvalOomResult();
    }
}

V8EvalResult evalBytecodeEnvelope(JsbayV8Context *c, const uint8_t *bytes, size_t len, bool keep_result, int *out_decode_failed, V8Value *out_val) {
    if (out_decode_failed) *out_decode_failed = 0;
    if (out_val) *out_val = nullptr;
    if (!c || !c->rt || !c->rt->isolate) {
        if (out_decode_failed) *out_decode_failed = 1;
        return makeEvalErrResult("no context", 10);
    }
    if (!bytes || len < 20 || std::memcmp(bytes, "JBV8", 4) != 0) {
        if (out_decode_failed) *out_decode_failed = 1;
        return makeEvalErrResult("invalid V8 code cache header", 28);
    }
    uint32_t ver_tag = 0, fn_len = 0, src_len = 0, cache_len = 0;
    std::memcpy(&ver_tag, bytes + 4, 4);
    std::memcpy(&fn_len, bytes + 8, 4);
    std::memcpy(&src_len, bytes + 12, 4);
    std::memcpy(&cache_len, bytes + 16, 4);
    if (ver_tag != v8::ScriptCompiler::CachedDataVersionTag()) {
        if (out_decode_failed) *out_decode_failed = 1;
        return makeEvalErrResult("incompatible V8 code cache version tag", 38);
    }
    const size_t total = 20 + static_cast<size_t>(fn_len) + static_cast<size_t>(src_len) + static_cast<size_t>(cache_len);
    if (total != len || cache_len == 0) {
        if (out_decode_failed) *out_decode_failed = 1;
        return makeEvalErrResult("corrupt V8 code cache length", 28);
    }
    try {
        const char *fn_ptr = reinterpret_cast<const char *>(bytes + 20);
        const char *src_ptr = fn_ptr + fn_len;
        const uint8_t *cache_ptr = reinterpret_cast<const uint8_t *>(src_ptr + src_len);
        std::string fname(fn_ptr, fn_len);

        ScopeGuard guard(c);
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);

        auto *cached = new v8::ScriptCompiler::CachedData(cache_ptr, static_cast<int>(cache_len), v8::ScriptCompiler::CachedData::BufferNotOwned);
        v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, fname.data(), fname.size()));
        v8::ScriptCompiler::Source source(newV8String(isolate, src_ptr, src_len), origin, cached);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Script> script;
        if (!v8::ScriptCompiler::Compile(ctx, &source, v8::ScriptCompiler::kConsumeCodeCache).ToLocal(&script)) {
            if (cached->rejected && out_decode_failed) *out_decode_failed = 1;
            if (out_val && !tc.Exception().IsEmpty()) {
                *out_val = retainLocal(c, tc.Exception());
            }
            std::string msg = formatTryCatch(c, tc, fname.c_str());
            return makeEvalErrResult(msg.data(), msg.size());
        }
        if (cached->rejected) {
            if (out_decode_failed) *out_decode_failed = 1;
            return makeEvalErrResult("rejected V8 code cache", 22);
        }
        if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
            return makeEvalErrResult("Script execution terminated", 27);
        }
        v8::Local<v8::Value> result;
        if (!script->Run(ctx).ToLocal(&result)) {
            if (out_val && !tc.Exception().IsEmpty()) {
                *out_val = retainLocal(c, tc.Exception());
            }
            std::string msg = (tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire))
                ? std::string("Script execution terminated")
                : formatTryCatch(c, tc, fname.c_str());
            return makeEvalErrResult(msg.data(), msg.size());
        }
        if (out_val) {
            *out_val = retainLocal(c, result);
            if (!*out_val) return makeEvalOomResult();
            return {nullptr, 0, nullptr, 0};
        }
        if (!keep_result || result->IsUndefined() || result->IsNull()) return {nullptr, 0, nullptr, 0};
        if (result->IsObject()) {
            v8::Local<v8::Value> json_args[1] = {result};
            v8::Local<v8::Value> jsoned;
            if (!c->pristine_stringify.IsEmpty() && c->pristine_stringify.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, json_args).ToLocal(&jsoned) && jsoned->IsString()) {
                std::string s = v8ToStdString(isolate, jsoned);
                char *buf = dupCppString(s);
                if (!buf) return makeEvalOomResult();
                return {buf, s.size(), nullptr, 0};
            }
        }
        std::string s = v8ToStdString(isolate, result);
        char *buf = dupCppString(s);
        if (!buf) return makeEvalOomResult();
        return {buf, s.size(), nullptr, 0};
    } catch (...) {
        if (out_val && *out_val) {
            v8_free_value(c, *out_val);
            *out_val = nullptr;
        }
        return makeEvalOomResult();
    }
}

void markRejectedModulePromiseHandled(JsbayV8Context *c, v8::Isolate *isolate, v8::Local<v8::Promise> eval_prom) {
    eval_prom->MarkAsHandled();
    for (auto it = c->pending_rejections.begin(); it != c->pending_rejections.end(); ++it) {
        if (!it->handled && !it->promise.IsEmpty() && it->promise.Get(isolate) == eval_prom) {
            it->promise.Reset();
            c->pending_rejections.erase(it);
            break;
        }
    }
}

V8EvalResult finishModuleEval(JsbayV8Context *c, v8::Local<v8::Module> mod, const std::string &label) {
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    bool inst_ok = false;
    if (!mod->InstantiateModule(ctx, moduleResolveCallback).To(&inst_ok) || !inst_ok) {
        std::string msg = tc.HasCaught() ? formatTryCatch(c, tc, label.c_str()) : ("Module instantiation failed: " + label);
        return makeEvalErrResult(msg.data(), msg.size());
    }
    v8::Local<v8::Value> eval_ret;
    if (!v8compat::moduleEvaluate(mod, ctx, &eval_ret)) {
        std::string msg = tc.HasCaught() ? formatTryCatch(c, tc, label.c_str()) : ("Module evaluation failed: " + label);
        return makeEvalErrResult(msg.data(), msg.size());
    }
    isolate->PerformMicrotaskCheckpoint();
    if (eval_ret->IsPromise() && eval_ret.As<v8::Promise>()->State() == v8::Promise::kRejected) {
        // Keep the module promise in rejection tracking so modules_tests contract checks observe one unhandled rejection on top-level throws.
        std::string msg = v8ToStdString(isolate, eval_ret.As<v8::Promise>()->Result());
        if (msg.empty()) msg = "Module promise rejected";
        return makeEvalErrResult(msg.data(), msg.size());
    }
    if (mod->GetStatus() == v8::Module::kErrored) {
        std::string msg = v8ToStdString(isolate, mod->GetException());
        if (msg.empty()) msg = "Module errored";
        return makeEvalErrResult(msg.data(), msg.size());
    }
    return {nullptr, 0, nullptr, 0};
}

}  // namespace

extern "C" int v8_runtime_init_config_failed(void) {
    return g_v8_init_config_failed ? 1 : 0;
}

extern "C" JsbayV8Runtime *v8_runtime_new(uint64_t max_heap_bytes) {
    JsbayV8Runtime *rt = nullptr;
    try {
        if (!ensureV8Initialized()) return nullptr;
        rt = new (std::nothrow) JsbayV8Runtime();
        if (!rt) return nullptr;
        rt->allocator = v8::ArrayBuffer::Allocator::NewDefaultAllocator();
        if (!rt->allocator) {
            delete rt;
            return nullptr;
        }
        v8::Isolate::CreateParams params;
        params.array_buffer_allocator = rt->allocator;
        if (max_heap_bytes > 0) {
            params.constraints.ConfigureDefaultsFromHeapSize(0, static_cast<size_t>(max_heap_bytes));
        }
        rt->isolate = v8::Isolate::New(params);
        if (!rt->isolate) {
            delete rt->allocator;
            delete rt;
            return nullptr;
        }
    rt->isolate->SetMicrotasksPolicy(v8::MicrotasksPolicy::kExplicit);
    rt->isolate->SetPromiseRejectCallback(promiseRejectCallback);
    rt->isolate->SetHostImportModuleDynamicallyCallback([](
        v8::Local<v8::Context> context,
        v8::Local<v8::Data>,
        v8::Local<v8::Value> resource_name,
        v8::Local<v8::String> specifier,
        v8::Local<v8::FixedArray>) -> v8::MaybeLocal<v8::Promise> {
        v8::Isolate *isolate = v8compat::contextIsolate(context);
        auto *c = v8compat::getEmbedderPointer<JsbayV8Context>(context, isolate, 1);
        v8::Local<v8::Promise::Resolver> resolver;
        if (!v8::Promise::Resolver::New(context).ToLocal(&resolver)) return {};
        try {
        const std::string spec_str = v8ToStdString(isolate, specifier);
        if (!c || !c->mod_load) {
            (void)resolver->Reject(context, v8::Exception::Error(newV8String(isolate, ("Cannot load dynamic module: " + spec_str).data(), 28 + spec_str.size())));
            return resolver->GetPromise();
        }
        std::string referrer_id = resource_name->IsString() ? v8ToStdString(isolate, resource_name) : std::string("<eval>");
        std::string canonical_id = spec_str;
        if (c->mod_resolve) {
            if (char *resolved = c->mod_resolve(c->mod_user_data, referrer_id.c_str(), spec_str.c_str())) {
                canonical_id.assign(resolved);
                if (c->mod_free_resolved) c->mod_free_resolved(c->mod_user_data, resolved);
            }
        }
        auto fail_it = c->failed_modules.find(canonical_id);
        if (fail_it != c->failed_modules.end()) {
            v8::Local<v8::Value> exc = !fail_it->second.exception.IsEmpty()
                ? fail_it->second.exception.Get(isolate)
                : v8::Exception::Error(newV8String(isolate, fail_it->second.message.data(), fail_it->second.message.size())).As<v8::Value>();
            (void)resolver->Reject(context, exc);
            return resolver->GetPromise();
        }
        v8::Local<v8::Module> mod;
        bool found = false;
        for (const auto &entry : c->loaded_modules) {
            if (entry.canonical_id == canonical_id) {
                mod = entry.mod.Get(isolate);
                found = true;
                break;
            }
        }
        v8::TryCatch tc(isolate);
        if (!found) {
            const char *src_ptr = nullptr;
            size_t src_len = 0;
            if (!c->mod_load(c->mod_user_data, canonical_id.c_str(), &src_ptr, &src_len)) {
                std::string msg = "Failed to load module '" + spec_str + "'";
                if (canonical_id != spec_str) msg += " (" + canonical_id + ")";
                v8::Local<v8::Value> exc = v8::Exception::Error(newV8String(isolate, msg.data(), msg.size()));
                FailedModule fm;
                fm.message = msg;
                fm.exception.Reset(isolate, exc);
                c->failed_modules.emplace(canonical_id, std::move(fm));
                (void)resolver->Reject(context, exc);
                return resolver->GetPromise();
            }
            v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, canonical_id.data(), canonical_id.size()), true);
            v8::ScriptCompiler::Source source(newV8String(isolate, src_ptr, src_len), origin);
            if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(&mod)) {
                std::string msg = formatTryCatch(c, tc, canonical_id.c_str());
                v8::Local<v8::Value> exc = tc.HasCaught() ? tc.Exception() : v8::Exception::Error(newV8String(isolate, msg.data(), msg.size())).As<v8::Value>();
                FailedModule fm;
                fm.message = msg;
                fm.exception.Reset(isolate, exc);
                c->failed_modules.emplace(canonical_id, std::move(fm));
                (void)resolver->Reject(context, exc);
                return resolver->GetPromise();
            }
            LoadedModule lm;
            lm.canonical_id = canonical_id;
            lm.mod.Reset(isolate, mod);
            c->loaded_modules.push_back(std::move(lm));
        }
        bool inst_ok = false;
        if (!mod->InstantiateModule(context, moduleResolveCallback).To(&inst_ok) || !inst_ok) {
            std::string msg = tc.HasCaught() ? formatTryCatch(c, tc, canonical_id.c_str()) : ("Module instantiation failed: " + canonical_id);
            v8::Local<v8::Value> exc = tc.HasCaught() ? tc.Exception() : v8::Exception::Error(newV8String(isolate, msg.data(), msg.size())).As<v8::Value>();
            FailedModule fm;
            fm.message = msg;
            fm.exception.Reset(isolate, exc);
            c->failed_modules.emplace(canonical_id, std::move(fm));
            (void)resolver->Reject(context, exc);
            return resolver->GetPromise();
        }
        v8::Local<v8::Value> eval_ret;
        if (!v8compat::moduleEvaluate(mod, context, &eval_ret)) {
            std::string msg = tc.HasCaught() ? formatTryCatch(c, tc, canonical_id.c_str()) : ("Module evaluation failed: " + canonical_id);
            v8::Local<v8::Value> exc = tc.HasCaught() ? tc.Exception() : v8::Exception::Error(newV8String(isolate, msg.data(), msg.size())).As<v8::Value>();
            (void)resolver->Reject(context, exc);
            return resolver->GetPromise();
        }
        if (eval_ret->IsPromise()) {
            v8::Local<v8::Promise> eval_prom = eval_ret.As<v8::Promise>();
            const v8::Promise::PromiseState st = eval_prom->State();
            if (st == v8::Promise::kRejected) {
                markRejectedModulePromiseHandled(c, isolate, eval_prom);
                (void)resolver->Reject(context, eval_prom->Result());
            } else if (st == v8::Promise::kPending) {
                auto *hold = new (std::nothrow) DynamicImportHold();
                if (!hold) {
                    (void)resolver->Reject(context, v8::Exception::Error(newV8String(isolate, "out of memory", 13)));
                    return resolver->GetPromise();
                }
                hold->ctx = c;
                hold->resolver.Reset(isolate, resolver);
                hold->mod.Reset(isolate, mod);
                v8::Local<v8::External> tok = v8compat::newExternal(isolate, hold);
                v8::Local<v8::Function> on_fulfill, on_reject;
                if (!v8::Function::New(context, dynImportResolveCb, tok).ToLocal(&on_fulfill) ||
                    !v8::Function::New(context, dynImportRejectCb, tok).ToLocal(&on_reject)) {
                    hold->resolver.Reset();
                    hold->mod.Reset();
                    delete hold;
                    (void)resolver->Reject(context, v8::Exception::Error(newV8String(isolate, "failed to attach dynamic import continuation", 44)));
                    return resolver->GetPromise();
                }
                {
                    std::lock_guard<std::mutex> lock(c->box_mu);
                    linkNode(c->dyn_import_head, hold);
                }
                hold->token.Reset(isolate, tok);
                hold->token.SetWeak(hold, dynImportWeakPass1, v8::WeakCallbackType::kParameter);
                v8::Local<v8::Promise> chained;
                if (!eval_prom->Then(context, on_fulfill, on_reject).ToLocal(&chained)) {
                    if (!hold->settled) {
                        hold->settled = true;
                        (void)resolver->Reject(context, v8::Exception::Error(newV8String(isolate, "failed to chain dynamic import promise", 38)));
                        hold->resolver.Reset();
                        hold->mod.Reset();
                    }
                }
            } else {
                (void)resolver->Resolve(context, mod->GetModuleNamespace());
            }
        } else {
            (void)resolver->Resolve(context, mod->GetModuleNamespace());
        }
        return resolver->GetPromise();
        } catch (...) {
            (void)resolver->Reject(context, v8::Exception::Error(newV8String(isolate, "Out of memory", 13)));
            return resolver->GetPromise();
        }
    });
    {
        v8::Locker locker(rt->isolate);
        v8::Isolate::Scope iscope(rt->isolate);
        v8::HandleScope hs(rt->isolate);
        rt->external_tag.Reset(rt->isolate, v8::Private::New(rt->isolate));
        rt->native_handle_tag.Reset(rt->isolate, v8::Private::New(rt->isolate));
        rt->host_obj_tag.Reset(rt->isolate, v8::Private::New(rt->isolate));
    }
    return rt;
    } catch (...) {
        v8_runtime_free(rt);
        return nullptr;
    }
}

void v8SampleInterruptCb(v8::Isolate *, void *data) {
    auto *rt = static_cast<JsbayV8Runtime *>(data);
    if (!rt) return;
    V8SampleCb cb = nullptr;
    int32_t instance_id = -1;
    {
        std::lock_guard<std::mutex> lock(rt->watchdog_mu);
        if (!rt->sample_active || !rt->sample_cb || rt->sample_instance_id < 0) return;
        cb = rt->sample_cb;
        instance_id = rt->sample_instance_id;
    }
    cb(instance_id);
}

void wakeActiveInspector(JsbayV8Runtime *rt) {
    std::lock_guard<std::mutex> ilock(rt->active_inspector_mu);
    if (rt->active_inspector) {
        v8_inspector_wake_pause(rt->active_inspector);
    }
}

void triggerDeadlineTermination(JsbayV8Runtime *rt, uint64_t fired_seq) {
    bool triggered = false;
    v8::Isolate *iso = rt->isolate;
    {
        std::lock_guard<std::mutex> tlock(rt->terminate_mu);
        if (rt->cancelled_seq < fired_seq) {
            rt->terminate_requested.store(true, std::memory_order_release);
            if (iso) iso->TerminateExecution();
            triggered = true;
        }
    }
    if (triggered) {
        wakeActiveInspector(rt);
    }
}

void ensureWatchdogStartedLocked(JsbayV8Runtime *rt) {
    if (rt->watchdog_started) return;
    try {
        rt->watchdog_thread = std::thread([rt]() {
            constexpr auto kSamplePeriod = std::chrono::milliseconds(1);
            std::unique_lock<std::mutex> lock(rt->watchdog_mu);
            while (!rt->watchdog_stop) {
                if (!rt->deadline_armed && !rt->sample_active) {
                    rt->watchdog_cv.wait(lock, [rt]() {
                        return rt->watchdog_stop || rt->deadline_armed || rt->sample_active;
                    });
                    continue;
                }
                const auto now = std::chrono::steady_clock::now();
                if (rt->deadline_armed && now >= rt->deadline_tp) {
                    const uint64_t fired_seq = rt->deadline_seq;
                    rt->deadline_armed = false;
                    lock.unlock();
                    triggerDeadlineTermination(rt, fired_seq);
                    lock.lock();
                    continue;
                }
                auto next_wake = rt->deadline_armed ? rt->deadline_tp : (now + kSamplePeriod);
                if (rt->sample_active) {
                    const auto sample_wake = now + kSamplePeriod;
                    if (!rt->deadline_armed || sample_wake < next_wake) next_wake = sample_wake;
                }
                rt->watchdog_cv.wait_until(lock, next_wake);
                if (rt->watchdog_stop) break;
                if (rt->deadline_armed && std::chrono::steady_clock::now() >= rt->deadline_tp) {
                    const uint64_t fired_seq = rt->deadline_seq;
                    rt->deadline_armed = false;
                    lock.unlock();
                    triggerDeadlineTermination(rt, fired_seq);
                    lock.lock();
                } else if (rt->sample_active && rt->isolate) {
                    v8::Isolate *iso = rt->isolate;
                    lock.unlock();
                    iso->RequestInterrupt(v8SampleInterruptCb, rt);
                    lock.lock();
                }
            }
        });
        rt->watchdog_started = true;
    } catch (...) {
        rt->watchdog_started = false;
    }
}

extern "C" void v8_runtime_free(JsbayV8Runtime *rt) {
    if (!rt) return;
    {
        std::lock_guard<std::mutex> lock(rt->watchdog_mu);
        rt->watchdog_stop = true;
        rt->deadline_armed = false;
        rt->sample_active = false;
    }
    rt->watchdog_cv.notify_all();
    if (rt->watchdog_thread.joinable()) {
        rt->watchdog_thread.join();
    }
    if (rt->isolate) {
        {
            v8::Locker locker(rt->isolate);
            v8::Isolate::Scope iscope(rt->isolate);
            rt->external_tag.Reset();
            rt->native_handle_tag.Reset();
            rt->host_obj_tag.Reset();
        }
        rt->isolate->Dispose();
        rt->isolate = nullptr;
    }
    delete rt->allocator;
    rt->allocator = nullptr;
    delete rt;
}

extern "C" void v8_runtime_gc(JsbayV8Runtime *rt) {
    if (!rt || !rt->isolate) return;
    v8::Locker locker(rt->isolate);
    v8::Isolate::Scope iscope(rt->isolate);
    rt->isolate->LowMemoryNotification();
}

extern "C" void v8_runtime_terminate(JsbayV8Runtime *rt) {
    if (!rt || !rt->isolate) return;
    {
        std::lock_guard<std::mutex> tlock(rt->terminate_mu);
        rt->terminate_requested.store(true, std::memory_order_seq_cst);
        rt->isolate->TerminateExecution();
    }
    wakeActiveInspector(rt);
}

extern "C" void v8_runtime_cancel_terminate(JsbayV8Runtime *rt) {
    if (!rt || !rt->isolate) return;
    uint64_t seq = 0;
    {
        std::lock_guard<std::mutex> wlock(rt->watchdog_mu);
        const auto now = std::chrono::steady_clock::now();
        if (rt->deadline_armed && now < rt->deadline_tp) {
            seq = rt->deadline_seq > 0 ? rt->deadline_seq - 1 : 0;
        } else {
            rt->deadline_armed = false;
            seq = ++rt->deadline_seq;
        }
    }
    std::lock_guard<std::mutex> tlock(rt->terminate_mu);
    if (seq > rt->cancelled_seq) rt->cancelled_seq = seq;
    rt->terminate_requested.store(false, std::memory_order_release);
    rt->isolate->CancelTerminateExecution();
}

extern "C" bool v8_runtime_watch_deadline(JsbayV8Runtime *rt, uint64_t timeout_ms) {
    if (!rt || !rt->isolate) return false;
    uint64_t cancel_seq = 0;
    {
        std::lock_guard<std::mutex> lock(rt->watchdog_mu);
        if (rt->watchdog_stop) return false;
        const uint64_t seq = ++rt->deadline_seq;
        if (timeout_ms == 0) {
            rt->deadline_armed = false;
            cancel_seq = seq;
            rt->watchdog_cv.notify_all();
        } else {
            ensureWatchdogStartedLocked(rt);
            if (!rt->watchdog_started) return false;
            constexpr uint64_t kMaxWaitMs = 365ULL * 24 * 60 * 60 * 1000;
            const uint64_t clamped = timeout_ms > kMaxWaitMs ? kMaxWaitMs : timeout_ms;
            rt->deadline_armed = true;
            rt->deadline_tp = std::chrono::steady_clock::now() + std::chrono::milliseconds(clamped);
            rt->watchdog_cv.notify_all();
            return true;
        }
    }
    std::lock_guard<std::mutex> tlock(rt->terminate_mu);
    if (cancel_seq > rt->cancelled_seq) rt->cancelled_seq = cancel_seq;
    return true;
}

extern "C" void v8_runtime_set_sample_watch(JsbayV8Runtime *rt, bool active, int32_t instance_id, V8SampleCb cb) {
    if (!rt || !rt->isolate) return;
    std::lock_guard<std::mutex> lock(rt->watchdog_mu);
    if (rt->watchdog_stop) return;
    rt->sample_active = active && cb != nullptr && instance_id >= 0;
    rt->sample_instance_id = instance_id;
    rt->sample_cb = cb;
    if (rt->sample_active) {
        ensureWatchdogStartedLocked(rt);
    }
    rt->watchdog_cv.notify_all();
}

extern "C" uint64_t v8_runtime_allocated_bytes(JsbayV8Runtime *rt) {
    uint64_t alloc = 0;
    queryHeapStats(rt, &alloc, nullptr, nullptr);
    return alloc;
}

extern "C" uint64_t v8_runtime_heap_size(JsbayV8Runtime *rt) {
    uint64_t heap = 0;
    queryHeapStats(rt, nullptr, &heap, nullptr);
    return heap;
}

extern "C" void v8_runtime_memory_usage(JsbayV8Runtime *rt, uint64_t *out_allocated_bytes, uint64_t *out_heap_size, uint64_t *out_malloc_bytes) {
    queryHeapStats(rt, out_allocated_bytes, out_heap_size, out_malloc_bytes);
}

extern "C" JsbayV8Context *v8_context_new(JsbayV8Runtime *rt) {
    if (!rt || !rt->isolate) return nullptr;
    auto *c = new (std::nothrow) JsbayV8Context();
    if (!c) return nullptr;
    c->rt = rt;
    try {
    v8::Locker locker(rt->isolate);
    v8::Isolate::Scope iscope(rt->isolate);
    v8::HandleScope hs(rt->isolate);
    v8::Local<v8::Context> ctx = v8::Context::New(rt->isolate);
    if (ctx.IsEmpty()) {
        delete c;
        return nullptr;
    }
    v8compat::setEmbedderPointer(ctx, 1, c);
    c->context.Reset(rt->isolate, ctx);
    v8::Context::Scope cscope(ctx);

    v8::Local<v8::Object> global = ctx->Global();
    v8::Local<v8::Value> json_val;
    if (global->Get(ctx, newV8String(rt->isolate, "JSON", 4)).ToLocal(&json_val) && json_val->IsObject()) {
        v8::Local<v8::Object> json_obj = json_val.As<v8::Object>();
        v8::Local<v8::Value> str_fn, parse_fn;
        if (json_obj->Get(ctx, newV8String(rt->isolate, "stringify", 9)).ToLocal(&str_fn) && str_fn->IsFunction()) {
            c->pristine_stringify.Reset(rt->isolate, str_fn.As<v8::Function>());
        }
        if (json_obj->Get(ctx, newV8String(rt->isolate, "parse", 5)).ToLocal(&parse_fn) && parse_fn->IsFunction()) {
            c->pristine_parse.Reset(rt->isolate, parse_fn.As<v8::Function>());
        }
    }
    v8::Local<v8::Value> obj_val;
    if (global->Get(ctx, newV8String(rt->isolate, "Object", 6)).ToLocal(&obj_val) && obj_val->IsObject()) {
        v8::Local<v8::Value> keys_fn;
        if (obj_val.As<v8::Object>()->Get(ctx, newV8String(rt->isolate, "keys", 4)).ToLocal(&keys_fn) && keys_fn->IsFunction()) {
            c->pristine_object_keys.Reset(rt->isolate, keys_fn.As<v8::Function>());
        }
    }
    v8::Local<v8::Value> reflect_val;
    if (global->Get(ctx, newV8String(rt->isolate, "Reflect", 7)).ToLocal(&reflect_val) && reflect_val->IsObject()) {
        v8::Local<v8::Value> set_fn;
        if (reflect_val.As<v8::Object>()->Get(ctx, newV8String(rt->isolate, "set", 3)).ToLocal(&set_fn) && set_fn->IsFunction()) {
            c->pristine_reflect_set.Reset(rt->isolate, set_fn.As<v8::Function>());
        }
    }
    v8::Local<v8::Value> fn_ctor_val;
    if (global->Get(ctx, newV8String(rt->isolate, "Function", 8)).ToLocal(&fn_ctor_val) && fn_ctor_val->IsObject()) {
        v8::Local<v8::Value> proto_val;
        if (fn_ctor_val.As<v8::Object>()->Get(ctx, newV8String(rt->isolate, "prototype", 9)).ToLocal(&proto_val) && proto_val->IsObject()) {
            v8::Local<v8::Value> bind_fn;
            if (proto_val.As<v8::Object>()->Get(ctx, newV8String(rt->isolate, "bind", 4)).ToLocal(&bind_fn) && bind_fn->IsFunction()) {
                c->pristine_function_bind.Reset(rt->isolate, bind_fn.As<v8::Function>());
            }
        }
    }
    v8::Local<v8::Value> console_val;
    if (global->Get(ctx, newV8String(rt->isolate, "console", 7)).ToLocal(&console_val) && console_val->IsObject()) {
        c->pristine_v8_console.Reset(rt->isolate, console_val.As<v8::Object>());
    }
    {
        v8::TryCatch tc_init(rt->isolate);
        v8::Local<v8::Script> probe_ta_inc;
        const char *ta_src = "Object.getPrototypeOf(Uint8Array.prototype).includes";
        if (v8::Script::Compile(ctx, newV8String(rt->isolate, ta_src, std::strlen(ta_src))).ToLocal(&probe_ta_inc)) {
            v8::Local<v8::Value> fn_v;
            if (probe_ta_inc->Run(ctx).ToLocal(&fn_v) && fn_v->IsFunction()) {
                c->pristine_ta_includes.Reset(rt->isolate, fn_v.As<v8::Function>());
            }
        }
        v8::Local<v8::Script> probe_dv_bl;
        const char *dv_src = "Object.getOwnPropertyDescriptor(DataView.prototype,'byteLength').get";
        if (v8::Script::Compile(ctx, newV8String(rt->isolate, dv_src, std::strlen(dv_src))).ToLocal(&probe_dv_bl)) {
            v8::Local<v8::Value> fn_v;
            if (probe_dv_bl->Run(ctx).ToLocal(&fn_v) && fn_v->IsFunction()) {
                c->pristine_dv_byte_length.Reset(rt->isolate, fn_v.As<v8::Function>());
            }
        }
    }
    return c;
    } catch (...) {
        v8_context_free(c);
        return nullptr;
    }
}

extern "C" void v8_context_free(JsbayV8Context *c) {
    if (!c) return;
    if (c->rt && c->rt->isolate) {
        v8::Locker locker(c->rt->isolate);
        v8::Isolate::Scope iscope(c->rt->isolate);
        v8::HandleScope hs(c->rt->isolate);

        while (WeakNode *n = c->weak_head) {
            unlinkNode(c->weak_head, n);
            n->ctx = nullptr;
            releaseWeakNode(n);
            delete n;
        }
        while (WeakNode *n = c->weak_ref_head) {
            unlinkNode(c->weak_ref_head, n);
            n->ctx = nullptr;
            n->fired = true;
            n->weak.Reset();
            delete n;
        }
        while (ExternalBox *e = c->ext_head) {
            unlinkNode(c->ext_head, e);
            e->ctx = nullptr;
            releaseExternalNode(e);
            delete e;
        }
        while (NativeFnBox *f = c->fn_head) {
            unlinkNode(c->fn_head, f);
            releaseNativeFnNode(f);
            f->ctx = nullptr;
            delete f;
        }
        while (HostObjBox *h = c->host_head) {
            unlinkNode(c->host_head, h);
            h->ctx = nullptr;
            releaseHostObjNode(h);
            delete h;
        }
        while (NativeHandleBox *nh = c->nh_head) {
            unlinkNode(c->nh_head, nh);
            nh->ctx = nullptr;
            releaseNativeHandleNode(nh);
            delete nh;
        }
        while (ResolverHold *rh = c->resolver_head) {
            unlinkNode(c->resolver_head, rh);
            rh->ctx = nullptr;
            rh->holder.Reset();
            rh->res.Reset();
            delete rh;
        }
        while (DynamicImportHold *dh = c->dyn_import_head) {
            unlinkNode(c->dyn_import_head, dh);
            dh->ctx = nullptr;
            dh->token.Reset();
            dh->resolver.Reset();
            dh->mod.Reset();
            delete dh;
        }
        {
            std::lock_guard<std::mutex> lock(c->box_mu);
            while (V8RootIdentity *id = c->root_id_head) {
                unlinkNode(c->root_id_head, id);
                id->ctx = nullptr;
                id->ref.Reset();
            }
            while (V8ValBox *b = c->boxes_head) {
                unlinkNode(c->boxes_head, b);
                b->global.Reset();
                b->unlinked = true;
                b->owner_ctx = nullptr;
            }
            while (V8KeyBox *k = c->keys_head) {
                unlinkNode(c->keys_head, k);
                k->key.Reset();
                k->ctx = nullptr;
            }
        }
        for (auto &kv : c->identity_buckets) {
            for (IdentityNode *node : kv.second) {
                if (!node) continue;
                node->ctx = nullptr;
                node->ref.Reset();
                delete node;
            }
        }
        c->identity_buckets.clear();
        for (auto &lm : c->loaded_modules) lm.mod.Reset();
        c->loaded_modules.clear();
        for (auto &fm : c->failed_modules) fm.second.exception.Reset();
        c->failed_modules.clear();
        {
            std::lock_guard<std::mutex> lock(c->rejection_mu);
            for (auto &pr : c->pending_rejections) pr.promise.Reset();
            c->pending_rejections.clear();
            for (ReportedRejectionNode *rn : c->reported_rejections) {
                if (!rn) continue;
                rn->ctx = nullptr;
                rn->promise.Reset();
                delete rn;
            }
            c->reported_rejections.clear();
        }
        c->pending_throw_value.Reset();
        c->pristine_stringify.Reset();
        c->pristine_parse.Reset();
        c->pristine_object_keys.Reset();
        c->pristine_reflect_set.Reset();
        c->pristine_v8_console.Reset();
        c->pristine_ta_includes.Reset();
        c->pristine_dv_byte_length.Reset();
        c->tmpl_internal1.Reset();
        c->tmpl_host_obj.Reset();
        if (!c->context.IsEmpty()) {
            v8compat::setEmbedderPointer(c->context.Get(c->rt->isolate), 1, nullptr);
            c->context.Reset();
        }
    }
    if (tls_entered_ctx == c) {
        tls_entered_ctx = nullptr;
        tls_entered_isolate = nullptr;
    }
    c->suspend_unlocker.reset();
    delete c;
}

extern "C" void v8_context_suspend_owner(JsbayV8Context *c) {
    if (!c || !c->rt || !c->rt->isolate) return;
    v8::Isolate *iso = c->rt->isolate;
    if (!v8::Locker::IsLocked(iso) || c->suspend_unlocker.has_value()) return;
    c->suspend_saved_ctx = tls_entered_ctx;
    c->suspend_saved_isolate = tls_entered_isolate;
    tls_entered_ctx = nullptr;
    tls_entered_isolate = nullptr;
    if (v8::Isolate::GetCurrent() == iso) {
        iso->Exit();
        c->suspend_exited_isolate = true;
    } else {
        c->suspend_exited_isolate = false;
    }
    c->suspend_unlocker.emplace(iso);
}

extern "C" void v8_context_resume_owner(JsbayV8Context *c) {
    if (!c || !c->rt || !c->rt->isolate || !c->suspend_unlocker.has_value()) return;
    v8::Isolate *iso = c->rt->isolate;
    c->suspend_unlocker.reset();
    if (c->suspend_exited_isolate) {
        iso->Enter();
        c->suspend_exited_isolate = false;
    }
    tls_entered_ctx = c->suspend_saved_ctx;
    tls_entered_isolate = c->suspend_saved_isolate;
    c->suspend_saved_ctx = nullptr;
    c->suspend_saved_isolate = nullptr;
}

extern "C" void v8_context_set_opaque(JsbayV8Context *ctx, void *opaque) {
    if (ctx) ctx->opaque = opaque;
}
extern "C" void *v8_context_get_opaque(JsbayV8Context *ctx) {
    return ctx ? ctx->opaque : nullptr;
}

v8::Isolate *v8_context_isolate(JsbayV8Context *c) {
    return (c && c->rt) ? c->rt->isolate : nullptr;
}
v8::Local<v8::Context> v8_context_local(JsbayV8Context *c) {
    return c->context.Get(c->rt->isolate);
}
JsbayV8Runtime *v8_context_runtime(JsbayV8Context *c) {
    return c ? c->rt : nullptr;
}
bool v8_runtime_is_terminate_requested(JsbayV8Runtime *rt) {
    return rt && rt->terminate_requested.load(std::memory_order_acquire);
}
void v8_context_set_inspector(JsbayV8Context *c, JsbayV8Inspector *inspector) {
    if (!c) return;
    if (c->rt) {
        std::lock_guard<std::mutex> lock(c->rt->active_inspector_mu);
        c->rt->active_inspector = inspector;
        c->inspector = inspector;
    } else {
        c->inspector = inspector;
    }
}
JsbayV8Inspector *v8_context_get_inspector(JsbayV8Context *c) {
    return c ? c->inspector : nullptr;
}
void v8_context_set_console_forward(JsbayV8Context *c, void (*fn)(JsbayV8Inspector *, JsbayV8Context *, const V8Value *, size_t, int)) {
    if (c) c->console_forward = fn;
}
void v8_inspector_pump_platform(JsbayV8Context *c) {
    if (!c || !c->rt || !c->rt->isolate || !g_v8_platform) return;
    while (v8::platform::PumpMessageLoop(g_v8_platform, c->rt->isolate)) {}
}
v8::Local<v8::Value> v8_value_to_local(JsbayV8Context *c, V8Value v) {
    return toLocal(c, v);
}
v8::Local<v8::Object> v8_context_pristine_console(JsbayV8Context *c) {
    if (!c || !c->rt || c->pristine_v8_console.IsEmpty()) return {};
    return c->pristine_v8_console.Get(c->rt->isolate);
}

extern "C" void v8_inspector_console(JsbayV8Context *ctx, const V8Value *args, size_t argc, int level) {
    if (!ctx || !ctx->inspector || !ctx->console_forward) return;
    ctx->console_forward(ctx->inspector, ctx, args, argc, level);
}

#if defined(JSBAY_INSPECTOR) && JSBAY_INSPECTOR == 0
extern "C" JsbayV8Inspector *v8_inspector_start(JsbayV8Context *, int32_t, V8InspectorEmitFn, V8InspectorCloseFn, V8InspectorEnqueueFn, void *, V8InspectorParseFn, size_t, size_t) {
    return nullptr;
}
extern "C" bool v8_inspector_session_open(JsbayV8Inspector *, uint64_t) { return false; }
extern "C" bool v8_inspector_message(JsbayV8Inspector *, uint64_t, const char *, size_t) { return false; }
extern "C" void v8_inspector_session_close(JsbayV8Inspector *, uint64_t) {}
extern "C" void v8_inspector_delivery_complete(JsbayV8Inspector *, uint64_t, uint64_t) {}
extern "C" void v8_inspector_set_delivery_observer(JsbayV8Inspector *, bool) {}
extern "C" void v8_inspector_close_sessions(JsbayV8Inspector *) {}
extern "C" void v8_inspector_stop(JsbayV8Inspector *) {}
void v8_inspector_wake_pause(JsbayV8Inspector *) {}
#endif

extern "C" V8EvalResult v8_eval(JsbayV8Context *c, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    return evalSourceImpl(c, src, src_len, filename, filename_len, true);
}
extern "C" V8EvalResult v8_eval_discarding_result(JsbayV8Context *c, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    return evalSourceImpl(c, src, src_len, filename, filename_len, false);
}
extern "C" void v8_eval_result_free(V8EvalResult r) {
    std::free(r.result);
    if (r.err_len != std::numeric_limits<size_t>::max()) std::free(r.err);
}

extern "C" V8ValueResult v8_eval_value(JsbayV8Context *c, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    V8ValueResult out{nullptr, nullptr};
    if (!c || !c->rt || !c->rt->isolate) {
        out.err = dupCppString("no context");
        return out;
    }
    try {
        ScopeGuard guard(c);
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);
        std::string fname(filename ? filename : "", filename_len);
        if (fname.empty()) fname = "<eval>";

        v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, fname.data(), fname.size()));
        v8::Local<v8::String> code = newV8String(isolate, src ? src : "", src_len);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Script> script;
        if (!v8::Script::Compile(ctx, code, &origin).ToLocal(&script)) {
            if (!tc.Exception().IsEmpty()) out.value = retainLocal(c, tc.Exception());
            out.err = dupCppString(formatTryCatch(c, tc, fname.c_str()));
            return out;
        }
        if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
            out.err = dupCppString("Script execution terminated");
            return out;
        }
        v8::Local<v8::Value> result;
        if (!script->Run(ctx).ToLocal(&result)) {
            if (!tc.Exception().IsEmpty()) out.value = retainLocal(c, tc.Exception());
            out.err = dupCppString((tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire))
                ? std::string("Script execution terminated")
                : formatTryCatch(c, tc, fname.c_str()));
            return out;
        }
        out.value = retainLocal(c, result);
        return out;
    } catch (...) {
        if (out.value) {
            v8_free_value(c, out.value);
            out.value = nullptr;
        }
        out.err = dupCppString("Out of memory");
        return out;
    }
}

extern "C" void v8_value_result_free_err(V8ValueResult r) {
    std::free(r.err);
}

extern "C" V8Value v8_undefined(void) { return nullptr; }
extern "C" V8Value v8_null(void) { return kNullSentinel; }

extern "C" V8Value v8_new_bool(JsbayV8Context *c, bool v) {
    if (!c || !c->rt) return nullptr;
    return v ? kTrueSentinel : kFalseSentinel;
}
extern "C" V8Value v8_new_int32(JsbayV8Context *c, int32_t v) {
    if (!c || !c->rt) return nullptr;
    return makeLazyNumberBox(c, static_cast<double>(v));
}
extern "C" V8Value v8_new_float64(JsbayV8Context *c, double v) {
    if (!c || !c->rt) return nullptr;
    return makeLazyNumberBox(c, v);
}
extern "C" V8Value v8_new_string(JsbayV8Context *c, const char *utf8, size_t len) {
    if (!c || !c->rt || (len != 0 && !utf8)) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::String> out;
    if (!tryNewV8String(c->rt->isolate, utf8, len, &out)) {
        return nullptr;
    }
    return retainLocal(c, out);
}
extern "C" V8Value v8_new_string_utf16(JsbayV8Context *c, const uint16_t *utf16, size_t len) {
    if (!c || !c->rt || (len != 0 && !utf16)) return nullptr;
    ScopeGuard guard(c);
    if (len == 0) return retainLocal(c, v8::String::Empty(c->rt->isolate));
    if (len > static_cast<size_t>(v8::String::kMaxLength)) return nullptr;
    v8::Local<v8::String> out;
    if (!v8::String::NewFromTwoByte(c->rt->isolate, utf16, v8::NewStringType::kNormal, static_cast<int>(len)).ToLocal(&out)) {
        return nullptr;
    }
    return retainLocal(c, out);
}
extern "C" V8Value v8_new_object(JsbayV8Context *c) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, v8::Object::New(c->rt->isolate));
}
extern "C" V8Value v8_new_array(JsbayV8Context *c, uint32_t len) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    if (len <= static_cast<uint32_t>(std::numeric_limits<int>::max())) {
        return retainLocal(c, v8::Array::New(isolate, static_cast<int>(len)));
    }
    v8::Local<v8::Array> arr = v8::Array::New(isolate, 0);
    v8::Local<v8::Context> ctx = v8_context_local(c);
    if (!arr->Set(ctx, v8::String::NewFromUtf8Literal(isolate, "length"), v8::Integer::NewFromUnsigned(isolate, len)).FromMaybe(false)) {
        return nullptr;
    }
    return retainLocal(c, arr);
}
extern "C" V8Value v8_dup(JsbayV8Context *c, V8Value v) {
    if (isPrimitiveSentinel(v)) return v;
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagWeakBorrowed) != 0) {
        WeakNode *node = box->borrowed_weak;
        if (!node || !node->ctx || !node->ctx->rt || node->fired || node->weak.IsEmpty()) return nullptr;
        JsbayV8Context *owner = node->ctx;
        ScopeGuard guard(owner);
        v8::Local<v8::Value> lv = node->weak.Get(owner->rt->isolate);
        if (lv.IsEmpty()) return nullptr;
        return retainLocal(owner, lv);
    }
    if ((box->flags & kFlagStackBorrowed) != 0) {
        JsbayV8Context *owner = box->owner_ctx ? box->owner_ctx : c;
        if (!owner || !owner->rt) return nullptr;
        ScopeGuard guard(owner);
        return retainLocal(owner, box->borrowed_local);
    }
    if ((box->flags & kFlagBorrowedLocal) != 0 && box->owner_ctx && box->isolate) {
        box->global.Reset(box->isolate, box->borrowed_local);
        box->borrowed_local.Clear();
        box->flags &= ~kFlagBorrowedLocal;
        box->unlinked = false;
        std::lock_guard<std::mutex> lock(box->owner_ctx->box_mu);
        linkNode(box->owner_ctx->boxes_head, box);
    }
    box->refcount.fetch_add(1, std::memory_order_relaxed);
    return v;
}
extern "C" void v8_free_value(JsbayV8Context *c, V8Value v) {
    if (isPrimitiveSentinel(v)) return;
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & (kFlagStackBorrowed | kFlagWeakBorrowed)) != 0) return;
    if (box->refcount.fetch_sub(1, std::memory_order_acq_rel) != 1) return;
    if (!box->unlinked && box->owner_ctx && (!c || c == box->owner_ctx)) {
        JsbayV8Context *owner = box->owner_ctx;
        {
            std::lock_guard<std::mutex> lock(owner->box_mu);
            if (!box->unlinked) {
                unlinkNode(owner->boxes_head, box);
                box->unlinked = true;
            }
        }
        if (owner->rt && owner->rt->isolate) {
            std::optional<v8::Locker> locker;
            if (tls_entered_isolate != owner->rt->isolate) locker.emplace(owner->rt->isolate);
            box->global.Reset();
        }
    }
    freeBoxToPool(box);
}

extern "C" bool v8_is_undefined(V8Value v) {
    if (isUndefinedLike(v)) return true;
    if (isPrimitiveSentinel(v)) return false;
    return (static_cast<V8ValBox *>(v)->flags & kFlagUndefined) != 0;
}
extern "C" bool v8_is_null(V8Value v) { return v == kNullSentinel; }
extern "C" bool v8_is_bool(V8Value v) {
    if (v == kFalseSentinel || v == kTrueSentinel) return true;
    if (isPrimitiveSentinel(v)) return false;
    return (static_cast<V8ValBox *>(v)->flags & kFlagBool) != 0;
}
extern "C" bool v8_is_number(V8Value v) { return !isPrimitiveSentinel(v) && (static_cast<V8ValBox *>(v)->flags & kFlagNumber) != 0; }
extern "C" bool v8_is_string(V8Value v) { return !isPrimitiveSentinel(v) && (static_cast<V8ValBox *>(v)->flags & kFlagString) != 0; }
extern "C" bool v8_is_symbol(V8Value v) { return !isPrimitiveSentinel(v) && (static_cast<V8ValBox *>(v)->flags & kFlagSymbol) != 0; }
extern "C" bool v8_is_object(V8Value v) { return !isPrimitiveSentinel(v) && (static_cast<V8ValBox *>(v)->flags & kFlagObject) != 0; }
extern "C" bool v8_is_bigint(V8Value v) { return !isPrimitiveSentinel(v) && (static_cast<V8ValBox *>(v)->flags & kFlagBigInt) != 0; }

extern "C" bool v8_is_array(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || isPrimitiveSentinel(v)) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsArray();
}
extern "C" bool v8_is_function(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || isPrimitiveSentinel(v)) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsFunction();
}
extern "C" bool v8_is_constructor(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || isPrimitiveSentinel(v)) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    return lv->IsObject() && lv.As<v8::Object>()->IsConstructor();
}

extern "C" bool v8_to_bool(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || isUndefinedLike(v) || v == kNullSentinel || v == kFalseSentinel) return false;
    if (v == kTrueSentinel) return true;
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagNumber) != 0) return box->num_val != 0.0 && !std::isnan(box->num_val);
    if ((box->flags & kFlagUndefined) != 0) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->BooleanValue(c->rt->isolate);
}
extern "C" bool v8_to_int32(JsbayV8Context *c, V8Value v, int32_t *out) {
    if (!c || !c->rt || !v || !out) return false;
    if (v == kNullSentinel || v == kUndefinedSentinel || v == kFalseSentinel) {
        *out = 0;
        return true;
    }
    if (v == kTrueSentinel) {
        *out = 1;
        return true;
    }
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagNumber) != 0) {
        *out = jsDoubleToInt32(box->num_val);
        return true;
    }
    ScopeGuard guard(c);
    v8::TryCatch tc(c->rt->isolate);
    int32_t res = 0;
    if (!toLocal(c, v)->Int32Value(c->context.Get(c->rt->isolate)).To(&res)) return false;
    *out = res;
    return true;
}
extern "C" bool v8_to_float64(JsbayV8Context *c, V8Value v, double *out) {
    if (!c || !c->rt || !v || !out) return false;
    if (v == kUndefinedSentinel) {
        *out = std::numeric_limits<double>::quiet_NaN();
        return true;
    }
    if (v == kNullSentinel || v == kFalseSentinel) {
        *out = 0.0;
        return true;
    }
    if (v == kTrueSentinel) {
        *out = 1.0;
        return true;
    }
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagNumber) != 0) {
        *out = box->num_val;
        return true;
    }
    ScopeGuard guard(c);
    v8::TryCatch tc(c->rt->isolate);
    v8::Local<v8::Value> lv = toLocal(c, v);
    double res = 0.0;
    if (!lv->NumberValue(c->context.Get(c->rt->isolate)).To(&res)) {
        if (tc.HasCaught()) {
            c->has_pending_throw = true;
            c->pending_throw_value.Reset(c->rt->isolate, tc.Exception());
        }
        return false;
    }
    *out = res;
    return true;
}

extern "C" char *v8_value_to_utf8(JsbayV8Context *c, V8Value v) {
    size_t len = 0;
    return v8_value_to_utf8_n(c, v, &len);
}
extern "C" char *v8_value_to_utf8_n(JsbayV8Context *c, V8Value v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Value> lv = toLocal(c, v);
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::String> str;
    if (lv->IsString()) {
        str = lv.As<v8::String>();
    } else if (lv->IsSymbol()) {
        if (!lv.As<v8::Symbol>()->ToDetailString(ctx).ToLocal(&str)) return nullptr;
    } else {
        if (!lv->ToString(ctx).ToLocal(&str)) return nullptr;
    }
    return dupV8StringUtf8(isolate, str, out_len);
}
extern "C" uint16_t *v8_value_to_utf16_n(JsbayV8Context *c, V8Value v, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || isPrimitiveSentinel(v)) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsString()) return nullptr;
    v8::Local<v8::String> str = lv.As<v8::String>();
    const int len = str->Length();
    const size_t n = static_cast<size_t>(len);
    auto *out = static_cast<uint16_t *>(std::malloc(n == 0 ? sizeof(uint16_t) : n * sizeof(uint16_t)));
    if (!out) return nullptr;
    if (n > 0) {
        v8compat::stringWriteUtf16(c->rt->isolate, str, out, static_cast<uint32_t>(len));
    }
    if (out_len) *out_len = n;
    return out;
}
extern "C" char *v8_json_stringify(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || c->pristine_stringify.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> args[1] = {toLocal(c, v)};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!c->pristine_stringify.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&res) || !res->IsString()) {
        return nullptr;
    }
    return dupV8StringUtf8(isolate, res.As<v8::String>());
}
extern "C" V8Value v8_json_parse(JsbayV8Context *c, const char *utf8, size_t len) {
    if (!c || !c->rt || c->pristine_parse.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> args[1] = {newV8String(isolate, utf8, len)};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!c->pristine_parse.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&res)) {
        return nullptr;
    }
    return retainLocal(c, res);
}

extern "C" V8Value v8_get_global(JsbayV8Context *c) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, c->context.Get(c->rt->isolate)->Global());
}
extern "C" V8Value v8_get_property(JsbayV8Context *c, V8Value obj, const char *key) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !key) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) return nullptr;
    v8::Local<v8::Value> prop;
    if (!target->Get(ctx, newV8String(isolate, key, std::strlen(key))).ToLocal(&prop)) return nullptr;
    return retainLocal(c, prop);
}

// Strict property write (OrdinarySet with Throw=true), matching the other backends:
//  - null/undefined receivers throw TypeError via ToObject;
//  - other primitive receivers are boxed only for the lookup, while an inherited setter still
//    receives the original primitive as `this`; a write that no setter handles creates no
//    property and is rejected;
//  - a rejected write (frozen/non-writable/sealed/proxy trap returning false) throws TypeError
//    instead of silently succeeding as V8's sloppy Object::Set does.
// Returns true on success. On failure returns false and stores the exception in *out_exc
// (empty when the failure carries no JS exception, e.g. termination).
static bool v8StrictSet(JsbayV8Context *c, v8::Local<v8::Context> ctx, v8::Local<v8::Value> base,
                        v8::Local<v8::Value> key, v8::Local<v8::Value> val, v8::TryCatch &tc,
                        v8::Local<v8::Value> *out_exc) {
    v8::Isolate *isolate = c->rt->isolate;
    *out_exc = v8::Local<v8::Value>();
    if (base.IsEmpty() || key.IsEmpty()) return false;
    if (val.IsEmpty()) val = v8::Undefined(isolate);
    v8::Local<v8::Object> target;
    if (!base->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) *out_exc = tc.Exception();
        return false;
    }
    if (c->pristine_reflect_set.IsEmpty()) return false;
    const bool primitive_receiver = !base->IsObject();
    v8::Local<v8::Value> args[4] = {target, key, val, base};
    v8::Local<v8::Value> result;
    if (!c->pristine_reflect_set.Get(isolate)->Call(ctx, v8::Undefined(isolate), primitive_receiver ? 4 : 3, args).ToLocal(&result)) {
        if (tc.HasCaught()) *out_exc = tc.Exception();
        return false;
    }
    if (!result->BooleanValue(isolate)) {
        *out_exc = v8::Exception::TypeError(newV8String(isolate, "cannot assign to read only property", 34));
        return false;
    }
    return true;
}

extern "C" bool v8_set_property(JsbayV8Context *c, V8Value obj, const char *key, V8Value val) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !key) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(isolate);
    bool ok = false;
    return lv.As<v8::Object>()->Set(ctx, newV8String(isolate, key, std::strlen(key)), toLocal(c, val)).To(&ok) && ok;
}
extern "C" bool v8_has_property(JsbayV8Context *c, V8Value obj, const char *key) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !key) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(isolate);
    bool has = false;
    return lv.As<v8::Object>()->Has(ctx, newV8String(isolate, key, std::strlen(key))).To(&has) && has;
}

extern "C" V8Value v8_call(JsbayV8Context *c, V8Value fn, V8Value this_val, const V8Value *args, size_t argc, char **out_err) {
    if (out_err) *out_err = nullptr;
    if (!c || !c->rt) {
        if (out_err) *out_err = dupCppString("bad call");
        return nullptr;
    }
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> fn_lv = toLocal(c, fn);
    if (!fn_lv->IsFunction()) {
        if (out_err) *out_err = dupCppString("not a function");
        return nullptr;
    }
    ArgStorage<v8::Local<v8::Value>> argv_buf;
    if (!argv_buf.reserve(argc)) {
        if (out_err) *out_err = dupCppString("out of memory");
        return nullptr;
    }
    v8::Local<v8::Value> *argv_ptr = argv_buf.data;
    for (size_t i = 0; i < argc; ++i) {
        argv_ptr[i] = (args && args[i]) ? toLocal(c, args[i]) : v8::Undefined(isolate).As<v8::Value>();
    }
    if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
        if (out_err) *out_err = dupCppString("Script execution terminated");
        return nullptr;
    }
    v8::Local<v8::Value> recv = this_val ? toLocal(c, this_val) : v8::Undefined(isolate).As<v8::Value>();
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!fn_lv.As<v8::Function>()->Call(ctx, recv, static_cast<int>(argc), argc > 0 ? argv_ptr : nullptr).ToLocal(&res)) {
        if (out_err) *out_err = dupCppString((tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire))
            ? std::string("Script execution terminated")
            : formatTryCatch(c, tc, nullptr));
        return nullptr;
    }
    return retainLocal(c, res);
}

extern "C" void v8_process_pending_jobs(JsbayV8Context *c) {
    if (!c || !c->rt || !c->rt->isolate) return;
    ScopeGuard guard(c);
    c->rt->isolate->PerformMicrotaskCheckpoint();
    flushPendingRejections(c);
}

extern "C" V8Value v8_get_index(JsbayV8Context *c, V8Value obj, uint32_t index) {
    if (!c || !c->rt || !obj || obj == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Context> ctx = c->context.Get(c->rt->isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return nullptr;
    v8::TryCatch tc(c->rt->isolate);
    v8::Local<v8::Value> val;
    if (!lv.As<v8::Object>()->Get(ctx, index).ToLocal(&val)) return nullptr;
    return retainLocal(c, val);
}
extern "C" bool v8_get_length(JsbayV8Context *c, V8Value obj, uint32_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || !obj || obj == kNullSentinel || !out_len) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (lv->IsString()) {
        *out_len = static_cast<uint32_t>(lv.As<v8::String>()->Length());
        return true;
    }
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> len_val;
    if (!lv.As<v8::Object>()->Get(ctx, newV8String(isolate, "length", 6)).ToLocal(&len_val)) return false;
    if (len_val->IsUndefined()) return false;
    double d = 0.0;
    if (!len_val->NumberValue(ctx).To(&d)) return false;
    const double tr = std::trunc(d);
    if (!std::isfinite(tr) || tr < 0.0 || tr > static_cast<double>(std::numeric_limits<uint32_t>::max())) {
        return false;
    }
    *out_len = static_cast<uint32_t>(tr);
    return true;
}
extern "C" bool v8_set_index(JsbayV8Context *c, V8Value obj, uint32_t index, V8Value val) {
    if (!c || !c->rt || !obj || obj == kNullSentinel) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Context> ctx = c->context.Get(c->rt->isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(c->rt->isolate);
    bool ok = false;
    return lv.As<v8::Object>()->Set(ctx, index, toLocal(c, val)).To(&ok) && ok;
}
extern "C" bool v8_set_length(JsbayV8Context *c, V8Value obj, uint32_t length) {
    if (!c || !c->rt || !obj || obj == kNullSentinel) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(isolate);
    bool ok = false;
    return lv.As<v8::Object>()->Set(ctx, newV8String(isolate, "length", 6), v8::Integer::NewFromUnsigned(isolate, length)).To(&ok) && ok;
}
extern "C" bool v8_define_data_property(JsbayV8Context *c, V8Value obj, const char *key, V8Value val, bool writable) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !key) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::PropertyDescriptor desc(toLocal(c, val), writable);
    desc.set_enumerable(true);
    desc.set_configurable(true);
    v8::TryCatch tc(isolate);
    bool ok = false;
    return lv.As<v8::Object>()->DefineProperty(ctx, newV8String(isolate, key, std::strlen(key)), desc).To(&ok) && ok;
}
extern "C" bool v8_strict_equal(JsbayV8Context *c, V8Value a, V8Value b) {
    if (isUndefinedLike(a) && isUndefinedLike(b)) return true;
    if (isPrimitiveSentinel(a) || isPrimitiveSentinel(b)) return a == b;
    if (!c || !c->rt) return a == b;
    ScopeGuard guard(c);
    return toLocal(c, a)->StrictEquals(toLocal(c, b));
}
extern "C" bool v8_same_value(JsbayV8Context *c, V8Value a, V8Value b) {
    if (isUndefinedLike(a) && isUndefinedLike(b)) return true;
    if (isPrimitiveSentinel(a) || isPrimitiveSentinel(b)) return a == b;
    if (!c || !c->rt) return a == b;
    ScopeGuard guard(c);
    return toLocal(c, a)->SameValue(toLocal(c, b));
}
extern "C" V8Value v8_new_symbol(JsbayV8Context *c, const char *desc, size_t desc_len) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::String> s = desc ? newV8String(c->rt->isolate, desc, desc_len) : v8::Local<v8::String>();
    return retainLocal(c, v8::Symbol::New(c->rt->isolate, s));
}
extern "C" V8Value v8_symbol_for(JsbayV8Context *c, const char *key, size_t key_len) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, v8::Symbol::For(c->rt->isolate, newV8String(c->rt->isolate, key ? key : "", key_len)));
}

extern "C" bool v8_is_date(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsDate();
}
extern "C" bool v8_date_to_ms(JsbayV8Context *c, V8Value v, int64_t *out) {
    if (!c || !c->rt || !v || v == kNullSentinel || !out) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsDate()) return false;
    double ms = lv.As<v8::Date>()->ValueOf();
    if (!std::isfinite(ms)) return false;
    *out = static_cast<int64_t>(ms);
    return true;
}
extern "C" V8Value v8_new_date(JsbayV8Context *c, int64_t ms) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> d;
    if (!v8::Date::New(c->context.Get(c->rt->isolate), static_cast<double>(ms)).ToLocal(&d)) return nullptr;
    return retainLocal(c, d);
}

extern "C" V8Value v8_new_bigint_i64(JsbayV8Context *c, int64_t v) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, v8::BigInt::New(c->rt->isolate, v));
}
extern "C" V8Value v8_new_bigint_u64(JsbayV8Context *c, uint64_t v) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, v8::BigInt::NewFromUnsigned(c->rt->isolate, v));
}
extern "C" bool v8_bigint_to_i64_ctx(JsbayV8Context *c, V8Value v, int64_t *out) {
    if (!c || !c->rt || !v || v == kNullSentinel || !out) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsBigInt()) return false;
    bool lossless = false;
    const int64_t val = lv.As<v8::BigInt>()->Int64Value(&lossless);
    if (!lossless) return false;
    *out = val;
    return true;
}
extern "C" bool v8_bigint_to_u64_ctx(JsbayV8Context *c, V8Value v, uint64_t *out) {
    if (!c || !c->rt || !v || v == kNullSentinel || !out) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsBigInt()) return false;
    bool lossless = false;
    const uint64_t val = lv.As<v8::BigInt>()->Uint64Value(&lossless);
    if (!lossless) return false;
    *out = val;
    return true;
}

extern "C" bool v8_is_map(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsMap();
}
extern "C" bool v8_is_set(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsSet();
}
extern "C" V8Value v8_new_map(JsbayV8Context *c) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, v8::Map::New(c->rt->isolate));
}
extern "C" V8Value v8_new_set(JsbayV8Context *c) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, v8::Set::New(c->rt->isolate));
}
extern "C" bool v8_map_set(JsbayV8Context *c, V8Value map, V8Value key, V8Value val) {
    if (!c || !c->rt || !map || map == kNullSentinel) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, map);
    if (!lv->IsMap()) return false;
    return !lv.As<v8::Map>()->Set(c->context.Get(c->rt->isolate), toLocal(c, key), toLocal(c, val)).IsEmpty();
}
extern "C" bool v8_set_add(JsbayV8Context *c, V8Value set, V8Value val) {
    if (!c || !c->rt || !set || set == kNullSentinel) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, set);
    if (!lv->IsSet()) return false;
    return !lv.As<v8::Set>()->Add(c->context.Get(c->rt->isolate), toLocal(c, val)).IsEmpty();
}
extern "C" size_t v8_map_size(JsbayV8Context *c, V8Value map) {
    if (!c || !c->rt || !map || map == kNullSentinel) return 0;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, map);
    return lv->IsMap() ? lv.As<v8::Map>()->Size() : 0;
}
extern "C" size_t v8_set_size(JsbayV8Context *c, V8Value set) {
    if (!c || !c->rt || !set || set == kNullSentinel) return 0;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, set);
    return lv->IsSet() ? lv.As<v8::Set>()->Size() : 0;
}
extern "C" char *v8_map_to_json(JsbayV8Context *c, V8Value map) {
    if (!c || !c->rt || !map || map == kNullSentinel || c->pristine_stringify.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, map);
    if (!lv->IsMap()) return nullptr;
    v8::Local<v8::Array> flat = lv.As<v8::Map>()->AsArray();
    const uint32_t pairs = flat->Length() / 2;
    v8::Local<v8::Array> outer = v8::Array::New(isolate, static_cast<int>(pairs));
    for (uint32_t i = 0; i < pairs; ++i) {
        v8::Local<v8::Array> pair = v8::Array::New(isolate, 2);
        v8::Local<v8::Value> k, val;
        if (!flat->Get(ctx, i * 2).ToLocal(&k) || !flat->Get(ctx, i * 2 + 1).ToLocal(&val)) return nullptr;
        bool ok = false;
        if (!pair->CreateDataProperty(ctx, 0, k).To(&ok) || !ok) return nullptr;
        if (!pair->CreateDataProperty(ctx, 1, val).To(&ok) || !ok) return nullptr;
        if (!outer->CreateDataProperty(ctx, i, pair).To(&ok) || !ok) return nullptr;
    }
    v8::Local<v8::Value> args[1] = {outer};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> jsoned;
    if (!c->pristine_stringify.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&jsoned) || !jsoned->IsString()) return nullptr;
    return dupV8StringUtf8(isolate, jsoned.As<v8::String>());
}
extern "C" char *v8_set_to_json(JsbayV8Context *c, V8Value set) {
    if (!c || !c->rt || !set || set == kNullSentinel || c->pristine_stringify.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, set);
    if (!lv->IsSet()) return nullptr;
    v8::Local<v8::Value> args[1] = {lv.As<v8::Set>()->AsArray()};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> jsoned;
    if (!c->pristine_stringify.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&jsoned) || !jsoned->IsString()) return nullptr;
    return dupV8StringUtf8(isolate, jsoned.As<v8::String>());
}
extern "C" V8Value v8_new_map_from_json(JsbayV8Context *c, const char *json, size_t len) {
    if (!c || !c->rt || c->pristine_parse.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> args[1] = {newV8String(isolate, json, len)};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> parsed;
    if (!c->pristine_parse.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&parsed) || !parsed->IsArray()) return nullptr;
    v8::Local<v8::Array> arr = parsed.As<v8::Array>();
    v8::Local<v8::Map> m = v8::Map::New(isolate);
    for (uint32_t i = 0; i < arr->Length(); ++i) {
        v8::Local<v8::Value> entry;
        if (!arr->Get(ctx, i).ToLocal(&entry) || !entry->IsArray()) return nullptr;
        v8::Local<v8::Array> pair = entry.As<v8::Array>();
        v8::Local<v8::Value> k, val;
        if (!pair->Get(ctx, 0).ToLocal(&k) || !pair->Get(ctx, 1).ToLocal(&val)) return nullptr;
        if (m->Set(ctx, k, val).IsEmpty()) return nullptr;
    }
    return retainLocal(c, m);
}
extern "C" V8Value v8_new_set_from_json(JsbayV8Context *c, const char *json, size_t len) {
    if (!c || !c->rt || c->pristine_parse.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> args[1] = {newV8String(isolate, json, len)};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> parsed;
    if (!c->pristine_parse.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&parsed) || !parsed->IsArray()) return nullptr;
    v8::Local<v8::Array> arr = parsed.As<v8::Array>();
    v8::Local<v8::Set> s = v8::Set::New(isolate);
    for (uint32_t i = 0; i < arr->Length(); ++i) {
        v8::Local<v8::Value> item;
        if (!arr->Get(ctx, i).ToLocal(&item)) return nullptr;
        if (s->Add(ctx, item).IsEmpty()) return nullptr;
    }
    return retainLocal(c, s);
}

extern "C" bool v8_map_foreach(JsbayV8Context *c, V8Value map, void *cb_ctx, V8MapForEachFn cb) {
    if (!c || !c->rt || !map || map == kNullSentinel || !cb) return false;
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Array> flat;
    uint32_t pairs = 0;
    {
        ScopeGuard guard(c);
        v8::Local<v8::Value> lv = toLocal(c, map);
        if (!lv->IsMap()) return false;
        flat = lv.As<v8::Map>()->AsArray();
        pairs = flat->Length() / 2;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);
        for (uint32_t i = 0; i < pairs; ++i) {
            v8::Local<v8::Value> k, val;
            if (!flat->Get(ctx, i * 2).ToLocal(&k) || !flat->Get(ctx, i * 2 + 1).ToLocal(&val)) return false;
            V8Value kv = retainLocal(c, k);
            if (!kv) return false;
            V8Value vv = retainLocal(c, val);
            if (!vv) {
                v8_free_value(c, kv);
                return false;
            }
            bool keep = cb(c, cb_ctx, kv, vv);
            v8_free_value(c, kv);
            v8_free_value(c, vv);
            if (!keep) break;
        }
    }
    return true;
}
extern "C" bool v8_set_foreach(JsbayV8Context *c, V8Value set, void *cb_ctx, V8SetForEachFn cb) {
    if (!c || !c->rt || !set || set == kNullSentinel || !cb) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Value> lv = toLocal(c, set);
    if (!lv->IsSet()) return false;
    v8::Local<v8::Array> flat = lv.As<v8::Set>()->AsArray();
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    for (uint32_t i = 0; i < flat->Length(); ++i) {
        v8::Local<v8::Value> val;
        if (!flat->Get(ctx, i).ToLocal(&val)) return false;
        V8Value vv = retainLocal(c, val);
        if (!vv) return false;
        bool keep = cb(c, cb_ctx, vv);
        v8_free_value(c, vv);
        if (!keep) break;
    }
    return true;
}

extern "C" bool v8_is_array_buffer(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsArrayBuffer();
}
extern "C" bool v8_is_typed_array(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsTypedArray();
}
extern "C" bool v8_is_data_view(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsDataView();
}
extern "C" V8Value v8_new_array_buffer_copy(JsbayV8Context *c, const uint8_t *bytes, size_t len) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::ArrayBuffer> ab = v8::ArrayBuffer::New(c->rt->isolate, len);
    if (ab.IsEmpty()) return nullptr;
    if (len > 0 && bytes) {
        auto store = ab->GetBackingStore();
        if (!store || !store->Data()) return nullptr;
        std::memcpy(store->Data(), bytes, len);
    }
    return retainLocal(c, ab);
}
extern "C" V8Value v8_new_array_buffer_no_copy(JsbayV8Context *c, uint8_t *bytes, size_t len, V8BufferDeleter deleter, void *user_data) {
    if (!c || !c->rt) {
        if (deleter) deleter(user_data);
        return nullptr;
    }
    ScopeGuard guard(c);
    struct DelBox { V8BufferDeleter del; void *ud; };
    auto *dbox = new (std::nothrow) DelBox{deleter, user_data};
    V8ValBox *ret_box = allocBox();
    if (!dbox || !ret_box) {
        delete dbox;
        if (ret_box) freeBoxToPool(ret_box);
        if (deleter) deleter(user_data);
        return nullptr;
    }
    bool owned_by_bs = false;
    try {
        auto bs = v8::ArrayBuffer::NewBackingStore(
            bytes,
            len,
            [](void *, size_t, void *arg) {
                auto *box = static_cast<DelBox *>(arg);
                if (box->del) box->del(box->ud);
                delete box;
            },
            dbox);
        if (!bs) {
            freeBoxToPool(ret_box);
            delete dbox;
            if (deleter) deleter(user_data);
            return nullptr;
        }
        owned_by_bs = true;
        std::shared_ptr<v8::BackingStore> shared_bs(std::move(bs));
        v8::Local<v8::ArrayBuffer> ab = v8::ArrayBuffer::New(c->rt->isolate, std::move(shared_bs));
        if (ab.IsEmpty()) {
            freeBoxToPool(ret_box);
            return nullptr;
        }
        ret_box->isolate = c->rt->isolate;
        ret_box->global.Reset(c->rt->isolate, ab);
        ret_box->flags = valueTypeFlags(ab);
        ret_box->owner_ctx = c;
        {
            std::lock_guard<std::mutex> lock(c->box_mu);
            linkNode(c->boxes_head, ret_box);
        }
        return ret_box;
    } catch (...) {
        freeBoxToPool(ret_box);
        if (!owned_by_bs) {
            delete dbox;
            if (deleter) deleter(user_data);
        }
        return nullptr;
    }
}
static uint8_t kEmptyBacking[1] = {0};

extern "C" uint8_t *v8_array_buffer_data(JsbayV8Context *c, V8Value ab, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || !ab || ab == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, ab);
    if (!lv->IsArrayBuffer()) return nullptr;
    v8::Local<v8::ArrayBuffer> buf = lv.As<v8::ArrayBuffer>();
    if (v8compat::arrayBufferWasDetached(buf)) return nullptr;
    if (out_len) *out_len = buf->ByteLength();
    void *data = v8compat::arrayBufferData(buf);
    return data ? static_cast<uint8_t *>(data) : kEmptyBacking;
}
extern "C" V8Value v8_new_typed_array(JsbayV8Context *c, V8Value ab, int kind, size_t byte_offset, size_t length) {
    if (!c || !c->rt || !ab || ab == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, ab);
    if (!lv->IsArrayBuffer()) return nullptr;
    v8::Local<v8::ArrayBuffer> buf = lv.As<v8::ArrayBuffer>();
    if (v8compat::arrayBufferWasDetached(buf)) return nullptr;
    auto setNativeRangeError = [&](const char *msg) {
        if (c->native_call_depth > 0) {
            v8::Isolate *iso = c->rt->isolate;
            c->has_pending_throw = true;
            c->pending_throw_msg.clear();
            c->pending_throw_value.Reset(iso, v8::Exception::RangeError(newV8String(iso, msg, std::strlen(msg))));
        }
    };
    size_t elem_size = 0;
    switch (kind) {
        case 0: case 1: case 2: elem_size = 1; break;
        case 3: case 4: elem_size = 2; break;
        case 5: case 6: case 7: elem_size = 4; break;
        case 8: case 9: case 10: elem_size = 8; break;
        default: return nullptr;
    }
    const size_t total = buf->ByteLength();
    if (byte_offset > total || (byte_offset % elem_size) != 0 || length > (total - byte_offset) / elem_size) {
        setNativeRangeError("TypedArray bounds exceed ArrayBuffer");
        return nullptr;
    }
    v8::Local<v8::TypedArray> ta;
    switch (kind) {
        case 0: ta = v8::Int8Array::New(buf, byte_offset, length); break;
        case 1: ta = v8::Uint8Array::New(buf, byte_offset, length); break;
        case 2: ta = v8::Uint8ClampedArray::New(buf, byte_offset, length); break;
        case 3: ta = v8::Int16Array::New(buf, byte_offset, length); break;
        case 4: ta = v8::Uint16Array::New(buf, byte_offset, length); break;
        case 5: ta = v8::Int32Array::New(buf, byte_offset, length); break;
        case 6: ta = v8::Uint32Array::New(buf, byte_offset, length); break;
        case 7: ta = v8::Float32Array::New(buf, byte_offset, length); break;
        case 8: ta = v8::Float64Array::New(buf, byte_offset, length); break;
        case 9: ta = v8::BigInt64Array::New(buf, byte_offset, length); break;
        case 10: ta = v8::BigUint64Array::New(buf, byte_offset, length); break;
        default: return nullptr;
    }
    return retainLocal(c, ta);
}
extern "C" uint8_t *v8_typed_array_data(JsbayV8Context *c, V8Value ta, size_t *byte_offset, size_t *byte_length, int *kind) {
    if (!c || !c->rt || isPrimitiveSentinel(ta)) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, ta);
    if (!lv->IsTypedArray()) return nullptr;
    v8::Local<v8::TypedArray> t = lv.As<v8::TypedArray>();
    v8::Local<v8::ArrayBuffer> buf = v8compat::arrayBufferViewBuffer(t);
    if (v8compat::arrayBufferWasDetached(buf)) return nullptr;
    const size_t off = t->ByteOffset();
    const size_t len = t->ByteLength();
    if (v8compat::arrayBufferIsResizable(buf) && len == 0 && !c->pristine_ta_includes.IsEmpty()) {
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Value> res;
        if (!c->pristine_ta_includes.Get(isolate)->Call(ctx, lv, 0, nullptr).ToLocal(&res) || tc.HasCaught()) {
            return nullptr;
        }
    }
    if (byte_offset) *byte_offset = off;
    if (byte_length) *byte_length = len;
    if (kind) {
        if (lv->IsInt8Array()) *kind = 0;
        else if (lv->IsUint8Array()) *kind = 1;
        else if (lv->IsUint8ClampedArray()) *kind = 2;
        else if (lv->IsInt16Array()) *kind = 3;
        else if (lv->IsUint16Array()) *kind = 4;
        else if (lv->IsInt32Array()) *kind = 5;
        else if (lv->IsUint32Array()) *kind = 6;
        else if (lv->IsFloat32Array()) *kind = 7;
        else if (lv->IsFloat64Array()) *kind = 8;
        else if (lv->IsBigInt64Array()) *kind = 9;
        else if (lv->IsBigUint64Array()) *kind = 10;
        else *kind = -1;
    }
    void *data = v8compat::arrayBufferData(buf);
    return data ? (static_cast<uint8_t *>(data) + off) : kEmptyBacking;
}
extern "C" V8Value v8_new_data_view(JsbayV8Context *c, V8Value ab, size_t byte_offset, size_t byte_length) {
    if (!c || !c->rt || !ab || ab == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, ab);
    if (!lv->IsArrayBuffer()) return nullptr;
    v8::Local<v8::ArrayBuffer> buf = lv.As<v8::ArrayBuffer>();
    if (v8compat::arrayBufferWasDetached(buf)) return nullptr;
    const size_t total = buf->ByteLength();
    if (byte_offset > total || byte_length > total - byte_offset) {
        if (c->native_call_depth > 0) {
            v8::Isolate *iso = c->rt->isolate;
            c->has_pending_throw = true;
            c->pending_throw_msg.clear();
            c->pending_throw_value.Reset(iso, v8::Exception::RangeError(newV8String(iso, "DataView bounds exceed ArrayBuffer", 34)));
        }
        return nullptr;
    }
    return retainLocal(c, v8::DataView::New(buf, byte_offset, byte_length));
}
extern "C" uint8_t *v8_data_view_data(JsbayV8Context *c, V8Value dv, size_t *byte_offset, size_t *byte_length, size_t *buffer_byte_length) {
    if (!c || !c->rt || !dv || dv == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, dv);
    if (!lv->IsDataView()) return nullptr;
    v8::Local<v8::DataView> view = lv.As<v8::DataView>();
    v8::Local<v8::ArrayBuffer> buf = v8compat::arrayBufferViewBuffer(view);
    if (v8compat::arrayBufferWasDetached(buf)) return nullptr;
    if (v8compat::arrayBufferIsResizable(buf) && !c->pristine_dv_byte_length.IsEmpty()) {
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Value> res;
        if (!c->pristine_dv_byte_length.Get(isolate)->Call(ctx, lv, 0, nullptr).ToLocal(&res) || tc.HasCaught()) {
            return nullptr;
        }
    }
    if (byte_offset) *byte_offset = view->ByteOffset();
    if (byte_length) *byte_length = view->ByteLength();
    if (buffer_byte_length) *buffer_byte_length = buf->ByteLength();
    void *data = v8compat::arrayBufferData(buf);
    return data ? static_cast<uint8_t *>(data) : kEmptyBacking;
}

static V8Value makeNativeFnImpl(
    JsbayV8Context *c,
    const char *name,
    v8::FunctionCallback trampoline,
    V8NativeFn fn,
    V8F64HostFn f64_fn,
    V8LocalHostFn local_fn,
    V8AbortMsgFn abort_fn,
    void *abort_ctx,
    void *user_data,
    V8NativeDataFree free_ud) {
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    auto *box = new (std::nothrow) NativeFnBox{};
    if (!box) {
        if (free_ud && user_data) free_ud(c, user_data);
        return nullptr;
    }
    box->ctx = c;
    box->fn = fn;
    box->f64_fn = f64_fn;
    box->local_fn = local_fn;
    box->abort_fn = abort_fn;
    box->abort_ctx = abort_ctx;
    box->user_data = user_data;
    box->free_ud = free_ud;
    v8::Local<v8::Function> fn_obj;
    if (!v8::Function::New(ctx, trampoline, v8compat::newExternal(isolate, box)).ToLocal(&fn_obj)) {
        releaseNativeFnNode(box);
        delete box;
        return nullptr;
    }
    if (name && name[0] != '\0') {
        fn_obj->SetName(newV8String(isolate, name, std::strlen(name)));
    }
    V8Value ret = retainLocal(c, fn_obj);
    if (!ret) {
        releaseNativeFnNode(box);
        delete box;
        return nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->fn_head, box);
    }
    box->fn_ref.Reset(isolate, fn_obj);
    box->fn_ref.SetWeak(box, nativeFnWeakCallback, v8::WeakCallbackType::kParameter);
    return ret;
}

extern "C" V8Value v8_make_function_ex(JsbayV8Context *c, const char *name, V8NativeFn fn, void *user_data, V8NativeDataFree free_ud) {
    if (!c || !c->rt || !fn) {
        if (free_ud && user_data) free_ud(c, user_data);
        return nullptr;
    }
    return makeNativeFnImpl(c, name, nativeFunctionTrampoline, fn, nullptr, nullptr, nullptr, nullptr, user_data, free_ud);
}
extern "C" V8Value v8_make_f64_function_ex(JsbayV8Context *c, const char *name, V8F64HostFn f64_fn, V8AbortMsgFn abort_fn, void *abort_ctx, void *user_data, V8NativeDataFree free_ud) {
    if (!c || !c->rt || !f64_fn) {
        if (free_ud && user_data) free_ud(c, user_data);
        return nullptr;
    }
    return makeNativeFnImpl(c, name, nativeF64Trampoline, nullptr, f64_fn, nullptr, abort_fn, abort_ctx, user_data, free_ud);
}
extern "C" V8Value v8_make_local_function_ex(JsbayV8Context *c, const char *name, V8LocalHostFn local_fn, void *user_data, V8NativeDataFree free_ud) {
    if (!c || !c->rt || !local_fn) {
        if (free_ud && user_data) free_ud(c, user_data);
        return nullptr;
    }
    return makeNativeFnImpl(c, name, nativeLocalTrampoline, nullptr, nullptr, local_fn, nullptr, nullptr, user_data, free_ud);
}
extern "C" V8Value v8_make_function(JsbayV8Context *c, const char *name, V8NativeFn fn, void *user_data) {
    return v8_make_function_ex(c, name, fn, user_data, nullptr);
}

extern "C" int v8_turn_run(JsbayV8Context *c, V8TurnCallbackFn cb, void *user_data) {
    if (!c || !c->rt || !c->rt->isolate || !cb) return 4;
    v8::Isolate *isolate = c->rt->isolate;
    TlsGuard tls(c, isolate);
    std::optional<v8::Locker> locker;
    std::optional<v8::Isolate::Scope> isolate_scope;
    std::optional<v8::Context::Scope> context_scope;
    if (tls.prev_isolate != isolate) {
        locker.emplace(isolate);
        isolate_scope.emplace(isolate);
    }
    v8::HandleScope hs(isolate);
    if (tls.prev_ctx != c) {
        context_scope.emplace(c->context.Get(isolate));
    }
    return cb(user_data);
}

extern "C" V8Value v8_new_ascii_string(JsbayV8Context *c, const char *ascii, size_t len) {
    if (!c || !c->rt || (len != 0 && !ascii)) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    if (len == 0) return retainLocal(c, v8::String::Empty(isolate));
    if (len > static_cast<size_t>(v8::String::kMaxLength)) return nullptr;
    v8::Local<v8::String> out;
    if (!v8::String::NewFromOneByte(isolate, reinterpret_cast<const uint8_t *>(ascii), v8::NewStringType::kNormal, static_cast<int>(len)).ToLocal(&out)) {
        return nullptr;
    }
    return retainLocal(c, out);
}

extern "C" int v8_string_copy_utf8_into(JsbayV8Context *c, V8Value v, uint8_t *dst, size_t capacity, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!c || !c->rt || isPrimitiveSentinel(v)) return -1;
    auto *box = static_cast<V8ValBox *>(v);
    if ((box->flags & kFlagString) == 0) return -1;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsString()) return -1;
    v8::Local<v8::String> str = lv.As<v8::String>();
    const size_t utf8_len = v8compat::stringUtf8Length(isolate, str);
    if (out_len) *out_len = utf8_len;
    if (!dst || capacity < utf8_len) return 2;
    if (utf8_len > 0) {
        v8compat::stringWriteUtf8(isolate, str, reinterpret_cast<char *>(dst), utf8_len, true);
    }
    return 0;
}

extern "C" void *v8_key_create(JsbayV8Context *c, const char *utf8, size_t len) {
    if (!c || !c->rt || (len != 0 && !utf8)) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::String> str;
    if (len == 0) {
        str = v8::String::Empty(isolate);
    } else {
        if (len > static_cast<size_t>(v8::String::kMaxLength)) return nullptr;
        if (!v8::String::NewFromUtf8(isolate, utf8, v8::NewStringType::kInternalized, static_cast<int>(len)).ToLocal(&str)) {
            return nullptr;
        }
    }
    auto *box = new (std::nothrow) V8KeyBox{};
    if (!box) return nullptr;
    box->ctx = c;
    box->key.Reset(isolate, str);
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->keys_head, box);
    }
    return box;
}

extern "C" void v8_key_free(JsbayV8Context *c, void *key) {
    auto *box = static_cast<V8KeyBox *>(key);
    if (!box) return;
    JsbayV8Context *owner = box->ctx ? box->ctx : c;
    if (owner) {
        {
            std::lock_guard<std::mutex> lock(owner->box_mu);
            if (box->ctx == owner) {
                unlinkNode(owner->keys_head, box);
                box->ctx = nullptr;
            }
        }
        if (owner->rt && owner->rt->isolate) {
            std::optional<v8::Locker> locker;
            if (tls_entered_isolate != owner->rt->isolate) locker.emplace(owner->rt->isolate);
            box->key.Reset();
        }
    }
    delete box;
}

extern "C" V8OpResult v8_get_key_result(JsbayV8Context *c, V8Value obj, void *key) {
    V8OpResult out{nullptr, nullptr};
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    v8::Local<v8::Value> prop;
    if (!target->Get(ctx, kbox->key.Get(isolate)).ToLocal(&prop)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = retainLocal(c, prop);
    return out;
}

extern "C" V8OpResult v8_set_key_result(JsbayV8Context *c, V8Value obj, void *key, V8Value val) {
    V8OpResult out{nullptr, nullptr};
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> exc;
    if (!v8StrictSet(c, ctx, toLocal(c, obj), kbox->key.Get(isolate), toLocal(c, val), tc, &exc)) {
        if (!exc.IsEmpty()) out.exception = retainLocal(c, exc);
        return out;
    }
    out.value = kUndefinedSentinel;
    return out;
}

extern "C" V8BoolOpResult v8_has_key_result(JsbayV8Context *c, V8Value obj, void *key) {
    V8BoolOpResult out{false, nullptr};
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) {
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "Cannot use 'in' operator", 24)));
        return out;
    }
    v8::TryCatch tc(isolate);
    bool has = false;
    if (!lv.As<v8::Object>()->Has(ctx, kbox->key.Get(isolate)).To(&has)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = has;
    return out;
}

extern "C" V8BoolOpResult v8_delete_key_result(JsbayV8Context *c, V8Value obj, void *key) {
    V8BoolOpResult out{false, nullptr};
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    bool deleted = false;
    if (!target->Delete(ctx, kbox->key.Get(isolate)).To(&deleted)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = deleted;
    return out;
}

extern "C" V8OpResult v8_get_index_result(JsbayV8Context *c, V8Value obj, uint32_t index) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    v8::Local<v8::Value> val;
    if (!target->Get(ctx, index).ToLocal(&val)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = retainLocal(c, val);
    return out;
}

extern "C" V8LocalValueC v8_get_key_local(JsbayV8Context *c, V8LocalValueC obj, void *key) {
    V8LocalValueC out{};
    out.status = 2;
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!bridgeValToV8Local(isolate, c, obj)->ToObject(ctx).ToLocal(&target)) {
        return tc.HasCaught() ? v8LocalToBridgeResult(c, tc.Exception(), 1) : out;
    }
    v8::Local<v8::Value> prop;
    if (!target->Get(ctx, kbox->key.Get(isolate)).ToLocal(&prop)) {
        return tc.HasCaught() ? v8LocalToBridgeResult(c, tc.Exception(), 1) : out;
    }
    return v8LocalToBridgeResult(c, prop, 0);
}

extern "C" V8LocalValueC v8_set_key_local(JsbayV8Context *c, V8LocalValueC obj, void *key, V8LocalValueC val) {
    V8LocalValueC out{};
    out.status = 2;
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> exc;
    if (!v8StrictSet(c, ctx, bridgeValToV8Local(isolate, c, obj), kbox->key.Get(isolate), bridgeValToV8Local(isolate, c, val), tc, &exc)) {
        return exc.IsEmpty() ? out : v8LocalToBridgeResult(c, exc, 1);
    }
    out.status = 0;
    out.kind = 1;
    return out;
}

extern "C" V8BoolOpResult v8_has_key_local(JsbayV8Context *c, V8LocalValueC obj, void *key) {
    V8BoolOpResult out{false, nullptr};
    auto *kbox = static_cast<V8KeyBox *>(key);
    if (!c || !c->rt || !kbox || kbox->key.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = bridgeValToV8Local(isolate, c, obj);
    if (!lv->IsObject()) {
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "cannot use 'in' operator on non-object", 38)));
        return out;
    }
    v8::TryCatch tc(isolate);
    bool has = false;
    if (!lv.As<v8::Object>()->Has(ctx, kbox->key.Get(isolate)).To(&has)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = has;
    return out;
}

extern "C" V8LocalValueC v8_get_index_local(JsbayV8Context *c, V8LocalValueC obj, uint32_t index) {
    V8LocalValueC out{};
    out.status = 2;
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!bridgeValToV8Local(isolate, c, obj)->ToObject(ctx).ToLocal(&target)) {
        return tc.HasCaught() ? v8LocalToBridgeResult(c, tc.Exception(), 1) : out;
    }
    v8::Local<v8::Value> val;
    if (!target->Get(ctx, index).ToLocal(&val)) {
        return tc.HasCaught() ? v8LocalToBridgeResult(c, tc.Exception(), 1) : out;
    }
    return v8LocalToBridgeResult(c, val, 0);
}

extern "C" V8LocalValueC v8_set_index_local(JsbayV8Context *c, V8LocalValueC obj, uint32_t index, V8LocalValueC val) {
    V8LocalValueC out{};
    out.status = 2;
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> exc;
    if (!v8StrictSet(c, ctx, bridgeValToV8Local(isolate, c, obj), v8::Integer::NewFromUnsigned(isolate, index), bridgeValToV8Local(isolate, c, val), tc, &exc)) {
        return exc.IsEmpty() ? out : v8LocalToBridgeResult(c, exc, 1);
    }
    out.status = 0;
    out.kind = 1;
    return out;
}

extern "C" V8LocalValueC v8_call_local(JsbayV8Context *c, V8Value fn, V8LocalValueC this_val, const V8LocalValueC *args, size_t argc) {
    V8LocalValueC out{};
    out.status = 2;
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> fn_lv = toLocal(c, fn);
    if (!fn_lv->IsFunction()) {
        return v8LocalToBridgeResult(c, v8::Exception::TypeError(newV8String(isolate, "value is not callable", 21)), 1);
    }
    ArgStorage<v8::Local<v8::Value>> argv_buf;
    if (!argv_buf.reserve(argc)) return out;
    v8::Local<v8::Value> *argv_ptr = argv_buf.data;
    for (size_t i = 0; i < argc; ++i) {
        argv_ptr[i] = args ? bridgeValToV8Local(isolate, c, args[i]) : v8::Undefined(isolate).As<v8::Value>();
    }
    v8::Local<v8::Value> recv = bridgeValToV8Local(isolate, c, this_val);
    if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
        return v8LocalToBridgeResult(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)), 1);
    }
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!fn_lv.As<v8::Function>()->Call(ctx, recv, static_cast<int>(argc), argc > 0 ? argv_ptr : nullptr).ToLocal(&res)) {
        if (tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire)) {
            return v8LocalToBridgeResult(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)), 1);
        }
        return tc.HasCaught() ? v8LocalToBridgeResult(c, tc.Exception(), 1) : out;
    }
    return v8LocalToBridgeResult(c, res, 0);
}

extern "C" V8LocalValueC v8_construct_local(JsbayV8Context *c, V8Value ctor, const V8LocalValueC *args, size_t argc) {
    V8LocalValueC out{};
    out.status = 2;
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, ctor);
    if (!lv->IsObject() || !lv.As<v8::Object>()->IsConstructor()) {
        return v8LocalToBridgeResult(c, v8::Exception::TypeError(newV8String(isolate, "value is not a constructor", 26)), 1);
    }
    ArgStorage<v8::Local<v8::Value>> argv_buf;
    if (!argv_buf.reserve(argc)) return out;
    v8::Local<v8::Value> *argv_ptr = argv_buf.data;
    for (size_t i = 0; i < argc; ++i) {
        argv_ptr[i] = args ? bridgeValToV8Local(isolate, c, args[i]) : v8::Undefined(isolate).As<v8::Value>();
    }
    if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
        return v8LocalToBridgeResult(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)), 1);
    }
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!lv.As<v8::Object>()->CallAsConstructor(ctx, static_cast<int>(argc), argc > 0 ? argv_ptr : nullptr).ToLocal(&res)) {
        if (tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire)) {
            return v8LocalToBridgeResult(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)), 1);
        }
        return tc.HasCaught() ? v8LocalToBridgeResult(c, tc.Exception(), 1) : out;
    }
    return v8LocalToBridgeResult(c, res, 0);
}

extern "C" V8OpResult v8_set_index_result(JsbayV8Context *c, V8Value obj, uint32_t index, V8Value val) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> exc;
    if (!v8StrictSet(c, ctx, toLocal(c, obj), v8::Integer::NewFromUnsigned(isolate, index), toLocal(c, val), tc, &exc)) {
        if (!exc.IsEmpty()) out.exception = retainLocal(c, exc);
        return out;
    }
    out.value = kUndefinedSentinel;
    return out;
}

extern "C" V8F64CallResult v8_call_f64_result(JsbayV8Context *c, V8Value fn, V8Value this_val, const double *args_f64, size_t argc, bool extract_result) {
    V8F64CallResult out{3, 0.0, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> fn_lv = toLocal(c, fn);
    if (!fn_lv->IsFunction()) {
        out.status = 1;
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "value is not callable", 21)));
        return out;
    }
    ArgStorage<v8::Local<v8::Value>> argv_buf;
    if (!argv_buf.reserve(argc)) return out;
    for (size_t i = 0; i < argc; ++i) {
        argv_buf.data[i] = v8::Number::New(isolate, args_f64[i]);
    }
    v8::Local<v8::Value> recv = this_val ? toLocal(c, this_val) : v8::Undefined(isolate).As<v8::Value>();
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!fn_lv.As<v8::Function>()->Call(ctx, recv, static_cast<int>(argc), argc > 0 ? argv_buf.data : nullptr).ToLocal(&res)) {
        out.status = 1;
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    if (extract_result) {
        if (!res->IsNumber()) {
            out.status = 2;
            return out;
        }
        out.value = res.As<v8::Number>()->Value();
    }
    out.status = 0;
    return out;
}

extern "C" V8F64CallResult v8_record_call_f64_result(
    JsbayV8Context *c,
    V8Value fn,
    V8Value this_val,
    void *const *keys,
    const double *values_f64,
    size_t field_count,
    V8AbortBoolFn abort_fn,
    void *abort_ctx,
    bool extract_result
) {
    V8F64CallResult out{3, 0.0, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> fn_lv = toLocal(c, fn);
    if (!fn_lv->IsFunction()) {
        out.status = 1;
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "value is not callable", 21)));
        return out;
    }
    v8::Local<v8::Object> rec = v8::Object::New(isolate);
    v8::TryCatch tc(isolate);
    for (size_t fi = 0; fi < field_count; ++fi) {
        if (fi > 0 && abort_fn && abort_fn(abort_ctx)) {
            out.status = 4;
            return out;
        }
        auto *kbox = static_cast<V8KeyBox *>(keys[fi]);
        if (!kbox || kbox->key.IsEmpty()) return out;
        bool ok = false;
        if (!rec->Set(ctx, kbox->key.Get(isolate), v8::Number::New(isolate, values_f64[fi])).To(&ok)) {
            out.status = 1;
            if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
            return out;
        }
    }
    if (field_count > 0 && abort_fn && abort_fn(abort_ctx)) {
        out.status = 4;
        return out;
    }
    v8::Local<v8::Value> recv = this_val ? toLocal(c, this_val) : v8::Undefined(isolate).As<v8::Value>();
    v8::Local<v8::Value> arg = rec;
    v8::Local<v8::Value> res;
    if (!fn_lv.As<v8::Function>()->Call(ctx, recv, 1, &arg).ToLocal(&res)) {
        out.status = 1;
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    if (extract_result) {
        if (!res->IsNumber()) {
            out.status = 2;
            return out;
        }
        out.value = res.As<v8::Number>()->Value();
    }
    out.status = 0;
    return out;
}

extern "C" void v8_throw(JsbayV8Context *c, const char *message) {
    if (!c) return;
    c->has_pending_throw = true;
    c->pending_throw_value.Reset();
    const char *msg = message ? message : "Error";
    try {
        c->pending_throw_msg = msg;
        c->pending_throw_static_msg = nullptr;
    } catch (...) {
        c->pending_throw_msg.clear();
        c->pending_throw_static_msg = "Out of memory";
    }
}
extern "C" bool v8_take_throw_value(JsbayV8Context *c, V8Value exception) {
    if (!c || !c->rt) return false;
    ScopeGuard guard(c);
    c->has_pending_throw = true;
    c->pending_throw_value.Reset(c->rt->isolate, toLocal(c, exception));
    c->pending_throw_msg.clear();
    c->pending_throw_static_msg = nullptr;
    v8_free_value(c, exception);
    return true;
}
extern "C" void v8_throw_static(JsbayV8Context *c, const char *message) {
    if (!c) return;
    c->has_pending_throw = true;
    c->pending_throw_value.Reset();
    c->pending_throw_msg.clear();
    c->pending_throw_static_msg = message ? message : "Error";
}

struct V8AtomBox {
    std::string key;
};

extern "C" V8Atom v8_atom_new(JsbayV8Context *, const char *utf8, size_t len) {
    try {
        return new V8AtomBox{std::string(utf8 ? utf8 : "", len)};
    } catch (...) {
        return nullptr;
    }
}
extern "C" void v8_atom_free(V8Atom atom) {
    delete static_cast<V8AtomBox *>(atom);
}
extern "C" char *v8_atom_to_utf8_n(JsbayV8Context *, V8Atom atom, size_t *out_len) {
    if (out_len) *out_len = 0;
    if (!atom) return nullptr;
    const auto *box = static_cast<const V8AtomBox *>(atom);
    if (out_len) *out_len = box->key.size();
    return dupCStrLen(box->key.data(), box->key.size());
}
extern "C" V8Value v8_get_property_atom(JsbayV8Context *c, V8Value obj, V8Atom atom) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !atom) return nullptr;
    ScopeGuard guard(c);
    const auto *box = static_cast<const V8AtomBox *>(atom);
    v8::Local<v8::Context> ctx = c->context.Get(c->rt->isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return nullptr;
    v8::TryCatch tc(c->rt->isolate);
    v8::Local<v8::Value> out;
    if (!lv.As<v8::Object>()->Get(ctx, newV8String(c->rt->isolate, box->key.data(), box->key.size())).ToLocal(&out)) return nullptr;
    return retainLocal(c, out);
}
extern "C" bool v8_set_property_atom(JsbayV8Context *c, V8Value obj, V8Atom atom, V8Value val) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !atom) return false;
    ScopeGuard guard(c);
    const auto *box = static_cast<const V8AtomBox *>(atom);
    v8::Local<v8::Context> ctx = c->context.Get(c->rt->isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(c->rt->isolate);
    bool ok = false;
    return lv.As<v8::Object>()->Set(ctx, newV8String(c->rt->isolate, box->key.data(), box->key.size()), toLocal(c, val)).To(&ok) && ok;
}
extern "C" bool v8_has_property_atom(JsbayV8Context *c, V8Value obj, V8Atom atom) {
    if (!c || !c->rt || !obj || obj == kNullSentinel || !atom) return false;
    ScopeGuard guard(c);
    const auto *box = static_cast<const V8AtomBox *>(atom);
    v8::Local<v8::Context> ctx = c->context.Get(c->rt->isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) return false;
    v8::TryCatch tc(c->rt->isolate);
    bool has = false;
    return lv.As<v8::Object>()->Has(ctx, newV8String(c->rt->isolate, box->key.data(), box->key.size())).To(&has) && has;
}

extern "C" bool v8_is_error(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsNativeError();
}
extern "C" V8Value v8_new_error(JsbayV8Context *c, int kind, const char *message, size_t message_len) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::String> msg = newV8String(isolate, message ? message : "", message_len);
    v8::Local<v8::Value> err;
    switch (kind) {
        case 1: err = v8::Exception::TypeError(msg); break;
        case 2: err = v8::Exception::RangeError(msg); break;
        case 3: err = v8::Exception::ReferenceError(msg); break;
        case 4: err = v8::Exception::SyntaxError(msg); break;
        case 5: {
            v8::Local<v8::Value> ctor;
            if (ctx->Global()->Get(ctx, newV8String(isolate, "URIError", 8)).ToLocal(&ctor) && ctor->IsObject()) {
                v8::Local<v8::Value> argv[1] = {msg};
                (void)ctor.As<v8::Object>()->CallAsConstructor(ctx, 1, argv).ToLocal(&err);
            }
            if (err.IsEmpty()) err = v8::Exception::Error(msg);
            break;
        }
        case 6: {
            v8::Local<v8::Value> ctor;
            if (ctx->Global()->Get(ctx, newV8String(isolate, "EvalError", 9)).ToLocal(&ctor) && ctor->IsObject()) {
                v8::Local<v8::Value> argv[1] = {msg};
                (void)ctor.As<v8::Object>()->CallAsConstructor(ctx, 1, argv).ToLocal(&err);
            }
            if (err.IsEmpty()) err = v8::Exception::Error(msg);
            break;
        }
        case 8: {
            v8::Local<v8::Value> ctor;
            if (ctx->Global()->Get(ctx, newV8String(isolate, "AggregateError", 14)).ToLocal(&ctor) && ctor->IsObject()) {
                v8::Local<v8::Value> argv[2] = {v8::Array::New(isolate, 0), msg};
                (void)ctor.As<v8::Object>()->CallAsConstructor(ctx, 2, argv).ToLocal(&err);
            }
            if (err.IsEmpty()) err = v8::Exception::Error(msg);
            break;
        }
        default: err = v8::Exception::Error(msg); break;
    }
    return retainLocal(c, err);
}

extern "C" V8OpResult v8_get_property_result(JsbayV8Context *c, V8Value obj, const char *key) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt || !key) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    v8::Local<v8::Value> prop;
    if (!target->Get(ctx, newV8String(isolate, key, std::strlen(key))).ToLocal(&prop)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = retainLocal(c, prop);
    return out;
}
extern "C" V8OpResult v8_json_parse_result(JsbayV8Context *c, const char *utf8, size_t len) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt || c->pristine_parse.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> args[1] = {newV8String(isolate, utf8, len)};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!c->pristine_parse.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&res)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = retainLocal(c, res);
    return out;
}
extern "C" V8OpResult v8_json_stringify_result(JsbayV8Context *c, V8Value v) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt || c->pristine_stringify.IsEmpty()) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> args[1] = {toLocal(c, v)};
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!c->pristine_stringify.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&res)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = retainLocal(c, res);
    return out;
}
extern "C" V8OpResult v8_value_to_string_result(JsbayV8Context *c, V8Value v) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (lv->IsSymbol()) {
        v8::TryCatch tc(isolate);
        v8::Local<v8::String> desc;
        if (!lv.As<v8::Symbol>()->ToDetailString(ctx).ToLocal(&desc)) {
            if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
            return out;
        }
        out.value = retainLocal(c, desc);
        return out;
    }
    v8::TryCatch tc(isolate);
    v8::Local<v8::String> str;
    if (!lv->ToString(ctx).ToLocal(&str)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = retainLocal(c, str);
    return out;
}
extern "C" V8OpResult v8_set_property_result(JsbayV8Context *c, V8Value obj, const char *key, V8Value val) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt || !key) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> exc;
    if (!v8StrictSet(c, ctx, toLocal(c, obj), newV8String(isolate, key, std::strlen(key)), toLocal(c, val), tc, &exc)) {
        if (!exc.IsEmpty()) out.exception = retainLocal(c, exc);
        return out;
    }
    out.value = kUndefinedSentinel;
    return out;
}
extern "C" V8OpResult v8_call_result(JsbayV8Context *c, V8Value fn, V8Value this_val, const V8Value *args, size_t argc) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> fn_lv = toLocal(c, fn);
    if (!fn_lv->IsFunction()) {
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "not a function", 14)));
        return out;
    }
    ArgStorage<v8::Local<v8::Value>> argv_buf;
    if (!argv_buf.reserve(argc)) return out;
    v8::Local<v8::Value> *argv_ptr = argv_buf.data;
    for (size_t i = 0; i < argc; ++i) {
        argv_ptr[i] = (args && args[i]) ? toLocal(c, args[i]) : v8::Undefined(isolate).As<v8::Value>();
    }
    v8::Local<v8::Value> recv = this_val ? toLocal(c, this_val) : v8::Undefined(isolate).As<v8::Value>();
    if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
        out.exception = retainLocal(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)));
        return out;
    }
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!fn_lv.As<v8::Function>()->Call(ctx, recv, static_cast<int>(argc), argc > 0 ? argv_ptr : nullptr).ToLocal(&res)) {
        if (tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire)) {
            out.exception = retainLocal(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)));
        } else if (tc.HasCaught()) {
            out.exception = retainLocal(c, tc.Exception());
        }
        return out;
    }
    out.value = retainLocal(c, res);
    return out;
}
extern "C" V8OpResult v8_construct(JsbayV8Context *c, V8Value ctor, const V8Value *args, size_t argc) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, ctor);
    if (!lv->IsObject() || !lv.As<v8::Object>()->IsConstructor()) {
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "not a constructor", 17)));
        return out;
    }
    ArgStorage<v8::Local<v8::Value>> argv_buf;
    if (!argv_buf.reserve(argc)) return out;
    v8::Local<v8::Value> *argv_ptr = argv_buf.data;
    for (size_t i = 0; i < argc; ++i) {
        argv_ptr[i] = (args && args[i]) ? toLocal(c, args[i]) : v8::Undefined(isolate).As<v8::Value>();
    }
    if (c->rt->terminate_requested.load(std::memory_order_acquire)) {
        out.exception = retainLocal(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)));
        return out;
    }
    v8::TryCatch tc(isolate);
    v8::Local<v8::Value> res;
    if (!lv.As<v8::Object>()->CallAsConstructor(ctx, static_cast<int>(argc), argc > 0 ? argv_ptr : nullptr).ToLocal(&res)) {
        if (tc.HasTerminated() || c->rt->terminate_requested.load(std::memory_order_acquire)) {
            out.exception = retainLocal(c, v8::Exception::Error(newV8String(isolate, "Script execution terminated", 28)));
        } else if (tc.HasCaught()) {
            out.exception = retainLocal(c, tc.Exception());
        }
        return out;
    }
    out.value = retainLocal(c, res);
    return out;
}
extern "C" V8BoolOpResult v8_has_in(JsbayV8Context *c, V8Value obj, const char *key) {
    V8BoolOpResult out{false, nullptr};
    if (!c || !c->rt || !key) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, obj);
    if (!lv->IsObject()) {
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "Cannot use 'in' operator", 24)));
        return out;
    }
    v8::TryCatch tc(isolate);
    bool has = false;
    if (!lv.As<v8::Object>()->Has(ctx, newV8String(isolate, key, std::strlen(key))).To(&has)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = has;
    return out;
}
extern "C" V8BoolOpResult v8_delete_property(JsbayV8Context *c, V8Value obj, const char *key) {
    V8BoolOpResult out{false, nullptr};
    if (!c || !c->rt || !key) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    bool deleted = false;
    if (!target->Delete(ctx, newV8String(isolate, key, std::strlen(key))).To(&deleted)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = deleted;
    return out;
}
extern "C" V8OpResult v8_own_keys(JsbayV8Context *c, V8Value obj) {
    V8OpResult out{nullptr, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::TryCatch tc(isolate);
    v8::Local<v8::Object> target;
    if (!toLocal(c, obj)->ToObject(ctx).ToLocal(&target)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    if (!c->pristine_object_keys.IsEmpty()) {
        v8::Local<v8::Value> args[1] = {target};
        v8::Local<v8::Value> keys_val;
        if (!c->pristine_object_keys.Get(isolate)->Call(ctx, v8::Undefined(isolate), 1, args).ToLocal(&keys_val)) {
            if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
            return out;
        }
        out.value = retainLocal(c, keys_val);
        return out;
    }
    out.value = retainLocal(c, v8::Array::New(isolate, 0));
    return out;
}
extern "C" V8BoolOpResult v8_instance_of(JsbayV8Context *c, V8Value value, V8Value ctor) {
    V8BoolOpResult out{false, nullptr};
    if (!c || !c->rt) return out;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> ctor_lv = toLocal(c, ctor);
    if (!ctor_lv->IsObject()) {
        out.exception = retainLocal(c, v8::Exception::TypeError(newV8String(isolate, "Right-hand side of 'instanceof' is not an object", 47)));
        return out;
    }
    v8::TryCatch tc(isolate);
    bool res = false;
    if (!toLocal(c, value)->InstanceOf(ctx, ctor_lv.As<v8::Object>()).To(&res)) {
        if (tc.HasCaught()) out.exception = retainLocal(c, tc.Exception());
        return out;
    }
    out.value = res;
    return out;
}

extern "C" bool v8_promise_create(JsbayV8Context *c, V8Value *out_promise, V8Value *out_resolve, V8Value *out_reject) {
    if (!c || !c->rt || !out_promise || !out_resolve || !out_reject) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Promise::Resolver> resolver;
    if (!v8::Promise::Resolver::New(ctx).ToLocal(&resolver)) return false;

    v8::Local<v8::ObjectTemplate> tmpl = getInternal1Template(c);
    v8::Local<v8::Object> holder_obj;
    if (!tmpl->NewInstance(ctx).ToLocal(&holder_obj)) return false;
    auto *hold = new (std::nothrow) ResolverHold();
    if (!hold) return false;
    hold->ctx = c;
    hold->res.Reset(isolate, resolver);
    v8compat::setInternalPointer(holder_obj, 0, &hold->res);

    v8::Local<v8::Function> res_fn, rej_fn;
    if (!v8::Function::New(ctx, resolverResolveCallback, holder_obj).ToLocal(&res_fn) ||
        !v8::Function::New(ctx, resolverRejectCallback, holder_obj).ToLocal(&rej_fn)) {
        hold->res.Reset();
        delete hold;
        return false;
    }
    V8Value p_val = retainLocal(c, resolver->GetPromise());
    V8Value res_val = retainLocal(c, res_fn);
    V8Value rej_val = retainLocal(c, rej_fn);
    if (!p_val || !res_val || !rej_val) {
        if (p_val) v8_free_value(c, p_val);
        if (res_val) v8_free_value(c, res_val);
        if (rej_val) v8_free_value(c, rej_val);
        hold->res.Reset();
        delete hold;
        return false;
    }
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->resolver_head, hold);
    }
    hold->holder.Reset(isolate, holder_obj);
    hold->holder.SetWeak(hold, resolverWeakPass1, v8::WeakCallbackType::kParameter);
    *out_promise = p_val;
    *out_resolve = res_val;
    *out_reject = rej_val;
    return true;
}
extern "C" bool v8_is_promise(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    return toLocal(c, v)->IsPromise();
}
extern "C" int v8_promise_state(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return -1;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsPromise()) return -1;
    switch (lv.As<v8::Promise>()->State()) {
        case v8::Promise::kPending: return 0;
        case v8::Promise::kFulfilled: return 1;
        case v8::Promise::kRejected: return 2;
    }
    return -1;
}
extern "C" V8Value v8_promise_result(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsPromise()) return nullptr;
    v8::Local<v8::Promise> p = lv.As<v8::Promise>();
    if (p->State() == v8::Promise::kPending) return nullptr;
    return retainLocal(c, p->Result());
}
extern "C" uint64_t v8_object_identity(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return 0;
    ScopeGuard guard(c);
    IdentityNode *node = nullptr;
    try {
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Value> lv = toLocal(c, v);
        if (!lv->IsObject()) return 0;
        v8::Local<v8::Object> obj = lv.As<v8::Object>();
        const int hash = obj->GetIdentityHash();
        auto &vec = c->identity_buckets[hash];
        for (IdentityNode *entry : vec) {
            if (entry && !entry->ref.IsEmpty() && entry->ref.Get(isolate) == obj) {
                return entry->id;
            }
        }
        node = new (std::nothrow) IdentityNode();
        if (!node) return 0;
        vec.reserve(vec.size() + 1);
        const uint64_t id = c->next_identity++;
        node->ctx = c;
        node->hash = hash;
        node->id = id;
        node->ref.Reset(isolate, obj);
        node->ref.SetWeak(node, identityWeakCallback, v8::WeakCallbackType::kParameter);
        vec.push_back(node);
        return id;
    } catch (...) {
        if (node) {
            node->ref.Reset();
            delete node;
        }
        return 0;
    }
}
extern "C" bool v8_set_rejection_tracker(JsbayV8Context *c, int32_t instance_id, V8RejectionTrackerFn fn, void *ud) {
    if (!c) return false;
    std::lock_guard<std::mutex> lock(c->rejection_mu);
    c->rejection_fn = fn;
    c->rejection_instance_id = instance_id;
    c->rejection_ud = ud;
    c->rejection_generation += 1;
    if (!fn) {
        for (auto &pr : c->pending_rejections) pr.promise.Reset();
        c->pending_rejections.clear();
        for (ReportedRejectionNode *rn : c->reported_rejections) {
            if (!rn) continue;
            rn->ctx = nullptr;
            rn->promise.Reset();
            delete rn;
        }
        c->reported_rejections.clear();
    }
    return true;
}

extern "C" V8Value v8_new_external(JsbayV8Context *c, void *ptr, V8ExternalFinalizer fin) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::ObjectTemplate> tmpl = getInternal1Template(c);
    v8::Local<v8::Object> obj;
    if (!tmpl->NewInstance(ctx).ToLocal(&obj)) return nullptr;

    auto *box = new (std::nothrow) ExternalBox{ptr, nullptr, c};
    if (!box) return nullptr;
    // ExternalBox is heap-allocated and aligned even when caller ptr has low bits set.
    v8compat::setInternalPointer(obj, 0, box);
    (void)obj->SetPrivate(ctx, c->rt->external_tag.Get(isolate), v8::True(isolate));

    V8Value ret = retainLocal(c, obj);
    if (!ret) {
        v8compat::setInternalPointer(obj, 0, nullptr);
        delete box;
        return nullptr;
    }
    box->fin = fin;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->ext_head, box);
    }
    box->holder.Reset(isolate, obj);
    box->holder.SetWeak(box, externalWeakCallback, v8::WeakCallbackType::kParameter);
    return ret;
}
extern "C" void *v8_get_external(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsObject()) return nullptr;
    v8::Local<v8::Object> obj = lv.As<v8::Object>();
    v8::Local<v8::Value> tag;
    if (!obj->GetPrivate(ctx, c->rt->external_tag.Get(isolate)).ToLocal(&tag) || !tag->IsTrue()) return nullptr;
    if (obj->InternalFieldCount() < 1) return nullptr;
    auto *box = v8compat::getInternalPointer<ExternalBox>(obj, isolate, 0);
    return (box && !box->fired) ? box->ptr : nullptr;
}
extern "C" bool v8_is_external(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsObject()) return false;
    v8::Local<v8::Value> tag;
    return lv.As<v8::Object>()->GetPrivate(ctx, c->rt->external_tag.Get(isolate)).ToLocal(&tag) && tag->IsTrue();
}

extern "C" bool v8_weak_attach_finalizer(JsbayV8Context *c, V8Value target, void *user_data, V8WeakFinalizer cb) {
    if (!c || !c->rt || !target || target == kNullSentinel || !cb) return false;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, target);
    if (!lv->IsObject()) return false;
    auto *node = new (std::nothrow) WeakNode{};
    if (!node) return false;
    node->ctx = c;
    node->user_data = user_data;
    node->fn = cb;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->weak_head, node);
    }
    node->weak.Reset(c->rt->isolate, lv);
    node->weak.SetWeak(node, weakNodeCallback, v8::WeakCallbackType::kParameter);
    return true;
}

void weakRefPass2(const v8::WeakCallbackInfo<WeakNode> &data) {
    WeakNode *node = data.GetParameter();
    node->fired = true;
}

void weakRefCallback(const v8::WeakCallbackInfo<WeakNode> &data) {
    WeakNode *node = data.GetParameter();
    node->weak.Reset();
    data.SetSecondPassCallback(weakRefPass2);
}

extern "C" void *v8_weak_ref_create(JsbayV8Context *c, V8Value target) {
    if (!c || !c->rt || !target || target == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = toLocal(c, target);
    if (!lv->IsObject()) return nullptr;
    auto *node = new (std::nothrow) WeakNode{};
    if (!node) return nullptr;
    auto *box = new (std::nothrow) V8ValBox();
    if (!box) {
        delete node;
        return nullptr;
    }
    box->isolate = c->rt->isolate;
    box->flags = valueTypeFlags(lv) | kFlagWeakBorrowed;
    box->owner_ctx = c;
    box->unlinked = true;
    box->borrowed_weak = node;
    node->borrowed = box;
    node->ctx = c;
    node->user_data = nullptr;
    node->fn = nullptr;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->weak_ref_head, node);
    }
    node->weak.Reset(c->rt->isolate, lv);
    node->weak.SetWeak(node, weakRefCallback, v8::WeakCallbackType::kParameter);
    return node;
}

extern "C" bool v8_weak_ref_is_collected(const void *weak_ref) {
    const auto *node = static_cast<const WeakNode *>(weak_ref);
    return !node || node->fired || node->weak.IsEmpty();
}

extern "C" V8Value v8_weak_ref_get_live(JsbayV8Context *c, void *weak_ref) {
    auto *node = static_cast<WeakNode *>(weak_ref);
    if (!c || !c->rt || !node || node->fired || node->weak.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = node->weak.Get(c->rt->isolate);
    if (lv.IsEmpty()) {
        node->fired = true;
        return nullptr;
    }
    if (!node->borrowed) {
        auto *box = new (std::nothrow) V8ValBox();
        if (!box) return nullptr;
        box->isolate = c->rt->isolate;
        box->flags = valueTypeFlags(lv) | kFlagWeakBorrowed;
        box->owner_ctx = c;
        box->unlinked = true;
        box->borrowed_weak = node;
        node->borrowed = box;
    }
    return node->borrowed;
}

extern "C" void v8_weak_ref_release(JsbayV8Context *c, void *weak_ref) {
    auto *node = static_cast<WeakNode *>(weak_ref);
    if (!node) return;
    if (c && node->ctx == c) {
        std::lock_guard<std::mutex> lock(c->box_mu);
        if (node->ctx == c) {
            unlinkNode(c->weak_ref_head, node);
            node->ctx = nullptr;
        }
    } else if (node->ctx) {
        std::lock_guard<std::mutex> lock(node->ctx->box_mu);
        unlinkNode(node->ctx->weak_ref_head, node);
        node->ctx = nullptr;
    }
    node->fired = true;
    node->weak.Reset();
    delete node;
}

extern "C" V8Value v8_get_pristine_bind(JsbayV8Context *c) {
    if (!c || !c->rt || c->pristine_function_bind.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    return retainLocal(c, c->pristine_function_bind.Get(c->rt->isolate));
}

extern "C" V8RootIdentity *v8_root_identity_create(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (lv.IsEmpty()) return nullptr;
    auto *id = new (std::nothrow) V8RootIdentity{};
    if (!id) return nullptr;
    id->ctx = c;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->root_id_head, id);
    }
    id->ref.Reset(isolate, lv);
    if (lv->IsObject()) {
        id->ref.SetWeak(id, rootIdentityWeakCallback, v8::WeakCallbackType::kParameter);
    }
    return id;
}

extern "C" V8Value v8_root_protect(JsbayV8Context *c, V8RootIdentity *id) {
    if (!c || !c->rt || !id || id->ref.IsEmpty()) return nullptr;
    ScopeGuard guard(c);
    v8::Local<v8::Value> lv = id->ref.Get(c->rt->isolate);
    if (lv.IsEmpty()) return nullptr;
    return retainLocal(c, lv);
}

extern "C" void v8_root_identity_free(JsbayV8Context *c, V8RootIdentity *id) {
    if (!id) return;
    if (c && id->ctx == c) {
        std::lock_guard<std::mutex> lock(c->box_mu);
        if (id->ctx == c) {
            unlinkNode(c->root_id_head, id);
            id->ctx = nullptr;
        }
    }
    id->ref.Reset();
    delete id;
}

extern "C" V8Value v8_host_object_create(JsbayV8Context *c, int32_t instance_id, void *user_data, V8HostGetFn get_fn, V8HostSetFn set_fn, V8HostNamesFn names_fn, V8HostFinalizeFn finalize_fn) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::ObjectTemplate> tmpl;
    if (!c->tmpl_host_obj.IsEmpty()) {
        tmpl = c->tmpl_host_obj.Get(isolate);
    } else {
        tmpl = v8::ObjectTemplate::New(isolate);
        tmpl->SetInternalFieldCount(1);
        tmpl->SetHandler(v8::NamedPropertyHandlerConfiguration(
            hostObjGet,
            hostObjSet,
            hostObjQuery,
            nullptr,
            hostObjEnum,
            v8compat::PropHandlerData(),
            v8::PropertyHandlerFlags::kOnlyInterceptStrings));
        tmpl->SetHandler(v8::IndexedPropertyHandlerConfiguration(
            hostObjIndexedGet,
            hostObjIndexedSet,
            hostObjIndexedQuery,
            nullptr,
            hostObjIndexedEnum,
            v8compat::IndexedHandlerData(),
            v8::PropertyHandlerFlags::kNone));
        c->tmpl_host_obj.Reset(isolate, tmpl);
    }
    v8::Local<v8::Object> obj;
    if (!tmpl->NewInstance(ctx).ToLocal(&obj)) return nullptr;

    auto *box = new (std::nothrow) HostObjBox{c, instance_id, user_data, get_fn, set_fn, names_fn, nullptr};
    if (!box) return nullptr;
    v8compat::setInternalPointer(obj, 0, box);
    V8Value ret = retainLocal(c, obj);
    if (!ret) {
        v8compat::setInternalPointer(obj, 0, nullptr);
        delete box;
        return nullptr;
    }
    box->finalize_fn = finalize_fn;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->host_head, box);
    }
    box->obj_ref.Reset(isolate, obj);
    box->obj_ref.SetWeak(box, hostObjWeakCallback, v8::WeakCallbackType::kParameter);
    return ret;
}

extern "C" V8Value v8_native_handle_create(JsbayV8Context *c, void *handle_data, V8NativeFn call_fn, V8NhFinalize finalize) {
    if (!c || !c->rt) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::ObjectTemplate> tmpl = v8::ObjectTemplate::New(isolate);
    tmpl->SetInternalFieldCount(1);
    auto *box = new (std::nothrow) NativeHandleBox{c, handle_data, call_fn, nullptr};
    if (!box) return nullptr;
    if (call_fn) {
        tmpl->SetCallAsFunctionHandler(nativeHandleCallTrampoline, v8compat::newExternal(isolate, box));
    }
    v8::Local<v8::Object> obj;
    if (!tmpl->NewInstance(ctx).ToLocal(&obj)) {
        delete box;
        return nullptr;
    }
    v8compat::setInternalPointer(obj, 0, box);
    (void)obj->SetPrivate(ctx, c->rt->native_handle_tag.Get(isolate), v8::True(isolate));
    V8Value ret = retainLocal(c, obj);
    if (!ret) {
        v8compat::setInternalPointer(obj, 0, nullptr);
        delete box;
        return nullptr;
    }
    box->finalize_fn = finalize;
    {
        std::lock_guard<std::mutex> lock(c->box_mu);
        linkNode(c->nh_head, box);
    }
    box->obj_ref.Reset(isolate, obj);
    box->obj_ref.SetWeak(box, nativeHandleWeakCallback, v8::WeakCallbackType::kParameter);
    return ret;
}
extern "C" void *v8_native_handle_get(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return nullptr;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsObject()) return nullptr;
    v8::Local<v8::Object> obj = lv.As<v8::Object>();
    v8::Local<v8::Value> tag;
    if (!obj->GetPrivate(ctx, c->rt->native_handle_tag.Get(isolate)).ToLocal(&tag) || !tag->IsTrue()) return nullptr;
    if (obj->InternalFieldCount() < 1) return nullptr;
    auto *box = v8compat::getInternalPointer<NativeHandleBox>(obj, isolate, 0);
    return (box && !box->fired) ? box->handle_data : nullptr;
}
extern "C" bool v8_native_handle_is(JsbayV8Context *c, V8Value v) {
    if (!c || !c->rt || !v || v == kNullSentinel) return false;
    ScopeGuard guard(c);
    v8::Isolate *isolate = c->rt->isolate;
    v8::Local<v8::Context> ctx = c->context.Get(isolate);
    v8::Local<v8::Value> lv = toLocal(c, v);
    if (!lv->IsObject()) return false;
    v8::Local<v8::Value> tag;
    return lv.As<v8::Object>()->GetPrivate(ctx, c->rt->native_handle_tag.Get(isolate)).ToLocal(&tag) && tag->IsTrue();
}

extern "C" uint32_t v8_cached_data_version_tag(void) {
    return v8::ScriptCompiler::CachedDataVersionTag();
}

extern "C" V8CompileResult v8_compile_bytecode(JsbayV8Context *c, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    V8CompileResult out{nullptr, 0, nullptr};
    if (!c || !c->rt || !c->rt->isolate) {
        out.err = dupCppString("no context");
        return out;
    }
    try {
        ScopeGuard guard(c);
        v8::Isolate *isolate = c->rt->isolate;
        v8::Local<v8::Context> ctx = c->context.Get(isolate);
        std::string fname(filename ? filename : "", filename_len);
        if (fname.empty()) fname = "<eval>";

        v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, fname.data(), fname.size()));
        v8::ScriptCompiler::Source source(newV8String(isolate, src ? src : "", src_len), origin);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Script> script;
        if (!v8::ScriptCompiler::Compile(ctx, &source).ToLocal(&script)) {
            out.err = dupCppString(formatTryCatch(c, tc, fname.c_str()));
            return out;
        }
        std::unique_ptr<v8::ScriptCompiler::CachedData> cached(v8::ScriptCompiler::CreateCodeCache(script->GetUnboundScript()));
        if (!cached || cached->length <= 0) {
            out.err = dupCppString("CreateCodeCache returned empty");
            return out;
        }
        const uint32_t ver_tag = v8::ScriptCompiler::CachedDataVersionTag();
        const uint32_t fn_len = static_cast<uint32_t>(fname.size());
        const uint32_t s_len = static_cast<uint32_t>(src_len);
        const uint32_t c_len = static_cast<uint32_t>(cached->length);
        const size_t total = 20 + static_cast<size_t>(fn_len) + static_cast<size_t>(s_len) + static_cast<size_t>(c_len);
        auto *buf = static_cast<uint8_t *>(std::malloc(total));
        if (!buf) {
            out.err = dupCppString("out of memory");
            return out;
        }
        std::memcpy(buf, "JBV8", 4);
        std::memcpy(buf + 4, &ver_tag, 4);
        std::memcpy(buf + 8, &fn_len, 4);
        std::memcpy(buf + 12, &s_len, 4);
        std::memcpy(buf + 16, &c_len, 4);
        if (fn_len > 0) std::memcpy(buf + 20, fname.data(), fn_len);
        if (s_len > 0 && src) std::memcpy(buf + 20 + fn_len, src, s_len);
        std::memcpy(buf + 20 + fn_len + s_len, cached->data, c_len);
        out.bytes = buf;
        out.len = total;
        return out;
    } catch (...) {
        std::free(out.bytes);
        out.bytes = nullptr;
        out.len = 0;
        out.err = dupCppString("out of memory");
        return out;
    }
}
extern "C" V8EvalResult v8_run_bytecode_ex(JsbayV8Context *ctx, const uint8_t *bytes, size_t len, int *out_decode_failed) {
    return evalBytecodeEnvelope(ctx, bytes, len, true, out_decode_failed, nullptr);
}
extern "C" V8ValueResult v8_run_bytecode_value(JsbayV8Context *ctx, const uint8_t *bytes, size_t len, int *out_decode_failed) {
    V8Value val = nullptr;
    V8EvalResult r = evalBytecodeEnvelope(ctx, bytes, len, true, out_decode_failed, &val);
    std::free(r.result);
    if (r.err && r.err_len == std::numeric_limits<size_t>::max()) {
        return {val, nullptr};
    }
    return {val, r.err};
}

extern "C" void v8_install_module_loader(JsbayV8Context *c, void *user_data, V8ModResolveFn resolve, V8ModLoadFn load, V8ModFreeResolvedFn free_resolved) {
    if (!c) return;
    c->mod_user_data = user_data;
    c->mod_resolve = resolve;
    c->mod_load = load;
    c->mod_free_resolved = free_resolved;
}
extern "C" void v8_uninstall_module_loader(JsbayV8Context *c) {
    if (!c) return;
    c->mod_user_data = nullptr;
    c->mod_resolve = nullptr;
    c->mod_load = nullptr;
    c->mod_free_resolved = nullptr;
    if (c->rt && c->rt->isolate) {
        v8::Locker locker(c->rt->isolate);
        for (auto &lm : c->loaded_modules) lm.mod.Reset();
        for (auto &fm : c->failed_modules) fm.second.exception.Reset();
    }
    c->loaded_modules.clear();
    c->failed_modules.clear();
}
extern "C" V8EvalResult v8_eval_module(JsbayV8Context *c, const char *src, size_t src_len, const char *filename, size_t filename_len) {
    if (!c || !c->rt || !c->rt->isolate) {
        return makeEvalErrResult("no context", 10);
    }
    try {
        ScopeGuard guard(c);
        v8::Isolate *isolate = c->rt->isolate;
        std::string fname(filename ? filename : "", filename_len);
        if (fname.empty()) fname = "<module>";
        v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, fname.data(), fname.size()), true);
        v8::ScriptCompiler::Source source(newV8String(isolate, src ? src : "", src_len), origin);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Module> mod;
        if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(&mod)) {
            std::string msg = formatTryCatch(c, tc, fname.c_str());
            return makeEvalErrResult(msg.data(), msg.size());
        }
        LoadedModule lm;
        lm.canonical_id = fname;
        lm.mod.Reset(isolate, mod);
        c->loaded_modules.push_back(std::move(lm));
        return finishModuleEval(c, mod, fname);
    } catch (...) {
        return makeEvalOomResult();
    }
}
extern "C" V8EvalResult v8_import_module(JsbayV8Context *c, const char *specifier) {
    if (!c || !c->rt || !c->rt->isolate || !specifier) {
        return makeEvalErrResult("no context", 10);
    }
    if (!c->mod_resolve || !c->mod_load) {
        return makeEvalErrResult("module loader is not installed", 30);
    }
    try {
        ScopeGuard guard(c);
        v8::Isolate *isolate = c->rt->isolate;
        std::string canonical_id = specifier;
        if (c->mod_resolve) {
            if (char *resolved = c->mod_resolve(c->mod_user_data, "<entry>", specifier)) {
                canonical_id.assign(resolved);
                if (c->mod_free_resolved) c->mod_free_resolved(c->mod_user_data, resolved);
            }
        }

        auto fail_it = c->failed_modules.find(canonical_id);
        if (fail_it != c->failed_modules.end()) {
            return makeEvalErrResult(fail_it->second.message.data(), fail_it->second.message.size());
        }
        for (const auto &entry : c->loaded_modules) {
            if (entry.canonical_id == canonical_id) {
                return finishModuleEval(c, entry.mod.Get(isolate), canonical_id);
            }
        }
        const char *src_ptr = nullptr;
        size_t src_len = 0;
        if (!c->mod_load(c->mod_user_data, canonical_id.c_str(), &src_ptr, &src_len)) {
            std::string msg = "Failed to load module: " + canonical_id;
            FailedModule fm;
            fm.message = msg;
            fm.exception.Reset(isolate, v8::Exception::Error(newV8String(isolate, msg.data(), msg.size())));
            c->failed_modules.emplace(canonical_id, std::move(fm));
            return makeEvalErrResult(msg.data(), msg.size());
        }
        v8::ScriptOrigin origin = v8compat::makeScriptOrigin(isolate, newV8String(isolate, canonical_id.data(), canonical_id.size()), true);
        v8::ScriptCompiler::Source source(newV8String(isolate, src_ptr, src_len), origin);
        v8::TryCatch tc(isolate);
        v8::Local<v8::Module> mod;
        if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(&mod)) {
            std::string msg = formatTryCatch(c, tc, canonical_id.c_str());
            FailedModule fm;
            fm.message = msg;
            if (tc.HasCaught()) fm.exception.Reset(isolate, tc.Exception());
            c->failed_modules.emplace(canonical_id, std::move(fm));
            return makeEvalErrResult(msg.data(), msg.size());
        }
        LoadedModule lm;
        lm.canonical_id = canonical_id;
        lm.mod.Reset(isolate, mod);
        c->loaded_modules.push_back(std::move(lm));
        return finishModuleEval(c, mod, canonical_id);
    } catch (...) {
        return makeEvalOomResult();
    }
}
