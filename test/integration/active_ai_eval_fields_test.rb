require "test_helper"
require "active_ai/eval"
require "tmpdir"

# New-field detection: what a provider sent this run, against a committed baseline of what it has sent before.
class ActiveAIEvalFieldsTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper
  Fields = ActiveAI::Eval::Fields

  setup { @dir = Dir.mktmpdir }

  def reply(extra = {}) = { "id" => "m", "content" => [ { "type" => "text", "text" => "ok" } ], "usage" => { "input_tokens" => 1 } }.merge(extra)

  def observed(*replies, provider: :anthropic, model: "claude-x")
    Fields::Observed.new.tap { |seen| seen.add(build_ai_response(provider: provider, model: model, raw: replies)) }
  end

  def review(seen, **options) = Fields::Review.new(seen, Fields::Baseline.new(@dir), **options)
  def baseline_lines = Fields::Baseline.new(@dir).lines

  test "paths: key paths only, arrays as [], each once, sorted, nil and empty values still count" do
    assert_equal %w[container content[].text content[].type id usage.input_tokens],
                 Fields.paths(reply("container" => nil))
    assert_equal %w[a b[]], Fields.paths({ "a" => {}, "b" => [] }).map { |path| path }.sort
    assert_equal %w[choices[].delta.content id], Fields.paths([ { "id" => 1, "choices" => [ { "delta" => { "content" => "a" } } ] }, { "id" => 2, "choices" => [ { "delta" => { "content" => "b" } } ] } ]),
                 "a stream's chunks are unioned, and the top-level list adds no prefix"
  end

  test "values never matter, only the shape" do
    assert_equal Fields.paths(reply), Fields.paths(reply("id" => "other", "usage" => { "input_tokens" => 999 }))
  end

  test "with no baseline it only says so, and does not fail" do
    result = review(observed(reply))

    refute result.failed?
    assert_match "no baseline yet", result.to_s
    assert_match "BASELINE=1", result.to_s
    assert_empty baseline_lines, "nothing is written without BASELINE=1"
  end

  test "BASELINE=1 records it with a note, and the same shape afterwards is quiet" do
    review(observed(reply), record: true, note: "first look")
    line = baseline_lines.first
    assert_equal [ "anthropic", "claude-x", "first look" ], line.values_at("provider", "model", "note")
    assert_includes line["paths"], "usage.input_tokens"

    again = review(observed(reply), record: true)
    refute again.failed?
    assert_match "nothing new", again.to_s
    assert_equal 1, baseline_lines.size, "nothing new, so nothing appended"
  end

  test "a field the provider never sent fails the review and is named" do
    review(observed(reply), record: true)

    result = review(observed(reply("service_tier" => "standard", "usage" => { "input_tokens" => 1, "speed" => "fast" })))

    assert result.failed?
    assert_match "2 NEW", result.to_s
    assert_match "+ service_tier", result.to_s
    assert_match "+ usage.speed", result.to_s
    assert_equal 1, baseline_lines.size, "reviewing never writes"
  end

  test "recording the new fields is the decision: it appends a line with what was added, and the next run passes" do
    review(observed(reply), record: true)
    before = File.read(File.join(@dir, "shapes.jsonl"))

    recorded = review(observed(reply("service_tier" => "x")), record: true, note: "billing tier, not needed")
    refute recorded.failed?, "recording the new fields is the decision, so the run that records them does not fail"
    assert_match "Recorded in", recorded.to_s

    assert_equal 2, baseline_lines.size
    assert_equal [ "service_tier" ], baseline_lines.last["added"]
    assert_equal "billing tier, not needed", baseline_lines.last["note"]
    assert File.read(File.join(@dir, "shapes.jsonl")).start_with?(before), "append only: earlier lines are untouched"
    refute review(observed(reply("service_tier" => "x"))).failed?
  end

  test "a new model that sends more than any earlier model of the provider is caught; one that sends less is not" do
    review(observed(reply, model: "claude-old"), record: true)

    assert review(observed(reply("diagnostics" => {}), model: "claude-new")).failed?
    refute review(observed({ "id" => "m" }, model: "claude-new")).failed?
  end

  test "providers are separate: a first look at another provider is not a failure" do
    review(observed(reply), record: true)

    result = review(observed({ "id" => "c", "choices" => [] }, provider: :openai, model: "gpt-x"))

    refute result.failed?
    assert_match "openai gpt-x", result.to_s
    assert_match "no baseline yet", result.to_s
  end

  test "Observed ignores a response with no raw (capture off, or a replayed one from before raw)" do
    seen = Fields::Observed.new
    seen.add(build_ai_response(raw: []))
    seen.add(build_ai_response(raw: [ nil ]))

    assert_empty seen
  end

  test "a baseline line that is not JSON is skipped" do
    review(observed(reply), record: true)
    File.open(File.join(@dir, "shapes.jsonl"), "a") { |file| file.puts "{ broken" }

    assert_equal 1, baseline_lines.size
  end

  test "an eval run collects what each ask's raw reply held" do
    builder = self
    agent = Class.new do
      def initialize(**) = nil
      define_method(:generate) { builder.build_ai_response(text: "ok", provider: :anthropic, model: "m1", raw: [ { "id" => "x", "a_new_field" => 1 } ]) }
    end
    eval_class = Class.new(ActiveAI::Eval)
    eval_class.agent agent
    eval_class.record_path = File.join(@dir, "runs.jsonl")
    eval_class.eval("one", runs: 1) { ask(message: "hi") }
    previous = ENV["RUN"]
    ENV["RUN"] = "1"
    ActiveAI::Eval.reset_observed

    eval_class.new("test_eval_one").run

    assert_equal [ [ "anthropic", "m1", %w[a_new_field id ] ] ], ActiveAI::Eval.observed.each.to_a
  ensure
    ENV["RUN"] = previous
    Minitest::Runnable.runnables.delete(eval_class)
    ActiveAI::Eval.reset_observed
  end
end
