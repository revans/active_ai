require "test_helper"

# Adversarial integration tests for the OpenAI/XAI tool call loop.
#
# Think of the OpenAI tool call wire protocol as a three-act play:
#   Act 1 — the model names the tool it wants to call (arrives as streaming deltas).
#   Act 2 — your code calls the tool and gets a result.
#   Act 3 — you send the result back in the specific format OpenAI expects, then
#            the model produces a final text response.
#
# The active_ai gem talks Anthropic-dialect internally. To support OpenAI tools,
# three translations are needed:
#   T1 — tool definitions:  Anthropic input_schema: → OpenAI parameters: wrapped in type:"function"
#   T2 — tool call parsing: OpenAI JSON-string arguments → Hash before tool.call(**args)
#   T3 — tool loop messages: OpenAI wants { role:"tool" } not { role:"user", content:[...] }
#
# Strategy: stub client.chat directly on provider instances — no real API calls.
#
# VERDICT legend:
#   PASS  — existing code handles it correctly
#   FIX   — a code change was required

require "support/fake_openai_agent"

class OpenAIToolLoopTest < ActiveSupport::TestCase

  def canonical(messages: [{ role: "user", content: "go" }], tools: [])
    {
      model:        "gpt-5.5",
      max_tokens:   1024,
      system:       "test system",
      skills:       [],
      source_files: [],
      messages:     messages,
      cacheable:    {},
      tools:        tools
    }
  end

  # A provider whose responses client replays one list of events per call.
  def provider_replaying(*turns)
    provider = ActiveAI::Provider::OpenAI.new
    provider.instance_variable_set(:@client, FakeOpenAIAgent.client(turns.map { |events| [ events, nil ] }))
    provider
  end

  def tool_events(name:, arguments:, call_id:) = FakeOpenAIAgent.tool_chunks(name: name, arguments: arguments, call_id: call_id)

  # ── 1. Tool definition format ────────────────────────────────────────────────

  test "OpenAI build_params sends tools in the flat responses shape, not strict" do
    provider = ActiveAI::Provider::OpenAI.new
    tool_def = {
      name:         "web_search",
      description:  "Search the web",
      input_schema: {
        type:       "object",
        properties: { query: { type: "string", description: "The query" } },
        required:   ["query"]
      }
    }
    params = provider.send(:build_params, canonical(tools: [tool_def]))

    tool = params[:tools].first
    assert_equal "function", tool[:type]
    assert_equal "web_search",  tool[:name], "responses tools are flat: name, description and parameters sit beside type"
    assert_equal "Search the web", tool[:description]
    assert_equal "object", tool[:parameters][:type], "input_schema is remapped to :parameters"
    assert tool[:parameters].key?(:required)
    assert_equal false, tool[:strict], "a tool schema with optional parameters must not be forced strict"
    refute tool.key?(:function), "the chat-completions wrapper is gone"
  end

  test "OpenAI build_params omits :tools key when no tools are declared" do
    params = ActiveAI::Provider::OpenAI.new.send(:build_params, canonical(tools: []))
    refute params.key?(:tools)
  end

  # ── 2. Streaming event accumulation ──────────────────────────────────────────

  test "a streamed tool call gives its id and name from the first event, and joins the argument fragments" do
    call = FakeOpenAIAgent.function_call(name: "lookup", arguments: '{"query":"ruby"}', call_id: "call_xyz")
    events = [
      { "type" => "response.output_item.added", "output_index" => 0, "item" => call.merge("arguments" => "") },
      { "type" => "response.function_call_arguments.delta", "output_index" => 0, "delta" => '{"query":' },
      { "type" => "response.function_call_arguments.delta", "output_index" => 0, "delta" => '"ruby"}' },
      { "type" => "response.output_item.done", "output_index" => 0, "item" => call },
      FakeOpenAIAgent.completed(output: [ call ])
    ]
    provider = provider_replaying(events)
    provider.stream(canonical) { }

    assert_equal [ { id: "call_xyz", name: "lookup", input: { "query" => "ruby" } } ], provider.last_tool_calls
  end

  test "events that are not about a tool call leave the tool calls alone" do
    provider = provider_replaying(FakeOpenAIAgent.text_chunks("hi") + [ { "type" => "response.created" }, { "type" => "response.in_progress" } ] + FakeOpenAIAgent.stop_chunks)
    provider.stream(canonical) { }
    assert_equal [], provider.last_tool_calls
  end

  test "two tool calls in one response are both returned, in order" do
    first  = FakeOpenAIAgent.function_call(name: "lookup", arguments: '{"query":"a"}', call_id: "call_1", id: "fc_1")
    second = FakeOpenAIAgent.function_call(name: "lookup", arguments: '{"query":"b"}', call_id: "call_2", id: "fc_2")
    events = [
      { "type" => "response.output_item.done", "output_index" => 0, "item" => first },
      { "type" => "response.output_item.done", "output_index" => 1, "item" => second },
      FakeOpenAIAgent.completed(output: [ first, second ])
    ]
    provider = provider_replaying(events)
    provider.stream(canonical) { }

    assert_equal %w[call_1 call_2], provider.last_tool_calls.map { |call| call[:id] }
    assert_equal [ { "query" => "a" }, { "query" => "b" } ], provider.last_tool_calls.map { |call| call[:input] }
  end

  # ── 3. last_tool_calls populated and correctly shaped ────────────────────────

  test "last_tool_calls is populated after streaming a tool call" do
    provider = provider_replaying(tool_events(name: "lookup", arguments: '{"query":"ruby"}', call_id: "call_1"))
    provider.stream(canonical) { }

    assert_equal 1, provider.last_tool_calls.size
    tc = provider.last_tool_calls.first
    assert_equal "call_1", tc[:id]
    assert_equal "lookup", tc[:name]
    assert_kind_of Hash, tc[:input], "arguments are parsed from their JSON string before the tool is called"
    assert_equal "ruby", tc[:input]["query"]
  end

  test "arguments that are not valid JSON become an empty input, not a crash" do
    provider = provider_replaying(tool_events(name: "lookup", arguments: "{not json", call_id: "call_1"))
    provider.stream(canonical) { }
    assert_equal({}, provider.last_tool_calls.first[:input])
  end

  test "last_tool_calls is empty after a text-only stream" do
    provider = provider_replaying(FakeOpenAIAgent.text_chunks("just text") + FakeOpenAIAgent.stop_chunks)
    provider.stream(canonical) { }
    assert_equal [], provider.last_tool_calls
  end

  test "last_tool_calls is reset to [] at the start of each new stream call" do
    provider = provider_replaying(
      tool_events(name: "lookup", arguments: "{}", call_id: "call_1"),
      FakeOpenAIAgent.text_chunks("done") + FakeOpenAIAgent.stop_chunks
    )
    provider.stream(canonical) { }
    assert_equal 1, provider.last_tool_calls.size
    provider.stream(canonical) { }
    assert_equal [], provider.last_tool_calls
  end

  # ── 4. format_assistant_turn ─────────────────────────────────────────────────

  test "format_assistant_turn carries the turn's items as they came, so reasoning and what was said go back too" do
    provider = ActiveAI::Provider::OpenAI.new
    items = [ { "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "abc" },
              { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Checking." } ] },
              FakeOpenAIAgent.function_call(call_id: "call_1") ]
    turn = provider.format_assistant_turn(items, [])
    assert_equal({ openai_items: items }, turn)
  end

  test "the next request unfolds a carried turn into items, in order, after the history" do
    provider = ActiveAI::Provider::OpenAI.new
    items = [ FakeOpenAIAgent.function_call(call_id: "call_1") ]
    messages = [ { role: "user", content: "go" }, provider.format_assistant_turn(items, []), *provider.format_tool_result_messages([ { tool_use_id: "call_1", content: "ok" } ]) ]
    input = provider.send(:build_params, canonical(messages: messages))[:input]

    assert_equal [ { role: "user", content: "go" }, items.first, { type: "function_call_output", call_id: "call_1", output: "ok" } ], input
  end

  # ── 5. format_tool_result_messages ───────────────────────────────────────────

  test "format_tool_result_messages returns one function_call_output item per result" do
    provider = ActiveAI::Provider::OpenAI.new
    results  = [ { type: "tool_result", tool_use_id: "call_a", content: "result A" },
                 { type: "tool_result", tool_use_id: "call_b", content: "result B" } ]
    msgs = provider.format_tool_result_messages(results)

    assert_equal 2, msgs.size
    assert_equal [ { type: "function_call_output", call_id: "call_a", output: "result A" },
                   { type: "function_call_output", call_id: "call_b", output: "result B" } ], msgs
    assert msgs.none? { |m| m.key?(:role) }, "items, not messages: no role:user wrapper and no role:tool"
  end

  # ── 6. Anthropic format stays unchanged (regression) ─────────────────────────
  # The base.rb change routes through provider methods, so we verify Anthropic
  # still produces its own correct format.
  # VERDICT: PASS (once the provider base methods exist)

  test "Anthropic format_assistant_turn returns content array — no tool_calls key" do
    provider         = ActiveAI::Provider::Anthropic.new
    assistant_content = [{ type: "tool_use", id: "call_ac", name: "lookup", input: {} }]
    msg              = provider.format_assistant_turn(assistant_content, [])

    assert_equal "assistant", msg[:role]
    assert_equal assistant_content, msg[:content],
      "Anthropic format_assistant_turn must return { role: assistant, content: [...] }"
    refute msg.key?(:tool_calls),
      "Anthropic format_assistant_turn must not produce a :tool_calls key"
  end

  test "Anthropic format_tool_result_messages wraps all results in one role:user message" do
    provider     = ActiveAI::Provider::Anthropic.new
    tool_results = [
      { type: "tool_result", tool_use_id: "call_ar", content: "result" }
    ]
    msgs = provider.format_tool_result_messages(tool_results)

    assert_equal 1, msgs.size,
      "Anthropic must produce exactly one role:user message for all tool results"
    assert_equal "user", msgs.first[:role]
    assert_kind_of Array, msgs.first[:content],
      "Anthropic tool result content must be an Array of tool_result blocks"
  end

  # ── 7. Full agentic loop with stubbed OpenAI provider ────────────────────────
  # VERDICT: FIX — the base.rb loop used Anthropic wire format for history messages.
  # Fix: base.rb delegates to provider#format_assistant_turn and
  # format_tool_result_messages, which return the correct format per provider.

  test "full agentic loop: OpenAI single tool call then final text" do
    lookup_tool = Class.new(ApplicationTool) do
      tool_name "openai_loop_test"
      description "Looks up something"
      param :query, type: :string, description: "What to look up"
      def call(query:) = "result for #{query}"
    end

    agent_class = Class.new(WritingAgent) do
      provider :openai
      tools lookup_tool
    end
    agent = agent_class.new(system: "test", message: "find ruby")

    # Stub provider_instance to return a real OpenAI provider with stream overridden
    call_count = 0
    agent.define_singleton_method(:provider_instance) do
      call_count += 1
      prov = ActiveAI::Provider::OpenAI.new
      if call_count == 1
        prov.define_singleton_method(:stream) do |_params, &_block|
          @last_tool_calls        = [{ id: "call_oa1", name: "openai_loop_test", input: { "query" => "ruby" } }]
          @last_assistant_content = @last_tool_calls.dup
        end
      else
        prov.define_singleton_method(:stream) do |_params, &block|
          block.call("Here is what I found about ruby")
          @last_tool_calls        = []
          @last_assistant_content = []
        end
      end
      prov
    end

    result = agent.complete

    assert_equal "Here is what I found about ruby", result,
      "agentic loop must return the final text after one tool call turn"
    assert_equal 1, agent.last_tool_call_results.size,
      "exactly one tool call must be recorded"
    assert_equal "result for ruby", agent.last_tool_call_results.first[:result],
      "tool result must be the return value of the registered tool"
  end

  test "messages sent to OpenAI on the second turn carry the model's own items and a function_call_output" do
    spy_tool = Class.new(ApplicationTool) do
      tool_name "openai_msg_spy_test"
      description "Spy"
      def call(**) = "spied"
    end

    agent_class = Class.new(WritingAgent) do
      provider :openai
      tools spy_tool
    end
    agent = agent_class.new(system: "test", message: "go")

    captured_second_messages = nil
    call_count = 0
    model_items = [ { "type" => "function_call", "id" => "fc_1", "call_id" => "call_spy1", "name" => "openai_msg_spy_test", "arguments" => "{}" } ]

    agent.define_singleton_method(:provider_instance) do
      call_count += 1
      prov = ActiveAI::Provider::OpenAI.new
      if call_count == 1
        prov.define_singleton_method(:stream) do |_params, &_block|
          @last_tool_calls        = [{ id: "call_spy1", name: "openai_msg_spy_test", input: {} }]
          @last_assistant_content = model_items
        end
      else
        prov.define_singleton_method(:stream) do |params, &block|
          captured_second_messages = params[:messages]
          block.call("done")
          @last_tool_calls        = []
          @last_assistant_content = []
        end
      end
      prov
    end

    agent.complete

    assert_not_nil captured_second_messages, "provider must be called a second time after tool execution"

    turn = captured_second_messages.find { |m| m.key?(:openai_items) }
    assert_not_nil turn, "the model's own turn goes back as its items (reasoning, text, the call), not rebuilt"
    assert_equal model_items, turn[:openai_items]

    output = captured_second_messages.find { |m| m[:type] == "function_call_output" }
    assert_not_nil output, "the tool's result goes back as a function_call_output item"
    assert_equal "call_spy1", output[:call_id]
    assert_equal "spied",     output[:output]

    assert_nil captured_second_messages.find { |m| m[:role] == "tool" || (m[:role] == "user" && m[:content].is_a?(Array)) },
      "neither the chat-completions role:tool message nor Anthropic's role:user wrapper"
  end

  # ── 8. Two consecutive tool calls then final text ────────────────────────────
  # Multi-turn: ensures the loop handles multiple iterations cleanly.
  # VERDICT: FIX (same fix as the single-turn test)

  test "two consecutive OpenAI tool calls then final text — loop handles both" do
    counter = 0
    count_tool = Class.new(ApplicationTool) do
      tool_name "openai_two_turn_test"
      description "Counts"
      def call(**) = "counted"
    end

    agent_class = Class.new(WritingAgent) do
      provider :openai
      tools count_tool
    end
    agent = agent_class.new(system: "test", message: "go")

    call_count = 0
    agent.define_singleton_method(:provider_instance) do
      call_count += 1
      prov = ActiveAI::Provider::OpenAI.new
      case call_count
      when 1, 2
        prov.define_singleton_method(:stream) do |_params, &_block|
          @last_tool_calls        = [{ id: "call_tt#{call_count}", name: "openai_two_turn_test", input: {} }]
          @last_assistant_content = @last_tool_calls.dup
        end
      else
        prov.define_singleton_method(:stream) do |_params, &block|
          block.call("both tools done")
          @last_tool_calls        = []
          @last_assistant_content = []
        end
      end
      prov
    end

    result = agent.complete

    assert_equal "both tools done", result,
      "loop must produce final text after two tool call iterations"
    assert_equal 2, agent.last_tool_call_results.size,
      "exactly two tool call results must be recorded across both iterations"
  end
end
