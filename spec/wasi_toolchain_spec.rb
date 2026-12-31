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

require "spec_helper"
require "digest"
require "rubygems/package"
require "zlib"

RSpec.describe TebakoRuntimeBuilder::WasiToolchain do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  let(:host) { TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu", "x86_64") }

  def toolchain(**opts)
    described_class.new(cache_dir: File.join(@dir, "downloads"), host_platform: host, **opts)
  end

  # A tiny tarball with one top-level directory (the releases' layout: the
  # unpacker strips the first component).
  def make_tar(name, entries)
    path = File.join(@dir, name)
    Zlib::GzipWriter.open(path) do |gz|
      Gem::Package::TarWriter.new(gz) do |tar|
        tar.mkdir("pkg", 0o755)
        entries.each do |entry, mode|
          tar.add_file_simple("pkg/#{entry}", mode, 4) { |io| io.write("xbin") }
        end
      end
    end
    path
  end

  it "pins a sha256 per supported host for both release tarballs" do
    pins = described_class::PINS
    expect(pins.keys).to contain_exactly("linux-gnu-x86_64", "macos-arm64")
    pins.each_value do |pin|
      expect(pin["platform"]).to match(/\A(x86_64-linux|arm64-macos)\z/)
      expect(pin["wasi_sdk_sha256"]).to match(/\A[0-9a-f]{64}\z/)
      expect(pin["binaryen_sha256"]).to match(/\A[0-9a-f]{64}\z/)
    end
  end

  it "names the SDK and binaryen paths under the cache dir" do
    tc = toolchain
    wasm_root = File.join(@dir, "downloads", "wasm")
    expect(tc.sdk_path).to eq(File.join(wasm_root, "wasi-sdk"))
    expect(tc.binaryen_path).to eq(File.join(wasm_root, "binaryen"))
    expect(tc.wasm_opt).to eq(File.join(wasm_root, "binaryen", "bin", "wasm-opt"))
    expect(tc.clang).to eq(File.join(wasm_root, "wasi-sdk", "bin", "clang"))
  end

  it "exports the configure/make environment the ruby wasi port expects" do
    tc = toolchain
    env = tc.env
    expect(env["WASI_SDK_PATH"]).to eq(tc.sdk_path)
    expect(env["CC"]).to eq(File.join(tc.sdk_path, "bin", "clang"))
    expect(env["LD"]).to eq(env["CC"])
    expect(env["AR"]).to eq(File.join(tc.sdk_path, "bin", "llvm-ar"))
    expect(env["RANLIB"]).to eq(File.join(tc.sdk_path, "bin", "llvm-ranlib"))
    expect(env["OBJCOPY"]).to eq(File.join(tc.sdk_path, "bin", "llvm-objcopy"))
    expect(env["PKG_CONFIG"]).to eq("/usr/bin/false")
    expect(env["PATH"]).to start_with("#{File.join(tc.binaryen_path, "bin")}#{File::PATH_SEPARATOR}")
  end

  it "refuses a host with no toolchain pin, by name (112)" do
    other = described_class.new(cache_dir: @dir,
                                host_platform: TebakoRuntimeBuilder::Platform.new("x86_64-linux-musl", "x86_64"))
    expect { other.install }.to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
  end

  it "verifies both tarballs against their pins, unpacks them and stays idempotent" do
    sdk = make_tar("sdk.tar.gz", { "bin/clang" => 0o755 })
    binaryen = make_tar("binaryen.tar.gz", { "bin/wasm-opt" => 0o755 })
    pins = { "linux-gnu-x86_64" => { "platform" => "x86_64-linux",
                                     "wasi_sdk_sha256" => Digest::SHA256.file(sdk).hexdigest,
                                     "binaryen_sha256" => Digest::SHA256.file(binaryen).hexdigest } }
    tc = toolchain(sdk_url: "file://#{sdk}", binaryen_url: "file://#{binaryen}", pins: pins)
    tc.install
    expect(File.executable?(tc.clang)).to be(true)
    expect(File.executable?(tc.wasm_opt)).to be(true)
    # A second install is a no-op: the unpacked markers satisfy it.
    expect(FileUtils).not_to receive(:mv)
    tc.install
  end

  it "deletes a download whose sha256 disagrees with the pin (126)" do
    bad = File.join(@dir, "bad.tar.gz")
    File.binwrite(bad, "not the sdk")
    tc = toolchain(sdk_url: "file://#{bad}")
    expect { tc.install }.to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(126) }
    expect(Dir.glob(File.join(@dir, "downloads", "wasm", "*"))).to be_empty
  end

  it "is in parity with the source factory's ci/wasm-toolchain.sh pins when the checkout is present" do
    script = File.join(REPO_ROOT, "ruby-src", "ci", "wasm-toolchain.sh")
    skip "tamatebako/ruby checkout absent (ruby-src/ci/wasm-toolchain.sh)" unless File.file?(script)

    text = File.read(script)
    expect(described_class::WASI_SDK_VERSION).to eq(text[/wasi_sdk_version="([^"]+)"/, 1])
    expect(described_class::BINARYEN_VERSION).to eq(text[/binaryen_version="([^"]+)"/, 1])
    linux = described_class::PINS.fetch("linux-gnu-x86_64")
    macos = described_class::PINS.fetch("macos-arm64")
    expect(text).to include(%(wasi_sdk_sha="#{linux.fetch("wasi_sdk_sha256")}"))
    expect(text).to include(%(binaryen_sha="#{linux.fetch("binaryen_sha256")}"))
    expect(text).to include(%(wasi_sdk_sha="#{macos.fetch("wasi_sdk_sha256")}"))
    expect(text).to include(%(binaryen_sha="#{macos.fetch("binaryen_sha256")}"))
  end
end
