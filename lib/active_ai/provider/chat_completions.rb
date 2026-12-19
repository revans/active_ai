begin
  require "openai"
rescue LoadError
  raise LoadError, "Add `gem 'ruby-openai'` to your Gemfile to use the OpenAI provider"
end
require "net/http"
require "json"

module ActiveAI
  module Provider
    # The /v1/chat/completions wire, for providers that speak it (xAI). OpenAI itself moved to /v1/responses
    # (Provider::OpenAI): its newest models refuse function tools on this endpoint. A subclass supplies
    # `client`, its model list and the name of its output limit parameter.
    class ChatCompletions < Base
      # The parameter that carries the output limit. Subclasses whose API still expects `max_tokens` set it
      # (see XAI).
      OUTPUT_LIMIT_PARAMETER = :max_completion_tokens
      # Sampling settings the wire takes (see docs/providers.md).
      SAMPLING = %i[temperature top_p seed].freeze
      FINISH_REASONS = {
        "stop" => :complete, "length" => :truncated, "tool_calls" => :tool_use, "function_call" => :tool_use,
        "content_filter" => :refused
      }.freeze
      attr_reader :last_usage

      def last_tool_calls;        @last_tool_calls        || []; end
      def last_assistant_content; @last_assistant_content || []; end
      # Everything the model said in its last call, in order. A turn that also asks for a tool has text too.
      def last_text;              @last_text.to_s; end

      def call(canonical)
        begin_call(canonical)
        @last_tool_calls        = []
        @last_assistant_content = []
        @last_text              = ""
        @last_model = @last_raw_finish_reason = @last_refusal = @last_raw = nil
        response    = with_deadline { client.chat(parameters: build_params(canonical)) }
        @last_raw   = captured_raw { response }
        @last_usage = extract_usage_from_response(response)
        @last_model             = response["model"]
        @last_raw_finish_reason = response.dig("choices", 0, "finish_reason")
        @last_refusal           = response.dig("choices", 0, "message", "refusal").presence
        (@last_text = response.dig("choices", 0, "message", "content"))
      rescue ::OpenAI::Error, Faraday::Error => provider_error
        raise_provider_error(provider_error)
      end

      def stream(canonical, &block)
        begin_call(canonical)
        @last_tool_calls        = []
        @last_assistant_content = []
        @last_text              = ""
        @last_model = @last_raw_finish_reason = @last_refusal = nil
        accumulator = {}
        @tool_progress = canonical[:tool_progress]
        @last_raw = ActiveAI.capture_raw? ? [] : nil # filled as chunks arrive, so a stream that breaks keeps what came before

        params = build_params(canonical).merge(
          stream:         proc { |chunk, _| check_deadline!; @last_raw&.push(chunk); handle_chunk(chunk, accumulator, &block) },
          stream_options: { include_usage: true }
        )

        with_deadline { client.chat(parameters: params) }
        @last_text  = accumulator["text"].to_s
        @last_usage = normalize_usage(accumulator)
        record_streamed_facts(accumulator)
        finalize_tool_calls(accumulator)
      rescue ::OpenAI::Error, Faraday::Error => provider_error
        raise_provider_error(provider_error, usage: partial_usage(accumulator))
      end

      # Formats the OpenAI assistant turn for the agentic loop history.
      # OpenAI requires: { role: "assistant", content: nil, tool_calls: [...] }
      # Anthropic uses:  { role: "assistant", content: [{ type: "tool_use", ... }] }
      # Sending Anthropic format to OpenAI → 400 Bad Request.
      def format_assistant_turn(_assistant_content, tool_calls)
        openai_calls = tool_calls.map { |tc|
          {
            "id"       => tc[:id],
            "type"     => "function",
            "function" => { "name" => tc[:name], "arguments" => tc[:input].to_json }
          }
        }
        # What the model said before asking for the tool goes back with it, so on the next turn it knows it already said it.
        { role: "assistant", content: last_text.presence, tool_calls: openai_calls }
      end

      # Formats tool results as individual role:tool messages for OpenAI.
      # OpenAI wants one message per result; Anthropic bundles them in role:user.
      def format_tool_result_messages(tool_results)
        tool_results.map { |tr|
          { role: "tool", tool_call_id: tr[:tool_use_id], content: tr[:content] }
        }
      end

      private

      def build_params(canonical)
        # Combine system prompt + skills + source files into a single system message.
        # OpenAI doesn't support separate blocks with cache_control — cacheable hints are ignored.
        parts = [canonical[:system].to_s.presence]

        Array(canonical[:skills]).each { |skill| parts << skill[:content] }

        if canonical[:source_files].any?
          file_text = canonical[:source_files].map { |source_file|
            "=== #{source_file.name} ===\n#{source_file.content}"
          }.join("\n\n")
          parts << file_text
        end

        system_content = parts.compact.join("\n\n")

        messages = []
        messages << { role: "system", content: system_content } if system_content.present?
        messages.concat(canonical[:messages])

        params = {
          model:    canonical[:model],
          messages: messages
        }
        params.merge!(sampling_for(canonical, accepts: self.class::SAMPLING))
        # No limit, or :unlimited, sends no limit parameter: the model writes up to its own maximum.
        limit = canonical[:max_tokens]
        params[self.class::OUTPUT_LIMIT_PARAMETER] = limit unless limit.nil? || limit == ActiveAI::UNLIMITED

        # Convert Anthropic-format tool definitions to OpenAI format.
        # Anthropic uses `input_schema:`; OpenAI wraps each tool in
        # { type: "function", function: { name:, description:, parameters: } }.
        tools = Array(canonical[:tools])
        if tools.any?
          params[:tools] = tools.map { |t|
            {
              type:     "function",
              function: {
                name:        t[:name],
                description: t[:description],
                parameters:  t[:input_schema] || { type: "object", properties: {}, required: [] }
              }
            }
          }
        end

        if (schema = canonical[:response_schema])
          params[:response_format] = {
            type: "json_schema",
            json_schema: { name: schema[:name], schema: schema[:schema], strict: schema.fetch(:strict, true) }.merge(schema.slice(:description))
          }
        end

        apply_options(params, canonical[:options])
      end

      # stop_reason and usage arrive on DIFFERENT chunks in OpenAI streaming:
      #   - Mid-stream chunks:   choices[0].delta.content = text, usage = null
      #   - Penultimate chunk:   choices[0].finish_reason = "stop"/"length", usage = null
      #   - Final (usage) chunk: choices = [], usage = { prompt_tokens:, completion_tokens:, ... }
      #   - Error chunk:         { "error" => { "message" => "...", "type" => "...", "code" => "..." } }
      #
      # Error chunks arrive when the API returns an HTTP error (401, 429, 500) formatted as
      # an SSE data event. Without the guard below, handle_chunk silently ignores them:
      # choices is [], nothing is yielded, accumulator stays empty, complete returns "".
      #
      # We accumulate both into the same hash as they arrive.
      def handle_chunk(chunk, accumulator, &block)
        if (error = chunk["error"])
          code    = error["code"] || error["type"] || "unknown"
          message = error["message"] || "Unknown provider error"
          redacted = ActiveAI.redact_content?
          text     = redacted ? nil : clean_message(message)
          raise ActiveAI::ProviderError.new("OpenAI error (#{code})#{": #{text}" if text}", provider_message: text, code: error["code"],
            type: error["type"], param: error["param"], phase: :sent_no_response, usage: partial_usage(accumulator),
            idempotency: @idempotency, redacted: redacted)
        end

        choices = chunk["choices"] || []
        accumulator["model"] = chunk["model"] if chunk["model"].present?

        content = choices.dig(0, "delta", "content")
        if content.present?
          accumulator["text"] = "#{accumulator["text"]}#{content}"
          yield content
        end

        if (refusal = choices.dig(0, "delta", "refusal")).present?
          accumulator["refusal"] = "#{accumulator["refusal"]}#{refusal}"
        end

        # Accumulate tool_call deltas — OpenAI sends the tool call across multiple
        # chunks, like a jigsaw puzzle: first chunk names the tool, subsequent
        # chunks deliver argument fragments that must be concatenated.
        tool_calls_delta = choices.dig(0, "delta", "tool_calls")
        if tool_calls_delta
          accumulator["tool_calls"] ||= {}
          tool_calls_delta.each do |delta|
            idx = delta["index"] || 0
            tc  = accumulator["tool_calls"][idx] ||= {
              "id"       => nil,
              "type"     => "function",
              "function" => { "name" => nil, "arguments" => "" }
            }
            first_name = tc["function"]["name"].nil? && delta.dig("function", "name")
            tc["id"]                    = delta["id"]                     if delta["id"]
            tc["type"]                  = delta["type"]                   if delta["type"]
            tc["function"]["name"]      = delta.dig("function", "name")   if delta.dig("function", "name")
            tc["function"]["arguments"] += delta.dig("function", "arguments").to_s
            next unless @tool_progress

            # Only when the caller asked (stream(tool_progress: true)): the model has begun a tool call, and how much of it has arrived.
            yield({ tool_started: { id: tc["id"], name: tc["function"]["name"] } }) if first_name
            yield({ tool_progress: { id: tc["id"], name: tc["function"]["name"], characters: tc["function"]["arguments"].length } }) if delta.dig("function", "arguments").present?
          end
        end

        finish_reason = choices.dig(0, "finish_reason")
        accumulator["finish_reason"] = finish_reason if finish_reason

        if chunk["usage"]
          accumulator.merge!(chunk["usage"])
          accumulator["id"] = chunk["id"]
        end
      end

      # Populates @last_tool_calls and @last_assistant_content from the accumulator
      # after streaming completes. Arguments arrive as a JSON string and are parsed
      # here so callers always get a Hash, never a raw JSON string.
      def finalize_tool_calls(accumulator)
        raw_calls = accumulator["tool_calls"]
        if raw_calls&.any?
          tool_calls = raw_calls.sort_by { |idx, _| idx }.map { |_, tc| tc }
          @last_tool_calls = tool_calls.map { |tc|
            {
              id:    tc["id"],
              name:  tc.dig("function", "name"),
              input: begin
                JSON.parse(tc.dig("function", "arguments") || "{}")
              rescue JSON::ParserError
                {}
              end
            }
          }
          @last_assistant_content = @last_tool_calls.dup
        else
          @last_tool_calls        = []
          @last_assistant_content = []
        end
      end

      # In structured-output mode the model can decline instead of answering; OpenAI reports that in a
      # separate `refusal` field and leaves the content empty. That is something the model did, so it is
      # reported as finish_reason :refused with the text in last_refusal, not raised.
      def record_streamed_facts(accumulator)
        @last_model             = accumulator["model"]
        @last_raw_finish_reason = accumulator["finish_reason"]
        @last_refusal           = accumulator["refusal"].presence
      end

      def extract_usage_from_response(response)
        raw_usage = response["usage"] || {}
        normalize_usage(raw_usage.merge(
          "finish_reason" => response.dig("choices", 0, "finish_reason"),
          "id"            => response["id"]
        ))
      end

      # What a stream that broke had already reported (the usage chunk comes last, so usually nothing). nil is unknown, not zero.
      def partial_usage(accumulator)
        usage = normalize_usage(accumulator || {})
        usage && usage[:input_tokens].to_i.positive? ? usage.merge(partial: true) : nil
      rescue StandardError
        nil
      end

      def normalize_usage(raw)
        return nil if raw.empty?
        {
          input_tokens:          raw["prompt_tokens"].to_i,
          output_tokens:         raw["completion_tokens"].to_i,
          cache_creation_tokens: 0,
          cache_read_tokens:     raw.dig("prompt_tokens_details", "cached_tokens").to_i,
          reasoning_tokens:      raw.dig("completion_tokens_details", "reasoning_tokens"),
          stop_reason:           raw["finish_reason"],
          provider_request_id:   raw["id"]
        }
      end

      def client
        raise NotImplementedError, "#{self.class}#client is not implemented"
      end
    end
  end
end
