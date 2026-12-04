#!/usr/bin/env bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.
#
# Detect the languages in a repo and report, per logic-bug technique, which tools are
# installed and how to install the missing ones. Read-only: it installs nothing.
set -uo pipefail

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  cat <<'USAGE'
Usage: check_tools.sh [REPO_DIR]     (default: current directory)

Prints one row per tool: STATUS, TECHNIQUE, TOOL, and an install hint when it is missing.
STATUS is ok, MISSING, or n/a (no usable tool exists for that language).
Exit status: 0 if nothing is missing, 1 otherwise, 2 on a usage error.

Env: PYTHON  interpreter to probe for atheris, crosshair, mutmut and angr.
             Default: REPO_DIR/.venv/bin/python if it exists, else python3.
USAGE
  exit 0
fi
cd "${1:-.}" || exit 2
if [[ -z ${PYTHON:-} ]]; then
  PYTHON=python3; [[ ! -x .venv/bin/python ]] || PYTHON=.venv/bin/python
fi
export PYTHON

# Tracked and untracked-but-not-ignored files; outside git, everything but the usual vendored dirs.
files=$(git ls-files -co --exclude-standard 2>/dev/null) || files=$(find . -type f \
  -not -path '*/.git/*' -not -path '*/node_modules/*' -not -path '*/.venv/*' -not -path '*/target/*' -not -path '*/vendor/*')
has() { grep -qE "$1" <<< "$files"; }

missing=0 langs=0
row() { printf '%-8s %-9s %-30s %s\n' "$@"; }
lang() { langs=$((langs + 1)); printf '\n== %s\n' "$1"; }
chk() { # technique, tool, test command, install hint
  if bash -c "$3" > /dev/null 2>&1; then
    row ok "$1" "$2" ""
  else
    row MISSING "$1" "$2" "$4"; missing=$((missing + 1))
  fi
}
pip_hint() { echo "$PYTHON -m pip install $1   (or: uv pip install --python $PYTHON $1)"; }
pkg='system package manager (it needs root: give the user the command)'

echo "repo: $PWD"
echo "python probed: $PYTHON"

if has '\.(c|cc|cpp|cxx|h|hh|hpp)$'; then
  lang 'C/C++'
  chk fuzz 'clang + libFuzzer' \
    't=$(mktemp); echo "int LLVMFuzzerTestOneInput(const char *d, long n) { return 0; }" | clang -x c -fsanitize=fuzzer,undefined - -o "$t"; r=$?; rm -f "$t"; exit $r' \
    "clang with compiler-rt: $pkg. Apple clang has no libFuzzer: brew install llvm"
  chk fuzz 'AFL++ (alternative)' 'command -v afl-fuzz && command -v afl-clang-fast' "afl++: $pkg"
  chk symexec 'KLEE (native or Docker)' 'command -v klee || docker info' \
    'start Docker, then: docker pull klee/klee:3.1   (or put a native klee on PATH)'
  chk symexec 'angr (binary-only targets)' '"$PYTHON" -c "import angr"' "$(pip_hint angr); any venv works, pass it as PYTHON="
  chk mutation 'Mull or universalmutator' 'command -v mull-runner || command -v mutate' \
    "Mull: apt repo or brew (see mull.readthedocs.io), none for Arch/Fedora; fallback: $(pip_hint universalmutator)"
  chk review 'gdb or lldb' 'command -v gdb || command -v lldb' "gdb: $pkg"
fi

if has '(^|/)Cargo\.toml$'; then
  lang 'Rust'
  chk fuzz 'cargo-fuzz + nightly' 'cargo fuzz --version && cargo +nightly --version' \
    'cargo install cargo-fuzz && rustup toolchain install nightly'
  chk symexec 'Kani' 'cargo kani --version' 'cargo install --locked kani-verifier && cargo kani setup'
  chk mutation 'cargo-mutants' 'cargo mutants --version' 'cargo install --locked cargo-mutants'
fi

if has '(^|/)go\.mod$'; then
  lang 'Go'
  chk fuzz 'go test -fuzz (Go >= 1.18)' 'go version' "go: $pkg"
  row n/a symexec '-' 'no usable symbolic executor for Go: use fuzz-oracle-loop'
  chk mutation 'gremlins' 'command -v gremlins' 'go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.7.0'
fi

if has '\.py$'; then
  lang 'Python'
  chk fuzz 'Atheris' '"$PYTHON" -c "import atheris"' "$(pip_hint atheris)"
  chk symexec 'CrossHair' '"$PYTHON" -c "import crosshair"' "$(pip_hint crosshair-tool)"
  chk mutation 'mutmut' '"$PYTHON" -c "import mutmut"' "$(pip_hint mutmut)"
fi

if has '(^|/)(package|tsconfig)\.json$|\.(js|mjs|cjs|jsx|ts|mts|cts|tsx)$'; then
  lang 'JavaScript/TypeScript'
  chk fuzz 'Jazzer.js' 'test -x node_modules/.bin/jazzer' 'npm install --no-save @jazzer.js/core   (--save-dev to record it in package.json)'
  row n/a symexec '-' 'no usable symbolic executor for JavaScript: use fuzz-oracle-loop'
  chk mutation 'StrykerJS' 'test -x node_modules/.bin/stryker' \
    'npm install --no-save @stryker-mutator/core   (plus @stryker-mutator/{jest,vitest,mocha}-runner to match the tests)'
fi

if has '\.(cs|csproj|sln|slnx)$'; then
  lang 'C#'
  chk fuzz 'SharpFuzz' 'command -v sharpfuzz' 'dotnet tool install --global SharpFuzz.CommandLine'
  chk fuzz 'libfuzzer-dotnet driver' 'command -v libfuzzer-dotnet || test -x ./libfuzzer-dotnet' \
    'release binary from github.com/Metalnem/libfuzzer-dotnet, or: clang++ -fsanitize=fuzzer libfuzzer-dotnet.cc -o libfuzzer-dotnet'
  row n/a symexec '-' 'no usable symbolic executor for .NET: use fuzz-oracle-loop'
  chk mutation 'Stryker.NET' 'command -v dotnet-stryker || dotnet tool list | grep -q dotnet-stryker' \
    'dotnet tool install --global dotnet-stryker'
fi

((langs)) || echo "no C/C++, Rust, Go, Python, JavaScript/TypeScript or C# sources found: agentic-logic-review and informal-proof-audit still apply"

printf '\n== all languages\n'
row ok review '(nothing to install)' 'agentic-logic-review and informal-proof-audit need only the project build'
chk long-runs 'tmux' 'command -v tmux' "tmux: $pkg (or use nohup, or the agent's background tasks)"

printf '\n%d tool(s) missing. Install only what the techniques you will run need.\n' "$missing"
((missing == 0))
