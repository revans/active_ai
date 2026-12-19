require_relative "chat_completions"

module ActiveAI
  module Provider
    class XAI < ChatCompletions
      MODEL_DEFAULTS      = %w[grok-3 grok-3-mini].freeze
      OUTPUT_LIMIT_PARAMETER = :max_tokens

      def self.model_defaults
        MODEL_DEFAULTS
      end

      def self.fetch_models(api_key:)
        fetch_openai_compatible_models(
          uri:      URI("https://api.x.ai/v1/models"),
          api_key:  api_key
        )
      end

      # xAI may not accept stream_options: { include_usage: true } — it is an
      # OpenAI-compatible extension that not all providers support. xAI reports
      # usage per-chunk without needing the flag, so we omit it to stay safe.
      def stream(canonical, &block)
        begin_call(canonical)
        @last_tool_calls        = []
        @last_assistant_content = []
        accumulator = {}
        @tool_progress = canonical[:tool_progress]
        @last_raw = ActiveAI.capture_raw? ? [] : nil

        params = build_params(canonical).merge(
          stream: proc { |chunk, _| check_deadline!; @last_raw&.push(chunk); handle_chunk(chunk, accumulator, &block) }
          # stream_options intentionally omitted — xAI includes usage per-chunk
        )

        with_deadline { client.chat(parameters: params) }
        @last_usage = normalize_usage(accumulator)
        finalize_tool_calls(accumulator)
      rescue ::OpenAI::Error, Faraday::Error => provider_error
        raise_provider_error(provider_error, usage: partial_usage(accumulator))
      end

      private

      def build_params(canonical)
        super(canonical)
      end

      def client_options
        options = { uri_base: call_options&.base_url || "https://api.x.ai/v1" }
        options[:request_timeout] = request_timeout if request_timeout
        options[:extra_headers]   = call_headers if call_headers.any?
        options
      end

      def client
        @client ||= begin
          api_key = api_key_for_call(:xai)
          if api_key.blank?
            raise ActiveAI::ConfigurationError,
              "No API key configured for :xai — set XAI_API_KEY in ENV, " \
              "add it to Rails credentials under active_ai.xai_api_key, or " \
              "register an api_key_resolver in config/initializers/active_ai.rb"
          end
          ::OpenAI::Client.new(access_token: api_key, **client_options)
        end
      end
    end
  end
end
