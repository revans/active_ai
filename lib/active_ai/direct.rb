module ActiveAI
  # One provider call with exactly what the caller gave and nothing else: the system string, the messages, the model, an
  # output ceiling and optional settings. No prompt file lookup, no memory recall or injection, no skills, no tools, no
  # source files, no temporal context, no orchestration, and one provider request (no tool loop, no model-list lookup).
  #
  # Use it when the text under test is yours and anything the gem added would change what is being measured, and when the
  # caller (a billing ledger, an evaluation) must know what a call did. For an app's own agents use an Agent class.
  # Reach it through ActiveAI.generate.
  class Direct < Agent::Base
    ROLES = %w[user assistant].freeze

    def initialize(provider:, model:, messages:, max_tokens:, system: nil, effort: nil, provider_options: nil)
      @runtime_provider = provider
      @runtime_model    = model
      @system           = system
      @direct_messages  = self.class.check_messages!(messages)
      @max_tokens       = max_tokens
      @effort           = effort
      @provider_options = provider_options
      @source_files     = []
      @skills           = []
      @history          = []
    end

    # { role:, content: } with role "user" or "assistant" and a String (or an Array of content blocks), at least one,
    # the first from the user. Anything else is the caller's mistake and is refused before a request is made.
    def self.check_messages!(messages)
      list = Array(messages)
      raise ArgumentError, "messages must be a non-empty Array of { role:, content: }" if list.empty?

      list.map.with_index do |message, index|
        raise ArgumentError, "message #{index} must be a Hash with :role and :content, got #{message.class}" unless message.respond_to?(:to_h) && !message.is_a?(String)

        hash = message.to_h.transform_keys(&:to_sym)
        role = hash[:role].to_s
        raise ArgumentError, "message #{index} has role #{hash[:role].inspect}; use one of #{ROLES.join(', ')}" unless ROLES.include?(role)
        unless hash[:content].is_a?(String) || hash[:content].is_a?(Array)
          raise ArgumentError, "message #{index} content must be a String (or an Array of content blocks), got #{hash[:content].class}"
        end
        raise ArgumentError, "message #{index} content is empty" if hash[:content].respond_to?(:empty?) && hash[:content].empty?

        { role: role, content: hash[:content] }
      end.tap do |checked|
        raise ArgumentError, "the first message must be from the user" unless checked.first[:role] == "user"
      end
    end

    def resolved_max_tokens = @max_tokens
    def resolved_effort = @effort
    def resolved_model = @runtime_model

    private

    def build_system_prompt = @system.to_s
    def build_messages = @direct_messages
    def request_options = @provider_options
  end

  class << self
    # One model call, exactly as given, answered as a Response. See ActiveAI::Direct for what it leaves out.
    #
    #   response = ActiveAI.generate(
    #     provider: :anthropic, model: "claude-haiku-5-5", api_key: org.anthropic_key,
    #     system: prompt.body, messages: [ { role: "user", content: example.input } ],
    #     max_tokens: 500, max_retries: 0, timeout: 30, deadline: 45, redact: true
    #   )
    #   response.text, response.usage, response.request_digest, response.conditions
    #
    # api_key: is required, so a job that forgets it cannot quietly spend the app's own key. Pass api_key: :config to say
    # on purpose that the app-wide key (api_key_resolver, credentials, ENV) is the one to use.
    #
    # max_tokens: is required and must be an Integer. :unlimited is refused: for Anthropic it costs a second request, to ask
    # the model's limit, and this call is one request.
    #
    # Everything else is an ActiveAI::CallOptions field (max_retries, timeout, deadline, idempotency_key, redact,
    # explain_rejection, sampling, base_url). Failure is an ActiveAI::ProviderError with a phase (see its docs); a call that
    # runs past its deadline raises ActiveAI::DeadlineExceeded.
    def generate(provider:, model:, messages:, max_tokens:, api_key:, system: nil, effort: nil, provider_options: nil, **call_options)
      unless max_tokens.is_a?(Integer) && max_tokens.positive?
        raise ArgumentError, "max_tokens must be a positive Integer, got #{max_tokens.inspect} (:unlimited is refused: it can cost a second request)"
      end
      raise ArgumentError, "model is required" if model.to_s.strip.empty?

      direct = Direct.new(provider: provider, model: model, messages: messages, max_tokens: max_tokens, system: system,
                          effort: effort, provider_options: provider_options)
      if api_key == :config
        direct.with_call_options(**call_options)
      else
        raise ArgumentError, "api_key is blank (pass api_key: :config to use the app-wide key on purpose)" if api_key.to_s.strip.empty?

        direct.with_call_options(api_key: api_key, **call_options)
      end
      direct.generate
    end
  end
end
