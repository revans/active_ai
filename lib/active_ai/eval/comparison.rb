module ActiveAI
  # Comparison mode: the same evals run once per variant, and the answer is a scorecard, not a pass or fail. A variant is a
  # provider, a model (nil: the agent's own default) and optionally an agent version declared with `agent_versions`.
  class Eval::Variant < Data.define(:provider, :model, :version)
    def label = [ "#{provider}/#{model || 'default'}", version ].compact.join(" ")

    # PROVIDERS="anthropic:claude-haiku-5-5,openai" and VERSIONS="v1,v2" make every combination. Neither given: nil, which is
    # not a comparison. Only VERSIONS given: the versions are compared on the usual provider and model.
    def self.parse(providers: nil, versions: nil)
      provider_list = providers.to_s.split(",").map(&:strip).reject(&:empty?).map do |entry|
        name, model = entry.split(":", 2)
        [ name.to_sym, model.presence ]
      end
      version_list = versions.to_s.split(",").map(&:strip).reject(&:empty?)
      return nil if provider_list.empty? && version_list.empty?

      provider_list = [ [ Eval.run_provider, Eval.run_model ] ] if provider_list.empty?
      version_list = [ nil ] if version_list.empty?
      provider_list.product(version_list).map { |(provider, model), version| new(provider: provider, model: model, version: version) }
    end
  end

  # What a comparison found: for each eval and variant, how many runs passed. Printed as one table, evals down, variants across.
  class Eval::Scorecard
    Entry = Data.define(:eval, :variant, :passed, :runs, :no_answer)

    attr_reader :entries

    def initialize = @entries = []

    # `runs` is every run made; `no_answer` is how many of them the provider never answered (a provider error says nothing about
    # the prompt, so those runs are shown apart and left out of the percentage).
    def add(eval:, variant:, passed:, runs:, no_answer: 0) = (@entries << Entry.new(eval: eval, variant: variant, passed: passed, runs: runs, no_answer: no_answer))
    def empty? = entries.empty?

    def to_s
      variants = entries.map(&:variant).uniq
      rows = entries.group_by(&:eval)
      width = [ rows.keys.map(&:length).max.to_i, 4 ].max
      cell = lambda do |entry|
        next "-" unless entry
        answered = entry.runs - entry.no_answer
        score = answered.zero? ? "no answer" : "#{entry.passed}/#{answered} (#{(entry.passed * 100.0 / answered).round}%)"
        entry.no_answer.positive? && answered.positive? ? "#{score} +#{entry.no_answer} no answer" : score
      end
      widths = variants.map { |variant| [ variant.label.length, *rows.values.map { |group| cell.(group.find { |e| e.variant == variant }).length } ].max }

      lines = [ "Comparison: runs that passed, per variant", "" ]
      lines << "#{' ' * width}  #{variants.each_with_index.map { |variant, i| variant.label.ljust(widths[i]) }.join('  ')}".rstrip
      rows.each do |name, group|
        lines << "#{name.ljust(width)}  #{variants.each_with_index.map { |variant, i| cell.(group.find { |e| e.variant == variant }).ljust(widths[i]) }.join('  ')}".rstrip
      end
      lines.join("\n")
    end
  end
end
