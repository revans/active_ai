module ActiveAI
  # A credential held so it cannot be printed by accident. inspect, to_s, to_json and as_json all say [FILTERED];
  # only #reveal gives the value, and only the provider clients call it. A key for one call travels inside this.
  class Secret
    FILTERED = "[FILTERED]".freeze

    def initialize(value)
      @value = value.to_s.freeze
    end

    def reveal = @value
    def blank? = @value.strip.empty?
    def present? = !blank?
    def to_s = FILTERED
    def inspect = "#<ActiveAI::Secret #{FILTERED}>"
    def as_json(*) = FILTERED
    def to_json(*) = FILTERED.to_json
    def ==(other) = other.is_a?(Secret) && other.reveal == @value
    alias_method :eql?, :==
    def hash = @value.hash

    # Dumping or marshalling a Secret would write the value out. Refuse.
    def marshal_dump = raise(TypeError, "ActiveAI::Secret cannot be dumped")
    def encode_with(_coder) = raise(TypeError, "ActiveAI::Secret cannot be serialized")
  end
end
