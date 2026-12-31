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

module TebakoRuntimeBuilder
  # The wasm32-wasip1 build toolchain the wasi runtime pair is compiled
  # with, installed into the build prefix and sha256-verified against the
  # pins (the same trust discipline as the source tarballs and the tfs
  # CLI: a mismatch deletes the download and fails named, never a refetch
  # loop and never a floating "latest"):
  #
  #   <cache_dir>/wasm/wasi-sdk    the WASI SDK (clang/llvm-ar/..., the
  #                                default target wasm32-unknown-wasip1)
  #   <cache_dir>/wasm/binaryen    wasm-opt (ruby's wasi configure probes
  #                                for it — tool/m4/ruby_wasm_tools.m4 —
  #                                and POSTLINK runs it to asyncify the
  #                                interpreter module)
  #
  # The PIN OWNER is tamatebako/ruby's ci/wasm-toolchain.sh (the source
  # factory compiles the same patched tree's compile smoke with these
  # exact releases); the constants below mirror its pins, and the wasi
  # leg's CI step asserts the parity against ruby-src/ci/wasm-toolchain.sh
  # (invariant 10: separate release chains assert, never flow blindly).
  # Only the hosts that carry published pins are served (linux-gnu-x86_64
  # and macos-arm64); any other host fails named (112).
  class WasiToolchain # rubocop:disable Metrics/ClassLength -- the pin table + the fetch/unpack core
    WASI_SDK_VERSION = "35.0"
    WASI_SDK_MAJOR = "35"
    BINARYEN_VERSION = "134.a"

    WASI_SDK = "wasi-sdk"
    BINARYEN = "binaryen"

    # host_id (the BUILD host) → the release tarball's platform segment and
    # the pinned sha256 of each release tarball (ci/wasm-toolchain.sh's
    # values, byte-for-byte).
    PINS = {
      "linux-gnu-x86_64" => {
        "platform" => "x86_64-linux",
        "wasi_sdk_sha256" => "92848e3c1e3ba924d88489232ab916af7e7ff143ae9dd5f0e437ee0ba4e88d72",
        "binaryen_sha256" => "1d36402f83ccef82f7d53ed5cc4a1f55b73b4e9e141e469397cdcdc33d46f6dd"
      },
      "macos-arm64" => {
        "platform" => "arm64-macos",
        "wasi_sdk_sha256" => "257b6c4cf1fa06006418c59e7c53a5ccf7d7020a8f18698ddef5550c17db3109",
        "binaryen_sha256" => "59b85a599916ea2956cf2cd83d7daf26911b3aa695c2102bb1daf39b818d732c"
      }
    }.freeze

    # The pinned-download failure class (the tfs CLI's 125 is the other
    # one; this is the wasm toolchain's own).
    FETCH_CODE = 126

    # The build environment the ruby wasi configure/make expects
    # (tool/m4/ruby_wasm_tools.m4): the SDK's tools by absolute path, the
    # wasm-opt dir on PATH, and an unrunnable pkg-config so no host
    # package's flags can leak into the cross build (the proof built the
    # curated ext set with PKG_CONFIG=/usr/bin/false for that reason).
    PKG_CONFIG = "/usr/bin/false"

    def initialize(cache_dir:, host_platform: Platform.new, sdk_url: nil, binaryen_url: nil, pins: PINS)
      @cache_dir = cache_dir
      @host_platform = host_platform
      @sdk_url = sdk_url
      @binaryen_url = binaryen_url
      @pins = pins
    end

    # Fetch, sha256-verify and unpack both toolchains (idempotent:
    # an already-verified unpack is kept). Returns self.
    def install
      ensure_sdk!
      ensure_binaryen!
      self
    end

    def root
      File.join(@cache_dir, "wasm")
    end

    def sdk_path
      File.join(root, WASI_SDK)
    end

    def binaryen_path
      File.join(root, BINARYEN)
    end

    def wasm_opt
      File.join(binaryen_path, "bin", "wasm-opt")
    end

    def clang
      File.join(sdk_path, "bin", "clang")
    end

    def llvm_ar
      File.join(sdk_path, "bin", "llvm-ar")
    end

    # The process environment the configure/make runs under. CC/LD/AR/
    # RANLIB/OBJCOPY are the SDK's binaries by absolute path (the
    # configure falls back to them only when WASI_SDK_PATH is set; naming
    # them explicitly keeps a host compiler off the cross build).
    def env
      {
        "WASI_SDK_PATH" => sdk_path,
        "PATH" => "#{File.join(binaryen_path, "bin")}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH", "")}",
        "CC" => clang,
        "LD" => clang,
        "AR" => llvm_ar,
        "RANLIB" => File.join(sdk_path, "bin", "llvm-ranlib"),
        "OBJCOPY" => File.join(sdk_path, "bin", "llvm-objcopy"),
        "PKG_CONFIG" => PKG_CONFIG
      }
    end

    private

    # The pin table brings the four names ci/wasm-toolchain.sh declares;
    # the parity assertion in the wasi leg compares against that script
    # (spec/wasi_toolchain_spec.rb pins the values here).
    def pin
      @pin ||= @pins.fetch(@host_platform.host_id) do
        raise TebakoRuntimeBuilder::Error.new(
          "the wasi runtime pair toolchain has no pin for host '#{@host_platform.host_id}' " \
          "(pins cover linux-gnu-x86_64 and macos-arm64 — the hosts the WASI SDK and binaryen publish " \
          "tarballs for)", 112
        )
      end
    end

    # The release tarball URLs (the sdk_url/binaryen_url overrides serve
    # the specs a file:// mirror).
    def sdk_url
      @sdk_url || "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-#{WASI_SDK_MAJOR}/" \
                  "wasi-sdk-#{WASI_SDK_VERSION}-#{pin.fetch("platform")}.tar.gz"
    end

    def binaryen_url
      @binaryen_url || "https://github.com/WebAssembly/binaryen/releases/download/version_#{BINARYEN_VERSION}/" \
                       "binaryen-version_#{BINARYEN_VERSION}-#{pin.fetch("platform")}.tar.gz"
    end

    def sdk_asset_name
      "#{WASI_SDK}-#{WASI_SDK_VERSION}-#{pin.fetch("platform")}.tar.gz"
    end

    def binaryen_asset_name
      "#{BINARYEN}-version_#{BINARYEN_VERSION}-#{pin.fetch("platform")}.tar.gz"
    end

    def ensure_sdk!
      marker = File.join(sdk_path, "bin", "clang")
      return if File.executable?(marker)

      tar = fetch_verified(sdk_url, sdk_asset_name, pin.fetch("wasi_sdk_sha256"))
      unpack(tar, sdk_path)
      raise unpack_error(marker, tar, "wasi-sdk") unless File.executable?(marker)
    end

    def ensure_binaryen!
      marker = wasm_opt
      return if File.executable?(marker)

      tar = fetch_verified(binaryen_url, binaryen_asset_name, pin.fetch("binaryen_sha256"))
      unpack(tar, binaryen_path)
      raise unpack_error(marker, tar, "binaryen") unless File.executable?(marker)
    end

    def unpack_error(marker, tar, layout)
      TebakoRuntimeBuilder::Error.new(
        "the #{layout} unpack left no #{marker} — #{tar} is not the #{layout} layout", FETCH_CODE
      )
    end

    # Download to the cache dir (skipped when the cached bytes still
    # verify) and return the verified tarball path.
    def fetch_verified(url, name, sha256)
      dest = File.join(root, name)
      return dest if File.file?(dest) && TebakoRuntimeBuilder::BuildHelpers.sha256_file(dest) == sha256

      FileUtils.rm_f(dest)
      TebakoRuntimeBuilder::BuildHelpers.download(url, dest, code: FETCH_CODE)
      actual = TebakoRuntimeBuilder::BuildHelpers.sha256_file(dest)
      return dest if actual == sha256

      FileUtils.rm_f(dest)
      raise TebakoRuntimeBuilder::Error.new(
        "#{name}: expected SHA256 #{sha256} (the wasi toolchain pin), got #{actual}; download deleted", FETCH_CODE
      )
    end

    # Unpack into a sibling partial dir, then move it into place: a killed
    # run never leaves a half-unpacked toolchain that the marker check
    # would accept.
    def unpack(tar, dest)
      partial = "#{dest}.partial"
      FileUtils.rm_rf(partial)
      FileUtils.mkdir_p(partial)
      TebakoRuntimeBuilder::BuildHelpers.run_with_capture(["tar", "-xzf", tar, "-C", partial, "--strip-components=1"])
      FileUtils.rm_rf(dest)
      FileUtils.mv(partial, dest)
    end
  end
end
