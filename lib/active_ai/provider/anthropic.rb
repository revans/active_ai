begin
  require "anthropic"
rescue LoadError
  raise LoadError, "Add `gem 'anthropic'` to your Gemfile to use the Anthropic provider"
end
require "net/http"
require "json"

module ActiveAI
  module Provider
    class Anthropic < Base
      MODEL_DEFAULTS = %w[claude-sonnet-4-6 claude-haiku-4-5-20251001 claude-opus-4-8].freeze

      def self.model_defaults
        MODEL_DEFAULTS
      end

      def self.fetch_models(api_key:)
        uri = URI("https://api.anthropic.com/v1/models")
        ids = []
        cursors = []
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
        100.times do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return nil if remaining <= 0
          uri.query = URI.encode_www_form({ limit: 1000 }.merge(cursors.empty? ? {} : { after_id: cursors.last }))
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = true
          http.open_timeout = [5, remaining].min
          http.read_timeout = [10, remaining].min
          request = Net::HTTP::Get.new(uri)
          request["x-api-key"] = api_key
          request["anthropic-version"] = "2023-06-01"
          response = http.request(request)
          return nil unless response.is_a?(Net::HTTPSuccess)
          page = JSON.parse(response.body)
          page_ids = model_ids(page.fetch("data"))
          return nil unless page_ids
          ids.concat(page_ids)
          return ids.uniq.sort unless page["has_more"] == true
          cursor = page["last_id"]
          return nil unless cursor.is_a?(String) && page_ids.include?(cursor) && !cursors.include?(cursor)
          cursors << cursor
        end
        nil
      rescue StandardError
        # Provider responses and exception messages can contain credentials.
        nil
      end

      FINISH_REASONS = {
        "end_turn" => :complete, "stop_sequence" => :complete, "max_tokens" => :truncated,
        "model_context_window_exceeded" => :truncated, "tool_use" => :tool_use, "refusal" => :refused,
        "pause_turn" => :other
      }.freeze

      attr_reader :last_usage, :last_tool_calls, :last_assistant_content

      def call(canonical)
        begin_call(canonical)
        params   = build_anthropic_params(canonical)
        @last_model = @last_raw_finish_reason = @last_refusal = @last_raw = nil
        response = client.messages.create(**with_call_headers(params))
        @last_usage             = extract_usage(response)
        record_facts(response)
        @last_raw               = captured_raw { raw_message(response) }
        @last_tool_calls        = []
        @last_assistant_content = []
        response.content.first.text
      rescue ::Anthropic::Errors::Error => provider_error
        raise_provider_error(provider_error)
      end

      def stream(canonical, &block)
        begin_call(canonical)
        message_stream          = nil
        @last_usage             = nil
        @last_tool_calls        = []
        @last_assistant_content = []
        params             = build_anthropic_params(canonical)
        @last_model = @last_raw_finish_reason = @last_refusal = @last_raw = nil
        message_stream = client.messages.stream(**with_call_headers(params))
        if canonical[:tool_progress]
          each_progress_event(message_stream) { |event| yield event }
        else
          message_stream.text.each { |text| yield text }
        end
        accumulated_message         = message_stream.accumulated_message
        # A stream that ends without a stop reason was cut off (no message_stop): what it carries is not an answer, and the
        # tokens it reported may have been billed. The same rule the OpenAI provider applies.
        if accumulated_message.respond_to?(:stop_reason) && accumulated_message.stop_reason.nil?
          raise ActiveAI::ProviderError.new("Anthropic: the response stream ended before the answer was finished",
            phase: :sent_no_response, usage: partial_usage(message_stream), idempotency: @idempotency)
        end
        @last_usage             = extract_usage(accumulated_message)
        record_facts(accumulated_message)
        @last_raw               = captured_raw { raw_message(accumulated_message) }
        @last_tool_calls        = extract_tool_calls(accumulated_message)
        @last_assistant_content = extract_assistant_content(accumulated_message)
      rescue ::Anthropic::Errors::Error => provider_error
        raise_provider_error(provider_error, usage: partial_usage(message_stream))
      end

      private

      # What a stream that broke had already reported (Anthropic sends input tokens in message_start and output tokens as they
      # are written). nil when nothing was reported or the SDK cannot say: nil means unknown, never zero.
      def partial_usage(message_stream)
        return nil unless message_stream.respond_to?(:accumulated_message)

        usage = extract_usage(message_stream.accumulated_message)
        usage && usage[:input_tokens] ? usage.merge(partial: true) : nil
      rescue StandardError
        nil
      end

      # Text deltas as Strings (as `message_stream.text` gives them), plus { tool_started: } when a tool_use block begins and
      # { tool_progress: } as its JSON input arrives. Only used when the caller asked for tool progress.
      def each_progress_event(message_stream)
        tools = {}
        message_stream.each do |event|
          next unless event.respond_to?(:type)

          case event.type
          when :content_block_start
            block = event.content_block
            next unless block.respond_to?(:type) && block.type == :tool_use

            tools[event.index] = { id: block.id, name: block.name, characters: 0 }
            yield({ tool_started: { id: block.id, name: block.name } })
          when :content_block_delta
            delta = event.delta
            if delta.type == :text_delta
              yield delta.text
            elsif delta.type == :input_json_delta && (tool = tools[event.index])
              tool[:characters] += delta.partial_json.to_s.length
              yield({ tool_progress: { id: tool[:id], name: tool[:name], characters: tool[:characters] } })
            end
          end
        end
      end

      # Translates canonical params into the Anthropic messages.create wire format.
      # Injects cache_control on system blocks and the context message based on cacheable hints.
      def build_anthropic_params(canonical)
        params = {
          model:      canonical[:model],
          max_tokens: output_limit_for(canonical[:max_tokens], canonical[:model]),
          system:     build_system_blocks(canonical),
          messages:   build_messages_with_cache(canonical)
        }
        tools = Array(canonical[:tools])
        params[:tools] = tools if tools.any?
        # Anthropic's API version 2026-10-21, which SDK 2.x sends, rejects temperature and top_p on every model, and has no seed.
        sampling_for(canonical, accepts: [])
        apply_effort(params, canonical[:effort], canonical[:model])
        apply_structured_output(params, canonical[:response_schema])
        apply_options(params, canonical[:options])
      end

      # Models that take output_config.effort (Anthropic's effort docs, checked 2026-12-11): Opus 4.5 and later, Sonnet 4.6
      # and later, Haiku 5 and later, Fable, Mythos. Haiku 4.5, Sonnet 4.5 and Opus 4.1 and earlier are not on the list and
      # may reject the field, so it is not sent to them: the effort is ignored there instead of failing the request. A
      # model name this pattern does not know (an alias, a new family) gets no effort; `provider_options anthropic:
      # { output_config: { effort: "low" } }` sends it anyway.
      EFFORT_MODELS = /\Aclaude-(opus-(4-[5-9]|[5-9])|sonnet-(4-[6-9]|[5-9])|haiku-[5-9]|fable|mythos)/

      # The unified `effort` setting as output_config.effort. Effort covers every output token (thinking, text, tool
      # calls), and thinking counts toward max_tokens, so a low max_tokens with a high effort can truncate the answer.
      def apply_effort(params, effort, model)
        return if effort.blank? || !model.to_s.match?(EFFORT_MODELS)

        params[:output_config] = (params[:output_config] || {}).merge(effort: effort.to_sym)
      end

      # Anthropic's native structured outputs: output_config.format with a JSON schema. The answer comes back as
      # ordinary text, so streaming and `complete` work unchanged. Anthropic ignores name/description/strict.
      #
      # An earlier version forced a tool call (tool_choice: tool) instead. Sonnet 5.5, Opus 5.5 and Fable 5.1
      # reject forced tool choice outright ("tool_choice: type 'tool' and 'any' are not supported for this
      # model"), while output_config works on every Claude model tried.
      def apply_structured_output(params, schema)
        return unless schema
        params[:output_config] = (params[:output_config] || {}).merge(format_: { type: :json_schema, schema: schema[:schema] })
      end

      # Builds the system array: base system block, one block per skill, optional source files block.
      # Each block gets cache_control if that section is declared cacheable.
      # Skills are sent as independent blocks so each can be cached and identified separately.
      def build_system_blocks(canonical)
        cacheable = canonical[:cacheable] || {}
        blocks    = []

        unless canonical[:system].blank?
          system_block = { type: "text", text: canonical[:system] }
          system_block[:cache_control] = { type: "ephemeral" } if cacheable[:system]
          blocks << system_block
        end

        Array(canonical[:skills]).each do |skill|
          next if skill[:content].blank?  # Anthropic rejects text: nil or text: ""
          blocks << { type: "text", text: skill[:content] }
        end

        if canonical[:source_files].any?
          file_text = canonical[:source_files].map { |sf|
            "=== #{sf.name} ===\n#{sf.content}"
          }.join("\n\n")

          sf_block = { type: "text", text: file_text }
          sf_block[:cache_control] = { type: "ephemeral" } if cacheable[:source_files]
          blocks << sf_block
        end

        blocks
      end

      # Returns messages array with cache_control injected at the appropriate points.
      #
      # cache :context — first user message (the stable document body). Caches
      #   everything up to the opening of the conversation.
      # cache :messages — last user message (the current conversation boundary).
      #   Caches all conversation history up to the current turn.
      #
      # Think of each cache_control as a bookmark: Anthropic reuses anything before
      # the bookmark on subsequent requests. Up to 4 bookmarks per request.
      def build_messages_with_cache(canonical)
        cacheable = canonical[:cacheable] || {}
        messages  = canonical[:messages].map(&:dup)

        if cacheable[:context] && messages.first&.fetch(:role, nil) == "user"
          context_text = messages.first[:content].to_s
          messages.first[:content] = [{
            type:          "text",
            text:          context_text,
            cache_control: { type: "ephemeral" }
          }]
        end

        if cacheable[:messages]
          last_user_idx = messages.rindex { |m| m.fetch(:role, nil) == "user" }
          inject_cache_on_message_block(messages, last_user_idx) if last_user_idx
        end

        messages
      end

      # Injects cache_control: { type: "ephemeral" } onto the message at idx.
      # When content is already an Array (expanded by a prior cache injection),
      # adds cache_control to the last block only if not already present —
      # avoids redundant double-injection when :context and :messages target the
      # same message (i.e. single-message conversations).
      def inject_cache_on_message_block(messages, idx)
        content = messages[idx][:content]
        if content.is_a?(Array)
          return if content.last&.key?(:cache_control)
          messages[idx][:content] = content[0..-2] + [content.last.merge(cache_control: { type: "ephemeral" })]
        else
          messages[idx][:content] = [{
            type:          "text",
            text:          content.to_s,
            cache_control: { type: "ephemeral" }
          }]
        end
      end

      def extract_tool_calls(msg)
        return [] unless msg.respond_to?(:content)
        Array(msg.content).filter_map do |block|
          next unless block.respond_to?(:type) && block.type == :tool_use
          { id: block.id, name: block.name, input: parse_tool_input(block.input) }
        end
      end

      def extract_assistant_content(msg)
        return [] unless msg.respond_to?(:content)
        Array(msg.content).map do |block|
          if block.respond_to?(:type) && block.type == :tool_use
            { type: "tool_use", id: block.id, name: block.name, input: parse_tool_input(block.input) }
          elsif block.respond_to?(:text)
            { type: "text", text: block.text }
          else
            block
          end
        end
      end

      # Streaming leaves tool input as a raw JSON string; the SDK only parses it
      # when the tool is registered directly with the Anthropic client (we don't).
      def parse_tool_input(input)
        return input unless input.is_a?(String)
        JSON.parse(input)
      rescue JSON::ParserError
        {}
      end

      def extract_usage(response)
        return nil unless response.respond_to?(:usage) && response.usage
        raw_usage = response.usage
        {
          input_tokens:          raw_usage.input_tokens,
          output_tokens:         raw_usage.output_tokens,
          cache_creation_tokens: safe_field(raw_usage, :cache_creation_input_tokens),
          cache_read_tokens:     safe_field(raw_usage, :cache_read_input_tokens),
          reasoning_tokens:      nil, # Anthropic folds thinking into output_tokens and does not report it separately
          stop_reason:           safe_field(response, :stop_reason),
          provider_request_id:   safe_field(response, :id)
        }
      end

      FALLBACK_MAX_OUTPUT_TOKENS = 32_000
      MAX_OUTPUT_TOKENS = Concurrent::Map.new

      # Anthropic requires max_tokens. :unlimited sends the model's own maximum output, which its models API reports
      # (128000 for the Claude 5 family). Looked up once per model per process; if the lookup fails, a conservative
      # fallback is used instead of failing the request.
      def output_limit_for(limit, model)
        return limit unless limit == ActiveAI::UNLIMITED

        MAX_OUTPUT_TOKENS[model.to_s] || begin
          reported = client.models.retrieve(model.to_s).max_tokens.to_i
          reported.positive? ? (MAX_OUTPUT_TOKENS[model.to_s] = reported) : FALLBACK_MAX_OUTPUT_TOKENS
        rescue StandardError
          FALLBACK_MAX_OUTPUT_TOKENS # not cached: the next call tries the lookup again
        end
      end

      # The model that actually served the request and why it stopped, as Anthropic reported them.
      def record_facts(message)
        @last_model             = safe_field(message, :model)&.to_s
        @last_raw_finish_reason = safe_field(message, :stop_reason)&.to_s
      end

      # The whole message as plain JSON data, with every field the API sent, including ones this gem has never heard of.
      def raw_message(message) = JSON.parse(JSON.generate(message))

      def safe_field(obj, method)
        obj.respond_to?(method) ? obj.public_send(method) : nil
      end

      # What the SDK client is built with beyond the key: this call's retry count, request timeout and host. Left out
      # when unset, so the SDK's own defaults (2 retries, 10 minutes) apply to a call that did not ask for anything.
      # Adds the call's extra headers (the idempotency key, for a provider that honors one) to a request, the SDK's way.
      def with_call_headers(params)
        return params if call_headers.empty?

        params.merge(request_options: (params[:request_options] || {}).merge(extra_headers: call_headers))
      end

      def client_options
        options = {}
        options[:max_retries] = call_options.max_retries unless call_options&.max_retries.nil?
        options[:timeout]     = request_timeout if request_timeout
        options[:base_url]    = call_options.base_url if call_options&.base_url
        options
      end

      def client
        @client ||= begin
          api_key = api_key_for_call(:anthropic)
          if api_key.blank?
            raise ActiveAI::ConfigurationError,
              "No API key configured for :anthropic — set ANTHROPIC_API_KEY in ENV, " \
              "add it to Rails credentials under active_ai.anthropic_api_key, or " \
              "register an api_key_resolver in config/initializers/active_ai.rb"
          end
          ::Anthropic::Client.new(api_key: api_key, **client_options)
        end
      end
    end
  end
end
