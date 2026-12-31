# frozen_string_literal: true

# Copyright (c) 2026 [Ribose Inc](https://www.ribose.com).
# All rights reserved.
# This file is a part of the Tebako project.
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

require "digest"
require "fileutils"
require "json"
require "open3"
require "yaml"

module TebakoRuntimeBuilder
  # End-to-end runtime package build (tools/build_runtime):
  # fetch the pre-patched ruby source (SHA256-verified against the
  # tamatebako/ruby release's published .sha256 sidecar), run the CMake project in build/,
  # then relink and strip the runtime binary to the output path.
  class Builder # rubocop:disable Metrics/ClassLength
    def initialize(repo_root:, ruby_version:, tebako_version:, prefix:, output:, # rubocop:disable Metrics/ParameterLists,Metrics/MethodLength
                   patchelf: false, jobs: nil, release: SourceFetcher::DEFAULT_RELEASE, mirror: nil,
                   image: true, embed_image: false, tfs: nil, platform: nil)
      @repo_root = repo_root
      @ruby_version = ruby_version
      @tebako_version = tebako_version
      @prefix = File.expand_path(prefix)
      @output = output
      @patchelf = patchelf
      @jobs = jobs
      @release = release
      @mirror = mirror
      @image = image
      @embed_image = embed_image
      @tfs = tfs
      # The artifact platform: the build host by default; the wasi pair's
      # builder names the portable target explicitly (WasiBuilder — the
      # same runner compiles a wasm32-wasip1 artifact).
      @platform = platform || TebakoRuntimeBuilder::Platform.new
    end

    def run # rubocop:disable Metrics/MethodLength,Metrics/AbcSize -- the build's ordered stages, one call per line
      TebakoRuntimeBuilder::BuildHelpers.with_env(floor_env) { run_stages }
    end

    # The build's ordered stages, one call per line (the run body).
    def run_stages
      check_image_shape!
      assets = fetcher.fetch_assets(@ruby_version, @platform)
      puts "-- Building tebako runtime for ruby #{@ruby_version} " \
           "(tebako #{@tebako_version}, #{@platform.host_id}, " \
           "#{assets.map { |path,| File.basename(path) }.join(" + ")})"
      cmake_configure(assets)
      cmake_build
      finalize
      emit_image_manifest(assets) if @image
      pack_image if @image
      write_image_sidecar if @image
      read_back_image if @image
      write_abi_sidecar
      write_contract_sidecar(assets)
      @output
    end

    # The macOS support floor rides the WHOLE build as
    # MACOSX_DEPLOYMENT_TARGET — the CMake configure+build compile and
    # link every object, and the exe's recorded LC_BUILD_VERSION minos is
    # whatever clang defaults to on the build host. Unpinned, the stamp
    # floats with the runner image (tebako-runtime-ruby#317: v0.17.5
    # records 15.0 from the macos-15 fleet and refuses every 14.x host —
    # v0.17.4 recorded 14.0 from macos-14). The pin is contract.yml's
    # macos_deployment_target, uniform across arches, asserted at
    # ci/check_symbol_provenance.sh. Off-macOS the env is empty and
    # with_env changes nothing.
    def floor_env
      return {} unless @platform.macos?

      { "MACOSX_DEPLOYMENT_TARGET" => contract.macos_deployment_target }
    end

    # The package name's era gate (tebako#716) lives in PackageName and
    # keys on THIS build's tebako version: a --tebako-version override
    # naming a <= 0.16.32 line composes the old-era spelling.
    def default_output
      File.join(Dir.pwd, "runtime-packages",
                "tebako-runtime-#{@tebako_version}-#{PackageName.lang_infix(@tebako_version)}" \
                "#{@ruby_version}-#{@platform.host_id}#{@platform.exe_suffix}")
    end

    # The standalone runtime filesystem image published next to the runtime
    # executable (item 30): the assembled layout tree, limnifs image form
    # (the only first-class format, spec 20 §6).
    def image_output
      "#{output.sub(/\.exe\z/, "")}.tfs"
    end

    # The era-2 contract card constants (spec 18 C2): what this factory
    # builds. Written into every package's .contract.yaml sidecar by
    # write_contract_sidecar (see below) and folded into the release
    # manifest entry by the tebako-release gem's uploader.
    CONTRACT_CARD = { "contract_era" => 2, "image_layout" => 1 }.freeze

    private

    # A runtime with neither the embedded image (v1 shape) nor the
    # standalone .tfs (image era) cannot boot at all -- refuse to build it
    def check_image_shape!
      return if @image || @embed_image

      raise TebakoRuntimeBuilder::Error.new(
        "--no-image without --embed-image produces a runtime that carries no filesystem image " \
        "in any form (it would fail every boot naming TEBAKO_RUNTIME_IMAGE)", 105
      )
    end

    def fetcher
      @fetcher ||= TebakoRuntimeBuilder::SourceFetcher.new(release: @release, mirror: @mirror,
                                                           cache_dir: File.join(@prefix, "downloads"))
    end

    def output
      @output ||= default_output
    end

    def deps
      File.join(@prefix, "deps")
    end

    def output_folder
      File.join(@prefix, "o")
    end

    def ruby_source_dir
      File.join(deps, "src", "_ruby_#{@ruby_version}")
    end

    def ncores
      @jobs || @platform.ncores
    end

    # The v2 link switch (image era): set TEBAKO_RUST_LIBDIR to the
    # directory holding the staged link unit (libtebako_driver.a +
    # libtfs.a + closure/*.a, scoped by tebako-arscope) and the build
    # links the scoped Rust staticlibs instead of the C++ tebako-main
    # driver and C++ libtfs.
    def rust_driver?
      ENV.fetch("TEBAKO_RUST_LIBDIR", nil) && !ENV["TEBAKO_RUST_LIBDIR"].empty?
    end

    # The memfs mount root the runtime is built against (spec 18 C1/S49).
    # The value FLOWS from the source tarball's tebako-mount-root manifest
    # (MountRoot; tamatebako/ruby's SourcePrep is the single owner). A
    # pre-manifest tarball (v0.2.12 and older) is refused by name with
    # exit 132 — never a fallback to the platform convention.
    def mount_root(tarball)
      @mount_root ||= TebakoRuntimeBuilder::MountRoot.new(tarball).read
    end

    # The tarball's override capability (spec 17 §1): the loadpath patch
    # presence, declared by SourcePrep's tebako-mount-root-override
    # manifest — the image layout's grant is emitted only when the
    # source carries it (the same single-owner flow as mount_root).
    def mount_root_override(tarball)
      @mount_root_override ||= TebakoRuntimeBuilder::MountRoot.new(tarball).override?
    end

    def cmake_configure(assets) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity
      (tarball, sha256) = assets[0]
      args = ["cmake",
              "-DCMAKE_BUILD_TYPE=Release",
              "-DRUBY_VER:STRING=#{@ruby_version}",
              "-DRUBY_HASH:STRING=#{sha256}",
              "-DRUBY_TARBALL:STRING=file://#{tarball}",
              "-DRUNTIME_NAME:STRING=#{File.basename(output).sub(/\.exe\z/, "")}",
              "-DDEPS:STRING=#{deps}",
              "-DTEBAKO_VERSION:STRING=#{@tebako_version}",
              "-DLOG_LEVEL:STRING=error",
              "-DFS_MOUNT_POINT:STRING=#{mount_root(tarball)}",
              "-DMOUNT_ROOT_OVERRIDE:BOOL=#{mount_root_override(tarball)}",
              "-DRUBY_CONFIGURE_TRIPLET:STRING=#{configure_triplet}",
              # The reproducibility pins (Platform owns the values —
              # CONFIGURE_CPU_PINS / CONFIGURE_DLD_PINS): the darwin
              # -mcpu floor against the hosted fleet's silicon drift and
              # the bundle-link -Wl,-S against ld's mtime-tainted UUID
              # (tebako-runtime-ruby#390). Empty on unpinned platforms —
              # the CMake side splices only non-empty values.
              "-DRUBY_CPU_PIN:STRING=#{@platform.configure_cpu_pin}",
              "-DRUBY_DLD_PIN:STRING=#{@platform.configure_dld_pin}"]
      if assets.length == 2
        (tarball_p2, sha256_p2) = assets[1]
        args += ["-DRUBY_TARBALL_P2:STRING=file://#{tarball_p2}", "-DRUBY_HASH_P2:STRING=#{sha256_p2}"]
      end
      args << "-DREMOVE_GLIBC_PRIVATE=ON" if @patchelf && @platform.linux_gnu?
      args << "-DTEBAKO_EMBED_IMAGE:BOOL=ON" if @embed_image
      # The v2 link (image era): the Rust tebako-driver + scoped tfs
      # replace the C++ tebako-main driver and the C++ libtfs.
      args << "-DTEBAKO_RUST_DRIVER:BOOL=ON" if rust_driver?
      args += ["-G", @platform.m_files, "-B", output_folder, "-S", File.join(@repo_root, "build")]

      FileUtils.mkdir_p(output_folder)
      TebakoRuntimeBuilder::BuildHelpers.run_with_capture(args, env: @platform.b_env)
    rescue TebakoRuntimeBuilder::Error => e
      # The mount-root refusals (131/132) keep their named exit codes —
      # wrapping them as a generic configure failure would hide the C1
      # contract verdict (spec 18 S49).
      raise if [131, 132].include?(e.error_code)

      raise TebakoRuntimeBuilder::Error.new("'build_runtime' configure step failed: #{e.message}", 103)
    end

    def cmake_build
      args = ["cmake", "--build", output_folder, "--target", "tebako", "--parallel", ncores.to_s]
      TebakoRuntimeBuilder::BuildHelpers.run_with_capture(args, env: @platform.b_env)
    rescue TebakoRuntimeBuilder::Error => e
      raise TebakoRuntimeBuilder::Error.new("'build_runtime' build step failed: #{e.message}", 104)
    end

    def finalize
      FileUtils.mkdir_p(File.dirname(output))
      patchelf = @patchelf && @platform.linux_gnu? ? File.join(deps, "bin", "patchelf") : nil
      TebakoRuntimeBuilder::BuildPasses.finalize(@platform.ostype, ruby_source_dir, output, @ruby_version,
                                                 File.join(deps, "lib"), patchelf)
    end

    # The layout tree the deploy pass assembled (the CMake project's
    # DATA_SRC_DIR) is packed as the standalone image AFTER the executable
    # is finalized: the tree is the exact content the embedded fs.bin was
    # written from, and the deploy pass leaves it in place.
    def pack_image
      TebakoRuntimeBuilder::ImagePackager.new(@platform, tfs: image_tfs)
                                         .package(layout_tree, image_output)
    end

    # The image step's tfs CLI: an explicit --tfs/TEBAKO_TFS wins (a
    # developer testing an unreleased CLI) and resolves fail-closed; the
    # default is the pin-verified fetch of the CLI published with
    # contract.yml's link_unit_release (one product release carries the
    # link unit AND the CLI — the consumed unit proves the CLI exists).
    # Never a PATH lookup (provenance) and never a format fallback —
    # limnifs is the only first-class image (spec 20 §6).
    def image_tfs
      requested = @tfs || ENV.fetch("TEBAKO_TFS", nil)
      return TebakoRuntimeBuilder::TfsTool.resolve_requested(requested, @platform) if requested

      pin = contract.link_unit_release
      if pin.empty?
        raise TebakoRuntimeBuilder::Error.new(
          "no --tfs given and contract.yml pins no link_unit_release (a source-built driver) — " \
          "the env image needs the tfs CLI: pass --tfs PATH to a tfs-cli build", 131
        )
      end
      tfs_tool(pin).fetch
    end

    def tfs_tool(pin)
      @tfs_tool ||= TebakoRuntimeBuilder::TfsTool.new(release: pin, platform: @platform,
                                                      cache_dir: File.join(@prefix, "downloads"))
    end

    def contract
      @contract ||= TebakoRuntimeBuilder::Contract.new(File.join(@repo_root, "contract.yml"))
    end

    # The canonical --build/--host triplet for the ruby configure
    # (Platform::CONFIGURE_TRIPLETS owns the map — the shipped rbconfig's
    # CONFIG["build"]/build_os/archdir pin, never the build host's
    # config.guess). The darwin kernel major FLOWS from contract.yml's
    # macos_deployment_target (Contract#darwin_kernel_major owns the
    # macOS N ↔ darwin N+9 map — the same floor pin the macOS exe's
    # LC_BUILD_VERSION stamps, so the recorded archdir and the recorded
    # floor never disagree).
    def configure_triplet
      @configure_triplet ||=
        if @platform.macos?
          @platform.configure_triplet(darwin_major: contract.darwin_kernel_major)
        else
          @platform.configure_triplet
        end
    end

    # The env image's L1 payload manifest (ImageManifest — spec 03 §1):
    # emitted into the layout tree just before packing so the image
    # carries /__tpkg__/manifest.yaml. The driver's post-mount read is
    # fail-closed (a malformed manifest is a named 65 on every leg), so
    # the class — never this callsite — owns the grammar. assets[0] is the
    # pass-1 tarball pair: its verified sha256 is the image's
    # built_from/source provenance (the msys pass-2 overlay rides the
    # .contract.yaml card). The spawn surface (spec 30 §2) is derived here
    # from the SAME layout tree the packer is about to read, by the single
    # owner (Entrypoints): the declaration can never outrun the bytes.
    def emit_image_manifest(assets)
      (_tarball, sha256) = assets[0]
      entrypoints = TebakoRuntimeBuilder::Entrypoints.new(platform: @platform).declarations(layout_tree)
      path = TebakoRuntimeBuilder::ImageManifest.new(platform: @platform, ruby_version: @ruby_version,
                                                     tebako_version: @tebako_version, patch_set: @release,
                                                     src_sha256: sha256, entrypoints: entrypoints)
                                                .deploy(layout_tree)
      note = @platform.msys? ? " (materialize: /ssl/cert.pem)" : ""
      puts "   ... env image payload manifest: #{path}#{note}"
      puts "   ... provides.entrypoints: #{entrypoints.map { |decl| decl["path"] }.join(", ")}"
    end

    # The spawn-surface read-back gate (spec 30 §2): re-read the PACKED
    # image with the SAME tfs CLI that wrote it and prove both directions —
    # every declared path is a file the image holds, and every /bin entry
    # is declared or one of Entrypoints' explicit exclusions. The declared
    # block must also equal the tree-derived inventory (the emitter and the
    # packer agree), so a manifest drift is caught before upload. A red
    # gate fails the leg; the boot smoke then proves the entry wire runs.
    def read_back_image
      declared = image_manifest_doc.fetch("provides", {}).fetch("entrypoints", [])
      verify_declared_surface!(declared)

      surface = TebakoRuntimeBuilder::Entrypoints.new(platform: @platform)
      surface.verify!(declared: declared, image_entries: image_bin_entries)
      puts "   ... read-back: #{declared.length} declared entrypoint(s) ride the image " \
           "(#{declared.map { |decl| decl["path"] }.join(", ")}); /bin holds no undeclared script"
    end

    # The emitter/packer agreement: the declarations embedded in the image
    # must be the ones the layout tree's bin/ yields (semantic equality —
    # the writer re-renders the manifest from the tpkg model).
    def verify_declared_surface!(declared)
      expected = TebakoRuntimeBuilder::Entrypoints.new(platform: @platform).declarations(layout_tree)
      return if TebakoRuntimeBuilder::Entrypoints.canonical(declared) ==
                TebakoRuntimeBuilder::Entrypoints.canonical(expected)

      raise TebakoRuntimeBuilder::Error.new(
        "the packed image's provides.entrypoints does not match the staged bin inventory: " \
        "declared #{declared.inspect}, staged #{expected.inspect}", 150
      )
    end

    def image_manifest_doc
      @image_manifest_doc ||= begin
        doc = YAML.safe_load(capture_image("cat", image_output, "/__tpkg__/manifest.yaml"))
        unless doc.is_a?(Hash)
          raise TebakoRuntimeBuilder::Error.new(
            "the packed image's /__tpkg__/manifest.yaml did not parse as a map (#{doc.class})", 150
          )
        end
        doc
      end
    end

    # The image's /bin listing as bare entry names. tfs ls prints one
    # absolute VFS path per line; the read-back compares the basenames
    # (declarations are /bin/<file>).
    def image_bin_entries
      capture_image("ls", image_output, "/bin").lines.filter_map do |line|
        entry = line.strip.delete_prefix("/bin/")
        entry.empty? ? nil : entry
      end
    end

    # The tfs CLI invocation shared by the read-back. MSYS2_ARG_CONV_EXCL
    # keeps the msys runtime from rewriting the VFS paths (/__tpkg__/…,
    # /bin) into host paths before the native CLI sees them — inert on
    # POSIX (the sibling factories' rule).
    def capture_image(*args)
      out, err, status = Open3.capture3({ "MSYS2_ARG_CONV_EXCL" => "*" }, image_tfs, *args)
      return out if status.success?

      raise TebakoRuntimeBuilder::Error.new(
        "tfs #{args.join(" ")} on #{image_output} failed (#{status.exitstatus}): #{err.strip}", 150
      )
    end

    # The assembled layout tree (the CMake project's DATA_SRC_DIR), in
    # place after the deploy pass; a missing tree means the deploy pass
    # never ran and an image would pack nothing — refuse by name.
    def layout_tree
      File.join(output_folder, "s").tap do |tree|
        next if File.directory?(tree)

        raise TebakoRuntimeBuilder::Error.new(
          "runtime layout tree #{tree} does not exist (the deploy pass did not assemble it)", 131
        )
      end
    end

    # The store-layout trust marker next to the image (the store: every
    # cached runtime image carries its <image>.sha256): the leading token
    # is the content key the driver's exec-cache segregation (spec 22 §6)
    # and the boot shim's SSL_CERT_FILE composition read. Written at build
    # so a factory tree boots store-faithfully (the boot smoke's
    # TEBAKO_RUNTIME_IMAGE then resolves the same image key the store
    # would give it); never uploaded — the tebako-release gem's uploader
    # rejects the suffix alongside .abi/.contract.yaml.
    def write_image_sidecar
      hex = Digest::SHA256.file(image_output).hexdigest
      File.write("#{image_output}.sha256", "#{hex}  #{File.basename(image_output)}\n")
    end

    # The runtime's own platform string (spec 05 §5's abi line — ruby:
    # `Gem::Platform.local.to_s`, the RbConfig arch with the darwin segment
    # hyphenated) as `<output>.abi`. Native-extension payloads constrain
    # BOTH the version line and this line; the release flow folds it into
    # the manifest entry's additive `abi` key. The darwin spelling is
    # gated against the contract floor before it ships — see
    # assert_abi_floor!.
    # Public so the spec drives the sidecar writers against fixture
    # trees directly (the ImageBuilder deploy-pass precedent).
    public

    def write_abi_sidecar
      tree = File.join(output_folder, "s")
      rbconfig = Dir[File.join(tree, "lib", "ruby", "*", "*", "rbconfig.rb")].first
      unless rbconfig
        raise TebakoRuntimeBuilder::Error.new("no rbconfig.rb under #{tree} — the layout tree is incomplete",
                                              105)
      end

      arch = File.basename(File.dirname(rbconfig))
      abi = arch.gsub(/darwin(\d+)/, 'darwin-\1')
      assert_abi_floor!(abi)
      File.write("#{output.sub(/\.exe\z/, "")}.abi", "#{abi}\n")
    end

    # The ABI derivation gate (spec 00 §10's vocabulary guard): a darwin
    # abi's kernel major must BE the contract floor's major
    # (Contract#darwin_kernel_major owns the macOS N ↔ darwin N+9 map),
    # never the build host's kernel release. Unpinned config.guess baked
    # the macos-15 fleet's darwin-24 into the 0.17.14/0.17.15 archdirs —
    # the drift window that silently broke every darwin-24-pressed
    # native-extension payload when e21ac536's triplet pin restored the
    # floor spelling (the registry's abi segment is resolution truth; a
    # patch-line flip needs an era boundary's treatment). The assertion
    # keys off the archdir the build ACTUALLY shipped, so a leak fails
    # the leg here, before any publish — the publish-time continuity gate
    # (tools/registry_abi_gate.rb) then polices deliberate moves against
    # the previous line.
    def assert_abi_floor!(abi) # rubocop:disable Metrics/MethodLength -- the gate's checks, one per line; splitting scatters the grammar
      match = /\A(?<prefix>.+)-darwin-(?<major>\d+)\z/.match(abi)
      return unless match

      want = contract.darwin_kernel_major
      got = match["major"].to_i
      return if got == want

      raise TebakoRuntimeBuilder::Error.new(
        "the shipped archdir spells '#{abi}' — the abi's darwin kernel major #{got} is not the contract floor's " \
        "#{want} (macos_deployment_target #{contract.macos_deployment_target} ↔ darwin #{want}, " \
        "Contract#darwin_kernel_major). The build host's kernel release leaked into the ABI vocabulary " \
        "(tebako-runtime-ruby#317's floor class; the 0.17.14/0.17.15 darwin-24 drift window) — the leg " \
        "refuses to ship it", 134
      )
    end

    # The leg's toolchain identity, composed by the CI legs via
    # folded into the release manifest entry by the tebako-release gem's
    # uploader (fail-closed there: a package without it is pre-era and
    # refused).
    # mount_root is the SAME flow as -DFS_MOUNT_POINT (the tarball's
    # tebako-mount-root manifest — ONE source, memoized at configure);
    # built_from names the source release and every consumed tarball with
    # its verified sha256 (msys consumes two: pass1 + pass2), the
    # PRE-SIGNING exe digest (the reproducibility anchor the E1/E2 re-run
    # experiment diffs — macOS/windows signing rewrites the exe after this
    # point by design, so the claim is scoped to the pre-signing bytes),
    # and the leg's toolchain identity (TEBAKO_BUILD_TOOLCHAIN_JSON,
    # composed by ci/record-toolchain.sh beside the toolchain it names;
    # the uploader tolerates the additive nested map — it folds
    # built_from verbatim).

    def write_contract_sidecar(assets) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- the card's fields, one line each; splitting scatters the grammar
      unless File.file?(output)
        raise TebakoRuntimeBuilder::Error.new(
          "the runtime executable #{output} does not exist — the finalize pass did not run", 105
        )
      end

      built_from = {
        "release" => @release,
        "sources" => assets.map { |(path, sha256)| { "name" => File.basename(path), "sha256" => sha256 } },
        "exe_sha256_presign" => Digest::SHA256.file(output).hexdigest
      }
      toolchain = toolchain_identity
      built_from["toolchain"] = toolchain if toolchain
      card = CONTRACT_CARD.merge(
        "mount_root" => @mount_root,
        "built_from" => built_from
      )
      File.write("#{output.sub(/\.exe\z/, "")}.contract.yaml", YAML.dump(card))
    end

    private

    # The leg's toolchain identity, composed by the CI legs via
    # ci/record-toolchain.sh. Unset/empty (a local build) omits the key —
    # never a placeholder. Malformed JSON is a named error: the legs set
    # the variable, so a parse failure is a wiring bug, not an absence.
    def toolchain_identity
      json = ENV.fetch("TEBAKO_BUILD_TOOLCHAIN_JSON", nil)
      return nil if json.nil? || json.empty?

      JSON.parse(json)
    rescue JSON::ParserError => e
      raise TebakoRuntimeBuilder::Error.new("TEBAKO_BUILD_TOOLCHAIN_JSON is not valid JSON: #{e.message}", 64)
    end
  end
end
