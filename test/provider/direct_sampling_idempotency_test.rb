require "test_helper"
require_relative "../support/wire_helper"

# R6 (ActiveAI.generate's arguments), R9 (sampling) and R4 (idempotency), each against the real wire.
class DirectSamplingIdempotencyTest < ActiveSupport::TestCase
  include WireHelper

  MSG = [ { role: "user", content: "hi" } ].freeze

  # ── R6: generate's arguments ──────────────────────────────────────────────
  test "R6 sad: a missing api_key is a Ruby ArgumentError, so a job that forgets it cannot spend the app's key" do
    assert_raises(ArgumentError) { ActiveAI.generate(provider: :anthropic, model: "m", messages: MSG, max_tokens: 5) }
  end

  test "R6 sad: max_tokens :unlimited, nil, 0, a negative and a float are refused before any request" do
    server = serve(anthropic_ok)
    [ :unlimited, nil, 0, -1, 2.5, "16" ].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { generate_via(:anthropic, server, max_tokens: bad) }
    end
    assert_empty server.requests
  end

  test "R6 sad: bad messages are refused before any request" do
    server = serve(anthropic_ok)
    [ [], nil, [ "hi" ], [ { role: "user" } ], [ { role: "user", content: "" } ], [ { role: "user", content: 5 } ],
      [ { role: "system", content: "x" } ], [ { role: "assistant", content: "x" } ], [ { content: "x" } ] ].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { generate_via(:anthropic, server, messages: bad) }
    end
    assert_empty server.requests
  end

  test "R6 sad: an unknown call option, or an unknown provider, is refused before any request" do
    server = serve(anthropic_ok)
    assert_raises(ArgumentError) { generate_via(:anthropic, server, retries: 3) }
    assert_raises(StandardError) { generate_via(:nonesuch, server) }
    assert_empty server.requests
  end

  test "R6 happy: string and symbol keys and roles are both accepted" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server, messages: [ { "role" => "user", "content" => "hi" } ])
    assert_equal "user", server.requests.first.json["messages"].first["role"]
  end

  test "R6 really sad: a model name the provider does not know is the provider's 404, as a ProviderError, not a crash" do
    error = raised { generate_via(:anthropic, serve(anthropic_error(404, "model: nope", "not_found_error")), model: "nope") }
    assert_equal 404, error.status
    refute error.retryable?
  end

  # ── R9: sampling ──────────────────────────────────────────────────────────
  test "R9 happy: OpenAI takes temperature and top_p on a non-reasoning model, and sends them" do
    server = serve(openai_ok)
    generate_via(:openai, server, model: "gpt-4.1", sampling: { temperature: 0.2, top_p: 0.9 })
    body = server.requests.first.json
    assert_equal 0.2, body["temperature"]
    assert_equal 0.9, body["top_p"]
  end

  test "R9 happy: xAI takes temperature, top_p and seed" do
    server = serve(xai_ok)
    generate_via(:xai, server, sampling: { temperature: 0, seed: 7 })
    body = server.requests.first.json
    assert_equal 0, body["temperature"]
    assert_equal 7, body["seed"]
  end

  test "R9 happy: no sampling asked means none on the wire, for every provider" do
    { anthropic: anthropic_ok, openai: openai_ok, xai: xai_ok }.each do |provider, ok|
      server = serve(ok)
      generate_via(provider, server)
      body = server.requests.first.json
      %w[temperature top_p top_k seed].each { |key| refute body.key?(key), "#{provider} sent #{key}" }
    end
  end

  test "R9 sad: Anthropic refuses temperature, top_p and seed before any request, naming the setting" do
    server = serve(anthropic_ok)
    %i[temperature top_p seed].each do |setting|
      error = assert_raises(ActiveAI::ConfigurationError) { generate_via(:anthropic, server, sampling: { setting => 1 }) }
      assert_includes error.message, setting.to_s
    end
    assert_empty server.requests
  end

  test "R9 sad: OpenAI refuses temperature on a reasoning model, before any request" do
    server = serve(openai_ok)
    %w[o3 gpt-5 gpt-5-mini].each do |model|
      assert_raises(ActiveAI::ConfigurationError, model) { generate_via(:openai, server, model: model, sampling: { temperature: 1 }) }
    end
    assert_empty server.requests
  end

  test "R9 sad: OpenAI Responses has no seed, and top_k exists nowhere" do
    server = serve(openai_ok)
    assert_raises(ActiveAI::ConfigurationError) { generate_via(:openai, server, model: "gpt-4.1", sampling: { seed: 1 }) }
    assert_raises(ArgumentError) { generate_via(:xai, server, sampling: { top_k: 1 }) }
    assert_empty server.requests
  end

  test "R9 really sad: nil settings are ignored, and a non-Hash sampling is refused" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server, sampling: { temperature: nil })
    assert_raises(ArgumentError) { generate_via(:anthropic, server, sampling: "hot") }
    assert_raises(ArgumentError) { generate_via(:anthropic, server, sampling: { temperature: "hot" }) }
    assert_raises(ArgumentError) { generate_via(:xai, server, sampling: { temperature: Float::NAN }) }
    assert_raises(ArgumentError) { generate_via(:xai, server, sampling: { seed: 1.5 }) }
  end

  test "R9 happy: the conditions the call ran under include the sampling that was sent" do
    response = generate_via(:xai, serve(xai_ok), sampling: { temperature: 0 })
    assert_equal({ temperature: 0 }, response.conditions[:sampling])
  end

  # Makes ActiveAI.provider_class_for(name) answer with klass for the block.
  def with_provider_class(name, klass)
    original = ActiveAI.method(:provider_class_for)
    ActiveAI.define_singleton_method(:provider_class_for) { |n| n.to_sym == name ? klass : original.call(n) }
    yield
  ensure
    ActiveAI.singleton_class.send(:remove_method, :provider_class_for)
    ActiveAI.define_singleton_method(:provider_class_for, original)
  end

  # An Anthropic provider that declares an idempotency header, as a provider that honors one would.
  def idempotent_anthropic
    Class.new(ActiveAI::Provider::Anthropic) do
      const_set(:IDEMPOTENCY_HEADER, "Idempotency-Key")
      def self.name = "ActiveAI::Provider::Anthropic"
    end
  end

  # ── R4: idempotency ───────────────────────────────────────────────────────
  test "R4 happy: the built-in providers have no idempotency header, so none is sent and the Response says unsupported" do
    { anthropic: anthropic_ok, openai: openai_ok, xai: xai_ok }.each do |provider, ok|
      server = serve(ok)
      response = generate_via(provider, server, idempotency_key: "bill-123")
      assert_equal :unsupported, response.idempotency, provider.to_s
      server.requests.first.headers.each_key { |name| refute_match(/idempot/i, name) }
      refute_includes server.requests.first.body, "bill-123"
    end
  end

  test "R4 happy: no key given means nil, not unsupported" do
    assert_nil generate_via(:anthropic, serve(anthropic_ok)).idempotency
  end

  test "R4 sad: an idempotency key that is blank, too long or not printable ASCII is refused before any request" do
    server = serve(anthropic_ok)
    [ "", " ", "x" * 256, "é", "a\nb", 5 ].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { generate_via(:anthropic, server, idempotency_key: bad) }
    end
    assert_empty server.requests
  end

  test "R4 happy: a provider that declares a header sends the same value on every attempt for the same key" do
    klass = idempotent_anthropic
    with_provider_class(:anthropic, klass) do
      server = serve(anthropic_error(500), anthropic_ok)
      response = generate_via(:anthropic, server, idempotency_key: "bill-123", max_retries: 1)
      assert_equal :sent, response.idempotency
      assert_equal [ "bill-123", "bill-123" ], server.requests.map { |request| request.headers["idempotency-key"] }
    end
  end

  test "R4 happy: with the header sent, a no-response failure is retryable because the retry cannot double-bill" do
    klass = idempotent_anthropic
    with_provider_class(:anthropic, klass) do
      error = raised { generate_via(:anthropic, serve(FakeProviderServer.reset), idempotency_key: "k1") }
      assert_equal :sent_no_response, error.phase
      assert_equal :sent, error.idempotency
      assert error.retryable?
    end
  end

  test "R4 sad: without it the same failure is not retryable" do
    error = raised { generate_via(:anthropic, serve(FakeProviderServer.reset), idempotency_key: "k1") }
    assert_equal :unsupported, error.idempotency
    refute error.retryable?
  end

  test "R4 really sad: the idempotency key is not a secret, but it is never put in a log line or event by accident of redaction" do
    seen = capture_log { generate_via(:anthropic, serve(anthropic_ok), idempotency_key: "bill-123", redact: true) }
    refute_includes seen, "bill-123"
  end
end
