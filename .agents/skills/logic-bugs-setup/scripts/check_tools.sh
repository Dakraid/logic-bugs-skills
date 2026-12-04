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

Env: PYTHON  interpreter to probe for atheris, crosshair, mutmut, universalmutator and angr.
             Default: REPO_DIR/.venv/bin/python (or .venv/Scripts/python.exe on Windows) if
             present, else python3.
USAGE
  exit 0
fi

# Resolve a caller-supplied relative PYTHON path before changing directories.
if [[ -n ${PYTHON:-} && $PYTHON == */* && $PYTHON != /* ]]; then
  if [[ -e $PYTHON ]]; then
    PYTHON="$(cd "$(dirname "$PYTHON")" && pwd)/$(basename "$PYTHON")"
  fi
fi

cd "${1:-.}" || exit 2
if [[ -z ${PYTHON:-} ]]; then
  if [[ -x .venv/bin/python ]]; then
    PYTHON=.venv/bin/python
  elif [[ -x .venv/Scripts/python.exe ]]; then
    PYTHON=.venv/Scripts/python.exe
  elif command -v python3 >/dev/null 2>&1; then
    PYTHON=python3
  else
    PYTHON=python
  fi
fi
export PYTHON

# Tracked and untracked-but-not-ignored files; outside git, everything but the usual vendored dirs.
files=$(git ls-files -co --exclude-standard 2>/dev/null) || files=$(find . -type f \
  -not -path '*/.git/*' -not -path '*/node_modules/*' -not -path '*/.venv/*' -not -path '*/target/*' -not -path '*/vendor/*')
has() { grep -qE "$1" <<< "$files"; }

# Walk up from $PWD to find a locally installed or workspace-hoisted Node CLI binary.
has_node_bin() {
  local dir=$PWD name=$1
  while true; do
    if [[ -x "$dir/node_modules/.bin/$name" || -x "$dir/node_modules/.bin/$name.cmd" ]]; then
      return 0
    fi
    [[ $dir == "$(dirname "$dir")" ]] && return 1
    dir=$(dirname "$dir")
  done
}
export -f has_node_bin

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
  chk fuzz 'AFL++ (alternative)' 'command -v afl-fuzz && command -v afl-clang-fast' "afl++: $pkg (Linux/WSL2)"
  chk symexec 'KLEE (native or Docker)' \
    'command -v klee || (docker info && docker image inspect "${KLEE_IMAGE:-klee/klee:3.1}")' \
    'start Docker, then: docker pull klee/klee:3.1   (or put a native klee on PATH)'
  chk symexec 'angr (binary-only targets)' '"$PYTHON" -c "import angr"' "$(pip_hint angr); any venv works, pass it as PYTHON="
  chk mutation 'Mull or universalmutator' \
    'command -v mull-runner || compgen -c mull-runner- || command -v mutate || test -x "$(dirname "$PYTHON")/mutate" || "$PYTHON" -c "import universalmutator"' \
    "Mull: apt repo or brew (see mull.readthedocs.io), none for Arch/Fedora; fallback: $(pip_hint universalmutator)"
  chk review 'gdb or lldb' 'command -v gdb || command -v lldb' "gdb: $pkg"
fi

if has '(^|/)Cargo\.toml$'; then
  lang 'Rust'
  chk fuzz 'cargo-fuzz + nightly' 'cargo fuzz --version && cargo +nightly --version' \
    'cargo install cargo-fuzz && rustup toolchain install nightly'
  chk symexec 'Kani' 'cargo kani --version' 'cargo install --locked kani-verifier && cargo kani setup (Linux/macOS/WSL2)'
  chk mutation 'cargo-mutants' 'cargo mutants --version' 'cargo install --locked cargo-mutants'
fi

if has '(^|/)go\.mod$'; then
  lang 'Go'
  chk fuzz 'go test -fuzz (Go >= 1.18)' \
    'go version | awk "{for(i=1;i<=NF;i++) if(\$i~/^go[0-9]+\\.[0-9]+/){sub(/^go/,\"\",\$i); split(\$i,v,\".\"); exit !(v[1]>1 || (v[1]==1 && v[2]>=18))}} {exit 1}"' \
    "go >= 1.18: $pkg"
  row n/a symexec '-' 'no usable symbolic executor for Go: use fuzz-oracle-loop'
  chk mutation 'gremlins' 'command -v gremlins' 'go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.7.0'
fi

if has '\.py$'; then
  lang 'Python'
  chk fuzz 'Atheris' '"$PYTHON" -c "import atheris"' "$(pip_hint atheris) (Linux/macOS/WSL2)"
  chk symexec 'CrossHair' '"$PYTHON" -c "import crosshair"' "$(pip_hint crosshair-tool)"
  chk mutation 'mutmut' '"$PYTHON" -c "import mutmut"' "$(pip_hint mutmut) (Linux/macOS/WSL2)"
fi

if has '(^|/)(package|tsconfig)\.json$|\.(js|mjs|cjs|jsx|ts|mts|cts|tsx)$'; then
  lang 'JavaScript/TypeScript'
  chk fuzz 'Jazzer.js' 'has_node_bin jazzer' 'npm install --no-save @jazzer.js/core   (--save-dev to record it in package.json)'
  row n/a symexec '-' 'no usable symbolic executor for JavaScript: use fuzz-oracle-loop'
  chk mutation 'StrykerJS' 'has_node_bin stryker' \
    'npm install --no-save @stryker-mutator/core   (plus @stryker-mutator/{jest,vitest,mocha}-runner to match the tests)'
fi

if has '\.(cs|csproj|sln|slnx)$'; then
  lang 'C#'
  chk fuzz 'SharpFuzz' 'command -v sharpfuzz' 'dotnet tool install --global SharpFuzz.CommandLine'
  chk fuzz 'libfuzzer-dotnet driver' 'command -v libfuzzer-dotnet || test -x ./libfuzzer-dotnet || test -x ./libfuzzer-dotnet.exe' \
    'release binary from github.com/Metalnem/libfuzzer-dotnet, or: clang++ -fsanitize=fuzzer libfuzzer-dotnet.cc -o libfuzzer-dotnet'
  row n/a symexec '-' 'no usable symbolic executor for .NET: use fuzz-oracle-loop'
  chk mutation 'Stryker.NET' 'command -v dotnet-stryker || dotnet tool list | grep -q dotnet-stryker' \
    'dotnet tool install --global dotnet-stryker'
fi

((langs)) || echo "no C/C++, Rust, Go, Python, JavaScript/TypeScript or C# sources found: agentic-logic-review and informal-proof-audit still apply"

printf '\n== all languages\n'
row ok review '(nothing to install)' 'agentic-logic-review and informal-proof-audit need only the project build'
chk long-runs 'timeout (or gtimeout)' 'command -v timeout || command -v gtimeout' \
  "GNU coreutils: $pkg (macOS: brew install coreutils)"
chk long-runs 'tmux' 'command -v tmux' "tmux: $pkg (or use nohup, or the agent's background tasks)"

printf '\n%d tool(s) missing. Install only what the techniques you will run need.\n' "$missing"
((missing == 0))
