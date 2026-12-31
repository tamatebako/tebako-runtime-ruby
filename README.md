# tebako-runtime-ruby

The tebako Ruby runtime factory. This repository builds the prebuilt Ruby
runtime packages that tebako packages run on, and publishes them as
releases.

## Objective

tebako packages a Ruby application into a single executable by stitching
the app onto a prebuilt runtime. Someone has to build that runtime once,
per Ruby version and per platform, so that packagers and end users never
compile anything. That someone is this repository.

## What this repository consumes

- **Pre-patched Ruby source releases** from
  [tamatebako/ruby](https://github.com/tamatebako/ruby): one
  `tfs-ruby-<version>-src.tar.gz` asset per supported Ruby version (plus
  per-platform scenario variants), each beside its own write-once
  `<asset>.sha256` sidecar (the trust anchor; a pre-sidecar release's
  legacy `SHA256SUMS` is the fallback). The pin lives in
  `build/lib/tebako_runtime_builder/source_fetcher.rb`
  (`DEFAULT_RELEASE`); a dispatch from the source factory bumps it by
  pull request, and the same pull request extends the build vocabulary
  (`tools/sync_matrix_vocabulary.rb`), so onboarding a Ruby version is a
  source-factory release with no manual edits here.
- **The tebako driver stack** (link unit) and the **`tfs` image CLI** from
  [tamatebako/tebako](https://github.com/tamatebako/tebako) releases,
  pinned by `contract.yml`'s `link_unit_release` and verified against the
  release's checksum sidecars.
- **CI containers** from tebako-ci-containers for the Linux legs.

Releases are the interface everywhere: this repository never consumes
another project's source tree.

## What this repository produces

Each release tag `v$(cat VERSION)` carries, per Ruby version × platform:

- **the runtime executable**
  (`tebako-runtime-<tebako-version>-ruby-<ruby-version>-<platform>`) — the
  interpreter with the tebako driver linked in;
- **the runtime filesystem image** (`<runtime>.tfs`) — the Ruby standard
  library and gems as a single mountable image, shipped next to the
  executable (the executable mounts it at boot; nothing is extracted).
  The image also carries the interpreter install's command scripts in
  `/bin` and declares them as `provides.entrypoints` in its L1 manifest
  (spec 30 §2's spawn surface): `gem`, `irb`, `rake`, `bundle`, `rdoc`
  and the rest of the line's bin inventory are what `tebako run
  ruby:<command>` and a payload's `runtime` edge `expose:` list dispatch
  to. The declaration is derived from the actual staged inventory and is
  read back out of the packed image before the artifact uploads;
- **the Windows Ruby DLL** (`<runtime>.dll`) on Windows only, where the
  runtime is a shared build so native extensions can bind against it;
- **a `.sha256` sidecar next to every served asset** — the trust anchor
  resolvers verify downloads against;
- **a `.manifest.json` shard per package** — the package's manifest entry
  (versions, checksums, sizes, mount root, image layout, build
  provenance, contract version, and the image/DLL companions);
- **detached OpenPGP signatures** (`.asc`) for every served name on
  signing-enabled lines.

The machine-readable resolution index is this repository's
**`tpkg-registry.yaml`** on the main branch, rendered from the release's
shards by the publish pipeline (`tools/registry_update.rb`) and landed by
bot pull request — never hand-edited, except `status: withdrawn` marks.

Older release lines are immutable: packages published under the
`<= 0.16.32` lines keep their original
`tebako-runtime-<tebako-version>-<ruby-version>-<platform>` spelling (no
`ruby` language segment) and stay installable forever; release lines
`>= 0.17.0` compose the name with the language segment. Tooling accepts
both spellings.

## The release contract

- **Byte-immutable payloads.** A published payload asset never changes
  under its name. Metadata (checksums, shards) is derivable and may be
  regenerated, but always describes the bytes actually served.
- **Contract version.** The loader ↔ runtime protocol (environment
  variables, argument layout, image handoff) is versioned as an integer
  in `contract.yml` (schema in `schema/`), locked in CI against the
  constant compiled into the runtime itself. A semantic change to that
  protocol bumps the integer by exactly one in both places in the same
  commit.
- **Verification at fetch, never per run.** Downloads are verified
  against the `.sha256` sidecars when they are installed into the local
  store; running a package performs no verification and no installation.
- **Every leg is gated before upload.** A freshly built runtime is
  boot-smoked in its own CI leg (see below); a failed smoke blocks the
  upload, and the publish pipeline fails loudly on any missing artifact.

## The build matrix

The platform and Ruby vocabulary lives in `.github/matrix.json`;
`scripts/compute_matrix.rb` derives each run's legs from
`.github/build-graph.yaml` (a leg runs only when something it reads
changed). The Ruby version sets are extended automatically on each
source-factory release (see "What this repository consumes").

Platforms today: linux-gnu and linux-musl, macOS, and Windows (ucrt64),
each on x86_64 and arm64 where the upstream and driver support holds.
The windows/arm64 leg is wired but stays disabled until the product
publishes the arm64 Windows link unit; publish runs additionally require
the `TEBAKO_SERVE_WINDOWS_ARM64` repository variable.

The **wasi** platform (the portable wasm32-wasip1 runtime pair,
tamatebako/tebako#1309) is in the vocabulary — release-asset spelling
`wasi-wasm32`, spec 03 §3 triplet `wasm32-wasi`, configure triplet
`wasm32-wasip1`, the `wasi` shard — and consumed as the source factory's
`tfs-ruby-<version>-src-wasm32-wasip1.tar.gz` (the `wasm32-wasip1`
scenario, opted in per version). It is built by its own builder form
(`tools/build_runtime --platform wasi`, `WasiBuilder`): the pinned
wasi-sdk + binaryen toolchain (`WasiToolchain`), the interpreter module
linked against the wasm32-wasip1 `tebako-driver`/`tfs` staticlib
(source-staged by `ci/link-unit-wasi.sh` — the product publishes no wasm
link-unit tarball, and the wasm target is LimniFS-only with no native
closure), and the same limnifs env image the native legs publish. Its
legs are GATED in `scripts/compute_matrix.rb`: the pinned source release
must carry the wasm tarball and the leg must be armed with
`TEBAKO_ENABLE_WASI_LEG`; until both hold, every wasi row is dropped
with a note naming the unmet condition. A gated `build-wasi.yml`
dispatches the shared `_build-platform.yml`; the wasi boot smoke runs the
pair under the pinned wasmtime host (`ci/wasm-host.sh`).

## Building a runtime locally

```sh
tools/build_runtime --ruby 3.3.7
```

produces `runtime-packages/tebako-runtime-$(cat VERSION)-3.3.7-<platform>`
plus its `.tfs` image (see `tools/build_runtime --help` for output path,
build prefix, source mirror/release overrides, and parallelism).

Running the executable standalone needs the image handoff:

```sh
TEBAKO_RUNTIME_IMAGE=$PWD/runtime-packages/<runtime>.tfs \
  runtime-packages/<runtime> --tebako-extract layout
```

### Preview rehearsal (local only)

A prerelease ruby line — for example `4.1.0-preview2` — can be rehearsed
end-to-end before release day, without touching the stable source pin or
the matrix vocabulary. In a `tamatebako/ruby` checkout, roll the patched
source tarball into a local mirror (the tool never modifies that repo's
`versions.yml`):

```sh
tools/preview_rehearsal 4.1.0-preview2 \
  --tarball /path/to/ruby-4.1.0-preview2.tar.gz \
  --sha256 <sha256 of the official tarball> \
  --output /tmp/ruby-preview-mirror
```

Then build the runtime against that mirror:

```sh
TEBAKO_RUST_LIBDIR=/path/to/staged-link-unit \
  tools/build_runtime --ruby 4.1.0-preview2 \
    --src-release preview-4.1.0-preview2 \
    --src-mirror file:///tmp/ruby-preview-mirror \
    --prefix /tmp/ruby-preview-prefix \
    --output runtime-packages/tebako-runtime-$(cat VERSION)-ruby-4.1.0-preview2-macos-arm64
```

`TEBAKO_RUST_LIBDIR` names the staged v2 link unit (`libtebako_driver.a`
+ `libtfs.a` + `closure/`, downloaded from the `contract.yml`
`link_unit_release` as the CI legs do). Ruby's version parser accepts
`x.y.z-suffix`; API/lib versions and predicates derive from the numeric
`x.y.z` line (`4.1.0-preview2` -> API 4.1.0, lib 410, `ruby40?`/ZJIT
true), and artifact names carry the suffix in the ruby segment
(`tebako-runtime-0.17.25-ruby-4.1.0-preview2-macos-arm64`). The
`scripts/compute_matrix.rb` and `tools/sync_matrix_vocabulary.rb`
asset-name regexes accept the suffix too. A development snapshot's
installed ABI directory carries Ruby's `RUBY_ABI_VERSION` suffix
(4.1.0-preview2 installs `lib/ruby/4.1.0+8`); the deploy pass flows the
built tree's `rbconfig.rb` `ruby_version` into the image layout's
`interpreter_api_version` and gem-home paths, and the boot-smoke probe
reads `RbConfig` instead of reconstructing `<major>.<minor>.0`.

Boot-smoke the built pair exactly as CI does:

```sh
TEBAKO_RUNTIME_ROOT=/tmp/ruby-preview-output bundle exec rspec --tag boot_smoke
```

A build with the default `--prefix .build` finds the stashed headers and
the `tfs` CLI the fixture needs without extra variables. For another
prefix, point the fixture at them:
`TEBAKO_SMOKE_RUBY_HEADERS=<prefix>/deps/stash_<version>/include/ruby-<abi>`
and
`TEBAKO_SMOKE_TFS=<prefix>/downloads/tfs/<sha256>/tfs-<release>-<platform>`.

Preview rehearsal is local only: preview versions never enter
`.github/matrix.json`, are never published, and release day stays the
stable source release pin + matrix vocabulary sync.

## CI layout

`.github/workflows/` holds a multi-staged hierarchy:
`_build-platform.yml` (the per-platform build/publish unit), four thin
platform triggers (`build-<platform>.yml`), `bump-source-pin.yml` (the
source-release pin bump), and `publish.yml` (the release coordinator).
The architecture, cache layout, and determinism invariants are documented
in `docs/build-chain.md` — read it before touching any workflow, the roll
tooling, or a cache key.

## Layout

- `VERSION` — the package version: package names and the release tag
  follow it (`v$(cat VERSION)`).
- `contract.yml` + `schema/` — the loader ↔ runtime contract version and
  its JSON schema; `scripts/check_contract_version.rb` locks it against
  the compiled-in constant.
- `build/` — the self-contained CMake build project (adapted to the
  pre-patched source): `CMakeLists.txt`, `cmake/`, `cmake-scripts/`,
  `src/`, `include/`, codegen templates in `resources/`, and the Ruby
  build tooling in `lib/`.
- `tools/build_runtime` — the build entry point (fetch → verify → build →
  package); `tools/registry_update.rb` renders the registry mirror from a
  release's shards; `tools/sync_matrix_vocabulary.rb` keeps the dispatch
  vocabulary in step with the source factory's releases.
- `Brewfile` — macOS host build dependencies (CI).

## Specs

```sh
bundle install
bundle exec rspec
```

### Runtime boot smoke

`spec/boot_smoke_spec.rb` (tag `:boot_smoke`) boots a built runtime
executable and exercises the packaged context from inside: the virtual
filesystem syscall surface, image IO and `$LOAD_PATH` resolution, gem
home and bundler, file locking, the openssl canary, dynamic extension
loading, the JIT support matrix, a compiled magnus (Ruby/Rust)
extension fixture that proves the executable's export surface serves the
ruby-rust gem ecosystem, and the spawn surface through the spec-17 entry
wire (`--tebako-entry gem --version` — the exact argv a shim hands the
runtime).

Point `TEBAKO_RUNTIME_ROOT` at a runtime root — a directory holding
exactly one `tebako-runtime-*` executable (a build leg's
`runtime-packages/`, a tebako-home runtime cache dir) or the executable
path itself — and run:

```sh
TEBAKO_RUNTIME_ROOT=runtime-packages bundle exec rspec --tag boot_smoke
```

Without the variable the class skips in a plain run and fails loudly when
targeted explicitly. CI runs the tag against each freshly built runtime
before the artifact upload.
