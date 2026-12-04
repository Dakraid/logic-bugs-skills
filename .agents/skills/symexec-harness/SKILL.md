---
name: symexec-harness
description: Find logic bugs with symbolic execution. Write a harness that makes the input symbolic and asserts inferred invariants, run KLEE, angr, CrossHair or Kani for up to 8 hours, then replay the solver's concrete inputs against the unmodified binary. Use for parsers, decoders, state machines and arithmetic-heavy C/C++, Rust, Python or compiled-binary code. Go, JavaScript/TypeScript and C# have no usable engine; the skill says what to use instead.
license: MPL-2.0
---

# Symbolic execution with LLM-written harnesses

You write a small standalone harness that:
- makes the target's input symbolic;
- constrains it to valid preconditions;
- asserts the invariants the code should keep.

The engine searches every path for an assertion failure and writes out a concrete input
for each one it finds. `scripts/run_klee_or_angr.sh` runs the engine under
`timeout 28800`, extracts those inputs, and can replay them on the native binary.

## 0. Choose an engine

| Target | Engine | Harness | Install |
|---|---|---|---|
| C or C++ source you can compile | KLEE | `harness.c` / `harness.cpp` (compiled to LLVM bitcode by the script) | `docker pull klee/klee:3.1`, or a native `klee` on PATH |
| Rust | Kani (bounded model checker) | `#[kani::proof]` function in the crate | `cargo install --locked kani-verifier && cargo kani setup` |
| Python | CrossHair | `harness.py` with `--engine crosshair` | `pip install crosshair-tool` into the venv that can import the target |
| Binary only, or code the engines above cannot build | angr | `harness.py` | `pip install angr` into any venv |
| Go, JavaScript/TypeScript, C# | none | see below | |

**Go, JavaScript/TypeScript and C# have no maintained symbolic executor you can run from
a shell.** Do not try to force one. Tell the user, and use `fuzz-oracle-loop` with the same
invariants instead (`go test -fuzz`, Jazzer.js, SharpFuzz). For a small pure function with
a narrow input you can also enumerate the whole input space in a test, which is exhaustive
where a fuzzer is not. angr on a Go or .NET binary is not worth trying: the runtime
defeats it.

KLEE runs natively when `klee` is on PATH, otherwise in Docker (`klee/klee:3.1`, LLVM 13).
In Docker the harness, extra sources and `--work` must be under the current directory. A
newer image works through `KLEE_IMAGE=`, but for C++ it then needs `KLEE_LIBCXX_INCLUDE`
set to that image's libc++ include dir. angr and CrossHair need `PYTHON=` set to an
interpreter that can import them.

To see what is installed, run `scripts/check_tools.sh` of the `logic-bugs-setup` skill. It
is installed next to this skill's directory; if it is not there, the table above is all you
need. Ask the user before you install anything or pull a Docker image.

## 1. Infer invariants, then write the harness

Read the target first. Choose invariants it clearly intends but does not check: bounds,
round-trips, legal state transitions, authorization order, no arithmetic wrap. See the
categories in `fuzz-oracle-loop`. For each one, write down where the evidence is
(`file:line`, doc or spec).

Keep symbolic state small. Path explosion is how these runs fail.
- Symbolic buffers of 4–256 bytes. Grow them only if the run finishes early.
- Constrain preconditions (`klee_assume`, `kani::assume`, or extra angr constraints). Do
  not let the engine explore invalid callers.
- Call the narrowest function that contains the logic, not `main`.
- Use one symbolic object, named `input`. Its bytes then are the native PoC.

### KLEE (`harness.c`)

```c
#include <klee/klee.h>
#include <stdint.h>
#include "parser.h"

int main(void) {
  uint8_t input[16];
  klee_make_symbolic(input, sizeof input, "input");
  klee_assume(input[0] != 0);                          /* precondition */
  int r = parse_len(input, sizeof input);
  klee_assert(r < 0 || (size_t)r <= sizeof input - 1); /* INV_01: payload fits after header */
  return 0;
}
```

```bash
<skill-dir>/scripts/run_klee_or_angr.sh --replay './parser < @@' harness.c src/parser.c
# extra compile flags:  CFLAGS='-Iinclude -DFOO' ...   klee flags: ... -- --search=dfs
```

C++ works the same way with `harness.cpp` and `.cpp` sources; the script then compiles
against KLEE's libc++ and passes `--libcxx`. In a C++ harness, `#include <cassert>` before
`<klee/klee.h>`, or `klee_assert` does not compile. Keep the standard-library use in the
harness small: every container operation is more paths.

### angr (`harness.py`)

The script runs `$PYTHON harness.py OUT_DIR`. Write one `OUT_DIR/*.bin` for each state
that violates an invariant.

```python
import pathlib, sys
import angr
from angr import claripy            # angr >= 10; older versions: import claripy

out = pathlib.Path(sys.argv[1])
proj = angr.Project("./parser", auto_load_libs=False)
N, BUF = 16, 0x500000
inp = claripy.BVS("input", 8 * N)
func = proj.loader.find_symbol("parse_len").rebased_addr
state = proj.factory.call_state(func, BUF, N, prototype="int parse_len(char*, unsigned long)")
state.memory.store(BUF, inp)
simgr = proj.factory.simulation_manager(state)
simgr.run()
for i, s in enumerate(simgr.deadended):
    ret = s.regs.eax                                       # x86-64 int return
    bad = claripy.And(ret.SGE(0), ret.SGT(N - 1))          # INV_01 violated
    if s.solver.satisfiable(extra_constraints=[bad]):
        (out / f"state_{i:03d}.bin").write_bytes(
            s.solver.eval(inp, cast_to=bytes, extra_constraints=[bad]))
```

```bash
PYTHON=/path/to/venv/bin/python <skill-dir>/scripts/run_klee_or_angr.sh --replay './parser < @@' harness.py
```

### CrossHair (`harness.py`)

CrossHair checks functions whose body **starts with** an `assert` (the precondition). Any
later `assert` that fails becomes a counterexample.

```python
from mypkg.parser import parse_len

def check_parse_len(b: bytes) -> None:
    assert len(b) <= 16                       # precondition (required leading assert)
    r = parse_len(b)
    assert r < 0 or r <= len(b) - 1           # INV_01
```

```bash
PYTHON=/path/to/venv/bin/python <skill-dir>/scripts/run_klee_or_angr.sh --engine crosshair harness.py -- --per_condition_timeout=60
```

The counterexamples (`when calling check_parse_len(b'\x01')`) are written to
`crosshair.log`. Save each one's bytes as `candidates/cex_NN.bin` and replay it by hand.

### Kani (Rust)

Kani checks every input up to the loop bound you give it. Put the harness in the crate,
behind `#[cfg(kani)]` so normal builds ignore it:

```rust
#[cfg(kani)]
mod verification {
    use super::*;

    #[kani::proof]
    #[kani::unwind(17)]                      // loop bound: longest loop + 1
    fn check_parse_len() {
        let input: [u8; 16] = kani::any();
        kani::assume(input[0] != 0);         // precondition
        let r = parse_len(&input);
        assert!(r < 0 || (r as usize) <= input.len() - 1);   // INV_01
    }
}
```

```bash
<skill-dir>/scripts/run_klee_or_angr.sh src/parser.rs -- --harness check_parse_len
```

Run it from the crate root. The script runs
`cargo kani -Z concrete-playback --concrete-playback=print`, so each failed check prints a
unit test with the concrete values (`concrete_vals`) to `kani.log`. Write those bytes to
`candidates/cex_NN.bin` and replay them on the normal build by hand. Kani also reports
arithmetic overflow and panics it can reach: treat each one as a candidate too.

## 2. Run (8 hours)

The default is `TIMEOUT=28800`. KLEE gets `--max-time` 2 minutes shorter so it can flush.
Run it in the background:

```bash
tmux new-session -d -s symexec '<skill-dir>/scripts/run_klee_or_angr.sh --replay "./parser < @@" harness.c src/parser.c 2>&1 | tee symexec.log'
```

First do a short trial (`TIMEOUT=300`) to catch harness errors. Output goes to
`.symexec-work/<harness>-<timestamp>/`:
- `klee-out/`: the raw KLEE output (`angr.log`, `crosshair.log` or `kani.log` for the others);
- `candidates/*.bin`: one file per failing state and symbolic object, listed in `index.tsv`
  (KLEE and angr; for CrossHair and Kani you write them);
- with `--replay`: also `*.out` (native output and exit code) and `*.sh` (relocatable repro).

## 3. Confirm on the native binary and save PoCs

A failure inside the harness proves only that the invariant fails in the harness model.
For each candidate:
1. Replay it against the **unmodified**, normally built binary (`--replay` already did this:
   read the `.out`).
2. Check the input is reachable through the real entry point. Did the harness skip
   validation that real callers do?
3. Confirm the behavior is observably wrong: wrong output, wrong exit code, a crash, a
   state desync or a bypass.
4. Copy the files of each confirmed input to `artifacts/pocs/symexec/`:

```bash
mkdir -p artifacts/pocs/symexec
for ext in bin out; do cp .symexec-work/<run>/candidates/test000001.assert.input.$ext artifacts/pocs/symexec/poc_001.$ext; done
sed 's/test000001\.assert\.input\.bin/poc_001.bin/' .symexec-work/<run>/candidates/test000001.assert.input.sh > artifacts/pocs/symexec/poc_001.sh
chmod +x artifacts/pocs/symexec/poc_001.sh
```

Add `poc_NNN.expected`: what the correct behavior is and why (cite the evidence).
Throw away candidates that do not reproduce natively. List them in the report as harness
artifacts, with the reason.

Report: invariants checked, engine, run time and whether the search finished or timed out,
confirmed PoCs (observed vs. expected), and candidates you rejected.
