require "test_helper"
require "support/fake_openai_agent"

# Response.from_h: what as_json stored comes back as the same Response, so an app can keep one and read it later.
class ActiveAIResponseFromHTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper

  teardown { ActiveAI.capture_raw = false }

  # Through real JSON, as a stored one would be: strings for every key and symbol.
  def stored(response, with_raw: false)
    hash = response.as_json
    hash = hash.merge("raw" => response.raw) if with_raw
    JSON.parse(JSON.generate(hash))
  end

  test "a simple Response round-trips to an equal one" do
    response = build_ai_response(text: "Hi", finish_reason: :complete, provider: :anthropic, model: "m", latency: 0.123)

    assert_equal response, ActiveAI::Response.from_h(stored(response))
  end

  test "usage, tool_calls, structured data and the turn log keep the keys and types the code reads" do
    response = build_ai_response(
      data: { "title" => "Hi", "tags" => [ "a" ] }, tool_calls: [ { id: "t1", name: "lookup", result: "Friday" } ],
      usage: { input_tokens: 10, output_tokens: 5, cache_creation_tokens: 0, cache_read_tokens: 0, reasoning_tokens: nil, stop_reason: "end_turn", provider_request_id: "req" }
    ).with(turn_log: [ { run_id: "r", turn: 1, text: "x", tool_calls: [ { id: "t1", name: "lookup", input: { "q" => "when" } } ], usage: { input_tokens: 10, output_tokens: 5 },
                         model: "m", finish_reason: "tool_use", final: false, interrupted: false, error: nil } ])

    back = ActiveAI::Response.from_h(stored(response))

    assert_equal response, back
    assert_equal 5, back.usage[:output_tokens], "symbol keys, as assert_ai_within reads them"
    assert_equal "lookup", back.tool_calls.first[:name]
    assert_equal({ "title" => "Hi", "tags" => [ "a" ] }, back.data, "structured data keeps its own string keys")
    assert_equal({ "q" => "when" }, back.turn_log.first[:tool_calls].first[:input], "a tool's input keeps the keys the model wrote")
    assert_equal 5, back.turn_log.first[:usage][:output_tokens]
    assert_predicate back, :complete?
  end

  test "a real response from a tool loop, with raw, round-trips" do
    agent, = FakeOpenAIAgent.build(FakeOpenAIAgent.tool_then_answer)
    response = ActiveAI.capturing_raw { agent.generate }

    back = ActiveAI::Response.from_h(stored(response, with_raw: true))

    assert_equal response, back
    assert_equal 2, back.raw.size
    assert_equal response.start_time, back.start_time
  end

  test "raw is left out unless it is in the hash, and a hash from before turn_log and raw still loads" do
    response = build_ai_response(raw: [ { "id" => "m" } ])

    assert_equal [], ActiveAI::Response.from_h(stored(response)).raw
    assert_equal [ { "id" => "m" } ], ActiveAI::Response.from_h(stored(response, with_raw: true)).raw
    old = stored(response).except("turn_log", "run_id", "raw")
    assert_equal [], ActiveAI::Response.from_h(old).turn_log
  end

  test "a hash with symbol keys works too" do
    response = build_ai_response(text: "Hi")

    assert_equal response, ActiveAI::Response.from_h(response.as_json.deep_symbolize_keys)
  end
end
