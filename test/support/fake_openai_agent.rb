# An agent whose OpenAI client is faked: each provider call replays one entry of `turns`
# ([events, error-to-raise-after-them]) and records the messages it was sent. The events are the typed events
# of OpenAI's /v1/responses stream; the helpers below build the common ones. (`chunks` is the name the tests have
# always used for "what one provider call streams".)
module FakeOpenAIAgent
  class Lookup < ActiveAI::Tool::Base
    tool_name "lookup"
    description "Looks something up"
    def call(**) = "ship on Friday"
  end

  USAGE = { "input_tokens" => 20, "output_tokens" => 6 }.freeze

  def self.text_chunks(text) = [ { "type" => "response.output_text.delta", "delta" => text } ]

  def self.completed(output: [], usage: USAGE, status: "completed", id: "resp_1", model: "gpt-x", incomplete_reason: nil)
    response = { "id" => id, "status" => status, "model" => model, "usage" => usage, "output" => output }
    response["incomplete_details"] = { "reason" => incomplete_reason } if incomplete_reason
    { "type" => (status == "incomplete" ? "response.incomplete" : "response.completed"), "response" => response }
  end

  def self.stop_chunks = [ completed ]

  # What a blocking `responses.create` returns.
  def self.reply(text = "ok", output: nil, status: "completed", usage: {}, model: "gpt-x", id: "resp_1", incomplete_reason: nil)
    response = { "id" => id, "status" => status, "model" => model, "usage" => usage, "output" => output || [ message_item(text) ] }
    response["incomplete_details"] = { "reason" => incomplete_reason } if incomplete_reason
    response
  end

  def self.function_call(name: "lookup", arguments: "{}", call_id: "call_1", id: "fc_1", status: "completed")
    { "type" => "function_call", "id" => id, "call_id" => call_id, "name" => name, "arguments" => arguments, "status" => status }
  end

  def self.message_item(text, id: "msg_1") = { "type" => "message", "id" => id, "role" => "assistant", "status" => "completed", "content" => [ { "type" => "output_text", "text" => text } ] }

  # The events of a call that asks for one tool: the call begins, its arguments arrive, the item is done, the response ends.
  # `said:` is what the model wrote before it asked (its message item comes first, so the call is the second item).
  def self.tool_chunks(name: "lookup", arguments: "{}", call_id: "call_1", said: nil)
    at    = said ? 1 : 0
    items = [ (message_item(said) if said), function_call(name: name, arguments: arguments, call_id: call_id) ].compact
    [
      ({ "type" => "response.output_item.done", "output_index" => 0, "item" => items.first } if said),
      { "type" => "response.output_item.added", "output_index" => at, "item" => function_call(name: name, arguments: "", call_id: call_id, status: "in_progress") },
      { "type" => "response.function_call_arguments.delta", "output_index" => at, "item_id" => "fc_1", "delta" => arguments },
      { "type" => "response.output_item.done", "output_index" => at, "item" => items.last },
      completed(output: items, usage: { "input_tokens" => 10, "output_tokens" => 5 }, id: "resp_0")
    ].compact
  end

  # A tool call, then an answer: two provider calls.
  def self.tool_then_answer = [ [ tool_chunks, nil ], [ text_chunks("Friday.") + stop_chunks, nil ] ]

  # A client whose `responses.create` replays one entry of `turns` per call, handing each event to the stream proc.
  # `seen` collects the parameters of every call.
  def self.client(turns, seen: [])
    calls     = 0
    responses = Object.new
    responses.define_singleton_method(:create) do |parameters:|
      seen << parameters
      events, failure = turns.fetch(calls)
      calls += 1
      events.each { |event| parameters[:stream].call(event, nil) }
      raise failure if failure
    end
    Object.new.tap { |client| client.define_singleton_method(:responses) { responses } }
  end

  # A client whose blocking `responses.create` answers `reply` (or raises it, if it is an exception).
  def self.blocking_client(reply, seen: [])
    responses = Object.new
    responses.define_singleton_method(:create) do |parameters:|
      seen << parameters
      raise reply if reply.is_a?(Exception)

      reply
    end
    Object.new.tap { |client| client.define_singleton_method(:responses) { responses } }
  end

  # Returns [agent, sent], where sent collects the canonical messages of each provider call.
  def self.build(turns)
    provider = ActiveAI::Provider::OpenAI.new
    sent     = []
    provider.instance_variable_set(:@client, client(turns))
    provider.define_singleton_method(:stream) { |canonical, &block| sent << canonical[:messages]; super(canonical, &block) }
    agent = Class.new(WritingAgent) { tools Lookup }.new(system: "s", message: "when do we ship?")
    agent.define_singleton_method(:provider_instance) { provider }
    [ agent, sent ]
  end
end
