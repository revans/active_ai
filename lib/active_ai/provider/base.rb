require "digest"
require "net/http"
require "json"
require "timeout"
require_relative "failure"

module ActiveAI
  module Provider
    # Abstract provider base class. Subclasses wrap provider-specific gems.
    # Same pattern as ActiveRecord adapters wrapping database driver gems.
    class Base
      # Hardcoded fallback model list — used when the API is unreachable.
      def self.model_defaults
        []
      end

      # Account-specific catalog. Explicit keys never fall back to shared credentials.
      # Set fallback: false to distinguish discovery failure (nil) from a live list.
      def self.models(api_key: ActiveAI.config.api_key_for(provider_name), refresh: false, fallback: true)
        return fallback ? model_defaults : nil if api_key.to_s.empty?

        catalog = if defined?(Rails) && Rails.respond_to?(:cache) && Rails.cache
          cache_key = "active_ai/models/v2/#{provider_name}/#{Digest::SHA256.hexdigest(api_key)}"
          Rails.cache.fetch(cache_key, expires_in: 24.hours, force: refresh, skip_nil: true) do
            fetch_models(api_key: api_key)
          end
        else
          fetch_models(api_key: api_key)
        end
        catalog || (fallback ? model_defaults : nil)
      end

      # Reject malformed responses instead of offering a partial or invalid catalog.
      def self.model_ids(data)
        return nil unless data.is_a?(Array)
        ids = data.map { |item| item.is_a?(Hash) ? item["id"] : nil }
        return nil unless ids.all? { |id| id.is_a?(String) && id.length.between?(1, 256) && id.match?(/\A[a-zA-Z0-9][a-zA-Z0-9._:\/-]*\z/) }
        ids.uniq.sort
      end
      private_class_method :model_ids

      # Subclasses override to hit the provider's /models endpoint.
      # Returns an array of model ID strings, or nil on failure.
      def self.fetch_models(api_key:)
        nil
      end

      # Lists model ids from an OpenAI-style /models endpoint (OpenAI, xAI). nil on any failure.
      def self.fetch_openai_compatible_models(uri:, api_key:)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl      = true
        http.open_timeout = 5
        http.read_timeout = 10

        request = Net::HTTP::Get.new(uri)
        request["Authorization"] = "Bearer #{api_key}"

        response = http.request(request)
        return nil unless response.is_a?(Net::HTTPSuccess)

        model_ids(JSON.parse(response.body).fetch("data"))
      rescue StandardError
        # Never log provider bodies or exception messages containing credentials.
        nil
      end

      def self.provider_name
        name.demodulize.downcase
      end

      # How a provider's own stop words map onto Response::FINISH_REASONS. Subclasses override.
      FINISH_REASONS = {}.freeze

      # Facts about the last call, set by the provider: the model that actually served it, why it stopped
      # (exactly as the provider said), and any refusal text. nil until a call has been made.
      attr_reader :last_model, :last_raw_finish_reason, :last_refusal

      # What the provider sent back for the last call, exactly as it arrived (JSON-compatible: a Hash, or for a stream the Array of
      # chunks), or nil when raw capture is off (see ActiveAI.capture_raw). Only what that call returned: never the request, never
      # earlier turns. A custom provider need not define it.
      attr_reader :last_raw

      # Yields only when raw capture is on, so nothing is copied when nobody asked for it.
      def captured_raw = (yield if ActiveAI.capture_raw?)

      # Why the last call stopped, in the unified vocabulary. A refusal always wins.
      def last_finish_reason
        return :refused if last_refusal.present?
        return nil if last_raw_finish_reason.blank?
        self.class::FINISH_REASONS.fetch(last_raw_finish_reason.to_s, :other)
      end

      def call(params)
        raise NotImplementedError, "#{self.class}#call is not implemented"
      end

      def stream(params, &block)
        raise NotImplementedError, "#{self.class}#stream is not implemented"
      end

      # Returns tool calls from the last stream response as:
      #   [{ id:, name:, input: }]
      # Empty array when no tools were invoked.
      def last_tool_calls
        []
      end

      # Returns the raw content array of the last assistant turn —
      # used to reconstruct the conversation history in the agentic loop.
      def last_assistant_content
        []
      end

      # Formats the assistant message for the agentic loop history after a tool
      # call turn. Think of it as writing the "model's previous turn" into the
      # conversation before you hand it back to the model with the tool result.
      #
      # Default: Anthropic format — assistant turn uses a content array.
      # Override in providers that expect a different wire shape (e.g. OpenAI).
      def format_assistant_turn(assistant_content, _tool_calls)
        { role: "assistant", content: assistant_content }
      end

      # Returns the messages to append for tool results in the agentic loop
      # history. Think of it as the receipt you hand back: "here is what the
      # tool returned, now continue."
      #
      # Default: Anthropic format — all results bundled in one role:user message.
      # Override in providers that expect individual messages (e.g. OpenAI role:tool).
      def format_tool_result_messages(tool_results)
        [{ role: "user", content: tool_results }]
      end

      # Whether the provider honors a caller-supplied idempotency key on the endpoint ActiveAI uses, as the provider's own
      # documentation says (checked 2026-12-19: none of Anthropic, OpenAI or xAI documents one for these endpoints).
      # A provider that does sets IDEMPOTENCY_HEADER to the header name and the key is sent in it.
      IDEMPOTENCY_HEADER = nil

      # The settings for the call in progress (an ActiveAI::CallOptions) or nil. Providers read it from the request.
      attr_reader :call_options

      # :sent when the caller's idempotency key went out in a header the provider honors, :unsupported when one was given
      # and the provider has no such feature (it was not sent), nil when none was given.
      def last_idempotency = @idempotency

      # Requests this provider sent for the last call beyond the one the caller asked for (OpenAI's re-send to read a cut-off
      # error body). The SDK's own retries are not counted here: max_retries: 0 is how a caller rules them out.
      def last_extra_requests = @extra_requests.to_i

      # Starts a call: takes the per-call settings from the canonical request, forgets any earlier client, and checks
      # that the settings can be honored. Every provider's call and stream begin with this.
      def begin_call(canonical)
        @call_options = canonical[:call]
        @deadline_at  = canonical[:deadline_at]
        @extra_requests = 0
        @known_keys   = Array(@call_options&.api_keys&.values) # Secrets, so inspecting a provider never shows a key
        @idempotency  = idempotency_state
        @client       = nil if @call_options # this call's key, timeout and retries define its client; a call with none keeps what it had
        check_deadline!(before_send: true)
      end

      PROVIDER_LABELS = { "openai" => "OpenAI", "xai" => "xAI", "anthropic" => "Anthropic" }.freeze
      MAX_PROVIDER_MESSAGE = 600
      # Provider errors sometimes echo a (masked) key: "Incorrect API key provided: sk-proj-****abcd".
      KEY_SHAPED = /\b(?:sk|xai|pk|rk)-[A-Za-z0-9_\-*.]{4,}|Bearer\s+\S+/i

      private

      # Merges the agent's provider_options into the request. A nil value removes a parameter instead, and a
      # Hash merges into one the gem already built (so output_config: { effort: "low" } keeps the schema format).
      def apply_options(params, options)
        Hash(options).each do |key, value|
          key = key.to_sym
          if value.nil?
            params.delete(key)
          elsif value.is_a?(Hash) && params[key].is_a?(Hash)
            params[key] = params[key].deep_merge(value)
          else
            params[key] = value
          end
        end
        params
      end

      # The API key for this call: the one given for it, else (unless the call forbids it) the app-wide one.
      def api_key_for_call(provider)
        secret = call_options&.key_for(provider)
        return secret.reveal if secret

        if call_options&.strict_keys
          raise ActiveAI::ConfigurationError,
            "No API key was given for :#{provider} on this call, and the call does not allow falling back to the app-wide key " \
            "(strict_keys). Pass api_key: or ActiveAI.with_api_key(#{provider}: key)."
        end
        key = ActiveAI.config.api_key_for(provider)
        (@known_keys ||= []) << ActiveAI::Secret.new(key) if key.present?
        key
      end

      # Seconds left before the whole call's deadline, or nil when it has none.
      def remaining_budget
        @deadline_at && (@deadline_at - Process.clock_gettime(Process::CLOCK_MONOTONIC))
      end

      # How long one request may take: the call's timeout, cut short by what is left of the deadline.
      def request_timeout
        [ call_options&.timeout, remaining_budget ].compact.min
      end

      # Raised inside a request that ran past the deadline, from the timer below. An Exception, not a StandardError, so no
      # HTTP library's rescue can swallow it on the way out; with_deadline turns it into ActiveAI::DeadlineExceeded.
      class DeadlineHit < Exception; end # rubocop:disable Lint/InheritException

      # Runs a request under the call's overall deadline. A socket timeout alone is not enough: it restarts every time a byte
      # arrives, so a stream that trickles keep-alive lines would never end. Without a deadline it just yields.
      def with_deadline
        left = remaining_budget
        return yield unless left

        Timeout.timeout(left, DeadlineHit) { yield }
      rescue DeadlineHit
        raise ActiveAI::DeadlineExceeded.new(deadline: call_options&.deadline, phase: :sent_no_response, idempotency: @idempotency)
      end

      # Raises ActiveAI::DeadlineExceeded when the deadline has passed. Before a send the request has not left (phase
      # :not_sent); from inside a stream it has.
      def check_deadline!(before_send: false)
        left = remaining_budget
        return if left.nil? || left > 0

        raise ActiveAI::DeadlineExceeded.new(deadline: call_options&.deadline, phase: before_send ? :not_sent : :sent_no_response)
      end

      def idempotency_state
        key = call_options&.idempotency_key
        return nil unless key

        self.class::IDEMPOTENCY_HEADER ? :sent : :unsupported
      end

      # The headers a call adds on top of the SDK's own: the idempotency key, for a provider that honors one.
      def call_headers
        key = call_options&.idempotency_key
        header = self.class::IDEMPOTENCY_HEADER
        key && header ? { header => key } : {}
      end

      # The sampling settings for this call (temperature, top_p, seed), validated against what the provider takes.
      # Returns the Hash to put on the wire, with provider-specific names.
      def sampling_for(canonical, accepts:, rejects_for_model: nil)
        asked = (canonical[:sampling] || call_options&.sampling || {}).transform_keys(&:to_sym).compact
        return {} if asked.empty?

        unsupported = asked.keys - accepts
        if unsupported.any?
          raise ActiveAI::ConfigurationError, "#{provider_label} does not take #{unsupported.join(', ')} (see docs/providers.md, Sampling); not sent."
        end
        if rejects_for_model && canonical[:model].to_s.match?(rejects_for_model)
          raise ActiveAI::ConfigurationError, "#{provider_label} rejects #{asked.keys.join(', ')} on #{canonical[:model]} (see docs/providers.md, Sampling); not sent."
        end
        asked
      end

      # Raises the ProviderError for what an SDK raised. When the original exception is withheld (redaction on, or a key
      # given for the call: its message carries the provider's body) it is not attached either, including the one Ruby would
      # attach on its own.
      def raise_provider_error(error, usage: nil)
        provider_error = provider_error_from(error, usage: usage)
        raise provider_error, cause: (provider_error.cause_withheld? ? nil : error)
      end

      def provider_label
        PROVIDER_LABELS.fetch(self.class.provider_name) { self.class.name.demodulize }
      end

      # Turns whatever an SDK raised into an ActiveAI::ProviderError that still says what the provider said.
      #
      # An HTTP error keeps its status and the provider's own explanation. A failure with no HTTP response
      # (timeout, refused connection) is labelled a network error. Only the status and the error body are
      # read: never request headers or the request body, so neither the API key nor the prompt can leak here.
      def provider_error_from(error, usage: nil)
        status, body = http_details(error)
        headers  = Failure.headers_of(error)
        facts    = Failure.facts(error, status: status, headers: headers)
        redacted = ActiveAI.redact_content?
        # With a key given for this call, the original exception is not kept either: a provider can echo the key back in its body.
        withheld = redacted || call_options&.api_keys&.any?
        shared   = facts.merge(cause: (withheld ? nil : error), usage: usage, idempotency: @idempotency, redacted: redacted,
                               cause_withheld: withheld, source: error.class.name)

        if status.nil?
          text = redacted ? "no response (#{facts[:timeout] ? 'timed out' : 'connection failed'}, #{facts[:phase]})" : nil
          message = if redacted then "#{provider_label}: #{text}"
          elsif defined?(Faraday::Error) && error.is_a?(Faraday::Error) then "Network error: #{clean_message(error.message)}"
          else "#{provider_label}: #{clean_message(error.message)}"
          end
          return ActiveAI::ProviderError.new(message, **shared)
        end

        details = error_details(body)
        # The provider's own words first; failing that, whatever the SDK said. Never nothing. With redaction on, neither:
        # a provider can quote the offending input back in a 400.
        text = redacted ? nil : (details[:message] || clean_message(error.message))
        message = "#{provider_label}: HTTP #{status}#{error_labels(details)}#{": #{text}" if text}"
        ActiveAI::ProviderError.new(message, status: status.to_i, provider_message: text,
          type: details[:type], code: details[:code], param: details[:param], **shared)
      end

      def network_failure(error)
        ActiveAI::ProviderError.new("Network error: #{clean_message(error.message)}", cause: error, phase: :sent_no_response)
      end

      # Faraday errors carry response[:status]/[:body]; the Anthropic SDK's carry #status and #body.
      def http_details(error)
        if error.respond_to?(:response) && error.response.is_a?(Hash)
          [ error.response[:status], error.response[:body] ]
        elsif error.respond_to?(:status) && error.respond_to?(:body)
          [ error.status, error.body ]
        end
      end

      # OpenAI/xAI: {"error": {"message", "type", "code", "param"}}. Anthropic: {"type": "error", "error": {"type", "message"}}.
      # Some gateways send {"error": "text"}. Anything else is reported as having no details, never dumped raw.
      def error_details(body)
        if body.is_a?(String) && body.lstrip.start_with?("{")
          body = begin
            JSON.parse(body)
          rescue JSON::ParserError
            return salvage_details(body)
          end
        end
        return {} unless body.is_a?(Hash)

        node = body.with_indifferent_access
        error = node[:error]
        fields = error.is_a?(Hash) ? error : node
        message = error.is_a?(String) ? error : fields[:message]
        { message: message.presence && clean_message(message), type: fields[:type].presence, code: fields[:code].presence, param: fields[:param].presence }
      end

      # While streaming, the SDK hands the error body over in pieces and the exception keeps only the first
      # part, so the JSON arrives cut off mid-object (e.g. ends after `"message": "...",`). Strict parsing
      # fails, but any field that arrived whole is still readable.
      def salvage_details(text)
        fields = %i[message type code param].to_h { |key| [ key, quoted_field(text, key) ] }.compact
        fields[:message] = clean_message(fields[:message]) if fields[:message]
        fields
      end

      def quoted_field(text, key)
        raw = text[/"#{key}"\s*:\s*"((?:[^"\\]|\\.)*)"/, 1] or return nil
        JSON.parse(%("#{raw}")).presence
      rescue JSON::ParserError
        raw.presence
      end

      def error_labels(details)
        kind = [ details[:type], details[:code] ].compact.map(&:to_s).uniq.join("/")
        "#{" (#{kind})" if kind.present?}#{" [param: #{details[:param]}]" if details[:param]}"
      end

      def clean_message(text)
        text = Array(@known_keys).map(&:reveal).reduce(text.to_s) { |memo, key| key.length >= 8 ? memo.gsub(key, "[redacted]") : memo }
        text.to_s.gsub(KEY_SHAPED, "[redacted]").gsub(/[[:cntrl:]]+/, " ").squish.truncate(MAX_PROVIDER_MESSAGE)
      end
    end
  end
end
