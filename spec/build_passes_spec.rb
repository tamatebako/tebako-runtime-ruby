# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"

RSpec.describe TebakoRuntimeBuilder::BuildPasses do
  let(:root) { Dir.mktmpdir }
  let(:ruby_src) { File.join(root, "src") }
  let(:deps_lib_dir) { File.join(root, "deps", "lib") }

  before do
    FileUtils.mkdir_p(File.join(ruby_src, "template"))
    FileUtils.mkdir_p(deps_lib_dir)
  end

  after do
    FileUtils.remove_entry(root)
  end

  # An msys ruby source tree fixture carrying the anchors the prepare
  # hot-patches act on — dir.c: the glob hint; io.c: the fd_is_text block
  # (both audited ABSENT from the v0.2.26 released source at the #114
  # windows boot smoke, so the hot-patches stay); plus the shared-build
  # set (issue 40): the mkexports rule in cygwin/GNUmakefile.in, the
  # pipe-string mkexports.rb (the 3.3-line spelling), and the miniruby
  # recipe in template/Makefile.in. (The dln.c dlmap extraction hot-patch
  # IS retired at the v0.2.26 pin: tamatebako/ruby's dln_c_dlmap_msys
  # routes through tebako_fs_dlmap2file and the tebako@main link unit —
  # tebako#414 — owns the extraction + A:-join sanitize.)
  def write_msys_source_fixtures(dir) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
    glob = TebakoRuntimeBuilder::BuildPasses::MSYS_GLOB_OPENDIR_ANCHOR
    fd_text = TebakoRuntimeBuilder::BuildPasses::MSYS_FD_IS_TEXT_ANCHOR
    File.write(File.join(dir, "dir.c"), "#{glob}\n")
    File.write(File.join(dir, "io.c"), "tfs_close\n#{fd_text}\n")
    FileUtils.mkdir_p(File.join(dir, "cygwin"))
    File.write(File.join(dir, "cygwin", "GNUmakefile.in"),
               "rule-a\n#{TebakoRuntimeBuilder::BuildPasses::MSYS_DLL_EXPORTS_ANCHOR}rule-b\n" \
               "ruby$(EXEEXT):\n" \
               "\t  $(WINMAINOBJ) $(EXTOBJS) $(LIBRUBYARG) -Wl,--start-group $(MAINLIBS) " \
               "-Wl,--end-group -o $@  # tebako patched\n")
    FileUtils.mkdir_p(File.join(dir, "win32"))
    File.write(File.join(dir, "win32", "mkexports.rb"),
               "#{TebakoRuntimeBuilder::BuildPasses::MSYS_MKEXPORTS_FOREACH_ANCHORS.last}\n")
    miniruby_recipe = TebakoRuntimeBuilder::BuildPasses::MSYS_MINIRUBY_LIBS_ANCHOR
    File.write(File.join(dir, "template", "Makefile.in"),
               "MAINLIBS = @MAINLIBS@\n" \
               "ruby$(EXEEXT):\n" \
               "\t\t$(Q) $(PURIFY) $(CC) $(EXE_LDFLAGS) $(XLDFLAGS) $(MAINOBJ) $(EXTOBJS) $(LIBRUBYARG) " \
               "-Wl,--start-group $(MAINLIBS) $(LIBS) $(EXTLIBS) -Wl,--end-group $(OUTFLAG)$@ # tebako patched\n" \
               "miniruby$(EXEEXT):\n" \
               "\t$(Q) $(PURIFY) $(CC) $(EXE_LDFLAGS) $(XLDFLAGS) #{miniruby_recipe} $(OUTFLAG)$@\n")
    # The provider-path ext/openssl tree (ruby 3.4.10+/4.0): the OpenSSL 4.x
    # compatibility hot-patch recognises the gem version and skips the tree.
    FileUtils.mkdir_p(File.join(dir, "ext", "openssl", "lib", "openssl"))
    File.write(File.join(dir, "ext", "openssl", "lib", "openssl", "version.rb"),
               "module OpenSSL\n  VERSION = \"3.3.3\"\nend\n")
    File.write(File.join(dir, "ext", "openssl", "ossl_pkey.c"),
               "/* provider path */\nEVP_PKEY_new_raw_private_key_ex\n")
  end

  # The pre-OpenSSL-4 openssl gem tree (ruby 3.4.1-3.4.9 gem 3.3.0/3.3.1;
  # ruby 4.0.0-4.0.5 gem 4.0.0).
  def write_old_openssl_gem_fixture(dir, version: "3.3.1")
    FileUtils.mkdir_p(File.join(dir, "ext", "openssl", "lib", "openssl"))
    File.write(File.join(dir, "ext", "openssl", "lib", "openssl", "version.rb"),
               "module OpenSSL\n  VERSION = \"#{version}\"\nend\n")
    File.write(File.join(dir, "ext", "openssl", "ossl_pkey.c"), "old line\nmiddle\nthird old line\n")
    File.write(File.join(dir, "ext", "openssl", "ossl_asn1.c"),
               "old asn1 line\nmiddle asn1\nthird old asn1 line\n")
  end

  # A libtfs.a the DLL export fragment derives from (issue 40): one defined
  # tebako_* function, one data symbol (nm runs for real, as on the legs).
  def write_libtfs_fixture(dir)
    FileUtils.mkdir_p(dir)
    src = File.join(dir, "fixture.c")
    obj = File.join(dir, "fixture.o")
    File.write(src, "int tebako_fs_mount(void) { return 0; }\nint tebako_fs_state;\n")
    TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["cc", "-c", src, "-o", obj])
    TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["ar", "rcs", File.join(dir, "libtfs.a"), obj])
  end

  # A toolchain cc shim for the gnu/musl prepare examples: answers the
  # `-print-file-name=libffi.a` query the static-libffi staging makes with
  # a fixture archive (or with the bare name, as a real compiler does when
  # the library is absent); every other invocation delegates to the real
  # cc so the toolchain stub still compiles for real.
  def write_cc_shim(dir, with_libffi: true) # rubocop:disable Metrics/MethodLength
    archive = File.join(dir, "fixture-libffi.a")
    File.binwrite(archive, "fixture-static-libffi") if with_libffi
    shim = File.join(dir, "cc-shim")
    File.write(shim, <<~SHIM)
      #!/bin/sh
      if [ "$1" = "-print-file-name=libffi.a" ]; then
        echo "#{with_libffi ? archive : "libffi.a"}"
        exit 0
      fi
      exec cc "$@"
    SHIM
    FileUtils.chmod(0o755, shim)
    shim
  end

  describe ".prepare" do
    let(:cc_shim) { write_cc_shim(root) }

    before do
      File.write(File.join(ruby_src, "template", "Makefile.in"),
                 "SOLIBS = @SOLIBS@\nMAINLIBS = @TEBAKO_MLIBS@\nARCHMINIOBJS = @MINIOBJS@\n")
    end

    it "substitutes @TEBAKO_MLIBS@ and builds the toolchain stub library" do
      described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)

      makefile_in = File.read(File.join(ruby_src, "template", "Makefile.in"))
      expect(makefile_in).not_to include("@TEBAKO_MLIBS@")
      expect(makefile_in).to include("MAINLIBS = -Wl,--start-group -Wl,--whole-archive -l:libtebako-fs.a")

      stub = File.join(deps_lib_dir, "libtebako-fs.a")
      expect(File.file?(stub)).to be(true)
      symbols, = Open3.capture2e("nm", "-g", stub)
      # Mach-O prefixes C symbols with an underscore; ELF does not (this
      # spec runs on the linux-gnu compute as well as macOS).
      prefix = RUBY_PLATFORM.include?("darwin") ? "_" : ""
      %w[tebako_main tebako_mount_point tebako_is_running_miniruby tebako_original_pwd].each do |symbol|
        expect(symbols).to include("#{prefix}#{symbol}")
      end
    end

    it "stages the toolchain's static libffi archive into the deps lib dir (spec 22)" do
      # ruby 4.0's fiddle is a bundled gem (no longer an in-tree ext the
      # exe's -l:libffi.a absorbs), and its extconf links the toolchain's
      # SHARED libffi -- DT_NEEDED libffi.so.N, a host-library dependency
      # the audience rule forbids (the gnu boot smoke runs on the
      # ubuntu-24.04 host, which has no libffi.so.7). RUBY_L_FLAGS puts
      # the deps lib dir first on every ext link line, so the staged
      # archive wins over the shared one and fiddle.so embeds libffi.
      described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)
      expect(File.binread(File.join(deps_lib_dir, "libffi.a"))).to eq("fixture-static-libffi")
    end

    it "stages no libffi on musl (alpine's libffi.a is non-PIC; the musl runtime is host-dynamic by design)" do
      # The alpine smoke container carries libffi.so.8, masking the shared
      # link; embedding the archive instead fails the fiddle.so link
      # (R_X86_64_PC32 against ffi_type_sint32). The musl runtime already
      # requires a musl host userland of the right generation (PT_INTERP
      # ld-musl, the documented musl >= 1.2.3 / alpine >= 3.17 symbol
      # floor, TODO.v2-1/11) -- its libffi rides that same documented
      # host dynamism until a PIC static libffi deps-build is decided.
      described_class.prepare("x86_64-linux-musl", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)
      expect(File.file?(File.join(deps_lib_dir, "libffi.a"))).to be(false)
    end

    it "fails loudly when the toolchain carries no static libffi" do
      bare_shim = write_cc_shim(root, with_libffi: false)
      expect { described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", bare_shim) }
        .to raise_error(TebakoRuntimeBuilder::Error, /no static libffi/)
    end

    it "stages no libffi on msys (the shared DLL absorbs it via the SOLIBS substitution)" do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      expect(File.file?(File.join(deps_lib_dir, "libffi.a"))).to be(false)
    end

    it "pins configure ahead of configure.ac (the recheck would wipe postconfigure's substitution)" do
      # Tarball extraction skews mtimes; a newer configure.ac makes the
      # first make re-autoconf and re-run config.status --recheck,
      # reverting config.status to stock MAINLIBS (the 0.16.3-era 4.0.x
      # extconf probe failures).
      configure = File.join(ruby_src, "configure")
      configure_ac = File.join(ruby_src, "configure.ac")
      File.write(configure, "#!/bin/sh\n")
      File.write(configure_ac, "AC_INIT\n")
      past = Time.now - 3600
      FileUtils.touch(configure, mtime: past)
      FileUtils.touch(configure_ac, mtime: past + 60) # the skew: .ac newer
      described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)
      expect(File.mtime(configure)).to be > File.mtime(configure_ac)
    end

    it "pins an existing config.status ahead of its prereqs (the msys pass-2 overlay re-skews them)" do
      config_status = File.join(ruby_src, "config.status")
      File.write(config_status, "S[\"MAINLIBS\"]=\"-Wl,--start-group\"\n")
      File.write(File.join(ruby_src, "configure"), "#!/bin/sh\n")
      past = Time.now - 3600
      FileUtils.touch(config_status, mtime: past)
      described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)
      expect(File.mtime(config_status)).to be > past
      expect(File.read(config_status)).to include("start-group") # content untouched
    end

    it "fails loudly when the placeholder is absent (not a pre-patched tree)" do
      File.write(File.join(ruby_src, "template", "Makefile.in"), "MAINLIBS = @MAINLIBS@\n")
      expect { described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /not a tebako pre-patched ruby source tree/)
    end

    it "is idempotent across rebuild re-runs (substitutes from the .tebako-orig copy)" do
      described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)
      expect do
        described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", cc_shim)
      end.not_to raise_error
      makefile_in = File.read(File.join(ruby_src, "template", "Makefile.in"))
      expect(makefile_in).to include("MAINLIBS = -Wl,--start-group")
    end

    it "fails when template/Makefile.in does not exist" do
      FileUtils.rm(File.join(ruby_src, "template", "Makefile.in"))
      expect { described_class.prepare("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7", "/__tfs__", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /does not exist/)
    end

    it "skips the @TEBAKO_MLIBS@ substitution on msys (MAINLIBS comes via config.status there)" do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
      expect do
        described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      end.not_to raise_error
      makefile_in = File.read(File.join(ruby_src, "template", "Makefile.in"))
      expect(makefile_in).to include("MAINLIBS = @MAINLIBS@")
      expect(makefile_in).not_to include("@TEBAKO_MLIBS@")
      expect(File.file?(File.join(deps_lib_dir, "libtebako-fs.a"))).to be(true)
    end
  end

  describe ".prepare msys shared build (issue 40)" do
    before do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
    end

    it "writes the DLL export fragment from the libtfs archive (functions bare, data marked)" do
      fragment = File.read(File.join(ruby_src, "tebako-dll-exports.def"))
      expect(fragment).to include("tebako_fs_mount\n")
      expect(fragment).to include("tebako_fs_state DATA\n")
    end

    it "appends the fragment to the mkexports rule in cygwin/GNUmakefile.in" do
      gnu_makefile_in = File.read(File.join(ruby_src, "cygwin", "GNUmakefile.in"))
      expect(gnu_makefile_in).to include("cat tebako-dll-exports.def >> $@ # tebako patched (issue 40)")
    end

    it "moves LIBRUBYARG inside the exe link's --start-group (the fs TU binds the driver exports)" do
      gnu_makefile_in = File.read(File.join(ruby_src, "cygwin", "GNUmakefile.in"))
      expect(gnu_makefile_in).to include("-Wl,--start-group $(LIBRUBYARG) $(MAINLIBS) -Wl,--end-group")
      expect(gnu_makefile_in).not_to include("$(LIBRUBYARG) -Wl,--start-group $(MAINLIBS)")
      # the rule the build actually uses (template/Makefile.in) too
      makefile_in = File.read(File.join(ruby_src, "template", "Makefile.in"))
      expect(makefile_in).to include("-Wl,--start-group $(LIBRUBYARG) $(MAINLIBS)")
      expect(makefile_in).not_to include("$(LIBRUBYARG) -Wl,--start-group $(MAINLIBS)")
    end

    it "rewrites mkexports.rb's pipe-string IO.foreach as array-form IO.popen (ruby 4 baseruby)" do
      mkexports = File.read(File.join(ruby_src, "win32", "mkexports.rb"))
      expect(mkexports).to include("IO.popen([*self.class.nm, *%w[--extern-only --defined-only], *objs]) do |f|")
      expect(mkexports).to include("      f.each(&block)\n    end\n")
      expect(mkexports).not_to include("IO.foreach(")
    end

    it "rewrites the abbreviated nm-option spelling too (the 3.1/3.2 lines)" do
      File.write(File.join(ruby_src, "win32", "mkexports.rb"),
                 "#{described_class::MSYS_MKEXPORTS_FOREACH_ANCHORS.first}\n")
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.2.7", "A:/t", "cc")
      mkexports = File.read(File.join(ruby_src, "win32", "mkexports.rb"))
      expect(mkexports).to include("IO.popen([*self.class.nm,")
      expect(mkexports).not_to include("IO.foreach(")
    end

    it "leaves an already array-form mkexports.rb (3.2.10+/3.3.11+/3.4/4.0) untouched" do
      File.write(File.join(ruby_src, "win32", "mkexports.rb"),
                 "    IO.popen([*self.class.nm, *%w[--extern-only --defined-only], *objs]) do |f|\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.12", "A:/t", "cc") }
        .not_to raise_error
      expect(File.read(File.join(ruby_src, "win32", "mkexports.rb"))).not_to include("# tebako patched")
    end

    it "fails loudly when the mkexports pipe-foreach anchor drifted" do
      File.write(File.join(ruby_src, "win32", "mkexports.rb"), "no pipe foreach here\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /mkexports pipe-foreach anchor/)
    end

    it "links miniruby with the full static TEBAKO_MINILIBS in template/Makefile.in" do
      makefile_in = File.read(File.join(ruby_src, "template", "Makefile.in"))
      expect(makefile_in).to include("$(NORMALMAINOBJ) $(MINIOBJS) $(COMMONOBJS) $(TEBAKO_MINILIBS)")
      expect(makefile_in.scan(/^TEBAKO_MINILIBS = /).length).to eq(1)
      expect(makefile_in).to include("-l:libtfs.a")
      expect(makefile_in).to include("-l:libtebako-fs.a")
    end

    it "is idempotent across the msys pass-2 overlay prepare re-run" do
      expect do
        described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      end.not_to raise_error
      gnu_makefile_in = File.read(File.join(ruby_src, "cygwin", "GNUmakefile.in"))
      expect(gnu_makefile_in.scan("tebako-dll-exports.def").length).to eq(1)
      makefile_in = File.read(File.join(ruby_src, "template", "Makefile.in"))
      expect(makefile_in.scan(/^TEBAKO_MINILIBS = /).length).to eq(1)
      mkexports = File.read(File.join(ruby_src, "win32", "mkexports.rb"))
      expect(mkexports.scan("IO.popen([*self.class.nm,").length).to eq(1)
    end

    it "fails loudly when the mkexports anchor drifted" do
      File.write(File.join(ruby_src, "cygwin", "GNUmakefile.in"), "no mkexports rule here\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /mkexports rule anchor/)
    end

    it "fails loudly when the miniruby recipe anchor drifted" do
      File.write(File.join(ruby_src, "template", "Makefile.in"),
                 "$(LIBRUBYARG) -Wl,--start-group $(MAINLIBS)\nno miniruby recipe here\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /miniruby recipe anchor/)
    end

    it "fails loudly when the libtfs archive defines no tebako_* symbols" do
      FileUtils.rm(File.join(deps_lib_dir, "libtfs.a"))
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, %r{no libtfs/driver archive to derive the DLL export fragment})
    end

    it "merges the scoped libtfs.a AND libtebako_driver.a surfaces in the fragment (the v2 link)" do
      Dir.mktmpdir do |link_unit|
        FileUtils.cp(File.join(deps_lib_dir, "libtfs.a"), File.join(link_unit, "libtfs.a"))
        FileUtils.mkdir_p(File.join(link_unit, "closure"))
        FileUtils.touch(File.join(link_unit, "closure", "libfmt.a"))
        src = File.join(link_unit, "driver.c")
        obj = File.join(link_unit, "driver.o")
        File.write(src, "int tebako_driver_boot(void) { return 0; }\nint tebako_main(void) { return 0; }\n")
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["cc", "-c", src, "-o", obj])
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
          ["ar", "rcs", File.join(link_unit, "libtebako_driver.a"), obj]
        )
        prev = ENV.fetch("TEBAKO_RUST_LIBDIR", nil)
        ENV["TEBAKO_RUST_LIBDIR"] = link_unit
        begin
          described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
        ensure
          prev.nil? ? ENV.delete("TEBAKO_RUST_LIBDIR") : ENV["TEBAKO_RUST_LIBDIR"] = prev
        end
        names = File.read(File.join(ruby_src, "tebako-dll-exports.def")).lines.map(&:strip)
        expect(names).to include("tebako_fs_mount")
        expect(names).to include("tebako_driver_boot")
        # the exe's own entry stays out of the DLL exports (the fs TU shim
        # wins the exe's tebako_main reference; the driver's member is DLL-internal)
        expect(names).not_to include("tebako_main")
        # the v2 stub keeps ONLY tebako_main: every other stub symbol
        # duplicates a definition the import library or the driver archive
        # already has (the ld multiple-definition class on the windows legs)
        symbols, = Open3.capture2e("nm", "-g", File.join(deps_lib_dir, "libtebako-fs.a"))
        expect(symbols).to include("tebako_main")
        expect(symbols).not_to include("tebako_original_pwd")
        expect(symbols).not_to include("tebako_is_running_miniruby")
        expect(symbols).not_to include("tebako_mount_point")
      end
    end

    it "rebuilds a marker-carrying archive losslessly across DUPLICATE member names (the v2.8.24 unit)" do
      # The arscope-merged unit converges vendored deps onto the same
      # member names (error.cpp.obj, xxhash.c.obj, ...) -- `ar x` would
      # silently overwrite them onto one another, so the strip walks the
      # ar format itself. Fixture: one tebako_* member (the fragment
      # keeps deriving), one member carrying export-marker bytes (a
      # .drectve lookalike in a C string -- the objcopy dump then fails
      # and the member is left untouched), and two members sharing one
      # name. The shim objcopy stands in for a COFF-less toolchain.
      Dir.mktmpdir do |link_unit|
        FileUtils.mkdir_p(File.join(link_unit, "closure"))
        FileUtils.touch(File.join(link_unit, "closure", "libfmt.a"))
        FileUtils.cp(File.join(deps_lib_dir, "libtfs.a"), File.join(link_unit, "libtfs.a"))
        Dir.mktmpdir do |objs|
          marker_src = File.join(objs, "marker.c")
          File.write(marker_src, "char fixture_hint[] = \"-export:\\\"fixture_marker\\\"\";\n")
          dup_src = File.join(objs, "dup.c")
          File.write(dup_src, "int dup_one(void) { return 1; }\n")
          dup2_src = File.join(objs, "dup2.c")
          File.write(dup2_src, "int dup_two(void) { return 2; }\n")
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["cc", "-c", marker_src, "-o", File.join(objs, "marker.o")]
          )
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["cc", "-c", dup_src, "-o", File.join(objs, "dup.o")])
          FileUtils.mkdir_p(File.join(objs, "second"))
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["cc", "-c", dup2_src, "-o", File.join(objs, "second", "dup.o")]
          )
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["ar", "rcs", File.join(link_unit, "libtfs.a"), File.join(objs, "marker.o")]
          )
          # quick-append: `ar r` would replace the first dup.o with the
          # second (name-keyed); q appends without the duplicate check,
          # the arscope-merged unit's duplicate-member shape
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["ar", "q", File.join(link_unit, "libtfs.a"), File.join(objs, "dup.o"),
             File.join(objs, "second", "dup.o")]
          )
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["ranlib", File.join(link_unit, "libtfs.a")])
        end
        src = File.join(link_unit, "driver.c")
        obj = File.join(link_unit, "driver.o")
        File.write(src, "int tebako_driver_boot(void) { return 0; }\nint tebako_main(void) { return 0; }\n")
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["cc", "-c", src, "-o", obj])
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
          ["ar", "rcs", File.join(link_unit, "libtebako_driver.a"), obj]
        )
        shim_dir = File.join(link_unit, "shim")
        FileUtils.mkdir_p(shim_dir)
        File.write(File.join(shim_dir, "llvm-objcopy"), "#!/bin/sh\nexit 1\n")
        FileUtils.chmod(0o755, File.join(shim_dir, "llvm-objcopy"))
        prev_libdir = ENV.fetch("TEBAKO_RUST_LIBDIR", nil)
        prev_path = ENV.fetch("PATH")
        ENV["TEBAKO_RUST_LIBDIR"] = link_unit
        ENV["PATH"] = "#{shim_dir}:#{prev_path}"
        begin
          described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
        ensure
          prev_libdir.nil? ? ENV.delete("TEBAKO_RUST_LIBDIR") : ENV["TEBAKO_RUST_LIBDIR"] = prev_libdir
          ENV["PATH"] = prev_path
        end
        listing, = Open3.capture2e("ar", "t", File.join(link_unit, "libtfs.a"))
        members = listing.lines.map(&:strip).reject { |name| name.start_with?("__.SYMDEF") }
        expect(members.length).to eq(4)
        expect(members).to include("dup.o", "dup~2.o")
        symbols, = Open3.capture2e("nm", "-g", File.join(link_unit, "libtfs.a"))
        expect(symbols).to include("tebako_fs_mount")
        expect(symbols).to include("dup_one")
        expect(symbols).to include("dup_two")
        names = File.read(File.join(ruby_src, "tebako-dll-exports.def")).lines.map(&:strip)
        expect(names).to include("tebako_fs_mount")
      end
    end
  end

  describe ".filter_drectve_exports" do
    it "strips every -export directive and preserves the other .drectve directives" do
      contents = ' -export:"aws_lc_0_45_0_jent_version" -defaultlib:ucrt ' \
                 '-export:"aws_lc_0_45_0_jent_entropy_init" -entry:mainCRTStartup '
      expect(described_class.filter_drectve_exports(contents)).to eq("-defaultlib:ucrt -entry:mainCRTStartup")
    end

    it "strips the bare (unquoted) clang spelling too -- the aarch64 unit's jent member" do
      contents = " -export:aws_lc_0_45_0_jent_version -export:aws_lc_0_45_0_jent_read_entropy " \
                 "-exclude-symbols:aws_lc_0_45_0_jent_ "
      expect(described_class.filter_drectve_exports(contents)).to eq("-exclude-symbols:aws_lc_0_45_0_jent_")
    end

    it "strips the MSVC-spelling /EXPORT: directives too" do
      contents = " /EXPORT:aws_lc_0_45_0_jent_version /EXPORT:aws_lc_0_45_0_jent_init=data -defaultlib:ucrt "
      expect(described_class.filter_drectve_exports(contents)).to eq("-defaultlib:ucrt")
    end

    it "reduces a pure-dllexport section to empty (the sanitizer removes the section then)" do
      contents = ' -export:"aws_lc_0_45_0_jent_version" -export:"aws_lc_0_45_0_jent_read_entropy" '
      expect(described_class.filter_drectve_exports(contents)).to eq("")
    end

    it "leaves a section with no export directives untouched" do
      expect(described_class.filter_drectve_exports(" -defaultlib:ucrt -entry:mainCRTStartup "))
        .to eq("-defaultlib:ucrt -entry:mainCRTStartup")
    end
  end

  describe ".finalize msys shared build (issue 40)" do
    # The finalize-time strip: a cache-restored tree skips prepare (the
    # strip's other home), yet the finalize relink still consumes the
    # staged link-unit archives — a pristine (re)staging there is the
    # aws-lc jent DLL-link failure (the v2.8.24 windows legs). The strip
    # must fire at the consumption point. Same fixture shape as the
    # prepare-time rebuild example (marker bytes + duplicate member
    # names, the shim objcopy standing in for the COFF-less dev
    # toolchain): the observable is the lossless rebuild (dup~2.o),
    # which only the finalize-time strip can have driven.
    it "strips the staged link-unit archives before the relink (the warm-cache path)" do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
      File.write(File.join(ruby_src, "rbconfig.rb"),
                 "  CONFIG[\"prefix\"] = (TOPDIR || DESTDIR + \"/pkg\")\n  " \
                 "CONFIG[\"RUBY_EXEC_PREFIX\"] = \"/pkg\"\n")
      platform = TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt")
      dll_name = TebakoRuntimeBuilder::RubyVersion.new("3.3.7").msys_dll_name(platform.host_id)
      FileUtils.touch(File.join(ruby_src, dll_name))
      FileUtils.touch(File.join(ruby_src, "ruby.exe"))

      Dir.mktmpdir do |link_unit|
        FileUtils.cp(File.join(deps_lib_dir, "libtfs.a"), File.join(link_unit, "libtfs.a"))
        Dir.mktmpdir do |objs|
          File.write(File.join(objs, "marker.c"), "char fixture_hint[] = \"-export:\\\"fixture_marker\\\"\";\n")
          File.write(File.join(objs, "dup.c"), "int dup_one(void) { return 1; }\n")
          File.write(File.join(objs, "dup2.c"), "int dup_two(void) { return 2; }\n")
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["cc", "-c", File.join(objs, "marker.c"), "-o", File.join(objs, "marker.o")]
          )
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["cc", "-c", File.join(objs, "dup.c"), "-o", File.join(objs, "dup.o")]
          )
          FileUtils.mkdir_p(File.join(objs, "second"))
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["cc", "-c", File.join(objs, "dup2.c"), "-o", File.join(objs, "second", "dup.o")]
          )
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            ["ar", "q", File.join(link_unit, "libtfs.a"), File.join(objs, "marker.o"),
             File.join(objs, "dup.o"), File.join(objs, "second", "dup.o")]
          )
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["ranlib", File.join(link_unit, "libtfs.a")])
        end
        src = File.join(link_unit, "driver.c")
        File.write(src, "int tebako_driver_boot(void) { return 0; }\n")
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["cc", "-c", src, "-o", File.join(link_unit, "driver.o")])
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
          ["ar", "rcs", File.join(link_unit, "libtebako_driver.a"), File.join(link_unit, "driver.o")]
        )
        shim_dir = File.join(link_unit, "shim")
        FileUtils.mkdir_p(shim_dir)
        File.write(File.join(shim_dir, "llvm-objcopy"), "#!/bin/sh\nexit 1\n")
        File.write(File.join(shim_dir, "make"), "#!/bin/sh\nexit 0\n")
        File.write(File.join(shim_dir, "strip"), "#!/bin/sh\nexit 0\n")
        FileUtils.chmod(0o755, [File.join(shim_dir, "llvm-objcopy"), File.join(shim_dir, "make"),
                                File.join(shim_dir, "strip")])
        prev_libdir = ENV.fetch("TEBAKO_RUST_LIBDIR", nil)
        prev_path = ENV.fetch("PATH")
        ENV["TEBAKO_RUST_LIBDIR"] = link_unit
        ENV["PATH"] = "#{shim_dir}:#{prev_path}"
        begin
          described_class.finalize("x64-mingw-ucrt", ruby_src, File.join(root, "out", "runtime.exe"),
                                   "3.3.7", deps_lib_dir)
        ensure
          prev_libdir.nil? ? ENV.delete("TEBAKO_RUST_LIBDIR") : ENV["TEBAKO_RUST_LIBDIR"] = prev_libdir
          ENV["PATH"] = prev_path
        end
        listing, = Open3.capture2e("ar", "t", File.join(link_unit, "libtfs.a"))
        members = listing.lines.map(&:strip).reject { |name| name.start_with?("__.SYMDEF") }
        expect(members).to include("dup.o", "dup~2.o")
        symbols, = Open3.capture2e("nm", "-g", File.join(link_unit, "libtfs.a"))
        expect(symbols).to include("tebako_fs_mount")
        expect(symbols).to include("dup_one")
        expect(symbols).to include("dup_two")
      end
    end
  end

  describe ".prepare msys dir.c glob_opendir guard" do
    let(:dir_c) { File.join(ruby_src, "dir.c") }
    let(:anchor) { "        if ((capacity = dirp->nfiles) > 0) {" }

    before do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
    end

    it "guards the nfiles capacity hint against libtfs dir handles" do
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")

      contents = File.read(dir_c)
      expect(contents).to include("!tebako_fs_dir_is_embedded((tebako_dir_t) dirp) /* tebako patch */ && " \
                                  "(capacity = dirp->nfiles) > 0")
      expect(contents.scan("dirp->nfiles").length).to eq(1)
    end

    it "is idempotent across the msys pass-2 overlay prepare re-run" do
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      expect do
        described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      end.not_to raise_error
      expect(File.read(dir_c).scan("dirp->nfiles").length).to eq(1)
    end

    it "fails loudly when the anchor is absent (the pre-patched tree changed)" do
      File.write(dir_c, "#ifdef _WIN32\n        if ((capacity = 16) > 0) {\n#endif\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /capacity-hint anchor/)
    end

    it "fails when dir.c does not exist" do
      FileUtils.rm(dir_c)
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /does not exist/)
    end
  end

  # The darwin-arm64 bigdecimal codegen pin (tebako-runtime-ruby#390,
  # llvm/llvm-project#245566): Apple clang 16's loop vectorizer re-rolls
  # equal-cost SIMD choices on bigdecimal.c per invocation, drifting the
  # shipped macos-arm64 image bytes between identical builds. prepare pins
  # the ext's codegen (-fno-vectorize via the extconf.rb $CFLAGS append,
  # ahead of create_makefile) on macos-arm64 only.
  describe ".apply_codegen_pins! (darwin-arm64 bigdecimal pin, #390)" do
    let(:bundled_rel) { File.join(".bundle", "gems", "bigdecimal-4.0.1", "ext", "bigdecimal", "extconf.rb") }
    let(:intree_rel) { File.join("ext", "bigdecimal", "extconf.rb") }
    let(:darwin_arm64) { TebakoRuntimeBuilder::Platform.new("darwin23", "arm64") }
    let(:extconf_body) do
      <<~RUBY
        # frozen_string_literal: false
        require 'mkmf'
        have_header("float.h")
        create_makefile('bigdecimal') {|mf|
          mf << "BIGDECIMAL_RB = $(srcdir)/lib/bigdecimal.rb\\n"
        }
      RUBY
    end

    def write_bigdecimal_extconf(rel_path, body)
      path = File.join(ruby_src, rel_path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
      path
    end

    it "appends -fno-vectorize to $CFLAGS ahead of create_makefile (the bundled-gem layout, ruby 3.4+)" do
      extconf = write_bigdecimal_extconf(bundled_rel, extconf_body)
      described_class.apply_codegen_pins!(darwin_arm64, ruby_src)

      contents = File.read(extconf)
      expect(contents).to include('$CFLAGS << " -fno-vectorize"')
      expect(contents.index('$CFLAGS << " -fno-vectorize"')).to be < contents.index("create_makefile('bigdecimal')")
      expect(contents).to include("tebako-runtime-ruby#390")
    end

    it "pins the in-tree ext layout (the ruby 3.3 line)" do
      extconf = write_bigdecimal_extconf(intree_rel, extconf_body)
      described_class.apply_codegen_pins!(darwin_arm64, ruby_src)

      expect(File.read(extconf)).to include('$CFLAGS << " -fno-vectorize"')
    end

    it "is idempotent across a prepare re-run" do
      extconf = write_bigdecimal_extconf(bundled_rel, extconf_body)
      described_class.apply_codegen_pins!(darwin_arm64, ruby_src)
      expect { described_class.apply_codegen_pins!(darwin_arm64, ruby_src) }.not_to raise_error
      expect(File.read(extconf).scan('$CFLAGS << " -fno-vectorize"').length).to eq(1)
    end

    it "fails loudly when no bigdecimal extconf.rb exists (the roll's layout changed)" do
      expect { described_class.apply_codegen_pins!(darwin_arm64, ruby_src) }
        .to raise_error(TebakoRuntimeBuilder::Error, /exactly one bigdecimal extconf\.rb/)
    end

    it "fails loudly when both layouts exist (the roll's layout changed)" do
      write_bigdecimal_extconf(bundled_rel, extconf_body)
      write_bigdecimal_extconf(intree_rel, extconf_body)
      expect { described_class.apply_codegen_pins!(darwin_arm64, ruby_src) }
        .to raise_error(TebakoRuntimeBuilder::Error, /exactly one bigdecimal extconf\.rb/)
    end

    it "fails loudly when the create_makefile anchor moved (bigdecimal's extconf.rb changed)" do
      write_bigdecimal_extconf(bundled_rel, "require 'mkmf'\nhave_header(\"float.h\")\n")
      expect { described_class.apply_codegen_pins!(darwin_arm64, ruby_src) }
        .to raise_error(TebakoRuntimeBuilder::Error, /anchor/)
    end

    it "leaves every other platform's tree untouched" do
      extconf = write_bigdecimal_extconf(bundled_rel, extconf_body)
      described_class.apply_codegen_pins!(TebakoRuntimeBuilder::Platform.new("darwin23", "x86_64"), ruby_src)
      described_class.apply_codegen_pins!(TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu", "x86_64"), ruby_src)
      described_class.apply_codegen_pins!(TebakoRuntimeBuilder::Platform.new("aarch64-linux-musl", "aarch64"), ruby_src)
      expect(File.read(extconf)).to eq(extconf_body)
    end
  end

  describe ".prepare msys io.c fd_is_text dispatch" do
    let(:io_c) { File.join(ruby_src, "io.c") }

    before do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
    end

    it "dispatches rb_w32_fd_is_text through tebako_fd_is_embedded" do
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")

      contents = File.read(io_c)
      expect(contents).to include("tfs_fd_is_text")
      expect(contents).to include("#define rb_w32_fd_is_text(...) tfs_fd_is_text(__VA_ARGS__)")
    end

    it "is idempotent across the msys pass-2 overlay prepare re-run" do
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      expect do
        described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc")
      end.not_to raise_error
      expect(File.read(io_c).scan("tfs_fd_is_text").length).to be >= 2
    end

    it "fails loudly when the anchor is absent but the shim block is present" do
      File.write(io_c, "tfs_close\n#define rb_w32_close(...) tfs_close(__VA_ARGS__)\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /fd dispatch macro anchor/)
    end

    it "passes a tree without the io.c shim block through untouched" do
      File.write(io_c, "/* no shims here */\n")
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .not_to raise_error
      expect(File.read(io_c)).not_to include("tfs_fd_is_text")
    end

    it "fails when io.c does not exist" do
      FileUtils.rm(io_c)
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /does not exist/)
    end
  end

  describe ".prepare msys openssl gem OpenSSL 4.x compatibility patch" do
    let(:mini_patch) do
      path = File.join(root, "mini.patch")
      File.write(path, <<~PATCH)
        --- a/ext/openssl/ossl_pkey.c\t2026-01-01
        +++ b/ext/openssl/ossl_pkey.c\t2026-01-01
        @@ -1,1 +1,2 @@
         old line
        +EVP_PKEY_new_raw_private_key_ex
        @@ -3,1 +3,1 @@
        -third old line
        +third new line
      PATCH
      path
    end
    let(:ossl_pkey_c) { File.join(ruby_src, "ext", "openssl", "ossl_pkey.c") }

    before do
      write_msys_source_fixtures(ruby_src)
      write_libtfs_fixture(deps_lib_dir)
    end

    it "parses the shipped patch resources into their openssl gem source sets" do
      compat = described_class.send(:parse_unified_patch,
                                    File.read(described_class::MSYS_OPENSSL4_COMPAT_PATCH))
      expect(compat.keys).to include("ext/openssl/ossl_pkey.c", "ext/openssl/ossl_asn1.c",
                                     "ext/openssl/extconf.rb")
      expect(compat.size).to be >= 25

      compat40 = described_class.send(:parse_unified_patch,
                                      File.read(described_class::MSYS_OPENSSL40_COMPAT_PATCH))
      expect(compat40.keys).to include("ext/openssl/ossl_asn1.c", "ext/openssl/ossl_ssl.c",
                                       "ext/openssl/extconf.rb")
      expect(compat40.size).to be >= 21
      [compat, compat40].each do |patches|
        expect(patches.values).to all(satisfy { |hunks| !hunks.empty? })
      end
    end

    it "applies the 4.0.0 kit's patch and is idempotent" do
      mini40_patch = File.join(root, "mini40.patch")
      File.write(mini40_patch, <<~PATCH)
        --- a/ext/openssl/ossl_asn1.c\t2026-01-01
        +++ b/ext/openssl/ossl_asn1.c\t2026-01-01
        @@ -1,1 +1,2 @@
         old asn1 line
        +    if (!ASN1_BIT_STRING_set1(bstr, (uint8_t *)RSTRING_PTR(obj),
        @@ -3,1 +3,1 @@
        -third old asn1 line
        +third new asn1 line
      PATCH
      write_old_openssl_gem_fixture(ruby_src, version: "4.0.0")
      described_class.send(:hotfix_msys_openssl4!, ruby_src, mini40_patch)
      asn1_c = File.join(ruby_src, "ext", "openssl", "ossl_asn1.c")
      expect(File.read(asn1_c)).to include("ASN1_BIT_STRING_set1(bstr")
      expect(File.read(asn1_c)).to include("third new asn1 line")
      expect(File.read(File.join(ruby_src, "ext", "openssl", "ossl_pkey.c")))
        .to eq("old line\nmiddle\nthird old line\n")
      once = File.read(asn1_c)
      described_class.send(:hotfix_msys_openssl4!, ruby_src, mini40_patch)
      expect(File.read(asn1_c)).to eq(once)
    end

    it "applies multi-hunk patches with tracked offsets and the provider marker" do
      write_old_openssl_gem_fixture(ruby_src)
      described_class.send(:hotfix_msys_openssl4!, ruby_src, mini_patch)
      expect(File.read(ossl_pkey_c)).to eq(
        "old line\nEVP_PKEY_new_raw_private_key_ex\nmiddle\nthird new line\n"
      )
    end

    it "is idempotent across the msys pass-2 overlay prepare re-run" do
      write_old_openssl_gem_fixture(ruby_src)
      described_class.send(:hotfix_msys_openssl4!, ruby_src, mini_patch)
      once = File.read(ossl_pkey_c)
      expect do
        described_class.send(:hotfix_msys_openssl4!, ruby_src, mini_patch)
      end.not_to raise_error
      expect(File.read(ossl_pkey_c)).to eq(once)
    end

    it "skips newer bundled openssl gems (3.3.3 in ruby 3.4.10+, 4.0.2 in ruby 4.0.6+)" do
      original = File.read(ossl_pkey_c)
      described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.4.12", "A:/t", "cc")
      expect(File.read(ossl_pkey_c)).to eq(original)

      write_old_openssl_gem_fixture(ruby_src, version: "4.0.2")
      described_class.send(:hotfix_msys_openssl4!, ruby_src, mini_patch)
      expect(File.read(ossl_pkey_c)).to eq("old line\nmiddle\nthird old line\n")
    end

    it "skips bundled openssl gems outside the 3.3.0/3.3.1/4.0.0 gate" do
      write_old_openssl_gem_fixture(ruby_src, version: "3.2.0")
      described_class.send(:hotfix_msys_openssl4!, ruby_src, mini_patch)
      expect(File.read(ossl_pkey_c)).to eq("old line\nmiddle\nthird old line\n")
    end

    it "fails loudly when a hunk does not apply" do
      write_old_openssl_gem_fixture(ruby_src)
      File.write(ossl_pkey_c, "old line\nmiddle\ndrifted third line\n")
      expect { described_class.send(:hotfix_msys_openssl4!, ruby_src, mini_patch) }
        .to raise_error(TebakoRuntimeBuilder::Error, /does not apply/)
    end

    it "fails when lib/openssl/version.rb does not exist" do
      FileUtils.rm(File.join(ruby_src, "ext", "openssl", "lib", "openssl", "version.rb"))
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.4.8", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /does not exist/)
    end

    it "fails when the gated kit's marker file does not exist" do
      write_old_openssl_gem_fixture(ruby_src)
      FileUtils.rm(ossl_pkey_c)
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.4.8", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /ossl_pkey\.c does not exist/)

      write_old_openssl_gem_fixture(ruby_src, version: "4.0.0")
      FileUtils.rm(File.join(ruby_src, "ext", "openssl", "ossl_asn1.c"))
      expect { described_class.prepare("x64-mingw-ucrt", ruby_src, deps_lib_dir, "4.0.3", "A:/t", "cc") }
        .to raise_error(TebakoRuntimeBuilder::Error, /ossl_asn1\.c does not exist/)
    end
  end

  describe ".postconfigure" do
    let(:config_status) { File.join(ruby_src, "config.status") }

    it "substitutes the linux MAINLIBS line for ruby 3.3+" do
      File.write(config_status,
                 "S[\"COMMON_LIBS\"]=\"\"\n" \
                 "S[\"MAINLIBS\"]=\"-lz -lrt -lrt -ldl -lcrypt -lm -lpthread \"\n" \
                 "S[\"ENABLE_SHARED\"]=\"no\"\n")
      described_class.postconfigure("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7")
      contents = File.read(config_status)
      expect(contents).to include("S[\"MAINLIBS\"]=\"-Wl,--start-group")
      expect(contents).not_to include("-lz -lrt -lrt -ldl -lcrypt -lm -lpthread")
    end

    it "substitutes the ruby 4.0 linux MAINLIBS line (no -lz since 4.0)" do
      # The 0.16.3-era failure: 4.0's stock MAINLIBS dropped -lz, the
      # exact-line pattern missed, and every link-type mkmf probe failed
      # (json's parser.c fallback vs the now-public rb_hash_bulk_insert).
      File.write(config_status, "S[\"MAINLIBS\"]=\"-lrt -lrt -ldl -lcrypt -lm -lpthread \"\n")
      described_class.postconfigure("x86_64-linux-gnu", ruby_src, deps_lib_dir, "4.0.6")
      contents = File.read(config_status)
      expect(contents).to include("S[\"MAINLIBS\"]=\"-Wl,--start-group")
      expect(contents).not_to include("-lrt -lrt -ldl -lcrypt -lm -lpthread")
    end

    it "substitutes the darwin MAINLIBS line" do
      # Hermetic: the darwin library list resolves its brew libs through
      # `brew --prefix`; stub the prefix so the spec runs on the linux-gnu
      # compute too (no brew binary there).
      allow_any_instance_of(TebakoRuntimeBuilder::Platform)
        .to receive(:brew_prefix).and_return("/opt/homebrew/opt")
      File.write(config_status, "S[\"MAINLIBS\"]=\"-ldl -lobjc -lpthread \"\n")
      described_class.postconfigure("arm64-darwin23", ruby_src, deps_lib_dir, "3.3.7")
      expect(File.read(config_status)).to include("S[\"MAINLIBS\"]=\"-Wl,-ld_classic -ltebako-fs ")
    end

    it "substitutes MAINLIBS for ruby < 3.3 off msys too (the dln_c_loader_interpose era)" do
      File.write(config_status, "S[\"MAINLIBS\"]=\"-lz -lrt -lrt -ldl -lcrypt -lm -lpthread \"\n")
      described_class.postconfigure("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.2.7")
      contents = File.read(config_status)
      expect(contents).to include("S[\"MAINLIBS\"]=\"-Wl,--start-group")
      expect(contents).not_to include("-lz -lrt -lrt -ldl -lcrypt -lm -lpthread")
    end

    it "warns instead of raising when the MAINLIBS line is absent" do
      File.write(config_status, "S[\"ENABLE_SHARED\"]=\"no\"\n")
      expect do
        described_class.postconfigure("x86_64-linux-gnu", ruby_src, deps_lib_dir, "3.3.7")
      end.to output(/Warning: no config.status MAINLIBS pattern matched/).to_stdout
    end

    # ruby's stock msys MAINLIBS default (any value matches now — the
    # substitution is key-anchored); pinned literally so a configure-side
    # drift is visible in the diff.

    # ruby's stock msys MAINLIBS default (any value matches now — the
    # substitution is key-anchored); pinned literally so a configure-side
    # drift is visible in the diff.
    msys_mainlibs =
      "-lshell32 -lws2_32 -liphlpapi -limagehlp -lshlwapi -lbcrypt -lcrypt32 -ladvapi32 -luser32"
    stock_librubyarg_static =
      'S["LIBRUBYARG_STATIC"]="-Wl,-rpath,$(libdir) -L$(libdir) -l$(RUBY_SO_NAME)-static $(MAINLIBS)"'

    it "substitutes MAINLIBS (exe side) and SOLIBS (the DLL closure) on msys (issue 40)" do
      File.write(config_status,
                 "S[\"MAINLIBS\"]=\"#{msys_mainlibs}\"\n" \
                 "S[\"SOLIBS\"]=\"$(MAINLIBS)\"\n" \
                 "#{stock_librubyarg_static}\n")
      described_class.postconfigure("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7")
      contents = File.read(config_status)
      mainlibs = contents[/^S\["MAINLIBS"\].*$/]
      # the exe side: fs TU (plain, never whole-archive) + system libs;
      # the import library comes via LIBRUBYARG, never a MAINLIBS literal
      # (a literal lands in every mkmf conftest link and races the DLL relinks)
      expect(mainlibs).to include("-l:libtebako-fs.a")
      expect(mainlibs).not_to include("--whole-archive -l:libtebako-fs.a")
      expect(contents).not_to include("libx64-ucrt-ruby330.dll.a")
      expect(mainlibs).not_to include(msys_mainlibs)
      # the DLL side: the closure replaces the $(MAINLIBS) reference
      expect(contents).to include("S[\"SOLIBS\"]=\"-Wl,--start-group -l:libtfs.a")
      expect(contents).not_to include("S[\"SOLIBS\"]=\"$(MAINLIBS)\"")
      # the probe side: LIBRUBYARG_STATIC feeds the mkmf conftest link the
      # full static closure (miniruby's set), else every link-type probe
      # fails on libruby-static's tebako_fs_* references
      expect(contents).to include('S["LIBRUBYARG_STATIC"]="-Wl,-rpath,$(libdir) -L$(libdir) ' \
                                  "-l$(RUBY_SO_NAME)-static -Wl,--start-group")
      expect(contents).not_to include('$(MAINLIBS)"')
    end

    it "is idempotent for the msys MAINLIBS+SOLIBS+LIBRUBYARG_STATIC set" do
      File.write(config_status,
                 "S[\"MAINLIBS\"]=\"#{msys_mainlibs} \"\n" \
                 "S[\"SOLIBS\"]=\"$(MAINLIBS)\"\n" \
                 "#{stock_librubyarg_static}\n")
      described_class.postconfigure("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7")
      expect do
        described_class.postconfigure("x64-mingw-ucrt", ruby_src, deps_lib_dir, "3.3.7")
      end.not_to output(/Warning/).to_stdout
    end
  end

  describe ".toolchain" do
    let(:data_src_dir) { File.join(root, "o", "s") }
    let(:stash_dir) { File.join(root, "deps", "stash") }

    before do
      # The rbconfig the pass rewrites (memfs prefix, as the pre-patched
      # mkconfig bakes it); make invocations are stubbed out
      File.write(File.join(ruby_src, "rbconfig.rb"),
                 %(  CONFIG["prefix"] = (TOPDIR || DESTDIR + "/__tfs__")\n) +
                   %(  CONFIG["RUBY_EXEC_PREFIX"] = "/__tfs__"\n))
      allow(TebakoRuntimeBuilder::BuildHelpers).to receive(:run_with_capture).and_return("")
    end

    it "cleans a reused packaging prefix before the install" do
      stale = File.join(data_src_dir, "lib", "ruby", "3.3.0", "stale-from-another-ruby.rb")
      FileUtils.mkdir_p(File.dirname(stale))
      File.write(stale, "stale")

      described_class.toolchain(ruby_src, data_src_dir, stash_dir, deps_lib_dir)

      expect(File.exist?(stale)).to be(false)
      expect(File.exist?(File.join(stash_dir, "lib", "ruby", "3.3.0", "stale-from-another-ruby.rb"))).to be(false)
      expect(TebakoRuntimeBuilder::BuildHelpers).to have_received(:run_with_capture)
        .with(["make", "install", "-j1", "DESTDIR="])
    end

    it "stashes exactly what the install left in the prefix" do
      FileUtils.mkdir_p(data_src_dir)

      described_class.toolchain(ruby_src, data_src_dir, stash_dir, deps_lib_dir)

      rewritten = File.read(File.join(ruby_src, "rbconfig.rb"))
      expect(rewritten).to include("DESTDIR + \"#{data_src_dir}\"")
      expect(File.directory?(stash_dir)).to be(true)
    end
  end

  describe ".overlay" do
    let(:pass2_dir) { File.join(root, "pass2-tree", "tfs-ruby-3.3.7-src") }
    let(:work_dir) { File.join(root, "work") }
    let(:tarball) { File.join(root, "tfs-ruby-3.3.7-src-msys-pass2.tar.gz") }

    before do
      FileUtils.mkdir_p(File.join(pass2_dir, "cygwin"))
      File.write(File.join(pass2_dir, "cygwin", "GNUmakefile.in"), "pass2 variant\n")
      File.write(File.join(pass2_dir, "main.c"), "same content\n")

      # the built pass-1 tree: one differing file, one identical file, one
      # build artifact the overlay must preserve
      FileUtils.mkdir_p(File.join(ruby_src, "cygwin"))
      File.write(File.join(ruby_src, "cygwin", "GNUmakefile.in"), "pass1 variant\n")
      File.write(File.join(ruby_src, "main.c"), "same content\n")
      File.write(File.join(ruby_src, "tebako.def"), "EXPORTS\n  ruby_api\n")
      File.write(File.join(ruby_src, "ruby.obj"), "object-bytes")

      Dir.chdir(root) do
        system("tar -czf #{tarball} -C pass2-tree tfs-ruby-3.3.7-src") || raise("tar failed")
      end
    end

    it "replaces only content-differing files and preserves build artifacts" do
      same_mtime = File.mtime(File.join(ruby_src, "main.c"))
      sleep 0.05
      described_class.overlay(tarball, Digest::SHA256.file(tarball).hexdigest, ruby_src, work_dir)

      expect(File.read(File.join(ruby_src, "cygwin", "GNUmakefile.in"))).to eq("pass2 variant\n")
      expect(File.mtime(File.join(ruby_src, "main.c"))).to eq(same_mtime)
      expect(File.file?(File.join(ruby_src, "tebako.def"))).to be(true)
      expect(File.binread(File.join(ruby_src, "ruby.obj"))).to eq("object-bytes")
    end

    it "rejects a tarball whose sha256 does not match" do
      expect { described_class.overlay(tarball, "0" * 64, ruby_src, work_dir) }
        .to raise_error(TebakoRuntimeBuilder::Error, /expected SHA256/)
    end
  end
end
