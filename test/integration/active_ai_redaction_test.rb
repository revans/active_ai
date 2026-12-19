require "test_helper"
require_relative "../support/wire_helper"

# R7: with content redaction on, no prompt, answer or error text reaches an event, a log line or an error message. The
# marker strings below stand for a customer's example input and a model's answer; each test looks for them everywhere.
class ActiveAIRedactionTest < ActiveSupport::TestCase
  include WireHelper
  include ActiveAI::TestHelper

  PROMPT_MARKER = "PROMPT-MARKER-7f3a".freeze
  INPUT_MARKER  = "INPUT-MARKER-91c2".freeze
  ANSWER_MARKER = "ANSWER-MARKER-5d10".freeze

  def run_call(server, **overrides)
    generate_via(:anthropic, server, system: "Grade this. #{PROMPT_MARKER}", messages: [ { role: "user", content: "Student wrote: #{INPUT_MARKER}" } ], **overrides)
  end

  def everything_seen
    @events = []
    @log = capture_log { @events = capture_events { yield } }
    [ @events.inspect, @log ].join("\n")
  end

  # ── happy ─────────────────────────────────────────────────────────────────
  test "baseline: without redaction the events do carry the prompt and the answer, so the tests below can see a leak" do
    seen = everything_seen { run_call(serve(anthropic_ok(text: ANSWER_MARKER))) }
    assert_includes seen, PROMPT_MARKER
    assert_includes seen, INPUT_MARKER
    assert_includes seen, ANSWER_MARKER
  end

  test "redact true on one call keeps the prompt, the input and the answer out of every event and log line" do
    seen = everything_seen { run_call(serve(anthropic_ok(text: ANSWER_MARKER)), redact: true) }
    [ PROMPT_MARKER, INPUT_MARKER, ANSWER_MARKER ].each { |marker| refute_includes seen, marker }
    refute_empty @events
  end

  test "redacted events keep the ids, timings, usage, model, finish reason and status" do
    run = nil
    everything_seen { run = run_call(serve(anthropic_ok(text: ANSWER_MARKER, input: 21, output: 8)), redact: true) }
    turn = @events.find { |name, _| name == "agent_turn.active_ai" }.last
    assert turn[:run_id].present?
    assert turn[:span_id].present?
    assert_equal run.run_id, turn[:run_id]
    assert_equal 21, turn[:usage][:input_tokens]
    assert_equal "claude-haiku-5-5", turn[:model]
    assert_equal "end_turn", turn[:finish_reason]
    assert_equal true, turn[:final]
    assert_equal ANSWER_MARKER.length, turn[:text_length]
    assert_equal true, turn[:redacted]
    request = @events.find { |name, _| name == "agent_request.active_ai" }.last
    assert_equal 1, request[:messages_count]
    assert_equal run.request_digest, request[:request_digest]
    complete = @events.find { |name, _| name == "agent_complete.active_ai" }.last
    assert_equal 21, complete[:usage][:input_tokens]
    refute complete.key?(:response)
    refute complete.key?(:system_prompt)
  end

  test "the Response itself still carries the answer: it is the caller's, not an event" do
    assert_equal ANSWER_MARKER, run_call(serve(anthropic_ok(text: ANSWER_MARKER)), redact: true).text
  end

  test "redacting_content around a block does the same for agents that were not told" do
    seen = everything_seen { ActiveAI.redacting_content { run_call(serve(anthropic_ok(text: ANSWER_MARKER))) } }
    [ PROMPT_MARKER, INPUT_MARKER, ANSWER_MARKER ].each { |marker| refute_includes seen, marker }
  end

  test "the app-wide switch redacts everything until it is turned off" do
    ActiveAI.redact_content = true
    seen = everything_seen { run_call(serve(anthropic_ok(text: ANSWER_MARKER))) }
    refute_includes seen, ANSWER_MARKER
  ensure
    ActiveAI.redact_content = false
  end

  test "the conditions say the call was redacted" do
    assert run_call(serve(anthropic_ok), redact: true).conditions[:redact]
    refute run_call(serve(anthropic_ok)).conditions[:redact]
  end

  # ── sad: failures ─────────────────────────────────────────────────────────
  test "a provider that quotes the prompt back in a 400 does not put it in the error, the events or the log" do
    echo = "invalid content: Student wrote: #{INPUT_MARKER} and system #{PROMPT_MARKER}"
    server = serve(anthropic_error(400, echo, "invalid_request_error"))
    error = nil
    seen = everything_seen { error = raised { run_call(server, redact: true) } }
    text = [ error.message, error.provider_message.to_s, error.full_message, error.inspect, seen ].join("\n")
    [ PROMPT_MARKER, INPUT_MARKER ].each { |marker| refute_includes text, marker }
    assert error.redacted?
    assert_nil error.provider_message
    assert_nil error.cause
    assert_equal 400, error.status
    assert_equal "invalid_request_error", error.type
  end

  test "without redaction the same 400 does carry the provider's words, so redaction is what removed them" do
    server = serve(anthropic_error(400, "quoted #{INPUT_MARKER}", "invalid_request_error"))
    assert_includes raised { run_call(server) }.message, INPUT_MARKER
  end

  test "the agent_turn error and the exception ActiveSupport adds are cut to a class name" do
    server = serve(anthropic_error(400, "quoted #{INPUT_MARKER}", "invalid_request_error"))
    everything_seen { raised { run_call(server, redact: true) } }
    turn = @events.find { |name, _| name == "agent_turn.active_ai" }.last
    assert_equal "ActiveAI::ProviderError", turn[:error]
    @events.each { |_, payload| refute payload.key?(:exception_object) }
    assert(@events.any? { |_, payload| payload[:exception] == [ "ActiveAI::ProviderError" ] })
  end

  test "a network failure under redaction says what happened without the SDK's text" do
    error = raised { run_call("http://127.0.0.1:#{FakeProviderServer.closed_port}", redact: true) }
    assert_equal :not_sent, error.phase
    assert_match(/connection failed/, error.message)
    refute_match(/127\.0\.0\.1/, error.message)
  end

  test "a timeout under redaction is still named a timeout, and keeps its phase" do
    error = raised { run_call(serve(FakeProviderServer.hang), redact: true, timeout: 0.3) }
    assert error.timeout?
    assert_match(/timed out/, error.message)
    assert_equal :sent_no_response, error.phase
  end

  test "a stream that breaks under redaction keeps its partial usage, and the text it had said stays out of the events" do
    server = serve(FakeProviderServer.sse(*FakeProviderStreams.anthropic_partial(text: ANSWER_MARKER, input: 44), then: :reset))
    error = nil
    seen = everything_seen { error = raised { run_call(server, redact: true) } }
    refute_includes seen, ANSWER_MARKER
    assert_equal 44, error.usage[:input_tokens]
  end

  test "OpenAI's second request to explain a rejection is not made under redaction: it exists to read the provider's text" do
    plain = FakeProviderServer.json(400, "Bad request #{INPUT_MARKER}", { "Content-Type" => "text/plain" })
    server = serve(plain, openai_error(400, "explained", "invalid_request_error"))
    error = raised { generate_via(:openai, server, redact: true) }
    assert_equal 1, server.requests.size
    assert_equal 0, error.extra_requests
  end

  # ── really sad: tools, logs and the unknown ───────────────────────────────
  test "a tool's input and result stay out of the events, and a tool that raises logs only its class" do
    secret_tool = Class.new(ApplicationTool) do
      tool_name "grade_lookup"
      description "Looks up a grade"
      def call(**) = raise(ArgumentError, "row for #{INPUT_MARKER} not found")
    end
    stub_const_marker = INPUT_MARKER
    secret_tool.define_method(:call) { |**| raise ArgumentError, "row for #{stub_const_marker} not found" }
    agent = Class.new(WritingAgent) { tools secret_tool }.new(system: "test", message: "go")
    agent.with_call_options(redact: true)
    stub_provider(agent, response: "done", tool_calls: [ { id: "t1", name: "grade_lookup", input: { "student" => INPUT_MARKER } } ])
    seen = everything_seen { agent.complete }
    refute_includes seen, INPUT_MARKER
    names = @events.map(&:first)
    assert_includes names, "tool_call.active_ai"
    assert_includes @log, "ArgumentError"
  end

  test "an event key nobody has heard of is dropped, so a content key added later cannot leak through" do
    payload = ActiveAI::Redaction::Payload.new(run_id: "r1", brand_new_key: "SECRET TEXT", result: "SECRET RESULT")
    assert_equal "r1", payload[:run_id]
    refute payload.key?(:brand_new_key)
    refute payload.key?(:result)
    assert_equal "SECRET RESULT".length, payload[:result_length]
  end

  test "keys written to the payload after it started are filtered the same way" do
    payload = ActiveAI::Redaction::Payload.new(run_id: "r1")
    payload[:response] = "SECRET ANSWER"
    payload[:usage] = { input_tokens: 3 }
    payload.merge!(messages: [ { content: "SECRET" } ], tool_calls: [ { id: "t", name: "n", input: { x: "SECRET" }, result: "SECRET" } ])
    assert_equal 13, payload[:response_length]
    assert_equal 3, payload[:usage][:input_tokens]
    assert_equal 1, payload[:messages_count]
    assert_equal [ { id: "t", name: "n" } ], payload[:tool_calls]
    refute_includes payload.inspect, "SECRET"
  end

  test "the filter table: counts, names and class-only errors" do
    f = ActiveAI::Redaction.method(:filter)
    assert_equal [ [ :tool_names, %w[a b] ] ], f.call(:tools, [ { name: "a", description: "SECRET" }, { name: "b" } ])
    assert_equal [ [ :skill_names, [ "tone" ] ] ], f.call(:skills, [ { name: "tone", content: "SECRET" }, { name: nil, content: "SECRET" } ])
    assert_equal [ [ :error, "Foo::Bar" ] ], f.call(:error, "Foo::Bar: quoted SECRET")
    assert_equal [ [ :exception, [ "Foo::Bar" ] ] ], f.call(:exception, [ "Foo::Bar", "quoted SECRET" ])
    assert_equal [], f.call(:exception_object, RuntimeError.new("SECRET"))
    assert_equal [ [ :system_length, 6 ] ], f.call(:system, "SECRET")
    assert_equal [ [ :system_length, 6 ] ], f.call(:system_prompt, "SECRET")
    assert_equal [], f.call(:source_files, [ "SECRET" ])
    assert_equal [], f.call(:response_schema, { "SECRET" => 1 })
    assert_equal [], f.call(:options, { metadata: "SECRET" })
    assert_equal [], f.call(:raw, [ "SECRET" ])
  end

  test "the payload is returned untouched when redaction is off" do
    payload = { messages: [ "x" ] }
    assert_same payload, ActiveAI::Redaction.apply(payload)
  end

  test "redaction applies to events fired by anything, not only agents: a workflow or command payload keeps only the allowlist" do
    seen = []
    sub = ActiveSupport::Notifications.subscribe("custom_thing.active_ai") { |*, payload| seen << payload }
    ActiveAI.redacting_content do
      ActiveAI::Instrumentation.instrument("custom_thing.active_ai", { step_name: "grade", input: "SECRET INPUT", note: "SECRET NOTE" })
    end
    assert_equal "grade", seen.first[:step_name]
    refute_includes seen.first.inspect, "SECRET NOTE"
    assert_equal "SECRET INPUT".length, seen.first[:input_length]
  ensure
    ActiveSupport::Notifications.unsubscribe(sub)
  end

  test "redaction is per thread: another thread's events are not redacted by this one's block" do
    other = nil
    ActiveAI.redacting_content { Thread.new { other = ActiveAI.redact_content? }.join }
    refute other
  end

  test "the log subscriber says how many messages and tools a redacted request had, not what they were" do
    log = capture_log { run_call(serve(anthropic_ok), redact: true) }
    assert_match(/messages=1 tools=0/, log)
  end

  test "capture_raw stays off unless asked, and asking is separate from redaction" do
    refute ActiveAI.capture_raw?
    assert_empty run_call(serve(anthropic_ok), redact: true).raw
  end
end
