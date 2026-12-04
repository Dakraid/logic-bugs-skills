#!/usr/bin/env bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.
#
# Run KLEE, angr, CrossHair or Kani on an agent-written symbolic harness under a hard timeout,
# extract concrete inputs for every failing state, and optionally replay them against the
# unmodified native binary. Run from the target repo root.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: run_klee_or_angr.sh [options] HARNESS [EXTRA_SOURCES...] [-- ENGINE_ARGS...]

  HARNESS        harness.c   KLEE: compiled together with EXTRA_SOURCES to LLVM bitcode
                 harness.cpp KLEE with libc++ (also .cc, .cxx; C and C++ sources can be mixed)
                 harness.bc  KLEE: prebuilt bitcode (must match KLEE's LLVM version)
                 harness.py  angr (default) or CrossHair (--engine crosshair)
                 harness.rs  Kani: the file with the #[kani::proof] harness; runs
                             `cargo kani` in the current crate, select with -- --harness NAME
  --engine E     klee | angr | crosshair | kani (default: from the HARNESS extension)
  --replay CMD   Replay every extracted input against the UNMODIFIED native binary.
                 @@ is the input path: "./parser @@" or "./parser < @@".
  --work DIR     Output dir. Default: .symexec-work/<harness>-<timestamp>
  -- ARGS        Passed to klee / the angr script / crosshair check / cargo kani.

Env: TIMEOUT (28800), KLEE_IMAGE (klee/klee:3.1, used when klee is not on PATH),
     KLEE_INCLUDE (dir containing klee/klee.h), CFLAGS (extra bitcode compile flags),
     KLEE_LIBCXX_INCLUDE (C++ with a native klee: the include/c++/v1 dir of KLEE's libc++),
     PYTHON (python3; must import angr / crosshair)

angr contract: the harness is run as `$PYTHON harness.py OUT_DIR [ARGS...]` and must write
one concrete input per assertion-violating state to OUT_DIR/*.bin.
EOF
}

TIMEOUT=${TIMEOUT:-28800}
KLEE_IMAGE=${KLEE_IMAGE:-klee/klee:3.1}
PYTHON=${PYTHON:-python3}
REPLAY_TIMEOUT=${REPLAY_TIMEOUT:-30}

engine= replay= work= harness= srcs=() eargs=()
while (($#)); do
  case $1 in
    --engine) engine=$2; shift ;;
    --replay) replay=$2; shift ;;
    --work) work=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; eargs=("$@"); break ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) if [[ -z $harness ]]; then harness=$1; else srcs+=("$1"); fi ;;
  esac
  shift
done

die() { echo "run_klee_or_angr: $*" >&2; exit 1; }
log() { echo "[$(date '+%F %T')] $*"; }

if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN=timeout
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN=gtimeout
else
  die "timeout not found (install coreutils; on macOS: brew install coreutils)"
fi

abs_path() {
  if command -v realpath >/dev/null 2>&1; then
    realpath "$1"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"
  else
    (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$1")")
  fi
}

[[ -f $harness ]] || { usage >&2; die "harness not found: ${harness:-<none>}"; }
[[ -z $replay || $replay == *@@* ]] || die "--replay must contain @@"
if [[ -z $engine ]]; then
  case $harness in *.c|*.cc|*.cpp|*.cxx|*.bc) engine=klee ;; *.py) engine=angr ;; *.rs) engine=kani ;; *) die "cannot infer engine from $harness" ;; esac
fi
work=${work:-.symexec-work/$(basename "${harness%.*}")-$(date +%Y%m%d-%H%M%S)}
cand=$work/candidates
mkdir -p "$cand"
log "engine=$engine timeout=${TIMEOUT}s work=$work"

case $engine in
  klee)
    [[ ! -e $work/klee-out ]] || die "$work/klee-out already exists; remove it or pass a fresh --work dir"
    if command -v klee >/dev/null; then
      kx=()
      inc=${KLEE_INCLUDE:-$(dirname "$(dirname "$(command -v klee)")")/include}
      cxxinc=${KLEE_LIBCXX_INCLUDE:-}
    else
      command -v docker >/dev/null || die "klee not on PATH and docker missing (docker pull $KLEE_IMAGE)"
      pwd_real=$(abs_path "$PWD")
      # Same path inside the container, so every relative and absolute path still resolves.
      kx=(docker run --rm -i -u "$(id -u):$(id -g)" -v "$pwd_real:$pwd_real" -w "$pwd_real" "$KLEE_IMAGE")
      inc=${KLEE_INCLUDE:-/home/klee/klee_src/include}
      cxxinc=${KLEE_LIBCXX_INCLUDE:-/tmp/libc++-install-130/include/c++/v1}
      for p in "$harness" "${srcs[@]}" "$work"; do
        rp=$(abs_path "$p")
        [[ $rp == "$pwd_real" || $rp == "$pwd_real"/* ]] || die "with docker, every input and --work must live under \$PWD ($p)"
      done
    fi
    bc=$harness kcxx=()
    if [[ $harness != *.bc ]]; then
      rm -rf "$work/bc" && mkdir -p "$work/bc"; i=0
      for s in "$harness" "${srcs[@]}"; do
        i=$((i + 1)); cc=(clang)
        if [[ $s != *.c ]]; then
          [[ -n $cxxinc ]] || die "C++ with a native klee needs KLEE_LIBCXX_INCLUDE (the include/c++/v1 dir of the libc++ KLEE was built with)"
          cc=(clang++ -nostdinc++ -I"$cxxinc"); kcxx=(--libcxx)
        fi
        # shellcheck disable=SC2086 # CFLAGS is a word list
        "${kx[@]}" "${cc[@]}" -emit-llvm -c -g -O0 -Xclang -disable-O0-optnone -I"$inc" ${CFLAGS:-} "$s" -o "$work/bc/$i.bc" \
          || die "bitcode compile failed: $s"
      done
      bc=$work/harness.bc
      "${kx[@]}" llvm-link "$work"/bc/*.bc -o "$bc" || die "llvm-link failed"
    fi
    rc=0
    # KLEE stops itself 2 min early so it can flush; timeout is the hard cap.
    "$TIMEOUT_BIN" -s INT -k 120 "$TIMEOUT" "${kx[@]}" klee --output-dir="$work/klee-out" --libc=uclibc "${kcxx[@]}" --emit-all-errors \
      --max-time="$((TIMEOUT > 240 ? TIMEOUT - 120 : TIMEOUT))s" "${eargs[@]}" "$bc" 2>&1 | tee "$work/klee.log" || rc=$?
    log "klee exit=$rc"
    [[ -d $work/klee-out ]] || die "klee failed before creating $work/klee-out (exit $rc); see $work/klee.log"
    # Every error state has testN.ktest plus testN.<kind>.err; dump each symbolic object.
    python3 -I - "$work/klee-out" "$cand" <<'PY'
import glob, os, re, struct, sys
kout, cand = sys.argv[1:]

def objects(path):
    b, o = open(path, "rb").read(), 5
    assert b[:5] in (b"KTEST", b"BOUT\n"), f"not a ktest file: {path}"
    def u32():
        nonlocal o
        o += 4
        return struct.unpack(">I", b[o - 4:o])[0]
    def blob():
        nonlocal o
        n = u32(); o += n
        return b[o - n:o]
    version = u32()
    for _ in range(u32()):
        blob()  # argv
    if version >= 2:
        u32(); u32()  # sym argv counts
    out = []
    for _ in range(u32()):
        name = blob().decode(errors="replace")
        out.append((name, blob()))
    return out

idx_path = os.path.join(cand, "index.tsv")
new_idx = not os.path.exists(idx_path)
with open(idx_path, "a") as idx:
    if new_idx:
        idx.write("file\tkind\tmessage\n")
    for err in sorted(glob.glob(os.path.join(kout, "test*.*.err"))):
        test, kind = os.path.basename(err).split(".")[:2]
        msg = open(err, errors="replace").readline().strip()
        ktest = os.path.join(kout, test + ".ktest")
        if not os.path.exists(ktest):
            continue
        for name, data in objects(ktest):
            safe = re.sub(r"[^A-Za-z0-9._-]", "_", name) or "obj"
            f = f"{test}.{kind}.{safe}.bin"
            open(os.path.join(cand, f), "wb").write(data)
            idx.write(f"{f}\t{kind}\t{msg}\n")
PY
    ;;
  angr)
    "$PYTHON" -c 'import angr' 2>/dev/null || die "$PYTHON cannot import angr; set PYTHON to a venv with angr"
    rc=0
    "$TIMEOUT_BIN" -s INT -k 60 "$TIMEOUT" "$PYTHON" "$harness" "$cand" "${eargs[@]}" 2>&1 | tee "$work/angr.log" || rc=$?
    log "angr harness exit=$rc"
    if [[ ! -f $cand/index.tsv ]]; then
      printf 'file\tkind\tmessage\n' > "$cand/index.tsv"
      shopt -s nullglob
      for af in "$cand"/*.bin; do
        printf '%s\tangr\tharness state\n' "$(basename "$af")" >> "$cand/index.tsv"
      done
    fi
    ;;
  crosshair)
    "$PYTHON" -c 'import crosshair' 2>/dev/null || die "$PYTHON cannot import crosshair; set PYTHON to a venv with crosshair-tool"
    rc=0
    "$TIMEOUT_BIN" -s INT -k 60 "$TIMEOUT" "$PYTHON" -m crosshair check --analysis_kind=asserts "${eargs[@]}" "$harness" \
      2>&1 | tee "$work/crosshair.log" || rc=$?
    log "crosshair exit=$rc; counterexamples are call expressions in $work/crosshair.log; write each as a byte input under $cand/ and replay it on the native binary by hand"
    ;;
  kani)
    command -v cargo-kani >/dev/null || cargo kani --version >/dev/null 2>&1 \
      || die "cargo-kani not found (cargo install --locked kani-verifier && cargo kani setup)"
    rc=0
    # Untested in selftest (requires Kani); written from Kani docs.
    "$TIMEOUT_BIN" -s INT -k 60 "$TIMEOUT" cargo kani -Z concrete-playback --concrete-playback=print "${eargs[@]}" \
      2>&1 | tee "$work/kani.log" || rc=$?
    log "kani exit=$rc; each failed check prints a concrete playback test in $work/kani.log; turn its values into a byte input under $cand/ and replay it on the native binary by hand"
    ;;
  *) die "unknown engine: $engine" ;;
esac

shopt -s nullglob
inputs=("$cand"/*.bin)
log "${#inputs[@]} concrete input(s) in $cand"
if [[ -n $replay ]]; then
  for f in "${inputs[@]}"; do
    b=${f%.bin}; rc=0
    "$TIMEOUT_BIN" "$REPLAY_TIMEOUT" bash -c "${replay//@@/$(printf %q "$f")}" > "$b.out" 2>&1 || rc=$?
    printf '\n--- observed exit on native binary: %s ---\n' "$rc" >> "$b.out"
    printf '#!/usr/bin/env bash\n# Run from the target repo root against the UNMODIFIED native binary.\nf="$(dirname "$0")/%s"\n%s\n' \
      "$(basename "$f")" "${replay//@@/\"\$f\"}" > "$b.sh"
    chmod +x "$b.sh"
    log "  $(basename "$f"): native exit=$rc"
  done
fi
log "next: confirm each input misbehaves on the native binary, then copy its .bin/.sh/.out to artifacts/pocs/symexec/"
