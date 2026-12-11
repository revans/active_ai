require "test_helper"
require "minitest/mock"
require "support/fake_openai_agent"

# What actually goes over the wire to /v1/responses.
class OpenAIRequestTest < ActiveSupport::TestCase
  def canonical(max_tokens: 321, model: "gpt-5.5", messages: [ { role: "user", content: "hi" } ], **extra)
    { model: model, max_tokens: max_tokens, system: "s", skills: [], source_files: [], messages: messages, cacheable: {} }.merge(extra)
  end

  # Returns the parameters the provider handed to client.responses.create.
  def sent_by(method: :call, **canonical_options)
    seen = []
    provider = ActiveAI::Provider::OpenAI.new
    if method == :call
      provider.instance_variable_set(:@client, FakeOpenAIAgent.blocking_client(FakeOpenAIAgent.reply, seen: seen))
      provider.call(canonical(**canonical_options))
    else
      provider.instance_variable_set(:@client, FakeOpenAIAgent.client([ [ FakeOpenAIAgent.text_chunks("ok") + FakeOpenAIAgent.stop_chunks, nil ] ], seen: seen))
      provider.stream(canonical(**canonical_options)) { }
    end
    seen.last
  end

  test "the limit goes as max_output_tokens, blocking and streaming" do
    %i[call stream].each do |method|
      sent = sent_by(method: method)
      assert_equal 321, sent[:max_output_tokens]
      refute sent.key?(:max_tokens)
      refute sent.key?(:max_completion_tokens)
    end
  end

  test "no limit set means no limit parameter is sent" do
    sent = sent_by(max_tokens: nil)
    refute sent.key?(:max_output_tokens)
  end

  test "the system prompt is the instructions, and the history is the input" do
    sent = sent_by
    assert_equal "gpt-5.5", sent[:model]
    assert_equal "s", sent[:instructions]
    assert_equal [ { role: "user", content: "hi" } ], sent[:input]
  end

  test "skills and source files join the system prompt as one block of instructions" do
    file = Struct.new(:name, :content).new("notes.md", "the notes")
    sent = sent_by(skills: [ { content: "Be brief." } ], source_files: [ file ])
    assert_equal "s\n\nBe brief.\n\n=== notes.md ===\nthe notes", sent[:instructions]
  end

  test "nothing is stored at OpenAI, and a caller can say otherwise" do
    assert_equal false, sent_by[:store]
    assert_equal true, sent_by(options: { store: true })[:store]
  end

  test "an array of content parts is sent as input_text for the person and output_text for the model" do
    messages = [ { role: "user", content: [ { type: "text", text: "a" } ] }, { role: "assistant", content: [ { type: "text", text: "b" } ] } ]
    assert_equal [ { role: "user", content: [ { type: "input_text", text: "a" } ] }, { role: "assistant", content: [ { type: "output_text", text: "b" } ] } ],
                 sent_by(messages: messages)[:input]
  end

  # ── reasoning effort ─────────────────────────────────────────────────────────

  test "a model that reasons gets the default effort, low" do
    assert_equal({ effort: "low" }, sent_by[:reasoning])
    assert_equal({ effort: "low" }, sent_by(model: "gpt-6-astra")[:reasoning])
    assert_equal({ effort: "low" }, sent_by(model: "o4-mini")[:reasoning])
  end

  test "a model that does not reason is never sent an effort" do
    refute sent_by(model: "gpt-4.1").key?(:reasoning)
    refute sent_by(model: "gpt-4o-mini").key?(:reasoning)
  end

  test "the caller sets the effort per call, as reasoning_effort or as reasoning" do
    assert_equal({ effort: "high" }, sent_by(options: { reasoning_effort: "high" })[:reasoning])
    assert_equal({ effort: "xhigh" }, sent_by(options: { reasoning: { effort: "xhigh" } })[:reasoning])
    assert_equal({ effort: "medium" }, sent_by(options: { "reasoning_effort" => :medium })[:reasoning])
  end

  test "reasoning_effort: nil sends no effort at all, and the caller's choice is sent even to a model we do not know reasons" do
    refute sent_by(options: { reasoning_effort: nil }).key?(:reasoning)
    assert_equal({ effort: "high" }, sent_by(model: "gpt-4.1", options: { reasoning_effort: "high" })[:reasoning])
  end

  test "the default can be changed, or turned off, for the whole app" do
    original = ActiveAI::Provider::OpenAI.default_reasoning_effort
    ActiveAI::Provider::OpenAI.default_reasoning_effort = "medium"
    assert_equal({ effort: "medium" }, sent_by[:reasoning])
    ActiveAI::Provider::OpenAI.default_reasoning_effort = nil
    refute sent_by.key?(:reasoning)
  ensure
    ActiveAI::Provider::OpenAI.default_reasoning_effort = original
  end

  test "an agent's provider_options reach the request" do
    agent_class = Class.new(ActiveAI::Agent::Base) { model "gpt-5.5"; provider :openai; provider_options openai: { reasoning_effort: "high" } }
    agent = agent_class.new
    assert_equal({ reasoning_effort: "high" }, agent.send(:request_options))
  end

  # ── models ───────────────────────────────────────────────────────────────────

  test "the catalog leaves out what /v1/responses cannot serve" do
    ids = %w[gpt-5.5 gpt-6-astra gpt-5.3-codex gpt-audio gpt-image-2.5-flare gpt-live-1 gpt-realtime-translate gpt-transcribe omni-moderation-latest
             text-embedding-3-small tts-1 whisper-1 gpt-5-search-api]
    body = JSON.generate("data" => ids.map { |id| { "id" => id } })
    fake_http = Object.new
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response.define_singleton_method(:body) { body }
    fake_http.define_singleton_method(:request) { |*| response }
    [ :use_ssl=, :open_timeout=, :read_timeout= ].each { |setter| fake_http.define_singleton_method(setter) { |_| } }
    Net::HTTP.stub(:new, fake_http) do
      assert_equal %w[gpt-5.3-codex gpt-5.5 gpt-6-astra], ActiveAI::Provider::OpenAI.fetch_models(api_key: "k")
    end
  end

  # ── xAI keeps its own wire ───────────────────────────────────────────────────

  test "xAI keeps max_tokens on chat completions, which its API still expects" do
    %i[call stream].each do |method|
      sent = nil
      client = Object.new
      client.define_singleton_method(:chat) { |parameters:| sent = parameters; { "choices" => [ { "message" => { "content" => "ok" } } ], "usage" => {} } }
      provider = ActiveAI::Provider::XAI.new
      provider.instance_variable_set(:@client, client)
      method == :call ? provider.call(canonical) : provider.stream(canonical) { }
      assert_equal 321, sent[:max_tokens]
      refute sent.key?(:max_completion_tokens)
      assert_equal [ { role: "system", content: "s" }, { role: "user", content: "hi" } ], sent[:messages]
    end
  end
end
