# frozen_string_literal: true

require "spec_helper"
require "yaml"

# Runtime boot-smoke class (roadmap item 19): boots ONE built runtime
# executable per example and asserts the memfs syscall surface from inside
# the packaged context -- the statx/fcntl/flock drift class, caught per
# runtime at build time, before tebako-rs users boot the package.
#
# The boot is the spec-17 smoke form (spec 17 §1: "With images but NO
# --tebako-entry at all, the boot mounts and starts the interpreter with
# its own args"): TEBAKO_RUNTIME_IMAGE names the leg's own .tfs and the
# probe preloaded through RUBYOPT executes inside the packaged context.
# Beyond the syscall surface the class gates the upload on:
#   * code execution FROM the mount (the default-gem require resolves
#     inside the memfs -- "boots + runs ruby from the image"),
#   * the openssl native-extension canary (issue #40; each leg records
#     its expectation as TEBAKO_SMOKE_EXPECT_OPENSSL in
#     _build-platform.yml and the class fails on any drift, either way),
#   * the deploy-direction IO.copy_stream (the io.c zero-copy EBADF
#     class -- only a real run exposes it),
#   * the era-2 release card next to the package plus the driver's
#     compiled-in contract version export, pinned against contract.yml
#     (the manifest entry's contract fields, validated BEFORE upload --
#     the corrupt-manifest incident class).
#
# Point TEBAKO_RUNTIME_ROOT at a runtime root (a directory holding exactly
# one tebako-runtime-* executable, e.g. a build leg's runtime-packages/, or
# the executable path itself) and run:
#   bundle exec rspec --tag boot_smoke
# Without the variable the integration examples skip in a plain run and
# fail loudly when the class is targeted explicitly. CI runs the tag per
# freshly built runtime before the artifact upload.
RSpec.describe TebakoRuntimeBuilder::BootSmoke, :boot_smoke do
  describe "artifact resolution" do
    it "parses the runtime artifact name" do
      artifact = described_class::Artifact.new("tebako-runtime-0.15.9-3.3.7-linux-gnu-x86_64")
      expect(artifact.tebako_version).to eq("0.15.9")
      expect(artifact.ruby_version).to eq("3.3.7")
      expect(artifact.platform_id).to eq("linux-gnu-x86_64")
      expect(artifact.ruby_major).to eq(3)
    end

    it "parses the post-tebako#716 artifact name (the language segment is transparent to the parse)" do
      artifact = described_class::Artifact.new("tebako-runtime-0.17.0-ruby-4.0.7-macos-arm64")
      expect(artifact.tebako_version).to eq("0.17.0")
      expect(artifact.ruby_version).to eq("4.0.7")
      expect(artifact.platform_id).to eq("macos-arm64")
      expect(artifact.ruby_major).to eq(4)
    end

    it "parses a windows .exe artifact name" do
      artifact = described_class::Artifact.new("tebako-runtime-0.15.9-3.3.7-windows-ucrt64.exe")
      expect(artifact.platform_id).to eq("windows-ucrt64")
    end

    it "parses a post-tebako#716 windows .exe artifact name" do
      artifact = described_class::Artifact.new("tebako-runtime-0.17.0-ruby-3.4.10-windows-ucrt64.exe")
      expect(artifact.tebako_version).to eq("0.17.0")
      expect(artifact.ruby_version).to eq("3.4.10")
      expect(artifact.platform_id).to eq("windows-ucrt64")
    end

    it "parses a prerelease ruby version in the artifact name" do
      artifact = described_class::Artifact.new("tebako-runtime-0.17.25-ruby-4.1.0-preview2-macos-arm64")
      expect(artifact.tebako_version).to eq("0.17.25")
      expect(artifact.ruby_version).to eq("4.1.0-preview2")
      expect(artifact.platform_id).to eq("macos-arm64")
      expect(artifact.ruby_major).to eq(4)
      expect(artifact.ruby_base_version).to eq("4.1.0")
    end

    it "rejects a name that is not a runtime artifact" do
      expect { described_class::Artifact.new("tfs-ruby-3.3.7-src.tar.gz") }
        .to raise_error(TebakoRuntimeBuilder::Error, /not a tebako runtime artifact name/)
    end

    it "resolves the single runtime executable in a directory, ignoring images" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "tebako-runtime-0.15.9-3.3.7-macos-arm64")
        FileUtils.touch(exe)
        FileUtils.touch("#{exe}.tfs")
        expect(described_class.new(dir).executable).to eq(exe)
      end
    end

    it "ignores the sidecar markers (abi facet, era-2 contract card, trust markers, the package-named ruby DLL)" do
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "tebako-runtime-0.15.9-3.1.6-windows-ucrt64")
        FileUtils.touch(exe)
        FileUtils.touch("#{exe}.tfs")
        FileUtils.touch("#{exe}.abi")
        FileUtils.touch("#{exe}.contract.yaml")
        FileUtils.touch("#{exe}.sha256")
        FileUtils.touch("#{exe}.origin")
        FileUtils.touch("#{exe}.dll")
        expect(described_class.new(dir).executable).to eq(exe)
      end
    end

    it "fails loudly when the root holds no runtime executable" do
      Dir.mktmpdir do |dir|
        expect { described_class.new(dir).executable }
          .to raise_error(TebakoRuntimeBuilder::Error, /no tebako runtime executable/)
      end
    end

    it "fails loudly when the root holds several runtime executables" do
      Dir.mktmpdir do |dir|
        FileUtils.touch(File.join(dir, "tebako-runtime-0.15.9-3.3.7-macos-arm64"))
        FileUtils.touch(File.join(dir, "tebako-runtime-0.15.9-4.0.6-macos-arm64"))
        expect { described_class.new(dir).executable }
          .to raise_error(TebakoRuntimeBuilder::Error, /several runtime executables/)
      end
    end
  end

  describe TebakoRuntimeBuilder::BootSmoke::InterposeFixture do
    def with_env(vars)
      old = vars.to_h { |key, _| [key, ENV.fetch(key, nil)] }
      vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      yield
    ensure
      old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    it "names every tried path when no stashed ruby headers resolve" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          with_env("TEBAKO_SMOKE_RUBY_HEADERS" => nil) do
            # a POSIX platform pin: the header-resolution naming is the
            # behavior under test, and on an msys host the leg's own
            # platform is refused by the phase-1 POSIX gate first
            fixture = described_class.new(platform: TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu"))
            expect { fixture.image }.to raise_error(TebakoRuntimeBuilder::Error, /no stashed ruby headers.*tried:/m)
          end
        end
      end
    end

    it "honors an explicit TEBAKO_SMOKE_RUBY_HEADERS miss with the same named error" do
      Dir.mktmpdir do |dir|
        with_env("TEBAKO_SMOKE_RUBY_HEADERS" => dir) do
          fixture = described_class.new(platform: TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu"))
          expect { fixture.image }.to raise_error(TebakoRuntimeBuilder::Error, /no stashed ruby headers/)
        end
      end
    end

    it "resolves stashed header candidates to absolute paths" do
      # Consumers spawn builds off the repo root (the magnus fixture's
      # cargo runs with CARGO_TARGET_DIR in a tmpdir) — a relative -I
      # silently resolves against the wrong cwd there (the leg failures
      # behind this test).
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          stash = File.join(dir, ".build", "deps", "stash_3.3.12", "include", "ruby-3.3.0")
          FileUtils.mkdir_p(File.join(stash, "arm64-darwin23", "ruby"))
          FileUtils.touch(File.join(stash, "ruby.h"))
          FileUtils.touch(File.join(stash, "arm64-darwin23", "ruby", "config.h"))
          with_env("TEBAKO_SMOKE_RUBY_HEADERS" => nil) do
            toolchain = TebakoRuntimeBuilder::BootSmoke::InterposeFixture::Toolchain.new
            expect(File.absolute_path?(toolchain.headers_dir)).to be(true)
            expect(File.identical?(toolchain.headers_dir, stash)).to be(true)
            expect(File.identical?(toolchain.arch_dir, File.join(stash, "arm64-darwin23"))).to be(true)
          end
        end
      end
    end

    it "narrows the candidates to the runtime's ABI when several ruby versions lie around" do
      # The 4.0.7 container legs' failure: the image bakes an older
      # generation's stash beside the leg's, and the alphabetical ruby-*
      # glob hands back the wrong version's headers — rb-sys then fails
      # deep in its versioned stable-api layer. The hint comes from the
      # runtime's own rbconfig dump (the magnus fixture passes it).
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          %w[ruby-3.3.0 ruby-4.0.0].each do |abi|
            base = File.join(dir, ".build", "smoke-headers", abi)
            FileUtils.mkdir_p(File.join(base, "x86_64-linux", "ruby"))
            FileUtils.touch(File.join(base, "ruby.h"))
            FileUtils.touch(File.join(base, "x86_64-linux", "ruby", "config.h"))
          end
          with_env("TEBAKO_SMOKE_RUBY_HEADERS" => nil) do
            toolchain = TebakoRuntimeBuilder::BootSmoke::InterposeFixture::Toolchain.new(version_hint: "4.0.0")
            expect(File.identical?(toolchain.headers_dir, File.join(dir, ".build", "smoke-headers", "ruby-4.0.0")))
              .to be(true)
          end
        end
      end
    end

    it "names the ABI requirement when no stash matches the hint" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          stash = File.join(dir, ".build", "smoke-headers", "ruby-3.3.0")
          FileUtils.mkdir_p(File.join(stash, "x86_64-linux", "ruby"))
          FileUtils.touch(File.join(stash, "ruby.h"))
          FileUtils.touch(File.join(stash, "x86_64-linux", "ruby", "config.h"))
          with_env("TEBAKO_SMOKE_RUBY_HEADERS" => nil) do
            toolchain = TebakoRuntimeBuilder::BootSmoke::InterposeFixture::Toolchain.new(version_hint: "4.0.0")
            expect { toolchain.headers_dir }
              .to raise_error(TebakoRuntimeBuilder::Error, /no stashed ruby headers.*ruby-4\.0\.0 ABI/m)
          end
        end
      end
    end

    it "refuses the windows leg by name in phase 1" do
      fixture = described_class.new(platform: TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt"))
      expect { fixture.image }.to raise_error(TebakoRuntimeBuilder::Error, /POSIX-only in spec 22 phase 1/)
    end
  end

  describe TebakoRuntimeBuilder::BootSmoke::MagnusFixture do
    def with_env(vars)
      old = vars.to_h { |key, _| [key, ENV.fetch(key, nil)] }
      vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      yield
    ensure
      old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    def fixture_for(platform)
      described_class.new(platform: platform, executable: "unused")
    end

    it "ships the magnus fixture crate pinned on the magnus 0.9 line" do
      # The pin is the gate's meaning: parsanol 1.0 / the ruby-rust family
      # build on magnus 0.9 + rb-sys 0.9; the lockfile pins the exact tree
      # every leg compiles, and the extern declaration is the issue's
      # internal symbol.
      manifest = File.read(File.join(described_class::CRATE_DIR, "Cargo.toml"))
      lock = File.read(File.join(described_class::CRATE_DIR, "Cargo.lock"))
      lib = File.read(File.join(described_class::CRATE_DIR, "src", "lib.rs"))
      expect(manifest).to include('magnus = "0.9"')
      expect(lock).to match(/name = "magnus"\nversion = "0\.9\.\d+"/)
      expect(lib).to include("ruby_thread_has_gvl_p")
    end

    it "ships a bindgen-time <stdckdint.h> fallback for the smoke host's libclang" do
      # The 4.0.7 linux-gnu legs: the stashed ruby/config.h carries the
      # build container's HAVE_STDCKDINT_H, and the smoke host's libclang
      # — a different generation than the leg's build compiler — may not
      # carry the C23 header, so bindgen dies inside ruby's
      # internal/stdckdint.h. The shim rides -idirafter (searched
      # strictly last) and mirrors ruby's own __builtin overflow
      # fallback branch.
      shim = File.read(File.join(described_class::BINDGEN_SHIM_DIR, "stdckdint.h"))
      expect(shim).to include("__builtin_add_overflow")
      expect(shim).to include("__builtin_sub_overflow")
      expect(shim).to include("__builtin_mul_overflow")
    end

    it "ships a bindgen-time <mm_malloc.h> fallback for the windows legs" do
      # The windows x86_64 legs: msys2's ucrt64 malloc.h angle-includes
      # mm_malloc.h, which mingw-w64 does not ship — msys clang finds it
      # in its resource include, the fixture's bindgen libclang does not,
      # and the rb-sys build script dies at parse. Same -idirafter
      # discipline; parse-only declarations.
      shim = File.read(File.join(described_class::BINDGEN_SHIM_DIR, "mm_malloc.h"))
      expect(shim).to include("_mm_malloc(")
      expect(shim).to include("_mm_free(")
    end

    it "resolves the runner's cargo.exe on the msys legs" do
      # The windows runners keep rust at .../cargo.exe; Ruby's
      # File.executable? never appends the extension, so the msys legs
      # probe both spellings per PATH entry (the hosted runner's PATH
      # carries the windows-form directory). Asserted at the candidate
      # level — CARGO_CANDIDATES (/opt/cargo) legitimately wins where
      # the runner provisions it, so resolution order is not the
      # portable fact; the probed spellings are.
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "cargo.exe")
        File.binwrite(exe, "#!/bin/sh\n")
        File.chmod(0o755, exe)
        expect(File.executable?(exe)).to be(true)
        with_env("TEBAKO_SMOKE_CARGO" => nil, "PATH" => dir) do
          msys = fixture_for(TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt"))
          expect(msys.send(:path_candidates, "cargo")).to include(exe)
          gnu = fixture_for(TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu"))
          paths = gnu.send(:path_candidates, "cargo")
          expect(paths).to all(end_with("/cargo"))
          expect(paths).not_to include(exe)
        end
      end
    end

    it "resolves the bindgen resource dir from the LOADED libclang first (trr#281)" do
      # The VS2022 LLVM tools' libclang carries its version-matched
      # resource headers at <LIBCLANG_PATH>/../lib/clang/<ver>/include —
      # that dir wins over any msys clang probe (the msys clang-23
      # resource dir over-parses the intrinsics headers, the avx512 error
      # class the unconditional-install round proved).
      Dir.mktmpdir do |dir|
        include_dir = File.join(dir, "bin", "..", "lib", "clang", "19", "include")
        FileUtils.mkdir_p(File.expand_path(include_dir))
        msys = fixture_for(TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt"))
        with_env("LIBCLANG_PATH" => File.join(dir, "bin")) do
          expect(msys.msys_clang_resource_dir).to eq(File.dirname(File.expand_path(include_dir)))
        end
        with_env("LIBCLANG_PATH" => nil) do
          # No loaded libclang and no msys clang on this host path set:
          # nil (the probe stays the fallback).
          expect(msys.msys_clang_resource_dir).to(satisfy { |v| v.nil? || File.directory?(File.join(v, "include")) })
        end
      end
    end

    it "shell-quotes the resource dir through BINDGEN_EXTRA_CLANG_ARGS (the VS path has spaces)" do
      # bindgen shlex-splits the env var — a space in the resource dir (the
      # VS tree's "C:/Program Files/…") shatters the flag's value unless
      # the value rides shell-quoted.
      Dir.mktmpdir do |dir|
        spaced = File.join(dir, "with space")
        include_dir = File.join(spaced, "bin", "..", "lib", "clang", "19", "include")
        FileUtils.mkdir_p(File.expand_path(include_dir))
        msys = fixture_for(TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt"))
        with_env("LIBCLANG_PATH" => File.join(spaced, "bin"), "BINDGEN_EXTRA_CLANG_ARGS" => nil) do
          args = msys.send(:bindgen_extra_clang_args)
          expect(args).to include("-resource-dir \"")
          expect(args).to match(/-resource-dir "[^"]*with space[^"]*"/)
        end
      end
    end

    it "ships a bindgen-time <stdalign.h> fallback for the windows legs" do
      # Ruby 4.0's ruby/defines.h angle-includes the C11 header; the
      # fixture's bindgen libclang resolves without a resource dir that
      # carries it (the x86_64-windows 4.0.7 leg). Same -idirafter
      # discipline, parse-only macros.
      shim = File.read(File.join(described_class::BINDGEN_SHIM_DIR, "stdalign.h"))
      expect(shim).to include("alignas _Alignas")
    end

    it "ships a bindgen-time <stdbool.h> fallback for the ruby 3.2 legs" do
      # Ruby 3.2's headers spell C99 bool throughout
      # (ruby/backward/2/bool.h, ruby/internal/special_consts.h); the
      # fixture's bindgen libclang resolves without a resource dir that
      # carries the freestanding header (the x86_64-windows 3.2.11 leg's
      # first publish run: `unknown type name 'bool'`, `undeclared
      # identifier 'true'`). Same -idirafter discipline; the content is
      # the C99 standard's entire stdbool.h.
      shim = File.read(File.join(described_class::BINDGEN_SHIM_DIR, "stdbool.h"))
      expect(shim).to include("bool  _Bool")
      expect(shim).to include("true  1")
      expect(shim).to include("__bool_true_false_are_defined 1")
    end

    it "force-includes <stdbool.h> when the stash's config.h withholds HAVE_STDBOOL_H" do
      # Ruby 3.2's ruby/internal/stdbool.h takes `#include <stdbool.h>`
      # only when the stash's config.h defines HAVE_STDBOOL_H (3.3+
      # includes it unconditionally); a 3.2 stash carrying HAVE__BOOL
      # without it defines neither bool nor true through ruby, and the
      # shim alone cannot help — the TU never includes <stdbool.h>. The
      # force-include resolves through the ordinary search order (the
      # toolchain's real header first, the -idirafter shim last), so
      # __bool_true_false_are_defined is set before ruby.h's first line.
      Dir.mktmpdir do |dir|
        arch = File.join(dir, "x64-mingw-ucrt")
        config_h = File.join(arch, "ruby", "config.h")
        FileUtils.mkdir_p(File.dirname(config_h))
        FileUtils.touch(File.join(dir, "ruby.h"))
        without_it = TebakoRuntimeBuilder::BootSmoke::InterposeFixture::Toolchain.new(headers_dir: dir)
        File.write(config_h, "#define HAVE__BOOL 1\n")
        fixture = fixture_for(TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu"))
        expect(fixture.send(:stdbool_force_include?, without_it)).to be(true)
        with_env("BINDGEN_EXTRA_CLANG_ARGS" => nil) do
          args = fixture.send(:bindgen_extra_clang_args, without_it)
          expect(args).to include("-idirafter #{described_class::BINDGEN_SHIM_DIR}")
          expect(args).to include("-include stdbool.h")
        end

        File.write(config_h, "#define HAVE_STDBOOL_H 1\n#define HAVE__BOOL 1\n")
        with_it = TebakoRuntimeBuilder::BootSmoke::InterposeFixture::Toolchain.new(headers_dir: dir)
        expect(fixture.send(:stdbool_force_include?, with_it)).to be(false)
        with_env("BINDGEN_EXTRA_CLANG_ARGS" => nil) do
          expect(fixture.send(:bindgen_extra_clang_args, with_it)).not_to include("-include stdbool.h")
        end
      end
    end

    it "names every tried path when no cargo resolves" do
      Dir.mktmpdir do |dir|
        with_env("TEBAKO_SMOKE_CARGO" => File.join(dir, "no-such-cargo")) do
          fixture = fixture_for(TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu"))
          expect { fixture.library_path }
            .to raise_error(TebakoRuntimeBuilder::Error, /no cargo for the magnus boot-smoke fixture.*tried:/m)
        end
      end
    end

    it "fails closed on windows/arm64 (the clangarm64 rust target is deliberately unwired)" do
      with_env("TEBAKO_SMOKE_CARGO" => RbConfig.ruby) do
        fixture = fixture_for(TebakoRuntimeBuilder::Platform.new("aarch64-w64-mingw32", "aarch64"))
        expect { fixture.library_path }
          .to raise_error(TebakoRuntimeBuilder::Error, /no rust target wired for msys host 'windows-ucrt-arm64'/)
      end
    end
  end

  describe "#expected_yjit_state (YJIT phase 0)" do
    def with_env(vars)
      old = vars.to_h { |key, _| [key, ENV.fetch(key, nil)] }
      vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      yield
    ensure
      old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    def smoke_for(ostype, ruby_version, arch = "x86_64")
      platform = TebakoRuntimeBuilder::Platform.new(ostype, arch)
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "tebako-runtime-0.16.19-#{ruby_version}-#{platform.host_id}#{platform.exe_suffix}")
        FileUtils.touch(exe)
        yield described_class.new(dir, platform: platform)
      end
    end

    it "expects YJIT on the linux-gnu / linux-musl / macos legs of ruby >= 3.2 (rustc on PATH)" do
      with_env("TEBAKO_SMOKE_EXPECT_YJIT" => nil) do
        smoke_for("x86_64-linux-gnu", "3.3.12") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("aarch64-linux-gnu", "3.2.11", "arm64") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("x86_64-linux-musl", "3.4.10") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("aarch64-linux-musl", "4.0.6", "arm64") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("arm64-darwin", "3.3.12", "arm64") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("x86_64-darwin", "3.2.11") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
      end
    end

    it "expects YJIT on the 3.1 line's x86_64 POSIX legs only (its YJIT_TARGET_OK arms no aarch64)" do
      with_env("TEBAKO_SMOKE_EXPECT_YJIT" => nil) do
        smoke_for("x86_64-linux-gnu", "3.1.6") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("x86_64-darwin", "3.1.7") { |smoke| expect(smoke.expected_yjit_state).to eq("ok") }
        smoke_for("arm64-darwin", "3.1.6", "arm64") { |smoke| expect(smoke.expected_yjit_state).to eq("off") }
        smoke_for("aarch64-linux-musl", "3.1.7", "arm64") { |smoke| expect(smoke.expected_yjit_state).to eq("off") }
      end
    end

    it "records windows off — the open gate (upstream has no mingw YJIT arm in the verified lines)" do
      with_env("TEBAKO_SMOKE_EXPECT_YJIT" => nil) do
        smoke_for("x64-mingw-ucrt", "3.3.12") { |smoke| expect(smoke.expected_yjit_state).to eq("off") }
        smoke_for("x64-mingw-ucrt", "4.0.6") { |smoke| expect(smoke.expected_yjit_state).to eq("off") }
      end
    end
    it "lets a probe round override the derivation via TEBAKO_SMOKE_EXPECT_YJIT" do
      with_env("TEBAKO_SMOKE_EXPECT_YJIT" => "off") do
        smoke_for("x86_64-linux-gnu", "3.3.12") { |smoke| expect(smoke.expected_yjit_state).to eq("off") }
      end
    end
  end

  describe "#expected_zjit_state (#147)" do
    def with_env(vars)
      old = vars.to_h { |key, _| [key, ENV.fetch(key, nil)] }
      vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      yield
    ensure
      old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    def smoke_for(ostype, ruby_version, arch = "x86_64")
      platform = TebakoRuntimeBuilder::Platform.new(ostype, arch)
      Dir.mktmpdir do |dir|
        exe = File.join(dir, "tebako-runtime-0.16.22-#{ruby_version}-#{platform.host_id}#{platform.exe_suffix}")
        FileUtils.touch(exe)
        yield described_class.new(dir, platform: platform)
      end
    end

    it "expects ZJIT on the linux-gnu / linux-musl / macos legs of ruby >= 4.0, both arches" do
      with_env("TEBAKO_SMOKE_EXPECT_ZJIT" => nil) do
        smoke_for("x86_64-linux-gnu", "4.0.6") { |smoke| expect(smoke.expected_zjit_state).to eq("ok") }
        smoke_for("aarch64-linux-gnu", "4.0.0", "arm64") { |smoke| expect(smoke.expected_zjit_state).to eq("ok") }
        smoke_for("x86_64-linux-musl", "4.0.6") { |smoke| expect(smoke.expected_zjit_state).to eq("ok") }
        smoke_for("aarch64-linux-musl", "4.1.0", "arm64") { |smoke| expect(smoke.expected_zjit_state).to eq("ok") }
        smoke_for("arm64-darwin", "4.0.6", "arm64") { |smoke| expect(smoke.expected_zjit_state).to eq("ok") }
        smoke_for("x86_64-darwin", "4.0.6") { |smoke| expect(smoke.expected_zjit_state).to eq("ok") }
      end
    end

    it "expects ZJIT off on every ruby < 4.0 leg — no 3.x line carries the compiler" do
      with_env("TEBAKO_SMOKE_EXPECT_ZJIT" => nil) do
        smoke_for("x86_64-linux-gnu", "3.3.12") { |smoke| expect(smoke.expected_zjit_state).to eq("off") }
        smoke_for("arm64-darwin", "3.4.10", "arm64") { |smoke| expect(smoke.expected_zjit_state).to eq("off") }
        smoke_for("x86_64-linux-musl", "3.1.6") { |smoke| expect(smoke.expected_zjit_state).to eq("off") }
      end
    end

    it "records windows off — the open gate (upstream's zjit.md arms macOS/Linux/BSD only)" do
      with_env("TEBAKO_SMOKE_EXPECT_ZJIT" => nil) do
        smoke_for("x64-mingw-ucrt", "4.0.6") { |smoke| expect(smoke.expected_zjit_state).to eq("off") }
        smoke_for("x64-mingw-ucrt", "3.3.12") { |smoke| expect(smoke.expected_zjit_state).to eq("off") }
      end
    end

    it "lets a probe round override the derivation via TEBAKO_SMOKE_EXPECT_ZJIT" do
      with_env("TEBAKO_SMOKE_EXPECT_ZJIT" => "off") do
        smoke_for("x86_64-linux-gnu", "4.0.6") { |smoke| expect(smoke.expected_zjit_state).to eq("off") }
      end
    end
  end

  describe "against a built runtime" do
    def boot_failure(run)
      "expected the runtime to boot and report -- #{run.failure_summary}"
    end

    before do
      next if ENV.fetch("TEBAKO_RUNTIME_ROOT", nil).to_s != ""

      message = "TEBAKO_RUNTIME_ROOT is not set -- point it at a runtime root " \
                "(a directory holding one tebako-runtime-* executable, or the executable itself)"
      skip(message) unless RSpec.configuration.inclusion_filter.rules.key?(:boot_smoke)

      raise(TebakoRuntimeBuilder::Error.new(message, 144))
    end

    let(:smoke) { described_class.new }
    let(:artifact) { smoke.artifact }

    # contract.yml at the repo root is the release pipeline's source of
    # truth for the contract_version every manifest entry emits (the
    # tebako-release gem's uploader); the exe's compiled-in export must
    # agree.
    def contract_yml_version
      YAML.load_file(File.join(REPO_ROOT, "contract.yml")).fetch("contract_version")
    end

    describe "boot" do
      let(:run) { smoke.run("boot") }

      it "boots ruby and prints the expected RUBY_VERSION" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("ruby_version")).to eq("ok")
        expect(run.detail("ruby_version")).to eq(artifact.ruby_base_version)
      end

      it "exports the compiled-in contract version, matching contract.yml (roadmap 45)" do
        # The manifest entry emits contract.yml's contract_version; the
        # fs-TU's tebako_main shim exports the linked driver's compiled-in
        # constant into the runtime's environment at boot. Pinning the two
        # here closes the stale-link-unit hole the compute job's
        # source-level check cannot see: a cached link unit carrying an
        # older driver would ship a manifest that mis-declares the
        # contract the binary speaks.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("contract_version")).to eq("ok"),
                                                 "probe contract_version detail: #{run.detail("contract_version")}"
        expect(run.detail("contract_version")).to eq(contract_yml_version.to_s)
      end
    end

    # Spec 30 §2's acceptance — the ruby half of `tebako run ruby:gem`:
    # the env image DECLARES the spawn surface and the very argv a shim
    # hands the runtime (`--tebako-entry <name> <user args…>`) boots the
    # command. The read-back gate proves the declarations ride the image;
    # these examples prove the declared entries actually RUN.
    describe "the spawn surface (spec 30 §2)" do
      it "runs `gem --version` through the --tebako-entry wire" do
        run = smoke.run_entry("gem", "--version")

        expect(run.exitstatus).to eq(0), "gem --version failed: #{run.failure_summary}"
        expect(run.stdout).to match(/\A\d+\.\d+/), "gem --version printed #{run.stdout.inspect}"
      end

      it "runs `rake --version` through the same wire" do
        run = smoke.run_entry("rake", "--version")

        expect(run.exitstatus).to eq(0), "rake --version failed: #{run.failure_summary}"
        expect(run.stdout).to match(/rake, version \d+\.\d+/), "rake --version printed #{run.stdout.inspect}"
      end

      it "refuses a name the image does not declare, by name" do
        run = smoke.run_entry("tebako-no-such-command")

        expect(run.exitstatus).not_to eq(0), "an undeclared entry must fail: #{run.failure_summary}"
        expect(run.stderr).to include("declares no runtime entrypoint of that name")
      end
    end

    describe "the TEBAKO_MOUNT_ROOT override (spec 17 §1)" do
      # The full chain end-to-end: the driver mounts the env image at the
      # override, the layout's mount_root_override grant permits it, and
      # rbconfig's ENV fallback puts the interpreter's load paths under
      # the override root. POSIX legs: the windows drive-form override
      # rides the same code path; its leg proof rides with the windows
      # catalog campaign (the msys smoke covers the A:/t default).
      let(:run) { smoke.run("io", mount_root_override: "/rt-override") }

      it "mounts the env image at the override and the interpreter follows" do
        skip "the drive-form override proof rides with the windows catalog campaign" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("load_path_default_gem")).to eq("ok")
        expect(run.detail("load_path_default_gem")).to start_with("/rt-override")
      end
    end

    describe "stat family" do
      let(:run) { smoke.run("stat") }

      it "stats and lstats a memfs path" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("stat")).to eq("ok"), "probe stat detail: #{run.detail("stat")}"
        expect(run.state("lstat")).to eq("ok"), "probe lstat detail: #{run.detail("lstat")}"
      end

      it "fstats an open memfs file" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("fstat")).to eq("ok"), "probe fstat detail: #{run.detail("fstat")}"
        expect(run.detail("fstat")).to match(/size=[1-9]\d*\z/)
      end

      it "exercises the birthtime/btime path" do
        # The ruby-4.0-linux statx case (tamatebako/ruby 4a04a8a): btime
        # either resolves or comes back unsupported -- never a syscall
        # error. ruby < 4.0 on linux routes File.birthtime through an
        # unshimmed statx(2) on the memfs path (ENOENT); whether that
        # surfaces depends on the build host's statx fallback, so treat
        # the syscall-error shape as a skip (never a hard pend: a pass
        # flips pending into a failure). Any "fail" on >= 4.0 is a real
        # regression (tfs_statx covers it).
        expect(run).to be_booted, boot_failure(run)
        state = run.state("birthtime")
        if state == "fail" && smoke.platform.linux? && artifact.ruby_major < 4
          skip "ruby #{artifact.ruby_version} linux routes File.birthtime " \
               "through an unshimmed statx(2) (ENOENT) — shim coverage starts at 4.0"
        end
        expect(%w[ok unsupported]).to include(state)
      end

      it "answers File.exist? on present and missing memfs paths" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("exist")).to eq("ok")
      end

      it "answers File.readable? and iterates a memfs directory" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("readable")).to eq("ok")
        expect(run.state("dir_iteration")).to eq("ok")
      end
    end

    describe "IO" do
      let(:run) { smoke.run("io") }

      it "reads a file from the runtime image" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("read_image_file")).to eq("ok")
        expect(run.detail("read_image_file")).to eq("#!/usr/bin/env ruby")
      end

      it "reads stdlib files from the image byte-exactly" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("read_stdlib_files")).to eq("ok"),
                                                  "probe read_stdlib_files detail: #{run.detail("read_stdlib_files")}"
      end

      it "executes a default gem's code from the mount through $LOAD_PATH" do
        # The spec-17 smoke form's point: not just that the interpreter
        # starts, but that it runs code OUT OF THE IMAGE -- the resolved
        # feature path must live under the mount point, never on the host.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("load_path_default_gem")).to eq("ok")
        expect(run.detail("load_path_default_gem")).to start_with(smoke.mount_point)
      end

      it "copies a file out of the image byte-exactly (the deploy direction)" do
        # IO.copy_stream from a memfs fd to a host file is the deploy
        # path: ruby's io.c zero-copy syscall (copy_file_range/fcopyfile)
        # must degrade to read/write on the memfs fd. The unguarded EBADF
        # is invisible to every static check -- only this real run exposes
        # it (the 0.16.2 deploy incident; guarded in tamatebako/ruby
        # v0.2.15). A "fail" here is a broken runtime: the upload must
        # not happen.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("copy_stream")).to eq("ok"),
                                            "probe copy_stream detail: #{run.detail("copy_stream")}"
      end

      it "declares the era-2 image layout at /lib/tebako/layout.yaml (spec 18 C3)" do
        # The env image's own declaration: the mount root the exe compiled
        # in (TEBAKO_BOOT_MOUNT_POINT is the same expectation host-side),
        # the era-2 contract set, and the interpreter api line — a pre-era
        # image or a mismatched exe↔image pair fails by name here, at
        # build time, ahead of the driver's exit-78 verdict.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("layout_yaml")).to eq("ok"), "probe layout_yaml detail: #{run.detail("layout_yaml")}"
      end
    end

    describe "bundler" do
      let(:run) { smoke.run("bundler") }

      it "defines the gem home inside the memfs" do
        # Regression for the image-era Gem.home gap: Gem.home (rubygems
        # < 3.5) resp. its successor Gem.dir must resolve into the image.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("gem_home")).to eq("ok"), "probe gem_home detail: #{run.detail("gem_home")}"
        expect(run.detail("gem_home")).to start_with(smoke.mount_point)
      end

      it "requires bundler" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("require_bundler")).to eq("ok"),
                                                "probe require_bundler detail: #{run.detail("require_bundler")}"
        expect(run.detail("require_bundler")).to match(/\A\d+\.\d+\.\d+\z/)
      end

      it "tolerates bundler's process lock on the read-only memfs" do
        # The boot gap's second half: ProcessLock targets the read-only
        # gem home; supported bundlers degrade to no-lock, the drifted
        # builds escaped with an unrescued EBADF.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("process_lock")).to eq("ok"), "probe process_lock detail: #{run.detail("process_lock")}"
      end

      it "loads default gems" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("default_gems_load")).to eq("ok"),
                                                  "probe default_gems_load detail: #{run.detail("default_gems_load")}"
      end
    end

    describe "locks" do
      let(:run) { smoke.run("locks") }

      it "flocks a writable path (fcntl/POSIX semantics)" do
        # The probe's writable path is a HOST temp file, so flock passes
        # through to the host CRT flock unchanged on every platform -- the
        # memfs no-op shim (item 18) covers memfs fds, which this check
        # never touches. (Introduced pending on msys before any msys leg
        # could boot; the first bootable msys runtime proved it stale.)
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("flock_writable")).to eq("ok"),
                                               "probe flock_writable detail: #{run.detail("flock_writable")}"
      end
    end

    describe "native extensions" do
      let(:run) { smoke.run("native_ext") }

      it "loads a dynamic native extension from the image (issue 40)" do
        # The windows runtime binds PE extensions against
        # x64-ucrt-ruby<ABI>.dll next to the exe (the store-entry shape):
        # racc's cparse.so extracts from the memfs and LoadLibrarys against
        # the DLL. Elsewhere the runtime's own exts are static and the
        # probe reports unsupported -- there is nothing to bind.
        expect(run).to be_booted, boot_failure(run)
        state = run.state("load_native_extension")
        if smoke.platform.msys?
          expect(state).to eq("ok"), "probe load_native_extension detail: #{run.detail("load_native_extension")}"
          expect(run.detail("load_native_extension")).to end_with("cparse.so")
        else
          expect(state).to eq("unsupported"),
                           "probe load_native_extension detail: #{run.detail("load_native_extension")}"
        end
      end
      it "declares and PATH-leads the support-DLL aliases on windows (spec 22 §2.1)" do
        # The packed-mn#251 windows 126: payload-resident C exts (ox,
        # sqlite3) import libwinpthread-1.dll, which no designed channel
        # served until the env image shipped + declared it. The probe
        # asserts the whole chain (manifest declaration, in-image /bin
        # presence, the driver's boot-extract PATH lead) against the
        # expectation flowed from SupportDlls.names_for. Off windows the
        # channel does not exist — the probe reports unsupported.
        expect(run).to be_booted, boot_failure(run)
        state = run.state("support_dll_aliases")
        if smoke.platform.msys?
          expect(state).to eq("ok"), "probe support_dll_aliases detail: #{run.detail("support_dll_aliases")}"
        else
          expect(state).to eq("unsupported"),
                           "probe support_dll_aliases detail: #{run.detail("support_dll_aliases")}"
        end
      end
      it "loads openssl on every leg (it is statically linked into the runtime)" do
        # openssl is STATICALLY linked into the runtime, so require
        # "openssl" must load on EVERY leg before the artifacts leave it
        # (owner directive), windows included — a "fail" probe is a broken
        # runtime, always. Issue 40's dynamic-extension tripwire rides the
        # cparse.so check (load_native_extension), never openssl; this
        # canary exists to catch a regression that drops the static
        # openssl link.
        expect(run).to be_booted, boot_failure(run)
        state = run.state("require_openssl")
        expect(state).to eq(smoke.expected_openssl_state),
                         "openssl canary: the probe reports '#{state}' (#{run.detail("require_openssl")}) but this " \
                         "leg records '#{smoke.expected_openssl_state}' (TEBAKO_SMOKE_EXPECT_OPENSSL in " \
                         "_build-platform.yml). A POSIX leg reporting 'fail' is a broken runtime -- the upload " \
                         "must not happen. A windows leg flipping to 'ok' means the issue-#40 fix landed: flip " \
                         "the recorded value to 'ok' in the same PR to enforce it from then on."
      end
      it "points windows openssl at the materialized CA bundle, POSIX at the host (0.16.6)" do
        # vcpkg's static openssl bakes the CI runner's openssldir, which
        # no user machine has — without the shipped bundle the first
        # HTTPS from a packaged windows app fails verification. The image
        # declares the bundle in its manifest's materialize list and the
        # boot shim exports SSL_CERT_FILE at the driver's materialized
        # HOST copy (spec 22 §4); POSIX legs leave it unset (host
        # /etc/ssl). The probe senses, this judges.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("ca_roots")).to eq("ok"),
                                         "probe ca_roots detail: #{run.detail("ca_roots")}"
        detail = run.detail("ca_roots")
        expectation = smoke.expected_ca_roots_detail
        if expectation.is_a?(Regexp)
          expect(detail).to match(expectation),
                            "windows ca_roots: expected the materialized exec-cache bundle path, got '#{detail}' — " \
                            "the boot shim's SSL_CERT_FILE export (build/CMakeLists.txt), the image's " \
                            "/__tpkg__/manifest.yaml materialize declaration (ImageManifest), the driver's " \
                            "class-R extraction, or the image's .sha256 sidecar is broken or missing"
        else
          expect(detail).to eq(expectation),
                            "POSIX ca_roots: expected 'unset' (host /etc/ssl serves), got '#{detail}' — the shim " \
                            "must not export SSL_CERT_FILE off windows"
        end
      end

      it "completes a default-store HTTPS handshake against a pinned CRL-DP host (tebako-runtime-ruby#123)" do
        # The #123 class: every ruby-level check shipped green on the
        # POSIX 0.16.6 runtimes while the vendored openssl gem's
        # CRL_CHECK_ALL default-store flag made OpenSSL 3.6 hard-fail
        # every CRL-DP-bearing chain — nothing opened a socket. This is
        # the real default-store VERIFY_PEER handshake (no cert_store
        # override); any HTTP response code proves the TLS negotiation,
        # only the handshake matters. The probe tries pinned well-known
        # hosts whose chains carry CRL DPs (api.github.com first) and
        # fails by name when every one of them errors.
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("https_handshake")).to eq("ok"),
                                                "probe https_handshake detail: #{run.detail("https_handshake")}"
        expect(run.detail("https_handshake")).to match(/\A\S+ HTTP \d{3}\z/)
      end
    end

    describe "yjit (phase 0, fail-closed)" do
      let(:run) { smoke.run("yjit") }

      # The phase-0 platform-gap assertion: the probe boots with
      # RUBY_YJIT_ENABLE=1 and senses enabled / disabled / not-compiled;
      # the leg's expectation is derived (BootSmoke#expected_yjit_state):
      # "ok" on linux-gnu/linux-musl/macos legs of ruby >= 3.2, "off" on
      # the 3.1 line and on windows (the open gate — upstream carries no
      # mingw YJIT arm in the verified lines; a windows leg gaining YJIT
      # goes RED here until the record flips in the same PR, never a
      # silent skip). The enabled arm also pins the +YJIT RUBY_DESCRIPTION
      # marker, so ruby -v tells the truth when YJIT is on.
      it "matches the leg's derived YJIT expectation, either way" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("yjit")).to eq("ok"), "probe yjit detail: #{run.detail("yjit")}"
        expected_detail = { "ok" => "enabled", "off" => "not-compiled" }.fetch(smoke.expected_yjit_state)
        expect(run.detail("yjit")).to eq(expected_detail),
                                      "yjit probe: the runtime reports '#{run.detail("yjit")}' but this leg " \
                                      "expects '#{smoke.expected_yjit_state}' (#{expected_detail}). " \
                                      "A linux/musl leg reporting not-compiled lost its rustc at configure " \
                                      "time (the 0.16.19 class — ci/prepare-rust-toolchain.sh); a windows or " \
                                      "3.1-line leg reporting enabled means upstream moved — flip the " \
                                      "derivation in BootSmoke#expected_yjit_state in the same PR."
      end
    end

    describe "zjit (#147, fail-closed)" do
      let(:run) { smoke.run("zjit") }

      # The ruby-4 twin of the yjit gate: the probe boots with
      # RUBY_ZJIT_ENABLE=1 and senses enabled / disabled / not-compiled;
      # the leg's expectation is derived (BootSmoke#expected_zjit_state):
      # "ok" on linux-gnu/linux-musl/macos legs of ruby >= 4.0 (both
      # arches — the v0.16.22 exes carry ZJIT on every POSIX 4.0.6 leg),
      # "off" on windows and on every ruby < 4.0 leg (the open gate — a
      # leg gaining ZJIT outside the record goes RED here until the
      # record flips in the same PR, never a silent skip). The enabled
      # arm also pins the +ZJIT RUBY_DESCRIPTION marker, so ruby -v tells
      # the truth when ZJIT is on.
      it "matches the leg's derived ZJIT expectation, either way" do
        expect(run).to be_booted, boot_failure(run)
        expect(run.state("zjit")).to eq("ok"), "probe zjit detail: #{run.detail("zjit")}"
        expected_detail = { "ok" => "enabled", "off" => "not-compiled" }.fetch(smoke.expected_zjit_state)
        expect(run.detail("zjit")).to eq(expected_detail),
                                      "zjit probe: the runtime reports '#{run.detail("zjit")}' but this leg " \
                                      "expects '#{smoke.expected_zjit_state}' (#{expected_detail}). " \
                                      "A 4.x linux/musl leg reporting not-compiled lost its rustc >= 1.85 at " \
                                      "configure time (the 0.16.19 yjit class — ci/prepare-rust-toolchain.sh); " \
                                      "a windows or 3.x leg reporting enabled means upstream moved — flip the " \
                                      "derivation in BootSmoke#expected_zjit_state in the same PR."
      end
    end

    describe "the magnus fixture gate (#192)" do
      # The magnus/rb-sys consumer path, compiled IN-LEG against the fresh
      # runtime (BootSmoke::MagnusFixture replays the rb-sys gem's
      # RBCONFIG_* contract; the headers ride the leg's stash, windows adds
      # the build tree's import lib) and loaded inside the packaged
      # context. The fixture calls ruby_thread_has_gvl_p — internal CRuby
      # API through the 3.4 line, public on master — so a ruby-line bump
      # that silently drops the symbol fails the load itself, on every
      # platform family, before the artifacts leave the leg.
      let(:run) { smoke.run("magnus_ext") }

      it "loads the magnus-built fixture and answers under the GVL" do
        wired_targets = described_class::MagnusFixture::MSYS_RUST_TARGETS
        if smoke.platform.msys? && !wired_targets.key?(smoke.platform.host_id)
          skip "no rust target wired for #{smoke.platform.host_id} — windows/arm64's clangarm64 link model " \
               "is deliberately unwired (the unit gate pins its fail-closed named error)"
        end
        fixture = described_class::MagnusFixture.new(platform: smoke.platform, executable: "unused")
        if smoke.platform.msys? && smoke.platform.host_id.include?("ucrt64") && fixture.msys_clang_resource_dir.nil?
          skip "the x86_64-windows smoke host resolves no clang resource dir for the bindgen parse (neither " \
               "the loaded VS libclang's own nor an msys clang's) — host tooling, not the runtime's export " \
               "surface (the gate runs on every other platform leg). #{fixture.msys_clang_diagnostic}"
        end

        expect(run).to be_booted, boot_failure(run)
        state = run.state("magnus_fixture")
        detail = run.detail("magnus_fixture")
        expect(state).to eq("ok"),
                         "probe magnus_fixture detail: #{detail} — a load-time failure names the broken link " \
                         "contract (linux dlopen-from-exe, macOS dynamic lookup, windows import lib)"
        expect(detail).to eq("gvl=true")
      end
    end

    describe "the loader interposition (spec 22 phase 1, class L)" do
      # The per-gem ffi/fiddle adapters' deletion gate: a VFS-resident
      # native library must load through fiddle AND through a hand-rolled
      # C extension's own dlopen with no adapter involved, and a failed
      # materialization must surface the tebako verdict line. The probe
      # fixture (BootSmoke::InterposeFixture) builds a probe payload
      # image at boot-smoke time from the leg's own stashed headers and
      # mounts it at /probe for this scenario. POSIX-only in phase 1.
      let(:run) { smoke.run("loader_interpose") }

      it "loads a VFS-resident library through Fiddle.dlopen, closure included" do
        skip "the loader-interpose scenario is POSIX-only in spec 22 phase 1" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("fiddle_vfs_dlopen")).to eq("ok"),
                                                  "probe fiddle_vfs_dlopen detail: #{run.detail("fiddle_vfs_dlopen")}"
        expect(run.detail("fiddle_vfs_dlopen")).to include("probe_answer=42")
      end

      it "a hand-rolled C extension self-dlopens the VFS library (no adapter can mask it)" do
        skip "the loader-interpose scenario is POSIX-only in spec 22 phase 1" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("cext_self_dlopen")).to eq("ok"),
                                                 "probe cext_self_dlopen detail: #{run.detail("cext_self_dlopen")}"
        expect(run.detail("cext_self_dlopen")).to include("ProbeExt.answer=42")
      end

      it "a failed materialization raises through the dlerror channel (the verdict line post-adapter)" do
        skip "the loader-interpose scenario is POSIX-only in spec 22 phase 1" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("named_error")).to eq("ok"),
                                            "probe named_error detail: #{run.detail("named_error")}"
      end
    end

    describe "the unpatched native extension raw-open surface (tebako#1125)" do
      # The entitlement class's runtime probe: an UNPATCHED C extension
      # (the fixture's NativeOpenExt — the leptris/libxml2 shape,
      # metanorma-standoc#1416) opens in-image files through plain libc
      # open(2)/read(2). Ruby's own patched IO stays green either way,
      # so every pre-existing scenario passed on a shimless boot. The
      # raw-open checks assert against the leg's DERIVED expectation
      # (BootSmoke#expected_native_open_state — the file-IO interpose
      # family's platform truth): served on ELF (the exe-shape family's
      # preemption) and on macOS from the v2.8.85 line (the driver's
      # boot-tail shim re-exec, tebako#1126 — the pin roll that adopts
      # it flips this record in the same PR, as designed).
      #
      # The boot_head_insertion example is the entitlement plane's own
      # gate (tebako#1125's root; the tebako-runtime-r#5 precedent): on
      # a hardened-runtime macOS exe signed without
      # allow-dyld-environment-variables, dyld strips the driver's
      # DYLD_INSERT_LIBRARIES at the boot-head re-exec and the micro
      # dylib never loads — the published 0.17.15 darwin-23 incident.
      # The macos-15 runners' dyld tolerates the omission, so no CI
      # runner polices the class at exec time: the arch-independent
      # backstop is ci/macos-sign-notarize-runtime.sh's static
      # embedded-profile assertion, and the published-bytes proof is
      # publish.yml's macos-14 acceptance leg. POSIX-only (windows
      # class L is its own phase).
      let(:run) { smoke.run("native_open") }

      it "loads the unpatched probe extension (the driver's materialization works shimless)" do
        skip "the native-open scenario is POSIX-only (windows class L is its own phase)" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("native_open_ext_load")).to eq("ok"), "detail: #{run.detail("native_open_ext_load")}"
      end

      it "raw-opens an ENV-image file per the leg's interpose-family expectation (the leptris shape)" do
        skip "the native-open scenario is POSIX-only (windows class L is its own phase)" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("env_image_raw_open")).to eq(smoke.expected_native_open_state),
                                                   "detail: #{run.detail("env_image_raw_open")}"
      end

      it "raw-opens a payload-image file per the leg's interpose-family expectation" do
        skip "the native-open scenario is POSIX-only (windows class L is its own phase)" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("payload_image_raw_open")).to eq(smoke.expected_native_open_state),
                                                       "detail: #{run.detail("payload_image_raw_open")}"
      end

      it "boots with the micro interpose dylib inserted (the entitlement plane, macOS)" do
        skip "the native-open scenario is POSIX-only (windows class L is its own phase)" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        expect(run.state("boot_head_insertion")).to eq(smoke.expected_boot_head_insertion_state),
                                                    "detail: #{run.detail("boot_head_insertion")}"
      end
    end

    describe "the exec interposition (spec 22, class E)" do
      # The Class-B gem adapters' (jing/mn2pdf/mnconvert) deletion gate: a
      # spawned JVM reads a VFS-resident jar through the inherited preload
      # shim + mounts — no adapter extracts anything. The jar rides the
      # InterposeFixture image next to the class-L libraries. The shell-
      # string form's jar OPERAND bridges parent-side on every POSIX leg
      # (spec 22 §3.1's shell-form argument bridging, ruby#107): the hook
      # materializes the embedded token and rewrites it to the host twin,
      # so the JVM runs the jar even where the insertion cannot reach
      # (macOS restricted targets — the scrub itself is untouched).
      # The array form with the absolute java path is the consumption
      # pattern that works on every POSIX leg. A leg with no JRE reports
      # unsupported (sensed, never faked). Deferred on windows with
      # windows class L.
      let(:run) { smoke.run("class_e_exec") }

      it "shell-string exec of a VFS-resident jar operand (operand bridged parent-side on every POSIX leg)" do
        skip "class E is deferred on windows with windows class L" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        state = run.state("shell_string_exec")
        expect(%w[ok unsupported]).to include(state),
                                      "probe shell_string_exec detail: #{run.detail("shell_string_exec")}"
        next if state == "unsupported" # no JRE on this leg

        if smoke.platform.macos?
          # The spawn hook drops the inherited insertion for restricted
          # targets AND bridges the jar operand parent-side (spec 22 §3.1,
          # ruby#107) — the JVM runs the materialized host twin. A jarfile
          # error here means the bridge regressed.
          expect(run.detail("shell_string_exec")).to include("operand bridged parent-side")
        else
          expect(run.detail("shell_string_exec")).to include("CLASS-E-EXEC-OK")
        end
      end

      it "array-form exec with the absolute java path (the consumption pattern on every POSIX leg)" do
        skip "class E is deferred on windows with windows class L" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        state = run.state("array_form_exec")
        expect(%w[ok unsupported]).to include(state),
                                      "probe array_form_exec detail: #{run.detail("array_form_exec")}"
        next if state == "unsupported" # no JRE on this leg

        expect(run.detail("array_form_exec")).to include("CLASS-E-EXEC-OK")
      end

      it "a host-only shell string runs (the armed env never kills /bin/sh)" do
        skip "class E is deferred on windows with windows class L" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        # darwin24 dyld TERMINATES an Apple platform binary under a
        # foreign DYLD_INSERT_LIBRARIES (run 31699651270): pre-scrub
        # every backtick/system of a packaged interpreter killed /bin/sh
        # there. The spawn hook unsets the inherited variable for
        # restricted targets; this example is the regression pin.
        expect(run.state("host_shell_string")).to eq("ok"),
                                                  "probe host_shell_string detail: #{run.detail("host_shell_string")}"
      end

      it "jailed exec boots the JVM under a deny default (the platform floor, spec 08 §2.1)" do
        skip "class E is deferred on windows with windows class L" if smoke.platform.msys?

        expect(run).to be_booted, boot_failure(run)
        # The booted-child stack the journal-pinned chain (spec 22 §3.4)
        # names: scratch rw + the real JRE tree ro + the passwd-entry
        # home read, over the floor's automatic system surface — with the
        # child's cwd inside the scratch (the JVM canonicalizes its cwd
        # at VM init; the ancestor chain passes via spec 08 §2.1's
        # bind-derived traverse set).
        # Pre-floor this shape SIGSEGV'd at getMacOSXLocale (phase-E
        # dogfood 2026-08-13); post-floor every missing grant is the
        # workload's own named error, and with the three ingredients
        # named the JVM boots and runs the VFS jar.
        state = run.state("jailed_exec")
        expect(%w[ok unsupported]).to include(state),
                                      "probe jailed_exec detail: #{run.detail("jailed_exec")}"
        next if state == "unsupported" # no JRE on this leg

        expect(run.detail("jailed_exec")).to include("CLASS-E-EXEC-OK")
      end
    end

    describe "the exe shape's own file-IO family (spec 22 §3.6)" do
      # The §3.6 acceptance on a built runtime: the exe statically links
      # libcrypto, whose BIO_new_file calls fopen64 directly — past every
      # loader interposition — so a jailed run must deny its read of an
      # ungranted host path, and the journal must carry the denial. The
      # assertion is "the read is denied", never the error class: a PARSE
      # error would mean the bytes were read, which IS the hole. The
      # transition gate (ruby#151): the leg asserts only when the exe
      # exports tebako_preload_init in its dynamic symbol table — the
      # factory's --export-dynamic marks a family-carrying link, and the
      # driver's dlsym arm reads it there. ELF-only: static preemption is
      # an ELF mechanism (macOS's answer is the §2 micro dylib gaining the
      # family's tuples — its own later step).
      def family_carrying?(exe)
        Open3.capture2e("nm", "-D", exe).first.include?("tebako_preload_init")
      end

      it "denies the in-exe libcrypto read of an ungranted host cert under TEBAKO_JAIL=deny, journaled" do
        skip "the exe shape is ELF-only" unless smoke.platform.linux?
        unless family_carrying?(smoke.executable)
          skip "this runtime exports no tebako_preload_init — a pre-family link unit (the leg asserts from the §3.6 pin on)"
        end

        image = "#{smoke.executable}.tfs"
        probe = <<~'RUBY'
          require "openssl"
          begin
            OpenSSL::X509::Store.new.add_file("/etc/ssl/cert.pem")
            puts "CERT-READ-REACHED-HOST"
          rescue OpenSSL::X509::CertificateError
            # A parse verdict means the bytes were READ — the hole itself.
            puts "CERT-READ-REACHED-HOST"
          rescue SystemCallError, OpenSSL::X509::StoreError => e
            puts "CERT-READ-DENIED #{e.class}"
          end
        RUBY

        Dir.mktmpdir("tebako-exe-shape-jail") do |scratch|
          # The child is a bare runtime boot: the harness's own ruby env
          # (RUBYOPT's bundler setup, the runner's GEM_HOME/GEM_PATH) must
          # never reach it — under the jail those host reads are EPERM
          # and the boot dies before the probe runs (the first red was
          # exactly that). The boot_env scrub plus RUBYOPT, then the jail
          # and the image.
          env = described_class::ENV_SCRUBBED.to_h { |key| [key, nil] }
          env["RUBYOPT"] = nil
          # HOME rides inside the granted scratch too: rubygems'
          # default_path pulls the HOME-derived user dir into Gem.path
          # whenever File.exist?(user_home), and the prelude's default-gem
          # activation (error_highlight) then stub-scans that dir — under
          # the jail its host spelling is denied, and ruby's Dir.glob
          # raises EPERM where ENOENT/EACCES would just return empty, so
          # the boot dies before the probe runs whenever the sidecar
          # traverse grant exposes the host home to the family. The probe
          # must be deterministic against the runner's home state, so
          # user_dir points at a dir the jail grants.
          env["HOME"] = scratch
          env["TEBAKO_JAIL"] = "deny;#{scratch}:#{scratch}:rw"
          env["TEBAKO_JAIL_JOURNAL"] = File.join(scratch, "journal.log")
          env["TEBAKO_RUNTIME_IMAGE"] = image if File.file?(image)
          # cwd rides inside the granted scratch (the jailed_exec leg's
          # cwd-canonicalization lesson); the cert path is deliberately
          # outside every grant.
          out, err, status = Open3.capture3(env, smoke.executable, "-e", probe, chdir: scratch)
          expect(out).to include("CERT-READ-DENIED"),
                         "the in-exe cert read must be denied under a deny default, never reach the host:\n#{out}\n#{err}"
          expect(out).not_to include("CERT-READ-REACHED-HOST")
          journal = File.read(env["TEBAKO_JAIL_JOURNAL"])
          expect(journal).to include("/etc/ssl"),
                             "the denial must name the cert path in the audit journal:\n#{journal}"
          expect(status).to be_success
        end
      end
    end

    describe "the era-2 release card (spec 18 C2, gated pre-upload)" do
      # Host-side validation of the manifest entry's contract fields
      # BEFORE the artifacts leave the leg -- the 0.16.2 corrupt-manifest
      # incident class. The publish pipeline re-validates fail-closed
      # (the tebako-release gem's uploader); catching it here fails the
      # ONE leg instead of the whole matrix at publish time.
      let(:card_path) { "#{smoke.executable.sub(/\.exe\z/, "")}.contract.yaml" }
      let(:card) { File.file?(card_path) ? YAML.load_file(card_path) : nil }

      it "ships the contract sidecar next to the package" do
        expect(File.file?(card_path)).to be(true),
                                         "missing #{card_path} -- a pre-era or corrupt build; the release pipeline " \
                                         "refuses it by name at publish time (spec 18 C2/S11), after the whole " \
                                         "matrix spent itself"
      end

      it "declares the era-2 contract set this factory speaks" do
        expect(card).to be_a(Hash), "contract sidecar #{card_path} is missing or not a mapping"
        card_era = TebakoRuntimeBuilder::Builder::CONTRACT_CARD.fetch("contract_era")
        image_layout = TebakoRuntimeBuilder::Builder::CONTRACT_CARD.fetch("image_layout")
        expect(card.fetch("contract_era", nil)).to eq(card_era)
        expect(card.fetch("image_layout", nil)).to eq(image_layout)
        %w[mount_root built_from].each do |key|
          expect(card[key]).not_to be_nil,
                                   "contract sidecar misses '#{key}' -- the manifest entry would ship under-declared"
        end
      end

      it "declares the mount root this platform's runtime compiled in" do
        # The manifest's mount_root flows from this card; the image's own
        # layout.yaml (the layout_yaml probe) and the driver's exit-78
        # pair-check pin the same value against the exe's compiled-in
        # root, so agreement here closes the triangle.
        expect(card).to be_a(Hash), "contract sidecar #{card_path} is missing or not a mapping"
        expect(card["mount_root"]).to eq(smoke.mount_point)
      end

      it "names the build provenance (built_from release + verified sources)" do
        expect(card).to be_a(Hash), "contract sidecar #{card_path} is missing or not a mapping"
        built_from = card["built_from"]
        expect(built_from).to be_a(Hash), "built_from is missing or not a mapping"
        expect(built_from["release"].to_s).not_to be_empty
        sources = built_from["sources"]
        expect(sources).to be_a(Array), "built_from.sources is missing or not an array"
        expect(sources).not_to be_empty
        sources.each do |source|
          expect(source["name"].to_s).not_to be_empty
          expect(source["sha256"].to_s).to match(/\A[0-9a-f]{64}\z/)
        end
      end
    end
  end
end

# The Run model's failure report (tebako#772's lesson: a silent exit must
# SAY both streams were empty — a report that only shows non-empty
# streams reads identically whether the child printed nothing or the
# harness swallowed it).
RSpec.describe TebakoRuntimeBuilder::BootSmoke::Run do
  def status_of(code)
    Open3.capture3("sh", "-c", "exit #{code}")[2]
  end

  it "reports both streams even when both are empty" do
    run = described_class.new(scenario: "boot", stdout: "", stderr: "",
                              status: status_of(2))
    summary = run.failure_summary
    expect(summary).to include("did not boot (exit 2)")
    expect(summary).to include("stderr: (empty)")
    expect(summary).to include("stdout: (empty)")
  end

  it "carries the child's words when it spoke" do
    run = described_class.new(scenario: "boot", stdout: "some probe output", stderr: "the complaint",
                              status: status_of(1))
    summary = run.failure_summary
    expect(summary).to include("stderr: the complaint")
    expect(summary).to include("stdout: some probe output")
  end
end
