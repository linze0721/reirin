/* MicroPython's complete mutable context is per worker. Only computation and
 * the tool and LLM preludes are exposed; imports and dynamic compilation are not capabilities. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>
#include <time.h>
#include <setjmp.h>
#include "py/compile.h"
#include "py/runtime.h"
#include "py/gc.h"
#include "py/cstack.h"
#include "py/mphal.h"
#include "py/objlist.h"
#include "py/objtuple.h"
#include "py/objstr.h"
#include "py/objexcept.h"
#include "py/builtin.h"
#include "shared/runtime/gchelper.h"
/* The decoder needs an in-memory stream, not the IO module or open builtin. */
#undef MICROPY_PY_IO
#define MICROPY_PY_IO (1)
#include "py/objstringio.c"
#undef MICROPY_PY_IO
#define MICROPY_PY_IO (0)
/* The JSON decoder is host-only. All imports, including json, are denied. */
#include "extmod/modjson.c"

#define SOURCE_LIMIT (64 * 1024)
#define INITIAL_HEAP (512 * 1024)
#define HEAP_LIMIT (64 * 1024 * 1024)
#define HEAP_CHUNKS_MAX 32
#define LOG_LIMIT (64 * 1024)
#define RESULT_LIMIT (256 * 1024)
#define CALL_LIMIT 64
#define BATCH_LIMIT 16
#define COMPUTE_NS UINT64_C(1000000000)
#define STEP_LIMIT UINT64_C(2000000)
#define JSON_DEPTH 64

/* Past LOG_LIMIT logs keep a prefix ending in this marker; the action continues. */
static const char log_marker[] = "\n[logs truncated at 64 KiB]\n";
#define LOG_MARKER_LEN (sizeof(log_marker) - 1)

/* Rule ids in py/parse.c order: rules with a compile function, the constant
 * object node, then rules without one. */
enum {
#define DEF_RULE(rule, comp, kind, ...) RULE_##rule,
#define DEF_RULE_NC(rule, kind, ...)
#include "py/grammar.h"
#undef DEF_RULE
#undef DEF_RULE_NC
    RULE_const_object,
#define DEF_RULE(rule, comp, kind, ...)
#define DEF_RULE_NC(rule, kind, ...) RULE_##rule,
#include "py/grammar.h"
#undef DEF_RULE
#undef DEF_RULE_NC
};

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
typedef struct { const char *ptr; size_t len; } action_reply;
typedef struct { void *ptr; size_t size; } heap_chunk;
typedef int (*cancel_fn)(void *);
typedef int (*request_fn)(void *, const action_view *, action_reply **);
typedef struct {
    mp_state_ctx_t context;
    jmp_buf abort;
    cancel_fn cancelled;
    request_fn request;
    void *opaque;
    heap_chunk heap_chunks[HEAP_CHUNKS_MAX];
    size_t heap_chunk_count, heap_total;
    uint64_t entered_ns, spent_ns, steps;
    unsigned calls;
    size_t queued;
    action_request requests[BATCH_LIMIT];
    char names[BATCH_LIMIT][256];
    char *arguments[BATCH_LIMIT];
    int failed;
    int lost, initialized, active;
    char *source; size_t source_len;
    char *inputs; size_t inputs_len;
    /* Arguments are serialized into scratch first: resolving a dependency
     * may flush the old batch in the middle of this serialization. */
    char *args; size_t args_len, args_cap;
    char *result; size_t result_len, result_cap;
    char *logs; size_t logs_len, logs_cap; int logs_truncated;
    char message[1024]; size_t message_len;
} action_runner;
static _Thread_local action_runner *current;
MP_REGISTER_ROOT_POINTER(mp_obj_t reirin_pending[16]);

mp_state_ctx_t *reirin_py_context(void) { return &current->context; }

static uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return UINT64_MAX;
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + ts.tv_nsec;
}

static void fail(action_runner *r, const char *message) {
    if (r->failed) return;
    r->failed = 1;
    size_t len = strlen(message);
    if (len >= sizeof(r->message)) len = sizeof(r->message) - 1;
    memcpy(r->message, message, len);
    r->message[len] = 0;
    r->message_len = len;
}

static _Noreturn void stop(action_runner *r, const char *message) {
    fail(r, message);
    /* Hooks run only at VM safe points or before a host operation mutates
     * engine bookkeeping. Restore the action boundary after this transfer. */
    longjmp(r->abort, 1);
}

void reirin_py_check(void) {
    action_runner *r = current;
    if (!r->active) return;
    if (r->failed) longjmp(r->abort, 1);
    if (r->cancelled(r->opaque)) stop(r, "Python action cancelled");
    if (++r->steps > STEP_LIMIT || r->spent_ns >= COMPUTE_NS ||
        (r->entered_ns && now_ns() - r->entered_ns >= COMPUTE_NS - r->spent_ns))
        stop(r, "Python compute limit exceeded");
}

static void clear_arguments(action_runner *r) {
    for (size_t i = 0; i < BATCH_LIMIT; ++i) {
        free(r->arguments[i]);
        r->arguments[i] = NULL;
    }
}

static void ensure_buf(action_runner *r, char **buf, size_t *cap, size_t needed, size_t max_cap) {
    if (needed <= *cap) return;
    size_t next = *cap ? *cap : 256;
    while (next < needed) next = next > max_cap / 2 ? max_cap : next * 2;
    char *grown = realloc(*buf, next + 1);
    if (!grown) {
        r->lost = 1;
        stop(r, "MemoryError: Python host allocation failed");
    }
    *buf = grown;
    *cap = next;
}

static action_view view_of(action_runner *r) {
    return (action_view){r->requests, r->queued,
        r->result ? r->result : "", r->result_len,
        r->logs ? r->logs : "", r->logs_len,
        r->message, r->message_len};
}

typedef struct {
    mp_obj_base_t base;
    mp_obj_t value;
    int poisoned;
} tool_result;
static const mp_obj_type_t tool_result_type;

static void flush(action_runner *r) {
    if (!r->queued) return;
    reirin_py_check();
    r->spent_ns += now_ns() - r->entered_ns;
    r->entered_ns = 0;
    action_view view = view_of(r);
    size_t count = r->queued;
    /* Presented calls are no longer unsent, including on cancellation. */
    r->queued = 0;
    action_reply *replies;
    int accepted = r->request(r->opaque, &view, &replies);
    clear_arguments(r);
    if (!accepted) stop(r, "Python action cancelled");
    r->entered_ns = now_ns();
    reirin_py_check();
    /* Executed results must never be retried or observed half-decoded: a
     * decoding exception (e.g. MemoryError on a full heap) ends the action. */
    nlr_buf_t nlr;
    if (nlr_push(&nlr) == 0) {
        for (size_t i = 0; i < count; ++i) {
            tool_result *handle = MP_OBJ_TO_PTR(MP_STATE_VM(reirin_pending)[i]);
            handle->value = mod_json_loads(mp_obj_new_str(replies[i].ptr, replies[i].len));
            MP_STATE_VM(reirin_pending)[i] = MP_OBJ_NULL;
        }
        nlr_pop();
    } else {
        char message[96];
        snprintf(message, sizeof(message), "Python action failed decoding tool results: %s",
            mp_obj_get_type_str((mp_obj_t)nlr.ret_val));
        stop(r, message);
    }
}

static mp_obj_t force(mp_obj_t value) {
    if (mp_obj_is_type(value, &tool_result_type)) {
        tool_result *handle = MP_OBJ_TO_PTR(value);
        if (handle->poisoned)
            mp_raise_ValueError(MP_ERROR_TEXT("tool call was not executed: its action failed"));
        if (handle->value == MP_OBJ_NULL) flush(current);
        /* An issued handle is either queued (flushed above) or resolved. */
        if (handle->value == MP_OBJ_NULL) stop(current, "Python action internal error: unresolved tool result");
        return handle->value;
    }
    return value;
}

static void result_print(const mp_print_t *print, mp_obj_t self, mp_print_kind_t kind) {
    mp_obj_print_helper(print, force(self), kind);
}
static mp_obj_t result_unary(mp_unary_op_t op, mp_obj_t self) {
    return mp_unary_op(op, force(self));
}
static mp_obj_t result_binary(mp_binary_op_t op, mp_obj_t self, mp_obj_t other) {
    return mp_binary_op(op, force(self), force(other));
}
static mp_obj_t result_subscr(mp_obj_t self, mp_obj_t index, mp_obj_t value) {
    return mp_obj_subscr(force(self), index, value);
}
static mp_obj_t result_iter(mp_obj_t self, mp_obj_iter_buf_t *buffer) {
    return mp_getiter(force(self), buffer);
}
static void result_attr(mp_obj_t self, qstr attr, mp_obj_t *dest) {
    if (dest[0] == MP_OBJ_NULL) mp_load_method_maybe(force(self), attr, dest);
}
static MP_DEFINE_CONST_OBJ_TYPE(
    tool_result_type, MP_QSTR_ToolResult,
    MP_TYPE_FLAG_ITER_IS_GETITER | MP_TYPE_FLAG_EQ_NOT_REFLEXIVE | MP_TYPE_FLAG_EQ_CHECKS_OTHER_TYPE,
    print, result_print,
    unary_op, result_unary,
    binary_op, result_binary,
    subscr, result_subscr,
    iter, result_iter,
    attr, result_attr
    );

typedef struct {
    action_runner *runner;
    char *fixed;
    char **buf;
    size_t *cap_ptr;
    size_t base, len, max_len;
    /* NULL limit truncates silently at max_len and sets overflow instead. */
    const char *limit;
    int overflow;
} output_buffer;

static void append(void *opaque, const char *text, size_t len) {
    output_buffer *out = opaque;
    if (len > out->max_len - out->len) {
        if (out->limit) stop(out->runner, out->limit);
        size_t avail = out->max_len - out->len;
        if (avail) {
            if (out->buf) {
                ensure_buf(out->runner, out->buf, out->cap_ptr, out->base + out->len + avail, out->base + out->max_len);
                memcpy((*out->buf) + out->base + out->len, text, avail);
            } else if (out->fixed) {
                memcpy(out->fixed + out->base + out->len, text, avail);
            }
            out->len = out->max_len;
        }
        out->overflow = 1;
        return;
    }
    if (len) {
        if (out->buf) {
            ensure_buf(out->runner, out->buf, out->cap_ptr, out->base + out->len + len, out->base + out->max_len);
            memcpy((*out->buf) + out->base + out->len, text, len);
        } else if (out->fixed) {
            memcpy(out->fixed + out->base + out->len, text, len);
        }
        out->len += len;
    }
}

/* MicroPython permits surrogate code points in str; JSON host consumers need
 * strict Unicode scalars, not raw surrogate UTF-8 or malformed byte sequences. */
static int valid_utf8(const unsigned char *text, size_t len) {
    for (size_t i = 0; i < len;) {
        unsigned char first = text[i];
        if (first < 0x80) { ++i; continue; }
        size_t width = first >= 0xc2 && first <= 0xdf ? 2 :
            first >= 0xe0 && first <= 0xef ? 3 : first >= 0xf0 && first <= 0xf4 ? 4 : 0;
        if (!width || width > len - i) goto invalid;
        for (size_t j = 1; j < width; ++j)
            if ((text[i + j] & 0xc0) != 0x80) goto invalid;
        unsigned char second = text[i + 1];
        if ((first == 0xe0 && second < 0xa0) || (first == 0xed && second >= 0xa0) ||
            (first == 0xf0 && second < 0x90) || (first == 0xf4 && second >= 0x90)) goto invalid;
        i += width;
    }
    return 1;
invalid:
    return 0;
}

static void validate_utf8(const unsigned char *text, size_t len) {
    if (!valid_utf8(text, len))
        mp_raise_ValueError(MP_ERROR_TEXT("strings require valid Unicode scalars"));
}

static void json_string(mp_obj_t value, const mp_print_t *print) {
    size_t len;
    const unsigned char *text = (const unsigned char *)mp_obj_str_get_data(value, &len);
    validate_utf8(text, len);
    mp_obj_print_helper(print, value, PRINT_JSON);
}

static void json_encode(mp_obj_t value, const mp_print_t *print,
                        mp_obj_t *ancestors, unsigned depth) {
    reirin_py_check();
    if (depth >= JSON_DEPTH) mp_raise_ValueError(MP_ERROR_TEXT("JSON nesting limit exceeded"));
    value = force(value);
    if (mp_obj_is_str(value)) {
        json_string(value, print);
        return;
    }
    if (value == mp_const_none || value == mp_const_true || value == mp_const_false ||
        mp_obj_is_int(value)) {
        mp_obj_print_helper(print, value, PRINT_JSON);
        return;
    }
    if (mp_obj_is_float(value)) {
        if (!isfinite(mp_obj_float_get(value))) mp_raise_ValueError(MP_ERROR_TEXT("JSON requires a finite float"));
        mp_obj_print_helper(print, value, PRINT_JSON);
        return;
    }
    int dict = mp_obj_is_type(value, &mp_type_dict);
    int list = mp_obj_is_type(value, &mp_type_list);
    int tuple = mp_obj_is_type(value, &mp_type_tuple);
    if (!dict && !list && !tuple) mp_raise_TypeError(MP_ERROR_TEXT("unsupported JSON value"));
    for (unsigned i = 0; i < depth; ++i)
        if (ancestors[i] == value) mp_raise_ValueError(MP_ERROR_TEXT("cyclic JSON value"));
    ancestors[depth] = value;
    mp_print_str(print, dict ? "{" : "[");
    if (dict) {
        mp_obj_dict_t *obj = MP_OBJ_TO_PTR(value);
        int first = 1;
        for (size_t i = 0; i < obj->map.alloc; ++i) {
            if (!mp_map_slot_is_filled(&obj->map, i)) continue;
            mp_map_elem_t *item = &obj->map.table[i];
            if (!mp_obj_is_str(item->key)) mp_raise_TypeError(MP_ERROR_TEXT("JSON dict keys must be strings"));
            if (!first) mp_print_str(print, ",");
            first = 0;
            json_string(item->key, print);
            mp_print_str(print, ":");
            json_encode(item->value, print, ancestors, depth + 1);
        }
    } else {
        size_t len; mp_obj_t *items;
        mp_obj_get_array(value, &len, &items);
        for (size_t i = 0; i < len; ++i) {
            if (i) mp_print_str(print, ",");
            json_encode(items[i], print, ancestors, depth + 1);
        }
    }
    mp_print_str(print, dict ? "}" : "]");
}

static size_t encode(action_runner *r, mp_obj_t value, char **buf, size_t *cap,
                     size_t max_len, const char *limit) {
    output_buffer out = {r, NULL, buf, cap, 0, 0, max_len, limit, 0};
    mp_print_t print = {&out, append};
    mp_obj_t ancestors[JSON_DEPTH];
    json_encode(value, &print, ancestors, 0);
    return out.len;
}

static mp_obj_t tool_call(mp_obj_t name, mp_obj_t args) {
    action_runner *r = current;
    reirin_py_check();
    args = force(args);
    if (!mp_obj_is_str(name) || !mp_obj_is_type(args, &mp_type_dict))
        mp_raise_TypeError(MP_ERROR_TEXT("tools.call requires a name and arguments dict"));
    size_t name_len;
    const char *text = mp_obj_str_get_data(name, &name_len);
    if (!name_len || name_len >= 256 || memchr(text, 0, name_len))
        mp_raise_ValueError(MP_ERROR_TEXT("invalid tool name"));
    validate_utf8((const unsigned char *)text, name_len);
    if (r->calls >= CALL_LIMIT) stop(r, "Python tool call limit exceeded");
    if (r->queued == BATCH_LIMIT) flush(r);
    r->args_len = encode(r, args, &r->args, &r->args_cap, RESULT_LIMIT, "Python output limit exceeded");
    char *arg_buf = malloc(r->args_len + 1);
    if (!arg_buf) {
        r->lost = 1;
        stop(r, "MemoryError: Python host allocation failed");
    }
    if (r->args_len) memcpy(arg_buf, r->args, r->args_len);
    arg_buf[r->args_len] = 0;
    size_t i = r->queued;
    free(r->arguments[i]);
    r->arguments[i] = arg_buf;
    tool_result *handle = mp_obj_malloc(tool_result, &tool_result_type);
    handle->value = MP_OBJ_NULL;
    handle->poisoned = 0;
    memcpy(r->names[i], text, name_len);
    r->requests[i] = (action_request){r->names[i], name_len, r->arguments[i], r->args_len};
    MP_STATE_VM(reirin_pending)[i] = MP_OBJ_FROM_PTR(handle);
    ++r->queued;
    ++r->calls;
    return MP_OBJ_FROM_PTR(handle);
}
static MP_DEFINE_CONST_FUN_OBJ_2(tool_call_obj, tool_call);

static mp_obj_t remaining_calls(void) {
    return MP_OBJ_NEW_SMALL_INT(CALL_LIMIT - current->calls);
}
static MP_DEFINE_CONST_FUN_OBJ_0(remaining_calls_obj, remaining_calls);

/* Logs are best effort: once full, cut at a UTF-8 boundary and end with the
 * marker within LOG_LIMIT. Later bytes in this action are dropped. */
static void truncate_logs(action_runner *r) {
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

static void log_bytes(action_runner *r, const char *text, size_t len) {
    if (r->logs_truncated || !len) return;
    size_t room = LOG_LIMIT - r->logs_len;
    size_t copy = len < room ? len : room;
    if (copy) {
        ensure_buf(r, &r->logs, &r->logs_cap, r->logs_len + copy, LOG_LIMIT);
        memcpy(r->logs + r->logs_len, text, copy);
    }
    if (len <= room) r->logs_len += len;
    else truncate_logs(r);
}

/* Values still encode after truncation, so JSON validation and forcing are
 * unchanged. Bytes commit only after the whole value encoded. */
static void log_value(action_runner *r, mp_obj_t value) {
    output_buffer out = r->logs_truncated
        ? (output_buffer){r, NULL, NULL, NULL, LOG_LIMIT, 0, 0, NULL, 0}
        : (output_buffer){r, NULL, &r->logs, &r->logs_cap, r->logs_len, 0, LOG_LIMIT - r->logs_len, NULL, 0};
    mp_print_t print = {&out, append};
    mp_obj_t ancestors[JSON_DEPTH];
    json_encode(value, &print, ancestors, 0);
    if (r->logs_truncated) return;
    r->logs_len += out.len;
    if (out.overflow) truncate_logs(r);
}

static mp_obj_t action_print(size_t argc, const mp_obj_t *argv) {
    action_runner *r = current;
    reirin_py_check();
    for (size_t i = 0; i < argc; ++i) {
        if (i) log_bytes(r, " ", 1);
        if (mp_obj_is_str(argv[i])) {
            size_t len; const char *text = mp_obj_str_get_data(argv[i], &len);
            validate_utf8((const unsigned char *)text, len);
            log_bytes(r, text, len);
        } else {
            log_value(r, argv[i]);
        }
    }
    log_bytes(r, "\n", 1);
    return mp_const_none;
}
static MP_DEFINE_CONST_FUN_OBJ_VAR(action_print_obj, 0, action_print);

mp_obj_t reirin_py_load_global_real(qstr name);
mp_obj_t mp_load_global(qstr name) {
    if (name == MP_QSTR___import__)
        mp_raise_msg(&mp_type_NameError, MP_ERROR_TEXT("name '__import__' is not defined"));
    return reirin_py_load_global_real(name);
}

mp_obj_t mp_builtin___import__(size_t n_args, const mp_obj_t *args) {
    (void)n_args; (void)args;
    mp_raise_msg(&mp_type_ImportError, MP_ERROR_TEXT("imports are disabled"));
}
MP_DEFINE_CONST_FUN_OBJ_VAR_BETWEEN(mp_builtin___import___obj, 1, 5, mp_builtin___import__);

void gc_collect(void) {
    reirin_py_check();
    gc_collect_start();
    gc_helper_collect_regs_and_stack();
    gc_collect_end();
}
size_t gc_get_max_new_split(void) {
    action_runner *r = current;
    if (!r || r->heap_chunk_count >= HEAP_CHUNKS_MAX || r->heap_total >= HEAP_LIMIT) return 0;
    return HEAP_LIMIT - r->heap_total;
}
void *reirin_py_alloc_heap(size_t size) {
    action_runner *r = current;
    if (!r || !size || r->heap_chunk_count >= HEAP_CHUNKS_MAX ||
        r->heap_total >= HEAP_LIMIT || size > HEAP_LIMIT - r->heap_total)
        return NULL;
    void *ptr = malloc(size);
    if (!ptr) return NULL;
    r->heap_chunks[r->heap_chunk_count].ptr = ptr;
    r->heap_chunks[r->heap_chunk_count].size = size;
    ++r->heap_chunk_count;
    r->heap_total += size;
    return ptr;
}
void reirin_py_free_heap(void *ptr) {
    action_runner *r = current;
    if (!r || !ptr) return;
    /* MicroPython v1.27.0 gc_sweep_free_blocks checks last_used_block == 0 without
     * checking whether block 0 itself is live (AT_HEAD). Retain such chunks until
     * reirin_py_free so a sole live 1-block object at block 0 is not freed early. */
    mp_state_mem_area_t *area = (mp_state_mem_area_t *)ptr;
    if (area->gc_alloc_table_byte_len > 0 && (area->gc_alloc_table_start[0] & 0x03) != 0)
        return;
    for (size_t i = 1; i < r->heap_chunk_count; ++i) {
        if (r->heap_chunks[i].ptr == ptr) {
            r->heap_total -= r->heap_chunks[i].size;
            r->heap_chunks[i] = r->heap_chunks[--r->heap_chunk_count];
            free(ptr);
            return;
        }
    }
}
void nlr_jump_fail(void *value) {
    (void)value;
    current->lost = 1;
    stop(current, "Python exception escaped its handler");
}
void reirin_py_memory_failed(void) {
    current->lost = 1;
    stop(current, "MemoryError: Python kernel heap exhausted");
}
mp_uint_t mp_hal_stdout_tx_strn(const char *str, size_t len) {
    log_bytes(current, str, len);
    return len;
}
void mp_hal_stdout_tx_strn_cooked(const char *str, size_t len) {
    (void)mp_hal_stdout_tx_strn(str, len);
}

/* Line of the first import statement, or 0. Constant object nodes hold
 * object pointers rather than child parse nodes. */
static size_t import_line(mp_parse_node_t pn) {
    if (!MP_PARSE_NODE_IS_STRUCT(pn)) return 0;
    mp_parse_node_struct_t *pns = (mp_parse_node_struct_t *)pn;
    size_t kind = MP_PARSE_NODE_STRUCT_KIND(pns);
    if (kind == RULE_const_object) return 0;
    if (kind == RULE_import_name || kind == RULE_import_from) return pns->source_line;
    mp_cstack_check();
    for (size_t i = 0, n = MP_PARSE_NODE_STRUCT_NUM_NODES(pns); i < n; ++i) {
        size_t line = import_line(pns->nodes[i]);
        if (line) return line;
    }
    return 0;
}

static void exception_message(action_runner *r, mp_obj_t exc) {
    if (r->failed) return;
    size_t count, *trace;
    mp_obj_exception_get_traceback(exc, &count, &trace);
    /* Traceback tuples are stored innermost first. The wrapper adds one line. */
    if (count >= 3) {
        size_t line = trace[1] > 1 ? trace[1] - 1 : 1;
        int len = snprintf(r->message, sizeof(r->message), "line %zu: ", line);
        r->message_len = len > 0 ? (size_t)len : 0;
    }
    output_buffer out = {r, r->message, NULL, NULL, 0, r->message_len, sizeof(r->message) - 1,
        "Python exception message limit exceeded", 0};
    mp_print_t print = {&out, append};
    /* Never invoke an exception's user __str__/__repr__ or stringify arbitrary
     * argument objects. Reading its native type and first argument is inert. */
    mp_print_str(&print, mp_obj_get_type_str(exc));
    mp_obj_t value = mp_obj_exception_get_value(exc);
    if (mp_obj_is_str(value)) {
        size_t len;
        const unsigned char *text = (const unsigned char *)mp_obj_str_get_data(value, &len);
        if (valid_utf8(text, len)) {
            mp_print_str(&print, ": ");
            append(&out, (const char *)text, len);
        }
    }
    r->message_len = out.len;
    r->message[r->message_len] = 0;
    r->failed = 1;
}

void *reirin_py_new(cancel_fn cancelled, request_fn request, void *opaque) {
    action_runner *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    void *initial = malloc(INITIAL_HEAP);
    if (!initial) { free(r); return NULL; }
    r->heap_chunks[0].ptr = initial;
    r->heap_chunks[0].size = INITIAL_HEAP;
    r->heap_chunk_count = 1;
    r->heap_total = INITIAL_HEAP;
    r->cancelled = cancelled; r->request = request; r->opaque = opaque;
    return r;
}

/* The host calls begin only while the worker is idle. No VM operation occurs
 * here: the context and its C stack remain owned by the persistent worker.
 * Returns 0 on success, 1 on host allocation failure. */
int reirin_py_begin(void *opaque, const char *source, size_t len, const char *inputs_json, size_t inputs_len) {
    action_runner *r = opaque;
    const char *prefix = "def __reirin_action__():\n";
    size_t prefix_len = strlen(prefix);
    size_t wrapped_len = prefix_len;
    if (!len) {
        wrapped_len += 9;
    } else {
        int beginning = 1;
        for (size_t i = 0; i < len; ++i) {
            if (beginning) {
                wrapped_len += 4;
                beginning = 0;
            }
            char c = source[i];
            if (c == '\r') {
                c = '\n';
                if (i + 1 < len && source[i + 1] == '\n') ++i;
            }
            ++wrapped_len;
            if (c == '\n') beginning = 1;
        }
        ++wrapped_len;
    }
    char *new_source = malloc(wrapped_len + 1);
    if (!new_source) return 1;
    char *new_inputs = NULL;
    if (inputs_json && inputs_len) {
        new_inputs = malloc(inputs_len + 1);
        if (!new_inputs) {
            free(new_source);
            return 1;
        }
        memcpy(new_inputs, inputs_json, inputs_len);
        new_inputs[inputs_len] = 0;
    }
    clear_arguments(r);
    free(r->source);
    free(r->inputs);
    free(r->args); r->args = NULL; r->args_len = r->args_cap = 0;
    free(r->result); r->result = NULL; r->result_len = r->result_cap = 0;
    free(r->logs); r->logs = NULL; r->logs_len = r->logs_cap = 0;
    r->entered_ns = r->spent_ns = r->steps = 0;
    r->calls = 0;
    r->failed = 0;
    r->logs_truncated = 0;
    r->message_len = 0;
    r->message[0] = 0;
    r->inputs = new_inputs;
    r->inputs_len = new_inputs ? inputs_len : 0;
    r->source = new_source;
    memcpy(r->source, prefix, prefix_len); r->source_len = prefix_len;
    if (!len) {
        memcpy(r->source + r->source_len, "    pass\n", 9); r->source_len += 9;
    } else {
        int beginning = 1;
        for (size_t i = 0; i < len; ++i) {
            if (beginning) {
                memcpy(r->source + r->source_len, "    ", 4); r->source_len += 4;
                beginning = 0;
            }
            char c = source[i];
            if (c == '\r') {
                c = '\n';
                if (i + 1 < len && source[i + 1] == '\n') ++i;
            }
            r->source[r->source_len++] = c;
            if (c == '\n') beginning = 1;
        }
        r->source[r->source_len++] = '\n';
    }
    r->source[r->source_len] = 0;
    return 0;
}

/* Called once, on the worker that subsequently runs every action. */
int reirin_py_start(void *opaque, void *stack_top, const char *prelude, size_t prelude_len) {
    action_runner *r = opaque;
    current = r;
    if (setjmp(r->abort) == 0) {
        mp_cstack_init_with_top(stack_top, 512 * 1024);
        gc_init(r->heap_chunks[0].ptr, (char *)r->heap_chunks[0].ptr + r->heap_chunks[0].size);
        nlr_buf_t nlr;
        if (nlr_push(&nlr) == 0) {
            mp_init();
            mp_obj_dict_t *globals = mp_globals_get();
            mp_obj_dict_store(MP_OBJ_FROM_PTR(globals), MP_OBJ_NEW_QSTR(MP_QSTR_print), MP_OBJ_FROM_PTR(&action_print_obj));
            mp_obj_module_t *tools = m_new_obj(mp_obj_module_t);
            tools->base.type = &mp_type_module;
            tools->globals = MP_OBJ_TO_PTR(mp_obj_new_dict(1));
            mp_obj_dict_store(MP_OBJ_FROM_PTR(tools->globals), MP_OBJ_NEW_QSTR(MP_QSTR_call), MP_OBJ_FROM_PTR(&tool_call_obj));
            mp_obj_dict_store(MP_OBJ_FROM_PTR(globals), MP_OBJ_NEW_QSTR(MP_QSTR_tools), MP_OBJ_FROM_PTR(tools));
            mp_obj_dict_store(MP_OBJ_FROM_PTR(globals), MP_OBJ_NEW_QSTR(qstr_from_str("state")), mp_obj_new_dict(0));
            mp_obj_dict_store(MP_OBJ_FROM_PTR(globals), MP_OBJ_NEW_QSTR(qstr_from_str("inputs")), mp_obj_new_dict(0));
            qstr prelude_name = qstr_from_str("<llm>");
            mp_lexer_t *lex = mp_lexer_new_from_str_len(prelude_name, prelude, prelude_len, 0);
            mp_parse_tree_t tree = mp_parse(lex, MP_PARSE_FILE_INPUT);
            mp_call_function_0(mp_compile(&tree, prelude_name, false));
            qstr factory_name = qstr_from_str("_reirin_llm_factory");
            mp_obj_t factory = mp_load_global(factory_name);
            mp_obj_dict_delete(MP_OBJ_FROM_PTR(globals), MP_OBJ_NEW_QSTR(factory_name));
            mp_obj_t bindings = mp_call_function_2(factory, MP_OBJ_FROM_PTR(&tool_call_obj), MP_OBJ_FROM_PTR(&remaining_calls_obj));
            mp_obj_t *functions;
            mp_obj_get_array_fixed_n(bindings, 2, &functions);
            mp_obj_t map = functions[0], filter = functions[1];
            mp_obj_module_t *llm = m_new_obj(mp_obj_module_t);
            llm->base.type = &mp_type_module;
            llm->globals = MP_OBJ_TO_PTR(mp_obj_new_dict(2));
            mp_obj_dict_store(MP_OBJ_FROM_PTR(llm->globals), MP_OBJ_NEW_QSTR(qstr_from_str("map")), map);
            mp_obj_dict_store(MP_OBJ_FROM_PTR(llm->globals), MP_OBJ_NEW_QSTR(qstr_from_str("filter")), filter);
            mp_obj_dict_store(MP_OBJ_FROM_PTR(globals), MP_OBJ_NEW_QSTR(qstr_from_str("llm")), MP_OBJ_FROM_PTR(llm));
            nlr_pop();
            r->initialized = 1;
        } else {
            r->lost = 1;
        }
    }
    return r->initialized;
}

int reirin_py_run(void *opaque, action_view *view) {
    action_runner *r = opaque;
    r->active = 1;
    if (setjmp(r->abort) == 0) {
        r->entered_ns = now_ns();
        reirin_py_check();
        nlr_buf_t nlr;
        if (nlr_push(&nlr) == 0) {
            mp_obj_t inputs_obj = r->inputs_len
                ? mod_json_loads(mp_obj_new_str(r->inputs, r->inputs_len))
                : mp_obj_new_dict(0);
            free(r->inputs); r->inputs = NULL; r->inputs_len = 0;
            if (!mp_obj_is_type(inputs_obj, &mp_type_dict))
                mp_raise_TypeError(MP_ERROR_TEXT("Action inputs must be a JSON object"));
            mp_obj_dict_store(MP_OBJ_FROM_PTR(mp_globals_get()), MP_OBJ_NEW_QSTR(qstr_from_str("inputs")), inputs_obj);
            mp_lexer_t *lex = mp_lexer_new_from_str_len(MP_QSTR__lt_action_gt_, r->source, r->source_len, 0);
            mp_parse_tree_t tree = mp_parse(lex, MP_PARSE_FILE_INPUT);
            free(r->source); r->source = NULL; r->source_len = 0;
            /* Reject imports before any statement runs, so no tool call
             * issued earlier in the action can take effect. */
            size_t line = import_line(tree.root);
            if (line) {
                mp_parse_tree_clear(&tree);
                mp_obj_t exc = mp_obj_new_exception_msg(&mp_type_ImportError,
                    MP_ERROR_TEXT("imports are disabled in Python code actions"));
                mp_obj_exception_add_traceback(exc, MP_QSTR__lt_action_gt_, line, MP_QSTR___reirin_action__);
                nlr_raise(exc);
            }
            mp_obj_t module = mp_compile(&tree, MP_QSTR__lt_action_gt_, false);
            mp_call_function_0(module);
            mp_obj_t function = mp_load_global(MP_QSTR___reirin_action__);
            mp_obj_t result = mp_call_function_0(function);
            r->result_len = encode(r, result, &r->result, &r->result_cap, RESULT_LIMIT, "Python output limit exceeded");
            reirin_py_check();
            flush(r);
            nlr_pop();
        } else {
            mp_obj_t exc = (mp_obj_t)nlr.ret_val;
            if (mp_obj_is_subclass_fast(MP_OBJ_FROM_PTR(mp_obj_get_type(exc)), MP_OBJ_FROM_PTR(&mp_type_MemoryError)))
                r->lost = 1;
            exception_message(r, exc);
        }
    }
    if (r->failed && r->queued) {
        char suffix[96];
        size_t suffix_len = (size_t)snprintf(suffix, sizeof(suffix),
            "; %zu issued tool calls were not executed", r->queued);
        size_t max_message = sizeof(r->message) - suffix_len - 1;
        if (r->message_len > max_message) r->message_len = max_message;
        memcpy(r->message + r->message_len, suffix, suffix_len + 1);
        r->message_len += suffix_len;
        r->queued = 0;
    }
    /* Longjmp bypasses MicroPython's exception and globals restoration.
     * All hooks are safe points; no native resources need unwinding. Clear
     * stack-only roots before reusing this context on the next action. */
    r->active = 0;
    MP_STATE_THREAD(nlr_top) = NULL;
    MP_STATE_THREAD(nlr_jump_callback_top) = NULL;
    if (MP_STATE_THREAD(gc_lock_depth)) r->lost = 1;
    mp_globals_set(&MP_STATE_VM(dict_main));
    mp_locals_set(&MP_STATE_VM(dict_main));
    for (size_t i = 0; i < BATCH_LIMIT; ++i) {
        mp_obj_t value = MP_STATE_VM(reirin_pending)[i];
        if (value != MP_OBJ_NULL) {
            ((tool_result *)MP_OBJ_TO_PTR(value))->poisoned = 1;
            MP_STATE_VM(reirin_pending)[i] = MP_OBJ_NULL;
        }
    }
    clear_arguments(r);
    free(r->source); r->source = NULL; r->source_len = 0;
    free(r->inputs); r->inputs = NULL; r->inputs_len = 0;
    free(r->args); r->args = NULL; r->args_len = r->args_cap = 0;
    *view = view_of(r);
    return r->failed ? 2 : 1;
}

int reirin_py_lost(void *opaque) { return ((action_runner *)opaque)->lost; }

void reirin_py_free(void *opaque) {
    action_runner *r = opaque;
    if (!r) return;
    clear_arguments(r);
    free(r->source);
    free(r->inputs);
    free(r->args);
    free(r->result);
    free(r->logs);
    for (size_t i = 0; i < r->heap_chunk_count; ++i)
        free(r->heap_chunks[i].ptr);
    free(r);
}
