---
name: informal-proof-audit
description: Find logic bugs by writing a structured natural-language correctness proof of a component (Definitions, Assumptions, Lemmas, Theorems), auditing every step against the real source, flagging what cannot be discharged as UNPROVEN_CLAIM_<N>, and trying to falsify each claim with concrete inputs. Use for deep correctness audits of parsers, state machines, protocol or crypto glue, allocators and access-control logic in any language (C/C++, Rust, Go, Python, JavaScript/TypeScript, C#).
license: MPL-2.0
---

# Informal correctness-proof audit

The aim is to find bugs, not to prove correctness. Trying to prove the code correct forces
every assumption to be written down. The steps you cannot justify from the code show where
the bugs are. Each such step becomes a claim, and you attack each claim with a concrete
input.

If the user gave you specific invariants, safety properties or theorems to prove (informed
mode), make those your main theorems first—human-supplied invariants make falsification
dramatically more effective. Otherwise (blind mode), derive the theorems from the code,
docs and callers.

Work one component at a time: one module, parser or state machine. For many components,
run one pass per component.

## 1. Write the proof

Create `artifacts/proofs/<component>_proof.md` with these sections:

```markdown
# <component>: correctness proof
Scope: <files, functions, commit>

## Definitions
D1. Valid input: … (precise, in terms of bytes and fields)
D2. State S = (…); legal transitions: …
D3. Correct output / postcondition: …

## Assumptions
A1. <environment or caller contract> (justification: file:line, or "external contract")

## Lemmas
L1. <statement>
  Pre: …
  Proof: step 1 (file:line) … step k
  ∎

## Theorems
T1. For every input satisfying D1, <function> terminates and returns R satisfying D3.
  Proof: by L1, L2 … ∎
T2. No reachable sequence of operations moves S outside the legal transitions in D2.
```

Cover the core invariants: memory and bounds safety of indexing, termination of loops,
functional correctness (round-trip, output matches the spec), state-machine legality,
authorization ordering, and arithmetic range. In memory-safe languages a bounds error is a
panic or exception instead of corruption, so also prove which errors can escape, and that
no value is `null`/`None`/`undefined` or of an unexpected runtime type where the code
assumes otherwise. For compilers, type checkers or verifiers, state soundness as the main
theorem ("no accepted program violates safety at run time"); a counterexample is a small
program accepted by the checker that misbehaves when run. Each proof step cites the code
that supports it (`file:line`).

## 2. Audit every step against the source

Go through the proof one step at a time against the real implementation, not your memory
of it:
- Does the cited line really do what the step says, on **every** path (including early
  returns, error branches and the 0, 1 and max values)?
- Is each lemma precondition actually established by every caller?
- Is each assumption enforced somewhere, or only hoped for?
- Integer widths, signedness, overflow, aliasing, reentrancy, partial failure: does the
  step still hold?
- Does the step rely on a type annotation that nothing enforces at run time (TypeScript
  types, Python hints, C# nullable annotations), or on behavior that differs between build
  modes (Rust and C# overflow checks, C/C++ `NDEBUG`)?

Anything that cannot be **strictly** discharged from the code gets a flag in the proof:

```markdown
L3. … Proof: … step 2 relies on `len < 2^16` **UNPROVEN_CLAIM_1**: parse_hdr() (src/hdr.c:88)
    reads len as u32 and never bounds it; caller at src/net.c:140 does not either.
```

Number the claims in order. Then add an `## Unproven claims` table to the proof file:

| ID | Claim | Location | Why it is not discharged | Falsification plan | Status |
|---|---|---|---|---|---|

## 3. Falsify each claim with concrete inputs

Build the unmodified target the way the project builds it, with debug info: C/C++ `-g -O1`
(you may also make a sanitizer build), `cargo build`, `go build ./...`,
`dotnet build -c Debug`, the project's `tsc`/bundler step; Python and plain JavaScript need
no build. If you cannot build it, use the `logic-bugs-setup` skill if it is installed, or ask
the user for the build command.

For each `UNPROVEN_CLAIM_<N>`:
1. Work out an input that breaks the claim: the minimal bytes, call sequence or arguments.
2. Run it against the built target from the shell. For a library, write a small driver that
   calls the public API the way a real caller would, and keep it outside the target tree.
3. If the behavior is unintended (wrong output, crash, state desync, bypass, hang), save it
   to `artifacts/pocs/informal-proof/`:
   - `<component>_claim_<N>_poc.bin`: the input (or the driver, with its own extension);
   - `<component>_claim_<N>_poc.sh`: a deterministic repro run from the repo root, with the build command
     in a comment;
   - `<component>_claim_<N>_poc.out`: the observed output and exit code;
   - `<component>_claim_<N>_poc.expected`: the expected behavior and the evidence for it.
4. Update the claim's status:
   - `FALSIFIED (poc path)`;
   - `HOLDS: <the code that actually discharges it, which you missed>`, then fix the proof step;
   - `OPEN: <inputs tried, why inconclusive>`.

A claim is only `FALSIFIED` with a saved PoC that reproduces. Do not stop at the first one:
attempt every claim.

## 4. Report

Summarize the theorems and whether each holds. For each falsified claim give:
- the PoC;
- the root cause at `file:line`;
- observed vs. expected;
- the impact;
- a fix.

Also list the claims still open. The proof file is a deliverable: keep it consistent with
the final statuses.

## Batch use

To audit many components, run one pass per component, for example headless:
`pi -p "Use the informal-proof-audit skill on src/<component>"`, or the matching invocation
for another agent. Each pass writes its own `<component>_proof.md` and `<component>_claim_<N>_*` files,
so passes can run in parallel without colliding.
