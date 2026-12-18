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
require "tmpdir"

module TebakoRuntimeBuilder
  # The build passes invoked from the CMake project (build/CMakeLists.txt)
  # via build/tools/build_pass.rb -- the consumer-side steps the pre-patched
  # ruby source tree expects. They replace the gem's tebako-packager
  # pass1/pass1a/pass2 without carrying the gem's patch layer:
  #
  #   prepare       -- substitute @TEBAKO_MLIBS@ in template/Makefile.in with
  #                    the platform static library list and build the stub
  #                    libtebako-fs.a for the toolchain link; on msys also
  #                    apply the shared-build set (issue #40: the DLL export
  #                    fragment, the exe link order, the mkexports baseruby
  #                    rewrite, miniruby's static library set), guard the
  #                    dir.c glob_opendir capacity hint + the io.c
  #                    rb_w32_fd_is_text dispatch against libtfs handles, and
  #                    backport the OpenSSL 4.x support for the pre-OpenSSL-4
  #                    bundled openssl gems (the hot-patches below)
  #   postconfigure -- substitute S["MAINLIBS"] in the generated
  #                    config.status (the deferred patch of the canonical set)
  #   toolchain     -- make + make install, stash the pristine ruby
  #                    environment, drop the stub libtebako-fs.a
  #   deploy        -- assemble the runtime layout tree (and, for the v1
  #                    embedded shape, the fs.bin image incbin embeds)
  #   finalize      -- relink the ruby program against the real
  #                    libtebako-fs.a and strip it to the output package
  module BuildPasses # rubocop:disable Metrics/ModuleLength
    TEBAKO_MLIBS_PLACEHOLDER = "@TEBAKO_MLIBS@"

    # msys dir.c hot-patch (glob_opendir capacity hint) ----------------------
    #
    # ruby's dir.c on _WIN32 reads the win32 DIR emulation's internals
    # directly in glob_opendir():
    #     if ((capacity = dirp->nfiles) > 0) {
    # -- a pre-allocation hint for the sorted-glob entries array. The
    # pre-patched msys dir.c routes opendir/readdir into the memfs via the
    # libtfs c_api, whose tebako_fs_opendir() handle is a registry token
    # (a small integer cast to void*), NOT a win32 DIR; the nfiles read
    # dereferences it and segfaults the runtime at startup the first time
    # rubygems glob-scans the memfs (Dir[] -> Primitive.dir_s_glob ->
    # glob_opendir; every msys leg of the boot smoke). The guard skips the
    # hint for memfs handles; the sorted path then grows the entries array
    # by realloc, exactly like the POSIX build, which has no hint at all.
    # tebako_fs_dir_is_embedded() is declared by the shim block the msys
    # patch injects earlier into the same translation unit.
    # Removal: once tamatebako/ruby's dir_c_memfs_msys.patch carries the
    # guard in the released source tree the anchor below no longer matches
    # and the substitution raises -- drop it together with the pin bump.
    # Audited at the v0.2.26 pin: the source patch does NOT carry the
    # guard (the #114 windows boot smoke segfaulted at <internal:dir>:220
    # on every ruby leg) -- the hot-patch stays until the source-side
    # absorption lands in tamatebako/ruby and ships in a source release.
    MSYS_GLOB_OPENDIR_ANCHOR = "if ((capacity = dirp->nfiles) > 0) {"
    MSYS_GLOB_OPENDIR_GUARDED =
      "if (!tebako_fs_dir_is_embedded((tebako_dir_t) dirp) /* tebako patch */ " \
      "&& (capacity = dirp->nfiles) > 0) {"

    TOOLCHAIN_STUB_C = File.expand_path("../../resources/toolchain_stub.c", __dir__).freeze

    # msys rb_w32_fd_is_text shim (libtfs token fds) --------------------------
    #
    # A length-capped read of a memfs file (File.binread(path, n), IO#read(n))
    # takes ruby's CRLF set_binary_mode_with_seek_cur path on mingw, which
    # calls rb_w32_fd_is_text(fd) -- _osfile(fd) & FTEXT, an index into the
    # CRT fd table. libtfs memfs fds carry TEBAKO_FD_FLAG (0x40000000), so
    # the index lands far out of bounds and the runtime segfaults. Full
    # reads never take that path (read_all), which is why only the capped
    # form crashes. The pre-patched io.c shim block dispatches
    # read/pread/lseek/close/fstat/fcntl through tebako_fd_is_embedded but
    # left rb_w32_fd_is_text to the CRT; the substitution adds the missing
    # dispatch (the memfs fd has no CRT entry: report binary, the truthful
    # mode for image content).
    # Removal: once tamatebako/ruby's io_c_shims_msys patch carries the
    # dispatch in the released source the anchor below no longer matches
    # and the substitution raises -- drop it together with the pin bump.
    # Audited at the v0.2.26 pin: the source patch does NOT carry the
    # dispatch (no rb_w32_fd_is_text mention anywhere in tamatebako/ruby's
    # patches) -- same absorption follow-up as the glob guard above.
    MSYS_FD_IS_TEXT_ANCHOR = <<~C.chomp
      #define rb_w32_close(...) tfs_close(__VA_ARGS__)
      #define rb_w32_fstati128(...) tfs_fstati128(__VA_ARGS__)
      #define fcntl(...) tfs_fcntl(__VA_ARGS__)
    C

    MSYS_FD_IS_TEXT_REPLACEMENT = <<~C.chomp
      /* rb_w32_fd_is_text reads the CRT fd table (_osfile) indexed by a real CRT
         fd; a libtfs token (fd | TEBAKO_FD_FLAG) indexes it far out of bounds
         and segfaults -- the CRLF set_binary_mode_with_seek_cur path of a
         length-capped read (File.binread(path, n)) hits it. The memfs fd has
         no CRT entry: report binary, the truthful mode for image content. */
      static int
      tfs_fd_is_text(int fd)
      {
          if (tebako_fd_is_embedded(fd)) {
              return 0;
          }
          return rb_w32_fd_is_text(fd);
      }

      #define rb_w32_close(...) tfs_close(__VA_ARGS__)
      #define rb_w32_fstati128(...) tfs_fstati128(__VA_ARGS__)
      #define rb_w32_fd_is_text(...) tfs_fd_is_text(__VA_ARGS__)
      #define fcntl(...) tfs_fcntl(__VA_ARGS__)
    C

    MSYS_FD_IS_TEXT_MARKER = "tfs_fd_is_text"

    # msys openssl gem OpenSSL 4.x compatibility ------------------------------
    #
    # Two Ruby line cohorts bundle openssl gems predating the OpenSSL 4.0
    # support (ruby/openssl#1051, gems 3.2.4/3.3.3/4.0.2):
    #   - ruby 3.4.1-3.4.9 bundle gem 3.3.0/3.3.1 -> patch to 3.3.3
    #     (ruby 3.4.10+); the raw-key constructors call EVP_PKEY_asn1_find_str /
    #     EVP_PKEY_asn1_get0_info and direct ASN1_STRING field access fails.
    #   - ruby 4.0.0-4.0.5 bundle gem 4.0.0 -> patch to 4.0.2 (ruby 4.0.6+);
    #     ossl_asn1.c still uses ASN1_STRING_FLAG_BITS_LEFT / struct fields
    #     (incomplete ASN1_BIT_STRING type against opaque 4.x headers).
    # On MSYS2 clangarm64 (windows/arm64) the ruby DLL links the MSYS2 openssl
    # 4.1.1 static libcrypto.a: ASN1_STRING became opaque and the deprecated
    # asn1_find_str/get0_info pair were removed (runs 49299735788 and
    # 49498644586). Each patch is the upstream source delta from the bundled
    # gem to its first OpenSSL-4-capable release. Applied at prepare from the
    # patch resources below (pure Ruby, no shell-out); gated on the bundled
    # gem version, idempotent across the pass-2 overlay (the patched tree
    # carries the kit's marker), loud on hunk drift.
    MSYS_OPENSSL4_COMPAT_PATCH = File.expand_path("../../resources/openssl4_compat.patch", __dir__).freeze
    MSYS_OPENSSL40_COMPAT_PATCH = File.expand_path("../../resources/openssl40_compat.patch", __dir__).freeze
    MSYS_OPENSSL4_COMPAT_GEM_VERSIONS = %w[3.3.0 3.3.1 4.0.0].freeze
    MSYS_OPENSSL4_COMPAT_MARKER = "EVP_PKEY_new_raw_private_key_ex"
    MSYS_OPENSSL40_COMPAT_MARKER = "ASN1_BIT_STRING_set1(bstr"
    MSYS_OPENSSL4_COMPAT_KITS = {
      "3.3.0" => [MSYS_OPENSSL4_COMPAT_PATCH, "ossl_pkey.c", MSYS_OPENSSL4_COMPAT_MARKER],
      "3.3.1" => [MSYS_OPENSSL4_COMPAT_PATCH, "ossl_pkey.c", MSYS_OPENSSL4_COMPAT_MARKER],
      "4.0.0" => [MSYS_OPENSSL40_COMPAT_PATCH, "ossl_asn1.c", MSYS_OPENSSL40_COMPAT_MARKER]
    }.freeze

    # msys shared build (issue #40) ------------------------------------------
    #
    # The ruby DLL's export surface: mkexports.rb generates
    # x64-ucrt-ruby<ABI>.def from libruby-static.a -- the ruby API only.
    # x64-ucrt-ruby<ABI>.dll also carries the libtfs closure (the SOLIBS
    # substitution, postconfigure), and the exe's driver binds its
    # tebako_fs_* calls to the DLL, so the closure's tebako_* definitions
    # must join the .def. The fragment is derived from the link unit's own
    # libtfs.a (nm) at prepare time -- never a hand-maintained symbol list.
    MSYS_DLL_EXPORTS_FRAGMENT = "tebako-dll-exports.def"
    MSYS_DLL_EXPORTS_ANCHOR = "\t$(Q) $(BOOTSTRAPRUBY_COMMAND) $(srcdir)/win32/mkexports.rb -output=$@ $(LIBRUBY_A)\n"
    MSYS_DLL_EXPORTS_PATCHED =
      "#{MSYS_DLL_EXPORTS_ANCHOR}\t$(Q) cat #{MSYS_DLL_EXPORTS_FRAGMENT} >> $@ # tebako patched (issue 40)\n".freeze

    # The scoped link unit's dllexport trap (issue #40, the v2.8.24 pin's
    # windows legs) -------------------------------------------------------
    #
    # The vendored crypto the v2.8.24 link unit added (aws-lc, via the rnp
    # chain) compiles its public jent API with dllexport: the
    # jitterentropy objects carry a COFF .drectve section of
    # `-export:"aws_lc_0_45_0_jent_*"` directives. tebako-arscope renames
    # the vendored SYMBOLS (__tebako_internal_aws_lc_0_45_0_jent_*) but a
    # symbol-table rewrite cannot touch the directive STRINGS, so the
    # staged archives demand exports of names no object defines anymore.
    # Every image that pulls a jent member then fails its link:
    # miniruby.exe has no .def at all, yet GNU ld reports "cannot export
    # aws_lc_0_45_0_jent_entropy_init: symbol not found" and ld.lld
    # "<root>: undefined symbol" (the DLL leg alike) -- the directives
    # ride the objects, the generated .def (LIBRUBY_A + the tebako
    # fragment) was never involved. A scoped symbol is internal by
    # construction, so no legitimate export directive can name one: strip
    # every -export directive from the scoped archives at prepare time.
    # The one regex is BOTH the member byte-scan and the section filter
    # (a scan/filter pair that can drift is a second bug on arrival): the
    # quoted gcc spelling (-export:"name", the x86_64 unit), the bare
    # clang spelling (-export:name, the aarch64 unit's jent member), the
    # MSVC spelling (/EXPORT:name), any casing. Sibling directives
    # (-exclude-symbols:, -defaultlib:) never match -- they ride through.
    MSYS_SCOPED_EXPORT_DIRECTIVE = %r{\s*(?:-export:(?:"[^"]*"|\S+)|/EXPORT:\S+)}i

    # The ar container format the dllexport strip walks (pure Ruby -- the
    # merged unit's duplicate member names defeat `ar x`): the 8-byte
    # magic, then 60-byte member headers each closed by the two-byte
    # trailer.
    AR_MAGIC = "!<arch>\n"
    AR_HEADER_SIZE = 60
    AR_HEADER_TRAILER = "`\n"

    # The ruby.exe link rule (msys shared build): the fs TU (libtebako-fs.a,
    # in MAINLIBS) calls the driver's tebako_driver_boot /
    # tebako_driver_contract_version, which the DLL exports and the exe binds
    # from the import library (LIBRUBYARG). The pre-patched rule lists
    # LIBRUBYARG BEFORE the --start-group, so the fs TU's reference is a
    # backward one GNU ld cannot resolve (the ucrt ruby.exe 'undefined
    # reference to tebako_driver_boot'). Move LIBRUBYARG inside the group so
    # it is re-scanned against the fs TU's references.
    MSYS_EXE_LINK_ORDER_ANCHOR = "$(LIBRUBYARG) -Wl,--start-group $(MAINLIBS)"
    MSYS_EXE_LINK_ORDER_PATCHED = "-Wl,--start-group $(LIBRUBYARG) $(MAINLIBS)"

    # miniruby must NOT depend on the ruby DLL (issue #40): the DLL's
    # objects include builtin.o <- builtin_binary.inc, and builtin_binary.inc
    # is generated BY ./miniruby.exe -- a miniruby -> DLL dependency edge is
    # a make cycle (proven on the 3.3.12/4.0.6 legs: "Circular
    # builtin_binary.inc <- miniruby.exe dependency dropped", then the
    # recipe ran with no miniruby.exe yet). miniruby therefore links the
    # FULL static library set (TEBAKO_MINILIBS, its own private closure
    # copy), substituted into template/Makefile.in's miniruby recipe; only
    # the exe side (MAINLIBS) goes through the import library.
    MSYS_MINIRUBY_LIBS_ANCHOR = "$(NORMALMAINOBJ) $(MINIOBJS) $(COMMONOBJS) $(MAINLIBS)"
    MSYS_MINILIBS_MARKER = "TEBAKO_MINILIBS"

    # msys mkexports under a ruby-4 baseruby (issue #40 era rebuild) -------
    #
    # win32/mkexports.rb on ruby <= 3.2.9 / 3.3.3-3.3.10 generates
    # x64-ucrt-ruby<ABI>.def through the pipe-string form of IO.foreach
    # (the anchors below). The mkexports rule runs under BOOTSTRAPRUBY --
    # the BASERUBY whenever configure finds one, and the CI runners'
    # mingw-w64-ucrt-x86_64-ruby is 4.0.x in the era rebuild. Ruby 4.0
    # REMOVED pipe-string process creation from the file-dedicated IO
    # methods (Feature #19630, deprecated in 3.3): the string is opened
    # as a literal filename, and the illegal '|' fails EINVAL at
    # rb_sysopen ("Invalid argument @ rb_sysopen - |nm --extern --defined
    # libx64-ucrt-ruby320-static.a", every <= 3.2.9 windows leg). The
    # io.c shim block is NOT involved -- the rule never runs under the
    # patched ruby while a baseruby exists, and the 3.x pipe detection is
    # intact anyway (the 3.3.12 leg, array form, generates its .def under
    # the same 4.0.6 baseruby without a murmur). Upstream's own fix
    # (3.2.10 / 3.3.11 / 3.4 / 4.0) is the array form of IO.popen plus a
    # shellsplit nm accessor; the substitution mirrors the each_line half
    # verbatim, and the nm half is unneeded -- the mingw toolchain's NM is
    # a bare command name (the era rebuild's own command line: "|nm
    # --extern --defined libx64-ucrt-ruby320-static.a"). Content-keyed:
    # the already-fixed lines carry the marker and pass through.
    # tool/leaked-globals has the same pipe-string idiom but never runs in
    # the build (its rule feeds only the commented-out yes-test-basic
    # dependency).
    MSYS_MKEXPORTS_POPEN_MARKER = "IO.popen([*self.class.nm,"
    MSYS_MKEXPORTS_FOREACH_ANCHORS = [
      # 3.1/3.2 abbreviate nm's long options ...
      "    IO.foreach(\"|\#{self.class.nm} --extern --defined \#{objs.join(' ')}\", &block)",
      # ... 3.3 spells them out
      "    IO.foreach(\"|\#{self.class.nm} --extern-only --defined-only \#{objs.join(' ')}\", &block)"
    ].freeze
    MSYS_MKEXPORTS_POPEN = [
      "    IO.popen([*self.class.nm, *%w[--extern-only --defined-only], *objs]) do |f| # tebako patched (issue 40)",
      "      f.each(&block)",
      "    end"
    ].join("\n")

    # darwin-arm64 bigdecimal codegen pin (tebako-runtime-ruby#390) -----------
    #
    # Apple clang 16's loop vectorizer re-rolls equal-cost SIMD lane/register
    # choices on bigdecimal.c PER COMPILER INVOCATION
    # (llvm/llvm-project#245566; the E5 record: 49 distinct objects of 50
    # in-job recompiles on one runner), and the shipped macos-arm64 image
    # bytes drift between identical builds. -fno-vectorize pins this ext's
    # codegen deterministically at the cost of one ext built without loop
    # vectorization on this leg. Scoped by construction: darwin-arm64 only
    # (apply_codegen_pins!'s gate — no other platform's bytes change) and
    # the bigdecimal ext only (the drift's named boundary). The flag value
    # lives here exactly once: ci/codegen-probe.sh's subject arm reads it
    # back out of the pinned extconf.rb, never a second spelling.
    DARWIN_ARM64_NOVECTORIZE_FLAG = "-fno-vectorize"

    # The extconf.rb append. mkmf writes the generated Makefile's CFLAGS as
    # "$(CCDLFLAGS) <rbconfig CFLAGS> <extconf appends> $(ARCH_FLAG)"
    # (lib/mkmf.rb), so the append lands after $(optflags) and overrides
    # -O3's implicit vectorization for this ext's TUs. Inserted AHEAD of the
    # create_makefile anchor — an append after it would miss the
    # already-written Makefile.
    DARWIN_ARM64_NOVECTORIZE_PIN = <<~RUBY.freeze

      # tebako-runtime-ruby#390 (llvm/llvm-project#245566): Apple clang 16's
      # loop vectorizer re-rolls equal-cost SIMD choices on bigdecimal.c per
      # invocation, drifting the shipped image bytes between identical builds.
      # The factory pins this ext's codegen with #{DARWIN_ARM64_NOVECTORIZE_FLAG}
      # (darwin-arm64 only; applied by tebako-runtime-ruby's prepare pass).
      $CFLAGS << " #{DARWIN_ARM64_NOVECTORIZE_FLAG}"
    RUBY

    DARWIN_ARM64_NOVECTORIZE_ANCHOR = "create_makefile('bigdecimal')"

    class << self # rubocop:disable Metrics/ClassLength
      def prepare(ostype, ruby_source_dir, deps_lib_dir, ruby_ver, mount_point, cc = "cc") # rubocop:disable Metrics/ParameterLists,Metrics/MethodLength
        puts "-- Running prepare script"

        platform = TebakoRuntimeBuilder::Platform.new(ostype)
        rv = TebakoRuntimeBuilder::RubyVersion.new(ruby_ver)
        # The @TEBAKO_MLIBS@ template placeholder exists only in the
        # linux-gnu/darwin/musl scenario trees; the msys scenario delivers
        # MAINLIBS through the config.status substitution (postconfigure)
        # instead, so there is no template substitution to make there.
        unless platform.msys?
          mlibs = TebakoRuntimeBuilder::Mlibs.new(platform, deps_lib_dir).compute(rv, with_compression: true)
          substitute_tebako_mlibs!(File.join(ruby_source_dir, "template", "Makefile.in"), mlibs)
        end
        # msys only: guard the one direct win32-DIR access the io routing of
        # the pre-patched dir.c does not cover, read libtfs' struct stat
        # fills through the wire layout they were written in, and dispatch
        # rb_w32_fd_is_text for libtfs token fds (the constants above:
        # dir.c/file.c/io.c for the io layer, prism_compile.c for the ruby
        # 3.4+ parser, io.c for the CRLF fd-is-text probe). The shared
        # build (issue #40) adds its own set: the DLL export fragment, the
        # mkexports rule appending it, and miniruby's static library set.
        hotfix_msys!(platform, ruby_source_dir, deps_lib_dir, rv) if platform.msys?
        # darwin-arm64 only: pin bigdecimal's codegen against Apple clang
        # 16's per-invocation vectorizer roll (#390) — the constants above.
        apply_codegen_pins!(platform, ruby_source_dir)
        pin_autotools_timestamps!(ruby_source_dir)
        build_toolchain_stub(platform, deps_lib_dir, mount_point, cc, rv)
        # gnu only: alpine's libffi.a is non-PIC (R_X86_64_PC32 against
        # ffi_type_sint32 at the fiddle.so link), so musl keeps the shared
        # link -- the musl runtime is host-dynamic BY DESIGN (PT_INTERP
        # ld-musl + the documented musl >= 1.2.3 / alpine >= 3.17 symbol
        # floor, TODO.v2-1/11); a PIC static libffi is a deps-build
        # decision of its own. msys stages nothing (the SOLIBS
        # substitution absorbs libffi into the DLL).
        stage_static_libffi!(deps_lib_dir, cc) if platform.linux_gnu?
      end

      def postconfigure(ostype, ruby_source_dir, deps_lib_dir, ruby_ver)
        puts "-- Running postconfigure script"

        platform = TebakoRuntimeBuilder::Platform.new(ostype)
        rv = TebakoRuntimeBuilder::RubyVersion.new(ruby_ver)
        # Every platform now substitutes. The gem gated non-msys to ruby
        # 3.3+ (Pass2NonMSysPatch), but the dln_c_loader_interpose era
        # (tamatebako/ruby v0.2.19+) put unresolved tebako_fs_* references
        # into libruby-static.a on every line, so every mkmf link probe —
        # regardless of ruby version — needs the closure in MAINLIBS.

        mlibs_model = TebakoRuntimeBuilder::Mlibs.new(platform, deps_lib_dir)
        mlibs = mlibs_model.compute(rv, with_compression: false)
        # The msys shared build (issue #40) substitutes a second list:
        # SOLIBS feeds the ruby DLL's link (core objects + the libtfs
        # closure), MAINLIBS the exe/miniruby side.
        solibs = mlibs_model.compute_solibs(rv) if platform.msys?
        # And on msys the mkmf conftest link needs its own closure: probes
        # ride LIBRUBYARG_STATIC, whose stock value pulls only the exe-side
        # MAINLIBS (no closure by design — the closure is the DLL's), so
        # every link-type probe failed on the tebako_fs_* references from
        # libruby-static (ext/socket's socketpair probe → the ucrt DLL link
        # died on unixsocket.o's dangling rsock_sock_s_socketpair). Feed
        # the probes miniruby's full static set.
        minilibs = mlibs_model.compute_minilibs(rv) if platform.msys?
        substitute_config_status!(File.join(ruby_source_dir, "config.status"), mlibs, solibs, minilibs)
      end

      def toolchain(ruby_source_dir, data_src_dir, stash_dir, deps_lib_dir) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
        puts "-- Running toolchain script"

        platform = TebakoRuntimeBuilder::Platform.new
        rbconfig = File.join(ruby_source_dir, "rbconfig.rb")
        install_out = nil
        # make install populates the packaging prefix; it does not clean it
        # first. A reused prefix (local rebuilds sharing --prefix across
        # rubies, a cache-restored deps tree on CI) would leak the previous
        # content into the image -- a full 3.3.0 stdlib tree once ended up
        # inside the 4.0.6 runtime image this way.
        FileUtils.rm_rf(data_src_dir, secure: true)
        FileUtils.mkdir_p(data_src_dir)
        Dir.chdir(ruby_source_dir) do
          run_make_with_serial_fallback(["make", "-j#{platform.ncores}"])
          # The parallel make can WIN the exts.mk/extinit.c cascade yet leave
          # the static exts unbuilt (a silent race — no failure, so the
          # serial fallback never fires; a warm cache used to mask it).
          # Guarantee them deterministically: a serial build-ext is a no-op
          # when they are already built and rebuilds them when the race
          # skipped them — the finalize relink's undefined Init_* failure
          # otherwise.
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["make", "build-ext", "-j1"])
          # The pre-patched tool/mkconfig.rb bakes the memfs mount point into
          # the generated rbconfig.rb (ungated), which would send
          # 'make install' into /__tfs__ on the host (EROFS) and
          # ship a memfs-prefix rbconfig in the image. Point the generated
          # rbconfig.rb (a build artifact, not the patched source) at the
          # packaging prefix instead, then force verconf.h/loadpath.o to
          # regenerate from it: their make chain keys on the .rbconfig.time
          # stamp (unchanged here -- mkconfig.rb is NOT re-run), so the files
          # are removed to make the next make rebuild them from the rewritten
          # rbconfig.rb and relink the toolchain ruby with the packaging
          # prefix compiled in -- the same content the gem's two-pass order
          # produced (it patched mkconfig.rb only after the toolchain
          # install).
          rewrite_rbconfig_prefix!(rbconfig, data_src_dir)
          FileUtils.rm_f(["verconf.h", "loadpath.o", "loadpath.obj"])
          # Serialized from here: with the common.mk exts.mk/extinit.c
          # dependency present from the start, the rbconfig change cascades
          # (configure-ext.mk -> exts.mk -> extinit.c -> extinit.o) and a
          # parallel link can race the regenerated extinit.o away
          # ('no such file or directory: ext/extinit.o'). The gem never saw
          # this -- that patch landed only for its final, stable build.
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["make", "-j1"])
          # DESTDIR= override: ruby 4.0's configure.ac seeds DESTDIR=$prefix
          # when load_relative=yes (forced on msys), and rbinstall's
          # with_destdir then prepends it to the already-absolute install
          # dirs, landing the whole tree in a shadow path
          # (o/s/a/tebako-.../o/s/...). Forcing DESTDIR empty restores the
          # pass-through; it is a no-op where DESTDIR was already empty
          # (3.x everywhere, 4.0 POSIX).
          install_out = TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["make", "install", "-j1", "DESTDIR="])
        end

        puts "   ... saving pristine Ruby environment to #{stash_dir}"
        FileUtils.rm_rf(stash_dir, secure: true)
        FileUtils.mkdir_p(stash_dir)
        FileUtils.cp_r "#{data_src_dir}/.", stash_dir
        bin = File.join(data_src_dir, "bin")
        installed = Dir.exist?(bin) ? Dir.children(bin).first(8).join(", ") : "(no bin dir)"
        puts "   ... toolchain installed: #{installed}"
        unless Dir.exist?(bin)
          # make install exited 0 yet installed nothing -- dump the evidence
          puts "   ... #{data_src_dir} top level: #{Dir.children(data_src_dir).join(", ")}"
          puts "   ... captured 'make install' section headers:"
          puts install_out.lines.grep(/installing|Installed|skipping|skipped|unknown install|error|cannot/i).first(80)
          puts "   ... rewritten rbconfig prefix lines:"
          puts File.readlines(rbconfig).grep(/CONFIG\["prefix"\]|CONFIG\["RUBY_EXEC_PREFIX"\]|DESTDIR =/)
        end

        # The stub driver served the toolchain link; the final relink must
        # resolve -ltebako-fs to the real library in the CMake binary dir.
        # On msys the pass-2 overlay build still links against the stub, so
        # it is removed by the finalize pass there instead.
        FileUtils.rm_f(File.join(deps_lib_dir, "libtebako-fs.a")) unless platform.msys?
      end

      # msys two-pass flow: overlay the pass-2 source tree (carrying the
      # final-build GNUmakefile.in variant) onto the built pass-1 tree,
      # replicating the gem's "pass2 patches onto the same tree" semantics
      # without re-deriving the pass split. Only files whose content differs
      # (today: cygwin/GNUmakefile.in alone) are replaced -- fresh mtimes, so
      # make regenerates exactly what the pass change affects; pass-1 build
      # artifacts (objects, the generated implib/exp/def files) are left
      # alone. The tarball hash is re-verified before extraction.
      def overlay(pass2_tarball, pass2_sha256, ruby_source_dir, work_dir)
        puts "-- Running overlay script (msys pass-2 tree)"

        # RUBY_TARBALL_P2 arrives in ExternalProject URL form (file://...)
        path = pass2_tarball.sub(%r{\Afile://}, "")
        verify_tarball!(path, pass2_sha256)
        root = extract_overlay(path, work_dir)
        puts "   ... overlaid #{overlay_differing_files(root, ruby_source_dir)} pass-2 file(s) onto #{ruby_source_dir}"
      end

      def deploy(ruby_ver, stash_dir, data_src_dir, data_pre_dir, data_bin_file, stub_dir, deps_bin_dir, # rubocop:disable Metrics/ParameterLists
                 mount_point:, embed: true, mount_root_override: false, scrub_roots: [])
        rv = TebakoRuntimeBuilder::RubyVersion.new(ruby_ver)
        platform = TebakoRuntimeBuilder::Platform.new
        TebakoRuntimeBuilder::ImageBuilder.new(platform, rv, stash_dir, data_src_dir, data_pre_dir,
                                               data_bin_file, deps_bin_dir,
                                               mount_point: mount_point,
                                               embed: embed, mount_root_override: mount_root_override,
                                               scrub_roots: scrub_roots).build(stub_dir)
      end

      def finalize(ostype, ruby_source_dir, output, ruby_ver, deps_lib_dir, patchelf = nil) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength,Metrics/ParameterLists
        puts "-- Running finalize script"

        platform = TebakoRuntimeBuilder::Platform.new(ostype)
        rv = TebakoRuntimeBuilder::RubyVersion.new(ruby_ver)
        rbconfig = File.join(ruby_source_dir, "rbconfig.rb")
        # A cache-restored tree skips prepare (the cmake stamps hold), but
        # the DLL relink below still consumes the staged link-unit archives
        # — a pristine (re)staging would demand exports of the
        # arscope-renamed jent symbols (the aws-lc .drectve class). Re-apply
        # the strip at the consumption point; idempotent on clean archives
        # (byte-scan only, no COFF tool probed).
        strip_scoped_archive_dll_exports!(deps_lib_dir) if platform.msys?
        # Drop the stub driver (the toolchain pass removed it already
        # everywhere except msys): the relink must resolve -ltebako-fs to the
        # real library in the CMake binary dir
        FileUtils.rm_f(File.join(deps_lib_dir, "libtebako-fs.a"))
        Dir.chdir(ruby_source_dir) do
          # Flip the generated rbconfig.rb back to the memfs mount point so
          # the final ruby program links with the packaged load paths
          # compiled in (verconf.h/loadpath.o are forced to regenerate from
          # the rewritten rbconfig.rb); drop the program so the link re-runs
          # against the real libtebako-fs.a
          rewrite_rbconfig_prefix!(rbconfig, platform.fs_mount_point)
          FileUtils.rm_f(["verconf.h", "loadpath.o", "loadpath.obj", "ruby#{platform.exe_suffix}"])
          # The rbconfig flip re-triggers the exts.mk/extinit.c cascade, which
          # can leave the static exts unbuilt (the undefined Init_* relink
          # failure). Guarantee them before the relink: a serial build-ext is
          # a no-op when they are already built.
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["make", "build-ext", "-j1"])
          # msys: the exe relink must ride the exts.mk recursion build-ext
          # just drove (its SUBMAKEOPTS put the ext archives in the DLL's
          # DLDOBJS and keep extinit.o OUT of the exe). A TOP-LEVEL make ruby
          # is broken by construction on the shared static-ext build whenever
          # it relinks anything: the DLL relinks with dummy DLDOBJS (the
          # exts drop out of the import library) and the exe relinks with
          # extinit.o, whose Init_* references can never resolve (mkexports'
          # PrivateNames keeps them out of the .def). 3.3+ makes that window
          # deterministic: the fake rbconfig gained a $(REVISION_H)
          # prerequisite, so the refreshed revision stamp cascades fake ->
          # .def -> DLL relink inside make ruby (3.1/3.2's fake has no such
          # prereq and their make ruby no-ops — the exe the recursion
          # produced stands).
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["make", "ruby", "-j1"]) if rv.ruby3x? && !platform.msys?
          # Serialized (see the toolchain pass): the rbconfig flip re-triggers
          # the exts.mk/extinit.c cascade; the link must not race it
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["make", "-j1"])
        end

        src_name = File.join(ruby_source_dir, "ruby#{platform.exe_suffix}")
        run_patchelf(src_name, patchelf)
        TebakoRuntimeBuilder::Stripper.strip_file(src_name, output)
        puts "Created tebako runtime package at \"#{output}\""
        stage_ruby_dll(rv, ruby_source_dir, output, platform.host_id) if platform.msys?
      end

      # Remove the dllexport directives (MSYS_SCOPED_EXPORT_DIRECTIVE)
      # from COFF .drectve section contents, preserving every other
      # directive (-defaultlib:, -entry:, ...). Public so the spec can pin
      # the filter directly: the objcopy orchestration around it is
      # toolchain-bound (no COFF objcopy on the dev platforms).
      def filter_drectve_exports(contents)
        contents.gsub(MSYS_SCOPED_EXPORT_DIRECTIVE, "").strip
      end

      # The prepare-time codegen pin set for the platform. Only macos-arm64
      # carries a pin today (tebako-runtime-ruby#390 — the constants above);
      # every other platform is a no-op BY DESIGN (the pin scopes the
      # workaround to the one leg exhibiting the roll). Public so
      # ci/codegen-probe.sh can call this same entry point on its extracted
      # roll: the probe's subject arm then compiles the shipped flag set,
      # never a re-spelling of the pin.
      def apply_codegen_pins!(platform, ruby_source_dir)
        return unless platform.host_id == "macos-arm64"

        pin_darwin_arm64_bigdecimal_novectorize!(ruby_source_dir)
      end

      private

      # The one substitution the pre-patched tree cannot carry: the static
      # library list is computed per packaging host. A missing placeholder
      # means the source is NOT a tebako pre-patched tree (e.g. a pristine
      # upstream ruby) -- fail loudly instead of linking a plain ruby.
      # Idempotent like the gem's restore_and_save: the untouched template is
      # kept next to it (.tebako-orig) and every run substitutes from that
      # copy, so ExternalProject rebuilds re-running this pass are safe.
      def substitute_tebako_mlibs!(makefile_in, mlibs) # rubocop:disable Metrics/MethodLength
        orig = "#{makefile_in}.tebako-orig"
        unless File.exist?(orig)
          unless File.exist?(makefile_in)
            raise TebakoRuntimeBuilder::Error.new("Could not patch #{makefile_in} because it does not exist.", 107)
          end

          contents = File.read(makefile_in)
          unless contents.include?(TEBAKO_MLIBS_PLACEHOLDER)
            raise TebakoRuntimeBuilder::Error.new(
              "#{makefile_in} carries no #{TEBAKO_MLIBS_PLACEHOLDER} placeholder -- " \
              "this is not a tebako pre-patched ruby source tree " \
              "(expected tfs-ruby-<version>-src from tamatebako/ruby releases)", 130
            )
          end
          FileUtils.cp(makefile_in, orig)
        end

        puts "   ... substituting #{TEBAKO_MLIBS_PLACEHOLDER} in #{makefile_in}"
        File.write(makefile_in, File.read(orig).gsub(TEBAKO_MLIBS_PLACEHOLDER, mlibs))
      end

      # The msys hot-patch set the prepare pass applies (the constants
      # above): the shared-build set (issue #40) -- the scoped archives'
      # dllexport .drectve strip, the DLL export fragment, the mkexports
      # rule appending it, the mkexports
      # pipe-string rewrite for the ruby-4 baseruby, and miniruby's static
      # library set in template/Makefile.in -- plus the two ruby-C-source
      # guards still awaiting source-side absorption (the dir.c
      # glob_opendir capacity-hint guard and the io.c rb_w32_fd_is_text
      # dispatch; audited absent from the v0.2.26 released tree -- the
      # #114 windows boot smoke segfaulted without them) and the ext/openssl
      # OpenSSL 4.x backports for the pre-OpenSSL-4 bundled openssl gems
      # (MSYS_OPENSSL4_COMPAT_KITS above).
      #
      # The dlmap extraction workaround is GONE: the released source
      # routes dln.c through tebako_fs_dlmap2file (tamatebako/ruby
      # dln_c_dlmap_msys) and the extraction + A:-join sanitize live in
      # the tebako@main link unit (tebako#414). A ruby-source fix lands in
      # tamatebako/ruby and flows via a source release (iterate unmerged
      # via harness_ref) -- the remaining two guards retire the same way.
      def hotfix_msys!(platform, ruby_source_dir, deps_lib_dir, ruby_ver) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        hotfix_msys_glob_opendir!(File.join(ruby_source_dir, "dir.c"))
        hotfix_msys_fd_is_text!(File.join(ruby_source_dir, "io.c"))
        hotfix_msys_openssl4!(ruby_source_dir)
        strip_scoped_archive_dll_exports!(deps_lib_dir)
        write_dll_exports_fragment!(ruby_source_dir, deps_lib_dir)
        hotfix_msys_dll_exports!(File.join(ruby_source_dir, "cygwin", "GNUmakefile.in"))
        # The ruby.exe link rule lives in BOTH template/Makefile.in (the one
        # the build actually uses) and cygwin/GNUmakefile.in — patch both.
        hotfix_msys_exe_link_order!(File.join(ruby_source_dir, "template", "Makefile.in"))
        hotfix_msys_exe_link_order!(File.join(ruby_source_dir, "cygwin", "GNUmakefile.in"))
        hotfix_msys_mkexports_popen!(File.join(ruby_source_dir, "win32", "mkexports.rb"))
        # The minilibs describe the build TARGET (the ostype prepare was
        # invoked for), never the ambient host — msys_env keys the C++
        # runtime set (ucrt64 gcc vs clangarm64 llvm) off the target.
        minilibs = TebakoRuntimeBuilder::Mlibs.new(platform, deps_lib_dir)
                                              .compute_minilibs(ruby_ver)
        hotfix_msys_miniruby_libs!(File.join(ruby_source_dir, "template", "Makefile.in"), minilibs)
      end

      # Pin the bigdecimal ext's codegen on darwin-arm64
      # (DARWIN_ARM64_NOVECTORIZE_* above): insert the -fno-vectorize
      # $CFLAGS append ahead of create_makefile in the roll's bigdecimal
      # extconf.rb. The bigdecimal ext lives at
      # .bundle/gems/bigdecimal-*/ext/bigdecimal on the bundled-gem lines
      # (ruby 3.4+) and at ext/bigdecimal on the in-tree lines (ruby 3.3) —
      # exactly one of the two must exist. Idempotent on re-run like the
      # msys hot-patches (the prepare re-run over an already-pinned tree is
      # a no-op); loud (exit 130) when the layout or the anchor drifts (the
      # rolled source changed — a bigdecimal version bump rides the glob, a
      # layout/anchor change must revisit the pin).
      def pin_darwin_arm64_bigdecimal_novectorize!(ruby_source_dir) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
        candidates = Dir.glob(File.join(ruby_source_dir, ".bundle", "gems", "bigdecimal-*",
                                        "ext", "bigdecimal", "extconf.rb")) +
                     Dir.glob(File.join(ruby_source_dir, "ext", "bigdecimal", "extconf.rb"))
        unless candidates.length == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{ruby_source_dir}: expected exactly one bigdecimal extconf.rb (bundled-gem or in-tree ext layout), " \
            "found #{candidates.length} -- the rolled source tree's bigdecimal layout changed; " \
            "revisit the darwin-arm64 -fno-vectorize pin", 130
          )
        end

        extconf = candidates.first
        contents = File.read(extconf)
        return if contents.include?(DARWIN_ARM64_NOVECTORIZE_PIN)

        anchor = DARWIN_ARM64_NOVECTORIZE_ANCHOR
        anchor_count = contents.scan(anchor).length
        unless anchor_count == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{extconf}: expected exactly one #{anchor.inspect} anchor, found #{anchor_count} -- " \
            "the rolled bigdecimal extconf.rb changed; revisit the darwin-arm64 -fno-vectorize pin", 130
          )
        end

        puts "   ... pinning bigdecimal's codegen (-fno-vectorize) against Apple clang 16's vectorizer roll " \
             "(darwin-arm64, tebako-runtime-ruby#390)"
        File.write(extconf, contents.sub(anchor, "#{DARWIN_ARM64_NOVECTORIZE_PIN}#{anchor}"))
      end

      # Guard the dir.c glob_opendir() capacity hint against libtfs dir
      # handles (MSYS_GLOB_OPENDIR_ANCHOR / MSYS_GLOB_OPENDIR_GUARDED above).
      # Idempotent like substitute_tebako_mlibs!: the msys pass-2 overlay
      # re-runs prepare over an already-guarded tree. Fails loudly when the
      # tree matches neither the guard nor exactly one anchor -- that is the
      # signal the released pre-patched source changed (the fix landed in
      # tamatebako/ruby, or the upstream line moved) and this hot-patch must
      # be revisited.
      def hotfix_msys_glob_opendir!(dir_c) # rubocop:disable Metrics/MethodLength
        unless File.exist?(dir_c)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{dir_c} because it does not exist.", 107)
        end

        contents = File.read(dir_c)
        return if contents.include?(MSYS_GLOB_OPENDIR_GUARDED)

        anchor_count = contents.scan(MSYS_GLOB_OPENDIR_ANCHOR).length
        unless anchor_count == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{dir_c}: expected exactly one glob_opendir capacity-hint anchor, found #{anchor_count} -- " \
            "the pre-patched dir.c changed; revisit the msys glob_opendir hot-patch", 130
          )
        end

        puts "   ... guarding dir.c glob_opendir capacity hint against libtfs dir handles (msys)"
        File.write(dir_c, contents.sub(MSYS_GLOB_OPENDIR_ANCHOR, MSYS_GLOB_OPENDIR_GUARDED))
      end

      # Apply the bundled openssl gem OpenSSL 4.x compatibility patch
      # (MSYS_OPENSSL4_COMPAT_KITS above) when the tree carries a gated gem
      # version. All hunks are verified and staged in memory before any file is
      # written; a drifted tree raises loudly instead of half-patching.
      def hotfix_msys_openssl4!(ruby_source_dir, patch_path = nil) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
        ext_dir = File.join(ruby_source_dir, "ext", "openssl")
        version_rb = File.join(ext_dir, "lib", "openssl", "version.rb")
        unless File.exist?(version_rb)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{ext_dir}: #{version_rb} does not exist.", 107)
        end

        version = File.read(version_rb)[/VERSION\s*=\s*"([^"]+)"/, 1]
        kit = MSYS_OPENSSL4_COMPAT_KITS[version]
        return unless kit

        kit_patch, marker_file, marker = kit
        marker_path = File.join(ext_dir, marker_file)
        unless File.exist?(marker_path)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{ext_dir}: #{marker_file} does not exist.", 107)
        end
        return if File.read(marker_path).include?(marker)

        puts "   ... applying the openssl gem OpenSSL 4.x compatibility patch (msys, gem #{version})"
        staged = parse_unified_patch(File.read(patch_path || kit_patch)).map do |relative, hunks|
          path = File.join(ruby_source_dir, relative)
          unless File.exist?(path)
            raise TebakoRuntimeBuilder::Error.new(
              "#{path}: missing for the openssl gem OpenSSL 4.x compatibility patch", 130
            )
          end
          [path, apply_unified_hunks(File.read(path), hunks, path)]
        end
        staged.each { |path, content| File.write(path, content) }
      end

      # Parse the unified diff into { relative_path => [{old_start, old_lines,
      # new_lines}, ...] }. Paths in the resource carry a/ and b/ prefixes.
      def parse_unified_patch(text) # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
        patches = {}
        current = nil
        hunk = nil
        text.each_line do |line| # rubocop:disable Metrics/BlockLength
          if line.start_with?("diff ")
            current = nil
            hunk = nil
          elsif line.start_with?("--- ")
            current = line.delete_prefix("--- a/").split("\t").first.strip
            patches[current] ||= []
            hunk = nil
          elsif line.start_with?("+++ ")
            next
          elsif (match = line.match(/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/))
            hunk = { old_start: match[1].to_i, old_lines: [], new_lines: [] }
            patches[current] << hunk
          elsif hunk
            case line[0]
            when " "
              hunk[:old_lines] << line[1..]
              hunk[:new_lines] << line[1..]
            when "-" then hunk[:old_lines] << line[1..]
            when "+" then hunk[:new_lines] << line[1..]
            when "\\" then next
            else
              raise TebakoRuntimeBuilder::Error.new(
                "unrecognized line in the openssl gem OpenSSL 4.x compatibility patch: #{line.inspect}", 130
              )
            end
          end
        end
        patches
      end

      # Apply parsed hunks to one file's contents. Uses the expected line offset
      # first (tracking the delta of earlier hunks) and falls back to a unique
      # whole-file context match; no match or ambiguity raises loudly.
      def apply_unified_hunks(contents, hunks, path) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        lines = contents.lines
        offset = 0
        hunks.each do |hunk|
          old_lines = hunk[:old_lines]
          new_lines = hunk[:new_lines]
          predicted = [hunk[:old_start] - 1 + offset, 0].max
          index = locate_hunk(lines, old_lines, predicted)
          unless index
            raise TebakoRuntimeBuilder::Error.new(
              "#{path}: openssl gem OpenSSL 4.x compatibility hunk at -#{hunk[:old_start]} does not apply -- " \
              "the pre-patched ext/openssl changed; revisit the msys OpenSSL 4.x hot-patch", 130
            )
          end
          lines[index, old_lines.length] = new_lines
          offset += new_lines.length - old_lines.length
        end
        lines.join
      end

      def locate_hunk(lines, old_lines, predicted) # rubocop:disable Metrics/AbcSize
        return [predicted, lines.length].min if old_lines.empty?

        matches_at = lambda do |index|
          index <= lines.length - old_lines.length && lines[index, old_lines.length] == old_lines
        end
        return predicted if matches_at.call(predicted)

        hits = (0..(lines.length - old_lines.length)).select { |index| matches_at.call(index) }
        hits.length == 1 ? hits.first : nil
      end

      # Dispatch rb_w32_fd_is_text for libtfs token fds through
      # tebako_fd_is_embedded (MSYS_FD_IS_TEXT_* above). Same shape as the
      # other msys hot-patches: idempotent on re-run (the msys pass-2
      # overlay re-runs prepare), loud when the anchor drifts (the
      # pre-patched source changed -- the fix landed in tamatebako/ruby, or
      # the macro block moved). Every msys scenario tree carries the io.c
      # shim block the anchor lives in.
      def hotfix_msys_fd_is_text!(io_c) # rubocop:disable Metrics/MethodLength
        unless File.exist?(io_c)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{io_c} because it does not exist.", 107)
        end

        contents = File.read(io_c)
        return if contents.include?(MSYS_FD_IS_TEXT_MARKER)
        return unless contents.include?("tfs_close")

        anchor_count = contents.scan(MSYS_FD_IS_TEXT_ANCHOR).length
        unless anchor_count == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{io_c}: expected exactly one fd dispatch macro anchor, found #{anchor_count} -- " \
            "the pre-patched io.c changed; revisit the msys rb_w32_fd_is_text hot-patch", 130
          )
        end

        puts "   ... dispatching rb_w32_fd_is_text through tebako_fd_is_embedded in io.c (msys)"
        File.write(io_c, contents.sub(MSYS_FD_IS_TEXT_ANCHOR, MSYS_FD_IS_TEXT_REPLACEMENT))
      end

      # The DLL export fragment (issue #40): the tebako_* definitions of
      # the archives the DLL links (the staged link unit's scoped libtfs.a
      # AND libtebako_driver.a -- the exe binds tebako_driver_boot and the
      # compat getters (tebako_mount_point & co.) from the DLL; the v1
      # link's C++ libtfs.a alone), written as a .def fragment the
      # mkexports rule appends to the generated x64-ucrt-ruby<ABI>.def.
      # Derived by nm at prepare time -- a hand list would drift against
      # the link unit silently. Functions go bare, data symbols with the
      # DATA keyword (PE imports of data need it).
      def write_dll_exports_fragment!(ruby_source_dir, deps_lib_dir) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize, Metrics/CyclomaticComplexity
        lines = dll_export_source_archives(deps_lib_dir).flat_map do |archive|
          out = TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["nm", "-g", "--defined-only", archive])
          out.lines.filter_map do |line|
            fields = line.split
            next unless fields.length >= 3

            type = fields[-2]
            # COFF x64 names carry no prefix; the leading underscore is the
            # i386 PE (and mach-O) decoration -- normalize before matching
            name = fields[-1].delete_prefix("_")
            next unless name.start_with?("tebako_")
            # tebako_main is the exe's own entry (the fs TU shim, the S51
            # provenance contract): exported from the DLL it would win the
            # exe's own reference at LIBRUBYARG and the shim member would
            # never pull -- the driver's tebako_main member stays DLL-internal.
            next if name == "tebako_main"

            case type.upcase
            when "T", "W" then name
            when "D", "B", "C", "R", "S", "V" then "#{name} DATA"
            end
          end
        end.uniq.sort
        if lines.empty?
          raise TebakoRuntimeBuilder::Error.new(
            "the link unit defines no tebako_* symbols -- the link unit drifted; " \
            "the ruby DLL would export no tebako surface (issue 40)", 130
          )
        end

        path = File.join(ruby_source_dir, MSYS_DLL_EXPORTS_FRAGMENT)
        puts "   ... writing the DLL export fragment (#{lines.length} tebako_* symbols)"
        File.write(path, "#{lines.join("\n")}\n")
      end

      # The archives whose tebako_* surface the DLL exports: the staged
      # Rust link unit's (TEBAKO_RUST_LIBDIR, normalized like
      # Mlibs#rust_libdir -- the workflow passes a Windows-form path), else
      # the deps provisioning's C++ libtfs.a (the v1 link, whose C++ driver
      # is exe code and exports nothing).
      def dll_export_source_archives(deps_lib_dir) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        rust_libdir = ENV.fetch("TEBAKO_RUST_LIBDIR", nil)&.tr("\\", "/")
        candidates = []
        if rust_libdir && !rust_libdir.empty?
          candidates << File.join(rust_libdir, "libtfs.a")
          candidates << File.join(rust_libdir, "libtebako_driver.a")
        else
          candidates << File.join(deps_lib_dir, "libtfs.a")
        end
        missing = candidates.reject { |path| File.file?(path) }
        unless missing.empty?
          raise TebakoRuntimeBuilder::Error.new(
            "no libtfs/driver archive to derive the DLL export fragment from (missing: #{missing.join(", ")}) -- " \
            "stage the link unit (TEBAKO_RUST_LIBDIR) or let the libtfs provisioning deploy", 112
          )
        end

        candidates
      end

      # Strip the vendored dllexport .drectve directives from the scoped
      # link-unit archives (MSYS_SCOPED_EXPORT_DIRECTIVE above): the same
      # archive set the fragment derives from, which is exactly the
      # arscope-scoped set -- the hazard surface of renamed symbols with
      # stale directive strings. Idempotent: a clean archive scans clean
      # (the pass-2 overlay re-runs prepare).
      def strip_scoped_archive_dll_exports!(deps_lib_dir)
        stripped = dll_export_source_archives(deps_lib_dir).sum do |archive|
          strip_archive_dll_exports!(archive)
        end
        puts "   ... stripping vendored dllexport .drectve directives (#{stripped} member(s) stripped)"
      end

      # Byte-scan every member for the export-directive markers and
      # objcopy-strip only the offenders, then RE-BUILD the archive from
      # the member set when any fired. The member walk is a pure-Ruby ar
      # parse, not `ar t`/`ar x`: the merged unit carries DUPLICATE member
      # names (the vendored deps converge on error.cpp.obj, xxhash.c.obj,
      # ...), which `ar x` silently overwrites onto one another; and GNU
      # ar's in-place replace rejects the arscope index flavor ("ar: ...
      # malformed archive" -- the v2.8.24 windows legs), so no `ar r`
      # either. No COFF tool is probed for a clean archive (the dev
      # platforms have none, and the pass-2 overlay re-run is exactly
      # that case).
      def strip_archive_dll_exports!(archive)
        Dir.mktmpdir do |dir|
          members = extract_archive_members(archive, dir)
          offenders = members.select do |member|
            File.binread(member[:file]).match?(MSYS_SCOPED_EXPORT_DIRECTIVE)
          end
          next 0 if offenders.empty?

          offenders.each { |member| strip_member_dll_exports!(member[:file]) }
          rebuild_archive!(archive, dir, members.map { |member| File.basename(member[:file]) })
          offenders.length
        end
      end

      # The ar format, walked by offset ("!<arch>\n" + 60-byte headers):
      # both long-name flavors (BSD "#1/<len>" prefixing the data, the
      # GNU "//" string table referenced as "/<offset>") and both index
      # spellings ("/", "__.SYMDEF*"), the pseudo-members skipped -- the
      # rebuild's ranlib writes a fresh index. Duplicate member names are
      # uniquified on disk (name~2.obj): the archive member name is
      # cosmetic to ld (the index resolves symbols), so the rename is
      # lossless for the link. Loud on a truncated/corrupt staged unit.
      def extract_archive_members(archive, dir) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
        data = File.binread(archive)
        unless data.start_with?(AR_MAGIC)
          raise TebakoRuntimeBuilder::Error.new(
            "#{archive}: not an ar archive -- the staged link unit is truncated or corrupt", 112
          )
        end
        members = []
        seen = {}
        long_names = +""
        spans = []
        offset = AR_MAGIC.bytesize
        while offset + AR_HEADER_SIZE <= data.bytesize
          header = data.byteslice(offset, AR_HEADER_SIZE)
          unless header.byteslice(58, 2) == AR_HEADER_TRAILER
            raise TebakoRuntimeBuilder::Error.new(
              "#{archive}: malformed archive (bad member header at offset #{offset}) -- " \
              "the staged link unit is truncated or corrupt", 112
            )
          end
          raw_name = header.byteslice(0, 16).strip
          size = header.byteslice(48, 10).strip.to_i
          payload = offset + AR_HEADER_SIZE
          if raw_name == "//"
            long_names = data.byteslice(payload, size)
          else
            # spans first, resolution second: a producer may lay the
            # long-name table down AFTER the members that reference it
            spans << [raw_name, payload, size]
          end
          offset = payload + size + (size.odd? ? 1 : 0)
        end
        unless data.byteslice(offset..).to_s.delete("\n").empty?
          raise TebakoRuntimeBuilder::Error.new(
            "#{archive}: malformed archive (trailing garbage at offset #{offset}) -- " \
            "the staged link unit is truncated or corrupt", 112
          )
        end
        spans.each do |raw_name, payload, size|
          next if raw_name == "/" # the GNU index: skipped, ranlib rewrites it on rebuild

          name, file_offset, file_size = member_name_and_span(raw_name, data, payload, size, long_names, archive)
          # BSD spells EVERY member #1/<len> (index included) and
          # null-pads the embedded name, so the pseudo-member check
          # runs on the resolved name
          name = name.delete("\0").strip
          next if name.empty? || name.start_with?("__.SYMDEF")

          file = File.join(dir, unique_member_name(name, seen))
          File.binwrite(file, data.byteslice(file_offset, file_size))
          members << { name: name, file: file }
        end
        members
      end

      # One member's real name and data span, resolving the long-name
      # flavors against the string table walked so far.
      def member_name_and_span(raw_name, data, payload, size, long_names, archive) # rubocop:disable Metrics/MethodLength, Metrics/ParameterLists, Metrics/AbcSize
        if raw_name.start_with?("#1/")
          name_length = raw_name[3..].to_i
          [data.byteslice(payload, name_length), payload + name_length, size - name_length]
        elsif raw_name.start_with?("/")
          entry = raw_name[1..].to_i
          # the entry terminator follows the archive flavor: GNU writes
          # "name/\n", the COFF flavor (llvm-ar against COFF objects,
          # every dlltool import library) writes NUL
          stop = [long_names.index("/", entry), long_names.index("\0", entry)].compact.min
          unless stop
            raise TebakoRuntimeBuilder::Error.new(
              "#{archive}: malformed archive (long-name table offset #{entry} out of range) -- " \
              "the staged link unit is truncated or corrupt", 112
            )
          end
          [long_names.byteslice(entry...stop), payload, size]
        else
          [raw_name.chomp("/"), payload, size]
        end
      end

      # The on-disk name for one extracted member: path-safe ("/" cannot
      # ride a real member name), unique within the archive (the merged
      # unit's duplicates get ~2, ~3, ... before the extension).
      def unique_member_name(name, seen)
        sanitized = name.tr("/", "_")
        candidate = sanitized
        count = 2
        while seen.key?(candidate)
          base = sanitized.sub(/(\.[^.]+)\z/, "")
          candidate = "#{base}~#{count}#{sanitized[base.length..]}"
          count += 1
        end
        seen[candidate] = true
        candidate
      end

      # Rewrite one offending member in place: drop every export
      # directive from its .drectve (the section reduces to nothing for
      # the pure-dllexport members -- remove it then). llvm-objcopy is
      # preferred over GNU objcopy: the aarch64 COFF the clangarm64
      # toolchain consumes is beyond the ucrt64 binutils build.
      def strip_member_dll_exports!(object) # rubocop:disable Metrics/MethodLength
        objcopy = coff_tool(%w[llvm-objcopy objcopy])
        unless objcopy
          raise TebakoRuntimeBuilder::Error.new(
            "#{object}: dllexport .drectve directives but no llvm-objcopy/objcopy on PATH to strip them -- " \
            "the scoped link unit cannot link (issue 40, the aws-lc jent class)", 112
          )
        end
        drectve = "#{object}.drectve"
        begin
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            [objcopy, "--dump-section", ".drectve=#{drectve}", object]
          )
        rescue TebakoRuntimeBuilder::Error
          return # the byte-scan hit rode a debug-string lookalike, not a .drectve
        end
        filtered = filter_drectve_exports(File.binread(drectve))
        if filtered.empty?
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture([objcopy, "--remove-section", ".drectve", object])
        else
          File.binwrite(drectve, filtered)
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
            [objcopy, "--update-section", ".drectve=#{drectve}", object]
          )
        end
        FileUtils.rm_f(drectve)
      end

      # Re-create the archive from the (stripped) member set: batched
      # quick-appends (the CreateProcess 32k command-line ceiling), one
      # ranlib for the index, the fresh archive moved over the staged
      # one. The tool flavor prefers llvm (clangarm64's aarch64 COFF is
      # beyond the ucrt64 binutils build); ld consumes either index
      # dialect.
      def rebuild_archive!(archive, dir, member_names) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize
        archiver = coff_tool(%w[llvm-ar ar])
        ranlib = coff_tool(archiver&.start_with?("llvm-") ? %w[llvm-ranlib ranlib] : %w[ranlib llvm-ranlib])
        unless archiver && ranlib
          raise TebakoRuntimeBuilder::Error.new(
            "#{archive}: dllexport directives stripped but no llvm-ar/ar + ranlib on PATH to rebuild " \
            "the archive -- the scoped link unit cannot link (issue 40, the aws-lc jent class)", 112
          )
        end
        fresh = "__tebako_rebuilt.a"
        member_names.each_slice(200) do |batch|
          # rc, not q: every extracted name is unique post-uniquification,
          # so replace never fires, and llvm-ar's q leaves a stale index
          # member per batch behind (the double-index layout)
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture([archiver, "rc", fresh] + batch, chdir: dir)
        end
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture([ranlib, File.join(dir, fresh)])
        FileUtils.chmod(File.stat(archive).mode, File.join(dir, fresh))
        FileUtils.mv(File.join(dir, fresh), File.expand_path(archive))
      end

      # The first candidate on PATH (bare command name), nil when none.
      # Probes the filesystem -- ar has no portable --version.
      def coff_tool(candidates)
        candidates.find do |tool|
          ENV.fetch("PATH").split(File::PATH_SEPARATOR).any? do |dir|
            ["", ".exe"].any? { |ext| File.executable?(File.join(dir, "#{tool}#{ext}")) }
          end
        end
      end

      # Append the fragment to the mkexports .def generation rule in
      # cygwin/GNUmakefile.in (MSYS_DLL_EXPORTS_* above). Same shape as the
      # other msys hot-patches: idempotent on re-run (the pass-2 overlay
      # replaces GNUmakefile.in and prepare re-runs), loud when the anchor
      # drifts (the released pre-patched source changed).
      def hotfix_msys_dll_exports!(gnu_makefile_in) # rubocop:disable Metrics/MethodLength
        unless File.exist?(gnu_makefile_in)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{gnu_makefile_in} because it does not exist.", 107)
        end

        contents = File.read(gnu_makefile_in)
        return if contents.include?(MSYS_DLL_EXPORTS_FRAGMENT)

        anchor_count = contents.scan(MSYS_DLL_EXPORTS_ANCHOR).length
        unless anchor_count == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{gnu_makefile_in}: expected exactly one mkexports rule anchor, found #{anchor_count} -- " \
            "the pre-patched GNUmakefile.in changed; revisit the msys DLL exports hot-patch (issue 40)", 130
          )
        end

        puts "   ... appending the tebako_* export fragment to the mkexports rule (msys, issue 40)"
        File.write(gnu_makefile_in, contents.sub(MSYS_DLL_EXPORTS_ANCHOR, MSYS_DLL_EXPORTS_PATCHED))
      end

      # Move LIBRUBYARG inside the exe link's --start-group (MSYS_EXE_LINK_ORDER_*
      # above). Same shape as the other msys hot-patches: idempotent on re-run,
      # loud when the anchor drifts (the released pre-patched source changed).
      def hotfix_msys_exe_link_order!(gnu_makefile_in) # rubocop:disable Metrics/MethodLength
        unless File.exist?(gnu_makefile_in)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{gnu_makefile_in} because it does not exist.", 107)
        end

        contents = File.read(gnu_makefile_in)
        return if contents.include?(MSYS_EXE_LINK_ORDER_PATCHED)

        anchor_count = contents.scan(MSYS_EXE_LINK_ORDER_ANCHOR).length
        unless anchor_count >= 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{gnu_makefile_in}: expected at least one exe link rule anchor, found #{anchor_count} -- " \
            "the pre-patched GNUmakefile.in changed; revisit the msys exe link order hot-patch (issue 40)", 130
          )
        end

        puts "   ... moving LIBRUBYARG inside the exe link's --start-group (msys, issue 40)"
        File.write(gnu_makefile_in, contents.gsub(MSYS_EXE_LINK_ORDER_ANCHOR, MSYS_EXE_LINK_ORDER_PATCHED))
      end

      # Rewrite mkexports.rb's pipe-string IO.foreach as the array-form
      # IO.popen (MSYS_MKEXPORTS_* above). Same shape as the other msys
      # hot-patches: idempotent on re-run (the array form is its own
      # marker -- upstream's already-fixed lines carry it too), loud when
      # neither the marker nor exactly one anchor matches (the released
      # pre-patched source changed).
      def hotfix_msys_mkexports_popen!(mkexports_rb) # rubocop:disable Metrics/MethodLength
        unless File.exist?(mkexports_rb)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{mkexports_rb} because it does not exist.", 107)
        end

        contents = File.read(mkexports_rb)
        return if contents.include?(MSYS_MKEXPORTS_POPEN_MARKER)

        anchor_count = MSYS_MKEXPORTS_FOREACH_ANCHORS.sum { |anchor| contents.scan(anchor).length }
        unless anchor_count == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{mkexports_rb}: expected exactly one mkexports pipe-foreach anchor, found #{anchor_count} -- " \
            "the pre-patched mkexports.rb changed; revisit the msys mkexports popen hot-patch (issue 40)", 130
          )
        end

        anchor = MSYS_MKEXPORTS_FOREACH_ANCHORS.find { |candidate| contents.include?(candidate) }
        puts "   ... rewriting mkexports.rb's pipe-string IO.foreach as array-form IO.popen " \
             "(ruby 4 baseruby, msys, issue 40)"
        File.write(mkexports_rb, contents.sub(anchor, MSYS_MKEXPORTS_POPEN))
      end

      # Swap miniruby's $(MAINLIBS) for the full static $(TEBAKO_MINILIBS)
      # in template/Makefile.in and define the variable at the file's end
      # (MSYS_MINIRUBY_LIBS_ANCHOR / MSYS_MINILIBS_MARKER above): in the
      # shared build MAINLIBS is the exe side (import library, no closure)
      # and miniruby must carry its own static closure -- a DLL dependency
      # would be a make cycle through builtin_binary.inc. The definition
      # lands at the file's end: make expands recursive variables at use
      # time, so position is free and no line anchor is needed. Idempotent
      # (the pass-2 overlay does not touch template/Makefile.in), loud on
      # anchor drift (the miniruby recipe moved).
      def hotfix_msys_miniruby_libs!(makefile_in, minilibs) # rubocop:disable Metrics/MethodLength
        unless File.exist?(makefile_in)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{makefile_in} because it does not exist.", 107)
        end

        contents = File.read(makefile_in)
        return if contents.include?(MSYS_MINILIBS_MARKER)

        anchor_count = contents.scan(MSYS_MINIRUBY_LIBS_ANCHOR).length
        unless anchor_count == 1
          raise TebakoRuntimeBuilder::Error.new(
            "#{makefile_in}: expected exactly one miniruby recipe anchor, found #{anchor_count} -- " \
            "the pre-patched template/Makefile.in changed; revisit the msys miniruby libs hot-patch (issue 40)", 130
          )
        end

        puts "   ... linking miniruby with the full static TEBAKO_MINILIBS (msys, issue 40)"
        patched = contents.sub(MSYS_MINIRUBY_LIBS_ANCHOR,
                               MSYS_MINIRUBY_LIBS_ANCHOR.sub("$(MAINLIBS)", "$(TEBAKO_MINILIBS)"))
        File.write(makefile_in, "#{patched}\n# The msys shared build (issue 40): miniruby's full static library set\n" \
                                "#{MSYS_MINILIBS_MARKER} = #{minilibs}\n")
      end

      def substitute_config_status!(config_status, mlibs, solibs = nil, minilibs = nil) # rubocop:disable Metrics/MethodLength
        unless File.exist?(config_status)
          raise TebakoRuntimeBuilder::Error.new("Could not patch #{config_status} because it does not exist.",
                                                107)
        end

        puts "   ... substituting MAINLIBS in #{config_status}"
        subst = "S[\"MAINLIBS\"]=\"#{mlibs}\""
        contents = File.read(config_status)
        # Key-anchored wholesale rewrite (the block form of sub!: no
        # backreference interpretation of the mlibs list). The stock
        # MAINLIBS value is not stable across ruby lines (4.0 dropped -lz
        # from the gnu default), so the match must not name a value.
        # Idempotent: a rebuild re-runs this pass over an
        # already-substituted config.status.
        substituted = contents.include?(subst) ||
                      !contents.sub!(/^S\["MAINLIBS"\]=.*$/) { subst }.nil?
        puts "Warning: no config.status MAINLIBS pattern matched; the substitution did not happen" unless substituted

        # The msys shared build (issue #40): SOLIBS feeds the ruby DLL's
        # link. configure writes S["SOLIBS"]="$(MAINLIBS)"; the substitution
        # rewrites the line wholesale (key-anchored, idempotent) so the
        # closure never lands in the exe side's MAINLIBS by reference.
        substitute_solibs!(contents, solibs) if solibs
        substitute_librubyarg_static!(contents, minilibs) if minilibs
        File.write(config_status, contents)
        nil
      end

      def substitute_solibs!(contents, solibs)
        puts "   ... substituting SOLIBS (the ruby DLL closure, issue 40)"
        subst = "S[\"SOLIBS\"]=\"#{solibs}\""
        done = contents.include?(subst) || !contents.sub!(/^S\["SOLIBS"\]=.*$/, subst).nil?
        puts "Warning: no config.status SOLIBS line matched; the DLL closure substitution did not happen" unless done
      end

      # The mkmf conftest link (every extconf link-type probe) rides
      # LIBRUBYARG_STATIC; its stock value pulls only the exe-side
      # MAINLIBS, which by design carries no closure on msys (the closure
      # is the DLL's SOLIBS). Every link-type probe then failed on the
      # tebako_fs_* references from libruby-static — ext/socket's
      # socketpair probe answered no, socket.c compiled
      # rsock_sock_s_socketpair out, and the ucrt DLL link died on
      # unixsocket.o's dangling reference. Feed the probes miniruby's
      # full static set (the same closure the DLL carries); only probes
      # read LIBRUBYARG_STATIC — per-ext Makefiles never embed it.
      def substitute_librubyarg_static!(contents, minilibs)
        puts "   ... substituting LIBRUBYARG_STATIC (the mkmf probe closure, issue 40)"
        subst = "S[\"LIBRUBYARG_STATIC\"]=\"-Wl,-rpath,$(libdir) -L$(libdir) -l$(RUBY_SO_NAME)-static #{minilibs}\""
        done = contents.include?(subst) ||
               !contents.sub!(/^S\["LIBRUBYARG_STATIC"\]=.*$/) { subst }.nil?
        return if done

        puts "Warning: no config.status LIBRUBYARG_STATIC line matched; the probe closure substitution did not happen"
      end

      # Tarball extraction skews mtimes (cmake's tar assigns extraction
      # time with nanosecond skew, so configure.ac can land NEWER than
      # configure): the first make then "helpfully" regenerates configure
      # via autoconf, the config.status target's --recheck re-runs it, and
      # the postconfigure MAINLIBS substitution is wiped before the ext
      # probes see it — every link-type mkmf probe then fails on the
      # tebako_fs_* references from libruby-static, which only 4.0.x's
      # headers escalate to a hard error (json's parser.c fallback vs the
      # now-public rb_hash_bulk_insert declaration). Pin configure ahead
      # of its inputs; tarball builds never re-autoconf.
      #
      # The config.status pin is for the msys pass-2: the overlay re-
      # extracts the sources with fresh mtimes, so the config.status
      # prereqs (enc/Makefile.in, version.h, abi.h) land NEWER than the
      # pass-1-substituted config.status and the recheck reverts the
      # closure substitution before the DLL link (the ucrt tebako_fs_*
      # undefined-reference failure). Keep config.status ahead of its
      # prereqs when it exists (pass 1 has none yet — configure makes it).
      def pin_autotools_timestamps!(ruby_source_dir)
        FileUtils.touch(File.join(ruby_source_dir, "configure"))
        config_status = File.join(ruby_source_dir, "config.status")
        FileUtils.touch(config_status) if File.exist?(config_status)
      end

      # Compile and archive the toolchain stub driver as
      # <deps_lib_dir>/libtebako-fs.a (the deps lib dir precedes the CMake
      # binary dir in the ruby link flags, so the stub wins the toolchain
      # link; it is removed by the toolchain pass)
      def build_toolchain_stub(platform, deps_lib_dir, mount_point, cc, ruby_ver) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize, Metrics/CyclomaticComplexity
        puts "   ... building the toolchain stub libtebako-fs.a"
        FileUtils.mkdir_p(deps_lib_dir)
        obj = File.join(deps_lib_dir, "tebako-toolchain-stub.o")
        lib = File.join(deps_lib_dir, "libtebako-fs.a")
        defines = ["-DTEBAKO_STUB_MOUNT_POINT=\"#{mount_point}\""]
        # ruby >= 3.3 defines rb_w32_pread in win32.c; only the older msys
        # lines need the stub's fallback
        defines << "-DRB_W32_PRE_33" if platform.msys? && !ruby_ver.ruby33?
        # The v2 (Rust driver) link's import library exports the driver's
        # compat getters; the stub drops its copies so the toolchain link
        # has exactly one definition (issue 40, the ld multiple-definition
        # failure). Normalized like Mlibs#rust_libdir (Windows-form paths).
        rust_libdir = ENV.fetch("TEBAKO_RUST_LIBDIR", nil)&.tr("\\", "/")
        defines << "-DTEBAKO_STUB_MINIMAL" if platform.msys? && rust_libdir && !rust_libdir.empty?
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(
          [cc, "-c", TOOLCHAIN_STUB_C, *defines, "-o", obj]
        )
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["ar", "rcs", lib, obj])
        if platform.macos?
          TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["ranlib", "-no_warning_for_no_symbols", "-c", lib])
        end
        FileUtils.rm_f(obj)
      end

      def run_patchelf(src_name, patchelf)
        return if patchelf.nil?

        params = [patchelf, "--remove-needed-version", "libpthread.so.0", "GLIBC_PRIVATE", src_name]
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(params)
      end

      # spec 22 phase 1 (the gnu boot smoke runs OUTSIDE the build
      # container -- on the ubuntu host): ruby 4.0's fiddle is a bundled
      # gem, not an in-tree ext the exe's -l:libffi.a absorbs, and its
      # extconf links the toolchain's SHARED libffi -- DT_NEEDED
      # libffi.so.N makes the shipped runtime depend on the host's
      # libffi, which the audience rule forbids (the ubuntu-24.04 smoke
      # host has no libffi.so.7). RUBY_L_FLAGS puts the deps lib dir
      # first on every ext link line, so staging the toolchain's STATIC
      # archive here makes fiddle.so embed libffi instead of importing
      # it. The toolchain query is compiler-driven (-print-file-name):
      # no hardcoded per-platform library paths. Called for linux-gnu
      # only (see the call site for the musl/msys exclusions).
      def stage_static_libffi!(deps_lib_dir, cc)
        resolved = TebakoRuntimeBuilder::BuildHelpers.run_with_capture([cc, "-print-file-name=libffi.a"]).strip
        unless resolved.start_with?("/") && File.file?(resolved)
          raise TebakoRuntimeBuilder::Error.new(
            "the toolchain carries no static libffi (`#{cc} -print-file-name=libffi.a` resolved '#{resolved}') -- " \
            "the bundled-gem fiddle would link the host's shared libffi into the shipped runtime", 130
          )
        end
        FileUtils.cp(resolved, File.join(deps_lib_dir, "libffi.a"))
      end

      def verify_tarball!(tarball, sha256)
        actual = Digest::SHA256.file(tarball).hexdigest
        return if actual == sha256

        raise TebakoRuntimeBuilder::Error.new(
          "#{File.basename(tarball)}: expected SHA256 #{sha256}, got #{actual}", 121
        )
      end

      def extract_overlay(pass2_tarball, work_dir)
        overlay_src = File.join(work_dir, "overlay-src")
        FileUtils.rm_rf(overlay_src, secure: true)
        FileUtils.mkdir_p(overlay_src)
        # GNU tar parses 'D:/...' as a remote host on msys; use the /d/...
        # form there
        args = ["tar", "-xzf", msys_tar_path(pass2_tarball), "-C", msys_tar_path(overlay_src)]
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(args)
        root = Dir.children(overlay_src).map { |child| File.join(overlay_src, child) }
                  .find { |path| File.directory?(path) }
        raise TebakoRuntimeBuilder::Error.new("overlay tarball carries no source tree", 130) if root.nil?

        root
      end

      def msys_tar_path(path)
        return path unless TebakoRuntimeBuilder::Platform.new.msys?

        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["cygpath", "-u", path]).strip
      end

      def overlay_differing_files(root, ruby_source_dir)
        replaced = 0
        Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).each do |src|
          next unless File.file?(src)

          dest = File.join(ruby_source_dir, src.delete_prefix("#{root}/"))
          next if File.file?(dest) && FileUtils.compare_file(src, dest)

          FileUtils.mkdir_p(File.dirname(dest))
          FileUtils.cp(src, dest)
          replaced += 1
        end
        replaced
      end

      # msys only (issue #40): stage the ruby DLL the shared build just
      # linked next to the runtime executable, under the PACKAGE's name
      # (<runtime>.dll -- unique per leg: two same-ABI legs share the PE
      # name <cpu>-ucrt-ruby<ABI>.dll and would collide in the merged release
      # workspace). The PE-named file the exe's imports resolve is
      # materialized next to the exe by whoever runs it (the boot smoke
      # does it in-leg; the store entry does it at install time -- the
      # manifest's dll.install_as flows the name). Exactly one DLL must
      # exist in the build tree -- none means the --enable-shared build
      # regressed, several means a stale tree; a differently named one
      # means ruby configure's RUBY_SO_NAME moved (update
      # RubyVersion#msys_dll_name, its single owner in the factory).
      def stage_ruby_dll(ruby_ver, ruby_source_dir, output, host_id) # rubocop:disable Metrics/MethodLength, Metrics/AbcSize
        candidates = Dir.glob(File.join(ruby_source_dir, "*-ucrt-ruby*.dll"))
        expected = ruby_ver.msys_dll_name(host_id)
        unless candidates.length == 1 && File.basename(candidates.first) == expected
          raise TebakoRuntimeBuilder::Error.new(
            "expected the shared build's #{expected} under #{ruby_source_dir}, found " \
            "#{candidates.map { |p| File.basename(p) }.join(", ").then { |s| s.empty? ? "no ruby DLL" : s }} " \
            "(issue 40)", 130
          )
        end

        dest = "#{output.sub(/\.exe\z/, "")}.dll"
        TebakoRuntimeBuilder::Stripper.strip_file(candidates.first, dest)
        puts "Created tebako runtime ruby DLL at \"#{dest}\" (installs as #{expected})"
      end

      # With the common.mk exts.mk/extinit.c dependency present from the
      # start (the gem applied it only for the final, stable build), the
      # first full make can race the regenerated extinit.o away from a
      # parallel ruby link ('no such file or directory: ext/extinit.o' --
      # timing-dependent; observed on the 3-core CI runners). A parallel
      # make can ALSO race an ext's extconf probe against the still-
      # assembling static libruby: the probe's link test then answers
      # false for a function ruby really exports (json's
      # rb_hash_bulk_insert / rb_str_to_interned_str, strscan's
      # rb_reg_onig_match), the vendored compat shim compiles in its
      # place, and clang-18 hard-errors on 'static declaration follows
      # non-static declaration'. A plain -j1 retry reuses the racy ext
      # Makefile and fails identically, so the fallback first removes the
      # ext build state -- every ext re-runs extconf serially, against a
      # finished libruby, and the probe answers truthfully.
      def run_make_with_serial_fallback(args)
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(args)
      rescue TebakoRuntimeBuilder::Error
        puts "   ... parallel make failed (possible exts.mk/extinit.c cascade race); " \
             "cleaning ext state and retrying serially"
        clean_ext_build_state
        TebakoRuntimeBuilder::BuildHelpers.run_with_capture(args[0..-2] + ["-j1"])
      end

      # Force every extension to re-run extconf: the per-ext Makefiles
      # carry the probe results a racy parallel make may have produced
      # against a partial libruby, and the compiled ext objects must go
      # with them (make does not rebuild an up-to-date .o on a flags-only
      # change). The exts.mk/extinit cascade products regenerate. The
      # .ext/include tree is NOT touched — it holds the generated
      # ruby/config.h the main build needs, not probe results.
      def clean_ext_build_state
        require "fileutils"
        FileUtils.rm_f(Dir.glob(File.join("ext", "**", "Makefile")))
        FileUtils.rm_f(Dir.glob(File.join("ext", "**", "*.o")))
        FileUtils.rm_f(["exts.mk", "ext/extinit.c", "ext/extinit.o"])
      end

      # Rewrite the two prefix lines of the GENERATED rbconfig.rb (every
      # derived path is a $(...) expression evaluated from prefix at load
      # time, so the two lines fully determine the tree). rbconfig.rb is a
      # build artifact produced by the patched tool/mkconfig.rb -- rewriting
      # it is the consumer-side equivalent of the gem's "patch mkconfig.rb
      # after the toolchain install" ordering, not a source patch. Callers
      # remove verconf.h/loadpath.o afterwards so the next make regenerates
      # them from the rewritten rbconfig.rb (their make chain keys on the
      # .rbconfig.time stamp, which does not fire here).
      def rewrite_rbconfig_prefix!(rbconfig, dir) # rubocop:disable Metrics/MethodLength
        unless File.exist?(rbconfig)
          raise TebakoRuntimeBuilder::Error.new("Could not rewrite #{rbconfig} because it does not exist.",
                                                107)
        end

        lines = {
          'CONFIG["prefix"]' => "  CONFIG[\"prefix\"] = (TOPDIR || DESTDIR + \"#{dir}\")",
          'CONFIG["RUBY_EXEC_PREFIX"]' => "  CONFIG[\"RUBY_EXEC_PREFIX\"] = \"#{dir}\""
        }
        contents = File.read(rbconfig)
        lines.each do |key, line|
          next if contents.gsub!(/^ *#{Regexp.escape(key)} = .*$/, line)

          raise TebakoRuntimeBuilder::Error.new("#{rbconfig} carries no #{key} line to rewrite", 130)
        end
        File.write(rbconfig, contents)
      end
    end
  end
end
