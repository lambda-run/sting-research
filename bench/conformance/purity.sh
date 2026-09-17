#!/bin/bash
# purity.sh — assert no source file references another language / sibling impl
cd /home/ubuntu/agentfleet/bench
declare -A SRC=(
 [go]="agent-go/main.go agent-go/main_test.go"
 [rs]="agent-rs/src/main.rs"
 [c]="agent-c/main.c"
 [ml]="$(ls agent-ml/*.ml agent-ml/*.mli 2>/dev/null)"
 [ex]="$(ls agent-ex/lib/*.ex agent-ex/lib/*/*.ex 2>/dev/null)"
 [pony]="$(ls agent-pony/minagent-pony/*.pony 2>/dev/null)"
 [erl]="agent-erl/minagent-erl"
 [nim]="agent-nim/minagent.nim agent-nim/tests.nim"
 [zig]="$(ls agent-zig/src/*.zig 2>/dev/null)"
 [zen]="$(ls agent-zen/src/*.zen 2>/dev/null)"
)
declare -A OTH=(
 [go]='Rust|OCaml|Elixir|Erlang|Pony|\bagent-(rs|c|ml|ex|erl)\b|\bbuilder-'
 [rs]='\bGo\b|OCaml|Elixir|Erlang|Pony|\bagent-(go|c|ml|ex|erl)\b|\bbuilder-'
 [c]='\bGo\b|Rust|OCaml|Elixir|Erlang|Pony|\bagent-(go|rs|ml|ex|erl)\b|\bbuilder-'
 [ml]='\bGo\b|Rust|Elixir|Erlang|Pony|\bagent-(go|rs|c|ex|erl)\b|\bbuilder-'
 [ex]='\bGo\b|Rust|OCaml|Erlang|Pony|\bagent-(go|rs|c|ml|erl)\b|\bbuilder-'
 [pony]='\bGo\b|Rust|OCaml|Elixir|Erlang|\bagent-(go|rs|c|ml|ex|erl)\b|\bbuilder-'
 [erl]='\bGo\b|Rust|OCaml|Elixir|Pony|\bagent-(go|rs|c|ml|ex)\b|\bbuilder-'
 [nim]='\bGo\b|Rust|OCaml|Elixir|Erlang|Pony|Zig|Zen|\bagent-(go|rs|c|ml|ex|erl|zig|zen)\b|\bbuilder-'
 [zig]='\bGo\b|Rust|OCaml|Elixir|Erlang|Pony|Nim|Zen|\bagent-(go|rs|c|ml|ex|erl|nim|zen)\b|\bbuilder-'
 [zen]='\bGo\b|Rust|OCaml|Elixir|Erlang|Pony|Nim|Zig|\bagent-(go|rs|c|ml|ex|erl|nim|zig)\b|\bbuilder-'
)
fail=0
for L in go rs c ml ex pony erl nim zig zen; do
  hits=$(grep -InE "${OTH[$L]}" ${SRC[$L]} 2>/dev/null | grep -viE 'golang|ongoing|category')
  if [ -n "$hits" ]; then echo "IMPURE $L:"; echo "$hits" | sed 's/^/    /'; fail=1
  else echo "PURE   $L"; fi
done
[ $fail -eq 0 ] && echo "ALL PURE" || echo "SOME IMPURE"
