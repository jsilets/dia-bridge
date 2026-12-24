#!/bin/sh
# dis.sh BINARY START [COUNT]: disassembles COUNT (default 80) arm64 instructions at START, static only.
s=$(printf '%d' "$2"); n=${3:-80}
exec objdump -d --no-show-raw-insn --start-address=$s --stop-address=$((s + 4 * n)) "$1" | tail -n +7
