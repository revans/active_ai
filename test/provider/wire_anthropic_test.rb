require "test_helper"
require_relative "../support/wire_helper"

# ActiveAI.generate against a real HTTP server playing Anthropic, through the real SDK and the real socket.
class WireAnthropicTest < ActiveSupport::TestCase
  include WireHelper

  # ── R1: retries and deadlines ─────────────────────────────────────────────
  test "R1 happy: the SDK retries a 500 by itself when nothing says otherwise (this is the hidden request)" do
    server = serve(anthropic_error(500), anthropic_ok)
    response = ActiveAI.generate(provider: :anthropic, model: "claude-haiku-5-5", api_key: WireHelper::KEY, base_url: server.url,
                                 messages: [ { role: "user", content: "hi" } ], max_tokens: 16)
    assert_equal "ok", response.text
    assert_equal 2, server.requests.size
  end

  test "R1 happy: max_retries 0 makes the call exactly one request, and the 500 comes back as the error" do
    server = serve(anthropic_error(500), anthropic_ok)
    error = raised { generate_via(:anthropic, server) }
    assert_equal 500, error.status
    assert_equal 1, server.requests.size
    assert_equal "0", server.requests.first.headers["x-stainless-retry-count"]
  end

  test "R1 happy: max_retries 1 allows exactly one more request" do
    server = serve(anthropic_error(500), anthropic_error(500), anthropic_ok)
    assert_raises(ActiveAI::ProviderError) { generate_via(:anthropic, server, max_retries: 1) }
    assert_equal 2, server.requests.size
  end

  test "R1 happy: the settings the call ran under are on the Response, and never a key" do
    server = serve(anthropic_ok)
    response = generate_via(:anthropic, server, timeout: 12, deadline: 30)
    assert_equal 0, response.conditions[:max_retries]
    assert_equal 12, response.conditions[:timeout]
    assert_equal 30, response.conditions[:deadline]
    assert_equal 16, response.conditions[:max_tokens]
    refute_includes response.as_json.to_s, WireHelper::KEY
  end

  test "R1 happy: the request timeout is sent to the SDK as the timeout this call asked for" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server, timeout: 12)
    assert_equal "12.0", server.requests.first.headers["x-stainless-timeout"]
  end

  test "R1 sad: a server that never answers ends with a timeout error inside the timeout, phase sent_no_response, not retryable" do
    server = serve(FakeProviderServer.hang)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = raised { generate_via(:anthropic, server, timeout: 0.5) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert error.timeout?
    assert_equal :sent_no_response, error.phase
    refute error.retryable?
    refute_kind_of ActiveAI::DeadlineExceeded, error
    assert_operator elapsed, :<, 2.0
    assert_equal 1, server.requests.size
  end

  test "R1 sad: a call past its deadline raises DeadlineExceeded within the deadline plus a small margin" do
    server = serve(FakeProviderServer.hang)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = raised(ActiveAI::DeadlineExceeded) { generate_via(:anthropic, server, deadline: 0.5) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 0.5, error.deadline
    assert_equal :sent_no_response, error.phase
    assert_operator elapsed, :>=, 0.45
    assert_operator elapsed, :<, 1.5
  end

  test "R1 sad: when the request timeout is shorter than the deadline, the timeout error is the plain one" do
    server = serve(FakeProviderServer.hang)
    error = raised { generate_via(:anthropic, server, timeout: 0.3, deadline: 5) }
    refute_kind_of ActiveAI::DeadlineExceeded, error
    assert error.timeout?
  end

  test "R1 really sad: a timeout under max_retries 0 is one request, and the hung connection is not retried behind the caller" do
    server = serve(FakeProviderServer.hang, anthropic_ok)
    raised { generate_via(:anthropic, server, timeout: 0.3) }
    sleep 0.2
    assert_equal 1, server.requests.size
  end

  test "R1 really sad: DeadlineExceeded keeps the original timeout as its cause" do
    server = serve(FakeProviderServer.hang)
    error = raised(ActiveAI::DeadlineExceeded) { generate_via(:anthropic, server, deadline: 0.3) }
    assert_kind_of ActiveAI::ProviderError, error.cause
  end

  # ── R2: retry_after and the request id ────────────────────────────────────
  test "R2 happy: a 429 with Retry-After 7 gives retry_after 7, and the provider's request id is kept" do
    server = serve(anthropic_error(429, "slow down", "rate_limit_error", "Retry-After" => "7", "request-id" => "req_abc123"))
    error = raised { generate_via(:anthropic, server) }
    assert error.rate_limited?
    assert_equal 7, error.retry_after
    assert_equal "req_abc123", error.provider_request_id
    assert error.retryable?
  end

  test "R2 sad: a 429 with no Retry-After gives nil, not a guess" do
    assert_nil raised { generate_via(:anthropic, serve(anthropic_error(429, "slow", "rate_limit_error"))) }.retry_after
  end

  test "R2 sad: a malformed or absurd Retry-After gives nil" do
    [ "soon", "-3", "7 seconds", "999999999" ].each do |value|
      server = serve(anthropic_error(429, "slow", "rate_limit_error", "Retry-After" => value))
      assert_nil raised { generate_via(:anthropic, server) }.retry_after, value
    end
  end

  test "R2 really sad: a request id with a key-shaped value never puts the key in the message" do
    server = serve(anthropic_error(401, "invalid x-api-key: #{WireHelper::KEY}", "authentication_error", "request-id" => "req_1"))
    error = raised { generate_via(:anthropic, server) }
    refute_includes error.message, WireHelper::KEY
    refute_includes error.provider_message.to_s, WireHelper::KEY
  end

  test "R2 happy: an error that is not a 429 has a nil retry_after unless the server sent one" do
    assert_nil raised { generate_via(:anthropic, serve(anthropic_error(500))) }.retry_after
    assert_equal 3, raised { generate_via(:anthropic, serve(anthropic_error(503, "busy", "overloaded_error", "Retry-After" => "3"))) }.retry_after
  end

  # ── R3: was the request sent ──────────────────────────────────────────────
  test "R3 happy: a refused connection never left, so it is not_sent and retryable" do
    error = raised { generate_via(:anthropic, "http://127.0.0.1:#{FakeProviderServer.closed_port}") }
    assert_equal :not_sent, error.phase
    assert error.retryable?
    assert error.network?
    assert_nil error.status
  end

  test "R3 happy: an HTTP error status is responded, and a 4xx is not retryable while a 5xx is" do
    four = raised { generate_via(:anthropic, serve(anthropic_error(400, "bad", "invalid_request_error"))) }
    five = raised { generate_via(:anthropic, serve(anthropic_error(503, "busy", "overloaded_error"))) }
    assert_equal :responded, four.phase
    refute four.retryable?
    assert_equal :responded, five.phase
    assert five.retryable?
  end

  test "R3 sad: a connection reset after the request was read is sent_no_response and not retryable" do
    error = raised { generate_via(:anthropic, serve(FakeProviderServer.reset)) }
    assert_equal :sent_no_response, error.phase
    refute error.retryable?
  end

  test "R3 sad: a read timeout is never not_sent" do
    error = raised { generate_via(:anthropic, serve(FakeProviderServer.hang), timeout: 0.3) }
    refute_equal :not_sent, error.phase
    assert_equal :sent_no_response, error.phase
  end

  test "R3 really sad: a TLS handshake failure never left the machine" do
    server = serve(FakeProviderServer.garbage)
    error = raised { generate_via(:anthropic, "https://127.0.0.1:#{server.port}", timeout: 5) }
    assert_equal :not_sent, error.phase
  end

  test "R3 really sad: a stream that breaks after it began is sent_no_response, not retryable, and keeps the tokens it reported" do
    server = serve(FakeProviderServer.sse(*FakeProviderStreams.anthropic_partial(input: 321), then: :reset))
    error = raised { generate_via(:anthropic, server) }
    assert_equal :sent_no_response, error.phase
    refute error.retryable?
    assert error.usage_known?
    assert_equal 321, error.usage[:input_tokens]
    assert error.usage[:partial]
  end

  test "R3 really sad: a stream that ends cleanly without finishing is an error, not an empty answer" do
    server = serve(FakeProviderServer.sse(*FakeProviderStreams.anthropic_partial))
    assert_raises(StandardError) { generate_via(:anthropic, server) }
  end

  # ── R5: a key for this call ───────────────────────────────────────────────
  test "R5 happy: the request carries the key given for the call, and not the app-wide one" do
    with_app_key("sk-app-wide-0000000000") do
      server = serve(anthropic_ok)
      generate_via(:anthropic, server, api_key: "sk-org-one-0000000000")
      assert_equal "Bearer sk-org-one-0000000000", server.requests.first.headers["authorization"]
    end
  end

  test "R5 happy: api_key :config on purpose uses the app-wide key" do
    with_app_key("sk-app-wide-0000000000") do
      server = serve(anthropic_ok)
      generate_via(:anthropic, server, api_key: :config)
      assert_equal "Bearer sk-app-wide-0000000000", server.requests.first.headers["authorization"]
    end
  end

  test "R5 happy: with_api_key in a block gives an agent's call its key, and the key is gone after the block" do
    server = serve(anthropic_ok)
    agent = Class.new(ApplicationAgent) { provider :anthropic; model "claude-haiku-5-5", max_tokens: 16 }.new(message: "hi")
    ActiveAI.with_call(api_keys: { anthropic: "sk-scoped-0000000000" }, base_url: server.url, max_retries: 0) { agent.generate }
    assert_equal "Bearer sk-scoped-0000000000", server.requests.first.headers["authorization"]
    assert_nil ActiveAI.call_scope
  end

  test "R5 sad: strict_keys with no key for the provider raises before any request, and does not fall back" do
    with_app_key("sk-app-wide-0000000000") do
      server = serve(anthropic_ok)
      error = assert_raises(ActiveAI::ConfigurationError) do
        ActiveAI.with_call(strict_keys: true, base_url: server.url) do
          Class.new(ApplicationAgent) { provider :anthropic; model "claude-haiku-5-5", max_tokens: 16 }.new(message: "hi").generate
        end
      end
      assert_includes error.message, "strict_keys"
      assert_empty server.requests
    end
  end

  test "R5 sad: a blank api_key is refused before any request" do
    server = serve(anthropic_ok)
    [ "", "  ", nil ].each do |blank|
      assert_raises(ArgumentError) { generate_via(:anthropic, server, api_key: blank) }
    end
    assert_empty server.requests
  end

  test "R5 really sad: two threads with two organizations' keys at once each send only their own" do
    server = serve(->(_request) { anthropic_ok })
    keys = { "org-a" => "sk-org-a-AAAAAAAAAAAA", "org-b" => "sk-org-b-BBBBBBBBBBBB" }
    threads = keys.map do |org, key|
      Thread.new do
        6.times { |n| ActiveAI.generate(provider: :anthropic, model: "claude-haiku-5-5", api_key: key, base_url: server.url, max_retries: 0,
                                         messages: [ { role: "user", content: "#{org} #{n}" } ], max_tokens: 16) }
      end
    end
    threads.each(&:join)
    assert_equal 12, server.requests.size
    server.requests.each do |request|
      org = request.json["messages"].first["content"].split.first
      assert_equal "Bearer #{keys.fetch(org)}", request.headers["authorization"], "a request for #{org} carried another organization's key"
    end
  end

  test "R5 really sad: the key appears in no response, event, log line, error message or inspected object, even when the server echoes it" do
    key = "k_live_ECHOED_0123456789"
    echoed = serve(anthropic_error(401, "invalid key #{key} for this organization", "authentication_error"))
    ok_server = serve(anthropic_ok)
    seen = []
    log = capture_log do
      seen = capture_events do
        error = raised { generate_via(:anthropic, echoed, api_key: key) }
        seen_error = [ error.message, error.provider_message.to_s, error.full_message, error.inspect ]
        @error_text = seen_error.join(" ")
        @response = generate_via(:anthropic, ok_server, api_key: key)
      end
    end
    everything = [ @error_text, log, seen.inspect, @response.inspect, @response.as_json.to_s, @response.conditions.to_s ].join("\n")
    refute_includes everything, key
  end

  test "R5 really sad: inspecting the agent or the call options never shows the key" do
    agent = Class.new(ApplicationAgent) { provider :anthropic; model "claude-haiku-5-5" }.new(message: "hi")
    agent.with_call_options(api_key: "sk-inspect-0123456789")
    refute_includes agent.inspect, "sk-inspect"
    refute_includes agent.send(:effective_call_options).inspect, "sk-inspect"
  end

  # ── R6: a plain runtime prompt ────────────────────────────────────────────
  test "R6 happy: the wire body is exactly the model, the system string, the messages and the output ceiling" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server, system: "You grade answers.", messages: [ { role: "user", content: "2+2?" }, { role: "assistant", content: "4" }, { role: "user", content: "again" } ])
    body = server.requests.first.json
    assert_equal %w[max_tokens messages model stream system], body.keys.sort
    assert_equal [ { "type" => "text", "text" => "You grade answers." } ], body["system"]
    assert_equal [ { "role" => "user", "content" => "2+2?" }, { "role" => "assistant", "content" => "4" }, { "role" => "user", "content" => "again" } ], body["messages"]
    assert_equal 16, body["max_tokens"]
  end

  test "R6 happy: effort and provider_options are the only other things that can appear, and only when asked for" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server, effort: :low, provider_options: { metadata: { user_id: "u1" } })
    body = server.requests.first.json
    assert_equal({ "effort" => "low" }, body["output_config"])
    assert_equal({ "user_id" => "u1" }, body["metadata"])
    refute body.key?("tools")
  end

  test "R6 happy: no system string means no system block at all" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server)
    assert_equal [], server.requests.first.json["system"]
  end

  test "R6 happy: it is one request, with no model-list lookup" do
    server = serve(anthropic_ok)
    generate_via(:anthropic, server)
    assert_equal 1, server.requests.size
    assert_equal "/v1/messages", server.requests.first.path
  end

  test "R6 happy: the same request has the same digest in two calls, and a different one when anything it asks differs" do
    one = serve(anthropic_ok, anthropic_ok, anthropic_ok, anthropic_ok)
    a = generate_via(:anthropic, one, system: "S", max_tokens: 16)
    b = generate_via(:anthropic, one, system: "S", max_tokens: 16, max_retries: 0, timeout: 99)
    c = generate_via(:anthropic, one, system: "S2", max_tokens: 16)
    d = generate_via(:anthropic, one, system: "S", max_tokens: 17)
    assert_match(/\Asha256:\h{64}\z/, a.request_digest)
    assert_equal a.request_digest, b.request_digest
    refute_equal a.request_digest, c.request_digest
    refute_equal a.request_digest, d.request_digest
  end

  test "R6 happy: the Response carries the served model and the usage the provider reported" do
    response = generate_via(:anthropic, serve(anthropic_ok(input: 31, output: 9, model: "claude-haiku-5-5-20261201")))
    assert_equal "claude-haiku-5-5-20261201", response.model
    assert_equal "claude-haiku-5-5", response.requested_model
    assert_equal [ 31, 9 ], response.usage.values_at(:input_tokens, :output_tokens)
    assert response.usage_complete
    assert_equal :complete, response.finish_reason
  end

  # ── R8: usage on failure ──────────────────────────────────────────────────
  test "R8 happy: an error answer carries no usage, and that is nil (unknown), not zero" do
    error = raised { generate_via(:anthropic, serve(anthropic_error(400, "bad", "invalid_request_error"))) }
    assert_nil error.usage
    refute error.usage_known?
  end

  test "R8 sad: a stream cut after message_start reports the input tokens it had, marked partial" do
    error = raised { generate_via(:anthropic, serve(FakeProviderServer.sse(*FakeProviderStreams.anthropic_partial(input: 77), then: :reset))) }
    assert_equal 77, error.usage[:input_tokens]
    assert error.usage[:partial]
  end

  test "R8 really sad: a stream cut before anything arrived reports nothing, and that is unknown" do
    error = raised { generate_via(:anthropic, serve(FakeProviderServer.sse(then: :reset))) }
    assert_nil error.usage
  end
end
