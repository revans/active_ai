require "test_helper"
require "support/fake_openai_agent"

# Response#raw: what the provider sent back, untouched, one entry per turn, off unless asked for (ActiveAI.capture_raw).
class ActiveAIRawCaptureTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper

  teardown { ActiveAI.capture_raw = false }

  # A reply as the Anthropic API might send it after a model update: fields this gem has never heard of at every depth.
  def anthropic_reply
    { id: "msg_1", type: "message", role: "assistant", model: "claude-x", stop_reason: "end_turn", stop_sequence: nil,
      content: [ { type: "text", text: "ok", a_new_block_field: 7 } ],
      usage: { input_tokens: 3, output_tokens: 4, a_new_usage_field: 9 }, a_new_top_level_field: { depth: 1 } }
  end

  def anthropic_message = Anthropic::Internal::Type::Converter.coerce(Anthropic::Models::Message, anthropic_reply)

  # An agent whose Anthropic client is faked to hand back `message`, for the streaming path and the blocking one.
  def anthropic_agent(message)
    stream = Object.new
    stream.define_singleton_method(:text) { [ "ok" ].each }
    stream.define_singleton_method(:accumulated_message) { message }
    messages = Object.new
    messages.define_singleton_method(:stream) { |**_params| stream }
    messages.define_singleton_method(:create) { |**_params| message }
    client = Object.new
    client.define_singleton_method(:messages) { messages }
    provider = ActiveAI::Provider::Anthropic.new
    provider.instance_variable_set(:@client, client)
    agent = WritingAgent.new(system: "s", message: "hi")
    agent.define_singleton_method(:provider_instance) { provider }
    [ agent, provider ]
  end

  test "raw is off by default: nothing is kept and the Response says so with an empty list" do
    agent, = FakeOpenAIAgent.build([ [ FakeOpenAIAgent.text_chunks("Hi") + FakeOpenAIAgent.stop_chunks, nil ] ])
    response = agent.generate

    assert_equal [], response.raw
    assert_nil agent.instance_variable_get(:@last_provider_instance).last_raw
  end

  test "OpenAI: a stream keeps every chunk in order, with fields the gem does not read" do
    chunks = FakeOpenAIAgent.text_chunks("Hi") + FakeOpenAIAgent.stop_chunks
    chunks.first["system_fingerprint"] = "fp_new"
    chunks.first["a_new_delta_field"] = { "x" => 1 }
    agent, = FakeOpenAIAgent.build([ [ chunks, nil ] ])

    response = ActiveAI.capturing_raw { agent.generate }

    assert_equal 1, response.raw.size, "one turn, one entry"
    assert_equal chunks, response.raw.first
    assert_equal "fp_new", response.raw.first.first["system_fingerprint"]
    assert_equal({ "x" => 1 }, response.raw.first.first["a_new_delta_field"])
  end

  test "a tool loop keeps one entry per turn, and each holds only that turn's reply, never the history" do
    agent, sent = FakeOpenAIAgent.build(FakeOpenAIAgent.tool_then_answer)

    response = ActiveAI.capturing_raw { agent.generate }

    assert_equal [ FakeOpenAIAgent.tool_chunks, FakeOpenAIAgent.text_chunks("Friday.") + FakeOpenAIAgent.stop_chunks ], response.raw
    assert_operator sent.last.size, :>, sent.first.size, "the second request carries the history..."
    assert_equal 2, response.raw.size
    refute_includes response.raw.last.to_s, "when do we ship?", "...but the second reply does not echo it"
    assert_equal response.turn_log.size, response.raw.size
  end

  test "Anthropic: the whole message is kept, with unknown fields at every depth (streaming)" do
    agent, = anthropic_agent(anthropic_message)

    response = ActiveAI.capturing_raw { agent.generate }

    raw = response.raw.first
    assert_equal "msg_1", raw["id"]
    assert_equal({ "depth" => 1 }, raw["a_new_top_level_field"])
    assert_equal 9, raw["usage"]["a_new_usage_field"]
    assert_equal 7, raw["content"].first["a_new_block_field"]
    assert_equal "end_turn", raw["stop_reason"], "and the fields it does read are there too"
  end

  test "Anthropic: the blocking call keeps the message too" do
    _agent, provider = anthropic_agent(anthropic_message)

    ActiveAI.capturing_raw { provider.call({ model: "m", max_tokens: 10, system: "s", skills: [], source_files: [], cacheable: {}, messages: [ { role: "user", content: "hi" } ] }) }

    assert_equal 9, provider.last_raw.dig("usage", "a_new_usage_field")
  end

  test "OpenAI: the blocking call keeps the response hash" do
    reply = FakeOpenAIAgent.reply("ok", model: "m", id: "r1", usage: { "input_tokens" => 1, "output_tokens" => 1 }).merge("a_new_field" => { "x" => 1 })
    provider = ActiveAI::Provider::OpenAI.new
    provider.instance_variable_set(:@client, FakeOpenAIAgent.blocking_client(reply))

    ActiveAI.capturing_raw { provider.call({ model: "m", max_tokens: 10, system: "s", skills: [], source_files: [], cacheable: {}, messages: [ { role: "user", content: "hi" } ] }) }

    assert_equal reply, provider.last_raw
  end

  test "Anthropic keeps nothing when capture is off, on either path" do
    agent, provider = anthropic_agent(anthropic_message)
    response = agent.generate
    canonical = { model: "m", max_tokens: 10, system: "s", skills: [], source_files: [], cacheable: {}, messages: [ { role: "user", content: "hi" } ] }

    assert_nil provider.last_raw
    assert_equal [], response.raw
    provider.call(canonical)
    assert_nil provider.last_raw
  end

  test "xAI: a stream keeps every chunk, and nothing when capture is off" do
    chunks = [ { "id" => "c", "choices" => [ { "delta" => { "content" => "Hi" }, "finish_reason" => nil } ], "usage" => nil, "a_new_xai_field" => 1 },
               { "id" => "c", "choices" => [ { "delta" => {}, "finish_reason" => "stop" } ], "usage" => nil },
               { "id" => "c", "choices" => [], "usage" => { "prompt_tokens" => 20, "completion_tokens" => 6 } } ]
    client = Object.new
    client.define_singleton_method(:chat) { |parameters:| chunks.each { |chunk| parameters[:stream].call(chunk, nil) } }
    provider = ActiveAI::Provider::XAI.new
    provider.instance_variable_set(:@client, client)
    canonical = { model: "grok", max_tokens: 10, system: "s", skills: [], source_files: [], cacheable: {}, messages: [ { role: "user", content: "hi" } ] }

    provider.stream(canonical) { }
    assert_nil provider.last_raw

    ActiveAI.capturing_raw { provider.stream(canonical) { } }
    assert_equal chunks, provider.last_raw
    assert_equal 1, provider.last_raw.first["a_new_xai_field"]
  end

  test "the switch: global, per block, and a block can turn it off" do
    refute ActiveAI.capture_raw?

    ActiveAI.capturing_raw { assert ActiveAI.capture_raw? }
    refute ActiveAI.capture_raw?, "a block puts it back"

    ActiveAI.capture_raw = true
    assert ActiveAI.capture_raw?
    ActiveAI.capturing_raw(false) { refute ActiveAI.capture_raw?, "a block can turn it off for itself" }
    assert ActiveAI.capture_raw?

    ActiveAI.capturing_raw { raise "boom" } rescue nil
    assert ActiveAI.capture_raw?, "an error inside a block does not leave it switched"
  end

  test "the scoped switch belongs to the thread that set it" do
    seen = nil
    ActiveAI.capturing_raw { Thread.new { seen = ActiveAI.capture_raw? }.join }

    assert_equal false, seen
  end

  test "a custom provider with no last_raw gives a nil entry per turn, so entries still line up with turns" do
    agent = WritingAgent.new(system: "s", message: "hi")
    stub_provider(agent, response: "hello")

    response = ActiveAI.capturing_raw { agent.generate }

    assert_equal [ nil ], response.raw
  end

  test "raw is a member of the Response but not part of as_json, and a Response built without it still loads" do
    with_raw = build_ai_response(raw: [ { "id" => "m" } ])

    assert_equal [ { "id" => "m" } ], with_raw.raw
    assert_equal [ { "id" => "m" } ], with_raw.to_h[:raw]
    refute with_raw.as_json.key?("raw")
    assert_equal [], ActiveAI::Response.new(**build_ai_response.to_h.except(:raw)).raw
  end

  test "raw never reaches the turn log or its event, which apps store" do
    agent, = FakeOpenAIAgent.build([ [ FakeOpenAIAgent.text_chunks("Hi") + FakeOpenAIAgent.stop_chunks, nil ] ])
    events = []
    subscriber = ActiveSupport::Notifications.subscribe("agent_turn.active_ai") { |*, payload| events << payload }

    response = ActiveAI.capturing_raw { agent.generate }

    refute response.turn_log.first.key?(:raw)
    assert_empty events.select { |payload| payload.key?(:raw) }
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
