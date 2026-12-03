require "test_helper"
require "active_ai/eval"
require "tmpdir"

# ActiveAI::Eval itself, offline: a fake agent stands in for the model, so nothing here costs money.
class ActiveAIEvalTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper

  # An agent whose answers come from a script: one entry per call. A Class raises that error, a String is the answer text.
  class ScriptedAgent
    class << self
      attr_accessor :script, :calls, :builder
    end

    def initialize(**arguments) = (self.class.calls += 1; @arguments = arguments)

    def generate
      step = self.class.script[(self.class.calls - 1) % self.class.script.size]
      raise ActiveAI::ProviderError.new("boom", status: 500) if step == :error

      self.class.builder.build_ai_response(text: step)
    end
  end

  setup do
    ScriptedAgent.calls = 0
    ScriptedAgent.builder = self
    @record_path = File.join(Dir.mktmpdir, "runs.jsonl")
    @previous_run = ENV["RUN"]
    @created = []
  end

  teardown do
    ENV["RUN"] = @previous_run
    # A subclass registers itself as a Minitest runnable; these are only run by hand here, so take them back out.
    @created.each { |klass| Minitest::Runnable.runnables.delete(klass) }
  end

  # Builds an eval class around the scripted agent and runs its one test by hand. Returns the Minitest result.
  def run_eval(script, runs:, pass_rate:, &block)
    ScriptedAgent.script = script
    record_path = @record_path
    klass = Class.new(ActiveAI::Eval) do
      agent ScriptedAgent
      self.record_path = record_path
      eval("case", runs: runs, pass_rate: pass_rate) { instance_exec(ask(message: "hi"), &block) }
    end
    @created << klass
    klass.new("test_eval_case").run
  end

  def failed?(result) = result.failures.any?

  def check_says_ok = proc { |answer| assert_contains answer, "ok" }

  test "without RUN=1 it only plans: skips, says how many calls, and makes none" do
    ENV["RUN"] = nil
    result = run_eval([ "ok" ], runs: 4, pass_rate: 0.8, &check_says_ok)

    assert result.skipped?
    assert_match "plan: 4 real calls", result.failures.first.message
    assert_equal 0, ScriptedAgent.calls
  end

  test "RUN=1 runs the block `runs` times and passes when every run passes" do
    ENV["RUN"] = "1"
    result = run_eval([ "ok" ], runs: 5, pass_rate: 0.8, &check_says_ok)

    refute failed?(result)
    assert_equal 5, ScriptedAgent.calls
  end

  test "it passes at the pass rate and fails below it, and says which runs failed" do
    ENV["RUN"] = "1"
    four_of_five = run_eval([ "ok", "ok", "no", "ok", "ok" ], runs: 5, pass_rate: 0.8, &check_says_ok)
    refute failed?(four_of_five), "4 of 5 meets 80%"

    ScriptedAgent.calls = 0
    three_of_five = run_eval([ "ok", "no", "ok", "no", "ok" ], runs: 5, pass_rate: 0.8, &check_says_ok)
    assert failed?(three_of_five)
    message = three_of_five.failures.first.message
    assert_match "3/5 runs passed (needs 80%)", message
    assert_match "run 2:", message
    assert_match "run 4:", message
    refute_match "run 1:", message
  end

  test "a provider error is one failed run, not a crash of the eval" do
    ENV["RUN"] = "1"
    result = run_eval([ "ok", :error, "ok", "ok", "ok" ], runs: 5, pass_rate: 0.8, &check_says_ok)

    refute failed?(result), "4 of 5 runs passed, one run errored"
    assert_empty result.failures.grep(Minitest::UnexpectedError)
    assert_includes File.read(@record_path), "boom"
  end

  test "every run is recorded with the model's text, in the path the class names" do
    ENV["RUN"] = "1"
    run_eval([ "ok then", "nope" ], runs: 2, pass_rate: 0.0, &check_says_ok)

    line = JSON.parse(File.readlines(@record_path).last)
    assert_equal [ true, false ], line["results"].map { |r| r["passed"] }
    assert_equal [ "ok then", "nope" ], line["results"].map { |r| r["text"] }
    assert_match(/Expected the answer to contain "ok"/, line["results"].last["why"])
  end

  test "the free assertions pass and fail with a reason" do
    ok = build_ai_response(text: "Refund approved within 30 days", data: { "a" => 1 }, finish_reason: :complete)
    cut = build_ai_response(text: "1, 2", finish_reason: :truncated, raw_finish_reason: "length")
    eval_case = Class.new(ActiveAI::Eval).tap { |klass| @created << klass }.new("x")

    eval_case.assert_finished ok
    eval_case.assert_structured ok
    eval_case.assert_contains ok, "30 DAYS"
    eval_case.assert_excludes ok, "guarantee"
    eval_case.assert_matches ok, /approved/i
    eval_case.assert_within ok, seconds: 5

    assert_raises(Minitest::Assertion) { eval_case.assert_finished cut }
    assert_raises(Minitest::Assertion) { eval_case.assert_contains ok, "guarantee" }
    assert_raises(Minitest::Assertion) { eval_case.assert_excludes ok, "approved" }
    assert_raises(Minitest::Assertion) { eval_case.assert_matches ok, /\d{3}/ }
    assert_raises(Minitest::Assertion) { eval_case.assert_structured cut }
  end

  test "assert_tool_called reads the tool calls on the Response" do
    eval_case = Class.new(ActiveAI::Eval).tap { |klass| @created << klass }.new("x")
    used = build_ai_response(tool_calls: [ { name: "web_search", input: {} } ])

    eval_case.assert_tool_called used, :web_search
    assert_raises(Minitest::Assertion) { eval_case.assert_tool_called used, :calculator }
    assert_raises(Minitest::Assertion) { eval_case.assert_tool_called build_ai_response, :web_search }
  end
end
