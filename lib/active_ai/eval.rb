# PROTOTYPE (2026-12-02): the cheapest test of the ActiveAI::Eval idea (~/.dna/ideas/active-ai-eval/idea.md).
# Not required by active_ai.rb, not released. A Minitest class where each `eval` block runs N times against the real
# model and passes when enough runs pass. Without RUN=1 it only plans: it skips and says how many calls it would make.
require "json"

module ActiveAI
  class Eval < ActiveSupport::TestCase
    class_attribute :_runs, default: 3
    class_attribute :_pass_rate, default: 0.8

    class << self
      def live? = ENV["RUN"] == "1"
      def runs(count) = (self._runs = count)
      def pass_rate(rate) = (self._pass_rate = rate)
      def agent(klass = nil) = klass ? (@agent_class = klass) : @agent_class
      def run_provider = (ENV["EVAL_PROVIDER"] || "anthropic").to_sym
      def run_model = ENV["EVAL_MODEL"] || "claude-haiku-5-5"

      # One eval = one Minitest test. The block runs `runs` times; each run is scored on its own.
      def eval(name, runs: nil, pass_rate: nil, &block)
        count, threshold = runs || _runs, pass_rate || _pass_rate
        define_method("test_eval_#{name.parameterize(separator: '_')}") do
          skip "plan: #{count} real calls (RUN=1 to make them)" unless ActiveAI::Eval.live?

          results = Array.new(count) { |index| score_one(index + 1, &block) }
          passed = results.count { |result| result[:passed] }
          record(name, results)
          assert_operator passed.fdiv(count), :>=, threshold,
            "#{name}: #{passed}/#{count} runs passed (needs #{(threshold * 100).round}%)\n" +
            results.reject { |r| r[:passed] }.map { |r| "  run #{r[:run]}: #{r[:why]}" }.join("\n")
        end
      end
    end

    # Builds the agent with this run's provider and model, calls it, and returns the Response.
    def ask(**arguments)
      self.class.agent.new(**arguments, provider: self.class.run_provider, model: self.class.run_model).generate.tap { |response| @last_text = response.text.to_s }
    end

    # The free assertions, ported from the generated Evaluation::Checks.
    def assert_finished(response)
      assert response.complete?, "did not finish: #{response.finish_reason.inspect} (#{response.raw_finish_reason.inspect})"
    end

    def assert_excludes(response, text) = refute_includes(response.text.to_s.downcase, text.downcase)
    def assert_contains(response, text) = assert_includes(response.text.to_s.downcase, text.downcase)

    private

    # One run: a failed assertion or a provider error is a failed run, never a crash of the whole eval.
    def score_one(run, &block)
      @last_text = nil
      instance_exec(&block)
      { run: run, passed: true, why: nil, text: @last_text.to_s[0, 600] }
    rescue Minitest::Assertion, ActiveAI::Error => failure
      { run: run, passed: false, why: failure.message.gsub(/\s+/, " ")[0, 300], text: @last_text.to_s[0, 6000] }
    end

    def record(name, results)
      path = Rails.root.join("../../tmp/eval_runs.jsonl")
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, "a") do |file|
        file.puts JSON.generate(at: Time.now.utc.iso8601, eval: "#{self.class.name}: #{name}", model: self.class.run_model, results: results)
      end
    end
  end
end
