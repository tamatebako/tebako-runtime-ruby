# frozen_string_literal: true

require "spec_helper"

RSpec.describe TebakoRuntimeBuilder::RubyVersion do
  subject(:rv) { described_class.new("3.3.7") }

  it "computes the API version" do
    expect(rv.api_version).to eq("3.3.0")
  end

  it "computes the lib version" do
    expect(rv.lib_version).to eq("330")
  end

  it "exposes the version gates" do
    expect(rv.ruby3x?).to be(true)
    expect(rv.ruby31?).to be(true)
    expect(rv.ruby32?).to be(true)
    expect(rv.ruby32only?).to be(false)
    expect(rv.ruby33?).to be(true)
    expect(rv.ruby33only?).to be(true)
    expect(rv.ruby3x7?).to be(true)
    expect(rv.ruby34?).to be(false)
    expect(rv.ruby34only?).to be(false)
  end

  it "treats 3.4.x as ruby34only" do
    rv34 = described_class.new("3.4.2")
    expect(rv34.ruby34?).to be(true)
    expect(rv34.ruby34only?).to be(true)
    expect(rv34.ruby33only?).to be(false)
  end

  it "treats 3.2.x as ruby32only" do
    rv32 = described_class.new("3.2.4")
    expect(rv32.ruby32only?).to be(true)
    expect(rv32.ruby33?).to be(false)
    expect(rv32.ruby3x7?).to be(false)
    expect(described_class.new("3.2.7").ruby3x7?).to be(true)
  end

  it "treats 4.x lines as ruby34 without string-indexing fallout" do
    rv40 = described_class.new("4.0.6")
    expect(rv40.ruby34?).to be(true)
    expect(rv40.ruby34only?).to be(false)
    expect(rv40.ruby3x7?).to be(true)
    expect(rv40.ruby33only?).to be(false)
    expect(rv40.api_version).to eq("4.0.0")
    expect(rv40.lib_version).to eq("400")
  end

  it "names the msys shared DLL per host cpu tag (issue #40)" do
    expect(described_class.new("3.4.8").msys_dll_name("windows-ucrt64")).to eq("x64-ucrt-ruby340.dll")
    expect(described_class.new("4.0.6").msys_dll_name("windows-ucrt64")).to eq("x64-ucrt-ruby400.dll")
    expect(described_class.new("4.0.6").msys_dll_name("windows-ucrt-arm64")).to eq("aarch64-ucrt-ruby400.dll")
    expect { rv.msys_dll_name("linux-gnu-arm64") }
      .to raise_error(TebakoRuntimeBuilder::Error, /no msys DLL cpu tag for host_id 'linux-gnu-arm64'/)
  end

  it "gates the windows/arm64 build on the mkexports llvm-nm boundary" do
    %w[3.4.1 3.4.2 3.4.3 3.4.4 3.4.5 3.4.6 3.4.7].each do |v|
      expect(described_class.new(v).msys_arm64_capable?).to be(false), "#{v} must be gated"
    end
    %w[3.4.8 3.4.9 3.4.10 4.0.0 4.0.6].each do |v|
      expect(described_class.new(v).msys_arm64_capable?).to be(true), "#{v} must build"
    end
  end

  describe "a prerelease version (4.1.0-preview2)" do
    subject(:rv) { described_class.new("4.1.0-preview2") }

    it "accepts the x.y.z-suffix grammar" do
      expect(rv.ruby_version).to eq("4.1.0-preview2")
      expect { described_class.new("4.1.0-rc1") }.not_to raise_error
    end

    it "derives the numeric ABI line, lib version and predicates from major.minor" do
      expect(rv.api_version).to eq("4.1.0")
      expect(rv.lib_version).to eq("410")
      expect(rv.major_minor).to eq([4, 1])
      expect(rv.ruby40?).to be(true)
      expect(rv.ruby34?).to be(true)
      expect(rv.ruby3x7?).to be(true)
      expect(rv.msys_arm64_capable?).to be(true)
      expect(rv.msys_dll_name("windows-ucrt64")).to eq("x64-ucrt-ruby410.dll")
    end

    it "rejects a malformed prerelease suffix" do
      expect { described_class.new("4.1.0-") }
        .to raise_error(TebakoRuntimeBuilder::Error, /Invalid Ruby version format/)
      expect { described_class.new("4.1.0-preview 2") }
        .to raise_error(TebakoRuntimeBuilder::Error, /Invalid Ruby version format/)
    end
  end

  it "rejects malformed versions" do
    expect { described_class.new("3.3") }.to raise_error(TebakoRuntimeBuilder::Error, /Invalid Ruby version format/)
  end
end
