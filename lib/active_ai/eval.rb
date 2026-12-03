# ActiveAI::Eval (0.2.0, first cut): Minitest for prompt evaluations. See ~/.dna/ideas/active-ai-eval/idea.md.
#
# Not loaded by `require "active_ai"`; an app's evals `require "active_ai/eval"`. Each `eval` block runs against the real
# model `runs` times and passes when `pass_rate` of the runs pass. Without RUN=1 it only plans: it skips and says how many
# calls it would make.
#
#   class RefundAgentEval < ActiveAI::Eval
#     agent RefundAgent
#     runs 5
#     pass_rate 0.8
#
#     eval "declines out-of-window refunds" do
#       answer = ask(message: "I bought this 90 days ago, refund me")
#       assert_finished answer
#       assert_excludes answer, "approved"
#     end
#   end
#
#   RUN=1 bin/rails test test/evals/refund_agent_eval.rb
#
# Compare providers, models or agent versions on the same evals: PROVIDERS=anthropic:claude-haiku-5-5,openai VERSIONS=v1,v2
# (versions are declared in the class with `agent_versions`). The result is a scorecard of passed runs per variant.
#
# Plan and run them all: `bin/rails ai:eval` (plan only), `RUN=1 bin/rails ai:eval`. FILES= and ONLY= narrow it.
#
# Provider and model: EVAL_PROVIDER and EVAL_MODEL (default anthropic / claude-haiku-5-5). Every run is appended to
# tmp/ai_eval_runs.jsonl under the app (ActiveAI::Eval.record_path to move it), with the model's text for each run.
require "json"
require "fileutils"
require "active_support/test_case"
require "active_ai/test_helper"

module ActiveAI
  class Eval < ActiveSupport::TestCase
    include ActiveAI::TestHelper

    class_attribute :_runs, default: 3
    class_attribute :_pass_rate, default: 0.8
    class_attribute :_evals, default: []
    class_attribute :_versions, default: {}
    class_attribute :_agent

    # A replay that cannot be trusted: the request changed since the recording, or the eval asks differently than it did.
    # Not a failed run: the recorded answers say nothing about the new prompt, so the replay stops.
    class ReplayMismatch < StandardError; end

    class << self
      def live? = ENV["RUN"] == "1"

      # REPLAY=1 scores the answers an earlier run recorded, with no model call (and no key). It wins over RUN=1.
      def replay? = ENV["REPLAY"] == "1"
      def runnable? = live? || replay?
      def runs(count) = (self._runs = checked_runs(count))
      def pass_rate(rate) = (self._pass_rate = checked_pass_rate(rate))
      def agent(klass = nil) = klass ? (self._agent = klass) : _agent
      def run_provider = (ENV["EVAL_PROVIDER"].presence || "anthropic").to_sym

      # EVAL_MODEL, else the cheap default, but only while the provider is the default too: a model name belongs to one provider,
      # so with EVAL_PROVIDER set and no EVAL_MODEL the model is nil, which means the agent's own default for that provider.
      def run_model = ENV["EVAL_MODEL"].presence || (ENV["EVAL_PROVIDER"].present? ? nil : "claude-haiku-5-5")

      attr_writer :record_path

      # Set by `rake ai:eval` (PROVIDERS=, VERSIONS=): the variants every eval runs under, or nil for an ordinary run.
      attr_accessor :variants

      # Which fields the providers sent this run (from the raw replies), and the committed baseline they are compared with.
      def observed = (@observed ||= Eval::Fields::Observed.new)
      def reset_observed = (@observed = Eval::Fields::Observed.new)
      attr_writer :baseline_dir
      def baseline_dir = @baseline_dir || ENV["EVAL_BASELINES"].presence || Rails.root.join("test/ai/baselines")
      def baseline = Eval::Fields::Baseline.new(baseline_dir)

      # What the providers charge, supplied by the app (the gem has no price list): { "model" => { input:, output: } } in dollars per
      # million tokens, set here or read from test/ai/prices.yml (EVAL_PRICES=path moves it).
      def prices=(table)
        @prices = Eval::Cost.parse(table)
      end

      def prices
        @prices ||= begin
          path = ENV["EVAL_PRICES"].presence || Rails.root.join("test/ai/prices.yml")
          File.exist?(path) ? Eval::Cost.parse(YAML.safe_load_file(path)) : {}
        end
      end

      # What each eval scored this run, for the pass-rate baseline (test/ai/baselines/passrates.jsonl, next to shapes.jsonl).
      def measured = (@measured ||= Eval::Passrates::Measured.new)
      def reset_measured = (@measured = Eval::Passrates::Measured.new)
      def passrates = Eval::Passrates::Baseline.new(baseline_dir)

      def spent = (@spent ||= Eval::Cost::Spent.new)
      def reset_spent = (@spent = Eval::Cost::Spent.new)

      def scorecard = (@scorecard ||= Eval::Scorecard.new)
      def reset_scorecard = (@scorecard = Eval::Scorecard.new)

      # Named versions of the agent under test, compared with VERSIONS=v1,v2 (a prompt change, a new agent class):
      #   agent_versions "v1" => RefundAgentV1, "v2" => RefundAgent
      def agent_versions(map) = (self._versions = map.transform_keys(&:to_s))

      def agent_for(version)
        return agent unless version
        _versions.fetch(version.to_s) { raise ArgumentError, "#{name} has no agent version #{version.inspect} (declared: #{_versions.keys.inspect})" }
      end

      # Every eval class that has declared at least one `eval`, for the plan and `rake ai:eval`.
      def defined_classes = subclasses.flat_map { |klass| [ klass, *klass.defined_classes ] }.select { |klass| klass._evals.any? }.uniq.sort_by { |klass| klass.name.to_s }

      # Where runs are recorded and replayed from: EVAL_RECORD, else tmp/ai_eval_runs.jsonl under the app.
      def record_path = @record_path || ENV["EVAL_RECORD"].presence || Rails.root.join("tmp/ai_eval_runs.jsonl")

      # One eval = one Minitest test. The block runs `runs` times; each run is scored on its own.
      def eval(name, runs: nil, pass_rate: nil, &block)
        count = runs ? checked_runs(runs) : _runs
        threshold = pass_rate ? checked_pass_rate(pass_rate) : _pass_rate
        test = "test_eval_#{name.parameterize(separator: '_')}"
        self._evals = _evals + [ { name: name, test: test, runs: count, pass_rate: threshold } ]
        define_method(test) do
          skip "plan: #{count} real calls (RUN=1 to make them, or REPLAY=1 to score a recording)" unless ActiveAI::Eval.runnable?
          next compare(name, count, ActiveAI::Eval.variants, &block) if ActiveAI::Eval.variants

          results = run_all(name, count, nil, &block)
          count = results.size
          no_answer = results.select { |result| result[:no_answer] }
          passed = results.count { |result| result[:passed] }
          answered = count - no_answer.size

          # A provider that did not answer says nothing about the prompt, so it is never read as a pass rate: the eval fails, loudly,
          # and says why.
          flunk "#{name}: PROVIDER ERROR, not a prompt result. #{no_answer.size} of #{count} runs got no answer (#{passed}/#{answered} of the answered runs passed).\n" +
                no_answer.map { |r| "  run #{r[:run]}: #{r[:why]}" }.join("\n") if no_answer.any?

          assert_operator passed.fdiv(count), :>=, threshold,
            "#{name}: #{passed}/#{count} runs passed (needs #{(threshold * 100).round}%)\n" +
            results.reject { |r| r[:passed] }.map { |r| "  run #{r[:run]}: #{r[:why]}" }.join("\n")
        end
      end

      private

      def checked_runs(count)
        return count if count.is_a?(Integer) && count >= 1
        raise ArgumentError, "runs must be a whole number, 1 or more (got #{count.inspect})"
      end

      def checked_pass_rate(rate)
        return rate if rate.is_a?(Numeric) && rate.between?(0, 1)
        raise ArgumentError, "pass_rate must be between 0 and 1, where 0.8 means 80% (got #{rate.inspect})"
      end
    end

    # Builds the agent with this run's provider and model, calls it, and returns the Response.
    # In a comparison the variant decides the agent version, provider and model.
    #
    # Each ask is kept for the record: the request's fingerprint, the Response and what the provider sent back (raw capture is on
    # for evals). With REPLAY=1 the answer comes from the recording instead and no model is called.
    def ask(**arguments)
      klass, provider, model = @variant ? [ self.class.agent_for(@variant.version), @variant.provider, @variant.model ] : [ self.class.agent, self.class.run_provider, self.class.run_model ]
      agent = klass.new(**arguments, provider: provider, model: model)
      request = ActiveAI::Eval::Recording.fingerprint(agent)
      response = ActiveAI::Eval.replay? ? replayed(request) : ActiveAI.capturing_raw { agent.generate }
      (@asks ||= []) << { request: request, response: response.as_json, raw: response.raw }
      @last_text = response.text.to_s
      ActiveAI::Eval.observed.add(response)
      ActiveAI::Eval.spent.add(response)
      response
    end

    # Short names for the cheap assertions. The first three are the gem's own Response assertions (ActiveAI::TestHelper).
    def assert_finished(response, msg = nil) = assert_ai_complete(response, msg)
    def assert_structured(response, msg = nil) = assert_ai_structured(response, msg)

    #   assert_within response, output_tokens: 400, seconds: 10
    def assert_within(response, **limits) = assert_ai_within(response, **limits)

    def assert_contains(response, text)
      assert response.text.to_s.downcase.include?(text.downcase), "Expected the answer to contain #{text.inspect}, but it was #{response.text.to_s[0, 200].inspect}"
    end

    def assert_excludes(response, text)
      refute response.text.to_s.downcase.include?(text.downcase), "Expected the answer not to contain #{text.inspect}, but it was #{response.text.to_s[0, 200].inspect}"
    end

    def assert_matches(response, pattern)
      assert response.text.to_s.match?(pattern), "Expected the answer to match #{pattern.inspect}, but it was #{response.text.to_s[0, 200].inspect}"
    end

    # The tool was called during the run. Reads the Response, so it works on what `ask` returned.
    def assert_tool_called(response, tool_name)
      called = Array(response.tool_calls).map { |call| call[:name].to_s }
      assert_includes called, tool_name.to_s, "Expected #{tool_name} to be called. Tools called: #{called.inspect}"
    end

    private

    # Comparison mode: every variant gets `count` runs of the eval, scored the same way. Nothing here fails on the pass rate:
    # the scorecard is the result.
    def compare(name, count, variants, &block)
      variants.each do |variant|
        @variant = variant
        results = run_all(name, count, variant, &block)
        no_answer = results.count { |r| r[:no_answer] }
        ActiveAI::Eval.scorecard.add(eval: eval_key(name), variant: variant, passed: results.count { |r| r[:passed] },
                                     runs: results.size, no_answer: no_answer)
      end
      pass
    ensure
      @variant = nil
    end

    def eval_key(name) = "#{self.class.name || 'anonymous'}: #{name}"

    # The runs of one eval (under one variant): made now and recorded, or, with REPLAY=1, the recorded runs scored again.
    def run_all(name, count, variant, &block)
      unless ActiveAI::Eval.replay?
        results = Array.new(count) { |index| score_one(index + 1, &block) }
        record(name, results, variant)
        measure(name, results, variant, variant ? variant.model : self.class.run_model)
        return results
      end

      recorded = ActiveAI::Eval::Recording.new(self.class.record_path).find(eval: eval_key(name), variant: variant&.label)
      skip "nothing recorded to replay for #{eval_key(name)}#{" under #{variant.label}" if variant} in #{self.class.record_path}" unless recorded
      results = recorded["results"].each_with_index.map { |entry, index| score_one(index + 1, replay: entry["asks"] || [], &block) }
      measure(name, results, variant, recorded["model"])
      results
    end

    # What this eval scored, kept for the pass-rate baseline. A run the provider never answered is not a score.
    def measure(name, results, variant, model)
      answered = results.reject { |result| result[:no_answer] }
      ActiveAI::Eval.measured.add(ActiveAI::Eval::Passrates::Measure.new(
        eval: eval_key(name), variant: variant&.label, model: model.to_s.presence || "(default)", passed: answered.count { |result| result[:passed] },
        answered: answered.size, no_answer: results.size - answered.size,
        requests: results.flat_map { |result| Array(result[:asks]).map { |ask| ask[:request] } }.compact.uniq.sort
      ))
    end

    # The next recorded answer, if the request is still the one that was recorded.
    def replayed(request)
      entry = @replay_asks&.shift
      raise ReplayMismatch, "the eval asked more times than the recording has answers for; record again with RUN=1" unless entry
      if request && entry["request"] && entry["request"] != request
        raise ReplayMismatch, "the request differs from the recorded one (the prompt, model or message changed since); record again with RUN=1"
      end

      ActiveAI::Response.from_h(entry["response"].merge("raw" => entry["raw"]))
    end

    # One run. A failed assertion, or an answer the agent could not use (cut off, not valid structure), is a failed run. A provider
    # that gave no answer at all (a bad key, an outage, a timeout) is a run with `no_answer: true`: it is not a prompt failure, so
    # it is kept apart from the pass rate. Neither crashes the whole eval.
    def score_one(run, replay: nil, &block)
      @last_text = nil
      @asks = []
      @replay_asks = replay&.dup
      instance_exec(&block)
      { run: run, passed: true, why: nil, text: @last_text.to_s[0, 600], asks: @asks }
    rescue ActiveAI::ProviderError, Timeout::Error => failure
      { run: run, passed: false, no_answer: true, why: "#{failure.class.name}: #{failure.message}".gsub(/\s+/, " ")[0, 300], text: @last_text.to_s[0, 600], asks: @asks }
    rescue Minitest::Assertion, ActiveAI::Error => failure
      { run: run, passed: false, why: failure.message.gsub(/\s+/, " ")[0, 300], text: @last_text.to_s[0, 6000], asks: @asks }
    end

    def record(name, results, variant = nil)
      path = self.class.record_path
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, "a") do |file|
        file.puts JSON.generate(at: Time.now.utc.iso8601, eval: eval_key(name),
                                model: variant ? variant.model : self.class.run_model, variant: variant&.label, results: results)
      end
    end
  end
end

require "active_ai/eval/comparison"
require "active_ai/eval/recording"
require "active_ai/eval/fields"
require "active_ai/eval/cost"
require "active_ai/eval/passrates"
require "active_ai/eval/plan"
