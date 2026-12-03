require "yaml"

module ActiveAI
  # What an eval run used, in tokens, and what that would cost at prices YOUR app supplies. The gem ships no price list: prices
  # change, and a stale one is worse than none.
  #
  #   ActiveAI::Eval.prices = { "claude-haiku-5-5" => { input: 1.0, output: 5.0 } }   # dollars per million tokens
  #
  # or test/ai/prices.yml (EVAL_PRICES=path moves it):  claude-haiku-5-5: { input: 1.0, output: 5.0 }
  #
  # Only input and output are priced. Providers count cached tokens differently (some include them in the input count, some do
  # not), so cache tokens are shown on their own, unpriced, rather than guessed at.
  module Eval::Cost
    Price = Data.define(:input, :output)

    # { "model" => Price }, from a Hash or the YAML file. Raises on a price that is missing or not a number, naming the model.
    def self.parse(source)
      (source || {}).to_h.to_h do |model, price|
        price = price.to_h.transform_keys(&:to_s)
        %w[input output].each do |key|
          next if price[key].is_a?(Numeric) && price[key] >= 0
          raise ArgumentError, "price for #{model.inspect}: #{key} must be a number of dollars per million tokens (got #{price[key].inspect})"
        end
        [ model.to_s, Price.new(input: price["input"], output: price["output"]) ]
      end
    end

    # The price for a model: the exact name, else the longest listed name it starts with (a dated model id).
    def self.price_for(prices, model)
      return if model.blank?

      prices[model.to_s] || prices.select { |name, _| model.to_s.start_with?(name) }.max_by { |name, _| name.size }&.last
    end

    def self.dollars(price, input:, output:) = (input * price.input + output * price.output) / 1_000_000.0

    def self.money(amount) = amount < 0.01 ? format("$%.4f", amount) : format("$%.2f", amount)

    # Tokens the calls in a run reported, per provider and model.
    class Spent
      Tally = Struct.new(:calls, :input, :output, :cache, keyword_init: true)

      def initialize = @tallies = Hash.new { |hash, key| hash[key] = Tally.new(calls: 0, input: 0, output: 0, cache: 0) }

      def add(response)
        usage = response.usage
        return unless usage

        tally = @tallies[[ response.provider.to_s, (response.model || response.requested_model).to_s ]]
        tally.calls += response.turns.to_i.nonzero? || 1
        tally.input += usage[:input_tokens].to_i
        tally.output += usage[:output_tokens].to_i
        tally.cache += usage[:cache_read_tokens].to_i + usage[:cache_creation_tokens].to_i
      end

      def empty? = @tallies.empty?

      def to_s(prices: {}, replay: false)
        lines = [ replay ? "Tokens in the recorded answers (replayed: nothing was spent now)" : "Tokens used" ]
        total = 0.0
        priced_any = false
        @tallies.sort.each do |(provider, model), tally|
          price = Eval::Cost.price_for(prices, model)
          line = "  #{provider} #{model}: #{tally.calls} calls, #{tally.input} in, #{tally.output} out"
          line += ", #{tally.cache} cache (not priced)" if tally.cache.positive?
          if price
            cost = Eval::Cost.dollars(price, input: tally.input, output: tally.output)
            total += cost
            priced_any = true
            line += ", #{Eval::Cost.money(cost)}"
          else
            line += ", no price set"
          end
          lines << line
        end
        lines << "  total at your prices: #{Eval::Cost.money(total)}" if priced_any && @tallies.size > 1
        lines << "  Set prices to see dollars: docs/evals.md#cost" unless priced_any || prices.any?
        lines.join("\n")
      end
    end

    # What a plan would cost, from the tokens of the newest recording of each eval. An eval with no recording or no price is
    # left out and named, so a low number is never presented as the whole.
    class Estimate
      attr_reader :dollars, :covered, :left_out

      def initialize(items, variants, recording, prices)
        @dollars = 0.0
        @covered = 0
        @left_out = []
        items.each do |item|
          (variants || [ nil ]).each do |variant|
            key = "#{item.klass.name || 'anonymous'}: #{item.name}"
            cost = cost_of(item, recording.find(eval: key, variant: variant&.label), prices)
            cost ? (@dollars += cost; @covered += 1) : @left_out << "#{key}#{" under #{variant.label}" if variant}"
          end
        end
      end

      def any? = @covered.positive?

      private

      # The average of the recorded runs' tokens, times the runs this plan asks for.
      def cost_of(item, recorded, prices)
        return unless recorded && recorded["results"].present?

        per_run = recorded["results"].map do |result|
          Array(result["asks"]).map { |ask| ask["response"] }.sum(0.0) do |response|
            price = Eval::Cost.price_for(prices, response["model"] || response["requested_model"]) or break nil
            usage = response["usage"] || {}
            Eval::Cost.dollars(price, input: usage["input_tokens"].to_i, output: usage["output_tokens"].to_i)
          end
        end
        return if per_run.empty? || per_run.any?(&:nil?) || per_run.all?(&:zero?)

        per_run.sum / per_run.size * item.runs
      end
    end
  end
end
