# Referee corrections to round 1 (measured, not argued)

1. **fd limits: lang-hawk and skeptic are WRONG.** Both ranked "default ulimit
   1024, first crash guaranteed" as the #1 thing that breaks at 10k. Measured
   on this box: `ulimit -n` = 1,048,576 (soft AND hard); fs.file-max is
   effectively unbounded. distsys was right ("~1M, fine"). fd exhaustion is
   NOT the first failure. Remove it from the risk list.

2. **skeptic's compile-storm arithmetic is 12x overstated.** Claimed "2.09
   core-s per warm run x 10k = 5.8 core-hours." 2.09 core-s was the total for
   12 runs, not per run. Measured:
       WARM cache: 0.174 core-s/run -> 10k = 0.48 core-hours = 1.8 min wall on 16 cores
       COLD cache: 14.011 core-s/run -> 10k = 38.9 core-hours = 146 min wall on 16 cores
   So the compile storm is a NON-ISSUE warm and a CATASTROPHE cold. The real
   finding is that GOCACHE warmth is an 80x lever. That is a config decision,
   not an architecture decision.

3. **skeptic's "63 KB was idle agents" charge is half right.** Measured mean
   transcript size: real coding task (60-agent run) = 6.3 KB/agent; trivial
   read task (fanout run) = 11.0 KB/agent. The coding agents' contexts were
   SMALLER, so context growth did not invalidate the comparison at this task
   depth. But the underlying point STANDS for a different reason: the fanout
   agents never spawned `go test`. Transient compiler memory is real and
   absent from the 63 KB figure. The correct statement is "63 KB is the
   agent-loop cost; verification cost is separate and must be budgeted
   separately." skeptic reached a right conclusion via a wrong number.

4. **Still genuinely unmeasured** (nobody gets to assert here): in-process
   memory at n>2000 with real coding tasks; sustained-saturation scheduler
   behavior; actual granted rpm when the 144 Hermes lanes are hot;
   recovery-time distribution under retries=8.
