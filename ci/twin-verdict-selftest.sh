#!/usr/bin/env bash
# ci/twin-verdict-selftest.sh — the gate's own gate. Builds synthetic
# twin artifact pairs and proves ci/twin-verdict.sh's behavior both ways:
#
#   green case  — identical exe presign digests, image digests, roll
#                 digests, toolchains: the verdict must exit 0.
#   red cases   — one deliberately drifted value per case (the image
#                 bytes, the exe's presign digest, the source roll
#                 digest): the verdict must exit 1 AND name the drifted
#                 artifact in an ::error::.
#
# Modes:
#   (default)   asserts the expectations above and exits 0 only when
#               every one holds — the shape CI runs on every change to
#               the verification machinery (a green selftest means the
#               gate trips when it must).
#   --raw-red   builds the drifted-image pair and execs the verdict with
#               NO inversion: the run goes red with the verdict's own
#               output. The red-on-purpose evidence run for a PR is one
#               dispatch in this mode (tebako-runtime-ruby#383's "the
#               leg fails red when fed a deliberately drifted artifact").
#
# The fixtures are synthetic by design: the gate under test is the
# COMPARE (hashes + cards), which any bytes exercise — spending two real
# builds to test the diff would be the factory's own waste law inverted.
set -euo pipefail

mode="${1:---assert}"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for tool in jq sha256sum ruby; do
  command -v "$tool" >/dev/null 2>&1 || { echo "::error::twin-verdict-selftest: $tool not on PATH"; exit 1; }
done

exe_stem="tebako-runtime-9.9.9-ruby-4.0.9-macos-arm64"

make_arm() { # make_arm <dir> <exe-byte> <image-byte> <presign-hex> <roll-hex> <toolchain-tag>
  local dir="$1"
  mkdir -p "$dir"
  printf 'synthetic exe bytes: %s\n' "$2" > "$dir/$exe_stem"
  printf 'synthetic image bytes: %s\n' "$3" > "$dir/$exe_stem.tfs"
  printf '%s\n' "$6" > "$dir/$exe_stem.abi"
  touch "$dir/.leg-complete"
  cat > "$dir/$exe_stem.contract.yaml" <<YAML
ruby_version: "4.0.9"
tebako_version: "9.9.9"
built_from:
  exe_sha256_presign: "$4"
  sources:
    - name: tfs-ruby-4.0.9-src.tar.gz
      sha256: "$5"
  toolchain:
    runner: "$6"
    clang: "synthetic"
YAML
}

verdict_env() { # verdict_env <arm-a-dir> <arm-b-dir>
  ARM_A_DIR="$1" ARM_B_DIR="$2" \
  ARM_A_LABEL="synthetic arm A" ARM_B_LABEL="synthetic arm B" \
  RUBY_VERSION="4.0.9" PLATFORM="macos" ARCH="arm64" HOST_ID="macos-arm64" \
  GITHUB_STEP_SUMMARY="$work/summary.md" \
    bash "$here/twin-verdict.sh"
}

roll="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
presign="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

case "$mode" in
  --raw-red)
    make_arm "$work/arm-a" same same "$presign" "$roll" toolchain-v1
    make_arm "$work/arm-b" same DRIFTED "$presign" "$roll" toolchain-v1
    echo "::notice::raw red-on-purpose run: the image bytes differ between the arms — the verdict must go red naming $exe_stem.tfs"
    exec env ARM_A_DIR="$work/arm-a" ARM_B_DIR="$work/arm-b" \
      ARM_A_LABEL="synthetic arm A" ARM_B_LABEL="synthetic arm B (deliberately drifted image)" \
      RUBY_VERSION="4.0.9" PLATFORM="macos" ARCH="arm64" HOST_ID="macos-arm64" \
      GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}" \
      bash "$here/twin-verdict.sh"
    ;;
  --assert)
    failures=0

    # green case
    make_arm "$work/g-a" same same "$presign" "$roll" toolchain-v1
    make_arm "$work/g-b" same same "$presign" "$roll" toolchain-v1
    if verdict_env "$work/g-a" "$work/g-b" > "$work/green.log" 2>&1; then
      echo "selftest green case: PASS (identical arms exit 0)"
    else
      echo "::error::selftest green case FAILED — identical arms went red:"; cat "$work/green.log"
      failures=$((failures + 1))
    fi

    # red cases: <name> <arm-b drift field> <expected ::error:: fragment>
    make_arm "$work/r1-a" same same "$presign" "$roll" toolchain-v1
    make_arm "$work/r1-b" same DRIFTED "$presign" "$roll" toolchain-v1
    if verdict_env "$work/r1-a" "$work/r1-b" > "$work/red-image.log" 2>&1; then
      echo "::error::selftest red-image case FAILED — a drifted image exited 0"
      failures=$((failures + 1))
    elif grep -q "twin-run reproducibility mismatch on $exe_stem.tfs" "$work/red-image.log"; then
      echo "selftest red-image case: PASS (drifted image exits 1 naming $exe_stem.tfs)"
    else
      echo "::error::selftest red-image case FAILED — red but unnamed:"; cat "$work/red-image.log"
      failures=$((failures + 1))
    fi

    drifted_presign="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    make_arm "$work/r2-a" same same "$presign" "$roll" toolchain-v1
    make_arm "$work/r2-b" same same "$drifted_presign" "$roll" toolchain-v1
    if verdict_env "$work/r2-a" "$work/r2-b" > "$work/red-exe.log" 2>&1; then
      echo "::error::selftest red-exe case FAILED — a drifted presign digest exited 0"
      failures=$((failures + 1))
    elif grep -q "twin-run reproducibility mismatch on $exe_stem (presign claim)" "$work/red-exe.log"; then
      echo "selftest red-exe case: PASS (drifted presign digest exits 1 naming the exe)"
    else
      echo "::error::selftest red-exe case FAILED — red but unnamed:"; cat "$work/red-exe.log"
      failures=$((failures + 1))
    fi

    drifted_roll="ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    make_arm "$work/r3-a" same same "$presign" "$roll" toolchain-v1
    make_arm "$work/r3-b" same same "$presign" "$drifted_roll" toolchain-v1
    if verdict_env "$work/r3-a" "$work/r3-b" > "$work/red-roll.log" 2>&1; then
      echo "::error::selftest red-roll case FAILED — a mid-proof chain move exited 0"
      failures=$((failures + 1))
    elif grep -q "the twin's source rolls differ" "$work/red-roll.log"; then
      echo "selftest red-roll case: PASS (a mid-proof chain move exits 1 naming itself)"
    else
      echo "::error::selftest red-roll case FAILED — red but unnamed:"; cat "$work/red-roll.log"
      failures=$((failures + 1))
    fi

    [ "$failures" -eq 0 ] || { echo "::error::twin-verdict selftest: $failures case(s) failed"; exit 1; }
    echo "twin-verdict selftest: all cases pass (the gate trips red on every drift class it owns)"
    ;;
  *)
    echo "::error::usage: twin-verdict-selftest.sh [--assert|--raw-red]"
    exit 1
    ;;
esac
