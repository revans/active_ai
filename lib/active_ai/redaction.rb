module ActiveAI
  # Keeps prompt, answer and error text out of the events ActiveAI fires, when content redaction is on (ActiveAI.redact_content,
  # ActiveAI.redacting_content, or redact: true on a call).
  #
  # It is an allowlist. An event payload keeps the ids, names, counts, model, usage, finish reason and status it carries
  # and nothing else: a key this file does not know is dropped, so a content key added to an event later cannot leak
  # through here by accident. Content keys that are worth a number come through as one (messages_count, text_length).
  # The exception ActiveSupport adds to a payload when an instrumented block raises is cut to its class name, because the
  # message of a provider error can quote the prompt back.
  #
  # The log subscriber never wrote content. Neither does anything else in the gem when this is on: see docs/redaction.md.
  module Redaction
    KEEP = %i[
      run_id span_id parent_span_id caller_type caller_name request_id job_id
      agent_class orchestrator_class workflow_class source_class command_name provider model turn messages_before
      final interrupted usage finish_reason provider_request_id turns completed per_turn
      tool_name tool_class step_name count steps dispatched_to context max_tokens effort request_digest
      redacted content_length skill_name outcome returned total truncated root_class root_id association scopes
    ].freeze

    # Content keys that come through as a count or a length.
    COUNTED = {
      messages: :messages_count, text: :text_length, response: :response_length, system: :system_length,
      system_prompt: :system_length, result: :result_length, input: :input_length
    }.freeze

    # A payload that filters what is written to it, so keys added after the event started (the answer, the usage, the
    # exception) are held to the same rule as the ones it began with.
    class Payload < Hash
      def initialize(source = {})
        super()
        source.each { |key, value| self[key] = value }
      end

      def []=(key, value)
        Redaction.filter(key, value).each { |kept_key, kept_value| super(kept_key, kept_value) }
      end
      alias_method :store, :[]=

      def merge!(other)
        other.each { |key, value| self[key] = value }
        self
      end
      alias_method :update, :merge!
    end

    # The (key, value) pairs this key may leave as: its own, a count, a list of names, or none.
    def self.filter(key, value)
      key = key.to_sym if key.respond_to?(:to_sym)
      case key
      when *KEEP then [ [ key, value ] ]
      when :tool_calls then [ [ key, Array(value).map { |call| call.is_a?(Hash) ? call.slice(:id, :name) : nil }.compact ] ]
      when :tools then [ [ :tool_names, Array(value).map { |tool| tool.is_a?(Hash) ? tool[:name] : nil }.compact ] ]
      when :skills then [ [ :skill_names, Array(value).map { |skill| skill.is_a?(Hash) ? skill[:name] : nil }.compact ] ]
      when :error then [ [ :error, value.to_s.split(": ", 2).first ] ]
      when :exception then [ [ :exception, Array(value).first(1) ] ]
      when *COUNTED.keys
        counted = COUNTED.fetch(key)
        [ [ counted, value.respond_to?(:size) ? value.size : value.to_s.length ] ]
      else []
      end
    end

    # The payload to fire for this event: itself when redaction is off, a filtering copy (marked redacted: true) when on.
    def self.apply(payload)
      return payload unless ActiveAI.redact_content?

      Payload.new(payload.merge(redacted: true)).tap { |filtered| filtered[:redacted] = true }
    end
  end
end
