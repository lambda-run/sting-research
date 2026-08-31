# Early return for Zen — design and change plan

Status: **design only, not implemented** (see "Why deferred" at the bottom).
Investigated 2026-08-27 against zenc @ STAGE 4 (board green, 529/0).

> Historical compiler-design snapshot. It documents the Stage 4 analysis and
> is not a statement about the current checkout's broader std/compiler status.

## Does Zen already have early return?

Partially. Three non-local exits exist, one family by DESIGN.md ("a
non-escaping closure may return through its caller"):

- `.try()` — intrinsic; unwraps `Ok` or returns the `Err`/`None` from the
  ENCLOSING FUNCTION. Sema: `src/sema/sema_try.zen`; codegen:
  `src/gen/gen_c/gen_c_try.zen` (guard + C `return` of the caller's own Res
  type, with `unwind_to` running defers/drops first).
- `h.break(v)` / `h.next()` — `LoopHandle` intrinsics, `goto`-lowered by
  `gen_c_loop.zen` / `gen_c_handle.zen`; a loop evaluates to `Ok(v)`.
- Tail position — a block's value is its trailing expression (or the last
  `;`-terminated statement, per `walk_stmts` in `src/sema/sema_type.zen:529`).

What does NOT exist: returning a **success** value from the middle of a
function body. There is no `return` keyword — the lexer has no keyword
concept at all; control flow is library/intrinsic-based. Today's
workarounds:

1. Restructure into nested `match` — the pyramid agentfleet's UPGRADE.md
   round 11 explicitly wants eliminated ("EARLY RETURNS / guard clauses").
2. Wrap the body in `loop((h) { ... h.break(v) })` — yields `Ok(v)`, so it
   wraps the result in a `Res` the caller must unwrap, and reads as a loop
   that runs once. agent-zen uses `h.break` only where a real retry loop
   exists (`bench/agent-zen/src/agent.zen:81-126`); guard-style early exits
   are written as inverted nested matches instead (e.g. agent.zen:89-110).

## Proposed syntax

```
return <expr>;
```

A new statement form, keeping Zen's laws:

- **Statement, ends with `;`** — "a statement ends with `;`, a declaration
  does not" (`parse_stmt.zen` header). Never a block's trailing value.
- **Contextual keyword, not a lexer keyword** — recognized with the
  existing `Parser.at_text("return")` hook (precedent: `WILDCARD` in
  `parse_pattern.zen:62`, `parse_type.zen:103`). No lexer change. A
  binding named `return` at statement head becomes the statement; that
  ambiguity is resolved in favor of the keyword and documented.
- **Value is mandatory in v1.** Unit-returning functions fall off the end
  today; `return;` adds a second form for no gain. Revisit later.
- Semantics: the third member of the non-local-exit family. Evaluates the
  expression, runs the SAME scope exit as every other exit
  (`gen_c_own.zen`: defers LIFO, then drops in reverse declaration order),
  and returns from the enclosing function. Legal inside non-escaping
  closures (they return through their caller, exactly like `.try()`);
  meaningless in escaping ones, same as today — no new rule needed.
- Type rule: the expression must reach the enclosing function's declared
  return type by the SAME path the tail uses, including hoisting
  (`return 0;` in a `Res<i32, E>` function is `Ok(0)`, exactly as the tail
  `0;` is — `result.zen`'s "same in returns").

## Exact change list

### 1. AST — `src/std/ast/ast_node.zen` (+ ~8 lines)

```zen
Return* = { value*: ExprId }
```

plus a `Return(Return)` variant on `StmtKind`. Update the node census in
`src/AST_CONTRACT.md` (it enumerates the exact node types).

Consumers of `StmtKind` (found by grep — exhaustive `match` means the
build itself lists every site):

- `src/sema/sema_type.zen:540` `stmt_type` — 4 arms, exhaustive: must add.
- `src/gen/gen_c/gen_c_stmt.zen:416` `stmt` — 4 arms, exhaustive: must add.
- `src/sema/sema_hoist.zen:369` `stmt_tail_expr` — has a `_ => None` arm;
  correct as-is (a `return e;` is never a block's tail value).
- `src/std/parse/parse_stmt.zen` — producer, below.

### 2. Parser — `src/std/parse/parse_stmt.zen` (+ ~25 lines)

In `one_item` (line 123), before the `Ident => p.ident_item(stmts, m)`
dispatch:

```zen
Ident => p.at_text("return").match({
    true  => { p.return_item(stmts, m).try(); Ok(None) },
    false => p.ident_item(stmts, m),
}),
```

New `return_item`: bump, `value = p.expr().try()`, `p.expect_after(
TokenKind.Semicolon, "expected `;` — a statement ends with one ...")`,
`p.push(stmts, StmtKind.Return(Return(value: value)), m)`. Error recovery
is free — `block_here`'s `resume` already contains a bad statement at the
next `;`/`}`. Span includes the `;` via `push` (POSITIONS.md rows 54/55).

### 3. Sema — `src/sema/sema_type.zen`, `sema_decl.zen`, new `sema_return.zen` (+ ~90 lines)

New file `src/sema/sema_return.zen` (STYLE.md one-subject-per-file;
`sema_try.zen` is the template — it is exactly the same shape of rule):

- `return_stmt* = (c :: Checker, at: Span, value: ExprId, ctx: Ctx)
  Res<TyId, AllocError>` — type `value` against `ctx.ret` using the same
  assignable/hoist path as the function tail; on mismatch report with the
  existing `TypeFault(expected: ctx.ret, found: got)` so the diagnostic
  voice matches the tail's. Returns the `()` prim.
- `sema_type.zen:540` `stmt_type`: add arm `Return(r) =>
  c.return_stmt(s.span, r.value, ctx)`.

The one genuinely new sema rule — **definite return vs the tail
obligation**. `sema_decl.zen:625-627` types the body with `block_type`
and then `check_return(body, ctx, got)` holds the body's type to the
declared return. A body ending in `return e;` types as `()` and would
trip that check. Minimal v1:

- `walk_stmts` (`sema_type.zen:529`) already loops the statements; add
  `returned ::= false`, set true on any top-level `Return` arm hit.
- Thread the flag out (e.g. record it on the Checker keyed by BlockId, or
  widen the return to a small struct) so `block_type` / `check_return`
  can skip the tail obligation when the body's top level certainly
  returns.
- v1 limitation, documented: returns inside `match` arms or nested blocks
  do NOT lift the tail obligation — `match({ true => { return 1; },
  false => { return 2; } })` still needs a tail or a top-level return.
  Flow-sensitive coverage is a later stage; the flag keeps v1 honest and
  total.

`sema_effect.zen:30 check_statement` needs no change: its discard check
applies to non-tail statements, and `return`'s type is `()`, which the
discard check already accepts (verify against `check_discarded`).

### 4. Codegen — `src/gen/gen_c/gen_c_stmt.zen` + `gen_c_try.zen` (+ ~50 lines)

- `gen_c_stmt.zen:416` `stmt`: add arm `Return(r) => be.lower_return(s, r, ctx)`.
- `lower_return` lives beside `propagate` in `gen_c_try.zen` — same
  subject ("a guard and a `return` out of the ENCLOSING function") and the
  same three moves:
  1. deliver `r.value` into a temp of the enclosing function's return
     type — reuse `needs_hoist` (`gen_c_hoist.zen`) and
     `write_set_value` (`gen_c_widen.zen`) so a bare `T` builds `Ok(T)`
     byte-identically to the tail path;
  2. `unwind_to` the function frame (`gen_c_own.zen`) — defers LIFO, then
     drops reverse-decl-order, identical to a `.try()` exit;
  3. `return_line(tmp)` (`gen_c_stmt.zen:406`).

### 5. No change needed

- **fmt** — the stage-2 formatter is byte-oriented over the file and does
  not model declarations (STAGE), and its token-stream guard re-lexes; a
  new statement form is just tokens.
- **LSP** — hover/semanticTokens are span-based.
- **Lexer** — `return` stays an `Ident`.

### 6. Tests (the repo's gate discipline — STAGE: every rule needs a
red-capable test)

- `tests/corpus/`: guard-clause program (early return mid-body, result
  printed); hoisting parity (`return 0;` vs tail `0;` in a `Res<i32, E>`
  fn); defer/drop ordering across a return (println in a `@scope` defer,
  assert output order); return through a non-escaping closure
  (`.then(() { return ... })`-style — actually inside a loop body closure).
- `tests/must-fail/`: return-type mismatch message substring; (if kept)
  `return` as a binding name diagnostic.
- Determinism/fixpoint: self-compile must stay byte-identical; then the
  seed is regenerated ("Regenerate, then commit").

### 7. Docs

- `DESIGN.md` non-local-exit paragraph (line ~267): add the third member —
  "`.try()`, `h.break()` and `return` are all this."
- `DESIGN.md` lexical rules or the statement section: `return` as a
  contextual keyword at statement head.

## LOC / effort estimate

| piece | lines |
|---|---|
| AST node + contract | ~10 |
| parser | ~25 |
| sema (new file + stmt_type + walk_stmts flag + check_return hook) | ~90 |
| gen_c (stmt arm + lower_return) | ~50 |
| tests (corpus + must-fail) | ~60 |
| docs | ~20 |
| **total** | **~255** |

Build cycle is cheap (self-compile ~2.5 s; `make test` = 529 corpus /
must-fail / lint / determinism gates), so 1–2 focused sessions for
someone already fluent in this tree.

## Why deferred (not implemented this session)

1. **The definite-return rule is the real design decision**, not the
   syntax. Shipping `return` with only the top-level flag changes what
   `check_return` must accept, and this repo's own history (STAGE:
   match-arm checking silently wrong for weeks) says a half-specified
   typing rule is exactly how silent wrong answers get in. That decision
   deserves the maintainer's call — including whether v1 instead requires
   "body may end without a tail iff a top-level `return` exists".
2. **Process collision:** zenc's law is "Regenerate, then commit" — the
   generated `seed/zen.c` must be committed in the same change, and this
   session may not commit. Landing the compiler change without the seed
   regeneration ships "a seed one change stale", which DESIGN.md names as
   the failure mode.
3. The contextual-keyword ambiguity (`return` as an identifier) and the
   must-fail message wording are small but real maintainer decisions.

Everything above is verified against the tree at STAGE 4; the grep-able
anchors (`parse_stmt.zen:123`, `sema_type.zen:529,540`,
`sema_decl.zen:625-663`, `gen_c_stmt.zen:406,416`, `gen_c_try.zen`,
`gen_c_own.zen`, `parser.zen:184 at_text`) are the exact edit sites.
