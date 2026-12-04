#!/usr/bin/env bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.
#
# Fuzz in fixed time slices. Whenever the fuzzer stops (end of slice, or first crash for
# fuzzers without fork mode): replay every new crash, attribute it to LLM_ORACLE_ID markers,
# archive it as a PoC, comment out the triggered oracle lines, rebuild, and resume.
# Run from the target repo root.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: hourly_prune_loop.sh --build CMD --fuzz CMD [options]

  --build CMD       Shell command that (re)builds the instrumented target. Must not define NDEBUG.
  --fuzz CMD        libFuzzer-compatible command prefix; libFuzzer flags and the corpus dir are
                    appended. Examples:
                      ./fuzz_parser                          (clang -fsanitize=fuzzer,undefined)
                      .venv/bin/python fuzz_parser.py        (Atheris)
                      cargo +nightly fuzz run parser --      (cargo-fuzz)
                      npx jazzer ./fuzz_parser --sync --     (Jazzer.js)
  --replay CMD      Replays one input; @@ is replaced by the input path.
                    Default: "<--fuzz> @@" (libFuzzer) or "<--afl-target>" (AFL++).
                    cargo-fuzz needs: "cargo +nightly fuzz run parser @@"
  --src PATH        File or directory containing the oracles (repeatable). Default: .
  --engine E        libfuzzer (default), afl or go.
  --afl-target CMD  AFL++ only: target command line, use @@ for file input (omit for stdin).
  --go-fuzz NAME    Go only: the fuzz function, e.g. FuzzParse (run with go test -fuzz).
  --go-pkg PKG      Go only: the package that holds it. Default: .
  --corpus DIR      Corpus dir, kept across slices. Default: corpus
  --out DIR         PoC dir. Default: artifacts/pocs/fuzz-oracle
  --work DIR        Scratch dir. Default: .fuzz-oracle-work

Env: SLICES (8), SLICE_SECONDS (3600), REPLAY_TIMEOUT (30),
     LIBFUZZER_FLAGS (-fork=1 -ignore_crashes=1 -ignore_timeouts=1 -ignore_ooms=1;
                      set it empty for fuzzers without fork mode: Atheris, Jazzer.js, SharpFuzz)
EOF
}

SLICES=${SLICES:-8}
SLICE_SECONDS=${SLICE_SECONDS:-3600}
REPLAY_TIMEOUT=${REPLAY_TIMEOUT:-30}
LIBFUZZER_FLAGS=${LIBFUZZER_FLAGS--fork=1 -ignore_crashes=1 -ignore_timeouts=1 -ignore_ooms=1}

build= fuzz= replay= engine=libfuzzer afl_target= go_fuzz= go_pkg=. corpus=corpus
out=artifacts/pocs/fuzz-oracle work=.fuzz-oracle-work
srcs=()
while (($#)); do
  case $1 in
    --build) build=$2; shift ;;
    --fuzz) fuzz=$2; shift ;;
    --replay) replay=$2; shift ;;
    --src) srcs+=("$2"); shift ;;
    --engine) engine=$2; shift ;;
    --afl-target) afl_target=$2; shift ;;
    --go-fuzz) go_fuzz=$2; shift ;;
    --go-pkg) go_pkg=$2; shift ;;
    --corpus) corpus=$2; shift ;;
    --out) out=$2; shift ;;
    --work) work=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
((${#srcs[@]})) || srcs=(.)

die() { echo "hourly_prune_loop: $*" >&2; exit 1; }
log() { echo "[$(date '+%F %T')] $*"; }

# Portable helpers for GNU/Linux, macOS (BSD), and Windows Git Bash.
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN=timeout
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN=gtimeout
else
  die "timeout not found (install coreutils; on macOS: brew install coreutils)"
fi

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    die "neither sha256sum nor shasum found"
  fi
}

rel_to_pwd() {
  local target=$1 rel
  if rel=$(realpath --relative-to=. "$target" 2>/dev/null); then
    echo "$rel"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1]))' "$target"
  else
    local p=$PWD
    if [[ $target == "$p" ]]; then
      echo "."
    elif [[ $target == "$p"/* ]]; then
      echo "${target#"$p"/}"
    else
      echo "$target"
    fi
  fi
}

prune_line() { # $1 = file, $2 = 1-based line number
  local f=$1 ln=$2 tmp py=0
  [[ $f == *.py ]] && py=1
  tmp=$(mktemp)
  awk -v ln="$ln" -v py="$py" '
    NR == ln {
      match($0, /^[[:space:]]*/)
      indent = substr($0, 1, RLENGTH)
      rest = substr($0, RLENGTH + 1)
      if (py) print indent "pass  # PRUNED_ORACLE " rest
      else    print indent "// PRUNED_ORACLE " rest
      next
    }
    { print }
  ' "$f" > "$tmp" && cat "$tmp" > "$f"
  rm -f "$tmp"
}

[[ -n $build ]] || die "--build is required"
case $engine in
  libfuzzer)
    [[ -n $fuzz ]] || die "--fuzz is required for libfuzzer"
    replay=${replay:-"$fuzz @@"} ;;
  afl)
    command -v afl-fuzz >/dev/null || die "afl-fuzz not found (install AFL++)"
    [[ -n $afl_target ]] || die "--afl-target is required for afl"
    if [[ -z $replay ]]; then
      if [[ $afl_target == *@@* ]]; then replay=$afl_target; else replay="$afl_target < @@"; fi
    fi ;;
  go)
    [[ $go_fuzz =~ ^Fuzz[A-Za-z0-9_]*$ ]] || die "--go-fuzz must be a fuzz function name such as FuzzParse"
    go_dir=$(go list -f '{{.Dir}}' "$go_pkg") || die "go list failed for package $go_pkg"
    go_dir=$(rel_to_pwd "$go_dir")/testdata/fuzz/$go_fuzz
    # go test only replays inputs that sit in testdata/fuzz/<Fuzz>/, so the repro copies its input there.
    replay=${replay:-"d=$(printf %q "$go_dir"); trap 'rm -f \"\$d/llm_poc\"' EXIT; mkdir -p \"\$d\" && cp @@ \"\$d/llm_poc\" && go test $(printf %q "$go_pkg") -run '^$go_fuzz\$/^llm_poc\$'"} ;;
  *) die "unknown engine: $engine" ;;
esac
[[ $replay == *@@* ]] || die "--replay must contain @@"

mkdir -p "$out" "$work" "$corpus"
# afl-fuzz refuses an empty input dir.
[[ $engine != afl || -n $(ls -A "$corpus") ]] || echo seed > "$corpus/seed"
[[ -f $out/index.tsv ]] || printf 'poc\tslice\texit\toracle_ids\tsha256\n' > "$out/index.tsv"
[[ -f $out/pruned.tsv ]] || printf 'slice\toracle_id\tfile:line\n' > "$out/pruned.tsv"
: > "$work/seen"; : > "$work/sigs"  # per run: restored oracles must be attributable and prunable again

norm_dir() {
  local d=${1#./}
  d=${d%/}
  echo "$d"
}
work_norm=$(norm_dir "$work")
out_norm=$(norm_dir "$out")

src_globs=()
for e in c cc cpp cxx h hh hpp rs py go js mjs cjs jsx ts mts cts tsx cs; do src_globs+=(--include="*.$e"); done
grep_src() {
  grep -rnHIE "${src_globs[@]}" \
    --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=.venv \
    --exclude-dir=target --exclude-dir=vendor \
    "$@" "${srcs[@]}" 2>/dev/null \
  | awk -v w="$work_norm" -v o="$out_norm" '
      {
        p = $0
        sub(/:.*/, "", p)
        sub(/^\.\//, "", p)
        if (w != "" && w != "." && (p == w || index(p, w "/") == 1)) next
        if (o != "" && o != "." && (p == o || index(p, o "/") == 1)) next
        print
      }
    ' || true
}

# Next free PoC number, so reruns never overwrite earlier PoCs.
n=$(find "$out" -maxdepth 1 -name 'poc_*.bin' | sed -E 's/.*poc_0*([0-9]+)\.bin$/\1/' | sort -n | tail -n1)
n=${n:-0}

archive_crash() { # $1 = crash file, $2 = slice; appends triggered oracle IDs to $work/triggered
  local f=$1 slice=$2 sum id rc=0 ids sig tmp=$work/replay.out
  sum=$(sha256_file "$f")
  grep -qx "$sum" "$work/seen" && return 0
  echo "$sum" >> "$work/seen"
  "$TIMEOUT_BIN" "$REPLAY_TIMEOUT" bash -c "${replay//@@/$(printf %q "$f")}" > "$tmp" 2>&1 || rc=$?
  # If a Go replay was killed by SIGKILL on timeout, make sure llm_poc does not linger in testdata/.
  [[ $engine != go ]] || rm -f "$go_dir/llm_poc"
  ids=$(grep -oE 'LLM_ORACLE_ID:[A-Za-z0-9_]+' "$tmp" | cut -d: -f2 | sort -u | paste -sd, - || true)
  # One PoC per signature: the oracle-ID set, else the first assertion/sanitizer/panic line.
  sig=${ids:-$(grep -m1 -E 'Assertion|SUMMARY:|panicked at|Error:' "$tmp" || echo "exit $rc")}
  grep -qxF -- "$sig" "$work/sigs" && return 0
  echo "$sig" >> "$work/sigs"
  n=$((n + 1)); id=$(printf 'poc_%03d' "$n")
  cp "$f" "$out/$id.bin"
  mv "$tmp" "$out/$id.out"
  printf '\n--- observed exit: %s | expected: exit 0, no LLM_ORACLE_ID assertion ---\n' "$rc" >> "$out/$id.out"
  # Relocatable repro: the input path is resolved relative to the script itself.
  printf '#!/usr/bin/env bash\n# Run from the target repo root. Captured before pruning (slice %s).\nf="$(dirname "$0")/%s.bin"\n%s\n' \
    "$slice" "$id" "${replay//@@/\"\$f\"}" > "$out/$id.sh"
  chmod +x "$out/$id.sh"
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$slice" "$rc" "${ids:--}" "$sum" >> "$out/index.tsv"
  log "  $id: exit=$rc oracles=${ids:-none (unattributed crash, kept, nothing pruned)}"
  [[ -z $ids ]] || tr ',' '\n' <<< "$ids" >> "$work/triggered"
}

prune() { # $1 = oracle ID, $2 = slice
  local oid=$1 slice=$2 pat hits file line
  pat="LLM_ORACLE_ID: ?${oid}([^A-Za-z0-9_]|$)"
  hits=$(grep_src "$pat" | grep -v PRUNED_ORACLE || true)
  [[ -n $hits ]] || { log "  $oid: no live marker in sources (already pruned?)"; return 0; }
  while IFS=: read -r file line _; do
    prune_line "$file" "$line"
    printf '%s\t%s\t%s:%s\n' "$slice" "$oid" "$file" "$line" >> "$out/pruned.tsv"
    log "  pruned $oid at $file:$line"
  done <<< "$hits"
}

collect() { # $1 = slice; archives the new crashes in "${crashes[@]}", prunes what fired, rebuilds
  local f oid
  : > "$work/triggered"
  for f in "${crashes[@]}"; do
    [[ -f $f ]] || continue
    archive_crash "$f" "$1"
  done
  [[ -s $work/triggered ]] || return 0
  for oid in $(sort -u "$work/triggered"); do prune "$oid" "$1"; done
  log "rebuilding after prune"
  bash -c "$build" > "$work/build.log" 2>&1 || die "rebuild failed after pruning, see $work/build.log"
}

live=$(grep_src 'LLM_ORACLE_ID:' | grep -v PRUNED_ORACLE || true)
[[ -n $live ]] || log "warning: no live LLM_ORACLE_ID markers under: ${srcs[*]}"
# Pruning comments out one line, so each oracle must be one line carrying both tags
# (a formatter that wrapped the statement would leave half of it behind).
bad=
if [[ -n $live ]]; then
  bad=$(awk '
    {
      s = $0
      sub(/^[^:]*:[0-9]+:/, "", s)
      if (match(s, /LLM_ORACLE_ID:[A-Za-z0-9_]+/)) {
        id = substr(s, RSTART + 14, RLENGTH - 14)
        rest = substr(s, RSTART + RLENGTH)
        if (match(rest, "LLM_ORACLE_ID: " id "([^A-Za-z0-9_]|$)")) next
      }
      print $0
    }
  ' <<< "$live")
fi
[[ -z $bad ]] || die "oracle lines without both tags (message 'LLM_ORACLE_ID:<ID>' and trailing comment 'LLM_ORACLE_ID: <ID>') on one line:
$bad"
live_count=0
[[ -z $live ]] || live_count=$(wc -l <<< "$live" | tr -d ' ')
log "initial build ($live_count live oracle lines)"
bash -c "$build" > "$work/build.log" 2>&1 || die "build failed, see $work/build.log"

for ((slice = 1; slice <= SLICES; slice++)); do
  crashdir="$work/slice_$slice"
  rm -rf "$crashdir" && mkdir -p "$crashdir"
  log "slice $slice/$SLICES: fuzzing ${SLICE_SECONDS}s ($engine)"
  deadline=$((SECONDS + SLICE_SECONDS))
  stalls=0
  # A fuzzer without fork mode stops at its first crash: prune right away and restart it,
  # so one shallow oracle cannot block the rest of the slice.
  while ((SECONDS < deadline)); do
    start=$SECONDS left=$((deadline - SECONDS)) before=$n
    case $engine in
      libfuzzer)
        bash -c "$fuzz $LIBFUZZER_FLAGS -max_total_time=$left -artifact_prefix=$(printf %q "$crashdir/") $(printf %q "$corpus")" \
          >> "$work/slice_$slice.log" 2>&1 || true
        crashes=("$crashdir"/*) ;;
      afl)
        AFL_AUTORESUME=1 AFL_NO_UI=1 AFL_SKIP_CPUFREQ=1 AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES=1 \
          bash -c "afl-fuzz -i $(printf %q "$corpus") -o $(printf %q "$work/afl") -V $left -- $afl_target" \
          >> "$work/slice_$slice.log" 2>&1 || true
        crashes=("$work"/afl/*/crashes/id:*) ;;
      go)
        : > "$work/go_before"
        [[ ! -d $go_dir ]] || find "$go_dir" -maxdepth 1 -type f -exec basename {} \; | sort > "$work/go_before"
        go test "$go_pkg" -run='^$' -fuzz="^$go_fuzz\$" -fuzztime="${left}s" >> "$work/slice_$slice.log" 2>&1 || true
        # Take only newly created failing inputs out of testdata/, or every later run would stop on them at once.
        if [[ -d $go_dir ]]; then
          while IFS= read -r gf; do
            [[ -n $gf ]] || continue
            grep -qxF -- "$gf" "$work/go_before" || mv "$go_dir/$gf" "$crashdir/"
          done < <(find "$go_dir" -maxdepth 1 -type f -exec basename {} \;)
        fi
        crashes=("$crashdir"/*) ;;
    esac
    collect "$slice"
    if ((n > before)) || [[ -s $work/triggered ]]; then
      stalls=0
    elif ((deadline - SECONDS > 5)); then
      stalls=$((stalls + 1))
      if ((SECONDS - start < 2 || stalls >= 3)); then
        tail -n 20 "$work/slice_$slice.log" >&2
        die "fuzzer exited early without a new finding (broken command, or a crash that is already archived in $out and blocks fuzzing); see $work/slice_$slice.log"
      fi
    fi
  done
done

log "done: $(($(wc -l < "$out/index.tsv") - 1)) PoCs in $out, $(($(wc -l < "$out/pruned.tsv") - 1)) oracle lines pruned"
