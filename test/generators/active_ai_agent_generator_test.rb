require "test_helper"
require "tmpdir"
require "rails/generators/test_case"
require "generators/active_ai/agent/agent_generator"
require "generators/active_ai/eval/eval_generator"

# rails generate active_ai:agent Refund -> the agent, its free unit test, and an eval for it (evals are not run by `rails test`).
class ActiveAIAgentGeneratorTest < Rails::Generators::TestCase
  tests ActiveAI::Generators::AgentGenerator
  destination File.join(Dir.tmpdir, "active_ai_agent_generator_tests_#{Process.pid}")
  setup :prepare_destination

  test "creates the agent, its unit test and an eval for it" do
    run_generator %w[Refund]

    assert_file "app/ai/agents/refund_agent.rb", /^class RefundAgent < ApplicationAgent$/
    assert_file "test/ai/agents/refund_agent_test.rb", /^class RefundAgentTest < ActiveSupport::TestCase$/
    assert_file "test/evals/refund_agent_eval.rb" do |content|
      assert_match(/^class RefundAgentEval < ActiveAI::Eval$/, content)
      assert_match(/^  agent RefundAgent$/, content)
    end
  end

  test "--no-eval leaves the eval out, and the rest is the same" do
    run_generator %w[Refund --no-eval]

    assert_file "app/ai/agents/refund_agent.rb"
    assert_file "test/ai/agents/refund_agent_test.rb"
    assert_no_file "test/evals/refund_agent_eval.rb"
  end

  test "the eval is for the class the agent generator made, even when the name already ends in Agent" do
    run_generator %w[RefundAgent]

    assert_file "app/ai/agents/refund_agent_agent.rb", /^class RefundAgentAgent < ApplicationAgent$/
    assert_file "test/evals/refund_agent_agent_eval.rb" do |content|
      assert_match(/^class RefundAgentAgentEval < ActiveAI::Eval$/, content)
      assert_match(/^  agent RefundAgentAgent$/, content)
    end
  end

  test "a namespaced agent gets an eval that names the namespaced class" do
    run_generator %w[Billing::Refund]

    assert_file "test/evals/billing/refund_agent_eval.rb" do |content|
      assert_match(/^class Billing::RefundAgentEval < ActiveAI::Eval$/, content)
      assert_match(/^  agent Billing::RefundAgent$/, content)
    end
  end

  test "rails destroy removes the eval with the agent" do
    run_generator %w[Refund]
    assert_file "test/evals/refund_agent_eval.rb"

    run_generator %w[Refund], behavior: :revoke

    assert_no_file "app/ai/agents/refund_agent.rb"
    assert_no_file "test/ai/agents/refund_agent_test.rb"
    assert_no_file "test/evals/refund_agent_eval.rb"
  end

  test "running it twice does not overwrite an eval the app has edited" do
    run_generator %w[Refund]
    path = File.join(destination_root, "test/evals/refund_agent_eval.rb")
    File.write(path, File.read(path) + "\n# the app's own check\n")

    run_generator %w[Refund --skip]

    assert_match "the app's own check", File.read(path)
  end
end
