#!/bin/bash
S=/tmp/claude-1000/-home-ubuntu/5760fdec-bd37-4990-8d6b-3b4007aa5073/scratchpad
A=/home/ubuntu/agentfleet
CTX="$(cat $A/BRIEF.md)

# ROUND 1 PANEL RESPONSES
$(for f in $A/r1/*.md; do echo "## panelist: $(basename $f .md)"; cat $f; echo; done)

$(cat $A/CORRECTIONS.md)"
run() {
  $S/pi -p -m openrouter/stealth/ox-alpha -C $A/r2 --system "$2" "$CTX

$3" > $A/r2/$1.md 2>&1
}
run converge "You are the panel chair. You have all five round-1 answers and the referee corrections. Your job: state where the panel AGREES (list it, it is now settled), where it genuinely DISAGREES (and what measurement would settle each dispute), and what everyone MISSED. Do not restate arguments -- adjudicate them." \
"Produce: (a) SETTLED list, (b) DISPUTED list with the decisive experiment for each, (c) MISSED list." &

run buildorder "You are a staff engineer who must ship. Ignore anything that is not actionable this week." \
"Produce a strictly ordered build list. For each item: what, why (cite a measured number), rough effort, and the falsifiable test that proves it worked. Cut anything speculative. Be ruthless about ordering by ROI." &

run lastdefense "You previously argued FOR the OCaml/Pony rewrite and lost on arithmetic. You have now seen every counter-argument and the referee corrections. Concede what is conceded. Then identify the ONE narrow condition under which a non-Go implementation still wins, and state the measurement that would trigger it. If no such condition exists, say so plainly -- that is an acceptable answer." \
"Give your final position in under 300 words." &

run redteam "You are red-teaming the CONVERGED consensus, not the original brief. The panel agreed unanimously not to rewrite and to build a token-bucket scheduler in Go. Consensus is exactly when groupthink hides. What is the panel collectively wrong about?" \
"Name the strongest thing the panel got wrong by agreeing. Be specific and falsifiable." &
wait
