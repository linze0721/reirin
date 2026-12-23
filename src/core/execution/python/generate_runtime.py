"""Apply checked, narrow embedding and C defined-behavior source adaptations."""
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_text()
old = "    .globals = (mp_obj_dict_t *)&MP_STATE_VM(dict_main),"
if source.count(old) != 1:
    raise SystemExit("MicroPython main-module initializer changed")
# Imports are denied by the host-only import implementation. Actual globals
# live in the per-worker context; this unexposed ROM module has no dictionary.
failure = "MP_NORETURN void m_malloc_fail(size_t num_bytes) {"
if source.count(failure) != 1:
    raise SystemExit("MicroPython allocation failure hook changed")
source = source.replace(failure, failure + "\n    reirin_py_memory_failed();")
Path(sys.argv[2]).write_text(source.replace(old, "    .globals = NULL,"))

# Upstream uses wrapped size_t offsets for negative jumps/empty containers.
# Keep those offsets signed so pointer arithmetic is defined with Zig's UBSan.
vm = Path(sys.argv[3]).read_text()
comp_index = "mp_obj_t obj = sp[-(unum >> 2)];"
if vm.count("    size_t slab; ") != 1 or vm.count("sp -= unum - 1;") != 3 or vm.count(comp_index) != 1:
    raise SystemExit("MicroPython bytecode offset sites changed")
vm = vm.replace("    size_t slab; ", "    ptrdiff_t slab; ")
vm = vm.replace("sp -= unum - 1;", "sp -= (ptrdiff_t)unum - 1;")
vm = vm.replace(comp_index, "mp_obj_t obj = sp[-(ptrdiff_t)(unum >> 2)];")
offsets = {
    "fastn[-unum]": (8, "fastn[-(ptrdiff_t)unum]"),
    "sp[-MP_OBJ_ITER_BUF_NSLOTS + 1]": (1, "sp[-(ptrdiff_t)MP_OBJ_ITER_BUF_NSLOTS + 1]"),
    "sp += unum - 1;": (1, "sp += (ptrdiff_t)unum - 1;"),
}
for old, (count, new) in offsets.items():
    if vm.count(old) != count:
        raise SystemExit(f"MicroPython VM offset site changed: {old}")
    vm = vm.replace(old, new)
Path(sys.argv[4]).write_text(vm)

parser = Path(sys.argv[5]).read_text()
signature = "mp_parse_tree_t mp_parse(mp_lexer_t *lex, mp_parse_input_kind_t input_kind) {"
callback = "MP_DEFINE_NLR_JUMP_CALLBACK_FUNCTION_1(ctx, mp_lexer_free, lex);"
if parser.count(signature) != 1 or parser.count(callback) != 1:
    raise SystemExit("MicroPython lexer cleanup callback changed")
wrapper = "static void reirin_lexer_free(void *lex) { mp_lexer_free(lex); }\n\n"
parser = parser.replace(signature, wrapper + signature)
parser = parser.replace(callback, "MP_DEFINE_NLR_JUMP_CALLBACK_FUNCTION_1(ctx, reirin_lexer_free, lex);")
Path(sys.argv[6]).write_text(parser)

# The printer ABI takes void *, not vstr_t *. Calling a cast function pointer
# is undefined behavior and traps under ReleaseSafe's indirect-call checks.
vstr = Path(sys.argv[7]).read_text()
signature = "void vstr_init_print(vstr_t *vstr, size_t alloc, mp_print_t *print) {"
callback = "    print->print_strn = (mp_print_strn_t)vstr_add_strn;"
format_callback = "    mp_print_t print = {vstr, (mp_print_strn_t)vstr_add_strn};"
if vstr.count(signature) != 1 or vstr.count(callback) != 1 or vstr.count(format_callback) != 1:
    raise SystemExit("MicroPython vstr print callback changed")
wrapper = "static void reirin_vstr_print(void *data, const char *text, size_t len) {\n    vstr_add_strn(data, text, len);\n}\n\n"
vstr = vstr.replace(signature, wrapper + signature)
vstr = vstr.replace(callback, "    print->print_strn = reirin_vstr_print;")
vstr = vstr.replace(format_callback, "    mp_print_t print = {vstr, reirin_vstr_print};")
Path(sys.argv[8]).write_text(vstr)

# Keep the const-qualified write callback distinct from the read callback.
# Casting write to the read type changes its function signature, not its ABI.
stream = Path(sys.argv[9]).read_text()
dispatch = """    typedef mp_uint_t (*io_func_t)(mp_obj_t obj, void *buf, mp_uint_t size, int *errcode);
    io_func_t io_func;
    const mp_stream_p_t *stream_p = mp_get_stream(stream);
    if (flags & MP_STREAM_RW_WRITE) {
        io_func = (io_func_t)stream_p->write;
    } else {
        io_func = stream_p->read;
    }"""
invoke = "        mp_uint_t out_sz = io_func(stream, buf, size, errcode);"
if stream.count(dispatch) != 1 or stream.count(invoke) != 1:
    raise SystemExit("MicroPython stream callback dispatch changed")
stream = stream.replace(dispatch, "    const mp_stream_p_t *stream_p = mp_get_stream(stream);")
stream = stream.replace(invoke, """        mp_uint_t out_sz = (flags & MP_STREAM_RW_WRITE)
            ? stream_p->write(stream, buf, size, errcode)
            : stream_p->read(stream, buf, size, errcode);""")
Path(sys.argv[10]).write_text(stream)

# Keyword binding may have no defaults. Start at the one-past end and
# decrement only while consuming an element, never before the allocation.
bytecode = Path(sys.argv[11]).read_text()
defaults = """        mp_obj_t *s = &self->extra_args[n_def_pos_args - 1];
        for (size_t i = n_def_pos_args; i > 0; i--, d++, s--) {
            if (*d == MP_OBJ_NULL) {
                *d = *s;
            }
        }"""
if bytecode.count(defaults) != 1:
    raise SystemExit("MicroPython keyword default pointer changed")
bytecode = bytecode.replace(defaults, """        mp_obj_t *s = &self->extra_args[n_def_pos_args];
        for (size_t i = n_def_pos_args; i > 0; i--, d++) {
            --s;
            if (*d == MP_OBJ_NULL) {
                *d = *s;
            }
        }""")
Path(sys.argv[12]).write_text(bytecode)
