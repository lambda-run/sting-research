#!/bin/bash
S=/tmp/claude-1000/-home-ubuntu/5760fdec-bd37-4990-8d6b-3b4007aa5073/scratchpad
A=/home/ubuntu/agentfleet
BRIEF=$(cat $A/BRIEF.md)
run() { # name, system
  $S/pi -p -m openrouter/stealth/ox-alpha -C $A/r1 --system "$2" \
    "$BRIEF

Answer the questions in 'The questions actually up for debate'. Be concrete and brief. Cite the measured numbers. If you think a premise is wrong, say so first." > $A/r1/$1.md 2>&1
}
run lang-hawk "You are a systems performance engineer who has shipped OCaml and Rust in production at a quant firm. Your job is to make the STRONGEST possible case that rewriting this harness in OCaml or Pony is worth it. Do not be polite about it. But do not lie about numbers -- if the case is weak, say exactly how weak and where the remaining real wins are." &
run skeptic "You are a hostile reviewer. Your job is to find what is WRONG with this brief: bad measurements, unjustified conclusions, missing failure modes, hand-waving. Attack the methodology first." &
run distsys "You are a distributed systems engineer who has built rate-limited job schedulers at scale. Focus on the scheduler design, the token bucket, multi-lane routing, and what actually breaks at 10k." &
run protocol "You are a protocol/wire-format engineer. Focus ONLY on question 3: the byte-level map. What does it concretely unlock, what does it cost, and is difftest already enough?" &
run product "You are a pragmatic staff engineer who distrusts scale-for-its-own-sake. Focus on question 4: is 10k agents the right goal at all? What is the user actually trying to buy?" &
wait
