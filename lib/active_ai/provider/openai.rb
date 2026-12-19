begin
  require "openai"
rescue LoadError
  raise LoadError, "Add `gem 'ruby-openai'` to your Gemfile to use the OpenAI provider"
end
require "net/http"
require "json"

module ActiveAI
  module Provider
    # OpenAI over /v1/responses, the only OpenAI endpoint ActiveAI speaks. OpenAI's newest models (GPT-6 Astra, the
    # 5.6 line) refuse function tools on /v1/chat/completions, so there is one wire, not a choice of two. Providers
    # that still speak chat completions (xAI) inherit from Provider::ChatCompletions instead.
    #
    # What differs from chat completions, and where ActiveAI hides it:
    #   * the system prompt is `instructions`, and `max_tokens` is `max_output_tokens` (reasoning tokens count);
    #   * history is a list of items: messages, `function_call`s the model made, and `function_call_output`s we send back;
    #   * `store: false`: OpenAI keeps no copy of the conversation. The items a turn returns (reasoning included, as
    #     encrypted content) are replayed by the agent loop on the next call of the same answer, so a tool call keeps
    #     its reasoning. Nothing is carried from one answer to the next except the text the app sends again;
    #   * the stream is a sequence of typed events, turned back into the strings and tool events agents already handle.
    #
    # Reasoning effort: `provider_options openai: { reasoning_effort: "high" }` (or `reasoning: { effort: "high" }`) on an
    # agent, or in `request_options` for one call. With neither, models that reason (the gpt-5 and gpt-6 lines, o-series)
    # get DEFAULT_REASONING_EFFORT ("low", changeable with `ActiveAI::Provider::OpenAI.default_reasoning_effort =`; nil
    # sends none). Models that do not reason are never sent one. `reasoning_effort: nil` sends no effort at all.
    # The agent-level `effort :low | :medium | :high` (canonical[:effort]) replaces that default for a reasoning model;
    # `provider_options` still wins over it.
    class OpenAI < Base
      MODEL_DEFAULTS = %w[gpt-5.5 gpt-5.4 gpt-5.4-mini gpt-5.4-nano].freeze

      # Models the /models list shows that /v1/responses cannot serve: audio, realtime and speech, images, embeddings,
      # moderation, the chat-only search model. They are left out of the catalog so nobody picks one.
      NOT_ON_RESPONSES = /audio|image|live|realtime|transcribe|moderation|embedding|tts|whisper|search|dall-e|sora/i
      # Models that take `reasoning.effort`. Any other model rejects the parameter, so the default is not sent to it.
      REASONING_MODELS = /\A(o\d|gpt-5|gpt-6)/

      FINISH_REASONS = { "completed" => :complete, "max_output_tokens" => :truncated, "content_filter" => :refused }.freeze

      # The key under which the agent loop carries the items a turn returned, as one message of its history. build_input
      # unfolds it into the items again, so the loop (which appends one message per turn) needs no change.
      ITEMS_KEY = :openai_items

      class_attribute :default_reasoning_effort, default: "low"

      def self.model_defaults
        MODEL_DEFAULTS
      end

      def self.fetch_models(api_key:)
        ids = fetch_openai_compatible_models(uri: URI("https://api.openai.com/v1/models"), api_key: api_key)
        ids&.grep_v(NOT_ON_RESPONSES)
      end

      attr_reader :last_usage

      def last_tool_calls;        @last_tool_calls        || []; end
      def last_assistant_content; @last_assistant_content || []; end
      # Everything the model said in its last call, in order. A turn that also asks for a tool has text too.
      def last_text;              @last_text.to_s; end

      # A turn that stopped to run tools finished with :tool_use; otherwise OpenAI's own status and reason decide.
      def last_finish_reason
        return :tool_use if last_tool_calls.any? && last_refusal.blank? && last_raw_finish_reason.to_s == "completed"

        super
      end

      def call(canonical)
        begin_call(canonical)
        reset_last_call
        response  = with_deadline { client.responses.create(parameters: build_params(canonical)) }
        @last_raw = captured_raw { response }
        settle(response, Array(response["output"]))
        raise_failed(response)
        @last_text
      rescue ::OpenAI::Error, Faraday::Error => provider_error
        raise_provider_error(provider_error)
      end

      def stream(canonical, &block)
        begin_call(canonical)
        reset_last_call
        @tool_progress = canonical[:tool_progress]
        @last_raw      = ActiveAI.capture_raw? ? [] : nil # filled as events arrive, so a stream that breaks keeps what came before
        state          = { calls: {}, items: {}, response: nil, text: +"", refusal: +"" }
        params         = build_params(canonical)

        begin
          with_deadline { client.responses.create(parameters: params.merge(stream: proc { |event, _| check_deadline!; @last_raw&.push(event); handle_event(event, state, &block) })) }
        rescue ::OpenAI::Error, Faraday::Error => provider_error
          failure = explain_rejection(provider_error_from(provider_error), provider_error, params)
          raise failure, cause: (failure.cause_withheld? ? nil : provider_error)
        end

        response = state[:response] or raise ActiveAI::ProviderError.new(
          "OpenAI: the response stream ended before the answer was finished", phase: :sent_no_response, idempotency: @idempotency
        )
        settle(response, state[:items].sort.map(&:last).presence || Array(response["output"]), text: state[:text], refusal: state[:refusal])
        raise_failed(response)
        @last_text
      end

      # The items this turn returned (reasoning, the text, the tool calls), as the one history message that carries
      # them into the next request of the same answer.
      def format_assistant_turn(assistant_content, _tool_calls)
        { ITEMS_KEY => Array(assistant_content) }
      end

      def format_tool_result_messages(tool_results)
        tool_results.map { |tr| { type: "function_call_output", call_id: tr[:tool_use_id], output: tr[:content].to_s } }
      end

      private

      def reset_last_call
        @last_tool_calls        = []
        @last_assistant_content = []
        @last_text              = ""
        @last_model = @last_raw_finish_reason = @last_refusal = @last_raw = nil
      end

      def build_params(canonical)
        # System prompt + skills + source files go in as one block of instructions: OpenAI has no separate cache-marked blocks.
        parts = [ canonical[:system].to_s.presence ]
        Array(canonical[:skills]).each { |skill| parts << skill[:content] }
        if canonical[:source_files].any?
          parts << canonical[:source_files].map { |source_file| "=== #{source_file.name} ===\n#{source_file.content}" }.join("\n\n")
        end
        instructions = parts.compact.join("\n\n")

        params = { model: canonical[:model], input: build_input(canonical[:messages]), store: false }
        params[:instructions] = instructions if instructions.present?

        # No limit, or :unlimited, sends no limit parameter: the model writes up to its own maximum.
        limit = canonical[:max_tokens]
        params[:max_output_tokens] = limit unless limit.nil? || limit == ActiveAI::UNLIMITED

        tools = Array(canonical[:tools])
        if tools.any?
          params[:tools] = tools.map { |tool|
            { type: "function", name: tool[:name], description: tool[:description], strict: false,
              parameters: tool[:input_schema] || { type: "object", properties: {}, required: [] } }
          }
        end

        if (schema = canonical[:response_schema])
          params[:text] = { format: { type: "json_schema", name: schema[:name], schema: schema[:schema], strict: schema.fetch(:strict, true) }.merge(schema.slice(:description)) }
        end

        # /v1/responses takes temperature and top_p (not on models that reason) and has no seed.
        params.merge!(sampling_for(canonical, accepts: %i[temperature top_p], rejects_for_model: REASONING_MODELS))

        options = Hash(canonical[:options]).symbolize_keys
        effort  = options.key?(:reasoning_effort) ? options.delete(:reasoning_effort) : (default_effort_for(canonical[:model], canonical[:effort]) unless options.key?(:reasoning))
        params[:reasoning] = { effort: effort.to_s } if effort.present?
        apply_options(params, options)
      end

      # The agent's `effort` if it set one, else the class default; only for models that reason.
      def default_effort_for(model, requested = nil)
        (requested.presence || self.class.default_reasoning_effort) if model.to_s.match?(REASONING_MODELS)
      end

      # History to items. The app's messages are plain role/content; what the loop adds is already items (our own
      # carried turns, and function_call_output).
      def build_input(messages)
        Array(messages).flat_map do |message|
          if message.key?(ITEMS_KEY)
            message[ITEMS_KEY]
          elsif message.key?(:type) || message.key?("type")
            [ message ]
          else
            role = (message[:role] || message["role"]).to_s
            [ { role: role, content: content_for(role, message[:content] || message["content"]) } ]
          end
        end
      end

      def content_for(role, content)
        return content unless content.is_a?(Array)

        content.map do |part|
          type = part[:type] || part["type"]
          next part unless type.to_s == "text"

          { type: (role == "assistant" ? "output_text" : "input_text"), text: part[:text] || part["text"] }
        end
      end

      # One typed event of the stream. Text goes to the caller as it arrives; so does the start and growth of a tool call
      # when the caller asked (stream(tool_progress: true)). The finished items are kept to be replayed.
      def handle_event(event, state)
        case event["type"]
        when "error"
          raise stream_error(event["message"], event["code"], event["param"], event["type"])
        when "response.failed"
          failure = event.dig("response", "error") || {}
          raise stream_error(failure["message"], failure["code"], nil, "response.failed", usage: normalize_usage(event["response"] || {}))
        when "response.output_item.added"
          item = event["item"] || {}
          if item["type"] == "function_call"
            state[:calls][event["output_index"]] = { id: item["call_id"], name: item["name"], arguments: +item["arguments"].to_s }
            yield({ tool_started: { id: item["call_id"], name: item["name"] } }) if @tool_progress
          end
        when "response.function_call_arguments.delta"
          call = state[:calls][event["output_index"]]
          if call
            call[:arguments] << event["delta"].to_s
            yield({ tool_progress: { id: call[:id], name: call[:name], characters: call[:arguments].length } }) if @tool_progress && event["delta"].present?
          end
        when "response.output_text.delta"
          if event["delta"].present?
            state[:text] << event["delta"]
            yield event["delta"]
          end
        when "response.refusal.delta"
          state[:refusal] << event["delta"].to_s
        when "response.output_item.done"
          state[:items][event["output_index"]] = event["item"]
        when "response.completed", "response.incomplete"
          state[:response] = event["response"]
        end
      end

      def stream_error(message, code, param, type, usage: nil)
        redacted = ActiveAI.redact_content?
        text = redacted ? nil : clean_message(message.presence || "Unknown provider error")
        ActiveAI::ProviderError.new("OpenAI error (#{code || type})#{": #{text}" if text}", provider_message: text, code: code, param: param,
          type: type, phase: :sent_no_response, usage: usage, idempotency: @idempotency, redacted: redacted)
      end

      # Fills the readers from the finished response and its items.
      # A stream passes the text and refusal it already collected from the deltas; a blocking call reads them from the items.
      def settle(response, items, text: nil, refusal: nil)
        @last_assistant_content = items
        parts                   = items.select { |item| item["type"] == "message" }.flat_map { |item| Array(item["content"]) }
        @last_text              = text || parts.select { |part| part["type"] == "output_text" }.map { |part| part["text"].to_s }.join
        @last_refusal           = (refusal || parts.select { |part| part["type"] == "refusal" }.map { |part| part["refusal"].to_s }.join).presence
        @last_tool_calls        = items.select { |item| item["type"] == "function_call" }.map { |item|
          { id: item["call_id"], name: item["name"], input: parse_arguments(item["arguments"]) }
        }
        @last_model             = response["model"]
        @last_raw_finish_reason = response["status"] == "incomplete" ? response.dig("incomplete_details", "reason") : response["status"]
        @last_usage             = normalize_usage(response)
      end

      def raise_failed(response)
        return unless response["status"] == "failed" || response["error"].present?

        failure = response["error"] || {}
        raise stream_error(failure["message"], failure["code"], nil, "response.failed", usage: normalize_usage(response))
      end

      def parse_arguments(arguments)
        JSON.parse(arguments.presence || "{}")
      rescue JSON::ParserError
        {}
      end

      def normalize_usage(response)
        usage = response["usage"]
        return nil if usage.blank?

        {
          input_tokens:          usage["input_tokens"].to_i,
          output_tokens:         usage["output_tokens"].to_i,
          cache_creation_tokens: usage.dig("input_tokens_details", "cache_write_tokens").to_i,
          cache_read_tokens:     usage.dig("input_tokens_details", "cached_tokens").to_i,
          reasoning_tokens:      usage.dig("output_tokens_details", "reasoning_tokens"),
          stop_reason:           @last_raw_finish_reason,
          provider_request_id:   response["id"]
        }
      end

      # While streaming, the HTTP client hands the error body over in pieces and the exception keeps only the first
      # one, so a rejected request often reads "status 400" or a sentence cut off in the middle. A rejection (a 4xx
      # that is not a timeout or a rate limit) happens before any text is written, so the same request is sent once
      # more, not streamed and limited to a few tokens, to get OpenAI's whole explanation. If that is accepted after
      # all, or fails differently, the first error stands.
      def explain_rejection(error, provider_error, params)
        result = explain_rejection_once(error, provider_error, params)
        result.extra_requests = @extra_requests
        result
      end

      def explain_rejection_once(error, provider_error, params)
        return error unless call_options.nil? || call_options.explain_rejection?
        return error if ActiveAI.redact_content? # the second request exists to read the provider's text, which redaction withholds
        return error unless error.status && error.status.between?(400, 499) && ![ 408, 429 ].include?(error.status)
        return error if error.type || error.code || error.param # the first chunk already carried the structured fields

        _, body = http_details(provider_error)
        return error if body.is_a?(Hash)

        begin
          @extra_requests += 1
          client.responses.create(parameters: params.except(:stream).merge(max_output_tokens: 16))
          error
        rescue ::OpenAI::Error, Faraday::Error => again
          full = provider_error_from(again)
          full.status == error.status ? full : error
        end
      rescue StandardError
        error
      end

      def client
        @client ||= begin
          api_key = api_key_for_call(:openai)
          if api_key.blank?
            raise ActiveAI::ConfigurationError,
              "No API key configured for :openai — set OPENAI_API_KEY in ENV, " \
              "add it to Rails credentials under active_ai.openai_api_key, or " \
              "register an api_key_resolver in config/initializers/active_ai.rb"
          end
          ::OpenAI::Client.new(access_token: api_key, **client_options)
        end
      end

      # What the client is built with beyond the key: this call's request timeout, host and extra headers. ruby-openai has
      # no retry of its own, so max_retries has nothing to switch off here.
      def client_options
        options = {}
        options[:request_timeout] = request_timeout if request_timeout
        options[:uri_base]        = call_options.base_url if call_options&.base_url
        options[:extra_headers]   = call_headers if call_headers.any?
        options
      end
    end
  end
end
