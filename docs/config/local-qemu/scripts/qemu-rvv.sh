#!/bin/sh
set -eu

exec qemu-riscv64 -L "${QEMU_LD_PREFIX:-/usr/riscv64-linux-gnu}" -cpu "${QEMU_CPU:-rv64,v=true,vlen=128,vext_spec=v1.0}" "$@"
