#!/usr/bin/env bash
# Offline tests for agent-zen. All scenario logic lives in
# test_offline.zen (std.proc + env.fs); this wrapper only compiles the
# runner with the zen toolchain and execs it. Kept as the entry point
# because the repo's verification contract is `./build.sh &&
# ./test_offline.sh`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
ZEN="${ZEN:-$HOME/zenc/zen}"
ZEN_STD="${ZEN_STD:-$HOME/zenc/src}"
BUILD="$ROOT/build"

mkdir -p "$BUILD"

export ZEN_STD
"$ZEN" build "$ROOT" --entry test_offline.zen --emit-c -o "$BUILD/test_offline.c"
cc -O2 "$BUILD/test_offline.c" "$ZEN_STD/std/proc/proc.c" -o "$BUILD/test_offline"

exec "$BUILD/test_offline" "$ROOT"
