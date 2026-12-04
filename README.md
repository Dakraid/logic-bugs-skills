# logic-bugs-skills

Six Agent Skills for finding logic bugs without a general-purpose bug oracle. Each one uses
the agent's own reasoning as the oracle. Four follow the workflow from
[Anthropic's December 2026 research on discovering logic bugs](https://www.anthropic.com/research/finding-logic-bugs).
`mutation-test-audit` is an addition in the same spirit, and `logic-bugs-setup` prepares a
repository for all of them. They target any coding agent that implements the open Agent
Skills spec (`SKILL.md` directories) and can run local shell commands: Google Antigravity,
Claude Code, OpenAI Codex and Pi (`pi-coding-agent`).

| Skill | Technique | Wall clock |
|---|---|---|
| `logic-bugs-setup` | Detect the repo's languages, check which tools are installed, and guide the user through installing the rest | minutes |
| `agentic-logic-review` | Map the target, form hypotheses, run concrete inputs against a normal debug build; every finding needs a PoC | interactive |
| `informal-proof-audit` | Write a Definitions/Assumptions/Lemmas/Theorems proof, flag `UNPROVEN_CLAIM_<N>`, falsify each claim | interactive |
| `mutation-test-audit` | Run a mutation tool on one component and triage each surviving mutant with a test derived from the specification; a test that fails on the unmodified code is a bug | minutes to hours |
| `fuzz-oracle-loop` | The agent writes inferred invariants as tagged `assert`s; 8 one-hour fuzz slices prune each oracle that fires | about 8 h |
| `symexec-harness` | The agent writes a KLEE, angr, CrossHair or Kani harness with symbolic input and invariant asserts; concrete models are replayed natively | up to 8 h |

In the benchmark from that research, pure agentic review (11/21 blind, 20/21 informed) and
informal proofs (8/21 blind, 21/21 informed) beat the fuzzing and symbolic-execution
pipelines. The fixed harness interfaces of the pipelines limit what hypotheses the agent
can test. Start with `agentic-logic-review` or `informal-proof-audit` (passing any known
invariants or security properties when you have them, since informed runs score 20–21/21).
Use the two 8-hour pipelines for full coverage across the methods. Mutation testing was not
part of that benchmark.

## Language support

| Language | Review and proof | `fuzz-oracle-loop` | `symexec-harness` | `mutation-test-audit` |
|---|---|---|---|---|
| C/C++ | yes | libFuzzer, AFL++ | KLEE; angr for binaries | Mull; universalmutator |
| Rust | yes | cargo-fuzz | Kani | cargo-mutants |
| Go | yes | `go test -fuzz` | none | gremlins |
| Python | yes | Atheris | CrossHair | mutmut |
| JavaScript/TypeScript | yes | Jazzer.js | none | StrykerJS |
| C# | yes | SharpFuzz + libfuzzer-dotnet | none | Stryker.NET |

Go, JavaScript/TypeScript and C# have no maintained symbolic executor that runs from a
shell. `symexec-harness` says so and points to the fuzzer. Review and proof need only the
project's own build, so they also work for languages this table does not list.

## Platforms

- **Linux (Debian/Ubuntu, Arch, Fedora/RHEL, openSUSE):** Full support for all six skills
  and scripts. Package names for `clang` + `compiler-rt`, `afl++`, `gdb` and `tmux` follow
  your distro's package manager. Mull ships apt packages for Debian/Ubuntu only; use
  `universalmutator` or a container on Arch/Fedora/openSUSE.
- **macOS:** All three scripts avoid GNU-only `sed -i`, `mv -t`, `realpath --relative-to`
  and `sha256sum`, and auto-detect `gtimeout` from `brew install coreutils`. Apple Clang
  omits libFuzzer, so install `brew install llvm` for C/C++ libFuzzer. Mull is available
  via its Homebrew tap; AFL++ is Linux-focused (best run in Linux or a container).
- **Windows:**
  - **WSL2 (recommended):** Full support for all six skills, all tools (including AFL++,
    Atheris, Kani, mutmut, Mull, tmux and Docker Desktop KLEE), and Git symlinks.
  - **Native Windows:** `agentic-logic-review`, `informal-proof-audit`, and most of
    `mutation-test-audit` (StrykerJS, Stryker.NET, `cargo-mutants`, `gremlins`,
    `universalmutator`) work directly in PowerShell or cmd. The bash scripts run under Git
    Bash/MSYS2 for native tools (`go test -fuzz`, Jazzer.js, SharpFuzz + `libfuzzer-dotnet.exe`,
    LLVM Clang libFuzzer, CrossHair, angr) and auto-detect `.venv/Scripts/python.exe`.
    POSIX-only tools (`AFL++`, `Atheris`, `Kani`, `mutmut`, `Mull`, `tmux`, and Docker
    KLEE's POSIX uid/path mounts) require WSL2. Note: on native Windows without Developer
    Mode or `git config core.symlinks true`, `.claude/skills` checks out as a text file
    rather than a symlink—use `npx skills add` or copy `.agents/skills` to `.claude/skills`.

## Setting up a target repository

Ask the agent to use `logic-bugs-setup`, or run its script yourself:

```bash
.agents/skills/logic-bugs-setup/scripts/check_tools.sh /path/to/target-repo
```

It lists, for each language it finds, which tools are installed and the install command
for each missing one. It installs nothing. The skill then confirms the build and test
commands, asks before every install, and hands you the commands that need root.

## Layout

```text
.agents/skills/            canonical skills (Antigravity, Codex, Pi scan this)
  logic-bugs-setup/        SKILL.md, scripts/check_tools.sh
  agentic-logic-review/    SKILL.md
  informal-proof-audit/    SKILL.md
  mutation-test-audit/     SKILL.md
  fuzz-oracle-loop/        SKILL.md, scripts/hourly_prune_loop.sh
  symexec-harness/         SKILL.md, scripts/run_klee_or_angr.sh
.claude/skills -> ../.agents/skills   (Claude Code)
.claude/settings.json      allows check_tools.sh, the two long-running scripts and tmux
.codex/config.toml         approval_policy = on-request, sandbox_mode = workspace-write
artifacts/pocs/<technique>/  PoCs: input + repro .sh + observed .out + .expected
artifacts/proofs/            <component>_proof.md from informal-proof-audit
tests/selftest.sh          smoke test for the three scripts
LICENSE                    Mozilla Public License 2.0
```

The `SKILL.md` frontmatter has only `name`, `description` and `license`, all fields of the
open spec, so no runtime rejects or misreads agent-specific fields. Each `name` equals its
directory name, which the `skills` CLI and the spec both expect. Every `SKILL.md` stays
under 500 lines, and the descriptions are short enough for the discovery budgets
(Antigravity 20k tokens, Codex 8k characters).

The PoC dirs under `artifacts/` are created **in the repo being audited**, relative to the
working directory the agent runs in. The `artifacts/` tree here is the template.

## Install

**With the `skills` CLI** ([skills.sh](https://skills.sh), needs Node.js ≥ 22.20). Run it in
the repo you want to audit; add `-g` to install for every project:

```bash
npx skills add Dakraid/logic-bugs-skills                      # choose skills and agents
npx skills add Dakraid/logic-bugs-skills --skill '*' -y       # all six, detected agents
npx skills add Dakraid/logic-bugs-skills --list               # only show what is there
```

A fork, any other Git URL or a local checkout path works in place of
`Dakraid/logic-bugs-skills`. The CLI finds the six skills in
`.agents/skills/`, copies each one with its `scripts/` (the executable bits survive), and
links it into every chosen agent's skill directory. It does not install `.claude/settings.json`,
`.codex/config.toml` or the `artifacts/` template; the skills create `artifacts/` themselves.

Install all six together if you can. Each skill works alone, but `fuzz-oracle-loop`,
`symexec-harness` and `mutation-test-audit` use `check_tools.sh` from `logic-bugs-setup`
when it is installed next to them.

**By hand, globally, for every project:**

```bash
repo=~/Source/logic-bugs-skills     # where this repository is checked out
mkdir -p ~/.agents/skills ~/.claude/skills
for s in logic-bugs-setup agentic-logic-review informal-proof-audit mutation-test-audit \
         fuzz-oracle-loop symexec-harness; do
  ln -sfn "$repo/.agents/skills/$s" ~/.agents/skills/$s   # Antigravity, Codex, Pi
  ln -sfn ../../.agents/skills/$s ~/.claude/skills/$s     # Claude Code
done
```

**By hand, per repository.** Copy or symlink `.agents/skills/` into the target repo, add
`ln -s ../.agents/skills .claude/skills`, and copy `.claude/settings.json` and
`.codex/config.toml` if you want them.

## Runtime dependencies

`check_tools.sh` reports what a given repo needs. The full list:

| Technique | Language | Tool | Install |
|---|---|---|---|
| Fuzzing | C/C++ | libFuzzer (`clang -fsanitize=fuzzer,undefined`), AFL++ | system packages `clang` (with compiler-rt) and `afl++` |
| | Rust | cargo-fuzz | `cargo install cargo-fuzz && rustup toolchain install nightly` |
| | Go | `go test -fuzz` | built into Go ≥ 1.18 |
| | Python | Atheris | `pip install atheris` |
| | JavaScript/TypeScript | Jazzer.js | `npm install --no-save @jazzer.js/core` |
| | C# | SharpFuzz + libfuzzer-dotnet | `dotnet tool install --global SharpFuzz.CommandLine`; driver from `github.com/Metalnem/libfuzzer-dotnet` |
| Symbolic execution | C/C++ | KLEE | `docker pull klee/klee:3.1` (the script uses it when `klee` is not on PATH), or a native `klee` |
| | Rust | Kani | `cargo install --locked kani-verifier && cargo kani setup` |
| | Python | CrossHair | `pip install crosshair-tool` |
| | binaries | angr | `pip install angr` |
| Mutation testing | Python | mutmut | `pip install mutmut` |
| | JavaScript/TypeScript | StrykerJS | `npm install --no-save @stryker-mutator/core` |
| | C# | Stryker.NET | `dotnet tool install --global dotnet-stryker` |
| | Rust | cargo-mutants | `cargo install --locked cargo-mutants` |
| | Go | gremlins | `go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.7.0` |
| | C/C++ | Mull, or universalmutator | Mull's apt repo or Homebrew tap; `pip install universalmutator` |

Atheris, CrossHair and mutmut import the target, so they belong in the target project's
own venv. angr does not: keep it in any venv and pass that interpreter as `PYTHON=` to
`run_klee_or_angr.sh`. For this repo's self-tests:
`uv venv --python 3.12 .venv && uv pip install --python .venv/bin/python angr crosshair-tool atheris`.

Notes:
- angr ≥ 10 ships claripy inside it: use `from angr import claripy`.
- Atheris, Jazzer.js, SharpFuzz and Go's fuzzer stop at the first crash. Run the prune
  loop with `LIBFUZZER_FLAGS=` for the first three and `--engine go` for Go; the loop then
  prunes and restarts the fuzzer within the slice.
- CrossHair only checks functions whose body starts with an `assert`.
- Mull has no package for Arch or Fedora. Use universalmutator there.

## Agent-specific notes

- **Google Antigravity** finds `.agents/skills/` on its own and exposes each skill as
  `/<skill-name>`, or picks it automatically. Start `fuzz-oracle-loop` and `symexec-harness`
  from the Antigravity CLI (`agy`) or a background terminal, so IDE session timeouts do not
  kill the 8-hour runs.
- **Claude Code** reads `.claude/skills/` through the symlink. `.claude/settings.json`
  allows `check_tools.sh`, the two long-running scripts and
  `tmux new-session -d -s fuzz-oracle|symexec|mutation`. Run the long jobs in tmux and have
  Claude inspect `artifacts/pocs/` when they finish. Note: allowing the long-running scripts
  or these tmux sessions means allowing whatever `--build` command or session command the
  agent passes. Only use this in repos where you accept that. Also note that commands
  prefixed with env vars (`SLICES=1 ...`, `PYTHON=...`) will still prompt for approval when
  run directly outside tmux.
- **OpenAI Codex** loads `.agents/skills/` on its own. Call a skill explicitly with
  `$logic-bugs-setup`, `$agentic-logic-review`, `$informal-proof-audit`,
  `$mutation-test-audit`, `$fuzz-oracle-loop` or `$symexec-harness`.
  `.codex/config.toml` sets `approval_policy = "on-request"` and
  `sandbox_mode = "workspace-write"`,
  so Codex can compile and write to `artifacts/`. The workspace-write sandbox may block the
  Docker socket, so start Docker-based KLEE runs in tmux outside the sandbox.
- **Pi** (`pi-coding-agent`) loads `.agents/skills/` itself. Call a skill in the TUI, or run
  headless batch passes, e.g.
  `pi -p "Use the informal-proof-audit skill on src/parser"`, once per component.

## Self-tests

`tests/selftest.sh` runs the scripts on seeded toy bugs in a temp dir and skips the parts
whose tool is missing:
- every `SKILL.md` has a `name` equal to its directory, `license: MPL-2.0`, at most 500 lines
  and a `description` of at most 1024 characters, so `npx skills add` and the spec accept it;
- `check_tools.sh` detects the languages of a probe repo, resolves relative `PYTHON=` paths
  and handles workspace-hoisted Node tools;
- libFuzzer prune loop: the fired INV_01 is pruned, INV_02 and INV_10 survive, plain comments
  mentioning `LLM_ORACLE_ID` are allowed, nested `--work` does not mis-exclude source dirs,
  a rerun with restored oracles prunes again, a blocking non-oracle crash exits early, and an
  oracle wrapped over two lines is rejected;
- AFL++ prune loop: the fired oracle is pruned;
- Go prune loop: two oracles are pruned within one slice, and no failing input is left in
  `testdata/`;
- KLEE (native or Docker) and angr each find the seeded off-by-one, produce `index.tsv`,
  reproduce on the native binary, and KLEE refuses to silently reuse an existing `klee-out`.

Also checked by hand, on toy targets: the prune loop with Atheris, cargo-fuzz, Jazzer.js
4.0 and SharpFuzz 2.3 (all with `LIBFUZZER_FLAGS=` except cargo-fuzz); KLEE on a C++
harness that uses `std::vector`; CrossHair; the scoped run commands of mutmut 3.10,
StrykerJS, Stryker.NET, gremlins 0.7, cargo-mutants and universalmutator; and
`npx skills add` (skills 1.10.1) from GitHub, from a local path and from a Git URL,
installing all six skills and one skill alone.

Not run: the Kani engine of `run_klee_or_angr.sh` and the Mull commands. Both are written
from their documentation.

## License

[Mozilla Public License 2.0](LICENSE). Each script carries the MPL header, and each
`SKILL.md` declares `license: MPL-2.0`.
