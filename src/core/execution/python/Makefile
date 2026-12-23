# Only generate the upstream embedding headers; Zig compiles every C source.
MICROPY_ROM_TEXT_COMPRESSION = 0
SRC_QSTR += $(REIRIN_PY_PORT)/bridge.c
CFLAGS += -I$(REIRIN_PY_PORT) -DNDEBUG
include $(MICROPYTHON_TOP)/ports/embed/embed.mk
.PHONY: reirin-headers
reirin-headers: $(GENHDR_OUTPUT)
	python3 $(REIRIN_PY_PORT)/generate_runtime.py $(MICROPYTHON_TOP)/py/runtime.c $(BUILD)/runtime.c $(MICROPYTHON_TOP)/py/vm.c $(BUILD)/vm.c $(MICROPYTHON_TOP)/py/parse.c $(BUILD)/parse.c $(MICROPYTHON_TOP)/py/vstr.c $(BUILD)/vstr.c $(MICROPYTHON_TOP)/py/stream.c $(BUILD)/stream.c $(MICROPYTHON_TOP)/py/bc.c $(BUILD)/bc.c
