require "test_helper"
require "active_ai/eval"
require "open3"
require "tmpdir"

# Comparison mode of ActiveAI::Eval, offline: the same evals under several providers, models and agent versions, scored into one
# scorecard. Fake agents decide their answer from the provider or the version, so nothing here calls a model.
class ActiveAIEvalComparisonTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper

  # Answers "ok" for the :good provider and "bad" for any other. Remembers who asked, to prove the variant reached the agent.
  class ProviderAgent
    class << self
      attr_accessor :calls, :builder
    end

    def initialize(provider:, model:, **)
      ProviderAgent.calls << [ provider, model ]
      @provider = provider
    end

    def generate = ProviderAgent.builder.build_ai_response(text: @provider == :good ? "ok" : "bad")
  end

  class OldAgent < ProviderAgent
    def generate = ProviderAgent.builder.build_ai_response(text: "old")
  end

  class NewAgent < ProviderAgent
    def generate = ProviderAgent.builder.build_ai_response(text: "new")
  end

  Variant = ActiveAI::Eval::Variant

  setup do
    ProviderAgent.calls = []
    ProviderAgent.builder = self
    ActiveAI::Eval.reset_scorecard
    @previous_run = ENV["RUN"]
    ENV["RUN"] = "1"
    @created = []
    @record_path = File.join(Dir.mktmpdir, "runs.jsonl")
  end

  teardown do
    ENV["RUN"] = @previous_run
    ActiveAI::Eval.variants = nil
    @created.each { |klass| Minitest::Runnable.runnables.delete(klass) }
  end

  def run_comparison(variants, runs: 5, pass_rate: 1.0, versions: nil, &block)
    ActiveAI::Eval.variants = variants
    record_path = @record_path
    klass = Class.new(ActiveAI::Eval) do
      agent ProviderAgent
      agent_versions(versions) if versions
      self.record_path = record_path
      eval("case", runs: runs, pass_rate: pass_rate) { instance_exec(ask(message: "hi"), &block) }
    end
    @created << klass
    klass.new("test_eval_case").run
  end

  test "every variant gets the runs, and the scorecard counts the passes per variant" do
    variants = [ Variant.new(provider: :good, model: "m1", version: nil), Variant.new(provider: :bad, model: nil, version: nil) ]
    result = run_comparison(variants) { |answer| assert_contains answer, "ok" }

    entries = ActiveAI::Eval.scorecard.entries
    assert_equal [ [ "good/m1", 5 ], [ "bad/default", 0 ] ], entries.map { |e| [ e.variant.label, e.passed ] }
    assert_equal 10, ProviderAgent.calls.size
    assert_equal [ [ :good, "m1" ] ] * 5 + [ [ :bad, nil ] ] * 5, ProviderAgent.calls, "provider and model reach the agent"
    assert_empty result.failures, "a comparison reports; it does not fail an eval below its pass rate"
  end

  test "agent versions pick the agent class, and the versions are compared on the same provider" do
    variants = %w[v1 v2].map { |version| Variant.new(provider: :good, model: "m", version: version) }
    run_comparison(variants, runs: 2, versions: { "v1" => OldAgent, "v2" => NewAgent }) { |answer| assert_contains answer, "new" }

    assert_equal [ [ "good/m v1", 0 ], [ "good/m v2", 2 ] ], ActiveAI::Eval.scorecard.entries.map { |e| [ e.variant.label, e.passed ] }
  end

  test "every run is recorded with the variant it ran under" do
    run_comparison([ Variant.new(provider: :good, model: "m1", version: nil) ], runs: 1) { |answer| assert_contains answer, "ok" }

    line = JSON.parse(File.readlines(@record_path).last)
    assert_equal "good/m1", line["variant"]
    assert_equal "m1", line["model"]
  end

  test "an agent version that was not declared is an error that lists the declared ones" do
    klass = Class.new(ActiveAI::Eval) { agent ProviderAgent; agent_versions "v1" => ProviderAgent }
    error = assert_raises(ArgumentError) { klass.agent_for("v9") }
    assert_match(/no agent version "v9" \(declared: \["v1"\]\)/, error.message)
    assert_same ProviderAgent, klass.agent_for(nil)
  end

  test "Variant.parse makes every combination of providers and versions" do
    assert_nil Variant.parse(providers: nil, versions: "  ")

    both = Variant.parse(providers: "anthropic:claude-haiku-5-5, openai", versions: "v1,v2")
    assert_equal [ "anthropic/claude-haiku-5-5 v1", "anthropic/claude-haiku-5-5 v2", "openai/default v1", "openai/default v2" ], both.map(&:label)

    only_versions = Variant.parse(versions: "v1,v2")
    assert_equal [ ActiveAI::Eval.run_provider ] * 2, only_versions.map(&:provider)
    assert_equal [ ActiveAI::Eval.run_model ] * 2, only_versions.map(&:model)

    assert_equal [ nil ], Variant.parse(providers: "openai").map(&:version)
    assert_equal "gpt:4", Variant.parse(providers: "openai:gpt:4").first.model, "only the first colon splits"
  end

  test "the scorecard prints evals down and variants across" do
    card = ActiveAI::Eval::Scorecard.new
    a = Variant.new(provider: :anthropic, model: "haiku", version: nil)
    b = Variant.new(provider: :openai, model: nil, version: nil)
    card.add(eval: "RefundEval: late", variant: a, passed: 5, runs: 5)
    card.add(eval: "RefundEval: late", variant: b, passed: 3, runs: 5)
    card.add(eval: "RefundEval: early", variant: a, passed: 4, runs: 5)

    lines = card.to_s.lines.map(&:rstrip)
    assert_equal "Comparison: runs that passed, per variant", lines.first
    assert_match(/anthropic\/haiku\s+openai\/default/, lines[2])
    assert_match(/RefundEval: late\s+5\/5 \(100%\)\s+3\/5 \(60%\)/, lines[3])
    assert_match(/RefundEval: early\s+4\/5 \(80%\)\s+-\z/, lines[4])
  end

  test "a run the provider never answered is shown apart and left out of the percentage" do
    card = ActiveAI::Eval::Scorecard.new
    a = Variant.new(provider: :anthropic, model: "haiku", version: nil)
    b = Variant.new(provider: :openai, model: nil, version: nil)
    card.add(eval: "E: one", variant: a, passed: 4, runs: 5, no_answer: 1)
    card.add(eval: "E: one", variant: b, passed: 0, runs: 5, no_answer: 5)

    row = card.to_s.lines.map(&:rstrip).last
    assert_match(/E: one\s+4\/4 \(100%\) \+1 no answer\s+no answer\z/, row)
  end

  test "in a comparison a provider error counts as no answer for that variant, not as a failed run" do
    ProviderAgent.calls = []
    failing = Class.new(ProviderAgent) { def generate = raise(ActiveAI::ProviderError.new("401", status: 401)) }
    ActiveAI::Eval.variants = [ Variant.new(provider: :good, model: nil, version: "bad_key"), Variant.new(provider: :good, model: nil, version: "ok") ]
    record_path = @record_path
    klass = Class.new(ActiveAI::Eval) do
      agent_versions "bad_key" => failing, "ok" => ProviderAgent
      self.record_path = record_path
      eval("case", runs: 2) { assert_contains ask(message: "hi"), "ok" }
    end
    @created << klass
    klass.new("test_eval_case").run

    bad, good = ActiveAI::Eval.scorecard.entries
    assert_equal [ 0, 2, 2 ], [ bad.passed, bad.runs, bad.no_answer ]
    assert_equal [ 2, 2, 0 ], [ good.passed, good.runs, good.no_answer ]
    assert_match(/no answer\s+2\/2 \(100%\)/, ActiveAI::Eval.scorecard.to_s)
  end

  test "Plan multiplies the calls by the variants, finds missing keys per provider, and missing versions per class" do
    klass = Class.new(ActiveAI::Eval) { def self.name = "RefundEval" }
    klass.agent_versions "v1" => ProviderAgent
    klass.eval("one", runs: 3) { }
    @created << klass
    variants = [ Variant.new(provider: :keyed, model: nil, version: "v1"), Variant.new(provider: :unkeyed, model: nil, version: "v2") ]

    ENV["KEYED_API_KEY"] = "x"
    plan = ActiveAI::Eval::Plan.new([ klass ], variants: variants)

    assert_equal 6, plan.calls
    assert_equal [ :unkeyed ], plan.missing_keys
    assert_equal [ %(RefundEval has no agent version "v2" (declared: ["v1"])) ], plan.missing_versions
    assert_match "comparing 2 variants", plan.to_s
    assert_match "keyed/default v1 (key found)", plan.to_s
    assert_match "unkeyed/default v2 (key MISSING)", plan.to_s
    assert_match "(3 per variant)", plan.to_s
    assert_equal 3, ActiveAI::Eval::Plan.new([ klass ]).calls, "no variants: the usual one-run plan"
  ensure
    ENV.delete("KEYED_API_KEY")
  end

  # rake ai:eval end to end, in a subprocess against the dummy app.
  COMPARE_FILE = <<~RUBY
    require "minitest/autorun"
    require "active_ai/eval"

    class CompareTaskAgent
      def initialize(provider:, model:, **) = (@provider = provider)
      def generate = ActiveAI::Response.new(text: (@provider == :scripted ? "ok" : "bad"), data: nil, data_error: nil, provider: @provider,
        requested_model: "m", model: "m", finish_reason: :complete, raw_finish_reason: "stop", refusal: nil, usage: {}, turns: 1,
        request_id: "r", tool_calls: [], latency: 0.01, start_time: Time.now, end_time: Time.now)
    end

    class CompareTaskEval < ActiveAI::Eval
      agent CompareTaskAgent
      agent_versions "v1" => CompareTaskAgent
      runs 4
      eval("says ok") { assert_contains ask(message: "hi"), "ok" }
    end
  RUBY

  def run_task(env = {})
    dir = Dir.mktmpdir
    File.write(File.join(dir, "compare_eval.rb"), COMPARE_FILE)
    script = 'ENV["RAILS_ENV"] = "test"; require "./test/dummy/config/environment"; Rails.application.load_tasks; Rake::Task["ai:eval"].invoke'
    Open3.capture2e({ "FILES" => File.join(dir, "*_eval.rb"), "RUN" => nil, "SCRIPTED_API_KEY" => "x", "OTHER_API_KEY" => "x" }.merge(env),
                    RbConfig.ruby, "-Ilib", "-e", script, chdir: File.expand_path("../..", __dir__))
  end

  test "rake ai:eval PROVIDERS= plans the variants and the total calls, and sends nothing" do
    output, status = run_task("PROVIDERS" => "scripted:m1,other:m2")

    assert status.success?, output
    assert_match "comparing 2 variants", output
    assert_match "scripted/m1 (key found)", output
    assert_match "other/m2 (key found)", output
    assert_match "at least 8 real model calls (4 per variant)", output
    assert_match "Nothing was sent", output
    refute_match "Comparison: runs that passed", output
  end

  test "RUN=1 with PROVIDERS= runs every variant once and prints the scorecard" do
    output, status = run_task("RUN" => "1", "PROVIDERS" => "scripted:m1,other:m2")

    assert status.success?, "a comparison does not fail on a low pass rate:\n#{output}"
    assert_match "Comparison: runs that passed, per variant", output
    assert_match(/CompareTaskEval: says ok\s+4\/4 \(100%\)\s+0\/4 \(0%\)/, output)
    assert_equal 1, output.scan("Finished in").size
  end

  test "VERSIONS= compares versions declared by the class" do
    output, status = run_task("RUN" => "1", "VERSIONS" => "v1", "EVAL_PROVIDER" => "scripted")

    assert status.success?, output
    assert_match "scripted/default v1", output, "a provider override with no EVAL_MODEL asks for the agent's own default model"
    assert_match(/4\/4 \(100%\)/, output)
  end

  test "a version no eval class declares stops the comparison before anything runs" do
    output, status = run_task("RUN" => "1", "VERSIONS" => "v9", "EVAL_PROVIDER" => "scripted")

    refute status.success?
    assert_match(/Not comparing:\s+CompareTaskEval has no agent version "v9"/, output)
    refute_match "Run options", output
  end

  test "RUN=1 names every provider that has no key" do
    output, status = run_task("RUN" => "1", "PROVIDERS" => "scripted:m1,other:m2", "OTHER_API_KEY" => nil)

    refute status.success?
    assert_match "Not running: no API key for other", output
    refute_match "Run options", output
  end
end
