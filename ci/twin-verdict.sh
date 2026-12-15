#!/usr/bin/env bash
# ci/twin-verdict.sh — the verdict half of .github/workflows/twin-run.yml.
# Compares the SAME leg built by TWO runs of the same commit (the twin
# pair the E3/E4/E5 proofs of tebako-runtime-ruby#383 diff), then renders
# the verdict table (the step summary) and verdict.json (the workflow
# uploads it as an artifact).
#
# Where reproduce-verdict.sh diffs a rebuild against the PUBLISHED leg
# (the era law's subject), this script diffs run A against run B — the
# proof that two executions of one pipeline definition on one commit
# produce the same bytes:
#
#   E3 (macos)   — two dispatches of the same macos leg on the same
#                  commit; diff the pre-signing exe hash + the image hash
#                  (#383: identity gated only on brew/image-rustc drift,
#                  the pins the proof exercises).
#   E4 (windows) — the same twin on the windows leg; byte-identity holds
#                  while the recorded MSYS2 resolution stands (the
#                  recorded-not-pinned deviation — a moved pacman set
#                  shows in the toolchain row, the informational suspect
#                  list).
#   E5           — the same twin separated in time (cross-day) or pool:
#                  every dispatch lands on a fresh runner instance by
#                  construction, and the pair's toolchain rows name any
#                  builder-identity move between them (the #383 scope
#                  note: across pools those fields differ BY DESIGN —
#                  informational, never fatal). tebako-runtime-ruby#390 is
#                  the drift class this row exists to catch: presign-
#                  identical exes and toolchains with drifted extension
#                  bundles inside the image.
#
# What is checked, in order:
#   1. ARM COHERENCE: both artifact dirs carry the leg's .leg-complete
#      marker (a leg whose gates went red ships no artifact, and a
#      markerless one proves nothing), exactly one exe and one .tfs, and
#      the post-arc contract card (a side without the card cannot make
#      the presign claim — a named failure, never a silent fallback).
#   2. EXE IDENTITY (hard): both cards' built_from.exe_sha256_presign.
#      The pre-signing digest is the claim on every leg: a macos leg
#      signs in-leg and a signed exe's file hash proves nothing. The exe
#      file hashes are diffed too, informationally (equal on unsigned
#      legs, where the file hash IS the claim).
#   3. IMAGE IDENTITY (hard): the rebuilt .tfs sha256 per arm. A
#      mismatch here is the #390 class surfacing at artifact level —
#      the workflow uploads BOTH arms' full artifacts on any hard
#      mismatch so the byte-level audit (which in-image file, which
#      section) needs no local rebuild.
#   4. SOURCE ROLL (hard): both cards' built_from.sources[0].sha256. A
#      same-commit twin whose rolls differ did not measure
#      nondeterminism — the chain gate (tamatebako/ruby, pinned to main
#      by design) moved BETWEEN the arms; the row names that instead of
#      indicting the build.
#   5. TOOLCHAIN + ABI (informational): both cards' built_from.toolchain
#      blocks and the .abi sidecars — the suspect list on a red row; the
#      E5 cross-pool scope note above governs their severity.
#
# Named deviations never mute a row: a hard mismatch exits red no matter
# how well-explained it is. When the leg carries a recorded-not-pinned
# deviation (the table in deviation_note), the red row's note names the
# tracking issue so the follow-up is one read away — the #383 law ("a
# red verdict anywhere opens a named follow-up, never a quiet edit").
# Today's table: macos-arm64's image row, where bigdecimal's .text rolls
# per compiler invocation on Apple clang 16 (llvm/llvm-project#245566,
# #390) and the whole-image digest carries the roll until the owner
# takes the per-TU -fno-vectorize call or upstream fixes the tie-break.
#
# Required env: RUBY_VERSION, PLATFORM, ARCH, HOST_ID (the leg identity,
# flowed from the ref's own Platform.host_id_for by the resolve job —
# never re-derived here), ARM_A_DIR, ARM_B_DIR (the two extracted
# runtime-packages artifacts), ARM_A_LABEL, ARM_B_LABEL (the run links
# for the report), GITHUB_STEP_SUMMARY (or /dev/null locally). Writes
# verdict.json in the cwd. Exit 0 = no hard row failed; 1 = a hard row
# failed or the inputs are incoherent (every failure is a named ::error::
# first).
set -euo pipefail

for v in RUBY_VERSION PLATFORM ARCH HOST_ID ARM_A_DIR ARM_B_DIR ARM_A_LABEL ARM_B_LABEL; do
  [ -n "${!v:-}" ] || { echo "::error::ci/twin-verdict.sh: $v is unset"; exit 1; }
done
GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
for tool in jq sha256sum ruby; do
  command -v "$tool" >/dev/null 2>&1 || { echo "::error::ci/twin-verdict.sh: $tool not on PATH"; exit 1; }
done
for d in "$ARM_A_DIR" "$ARM_B_DIR"; do
  [ -d "$d" ] || { echo "::error::ci/twin-verdict.sh: artifact dir $d does not exist"; exit 1; }
done

rows_jsonl="$(pwd)/rows.jsonl"
: > "$rows_jsonl"
failures=0

row() { # row <check> <expected> <actual> <pass|fail|skip|info> [note]
  jq -nc --arg name "$1" --arg expected "$2" --arg actual "$3" --arg result "$4" --arg note "${5:-}" \
    '{check: $name, expected: $expected, actual: $actual, result: $result, note: $note}' >> "$rows_jsonl"
  [ "$4" = "fail" ] && failures=$((failures + 1)) || true
}

# The recorded-not-pinned deviation table (host_id → the tracking note).
# A deviation NEVER softens a row; it only pre-names the follow-up a red
# row opens. Keep in lockstep with docs/reproducible.md's per-leg table.
deviation_note() { # deviation_note <exe|image> <host_id>
  case "$1:$2" in
    image:macos-arm64)
      echo "named deviation in flight (tebako-runtime-ruby#390): bigdecimal's .text rolls per compiler invocation on Apple clang 16 (llvm/llvm-project#245566) and the whole-image digest carries the roll until the per-TU -fno-vectorize call or the upstream fix — audit the uploaded arm pair: any differing file beyond bigdecimal.bundle's .text is a NEW defect"
      ;;
    exe:macos-*)
      echo "macos exe note: codesign rewrites the exe after the presign digest by design — the identity claim rides the cards' presign digests above; investigate a red row with the uploaded arm pair (the 2026-12-11 E3 RED class, #383)"
      ;;
    image:windows-*)
      echo "windows image note: byte-identity holds only while the recorded MSYS2 resolution stands (recorded-not-pinned) — if the toolchain row's pacman manifest moved, the drift is the named deviation, not a build defect"
      ;;
    *) echo "" ;;
  esac
}

quote_toolchains() { # both arms' toolchain blocks, verbatim, for a red row
  if [ -n "${toolchain_A:-}" ]; then
    echo "arm A toolchain:"
    echo "$toolchain_A" | jq .
  else
    echo "arm A toolchain: (absent — the card predates the arc's toolchain record)"
  fi
  if [ -n "${toolchain_B:-}" ]; then
    echo "arm B toolchain:"
    echo "$toolchain_B" | jq .
  else
    echo "arm B toolchain: (absent — the card predates the arc's toolchain record)"
  fi
}

hard_mismatch() { # hard_mismatch <artifact> <arm-a-value> <arm-b-value>
  echo "::error::twin-run reproducibility mismatch on $1: arm A $2, arm B $3 — the arms' toolchain blocks (the first suspect list):"
  quote_toolchains
  echo "::error::end of toolchain blocks for $1"
}

finish() { # finish <exit-code> <green|red>
  local code="$1" word="$2"
  jq -n --arg ruby "$RUBY_VERSION" --arg platform "$PLATFORM" --arg arch "$ARCH" \
        --arg host_id "$HOST_ID" --arg verdict "$2" \
        --arg arm_a "$ARM_A_LABEL" --arg arm_b "$ARM_B_LABEL" \
        --slurpfile rows "$rows_jsonl" \
        '{ruby: $ruby, platform: $platform, arch: $arch, host_id: $host_id,
          verdict: $verdict, arm_a: $arm_a, arm_b: $arm_b, checks: $rows}' > verdict.json
  {
    echo "## twin-run verdict — ruby $RUBY_VERSION · $PLATFORM · $ARCH"
    echo
    echo "- leg host_id: \`$HOST_ID\`"
    echo "- arm A: $ARM_A_LABEL"
    echo "- arm B: $ARM_B_LABEL"
    echo "- verdict: **$word**"
    echo
    echo "| check | arm A | arm B | result |"
    echo "|---|---|---|---|"
    jq -rs '.[] | "| " + .check + " | `" + .expected + "` | `" + .actual + "` | **" + .result + "** |"' "$rows_jsonl"
    echo
    noted=$(jq -rs '.[] | select(.note != "") | "- **" + .check + "**: " + .note' "$rows_jsonl")
    if [ -n "$noted" ]; then
      echo "### Notes"
      echo
      echo "$noted"
    fi
    echo
    echo "### The arms' toolchain blocks (the first suspect list on a red row)"
    echo
    echo '```json'
    quote_toolchains
    echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
  exit "$code"
}

die() { # die <message> — a named hard failure independent of the row flow
  echo "::error::$1"
  row "verdict" "" "" fail "$1"
  finish 1 red
}

echo "== twin verdict: ruby $RUBY_VERSION / $PLATFORM / $ARCH ($HOST_ID)"

# --- 1. arm coherence -----------------------------------------------------
# Discover the leg's payload files in one artifact dir: the artifact
# carries the exe (tebako-runtime-<ver>-ruby-<ver>-<host_id>[.exe]) beside
# its .tfs, the .sha256/.contract.yaml/.abi sidecars, and the
# .leg-complete marker.
find_exe() { # find_exe <dir> — the unique tebako-runtime exe path
  local exe
  exe=$(find "$1" -maxdepth 1 -type f -name 'tebako-runtime-*' \
        ! -name '*.tfs' ! -name '*.sha256' ! -name '*.yaml' ! -name '*.abi' \
        ! -name '*.json' ! -name '*.dll' | head -2)
  [ "$(printf '%s\n' "$exe" | grep -c .)" = "1" ] && printf '%s\n' "$exe"
}

find_img() { # find_img <dir> — the unique tebako-runtime .tfs path
  local image
  image=$(find "$1" -maxdepth 1 -type f -name 'tebako-runtime-*.tfs' | head -2)
  [ "$(printf '%s\n' "$image" | grep -c .)" = "1" ] && printf '%s\n' "$image"
}

card_field() { # card_field <exe-path> <jq-expression> — one field of the card
  ruby -ryaml -rjson -e 'print JSON.generate(YAML.load_file(ARGV[0]))' "$1.contract.yaml" | jq -r "$2"
}

read_arm() { # read_arm <A|B> — sets exe_?/img_?/presign_?/… for the arm
  local arm="$1" dir label exe img card
  dir=$(eval "printf '%s' \"\$ARM_${arm}_DIR\"")
  label=$(eval "printf '%s' \"\$ARM_${arm}_LABEL\"")
  [ -f "$dir/.leg-complete" ] ||
    die "arm $arm ($label): the artifact lacks .leg-complete — the leg's gates did not all pass, so its bytes prove nothing"
  exe=$(find_exe "$dir") ||
    die "arm $arm ($label): no unique tebako-runtime exe in $dir — artifact discovery failed"
  img=$(find_img "$dir") ||
    die "arm $arm ($label): no unique tebako-runtime .tfs in $dir — artifact discovery failed"
  card="$exe.contract.yaml"
  [ -s "$card" ] ||
    die "arm $arm ($label): no contract card beside the exe — the arc's provenance sidecar chain broke"
  printf -v "exe_$arm" '%s' "$exe"
  printf -v "img_$arm" '%s' "$img"
  printf -v "presign_$arm" '%s' "$(card_field "$exe" '.built_from.exe_sha256_presign // empty')"
  printf -v "src_sha_$arm" '%s' "$(card_field "$exe" '.built_from.sources[0].sha256 // empty')"
  printf -v "toolchain_$arm" '%s' "$(card_field "$exe" '(.built_from.toolchain // empty) | if type == "object" then tojson else . end')"
  printf -v "exe_sha_$arm" '%s' "$(sha256sum "$exe" | cut -d' ' -f1)"
  printf -v "img_sha_$arm" '%s' "$(sha256sum "$img" | cut -d' ' -f1)"
  printf -v "abi_$arm" '%s' "$([ -s "$exe.abi" ] && tr -d '[:space:]' < "$exe.abi" || echo absent)"
  echo "== arm $arm: $(basename "$exe") presign=$(eval "printf '%s' \"\$presign_$arm\"" | cut -c1-12)… image=$(eval "printf '%s' \"\$img_sha_$arm\"" | cut -c1-12)…"
}

read_arm A
read_arm B

# --- 2./3. exe + image identity (hard) ------------------------------------
exe_claim_A="$presign_A"; exe_claim_B="$presign_B"
exe_scope="pre-signing digests (built_from.exe_sha256_presign — immune to signing state on either side)"
if [ -z "$exe_claim_A" ] || [ -z "$exe_claim_B" ]; then
  exe_claim_A="$exe_sha_A"; exe_claim_B="$exe_sha_B"
  exe_scope="exe file digests (an arm's card carries no presign record — unsigned-era fallback)"
fi
if [ "$exe_claim_A" = "$exe_claim_B" ]; then
  row "twin exe identity" "$exe_claim_A" "$exe_claim_B" pass "$exe_scope"
else
  hard_mismatch "$(basename "$exe_A") (presign claim)" "$exe_claim_A" "$exe_claim_B"
  row "twin exe identity" "$exe_claim_A" "$exe_claim_B" fail "$exe_scope. $(deviation_note "exe:$HOST_ID")"
fi

if [ "$exe_sha_A" = "$exe_sha_B" ]; then
  row "twin exe file hash" "$exe_sha_A" "$exe_sha_B" info "the served bytes themselves (unsigned leg — the file hash is the claim)"
else
  row "twin exe file hash" "$exe_sha_A" "$exe_sha_B" info \
    "differs — expected when a side signed its exe (the identity claim rides the presign digests above); investigate otherwise"
fi

if [ "$img_sha_A" = "$img_sha_B" ]; then
  row "twin image identity" "$img_sha_A" "$img_sha_B" pass "rebuilt .tfs per arm"
else
  hard_mismatch "$(basename "$img_A")" "$img_sha_A" "$img_sha_B"
  row "twin image identity" "$img_sha_A" "$img_sha_B" fail \
    "the #390 drift class surfaces here — the uploaded arm pair gives the byte-level audit. $(deviation_note "image:$HOST_ID")"
fi

# --- 4. source roll (hard) -------------------------------------------------
if [ -n "$src_sha_A" ] && [ -n "$src_sha_B" ]; then
  if [ "$src_sha_A" = "$src_sha_B" ]; then
    row "source roll sha256" "$src_sha_A" "$src_sha_B" pass "both arms built the same roll — the twin measured the build, not a chain move"
  else
    echo "::error::the twin's source rolls differ (arm A $src_sha_A, arm B $src_sha_B) — the chain gate's pinned-to-main roll moved BETWEEN the arms; this pair measured an input move, not nondeterminism"
    row "source roll sha256" "$src_sha_A" "$src_sha_B" fail "the chain gate moved mid-proof — re-dispatch the twin"
  fi
else
  row "source roll sha256" "" "" fail "an arm's card carries no built_from.sources record — the arc's provenance chain broke"
fi

# --- 5. toolchain + abi (informational) ------------------------------------
if [ -n "$toolchain_A" ] && [ -n "$toolchain_B" ]; then
  if [ "$toolchain_A" = "$toolchain_B" ]; then
    row "toolchain identity" "match" "match" info "the recorded toolchains are identical"
  else
    row "toolchain identity" "see the summary block" "see the summary block" info \
      "the recorded toolchains differ — on a red identity row this is the suspect list (a floating runner image or brew/MSYS2 resolution is the usual mover; across pools the builder-identity fields differ BY DESIGN — the #383 E5 scope note)"
  fi
else
  row "toolchain identity" "" "" info "an arm's card carries no toolchain record"
fi

if [ "$abi_A" != "absent" ] && [ "$abi_B" != "absent" ]; then
  if [ "$abi_A" = "$abi_B" ]; then
    row "abi" "$abi_A" "$abi_B" info ""
  else
    row "abi" "$abi_A" "$abi_B" info "DIFFERS — the rbconfig arch record moved between the arms"
  fi
fi

if [ "$failures" -eq 0 ]; then finish 0 green; else finish 1 red; fi
