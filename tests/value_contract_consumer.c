/* Independent consumer of the public contract: no backend or private headers. */
#include "jsbay.h"
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expr); return 1; } } while (0)
#define TEXT(text) ((jsbay_utf8_t){(const uint8_t *)(text), sizeof(text) - 1})

static jsbay_engine_t stop_loop_instance_id = JSBAY_ENGINE_INVALID;
static jsbay_local_t captured_borrow = 0;
static jsbay_value_t captured_owned = 0;
static int finalized_bindings = 0;
static jsbay_value_t foreign_value = 0;

static jsbay_status_t stop_loop(jsbay_scope_t scope, void *user, jsbay_local_t receiver,
    size_t argc, const jsbay_local_t *args, jsbay_local_t *out, jsbay_local_t *exception) {
    (void)scope; (void)user; (void)receiver; (void)argc; (void)args; *exception = 0;
    if (jsbay_engine_stop_loop(stop_loop_instance_id) != JSBAY_OK) return JSBAY_INVALID_ARGUMENT;
    *out = JSBAY_LOCAL_UNDEFINED;
    return JSBAY_OK;
}

static jsbay_status_t return_foreign(jsbay_scope_t scope, void *user, jsbay_local_t receiver,
                                     size_t argc, const jsbay_local_t *args,
                                     jsbay_local_t *out, jsbay_local_t *exception) {
    (void)user; (void)receiver; (void)argc; (void)args; (void)exception;
    return jsbay_local_import(scope, foreign_value, out);
}

struct CloseProbe { jsbay_engine_t instance_id; int in_callback; int finalized; int early; };
static void close_finalized(void *data) {
    struct CloseProbe *probe = data;
    probe->early += probe->in_callback;
    ++probe->finalized;
}
static jsbay_status_t close_from_callback(jsbay_scope_t scope, void *user, jsbay_local_t receiver,
                                          size_t argc, const jsbay_local_t *args,
                                          jsbay_local_t *out, jsbay_local_t *exception) {
    (void)scope; (void)receiver; (void)argc; (void)args; (void)exception;
    struct CloseProbe *probe = user;
    *out = JSBAY_LOCAL_UNDEFINED;
    probe->in_callback = 1;
    jsbay_engine_destroy(probe->instance_id);
    probe->early += probe->finalized;
    probe->in_callback = 0;
    return JSBAY_OK;
}

static void finalized(void *user) {
    ++*(int *)user;
}

static jsbay_status_t echo(jsbay_scope_t scope, void *user, jsbay_local_t receiver,
                            size_t argc, const jsbay_local_t *args,
                            jsbay_local_t *out, jsbay_local_t *exception) {
    (void)user; (void)receiver; (void)exception;
    if (argc != 1) return JSBAY_INVALID_ARGUMENT;
    captured_borrow = args[0];
    if (captured_owned) {
        (void)jsbay_value_release(captured_owned);
        captured_owned = 0;
    }
    jsbay_status_t status = jsbay_local_retain(scope, args[0], &captured_owned);
    if (status != JSBAY_OK) return status;
    *out = args[0];
    return JSBAY_OK;
}

static jsbay_status_t throw_number(jsbay_scope_t scope, void *user, jsbay_local_t receiver,
                                    size_t argc, const jsbay_local_t *args,
                                    jsbay_local_t *out, jsbay_local_t *exception) {
    (void)scope; (void)user; (void)receiver; (void)argc; (void)args; (void)out;
    *exception = JSBAY_LOCAL_I32(7);
    return JSBAY_EXCEPTION;
}

static int json_equals(jsbay_scope_t scope, jsbay_local_t value, const char *expected) {
    uint8_t buf[512];
    size_t len = 0;
    jsbay_local_t exception = 0;
    if (jsbay_local_to_json_into(scope, value, buf, sizeof(buf), &len, &exception) != JSBAY_OK) return 0;
    return len == strlen(expected) && memcmp(buf, expected, len) == 0;
}

static jsbay_status_t check_id_turn(jsbay_scope_t scope, void *user_data) {
    jsbay_engine_t id = *(const jsbay_engine_t *)user_data;
    jsbay_local_t lval = 0, lexc = 0;
    jsbay_value_t value = 0, duplicate = 0;
    jsbay_value_kind_t kind;
    CHECK(jsbay_local_evaluate(scope, TEXT("({})"), TEXT("id.js"), NULL, &lval, &lexc) == JSBAY_OK);
    CHECK(lval != 0 && lexc == 0);
    CHECK(jsbay_local_type(scope, lval, &kind) == JSBAY_OK && kind == JSBAY_VALUE_OBJECT);
    CHECK(jsbay_local_retain(scope, lval, &value) == JSBAY_OK && value != 0);
    CHECK(jsbay_value_retain(value, &duplicate) == JSBAY_OK && duplicate != value);
    CHECK(jsbay_value_release(value) == JSBAY_OK);
    CHECK(jsbay_value_release(value) == JSBAY_STALE_VALUE);
    jsbay_local_t reimported = 0;
    CHECK(jsbay_local_import(scope, duplicate, &reimported) == JSBAY_OK);
    CHECK(jsbay_local_type(scope, reimported, &kind) == JSBAY_OK && kind == JSBAY_VALUE_OBJECT);
    CHECK(jsbay_value_release(duplicate) == JSBAY_OK);
    (void)id;
    return JSBAY_OK;
}

static int check_id(void) {
    jsbay_engine_t id = JSBAY_ENGINE_INVALID, next = JSBAY_ENGINE_INVALID;
    jsbay_value_t value = 0, exception = 0, duplicate = 0;
    CHECK(jsbay_engine_create(NULL, &id) == JSBAY_OK);
    stop_loop_instance_id = id;
    CHECK(jsbay_engine_with_turn(id, check_id_turn, &id) == JSBAY_OK);
    CHECK(jsbay_engine_evaluate(id, TEXT("undefined"), TEXT("id-u.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_value_retain(value, &duplicate) == JSBAY_OK);
    CHECK(jsbay_value_release(value) == JSBAY_OK);
    CHECK(jsbay_engine_destroy(id) == JSBAY_OK);
    CHECK(jsbay_engine_create(NULL, &next) == JSBAY_OK);
    CHECK(next != id);
    CHECK(jsbay_value_release(duplicate) == JSBAY_STALE_VALUE);
    CHECK(jsbay_engine_destroy(next) == JSBAY_OK);
    return 0;
}

static jsbay_status_t main_turn_part1(jsbay_scope_t scope, void *user_data) {
    jsbay_engine_t id = *(const jsbay_engine_t *)user_data;
    jsbay_local_t value = 0, exception = 0, fn = 0, imported = 0;
    jsbay_value_kind_t kind;
    uint8_t buf[256];
    size_t blen = 0;
    double number = 0;
    bool boolean = false;

    CHECK(jsbay_local_evaluate(scope,
        TEXT("globalThis.obj = {run(){return 42}}; nativeEcho(obj) === obj"),
        TEXT("identity.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_to_bool(scope, value, &boolean) == JSBAY_OK && boolean);
    CHECK(jsbay_local_type(scope, captured_borrow, &kind) == JSBAY_STALE_VALUE);
    CHECK(jsbay_local_import(scope, captured_owned, &imported) == JSBAY_OK);
    CHECK(jsbay_local_type(scope, imported, &kind) == JSBAY_OK && kind == JSBAY_VALUE_OBJECT);
    CHECK(jsbay_local_get(scope, imported, TEXT("run"), &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_local_type(scope, fn, &kind) == JSBAY_OK && kind == JSBAY_VALUE_FUNCTION);
    CHECK(jsbay_local_call(scope, fn, imported, NULL, 0, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_to_number(scope, value, &number) == JSBAY_OK && number == 42);
    CHECK(jsbay_local_evaluate(scope, TEXT("nativeThrow()"), TEXT("throw.js"), NULL, &value, &exception) == JSBAY_EXCEPTION);
    CHECK(value == 0 && exception != 0);
    CHECK(jsbay_local_to_number(scope, exception, &number) == JSBAY_OK && number == 7);
    jsbay_value_t persist_fn = 0, persist_exc = 0;
    CHECK(jsbay_engine_bind_local(id, TEXT("nativeEcho"), echo, &finalized_bindings, finalized, &persist_fn, &persist_exc) == JSBAY_OK);
    CHECK(jsbay_value_release(persist_fn) == JSBAY_OK);
    CHECK(finalized_bindings == 0);

    CHECK(JSBAY_VALUE_FUNCTION == 7 && JSBAY_VALUE_SYMBOL == 8 && JSBAY_VALUE_BIGINT == 9);
    CHECK(jsbay_local_evaluate(scope, TEXT("Symbol('kind')"), TEXT("symbol-kind.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_type(scope, value, &kind) == JSBAY_OK && kind == JSBAY_VALUE_SYMBOL);
    CHECK(jsbay_local_evaluate(scope, TEXT("123456789012345678901234567890n"), TEXT("bigint-kind.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_type(scope, value, &kind) == JSBAY_OK && kind == JSBAY_VALUE_BIGINT);
    CHECK(jsbay_local_evaluate(scope, TEXT("Object(Symbol('boxed'))"), TEXT("boxed-kind.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_type(scope, value, &kind) == JSBAY_OK && kind == JSBAY_VALUE_OBJECT);

    jsbay_local_t klass = 0, instance = 0, subject = 0, arg_value = 0;
    CHECK(jsbay_local_evaluate(scope,
        TEXT("globalThis.Point = class Point { constructor(x) { if (x < 0) throw 'negative'; this.x = x; } };"
             "const proto = { inherited: 1 };"
             "const subject = Object.create(proto);"
             "subject[2] = 'b'; subject[1] = 'a'; subject.z = 1; subject.y = 2;"
             "Object.defineProperty(subject, 'hidden', { value: 1, enumerable: false });"
             "Object.defineProperty(subject, 'fixed', { value: 1, enumerable: true, configurable: false });"
             "subject[Symbol('s')] = 3;"
             "globalThis.subject = subject; Point"),
        TEXT("object-ops-setup.js"), NULL, &klass, &exception) == JSBAY_OK);
    CHECK(jsbay_local_evaluate(scope, TEXT("subject"), TEXT("object-ops-subject.js"), NULL, &subject, &exception) == JSBAY_OK);

    arg_value = JSBAY_LOCAL_I32(7);
    CHECK(jsbay_local_construct(scope, klass, &arg_value, 1, &instance, &exception) == JSBAY_OK);
    CHECK(exception == 0 && json_equals(scope, instance, "{\"x\":7}"));
    CHECK(jsbay_local_instance_of(scope, instance, klass, &boolean, &exception) == JSBAY_OK && boolean && exception == 0);
    CHECK(jsbay_local_instance_of(scope, subject, klass, &boolean, &exception) == JSBAY_OK && !boolean);

    arg_value = JSBAY_LOCAL_I32(-1);
    CHECK(jsbay_local_construct(scope, klass, &arg_value, 1, &instance, &exception) == JSBAY_EXCEPTION);
    CHECK(instance == 0 && exception != 0 && json_equals(scope, exception, "\"negative\""));
    CHECK(jsbay_local_construct(scope, klass, NULL, 1, &instance, &exception) == JSBAY_INVALID_ARGUMENT);
    CHECK(instance == 0 && exception == 0);
    CHECK(jsbay_local_get(scope, subject, TEXT("hasOwnProperty"), &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_local_construct(scope, fn, NULL, 0, &instance, &exception) == JSBAY_EXCEPTION);
    CHECK(instance == 0 && exception != 0);

    CHECK(jsbay_local_has(scope, subject, TEXT("y"), &boolean, &exception) == JSBAY_OK && boolean && exception == 0);
    CHECK(jsbay_local_has(scope, subject, TEXT("inherited"), &boolean, &exception) == JSBAY_OK && boolean);
    CHECK(jsbay_local_has(scope, subject, TEXT("missing"), &boolean, &exception) == JSBAY_OK && !boolean);
    arg_value = JSBAY_LOCAL_I32(1);
    boolean = true;
    CHECK(jsbay_local_has(scope, arg_value, TEXT("y"), &boolean, &exception) == JSBAY_EXCEPTION);
    CHECK(!boolean && exception != 0);
    CHECK(jsbay_local_has(scope, subject, (jsbay_utf8_t){(const uint8_t *)"a\0b", 3}, &boolean, &exception) == JSBAY_INVALID_ARGUMENT);
    CHECK(!boolean && exception == 0);

    CHECK(jsbay_local_keys(scope, subject, &instance, &exception) == JSBAY_OK && exception == 0);
    CHECK(json_equals(scope, instance, "[\"1\",\"2\",\"z\",\"y\",\"fixed\"]"));
    CHECK(jsbay_local_type(scope, instance, &kind) == JSBAY_OK && kind == JSBAY_VALUE_ARRAY);
    CHECK(jsbay_local_keys(scope, arg_value, &instance, &exception) == JSBAY_OK);
    CHECK(json_equals(scope, instance, "[]"));

    CHECK(jsbay_local_delete(scope, subject, TEXT("y"), &boolean, &exception) == JSBAY_OK && boolean && exception == 0);
    CHECK(jsbay_local_has(scope, subject, TEXT("y"), &boolean, &exception) == JSBAY_OK && !boolean);
    CHECK(jsbay_local_delete(scope, subject, TEXT("missing"), &boolean, &exception) == JSBAY_OK && boolean);
    CHECK(jsbay_local_delete(scope, subject, TEXT("fixed"), &boolean, &exception) == JSBAY_OK && !boolean && exception == 0);
    CHECK(jsbay_local_has(scope, subject, TEXT("fixed"), &boolean, &exception) == JSBAY_OK && boolean);
    CHECK(jsbay_local_delete(scope, subject, TEXT("inherited"), &boolean, &exception) == JSBAY_OK && boolean);
    CHECK(jsbay_local_has(scope, subject, TEXT("inherited"), &boolean, &exception) == JSBAY_OK && boolean);

    boolean = true;
    CHECK(jsbay_local_instance_of(scope, subject, subject, &boolean, &exception) == JSBAY_EXCEPTION);
    CHECK(!boolean && exception != 0);

    const uint8_t input[] = {'a', 0, 0xf0, 0x9f, 0x98, 0x80};
    CHECK(jsbay_local_new_string(scope, (jsbay_utf8_t){input, sizeof(input)}, &value) == JSBAY_OK);
    CHECK(jsbay_local_to_utf8_into(scope, value, buf, sizeof(buf), &blen, &exception) == JSBAY_OK);
    CHECK(blen == sizeof(input) && memcmp(buf, input, blen) == 0);

    CHECK(jsbay_local_evaluate(scope,
        TEXT("globalThis.fired=0; setTimeout(()=>{queueMicrotask(()=>{fired=42;stopLoop()})},10); typeof require"),
        TEXT("timer.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_to_utf8_into(scope, value, buf, sizeof(buf), &blen, &exception) == JSBAY_OK);
    CHECK(blen == 9 && memcmp(buf, "undefined", blen) == 0);
    return JSBAY_OK;
}

static jsbay_status_t main_turn_part2(jsbay_scope_t scope, void *user_data) {
    jsbay_engine_t id = *(const jsbay_engine_t *)user_data;
    (void)id;
    jsbay_local_t value = 0, exception = 0, imported = 0;
    double number = 0;
    CHECK(jsbay_local_evaluate(scope, TEXT("fired"), TEXT("timer-result.js"), NULL, &value, &exception) == JSBAY_OK);
    CHECK(jsbay_local_to_number(scope, value, &number) == JSBAY_OK && number == 42);
    CHECK(jsbay_local_import(scope, captured_owned, &imported) == JSBAY_OK);
    CHECK(jsbay_local_import(scope, foreign_value, &value) == JSBAY_STALE_VALUE);
    return JSBAY_OK;
}

int main(void) {
    CHECK(check_id() == 0);
    CHECK(check_id() == 0);
    jsbay_engine_t id = JSBAY_ENGINE_INVALID;
    jsbay_engine_t other_id = JSBAY_ENGINE_INVALID;
    jsbay_value_t value = 0, exception = 0, fn = 0;
    CHECK(jsbay_engine_create(NULL, &id) == JSBAY_OK);
    stop_loop_instance_id = id;
    CHECK(jsbay_engine_bind_local(id, TEXT("stopLoop"), stop_loop, NULL, NULL, &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_value_release(fn) == JSBAY_OK);
    CHECK(jsbay_engine_bind_local(id, TEXT("nativeEcho"), echo, &finalized_bindings, finalized, &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_value_release(fn) == JSBAY_OK);
    CHECK(jsbay_engine_bind_local(id, TEXT("nativeThrow"), throw_number, &finalized_bindings, finalized, &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_value_release(fn) == JSBAY_OK);

    CHECK(jsbay_engine_with_turn(id, main_turn_part1, (void *)&id) == JSBAY_OK);
    CHECK(jsbay_engine_run_loop(id) == JSBAY_OK);

    CHECK(jsbay_engine_create(NULL, &other_id) == JSBAY_OK);
    CHECK(jsbay_engine_evaluate(other_id, TEXT("({})"), TEXT("foreign-val.js"), NULL, &foreign_value, &exception) == JSBAY_OK);
    CHECK(jsbay_engine_with_turn(id, main_turn_part2, (void *)&id) == JSBAY_OK);
    CHECK(jsbay_engine_bind_local(id, TEXT("nativeForeign"), return_foreign, NULL, NULL, &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_value_release(fn) == JSBAY_OK);
    CHECK(jsbay_engine_evaluate(id, TEXT("nativeForeign()"), TEXT("foreign.js"), NULL, &value, &exception) == JSBAY_EXCEPTION);
    CHECK(value == 0 && exception != 0);
    CHECK(jsbay_value_release(exception) == JSBAY_OK);
    CHECK(jsbay_value_release(foreign_value) == JSBAY_OK);
    foreign_value = 0;
    jsbay_engine_destroy(other_id);
    jsbay_engine_destroy(id);
    CHECK(finalized_bindings == 3);
    CHECK(jsbay_value_release(captured_owned) == JSBAY_STALE_VALUE);

    struct CloseProbe close_probe = {id, 0, 0, 0};
    CHECK(jsbay_engine_create(NULL, &id) == JSBAY_OK);
    close_probe.instance_id = id;
    CHECK(jsbay_engine_bind_local(id, TEXT("closeFromNative"), close_from_callback, &close_probe, close_finalized, &fn, &exception) == JSBAY_OK);
    CHECK(jsbay_value_release(fn) == JSBAY_OK);
    CHECK(jsbay_engine_evaluate(id, TEXT("closeFromNative()"), TEXT("close.js"), NULL, &value, &exception) == JSBAY_INSTANCE_NOT_FOUND);
    CHECK(value == 0 && exception == 0);
    CHECK(close_probe.finalized == 1 && close_probe.early == 0);
    CHECK(jsbay_engine_create(NULL, &id) == JSBAY_OK);
    jsbay_engine_destroy(id);
    CHECK(close_probe.finalized == 1);
    puts("JSBAY_VALUE_CONTRACT_PASS");
    return 0;
}
