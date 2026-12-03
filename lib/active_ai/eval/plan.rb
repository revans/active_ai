module ActiveAI
  # What `rake ai:eval` would do, worked out without calling anything: which evals, how many real calls at least, which
  # provider and model, and whether a key is there. `only` keeps the evals whose "Class#test_name" contains the text.
  class Eval::Plan
    Item = Data.define(:klass, :name, :test, :runs, :pass_rate) do
      def key = "#{klass.name}##{test}"
    end

    attr_reader :items, :only, :variants

    def initialize(classes, only: nil, variants: nil)
      @variants = variants
      @only = only.to_s.strip.gsub(/\s+/, "_").presence
      @items = classes.flat_map { |klass| klass._evals.map { |entry| Item.new(klass: klass, **entry) } }
      @items.select! { |item| item.key.match?(Regexp.new(Regexp.escape(@only), Regexp::IGNORECASE)) } if @only
    end

    def empty? = items.empty?

    # Each run is at least one call: an agent that loops over tools makes more.
    def calls = Eval.replay? ? 0 : items.sum(&:runs) * (variants&.size || 1)

    def provider = Eval.run_provider
    def model = Eval.run_model
    def key_found? = missing_keys.empty?

    # The providers this run would call that have no key (every variant's provider in a comparison).
    def missing_keys = Eval.replay? ? [] : (variants ? variants.map(&:provider).uniq : [ provider ]).reject { |name| ActiveAI.config.api_key_for(name).present? }

    # One message per eval class that lacks an agent version a comparison asks for. A comparison must not run half-compared.
    def missing_versions
      wanted = variants.to_a.filter_map(&:version).uniq
      items.map(&:klass).uniq.flat_map do |klass|
        (wanted - klass._versions.keys).map { |version| "#{klass.name} has no agent version #{version.inspect} (declared: #{klass._versions.keys.inspect})" }
      end
    end

    # The pattern to hand to Minitest's --name so the run covers exactly these evals. Minitest ignores a trailing /i, so the
    # case-insensitivity is written into the pattern.
    def name_filter = only && "/(?i:#{Regexp.escape(only)})/"

    # An estimate from the last recording of each eval and the prices the app set, or the reason there is none.
    def cost_line
      prices = Eval.prices
      return "  cost: no prices set, so no estimate (docs/evals.md#cost)" if prices.empty?

      estimate = Eval::Cost::Estimate.new(items, variants, Eval::Recording.new(Eval.record_path), prices)
      return "  cost: no estimate yet (needs a recorded run of these evals, and a price for its model)" unless estimate.any?

      line = "  cost: about #{Eval::Cost.money(estimate.dollars)} for input and output tokens, from each eval's last recorded run"
      line += "; not counted (no recording or price): #{estimate.left_out.join(', ')}" if estimate.left_out.any?
      line
    end

    def to_s
      lines = [ "AI evals (#{Eval.replay? ? 'replaying recorded answers: no model calls' : (Eval.live? ? 'running' : 'plan only, nothing sent')})" ]
      if variants
        lines << "  comparing #{variants.size} #{variants.size == 1 ? "variant" : "variants"}:"
        variants.each { |variant| lines << "    #{variant.label} (key #{ActiveAI.config.api_key_for(variant.provider).present? ? 'found' : 'MISSING'})" }
      else
        lines << "  provider: #{provider} (#{model || "the agent's default model"}, key #{key_found? ? 'found' : 'MISSING'})"
      end
      items.group_by(&:klass).each do |klass, group|
        lines << "  #{klass.name || 'anonymous'}"
        group.each { |item| lines << "    #{item.name}: #{item.runs} runs, passes at #{(item.pass_rate * 100).round}%" }
      end
      lines << (Eval.replay? ? "  calls: 0 (scoring the newest recording of each eval from #{Eval.record_path})" :
                "  calls: at least #{calls} real model calls#{" (#{items.sum(&:runs)} per variant)" if variants} (more for agents that use tools)")
      lines << cost_line unless Eval.replay?
      lines.join("\n")
    end
  end
end
