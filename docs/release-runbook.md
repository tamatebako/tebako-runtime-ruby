# Release runbook — tebako-runtime-ruby

How a runtime release ships under the multi-staged hierarchy. Written after the
2026-08-03 incident night; every rule here has a production scar behind it.

## The moving parts

- `.github/build-graph.yaml` — the dependency tree. Every matrix decision is
  computed from it by `scripts/compute_matrix.rb`; never duplicate path logic
  into workflow `paths:` filters.
- `build-<platform>.yml` × 4 — the thin triggers (push/PR/dispatch).
- `_build-platform.yml` — the one per-platform unit: compute → build → publish.
- `publish.yml` — the coordinator (era baselines, audits, slice dispatches).
- `scripts/release_adapter.rb` — this factory's declaration for the
  tebako-release gem (tamatebako/tebako-release, pinned at
  `release_tooling.yml`'s `release_tooling`): the per-leg publish jobs' upload +
  sign and the coordinator's audit run the gem's `tebako-release` exe —
  write-once per-leg asset upload, content skip, convergence loop,
  completeness gate, the spec 09 §5 signer. The machinery is spec-locked
  in the gem's own suite; this repo declares identity + policy only.
- `tools/registry_update.rb` — the registry renderer (spec 04 §2): the
  coordinator's release job renders `tpkg-registry.yaml` from the release's
  shards and lands it on main by bot PR. Spec-locked in
  `spec/registry_update_spec.rb`.
- tebako-ci-containers — the toolchain images, tagged per factory VERSION.

## Normal operations

### Cut a new runtime release (VERSION bump)

1. **Tag the containers FIRST.** The container legs pull
   `ghcr.io/tamatebako/tebako-<image>:<VERSION>-<arch>`; a VERSION bump without
   the images fails every container leg with `manifest unknown`:

   ```sh
   gh api -X POST repos/tamatebako/tebako-ci-containers/dispatches \
     -f event_type='tebako release' -F 'client_payload[tag]=vX.Y.Z'
   ```

   Wait for `build-containers` to go green (both images × both arches).
2. PR the VERSION bump; merge when the tree-computed legs are green.
3. The merge push fires the four triggers with publish=true. Their legs
   publish the tidy set in-leg (write-once names each leg owns) and sign
   them; the coordinator's release job audits the whole matrix and lands
   the registry PR. The per-platform acceptance jobs then install the
   PUBLISHED pair through the pinned tebako CLI and run the boot smoke's
   native_open probe against the installed bytes (the macos arm64 leg
   was the tebako#1125 entitlement class's stripping-platform canary
   until the macos-14 image's 2026-11-02 retirement — the sign
   script's static profile assertion carries the class now;
   docs/build-chain.md's signing-profile section owns the story).
4. Fire the era baseline when you want the full catalog:

   ```sh
   gh workflow run publish.yml -f ruby_filter=catalog -f platform=all -f publish=true
   ```

5. Audit (read-only, no builds):

   ```sh
   gh workflow run publish.yml -f ruby_filter=catalog -f platform=all -f audit=true -f publish=false
   ```

### Dispatch shapes (coordinator inputs)

- one ruby everywhere: `ruby_filter=4.0.6, platform=all`
- one platform, all rubies: `ruby_filter=full, platform=windows`
- one ruby on one platform: `ruby_filter=4.0.6, platform=windows`
- era baseline (every published version): `ruby_filter=catalog`
- dry run: `publish=false`; audit only: `audit=true` + `publish=false`

### A new ruby source release (pin bump)

tamatebako/ruby publishes `tfs-ruby-*-src` → `bump-source-pin.yml` opens the pin
PR → a human merges → the push that moves `DEFAULT_RELEASE` rebuilds **exactly
the versions whose tarballs moved** (the two pins' SHA256SUMS decide), on every
platform. No manual dispatch is needed; the `repository_dispatch 'tebako
release'` route exists for back-compat only.

### Publishing topology and the 1000-asset cap

A GitHub release object caps at **1000 assets**. Since the dual-signature
transition every served name ships as itself + `.asc` + `.pqc.asc` (3x the
package files): a 5-line `full` publish wants ~1260 assets and would wedge
mid-fleet — it did on v0.17.25 (run 50269551061: the object reached exactly
1000 assets and the windows/macos sign legs failed closed on `file_count`).

The coordinator's `plan` job therefore shards **any multi-line selection**
(`full`, `tidy`, `catalog`, or a comma list, no `release_tag` override) per
ruby line × platform: `v<VERSION>-ruby<line>-<platform>` (e.g.
`v0.17.25-ruby4.0-linux-gnu`), each object ~70–200 assets. A single-line
selection or an explicit `release_tag` stays one shard (`v<VERSION>`). The
resolver already tries the per-line×platform tag, the per-line tag, then
`v<VERSION>`; registry rows name the shard tag they came from in
`release.ref`. Locked behaviorally in `spec/build_workflow_spec.rb`.

Republishing after a mid-fleet cap wedge (v0.17.25):

1. Delete the unsharded partial release object, keeping its tag:
   `gh release delete v<version> --yes --cleanup-tag=false`.
2. Dispatch `publish.yml` (`ruby_filter=full`, `force_rebuild=true`) on the
   fixed `main` — `prepare-release` recreates every shard object; all legs
   are pure creates.
3. The coordinator renders the registry from every shard tag; merge the bot
   PR.
4. The coordinator's tail also publishes a tiny **index-only aggregate
   release object** under the version tag `v<version>` (tebako#1265 / trr#468):
   the union of every shard card as `manifest.json` + derived `SHA256SUMS.txt`,
   signed (`.asc` + `.pqc.asc`). The shards remain the byte store; this object
   exists so the product-default channel (channel 4 / prefless installs) can
   enumerate released versions after a multi-line publish had to shard. A
   `force_rebuild` deletes it at `prepare-release` and the tail republishes it
   fresh (never a per-asset delete).

### Actions cache budget and retention

The repo cap is **100 GB** and the retention default **7 days** (keep it: an
entry untouched for 7 days belongs to a superseded source generation and is
dead weight; the cap's LRU eviction is the hard guard, retention is hygiene).
Cache keys are `tebako-runtime-<os>-<arch>-<ruby>-<src_sha256>-v<CACHE_VER>`
(no artifact version — trr#462): one warm set is ~10 GB for the 2-ruby tidy
matrix and ~25–40 GB for the 5-ruby full matrix, so 100 GB holds ~2 source
generations. Bump `CACHE_VER` only when the build inputs themselves change;
never per release. Old-key entries from before a key change are pruned once
the new key has saved (the version-bearing keys can no longer be hit).

## The invariants (learned 2026-08-03)

1. **Write a release's assets once.** Fresh-name CREATEs are reliable even
   during backend incidents; a delete+rewrite of an asset name can 422 for
   *hours* while replicas flap. The per-platform publishes tolerate this via
   the convergence loop (46-min budget) and content-skip, but during a
   declared-bad window prefer: builds-only dispatches (`publish=false`) → one
   single-pass publish when the backend recovers.
2. **There is no monolithic manifest on the release to hand-edit (spec 13
   §2a).** `manifest.json` / `SHA256SUMS.txt` are consumer-side derivations
   (`tebako-pkg release-index`) computed from the shards + the asset
   listing; the shards themselves are write-once per leg. If a shard or
   sidecar is wrong but its assets are intact, the repair is re-running
   that leg's publish (or `BACKFILL_METADATA=true` for a pre-shard
   release), never an edit.
3. **The release is the store.** Assets persist; the shards mirror them.
   Consumers read the shards (or the registry); the `.sha256` sidecars are
   the trust anchor, and on signing-enabled lines every served name's
   `.asc` rides next to it (spec 09 §5).
4. **Legs publish concurrently — there is nothing to serialize (roadmap
   85).** Every leg writes only names it owns, so the old global publish
   group is gone from the publish path; the `publish-runtime-packages`
   group remains on the coordinator's audit+registry job as politeness
   (two coordinators need not interleave), and the registry PR is
   arbitrated by git itself.
5. **A failed publish is always re-runnable** — content-skips make reruns
   cumulative-safe. Prefer rerunning over improvising.
6. **Check for stray dispatches before assuming a queue stall.** A lost
   `repository_dispatch 'tebako release'` against the factory fans out a
   full-catalog publish. `gh run list --workflow publish.yml` shows them.
7. **A wedged asset settles once per publish run (learned 2026-08-20).**
   Warn-and-keep-previous is durable: the settled package stems persist in
   the workspace ledger (`.tebako-publish-settled`, one job's lifetime) so
   the per-platform invocations never re-attempt a settled asset, every
   delete-wait is wall-clock-bounded (2 s polls, 60 s deadline, named
   `DeletionPropagationTimeout`, plus a 15 s post-absence grace before the
   next POST — on 0.16.8 the name stayed 422 `already_exists`-blocked ~15 s
   past the deletion's visible absence), and each asset's total retry
   effort is
   capped (`PER_ASSET_UPLOAD_BUDGET`, 300 s, checked between attempts — an
   in-flight POST is never cut off). The step ends green with a summary
   naming every package that kept its previous bytes; the refresh lands on
   a FORCE_REBUILD publish after the backend recovers.
8. **Payload assets are byte-immutable per name (owner-locked, learned
   2026-08-23).** A re-publish's rebuilt package can differ from the
   published bytes — and the delete+re-upload of a differing same-name
   asset is exactly what wedges the name server-side (the 0.16.6
   re-publish's 422 cycles). The reproducibility pins (same-commit
   `SOURCE_DATE_EPOCH`, digest-pinned toolchain containers, pinned
   gcc/rustc, the rbconfig/dSYM scrubs) scope the determinism claim to
   the PRE-SIGNING bytes: every contract sidecar carries
   `built_from.exe_sha256_presign` + the leg's `built_from.toolchain`
   identity for the E1/E2 re-run diff, macOS/windows signing rewrites
   the exe after that digest by design, and the brew + MSYS2 package
   sets are recorded-not-pinned (no snapshot mirror exists to pin
   against). The immutability rule does not relax until E1/E2 proves
   the pins on the current catalog.
   A plain re-publish KEEPS the published asset (a loud `::warning` names
   both shas), reverts its manifest entry to the published sha
   (byte-truthful), and settles the package stem for the rest of the run.
   The refresh needs a FORCE_REBUILD publish. Missing ≠ different bytes:
   a name the release does not carry uploads fresh, and the completeness
   gate still fails on a missing expected name.

## Incident field notes (2026-08-03)

- Symptom: uploads time out but land; retries 422 `already_exists`;
  listings and the download edge disagree for minutes; a deleted name 422s
  re-uploads for hours. Diagnosis path: by-id delete → 204/404 on the
  primary while another replica still lists it. There is no in-band fix —
  budgeted convergence + single-pass republish is the playbook.
- The status page said "All Systems Operational" through the whole thing.
  Trust probes (by-id GET after DELETE, a served-content sha compare), not
  the page.
- API clients: `gh pr`/`gh run` (GraphQL) EOF'd while `gh api` (REST)
  answered; git pushes needed the https+token form with retries while ssh:22
  was refused. A token can also be edge-blocked per-IP (connections die
  after the Authorization header; unauthenticated 200s, garbage-token 401s) —
  an IP change cleared it.

## Incident field notes (2026-08-20, the wedge loop)

- Symptom: the publish step (run 32346716268) burned its entire 150-minute
  timeout on the FIRST asset pair it processed
  (`tebako-runtime-0.16.4-3.1.6-linux-gnu-arm64` + its `.tfs`); zero of 338
  assets were updated before GitHub cancelled the job.
- Root cause 1 — warn-keep was not durable. The exe wedged (its deleted
  name 422'd re-uploads), ground the full retry budget (~20 min), and
  warn-kept; then its own `.tfs` re-entered the replace path, wedged the
  same way, and RE-RAISED — the warn-keep gate matched only top-level
  manifest entries, and a facet's previous bytes live in its package's
  `image`/`dll` block. The platform invocation died (exit 1), the next
  platform's invocation re-attempted the same exe from scratch, and the
  exe↔tfs cycle repeated once per platform until the timeout.
- Root cause 2 — no per-asset bound. Every 422 re-armed the
  deletion-propagation wait and the escalating backoff with no wall-clock
  cap, so one wedged asset could consume the whole job.
- Fixed behavior: the wait polls every 2 s under a 60 s deadline and ends
  in the named `DeletionPropagationTimeout` (delete call sites demote it to
  a loud warning — the upload budget absorbs the held name); warn-keep
  records the package stem in the workspace ledger and never re-attempts a
  settled asset or its facets for the rest of the run; the warn-keep gate
  covers facets; `PER_ASSET_UPLOAD_BUDGET` (300 s) caps each asset's retry
  effort; the step ends green with a summary naming every package that kept
  its previous bytes.
- Log-reading trap: the runner stamps log lines at FLUSH time, and Ruby
  block-buffers stdout to a pipe — lines written minutes apart (sleeps
  included) appeared 2 ms apart in this incident's log, reading as a busy
  spin that was not one. The release uploader (now the tebako-release
  gem) sets `$stdout.sync = true`; trust the message content, and only
  trust timestamps when the publisher flushes per line.

## Incident field notes (2026-08-23, the 0.16.6 re-publish)

- Symptom: the 0.16.6 re-publish died on
  `tebako-runtime-0.16.6-3.2.11-macos-x86_64.tfs` (publish job
  97169906686, 10:56:57Z), failing all four platform passes. The release
  already carried every payload asset from an earlier attempt; the
  rebuild was not byte-identical (that line predates the reproducibility
  pins — invariant 8 states today's scoped claim), so
  the byte-differs path delete+re-uploaded each changed same-name asset —
  GitHub wedged the names server-side (POST 422 `Validation Failed`
  cycles ~7 min apart, the known eventual-consistency flaw) until the
  per-asset retry budget exhausted.
- Root cause: the replace-on-digest-drift path assumed a re-publish's
  rebuilt bytes SHOULD replace the published ones. With a
  non-bit-reproducible build that is every re-publish — and the delete
  is the wedge. The trr#121 rate-limit ride-out held; it was never the
  problem.
- Fixed behavior (owner-locked): a published release's payload assets
  are byte-immutable PER NAME unless FORCE_REBUILD. A byte-differing
  same-name asset warn-keeps — the wedge path's keep mechanism extended
  to the normal byte-differs path: `::warning` with both shas, the
  published asset stays, `apply_stale_keeps` reverts the manifest entry
  to the published sha (byte-truthful), and the package stem settles in
  the workspace ledger for the rest of the run. No delete, no upload —
  no wedge. FORCE_REBUILD keeps the replace path as-is; a missing name
  still uploads fresh and the completeness gate still fails on one.

## Incident field notes (2026-11-13, the Apple PLA expiry)

- Symptom: the v0.17.10 full publish (run 43387783522) failed every macOS
  package leg (9 of 10; the tenth was still building when diagnosed) at the
  notarize step, after codesign verified clean: `Error: HTTP status code:
  403. A required agreement is missing or has expired.` The linux and
  windows legs were unaffected; the publish stage correctly held (never a
  partial release).
- Root cause: Apple refreshed the Developer Program License Agreement
  overnight — the same App Store Connect API key had notarized v0.17.9's
  macOS legs green ~15 hours earlier, so the credentials were fine; the
  legal agreement under them had lapsed. This is an account-level state,
  not a key, cert, or workflow fault: nothing in CI can see it coming and
  no retry fixes it.
- Diagnosis path: all failures in one platform family, identical 403 text,
  codesign green + notarize red. That signature IS the expired agreement —
  do not rotate keys or touch the p12; they are not implicated.
- Fix (owner-only, ~5 min): the Account Holder signs in at
  appstoreconnect.apple.com and accepts the pending agreement (banner, or
  Business → Agreements). Effective immediately. Then `gh run rerun <id>
  --failed` once the run has no active jobs — the green linux/windows legs
  are not rebuilt; only the failed macOS legs re-run, and the publish
  stage proceeds on the full matrix.
- Standing note: any 403 from the notary with "agreement" in the body is
  this. Budget the blast radius as every macOS leg in every repo that
  signs (runtimes, packed payloads, the product) until the account holder
  accepts.
