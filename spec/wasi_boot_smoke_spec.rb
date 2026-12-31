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
require "yaml"

# The wasi runtime pair's boot smoke (the wasi leg's pre-upload gate): the
# module boots under the pinned wasm host with the env image preopened at
# the tebako-wasm guest directory, and ruby runs out of the mounted image.
# Point TEBAKO_RUNTIME_ROOT at a built leg's runtime-packages directory and
# WASMTIME (or wasmtime on PATH) at the host; without the variable the
# integration examples skip in a plain run and fail loudly when the tag is
# targeted explicitly.
RSpec.describe TebakoRuntimeBuilder::WasiBootSmoke, :boot_smoke_wasi do
  describe "artifact resolution" do
    around do |example|
      Dir.mktmpdir do |dir|
        @dir = dir
        example.run
      end
    end

    def stage_pair(name = "tebako-runtime-0.18.0-ruby-4.0.10-wasi-wasm32")
      FileUtils.touch(File.join(@dir, name))
      FileUtils.touch(File.join(@dir, "#{name}.tfs"))
      name
    end

    it "resolves the single wasi module and its env image from a directory" do
      name = stage_pair
      smoke = described_class.new(@dir)
      expect(smoke.module_path).to eq(File.join(@dir, name))
      expect(smoke.image_path).to eq(File.join(@dir, "#{name}.tfs"))
      expect(smoke.guest_image_path).to eq("/tebako/env/#{name}.tfs")
    end

    it "refuses a directory holding no wasi module, by name (148)" do
      expect { described_class.new(@dir) }
        .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(148) }
    end

    it "refuses a pair whose env image is missing, by name (148)" do
      FileUtils.touch(File.join(@dir, "tebako-runtime-0.18.0-ruby-4.0.10-wasi-wasm32"))
      expect { described_class.new(@dir) }
        .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(148) }
    end
  end

  describe "against a built wasi pair" do
    before do
      next if ENV.fetch("TEBAKO_RUNTIME_ROOT", nil).to_s != ""

      message = "TEBAKO_RUNTIME_ROOT is not set -- point it at a runtime root " \
                "(a directory holding one tebako-runtime-*-wasi-wasm32 module and its .tfs image)"
      skip(message) unless RSpec.configuration.inclusion_filter.rules.key?(:boot_smoke_wasi)

      raise(TebakoRuntimeBuilder::Error.new(message, 144))
    end

    let(:smoke) { described_class.new }

    def contract_yml_version
      YAML.load_file(File.join(REPO_ROOT, "contract.yml")).fetch("contract_version")
    end

    def artifact_ruby_version
      smoke.module_path.split("/").last[/-ruby-([0-9][0-9A-Za-z.+-]*)-wasi-wasm32\z/, 1]
    end

    let(:probe) do
      <<~'RUBY'
        require "rbconfig"
        require "json"
        require "date"
        require "stringio"
        feature = $LOADED_FEATURES.find { |path| path.end_with?("/json.rb") }
        puts "RUBY_VERSION=#{RUBY_VERSION}"
        puts "RUBY_PLATFORM=#{RUBY_PLATFORM}"
        puts "CONTRACT_VERSION=#{ENV["TEBAKO_CONTRACT_VERSION"]}"
        puts "PREFIX=#{RbConfig::CONFIG["prefix"]}"
        puts "JSON_FEATURE=#{feature}"
        puts "JSON=#{JSON.generate({ ok: true })}"
        puts "DATE=#{Date.new(2026, 12, 31).iso8601}"
        puts "STRINGIO=#{StringIO.new("abc").read}"
      RUBY
    end

    let(:run) { smoke.run(probe) }

    it "boots the interpreter module from the env image and runs the expected ruby" do
      out, err, status = run
      expect(status.success?).to be(true), "the wasi pair did not boot:\n#{out}\n#{err}"
      fields = out.lines.filter_map { |line| line.strip.split("=", 2) if line.include?("=") }.to_h
      expect(fields["RUBY_VERSION"]).to eq(artifact_ruby_version)
      # Ruby's own platform string on the wasi target is wasm32-wasip1 (the
      # ABI facet the runtime manifest spells is wasm32-wasi, spec 03 §3).
      expect(fields["RUBY_PLATFORM"]).to eq("wasm32-wasip1")
    end

    it "resolves stdlib requires through the mounted env image at the runtime root" do
      out, err, status = run
      expect(status.success?).to be(true), "the wasi pair did not boot:\n#{out}\n#{err}"
      fields = out.lines.filter_map { |line| line.strip.split("=", 2) if line.include?("=") }.to_h
      expect(fields["PREFIX"]).to eq("/__tfs__")
      expect(fields["JSON_FEATURE"]).to start_with("/__tfs__/")
      expect(fields["JSON"]).to eq("{\"ok\":true}")
      expect(fields["DATE"]).to eq("2026-12-31")
      expect(fields["STRINGIO"]).to eq("abc")
    end

    it "exports the driver's compiled-in contract version, matching contract.yml" do
      out, = run
      match = out[/^CONTRACT_VERSION=(.*)$/, 1]
      expect(match).to eq(contract_yml_version.to_s)
    end

    it "propagates a guest exit status through the host" do
      _out, _err, status = smoke.run("exit 3")
      expect(status.exitstatus).to eq(3)
    end
  end
end
