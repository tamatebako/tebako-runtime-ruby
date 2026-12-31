#!/usr/bin/env bash
# ci/wasm-host.sh <destdir>
#
# Installs the pinned wasm host the wasi runtime pair's boot smoke runs its
# interpreter module under (tamatebako/tebako#1309,
# tamatebako/tebako-runtime-ruby#509):
#
#   <destdir>/wasmtime/wasmtime   the wasmtime CLI (v52.0.1)
#
# A wasm artifact cannot exec on the runner: the boot smoke needs a preview1
# host to preopen the env image's directory and run the module. The pin is a
# version, never "latest" — the host's WASI behavior is part of the smoke's
# verdict — and both release tarballs are sha256-verified (the same trust
# discipline as ci/wasm-toolchain.sh in tamatebako/ruby). Prints the
# environment the caller exports (WASMTIME) and writes it to
# <destdir>/env.sh.
set -euo pipefail

dest="${1:?usage: ci/wasm-host.sh <destdir>}"
mkdir -p "$dest"

wasmtime_version="52.0.1"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    platform="x86_64-linux"
    sha="d9ba28a44c5eef07c6ca9290264433087895a601aef48ba7ea37d92922fdca9b"
    ;;
  Darwin-arm64)
    platform="aarch64-macos"
    sha="3b4db97627b6f58737f9fda994a861a49a38044382eaf357625233361fa57ef3"
    ;;
  *)
    echo "ci/wasm-host.sh: unsupported host $(uname -s)/$(uname -m) (pins cover Linux-x86_64 and Darwin-arm64)" >&2
    exit 1
    ;;
esac

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

tar="$dest/wasmtime-v${wasmtime_version}-${platform}.tar.xz"
if [ ! -f "$tar" ] || [ "$(sha256_of "$tar")" != "$sha" ]; then
  curl -fsSL -o "$tar" \
    "https://github.com/bytecodealliance/wasmtime/releases/download/v${wasmtime_version}/wasmtime-v${wasmtime_version}-${platform}.tar.xz"
fi
got="$(sha256_of "$tar")"
if [ "$got" != "$sha" ]; then
  echo "ci/wasm-host.sh: sha256 mismatch for $tar (want $sha, got $got)" >&2
  rm -f "$tar"
  exit 1
fi

if [ ! -x "$dest/wasmtime/wasmtime" ]; then
  rm -rf "$dest/wasmtime"
  mkdir -p "$dest/wasmtime"
  tar -xJf "$tar" -C "$dest/wasmtime" --strip-components=1
fi
[ -x "$dest/wasmtime/wasmtime" ] || { echo "ci/wasm-host.sh: the unpack left no wasmtime/wasmtime" >&2; exit 1; }
"$dest/wasmtime/wasmtime" --version >&2

cat > "$dest/env.sh" <<EOF
export WASMTIME="$dest/wasmtime/wasmtime"
EOF
cat "$dest/env.sh"
