# C — what a straight-C fleet runner would actually be
Evaluated against ../features.md (F1–F6, FL1–FL11) and ../structures.md (S1–S15).
No code written. This is the size, shape and risk of the job.
**[M]** measured on this box (gcc 13.3, clang 18.1, OpenSSL 3.0.13, nghttp2 1.59).

> **MEASURED 2026-08-26 [M10]:** built (434 lines, 31 KB dyn binary) and run —
> **12/12** on the live n=12 fleet, **2.10 MB PSS/agent**, the leanest fleet
> measured. §5's risk assessment stands: the build worked, but every parser
> bounds-check in it is still hand-owned. §6's verdict unchanged.

---

# 1. Why C is even on the list

Because ../structures.md turned out to be a document about **structs, arenas,
intrusive lists, ring buffers and a timing wheel**. That is not a workload you
port to C; it is a workload that was already written in C in your head. Every
size in that file was measured with a C `sizeof` program because C is the only
language where the number you write down is the number you get.

The agent (F1–F6) is the easy half and it is not the reason to pick C. The
fleet (FL1–FL11) is the hard half and it is C-shaped.

---

# 2. Feature list, C column

## 2.1 Layer A — the agent

| # | Feature | In C you write | LOC [E] |
|---|---------|----------------|--------:|
| F1 | Agent loop | a state machine (STRUCTURES §2), not a call stack | 250 |
| F2 | Provider adapter | request build + response parse, one provider | 200 |
| F3 | Tools: bash/read/write | `posix_spawn` + pipes + `read`/`write` | 200 |
| F4 | Retry/backoff | 3 fields + decorrelated jitter (S13) | 40 |
| F5 | Compaction | token budget + summarise-the-middle | 120 |
| F6 | Edit matching | fuzzy patch apply | 150 |
| — | **JSON** | **you must supply it** — no stdlib JSON | 0 (vendor) |
| — | **SSE parsing** | line framing over a chunked TLS stream | 120 |
| — | **string buffers** | every append is yours to bound-check | 150 |
|   | | **subtotal** | **~1,230** |

## 2.2 Layer B — the fleet

| # | Feature | Structure | LOC [E] |
|---|---------|-----------|--------:|
| FL1 | Residency | S1 slab arena + S2 bump arena | 150 |
| FL2 | Admission | S3 Vyukov MPMC ring | 120 |
| FL3 | Park/wake | S4 intrusive list | 40 |
| FL4 | Lane selection | S6 DRR + power-of-two | 60 |
| FL5 | AIMD | S5 controller | 80 |
| FL6 | Cooldown | S7 hierarchical timing wheel | 150 |
| FL7 | Fairness | S8 stride + bucket queue | 80 |
| FL8 | Conn pool / H2 | **nghttp2 callbacks** — the big one | 400 |
| FL9 | Verify pool | S10 + `waitpid` reaping | 120 |
| FL10 | Event loop | S11 epoll + per-core threads | 200 |
| FL11 | Telemetry | counters in S5, a dump function | 60 |
|   | | **subtotal** | **~1,460** |

    TOTAL ~2,700 lines of C  [E]
    against Rust minimal 152 (agent only, no fleet layer, no H2, no streaming) [M]
    against pi-go 86,206 (agent + interactive product, no fleet layer)         [M]

The honest comparison is 2,700 C vs "Go minimal 235 + a fleet layer nobody has
written in any language yet." Most of the delta is JSON, SSE, buffer discipline
and nghttp2 callbacks — the four things every other language hands you.

---

# 3. What C makes you supply, and what is already on this box

    need              on this box?                       cost
    ───────────────────────────────────────────────────────────────────────────
    TLS               OpenSSL 3.0.13 [M]                 link it
    HTTP/2 + HPACK    nghttp2 1.59.0 [M]                 link it; callback API
                      (provider negotiates h2 [M] — confirmed usable)
    HTTP/1.1          —                                  ~150 lines, or skip: H2 only
    JSON              ABSENT                             vendor yyjson (~1 file)
                                                          or jsmn (~500 lines, 0 alloc)
    SSE               ABSENT                             ~120 lines
    epoll, posix_spawn, waitpid, timerfd   libc [M]      free
    curl              ABSENT [M]                         don't — it hides the pool

Both load-bearing libraries (TLS, H2) are present and are the *same* libraries
Go and Rust wrap. C is not at an ecosystem disadvantage for this specific
program — the whole external surface is one TLS socket and one HTTP/2 session.
That is unusually favourable, and it is worth being explicit that this is a
property of *this* program, not of C.

---

# 4. Footprint

## 4.1 Measured floors

```
bare C process                 RSS 1.36 MB   PSS 0.11 MB   binary 16 KB   [M]
C + libssl loaded + SSL_CTX    RSS 3.2 MB additional                       [M]
OpenSSL client conn, live      48.2 KB/conn, flat at n=1,000 and n=4,000   [M]
  (vs Go crypto/tls            108.5 KB/conn                               [M])
dynamically-linked C binary
  with -lssl -lcrypto          16,768 bytes                                [M]
```

The 48.2 KB is the number that matters: it is **2.25× better than Go's 108.5 KB**
on the term that ../structures.md §5 identifies as 90% of a non-multiplexed fleet.
And OpenSSL exposes `SSL_MODE_RELEASE_BUFFERS`, which frees record buffers on
idle connections — for a fleet where connections are idle >97% of the time
(2.3% CPU, network-bound) this is close to free memory. [E: unmeasured, one
flag, worth measuring]

## 4.2 Fleet rollup, C, in-process, H2-multiplexed

```
                          n=1,000        n=10,000
  runtime baseline         1.36 MB        1.36 MB   [M]
  libssl + CTX             3.2  MB        3.2  MB   [M]
  S1 agent arena          72    KB      703   KB    [M]
  S2 history arena         9    MB       90   MB    [M]
  S3 ring + S5 + S7        137  KB      137   KB    [M/E]
  S9 TLS × 2 conns          96  KB       96   KB    [M-derived]
  S10 + S11                768  KB      768   KB    [E]
                        ─────────────────────────
  TOTAL                   ~14.6 MB      ~96 MB
  vs Go minimal (measured, process-per-agent)      5.47 MB × N = 54.7 GB @ 10k
  vs Rust minimal (measured, process-per-agent)    0.36 MB × N =  3.6 GB @ 10k
```

Note what dominates: **S2, the conversation history, at 94%.** It is the same
9 KB in every language — it is text, not structure. C's advantage over Rust
in a multiplexed in-process design is therefore ~2 MB out of 96 MB, i.e.
**~2%**, exactly as ../footprint.md §4.1 predicted for that regime.

## 4.3 The one place C wins structurally, not marginally

`mmap` the S1 agent arena `MAP_SHARED` onto a file.

    → FL13 (checkpoint/restart), the largest unowned gap in the design,
      becomes ~10 lines and zero steady-state cost. The kernel writes back
      703 KB of control blocks; on restart you `mmap` the same file and the
      fleet's scheduling state is *already there*.
    → do the same for the S2 history arena (90 MB, append-only, page-aligned)
      and crash recovery is complete.

No GC language can do this without serialising, because their objects contain
pointers and headers that are not valid across a restart. C's control blocks
contain `u32` indices — by design (S1) — so they *are* their own on-disk format.

This is the strongest single argument for C in this document, and it is not a
performance argument.

---

# 5. What C costs you

**1. The attack surface is a streaming parser fed by the network.**
The program's inner loop is: read bytes off a TLS socket → frame SSE → parse
JSON → append to buffers. In C, every one of those is a bounds check you own.
A malformed or truncated stream is not hypothetical — "Stream ended without
`finish_reason`" is a **measured** failure in our own n=60 run [M]. In Go that
was an error value; in C it is a partial buffer with a length field you must
not trust. Mitigation: a zero-copy, zero-alloc parser (jsmn) over a fixed
arena, plus the S15 replay lane fuzzed with truncated captures.

**2. Concurrency is manual and the bugs are silent.**
S3 is a lock-free MPMC ring with sequence-number CAS and cacheline padding.
Written correctly it is 120 lines; written subtly wrongly it works for months.
Go/Rust/OCaml give you a channel. Mitigation: don't write it — at 8.33 req/s a
mutex-guarded array is provably adequate and 20 lines. **The measured request
rate makes the lock-free version unjustifiable.**

**3. No `Result`. The MaxRetries=0 bug class stays representable.**
That defect — a config default nobody set, silently disabling a working retry
loop [M, `coding/session.go:67`] — is exactly the class C cannot help with, and
exactly the class OCaml eliminates (ocaml.md §5).

**4. Build/test ergonomics.** No `cargo test`, no race detector by default
(there is `-fsanitize=thread`, and you will need it), no dependency manager for
the two files you vendor.

---

# 6. Verdict

**C is the right language for ../structures.md and the wrong language for the
whole program.**

Concretely:

    S1, S2, S7, S12, S14  (arenas, timing wheel, interning, mmap checkpoint)
        → C-shaped. In any other language you are fighting the allocator to
          get back to what C gives you by default. The mmap-checkpoint trick
          is genuinely unavailable elsewhere.

    F1–F6, SSE, JSON, H2 callbacks
        → the 60% of the code where C's only contribution is new bug classes,
          on a program that is 97% blocked on the network and can therefore
          afford literally any abstraction.

The measured facts point the same way as ../footprint.md's conclusion: at 8.33
req/s and 2.3% CPU, C's speed is worth nothing, C's 2.25× TLS advantage is
worth ~2% of a multiplexed fleet, and C's real prize (mmap'd checkpointing) is
one subsystem, not a language choice.

**Recommendation: do not write the fleet in C. Write it in Rust, and steal C's
design** — index handles instead of pointers, slab + bump arenas, intrusive
lists, a state machine instead of a task per agent. All of those are expressible
in Rust with the same layout guarantees (`#[repr(C)]`, `u32` handles), and Rust
was already measured at 0.36 MB PSS/agent and 58/60 correct [M].

The one thing that would change this verdict: if FL13 (checkpoint/restart) is
promoted to a hard requirement *and* the fleet must survive kill -9 with zero
lost work, the mmap'd-arena argument gets much stronger, because in Rust you
would write it in `unsafe` blocks that are C with extra steps.

---

# 7. Unmeasured

- `SSL_MODE_RELEASE_BUFFERS` effect on idle-connection RSS (§4.1)
- Established-connection cost after a full handshake + first record read
  (48.2 KB is pre-first-read [M]; ~64 KB [E])
- nghttp2 per-session and per-stream memory (HPACK dynamic tables default
  4 KB each direction [E]) — matters only if muxing is permitted at all
- ~~Whether the provider permits H2 multiplexing~~ — **RESOLVED [M]: ALPN
  negotiates h2, endpoint answers HTTP/2 200.** nghttp2 on this box is
  therefore usable, and §4.2's multiplexed rollup is the live case, not the
  optimistic one. Open: the advertised SETTINGS_MAX_CONCURRENT_STREAMS
