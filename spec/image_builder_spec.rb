# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "yaml"

# The image-content repair ImageBuilder applies for the ruby 3.4 line:
# backport_bundler_erofs_degradation rewrites the layout tree's bundled
# bundler so ProcessLock degrades to no-lock on the read-only memfs (the
# bundler 2.6.0-2.6.5 gap fixed upstream in 2.6.6). Fixture indentation is
# significant: the backport anchors on the bundled file's exact
# SystemCallError catch-all line.

# SharedHelpers.filesystem_access as bundled by ruby 3.4.0-3.4.2
# (bundler 2.6.2): no Errno::EROFS branch.
BUNDLER_262_SHAPE = <<~'RUBY'
  module Bundler
    module SharedHelpers
      def filesystem_access(path, action = :write, &block)
        yield(path.dup)
      rescue Errno::EACCES => e
        raise unless e.message.include?(path.to_s) || action == :create

        raise PermissionError.new(path, action)
      rescue Errno::EEXIST, Errno::ENOENT
        raise
      rescue SystemCallError => e
        raise GenericSystemCallError.new(e, "There was an error accessing `#{path}`.")
      end
    end
  end
RUBY

# The upstream-fixed shape (bundler >= 2.6.6 / 4.x): EROFS maps to
# ReadOnlyFileSystemError < PermissionError already.
BUNDLER_266_SHAPE = <<~'RUBY'
  module Bundler
    module SharedHelpers
      def filesystem_access(path, action = :write, &block)
        yield(path.dup)
      rescue Errno::EACCES => e
        raise unless e.message.include?(path.to_s) || action == :create

        raise PermissionError.new(path, action)
      rescue Errno::EROFS
        raise ReadOnlyFileSystemError.new(path, action)
      rescue Errno::EEXIST, Errno::ENOENT
        raise
      rescue SystemCallError => e
        raise GenericSystemCallError.new(e, "There was an error accessing `#{path}`.")
      end
    end
  end
RUBY

RSpec.describe TebakoRuntimeBuilder::ImageBuilder do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  def builder_for(ruby_version)
    rv = TebakoRuntimeBuilder::RubyVersion.new(ruby_version)
    platform = TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64")
    described_class.new(platform, rv, File.join(@dir, "stash"), data_src_dir, File.join(@dir, "pre"),
                        File.join(@dir, "out", "fs.bin"), File.join(@dir, "deps", "bin"),
                        mount_point: "/__tfs__", embed: false)
  end

  def data_src_dir
    File.join(@dir, "s")
  end

  # The default-gem install lands bundler's lib files in the stdlib dir;
  # the gems/ dir of a default gem keeps only exe/.
  def write_bundler_helpers(content)
    helpers = File.join(data_src_dir, "lib", "ruby", "3.4.0", "bundler", "shared_helpers.rb")
    FileUtils.mkdir_p(File.dirname(helpers))
    File.write(helpers, content)
    helpers
  end

  def backport(ruby_version)
    builder_for(ruby_version).send(:backport_bundler_erofs_degradation)
  end

  it "inserts the EROFS degradation ahead of the catch-all on the ruby 3.4 line" do
    helpers = write_bundler_helpers(BUNDLER_262_SHAPE)

    backport("3.4.2")

    patched = File.read(helpers)
    expect(patched).to include(described_class::BUNDLER_EROFS_BRANCH)
    branch_at = patched.index(described_class::BUNDLER_EROFS_BRANCH)
    anchor_at = patched.index(described_class::BUNDLER_RESCUE_ANCHOR)
    expect(branch_at + described_class::BUNDLER_EROFS_BRANCH.length).to eq(anchor_at)
  end

  it "also reaches a bundler held fully under the gems dir" do
    helpers = File.join(data_src_dir, "lib", "ruby", "gems", "3.4.0", "gems",
                        "bundler-2.6.2", "lib", "bundler", "shared_helpers.rb")
    FileUtils.mkdir_p(File.dirname(helpers))
    File.write(helpers, BUNDLER_262_SHAPE)

    backport("3.4.2")

    expect(File.read(helpers)).to include(described_class::BUNDLER_EROFS_BRANCH)
  end

  it "keeps the patched file valid Ruby" do
    helpers = write_bundler_helpers(BUNDLER_262_SHAPE)

    backport("3.4.1")

    expect { RubyVM::InstructionSequence.compile(File.read(helpers)) }.not_to raise_error
  end

  it "leaves an already EROFS-tolerant bundler untouched" do
    helpers = write_bundler_helpers(BUNDLER_266_SHAPE)

    backport("3.4.2")

    expect(File.read(helpers)).to eq(BUNDLER_266_SHAPE)
  end

  it "leaves other ruby lines untouched even with the affected bundler shape" do
    helpers = write_bundler_helpers(BUNDLER_262_SHAPE)

    backport("3.3.7")
    backport("4.0.6")

    expect(File.read(helpers)).to eq(BUNDLER_262_SHAPE)
  end

  it "is a no-op when the layout tree carries no bundler" do
    expect { backport("3.4.2") }.not_to raise_error
  end

  # Spec 18 C3/S17: the env image declares itself at /lib/tebako/layout.yaml —
  # the driver reads exactly this file post-mount (missing → era-1 refusal;
  # mount_root ≠ the exe's compiled-in root → exit 78). mount_root flows
  # from the tarball manifest through the deploy pass; the interpreter api
  # line comes from the built ruby version.
  describe "#deploy_layout" do
    def layout_for(ruby_version, mount_point: "/__tfs__", mount_root_override: false, platform: nil)
      rv = TebakoRuntimeBuilder::RubyVersion.new(ruby_version)
      platform ||= TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64")
      described_class.new(platform, rv, File.join(@dir, "stash"), data_src_dir, File.join(@dir, "pre"),
                          File.join(@dir, "out", "fs.bin"), File.join(@dir, "deps", "bin"),
                          mount_point: mount_point, embed: false,
                          mount_root_override: mount_root_override).deploy_layout
      YAML.load_file(File.join(data_src_dir, "lib", "tebako", "layout.yaml"))
    end

    it "writes the era-2 layout declaration into the image tree" do
      expect(layout_for("3.3.7")).to eq(
        "schema" => "layout",
        "schema_version" => 1,
        "era" => 2,
        "image_layout" => 1,
        "mount_root" => "/__tfs__",
        "interpreter_api_version" => "3.3.0"
      )
    end

    it "flows the built tree's ABI spelling into interpreter_api_version (preview +N ABI)" do
      rbconfig = File.join(data_src_dir, "lib", "ruby", "4.1.0+8", "arm64-darwin23", "rbconfig.rb")
      FileUtils.mkdir_p(File.dirname(rbconfig))
      File.write(rbconfig, %(  CONFIG["ruby_version"] = "4.1.0+8"\n))

      layout = layout_for("4.1.0-preview2")
      expect(layout["interpreter_api_version"]).to eq("4.1.0+8")
    end

    it "emits the override grant only for a source declaring the capability (spec 17 §1)" do
      expect(layout_for("4.0.6", mount_point: "A:/t", mount_root_override: true)).to include(
        "mount_root" => "A:/t",
        "mount_root_override" => true,
        "interpreter_api_version" => "4.0.0"
      )
      expect(layout_for("4.0.6", mount_point: "A:/t")).not_to have_key("mount_root_override")
    end

    # The runtime's own PE module basename (schema_minor 3): MSYS builds
    # declare it — flowed from RubyVersion#msys_dll_name, the name's
    # single owner (invariant 10) — so the driver can export
    # TEBAKO_RUNTIME_DLL for the tfs PE closure walk's exclusion (spec 22
    # §2.1). POSIX builds omit the key.
    it "emits runtime_dll for MSYS builds only, flowed from RubyVersion#msys_dll_name" do
      msys = TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64")
      expect(layout_for("3.4.8", platform: msys)).to include(
        "runtime_dll" => "x64-ucrt-ruby340.dll",
        "interpreter_api_version" => "3.4.0"
      )
      expect(layout_for("4.0.6", platform: msys)).to include("runtime_dll" => "x64-ucrt-ruby400.dll")
      arm64 = TebakoRuntimeBuilder::Platform.new("aarch64-mingw-ucrt", "aarch64")
      expect(layout_for("4.0.6", platform: arm64)).to include("runtime_dll" => "aarch64-ucrt-ruby400.dll")
      expect(layout_for("3.4.8")).not_to have_key("runtime_dll")
      expect(layout_for("3.4.8", platform: TebakoRuntimeBuilder::Platform.new("x86_64-linux-musl", "x86_64")))
        .not_to have_key("runtime_dll")
    end
  end

  # Spec 22 §3: when the link unit provides the preload shim, deploy_preload
  # stages it at lib/tebako/ and the layout declares exactly that in-image
  # path (schema_minor 2 — the driver refuses a declaration whose file the
  # image does not hold); an older link unit (no shim) declares nothing.
  describe "#deploy_preload" do
    def rust_libdir(with_shim: true)
      dir = File.join(@dir, "rustlib")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "libtfs_preload.dylib"), "shim") if with_shim
      dir
    end

    def staged_layout(libdir)
      builder = builder_for("3.3.7")
      TebakoRuntimeBuilder::BuildHelpers.with_env("TEBAKO_RUST_LIBDIR" => libdir) do
        builder.deploy_preload
      end
      builder.deploy_layout
      YAML.load_file(File.join(data_src_dir, "lib", "tebako", "layout.yaml"))
    end

    it "stages the shim and declares its in-image path in the layout" do
      layout = staged_layout(rust_libdir)

      expect(File.file?(File.join(data_src_dir, "lib", "tebako", "libtfs_preload.dylib"))).to be(true)
      expect(layout["preload_shim"]).to eq("lib/tebako/libtfs_preload.dylib")
    end

    it "declares nothing when the link unit carries no shim" do
      expect(staged_layout(rust_libdir(with_shim: false))).not_to have_key("preload_shim")
    end

    it "stages nothing and declares nothing when TEBAKO_RUST_LIBDIR is unset" do
      layout = staged_layout(nil)

      expect(layout).not_to have_key("preload_shim")
      expect(File.exist?(File.join(data_src_dir, "lib", "tebako", "libtfs_preload.dylib"))).to be(false)
    end
  end

  # Spec 22 §2.1 (the packed-mn#251 windows 126): the msys deploy stages
  # the toolchain support-DLL set into the image's bin/ so the manifest's
  # library_aliases: declaration (ImageManifest) never lies. POSIX deploys
  # stage nothing — the alias channel is a windows contract.
  describe "#deploy_support_dlls" do
    def fake_prefix(names)
      root = File.join(@dir, "ucrt64")
      FileUtils.mkdir_p(File.join(root, "bin"))
      names.each { |name| File.write(File.join(root, "bin", name), "pe") }
      root
    end

    def builder_with_dlls(platform, prefixes)
      rv = TebakoRuntimeBuilder::RubyVersion.new("3.3.7")
      stager = TebakoRuntimeBuilder::SupportDlls.new(host_id: platform.host_id, prefixes: prefixes)
      described_class.new(platform, rv, File.join(@dir, "stash"), data_src_dir, File.join(@dir, "pre"),
                          File.join(@dir, "out", "fs.bin"), File.join(@dir, "deps", "bin"),
                          mount_point: "A:/t", embed: false,
                          support_dlls: stager)
    end

    it "stages the full set into bin/ on msys" do
      msys = TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64")
      names = TebakoRuntimeBuilder::SupportDlls.names_for("windows-ucrt64")
      prefix = fake_prefix(names)

      builder_with_dlls(msys, [prefix]).deploy_support_dlls

      names.each do |name|
        expect(File.file?(File.join(data_src_dir, "bin", name))).to be(true)
      end
    end

    it "fails closed by name when the toolchain prefix lacks a member" do
      msys = TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64")
      prefix = fake_prefix(%w[libwinpthread-1.dll])

      expect { builder_with_dlls(msys, [prefix]).deploy_support_dlls }
        .to raise_error(TebakoRuntimeBuilder::Error, /libgcc_s_seh-1\.dll/)
    end

    it "stages nothing off msys" do
      posix = TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64")

      builder_with_dlls(posix, []).deploy_support_dlls

      expect(File.exist?(File.join(data_src_dir, "bin", "libwinpthread-1.dll"))).to be(false)
    end
  end

  # Spec 30 §2 (the spawn surface): the interpreter install's bin scripts
  # ride the image and the declarations are derived from what is actually
  # there. A bin/ with no script is a named build error — a ruby runtime
  # without a spawn surface cannot serve `tebako run ruby:<command>`.
  describe "#deploy_entrypoints" do
    def write_bin(name, content = "#!/usr/bin/env ruby\n")
      FileUtils.mkdir_p(File.join(data_src_dir, "bin"))
      File.write(File.join(data_src_dir, "bin", name), content)
    end

    it "answers the declarations of the staged POSIX scripts" do
      %w[gem rake irb].each { |name| write_bin(name) }
      write_bin("ruby", "\x7fELF")

      declarations = builder_for("4.0.6").deploy_entrypoints

      expect(declarations.map { |decl| decl["name"] }).to eq(%w[gem irb rake])
      expect(declarations.map { |decl| decl["path"] }).to eq(%w[/bin/gem /bin/irb /bin/rake])
    end

    it "fails closed by name when bin/ holds no command script" do
      write_bin("ruby", "\x7fELF")

      expect { builder_for("4.0.6").deploy_entrypoints }
        .to raise_error(TebakoRuntimeBuilder::Error, /no command script in bin/)
    end
  end

  # The v1 era deleted every bin script; the spawn surface needs them to
  # ship. The strip still removes the installed interpreter (a second copy
  # nothing compiled against the memfs) and the doc/build trees.
  describe "the deploy strip" do
    it "keeps the bin command scripts and removes only the interpreter" do
      bin = File.join(data_src_dir, "bin")
      FileUtils.mkdir_p([bin, File.join(data_src_dir, "share")])
      File.write(File.join(bin, "gem"), "#!/usr/bin/env ruby\n")
      File.write(File.join(bin, "ruby"), "\x7fELF")

      TebakoRuntimeBuilder::Stripper.strip(TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64"),
                                           data_src_dir)

      expect(File.file?(File.join(bin, "gem"))).to be(true)
      expect(File.exist?(File.join(bin, "ruby"))).to be(false)
      expect(File.exist?(File.join(data_src_dir, "share"))).to be(false)
    end

    # The msys shared build's ABI DLL is <cpu>-ucrt-ruby<ABI>.dll; the
    # arm64 spelling (aarch64-…) must go too — the old x64-only glob left
    # it in the arm64 image (the trr#291 read-back gate named it).
    it "removes the msys ABI DLL in every arch spelling" do
      msys = TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64")
      bin = File.join(data_src_dir, "bin")
      FileUtils.mkdir_p(bin)
      %w[x64-ucrt-ruby400.dll aarch64-ucrt-ruby400.dll].each do |name|
        File.write(File.join(bin, name), "MZ")
      end
      File.write(File.join(bin, "gem.cmd"), "prolog")

      TebakoRuntimeBuilder::Stripper.strip(msys, data_src_dir)

      expect(Dir.children(bin)).to eq(["gem.cmd"])
    end

    # The macOS dsymutil trees (*.bundle.dSYM/ next to each extension
    # bundle) are pure debug companions — they leaked build-host paths
    # into the image and rode every env image's bytes.
    it "removes the dSYM debug-info trees and keeps the bundles" do
      ext = File.join(data_src_dir, "lib", "ruby", "gems", "4.0.0", "extensions",
                      "arm64-darwin", "4.0.0-static", "rbs-4.0.0")
      FileUtils.mkdir_p(File.join(ext, "rbs_extension.bundle.dSYM", "Contents", "Resources"))
      File.write(File.join(ext, "rbs_extension.bundle.dSYM", "Contents", "Resources", "DWARF"), "dwarf")
      File.write(File.join(ext, "rbs_extension.bundle"), "mach-o")

      TebakoRuntimeBuilder::Stripper.strip(TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64"),
                                           data_src_dir)

      expect(Dir.exist?(File.join(ext, "rbs_extension.bundle.dSYM"))).to be(false)
      expect(File.file?(File.join(ext, "rbs_extension.bundle"))).to be(true)
    end

    # The extension-compile build logs are build-time diagnostics nothing
    # reads at runtime — and mkmf's ccXXXXXX.o temp names are random per
    # run (the E4 twin-run image diff, tebako-runtime-ruby#384). The
    # Makefile/extconf.rb shape stays (byte-stable, and not a log).
    it "removes the build logs and keeps the ext sources and makefiles" do
      ext = File.join(data_src_dir, "lib", "ruby", "gems", "4.0.0", "gems", "fiddle-1.1.8", "ext", "fiddle")
      FileUtils.mkdir_p(ext)
      %w[mkmf.log extconf.log config.log].each { |name| File.write(File.join(ext, name), "ccjTzDAj.o") }
      File.write(File.join(ext, "extconf.rb"), "create_makefile")
      File.write(File.join(ext, "Makefile"), "all:")

      TebakoRuntimeBuilder::Stripper.strip(TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64"),
                                           data_src_dir)

      %w[mkmf.log extconf.log config.log].each do |name|
        expect(File.exist?(File.join(ext, name))).to be(false)
      end
      expect(File.file?(File.join(ext, "extconf.rb"))).to be(true)
      expect(File.file?(File.join(ext, "Makefile"))).to be(true)
    end
  end

  # The shipped rbconfig is written against the build host's absolute
  # paths; the scrub canonicalizes the two prefix lines to the mount root
  # and rewrites the inert compile-flag fields' build-tree references to
  # the same, longest root first (the reproducible-build contract). The
  # toolchain provenance outside the build tree (homebrew) stays, and the
  # fields the configure pin owns (CONFIG["build"]/build_os) are never
  # touched.
  describe "#deploy_rbconfig" do
    # The fixture is one realistic shipped rbconfig — heredoc lines and
    # all; splitting it would scatter the shape under test.
    def write_shipped_rbconfig # rubocop:disable Metrics/MethodLength
      dir = File.join(data_src_dir, "lib", "ruby", "4.0.0", "arm64-darwin23")
      FileUtils.mkdir_p(dir)
      path = File.join(dir, "rbconfig.rb")
      File.write(path, <<~RBCONFIG)
        module RbConfig
          TOPDIR = File.dirname(__FILE__).chomp!("/lib/ruby/4.0.0/arm64-darwin23")
          DESTDIR = '' unless defined? DESTDIR
          CONFIG = {}
          CONFIG["prefix"] = (TOPDIR || DESTDIR + "#{data_src_dir}")
          CONFIG["configure_args"] = " '--without-gmp' '--prefix=#{data_src_dir}' 'cflags=-fPIC -I/ws/.build/deps/include -I/ws/build/include' 'LDFLAGS=-L/ws/.build/deps/lib -L/ws/.build/o' '--with-openssl-dir=/opt/homebrew/opt/openssl@3'"
          CONFIG["RUBY_EXEC_PREFIX"] = "#{data_src_dir}"
          CONFIG["build"] = "aarch64-apple-darwin23.1.0"
          CONFIG["CFLAGS"] = "-fPIC -I/ws/.build/deps/include"
          CONFIG["RUST_LIB"] = "/ws/.build/o/libtfs.rlib"
        end
      RBCONFIG
      path
    end

    def scrub!(scrub_roots: ["/ws/.build/deps", "/ws/.build/o", "/ws/build"])
      rv = TebakoRuntimeBuilder::RubyVersion.new("4.0.6")
      platform = TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64")
      described_class.new(platform, rv, File.join(@dir, "stash"), data_src_dir, File.join(@dir, "pre"),
                          File.join(@dir, "out", "fs.bin"), File.join(@dir, "deps", "bin"),
                          mount_point: "/__tfs__", embed: false, scrub_roots: scrub_roots)
                     .deploy_rbconfig
    end

    it "rewrites the two prefix lines to the mount root" do
      path = write_shipped_rbconfig
      scrub!
      contents = File.read(path)
      expect(contents).to include('CONFIG["prefix"] = (TOPDIR || DESTDIR + "/__tfs__")')
      expect(contents).to include('CONFIG["RUBY_EXEC_PREFIX"] = "/__tfs__"')
    end

    it "canonicalizes the flag fields' build-tree paths, longest root first" do
      path = write_shipped_rbconfig
      scrub!
      contents = File.read(path)
      expect(contents).not_to include("/ws/")
      expect(contents).to include("'--prefix=/__tfs__'")
      expect(contents).to include("cflags=-fPIC -I/__tfs__/include -I/__tfs__/include")
      expect(contents).to include('CONFIG["RUST_LIB"] = "/__tfs__/libtfs.rlib"')
    end

    it "keeps toolchain provenance outside the build tree and the configure-pinned fields" do
      path = write_shipped_rbconfig
      scrub!
      contents = File.read(path)
      expect(contents).to include("--with-openssl-dir=/opt/homebrew/opt/openssl@3")
      expect(contents).to include('CONFIG["build"] = "aarch64-apple-darwin23.1.0"')
      expect(contents).to include('TOPDIR = File.dirname(__FILE__).chomp!("/lib/ruby/4.0.0/arm64-darwin23")')
    end

    it "fails closed when the layout tree carries no rbconfig" do
      expect { scrub! }
        .to raise_error(TebakoRuntimeBuilder::Error, /no rbconfig\.rb/)
    end

    it "fails closed when a prefix line is absent" do
      path = write_shipped_rbconfig
      File.write(path, File.read(path).sub(/^ *CONFIG\["prefix"\] = .*$/, ""))

      expect { scrub! }
        .to raise_error(TebakoRuntimeBuilder::Error, /carries no CONFIG\["prefix"\] line/)
    end
  end

  # The shipped gemspecs' writer fingerprint (the E3 finding,
  # tebako-runtime-ruby#384): s.rubygems_version records whichever
  # rubygems wrote the stub — the .gem's packaged-by version or the host
  # setup-ruby's — so it is normalized to the rubygems the image SHIPS,
  # read from the tree's own rubygems.rb (never a hardcode).
  # s.installed_by_version already records the shipped rubygems on both
  # run paths and stays untouched.
  describe "#deploy_gemspecs" do
    def write_shipped_rubygems(version: "4.0.20")
      dir = File.join(data_src_dir, "lib", "ruby", "4.0.0")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "rubygems.rb"), "module Gem\n  VERSION = \"#{version}\"\nend\n")
    end

    def write_gemspec(relative, rubygems_version)
      path = File.join(data_src_dir, "lib", "ruby", "gems", "4.0.0", "specifications", relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, <<~GEMSPEC)
        # stub: rss 0.3.2 ruby lib
        Gem::Specification.new do |s|
          s.name = "rss".freeze
          s.rubygems_version = "#{rubygems_version}".freeze
          s.installed_by_version = "4.0.20".freeze
        end
      GEMSPEC
      path
    end

    it "normalizes every shipped gemspec to the shipped rubygems version" do
      write_shipped_rubygems
      bundled = write_gemspec("rss-0.3.2.gemspec", "3.4.20")
      default = write_gemspec(File.join("default", "json-2.9.1.gemspec"), "4.0.2")

      builder_for("4.0.6").deploy_gemspecs

      [bundled, default].each do |path|
        expect(File.read(path)).to include('s.rubygems_version = "4.0.20".freeze')
      end
      expect(File.read(bundled)).to include('s.installed_by_version = "4.0.20".freeze')
      expect(File.read(bundled)).to include('s.name = "rss".freeze')
    end

    it "leaves a spec already recording the shipped version byte-identical" do
      write_shipped_rubygems
      spec = write_gemspec("rss-0.3.2.gemspec", "4.0.20")
      before = File.read(spec)

      builder_for("4.0.6").deploy_gemspecs

      expect(File.read(spec)).to eq(before)
    end

    it "fails closed when the layout tree carries no gemspecs" do
      write_shipped_rubygems

      expect { builder_for("4.0.6").deploy_gemspecs }
        .to raise_error(TebakoRuntimeBuilder::Error, /no \*\.gemspec/)
    end

    it "fails closed when the shipped rubygems version cannot be read" do
      write_gemspec("rss-0.3.2.gemspec", "3.4.20")

      expect { builder_for("4.0.6").deploy_gemspecs }
        .to raise_error(TebakoRuntimeBuilder::Error, /exactly one rubygems\.rb/)
    end
  end
end
