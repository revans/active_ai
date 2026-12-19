require File.expand_path("fake_provider_server", __dir__)

# Shared setup for tests that send a real request to a FakeProviderServer.
module WireHelper
  KEY = "sk-test-wire-0123456789abcdef".freeze

  def teardown
    (@servers || []).each(&:close)
    super
  end

  # Runs the block with an app-wide key (what api_key_resolver gives), then puts the resolver back.
  def with_app_key(key)
    previous = ActiveAI.config.api_key_resolver
    ActiveAI.config.api_key_resolver = ->(_provider) { key }
    yield
  ensure
    ActiveAI.config.api_key_resolver = previous
  end

  # Starts a fake provider playing the given script. Closed after the test.
  def serve(*script)
    FakeProviderServer.new(*script).tap { |server| (@servers ||= []) << server }
  end

  def anthropic_ok(**options) = FakeProviderServer.sse(*FakeProviderStreams.anthropic_events(**options))
  def openai_ok(**options)    = FakeProviderServer.sse(*FakeProviderStreams.openai_responses(**options))
  def xai_ok(**options)       = FakeProviderServer.sse(*FakeProviderStreams.chat_completions(**options))

  def anthropic_error(status, message = "boom", type = "api_error", headers = {})
    FakeProviderServer.json(status, { type: "error", error: { type: type, message: message } }, headers)
  end

  def openai_error(status, message = "boom", type = "server_error", headers = {})
    FakeProviderServer.json(status, { error: { message: message, type: type, code: nil, param: nil } }, headers)
  end

  MODELS = { anthropic: "claude-haiku-5-5", openai: "gpt-5.5", xai: "grok-3" }.freeze

  # ActiveAI.generate against a server, with one-request defaults. Pass overrides to change anything.
  def generate_via(provider, server, **overrides)
    ActiveAI.generate(
      provider: provider, model: MODELS.fetch(provider), api_key: KEY, base_url: server.respond_to?(:url) ? server.url : server,
      messages: [ { role: "user", content: "hello" } ], max_tokens: 16, max_retries: 0, **overrides
    )
  end

  # The error a block raises, or a failed assertion when it raises nothing.
  def raised(error_class = ActiveAI::ProviderError)
    yield
    flunk "expected #{error_class} to be raised"
  rescue error_class => error
    error
  end

  # Every event ActiveSupport fires under *.active_ai while the block runs, as [name, payload] pairs.
  def capture_events
    events = []
    subscriber = ActiveSupport::Notifications.subscribe(/\.active_ai\z/) { |name, _s, _f, _id, payload| events << [ name, payload ] }
    yield
    events
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  # Everything written to Rails.logger while the block runs, as one String.
  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    logger.level = Logger::DEBUG
    previous = Rails.logger
    Rails.logger = logger
    ActiveSupport::LogSubscriber.logger = logger
    yield
    io.string
  ensure
    Rails.logger = previous
    ActiveSupport::LogSubscriber.logger = previous
  end
end
