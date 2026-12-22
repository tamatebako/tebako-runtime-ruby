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

module TebakoRuntimeBuilder
  # Ruby version gates (gem Tebako::RubyVersion, version predicates only --
  # the pre-patched source carries its own integrity metadata, so the
  # RUBY_VERSIONS sha256 table of the gem is not carried here)
  class RubyVersion
    def initialize(ruby_version)
      @ruby_version = ruby_version
      version_check_format
    end

    attr_reader :ruby_version

    # The fallback ABI directory spelling (major.minor.0). The built
    # tree's rbconfig ruby_version is authoritative during deploy: a
    # development/preview line appends an ABI suffix (4.1.0-preview2
    # installs lib/ruby/4.1.0+8), which the version name cannot spell.
    def api_version
      @api_version ||= "#{@ruby_version.split(".")[0..1].join(".")}.0"
    end

    def lib_version
      @lib_version ||= "#{@ruby_version.split(".")[0..1].join}0"
    end

    # The shared libruby name of the msys build (issue #40): ruby
    # configure's RUBY_SO_NAME for a mingw host is
    # <cpu-tag>-ucrt-ruby$(MAJOR)$(MINOR)0, so the DLL is
    # <cpu-tag>-ucrt-ruby<lib_version>.dll (and its import library
    # lib<cpu-tag>-ucrt-ruby<lib_version>.dll.a). The cpu tag follows the
    # host — x64 on x86_64 (ucrt64), aarch64 on arm64 (clangarm64;
    # proven by the arm64 leg's own toolchain install line,
    # aarch64-ucrt-ruby400.dll). ONE owner: the release
    # pipeline's install-as name flows it (the tebako-release gem's
    # uploader, via scripts/release_adapter.rb's dll_install_name), the
    # finalize staging and the boot smoke's materialization all flow it;
    # CI asserts parity by linking and loading (a drifted name binds
    # nothing).
    MSYS_DLL_CPU_TAGS = {
      "windows-ucrt64" => "x64",
      "windows-ucrt-arm64" => "aarch64"
    }.freeze

    # host_id keyed, with Platform's named-error discipline (exit 112): an
    # msys host with no mapped tag is a build error, never a wrong guess.
    def msys_dll_name(host_id)
      cpu_tag = MSYS_DLL_CPU_TAGS.fetch(host_id) do
        raise TebakoRuntimeBuilder::Error.new("no msys DLL cpu tag for host_id '#{host_id}'", 112)
      end
      "#{cpu_tag}-ucrt-ruby#{lib_version}.dll"
    end

    # The windows/arm64 (clangarm64) build boundary. ruby 3.4.1–3.4.7's
    # win32/mkexports.rb invokes NM as one shell-less string, and
    # clangarm64's configure spells NM "llvm-nm --no-llvm-bc" — ruby
    # direct-execs the whole string as the program name: ENOENT at the
    # aarch64 .def generation (the full-matrix arm64 legs, 2026-09-21).
    # Upstream's fix (ruby/ruby@41865bb6, "Use IO.popen instead of
    # IO.foreach with pipe") landed in 3.4.8. The 4.0 line's configure
    # never emits the flagged spelling — every shipped 4.0.x arm64 leg
    # builds green without it — and 4.0.0 > 3.4.8 numerically, so the
    # flat floor is exact. The matrix planner flows this as the ruby
    # axis's win_arm64 key; the build job's `if` turns it into a loud
    # skip (skipped is green by construction — an incapable leg must
    # never turn the required full-matrix gate red).
    def msys_arm64_capable?
      @msys_arm64_capable ||= Gem::Version.new(@ruby_version) >= Gem::Version.new("3.4.8")
    end

    # Version gates compare numerically so 4.x lines fall out naturally
    # (string indexing broke the moment the major version hit 4)
    def ruby3x?
      @ruby3x ||= version_at_least?(3, 0)
    end

    def ruby31?
      @ruby31 ||= version_at_least?(3, 1)
    end

    def ruby32?
      @ruby32 ||= version_at_least?(3, 2)
    end

    def ruby32only?
      @ruby32only ||= major_minor == [3, 2]
    end

    def ruby31only?
      @ruby31only ||= major_minor == [3, 1]
    end

    def ruby33?
      @ruby33 ||= version_at_least?(3, 3)
    end

    def ruby33only?
      @ruby33only ||= major_minor == [3, 3]
    end

    def ruby34only?
      @ruby34only ||= major_minor == [3, 4]
    end

    def ruby3x7?
      @ruby3x7 ||= ruby34? ||
                   (ruby33only? && patch_version >= 7) ||
                   (ruby32only? && patch_version >= 7)
    end

    def ruby34?
      @ruby34 ||= version_at_least?(3, 4)
    end

    def ruby40?
      @ruby40 ||= version_at_least?(4, 0)
    end

    # Stable x.y.z and prerelease x.y.z-suffix names (4.1.0-preview2,
    # 4.1.0-rc1) are accepted; a prerelease suffix is never part of the
    # numeric ABI line or patch level.
    def version_check_format
      return if @ruby_version =~ /\A\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?\z/

      raise TebakoRuntimeBuilder::Error.new(
        "Invalid Ruby version format '#{@ruby_version}'. Expected format: x.y.z or x.y.z-suffix", 109
      )
    end

    # The abi line this build satisfies (spec 03 §2.2's abi_line — what
    # native-extension payloads match their "~> x.y.z" against): the
    # version's major.minor as integers, so 4.x lines fall out naturally.
    def major_minor
      @major_minor ||= @ruby_version.split(".").first(2).map(&:to_i)
    end

    private

    def patch_version
      @patch_version ||= @ruby_version.split(".")[2].split("-", 2).first.to_i
    end

    def version_at_least?(major, minor)
      (major_minor <=> [major, minor]) >= 0
    end
  end
end
