require "test_helper"

class ActiveAIConditionalSkillsTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper

  def skill(name)
    Class.new(ApplicationSkill) do
      skill_name name
      content "content of #{name}"
    end
  end

  def names(agent) = agent.to_canonical_params[:skills].map { |s| s[:name] }

  test "skills takes several arguments and mixes classes, arrays and strings" do
    a, b, c = skill("cond_a"), skill("cond_b"), skill("cond_c")
    klass = Class.new(WritingAgent) { skills a, [ b, c ], "inline text" }
    params = klass.new(message: "hi").to_canonical_params[:skills]
    assert_equal %w[cond_a cond_b cond_c], params.first(3).map { |s| s[:name] }
    assert_equal "inline text", params.last[:content]
  end

  test "if: lambda runs on the agent and gates the skill" do
    s = skill("cond_if")
    klass = Class.new(WritingAgent) { skills s, if: -> { @message.include?("formal") } }
    assert_includes names(klass.new(message: "be formal")), "cond_if"
    assert_not_includes names(klass.new(message: "be casual")), "cond_if"
  end

  test "unless: with a method name gates the skill" do
    s = skill("cond_unless")
    klass = Class.new(WritingAgent) do
      skills s, unless: :quiet?
      def quiet? = @message == "quiet"
    end
    assert_includes names(klass.new(message: "loud")), "cond_unless"
    assert_not_includes names(klass.new(message: "quiet")), "cond_unless"
  end

  test "a trailing block counts as if:" do
    s = skill("cond_block")
    klass = Class.new(WritingAgent) { skills(s) { @message == "yes" } }
    assert_includes names(klass.new(message: "yes")), "cond_block"
    assert_not_includes names(klass.new(message: "no")), "cond_block"
  end

  test "if: and unless: together must both allow it" do
    s = skill("cond_both")
    klass = Class.new(WritingAgent) { skills s, if: -> { true }, unless: -> { @message == "no" } }
    assert_includes names(klass.new(message: "ok")), "cond_both"
    assert_not_includes names(klass.new(message: "no")), "cond_both"
  end

  test "conditions apply to every skill in the call, not to other calls" do
    a, b = skill("cond_x"), skill("cond_y")
    klass = Class.new(WritingAgent) do
      skills a
      skills b, if: -> { false }
    end
    assert_equal %w[cond_x], names(klass.new(message: "m"))
  end

  test "a subclass inherits the parent's conditions" do
    s = skill("cond_inherit")
    parent = Class.new(WritingAgent) { skills s, if: -> { @message == "on" } }
    child  = Class.new(parent)
    assert_includes names(child.new(message: "on")), "cond_inherit"
    assert_not_includes names(child.new(message: "off")), "cond_inherit"
  end

  test "bad arguments raise" do
    s = skill("cond_bad")
    assert_raises(ArgumentError) { Class.new(WritingAgent) { skills s, when: -> { true } } }
    assert_raises(ArgumentError) { Class.new(WritingAgent) { skills s, if: "nope" } }
    assert_raises(ArgumentError) { Class.new(WritingAgent) { skills(s, if: -> { true }) { true } } }
    assert_raises(ArgumentError) { Class.new(WritingAgent) { skills s.new } }
  end
end
