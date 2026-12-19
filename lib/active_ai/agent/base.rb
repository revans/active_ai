require "active_support/core_ext/class/attribute"

module ActiveAI
  module Agent
    # Base class for AI agents. Use class-level declarations to configure:
    #
    #   class WritingAgent < ApplicationAgent
    #     provider :anthropic
    #     model "claude-sonnet-4-6", max_tokens: 8096
    #     cache :system,       ttl: "1h"
    #     cache :source_files, ttl: "1h"
    #     cache :context,      ttl: "5m"
    #   end
    #
    # The output limit can also be set on its own, independent of any model: `max_tokens 700` or `max_tokens :unlimited`.
    #
    # Subclasses MUST implement `build_messages` — converting @history and @message
    # into the [{role:, content:}] array the provider expects.
    #
    # In practice, app code inherits ApplicationAgent (which implements build_messages)
    # rather than this class directly. Base carries no domain knowledge.
    class Base
      include ActiveAI::Concerns::Describable
      include ActiveSupport::Callbacks

      define_callbacks :complete

      # Lifecycle hooks around complete(). Use method names or blocks.
      #
      #   before_complete :validate_inputs
      #   after_complete  :broadcast_result
      def self.before_complete(*args, &block)
        set_callback(:complete, :before, *args, &block)
      end

      def self.after_complete(*args, &block)
        set_callback(:complete, :after, *args, &block)
      end

      class_attribute :_provider_name, :_model_config, :_cache_config, :_tools, :_system_prompt, :_skills, :_skill_conditions
      class_attribute :_response_schema, :_provider_options, :_max_tokens, :_effort
      class_attribute :provider_model_defaults, default: {}
      self._cache_config = {}
      self._tools        = []
      self._skills       = []
      self._skill_conditions = {}.compare_by_identity
      self._provider_options = {}

      # Class-level declarations ─────────────────────────────────────────────────

      def self.provider(name)
        self._provider_name = name.to_sym
      end

      def self.model(name_or_callable, max_tokens: nil)
        self._model_config = { name: name_or_callable, max_tokens: max_tokens && ActiveAI.token_limit(max_tokens) }
      end

      # How many tokens the model may write back: a positive Integer, or :unlimited. Independent of the model, so
      # switching providers stays a config change.
      #
      #   max_tokens 700          # a short chat reply
      #   max_tokens :unlimited   # no limit below what the model can do
      #
      # :unlimited omits the limit on OpenAI and xAI; Anthropic requires one, so the model's own maximum output is sent.
      # On a reasoning model the limit also pays for hidden thinking, so a tight cap can truncate or empty an answer
      # (see Response#truncated?). Precedence: this, then `model ..., max_tokens:`, then max_tokens in config/ai.yml.
      def self.max_tokens(limit)
        self._max_tokens = ActiveAI.token_limit(limit)
      end

      # How hard the model should think: :low, :medium or :high, the same on every provider (see ActiveAI::EFFORT_LEVELS).
      #
      #   effort :low
      #
      # OpenAI gets reasoning.effort, Anthropic output_config.effort (on the Claude models that take it); xAI and
      # models that do not reason ignore it. Left unset, each provider keeps its own default. `provider_options` wins
      # when it sets the provider's own field. For one instance, override `resolved_effort`.
      def self.effort(level)
        self._effort = ActiveAI.effort_level(level)
      end

      def self.system_prompt(text)
        self._system_prompt = text
      end

      def self.cache(block_name, ttl: "5m")
        self._cache_config = _cache_config.merge(block_name.to_sym => ttl)
      end

      def self.tools(input)
        self._tools = _tools + Array(input)
      end

      # Registers skills this agent always loads. Takes one or more skill classes, arrays of them, or plain strings
      # (wrapped as anonymous inline skills). Can be called multiple times; subclasses inherit and add.
      #
      #   skills BlogStructureSkill
      #   skills ToneSkill, VoiceSkill
      #   skills [ToneSkill, VoiceSkill]
      #   skills "Always prefer active voice."
      #
      # Make the load conditional with if: / unless: (a lambda run on the agent instance, or a method name), or a
      # trailing block, which counts as if:. The condition is checked on every call; the skill is left out when it fails.
      #
      #   skills FormalToneSkill, if: -> { @context.to_s.include?("formal") }
      #   skills LegalSkill, unless: :internal?
      #   skills(CitationSkill) { @context.present? }
      #
      # Passing an instance raises immediately — a common mistake:
      #   skills ToneSkill.new   # → ArgumentError: pass the class, not an instance
      def self.skills(*inputs, **options, &block)
        unknown = options.keys - %i[if unless]
        raise ArgumentError, "#{name || self}.skills: unknown option(s) #{unknown.map(&:inspect).join(', ')} (use if: or unless:)" if unknown.any?
        raise ArgumentError, "#{name || self}.skills: pass either if: or a block, not both" if block && options.key?(:if)

        conditions = { if: options[:if] || block, unless: options[:unless] }.compact
        conditions.each do |key, cond|
          next if cond.respond_to?(:call) || cond.is_a?(Symbol)
          raise ArgumentError, "#{name || self}.skills #{key}: expects a lambda, block or method name, got #{cond.class.name}"
        end

        items = inputs.flatten.map do |item|
          unless item.is_a?(String) || item.is_a?(Class)
            raise ArgumentError,
              "#{name || self}.skills expects a Skill class or String, got #{item.class.name} instance. " \
              "Pass the class itself (e.g. #{item.class.name}) not an instance (#{item.class.name}.new)."
          end
          item.is_a?(String) ? { name: nil, content: item } : item
        end
        # Conditions are kept beside the list, keyed by the entry itself, so _skills keeps its shape.
        self._skill_conditions = _skill_conditions.merge(items.to_h { |item| [ item, conditions ] }.compare_by_identity) if conditions.any?
        self._skills = _skills + items
      end

      # Constrains the answer to JSON matching a JSON Schema, using each provider's own mechanism
      # (OpenAI: response_format json_schema; Anthropic: a forced tool call). Read it with
      # #complete_structured, which returns a Hash.
      #
      #   response_schema name: "reply", schema: {
      #     type: "object",
      #     properties: { summary: { type: "string" } },
      #     required: ["summary"], additionalProperties: false
      #   }
      #
      # OpenAI's strict mode needs additionalProperties: false and every property listed in `required`;
      # pass strict: false to relax that. Anthropic does not enforce the schema as strictly as OpenAI's
      # strict mode, so still validate what comes back. Cannot be combined with tools on Anthropic.
      SCHEMA_NAME = /\A[a-zA-Z0-9_-]{1,64}\z/

      def self.response_schema(schema, name: nil, description: nil, strict: true)
        name ||= (self.name || "response").underscore.tr("/", "_")
        raise ArgumentError, "response_schema name #{name.inspect} must match #{SCHEMA_NAME.inspect}" unless name.match?(SCHEMA_NAME)
        raise ArgumentError, "response_schema expects a Hash JSON Schema, got #{schema.class}" unless schema.is_a?(Hash)

        self._response_schema = { name: name, description: description, strict: strict, schema: schema.deep_stringify_keys }.compact
      end

      # Extra request parameters for one provider, passed through untouched. The escape hatch for anything a
      # provider adds that this gem has not caught up with. A nil value removes a parameter the gem would
      # otherwise send.
      #
      #   provider_options openai: { reasoning_effort: "low" }, anthropic: { temperature: 0.2 }
      def self.provider_options(**by_provider)
        self._provider_options = _provider_options.deep_merge(by_provider.transform_keys(&:to_sym))
      end

      # Convenience entry point — equivalent to new(message: message, **context).complete.
      def self.run(message, **context)
        new(message: message, **context).complete
      end

      # Instance interface ───────────────────────────────────────────────────────

      # Override in subclasses to supply tool instances with injected context.
      # Merged with class-level _tools in all_tools.
      #
      #   def instance_tools
      #     [WriteDocumentTool.new(document: @document)]
      #   end
      def instance_tools
        []
      end

      # All tools available to this agent instance: class-registered + instance-level.
      def all_tools
        self.class._tools + instance_tools
      end

      # Returns the resolved model name string.
      # Priority: runtime kwarg → class declaration (callable or string) → provider_model_defaults → config/ai.yml default.
      def resolved_model
        return @runtime_model if @runtime_model.present?
        if (model_config = self.class._model_config).present?
          model_name = model_config[:name]
          return model_name.respond_to?(:call) ? model_name.call : model_name
        end
        provider_default = self.class.provider_model_defaults[resolved_provider]
        return provider_default if provider_default.present?
        ActiveAI.config.model
      end

      # The output-token limit for this call: an Integer or :unlimited.
      def resolved_max_tokens
        self.class._max_tokens || self.class._model_config&.fetch(:max_tokens, nil) || ActiveAI.config.max_tokens
      end

      # The effort for this call: "low", "medium", "high" or nil (the provider's own default). Override per instance.
      def resolved_effort
        self.class._effort
      end

      # Returns the resolved provider name symbol.
      # Priority: runtime kwarg → class declaration → config/ai.yml default.
      def resolved_provider
        (@runtime_provider || self.class._provider_name || ActiveAI.config.provider).to_sym
      end

      # Public alias for build_params — stable name for external callers and tests.
      def to_canonical_params
        build_params
      end

      # Maximum number of tool-call iterations in a single stream invocation.
      # Prevents infinite loops when the model keeps requesting tools without
      # producing a final text response. Increase if an agent legitimately needs more.
      MAX_TOOL_ITERATIONS = 20

      # Streaming call — agentic loop. Yields String chunks for text deltas
      # and { tool_call: { id:, name:, input: } } hashes for tool invocations.
      # A block is required — calling stream without one raises ArgumentError immediately.
      #
      # With `tool_progress: true` the block also receives, while the model is still writing a tool call (before the
      # tool runs, and before its arguments are complete):
      #   { tool_started:  { id:, name: } }                    once, when the model begins the call
      #   { tool_progress: { id:, name:, characters: Integer } }  as its arguments arrive (cumulative length)
      # so a caller can show "writing the brief" during what is otherwise a silent stretch. Off by default: a block
      # written before these events existed sees only Strings and { tool_call: } hashes, exactly as it did.
      def stream(tool_progress: false, &block)
        raise ArgumentError,
          "#{self.class.name}#stream requires a block — use: agent.stream { |event| ... }" unless block_given?

        within_call_scope { |call| run_stream(call, tool_progress: tool_progress, &block) }
      end

      # Settings for this agent's calls and nobody else's: whose key pays, how many retries the SDK may make, how long it may
      # take, whether the content stays out of events and logs. See ActiveAI::CallOptions for the fields; they layer over
      # ActiveAI.with_call and win over it. Returns the agent, so it chains:
      #
      #   WritingAgent.new(message: "hi").with_call_options(api_key: org.key, max_retries: 0, deadline: 30).generate
      def with_call_options(**options)
        layer = ActiveAI::CallOptions.build(provider: resolved_provider, **options)
        @call_options = @call_options ? @call_options.merge(layer) : layer
        self
      end

      # What the calls of this agent run with: the enclosing ActiveAI.with_call settings with this agent's own over them, or nil.
      def effective_call_options
        scope = ActiveAI.call_scope
        scope && @call_options ? scope.merge(@call_options) : (@call_options || scope)
      end

      def run_stream(call, tool_progress: false, &block)
        @last_tool_call_results = []
        @turn_usages = []
        @turn_log = []
        @raw_turns = []
        @messages_announced = 0
        params   = build_params
        params   = params.merge(tool_progress: true) if tool_progress
        @request_digest = ActiveAI::RequestDigest.of(params)
        @extra_requests = 0
        @call_in_force  = call
        deadline_at = call&.deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) + call.deadline
        @last_sent_messages  = params[:messages]
        @last_system_prompt  = params[:system]
        messages = params[:messages]

        validate_tool_names!(params[:tools])

        payload = {
          agent_class: self.class.name,
          provider:    resolved_provider,
          model:       resolved_model
        }

        iterations = 0
        completed  = false

        begin
          # Called inside #complete, the agent's span is already open; called directly, stream opens it.
          span = @completing ? nil : { type: caller_type_sym, name: self.class.name }
          ActiveAI::Instrumentation.instrument("agent_stream.active_ai", payload, as: span) do |notif|
            @last_run_id = ActiveAI::Instrumentation.current_run[:run_id]
            loop do
              iterations += 1
              if iterations > MAX_TOOL_ITERATIONS
                raise ToolLoopError,
                  "#{self.class.name} exceeded #{MAX_TOOL_ITERATIONS} tool call iterations — " \
                  "possible infinite loop. Increase ActiveAI::Agent::Base::MAX_TOOL_ITERATIONS if the " \
                  "agent legitimately needs more turns."
              end

              @last_provider_instance = provider_instance
              turn_text = +""
              turn_span = ActiveAI::Instrumentation.leaf_span(type: :provider_call, name: resolved_provider)
              announce_request(params, messages, turn_span)
              turn_params = params.merge(messages: messages)
              turn_params = turn_params.merge(call: call, deadline_at: deadline_at) if call
              # When this request's timeout is the time left of the deadline (not a shorter timeout of its own), a timeout is the deadline.
              deadline_bound = deadline_at && (call.timeout.nil? || deadline_at - Process.clock_gettime(Process::CLOCK_MONOTONIC) <= call.timeout)
              begin
                @last_provider_instance.stream(turn_params) do |event|
                  turn_text << event if event.is_a?(String)
                  block.call(event)
                end
              rescue StandardError => error
                converted = deadline_bound ? as_deadline_error(error, call) : nil
                # The prompt already went out under this span, so the turn is filed under it too — with what the
                # model said before it broke, and why it broke. Tokens the provider reported for the broken call count
                # as spent: a partial stream that was billed must not look free.
                spent = (converted || error).respond_to?(:usage) ? (converted || error).usage : nil
                record_turn(turn_text, [], usage: spent, interrupted: true, span: turn_span, error: converted || error)
                @turn_usages << spent if spent
                raise converted, cause: error if converted
                raise
              ensure
                @extra_requests += @last_provider_instance.last_extra_requests if @last_provider_instance.respond_to?(:last_extra_requests)
              end
              @turn_usages << @last_provider_instance.last_usage

              tool_calls = @last_provider_instance.last_tool_calls
              record_turn(turn_text, tool_calls, usage: @turn_usages.last, span: turn_span)
              break if tool_calls.blank?

              if @last_provider_instance.respond_to?(:last_finish_reason) && @last_provider_instance.last_finish_reason == :truncated
                raise OutputTruncatedError,
                  "#{self.class.name}: the model reached its output limit (provider said #{@last_provider_instance.last_raw_finish_reason.inspect}) " \
                  "while writing a tool call, so the call is incomplete and was not run. Raise max_tokens."
              end

              tool_results = execute_tool_calls(tool_calls, &block)
              messages = messages +
                [@last_provider_instance.format_assistant_turn(
                  @last_provider_instance.last_assistant_content,
                  tool_calls
                )] +
                @last_provider_instance.format_tool_result_messages(tool_results)
            end
            notif[:usage]      = last_usage
            notif[:tool_calls] = last_tool_call_results
            completed = true
          ensure
            # Inside the span, so usage is filed under this agent and this run even when the stream raised.
            announce_usage(completed: completed)
          end
        end
      end

      # Blocking call — runs the same agentic loop as stream, accumulates the full response string.
      # Fires active_ai.agent.complete (or active_ai.orchestrator.route for Orchestrator subclasses).
      # before_complete and after_complete callbacks fire around the stream loop.
      def complete
        within_call_scope { run_complete }
      end

      def run_complete
        result = nil

        ActiveAI::Instrumentation.instrument(complete_event_name, build_complete_payload(ActiveAI::Instrumentation.current_caller),
                                             as: { type: caller_type_sym, name: self.class.name }) do |notif|
          @completing = true
          run_callbacks(:complete) do
            accumulated_text = String.new
            stream { |event| accumulated_text << event if event.is_a?(String) }
            result = accumulated_text
            finalize_complete_notification(notif, accumulated_text)
            result
          end
        ensure
          @completing = false
        end

        result
      end

      # Like #complete, but returns an ActiveAI::Response: the text plus everything an app needs to act on it
      # (why it stopped, who answered, which model served it, token usage summed over the call, latency).
      #
      # A truncated or refused answer comes back as a Response with finish_reason :truncated / :refused. It is
      # not raised: the model answered, and the caller decides what to do. ProviderError is for failing to
      # get an answer at all. #last_response holds the most recent one.
      def generate
        start_time = Time.now.utc.round(3)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        text = complete
        latency = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        @last_response = build_response(text, latency, start_time: start_time, end_time: Time.now.utc.round(3))
      end

      attr_reader :last_response

      # ActiveAI's id for this agent's most recent run: the run_id on its events, log lines and turn_log. Save it with
      # whatever the app stores from the run (a message, an audit row) to find the run again.
      def run_id = @last_run_id

      # Like #complete, for an agent that declares a response_schema: returns the parsed Hash.
      # Raises StructuredOutputError (with the raw text) when there is no usable object: the answer was cut
      # off at the token limit, the model declined, or the text is not a JSON object. Use #generate to
      # handle those cases yourself.
      def complete_structured
        unless self.class._response_schema
          raise ActiveAI::ConfigurationError, "#{self.class.name} declares no response_schema, so there is nothing to parse into"
        end

        response = generate
        return response.data if response.data

        reason = if response.truncated?
          "the answer was cut off at the token limit (finish_reason: truncated, provider said #{response.raw_finish_reason.inspect}); raise max_tokens"
        elsif response.refused?
          "the model declined to answer: #{response.refusal.presence || "no reason given"}"
        else
          response.data_error || "the answer was not a JSON object"
        end
        raise ActiveAI::StructuredOutputError.new(reason, raw: response.text)
      end

      # Says whose call this is. Whatever Hash this returns travels as :context in agent_usage.active_ai and
      # agent_turn.active_ai, so an app can charge the tokens, or file what was said, under the right person or job
      # without ActiveAI knowing about either. Override it.
      #
      #   def call_context = { user_id: @user.id, run_id: @run.id }
      def call_context = {}

      # Everything the model said and asked for in the last run, one entry per provider call, oldest first:
      #   { turn:, text:, tool_calls: [{ id:, name:, input: }], usage:, model:, finish_reason:, final:, interrupted: }
      # Still there when the run raised, so a rescue can save what was said before the failure.
      def turn_log = @turn_log.to_a

      # Usage data from the last call — full breakdown including cache tokens.
      # Why the last provider turn stopped (:complete, :truncated, :tool_use, :refused, :other), or nil before any turn.
      def last_finish_reason = (@last_provider_instance.last_finish_reason if @last_provider_instance.respond_to?(:last_finish_reason))

      def last_usage
        @last_provider_instance&.last_usage
      end

      # Results from tool calls in the last stream invocation.
      def last_tool_call_results
        @last_tool_call_results ||= []
      end

      # Number of history messages included in the last call.
      def history_count
        Array(@history).size
      end

      private

      # Runs the block with the call settings in force and, when they ask for it, content redaction on. Yields the settings
      # (an ActiveAI::CallOptions) or nil. complete and stream both come through here, so the events of the whole run,
      # including agent_complete, are redacted when the call is.
      def within_call_scope
        call = effective_call_options
        return yield(call) unless call&.redact? && !ActiveAI.redact_content?

        ActiveAI.redacting_content(true) { yield(call) }
      end

      # The deadline error for a provider timeout that was the deadline cutting the request short; nil for any other error.
      def as_deadline_error(error, call)
        return nil unless error.is_a?(ActiveAI::ProviderError) && !error.is_a?(ActiveAI::DeadlineExceeded) && error.timeout?

        ActiveAI::DeadlineExceeded.new(deadline: call.deadline, phase: error.phase, usage: error.usage, idempotency: error.idempotency,
          provider_request_id: error.provider_request_id, cause: (error.cause_withheld? ? nil : error), cause_withheld: error.cause_withheld?)
      end

      # Builds the canonical params hash for the provider. Calls build_system_prompt,
      # skill_context, validate_history!, and build_messages — override those hooks
      # rather than this method.
      def build_params
        validate_history!
        params = {
          model:        resolved_model,
          max_tokens:   resolved_max_tokens,
          system:       build_system_prompt,
          skills:       active_class_skills.map { |s| s.respond_to?(:to_definition) ? s.to_definition(skill_context) : s } +
                        Array(@skills).map { |s| per_call_skill(s) },
          source_files: @source_files,
          messages:     build_messages,
          cacheable:    self.class._cache_config,
          tools:        all_tools.map(&:to_definition)
        }
        params[:response_schema] = self.class._response_schema if self.class._response_schema
        params[:effort]          = ActiveAI.effort_level(resolved_effort) if resolved_effort
        params[:options]         = request_options if request_options.present?
        params
      end

      # Fires agent_usage.active_ai once per stream with the tokens every provider call in it used, whether or not the
      # stream finished: tokens a failed or discarded answer spent are still spent. A tool loop reports its turns
      # added together. Nothing fires when no provider call got far enough to report usage.
      # Files one turn: what the model said (every word, in the order it said it), the tools it asked for, and what the
      # turn cost. Fires agent_turn.active_ai straight away, before any tool runs, so nothing later can lose it.
      def record_turn(text, tool_calls, usage:, span:, interrupted: false, error: nil)
        provider = @last_provider_instance
        fact = ->(name) { provider.public_send(name) if provider.respond_to?(name) }
        # What this turn's reply looked like on the wire, kept apart from the turn log: the log is instrumented and may be stored.
        @raw_turns << fact.(:last_raw) if ActiveAI.capture_raw?
        entry = {
          run_id:        @last_run_id,
          span_id:       span[:span_id],
          provider_request_id: usage&.dig(:provider_request_id),
          error:         error && "#{error.class}: #{error.message}",
          turn:          @turn_log.size + 1,
          text:          text.to_s,
          tool_calls:    tool_calls.map { |call| call.slice(:id, :name, :input) },
          usage:         usage,
          model:         fact.(:last_model),
          finish_reason: fact.(:last_raw_finish_reason),
          final:         !interrupted && tool_calls.blank?,
          interrupted:   interrupted
        }
        @turn_log << entry
        ActiveAI::Instrumentation.instrument("agent_turn.active_ai", entry.merge(
          agent_class: self.class.name, provider: resolved_provider, context: call_context
        ), span: span)
      end

      REQUEST_SETTINGS = %i[system skills source_files tools max_tokens effort response_schema options cacheable].freeze

      # Fires agent_request.active_ai before a provider call, under the span its turn will be filed under, so the
      # request is on record even when no answer ever comes back. Between them, a stream's request events carry
      # everything ActiveAI hands the provider, each piece once: the settings (system prompt, skills, source files,
      # tool definitions, limits, schema, options) on the first, which do not change within a stream, and on every
      # one only the messages added since the one before. ActiveAI::EventLog.request_for rebuilds a full request.
      def announce_request(params, messages, span)
        first   = @turn_log.empty?
        payload = {
          agent_class:     self.class.name,
          provider:        resolved_provider,
          model:           params[:model],
          turn:            @turn_log.size + 1,
          messages_before: @messages_announced.to_i,
          messages:        messages.drop(@messages_announced.to_i),
          context:         call_context
        }
        payload.merge!(params.slice(*REQUEST_SETTINGS)) if first
        payload[:request_digest] = @request_digest if first
        @messages_announced = messages.size

        ActiveAI::Instrumentation.instrument("agent_request.active_ai", payload, span: span)
      end

      def announce_usage(completed:)
        usage = combined_usage
        return unless usage

        ActiveAI::Instrumentation.instrument("agent_usage.active_ai", {
          agent_class: self.class.name,
          provider:    resolved_provider,
          model:       resolved_model,
          usage:       usage,
          turns:       @turn_usages.to_a.compact.size,
          per_turn:    @turn_usages.to_a.compact,
          completed:   completed,
          context:     call_context
        })
      end

      SUMMED_USAGE_KEYS = %i[input_tokens output_tokens cache_creation_tokens cache_read_tokens reasoning_tokens].freeze

      # Token usage added up over every provider call in the last run (a tool loop makes several), with the
      # stop reason and request id from the final one. #last_usage still reports only the final call.
      def combined_usage
        calls = @turn_usages.to_a.compact
        return nil if calls.empty?

        total = calls.last.dup
        SUMMED_USAGE_KEYS.each do |key|
          values = calls.filter_map { |usage| usage[key] }
          total[key] = values.sum if values.any?
        end
        total
      end

      # start_time and end_time are wall-clock UTC. latency comes from a monotonic clock, so it stays right even
      # if the system clock is adjusted mid-run; the two can differ by a few milliseconds.
      def build_response(text, latency, start_time:, end_time:)
        provider = @last_provider_instance
        fact = ->(name) { provider.public_send(name) if provider.respond_to?(name) }
        finish = fact.(:last_finish_reason) || :other
        data, data_error = parse_structured(text, finish)
        usage = combined_usage

        ActiveAI::Response.new(
          text: text, data: data, data_error: data_error, provider: resolved_provider, requested_model: resolved_model,
          model: fact.(:last_model), finish_reason: finish, raw_finish_reason: fact.(:last_raw_finish_reason),
          refusal: fact.(:last_refusal), usage: usage, turns: @turn_usages.to_a.size, request_id: usage&.dig(:provider_request_id),
          tool_calls: last_tool_call_results, latency: latency.round(3), start_time: start_time, end_time: end_time,
          turn_log: turn_log, run_id: @last_run_id, raw: @raw_turns.to_a,
          usage_complete: usage_complete?, request_digest: @request_digest, idempotency: last_idempotency,
          conditions: call_conditions
        )
      end

      # Every provider call of the run reported its tokens, none of them cut off. false means the usage on the Response may
      # be less than was billed; nil when there was no call to report on.
      def usage_complete?
        usages = @turn_usages.to_a
        usages.any? ? usages.all? { |usage| usage && !usage[:partial] } : nil
      end

      def last_idempotency
        @last_provider_instance.last_idempotency if @last_provider_instance.respond_to?(:last_idempotency)
      end

      # The conditions this run ran under, for a comparison to state: the settings, never a credential.
      def call_conditions
        { effort: resolved_effort&.to_s, max_tokens: resolved_max_tokens, extra_requests: @extra_requests.to_i }
          .merge(@call_in_force&.conditions || {}).compact
      end

      # Only a finished answer is parsed; for a cut-off or refused one the finish reason is the explanation.
      def parse_structured(text, finish)
        return [ nil, nil ] unless self.class._response_schema
        return [ nil, nil ] if %i[truncated refused tool_use].include?(finish)

        parsed = JSON.parse(text)
        parsed.is_a?(Hash) ? [ parsed, nil ] : [ nil, "expected a JSON object, got #{parsed.class.name.downcase}" ]
      rescue JSON::ParserError => error
        [ nil, "the answer was not valid JSON (#{error.message.truncate(80)})" ]
      end

      # Extra provider request parameters for the resolved provider (see .provider_options).
      # Override for options that depend on the instance.
      def request_options
        self.class._provider_options.fetch(resolved_provider, {})
      end

      # A per-call skill may be a Skill class, a plain string, a { content: } hash, or any object
      # responding to id, name and content, the same shapes the class-level macro accepts, plus objects.
      def per_call_skill(skill)
        if skill.respond_to?(:to_definition)
          skill.to_definition(skill_context)
        elsif skill.is_a?(String)
          { name: nil, content: skill }
        elsif skill.is_a?(Hash)
          skill.symbolize_keys
        else
          { id: skill.id, name: skill.name, content: skill.content }
        end
      end

      # Returns the system prompt string. Override to add memory recall, custom
      # prompt assembly, or other app-specific prompt behavior — call super for
      # the base value then prepend or append your additions.
      #
      #   def build_system_prompt
      #     base   = super
      #     memory = recalled_memory_block
      #     [memory, base].select(&:present?).join("\n\n")
      #   end
      def build_system_prompt
        (@system.presence || self.class._system_prompt).to_s
      end

      # Class-level skills whose if:/unless: conditions pass for this call.
      def active_class_skills
        self.class._skills.select do |skill|
          cond = self.class._skill_conditions[skill]
          next true if cond.blank?
          (!cond.key?(:if) || run_skill_condition(cond[:if])) && !(cond.key?(:unless) && run_skill_condition(cond[:unless]))
        end
      end

      def run_skill_condition(cond)
        cond.is_a?(Symbol) ? send(cond) : instance_exec(&cond)
      end

      # Returns the context hash passed to skill definitions that accept context.
      def skill_context
        { message: @message, context: @context }
      end

      # Validates @history for Anthropic's strictly-alternating role contract.
      # Raises ArgumentError on blank roles or consecutive same-role messages.
      # Called from build_params before build_messages.
      def validate_history!
        raw_roles = []
        Array(@history).each_with_index do |msg, i|
          role = msg.role.to_s
          raise ArgumentError,
            "History message at index #{i} has a blank role — every message must have role \"user\" or \"assistant\"" if role.blank?
          raw_roles << role
        end
        raw_roles.each_cons(2) do |prev, curr|
          next unless prev == curr
          raise ArgumentError,
            "Consecutive #{curr.inspect} messages in history violate Anthropic's strictly alternating user/assistant requirement"
        end
      end

      # Subclasses MUST implement. Convert @history (your app's message records)
      # and @message into [{role:, content:}] hashes for the provider.
      def build_messages
        raise NotImplementedError, "#{self.class}#build_messages must be implemented. " \
          "Convert @history (your app's message records) and @message into [{role:, content:}] hashes."
      end

      def execute_tool_calls(tool_calls, &block)
        tool_calls.map { |tool_call| execute_single_tool_call(tool_call, &block) }
      end

      def execute_single_tool_call(tool_call, &block)
        registered_tool = all_tools.find { |candidate| candidate.tool_name == tool_call[:name] }

        # The tool fires tool_call.active_ai itself (Tool::Base); only a name the model
        # invented, with no tool behind it, is reported here.
        call_result = begin
          if registered_tool
            registered_tool.call(**tool_call[:input].transform_keys(&:to_sym))
          else
            ActiveAI::Instrumentation.instrument("tool_call.active_ai", {
              tool_name: tool_call[:name], tool_class: nil, input: tool_call[:input],
              result: "Unknown tool: #{tool_call[:name]}"
            })
            "Unknown tool: #{tool_call[:name]}"
          end
        rescue => tool_error
          Rails.logger.error(
            "ActiveAI: tool #{tool_call[:name]} raised #{tool_error.class}#{": #{tool_error.message}" unless ActiveAI.redact_content?}"
          )
          "Error: #{tool_error.class} — #{tool_error.message}"
        end

        yield({ tool_call: { id: tool_call[:id], name: tool_call[:name], input: tool_call[:input] } })

        @last_tool_call_results << { id: tool_call[:id], name: tool_call[:name], result: call_result }
        { type: "tool_result", tool_use_id: tool_call[:id], content: call_result.to_s }
      end

      # Raises ArgumentError when the resolved tool list contains duplicate names.
      # Called once at the start of every stream invocation, before the first
      # provider call, so the developer gets a clear error rather than a cryptic
      # Anthropic 400/422 at runtime.
      def validate_tool_names!(tools)
        names = tools.map { |t| t[:name] }
        dupes = names.select { |n| names.count(n) > 1 }.uniq
        return if dupes.empty?
        raise ActiveAI::ConfigurationError,
          "#{self.class.name} has duplicate tool names: #{dupes.join(', ')} — " \
          "each tool registered on an agent must have a unique name."
      end

      # ── Instrumentation template methods ──────────────────────────────────────
      # Orchestrator::Base overrides these to fire active_ai.orchestrator.route
      # with an orchestrator-specific payload instead of active_ai.agent.complete.

      def complete_event_name
        "agent_complete.active_ai"
      end

      def caller_type_sym
        :agent
      end

      def build_complete_payload(caller_ctx)
        {
          agent_class: self.class.name,
          provider:    resolved_provider,
          model:       resolved_model,
          caller_type: caller_ctx&.dig(:type),
          caller_name: caller_ctx&.dig(:name)
        }
      end

      def finalize_complete_notification(notif, response)
        notif[:messages]      = @last_sent_messages
        notif[:system_prompt] = @last_system_prompt
        notif[:response]      = response
        notif[:usage]         = last_usage
        notif[:tool_calls]    = last_tool_call_results
      end

      # Loads a prompt file from app/ai/prompts/<name>.md (or .txt).
      # Shorthand for Rails.application.active_ai.prompt(name) inside build_params.
      def prompt(name)
        Rails.application.active_ai.prompt(name)
      end

      def provider_instance
        provider_class.new
      end

      def provider_class
        ActiveAI.provider_class_for(resolved_provider)
      end
    end
  end
end
