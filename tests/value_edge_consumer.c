#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <stdio.h>

#include "jsbay.h"

static jsbay_utf8_t utf8(const char *text, size_t length) {
    jsbay_utf8_t value = { (const uint8_t *)text, length };
    return value;
}

#define JSBAY_TEXT(text) utf8((text), sizeof(text) - 1)
#define FAIL() do { fprintf(stderr, "Value contract failed at line %d\n", __LINE__); return JSBAY_INVALID_ARGUMENT; } while (0)
#define MAIN_FAIL() do { fprintf(stderr, "Value contract failed at line %d\n", __LINE__); goto done; } while (0)

static int number_is(jsbay_scope_t scope, jsbay_local_t value, double expected) {
    double actual = 0;
    return jsbay_local_to_number(scope, value, &actual) == JSBAY_OK && actual == expected;
}

static int strict_this(jsbay_scope_t scope, int mode) {
    jsbay_local_t fn = 0, receiver = 0, result = 0, exception = 0;
    bool matches = false;
    jsbay_utf8_t source = mode == 0 ? JSBAY_TEXT("(function(){'use strict';return this===undefined})")
        : mode == 1 ? JSBAY_TEXT("(function(){'use strict';return this===null})")
        : JSBAY_TEXT("(function(){'use strict';return this===5})");
    if (jsbay_local_evaluate(scope, source, JSBAY_TEXT("strict-this.js"), NULL, &fn, &exception) != JSBAY_OK) return 1;
    if (mode == 0 &&
        jsbay_local_evaluate(scope, JSBAY_TEXT("Function.prototype.apply=function(){throw 99}"),
                             JSBAY_TEXT("mutate-apply.js"), NULL, &result, &exception) != JSBAY_OK) return 1;
    receiver = mode == 0 ? JSBAY_LOCAL_UNDEFINED : mode == 1 ? JSBAY_LOCAL_NULL : JSBAY_LOCAL_I32(5);
    if (jsbay_local_call(scope, fn, receiver, NULL, 0, &result, &exception) != JSBAY_OK) return 1;
    if (jsbay_local_to_bool(scope, result, &matches) != JSBAY_OK || !matches) return 1;
    return 0;
}

static jsbay_status_t release_target(
    jsbay_scope_t scope, void *user_data, jsbay_local_t this_value,
    size_t argc, const jsbay_local_t *args, jsbay_local_t *out_value,
    jsbay_local_t *out_exception) {
    (void)scope; (void)this_value; (void)argc; (void)args;
    jsbay_value_t *target = (jsbay_value_t *)user_data;
    *out_exception = 0;
    if (*target != 0 && jsbay_value_release(*target) == JSBAY_OK) {
        *target = 0;
        *out_value = JSBAY_LOCAL_UNDEFINED;
        return JSBAY_OK;
    }
    return JSBAY_INVALID_ARGUMENT;
}

static jsbay_status_t return_undefined(
    jsbay_scope_t scope, void *user_data, jsbay_local_t this_value,
    size_t argc, const jsbay_local_t *args, jsbay_local_t *out_value,
    jsbay_local_t *out_exception) {
    (void)scope; (void)user_data; (void)this_value; (void)argc; (void)args;
    *out_exception = 0;
    *out_value = JSBAY_LOCAL_UNDEFINED;
    return JSBAY_OK;
}

static jsbay_status_t throw_undefined(
    jsbay_scope_t scope, void *user_data, jsbay_local_t this_value,
    size_t argc, const jsbay_local_t *args, jsbay_local_t *out_value,
    jsbay_local_t *out_exception) {
    (void)scope; (void)user_data; (void)this_value; (void)argc; (void)args;
    *out_value = 0;
    *out_exception = JSBAY_LOCAL_UNDEFINED;
    return JSBAY_EXCEPTION;
}

static jsbay_status_t destroy_new_status = JSBAY_INVALID_ARGUMENT;
static jsbay_status_t bind_stub(jsbay_scope_t s, void *u, jsbay_local_t t, size_t n, const jsbay_local_t *a, jsbay_local_t *v, jsbay_local_t *e) {
    (void)s; (void)u; (void)t; (void)n; (void)a; *e = 0; *v = JSBAY_LOCAL_UNDEFINED; return JSBAY_OK;
}
static int failed_bind_finalized = 0;
static void bind_finalize(void *u) { (void)u; failed_bind_finalized++; }

static jsbay_status_t destroy_in_callback(
    jsbay_scope_t scope, void *user_data, jsbay_local_t this_value,
    size_t argc, const jsbay_local_t *args, jsbay_local_t *out_value,
    jsbay_local_t *out_exception) {
    jsbay_engine_t instance_id = *(const jsbay_engine_t *)user_data;
    (void)this_value; (void)argc; (void)args;
    *out_value = 0;
    *out_exception = 0;
    jsbay_engine_destroy(instance_id);
    jsbay_local_t after_destroy = 77;
    destroy_new_status = jsbay_local_new_object(scope, &after_destroy);
    if (after_destroy != 0) destroy_new_status = JSBAY_INVALID_ARGUMENT;
    return JSBAY_INVALID_ARGUMENT;
}

static jsbay_status_t run_edge_turn(jsbay_scope_t scope, void *user_data) {
    jsbay_engine_t id = *(const jsbay_engine_t *)user_data;
    jsbay_local_t exception = 0;
    jsbay_local_t global = 0;
    jsbay_local_t receiver = 0;
    jsbay_local_t function = 0;
    jsbay_local_t argument = 0;
    jsbay_local_t value = 0;
    jsbay_local_t target_local = 0;
    jsbay_value_t persist_target = 0;
    jsbay_value_t persist_fn = 0, persist_exc = 0;
    uint8_t buf[256];
    size_t blen = 0;

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("Object.defineProperty(globalThis,'__jsbay_bind_fail',{set(){throw 42},configurable:true})"), JSBAY_TEXT("bind-setter.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    if (jsbay_engine_bind_local(id, JSBAY_TEXT("__jsbay_bind_fail"), bind_stub, NULL, bind_finalize, &persist_fn, &persist_exc) != JSBAY_EXCEPTION ||
        persist_fn != 0 || persist_exc == 0 || failed_bind_finalized != 0) FAIL();
    if (jsbay_local_import(scope, persist_exc, &exception) != JSBAY_OK || !number_is(scope, exception, 42)) FAIL();
    if (jsbay_value_release(persist_exc) != JSBAY_OK) FAIL();
    persist_exc = exception = value = 0;

    if (jsbay_local_evaluate(scope,
                             JSBAY_TEXT("Object.defineProperty(Error.prototype,'message',{set(){throw 17},configurable:true})"),
                             JSBAY_TEXT("poison-error-message.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_new_error(scope, JSBAY_TEXT("m"), &value) != JSBAY_OK ||
        jsbay_local_global(scope, &global) != JSBAY_OK ||
        jsbay_local_set(scope, global, JSBAY_TEXT("createdError"), value, &exception) != JSBAY_OK ||
        jsbay_local_evaluate(scope,
                             JSBAY_TEXT("createdError.message === 'm' && !Object.prototype.propertyIsEnumerable.call(createdError,'message')"),
                             JSBAY_TEXT("check-error-message.js"), NULL, &value, &exception) != JSBAY_OK)
        FAIL();
    { bool ok = false; if (jsbay_local_to_bool(scope, value, &ok) != JSBAY_OK || !ok) FAIL(); }
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("40+2"), JSBAY_TEXT("error-recovery.js"), NULL, &value, &exception) != JSBAY_OK ||
        !number_is(scope, value, 42)) FAIL();

    {
        static const uint8_t invalid_utf8[] = { 0xff };
        jsbay_utf8_t invalid = { invalid_utf8, sizeof(invalid_utf8) };
        value = 123; exception = 456;
        if (jsbay_local_evaluate(scope, invalid, JSBAY_TEXT("valid.js"), NULL, &value, &exception) != JSBAY_INVALID_ARGUMENT || value != 0 || exception != 0) FAIL();
        value = 123; exception = 456;
        if (jsbay_local_evaluate(scope, JSBAY_TEXT("1"), invalid, NULL, &value, &exception) != JSBAY_INVALID_ARGUMENT || value != 0 || exception != 0) FAIL();
        persist_fn = 123; persist_exc = 456;
        if (jsbay_engine_bind_local(id, invalid, bind_stub, NULL, bind_finalize, &persist_fn, &persist_exc) != JSBAY_INVALID_ARGUMENT || persist_fn != 0 || persist_exc != 0 || failed_bind_finalized != 0) FAIL();
    }

    for (int mode = 0; mode < 3; ++mode) if (strict_this(scope, mode) != 0) FAIL();

    if (jsbay_engine_bind_local(id, JSBAY_TEXT("returnUndefined"), return_undefined, NULL, NULL, &persist_fn, &persist_exc) != JSBAY_OK ||
        jsbay_value_release(persist_fn) != JSBAY_OK ||
        jsbay_engine_bind_local(id, JSBAY_TEXT("throwUndefined"), throw_undefined, NULL, NULL, &persist_fn, &persist_exc) != JSBAY_OK ||
        jsbay_value_release(persist_fn) != JSBAY_OK) FAIL();
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("returnUndefined() === undefined"), JSBAY_TEXT("undefined-return.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    { bool ok = false; if (jsbay_local_to_bool(scope, value, &ok) != JSBAY_OK || !ok) FAIL(); }
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("(()=>{try{throwUndefined();return false}catch(e){return e===undefined}})()"),
                             JSBAY_TEXT("undefined-throw.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    { bool ok = false; if (jsbay_local_to_bool(scope, value, &ok) != JSBAY_OK || !ok) FAIL(); }
    if (jsbay_local_set(scope, global, JSBAY_TEXT("abiUndefined"), JSBAY_LOCAL_UNDEFINED, &exception) != JSBAY_OK ||
        jsbay_local_evaluate(scope, JSBAY_TEXT("abiUndefined === undefined"), JSBAY_TEXT("undefined-set.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    { bool ok = false; if (jsbay_local_to_bool(scope, value, &ok) != JSBAY_OK || !ok) FAIL(); }
    if (jsbay_local_to_utf8_into(scope, JSBAY_LOCAL_UNDEFINED, buf, sizeof(buf), &blen, &exception) != JSBAY_OK ||
        blen != 9 || memcmp(buf, "undefined", 9) != 0 || exception != 0) FAIL();
    if (jsbay_local_to_utf8_into(scope, JSBAY_LOCAL_NULL, buf, sizeof(buf), &blen, &exception) != JSBAY_OK ||
        blen != 4 || memcmp(buf, "null", 4) != 0 || exception != 0) FAIL();
    if (jsbay_local_to_json_into(scope, JSBAY_LOCAL_NULL, buf, sizeof(buf), &blen, &exception) != JSBAY_OK ||
        blen != 4 || memcmp(buf, "null", 4) != 0 || exception != 0) FAIL();
    if (jsbay_local_get(scope, JSBAY_LOCAL_NULL, JSBAY_TEXT("x"), &target_local, &exception) != JSBAY_EXCEPTION || target_local != 0 || exception == 0) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("String.fromCharCode(0xD800)"), JSBAY_TEXT("lone-high.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_to_utf8_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 3 ||
        buf[0] != 0xEF || buf[1] != 0xBF || buf[2] != 0xBD) FAIL();
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("String.fromCharCode(0xDC00)"), JSBAY_TEXT("lone-low.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_to_utf8_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 3 ||
        buf[0] != 0xEF || buf[1] != 0xBF || buf[2] != 0xBD) FAIL();
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("String.fromCodePoint(0x1F600)"), JSBAY_TEXT("emoji.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_to_utf8_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 4 ||
        buf[0] != 0xF0 || buf[1] != 0x9F || buf[2] != 0x98 || buf[3] != 0x80) FAIL();
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("'a\\u0000b'"), JSBAY_TEXT("nul.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_to_utf8_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 3 ||
        buf[0] != 'a' || buf[1] != 0 || buf[2] != 'b') FAIL();

    if (jsbay_local_new_string(scope, JSBAY_TEXT("abc"), &value) != JSBAY_OK ||
        jsbay_local_get(scope, value, JSBAY_TEXT("length"), &target_local, &exception) != JSBAY_OK || !number_is(scope, target_local, 3) ||
        jsbay_local_set(scope, JSBAY_LOCAL_UNDEFINED, JSBAY_TEXT("x"), JSBAY_LOCAL_UNDEFINED, &exception) != JSBAY_EXCEPTION || exception == 0) FAIL();
    if (jsbay_local_call(scope, JSBAY_LOCAL_I32(1), JSBAY_LOCAL_UNDEFINED, NULL, 0, &target_local, &exception) != JSBAY_EXCEPTION ||
        target_local != 0 || exception == 0) FAIL();

    if (jsbay_engine_bind_local(id, JSBAY_TEXT("releaseTarget"), release_target, &persist_target, NULL, &persist_fn, &persist_exc) != JSBAY_OK ||
        jsbay_value_release(persist_fn) != JSBAY_OK) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("globalThis.jsonSymbol=Symbol('x')"), JSBAY_TEXT("json-symbol.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_get(scope, global, JSBAY_TEXT("jsonSymbol"), &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT || exception != 0) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("JSON=13"), JSBAY_TEXT("json-mutate.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    if (jsbay_local_new_json(scope, JSBAY_TEXT("{\"ok\":true}"), &value, &exception) != JSBAY_OK) FAIL();
    if (jsbay_local_to_json_into(scope, JSBAY_LOCAL_UNDEFINED, buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT || exception != 0) FAIL();

    if (jsbay_local_evaluate(scope,
                             JSBAY_TEXT("globalThis.jsonToUndefined={toJSON(){return undefined}};"
                                        "globalThis.jsonToFunction={toJSON(){return function(){}}};"
                                        "globalThis.jsonToSymbol={toJSON(){return Symbol('x')}};"
                                        "globalThis.jsonThrow={toJSON(){throw 7}};"
                                        "globalThis.jsonCycle={};jsonCycle.self=jsonCycle"),
                             JSBAY_TEXT("json-top-level.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("jsonToUndefined"), &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT || exception != 0) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("jsonToFunction"), &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT || exception != 0) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("jsonToSymbol"), &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT || exception != 0) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("jsonThrow"), &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_EXCEPTION || exception == 0 || !number_is(scope, exception, 7)) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("jsonCycle"), &value, &exception) != JSBAY_OK ||
        jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_EXCEPTION || exception == 0) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("({get x(){releaseTarget();return 42}})"), JSBAY_TEXT("pin-receiver.js"), NULL, &receiver, &exception) != JSBAY_OK ||
        jsbay_local_retain(scope, receiver, &persist_target) != JSBAY_OK ||
        jsbay_local_import(scope, persist_target, &target_local) != JSBAY_OK) FAIL();
    if (jsbay_local_get(scope, target_local, JSBAY_TEXT("x"), &value, &exception) != JSBAY_OK || !number_is(scope, value, 42)) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("(function(a){releaseTarget();return a+1})"), JSBAY_TEXT("pin-function.js"), NULL, &function, &exception) != JSBAY_OK ||
        jsbay_local_retain(scope, function, &persist_target) != JSBAY_OK ||
        jsbay_local_import(scope, persist_target, &target_local) != JSBAY_OK) FAIL();
    argument = JSBAY_LOCAL_I32(2);
    if (jsbay_local_call_1(scope, target_local, JSBAY_LOCAL_UNDEFINED, argument, &value, &exception) != JSBAY_OK || !number_is(scope, value, 3)) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("(function(a){releaseTarget();return a+1})"), JSBAY_TEXT("pin-argument.js"), NULL, &function, &exception) != JSBAY_OK ||
        jsbay_local_new_object(scope, &argument) != JSBAY_OK ||
        jsbay_local_retain(scope, argument, &persist_target) != JSBAY_OK ||
        jsbay_local_import(scope, persist_target, &target_local) != JSBAY_OK) FAIL();
    if (jsbay_local_call_1(scope, function, JSBAY_LOCAL_UNDEFINED, target_local, &value, &exception) != JSBAY_OK) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("(function(){releaseTarget();return 7})"), JSBAY_TEXT("pin-this.js"), NULL, &function, &exception) != JSBAY_OK ||
        jsbay_local_new_object(scope, &argument) != JSBAY_OK ||
        jsbay_local_retain(scope, argument, &persist_target) != JSBAY_OK ||
        jsbay_local_import(scope, persist_target, &target_local) != JSBAY_OK) FAIL();
    if (jsbay_local_call_0(scope, function, target_local, &value, &exception) != JSBAY_OK || !number_is(scope, value, 7)) FAIL();

    if (jsbay_local_evaluate(scope,
                             JSBAY_TEXT("globalThis.m=0;globalThis.micro=()=>{queueMicrotask(()=>m=1);return m}"),
                             JSBAY_TEXT("micro.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_get(scope, global, JSBAY_TEXT("micro"), &function, &exception) != JSBAY_OK ||
        jsbay_local_call_0(scope, function, JSBAY_LOCAL_UNDEFINED, &value, &exception) != JSBAY_OK || !number_is(scope, value, 0)) FAIL();

    {
        uint8_t input[] = { 1, 2, 3, 4 };
        if (jsbay_local_new_array_buffer(scope, input, sizeof(input), &value) != JSBAY_OK) FAIL();
        input[0] = 9;
        if (jsbay_local_copy_buffer_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 4 ||
            buf[0] != 1 || buf[1] != 2 || buf[2] != 3 || buf[3] != 4) FAIL();
    }

    if (jsbay_local_evaluate(
            scope, JSBAY_TEXT("globalThis.binaryView=new Uint8Array([9,1,2,3]).subarray(1,3);"
                              "globalThis.binaryDataView=new DataView(new Uint8Array([8,4,5,6]).buffer,1,2)"),
            JSBAY_TEXT("binary-view.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("binaryView"), &value, &exception) != JSBAY_OK ||
        jsbay_local_copy_buffer_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 2 ||
        buf[0] != 1 || buf[1] != 2) FAIL();
    if (jsbay_local_get(scope, global, JSBAY_TEXT("binaryDataView"), &value, &exception) != JSBAY_OK ||
        jsbay_local_copy_buffer_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 2 ||
        buf[0] != 4 || buf[1] != 5) FAIL();
    if (jsbay_local_new_array_buffer(scope, NULL, 1, &value) != JSBAY_INVALID_ARGUMENT || value != 0) FAIL();
    if (jsbay_local_new_array_buffer(scope, NULL, 0, &value) != JSBAY_OK ||
        jsbay_local_copy_buffer_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_OK || blen != 0 || exception != 0) FAIL();
    if (jsbay_local_copy_buffer_into(scope, JSBAY_LOCAL_I32(1), buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT ||
        blen != 0 || exception != 0) FAIL();
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("globalThis.binarySpoof={buffer:new ArrayBuffer(2),byteOffset:0,byteLength:2}"),
                             JSBAY_TEXT("binary-spoof.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_get(scope, global, JSBAY_TEXT("binarySpoof"), &value, &exception) != JSBAY_OK ||
        jsbay_local_copy_buffer_into(scope, value, buf, sizeof(buf), &blen, &exception) != JSBAY_INVALID_ARGUMENT ||
        blen != 0 || exception != 0) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("globalThis.savedNativeArray=[];globalThis.Array=13"),
                             JSBAY_TEXT("array-mutate.js"), NULL, &value, &exception) != JSBAY_OK ||
        jsbay_local_new_array(scope, &value) != JSBAY_OK) FAIL();
    { jsbay_value_kind_t kind; if (jsbay_local_type(scope, value, &kind) != JSBAY_OK || kind != JSBAY_VALUE_ARRAY) FAIL(); }
    if (jsbay_local_get(scope, global, JSBAY_TEXT("savedNativeArray"), &value, &exception) != JSBAY_OK) FAIL();
    { jsbay_value_kind_t kind; if (jsbay_local_type(scope, value, &kind) != JSBAY_OK || kind != JSBAY_VALUE_ARRAY) FAIL(); }

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("(()=>{let p=Proxy.revocable([],{});p.revoke();return p.proxy})()"),
                             JSBAY_TEXT("revoked-proxy.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    { jsbay_value_kind_t kind; if (jsbay_local_type(scope, value, &kind) != JSBAY_OK || kind != JSBAY_VALUE_OBJECT) FAIL(); }
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("6*7"), JSBAY_TEXT("revoked-proxy-recovery.js"), NULL, &value, &exception) != JSBAY_OK ||
        !number_is(scope, value, 42)) FAIL();

    if (jsbay_local_evaluate(scope, JSBAY_TEXT("new Proxy(function(){}, {})"), JSBAY_TEXT("callable-proxy.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    { jsbay_value_kind_t kind; if (jsbay_local_type(scope, value, &kind) != JSBAY_OK || kind != JSBAY_VALUE_FUNCTION) FAIL(); }
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("new Proxy([], {})"), JSBAY_TEXT("array-proxy.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    { jsbay_value_kind_t kind; if (jsbay_local_type(scope, value, &kind) != JSBAY_OK || kind != JSBAY_VALUE_OBJECT) FAIL(); }
    return JSBAY_OK;
}

static jsbay_status_t check_microtask_drained_turn(jsbay_scope_t scope, void *user_data) {
    (void)user_data;
    jsbay_local_t value = 0, exception = 0;
    if (jsbay_local_evaluate(scope, JSBAY_TEXT("m"), JSBAY_TEXT("micro-check.js"), NULL, &value, &exception) != JSBAY_OK) FAIL();
    if (!number_is(scope, value, 1)) FAIL();
    return JSBAY_OK;
}

int main(void) {
    jsbay_engine_t id = JSBAY_ENGINE_INVALID;
    jsbay_value_t value = 0, exception = 0;
    int result = 1;
    if (jsbay_engine_create(NULL, &id) != JSBAY_OK) MAIN_FAIL();
    if (jsbay_engine_with_turn(id, run_edge_turn, (void *)&id) != JSBAY_OK) MAIN_FAIL();
    if (jsbay_engine_with_turn(id, check_microtask_drained_turn, NULL) != JSBAY_OK) MAIN_FAIL();
    if (jsbay_engine_bind_local(id, JSBAY_TEXT("destroyNow"), destroy_in_callback, (void *)&id, NULL, &value, &exception) != JSBAY_OK) MAIN_FAIL();
    if (jsbay_value_release(value) != JSBAY_OK) MAIN_FAIL();
    value = 0;
    if (jsbay_engine_evaluate(id, JSBAY_TEXT("destroyNow()"), JSBAY_TEXT("destroy.js"), NULL, &value, &exception) != JSBAY_INSTANCE_NOT_FOUND ||
        value != 0 || exception != 0 || destroy_new_status != JSBAY_INSTANCE_NOT_FOUND)
        MAIN_FAIL();
    result = 0;
done:
    if (exception != 0) (void)jsbay_value_release(exception);
    if (value != 0) (void)jsbay_value_release(value);
    jsbay_engine_destroy(id);
    return result;
}
