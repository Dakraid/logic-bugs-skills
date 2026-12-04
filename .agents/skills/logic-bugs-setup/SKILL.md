---
name: logic-bugs-setup
description: Set up a repository for the logic-bug skills (agentic-logic-review, informal-proof-audit, fuzz-oracle-loop, symexec-harness, mutation-test-audit). Detect its languages, check which fuzzers, symbolic engines and mutation tools are installed, give the install command for each missing one, and guide the user through the choices that are theirs. Use before the first logic-bug hunt in a repo, when a tool is missing or the build fails, or when asked which technique fits a C/C++, Rust, Go, Python, JavaScript/TypeScript or C# codebase.
license: MPL-2.0
---

# Tooling setup for the logic-bug skills

The goal is a repo where the chosen techniques run: the build and the tests are known to
work, every needed tool is installed, and the user has agreed to each change that is
theirs to decide. Install only what the chosen techniques need.

## 1. Detect

```bash
<skill-dir>/scripts/check_tools.sh [REPO_DIR]
```

It finds the languages in the repo and prints one row per tool: `ok`, `MISSING` with an
install hint, or `n/a` where no usable tool exists. It changes nothing. Python tools are
probed in `REPO_DIR/.venv/bin/python` (or `REPO_DIR/.venv/Scripts/python.exe` on Windows
Git Bash) if that exists, else `python3`; set `PYTHON=` to probe another interpreter. For a
monorepo, run it once per package directory.

## 2. Choose the techniques

| Language | Review and proof | `fuzz-oracle-loop` | `symexec-harness` | `mutation-test-audit` |
|---|---|---|---|---|
| C/C++ | yes | libFuzzer, AFL++ | KLEE; angr for binaries | Mull; universalmutator |
| Rust | yes | cargo-fuzz | Kani | cargo-mutants |
| Go | yes | `go test -fuzz` | none | gremlins |
| Python | yes | Atheris | CrossHair | mutmut |
| JavaScript/TypeScript | yes | Jazzer.js | none | StrykerJS |
| C# | yes | SharpFuzz | none | Stryker.NET |

How to choose:
- `agentic-logic-review` and `informal-proof-audit` need only the project's own build.
  They work for any language, and they are the place to start.
- `mutation-test-audit` needs a test suite that passes. It takes minutes to hours.
- `fuzz-oracle-loop` runs about 8 hours and needs an entry point that takes bytes.
- `symexec-harness` runs up to 8 hours and pays off for small, pure, arithmetic-heavy
  functions. Where the table says "none", say so and use the fuzzer instead.

If the user did not say which techniques they want, recommend review or proof first and
ask whether they also want the long-running ones.

## 3. Confirm the build and test commands

Find them in the README, the CI config, the `Makefile`, `package.json` scripts,
`Cargo.toml`, `*.csproj`, `pyproject.toml` or `go.mod`. Run the build and the tests once,
unchanged. Then write what worked to `artifacts/SETUP.md`: the build command, the test
command and how long it takes, the entry points, and the interpreter or toolchain version.
Later runs and the other skills reuse it instead of rediscovering the commands.

Ask the user instead of guessing when:
- there are several plausible build configurations, or none is documented;
- the build or the tests fail before you changed anything (ask whether that is known);
- the build needs credentials, a private registry, or a service you cannot reach.

## 4. Install what is missing

Ask before every install, one question at a time, with your recommendation first. Say what
will be installed, where it goes, and roughly how large it is. Who does what:

| Kind of install | Who runs it |
|---|---|
| Needs root or the system package manager (clang, AFL++, gdb, tmux, Docker, Mull, coreutils) | The user. Give them the exact command for their OS and wait |
| Into the user's home (`cargo install`, `go install`, `dotnet tool install --global`, `docker pull`) | You, after the user agrees |
| Into the project's environment without touching tracked files | You, after the user agrees |
| Changes a tracked file (`package.json`, a lockfile, `pyproject.toml`, `.config/dotnet-tools.json`) | Only if the user asks for it. Prefer the forms below |

Installs that leave tracked files alone:

| Tool | Command |
|---|---|
| Atheris, CrossHair, mutmut | `.venv/bin/python -m pip install atheris crosshair-tool mutmut` in the project's own venv. They import the target, so they need its dependencies |
| angr | Any venv, best one outside the repo (it is large): `python3 -m venv ~/.venvs/angr && ~/.venvs/angr/bin/pip install angr`, then `PYTHON=~/.venvs/angr/bin/python` |
| Jazzer.js, StrykerJS | `npm install --no-save @jazzer.js/core @stryker-mutator/core`. A later `npm ci` removes them again |
| cargo-fuzz, Kani, cargo-mutants | `cargo install cargo-fuzz && rustup toolchain install nightly`; `cargo install --locked kani-verifier && cargo kani setup`; `cargo install --locked cargo-mutants` |
| gremlins | `go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.7.0` |
| SharpFuzz | `dotnet tool install --global SharpFuzz.CommandLine`. The `libfuzzer-dotnet` driver is a release binary from `github.com/Metalnem/libfuzzer-dotnet`, or build it: `clang++ -fsanitize=fuzzer libfuzzer-dotnet.cc -o libfuzzer-dotnet` |
| Stryker.NET | `dotnet tool install --global dotnet-stryker` |
| KLEE | `docker pull klee/klee:3.1` (several GB) |
| universalmutator | `pip install universalmutator` in any venv |

Platform notes:
- **macOS:** install `brew install coreutils` (for `gtimeout`) and `brew install llvm`
  (Apple Clang has no libFuzzer). Mull is available via its Homebrew tap.
- **Linux:** Mull has apt packages for Debian/Ubuntu only; on Arch, Fedora or openSUSE use
  `universalmutator` or run Mull in a container.
- **Windows:** recommend **WSL2** for full coverage. Native Windows supports review, proof,
  StrykerJS, Stryker.NET, `cargo-mutants`, `gremlins`, `universalmutator`, and (via Git
  Bash) `go test -fuzz`, Jazzer.js, SharpFuzz, LLVM libFuzzer, CrossHair and angr;
  POSIX-only tools (`AFL++`, `Atheris`, `Kani`, `mutmut`, `Mull`, `tmux`, Docker KLEE
  mounts) require WSL2.

Some setups add files to the repo: a fuzz target, `cargo fuzz init` (a `fuzz/` crate), a
C# fuzz project, a `[tool.mutmut]` section. Keep them on the audit branch and tell the
user they exist.

When an install fails or you are not allowed to run it (no network, a sandbox, no Docker
socket), do not work around it. Show the user the command and the error, and offer the
techniques that need nothing more.

## 5. Verify

Run `check_tools.sh` again: every row for the chosen techniques must say `ok`. Then do the
short trial each skill describes before its long run: the one-minute smoke loop of
`fuzz-oracle-loop`, `TIMEOUT=300` for `symexec-harness`, one file for `mutation-test-audit`.

## 6. Output and scratch directories

The skills write findings to `artifacts/pocs/<technique>/` and proofs to
`artifacts/proofs/`, relative to the repo root. Ask the user whether `artifacts/` should be
committed. Keep the scratch directories out of git without editing the project's
`.gitignore`:

```bash
printf '%s\n' .fuzz-oracle-work/ .fuzz-oracle-smoke/ .symexec-work/ corpus/ mutants/ \
  'mutants.out*/' reports/mutation/ .stryker-tmp/ StrykerOutput/ >> .git/info/exclude
```

Finish by telling the user which techniques are ready, which are not and why, and what
they still have to install themselves.
