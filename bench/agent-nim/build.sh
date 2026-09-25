#!/bin/bash
# Build the minagent-nim binary. Winning footprint flags (see report):
#   --opt:size   smaller code than --opt:speed (174K vs 232K), no runtime cost
#                on this I/O-bound workload
#   --mm:arc     acyclic data (JSON trees, message seqs) needs no cycle
#                collector; ARC is lighter than ORC (PSS 2.4M vs 2.6M)
#   -d:danger    drop runtime checks (release + no bounds/overflow checks)
#   -d:useMalloc use libc malloc directly so RSS/PSS reflect real residency
#   -flto        link-time optimization; --passL:-s strips symbols
#   --threads:on threads for --fleet mode; -d:ssl enables TLS in httpclient
set -e
cd "$(dirname "$0")"
mkdir -p build
nim c -d:release -d:danger --opt:size --mm:arc --threads:on -d:ssl \
  -d:useMalloc --passC:-flto --passL:-flto --passL:-s --hints:off \
  -o:build/minagent-nim minagent.nim
