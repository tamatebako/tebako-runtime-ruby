#!/usr/bin/env ruby
# frozen_string_literal: true

# Copyright (c) 2025-2026 [Ribose Inc](https://www.ribose.com).
# All rights reserved.
# This file is a part of tamatebako
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions
# are met:
# 1. Redistributions of source code must retain the above copyright
#    notice, this list of conditions and the following disclaimer.
# 2. Redistributions in binary form must reproduce the above copyright
#    notice, this list of conditions and the following disclaimer in the
#    documentation and/or other materials provided with the distribution.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
# ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
# TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDERS OR CONTRIBUTORS
# BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
# CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
# POSSIBILITY OF SUCH DAMAGE.

require "json"
require "logger"
require "yaml"
require "tmpdir"

# The Platform/SourceFetcher model (build/lib) — the source release pin
# (SourceFetcher::DEFAULT_RELEASE) and the published-index reads (the
# release asset listing / per-asset .sha256 sidecars) are owned there,
# never re-derived here.
$LOAD_PATH.unshift(File.expand_path("../build/lib", __dir__))
require "tebako_runtime_builder"

# The dependency-tree matrix generator (the multi-staged hierarchy).
#
# Every per-platform workflow's prepare job runs this with --platform.
# The matrix is COMPUTED from .github/build-graph.yaml: a leg runs iff
# something it reads changed — the change set walked against the tree.
#
# Change sets by event:
#   push / pull_request — the git diff (before..after / base..head),
#     walked against shared/platform/publish_only/ignore rules. A shared
#     hit affects every platform; a platform hit affects that platform
#     only; ignore-only and publish_only-only diffs produce no legs
#     (publish/release tooling is consumed at release time, never read
#     by a build leg); validation_only diffs produce the tidy validation
#     legs. A matrix.json change is diffed by CONTENT (which ruby
#     sets/versions and which env entries moved).
#     A diff that moves the source pin (PIN_FILE) rebuilds exactly the
#     versions whose tarballs moved IN THE SCENARIOS THIS PLATFORM
#     CONSUMES — an msys-only source re-roll runs windows legs only,
#     a POSIX-only one leaves windows idle (the per-scenario asset-index
#     diff; macos consumes the linux-gnu scenario). The pin lands by
#     merge, so the repository_dispatch path below is a compat route,
#     never required.
#   repository_dispatch ("tebako release" — a new source release pin):
#     the pinned release's published asset index (per-asset digests from
#     the release listing / the per-asset .sha256 sidecars) is diffed
#     against the PREVIOUS pin's — only versions whose tarball sha moved
#     are affected, and only on the platforms whose scenario moved.
#   workflow_dispatch — the explicit filters (the three first-class
#     shapes: one version everywhere, one platform all versions, one
#     version on one platform), never the diff.
#
# The windows/arm64 leg carries two gates, both LOUD (a skipped leg names
# its unmet condition, never silently disappears):
#   1. the artifact gate (every run): the pinned link-unit release must
#      ship the arm64 windows unit (link-unit-<ver>-aarch64-windows-
#     gnu.tar.gz). Today's product releases ship x86_64-windows-gnu only;
#      this factory never builds the driver stack from source on arm64
#      (the windows source staging is the ucrt64 recipe), so the leg
#      stays disabled until the product publishes the unit — then build
#      CI (push/PR/dispatch) runs it automatically.
#   2. the publish gate (PUBLISH runs only): a leg can build green and
#      still not serve — the publish runs exclude windows/arm64 until
#      the owner sets the TEBAKO_SERVE_WINDOWS_ARM64 repository
#      variable. The env/link-unit matrices and every downstream
#      expectation (the coordinator's audit reads the same outputs)
#      derive from this one walk, so a gated leg cannot half-serve: no
#      expectation of its packages ever reaches the audit.
#
# The wasi platform (the portable wasm32-wasip1 pair, tebako#1309) is
# wired but gated OFF until the wasm pair build leg lands and the source
# factory's wasm32-wasip1 tarballs are in the pinned release: compute
# drops every wasi row with a loud note naming the unmet condition, and
# the ruby list is the subset whose wasm source asset the pin carries.
#
# Usage: compute_matrix.rb --platform <windows|linux-gnu|linux-musl|macos|wasi>
# Env:  GITHUB_EVENT_NAME / GITHUB_EVENT_PATH (the payload for diff SHAs),
#       MATRIX_RUBY_FILTER (dispatch: full|tidy|catalog|a,comma,slice),
#       MATRIX_ARCH_FILTER (optional arch within the platform),
#       PUBLISH (the publish-run flag — arms gate 2),
#       TEBAKO_SERVE_WINDOWS_ARM64 (the owner's serving gate, gate 2),
#       GITHUB_TOKEN (authenticated release-API reads for gate 1),
#       GITHUB_OUTPUT (the emitted legs/env-matrix/ruby-matrix).
class MatrixComputer # rubocop:disable Metrics/ClassLength
  GRAPH = File.expand_path("../.github/build-graph.yaml", __dir__).freeze
  MATRIX_JSON = File.expand_path("../.github/matrix.json", __dir__).freeze
  # The release pipeline's source of truth: the link-unit pin the
  # windows/arm64 artifact gate reads (the same pin the workflow's
  # get-link-unit-pin step echoes and ci/link-unit-download.sh consumes).
  CONTRACT_YML = File.expand_path("../contract.yml", __dir__).freeze
  # The product repo the link unit is consumed from (ci/link-unit.sh's
  # staging source; the artifact gate reads the same repo's release).
  TEBAKO_RELEASE_REPO = "tamatebako/tebako"

  # The windows/arm64 gates' note texts (the header's two gates; the
  # missing-asset note is composed per pin in #arm64_missing_asset_note).
  ARM64_EMPTY_PIN_NOTE = "contract.yml pins no link_unit_release (the arm64 windows leg needs a " \
                         "pinned #{TEBAKO_RELEASE_REPO} release carrying " \
                         "link-unit-<version>-aarch64-windows-gnu.tar.gz — the factory never " \
                         "builds the driver stack from source on arm64)".freeze
  ARM64_PUBLISH_GATE_NOTE = "the publish gate is OFF (arm the TEBAKO_SERVE_WINDOWS_ARM64 " \
                            "repository variable to serve windows/arm64 releases)"
  # The wasi platform's gates (tamatebako/tebako#1309): the portable
  # runtime pair needs (1) the source factory's wasm32-wasip1 tarballs in
  # the pinned release — without them there is no tree to build — and (2)
  # the owner's TEBAKO_ENABLE_WASI_LEG arm switch (the leg is wired:
  # WasiBuilder + ci/link-unit-wasi.sh; the switch keeps the leg off until
  # the owner validates the first catalog). Until both hold, a wasi row is
  # dropped LOUDLY naming the unmet condition — the same discipline as the
  # windows/arm64 gates.
  WASI_NO_SOURCE_NOTE = "the pinned tamatebako/ruby release publishes no " \
                        "tfs-ruby-<v>-src-wasm32-wasip1.tar.gz (the source factory's wasm32-wasip1 scenario)"
  # The leg itself IS wired (tools/build_runtime --platform wasi: the
  # pinned wasi-sdk/binaryen toolchain, the source-staged wasm link unit
  # ci/link-unit-wasi.sh, the WasiBuilder build); the arm switch stays
  # the owner's — arming TEBAKO_ENABLE_WASI_LEG schedules the leg.
  WASI_LEG_UNARMED_NOTE = "the wasi leg is not armed (the wasm pair build leg is wired: " \
                          "tools/build_runtime --platform wasi + ci/link-unit-wasi.sh; arm it with the " \
                          "TEBAKO_ENABLE_WASI_LEG repository variable)"
  # The source pin file: a diff that moves DEFAULT_RELEASE rebuilds exactly
  # the versions whose tarballs moved in the scenarios each platform
  # consumes (the pin lands by merge — no external sender required).
  PIN_FILE = "build/lib/tebako_runtime_builder/source_fetcher.rb"
  PLATFORMS = %w[windows linux-gnu linux-musl macos wasi].freeze
  # The scenario this platform's legs consume (macos reads the base
  # linux-gnu tarball — SourceFetcher.scenario_asset_names is the owner
  # of the platform→asset rule; this map only says which release
  # scenario FEEDS each platform).
  PLATFORM_SCENARIOS = {
    "windows" => "msys",
    "linux-gnu" => "linux-gnu",
    "linux-musl" => "linux-musl",
    "macos" => "linux-gnu",
    # the wasm line's patched source: only the versions the source
    # factory opts into the wasm32-wasip1 scenario ship the asset
    "wasi" => "wasm32-wasip1"
  }.freeze
  # Asset name → [version, scenario]: the source release's naming
  # contract (unsuffixed = the linux-gnu scenario). A prerelease ruby
  # suffix (4.1.0-preview2) rides the version segment.
  ASSET_SCENARIO = /
    \Atfs-ruby-
    (\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)
    -src(?:-(linux-musl|msys|wasm32-wasip1))?(?:-pass[12])?\.tar\.gz\z
  /x

  def initialize(argv, fetcher_factory: nil, differ: nil, link_unit_assets: nil)
    @platform = parse_platform(argv)
    @fetcher_factory = fetcher_factory || method(:default_fetcher)
    @differ = differ || GitDiffer.new
    # The release-API seam: (repo, release) → asset names. Defaults to the
    # in-process BuildHelpers read (authenticated when GITHUB_TOKEN is set).
    @link_unit_assets = link_unit_assets
    @logger = Logger.new($stdout)
    @logger.formatter = proc { |severity, _, _, msg| "#{severity}: #{msg}\n" }
  end

  # The production fetcher seam: one SourceFetcher per pinned release (the
  # pin owns its published asset index). release nil = the repo's current pin.
  # TEBAKO_SRC_MIRROR redirects ONLY the current pin's reads (the spec-22
  # chain gate: the matrix's src_sha256 keys come from the workflow's own
  # source roll). Previous-pin diff reads keep the published release URL —
  # the mirror carries one roll, not a release history.
  def default_fetcher(release)
    args = { cache_dir: Dir.mktmpdir("tfs-sums-") }
    args[:release] = release if release
    mirror = ENV.fetch("TEBAKO_SRC_MIRROR", nil)
    args[:mirror] = mirror if release.nil? && mirror && !mirror.empty?
    TebakoRuntimeBuilder::SourceFetcher.new(**args)
  end

  def graph_path
    ENV.fetch("BUILD_GRAPH_PATH", GRAPH)
  end

  def matrix_json_path
    ENV.fetch("MATRIX_JSON_PATH", MATRIX_JSON)
  end

  # The git-diff reader, extracted for specs.
  class GitDiffer
    ZERO_SHA = "0" * 40

    def changed_files(before, after)
      raise ArgumentError, "diff needs both SHAs" if before.to_s.empty? || after.to_s.empty? || before == ZERO_SHA

      `git diff --name-only #{before}..#{after}`.split("\n")
    end

    def file_at(ref, path)
      `git show #{ref}:#{path} 2>/dev/null`
    end
  end

  def run
    event = ENV.fetch("GITHUB_EVENT_NAME", "unknown")
    legs = legs_for(event)
    emit(legs)
    shape = legs[:run] ? "#{legs[:rubies].size} rubies × #{legs[:env].size} env" : "no legs"
    @logger.info("matrix computed for #{@platform}: #{shape} (#{legs[:why]})")
  rescue StandardError => e
    @logger.fatal("matrix computation failed: #{e.message}")
    exit 1
  end

  private

  def parse_platform(argv)
    idx = argv.index("--platform")
    platform = idx && argv[idx + 1]
    raise "usage: compute_matrix.rb --platform <#{PLATFORMS.join("|")}>" unless PLATFORMS.include?(platform)

    platform
  end

  # --- the event change sets ------------------------------------------

  def legs_for(event)
    case event
    when "workflow_dispatch" then dispatch_legs
    when "repository_dispatch" then release_pin_legs
    when "push", "pull_request" then diff_legs(event)
    else
      # schedule and unknown events validate, never publish-wide
      slice_legs(validation_rubies, platform_env, "tidy (event=#{event})")
    end
  end

  # Dispatch: the explicit grammar is the whole story (one version
  # everywhere / one platform all versions / one version on one platform).
  def dispatch_legs
    rubies = ruby_filter_versions
    env = arch_filtered_env
    slice_legs(rubies, env, "dispatch ruby_filter=#{ruby_filter} arch_filter=#{arch_filter}")
  end

  # The source-release pin moved: which versions' tarballs changed.
  def release_pin_legs
    before, after = event_shas
    old_pin = pin_at(before)
    new_pin = pin_at(after)
    changed = changed_versions(old_pin, new_pin)
    if changed.empty?
      @logger.info("pin #{old_pin} -> #{new_pin}: no version tarballs changed")
      return slice_legs([], [], "pin bump with no changed versions")
    end
    @logger.info("pin #{old_pin} -> #{new_pin}: changed versions #{changed.join(", ")}")
    slice_legs(with_shas(changed), platform_env, "pin bump #{new_pin}")
  end

  def diff_legs(event)
    before, after = event_shas
    paths = @differ.changed_files(before, after)
    return empty_legs("empty diff") if paths.empty?

    paths = paths.reject { |p| ignored?(p, graph["ignore"]) }
    return empty_legs("docs-only change") if paths.empty?

    # Publish/release tooling (the graph's publish_only list) is consumed
    # at release time against already-built artifacts — never a build
    # input. Rejected AFTER ignore so a mixed docs+publish diff reports
    # the honest reason, and BEFORE routing so a publish+build diff still
    # builds on the build paths alone.
    paths = paths.reject { |p| ignored?(p, graph.fetch("publish_only", [])) }
    return empty_legs("publish-only change") if paths.empty?

    # Metadata-only inputs (VERSION, the release-tooling pin): release
    # names / tooling pins move, no build output can — NO legs anywhere.
    paths = paths.reject { |p| ignored?(p, graph.fetch("meta_only", [])) }
    return empty_legs("metadata-only change") if paths.empty?

    routed_legs(event, before, after, paths)
  end

  # The live-diff routing: a pin move beats validation-only beats the
  # build-shaped walk.
  def routed_legs(event, before, after, paths)
    pin_legs = pin_move_legs(before, after, paths)
    return pin_legs if pin_legs
    return validation_legs if validation_only?(paths, graph)

    build_legs_for(event, before, paths, graph)
  end

  # No legs, with the operator-facing reason the run short-circuited.
  def empty_legs(why)
    slice_legs([], [], why)
  end

  # The dependency tree, memoized per computation.
  def graph
    @graph ||= YAML.load_file(graph_path)
  end

  # The pin-move slice, or nil: a push that moves DEFAULT_RELEASE rebuilds
  # exactly the versions whose tarballs moved — the pin lands by merge, no
  # external sender needed. (A fetcher edit that leaves the pin alone
  # falls through to the shared-input behavior below.)
  def pin_move_legs(before, after, paths)
    return nil unless paths.include?(PIN_FILE)

    old_pin = pin_at(before)
    new_pin = pin_at(after)
    return nil if new_pin.nil? || old_pin == new_pin

    moved = changed_versions(old_pin, new_pin)
    @logger.info("source pin #{old_pin} -> #{new_pin}: changed versions #{moved.join(", ")}")
    slice_legs(with_shas(moved), arch_filtered_env, "source pin bump to #{new_pin}")
  end

  # Validation-only changes (specs, lint config) validate on the tidy
  # set on EVERY platform — never a build-shaped leg, never empty.
  def validation_legs
    slice_legs(validation_rubies, arch_filtered_env, "validation-only change")
  end

  # The validation set for THIS platform, defer-aware (the "never empty"
  # rule): the tidy members available here; when EVERY tidy member
  # defers on this platform (windows: 3.3 + 4.0 both defer today, tidy
  # is exactly those two lines), the available line tips substitute —
  # a validation leg validates what the platform actually ships, and a
  # shared-input change can never conclude green having built nothing.
  def validation_rubies
    tidy = with_shas(matrix_rubies("tidy"))
    tidy = with_shas(matrix_rubies("full")) if available(tidy).empty?
    tidy
  end

  # The build-shaped walk: a matrix.json content diff decides the
  # versions; a shared hit reaches every platform; a platform hit only
  # this one. Any other build-input change validates on the tips.
  def build_legs_for(event, before, paths, graph)
    rubies = rubies_from_matrix_diff(before, paths)
    platform_hit = platform_changed?(@platform, paths, graph)
    if paths.any? { |p| shared?(p, graph) } || matrix_json_changed?(paths)
      platform_hit = true # shared inputs reach every platform
      rubies ||= validation_rubies
    end
    rubies ||= validation_rubies # tooling change: validate on the tips
    return slice_legs([], [], "#{@platform} unaffected by this diff") unless platform_hit

    slice_legs(rubies, arch_filtered_env, "#{event} diff: #{paths.size} changed path(s)")
  end

  # --- the tree walk helpers ------------------------------------------

  def shared?(path, graph)
    graph["shared"].any? { |pat| glob_match?(pat, path) }
  end

  def platform_changed?(platform, paths, graph)
    (graph["platforms"][platform] || []).any? do |pat|
      paths.any? { |p| glob_match?(pat, p) }
    end
  end

  def ignored?(path, patterns)
    patterns.any? { |pat| glob_match?(pat, path) }
  end

  def validation_only?(paths, graph)
    paths.all? { |p| graph["validation_only"].any? { |pat| glob_match?(pat, p) } }
  end

  def matrix_json_changed?(paths)
    paths.include?(".github/matrix.json")
  end

  # The matrix.json content diff: versions ADDED to any ruby set build
  # (removals never rebuild). nil when matrix.json is not in the diff or
  # no version moved — the caller's tidy default then applies.
  def rubies_from_matrix_diff(before, paths)
    return nil unless matrix_json_changed?(paths)

    old_data = JSON.parse(@differ.file_at(before, ".github/matrix.json"))
    changed = %w[tidy full catalog].flat_map do |set|
      (matrix_data.dig("ruby", set) || []) - (old_data.dig("ruby", set) || [])
    end.uniq
    changed.empty? ? nil : with_shas(changed)
  end

  # --- the vocabulary helpers ------------------------------------------

  def matrix_data
    @matrix_data ||= JSON.parse(File.read(matrix_json_path))
  end

  def matrix_rubies(set)
    matrix_data.dig("ruby", set) or raise "matrix.json has no ruby.#{set}"
  end

  def platform_env
    matrix_data.fetch("env").select { |entry| entry["os"] == platform_os }
  end

  def arch_filtered_env
    env = platform_env
    return env if arch_filter.empty? || arch_filter == "all"

    env.select { |entry| entry["arch"] == arch_filter }
  end

  # The matrix os ids ARE the platform ids (identity).
  def platform_os
    @platform
  end

  def ruby_filter
    ENV.fetch("MATRIX_RUBY_FILTER", "")
  end

  def arch_filter
    ENV.fetch("MATRIX_ARCH_FILTER", "")
  end

  def ruby_filter_versions
    return with_shas(matrix_rubies(ruby_filter)) if %w[full tidy catalog].include?(ruby_filter)
    return with_shas(ruby_filter.split(",").map(&:strip).reject(&:empty?)) unless ruby_filter.empty?

    with_shas(matrix_rubies("full"))
  end

  # --- pins and shas ---------------------------------------------------

  def pin_at(ref)
    content = @differ.file_at(ref, "build/lib/tebako_runtime_builder/source_fetcher.rb")
    match = content.match(/DEFAULT_RELEASE\s*=\s*"([^"]+)"/)
    match ? match[1] : nil
  end

  def changed_versions(old_pin, new_pin)
    return all_versions(new_pin) if old_pin.nil? || old_pin == new_pin

    old_sums = sha_sums(old_pin)
    new_sums = sha_sums(new_pin)
    # Only the (version, scenario) pairs THIS platform consumes: an
    # msys-only source re-roll moves no POSIX asset, so no POSIX leg
    # runs; a POSIX-only re-roll leaves windows idle.
    my_scenario = PLATFORM_SCENARIOS.fetch(@platform)
    new_sums.keys
            .select { |(_version, scenario)| scenario == my_scenario }
            .reject { |pair| old_sums[pair] == new_sums[pair] }
            .map(&:first)
            .uniq
  end

  # The pin's per-asset sums keyed by [version, scenario] — every
  # scenario asset participates (an msys-only re-roll is visible to the
  # windows planner, invisible to the POSIX ones).
  def sha_sums(pin)
    fetcher_for(pin).sha256sums.each_with_object({}) do |(name, sha), acc|
      m = name.match(ASSET_SCENARIO)
      acc[[m[1], m[2] || "linux-gnu"]] = sha if m
    end
  end

  def all_versions(pin)
    sha_sums(pin).keys.map(&:first).uniq
  end

  def with_shas(versions)
    versions = versions.select { |v| wasm_source_asset?(v) } if @platform == "wasi"
    versions.map do |v|
      { "version" => v, "src_sha256" => platform_tarball_sha256(v),
        "win_arm64" => TebakoRuntimeBuilder::RubyVersion.new(v).msys_arm64_capable? }
    end
  end

  # The wasm platform's ruby set is the versions whose wasm32-wasip1
  # source asset the pinned source release carries: a version the source
  # factory has not opted into the wasm scenario has no tree to build.
  def wasm_source_asset?(version)
    name = TebakoRuntimeBuilder::SourceFetcher.scenario_asset_names(version, matrix_platform).first
    source_fetcher.sha256sums.key?(name)
  end

  # The cache-key sha is the sha of the tarball THIS platform consumes
  # (the msys pass-1 tree on windows, the musl tree on linux-musl, the
  # base tree elsewhere): a scenario-suffixed re-roll moves the key of
  # exactly the platforms whose bytes moved.
  def platform_tarball_sha256(version)
    name = TebakoRuntimeBuilder::SourceFetcher.scenario_asset_names(version, matrix_platform).first
    source_fetcher.sha256sums.fetch(name)
  end

  # The builder Platform for this matrix platform (the scenario asset
  # rule consumes it).
  def matrix_platform
    return TebakoRuntimeBuilder::Platform.new("wasm32-wasip1", "wasm32") if @platform == "wasi"

    ostype = { "windows" => "x64-mingw-ucrt", "linux-gnu" => "linux-gnu",
               "linux-musl" => "linux-musl", "macos" => "darwin" }.fetch(@platform)
    TebakoRuntimeBuilder::Platform.new(ostype)
  end

  # One fetcher per pinned release, memoized: a matrix computation reads
  # each release's published index once (the release-listing read is an
  # authenticated API call).
  def fetcher_for(pin)
    @fetchers ||= {}
    @fetchers[pin] ||= @fetcher_factory.call(pin)
  end

  def source_fetcher
    fetcher_for(nil)
  end

  def event_shas
    payload = JSON.parse(File.read(ENV.fetch("GITHUB_EVENT_PATH")))
    case ENV.fetch("GITHUB_EVENT_NAME")
    when "push" then [payload["before"], payload["after"]]
    when "pull_request" then [payload.dig("pull_request", "base", "sha"), payload.dig("pull_request", "head", "sha")]
    when "repository_dispatch" then [
      payload.dig("client_payload", "base_sha").to_s.empty? ? "HEAD~1" : payload["client_payload"]["base_sha"], "HEAD"
    ]
    else ["HEAD~1", "HEAD"]
    end
  end

  # --- glob + emit ------------------------------------------------------

  def glob_match?(pattern, path)
    File.fnmatch?(pattern, path, File::FNM_PATHNAME | File::FNM_DOTMATCH) ||
      (pattern.end_with?("/**") && path.start_with?(pattern.delete_suffix("/**")))
  end

  def slice_legs(rubies, env, why)
    rubies = available(rubies)
    env = serve_gated_env(env)
    note_arm64_incapable(rubies, env)
    env = env.map do |entry|
      host_id = TebakoRuntimeBuilder::Platform.host_id_for(entry["os"], entry["arch"])
      entry.merge("host_id" => host_id, "sign_tool_host_id" => sign_tool_host_id(entry, host_id))
    end
    { run: rubies.any? && env.any?, rubies: rubies, env: env, why: why }
  end

  # The in-leg sign step's tebako-pkg must EXECUTE on the leg's runner,
  # and musl legs build inside the alpine container on a glibc ubuntu
  # host: a musl-linked tool cannot exec there (its ELF interpreter is
  # absent — execve answers ENOENT). The tool's platform is the runner's,
  # never the artifact's. The wasi pair is a portable module built on the
  # linux-gnu runner whatever host consumes it.
  def sign_tool_host_id(entry, host_id)
    case entry["os"]
    when "linux-musl" then "linux-gnu-#{entry["arch"]}"
    when "wasi" then "linux-gnu-x86_64"
    else host_id
    end
  end

  # The universal chokepoint's windows/arm64 gate: EVERY trigger path
  # (dispatch filters, the pin-bump diff walk, the tidy validation set,
  # the release-dispatch walk) funnels its arch-filtered env rows through
  # here, so a gated leg can never enter a matrix by any door. Lazy: the
  # release-API read happens only when a windows/arm64 row is actually in
  # play, memoized per computation.
  def serve_gated_env(env)
    env = serve_gated_arm64(env)
    serve_gated_wasi(env)
  end

  def serve_gated_arm64(env)
    arm64 = env.select { |entry| entry["os"] == "windows" && entry["arch"] == "arm64" }
    return env if arm64.empty?

    reason = arm64_block_reason
    return drop_arm64(arm64, env, reason) if reason

    env
  end

  # The wasi rows' gate (the universal chokepoint, like arm64's): every
  # trigger path funnels through here, so a gated wasi leg can never enter
  # a matrix by any door. Lazy: the pinned source release's index is read
  # only when a wasi row is in play, memoized per computation.
  def serve_gated_wasi(env)
    wasi = env.select { |entry| entry["os"] == "wasi" }
    return env if wasi.empty?

    reason = wasi_block_reason
    return drop_wasi(wasi, env, reason) if reason

    env
  end

  def wasi_block_reason
    return WASI_NO_SOURCE_NOTE unless wasm_source_published?
    return WASI_LEG_UNARMED_NOTE unless wasi_leg_armed?

    nil
  end

  def wasm_source_published?
    source_fetcher.sha256sums.keys.any? { |name| name.end_with?("-src-wasm32-wasip1.tar.gz") }
  end

  # The owner's serving switch for the wasm leg (the arm64 publish gate's
  # sibling): build CI never consults it, and it needs the build leg wired
  # first — arming it early fails the leg loudly instead of silently.
  def wasi_leg_armed?
    ENV.fetch("TEBAKO_ENABLE_WASI_LEG", "") == "true"
  end

  def drop_wasi(wasi, env, reason)
    wasi.each { warn_note("wasi skipped — #{reason}") }
    env.reject { |entry| entry["os"] == "wasi" }
  end

  # The unmet condition keeping windows/arm64 out of the matrix — the
  # header's two gates, in order, each naming its condition — or nil when
  # the leg is admitted.
  def arm64_block_reason
    return ARM64_EMPTY_PIN_NOTE if link_unit_release.empty?

    return arm64_missing_asset_note unless tebako_release_assets.include?(arm64_unit_asset)

    return ARM64_PUBLISH_GATE_NOTE if publish_run? && serve_windows_arm64_off?

    nil
  end

  def drop_arm64(arm64, env, reason)
    arm64.each { warn_note("windows/arm64 skipped — #{reason}") }
    env.reject { |entry| entry["os"] == "windows" && entry["arch"] == "arm64" }
  end

  def warn_note(message)
    @logger.warn("note: #{message}")
  end

  # The (version × arch) capability gate rides the same loud-skip idiom
  # as the serve gate: the build job's `if` skips windows/arm64 legs
  # whose ruby predates upstream's llvm-nm mkexports fix
  # (RubyVersion#msys_arm64_capable? — the win_arm64 axis key), and this
  # note names them so a skipped leg is never silent.
  def note_arm64_incapable(rubies, env)
    return unless env.any? { |entry| entry["os"] == "windows" && entry["arch"] == "arm64" }

    incapable = rubies.map { |row| row["version"] }
                      .reject { |v| TebakoRuntimeBuilder::RubyVersion.new(v).msys_arm64_capable? }
    return if incapable.empty?

    warn_note("windows/arm64 skips ruby #{incapable.join(", ")} — pre-3.4.8 mkexports cannot drive " \
              "clangarm64's llvm-nm (ruby/ruby@41865bb6 landed in 3.4.8); their x86_64 legs are unaffected")
  end

  # The pinned link-unit release (contract.yml link_unit_release; empty =
  # the source-build era's shape, which the arm64 leg cannot serve).
  def link_unit_release
    @link_unit_release ||= YAML.load_file(contract_yml_path).fetch("link_unit_release", "")
  end

  def contract_yml_path
    ENV.fetch("CONTRACT_YML_PATH", CONTRACT_YML)
  end

  def arm64_unit_asset
    pid = TebakoRuntimeBuilder::Platform.link_unit_pid_for("windows", "arm64")
    "link-unit-#{link_unit_release.sub(/\Av/, "")}-#{pid}.tar.gz"
  end

  def arm64_missing_asset_note
    "#{TEBAKO_RELEASE_REPO} #{link_unit_release} ships no #{arm64_unit_asset} " \
      "(the arm64 windows link unit; the leg stays disabled until the product publishes it)"
  end

  # A PUBLISH run (publish.yml's build+publish mode) serves windows/arm64
  # only when the owner has armed the variable; build CI never consults it.
  def publish_run?
    ENV.fetch("PUBLISH", "") == "true"
  end

  def serve_windows_arm64_off?
    ENV.fetch("TEBAKO_SERVE_WINDOWS_ARM64", "") != "true"
  end

  # The pinned release's published asset names — memoized per computation,
  # read only when the gate needs them. An unreadable release is a
  # config-class failure (the same discipline as an unreadable source index),
  # never an empty list.
  def tebako_release_assets
    return @tebako_release_assets if @tebako_release_assets

    assets = (@link_unit_assets || method(:default_link_unit_assets)).call(TEBAKO_RELEASE_REPO, link_unit_release)
    @tebako_release_assets = assets || raise(no_asset_list_error)
  rescue StandardError => e
    raise TebakoRuntimeBuilder::Error.new("cannot read the pinned link-unit release's assets: #{e.message}", 122)
  end

  def no_asset_list_error
    TebakoRuntimeBuilder::Error.new(
      "cannot read the pinned link-unit release's assets: #{TEBAKO_RELEASE_REPO} #{link_unit_release} " \
      "answered no asset list", 122
    )
  end

  def default_link_unit_assets(repo, release)
    TebakoRuntimeBuilder::BuildHelpers.release_asset_names(repo, release, token: ENV.fetch("GITHUB_TOKEN", nil))
  end

  # Per-platform availability (matrix.json `defer`): a version is deferred
  # for this platform — never scheduled, never expected, never promised —
  # when it starts with one of the platform's listed minor-line prefixes.
  # Applied at the universal chokepoint so EVERY trigger path (dispatch
  # filters, the pin-bump diff walk, the tidy validation set) drops a
  # deferred version before it can become a leg. Handles both the bare
  # version strings (tidy) and the sha-mapped rows (every other path).
  def available(rubies)
    deferred = matrix_data.dig("defer", @platform) || []
    return rubies if deferred.empty?

    rubies.reject do |row|
      v = row.is_a?(Hash) ? row["version"] : row
      deferred.any? { |prefix| v.start_with?("#{prefix}.") || v == prefix }
    end
  end

  def emit(legs)
    out = ENV.fetch("GITHUB_OUTPUT") { raise "GITHUB_OUTPUT environment variable not set" }
    emit_fields(legs).each { |key, value| File.write(out, "#{key}=#{value}\n", mode: "a") }
  end

  def emit_fields(legs)
    {
      "run" => legs[:run],
      "ruby-matrix" => legs[:rubies].to_json,
      "env-matrix" => legs[:env].to_json,
      "exclude-matrix" => arm64_excludes(legs[:rubies], legs[:env]).to_json,
      "link-unit-matrix" => link_unit_matrix(legs[:env]).to_json,
      "why" => legs[:why]
    }
  end

  # GHA matrix exclude entries for the (windows/arm64 × incapable ruby)
  # pairs: both axes' FINAL emitted rows, so the exclude deep-equals the
  # leg exactly. Empty when no arm64 row is in play or every catalog
  # ruby is at/past the 3.4.8 mkexports boundary (fromJson([]) is a
  # valid empty exclude).
  def arm64_excludes(rubies, env)
    arm64 = env.select { |entry| entry["os"] == "windows" && entry["arch"] == "arm64" }
    return [] if arm64.empty?

    incapable = rubies.reject { |row| TebakoRuntimeBuilder::RubyVersion.new(row["version"]).msys_arm64_capable? }
    arm64.product(incapable).map { |env_row, ruby_row| { "env" => env_row, "ruby" => ruby_row } }
  end

  # The link-unit matrix: one leg per platform-arch, NEVER per ruby —
  # the native closure depends on the triplet only. Deduped by env key
  # (os, arch) so a future second host for the same arch still stages
  # once (two same-named artifact uploads would collide in the run).
  def link_unit_matrix(env)
    env.uniq { |entry| [entry["os"], entry["arch"]] }
  end
end

MatrixComputer.new(ARGV).run if $PROGRAM_NAME == __FILE__
