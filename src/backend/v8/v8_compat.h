#ifndef JSBAY_V8_COMPAT_H
#define JSBAY_V8_COMPAT_H

#include <v8-version.h>
#include <v8.h>

#include <cstdlib>
#include <cstring>
#include <type_traits>
#include <unistd.h>

#ifndef JSBAY_V8_VERSION_AT_LEAST
#define JSBAY_V8_VERSION_AT_LEAST(major, minor) \
    ((V8_MAJOR_VERSION > (major)) || (V8_MAJOR_VERSION == (major) && V8_MINOR_VERSION >= (minor)))
#endif

#ifndef JSBAY_V8_HAS_POINTER_TAGS
#define JSBAY_V8_HAS_POINTER_TAGS JSBAY_V8_VERSION_AT_LEAST(14, 0)
#endif

namespace v8compat {

template <typename V8T = v8::V8>
inline bool initializeICU(const char *compiled_path) {
    const char *env_path = std::getenv("JSBAY_V8_ICU_DATA_PATH");
    if (env_path && env_path[0] != '\0') {
        if (::access(env_path, R_OK) != 0) return false;
        return V8T::InitializeICU(env_path);
    }
    if (compiled_path && compiled_path[0] != '\0') {
        if (::access(compiled_path, R_OK) == 0 && V8T::InitializeICU(compiled_path)) return true;
        if constexpr (requires { V8T::InitializeICU(); }) {
            if (V8T::InitializeICU()) return true;
        }
        return V8T::InitializeICUDefaultLocation(nullptr);
    }
    if constexpr (requires { V8T::InitializeICU(); }) {
        if (V8T::InitializeICU()) return true;
    }
    return V8T::InitializeICUDefaultLocation(nullptr);
}

template <typename Ctx = v8::Context>
inline v8::Isolate *contextIsolate(v8::Local<Ctx> ctx) {
    if constexpr (requires(v8::Local<Ctx> c) { c->GetIsolate(); }) {
        return ctx->GetIsolate();
    } else {
        return v8::Isolate::GetCurrent();
    }
}

template <typename Ctx = v8::Context, typename V8Ns = v8::Context>
inline void setEmbedderPointer(v8::Local<Ctx> ctx, int index, void *ptr) {
#if JSBAY_V8_HAS_POINTER_TAGS
    if constexpr (requires(v8::Local<Ctx> c) { c->SetAlignedPointerInEmbedderDataV2(index, ptr, v8::kEmbedderDataTypeTagDefault); }) {
        ctx->SetAlignedPointerInEmbedderDataV2(index, ptr, v8::kEmbedderDataTypeTagDefault);
    } else if constexpr (requires(v8::Local<Ctx> c) { c->SetAlignedPointerInEmbedderData(index, ptr, v8::kEmbedderDataTypeTagDefault); }) {
        ctx->SetAlignedPointerInEmbedderData(index, ptr, v8::kEmbedderDataTypeTagDefault);
    } else {
        (void)sizeof(V8Ns);
        ctx->SetAlignedPointerInEmbedderData(index, ptr);
    }
#else
    (void)sizeof(V8Ns);
    ctx->SetAlignedPointerInEmbedderData(index, ptr);
#endif
}

template <typename T, typename Ctx = v8::Context>
inline T *getEmbedderPointer(v8::Local<Ctx> ctx, v8::Isolate *isolate, int index) {
#if JSBAY_V8_HAS_POINTER_TAGS
    if constexpr (requires(v8::Local<Ctx> c) { c->GetAlignedPointerFromEmbedderData(isolate, index, v8::kEmbedderDataTypeTagDefault); }) {
        return static_cast<T *>(ctx->GetAlignedPointerFromEmbedderData(isolate, index, v8::kEmbedderDataTypeTagDefault));
    } else if constexpr (requires(v8::Local<Ctx> c) { c->GetAlignedPointerFromEmbedderData(index, v8::kEmbedderDataTypeTagDefault); }) {
        return static_cast<T *>(ctx->GetAlignedPointerFromEmbedderData(index, v8::kEmbedderDataTypeTagDefault));
    } else {
        (void)isolate;
        return static_cast<T *>(ctx->GetAlignedPointerFromEmbedderData(index));
    }
#else
    (void)isolate;
    return static_cast<T *>(ctx->GetAlignedPointerFromEmbedderData(index));
#endif
}

template <typename Obj = v8::Object>
inline void setInternalPointer(v8::Local<Obj> obj, int index, void *ptr) {
#if JSBAY_V8_HAS_POINTER_TAGS
    if constexpr (requires(v8::Local<Obj> o) { o->SetAlignedPointerInInternalField(index, ptr, v8::kEmbedderDataTypeTagDefault); }) {
        obj->SetAlignedPointerInInternalField(index, ptr, v8::kEmbedderDataTypeTagDefault);
    } else {
        obj->SetAlignedPointerInInternalField(index, ptr);
    }
#else
    obj->SetAlignedPointerInInternalField(index, ptr);
#endif
}

template <typename T, typename Obj = v8::Object>
inline T *getInternalPointer(v8::Local<Obj> obj, v8::Isolate *isolate, int index) {
#if JSBAY_V8_HAS_POINTER_TAGS
    if constexpr (requires(v8::Local<Obj> o) { o->GetAlignedPointerFromInternalField(isolate, index, v8::kEmbedderDataTypeTagDefault); }) {
        return static_cast<T *>(obj->GetAlignedPointerFromInternalField(isolate, index, v8::kEmbedderDataTypeTagDefault));
    } else if constexpr (requires(v8::Local<Obj> o) { o->GetAlignedPointerFromInternalField(index, v8::kEmbedderDataTypeTagDefault); }) {
        return static_cast<T *>(obj->GetAlignedPointerFromInternalField(index, v8::kEmbedderDataTypeTagDefault));
    } else {
        (void)isolate;
        return static_cast<T *>(obj->GetAlignedPointerFromInternalField(index));
    }
#else
    (void)isolate;
    return static_cast<T *>(obj->GetAlignedPointerFromInternalField(index));
#endif
}

template <typename Ext = v8::External>
inline v8::Local<Ext> newExternal(v8::Isolate *isolate, void *ptr) {
#if JSBAY_V8_HAS_POINTER_TAGS
    if constexpr (requires { Ext::New(isolate, ptr, v8::kExternalPointerTypeTagDefault); }) {
        return Ext::New(isolate, ptr, v8::kExternalPointerTypeTagDefault);
    } else {
        return Ext::New(isolate, ptr);
    }
#else
    return Ext::New(isolate, ptr);
#endif
}

template <typename Ext = v8::External>
inline void *externalValue(v8::Local<Ext> ext) {
#if JSBAY_V8_HAS_POINTER_TAGS
    if constexpr (requires(v8::Local<Ext> e) { e->Value(v8::kExternalPointerTypeTagDefault); }) {
        return ext->Value(v8::kExternalPointerTypeTagDefault);
    } else {
        return ext->Value();
    }
#else
    return ext->Value();
#endif
}

template <typename Info>
inline v8::Local<v8::Value> callbackData(const Info &info) {
    if constexpr (requires(const Info &i) { i.DataV2(); }) {
        return info.DataV2().template As<v8::Value>();
    } else {
        return info.Data();
    }
}

template <typename Info>
inline v8::Local<v8::Object> propertyHolder(const Info &info) {
    if constexpr (requires(const Info &i) { i.Holder(); }) {
        return info.Holder();
    } else {
        return info.HolderV2();
    }
}

template <typename Str = v8::String>
inline size_t stringUtf8Length(v8::Isolate *isolate, v8::Local<Str> str) {
    if constexpr (requires(v8::Local<Str> s) { s->Utf8Length(isolate); }) {
        return static_cast<size_t>(str->Utf8Length(isolate));
    } else {
        return static_cast<size_t>(str->Utf8LengthV2(isolate));
    }
}

template <typename Str = v8::String>
inline void stringWriteUtf8(v8::Isolate *isolate, v8::Local<Str> str, char *buf, size_t capacity, bool replace_invalid) {
    if constexpr (requires(v8::Local<Str> s) { s->WriteUtf8(isolate, buf, capacity, Str::WriteFlags::kReplaceInvalidUtf8); }) {
        const int flags = replace_invalid ? static_cast<int>(Str::WriteFlags::kReplaceInvalidUtf8) : static_cast<int>(Str::WriteFlags::kNone);
        (void)str->WriteUtf8(isolate, buf, capacity, flags);
    } else if constexpr (requires(v8::Local<Str> s) { s->WriteUtf8V2(isolate, buf, capacity, Str::WriteFlags::kReplaceInvalidUtf8); }) {
        const int flags = replace_invalid ? static_cast<int>(Str::WriteFlags::kReplaceInvalidUtf8) : static_cast<int>(Str::WriteFlags::kNone);
        (void)str->WriteUtf8V2(isolate, buf, capacity, flags);
    } else {
        int flags = Str::NO_NULL_TERMINATION;
        if (replace_invalid) flags |= Str::REPLACE_INVALID_UTF8;
        (void)str->WriteUtf8(isolate, buf, static_cast<int>(capacity), nullptr, flags);
    }
}

template <typename Str = v8::String>
inline void stringWriteUtf16(v8::Isolate *isolate, v8::Local<Str> str, uint16_t *out, uint32_t len) {
    if constexpr (requires(v8::Local<Str> s) { s->WriteV2(isolate, 0, len, out); }) {
        str->WriteV2(isolate, 0, len, out);
    } else {
        (void)str->Write(isolate, out, 0, static_cast<int>(len), Str::NO_NULL_TERMINATION);
    }
}

template <typename AB = v8::ArrayBuffer>
inline bool arrayBufferWasDetached(v8::Local<AB> buf) {
    if constexpr (requires(v8::Local<AB> b) { b->WasDetached(); }) {
        return buf->WasDetached();
    } else {
        return false;
    }
}

template <typename AB = v8::ArrayBuffer>
inline bool arrayBufferIsResizable(v8::Local<AB> buf) {
    if constexpr (requires(v8::Local<AB> b) { b->IsResizableByUserJavaScript(); }) {
        return buf->IsResizableByUserJavaScript();
    } else {
        return false;
    }
}

template <typename View>
inline v8::Local<v8::ArrayBuffer> arrayBufferViewBuffer(View view) {
    if constexpr (requires(View v) { v->Buffer(); }) {
        return view->Buffer();
    } else {
        return view->GetBuffer().template As<v8::ArrayBuffer>();
    }
}

template <typename AB = v8::ArrayBuffer>
inline void *arrayBufferData(v8::Local<AB> buf) {
    if constexpr (requires(v8::Local<AB> b) { b->Data(); }) {
        return buf->Data();
    } else if constexpr (requires(v8::Local<AB> b) { b->GetBackingStore()->Data(); }) {
        return buf->GetBackingStore()->Data();
    } else {
        return buf->GetContents().Data();
    }
}

template <typename OriginT = v8::ScriptOrigin>
inline OriginT makeScriptOrigin(v8::Isolate *isolate, v8::Local<v8::Value> name, bool is_module = false) {
    if constexpr (requires { OriginT(name, 0, 0, false, -1, v8::Local<v8::Value>(), false, false, is_module); }) {
        (void)isolate;
        return OriginT(name, 0, 0, false, -1, v8::Local<v8::Value>(), false, false, is_module);
    } else {
        return OriginT(isolate, name, 0, 0, false, -1, v8::Local<v8::Value>(), false, false, is_module);
    }
}

template <typename Mod = v8::Module>
inline bool moduleEvaluate(v8::Local<Mod> mod, v8::Local<v8::Context> ctx, v8::Local<v8::Value> *out_ret) {
    auto maybe = mod->Evaluate(ctx);
    using MaybeT = decltype(maybe);
    if constexpr (std::is_same_v<MaybeT, v8::MaybeLocal<v8::Promise>>) {
        v8::Local<v8::Promise> prom;
        if (!maybe.ToLocal(&prom)) return false;
        *out_ret = prom;
        return true;
    } else {
        return maybe.ToLocal(out_ret);
    }
}

template <typename FnPtr>
struct CallbackTraits;

template <typename R, typename A1, typename A2>
struct CallbackTraits<R (*)(A1, const A2 &)> {
    using Ret = R;
    using LastInfo = A2;
};

template <typename R, typename A1, typename A2, typename A3>
struct CallbackTraits<R (*)(A1, A2, const A3 &)> {
    using Ret = R;
    using LastInfo = A3;
};

template <typename GetterRet>
inline GetterRet propYes() {
    if constexpr (!std::is_void_v<GetterRet>) {
        return GetterRet::kYes;
    }
}

template <typename GetterRet>
inline GetterRet propNo() {
    if constexpr (!std::is_void_v<GetterRet>) {
        return GetterRet::kNo;
    }
}

using PropGetterRet = typename CallbackTraits<decltype(v8::NamedPropertyHandlerConfiguration::getter)>::Ret;
using PropSetterTraits = CallbackTraits<decltype(v8::NamedPropertyHandlerConfiguration::setter)>;
using PropSetterRet = typename PropSetterTraits::Ret;
using PropSetterInfo = typename PropSetterTraits::LastInfo;
using PropHandlerData = decltype(v8::NamedPropertyHandlerConfiguration::data);
using IndexedGetterRet = typename CallbackTraits<decltype(v8::IndexedPropertyHandlerConfiguration::getter)>::Ret;
using IndexedSetterTraits = CallbackTraits<decltype(v8::IndexedPropertyHandlerConfiguration::setter)>;
using IndexedSetterRet = typename IndexedSetterTraits::Ret;
using IndexedSetterInfo = typename IndexedSetterTraits::LastInfo;
using IndexedHandlerData = decltype(v8::IndexedPropertyHandlerConfiguration::data);

template <typename InspectorPtr, typename ChannelPtr, typename StringViewT>
inline auto connectInspector(InspectorPtr insp, int group_id, ChannelPtr channel, const StringViewT &state) {
    using InspT = std::remove_pointer_t<InspectorPtr>;
    if constexpr (requires { insp->connect(group_id, channel, state, InspT::kFullyTrusted); }) {
        return insp->connect(group_id, channel, state, InspT::kFullyTrusted);
    } else {
        return insp->connect(group_id, channel, state);
    }
}

}  // namespace v8compat

#endif
