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
require "fileutils"
require "rbconfig"
require "yaml"

RSpec.describe TebakoRuntimeBuilder::WasiBuilder do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  let(:prefix) { File.join(@dir, "prefix") }
  let(:output) { File.join(@dir, "runtime-packages", "tebako-runtime-0.18.0-ruby-4.0.10-wasi-wasm32") }
  let(:link_unit) { File.join(@dir, "link-unit") }

  def builder(ruby_version: "4.0.10", output: self.output)
    described_class.new(repo_root: REPO_ROOT, ruby_version: ruby_version, tebako_version: "0.18.0",
                        prefix: prefix, output: output)
  end

  it "names the wasi pair artifacts in the wasi-wasm32 vocabulary" do
    b = builder(output: nil)
    expect(b.default_output).to end_with("/runtime-packages/tebako-runtime-0.18.0-ruby-4.0.10-wasi-wasm32")
    expect(b.image_output).to end_with("tebako-runtime-0.18.0-ruby-4.0.10-wasi-wasm32.tfs")
  end

  describe "#write_abi_sidecar" do
    def fabricate_layout(arch)
      FileUtils.mkdir_p(File.dirname(output))
      dir = File.join(prefix, "wasi", "o", "s", "lib", "ruby", "4.0.0", arch)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "rbconfig.rb"),
                 %(  CONFIG["ruby_version"] = "4.0.0"\n  CONFIG["arch"] = "#{arch}"\n))
    end

    it "writes the RubyGems platform string wasm32-wasi for the wasm32-wasip1 archdir" do
      fabricate_layout("wasm32-wasip1")
      builder.write_abi_sidecar
      expect(File.read("#{output}.abi")).to eq("wasm32-wasi\n")
    end

    it "refuses a layout tree whose archdir is not a wasm arch, by name (134)" do
      fabricate_layout("x86_64-linux")
      expect { builder.write_abi_sidecar }
        .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(134) }
    end
  end

  describe "#substitute_mainlibs!" do
    let(:gen_archive) { File.join(prefix, "wasi", "gen", "libtebako-fs.a") }
    let(:driver) { File.join(link_unit, "libtebako_driver.a") }

    before do
      build = File.join(prefix, "wasi", "build", "_ruby_4.0.10")
      FileUtils.mkdir_p(build)
      File.write(File.join(build, "config.status"),
                 %(S["MAINLIBS"]="-lm -lwasi-emulated-signal -lwasi-emulated-process-clocks "\n))
      File.write(File.join(build, "Makefile"), "MAINLIBS = @TEBAKO_MLIBS@\n")
      template = File.join(prefix, "wasi", "src", "_ruby_4.0.10", "template")
      FileUtils.mkdir_p(template)
      File.write(File.join(template, "Makefile.in"), "MAINLIBS = @TEBAKO_MLIBS@\n")
      FileUtils.mkdir_p(File.dirname(gen_archive))
      File.write(gen_archive, "shim")
      FileUtils.mkdir_p(link_unit)
      File.write(driver, "driver")
    end

    around do |example|
      TebakoRuntimeBuilder::BuildHelpers.with_env("TEBAKO_RUST_LIBDIR" => link_unit) { example.run }
    end

    it "substitutes configure's wasi libs plus the shim archive and the wasm driver into MAINLIBS" do
      builder.substitute_mainlibs!
      want = "-lm -lwasi-emulated-signal -lwasi-emulated-process-clocks #{gen_archive} #{driver}"
      build = File.join(prefix, "wasi", "build", "_ruby_4.0.10")
      expect(File.read(File.join(build, "config.status"))).to include(%(S["MAINLIBS"]="#{want}"))
      expect(File.read(File.join(build, "Makefile"))).to include("MAINLIBS = #{want}")
      template = File.join(prefix, "wasi", "src", "_ruby_4.0.10", "template", "Makefile.in")
      expect(File.read(template)).to include("MAINLIBS = #{want}")
    end

    it "refuses a build tree with no wasm link unit staged, by name (112)" do
      TebakoRuntimeBuilder::BuildHelpers.with_env("TEBAKO_RUST_LIBDIR" => nil) do
        expect { builder.substitute_mainlibs! }
          .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
      end
    end

    it "refuses a source tree without the @TEBAKO_MLIBS@ placeholder, by name (130)" do
      template = File.join(prefix, "wasi", "src", "_ruby_4.0.10", "template", "Makefile.in")
      File.write(template, "MAINLIBS = -lm\n")
      expect { builder.substitute_mainlibs! }
        .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(130) }
    end
  end

  describe "#baseruby" do
    it "accepts RUBY_BASERUBY when it answers the target version" do
      TebakoRuntimeBuilder::BuildHelpers.with_env("RUBY_BASERUBY" => RbConfig.ruby) do
        expect(builder(ruby_version: RUBY_VERSION).baseruby).to eq(RbConfig.ruby)
      end
    end

    it "refuses when no baseruby of the target version is available, by name (64)" do
      TebakoRuntimeBuilder::BuildHelpers.with_env("RUBY_BASERUBY" => nil) do
        expect { builder(ruby_version: "1.0.0-nonexistent").baseruby }
          .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(64) }
      end
    end
  end

  it "names the wasi extension set without the three C-library-backed exts" do
    exts = described_class::WASI_EXTENSIONS
    expect(exts).to include("json", "date", "digest/sha2", "strscan", "stringio", "ripper", "monitor")
    expect(exts).not_to include("psych", "zlib", "openssl")
  end

  it "records the wasi-sdk and binaryen pins in the contract sidecar's toolchain identity" do
    FileUtils.mkdir_p(File.dirname(output))
    File.write(output, "wasm-bytes")
    TebakoRuntimeBuilder::BuildHelpers.with_env("TEBAKO_BUILD_TOOLCHAIN_JSON" => nil) do
      builder.write_contract_sidecar([["/tmp/tfs-ruby-4.0.10-src-wasm32-wasip1.tar.gz", "ab" * 32]])
    end
    card = YAML.safe_load_file("#{output}.contract.yaml")
    expect(card["built_from"]["toolchain"]).to include(
      "wasi_sdk" => TebakoRuntimeBuilder::WasiToolchain::WASI_SDK_VERSION,
      "binaryen" => TebakoRuntimeBuilder::WasiToolchain::BINARYEN_VERSION
    )
  end
end
