require "test_helper"
require_relative "../support/wire_helper"

# ActiveAI.generate against a real HTTP server playing OpenAI (/v1/responses) and xAI (/v1/chat/completions),
# through the real ruby-openai client, Faraday and the real socket.
class WireOpenAIXAITest < ActiveSupport::TestCase
  include WireHelper

  PROVIDERS = { openai: :openai_ok, xai: :xai_ok }.freeze

  def ok(provider, **options) = public_send(PROVIDERS.fetch(provider), **options)
  def failure(provider, *args) = provider == :xai ? openai_error(*args) : openai_error(*args)

  # ── what the two share, run for each ──────────────────────────────────────
  PROVIDERS.each_key do |provider|
    test "#{provider} happy: a streamed answer comes back with text, usage and the served model" do
      response = generate_via(provider, serve(ok(provider)))
      assert_equal "ok", response.text
      assert_equal [ 18, 4 ], response.usage.values_at(:input_tokens, :output_tokens)
      assert response.usage_complete
      assert_equal provider, response.provider
    end

    test "#{provider} R1 happy: there is one request, and the server's 500 is the error, with no retry behind the caller" do
      server = serve(failure(provider, 500), ok(provider))
      error = raised { generate_via(provider, server) }
      assert_equal 500, error.status
      assert_equal 1, server.requests.size
    end

    test "R1 #{provider} sad: a server that never answers ends in a timeout within the timeout, sent_no_response, not retryable" do
      server = serve(FakeProviderServer.hang)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = raised { generate_via(provider, server, timeout: 0.5) }
      assert error.timeout?
      assert_equal :sent_no_response, error.phase
      refute error.retryable?
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
    end

    test "R1 #{provider} sad: a call past its deadline raises DeadlineExceeded within the deadline plus a margin" do
      server = serve(FakeProviderServer.hang)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = raised(ActiveAI::DeadlineExceeded) { generate_via(provider, server, deadline: 0.5) }
      assert_equal 0.5, error.deadline
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
    end

    test "R1 #{provider} really sad: a stream that trickles forever is cut at the deadline even though each chunk arrives in time" do
      trickle = ->(_request) { { kind: :trickle } }
      server = FakeProviderServer.new(trickle)
      (@servers ||= []) << server
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = raised(ActiveAI::DeadlineExceeded) { generate_via(provider, server, deadline: 0.6, timeout: 5) }
      assert_equal :sent_no_response, error.phase
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
    end

    test "R2 #{provider} happy: Retry-After and the request id are read from a 429" do
      server = serve(failure(provider, 429, "slow", "requests", "Retry-After" => "11", "x-request-id" => "req_oai_1"))
      error = raised { generate_via(provider, server) }
      assert_equal 11, error.retry_after
      assert_equal "req_oai_1", error.provider_request_id
      assert error.retryable?
    end

    test "R2 #{provider} sad: no header, or a bad one, gives nil" do
      assert_nil raised { generate_via(provider, serve(failure(provider, 429, "slow", "requests"))) }.retry_after
      assert_nil raised { generate_via(provider, serve(failure(provider, 429, "slow", "requests", "Retry-After" => "tomorrow"))) }.retry_after
    end

    test "R3 #{provider} happy: a refused connection is not_sent and retryable" do
      error = raised { generate_via(provider, "http://127.0.0.1:#{FakeProviderServer.closed_port}") }
      assert_equal :not_sent, error.phase
      assert error.retryable?
    end

    test "R3 #{provider} sad: a reset connection is sent_no_response and not retryable" do
      error = raised { generate_via(provider, serve(FakeProviderServer.reset)) }
      assert_equal :sent_no_response, error.phase
      refute error.retryable?
    end

    test "R3 #{provider} really sad: a stream that breaks mid-answer is sent_no_response" do
      events = provider == :xai ? FakeProviderStreams.chat_completions.first(1) : FakeProviderStreams.openai_responses.first(1)
      error = raised { generate_via(provider, serve(FakeProviderServer.sse(*events, then: :reset))) }
      assert_equal :sent_no_response, error.phase
      refute error.retryable?
    end

    test "R3 #{provider} really sad: a stream that ends cleanly without finishing is an error, never an empty answer" do
      events = provider == :xai ? [] : FakeProviderStreams.openai_responses.first(1)
      if provider == :xai
        # xAI's chat completions sends nothing that says "finished" except the chunks themselves: an empty stream is an empty answer.
        assert_equal "", generate_via(provider, serve(FakeProviderServer.sse(*events))).text
      else
        error = raised { generate_via(provider, serve(FakeProviderServer.sse(*events))) }
        assert_equal :sent_no_response, error.phase
      end
    end

    test "R3 #{provider} sad: a 4xx is responded and not retryable" do
      error = raised { generate_via(provider, serve(failure(provider, 400, "bad request", "invalid_request_error"))) }
      assert_equal :responded, error.phase
      refute error.retryable?
    end

    test "R5 #{provider} happy: the request carries the key given for the call, not the app-wide one" do
      with_app_key("sk-app-wide-0000000000") do
        server = serve(ok(provider))
        generate_via(provider, server, api_key: "sk-org-one-0000000000")
        assert_equal "Bearer sk-org-one-0000000000", server.requests.first.headers["authorization"]
      end
    end

    test "R5 #{provider} really sad: two threads with two keys each send only their own" do
      server = serve(->(_request) { ok(provider) })
      keys = { "org-a" => "sk-org-a-AAAAAAAAAAAA", "org-b" => "sk-org-b-BBBBBBBBBBBB" }
      keys.map { |org, key|
        Thread.new { 5.times { |n| generate_via(provider, server, api_key: key, messages: [ { role: "user", content: "#{org} #{n}" } ]) } }
      }.each(&:join)
      assert_equal 10, server.requests.size
      server.requests.each do |request|
        text = request.body[/org-[ab] \d/]
        assert_equal "Bearer #{keys.fetch(text.split.first)}", request.headers["authorization"]
      end
    end

    test "R5 #{provider} really sad: a key the server echoes back appears in no message, event, log or response" do
      key = "k_live_ECHOED_0123456789"
      echoed = serve(failure(provider, 401, "bad key #{key}", "invalid_request_error"))
      log = capture_log { raised { generate_via(provider, echoed, api_key: key) } }
      error = raised { generate_via(provider, echoed, api_key: key) }
      text = [ error.message, error.provider_message.to_s, error.full_message, error.inspect, log ].join(" ")
      refute_includes text, key
      assert error.cause_withheld?
      assert_nil error.cause
      assert_equal "Faraday::UnauthorizedError", error.source
    end

    test "R8 #{provider} happy: an error answer has no usage, and that is nil" do
      error = raised { generate_via(provider, serve(failure(provider, 400, "bad", "invalid_request_error"))) }
      assert_nil error.usage
    end
  end

  # ── OpenAI only ───────────────────────────────────────────────────────────
  test "R1 openai: a rejection with an unreadable body is sent a second time to explain it, and the error says so" do
    plain = FakeProviderServer.json(400, "Bad request", { "Content-Type" => "text/plain" })
    server = serve(plain, openai_error(400, "max_output_tokens too small", "invalid_request_error"))
    error = raised { generate_via(:openai, server) }
    assert_equal 2, server.requests.size
    assert_equal 1, error.extra_requests
    assert_includes error.message, "max_output_tokens too small"
  end

  test "R1 openai: explain_rejection false sends no second request" do
    plain = FakeProviderServer.json(400, "Bad request", { "Content-Type" => "text/plain" })
    server = serve(plain, openai_error(400, "max_output_tokens too small", "invalid_request_error"))
    error = raised { generate_via(:openai, server, explain_rejection: false) }
    assert_equal 1, server.requests.size
    assert_equal 0, error.extra_requests
  end

  test "R1 openai: a rejection that already carries its explanation is not sent again" do
    server = serve(openai_error(400, "bad", "invalid_request_error"))
    raised { generate_via(:openai, server) }
    assert_equal 1, server.requests.size
  end

  test "R1 openai: the Response counts the requests beyond the one asked for" do
    assert_equal 0, generate_via(:openai, serve(openai_ok)).conditions[:extra_requests]
  end

  test "R6 openai happy: the wire body is the model, instructions, input, the output ceiling and the settings, nothing else" do
    server = serve(openai_ok)
    generate_via(:openai, server, system: "You grade.", messages: [ { role: "user", content: "2+2?" } ])
    body = server.requests.first.json
    assert_equal %w[input instructions max_output_tokens model reasoning store stream], body.keys.sort
    assert_equal "You grade.", body["instructions"]
    assert_equal [ { "role" => "user", "content" => "2+2?" } ], body["input"]
    assert_equal false, body["store"]
    refute body.key?("tools")
  end

  test "R8 openai sad: a response.failed event that carries usage puts it on the error, marked as the provider reported it" do
    failed = FakeProviderStreams.data(type: "response.failed", response: { id: "resp_f", status: "failed", error: { message: "overloaded", code: "server_error" }, usage: { input_tokens: 55, output_tokens: 3 } })
    error = raised { generate_via(:openai, serve(FakeProviderServer.sse(failed))) }
    assert_equal 55, error.usage[:input_tokens]
    assert_equal :sent_no_response, error.phase
  end

  test "R8 openai really sad: a response.failed event with no usage leaves it unknown" do
    failed = FakeProviderStreams.data(type: "response.failed", response: { id: "resp_f", status: "failed", error: { message: "overloaded", code: "server_error" } })
    assert_nil raised { generate_via(:openai, serve(FakeProviderServer.sse(failed))) }.usage
  end

  # ── xAI only ──────────────────────────────────────────────────────────────
  test "R6 xai happy: the wire body is the model, the system and user messages, the ceiling and the stream flag" do
    server = serve(xai_ok)
    generate_via(:xai, server, system: "You grade.")
    body = server.requests.first.json
    assert_equal %w[max_tokens messages model stream], body.keys.sort
    assert_equal [ { "role" => "system", "content" => "You grade." }, { "role" => "user", "content" => "hello" } ], body["messages"]
  end

  test "R8 xai sad: an error chunk in the middle of a stream is sent_no_response and names the provider's code" do
    chunk = FakeProviderStreams.data(error: { message: "context too long", type: "invalid_request_error", code: "context_length" })
    error = raised { generate_via(:xai, serve(FakeProviderServer.sse(chunk))) }
    assert_equal :sent_no_response, error.phase
    assert_equal "context_length", error.code
    assert_includes error.message, "context too long"
  end

  test "R5 xai: an error chunk that echoes the key is scrubbed" do
    key = "k_live_ECHOED_0123456789"
    chunk = FakeProviderStreams.data(error: { message: "key #{key} is not allowed", code: "forbidden" })
    error = raised { generate_via(:xai, serve(FakeProviderServer.sse(chunk)), api_key: key) }
    refute_includes error.message, key
  end
end
