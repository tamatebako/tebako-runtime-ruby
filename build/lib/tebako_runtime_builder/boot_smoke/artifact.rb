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
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
# THE POSSIBILITY OF SUCH DAMAGE.

module TebakoRuntimeBuilder
  class BootSmoke
    # Name model of a runtime package artifact, dual-era (tebako#716):
    # tebako-runtime-<tebako x.y.z>-[ruby-]<ruby x.y.z>[-suffix]-<platform id>[.exe]
    # — the language segment rides only >= 0.17.0 lines (PackageName owns
    # the gate); the parser accepts both spellings forever, exactly like
    # the tebako-release gem's dual-era parser. The platform id itself
    # carries dashes (linux-gnu-x86_64), so the versions anchor the parse
    # from the front; a prerelease ruby suffix (4.1.0-preview2) rides the
    # ruby segment.
    class Artifact
      # The platform id starts with its OS token (linux-gnu / linux-musl /
      # macos / windows), which disambiguates a prerelease ruby suffix
      # (-preview2) from the platform segment.
      PLATFORM = /(?:linux-gnu|linux-musl|macos|windows)-[a-z0-9_]+(?:-[a-z0-9_]+)*/
      NAME_RE = /\Atebako-runtime-(?<tebako>\d+\.\d+\.\d+)-(?:(?<lang>[a-z0-9]+)-)?
                  (?<ruby>\d+\.\d+\.\d+(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?)-
                  (?<platform>#{PLATFORM})(?:\.exe)?\z/x

      def initialize(basename)
        match = NAME_RE.match(basename)
        unless match
          raise TebakoRuntimeBuilder::Error.new(
            "'#{basename}' is not a tebako runtime artifact name " \
            "(tebako-runtime-<tebako>-[<lang>-]<ruby>-<platform>[.exe])", 142
          )
        end

        @tebako_version = match[:tebako]
        @ruby_version = match[:ruby]
        @platform_id = match[:platform]
      end

      attr_reader :tebako_version, :ruby_version, :platform_id

      def ruby_major
        @ruby_major ||= @ruby_version.split(".").first.to_i
      end

      # The interpreter's RUBY_VERSION: upstream omits the prerelease
      # suffix from RUBY_VERSION (4.1.0-preview2 reports "4.1.0", the
      # suffix lives in RUBY_DESCRIPTION), while ruby_version here is the
      # artifact's release name.
      def ruby_base_version
        @ruby_base_version ||= @ruby_version.split("-", 2).first
      end
    end
  end
end
