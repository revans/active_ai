require "active_support/isolated_execution_state"

module ActiveAI
  # Settings for one call, as opposed to settings for the app: whose key pays for it, how long it may take, whether the SDK
  # may retry it behind the caller's back, whether its content may appear in events and logs.
  #
  #   ActiveAI.with_call(api_keys: { anthropic: org.api_key }, max_retries: 0, deadline: 30) { agent.generate }
  #   agent.with_call_options(api_key: org.api_key, max_retries: 0).generate
  #   ActiveAI.generate(provider: :anthropic, model: "...", api_key: key, ...)   # see ActiveAI::Direct
  #
  # Nothing here is read from config files or ENV, and nothing here is stored: a CallOptions lives as long as the call.
  # Keys are held in ActiveAI::Secret, so printing a CallOptions never shows one.
  #
  # Fields (every one optional; nil means "not set", and a later layer overrides an earlier one):
  #   api_keys          { provider => Secret }  the key this call uses. Wins over api_key_resolver, credentials and ENV.
  #   strict_keys       true: a provider with no key in api_keys raises instead of falling back to the app-wide key
  #   max_retries       Integer: SDK retries on its own. 0 means the call is one request. Default: the SDK's own.
  #   timeout           seconds one request may take (connect, send and wait for the answer)
  #   deadline          seconds the whole call may take, across every provider call it makes
  #   idempotency_key   String sent to a provider that honors one (none does today: see docs/providers.md)
  #   redact            true: no prompt, answer or error text in events, logs or error messages for this call
  #   explain_rejection false: do not send the second request OpenAI's provider sends to read a cut-off error body
  #   sampling          { temperature:, top_p:, seed: } for providers that take them (see docs/providers.md)
  #   base_url          send this call to another host (a gateway, or a test server)
  CallOptions = Data.define(
    :api_keys, :strict_keys, :max_retries, :timeout, :deadline, :idempotency_key, :redact, :explain_rejection, :sampling, :base_url
  ) do
    # Builds one from keyword options. `api_key:` with `provider:` is shorthand for api_keys: { provider => key }.
    def self.build(provider: nil, api_key: nil, **options)
      unknown = options.keys - members
      raise ArgumentError, "unknown call option(s): #{unknown.map(&:inspect).join(', ')} (known: #{members.join(', ')})" if unknown.any?

      keys = Hash(options[:api_keys]).to_h { |name, key| [ name.to_sym, key.is_a?(Secret) ? key : Secret.new(key) ] }
      if api_key
        raise ArgumentError, "api_key: needs a provider to apply to; pass provider: or use api_keys: { provider => key }" unless provider
        keys[provider.to_sym] = api_key.is_a?(Secret) ? api_key : Secret.new(api_key)
      end
      keys.each { |name, key| raise ArgumentError, "the api key for #{name.inspect} is blank" if key.blank? }

      validate!(options)
      new(api_keys: keys.freeze, **members.drop(1).to_h { |field| [ field, options[field] ] })
    end

    def self.validate!(options)
      if options[:max_retries] && !(options[:max_retries].is_a?(Integer) && options[:max_retries] >= 0)
        raise ArgumentError, "max_retries must be an Integer >= 0, got #{options[:max_retries].inspect}"
      end
      %i[timeout deadline].each do |field|
        value = options[field]
        next if value.nil?
        raise ArgumentError, "#{field} must be a positive number of seconds, got #{value.inspect}" unless value.is_a?(Numeric) && value.positive? && value.finite?
      end
      if options[:idempotency_key] && !(options[:idempotency_key].is_a?(String) && options[:idempotency_key].match?(/\A[\x21-\x7e]{1,255}\z/))
        raise ArgumentError, "idempotency_key must be 1 to 255 printable ASCII characters with no spaces"
      end
      if options[:sampling]
        raise ArgumentError, "sampling must be a Hash like { temperature: 0.2 }, got #{options[:sampling].class}" unless options[:sampling].is_a?(Hash)
        bad = options[:sampling].keys.map(&:to_sym) - %i[temperature top_p seed]
        raise ArgumentError, "unknown sampling setting(s): #{bad.map(&:inspect).join(', ')} (known: temperature, top_p, seed)" if bad.any?

        options[:sampling].each do |name, value|
          next if value.nil?

          ok = name.to_sym == :seed ? value.is_a?(Integer) : (value.is_a?(Numeric) && value.to_f.finite?)
          raise ArgumentError, "sampling #{name} must be #{name.to_sym == :seed ? 'an Integer' : 'a finite number'}, got #{value.inspect}" unless ok
        end
      end
    end
    private_class_method :validate!

    def self.empty = build

    # This layer over an earlier one: every field set here wins; api_keys and sampling merge by name.
    def merge(other)
      return self unless other

      with(**members.to_h { |field|
        value = other.public_send(field)
        mine  = public_send(field)
        merged = case field
        when :api_keys then mine.merge(value)
        when :sampling then (mine || {}).merge(value || {}).presence
        else value.nil? ? mine : value
        end
        [ field, merged ]
      })
    end

    def key_for(provider) = api_keys[provider.to_sym]
    def redact? = redact == true
    def explain_rejection? = explain_rejection != false

    # Everything but the keys, for reporting on a Response. Never has a credential in it.
    def conditions
      { max_retries: max_retries, timeout: timeout, deadline: deadline, sampling: sampling, base_url: base_url,
        idempotency_key_given: !idempotency_key.nil?, explain_rejection: explain_rejection?, redact: redact? }.compact
    end

    def inspect = "#<ActiveAI::CallOptions #{conditions.inspect} api_keys=#{api_keys.keys.inspect}>"
    alias_method :to_s, :inspect
  end

  SCOPE_KEY  = :active_ai_call_scope
  REDACT_KEY = :active_ai_redact_scope

  class << self
    # The call settings in force on this thread or fiber: those of the enclosing with_call blocks, or nil.
    def call_scope = ActiveSupport::IsolatedExecutionState[SCOPE_KEY]

    # Runs the block with these settings for every ActiveAI call made inside it, on this thread or fiber (a new Thread
    # starts without them: pass them again inside it). Blocks nest; an inner one overrides an outer one field by field.
    def with_call(**options)
      layer = CallOptions.build(**options)
      previous = call_scope
      ActiveSupport::IsolatedExecutionState[SCOPE_KEY] = previous ? previous.merge(layer) : layer
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[SCOPE_KEY] = previous
    end

    # The key for each provider named, for the calls inside the block. Wins over api_key_resolver, credentials and ENV.
    #   ActiveAI.with_api_key(anthropic: org.anthropic_key) { agent.generate }
    #   ActiveAI.with_api_key(provider => key, strict_keys: true) { ... }   # no fallback to the app-wide key
    def with_api_key(keys = nil, strict_keys: nil, **by_provider, &block)
      with_call(api_keys: (keys || {}).merge(by_provider), strict_keys: strict_keys, &block)
    end

    # No prompt, answer or error text in events, logs or error messages. Off by default. `ActiveAI.redact_content = true`
    # for everything, `ActiveAI.redacting_content { ... }` for a block (this thread or fiber), or redact: true on one call.
    attr_writer :redact_content

    def redact_content?
      scoped = ActiveSupport::IsolatedExecutionState[REDACT_KEY]
      scoped.nil? ? !!@redact_content : scoped
    end

    def redacting_content(on = true)
      previous = ActiveSupport::IsolatedExecutionState[REDACT_KEY]
      ActiveSupport::IsolatedExecutionState[REDACT_KEY] = on
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[REDACT_KEY] = previous
    end
  end
end
