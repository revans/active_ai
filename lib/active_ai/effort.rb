module ActiveAI
  # How hard a model should think, written once for every provider: :low, :medium or :high.
  #
  # Each provider turns it into its own parameter (OpenAI reasoning.effort, Anthropic output_config.effort) and a
  # provider or model with no such control ignores it. Anything a provider offers beyond these three (Anthropic's
  # xhigh and max, OpenAI's minimal) stays reachable through `provider_options`, which always wins over this.
  EFFORT_LEVELS = %w[low medium high].freeze

  # The one definition of a valid effort, used by the agent DSL. Returns the level as a String, or nil for nil
  # ("no opinion": each provider keeps its own default).
  def self.effort_level(value)
    return nil if value.nil?

    level = value.to_s.strip.downcase
    return level if EFFORT_LEVELS.include?(level)

    raise ArgumentError, "effort must be one of #{EFFORT_LEVELS.map(&:inspect).join(', ')} (or nil), got #{value.inspect}"
  end
end
