/*
 * Heap snapshots cannot use JS_AtomGetStrRT: its fixed debug buffer silently truncates names and makes embedded NUL bytes indistinguishable from an end of string. This reads only the atom table and uses libc allocation, so a walk neither evaluates JavaScript nor allocates through the engine.
 */
#define JSBAY_HEAP_LABEL_MAX_BYTES (16 * 1024)

#ifdef JS_GC_TYPE
#define JSBAY_QJS_GC_OBJ_TYPE(gp) JS_GC_TYPE(gp)
#else
#define JSBAY_QJS_GC_OBJ_TYPE(gp) (js_rc(gp)->gc_obj_type)
#endif

static int js_heap_write_utf8(char *out, size_t cap, size_t *pos, uint32_t c)
{
    size_t n;
    if (c < 0x80) n = 1;
    else if (c < 0x800) n = 2;
    else if (c < 0x10000) n = 3;
    else n = 4;
    if (*pos > cap - n || *pos > JSBAY_HEAP_LABEL_MAX_BYTES - n)
        return -1;
    if (n == 1) out[(*pos)++] = c;
    else if (n == 2) {
        out[(*pos)++] = 0xc0 | (c >> 6);
        out[(*pos)++] = 0x80 | (c & 0x3f);
    } else if (n == 3) {
        out[(*pos)++] = 0xe0 | (c >> 12);
        out[(*pos)++] = 0x80 | ((c >> 6) & 0x3f);
        out[(*pos)++] = 0x80 | (c & 0x3f);
    } else {
        out[(*pos)++] = 0xf0 | (c >> 18);
        out[(*pos)++] = 0x80 | ((c >> 12) & 0x3f);
        out[(*pos)++] = 0x80 | ((c >> 6) & 0x3f);
        out[(*pos)++] = 0x80 | (c & 0x3f);
    }
    return 0;
}

/* Returns malloc-owned UTF-8 bytes, or NULL when a label is not precise. */
static char *js_heap_atom_name(JSRuntime *rt, JSAtom atom, size_t *name_len)
{
    JSAtomStruct *p;
    JSString *str;
    char number[32];
    char *out;
    size_t cap, pos = 0, len;
    uint32_t c;
    int i;

    *name_len = 0;
    if (__JS_AtomIsTaggedInt(atom)) {
        int n = snprintf(number, sizeof(number), "%u", __JS_AtomToUInt32(atom));
        if (n < 0 || (size_t)n >= sizeof(number))
            return NULL;
        out = (malloc)((size_t)n + 1);
        if (!out)
            return NULL;
        memcpy(out, number, (size_t)n + 1);
        *name_len = (size_t)n;
        return out;
    }
    if (atom == JS_ATOM_NULL || atom >= rt->atom_size)
        return NULL;
    p = rt->atom_array[atom];
    /* Symbols have no lossless property-name spelling in this protocol. */
    if (!p || atom_is_free(p) || p->atom_type != JS_ATOM_TYPE_STRING)
        return NULL;
    str = p;
    len = str->len;
    if (len > JSBAY_HEAP_LABEL_MAX_BYTES)
        return NULL;
    if (len > (SIZE_MAX - 1) / 3)
        return NULL;
    cap = len * 3;
    out = (malloc)(cap + 1);
    if (!out)
        return NULL;
    for (i = 0; i < str->len; i++) {
        c = string_get(str, i);
        if (str->is_wide_char && c >= 0xd800 && c <= 0xdbff &&
            i + 1 < str->len) {
            uint32_t lo = string_get(str, i + 1);
            if (lo >= 0xdc00 && lo <= 0xdfff) {
                c = 0x10000 + ((c - 0xd800) << 10) + (lo - 0xdc00);
                i++;
            }
        }
        if ((c >= 0xd800 && c <= 0xdfff) ||
            js_heap_write_utf8(out, cap, &pos, c)) {
            (free)(out);
            return NULL;
        }
    }
    out[pos] = '\0';
    *name_len = pos;
    return out;
}

static void js_walk_heap_graph_value(JSHeapGraphEdgeVisitor *visit_edge,
                                     void *opaque, JSObject *from,
                                     JSValueConst value, int type,
                                     const char *name, size_t name_len,
                                     uint32_t index)
{
    if (JS_VALUE_GET_TAG(value) == JS_TAG_OBJECT)
        visit_edge(opaque, from, JS_VALUE_GET_OBJ(value), type, name, name_len,
                   index);
}

/* Reads physical object storage only: no JS_GetProperty, getter, or Proxy trap. */
void JS_WalkHeapGraph(JSRuntime *rt, JSHeapGraphNodeVisitor *visit_node,
                      JSHeapGraphEdgeVisitor *visit_edge, void *opaque)
{
    struct list_head *el;
    if (!visit_node || !visit_edge)
        return;
#if !JSBAY_HEAP_SNAPSHOT
    (void)rt;
    (void)opaque;
    return;
#else
    list_for_each(el, &rt->gc_obj_list) {
        JSGCObjectHeader *gp = list_entry(el, JSGCObjectHeader, link);
        JSObject *p;
        const char *name = "Object";
        size_t name_len = sizeof("Object") - 1;
        char *allocated_name = NULL;
        uint64_t size;
        if (JSBAY_QJS_GC_OBJ_TYPE(gp) != JS_GC_OBJ_TYPE_JS_OBJECT)
            continue;
        p = (JSObject *)gp;
        if (p->class_id > 0 && p->class_id < rt->class_count) {
            allocated_name = js_heap_atom_name(rt,
                                                rt->class_array[p->class_id].class_name,
                                                &name_len);
            if (allocated_name) name = allocated_name;
        }
        size = sizeof(JSObject);
        if ((p->class_id == JS_CLASS_ARRAY_BUFFER ||
             p->class_id == JS_CLASS_SHARED_ARRAY_BUFFER) &&
            p->u.array_buffer && p->u.array_buffer->data)
            size = (uint64_t)p->u.array_buffer->byte_length;
        visit_node(opaque, p, name, name_len, (int)p->class_id, size);
        (free)(allocated_name);
    }
    list_for_each(el, &rt->gc_obj_list) {
        JSGCObjectHeader *gp = list_entry(el, JSGCObjectHeader, link);
        JSObject *p;
        JSShapeProperty *prs;
        int i;
        if (JSBAY_QJS_GC_OBJ_TYPE(gp) != JS_GC_OBJ_TYPE_JS_OBJECT)
            continue;
        p = (JSObject *)gp;
        if (p->shape && p->shape->proto)
            visit_edge(opaque, p, p->shape->proto, JS_HEAP_EDGE_PROTOTYPE,
                       "[[Prototype]]", sizeof("[[Prototype]]") - 1, 0);
        if (p->shape && p->prop) {
            prs = get_shape_prop(p->shape);
            for (i = 0; i < p->shape->prop_count; i++, prs++) {
                JSProperty *prop = &p->prop[i];
                const char *name;
                size_t name_len;
                char *allocated_name;
                if (prs->atom == JS_ATOM_NULL)
                    continue;
                allocated_name = js_heap_atom_name(rt, prs->atom, &name_len);
                name = allocated_name;
                if (!(prs->flags & JS_PROP_TMASK))
                    js_walk_heap_graph_value(visit_edge, opaque, p, prop->u.value,
                                             JS_HEAP_EDGE_PROPERTY, name, name_len, 0);
                else if ((prs->flags & JS_PROP_TMASK) == JS_PROP_GETSET) {
                    if (prop->u.getset.getter)
                        visit_edge(opaque, p, prop->u.getset.getter,
                                   JS_HEAP_EDGE_INTERNAL, name, name_len, 0);
                    if (prop->u.getset.setter)
                        visit_edge(opaque, p, prop->u.getset.setter,
                                   JS_HEAP_EDGE_INTERNAL, name, name_len, 0);
                }
                (free)(allocated_name);
            }
        }
        if (p->fast_array &&
            (p->class_id == JS_CLASS_ARRAY || p->class_id == JS_CLASS_ARGUMENTS) &&
            p->u.array.u.values) {
            for (i = 0; i < p->u.array.count; i++)
                js_walk_heap_graph_value(visit_edge, opaque, p,
                                         p->u.array.u.values[i],
                                         JS_HEAP_EDGE_ELEMENT, NULL, 0, i);
        }
    }
#endif
}

#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

static inline size_t jsbay_qjs_ascii_prefix_len(const uint8_t *src, size_t len)
{
    size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_NEON)
    while (i + 16 <= len) {
        if (vmaxvq_u8(vld1q_u8(src + i)) >= 0x80U)
            break;
        i += 16;
    }
#else
    while (i + 8 <= len) {
        uint64_t w;
        memcpy(&w, src + i, 8);
        if ((w & 0x8080808080808080ULL) != 0)
            break;
        i += 8;
    }
#endif
    while (i < len && src[i] < 0x80U)
        i++;
    return i;
}

static inline void jsbay_qjs_widen_u8_to_u16(uint16_t *dst, const uint8_t *src, size_t len)
{
    size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_NEON)
    while (i + 16 <= len) {
        uint8x16_t v = vld1q_u8(src + i);
        vst1q_u16(dst + i, vmovl_u8(vget_low_u8(v)));
        vst1q_u16(dst + i + 8, vmovl_high_u8(v));
        i += 16;
    }
#endif
    while (i < len) {
        dst[i] = src[i];
        i++;
    }
}

static inline JSString *jsbay_qjs_shrink_string(JSRuntime *rt, JSString *str, size_t len, int is_wide)
{
    JSString *shrunk;
#if defined(DUMP_LEAKS) || defined(ENABLE_DUMPS)
    list_del(&str->link);
#endif
    shrunk = js_realloc_rt(rt, str, sizeof(JSString) + (len << is_wide) + 1 - is_wide);
    if (!shrunk)
        shrunk = str;
#if defined(DUMP_LEAKS) || defined(ENABLE_DUMPS)
    list_add_tail(&shrunk->link, &rt->string_list);
#endif
    return shrunk;
}

/* Strictly validate UTF-8 and decode into dst[0..len] UTF-16 code units (caller guarantees dst holds at least len units). Returns 0 on success with *out_len set, or -1 on invalid UTF-8. */
static int jsbay_qjs_decode_utf8_to_u16(const uint8_t *src, size_t len, size_t ascii_prefix, uint16_t *dst, size_t *out_len)
{
    size_t i = ascii_prefix;
    size_t w = ascii_prefix;
    if (ascii_prefix > 0)
        jsbay_qjs_widen_u8_to_u16(dst, src, ascii_prefix);
    while (i < len) {
        uint8_t b0 = src[i];
        if (b0 < 0x80U) {
            dst[w++] = b0;
            i++;
            continue;
        }
        if (b0 < 0xE0U) {
            if (b0 < 0xC2U || i + 2 > len)
                return -1;
            uint8_t b1 = src[i + 1];
            if ((b1 & 0xC0U) != 0x80U)
                return -1;
            dst[w++] = (uint16_t)(((uint32_t)(b0 & 0x1FU) << 6) | (uint32_t)(b1 & 0x3FU));
            i += 2;
        } else if (b0 < 0xF0U) {
            if (i + 3 > len)
                return -1;
            uint8_t b1 = src[i + 1];
            uint8_t b2 = src[i + 2];
            if (((b1 & 0xC0U) != 0x80U) || ((b2 & 0xC0U) != 0x80U))
                return -1;
            if ((b0 == 0xE0U && b1 < 0xA0U) || (b0 == 0xEDU && b1 >= 0xA0U))
                return -1;
            dst[w++] = (uint16_t)(((uint32_t)(b0 & 0x0FU) << 12) |
                                  ((uint32_t)(b1 & 0x3FU) << 6) |
                                  (uint32_t)(b2 & 0x3FU));
            i += 3;
        } else if (b0 <= 0xF4U) {
            if (i + 4 > len)
                return -1;
            uint8_t b1 = src[i + 1];
            uint8_t b2 = src[i + 2];
            uint8_t b3 = src[i + 3];
            if (((b1 & 0xC0U) != 0x80U) || ((b2 & 0xC0U) != 0x80U) || ((b3 & 0xC0U) != 0x80U))
                return -1;
            if ((b0 == 0xF0U && b1 < 0x90U) || (b0 == 0xF4U && b1 >= 0x90U))
                return -1;
            uint32_t cp = (((uint32_t)(b0 & 0x07U) << 18) |
                           ((uint32_t)(b1 & 0x3FU) << 12) |
                           ((uint32_t)(b2 & 0x3FU) << 6) |
                           (uint32_t)(b3 & 0x3FU)) - 0x10000U;
            dst[w++] = (uint16_t)(0xD800U | (cp >> 10));
            dst[w++] = (uint16_t)(0xDC00U | (cp & 0x3FFU));
            i += 4;
        } else {
            return -1;
        }
    }
    *out_len = w;
    return 0;
}

/* Strictly validate and decode ASCII+Latin-1 UTF-8 into 8-bit dst. Returns 0 when done, 1 when a code point >= 0x100 is encountered (with *out_len and *out_i set), or -1 on invalid UTF-8. */
static int jsbay_qjs_decode_utf8_to_u8(const uint8_t *src, size_t len, size_t ascii_prefix, uint8_t *dst, size_t *out_len, size_t *out_i)
{
    size_t i = ascii_prefix;
    size_t w = ascii_prefix;
    if (ascii_prefix > 0)
        memcpy(dst, src, ascii_prefix);
    while (i < len) {
        uint8_t b0 = src[i];
        if (b0 < 0x80U) {
            dst[w++] = b0;
            i++;
            continue;
        }
        if (b0 == 0xC2U || b0 == 0xC3U) {
            if (i + 2 > len)
                return -1;
            uint8_t b1 = src[i + 1];
            if ((b1 & 0xC0U) != 0x80U)
                return -1;
            dst[w++] = (uint8_t)(((b0 & 0x1FU) << 6) | (b1 & 0x3FU));
            i += 2;
        } else if (b0 >= 0xC4U && b0 <= 0xF4U) {
            *out_len = w;
            *out_i = i;
            return 1;
        } else {
            return -1;
        }
    }
    *out_len = w;
    *out_i = i;
    return 0;
}

/* Strictly validate UTF-8 and compute exact QuickJS code-unit length (UTF-16 units) and width.
 * Returns 0 on valid UTF-8, or -1 on invalid UTF-8. */
static int jsbay_qjs_measure_utf8(const uint8_t *src, size_t len, size_t ascii_prefix,
                                  size_t *out_len, int *out_is_wide)
{
    size_t i = ascii_prefix;
    size_t units = ascii_prefix;
    int is_wide = 0;
    while (i < len) {
        uint8_t b0 = src[i];
        if (b0 < 0x80U) {
            i += 1;
            units += 1;
        } else if (b0 >= 0xC2U && b0 <= 0xDFU) {
            if (i + 2 > len) return -1;
            uint8_t b1 = src[i + 1];
            if ((b1 & 0xC0U) != 0x80U) return -1;
            uint32_t cp = ((uint32_t)(b0 & 0x1FU) << 6) | (uint32_t)(b1 & 0x3FU);
            if (cp > 0xFFU) is_wide = 1;
            i += 2;
            units += 1;
        } else if (b0 >= 0xE0U && b0 <= 0xEFU) {
            if (i + 3 > len) return -1;
            uint8_t b1 = src[i + 1], b2 = src[i + 2];
            if ((b1 & 0xC0U) != 0x80U || (b2 & 0xC0U) != 0x80U) return -1;
            if (b0 == 0xE0U && b1 < 0xA0U) return -1;
            if (b0 == 0xEDU && b1 >= 0xA0U) return -1;
            is_wide = 1;
            i += 3;
            units += 1;
        } else if (b0 >= 0xF0U && b0 <= 0xF4U) {
            if (i + 4 > len) return -1;
            uint8_t b1 = src[i + 1], b2 = src[i + 2], b3 = src[i + 3];
            if ((b1 & 0xC0U) != 0x80U || (b2 & 0xC0U) != 0x80U || (b3 & 0xC0U) != 0x80U) return -1;
            if (b0 == 0xF0U && b1 < 0x90U) return -1;
            if (b0 == 0xF4U && b1 >= 0x90U) return -1;
            is_wide = 1;
            i += 4;
            units += 2;
        } else {
            return -1;
        }
    }
    *out_len = units;
    *out_is_wide = is_wide;
    return 0;
}

/* Exact-size fallback used when input byte length exceeds JS_STRING_LEN_MAX or optimistic
 * pre-allocation hits JS_SetMemoryLimit. Preserves *out_invalid=1 precedence over OOM. */
static JSValue jsbay_qjs_new_utf8_string_exact(JSContext *ctx, const uint8_t *src, size_t len,
                                               size_t ascii_prefix, int *out_invalid)
{
    size_t units = 0;
    int is_wide = 0;
    if (jsbay_qjs_measure_utf8(src, len, ascii_prefix, &units, &is_wide) < 0) {
        *out_invalid = 1;
        return JS_UNDEFINED;
    }
    if (units > JS_STRING_LEN_MAX)
        return JS_EXCEPTION;
    JSString *s = js_alloc_string_rt(ctx->rt, (int)units, is_wide);
    if (!s)
        return JS_EXCEPTION;
    if (!is_wide) {
        size_t w = 0, resume_i = 0;
#ifdef JS_EXTERN
        uint8_t *d8 = str8(s);
#else
        uint8_t *d8 = s->u.str8;
#endif
        if (ascii_prefix > 0) memcpy(d8, src, ascii_prefix);
        if (jsbay_qjs_decode_utf8_to_u8(src, len, ascii_prefix, d8, &w, &resume_i) != 0 || w != units) {
            js_free_string(ctx->rt, s);
            *out_invalid = 1;
            return JS_UNDEFINED;
        }
        d8[units] = '\0';
    } else {
        size_t w = 0;
#ifdef JS_EXTERN
        uint16_t *d16 = str16(s);
#else
        uint16_t *d16 = s->u.str16;
#endif
        if (jsbay_qjs_decode_utf8_to_u16(src, len, ascii_prefix, d16, &w) != 0 || w != units) {
            js_free_string(ctx->rt, s);
            *out_invalid = 1;
            return JS_UNDEFINED;
        }
    }
    s->len = (int)units;
    return JS_MKPTR(JS_TAG_STRING, s);
}

/* Strictly validate UTF-8 and construct a JSString in a single pass without redundant validation or widening reallocations. Sets *out_invalid=1 (returning JS_UNDEFINED, no pending exception) on invalid UTF-8, or returns JS_EXCEPTION on OOM/length overflow (caller validates UTF-8 on OOM to preserve InvalidArgument precedence). */
JSValue jsbay_qjs_new_utf8_string(JSContext *ctx, const char *ptr, size_t len, int *out_invalid)
{
    const uint8_t *src = (const uint8_t *)ptr;
    size_t ascii_prefix, w = 0, resume_i = 0;
    uint8_t first;
    *out_invalid = 0;
    ascii_prefix = (len == 0) ? 0 : jsbay_qjs_ascii_prefix_len(src, len);
    if (len > JS_STRING_LEN_MAX) {
        if (ascii_prefix == len)
            return JS_EXCEPTION;
        return jsbay_qjs_new_utf8_string_exact(ctx, src, len, ascii_prefix, out_invalid);
    }
    if (len == 0 || ascii_prefix == len) {
        JSString *s8 = js_alloc_string_rt(ctx->rt, (int)len, 0);
        uint8_t *d8;
        if (!s8)
            return JS_EXCEPTION;
#ifdef JS_EXTERN
        d8 = str8(s8);
#else
        d8 = s8->u.str8;
#endif
        if (len > 0)
            memcpy(d8, ptr, len);
        d8[len] = '\0';
        return JS_MKPTR(JS_TAG_STRING, s8);
    }
    first = src[ascii_prefix];
    if (first < 0xC2U || first > 0xF4U) {
        *out_invalid = 1;
        return JS_UNDEFINED;
    }
    if (first == 0xC2U || first == 0xC3U) {
        JSString *s8 = js_alloc_string_rt(ctx->rt, (int)len, 0);
        uint8_t *d8;
        int rc;
        if (!s8)
            return jsbay_qjs_new_utf8_string_exact(ctx, src, len, ascii_prefix, out_invalid);
#ifdef JS_EXTERN
        d8 = str8(s8);
#else
        d8 = s8->u.str8;
#endif
        rc = jsbay_qjs_decode_utf8_to_u8(src, len, ascii_prefix, d8, &w, &resume_i);
        if (rc < 0) {
            js_free_string(ctx->rt, s8);
            *out_invalid = 1;
            return JS_UNDEFINED;
        }
        if (rc == 0) {
            d8[w] = '\0';
            if (w < len) {
                s8 = jsbay_qjs_shrink_string(ctx->rt, s8, w, 0);
#ifdef JS_EXTERN
                d8 = str8(s8);
#else
                d8 = s8->u.str8;
#endif
                d8[w] = '\0';
            }
            s8->len = (int)w;
            return JS_MKPTR(JS_TAG_STRING, s8);
        }
        {
            size_t cap16 = w + (len - resume_i);
            JSString *s16;
            uint16_t *d16;
            size_t total_w = 0;
            /* Release s8 before allocating s16 to avoid holding both buffers during wide conversion. */
            js_free_string(ctx->rt, s8);
            s16 = js_alloc_string_rt(ctx->rt, (int)cap16, 1);
            if (!s16)
                return jsbay_qjs_new_utf8_string_exact(ctx, src, len, ascii_prefix, out_invalid);
#ifdef JS_EXTERN
            d16 = str16(s16);
#else
            d16 = s16->u.str16;
#endif
            if (jsbay_qjs_decode_utf8_to_u16(src, len, ascii_prefix, d16, &total_w) < 0) {
                js_free_string(ctx->rt, s16);
                *out_invalid = 1;
                return JS_UNDEFINED;
            }
            if (total_w < cap16)
                s16 = jsbay_qjs_shrink_string(ctx->rt, s16, total_w, 1);
            s16->len = (int)total_w;
            return JS_MKPTR(JS_TAG_STRING, s16);
        }
    }
    {
        JSString *s16 = js_alloc_string_rt(ctx->rt, (int)len, 1);
        uint16_t *d16;
        if (!s16)
            return jsbay_qjs_new_utf8_string_exact(ctx, src, len, ascii_prefix, out_invalid);
#ifdef JS_EXTERN
        d16 = str16(s16);
#else
        d16 = s16->u.str16;
#endif
        if (jsbay_qjs_decode_utf8_to_u16(src, len, ascii_prefix, d16, &w) < 0) {
            js_free_string(ctx->rt, s16);
            *out_invalid = 1;
            return JS_UNDEFINED;
        }
        if (w < len)
            s16 = jsbay_qjs_shrink_string(ctx->rt, s16, w, 1);
        s16->len = (int)w;
        return JS_MKPTR(JS_TAG_STRING, s16);
    }
}

static int jsbay_qjs_is_ascii(const uint8_t *src, size_t len)
{
    size_t i = 0;
    size_t limit;
    uint64_t word = 0;
    uint64_t acc = 0;
    uint8_t tail = 0;
#if defined(__aarch64__) && defined(__ARM_NEON)
    if (len == 16)
        return vmaxvq_u8(vld1q_u8(src)) < 0x80U;
    if (len > 16) {
        uint8x16_t a0 = vld1q_u8(src);
        uint8x16_t a1 = vdupq_n_u8(0);
        uint8x16_t a2 = a1;
        uint8x16_t a3 = a1;
        if (vmaxvq_u8(a0) >= 0x80U)
            return 0;
        i = 16;
        while (i + 64 <= len) {
            limit = i + 1024;
            if (limit > len) limit = len;
            while (i + 64 <= limit) {
                a0 = vorrq_u8(a0, vld1q_u8(src + i));
                a1 = vorrq_u8(a1, vld1q_u8(src + i + 16));
                a2 = vorrq_u8(a2, vld1q_u8(src + i + 32));
                a3 = vorrq_u8(a3, vld1q_u8(src + i + 48));
                i += 64;
            }
            a0 = vorrq_u8(vorrq_u8(a0, a1), vorrq_u8(a2, a3));
            if (vmaxvq_u8(a0) >= 0x80U)
                return 0;
            a1 = vdupq_n_u8(0);
            a2 = a1;
            a3 = a1;
        }
        while (i + 16 <= len) {
            a0 = vorrq_u8(a0, vld1q_u8(src + i));
            i += 16;
        }
        while (i < len) tail |= src[i++];
        return (vmaxvq_u8(a0) | tail) < 0x80U;
    }
#else
    if (len >= 8) {
        memcpy(&word, src, 8);
        if ((word & 0x8080808080808080ULL) != 0)
            return 0;
        i = 8;
        while (i + 32 <= len) {
            uint64_t a0 = 0, a1 = 0, a2 = 0, a3 = 0;
            uint64_t w0, w1, w2, w3;
            limit = i + 1024;
            if (limit > len) limit = len;
            while (i + 32 <= limit) {
                memcpy(&w0, src + i, 8);
                memcpy(&w1, src + i + 8, 8);
                memcpy(&w2, src + i + 16, 8);
                memcpy(&w3, src + i + 24, 8);
                a0 |= w0;
                a1 |= w1;
                a2 |= w2;
                a3 |= w3;
                i += 32;
            }
            acc = (a0 | a1) | (a2 | a3);
            if ((acc & 0x8080808080808080ULL) != 0)
                return 0;
        }
    }
#endif
    while (i + 8 <= len) {
        memcpy(&word, src + i, 8);
        acc |= word;
        i += 8;
    }
    while (i < len) tail |= src[i++];
    return ((acc & 0x8080808080808080ULL) == 0) && (tail < 0x80U);
}

static inline void jsbay_qjs_encode_latin1_to_utf8(const uint8_t *src, size_t len, uint8_t *dst, size_t *out_len)
{
    uint8_t *q = dst;
    size_t i;
    for (i = 0; i < len; i++) {
        uint8_t c = src[i];
        if (c < 0x80U) {
            *q++ = c;
        } else {
            *q++ = (uint8_t)(0xC0U | (c >> 6));
            *q++ = (uint8_t)(0x80U | (c & 0x3FU));
        }
    }
    *out_len = (size_t)(q - dst);
}

static inline size_t jsbay_qjs_utf16_utf8_len(const uint16_t *src, size_t len)
{
    size_t i = 0;
    size_t n = 0;
    while (i < len) {
        uint16_t c = src[i++];
        if (c < 0x80U) {
            n += 1;
        } else if (c < 0x800U) {
            n += 2;
        } else if (c >= 0xD800U && c <= 0xDBFFU && i < len &&
                   src[i] >= 0xDC00U && src[i] <= 0xDFFFU) {
            i++;
            n += 4;
        } else {
            /* BMP 0x800..0xFFFF and unpaired surrogates (U+FFFD) both encode to 3 bytes. */
            n += 3;
        }
    }
    return n;
}

static inline void jsbay_qjs_encode_utf16_to_utf8(const uint16_t *src, size_t len, uint8_t *dst, size_t *out_len)
{
    size_t i = 0;
    uint8_t *q = dst;
    while (i < len) {
        uint16_t c = src[i++];
        if (c < 0x80U) {
            *q++ = (uint8_t)c;
        } else if (c < 0x800U) {
            *q++ = (uint8_t)(0xC0U | (c >> 6));
            *q++ = (uint8_t)(0x80U | (c & 0x3FU));
        } else if (c >= 0xD800U && c <= 0xDBFFU) {
            if (i < len && src[i] >= 0xDC00U && src[i] <= 0xDFFFU) {
                uint32_t lo = src[i++];
                uint32_t cp = 0x10000U + (((uint32_t)(c - 0xD800U) << 10) | (lo - 0xDC00U));
                *q++ = (uint8_t)(0xF0U | (cp >> 18));
                *q++ = (uint8_t)(0x80U | ((cp >> 12) & 0x3FU));
                *q++ = (uint8_t)(0x80U | ((cp >> 6) & 0x3FU));
                *q++ = (uint8_t)(0x80U | (cp & 0x3FU));
            } else {
                *q++ = 0xEFU;
                *q++ = 0xBFU;
                *q++ = 0xBDU;
            }
        } else if (c >= 0xDC00U && c <= 0xDFFFU) {
            *q++ = 0xEFU;
            *q++ = 0xBFU;
            *q++ = 0xBDU;
        } else {
            *q++ = (uint8_t)(0xE0U | (c >> 12));
            *q++ = (uint8_t)(0x80U | ((c >> 6) & 0x3FU));
            *q++ = (uint8_t)(0x80U | (c & 0x3FU));
        }
    }
    *out_len = (size_t)(q - dst);
}

/* Copy a contiguous JSString (ASCII, Latin-1, or UTF-16) directly as valid UTF-8 (replacing unpaired surrogates with U+FFFD) without allocating a temporary JSString or JS_ToCStringLen buffer. Returns 0 on copy, 2 when buffer is too small (with *out_len set and dst untouched), or -1 to delegate non-string values. */
int jsbay_qjs_copy_utf8_into(JSValueConst val, uint8_t *dst, size_t cap, size_t *out_len)
{
    JSString *s;
    size_t len;

    if (JS_VALUE_GET_TAG(val) != JS_TAG_STRING)
        return -1;
    s = (JSString *)JS_VALUE_GET_PTR(val);
    if (!s)
        return -1;
    len = (size_t)s->len;
    if (!s->is_wide_char) {
        const uint8_t *src;
#ifdef JS_EXTERN
        src = str8(s);
#else
        src = s->u.str8;
#endif
        if (jsbay_qjs_is_ascii(src, len)) {
            *out_len = len;
            if (!dst || cap < len)
                return 2;
            if (len > 0)
                memcpy(dst, src, len);
            return 0;
        }
        if (len > SIZE_MAX / 2)
            return -1;
        if (dst && cap >= len * 2) {
            jsbay_qjs_encode_latin1_to_utf8(src, len, dst, out_len);
            return 0;
        }
        {
            size_t i, non_ascii = 0, needed;
            for (i = 0; i < len; i++)
                non_ascii += (size_t)(src[i] >> 7);
            needed = len + non_ascii;
            *out_len = needed;
            if (!dst || cap < needed)
                return 2;
            jsbay_qjs_encode_latin1_to_utf8(src, len, dst, out_len);
            return 0;
        }
    }
    {
        const uint16_t *src;
#ifdef JS_EXTERN
        src = str16(s);
#else
        src = s->u.str16;
#endif
        if (len > SIZE_MAX / 3)
            return -1;
        if (dst && cap >= len * 3) {
            jsbay_qjs_encode_utf16_to_utf8(src, len, dst, out_len);
            return 0;
        }
        {
            size_t needed = jsbay_qjs_utf16_utf8_len(src, len);
            *out_len = needed;
            if (!dst || cap < needed)
                return 2;
            jsbay_qjs_encode_utf16_to_utf8(src, len, dst, out_len);
            return 0;
        }
    }
}

_Static_assert(offsetof(JSMallocBlockHeader, user_data) - offsetof(JSMallocBlockHeader, ref_count) == sizeof(int), "JSMallocBlockHeader.ref_count must immediately precede user_data");
_Static_assert(sizeof(((JSMallocBlockHeader *)0)->ref_count) == sizeof(int), "JSMallocBlockHeader.ref_count must match c_int");

int jsbay_qjs_try_release_non_final(JSValue val)
{
    if (!JS_VALUE_HAS_REF_COUNT(val))
        return 1;
    if (js_rc(JS_VALUE_GET_PTR(val))->ref_count > 1) {
        js_rc(JS_VALUE_GET_PTR(val))->ref_count--;
        return 1;
    }
    return 0;
}

enum {
    JSBAY_QJS_BUF_NOT_BUFFER = 0,
    JSBAY_QJS_BUF_LIVE = 1,
    JSBAY_QJS_BUF_DETACHED = 2,
    JSBAY_QJS_BUF_OOB = 3
};

static inline int jsbay_qjs_read_ab(JSObject *p, uint8_t **out_ptr, size_t *out_len)
{
    JSArrayBuffer *abuf = p->u.array_buffer;
    if (!abuf || abuf->detached) {
        *out_ptr = NULL;
        *out_len = 0;
        return JSBAY_QJS_BUF_DETACHED;
    }
    *out_len = (size_t)abuf->byte_length;
    *out_ptr = abuf->data;
    return JSBAY_QJS_BUF_LIVE;
}

static inline int jsbay_qjs_read_ta(JSObject *p, uint8_t **out_ptr, size_t *out_len,
                                    size_t *out_bpe, int *out_kind)
{
    JSTypedArray *ta = p->u.typed_array;
    JSArrayBuffer *abuf;
    uint32_t size_log2;
    size_t len, ab_len, off;

    if (!ta || !ta->buffer) {
        *out_ptr = NULL;
        *out_len = 0;
        return JSBAY_QJS_BUF_OOB;
    }
    abuf = ta->buffer->u.array_buffer;
    if (!abuf || abuf->detached) {
        *out_ptr = NULL;
        *out_len = 0;
        return JSBAY_QJS_BUF_DETACHED;
    }
    if (typed_array_is_oob(p)) {
        *out_ptr = NULL;
        *out_len = 0;
        return JSBAY_QJS_BUF_OOB;
    }
    size_log2 = typed_array_size_log2(p->class_id);
    len = ((size_t)p->u.array.count) << size_log2;
    off = (size_t)ta->offset;
    ab_len = (size_t)abuf->byte_length;
    if (off > ab_len || len > ab_len - off) {
        *out_ptr = NULL;
        *out_len = 0;
        return JSBAY_QJS_BUF_OOB;
    }
    *out_len = len;
    *out_ptr = abuf->data ? (abuf->data + off) : NULL;
    if (out_bpe)
        *out_bpe = ((size_t)1) << size_log2;
    if (out_kind)
        *out_kind = (int)(p->class_id - JS_CLASS_UINT8C_ARRAY);
    return JSBAY_QJS_BUF_LIVE;
}

static inline int jsbay_qjs_dataview_is_oob(const JSArrayBuffer *abuf, const JSTypedArray *ta)
{
    int64_t len = abuf->byte_length;
    if (abuf->detached)
        return 1;
    if ((int64_t)ta->offset > len)
        return 1;
    if (ta->track_rab)
        return 0;
    return (int64_t)ta->offset + (int64_t)ta->length > len;
}

static inline int jsbay_qjs_read_dv(JSObject *p, uint8_t **out_ab_ptr, size_t *out_ab_len,
                                    size_t *out_off, size_t *out_len)
{
    JSTypedArray *ta = p->u.typed_array;
    JSArrayBuffer *abuf;
    size_t ab_len, off, len;

    if (!ta || !ta->buffer) {
        *out_ab_ptr = NULL;
        *out_ab_len = 0;
        *out_off = 0;
        *out_len = 0;
        return JSBAY_QJS_BUF_OOB;
    }
    abuf = ta->buffer->u.array_buffer;
    if (!abuf || abuf->detached) {
        *out_ab_ptr = NULL;
        *out_ab_len = 0;
        *out_off = 0;
        *out_len = 0;
        return JSBAY_QJS_BUF_DETACHED;
    }
    if (jsbay_qjs_dataview_is_oob(abuf, ta)) {
        *out_ab_ptr = NULL;
        *out_ab_len = 0;
        *out_off = 0;
        *out_len = 0;
        return JSBAY_QJS_BUF_OOB;
    }
    ab_len = (size_t)abuf->byte_length;
    off = (size_t)ta->offset;
    len = ta->track_rab ? (ab_len - off) : (size_t)ta->length;
    if (off > ab_len || len > ab_len - off) {
        *out_ab_ptr = NULL;
        *out_ab_len = 0;
        *out_off = 0;
        *out_len = 0;
        return JSBAY_QJS_BUF_OOB;
    }
    *out_ab_ptr = abuf->data;
    *out_ab_len = ab_len;
    *out_off = off;
    *out_len = len;
    return JSBAY_QJS_BUF_LIVE;
}

int jsbay_qjs_buffer_window(JSValueConst val, uint8_t **out_ptr, size_t *out_len)
{
    JSObject *p;
    uint16_t cid;

    *out_ptr = NULL;
    *out_len = 0;
    if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT)
        return JSBAY_QJS_BUF_NOT_BUFFER;
    p = JS_VALUE_GET_OBJ(val);
    cid = p->class_id;
    if (cid == JS_CLASS_ARRAY_BUFFER || cid == JS_CLASS_SHARED_ARRAY_BUFFER)
        return jsbay_qjs_read_ab(p, out_ptr, out_len);
    if (cid >= JS_CLASS_UINT8C_ARRAY && cid <= JS_CLASS_FLOAT64_ARRAY)
        return jsbay_qjs_read_ta(p, out_ptr, out_len, NULL, NULL);
    if (cid == JS_CLASS_DATAVIEW) {
        uint8_t *ab_ptr = NULL;
        size_t ab_len = 0, off = 0, len = 0;
        int st = jsbay_qjs_read_dv(p, &ab_ptr, &ab_len, &off, &len);
        if (st == JSBAY_QJS_BUF_LIVE) {
            *out_ptr = ab_ptr ? (ab_ptr + off) : NULL;
            *out_len = len;
        }
        return st;
    }
    return JSBAY_QJS_BUF_NOT_BUFFER;
}

int jsbay_qjs_ab_slice(JSValueConst val, uint8_t **out_ptr, size_t *out_len)
{
    JSObject *p;
    uint16_t cid;

    *out_ptr = NULL;
    *out_len = 0;
    if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT)
        return JSBAY_QJS_BUF_NOT_BUFFER;
    p = JS_VALUE_GET_OBJ(val);
    cid = p->class_id;
    if (cid == JS_CLASS_ARRAY_BUFFER || cid == JS_CLASS_SHARED_ARRAY_BUFFER)
        return jsbay_qjs_read_ab(p, out_ptr, out_len);
    return JSBAY_QJS_BUF_NOT_BUFFER;
}

int jsbay_qjs_ta_slice(JSValueConst val, uint8_t **out_ptr, size_t *out_len,
                       size_t *out_bpe, int *out_kind)
{
    JSObject *p;
    uint16_t cid;

    *out_ptr = NULL;
    *out_len = 0;
    *out_bpe = 0;
    *out_kind = -1;
    if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT)
        return JSBAY_QJS_BUF_NOT_BUFFER;
    p = JS_VALUE_GET_OBJ(val);
    cid = p->class_id;
    if (cid >= JS_CLASS_UINT8C_ARRAY && cid <= JS_CLASS_FLOAT64_ARRAY)
        return jsbay_qjs_read_ta(p, out_ptr, out_len, out_bpe, out_kind);
    return JSBAY_QJS_BUF_NOT_BUFFER;
}

int jsbay_qjs_dv_info(JSValueConst val, uint8_t **out_ab_ptr, size_t *out_ab_len,
                      size_t *out_off, size_t *out_len)
{
    JSObject *p;

    *out_ab_ptr = NULL;
    *out_ab_len = 0;
    *out_off = 0;
    *out_len = 0;
    if (JS_VALUE_GET_TAG(val) != JS_TAG_OBJECT)
        return JSBAY_QJS_BUF_NOT_BUFFER;
    p = JS_VALUE_GET_OBJ(val);
    if (p->class_id == JS_CLASS_DATAVIEW)
        return jsbay_qjs_read_dv(p, out_ab_ptr, out_ab_len, out_off, out_len);
    return JSBAY_QJS_BUF_NOT_BUFFER;
}

/* Batch-free inline local-frame slots in a single C call (avoids N cross-TU JS_FreeValue calls). */
void jsbay_qjs_free_inline_slots(JSContext *ctx, const JSValue *vals, uint8_t *flags, size_t start, size_t end)
{
    size_t i = end;
    while (i > start) {
        uint8_t f;
        i--;
        f = flags[i];
        flags[i] = 0;
        if ((f & 1) != 0) {
            JSValue v = vals[i];
            if (JS_VALUE_HAS_REF_COUNT(v))
                JS_FreeValue(ctx, v);
        }
    }
}

/* Capture all own property atoms on globalThis for fast warm-context global isolation. Returns 0 on success, -1 on OOM/error. */
int jsbay_qjs_snapshot_globals(JSContext *ctx, uint32_t **out_atoms, size_t *out_len)
{
    JSValue global = JS_GetGlobalObject(ctx);
    JSPropertyEnum *tab = NULL;
    uint32_t len = 0;
    uint32_t *atoms = NULL;
    uint32_t i;
    *out_atoms = NULL;
    *out_len = 0;
    if (JS_GetOwnPropertyNames(ctx, &tab, &len, global, JS_GPN_STRING_MASK | JS_GPN_SYMBOL_MASK) < 0) {
        JS_FreeValue(ctx, global);
        return -1;
    }
    JS_FreeValue(ctx, global);
    if (len > 0) {
        atoms = (uint32_t *)js_malloc(ctx, (size_t)len * sizeof(uint32_t));
        if (!atoms) {
            for (i = 0; i < len; i++)
                JS_FreeAtom(ctx, tab[i].atom);
            js_free(ctx, tab);
            return -1;
        }
        for (i = 0; i < len; i++)
            atoms[i] = (uint32_t)tab[i].atom;
    }
    js_free(ctx, tab);
    *out_atoms = atoms;
    *out_len = (size_t)len;
    return 0;
}

void jsbay_qjs_free_global_snapshot(JSContext *ctx, uint32_t *atoms, size_t len)
{
    size_t i;
    if (!atoms)
        return;
    if (ctx) {
        for (i = 0; i < len; i++)
            JS_FreeAtom(ctx, (JSAtom)atoms[i]);
        js_free(ctx, atoms);
    }
}

/* Delete any own properties on globalThis not present in snap_atoms without allocating heap memory.
 *
 * Returns 0 on success, or -2 if any non-configurable global could not be deleted. */
int jsbay_qjs_reset_globals(JSContext *ctx, const uint32_t *snap_atoms, size_t snap_len)
{
    JSObject *p;
    JSShape *sh;
    JSShapeProperty *props;
    int i;
    int undeletable = 0;

    if (!ctx || JS_VALUE_GET_TAG(ctx->global_obj) != JS_TAG_OBJECT)
        return 0;

    p = JS_VALUE_GET_OBJ(ctx->global_obj);
    sh = p->shape;
    if (!sh)
        return 0;
    if (sh->is_hashed) {
        /* global_obj is created with an unhashed shape; unlink only if uniquely owned. */
#ifdef JS_EXTERN
        if (JS_REF_COUNT(sh) == 1) {
            js_shape_hash_unlink(ctx->rt, sh);
            sh->is_hashed = false;
        }
#else
        if (js_rc(sh)->ref_count == 1) {
            js_shape_hash_unlink(ctx->rt, sh);
            sh->is_hashed = FALSE;
        }
#endif
    }
#ifdef JS_EXTERN
    if (sh->is_hashed || JS_REF_COUNT(sh) != 1)
        return -1;
#else
    if (sh->is_hashed || js_rc(sh)->ref_count != 1)
        return -1;
#endif

    props = get_shape_prop(sh);
    for (i = 0; i < sh->prop_count; i++) {
        JSShapeProperty *pr = &props[i];
        JSAtom atom = pr->atom;
        int keep = 0;
        if (atom == JS_ATOM_NULL)
            continue;
        if (JS_AtomGetKind(ctx, atom) == JS_ATOM_KIND_PRIVATE)
            continue;
        if ((size_t)i < snap_len && snap_atoms[i] == (uint32_t)atom) {
            keep = 1;
        } else {
            size_t j;
            for (j = 0; j < snap_len; j++) {
                if (snap_atoms[j] == (uint32_t)atom) {
                    keep = 1;
                    break;
                }
            }
        }
        if (keep)
            continue;
        if (!(pr->flags & JS_PROP_CONFIGURABLE)) {
            undeletable = 1;
            continue;
        }

        /* Unlink this property from the shape hash chain in place without allocating. */
        {
#ifdef JS_EXTERN
            intptr_t h1 = (intptr_t)hash_atom(atom, sh->prop_hash_mask);
            intptr_t h = prop_hash_end(sh)[-h1 - 1];
#else
            intptr_t h1 = (intptr_t)(atom & sh->prop_hash_mask);
            intptr_t h = sh->hash_table[h1];
#endif
            JSShapeProperty *lpr = NULL;
            while (h != 0) {
                JSShapeProperty *cur = &props[h - 1];
                if (cur == pr) {
                    if (lpr) {
                        lpr->hash_next = cur->hash_next;
                    } else {
#ifdef JS_EXTERN
                        prop_hash_end(sh)[-h1 - 1] = cur->hash_next;
#else
                        sh->hash_table[h1] = cur->hash_next;
#endif
                    }
                    break;
                }
                lpr = cur;
                h = cur->hash_next;
            }
        }

        sh->deleted_prop_count++;
        {
            JSProperty *pr1 = &p->prop[i];
#ifndef JS_EXTERN
            if (unlikely(p->class_id == JS_CLASS_GLOBAL_OBJECT) &&
                (pr->flags & JS_PROP_TMASK) == JS_PROP_VARREF) {
                JSVarRef *var_ref = pr1->u.var_ref;
                if (js_rc(var_ref)->ref_count > 1) {
                    JSObject *uobj = JS_VALUE_GET_OBJ(p->u.global_object.uninitialized_vars);
                    if (uobj && uobj->shape && !uobj->shape->is_hashed &&
                        uobj->shape->prop_count < uobj->shape->prop_size) {
                        JSProperty *upr = add_property(ctx, uobj, atom, JS_PROP_C_W_E | JS_PROP_VARREF);
                        if (upr) {
                            upr->u.var_ref = var_ref;
                            js_rc(var_ref)->ref_count++;
                        }
                    }
                    JS_FreeValue(ctx, var_ref->value);
                    var_ref->is_lexical = FALSE;
                    var_ref->is_const = FALSE;
                    var_ref->value = JS_UNINITIALIZED;
                }
            }
#endif
            free_property(ctx->rt, pr1, pr->flags);
            JS_FreeAtom(ctx, pr->atom);
            pr->flags = 0;
            pr->atom = JS_ATOM_NULL;
            pr1->u.value = JS_UNDEFINED;
        }
    }

    /* Drop deleted entries in place so repeated resets cannot grow the global shape or property array. This keeps the existing hash table and allocates nothing. */
    if (sh->deleted_prop_count > 0) {
        int j = 0;
        int old_count = sh->prop_count;
        props = get_shape_prop(sh);
        for (i = 0; i < old_count; i++) {
            if (props[i].atom == JS_ATOM_NULL)
                continue;
            if (j != i) {
                props[j] = props[i];
                p->prop[j] = p->prop[i];
            }
            j++;
        }
        for (i = j; i < old_count; i++) {
            props[i].atom = JS_ATOM_NULL;
            props[i].flags = 0;
            props[i].hash_next = 0;
            p->prop[i].u.value = JS_UNDEFINED;
        }
#ifdef JS_EXTERN
        memset(prop_hash_end(sh) - (sh->prop_hash_mask + 1), 0,
               sizeof(uint32_t) * (size_t)(sh->prop_hash_mask + 1));
#else
        memset(sh->hash_table, 0, sizeof(sh->hash_table[0]) * (size_t)(sh->prop_hash_mask + 1));
#endif
        for (i = 0; i < j; i++) {
            intptr_t h;
#ifdef JS_EXTERN
            h = (intptr_t)hash_atom(props[i].atom, sh->prop_hash_mask);
            props[i].hash_next = prop_hash_end(sh)[-h - 1];
            prop_hash_end(sh)[-h - 1] = (uint32_t)(i + 1);
#else
            h = (intptr_t)((uintptr_t)props[i].atom & sh->prop_hash_mask);
            props[i].hash_next = sh->hash_table[h];
            sh->hash_table[h] = (uint32_t)(i + 1);
#endif
        }
        sh->prop_count = j;
        sh->deleted_prop_count = 0;
    }

    return undeletable ? -2 : 0;
}
