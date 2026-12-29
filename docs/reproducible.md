# Reproducible builds — the claim, the scope, and the per-release proof

`docs/build-chain.md` ("The artifact reproducibility pins") owns the
**contract**: the pins that make two runs of the same tree produce the
same exe and `.tfs`. This file owns the **claim per leg** and the
**verification surface** — `.github/workflows/reproduce.yml`, which any
reader can dispatch against any published release, and which runs weekly
as the drift watch.

## The claim (and its scope)

For a release tag whose tree carries the reproducible-build arc:

> Same tag tree + same chain (tamatebako/ruby roll, tebako product pin,
> digest-pinned toolchain containers, pinned compilers) ⇒ byte-identical
> runtime exe (**pre-signing**) and byte-identical env image.

The scoped exclusions, all named in the leg's provenance (the release
shard's `built_from`), never silent:

- **Signing rewrites the exe after the claim's digest.** macOS codesign
  today, Windows Authenticode once spec 34 arms. The exe claim is scoped
  to `built_from.exe_sha256_presign`; the published (signed) exe verifies
  against its own `.sha256` sidecar, never against a rebuild.
- **brew floats within a runner image** (recorded, not pinned — the
  Brewfile pins formula names; the resolved versions land in
  `built_from.toolchain`).
- **MSYS2 rides the rolling repo** (recorded, not pinned — no snapshot
  mirror exists to pin against; the `pacman -Q` manifest's digest lands
  in `built_from.toolchain`). Windows byte-identity is therefore claimed
  only while the pacman resolution stands; a moved resolution is expected
  drift, and the toolchain record names it.
- The **runner image** is recorded in `built_from.toolchain` and floats
  on GitHub's schedule — a suspect, not a pin.

## The era law (why old tags verify differently)

The arc landed after v0.17.15. A tag whose tree predates it carries no
`ci/record-toolchain.sh` (the current workflow's build steps invoke it),
stamps its image manifest's `identity.created` with wall-clock time (no
`SOURCE_DATE_EPOCH` honor — its images can never byte-reproduce), and its
shards carry no `exe_sha256_presign` / `toolchain`. For those tags
reproduce.yml verifies the **published-integrity floor** — the leg's exe
and image download and sha256-verify against their published `.sha256`
sidecars, and the shard is proven in sync with those anchors — and says
so in the verdict. The identity rows light up automatically on the first
post-arc release; no workflow edit is needed.

| tag | era | what reproduce.yml verifies |
|---|---|---|
| ≤ v0.17.15 | pre-arc | published-integrity floor (exe/image ↔ sidecars ↔ shard) |
| first post-arc release and later | post-arc | the floor **plus** rebuilt-vs-published exe (presign-scoped) and image identity |

## reproduce.yml

```
gh workflow run reproduce.yml \
  -f tag=<vX.Y.Z> -f ruby_version=<e.g. 4.0.9> \
  -f platform=<linux-gnu|linux-musl|macos|windows> -f arch=<x86_64|arm64>
```

One dispatch verifies ONE published leg:

1. **era** — checks out the tag's tree (no build spend), decides the era
   (`ci/record-toolchain.sh` present?), flows the leg's `host_id` from
   the tag's own `Platform.host_id_for` (the grammar's single owner),
   and resolves the tag's commit SHA.
2. **rebuild** (era=post only) — dispatches the platform's thin trigger
   (`build-<platform>.yml`, publish defaults to false) **on the tag ref**
   and watches the run to completion. The tag's OWN pipeline definition
   runs: its checkouts are the event ref, never an input, so no
   cache-writing job ever builds an input-selected ref (the CodeQL
   `actions/cache-poisoning/direct-cache` class — an earlier shape of
   this workflow threaded such a ref into `_build-platform.yml` and was
   flagged; the tag-ref dispatch removes the taint instead of gating
   around it), and its cache writes land in the tag's own scope by the
   scope law, never the default branch's. The leg's own gates (boot
   smoke, spawn-edge acceptance) run in full, and the rebuilt bytes ship
   only as a run artifact. Two consequences worth knowing:
   - A signing platform signs in-leg during verification (macOS codesign
     + notarize; Authenticode once spec 34 arms) — harmless: the exe
     claim compares PRE-SIGNING digests from both sides' provenance
     records, never a signed file's hash.
   - Re-runs of the same tag restore the tag scope's build-prefix
     entries — the first run of a tag is the cold arm, later runs the
     warm arm (the E1/E2 asymmetry over time; the toolchain row still
     records every run's current toolchain).
3. **verdict** — `ci/reproduce-verdict.sh` renders the verdict table
   (step summary) and a JSON verdict artifact (30-day retention). This
   workflow holds no write grant at all — the verification can never
   touch the release.

The verdict rows:

| row | severity | meaning |
|---|---|---|
| published exe/image ↔ `.sha256` sidecar | hard | the trust anchors verify the served bytes (every era) |
| shard sha256 fields ↔ sidecars | hard | the shard (a mirror) has not drifted from the anchors |
| rebuilt exe identity | hard | era=post: the shard's `built_from.exe_sha256_presign` vs the rebuilt contract card's — both pre-signing digests, immune to signing state on either side (falls back to the byte digests when a side carries no presign record); the exe file-hash diff reports informationally |
| rebuilt image identity | hard | era=post: rebuilt `.tfs` vs the published image digest |
| source roll sha256, toolchain, abi | informational | the rebuilt contract card vs the shard — a red identity row's cause-of-death evidence (a moved roll = the chain drifted; a moved toolchain = the suspect list) |

A hard failure names the artifact, both hashes, and quotes the shard's
`built_from.toolchain` verbatim, then exits red **and uploads the rebuilt
artifact itself** (mismatch only — the hashes alone never close the read;
the byte-level diff of the rebuilt pair is the remaining evidence, so the
audit must not need a local rebuild). `gh run download` of the run's
`reproduce-verdict-*` artifact gives the machine-readable form, of
`reproduce-rebuilt-*` the rebuilt bytes.

## The weekly drift watch

`schedule: 17 3 * * 1` (Monday 03:17 UTC, default branch only — the
watch activates with the merge that lands this file). The schedule
self-dispatches a `workflow_dispatch` run for the latest non-shard
release's witness leg — **ruby 4.0.9 × linux-gnu × x86_64**, the leg the
arc's E2 twin-run proved byte-identical across two independent runners
(runs [44983654950](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/44983654950)
and [45000701327](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45000701327),
both on `3e25a6a`: exe `4d858ae0…` == the published v0.17.15 exe, image
`206081a8…` identical across the pair). The dispatch indirection exists
because `compute_matrix.rb` ignores the ruby/arch filters under a
`schedule` event; every verification run stays filter-honored. Repin the
witness leg when `matrix.json`'s tidy vocabulary moves.

A red weekly run means the CURRENT chain drifted from what the release
was built against — read the verdict's informational rows first (roll
sha, toolchain diff), then the failing job.

## The twin-run proofs (E3/E4/E5)

`reproduce.yml` diffs one rebuilt leg against its PUBLISHED bytes;
`.github/workflows/twin-run.yml` diffs TWO builds of the same commit
against each other — the twin the E3/E4/E5 proofs (issues
[383](https://github.com/tamatebako/tebako-runtime-ruby/issues/383) and
[390](https://github.com/tamatebako/tebako-runtime-ruby/issues/390))
call for:

```
gh workflow run twin-run.yml \
  -f ruby_version=<e.g. 4.0.9> \
  -f platform=<macos|windows|linux-gnu|linux-musl> -f arch=<arm64|x86_64>
```

One dispatch proves one leg, in five jobs:

1. **resolve** — flows the leg's `host_id` from the dispatch ref's own
   `Platform.host_id_for` (the grammar's single owner, the same flow
   reproduce.yml rides).
2. **arm-ref** — seats `repro/twin-<run-id>` at the SAME commit. The
   pair is cold on both arms by construction: arm A rides the dispatch
   ref, arm B the fresh ref, and the cache-scope law (a same-key cache
   never crosses refs) pays arm B the cold build — neither arm inherits
   the other's products. Both refs run the same pipeline definition
   (their checkouts are the event ref, never an input — the
   cache-poisoning class reproduce.yml's header names), the thin
   trigger's publish defaults to false, and the workflow holds no
   release grant. The cleanup job deletes the ref when the proof
   settles.
3. **build** (one matrix leg per arm) — dispatches the platform's thin
   trigger on the arm's ref and watches it to completion; a red arm
   fails the verdict by name with both run links.
4. **verdict** — `ci/twin-verdict.sh` diffs the arms' leg artifacts:

   | row | severity | meaning |
   |---|---|---|
   | twin exe identity | hard | both cards' `built_from.exe_sha256_presign` — the claim immune to signing state on either side (the file-hash diff reports informationally) |
   | twin image identity | hard | the two rebuilt `.tfs` digests — the #390 drift class (extension bundles) surfaces here |
   | source roll sha256 | hard | both cards' `built_from.sources[0].sha256` — a same-commit twin whose rolls differ measured the chain gate moving BETWEEN the arms, not nondeterminism; the row names that instead of indicting the build |
   | toolchain identity, abi | informational | the suspect list on a red row; across pools the builder-identity fields differ BY DESIGN (the #383 E5 scope note) |

   A hard mismatch fails the run naming the artifact + both hashes +
   both toolchain blocks, and uploads BOTH arms' full artifacts so the
   byte-level audit (which in-image file, which section) needs no local
   rebuild. `verdict.json` rides every run. A deviation NEVER mutes a
   row: on a leg whose per-leg table entry carries a named deviation,
   the red row's note names the tracking issue — a red verdict opens a
   named follow-up, never a quiet edit. (macos-arm64's image row left
   the deviation table at the owner's option-A pin, #390: the shipped
   build carries `-fno-vectorize` on the bigdecimal ext, so the row is a
   plain hard gate again.)

5. **cleanup** — deletes the cold arm's ref.

The levels map to dispatches, never to code paths:

| level | the proof per its issue | the dispatch |
|---|---|---|
| E3 | two builds of the same macOS leg on the same commit; diff the pre-signing exe hash + the image hash (identity gated only on brew/image-rustc drift — the pins the proof exercises) | `platform=macos` |
| E4 | the same twin on windows; byte-identity holds while the recorded MSYS2 resolution stands (a moved pacman set shows in the toolchain row) | `platform=windows` |
| E5 | the twin across time or pool: every dispatch lands each arm on a fresh runner instance by construction, and two dispatches separated in time are the cross-day pair; the toolchain row names any builder-identity move between them | any platform, dispatched twice across days |

### The E5 TU-level probe (`codegen-probe`)

The #390 drift has a named mechanism: Apple clang 16's loop vectorizer
rolls equal-cost SIMD lane/register choices **per compiler invocation**
on bigdecimal.c ([llvm/llvm-project#245566](https://github.com/llvm/llvm-project/issues/245566)
— 49 distinct objects of 50 in-job recompiles on one runner;
`-fno-vectorize` stabilizes, clang 15 and stock clang 22 are
byte-stable). The owner's option-A call pins it: the shipped darwin-arm64
build carries `-fno-vectorize` on the bigdecimal ext
(`BuildPasses.apply_codegen_pins!` at prepare — scoped to the one ext on
the one leg, at the cost of that ext building without the loop
vectorizer there). A full twin-run answers "did the shipped bytes
drift"; the probe job answers "does the compiler roll on this runner
today, under the shipped flag set" in about fifteen minutes, and it
watches the class boundary. It runs on a macos runner of the leg's arch
with:

- **the subject** — bigdecimal.c from the factory's own pinned roll
  (sha256-verified against the tarball's own `.sha256` sidecar; legacy
  SHA256SUMS for a pre-sidecar release), configured
  with the factory's triplet + `-mcpu` pin flowed from the builder
  model, the tree pinned by the factory's own `apply_codegen_pins!`
  entry point and the flags read back out of the pinned extconf.rb —
  recompiled 30× with the leg's SHIPPED flags. A roll is RED by name:
  the pin was dropped, or the TU rolls even pinned. No named deviation
  remains.
- **the controls** — nkf.c and racc's cparse.c (two of #390's seven
  drifted bundles; their class was the ld mtime hash, pinned at
  `-Wl,-S` — their COMPILE must be rock-stable), 10 recompiles each. A
  roll is RED: the drift class widened past bigdecimal.c — a new defect,
  not a deviation.
- **the pulse** — bigdecimal.c WITHOUT the ext pin (the roll's raw
  configure line), 10 recompiles, informational only: the pin's
  retirement signal. A byte-stable pulse means the toolchain stopped
  rolling and the pin can retire; a rolling pulse means the pin stays
  load-bearing.

The probe output (silicon, compiler, the exact compile lines, the
per-pass digests) uploads as the `codegen-probe-*` artifact.

**Observation (2026-12-21, runner macos-15):** the probe ran on
Apple clang 17.0.0 (clang-1700.0.13.5): controls 10/10 stable, the
subject with the shipped `-fno-vectorize` pin 30/30 stable, and the
un-pinned pulse 10/10 stable — the retirement signal. The leg's own
toolchain card still records Apple clang 16.0.0, so the pin stays until
the leg's compiler is confirmed past the rolling version.

### The verdict's own gate

A leg that has never gone red proves nothing. `twin-run.yml`'s
`gate-selftest` job (every PR touching the verification machinery)
feeds `ci/twin-verdict.sh` synthetic pairs: an identical pair must exit
green, and one deliberately drifted pair per class (image bytes, exe
presign digest, source roll) must exit red NAMING the drifted artifact.
`workflow_dispatch` with `selftest_mode=raw-red` runs the drifted pair
without the inversion — the red-on-purpose evidence a PR cites.

## Per-leg status

The claim per leg of the current release line, with the run that proves
it. "Pending" legs carry the arc's full pins and are expected green; the
table links the proving dispatch once one exists (the weekly watch keeps
the witness leg's row current; the E3/E4/E5 legs' mechanical surface is
`twin-run.yml` above — their cells fill with its dispatches, never with
hand-counted diffs).

| leg | exe scope | status | proving dispatch |
|---|---|---|---|
| linux-gnu × x86_64 | published bytes (unsigned) | **proven** — E2 twin-run, byte-identical exe + image across runners | runs [44983654950](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/44983654950) + [45000701327](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45000701327); weekly watch |
| linux-gnu × arm64 | published bytes (unsigned) | **proven** — twin-run [50822818677](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50822818677) green on ruby 4.0.10: the two cold arms' exe digest (`27dc8bfe…`), image digest (`2d9a4de6…`) and source roll (`d7e19967…`) are byte-identical, toolchain record identical | run [50822818677](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50822818677) (arms 50822899381 + 50822899415) |
| linux-musl × x86_64 | published bytes (unsigned) | **proven** — twin-run [50828847963](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50828847963) green on ruby 4.0.10: the two cold arms' exe digest (`02b32333…`), image digest (`8a910a81…`) and source roll (`90e81c5b…`) are byte-identical, toolchain record identical. (The first dispatch, 50822827728, raced a concurrent linux-musl twin's arm-A discovery on main; twin-run.yml now serializes proof dispatches.) | run [50828847963](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50828847963) (arms 50828944834 + 50828938098) |
| linux-musl × arm64 | published bytes (unsigned) | **proven** — twin-run [50822838165](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50822838165) green on ruby 4.0.10: the two cold arms' exe digest (`d8ddfe2f…`), image digest (`36c34647…`) and source roll (`90e81c5b…`) are byte-identical, toolchain record identical | run [50822838165](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50822838165) (arms 50822921474 + 50822917874) |
| macos × x86_64 | pre-signing digest (codesign rewrites the published exe) | **proven** — E3 twin-run [50819531105](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50819531105) green on main (ruby 4.0.10, commit `d8e24fc`): the two cold arms' pre-signing exe digest (`304fcb61…`), image digest (`a420000a…`) and source roll (`d7e19967…`) are byte-identical; the arm64 E3 pair's live leaks are fixed at the shared seam (rss gemspec writer-fingerprint normalization, #384/#385; `-Wl,-S` on the darwin bundle links + `-mcpu=apple-m1` for the ld mtime-hash class, #390); brew floats recorded-not-pinned | run [50819531105](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50819531105) (arms 50820242489 + 50820109045) |
| macos × arm64 | pre-signing digest (codesign rewrites the published exe) | **proven** — E3 + E5 twin-runs on main (ruby 4.0.10, commit `d8e24fc`): the two cold arms' pre-signing exe digest (`877888e6…`), image digest (`ecf7d7a5…`) and source roll (`d7e19967…`) are byte-identical; a second twin-run 31 minutes later reproduced the same exe and image digests (the E5 time-separated pair). The codegen probe's controls (nkf, cparse) compile byte-stable 10/10 and the shipped `-fno-vectorize` bigdecimal pin holds 30/30; the un-pinned pulse is byte-stable 10/10 on the probe runner's Apple clang 17.0.0 (the retirement signal — the pin stays until the leg's recorded Apple clang 16.0.0 is past the rolling version). A dispatch on a different commit differed only in the manifest's commit-derived `created` field (`SOURCE_DATE_EPOCH`), no nondeterministic content. Fixes behind the proof: the rss gemspec writer-fingerprint normalization (#384/#385), `-Wl,-S` on the darwin bundle links + `-mcpu=apple-m1` for the ld mtime-hash class (#390), and the `-fno-vectorize` bigdecimal pin (`BuildPasses.apply_codegen_pins!` at prepare, darwin-arm64 only; #390, llvm/llvm-project#245566); brew floats recorded-not-pinned | runs [50810276034](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50810276034) (arms 50810335236 + 50810350103) and [50815842639](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50815842639) (arms 50815923300 + 50815924330) — twin verdicts green; finding runs [45115623412](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45115623412) + [45115627353](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45115627353) (the E3 finding); [45343542975](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45343542975) + [45343546625](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45343546625) (the E5 finding) |
| windows × ucrt64 | published bytes (unsigned today; the compare reads the presign record the day Authenticode arms) | **proven (partial by construction)** — MSYS2 recorded-not-pinned: identity claimed only while the pacman resolution stands (the PE timestamp is `SOURCE_DATE_EPOCH`-fixed). E4 twin-run [50778172108](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50778172108) green: the two cold arms' pre-signing exe digest (`e8be7b9b…`), image digest (`23877eed…`) and source roll (`6303a119…`) are byte-identical, toolchain record identical. The E4 finding's mkmf.log debris class (#384) is swept at the deploy strip (#385) | run [50778172108](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50778172108) (arms 50778236772 + 50778234365); finding runs [45115688483](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45115688483) + [45115693211](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/45115693211) |
| windows × ucrt-arm64 | published bytes (unsigned today; same presign handling) | **proven (partial by construction)** — as ucrt64: MSYS2 recorded-not-pinned, so identity holds while the pacman resolution stands. E4 twin-run [50813837995](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50813837995) green: the two cold arms' pre-signing exe digest (`d62c3ffe…`), image digest (`ec010d2b…`) and source roll (`6303a119…`) are byte-identical, toolchain record identical | run [50813837995](https://github.com/tamatebako/tebako-runtime-ruby/actions/runs/50813837995) (arms 50813913826 + 50813915605) |

Pre-arc tags (≤ v0.17.15) verify the published-integrity floor on every
leg; their images stamped wall-clock time, so no identity claim exists
for them and none is made.

## Debugging a red verdict

1. The `::error::` names the artifact, the expected (published/presign)
   hash, and the rebuilt hash, and quotes the shard's
   `built_from.toolchain`.
2. Read the informational rows: a moved **source roll sha256** means the
   tamatebako/ruby roll drifted since the release (the chain gate rides
   `main`); a moved **toolchain** names the floating piece (runner image,
   brew, MSYS2).
3. Re-runs of the same tag restore the tag's own cache scope (the first
   run of a tag is cold, later runs warm) — both are valid evidence, and
   the verdict is identical either way; the toolchain row records every
   run's current toolchain regardless.
4. The rebuild is byte-honest by construction: reproduce.yml holds no
   write grant and the dispatched trigger's publish defaults to false —
   no asset of the release can be created, replaced, or deleted by a
   verification run, and the tag build's cache writes land in the tag's
   own scope, never the default branch's.
