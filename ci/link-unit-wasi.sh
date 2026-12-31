#!/usr/bin/env bash
# ci/link-unit-wasi.sh — stage the wasm32-wasip1 link unit for the wasi leg
# (tamatebako/tebako#1309, tamatebako/tebako-runtime-ruby#509).
#
# The product publishes no wasm link-unit tarball (Platform::LINK_UNIT_PIDS
# carries no wasi row, and ci/link-unit-download.sh's wasi branch misses BY
# DESIGN): the wasm pair's Rust side is built from the product source here,
# the wasm sibling of the POSIX/macos source staging.
#
# What the wasi leg links (spec 17 §1a — the preview1-scoped driver):
#   libtebako_driver.a   tebako-driver compiled for wasm32-wasip1. Its tfs
#                        dependency is LimniFS-only (no backend-remote, no
#                        C-backed dwarfs/squashfs, no crypto) — the staticlib
#                        carries the tfs C ABI (tebako_fs_*) the patched ruby
#                        io/dir/file/process TUs bind against, so there is
#                        no separate libtfs.a and NO closure/*.a: the wasm
#                        target links no native archive at all.
#   include/tebako/fs/c_api.h   the tfs C ABI header the ruby build includes.
#   include/tebako/fs/platform.h   the platform shim c_api.h includes. The
#                        product's c_api.h has always included it and the
#                        header ships ONLY in the prebuilt libtfs package
#                        the native legs provision (tamatebako/tebako's
#                        link-unit-floor-link-check.sh names the gap:
#                        "tebako/fs/platform.h ships nowhere"). The wasi leg
#                        consumes no libtfs package, so this staging fetches
#                        the header from the SAME pinned libtfs release the
#                        factory's CMake provisions (DWARFS_WR v0.13.0,
#                        build/CMakeLists.txt) and verifies its sha256.
#
# Output: .build/link-unit (the shape the build legs assert on; closure/ is
# empty by design — the windows/arm64 limnifs-only precedent).
#
# The ecosystem Rust pin (RUST_VERSION) and the wasm32-wasip1 target are
# provisioned by the workflow's dtolnay/rust-toolchain step (the compute
# job's rust-version output), exactly like the macos link-unit step.
set -euo pipefail

ws="${GITHUB_WORKSPACE:-$(pwd)}"
product="${TEBAKO_RS:-$ws/tebako-rs}"
out="${LINK_UNIT_OUT:-$ws/.build/link-unit}"
target="wasm32-wasip1"

die() { echo "ci/link-unit-wasi.sh: $*" >&2; exit 64; }

[ -f "$product/crates/tebako-driver/Cargo.toml" ] ||
  die "tebako product checkout missing at $product (the workflow checks tamatebako/tebako out there)"
[ -f "$product/include/tebako/fs/c_api.h" ] ||
  die "the tebako checkout carries no include/tebako/fs/c_api.h ($product)"

echo "== cargo build --release -p tebako-driver --target $target (preview1-scoped driver)"
( cd "$product" && cargo build --release -p tebako-driver --target "$target" )

archive="$product/target/$target/release/libtebako_driver.a"
[ -s "$archive" ] || die "the wasm build left no $archive"

# The staticlib must carry BOTH the driver entry (tebako_driver_boot) and
# the tfs C ABI the patched ruby TUs call (tebako_fs_open) — the ruby link
# fails an hour later without them, so the staging fails HERE by name.
nm_tool=""
# WASI_SDK_PATH is provisioned later by the build leg, not by this staging
# step; expand it only when set so `set -u` never trips on the staging run.
for candidate in llvm-nm ${WASI_SDK_PATH:+"$WASI_SDK_PATH/bin/llvm-nm"}; do
  if command -v "$candidate" >/dev/null 2>&1; then nm_tool="$candidate"; break; fi
done
if [ -n "$nm_tool" ]; then
  symbols="$($nm_tool --defined-only "$archive" 2>/dev/null | awk '{print $NF}')"
  for sym in tebako_driver_boot tebako_fs_open tebako_fs_init; do
    printf '%s\n' "$symbols" | grep -qx "$sym" ||
      die "$archive does not define $sym — the wasm driver staticlib is missing the wasip1 C ABI surface"
  done
  echo "wasm staticlib defines the driver entry + tfs C ABI (tebako_driver_boot, tebako_fs_open, tebako_fs_init)"
else
  echo "::warning::no llvm-nm on PATH — skipping the wasm staticlib symbol assert"
fi

mkdir -p "$out/include/tebako/fs" "$out/closure"
cp "$archive" "$out/libtebako_driver.a"
cp "$product/include/tebako/fs/c_api.h" "$out/include/tebako/fs/c_api.h"

# The platform shim c_api.h includes (see the header note above): the
# pinned libtfs release the factory's CMake provisions for the native legs.
libtfs_tag="v0.13.0"
platform_h_sha="862beaf010e961d0b6af897fe007b2fca94b2bedce15407157599a1ca5368888"
platform_h="$out/include/tebako/fs/platform.h"
curl -fsSL -o "$platform_h" \
  "https://raw.githubusercontent.com/tamatebako/libtfs/${libtfs_tag}/include/tebako/fs/platform.h" || die "cannot fetch tebako/fs/platform.h from tamatebako/libtfs@${libtfs_tag}"
if command -v sha256sum >/dev/null 2>&1; then
  got="$(sha256sum "$platform_h" | cut -d' ' -f1)"
else
  got="$(shasum -a 256 "$platform_h" | cut -d' ' -f1)"
fi
if [ "$got" != "$platform_h_sha" ]; then
  die "platform.h sha256 mismatch (want $platform_h_sha, got $got) — the libtfs ${libtfs_tag} tag moved or the pin is stale"
fi

echo "staged the wasm link unit at $out: libtebako_driver.a ($(wc -c < "$out/libtebako_driver.a") bytes) + include/tebako/fs/{c_api.h,platform.h} (closure/ empty by design)"
