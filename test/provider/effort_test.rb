require "test_helper"
require "support/fake_openai_agent"

# The one `effort` setting, and what each provider turns it into on the wire.
class EffortTest < ActiveSupport::TestCase
  def canonical(model:, **extra)
    { model: model, max_tokens: 200, system: "s", skills: [], source_files: [], tools: [], messages: [ { role: "user", content: "hi" } ], cacheable: {} }.merge(extra)
  end

  def openai_params(model: "gpt-5.5", **extra)
    ActiveAI::Provider::OpenAI.new.send(:build_params, canonical(model: model, **extra))
  end

  def anthropic_params(model: "claude-opus-5-5", **extra)
    ActiveAI::Provider::Anthropic.new.send(:build_anthropic_params, canonical(model: model, **extra))
  end

  def xai_params(**extra)
    ActiveAI::Provider::XAI.new.send(:build_params, canonical(model: "grok-3", **extra))
  end

  test "the vocabulary is low, medium and high, as a string or a symbol, and anything else names the allowed values" do
    assert_equal "low", ActiveAI.effort_level(:low)
    assert_equal "high", ActiveAI.effort_level("High")
    assert_nil ActiveAI.effort_level(nil)
    error = assert_raises(ArgumentError) { ActiveAI.effort_level(:extreme) }
    assert_match(/"low", "medium", "high"/, error.message)
  end

  test "the agent macro validates, and an agent without one has none" do
    agent_class = Class.new(ApplicationAgent) { effort :medium }
    assert_equal "medium", agent_class._effort
    assert_nil Class.new(ApplicationAgent)._effort
    assert_raises(ArgumentError) { Class.new(ApplicationAgent) { effort :turbo } }
  end

  test "the agent hands its effort to the provider in the canonical params, and nothing when unset" do
    agent_class = Class.new(ApplicationAgent) { effort :high }
    assert_equal "high", agent_class.new(system: "test", message: "hi").send(:build_params)[:effort]
    refute Class.new(ApplicationAgent).new(system: "test", message: "hi").send(:build_params).key?(:effort)
  end

  test "an instance can override resolved_effort" do
    agent_class = Class.new(ApplicationAgent) do
      effort :low
      def resolved_effort = "high"
    end
    assert_equal "high", agent_class.new(system: "test", message: "hi").send(:build_params)[:effort]
  end

  test "OpenAI: the unified effort becomes reasoning.effort, and the default stays low when nothing is set" do
    assert_equal({ effort: "high" }, openai_params(effort: "high")[:reasoning])
    assert_equal({ effort: "low" }, openai_params[:reasoning])
  end

  test "OpenAI: provider_options win over the unified effort" do
    assert_equal({ effort: "medium" }, openai_params(effort: "high", options: { reasoning_effort: "medium" })[:reasoning])
    assert_equal({ effort: "minimal" }, openai_params(effort: "high", options: { reasoning: { effort: "minimal" } })[:reasoning])
    refute openai_params(effort: "high", options: { reasoning_effort: nil }).key?(:reasoning)
  end

  test "OpenAI: a model that does not reason is not sent the unified effort" do
    refute openai_params(model: "gpt-4o", effort: "high").key?(:reasoning)
  end

  test "Anthropic: the unified effort becomes output_config.effort on models that take it" do
    %w[claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5 claude-opus-4-8 claude-sonnet-4-6 claude-opus-4-5-20251101].each do |model|
      assert_equal({ effort: :low }, anthropic_params(model: model, effort: "low")[:output_config], model)
    end
  end

  test "Anthropic: older models are not sent an effort, so their request is not refused" do
    %w[claude-haiku-4-5-20251001 claude-sonnet-4-5 claude-opus-4-1 claude-3-5-haiku-latest some-alias].each do |model|
      refute anthropic_params(model: model, effort: "low").key?(:output_config), model
    end
  end

  test "Anthropic: nothing is sent when no effort is set, and it sits beside structured output" do
    refute anthropic_params.key?(:output_config)
    schema = { name: "x", schema: { type: "object" } }
    config = anthropic_params(effort: "medium", response_schema: schema)[:output_config]
    assert_equal :medium, config[:effort]
    assert_equal :json_schema, config[:format_][:type]
  end

  test "Anthropic: provider_options win over the unified effort and can force it onto any model" do
    assert_equal :high, anthropic_params(effort: "low", options: { output_config: { effort: :high } })[:output_config][:effort]
    assert_equal({ effort: :low }, anthropic_params(model: "claude-haiku-4-5", options: { output_config: { effort: :low } })[:output_config])
  end

  test "xAI ignores it without error" do
    assert_equal xai_params.except(:reasoning), xai_params(effort: "high")
  end
end
