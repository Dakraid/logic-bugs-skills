---
name: mutation-test-audit
description: Find logic bugs and untested logic with mutation testing. Run a mutation tool over one component (mutmut, StrykerJS, Stryker.NET, cargo-mutants, gremlins, Mull or universalmutator), then triage every surviving mutant by writing the test the specification demands. A test that fails on the unmodified code is a logic bug with a ready PoC. Use for "mutation testing", "how good are these tests", "which logic is untested", and logic-bug hunts in tested Python, JavaScript/TypeScript, C#, Rust, Go or C/C++ code.
license: MPL-2.0
---

# Mutation testing as a logic-bug oracle

A mutation tool makes one small change at a time (`<` becomes `<=`, a call is removed, a
condition is negated) and reruns the tests. A mutant that **survives** marks a place where
the tests cannot tell right from wrong. Nobody has written down what the correct behavior
there is, so that is where a logic bug can sit unnoticed.

For each survivor you write the test that the specification demands. There are three
outcomes:
- the test passes on the original code and fails on the mutant: a test gap, now closed;
- the test **fails on the original code**: a logic bug, and the test is its PoC;
- no input can tell the two versions apart: an equivalent mutant.

The rule that matters most: **take the expected value from the specification, never from
running the current code.** A test that copies today's output can only confirm the code,
bugs included.

## 0. Preconditions

- A test suite that passes on the unmodified code. If there is none, or it fails, stop and
  tell the user: this technique cannot run. The other logic-bug skills still can.
- Work on a dedicated branch with a clean `git status`. Some tools rewrite sources while
  they run.
- A mutation tool for the language:

| Language | Tool | Install |
|---|---|---|
| Python | mutmut (pytest only) | `pip install mutmut` into the project's venv |
| JavaScript/TypeScript | StrykerJS | `npm install --no-save @stryker-mutator/core`, plus `@stryker-mutator/jest-runner`, `vitest-runner` or `mocha-runner` to match the tests |
| C# | Stryker.NET | `dotnet tool install --global dotnet-stryker` |
| Rust | cargo-mutants | `cargo install --locked cargo-mutants` |
| Go | gremlins | `go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.7.0` |
| C/C++ | Mull (Debian/Ubuntu, macOS) | the `mull-<llvm-version>` package from Mull's apt repo or Homebrew tap |
| C/C++ and other languages | universalmutator | `pip install universalmutator` |

  To see what is missing, run `scripts/check_tools.sh` of the `logic-bugs-setup` skill. It
  is installed next to this skill's directory; if it is not there, the table above is all
  you need. Ask the user before you install anything.

## 1. Scope the run

Mutate one component at a time: the module under audit, the files a change touched, or
the code another logic-bug skill flagged. A whole repository takes hours and buries the
interesting survivors.

Run the tests once and note the time. A run costs about that time for every mutant, less
when the tool runs only the tests that cover each mutant. If the estimate is over an hour,
narrow the scope or start it in the background:
`tmux new-session -d -s mutation '<command> 2>&1 | tee artifacts/pocs/mutation/run.log'`.

## 2. Run the tool

| Tool | Scoped run | Where the survivors are |
|---|---|---|
| mutmut | `mutmut run "pkg.parser*"` | `mutmut results`; `mutmut show <name>` prints the diff |
| StrykerJS | `npx stryker run --mutate 'src/parser/**/*.ts' --reporters clear-text,json` | `[Survived]` blocks with the diff in the output; `reports/mutation/mutation.json` |
| Stryker.NET | in the test project's directory: `dotnet stryker -m "**/Parser.cs" -r json -r cleartext` | `StrykerOutput/<time>/reports/mutation-report.json` |
| cargo-mutants | `cargo mutants -f src/parser.rs` | `mutants.out/missed.txt`; diffs in `mutants.out/diff/` |
| gremlins | from the module root: `gremlins unleash -S lc --output=gremlins.json ./internal/parser` | `LIVED` and `NOT COVERED` lines with `file:line:col` |
| Mull | scope via `mull.yml` (`includePaths: [src/parser]`), build with `clang-N -O0 -fpass-plugin=/usr/lib/mull-ir-frontend-N -g -grecord-command-line`, then `mull-runner-N ./test_bin` (or `mull-runner`) | `warning: Survived: Replaced >= with > [cxx_ge_to_gt]` lines |
| universalmutator | `mutate src/foo.c --mutantDir mutants --noCheck`, then `analyze_mutants src/foo.c "make -s && make -s test" --mutantDir mutants --timeout 60` | `notkilled.txt`; `diff src/foo.c mutants/foo.mutant.N.c` |

Notes per tool:
- **mutmut** needs `[tool.mutmut]` with `source_paths = ["src/"]` in `pyproject.toml`, and
  `pytest_add_cli_args_test_selection = ["tests/"]` if the tests are not found. It works
  in a `mutants/` copy. Only code inside functions is mutated.
- **StrykerJS** with no runner plugin runs `npm test` for every mutant. That works
  everywhere but is slow. In the JSON, survivors are `files[*].mutants[]` with
  `status` `"Survived"` or `"NoCoverage"`. Stryker.NET writes the same format.
- **Stryker.NET:** if the test project references several projects, add `-p Name.csproj`.
- **cargo-mutants:** the `-f` glob needs the `.rs` suffix. To scope to a change:
  `git diff main > /tmp/d.diff && cargo mutants --in-diff /tmp/d.diff`.
- **gremlins** runs only the tests of the mutant's own package, so a mutant that another
  package's tests would catch is reported `LIVED`. It prints no diff: read the source at
  the reported position; the mutator name says what changed.
- **Mull:** clang's major version must match the plugin's; Debian/Ubuntu packages install
  versioned `mull-runner-N`, and `-O0` keeps IR mutants aligned with source lines. On macOS
  the plugin is under `/opt/homebrew/lib`. Compile source files separately before linking
  when using `-grecord-command-line`.
- **universalmutator** copies each mutant over the source file and restores it afterwards.
  If a run is killed, restore from `foo.c.um.backup`. It is regex-based and works for most
  languages, so it also covers one the table does not list.

A mutant with no coverage is code that no test executes at all. Treat those as survivors,
and look at them first.

## 3. Triage every survivor

Keep `artifacts/pocs/mutation/SURVIVORS.md`, one row per survivor:

| ID | Location | Mutation | Distinguishing input | Expected (evidence) | Verdict | Test or PoC |
|---|---|---|---|---|---|---|

For each survivor:
1. **Find the distinguishing input:** the input for which the original and the mutant
   behave differently. If none exists, the verdict is `EQUIVALENT`, with the reason. For
   example, in `if (x >= hi) return hi;` the mutant `x > hi` returns the same value at
   `x == hi`.
2. **Find what the result must be** for that input: the docs, a comment, the spec or RFC,
   a sibling implementation, what the callers rely on. Cite it (`file:line` or the
   document). If nothing says, the verdict is `UNSPECIFIED`. Report it as a question for
   the user. Do not invent an answer.
3. **Write the test:** the distinguishing input and the specified result. Run it on the
   unmodified code.
   - It passes: `TEST_GAP`. Run the tool again on the same scope and check that the mutant
     is now killed. Keep the test in a separate commit and offer it to the user.
   - It fails: `BUG`. The code disagrees with its specification. Save the PoC (step 4).
4. **Ask the reverse question:** does the *mutant* match the documentation better than
   the original? Then the original is wrong, whatever the tests say.

Survivors that most often hide a logic bug:
- a boundary mutant (`<` / `<=`) on a limit, size, quota, index or time window;
- a removed or negated validation, permission or signature check. If no test notices that
  the check is gone, verify that the check is reachable and effective at all;
- a removed state update: a cache invalidation, a counter, a "dirty" or "closed" flag;
- a changed value on an error path, or a swallowed error;
- arithmetic in money, size or offset calculations.

## 4. PoC requirements (mandatory)

Every `BUG` needs these files in `artifacts/pocs/mutation/`. A survivor alone is never a
finding.

| File | Content |
|---|---|
| `poc_NNN.<ext>` | the failing test or a small driver, with the distinguishing input |
| `poc_NNN.sh` | runs it against the **unmodified** code, from the repo root |
| `poc_NNN.out` | the observed output and exit code |
| `poc_NNN.expected` | the specified behavior and the evidence for it |

Run each `poc_NNN.sh` once more just before reporting.

## 5. Check the oracles of the other skills (optional)

Mutation testing also measures the invariants you wrote for `fuzz-oracle-loop` or
`symexec-harness`. Use "replay the saved corpus against the oracle build" as the test
command, for example `./fuzz_target -runs=0 corpus/` with universalmutator's
`analyze_mutants`. A mutant of the audited module that survives is a behavior change that
no oracle notices: add the missing invariant before the next long run.

## 6. Clean up and report

Check `git status`: no mutated source may remain, and scratch output (`mutants/`,
`mutants.out/`, `reports/mutation/`, `.stryker-tmp/`, `StrykerOutput/`, `notkilled.txt`,
`killed.txt`) must not be committed.

Report:
- the scope, the tool, and the mutation score before and after;
- each bug: the PoC, the root cause at `file:line`, observed vs. expected, the impact, a fix;
- the test gaps you closed, and the tests you added;
- the unspecified behaviors, as questions for the user;
- the equivalent mutants (a count is enough), and the survivors you did not triage.
