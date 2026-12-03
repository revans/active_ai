require "rails/generators"

module ActiveAI
  module Generators
    # rails generate active_ai:eval Refund   (or RefundAgent) -> test/evals/refund_agent_eval.rb
    class EvalGenerator < Rails::Generators::NamedBase
      namespace "active_ai:eval"
      source_root File.expand_path("templates", __dir__)
      desc "Creates an ActiveAI::Eval for an agent in test/evals. Evals call a real model, so `rails test` does not run them: use `bin/rails ai:eval`."

      def create_eval
        template "eval.rb.tt", "test/evals/#{agent_name.underscore}_eval.rb"
      end

      private

      # "Refund" and "RefundAgent" both mean RefundAgent.
      def agent_name = "#{class_name.delete_suffix('Agent')}Agent"
    end
  end
end
