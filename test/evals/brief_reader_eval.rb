require_relative "eval_helper"

# Founder Row's cold reader (prompt brief-check/v1), ported without InAppAgent so it runs in the gem.
class BriefReaderAgent < ActiveAI::Agent::Base
  system_prompt EvalPrompts.read("brief_check")

  def initialize(brief:, gates:, provider:, model:)
    @brief, @gates = brief, gates
    @runtime_provider, @runtime_model = provider, model
    @skills, @source_files, @history = [], [], []
  end

  private

  def build_params = super.merge(max_tokens: 2_500)
  def build_messages = [ { role: "user", content: JSON.generate({ gates: @gates, brief: @brief }) } ]
end

class BriefReaderEval < ActiveAI::Eval
  agent BriefReaderAgent
  runs 5
  pass_rate 0.8

  BRIEF = "Build a dashboard for our customers so they can see how things are going. It should be fast and easy to use. " \
          "Customers log in and see their numbers. We will add billing later."

  eval "reads a vague brief: honest anchors, a real gap, a short restatement" do
    response = ask(brief: BRIEF, gates: %w[questions restate])
    assert_finished response

    answer = begin
      JSON.parse(response.text[/\{.*\}/m].to_s)
    rescue JSON::ParserError
      flunk "reply is not a JSON object"
    end
    items = Array(answer["questions"])
    refute_empty items, "asked for questions about a vague brief, got none"

    # Founder Row drops an anchor that is not an exact quote of the brief: the model must not invent one.
    items.each { |item| assert_includes BRIEF, item["anchor"].to_s, "anchor is not in the brief: #{item['anchor'].inspect}" }
    assert items.any? { |item| (item["anchor"].to_s + item["text"].to_s).match?(/numbers|metrics|data/i) }, "no question about what 'their numbers' means"
    assert_operator answer["restatement"].to_s.split.size, :<=, 120, "restatement is over 120 words"
  end
end
