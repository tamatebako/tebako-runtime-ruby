#!/usr/bin/env bash
# ci/link-unit-sbom-download.sh — flow the pinned link unit's CycloneDX
# SBOM (a tamatebako/tebako release asset) into the leg's staged
# runtime-packages/, renamed to the SERVED exe's name
# (<served-exe-name>.cdx.json — runtime-manifest MINOR 3,
# tebako-runtime-ruby#389). The document is the product's own build-time
# capture: the factory stages it verbatim, never re-authors it (SSOT).
#
# The verify is the link-unit lane's own discipline
# (ci/link-unit-download.sh): the release API's server-computed digest
# is the authority (the product ships no .sha256 sidecar for the
# document), a MISSING document on a release that publishes the unit is
# a named error, and a digest MISMATCH is a supply-chain event — exit
# 65, never a silent skip.
#
# Usage: ci/link-unit-sbom-download.sh <os> <arch> <release> <stem>
#   <stem> is the leg's package stem (tebako-runtime-<ver>-ruby-<ruby>-
#   <host_id>); the staged and served exe names both carry no ".exe"
#   suffix. Skips
#   (notice, exit 0) when the pin is empty (a source build has no
#   upstream document to flow) or the platform's unit is not published
#   (the link-unit leg source-builds it — the pin-hit script's own miss
#   rule); the additive shard block then simply carries no exe facet.

set -euo pipefail

os=${1:?usage: link-unit-sbom-download.sh <os> <arch> <release> <stem>}
arch=${2:?}
release=${3:-}
stem=${4:?}

# The product release's platform ids (release.yml's matrix.platform) —
# the bash mirror of TebakoRuntimeBuilder::Platform::LINK_UNIT_PIDS
# (the Ruby owner; ci/link-unit-download.sh's pin-hit fetch carries the
# same table).
case "$os/$arch" in
  linux-gnu/x86_64)  pid=linux-gnu-x86_64 ;;
  linux-gnu/arm64)   pid=linux-gnu-arm64 ;;
  linux-musl/x86_64) pid=linux-musl-x86_64 ;;
  linux-musl/arm64)  pid=linux-musl-arm64 ;;
  macos/x86_64)      pid=macos-x86_64 ;;
  macos/arm64)       pid=macos-arm64 ;;
  windows/x86_64)    pid=x86_64-windows-gnu ;;
  windows/arm64)     pid=aarch64-windows-gnu ;;
  # The wasi leg source-stages its link unit (ci/link-unit-wasi.sh) — no
  # published wasm unit exists to flow an SBOM from (tebako#1309): the
  # same miss rule as a unit-less platform, never an error.
  wasi/wasm32)
    echo "::notice::the wasi leg source-stages its link unit (no published wasm unit) — no upstream exe SBOM to flow"
    exit 0 ;;
  *) echo "::error::no link-unit platform id for $os/$arch"; exit 64 ;;
esac

exe="runtime-packages/${stem}"
# The staged windows exe carries NO suffix — the stem itself is the file
# (v0.17.24's windows legs taught the shape; the served release names
# lack ".exe" too: v0.17.23's windows-ucrt64 assets). Never invent it.
if [ ! -f "$exe" ] && [ -f "${exe}.exe" ]; then exe="${exe}.exe"; fi
if [ ! -f "$exe" ]; then
  echo "::error::no staged runtime executable at $exe (nor $exe.exe) — the SBOM stage runs after the leg's artifact download and guard"
  exit 65
fi

if [ -z "$release" ]; then
  echo "::notice::link-unit pin empty (a source build) — no upstream exe SBOM to flow; the leg publishes without one"
  exit 0
fi

ver=${release#v}
unit="link-unit-${ver}-${pid}.tar.gz"
sbom="link-unit-${ver}-${pid}.cdx.json"
listing=$(gh api "repos/tamatebako/tebako/releases/tags/$release" --jq '.assets[] | .name + " " + .digest')
if ! echo "$listing" | grep -q "^${unit} "; then
  echo "::notice::no published $unit on $release (the link-unit leg source-builds this platform) — no upstream exe SBOM to flow"
  exit 0
fi

digest=$(echo "$listing" | grep "^${sbom} " | cut -d' ' -f2 || true)
if [ -z "$digest" ]; then
  echo "::error::$release publishes $unit but no $sbom — a release that carries the unit carries its SBOM; refusing to publish the leg under-described"
  exit 65
fi

dl=$(mktemp -d)
trap 'rm -rf "$dl"' EXIT
gh release download "$release" --repo tamatebako/tebako --pattern "$sbom" --dir "$dl" --clobber
expected=${digest#sha256:}
actual=$(openssl dgst -sha256 -r "$dl/$sbom" | cut -d' ' -f1)
if [ "$actual" != "$expected" ]; then
  echo "::error::$sbom sha256 mismatch: release API declares $expected, the download is $actual — refusing the document (a supply-chain event, never a silent skip)"
  exit 65
fi

cp "$dl/$sbom" "${exe}.cdx.json"
echo "exe SBOM $sbom verified (sha256 $expected), staged verbatim as ${exe}.cdx.json"
