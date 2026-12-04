---
name: fuzz-oracle-loop
description: Find logic bugs by writing inferred domain invariants as tagged assert oracles into a fuzz target, then fuzzing in 8 one-hour slices that archive and prune each oracle as it fires. Use when asked to fuzz for logic or semantic bugs (not just crashes) in C/C++ (libFuzzer, AFL++), Rust (cargo-fuzz), Go (go test -fuzz), Python (Atheris), JavaScript/TypeScript (Jazzer.js) or C# (SharpFuzz) code.
license: MPL-2.0
---

# Fuzzing with LLM oracles

A plain fuzzer only reports crashes. Here you supply the bug oracle: you read the code,
infer the invariants it is supposed to keep, and write them as assertions. The fuzzer then
looks for inputs that break them. `scripts/hourly_prune_loop.sh` runs 8 one-hour slices.
When an oracle fires, the script archives the input, removes that oracle (so it cannot hide
the others), rebuilds the target and keeps fuzzing.

Wall-clock time: about 8 hours. Start the loop in the background (step 5) and triage at the end.

## 0. Preconditions

- Work on a dedicated branch (`git switch -c logic-audit/fuzz-oracles`) and **commit the
  oracles before you run the loop**. The loop rewrites source lines in place. With the
  oracles committed, `git diff` shows exactly what was pruned and `git checkout -- <file>`
  brings an oracle back.
- A fuzzer for the target's language:

| Language | Fuzzer | Install |
|---|---|---|
| C/C++ | libFuzzer (`clang -fsanitize=fuzzer,undefined`), or AFL++ | clang with compiler-rt; AFL++ from the system package manager |
| Rust | cargo-fuzz | `cargo install cargo-fuzz && rustup toolchain install nightly` |
| Go | `go test -fuzz` | built into Go ≥ 1.18 |
| Python | Atheris | `pip install atheris` into the venv that can import the target |
| JavaScript/TypeScript | Jazzer.js | `npm install --no-save @jazzer.js/core` |
| C# | SharpFuzz + libfuzzer-dotnet | `dotnet tool install --global SharpFuzz.CommandLine`, `dotnet add package SharpFuzz` in the fuzz project, and the `libfuzzer-dotnet` driver from its releases page |

  To see what is missing, run `scripts/check_tools.sh` of the `logic-bugs-setup` skill. It
  is installed next to this skill's directory; if it is not there, the table above is all
  you need. Ask the user before you install anything, and before you add a dev dependency
  to a manifest they track.
- PoCs go to `artifacts/pocs/fuzz-oracle/` under the target repo root (the script's default).

## 1. Infer invariants

Read the target module before writing any oracle. Look for properties the code relies on
but does not check:

| Kind | Examples |
|---|---|
| State transitions | only `OPEN -> CLOSED` and never back; a counter only increases; a freed handle is never used again |
| Parser bounds | `consumed <= input_len`; the declared length matches the bytes actually read; offsets stay inside the buffer |
| Round-trip | `decode(encode(x)) == x`; `parse(serialize(ast)) == ast`; compress then decompress gives back the input |
| Authorization | an unprivileged path never reaches a privileged branch; an ACL check runs before every mutation |
| Arithmetic | sizes do not wrap; signed and unsigned values agree; results stay within the documented range |
| Cross-structure | cached length == real length; index and data stay in sync; the checksum matches the payload |

Every oracle must be something the code clearly intends, backed by a comment, the docs, a
spec or how callers use it. Do not assert things you merely suspect. Oracles that are wrong
waste whole slices.

Write `artifacts/pocs/fuzz-oracle/ORACLES.md` with one row per oracle: ID, invariant,
where the evidence is (`file:line`, doc or spec), and where you inserted it.

## 2. Insert tagged oracles

Each oracle carries its ID **twice on the same line**:
- in the failure message, so the crash output names it;
- in a trailing comment, so the script can find the line to prune.

| Language | Form (one line each) |
|---|---|
| C/C++ | `assert((consumed <= len) && "LLM_ORACLE_ID:INV_01"); /* LLM_ORACLE_ID: INV_01 */` |
| Rust | `assert!(consumed <= len, "LLM_ORACLE_ID:INV_01"); // LLM_ORACLE_ID: INV_01` |
| Go | `oracle(consumed <= n, "LLM_ORACLE_ID:INV_01") // LLM_ORACLE_ID: INV_01` |
| Python | `assert consumed <= length, "LLM_ORACLE_ID:INV_01"  # LLM_ORACLE_ID: INV_01` |
| JavaScript/TypeScript | `assert(consumed <= len, "LLM_ORACLE_ID:INV_01"); // LLM_ORACLE_ID: INV_01` |
| C# | `Trace.Assert(consumed <= len, "LLM_ORACLE_ID:INV_01"); // LLM_ORACLE_ID: INV_01` |

Per language:
- **Go** has no assert. Add this helper once per package, in its own file such as
  `llm_oracle.go`: `func oracle(ok bool, id string) { if !ok { panic(id) } }`.
- **JavaScript/TypeScript:** `const assert = require("node:assert");` (or
  `import assert from "node:assert";`). `console.assert` does not throw, so do not use it.
- **C#:** `using System.Diagnostics;`. `Trace.Assert` stays active in Release builds and
  ends the process, so no `catch` can swallow it. `Debug.Assert` is compiled out of Release.
- **Python:** never run the target with `-O`. It removes every `assert`.

Rules. The prune step comments out exactly one line, so it relies on these. The script
checks the first one before it starts and refuses to run if a line breaks it:
- One complete statement per line, with both tags on it. Do not let a formatter (gofmt,
  prettier, rustfmt, CSharpier, black) wrap an oracle line.
- Never make the oracle the only statement of a brace-less `if`/`for`/`while`. Add braces.
- IDs are unique, `[A-Za-z0-9_]+`, numbered `INV_01`, `INV_02`, … (`INV_1` and `INV_10` are
  distinct; matching is whole-token).
- Conditions have no side effects and must not change the behavior of the code they check.
- Do not add a variable that only the oracle reads. After pruning it is unused, and Go (or
  a `-Werror` build) then fails to compile. Compute inside the oracle expression.
- The build must keep the oracles active: no `-DNDEBUG`, no release-mode `debug_assert!`.
- An oracle that throws (Python, JavaScript) must not sit inside a catch-all handler of the
  target. Put it after the handler, or in the fuzz target.
- Put oracles in the source, where internal state is visible, or in the fuzz target for
  round-trip and differential checks.

If there is no fuzz target, write one and feed the input to the entry point you are testing:

| Language | Fuzz target |
|---|---|
| C/C++ | `int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)` |
| Rust | `cargo fuzz init`, then `fuzz/fuzz_targets/<name>.rs` with `fuzz_target!(\|data: &[u8]\| { … });` |
| Go | `func FuzzX(f *testing.F) { f.Add([]byte("seed")); f.Fuzz(func(t *testing.T, b []byte) { … }) }` in a `_test.go` file |
| Python | `atheris.Setup(sys.argv, TestOneInput); atheris.Fuzz()`. Import the target inside `with atheris.instrument_imports():`, otherwise there is no coverage feedback |
| JavaScript/TypeScript | `module.exports.fuzz = function (data /* Buffer */) { … };`. Jazzer.js runs JavaScript: compile TypeScript first and fuzz the emitted file |
| C# | a console project whose `Main` calls `Fuzzer.LibFuzzer.Run(span => { … });`. Catch only the exceptions the API documents |

Seed `corpus/` (or `--corpus`) with a handful of small valid inputs from the project's test
fixtures so the fuzzer gets past header validation and exercises deeper logic quickly.

## 3. Build and smoke-test

Build once by hand, e.g.
`clang -g -O1 -fsanitize=fuzzer,undefined fuzz_target.c src/*.c -o fuzz_target`.
Then run a short loop with the flags for your fuzzer from step 4:

```bash
SLICES=1 SLICE_SECONDS=60 <skill-dir>/scripts/hourly_prune_loop.sh \
  --build '<build cmd>' --fuzz ./fuzz_target --src src --src fuzz_target.c \
  --out .fuzz-oracle-smoke --work .fuzz-oracle-smoke/work
```

An oracle that fires within seconds is suspicious. Read its PoC: if the oracle is wrong,
fix or delete it and record why in ORACLES.md. Then `rm -rf .fuzz-oracle-smoke`, and
`git checkout -- <file>` to restore the lines the smoke run pruned.

## 4. Script reference

```
[ENV...] hourly_prune_loop.sh --build CMD --fuzz CMD [--src PATH]... [--replay 'CMD @@']
                              [--engine libfuzzer|afl|go] [--afl-target 'CMD @@']
                              [--go-fuzz FuzzName] [--go-pkg ./pkg]
                              [--corpus DIR] [--out DIR] [--work DIR]
env: SLICES=8 SLICE_SECONDS=3600 REPLAY_TIMEOUT=30 LIBFUZZER_FLAGS="-fork=1 -ignore_crashes=1 ..."
```

`--build` is run first and again after every prune. `--src` limits where the script looks
for oracle lines; pass the directories that hold them. Any env setting (such as
`LIBFUZZER_FLAGS=`) goes **before** the script path.

| Fuzzer | Leading env | Flags |
|---|---|---|
| libFuzzer (C/C++) | *(default)* | `--build 'clang -g -O1 -fsanitize=fuzzer,undefined … -o fuzz_target' --fuzz ./fuzz_target` |
| AFL++ (C/C++) | *(default)* | `--engine afl --build 'afl-clang-fast -g -O1 … -o target' --afl-target './target @@'` (omit `@@` if the target reads stdin) |
| cargo-fuzz | *(default)* | `--build 'cargo +nightly fuzz build x' --fuzz 'cargo +nightly fuzz run x --' --replay 'cargo +nightly fuzz run x @@'` |
| Go | *(default)* | `--engine go --build 'go vet ./pkg' --go-fuzz FuzzX --go-pkg ./pkg` |
| Atheris | `LIBFUZZER_FLAGS=` | `--build 'python -m py_compile fuzz_x.py' --fuzz 'python fuzz_x.py'` |
| Jazzer.js | `LIBFUZZER_FLAGS=` | `--build 'npm run build' --fuzz 'npx jazzer ./fuzz_x --sync --'` (plain JS: `--build 'node --check src/x.js'`; drop `--sync` for an async target) |
| SharpFuzz | `LIBFUZZER_FLAGS=` | `--build '<publish and instrument, see below>' --fuzz './libfuzzer-dotnet --target_path=dotnet --target_arg=bin/Fuzz.dll'` |

SharpFuzz build command: `dotnet publish Fuzz.csproj -c Release -o bin && sharpfuzz bin/<Target>.dll`.
`sharpfuzz` rewrites the DLL in place, so instrument the library under test, not `Fuzz.dll`,
and always publish first so it starts from a fresh DLL.

libFuzzer's fork mode (the default `LIBFUZZER_FLAGS`) keeps fuzzing through crashes for a
whole slice. Atheris, Jazzer.js, SharpFuzz and Go stop at the first crash instead. For them
the script prunes the fired oracle at once, rebuilds and restarts the fuzzer inside the
same slice.

Each time the fuzzer stops, the script:
1. replays each new crash and reads `LLM_ORACLE_ID:<ID>` from the output;
2. keeps one PoC per signature as `poc_NNN.bin`, `poc_NNN.sh` (repro) and `poc_NNN.out`
   (observed output and exit code);
3. rewrites the triggered lines as `// PRUNED_ORACLE …` (Python: `pass  # PRUNED_ORACLE …`);
4. rebuilds and resumes.

For Go, `poc_NNN.bin` is the corpus file `go test` wrote (text, `go test fuzz v1`). The
script moves it out of `testdata/fuzz/`, and the repro copies it back for one run.

Crashes with no oracle ID (sanitizer findings, panics, uncaught exceptions) are archived
but nothing is pruned. With a fuzzer that stops at the first crash, such a crash can block
the run: the script exits when the fuzzer dies early without a new finding. Triage that
PoC, then fix or guard the crash on your audit branch and start the loop again.
`index.tsv` and `pruned.tsv` in the out dir record everything.

## 5. Launch in the background

```bash
tmux new-session -d -s fuzz-oracle \
  '<skill-dir>/scripts/hourly_prune_loop.sh --build "<cmd>" --fuzz ./fuzz_target --src src \
   2>&1 | tee artifacts/pocs/fuzz-oracle/loop.log'
```

Do not block the agent session for 8 hours. Check back with `tail artifacts/pocs/fuzz-oracle/loop.log`
or `tmux capture-pane -pt fuzz-oracle`. Without tmux, use `nohup … &` or the agent's own
background-task feature.

## 6. Triage (required)

A fired oracle is a hypothesis, not yet a bug. For every row in `index.tsv`:
1. Read `poc_NNN.out` and work out why the invariant broke for this input.
2. Decide whether the oracle was wrong (your inference was mistaken) or the code is wrong.
3. Check for real impact on the **unmodified** code. Build it in a separate worktree, so
   the audit branch and a loop that is still running stay untouched:
   `git worktree add ../<repo>-clean <base-commit>`. Replay the input there through the
   real entry point and look for wrong output, a desync or a bypass.
4. For each confirmed bug, add `poc_NNN.expected` saying what the correct behavior is and
   why (cite `file:line`, the spec or the doc). Put observed vs. expected in the report.

Report: confirmed bugs (PoC, root cause, impact, suggested fix), oracles that turned out
wrong (with the reason), and oracles that never fired.
