#!/usr/bin/env bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.
#
# Smoke-tests the scripts on seeded toy bugs. Needs clang with libFuzzer. Optional parts are
# skipped when their tool is missing: AFL++, Go, klee or docker, PYTHON (default: repo .venv)
# with angr.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
skills=$repo/.agents/skills
PYTHON=${PYTHON:-$repo/.venv/bin/python}
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
cd "$t"
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "== SKILL.md frontmatter (Agent Skills spec, npx skills add)"
for d in "$skills"/*/; do
  name=$(sed -n '2,/^---$/s/^name: //p' "$d/SKILL.md")
  desc=$(sed -n '2,/^---$/s/^description: //p' "$d/SKILL.md")
  lic=$(sed -n '2,/^---$/s/^license: //p' "$d/SKILL.md")
  lines=$(wc -l < "$d/SKILL.md")
  [[ $(head -n1 "$d/SKILL.md") == --- && $name == "$(basename "$d")" && $name =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || fail "$d: name must equal the directory name"
  ((${#desc} > 0 && ${#desc} <= 1024)) || fail "$d: description missing or over 1024 characters"
  [[ $lic == MPL-2.0 ]] || fail "$d: license must be MPL-2.0"
  ((lines <= 500)) || fail "$d: SKILL.md exceeds 500 lines ($lines)"
done
echo ok

echo "== logic-bugs-setup (check_tools.sh)"
mkdir -p probe/packages/app probe/node_modules/.bin
touch probe/go.mod probe/app.py probe/packages/app/package.json
printf '#!/bin/sh\nexit 0\n' > probe/node_modules/.bin/jazzer
chmod +x probe/node_modules/.bin/jazzer
probe=$("$skills/logic-bugs-setup/scripts/check_tools.sh" probe || true)
grep -q '^== Go$' <<< "$probe" && grep -q '^== Python$' <<< "$probe" || fail "check_tools: languages not detected"
grep -q '^n/a  *symexec' <<< "$probe" || fail "check_tools: no n/a row for Go symexec"
! grep -q '^== Rust$' <<< "$probe" || fail "check_tools: Rust detected in a repo without Cargo.toml"
# Hoisted node_modules/.bin in a monorepo package must be detected.
mono=$("$skills/logic-bugs-setup/scripts/check_tools.sh" probe/packages/app || true)
grep -q '^ok  *fuzz  *Jazzer\.js' <<< "$mono" || fail "check_tools: hoisted Jazzer.js not detected"
# Relative PYTHON= must resolve before check_tools.sh changes directory.
if [[ -x $repo/.venv/bin/python ]]; then
  relpy=$(cd "$repo" && PYTHON=.venv/bin/python "$skills/logic-bugs-setup/scripts/check_tools.sh" "$t/probe" || true)
  grep -q "^python probed: $repo/.venv/bin/python$" <<< "$relpy" || fail "check_tools: relative PYTHON= not resolved before cd"
fi
echo ok

echo "== fuzz-oracle-loop (libFuzzer)"
cat > target.c <<'EOF'
/* Plain comment mentioning LLM_ORACLE_ID must not abort validation. */
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
int LLVMFuzzerTestOneInput(const uint8_t *d, size_t n) {
  if (n > 0) {
    assert((d[0] != 'A') && "LLM_ORACLE_ID:INV_01"); /* LLM_ORACLE_ID: INV_01 */
  }
  assert((n < 100000000) && "LLM_ORACLE_ID:INV_02"); /* LLM_ORACLE_ID: INV_02 */
  assert((n != 7777777) && "LLM_ORACLE_ID:INV_10"); /* LLM_ORACLE_ID: INV_10 */
  return 0;
}
EOF
cp target.c target.c.orig
loop() { SLICES=2 SLICE_SECONDS=5 "$skills/fuzz-oracle-loop/scripts/hourly_prune_loop.sh" \
  --build 'clang -g -O1 -fsanitize=fuzzer,undefined target.c -o fuzz_target' --fuzz ./fuzz_target --src target.c >/dev/null; }
check_pruned() {
  grep -q '^ *// PRUNED_ORACLE assert((d\[0\]' target.c || fail "INV_01 not pruned ($1)"
  [[ $(grep -c '^ *assert(.*INV_0[2]\|^ *assert(.*INV_10' target.c) == 2 ]] || fail "INV_02/INV_10 touched ($1)"
}
loop; check_pruned "first run"
[[ -f artifacts/pocs/fuzz-oracle/poc_001.bin ]] || fail "no PoC archived"
cp target.c.orig target.c          # restored oracles, reused work dir: must prune again
loop; check_pruned "rerun"
[[ -f artifacts/pocs/fuzz-oracle/poc_002.bin ]] || fail "rerun did not archive a new PoC"
sed 's|); /\* LLM_ORACLE_ID: INV_02 \*/|);\n  /* LLM_ORACLE_ID: INV_02 */|' target.c.orig > target.c   # wrapped oracle
if loop 2>/dev/null; then fail "an oracle split over two lines was accepted"; fi
# Nested --work .fuzz-oracle-smoke/work with default --src . must NOT exclude a real work/ source dir.
mkdir -p nested/work
cp target.c.orig nested/work/target.c
(cd nested && SLICES=1 SLICE_SECONDS=5 "$skills/fuzz-oracle-loop/scripts/hourly_prune_loop.sh" \
  --build 'clang -g -O1 -fsanitize=fuzzer,undefined work/target.c -o fuzz_target' \
  --fuzz ./fuzz_target --out .fuzz-oracle-smoke --work .fuzz-oracle-smoke/work >/dev/null) || fail "nested work dir failed"
grep -q '^ *// PRUNED_ORACLE assert((d\[0\]' nested/work/target.c || fail "nested --work excluded real work/ source dir"
# Non-fork blocking crash without oracle ID must abort early instead of spinning.
mkdir -p blocker
cat > blocker/b.c <<'EOF'
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
int LLVMFuzzerTestOneInput(const uint8_t *d, size_t n) { (void)d; (void)n; abort(); }
EOF
if (cd blocker && SLICES=1 SLICE_SECONDS=30 LIBFUZZER_FLAGS= "$skills/fuzz-oracle-loop/scripts/hourly_prune_loop.sh" \
  --build 'clang -g -O1 -fsanitize=fuzzer b.c -o b' --fuzz ./b --src b.c >/dev/null 2>&1); then
  fail "blocking non-oracle crash did not abort early"
fi
echo ok

if command -v afl-fuzz >/dev/null && command -v afl-clang-fast >/dev/null; then
  echo "== fuzz-oracle-loop (AFL++)"
  mkdir afl && cat > afl/t.c <<'EOF'
#include <assert.h>
#include <stdio.h>
int main(void) {
  char d[64]; size_t n = fread(d, 1, sizeof d, stdin);
  if (n > 0) {
    assert((d[0] != 'A') && "LLM_ORACLE_ID:INV_01"); /* LLM_ORACLE_ID: INV_01 */
  }
  assert((n < 1000) && "LLM_ORACLE_ID:INV_02"); /* LLM_ORACLE_ID: INV_02 */
  return 0;
}
EOF
  (cd afl && SLICES=1 SLICE_SECONDS=20 "$skills/fuzz-oracle-loop/scripts/hourly_prune_loop.sh" --engine afl \
    --build 'afl-clang-fast -g -O1 t.c -o t' --afl-target ./t --src t.c >/dev/null 2>&1) || fail "AFL++ loop failed"
  grep -q 'PRUNED_ORACLE.*INV_01' afl/t.c || fail "AFL++: INV_01 not pruned"
  grep -q '^  assert(.*INV_02' afl/t.c || fail "AFL++: INV_02 touched"
  echo ok
else
  echo "== AFL++ skipped (no afl-fuzz / afl-clang-fast)"
fi

if command -v go >/dev/null; then
  echo "== fuzz-oracle-loop (go test -fuzz; a fuzzer that stops at each crash)"
  mkdir gofz && printf 'module example.com/gofz\ngo 1.18\n' > gofz/go.mod
  cat > gofz/p.go <<'EOF'
package gofz

func oracle(ok bool, id string) {
	if !ok {
		panic(id)
	}
}

func ParseLen(b []byte) int {
	if len(b) < 1 {
		return -1
	}
	oracle(b[0] != 'A', "LLM_ORACLE_ID:INV_01") // LLM_ORACLE_ID: INV_01
	oracle(len(b) != 3 || b[1] != 'Z', "LLM_ORACLE_ID:INV_02") // LLM_ORACLE_ID: INV_02
	oracle(len(b) < 100000000, "LLM_ORACLE_ID:INV_10") // LLM_ORACLE_ID: INV_10
	return int(b[0])
}
EOF
  cat > gofz/p_test.go <<'EOF'
package gofz

import "testing"

func FuzzParseLen(f *testing.F) {
	f.Add([]byte("x"))
	f.Fuzz(func(t *testing.T, b []byte) { ParseLen(b) })
}
EOF
  (cd gofz && SLICES=1 SLICE_SECONDS=20 "$skills/fuzz-oracle-loop/scripts/hourly_prune_loop.sh" --engine go \
    --build 'go vet .' --go-fuzz FuzzParseLen --src . >/dev/null 2>&1) || fail "Go loop failed"
  # Both oracles must go within one slice: the loop prunes as soon as the fuzzer stops.
  [[ $(grep -c 'PRUNED_ORACLE.*INV_0[12]' gofz/p.go) == 2 ]] || fail "Go: INV_01 and INV_02 not both pruned"
  grep -q $'^\toracle(.*INV_10' gofz/p.go || fail "Go: INV_10 touched"
  [[ -z $(ls gofz/testdata/fuzz/FuzzParseLen 2>/dev/null) ]] || fail "Go: failing input left in testdata/"
  echo ok
else
  echo "== Go skipped (no go)"
fi

cat > parse.c <<'EOF'
#include <stddef.h>
#include <stdint.h>
int parse_len(const uint8_t *b, size_t n) {
  if (n < 1) return -1;
  if (b[0] > n) return -1;          /* seeded bug: should be b[0] > n - 1 */
  return b[0];
}
EOF
cat > main.c <<'EOF'
#include <stdio.h>
#include <stdint.h>
int parse_len(const uint8_t *b, size_t n);
int main(void) { uint8_t buf[64]; size_t n = fread(buf, 1, sizeof buf, stdin);
  int r = parse_len(buf, n); printf("len=%d n=%zu\n", r, n); return r >= 0 && (size_t)r > n - 1 ? 3 : 0; }
EOF
clang -g -O1 main.c parse.c -o parser
native_exit3() { grep -q 'observed exit on native binary: 3' "$1"/candidates/*.out || fail "$2: no input reproduced natively"; }

if command -v klee >/dev/null || (docker info >/dev/null 2>&1 && docker image inspect "${KLEE_IMAGE:-klee/klee:3.1}" >/dev/null 2>&1); then
  echo "== symexec-harness (KLEE)"
  cat > harness.c <<'EOF'
#include <klee/klee.h>
#include <stdint.h>
int parse_len(const uint8_t *b, size_t n);
int main(void) {
  uint8_t input[4];
  klee_make_symbolic(input, sizeof input, "input");
  int r = parse_len(input, sizeof input);
  klee_assert(r < 0 || (size_t)r <= sizeof input - 1);
  return 0;
}
EOF
  TIMEOUT=300 "$skills/symexec-harness/scripts/run_klee_or_angr.sh" --work klee-run --replay './parser < @@' harness.c parse.c >/dev/null 2>&1
  native_exit3 klee-run KLEE
  grep -q $'^file\tkind\tmessage$' klee-run/candidates/index.tsv || fail "KLEE: index.tsv header missing"
  if TIMEOUT=300 "$skills/symexec-harness/scripts/run_klee_or_angr.sh" --work klee-run harness.c parse.c >/dev/null 2>&1; then
    fail "KLEE: reusing --work with existing klee-out should fail"
  fi
  echo ok
else
  echo "== KLEE skipped (no klee, no docker image)"
fi

if "$PYTHON" -c 'import angr' 2>/dev/null; then
  echo "== symexec-harness (angr)"
  cat > angr_harness.py <<'EOF'
import pathlib, sys
import angr
from angr import claripy
out = pathlib.Path(sys.argv[1])
proj = angr.Project("./parser", auto_load_libs=False)
N, BUF = 4, 0x500000
inp = claripy.BVS("input", 8 * N)
func = proj.loader.find_symbol("parse_len").rebased_addr
state = proj.factory.call_state(func, BUF, N, prototype="int parse_len(char*, unsigned long)")
state.memory.store(BUF, inp)
simgr = proj.factory.simulation_manager(state)
simgr.run()
for i, s in enumerate(simgr.deadended):
    bad = claripy.And(s.regs.eax.SGE(0), s.regs.eax.SGT(N - 1))
    if s.solver.satisfiable(extra_constraints=[bad]):
        (out / f"state_{i:03d}.bin").write_bytes(s.solver.eval(inp, cast_to=bytes, extra_constraints=[bad]))
EOF
  PYTHON=$PYTHON TIMEOUT=300 "$skills/symexec-harness/scripts/run_klee_or_angr.sh" --work angr-run --replay './parser < @@' angr_harness.py >/dev/null 2>&1
  native_exit3 angr-run angr
  grep -q $'^state_000\.bin\tangr\t' angr-run/candidates/index.tsv || fail "angr: index.tsv missing candidate entry"
  echo ok
else
  echo "== angr skipped ($PYTHON cannot import angr)"
fi
echo "ALL OK"
