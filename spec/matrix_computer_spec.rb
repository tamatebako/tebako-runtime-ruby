# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "tempfile"

$LOAD_PATH.unshift(File.expand_path("../scripts", __dir__))
require "compute_matrix"

# The fetcher seam (one per pinned release — the pin owns its published
# asset index); a spec moves a version's tarball by overriding its pin's sums.
class FakeFetcher
  def initialize(sums)
    @sums = sums
  end

  def tarball_sha256(version)
    "sha-#{version}"
  end

  attr_reader :sums
  alias sha256sums sums
end

# The git-diff seam: changed_files serves the staged file list, file_at
# the staged per-(ref, path) contents.
class FakeDiffer
  attr_accessor :files, :contents

  def initialize
    @files = []
    @contents = {}
  end

  def changed_files(_before, _after)
    @files
  end

  def file_at(ref, path)
    @contents.fetch([ref, path], "")
  end
end

RSpec.describe MatrixComputer do
  let(:out_file) { Tempfile.new("github-output") }
  let(:matrix_json) do
    {
      "ruby" => { "tidy" => %w[3.3.12 4.0.6], "full" => %w[3.1.6 3.3.12 4.0.6],
                  "catalog" => %w[3.1.6 3.2.11 3.3.12 4.0.6] },
      "env" => [
        { "host" => "ubuntu-22.04", "container" => "ubuntu-20.04", "os" => "linux-gnu", "arch" => "x86_64" },
        { "host" => "ubuntu-22.04-arm", "container" => "ubuntu-20.04", "os" => "linux-gnu", "arch" => "arm64" },
        { "host" => "ubuntu-22.04", "container" => "alpine", "os" => "linux-musl", "arch" => "x86_64" },
        { "host" => "ubuntu-22.04-arm", "container" => "alpine", "os" => "linux-musl", "arch" => "arm64" },
        { "host" => "macos-14", "container" => nil, "os" => "macos", "arch" => "arm64" },
        { "host" => "macos-15-intel", "container" => nil, "os" => "macos", "arch" => "x86_64" },
        { "host" => "windows-2022", "container" => nil, "os" => "windows", "arch" => "x86_64" },
        { "host" => "windows-11-arm", "container" => nil, "os" => "windows", "arch" => "arm64" }
      ]
    }
  end
  # One release's asset set per fixture version: the base tarball (the
  # linux-gnu scenario — also what macos consumes), the musl tarball, and
  # the two msys passes. The per-scenario sums let the planner see WHICH
  # platform's bytes a pin bump moved.
  def sums_for(versions = %w[3.1.6 3.2.11 3.3.12 4.0.6])
    versions.each_with_object({}) do |v, acc|
      acc["tfs-ruby-#{v}-src.tar.gz"] = "gnu-#{v}"
      acc["tfs-ruby-#{v}-src-linux-musl.tar.gz"] = "musl-#{v}"
      acc["tfs-ruby-#{v}-src-msys-pass1.tar.gz"] = "msys1-#{v}"
      acc["tfs-ruby-#{v}-src-msys-pass2.tar.gz"] = "msys2-#{v}"
    end
  end

  let(:default_sums) { sums_for }
  let(:sums_by_pin) { Hash.new(default_sums) }
  # One fake fetcher per pinned release (the pin owns its published asset
  # index); a spec moves a version's tarball by overriding its pin's sums.
  let(:fetcher_factory) do
    sums = sums_by_pin
    ->(release) { FakeFetcher.new(sums[release]) }
  end
  # The pinned link-unit release's asset names (the windows/arm64
  # artifact gate's read). Empty by default — today's product releases
  # ship x86_64-windows-gnu only; a spec admits the arm64 leg by adding
  # its asset.
  let(:unit_assets) { [] }
  let(:link_unit_assets) do
    assets = unit_assets
    ->(_repo, _release) { assets }
  end
  let(:differ) { FakeDiffer.new }

  around do |example|
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "matrix.json"), JSON.generate(matrix_json))
      FileUtils.cp(File.expand_path("../.github/build-graph.yaml", __dir__), File.join(dir, "build-graph.yaml"))
      File.write(File.join(dir, "contract.yml"), "contract_version: 2\nlink_unit_release: v9.9.9\n")
      ENV["GITHUB_OUTPUT"] = out_file.path
      ENV["MATRIX_JSON_PATH"] = File.join(dir, "matrix.json")
      ENV["BUILD_GRAPH_PATH"] = File.join(dir, "build-graph.yaml")
      ENV["CONTRACT_YML_PATH"] = File.join(dir, "contract.yml")
      example.run
    end
  ensure
    %w[GITHUB_EVENT_NAME GITHUB_EVENT_PATH MATRIX_RUBY_FILTER MATRIX_ARCH_FILTER GITHUB_OUTPUT MATRIX_JSON_PATH
       BUILD_GRAPH_PATH CONTRACT_YML_PATH PUBLISH TEBAKO_SERVE_WINDOWS_ARM64 TEBAKO_ENABLE_WASI_LEG
       GITHUB_TOKEN].each do |k|
      ENV.delete(k)
    end
    out_file.unlink
  end

  def run_computer(platform, event:, files: [], payload: {})
    out_file.truncate(0) # one computation's output per call
    out_file.rewind
    ENV["GITHUB_EVENT_NAME"] = event
    with_event_payload(payload) do
      differ.files = files
      MatrixComputer.new(["--platform", platform], fetcher_factory: fetcher_factory, differ: differ,
                                                   link_unit_assets: link_unit_assets).run
    end
    File.read(out_file.path)
  end

  def with_event_payload(payload)
    payload_file = Tempfile.new("event")
    payload_file.write(JSON.generate(payload))
    payload_file.flush
    ENV["GITHUB_EVENT_PATH"] = payload_file.path
    yield
  ensure
    payload_file&.unlink
  end

  def legs(output)
    output[/^run=(.+)$/, 1]
  end

  def rubies(output)
    JSON.parse(output[/^ruby-matrix=(.+)$/, 1]).map { |r| r["version"] }
  end

  it "computes nothing for a docs-only diff" do
    out = run_computer("windows", event: "push", files: ["docs/notes.md", "README.md"],
                                  payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("false")
  end

  # The publish-hardening class: release tooling is consumed at release
  # time against already-built artifacts — a diff touching only these
  # paths must not spend a single compile leg, on any platform.
  it "computes nothing for a publish-only diff on every platform" do
    %w[windows linux-gnu linux-musl macos].each do |platform|
      out = run_computer(platform, event: "pull_request", files: ["scripts/release_adapter.rb"],
                                   payload: { "pull_request" => { "base" => { "sha" => "a" },
                                                                  "head" => { "sha" => "b" } } })
      expect(legs(out)).to eq("false"), "#{platform} must not run on a publish-only change"
    end
  end

  it "computes nothing for a publish-workflow-only diff" do
    out = run_computer("linux-gnu", event: "push", files: [".github/workflows/publish.yml"],
                                    payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("false")
  end

  # Metadata-only class: VERSION moves artifact names, release_tooling.yml
  # moves the release-tooling gem pin — neither changes a build output, so
  # neither may spend a compile leg on any platform.
  it "computes nothing for a metadata-only diff (VERSION, release_tooling.yml) on every platform" do
    %w[windows linux-gnu linux-musl macos].each do |platform|
      %w[VERSION release_tooling.yml].each do |path|
        out = run_computer(platform, event: "push", files: [path],
                                     payload: { "before" => "a", "after" => "b" })
        expect(legs(out)).to eq("false"), "#{platform} must not run on metadata-only #{path}"
      end
    end
  end

  it "still builds when a metadata-only path rides with a build input" do
    out = run_computer("linux-gnu", event: "push",
                                    files: ["VERSION", "build/cmake/flags.cmake"],
                                    payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(%w[3.3.12 4.0.6])
  end

  it "computes nothing for a mixed docs + publish-only diff" do
    out = run_computer("macos", event: "push",
                                files: ["docs/release-runbook.md", "scripts/release_adapter.rb"],
                                payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("false")
  end

  it "still builds when a publish-only path rides with a build input" do
    out = run_computer("linux-gnu", event: "push",
                                    files: ["scripts/release_adapter.rb", "build/cmake/flags.cmake"],
                                    payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(%w[3.3.12 4.0.6]) # the tidy set, driven by the shared hit
  end

  it "still validates when a publish-only path rides with a spec" do
    out = run_computer("linux-musl", event: "push",
                                     files: ["scripts/release_adapter.rb", "spec/registry_update_spec.rb"],
                                     payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(%w[3.3.12 4.0.6]) # the tidy validation legs
  end

  it "runs every platform's tidy legs on a shared change" do
    %w[windows linux-gnu linux-musl macos].each do |platform|
      out = run_computer(platform, event: "push", files: ["build/lib/tebako_runtime_builder/builder.rb"],
                                   payload: { "before" => "a", "after" => "b" })
      expect(legs(out)).to eq("true"), "#{platform} should run on a shared change"
      expect(rubies(out)).to eq(%w[3.3.12 4.0.6]) # the tidy set
    end
  end

  it "runs only windows on a windows-only change" do
    windows = run_computer("windows", event: "push", files: ["ci/link-unit.sh"],
                                      payload: { "before" => "a", "after" => "b" })
    expect(legs(windows)).to eq("true")

    linux = run_computer("linux-gnu", event: "push", files: ["ci/link-unit.sh"],
                                      payload: { "before" => "a", "after" => "b" })
    expect(legs(linux)).to eq("false")
  end

  it "emits only the changed versions when matrix.json's ruby lists moved" do
    old_matrix = matrix_json
    old_matrix["ruby"]["full"] = %w[3.1.6 3.3.12] # 4.0.6 added in the new matrix
    differ.contents[["a", ".github/matrix.json"]] = JSON.generate(old_matrix)
    out = run_computer("linux-gnu", event: "push", files: [".github/matrix.json"],
                                    payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(["4.0.6"])
  end

  it "repository_dispatch with no tarball movement runs nothing" do
    differ.contents[["oldsha", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.13"'
    differ.contents[["HEAD", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    out = run_computer("macos", event: "repository_dispatch",
                                payload: { "client_payload" => { "base_sha" => "oldsha" } })
    # Both pins resolve to the same sums → no changed versions
    expect(legs(out)).to eq("false")
  end

  it "repository_dispatch builds only the versions whose tarballs moved" do
    differ.contents[["oldsha", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.13"'
    differ.contents[["HEAD", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    sums_by_pin["v0.2.14"] = default_sums.merge("tfs-ruby-4.0.6-src.tar.gz" => "bbb406")
    out = run_computer("linux-gnu", event: "repository_dispatch",
                                    payload: { "client_payload" => { "base_sha" => "oldsha" } })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(["4.0.6"])
  end

  # The pin lands by merge: the push that moves DEFAULT_RELEASE rebuilds
  # the moved versions on exactly the platforms whose scenario moved —
  # no repository_dispatch sender required.
  it "a push that moves the source pin builds the moved versions on the platforms the moved scenario feeds" do
    differ.contents[["a", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.13"'
    differ.contents[["b", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    # The base (linux-gnu scenario) tarball moved: linux-gnu and macos
    # consume it; windows and linux-musl do not run.
    sums_by_pin["v0.2.14"] = default_sums.merge("tfs-ruby-4.0.6-src.tar.gz" => "bbb406")
    %w[linux-gnu macos].each do |platform|
      out = run_computer(platform, event: "push", files: [MatrixComputer::PIN_FILE],
                                   payload: { "before" => "a", "after" => "b" })
      expect(rubies(out)).to eq(["4.0.6"]), "#{platform} should build the moved version"
    end
    %w[windows linux-musl].each do |platform|
      out = run_computer(platform, event: "push", files: [MatrixComputer::PIN_FILE],
                                   payload: { "before" => "a", "after" => "b" })
      expect(legs(out)).to eq("false"), "#{platform} must not run: the base tarball is not its scenario"
    end
  end

  it "an msys-only source re-roll runs windows legs only" do
    differ.contents[["a", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.13"'
    differ.contents[["b", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    sums_by_pin["v0.2.14"] = default_sums.merge("tfs-ruby-3.3.12-src-msys-pass1.tar.gz" => "www312",
                                                "tfs-ruby-3.3.12-src-msys-pass2.tar.gz" => "www312")
    windows = run_computer("windows", event: "push", files: [MatrixComputer::PIN_FILE],
                                      payload: { "before" => "a", "after" => "b" })
    expect(rubies(windows)).to eq(["3.3.12"])
    %w[linux-gnu linux-musl macos].each do |platform|
      out = run_computer(platform, event: "push", files: [MatrixComputer::PIN_FILE],
                                   payload: { "before" => "a", "after" => "b" })
      expect(legs(out)).to eq("false"), "#{platform} must not run on an msys-only re-roll"
    end
  end

  it "a musl-only source re-roll runs linux-musl legs only" do
    differ.contents[["a", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.13"'
    differ.contents[["b", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    sums_by_pin["v0.2.14"] = default_sums.merge("tfs-ruby-4.0.6-src-linux-musl.tar.gz" => "mmm406")
    musl = run_computer("linux-musl", event: "push", files: [MatrixComputer::PIN_FILE],
                                      payload: { "before" => "a", "after" => "b" })
    expect(rubies(musl)).to eq(["4.0.6"])
    %w[windows linux-gnu macos].each do |platform|
      out = run_computer(platform, event: "push", files: [MatrixComputer::PIN_FILE],
                                   payload: { "before" => "a", "after" => "b" })
      expect(legs(out)).to eq("false"), "#{platform} must not run on a musl-only re-roll"
    end
  end

  it "recognizes a prerelease version's source asset in the pin's SHA256SUMS diff" do
    differ.contents[["a", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.13"'
    differ.contents[["b", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    bump = default_sums.merge("tfs-ruby-4.1.0-preview2-src.tar.gz" => "preview410")
    sums_by_pin["v0.2.14"] = bump
    # The working tree (the `nil` release the planner reads SHAs from)
    # sits at the new pin, as it does on the branch moving the pin.
    sums_by_pin[nil] = bump
    out = run_computer("macos", event: "push", files: [MatrixComputer::PIN_FILE],
                                payload: { "before" => "a", "after" => "b" })
    expect(rubies(out)).to eq(["4.1.0-preview2"])
  end

  # A fetcher edit that leaves the pin alone is ordinary shared tooling:
  # validate on the tidy set, never "all versions".
  it "a push editing the fetcher without moving the pin validates on the tidy set" do
    differ.contents[["a", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14" # comment'
    differ.contents[["b", MatrixComputer::PIN_FILE]] = 'DEFAULT_RELEASE = "v0.2.14"'
    out = run_computer("windows", event: "push", files: [MatrixComputer::PIN_FILE],
                                  payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(%w[3.3.12 4.0.6])
  end

  it "dispatch with a single version runs exactly that version" do
    ENV["MATRIX_RUBY_FILTER"] = "4.0.6"
    out = run_computer("windows", event: "workflow_dispatch", payload: {})
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(["4.0.6"])
  end

  it "dispatch with the catalog set runs the catalog" do
    ENV["MATRIX_RUBY_FILTER"] = "catalog"
    out = run_computer("linux-gnu", event: "workflow_dispatch", payload: {})
    expect(rubies(out)).to eq(%w[3.1.6 3.2.11 3.3.12 4.0.6])
  end

  # Per-platform availability (matrix.json `defer`): a deferred version is
  # never scheduled for the platform — absent from the matrix, not failed.
  context "with a platform deferral" do
    let(:matrix_json) do
      {
        "ruby" => { "tidy" => %w[3.3.12 4.0.6], "full" => %w[3.1.6 3.2.11 3.3.12 4.0.6],
                    "catalog" => %w[3.1.6 3.2.11 3.3.12 4.0.6] },
        "env" => [
          { "host" => "ubuntu-22.04", "container" => "ubuntu-20.04", "os" => "linux-gnu", "arch" => "x86_64" },
          { "host" => "windows-2022", "container" => nil, "os" => "windows", "arch" => "x86_64" }
        ],
        "defer" => { "windows" => ["3.3", "4.0"] }
      }
    end

    it "drops the deferred minor lines from the platform's dispatch catalog" do
      ENV["MATRIX_RUBY_FILTER"] = "catalog"
      out = run_computer("windows", event: "workflow_dispatch", payload: {})
      expect(rubies(out)).to eq(%w[3.1.6 3.2.11])
    end

    it "leaves other platforms' catalogs untouched" do
      ENV["MATRIX_RUBY_FILTER"] = "catalog"
      out = run_computer("linux-gnu", event: "workflow_dispatch", payload: {})
      expect(rubies(out)).to eq(%w[3.1.6 3.2.11 3.3.12 4.0.6])
    end

    it "validates the deferred platform on the lines it actually ships (never empty)" do
      # The tidy set (3.3.12, 4.0.6) is fully deferred on windows, so the
      # available line tips substitute: a validation run must never
      # conclude green having built nothing (the #72 no-op class).
      out = run_computer("windows", event: "schedule", payload: {})
      expect(rubies(out)).to eq(%w[3.1.6 3.2.11])
      expect(legs(out)).to eq("true")
    end

    context "and every line defers" do
      let(:matrix_json) do
        super().tap { |m| m["defer"]["windows"] = %w[3.1 3.2 3.3 3.4 4.0] }
      end

      it "still concludes empty (a platform shipping nothing validates nothing)" do
        out = run_computer("windows", event: "schedule", payload: {})
        expect(rubies(out)).to be_empty
        expect(legs(out)).to eq("false")
      end
    end
  end

  it "a spec-only change validates on the tidy set" do
    out = run_computer("linux-musl", event: "push", files: ["spec/platform_spec.rb"],
                                     payload: { "before" => "a", "after" => "b" })
    expect(legs(out)).to eq("true")
    expect(rubies(out)).to eq(%w[3.3.12 4.0.6])
  end

  it "env entries carry the model-owned host_id" do
    ENV["MATRIX_RUBY_FILTER"] = "tidy"
    out = run_computer("windows", event: "workflow_dispatch", payload: {})
    env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
    expect(env.first["host_id"]).to eq("windows-ucrt64")
  end

  # The link-unit matrix feeds the ruby-free link-unit job: one leg per
  # platform-arch — the native closure depends on the triplet only.
  it "emits the link-unit matrix alongside the build matrices" do
    ENV["MATRIX_RUBY_FILTER"] = "tidy"
    out = run_computer("macos", event: "workflow_dispatch", payload: {})
    link_unit = JSON.parse(out[/^link-unit-matrix=(.+)$/, 1])
    expect(link_unit.map { |e| [e["os"], e["arch"]] })
      .to contain_exactly(%w[macos x86_64], %w[macos arm64])
  end

  # A second host for the same (os, arch) must NOT stage the unit twice
  # (two same-named artifact uploads would collide in the run) — the
  # link-unit matrix dedupes by env key while the build env-matrix keeps
  # every host.
  context "with two hosts for the same platform-arch" do
    let(:matrix_json) do
      data = super()
      data["env"] << { "host" => "ubuntu-24.04", "container" => "ubuntu-20.04",
                       "os" => "linux-gnu", "arch" => "x86_64" }
      data
    end

    it "dedupes the link-unit matrix by env key only" do
      ENV["MATRIX_RUBY_FILTER"] = "tidy"
      out = run_computer("linux-gnu", event: "workflow_dispatch", payload: {})
      env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
      link_unit = JSON.parse(out[/^link-unit-matrix=(.+)$/, 1])
      expect(env.size).to eq(3)
      expect(link_unit.map { |e| [e["os"], e["arch"]] })
        .to eq([%w[linux-gnu x86_64], %w[linux-gnu arm64]])
    end
  end

  # The windows/arm64 leg (windows-11-arm + msys2 clangarm64) is wired
  # but double-gated: the artifact gate (every run — the pinned
  # link-unit release must carry the arm64 windows unit) and the publish
  # gate (publish runs — the owner's TEBAKO_SERVE_WINDOWS_ARM64
  # variable). Locked here so a planner edit can never silently schedule
  # the leg or half-serve a release with it.
  # The wasi platform (the portable wasm32-wasip1 pair, tebako#1309) is
  # wired but gated: the pinned source release must carry the
  # wasm32-wasip1 tarball (cleanup-side: the source factory's wasm
  # scenario) and the wasm pair build leg must be armed
  # (TEBAKO_ENABLE_WASI_LEG). Locked here so a planner edit can never
  # silently schedule a wasm leg.
  context "with the wasi platform" do
    let(:matrix_json) do
      super().merge("env" => super()["env"] +
                              [{ "host" => "ubuntu-24.04", "container" => nil, "os" => "wasi", "arch" => "wasm32" }])
    end

    def wasi_dispatch
      run_computer("wasi", event: "workflow_dispatch", payload: {})
    end

    def wasm_sums(versions: %w[4.0.6])
      sums = sums_for
      versions.each { |v| sums["tfs-ruby-#{v}-src-wasm32-wasip1.tar.gz"] = "wasm-#{v}" }
      sums
    end

    it "drops the wasi row loudly while the pinned source release carries no wasm tarball" do
      out = nil
      note = %r{WARN: note: wasi skipped — the pinned tamatebako/ruby release publishes no}
      expect { out = wasi_dispatch }.to output(note).to_stdout
      expect(legs(out)).to eq("false")
      expect(JSON.parse(out[/^env-matrix=(.+)$/, 1])).to be_empty
    end

    it "drops the wasi row loudly naming the unwired leg once the source tarball exists but the leg is unarmed" do
      sums_by_pin[nil] = wasm_sums
      out = nil
      expect do
        out = wasi_dispatch
      end.to output(/WARN: note: wasi skipped — the wasm pair build leg is not wired yet/).to_stdout
      expect(legs(out)).to eq("false")
    end

    it "emits only the versions whose wasm tarball the pin carries once the leg is armed" do
      sums_by_pin[nil] = wasm_sums(versions: %w[4.0.6])
      ENV["TEBAKO_ENABLE_WASI_LEG"] = "true"
      out = nil
      expect { out = wasi_dispatch }.not_to output(/wasi skipped/).to_stdout
      expect(legs(out)).to eq("true")
      rubies = JSON.parse(out[/^ruby-matrix=(.+)$/, 1])
      expect(rubies.map { |r| [r["version"], r["src_sha256"]] }).to eq([["4.0.6", "wasm-4.0.6"]])
      env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
      expect(env.map { |e| [e["os"], e["arch"], e["host_id"], e["sign_tool_host_id"]] })
        .to eq([%w[wasi wasm32 wasi-wasm32 linux-gnu-x86_64]])
    end
  end

  context "with the windows/arm64 leg" do
    let(:arm64_unit) { "link-unit-9.9.9-aarch64-windows-gnu.tar.gz" }

    def windows_dispatch
      run_computer("windows", event: "workflow_dispatch", payload: {})
    end

    it "drops the arm64 row loudly while the pinned release ships no arm64 unit" do
      out = nil
      note = %r{WARN: note: windows/arm64 skipped — tamatebako/tebako v9\.9\.9 ships no #{arm64_unit}\b}
      expect { out = windows_dispatch }.to output(note).to_stdout
      expect(legs(out)).to eq("true") # the x86_64 row is unaffected
      env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
      expect(env.map { |e| e["arch"] }).to eq(["x86_64"])
      link_unit = JSON.parse(out[/^link-unit-matrix=(.+)$/, 1])
      expect(link_unit.map { |e| e["arch"] }).to eq(["x86_64"])
    end

    it "emits the arm64 row on a build run once the unit is published (no factory change needed)" do
      unit_assets << arm64_unit
      out = nil
      expect { out = windows_dispatch }.not_to output(%r{windows/arm64 skipped}).to_stdout
      expect(legs(out)).to eq("true")
      env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
      expect(env.map { |e| [e["os"], e["arch"], e["host_id"]] })
        .to contain_exactly(%w[windows x86_64 windows-ucrt64], %w[windows arm64 windows-ucrt-arm64])
      link_unit = JSON.parse(out[/^link-unit-matrix=(.+)$/, 1])
      expect(link_unit.map { |e| e["arch"] }).to contain_exactly("x86_64", "arm64")
    end

    it "keeps the gate off the POSIX and x86_64 rows entirely (no release-API read without an arm64 row)" do
      assets = ->(_repo, _release) { raise "the artifact gate must not read a release without an arm64 row" }
      computer = MatrixComputer.new(["--platform", "linux-gnu"], fetcher_factory: fetcher_factory,
                                                                 differ: differ, link_unit_assets: assets)
      out_file.truncate(0)
      out_file.rewind
      ENV["GITHUB_EVENT_NAME"] = "workflow_dispatch"
      with_event_payload({}) { computer.run }
      out = File.read(out_file.path)
      expect(legs(out)).to eq("true")
      expect(JSON.parse(out[/^link-unit-matrix=(.+)$/, 1]).size).to eq(2)
    end

    context "on a publish run (PUBLISH=true)" do
      before { ENV["PUBLISH"] = "true" }

      it "excludes the arm64 row while the serving variable is unarmed, even with the unit published" do
        unit_assets << arm64_unit
        out = nil
        expect { out = windows_dispatch }
          .to output(%r{WARN: note: windows/arm64 skipped — the publish gate is OFF}).to_stdout
        env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
        expect(env.map { |e| e["arch"] }).to eq(["x86_64"])
      end

      it "serves the arm64 row only with TEBAKO_SERVE_WINDOWS_ARM64=true" do
        unit_assets << arm64_unit
        ENV["TEBAKO_SERVE_WINDOWS_ARM64"] = "true"
        out = nil
        expect { out = windows_dispatch }.not_to output(%r{windows/arm64 skipped}).to_stdout
        env = JSON.parse(out[/^env-matrix=(.+)$/, 1])
        expect(env.map { |e| e["arch"] }).to contain_exactly("x86_64", "arm64")
      end
    end

    it "computes no legs for an arm64-only dispatch while gated" do
      ENV["MATRIX_ARCH_FILTER"] = "arm64"
      out = nil
      expect { out = windows_dispatch }
        .to output(%r{note: windows/arm64 skipped}).to_stdout
      expect(legs(out)).to eq("false")
      expect(JSON.parse(out[/^env-matrix=(.+)$/, 1])).to be_empty
    end

    it "fails named (112) asking the link-unit pid outside the vocabulary" do
      expect { TebakoRuntimeBuilder::Platform.link_unit_pid_for("sunos", "sparc") }
        .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
    end

    it "fails the computation by name when the pinned release answers no asset list" do
      broken = ->(_repo, _release) { raise TebakoRuntimeBuilder::Error.new("503 Service Unavailable", 122) }
      out_file.truncate(0)
      out_file.rewind
      ENV["GITHUB_EVENT_NAME"] = "workflow_dispatch"
      result = nil
      expect do
        computer = MatrixComputer.new(["--platform", "windows"], fetcher_factory: fetcher_factory,
                                                                 differ: differ, link_unit_assets: broken)
        begin
          with_event_payload({}) { computer.run }
        rescue SystemExit => e
          result = e
        end
      end.to output(/matrix computation failed: cannot read the pinned link-unit release's assets: 503/).to_stdout
      expect(result).to be_a(SystemExit)
      expect(result.status).to eq(1)
    end
  end
end
