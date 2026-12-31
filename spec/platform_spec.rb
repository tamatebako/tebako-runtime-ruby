# frozen_string_literal: true

require "spec_helper"

RSpec.describe TebakoRuntimeBuilder::Platform do
  it "detects linux-gnu" do
    platform = described_class.new("x86_64-linux-gnu", "x86_64")
    expect(platform.linux?).to be(true)
    expect(platform.linux_gnu?).to be(true)
    expect(platform.linux_musl?).to be(false)
    expect(platform.macos?).to be(false)
    expect(platform.msys?).to be(false)
    expect(platform.host_id).to eq("linux-gnu-x86_64")
    expect(platform.fs_mount_point).to eq("/__tfs__")
    expect(platform.exe_suffix).to eq("")
    expect(platform.m_files).to eq("Unix Makefiles")
  end

  it "detects linux-musl" do
    platform = described_class.new("x86_64-linux-musl", "x86_64")
    expect(platform.linux?).to be(true)
    expect(platform.linux_gnu?).to be(false)
    expect(platform.musl?).to be(true)
    expect(platform.host_id).to eq("linux-musl-x86_64")
  end

  it "detects macos" do
    platform = described_class.new("arm64-darwin23", "arm64")
    expect(platform.macos?).to be(true)
    expect(platform.musl?).to be(false)
    expect(platform.host_id).to eq("macos-arm64")
    expect(platform.fs_mount_point).to eq("/__tfs__")
    expect(platform.b_env["CXXFLAGS"]).to include("-DTARGET_OS_SIMULATOR=0")
  end

  it "detects msys" do
    platform = described_class.new("x64-mingw-ucrt", "x86_64")
    expect(platform.msys?).to be(true)
    expect(platform.host_id).to eq("windows-ucrt64")
    expect(platform.fs_mount_point).to eq("A:/t")
    expect(platform.exe_suffix).to eq(".exe")
    expect(platform.m_files).to eq("MinGW Makefiles")
    expect(platform.b_env["CXXFLAGS"]).to include("-DGFLAGS_IS_A_DLL=0")
  end

  it "maps aarch64 to arm64" do
    expect(described_class.new("aarch64-linux-gnu", "aarch64").host_id).to eq("linux-gnu-arm64")
  end

  it "names the reserved windows-ucrt-arm64 host id for the arm64 windows host" do
    arm64 = described_class.new("aarch64-mingw-ucrt", "aarch64")
    expect(arm64.msys?).to be(true)
    expect(arm64.host_id).to eq("windows-ucrt-arm64")
    expect(arm64.tpkg_triplet).to eq("aarch64-windows-ucrt")
    expect(arm64.fs_mount_point).to eq("A:/t")
    expect(arm64.exe_suffix).to eq(".exe")
  end

  it "names the msys2 environment per arch: ucrt64 on x86_64, clangarm64 on arm64" do
    expect(described_class.new("x64-mingw-ucrt", "x86_64").msys_env).to eq("ucrt64")
    expect(described_class.new("aarch64-mingw-ucrt", "aarch64").msys_env).to eq("clangarm64")
  end

  it "fails named (112) asking the msys environment of a POSIX host" do
    expect { described_class.new("x86_64-pc-linux-gnu", "x86_64").msys_env }
      .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
  end

  it "maps every platform to the product's link-unit platform ids" do
    expectations = {
      %w[linux-gnu x86_64] => "linux-gnu-x86_64",
      %w[linux-gnu arm64] => "linux-gnu-arm64",
      %w[linux-musl x86_64] => "linux-musl-x86_64",
      %w[linux-musl arm64] => "linux-musl-arm64",
      %w[macos x86_64] => "macos-x86_64",
      %w[macos arm64] => "macos-arm64",
      %w[windows x86_64] => "x86_64-windows-gnu",
      %w[windows arm64] => "aarch64-windows-gnu"
    }
    expectations.each do |(os, arch), pid|
      expect(described_class.link_unit_pid_for(os, arch)).to eq(pid)
    end
  end

  it "fails named (112) outside the link-unit pid vocabulary" do
    expect { described_class.link_unit_pid_for("sunos", "sparc") }
      .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
  end

  it "names the spec 03 §3 vcpkg triplet for every host_id" do
    {
      %w[x64-mingw-ucrt x86_64] => "x86_64-windows-ucrt",
      %w[aarch64-mingw-ucrt aarch64] => "aarch64-windows-ucrt",
      %w[arm64-darwin23 arm64] => "aarch64-macos",
      %w[x86_64-darwin23 x86_64] => "x86_64-macos",
      %w[x86_64-linux-gnu x86_64] => "x86_64-linux-gnu",
      %w[aarch64-linux-gnu aarch64] => "aarch64-linux-gnu",
      %w[x86_64-linux-musl x86_64] => "x86_64-linux-musl",
      %w[aarch64-linux-musl aarch64] => "aarch64-linux-musl"
    }.each do |(ostype, arch), triplet|
      expect(described_class.new(ostype, arch).tpkg_triplet).to eq(triplet)
    end
  end

  it "keeps the triplet mirror total over the host_id axis" do
    # tpkg::Platform (tamatebako/tebako) owns the triplet ↔ release-asset
    # mapping; TPKG_TRIPLETS mirrors it — every host_id must map, and the
    # reverse of every entry must be the host_id itself.
    expect(described_class::TPKG_TRIPLETS.keys).to match_array(described_class::HOST_IDS.values)
  end

  # The canonical --build/--host pin (the shipped rbconfig's
  # CONFIG["build"]/build_os/archdir stops recording the build host's
  # config.guess kernel release). config.sub maps every entry to itself;
  # the darwin entries append the contract floor's kernel major
  # (macos_deployment_target N ↔ darwin N+9), flowed by the builder.
  it "names the canonical configure triplet for every host_id" do
    {
      %w[x86_64-linux-gnu x86_64] => "x86_64-pc-linux-gnu",
      %w[aarch64-linux-gnu aarch64] => "aarch64-unknown-linux-gnu",
      %w[x86_64-linux-musl x86_64] => "x86_64-pc-linux-musl",
      %w[aarch64-linux-musl aarch64] => "aarch64-unknown-linux-musl",
      %w[x64-mingw-ucrt x86_64] => "x86_64-w64-mingw32",
      %w[aarch64-mingw-ucrt aarch64] => "aarch64-w64-mingw32"
    }.each do |(ostype, arch), triplet|
      expect(described_class.new(ostype, arch).configure_triplet).to eq(triplet)
    end
    expect(described_class::CONFIGURE_TRIPLETS.keys).to match_array(described_class::HOST_IDS.values)
  end

  it "appends the contract floor's kernel major on darwin and refuses the bare form" do
    platform = described_class.new("arm64-darwin23", "arm64")
    expect(platform.configure_triplet(darwin_major: 23)).to eq("aarch64-apple-darwin23")
    expect(described_class.new("x86_64-darwin23", "x86_64").configure_triplet(darwin_major: 23))
      .to eq("x86_64-apple-darwin23")
    expect { platform.configure_triplet }
      .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
  end

  # The reproducibility pins the builder flows into the ruby build
  # (-DRUBY_CPU_PIN / -DRUBY_DLD_PIN): the -mcpu floor against Apple
  # clang's host-cpu default on aarch64-darwin, and the bundle-link
  # -Wl,-S against the new ld's mtime-tainted LC_UUID hash
  # (tebako-runtime-ruby#390's E5 twin-run drift). Empty everywhere the
  # toolchain default is already host-independent.
  it "pins -mcpu=apple-m1 on macos-arm64 only" do
    expect(described_class.new("arm64-darwin24", "arm64").configure_cpu_pin).to eq("-mcpu=apple-m1")
    {
      %w[x86_64-darwin23 x86_64] => nil,
      %w[x86_64-linux-gnu x86_64] => nil,
      %w[aarch64-linux-gnu aarch64] => nil,
      %w[aarch64-linux-musl aarch64] => nil,
      %w[x64-mingw-ucrt x86_64] => nil,
      %w[aarch64-mingw-ucrt aarch64] => nil
    }.each_key do |(ostype, arch)|
      expect(described_class.new(ostype, arch).configure_cpu_pin).to eq("")
    end
    expect(described_class::CONFIGURE_CPU_PINS.keys - described_class::HOST_IDS.values).to be_empty
  end

  it "pins -Wl,-S on the darwin bundle links only" do
    expect(described_class.new("arm64-darwin24", "arm64").configure_dld_pin).to eq("-Wl,-S")
    expect(described_class.new("x86_64-darwin23", "x86_64").configure_dld_pin).to eq("-Wl,-S")
    {
      %w[x86_64-linux-gnu x86_64] => nil,
      %w[aarch64-linux-gnu aarch64] => nil,
      %w[x86_64-linux-musl x86_64] => nil,
      %w[aarch64-linux-musl aarch64] => nil,
      %w[x64-mingw-ucrt x86_64] => nil,
      %w[aarch64-mingw-ucrt aarch64] => nil
    }.each_key do |(ostype, arch)|
      expect(described_class.new(ostype, arch).configure_dld_pin).to eq("")
    end
    expect(described_class::CONFIGURE_DLD_PINS.keys - described_class::HOST_IDS.values).to be_empty
  end

  # The portable wasm32-wasip1 target (tebako#1309): release-asset name
  # wasi-wasm32, spec 03 §3 triplet wasm32-wasi, configure triplet
  # wasm32-wasip1 — the same mount root, no exe suffix, no native build
  # path (m_files fails named) and no published link unit (the wasm pair
  # links the driver crate built for wasm32-wasip1).
  it "detects the portable wasi target" do
    wasi = described_class.new("wasm32-wasip1", "wasm32")
    expect(wasi.wasi?).to be(true)
    expect(wasi.linux?).to be(false)
    expect(wasi.macos?).to be(false)
    expect(wasi.msys?).to be(false)
    expect(wasi.host_id).to eq("wasi-wasm32")
    expect(wasi.tpkg_triplet).to eq("wasm32-wasi")
    expect(wasi.configure_triplet).to eq("wasm32-wasip1")
    expect(wasi.fs_mount_point).to eq("/__tfs__")
    expect(wasi.exe_suffix).to eq("")
    expect(wasi.configure_cpu_pin).to eq("")
    expect(wasi.configure_dld_pin).to eq("")
  end

  it "refuses the native CMake path and the link-unit pin for the wasi target, by name" do
    wasi = described_class.new("wasm32-wasip1", "wasm32")
    expect { wasi.m_files }
      .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
    expect { described_class.link_unit_pid_for("wasi", "wasm32") }
      .to raise_error(TebakoRuntimeBuilder::Error) { |e| expect(e.error_code).to eq(112) }
  end

  it "rejects unsupported operating systems" do
    expect { described_class.new("x86_64-freebsd", "x86_64").host_id }
      .to raise_error(TebakoRuntimeBuilder::Error)
    expect { described_class.new("x86_64-freebsd", "x86_64").m_files }
      .to raise_error(TebakoRuntimeBuilder::Error)
  end
end
