#!/usr/bin/env bash
# run.sh — thin wrapper: the fleet runner is a Zen program (fleet.zen).
# Rebuilds bench/fleet when fleet.zen is newer, then execs it.
# Interface (unchanged): run.sh <fleetdir> <n> <procpattern> <cmd-template...>
#   template words {DIR} and {PROMPT} are substituted per agent.
set -euo pipefail
B="$(cd "$(dirname "$0")" && pwd)"
if [ ! -x "$B/fleet" ] || [ "$B/fleet.zen" -nt "$B/fleet" ]; then
  ZEN_STD="${ZEN_STD:-$HOME/zenc/src}"
  export ZEN_STD
  "$HOME/zenc/zen" build "$B" --entry fleet.zen --emit-c -o "$B/fleet.c"
  cc -O2 "$B/fleet.c" "$ZEN_STD/std/proc/proc.c" -o "$B/fleet"
fi
exec "$B/fleet" "$@"
