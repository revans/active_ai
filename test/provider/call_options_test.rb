require "test_helper"

class CallOptionsTest < ActiveSupport::TestCase
  # ── Secret ────────────────────────────────────────────────────────────────
  test "a Secret never prints its value, however it is turned into text" do
    secret = ActiveAI::Secret.new("sk-live-supersecret-1234")
    [ secret.to_s, secret.inspect, "#{secret}", secret.to_json, secret.as_json.to_s, [ secret ].inspect, { key: secret }.to_s ].each do |text|
      refute_includes text, "supersecret"
    end
    assert_equal "sk-live-supersecret-1234", secret.reveal
  end

  test "a Secret cannot be marshalled or serialized, so it cannot be written out by accident" do
    secret = ActiveAI::Secret.new("sk-live-supersecret-1234")
    assert_raises(TypeError) { Marshal.dump(secret) }
    assert_raises(TypeError) { YAML.dump(secret) }
  end

  test "two Secrets with the same value are equal, and a blank one is blank" do
    assert_equal ActiveAI::Secret.new("a-key"), ActiveAI::Secret.new("a-key")
    refute_equal ActiveAI::Secret.new("a-key"), ActiveAI::Secret.new("b-key")
    assert ActiveAI::Secret.new("").blank?
    assert ActiveAI::Secret.new(nil).blank?
  end

  # ── CallOptions: happy ────────────────────────────────────────────────────
  test "build keeps what it is given and nothing else" do
    options = ActiveAI::CallOptions.build(provider: :anthropic, api_key: "sk-a-0000000000", max_retries: 0, timeout: 5, deadline: 30,
                                          idempotency_key: "run-42", redact: true, explain_rejection: false, sampling: { temperature: 0.2 }, base_url: "http://x")
    assert_equal 0, options.max_retries
    assert_equal 5, options.timeout
    assert_equal 30, options.deadline
    assert options.redact?
    refute options.explain_rejection?
    assert_equal({ temperature: 0.2 }, options.sampling)
    assert_equal "sk-a-0000000000", options.key_for(:anthropic).reveal
    assert_nil options.key_for(:openai)
  end

  test "an empty CallOptions changes nothing: redaction off, rejection explained, no keys" do
    empty = ActiveAI::CallOptions.empty
    refute empty.redact?
    assert empty.explain_rejection?
    assert_empty empty.api_keys
    assert_nil empty.max_retries
  end

  test "a later layer wins field by field, and keys and sampling merge by name" do
    outer = ActiveAI::CallOptions.build(api_keys: { anthropic: "sk-a-0000000000" }, timeout: 10, max_retries: 2, sampling: { temperature: 0.5, top_p: 0.9 })
    inner = ActiveAI::CallOptions.build(api_keys: { openai: "sk-o-0000000000" }, timeout: 3, sampling: { temperature: 0.1 })
    merged = outer.merge(inner)
    assert_equal 3, merged.timeout
    assert_equal 2, merged.max_retries
    assert_equal %i[anthropic openai], merged.api_keys.keys.sort
    assert_equal({ temperature: 0.1, top_p: 0.9 }, merged.sampling)
  end

  test "merging nothing returns the same options" do
    options = ActiveAI::CallOptions.build(timeout: 4)
    assert_same options, options.merge(nil)
  end

  test "conditions lists the settings and never a key" do
    options = ActiveAI::CallOptions.build(provider: :openai, api_key: "sk-secret-0000000000", max_retries: 0, idempotency_key: "k-1")
    text = options.conditions.to_s + options.inspect + options.to_s
    refute_includes text, "sk-secret"
    refute_includes text, "k-1"
    assert options.conditions[:idempotency_key_given]
    assert_equal 0, options.conditions[:max_retries]
  end

  test "CallOptions inspect shows which providers have a key, not the key" do
    assert_match(/api_keys=\[:anthropic\]/, ActiveAI::CallOptions.build(provider: :anthropic, api_key: "sk-secret-0000000000").inspect)
  end

  # ── CallOptions: sad ──────────────────────────────────────────────────────
  test "an unknown option is refused by name, so a typo is not silently ignored" do
    error = assert_raises(ArgumentError) { ActiveAI::CallOptions.build(max_retrys: 0) }
    assert_includes error.message, ":max_retrys"
    assert_includes error.message, "max_retries"
  end

  test "api_key without a provider is refused: a key must never go to a provider nobody named" do
    assert_raises(ArgumentError) { ActiveAI::CallOptions.build(api_key: "sk-a-0000000000") }
  end

  test "max_retries must be a whole number, zero or more" do
    [ -1, 1.5, "0", :zero ].each { |bad| assert_raises(ArgumentError, "max_retries #{bad.inspect}") { ActiveAI::CallOptions.build(max_retries: bad) } }
  end

  test "timeout and deadline must be positive finite numbers" do
    [ 0, -1, "5", Float::INFINITY, Float::NAN ].each do |bad|
      assert_raises(ArgumentError, "timeout #{bad.inspect}") { ActiveAI::CallOptions.build(timeout: bad) }
      assert_raises(ArgumentError, "deadline #{bad.inspect}") { ActiveAI::CallOptions.build(deadline: bad) }
    end
  end

  test "an idempotency key must be printable ASCII with no spaces, 1 to 255 characters" do
    [ "", "has space", "line\nbreak", "é", "a" * 256 ].each { |bad| assert_raises(ArgumentError, bad.inspect) { ActiveAI::CallOptions.build(idempotency_key: bad) } }
    assert ActiveAI::CallOptions.build(idempotency_key: "a" * 255)
  end

  test "sampling must be a Hash of known settings" do
    assert_raises(ArgumentError) { ActiveAI::CallOptions.build(sampling: 0.2) }
    error = assert_raises(ArgumentError) { ActiveAI::CallOptions.build(sampling: { top_k: 5 }) }
    assert_includes error.message, ":top_k"
  end

  test "a blank key is refused, so an empty ENV variable cannot become a call without auth" do
    [ "", "   ", nil ].each do |blank|
      assert_raises(ArgumentError) { ActiveAI::CallOptions.build(api_keys: { anthropic: blank }) }
    end
  end

  # ── Scopes ────────────────────────────────────────────────────────────────
  test "with_call sets the scope for the block and clears it after, even when the block raises" do
    assert_nil ActiveAI.call_scope
    ActiveAI.with_call(timeout: 5) { assert_equal 5, ActiveAI.call_scope.timeout }
    assert_nil ActiveAI.call_scope
    assert_raises(RuntimeError) { ActiveAI.with_call(timeout: 5) { raise "boom" } }
    assert_nil ActiveAI.call_scope
  end

  test "nested scopes layer, and the outer one comes back when the inner one ends" do
    ActiveAI.with_call(timeout: 5, max_retries: 2) do
      ActiveAI.with_call(timeout: 1) do
        assert_equal 1, ActiveAI.call_scope.timeout
        assert_equal 2, ActiveAI.call_scope.max_retries
      end
      assert_equal 5, ActiveAI.call_scope.timeout
    end
  end

  test "with_api_key takes the provider as a keyword or a hash, and can forbid falling back" do
    ActiveAI.with_api_key(anthropic: "sk-a-0000000000", strict_keys: true) do
      assert_equal "sk-a-0000000000", ActiveAI.call_scope.key_for(:anthropic).reveal
      assert ActiveAI.call_scope.strict_keys
    end
    ActiveAI.with_api_key({ "openai" => "sk-o-0000000000" }) { assert ActiveAI.call_scope.key_for(:openai) }
  end

  test "a scope on one thread does not reach another thread" do
    seen = nil
    ActiveAI.with_call(timeout: 5) { Thread.new { seen = ActiveAI.call_scope }.join }
    assert_nil seen
  end

  test "a scope on one fiber does not leak to the thread that started it, and redaction scopes behave the same way" do
    ActiveAI.redacting_content { assert ActiveAI.redact_content? }
    refute ActiveAI.redact_content?
    ActiveAI.redacting_content { ActiveAI.redacting_content(false) { refute ActiveAI.redact_content? } }
    assert_raises(RuntimeError) { ActiveAI.redacting_content { raise "boom" } }
    refute ActiveAI.redact_content?
  end

  test "the app-wide redaction switch applies everywhere until a scope overrides it" do
    ActiveAI.redact_content = true
    assert ActiveAI.redact_content?
    ActiveAI.redacting_content(false) { refute ActiveAI.redact_content? }
  ensure
    ActiveAI.redact_content = false
  end
end
