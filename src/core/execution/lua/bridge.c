/* Private C ABI: one bounded persistent Lua kernel with fresh action coroutines.
 * No filesystem, process, package loader, bytecode loading, or debug library.
 * All allocating host API calls run inside a Lua protected call. */
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include <assert.h>
#include <math.h>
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
#define JSON_DEPTH 128
#define HOOK_INTERVAL 1000
#define HOOK_LIMIT 20000
#define COMPUTE_NS UINT64_C(1000000000)

/* Past LOG_LIMIT logs keep a prefix ending in this marker; the action continues. */
static const char log_marker[] = "\n[logs truncated at 64 KiB]\n";
#define LOG_MARKER_LEN (sizeof(log_marker) - 1)

typedef int (*cancel_fn)(void *);
typedef struct {
    const char *name; size_t name_len;
    const char *args; size_t args_len;
} tool_request;
typedef struct {
    const tool_request *requests; size_t requests_len;
    const char *observation; size_t observation_len;
    const char *logs; size_t logs_len;
    const char *message; size_t message_len;
} action_view;

typedef struct {
    lua_State *state, *co;
    cancel_fn cancelled;
    void *cancel_opaque;
    size_t heap_used;
    uint64_t spent_ns, entered_ns;
    unsigned hooks, calls;
    int started, pending, finished, failed, closing, lost;
    int coroutine_ref;
    unsigned queued;
    int handles[BATCH_LIMIT];
    tool_request requests[BATCH_LIMIT];
    const char *const *envelopes;
    const size_t *envelope_lengths;
    char *source; size_t source_len;
    char *inputs; size_t inputs_len;
    char names[BATCH_LIMIT][256];
    char *arguments[BATCH_LIMIT];
    char *scratch; size_t scratch_cap;
    char *result; size_t result_len, result_cap;
    char *logs; size_t logs_len, logs_cap; int logs_truncated;
    char message[1024];
} action_runner;

static char array_key, object_key, null_key, handle_key, poisoned_key;

static action_runner *runner(lua_State *L) {
    return *(action_runner **)lua_getextraspace(L);
}

static uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return UINT64_MAX;
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}

static void fail(action_runner *r, const char *message) {
    if (r->failed) return;
    r->failed = 1;
    size_t len = strlen(message);
    if (len >= sizeof(r->message)) len = sizeof(r->message) - 1;
    memcpy(r->message, message, len);
    r->message[len] = 0;
}

static int check_budget(action_runner *r) {
    if (r->failed || r->closing) return 1;
    if (r->cancelled && r->cancelled(r->cancel_opaque)) {
        fail(r, "Lua action cancelled");
        return 1;
    }
    if (r->spent_ns >= COMPUTE_NS ||
        (r->entered_ns && now_ns() - r->entered_ns >= COMPUTE_NS - r->spent_ns)) {
        fail(r, "Lua compute limit exceeded");
        return 1;
    }
    return 0;
}

static void hook(lua_State *L, lua_Debug *ar) {
    (void)ar;
    action_runner *r = runner(L);
    if (++r->hooks > HOOK_LIMIT) fail(r, "Lua compute limit exceeded");
    if (check_budget(r)) {
        // A count-hook yield reaches the host directly, bypassing pcall.
        if (lua_isyieldable(L)) { lua_yield(L, 0); return; }
        luaL_error(L, "%s", r->message);
    }
}

static void enter(action_runner *r) { r->entered_ns = now_ns(); }
static void leave(action_runner *r) {
    check_budget(r);
    r->spent_ns += now_ns() - r->entered_ns;
    r->entered_ns = 0;
}

static void *bounded_alloc(void *opaque, void *ptr, size_t old_size, size_t new_size) {
    action_runner *r = opaque;
    /* For a new allocation Lua passes a type tag, not an allocation size. */
    if (!ptr) old_size = 0;
    if (!new_size) {
        free(ptr);
        r->heap_used -= old_size;
        return NULL;
    }
    if (new_size > HEAP_LIMIT - (r->heap_used - old_size)) {
        r->lost = 1;
        fail(r, "Lua heap limit exceeded");
        return NULL;
    }
    void *next = realloc(ptr, new_size);
    if (next) r->heap_used = r->heap_used - old_size + new_size;
    else {
        r->lost = 1;
        fail(r, "Lua heap allocation failed");
    }
    return next;
}

static void fail_exception(action_runner *r, lua_State *L) {
    if (r->failed) return;
    /* Do not invoke an arbitrary thrown value's __tostring metamethod. */
    if (lua_type(L, -1) == LUA_TSTRING) {
        size_t len;
        const char *text = lua_tolstring(L, -1, &len);
        if (len >= sizeof(r->message)) len = sizeof(r->message) - 1;
        memcpy(r->message, text, len);
        r->message[len] = 0;
        r->failed = 1;
    } else fail(r, "Lua exception (invalid code or resource limit)");
}

static void set_marker(lua_State *L, int index, void *key) {
    index = lua_absindex(L, index);
    lua_rawgetp(L, LUA_REGISTRYINDEX, key);
    lua_setmetatable(L, index);
}

static int marker(lua_State *L, int index) {
    if (!lua_getmetatable(L, index)) return 0;
    lua_rawgetp(L, LUA_REGISTRYINDEX, &array_key);
    int is_array = lua_rawequal(L, -1, -2);
    lua_pop(L, 1);
    lua_rawgetp(L, LUA_REGISTRYINDEX, &object_key);
    int is_object = lua_rawequal(L, -1, -2);
    lua_pop(L, 2);
    return is_array ? 1 : is_object ? 2 : 0;
}

static int unresolved(lua_State *L, int index) {
    if (!lua_istable(L, index) || !lua_getmetatable(L, index)) return 0;
    lua_rawgetp(L, LUA_REGISTRYINDEX, &poisoned_key);
    int poisoned = lua_rawequal(L, -1, -2);
    lua_pop(L, 1);
    lua_rawgetp(L, LUA_REGISTRYINDEX, &handle_key);
    int yes = lua_rawequal(L, -1, -2);
    lua_pop(L, 2);
    if (poisoned) return luaL_error(L, "tool call was not executed: its action failed");
    return yes;
}

/* Preflight before entering a non-resumable encoder traversal. No output or
 * side effects occur until every nested handle has been resolved. */
static int needs_force(lua_State *L, int index, const void **ancestors, unsigned depth) {
    if (check_budget(runner(L))) return luaL_error(L, "%s", runner(L)->message);
    if (unresolved(L, index)) return 1;
    if (!lua_istable(L, index)) return 0;
    if (depth >= JSON_DEPTH) return luaL_error(L, "JSON depth limit exceeded");
    if (!lua_checkstack(L, 8)) return luaL_error(L, "Lua stack limit exceeded");
    index = lua_absindex(L, index);
    const void *identity = lua_topointer(L, index);
    for (unsigned i = 0; i < depth; ++i) if (ancestors[i] == identity) return 0;
    ancestors[depth] = identity;
    lua_pushnil(L);
    while (lua_next(L, index)) {
        if (needs_force(L, -2, ancestors, depth + 1) || needs_force(L, -1, ancestors, depth + 1)) {
            lua_pop(L, 2); return 1;
        }
        lua_pop(L, 1);
    }
    return 0;
}

static int deep_force_needed(lua_State *L, int index) {
    const void *ancestors[JSON_DEPTH];
    return needs_force(L, index, ancestors, 0);
}

static int flush(lua_State *L, lua_KContext context, lua_KFunction continuation) {
    action_runner *r = runner(L);
    if (!lua_isyieldable(L)) return luaL_error(L, "tools.call requires a yieldable action");
    assert(r->queued > 0);
    r->pending = 1;
    return lua_yieldk(L, 0, context, continuation);
}

enum { HANDLE_INDEX, HANDLE_NEWINDEX, HANDLE_LEN, HANDLE_PAIRS, HANDLE_EQ, HANDLE_CONCAT, HANDLE_STRING };
static int handle_continue(lua_State *L, int status, lua_KContext operation) {
    (void)status;
    switch (operation) {
    case HANDLE_INDEX: lua_settop(L, 2); lua_rawget(L, 1); return 1;
    case HANDLE_NEWINDEX: lua_settop(L, 3); lua_rawset(L, 1); return 0;
    case HANDLE_LEN: lua_pushinteger(L, (lua_Integer)lua_rawlen(L, 1)); return 1;
    case HANDLE_PAIRS:
        lua_getglobal(L, "next"); lua_pushvalue(L, 1); lua_pushnil(L); return 3;
    case HANDLE_EQ: lua_pushboolean(L, lua_rawequal(L, 1, 2)); return 1;
    case HANDLE_CONCAT: lua_settop(L, 2); lua_concat(L, 2); return 1;
    default: luaL_tolstring(L, 1, NULL); return 1;
    }
}
static int handle_operation(lua_State *L) {
    return flush(L, (lua_KContext)lua_tointeger(L, lua_upvalueindex(1)), handle_continue);
}

static int poisoned_handle(lua_State *L) {
    return luaL_error(L, "tool call was not executed: its action failed");
}

static int finish_protected_call(lua_State *L, int status, lua_KContext context);
/* Base C functions otherwise invoke metamethods across a nonyieldable boundary.
 * Pre-force direct handle arguments, then preserve the ordinary base behavior. */
static int base_continue(lua_State *L, int status, lua_KContext context) {
    (void)status; (void)context;
    int nargs = lua_gettop(L);
    for (int i = 1; i <= nargs; ++i)
        if (unresolved(L, i)) return flush(L, 0, base_continue);
    lua_pushvalue(L, lua_upvalueindex(1)); lua_insert(L, 1);
    lua_callk(L, nargs, LUA_MULTRET, 0, finish_protected_call);
    return lua_gettop(L);
}
static int lazy_base(lua_State *L) { return base_continue(L, LUA_OK, 0); }

static void clear_arguments(action_runner *r) {
    for (unsigned i = 0; i < BATCH_LIMIT; ++i) {
        free(r->arguments[i]);
        r->arguments[i] = NULL;
    }
}

static void clear_transient(action_runner *r) {
    free(r->source); r->source = NULL; r->source_len = 0;
    free(r->inputs); r->inputs = NULL; r->inputs_len = 0;
    free(r->scratch); r->scratch = NULL; r->scratch_cap = 0;
}

static void ensure_buf(lua_State *L, action_runner *r, char **buf, size_t *cap, size_t needed, size_t max_cap) {
    if (needed <= *cap) return;
    size_t next = *cap ? *cap : 256;
    while (next < needed) next = next > max_cap / 2 ? max_cap : next * 2;
    char *grown = realloc(*buf, next + 1);
    if (!grown) {
        r->lost = 1;
        fail(r, "Lua host allocation failed");
        luaL_error(L, "%s", r->message);
    }
    *buf = grown;
    *cap = next;
}

typedef struct {
    lua_State *L;
    char **buf;
    size_t *cap_ptr;
    size_t base, len, max_len;
    /* NULL limit truncates silently at max_len and sets overflow instead. */
    const char *limit;
    int overflow;
    const void *ancestors[JSON_DEPTH];
} encoder;

static void append(encoder *e, const char *text, size_t len) {
    if (len > e->max_len - e->len) {
        if (!e->limit) {
            size_t avail = e->max_len - e->len;
            if (avail && e->buf) {
                ensure_buf(e->L, runner(e->L), e->buf, e->cap_ptr, e->base + e->len + avail, e->base + e->max_len);
                memcpy((*e->buf) + e->base + e->len, text, avail);
            }
            e->len = e->max_len;
            e->overflow = 1;
            return;
        }
        fail(runner(e->L), e->limit);
        luaL_error(e->L, "%s", e->limit);
    }
    if (len && e->buf) {
        ensure_buf(e->L, runner(e->L), e->buf, e->cap_ptr, e->base + e->len + len, e->base + e->max_len);
        memcpy((*e->buf) + e->base + e->len, text, len);
    }
    e->len += len;
}

static void byte(encoder *e, char ch) { append(e, &ch, 1); }

/* Reject malformed UTF-8 rather than silently producing invalid JSON. */
static size_t utf8_width(const unsigned char *s, size_t n) {
    unsigned char c = s[0];
    if (c < 0x80) return 1;
    size_t w = c >= 0xc2 && c <= 0xdf ? 2 : c >= 0xe0 && c <= 0xef ? 3 : c >= 0xf0 && c <= 0xf4 ? 4 : 0;
    if (!w || w > n) return 0;
    for (size_t i = 1; i < w; ++i) if ((s[i] & 0xc0) != 0x80) return 0;
    if ((c == 0xe0 && s[1] < 0xa0) || (c == 0xed && s[1] >= 0xa0) ||
        (c == 0xf0 && s[1] < 0x90) || (c == 0xf4 && s[1] >= 0x90)) return 0;
    return w;
}

static void encode_string(encoder *e, const char *s, size_t n) {
    static const char hex[] = "0123456789abcdef";
    byte(e, '"');
    for (size_t i = 0; i < n;) {
        unsigned char c = (unsigned char)s[i];
        if (c == '"' || c == '\\') { byte(e, '\\'); byte(e, (char)c); ++i; }
        else if (c < 0x20) {
            char escaped[] = {'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]};
            append(e, escaped, sizeof(escaped)); ++i;
        } else {
            size_t width = utf8_width((const unsigned char *)s + i, n - i);
            if (!width) luaL_error(e->L, "JSON string contains invalid UTF-8");
            append(e, s + i, width); i += width;
        }
    }
    byte(e, '"');
}

static size_t number_text(lua_State *L, int index, char number[64]) {
    int len;
    if (lua_isinteger(L, index)) len = snprintf(number, 64, "%lld", (long long)lua_tointeger(L, index));
    else {
        double n = lua_tonumber(L, index);
        if (!isfinite(n)) luaL_error(L, "JSON cannot encode NaN or infinity");
        len = snprintf(number, 64, "%.17g", n);
        if (!strpbrk(number, ".eE")) {
            number[len++] = '.'; number[len++] = '0';
        }
    }
    return (size_t)len;
}

/* Raw operations intentionally ignore __pairs, __index and conversion hooks. */
static void encode_value(encoder *e, int index, unsigned depth) {
    lua_State *L = e->L;
    if (check_budget(runner(L))) luaL_error(L, "%s", runner(L)->message);
    if (!lua_checkstack(L, 8)) luaL_error(L, "Lua stack limit exceeded");
    index = lua_absindex(L, index);
    switch (lua_type(L, index)) {
    case LUA_TNIL: append(e, "null", 4); return;
    case LUA_TBOOLEAN:
        if (lua_toboolean(L, index)) append(e, "true", 4); else append(e, "false", 5);
        return;
    case LUA_TLIGHTUSERDATA:
        if (lua_touserdata(L, index) == &null_key) { append(e, "null", 4); return; }
        break;
    case LUA_TNUMBER: {
        char number[64];
        size_t len = number_text(L, index, number);
        append(e, number, len); return;
    }
    case LUA_TSTRING: {
        size_t len; const char *s = lua_tolstring(L, index, &len);
        encode_string(e, s, len); return;
    }
    case LUA_TTABLE: {
        if (depth >= JSON_DEPTH) luaL_error(L, "JSON depth limit exceeded");
        const void *identity = lua_topointer(L, index);
        for (unsigned i = 0; i < depth; ++i)
            if (e->ancestors[i] == identity) luaL_error(L, "JSON cannot encode cycles");
        e->ancestors[depth] = identity;
        size_t count = 0, maximum = 0;
        int sequential = 1;
        lua_pushnil(L);
        while (lua_next(L, index)) {
            ++count;
            if (!lua_isinteger(L, -2) || lua_tointeger(L, -2) < 1) sequential = 0;
            else {
                lua_Unsigned k = (lua_Unsigned)lua_tointeger(L, -2);
                if (k > maximum) maximum = (size_t)k;
            }
            lua_pop(L, 1);
            if (check_budget(runner(L))) luaL_error(L, "%s", runner(L)->message);
        }
        sequential = sequential && count == maximum;
        int kind = marker(L, index);
        int array = kind == 1 || (kind == 0 && count && sequential);
        if (array && !sequential) luaL_error(L, "JSON array requires contiguous keys 1..n");
        byte(e, array ? '[' : '{');
        if (array) {
            for (size_t i = 1; i <= count; ++i) {
                if (i > 1) byte(e, ',');
                lua_rawgeti(L, index, (lua_Integer)i);
                encode_value(e, -1, depth + 1);
                lua_pop(L, 1);
            }
        } else {
            size_t i = 0;
            lua_pushnil(L);
            while (lua_next(L, index)) {
                if (i++) byte(e, ',');
                if (lua_type(L, -2) == LUA_TSTRING) {
                    size_t len; const char *s = lua_tolstring(L, -2, &len);
                    encode_string(e, s, len);
                } else if (lua_type(L, -2) == LUA_TNUMBER) {
                    char number[64];
                    size_t len = number_text(L, -2, number);
                    lua_pushlstring(L, number, len); lua_rawget(L, index);
                    int collision = !lua_isnil(L, -1); lua_pop(L, 1);
                    if (collision) luaL_error(L, "JSON object key collision");
                    encode_string(e, number, len);
                } else luaL_error(L, "JSON object keys must be strings or numbers");
                byte(e, ':');
                encode_value(e, -1, depth + 1);
                lua_pop(L, 1);
            }
        }
        byte(e, array ? ']' : '}');
        return;
    }
    default: break;
    }
    luaL_error(L, "JSON cannot encode %s", lua_typename(L, lua_type(L, index)));
}

static size_t encode_into(lua_State *L, int index, char **buf, size_t *cap, size_t max_len) {
    encoder e = {.L = L, .buf = buf, .cap_ptr = cap, .base = 0, .len = 0, .max_len = max_len, .limit = "Lua output limit exceeded"};
    encode_value(&e, index, 0);
    return e.len;
}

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

static void log_bytes(lua_State *L, action_runner *r, const char *text, size_t len) {
    if (r->logs_truncated || !len) return;
    size_t room = LOG_LIMIT - r->logs_len;
    size_t copy = len < room ? len : room;
    if (copy) {
        ensure_buf(L, r, &r->logs, &r->logs_cap, r->logs_len + copy, LOG_LIMIT);
        memcpy(r->logs + r->logs_len, text, copy);
    }
    if (len <= room) r->logs_len += len;
    else truncate_logs(r);
}

/* Values still encode after truncation, so validation and lazy forcing are
 * unchanged. Bytes commit only after the whole value encoded. */
static void log_value(lua_State *L, action_runner *r, int index) {
    if (lua_type(L, index) == LUA_TSTRING) {
        size_t len; const char *s = lua_tolstring(L, index, &len);
        log_bytes(L, r, s, len);
        return;
    }
    encoder e = r->logs_truncated
        ? (encoder){.L = L, .buf = NULL, .cap_ptr = NULL, .base = LOG_LIMIT, .len = 0, .max_len = 0, .limit = NULL}
        : (encoder){.L = L, .buf = &r->logs, .cap_ptr = &r->logs_cap, .base = r->logs_len, .len = 0, .max_len = LOG_LIMIT - r->logs_len, .limit = NULL};
    encode_value(&e, index, 0);
    if (r->logs_truncated) return;
    r->logs_len += e.len;
    if (e.overflow) truncate_logs(r);
}

typedef struct { lua_State *L; const char *s; size_t len, pos; int omit_null_members; } decoder;
static void whitespace(decoder *d) {
    while (d->pos < d->len && (d->s[d->pos] == ' ' || d->s[d->pos] == '\n' || d->s[d->pos] == '\r' || d->s[d->pos] == '\t')) ++d->pos;
}
static int take(decoder *d, char ch) {
    whitespace(d);
    if (d->pos < d->len && d->s[d->pos] == ch) { ++d->pos; return 1; }
    return 0;
}
static int invalid(decoder *d) { return luaL_error(d->L, "Invalid JSON at byte %d", (int)d->pos); }
static unsigned hex4(decoder *d) {
    unsigned code = 0;
    for (int i = 0; i < 4; ++i) {
        if (d->pos == d->len) invalid(d);
        unsigned char c = (unsigned char)d->s[d->pos++];
        unsigned digit = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : 16;
        if (digit == 16) invalid(d);
        code = code * 16 + digit;
    }
    return code;
}
static void add_codepoint(luaL_Buffer *b, unsigned code) {
    if (code < 0x80) luaL_addchar(b, (char)code);
    else if (code < 0x800) {
        luaL_addchar(b, (char)(0xc0 | (code >> 6)));
        luaL_addchar(b, (char)(0x80 | (code & 63)));
    } else if (code < 0x10000) {
        luaL_addchar(b, (char)(0xe0 | (code >> 12)));
        luaL_addchar(b, (char)(0x80 | ((code >> 6) & 63)));
        luaL_addchar(b, (char)(0x80 | (code & 63)));
    } else {
        luaL_addchar(b, (char)(0xf0 | (code >> 18)));
        luaL_addchar(b, (char)(0x80 | ((code >> 12) & 63)));
        luaL_addchar(b, (char)(0x80 | ((code >> 6) & 63)));
        luaL_addchar(b, (char)(0x80 | (code & 63)));
    }
}
static void decode_string(decoder *d) {
    if (!take(d, '"')) invalid(d);
    luaL_Buffer b; luaL_buffinit(d->L, &b);
    while (d->pos < d->len) {
        unsigned char c = (unsigned char)d->s[d->pos++];
        if (c == '"') { luaL_pushresult(&b); return; }
        if (c < 0x20) invalid(d);
        if (c != '\\') {
            size_t width = utf8_width((const unsigned char *)d->s + d->pos - 1, d->len - d->pos + 1);
            if (!width) invalid(d);
            luaL_addlstring(&b, d->s + d->pos - 1, width);
            d->pos += width - 1;
            continue;
        }
        if (d->pos == d->len) invalid(d);
        c = (unsigned char)d->s[d->pos++];
        switch (c) {
        case '"': case '\\': case '/': luaL_addchar(&b, (char)c); break;
        case 'b': luaL_addchar(&b, '\b'); break;
        case 'f': luaL_addchar(&b, '\f'); break;
        case 'n': luaL_addchar(&b, '\n'); break;
        case 'r': luaL_addchar(&b, '\r'); break;
        case 't': luaL_addchar(&b, '\t'); break;
        case 'u': {
            unsigned code = hex4(d);
            if (code >= 0xd800 && code <= 0xdbff) {
                if (d->len - d->pos < 2 || d->s[d->pos] != '\\' || d->s[d->pos + 1] != 'u') invalid(d);
                d->pos += 2;
                unsigned low = hex4(d);
                if (low < 0xdc00 || low > 0xdfff) invalid(d);
                code = 0x10000 + ((code - 0xd800) << 10) + low - 0xdc00;
            } else if (code >= 0xdc00 && code <= 0xdfff) invalid(d);
            add_codepoint(&b, code); break;
        }
        default: invalid(d);
        }
    }
    invalid(d);
}
static int digit(decoder *d) { return d->pos < d->len && d->s[d->pos] >= '0' && d->s[d->pos] <= '9'; }
static void decode_value(decoder *d, unsigned depth, int omit_null) {
    lua_State *L = d->L;
    if (check_budget(runner(L))) luaL_error(L, "%s", runner(L)->message);
    if (!lua_checkstack(L, 8)) luaL_error(L, "Lua stack limit exceeded");
    whitespace(d);
    if (d->pos == d->len) invalid(d);
    char c = d->s[d->pos];
    if (c == '"') { decode_string(d); return; }
    if (c == '[' || c == '{') {
        if (depth >= JSON_DEPTH) luaL_error(L, "JSON depth limit exceeded");
        ++d->pos;
        lua_newtable(L);
        int table = lua_gettop(L);
        set_marker(L, table, c == '[' ? &array_key : &object_key);
        char end = c == '[' ? ']' : '}';
        if (take(d, end)) return;
        lua_Integer index = 1;
        do {
            if (c == '{') { decode_string(d); if (!take(d, ':')) invalid(d); }
            decode_value(d, depth + 1, d->omit_null_members && c == '{');
            if (c == '[') lua_rawseti(L, table, index++); else lua_rawset(L, table);
            if (take(d, end)) return;
        } while (take(d, ','));
        invalid(d);
    }
    const char *word = c == 't' ? "true" : c == 'f' ? "false" : c == 'n' ? "null" : NULL;
    if (word) {
        size_t len = strlen(word);
        if (d->len - d->pos < len || memcmp(d->s + d->pos, word, len)) invalid(d);
        d->pos += len;
        if (c != 'n') lua_pushboolean(L, c == 't');
        else if (omit_null) lua_pushnil(L);
        else lua_pushlightuserdata(L, &null_key);
        return;
    }
    size_t start = d->pos;
    if (c == '-') ++d->pos;
    if (!digit(d)) invalid(d);
    if (d->s[d->pos] == '0') ++d->pos;
    else while (digit(d)) ++d->pos;
    if (d->pos < d->len && d->s[d->pos] == '.') {
        ++d->pos;
        if (!digit(d)) invalid(d);
        while (digit(d)) ++d->pos;
    }
    if (d->pos < d->len && (d->s[d->pos] == 'e' || d->s[d->pos] == 'E')) {
        ++d->pos;
        if (d->pos < d->len && (d->s[d->pos] == '+' || d->s[d->pos] == '-')) ++d->pos;
        if (!digit(d)) invalid(d);
        while (digit(d)) ++d->pos;
    }
    size_t len = d->pos - start;
    /* Lua's conversion has the same signed integer / double representation. */
    lua_pushlstring(L, d->s + start, len);
    const char *number = lua_tostring(L, -1);
    if (!lua_stringtonumber(L, number)) invalid(d);
    lua_remove(L, -2);
    if (!isfinite(lua_tonumber(L, -1))) luaL_error(L, "JSON cannot decode nonfinite numbers");
}
static void decode(lua_State *L, const char *s, size_t len, int omit_null_members) {
    decoder d = {.L = L, .s = s, .len = len, .pos = 0, .omit_null_members = omit_null_members};
    decode_value(&d, 0, 0);
    whitespace(&d);
    if (d.pos != d.len) invalid(&d);
}

static int encode_continue(lua_State *L, int status, lua_KContext context);
static int json_encode(lua_State *L) {
    action_runner *r = runner(L);
    if (deep_force_needed(L, 1)) return flush(L, 0, encode_continue);
    size_t len = encode_into(L, 1, &r->scratch, &r->scratch_cap, RESULT_LIMIT);
    lua_pushlstring(L, len ? r->scratch : "", len);
    return 1;
}
static int encode_continue(lua_State *L, int status, lua_KContext context) {
    (void)status; (void)context; return json_encode(L);
}
static int json_decode(lua_State *L) {
    if (lua_type(L, 1) != LUA_TSTRING) return luaL_error(L, "json.decode requires a string");
    size_t len; const char *s = lua_tolstring(L, 1, &len);
    if (len > RESULT_LIMIT) return luaL_error(L, "JSON input limit exceeded");
    decode(L, s, len, 0); return 1;
}
static int mark_continue(lua_State *L, int status, lua_KContext context) {
    (void)status;
    luaL_checktype(L, 1, LUA_TTABLE);
    if (unresolved(L, 1)) return flush(L, context, mark_continue);
    set_marker(L, 1, context ? &object_key : &array_key);
    lua_settop(L, 1); return 1;
}
static int json_array(lua_State *L) { return mark_continue(L, LUA_OK, 0); }
static int json_object(lua_State *L) { return mark_continue(L, LUA_OK, 1); }

static int print_continue(lua_State *L, int status, lua_KContext context);
static int print_values(lua_State *L) {
    action_runner *r = runner(L);
    if (check_budget(r)) return luaL_error(L, "%s", r->message);
    for (int i = 1, n = lua_gettop(L); i <= n; ++i)
        if (deep_force_needed(L, i)) return flush(L, 0, print_continue);
    for (int i = 1, n = lua_gettop(L); i <= n; ++i) {
        if (i > 1) log_bytes(L, r, " ", 1);
        log_value(L, r, i);
    }
    log_bytes(L, r, "\n", 1);
    return 0;
}
static int print_continue(lua_State *L, int status, lua_KContext context) {
    (void)status; (void)context; return print_values(L);
}

static int remaining_calls(lua_State *L) {
    lua_pushinteger(L, CALL_LIMIT - runner(L)->calls);
    return 1;
}

static int tool_continue(lua_State *L, int status, lua_KContext context);
static int tool_call(lua_State *L) {
    action_runner *r = runner(L);
    if (check_budget(r)) return luaL_error(L, "%s", r->message);
    if (!lua_isyieldable(L)) return luaL_error(L, "tools.call requires a yieldable action");
    if (lua_gettop(L) != 2 || lua_type(L, 1) != LUA_TSTRING || lua_type(L, 2) != LUA_TTABLE)
        return luaL_error(L, "tools.call requires a name and an arguments object");
    size_t len; const char *name = lua_tolstring(L, 1, &len);
    if (!len || len >= sizeof(r->names[0]) || memchr(name, 0, len)) return luaL_error(L, "invalid tool name");
    if (r->calls >= CALL_LIMIT) {
        fail(r, "Lua tool call limit exceeded");
        return luaL_error(L, "%s", r->message);
    }
    if (r->queued == BATCH_LIMIT || deep_force_needed(L, 2)) return flush(L, 0, tool_continue);
    unsigned i = r->queued;
    size_t args_len = encode_into(L, 2, &r->scratch, &r->scratch_cap, RESULT_LIMIT);
    if (!args_len || r->scratch[0] != '{') return luaL_error(L, "tool arguments must encode an object");
    char *arg_buf = malloc(args_len + 1);
    if (!arg_buf) {
        r->lost = 1;
        fail(r, "Lua host allocation failed");
        return luaL_error(L, "%s", r->message);
    }
    memcpy(arg_buf, r->scratch, args_len);
    arg_buf[args_len] = 0;
    free(r->arguments[i]);
    r->arguments[i] = arg_buf;
    memcpy(r->names[i], name, len);
    lua_newtable(L); set_marker(L, -1, &handle_key);
    lua_pushvalue(L, -1); r->handles[i] = luaL_ref(L, LUA_REGISTRYINDEX);
    r->requests[i] = (tool_request){r->names[i], len, r->arguments[i], args_len};
    ++r->queued; ++r->calls;
    return 1;
}
static int tool_continue(lua_State *L, int status, lua_KContext context) {
    (void)status; (void)context; return tool_call(L);
}

static void remove_global(lua_State *L, const char *name) { lua_pushnil(L); lua_setglobal(L, name); }
static void remove_field(lua_State *L, const char *name) { lua_pushnil(L); lua_setfield(L, -2, name); }

/* Keep ordinary base protected-call results and yield behavior, but never
 * allow a sticky fatal stop to become a catchable result. The error-handler
 * guard is essential: Lua invokes xpcall handlers before unwinding a hook,
 * while instruction hooks are disabled. */
static int finish_protected_call(lua_State *L, int status, lua_KContext context) {
    (void)status; (void)context;
    action_runner *r = runner(L);
    if (check_budget(r)) return luaL_error(L, "%s", r->message);
    return lua_gettop(L);
}

static int safe_error_handler(lua_State *L) {
    if (check_budget(runner(L))) return 1;
    lua_settop(L, 1);
    lua_pushvalue(L, lua_upvalueindex(1)); lua_insert(L, 1);
    lua_call(L, 1, 1);
    return 1;
}

static int safe_pcall(lua_State *L) {
    action_runner *r = runner(L);
    if (check_budget(r)) return luaL_error(L, "%s", r->message);
    int nargs = lua_gettop(L);
    lua_pushvalue(L, lua_upvalueindex(1)); lua_insert(L, 1);
    lua_callk(L, nargs, LUA_MULTRET, 0, finish_protected_call);
    return finish_protected_call(L, LUA_OK, 0);
}

static int safe_xpcall(lua_State *L) {
    action_runner *r = runner(L);
    if (check_budget(r)) return luaL_error(L, "%s", r->message);
    luaL_checktype(L, 2, LUA_TFUNCTION);
    int nargs = lua_gettop(L);
    lua_pushvalue(L, 2); lua_pushcclosure(L, safe_error_handler, 1); lua_replace(L, 2);
    lua_pushvalue(L, lua_upvalueindex(1)); lua_insert(L, 1);
    lua_callk(L, nargs, LUA_MULTRET, 0, finish_protected_call);
    return finish_protected_call(L, LUA_OK, 0);
}

/* Lua suppresses debug hooks inside GC finalizers. Never register script __gc
 * finalizers, which could otherwise evade the CPU budget or run during close.
 * Later mutation of a metatable does not register a table for finalization. */
static int safe_setmetatable(lua_State *L) {
    if (lua_istable(L, 2)) {
        lua_pushliteral(L, "__gc"); lua_rawget(L, 2);
        int has_finalizer = !lua_isnil(L, -1); lua_pop(L, 1);
        if (has_finalizer) return luaL_error(L, "Lua GC finalizers are unavailable");
    }
    lua_settop(L, 2);
    lua_pushvalue(L, lua_upvalueindex(1)); lua_insert(L, 1);
    lua_call(L, 2, 1); return 1;
}

static int setup(lua_State *L) {
    static const luaL_Reg json_functions[] = {
        {"encode", json_encode}, {"decode", json_decode},
        {"array", json_array}, {"object", json_object},
        {NULL, NULL}
    };
    luaL_requiref(L, LUA_GNAME, luaopen_base, 1); lua_pop(L, 1);
    const char *forbidden[] = {"dofile", "loadfile", "load", "require", "collectgarbage"};
    for (size_t i = 0; i < sizeof(forbidden) / sizeof(forbidden[0]); ++i) remove_global(L, forbidden[i]);
    lua_getglobal(L, "setmetatable"); lua_pushcclosure(L, safe_setmetatable, 1); lua_setglobal(L, "setmetatable");
    lua_getglobal(L, "pcall"); lua_pushcclosure(L, safe_pcall, 1); lua_setglobal(L, "pcall");
    lua_getglobal(L, "xpcall"); lua_pushcclosure(L, safe_xpcall, 1); lua_setglobal(L, "xpcall");
    const char *base_names[] = {"pairs", "ipairs", "next", "tostring", "rawget", "rawset", "rawlen"};
    for (size_t i = 0; i < sizeof(base_names) / sizeof(base_names[0]); ++i) {
        lua_getglobal(L, base_names[i]); lua_pushcclosure(L, lazy_base, 1); lua_setglobal(L, base_names[i]);
    }
    luaL_requiref(L, LUA_STRLIBNAME, luaopen_string, 1); remove_field(L, "dump"); lua_pop(L, 1);
    luaL_requiref(L, LUA_TABLIBNAME, luaopen_table, 1); lua_pop(L, 1);
    luaL_requiref(L, LUA_MATHLIBNAME, luaopen_math, 1); remove_field(L, "randomseed"); lua_pop(L, 1);
    luaL_requiref(L, LUA_UTF8LIBNAME, luaopen_utf8, 1); lua_pop(L, 1);
    lua_pushcfunction(L, print_values); lua_setglobal(L, "print");
    lua_newtable(L); lua_pushcfunction(L, tool_call); lua_setfield(L, -2, "call"); lua_setglobal(L, "tools");
    void *keys[] = {&array_key, &object_key};
    for (int i = 0; i < 2; ++i) {
        lua_newtable(L); lua_pushstring(L, i ? "JSON object" : "JSON array"); lua_setfield(L, -2, "__metatable");
        lua_rawsetp(L, LUA_REGISTRYINDEX, keys[i]);
    }
    lua_newtable(L);
    const char *operations[] = {"__index", "__newindex", "__len", "__pairs", "__eq", "__concat", "__tostring"};
    for (int i = 0; i < 7; ++i) {
        lua_pushinteger(L, i); lua_pushcclosure(L, handle_operation, 1); lua_setfield(L, -2, operations[i]);
    }
    lua_pushliteral(L, "lazy tool result"); lua_setfield(L, -2, "__metatable");
    lua_rawsetp(L, LUA_REGISTRYINDEX, &handle_key);
    lua_newtable(L);
    for (int i = 0; i < 7; ++i) {
        lua_pushcfunction(L, poisoned_handle); lua_setfield(L, -2, operations[i]);
    }
    lua_pushliteral(L, "failed tool result"); lua_setfield(L, -2, "__metatable");
    lua_rawsetp(L, LUA_REGISTRYINDEX, &poisoned_key);
    lua_newtable(L);
    luaL_setfuncs(L, json_functions, 0);
    lua_pushlightuserdata(L, &null_key); lua_setfield(L, -2, "null");
    lua_setglobal(L, "json");
    const char *prelude = lua_touserdata(L, 1);
    size_t prelude_len = (size_t)lua_tointeger(L, 2);
    if (luaL_loadbufferx(L, prelude, prelude_len, "<llm>", "t") != LUA_OK) return lua_error(L);
    lua_pushcfunction(L, remaining_calls);
    lua_call(L, 1, 1);
    lua_setglobal(L, "llm");
    lua_newtable(L); lua_setglobal(L, "state");
    lua_newtable(L); lua_setglobal(L, "inputs");
    return 0;
}

void reirin_lua_free(void *opaque) {
    action_runner *r = opaque;
    if (!r) return;
    r->closing = 1;
    if (r->state) lua_close(r->state);
    assert(r->heap_used == 0);
    clear_arguments(r);
    clear_transient(r);
    free(r->result);
    free(r->logs);
    free(r);
}

/* Setup is protected because opening libraries allocates in the bounded heap. */
int reirin_lua_new(cancel_fn cancelled, void *opaque_flag, const char *prelude, size_t prelude_len, void **out) {
    *out = NULL;
    action_runner *r = calloc(1, sizeof(*r));
    if (!r) return 1;
    r->cancelled = cancelled; r->cancel_opaque = opaque_flag;
    r->coroutine_ref = LUA_NOREF;
    r->finished = 1;
    r->state = lua_newstate(bounded_alloc, r);
    if (!r->state) { reirin_lua_free(r); return 1; }
    *(action_runner **)lua_getextraspace(r->state) = r;
    lua_pushcfunction(r->state, setup);
    lua_pushlightuserdata(r->state, (void *)prelude);
    lua_pushinteger(r->state, (lua_Integer)prelude_len);
    if (lua_pcall(r->state, 2, 0, 0) != LUA_OK || r->lost) {
        reirin_lua_free(r); return 1;
    }
    *out = r;
    return 0;
}

static int create_coroutine(lua_State *L) {
    action_runner *r = runner(L);
    r->co = lua_newthread(L); /* extraspace, including the kernel, is inherited. */
    r->coroutine_ref = luaL_ref(L, LUA_REGISTRYINDEX);
    lua_sethook(r->co, hook, LUA_MASKCOUNT, HOOK_INTERVAL);
    return 0;
}

static void discard_calls(action_runner *r) {
    if (!r->queued) return;
    if (!r->pending) {
        size_t len = strlen(r->message);
        const size_t reserve = 64;
        if (len > sizeof(r->message) - reserve) len = sizeof(r->message) - reserve;
        snprintf(r->message + len, sizeof(r->message) - len,
            "; %u issued tool calls were not executed", r->queued);
    }
    /* Raw operations cannot allocate or invoke user metamethods. A lost
     * engine can have a partially settled batch and must only be closed. */
    if (!r->lost) for (unsigned i = 0; i < r->queued; ++i) {
        lua_rawgeti(r->state, LUA_REGISTRYINDEX, r->handles[i]);
        lua_rawgetp(r->state, LUA_REGISTRYINDEX, &poisoned_key);
        lua_setmetatable(r->state, -2);
        lua_pop(r->state, 1);
        luaL_unref(r->state, LUA_REGISTRYINDEX, r->handles[i]);
    }
    r->pending = 0;
    r->queued = 0;
    clear_arguments(r);
}

/* 0 started, 1 busy, 2 source limit, 3 lost, 4 allocation failure, 5 inputs limit. */
int reirin_lua_begin(void *opaque, const char *source, size_t len, const char *inputs_json, size_t inputs_len) {
    action_runner *r = opaque;
    if (r->lost) return 3;
    if (!r->finished && !r->failed) return 1;
    if (len > SOURCE_LIMIT) return 2;
    if (inputs_len > RESULT_LIMIT) return 5;
    char *new_source = malloc(len + 1);
    if (!new_source) return 4;
    char *new_inputs = NULL;
    if (inputs_json && inputs_len) {
        new_inputs = malloc(inputs_len + 1);
        if (!new_inputs) {
            free(new_source);
            return 4;
        }
        memcpy(new_inputs, inputs_json, inputs_len);
        new_inputs[inputs_len] = 0;
    }
    if (len) memcpy(new_source, source, len);
    new_source[len] = 0;
    discard_calls(r);
    clear_arguments(r);
    clear_transient(r);
    free(r->result); r->result = NULL; r->result_len = r->result_cap = 0;
    free(r->logs); r->logs = NULL; r->logs_len = r->logs_cap = 0;
    if (r->coroutine_ref != LUA_NOREF) {
        luaL_unref(r->state, LUA_REGISTRYINDEX, r->coroutine_ref);
        r->coroutine_ref = LUA_NOREF;
        r->co = NULL;
    }
    r->source = new_source; r->source_len = len;
    r->inputs = new_inputs; r->inputs_len = new_inputs ? inputs_len : 0;
    r->spent_ns = r->entered_ns = 0;
    r->hooks = r->calls = r->queued = 0;
    r->logs_truncated = 0;
    r->message[0] = 0;
    r->started = r->pending = r->finished = r->failed = 0;
    lua_pushcfunction(r->state, create_coroutine);
    int status = lua_pcall(r->state, 0, 0, 0);
    if (status != LUA_OK || r->lost) {
        if (status != LUA_OK) lua_pop(r->state, 1);
        r->lost = 1;
        fail(r, "Lua action setup failed");
        return 4;
    }
    return 0;
}

int reirin_lua_lost(void *opaque) {
    return ((action_runner *)opaque)->lost;
}

static int finish_flushed(lua_State *L, int status, lua_KContext context) {
    (void)L; (void)status; (void)context; return 0;
}
static int finish_action(lua_State *L, int status, lua_KContext context) {
    (void)status; (void)context;
    action_runner *r = runner(L);
    lua_settop(L, 1);
    if (deep_force_needed(L, 1)) return flush(L, 0, finish_action);
    r->result_len = encode_into(L, 1, &r->result, &r->result_cap, RESULT_LIMIT);
    if (r->queued) return flush(L, 0, finish_flushed);
    return 0;
}
static int run_action(lua_State *L) {
    action_runner *r = runner(L);
    if (r->inputs_len) {
        decode(L, r->inputs, r->inputs_len, 0);
        free(r->inputs); r->inputs = NULL; r->inputs_len = 0;
        if (!lua_istable(L, -1)) return luaL_error(L, "Action inputs must be a JSON object");
    } else {
        lua_newtable(L);
    }
    lua_setglobal(L, "inputs");
    int load_status = luaL_loadbufferx(L, r->source, r->source_len, "<action>", "t");
    free(r->source); r->source = NULL; r->source_len = 0;
    if (load_status != LUA_OK) return lua_error(L);
    lua_callk(L, 0, 1, 0, finish_action);
    return finish_action(L, LUA_OK, 0);
}

/* 0 pending, 1 finished, 2 failed. Resume only queues data; poll runs code. */
int reirin_lua_poll(void *opaque, action_view *view) {
    action_runner *r = opaque;
    if (r->finished || r->failed) goto output;
    enter(r);
    if (check_budget(r)) goto end;
    if (r->pending) goto end;
    if (!r->started) {
        r->started = 1;
        lua_pushcfunction(r->co, run_action);
    }
    int nresults = 0;
    int status = lua_resume(r->co, r->state, 0, &nresults);
    /* Lazy forcing yields pending; hooks yield only after a sticky failure. */
    if (status == LUA_OK) r->finished = 1;
    else if (status != LUA_YIELD) fail_exception(r, r->co);
end:
    leave(r);
output:
    if (r->failed) discard_calls(r);
    if (r->failed || r->finished) {
        clear_arguments(r);
        clear_transient(r);
    }
    *view = (action_view){r->requests, r->queued,
        r->result ? r->result : "", r->result_len,
        r->logs ? r->logs : "", r->logs_len,
        r->message, strlen(r->message)};
    return r->failed ? 2 : r->finished ? 1 : 0;
}

/* Decode every envelope before mutating any handle. Invalid input therefore
 * cannot partially settle a batch. All allocating operations are protected. */
static int settle_batch(lua_State *L) {
    action_runner *r = runner(L);
    lua_newtable(L);
    for (unsigned i = 0; i < r->queued; ++i) {
        decode(L, r->envelopes[i], r->envelope_lengths[i], 1);
        if (!lua_istable(L, -1) || marker(L, -1) != 2)
            return luaL_error(L, "tool result envelope must be an object");
        lua_rawseti(L, 1, i + 1);
    }
    for (unsigned i = 0; i < r->queued; ++i) {
        lua_rawgeti(L, 1, i + 1);
        lua_rawgeti(L, LUA_REGISTRYINDEX, r->handles[i]);
        lua_pushnil(L);
        while (lua_next(L, -3)) {
            lua_pushvalue(L, -2); lua_pushvalue(L, -2); lua_rawset(L, -5);
            lua_pop(L, 1);
        }
        lua_pushnil(L); lua_setmetatable(L, -2);
        luaL_unref(L, LUA_REGISTRYINDEX, r->handles[i]);
        lua_pop(L, 2);
    }
    return 0;
}

/* 0 accepted, 1 no pending batch, 2 invalid envelope/count, 3 byte limit. */
int reirin_lua_resume(void *opaque, const char *const *json, const size_t *lengths, size_t count) {
    action_runner *r = opaque;
    if (!r->pending || r->failed || r->finished) return 1;
    if (count != r->queued) return 2;
    for (size_t i = 0; i < count; ++i) if (lengths[i] > RESULT_LIMIT) return 3;
    enter(r);
    if (check_budget(r)) { leave(r); return 0; }
    r->envelopes = json; r->envelope_lengths = lengths;
    lua_pushcfunction(r->state, settle_batch);
    int status = lua_pcall(r->state, 0, 0, 0);
    r->envelopes = NULL; r->envelope_lengths = NULL;
    if (status != LUA_OK) {
        lua_pop(r->state, 1); leave(r);
        return r->failed ? 0 : 2;
    }
    r->queued = 0; r->pending = 0;
    clear_arguments(r);
    leave(r);
    return 0;
}
