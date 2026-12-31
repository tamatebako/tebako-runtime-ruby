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

require "fileutils"
require "open3"
require "rbconfig"

module TebakoRuntimeBuilder
  # The wasi runtime pair build (tamatebako/tebako#1309,
  # tebako-runtime-ruby#509) — the wasm32-wasip1 leg's own form.
  #
  # The pair is TWO artifacts (spec 03 §3, spec 17 §1a): the interpreter
  # MODULE (the patched ruby cross-built by the wasi-sdk toolchain, its
  # main.c hook calling into the Rust tebako-driver compiled for
  # wasm32-wasip1) and its ENV IMAGE (the same limnifs .tfs the native
  # legs publish, packed from the installed layout tree by the tfs CLI —
  # the driver mounts it whole at the runtime root, TEBAKO_RUNTIME_IMAGE).
  #
  # The leg subclasses the native Builder for the shared tail — the layout
  # declaration, the L1 manifest, the image pack/read-back and the three
  # sidecars — and replaces the CMake configure/build stages with the
  # wasi cross build:
  #
  #   extract   the patched source tree (scenario asset
  #             tfs-ruby-<v>-src-wasm32-wasip1.tar.gz)
  #   shim      the generated tebako_main C TU (the wasm sibling of the
  #             CMake project's TEBAKO_MAIN_SHIM: the driver's tebako_main
  #             is not a C export) archived as libtebako-fs.a
  #   configure ruby's own wasi port (wasm/README.md) with the wasi-sdk
  #             clang, binaryen wasm-opt and a SAME-version baseruby
  #   mainlibs  the @TEBAKO_MLIBS@ / config.status MAINLIBS substitution
  #             (configure's wasi libs + the shim + the wasm link unit's
  #             libtebako_driver.a — the Rust driver/tfs objects for
  #             wasm32-wasip1, LimniFS-only, no native closure)
  #   make      the module link runs wasm-opt --asyncify (POSTLINK)
  #   install   make install into the layout tree (prefix = the layout tree)
  #   deploy    the same deploy passes the native legs run (rbconfig scrub
  #             to the mount root, entrypoints, layout declaration, the L1
  #             manifest, the stripper) — without the host-exec toolchain
  #             probe the wasm module cannot answer
  #
  # The wasm link unit is SOURCE-STAGED: the product publishes no wasm
  # link-unit tarball (Platform::LINK_UNIT_PIDS carries no wasi row), so
  # the CI leg stages libtebako_driver.a + include/ by building
  # tebako-driver for wasm32-wasip1 (ci/link-unit-wasi.sh) and hands it
  # over in the same TEBAKO_RUST_LIBDIR the native legs use. The wasm
  # staticlib carries the tfs C ABI (tebako_fs_*) its own dependency
  # compiles in, so there is no separate libtfs.a and no closure/*.a
  # (LimniFS-only, no C-backed backends, no crypto).
  class WasiBuilder < Builder # rubocop:disable Metrics/ClassLength -- the wasi build's stages, one short method each
    # The extension set the wasm interpreter links statically
    # (--with-static-linked-ext): ruby.wasm's curated default ext list
    # minus the three that need a cross-built C library — psych
    # (libyaml), zlib and openssl — which the proof build excluded to
    # keep host pkg-config from leaking into the cross build. The
    # rest are self-contained C or pure ruby.
    WASI_EXTENSIONS = %w[
      cgi/escape continuation coverage date digest/bubblebabble digest digest/md5 digest/rmd160 digest/sha1
      digest/sha2 etc fcntl json json/generator json/parser objspace pathname rbconfig/sizeof ripper stringio
      strscan monitor
    ].freeze

    # ruby's wasm port is compiled with a 16 MiB stack (wasm/README.md:
    # "you may need to increase the maximum size of stack" — the
    # interpreter's deep recursion overflows the default 1 MiB).
    STACK_SIZE = 16_777_216

    # The generated main shim's template (build/resources).
    MAIN_SHIM_TEMPLATE = File.join("build", "resources", "tebako-wasi-main.c.in")

    # The baseruby failure class (a misconfigured build env, like the
    # malformed SOURCE_DATE_EPOCH).
    BASERUBY_CODE = 64

    def initialize(repo_root:, ruby_version:, tebako_version:, prefix:, output: nil, jobs: nil, # rubocop:disable Metrics/ParameterLists
                   release: SourceFetcher::DEFAULT_RELEASE, mirror: nil, image: true, tfs: nil)
      super(repo_root: repo_root, ruby_version: ruby_version, tebako_version: tebako_version, prefix: prefix,
            output: output, jobs: jobs, release: release, mirror: mirror, image: image, tfs: tfs,
            platform: TebakoRuntimeBuilder::Platform.new("wasm32-wasip1", "wasm32"))
      # The build HOST (the runner that compiles the pair): the wasi
      # target is portable, so the host is what the toolchain pin and
      # the tfs CLI resolve against.
      @host_platform = TebakoRuntimeBuilder::Platform.new
    end

    def run_stages # rubocop:disable Metrics/MethodLength,Metrics/AbcSize -- the build's ordered stages, one call per line
      check_image_shape!
      assets = fetcher.fetch_assets(@ruby_version, @platform)
      @tarball = assets[0][0]
      puts "-- Building tebako wasi runtime pair for ruby #{@ruby_version} " \
           "(tebako #{@tebako_version}, #{@platform.host_id}, " \
           "#{assets.map { |path,| File.basename(path) }.join(" + ")})"
      @toolchain = wasi_toolchain.install
      extract_source(@tarball)
      write_main_shim(@tarball)
      configure
      substitute_mainlibs!
      build_ruby
      point_rbconfig_at(layout_tree_path)
      install_layout
      point_rbconfig_at(mount_root(@tarball))
      finalize_module
      deploy_layout_tree
      emit_image_manifest(assets)
      pack_image
      write_image_sidecar
      read_back_image
      write_abi_sidecar
      write_contract_sidecar(assets)
      @output
    end

    # Public so the specs drive the sidecar/abi writer directly (the
    # native Builder precedent).
    #
    # The abi line (spec 05 §5: ruby's Gem::Platform.local.to_s): the
    # wasm archdir is wasm32-wasip1 and RubyGems' platform parser maps
    # the wasi os segment to "wasi" (lib/rubygems/platform.rb:
    # `when /wasi/ then ["wasi", nil]`), so the runtime's own platform
    # string is wasm32-wasi — the same spelling as the spec 03 §3 triplet.
    def write_abi_sidecar # rubocop:disable Metrics/MethodLength -- the two named refusals + the write
      rbconfig = Dir[File.join(layout_tree, "lib", "ruby", "*", "*", "rbconfig.rb")].first
      unless rbconfig
        raise TebakoRuntimeBuilder::Error.new("no rbconfig.rb under #{layout_tree} — the layout tree is incomplete",
                                              105)
      end

      arch = File.basename(File.dirname(rbconfig))
      unless arch.start_with?("wasm32")
        raise TebakoRuntimeBuilder::Error.new(
          "the wasi layout tree's archdir spells '#{arch}' (expected wasm32-…): the tree was not built " \
          "for wasm32-wasip1", 134
        )
      end
      File.write("#{output}.abi", "#{arch.sub(/wasi[^-\z]*\z/, "wasi")}\n")
    end

    def output_folder
      File.join(wasi_root, "o")
    end

    # The layout tree path (Builder#layout_tree adds the existence gate
    # the deploy stages need; the configure's --prefix and the install
    # target name it before it exists).
    def layout_tree_path
      File.join(output_folder, "s")
    end

    def ruby_source_dir
      File.join(wasi_root, "src", "_ruby_#{@ruby_version}")
    end

    def build_dir
      File.join(wasi_root, "build", "_ruby_#{@ruby_version}")
    end

    def gen_dir
      File.join(wasi_root, "gen")
    end

    def shim_archive
      File.join(gen_dir, "libtebako-fs.a")
    end

    private

    def wasi_root
      File.join(@prefix, "wasi")
    end

    def ncores
      @jobs || @host_platform.ncores
    end

    def wasi_toolchain
      @wasi_toolchain ||= TebakoRuntimeBuilder::WasiToolchain.new(
        cache_dir: File.join(@prefix, "downloads"), host_platform: @host_platform
      )
    end

    # The wasm link unit (the Rust driver + tfs for wasm32-wasip1). The
    # product publishes no wasm link-unit tarball, so this is the staged
    # source build (ci/link-unit-wasi.sh) in the TEBAKO_RUST_LIBDIR the
    # native legs also use.
    def rust_libdir
      dir = ENV.fetch("TEBAKO_RUST_LIBDIR", nil)
      dir&.tr("\\", "/") unless dir.to_s.empty?
    end

    def driver_archive # rubocop:disable Metrics/MethodLength -- the two named refusals + the lookup
      dir = rust_libdir
      if dir.nil?
        raise TebakoRuntimeBuilder::Error.new(
          "the wasi runtime pair needs the wasm link unit — set TEBAKO_RUST_LIBDIR to the staged " \
          "wasm32-wasip1 link unit (libtebako_driver.a + include/)", 112
        )
      end

      path = File.join(dir, "libtebako_driver.a")
      unless File.file?(path)
        raise TebakoRuntimeBuilder::Error.new(
          "missing wasm link input: #{path} — stage the wasm32-wasip1 link unit (ci/link-unit-wasi.sh)", 112
        )
      end
      path
    end

    def link_unit_include
      File.join(rust_libdir, "include")
    end

    # The image step's tfs CLI is a HOST tool (the wasm pair is built on a
    # linux-gnu or macos runner): resolve it for the host platform, never
    # the wasi artifact platform (which publishes no CLI).
    def image_tfs # rubocop:disable Metrics/MethodLength -- the resolution ladder
      requested = @tfs || ENV.fetch("TEBAKO_TFS", nil)
      return TebakoRuntimeBuilder::TfsTool.resolve_requested(requested, @host_platform) if requested

      pin = contract.link_unit_release
      if pin.empty?
        raise TebakoRuntimeBuilder::Error.new(
          "no --tfs given and contract.yml pins no link_unit_release (a source-built driver) — " \
          "the env image needs the tfs CLI: pass --tfs PATH to a tfs-cli build", 131
        )
      end
      @tfs_tool ||= TebakoRuntimeBuilder::TfsTool.new(release: pin, platform: @host_platform,
                                                      cache_dir: File.join(@prefix, "downloads"))
      @tfs_tool.fetch
    end

    # Ruby's wasm cross build needs a baseruby of the SAME version
    # (wasm/README.md): the configure refuses any other. RUBY_BASERUBY
    # names it explicitly; the ruby running this builder and a PATH ruby
    # are the fallbacks, each accepted only when it answers the target
    # version.
    public

    def baseruby # rubocop:disable Metrics/MethodLength -- the resolution ladder + the named refusal
      @baseruby ||= begin
        candidates = [ENV.fetch("RUBY_BASERUBY", nil), RbConfig.ruby, which("ruby")].compact.reject(&:empty?).uniq
        found = candidates.find { |path| File.executable?(path) && ruby_version_of(path) == @ruby_version }
        if found.nil?
          raise TebakoRuntimeBuilder::Error.new(
            "no baseruby #{@ruby_version} found: ruby's wasm cross build requires a baseruby of the SAME version " \
            "(wasm/README.md) — tried #{candidates.join(", ")}; set RUBY_BASERUBY to a ruby #{@ruby_version} binary",
            BASERUBY_CODE
          )
        end
        found
      end
    end

    def which(name)
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        candidate = File.join(dir, name)
        return candidate if File.file?(candidate) && File.executable?(candidate)
      end
      nil
    end

    def ruby_version_of(path)
      out, st = Open3.capture2e({ "RUBYOPT" => nil }, path, "-e", "print RUBY_VERSION")
      st.success? ? out.strip : nil
    rescue StandardError
      nil
    end

    private

    # The wasm source tree out of the scenario tarball (the top directory
    # is tfs-ruby-<v>-src; the build lives in this prefix at a fixed name).
    def extract_source(tarball) # rubocop:disable Metrics/AbcSize -- the listing, extract, rename
      puts "-- Extracting the wasm32-wasip1 source tree"
      FileUtils.rm_rf(ruby_source_dir)
      FileUtils.mkdir_p(File.dirname(ruby_source_dir))
      listing = TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["tar", "-tzf", tarball])
      top = listing.lines.map(&:strip).find { |line| !line.empty? }.split("/").first
      raise TebakoRuntimeBuilder::Error.new("#{tarball} lists no entries — not a source tarball", 130) unless top

      TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["tar", "-xzf", tarball, "-C", File.dirname(ruby_source_dir)])
      extracted = File.join(File.dirname(ruby_source_dir), top)
      FileUtils.mv(extracted, ruby_source_dir) if extracted != ruby_source_dir
    end

    # The generated tebako_main shim (the wasm sibling of the CMake
    # project's TEBAKO_MAIN_SHIM): the driver's tebako_main is not a C
    # export, so the patched main.c's tebako_main() is this TU's. Compiled
    # with the SDK clang and archived as libtebako-fs.a (the native
    # archive's name).
    def write_main_shim(tarball) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- generate, compile, archive
      puts "-- Generating the tebako_main shim (mount root #{mount_root(tarball)})"
      FileUtils.mkdir_p(gen_dir)
      template = File.read(File.join(@repo_root, MAIN_SHIM_TEMPLATE))
      source = File.join(gen_dir, "tebako-wasi-main.c")
      object = File.join(gen_dir, "tebako-wasi-main.o")
      File.write(source, template.gsub("@FS_MOUNT_POINT@", mount_root(tarball)))
      FileUtils.rm_f([object, shim_archive])
      TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
        [@toolchain.clang, "--target=#{@platform.configure_triplet}", "-O2", "-c", source, "-o", object],
        env: @toolchain.env
      )
      TebakoRuntimeBuilder::BuildHelpers.run_with_capture([@toolchain.llvm_ar, "rcs", shim_archive, object])
      shim_archive
    end

    # Ruby's wasi cross configure (wasm/README.md's recipe, the proof
    # build's working flags): a host triplet of wasm32-wasip1, the
    # static-linked curated ext set, the same-version baseruby, the
    # 16 MiB stack link flag, the wasi-libc ac_cv overrides (fchmod/chmod
    # answer ENOTSUP at runtime; realpath breaks require under some wasi
    # shims; dlopen is absent), and the two header roots the patched tree
    # includes (the factory's tebako/tebako-main.h and the link unit's
    # tebako/fs/c_api.h).
    def configure # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- the flag list, one per line
      puts "-- Configuring ruby #{@ruby_version} for #{@platform.configure_triplet}"
      FileUtils.rm_rf(build_dir)
      FileUtils.mkdir_p(build_dir)
      args = [
        "--host=#{@platform.configure_triplet}",
        "--with-static-linked-ext",
        "--with-baseruby=#{baseruby}",
        "--with-ext=#{WASI_EXTENSIONS.join(",")}",
        "--disable-install-doc",
        "--prefix=#{layout_tree_path}",
        "ac_cv_func_dlopen=no",
        "ac_cv_func_fchmod=no",
        "ac_cv_func_chmod=no",
        "ac_cv_func_realpath=no",
        "LDFLAGS=-Xlinker -zstack-size=#{STACK_SIZE}",
        "CPPFLAGS=-I#{File.join(@repo_root, "build", "include")} -I#{link_unit_include}"
      ]
      Dir.chdir(build_dir) do
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
          [File.join(ruby_source_dir, "configure")] + args, env: @toolchain.env
        )
      end
    rescue TebakoRuntimeBuilder::Error => e
      raise TebakoRuntimeBuilder::Error.new("'build_runtime' wasi configure step failed: #{e.message}", 103)
    end

    # The MAINLIBS substitution (the native BuildPasses.prepare +
    # postconfigure pair, in the wasi form): the patched template carries
    # the @TEBAKO_MLIBS@ placeholder configure cannot fill, and the
    # generated config.status carries configure's own wasi MAINLIBS
    # (-lm -lwasi-emulated-… from the wasi configure branch). The value is
    # configure's set + the generated shim archive + the wasm link unit's
    # libtebako_driver.a. Public so the spec drives the substitution
    # against a fixture build tree.
    public

    def substitute_mainlibs!
      configured = configured_mainlibs
      mlibs = [configured, shim_archive, driver_archive].reject { |part| part.nil? || part.empty? }.join(" ")
      puts "-- Substituting MAINLIBS (#{mlibs})"
      substitute_config_status_mainlibs!(mlibs)
      substitute_makefile_mlibs!(File.join(build_dir, "Makefile"), mlibs)
      substitute_makefile_mlibs!(File.join(ruby_source_dir, "template", "Makefile.in"), mlibs)
      @wasi_mainlibs = mlibs
    end

    private

    def configured_mainlibs
      status = File.join(build_dir, "config.status")
      line = File.read(status)[/^S\["MAINLIBS"\]=(.*)$/, 1]
      if line.nil?
        raise TebakoRuntimeBuilder::Error.new(
          "config.status carries no S[\"MAINLIBS\"] line — the wasi configure did not complete", 107
        )
      end
      line.strip.delete_prefix('"').delete_suffix('"').strip
    end

    def substitute_config_status_mainlibs!(mlibs)
      status = File.join(build_dir, "config.status")
      contents = File.read(status)
      subst = %(S["MAINLIBS"]="#{mlibs}")
      replaced = contents.sub!(/^S\["MAINLIBS"\]=.*$/) { subst }
      if replaced.nil? && !contents.include?(subst)
        raise TebakoRuntimeBuilder::Error.new("no config.status MAINLIBS line matched — the substitution did not land",
                                              107)
      end
      File.write(status, contents)
    end

    # The patched tree's template carries the placeholder; a tree without
    # it is not a tebako pre-patched source (the native prepare's named
    # refusal, 130).
    def substitute_makefile_mlibs!(path, mlibs) # rubocop:disable Metrics/MethodLength -- the two named refusals + the write
      unless File.file?(path)
        raise TebakoRuntimeBuilder::Error.new("Could not patch #{path} because it does not exist.", 107)
      end

      contents = File.read(path)
      unless contents.include?(BuildPasses::TEBAKO_MLIBS_PLACEHOLDER)
        raise TebakoRuntimeBuilder::Error.new(
          "#{path} carries no #{BuildPasses::TEBAKO_MLIBS_PLACEHOLDER} placeholder -- this is not a tebako " \
          "pre-patched ruby source tree (expected tfs-ruby-<version>-src-wasm32-wasip1 from tamatebako/ruby releases)",
          130
        )
      end

      File.write(path, contents.gsub(BuildPasses::TEBAKO_MLIBS_PLACEHOLDER, mlibs))
    end

    # GNU make: linux's `make` IS GNU make; macOS ships BSD make as
    # `make` (3.81) and GNU make as `gmake` (ruby's wasm port requires
    # GNU make).
    def gnu_make
      return "make" if @host_platform.linux?

      gmake = which("gmake")
      return gmake if gmake

      raise TebakoRuntimeBuilder::Error.new(
        "the wasi runtime pair build needs GNU make (gmake) on #{@host_platform.host_id}", 112
      )
    end

    def build_ruby
      puts "-- Building ruby #{@ruby_version} for wasm32-wasip1 (#{ncores} job(s))"
      Dir.chdir(build_dir) do
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture([gnu_make, "-j#{ncores}"], env: @toolchain.env)
      end
    rescue TebakoRuntimeBuilder::Error => e
      raise TebakoRuntimeBuilder::Error.new("'build_runtime' wasi build step failed: #{e.message}", 104)
    end

    # The pre-patched tool/mkconfig.rb bakes the memfs mount point into
    # the generated rbconfig.rb (ENV["TEBAKO_MOUNT_ROOT"] || '/__tfs__'),
    # which would send 'make install' into /__tfs__ on the HOST (EROFS) —
    # the native BuildPasses.toolchain pass's rewrite: point the generated
    # rbconfig.rb (a build artifact, not the patched source) at the layout
    # tree for the install, then force verconf.h/loadpath.o to regenerate
    # from it (their make chain keys on the .rbconfig.time stamp, unchanged
    # here — mkconfig.rb is NOT re-run). Like the native finalize pass, the
    # build-tree rbconfig is flipped BACK to the mount root before the
    # final link: loadpath.o is compiled from that rbconfig, and a module
    # linked while it names the layout tree boots with a load path that
    # exists nowhere at run time (the first ci build: `-e:1:in 'require':
    # cannot load such file -- json`). The shipped rbconfig is later
    # scrubbed to the mount root by the deploy pass (deploy_rbconfig), the
    # native shape.
    public

    def point_rbconfig_at(prefix) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- the two rewrites + the rebuild
      rbconfig = File.join(build_dir, "rbconfig.rb")
      unless File.file?(rbconfig)
        raise TebakoRuntimeBuilder::Error.new("Could not rewrite #{rbconfig} because it does not exist.", 107)
      end

      contents = File.read(rbconfig)
      {
        'CONFIG["prefix"]' => %(  CONFIG["prefix"] = (TOPDIR || DESTDIR + "#{prefix}")),
        'CONFIG["RUBY_EXEC_PREFIX"]' => %(  CONFIG["RUBY_EXEC_PREFIX"] = "#{prefix}")
      }.each do |key, line|
        replaced = contents.gsub!(/^ *#{Regexp.escape(key)} = .*$/) { line }
        raise TebakoRuntimeBuilder::Error.new("#{rbconfig} carries no #{key} line to rewrite", 130) unless replaced
      end
      File.write(rbconfig, contents)
      %w[verconf.h loadpath.o loadpath.obj].each { |name| FileUtils.rm_f(File.join(build_dir, name)) }
      Dir.chdir(build_dir) do
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture([gnu_make, "-j1"], env: @toolchain.env)
      end
    end

    private

    # make install with DESTDIR= empties the cross-install destdir ruby's
    # wasi configure seeds from --with-destdir; the prefix is the layout
    # tree itself, so the install lands there directly (the native
    # toolchain pass's shape).
    def install_layout # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- clear, install, assert
      puts "-- Installing the wasm32-wasip1 runtime layout into #{layout_tree_path}"
      FileUtils.rm_rf(layout_tree_path)
      FileUtils.mkdir_p(layout_tree_path)
      Dir.chdir(build_dir) do
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
          [gnu_make, "install", "-j1", "DESTDIR="], env: @toolchain.env
        )
      end
      return if File.directory?(File.join(layout_tree_path, "lib", "ruby"))

      raise TebakoRuntimeBuilder::Error.new(
        "make install left no lib/ruby under #{layout_tree_path} — the runtime layout did not land", 131
      )
    end

    # The linked interpreter module (the wasm link product, already
    # asyncified by POSTLINK's wasm-opt run) becomes the runtime artifact.
    def finalize_module # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- the named refusal + the copy
      built = File.join(build_dir, "ruby")
      unless File.file?(built)
        raise TebakoRuntimeBuilder::Error.new(
          "the ruby build left no wasm module at #{built} — the link did not run", 105
        )
      end

      FileUtils.mkdir_p(File.dirname(output))
      FileUtils.rm_f(output)
      FileUtils.cp(built, output)
      FileUtils.chmod(0o755, output)
      puts "   ... runtime module #{output} (#{File.size(output)} bytes)"
    end

    # The shared deploy passes (ImageBuilder's, driven directly: the
    # native deploy() also runs the host-exec toolchain probe, which a
    # wasm module cannot answer on the build host).
    def deploy_layout_tree
      puts "-- Running the wasi layout deploy"
      deploy_stub
      builder = image_builder
      builder.deploy_entrypoints
      builder.deploy_layout
      builder.deploy_rbconfig
      builder.deploy_gemspecs
      TebakoRuntimeBuilder::Stripper.strip(@platform, layout_tree)
    end

    # The /local/stub.rb entry the layout carries (ImageBuilder#deploy_stub
    # is private; the copy is the same three lines and the same named
    # refusal).
    def deploy_stub
      puts "   ... collecting stub.rb from #{stub_dir}"
      local = File.join(layout_tree, "local")
      FileUtils.mkdir_p(local)
      FileUtils.cp_r(File.join(stub_dir, "."), local)
      return if File.exist?(File.join(local, "stub.rb"))

      raise TebakoRuntimeBuilder::Error.new("Entry point stub.rb does not exist or is not accessible", 106)
    end

    def image_builder
      @image_builder ||= TebakoRuntimeBuilder::ImageBuilder.new(
        @platform, TebakoRuntimeBuilder::RubyVersion.new(@ruby_version),
        layout_tree_path, layout_tree_path, output_folder, File.join(output_folder, "fs.bin"),
        File.join(@prefix, "deps", "bin"),
        mount_point: mount_root(@tarball),
        embed: false,
        mount_root_override: mount_root_override(@tarball),
        scrub_roots: [wasi_root, File.join(@repo_root, "build")]
      )
    end

    # The generated stub the layout carries at /local/stub.rb (the CMake
    # project's configure_file of resources/stub.rb.in).
    # The wasi toolchain pins ride the contract sidecar's built_from.toolchain
    # beside the CI-composed host identity: the wasi-sdk/binaryen release is
    # part of what produced these bytes and the host identity's cc/rustc
    # fields do not name it.
    def toolchain_identity
      wasi = { "wasi_sdk" => TebakoRuntimeBuilder::WasiToolchain::WASI_SDK_VERSION,
               "binaryen" => TebakoRuntimeBuilder::WasiToolchain::BINARYEN_VERSION }
      host = super
      host.nil? ? wasi : host.merge(wasi)
    end

    def stub_dir
      dir = File.join(gen_dir, "local")
      FileUtils.mkdir_p(dir)
      template = File.read(File.join(@repo_root, "build", "resources", "stub.rb.in"))
      stub = template.gsub("@TEBAKO_VERSION@", @tebako_version)
                     .gsub("@RUNTIME_NAME@", File.basename(output).sub(/\.exe\z/, ""))
      File.write(File.join(dir, "stub.rb"), stub)
      dir
    end
  end
end
