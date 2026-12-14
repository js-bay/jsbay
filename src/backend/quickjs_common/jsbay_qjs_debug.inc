/* Debugger inspection helpers shared across QuickJS and QuickJS-NG. Included at the end of quickjs.c so bytecode, pc2line, and stack-frame internals remain directly accessible without inflating per-engine patches. */
#if JSBAY_INSPECTOR
#ifdef JS_EVAL_OPTIONS_VERSION
#define JSBAY_QJS_NG 1
#define JSBAY_BC_FILENAME(b) ((b)->filename)
#define JSBAY_BC_SCRIPT_TAG(b) ((b)->debugger_script_tag)
#define JSBAY_BC_IS_STRICT(b) ((b)->is_strict_mode)
#define JSBAY_RT_SCRIPT_TAG_HANDLER(rt) ((rt)->script_tag_handler)
#define JSBAY_RT_SCRIPT_TAG_OPAQUE(rt) ((rt)->script_tag_opaque)
#else
#define JSBAY_QJS_NG 0
#define JSBAY_BC_FILENAME(b) ((b)->debug.filename)
#define JSBAY_BC_SCRIPT_TAG(b) ((b)->jsbay_script_tag)
#define JSBAY_BC_IS_STRICT(b) (((b)->js_mode & JS_MODE_STRICT) != 0)
#define JSBAY_RT_SCRIPT_TAG_HANDLER(rt) ((rt)->jsbay_script_tag_handler)
#define JSBAY_RT_SCRIPT_TAG_OPAQUE(rt) ((rt)->jsbay_script_tag_opaque)
#endif

#define JSBAY_BREAK_LOCATION_MAX 8192
#define JSBAY_SCRIPT_TAG_MAX_DEPTH 256

void JS_SetLocationHandler(JSRuntime *rt, JSLocationHandler *cb, void *opaque)
{
    rt->location_handler = cb;
#if JSBAY_QJS_NG
#if DIRECT_DISPATCH
    if (rt->location_dispatch_cold)
        memcpy(rt->location_dispatch, cb ? rt->location_dispatch_hot : rt->location_dispatch_cold, sizeof(rt->location_dispatch));
#else
    rt->location_opcode_offset = cb ? 256 : 0;
#endif
#endif
    rt->location_opaque = opaque;
    rt->location_last_line = -1;
    rt->location_last_column = -1;
    rt->location_last_func = NULL;
    rt->location_last_token = 0;
    rt->location_last_depth = -1;
}

#if JSBAY_QJS_NG && JSBAY_DISPATCH_PROBE
uint64_t JS_GetLocationDispatchProbe(JSRuntime *rt)
{
    return rt->location_dispatch_probe;
}
#endif

void JS_SetScriptTagHandler(JSRuntime *rt, JSScriptTagHandler *cb, void *opaque)
{
    JSBAY_RT_SCRIPT_TAG_HANDLER(rt) = cb;
    JSBAY_RT_SCRIPT_TAG_OPAQUE(rt) = opaque;
}

void JS_SetBreakLocationHandler(JSRuntime *rt, JSBreakLocationHandler *cb, void *opaque)
{
    rt->break_location_handler = cb;
    rt->break_location_opaque = opaque;
}

void JS_RequestLocationCallback(JSRuntime *rt)
{
    __atomic_store_n(&rt->location_force_notify, 1, __ATOMIC_SEQ_CST);
}

void JS_SetDebuggerHandler(JSRuntime *rt, JSDebuggerHandler *cb, void *opaque)
{
    rt->debugger_handler = cb;
    rt->debugger_opaque = opaque;
}

void JS_SetExceptionHandler(JSRuntime *rt, JSExceptionHandler *cb, void *opaque)
{
    rt->exception_handler = cb;
    rt->exception_opaque = opaque;
}

void jsbay_qjs_set_location_work_predicate(JSRuntime *rt, jsbay_qjs_debugger_location_predicate_t *predicate)
{
    rt->location_work_predicate = predicate;
}

void jsbay_qjs_set_exception_work_predicate(JSRuntime *rt, jsbay_qjs_debugger_work_predicate_t *predicate)
{
    rt->exception_work_predicate = predicate;
}

void JS_SetJobHook(JSRuntime *rt, JSJobHook *hook)
{
    rt->jsbay_qjs_job_hook = hook;
}

void JS_InvalidatePendingJobHooks(JSRuntime *rt)
{
    struct list_head *el;
    list_for_each(el, &rt->job_list) list_entry(el, JSJobEntry, link)->kind = NULL;
}

#if !JSBAY_QJS_NG
void JS_SetNextJobKind(JSContext *ctx, const char *kind)
{
    ctx->rt->jsbay_qjs_next_job_kind = kind;
}
#endif

void jsbay_qjs_set_capture_compiled_source_url(JSContext *ctx, int enabled)
{
    if (ctx && ctx->rt)
        ctx->rt->jsbay_capture_compiled_source_url = enabled ? 1 : 0;
}

char *jsbay_qjs_take_compiled_source_url(JSContext *ctx)
{
    char *url;
    if (!ctx)
        return NULL;
    url = ctx->rt->jsbay_compiled_source_url;
    ctx->rt->jsbay_compiled_source_url = NULL;
    return url;
}

static JSFunctionBytecode *jsbay_script_tag_child(JSValue value)
{
    if (JS_VALUE_GET_TAG(value) == JS_TAG_FUNCTION_BYTECODE)
        return JS_VALUE_GET_PTR(value);
    if (JS_VALUE_GET_TAG(value) == JS_TAG_OBJECT &&
        js_class_has_bytecode(JS_VALUE_GET_OBJ(value)->class_id))
        return JS_VALUE_GET_OBJ(value)->u.func.function_bytecode;
    return NULL;
}

static int jsbay_script_tag_tree_valid(JSFunctionBytecode *b,
                                       JSFunctionBytecode **ancestors, int depth)
{
    int i;
    if (depth >= JSBAY_SCRIPT_TAG_MAX_DEPTH)
        return -1;
    for (i = 0; i < depth; i++) {
        if (ancestors[i] == b)
            return -1;
    }
    ancestors[depth] = b;
    for (i = 0; i < b->cpool_count; i++) {
        JSFunctionBytecode *child = jsbay_script_tag_child(b->cpool[i]);
        if (child && jsbay_script_tag_tree_valid(child, ancestors, depth + 1))
            return -1;
    }
    return 0;
}

static void jsbay_set_script_tag(JSContext *ctx, JSFunctionBytecode *b, uint64_t tag, JSAtom filename,
                                 JSFunctionBytecode **ancestors, int depth)
{
    int i;
    ancestors[depth] = b;
    JSBAY_BC_SCRIPT_TAG(b) = tag;
#if JSBAY_QJS_NG
    JS_FreeAtom(ctx, b->filename);
    b->filename = JS_DupAtom(ctx, filename);
#else
    if (b->has_debug) {
        JS_FreeAtom(ctx, b->debug.filename);
        b->debug.filename = JS_DupAtom(ctx, filename);
    }
#endif
    for (i = 0; i < b->cpool_count; i++) {
        JSFunctionBytecode *child = jsbay_script_tag_child(b->cpool[i]);
        if (child)
            jsbay_set_script_tag(ctx, child, tag, filename, ancestors, depth + 1);
    }
}

typedef struct {
    const uint8_t *p;
    const uint8_t *p_end;
    int pc;
    int line;
    int column;
    int next_pc;
    int next_line;
    int next_column;
    int has_next;
} JSBayBreakLocationCursor;

static int jsbay_checked_i32_add(int a, int b, int *out)
{
    int64_t sum = (int64_t)a + (int64_t)b;
    if (sum < INT32_MIN || sum > INT32_MAX)
        return -1;
    *out = (int)sum;
    return 0;
}

static int jsbay_break_location_cursor_next(JSBayBreakLocationCursor *cursor)
{
    uint32_t val;
    int ret, v, next_val;
    unsigned int op;

    if (cursor->p >= cursor->p_end) {
        cursor->has_next = 0;
        return 0;
    }
    op = *cursor->p++;
    if (op == 0) {
        ret = get_leb128(&val, cursor->p, cursor->p_end);
        if (ret < 0 || val > (uint32_t)(INT32_MAX - cursor->pc))
            return -1;
        cursor->p += ret;
        cursor->next_pc = cursor->pc + (int)val;
        ret = get_sleb128(&v, cursor->p, cursor->p_end);
        if (ret < 0 || jsbay_checked_i32_add(cursor->line, v, &next_val) < 0)
            return -1;
        cursor->p += ret;
        cursor->next_line = next_val;
    } else {
        op -= PC2LINE_OP_FIRST;
        if (op / PC2LINE_RANGE > (unsigned int)(INT32_MAX - cursor->pc))
            return -1;
        cursor->next_pc = cursor->pc + (int)(op / PC2LINE_RANGE);
        if (jsbay_checked_i32_add(cursor->line, (int)(op % PC2LINE_RANGE) + PC2LINE_BASE, &next_val) < 0)
            return -1;
        cursor->next_line = next_val;
    }
    ret = get_sleb128(&v, cursor->p, cursor->p_end);
    if (ret < 0 || jsbay_checked_i32_add(cursor->column, v, &next_val) < 0)
        return -1;
    cursor->p += ret;
    cursor->next_column = next_val;
    cursor->has_next = 1;
    return 0;
}

static int jsbay_break_location_cursor_init(JSBayBreakLocationCursor *cursor, JSFunctionBytecode *bytecode)
{
#if JSBAY_QJS_NG
    cursor->p = bytecode->pc2line_buf;
    cursor->p_end = cursor->p ? (cursor->p + bytecode->pc2line_len) : NULL;
    cursor->line = bytecode->line_num;
    cursor->column = bytecode->col_num;
    cursor->pc = 0;
    cursor->has_next = 0;
    if (!cursor->p)
        return 0;
#else
    uint32_t val;
    int ret;
    if (!bytecode->has_debug || !bytecode->debug.pc2line_buf)
        return -1;
    cursor->p = bytecode->debug.pc2line_buf;
    cursor->p_end = cursor->p + bytecode->debug.pc2line_len;
    ret = get_leb128(&val, cursor->p, cursor->p_end);
    if (ret < 0 || val >= (uint32_t)INT32_MAX)
        return -1;
    cursor->p += ret;
    cursor->line = (int)val + 1;
    ret = get_leb128(&val, cursor->p, cursor->p_end);
    if (ret < 0 || val >= (uint32_t)INT32_MAX)
        return -1;
    cursor->p += ret;
    cursor->column = (int)val + 1;
#endif
    cursor->pc = 0;
    cursor->has_next = 0;
    return jsbay_break_location_cursor_next(cursor);
}

static int jsbay_break_location_cursor_line(JSBayBreakLocationCursor *cursor, int pc, int *column)
{
    while (cursor->has_next && pc >= cursor->next_pc) {
        cursor->pc = cursor->next_pc;
        cursor->line = cursor->next_line;
        cursor->column = cursor->next_column;
        if (jsbay_break_location_cursor_next(cursor) < 0)
            return 0;
    }
    *column = cursor->column;
    return cursor->line;
}

static int jsbay_opcode_size(uint8_t opcode)
{
    if (opcode == 0 || opcode >= OP_COUNT)
        return 0;
    return short_opcode_info(opcode).size;
}

static void jsbay_collect_break_locations_one(JSContext *ctx, JSFunctionBytecode *bytecode,
                                            const char *filename, uint64_t script_tag,
                                            JSFunctionBytecode **ancestors, int depth,
                                            int *count, int *truncated)
{
    JSRuntime *rt = ctx->rt;
    JSBayBreakLocationCursor cursor;
    int last_line = -1, last_column = -1;
    int pc, index;
    if (!rt->break_location_handler || *truncated)
        return;
    if (depth >= JSBAY_SCRIPT_TAG_MAX_DEPTH) {
        *truncated = 1;
        return;
    }
    for (index = 0; index < depth; index++) {
        if (ancestors[index] == bytecode)
            return;
    }
    ancestors[depth] = bytecode;
    if (jsbay_break_location_cursor_init(&cursor, bytecode) >= 0) {
        for (pc = 0; pc < bytecode->byte_code_len;) {
            int column;
            int opcode_size = jsbay_opcode_size(bytecode->byte_code_buf[pc]);
            int line;
            if (opcode_size <= 0 || opcode_size > bytecode->byte_code_len - pc) {
                *truncated = 1;
                break;
            }
            line = jsbay_break_location_cursor_line(&cursor, pc, &column);
            if (line > 0 && (line != last_line || column != last_column)) {
                if (*count >= JSBAY_BREAK_LOCATION_MAX) {
                    *truncated = 1;
                    return;
                }
                last_line = line;
                last_column = column;
                rt->break_location_handler(ctx, filename, line, column, script_tag, 0, 0, rt->break_location_opaque);
                (*count)++;
            }
            pc += opcode_size;
        }
    }
    for (index = 0; index < bytecode->cpool_count; index++) {
        JSFunctionBytecode *child = jsbay_script_tag_child(bytecode->cpool[index]);
        if (child)
            jsbay_collect_break_locations_one(ctx, child, filename, script_tag, ancestors, depth + 1, count, truncated);
        if (*truncated)
            return;
    }
}

static void jsbay_collect_break_locations(JSContext *ctx, JSFunctionBytecode *bytecode, const char *filename, uint64_t script_tag)
{
    JSFunctionBytecode *ancestors[JSBAY_SCRIPT_TAG_MAX_DEPTH];
    JSRuntime *rt = ctx->rt;
    int count = 0, truncated = 0;
    if (!rt->break_location_handler)
        return;
    jsbay_collect_break_locations_one(ctx, bytecode, filename, script_tag, ancestors, 0, &count, &truncated);
    rt->break_location_handler(ctx, NULL, 0, 0, script_tag, 1, truncated, rt->break_location_opaque);
}

#if JSBAY_QJS_NG
static void js_collect_break_locations(JSContext *ctx, JSFunctionBytecode *b)
{
    const char *filename = NULL;
    if (!ctx->rt->break_location_handler || !b)
        return;
    if (b->filename != JS_ATOM_NULL)
        filename = JS_AtomToCString(ctx, b->filename);
    jsbay_collect_break_locations(ctx, b, filename ? filename : "", b->debugger_script_tag);
    if (filename)
        JS_FreeCString(ctx, filename);
}
#endif

uint64_t JS_RebindScriptTag(JSContext *ctx, JSValueConst value,
                            const char *filename, const char *source, size_t source_len)
{
    JSFunctionBytecode *b;
    JSFunctionBytecode *ancestors[JSBAY_SCRIPT_TAG_MAX_DEPTH];
    uint64_t tag;
    JSAtom filename_atom;
    if (!ctx || !JSBAY_RT_SCRIPT_TAG_HANDLER(ctx->rt) || !filename || !source)
        return 0;
    if (JS_VALUE_GET_TAG(value) != JS_TAG_FUNCTION_BYTECODE)
        return 0;
    b = JS_VALUE_GET_PTR(value);
    if (jsbay_script_tag_tree_valid(b, ancestors, 0))
        return 0;
    filename_atom = JS_NewAtom(ctx, filename);
    if (filename_atom == JS_ATOM_NULL)
        return 0;
    tag = JSBAY_RT_SCRIPT_TAG_HANDLER(ctx->rt)(ctx, filename, source, source_len,
                                               JSBAY_RT_SCRIPT_TAG_OPAQUE(ctx->rt));
    if (tag) {
        jsbay_set_script_tag(ctx, b, tag, filename_atom, ancestors, 0);
#if !JSBAY_QJS_NG
        jsbay_collect_break_locations(ctx, b, filename, tag);
#endif
    }
    JS_FreeAtom(ctx, filename_atom);
    return tag;
}

static void jsbay_qjs_copy_debug_string(char *dst, size_t dst_len, const char *src)
{
    size_t n;
    if (!src)
        src = "";
    n = strlen(src);
    if (n >= dst_len)
        n = dst_len - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

int JS_CopyDebugStack(JSContext *ctx, JSDebugFrameInfo *out, int max, int *out_total_depth)
{
    JSStackFrame *sf;
    int count = 0;
    int total_depth = 0;

    if (!ctx) {
        if (out_total_depth)
            *out_total_depth = 0;
        return 0;
    }
    for (sf = ctx->rt->current_stack_frame; sf; sf = sf->prev_frame) {
        total_depth++;
        if (out && count < max) {
            JSDebugFrameInfo *frame = &out[count];
            JSFunctionBytecode *b = JS_GetFunctionBytecode(sf->cur_func);
            memset(frame, 0, sizeof(*frame));
            frame->frame_token = sf->jsbay_debug_token;
            jsbay_qjs_copy_debug_string(frame->name, sizeof(frame->name), "<anonymous>");
            if (b) {
                char buf[512];
                if (b->func_name != JS_ATOM_NULL) {
                    const char *fname = JS_AtomGetStr(ctx, buf, (int)sizeof(buf), b->func_name);
                    if (fname && fname[0])
                        jsbay_qjs_copy_debug_string(frame->name, sizeof(frame->name), fname);
                }
                if (JSBAY_BC_FILENAME(b) != JS_ATOM_NULL) {
                    jsbay_qjs_copy_debug_string(frame->filename, sizeof(frame->filename),
                                                JS_AtomGetStr(ctx, buf, (int)sizeof(buf), JSBAY_BC_FILENAME(b)));
                }
                frame->script_tag = JSBAY_BC_SCRIPT_TAG(b);
#if JSBAY_QJS_NG
                if (sf->cur_pc && b->byte_code_buf && sf->cur_pc >= b->byte_code_buf) {
                    uint32_t off = (uint32_t)(sf->cur_pc - b->byte_code_buf);
                    frame->line = find_line_num(ctx, b, off, &frame->column);
                    if (frame->line < 0) {
                        frame->line = 0;
                        frame->column = 0;
                    }
                }
#else
                if (sf->cur_pc && b->byte_code_buf && sf->cur_pc > b->byte_code_buf) {
                    uint32_t off = (uint32_t)(sf->cur_pc - b->byte_code_buf - 1);
                    frame->line = find_line_num(ctx, b, off, &frame->column);
                    if (frame->line < 0) {
                        frame->line = 0;
                        frame->column = 0;
                    }
                }
#endif
            }
            count++;
        }
    }
    if (out_total_depth)
        *out_total_depth = total_depth;
    return count;
}

static JSStackFrame *js_debug_frame(JSContext *ctx, int index)
{
    JSStackFrame *frame;
    if (index < 0)
        return NULL;
    frame = ctx->rt->current_stack_frame;
    while (frame && index-- > 0)
        frame = frame->prev_frame;
    return frame;
}

static JSValue js_debug_local_variables(JSContext *ctx, JSStackFrame *frame)
{
    JSFunctionBytecode *bytecode;
    JSObject *function;
    JSValue result = JS_NewObjectProto(ctx, JS_NULL);
    int index, has_this = 0, this_tdz = 0;
    if (JS_IsException(result) || !frame)
        return result;
    bytecode = JS_GetFunctionBytecode(frame->cur_func);
    if (!bytecode)
        return result;
    for (index = 0; index < bytecode->arg_count + bytecode->var_count; index++) {
        JSValue value = index < bytecode->arg_count ? frame->arg_buf[index] : frame->var_buf[index - bytecode->arg_count];
        if (bytecode->vardefs[index].var_name == JS_ATOM_this && JS_IsUninitialized(value)) {
            this_tdz = 1;
        } else if (!JS_IsUninitialized(value)) {
            if (bytecode->vardefs[index].var_name == JS_ATOM_this)
                has_this = 1;
            if (JS_DefinePropertyValue(ctx, result, bytecode->vardefs[index].var_name, JS_DupValue(ctx, value), JS_PROP_C_W_E) < 0) {
                JS_FreeValue(ctx, result);
                return JS_EXCEPTION;
            }
        }
    }
    function = JS_VALUE_GET_TAG(frame->cur_func) == JS_TAG_OBJECT ? JS_VALUE_GET_OBJ(frame->cur_func) : NULL;
    if (!has_this && function && function->u.func.var_refs) {
        for (index = 0; index < bytecode->closure_var_count; index++) {
            JSVarRef *ref = function->u.func.var_refs[index];
            if (bytecode->closure_var[index].var_name == JS_ATOM_this && ref && ref->pvalue) {
                if (JS_IsUninitialized(*ref->pvalue)) {
                    this_tdz = 1;
                    break;
                }
                if (JS_DefinePropertyValue(ctx, result, JS_ATOM_this, JS_DupValue(ctx, *ref->pvalue), JS_PROP_C_W_E) < 0) {
                    JS_FreeValue(ctx, result);
                    return JS_EXCEPTION;
                }
                has_this = 1;
                break;
            }
        }
    }
    if (!has_this && !this_tdz && frame->jsbay_debug_this_valid) {
        JSValue value;
        uint32_t tag = JS_VALUE_GET_TAG(frame->jsbay_debug_this);
        if (!JSBAY_BC_IS_STRICT(bytecode)) {
            if (likely(tag == JS_TAG_OBJECT)) {
                value = JS_DupValue(ctx, frame->jsbay_debug_this);
            } else if (tag == JS_TAG_NULL || tag == JS_TAG_UNDEFINED) {
                value = JS_DupValue(ctx, ctx->global_obj);
            } else {
                value = JS_ToObject(ctx, frame->jsbay_debug_this);
            }
        } else {
            value = JS_DupValue(ctx, frame->jsbay_debug_this);
        }
        if (JS_IsException(value) || JS_DefinePropertyValue(ctx, result, JS_ATOM_this, value, JS_PROP_C_W_E) < 0) {
            JS_FreeValue(ctx, result);
            return JS_EXCEPTION;
        }
    }
    if (this_tdz && JS_DefinePropertyValue(ctx, result, JS_ATOM_this, JS_UNINITIALIZED, JS_PROP_C_W_E) < 0) {
        JS_FreeValue(ctx, result);
        return JS_EXCEPTION;
    }
    return result;
}

static JSValue js_debug_closure_variables(JSContext *ctx, JSStackFrame *frame)
{
    JSFunctionBytecode *bytecode;
    JSObject *function;
    JSValue result = JS_NewObjectProto(ctx, JS_NULL);
    int index;
    if (JS_IsException(result) || !frame || JS_VALUE_GET_TAG(frame->cur_func) != JS_TAG_OBJECT)
        return result;
    function = JS_VALUE_GET_OBJ(frame->cur_func);
    bytecode = JS_GetFunctionBytecode(frame->cur_func);
    if (!bytecode || !function->u.func.var_refs)
        return result;
    for (index = 0; index < bytecode->closure_var_count; index++) {
        JSVarRef *ref = function->u.func.var_refs[index];
        if (ref && ref->pvalue && !JS_IsUninitialized(*ref->pvalue) &&
            JS_DefinePropertyValue(ctx, result, bytecode->closure_var[index].var_name, JS_DupValue(ctx, *ref->pvalue), JS_PROP_C_W_E) < 0) {
            JS_FreeValue(ctx, result);
            return JS_EXCEPTION;
        }
    }
    return result;
}

JSValue JS_CopyDebugScope(JSContext *ctx, int frame_index, int scope)
{
    JSStackFrame *frame = js_debug_frame(ctx, frame_index);
    if (scope == 2)
        return JS_GetGlobalObject(ctx);
    if (!frame)
        return JS_NewObjectProto(ctx, JS_NULL);
    if (scope == 1)
        return js_debug_closure_variables(ctx, frame);
    return js_debug_local_variables(ctx, frame);
}

static void jsbay_mark_debug_eval_helper(JSValue value)
{
    JSFunctionBytecode *bytecode = jsbay_script_tag_child(value);
    int index;
    if (!bytecode || bytecode->jsbay_debug_eval_helper)
        return;
    bytecode->jsbay_debug_eval_helper = 1;
    for (index = 0; index < bytecode->cpool_count; index++)
        jsbay_mark_debug_eval_helper(bytecode->cpool[index]);
}

void JS_MarkDebugEvalHelper(JSValueConst val)
{
    jsbay_mark_debug_eval_helper(val);
}

int JS_GetDebugFrameStrict(JSContext *ctx, int frame_index)
{
    JSStackFrame *sf = js_debug_frame(ctx, frame_index);
    JSFunctionBytecode *bytecode;
    if (!sf)
        return -1;
    bytecode = JS_GetFunctionBytecode(sf->cur_func);
    return (bytecode && JSBAY_BC_IS_STRICT(bytecode)) ? 1 : 0;
}

#undef JSBAY_BREAK_LOCATION_MAX
#undef JSBAY_SCRIPT_TAG_MAX_DEPTH
#undef JSBAY_QJS_NG
#undef JSBAY_BC_FILENAME
#undef JSBAY_BC_SCRIPT_TAG
#undef JSBAY_BC_IS_STRICT
#undef JSBAY_RT_SCRIPT_TAG_HANDLER
#undef JSBAY_RT_SCRIPT_TAG_OPAQUE
#endif
