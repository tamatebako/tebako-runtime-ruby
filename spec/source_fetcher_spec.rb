# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"

RSpec.describe TebakoRuntimeBuilder::SourceFetcher do
  let(:mirror_dir) { Dir.mktmpdir }
  let(:cache_dir) { Dir.mktmpdir }
  let(:tarball_content) { "fake-patched-ruby-source-tarball" }
  let(:sha256) { Digest::SHA256.hexdigest(tarball_content) }
  let(:asset) { "tfs-ruby-3.3.7-src.tar.gz" }

  let(:fetcher) do
    described_class.new(mirror: "file://#{mirror_dir}", cache_dir: cache_dir)
  end

  def write_sidecar(dir, name, sha)
    File.write(File.join(dir, "#{name}.sha256"), "#{sha}  #{name}\n")
  end

  before do
    File.binwrite(File.join(mirror_dir, asset), tarball_content)
    write_sidecar(mirror_dir, asset, sha256)
    write_sidecar(mirror_dir, "tfs-ruby-3.4.2-src.tar.gz", Digest::SHA256.hexdigest("other"))
  end

  after do
    FileUtils.remove_entry(mirror_dir)
    FileUtils.remove_entry(cache_dir)
  end

  it "downloads and verifies the asset against its .sha256 sidecar" do
    path, sum = fetcher.fetch("3.3.7")
    expect(sum).to eq(sha256)
    expect(File.binread(path)).to eq(tarball_content)
  end

  it "serves a verified cached download without re-reading the mirror" do
    fetcher.fetch("3.3.7")
    FileUtils.rm(File.join(mirror_dir, asset))
    path, = fetcher.fetch("3.3.7")
    expect(File.binread(path)).to eq(tarball_content)
  end

  it "prefers the asset's sidecar over a legacy SHA256SUMS when both are present" do
    File.write(File.join(mirror_dir, "SHA256SUMS"), "#{"0" * 64}  #{asset}\n")
    path, sum = fetcher.fetch("3.3.7")
    expect(sum).to eq(sha256)
    expect(File.binread(path)).to eq(tarball_content)
  end

  it "falls back to the legacy SHA256SUMS when the sidecar is absent (pre-sidecar release)" do
    FileUtils.rm(File.join(mirror_dir, "#{asset}.sha256"))
    File.write(File.join(mirror_dir, "SHA256SUMS"), "#{sha256}  #{asset}\n")
    path, sum = fetcher.fetch("3.3.7")
    expect(sum).to eq(sha256)
    expect(File.binread(path)).to eq(tarball_content)
  end

  it "raises and deletes the download on a checksum mismatch" do
    write_sidecar(mirror_dir, asset, "0" * 64)
    expect { fetcher.fetch("3.3.7") }.to raise_error(TebakoRuntimeBuilder::Error, /expected SHA256/)
    expect(Dir.glob(File.join(cache_dir, "**", asset))).to be_empty
  end

  it "refuses a malformed sidecar, naming the asset" do
    File.write(File.join(mirror_dir, "#{asset}.sha256"), "#{sha256}  tfs-ruby-3.4.2-src.tar.gz\n")
    expect { fetcher.fetch("3.3.7") }
      .to raise_error(TebakoRuntimeBuilder::Error, /#{Regexp.escape(asset)}\.sha256: not a trust-anchor sidecar/)
  end

  it "raises when the asset is absent from both the sidecars and the legacy SHA256SUMS" do
    expect { fetcher.fetch("3.2.7") }
      .to raise_error(TebakoRuntimeBuilder::Error,
                      %r{not found in tamatebako/ruby release.*no tfs-ruby-3\.2\.7-src\.tar\.gz\.sha256 sidecar})
  end

  it "raises when the mirror asset is missing" do
    FileUtils.rm(File.join(mirror_dir, asset))
    expect { fetcher.fetch("3.3.7") }.to raise_error(TebakoRuntimeBuilder::Error, /not found/)
  end

  it "decodes an RFC 8089 drive-letter file URL (file:///D:/...) as the Windows path" do
    drive_fetcher = described_class.new(mirror: "file:///D:/spec22-nonexistent", cache_dir: cache_dir)
    expect { drive_fetcher.fetch("3.3.7") }
      .to raise_error(TebakoRuntimeBuilder::Error, %r{not found: D:/spec22-nonexistent/SHA256SUMS})
  end

  it "names assets per the tamatebako/ruby release contract" do
    expect(fetcher.asset_name("4.0.6")).to eq("tfs-ruby-4.0.6-src.tar.gz")
  end

  describe "#sha256sums" do
    it "builds the release index from a mirror's per-asset sidecars" do
      expect(fetcher.sha256sums).to eq(
        asset => sha256,
        "tfs-ruby-3.4.2-src.tar.gz" => Digest::SHA256.hexdigest("other")
      )
    end

    it "falls back to a pre-sidecar mirror's legacy SHA256SUMS" do
      Dir.mktmpdir do |legacy_dir|
        File.write(File.join(legacy_dir, "SHA256SUMS"), "#{sha256}  #{asset}\n")
        legacy = described_class.new(mirror: "file://#{legacy_dir}", cache_dir: Dir.mktmpdir)
        expect(legacy.sha256sums).to eq(asset => sha256)
      end
    end

    it "reads a remote release's asset listing digests (tarballs only)" do
      allow(TebakoRuntimeBuilder::BuildHelpers).to receive(:release_asset_digests).and_return(
        asset => sha256,
        "#{asset}.sha256" => Digest::SHA256.hexdigest("sidecar"),
        "provenance.yaml" => Digest::SHA256.hexdigest("ledger")
      )
      remote = described_class.new(cache_dir: Dir.mktmpdir)
      expect(remote.sha256sums).to eq(asset => sha256)
    end
  end

  describe "#tarball_sha256" do
    it "reads the version's own sum from the asset's sidecar" do
      expect(fetcher.tarball_sha256("3.3.7")).to eq(sha256)
    end

    it "raises, naming the asset and release, when the version is not published" do
      expect { fetcher.tarball_sha256("3.2.7") }
        .to raise_error(TebakoRuntimeBuilder::Error,
                        %r{tfs-ruby-3\.2\.7-src\.tar\.gz not found in tamatebako/ruby release})
    end
  end

  describe ".scenario_asset_names" do
    it "resolves the unsuffixed linux-gnu scenario for gnu and macos" do
      expect(described_class.scenario_asset_names("3.3.7",
                                                  TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu", "x86_64")))
        .to eq(["tfs-ruby-3.3.7-src.tar.gz"])
      expect(described_class.scenario_asset_names("3.3.7",
                                                  TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64")))
        .to eq(["tfs-ruby-3.3.7-src.tar.gz"])
    end

    it "resolves the musl scenario for linux-musl" do
      expect(described_class.scenario_asset_names("3.3.7",
                                                  TebakoRuntimeBuilder::Platform.new("x86_64-linux-musl", "x86_64")))
        .to eq(["tfs-ruby-3.3.7-src-linux-musl.tar.gz"])
    end

    it "resolves the wasm32-wasip1 scenario for the wasi target" do
      expect(described_class.scenario_asset_names("4.0.10",
                                                  TebakoRuntimeBuilder::Platform.new("wasm32-wasip1", "wasm32")))
        .to eq(["tfs-ruby-4.0.10-src-wasm32-wasip1.tar.gz"])
    end

    it "names a prerelease version's asset" do
      expect(described_class.scenario_asset_names("4.1.0-preview2",
                                                  TebakoRuntimeBuilder::Platform.new("arm64-darwin23", "arm64")))
        .to eq(["tfs-ruby-4.1.0-preview2-src.tar.gz"])
    end

    it "resolves the two-pass msys scenario for msys/mingw" do
      expect(described_class.scenario_asset_names("3.3.7",
                                                  TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64")))
        .to eq(["tfs-ruby-3.3.7-src-msys-pass1.tar.gz", "tfs-ruby-3.3.7-src-msys-pass2.tar.gz"])
    end
  end

  describe "#fetch_assets" do
    before do
      %w[tfs-ruby-3.3.7-src-linux-musl.tar.gz tfs-ruby-3.3.7-src-msys-pass1.tar.gz
         tfs-ruby-3.3.7-src-msys-pass2.tar.gz].each do |name|
        File.binwrite(File.join(mirror_dir, name), "content-of-#{name}")
        write_sidecar(mirror_dir, name, Digest::SHA256.hexdigest("content-of-#{name}"))
      end
    end

    it "fetches the single musl scenario asset, verified" do
      platform = TebakoRuntimeBuilder::Platform.new("x86_64-linux-musl", "x86_64")
      assets = fetcher.fetch_assets("3.3.7", platform)
      expect(assets.length).to eq(1)
      path, sum = assets[0]
      expect(sum).to eq(Digest::SHA256.hexdigest("content-of-tfs-ruby-3.3.7-src-linux-musl.tar.gz"))
      expect(File.binread(path)).to eq("content-of-tfs-ruby-3.3.7-src-linux-musl.tar.gz")
    end

    it "fetches both msys pass trees in order, each verified" do
      platform = TebakoRuntimeBuilder::Platform.new("x64-mingw-ucrt", "x86_64")
      assets = fetcher.fetch_assets("3.3.7", platform)
      expect(assets.length).to eq(2)
      expect(assets.map { |path,| File.basename(path) })
        .to eq(["tfs-ruby-3.3.7-src-msys-pass1.tar.gz", "tfs-ruby-3.3.7-src-msys-pass2.tar.gz"])
      expect(File.binread(assets[0][0])).to eq("content-of-tfs-ruby-3.3.7-src-msys-pass1.tar.gz")
      expect(File.binread(assets[1][0])).to eq("content-of-tfs-ruby-3.3.7-src-msys-pass2.tar.gz")
    end

    it "fetches the unsuffixed asset for gnu" do
      platform = TebakoRuntimeBuilder::Platform.new("x86_64-linux-gnu", "x86_64")
      path, sum = fetcher.fetch_assets("3.3.7", platform)[0]
      expect(sum).to eq(sha256)
      expect(File.binread(path)).to eq(tarball_content)
    end
  end
end
