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
require "net/http"
require "uri"

module TebakoRuntimeBuilder
  # Download, SHA256-verification and caching of the pre-patched ruby source
  # published by tamatebako/ruby: the release carries one
  # tfs-ruby-<version>-src[-<scenario>].tar.gz asset per supported ruby
  # version, each beside its own write-once `<asset>.sha256` sidecar (the
  # trust anchor — a checksum mismatch is a hard error, never a refetch). A
  # pre-sidecar release (the sidecar 404s) reads its legacy SHA256SUMS
  # monolith as the fallback (invariant 7). Only the asset names and that
  # checksum grammar are part of the contract -- never the repository's
  # internal patch layout.
  class SourceFetcher # rubocop:disable Metrics/ClassLength
    REPO = "tamatebako/ruby"
    # v0.2.46 is the first source release carrying the wasm32-wasip1
    # scenario asset (tfs-ruby-4.0.10-src-wasm32-wasip1.tar.gz,
    # tamatebako/ruby#174) — the wasi leg's gate (compute_matrix's
    # wasm_source_published?) keys on it.
    DEFAULT_RELEASE = "v0.2.46"
    MAX_REDIRECTS = 5

    def initialize(cache_dir:, release: DEFAULT_RELEASE, mirror: nil)
      @release = release
      @base_url = (mirror || "https://github.com/#{REPO}/releases/download/#{release}").sub(%r{/+\z}, "")
      @cache_dir = cache_dir
    end

    def asset_name(ruby_version)
      "tfs-ruby-#{ruby_version}-src.tar.gz"
    end

    # Per-platform scenario asset naming on tamatebako/ruby releases (item
    # 20): the linux-gnu scenario ships unsuffixed for back-compat
    # (tfs-ruby-<v>-src.tar.gz, proven correct for gnu AND macos runtimes);
    # musl and msys ship their own scenarios. msys needs TWO trees -- the
    # GNUmakefile.in pass split (pass1: toolchain build with the implib/exp
    # generation rule active; pass2: the final build) -- which the consumer
    # must not re-derive.
    def self.scenario_asset_names(ruby_version, platform)
      base = "tfs-ruby-#{ruby_version}-src"
      if platform.msys?
        ["#{base}-msys-pass1.tar.gz", "#{base}-msys-pass2.tar.gz"]
      elsif platform.musl?
        ["#{base}-linux-musl.tar.gz"]
      elsif platform.wasi?
        # The wasm32-wasip1 scenario (tamatebako/ruby's wasm source
        # line): only the versions the source factory opts in ship it —
        # a version without the asset simply has no wasm tree.
        ["#{base}-wasm32-wasip1.tar.gz"]
      else
        ["#{base}.tar.gz"]
      end
    end

    # Fetch every scenario asset the target platform needs; returns an array
    # of [tarball_path, sha256] pairs (one for gnu/macos/musl, two for msys:
    # pass1 then pass2).
    def fetch_assets(ruby_version, platform)
      self.class.scenario_asset_names(ruby_version, platform).map { |name| fetch_asset(name) }
    end

    # Returns [tarball_path, sha256] for the requested ruby version
    def fetch(ruby_version)
      fetch_asset(asset_name(ruby_version))
    end

    # The published sha256 of a version's linux-gnu scenario tarball (the
    # unsuffixed back-compat asset every version ships), read from the
    # asset's own write-once `<asset>.sha256` sidecar (the legacy
    # SHA256SUMS fallback for a pre-sidecar release). This is the
    # per-version cache-key input of the build workflow's .build cache: the
    # key and the download-time verification in #fetch_asset share the same
    # source of truth, so a cache restores only prefix trees built from
    # exactly these bytes. The sha moves only when the version's own
    # tarball moves (its patches or upstream), never when an unrelated
    # line's does.
    def tarball_sha256(ruby_version)
      expected_sha256(asset_name(ruby_version))
    end

    # Returns [tarball_path, sha256] for the named release asset
    def fetch_asset(name) # rubocop:disable Metrics/MethodLength
      sha256 = expected_sha256(name)
      tarball = File.join(@cache_dir, @release, name)
      return [tarball, sha256] if File.file?(tarball) && Digest::SHA256.file(tarball).hexdigest == sha256

      FileUtils.rm_f(tarball)
      download("#{@base_url}/#{name}", tarball)
      actual = Digest::SHA256.file(tarball).hexdigest
      return [tarball, sha256] if actual == sha256

      FileUtils.rm_f(tarball)
      raise TebakoRuntimeBuilder::Error.new(
        "#{name}: expected SHA256 #{sha256}, got #{actual}; download deleted", 121
      )
    end

    # The release's published asset index as {asset_name => sha256} — the
    # per-version/per-scenario sums the matrix planner diffs between pins
    # and the vocabulary sync reads the version set from. Remote reads the
    # release asset listing (the API's per-asset digest — a listing
    # convenience, never the verification anchor); a local mirror, and a
    # listing that carries no digests, reads the per-asset `<asset>.sha256`
    # sidecars — through the same `#sha256sums` model. A pre-sidecar
    # release falls back to its legacy SHA256SUMS monolith (invariant 7).
    def sha256sums
      @sha256sums ||= file_mirror? ? mirror_index : release_index
    end

    private

    # The asset's published sha256: its own write-once `<asset>.sha256`
    # sidecar first, then the legacy SHA256SUMS of a pre-sidecar release.
    def expected_sha256(name)
      sidecar_sha256(name) || legacy_sums[name] || raise(missing_asset_error(name))
    end

    def missing_asset_error(name)
      legacy = if @legacy_missing
                 " and no legacy SHA256SUMS (#{@legacy_missing.message})"
               else
                 " and no legacy SHA256SUMS entry"
               end
      TebakoRuntimeBuilder::Error.new(
        "#{name} not found in #{REPO} release #{@release}: no #{name}.sha256 sidecar#{legacy}", 122
      )
    end

    # The asset's own `<asset>.sha256` sidecar's declared sha256, or nil
    # when the sidecar is absent (404 / missing mirror file: a pre-sidecar
    # release). The sidecar body is strictly one `sha256sum` line naming
    # the asset itself — anything else is a named error.
    def sidecar_sha256(name)
      sidecar = "#{name}.sha256"
      cached = File.join(@cache_dir, @release, sidecar)
      ensure_cached(cached, "#{@base_url}/#{sidecar}")
      return nil unless File.file?(cached)

      parse_sidecar(cached, name)
    end

    # Fetch url into dest unless cached; a 404 leaves it absent (the
    # caller's legacy-fallback signal).
    def ensure_cached(dest, url)
      return if File.file?(dest)

      download(url, dest)
    rescue TebakoRuntimeBuilder::NotFoundError
      FileUtils.rm_f(dest)
    end

    def parse_sidecar(path, name)
      body = File.read(path)
      sha256, file = body.strip.split(/\s+/, 2)
      unless sha256&.match?(/\A[0-9a-f]{64}\z/i) && file&.sub(/\A\*/, "") == name
        FileUtils.rm_f(path)
        raise TebakoRuntimeBuilder::Error.new(
          "#{File.basename(path)}: not a trust-anchor sidecar for #{name} (got #{body.inspect})", 122
        )
      end
      sha256.downcase
    end

    def file_mirror?
      URI.parse(@base_url).scheme == "file"
    end

    def mirror_dir
      URI.parse(@base_url).path.sub(%r{\A/([A-Za-z]:/)}, '\1')
    end

    def mirror_index
      names = Dir.glob(File.join(mirror_dir, "*.sha256"))
                 .map { |path| File.basename(path).delete_suffix(".sha256") }
      return legacy_sums if names.empty?

      names.to_h { |name| [name, sidecar_sha256(name)] }
    end

    def release_index
      assets = TebakoRuntimeBuilder::BuildHelpers.release_asset_digests(REPO, @release, token: github_token)
      listing_digests(assets) || sidecar_index(assets) || legacy_sums
    end

    # The listing's per-asset digests for the release's tarballs — nil
    # unless every tarball carries one (a partial map would silently drop
    # a version; the caller falls back instead).
    def listing_digests(assets)
      tarballs = assets.keys.select { |name| name.end_with?(".tar.gz") }
      return nil unless tarballs.any? && tarballs.all? { |name| assets[name] }

      tarballs.to_h { |name| [name, assets[name]] }
    end

    # The sidecar-era fallback when the listing carries no digests: fetch
    # each published `<asset>.sha256` sidecar.
    def sidecar_index(assets)
      sidecars = assets.keys.select { |name| name.end_with?(".tar.gz.sha256") }
      return nil if sidecars.empty?

      sidecars.to_h do |name|
        [name.delete_suffix(".sha256"), sidecar_sha256(name.delete_suffix(".sha256"))]
      end
    end

    # The legacy index: a pre-sidecar release's SHA256SUMS monolith
    # (invariant 7). Absent from a mirror/release that never published one
    # reads as an empty index — the caller names the missing asset.
    def legacy_sums
      @legacy_sums ||= begin
        sums = File.join(@cache_dir, @release, "SHA256SUMS")
        download("#{@base_url}/SHA256SUMS", sums) unless File.file?(sums)
        parse_sums(File.read(sums))
      rescue TebakoRuntimeBuilder::Error => e
        raise unless e.is_a?(TebakoRuntimeBuilder::NotFoundError)

        @legacy_missing = e
        {}
      end
    end

    def parse_sums(text)
      text.each_line.with_object({}) do |line, acc|
        sha256, file = line.strip.split(/\s+/, 2)
        acc[file.sub(/\A\*/, "")] = sha256.downcase if file && sha256 =~ /\A[0-9a-f]{64}\z/i
      end
    end

    def github_token
      ENV.fetch("GITHUB_TOKEN", nil) || ENV.fetch("GH_TOKEN", nil)
    end

    def download(url, dest)
      FileUtils.mkdir_p(File.dirname(dest))
      File.binwrite(dest, read_url(url))
    rescue TebakoRuntimeBuilder::Error
      FileUtils.rm_f(dest)
      raise
    end

    def read_url(url, redirects_left = MAX_REDIRECTS) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
      uri = URI.parse(url)
      return read_file_url(uri) if uri.scheme == "file"
      raise TebakoRuntimeBuilder::Error.new("too many redirects fetching #{url}", 122) if redirects_left.zero?

      response = UrlFetch.get(uri, code: 122)
      case response
      when Net::HTTPSuccess then response.body
      when Net::HTTPRedirection
        read_url(URI.join(url, response["location"]).to_s, redirects_left - 1)
      when Net::HTTPNotFound
        raise TebakoRuntimeBuilder::NotFoundError.new("#{response.code} #{response.message} fetching #{url}", 122)
      else
        raise TebakoRuntimeBuilder::Error.new(
          "#{response.code} #{response.message} fetching #{url}", 122
        )
      end
    end

    def read_file_url(uri)
      # RFC 8089: a Windows drive letter rides the file URL path as
      # /D:/...; a mingw/ucrt ruby needs D:/... (the slashed form is
      # EINVAL to File.binread). This is URL decoding, not a fallback.
      path = uri.path.sub(%r{\A/([A-Za-z]:/)}, '\1')
      File.binread(path)
    rescue Errno::ENOENT
      raise TebakoRuntimeBuilder::NotFoundError.new("not found: #{path}", 122)
    end
  end
end
