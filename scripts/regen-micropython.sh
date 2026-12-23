#!/bin/sh
# Regenerate the checked-in MicroPython embed inputs, never the fetched sources.
# Dependency: v1.27.0, commit 78ff170de9e32c79db6e64d3e33d2bd60002bdcd.
# Ordinary zig build needs only Zig; this maintenance command needs make/python3.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
port="$root/src/core/execution/python"
dependency=${1:-"$root/zig-pkg/N-V-__8AAMRS9AEqR4q9-VYLfxAf_cm-NruQsNfi8Hh2nomC"}
if [ ! -f "$dependency/ports/embed/embed.mk" ]; then
    printf '%s\n' 'Run zig build --fetch first, or pass the pinned MicroPython source directory.' >&2
    exit 1
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM
make -s -C "$port" -f "$port/Makefile" reirin-headers \
    MICROPYTHON_TOP="$dependency" REIRIN_PY_PORT="$port" \
    BUILD="$work" "CC=${ZIG:-zig} cc"
mkdir -p "$port/generated/genhdr"
for file in runtime.c vm.c parse.c vstr.c stream.c bc.c; do
    cp "$work/$file" "$port/generated/$file"
done
for file in qstrdefs.generated.h moduledefs.h root_pointers.h; do
    cp "$work/genhdr/$file" "$port/generated/genhdr/$file"
done
# Reproducible metadata for this checked-in snapshot, not the enclosing repo git.
printf '%s\n' \
    '// Pinned MicroPython v1.27.0 metadata; regeneration must not read reirin git state.' \
    '#define MICROPY_GIT_TAG "v1.27.0"' \
    '#define MICROPY_GIT_HASH "78ff170de9e32c79db6e64d3e33d2bd60002bdcd"' \
    '#define MICROPY_BUILD_DATE "2026-09-30"' \
    > "$port/generated/genhdr/mpversion.h"
