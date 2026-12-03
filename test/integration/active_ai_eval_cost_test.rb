require "test_helper"
require "active_ai/eval"
require "tmpdir"

# Token totals after a run, and a plan estimate from prices the app supplies. The gem has no price list.
class ActiveAIEvalCostTest < ActiveSupport::TestCase
  include ActiveAI::TestHelper
  Cost = ActiveAI::Eval::Cost

  setup do
    @dir = Dir.mktmpdir
    @keep = [ ActiveAI::Eval.instance_variable_get(:@prices), ENV["EVAL_PRICES"], ENV["REPLAY"] ]
    ENV["EVAL_PRICES"] = File.join(@dir, "none.yml")
    ActiveAI::Eval.instance_variable_set(:@prices, nil)
    @created = []
  end

  teardown do
    ActiveAI::Eval.instance_variable_set(:@prices, @keep[0])
    ENV["EVAL_PRICES"], ENV["REPLAY"] = @keep[1], @keep[2]
    @created.each { |klass| Minitest::Runnable.runnables.delete(klass) }
  end

  def answer(input:, output:, cache: 0, model: "claude-x", provider: :anthropic, turns: 1)
    build_ai_response(provider: provider, model: model, turns: turns,
                      usage: { input_tokens: input, output_tokens: output, cache_creation_tokens: 0, cache_read_tokens: cache })
  end

  test "prices are dollars per million tokens, and a bad one is refused with the model named" do
    prices = Cost.parse("claude-x" => { input: 1, "output" => 5 })
    assert_in_delta 0.002, Cost.dollars(prices["claude-x"], input: 1000, output: 200), 1e-9

    error = assert_raises(ArgumentError) { Cost.parse("claude-x" => { input: 1 }) }
    assert_match(/"claude-x": output must be a number/, error.message)
    assert_raises(ArgumentError) { Cost.parse("m" => { input: "1", output: 2 }) }
    assert_raises(ArgumentError) { Cost.parse("m" => { input: -1, output: 2 }) }
  end

  test "a price matches the exact model, else the longest listed name it starts with, else nothing" do
    prices = Cost.parse("claude-x" => { input: 1, output: 1 }, "claude-x-fast" => { input: 2, output: 2 })

    assert_equal 1, Cost.price_for(prices, "claude-x").input
    assert_equal 1, Cost.price_for(prices, "claude-x-20261201").input, "a dated id"
    assert_equal 2, Cost.price_for(prices, "claude-x-fast-20261201").input, "the longer name wins"
    assert_nil Cost.price_for(prices, "gpt-5")
    assert_nil Cost.price_for(prices, nil)
  end

  test "Spent adds up calls and tokens per model, prices what it can, and leaves cache tokens unpriced" do
    spent = Cost::Spent.new
    spent.add(answer(input: 1000, output: 200, cache: 50, turns: 2))
    spent.add(answer(input: 500, output: 100))
    spent.add(answer(input: 7, output: 7, model: "gpt-x", provider: :openai))
    spent.add(build_ai_response(usage: nil))

    text = spent.to_s(prices: Cost.parse("claude-x" => { input: 1, output: 5 }))

    assert_match "anthropic claude-x: 3 calls, 1500 in, 300 out, 50 cache (not priced), $0.0030", text
    assert_match "openai gpt-x: 1 calls, 7 in, 7 out, no price set", text
    assert_match "Tokens used", text
  end

  test "with no prices at all it still shows tokens, and points at how to set them" do
    spent = Cost::Spent.new
    spent.add(answer(input: 10, output: 2))

    text = spent.to_s
    assert_match "10 in, 2 out, no price set", text
    assert_match "Set prices to see dollars", text
  end

  test "a replay says the tokens were not spent now" do
    spent = Cost::Spent.new
    spent.add(answer(input: 10, output: 2))

    assert_match "replayed: nothing was spent now", spent.to_s(replay: true)
  end

  test "prices come from the file the app has, or from the setter" do
    File.write(File.join(@dir, "prices.yml"), { "claude-x" => { "input" => 1.0, "output" => 5.0 } }.to_yaml)
    ENV["EVAL_PRICES"] = File.join(@dir, "prices.yml")
    ActiveAI::Eval.instance_variable_set(:@prices, nil)
    assert_equal 5.0, ActiveAI::Eval.prices["claude-x"].output

    ActiveAI::Eval.prices = { "other" => { input: 2, output: 3 } }
    assert_equal [ "other" ], ActiveAI::Eval.prices.keys
  end

  test "there is no price table in the gem: with no file and no setter, prices are empty" do
    assert_equal({}, ActiveAI::Eval.prices)
  end

  # ── the plan's estimate ─────────────────────────────────────────────────────────────────────

  def eval_class_with(name:, runs:)
    klass = Class.new(ActiveAI::Eval) { define_singleton_method(:name) { "CostEval" } }
    klass.eval(name, runs: runs) { }
    @created << klass
    klass
  end

  def record_line(eval_name, results, path: File.join(@dir, "runs.jsonl"))
    File.open(path, "a") { |file| file.puts JSON.generate(at: "2026-12-03T00:00:00Z", eval: eval_name, model: "claude-x", variant: nil, results: results) }
    path
  end

  def result_with(input:, output:, model: "claude-x") = { "run" => 1, "passed" => true, "asks" => [ { "response" => { "model" => model, "usage" => { "input_tokens" => input, "output_tokens" => output } } } ] }

  test "the plan estimates from the last recorded run: average per run times the runs planned" do
    ActiveAI::Eval.prices = { "claude-x" => { input: 1, output: 5 } }
    path = record_line("CostEval: asks", [ result_with(input: 1000, output: 100), result_with(input: 3000, output: 300) ])
    klass = eval_class_with(name: "asks", runs: 10)

    ActiveAI::Eval.record_path = path

    line = ActiveAI::Eval::Plan.new([ klass ]).send(:cost_line)

    # average run: 2000 in, 200 out = $0.003; times 10 runs
    assert_match "about $0.03 ", line
  ensure
    ActiveAI::Eval.record_path = nil
  end

  test "the plan names what it could not estimate, and never presents a partial number as the whole" do
    ActiveAI::Eval.prices = { "claude-x" => { input: 1, output: 5 } }
    path = record_line("CostEval: known", [ result_with(input: 1000, output: 100) ])
    record_line("CostEval: unpriced", [ result_with(input: 1000, output: 100, model: "mystery") ], path: path)
    klass = Class.new(ActiveAI::Eval) { define_singleton_method(:name) { "CostEval" } }
    %w[known unpriced never_recorded].each { |name| klass.eval(name, runs: 1) { } }
    @created << klass
    ActiveAI::Eval.record_path = path

    line = ActiveAI::Eval::Plan.new([ klass ]).send(:cost_line)

    assert_match "not counted (no recording or price)", line
    assert_match "CostEval: unpriced", line
    assert_match "CostEval: never_recorded", line
    refute_match "CostEval: known", line.split("not counted").last
  ensure
    ActiveAI::Eval.record_path = nil
  end

  test "the plan says why when there is no estimate" do
    klass = eval_class_with(name: "asks", runs: 3)
    assert_match "no prices set", ActiveAI::Eval::Plan.new([ klass ]).send(:cost_line)

    ActiveAI::Eval.prices = { "claude-x" => { input: 1, output: 5 } }
    ActiveAI::Eval.record_path = File.join(@dir, "empty.jsonl")
    assert_match "no estimate yet", ActiveAI::Eval::Plan.new([ klass ]).send(:cost_line)
  ensure
    ActiveAI::Eval.record_path = nil
  end

  test "a replay plan has no cost line: nothing is spent" do
    ENV["REPLAY"] = "1"
    klass = eval_class_with(name: "asks", runs: 3)

    refute_match "cost:", ActiveAI::Eval::Plan.new([ klass ]).to_s
  end

  test "a normal plan carries the cost line" do
    klass = eval_class_with(name: "asks", runs: 3)

    assert_match "cost: no prices set", ActiveAI::Eval::Plan.new([ klass ]).to_s
  end

  test "an eval run adds up the tokens of every ask" do
    builder = self
    agent = Class.new do
      def initialize(**) = nil
      define_method(:generate) { builder.build_ai_response(text: "ok", provider: :anthropic, model: "m1", usage: { input_tokens: 100, output_tokens: 10, cache_creation_tokens: 0, cache_read_tokens: 0 }) }
    end
    klass = Class.new(ActiveAI::Eval)
    klass.agent agent
    klass.record_path = File.join(@dir, "runs.jsonl")
    klass.eval("two asks", runs: 2) { ask(message: "a"); ask(message: "b") }
    @created << klass
    previous = ENV["RUN"]
    ENV["RUN"] = "1"
    ActiveAI::Eval.reset_spent

    klass.new("test_eval_two_asks").run

    assert_match "anthropic m1: 4 calls, 400 in, 40 out", ActiveAI::Eval.spent.to_s
  ensure
    ENV["RUN"] = previous
    ActiveAI::Eval.reset_spent
  end
end
