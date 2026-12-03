module ActiveAI
  # What `rake ai:eval` would do, worked out without calling anything: which evals, how many real calls at least, which
  # provider and model, and whether a key is there. `only` keeps the evals whose "Class#test_name" contains the text.
  class Eval::Plan
    Item = Data.define(:klass, :name, :test, :runs, :pass_rate) do
      def key = "#{klass.name}##{test}"
    end

    attr_reader :items, :only

    def initialize(classes, only: nil)
      @only = only.to_s.strip.gsub(/\s+/, "_").presence
      @items = classes.flat_map { |klass| klass._evals.map { |entry| Item.new(klass: klass, **entry) } }
      @items.select! { |item| item.key.match?(Regexp.new(Regexp.escape(@only), Regexp::IGNORECASE)) } if @only
    end

    def empty? = items.empty?

    # Each run is at least one call: an agent that loops over tools makes more.
    def calls = items.sum(&:runs)

    def provider = Eval.run_provider
    def model = Eval.run_model
    def key_found? = ActiveAI.config.api_key_for(provider).present?

    # The pattern to hand to Minitest's --name so the run covers exactly these evals. Minitest ignores a trailing /i, so the
    # case-insensitivity is written into the pattern.
    def name_filter = only && "/(?i:#{Regexp.escape(only)})/"

    def to_s
      lines = [ "AI evals (#{Eval.live? ? 'running' : 'plan only, nothing sent'})",
                "  provider: #{provider} (#{model}, key #{key_found? ? 'found' : 'MISSING'})" ]
      items.group_by(&:klass).each do |klass, group|
        lines << "  #{klass.name || 'anonymous'}"
        group.each { |item| lines << "    #{item.name}: #{item.runs} runs, passes at #{(item.pass_rate * 100).round}%" }
      end
      lines << "  calls: at least #{calls} real model calls (more for agents that use tools)"
      lines.join("\n")
    end
  end
end
