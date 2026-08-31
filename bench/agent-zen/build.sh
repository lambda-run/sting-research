#!/usr/bin/env bash
# Build agent-zen: Zen -> C via the zen compiler, then link with the stdlib
# process floor and OpenSSL. No python, no intermediate manifest: the extern graph
# is the one declared in build.zen (stage-5 runner not yet in the zen binary),
# inlined here — entry src/main.zen, out build/agent-zen.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
ZEN="$HOME/zenc/zen"
BUILD="$ROOT/build"

# External stdlib: directory that contains the `std/` package tree.
# Can be overridden with ZEN_STD; here we point at the real Zen checkout.
# The zen binary resolves std through ZEN_STD itself (the --std flag is gone).
ZEN_STD="${ZEN_STD:-$HOME/zenc/src}"
export ZEN_STD

mkdir -p "$BUILD"

echo "=== zen build ==="
"$ZEN" build "$ROOT/src" --entry main.zen --emit-c -o "$BUILD/agent.c"

echo "=== cc link ==="
cc -O2 "$BUILD/agent.c" \
    "$ZEN_STD/std/proc/proc.c" \
    -lssl -lcrypto \
    -o "$BUILD/agent-zen"

echo "=== built: $BUILD/agent-zen ==="
