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

require "open3"

module TebakoRuntimeBuilder
  # The wasi runtime pair's boot smoke (tamatebako/tebako#1309,
  # tebako-runtime-ruby#509): the wasm counterpart of BootSmoke.
  #
  # A wasm artifact cannot exec on the build runner, so the smoke runs the
  # pair under a preview1 host (wasmtime, pinned in ci/wasm-host.sh): the
  # host preopens the env image's directory at the guest directory the
  # tebako-wasm guest namespace names (/tebako/env, spec 17 §1a) and hands
  # the driver the guest spelling of the image through TEBAKO_RUNTIME_IMAGE.
  # The driver mounts the image whole at the runtime root (/__tfs__) through
  # the same TFS mount fabric a native boot uses; the interpreter then runs
  # with its own args (the spec-17 smoke form: no --tebako-entry).
  #
  # The artifact resolution mirrors BootSmoke's discipline: exactly one
  # wasi-wasm32 module in the root with its .tfs image beside it — none or
  # several fail named (148), never a guess.
  class WasiBootSmoke
    # The tebako-wasm guest namespace: the env image's host directory is
    # preopened at this guest directory (crates/tebako-wasm/src/lib.rs
    # GUEST_ENV_DIR).
    GUEST_ENV_DIR = "/tebako/env"

    REFUSAL = 148

    attr_reader :module_path, :image_path

    def initialize(root = ENV.fetch("TEBAKO_RUNTIME_ROOT", nil))
      @module_path, @image_path = resolve_pair(root)
    end

    # The wasm host: WASMTIME names an explicit wasmtime binary; a PATH
    # lookup is the fallback. Absence fails named — the smoke never skips
    # silently on a leg that was told to run it.
    def self.wasmtime
      explicit = ENV.fetch("WASMTIME", nil)
      return explicit if explicit && File.executable?(explicit)

      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
        candidate = File.join(dir, "wasmtime")
        return candidate if File.file?(candidate) && File.executable?(candidate)
      end
      raise TebakoRuntimeBuilder::Error.new(
        "no wasm host: set WASMTIME to a wasmtime binary (ci/wasm-host.sh installs the pinned one) " \
        "or have wasmtime on PATH", REFUSAL
      )
    end

    # Run a ruby script inside the guest against the pair. Returns
    # [stdout, stderr, status].
    def run(script, env: {})
      args = [self.class.wasmtime, "run",
              "--dir", "#{File.dirname(@image_path)}::#{GUEST_ENV_DIR}",
              "--env", "TEBAKO_RUNTIME_IMAGE=#{guest_image_path}"]
      env.each { |key, value| args += ["--env", "#{key}=#{value}"] }
      args += [@module_path, "-e", script]
      Open3.capture3(*args)
    end

    # The guest spelling of the env image (TEBAKO_RUNTIME_IMAGE).
    def guest_image_path
      "#{GUEST_ENV_DIR}/#{File.basename(@image_path)}"
    end

    private

    def resolve_pair(root) # rubocop:disable Metrics/AbcSize,Metrics/MethodLength -- the three named refusals + the lookup
      if root.nil? || root.to_s.empty?
        raise TebakoRuntimeBuilder::Error.new(
          "TEBAKO_RUNTIME_ROOT is not set — point it at the leg's runtime-packages directory", REFUSAL
        )
      end

      dir = File.file?(root) ? File.dirname(root) : root
      modules = Dir.children(dir).sort.grep(/-wasi-wasm32\z/)
      if modules.empty?
        raise TebakoRuntimeBuilder::Error.new(
          "no tebako wasi runtime module (tebako-runtime-*-wasi-wasm32) in #{dir}", REFUSAL
        )
      end
      if modules.length > 1
        raise TebakoRuntimeBuilder::Error.new(
          "several tebako wasi runtime modules in #{dir} (#{modules.join(", ")}) — point TEBAKO_RUNTIME_ROOT " \
          "at one leg's runtime-packages", REFUSAL
        )
      end

      mod = File.join(dir, modules.first)
      image = "#{mod}.tfs"
      unless File.file?(image)
        raise TebakoRuntimeBuilder::Error.new(
          "the wasi pair's env image #{image} is missing — a module without its image cannot boot", REFUSAL
        )
      end
      [mod, image]
    end
  end
end
