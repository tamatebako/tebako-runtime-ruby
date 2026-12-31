# frozen_string_literal: true

require "spec_helper"
require "yaml"
require "open3"
require "json"
require "fileutils"

# The .build cache-key composition is a contract between the compute job
# (which emits per-version src_sha256 into the ruby matrix) and the build
# job (which keys the cache on it). Fault isolation: the key carries the
# version's OWN source tarball sha256, so a per-line source change
# re-spends only that line's legs; CACHE_VER stays the manual escape
# hatch; and the trailing workspace-drive segment (tebako-runtime-ruby#405,
# empty on POSIX) keeps a restored prefix's baked absolute paths on the
# drive that wrote them. Locked here so a drift between the two jobs fails
# loudly.
RSpec.describe "build-platform reusable workflow" do
  let(:workflow_path) { File.join(REPO_ROOT, ".github", "workflows", "_build-platform.yml") }
  let(:workflow) { YAML.load_file(workflow_path) }

  it "keys the .build cache on the version's own source tarball sha256" do
    cache_step = workflow.fetch("jobs").fetch("build").fetch("steps")
                         .find { |step| step["name"] == "Cache build prefix" }
    # Never keyed on the artifact version: VERSION moves names, not the
    # built tree, and keying on it cold-missed every leg on every
    # release-version bump (trr#462).
    expect(cache_step.dig("with", "key")).to eq(
      "tebako-runtime-${{ matrix.env.os }}-${{ matrix.env.arch }}-${{ matrix.ruby.version }}-" \
      "${{ matrix.ruby.src_sha256 }}-v${{ env.CACHE_VER }}" \
      "${{ steps.prefix-drive.outputs.suffix }}"
    )
    expect(cache_step.dig("with", "restore-keys").to_s)
      .to include("needs.compute.outputs.tebako-version")
  end

  # tebako-runtime-ruby#405: the restored .build prefix bakes absolute
  # paths at configure/prepare time (CMakeCache.txt's CMAKE_CACHEFILE_DIR,
  # the Makefile's TEBAKO_MINILIBS with TEBAKO_RUST_LIBDIR absolute,
  # config.status's LIBRUBYARG_STATIC), so a cross-drive restore is dead by
  # construction (run 46526021929 attempts 1-2: a main-leg C:\a prefix
  # restored on a D:\a runner — cmake's "different than the directory
  # c:/a/..." refusal, then the miniruby link dying on
  # C:/a/.../libtebako_driver.a). The drive segment in the key makes the
  # cross-drive restore impossible BY CONSTRUCTION, and the guard step is
  # the named failure for a key-wiring drift. Locked structurally.
  it "keys the build prefix on the workspace drive and guards the restored drive" do
    steps = workflow.fetch("jobs").fetch("build").fetch("steps")
    names = steps.map { |step| step["name"].to_s }

    # The segment computation rides the shared script (the CI logic owns
    # the shell, never the YAML run-block), runs before the cache step,
    # and shares the cache step's host-only gate.
    prefix_drive = steps.find { |step| step["id"] == "prefix-drive" }
    expect(prefix_drive).not_to be_nil
    expect(prefix_drive.fetch("run")).to eq("bash ci/build-prefix-key.sh")
    expect(prefix_drive.dig("env", "LEG_OS")).to eq("${{ matrix.env.os }}")
    expect(prefix_drive["if"]).to eq("matrix.env.container == null")
    expect(names.index("Compute the build prefix's workspace-drive segment"))
      .to be < names.index("Cache build prefix")
    cache_key = steps.find { |step| step["name"] == "Cache build prefix" }
                     .dig("with", "key").to_s
    expect(cache_key).to end_with("${{ steps.prefix-drive.outputs.suffix }}")

    # The named assert: windows-only, after the link-unit download (the
    # archives the baked spelling names must exist for the resolution
    # check), before the build.
    guard = steps.find { |step| step["name"] == "Guard the restored build prefix's workspace drive (windows)" }
    expect(guard).not_to be_nil
    expect(guard["if"].to_s).to include("matrix.env.container == null", "matrix.env.os == 'windows'")
    expect(guard.fetch("run")).to eq("bash ci/build-prefix-workspace-guard.sh")
    expect(names.index("Guard the restored build prefix's workspace drive (windows)"))
      .to be > names.index("Assert the staged link unit is complete")
    expect(names.index("Guard the restored build prefix's workspace drive (windows)"))
      .to be < names.index("Build runtime on Windows")
  end

  # The windows link-unit source staging (ci/link-unit.sh, the pin's miss
  # path) once hardcoded the msys64 root as /d/a/_temp/msys64 — a literal
  # D: drive, silently wrong on a C:\a draw (tebako-runtime-ruby#405's
  # class). It resolves the workspace drive at use time through the shared
  # ci/workspace-drive.sh — locked so the literal cannot return.
  it "resolves the windows link-unit msys root from the workspace drive (never a literal)" do
    src = File.read(File.join(REPO_ROOT, "ci", "link-unit.sh"))
    expect(src).to include("ci/workspace-drive.sh")
    expect(src).not_to include("/d/a/_temp/msys64")
    expect(src).not_to include("/c/a/_temp/msys64")
  end

  # tebako#716's era gate (spec 05 §2's era law): the language segment of
  # the package name is a COMPUTED output of the compute job, keyed on the
  # run's own tebako version (never a repo-wide constant) so a mop-up rerun
  # of a <= 0.16.32 line keeps composing old-era names. Every compose site
  # of the package name in the workflow threads that output — a site that
  # drops the infix composes a name the gem's era-gated uploader/audit
  # never expects, and vice versa. Locked here so a drift fails loudly.
  it "gates the package-name language segment on the run's tebako version (tebako#716)" do
    compute = workflow.fetch("jobs").fetch("compute")
    expect(compute.dig("outputs", "lang-infix")).to eq("${{ steps.get-version.outputs.lang-infix }}")
    step = compute.fetch("steps").find { |s| s["id"] == "get-version" }
    expect(step.fetch("run")).to include("cat VERSION", "0.17.0", "lang-infix=ruby-")
    text = File.read(workflow_path)
    compose = text.scan(/tebako-runtime-\$\{\{ needs\.compute\.outputs\.tebako-version \}\}-(.{0,60})/)
    expect(compose).not_to be_empty
    compose.flatten.each do |tail|
      expect(tail).to start_with("${{ needs.compute.outputs.lang-infix }}"),
                      "a tebako-runtime-<ver>- compose site does not thread the lang-infix output"
    end
  end

  it "consumes the object-shaped ruby matrix rows everywhere (no bare matrix.ruby left)" do
    expect(File.read(workflow_path)).not_to include("${{ matrix.ruby }}")
  end

  # The native closure depends on the platform triplet only — staging it
  # inside the ruby matrix paid the full native build per version (the
  # catalog's 22 legs per platform-arch; windows paid it per leg before
  # the hoist). The link-unit job stages ONCE per platform-arch from a
  # ruby-free matrix — every platform, windows included — and the build
  # legs download.
  it "stages the link unit once per platform-arch (a ruby-free matrix)" do
    link_unit = workflow.fetch("jobs").fetch("link-unit")
    matrix = link_unit.fetch("strategy").fetch("matrix")
    expect(matrix).to eq("env" => "${{fromJson(needs.compute.outputs.link-unit-matrix)}}")
    expect(link_unit["if"]).not_to include("windows")
  end

  it "keys no link-unit cache on a ruby version" do
    workflow.fetch("jobs").fetch("link-unit").fetch("steps").each do |step|
      key = step.dig("with", "key")
      expect(key).not_to include("ruby") if key
    end
  end

  # Triplet-scoping is the cache-correctness rule: rust-cache's default key
  # (job + lockfile hashes) names no triplet, so two triplets on a shared
  # job name would silently share one target-dir entry. Every cargo cache
  # in the workflow keys on (os, arch) explicitly — the same key shape the
  # POSIX link-unit job carries.
  it "keys every cargo target cache on the platform triplet (never the default)" do
    workflow.fetch("jobs").each_value do |job|
      job.fetch("steps", []).each do |step|
        next unless step.fetch("uses", "").to_s.start_with?("Swatinem/rust-cache@")

        key = step.dig("with", "key").to_s
        expect(key).to include("${{ matrix.env.os }}")
        expect(key).to include("${{ matrix.env.arch }}")
      end
    end
  end

  it "has the build legs download the staged unit, never rebuild it per ruby" do
    build = workflow.fetch("jobs").fetch("build")
    expect(build.fetch("needs")).to eq(%w[compute preflight-containers link-unit roll-source])
    steps = build.fetch("steps")
    download = steps.find { |step| step["name"] == "Download the staged link unit" }
    expect(download["if"]).to be_nil # every platform downloads, windows included
    expect(download.dig("with", "path")).to eq(".build/link-unit")
    assertion = steps.find { |step| step["name"] == "Assert the staged link unit is complete" }
    expect(assertion["if"]).to be_nil
    expect(assertion["run"]).to include("libtebako_driver.a", "libtfs.a", "closure")
    per_leg_rebuilds = steps.select do |step|
      ["Checkout the tebako product repo (the link unit source)",
       "Checkout dwarfs-rs (link-unit sibling path dep)",
       "Stage the POSIX link unit",
       "Build + stage the windows-gnu link unit",
       "Set up vcpkg for the link unit"].include?(step["name"])
    end
    expect(per_leg_rebuilds).to be_empty
  end

  # The pin-hit consumption path (contract.yml link_unit_release): the
  # link-unit job attempts the published-unit download first, and every
  # source-build step is gated on the miss — a pinned run is a ~30 s
  # download, never a closure rebuild.
  it "attempts the published link-unit download before any source build" do
    steps = workflow.fetch("jobs").fetch("link-unit").fetch("steps")
    names = steps.map { |step| step["name"].to_s }
    download_index = names.index("Download the published link unit (pin hit)")
    expect(download_index).not_to be_nil
    builders = steps.select { |step| step["name"].to_s.start_with?("Stage the", "Build + stage") }
    expect(builders).not_to be_empty
    builders.each do |step|
      expect(step["if"].to_s).to include("steps.published.outputs.hit != 'true'"),
                                 "#{step["name"]} must be gated on the download missing"
      expect(names.index(step["name"])).to be > download_index
    end
  end

  # The roll cache keys on the hash of the ROLLED INPUTS (versions.yml +
  # patches/ + schema/ + tools/ — the complete input set of tools/apply),
  # never the ruby branch sha: the determinism contract makes the rolled
  # bytes a pure function of the inputs, so a harness-only ruby commit
  # restores in seconds instead of re-rolling 2.5 GB (and minting the
  # cache-cap pressure that evicts the build-prefix entries). The
  # checkout must precede the cache step — hashFiles needs the tree.
  it "keys the roll cache on the rolled-inputs content hash, never the branch sha" do
    steps = workflow.fetch("jobs").fetch("roll-source").fetch("steps")
    names = steps.map { |step| step["name"].to_s }
    cache = steps.find { |step| step["name"] == "Cache the roll" }
    key = cache.dig("with", "key").to_s
    expect(key).to include("hashFiles('ruby-src/versions.yml'")
    expect(key).not_to include("chain-sha")
    checkout = steps.find { |step| step["name"] == "Checkout tamatebako/ruby (the chain source)" }
    expect(checkout["if"]).to be_nil # always — the key's hashFiles needs the tree
    expect(names.index("Checkout tamatebako/ruby (the chain source)")).to be < names.index("Cache the roll")
  end

  # The staged-unit cache stands in for the published pin while no
  # product release ships the units: keyed on the product + dwarfs-rs
  # SHAs and the recipe hash (never a ruby version, never a ruby branch
  # sha), restored before any source-build step, with every source-build
  # and warmer step gated on the miss — a re-run with an unmoved product
  # tree is a seconds-scale restore, never another fat-LTO build.
  it "restores the staged link unit before any source build" do
    steps = workflow.fetch("jobs").fetch("link-unit").fetch("steps")
    names = steps.map { |step| step["name"].to_s }
    staged = steps.find { |step| step["name"].to_s == "Cache the staged link unit" }
    expect(staged).not_to be_nil
    expect(staged.dig("with", "path")).to eq(".build/link-unit")
    key = staged.dig("with", "key").to_s
    expect(key).to include("${{ matrix.env.os }}", "${{ matrix.env.arch }}",
                           "steps.unit-key.outputs.tebako", "steps.unit-key.outputs.dwarfs")
    expect(key).not_to include("ruby")
    # The key's SHAs come from the checkouts — resolve runs after them.
    expect(names.index("Resolve the link-unit input SHAs"))
      .to be > names.index("Checkout the tebako product repo (the link unit source)")
    # The restored unit gets the same completeness assertion the legs do.
    assertion = steps.find { |step| step["name"].to_s == "Assert the restored staged unit is complete" }
    expect(assertion).not_to be_nil
    expect(assertion["if"].to_s).to include("steps.staged.outputs.cache-hit == 'true'")
    expect(assertion["run"]).to include("libtebako_driver.a", "libtfs.a", "closure")
    # Every builder/warmer gated on the miss, after the cache step.
    builders = steps.select do |step|
      step["name"].to_s.start_with?("Stage the", "Build + stage", "Set up vcpkg", "Setup MSys",
                                    "Install pacman", "Configure the vcpkg", "Restore the vcpkg",
                                    "Cache the cargo", "Cache vcpkg", "Cache the musl")
    end
    expect(builders).not_to be_empty
    builders.each do |step|
      expect(step["if"].to_s).to include("steps.staged.outputs.cache-hit != 'true'"),
                                 "#{step["name"]} must be gated on the staged-unit cache missing"
      expect(names.index(step["name"])).to be > names.index("Cache the staged link unit")
    end
  end

  # The windows dogfood consumes THIS run's fresh artifacts (the 4.0.6
  # leg's package + devkit): a run that computed no legs (an arch slice,
  # an unaffected diff) must skip it — and verify must not require it —
  # never fail on a missing artifact (the arch_filter=arm64 dispatch
  # class).
  it "gates the dogfood and verify's dogfood requirement on run == 'true'" do
    dogfood = workflow.fetch("jobs").fetch("dogfood")
    expect(dogfood.fetch("if").to_s).to include("needs.compute.outputs.run == 'true'")
    expect(dogfood.fetch("if").to_s).to include("contains(needs.compute.outputs.ruby-matrix, '4.0.6')")
    verify_run = workflow.fetch("jobs").fetch("verify").fetch("steps")
                         .find { |step| step["name"] == "Gate on the legs" }
    expect(verify_run.fetch("run"))
      .to include("needs.compute.outputs.run == 'true' && contains(needs.compute.outputs.ruby-matrix, '4.0.6')")
  end

  # Spec 13 §2a's de-rendezvous (roadmap 85) as its OWN job (#190): the
  # leg that built a package publishes it and signs its served names from
  # the publish job — write-once names the leg owns alone, so N legs
  # publish concurrently with zero rendezvous, and a publish-layer
  # failure re-runs as a download + upload, never a rebuild. Locked
  # structurally so the publish can never creep back into the build job
  # or out into a shared coordinator-side mutation.
  it "publishes and signs from the publish job, gated on run && inputs.publish && !inputs.audit" do
    jobs = workflow.fetch("jobs")
    build_steps = jobs.fetch("build").fetch("steps")
    build_names = build_steps.map { |step| step["name"].to_s }

    # The build job hands off an immutable in-run artifact: the
    # .leg-complete marker is written after every gate and before the
    # upload, and the upload carries hidden files (the marker is
    # dot-hidden; upload-artifact excludes dotfiles by default).
    marker = build_steps.find { |step| step["name"] == "Mark the leg complete" }
    upload = build_steps.find { |step| step["name"] == "Upload runtime package" }
    expect(marker).not_to be_nil
    expect(upload.dig("with", "include-hidden-files")).to be(true)
    expect(build_names.index("Mark the leg complete")).to be < build_names.index("Upload runtime package")
    # The publish can never creep back into the build job.
    expect(build_names).not_to include("Publish the leg's runtime package (spec 13 §2a)",
                                       "Sign the leg's release assets (spec 09 §5)")

    publish_job = jobs.fetch("publish")
    expect(publish_job.fetch("needs")).to eq(%w[compute build])
    expect(publish_job.fetch("if")).to eq(
      "${{ always() && !cancelled() && needs.compute.outputs.run == 'true' && inputs.publish && !inputs.audit }}"
    )
    # The publish matrix mirrors the build matrix's axes exactly (a pair
    # that never built never publishes).
    expect(publish_job.dig("strategy", "matrix")).to eq(
      jobs.fetch("build").dig("strategy", "matrix")
    )

    steps = publish_job.fetch("steps")
    names = steps.map { |step| step["name"].to_s }
    download = steps.find { |step| step["name"] == "Download the leg's runtime packages" }
    guard = steps.find { |step| step["name"] == "Guard the artifact's completeness" }
    publish = steps.find { |step| step["name"] == "Publish the leg's runtime package (spec 13 §2a)" }
    sign = steps.find { |step| step["name"] == "Sign the leg's release assets (spec 09 §5)" }
    [download, guard, publish, sign].each { |step| expect(step).not_to be_nil }
    # A red/absent artifact fails named, never publishes partial bytes.
    expect(download.fetch("continue-on-error")).to be(true)
    expect(guard.fetch("run")).to include("steps.download.outcome", ".leg-complete")
    # The order is the contract: download → guard → publish → sign.
    dl, gd, pu, sg = ["Download the leg's runtime packages", "Guard the artifact's completeness",
                      "Publish the leg's runtime package (spec 13 §2a)",
                      "Sign the leg's release assets (spec 09 §5)"].map { |n| names.index(n) }
    expect(dl).to be < gd
    expect(gd).to be < pu
    expect(pu).to be < sg
    # The machinery is the tebako-release gem; the leg scopes both tools
    # to its own (ruby, platform) slice: the publish reads a one-row
    # expected matrix, the signer a one-stem scope. No FORCE_REBUILD —
    # #189's republication is the coordinator's prepare-release job.
    expect(publish.fetch("run")).to include("bundle exec tebako-release upload")
    expect(publish.dig("env", "EXPECTED_ENV_MATRIX")).to eq("[${{ toJSON(matrix.env) }}]")
    expect(publish.dig("env", "EXPECTED_RUBY_MATRIX")).to eq("[${{ toJSON(matrix.ruby) }}]")
    expect(publish.dig("env", "TEBAKO_VERSION")).to eq("${{ needs.compute.outputs.tebako-version }}")
    expect(publish.dig("env", "TEBAKO_RELEASE_SIGNING_ENABLED")).to eq("${{ vars.TEBAKO_RELEASE_SIGNING_ENABLED }}")
    expect(publish.dig("env", "TEBAKO_RELEASE_SIGNING_KEYID")).to eq("${{ vars.TEBAKO_RELEASE_SIGNING_KEYID }}")
    # spec 09 §5b: the same PQC arming secret and key primary ride the
    # publish leg too — the shard declares pqc_signature only when armed.
    expect(publish.dig("env", "TEBAKO_PQC_RELEASE_SIGNING_KEY")).to eq("${{ secrets.TEBAKO_PQC_RELEASE_SIGNING_KEY }}")
    expect(publish.dig("env", "TEBAKO_PQC_RELEASE_SIGNING_KEYID")).to eq("${{ vars.TEBAKO_PQC_RELEASE_SIGNING_KEYID }}")
    expect(publish.fetch("env")).not_to have_key("FORCE_REBUILD")
    expect(sign.fetch("run")).to include("bundle exec tebako-release sign")
    expect(sign.dig("env", "SIGN_ONLY_STEMS")).to eq(
      "tebako-runtime-${{ needs.compute.outputs.tebako-version }}-${{ needs.compute.outputs.lang-infix }}" \
      "${{ matrix.ruby.version }}-${{ matrix.env.host_id }}"
    )
    expect(sign.dig("env", "TEBAKO_RELEASE_SIGNING_KEY")).to eq("${{ secrets.TEBAKO_RELEASE_SIGNING_KEY }}")
    expect(sign.dig("env", "TEBAKO_PQC_RELEASE_SIGNING_KEY")).to eq("${{ secrets.TEBAKO_PQC_RELEASE_SIGNING_KEY }}")
    expect(sign.dig("env", "TEBAKO_PQC_RELEASE_SIGNING_KEYID")).to eq("${{ vars.TEBAKO_PQC_RELEASE_SIGNING_KEYID }}")
    # The verify gate depends on the publish legs on publish runs.
    expect(jobs.fetch("verify").fetch("needs")).to include("publish")
  end

  it "accepts publish as a workflow_call input (force_rebuild is the coordinator's, #189)" do
    inputs = workflow.dig(true, "workflow_call", "inputs") # YAML 1.1: the `on:` key parses as boolean true
    expect(inputs.dig("publish", "type")).to eq("boolean")
    expect(inputs.dig("publish", "default")).to be(false)
    expect(inputs).not_to have_key("force_rebuild")
  end

  # reproduce.yml (docs/reproducible.md) verifies a release tag by
  # dispatching the thin trigger ON THE TAG's ref — never by threading an
  # input-selected ref into this workflow's checkouts. The first
  # verification shape did exactly that (a source_ref input), and CodeQL's
  # actions/cache-poisoning/direct-cache gate flagged it: an input-derived
  # checkout ref inside these cache-writing jobs lets a dispatch leave
  # input-selected bytes in the default branch's cache scope. The
  # analyzer and the security semantics agree; this workflow therefore
  # takes no "build from an arbitrary ref" input. Locked here so the
  # class cannot return.
  it "takes no source_ref or skip_codesign input (the CodeQL cache-poisoning class must not return)" do
    inputs = workflow.dig(true, "workflow_call", "inputs") # YAML 1.1: the `on:` key parses as boolean true
    expect(inputs).not_to have_key("source_ref")
    expect(inputs).not_to have_key("skip_codesign")
  end

  it "exposes the compute matrices and version as workflow_call outputs for the coordinator" do
    outputs = workflow.dig(true, "workflow_call", "outputs") # YAML 1.1: the `on:` key parses as boolean true
    %w[run env-matrix ruby-matrix tebako-version].each do |key|
      expect(outputs).to have_key(key)
    end
  end

  # The boot smoke gates the upload (owner directive: a broken runtime
  # fails its own pipeline, never ships): every leg runs a boot-smoke step
  # AFTER its build and BEFORE the artifact upload, and a red step skips
  # the upload. Locked structurally so a workflow edit can never silently
  # un-gate the upload.
  it "gates the artifact upload behind a boot-smoke step on every leg" do
    steps = workflow.fetch("jobs").fetch("build").fetch("steps")
    names = steps.map { |step| step["name"].to_s }
    smoke_indexes = names.each_index.select { |i| names[i].start_with?("Boot-smoke the fresh runtime") }
    upload_index = names.index("Upload runtime package")
    expect(smoke_indexes).not_to be_empty
    expect(upload_index).not_to be_nil
    expect(smoke_indexes.max).to be < upload_index
  end

  # The openssl native-extension canary compares the probed state against
  # the expectation recorded per leg (issue 40 tripwire): every boot-smoke
  # step must carry the record.
  it "records the openssl canary expectation on every boot-smoke step" do
    steps = workflow.fetch("jobs").fetch("build").fetch("steps")
    smoke_steps = steps.select { |step| step["name"].to_s.start_with?("Boot-smoke the fresh runtime") }
    expect(smoke_steps).not_to be_empty
    smoke_steps.each do |step|
      expect(step.dig("env", "TEBAKO_SMOKE_EXPECT_OPENSSL")).to(satisfy { |value| %w[ok fail].include?(value) })
    end
  end

  # The spawn-edge acceptance (#211) is the per-leg gate for the
  # executable-edge spawn surface (the tamatebako/ruby#121 + tebako#691
  # bug class): every leg runs it AFTER the boot smoke (the gate rides the
  # leg's built artifacts and its pin-verified tfs CLI) and BEFORE the
  # leg-complete marker, so a red gate publishes nothing. One arm per
  # platform class (POSIX host, musl-in-alpine, windows-msys), each fed
  # the leg's ruby/tebako versions. The harness checkout rides
  # inputs.harness_ref like the windows dogfood, never a hardcoded branch.
  # Locked structurally so a workflow edit can never silently un-gate the
  # marker.
  it "gates the leg-complete marker behind a spawn-edge acceptance arm per platform class" do
    steps = workflow.fetch("jobs").fetch("build").fetch("steps")
    names = steps.map { |step| step["name"].to_s }
    smoke_indexes = names.each_index.select { |i| names[i].start_with?("Boot-smoke the fresh runtime") }
    gate_indexes = names.each_index.select { |i| names[i].start_with?("Spawn-edge acceptance") }
    checkout_index = names.index("Checkout the spawn-edge harness (tamatebako/ruby)")
    marker_index = names.index("Mark the leg complete")
    upload_index = names.index("Upload runtime package")
    expect(smoke_indexes).not_to be_empty
    expect(gate_indexes.length).to be >= 3
    expect(checkout_index).not_to be_nil
    expect(marker_index).not_to be_nil
    expect(gate_indexes.min).to be > smoke_indexes.max
    expect(gate_indexes.min).to be > checkout_index
    expect(gate_indexes.max).to be < marker_index
    expect(marker_index).to be < upload_index
    gate_indexes.map { |i| steps[i] }.each do |step|
      fed = step.dig("env", "RUBY_VERSION") == "${{ matrix.ruby.version }}" ||
            step["run"].to_s.include?("RUBY_VERSION=${{ matrix.ruby.version }}")
      expect(fed).to be(true), "spawn-edge arm '#{step["name"]}' is not fed the leg's ruby version"
      # The harness cd's into its scratch dir for the proof run: a
      # relative RUNTIME_PKG_DIR dies 127 after the cd (the first gate
      # round failed exactly so on every POSIX leg). Each arm must
      # absolutize the package dir before invoking the harness.
      absolutized = step["run"].to_s.include?('RUNTIME_PKG_DIR="$(cd "$RUNTIME_PKG_DIR" && pwd)"') ||
                    step["run"].to_s.include?("-e RUNTIME_PKG_DIR=/mnt/w/")
      expect(absolutized).to be(true),
                             "spawn-edge arm '#{step["name"]}' does not absolutize RUNTIME_PKG_DIR"
      # Under pipefail a missing tfs cache dir makes find exit 1; an
      # unguarded assignment dies silently BEFORE the ::error:: guard
      # (the linux-gnu legs failed exactly so). The || true must ride
      # inside the command substitution.
      guarded = step["run"].to_s.match?(%r{-name 'tfs-\*(\.exe)?' -type f 2>/dev/null \| head -1 \|\| true\)})
      expect(guarded).to be(true),
                         "spawn-edge arm '#{step["name"]}' can die silently on a missing tfs cache dir"
    end
    # Container legs (linux-gnu, linux-musl) build with a container-local
    # prefix: the pin-verified tfs CLI that packs the env image lives at
    # /root/.build/downloads/tfs inside the container and must be copied
    # OUT to the host-visible .build/downloads/tfs or the gate's find has
    # nothing to resolve.
    container_build = steps.find { |step| step["name"].to_s == "Build runtime using ci container" }
    expect(container_build).not_to be_nil
    expect(container_build["run"].to_s).to include("cp -a /root/.build/downloads/tfs/. /mnt/w/.build/downloads/tfs/")
    checkout = steps[checkout_index]
    expect(checkout.dig("with", "ref")).to eq("${{ inputs.harness_ref || 'main' }}")
  end

  # The toolchain containers are the build toolchain itself — a mutable
  # ghcr tag under an unchanged container_version would move every
  # containerized leg's compiler silently. contract.yml's
  # container_digests is the recorded pin: compute flows it, preflight
  # proves recorded == live (the registry's Docker-Content-Digest header,
  # via ghcr's anonymous-token flow) before any leg spends compute, and
  # the container legs pull name:tag@digest. Locked structurally so a
  # workflow edit can never drop the pin back to the bare tag.
  it "pins the toolchain containers by digest, proven live at preflight" do
    jobs = workflow.fetch("jobs")
    compute = jobs.fetch("compute")
    expect(compute.dig("outputs", "container-digests"))
      .to eq("${{ steps.get-container-digests.outputs.container-digests }}")
    step = compute.fetch("steps").find { |s| s["id"] == "get-container-digests" }
    expect(step.fetch("run")).to include("container_digests")

    preflight_steps = jobs.fetch("preflight-containers").fetch("steps")
    preflight = preflight_steps.find { |s| s["name"].to_s.start_with?("Verify every referenced container manifest") }
    expect(preflight.dig("env", "CONTAINER_DIGESTS")).to eq("${{ needs.compute.outputs.container-digests }}")
    expect(preflight.fetch("run")).to include("Docker-Content-Digest", "ghcr.io/token", "moved")

    container_build = jobs.fetch("build").fetch("steps")
                          .find { |step| step["name"].to_s == "Build runtime using ci container" }
    expect(container_build.dig("env", "CONTAINER_DIGESTS")).to eq("${{ needs.compute.outputs.container-digests }}")
    expect(container_build.fetch("run")).to include("@${digest}")
  end

  # The run's single build timestamp (reproducible builds): compute
  # derives ONE SOURCE_DATE_EPOCH from the HEAD commit and every leg
  # stamps it — the image manifest's identity.created and the packed
  # image's metadata reproduce on a same-commit re-run. Host legs read
  # the job env; the container step passes it through docker's -e.
  it "flows one SOURCE_DATE_EPOCH from compute into every build leg" do
    jobs = workflow.fetch("jobs")
    compute = jobs.fetch("compute")
    expect(compute.dig("outputs", "source-date-epoch")).to eq("${{ steps.get-sde.outputs.epoch }}")
    sde = compute.fetch("steps").find { |s| s["id"] == "get-sde" }
    expect(sde.fetch("run")).to include("git log -1 --format=%ct")

    build = jobs.fetch("build")
    expect(build.dig("env", "SOURCE_DATE_EPOCH")).to eq("${{ needs.compute.outputs.source-date-epoch }}")
    container_build = build.fetch("steps")
                           .find { |step| step["name"].to_s == "Build runtime using ci container" }
    expect(container_build.fetch("run")).to include("-e SOURCE_DATE_EPOCH")
  end

  # The macos legs once consumed the runner image's rustc, which floats
  # with the image — a toolchain move under an unchanged pin. The in-leg
  # pin (the same ci/prepare-rust-toolchain.sh the container legs run)
  # closes it, fed the FLOWED ecosystem pin.
  it "pins the ecosystem Rust toolchain in-leg on macos" do
    steps = workflow.fetch("jobs").fetch("build").fetch("steps")
    pin = steps.find { |step| step["name"].to_s == "Pin the ecosystem Rust toolchain (macos)" }
    expect(pin).not_to be_nil
    expect(pin["if"].to_s).to include("matrix.env.os == 'macos'")
    expect(pin.dig("env", "RUST_VERSION")).to eq("${{ needs.compute.outputs.rust-version }}")
    expect(pin.fetch("run")).to include("ci/prepare-rust-toolchain.sh")
    names = steps.map { |step| step["name"].to_s }
    expect(names.index("Pin the ecosystem Rust toolchain (macos)")).to be < names.index("Build runtime")
  end

  # RECORD-NOT-PIN (the windows reproducibility deviation): the setup-msys2
  # action SHA pins the checksum-verified base installer, but the package
  # resolution rides the rolling repo (MSYS2 serves no snapshot mirror to
  # pin against). The action's `update: true` must stay EVERYWHERE — it
  # owns the runtime self-update termination dance; an in-leg
  # `pacman -Syu` that pulls msys2-runtime kills the shell mid-step
  # (run 44916477809: "all MSYS2 processes including this terminal will be
  # closed"). The shipped-artifact legs (link-unit staging + the ruby
  # build legs) record the resolved package set via pacman -Q into the
  # leg's toolchain identity — that record is the deviation's whole
  # mitigation.
  it "keeps the action-owned runtime self-update on every msys leg and records the pacman manifest" do
    text = File.read(workflow_path)
    jobs = workflow.fetch("jobs")
    %w[link-unit build dogfood].each do |job_name|
      setup = jobs.fetch(job_name).fetch("steps")
                  .select { |step| step.fetch("uses", "").to_s.start_with?("msys2/setup-msys2@") }
      expect(setup).not_to be_empty
      setup.each do |step|
        expect(step.dig("with", "update")).to be(true),
                                              "#{job_name}'s setup-msys2 must own the runtime self-update " \
                                              "(an in-leg sync cannot survive it — run 44916477809)"
      end
    end
    %w[link-unit build].each do |job_name|
      install = jobs.fetch(job_name).fetch("steps")
                    .select { |step| step["name"].to_s == "Install pacman packages" }
      expect(install).not_to be_empty
      install.each do |step|
        expect(step.fetch("run")).to include("pacman -Syu", "pacman -Q")
      end
    end
    expect(text).to include("RECORD-NOT-PIN")
  end

  # The leg's toolchain identity (ci/record-toolchain.sh, folded into the
  # contract sidecar's built_from.toolchain) is composed beside the
  # toolchain it names on EVERY build path — container, POSIX host,
  # windows — so a shipped exe's provenance never depends on the leg
  # shape. The container path must resolve rustc from the in-leg rustup
  # bin dir (the recorder runs before PATH leads with it).
  it "records the toolchain identity on all three build paths" do
    steps = workflow.fetch("jobs").fetch("build").fetch("steps")
    container = steps.find { |step| step["name"].to_s == "Build runtime using ci container" }
    expect(container.fetch("run"))
      .to include('TEBAKO_BUILD_TOOLCHAIN_JSON="$(PATH="/opt/cargo/bin:$PATH" sh /mnt/w/ci/record-toolchain.sh)"')
    host = steps.find { |step| step["name"].to_s == "Build runtime" }
    expect(host.fetch("run")).to include('TEBAKO_BUILD_TOOLCHAIN_JSON="$(sh ci/record-toolchain.sh)"')
    windows = steps.find { |step| step["name"].to_s == "Build runtime on Windows" }
    expect(windows.fetch("run")).to include('TEBAKO_BUILD_TOOLCHAIN_JSON="$(sh ci/record-toolchain.sh)"')
    # The chain source's commit rides every path too (ruby_sha).
    [container, host, windows].each do |step|
      expect(step.fetch("run")).to include("TEBAKO_TC_RUBY_SHA")
    end
  end

  # The link-unit source builds (the pin's miss path) compile the closure
  # the exe links — their rustc must be the FLOWED ecosystem pin too, or
  # a cache-miss leg links a runner-image toolchain the record never
  # named.
  it "pins the dtolnay toolchain to the flowed ecosystem pin on the link-unit source build" do
    steps = workflow.fetch("jobs").fetch("link-unit").fetch("steps")
    dtolnay = steps.select { |step| step.fetch("uses", "").to_s.start_with?("dtolnay/rust-toolchain@") }
    expect(dtolnay).not_to be_empty
    dtolnay.each do |step|
      expect(step.dig("with", "toolchain")).to eq("${{ needs.compute.outputs.rust-version }}")
    end
  end

  # The wasi leg (tamatebako/tebako#1309): the link unit is source-staged
  # for wasm32-wasip1 (the product publishes no wasm link-unit tarball),
  # the build leg passes --platform wasi to build_runtime (the WasiBuilder
  # form), and the pair is boot-smoked under the pinned wasm host before
  # the upload — a wasm module cannot exec on the runner.
  it "stages the wasm link unit for wasm32-wasip1 and builds the wasi pair through --platform wasi" do
    link_steps = workflow.fetch("jobs").fetch("link-unit").fetch("steps")
    rust = link_steps.find { |step| step["name"].to_s == "Pin the ecosystem Rust toolchain (link unit, wasi)" }
    expect(rust).not_to be_nil
    expect(rust.dig("with", "targets")).to eq("wasm32-wasip1")
    expect(rust.dig("with", "toolchain")).to eq("${{ needs.compute.outputs.rust-version }}")
    stage = link_steps.find { |step| step["name"].to_s == "Stage the wasm link unit" }
    expect(stage).not_to be_nil
    expect(stage.fetch("run")).to include("ci/link-unit-wasi.sh")
    expect(stage["if"].to_s).to include("steps.published.outputs.hit != 'true'", "matrix.env.os == 'wasi'")

    host = workflow.fetch("jobs").fetch("build").fetch("steps").find { |step| step["name"] == "Build runtime" }
    expect(host.fetch("run")).to include("--platform wasi")

    smoke = workflow.fetch("jobs").fetch("build").fetch("steps")
                     .find { |step| step["name"].to_s == "Boot-smoke the fresh runtime (wasi, under wasmtime)" }
    expect(smoke).not_to be_nil
    expect(smoke["if"].to_s).to include("matrix.env.os == 'wasi'")
    expect(smoke.fetch("run")).to include("ci/wasm-host.sh", "--tag boot_smoke_wasi")
    expect(smoke.dig("env", "TEBAKO_SMOKE_EXPECT_OPENSSL")).to eq("fail")
  end
end

# The coordinator after spec 13 §2a's de-rendezvous (roadmap 85) and spec
# 36 §6's audit relocation: the legs publish and sign; the per-platform
# AUDIT rides the tail of each (platform × shard) _build-platform run
# (that run owns the matrix truth — never a recomputation); the ONE
# release job only checks the selected platforms green and renders +
# publishes the registry mirror by bot PR, one per shard tag. Locked
# structurally: no artifact download, no sign step, no audit step, no
# shared-name mutation can creep back.
RSpec.describe "publish coordinator workflow" do
  let(:workflow_path) { File.join(REPO_ROOT, ".github", "workflows", "publish.yml") }
  let(:workflow) { YAML.load_file(workflow_path) }
  let(:release) { workflow.fetch("jobs").fetch("release") }
  let(:release_steps) { release.fetch("steps") }
  let(:release_step_names) { release_steps.map { |step| step["name"].to_s } }

  it "checks the run + publishes the registry — and never downloads, uploads, signs, or audits a package byte" do
    expect(release.fetch("name")).to eq("Check the run + publish the registry")
    forbidden = release_steps.select do |step|
      step.fetch("uses", "").to_s.start_with?("actions/download-artifact@") ||
        step["name"].to_s.match?(/\A(Sign|Publish the runtime|Update the release|Audit the release)/)
    end
    expect(forbidden).to be_empty
    # Spec 36 §6: no audit survives in the coordinator — it lives at each
    # platform run's tail, where the matrix truth lives.
    expect(release_steps.map { |step| step.dig("env", "AUDIT_ONLY") }.compact).to be_empty
    expect(release.fetch("timeout-minutes")).to eq(30)
  end

  it "runs the per-(platform × shard) audit read-only at each platform run's tail (spec 36 §6)" do
    platform = YAML.load_file(File.join(REPO_ROOT, ".github", "workflows", "_build-platform.yml"))
    audit = platform.fetch("jobs").fetch("audit")
    expect(audit.fetch("needs")).to contain_exactly("compute", "publish")
    # always(): a red publish leg must not skip the audit — the audit is
    # what NAMES the missing assets.
    expect(audit.fetch("if").to_s).to include("always()", "!cancelled()",
                                              "needs.compute.outputs.run == 'true'",
                                              "inputs.publish || inputs.audit")
    step = audit.fetch("steps").find { |s| s["name"] == "Audit the release against this run's expected matrix" }
    expect(step).not_to be_nil
    expect(step.dig("env", "AUDIT_ONLY")).to eq("true")
    expect(step.dig("env", "TEBAKO_RELEASE_SIGNING_ENABLED")).to eq("${{ vars.TEBAKO_RELEASE_SIGNING_ENABLED }}")
    # The matrix truth is THIS run's own compute outputs — never a
    # recomputation, never a cross-run stale read.
    expect(step.dig("env", "EXPECTED_ENV_MATRIX")).to eq("${{ needs.compute.outputs.env-matrix }}")
    expect(step.dig("env", "EXPECTED_RUBY_MATRIX")).to eq("${{ needs.compute.outputs.ruby-matrix }}")
    expect(step.fetch("run")).to include("bundle exec tebako-release upload")
    expect(step.fetch("run")).not_to include("FINALIZE_ONLY")
  end

  it "renders the registry only on publish runs (never audit-only), per shard tag" do
    render = release_steps.find { |step| step["name"] == "Render the registry entries (per shard tag)" }
    publish = release_steps.find { |step| step["name"] == "Publish the registry via pull request" }
    [render, publish].each do |step|
      expect(step).not_to be_nil
      # always(): a flaked upstream leg must not strand the registry on a
      # publish run (the audit reads what shipped, the registry mirrors it).
      expect(step["if"]).to include("always()", "!cancelled()", "!inputs.audit")
    end
    expect(render.fetch("run")).to include("./tools/registry_update.rb")
    # The renders accumulate across shards into the release's complete
    # mirror (the ONE bot PR's payload).
    expect(render.fetch("run")).to include("REGISTRY_BASE_PATH", "registry-accumulated.yaml")
    # The registry lands by bot PR against origin/main — git arbitrates.
    expect(publish.fetch("run")).to include("git checkout -b", "origin/main",
                                            "gh pr create", "--body-file", "gh pr merge --auto --squash")
    # The green check precedes the registry work.
    expect(release_step_names.index("Check the selected platforms built green"))
      .to be < release_step_names.index("Render the registry entries (per shard tag)")
  end

  # The ABI continuity gate (the 0.17.14/0.17.15 darwin-24 drift window —
  # a patch line silently changed the abi vocabulary the resolver
  # constrains native payloads by). The deliberate-bump treatment is
  # locked structurally: the knob exists, the gate runs between the
  # product-reader validation and the bot PR, and the publish step can
  # never run on a failed gate.
  it "declares the abi_bump dispatch knob (the deliberate-bump vocabulary treatment)" do
    # YAML 1.1: the `on:` key parses as boolean true
    inputs = workflow.fetch(true).fetch("workflow_dispatch").fetch("inputs")
    expect(inputs.dig("abi_bump", "type")).to eq("string")
    expect(inputs.dig("abi_bump", "default")).to eq("")
    expect(inputs.dig("abi_bump", "description")).to include("ABI-vocabulary bump")
  end

  it "gates the darwin abi continuity between the registry validation and the bot PR" do
    validate = release_steps.find { |step| step["name"] == "Validate the accumulated registry with the product reader" }
    gate = release_steps.find { |step| step["name"] == "Gate the darwin abi continuity vs the previous line" }
    publish = release_steps.find { |step| step["name"] == "Publish the registry via pull request" }
    [validate, gate, publish].each { |step| expect(step).not_to be_nil }

    # The gate rides the render's success like the publish step does
    # (always(): a flaked upstream leg strands neither), and wires the
    # deliberate-bump knob from the dispatch input.
    expect(gate.fetch("id")).to eq("abi-gate")
    expect(gate["if"]).to include("always()", "!cancelled()", "!inputs.audit", "steps.render.outcome == 'success'")
    expect(gate.dig("env", "ABI_BUMP")).to eq("${{ inputs.abi_bump }}")
    # The comparison itself: the accumulated render vs origin/main's
    # registry, executed by the owning script — never a shell reinvention.
    run = gate.fetch("run")
    expect(run).to include("git fetch", "origin/main:tpkg-registry.yaml",
                           "ruby tools/registry_abi_gate.rb", "registry-accumulated.yaml",
                           "${ABI_BUMP:-}")

    # The order is the contract: validate → gate → publish.
    order = ["Validate the accumulated registry with the product reader",
             "Gate the darwin abi continuity vs the previous line",
             "Publish the registry via pull request"].map { |name| release_step_names.index(name) }
    expect(order[0]).to be < order[1]
    expect(order[1]).to be < order[2]

    # A failed gate STOPS the mirror — the publish step can never run on
    # an unacknowledged move.
    expect(publish["if"]).to include("steps.abi-gate.outcome == 'success'")
    # The deliberate bump is recorded into the registry PR body when (and
    # only when) the gate acknowledged moves under a carried knob.
    expect(publish.dig("env", "ABI_BUMP")).to eq("${{ inputs.abi_bump }}")
    expect(publish.fetch("run")).to include("abi-gate.out", "bump acknowledged:",
                                            "ABI vocabulary bump (deliberate")
  end

  # #207 (run 36290152760): a JSON literal inside ${SHARDS:-...} closes
  # the bash expansion at the JSON's first `}` — jq exit 5 in BOTH
  # branches. The default rides jq now; the trap must never come back.
  it "keeps the force_rebuild shard default out of the ${SHARDS:-...} brace trap (#207)" do
    prepare = workflow.fetch("jobs").fetch("prepare-release").fetch("steps")
                      .find { |step| step["name"] == "Delete the release object(s), keeping the tag(s)" }
    run = prepare.fetch("run")
    expect(run).to include("${SHARDS:-null}")
    expect(File.read(File.join(REPO_ROOT, ".github", "workflows", "publish.yml")))
      .not_to include('${SHARDS:-[{\"')
  end

  # #218's second defect class (run 36363960486): the registry_only
  # render died on a bare v<version> tag that never existed (the release
  # was sharded), and the publish step's always() then masked it with
  # "no rendered registry to publish". The render step rediscovers the
  # shard tags from the release objects, and the publish step is gated
  # on the render's success so a failed render surfaces its own error.
  it "rediscovers the shard tags under registry_only and never masks a failed render (#218)" do
    render = release_steps.find { |step| step["name"] == "Render the registry entries (per shard tag)" }
    publish = release_steps.find { |step| step["name"] == "Publish the registry via pull request" }
    expect(render.fetch("id")).to eq("render")
    run = render.fetch("run")
    # The rediscovery rides GraphQL with only tagName+isDraft selected —
    # the REST releases endpoint embeds every asset row and 504s at
    # catalog scale (the v0.17.1 registry_only repairs).
    expect(run).to include("gh api graphql", "tagName", "isDraft", 'startswith($v + "-")')
    # The rediscovery must defensively exclude a bare v<ver> aggregate-index
    # release object left behind by an older producer (retired, tebako#1322):
    # that object carries no .manifest.json shards and would fail the
    # per-shard renderer if fed to it.
    expect(run.scan("select(startswith($v + \"-\"))")).not_to be_empty
    expect(run).to include("$suffixed", "then $suffixed else")
    expect(run).not_to include("/releases?per_page=100")
    expect(publish.fetch("if")).to include("steps.render.outcome == 'success'")
  end

  # tebako#1322: manifest.json + SHA256SUMS.txt are never release assets.
  # The retracted channel-4 aggregate-index step (tebako#1265 / trr#468)
  # is deleted from the workflow and its two file names must not reappear
  # in any release-writing step. A sharded publish's enumeration belongs
  # to the registry; the shard tags remain the byte and card store.
  it "never publishes an aggregate index (manifest.json + SHA256SUMS.txt) (tebako#1322)" do
    expect(release_steps.map { |s| s["name"].to_s }.grep(/version-level aggregate|aggregate index/i)).to be_empty
    release_steps.each do |step|
      code = step["run"].to_s.lines.reject { |l| l.strip.start_with?("#") }.join
      expect(code).not_to include("SHA256SUMS.txt"), "#{step['name']} still writes SHA256SUMS.txt"
      expect(code).not_to match(/gh release create[^\n]*manifest\.json/),
                              "#{step['name']} still publishes a manifest.json release object"
    end
  end

  # trr#241's remaining acceptance: the render is asserted against the
  # PRODUCT's reader before any bot PR opens — the grammar's owner is the
  # product's resolve model, so the pinned product CLI (contract.yml's
  # link_unit_release) runs `registry validate` over the accumulated file.
  # A pinned CLI that predates the verb fails the run by name (never a
  # silent skip).
  it "validates the accumulated registry with the pinned product reader between render and publish (trr#241)" do
    render = release_steps.find { |step| step["name"] == "Render the registry entries (per shard tag)" }
    gate = release_steps.find { |step| step["name"] == "Validate the accumulated registry with the product reader" }
    publish = release_steps.find { |step| step["name"] == "Publish the registry via pull request" }
    expect(gate).not_to be_nil
    expect(release_step_names.index(render.fetch("name")))
      .to be < release_step_names.index(gate.fetch("name"))
    expect(release_step_names.index(gate.fetch("name")))
      .to be < release_step_names.index(publish.fetch("name"))
    expect(gate.fetch("if")).to include("always()", "!cancelled()", "!inputs.audit",
                                        "steps.render.outcome == 'success'")
    run = gate.fetch("run")
    expect(run).to include("registry-accumulated.yaml", "registry_reader_release",
                           "gh release download", "--repo tamatebako/tebako",
                           'registry validate "$acc"')
    # The predating-CLI probe discriminates on the "unknown command" TEXT
    # (both eras exit non-zero on a bare `registry validate`).
    expect(run).to include('grep -q "unknown command"', "predates the registry validate verb")
  end

  # tebako#711 asks 1+3 (this PR's feedstock-publisher half): the render's
  # owner script emits every platform row's own release.ref — the shard
  # tag its bytes come from, which the version-level ref cannot name on a
  # sharded catalog — and verifies every rendered pin against the tag's
  # <name>.sha256 sidecars BEFORE the merge, so a desynced release fails
  # the render step (and the gated publish) instead of landing a registry
  # that pins bytes its tag does not serve.
  it "renders per-row release refs and verifies every pin against the served sidecars (tebako#711)" do
    src = File.read(File.join(REPO_ROOT, "tools", "registry_update.rb"))
    # Single quotes are the point: the lock is on the script's literal text.
    expect(src).to include('"release" => { "ref" => "tfs:github:#{RUNTIME_REPO}:#{@tag}" }') # rubocop:disable Lint/InterpolationCheck
    expect(src).to include("def verify_render", "def verify_pin")
    # Verification runs between render and merge — never after, never absent.
    expect(src).to match(/verify_render\(assets, rendered\)\s+merged = merge\(current_registry, rendered\)/)
  end

  # #218 + #275 (run 37397000495): the per-shard-tag PR fan-out died on
  # the first shard whose bot PR already existed — gh pr view is
  # state-blind and a swallowed transport error reads as "no PR" — and
  # the surviving same-base PRs conflicted once the first merged. ONE
  # accumulated PR per run, a state-filtered reuse probe whose failure
  # is a named error, a tolerated duplicate create, and idempotent
  # arming make the publisher rerun-safe; an unchanged render is a
  # no-op against both main and the bot branch (convergence).
  it "lands ONE accumulated registry PR per run, rerun-safe (#218, #275)" do
    publish = release_steps.find { |step| step["name"] == "Publish the registry via pull request" }
    run = publish.fetch("run")
    expect(run).to include('branch="publish/v${version}-registry"')
    expect(run).to include("registry-accumulated.yaml")
    # State-filtered reuse probe — never gh pr view (resolves MERGED PRs
    # too) and never a guess on a probe failure.
    expect(run).to include('gh pr list --head "$branch" --state open')
    expect(run).not_to include('gh pr view "$branch" >/dev/null')
    # The probe→create race's "already exists" is success, and arming an
    # already-armed (or already-merged) PR is the converged state.
    expect(run).to include("already exists", "autoMergeRequest")
  end

  # The plan job's own script, executed against the repo's real matrix
  # vocabulary: a release object caps at 1000 assets and the
  # dual-signature era (.asc + .pqc.asc) triples every served name, so a
  # multi-line publish MUST shard per (line x platform) — v0.17.25 hit
  # exactly 1000 assets mid-fleet and its windows/macos sign legs failed
  # closed on file_count. Locked behaviourally so the shard derivation
  # can never regress into a single 1263-asset object.
  describe "publish topology plan" do
    let(:plan_run) do
      workflow.fetch("jobs").fetch("plan").fetch("steps")
              .find { |step| step["id"] == "plan" }.fetch("run")
    end

    def run_plan(ruby_filter:, release_tag: "")
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, ".github"))
        FileUtils.cp(File.join(REPO_ROOT, ".github", "matrix.json"), File.join(dir, ".github", "matrix.json"))
        FileUtils.cp(File.join(REPO_ROOT, "VERSION"), File.join(dir, "VERSION"))
        out = File.join(dir, "gh-output")
        File.write(out, "")
        env = { "RUBY_FILTER" => ruby_filter, "RELEASE_TAG" => release_tag, "GITHUB_OUTPUT" => out }
        _stdout, stderr, status = Open3.capture3(env, "bash", "-c", plan_run, chdir: dir)
        expect(status.success?).to be(true), "plan script failed: #{stderr}"
        File.readlines(out, chomp: true).filter_map do |line|
          key, value = line.split("=", 2)
          [key, JSON.parse(value)] if value&.start_with?("[")
        end.to_h
      end
    end

    it "shards a multi-line selection (full) per line x platform under the 1000-asset cap" do
      version = File.read(File.join(REPO_ROOT, "VERSION")).strip
      full = JSON.parse(File.read(File.join(REPO_ROOT, ".github", "matrix.json")))
                 .fetch("ruby").fetch("full")
      lines = full.map { |v| v.split(".").first(2).join(".") }.uniq
      out = run_plan(ruby_filter: "full")
      shards = out.fetch("shards")
      expect(shards.size).to eq(lines.size * 5)
      tags = shards.map { |s| s["release_tag"] }
      expect(tags).to include("v#{version}-ruby#{lines.last}-linux-gnu")
      expect(shards.map { |s| s["platform"] }.uniq).to match_array(%w[windows linux-gnu linux-musl macos wasi])
      %w[windows linux-gnu linux-musl macos wasi].each do |platform|
        key = "shards_#{platform.tr("-", "_")}"
        expect(out.fetch(key).map { |s| s["platform"] }.uniq).to eq([platform])
        expect(out.fetch(key).size).to eq(lines.size)
      end
    end

    it "keeps a single-line selection on one v<VERSION> shard, and honors an explicit release_tag override" do
      version = File.read(File.join(REPO_ROOT, "VERSION")).strip
      single = run_plan(ruby_filter: "4.0.10")
      expect(single.fetch("shards")).to eq([{ "ruby_filter" => "4.0.10", "release_tag" => "" }])
      expect(single.fetch("shards_windows")).to eq(single.fetch("shards"))

      override = run_plan(ruby_filter: "full", release_tag: "v#{version}-custom")
      expect(override.fetch("shards")).to eq([{ "ruby_filter" => "full", "release_tag" => "v#{version}-custom" }])
    end

    it "still shards the catalog vocabulary per line x platform" do
      catalog = JSON.parse(File.read(File.join(REPO_ROOT, ".github", "matrix.json")))
                    .fetch("ruby").fetch("catalog")
      lines = catalog.map { |v| v.split(".").first(2).join(".") }.uniq
      shards = run_plan(ruby_filter: "catalog").fetch("shards")
      expect(shards.size).to eq(lines.size * 5)
    end
  end

  it "threads one planned shard to every platform caller" do
    %w[windows linux-gnu linux-musl macos wasi].each do |platform|
      job = workflow.fetch("jobs").fetch(platform)
      expect(job.dig("strategy", "matrix", "shard").to_s).to include("needs.plan.outputs.shards")
      expect(job.fetch("with").fetch("ruby_filter")).to eq("${{ matrix.shard.ruby_filter }}")
      expect(job.fetch("with").fetch("release_tag")).to eq("${{ matrix.shard.release_tag }}")
      expect(job.fetch("needs")).to include("plan")
    end
  end

  it "threads publish (never force_rebuild) from the coordinator into every platform caller" do
    %w[windows linux-gnu linux-musl macos wasi].each do |platform|
      job = workflow.fetch("jobs").fetch(platform)
      with = job.fetch("with")
      expect(with["publish"])
        .to(eq("${{ github.event_name == 'repository_dispatch' || inputs.publish }}"),
            "#{platform} must thread publish")
      # #189: force_rebuild is consumed by the coordinator's own
      # prepare-release job (the release-object recreate) — it never
      # reaches the platform workflows.
      expect(with).not_to have_key("force_rebuild"),
                          "#{platform} must not thread force_rebuild (#189: it is the coordinator's)"
      # #189: every platform fan-out waits on prepare-release, and a
      # SKIPPED prepare-release (the ordinary non-forced publish) must
      # not skip the platform.
      expect(job.fetch("needs")).to include("prepare-release")
      expect(job.fetch("if").to_s).to start_with("${{ always() && !cancelled() && ")
    end
  end

  it "recreates the release object only on a forced republication (#189)" do
    prepare = workflow.fetch("jobs").fetch("prepare-release")
    expect(prepare.fetch("if")).to include("inputs.force_rebuild", "inputs.publish",
                                           "!inputs.registry_only", "!inputs.audit")
    run = prepare.fetch("steps").map { |step| step["run"].to_s }.join("\n")
    expect(run).to include("gh release delete", "--cleanup-tag=false")
  end
end
