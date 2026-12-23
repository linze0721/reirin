/* Private C ABI keeps QuickJS's platform-dependent JSValue out of Zig.
 * Every owned JSValue is released here. No quickjs-libc, module loader, bytecode
 * reader, filesystem, networking, timers, workers, or host process APIs. */
#include "quickjs.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define SOURCE_LIMIT (64 * 1024)
#define HEAP_LIMIT (64 * 1024 * 1024)
#define LOG_LIMIT (64 * 1024)
#define RESULT_LIMIT (256 * 1024)
#define CALL_LIMIT 64
#define BATCH_LIMIT 16
#define COMPUTE_NS UINT64_C(1000000000)
#define INTERRUPT_LIMIT 20000
#define JOB_LIMIT 10000

/* Past LOG_LIMIT logs keep a prefix ending in this marker; the action continues. */
static const char log_marker[] = "\n[logs truncated at 64 KiB]\n";
#define LOG_MARKER_LEN (sizeof(log_marker) - 1)

typedef int (*cancel_fn)(void *);
typedef struct {
    const char *name; size_t name_len;
    const char *args; size_t args_len;
} action_request;
typedef struct {
    const action_request *requests; size_t request_count;
    const char *observation; size_t observation_len;
    const char *logs; size_t logs_len;
    const char *message; size_t message_len;
} action_view;

typedef struct {
    char name[256]; size_t name_len;
    const char *args; size_t args_len;
    JSValue resolve, reject;
} queued_call;

typedef struct {
    JSRuntime *rt;
    JSContext *ctx;
    JSValue action, args_replacer, failed_reason;
    cancel_fn cancelled;
    void *cancel_opaque;
    uint64_t spent_ns, entered_ns;
    unsigned interrupts, jobs, calls, unhandled;
    int active, lost, exhausted;
    int started, pending, draining, finished, failed, in_host, finishing;
    JSValue *rejected;
    unsigned rejected_cap;
    JSValue *promises;
    unsigned promise_count, promise_cap;
    unsigned queue_start, queue_end;
    queued_call queue[CALL_LIMIT];
    action_request requests[BATCH_LIMIT];
    char *source; size_t source_len;
    char *result; size_t result_len;
    char *inputs; size_t inputs_len;
    char *logs; size_t logs_len, logs_cap; int logs_truncated;
    char message[1024];
} action_runner;

static uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return UINT64_MAX;
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

static void fail(action_runner *r, const char *message) {
    if (r->failed) return;
    r->failed = 1;
    unsigned discarded = r->queue_end - r->queue_start - (unsigned)r->pending;
    char suffix[80] = "";
    if (discarded) snprintf(suffix, sizeof(suffix),
        "; %u issued tool calls were not executed", discarded);
    size_t suffix_len = strlen(suffix);
    size_t len = strlen(message);
    if (len >= sizeof(r->message) - suffix_len) len = sizeof(r->message) - suffix_len - 1;
    memcpy(r->message, message, len);
    memcpy(r->message + len, suffix, suffix_len + 1);
}

static int check_budget(action_runner *r) {
    if (r->exhausted) return 1;
    if (r->cancelled && r->cancelled(r->cancel_opaque)) {
        r->exhausted = 1;
        fail(r, "JavaScript action cancelled");
        return 1;
    }
    if (r->spent_ns >= COMPUTE_NS ||
        (r->entered_ns && now_ns() - r->entered_ns >= COMPUTE_NS - r->spent_ns)) {
        fail(r, "JavaScript compute limit exceeded");
        r->exhausted = 1;
        return 1;
    }
    return 0;
}

static int interrupt(JSRuntime *rt, void *opaque) {
    (void)rt;
    action_runner *r = opaque;
    if (++r->interrupts > INTERRUPT_LIMIT) {
        r->exhausted = 1;
        fail(r, "JavaScript compute limit exceeded");
    }
    return check_budget(r);
}

static void enter(action_runner *r) {
    JS_UpdateStackTop(r->rt);
    r->entered_ns = now_ns();
}

static void leave(action_runner *r) {
    check_budget(r);
    r->spent_ns += now_ns() - r->entered_ns;
    r->entered_ns = 0;
}

static void rejection(JSContext *ctx, JSValueConst promise, JSValueConst reason,
                      bool handled, void *opaque) {
    (void)reason;
    action_runner *r = opaque;
    if (!r->active) return;
    if (handled) {
        for (unsigned i = 0; i < r->unhandled; ++i) {
            if (!JS_IsStrictEqual(ctx, r->rejected[i], promise)) continue;
            JS_FreeValue(ctx, r->rejected[i]);
            r->rejected[i] = r->rejected[--r->unhandled];
            break;
        }
    } else if (r->unhandled < JOB_LIMIT) {
        if (r->unhandled == r->rejected_cap) {
            unsigned next = r->rejected_cap ? r->rejected_cap * 2 : 16;
            if (next > JOB_LIMIT) next = JOB_LIMIT;
            JSValue *grown = realloc(r->rejected, next * sizeof(JSValue));
            if (!grown) {
                r->lost = 1;
                fail(r, "JavaScript host allocation failed");
                return;
            }
            r->rejected = grown;
            r->rejected_cap = next;
        }
        r->rejected[r->unhandled++] = JS_DupValue(ctx, promise);
    } else {
        fail(r, "JavaScript promise rejection limit exceeded");
    }
}

/* Retain action-created promises until settlement can be checked. An empty
 * job queue alone is insufficient: a saved resolver could otherwise revive
 * a suspended async continuation in a later action. */
static void promise_hook(JSContext *ctx, JSPromiseHookType type,
                         JSValueConst promise, JSValueConst parent, void *opaque) {
    (void)parent;
    action_runner *r = opaque;
    if (!r->active || type != JS_PROMISE_HOOK_INIT) return;
    if (r->promise_count == r->promise_cap) {
        if (r->promise_count) {
            unsigned kept = 0;
            for (unsigned i = 0; i < r->promise_count; ++i) {
                if (JS_PromiseState(ctx, r->promises[i]) == JS_PROMISE_PENDING)
                    r->promises[kept++] = r->promises[i];
                else JS_FreeValue(ctx, r->promises[i]);
            }
            r->promise_count = kept;
        }
        if (r->promise_count == JOB_LIMIT) {
            r->lost = 1;
            fail(r, "JavaScript pending promise limit exceeded");
            return;
        }
        if (r->promise_count == r->promise_cap ||
            (r->promise_cap < JOB_LIMIT && r->promise_count > r->promise_cap / 2)) {
            unsigned next = r->promise_cap ? r->promise_cap * 2 : 16;
            if (next > JOB_LIMIT) next = JOB_LIMIT;
            JSValue *grown = realloc(r->promises, next * sizeof(JSValue));
            if (!grown) {
                r->lost = 1;
                fail(r, "JavaScript host allocation failed");
                return;
            }
            r->promises = grown;
            r->promise_cap = next;
        }
    }
    r->promises[r->promise_count++] = JS_DupValue(ctx, promise);
}

/* Never stringify arbitrary thrown objects: toString/getters can run code.
 * Read only an Error's own data-valued message descriptor, not its accessor. */
static void fail_value(action_runner *r, JSValueConst value) {
    if (r->failed) return;
    if (JS_IsError(value)) {
        JSAtom atom = JS_NewAtom(r->ctx, "message");
        if (atom != JS_ATOM_NULL) {
            JSPropertyDescriptor desc;
            int found = JS_GetOwnProperty(r->ctx, &desc, value, atom);
            JS_FreeAtom(r->ctx, atom);
            if (found > 0) {
                if (JS_IsString(desc.value)) fail_value(r, desc.value);
                JS_FreeValue(r->ctx, desc.value);
                JS_FreeValue(r->ctx, desc.getter);
                JS_FreeValue(r->ctx, desc.setter);
                if (r->failed) return;
            }
        }
    }
    if (JS_IsString(value)) {
        size_t len;
        const char *text = JS_ToCStringLen(r->ctx, &len, value);
        if (text) {
            char message[sizeof(r->message)];
            if (len >= sizeof(message)) len = sizeof(message) - 1;
            memcpy(message, text, len);
            message[len] = 0;
            fail(r, message);
            JS_FreeCString(r->ctx, text);
            return;
        }
    }
    fail(r, "JavaScript exception (invalid code, rejected promise, or resource limit)");
}

static void fail_exception(action_runner *r) {
    JSValue value = JS_GetException(r->ctx);
    fail_value(r, value);
    JS_FreeValue(r->ctx, value);
}

/* Bounded output copy. QuickJS's intermediate serialization stays heap-limited.
 * JS_JSONStringify may execute user toJSON/getters; callers hold in_host. */
static int encode(action_runner *r, JSValueConst value, char **out, size_t *out_len) {
    JSValue encoded = JS_JSONStringify(r->ctx, value, JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(encoded)) return -1;
    if (JS_IsUndefined(encoded)) {
        JS_FreeValue(r->ctx, encoded);
        char *buf = malloc(5);
        if (!buf) { r->lost = 1; fail(r, "JavaScript host allocation failed"); return -1; }
        memcpy(buf, "null", 5);
        free(*out);
        *out = buf; *out_len = 4;
        return 0;
    }
    size_t len;
    const char *text = JS_ToCStringLen(r->ctx, &len, encoded);
    JS_FreeValue(r->ctx, encoded);
    if (!text) return -1;
    if (len > RESULT_LIMIT) {
        JS_FreeCString(r->ctx, text);
        fail(r, "JavaScript output limit exceeded");
        return -1;
    }
    char *buf = malloc(len + 1);
    if (!buf) {
        JS_FreeCString(r->ctx, text);
        r->lost = 1;
        fail(r, "JavaScript host allocation failed");
        return -1;
    }
    memcpy(buf, text, len);
    buf[len] = 0;
    JS_FreeCString(r->ctx, text);
    free(*out);
    *out = buf; *out_len = len;
    return r->failed ? -1 : 0;
}

/* Logs are best effort: bytes past LOG_LIMIT are dropped, never fatal. The
 * kept prefix ends at a UTF-8 boundary, then the marker, within LOG_LIMIT. */
static void log_append(action_runner *r, const char *text, size_t len) {
    if (r->logs_truncated || !len) return;
    size_t room = LOG_LIMIT - r->logs_len;
    size_t copy = len < room ? len : room;
    size_t needed = r->logs_len + copy;
    if (needed > r->logs_cap) {
        size_t next = r->logs_cap ? r->logs_cap : 256;
        while (next < needed) next = next > LOG_LIMIT / 2 ? LOG_LIMIT : next * 2;
        char *grown = realloc(r->logs, next + 1);
        if (!grown) { r->logs_truncated = 1; return; }
        r->logs = grown;
        r->logs_cap = next;
    }
    if (copy) memcpy(r->logs + r->logs_len, text, copy);
    if (len <= room) { r->logs_len += len; return; }
    size_t cut = LOG_LIMIT - LOG_MARKER_LEN, lead = cut;
    while (lead > cut - 3 && ((unsigned char)r->logs[lead - 1] & 0xc0) == 0x80) --lead;
    if (lead > 0) {
        unsigned char c = (unsigned char)r->logs[lead - 1];
        size_t width = c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : c >= 0xc0 ? 2 : 1;
        if (cut - (lead - 1) < width) cut = lead - 1;
    }
    memcpy(r->logs + cut, log_marker, LOG_MARKER_LEN);
    r->logs_len = cut + LOG_MARKER_LEN;
    r->logs_truncated = 1;
}

static JSValue remaining_calls(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    action_runner *r = JS_GetContextOpaque(ctx);
    return JS_NewInt32(ctx, CALL_LIMIT - r->calls);
}

static JSValue tool_call(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    action_runner *r = JS_GetContextOpaque(ctx);
    if (!r->active || r->failed)
        return JS_ThrowTypeError(ctx, "tools.call requires an active action");
    if (check_budget(r)) return JS_ThrowInternalError(ctx, "action stopped");
    if (r->in_host) {
        fail(r, "Reentrant host callback is not allowed");
        return JS_ThrowTypeError(ctx, "reentrant tools.call");
    }
    if (r->calls == CALL_LIMIT) {
        fail(r, "JavaScript tool call limit exceeded");
        return JS_ThrowRangeError(ctx, "tool call limit");
    }
    if (argc != 2 || !JS_IsString(argv[0]) || !JS_IsObject(argv[1]) || JS_IsArray(argv[1]))
        return JS_ThrowTypeError(ctx, "tools.call requires a name and an arguments object");
    size_t len;
    const char *name = JS_ToCStringLen(ctx, &len, argv[0]);
    if (!name) return JS_EXCEPTION;
    queued_call *call = &r->queue[r->queue_end];
    if (!len || len >= sizeof(call->name) || memchr(name, 0, len)) {
        JS_FreeCString(ctx, name);
        return JS_ThrowTypeError(ctx, "invalid tool name");
    }
    memcpy(call->name, name, len); call->name_len = len;
    JS_FreeCString(ctx, name);
    r->in_host = 1;
    JSValue encoded = JS_JSONStringify(ctx, argv[1], r->args_replacer, JS_UNDEFINED);
    r->in_host = 0;
    if (r->failed || JS_IsException(encoded)) {
        JS_FreeValue(ctx, encoded);
        if (r->failed) return JS_ThrowInternalError(ctx, "action stopped");
        return JS_EXCEPTION;
    }
    const char *args = JS_IsString(encoded) ? JS_ToCStringLen(ctx, &len, encoded) : NULL;
    int is_string = JS_IsString(encoded);
    JS_FreeValue(ctx, encoded);
    if (!args) return is_string ? JS_EXCEPTION : JS_ThrowTypeError(ctx, "tool arguments must encode an object");
    if (len > RESULT_LIMIT) {
        JS_FreeCString(ctx, args);
        fail(r, "JavaScript output limit exceeded");
        return JS_ThrowRangeError(ctx, "tool arguments limit");
    }
    if (!len || args[0] != '{') {
        JS_FreeCString(ctx, args);
        return JS_ThrowTypeError(ctx, "tool arguments must encode an object");
    }
    JSValue funcs[2];
    JSValue promise = JS_NewPromiseCapability(ctx, funcs);
    if (JS_IsException(promise)) { JS_FreeCString(ctx, args); return promise; }
    /* Failed-action cleanup poisons unexecuted handles. A private rejection
     * is observed only when the handle is consumed, not as an unhandled job. */
    JS_PromiseMarkAsHandled(ctx, promise);
    /* The closure chains this private promise with a captured intrinsic then.
     * Mask prototype constructor/species accessors so chaining cannot expose
     * the private promise to user code or reenter before it is cached. */
    if (JS_DefinePropertyValueStr(ctx, promise, "constructor", JS_UNDEFINED, 0) < 0) {
        JS_FreeValue(ctx, funcs[0]); JS_FreeValue(ctx, funcs[1]);
        JS_FreeCString(ctx, args);
        JS_FreeValue(ctx, promise);
        return JS_EXCEPTION;
    }
    call->args = args; call->args_len = len;
    call->resolve = funcs[0]; call->reject = funcs[1];
    ++r->queue_end;
    ++r->calls;
    return promise;
}

static JSValue console_log(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    action_runner *r = JS_GetContextOpaque(ctx);
    if (!r->active || r->failed)
        return JS_ThrowTypeError(ctx, "console.log requires an active action");
    if (check_budget(r)) return JS_ThrowInternalError(ctx, "action stopped");
    if (r->in_host) {
        fail(r, "Reentrant host callback is not allowed");
        return JS_ThrowTypeError(ctx, "reentrant console.log");
    }
    r->in_host = 1;
    for (int i = 0; i < argc; ++i) {
        if (i) log_append(r, " ", 1);
        JSValue encoded = JS_IsString(argv[i]) ? JS_DupValue(ctx, argv[i]) :
            JS_JSONStringify(ctx, argv[i], JS_UNDEFINED, JS_UNDEFINED);
        if (JS_IsException(encoded)) goto error;
        if (JS_IsUndefined(encoded)) { log_append(r, "undefined", 9); continue; }
        size_t len;
        const char *text = JS_ToCStringLen(ctx, &len, encoded);
        JS_FreeValue(ctx, encoded);
        if (!text) goto error;
        if (!r->failed) log_append(r, text, len);
        JS_FreeCString(ctx, text);
        if (r->failed) goto error;
    }
    r->in_host = 0;
    log_append(r, "\n", 1);
    return JS_UNDEFINED;
error:
    r->in_host = 0;
    if (r->failed) return JS_ThrowInternalError(ctx, "action stopped");
    return JS_EXCEPTION;
}

void reirin_js_free(void *opaque) {
    action_runner *r = opaque;
    if (!r) return;
    if (r->ctx) {
        JS_FreeValue(r->ctx, r->action);
        JS_FreeValue(r->ctx, r->args_replacer);
        JS_FreeValue(r->ctx, r->failed_reason);
        for (unsigned i = 0; i < r->unhandled; ++i)
            JS_FreeValue(r->ctx, r->rejected[i]);
        for (unsigned i = 0; i < r->promise_count; ++i)
            JS_FreeValue(r->ctx, r->promises[i]);
        for (unsigned i = r->queue_start; i < r->queue_end; ++i) {
            JS_FreeCString(r->ctx, r->queue[i].args);
            JS_FreeValue(r->ctx, r->queue[i].resolve);
            JS_FreeValue(r->ctx, r->queue[i].reject);
        }
        JS_FreeContext(r->ctx);
    }
    if (r->rt) JS_FreeRuntime(r->rt);
    free(r->rejected);
    free(r->promises);
    free(r->source);
    free(r->result);
    free(r->inputs);
    free(r->logs);
    free(r);
}

/* Runtime, namespace, and trusted lexical bindings live for the whole turn. */
int reirin_js_new(const char *factory_source, size_t factory_len, cancel_fn cancelled,
                  void *cancel_opaque, void **out) {
    *out = NULL;
    action_runner *r = calloc(1, sizeof(*r));
    if (!r) return 1;
    r->action = r->args_replacer = r->failed_reason = JS_UNDEFINED;
    r->cancelled = cancelled; r->cancel_opaque = cancel_opaque;
    r->rt = JS_NewRuntime();
    if (!r->rt) goto error;
    JS_SetMemoryLimit(r->rt, HEAP_LIMIT);
    JS_SetMaxStackSize(r->rt, 512 * 1024);
    JS_SetCanBlock(r->rt, false);
    r->ctx = JS_NewContextRaw(r->rt);
    if (!r->ctx) goto error;
    JSContext *ctx = r->ctx;
    JS_SetContextOpaque(ctx, r);
    /* libregexp polls the interrupt handler, so the compute budget and
     * cancellation also bound backtracking. */
    if (JS_AddIntrinsicBaseObjects(ctx) || JS_AddIntrinsicDate(ctx) ||
        JS_AddIntrinsicEval(ctx) || JS_AddIntrinsicJSON(ctx) ||
        JS_AddIntrinsicMapSet(ctx) || JS_AddIntrinsicRegExp(ctx) ||
        JS_AddIntrinsicTypedArrays(ctx) || JS_AddIntrinsicPromise(ctx)) goto error;
    /* Remove all paths to dynamic source constructors, including prototype
     * constructor chains, and keep concurrency primitives absent. */
    const char *bootstrap =
        "for (const f of [function(){}, async function(){}, function*(){}, async function*(){}]) {"
        "Object.defineProperty(Object.getPrototypeOf(f), 'constructor', {value:undefined, writable:false, configurable:false});}"
        "for (const k of ['eval','Function','SharedArrayBuffer','Atomics']) Object.defineProperty(globalThis,k,{value:undefined,writable:false,configurable:false});";
    JSValue setup = JS_Eval(ctx, bootstrap, strlen(bootstrap), "<bootstrap>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(setup)) goto error;
    JS_FreeValue(ctx, setup);
    /* Pass the native capability directly into a trusted lexical closure.
     * Neither it nor the trusted argument replacer is visible to user code. */
    JSValue factory = JS_Eval(ctx, factory_source, factory_len, "<lazy-call>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(factory)) goto error;
    JSValue capabilities[] = {
        JS_NewCFunction(ctx, tool_call, "activate", 2),
        JS_NewCFunction(ctx, remaining_calls, "remaining_calls", 0),
    };
    JSValue bindings = JS_IsException(capabilities[0]) || JS_IsException(capabilities[1])
        ? JS_EXCEPTION : JS_Call(ctx, factory, JS_UNDEFINED, 2, capabilities);
    JS_FreeValue(ctx, capabilities[0]); JS_FreeValue(ctx, capabilities[1]); JS_FreeValue(ctx, factory);
    if (JS_IsException(bindings)) goto error;
    JSValue lazy_call = JS_GetPropertyUint32(ctx, bindings, 0);
    r->args_replacer = JS_GetPropertyUint32(ctx, bindings, 1);
    JSValue llm = JS_GetPropertyUint32(ctx, bindings, 2);
    JS_FreeValue(ctx, bindings);
    if (JS_IsException(lazy_call) || JS_IsException(r->args_replacer) || JS_IsException(llm)) {
        JS_FreeValue(ctx, lazy_call);
        JS_FreeValue(ctx, llm);
        goto error;
    }
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue tools = JS_NewObjectProto(ctx, JS_NULL);
    JSValue console = JS_NewObjectProto(ctx, JS_NULL);
    int ok = !JS_IsException(tools) && !JS_IsException(console);
    if (ok) ok = JS_DefinePropertyValueStr(ctx, tools, "call", JS_DupValue(ctx, lazy_call), JS_PROP_ENUMERABLE) >= 0;
    JS_FreeValue(ctx, lazy_call);
    if (ok) ok = JS_DefinePropertyValueStr(ctx, console, "log", JS_NewCFunction(ctx, console_log, "log", 1), JS_PROP_ENUMERABLE) >= 0;
    if (ok) ok = JS_DefinePropertyValueStr(ctx, global, "tools", JS_DupValue(ctx, tools), JS_PROP_ENUMERABLE) >= 0;
    if (ok) ok = JS_DefinePropertyValueStr(ctx, global, "llm", JS_DupValue(ctx, llm), JS_PROP_ENUMERABLE) >= 0;
    if (ok) ok = JS_DefinePropertyValueStr(ctx, global, "console", JS_DupValue(ctx, console), JS_PROP_ENUMERABLE) >= 0;
    JS_FreeValue(ctx, tools); JS_FreeValue(ctx, console); JS_FreeValue(ctx, global);
    JS_FreeValue(ctx, llm);
    if (!ok) goto error;
    global = JS_GetGlobalObject(ctx);
    ok = JS_DefinePropertyValueStr(ctx, global, "state", JS_NewObject(ctx),
        JS_PROP_WRITABLE | JS_PROP_ENUMERABLE | JS_PROP_CONFIGURABLE) >= 0;
    if (ok) ok = JS_DefinePropertyValueStr(ctx, global, "inputs", JS_NewObject(ctx),
        JS_PROP_WRITABLE | JS_PROP_ENUMERABLE | JS_PROP_CONFIGURABLE) >= 0;
    JS_FreeValue(ctx, global);
    if (!ok) goto error;
    r->failed_reason = JS_NewError(ctx);
    if (JS_IsException(r->failed_reason)) goto error;
    if (JS_DefinePropertyValueStr(ctx, r->failed_reason, "message",
        JS_NewString(ctx, "tool call was not executed: its action failed"), 0) < 0) goto error;
    JS_SetInterruptHandler(r->rt, interrupt, r);
    JS_SetHostPromiseRejectionTracker(r->rt, rejection, r);
    JS_SetPromiseHook(r->rt, promise_hook, r);
    *out = r;
    return 0;
error:
    reirin_js_free(r);
    return 1;
}

/* 0 started, 1 busy, 2 source limit, 3 kernel lost, 4 inputs limit. No user code runs here. */
int reirin_js_begin(void *opaque, const char *source, size_t len, const char *inputs_json, size_t inputs_len) {
    action_runner *r = opaque;
    if (r->lost) return 3;
    if (r->active) return 1;
    if (len > SOURCE_LIMIT) return 2;
    if (inputs_len > RESULT_LIMIT) return 4;
    const char *prefix = "(async () => {\n\"use strict\";\n";
    const char *suffix = "\n})()";
    size_t prefix_len = strlen(prefix), suffix_len = strlen(suffix);
    size_t wrapped_len = prefix_len + len + suffix_len;
    char *new_source = malloc(wrapped_len + 1);
    if (!new_source) return 3;
    char *new_inputs = NULL;
    if (inputs_json && inputs_len) {
        new_inputs = malloc(inputs_len + 1);
        if (!new_inputs) {
            free(new_source);
            return 3;
        }
        memcpy(new_inputs, inputs_json, inputs_len);
        new_inputs[inputs_len] = 0;
    }
    memcpy(new_source, prefix, prefix_len);
    if (len) memcpy(new_source + prefix_len, source, len);
    memcpy(new_source + prefix_len + len, suffix, suffix_len);
    new_source[wrapped_len] = 0;
    JS_FreeValue(r->ctx, r->action);
    r->action = JS_UNDEFINED;
    free(r->source);
    free(r->inputs);
    free(r->result); r->result = NULL; r->result_len = 0;
    free(r->logs); r->logs = NULL; r->logs_len = r->logs_cap = 0;
    r->source = new_source; r->source_len = wrapped_len;
    r->inputs = new_inputs; r->inputs_len = new_inputs ? inputs_len : 0;
    r->spent_ns = r->entered_ns = 0;
    r->interrupts = r->jobs = r->calls = 0;
    r->started = r->pending = r->draining = r->finished = r->failed = 0;
    r->in_host = r->finishing = r->exhausted = 0;
    r->queue_start = r->queue_end = 0;
    r->logs_truncated = 0;
    r->message[0] = 0;
    r->active = 1;
    return 0;
}

int reirin_js_lost(void *opaque) {
    return ((action_runner *)opaque)->lost;
}

/* A terminal action cannot leave scheduled code for the next action. Failed
 * calls are rejected permanently, so saved handles cannot be replayed. */
static void finish_action(action_runner *r) {
    if (r->failed) {
        enter(r);
        JSValueConst reason = r->failed_reason;
        for (unsigned i = r->queue_start; i < r->queue_end; ++i) {
            queued_call *call = &r->queue[i];
            JSValue result = JS_Call(r->ctx, call->reject, JS_UNDEFINED, 1, &reason);
            if (JS_IsException(result)) {
                JS_FreeValue(r->ctx, JS_GetException(r->ctx));
                r->lost = 1;
            }
            JS_FreeValue(r->ctx, result);
            JS_FreeValue(r->ctx, call->resolve);
            JS_FreeValue(r->ctx, call->reject);
            JS_FreeCString(r->ctx, call->args);
        }
        r->queue_start = r->queue_end;
        r->pending = 0;
        while (JS_IsJobPending(r->rt)) {
            if (r->jobs >= JOB_LIMIT || check_budget(r)) break;
            ++r->jobs;
            JSContext *ctx = NULL;
            if (JS_ExecutePendingJob(r->rt, &ctx) < 0)
                JS_FreeValue(r->ctx, JS_GetException(ctx ? ctx : r->ctx));
        }
        if (JS_IsJobPending(r->rt)) r->lost = 1;
        leave(r);
    }
    for (unsigned i = 0; i < r->unhandled; ++i)
        JS_FreeValue(r->ctx, r->rejected[i]);
    free(r->rejected); r->rejected = NULL; r->rejected_cap = 0;
    r->unhandled = 0;
    for (unsigned i = 0; i < r->promise_count; ++i) {
        /* QuickJS terminates an interrupted async frame without settling its
         * outer promise. That root cannot resume and is safe to discard. */
        int interrupted_root = r->exhausted &&
            (JS_IsStrictEqual(r->ctx, r->promises[i], r->action) ||
             (i == 0 && JS_IsException(r->action)));
        if (JS_PromiseState(r->ctx, r->promises[i]) == JS_PROMISE_PENDING &&
            !interrupted_root) r->lost = 1;
        JS_FreeValue(r->ctx, r->promises[i]);
    }
    free(r->promises); r->promises = NULL; r->promise_cap = 0;
    r->promise_count = 0;
    free(r->source); r->source = NULL; r->source_len = 0;
    free(r->inputs); r->inputs = NULL; r->inputs_len = 0;
    JS_FreeValue(r->ctx, JS_GetException(r->ctx));
    r->active = 0;
}

/* 0 = pending request, 1 = finished, 2 = failed. Poll never busy-waits. */
int reirin_js_poll(void *opaque, action_view *view) {
    action_runner *r = opaque;
    if (!r->active) goto output;
    enter(r);
    if (r->failed || check_budget(r)) goto end;
    if (r->pending) goto end;
    /* Synchronous JS can issue more than one batch before it yields. Settle
     * every prefix before running continuations, preserving issue order. */
    if (r->draining && r->queue_start < r->queue_end) goto batch;
    r->draining = 0;
    if (!r->started) {
        r->started = 1;
        JSValue inputs_val = r->inputs_len
            ? JS_ParseJSON(r->ctx, r->inputs, r->inputs_len, "<inputs>")
            : JS_NewObject(r->ctx);
        free(r->inputs); r->inputs = NULL; r->inputs_len = 0;
        if (JS_IsException(inputs_val)) { fail_exception(r); goto end; }
        if (!JS_IsObject(inputs_val) || JS_IsArray(inputs_val)) {
            JS_FreeValue(r->ctx, inputs_val);
            fail(r, "Action inputs must be a JSON object");
            goto end;
        }
        JSValue global = JS_GetGlobalObject(r->ctx);
        int set_rc = JS_SetPropertyStr(r->ctx, global, "inputs", inputs_val);
        JS_FreeValue(r->ctx, global);
        if (set_rc < 0) { fail_exception(r); goto end; }
        r->action = JS_Eval(r->ctx, r->source, r->source_len, "<action>", JS_EVAL_TYPE_GLOBAL);
        free(r->source); r->source = NULL; r->source_len = 0;
        if (JS_IsException(r->action)) { fail_exception(r); goto end; }
        if (!JS_IsPromise(r->action)) { fail(r, "Action must return an async promise"); goto end; }
        JS_PromiseMarkAsHandled(r->ctx, r->action);
    }
jobs:
    while (JS_IsJobPending(r->rt)) {
        if (++r->jobs > JOB_LIMIT) { r->exhausted = 1; fail(r, "JavaScript job limit exceeded"); goto end; }
        if (check_budget(r)) goto end;
        JSContext *ctx = NULL;
        if (JS_ExecutePendingJob(r->rt, &ctx) < 0) { fail_exception(r); goto end; }
    }
    if (r->failed) goto end;
    if (r->unhandled) { fail(r, "Unhandled JavaScript promise rejection"); goto end; }
    JSPromiseStateEnum state = JS_PromiseState(r->ctx, r->action);
    if (state == JS_PROMISE_REJECTED) {
        JSValue value = JS_PromiseResult(r->ctx, r->action);
        fail_value(r, value); JS_FreeValue(r->ctx, value);
    } else if (state == JS_PROMISE_FULFILLED && !r->finishing) {
        /* Capture the returned value once. Continuations from flushed calls
         * still belong to this action and run before its terminal result. */
        JSValue value = JS_PromiseResult(r->ctx, r->action);
        r->in_host = r->finishing = 1;
        int status = encode(r, value, &r->result, &r->result_len);
        JS_FreeValue(r->ctx, value);
        r->in_host = 0;
        if (status < 0) { fail_exception(r); goto end; }
        if (JS_IsJobPending(r->rt)) goto jobs;
    }
    if (r->failed) goto end;
    if (r->queue_start < r->queue_end) {
batch:
        r->draining = 1;
        unsigned remaining = r->queue_end - r->queue_start;
        r->pending = remaining > BATCH_LIMIT ? BATCH_LIMIT : (int)remaining;
    } else if (r->finishing) r->finished = 1;
    else fail(r, "Dangling JavaScript promise: no tool request can settle this action");
end:
    leave(r);
    if (r->failed || r->finished) finish_action(r);
output:
    for (int i = 0; i < r->pending; ++i) {
        queued_call *call = &r->queue[r->queue_start + (unsigned)i];
        r->requests[i] = (action_request){call->name, call->name_len, call->args, call->args_len};
    }
    *view = (action_view){r->requests, (size_t)r->pending,
        r->result ? r->result : "", r->result_len,
        r->logs ? r->logs : "", r->logs_len,
        r->message, strlen(r->message)};
    return r->failed ? 2 : r->finished ? 1 : 0;
}

/* 0 = accepted (poll observes JS failures); 1 = no pending batch;
 * 2 = invalid count or JSON envelope; 3 = input byte limit.
 * Validate the whole batch before touching any promise or queue entry. */
int reirin_js_resume(void *opaque, const char *const *json, const size_t *lengths, size_t count) {
    action_runner *r = opaque;
    if (!r->pending || r->failed || r->finished) return 1;
    if (count != (size_t)r->pending) return 2;
    size_t max_len = 0;
    for (size_t i = 0; i < count; ++i) {
        if (lengths[i] > RESULT_LIMIT) return 3;
        if (lengths[i] > max_len) max_len = lengths[i];
    }
    enter(r);
    if (check_budget(r)) { leave(r); return 0; }
    char stack_buf[4096];
    char *heap_buf = NULL;
    char *env_buf = stack_buf;
    if (max_len >= sizeof(stack_buf)) {
        heap_buf = malloc(max_len + 1);
        if (!heap_buf) {
            r->lost = 1;
            fail(r, "JavaScript host allocation failed");
            leave(r);
            return 0;
        }
        env_buf = heap_buf;
    }
    JSValue values[BATCH_LIMIT];
    size_t parsed = 0;
    int status = 0;
    for (size_t i = 0; i < count; ++i) {
        if (lengths[i]) memcpy(env_buf, json[i], lengths[i]);
        env_buf[lengths[i]] = 0;
        JSValue value = JS_ParseJSON(r->ctx, env_buf, lengths[i], "<tool-result>");
        if (JS_IsException(value) || !JS_IsObject(value) || JS_IsArray(value)) {
            JS_FreeValue(r->ctx, value);
            JS_FreeValue(r->ctx, JS_GetException(r->ctx));
            status = 2;
            goto end;
        }
        values[parsed++] = value;
        /* Envelopes are data, never inherited thenables. */
        if (JS_SetPrototype(r->ctx, value, JS_NULL) < 0) {
            fail_exception(r);
            goto end;
        }
    }
    r->pending = 0;
    r->in_host = 1;
    for (size_t i = 0; i < count; ++i) {
        queued_call *call = &r->queue[r->queue_start++];
        JSValue resolve = call->resolve;
        call->resolve = JS_UNDEFINED;
        JS_FreeValue(r->ctx, call->reject); call->reject = JS_UNDEFINED;
        JS_FreeCString(r->ctx, call->args); call->args = NULL;
        JSValue result = JS_Call(r->ctx, resolve, JS_UNDEFINED, 1, &values[i]);
        JS_FreeValue(r->ctx, resolve);
        if (JS_IsException(result)) fail_exception(r);
        JS_FreeValue(r->ctx, result);
        if (r->failed) break;
    }
    r->in_host = 0;
end:
    free(heap_buf);
    for (size_t i = 0; i < parsed; ++i) JS_FreeValue(r->ctx, values[i]);
    leave(r);
    return status;
}
