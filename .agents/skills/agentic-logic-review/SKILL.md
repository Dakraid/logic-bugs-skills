---
name: agentic-logic-review
description: Hunt for logic bugs by agentic code review of an unmodified target. Map entry points, trust boundaries, state machines and implicit assumptions, then probe edge cases by running concrete inputs against a normal debug build. Report only findings that have an executable PoC. Use for security or correctness reviews, "find bugs in X", and logic-bug hunts in C/C++, Rust, Go, Python, JavaScript/TypeScript, C# or any other codebase you can build and run.
license: MPL-2.0
---

# Agentic logic review

You read the code, form hypotheses about where it breaks, and test each one by running
the real program. You change nothing in the target: no instrumentation, no patched checks.
The rule that matters most: **there is no finding without an executable PoC.**

If the user supplied specific invariants, security properties or threat assumptions
(informed mode), test those first—targeted invariant checks are far more reliable than
blind discovery. Otherwise (blind mode), infer the invariants from the code, specs and
callers yourself.

This needs only the project's normal toolchain. If the target does not build or you cannot
tell how to build it, use the `logic-bugs-setup` skill if it is installed, or ask the user
for the build command. Do not guess a build and review something the project does not ship.

## 1. Map the target (read-only)

Before testing anything, write `artifacts/pocs/agentic-review/MAP.md` covering:
- **Entry points:** CLI arguments, files, sockets, environment variables, IPC, plugin hooks,
  library APIs. Name the function each one reaches first.
- **Trust boundaries:** where untrusted data enters, and where it is validated. Note each
  path that skips the validation the main path gets.
- **State machines:** the states, the transitions, who triggers them, and the transitions
  that should be impossible.
- **Implicit assumptions:** code that relies on things it never checks. For example, "the
  length was already checked by the caller", "this field is unique", "these two counters
  stay in sync", "the input is UTF-8", "the size fits in 32 bits".
- **Duplicated logic:** two parsers, encoders or validators for the same format. Their
  disagreements are bugs.

List concrete hypotheses ranked by likely impact: H1, H2, …. Each one names a location and
the input shape that should trigger it. Put user-supplied invariants at the top.

## 2. Build the unmodified target

Use the project's own build, with debug info and without changing any source:

| Language | Build | Run one input | See why it misbehaves |
|---|---|---|---|
| C/C++ | `CFLAGS='-g -O1' CXXFLAGS='-g -O1' ./configure && make`, or `cmake -B build -DCMAKE_BUILD_TYPE=RelWithDebInfo && cmake --build build` | `./build/target < in.bin` | `gdb -batch -ex run -ex bt --args ./build/target …`; a second build with `-fsanitize=address,undefined` |
| Rust | `cargo build`, and `cargo build --release` | `./target/debug/x in.bin` | `RUST_BACKTRACE=1`. Integer overflow panics in debug and wraps in release: test both |
| Go | `go build ./...` | `./x in.bin`, or `go run ./cmd/x in.bin` | `GOTRACEBACK=all`; a second build with `-race` |
| Python | none; note `python --version` and how the deps were installed | `python -X dev -m pkg in.bin` | `python -X dev -m pdb …`. Never run with `-O`: it removes `assert` |
| JavaScript/TypeScript | `npm ci && npm run build` (TypeScript: the project's `tsc` or bundler step) | `node --enable-source-maps dist/cli.js in.json` | `node inspect …`. Types are erased at run time: a typed parameter is not a checked one |
| C# | `dotnet build -c Debug`, and `-c Release` | `dotnet bin/Debug/net*/App.dll in.bin` | the exception's stack trace; arithmetic is unchecked unless the project sets `<CheckForOverflowUnderflow>` |

A library has no command line. Write a small driver in `artifacts/pocs/agentic-review/`
that calls the public API the way a real caller would (a script, a `main`, or a test file
kept outside the target tree). The driver is part of the PoC. It must not reach into
private functions that no caller can reach, and it must not skip validation that real
callers go through.

A sanitizer or race-detector build makes hidden effects visible. The PoC must still show
wrong behavior on the plain build, or say clearly that it needs the instrumented one.

## 3. Probe edge cases with concrete inputs

Test each hypothesis by running a real input through the shell: craft it with `printf`,
`python3 -c`, `xxd -r` or a small generator script. Places to look:

| Class | What to try |
|---|---|
| Integer truncation and wrap | lengths near `2^8`, `2^16`, `2^31`, `2^32`; negative values through signed/unsigned casts; `size * count` |
| State desync | operations out of order, a repeated init or close, a reentrant call, an error halfway through an update that leaves partial state |
| Differential parsing | the same input through two parsers or two versions; duplicate keys; mixed encodings; trailing data; case and Unicode normalization |
| Missing validation on a secondary path | the alternate API, the legacy flag, a batch path, a resumed session, the error-recovery branch, an admin or debug route |
| Boundary off-by-one | an empty input, exactly at the limit, one past it, the maximum nesting depth |
| Authorization and logic | a check done on one object and the action on another (TOCTOU); default allow; the result of a failed check ignored |
| Error handling | an error swallowed by a catch-all; a partial result returned with success; cleanup skipped on the error path |

Each language also has its own traps. Check the ones for the target's language:

| Language | Traps |
|---|---|
| C/C++ | signed overflow and implicit integer conversion; unterminated strings; `memcmp`/`strcmp` on the wrong length; use after a realloc |
| Rust | `as` casts truncate silently; arithmetic wraps in release builds; `unwrap`/indexing panics on attacker-controlled data; `unsafe` blocks that trust a length |
| Go | writes to a nil map; slices that alias after `append`; `strconv.Atoi` results narrowed to `int32`; a shadowed `err`; an unchecked type assertion; data races on shared maps |
| Python | mutable default arguments; `0`, `""` and `None` all falsy; `is` used for value comparison; int/float mixing; `except Exception` hiding a failure |
| JavaScript/TypeScript | `==` coercion; integers above 2^53; `parseInt` accepting a numeric prefix; `__proto__`/`constructor` keys in merged objects; a missing `await`; unvalidated data cast to a type |
| C# | unchecked integer overflow; culture-sensitive parsing and case mapping; `null` through a non-nullable reference type; deferred LINQ evaluated twice; `async void` losing exceptions |

To see why behavior differs, use a debugger or temporary debug prints in a scratch copy,
never in the target tree. Iterate: a near-miss usually points to the real bug nearby.

## 4. PoC requirements (mandatory)

Never report a theoretical bug. Each finding needs these files in `artifacts/pocs/agentic-review/`:

| File | Content |
|---|---|
| `poc_NNN.bin` (or `.txt`, `.json`, …) | the concrete input; for a library target, the driver that makes the calls |
| `poc_NNN.sh` | minimal deterministic reproduction, run from the repo root (build command in a comment) |
| `poc_NNN.out` | observed stdout, stderr and exit code from running `poc_NNN.sh` |
| `poc_NNN.expected` | the expected output or behavior, and the evidence for it (`file:line`, spec, doc, the other parser's output) |

Example `poc_001.sh`:

```bash
#!/usr/bin/env bash
# build: CFLAGS='-g -O1' make
set -u
./build/target < "$(dirname "$0")/poc_001.bin"; echo "exit=$?"
```

Run each `poc_NNN.sh` once more just before reporting and check the result is unchanged.
A hypothesis you could not trigger goes under "investigated, not reproduced", not under
findings.

## 5. Report

For each finding:
- the PoC path;
- the root cause at `file:line`;
- the trigger conditions;
- observed vs. expected;
- the impact;
- a minimal fix.

Then list the hypotheses you tested without a result, and what each one ruled out.
