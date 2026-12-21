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

/* Allocate a pure 7-bit ASCII JSString directly once the caller already validated ASCII. */
JSValue jsbay_qjs_new_ascii_string(JSContext *ctx, const char *ptr, size_t len)
{
    if (len == 0 || len > JS_STRING_LEN_MAX)
        return JS_NewStringLen(ctx, ptr, len);
    return js_new_string8_len(ctx, ptr, (int)len);
}

/* Copy a contiguous 7-bit ASCII JSString directly without allocating a temporary JSString or JS_ToCStringLen buffer. Returns 0 on copy, 2 when buffer is too small (with *out_len set), or -1 to delegate non-ASCII, wide, or non-string values. */
int jsbay_qjs_copy_utf8_into(JSValueConst val, uint8_t *dst, size_t cap, size_t *out_len)
{
    JSString *s;
    const uint8_t *src;
    size_t len, i = 0;
    uint64_t high_mask = 0x8080808080808080ULL;
    uint64_t word;

    if (JS_VALUE_GET_TAG(val) != JS_TAG_STRING)
        return -1;
    s = (JSString *)JS_VALUE_GET_PTR(val);
    if (!s || s->is_wide_char)
        return -1;
#ifdef JS_EXTERN
    src = str8(s);
#else
    src = s->u.str8;
#endif
    len = (size_t)s->len;
    while (i + 8 <= len) {
        memcpy(&word, src + i, 8);
        if ((word & high_mask) != 0)
            return -1;
        i += 8;
    }
    while (i < len) {
        if ((src[i] & 0x80U) != 0)
            return -1;
        i++;
    }
    *out_len = len;
    if (!dst || cap < len)
        return 2;
    if (len > 0)
        memcpy(dst, src, len);
    return 0;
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
