# agent-zen — Historical Feasibility Report (Superseded)

> This report records the original Stage 4 blocker analysis. It is no longer
> the current status: Zen now has native process, TCP/TLS, HTTP/1.1, HTTP/2,
> and thread floors, and `src/agent.zen` is a working implementation. The
> current gates are `./build.sh`, `./test_offline.sh`, and the repository's
> conformance validator.

**Verdict: NOT FEASIBLE at the current language maturity. Two independent hard walls, no escape hatch.**

The Zen toolchain is real and works end-to-end (source → C → native binary, verified below). The
agent cannot be built because the language, as shipped today, **cannot open a network connection**
and **cannot execute a subprocess**, and it has **no FFI** with which to borrow either from C. The
agent contract's two load-bearing operations — the HTTPS POST to the model, and the `bash` tool —
each hit a capability that the standard library declares by name but leaves empty ("no floor").

This is a documented wall, not a shortfall of effort. Per the mission's own time-box ("if you
cannot make one successful HTTPS POST — no TLS path, no working FFI — stop and write the report"),
the report is the deliverable.

---

## Compiler under test

- Binary: `~/zenc/zen`, built (self-hosted, emits C).
- Commit: `d61fc116313960d05434d0671b67822262d76039` (`seed: regenerate from committed src, unjamming every gate on the box`).
- Stage: **4** (per `~/zenc/STAGE`: "4 IS THE GRADE, NOT A CLAIM THAT 1-4 ARE FINISHED. Stage 5 (actors, runtime, @meta) has not arrived").
- CLI surface actually implemented (`zen` with no valid arg prints usage):
  ```
  zen build <root> [--entry <file>] --emit-c -o <file.c>
  zen build <root> [--entry <file>] --emit-c-dir <dir>
  zen fmt [--check] <file.zen>...
  ```
  There is **no** `zen run`, no package/link driver, no `build.zen` execution in the real binary —
  the `b.extern` / `b.exe` package graph in `example/build.zen` and `docs/DESIGN.md` is **stage-5
  design, not implemented** (it depends on `@meta`, which "has not arrived").

## The toolchain works (so the wall is about capabilities, not the language)

Compiled and ran a real program. Root must be the std tree with the program named by `--entry`:

```
zen build ~/zenc/src --entry hello.zen --emit-c -o hello.c   # 399 lines of C emitted, 0 diagnostics
cc hello.c -o hellobin
./hellobin
  -> hello from zen
  -> user is ubuntu            # env.var("USER") works; C floor is getenv()
```

So `println`, `Res`/`match`, and `env.var` are genuinely functional. The problem is strictly the
missing capabilities below.

---

## The agent contract vs. what Zen's stdlib provides

The contract needs six things (from the team-lead brief + `bench/spec/tools.json` = tools
`bash`/`read`/`write`/`edit`, + `bench/UPGRADE.md` §6 = HTTPS POST to
`https://openrouter.ai/api/v1/chat/completions`).

| Requirement | Status | Evidence |
|---|---|---|
| (a) **HTTPS POST (TLS)** to the model | **HARD WALL — fatal** | `env.net: Net`, and `Net* = { }` — literally empty. `src/std/env/env.zen` comment: *"The network capability. Same as Fs: named, unspecified, empty."* No socket/connect/TLS anywhere in `src/`. No C floor: the runtime (`src/gen/gen_c/*`, `seed/zen.c`) contains **no** `socket`/`connect`/`bind`/`listen` — grep is clean. |
| (b) JSON parse/encode | **Present** | Native module `std.json`: writer (`write_text`, `Nest`, `obj`, `arr`) + reader (`Reader`, `read`, `JsonFault`). |
| (c) **subprocess exec (`bash` tool)** | **HARD WALL — fatal** | No process/exec capability on `Env` at all. Runtime has **no** `execve`/`execvp`/`fork`/`posix_spawn`/`popen`/`system` — grep of `src/gen` and `seed/zen.c` is clean (the only `execve` in the tree is a *comment* in `env.zen` about argv lifetime). `bash` is one of the 4 mandatory tools, so this alone fails conformance. |
| (d) file read/write | **Present** | `env.fs: Fs` — `read(a, path)`, `write(path, bytes)`, `exists`, `is_dir`, `remove`, `lock`. C floor is `fopen` (confirmed in `gen_c_runtime.zen` and `seed/zen.c`). Covers `read`/`write`/`edit` tools (edit = read+splice+write). |
| (e) env var read | **Present** | `env.var(name) Res<str>`, C floor `getenv` (verified running). |
| (f) concurrency for `--fleet` | **Missing (non-fatal)** | `Threads.spawn` — *"spawn has no floor yet and stays refused."* `env.spawn` (actors) — *"the RUNTIME is not [declared]… refused by name."* Only `Threads.sleep` (nanosleep) exists. `--fleet` would have to be sequential; but this never matters because (a)/(c) block the agent first. |

## The escape hatch is closed: no FFI

The mission's Plan B was C FFI (link OpenSSL/libcurl/jansson) to supply TLS and exec. **It is not
available.** From `~/zenc/example/src/sodium.zen`, verbatim:

> *"there is no way to declare a foreign function yet — the ffi surface is stage 5 in
> docs/PLAN.md — so a body here would be a preview, and nothing in this directory is."*

Consequences:
- The `b.lib` / `b.extern` mechanism in `build.zen` that *names* C libraries to link is itself
  stage-5 design and is not run by the shipped compiler. Even if it were, **Zen source has no
  syntax to declare or call a foreign symbol**, so a linked C function is unreachable from Zen.
- Post-processing the emitted monolithic `out.c` to hand-graft `socket()`/OpenSSL/`execve()` calls
  was considered and rejected: it would make the deliverable a hand-hacked C program, not "pure
  Zen," violating the contract's *"Source must be pure Zen"* rule and defeating the exercise.

There is therefore **no path**, native or foreign, to a TCP socket, to TLS, or to a subprocess.

---

## What would unblock it (exact stdlib signatures needed, in Zen's Env/Res/capability style)

Ranked by leverage. If a Hermes stdlib agent is to help, the single highest-value item is **FFI**;
without it, TLS is effectively unimplementable (a from-scratch TLS 1.2/1.3 stack in Zen is out of
scope for this benchmark).

1. **FFI declaration + the stage-5 link driver (unblocks everything).** The ability to declare a
   foreign function and have `zen build` link named C libs. With it, `curl`/OpenSSL and POSIX
   `posix_spawn` become reachable and both walls fall. This is the documented stage-5 work item.

2. **A process capability on `Env` (for the `bash` tool).** Minimal shape mirroring `Fs`:
   ```
   ProcError* = NotFound | Denied | Failed
   Process* = {
       // run argv, feed `stdin`, capture stdout+stderr, yield exit code.
       // Alloc because captured output is owned bytes (law 1).
       run* = (self: @Self, a: Alloc, argv: Vec<str>, stdin: str)
              Res<Output, ProcError>
   }
   Output* = { code: i32, out: String, err: String }
   // on Env:  proc*: Process,
   ```
   C floor: `posix_spawn` + `pipe` + `waitpid` (or `popen` for a first cut).

3. **A real `Net` capability (for the HTTPS POST).** Even granting FFI for TLS, the Zen-side shape
   would be:
   ```
   NetError* = Refused | Reset | Timeout | Dns | Tls | Failed
   Net* = {
       // blocking TLS client stream to host:port; verifies certs.
       connect_tls* = (self: @Self, a: Alloc, host: str, port: u16)
                      Res<TlsStream, NetError>
   }
   TlsStream* = {
       write* = (self :: @Self, bytes: str) Res<usize, NetError>
       read*  = (self :: @Self, buf :: Vec<u8>, n: usize) Res<usize, NetError>
   }
   // on Env:  net*: Net,   (replacing today's empty `Net* = {}`)
   ```
   Realistically this must sit on an FFI'd libcurl/OpenSSL; a native TLS implementation is not a
   "small stdlib piece."

Each is a genuine new authority with a C floor, i.e. real compiler/runtime work in `~/zenc` — the
mission scoped this as "you MAY request it… do NOT block indefinitely." I have not touched `~/zenc`.

---

## Effort per stage

- **Learn the language** (README, DESIGN FFI/build/actor/thread sections, STYLE, AST_CONTRACT, the
  `example/` project, corpus samples): done. Zen is coherent and the docs are precise.
- **Toolchain up**: `~/zenc/zen` already built; confirmed `--help`/usage, compiled+ran a hello
  world exercising `println` and `env.var`. Working.
- **Stdlib capability audit**: done, table above — grepped `src/std`, the C backend `src/gen`, and
  `seed/zen.c` for every floor.
- **Build the agent**: **not started** — blocked at design time by walls (a) and (c) before any
  agent-loop code could run, and the mission's time-box directs stopping here.

## Bottom line

Zen at stage 4 is a working, self-hosting, C-emitting language with files, env vars, stdin/stdout,
and native JSON — enough for `read`/`write`/`edit`. It is **two whole capabilities and one FFI
mechanism short** of a coding agent: it cannot reach the network (no `Net`, no TLS, no socket
floor) and cannot run a subprocess (no process capability, no `exec` floor), and it has no foreign-
function interface to borrow either from C. These are stage-5 items the language itself documents as
not-yet-arrived. The honest deliverable is this wall.
