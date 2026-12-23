#ifndef REIRIN_PY_CONFIG_H
#define REIRIN_PY_CONFIG_H
#include <stddef.h>
#include <stdint.h>
#include <alloca.h>
typedef long mp_off_t;
#define MICROPY_CONFIG_ROM_LEVEL MICROPY_CONFIG_ROM_LEVEL_CORE_FEATURES
#define MICROPY_ENABLE_COMPILER (1)
#define MICROPY_ENABLE_GC (1)
#define MICROPY_GC_SPLIT_HEAP (1)
#define MICROPY_GC_SPLIT_HEAP_AUTO (1)
#define MICROPY_NO_ALLOCA (1)
#define MICROPY_STACK_CHECK (1)
#define MICROPY_NLR_SETJMP (1)
#define MICROPY_GCREGS_SETJMP (1)
#define MICROPY_LONGINT_IMPL MICROPY_LONGINT_IMPL_MPZ
#define MICROPY_FLOAT_IMPL MICROPY_FLOAT_IMPL_DOUBLE
#define MICROPY_ERROR_REPORTING MICROPY_ERROR_REPORTING_DETAILED
#define MICROPY_ENABLE_SOURCE_LINE (1)
#define MICROPY_ENABLE_EXTERNAL_IMPORT (0)
#define MICROPY_PY_BUILTINS_EVAL_EXEC (0)
#define MICROPY_PY_BUILTINS_EXECFILE (0)
#define MICROPY_PY_BUILTINS_COMPILE (0)
#define MICROPY_PY_BUILTINS_INPUT (0)
#define MICROPY_PY_IO (0)
#define MICROPY_PY_SYS (0)
#define MICROPY_PY_GC (0)
#define MICROPY_PY_MICROPYTHON (0)
#define MICROPY_PY_OS (0)
#define MICROPY_PY_TIME (0)
#define MICROPY_PY_JSON (1)
#define MICROPY_PY_BUILTINS_STR_UNICODE (1)
#define MICROPY_PY_BUILTINS_SET (1)
#define MICROPY_PY_BUILTINS_SLICE (1)
#define MICROPY_PY_BUILTINS_PROPERTY (1)
#define MICROPY_PY_BUILTINS_DICT_FROMKEYS (1)
#define MICROPY_PY_BUILTINS_MIN_MAX (1)
#define MICROPY_PY_BUILTINS_REVERSED (1)
#define MICROPY_PY_BUILTINS_ROUND_INT (1)
#define MICROPY_PY_BUILTINS_ROUND_FLOAT (1)
#define MICROPY_PY_BUILTINS_STR_CENTER (1)
#define MICROPY_PY_BUILTINS_STR_PARTITION (1)
#define MICROPY_PY_BUILTINS_STR_SPLITLINES (1)
#define MICROPY_PY_BUILTINS_STR_COUNT (1)
#define MICROPY_ENABLE_FINALISER (0)
#define MICROPY_ENABLE_SCHEDULER (0)
#define MICROPY_ROM_TEXT_COMPRESSION (0)
#define MICROPY_MODULE_GETATTR (0)
#define MICROPY_MODULE_BUILTIN_INIT (0)
#define MICROPY_PY_FUNCTION_ATTRS (0)
#define MICROPY_PY_FUNCTION_ATTRS_CODE (0)
#define MICROPY_PERSISTENT_CODE_LOAD (0)
#define MICROPY_PERSISTENT_CODE_SAVE (0)
#define MICROPY_EMIT_X64 (0)
#define MICROPY_EMIT_X86 (0)
#define MICROPY_EMIT_THUMB (0)
#define MICROPY_EMIT_ARM (0)
#define MICROPY_EMIT_XTENSA (0)
#define MICROPY_EMIT_RV32 (0)
#define MICROPY_EMIT_INLINE_THUMB (0)
#define MICROPY_EMIT_INLINE_XTENSA (0)
#define MICROPY_EMIT_INLINE_RV32 (0)
#define MICROPY_MPHALPORT_H "mphalport.h"
/* This expands the upstream extern/definition into a pointer-returning
 * function declaration and every access into a per-worker context dereference. */
#define mp_state_ctx (*reirin_py_context())
#define MICROPY_WRAP_MP_LOAD_GLOBAL(f) reirin_py_load_global_real
void reirin_py_check(void);
void reirin_py_memory_failed(void);
void *reirin_py_alloc_heap(size_t size);
void reirin_py_free_heap(void *ptr);
#define MP_PLAT_ALLOC_HEAP(size) reirin_py_alloc_heap(size)
#define MP_PLAT_FREE_HEAP(ptr) reirin_py_free_heap(ptr)
#define MICROPY_VM_HOOK_INIT reirin_py_check();
#define MICROPY_VM_HOOK_LOOP reirin_py_check();
#define MICROPY_VM_HOOK_RETURN reirin_py_check();
#endif
