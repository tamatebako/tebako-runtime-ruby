#!/usr/bin/env bash
# ci/image-sbom.sh — generate the leg's env-image CycloneDX SBOM with the
# PINNED product CLI's `sbom` verb (inventory mode — the document lists
# what the image carries, never a runtime walk; tebako-runtime-ruby#389,
# runtime-manifest MINOR 3), staged beside the image as
# <image>.cdx.json.
#
# The CLI is the pin's own release asset (contract.yml's
# link_unit_release — the publish legs all run on ubuntu-24.04, so the
# linux-gnu-x86_64 CLI is the worker for every platform's image), the
# download verified against the release API's server-computed digest — a
# MISMATCH is a supply-chain event (exit 65, never a silent skip), the
# link-unit lane's own discipline. The verb landed in v2.8.102: a
# predating pin answers "unknown command" and fails the run BY NAME
# (never a silent skip — the publish would otherwise carry the exe facet
# without the image one).
#
# Usage: ci/image-sbom.sh <image-path> <release>
#   <image-path> is the leg's staged env image
#   (runtime-packages/<stem>.tfs); <release> is the link_unit_release
#   pin. Skips (notice, exit 0) when the pin is empty (a source build
#   pins no product CLI to run); the additive shard block then simply
#   carries no image facet.

set -euo pipefail

image=${1:?usage: image-sbom.sh <image-path> <release>}
release=${2:-}

if [ ! -f "$image" ]; then
  echo "::error::no staged env image at $image — the SBOM stage runs after the leg's artifact download and guard"
  exit 65
fi

if [ -z "$release" ]; then
  echo "::notice::link-unit pin empty (a source build) — no pinned product CLI to generate the env-image SBOM; the leg publishes without one"
  exit 0
fi

ver=${release#v}
asset="tebako-${ver}-linux-gnu-x86_64"
digest=$(gh api "repos/tamatebako/tebako/releases/tags/$release" \
  --jq ".assets[] | select(.name == \"$asset\") | .digest")
if [ -z "$digest" ]; then
  echo "::error::$release publishes no $asset — the pinned product release must carry the CLI the image SBOM generates with"
  exit 65
fi

dl=$(mktemp -d)
trap 'rm -rf "$dl"' EXIT
gh release download "$release" --repo tamatebako/tebako --pattern "$asset" --dir "$dl" --clobber
expected=${digest#sha256:}
actual=$(openssl dgst -sha256 -r "$dl/$asset" | cut -d' ' -f1)
if [ "$actual" != "$expected" ]; then
  echo "::error::$asset sha256 mismatch: release API declares $expected, the download is $actual — refusing the CLI (a supply-chain event, never a silent skip)"
  exit 65
fi
chmod +x "$dl/$asset"

# The verb probe (the registry gate's pattern): a CLI carrying the verb
# answers its usage line; a predating one answers "unknown command"
# (non-zero exit on both — the TEXT is the discriminator).
probe_out="$("$dl/$asset" sbom 2>&1 || true)"
if echo "$probe_out" | grep -q "unknown command"; then
  echo "::error::the pinned product CLI ($release) predates the sbom verb — bump contract.yml's link_unit_release to a release that carries it (>= v2.8.102)"
  exit 65
fi

# Reproducible timestamp: the run's commit epoch (the build legs' same
# SOURCE_DATE_EPOCH). A regenerated env-image SBOM must be byte-identical
# across legs/attempts — otherwise the uploader sees drift on a write-once
# name and tries to delete+reupload it (the GitHub 422 propagation wedge).
sde="${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || echo 0)}"
SOURCE_DATE_EPOCH="$sde" "$dl/$asset" sbom "$image" --out "${image}.cdx.json"
if [ ! -s "${image}.cdx.json" ]; then
  echo "::error::the pinned CLI left no ${image}.cdx.json — refusing to publish the leg under-described"
  exit 65
fi
echo "env-image SBOM generated with the pinned product CLI ($release), staged as ${image}.cdx.json"
