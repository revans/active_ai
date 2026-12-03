require "test_helper"
require "active_ai/eval"
require "open3"
require "tmpdir"

# `rake ai:eval` and the plan behind it, offline. The task runs in a subprocess against the dummy app, with evals written to a temp
# directory whose agent is a script, so nothing here calls a model or needs a key.
class ActiveAIEvalTaskTest < ActiveSupport::TestCase
  GEM_ROOT = File.expand_path("../..", __dir__)

  EVAL_FILE = <<~RUBY
    require "minitest/autorun" # what an app's test_helper does: without the task's guard, the evals would run a second time at exit
    require "active_ai/eval"

    class ScriptedTaskAgent
      def initialize(**) = nil
      def generate = ActiveAI::Response.new(text: "ok", data: nil, data_error: nil, provider: :test, requested_model: "m", model: "m",
        finish_reason: :complete, raw_finish_reason: "stop", refusal: nil, usage: {}, turns: 1, request_id: "r", tool_calls: [],
        latency: 0.01, start_time: Time.now, end_time: Time.now)
    end

    class RefundTaskEval < ActiveAI::Eval
      agent ScriptedTaskAgent
      runs 3
      eval("says ok") { assert_contains ask(message: "hi"), "ok" }
      eval("says never", runs: 2, pass_rate: 1.0) { assert_contains ask(message: "hi"), "never" }
    end

    class ShippingTaskEval < ActiveAI::Eval
      agent ScriptedTaskAgent
      eval("also ok", runs: 4) { assert_contains ask(message: "hi"), "ok" }
    end
  RUBY

  setup do
    @dir = Dir.mktmpdir
    File.write(File.join(@dir, "task_eval.rb"), EVAL_FILE)
  end

  def run_task(env = {})
    script = 'ENV["RAILS_ENV"] = "test"; require "./test/dummy/config/environment"; Rails.application.load_tasks; Rake::Task["ai:eval"].invoke'
    Open3.capture2e({ "FILES" => File.join(@dir, "*_eval.rb"), "EVAL_PROVIDER" => "scripted", "RUN" => nil }.merge(env),
                    RbConfig.ruby, "-Ilib", "-e", script, chdir: GEM_ROOT)
  end

  test "the plan lists every eval, its runs and pass rate, and the call total, and sends nothing" do
    output, status = run_task("SCRIPTED_API_KEY" => "x")

    assert status.success?, output
    assert_match "plan only, nothing sent", output
    assert_match "provider: scripted", output
    assert_match "key found", output
    assert_match "RefundTaskEval", output
    assert_match "says ok: 3 runs, passes at 80%", output
    assert_match "says never: 2 runs, passes at 100%", output
    assert_match "also ok: 4 runs, passes at 80%", output
    assert_match "at least 9 real model calls", output
    assert_match "Nothing was sent", output
    refute_match "Run options", output, "a plan must not start Minitest, even when the evals load test_helper"
  end

  test "ONLY narrows both the plan and the run to the matching evals" do
    output, status = run_task("ONLY" => "shipping", "SCRIPTED_API_KEY" => "x")

    assert status.success?, output
    assert_match "also ok", output
    refute_match "says ok", output
    assert_match "at least 4 real model calls", output
  end

  test "RUN=1 runs the evals through Minitest and a failing eval fails the task" do
    output, status = run_task("RUN" => "1", "SCRIPTED_API_KEY" => "x")

    assert_match "RefundTaskEval#test_eval_says_ok", output
    assert_match "RefundTaskEval#test_eval_says_never", output
    assert_match "ShippingTaskEval#test_eval_also_ok", output
    assert_match(/3 runs, \d+ assertions, 1 failures/, output)
    assert_equal 1, output.scan("Finished in").size, "the evals ran more than once (a second run is a second bill)"
    assert_match "0/2 runs passed (needs 100%)", output
    refute status.success?, "one eval failed, so the task should exit non-zero"
    assert_match "recorded in", output
  end

  test "RUN=1 with ONLY runs just the matching eval and succeeds" do
    output, status = run_task("RUN" => "1", "ONLY" => "shipping", "SCRIPTED_API_KEY" => "x")

    assert status.success?, output
    assert_match(/1 runs, \d+ assertions, 0 failures/, output)
    assert_match "ShippingTaskEval#test_eval_also_ok", output
    refute_match "RefundTaskEval#", output
  end

  test "RUN=1 refuses to start when the provider has no key" do
    output, status = run_task("RUN" => "1", "SCRIPTED_API_KEY" => nil)

    refute status.success?
    assert_match "key MISSING", output
    assert_match "Not running: no API key for scripted", output
    refute_match "Run options", output
  end

  test "no evals found is an error that says where to put them" do
    output, status = run_task("FILES" => File.join(@dir, "nothing_*.rb"))

    refute status.success?
    assert_match "No evals found", output
    assert_match "test/evals/*_eval.rb", output
  end

  test "Plan counts calls and filters by class or eval name without a subprocess" do
    refund = Class.new(ActiveAI::Eval) { def self.name = "RefundEval" }
    refund.eval("declines late refunds", runs: 5) { }
    refund.eval("approves in-window refunds", runs: 2) { }

    plan = ActiveAI::Eval::Plan.new([ refund ])
    assert_equal 7, plan.calls
    assert_equal 2, plan.items.size

    only = ActiveAI::Eval::Plan.new([ refund ], only: "declines")
    assert_equal 5, only.calls
    assert_equal "/(?i:declines)/", only.name_filter
    assert_equal 2, ActiveAI::Eval::Plan.new([ refund ], only: "refundeval").items.size, "matches the class name, any case"
    assert_equal 1, ActiveAI::Eval::Plan.new([ refund ], only: "declines late").items.size, "an eval's name as written works"
    assert_predicate ActiveAI::Eval::Plan.new([ refund ], only: "nope"), :empty?
  ensure
    Minitest::Runnable.runnables.delete(refund) if refund
  end
end
