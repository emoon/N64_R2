#!/bin/sh
# Cross-build the host tools for the Replay 2 HPS as static AArch64 binaries in build/r2_host/.
set -eu
cd "$(dirname "$0")"
OUT_DIR="$(cd ../.. && pwd)/build/r2_host"
mkdir -p "$OUT_DIR"
"${AARCH64_CC:-aarch64-linux-gnu-gcc}" -O2 -Wall -Wextra -static n64_host.c -o "$OUT_DIR/n64_host"
ls -lh "$OUT_DIR/n64_host"
