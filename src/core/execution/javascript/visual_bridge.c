/* Pure-function sandbox for visual scripts: init/reduce/view over JSON state.
 * Every call gets a fresh runtime, so nothing survives between evaluations.
 * No Date, eval, Function constructor, Promise, timers, module loader, or host
 * APIs; the only capability is the synchronous ctx.query callback.
 * Every owned JSValue is released here. */
#include "quickjs.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define HEAP_LIMIT (8 * 1024 * 1024)
#define STACK_LIMIT (512 * 1024)
#define COMPUTE_NS UINT64_C(30000000)
#define INTERRUPT_LIMIT 5000
#define MAX_SOURCE_BYTES (64 * 1024)
#define MAX_OUTPUT_BYTES (2 * 1024 * 1024)
#define QUERY_LIMIT 32

enum {
    VISUAL_SYNTAX = 1,
    VISUAL_RUNTIME = 2,
    VISUAL_TIMEOUT = 3,
    VISUAL_OOM = 4,
    VISUAL_OUTPUT_LIMIT = 5,
    VISUAL_INVALID_ARG = 6,
};

typedef struct ReirinVisualJsResult {
    int ok;
    int error_code;
    char *json_out;
    size_t json_len;
    char *error_msg;
} ReirinVisualJsResult;

/* The returned buffer must be NUL-terminated at out_len (JS_ParseJSON needs
 * it); it is handed back through ReirinVisualFreeFn with the same length. */
typedef char *(*ReirinVisualQueryFn)(void *ctx, const char *source, const char *opts_json, size_t *out_len);
typedef void (*ReirinVisualFreeFn)(void *ctx, char *ptr, size_t len);

typedef struct {
    JSRuntime *rt;
    JSContext *ctx;
    uint64_t started_ns;
    unsigned interrupts, queries;
    int exhausted;
    int uses_shared;
    int shared_dirty;
    JSValue shared_obj;
    JSValue shared_patch;
    ReirinVisualQueryFn query_fn;
    ReirinVisualFreeFn query_free_fn;
    void *query_ctx;
} visual_runner;

/* Remove dynamic source constructors (including prototype constructor
 * chains), replace Math.random with a fixed-seed mulberry32 so replays are
 * deterministic, and provide CommonJS-style export holders. Date is never
 * installed; Promise exists only so async function objects are GC-managed,
 * and its constructor is unreachable. No job is ever run, so async work never
 * resumes. The parser stays reachable only from this C host. */
static const char bootstrap[] =
    "\"use strict\";(() => {"
    "const lock = (o, k, v) => Object.defineProperty(o, k, {value: v, writable: false, enumerable: false, configurable: false});"
    "for (const f of [function () {}, function* () {}, async function () {}, async function* () {}])"
    "lock(Object.getPrototypeOf(f), 'constructor', undefined);"
    "lock(Promise.prototype, 'constructor', undefined);"
    "lock(globalThis, 'Promise', undefined);"
    "lock(globalThis, 'eval', undefined);"
    "lock(globalThis, 'Function', undefined);"
    "const imul = Math.imul;"
    "let seed = 0x5e1f1234 | 0;"
    "lock(Math, 'random', function random() {"
    "seed = (seed + 0x6d2b79f5) | 0;"
    "let t = imul(seed ^ (seed >>> 15), 1 | seed);"
    "t = (t + imul(t ^ (t >>> 7), 61 | t)) ^ t;"
    "return ((t ^ (t >>> 14)) >>> 0) / 4294967296;"
    "});"
    "globalThis.module = {exports: {}};"
    "globalThis.exports = globalThis.module.exports;"
    "})();";

static uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return UINT64_MAX;
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

static int interrupt(JSRuntime *rt, void *opaque) {
    (void)rt;
    visual_runner *r = opaque;
    if (!r->exhausted && (++r->interrupts > INTERRUPT_LIMIT || now_ns() - r->started_ns >= COMPUTE_NS))
        r->exhausted = 1;
    return r->exhausted;
}

static ReirinVisualJsResult failure(int code, const char *message, size_t len) {
    ReirinVisualJsResult res = {0, code, NULL, 0, NULL};
    res.error_msg = malloc(len + 1);
    if (res.error_msg) {
        memcpy(res.error_msg, message, len);
        res.error_msg[len] = 0;
    }
    return res;
}

static ReirinVisualJsResult failure_str(int code, const char *message) {
    return failure(code, message, strlen(message));
}

/* Never stringify arbitrary thrown objects: toString/getters can run code.
 * Read only an Error's own data-valued message descriptor, not its accessor. */
static size_t error_message(JSContext *ctx, JSValueConst value, char *out, size_t cap) {
    JSValue text_value = JS_UNDEFINED;
    if (JS_IsError(value)) {
        JSAtom atom = JS_NewAtom(ctx, "message");
        if (atom != JS_ATOM_NULL) {
            JSPropertyDescriptor desc;
            int found = JS_GetOwnProperty(ctx, &desc, value, atom);
            JS_FreeAtom(ctx, atom);
            if (found > 0) {
                if (JS_IsString(desc.value)) text_value = JS_DupValue(ctx, desc.value);
                JS_FreeValue(ctx, desc.value);
                JS_FreeValue(ctx, desc.getter);
                JS_FreeValue(ctx, desc.setter);
            }
        }
    } else if (JS_IsString(value)) {
        text_value = JS_DupValue(ctx, value);
    }
    size_t len = 0;
    const char *text = JS_IsString(text_value) ? JS_ToCStringLen(ctx, &len, text_value) : NULL;
    JS_FreeValue(ctx, text_value);
    if (!text) {
        JS_FreeValue(ctx, JS_GetException(ctx));
        text = "visual script threw a non-Error value";
        len = strlen(text);
        if (len >= cap) len = cap - 1;
        memcpy(out, text, len);
        return len;
    }
    if (len >= cap) len = cap - 1;
    memcpy(out, text, len);
    JS_FreeCString(ctx, text);
    return len;
}

/* Classify and consume the pending exception. User code has finished, so the
 * heap budget is lifted for the host-side message read. */
static ReirinVisualJsResult exception_result(visual_runner *r, int code) {
    JSValue exception = JS_GetException(r->ctx);
    JS_SetMemoryLimit(r->rt, 0);
    ReirinVisualJsResult res;
    if (r->exhausted) {
        res = failure_str(VISUAL_TIMEOUT, "visual script compute limit exceeded (30 ms)");
    } else if (JS_IsNull(exception)) {
        /* QuickJS throws null when it cannot even allocate the error object. */
        res = failure_str(VISUAL_OOM, "visual script memory limit exceeded (8 MiB)");
    } else {
        char message[512];
        size_t len = error_message(r->ctx, exception, message, sizeof(message));
        if (JS_IsError(exception) && len == 13 && !memcmp(message, "out of memory", 13))
            res = failure_str(VISUAL_OOM, "visual script memory limit exceeded (8 MiB)");
        else
            res = failure(code, message, len);
    }
    JS_FreeValue(r->ctx, exception);
    return res;
}

static JSValue visual_query(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    visual_runner *r = JS_GetContextOpaque(ctx);
    if (!r->query_fn) return JS_ThrowTypeError(ctx, "ctx.query is unavailable");
    if (r->queries >= QUERY_LIMIT) return JS_ThrowRangeError(ctx, "ctx.query limit exceeded (32 per call)");
    if (argc < 1 || !JS_IsString(argv[0])) return JS_ThrowTypeError(ctx, "ctx.query source must be a string");
    JSValue opts;
    if (argc < 2 || JS_IsUndefined(argv[1]) || JS_IsNull(argv[1])) opts = JS_NewString(ctx, "{}");
    else if (JS_IsString(argv[1])) opts = JS_DupValue(ctx, argv[1]);
    else opts = JS_JSONStringify(ctx, argv[1], JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(opts)) return opts;
    if (!JS_IsString(opts)) {
        JS_FreeValue(ctx, opts);
        return JS_ThrowTypeError(ctx, "ctx.query opts must be JSON-serializable");
    }
    size_t source_len = 0, opts_len = 0;
    const char *source = JS_ToCStringLen(ctx, &source_len, argv[0]);
    const char *opts_json = source ? JS_ToCStringLen(ctx, &opts_len, opts) : NULL;
    JS_FreeValue(ctx, opts);
    if (!opts_json) {
        if (source) JS_FreeCString(ctx, source);
        return JS_EXCEPTION;
    }
    if (memchr(source, 0, source_len) || memchr(opts_json, 0, opts_len)) {
        JS_FreeCString(ctx, source);
        JS_FreeCString(ctx, opts_json);
        return JS_ThrowTypeError(ctx, "ctx.query arguments must not contain NUL");
    }
    r->queries++;
    size_t out_len = 0;
    uint64_t host_started = now_ns();
    char *out = r->query_fn(r->query_ctx, source, opts_json, &out_len);
    uint64_t host_finished = now_ns();
    /* Host query time does not count against the script's compute budget. */
    if (host_started != UINT64_MAX && host_finished != UINT64_MAX)
        r->started_ns += host_finished - host_started;
    JS_FreeCString(ctx, source);
    JS_FreeCString(ctx, opts_json);
    if (!out) return JS_ThrowInternalError(ctx, "ctx.query failed");
    JSValue value = JS_ParseJSON(ctx, out, out_len, "<query>");
    if (r->query_free_fn) r->query_free_fn(r->query_ctx, out, out_len);
    return value;
}

static JSValue visual_shared_getter(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    (void)argc;
    (void)argv;
    visual_runner *r = JS_GetContextOpaque(ctx);
    r->uses_shared = 1;
    return JS_DupValue(ctx, r->shared_obj);
}

static JSValue visual_get_shared(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    visual_runner *r = JS_GetContextOpaque(ctx);
    r->uses_shared = 1;
    if (argc < 1 || !JS_IsString(argv[0])) return JS_ThrowTypeError(ctx, "ctx.getShared key must be a string");
    JSAtom atom = JS_ValueToAtom(ctx, argv[0]);
    if (atom == JS_ATOM_NULL) return JS_EXCEPTION;
    JSValue val = JS_GetProperty(ctx, r->shared_obj, atom);
    JS_FreeAtom(ctx, atom);
    return val;
}

static int apply_shared_key(JSContext *ctx, visual_runner *r, JSAtom atom, JSValueConst value) {
    if (JS_IsUndefined(value)) {
        if (JS_DeleteProperty(ctx, r->shared_obj, atom, 0) < 0) return -1;
        if (JS_DefinePropertyValue(ctx, r->shared_patch, atom, JS_NULL, JS_PROP_C_W_E) < 0) return -1;
    } else {
        /* Round-trip through JSON so no non-serializable or aliased objects escape. */
        JSValue s = JS_JSONStringify(ctx, value, JS_UNDEFINED, JS_UNDEFINED);
        if (JS_IsException(s)) return -1;
        if (!JS_IsString(s)) {
            JS_FreeValue(ctx, s);
            JS_ThrowTypeError(ctx, "shared state values must be JSON-serializable");
            return -1;
        }
        size_t slen = 0;
        const char *cstr = JS_ToCStringLen(ctx, &slen, s);
        if (!cstr) {
            JS_FreeValue(ctx, s);
            return -1;
        }
        JSValue cloned1 = JS_ParseJSON(ctx, cstr, slen, "<shared>");
        JSValue cloned2 = JS_IsException(cloned1) ? JS_EXCEPTION : JS_ParseJSON(ctx, cstr, slen, "<shared>");
        JS_FreeCString(ctx, cstr);
        JS_FreeValue(ctx, s);
        if (JS_IsException(cloned1) || JS_IsException(cloned2)) {
            JS_FreeValue(ctx, cloned1);
            JS_FreeValue(ctx, cloned2);
            return -1;
        }
        if (JS_DefinePropertyValue(ctx, r->shared_obj, atom, cloned1, JS_PROP_C_W_E) < 0) {
            JS_FreeValue(ctx, cloned2);
            return -1;
        }
        if (JS_DefinePropertyValue(ctx, r->shared_patch, atom, cloned2, JS_PROP_C_W_E) < 0) {
            return -1;
        }
    }
    r->uses_shared = 1;
    r->shared_dirty = 1;
    return 0;
}

static JSValue visual_set_shared(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    visual_runner *r = JS_GetContextOpaque(ctx);
    if (argc < 2 || !JS_IsString(argv[0])) return JS_ThrowTypeError(ctx, "ctx.setShared(key, value) requires a string key");
    JSAtom atom = JS_ValueToAtom(ctx, argv[0]);
    if (atom == JS_ATOM_NULL) return JS_EXCEPTION;
    int rc = apply_shared_key(ctx, r, atom, argv[1]);
    JS_FreeAtom(ctx, atom);
    if (rc < 0) return JS_EXCEPTION;
    return JS_UNDEFINED;
}

static JSValue visual_patch_shared(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    visual_runner *r = JS_GetContextOpaque(ctx);
    if (argc < 1 || !JS_IsObject(argv[0]) || JS_IsArray(argv[0]))
        return JS_ThrowTypeError(ctx, "ctx.patchShared(obj) requires a plain object");
    JSPropertyEnum *props = NULL;
    uint32_t prop_count = 0;
    if (JS_GetOwnPropertyNames(ctx, &props, &prop_count, argv[0], JS_GPN_STRING_MASK | JS_GPN_ENUM_ONLY) < 0)
        return JS_EXCEPTION;
    for (uint32_t i = 0; i < prop_count; i++) {
        JSValue val = JS_GetProperty(ctx, argv[0], props[i].atom);
        if (JS_IsException(val)) {
            JS_FreePropertyEnum(ctx, props, prop_count);
            return JS_EXCEPTION;
        }
        int rc = apply_shared_key(ctx, r, props[i].atom, val);
        JS_FreeValue(ctx, val);
        if (rc < 0) {
            JS_FreePropertyEnum(ctx, props, prop_count);
            return JS_EXCEPTION;
        }
    }
    JS_FreePropertyEnum(ctx, props, prop_count);
    return JS_UNDEFINED;
}

/* ES module syntax is not parsed. Rewrite statement-leading `export` in place
 * with same-length text so diagnostics keep their line and column. */
static void strip_exports(char *text, size_t len) {
    size_t i = 0;
    while (i < len) {
        while (i < len && (text[i] == ' ' || text[i] == '\t')) i++;
        if (len - i >= 7 && !memcmp(text + i, "export", 6) && (text[i + 6] == ' ' || text[i + 6] == '\t')) {
            if (len - i >= 15 && !memcmp(text + i + 7, "default", 7) &&
                (text[i + 14] == ' ' || text[i + 14] == '\t' || text[i + 14] == '\n'))
                memcpy(text + i, "module.exports=", 15);
            else
                memset(text + i, ' ', 6);
        }
        while (i < len && text[i] != '\n') i++;
        i++;
    }
}

/* JS_ParseJSON needs a NUL-terminated buffer; empty input means `fallback`. */
static JSValue parse_json(JSContext *ctx, const char *json, size_t len, const char *fallback) {
    if (!json || len == 0) {
        json = fallback;
        len = strlen(fallback);
    }
    char *copy = malloc(len + 1);
    if (!copy) return JS_ThrowOutOfMemory(ctx);
    memcpy(copy, json, len);
    copy[len] = 0;
    JSValue value = JS_ParseJSON(ctx, copy, len, "<input>");
    free(copy);
    return value;
}

static JSValue lookup(JSContext *ctx, JSValueConst holder, const char *name) {
    if (!JS_IsObject(holder)) return JS_UNDEFINED;
    JSValue fn = JS_GetPropertyStr(ctx, holder, name);
    if (JS_IsException(fn) || JS_IsFunction(ctx, fn)) return fn;
    JS_FreeValue(ctx, fn);
    return JS_UNDEFINED;
}

/* Precedence: module.exports, then the script's completion value (a returned
 * object), then top-level global bindings. */
static JSValue resolve(JSContext *ctx, JSValueConst exports, JSValueConst completion,
                       JSValueConst global, const char *name) {
    JSValueConst holders[] = {exports, completion, global};
    for (size_t i = 0; i < sizeof(holders) / sizeof(holders[0]); ++i) {
        JSValue fn = lookup(ctx, holders[i], name);
        if (!JS_IsUndefined(fn)) return fn;
    }
    return JS_UNDEFINED;
}

/* mode 0: init+view; mode 1: reduce+view; mode 2: view only.
 * Returns {"state":..,"scene":..} (plus optional "shared_patch" / "uses_shared"). */
ReirinVisualJsResult reirin_visual_js_eval_ex(
    const char *source, size_t source_len,
    int mode,
    const char *state_json, size_t state_len,
    const char *event_json, size_t event_len,
    const char *shared_json, size_t shared_len,
    ReirinVisualQueryFn query_fn,
    ReirinVisualFreeFn query_free_fn,
    void *query_ctx) {
    if (!source || source_len > MAX_SOURCE_BYTES)
        return failure_str(VISUAL_INVALID_ARG, "visual script source exceeds 64 KiB");
    if (mode != 0 && mode != 1 && mode != 2) return failure_str(VISUAL_INVALID_ARG, "unknown visual eval mode");

    visual_runner r = {0};
    r.shared_obj = JS_UNDEFINED;
    r.shared_patch = JS_UNDEFINED;
    r.query_fn = query_fn;
    r.query_free_fn = query_free_fn;
    r.query_ctx = query_ctx;
    ReirinVisualJsResult res = {0, 0, NULL, 0, NULL};
    JSValue global = JS_UNDEFINED, module = JS_UNDEFINED, exports = JS_UNDEFINED;
    JSValue completion = JS_UNDEFINED, ctx_obj = JS_UNDEFINED, fn = JS_UNDEFINED;
    JSValue state = JS_UNDEFINED, event = JS_UNDEFINED, scene = JS_UNDEFINED, out = JS_UNDEFINED;
    JSValue encoded = JS_UNDEFINED;
    char *text = NULL;

    r.rt = JS_NewRuntime();
    if (!r.rt) return failure_str(VISUAL_OOM, "visual sandbox runtime allocation failed");
    JS_SetMemoryLimit(r.rt, HEAP_LIMIT);
    JS_SetMaxStackSize(r.rt, STACK_LIMIT);
    JS_SetCanBlock(r.rt, false);
    r.ctx = JS_NewContextRaw(r.rt);
    if (!r.ctx) {
        JS_FreeRuntime(r.rt);
        return failure_str(VISUAL_OOM, "visual sandbox context allocation failed");
    }
    JSContext *ctx = r.ctx;
    JS_SetContextOpaque(ctx, &r);
    if (JS_AddIntrinsicBaseObjects(ctx) || JS_AddIntrinsicEval(ctx) || JS_AddIntrinsicJSON(ctx) ||
        JS_AddIntrinsicMapSet(ctx) || JS_AddIntrinsicRegExp(ctx) || JS_AddIntrinsicPromise(ctx)) {
        res = failure_str(VISUAL_OOM, "visual sandbox setup failed");
        goto done;
    }
    r.started_ns = now_ns();
    JS_SetInterruptHandler(r.rt, interrupt, &r);

    JSValue setup = JS_Eval(ctx, bootstrap, sizeof(bootstrap) - 1, "<visual-bootstrap>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(setup)) {
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    JS_FreeValue(ctx, setup);

    r.shared_obj = parse_json(ctx, shared_json, shared_len, "{}");
    if (JS_IsException(r.shared_obj) || !JS_IsObject(r.shared_obj)) {
        JS_FreeValue(ctx, r.shared_obj);
        r.shared_obj = JS_NewObject(ctx);
    }
    r.shared_patch = JS_NewObjectProto(ctx, JS_NULL);
    if (JS_IsException(r.shared_obj) || JS_IsException(r.shared_patch)) {
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }

    ctx_obj = JS_NewObjectProto(ctx, JS_NULL);
    if (JS_IsException(ctx_obj) ||
        JS_DefinePropertyValueStr(ctx, ctx_obj, "query", JS_NewCFunction(ctx, visual_query, "query", 2),
                                  JS_PROP_ENUMERABLE) < 0 ||
        JS_DefinePropertyValueStr(ctx, ctx_obj, "getShared", JS_NewCFunction(ctx, visual_get_shared, "getShared", 1),
                                  JS_PROP_ENUMERABLE) < 0 ||
        JS_DefinePropertyValueStr(ctx, ctx_obj, "setShared", JS_NewCFunction(ctx, visual_set_shared, "setShared", 2),
                                  JS_PROP_ENUMERABLE) < 0 ||
        JS_DefinePropertyValueStr(ctx, ctx_obj, "patchShared", JS_NewCFunction(ctx, visual_patch_shared, "patchShared", 1),
                                  JS_PROP_ENUMERABLE) < 0) {
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    {
        JSAtom shared_atom = JS_NewAtom(ctx, "shared");
        if (shared_atom == JS_ATOM_NULL) {
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
        JSValue getter = JS_NewCFunction(ctx, visual_shared_getter, "get shared", 0);
        int def_rc = JS_DefinePropertyGetSet(ctx, ctx_obj, shared_atom, getter, JS_UNDEFINED, JS_PROP_ENUMERABLE);
        JS_FreeAtom(ctx, shared_atom);
        if (def_rc < 0) {
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
    }
    if (JS_FreezeObject(ctx, ctx_obj) < 0) {
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }

    text = malloc(source_len + 1);
    if (!text) {
        res = failure_str(VISUAL_OOM, "visual script source copy failed");
        goto done;
    }
    memcpy(text, source, source_len);
    text[source_len] = 0;
    strip_exports(text, source_len);
    JSValue compiled = JS_Eval(ctx, text, source_len, "<visual>",
                               JS_EVAL_TYPE_GLOBAL | JS_EVAL_FLAG_STRICT | JS_EVAL_FLAG_COMPILE_ONLY);
    if (JS_IsException(compiled)) {
        res = exception_result(&r, VISUAL_SYNTAX);
        goto done;
    }
    completion = JS_EvalFunction(ctx, compiled);
    if (JS_IsException(completion)) {
        completion = JS_UNDEFINED;
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }

    global = JS_GetGlobalObject(ctx);
    module = JS_GetPropertyStr(ctx, global, "module");
    if (JS_IsException(module)) {
        module = JS_UNDEFINED;
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    if (JS_IsObject(module)) {
        exports = JS_GetPropertyStr(ctx, module, "exports");
        if (JS_IsException(exports)) {
            exports = JS_UNDEFINED;
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
    }

    if (mode == 0) {
        fn = resolve(ctx, exports, completion, global, "init");
        if (JS_IsException(fn)) {
            fn = JS_UNDEFINED;
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
        if (JS_IsFunction(ctx, fn)) {
            state = JS_Call(ctx, fn, JS_UNDEFINED, 1, (JSValueConst *)&ctx_obj);
            if (JS_IsException(state)) {
                state = JS_UNDEFINED;
                res = exception_result(&r, VISUAL_RUNTIME);
                goto done;
            }
        }
        if (JS_IsUndefined(state)) {
            state = parse_json(ctx, state_json, state_len, "{}");
            if (JS_IsException(state)) {
                state = JS_UNDEFINED;
                res = exception_result(&r, VISUAL_INVALID_ARG);
                goto done;
            }
        }
    } else if (mode == 2) {
        state = parse_json(ctx, state_json, state_len, "{}");
        if (JS_IsException(state)) {
            state = JS_UNDEFINED;
            res = exception_result(&r, VISUAL_INVALID_ARG);
            goto done;
        }
    } else {
        state = parse_json(ctx, state_json, state_len, "{}");
        if (JS_IsException(state)) {
            state = JS_UNDEFINED;
            res = exception_result(&r, VISUAL_INVALID_ARG);
            goto done;
        }
        event = parse_json(ctx, event_json, event_len, "null");
        if (JS_IsException(event)) {
            event = JS_UNDEFINED;
            res = exception_result(&r, VISUAL_INVALID_ARG);
            goto done;
        }
        fn = resolve(ctx, exports, completion, global, "reduce");
        if (JS_IsException(fn)) {
            fn = JS_UNDEFINED;
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
        if (JS_IsFunction(ctx, fn)) {
            JSValueConst args[] = {state, event, ctx_obj};
            JSValue next = JS_Call(ctx, fn, JS_UNDEFINED, 3, args);
            if (JS_IsException(next)) {
                res = exception_result(&r, VISUAL_RUNTIME);
                goto done;
            }
            /* A reducer that mutates in place and returns nothing keeps state. */
            if (JS_IsUndefined(next)) {
                JS_FreeValue(ctx, next);
            } else {
                JS_FreeValue(ctx, state);
                state = next;
            }
        }
    }
    JS_FreeValue(ctx, fn);

    fn = resolve(ctx, exports, completion, global, "view");
    if (JS_IsException(fn)) {
        fn = JS_UNDEFINED;
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    if (!JS_IsFunction(ctx, fn)) {
        res = failure_str(VISUAL_RUNTIME, "visual script must define view(state, ctx)");
        goto done;
    }
    JSValueConst view_args[] = {state, ctx_obj};
    scene = JS_Call(ctx, fn, JS_UNDEFINED, 2, view_args);
    if (JS_IsException(scene)) {
        scene = JS_UNDEFINED;
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }

    /* Null prototype: an inherited toJSON cannot reshape the envelope. */
    out = JS_NewObjectProto(ctx, JS_NULL);
    if (JS_IsException(out) ||
        JS_DefinePropertyValueStr(ctx, out, "state",
                                  JS_IsUndefined(state) ? JS_NULL : JS_DupValue(ctx, state), JS_PROP_C_W_E) < 0 ||
        JS_DefinePropertyValueStr(ctx, out, "scene",
                                  JS_IsUndefined(scene) ? JS_NULL : JS_DupValue(ctx, scene), JS_PROP_C_W_E) < 0) {
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    if (r.uses_shared) {
        if (JS_DefinePropertyValueStr(ctx, out, "uses_shared", JS_TRUE, JS_PROP_C_W_E) < 0) {
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
    }
    if (r.shared_dirty) {
        if (JS_DefinePropertyValueStr(ctx, out, "shared_patch", JS_DupValue(ctx, r.shared_patch), JS_PROP_C_W_E) < 0) {
            res = exception_result(&r, VISUAL_RUNTIME);
            goto done;
        }
    }
    encoded = JS_JSONStringify(ctx, out, JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(encoded)) {
        encoded = JS_UNDEFINED;
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    size_t len = 0;
    const char *json = JS_ToCStringLen(ctx, &len, encoded);
    if (!json) {
        res = exception_result(&r, VISUAL_RUNTIME);
        goto done;
    }
    if (len > MAX_OUTPUT_BYTES) {
        JS_FreeCString(ctx, json);
        res = failure_str(VISUAL_OUTPUT_LIMIT, "visual script output exceeds 2 MiB");
        goto done;
    }
    res.json_out = malloc(len + 1);
    if (!res.json_out) {
        JS_FreeCString(ctx, json);
        res = failure_str(VISUAL_OOM, "visual script output copy failed");
        goto done;
    }
    memcpy(res.json_out, json, len);
    res.json_out[len] = 0;
    res.json_len = len;
    res.ok = 1;
    JS_FreeCString(ctx, json);

done:
    JS_FreeValue(ctx, r.shared_patch);
    JS_FreeValue(ctx, r.shared_obj);
    JS_FreeValue(ctx, encoded);
    JS_FreeValue(ctx, out);
    JS_FreeValue(ctx, scene);
    JS_FreeValue(ctx, event);
    JS_FreeValue(ctx, state);
    JS_FreeValue(ctx, fn);
    JS_FreeValue(ctx, ctx_obj);
    JS_FreeValue(ctx, completion);
    JS_FreeValue(ctx, exports);
    JS_FreeValue(ctx, module);
    JS_FreeValue(ctx, global);
    JS_FreeContext(ctx);
    JS_FreeRuntime(r.rt);
    free(text);
    return res;
}

ReirinVisualJsResult reirin_visual_js_eval(
    const char *source, size_t source_len,
    int mode,
    const char *state_json, size_t state_len,
    const char *event_json, size_t event_len,
    ReirinVisualQueryFn query_fn,
    ReirinVisualFreeFn query_free_fn,
    void *query_ctx) {
    return reirin_visual_js_eval_ex(
        source, source_len, mode,
        state_json, state_len,
        event_json, event_len,
        "{}", 2,
        query_fn, query_free_fn, query_ctx);
}

void reirin_visual_js_result_free(ReirinVisualJsResult *res) {
    if (!res) return;
    free(res->json_out);
    free(res->error_msg);
    res->json_out = NULL;
    res->error_msg = NULL;
    res->json_len = 0;
}
