require "test_helper"
require "tmpdir"
require "rails/generators/test_case"
require "generators/active_ai/eval/eval_generator"
require "active_ai/eval"

# rails generate active_ai:eval Refund -> test/evals/refund_agent_eval.rb, an ActiveAI::Eval that `rake ai:eval` can plan and run.
class ActiveAIEvalGeneratorTest < Rails::Generators::TestCase
  tests ActiveAI::Generators::EvalGenerator
  destination File.join(Dir.tmpdir, "active_ai_eval_generator_tests_#{Process.pid}")
  setup :prepare_destination

  test "creates the eval for the agent in test/evals" do
    run_generator %w[refund]

    assert_file "test/evals/refund_agent_eval.rb" do |content|
      assert_match(/^class RefundAgentEval < ActiveAI::Eval$/, content)
      assert_match(/^  agent RefundAgent$/, content)
      assert_match(/require "active_ai\/eval"/, content)
      assert_match(/eval "answers a plain request" do/, content)
    end
  end

  test "Refund, refund and RefundAgent all mean RefundAgent" do
    %w[Refund refund RefundAgent refund_agent].each do |name|
      prepare_destination
      run_generator [ name ]
      assert_file "test/evals/refund_agent_eval.rb", /class RefundAgentEval < ActiveAI::Eval/
      assert_no_file "test/evals/refund_agent_agent_eval.rb"
    end
  end

  test "the generated eval loads against the real DSL, plans, and runs offline with a scripted agent" do
    run_generator %w[refund]
    scripted = Class.new do
      def initialize(**) = nil

      def generate
        ActiveAI::Response.new(text: "Hi there", data: nil, data_error: nil, provider: :test, requested_model: "m", model: "m", finish_reason: :complete,
                               raw_finish_reason: "stop", refusal: nil, usage: {}, turns: 1, request_id: "r", tool_calls: [], latency: 0.01,
                               start_time: Time.now, end_time: Time.now)
      end
    end
    Object.const_set(:RefundAgent, scripted)
    load File.join(destination_root, "test/evals/refund_agent_eval.rb")

    plan = ActiveAI::Eval::Plan.new([ RefundAgentEval ])
    assert_equal [ [ "answers a plain request", 5 ] ], plan.items.map { |item| [ item.name, item.runs ] }

    previous = ENV["RUN"]
    ENV["RUN"] = "1"
    RefundAgentEval.record_path = File.join(destination_root, "runs.jsonl")
    result = RefundAgentEval.new("test_eval_answers_a_plain_request").run
    assert_empty result.failures, "the starter eval passes against an agent that finishes"
    assert_equal 5, JSON.parse(File.read(File.join(destination_root, "runs.jsonl")))["results"].size
  ensure
    ENV["RUN"] = previous
    Minitest::Runnable.runnables.delete(RefundAgentEval) if defined?(RefundAgentEval)
    Object.send(:remove_const, :RefundAgentEval) if defined?(RefundAgentEval)
    Object.send(:remove_const, :RefundAgent) if defined?(RefundAgent)
  end
end
