require "rails/generators"

module ActiveAI
  module Generators
    class AgentGenerator < Rails::Generators::NamedBase
      namespace "active_ai:agent"
      source_root File.expand_path("templates", __dir__)
      desc "Creates an ApplicationAgent subclass, its unit test in test/ai/agents, and an eval for it in test/evals."
      class_option :eval, type: :boolean, default: true, desc: "Also create the eval (test/evals). Evals call a real model, so `rails test` does not run them; --no-eval skips it."

      def create_agent
        template "agent.rb.tt", "app/ai/agents/#{file_name}_agent.rb"
      end

      def create_agent_test
        template "agent_test.rb.tt", "test/ai/agents/#{file_name}_agent_test.rb"
      end

      # The eval is for the class this generator just made, whatever it is called ("RefundAgent" makes RefundAgentAgent), so it is
      # handed the full class name. No options are passed on purpose: an invoked generator then inherits this one's (--skip, --force,
      # --quiet, --pretend) and its behavior, so `rails destroy` removes the eval with the agent.
      def create_agent_eval
        invoke "active_ai:eval", [ "#{class_name}Agent" ] if options[:eval]
      end
    end
  end
end
