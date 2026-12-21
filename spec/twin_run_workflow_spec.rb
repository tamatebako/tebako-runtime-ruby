# frozen_string_literal: true

require "spec_helper"
require "yaml"

# twin-run.yml is the E3/E4/E5 dispatch surface: two cold builds of one
# commit diffed by ci/twin-verdict.sh, plus the codegen-probe job — the
# E5 TU-level leg whose subject arm must compile the SHIPPED flag set
# (#390's option-A pin: the factory's BuildPasses.apply_codegen_pins!
# pins the probe tree; the probe reads the flags back out of the pinned
# extconf.rb, never a re-spelling). The structural locks here keep the
# pin's ride on the darwin leg honest: the probe job runs the script on
# the rolling toolchain (macos-15 = Apple clang 16 on arm64), and the
# gate-selftest fires whenever the verification machinery changes.
RSpec.describe "twin-run workflow" do
  let(:workflow_path) { File.join(REPO_ROOT, ".github", "workflows", "twin-run.yml") }
  let(:workflow) { YAML.load_file(workflow_path) }
  let(:text) { File.read(workflow_path) }
  let(:probe_text) { File.read(File.join(REPO_ROOT, "ci", "codegen-probe.sh")) }

  it "runs the codegen probe on the rolling darwin toolchain with the leg identity flowed" do
    probe = workflow.fetch("jobs").fetch("codegen-probe")
    expect(probe.fetch("if")).to include("inputs.platform == 'macos'")
    expect(probe.fetch("runs-on")).to eq("${{ inputs.arch == 'arm64' && 'macos-15' || 'macos-15-intel' }}")
    run_step = probe.fetch("steps").find { |step| step["run"].to_s.include?("ci/codegen-probe.sh") }
    expect(run_step.dig("env", "HOST_ID")).to eq("${{ inputs.platform }}-${{ inputs.arch }}")
    expect(run_step.dig("env", "RUBY_VERSION")).to eq("${{ inputs.ruby_version }}")
  end

  # The option-A wiring: the probe's subject arm must ride the factory's
  # own pin entry point (the shipped prepare path), never a probe-side
  # flag re-spelling — and the pin's presence on macos-arm64 must be
  # asserted, so a dropped pin fails by name before a compile.
  it "wires the probe's subject arm to the factory's own pin entry point" do
    expect(probe_text).to include("TebakoRuntimeBuilder::BuildPasses.apply_codegen_pins!")
    expect(probe_text).to match(/pin_flags=.*?extconf\.rb/m)
    expect(probe_text).to include("the darwin-arm64 -fno-vectorize pin did not land")
  end

  # The probe changes directory into its work tree and the extracted ruby
  # source; the factory model (build/lib) must therefore be addressed
  # absolutely. A relative -Ibuild/lib died with LoadError on the first
  # real dispatch after the nullglob fix (run 50778166075).
  it "resolves the factory model absolutely after the probe changes directory" do
    expect(probe_text).to include('factory_root="$(pwd)"')
    expect(probe_text).not_to match(/ruby\s+-Ibuild\/lib/)
    expect(probe_text.scan(/ruby\s+-I/).length).to be >= 3
    probe_text.scan(/ruby\s+-I(\S+)/).each do |match|
      expect(match.first).to include("$factory_root")
    end
  end

  # The verdict labels name the two arm runs; the run ids land via
  # $GITHUB_ENV, so the env values must read them through the env context
  # (a bare shell spelling is never expanded in an env value and left the
  # verdict.json labels as literal "$run_id_a").
  it "interpolates the arm run ids into the verdict labels" do
    expect(text).to include("ARM_A_LABEL: \"run ${{ env.run_id_a }}")
    expect(text).to include("ARM_B_LABEL: \"run ${{ env.run_id_b }}")
  end

  # Two proof dispatches at once can cross-match the arm-run discovery on
  # the dispatch ref (the linux-musl pair raced on 2026-12-21): proof
  # dispatches serialize, PR selftests keep their own group.
  it "serializes proof dispatches so concurrent twins cannot cross-match arms" do
    concurrency = workflow.fetch("concurrency")
    expect(concurrency.fetch("group")).to eq("twin-run-${{ github.event_name }}")
    expect(concurrency.fetch("cancel-in-progress")).to be(false)
  end

  it "runs the verdict's own gate on every change to the verification machinery" do
    paths = workflow.dig(true, "pull_request", "paths") # YAML 1.1: the `on:` key parses as boolean true
    expect(paths).to include(".github/workflows/twin-run.yml", "ci/twin-verdict.sh",
                             "ci/twin-verdict-selftest.sh", "ci/codegen-probe.sh")
    selftest = workflow.fetch("jobs").fetch("gate-selftest")
    step = selftest.fetch("steps").find { |s| s["run"].to_s.include?("twin-verdict-selftest.sh") }
    expect(step.fetch("run")).to include("--assert", "--raw-red")
  end

  # A proof can never touch a release: the only contents:write grants in
  # the file are the cold arm's ref seat + its cleanup (branch-scoped,
  # never the default branch's tree).
  it "holds no release-mutating grant outside the cold-arm ref seat and its cleanup" do
    expect(workflow.fetch("permissions")).to eq("contents" => "read")
    workflow.fetch("jobs").each do |name, job|
      perms = job.fetch("permissions", {})
      perms.each do |scope, level|
        next unless scope == "contents" && level == "write"

        expect(%w[arm-ref cleanup]).to include(name),
                                       "a contents:write grant crept into #{name}"
      end
    end
  end
end
